//! Port of `internal/access`: the named gateway keys (`caller-keys.json`).
//!
//! The file is a top-level JSON array of key objects. It is read on every
//! authentication, as the Go original does, so turning a key off or
//! rotating it takes effect in a running gateway. Reading keeps every field
//! (the raw tree is kept, not a typed struct) so a later write-back does not
//! drop fields this milestone doesn't know yet.
//!
//! The secret is compared in constant time against every key, the way
//! `subtle.ConstantTimeCompare` is used there. A key turned off, expired or
//! issued under a key that no longer lets it in is refused as unknown, but
//! an expired key and a dead issuer are told apart so the caller can say why
//! (`access.Refused`).

const std = @import("std");
const builtin = @import("builtin");
const json_doc = @import("json_doc.zig");
const fsutil = @import("fsutil.zig");

pub const file_name = "caller-keys.json";

/// Named gateway keys carry this prefix; a user's own key value must not.
pub const prefix = "sk-magpie-";
pub const key_prefix = "sk-magpie-key-";
pub const revoked_prefix = "sk-magpie-revoked-";

pub const admin_local = "local";
pub const admin_any = "any";

/// Managed is secret with the named gateway key's form.
pub fn managed(secret: []const u8) bool {
    return std.mem.startsWith(u8, secret, prefix);
}

pub const Store = struct {
    doc: json_doc.Doc,

    pub fn deinit(self: *Store) void {
        self.doc.deinit();
    }

    pub fn items(self: *const Store) []const std.json.Value {
        return switch (self.doc.rootConst().*) {
            .array => |array| array.items,
            else => &.{},
        };
    }

    pub fn key(self: *const Store, index: usize) Key {
        return .{ .value = &self.items()[index] };
    }
};

pub const ParseError = error{ OutOfMemory, InvalidJson, InvalidShape };

pub fn parse(allocator: std.mem.Allocator, data: []const u8) ParseError!Store {
    var doc = json_doc.Doc.parse(allocator, json_doc.stripBom(data)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    errdefer doc.deinit();

    if (doc.root().* != .array) return error.InvalidShape;
    // A key's expires field is a Go time.Time: an unreadable one makes the
    // whole file unreadable there too.
    for (doc.root().array.items) |*item| {
        if (item.* != .object) return error.InvalidJson;
        if (json_doc.get(item, "expires")) |expires| {
            switch (expires) {
                .null => {},
                .string => |text| if (parseRfc3339(text) == null) return error.InvalidJson,
                else => return error.InvalidJson,
            }
        }
    }
    return .{ .doc = doc };
}

pub const LoadError = ParseError || error{
    StoreUnreadable,
};

/// Load the store; a missing file is an empty store, as in Go.
pub fn load(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) LoadError!Store {
    const data = fsutil.readFileOptional(io, allocator, path, fsutil.default_read_limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.StoreUnreadable,
        else => return error.StoreUnreadable,
    };
    if (data) |bytes| {
        defer allocator.free(bytes);
        return parse(allocator, bytes);
    }
    return parse(allocator, "[]");
}

/// Key is one entry of caller-keys.json, read lazily from the raw object so
/// fields this milestone doesn't use survive.
pub const Key = struct {
    value: *const std.json.Value,

    pub fn id(self: Key) []const u8 {
        return json_doc.getString(self.value, "id") orelse "";
    }
    pub fn name(self: Key) []const u8 {
        return json_doc.getString(self.value, "name") orelse "";
    }
    pub fn secret(self: Key) []const u8 {
        return json_doc.getString(self.value, "secret") orelse "";
    }
    pub fn admin(self: Key) []const u8 {
        return json_doc.getString(self.value, "admin") orelse "";
    }
    pub fn issuer(self: Key) []const u8 {
        return json_doc.getString(self.value, "issuer") orelse "";
    }
    pub fn off(self: Key) bool {
        return json_doc.getBool(self.value, "off") orelse false;
    }
    pub fn lan(self: Key) bool {
        return json_doc.getBool(self.value, "lan") orelse false;
    }
    pub fn readOnly(self: Key) bool {
        return json_doc.getBool(self.value, "readOnly") orelse false;
    }
    pub fn browser(self: Key) bool {
        return json_doc.getBool(self.value, "browser") orelse false;
    }
    pub fn memory(self: Key) bool {
        return json_doc.getBool(self.value, "memory") orelse false;
    }

    /// Expiry in nanoseconds since the epoch; 0 when there is none.
    pub fn expires(self: Key) i96 {
        const value = json_doc.get(self.value, "expires") orelse return 0;
        return switch (value) {
            .string => |text| parseRfc3339(text) orelse 0,
            else => 0,
        };
    }

    pub fn expired(self: Key, now_ns: i96) bool {
        const at = self.expires();
        return at != 0 and now_ns >= at;
    }

    /// AdminLevel is the management level the key really has: none for a
    /// key that can't hold it, whatever the file says (`adminOf`).
    pub fn adminLevel(self: Key) []const u8 {
        if (self.issuer().len > 0 or self.readOnly() or self.browser() or
            self.expires() != 0 or self.lan())
        {
            return "";
        }
        return self.admin();
    }
};

/// Identity is what a request's key is: its ids, its management level and
/// the gates that hold any request it makes.
pub const Identity = struct {
    key_id: []const u8 = "",
    key_name: []const u8 = "",
    admin: []const u8 = "",
    issuer_id: []const u8 = "",
    read_only: bool = false,
    browser: bool = false,
    default: bool = false,
    expires_ns: i96 = 0,
};

pub const Outcome = union(enum) {
    /// No key matched, or the one that did is turned off.
    none,
    who: Identity,
    /// A key matched but has expired.
    expired: Key,
    /// A key matched but the key it was issued under no longer lets it in.
    issuer_gone: Key,
};

/// Check is `access.Check`: find the key matching secret and fold in its
/// issuer's gates. `default_key_id` is the id settings.json names as the
/// default sharing key (`lanKeyId`); "" when none.
pub fn check(
    store: *const Store,
    secret: []const u8,
    now_ns: i96,
    default_key_id: []const u8,
) Outcome {
    if (secret.len == 0) return .none;

    var found: ?Key = null;
    for (store.items()) |*item| {
        if (item.* != .object) continue;
        const key: Key = .{ .value = item };
        // Every key is compared, as subtle.ConstantTimeCompare does in Go;
        // only the first match is kept.
        if (constantTimeEql(secret, key.secret()) and found == null) found = key;
    }
    const key = found orelse return .none;
    if (key.off()) return .none;
    if (key.expired(now_ns)) return .{ .expired = key };

    var who: Identity = .{
        .key_id = key.id(),
        .key_name = key.name(),
        .admin = key.adminLevel(),
        .read_only = key.readOnly(),
        .browser = key.browser(),
        .default = key.lan() or (key.id().len > 0 and std.mem.eql(u8, key.id(), default_key_id)),
        .expires_ns = key.expires(),
    };
    if (who.default) who.admin = "";

    if (key.issuer().len == 0) return .{ .who = who };

    var issuer: ?Key = null;
    for (store.items()) |*item| {
        if (item.* == .object and std.mem.eql(u8, (Key{ .value = item }).id(), key.issuer())) {
            issuer = .{ .value = item };
            break;
        }
    }
    const parent = issuer orelse return .{ .issuer_gone = key };
    if (parent.off() or parent.secret().len == 0 or parent.expired(now_ns)) {
        return .{ .issuer_gone = key };
    }

    who.issuer_id = parent.id();
    who.read_only = who.read_only or parent.readOnly();
    who.browser = who.browser or parent.browser();
    if (who.expires_ns == 0 or (parent.expires() != 0 and parent.expires() < who.expires_ns)) {
        who.expires_ns = parent.expires();
    }
    return .{ .who = who };
}

/// RefusalMessage is what a request whose key matched this outcome is told
/// (`access.Refused.Why`): why the key lets it in nowhere. null for an
/// outcome that isn't a refusal.
pub fn refusalMessage(allocator: std.mem.Allocator, outcome: Outcome) !?[]u8 {
    switch (outcome) {
        .expired => |key| {
            var buffer: [20]u8 = undefined;
            const at = formatUtcRfc3339(key.expires(), &buffer);
            return try std.fmt.allocPrint(
                allocator,
                "the gateway key \"{s}\" expired at {s}: ask for a new one",
                .{ key.name(), at },
            );
        },
        .issuer_gone => |key| return try std.fmt.allocPrint(
            allocator,
            "the gateway key \"{s}\" was issued under a key that is no longer enabled, so it no longer works",
            .{key.name()},
        ),
        else => return null,
    }
}

/// Named is secret a request from this computer is counted and limited as:
/// a managed key's form, or a value one of the store's own keys carries.
pub fn named(store: *const Store, secret: []const u8) bool {
    if (managed(secret)) return true;
    if (secret.len == 0) return false;
    for (store.items()) |*item| {
        if (item.* != .object) continue;
        const key: Key = .{ .value = item };
        if (key.secret().len > 0 and !managed(key.secret()) and constantTimeEql(secret, key.secret())) {
            return true;
        }
    }
    return false;
}

/// Mask returns the form a listing shows of the key's secret (`access.List`):
/// the named key's prefix and last six characters, or for a key of the
/// user's own only its end. Caller owns the result.
pub fn mask(allocator: std.mem.Allocator, key: Key) ![]u8 {
    const secret = key.secret();
    if (secret.len <= 8) return allocator.dupe(u8, "");
    if (!managed(secret)) {
        if (secret.len >= 12) {
            return std.fmt.allocPrint(allocator, "…{s}", .{secret[secret.len - 4 ..]});
        }
        return allocator.dupe(u8, "…");
    }
    const shown_prefix = if (std.mem.startsWith(u8, secret, key_prefix)) key_prefix else prefix;
    return std.fmt.allocPrint(allocator, "{s}…{s}", .{ shown_prefix, secret[secret.len - 6 ..] });
}

fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

// ─────────────────────────────────────────────────────────────────────────
// RFC 3339 (Go's time.Time JSON form)
// ─────────────────────────────────────────────────────────────────────────

/// Parse an RFC 3339 timestamp as Go writes one, returning nanoseconds since
/// the Unix epoch; null for anything else.
pub fn parseRfc3339(text: []const u8) ?i96 {
    // YYYY-MM-DDTHH:MM:SS
    if (text.len < 20) return null;
    const year = parseDigits(text[0..4]) orelse return null;
    if (text[4] != '-') return null;
    const month = parseDigits(text[5..7]) orelse return null;
    if (text[7] != '-') return null;
    const day = parseDigits(text[8..10]) orelse return null;
    if (text[10] != 'T' and text[10] != 't') return null;
    const hour = parseDigits(text[11..13]) orelse return null;
    if (text[13] != ':') return null;
    const minute = parseDigits(text[14..16]) orelse return null;
    if (text[16] != ':') return null;
    const second = parseDigits(text[17..19]) orelse return null;

    if (month < 1 or month > 12) return null;
    if (day < 1 or day > daysInMonth(year, month)) return null;
    if (hour > 23 or minute > 59 or second > 59) return null;

    var index: usize = 19;
    var fraction: i96 = 0;
    if (index < text.len and text[index] == '.') {
        index += 1;
        const start = index;
        var scale: i96 = 100_000_000;
        while (index < text.len and std.ascii.isDigit(text[index])) : (index += 1) {
            if (index - start >= 9) return null;
            fraction += @as(i96, text[index] - '0') * scale;
            scale = @divTrunc(scale, 10);
        }
        if (index == start) return null;
    }

    var offset: i64 = 0;
    if (index >= text.len) return null;
    if (text[index] == 'Z' or text[index] == 'z') {
        index += 1;
    } else if (text[index] == '+' or text[index] == '-') {
        const sign: i64 = if (text[index] == '-') -1 else 1;
        index += 1;
        if (index + 5 > text.len or text[index + 2] != ':') return null;
        const off_hour = parseDigits(text[index .. index + 2]) orelse return null;
        const off_minute = parseDigits(text[index + 3 .. index + 5]) orelse return null;
        if (off_hour > 23 or off_minute > 59) return null;
        offset = sign * (@as(i64, off_hour) * 3600 + @as(i64, off_minute) * 60);
        index += 5;
    } else {
        return null;
    }
    if (index != text.len) return null;

    const days = daysFromCivil(year, month, day);
    const seconds = days * 86_400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second - offset;
    return @as(i96, seconds) * std.time.ns_per_s + fraction;
}

/// Format nanoseconds since the epoch as UTC RFC 3339 with seconds
/// precision, as `time.Time.UTC().Format(time.RFC3339)` does.
pub fn formatUtcRfc3339(nanos: i96, buffer: *[20]u8) []const u8 {
    var seconds: i64 = @intCast(@divFloor(nanos, std.time.ns_per_s));
    const days = @divFloor(seconds, 86_400);
    seconds -= days * 86_400;
    const civil = civilFromDays(days);
    const hour: u8 = @intCast(@divFloor(seconds, 3600));
    const minute: u8 = @intCast(@divFloor(@mod(seconds, 3600), 60));
    const second: u8 = @intCast(@mod(seconds, 60));
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        civil.year,
        civil.month,
        civil.day,
        hour,
        minute,
        second,
    }) catch buffer[0..0];
}

fn parseDigits(text: []const u8) ?u32 {
    if (text.len == 0) return null;
    var value: u32 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

fn daysInMonth(year: u32, month: u32) u32 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeap(year)) 29 else 28,
        else => 0,
    };
}

fn isLeap(year: u32) bool {
    return (year % 4 == 0 and year % 100 != 0) or year % 400 == 0;
}

/// Days since 1970-01-01, by Howard Hinnant's civil calendar algorithm.
fn daysFromCivil(year: u32, month: u32, day: u32) i64 {
    const y: i64 = @as(i64, year) - @intFromBool(month <= 2);
    const m: i64 = month;
    const d: i64 = day;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400; // [0, 399]
    const mp = if (m > 2) m - 3 else m + 9; // [0, 11]
    const doy = @divFloor(153 * mp + 2, 5) + d - 1; // [0, 365]
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146_097 + doe - 719_468;
}

const Civil = struct { year: u32, month: u32, day: u32 };

fn civilFromDays(days: i64) Civil {
    const z = days + 719_468;
    const era = @divFloor(z, 146_097);
    const doe = z - era * 146_097; // [0, 146096]
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36_524) - @divFloor(doe, 146_096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{
        .year = @intCast(if (m <= 2) y + 1 else y),
        .month = @intCast(m),
        .day = @intCast(d),
    };
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

const testing = std.testing;

const sample =
    \\[
    \\  {
    \\    "id": "parity-admin",
    \\    "name": "Parity Admin",
    \\    "secret": "sk-magpie-parity-admin",
    \\    "admin": "any",
    \\    "future": {"keep": true}
    \\  },
    \\  {"id": "off-key", "name": "Off", "secret": "sk-magpie-key-off", "off": true},
    \\  {"id": "old", "name": "Old", "secret": "sk-magpie-key-old", "expires": "2020-01-02T03:04:05Z"},
    \\  {"id": "child", "name": "Child", "secret": "sk-magpie-key-child", "issuer": "parity-admin"},
    \\  {"id": "own", "name": "Own", "secret": "my-own-value-1234"}
    \\]
;

fn sampleStore() !Store {
    return parse(testing.allocator, sample);
}

test "parse keeps unknown fields and reads key fields" {
    var store = try sampleStore();
    defer store.deinit();

    try testing.expectEqual(@as(usize, 5), store.items().len);
    const admin = store.key(0);
    try testing.expectEqualStrings("parity-admin", admin.id());
    try testing.expectEqualStrings("Parity Admin", admin.name());
    try testing.expectEqualStrings(admin_any, admin.admin());
    try testing.expectEqualStrings(admin_any, admin.adminLevel());
    try testing.expect(!admin.off());

    const child = store.key(3);
    try testing.expectEqualStrings("parity-admin", child.issuer());
    try testing.expectEqualStrings("", child.adminLevel());
}

test "check finds a key, refuses off, expired and dead issuers" {
    var store = try sampleStore();
    defer store.deinit();

    const now: i96 = 2_000_000_000 * std.time.ns_per_s; // 2033

    const outcome = check(&store, "sk-magpie-parity-admin", now, "");
    try testing.expect(outcome == .who);
    try testing.expectEqualStrings("parity-admin", outcome.who.key_id);
    try testing.expectEqualStrings(admin_any, outcome.who.admin);

    try testing.expect(check(&store, "sk-magpie-key-off", now, "") == .none);
    try testing.expect(check(&store, "nope", now, "") == .none);
    try testing.expect(check(&store, "", now, "") == .none);

    const expired = check(&store, "sk-magpie-key-old", now, "");
    try testing.expect(expired == .expired);

    const child = check(&store, "sk-magpie-key-child", now, "");
    try testing.expect(child == .who);
    try testing.expectEqualStrings("parity-admin", child.who.issuer_id);
}

test "a dead issuer refuses its children" {
    var store = try parse(testing.allocator,
        \\[{"id":"p","name":"P","secret":"sk-magpie-key-p","off":true},
        \\ {"id":"c","name":"C","secret":"sk-magpie-key-c","issuer":"p"}]
    );
    defer store.deinit();

    const outcome = check(&store, "sk-magpie-key-c", 1_000_000_000, "");
    try testing.expect(outcome == .issuer_gone);
    try testing.expectEqualStrings("c", outcome.issuer_gone.id());
}

test "the default sharing key cannot manage magpie" {
    var store = try parse(testing.allocator,
        \\[{"id":"lan","name":"Magpie","secret":"sk-magpie-key-lan","admin":"any","lan":true}]
    );
    defer store.deinit();

    const outcome = check(&store, "sk-magpie-key-lan", 1_000_000_000, "");
    try testing.expect(outcome == .who);
    try testing.expect(outcome.who.default);
    try testing.expectEqualStrings("", outcome.who.admin);
}

test "mask shows a named key's prefix and last six, an own key only its end" {
    var store = try sampleStore();
    defer store.deinit();

    const masked_named = try mask(testing.allocator, store.key(0));
    defer testing.allocator.free(masked_named);
    try testing.expectEqualStrings("sk-magpie-…-admin", masked_named);

    const own = try mask(testing.allocator, store.key(4));
    defer testing.allocator.free(own);
    try testing.expectEqualStrings("…1234", own);
}

test "named: managed form, or a store key's own value" {
    var store = try sampleStore();
    defer store.deinit();

    try testing.expect(named(&store, "sk-magpie-whatever"));
    try testing.expect(named(&store, "my-own-value-1234"));
    try testing.expect(!named(&store, "not-a-key"));
}

test "refusalMessage says why an expired key or a dead issuer lets nobody in" {
    var store = try sampleStore();
    defer store.deinit();

    const now: i96 = 2_000_000_000 * std.time.ns_per_s; // 2033
    const expired = try refusalMessage(testing.allocator, check(&store, "sk-magpie-key-old", now, ""));
    defer if (expired) |message| testing.allocator.free(message);
    try testing.expectEqualStrings(
        "the gateway key \"Old\" expired at 2020-01-02T03:04:05Z: ask for a new one",
        expired.?,
    );

    const child = try refusalMessage(testing.allocator, check(&store, "sk-magpie-key-child", now, ""));
    defer if (child) |message| testing.allocator.free(message);
    try testing.expect(child == null);

    var dead = try parse(testing.allocator,
        \\[{"id":"p","name":"P","secret":"sk-magpie-key-p","off":true},
        \\ {"id":"c","name":"C","secret":"sk-magpie-key-c","issuer":"p"}]
    );
    defer dead.deinit();
    const gone = try refusalMessage(testing.allocator, check(&dead, "sk-magpie-key-c", 1_000_000_000, ""));
    defer if (gone) |message| testing.allocator.free(message);
    try testing.expectEqualStrings(
        "the gateway key \"C\" was issued under a key that is no longer enabled, so it no longer works",
        gone.?,
    );

    try testing.expect(try refusalMessage(testing.allocator, .none) == null);
}

test "rfc3339 round trips and rejects broken values" {
    const at = parseRfc3339("2026-12-04T01:02:03Z").?;
    try testing.expectEqual(@as(i96, 1_796_346_123) * std.time.ns_per_s, at);

    const offset = parseRfc3339("2026-12-04T09:02:03.5+08:00").?;
    try testing.expectEqual(at + std.time.ns_per_s / 2, offset);

    try testing.expect(parseRfc3339("2026-13-04T01:02:03Z") == null);
    try testing.expect(parseRfc3339("2026-12-04 01:02:03Z") == null);
    try testing.expect(parseRfc3339("garbage") == null);

    var buffer: [20]u8 = undefined;
    try testing.expectEqualStrings("2026-12-04T01:02:03Z", formatUtcRfc3339(at, &buffer));
}
