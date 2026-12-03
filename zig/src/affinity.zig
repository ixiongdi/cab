//! Conversation affinity: the provider/model that answered a session keeps
//! its next turn, so the vendor's prompt cache is read again. The first port
//! keeps this in memory; Magpie's affinity.json persistence comes next.

const std = @import("std");

pub const Pin = struct {
    provider_id: []const u8,
    model: []const u8,
};

pub const Store = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    pins: std.StringHashMap(Pin),

    pub fn init(io: std.Io, allocator: std.mem.Allocator) Store {
        return .{
            .io = io,
            .allocator = allocator,
            .pins = std.StringHashMap(Pin).init(allocator),
        };
    }

    pub fn deinit(self: *Store) void {
        var it = self.pins.iterator();
        while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.pins.deinit();
    }

    pub fn get(self: *Store, session: []const u8) ?Pin {
        if (session.len == 0) return null;
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        return self.pins.get(session);
    }

    pub fn record(self: *Store, session: []const u8, provider_id: []const u8, model: []const u8) void {
        if (session.len == 0) return;
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);

        if (self.pins.getPtr(session)) |pin| {
            pin.* = .{ .provider_id = provider_id, .model = model };
            return;
        }
        const owned = self.allocator.dupe(u8, session) catch return;
        self.pins.put(owned, .{ .provider_id = provider_id, .model = model }) catch {
            self.allocator.free(owned);
        };
    }
};

test "affinity pin" {
    var store = Store.init(std.testing.io, std.testing.allocator);
    defer store.deinit();

    try std.testing.expect(store.get("s1") == null);
    store.record("s1", "p1", "m1");
    const pin = store.get("s1").?;
    try std.testing.expectEqualStrings("p1", pin.provider_id);
    try std.testing.expectEqualStrings("m1", pin.model);
    store.record("s1", "p2", "m2");
    try std.testing.expectEqualStrings("p2", store.get("s1").?.provider_id);
}
