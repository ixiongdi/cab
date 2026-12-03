//! Anthropic Messages: request reader/builder and response reader/renderer.
//! The mapping follows Magpie's `readAnthropic` / `buildAnthropic` for the
//! common text, image, tool, and thinking shapes.

const std = @import("std");
const ir = @import("ir.zig");
const usage_mod = @import("../usage.zig");

pub const ReadError = error{
    InvalidRequest,
    OutOfMemory,
};

pub fn read(arena: std.mem.Allocator, root: std.json.Value) ReadError!ir.Request {
    const object = ir.asObject(root) orelse return error.InvalidRequest;
    var request: ir.Request = .{
        .model = ir.getString(object, "model"),
        .max_tokens = ir.getInt(object, "max_tokens"),
        .temperature = ir.getFloat(object, "temperature"),
        .top_p = ir.getFloat(object, "top_p"),
        .stream = ir.getBool(object, "stream"),
    };
    request.stop = try ir.stopString(object, "stop_sequences", arena);

    if (object.get("system")) |system| {
        request.system = try systemText(arena, system);
    }

    if (object.get("thinking")) |thinking| {
        if (ir.asObject(thinking)) |thinking_object| {
            const kind = ir.getString(thinking_object, "type");
            request.thinking = std.mem.eql(u8, kind, "enabled") or std.mem.eql(u8, kind, "adaptive");
            request.think_off = std.mem.eql(u8, kind, "disabled");
            const budget = ir.getInt(thinking_object, "budget_tokens");
            if (budget > 0 and request.effort.len == 0) {
                request.effort = if (budget < 4096) "low" else if (budget < 16384) "medium" else "high";
            }
        }
    }

    if (object.get("messages")) |messages_value| {
        if (ir.asArray(messages_value)) |messages| {
            var list = std.ArrayList(ir.Message).empty;
            for (messages.items) |message_value| {
                const message = ir.asObject(message_value) orelse continue;
                const role_text = ir.getString(message, "role");
                const role: ir.Role = if (std.mem.eql(u8, role_text, "assistant")) .assistant else .user;
                var parts = std.ArrayList(ir.Part).empty;
                if (message.get("content")) |content| {
                    try readContent(arena, content, &parts);
                }
                try list.append(arena, .{ .role = role, .parts = parts.items });
            }
            request.messages = list.items;
        }
    }

    if (object.get("tools")) |tools_value| {
        if (ir.asArray(tools_value)) |tools| {
            var list = std.ArrayList(ir.Tool).empty;
            for (tools.items) |tool_value| {
                const tool = ir.asObject(tool_value) orelse continue;
                const name = ir.getString(tool, "name");
                if (name.len == 0) continue;
                try list.append(arena, .{
                    .name = name,
                    .description = ir.getString(tool, "description"),
                    .schema = tool.get("input_schema"),
                });
            }
            request.tools = list.items;
        }
    }

    if (object.get("tool_choice")) |choice_value| {
        if (ir.asObject(choice_value)) |choice| {
            const kind = ir.getString(choice, "type");
            if (std.mem.eql(u8, kind, "auto")) {
                request.tool_choice = "auto";
            } else if (std.mem.eql(u8, kind, "any")) {
                request.tool_choice = "required";
            } else if (std.mem.eql(u8, kind, "none")) {
                request.tool_choice = "none";
            } else if (std.mem.eql(u8, kind, "tool")) {
                const name = ir.getString(choice, "name");
                if (name.len > 0) request.tool_choice = try std.fmt.allocPrint(arena, "name:{s}", .{name});
            }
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
        .string => |text| {
            if (text.len > 0) try parts.append(arena, .{ .text = text });
        },
        .array => |blocks| {
            for (blocks.items) |block_value| {
                const block = ir.asObject(block_value) orelse continue;
                const kind = ir.getString(block, "type");
                if (std.mem.eql(u8, kind, "text")) {
                    const text = ir.getString(block, "text");
                    if (text.len > 0) try parts.append(arena, .{ .text = text });
                } else if (std.mem.eql(u8, kind, "image")) {
                    if (block.get("source")) |source_value| {
                        if (ir.asObject(source_value)) |source| {
                            try parts.append(arena, .{ .image = .{
                                .media_type = ir.getString(source, "media_type"),
                                .data = ir.getString(source, "data"),
                                .url = ir.getString(source, "url"),
                            } });
                        }
                    }
                } else if (std.mem.eql(u8, kind, "tool_use")) {
                    const input = block.get("input") orelse std.json.Value{ .object = .empty };
                    try parts.append(arena, .{ .tool_call = .{
                        .id = ir.getString(block, "id"),
                        .name = ir.getString(block, "name"),
                        .args = try ir.stringify(arena, input),
                    } });
                } else if (std.mem.eql(u8, kind, "tool_result")) {
                    const result_content = block.get("content") orelse std.json.Value{ .string = "" };
                    var text = std.ArrayList(u8).empty;
                    var images = std.ArrayList(ir.Image).empty;
                    try readToolResultContent(arena, result_content, &text, &images);
                    try parts.append(arena, .{ .tool_result = .{
                        .call_id = ir.getString(block, "tool_use_id"),
                        .text = text.items,
                        .is_error = ir.getBool(block, "is_error"),
                        .images = images.items,
                    } });
                } else if (std.mem.eql(u8, kind, "thinking")) {
                    const text = ir.getString(block, "thinking");
                    if (text.len > 0 or ir.getString(block, "signature").len > 0) {
                        try parts.append(arena, .{ .thinking = .{
                            .text = text,
                            .signature = ir.getString(block, "signature"),
                        } });
                    }
                }
            }
        },
        else => {},
    }
}

fn readToolResultContent(
    arena: std.mem.Allocator,
    content: std.json.Value,
    text: *std.ArrayList(u8),
    images: *std.ArrayList(ir.Image),
) !void {
    switch (content) {
        .string => |value| try text.appendSlice(arena, value),
        .array => |blocks| {
            for (blocks.items) |block_value| {
                const block = ir.asObject(block_value) orelse continue;
                const kind = ir.getString(block, "type");
                if (std.mem.eql(u8, kind, "text")) {
                    if (text.items.len > 0) try text.appendSlice(arena, "\n\n");
                    try text.appendSlice(arena, ir.getString(block, "text"));
                } else if (std.mem.eql(u8, kind, "image")) {
                    if (block.get("source")) |source_value| {
                        if (ir.asObject(source_value)) |source| {
                            try images.append(arena, .{
                                .media_type = ir.getString(source, "media_type"),
                                .data = ir.getString(source, "data"),
                                .url = ir.getString(source, "url"),
                            });
                        }
                    }
                }
            }
        },
        else => {},
    }
}

fn systemText(arena: std.mem.Allocator, system: std.json.Value) ![]const u8 {
    switch (system) {
        .string => |text| return text,
        .array => |blocks| {
            var out = std.ArrayList(u8).empty;
            for (blocks.items) |block_value| {
                const block = ir.asObject(block_value) orelse continue;
                const text = ir.getString(block, "text");
                if (text.len == 0) continue;
                if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
                try out.appendSlice(arena, text);
            }
            return out.items;
        },
        else => return "",
    }
}

pub fn build(
    arena: std.mem.Allocator,
    request: ir.Request,
    model: []const u8,
) !std.json.Value {
    var out: std.json.ObjectMap = .empty;
    try ir.put(&out, arena, "model", .{ .string = model });

    var messages = ir.emptyArray(arena);
    for (request.messages) |message| {
        var blocks = ir.emptyArray(arena);

        switch (message.role) {
            .assistant => {
                for (message.parts) |part| switch (part) {
                    .text => |text| if (text.len > 0) try blocks.append(.{ .object = try textBlock(arena, text) }),
                    .thinking => |thinking| if (thinking.signature.len > 0) {
                        var block: std.json.ObjectMap = .empty;
                        try ir.put(&block, arena, "type", .{ .string = "thinking" });
                        try ir.put(&block, arena, "thinking", .{ .string = thinking.text });
                        try ir.put(&block, arena, "signature", .{ .string = thinking.signature });
                        try blocks.append(.{ .object = block });
                    },
                    .tool_call => |call| {
                        var block: std.json.ObjectMap = .empty;
                        try ir.put(&block, arena, "type", .{ .string = "tool_use" });
                        try ir.put(&block, arena, "id", .{ .string = call.id });
                        try ir.put(&block, arena, "name", .{ .string = call.name });
                        try ir.put(&block, arena, "input", ir.jsonTo(call.args, arena));
                        try blocks.append(.{ .object = block });
                    },
                    else => {},
                };
            },
            .user, .tool => {
                // Anthropic wants tool_result blocks before the rest of the
                // user turn, immediately after the assistant's tool_use.
                for (message.parts) |part| switch (part) {
                    .tool_result => |result| {
                        var block: std.json.ObjectMap = .empty;
                        try ir.put(&block, arena, "type", .{ .string = "tool_result" });
                        try ir.put(&block, arena, "tool_use_id", .{ .string = result.call_id });
                        if (result.images.len > 0) {
                            var content_blocks = ir.emptyArray(arena);
                            if (result.text.len > 0) try content_blocks.append(.{ .object = try textBlock(arena, result.text) });
                            for (result.images) |image| try content_blocks.append(.{ .object = try imageBlock(arena, image) });
                            try ir.put(&block, arena, "content", .{ .array = content_blocks });
                        } else {
                            try ir.put(&block, arena, "content", .{ .string = result.text });
                        }
                        if (result.is_error) try ir.put(&block, arena, "is_error", .{ .bool = true });
                        try blocks.append(.{ .object = block });
                    },
                    else => {},
                };
                for (message.parts) |part| switch (part) {
                    .text => |text| if (text.len > 0) try blocks.append(.{ .object = try textBlock(arena, text) }),
                    .image => |image| try blocks.append(.{ .object = try imageBlock(arena, image) }),
                    else => {},
                };
            },
            .system => {},
        }

        if (blocks.items.len == 0) continue;
        var message_out: std.json.ObjectMap = .empty;
        try ir.put(&message_out, arena, "role", .{ .string = if (message.role == .assistant) "assistant" else "user" });
        try ir.put(&message_out, arena, "content", .{ .array = blocks });
        try messages.append(.{ .object = message_out });
    }
    try ir.put(&out, arena, "messages", .{ .array = messages });

    if (request.system.len > 0) {
        try ir.put(&out, arena, "system", .{ .string = request.system });
    }

    var max_tokens = request.max_tokens;
    if (max_tokens <= 0) max_tokens = 4096;
    try ir.put(&out, arena, "max_tokens", .{ .integer = max_tokens });

    if (request.temperature) |temperature| try ir.put(&out, arena, "temperature", .{ .float = temperature });
    if (request.top_p) |top_p| try ir.put(&out, arena, "top_p", .{ .float = top_p });
    if (request.stop.len > 0) {
        var stops = ir.emptyArray(arena);
        for (request.stop) |stop| try stops.append(.{ .string = stop });
        try ir.put(&out, arena, "stop_sequences", .{ .array = stops });
    }
    try ir.put(&out, arena, "stream", .{ .bool = request.stream });

    if (request.thinking or request.think_off) {
        var thinking: std.json.ObjectMap = .empty;
        if (request.think_off) {
            try ir.put(&thinking, arena, "type", .{ .string = "disabled" });
        } else if (max_tokens > 2048) {
            try ir.put(&thinking, arena, "type", .{ .string = "enabled" });
            const budget = @min(@as(i64, 4096), max_tokens - 1024);
            try ir.put(&thinking, arena, "budget_tokens", .{ .integer = budget });
        }
        if (thinking.count() > 0) try ir.put(&out, arena, "thinking", .{ .object = thinking });
    }

    if (request.tools.len > 0) {
        var tools = ir.emptyArray(arena);
        for (request.tools) |tool| {
            var tool_out: std.json.ObjectMap = .empty;
            try ir.put(&tool_out, arena, "name", .{ .string = tool.name });
            if (tool.description.len > 0) try ir.put(&tool_out, arena, "description", .{ .string = tool.description });
            const schema: std.json.Value = if (tool.schema) |value| switch (value) {
                .object => value,
                else => .{ .object = .empty },
            } else .{ .object = .empty };
            try ir.put(&tool_out, arena, "input_schema", schema);
            try tools.append(.{ .object = tool_out });
        }
        try ir.put(&out, arena, "tools", .{ .array = tools });

        if (try choiceValue(arena, request.tool_choice)) |choice| {
            try ir.put(&out, arena, "tool_choice", choice);
        }
    }

    return .{ .object = out };
}

fn textBlock(arena: std.mem.Allocator, text: []const u8) !std.json.ObjectMap {
    var block: std.json.ObjectMap = .empty;
    try ir.put(&block, arena, "type", .{ .string = "text" });
    try ir.put(&block, arena, "text", .{ .string = text });
    return block;
}

fn imageBlock(arena: std.mem.Allocator, image: ir.Image) !std.json.ObjectMap {
    var source: std.json.ObjectMap = .empty;
    if (image.url.len > 0) {
        try ir.put(&source, arena, "type", .{ .string = "url" });
        try ir.put(&source, arena, "url", .{ .string = image.url });
    } else {
        try ir.put(&source, arena, "type", .{ .string = "base64" });
        try ir.put(&source, arena, "media_type", .{ .string = image.media_type });
        try ir.put(&source, arena, "data", .{ .string = image.data });
    }
    var block: std.json.ObjectMap = .empty;
    try ir.put(&block, arena, "type", .{ .string = "image" });
    try ir.put(&block, arena, "source", .{ .object = source });
    return block;
}

fn choiceValue(arena: std.mem.Allocator, choice: []const u8) !?std.json.Value {
    if (choice.len == 0) return null;
    var out: std.json.ObjectMap = .empty;
    if (std.mem.eql(u8, choice, "auto")) {
        try ir.put(&out, arena, "type", .{ .string = "auto" });
    } else if (std.mem.eql(u8, choice, "none")) {
        try ir.put(&out, arena, "type", .{ .string = "none" });
    } else if (std.mem.eql(u8, choice, "required")) {
        try ir.put(&out, arena, "type", .{ .string = "any" });
    } else if (std.mem.startsWith(u8, choice, "name:")) {
        try ir.put(&out, arena, "type", .{ .string = "tool" });
        try ir.put(&out, arena, "name", .{ .string = choice["name:".len..] });
    } else {
        return null;
    }
    return .{ .object = out };
}

pub fn resultFromJson(arena: std.mem.Allocator, root: std.json.Value) ir.Result {
    const object = ir.asObject(root) orelse return .{};
    var result: ir.Result = .{
        .id = ir.getString(object, "id"),
        .stop = ir.getString(object, "stop_reason"),
        .usage = usageFrom(object),
    };
    var parts = std.ArrayList(ir.Part).empty;
    if (object.get("content")) |content_value| {
        if (ir.asArray(content_value)) |content| {
            for (content.items) |block_value| {
                const block = ir.asObject(block_value) orelse continue;
                const kind = ir.getString(block, "type");
                if (std.mem.eql(u8, kind, "text")) {
                    const text = ir.getString(block, "text");
                    if (text.len > 0) parts.append(arena, .{ .text = text }) catch break;
                } else if (std.mem.eql(u8, kind, "tool_use")) {
                    const input = block.get("input") orelse std.json.Value{ .object = .empty };
                    const args = ir.stringify(arena, input) catch continue;
                    parts.append(arena, .{ .tool_call = .{
                        .id = ir.getString(block, "id"),
                        .name = ir.getString(block, "name"),
                        .args = args,
                    } }) catch break;
                } else if (std.mem.eql(u8, kind, "thinking")) {
                    const text = ir.getString(block, "thinking");
                    const signature = ir.getString(block, "signature");
                    if (text.len > 0 or signature.len > 0) {
                        parts.append(arena, .{ .thinking = .{ .text = text, .signature = signature } }) catch break;
                    }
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
            usage.cache_read_tokens = ir.getInt(usage_object, "cache_read_input_tokens");
            usage.cache_creation_tokens = ir.getInt(usage_object, "cache_creation_input_tokens");
            usage.cost_usd = ir.getFloat(usage_object, "cost") orelse 0;
        }
    }
    return usage;
}

pub fn render(arena: std.mem.Allocator, result: ir.Result, model: []const u8, id: []const u8) !std.json.Value {
    var out: std.json.ObjectMap = .empty;
    try ir.put(&out, arena, "id", .{ .string = if (id.len > 0) id else if (result.id.len > 0) result.id else "msg_cabz" });
    try ir.put(&out, arena, "type", .{ .string = "message" });
    try ir.put(&out, arena, "role", .{ .string = "assistant" });
    try ir.put(&out, arena, "model", .{ .string = model });

    var content = ir.emptyArray(arena);
    for (result.parts) |part| switch (part) {
        .text => |text| if (text.len > 0) try content.append(.{ .object = try textBlock(arena, text) }),
        .thinking => |thinking| if (thinking.text.len > 0) {
            var block: std.json.ObjectMap = .empty;
            try ir.put(&block, arena, "type", .{ .string = "thinking" });
            try ir.put(&block, arena, "thinking", .{ .string = thinking.text });
            if (thinking.signature.len > 0) try ir.put(&block, arena, "signature", .{ .string = thinking.signature });
            try content.append(.{ .object = block });
        },
        .tool_call => |call| {
            var block: std.json.ObjectMap = .empty;
            try ir.put(&block, arena, "type", .{ .string = "tool_use" });
            try ir.put(&block, arena, "id", .{ .string = call.id });
            try ir.put(&block, arena, "name", .{ .string = call.name });
            try ir.put(&block, arena, "input", ir.jsonTo(call.args, arena));
            try content.append(.{ .object = block });
        },
        else => {},
    };
    try ir.put(&out, arena, "content", .{ .array = content });
    try ir.put(&out, arena, "stop_reason", .{ .string = stopReason(result.stop) });
    try ir.put(&out, arena, "stop_sequence", .null);
    try ir.put(&out, arena, "usage", .{ .object = usageObject(arena, result.usage) });
    return .{ .object = out };
}

fn stopReason(stop: []const u8) []const u8 {
    if (std.mem.eql(u8, stop, "max_tokens") or std.mem.eql(u8, stop, "length")) return "max_tokens";
    if (std.mem.eql(u8, stop, "tool_use") or std.mem.eql(u8, stop, "tool_calls")) return "tool_use";
    if (std.mem.eql(u8, stop, "stop_sequence")) return "stop_sequence";
    if (std.mem.eql(u8, stop, "refusal")) return "refusal";
    return "end_turn";
}

pub fn usageObject(arena: std.mem.Allocator, usage: usage_mod.Usage) std.json.ObjectMap {
    var object: std.json.ObjectMap = .empty;
    ir.put(&object, arena, "input_tokens", .{ .integer = usage.input_tokens }) catch {};
    ir.put(&object, arena, "output_tokens", .{ .integer = usage.output_tokens }) catch {};
    ir.put(&object, arena, "cache_read_input_tokens", .{ .integer = usage.cache_read_tokens }) catch {};
    ir.put(&object, arena, "cache_creation_input_tokens", .{ .integer = usage.cache_creation_tokens }) catch {};
    return object;
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

test "read anthropic request with tools and thinking" {
    const json =
        "{\"model\":\"m\",\"max_tokens\":100,\"system\":\"be brief\",\"stream\":true," ++
        "\"messages\":[{\"role\":\"user\",\"content\":\"read a.go\"}," ++
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t0\",\"name\":\"read\",\"input\":{\"path\":\"x\"}}]}," ++
        "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t0\",\"content\":\"package x\"}]}]," ++
        "\"tools\":[{\"name\":\"read\",\"description\":\"read a file\",\"input_schema\":{\"type\":\"object\"}}]," ++
        "\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":5000}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const request = try read(arena, parsed.value);
    try testing.expectEqualStrings("m", request.model);
    try testing.expectEqualStrings("be brief", request.system);
    try testing.expect(request.stream);
    try testing.expect(request.thinking);
    try testing.expectEqual(@as(usize, 3), request.messages.len);
    try testing.expectEqualStrings("t0", request.messages[1].parts[0].tool_call.id);
    try testing.expectEqualStrings("package x", request.messages[2].parts[0].tool_result.text);
    try testing.expectEqualStrings("read", request.tools[0].name);

    const built = try build(arena, request, "upstream");
    const object = ir.asObject(built).?;
    try testing.expectEqualStrings("upstream", ir.getString(object, "model"));
    try testing.expectEqual(@as(usize, 1), ir.asArray(object.get("tools").?).?.items.len);
}

test "render anthropic result" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = ir.Result{
        .parts = &.{
            .{ .text = "hello" },
            .{ .tool_call = .{ .id = "call_1", .name = "ls", .args = "{\"dir\":\".\"}" } },
        },
        .stop = "tool_use",
        .usage = .{ .input_tokens = 7, .output_tokens = 4 },
    };
    const rendered = try render(arena, result, "m", "msg_1");
    const object = ir.asObject(rendered).?;
    try testing.expectEqualStrings("tool_use", ir.getString(object, "stop_reason"));
    try testing.expectEqual(@as(i64, 7), ir.getInt(ir.asObject(object.get("usage").?).?, "input_tokens"));
}
