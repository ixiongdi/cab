//! Lossless JSON document for Magpie's data files.
//!
//! Magpie writes providers.json/settings.json with encoding/json, keeping
//! fields this port does not understand yet. Round-tripping through a typed
//! struct would drop them, so edits are made on the parsed raw tree and the
//! tree is written back with two-space indentation and a trailing newline,
//! matching `json.MarshalIndent(v, "", "  ")` plus `append(b, '\n')`.
//!
//! std.json.Value.object is a StringArrayHashMap, so insertion order is
//! preserved; numbers stay `number_string` so large integer ids and costs
//! are never reformatted. Duplicate fields use the last value, as Go's
//! encoding/json does.

const std = @import("std");

pub const Doc = struct {
    parsed: std.json.Parsed(std.json.Value),

    pub fn parse(allocator: std.mem.Allocator, data: []const u8) !Doc {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{
            .parse_numbers = false,
            .duplicate_field_behavior = .use_last,
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
        return .{ .parsed = parsed };
    }

    pub fn deinit(self: *Doc) void {
        self.parsed.deinit();
    }

    pub fn root(self: *Doc) *std.json.Value {
        return &self.parsed.value;
    }

    /// The document for read-only users (a store held behind `*const`).
    pub fn rootConst(self: *const Doc) *const std.json.Value {
        return &self.parsed.value;
    }

    /// The document as Magpie writes it: two-space indent and a final "\n".
    /// Caller owns the returned bytes.
    pub fn toBytes(self: *const Doc, allocator: std.mem.Allocator) ![]u8 {
        const body = try std.json.Stringify.valueAlloc(allocator, self.parsed.value, .{
            .whitespace = .indent_2,
        });
        errdefer allocator.free(body);
        const out = try allocator.alloc(u8, body.len + 1);
        @memcpy(out[0..body.len], body);
        out[body.len] = '\n';
        allocator.free(body);
        return out;
    }
};

/// Read a UTF-8 BOM if present, as Magpie's readers do.
pub fn stripBom(data: []const u8) []const u8 {
    if (std.mem.startsWith(u8, data, "\xEF\xBB\xBF")) return data[3..];
    return data;
}

pub fn get(value: *const std.json.Value, key: []const u8) ?std.json.Value {
    return switch (value.*) {
        .object => |object| object.get(key),
        else => null,
    };
}

pub fn getString(value: *const std.json.Value, key: []const u8) ?[]const u8 {
    const found = get(value, key) orelse return null;
    return switch (found) {
        .string => |text| text,
        else => null,
    };
}

pub fn getBool(value: *const std.json.Value, key: []const u8) ?bool {
    const found = get(value, key) orelse return null;
    return switch (found) {
        .bool => |flag| flag,
        else => null,
    };
}

pub fn getInt(value: *const std.json.Value, key: []const u8) ?i64 {
    const found = get(value, key) orelse return null;
    return switch (found) {
        .integer => |number| number,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}

pub fn getArray(value: *const std.json.Value, key: []const u8) ?[]std.json.Value {
    const found = get(value, key) orelse return null;
    return switch (found) {
        .array => |array| array.items,
        else => null,
    };
}

/// The string items of a JSON array, in order; non-strings are passed over.
/// The returned slice and the strings borrow from the document.
pub fn stringArray(allocator: std.mem.Allocator, items: []const std.json.Value) ![][]const u8 {
    var count: usize = 0;
    for (items) |item| {
        if (item == .string) count += 1;
    }
    const out = try allocator.alloc([]const u8, count);
    var index: usize = 0;
    for (items) |item| {
        switch (item) {
            .string => |text| {
                out[index] = text;
                index += 1;
            },
            else => {},
        }
    }
    return out;
}

/// Set an object field, keeping its position when it already exists and
/// appending otherwise. The key must outlive the document.
pub fn set(value: *std.json.Value, allocator: std.mem.Allocator, key: []const u8, new: std.json.Value) !void {
    switch (value.*) {
        .object => |*object| try object.put(allocator, key, new),
        else => return error.NotAnObject,
    }
}

pub fn setString(value: *std.json.Value, allocator: std.mem.Allocator, key: []const u8, text: []const u8) !void {
    try set(value, allocator, key, .{ .string = text });
}

pub fn setInt(value: *std.json.Value, allocator: std.mem.Allocator, key: []const u8, number: i64) !void {
    try set(value, allocator, key, .{ .integer = number });
}

pub fn setBool(value: *std.json.Value, allocator: std.mem.Allocator, key: []const u8, flag: bool) !void {
    try set(value, allocator, key, .{ .bool = flag });
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "round-trip keeps unknown fields, order, indent and trailing newline" {
    const input =
        \\{"providers":[{"id":"p","name":"P","future":{"keep":true},"key":"k"}],"groups":[],"unknown":42}
    ;
    var doc = try Doc.parse(testing.allocator, input);
    defer doc.deinit();

    const out = try doc.toBytes(testing.allocator);
    defer testing.allocator.free(out);

    try testing.expect(std.mem.endsWith(u8, out, "\n"));
    try testing.expect(std.mem.containsAtLeast(u8, out, 1, "\"future\": {"));
    try testing.expect(std.mem.containsAtLeast(u8, out, 1, "\"unknown\": 42"));
    try testing.expect(std.mem.indexOf(u8, out, "\"id\"").? < std.mem.indexOf(u8, out, "\"name\"").?);

    var reparsed = try Doc.parse(testing.allocator, out);
    defer reparsed.deinit();
    const providers = getArray(reparsed.root(), "providers") orelse unreachable;
    try testing.expectEqual(@as(usize, 1), providers.len);
    try testing.expectEqualStrings("p", getString(&providers[0], "id") orelse unreachable);
}

test "duplicate fields use the last value" {
    var doc = try Doc.parse(testing.allocator, "{\"a\":1,\"a\":2}");
    defer doc.deinit();
    try testing.expectEqual(@as(i64, 2), getInt(doc.root(), "a").?);
}

test "large numbers stay exact" {
    var doc = try Doc.parse(testing.allocator, "{\"cost\":123456789012345678901234567890}");
    defer doc.deinit();
    const value = get(doc.root(), "cost").?;
    try testing.expectEqualStrings("123456789012345678901234567890", value.number_string);
    const out = try doc.toBytes(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.containsAtLeast(u8, out, 1, "123456789012345678901234567890"));
}

test "set keeps existing position and appends new fields" {
    var doc = try Doc.parse(testing.allocator, "{\"a\":1,\"b\":2}");
    defer doc.deinit();
    try setInt(doc.root(), testing.allocator, "a", 9);
    try setString(doc.root(), testing.allocator, "c", "new");
    const out = try doc.toBytes(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"a\"").? < std.mem.indexOf(u8, out, "\"b\"").?);
    try testing.expect(std.mem.indexOf(u8, out, "\"b\"").? < std.mem.indexOf(u8, out, "\"c\"").?);
    try testing.expectEqual(@as(i64, 9), getInt(doc.root(), "a").?);
}

test "BOM is stripped" {
    try testing.expectEqualStrings("{}", stripBom("\xEF\xBB\xBF{}"));
}
