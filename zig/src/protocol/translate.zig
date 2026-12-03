//! Streaming translation between Anthropic Messages SSE and OpenAI Chat
//! Completions SSE. The state machines follow the event order Magpie's
//! `anthropicEncoder` / `chatEncoder` produce for the common text, thinking,
//! tool-call, and usage cases.

const std = @import("std");
const ir = @import("ir.zig");
const usage_mod = @import("../usage.zig");

pub const Error = std.mem.Allocator.Error || std.Io.Writer.Error;

pub fn writeEvent(writer: *std.Io.Writer, name: ?[]const u8, data: []const u8) !void {
    if (name) |event_name| try writer.print("event: {s}\n", .{event_name});
    try writer.print("data: {s}\n\n", .{data});
}

const Block = enum { none, text, thinking, tool };

/// OpenAI Chat Completions SSE -> Anthropic Messages SSE.
pub const ChatToAnthropic = struct {
    allocator: std.mem.Allocator,
    scratch: std.heap.ArenaAllocator,
    line_buffer: std.ArrayList(u8) = .empty,
    usage: usage_mod.Usage = .{},
    started: bool = false,
    finished: bool = false,
    open: Block = .none,
    open_index: i64 = 0,
    next_index: i64 = 0,
    stop: []const u8 = "",

    pub fn init(allocator: std.mem.Allocator) ChatToAnthropic {
        return .{
            .allocator = allocator,
            .scratch = .init(allocator),
        };
    }

    pub fn deinit(self: *ChatToAnthropic) void {
        self.line_buffer.deinit(self.allocator);
        self.scratch.deinit();
    }

    pub fn feed(self: *ChatToAnthropic, chunk: []const u8, writer: *std.Io.Writer) !void {
        try self.line_buffer.appendSlice(self.allocator, chunk);
        while (std.mem.findScalar(u8, self.line_buffer.items, '\n')) |index| {
            const line = self.line_buffer.items[0..index];
            try self.processLine(line, writer);
            const rest = self.line_buffer.items[index + 1 ..];
            std.mem.copyForwards(u8, self.line_buffer.items[0..rest.len], rest);
            self.line_buffer.items.len = rest.len;
        }
    }

    pub fn finish(self: *ChatToAnthropic, writer: *std.Io.Writer) Error!void {
        if (self.line_buffer.items.len > 0) {
            try self.processLine(self.line_buffer.items, writer);
            self.line_buffer.clearRetainingCapacity();
        }
        try self.end(writer);
    }

    fn end(self: *ChatToAnthropic, writer: *std.Io.Writer) Error!void {
        if (self.finished) return;
        if (!self.started) try self.start(writer, "", "");
        self.finished = true;
        try self.closeBlock(writer);
        try self.emitMessageDelta(writer);
        try self.emitAnthropicEvent(writer, "message_stop", .{ .object = blk: {
            var object: std.json.ObjectMap = .empty;
            try ir.put(&object, self.scratch.allocator(), "type", .{ .string = "message_stop" });
            break :blk object;
        } });
    }

    fn processLine(self: *ChatToAnthropic, raw: []const u8, writer: *std.Io.Writer) Error!void {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (!std.mem.startsWith(u8, line, "data:")) return;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (data.len == 0) return;
        if (std.mem.eql(u8, data, "[DONE]")) {
            try self.end(writer);
            return;
        }

        _ = self.scratch.reset(.retain_capacity);
        const arena = self.scratch.allocator();
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{
            .parse_numbers = false,
        }) catch return;
        const object = ir.asObject(root) orelse return;

        if (object.get("usage")) |usage_value| {
            if (ir.asObject(usage_value)) |usage| {
                self.usage.output_tokens = @max(self.usage.output_tokens, ir.getInt(usage, "completion_tokens"));
                if (usage.get("prompt_tokens_details")) |details_value| {
                    if (ir.asObject(details_value)) |details| {
                        self.usage.cache_read_tokens = @max(self.usage.cache_read_tokens, ir.getInt(details, "cached_tokens"));
                        self.usage.cache_creation_tokens = @max(self.usage.cache_creation_tokens, ir.getInt(details, "cache_write_tokens"));
                    }
                }
                const prompt = ir.getInt(usage, "prompt_tokens");
                self.usage.input_tokens = @max(self.usage.input_tokens, @max(prompt - self.usage.cache_read_tokens - self.usage.cache_creation_tokens, 0));
                self.usage.cost_usd = @max(self.usage.cost_usd, ir.getFloat(usage, "cost") orelse 0);
            }
        }

        const choices = if (object.get("choices")) |choices_value| ir.asArray(choices_value) else null;
        if (choices == null or choices.?.items.len == 0) return;
        const choice = ir.asObject(choices.?.items[0]) orelse return;

        if (!self.started) {
            try self.start(writer, ir.getString(object, "id"), ir.getString(object, "model"));
        }

        if (choice.get("delta")) |delta_value| {
            const delta = ir.asObject(delta_value) orelse return;

            const reasoning = ir.getString(delta, "reasoning_content");
            if (reasoning.len > 0) {
                try self.ensureBlock(writer, .thinking);
                try self.emitDelta(writer, "thinking_delta", "thinking", reasoning);
            }

            const content = ir.getString(delta, "content");
            if (content.len > 0) {
                try self.ensureBlock(writer, .text);
                try self.emitDelta(writer, "text_delta", "text", content);
            }

            if (delta.get("tool_calls")) |calls_value| {
                if (ir.asArray(calls_value)) |calls| {
                    for (calls.items) |call_value| {
                        const call = ir.asObject(call_value) orelse continue;
                        const id = ir.getString(call, "id");
                        const function = ir.asObject(call.get("function") orelse .null) orelse continue;
                        const name = ir.getString(function, "name");
                        if (id.len > 0 or name.len > 0) {
                            try self.closeBlock(writer);
                            self.open = .tool;
                            self.open_index = self.next_index;
                            self.next_index += 1;
                            var block: std.json.ObjectMap = .empty;
                            try ir.put(&block, arena, "type", .{ .string = "tool_use" });
                            try ir.put(&block, arena, "id", .{ .string = id });
                            try ir.put(&block, arena, "name", .{ .string = name });
                            try ir.put(&block, arena, "input", .{ .object = .empty });
                            try self.emitAnthropicEvent(writer, "content_block_start", .{ .object = blk: {
                                var object_out: std.json.ObjectMap = .empty;
                                try ir.put(&object_out, arena, "type", .{ .string = "content_block_start" });
                                try ir.put(&object_out, arena, "index", .{ .integer = self.open_index });
                                try ir.put(&object_out, arena, "content_block", .{ .object = block });
                                break :blk object_out;
                            } });
                        }
                        const args = ir.getString(function, "arguments");
                        if (args.len > 0) {
                            try self.emitDelta(writer, "input_json_delta", "partial_json", args);
                        }
                    }
                }
            }
        }

        const finish_reason = ir.getString(choice, "finish_reason");
        if (finish_reason.len > 0 and self.stop.len == 0) self.stop = try self.allocator.dupe(u8, finish_reason);
    }

    fn start(self: *ChatToAnthropic, writer: *std.Io.Writer, id: []const u8, model: []const u8) !void {
        if (self.started) return;
        self.started = true;
        const arena = self.scratch.allocator();
        const message_id = if (id.len == 0)
            "msg_cabz"
        else if (std.mem.startsWith(u8, id, "msg_"))
            id
        else
            try std.fmt.allocPrint(arena, "msg_{s}", .{id});

        var message: std.json.ObjectMap = .empty;
        try ir.put(&message, arena, "id", .{ .string = message_id });
        try ir.put(&message, arena, "type", .{ .string = "message" });
        try ir.put(&message, arena, "role", .{ .string = "assistant" });
        try ir.put(&message, arena, "model", .{ .string = model });
        try ir.put(&message, arena, "content", .{ .array = ir.emptyArray(arena) });
        try ir.put(&message, arena, "stop_reason", .null);
        try ir.put(&message, arena, "stop_sequence", .null);
        try ir.put(&message, arena, "usage", .{ .object = usageObject(arena, self.usage) });

        var object: std.json.ObjectMap = .empty;
        try ir.put(&object, arena, "type", .{ .string = "message_start" });
        try ir.put(&object, arena, "message", .{ .object = message });
        try self.emitAnthropicEvent(writer, "message_start", .{ .object = object });
    }

    fn ensureBlock(self: *ChatToAnthropic, writer: *std.Io.Writer, block: Block) !void {
        if (self.open == block) return;
        try self.closeBlock(writer);
        const arena = self.scratch.allocator();
        self.open = block;
        self.open_index = self.next_index;
        self.next_index += 1;

        var content_block: std.json.ObjectMap = .empty;
        switch (block) {
            .text => {
                try ir.put(&content_block, arena, "type", .{ .string = "text" });
                try ir.put(&content_block, arena, "text", .{ .string = "" });
            },
            .thinking => {
                try ir.put(&content_block, arena, "type", .{ .string = "thinking" });
                try ir.put(&content_block, arena, "thinking", .{ .string = "" });
            },
            else => return,
        }
        var object: std.json.ObjectMap = .empty;
        try ir.put(&object, arena, "type", .{ .string = "content_block_start" });
        try ir.put(&object, arena, "index", .{ .integer = self.open_index });
        try ir.put(&object, arena, "content_block", .{ .object = content_block });
        try self.emitAnthropicEvent(writer, "content_block_start", .{ .object = object });
    }

    fn closeBlock(self: *ChatToAnthropic, writer: *std.Io.Writer) !void {
        if (self.open == .none) return;
        const arena = self.scratch.allocator();
        var object: std.json.ObjectMap = .empty;
        try ir.put(&object, arena, "type", .{ .string = "content_block_stop" });
        try ir.put(&object, arena, "index", .{ .integer = self.open_index });
        try self.emitAnthropicEvent(writer, "content_block_stop", .{ .object = object });
        self.open = .none;
    }

    fn emitDelta(
        self: *ChatToAnthropic,
        writer: *std.Io.Writer,
        kind: []const u8,
        field: []const u8,
        text: []const u8,
    ) !void {
        const arena = self.scratch.allocator();
        var delta: std.json.ObjectMap = .empty;
        try ir.put(&delta, arena, "type", .{ .string = kind });
        try ir.put(&delta, arena, field, .{ .string = text });
        var object: std.json.ObjectMap = .empty;
        try ir.put(&object, arena, "type", .{ .string = "content_block_delta" });
        try ir.put(&object, arena, "index", .{ .integer = self.open_index });
        try ir.put(&object, arena, "delta", .{ .object = delta });
        try self.emitAnthropicEvent(writer, "content_block_delta", .{ .object = object });
    }

    fn emitMessageDelta(self: *ChatToAnthropic, writer: *std.Io.Writer) !void {
        const arena = self.scratch.allocator();
        var delta: std.json.ObjectMap = .empty;
        try ir.put(&delta, arena, "stop_reason", .{ .string = anthropicStop(self.stop) });
        try ir.put(&delta, arena, "stop_sequence", .null);
        var object: std.json.ObjectMap = .empty;
        try ir.put(&object, arena, "type", .{ .string = "message_delta" });
        try ir.put(&object, arena, "delta", .{ .object = delta });
        try ir.put(&object, arena, "usage", .{ .object = usageObject(arena, self.usage) });
        try self.emitAnthropicEvent(writer, "message_delta", .{ .object = object });
    }

    fn emitAnthropicEvent(
        self: *ChatToAnthropic,
        writer: *std.Io.Writer,
        name: []const u8,
        value: std.json.Value,
    ) !void {
        const data = try std.json.Stringify.valueAlloc(self.scratch.allocator(), value, .{});
        try writeEvent(writer, name, data);
    }
};

/// Anthropic Messages SSE -> OpenAI Chat Completions SSE.
pub const AnthropicToChat = struct {
    allocator: std.mem.Allocator,
    scratch: std.heap.ArenaAllocator,
    line_buffer: std.ArrayList(u8) = .empty,
    usage: usage_mod.Usage = .{},
    started: bool = false,
    finished: bool = false,
    id: []const u8 = "chatcmpl-cabz",
    model: []const u8 = "",
    stop: []const u8 = "",
    tool_index: i64 = 0,
    open_tool: bool = false,

    pub fn init(allocator: std.mem.Allocator) AnthropicToChat {
        return .{
            .allocator = allocator,
            .scratch = .init(allocator),
        };
    }

    pub fn deinit(self: *AnthropicToChat) void {
        self.line_buffer.deinit(self.allocator);
        self.scratch.deinit();
    }

    pub fn feed(self: *AnthropicToChat, chunk: []const u8, writer: *std.Io.Writer) !void {
        try self.line_buffer.appendSlice(self.allocator, chunk);
        while (std.mem.findScalar(u8, self.line_buffer.items, '\n')) |index| {
            const line = self.line_buffer.items[0..index];
            try self.processLine(line, writer);
            const rest = self.line_buffer.items[index + 1 ..];
            std.mem.copyForwards(u8, self.line_buffer.items[0..rest.len], rest);
            self.line_buffer.items.len = rest.len;
        }
    }

    pub fn finish(self: *AnthropicToChat, writer: *std.Io.Writer) Error!void {
        if (self.line_buffer.items.len > 0) {
            try self.processLine(self.line_buffer.items, writer);
            self.line_buffer.clearRetainingCapacity();
        }
        try self.end(writer);
    }

    fn end(self: *AnthropicToChat, writer: *std.Io.Writer) Error!void {
        if (self.finished) return;
        if (!self.started) try self.start(writer, "", "");
        self.finished = true;
        _ = self.scratch.reset(.retain_capacity);
        const arena = self.scratch.allocator();

        try self.emitChunk(writer, .{ .object = blk: {
            const delta: std.json.ObjectMap = .empty;
            break :blk delta;
        } }, chatStop(self.stop), null);

        const usage_object = chatUsageObject(arena, self.usage);
        const usage_value: std.json.Value = .{ .object = usage_object };
        try self.emitChunk(writer, .null, null, usage_value);

        try writeEvent(writer, null, "[DONE]");
    }

    fn processLine(self: *AnthropicToChat, raw: []const u8, writer: *std.Io.Writer) Error!void {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (!std.mem.startsWith(u8, line, "data:")) return;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (data.len == 0 or std.mem.eql(u8, data, "[DONE]")) return;

        _ = self.scratch.reset(.retain_capacity);
        const arena = self.scratch.allocator();
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{
            .parse_numbers = false,
        }) catch return;
        const object = ir.asObject(root) orelse return;
        const kind = ir.getString(object, "type");

        if (std.mem.eql(u8, kind, "message_start")) {
            if (object.get("message")) |message_value| {
                if (ir.asObject(message_value)) |message| {
                    const id = ir.getString(message, "id");
                    const model = ir.getString(message, "model");
                    self.id = if (std.mem.startsWith(u8, id, "msg_"))
                        try std.fmt.allocPrint(self.allocator, "chatcmpl-{s}", .{id["msg_".len..]})
                    else if (id.len > 0)
                        try std.fmt.allocPrint(self.allocator, "chatcmpl-{s}", .{id})
                    else
                        "chatcmpl-cabz";
                    if (model.len > 0) self.model = try self.allocator.dupe(u8, model);
                    if (message.get("usage")) |usage_value| {
                        if (ir.asObject(usage_value)) |usage| self.readUsage(usage);
                    }
                }
            }
            try self.start(writer, self.id, self.model);
            return;
        }

        if (std.mem.eql(u8, kind, "content_block_start")) {
            if (object.get("content_block")) |block_value| {
                if (ir.asObject(block_value)) |block| {
                    if (std.mem.eql(u8, ir.getString(block, "type"), "tool_use")) {
                        var call: std.json.ObjectMap = .empty;
                        try ir.put(&call, arena, "index", .{ .integer = self.tool_index });
                        try ir.put(&call, arena, "id", .{ .string = ir.getString(block, "id") });
                        try ir.put(&call, arena, "type", .{ .string = "function" });
                        var function: std.json.ObjectMap = .empty;
                        try ir.put(&function, arena, "name", .{ .string = ir.getString(block, "name") });
                        try ir.put(&function, arena, "arguments", .{ .string = "" });
                        try ir.put(&call, arena, "function", .{ .object = function });
                        var delta: std.json.ObjectMap = .empty;
                        var calls = ir.emptyArray(arena);
                        try calls.append(.{ .object = call });
                        try ir.put(&delta, arena, "tool_calls", .{ .array = calls });
                        self.open_tool = true;
                        try self.emitChunk(writer, .{ .object = delta }, null, null);
                    }
                }
            }
            return;
        }

        if (std.mem.eql(u8, kind, "content_block_delta")) {
            if (object.get("delta")) |delta_value| {
                if (ir.asObject(delta_value)) |delta| {
                    const delta_kind = ir.getString(delta, "type");
                    if (std.mem.eql(u8, delta_kind, "text_delta")) {
                        try self.emitText(writer, "content", ir.getString(delta, "text"));
                    } else if (std.mem.eql(u8, delta_kind, "thinking_delta")) {
                        try self.emitText(writer, "reasoning_content", ir.getString(delta, "thinking"));
                    } else if (std.mem.eql(u8, delta_kind, "input_json_delta")) {
                        const args = ir.getString(delta, "partial_json");
                        if (args.len > 0) {
                            var call: std.json.ObjectMap = .empty;
                            try ir.put(&call, arena, "index", .{ .integer = self.tool_index });
                            var function: std.json.ObjectMap = .empty;
                            try ir.put(&function, arena, "arguments", .{ .string = args });
                            try ir.put(&call, arena, "function", .{ .object = function });
                            var chunk_delta: std.json.ObjectMap = .empty;
                            var calls = ir.emptyArray(arena);
                            try calls.append(.{ .object = call });
                            try ir.put(&chunk_delta, arena, "tool_calls", .{ .array = calls });
                            try self.emitChunk(writer, .{ .object = chunk_delta }, null, null);
                        }
                    }
                }
            }
            return;
        }

        if (std.mem.eql(u8, kind, "content_block_stop")) {
            if (self.open_tool) {
                self.tool_index += 1;
                self.open_tool = false;
            }
            return;
        }

        if (std.mem.eql(u8, kind, "message_delta")) {
            if (object.get("delta")) |delta_value| {
                if (ir.asObject(delta_value)) |delta| self.stop = try self.allocator.dupe(u8, ir.getString(delta, "stop_reason"));
            }
            if (object.get("usage")) |usage_value| {
                if (ir.asObject(usage_value)) |usage| self.readUsage(usage);
            }
            return;
        }

        if (std.mem.eql(u8, kind, "message_stop")) {
            try self.end(writer);
            return;
        }
    }

    fn start(self: *AnthropicToChat, writer: *std.Io.Writer, id: []const u8, model: []const u8) !void {
        if (self.started) return;
        self.started = true;
        if (id.len > 0) self.id = id;
        if (model.len > 0) self.model = model;

        const arena = self.scratch.allocator();
        var delta: std.json.ObjectMap = .empty;
        try ir.put(&delta, arena, "role", .{ .string = "assistant" });
        try ir.put(&delta, arena, "content", .{ .string = "" });
        try self.emitChunk(writer, .{ .object = delta }, null, null);
    }

    fn emitText(self: *AnthropicToChat, writer: *std.Io.Writer, field: []const u8, text: []const u8) !void {
        if (text.len == 0) return;
        const arena = self.scratch.allocator();
        var delta: std.json.ObjectMap = .empty;
        try ir.put(&delta, arena, field, .{ .string = text });
        try self.emitChunk(writer, .{ .object = delta }, null, null);
    }

    fn emitChunk(
        self: *AnthropicToChat,
        writer: *std.Io.Writer,
        delta: std.json.Value,
        finish_reason: ?[]const u8,
        usage: ?std.json.Value,
    ) !void {
        const arena = self.scratch.allocator();
        var chunk: std.json.ObjectMap = .empty;
        try ir.put(&chunk, arena, "id", .{ .string = self.id });
        try ir.put(&chunk, arena, "object", .{ .string = "chat.completion.chunk" });
        try ir.put(&chunk, arena, "created", .{ .integer = 0 });
        try ir.put(&chunk, arena, "model", .{ .string = self.model });

        var choices = ir.emptyArray(arena);
        if (delta != .null) {
            var choice: std.json.ObjectMap = .empty;
            try ir.put(&choice, arena, "index", .{ .integer = 0 });
            try ir.put(&choice, arena, "delta", delta);
            if (finish_reason) |reason| {
                try ir.put(&choice, arena, "finish_reason", .{ .string = reason });
            } else {
                try ir.put(&choice, arena, "finish_reason", .null);
            }
            try choices.append(.{ .object = choice });
        }
        try ir.put(&chunk, arena, "choices", .{ .array = choices });
        if (usage) |value| {
            try ir.put(&chunk, arena, "usage", value);
        } else {
            try ir.put(&chunk, arena, "usage", .null);
        }

        const root: std.json.Value = .{ .object = chunk };
        const data = try std.json.Stringify.valueAlloc(arena, root, .{});
        try writeEvent(writer, null, data);
    }

    fn readUsage(self: *AnthropicToChat, usage: std.json.ObjectMap) void {
        self.usage.input_tokens = @max(self.usage.input_tokens, ir.getInt(usage, "input_tokens"));
        self.usage.output_tokens = @max(self.usage.output_tokens, ir.getInt(usage, "output_tokens"));
        self.usage.cache_read_tokens = @max(self.usage.cache_read_tokens, ir.getInt(usage, "cache_read_input_tokens"));
        self.usage.cache_creation_tokens = @max(self.usage.cache_creation_tokens, ir.getInt(usage, "cache_creation_input_tokens"));
    }
};

fn anthropicStop(stop: []const u8) []const u8 {
    if (std.mem.eql(u8, stop, "length")) return "max_tokens";
    if (std.mem.eql(u8, stop, "tool_calls") or std.mem.eql(u8, stop, "function_call")) return "tool_use";
    if (std.mem.eql(u8, stop, "content_filter")) return "end_turn";
    if (std.mem.eql(u8, stop, "stop")) return "end_turn";
    return "end_turn";
}

fn chatStop(stop: []const u8) []const u8 {
    if (std.mem.eql(u8, stop, "max_tokens") or std.mem.eql(u8, stop, "length")) return "length";
    if (std.mem.eql(u8, stop, "tool_use") or std.mem.eql(u8, stop, "tool_calls")) return "tool_calls";
    if (std.mem.eql(u8, stop, "content_filter") or std.mem.eql(u8, stop, "refusal")) return "content_filter";
    return "stop";
}

fn usageObject(arena: std.mem.Allocator, usage: usage_mod.Usage) std.json.ObjectMap {
    var object: std.json.ObjectMap = .empty;
    ir.put(&object, arena, "input_tokens", .{ .integer = usage.input_tokens }) catch {};
    ir.put(&object, arena, "output_tokens", .{ .integer = usage.output_tokens }) catch {};
    ir.put(&object, arena, "cache_read_input_tokens", .{ .integer = usage.cache_read_tokens }) catch {};
    ir.put(&object, arena, "cache_creation_input_tokens", .{ .integer = usage.cache_creation_tokens }) catch {};
    return object;
}

fn chatUsageObject(arena: std.mem.Allocator, usage: usage_mod.Usage) std.json.ObjectMap {
    var object: std.json.ObjectMap = .empty;
    ir.put(&object, arena, "prompt_tokens", .{ .integer = usage.input_tokens + usage.cache_read_tokens + usage.cache_creation_tokens }) catch {};
    ir.put(&object, arena, "completion_tokens", .{ .integer = usage.output_tokens }) catch {};
    ir.put(&object, arena, "total_tokens", .{ .integer = usage.totalTokens() }) catch {};
    var details: std.json.ObjectMap = .empty;
    ir.put(&details, arena, "cached_tokens", .{ .integer = usage.cache_read_tokens }) catch {};
    ir.put(&object, arena, "prompt_tokens_details", .{ .object = details }) catch {};
    return object;
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

test "stop reason mapping" {
    try testing.expectEqualStrings("end_turn", anthropicStop("stop"));
    try testing.expectEqualStrings("max_tokens", anthropicStop("length"));
    try testing.expectEqualStrings("tool_use", anthropicStop("tool_calls"));
    try testing.expectEqualStrings("length", chatStop("max_tokens"));
    try testing.expectEqualStrings("tool_calls", chatStop("tool_use"));
}

/// A stream translator for a client/upstream protocol pair.
pub const Translator = union(enum) {
    chat_to_anthropic: ChatToAnthropic,
    anthropic_to_chat: AnthropicToChat,
    chat_to_responses: ChatToResponses,
    anthropic_to_responses: AnthropicToResponses,
    responses_to_anthropic: ResponsesToAnthropic,
    responses_to_chat: ResponsesToChat,

    pub fn init(
        allocator: std.mem.Allocator,
        client: ir.Protocol,
        upstream: ir.Protocol,
        writer: *std.Io.Writer,
    ) ?Translator {
        if (client == .anthropic and upstream == .chat) {
            return .{ .chat_to_anthropic = ChatToAnthropic.init(allocator) };
        }
        if (client == .chat and upstream == .anthropic) {
            return .{ .anthropic_to_chat = AnthropicToChat.init(allocator) };
        }
        if (client == .responses and upstream == .chat) {
            return .{ .chat_to_responses = ChatToResponses.init(allocator, writer) };
        }
        if (client == .responses and upstream == .anthropic) {
            return .{ .anthropic_to_responses = AnthropicToResponses.init(allocator, writer) };
        }
        if (client == .anthropic and upstream == .responses) {
            return .{ .responses_to_anthropic = ResponsesToAnthropic.init(allocator) };
        }
        if (client == .chat and upstream == .responses) {
            return .{ .responses_to_chat = ResponsesToChat.init(allocator) };
        }
        return null;
    }

    pub fn deinit(self: *Translator) void {
        switch (self.*) {
            .chat_to_anthropic => |*translator| translator.deinit(),
            .anthropic_to_chat => |*translator| translator.deinit(),
            .chat_to_responses => |*translator| translator.deinit(),
            .anthropic_to_responses => |*translator| translator.deinit(),
            .responses_to_anthropic => |*translator| translator.deinit(),
            .responses_to_chat => |*translator| translator.deinit(),
        }
    }

    pub fn feed(self: *Translator, chunk: []const u8, writer: *std.Io.Writer) Error!void {
        switch (self.*) {
            .chat_to_anthropic => |*translator| try translator.feed(chunk, writer),
            .anthropic_to_chat => |*translator| try translator.feed(chunk, writer),
            .chat_to_responses => |*translator| try translator.feed(chunk, writer),
            .anthropic_to_responses => |*translator| try translator.feed(chunk, writer),
            .responses_to_anthropic => |*translator| try translator.feed(chunk, writer),
            .responses_to_chat => |*translator| try translator.feed(chunk, writer),
        }
    }

    pub fn finish(self: *Translator, writer: *std.Io.Writer) Error!void {
        switch (self.*) {
            .chat_to_anthropic => |*translator| try translator.finish(writer),
            .anthropic_to_chat => |*translator| try translator.finish(writer),
            .chat_to_responses => |*translator| try translator.finish(writer),
            .anthropic_to_responses => |*translator| try translator.finish(writer),
            .responses_to_anthropic => |*translator| try translator.finish(writer),
            .responses_to_chat => |*translator| try translator.finish(writer),
        }
    }

    pub fn usage(self: *const Translator) usage_mod.Usage {
        return switch (self.*) {
            .chat_to_anthropic => |translator| translator.usage,
            .anthropic_to_chat => |translator| translator.usage,
            .chat_to_responses => |translator| translator.usage,
            .anthropic_to_responses => |translator| translator.usage,
            .responses_to_anthropic => |translator| translator.usage,
            .responses_to_chat => |translator| translator.usage,
        };
    }
};

/// Emit a complete Anthropic Messages SSE for a non-streamed result. Used when
/// the upstream ignored `stream: true`.
pub fn writeAnthropicResultSse(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    result: ir.Result,
    model: []const u8,
) !void {
    const id = if (result.id.len > 0) result.id else "msg_cabz";
    var message: std.json.ObjectMap = .empty;
    try ir.put(&message, arena, "id", .{ .string = id });
    try ir.put(&message, arena, "type", .{ .string = "message" });
    try ir.put(&message, arena, "role", .{ .string = "assistant" });
    try ir.put(&message, arena, "model", .{ .string = model });
    try ir.put(&message, arena, "content", .{ .array = ir.emptyArray(arena) });
    try ir.put(&message, arena, "stop_reason", .null);
    try ir.put(&message, arena, "stop_sequence", .null);
    try ir.put(&message, arena, "usage", .{ .object = usageObject(arena, .{
        .input_tokens = result.usage.input_tokens,
        .cache_read_tokens = result.usage.cache_read_tokens,
        .cache_creation_tokens = result.usage.cache_creation_tokens,
    }) });
    var start: std.json.ObjectMap = .empty;
    try ir.put(&start, arena, "type", .{ .string = "message_start" });
    try ir.put(&start, arena, "message", .{ .object = message });
    try emitAnthropic(arena, writer, "message_start", .{ .object = start });

    var index: i64 = 0;
    for (result.parts) |part| {
        switch (part) {
            .text => |text| {
                var block: std.json.ObjectMap = .empty;
                try ir.put(&block, arena, "type", .{ .string = "text" });
                try ir.put(&block, arena, "text", .{ .string = "" });
                try emitBlockStart(arena, writer, index, block);
                try emitBlockDelta(arena, writer, index, "text_delta", "text", text);
                try emitBlockStop(arena, writer, index);
                index += 1;
            },
            .thinking => |thinking| {
                var block: std.json.ObjectMap = .empty;
                try ir.put(&block, arena, "type", .{ .string = "thinking" });
                try ir.put(&block, arena, "thinking", .{ .string = "" });
                try emitBlockStart(arena, writer, index, block);
                try emitBlockDelta(arena, writer, index, "thinking_delta", "thinking", thinking.text);
                try emitBlockStop(arena, writer, index);
                index += 1;
            },
            .tool_call => |call| {
                var block: std.json.ObjectMap = .empty;
                try ir.put(&block, arena, "type", .{ .string = "tool_use" });
                try ir.put(&block, arena, "id", .{ .string = call.id });
                try ir.put(&block, arena, "name", .{ .string = call.name });
                try ir.put(&block, arena, "input", .{ .object = .empty });
                try emitBlockStart(arena, writer, index, block);
                try emitBlockDelta(arena, writer, index, "input_json_delta", "partial_json", call.args);
                try emitBlockStop(arena, writer, index);
                index += 1;
            },
            else => {},
        }
    }

    var delta: std.json.ObjectMap = .empty;
    try ir.put(&delta, arena, "stop_reason", .{ .string = anthropicStop(result.stop) });
    try ir.put(&delta, arena, "stop_sequence", .null);
    var message_delta: std.json.ObjectMap = .empty;
    try ir.put(&message_delta, arena, "type", .{ .string = "message_delta" });
    try ir.put(&message_delta, arena, "delta", .{ .object = delta });
    try ir.put(&message_delta, arena, "usage", .{ .object = usageObject(arena, result.usage) });
    try emitAnthropic(arena, writer, "message_delta", .{ .object = message_delta });

    var stop: std.json.ObjectMap = .empty;
    try ir.put(&stop, arena, "type", .{ .string = "message_stop" });
    try emitAnthropic(arena, writer, "message_stop", .{ .object = stop });
}

/// Emit a complete Chat Completions SSE for a non-streamed result.
pub fn writeChatResultSse(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    result: ir.Result,
    model: []const u8,
    created: i64,
) !void {
    var index: i64 = 0;
    var first: std.json.ObjectMap = .empty;
    try ir.put(&first, arena, "role", .{ .string = "assistant" });
    try ir.put(&first, arena, "content", .{ .string = "" });
    try emitChat(arena, writer, result, model, created, .{ .object = first }, null, null);

    for (result.parts) |part| {
        switch (part) {
            .text => |text| {
                if (text.len == 0) continue;
                var delta: std.json.ObjectMap = .empty;
                try ir.put(&delta, arena, "content", .{ .string = text });
                try emitChat(arena, writer, result, model, created, .{ .object = delta }, null, null);
            },
            .thinking => |thinking| {
                if (thinking.text.len == 0) continue;
                var delta: std.json.ObjectMap = .empty;
                try ir.put(&delta, arena, "reasoning_content", .{ .string = thinking.text });
                try emitChat(arena, writer, result, model, created, .{ .object = delta }, null, null);
            },
            .tool_call => |call| {
                var call_start: std.json.ObjectMap = .empty;
                try ir.put(&call_start, arena, "index", .{ .integer = index });
                try ir.put(&call_start, arena, "id", .{ .string = call.id });
                try ir.put(&call_start, arena, "type", .{ .string = "function" });
                var function: std.json.ObjectMap = .empty;
                try ir.put(&function, arena, "name", .{ .string = call.name });
                try ir.put(&function, arena, "arguments", .{ .string = "" });
                try ir.put(&call_start, arena, "function", .{ .object = function });
                var call_delta: std.json.ObjectMap = .empty;
                var calls = ir.emptyArray(arena);
                try calls.append(.{ .object = call_start });
                try ir.put(&call_delta, arena, "tool_calls", .{ .array = calls });
                try emitChat(arena, writer, result, model, created, .{ .object = call_delta }, null, null);

                var args_delta: std.json.ObjectMap = .empty;
                try ir.put(&args_delta, arena, "index", .{ .integer = index });
                var args_function: std.json.ObjectMap = .empty;
                try ir.put(&args_function, arena, "arguments", .{ .string = call.args });
                try ir.put(&args_delta, arena, "function", .{ .object = args_function });
                var args_calls = ir.emptyArray(arena);
                try args_calls.append(.{ .object = args_delta });
                var args_container: std.json.ObjectMap = .empty;
                try ir.put(&args_container, arena, "tool_calls", .{ .array = args_calls });
                try emitChat(arena, writer, result, model, created, .{ .object = args_container }, null, null);
                index += 1;
            },
            else => {},
        }
    }

    const empty: std.json.ObjectMap = .empty;
    try emitChat(arena, writer, result, model, created, .{ .object = empty }, chatStop(result.stop), null);
    try emitChat(arena, writer, result, model, created, .null, null, .{ .object = chatUsageObject(arena, result.usage) });
    try writeEvent(writer, null, "[DONE]");
}

fn emitAnthropic(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    name: []const u8,
    value: std.json.Value,
) !void {
    const data = try std.json.Stringify.valueAlloc(arena, value, .{});
    try writeEvent(writer, name, data);
}

fn emitBlockStart(arena: std.mem.Allocator, writer: *std.Io.Writer, index: i64, block: std.json.ObjectMap) !void {
    var object: std.json.ObjectMap = .empty;
    try ir.put(&object, arena, "type", .{ .string = "content_block_start" });
    try ir.put(&object, arena, "index", .{ .integer = index });
    try ir.put(&object, arena, "content_block", .{ .object = block });
    try emitAnthropic(arena, writer, "content_block_start", .{ .object = object });
}

fn emitBlockDelta(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    index: i64,
    kind: []const u8,
    field: []const u8,
    text: []const u8,
) !void {
    var delta: std.json.ObjectMap = .empty;
    try ir.put(&delta, arena, "type", .{ .string = kind });
    try ir.put(&delta, arena, field, .{ .string = text });
    var object: std.json.ObjectMap = .empty;
    try ir.put(&object, arena, "type", .{ .string = "content_block_delta" });
    try ir.put(&object, arena, "index", .{ .integer = index });
    try ir.put(&object, arena, "delta", .{ .object = delta });
    try emitAnthropic(arena, writer, "content_block_delta", .{ .object = object });
}

fn emitBlockStop(arena: std.mem.Allocator, writer: *std.Io.Writer, index: i64) !void {
    var object: std.json.ObjectMap = .empty;
    try ir.put(&object, arena, "type", .{ .string = "content_block_stop" });
    try ir.put(&object, arena, "index", .{ .integer = index });
    try emitAnthropic(arena, writer, "content_block_stop", .{ .object = object });
}

fn emitChat(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    result: ir.Result,
    model: []const u8,
    created: i64,
    delta: std.json.Value,
    finish: ?[]const u8,
    usage: ?std.json.Value,
) !void {
    var chunk: std.json.ObjectMap = .empty;
    try ir.put(&chunk, arena, "id", .{ .string = if (result.id.len > 0) result.id else "chatcmpl-cabz" });
    try ir.put(&chunk, arena, "object", .{ .string = "chat.completion.chunk" });
    try ir.put(&chunk, arena, "created", .{ .integer = created });
    try ir.put(&chunk, arena, "model", .{ .string = model });

    var choices = ir.emptyArray(arena);
    if (delta != .null) {
        var choice: std.json.ObjectMap = .empty;
        try ir.put(&choice, arena, "index", .{ .integer = 0 });
        try ir.put(&choice, arena, "delta", delta);
        if (finish) |reason| {
            try ir.put(&choice, arena, "finish_reason", .{ .string = reason });
        } else {
            try ir.put(&choice, arena, "finish_reason", .null);
        }
        try choices.append(.{ .object = choice });
    }
    try ir.put(&chunk, arena, "choices", .{ .array = choices });
    if (usage) |value| {
        try ir.put(&chunk, arena, "usage", value);
    } else {
        try ir.put(&chunk, arena, "usage", .null);
    }
    const root: std.json.Value = .{ .object = chunk };
    const data = try std.json.Stringify.valueAlloc(arena, root, .{});
    try writeEvent(writer, null, data);
}

const responses_mod = @import("responses.zig");

/// OpenAI Chat Completions SSE -> OpenAI Responses SSE.
pub const ChatToResponses = struct {
    allocator: std.mem.Allocator,
    line_buffer: std.ArrayList(u8) = .empty,
    sink: responses_mod.Sink,
    usage: usage_mod.Usage = .{},
    stop: []const u8 = "",
    finished: bool = false,

    pub fn init(allocator: std.mem.Allocator, writer: *std.Io.Writer) ChatToResponses {
        return .{
            .allocator = allocator,
            .sink = responses_mod.Sink.init(allocator, writer),
        };
    }

    pub fn deinit(self: *ChatToResponses) void {
        self.line_buffer.deinit(self.allocator);
        self.sink.deinit();
    }

    pub fn feed(self: *ChatToResponses, chunk: []const u8, writer: *std.Io.Writer) Error!void {
        self.sink.writer = writer;
        try self.line_buffer.appendSlice(self.allocator, chunk);
        while (std.mem.findScalar(u8, self.line_buffer.items, '\n')) |index| {
            const line = self.line_buffer.items[0..index];
            try self.processLine(line);
            const rest = self.line_buffer.items[index + 1 ..];
            std.mem.copyForwards(u8, self.line_buffer.items[0..rest.len], rest);
            self.line_buffer.items.len = rest.len;
        }
    }

    pub fn finish(self: *ChatToResponses, writer: *std.Io.Writer) Error!void {
        self.sink.writer = writer;
        if (self.line_buffer.items.len > 0) {
            try self.processLine(self.line_buffer.items);
            self.line_buffer.clearRetainingCapacity();
        }
        try self.end();
    }

    fn end(self: *ChatToResponses) Error!void {
        if (self.finished) return;
        self.finished = true;
        try self.sink.end(self.stop, self.usage);
    }

    fn processLine(self: *ChatToResponses, raw: []const u8) Error!void {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (!std.mem.startsWith(u8, line, "data:")) return;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (data.len == 0) return;
        if (std.mem.eql(u8, data, "[DONE]")) {
            try self.end();
            return;
        }

        const root = std.json.parseFromSliceLeaky(std.json.Value, self.allocator, data, .{
            .parse_numbers = false,
        }) catch return;
        const object = ir.asObject(root) orelse return;

        try self.sink.start(ir.getString(object, "model"), ir.getString(object, "id"));
        if (object.get("usage")) |usage_value| {
            if (ir.asObject(usage_value)) |usage| {
                self.usage.output_tokens = @max(self.usage.output_tokens, ir.getInt(usage, "completion_tokens"));
                if (usage.get("prompt_tokens_details")) |details_value| {
                    if (ir.asObject(details_value)) |details| {
                        self.usage.cache_read_tokens = @max(self.usage.cache_read_tokens, ir.getInt(details, "cached_tokens"));
                        self.usage.cache_creation_tokens = @max(self.usage.cache_creation_tokens, ir.getInt(details, "cache_write_tokens"));
                    }
                }
                const prompt = ir.getInt(usage, "prompt_tokens");
                self.usage.input_tokens = @max(self.usage.input_tokens, @max(prompt - self.usage.cache_read_tokens - self.usage.cache_creation_tokens, 0));
            }
        }

        const choices = if (object.get("choices")) |choices_value| ir.asArray(choices_value) else null;
        if (choices == null or choices.?.items.len == 0) return;
        const choice = ir.asObject(choices.?.items[0]) orelse return;

        if (choice.get("delta")) |delta_value| {
            const delta = ir.asObject(delta_value) orelse return;
            const reasoning = ir.getString(delta, "reasoning_content");
            if (reasoning.len > 0) try self.sink.thinkDelta(reasoning);
            const content = ir.getString(delta, "content");
            if (content.len > 0) try self.sink.textDelta(content);
            if (delta.get("tool_calls")) |calls_value| {
                if (ir.asArray(calls_value)) |calls| {
                    for (calls.items) |call_value| {
                        const call = ir.asObject(call_value) orelse continue;
                        const id = ir.getString(call, "id");
                        const function = ir.asObject(call.get("function") orelse .null) orelse continue;
                        const name = ir.getString(function, "name");
                        if (id.len > 0 or name.len > 0) {
                            try self.sink.toolStart(id, name);
                        }
                        const args = ir.getString(function, "arguments");
                        if (args.len > 0) try self.sink.toolArgs(args);
                    }
                }
            }
        }

        const finish_reason = ir.getString(choice, "finish_reason");
        if (finish_reason.len > 0) self.stop = finish_reason;
    }
};

/// Anthropic Messages SSE -> OpenAI Responses SSE.
pub const AnthropicToResponses = struct {
    allocator: std.mem.Allocator,
    line_buffer: std.ArrayList(u8) = .empty,
    sink: responses_mod.Sink,
    usage: usage_mod.Usage = .{},
    stop: []const u8 = "",
    finished: bool = false,

    pub fn init(allocator: std.mem.Allocator, writer: *std.Io.Writer) AnthropicToResponses {
        return .{
            .allocator = allocator,
            .sink = responses_mod.Sink.init(allocator, writer),
        };
    }

    pub fn deinit(self: *AnthropicToResponses) void {
        self.line_buffer.deinit(self.allocator);
        self.sink.deinit();
    }

    pub fn feed(self: *AnthropicToResponses, chunk: []const u8, writer: *std.Io.Writer) Error!void {
        self.sink.writer = writer;
        try self.line_buffer.appendSlice(self.allocator, chunk);
        while (std.mem.findScalar(u8, self.line_buffer.items, '\n')) |index| {
            const line = self.line_buffer.items[0..index];
            try self.processLine(line);
            const rest = self.line_buffer.items[index + 1 ..];
            std.mem.copyForwards(u8, self.line_buffer.items[0..rest.len], rest);
            self.line_buffer.items.len = rest.len;
        }
    }

    pub fn finish(self: *AnthropicToResponses, writer: *std.Io.Writer) Error!void {
        self.sink.writer = writer;
        if (self.line_buffer.items.len > 0) {
            try self.processLine(self.line_buffer.items);
            self.line_buffer.clearRetainingCapacity();
        }
        try self.end();
    }

    fn end(self: *AnthropicToResponses) Error!void {
        if (self.finished) return;
        self.finished = true;
        try self.sink.end(self.stop, self.usage);
    }

    fn processLine(self: *AnthropicToResponses, raw: []const u8) Error!void {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (!std.mem.startsWith(u8, line, "data:")) return;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (data.len == 0) return;

        const root = std.json.parseFromSliceLeaky(std.json.Value, self.allocator, data, .{
            .parse_numbers = false,
        }) catch return;
        const object = ir.asObject(root) orelse return;
        const kind = ir.getString(object, "type");

        if (std.mem.eql(u8, kind, "message_start")) {
            if (object.get("message")) |message_value| {
                if (ir.asObject(message_value)) |message| {
                    try self.sink.start(ir.getString(message, "model"), ir.getString(message, "id"));
                    if (message.get("usage")) |usage_value| {
                        if (ir.asObject(usage_value)) |usage| self.readUsage(usage);
                    }
                }
            }
            return;
        }

        if (std.mem.eql(u8, kind, "content_block_start")) {
            if (object.get("content_block")) |block_value| {
                if (ir.asObject(block_value)) |block| {
                    if (std.mem.eql(u8, ir.getString(block, "type"), "tool_use")) {
                        try self.sink.toolStart(ir.getString(block, "id"), ir.getString(block, "name"));
                    }
                }
            }
            return;
        }

        if (std.mem.eql(u8, kind, "content_block_delta")) {
            if (object.get("delta")) |delta_value| {
                if (ir.asObject(delta_value)) |delta| {
                    const delta_kind = ir.getString(delta, "type");
                    if (std.mem.eql(u8, delta_kind, "text_delta")) {
                        try self.sink.textDelta(ir.getString(delta, "text"));
                    } else if (std.mem.eql(u8, delta_kind, "thinking_delta")) {
                        try self.sink.thinkDelta(ir.getString(delta, "thinking"));
                    } else if (std.mem.eql(u8, delta_kind, "input_json_delta")) {
                        try self.sink.toolArgs(ir.getString(delta, "partial_json"));
                    }
                }
            }
            return;
        }

        if (std.mem.eql(u8, kind, "message_delta")) {
            if (object.get("delta")) |delta_value| {
                if (ir.asObject(delta_value)) |delta| self.stop = ir.getString(delta, "stop_reason");
            }
            if (object.get("usage")) |usage_value| {
                if (ir.asObject(usage_value)) |usage| self.readUsage(usage);
            }
            return;
        }

        if (std.mem.eql(u8, kind, "message_stop")) {
            try self.end();
            return;
        }
    }

    fn readUsage(self: *AnthropicToResponses, usage: std.json.ObjectMap) void {
        self.usage.input_tokens = @max(self.usage.input_tokens, ir.getInt(usage, "input_tokens"));
        self.usage.output_tokens = @max(self.usage.output_tokens, ir.getInt(usage, "output_tokens"));
        self.usage.cache_read_tokens = @max(self.usage.cache_read_tokens, ir.getInt(usage, "cache_read_input_tokens"));
        self.usage.cache_creation_tokens = @max(self.usage.cache_creation_tokens, ir.getInt(usage, "cache_creation_input_tokens"));
    }
};
/// OpenAI Responses SSE -> Anthropic Messages SSE.
pub const ResponsesToAnthropic = struct {
    allocator: std.mem.Allocator,
    line_buffer: std.ArrayList(u8) = .empty,
    usage: usage_mod.Usage = .{},
    started: bool = false,
    finished: bool = false,
    open: Block = .none,
    open_index: i64 = 0,
    next_index: i64 = 0,
    stop: []const u8 = "",

    pub fn init(allocator: std.mem.Allocator) ResponsesToAnthropic {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ResponsesToAnthropic) void {
        self.line_buffer.deinit(self.allocator);
    }

    pub fn feed(self: *ResponsesToAnthropic, chunk: []const u8, writer: *std.Io.Writer) Error!void {
        try self.line_buffer.appendSlice(self.allocator, chunk);
        while (std.mem.findScalar(u8, self.line_buffer.items, '\n')) |index| {
            const line = self.line_buffer.items[0..index];
            try self.processLine(line, writer);
            const rest = self.line_buffer.items[index + 1 ..];
            std.mem.copyForwards(u8, self.line_buffer.items[0..rest.len], rest);
            self.line_buffer.items.len = rest.len;
        }
    }

    pub fn finish(self: *ResponsesToAnthropic, writer: *std.Io.Writer) Error!void {
        if (self.line_buffer.items.len > 0) {
            try self.processLine(self.line_buffer.items, writer);
            self.line_buffer.clearRetainingCapacity();
        }
        try self.end(writer);
    }

    fn processLine(self: *ResponsesToAnthropic, raw: []const u8, writer: *std.Io.Writer) Error!void {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (!std.mem.startsWith(u8, line, "data:")) return;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (data.len == 0) return;

        const root = std.json.parseFromSliceLeaky(std.json.Value, self.allocator, data, .{
            .parse_numbers = false,
        }) catch return;
        const object = ir.asObject(root) orelse return;
        const kind = ir.getString(object, "type");

        if (std.mem.eql(u8, kind, "response.created") or std.mem.eql(u8, kind, "response.in_progress")) {
            if (object.get("response")) |response_value| {
                if (ir.asObject(response_value)) |response| {
                    try self.start(writer, ir.getString(response, "id"), ir.getString(response, "model"));
                    self.readUsage(response);
                }
            }
            return;
        }

        if (std.mem.eql(u8, kind, "response.output_item.added")) {
            if (object.get("item")) |item_value| {
                if (ir.asObject(item_value)) |item| {
                    if (std.mem.eql(u8, ir.getString(item, "type"), "function_call")) {
                        try self.toolStart(writer, ir.getString(item, "call_id"), ir.getString(item, "name"));
                    }
                }
            }
            return;
        }

        if (std.mem.eql(u8, kind, "response.output_text.delta")) {
            try self.ensureBlock(writer, .text);
            try self.delta(writer, "text_delta", "text", ir.getString(object, "delta"));
            return;
        }

        if (std.mem.eql(u8, kind, "response.reasoning_summary_text.delta") or
            std.mem.eql(u8, kind, "response.reasoning_text.delta"))
        {
            try self.ensureBlock(writer, .thinking);
            try self.delta(writer, "thinking_delta", "thinking", ir.getString(object, "delta"));
            return;
        }

        if (std.mem.eql(u8, kind, "response.function_call_arguments.delta")) {
            const delta_text = ir.getString(object, "delta");
            if (delta_text.len > 0 and self.open == .tool) {
                try self.delta(writer, "input_json_delta", "partial_json", delta_text);
            }
            return;
        }

        if (std.mem.eql(u8, kind, "response.output_item.done")) {
            try self.closeBlock(writer);
            return;
        }

        if (std.mem.eql(u8, kind, "response.completed") or std.mem.eql(u8, kind, "response.incomplete")) {
            if (object.get("response")) |response_value| {
                if (ir.asObject(response_value)) |response| {
                    self.readUsage(response);
                    if (response.get("incomplete_details")) |details_value| {
                        if (ir.asObject(details_value)) |details| {
                            const reason = ir.getString(details, "reason");
                            if (std.mem.eql(u8, reason, "max_output_tokens")) self.stop = "max_tokens";
                            if (std.mem.eql(u8, reason, "content_filter")) self.stop = "content_filter";
                        }
                    }
                }
            }
            try self.end(writer);
            return;
        }
    }

    fn start(self: *ResponsesToAnthropic, writer: *std.Io.Writer, id: []const u8, model: []const u8) Error!void {
        if (self.started) return;
        self.started = true;
        const arena = self.allocator;
        const message_id = if (id.len == 0)
            "msg_cabz"
        else if (std.mem.startsWith(u8, id, "msg_"))
            id
        else if (std.mem.startsWith(u8, id, "resp_"))
            try std.fmt.allocPrint(arena, "msg_{s}", .{id["resp_".len..]})
        else
            try std.fmt.allocPrint(arena, "msg_{s}", .{id});

        var message: std.json.ObjectMap = .empty;
        try ir.put(&message, arena, "id", .{ .string = message_id });
        try ir.put(&message, arena, "type", .{ .string = "message" });
        try ir.put(&message, arena, "role", .{ .string = "assistant" });
        try ir.put(&message, arena, "model", .{ .string = model });
        try ir.put(&message, arena, "content", .{ .array = ir.emptyArray(arena) });
        try ir.put(&message, arena, "stop_reason", .null);
        try ir.put(&message, arena, "stop_sequence", .null);
        try ir.put(&message, arena, "usage", .{ .object = usageObject(arena, self.usage) });
        var object: std.json.ObjectMap = .empty;
        try ir.put(&object, arena, "type", .{ .string = "message_start" });
        try ir.put(&object, arena, "message", .{ .object = message });
        try emitAnthropic(arena, writer, "message_start", .{ .object = object });
    }

    fn ensureBlock(self: *ResponsesToAnthropic, writer: *std.Io.Writer, block: Block) Error!void {
        if (self.open == block) return;
        try self.closeBlock(writer);
        const arena = self.allocator;
        self.open = block;
        self.open_index = self.next_index;
        self.next_index += 1;
        var content_block: std.json.ObjectMap = .empty;
        try ir.put(&content_block, arena, "type", .{ .string = if (block == .text) "text" else "thinking" });
        try ir.put(&content_block, arena, if (block == .text) "text" else "thinking", .{ .string = "" });
        try emitBlockStart(arena, writer, self.open_index, content_block);
    }

    fn toolStart(self: *ResponsesToAnthropic, writer: *std.Io.Writer, call_id: []const u8, name: []const u8) Error!void {
        try self.closeBlock(writer);
        if (!self.started) try self.start(writer, "", "");
        const arena = self.allocator;
        self.open = .tool;
        self.open_index = self.next_index;
        self.next_index += 1;
        var block: std.json.ObjectMap = .empty;
        try ir.put(&block, arena, "type", .{ .string = "tool_use" });
        try ir.put(&block, arena, "id", .{ .string = call_id });
        try ir.put(&block, arena, "name", .{ .string = name });
        try ir.put(&block, arena, "input", .{ .object = .empty });
        try emitBlockStart(arena, writer, self.open_index, block);
    }

    fn closeBlock(self: *ResponsesToAnthropic, writer: *std.Io.Writer) Error!void {
        if (self.open == .none) return;
        try emitBlockStop(self.allocator, writer, self.open_index);
        self.open = .none;
    }

    fn delta(
        self: *ResponsesToAnthropic,
        writer: *std.Io.Writer,
        kind: []const u8,
        field: []const u8,
        text: []const u8,
    ) Error!void {
        if (text.len == 0) return;
        try emitBlockDelta(self.allocator, writer, self.open_index, kind, field, text);
    }

    fn end(self: *ResponsesToAnthropic, writer: *std.Io.Writer) Error!void {
        if (self.finished) return;
        if (!self.started) try self.start(writer, "", "");
        self.finished = true;
        try self.closeBlock(writer);
        const arena = self.allocator;
        var delta_object: std.json.ObjectMap = .empty;
        try ir.put(&delta_object, arena, "stop_reason", .{ .string = anthropicStop(self.stop) });
        try ir.put(&delta_object, arena, "stop_sequence", .null);
        var message_delta: std.json.ObjectMap = .empty;
        try ir.put(&message_delta, arena, "type", .{ .string = "message_delta" });
        try ir.put(&message_delta, arena, "delta", .{ .object = delta_object });
        try ir.put(&message_delta, arena, "usage", .{ .object = usageObject(arena, self.usage) });
        try emitAnthropic(arena, writer, "message_delta", .{ .object = message_delta });
        var stop: std.json.ObjectMap = .empty;
        try ir.put(&stop, arena, "type", .{ .string = "message_stop" });
        try emitAnthropic(arena, writer, "message_stop", .{ .object = stop });
    }

    fn readUsage(self: *ResponsesToAnthropic, response: std.json.ObjectMap) void {
        if (response.get("usage")) |usage_value| {
            if (ir.asObject(usage_value)) |usage| {
                self.usage.input_tokens = @max(self.usage.input_tokens, ir.getInt(usage, "input_tokens"));
                self.usage.output_tokens = @max(self.usage.output_tokens, ir.getInt(usage, "output_tokens"));
                if (usage.get("input_tokens_details")) |details_value| {
                    if (ir.asObject(details_value)) |details| {
                        self.usage.cache_read_tokens = @max(self.usage.cache_read_tokens, ir.getInt(details, "cached_tokens"));
                    }
                }
            }
        }
    }
};

/// OpenAI Responses SSE -> OpenAI Chat Completions SSE.
pub const ResponsesToChat = struct {
    allocator: std.mem.Allocator,
    line_buffer: std.ArrayList(u8) = .empty,
    usage: usage_mod.Usage = .{},
    started: bool = false,
    finished: bool = false,
    id: []const u8 = "chatcmpl-cabz",
    model: []const u8 = "",
    stop: []const u8 = "",
    tool_index: i64 = 0,

    pub fn init(allocator: std.mem.Allocator) ResponsesToChat {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ResponsesToChat) void {
        self.line_buffer.deinit(self.allocator);
    }

    pub fn feed(self: *ResponsesToChat, chunk: []const u8, writer: *std.Io.Writer) Error!void {
        try self.line_buffer.appendSlice(self.allocator, chunk);
        while (std.mem.findScalar(u8, self.line_buffer.items, '\n')) |index| {
            const line = self.line_buffer.items[0..index];
            try self.processLine(line, writer);
            const rest = self.line_buffer.items[index + 1 ..];
            std.mem.copyForwards(u8, self.line_buffer.items[0..rest.len], rest);
            self.line_buffer.items.len = rest.len;
        }
    }

    pub fn finish(self: *ResponsesToChat, writer: *std.Io.Writer) Error!void {
        if (self.line_buffer.items.len > 0) {
            try self.processLine(self.line_buffer.items, writer);
            self.line_buffer.clearRetainingCapacity();
        }
        try self.end(writer);
    }

    fn processLine(self: *ResponsesToChat, raw: []const u8, writer: *std.Io.Writer) Error!void {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (!std.mem.startsWith(u8, line, "data:")) return;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (data.len == 0) return;

        const root = std.json.parseFromSliceLeaky(std.json.Value, self.allocator, data, .{
            .parse_numbers = false,
        }) catch return;
        const object = ir.asObject(root) orelse return;
        const kind = ir.getString(object, "type");

        if (std.mem.eql(u8, kind, "response.created") or std.mem.eql(u8, kind, "response.in_progress")) {
            if (object.get("response")) |response_value| {
                if (ir.asObject(response_value)) |response| {
                    const id = ir.getString(response, "id");
                    const model = ir.getString(response, "model");
                    if (model.len > 0) self.model = try self.allocator.dupe(u8, model);
                    if (id.len > 0) {
                        self.id = if (std.mem.startsWith(u8, id, "resp_"))
                            try std.fmt.allocPrint(self.allocator, "chatcmpl-{s}", .{id["resp_".len..]})
                        else
                            try std.fmt.allocPrint(self.allocator, "chatcmpl-{s}", .{id});
                    }
                    try self.start(writer);
                }
            }
            return;
        }

        if (std.mem.eql(u8, kind, "response.output_item.added")) {
            if (object.get("item")) |item_value| {
                if (ir.asObject(item_value)) |item| {
                    if (std.mem.eql(u8, ir.getString(item, "type"), "function_call")) {
                        var call: std.json.ObjectMap = .empty;
                        try ir.put(&call, self.allocator, "index", .{ .integer = self.tool_index });
                        try ir.put(&call, self.allocator, "id", .{ .string = ir.getString(item, "call_id") });
                        try ir.put(&call, self.allocator, "type", .{ .string = "function" });
                        var function: std.json.ObjectMap = .empty;
                        try ir.put(&function, self.allocator, "name", .{ .string = ir.getString(item, "name") });
                        try ir.put(&function, self.allocator, "arguments", .{ .string = "" });
                        try ir.put(&call, self.allocator, "function", .{ .object = function });
                        var delta: std.json.ObjectMap = .empty;
                        var calls = ir.emptyArray(self.allocator);
                        try calls.append(.{ .object = call });
                        try ir.put(&delta, self.allocator, "tool_calls", .{ .array = calls });
                        try self.emitChunk(writer, .{ .object = delta }, null, null);
                    }
                }
            }
            return;
        }

        if (std.mem.eql(u8, kind, "response.output_text.delta")) {
            try self.emitText(writer, "content", ir.getString(object, "delta"));
            return;
        }

        if (std.mem.eql(u8, kind, "response.reasoning_summary_text.delta") or
            std.mem.eql(u8, kind, "response.reasoning_text.delta"))
        {
            try self.emitText(writer, "reasoning_content", ir.getString(object, "delta"));
            return;
        }

        if (std.mem.eql(u8, kind, "response.function_call_arguments.delta")) {
            const args = ir.getString(object, "delta");
            if (args.len > 0) {
                var call: std.json.ObjectMap = .empty;
                try ir.put(&call, self.allocator, "index", .{ .integer = self.tool_index });
                var function: std.json.ObjectMap = .empty;
                try ir.put(&function, self.allocator, "arguments", .{ .string = args });
                try ir.put(&call, self.allocator, "function", .{ .object = function });
                var delta: std.json.ObjectMap = .empty;
                var calls = ir.emptyArray(self.allocator);
                try calls.append(.{ .object = call });
                try ir.put(&delta, self.allocator, "tool_calls", .{ .array = calls });
                try self.emitChunk(writer, .{ .object = delta }, null, null);
            }
            return;
        }

        if (std.mem.eql(u8, kind, "response.output_item.done")) {
            if (object.get("item")) |item_value| {
                if (ir.asObject(item_value)) |item| {
                    if (std.mem.eql(u8, ir.getString(item, "type"), "function_call")) self.tool_index += 1;
                }
            }
            return;
        }

        if (std.mem.eql(u8, kind, "response.completed") or std.mem.eql(u8, kind, "response.incomplete")) {
            if (object.get("response")) |response_value| {
                if (ir.asObject(response_value)) |response| {
                    self.readUsage(response);
                    if (response.get("incomplete_details")) |details_value| {
                        if (ir.asObject(details_value)) |details| {
                            const reason = ir.getString(details, "reason");
                            if (std.mem.eql(u8, reason, "max_output_tokens")) self.stop = "length";
                            if (std.mem.eql(u8, reason, "content_filter")) self.stop = "content_filter";
                        }
                    }
                }
            }
            try self.end(writer);
            return;
        }
    }

    fn start(self: *ResponsesToChat, writer: *std.Io.Writer) Error!void {
        if (self.started) return;
        self.started = true;
        const arena = self.allocator;
        var delta: std.json.ObjectMap = .empty;
        try ir.put(&delta, arena, "role", .{ .string = "assistant" });
        try ir.put(&delta, arena, "content", .{ .string = "" });
        try self.emitChunk(writer, .{ .object = delta }, null, null);
    }

    fn emitText(self: *ResponsesToChat, writer: *std.Io.Writer, field: []const u8, text: []const u8) Error!void {
        if (text.len == 0) return;
        var delta: std.json.ObjectMap = .empty;
        try ir.put(&delta, self.allocator, field, .{ .string = text });
        try self.emitChunk(writer, .{ .object = delta }, null, null);
    }

    fn emitChunk(
        self: *ResponsesToChat,
        writer: *std.Io.Writer,
        delta: std.json.Value,
        finish_reason: ?[]const u8,
        usage: ?std.json.Value,
    ) Error!void {
        const arena = self.allocator;
        var chunk: std.json.ObjectMap = .empty;
        try ir.put(&chunk, arena, "id", .{ .string = self.id });
        try ir.put(&chunk, arena, "object", .{ .string = "chat.completion.chunk" });
        try ir.put(&chunk, arena, "created", .{ .integer = 0 });
        try ir.put(&chunk, arena, "model", .{ .string = self.model });
        var choices = ir.emptyArray(arena);
        if (delta != .null) {
            var choice: std.json.ObjectMap = .empty;
            try ir.put(&choice, arena, "index", .{ .integer = 0 });
            try ir.put(&choice, arena, "delta", delta);
            if (finish_reason) |reason| {
                try ir.put(&choice, arena, "finish_reason", .{ .string = reason });
            } else {
                try ir.put(&choice, arena, "finish_reason", .null);
            }
            try choices.append(.{ .object = choice });
        }
        try ir.put(&chunk, arena, "choices", .{ .array = choices });
        if (usage) |value| {
            try ir.put(&chunk, arena, "usage", value);
        } else {
            try ir.put(&chunk, arena, "usage", .null);
        }
        const root: std.json.Value = .{ .object = chunk };
        const data = try std.json.Stringify.valueAlloc(arena, root, .{});
        try writeEvent(writer, null, data);
    }

    fn end(self: *ResponsesToChat, writer: *std.Io.Writer) Error!void {
        if (self.finished) return;
        if (!self.started) try self.start(writer);
        self.finished = true;
        const empty: std.json.ObjectMap = .empty;
        try self.emitChunk(writer, .{ .object = empty }, chatStop(self.stop), null);
        const usage_object = chatUsageObject(self.allocator, self.usage);
        try self.emitChunk(writer, .null, null, .{ .object = usage_object });
        try writeEvent(writer, null, "[DONE]");
    }

    fn readUsage(self: *ResponsesToChat, response: std.json.ObjectMap) void {
        if (response.get("usage")) |usage_value| {
            if (ir.asObject(usage_value)) |usage| {
                self.usage.input_tokens = @max(self.usage.input_tokens, ir.getInt(usage, "input_tokens"));
                self.usage.output_tokens = @max(self.usage.output_tokens, ir.getInt(usage, "output_tokens"));
                if (usage.get("input_tokens_details")) |details_value| {
                    if (ir.asObject(details_value)) |details| {
                        self.usage.cache_read_tokens = @max(self.usage.cache_read_tokens, ir.getInt(details, "cached_tokens"));
                    }
                }
            }
        }
    }
};
