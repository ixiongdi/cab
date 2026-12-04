//! Gateway authentication, ported from `internal/gateway/lan.go` and
//! `internal/gateway/admin.go`: which key a request carries, whether it is
//! a named gateway key, whether the request is from this computer, and the
//! management API's 401/403 answers.
//!
//! The key is read from Authorization's bearer token, x-api-key,
//! x-goog-api-key and ?key= (in that order, duplicates dropped). A header
//! carrying no value is passed over. Loopback requests need no key unless
//! magpie is shared; the caller decides that from `local` and the settings.

const std = @import("std");
const caller_keys = @import("caller_keys.zig");

pub const container_hosts = [_][]const u8{
    "host.docker.internal",
    "gateway.docker.internal",
    "host.containers.internal",
    "host.orb.internal",
    "docker.for.mac.localhost",
};

/// The places a request can carry a key, already sliced out of the head.
pub const HeaderValues = struct {
    authorization: ?[]const u8 = null,
    x_api_key: ?[]const u8 = null,
    x_goog_api_key: ?[]const u8 = null,
    key_query: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    sec_fetch_site: ?[]const u8 = null,
    sec_fetch_mode: ?[]const u8 = null,
    user_agent: ?[]const u8 = null,
    host: []const u8 = "",
};

/// callerKeys are the API keys a request carries, in the order they are
/// read: Authorization's bearer token, x-api-key, x-goog-api-key, ?key=.
/// A header that carries none is passed over, and two equal values are kept
/// once. The slices borrow from `values`; only the list is allocated.
pub fn callerKeys(allocator: std.mem.Allocator, values: HeaderValues) ![][]const u8 {
    var out = std.ArrayList([]const u8).empty;
    errdefer out.deinit(allocator);

    const add = struct {
        fn add(
            list: *std.ArrayList([]const u8),
            alloc: std.mem.Allocator,
            raw: ?[]const u8,
        ) !void {
            const value = std.mem.trim(u8, raw orelse return, " \t");
            if (value.len == 0) return;
            for (list.items) |seen| {
                if (std.mem.eql(u8, seen, value)) return;
            }
            try list.append(alloc, value);
        }
    }.add;

    if (values.authorization) |authorization| {
        var a = std.mem.trim(u8, authorization, " \t");
        if (a.len >= 7 and std.ascii.eqlIgnoreCase(a[0..7], "Bearer ")) {
            a = a[7..];
        } else if (std.ascii.eqlIgnoreCase(a, "Bearer")) {
            a = "";
        }
        try add(&out, allocator, a);
    }
    try add(&out, allocator, values.x_api_key);
    try add(&out, allocator, values.x_goog_api_key);
    try add(&out, allocator, values.key_query);
    return out.toOwnedSlice(allocator);
}

/// managedKey: the request carries a named gateway key's form, or a key's
/// own value the store carries, in any of the places a key is read.
pub fn managedKey(allocator: std.mem.Allocator, store: *const caller_keys.Store, values: HeaderValues) !bool {
    const keys = try callerKeys(allocator, values);
    defer allocator.free(keys);
    for (keys) |key| {
        if (caller_keys.named(store, key)) return true;
    }
    return false;
}

/// local: the request reached the gateway on loopback.
pub fn local(peer: std.Io.net.IpAddress) bool {
    return switch (peer) {
        .ip4 => |address| address.bytes[0] == 127,
        .ip6 => |address| blk: {
            const b = address.bytes;
            // ::1
            var all_zero = true;
            for (b[0..15]) |byte| {
                if (byte != 0) all_zero = false;
            }
            if (all_zero and b[15] == 1) break :blk true;
            // ::ffff:127.0.0.0/8
            for (b[0..10]) |byte| {
                if (byte != 0) break :blk false;
            }
            break :blk b[10] == 0xff and b[11] == 0xff and b[12] == 127;
        },
    };
}

/// fromBrowser: the request carries what a browser puts on every request
/// and a page's script can't take off.
pub fn fromBrowser(values: HeaderValues) bool {
    if (values.origin != null and values.origin.?.len > 0) return true;
    if (values.sec_fetch_site != null and values.sec_fetch_site.?.len > 0) return true;
    if (values.sec_fetch_mode != null and values.sec_fetch_mode.?.len > 0) return true;
    if (values.user_agent) |agent| {
        if (std.mem.startsWith(u8, agent, "Mozilla/")) return true;
    }
    return false;
}

/// hostPart strips an optional port the way net.SplitHostPort does, and
/// brackets IPv6 literals.
pub fn hostPart(host: []const u8) []const u8 {
    var value = host;
    if (value.len > 0 and value[0] == '[') {
        const end = std.mem.findScalar(u8, value, ']') orelse return host;
        return value[1..end];
    }
    if (std.mem.lastIndexOfScalar(u8, value, ':')) |index| {
        const port = value[index + 1 ..];
        if (port.len > 0) {
            if (std.fmt.parseInt(u16, port, 10)) |_| {
                value = value[0..index];
            } else |_| {}
        }
    }
    return value;
}

/// ownHost: host (a Host header) names this computer — an IP, localhost, a
/// container runtime's name for the host, the public URL's host, the bound
/// address, or this computer's own name.
pub fn ownHost(
    host: []const u8,
    public_host: []const u8,
    bind_host: []const u8,
    hostname: []const u8,
) bool {
    var name = hostPart(host);
    name = std.mem.trim(u8, name, "[]");
    if (std.mem.endsWith(u8, name, ".")) name = name[0 .. name.len - 1];

    if (name.len == 0) return true;
    if (std.Io.net.IpAddress.parse(name, 0)) |_| return true else |_| {}
    if (std.ascii.eqlIgnoreCase(name, "localhost")) return true;
    for (container_hosts) |container| {
        if (std.ascii.eqlIgnoreCase(name, container)) return true;
    }
    if (public_host.len > 0 and std.ascii.eqlIgnoreCase(name, public_host)) return true;
    const bound = hostPart(bind_host);
    if (bound.len > 0 and std.ascii.eqlIgnoreCase(name, bound)) return true;

    var machine = hostname;
    if (std.mem.endsWith(u8, machine, ".local")) machine = machine[0 .. machine.len - 5];
    if (machine.len > 0) {
        if (std.ascii.eqlIgnoreCase(name, machine)) return true;
        if (name.len == machine.len + 6 and
            std.ascii.eqlIgnoreCase(name[0..machine.len], machine) and
            std.ascii.eqlIgnoreCase(name[machine.len..], ".local"))
        {
            return true;
        }
    }
    return false;
}

/// AdminRefusal is a management API request turned away: the status, the
/// error code and the message, as `adminRefuse` words them.
pub const AdminRefusal = struct {
    status: u16,
    code: []const u8,
    message: []const u8,
};

pub const admin_code = "gateway_key_not_admin";

/// adminGuard decides a management API request. `who` is null for no key
/// or an unknown one. `is_local` is the peer's loopback test.
pub fn adminGuard(
    values: HeaderValues,
    who: ?caller_keys.Identity,
    is_local: bool,
) ?AdminRefusal {
    if (fromBrowser(values)) {
        return .{
            .status = 403,
            .code = "admin_browser_refused",
            .message = "magpie's management API is for scripts, not web pages: a request that carries Origin or Sec-Fetch headers is refused, with a key or without",
        };
    }
    const identity = who orelse return .{
        .status = 401,
        .code = "admin_key_required",
        .message = "the management API needs a gateway key that may manage magpie, even from this computer: send it as Authorization: Bearer <key>, after `magpie gateway-key admin <id> local`",
    };
    if (identity.admin.len == 0) {
        return .{
            .status = 403,
            .code = admin_code,
            .message = "this gateway key may not manage magpie: allow it with `magpie gateway-key admin <id> local` (or `any` for other machines)",
        };
    }
    if (!is_local and !std.mem.eql(u8, identity.admin, caller_keys.admin_any)) {
        return .{
            .status = 403,
            .code = admin_code,
            .message = "this gateway key may manage magpie from this computer only: allow other machines with `magpie gateway-key admin <id> any`",
        };
    }
    return null;
}

/// GatewayRefusal is a model request turned away before routing: the
/// status and the message `writeError(w, provider.Chat, status, msg)`
/// carries.
pub const GatewayRefusal = struct {
    status: u16,
    message: []const u8,
};

/// gatewayGuard decides a model path request as `lanGuard` and
/// `identifyCaller` do: another machine is answered only while the gateway
/// is shared, with an enabled gateway key; a loopback request needs no key
/// (an agent's own token is not one), but an expired key or one whose
/// issuer is gone is refused wherever it comes from. `shared` is settings'
/// LAN sharing or the gateway listening beyond loopback.
pub fn gatewayGuard(
    allocator: std.mem.Allocator,
    values: HeaderValues,
    store: *const caller_keys.Store,
    peer_local: bool,
    shared: bool,
    now_ns: i96,
    default_key_id: []const u8,
) !?GatewayRefusal {
    if (!peer_local and !shared) {
        return .{ .status = 403, .message = "magpie isn't shared on the local network" };
    }

    const keys = try callerKeys(allocator, values);
    defer allocator.free(keys);

    var managed = false;
    for (keys) |key| {
        if (caller_keys.named(store, key)) managed = true;
    }
    // a loopback agent's own token, or no key at all, is no key to check
    if (peer_local and !managed) return null;

    var refusal: ?caller_keys.Outcome = null;
    for (keys) |key| {
        const outcome = caller_keys.check(store, key, now_ns, default_key_id);
        switch (outcome) {
            .who => return null,
            .none => {},
            else => {
                if (refusal == null) refusal = outcome;
            },
        }
    }
    if (refusal) |outcome| {
        return .{
            .status = 401,
            .message = (try caller_keys.refusalMessage(allocator, outcome)) orelse "",
        };
    }
    if (!peer_local) {
        return .{
            .status = 401,
            .message = try refusedKeyMessage(allocator, if (keys.len > 0) keys[0] else ""),
        };
    }
    return null;
}

/// refusedKey says why a caller's key was turned away: none came, or the
/// one that came (its last four characters, and only of a long one) is no
/// enabled gateway key.
pub fn refusedKeyMessage(allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
    if (key.len == 0) {
        return allocator.dupe(u8, "no API key was sent: send a magpie gateway key as Authorization: Bearer <key> (or x-api-key)");
    }
    if (key.len >= 12) {
        return std.fmt.allocPrint(
            allocator,
            "the API key ending in {s} is not an enabled magpie gateway key: it is disabled, removed or mistyped",
            .{key[key.len - 4 ..]},
        );
    }
    return allocator.dupe(u8, "the API key sent is not an enabled magpie gateway key: it is disabled, removed or mistyped");
}

const ErrorDetail = struct {
    message: []const u8,
    type: []const u8,
    code: ?[]const u8 = null,
    param: ?[]const u8 = null,
};

const ErrorEnvelope = struct {
    @"error": ErrorDetail,
};

/// openAiErrorBody is `writeError(w, provider.Chat, status, msg)`: the
/// OpenAI error shape every gateway authentication refusal uses, with the
/// trailing newline `json.Encoder` writes.
pub fn openAiErrorBody(allocator: std.mem.Allocator, typ: []const u8, message: []const u8) ![]u8 {
    const body = try std.json.Stringify.valueAlloc(allocator, ErrorEnvelope{
        .@"error" = .{ .message = message, .type = typ },
    }, .{});
    defer allocator.free(body);
    return std.mem.concat(allocator, u8, &.{ body, "\n" });
}

const AdminDetail = struct {
    message: []const u8,
    type: []const u8 = "permission_error",
    code: []const u8,
};

const AdminEnvelope = struct {
    @"error": AdminDetail,
};

/// adminErrorBody is `adminRefuse`: `{"error":{"message","type","code"}}`.
pub fn adminErrorBody(allocator: std.mem.Allocator, refusal: AdminRefusal) ![]u8 {
    const body = try std.json.Stringify.valueAlloc(allocator, AdminEnvelope{
        .@"error" = .{ .message = refusal.message, .code = refusal.code },
    }, .{});
    defer allocator.free(body);
    return std.mem.concat(allocator, u8, &.{ body, "\n" });
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "keys are read in Authorization, x-api-key, x-goog-api-key, key order" {
    const values: HeaderValues = .{
        .authorization = "  bearer  sk-magpie-a  ",
        .x_api_key = "sk-magpie-b",
        .x_goog_api_key = "sk-magpie-c",
        .key_query = "sk-magpie-d",
    };
    const keys = try callerKeys(testing.allocator, values);
    defer testing.allocator.free(keys);
    try testing.expectEqual(@as(usize, 4), keys.len);
    try testing.expectEqualStrings("sk-magpie-a", keys[0]);
    try testing.expectEqualStrings("sk-magpie-b", keys[1]);
    try testing.expectEqualStrings("sk-magpie-c", keys[2]);
    try testing.expectEqualStrings("sk-magpie-d", keys[3]);
}

test "empty and duplicate keys are passed over" {
    const values: HeaderValues = .{
        .authorization = "Bearer ",
        .x_api_key = "same",
        .key_query = "same",
    };
    const keys = try callerKeys(testing.allocator, values);
    defer testing.allocator.free(keys);
    try testing.expectEqual(@as(usize, 1), keys.len);
    try testing.expectEqualStrings("same", keys[0]);
}

test "loopback addresses" {
    try testing.expect(local(.{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } }));
    try testing.expect(local(.{ .ip4 = .{ .bytes = .{ 127, 9, 8, 7 }, .port = 0 } }));
    try testing.expect(!local(.{ .ip4 = .{ .bytes = .{ 192, 168, 1, 2 }, .port = 0 } }));

    var v6 = std.mem.zeroes(std.Io.net.Ip6Address);
    v6.bytes[15] = 1;
    try testing.expect(local(.{ .ip6 = v6 }));

    var mapped = std.mem.zeroes(std.Io.net.Ip6Address);
    mapped.bytes[10] = 0xff;
    mapped.bytes[11] = 0xff;
    mapped.bytes[12] = 127;
    mapped.bytes[15] = 1;
    try testing.expect(local(.{ .ip6 = mapped }));

    var other = std.mem.zeroes(std.Io.net.Ip6Address);
    other.bytes[0] = 0x20;
    other.bytes[1] = 0x01;
    try testing.expect(!local(.{ .ip6 = other }));
}

test "own host is localhost, an IP, a container name or this computer's name" {
    try testing.expect(ownHost("localhost:3425", "", "", "desktop"));
    try testing.expect(ownHost("127.0.0.1:3425", "", "", "desktop"));
    try testing.expect(ownHost("[::1]:3425", "", "", "desktop"));
    try testing.expect(ownHost("host.docker.internal:3425", "", "", "desktop"));
    try testing.expect(ownHost("desktop:3425", "", "", "DESKTOP"));
    try testing.expect(ownHost("desktop.local:3425", "", "", "desktop"));
    try testing.expect(ownHost("magpie.example", "magpie.example", "", "desktop"));
    try testing.expect(!ownHost("evil.example:3425", "", "", "desktop"));
}

test "admin refusals follow the browser, key and scope rules" {
    const browser: HeaderValues = .{ .origin = "http://localhost:5173" };
    const refused = adminGuard(browser, null, true).?;
    try testing.expectEqual(@as(u16, 403), refused.status);
    try testing.expectEqualStrings("admin_browser_refused", refused.code);

    const no_key = adminGuard(.{}, null, true).?;
    try testing.expectEqual(@as(u16, 401), no_key.status);
    try testing.expectEqualStrings("admin_key_required", no_key.code);

    const plain = caller_keys.Identity{ .key_id = "k", .key_name = "K" };
    const not_admin = adminGuard(.{}, plain, true).?;
    try testing.expectEqual(@as(u16, 403), not_admin.status);
    try testing.expectEqualStrings(admin_code, not_admin.code);

    const local_admin = caller_keys.Identity{ .key_id = "k", .key_name = "K", .admin = caller_keys.admin_local };
    try testing.expect(adminGuard(.{}, local_admin, true) == null);
    try testing.expect(adminGuard(.{}, local_admin, false) != null);

    const any_admin = caller_keys.Identity{ .key_id = "k", .key_name = "K", .admin = caller_keys.admin_any };
    try testing.expect(adminGuard(.{}, any_admin, false) == null);
}

test "refusedKey names only the end of a long key" {
    const none = try refusedKeyMessage(testing.allocator, "");
    defer testing.allocator.free(none);
    try testing.expect(std.mem.startsWith(u8, none, "no API key was sent"));

    const long = try refusedKeyMessage(testing.allocator, "sk-magpie-key-abcdefghijkl");
    defer testing.allocator.free(long);
    try testing.expect(std.mem.containsAtLeast(u8, long, 1, "ending in ijkl"));

    const short = try refusedKeyMessage(testing.allocator, "short");
    defer testing.allocator.free(short);
    try testing.expect(std.mem.containsAtLeast(u8, short, 1, "the API key sent is not"));
}

test "error bodies have the gateway's shapes" {
    const body = try openAiErrorBody(testing.allocator, "authentication_error", "nope");
    defer testing.allocator.free(body);
    try testing.expectEqualStrings(
        "{\"error\":{\"message\":\"nope\",\"type\":\"authentication_error\",\"code\":null,\"param\":null}}\n",
        body,
    );

    const admin = try adminErrorBody(testing.allocator, .{
        .status = 401,
        .code = "admin_key_required",
        .message = "needs a key",
    });
    defer testing.allocator.free(admin);
    try testing.expectEqualStrings(
        "{\"error\":{\"message\":\"needs a key\",\"type\":\"permission_error\",\"code\":\"admin_key_required\"}}\n",
        admin,
    );
}

test "gatewayGuard needs a key from another machine, and refuses a dead one anywhere" {
    var store = try caller_keys.parse(testing.allocator,
        \\[{"id":"key","name":"Key","secret":"sk-magpie-key-good"},
        \\ {"id":"old","name":"Old","secret":"sk-magpie-key-old","expires":"2020-01-02T03:04:05Z"}]
    );
    defer store.deinit();
    const now: i96 = 2_000_000_000 * std.time.ns_per_s; // 2033

    // this computer: no key, or an agent's own token
    try testing.expect(try gatewayGuard(testing.allocator, .{}, &store, true, false, now, "") == null);
    try testing.expect(try gatewayGuard(testing.allocator, .{ .authorization = "Bearer sk-anything" }, &store, true, true, now, "") == null);
    // a managed key that matches nothing is still an agent's stale token here
    try testing.expect(try gatewayGuard(testing.allocator, .{ .x_api_key = "sk-magpie-nope" }, &store, true, true, now, "") == null);

    // another machine: not shared
    {
        const refused = (try gatewayGuard(testing.allocator, .{ .x_api_key = "sk-magpie-key-good" }, &store, false, false, now, "")).?;
        try testing.expectEqual(@as(u16, 403), refused.status);
        try testing.expectEqualStrings("magpie isn't shared on the local network", refused.message);
    }
    // shared, with a key
    try testing.expect(try gatewayGuard(testing.allocator, .{ .authorization = "Bearer sk-magpie-key-good" }, &store, false, true, now, "") == null);
    // shared, with none
    {
        const refused = (try gatewayGuard(testing.allocator, .{}, &store, false, true, now, "")).?;
        defer testing.allocator.free(refused.message);
        try testing.expectEqual(@as(u16, 401), refused.status);
        try testing.expect(std.mem.startsWith(u8, refused.message, "no API key was sent"));
    }
    // shared, with a wrong one
    {
        const refused = (try gatewayGuard(testing.allocator, .{ .x_api_key = "sk-magpie-key-wrong" }, &store, false, true, now, "")).?;
        defer testing.allocator.free(refused.message);
        try testing.expectEqual(@as(u16, 401), refused.status);
        try testing.expect(std.mem.containsAtLeast(u8, refused.message, 1, "ending in rong"));
    }
    // expired: refused from this computer too
    {
        const refused = (try gatewayGuard(testing.allocator, .{ .x_api_key = "sk-magpie-key-old" }, &store, true, true, now, "")).?;
        defer testing.allocator.free(refused.message);
        try testing.expectEqual(@as(u16, 401), refused.status);
        try testing.expect(std.mem.containsAtLeast(u8, refused.message, 1, "expired at 2020-01-02T03:04:05Z"));
    }
}
