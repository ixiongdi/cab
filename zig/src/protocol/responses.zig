//! OpenAI Responses API: request reader/builder, non-streaming renderer, and
//! the Responses SSE sink used when a Responses client talks to an Anthropic
//! or Chat upstream. Shaped after Magpie's `responses.go` (MIT) for the common
//! Codex messages, function calls, reasoning summaries, and usage.

const std = @import("std");
const ir = @import("ir.zig");
const usage_mod = @import("../usage.zig");

pub fn read(arena: std.mem.Allocator, root: std.json.Value) ir.ReadError!ir.Request {
    const object = ir.asObject(root) orelse return error.InvalidRequest;
    var request: ir.Request = .{
        .model = ir.getString(object, "model"),
        .system = ir.getString(object, "instructions"),
        .max_tokens = ir.getInt(object, "max_output_tokens"),
        .temperature = ir.getFloat(object, "temperature"),
        .top_p = ir.getFloat(object, "top_p"),
        .stream = ir.getBool(object, "stream"),
    };
    if (object.get("reasoning")) |reasoning_value| {
        if (ir.asObject(reasoning_value)) |reasoning| {
            request.effort = ir.getString(reasoning, "effort");
            request.thinking = request.effort.len > 0 and !std.mem.eql(u8, request.effort, "none");
            request.think_off = std.mem.eql(u8, request.effort, "none");
        }
    }

    var messages = std.ArrayList(ir.Message).empty;
    if (object.get("input")) |input_value| {
        switch (input_value) {
            .string => |text| {
                if (text.len > 0) {
                    try messages.append(arena, .{ .role = .user, .parts = try arena.dupe(ir.Part, &.{.{ .text = text }}) });
                }
            },
            .array => |items| {
                for (items.items) |item_value| {
                    const item = ir.asObject(item_value) orelse continue;
                    const kind = ir.getString(item, "type");
                    const role = ir.getString(item, "role");

                    if (std.mem.eql(u8, kind, "message") or (kind.len == 0 and role.len > 0)) {
                        var parts = std.ArrayList(ir.Part).empty;
                        try readContent(arena, item.get("content") orelse .null, &parts);
                        if (std.mem.eql(u8, role, "assistant")) {
                            try messages.append(arena, .{ .role = .assistant, .parts = parts.items });
                        } else if (std.mem.eql(u8, role, "system") or std.mem.eql(u8, role, "developer")) {
                            // A system item inside input stays in place as a
                            // user-visible reminder, as Magpie does after the
                            // conversation has started.
                            var text = std.ArrayList(u8).empty;
                            for (parts.items) |part| {
                                if (part == .text and part.text.len > 0) {
                                    if (text.items.len > 0) try text.appendSlice(arena, "\n\n");
                                    try text.appendSlice(arena, part.text);
                                }
                            }
                            if (text.items.len > 0) {
                                const reminder = try std.fmt.allocPrint(arena, "<system-reminder>\n{s}\n</system-reminder>", .{text.items});
                                try messages.append(arena, .{ .role = .user, .parts = try arena.dupe(ir.Part, &.{.{ .text = reminder }}) });
                            }
                        } else {
                            try messages.append(arena, .{ .role = .user, .parts = parts.items });
                        }
                    } else if (std.mem.eql(u8, kind, "function_call")) {
                        try messages.append(arena, .{ .role = .assistant, .parts = try arena.dupe(ir.Part, &.{.{
                            .tool_call = .{
                                .id = ir.getString(item, "call_id"),
                                .name = ir.getString(item, "name"),
                                .args = ir.getString(item, "arguments"),
                            },
                        }}) });
                    } else if (std.mem.eql(u8, kind, "function_call_output")) {
                        const output = item.get("output") orelse .null;
                        try messages.append(arena, .{ .role = .tool, .parts = try arena.dupe(ir.Part, &.{.{
                            .tool_result = .{
                                .call_id = ir.getString(item, "call_id"),
                                .text = valueText(output),
                            },
                        }}) });
                    } else if (std.mem.eql(u8, kind, "reasoning")) {
                        var summary = std.ArrayList(u8).empty;
                        if (item.get("summary")) |summary_value| {
                            if (ir.asArray(summary_value)) |summary_items| {
                                for (summary_items.items) |summary_item_value| {
                                    const summary_item = ir.asObject(summary_item_value) orelse continue;
                                    const text = ir.getString(summary_item, "text");
                                    if (text.len > 0) try summary.appendSlice(arena, text);
                                }
                            }
                        }
                        if (summary.items.len > 0) {
                            try messages.append(arena, .{ .role = .assistant, .parts = try arena.dupe(ir.Part, &.{.{
                                .thinking = .{ .text = summary.items },
                            }}) });
                        }
                    }
                }
            },
            else => {},
        }
    }
    request.messages = messages.items;

    if (object.get("tools")) |tools_value| {
        if (ir.asArray(tools_value)) |tools| {
            var list = std.ArrayList(ir.Tool).empty;
            for (tools.items) |tool_value| {
                const tool = ir.asObject(tool_value) orelse continue;
                if (!std.mem.eql(u8, ir.getString(tool, "type"), "function")) continue;
                const name = ir.getString(tool, "name");
                if (name.len == 0) continue;
                try list.append(arena, .{
                    .name = name,
                    .description = ir.getString(tool, "description"),
                    .schema = tool.get("parameters"),
                    .strict = ir.getBool(tool, "strict"),
                });
            }
            request.tools = list.items;
        }
    }

    if (object.get("tool_choice")) |choice_value| {
        switch (choice_value) {
            .string => |choice| request.tool_choice = choice,
            .object => |choice| {
                const name = ir.getString(choice, "name");
                if (name.len > 0) {
                    request.tool_choice = try std.fmt.allocPrint(arena, "name:{s}", .{name});
                }
            },
            else => {},
        }
    }

    return request;
}

fn readContent(
    arena: std.mem.Allocator,
    content: std.json.Value,
    parts: *std.ArrayList(ir.Part),
) !void {
    switch (content) {
        .string => |text| if (text.len > 0) try parts.append(arena, .{ .text = text }),
        .array => |items| {
            for (items.items) |item_value| {
                const item = ir.asObject(item_value) orelse continue;
                const kind = ir.getString(item, "type");
                if (std.mem.eql(u8, kind, "input_text") or std.mem.eql(u8, kind, "output_text") or std.mem.eql(u8, kind, "text")) {
                    const text = ir.getString(item, "text");
                    if (text.len > 0) try parts.append(arena, .{ .text = text });
                } else if (std.mem.eql(u8, kind, "input_image")) {
                    if (item.get("image_url")) |image_url| {
                        switch (image_url) {
                            .string => |url| try appendImage(arena, parts, url),
                            .object => |image| try appendImage(arena, parts, ir.getString(image, "url")),
                            else => {},
                        }
                    }
                }
            }
        },
        else => {},
    }
}

fn appendImage(arena: std.mem.Allocator, parts: *std.ArrayList(ir.Part), url: []const u8) !void {
    if (url.len == 0) return;
    if (std.mem.startsWith(u8, url, "data:")) {
        if (std.mem.find(u8, url, ";base64,")) |marker| {
            try parts.append(arena, .{ .image = .{
                .media_type = url["data:".len..marker],
                .data = url[marker + ";base64,".len ..],
            } });
            return;
        }
    }
    try parts.append(arena, .{ .image = .{ .url = url } });
}

fn valueText(value: std.json.Value) []const u8 {
    return switch (value) {
        .string => |text| text,
        .array => |items| blk: {
            for (items.items) |item_value| {
                const item = ir.asObject(item_value) orelse continue;
                const text = ir.getString(item, "text");
                if (text.len > 0) break :blk text;
            }
            break :blk "";
        },
        else => "",
    };
}

pub fn build(
    arena: std.mem.Allocator,
    request: ir.Request,
    model: []const u8,
) !std.json.Value {
    var out: std.json.ObjectMap = .empty;
    try ir.put(&out, arena, "model", .{ .string = model });
    if (request.system.len > 0) try ir.put(&out, arena, "instructions", .{ .string = request.system });

    var input = ir.emptyArray(arena);
    for (request.messages) |message| {
        switch (message.role) {
            .assistant => {
                var text = std.ArrayList(u8).empty;
                for (message.parts) |part| switch (part) {
                    .text => |value| try text.appendSlice(arena, value),
                    .tool_call => |call| {
                        var item: std.json.ObjectMap = .empty;
                        try ir.put(&item, arena, "type", .{ .string = "function_call" });
                        try ir.put(&item, arena, "call_id", .{ .string = call.id });
                        try ir.put(&item, arena, "name", .{ .string = call.name });
                        try ir.put(&item, arena, "arguments", .{ .string = call.args });
                        try input.append(.{ .object = item });
                    },
                    .thinking => |thinking| if (thinking.text.len > 0) {
                        var item: std.json.ObjectMap = .empty;
                        try ir.put(&item, arena, "type", .{ .string = "reasoning" });
                        var summary = ir.emptyArray(arena);
                        var summary_item: std.json.ObjectMap = .empty;
                        try ir.put(&summary_item, arena, "type", .{ .string = "summary_text" });
                        try ir.put(&summary_item, arena, "text", .{ .string = thinking.text });
                        try summary.append(.{ .object = summary_item });
                        try ir.put(&item, arena, "summary", .{ .array = summary });
                        try input.append(.{ .object = item });
                    },
                    else => {},
                };
                if (text.items.len > 0) {
                    var item: std.json.ObjectMap = .empty;
                    try ir.put(&item, arena, "type", .{ .string = "message" });
                    try ir.put(&item, arena, "role", .{ .string = "assistant" });
                    var content = ir.emptyArray(arena);
                    var part: std.json.ObjectMap = .empty;
                    try ir.put(&part, arena, "type", .{ .string = "output_text" });
                    try ir.put(&part, arena, "text", .{ .string = text.items });
                    try content.append(.{ .object = part });
                    try ir.put(&item, arena, "content", .{ .array = content });
                    try input.append(.{ .object = item });
                }
            },
            .user, .tool => {
                for (message.parts) |part| switch (part) {
                    .tool_result => |result| {
                        var item: std.json.ObjectMap = .empty;
                        try ir.put(&item, arena, "type", .{ .string = "function_call_output" });
                        try ir.put(&item, arena, "call_id", .{ .string = result.call_id });
                        try ir.put(&item, arena, "output", .{ .string = result.text });
                        try input.append(.{ .object = item });
                    },
                    else => {},
                };
                var content = ir.emptyArray(arena);
                for (message.parts) |part| switch (part) {
                    .text => |value| if (value.len > 0) {
                        var item: std.json.ObjectMap = .empty;
                        try ir.put(&item, arena, "type", .{ .string = "input_text" });
                        try ir.put(&item, arena, "text", .{ .string = value });
                        try content.append(.{ .object = item });
                    },
                    .image => |image| {
                        var item: std.json.ObjectMap = .empty;
                        try ir.put(&item, arena, "type", .{ .string = "input_image" });
                        if (image.url.len > 0) {
                            try ir.put(&item, arena, "image_url", .{ .string = image.url });
                        } else {
                            const url = try std.fmt.allocPrint(arena, "data:{s};base64,{s}", .{ image.media_type, image.data });
                            try ir.put(&item, arena, "image_url", .{ .string = url });
                        }
                        try content.append(.{ .object = item });
                    },
                    else => {},
                };
                if (content.items.len > 0) {
                    var item: std.json.ObjectMap = .empty;
                    try ir.put(&item, arena, "type", .{ .string = "message" });
                    try ir.put(&item, arena, "role", .{ .string = "user" });
                    try ir.put(&item, arena, "content", .{ .array = content });
                    try input.append(.{ .object = item });
                }
            },
            .system => {},
        }
    }
    try ir.put(&out, arena, "input", .{ .array = input });

    if (request.max_tokens > 0) try ir.put(&out, arena, "max_output_tokens", .{ .integer = request.max_tokens });
    if (request.temperature) |temperature| try ir.put(&out, arena, "temperature", .{ .float = temperature });
    if (request.top_p) |top_p| try ir.put(&out, arena, "top_p", .{ .float = top_p });
    try ir.put(&out, arena, "stream", .{ .bool = request.stream });
    if (request.effort.len > 0) {
        var reasoning: std.json.ObjectMap = .empty;
        try ir.put(&reasoning, arena, "effort", .{ .string = request.effort });
        try ir.put(&out, arena, "reasoning", .{ .object = reasoning });
    }

    if (request.tools.len > 0) {
        var tools = ir.emptyArray(arena);
        for (request.tools) |tool| {
            var tool_out: std.json.ObjectMap = .empty;
            try ir.put(&tool_out, arena, "type", .{ .string = "function" });
            try ir.put(&tool_out, arena, "name", .{ .string = tool.name });
            if (tool.description.len > 0) try ir.put(&tool_out, arena, "description", .{ .string = tool.description });
            if (tool.schema) |schema| {
                if (schema == .object) try ir.put(&tool_out, arena, "parameters", schema);
            }
            if (tool.strict) try ir.put(&tool_out, arena, "strict", .{ .bool = true });
            try tools.append(.{ .object = tool_out });
        }
        try ir.put(&out, arena, "tools", .{ .array = tools });

        if (std.mem.eql(u8, request.tool_choice, "auto") or
            std.mem.eql(u8, request.tool_choice, "none") or
            std.mem.eql(u8, request.tool_choice, "required"))
        {
            try ir.put(&out, arena, "tool_choice", .{ .string = request.tool_choice });
        } else if (std.mem.startsWith(u8, request.tool_choice, "name:")) {
            var choice: std.json.ObjectMap = .empty;
            try ir.put(&choice, arena, "type", .{ .string = "function" });
            try ir.put(&choice, arena, "name", .{ .string = request.tool_choice["name:".len..] });
            try ir.put(&out, arena, "tool_choice", .{ .object = choice });
        }
    }

    return .{ .object = out };
}

pub fn resultFromJson(arena: std.mem.Allocator, root: std.json.Value) ir.Result {
    const object = ir.asObject(root) orelse return .{};
    var result: ir.Result = .{
        .id = ir.getString(object, "id"),
        .usage = usageFrom(object),
    };
    if (object.get("status")) |status| {
        if (status == .string and std.mem.eql(u8, status.string, "incomplete")) {
            if (object.get("incomplete_details")) |details_value| {
                if (ir.asObject(details_value)) |details| {
                    const reason = ir.getString(details, "reason");
                    if (std.mem.eql(u8, reason, "max_output_tokens")) result.stop = "max_tokens";
                    if (std.mem.eql(u8, reason, "content_filter")) result.stop = "content_filter";
                }
            }
        }
    }
    var parts = std.ArrayList(ir.Part).empty;
    if (object.get("output")) |output_value| {
        if (ir.asArray(output_value)) |output| {
            for (output.items) |item_value| {
                const item = ir.asObject(item_value) orelse continue;
                const kind = ir.getString(item, "type");
                if (std.mem.eql(u8, kind, "message")) {
                    if (item.get("content")) |content_value| {
                        if (ir.asArray(content_value)) |content| {
                            for (content.items) |part_value| {
                                const part = ir.asObject(part_value) orelse continue;
                                const text = ir.getString(part, "text");
                                if (text.len > 0) parts.append(arena, .{ .text = text }) catch break;
                            }
                        }
                    }
                } else if (std.mem.eql(u8, kind, "function_call")) {
                    parts.append(arena, .{ .tool_call = .{
                        .id = ir.getString(item, "call_id"),
                        .name = ir.getString(item, "name"),
                        .args = ir.getString(item, "arguments"),
                    } }) catch break;
                } else if (std.mem.eql(u8, kind, "reasoning")) {
                    var text = std.ArrayList(u8).empty;
                    if (item.get("summary")) |summary_value| {
                        if (ir.asArray(summary_value)) |summary| {
                            for (summary.items) |summary_item_value| {
                                const summary_item = ir.asObject(summary_item_value) orelse continue;
                                tryText: {
                                    const summary_text = ir.getString(summary_item, "text");
                                    if (summary_text.len == 0) break :tryText;
                                    text.appendSlice(arena, summary_text) catch break;
                                }
                            }
                        }
                    }
                    if (text.items.len > 0) parts.append(arena, .{ .thinking = .{ .text = text.items } }) catch break;
                }
            }
        }
    }
    result.parts = parts.items;
    return result;
}

fn usageFrom(object: std.json.ObjectMap) usage_mod.Usage {
    var usage: usage_mod.Usage = .{};
    if (object.get("usage")) |usage_value| {
        if (ir.asObject(usage_value)) |usage_object| {
            usage.input_tokens = ir.getInt(usage_object, "input_tokens");
            usage.output_tokens = ir.getInt(usage_object, "output_tokens");
            if (usage_object.get("input_tokens_details")) |details_value| {
                if (ir.asObject(details_value)) |details| usage.cache_read_tokens = ir.getInt(details, "cached_tokens");
            }
            if (usage_object.get("output_tokens_details")) |details_value| {
                if (ir.asObject(details_value)) |details| {
                    _ = details;
                }
            }
            usage.cost_usd = ir.getFloat(usage_object, "cost") orelse 0;
        }
    }
    return usage;
}

pub fn render(
    arena: std.mem.Allocator,
    result: ir.Result,
    model: []const u8,
) !std.json.Value {
    const id = if (result.id.len > 0) result.id else "resp_cabz";
    var out: std.json.ObjectMap = .empty;
    try ir.put(&out, arena, "id", .{ .string = id });
    try ir.put(&out, arena, "object", .{ .string = "response" });
    try ir.put(&out, arena, "created_at", .{ .integer = 0 });
    const incomplete = std.mem.eql(u8, result.stop, "max_tokens") or std.mem.eql(u8, result.stop, "content_filter");
    try ir.put(&out, arena, "status", .{ .string = if (incomplete) "incomplete" else "completed" });
    try ir.put(&out, arena, "model", .{ .string = model });

    var output = ir.emptyArray(arena);
    var text = std.ArrayList(u8).empty;
    for (result.parts) |part| switch (part) {
        .text => |value| try text.appendSlice(arena, value),
        else => {},
    };
    for (result.parts) |part| switch (part) {
        .text => |value| if (value.len > 0) {
            var item: std.json.ObjectMap = .empty;
            try ir.put(&item, arena, "type", .{ .string = "message" });
            try ir.put(&item, arena, "role", .{ .string = "assistant" });
            var content = ir.emptyArray(arena);
            var content_part: std.json.ObjectMap = .empty;
            try ir.put(&content_part, arena, "type", .{ .string = "output_text" });
            try ir.put(&content_part, arena, "text", .{ .string = value });
            try ir.put(&content_part, arena, "annotations", .{ .array = ir.emptyArray(arena) });
            try content.append(.{ .object = content_part });
            try ir.put(&item, arena, "content", .{ .array = content });
            try output.append(.{ .object = item });
        },
        .thinking => |thinking| if (thinking.text.len > 0) {
            var item: std.json.ObjectMap = .empty;
            try ir.put(&item, arena, "type", .{ .string = "reasoning" });
            var summary = ir.emptyArray(arena);
            var summary_item: std.json.ObjectMap = .empty;
            try ir.put(&summary_item, arena, "type", .{ .string = "summary_text" });
            try ir.put(&summary_item, arena, "text", .{ .string = thinking.text });
            try summary.append(.{ .object = summary_item });
            try ir.put(&item, arena, "summary", .{ .array = summary });
            try output.append(.{ .object = item });
        },
        .tool_call => |call| {
            var item: std.json.ObjectMap = .empty;
            try ir.put(&item, arena, "type", .{ .string = "function_call" });
            try ir.put(&item, arena, "call_id", .{ .string = call.id });
            try ir.put(&item, arena, "name", .{ .string = call.name });
            try ir.put(&item, arena, "arguments", .{ .string = call.args });
            try output.append(.{ .object = item });
        },
        else => {},
    };
    try ir.put(&out, arena, "output", .{ .array = output });
    try ir.put(&out, arena, "output_text", .{ .string = text.items });
    try ir.put(&out, arena, "parallel_tool_calls", .{ .bool = true });
    try ir.put(&out, arena, "tool_choice", .{ .string = "auto" });
    try ir.put(&out, arena, "tools", .{ .array = ir.emptyArray(arena) });
    try ir.put(&out, arena, "usage", .{ .object = usageObject(arena, result.usage) });
    if (incomplete) {
        var details: std.json.ObjectMap = .empty;
        const reason = if (std.mem.eql(u8, result.stop, "content_filter")) "content_filter" else "max_output_tokens";
        try ir.put(&details, arena, "reason", .{ .string = reason });
        try ir.put(&out, arena, "incomplete_details", .{ .object = details });
    } else {
        try ir.put(&out, arena, "incomplete_details", .null);
    }
    return .{ .object = out };
}

pub fn usageObject(arena: std.mem.Allocator, usage: usage_mod.Usage) std.json.ObjectMap {
    var object: std.json.ObjectMap = .empty;
    ir.put(&object, arena, "input_tokens", .{ .integer = usage.input_tokens + usage.cache_read_tokens + usage.cache_creation_tokens }) catch {};
    ir.put(&object, arena, "output_tokens", .{ .integer = usage.output_tokens }) catch {};
    ir.put(&object, arena, "total_tokens", .{ .integer = usage.totalTokens() }) catch {};
    var input_details: std.json.ObjectMap = .empty;
    ir.put(&input_details, arena, "cached_tokens", .{ .integer = usage.cache_read_tokens }) catch {};
    ir.put(&object, arena, "input_tokens_details", .{ .object = input_details }) catch {};
    var output_details: std.json.ObjectMap = .empty;
    ir.put(&output_details, arena, "reasoning_tokens", .{ .integer = 0 }) catch {};
    ir.put(&object, arena, "output_tokens_details", .{ .object = output_details }) catch {};
    return object;
}

// ─────────────────────────────────────────────────────────────────────────
// Responses SSE sink
// ─────────────────────────────────────────────────────────────────────────

pub const Sink = struct {
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    model: []const u8 = "",
    id: []const u8 = "resp_cabz",
    seq: i64 = 0,
    item_index: i64 = -1,
    open: enum { none, text, thinking, tool } = .none,
    item_id: []const u8 = "",
    text: std.ArrayList(u8) = .empty,
    args: std.ArrayList(u8) = .empty,
    tool_call_id: []const u8 = "",
    tool_name: []const u8 = "",
    output: std.json.Array,
    usage: usage_mod.Usage = .{},
    started: bool = false,
    finished: bool = false,

    pub fn init(allocator: std.mem.Allocator, writer: *std.Io.Writer) Sink {
        return .{
            .allocator = allocator,
            .writer = writer,
            .output = std.json.Array.init(allocator),
        };
    }

    pub fn deinit(self: *Sink) void {
        self.text.deinit(self.allocator);
        self.args.deinit(self.allocator);
        self.output.deinit();
    }

    pub fn start(self: *Sink, model: []const u8, id: []const u8) !void {
        if (self.started) return;
        self.started = true;
        if (model.len > 0) self.model = model;
        if (id.len > 0) {
            self.id = if (std.mem.startsWith(u8, id, "resp_"))
                id
            else
                try std.fmt.allocPrint(self.allocator, "resp_{s}", .{id});
        }
        try self.emit("response.created", .{ .object = try self.responseObject("in_progress") });
        try self.emit("response.in_progress", .{ .object = try self.responseObject("in_progress") });
    }

    pub fn textDelta(self: *Sink, delta: []const u8) !void {
        if (delta.len == 0) return;
        if (!self.started) try self.start("", "");
        if (self.open != .text) {
            try self.closeItem();
            self.item_index += 1;
            self.item_id = try std.fmt.allocPrint(self.allocator, "msg_{d}", .{self.item_index});
            var item: std.json.ObjectMap = .empty;
            try ir.put(&item, self.allocator, "id", .{ .string = self.item_id });
            try ir.put(&item, self.allocator, "type", .{ .string = "message" });
            try ir.put(&item, self.allocator, "role", .{ .string = "assistant" });
            try ir.put(&item, self.allocator, "status", .{ .string = "in_progress" });
            try ir.put(&item, self.allocator, "content", .{ .array = ir.emptyArray(self.allocator) });
            var fields: std.json.ObjectMap = .empty;
            try ir.put(&fields, self.allocator, "output_index", .{ .integer = self.item_index });
            try ir.put(&fields, self.allocator, "item", .{ .object = item });
            try self.emit("response.output_item.added", .{ .object = fields });

            var part: std.json.ObjectMap = .empty;
            try ir.put(&part, self.allocator, "type", .{ .string = "output_text" });
            try ir.put(&part, self.allocator, "text", .{ .string = "" });
            try ir.put(&part, self.allocator, "annotations", .{ .array = ir.emptyArray(self.allocator) });
            var added: std.json.ObjectMap = .empty;
            try ir.put(&added, self.allocator, "item_id", .{ .string = self.item_id });
            try ir.put(&added, self.allocator, "output_index", .{ .integer = self.item_index });
            try ir.put(&added, self.allocator, "content_index", .{ .integer = 0 });
            try ir.put(&added, self.allocator, "part", .{ .object = part });
            try self.emit("response.content_part.added", .{ .object = added });
            self.open = .text;
            self.text.clearRetainingCapacity();
        }
        try self.text.appendSlice(self.allocator, delta);
        var fields: std.json.ObjectMap = .empty;
        try ir.put(&fields, self.allocator, "item_id", .{ .string = self.item_id });
        try ir.put(&fields, self.allocator, "output_index", .{ .integer = self.item_index });
        try ir.put(&fields, self.allocator, "content_index", .{ .integer = 0 });
        try ir.put(&fields, self.allocator, "delta", .{ .string = delta });
        try ir.put(&fields, self.allocator, "logprobs", .{ .array = ir.emptyArray(self.allocator) });
        try self.emit("response.output_text.delta", .{ .object = fields });
    }

    pub fn thinkDelta(self: *Sink, delta: []const u8) !void {
        if (delta.len == 0) return;
        if (!self.started) try self.start("", "");
        if (self.open != .thinking) {
            try self.closeItem();
            self.item_index += 1;
            self.item_id = try std.fmt.allocPrint(self.allocator, "rs_{d}", .{self.item_index});
            var item: std.json.ObjectMap = .empty;
            try ir.put(&item, self.allocator, "id", .{ .string = self.item_id });
            try ir.put(&item, self.allocator, "type", .{ .string = "reasoning" });
            try ir.put(&item, self.allocator, "status", .{ .string = "in_progress" });
            try ir.put(&item, self.allocator, "summary", .{ .array = ir.emptyArray(self.allocator) });
            var fields: std.json.ObjectMap = .empty;
            try ir.put(&fields, self.allocator, "output_index", .{ .integer = self.item_index });
            try ir.put(&fields, self.allocator, "item", .{ .object = item });
            try self.emit("response.output_item.added", .{ .object = fields });

            var part: std.json.ObjectMap = .empty;
            try ir.put(&part, self.allocator, "type", .{ .string = "summary_text" });
            try ir.put(&part, self.allocator, "text", .{ .string = "" });
            var added: std.json.ObjectMap = .empty;
            try ir.put(&added, self.allocator, "item_id", .{ .string = self.item_id });
            try ir.put(&added, self.allocator, "output_index", .{ .integer = self.item_index });
            try ir.put(&added, self.allocator, "summary_index", .{ .integer = 0 });
            try ir.put(&added, self.allocator, "part", .{ .object = part });
            try self.emit("response.reasoning_summary_part.added", .{ .object = added });
            self.open = .thinking;
            self.text.clearRetainingCapacity();
        }
        try self.text.appendSlice(self.allocator, delta);
        var fields: std.json.ObjectMap = .empty;
        try ir.put(&fields, self.allocator, "item_id", .{ .string = self.item_id });
        try ir.put(&fields, self.allocator, "output_index", .{ .integer = self.item_index });
        try ir.put(&fields, self.allocator, "summary_index", .{ .integer = 0 });
        try ir.put(&fields, self.allocator, "delta", .{ .string = delta });
        try self.emit("response.reasoning_summary_text.delta", .{ .object = fields });
    }

    pub fn toolStart(self: *Sink, call_id: []const u8, name: []const u8) !void {
        if (!self.started) try self.start("", "");
        try self.closeItem();
        self.item_index += 1;
        self.item_id = try std.fmt.allocPrint(self.allocator, "fc_{d}", .{self.item_index});
        self.tool_call_id = if (call_id.len > 0) call_id else try std.fmt.allocPrint(self.allocator, "call_{d}", .{self.item_index});
        self.tool_name = name;
        self.args.clearRetainingCapacity();

        var item: std.json.ObjectMap = .empty;
        try ir.put(&item, self.allocator, "id", .{ .string = self.item_id });
        try ir.put(&item, self.allocator, "type", .{ .string = "function_call" });
        try ir.put(&item, self.allocator, "status", .{ .string = "in_progress" });
        try ir.put(&item, self.allocator, "call_id", .{ .string = self.tool_call_id });
        try ir.put(&item, self.allocator, "name", .{ .string = name });
        try ir.put(&item, self.allocator, "arguments", .{ .string = "" });
        var fields: std.json.ObjectMap = .empty;
        try ir.put(&fields, self.allocator, "output_index", .{ .integer = self.item_index });
        try ir.put(&fields, self.allocator, "item", .{ .object = item });
        try self.emit("response.output_item.added", .{ .object = fields });
        self.open = .tool;
    }

    pub fn toolArgs(self: *Sink, delta: []const u8) !void {
        if (delta.len == 0 or self.open != .tool) return;
        try self.args.appendSlice(self.allocator, delta);
        var fields: std.json.ObjectMap = .empty;
        try ir.put(&fields, self.allocator, "item_id", .{ .string = self.item_id });
        try ir.put(&fields, self.allocator, "output_index", .{ .integer = self.item_index });
        try ir.put(&fields, self.allocator, "delta", .{ .string = delta });
        try self.emit("response.function_call_arguments.delta", .{ .object = fields });
    }

    pub fn end(self: *Sink, stop: []const u8, usage: usage_mod.Usage) !void {
        if (self.finished) return;
        if (!self.started) try self.start("", "");
        try self.closeItem();
        self.finished = true;

        const incomplete = std.mem.eql(u8, stop, "max_tokens") or std.mem.eql(u8, stop, "length") or
            std.mem.eql(u8, stop, "content_filter") or std.mem.eql(u8, stop, "filter");
        const status = if (incomplete) "incomplete" else "completed";
        var response = try self.responseObject(status);
        try ir.put(&response, self.allocator, "usage", .{ .object = usageObject(self.allocator, usage) });
        if (incomplete) {
            var details: std.json.ObjectMap = .empty;
            const reason = if (std.mem.eql(u8, stop, "content_filter") or std.mem.eql(u8, stop, "filter"))
                "content_filter"
            else
                "max_output_tokens";
            try ir.put(&details, self.allocator, "reason", .{ .string = reason });
            try ir.put(&response, self.allocator, "incomplete_details", .{ .object = details });
        } else {
            try ir.put(&response, self.allocator, "incomplete_details", .null);
        }
        var fields: std.json.ObjectMap = .empty;
        try ir.put(&fields, self.allocator, "response", .{ .object = response });
        try self.emit(if (incomplete) "response.incomplete" else "response.completed", .{ .object = fields });
    }

    fn closeItem(self: *Sink) !void {
        if (self.open == .none) return;
        switch (self.open) {
            .text => {
                const text = try self.allocator.dupe(u8, self.text.items);
                var done: std.json.ObjectMap = .empty;
                try ir.put(&done, self.allocator, "item_id", .{ .string = self.item_id });
                try ir.put(&done, self.allocator, "output_index", .{ .integer = self.item_index });
                try ir.put(&done, self.allocator, "text", .{ .string = text });
                try ir.put(&done, self.allocator, "logprobs", .{ .array = ir.emptyArray(self.allocator) });
                try self.emit("response.output_text.done", .{ .object = done });

                var part: std.json.ObjectMap = .empty;
                try ir.put(&part, self.allocator, "type", .{ .string = "output_text" });
                try ir.put(&part, self.allocator, "text", .{ .string = text });
                try ir.put(&part, self.allocator, "annotations", .{ .array = ir.emptyArray(self.allocator) });
                try ir.put(&part, self.allocator, "logprobs", .{ .array = ir.emptyArray(self.allocator) });
                var content_done: std.json.ObjectMap = .empty;
                try ir.put(&content_done, self.allocator, "item_id", .{ .string = self.item_id });
                try ir.put(&content_done, self.allocator, "output_index", .{ .integer = self.item_index });
                try ir.put(&content_done, self.allocator, "content_index", .{ .integer = 0 });
                try ir.put(&content_done, self.allocator, "part", .{ .object = part });
                try self.emit("response.content_part.done", .{ .object = content_done });

                var item: std.json.ObjectMap = .empty;
                try ir.put(&item, self.allocator, "id", .{ .string = self.item_id });
                try ir.put(&item, self.allocator, "type", .{ .string = "message" });
                try ir.put(&item, self.allocator, "role", .{ .string = "assistant" });
                try ir.put(&item, self.allocator, "status", .{ .string = "completed" });
                var content = ir.emptyArray(self.allocator);
                try content.append(.{ .object = part });
                try ir.put(&item, self.allocator, "content", .{ .array = content });
                var fields: std.json.ObjectMap = .empty;
                try ir.put(&fields, self.allocator, "output_index", .{ .integer = self.item_index });
                try ir.put(&fields, self.allocator, "item", .{ .object = item });
                try self.emit("response.output_item.done", .{ .object = fields });
                try self.output.append(.{ .object = item });
            },
            .thinking => {
                const text = try self.allocator.dupe(u8, self.text.items);
                var done: std.json.ObjectMap = .empty;
                try ir.put(&done, self.allocator, "item_id", .{ .string = self.item_id });
                try ir.put(&done, self.allocator, "output_index", .{ .integer = self.item_index });
                try ir.put(&done, self.allocator, "summary_index", .{ .integer = 0 });
                try ir.put(&done, self.allocator, "text", .{ .string = text });
                try self.emit("response.reasoning_summary_text.done", .{ .object = done });

                var part: std.json.ObjectMap = .empty;
                try ir.put(&part, self.allocator, "type", .{ .string = "summary_text" });
                try ir.put(&part, self.allocator, "text", .{ .string = text });
                var part_done: std.json.ObjectMap = .empty;
                try ir.put(&part_done, self.allocator, "item_id", .{ .string = self.item_id });
                try ir.put(&part_done, self.allocator, "output_index", .{ .integer = self.item_index });
                try ir.put(&part_done, self.allocator, "summary_index", .{ .integer = 0 });
                try ir.put(&part_done, self.allocator, "part", .{ .object = part });
                try self.emit("response.reasoning_summary_part.done", .{ .object = part_done });

                var item: std.json.ObjectMap = .empty;
                try ir.put(&item, self.allocator, "id", .{ .string = self.item_id });
                try ir.put(&item, self.allocator, "type", .{ .string = "reasoning" });
                try ir.put(&item, self.allocator, "status", .{ .string = "completed" });
                var summary = ir.emptyArray(self.allocator);
                try summary.append(.{ .object = part });
                try ir.put(&item, self.allocator, "summary", .{ .array = summary });
                var fields: std.json.ObjectMap = .empty;
                try ir.put(&fields, self.allocator, "output_index", .{ .integer = self.item_index });
                try ir.put(&fields, self.allocator, "item", .{ .object = item });
                try self.emit("response.output_item.done", .{ .object = fields });
                try self.output.append(.{ .object = item });
            },
            .tool => {
                const args = try self.allocator.dupe(u8, self.args.items);
                var done: std.json.ObjectMap = .empty;
                try ir.put(&done, self.allocator, "item_id", .{ .string = self.item_id });
                try ir.put(&done, self.allocator, "output_index", .{ .integer = self.item_index });
                try ir.put(&done, self.allocator, "call_id", .{ .string = self.tool_call_id });
                try ir.put(&done, self.allocator, "arguments", .{ .string = args });
                try self.emit("response.function_call_arguments.done", .{ .object = done });

                var item: std.json.ObjectMap = .empty;
                try ir.put(&item, self.allocator, "id", .{ .string = self.item_id });
                try ir.put(&item, self.allocator, "type", .{ .string = "function_call" });
                try ir.put(&item, self.allocator, "status", .{ .string = "completed" });
                try ir.put(&item, self.allocator, "call_id", .{ .string = self.tool_call_id });
                try ir.put(&item, self.allocator, "name", .{ .string = self.tool_name });
                try ir.put(&item, self.allocator, "arguments", .{ .string = args });
                var fields: std.json.ObjectMap = .empty;
                try ir.put(&fields, self.allocator, "output_index", .{ .integer = self.item_index });
                try ir.put(&fields, self.allocator, "item", .{ .object = item });
                try self.emit("response.output_item.done", .{ .object = fields });
                try self.output.append(.{ .object = item });
            },
            .none => {},
        }
        self.open = .none;
        self.text.clearRetainingCapacity();
        self.args.clearRetainingCapacity();
    }

    fn emit(self: *Sink, typ: []const u8, fields: std.json.Value) !void {
        const arena = self.allocator;
        var root: std.json.ObjectMap = .empty;
        try ir.put(&root, arena, "type", .{ .string = typ });
        try ir.put(&root, arena, "sequence_number", .{ .integer = self.seq });
        self.seq += 1;
        if (fields == .object) {
            var it = fields.object.iterator();
            while (it.next()) |entry| {
                try ir.put(&root, arena, entry.key_ptr.*, entry.value_ptr.*);
            }
        }
        const value: std.json.Value = .{ .object = root };
        const data = try std.json.Stringify.valueAlloc(arena, value, .{});
        try self.writer.print("event: {s}\ndata: {s}\n\n", .{ typ, data });
    }

    fn responseObject(self: *Sink, status: []const u8) !std.json.ObjectMap {
        const arena = self.allocator;
        var out: std.json.ObjectMap = .empty;
        try ir.put(&out, arena, "id", .{ .string = self.id });
        try ir.put(&out, arena, "object", .{ .string = "response" });
        try ir.put(&out, arena, "created_at", .{ .integer = 0 });
        try ir.put(&out, arena, "status", .{ .string = status });
        try ir.put(&out, arena, "model", .{ .string = self.model });
        var output = ir.emptyArray(arena);
        for (self.output.items) |item| try output.append(item);
        try ir.put(&out, arena, "output", .{ .array = output });
        try ir.put(&out, arena, "parallel_tool_calls", .{ .bool = true });
        try ir.put(&out, arena, "tool_choice", .{ .string = "auto" });
        try ir.put(&out, arena, "tools", .{ .array = ir.emptyArray(arena) });
        return out;
    }
};

const testing = std.testing;

test "read responses request with function call" {
    const json =
        "{\"model\":\"m\",\"instructions\":\"sys\",\"stream\":true,\"max_output_tokens\":50," ++
        "\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"ls\"}]}," ++
        "{\"type\":\"function_call\",\"call_id\":\"c0\",\"name\":\"shell\",\"arguments\":\"{\\\"cmd\\\":\\\"pwd\\\"}\"}," ++
        "{\"type\":\"function_call_output\",\"call_id\":\"c0\",\"output\":\"/tmp\"}]," ++
        "\"tools\":[{\"type\":\"function\",\"name\":\"shell\",\"parameters\":{\"type\":\"object\"}}]," ++
        "\"tool_choice\":\"auto\",\"reasoning\":{\"effort\":\"high\"}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const request = try read(arena_state.allocator(), parsed.value);
    try testing.expectEqualStrings("m", request.model);
    try testing.expectEqualStrings("sys", request.system);
    try testing.expect(request.stream);
    try testing.expectEqualStrings("high", request.effort);
    try testing.expectEqual(@as(usize, 3), request.messages.len);
    try testing.expectEqualStrings("c0", request.messages[1].parts[0].tool_call.id);
    try testing.expectEqualStrings("/tmp", request.messages[2].parts[0].tool_result.text);
}

/// Emit a complete Responses SSE for a non-streamed result.
pub fn writeResultSse(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    result: ir.Result,
    model: []const u8,
) !void {
    var sink = Sink.init(arena, writer);
    defer sink.deinit();
    try sink.start(model, result.id);
    for (result.parts) |part| switch (part) {
        .text => |value| try sink.textDelta(value),
        .thinking => |thinking| try sink.thinkDelta(thinking.text),
        .tool_call => |call| {
            try sink.toolStart(call.id, call.name);
            try sink.toolArgs(call.args);
        },
        else => {},
    };
    try sink.end(result.stop, result.usage);
}

test "result from responses output" {
    const json = "{\"id\":\"resp_1\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"RESP up ok\"}]}],\"usage\":{\"input_tokens\":37,\"output_tokens\":16}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const result = resultFromJson(arena_state.allocator(), parsed.value);
    try testing.expectEqual(@as(usize, 1), result.parts.len);
    try testing.expectEqualStrings("RESP up ok", result.parts[0].text);
    try testing.expectEqual(@as(i64, 37), result.usage.input_tokens);
}
