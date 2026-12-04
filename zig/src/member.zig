//! Which provider and model answered a reply (Magpie `internal/gateway/member.go`).
//!
//! Every gateway reply names its member in `X-Magpie-Provider` (the
//! provider's id) and `X-Magpie-Model` (`provider/model`, the model that
//! went upstream). The body names the model the agent asked for whenever
//! the request went out under another name — a group's member, an alias, a
//! provider/model id — since agents compare the two and warn when they
//! differ. A request that went out under the name it asked for keeps the
//! vendor's own text.
//!
//! The naming is applied to a whole JSON body and to each `data:` line of
//! an event stream, line by line, leaving every other byte as it was.

const std = @import("std");
const ir = @import("protocol/ir.zig");

/// Where a protocol's replies name their model.
pub fn pathsFor(protocol: ir.Protocol) []const []const u8 {
    const chat = [_][]const u8{"model"};
    const responses = [_][]const u8{ "model", "response.model" };
    const anthropic = [_][]const u8{ "model", "message.model" };
    return switch (protocol) {
        .chat => &chat,
        .responses => &responses,
        .anthropic => &anthropic,
    };
}

/// The name a reply's model should say, "" for the vendor's own: the model
/// the agent asked for when the try went out under another name.
pub fn target(asked: []const u8, wire: []const u8) []const u8 {
    if (asked.len == 0 or wire.len == 0) return "";
    if (std.mem.eql(u8, asked, wire)) return "";
    return asked;
}

const model_key = "\"model";

pub const Span = struct {
    start: usize, // first byte of the value, quotes included
    end: usize, // one past the last quote
};

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn skipWhitespace(json: []const u8, from: usize) usize {
    var i = from;
    while (i < json.len and isWhitespace(json[i])) : (i += 1) {}
    return i;
}

/// The end of the string starting at `start` (a quote), past the closing
/// quote. Escapes are skipped; an unterminated string yields null.
fn scanString(json: []const u8, start: usize) ?usize {
    if (start >= json.len or json[start] != '"') return null;
    var i = start + 1;
    while (i < json.len) {
        switch (json[i]) {
            '"' => return i + 1,
            '\\' => i += 2,
            else => i += 1,
        }
    }
    return null;
}

/// One past the end of the value starting at `start`.
fn skipValue(json: []const u8, start: usize) ?usize {
    const i = skipWhitespace(json, start);
    if (i >= json.len) return null;
    switch (json[i]) {
        '"' => return scanString(json, i),
        '{', '[' => {
            var depth: usize = 0;
            var at = i;
            while (at < json.len) {
                switch (json[at]) {
                    '"' => {
                        at = scanString(json, at) orelse return null;
                        continue;
                    },
                    '{', '[' => {
                        depth += 1;
                        at += 1;
                    },
                    '}', ']' => {
                        depth -= 1;
                        at += 1;
                        if (depth == 0) return at;
                    },
                    else => at += 1,
                }
            }
            return null;
        },
        else => {
            var at = i;
            while (at < json.len and !isWhitespace(json[at]) and
                json[at] != ',' and json[at] != '}' and json[at] != ']') : (at += 1)
            {}
            return at;
        },
    }
}

/// The span of the string value at a dotted path (`model`, `message.model`,
/// `response.model`) in valid JSON. Keys are not unescaped, so a path only
/// matches plain key text, which is all Magpie's replies use.
pub fn findByPath(json: []const u8, start: usize, path: []const []const u8) ?Span {
    if (path.len == 0) return null;
    var i = skipWhitespace(json, start);
    if (i >= json.len or json[i] != '{') return null;
    i = skipWhitespace(json, i + 1);
    while (i < json.len) {
        if (json[i] == '}') return null;
        const key_end = scanString(json, i) orelse return null;
        const key = json[i + 1 .. key_end - 1];
        i = skipWhitespace(json, key_end);
        if (i >= json.len or json[i] != ':') return null;
        i = skipWhitespace(json, i + 1);
        const value_end = skipValue(json, i) orelse return null;
        if (std.mem.eql(u8, key, path[0])) {
            if (path.len == 1) {
                if (json[i] == '"') return .{ .start = i, .end = value_end };
            } else if (json[i] == '{') {
                return findByPath(json, i, path[1..]);
            }
        }
        i = skipWhitespace(json, value_end);
        if (i < json.len and json[i] == ',') {
            i = skipWhitespace(json, i + 1);
            continue;
        }
        return null;
    }
    return null;
}

fn quotedName(allocator: std.mem.Allocator, id: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(allocator, id, .{});
}

fn replaceSpans(
    allocator: std.mem.Allocator,
    body: []const u8,
    spans: []Span,
    quoted: []const u8,
) ![]const u8 {
    // Replace from the back so earlier offsets stay valid.
    var cut = spans.len;
    while (cut > 1) : (cut -= 1) {
        var index: usize = 0;
        while (index + 1 < cut) : (index += 1) {
            if (spans[index].start > spans[index + 1].start) {
                const swap = spans[index];
                spans[index] = spans[index + 1];
                spans[index + 1] = swap;
            }
        }
    }
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var cursor: usize = 0;
    for (spans) |span| {
        try out.appendSlice(allocator, body[cursor..span.start]);
        try out.appendSlice(allocator, quoted);
        cursor = span.end;
    }
    try out.appendSlice(allocator, body[cursor..]);
    return out.items;
}

/// `body` with `id` for the model it names at one of `paths`, the rest of
/// the bytes as they were; `body` itself when nothing changed.
pub fn nameJson(
    allocator: std.mem.Allocator,
    body: []const u8,
    id: []const u8,
    paths: []const []const u8,
) ![]const u8 {
    if (id.len == 0 or std.mem.find(u8, body, model_key) == null) return body;
    const valid = std.json.validate(allocator, body) catch false;
    if (!valid) return body;

    var spans: [4]Span = undefined;
    var count: usize = 0;
    for (paths) |path| {
        var segments: [2][]const u8 = undefined;
        const parts = splitPath(path, &segments);
        const span = findByPath(body, 0, parts) orelse continue;
        spans[count] = span;
        count += 1;
    }
    if (count == 0) return body;

    const quoted = try quotedName(allocator, id);
    var changed: [4]Span = undefined;
    var changed_count: usize = 0;
    for (spans[0..count]) |span| {
        if (std.mem.eql(u8, body[span.start..span.end], quoted)) continue;
        changed[changed_count] = span;
        changed_count += 1;
    }
    if (changed_count == 0) return body;
    return replaceSpans(allocator, body, changed[0..changed_count], quoted);
}

fn splitPath(path: []const u8, storage: *[2][]const u8) []const []const u8 {
    if (std.mem.findScalar(u8, path, '.')) |dot| {
        storage[0] = path[0..dot];
        storage[1] = path[dot + 1 ..];
        return storage[0..2];
    }
    storage[0] = path;
    return storage[0..1];
}

/// One event-stream line with `id` for the model its data names; the line
/// itself when it names none, is not JSON, or already says `id`.
pub fn nameLine(
    allocator: std.mem.Allocator,
    line: []const u8,
    id: []const u8,
    paths: []const []const u8,
) ![]const u8 {
    if (id.len == 0 or std.mem.find(u8, line, model_key) == null) return line;
    const prefix = "data:";
    if (!std.mem.startsWith(u8, line, prefix)) return line;

    var at: usize = prefix.len;
    while (at < line.len and line[at] == ' ') : (at += 1) {}
    var end: usize = line.len;
    while (end > at and (line[end - 1] == '\n' or line[end - 1] == '\r')) : (end -= 1) {}
    const data = line[at..end];
    if (data.len == 0 or data[0] != '{') return line;

    const named = try nameJson(allocator, data, id, paths);
    if (named.ptr == data.ptr and named.len == data.len) return line;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, line[0..at]);
    try out.appendSlice(allocator, named);
    try out.appendSlice(allocator, line[end..]);
    return out.items;
}

/// A run of an event stream's lines, each one named; a run that names no
/// model is the same slice back.
pub fn nameLines(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    id: []const u8,
    paths: []const []const u8,
) ![]const u8 {
    if (id.len == 0 or std.mem.find(u8, bytes, model_key) == null) return bytes;
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var changed = false;
    var start: usize = 0;
    while (start < bytes.len) {
        const newline = std.mem.findScalar(u8, bytes[start..], '\n');
        const end = if (newline) |rel| start + rel + 1 else bytes.len;
        const named = try nameLine(allocator, bytes[start..end], id, paths);
        if (named.ptr != bytes[start..end].ptr or named.len != end - start) changed = true;
        try out.appendSlice(allocator, named);
        start = end;
    }
    if (!changed) {
        out.deinit(allocator);
        return bytes;
    }
    return out.items;
}

/// A writer that names each complete line of an event stream as it goes,
/// holding a line's tail until its newline arrives. Wrap the writer the
/// translator or upstream passthrough writes into. `finish` writes the
/// last, newline-less line.
pub const LineWriter = struct {
    allocator: std.mem.Allocator,
    out: *std.Io.Writer,
    id: []const u8,
    paths: []const []const u8,
    pending: std.ArrayList(u8) = .empty,
    writer: std.Io.Writer,

    pub fn init(
        allocator: std.mem.Allocator,
        out: *std.Io.Writer,
        id: []const u8,
        paths: []const []const u8,
        buffer: []u8,
    ) LineWriter {
        return .{
            .allocator = allocator,
            .out = out,
            .id = id,
            .paths = paths,
            .writer = .{
                .buffer = buffer,
                .vtable = &.{ .drain = drain },
            },
        };
    }

    pub fn deinit(self: *LineWriter) void {
        self.pending.deinit(self.allocator);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *LineWriter = @alignCast(@fieldParentPtr("writer", w));
        if (w.end > 0) {
            self.pending.appendSlice(self.allocator, w.buffer[0..w.end]) catch return error.WriteFailed;
            w.end = 0;
        }
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            self.pending.appendSlice(self.allocator, slice) catch return error.WriteFailed;
            consumed += slice.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            self.pending.appendSlice(self.allocator, last) catch return error.WriteFailed;
            consumed += last.len;
        }
        self.pump() catch return error.WriteFailed;
        return consumed;
    }

    fn pump(self: *LineWriter) !void {
        var start: usize = 0;
        while (std.mem.findScalar(u8, self.pending.items[start..], '\n')) |rel| {
            const end = start + rel + 1;
            const named = try nameLine(self.allocator, self.pending.items[start..end], self.id, self.paths);
            try self.out.writeAll(named);
            start = end;
        }
        if (start > 0) {
            const rest = self.pending.items.len - start;
            std.mem.copyForwards(u8, self.pending.items[0..rest], self.pending.items[start..]);
            self.pending.shrinkRetainingCapacity(rest);
        }
    }

    /// Flush the writer, then write the last line even without a newline.
    pub fn finish(self: *LineWriter) !void {
        try self.writer.flush();
        if (self.pending.items.len > 0) {
            const named = try nameLine(self.allocator, self.pending.items, self.id, self.paths);
            try self.out.writeAll(named);
            self.pending.clearRetainingCapacity();
        }
    }
};

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

test "target names the asked model only when another went out" {
    try testing.expectEqualStrings("", target("group/auto", "group/auto"));
    try testing.expectEqualStrings("group/auto", target("group/auto", "glm-5.3"));
    try testing.expectEqualStrings("", target("", "glm-5.3"));
    try testing.expectEqualStrings("", target("group/auto", ""));
}

test "a reply line names its model in place" {
    const cases = [_]struct { input: []const u8, want: []const u8 }{
        .{ .input = "data: {\"model\":\"glm\",\"x\":1}\n", .want = "data: {\"model\":\"b/glm\",\"x\":1}\n" },
        .{ .input = "data:{\"message\":{\"model\":\"glm\"}}\r\n", .want = "data:{\"message\":{\"model\":\"b/glm\"}}\r\n" },
        .{ .input = "data: {\"response\":{\"id\":\"r\",\"model\":\"glm\"}}", .want = "data: {\"response\":{\"id\":\"r\",\"model\":\"b/glm\"}}" },
        .{ .input = "data: {\"modelVersion\":\"glm\"}\n", .want = "data: {\"modelVersion\":\"b/glm\"}\n" },
        .{ .input = "data: [DONE]\n", .want = "data: [DONE]\n" },
        .{ .input = "event: message_start\n", .want = "event: message_start\n" },
        .{ .input = "data: {\"delta\":{\"text\":\"\\\"model\\\":\"}}\n", .want = "data: {\"delta\":{\"text\":\"\\\"model\\\":\"}}\n" },
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all = [_][]const u8{ "model", "message.model", "response.model", "modelVersion" };
    for (cases) |case| {
        const got = try nameLine(arena, case.input, "b/glm", &all);
        try testing.expectEqualStrings(case.want, got);
    }
}

test "a whole body names its model in place" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        "{\"model\":\"asked\",\"x\":1}",
        try nameJson(arena, "{\"model\":\"v\",\"x\":1}", "asked", pathsFor(.chat)),
    );
    try testing.expectEqualStrings(
        "{\"id\":\"m\",\"message\":{\"model\":\"asked\"}}",
        try nameJson(arena, "{\"id\":\"m\",\"message\":{\"model\":\"v\"}}", "asked", pathsFor(.anthropic)),
    );
    try testing.expectEqualStrings(
        "{\"response\":{\"model\":\"asked\"},\"model\":\"asked\"}",
        try nameJson(arena, "{\"response\":{\"model\":\"v\"},\"model\":\"v\"}", "asked", pathsFor(.responses)),
    );
    // A body that already says it, or has no such field, is untouched.
    const same = "{\"model\":\"asked\"}";
    try testing.expectEqualStrings(same, try nameJson(arena, same, "asked", pathsFor(.chat)));
    const none = "{\"delta\":{\"text\":\"hi\"}}";
    try testing.expectEqualStrings(none, try nameJson(arena, none, "asked", pathsFor(.chat)));
    const bad = "{\"model\":";
    try testing.expectEqualStrings(bad, try nameJson(arena, bad, "asked", pathsFor(.chat)));
}

test "a run of lines names each complete line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const input = "event: response.created\ndata: {\"response\":{\"model\":\"v\"}}\n\nevent: response.output_text.delta\ndata: {\"delta\":\"hi\"}\n\ndata: {\"model\":\"v\"}\n";
    const want = "event: response.created\ndata: {\"response\":{\"model\":\"asked\"}}\n\nevent: response.output_text.delta\ndata: {\"delta\":\"hi\"}\n\ndata: {\"model\":\"v\"}\n";
    const paths = [_][]const u8{"response.model"};
    try testing.expectEqualStrings(want, try nameLines(arena, input, "asked", &paths));

    const plain = "data: {\"delta\":\"hi\"}\n\n";
    const same = try nameLines(arena, plain, "asked", &paths);
    try testing.expectEqual(plain.ptr, same.ptr);
}

test "line writer names events across chunk boundaries" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();

    var buffer: [8]u8 = undefined;
    var lines = LineWriter.init(arena, &out.writer, "asked", pathsFor(.anthropic), &buffer);
    defer lines.deinit();

    try lines.writer.writeAll("data: {\"message\":");
    try lines.writer.writeAll("{\"model\":\"v\"}}\n\ndata: {\"x\":");
    try lines.finish();
    try out.writer.flush();

    try testing.expectEqualStrings(
        "data: {\"message\":{\"model\":\"asked\"}}\n\ndata: {\"x\":",
        out.written(),
    );
}
