//! In-memory provider health, modeled on Magpie's fallback cooldown: a
//! provider that just answered a retryable failure rests for a while, so a
//! fallback list does not pay a doomed attempt on every request.

const std = @import("std");

pub const Health = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    entries: std.StringHashMap(Entry),
    sunk: std.StringHashMap(i64),
    cooldown_ms: i64,

    const Entry = struct {
        failures: u32 = 0,
        cooldown_until_ms: i64 = 0,
    };

    pub fn init(io: std.Io, allocator: std.mem.Allocator, cooldown_seconds: u32) Health {
        return .{
            .io = io,
            .allocator = allocator,
            .entries = std.StringHashMap(Entry).init(allocator),
            .sunk = std.StringHashMap(i64).init(allocator),
            .cooldown_ms = @as(i64, @intCast(cooldown_seconds)) * 1000,
        };
    }

    pub fn deinit(self: *Health) void {
        self.entries.deinit();
        self.sunk.deinit();
    }

    pub fn isSunk(self: *Health, provider_id: []const u8) bool {
        self.mutex.lock(self.io) catch return false;
        defer self.mutex.unlock(self.io);
        const until = self.sunk.get(provider_id) orelse return false;
        return self.nowMs() < until;
    }

    pub fn sink(self: *Health, provider_id: []const u8, seconds: u32) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        self.sunk.put(provider_id, self.nowMs() + @as(i64, @intCast(seconds)) * 1000) catch {};
    }

    pub fn isAvailable(self: *Health, provider_id: []const u8) bool {
        self.mutex.lock(self.io) catch return true;
        defer self.mutex.unlock(self.io);

        const entry = self.entries.get(provider_id) orelse return true;
        return self.nowMs() >= entry.cooldown_until_ms;
    }

    pub fn recordSuccess(self: *Health, provider_id: []const u8) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);

        if (self.entries.getPtr(provider_id)) |entry| {
            entry.failures = 0;
            entry.cooldown_until_ms = 0;
        }
        _ = self.sunk.remove(provider_id);
    }

    /// `retry_after_ms` is the upstream's own wait, when it named one.
    pub fn recordFailure(self: *Health, provider_id: []const u8, retry_after_ms: i64) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);

        const result = self.entries.getOrPut(provider_id) catch return;
        if (!result.found_existing) result.value_ptr.* = .{};
        const entry = result.value_ptr;
        entry.failures +|= 1;

        // 1×, 2×, 4×… of the configured cooldown, capped at 5×, and never
        // shorter than what the upstream asked for.
        const shift: u5 = @intCast(@min(entry.failures - 1, 3));
        var delay = self.cooldown_ms * (@as(i64, 1) << shift);
        delay = @min(delay, self.cooldown_ms * 5);
        delay = @max(delay, retry_after_ms);
        entry.cooldown_until_ms = self.nowMs() + delay;
    }

    fn nowMs(self: *Health) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }
};

test "health cooldown and recovery" {
    var health = Health.init(std.testing.io, std.testing.allocator, 60);
    defer health.deinit();

    try std.testing.expect(health.isAvailable("p"));
    health.recordFailure("p", 0);
    try std.testing.expect(!health.isAvailable("p"));

    health.recordSuccess("p");
    try std.testing.expect(health.isAvailable("p"));
}

test "retry-after lengthens the rest" {
    var health = Health.init(std.testing.io, std.testing.allocator, 1);
    defer health.deinit();

    health.recordFailure("p", 120_000);
    try std.testing.expect(!health.isAvailable("p"));
}
