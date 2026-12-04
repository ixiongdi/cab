//! Where magpie keeps its own files — the port of `internal/appdir/appdir.go`.
//!
//! Installed, settings and state live in `$XDG_CONFIG_HOME/magpie` (or
//! `~/.config/magpie`), caches in `$XDG_CACHE_HOME/magpie` (or
//! `~/.cache/magpie`), and logs where the system keeps an app's logs.
//! Portable, when a `data` folder (or a `.portable` file) sits beside the
//! executable, everything goes under `data/`, caches under `data/cache` and
//! logs under `data/logs`.
//!
//! A `data` folder in a folder every app or download shares (the home
//! folder, its Downloads, Desktop and Documents) is taken for magpie's only
//! when it already holds magpie's files and the installed folder doesn't, or
//! with a `.portable` marker: a "data" folder there is as likely another
//! app's or the user's own.
//!
//! The decision is made once, from the executable as it was when magpie
//! started, and kept in the returned `Dirs` for the life of the process.
//!
//! Known difference from the Go original: Windows' moved user folders
//! (Downloads/Desktop/Documents relocated to another drive through the
//! folder's Location tab or OneDrive) need `SHGetKnownFolderPath`, which
//! Zig's std does not wrap; only the home-relative folder names are
//! recognized. Installed mode and portable folders outside those places are
//! unaffected. This is recorded in `parity/matrix.md`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const EnvironMap = std.process.Environ.Map;

pub const data_name = "data";
pub const marker_name = ".portable";

const downloads_folder = "Downloads";
const desktop_folder = "Desktop";
const documents_folder = "Documents";
const folder_names = [_][]const u8{ downloads_folder, desktop_folder, documents_folder };

const magpie_files = [_][]const u8{ "providers.json", "logins.json", "settings.json" };

/// Resolved folders, owned by the caller. `portable` is the data folder when
/// portable and null when installed; `passed` is a data folder beside the
/// executable that holds magpie's files but was not taken for its own (the
/// Go original logs this once).
pub const Dirs = struct {
    allocator: Allocator,
    portable: ?[]u8 = null,
    passed: ?[]u8 = null,
    config: []u8,
    cache: []u8,
    logs: []u8,

    pub fn deinit(self: *Dirs) void {
        if (self.portable) |p| self.allocator.free(p);
        if (self.passed) |p| self.allocator.free(p);
        self.allocator.free(self.config);
        self.allocator.free(self.cache);
        self.allocator.free(self.logs);
        self.* = undefined;
    }
};

pub const HomeError = error{
    /// The home variable is unset or empty.
    HomeUnset,
    /// The home variable is not an absolute path.
    HomeRelative,
};

/// Resolve every folder once. `exe_path` is the running executable (an
/// empty path is treated as the current directory's `magpie` entry, which
/// keeps tests simple); `env` is the process environment.
pub fn resolve(
    allocator: Allocator,
    io: std.Io,
    exe_path: []const u8,
    env: *const EnvironMap,
) !Dirs {
    const exe = try realExe(allocator, io, exe_path);
    defer allocator.free(exe);

    const portable = try portableData(allocator, io, env, exe);
    errdefer if (portable) |p| allocator.free(p);
    const passed = try passedData(allocator, io, env, exe, portable);
    errdefer if (passed) |p| allocator.free(p);

    if (portable) |p| {
        var dirs = Dirs{
            .allocator = allocator,
            .portable = p,
            .passed = passed,
            .config = try allocator.dupe(u8, p),
            .cache = undefined,
            .logs = undefined,
        };
        errdefer allocator.free(dirs.config);
        dirs.cache = try joinClean(allocator, &.{ p, "cache" });
        errdefer allocator.free(dirs.cache);
        dirs.logs = try joinClean(allocator, &.{ p, "logs" });
        return dirs;
    }

    const home_dir = try home(env);
    var dirs = Dirs{
        .allocator = allocator,
        .portable = null,
        .passed = passed,
        .config = if (rootedValue(env, "XDG_CONFIG_HOME")) |x|
            try joinClean(allocator, &.{ x, "magpie" })
        else
            try joinClean(allocator, &.{ home_dir, ".config", "magpie" }),
        .cache = undefined,
        .logs = undefined,
    };
    errdefer allocator.free(dirs.config);
    dirs.cache = if (rootedValue(env, "XDG_CACHE_HOME")) |x|
        try joinClean(allocator, &.{ x, "magpie" })
    else
        try joinClean(allocator, &.{ home_dir, ".cache", "magpie" });
    errdefer allocator.free(dirs.cache);
    dirs.logs = try logsFor(allocator, env, home_dir);
    return dirs;
}

/// Resolve is the data folder of a magpie run from exe, or null when it
/// isn't portable.
fn portableData(
    allocator: Allocator,
    io: std.Io,
    env: *const EnvironMap,
    exe: []const u8,
) !?[]u8 {
    const base = try beside(allocator, env, exe);
    defer allocator.free(base);

    const data = try joinClean(allocator, &.{ base, data_name });
    errdefer allocator.free(data);

    // ".portable" makes it portable whatever is beside magpie, as long as
    // it is not itself a directory.
    const marker = try joinClean(allocator, &.{ base, marker_name });
    defer allocator.free(marker);
    if (statKind(io, marker)) |kind| {
        if (kind != .directory) return data;
    }

    if (statKind(io, data)) |kind| {
        if (kind == .directory and !try shared(allocator, io, env, base, data)) return data;
    }
    allocator.free(data);
    return null;
}

/// Passed is the data folder beside exe that holds magpie's files but that
/// portableData doesn't take for its own, or null.
fn passedData(
    allocator: Allocator,
    io: std.Io,
    env: *const EnvironMap,
    exe: []const u8,
    portable: ?[]const u8,
) !?[]u8 {
    if (portable != null) return null;

    const base = try beside(allocator, env, exe);
    defer allocator.free(base);
    const data = try joinClean(allocator, &.{ base, data_name });
    errdefer allocator.free(data);

    const kind = statKind(io, data) orelse {
        allocator.free(data);
        return null;
    };
    if (kind != .directory or !try hasFiles(io, allocator, data)) {
        allocator.free(data);
        return null;
    }
    return data;
}

/// shared says whether the data folder in dir can't be taken for magpie's:
/// dir is a folder every app or download shares, where a folder named data
/// is as likely another app's or the user's own, and either data holds none
/// of magpie's files or the installed folder holds them too.
fn shared(
    allocator: Allocator,
    io: std.Io,
    env: *const EnvironMap,
    dir: []const u8,
    data: []const u8,
) !bool {
    if (try sharedFolder(allocator, env, dir)) {
        if (!try hasFiles(io, allocator, data)) return true;
        const installed = try installedDir(allocator, env);
        defer if (installed) |p| allocator.free(p);
        return installed != null and try hasFiles(io, allocator, installed.?);
    }
    if (try movedFolder(allocator, io, env, dir)) {
        return !try hasFiles(io, allocator, data);
    }
    return false;
}

/// sharedFolder says whether dir is a folder every app or download shares:
/// /Applications on a Mac, and the home folder, its Downloads, Desktop and
/// Documents everywhere, under home.
fn sharedFolder(allocator: Allocator, env: *const EnvironMap, dir: []const u8) !bool {
    if (builtin.os.tag == .macos) {
        if (try samePath(allocator, dir, "/Applications")) return true;
    }
    const home_dir = home(env) catch return false;
    if (try samePath(allocator, dir, home_dir)) return true;
    for (folder_names) |name| {
        const p = try joinClean(allocator, &.{ home_dir, name });
        defer allocator.free(p);
        if (try samePath(allocator, dir, p)) return true;
    }
    if (builtin.os.tag == .macos) {
        const p = try joinClean(allocator, &.{ home_dir, "Applications" });
        defer allocator.free(p);
        if (try samePath(allocator, dir, p)) return true;
    }
    return false;
}

/// movedFolder says whether dir is where the system keeps the user's
/// Downloads, Desktop or Documents, moved off home or not. On Windows the
/// known-folder lookup is not available (see the module comment), so only
/// the home-relative names are recognized.
fn movedFolder(
    allocator: Allocator,
    io: std.Io,
    env: *const EnvironMap,
    dir: []const u8,
) !bool {
    for (folder_names) |name| {
        const maybe = try userFolderPath(allocator, io, env, name);
        if (maybe) |p| {
            defer allocator.free(p);
            if (try samePath(allocator, dir, p)) return true;
        }
    }
    return false;
}

/// UserFolder is where the system keeps the user's folder kind, which the
/// user or the system may have moved off home\kind. A failed lookup is
/// home\kind; null with no usable home folder.
fn userFolderPath(
    allocator: Allocator,
    io: std.Io,
    env: *const EnvironMap,
    kind: []const u8,
) !?[]u8 {
    const home_dir = home(env) catch return null;
    switch (builtin.os.tag) {
        .macos, .windows => {},
        else => {
            if (try xdgUserDir(allocator, io, env, home_dir, kind)) |p| return p;
        },
    }
    return try joinClean(allocator, &.{ home_dir, kind });
}

/// xdgUserDir is kind's folder from user-dirs.dirs, as xdg-user-dir reads
/// it: a quoted "$HOME/..." or absolute path. A file that can't be read, or
/// has no usable line for it, is null.
fn xdgUserDir(
    allocator: Allocator,
    io: std.Io,
    env: *const EnvironMap,
    home_dir: []const u8,
    kind: []const u8,
) !?[]u8 {
    const variable = if (std.mem.eql(u8, kind, downloads_folder))
        "XDG_DOWNLOAD_DIR"
    else if (std.mem.eql(u8, kind, desktop_folder))
        "XDG_DESKTOP_DIR"
    else if (std.mem.eql(u8, kind, documents_folder))
        "XDG_DOCUMENTS_DIR"
    else
        return null;

    const config_dir = if (rootedValue(env, "XDG_CONFIG_HOME")) |x|
        try joinClean(allocator, &.{x})
    else
        try joinClean(allocator, &.{ home_dir, ".config" });
    defer allocator.free(config_dir);

    const path = try joinClean(allocator, &.{ config_dir, "user-dirs.dirs" });
    defer allocator.free(path);

    const content = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch return null;
    defer allocator.free(content);

    var got: ?[]u8 = null;
    errdefer if (got) |p| allocator.free(p);

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const key = std.mem.trim(u8, trimmed[0..eq], " \t");
        if (!std.mem.eql(u8, key, variable)) continue;
        const value = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
        // the last one wins, as the shell sourcing it has it
        if (try xdgValue(allocator, home_dir, value)) |p| {
            if (got) |old| allocator.free(old);
            got = p;
        }
    }
    return got;
}

/// xdgValue is a user-dirs.dirs value as a path: "$HOME/x" under home,
/// "/x" as it is, with a backslash keeping the character after it. Anything
/// else is null, as the spec allows only these two.
fn xdgValue(allocator: Allocator, home_dir: []const u8, value: []const u8) !?[]u8 {
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') return null;

    const buffer = try allocator.alloc(u8, value.len - 2);
    defer allocator.free(buffer);
    var length: usize = 0;
    var index: usize = 1;
    while (index < value.len - 1) : (index += 1) {
        if (value[index] == '\\' and index + 1 < value.len - 1) index += 1;
        buffer[length] = value[index];
        length += 1;
    }
    const text = buffer[0..length];

    if (std.mem.eql(u8, text, "$HOME")) return try allocator.dupe(u8, home_dir);
    if (std.mem.startsWith(u8, text, "$HOME/")) {
        return try joinClean(allocator, &.{ home_dir, text["$HOME/".len..] });
    }
    if (std.mem.startsWith(u8, text, "/")) return try joinClean(allocator, &.{text});
    return null;
}

/// hasFiles says whether dir holds magpie's own files.
fn hasFiles(io: std.Io, allocator: Allocator, dir: []const u8) !bool {
    for (magpie_files) |name| {
        const path = try joinClean(allocator, &.{ dir, name });
        defer allocator.free(path);
        if (statKind(io, path)) |kind| {
            if (kind != .directory) return true;
        }
    }
    return false;
}

/// installed is the folder an installed magpie keeps its files in, or null
/// with no home folder.
fn installedDir(allocator: Allocator, env: *const EnvironMap) !?[]u8 {
    if (rootedValue(env, "XDG_CONFIG_HOME")) |x| {
        return try joinClean(allocator, &.{ x, "magpie" });
    }
    const home_dir = home(env) catch return null;
    return try joinClean(allocator, &.{ home_dir, ".config", "magpie" });
}

/// Beside is the folder a portable magpie run from exe keeps its data folder
/// in: the executable's own, the one holding the .app on a Mac, the one
/// holding the .AppImage on Linux.
fn beside(allocator: Allocator, env: *const EnvironMap, exe: []const u8) ![]u8 {
    if (builtin.os.tag == .linux) {
        if (env.get("APPIMAGE")) |image| {
            if (image.len > 0) {
                if (env.get("APPDIR")) |app_dir| {
                    if (try within(allocator, exe, app_dir)) return dirNameDup(allocator, image);
                }
            }
        }
    }
    const dir = std.fs.path.dirname(exe) orelse ".";
    if (macAppDir(dir)) |app| return dirNameDup(allocator, app);
    return allocator.dupe(u8, dir);
}

/// macAppDir is the folder holding the .app bundle dir sits in
/// (.../Magpie.app/Contents/MacOS), or null.
fn macAppDir(dir: []const u8) ?[]const u8 {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(dir), "MacOS")) return null;
    const contents = std.fs.path.dirname(dir) orelse return null;
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(contents), "Contents")) return null;
    const app = std.fs.path.dirname(contents) orelse return null;
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(app), ".app")) return null;
    return std.fs.path.dirname(app);
}

/// within says whether path lies in the absolute folder dir.
fn within(allocator: Allocator, path: []const u8, dir: []const u8) !bool {
    if (!std.fs.path.isAbsolute(dir)) return false;
    const resolved_path = try joinClean(allocator, &.{path});
    defer allocator.free(resolved_path);
    const resolved_dir = try joinClean(allocator, &.{dir});
    defer allocator.free(resolved_dir);

    if (eqlPath(resolved_path, resolved_dir)) return true;
    if (resolved_dir.len >= resolved_path.len) return false;
    if (!std.mem.startsWith(u8, resolved_path[0..resolved_dir.len], resolved_dir)) return false;
    return std.fs.path.isSep(resolved_path[resolved_dir.len]);
}

fn dirNameDup(allocator: Allocator, path: []const u8) ![]u8 {
    const dir = std.fs.path.dirname(path) orelse ".";
    return allocator.dupe(u8, dir);
}

/// Logs is the folder the executable writes its log in: %LOCALAPPDATA%\
/// magpie\logs on Windows, ~/Library/Logs/magpie on a Mac and
/// $XDG_STATE_HOME/magpie (~/.local/state/magpie) elsewhere.
fn logsFor(allocator: Allocator, env: *const EnvironMap, home_dir: []const u8) ![]u8 {
    switch (builtin.os.tag) {
        .windows => {
            if (rootedValue(env, "LOCALAPPDATA")) |local| {
                return joinClean(allocator, &.{ local, "magpie", "logs" });
            }
            return joinClean(allocator, &.{ home_dir, "AppData", "Local", "magpie", "logs" });
        },
        .macos => return joinClean(allocator, &.{ home_dir, "Library", "Logs", "magpie" }),
        else => {
            if (rootedValue(env, "XDG_STATE_HOME")) |x| {
                return joinClean(allocator, &.{ x, "magpie" });
            }
            return joinClean(allocator, &.{ home_dir, ".local", "state", "magpie" });
        },
    }
}

/// Home is the user's home folder; the Windows variable is USERPROFILE, as
/// Go's os.UserHomeDir reads it.
fn home(env: *const EnvironMap) HomeError![]const u8 {
    const variable = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    const value = env.get(variable) orelse return error.HomeUnset;
    if (value.len == 0) return error.HomeUnset;
    if (!rooted(value)) return error.HomeRelative;
    return value;
}

/// rooted says whether p names the same place whatever the working folder
/// is: absolute, or on Windows rooted on the current drive, as \Users\x is.
fn rooted(path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) return true;
    if (builtin.os.tag == .windows) {
        return path.len > 0 and (path[0] == '\\' or path[0] == '/');
    }
    return false;
}

fn rootedValue(env: *const EnvironMap, name: []const u8) ?[]const u8 {
    const value = env.get(name) orelse return null;
    if (!rooted(value)) return null;
    return value;
}

pub fn samePath(allocator: Allocator, a: []const u8, b: []const u8) !bool {
    const resolved_a = try joinClean(allocator, &.{a});
    defer allocator.free(resolved_a);
    const resolved_b = try joinClean(allocator, &.{b});
    defer allocator.free(resolved_b);
    return eqlPath(resolved_a, resolved_b);
}

/// eqlPath is strings.EqualFold(filepath.Clean(a), filepath.Clean(b)) in the
/// Go original: case-insensitive on every platform (the Go code does not
/// switch on GOOS here).
fn eqlPath(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn joinClean(allocator: Allocator, parts: []const []const u8) ![]u8 {
    return std.fs.path.resolveAlloc(allocator, parts);
}

/// realExe is the executable with links followed, best effort as Go's
/// EvalSymlinks (a failure keeps the path as given).
fn realExe(allocator: Allocator, io: std.Io, path: []const u8) ![]u8 {
    const absolute_path = try absolute(allocator, io, path);
    errdefer allocator.free(absolute_path);

    const real = std.Io.Dir.cwd().realPathFileAlloc(io, absolute_path, allocator) catch {
        return absolute_path;
    };
    defer allocator.free(real);

    const out = try stripExtended(allocator, real);
    allocator.free(absolute_path);
    return out;
}

fn absolute(allocator: Allocator, io: std.Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return joinClean(allocator, &.{path});
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    return joinClean(allocator, &.{ cwd, path });
}

/// stripExtended removes the `\\?\` prefix Windows canonical paths carry,
/// and turns `\\?\UNC\server\share` back into `\\server\share`, so paths
/// compare with the ones built from the environment.
fn stripExtended(allocator: Allocator, path: []const u8) ![]u8 {
    if (builtin.os.tag == .windows) {
        if (std.mem.startsWith(u8, path, "\\\\?\\UNC\\")) {
            return std.mem.concat(allocator, u8, &.{ "\\\\", path["\\\\?\\UNC\\".len..] });
        }
        if (std.mem.startsWith(u8, path, "\\\\?\\")) {
            return allocator.dupe(u8, path["\\\\?\\".len..]);
        }
    }
    return allocator.dupe(u8, path);
}

fn statKind(io: std.Io, path: []const u8) ?std.Io.File.Kind {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return stat.kind;
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn tempRoot(allocator: Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    const cwd = try std.process.currentPathAlloc(testing.io, allocator);
    defer allocator.free(cwd);
    return std.fs.path.resolveAlloc(allocator, &.{ cwd, ".zig-cache", "tmp", tmp.sub_path[0..] });
}

fn testEnv(allocator: Allocator, home_dir: []const u8) !EnvironMap {
    var env = EnvironMap.init(allocator);
    errdefer env.deinit();
    // The Windows variable is USERPROFILE, the others HOME; set both so a
    // test means the same thing on every host.
    try env.put("USERPROFILE", home_dir);
    try env.put("HOME", home_dir);
    return env;
}

fn expectSame(actual: []const u8, expected: []const u8) !void {
    try testing.expect(samePath(testing.allocator, actual, expected) catch unreachable);
}

test "portable marker puts everything under data" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    try tmp.dir.createDirPath(testing.io, "bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/.portable", .data = "" });
    var env = try testEnv(testing.allocator, root);
    defer env.deinit();

    const exe = try std.fs.path.join(testing.allocator, &.{ root, "bin", "magpie.exe" });
    defer testing.allocator.free(exe);

    var dirs = try resolve(testing.allocator, testing.io, exe, &env);
    defer dirs.deinit();

    const base = try std.fs.path.join(testing.allocator, &.{ root, "bin" });
    defer testing.allocator.free(base);
    const data = try std.fs.path.join(testing.allocator, &.{ base, "data" });
    defer testing.allocator.free(data);
    const cache = try std.fs.path.join(testing.allocator, &.{ data, "cache" });
    defer testing.allocator.free(cache);
    const logs = try std.fs.path.join(testing.allocator, &.{ data, "logs" });
    defer testing.allocator.free(logs);

    try testing.expect(dirs.portable != null);
    try expectSame(dirs.portable.?, data);
    try expectSame(dirs.config, data);
    try expectSame(dirs.cache, cache);
    try expectSame(dirs.logs, logs);
    try testing.expect(dirs.passed == null);
}

test "data folder with magpie files outside shared folders is portable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    try tmp.dir.createDirPath(testing.io, "app/data");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app/data/providers.json", .data = "{}" });
    var env = try testEnv(testing.allocator, root);
    defer env.deinit();

    const exe = try std.fs.path.join(testing.allocator, &.{ root, "app", "magpie.exe" });
    defer testing.allocator.free(exe);

    var dirs = try resolve(testing.allocator, testing.io, exe, &env);
    defer dirs.deinit();

    const data = try std.fs.path.join(testing.allocator, &.{ root, "app", "data" });
    defer testing.allocator.free(data);
    try testing.expect(dirs.portable != null);
    try expectSame(dirs.config, data);
}

test "empty data folder in a shared folder is not portable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    // The executable sits in the fake home folder; its data folder holds
    // none of magpie's files, so it belongs to someone else.
    try tmp.dir.createDirPath(testing.io, "data");
    var env = try testEnv(testing.allocator, root);
    defer env.deinit();

    const exe = try std.fs.path.join(testing.allocator, &.{ root, "magpie.exe" });
    defer testing.allocator.free(exe);

    var dirs = try resolve(testing.allocator, testing.io, exe, &env);
    defer dirs.deinit();

    const config = try std.fs.path.join(testing.allocator, &.{ root, ".config", "magpie" });
    defer testing.allocator.free(config);
    const cache = try std.fs.path.join(testing.allocator, &.{ root, ".cache", "magpie" });
    defer testing.allocator.free(cache);

    try testing.expect(dirs.portable == null);
    try expectSame(dirs.config, config);
    try expectSame(dirs.cache, cache);
    try testing.expect(dirs.passed == null);
}

test "data folder holding magpie files in home stays portable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    try tmp.dir.createDirPath(testing.io, "data");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data/settings.json", .data = "{}" });
    var env = try testEnv(testing.allocator, root);
    defer env.deinit();

    const exe = try std.fs.path.join(testing.allocator, &.{ root, "magpie.exe" });
    defer testing.allocator.free(exe);

    var dirs = try resolve(testing.allocator, testing.io, exe, &env);
    defer dirs.deinit();

    const data = try std.fs.path.join(testing.allocator, &.{ root, "data" });
    defer testing.allocator.free(data);
    try testing.expect(dirs.portable != null);
    try expectSame(dirs.config, data);
}

test "data folder in home passed over when installed folder has files too" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    try tmp.dir.createDirPath(testing.io, "data");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data/providers.json", .data = "{}" });
    try tmp.dir.createDirPath(testing.io, ".config/magpie");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".config/magpie/settings.json", .data = "{}" });
    var env = try testEnv(testing.allocator, root);
    defer env.deinit();

    const exe = try std.fs.path.join(testing.allocator, &.{ root, "magpie.exe" });
    defer testing.allocator.free(exe);

    var dirs = try resolve(testing.allocator, testing.io, exe, &env);
    defer dirs.deinit();

    const data = try std.fs.path.join(testing.allocator, &.{ root, "data" });
    defer testing.allocator.free(data);
    const config = try std.fs.path.join(testing.allocator, &.{ root, ".config", "magpie" });
    defer testing.allocator.free(config);

    try testing.expect(dirs.portable == null);
    try testing.expect(dirs.passed != null);
    try expectSame(dirs.passed.?, data);
    try expectSame(dirs.config, config);
}

test "XDG folders override the home defaults" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    const xdg_config = try std.fs.path.join(testing.allocator, &.{ root, "xdg-config" });
    defer testing.allocator.free(xdg_config);
    const xdg_cache = try std.fs.path.join(testing.allocator, &.{ root, "xdg-cache" });
    defer testing.allocator.free(xdg_cache);
    const xdg_state = try std.fs.path.join(testing.allocator, &.{ root, "xdg-state" });
    defer testing.allocator.free(xdg_state);

    var env = try testEnv(testing.allocator, root);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", xdg_config);
    try env.put("XDG_CACHE_HOME", xdg_cache);
    try env.put("XDG_STATE_HOME", xdg_state);

    const exe = try std.fs.path.join(testing.allocator, &.{ root, "magpie.exe" });
    defer testing.allocator.free(exe);

    var dirs = try resolve(testing.allocator, testing.io, exe, &env);
    defer dirs.deinit();

    const config = try std.fs.path.join(testing.allocator, &.{ xdg_config, "magpie" });
    defer testing.allocator.free(config);
    const cache = try std.fs.path.join(testing.allocator, &.{ xdg_cache, "magpie" });
    defer testing.allocator.free(cache);
    try expectSame(dirs.config, config);
    try expectSame(dirs.cache, cache);

    switch (builtin.os.tag) {
        .windows => {
            const local = try std.fs.path.join(testing.allocator, &.{ root, "AppData", "Local", "magpie", "logs" });
            defer testing.allocator.free(local);
            try expectSame(dirs.logs, local);
        },
        .macos => {
            const logs = try std.fs.path.join(testing.allocator, &.{ root, "Library", "Logs", "magpie" });
            defer testing.allocator.free(logs);
            try expectSame(dirs.logs, logs);
        },
        else => {
            try expectSame(dirs.logs, xdg_state);
        },
    }
}

test "relative XDG values are ignored" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    var env = try testEnv(testing.allocator, root);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", "relative/config");
    try env.put("XDG_CACHE_HOME", "relative/cache");

    const exe = try std.fs.path.join(testing.allocator, &.{ root, "magpie.exe" });
    defer testing.allocator.free(exe);

    var dirs = try resolve(testing.allocator, testing.io, exe, &env);
    defer dirs.deinit();

    const config = try std.fs.path.join(testing.allocator, &.{ root, ".config", "magpie" });
    defer testing.allocator.free(config);
    const cache = try std.fs.path.join(testing.allocator, &.{ root, ".cache", "magpie" });
    defer testing.allocator.free(cache);
    try expectSame(dirs.config, config);
    try expectSame(dirs.cache, cache);
}

test "missing home is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    var env = EnvironMap.init(testing.allocator);
    defer env.deinit();

    const exe = try std.fs.path.join(testing.allocator, &.{ root, "magpie.exe" });
    defer testing.allocator.free(exe);

    try testing.expectError(error.HomeUnset, resolve(testing.allocator, testing.io, exe, &env));
}

test "relative home is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    var env = try testEnv(testing.allocator, "relative/home");
    defer env.deinit();

    const exe = try std.fs.path.join(testing.allocator, &.{ root, "magpie.exe" });
    defer testing.allocator.free(exe);

    try testing.expectError(error.HomeRelative, resolve(testing.allocator, testing.io, exe, &env));
}
