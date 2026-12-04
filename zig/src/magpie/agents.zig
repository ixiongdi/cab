//! Which agent CLIs are installed here, as the Providers page's rows list
//! them (`agent.DetectedIn` in `internal/agent/agent.go`).
//!
//! The Go original knows about every agent it can wire; this port keeps the
//! detection of the seven this gateway's users are expected to have —
//! Claude Code, Pi, Cursor CLI, Zed, Air in JetBrains IDEs, DeepSeek
//! Harness and WorkBuddy — each looked for where the original looks: its
//! config file or a folder only it made, else its command on PATH. The
//! others are listed not at all (`parity/matrix.md`). Detection reads the
//! environment and the filesystem only; it never starts a process.
//!
//! The list is in `onMachineAll`'s order, which is the order the page
//! shows: `agent.DetectedIn` keeps `All()`'s order.

const std = @import("std");
const builtin = @import("builtin");
const json_doc = @import("json_doc.zig");

/// One detected agent as `providerAgent` names it in the admin providers
/// view: its id, its name and the icon the page draws.
pub const Detected = struct {
    id: []const u8,
    name: []const u8,
    icon: []const u8,
};

/// `providerAgent`s, in `All()`'s order.
pub fn detected(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) ![]Detected {
    const home = try homeDir(allocator, env);
    defer allocator.free(home);

    var out = std.ArrayList(Detected).empty;
    if (home.len == 0) return out.toOwnedSlice(allocator);

    if (try claudeHere(allocator, io, env, home)) {
        try out.append(allocator, .{ .id = "claude", .name = "Claude Code", .icon = "claudecode-color" });
    }
    if (try piHere(allocator, io, env, home)) {
        try out.append(allocator, .{ .id = "pi", .name = "Pi", .icon = "pi" });
    }
    if (try cursorHere(allocator, io, env, home)) {
        try out.append(allocator, .{ .id = "cursor", .name = "Cursor CLI", .icon = "cursor" });
    }
    if (try zedHere(allocator, io, env, home)) {
        try out.append(allocator, .{ .id = "zed", .name = "Zed", .icon = "zed" });
    }
    if (try airIdeHere(allocator, io, env, home)) {
        try out.append(allocator, .{ .id = "air-ide", .name = "Air (JetBrains IDEs)", .icon = "air" });
    }
    if (try dshHere(allocator, io, env, home)) {
        try out.append(allocator, .{ .id = "dsh", .name = "DeepSeek Harness", .icon = "deepseek-color" });
    }
    if (try workbuddyHere(allocator, io, env, home)) {
        try out.append(allocator, .{ .id = "workbuddy", .name = "WorkBuddy", .icon = "workbuddy-color" });
    }
    return out.toOwnedSlice(allocator);
}

// ── the seven ───────────────────────────────────────────────────────────

/// Claude Code: `~/.claude/settings.json`, its folder, or its command.
fn claudeHere(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
) !bool {
    const dir = try std.fs.path.join(allocator, &.{ home, ".claude" });
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "settings.json" });
    defer allocator.free(path);
    if (pathExists(io, path)) return true;
    if (dirHasSign(io, dir, &.{".credentials.json"})) return true;
    return binOnPath(allocator, io, env, "claude");
}

/// Pi: its agent folder (PI_CODING_AGENT_DIR's, else `~/.pi/agent`), where
/// a folder holding only another app's instruction files is no sign of it
/// (`piIn`'s readHere).
fn piHere(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
) !bool {
    const dir = try envDir(allocator, env, "PI_CODING_AGENT_DIR", home) orelse
        try std.fs.path.join(allocator, &.{ home, ".pi", "agent" });
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "settings.json" });
    defer allocator.free(path);
    if (pathExists(io, path)) return true;
    if (dirHasSign(io, dir, &.{ "AGENTS.override.md", "AGENTS.md", "AGENTS.MD", "CLAUDE.md", "CLAUDE.MD" })) return true;
    return binOnPath(allocator, io, env, "pi");
}

/// Cursor CLI: `~/.cursor/cli-config.json` or its command. The folder alone
/// is the Cursor editor's, no sign of the CLI (`dirShared`).
fn cursorHere(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
) !bool {
    const path = try std.fs.path.join(allocator, &.{ home, ".cursor", "cli-config.json" });
    defer allocator.free(path);
    if (pathExists(io, path)) return true;
    return binOnPath(allocator, io, env, "cursor-agent");
}

/// Zed: its settings folder (%APPDATA%\Zed here, MAGPIE_ZED_CONFIG_DIR's
/// when set), or its command.
fn zedHere(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
) !bool {
    const dir = try envDir(allocator, env, "MAGPIE_ZED_CONFIG_DIR", home) orelse blk: {
        if (builtin.os.tag == .windows) {
            const app_data = try appDataDir(allocator, env, home);
            defer allocator.free(app_data);
            break :blk try std.fs.path.join(allocator, &.{ app_data, "Zed" });
        }
        const cfg = try configDir(allocator, env, home);
        defer allocator.free(cfg);
        break :blk try std.fs.path.join(allocator, &.{ cfg, "zed" });
    };
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "settings.json" });
    defer allocator.free(path);
    if (pathExists(io, path)) return true;
    if (dirHasSign(io, dir, &.{})) return true;
    const bin = std.mem.trim(u8, env.get("MAGPIE_ZED_BIN") orelse "zed", " \t\r\n");
    return binOnPath(allocator, io, env, bin);
}

/// Air in JetBrains IDEs: a JetBrains IDE of 2026.2 or later, or magpie's
/// own agent already in `~/.jetbrains/acp.json` (`airIDE`'s detect).
fn airIdeHere(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
) !bool {
    const dir = try std.fs.path.join(allocator, &.{ home, ".jetbrains" });
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "acp.json" });
    defer allocator.free(path);
    if (acpNamesMagpie(allocator, io, home, path)) return true;

    const base = try jetBrainsBase(allocator, env, home);
    defer allocator.free(base);
    var open = std.Io.Dir.openDirAbsolute(io, base, .{ .iterate = true }) catch return false;
    defer open.close(io);
    var it = open.iterate();
    while (it.next(io) catch return false) |entry| {
        if (entry.kind != .directory) continue;
        const version = jetBrainsVersion(entry.name) orelse continue;
        if (version.year > 2026 or (version.year == 2026 and version.number >= 2)) return true;
    }
    return false;
}

/// DeepSeek Harness: its home (DSH_HOME's, else `~/.dsh`), or its command.
fn dshHere(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
) !bool {
    const dir = try envDir(allocator, env, "DSH_HOME", home) orelse
        try std.fs.path.join(allocator, &.{ home, ".dsh" });
    defer allocator.free(dir);
    if (dirHasSign(io, dir, &.{})) return true;
    return binOnPath(allocator, io, env, "dsh");
}

/// WorkBuddy: `models.json` in its folder (WORKBUDDY_CONFIG_DIR's, else
/// `~/.workbuddy`), or anything else the app made there (`workbuddyHere`).
/// It has no command of its own; the app is the install.
fn workbuddyHere(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
) !bool {
    const dir = try envDir(allocator, env, "WORKBUDDY_CONFIG_DIR", home) orelse
        try std.fs.path.join(allocator, &.{ home, ".workbuddy" });
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "models.json" });
    defer allocator.free(path);
    if (pathExists(io, path)) return true;
    return dirHasSign(io, dir, &.{});
}

// ── filesystem and environment ──────────────────────────────────────────

/// One entry of `acp.json` that makes magpie's agent Air's
/// (`airAgent`, "Magpie"): its OPENCODE_CONFIG is the file magpie wrote
/// beside it.
fn acpNamesMagpie(
    allocator: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    path: []const u8,
) bool {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch return false;
    defer allocator.free(data);

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, data, .{
        .allocate = .alloc_always,
    }) catch return false;
    const servers = json_doc.get(&parsed, "agent_servers") orelse return false;
    const mine = json_doc.get(&servers, "Magpie") orelse return false;
    const environment = json_doc.get(&mine, "env") orelse return false;
    const config = json_doc.getString(&environment, "OPENCODE_CONFIG") orelse return false;

    const expected = std.fs.path.join(allocator, &.{ home, ".jetbrains", "magpie-opencode.json" }) catch return false;
    defer allocator.free(expected);
    return samePath(allocator, config, expected);
}

/// Where JetBrains keeps its IDEs' settings, as `jetBrainsIDESince` has it.
fn jetBrainsBase(
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    home: []const u8,
) ![]const u8 {
    switch (builtin.os.tag) {
        .macos => return std.fs.path.join(allocator, &.{ home, "Library", "Application Support", "JetBrains" }),
        .windows => {
            const app_data = try appDataDir(allocator, env, home);
            defer allocator.free(app_data);
            return std.fs.path.join(allocator, &.{ app_data, "JetBrains" });
        },
        else => {
            const cfg = try configDir(allocator, env, home);
            defer allocator.free(cfg);
            return std.fs.path.join(allocator, &.{ cfg, "JetBrains" });
        },
    }
}

/// An IDE's settings folder's version: `^[A-Za-z]+(\d{4})\.(\d+)$`
/// (`jetBrainsVersioned`).
const JetBrainsVersion = struct { year: u32, number: u32 };

fn jetBrainsVersion(name: []const u8) ?JetBrainsVersion {
    var index: usize = 0;
    while (index < name.len and std.ascii.isAlphabetic(name[index])) index += 1;
    if (index == 0) return null;
    if (index + 6 > name.len) return null; // 4 digits, ".", one digit
    var year: u32 = 0;
    for (name[index .. index + 4]) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
        year = year * 10 + (byte - '0');
    }
    if (name[index + 4] != '.') return null;
    var number: u32 = 0;
    for (name[index + 5 ..]) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
        number = number * 10 + (byte - '0');
    }
    return .{ .year = year, .number = number };
}

/// `os.UserHomeDir`: USERPROFILE on Windows (HOMEDRIVE+HOMEPATH when it is
/// unset), HOME elsewhere. Owned, "" when the environment says nothing.
fn homeDir(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (builtin.os.tag == .windows) {
        if (env.get("USERPROFILE")) |value| {
            if (value.len > 0) return allocator.dupe(u8, value);
        }
        const drive = env.get("HOMEDRIVE") orelse "";
        const path = env.get("HOMEPATH") orelse "";
        if (drive.len + path.len > 0) return std.fmt.allocPrint(allocator, "{s}{s}", .{ drive, path });
        return allocator.dupe(u8, "");
    }
    return allocator.dupe(u8, env.get("HOME") orelse "");
}

/// `XDG_CONFIG_HOME`, else `~/.config`.
fn configDir(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, home: []const u8) ![]u8 {
    if (try pinnedDir(allocator, env, "XDG_CONFIG_HOME")) |dir| return dir;
    return std.fs.path.join(allocator, &.{ home, ".config" });
}

/// `APPDATA`, else `~/AppData/Roaming`.
fn appDataDir(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, home: []const u8) ![]u8 {
    if (try pinnedDir(allocator, env, "APPDATA")) |dir| return dir;
    return std.fs.path.join(allocator, &.{ home, "AppData", "Roaming" });
}

/// An environment variable holding an absolute folder, trimmed; null when
/// unset, empty or relative (a relative one is the working directory's,
/// which magpie can't know).
fn pinnedDir(
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    name: []const u8,
) !?[]u8 {
    const raw = std.mem.trim(u8, env.get(name) orelse "", " \t\r\n");
    if (raw.len == 0 or !std.fs.path.isAbsolute(raw)) return null;
    return try allocator.dupe(u8, raw);
}

/// An agent's own folder variable (`homeDir` in the Go original): a whole
/// path, or one starting "~" or "~/", expanded to home. Null when unset,
/// empty or relative.
fn envDir(
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    name: []const u8,
    home: []const u8,
) !?[]u8 {
    var raw = std.mem.trim(u8, env.get(name) orelse "", " \t\r\n");
    if (raw.len == 0) return null;
    if (raw[0] == '~' and (raw.len == 1 or raw[1] == '/' or raw[1] == '\\')) {
        if (raw.len == 1) return try allocator.dupe(u8, home);
        raw = raw[2..];
        return try std.fs.path.join(allocator, &.{ home, raw });
    }
    if (!std.fs.path.isAbsolute(raw)) return null;
    return try allocator.dupe(u8, raw);
}

/// Whether anything is at path (a file or a folder), as `statKind`'s ok.
fn pathExists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn pathIsDir(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

/// `agentDirBut`: a folder an agent itself made. A folder that can't be
/// read counts when it is there as a folder; an empty one counts; one
/// holding only skills, .DS_Store, a folder an agent leaves behind as it
/// runs (`leftover`), or a name `skip` excludes is no sign.
fn dirHasSign(io: std.Io, path: []const u8, skip: []const []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch {
        return pathIsDir(io, path);
    };
    defer dir.close(io);

    var empty = true;
    var it = dir.iterate();
    while (it.next(io) catch return empty) |entry| {
        empty = false;
        if (std.mem.eql(u8, entry.name, "skills") or std.mem.eql(u8, entry.name, ".DS_Store")) continue;
        if (entry.kind == .directory) {
            var lower: [16]u8 = undefined;
            if (entry.name.len <= lower.len) {
                const name = std.ascii.lowerString(lower[0..entry.name.len], entry.name);
                if (isLeftover(name)) continue;
            }
        }
        var skipped = false;
        for (skip) |name| {
            if (std.mem.eql(u8, name, entry.name)) skipped = true;
        }
        if (!skipped) return true;
    }
    return empty;
}

/// The folders an agent writes as it runs and leaves behind uninstalled.
fn isLeftover(name: []const u8) bool {
    const names = [_][]const u8{ "logs", "log", "debug", "diagnostics", "cache" };
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

/// `binsOwn(binAt(...))`: the agent's command on PATH, as a terminal opened
/// now would find it. Windows tries PATHEXT's extensions.
fn binOnPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    name: []const u8,
) !bool {
    if (name.len == 0) return false;
    const path = env.get("PATH") orelse return false;
    var dirs = std.mem.splitScalar(u8, path, if (builtin.os.tag == .windows) ';' else ':');
    while (dirs.next()) |raw| {
        const dir = std.mem.trim(u8, raw, " \t\r\n\"");
        if (dir.len == 0) continue;
        if (builtin.os.tag == .windows) {
            const exts = [_][]const u8{ "", ".exe", ".cmd", ".bat", ".com" };
            for (exts) |ext| {
                const candidate = try std.fmt.allocPrint(allocator, "{s}{s}", .{ name, ext });
                defer allocator.free(candidate);
                const full = try std.fs.path.join(allocator, &.{ dir, candidate });
                defer allocator.free(full);
                if (pathExists(io, full)) return true;
            }
        } else {
            const full = try std.fs.path.join(allocator, &.{ dir, name });
            defer allocator.free(full);
            if (pathExists(io, full)) return true;
        }
    }
    return false;
}

/// `samePath`: whether two paths name the same place, after cleaning.
fn samePath(allocator: std.mem.Allocator, a: []const u8, b: []const u8) bool {
    const left = std.fs.path.resolveAlloc(allocator, &.{a}) catch return std.mem.eql(u8, a, b);
    defer allocator.free(left);
    const right = std.fs.path.resolveAlloc(allocator, &.{b}) catch return std.mem.eql(u8, a, b);
    defer allocator.free(right);
    return std.mem.eql(u8, left, right);
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

fn tempRoot(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    const cwd = try std.process.currentPathAlloc(testing.io, allocator);
    defer allocator.free(cwd);
    return std.fs.path.resolveAlloc(allocator, &.{ cwd, ".zig-cache", "tmp", tmp.sub_path[0..] });
}

test "detection follows the agents' own files, in All() order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    // Claude Code's settings.json, WorkBuddy's models.json, and
    // DeepSeek Harness's folder: enough to detect those three.
    try tmp.dir.createDirPath(testing.io, ".claude");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".claude/settings.json", .data = "{}" });
    try tmp.dir.createDirPath(testing.io, ".workbuddy");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".workbuddy/models.json", .data = "[]" });
    try tmp.dir.createDirPath(testing.io, ".dsh");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".dsh/settings.yaml", .data = "" });

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("USERPROFILE", root);
    try env.put("HOME", root);
    try env.put("PATH", "");

    const found = try detected(testing.allocator, testing.io, &env);
    defer testing.allocator.free(found);
    try testing.expectEqual(@as(usize, 3), found.len);
    try testing.expectEqualStrings("claude", found[0].id);
    try testing.expectEqualStrings("DeepSeek Harness", found[1].name);
    try testing.expectEqualStrings("workbuddy", found[2].id);
}

test "a folder holding only skills is no sign of an agent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempRoot(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    try tmp.dir.createDirPath(testing.io, ".claude/skills");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".claude/skills/skill.md", .data = "" });

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("USERPROFILE", root);
    try env.put("HOME", root);
    try env.put("PATH", "");

    const found = try detected(testing.allocator, testing.io, &env);
    defer testing.allocator.free(found);
    try testing.expectEqual(@as(usize, 0), found.len);
}

test "a JetBrains IDE of 2026.2 detects Air" {
    try testing.expect(jetBrainsVersion("DataGrip2026.2") != null);
    try testing.expect(jetBrainsVersion("IntelliJIdea2026.3") != null);
    try testing.expect(jetBrainsVersion("consentOptions") == null);
    try testing.expect(jetBrainsVersion("GoLand2025.1") != null);

    const older = jetBrainsVersion("GoLand2025.1").?;
    try testing.expect(!(older.year > 2026 or (older.year == 2026 and older.number >= 2)));
    const newer = jetBrainsVersion("DataGrip2026.2").?;
    try testing.expect(newer.year == 2026 and newer.number == 2);
}
