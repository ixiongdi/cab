//! cabz — pure-Zig Magpie-compatible gateway.
//!
//! Usage:
//!   cabz [serve] [--data-dir PATH]
//!   cabz gateway-key list [--data-dir PATH]
//!   cabz --cab [--config PATH] [--host ADDR] [--port N] [--ui-dir PATH]
//!   cabz --help | --version
//!
//! Without a command it serves the gateway from `~/.config/magpie` (or the
//! portable `data/` folder) on 127.0.0.1:3425, as Magpie does. `--cab` keeps
//! the CAB-native gateway (`~/.cabz/config.json`, port 3125) for the CAB
//! repository's own development.

const std = @import("std");
const config_mod = @import("config.zig");
const config_store_mod = @import("config_store.zig");
const gateway_mod = @import("gateway.zig");
const appdir = @import("magpie/appdir.zig");
const caller_keys = @import("magpie/caller_keys.zig");
const serve_mod = @import("magpie/serve.zig");
const magpie_config = @import("magpie_config.zig");
const server_mod = @import("server.zig");
const store_mod = @import("store.zig");

const version = server_mod.version;

const example_config =
    \\{
    \\  "host": "127.0.0.1",
    \\  "port": 3125,
    \\  "gateway_key": "",
    \\  "log_dir": "",
    \\  "log_retention_days": 30,
    \\  "max_attempts": 3,
    \\  "fallback_cooldown_seconds": 60,
    \\  "providers": [
    \\    {
    \\      "id": "anthropic",
    \\      "kind": "anthropic",
    \\      "base_url": "https://api.anthropic.com",
    \\      "api_key": "REPLACE_ME",
    \\      "auth": "auto",
    \\      "models": ["claude-sonnet-4-5"]
    \\    }
    \\  ],
    \\  "routes": [
    \\    { "name": "auto", "provider": "anthropic", "model": "claude-sonnet-4-5" }
    \\  ]
    \\}
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;
    const arena = init.arena.allocator();

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.next(); // executable

    var config_path: ?[]const u8 = null;
    var magpie_path: ?[]const u8 = null;
    var data_dir: ?[]const u8 = null;
    var command: ?[]const u8 = null;
    var subcommand: ?[]const u8 = null;
    var ui_dir_override: ?[]const u8 = null;
    var host_override: ?[]const u8 = null;
    var port_override: ?u16 = null;
    var do_init = false;
    var cab_flag = false;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try printHelp(io);
            return;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            try std.Io.File.stdout().writeStreamingAll(io, "cabz " ++ version ++ " (magpie " ++ serve_mod.version ++ ")\n");
            return;
        } else if (std.mem.eql(u8, arg, "--cab")) {
            cab_flag = true;
        } else if (std.mem.eql(u8, arg, "--init")) {
            do_init = true;
        } else if (std.mem.eql(u8, arg, "--config")) {
            config_path = args.next() orelse return usageError("--config requires a path");
        } else if (std.mem.eql(u8, arg, "--ui-dir")) {
            ui_dir_override = args.next() orelse return usageError("--ui-dir requires a path");
        } else if (std.mem.eql(u8, arg, "--magpie")) {
            magpie_path = args.next() orelse return usageError("--magpie requires a providers.json path or a data folder");
        } else if (std.mem.eql(u8, arg, "--data-dir")) {
            data_dir = args.next() orelse return usageError("--data-dir requires a path");
        } else if (std.mem.eql(u8, arg, "--host")) {
            host_override = args.next() orelse return usageError("--host requires an address");
        } else if (std.mem.eql(u8, arg, "--port")) {
            const value = args.next() orelse return usageError("--port requires a number");
            port_override = std.fmt.parseInt(u16, value, 10) catch
                return usageError("--port must be an integer between 1 and 65535");
        } else if (arg.len > 0 and arg[0] != '-') {
            if (command == null) {
                command = arg;
            } else if (subcommand == null) {
                subcommand = arg;
            } else {
                return usageError("only one command and one subcommand may be given");
            }
        } else {
            return usageError("unknown argument");
        }
    }

    // --config/--host/--port/--ui-dir/--init keep their CAB-native meaning;
    // --data-dir belongs to the Magpie drop-in mode only.
    const legacy_mode = cab_flag or do_init or config_path != null or
        host_override != null or port_override != null or ui_dir_override != null;
    if (legacy_mode and data_dir != null) {
        return usageError("--data-dir is for the Magpie mode; --config selects the CAB-native mode");
    }
    if (!legacy_mode and (host_override != null or port_override != null)) {
        return usageError("use MAGPIE_ADDR to choose the Magpie gateway's address");
    }

    if (legacy_mode) {
        try runCab(init, arena, allocator, io, config_path, magpie_path, ui_dir_override, host_override, port_override, do_init, command);
        return;
    }

    try runMagpie(init, arena, allocator, io, data_dir, magpie_path, command, subcommand);
}

/// The Magpie drop-in mode: the default. The config folder is
/// `--data-dir`, the folder `--magpie` names (a providers.json or its
/// folder), or appdir's choice (`data/` when portable, `~/.config/magpie`).
fn runMagpie(
    init: std.process.Init,
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    io: std.Io,
    data_dir: ?[]const u8,
    magpie_path: ?[]const u8,
    command: ?[]const u8,
    subcommand: ?[]const u8,
) !void {
    var config_dir: []const u8 = undefined;
    if (data_dir) |dir| {
        config_dir = dir;
    } else if (magpie_path) |path| {
        config_dir = if (std.mem.endsWith(u8, path, ".json"))
            (std.fs.path.dirname(path) orelse ".")
        else
            path;
    } else {
        const exe_path = try std.process.executablePathAlloc(io, arena);
        const dirs = try appdir.resolve(arena, io, exe_path, init.environ_map);
        config_dir = dirs.config;
    }

    const name = command orelse "serve";
    if (std.mem.eql(u8, name, "serve")) {
        if (subcommand != null) return usageError("serve takes no arguments");
        serve_mod.run(io, allocator, .{
            .config_dir = config_dir,
            .env = init.environ_map,
            .serves = command orelse "app",
        }) catch |err| {
            std.log.err("gateway stopped: {t}", .{err});
            std.process.exit(1);
        };
        return;
    }

    if (std.mem.eql(u8, name, "gateway-key")) {
        const sub = subcommand orelse return usageError("gateway-key needs a subcommand: list");
        if (!std.mem.eql(u8, sub, "list")) {
            const label = try std.fmt.allocPrint(arena, "gateway-key {s}", .{sub});
            return notPorted(label, "M6", arena);
        }
        try printGatewayKeys(io, allocator, config_dir);
        return;
    }

    // The Magpie CLI's list/table output depends on catalog and agent
    // resolution (M4–M6). Answering with a made-up table would be a silent
    // approximation, so name the milestone instead.
    const later = [_][]const u8{ "providers", "provider", "keys", "models", "groups", "group", "usage" };
    for (later) |known| {
        if (std.mem.eql(u8, name, known)) return notPorted(name, "M4/M5/M6", arena);
    }

    return usageError("unknown command; use serve, gateway-key, or --help");
}

/// `gateway-key list`: the keys' ids, names and scopes, never a secret.
/// The oracle renders a table; plain tab-separated columns are this
/// milestone's provisional shape (zig/parity/matrix.md says so).
fn printGatewayKeys(io: std.Io, allocator: std.mem.Allocator, config_dir: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ config_dir, caller_keys.file_name });
    defer allocator.free(path);

    var store = caller_keys.load(allocator, io, path) catch |err| {
        std.log.err("cannot read {s}: {t}", .{ path, err });
        std.process.exit(1);
    };
    defer store.deinit();

    const stdout = std.Io.File.stdout();
    for (store.items()) |*item| {
        if (item.* != .object) continue;
        const key: caller_keys.Key = .{ .value = item };
        const admin = key.adminLevel();
        const line = try std.fmt.allocPrint(allocator, "{s}\t{s}\t{s}\t{s}\n", .{
            key.id(),
            key.name(),
            if (admin.len > 0) admin else "none",
            if (key.off()) "off" else "on",
        });
        defer allocator.free(line);
        try stdout.writeStreamingAll(io, line);
    }
}

fn notPorted(name: []const u8, milestone: []const u8, arena: std.mem.Allocator) error{InvalidArguments} {
    const message = std.fmt.allocPrint(
        arena,
        "the {s} command is not ported yet ({s}); see zig/MIGRATION.md and zig/parity/matrix.md",
        .{ name, milestone },
    ) catch "command not ported yet";
    std.log.err("{s}", .{message});
    std.process.exit(1);
}

/// The CAB-native mode (`--cab` and the flags that imply it): the old
/// `~/.cabz/config.json` gateway with routes, used by the CAB repository's
/// own development. It is not Magpie-compatible.
fn runCab(
    init: std.process.Init,
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    io: std.Io,
    config_path: ?[]const u8,
    magpie_path: ?[]const u8,
    ui_dir_override: ?[]const u8,
    host_override: ?[]const u8,
    port_override: ?u16,
    do_init: bool,
    command: ?[]const u8,
) !void {
    const path = config_path orelse try defaultConfigPath(arena, init);

    if (do_init) {
        try writeExampleConfig(io, path);
        std.log.info("wrote {s}", .{path});
        return;
    }

    var config_storage: config_mod.Config = undefined;
    var parsed_config: ?std.json.Parsed(config_mod.Config) = null;
    defer if (parsed_config) |*parsed| parsed.deinit();

    if (magpie_path) |magpie_file_path| {
        const file = magpie_config.load(arena, io, magpie_file_path) catch |err| {
            std.log.err("cannot load Magpie providers {s}: {t}", .{ magpie_file_path, err });
            std.process.exit(1);
        };
        config_storage = magpie_config.toConfig(arena, file) catch |err| {
            std.log.err("cannot map Magpie providers {s}: {t}", .{ magpie_file_path, err });
            std.process.exit(1);
        };
        std.log.info("loaded Magpie config {s}: {d} providers, {d} groups", .{
            magpie_file_path,
            config_storage.providers.len,
            config_storage.groups.len,
        });
    } else {
        parsed_config = config_mod.load(allocator, io, path) catch |err| {
            std.log.err("cannot load config {s}: {t}", .{ path, err });
            std.log.err("create one with: cabz --cab --init --config {s}", .{path});
            std.process.exit(1);
        };
        config_storage = parsed_config.?.value;
    }
    const config = &config_storage;

    var config_store = config_store_mod.Store.init(
        io,
        allocator,
        if (magpie_path == null) path else "",
        config,
        magpie_path == null,
    );

    if (host_override) |host| config.host = host;
    if (port_override) |port| config.port = port;
    if (ui_dir_override) |dir| config.ui_dir = dir;

    if (command) |name| {
        try printCommand(io, allocator, name, config);
        return;
    }

    const log_dir = if (config.log_dir.len > 0)
        config.log_dir
    else
        try defaultLogDir(arena, init);

    const log_dir_handle = try std.Io.Dir.cwd().createDirPathOpen(io, log_dir, .{
        .open_options = .{ .iterate = true },
    });
    defer log_dir_handle.close(io);

    const store = try store_mod.Store.open(io, allocator, log_dir_handle, config.log_retention_days);
    defer store.deinit();

    var client: std.http.Client = .{
        .allocator = allocator,
        .io = io,
    };
    defer client.deinit();
    std.http.Client.initDefaultProxies(&client, arena, init.environ_map) catch |err| {
        std.log.warn("proxy environment ignored: {t}", .{err});
    };

    const affinity_path = if (config.affinity_file.len > 0)
        config.affinity_file
    else
        try defaultAffinityPath(arena, init);

    var server = server_mod.Server{
        .io = io,
        .allocator = allocator,
        .config = config,
        .gateway = gateway_mod.Gateway.init(allocator, io, &config_store, &client, affinity_path),
        .store = store,
        .config_store = &config_store,
    };
    try server.run();
}

fn printCommand(
    io: std.Io,
    allocator: std.mem.Allocator,
    name: []const u8,
    config: *const config_mod.Config,
) !void {
    const stdout = std.Io.File.stdout();
    if (std.mem.eql(u8, name, "providers")) {
        for (config.providers) |provider| {
            const line = try std.fmt.allocPrint(allocator, "{s} {s} {s} {s} models={d}", .{
                provider.id,
                if (provider.name.len > 0) provider.name else provider.id,
                @tagName(provider.kind),
                if (provider.enabled) "on" else "off",
                provider.models.len,
            });
            defer allocator.free(line);
            try stdout.writeStreamingAll(io, line);
            try stdout.writeStreamingAll(io, "\n");
        }
        return;
    }
    if (std.mem.eql(u8, name, "groups")) {
        for (config.groups) |group| {
            const line = try std.fmt.allocPrint(allocator, "{s} {s} {s} members={d}", .{
                group.id,
                if (group.name.len > 0) group.name else group.id,
                @tagName(group.strategy),
                group.members.len,
            });
            defer allocator.free(line);
            try stdout.writeStreamingAll(io, line);
            try stdout.writeStreamingAll(io, "\n");
        }
        return;
    }
    if (std.mem.eql(u8, name, "routes")) {
        for (config.routes) |route| {
            const target = if (route.group.len > 0)
                try std.fmt.allocPrint(allocator, "group/{s}", .{route.group})
            else
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ route.provider, route.model });
            defer allocator.free(target);
            const line = try std.fmt.allocPrint(allocator, "{s} {s}", .{ route.name, target });
            defer allocator.free(line);
            try stdout.writeStreamingAll(io, line);
            try stdout.writeStreamingAll(io, "\n");
        }
        return;
    }
    if (std.mem.eql(u8, name, "gateway")) {
        const line = try std.fmt.allocPrint(
            allocator,
            "http://{s}:{d} version={s} providers={d} groups={d} routes={d}",
            .{ config.host, config.port, version, config.providers.len, config.groups.len, config.routes.len },
        );
        defer allocator.free(line);
        try stdout.writeStreamingAll(io, line);
        try stdout.writeStreamingAll(io, "\n");
        return;
    }
    return usageError("unknown command; use providers, groups, routes, or gateway");
}

fn defaultConfigPath(arena: std.mem.Allocator, init: std.process.Init) ![]const u8 {
    const home = init.environ_map.get("USERPROFILE") orelse
        init.environ_map.get("HOME") orelse ".";
    return std.fmt.allocPrint(arena, "{s}/.cabz/config.json", .{home});
}

fn defaultAffinityPath(arena: std.mem.Allocator, init: std.process.Init) ![]const u8 {
    const home = init.environ_map.get("USERPROFILE") orelse
        init.environ_map.get("HOME") orelse ".";
    return std.fmt.allocPrint(arena, "{s}/.cabz/affinity.json", .{home});
}

fn defaultLogDir(arena: std.mem.Allocator, init: std.process.Init) ![]const u8 {
    const home = init.environ_map.get("USERPROFILE") orelse
        init.environ_map.get("HOME") orelse ".";
    return std.fmt.allocPrint(arena, "{s}/.cabz/logs", .{home});
}

fn writeExampleConfig(io: std.Io, path: []const u8) !void {
    const dir_path = std.fs.path.dirname(path) orelse ".";
    try std.Io.Dir.cwd().createDirPath(io, dir_path);

    var file = try std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, example_config);
}

fn printHelp(io: std.Io) !void {
    try std.Io.File.stdout().writeStreamingAll(io,
        \\cabz — pure-Zig, Magpie-compatible gateway
        \\
        \\Usage:
        \\  cabz [serve] [--data-dir PATH]
        \\  cabz gateway-key list [--data-dir PATH]
        \\  cabz --cab [--config PATH] [--host ADDR] [--port N] [--ui-dir PATH]
        \\  cabz --cab --init [--config PATH]
        \\  cabz --version
        \\
        \\Magpie mode (default):
        \\  Reads providers.json, settings.json and caller-keys.json from
        \\  ~/.config/magpie (or the portable data/ folder), listens on
        \\  MAGPIE_ADDR or settings' port (default 127.0.0.1:3425), and serves
        \\  /v1/messages, /v1/chat/completions, /v1/responses, /v1/models,
        \\  /api/* and the read-only /v1/magpie/admin/ endpoints.
        \\
        \\Options:
        \\  --data-dir PATH  Data folder for Magpie mode (tests, portable use)
        \\  --magpie PATH    providers.json (or its folder) for Magpie mode
        \\  --cab            CAB-native mode instead of Magpie mode
        \\  --config PATH    CAB mode: config file (default: ~/.cabz/config.json)
        \\  --host ADDR      CAB mode: bind address (default 127.0.0.1)
        \\  --port N         CAB mode: bind port (default 3125)
        \\  --ui-dir PATH    CAB mode: static UI directory (e.g. web/dist)
        \\  --init           CAB mode: write an example config and exit
        \\  -h, --help       Show this help
        \\  -V, --version    Show version
        \\
        \\Not yet ported from Magpie (answers 501 or exits non-zero, never a
        \\silent approximation): routing groups, the usage ledger, the admin
        \\API's writes, the Ollama chat API, Gemini, and the CLI listings.
        \\See zig/MIGRATION.md and zig/parity/matrix.md.
        \\
    );
}

fn usageError(message: []const u8) error{InvalidArguments} {
    std.log.err("{s}; see cabz --help", .{message});
    std.process.exit(2);
}

test {
    _ = @import("config.zig");
    _ = @import("config_store.zig");
    _ = @import("health.zig");
    _ = @import("key_health.zig");
    _ = @import("magpie/appdir.zig");
    _ = @import("magpie/auth.zig");
    _ = @import("magpie/caller_keys.zig");
    _ = @import("magpie/fsutil.zig");
    _ = @import("magpie/json_doc.zig");
    _ = @import("magpie/providers_json.zig");
    _ = @import("magpie/refs.zig");
    _ = @import("magpie/serve.zig");
    _ = @import("magpie/settings_json.zig");
    _ = @import("magpie/usage_ledger.zig");
    _ = @import("magpie/views.zig");
    _ = @import("magpie_config.zig");
    _ = @import("error_shape.zig");
    _ = @import("gateway.zig");
    _ = @import("member.zig");
    _ = @import("phase.zig");
    _ = @import("retry.zig");
    _ = @import("server.zig");
    _ = @import("protocol/anthropic.zig");
    _ = @import("protocol/chat.zig");
    _ = @import("protocol/ir.zig");
    _ = @import("protocol/responses.zig");
    _ = @import("protocol/translate_test.zig");
    _ = @import("store.zig");
    _ = @import("usage.zig");
    _ = @import("util.zig");
}
