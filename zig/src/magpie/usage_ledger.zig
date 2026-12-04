//! The gateway's ledgers and kept state beside the config files, as the
//! port of `internal/usage`'s log and `internal/gateway/history.go`:
//! `usage.jsonl` (one `usage.Record` a line) and
//! `routing/<day>.jsonl` (one done `Route` a line, a day to a file).
//!
//! This milestone ports their storage only: append one line, replay the
//! complete ones tolerantly, and name a route's day the local date, as
//! `saveRoute` does (`time.Local().Format("2006-01-02")`). Reading records
//! back as typed `usage.Record`s, the totals, costs and limits are M4/M5
//! work; replay here yields each whole line's parsed JSON and skips the
//! broken lines and the line still being written, as `Load` and `eachLine`
//! do. The affinity/served/quota state files' shapes arrive with the
//! modules that write them (M2/M5).
//!
//! A day's routes go in numbered parts once a part reaches 256 MiB
//! (`2026-12-04.1.jsonl`), as `dayAppendPath` does. A day's file is never
//! rewritten, so there is no `.bak`; appends are one open/write/close,
//! 0600.
//!
//! Known difference: Linux and the other non-Windows targets name the day
//! in UTC, because a local date needs the system's time zone rules and
//! Zig's std has no local-time lookup; Windows converts with
//! `SystemTimeToTzSpecificLocalTime`. This is recorded in
//! `parity/matrix.md`.

const std = @import("std");
const builtin = @import("builtin");
const fsutil = @import("fsutil.zig");
const json_doc = @import("json_doc.zig");

pub const file_name = "usage.jsonl";
pub const routing_dir_name = "routing";

/// historyFileBytes: past this size a day goes on in its next numbered file.
pub const route_part_bytes: u64 = 256 << 20;

/// usage.Path: usage.jsonl next to providers.json.
pub fn usagePath(allocator: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ data_dir, file_name });
}

/// gateway.HistoryDir: <data>/routing.
pub fn routingDir(allocator: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ data_dir, routing_dir_name });
}

/// Append one record to usage.jsonl. `Append` swallows the error at its
/// call site: accounting must never break a call.
pub fn appendUsage(
    io: std.Io,
    allocator: std.mem.Allocator,
    data_dir: []const u8,
    line: []const u8,
) !void {
    const path = try usagePath(allocator, data_dir);
    defer allocator.free(path);
    try appendLine(io, path, line);
}

/// Append one done route to its day's file, the day taken from the request
/// as `saveRoute` takes it. Errors are for the caller to swallow, as
/// saveRoute does.
pub fn appendRoute(
    io: std.Io,
    allocator: std.mem.Allocator,
    data_dir: []const u8,
    timestamp: std.Io.Timestamp,
    line: []const u8,
) !void {
    var day_buffer: [10]u8 = undefined;
    const day = try localDay(&day_buffer, timestamp);
    try appendRouteOn(io, allocator, data_dir, day, line);
}

/// appendRouteOn is appendRoute for a day already named.
pub fn appendRouteOn(
    io: std.Io,
    allocator: std.mem.Allocator,
    data_dir: []const u8,
    day: []const u8,
    line: []const u8,
) !void {
    const dir = try routingDir(allocator, data_dir);
    defer allocator.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);

    const path = try routePathFor(io, allocator, dir, day, route_part_bytes);
    defer allocator.free(path);
    try appendLine(io, path, line);
}

/// dayAppendPath: the first of the day's files with room, `day.jsonl` then
/// `day.1.jsonl`, ... A file that can't be stat'ed is taken as the one
/// (`os.Stat` error and all), as the Go original does.
pub fn routePathFor(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: []const u8,
    day: []const u8,
    part_bytes: u64,
) ![]u8 {
    var number: usize = 0;
    while (true) : (number += 1) {
        const name = if (number == 0)
            try std.fmt.allocPrint(allocator, "{s}.jsonl", .{day})
        else
            try std.fmt.allocPrint(allocator, "{s}.{d}.jsonl", .{ day, number });
        defer allocator.free(name);

        const path = try std.fs.path.join(allocator, &.{ dir, name });
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return path;
        if (stat.size < part_bytes) return path;
        allocator.free(path);
    }
}

/// Append a line and its newline to a file, making the folder 0755 and the
/// file 0600. `line` is one line of JSON: a newline in it is refused.
pub fn appendLine(
    io: std.Io,
    path: []const u8,
    line: []const u8,
) !void {
    if (std.mem.indexOfScalar(u8, line, '\n') != null) return error.InvalidLine;
    try fsutil.makeParent(io, path);

    var file = try std.Io.Dir.cwd().createFile(io, path, .{
        .read = true, // the handle is stat'ed for the append position
        .truncate = false,
        .permissions = fsutil.filePermissions(0o600),
    });
    defer file.close(io);

    const stat = try file.stat(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try writer.seekTo(stat.size);
    try writer.interface.writeAll(line);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    try file.sync(io);
}

/// Replay the complete lines of a JSON-lines file. `handle` gets the line
/// as it is on disk (trimmed) and its parsed JSON; invalid lines are passed
/// over, and a last line without its newline waits for the next read
/// (`usage.Load`; an unfinished line is left for the next read). A missing
/// file has nothing to replay. The value borrows from a per-line document
/// and is valid only during the call.
pub fn replay(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    context: anytype,
    comptime handle: fn (@TypeOf(context), []const u8, *const std.json.Value) anyerror!void,
) !void {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer file.close(io);

    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    while (true) {
        const raw = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return, // the line being written waits
            error.StreamTooLong => {
                discardLine(&reader.interface);
                continue;
            },
            error.ReadFailed => return error.ReadFailed,
        };
        const text = std.mem.trim(u8, raw[0 .. raw.len - 1], " \t\r\n");
        if (text.len == 0) continue;

        var doc = json_doc.Doc.parse(allocator, text) catch continue;
        defer doc.deinit();
        try handle(context, text, doc.rootConst());
    }
}

/// replayUsage is replay for <data>/usage.jsonl.
pub fn replayUsage(
    io: std.Io,
    allocator: std.mem.Allocator,
    data_dir: []const u8,
    context: anytype,
    comptime handle: fn (@TypeOf(context), []const u8, *const std.json.Value) anyerror!void,
) !void {
    const path = try usagePath(allocator, data_dir);
    defer allocator.free(path);
    try replay(io, allocator, path, context, handle);
}

fn discardLine(reader: *std.Io.Reader) void {
    while (true) {
        const byte = reader.takeByte() catch return;
        if (byte == '\n') return;
    }
}

/// The local calendar day of an instant, YYYY-MM-DD, as
/// `time.Local().Format("2006-01-02")` names a route's file. Windows asks
/// the system's time zone rules; elsewhere (no time zone database in std)
/// the day is UTC.
pub fn localDay(buffer: *[10]u8, timestamp: std.Io.Timestamp) ![]const u8 {
    if (comptime builtin.os.tag == .windows) {
        if (windowsLocalDay(buffer, timestamp)) |day| return day;
    }
    const seconds = @divFloor(timestamp.nanoseconds, std.time.ns_per_s);
    return utcDaySeconds(buffer, seconds);
}

/// The system's UTC offset at an instant, in seconds (28800 for UTC+8),
/// as Go's `time.Now().Zone()` answers it. Windows asks the system's time
/// zone rules; elsewhere (no time zone database in std) there is none and
/// the answer is null for the caller to say 0, which `parity/matrix.md`
/// records.
pub fn localOffsetSeconds(timestamp: std.Io.Timestamp) ?i64 {
    if (comptime builtin.os.tag == .windows) {
        return windowsLocalOffset(timestamp);
    }
    return null;
}

/// utcDay is the calendar day of seconds since the Unix epoch, in UTC.
pub fn utcDay(buffer: *[10]u8, seconds_since_epoch: i64) []const u8 {
    return utcDaySeconds(buffer, seconds_since_epoch);
}

const windows_time = struct {
    const SYSTEMTIME = extern struct {
        year: u16,
        month: u16,
        day_of_week: u16,
        day: u16,
        hour: u16,
        minute: u16,
        second: u16,
        milliseconds: u16,
    };

    extern "kernel32" fn FileTimeToSystemTime(
        file_time: *const std.os.windows.FILETIME,
        system_time: *SYSTEMTIME,
    ) callconv(.winapi) std.os.windows.BOOL;

    extern "kernel32" fn SystemTimeToTzSpecificLocalTime(
        time_zone_information: ?*const anyopaque,
        universal_time: *const SYSTEMTIME,
        local_time: *SYSTEMTIME,
    ) callconv(.winapi) std.os.windows.BOOL;
};

fn windowsLocalDay(buffer: *[10]u8, timestamp: std.Io.Timestamp) ?[]const u8 {
    const filetime = windowsFileTime(timestamp) orelse return null;
    var utc: windows_time.SYSTEMTIME = undefined;
    if (!windows_time.FileTimeToSystemTime(&filetime, &utc).toBool()) return null;
    var local: windows_time.SYSTEMTIME = undefined;
    if (!windows_time.SystemTimeToTzSpecificLocalTime(null, &utc, &local).toBool()) return null;

    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        local.year,
        local.month,
        local.day,
    }) catch null;
}

fn windowsLocalOffset(timestamp: std.Io.Timestamp) ?i64 {
    const filetime = windowsFileTime(timestamp) orelse return null;
    var utc: windows_time.SYSTEMTIME = undefined;
    if (!windows_time.FileTimeToSystemTime(&filetime, &utc).toBool()) return null;
    var local: windows_time.SYSTEMTIME = undefined;
    if (!windows_time.SystemTimeToTzSpecificLocalTime(null, &utc, &local).toBool()) return null;
    return systemTimeSeconds(&local) - systemTimeSeconds(&utc);
}

fn windowsFileTime(timestamp: std.Io.Timestamp) ?std.os.windows.FILETIME {
    const seconds: i128 = @divFloor(timestamp.nanoseconds, std.time.ns_per_s);
    const since_1601 = seconds + 11_644_473_600; // FILETIME's epoch
    if (since_1601 < 0) return null;
    const filetime_100ns = std.math.cast(u64, since_1601 * 10_000_000) orelse return null;
    return .{
        .dwLowDateTime = @truncate(filetime_100ns),
        .dwHighDateTime = @truncate(filetime_100ns >> 32),
    };
}

fn systemTimeSeconds(st: *const windows_time.SYSTEMTIME) i64 {
    const days = daysFromCivil(st.year, st.month, st.day);
    return days * 86_400 + @as(i64, st.hour) * 3600 + @as(i64, st.minute) * 60 + st.second;
}

/// daysFromCivil is Howard Hinnant's civil-to-days algorithm, the inverse
/// of civilFromDays.
fn daysFromCivil(year: u16, month: u16, day: u16) i64 {
    const y: i64 = @as(i64, year) - @as(i64, if (month <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe: i64 = y - era * 400;
    const m: i64 = @as(i64, month);
    const doy: i64 = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + @as(i64, day) - 1;
    const doe: i64 = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146_097 + doe - 719_468;
}

fn utcDaySeconds(buffer: *[10]u8, seconds_since_epoch: i128) []const u8 {
    const days = std.math.cast(i64, @divFloor(seconds_since_epoch, 86_400)) orelse 0;
    const civil = civilFromDays(days);
    const year: u64 = std.math.cast(u64, civil.year) orelse 0;
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        year,
        civil.month,
        civil.day,
    }) catch unreachable;
}

const Civil = struct { year: i64, month: u8, day: u8 };

/// civilFromDays is Howard Hinnant's days-to-civil algorithm, as Go's
/// time.Time derives the date from the Unix day count.
fn civilFromDays(days_since_epoch: i64) Civil {
    const z = days_since_epoch + 719_468;
    const era = @divFloor(z, 146_097);
    const doe: u64 = @intCast(z - era * 146_097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    const year: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const day: u64 = doy - (153 * mp + 2) / 5 + 1;
    const month: u64 = if (mp < 10) mp + 3 else mp - 9;
    return .{
        .year = if (month <= 2) year + 1 else year,
        .month = @intCast(month),
        .day = @intCast(day),
    };
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn tmpRoot(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    const cwd = try std.process.currentPathAlloc(testing.io, allocator);
    defer allocator.free(cwd);
    return std.fs.path.resolveAlloc(allocator, &.{ cwd, ".zig-cache", "tmp", tmp.sub_path[0..] });
}

const Collector = struct {
    allocator: std.mem.Allocator,
    lines: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *Collector) void {
        for (self.lines.items) |line| self.allocator.free(line);
        self.lines.deinit(self.allocator);
    }
};

fn collectLine(context: *Collector, line: []const u8, value: *const std.json.Value) !void {
    _ = value;
    try context.lines.append(context.allocator, try context.allocator.dupe(u8, line));
}

test "appended records are one line each" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const data_dir = try std.fs.path.join(testing.allocator, &.{ root, "data" });
    defer testing.allocator.free(data_dir);

    try appendUsage(testing.io, testing.allocator, data_dir, "{\"model\":\"a\",\"in\":1}");
    try appendUsage(testing.io, testing.allocator, data_dir, "{\"model\":\"b\",\"in\":2}");

    const path = try usagePath(testing.allocator, data_dir);
    defer testing.allocator.free(path);
    const bytes = try fsutil.readFileAlloc(testing.io, testing.allocator, path, 1 << 20);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(
        "{\"model\":\"a\",\"in\":1}\n{\"model\":\"b\",\"in\":2}\n",
        bytes,
    );
}

test "replay skips broken lines and leaves an unfinished one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const data_dir = try std.fs.path.join(testing.allocator, &.{ root, "data" });
    defer testing.allocator.free(data_dir);

    const path = try usagePath(testing.allocator, data_dir);
    defer testing.allocator.free(path);
    try fsutil.writeFileAtomic(
        testing.io,
        testing.allocator,
        path,
        "{\"model\":\"a\"}\nnot json\n{\"model\":\"b\"}\n{\"model\":\"tail\"}",
        0o600,
    );

    var collector = Collector{ .allocator = testing.allocator };
    defer collector.deinit();
    try replayUsage(testing.io, testing.allocator, data_dir, &collector, collectLine);
    try testing.expectEqual(@as(usize, 2), collector.lines.items.len);
    try testing.expectEqualStrings("{\"model\":\"a\"}", collector.lines.items[0]);
    try testing.expectEqualStrings("{\"model\":\"b\"}", collector.lines.items[1]);

    // The unfinished line waits until its newline is there.
    try appendLine(testing.io, path, "");
    collector.deinit();
    collector = Collector{ .allocator = testing.allocator };
    try replayUsage(testing.io, testing.allocator, data_dir, &collector, collectLine);
    try testing.expectEqual(@as(usize, 3), collector.lines.items.len);
    try testing.expectEqualStrings("{\"model\":\"tail\"}", collector.lines.items[2]);
}

test "a record line cannot hold a newline" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const path = try std.fs.path.join(testing.allocator, &.{ root, "usage.jsonl" });
    defer testing.allocator.free(path);

    try testing.expectError(
        error.InvalidLine,
        appendLine(testing.io, path, "a\nb"),
    );
}

test "a route's day file is named and numbered" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const dir = try std.fs.path.join(testing.allocator, &.{ root, "routing" });
    defer testing.allocator.free(dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, dir);

    const first = try routePathFor(testing.io, testing.allocator, dir, "2026-12-04", 10);
    defer testing.allocator.free(first);
    try testing.expect(std.mem.endsWith(u8, first, "2026-12-04.jsonl"));

    // A part that reached the size goes on in the next number.
    try appendLine(testing.io, first, "0123456789");
    const second = try routePathFor(testing.io, testing.allocator, dir, "2026-12-04", 10);
    defer testing.allocator.free(second);
    try testing.expect(std.mem.endsWith(u8, second, "2026-12-04.1.jsonl"));
}

test "a done route lands in its local day's file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const data_dir = try std.fs.path.join(testing.allocator, &.{ root, "data" });
    defer testing.allocator.free(data_dir);

    const timestamp = std.Io.Timestamp{ .nanoseconds = 1_796_342_400 * std.time.ns_per_s };
    try appendRoute(testing.io, testing.allocator, data_dir, timestamp, "{\"id\":7}");

    var day_buffer: [10]u8 = undefined;
    const day = try localDay(&day_buffer, timestamp);
    const name = try std.fmt.allocPrint(testing.allocator, "{s}.jsonl", .{day});
    defer testing.allocator.free(name);
    const path = try std.fs.path.join(testing.allocator, &.{ data_dir, "routing", name });
    defer testing.allocator.free(path);

    const bytes = try fsutil.readFileAlloc(testing.io, testing.allocator, path, 1 << 20);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("{\"id\":7}\n", bytes);
}

test "UTC days come out as Go's calendar" {
    var buffer: [10]u8 = undefined;
    try testing.expectEqualStrings("1970-01-01", utcDay(&buffer, 0));
    try testing.expectEqualStrings("2000-02-29", utcDay(&buffer, 951_782_400));
    try testing.expectEqualStrings("2026-12-04", utcDay(&buffer, 1_796_342_400));

    // The local day of the same instant has the same shape.
    const today = try localDay(&buffer, std.Io.Timestamp.now(testing.io, .real));
    try testing.expectEqual(@as(usize, 10), today.len);
    try testing.expectEqual(@as(u8, '-'), today[4]);
    try testing.expectEqual(@as(u8, '-'), today[7]);
}
