//! Token/cost extraction for Anthropic Messages, OpenAI Chat Completions, and
//! OpenAI Responses responses (both JSON and SSE).

const std = @import("std");

pub const Usage = struct {
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    cache_read_tokens: i64 = 0,
    cache_creation_tokens: i64 = 0,
    cost_usd: f64 = 0,

    pub fn totalTokens(self: Usage) i64 {
        return self.input_tokens + self.cache_read_tokens + self.cache_creation_tokens + self.output_tokens;
    }

    /// Merge by taking the maximum of each field. Streams report cumulative
    /// counters (message_start then message_delta), so max avoids double count.
    pub fn merge(self: *Usage, other: Usage) void {
        self.input_tokens = @max(self.input_tokens, other.input_tokens);
        self.output_tokens = @max(self.output_tokens, other.output_tokens);
        self.cache_read_tokens = @max(self.cache_read_tokens, other.cache_read_tokens);
        self.cache_creation_tokens = @max(self.cache_creation_tokens, other.cache_creation_tokens);
        self.cost_usd = @max(self.cost_usd, other.cost_usd);
    }
};

/// Parse a complete JSON response body (non-streaming).
pub fn fromJson(allocator: std.mem.Allocator, body: []const u8) Usage {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{
        .parse_numbers = false,
    }) catch return .{};
    defer parsed.deinit();

    var result: Usage = .{};
    mergeFromValue(&result, parsed.value);
    return result;
}

/// Incremental SSE usage parser. Feed arbitrary byte chunks; call `finish`
/// once at end of stream. Only lines containing `"usage"` are JSON-parsed.
pub const StreamParser = struct {
    buffer: std.ArrayList(u8) = .empty,
    usage: Usage = .{},

    const max_line_bytes = 1024 * 1024;

    pub fn feed(self: *StreamParser, allocator: std.mem.Allocator, chunk: []const u8) void {
        self.buffer.appendSlice(allocator, chunk) catch return;

        while (std.mem.findScalar(u8, self.buffer.items, '\n')) |index| {
            const line = self.buffer.items[0..index];
            self.processLine(allocator, line);
            const rest = self.buffer.items[index + 1 ..];
            std.mem.copyForwards(u8, self.buffer.items[0..rest.len], rest);
            self.buffer.items.len = rest.len;
        }

        // A misbehaving upstream should not make the buffer grow forever.
        if (self.buffer.items.len > max_line_bytes) {
            self.buffer.clearRetainingCapacity();
        }
    }

    pub fn finish(self: *StreamParser, allocator: std.mem.Allocator) Usage {
        if (self.buffer.items.len > 0) {
            self.processLine(allocator, self.buffer.items);
        }
        self.buffer.deinit(allocator);
        self.buffer = .empty;
        return self.usage;
    }

    fn processLine(self: *StreamParser, allocator: std.mem.Allocator, raw_line: []const u8) void {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (!std.mem.startsWith(u8, line, "data:")) return;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (data.len == 0 or std.mem.eql(u8, data, "[DONE]")) return;
        if (std.mem.find(u8, data, "\"usage\"") == null) return;

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{
            .parse_numbers = false,
        }) catch return;
        defer parsed.deinit();

        mergeFromValue(&self.usage, parsed.value);
    }
};

/// Find a `usage` object under the response root (also `message.usage` and
/// `response.usage` used by Anthropic / OpenAI Responses streaming events).
fn mergeFromValue(result: *Usage, value: std.json.Value) void {
    switch (value) {
        .object => |object| {
            if (object.get("usage")) |usage_value| {
                if (usage_value == .object) mergeObject(result, usage_value.object);
            }
            if (object.get("message")) |message| mergeFromValue(result, message);
            if (object.get("response")) |response| mergeFromValue(result, response);
            if (object.get("data")) |data| mergeFromValue(result, data);
        },
        .array => |array| {
            for (array.items) |item| mergeFromValue(result, item);
        },
        else => {},
    }
}

fn mergeObject(result: *Usage, object: std.json.ObjectMap) void {
    var usage: Usage = .{};

    usage.input_tokens = @max(number(object, "input_tokens"), number(object, "prompt_tokens"));
    usage.output_tokens = @max(number(object, "output_tokens"), number(object, "completion_tokens"));
    usage.cache_read_tokens = @max(
        number(object, "cache_read_input_tokens"),
        number(object, "cache_read_tokens"),
    );
    usage.cache_read_tokens = @max(usage.cache_read_tokens, nestedNumber(object, "prompt_tokens_details", "cached_tokens"));
    usage.cache_read_tokens = @max(usage.cache_read_tokens, nestedNumber(object, "input_tokens_details", "cached_tokens"));
    usage.cache_creation_tokens = @max(
        number(object, "cache_creation_input_tokens"),
        number(object, "cache_creation_tokens"),
    );
    usage.cost_usd = @max(0, @max(numberFloat(object, "cost"), numberFloat(object, "cost_usd")));

    result.merge(usage);
}

fn number(object: std.json.ObjectMap, key: []const u8) i64 {
    const value = object.get(key) orelse return 0;
    return switch (value) {
        .integer => |integer| integer,
        .float => |float| @intFromFloat(@max(0, float)),
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch 0,
        else => 0,
    };
}

fn numberFloat(object: std.json.ObjectMap, key: []const u8) f64 {
    const value = object.get(key) orelse return 0;
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch 0,
        else => 0,
    };
}

fn nestedNumber(object: std.json.ObjectMap, outer: []const u8, inner: []const u8) i64 {
    const value = object.get(outer) orelse return 0;
    if (value != .object) return 0;
    return number(value.object, inner);
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "anthropic non-stream usage" {
    const usage = fromJson(testing.allocator,
        \\{"type":"message","usage":{"input_tokens":12,"output_tokens":34,"cache_read_input_tokens":5,"cache_creation_input_tokens":6,"cost":0.25}}
    );
    try testing.expectEqual(@as(i64, 12), usage.input_tokens);
    try testing.expectEqual(@as(i64, 34), usage.output_tokens);
    try testing.expectEqual(@as(i64, 5), usage.cache_read_tokens);
    try testing.expectEqual(@as(i64, 6), usage.cache_creation_tokens);
    try testing.expectApproxEqAbs(@as(f64, 0.25), usage.cost_usd, 0.000001);
    try testing.expectEqual(@as(i64, 57), usage.totalTokens());
}

test "openai non-stream usage" {
    const usage = fromJson(testing.allocator,
        \\{"object":"chat.completion","usage":{"prompt_tokens":100,"completion_tokens":20,"prompt_tokens_details":{"cached_tokens":40}}}
    );
    try testing.expectEqual(@as(i64, 100), usage.input_tokens);
    try testing.expectEqual(@as(i64, 20), usage.output_tokens);
    try testing.expectEqual(@as(i64, 40), usage.cache_read_tokens);
}

test "sse usage across chunk boundaries" {
    var parser: StreamParser = .{};
    const chunks = [_][]const u8{
        "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\n",
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"hi\"}}\n\n",
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":9}}\n\n",
    };
    for (chunks) |chunk| {
        // Split each chunk at an awkward point to exercise buffering.
        const mid = chunk.len / 2;
        parser.feed(testing.allocator, chunk[0..mid]);
        parser.feed(testing.allocator, chunk[mid..]);
    }
    const usage = parser.finish(testing.allocator);
    try testing.expectEqual(@as(i64, 7), usage.input_tokens);
    try testing.expectEqual(@as(i64, 9), usage.output_tokens);
}

test "openai stream final usage" {
    var parser: StreamParser = .{};
    parser.feed(testing.allocator, "data: {\"choices\":[{\"delta\":{\"content\":\"x\"}}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":4}}\n\n" ++
        "data: [DONE]\n\n");
    const usage = parser.finish(testing.allocator);
    try testing.expectEqual(@as(i64, 3), usage.input_tokens);
    try testing.expectEqual(@as(i64, 4), usage.output_tokens);
}
