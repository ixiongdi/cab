//! OpenAI Chat Completions: request reader/builder and response reader/renderer.
//! Mapping follows Magpie's `readChat` / `buildChat` for the common shapes.

const std = @import("std");
const ir = @import("ir.zig");
const usage_mod = @import("../usage.zig");

pub fn read(arena: std.mem.Allocator, root: std.json.Value) ir.ReadError!ir.Request {
    const object = ir.asObject(root) orelse return error.InvalidRequest;
    var request: ir.Request = .{
        .model = ir.getString(object, "model"),
        .max_tokens = ir.getInt(object, "max_tokens"),
        .temperature = ir.getFloat(object, "temperature"),
        .top_p = ir.getFloat(object, "top_p"),
        .stream = ir.getBool(object, "stream"),
    };
    if (request.max_tokens == 0) request.max_tokens = ir.getInt(object, "max_completion_tokens");
    request.stop = try ir.stopString(object, "stop", arena);

    request.effort = ir.getString(object, "reasoning_effort");
    request.thinking = request.effort.len > 0 and !std.mem.eql(u8, request.effort, "none");
    request.think_off = std.mem.eql(u8, request.effort, "none");

    var system = std.ArrayList(u8).empty;
    var messages = std.ArrayList(ir.Message).empty;

    if (object.get("messages")) |messages_value| {
        if (ir.asArray(messages_value)) |list| {
            for (list.items) |message_value| {
                const message = ir.asObject(message_value) orelse continue;
                const role = ir.getString(message, "role");
                if (std.mem.eql(u8, role, "system") or std.mem.eql(u8, role, "developer")) {
                    const text = contentText(message.get("content") orelse .null);
                    if (text.len > 0) {
                        if (system.items.len > 0) try system.appendSlice(arena, "\n\n");
                        try system.appendSlice(arena, text);
                    }
                } else if (std.mem.eql(u8, role, "user")) {
                    var parts = std.ArrayList(ir.Part).empty;
                    try readContent(arena, message.get("content") orelse .null, &parts);
                    try messages.append(arena, .{ .role = .user, .parts = parts.items });
                } else if (std.mem.eql(u8, role, "assistant")) {
                    var parts = std.ArrayList(ir.Part).empty;
                    const reasoning = firstNonEmpty(&.{
                        ir.getString(message, "reasoning_content"),
                        ir.getString(message, "reasoning"),
                        ir.getString(message, "reasoning_text"),
                    });
                    if (reasoning.len > 0) try parts.append(arena, .{ .thinking = .{ .text = reasoning } });
                    try readContent(arena, message.get("content") orelse .null, &parts);
                    if (message.get("tool_calls")) |calls_value| {
                        if (ir.asArray(calls_value)) |calls| {
                            for (calls.items) |call_value| {
                                const call = ir.asObject(call_value) orelse continue;
                                const function = ir.asObject(call.get("function") orelse .null) orelse continue;
                                try parts.append(arena, .{ .tool_call = .{
                                    .id = ir.getString(call, "id"),
                                    .name = ir.getString(function, "name"),
                                    .args = ir.getString(function, "arguments"),
                                } });
                            }
                        }
                    }
                    try messages.append(arena, .{ .role = .assistant, .parts = parts.items });
                } else if (std.mem.eql(u8, role, "tool")) {
                    const text = contentText(message.get("content") orelse .null);
                    try messages.append(arena, .{ .role = .tool, .parts = try arena.dupe(ir.Part, &.{.{
                        .tool_result = .{
                            .call_id = ir.getString(message, "tool_call_id"),
                            .text = text,
                        },
                    }}) });
                }
            }
        }
    }
    request.system = system.items;
    request.messages = messages.items;

    if (object.get("tools")) |tools_value| {
        if (ir.asArray(tools_value)) |tools| {
            var list = std.ArrayList(ir.Tool).empty;
            for (tools.items) |tool_value| {
                const tool = ir.asObject(tool_value) orelse continue;
                const function = ir.asObject(tool.get("function") orelse .null) orelse continue;
                const name = ir.getString(function, "name");
                if (name.len == 0) continue;
                try list.append(arena, .{
                    .name = name,
                    .description = ir.getString(function, "description"),
                    .schema = function.get("parameters"),
                    .strict = ir.getBool(function, "strict"),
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
                } else if (choice.get("function")) |function_value| {
                    if (ir.asObject(function_value)) |function| {
                        const function_name = ir.getString(function, "name");
                        if (function_name.len > 0) {
                            request.tool_choice = try std.fmt.allocPrint(arena, "name:{s}", .{function_name});
                        }
                    }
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
                if (std.mem.eql(u8, kind, "text") or std.mem.eql(u8, kind, "input_text") or std.mem.eql(u8, kind, "output_text")) {
                    const text = ir.getString(item, "text");
                    if (text.len > 0) try parts.append(arena, .{ .text = text });
                } else if (std.mem.eql(u8, kind, "image_url")) {
                    if (item.get("image_url")) |image_value| {
                        if (ir.asObject(image_value)) |image| {
                            try appendImage(arena, parts, ir.getString(image, "url"));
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

fn contentText(content: std.json.Value) []const u8 {
    return switch (content) {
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

fn firstNonEmpty(values: []const []const u8) []const u8 {
    for (values) |value| if (value.len > 0) return value;
    return "";
}

pub fn build(
    arena: std.mem.Allocator,
    request: ir.Request,
    model: []const u8,
) !std.json.Value {
    var out: std.json.ObjectMap = .empty;
    try ir.put(&out, arena, "model", .{ .string = model });

    var messages = ir.emptyArray(arena);
    if (request.system.len > 0) {
        var system: std.json.ObjectMap = .empty;
        try ir.put(&system, arena, "role", .{ .string = "system" });
        try ir.put(&system, arena, "content", .{ .string = request.system });
        try messages.append(.{ .object = system });
    }

    for (request.messages) |message| {
        switch (message.role) {
            .assistant => {
                var out_message: std.json.ObjectMap = .empty;
                try ir.put(&out_message, arena, "role", .{ .string = "assistant" });

                var text = std.ArrayList(u8).empty;
                var reasoning = std.ArrayList(u8).empty;
                var calls = ir.emptyArray(arena);
                for (message.parts) |part| switch (part) {
                    .text => |value| try text.appendSlice(arena, value),
                    .thinking => |thinking| try reasoning.appendSlice(arena, thinking.text),
                    .tool_call => |call| {
                        var call_out: std.json.ObjectMap = .empty;
                        try ir.put(&call_out, arena, "id", .{ .string = call.id });
                        try ir.put(&call_out, arena, "type", .{ .string = "function" });
                        var function: std.json.ObjectMap = .empty;
                        try ir.put(&function, arena, "name", .{ .string = call.name });
                        try ir.put(&function, arena, "arguments", .{ .string = call.args });
                        try ir.put(&call_out, arena, "function", .{ .object = function });
                        try calls.append(.{ .object = call_out });
                    },
                    else => {},
                };
                if (reasoning.items.len > 0) {
                    try ir.put(&out_message, arena, "reasoning_content", .{ .string = reasoning.items });
                }
                if (text.items.len > 0) {
                    try ir.put(&out_message, arena, "content", .{ .string = text.items });
                } else if (calls.items.len == 0) {
                    try ir.put(&out_message, arena, "content", .{ .string = "" });
                } else {
                    try ir.put(&out_message, arena, "content", .null);
                }
                if (calls.items.len > 0) try ir.put(&out_message, arena, "tool_calls", .{ .array = calls });
                try messages.append(.{ .object = out_message });
            },
            .user, .tool => {
                // Tool results must directly follow the assistant's
                // tool_calls; emit them before the user's own content.
                for (message.parts) |part| switch (part) {
                    .tool_result => |result| {
                        var tool: std.json.ObjectMap = .empty;
                        try ir.put(&tool, arena, "role", .{ .string = "tool" });
                        try ir.put(&tool, arena, "tool_call_id", .{ .string = result.call_id });
                        var content = result.text;
                        if (result.images.len > 0) {
                            const note = if (result.images.len == 1)
                                "\n\n[The tool returned an image; it follows in the next message.]"
                            else
                                "\n\n[The tool returned images; they follow in the next message.]";
                            content = try std.fmt.allocPrint(arena, "{s}{s}", .{ result.text, note });
                        }
                        try ir.put(&tool, arena, "content", .{ .string = content });
                        try messages.append(.{ .object = tool });
                    },
                    else => {},
                };

                var user: std.json.ObjectMap = .empty;
                try ir.put(&user, arena, "role", .{ .string = "user" });
                var parts = ir.emptyArray(arena);
                var plain = true;
                for (message.parts) |part| switch (part) {
                    .text => |value| try parts.append(.{ .object = try textPart(arena, value) }),
                    .image => |image| {
                        plain = false;
                        try parts.append(.{ .object = try imagePart(arena, image) });
                    },
                    else => {},
                };
                if (parts.items.len > 0) {
                    if (plain) {
                        var text = std.ArrayList(u8).empty;
                        for (parts.items) |part_value| {
                            const part = ir.asObject(part_value) orelse continue;
                            try text.appendSlice(arena, ir.getString(part, "text"));
                        }
                        try ir.put(&user, arena, "content", .{ .string = text.items });
                    } else {
                        try ir.put(&user, arena, "content", .{ .array = parts });
                    }
                    try messages.append(.{ .object = user });
                }
            },
            .system => {},
        }
    }
    try ir.put(&out, arena, "messages", .{ .array = messages });

    if (request.max_tokens > 0) try ir.put(&out, arena, "max_tokens", .{ .integer = request.max_tokens });
    if (request.temperature) |temperature| try ir.put(&out, arena, "temperature", .{ .float = temperature });
    if (request.top_p) |top_p| try ir.put(&out, arena, "top_p", .{ .float = top_p });
    if (request.stop.len > 0) {
        var stops = ir.emptyArray(arena);
        for (request.stop) |stop| try stops.append(.{ .string = stop });
        try ir.put(&out, arena, "stop", .{ .array = stops });
    }
    try ir.put(&out, arena, "stream", .{ .bool = request.stream });
    if (request.stream) {
        var options: std.json.ObjectMap = .empty;
        try ir.put(&options, arena, "include_usage", .{ .bool = true });
        try ir.put(&out, arena, "stream_options", .{ .object = options });
    }
    if (request.effort.len > 0) {
        try ir.put(&out, arena, "reasoning_effort", .{ .string = request.effort });
    }

    if (request.tools.len > 0) {
        var tools = ir.emptyArray(arena);
        for (request.tools) |tool| {
            var tool_out: std.json.ObjectMap = .empty;
            try ir.put(&tool_out, arena, "type", .{ .string = "function" });
            var function: std.json.ObjectMap = .empty;
            try ir.put(&function, arena, "name", .{ .string = tool.name });
            if (tool.description.len > 0) try ir.put(&function, arena, "description", .{ .string = tool.description });
            if (tool.schema) |schema| {
                if (schema == .object) try ir.put(&function, arena, "parameters", schema);
            }
            try ir.put(&tool_out, arena, "function", .{ .object = function });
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
            var function: std.json.ObjectMap = .empty;
            try ir.put(&function, arena, "name", .{ .string = request.tool_choice["name:".len..] });
            try ir.put(&choice, arena, "function", .{ .object = function });
            try ir.put(&out, arena, "tool_choice", .{ .object = choice });
        }
    }

    return .{ .object = out };
}

fn textPart(arena: std.mem.Allocator, text: []const u8) !std.json.ObjectMap {
    var part: std.json.ObjectMap = .empty;
    try ir.put(&part, arena, "type", .{ .string = "text" });
    try ir.put(&part, arena, "text", .{ .string = text });
    return part;
}

fn imagePart(arena: std.mem.Allocator, image: ir.Image) !std.json.ObjectMap {
    var image_out: std.json.ObjectMap = .empty;
    if (image.url.len > 0) {
        try ir.put(&image_out, arena, "url", .{ .string = image.url });
    } else {
        const url = try std.fmt.allocPrint(arena, "data:{s};base64,{s}", .{ image.media_type, image.data });
        try ir.put(&image_out, arena, "url", .{ .string = url });
    }
    var part: std.json.ObjectMap = .empty;
    try ir.put(&part, arena, "type", .{ .string = "image_url" });
    try ir.put(&part, arena, "image_url", .{ .object = image_out });
    return part;
}

pub fn resultFromJson(arena: std.mem.Allocator, root: std.json.Value) ir.Result {
    const object = ir.asObject(root) orelse return .{};
    var result: ir.Result = .{ .id = ir.getString(object, "id"), .usage = usageFrom(object) };
    if (object.get("choices")) |choices_value| {
        if (ir.asArray(choices_value)) |choices| {
            if (choices.items.len > 0) {
                const choice = ir.asObject(choices.items[0]) orelse return result;
                result.stop = ir.getString(choice, "finish_reason");
                if (choice.get("message")) |message_value| {
                    const message = ir.asObject(message_value) orelse return result;
                    var parts = std.ArrayList(ir.Part).empty;
                    const reasoning = firstNonEmpty(&.{
                        ir.getString(message, "reasoning_content"),
                        ir.getString(message, "reasoning"),
                        ir.getString(message, "reasoning_text"),
                    });
                    if (reasoning.len > 0) parts.append(arena, .{ .thinking = .{ .text = reasoning } }) catch {};
                    const content = contentText(message.get("content") orelse .null);
                    if (content.len > 0) parts.append(arena, .{ .text = content }) catch {};
                    if (message.get("tool_calls")) |calls_value| {
                        if (ir.asArray(calls_value)) |calls| {
                            for (calls.items) |call_value| {
                                const call = ir.asObject(call_value) orelse continue;
                                const function = ir.asObject(call.get("function") orelse .null) orelse continue;
                                parts.append(arena, .{ .tool_call = .{
                                    .id = ir.getString(call, "id"),
                                    .name = ir.getString(function, "name"),
                                    .args = ir.getString(function, "arguments"),
                                } }) catch break;
                            }
                        }
                    }
                    result.parts = parts.items;
                }
            }
        }
    }
    return result;
}

fn usageFrom(object: std.json.ObjectMap) usage_mod.Usage {
    var usage: usage_mod.Usage = .{};
    if (object.get("usage")) |usage_value| {
        if (ir.asObject(usage_value)) |usage_object| {
            usage.output_tokens = ir.getInt(usage_object, "completion_tokens");
            if (usage_object.get("prompt_tokens_details")) |details_value| {
                if (ir.asObject(details_value)) |details| {
                    usage.cache_read_tokens = ir.getInt(details, "cached_tokens");
                    usage.cache_creation_tokens = ir.getInt(details, "cache_write_tokens");
                }
            }
            const prompt = ir.getInt(usage_object, "prompt_tokens");
            usage.input_tokens = @max(prompt - usage.cache_read_tokens - usage.cache_creation_tokens, 0);
            usage.cost_usd = ir.getFloat(usage_object, "cost") orelse 0;
        }
    }
    return usage;
}

pub fn render(
    arena: std.mem.Allocator,
    result: ir.Result,
    model: []const u8,
    created: i64,
) !std.json.Value {
    var out: std.json.ObjectMap = .empty;
    try ir.put(&out, arena, "id", .{ .string = if (result.id.len > 0) result.id else "chatcmpl-cabz" });
    try ir.put(&out, arena, "object", .{ .string = "chat.completion" });
    try ir.put(&out, arena, "created", .{ .integer = created });
    try ir.put(&out, arena, "model", .{ .string = model });

    var message: std.json.ObjectMap = .empty;
    try ir.put(&message, arena, "role", .{ .string = "assistant" });

    var text = std.ArrayList(u8).empty;
    var reasoning = std.ArrayList(u8).empty;
    var calls = ir.emptyArray(arena);
    for (result.parts) |part| switch (part) {
        .text => |value| try text.appendSlice(arena, value),
        .thinking => |thinking| try reasoning.appendSlice(arena, thinking.text),
        .tool_call => |call| {
            var call_out: std.json.ObjectMap = .empty;
            try ir.put(&call_out, arena, "id", .{ .string = call.id });
            try ir.put(&call_out, arena, "type", .{ .string = "function" });
            var function: std.json.ObjectMap = .empty;
            try ir.put(&function, arena, "name", .{ .string = call.name });
            try ir.put(&function, arena, "arguments", .{ .string = call.args });
            try ir.put(&call_out, arena, "function", .{ .object = function });
            try calls.append(.{ .object = call_out });
        },
        else => {},
    };
    if (reasoning.items.len > 0) try ir.put(&message, arena, "reasoning_content", .{ .string = reasoning.items });
    if (text.items.len > 0) {
        try ir.put(&message, arena, "content", .{ .string = text.items });
    } else {
        try ir.put(&message, arena, "content", .null);
    }
    if (calls.items.len > 0) try ir.put(&message, arena, "tool_calls", .{ .array = calls });

    var choice: std.json.ObjectMap = .empty;
    try ir.put(&choice, arena, "index", .{ .integer = 0 });
    try ir.put(&choice, arena, "message", .{ .object = message });
    try ir.put(&choice, arena, "finish_reason", .{ .string = finishReason(result.stop) });

    var choices = ir.emptyArray(arena);
    try choices.append(.{ .object = choice });
    try ir.put(&out, arena, "choices", .{ .array = choices });
    try ir.put(&out, arena, "usage", .{ .object = usageObject(arena, result.usage) });
    return .{ .object = out };
}

fn finishReason(stop: []const u8) []const u8 {
    if (std.mem.eql(u8, stop, "max_tokens") or std.mem.eql(u8, stop, "length")) return "length";
    if (std.mem.eql(u8, stop, "tool_use") or std.mem.eql(u8, stop, "tool_calls")) return "tool_calls";
    if (std.mem.eql(u8, stop, "content_filter") or std.mem.eql(u8, stop, "refusal")) return "content_filter";
    return "stop";
}

pub fn usageObject(arena: std.mem.Allocator, usage: usage_mod.Usage) std.json.ObjectMap {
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

test "read chat request with tools" {
    const json =
        "{\"model\":\"m\",\"max_tokens\":50,\"temperature\":0.2,\"stream\":true," ++
        "\"messages\":[{\"role\":\"system\",\"content\":\"sys\"},{\"role\":\"user\",\"content\":\"ls\"}]," ++
        "\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"ls\",\"parameters\":{\"type\":\"object\"}}}]," ++
        "\"tool_choice\":\"auto\"}";
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const request = try read(arena, parsed.value);
    try testing.expectEqualStrings("m", request.model);
    try testing.expectEqualStrings("sys", request.system);
    try testing.expect(request.stream);
    try testing.expectEqualStrings("ls", request.tools[0].name);
    try testing.expectEqualStrings("auto", request.tool_choice);

    const built = try build(arena, request, "m2");
    const object = ir.asObject(built).?;
    try testing.expectEqualStrings("m2", ir.getString(object, "model"));
    try testing.expect(ir.getBool(object, "stream"));
}

test "read chat tool call and result" {
    const json =
        "{\"model\":\"m\",\"messages\":[" ++
        "{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"ls\",\"arguments\":\"{\\\"d\\\":\\\".\\\"}\"}}]}," ++
        "{\"role\":\"tool\",\"tool_call_id\":\"call_1\",\"content\":\"a.go\"}]}";
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const request = try read(arena_state.allocator(), parsed.value);
    try testing.expectEqual(@as(usize, 2), request.messages.len);
    try testing.expectEqualStrings("call_1", request.messages[0].parts[0].tool_call.id);
    try testing.expectEqualStrings("call_1", request.messages[1].parts[0].tool_result.call_id);
}

test "render chat completion" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = ir.Result{
        .parts = &.{
            .{ .text = "hello" },
            .{ .tool_call = .{ .id = "toolu_1", .name = "ls", .args = "{\"dir\":\".\"}" } },
        },
        .stop = "tool_use",
        .usage = .{ .input_tokens = 7, .cache_read_tokens = 3, .output_tokens = 4 },
    };
    const rendered = try render(arena, result, "m", 1);
    const object = ir.asObject(rendered).?;
    const choices = ir.asArray(object.get("choices").?).?;
    const choice = ir.asObject(choices.items[0]).?;
    try testing.expectEqualStrings("tool_calls", ir.getString(choice, "finish_reason"));
    const usage_object = ir.asObject(object.get("usage").?).?;
    try testing.expectEqual(@as(i64, 10), ir.getInt(usage_object, "prompt_tokens"));
}
