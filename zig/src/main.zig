//! cabz — a pure-Zig, zero-dependency CAB gateway MVP.
//!
//! Usage:
//!   cabz [--config PATH] [--host ADDR] [--port N]
//!   cabz --init [--config PATH]
//!   cabz --help | --version

const std = @import("std");
const config_mod = @import("config.zig");
const config_store_mod = @import("config_store.zig");
const gateway_mod = @import("gateway.zig");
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
    var command: ?[]const u8 = null;
    var ui_dir_override: ?[]const u8 = null;
    var host_override: ?[]const u8 = null;
    var port_override: ?u16 = null;
    var do_init = false;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try printHelp(io);
            return;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            try std.Io.File.stdout().writeStreamingAll(io, "cabz " ++ version ++ "\n");
            return;
        } else if (std.mem.eql(u8, arg, "--init")) {
            do_init = true;
        } else if (std.mem.eql(u8, arg, "--config")) {
            config_path = args.next() orelse return usageError("--config requires a path");
        } else if (std.mem.eql(u8, arg, "--ui-dir")) {
            ui_dir_override = args.next() orelse return usageError("--ui-dir requires a path");
        } else if (std.mem.eql(u8, arg, "--magpie")) {
            magpie_path = args.next() orelse return usageError("--magpie requires a providers.json path");
        } else if (std.mem.eql(u8, arg, "--host")) {
            host_override = args.next() orelse return usageError("--host requires an address");
        } else if (std.mem.eql(u8, arg, "--port")) {
            const value = args.next() orelse return usageError("--port requires a number");
            port_override = std.fmt.parseInt(u16, value, 10) catch
                return usageError("--port must be an integer between 1 and 65535");
        } else if (arg.len > 0 and arg[0] != '-') {
            if (command != null) return usageError("only one command may be given");
            command = arg;
        } else {
            return usageError("unknown argument");
        }
    }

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
            std.log.err("create one with: cabz --init --config {s}", .{path});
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
        \\cabz — pure-Zig CAB gateway
        \\
        \\Usage:
        \\  cabz [--config PATH] [--host ADDR] [--port N]
        \\  cabz --init [--config PATH]
        \\  cabz --version
        \\
        \\Options:
        \\  --config PATH   Config file (default: ~/.cabz/config.json)
        \\  --magpie PATH   Load Magpie providers.json instead
        \\  --ui-dir PATH   Static UI directory (e.g. web/dist)
        \\  --host ADDR     Override bind address
        \\  --port N        Override bind port
        \\  --init          Write an example config and exit
        \\  -h, --help      Show this help
        \\  -V, --version   Show version
        \\
        \\The gateway speaks the Anthropic Messages, OpenAI Chat Completions,
        \\and OpenAI Responses protocols. Zero third-party dependencies.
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
    _ = @import("magpie_config.zig");
    _ = @import("gateway.zig");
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
