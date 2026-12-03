//! Hot-swappable config snapshots. Readers load an atomic pointer; a write
//! parses and validates a new snapshot, atomically replaces the file, then
//! swaps the pointer. Old snapshots are intentionally kept for process life,
//! so requests already holding one never see freed memory.

const std = @import("std");
const config_mod = @import("config.zig");

pub const Store = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    writable: bool,
    current: std.atomic.Value(*const config_mod.Config),
    write_mutex: std.Io.Mutex = .init,

    pub fn init(
        io: std.Io,
        allocator: std.mem.Allocator,
        path: []const u8,
        config: *const config_mod.Config,
        writable: bool,
    ) Store {
        return .{
            .io = io,
            .allocator = allocator,
            .path = path,
            .writable = writable,
            .current = .init(config),
        };
    }

    pub fn load(self: *const Store) *const config_mod.Config {
        return self.current.load(.acquire);
    }

    pub fn replace(self: *Store, config: *const config_mod.Config, json: []const u8) !void {
        if (!self.writable or self.path.len == 0) return error.ReadOnly;

        try self.write_mutex.lock(self.io);
        defer self.write_mutex.unlock(self.io);

        const tmp = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{self.path});
        defer self.allocator.free(tmp);

        var file = if (std.fs.path.isAbsolute(tmp))
            try std.Io.Dir.createFileAbsolute(self.io, tmp, .{})
        else
            try std.Io.Dir.cwd().createFile(self.io, tmp, .{});
        file.writeStreamingAll(self.io, json) catch |err| {
            file.close(self.io);
            return err;
        };
        file.close(self.io);

        if (std.fs.path.isAbsolute(tmp)) {
            try std.Io.Dir.renameAbsolute(tmp, self.path, self.io);
        } else {
            try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), self.path, self.io);
        }
        self.current.store(config, .release);
    }
};
