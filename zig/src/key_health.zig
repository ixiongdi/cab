//! Per-key health, modeled on Magpie's key/account rests. Provider health
//! says a vendor is down; this says one key of it answered 401/429, so the
//! next request starts from another key.

const std = @import("std");

pub const KeyHealth = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    entries: std.StringHashMap(Entry),
    cooldown_ms: i64,

    const Entry = struct {
        failures: u32 = 0,
        cooldown_until_ms: i64 = 0,
    };

    pub fn init(io: std.Io, allocator: std.mem.Allocator, cooldown_seconds: u32) KeyHealth {
        return .{
            .io = io,
            .allocator = allocator,
            .entries = std.StringHashMap(Entry).init(allocator),
            .cooldown_ms = @as(i64, @intCast(cooldown_seconds)) * 1000,
        };
    }

    pub fn deinit(self: *KeyHealth) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.entries.deinit();
    }

    pub fn isAvailable(self: *KeyHealth, provider_id: []const u8, key: []const u8) bool {
        if (key.len == 0) return true;
        var buffer: [512]u8 = undefined;
        const id = identity(&buffer, provider_id, key) orelse return true;

        self.mutex.lock(self.io) catch return true;
        defer self.mutex.unlock(self.io);

        const entry = self.entries.getPtr(id) orelse return true;
        return self.nowMs() >= entry.cooldown_until_ms;
    }

    pub fn recordSuccess(self: *KeyHealth, provider_id: []const u8, key: []const u8) void {
        if (key.len == 0) return;
        var buffer: [512]u8 = undefined;
        const id = identity(&buffer, provider_id, key) orelse return;

        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        if (self.entries.getPtr(id)) |entry| {
            entry.failures = 0;
            entry.cooldown_until_ms = 0;
        }
    }

    pub fn recordFailure(
        self: *KeyHealth,
        provider_id: []const u8,
        key: []const u8,
        retry_after_ms: i64,
    ) void {
        if (key.len == 0) return;
        var buffer: [512]u8 = undefined;
        const id = identity(&buffer, provider_id, key) orelse return;

        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);

        const entry = if (self.entries.getPtr(id)) |existing|
            existing
        else blk: {
            const owned = self.allocator.dupe(u8, id) catch return;
            self.entries.put(owned, .{}) catch {
                self.allocator.free(owned);
                return;
            };
            break :blk self.entries.getPtr(owned).?;
        };

        entry.failures +|= 1;
        const shift: u5 = @intCast(@min(entry.failures - 1, 3));
        var delay = self.cooldown_ms * (@as(i64, 1) << shift);
        delay = @min(delay, self.cooldown_ms * 5);
        delay = @max(delay, retry_after_ms);
        entry.cooldown_until_ms = self.nowMs() + delay;
    }

    fn nowMs(self: *KeyHealth) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    fn identity(buffer: []u8, provider_id: []const u8, key: []const u8) ?[]const u8 {
        const hash = std.hash.Wyhash.hash(0, key);
        return std.fmt.bufPrint(buffer, "{s}#{x}", .{ provider_id, hash }) catch null;
    }
};

test "key health cooldown" {
    var health = KeyHealth.init(std.testing.io, std.testing.allocator, 60);
    defer health.deinit();

    try std.testing.expect(health.isAvailable("p", "k1"));
    health.recordFailure("p", "k1", 0);
    try std.testing.expect(!health.isAvailable("p", "k1"));
    try std.testing.expect(health.isAvailable("p", "k2"));

    health.recordSuccess("p", "k1");
    try std.testing.expect(health.isAvailable("p", "k1"));
}
