//! Conversation affinity: the provider/model that answered a session keeps
//! its next turn, so the vendor's prompt cache is read again. Pins are kept
//! in `affinity.json`, shaped like Magpie's file but in cabz's own format.

const std = @import("std");

pub const Pin = struct {
    provider_id: []const u8,
    model: []const u8,
    key_hash: u64 = 0,
    last_seen_ms: i64 = 0,
};

pub const Store = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    ttl_ms: i64,
    mutex: std.Io.Mutex = .init,
    pins: std.StringHashMap(Pin),

    pub fn init(io: std.Io, allocator: std.mem.Allocator, path: []const u8, ttl_seconds: u32) Store {
        var store: Store = .{
            .io = io,
            .allocator = allocator,
            .path = path,
            .ttl_ms = @as(i64, @intCast(ttl_seconds)) * 1000,
            .pins = std.StringHashMap(Pin).init(allocator),
        };
        store.load();
        return store;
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
        const pin = self.pins.get(session) orelse return null;
        if (self.ttl_ms > 0 and self.nowMs() - pin.last_seen_ms > self.ttl_ms) return null;
        return pin;
    }

    pub fn record(
        self: *Store,
        session: []const u8,
        provider_id: []const u8,
        model: []const u8,
        key_hash: u64,
    ) void {
        if (session.len == 0) return;
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);

        self.pruneLocked();
        const now = self.nowMs();
        if (self.pins.getPtr(session)) |pin| {
            pin.* = .{ .provider_id = provider_id, .model = model, .key_hash = key_hash, .last_seen_ms = now };
        } else {
            const owned = self.allocator.dupe(u8, session) catch return;
            self.pins.put(owned, .{ .provider_id = provider_id, .model = model, .key_hash = key_hash, .last_seen_ms = now }) catch {
                self.allocator.free(owned);
                return;
            };
        }
        self.saveLocked();
    }

    const Record = struct {
        session: []const u8,
        provider: []const u8,
        model: []const u8,
        key_hash: []const u8 = "",
        last_seen_ms: i64 = 0,
    };
    const File = struct {
        version: u32 = 1,
        pins: []const Record = &.{},
    };

    fn load(self: *Store) void {
        if (self.path.len == 0) return;
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, self.path, self.allocator, .limited(8 * 1024 * 1024)) catch return;
        defer self.allocator.free(data);

        const file = std.json.parseFromSliceLeaky(File, self.allocator, data, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return;

        for (file.pins) |pin_record| {
            if (pin_record.session.len == 0 or pin_record.provider.len == 0) continue;
            const key_hash = std.fmt.parseInt(u64, pin_record.key_hash, 16) catch 0;
            const owned_session = self.allocator.dupe(u8, pin_record.session) catch continue;
            self.pins.put(owned_session, .{
                .provider_id = self.allocator.dupe(u8, pin_record.provider) catch {
                    self.allocator.free(owned_session);
                    continue;
                },
                .model = self.allocator.dupe(u8, pin_record.model) catch {
                    self.allocator.free(owned_session);
                    continue;
                },
                .key_hash = key_hash,
                .last_seen_ms = pin_record.last_seen_ms,
            }) catch {
                self.allocator.free(owned_session);
            };
        }
    }

    fn pruneLocked(self: *Store) void {
        if (self.ttl_ms <= 0) return;
        const now = self.nowMs();
        var expired = std.ArrayList([]const u8).empty;
        defer expired.deinit(self.allocator);

        var it = self.pins.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.last_seen_ms == 0 or now - entry.value_ptr.last_seen_ms > self.ttl_ms) {
                expired.append(self.allocator, entry.key_ptr.*) catch return;
            }
        }
        for (expired.items) |key| {
            if (self.pins.remove(key)) self.allocator.free(key);
        }
    }

    fn nowMs(self: *Store) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    fn saveLocked(self: *Store) void {
        if (self.path.len == 0) return;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        var records = std.ArrayList(Record).empty;
        defer records.deinit(self.allocator);

        var it = self.pins.iterator();
        while (it.next()) |entry| {
            const hash = std.fmt.allocPrint(scratch.allocator(), "{x}", .{entry.value_ptr.key_hash}) catch continue;
            records.append(self.allocator, .{
                .session = entry.key_ptr.*,
                .provider = entry.value_ptr.provider_id,
                .model = entry.value_ptr.model,
                .key_hash = hash,
                .last_seen_ms = entry.value_ptr.last_seen_ms,
            }) catch return;
        }

        const json = std.json.Stringify.valueAlloc(self.allocator, File{ .pins = records.items }, .{}) catch return;
        defer self.allocator.free(json);

        const tmp = std.fmt.allocPrint(self.allocator, "{s}.tmp", .{self.path}) catch return;
        defer self.allocator.free(tmp);

        var file = if (std.fs.path.isAbsolute(tmp))
            std.Io.Dir.createFileAbsolute(self.io, tmp, .{}) catch return
        else
            std.Io.Dir.cwd().createFile(self.io, tmp, .{}) catch return;
        file.writeStreamingAll(self.io, json) catch {
            file.close(self.io);
            return;
        };
        file.close(self.io);

        if (std.fs.path.isAbsolute(tmp)) {
            std.Io.Dir.renameAbsolute(tmp, self.path, self.io) catch return;
        } else {
            std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), self.path, self.io) catch return;
        }
    }
};

test "affinity pin and key hash" {
    var store = Store.init(std.testing.io, std.testing.allocator, "", 0);
    defer store.deinit();

    try std.testing.expect(store.get("s1") == null);
    store.record("s1", "p1", "m1", 42);
    const pin = store.get("s1").?;
    try std.testing.expectEqualStrings("p1", pin.provider_id);
    try std.testing.expectEqualStrings("m1", pin.model);
    try std.testing.expectEqual(@as(u64, 42), pin.key_hash);
    store.record("s1", "p2", "m2", 7);
    try std.testing.expectEqualStrings("p2", store.get("s1").?.provider_id);
    try std.testing.expectEqual(@as(u64, 7), store.get("s1").?.key_hash);
}
