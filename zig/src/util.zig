const std = @import("std");

pub const cors_headers = [_]std.http.Header{
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "access-control-allow-headers", .value = "authorization, content-type, x-api-key, anthropic-version, anthropic-beta, openai-beta" },
    .{ .name = "access-control-allow-methods", .value = "GET, POST, OPTIONS" },
};

/// The path portion of an HTTP request target, without the query string.
pub fn pathOf(target: []const u8) []const u8 {
    const i = std.mem.findScalar(u8, target, '?') orelse return target;
    return target[0..i];
}

/// The query string (including `?`), or an empty slice.
pub fn queryOf(target: []const u8) []const u8 {
    const i = std.mem.findScalar(u8, target, '?') orelse return "";
    return target[i..];
}

pub fn headerValue(req: *const std.http.Server.Request, name: []const u8) ?[]const u8 {
    var it = req.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

/// Values needed by the proxy, copied before the request body invalidates the
/// head buffer.
pub const HeaderSnapshot = struct {
    user_agent: ?[]const u8 = null,
    anthropic_version: ?[]const u8 = null,
    anthropic_beta: ?[]const u8 = null,
    openai_beta: ?[]const u8 = null,
};

pub fn snapshotHeaders(
    req: *const std.http.Server.Request,
    allocator: std.mem.Allocator,
) !HeaderSnapshot {
    var snapshot: HeaderSnapshot = .{};
    var it = req.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "user-agent")) {
            snapshot.user_agent = try allocator.dupe(u8, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "anthropic-version")) {
            snapshot.anthropic_version = try allocator.dupe(u8, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "anthropic-beta")) {
            snapshot.anthropic_beta = try allocator.dupe(u8, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "openai-beta")) {
            snapshot.openai_beta = try allocator.dupe(u8, header.value);
        }
    }
    return snapshot;
}

test "header snapshot" {
    _ = HeaderSnapshot;
}

pub fn headerValueInHead(head_bytes: []const u8, name: []const u8) ?[]const u8 {
    var it = std.http.HeaderIterator.init(head_bytes);
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

/// Accept either `Authorization: Bearer <key>` or `x-api-key: <key>`.
pub fn presentedKey(req: *const std.http.Server.Request) ?[]const u8 {
    if (headerValue(req, "x-api-key")) |key| return key;
    const auth = headerValue(req, "authorization") orelse return null;
    const prefix = "Bearer ";
    if (auth.len >= prefix.len and std.ascii.eqlIgnoreCase(auth[0..prefix.len], prefix)) {
        return std.mem.trim(u8, auth[prefix.len..], " \t");
    }
    return auth;
}

pub fn eqlConstantTime(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

/// HTTP status codes are a non-exhaustive enum in std; preserve unknown codes.
pub fn statusFromCode(code: u16) std.http.Status {
    return @fromBackingInt(@intCast(code));
}

pub fn nowIso(io: std.Io, buffer: []u8) []const u8 {
    const ts = std.Io.Clock.real.now(io);
    const secs: u64 = @intCast(@max(0, ts.toSeconds()));
    const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const epoch_day = epoch_seconds.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch "1970-01-01T00:00:00Z";
}

pub fn jsonString(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    return try std.json.Stringify.valueAlloc(allocator, value, .{});
}

pub fn errorBody(
    allocator: std.mem.Allocator,
    kind: []const u8,
    message: []const u8,
) ![]u8 {
    const msg = try std.json.Stringify.valueAlloc(allocator, message, .{});
    defer allocator.free(msg);
    return try std.fmt.allocPrint(
        allocator,
        "{{\"type\":\"error\",\"error\":{{\"type\":\"{s}\",\"message\":{s}}}}}",
        .{ kind, msg },
    );
}

pub fn respondJson(
    req: *std.http.Server.Request,
    status: std.http.Status,
    body: []const u8,
) !void {
    // The header slice only needs to live for the duration of respond().
    var storage: [cors_headers.len + 1]std.http.Header = undefined;
    storage[0] = .{ .name = "content-type", .value = "application/json" };
    for (cors_headers, 0..) |header, i| {
        storage[i + 1] = header;
    }
    try req.respond(body, .{
        .status = status,
        .extra_headers = &storage,
    });
}

pub fn respondError(
    req: *std.http.Server.Request,
    status: std.http.Status,
    kind: []const u8,
    message: []const u8,
) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const body = errorBody(arena.allocator(), kind, message) catch {
        req.respond("{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"internal error\"}}", .{
            .status = status,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        }) catch {};
        return;
    };
    respondJson(req, status, body) catch {};
}

test "path and query" {
    try std.testing.expectEqualStrings("/v1/messages", pathOf("/v1/messages?x=1"));
    try std.testing.expectEqualStrings("?x=1", queryOf("/v1/messages?x=1"));
    try std.testing.expectEqualStrings("/v1/messages", pathOf("/v1/messages"));
    try std.testing.expectEqualStrings("", queryOf("/v1/messages"));
}

test "constant time equality" {
    try std.testing.expect(eqlConstantTime("secret", "secret"));
    try std.testing.expect(!eqlConstantTime("secret", "secreu"));
    try std.testing.expect(!eqlConstantTime("secret", "secret2"));
}

test "iso timestamp" {
    var buf: [32]u8 = undefined;
    const s = nowIso(std.testing.io, &buf);
    try std.testing.expectEqual(@as(usize, 20), s.len);
    try std.testing.expectEqual(@as(u8, 'Z'), s[19]);
}
