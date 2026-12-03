//! Append-only JSONL request log.
//!
//! This is deliberately a plain file (no database, no dependencies). One JSON
//! object per line; easy to tail, grep, or rotate externally.

const std = @import("std");
const util = @import("util.zig");

pub const Record = struct {
    ts: []const u8,
    method: []const u8,
    path: []const u8,
    model: []const u8,
    provider: []const u8,
    status: u16,
    duration_ms: i64,
    bytes_in: usize,
    stream: bool,
};

pub const Logger = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    file: ?std.Io.File = null,
    mutex: std.Io.Mutex = .init,

    pub fn initFile(io: std.Io, allocator: std.mem.Allocator, file: std.Io.File) Logger {
        return .{
            .io = io,
            .allocator = allocator,
            .file = file,
        };
    }

    pub fn init(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) Logger {
        var logger: Logger = .{
            .io = io,
            .allocator = allocator,
        };

        if (dir_path.len == 0) return logger;

        std.Io.Dir.cwd().createDirPath(io, dir_path) catch |err| {
            std.log.warn("cannot create log dir {s}: {t}", .{ dir_path, err });
            return logger;
        };

        const path = std.fmt.allocPrint(allocator, "{s}/requests.jsonl", .{dir_path}) catch return logger;
        defer allocator.free(path);

        logger.file = std.Io.Dir.cwd().createFile(io, path, .{
            .truncate = false,
        }) catch |err| {
            std.log.warn("cannot open request log {s}: {t}", .{ path, err });
            return logger;
        };
        return logger;
    }

    pub fn deinit(self: *Logger) void {
        if (self.file) |file| file.close(self.io);
        self.file = null;
    }

    pub fn write(self: *Logger, record: Record) void {
        const file = self.file orelse return;

        const line = std.json.Stringify.valueAlloc(self.allocator, record, .{}) catch return;
        defer self.allocator.free(line);
        const terminator = std.fmt.allocPrint(self.allocator, "{s}\n", .{line}) catch return;
        defer self.allocator.free(terminator);

        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        file.writeStreamingAll(self.io, terminator) catch {};
    }
};

test "logger writes a line" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const file = try tmp.dir.createFile(std.testing.io, "requests.jsonl", .{ .truncate = false });
    var logger = Logger.initFile(std.testing.io, testing.allocator, file);
    defer logger.deinit();

    logger.write(.{
        .ts = "2026-01-01T00:00:00Z",
        .method = "POST",
        .path = "/v1/messages",
        .model = "auto",
        .provider = "test",
        .status = 200,
        .duration_ms = 12,
        .bytes_in = 42,
        .stream = true,
    });

    const data = try tmp.dir.readFileAlloc(std.testing.io, "requests.jsonl", testing.allocator, .limited(4096));
    defer testing.allocator.free(data);
    try testing.expect(std.mem.find(u8, data, "\"status\":200") != null);
    try testing.expect(std.mem.find(u8, data, "\"stream\":true") != null);
    try testing.expect(data[data.len - 1] == '\n');
}

// Keep the timestamp helper exercised alongside the logger.
test "logger timestamp" {
    var buf: [32]u8 = undefined;
    const ts = util.nowIso(std.testing.io, &buf);
    try std.testing.expectEqual(@as(usize, 20), ts.len);
}
