const std = @import("std");

pub const cors_allow_headers = "authorization, content-type, x-api-key, anthropic-version, anthropic-beta, openai-beta";
pub const cors_allow_methods = "GET, POST, OPTIONS";

/// A page on this computer: the dashboard's Vite server (localhost:5173)
/// or anything else served from loopback. `Origin: null` and other sites
/// are not local, so their scripts can neither read nor preflight the
/// management API.
fn localOrigin(origin: []const u8) bool {
    var value = std.mem.trim(u8, origin, " \t");
    if (std.ascii.startsWithIgnoreCase(value, "http://")) {
        value = value["http://".len..];
    } else if (std.ascii.startsWithIgnoreCase(value, "https://")) {
        value = value["https://".len..];
    } else {
        return false;
    }
    if (std.mem.findScalar(u8, value, '/')) |i| value = value[0..i];
    var host = value;
    if (host.len > 0 and host[0] == '[') {
        const end = std.mem.findScalar(u8, host, ']') orelse return false;
        host = host[1..end];
    } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |i| {
        host = host[0..i];
    }
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1");
}

/// The CORS grant for the request this thread is serving. The Origin is
/// copied before the body is read, because iterating headers is only valid
/// while the head is intact; one thread serves one connection's requests in
/// order, so the buffer cannot race.
threadlocal var origin_storage: [512]u8 = undefined;
threadlocal var origin_len: usize = 0;

/// Remember this request's Origin for later responses on this thread. Call
/// at the start of request handling, before any body read.
pub fn captureOrigin(req: *const std.http.Server.Request) void {
    origin_len = 0;
    const origin = headerValue(req, "origin") orelse return;
    if (origin.len == 0 or origin.len > origin_storage.len) return;
    @memcpy(origin_storage[0..origin.len], origin);
    origin_len = origin.len;
}

/// The CORS headers a response may carry: the allow lists, and an origin
/// grant only for a loopback page (echoed, with Vary). The storage must
/// live for the duration of respond().
pub fn corsHeaders(storage: *[4]std.http.Header) []const std.http.Header {
    storage[0] = .{ .name = "access-control-allow-headers", .value = cors_allow_headers };
    storage[1] = .{ .name = "access-control-allow-methods", .value = cors_allow_methods };
    var count: usize = 2;
    if (origin_len > 0) {
        const origin = origin_storage[0..origin_len];
        if (localOrigin(origin)) {
            storage[2] = .{ .name = "access-control-allow-origin", .value = origin };
            count = 3;
        }
        storage[count] = .{ .name = "vary", .value = "origin" };
        count += 1;
    }
    return storage[0..count];
}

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
    cab_agent: ?[]const u8 = null,
    originator: ?[]const u8 = null,
    magpie_session: ?[]const u8 = null,
    claude_session: ?[]const u8 = null,
    claude_agent: ?[]const u8 = null,
    codex_parent: ?[]const u8 = null,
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
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-cab-agent")) {
            snapshot.cab_agent = try allocator.dupe(u8, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "originator")) {
            snapshot.originator = try allocator.dupe(u8, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-magpie-session")) {
            snapshot.magpie_session = try allocator.dupe(u8, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-claude-code-session-id")) {
            snapshot.claude_session = try allocator.dupe(u8, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-claude-code-agent-id")) {
            snapshot.claude_agent = try allocator.dupe(u8, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-codex-parent-thread-id")) {
            snapshot.codex_parent = try allocator.dupe(u8, header.value);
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

/// The conversation id used for affinity. A subagent's agent id wins over
/// its lead's session id, so a subagent's cache is not charged to the lead.
pub fn affinitySession(snapshot: HeaderSnapshot) ?[]const u8 {
    if (snapshot.claude_agent) |value| if (value.len > 0) return value;
    if (snapshot.magpie_session) |value| if (value.len > 0) return value;
    if (snapshot.claude_session) |value| if (value.len > 0) return value;
    if (snapshot.codex_parent) |value| if (value.len > 0) return value;
    return null;
}

/// Map agent identification headers to the same ids the Rust gateway uses.
pub fn agentId(snapshot: HeaderSnapshot) []const u8 {
    if (snapshot.cab_agent) |value| {
        const agent = std.mem.trim(u8, value, " \t");
        if (std.ascii.eqlIgnoreCase(agent, "claude")) return "claude-code";
        if (std.ascii.eqlIgnoreCase(agent, "claude-code")) return "claude-code";
        if (std.ascii.eqlIgnoreCase(agent, "codex")) return "codex";
        if (std.ascii.eqlIgnoreCase(agent, "opencode")) return "opencode";
        if (std.ascii.eqlIgnoreCase(agent, "grok") or std.ascii.eqlIgnoreCase(agent, "grokbuild")) return "grok-build";
        if (std.ascii.eqlIgnoreCase(agent, "cursor")) return "cursor";
        if (std.ascii.eqlIgnoreCase(agent, "copilot")) return "copilot";
        if (std.ascii.eqlIgnoreCase(agent, "aider")) return "aider";
    }
    if (snapshot.originator) |value| {
        if (containsIgnoreCase(value, "codex")) return "codex";
    }
    if (snapshot.user_agent) |value| {
        if (containsIgnoreCase(value, "grokbuild") or containsIgnoreCase(value, "grok-build")) return "grok-build";
        if (containsIgnoreCase(value, "opencode/") or std.mem.startsWith(u8, value, "opencode")) return "opencode";
        if (containsIgnoreCase(value, "codex")) return "codex";
        if (containsIgnoreCase(value, "claude")) return "claude-code";
        if (containsIgnoreCase(value, "cursor")) return "cursor";
        if (containsIgnoreCase(value, "copilot")) return "copilot";
        if (containsIgnoreCase(value, "aider")) return "aider";
    }
    return "unknown";
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

/// Percent-decode a query value (`+` becomes space).
pub fn percentDecode(arena: std.mem.Allocator, input: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    var index: usize = 0;
    while (index < input.len) {
        const c = input[index];
        if (c == '%' and index + 2 < input.len) {
            const value = std.fmt.parseInt(u8, input[index + 1 .. index + 3], 16) catch {
                try out.append(arena, c);
                index += 1;
                continue;
            };
            try out.append(arena, value);
            index += 3;
        } else if (c == '+') {
            try out.append(arena, ' ');
            index += 1;
        } else {
            try out.append(arena, c);
            index += 1;
        }
    }
    return out.items;
}

pub fn queryParam(
    arena: std.mem.Allocator,
    target: []const u8,
    name: []const u8,
) !?[]const u8 {
    const raw = queryOf(target);
    if (raw.len <= 1) return null;
    var pairs = std.mem.splitScalar(u8, raw[1..], '&');
    while (pairs.next()) |pair| {
        const equals = std.mem.findScalar(u8, pair, '=') orelse pair.len;
        const key = pair[0..equals];
        if (!std.mem.eql(u8, key, name)) continue;
        if (equals == pair.len) return "";
        return try percentDecode(arena, pair[equals + 1 ..]);
    }
    return null;
}

pub fn newId(io: std.Io, arena: std.mem.Allocator) ![]const u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return std.fmt.allocPrint(arena, "{s}-{s}-{s}-{s}-{s}", .{
        hex[0..8],
        hex[8..12],
        hex[12..16],
        hex[16..20],
        hex[20..32],
    });
}

test "header snapshot" {
    _ = HeaderSnapshot;
}

pub fn headerValueInHead(head_bytes: []const u8, name: []const u8) ?[]const u8 {
    // HeaderIterator expects at least one CRLF-terminated line.
    if (std.mem.find(u8, head_bytes, "\r\n") == null) return null;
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
    // The header slices only need to live for the duration of respond().
    var cors_storage: [4]std.http.Header = undefined;
    const cors = corsHeaders(&cors_storage);
    var storage: [5]std.http.Header = undefined;
    storage[0] = .{ .name = "content-type", .value = "application/json" };
    @memcpy(storage[1..][0..cors.len], cors);
    try req.respond(body, .{
        .status = status,
        .extra_headers = storage[0 .. 1 + cors.len],
    });
}

/// Like respondJson, with headers the caller owns (they only need to live
/// for the call). The CORS grant is added after the caller's headers.
pub fn respondJsonExtra(
    req: *std.http.Server.Request,
    status: std.http.Status,
    body: []const u8,
    extra: []const std.http.Header,
) !void {
    var cors_storage: [4]std.http.Header = undefined;
    const cors = corsHeaders(&cors_storage);
    var storage: [10]std.http.Header = undefined;
    std.debug.assert(extra.len + cors.len + 1 <= storage.len);
    storage[0] = .{ .name = "content-type", .value = "application/json" };
    @memcpy(storage[1..][0..extra.len], extra);
    @memcpy(storage[1 + extra.len ..][0..cors.len], cors);
    try req.respond(body, .{
        .status = status,
        .extra_headers = storage[0 .. 1 + extra.len + cors.len],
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

test "only loopback origins are granted CORS" {
    try std.testing.expect(localOrigin("http://localhost:5173"));
    try std.testing.expect(localOrigin("https://localhost"));
    try std.testing.expect(localOrigin("http://127.0.0.1:5173"));
    try std.testing.expect(localOrigin("https://[::1]:5173"));
    try std.testing.expect(localOrigin("HTTP://LOCALHOST:5173"));
    try std.testing.expect(!localOrigin("http://localhost.evil.example"));
    try std.testing.expect(!localOrigin("http://127.0.0.1.evil.example"));
    try std.testing.expect(!localOrigin("https://evil.example"));
    try std.testing.expect(!localOrigin("null"));
    try std.testing.expect(!localOrigin(""));
}

test "constant time equality" {
    try std.testing.expect(eqlConstantTime("secret", "secret"));
    try std.testing.expect(!eqlConstantTime("secret", "secreu"));
    try std.testing.expect(!eqlConstantTime("secret", "secret2"));
}

test "query params and percent decoding" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target = "/api/logs?provider=p%31&model=m+1&empty=";
    try std.testing.expectEqualStrings("p1", (try queryParam(arena, target, "provider")).?);
    try std.testing.expectEqualStrings("m 1", (try queryParam(arena, target, "model")).?);
    try std.testing.expectEqualStrings("", (try queryParam(arena, target, "empty")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try queryParam(arena, target, "missing"));
}

test "agent id mapping" {
    try std.testing.expectEqualStrings("claude-code", agentId(.{ .cab_agent = "Claude" }));
    try std.testing.expectEqualStrings("codex", agentId(.{ .originator = "codex_cli" }));
    try std.testing.expectEqualStrings("opencode", agentId(.{ .user_agent = "opencode/1.2" }));
    try std.testing.expectEqualStrings("unknown", agentId(.{}));
}

test "uuid shape" {
    const id = try newId(std.testing.io, std.testing.allocator);
    defer std.testing.allocator.free(id);
    try std.testing.expectEqual(@as(usize, 36), id.len);
    try std.testing.expectEqual(@as(u8, '4'), id[14]);
    try std.testing.expectEqual(@as(u8, '-'), id[8]);
}

test "iso timestamp" {
    var buf: [32]u8 = undefined;
    const s = nowIso(std.testing.io, &buf);
    try std.testing.expectEqual(@as(usize, 20), s.len);
    try std.testing.expectEqual(@as(u8, 'Z'), s[19]);
}
