//! File helpers shared by the Magpie data files, ported from Magpie's
//! `internal/steady`, `internal/edit/file.go` and `internal/lastgood`.
//!
//! Three things matter here beyond reading and writing:
//!  - a file another process is renaming over keeps failing on Windows for
//!    a moment ("Access is denied"), so reads and renames are retried, 50
//!    times 10ms, as steady does;
//!  - a write goes to a temp file beside the target, is flushed, and is
//!    renamed over it, so a crash leaves the old file or the new one, never
//!    half of either;
//!  - before magpie's own file is replaced, its last valid generation is
//!    kept beside it as `<file>.bak`, and a file that doesn't parse but is
//!    someone's edit (not empty, not every byte zero) is never written over
//!    (lastgood.KeepEdited). A file left empty or all zero by a crash is
//!    copied aside as `<file>.bad-<time>` and written over.
//!
//! Known difference from the Go original: the `.bad-` timestamp is UTC
//! (Zig's std has no local-time lookup), and permissions are 0600 with
//! `default_file` on Windows, where Zig's std exposes no mode. This is
//! recorded in `parity/matrix.md`.

const std = @import("std");
const builtin = @import("builtin");

pub const default_read_limit = 16 * 1024 * 1024;

/// steady's bounds: what holds a file is another read or rename, done in
/// milliseconds, so half a second is enough.
pub const steady_tries: usize = 50;
pub const steady_pause_ns: i64 = 10 * std.time.ns_per_ms;

/// A temp file beside a file goes untouched this long before the next write
/// takes it for one a crash left (steady's staleTemps).
pub const stale_temp_ns: i96 = 10 * 60 * std.time.ns_per_s;

pub const bak_suffix = ".bak";
pub const bad_marker = ".bad-";

/// A file's permissions: 0600 on POSIX; Windows has only `default_file`.
pub fn filePermissions(mode: u32) std.Io.File.Permissions {
    if (comptime builtin.os.tag == .windows) return .default_file;
    return .fromMode(@intCast(mode));
}

fn retryable(err: anyerror, attempt: usize) bool {
    if (comptime builtin.os.tag != .windows) return false;
    return attempt < steady_tries and
        err != error.FileNotFound and
        err != error.OutOfMemory;
}

fn retrySleep(io: std.Io) void {
    std.Io.sleep(io, .fromNanoseconds(steady_pause_ns), .awake) catch {};
}

fn openFileForRead(io: std.Io, path: []const u8) !std.Io.File {
    return if (std.fs.path.isAbsolute(path))
        std.Io.Dir.openFileAbsolute(io, path, .{})
    else
        std.Io.Dir.cwd().openFile(io, path, .{});
}

/// Read a whole file, absolute or relative to the working folder, waiting
/// out a file being replaced as steady.ReadFile does.
pub fn readFileAlloc(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    limit: u64,
) ![]u8 {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        return readFileOnce(io, allocator, path, limit) catch |err| {
            if (!retryable(err, attempt)) return err;
            retrySleep(io);
            continue;
        };
    }
}

fn readFileOnce(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    limit: u64,
) ![]u8 {
    var file = try openFileForRead(io, path);
    defer file.close(io);

    var buffer: [16 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return reader.interface.allocRemaining(allocator, .limited(limit));
}

/// Read a whole file, or null when it doesn't exist.
pub fn readFileOptional(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    limit: u64,
) !?[]u8 {
    return readFileAlloc(io, allocator, path, limit) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| return e,
    };
}

/// The path of a file's last good generation: `<path>.bak`.
pub fn bakPath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.mem.concat(allocator, u8, &.{ path, bak_suffix });
}

/// legacyPath is `path ++ suffix`, the caller owning the bytes.
pub fn suffixPath(allocator: std.mem.Allocator, path: []const u8, suffix: []const u8) ![]u8 {
    return std.mem.concat(allocator, u8, &.{ path, suffix });
}

fn deletePath(io: std.Io, path: []const u8) void {
    if (std.fs.path.isAbsolute(path)) {
        std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    } else {
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }
}

fn renameOnce(io: std.Io, from: []const u8, to: []const u8) !void {
    if (std.fs.path.isAbsolute(from) and std.fs.path.isAbsolute(to)) {
        try std.Io.Dir.renameAbsolute(from, to, io);
    } else {
        const cwd = std.Io.Dir.cwd();
        try cwd.rename(from, cwd, to, io);
    }
}

/// Rename, waiting out a reader holding the new path open, as steady.Rename
/// does.
pub fn renameSteady(io: std.Io, from: []const u8, to: []const u8) !void {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        renameOnce(io, from, to) catch |err| {
            if (!retryable(err, attempt)) return err;
            retrySleep(io);
            continue;
        };
        return;
    }
}

fn parentDir(path: []const u8) ?[]const u8 {
    const dir = std.fs.path.dirname(path) orelse return null;
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return null;
    return dir;
}

/// makeParent creates the folder path lives in, if any, as `createDirPath`
/// does (0755 by default). Append-only files (usage.jsonl) use it too.
pub fn makeParent(io: std.Io, path: []const u8) !void {
    const dir = parentDir(path) orelse return;
    std.Io.Dir.cwd().createDirPath(io, dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

fn fileHoldsNow(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    data: []const u8,
    mode: u32,
) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    if (stat.size != data.len) return false;
    if (comptime builtin.os.tag != .windows) {
        if (stat.permissions.toMode() != @as(std.posix.mode_t, @intCast(mode))) return false;
    }
    const old = readFileAlloc(io, allocator, path, data.len + 1) catch return false;
    defer allocator.free(old);
    return std.mem.eql(u8, old, data);
}

/// writeFileAtomic writes data to path through a temp file in the same
/// folder, flushing it before the rename (steady.WriteFile; edit.WriteAtomic).
/// A file that already holds these bytes, with the mode the write would
/// give it, is left alone, mtime and all. The caller makes the folder with
/// the permissions it means (0755 for the config folder, 0700 for a
/// private one), as the Go writes do.
pub fn writeFileAtomic(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    data: []const u8,
    mode: u32,
) !void {
    if (fileHoldsNow(io, allocator, path, data, mode)) return;

    try makeParent(io, path);

    var random: u64 = undefined;
    io.random(std.mem.asBytes(&random));
    const base = std.fs.path.basename(path);
    const tmp_name = try std.fmt.allocPrint(allocator, ".{s}.{x}.tmp", .{ base, random });
    defer allocator.free(tmp_name);
    const tmp_path = if (parentDir(path)) |dir|
        try std.fs.path.join(allocator, &.{ dir, tmp_name })
    else
        try allocator.dupe(u8, tmp_name);
    defer allocator.free(tmp_path);

    var file = if (std.fs.path.isAbsolute(tmp_path))
        try std.Io.Dir.createFileAbsolute(io, tmp_path, .{
            .exclusive = true,
            .permissions = filePermissions(mode),
        })
    else
        try std.Io.Dir.cwd().createFile(io, tmp_path, .{
            .exclusive = true,
            .permissions = filePermissions(mode),
        });
    var open = true;
    errdefer {
        if (open) {
            file.close(io);
            open = false;
        }
        deletePath(io, tmp_path);
    }

    try file.writeStreamingAll(io, data);
    try file.sync(io);
    file.close(io);
    open = false;

    renameSteady(io, tmp_path, path) catch |err| {
        deletePath(io, tmp_path);
        return err;
    };
    removeStaleTemps(io, allocator, path);
}

/// RemoveStaleTemps removes the temp files earlier writes of path left
/// beside it, once a later write has gone through: `.<base>.<digits>.tmp`,
/// untouched for ten minutes (steady.RemoveStaleTemps). Best effort.
pub fn removeStaleTemps(io: std.Io, allocator: std.mem.Allocator, path: []const u8) void {
    const dir_path = parentDir(path) orelse ".";
    var dir = if (std.fs.path.isAbsolute(dir_path))
        std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return
    else
        std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    const base = std.fs.path.basename(path);
    const prefix = std.fmt.allocPrint(allocator, ".{s}.", .{base}) catch return;
    defer allocator.free(prefix);

    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    var it = dir.iterate();
    while (it.next(io) catch return) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        const rest = entry.name[prefix.len..];
        if (!std.mem.endsWith(u8, rest, ".tmp")) continue;
        const digits = rest[0 .. rest.len - ".tmp".len];
        if (digits.len == 0) continue;
        var all_digits = true;
        for (digits) |byte| {
            if (!std.ascii.isDigit(byte)) all_digits = false;
        }
        if (!all_digits) continue;

        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        if (now - stat.mtime.nanoseconds <= stale_temp_ns) continue;
        dir.deleteFile(io, entry.name) catch {};
    }
}

/// What keepEdited did before a write.
pub const KeepOutcome = enum {
    /// The file isn't there: a first use, nothing to keep.
    missing,
    /// The file parsed and became `<file>.bak`.
    kept,
    /// The file parsed and the `.bak` already held these bytes.
    unchanged,
    /// The file was empty or all zero (what a crash leaves) and was copied
    /// aside as `<file>.bad-<time>`.
    set_aside,
};

/// keepEdited is lastgood.KeepEdited: called before path is written over,
/// it keeps the valid file there now as `<path>.bak` (unless the `.bak`
/// already holds those bytes), copies an empty or all-zero file aside as
/// `<path>.bad-<time>`, and refuses with error.Edited a file that doesn't
/// parse and is someone's edit, so magpie's own write never loses it.
pub fn keepEdited(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    comptime valid: fn ([]const u8) bool,
    mode: u32,
) !KeepOutcome {
    const current = readFileAlloc(io, allocator, path, default_read_limit) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return err,
    };
    defer allocator.free(current);

    if (valid(current)) {
        const bak_path = try bakPath(allocator, path);
        defer allocator.free(bak_path);
        if (readFileOptional(io, allocator, bak_path, default_read_limit) catch null) |old| {
            defer allocator.free(old);
            if (std.mem.eql(u8, old, current)) return .unchanged;
        }
        try writeFileAtomic(io, allocator, bak_path, current, mode);
        return .kept;
    }

    if (edited(current)) return error.Edited;

    try keepBad(io, allocator, path, current);
    return .set_aside;
}

/// edited is lastgood.Edited: b, a file's contents that aren't valid, are
/// someone's edit rather than what a crash leaves — not empty, not every
/// byte zero, nor only an editor's byte-order mark.
pub fn edited(b: []const u8) bool {
    var value = std.mem.trim(u8, b, " \t\r\n\x00");
    if (std.mem.startsWith(u8, value, "\xEF\xBB\xBF")) value = value[3..];
    value = std.mem.trim(u8, value, " \t\r\n\x00");
    return value.len > 0;
}

/// keepBad copies b aside as `<path>.bad-<time>`; bytes already kept under
/// any time are not kept again (lastgood.KeepBad).
fn keepBad(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    b: []const u8,
) !void {
    const dir_path = parentDir(path) orelse ".";
    var dir = if (std.fs.path.isAbsolute(dir_path))
        try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true })
    else
        try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    const base = std.fs.path.basename(path);

    // The same bad bytes kept already, under any time, are not kept again.
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.name, base)) continue;
        if (!std.mem.startsWith(u8, entry.name[base.len..], bad_marker)) continue;
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        if (stat.size != b.len) continue;
        const old = dir.readFileAlloc(io, entry.name, allocator, .limited(b.len + 1)) catch continue;
        defer allocator.free(old);
        if (std.mem.eql(u8, old, b)) return;
    }

    var stamp_buffer: [15]u8 = undefined;
    const stamp = utcStamp(&stamp_buffer, io);

    var index: usize = 1;
    while (index < 1000) : (index += 1) {
        const name = if (index == 1)
            try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ base, bad_marker, stamp })
        else
            try std.fmt.allocPrint(allocator, "{s}{s}{s}-{d}", .{ base, bad_marker, stamp, index });
        defer allocator.free(name);

        var file = dir.createFile(io, name, .{
            .exclusive = true,
            .permissions = filePermissions(0o600),
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        var ok = false;
        defer if (!ok) {
            file.close(io);
            dir.deleteFile(io, name) catch {};
        };
        try file.writeStreamingAll(io, b);
        try file.sync(io);
        file.close(io);
        ok = true;
        return;
    }
    return error.NoFreeName;
}

/// utcStamp is Go's `.bad-` time format in UTC: YYYYMMDD-HHMMSS.
fn utcStamp(buffer: *[15]u8, io: std.Io) []const u8 {
    const seconds = std.Io.Timestamp.now(io, .real).toSeconds();
    const days = @divFloor(seconds, 86_400);
    const of_day = seconds - days * 86_400;
    const civil = civilFromDays(days);
    const year: u64 = std.math.cast(u64, civil.year) orelse 0;
    const hour: u64 = @intCast(@divFloor(of_day, 3600));
    const minute: u64 = @intCast(@divFloor(@mod(of_day, 3600), 60));
    const second: u64 = @intCast(@mod(of_day, 60));
    return std.fmt.bufPrint(buffer, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{
        year,
        civil.month,
        civil.day,
        hour,
        minute,
        second,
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

test "atomic write then read back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "providers.json" });
    defer testing.allocator.free(path);

    try writeFileAtomic(testing.io, testing.allocator, path, "{\"a\":1}\n", 0o600);
    const got = try readFileAlloc(testing.io, testing.allocator, path, 1024);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("{\"a\":1}\n", got);

    try writeFileAtomic(testing.io, testing.allocator, path, "{\"a\":2}\n", 0o600);
    const got2 = try readFileAlloc(testing.io, testing.allocator, path, 1024);
    defer testing.allocator.free(got2);
    try testing.expectEqualStrings("{\"a\":2}\n", got2);
}

test "keepEdited keeps the last good generation as .bak" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "settings.json" });
    defer testing.allocator.free(path);
    const bak = try bakPath(testing.allocator, path);
    defer testing.allocator.free(bak);

    try writeFileAtomic(testing.io, testing.allocator, path, "{\"v\":1}", 0o600);
    const outcome = try keepEdited(testing.io, testing.allocator, path, testValid, 0o600);
    try testing.expectEqual(KeepOutcome.kept, outcome);
    const kept = try readFileAlloc(testing.io, testing.allocator, bak, 1024);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("{\"v\":1}", kept);

    // The same bytes are not copied twice.
    try testing.expectEqual(
        KeepOutcome.unchanged,
        try keepEdited(testing.io, testing.allocator, path, testValid, 0o600),
    );
}

test "a file edited outside magpie is never written over" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "providers.json" });
    defer testing.allocator.free(path);

    try writeFileAtomic(testing.io, testing.allocator, path, "{\"broken\":", 0o600);
    try testing.expectError(
        error.Edited,
        keepEdited(testing.io, testing.allocator, path, testValid, 0o600),
    );
    const got = try readFileAlloc(testing.io, testing.allocator, path, 1024);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("{\"broken\":", got);
}

test "an all-zero file is copied aside, not refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "providers.json" });
    defer testing.allocator.free(path);

    const zeroed: [32]u8 = @splat(0);
    try writeFileAtomic(testing.io, testing.allocator, path, &zeroed, 0o600);
    try testing.expectEqual(
        KeepOutcome.set_aside,
        try keepEdited(testing.io, testing.allocator, path, testValid, 0o600),
    );

    var kept: usize = 0;
    var iterable = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer iterable.close(testing.io);
    var it = iterable.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "providers.json.bad-")) kept += 1;
    }
    try testing.expectEqual(@as(usize, 1), kept);

    // Keeping the same bad bytes again finds the copy already there.
    try testing.expectEqual(
        KeepOutcome.set_aside,
        try keepEdited(testing.io, testing.allocator, path, testValid, 0o600),
    );
    kept = 0;
    it = iterable.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "providers.json.bad-")) kept += 1;
    }
    try testing.expectEqual(@as(usize, 1), kept);
}

test "missing file is a first use" {
    const path = ".zig-cache/tmp/fsutil-missing/file.json";
    try testing.expectEqual(
        KeepOutcome.missing,
        try keepEdited(testing.io, testing.allocator, path, testValid, 0o600),
    );
}

fn testValid(b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, b, " \t\r\n"), "{\"v\":1}");
}

test "the UTC stamp has Go's .bad- shape" {
    var buffer: [15]u8 = undefined;
    const stamp = utcStamp(&buffer, testing.io);
    try testing.expectEqual(@as(usize, 15), stamp.len);
    try testing.expectEqual(@as(u8, '-'), stamp[8]);
}
