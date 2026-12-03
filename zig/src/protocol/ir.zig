//! Small protocol-neutral request/response IR, inspired by Magpie's
//! `internal/gateway/ir.go` (MIT). It is intentionally smaller: text, images,
//! tool calls/results, and thinking — enough to translate Anthropic Messages
//! and OpenAI Chat Completions.

const std = @import("std");
const usage_mod = @import("../usage.zig");

pub const Role = enum {
    system,
    user,
    assistant,
    tool,
};

pub const Image = struct {
    media_type: []const u8 = "",
    data: []const u8 = "",
    url: []const u8 = "",
};

pub const ToolCall = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    args: []const u8 = "{}",
};

pub const ToolResult = struct {
    call_id: []const u8 = "",
    text: []const u8 = "",
    is_error: bool = false,
    images: []const Image = &.{},
};

pub const Thinking = struct {
    text: []const u8 = "",
    signature: []const u8 = "",
};

pub const Part = union(enum) {
    text: []const u8,
    image: Image,
    tool_call: ToolCall,
    tool_result: ToolResult,
    thinking: Thinking,
};

pub const Message = struct {
    role: Role,
    parts: []const Part = &.{},
};

pub const Tool = struct {
    name: []const u8 = "",
    description: []const u8 = "",
    schema: ?std.json.Value = null,
    strict: bool = false,
};

pub const Request = struct {
    model: []const u8 = "",
    system: []const u8 = "",
    messages: []const Message = &.{},
    tools: []const Tool = &.{},
    tool_choice: []const u8 = "",
    max_tokens: i64 = 0,
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    stop: []const []const u8 = &.{},
    stream: bool = false,
    effort: []const u8 = "",
    thinking: bool = false,
    think_off: bool = false,
};

pub const Result = struct {
    id: []const u8 = "",
    parts: []const Part = &.{},
    stop: []const u8 = "",
    usage: usage_mod.Usage = .{},
};

pub const ReadError = error{
    InvalidRequest,
    OutOfMemory,
};

pub const Protocol = enum {
    anthropic,
    chat,
    responses,
};

// ── JSON helpers ────────────────────────────────────────────────────────

pub fn asObject(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

pub fn asArray(value: std.json.Value) ?std.json.Array {
    return switch (value) {
        .array => |array| array,
        else => null,
    };
}

pub fn getString(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return switch (value) {
        .string => |text| text,
        else => "",
    };
}

pub fn getInt(object: std.json.ObjectMap, key: []const u8) i64 {
    const value = object.get(key) orelse return 0;
    return switch (value) {
        .integer => |integer| integer,
        .float => |float| @intFromFloat(float),
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch 0,
        else => 0,
    };
}

pub fn getFloat(object: std.json.ObjectMap, key: []const u8) ?f64 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

pub fn getBool(object: std.json.ObjectMap, key: []const u8) bool {
    const value = object.get(key) orelse return false;
    return switch (value) {
        .bool => |boolean| boolean,
        else => false,
    };
}

pub fn put(object: *std.json.ObjectMap, arena: std.mem.Allocator, key: []const u8, value: std.json.Value) !void {
    try object.put(arena, key, value);
}

pub fn stringValue(text: []const u8) std.json.Value {
    return .{ .string = text };
}

pub fn intValue(integer: i64) std.json.Value {
    return .{ .integer = integer };
}

pub fn floatValue(float: f64) std.json.Value {
    return .{ .float = float };
}

pub fn boolValue(boolean: bool) std.json.Value {
    return .{ .bool = boolean };
}

pub fn nullValue() std.json.Value {
    return .null;
}

pub fn jsonTo(args: []const u8, arena: std.mem.Allocator) std.json.Value {
    if (args.len == 0) return .{ .object = .empty };
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{
        .parse_numbers = false,
    }) catch return .{ .object = .empty };
    return switch (value) {
        .object => value,
        .array => value,
        else => .{ .object = .empty },
    };
}

pub fn stringify(arena: std.mem.Allocator, value: std.json.Value) ![]u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

pub fn emptyArray(arena: std.mem.Allocator) std.json.Array {
    return std.json.Array.init(arena);
}

pub fn stopString(object: std.json.ObjectMap, key: []const u8, arena: std.mem.Allocator) ![]const []const u8 {
    const value = object.get(key) orelse return &.{};
    switch (value) {
        .string => |text| {
            const list = try arena.alloc([]const u8, 1);
            list[0] = text;
            return list;
        },
        .array => |array| {
            var result = std.ArrayList([]const u8).empty;
            for (array.items) |item| {
                if (item == .string) try result.append(arena, item.string);
            }
            return result.items;
        },
        else => return &.{},
    }
}
