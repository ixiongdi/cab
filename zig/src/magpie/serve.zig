//! The Magpie-mode server: the drop-in gateway that reads the same
//! `~/.config/magpie` (or portable `data/`) files as Magpie, listens where
//! its settings say (default 127.0.0.1:3425), answers the same info and
//! Ollama endpoints, gates every request as `lanGuard` and `adminGuard` do,
//! and hands `/v1/messages`, `/v1/chat/completions` and `/v1/responses` to
//! the shared gateway core.
//!
//! Model routing, the management API's writes and the usage ledger are not
//! yet Magpie's (M2–M6); what is not implemented answers 501 with a message
//! naming the path, never a silent approximation (see parity/matrix.md).

const std = @import("std");
const builtin = @import("builtin");
const config_mod = @import("../config.zig");
const config_store_mod = @import("../config_store.zig");
const gateway_mod = @import("../gateway.zig");
const json_doc = @import("json_doc.zig");
const magpie_config = @import("../magpie_config.zig");
const util = @import("../util.zig");
const agents = @import("agents.zig");
const auth = @import("auth.zig");
const caller_keys = @import("caller_keys.zig");
const providers_json = @import("providers_json.zig");
const settings_json = @import("settings_json.zig");
const views = @import("views.zig");

/// Magpie's version as this port answers it. The oracle stamps its own at
/// build time; the differential driver normalizes the field.
pub const version = "dev";

pub const StartOptions = struct {
    /// Where providers.json, settings.json and caller-keys.json live: the
    /// config folder, or `data/` in portable mode.
    config_dir: []const u8,
    env: *const std.process.Environ.Map,
    /// How this process was started, for `GET /`'s `serves` (local only).
    serves: []const u8 = "app",
};

const Listen = struct {
    address: std.Io.net.IpAddress,
    /// The host as written (with `localhost` kept), for URL building and
    /// the `OwnHost` test; an empty host becomes `0.0.0.0`.
    host: []const u8,
    port: u16,
};

/// Split "host:port" (or "[::1]:port") the way Go's SplitHostPort does,
/// map `localhost` to loopback for listening, and parse it. An address the
/// operating system can't bind is an error, never a fallback.
fn parseListen(allocator: std.mem.Allocator, addr: []const u8) !Listen {
    const text = std.mem.trim(u8, addr, " \t\r\n");
    if (text.len == 0) return error.InvalidAddress;
    var host: []const u8 = "";
    var port_text: []const u8 = "";
    if (text[0] == '[') {
        const end = std.mem.findScalar(u8, text, ']') orelse return error.InvalidAddress;
        host = text[1..end];
        if (end + 1 < text.len) {
            if (text[end + 1] != ':') return error.InvalidAddress;
            port_text = text[end + 2 ..];
        }
    } else if (std.mem.lastIndexOfScalar(u8, text, ':')) |index| {
        host = text[0..index];
        port_text = text[index + 1 ..];
    } else {
        return error.InvalidAddress;
    }
    const port: u16 = if (port_text.len == 0)
        @intCast(settings_json.default_port)
    else
        std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidAddress;
    const bound = if (host.len == 0) "0.0.0.0" else host;
    const mapped = if (std.ascii.eqlIgnoreCase(bound, "localhost")) "127.0.0.1" else bound;
    const address = try std.Io.net.IpAddress.parse(mapped, port);
    return .{
        .address = address,
        .host = try allocator.dupe(u8, bound),
        .port = port,
    };
}

/// OnNetwork: the gateway listens beyond loopback, so every request not
/// from this computer needs an enabled gateway key.
fn onNetwork(listen: Listen) bool {
    if (std.ascii.eqlIgnoreCase(listen.host, "localhost")) return false;
    return !auth.local(listen.address);
}

fn hostName(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    const key = if (builtin.os.tag == .windows) "COMPUTERNAME" else "HOSTNAME";
    const value = env.get(key) orelse return "";
    return try allocator.dupe(u8, value);
}

/// The user's home folder, as `os.UserHomeDir` finds it, "" when the
/// environment doesn't say.
fn homeDir(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    const key = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    return try allocator.dupe(u8, env.get(key) orelse "");
}

/// `gui.tilde`: the path with the home folder's prefix as `~`, for a view
/// that shows the user a folder of their own.
fn tildePath(allocator: std.mem.Allocator, home: []const u8, path: []const u8) ![]const u8 {
    if (home.len > 0 and std.mem.startsWith(u8, path, home)) {
        return std.fmt.allocPrint(allocator, "~{s}", .{path[home.len..]});
    }
    return path;
}

fn currentPid() i32 {
    return switch (builtin.os.tag) {
        .windows => @intCast(std.os.windows.GetCurrentProcessId()),
        .linux => @intCast(std.os.linux.getpid()),
        else => 0,
    };
}

pub const Server = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    gateway: gateway_mod.Gateway,
    config_dir: []const u8,
    bind_host: []const u8,
    hostname: []const u8,
    home: []const u8,
    /// The process environment, for the detected agents the admin
    /// providers view lists (`agents.detected`).
    env: *const std.process.Environ.Map,
    on_network: bool,
    serves: []const u8,
    bound_port: u16,

    pub fn run(self: *Server, listen: Listen) !void {
        var listener = try listen.address.listen(self.io, .{
            .mode = .stream,
            .reuse_address = true,
        });
        defer listener.deinit(self.io);

        std.log.info("magpie {s} listening on http://{s}:{d}", .{
            version,
            listen.host,
            listen.port,
        });

        while (true) {
            const stream = listener.accept(self.io) catch |err| {
                std.log.warn("accept failed: {t}", .{err});
                continue;
            };

            const thread = std.Thread.spawn(.{}, connectionMain, .{ self, stream }) catch |err| {
                std.log.warn("thread spawn failed: {t}", .{err});
                stream.close(self.io);
                continue;
            };
            thread.detach();
        }
    }

    fn connectionMain(self: *Server, stream: std.Io.net.Stream) void {
        // An accepted stream's socket.address is its peer's: netAccept
        // fills it from the accept call.
        const peer_local = auth.local(stream.socket.address);
        self.handleConnection(stream, peer_local) catch |err| {
            std.log.debug("connection closed: {t}", .{err});
        };
    }

    fn handleConnection(self: *Server, stream: std.Io.net.Stream, peer_local: bool) !void {
        defer stream.close(self.io);

        var in_buffer: [32 * 1024]u8 = undefined;
        var out_buffer: [32 * 1024]u8 = undefined;
        var stream_reader = stream.reader(self.io, &in_buffer);
        var stream_writer = stream.writer(self.io, &out_buffer);
        var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);

        while (true) {
            var request = http_server.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => return,
                else => return err,
            };
            try self.handleRequest(&request, peer_local);
        }
    }

    fn handleRequest(self: *Server, request: *std.http.Server.Request, peer_local: bool) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // The head buffer is invalidated when the body is read, so keep our
        // own copy of the target (the header values are borrowed and used
        // before any body is read).
        const target = try arena.dupe(u8, request.head.target);
        const path = util.pathOf(target);

        const values = auth.HeaderValues{
            .authorization = util.headerValue(request, "authorization"),
            .x_api_key = util.headerValue(request, "x-api-key"),
            .x_goog_api_key = util.headerValue(request, "x-goog-api-key"),
            .key_query = try util.queryParam(arena, target, "key"),
            .origin = util.headerValue(request, "origin"),
            .sec_fetch_site = util.headerValue(request, "sec-fetch-site"),
            .sec_fetch_mode = util.headerValue(request, "sec-fetch-mode"),
            .user_agent = util.headerValue(request, "user-agent"),
            .host = util.headerValue(request, "host") orelse "",
        };

        const settings_path = try std.fs.path.join(arena, &.{ self.config_dir, settings_json.file_name });
        var settings_store = try settings_json.Store.loadOrEmpty(arena, self.io, settings_path);
        defer settings_store.deinit();
        const settings = settings_store.settings();

        const keys_path = try std.fs.path.join(arena, &.{ self.config_dir, caller_keys.file_name });
        var keys_store = caller_keys.load(arena, self.io, keys_path) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => blk: {
                std.log.warn("caller-keys.json is unreadable: keys are refused this request", .{});
                break :blk try caller_keys.parse(arena, "[]");
            },
        };
        defer keys_store.deinit();

        const now_ns: i96 = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        const default_key_id = settings.lanKeyId();
        const shared = settings.lan() or self.on_network;

        // lanGuard runs on every route: a request from another computer
        // needs sharing and an enabled key; a dead key is refused from this
        // computer too.
        if (try auth.gatewayGuard(arena, values, &keys_store, peer_local, shared, now_ns, default_key_id)) |refusal| {
            try respondGuardRefusal(request, arena, refusal);
            return;
        }

        // rebound: a browser that reached loopback under a name that isn't
        // this computer's is a web page's DNS pointing at 127.0.0.1.
        if (peer_local and auth.fromBrowser(values) and
            !auth.ownHost(values.host, "", self.bind_host, self.hostname))
        {
            const message = try std.fmt.allocPrint(
                arena,
                "magpie doesn't answer a browser that reached it as {s} (a web site's name pointed at this computer): call it as localhost or 127.0.0.1, or send an enabled gateway key",
                .{values.host},
            );
            try respondJsonError(request, arena, 403, "permission_error", message);
            return;
        }

        if (std.mem.startsWith(u8, path, "/v1/magpie/admin/")) {
            try self.handleAdmin(request, arena, path, values, peer_local, &keys_store, settings);
            return;
        }

        if (isGetPath(path)) {
            if (request.head.method != .GET and request.head.method != .HEAD) {
                try respondCatchAll404(request, arena);
                return;
            }
            try self.handleGet(request, arena, path, peer_local);
            return;
        }

        if (isGatewayPath(path) or isOllamaPostPath(path)) {
            if (request.head.method != .POST) {
                try respondCatchAll404(request, arena);
                return;
            }
            if (isGatewayPath(path)) {
                try self.handleGateway(request, arena, path);
            } else if (std.mem.eql(u8, path, "/api/show")) {
                try self.handleShow(request, arena);
            } else {
                // /api/chat and /api/generate: Magpie's Ollama layer is not
                // ported yet; say so instead of answering a wrong shape.
                try respondOllamaError(
                    request,
                    arena,
                    501,
                    "the Ollama chat API is not served by this port yet: use /v1/chat/completions",
                );
            }
            return;
        }

        if (isUnimplementedMagpie(path)) {
            const message = try std.fmt.allocPrint(
                arena,
                "{s} is a Magpie API this port does not serve yet (M3–M6 in zig/MIGRATION.md)",
                .{path},
            );
            try respondJsonError(request, arena, 501, "api_error", message);
            return;
        }

        try respondCatchAll404(request, arena);
    }

    fn handleGet(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        path: []const u8,
        peer_local: bool,
    ) !void {
        if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/v1") or std.mem.eql(u8, path, "/v1/")) {
            var providers = try self.loadProviders(arena);
            defer providers.deinit();
            const models = try views.catalogCount(arena, &providers);
            const body = try views.infoBody(arena, .{
                .version = version,
                .models = models,
                .pid = if (peer_local) currentPid() else null,
                .serves = if (peer_local) self.serves else null,
            });
            try respondJson(request, 200, body);
            return;
        }
        if (std.mem.eql(u8, path, "/api/hello")) {
            try respondJson(request, 200, try views.helloBody(arena, version));
            return;
        }
        if (std.mem.eql(u8, path, "/api/version")) {
            try respondJson(request, 200, try views.ollamaVersionBody(arena));
            return;
        }
        if (std.mem.eql(u8, path, "/api/tags")) {
            var providers = try self.loadProviders(arena);
            defer providers.deinit();
            try respondJson(request, 200, try views.tagsBody(arena, &providers));
            return;
        }
        if (std.mem.eql(u8, path, "/v1/models") or std.mem.eql(u8, path, "/models")) {
            var providers = try self.loadProviders(arena);
            defer providers.deinit();
            const body = try views.modelsBody(arena, &providers);
            const tag = try views.listTag(arena, 200, body);
            // listModelsTagged: a caller that names the list it already has
            // is answered 304, with no content type or body.
            const if_none_match = util.headerValue(request, "if-none-match") orelse "";
            if (tagNamed(if_none_match, tag)) {
                try request.respond("", .{
                    .status = .not_modified,
                    .extra_headers = &.{
                        .{ .name = "etag", .value = tag },
                        .{ .name = "cache-control", .value = "private, no-cache" },
                    },
                });
                return;
            }
            try respondJsonWith(request, 200, body, &.{
                .{ .name = "etag", .value = tag },
                .{ .name = "cache-control", .value = "private, no-cache" },
            });
            return;
        }
        // /v1/models/{id}: the catalog's details for one model, still M4.
        try respondJsonError(
            request,
            arena,
            501,
            "api_error",
            "model details are not served by this port yet: GET /v1/models lists ids",
        );
    }

    fn loadProviders(self: *Server, arena: std.mem.Allocator) !providers_json.Store {
        const path = try std.fs.path.join(arena, &.{ self.config_dir, providers_json.file_name });
        return providers_json.Store.loadOrEmpty(arena, self.io, path);
    }

    fn handleShow(self: *Server, request: *std.http.Server.Request, arena: std.mem.Allocator) !void {
        const body = readBody(self.io, request, arena, 16 * 1024 * 1024) catch |err| {
            const message = try std.fmt.allocPrint(arena, "invalid request: {t}", .{err});
            try respondOllamaError(request, arena, 400, message);
            return;
        };
        const parsed = std.json.parseFromSliceLeaky(
            struct {
                model: ?[]const u8 = null,
                name: ?[]const u8 = null,
            },
            arena,
            body,
            .{ .ignore_unknown_fields = true },
        ) catch |err| {
            const message = try std.fmt.allocPrint(arena, "invalid request: {t}", .{err});
            try respondOllamaError(request, arena, 400, message);
            return;
        };
        const id = blk: {
            const model = std.mem.trim(u8, parsed.model orelse "", " \t\r\n");
            if (model.len > 0) break :blk model;
            break :blk std.mem.trim(u8, parsed.name orelse "", " \t\r\n");
        };
        if (id.len == 0) {
            try respondOllamaError(request, arena, 400, "model is required");
            return;
        }

        var providers = try self.loadProviders(arena);
        defer providers.deinit();
        const body_out = try views.showBody(arena, &providers, id) orelse {
            const message = try std.fmt.allocPrint(arena, "model '{s}' not found", .{id});
            try respondOllamaError(request, arena, 404, message);
            return;
        };
        try respondJson(request, 200, body_out);
    }

    fn handleGateway(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        path: []const u8,
    ) !void {
        const snapshot = util.snapshotHeaders(request, arena) catch {
            try respondJsonError(request, arena, 500, "api_error", "out of memory");
            return;
        };
        const config = self.gateway.store.load();
        const body = readBody(self.io, request, arena, config.max_body_bytes) catch |err| {
            const status: u16 = if (err == error.StreamTooLong) 413 else 400;
            try respondJsonError(request, arena, status, "invalid_request_error", "failed to read request body");
            return;
        };
        _ = self.gateway.handle(request, path, body, snapshot, arena);
    }

    fn handleAdmin(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        path: []const u8,
        values: auth.HeaderValues,
        peer_local: bool,
        keys: *const caller_keys.Store,
        settings: settings_json.Settings,
    ) !void {
        // Cache-Control: no-store is set before every judgement, as
        // `admin` does.
        const no_store = [_]std.http.Header{.{ .name = "cache-control", .value = "no-store" }};

        const now_ns: i96 = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        const who = try identityOf(arena, values, keys, now_ns);
        if (auth.adminGuard(values, who, peer_local)) |refusal| {
            try respondAdminRefusal(request, arena, refusal, &no_store);
            return;
        }
        if (peer_local and !auth.ownHost(values.host, "", self.bind_host, self.hostname)) {
            const message = try std.fmt.allocPrint(
                arena,
                "magpie's management API doesn't answer a request that reached this computer under the name {s}: call it as localhost or 127.0.0.1",
                .{values.host},
            );
            try respondAdminRefusal(request, arena, .{
                .status = 403,
                .code = "admin_host_refused",
                .message = message,
            }, &no_store);
            return;
        }

        const rest = path["/v1/magpie/admin".len..];
        const now = std.Io.Timestamp{ .nanoseconds = now_ns };
        var providers = try self.loadProviders(arena);
        defer providers.deinit();

        if (request.head.method == .POST) {
            // The Routing page's writes: the API's own create and update
            // (adminGroupWrite), and the page's delete. The other actions
            // are named so a caller learns this port lacks them.
            if (std.mem.eql(u8, rest, "/routing-groups/create")) {
                try self.respondGroupWrite(request, arena, &providers, settings, keys, now, .create);
                return;
            }
            if (std.mem.eql(u8, rest, "/routing-groups/update")) {
                try self.respondGroupWrite(request, arena, &providers, settings, keys, now, .update);
                return;
            }
            if (std.mem.eql(u8, rest, "/routing-groups/delete")) {
                try self.respondGroupWrite(request, arena, &providers, settings, keys, now, .delete);
                return;
            }
            if (std.mem.startsWith(u8, rest, "/routing-groups/")) {
                const action = rest["/routing-groups/".len..];
                if (adminGroupActionKnown(action)) {
                    try self.respondAdminUnimplemented(request, arena, "routing-groups", action, "M6", &no_store);
                    return;
                }
                try self.respondAdminError(request, arena, 404, "this action is not in the management API", &no_store);
                return;
            }
            if (std.mem.startsWith(u8, rest, "/provider/")) {
                const action = rest["/provider/".len..];
                if (adminActionKnown(&admin_provider_actions, action)) {
                    try self.respondAdminUnimplemented(request, arena, "provider", action, "M5/M6", &no_store);
                    return;
                }
                try self.respondAdminError(request, arena, 404, "this action is not in the management API", &no_store);
                return;
            }
            if (std.mem.startsWith(u8, rest, "/gateway-keys/")) {
                const action = rest["/gateway-keys/".len..];
                if (adminActionKnown(&admin_key_actions, action)) {
                    try self.respondAdminUnimplemented(request, arena, "gateway-keys", action, "M5/M6", &no_store);
                    return;
                }
                try self.respondAdminError(request, arena, 404, "this action is not in the management API", &no_store);
                return;
            }
            if (std.mem.startsWith(u8, rest, "/keys/") or
                std.mem.startsWith(u8, rest, "/login/") or
                std.mem.startsWith(u8, rest, "/signin/") or
                std.mem.startsWith(u8, rest, "/account-groups/"))
            {
                try self.respondAdminUnimplemented(request, arena, rest[1..], "", "M5/M6", &no_store);
                return;
            }
            if (std.mem.eql(u8, rest, "/providers") or std.mem.eql(u8, rest, "/gateway-keys")) {
                try respondPlainWith(request, 405, "Method Not Allowed\n", &.{
                    .{ .name = "allow", .value = "GET" },
                    .{ .name = "cache-control", .value = "no-store" },
                });
                return;
            }
            try respondPlainWith(request, 404, "404 page not found\n", &no_store);
            return;
        }
        if (request.head.method != .GET and request.head.method != .HEAD) {
            try respondPlainWith(request, 405, "Method Not Allowed\n", &.{
                .{ .name = "allow", .value = "GET, POST" },
                .{ .name = "cache-control", .value = "no-store" },
            });
            return;
        }

        if (std.mem.eql(u8, rest, "/providers")) {
            const archive_dir = try std.fs.path.join(arena, &.{ self.config_dir, "request-archive" });
            const cap_mb = settings.requestArchiveLocalMB();
            const cap: i64 = (if (cap_mb <= 0) @as(i64, 1024) else @min(cap_mb, @as(i64, 1 << 20))) << 20;
            const detected = try agents.detected(arena, self.io, self.env);
            const body = try views.providersBody(arena, &providers, .{
                .url = try std.fmt.allocPrint(arena, "http://{s}:{d}", .{ self.bind_host, self.bound_port }),
                .lan = settings.lan(),
                .models = try views.catalogCount(arena, &providers),
                .version = version,
                .pid = currentPid(),
                .serves = self.serves,
                .archive_on = settings.requestArchiveLocal(),
                .archive_folder = try tildePath(arena, self.home, archive_dir),
                .archive_cap = cap,
            }, detected);
            try respondJsonWith(request, 200, body, &no_store);
            return;
        }
        if (std.mem.eql(u8, rest, "/gateway-keys")) {
            const body = try views.gatewayKeysBody(arena, &providers, keys, self.io, self.config_dir, now);
            try respondJsonWith(request, 200, body, &no_store);
            return;
        }
        if (std.mem.eql(u8, rest, "/routing-groups")) {
            const body = try views.routingGroupsBody(arena, &providers, settings, keys, now);
            try respondJsonWith(request, 200, body, &no_store);
            return;
        }
        if (std.mem.startsWith(u8, rest, "/routing-groups/")) {
            const raw = rest["/routing-groups/".len..];
            const group = try views.groupById(arena, &providers, raw);
            if (group) |value| {
                const body = try std.mem.concat(arena, u8, &.{ try stringifyValue(arena, value), "\n" });
                try respondJsonWith(request, 200, body, &no_store);
            } else {
                const message = try std.fmt.allocPrint(arena, "magpie has no routing group \"{s}\"", .{raw});
                try self.respondAdminError(request, arena, 404, message, &no_store);
            }
            return;
        }
        // The admin GETs this port knows by name but hasn't ported: say so
        // rather than pretend the API has no such route.
        if (std.mem.eql(u8, rest, "/gateway-keys/models") or
            std.mem.eql(u8, rest, "/gateway-keys/account-windows") or
            std.mem.eql(u8, rest, "/gateway-keys/mcp") or
            std.mem.eql(u8, rest, "/account-groups") or
            std.mem.eql(u8, rest, "/login/usage") or
            std.mem.startsWith(u8, rest, "/signin/"))
        {
            try self.respondAdminUnimplemented(request, arena, rest[1..], "", "M5/M6", &no_store);
            return;
        }
        // Go's mux answers an unlisted admin path with its plain 404.
        try respondPlainWith(request, 404, "404 page not found\n", &no_store);
    }

    const GroupWriteAction = enum { create, update, delete };

    fn respondGroupWrite(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        providers: *providers_json.Store,
        settings: settings_json.Settings,
        keys: *const caller_keys.Store,
        now: std.Io.Timestamp,
        action: GroupWriteAction,
    ) !void {
        const no_store = [_]std.http.Header{.{ .name = "cache-control", .value = "no-store" }};
        const body_text = readBody(self.io, request, arena, 1 << 20) catch |err| {
            const message = try std.fmt.allocPrint(arena, "invalid request: {t}", .{err});
            try self.respondAdminError(request, arena, 400, message, &no_store);
            return;
        };
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body_text, .{}) catch {
            try self.respondAdminError(request, arena, 400, "the body is a routing group as JSON", &no_store);
            return;
        };
        const result = switch (action) {
            .create => try views.createGroup(arena, providers, &parsed),
            .update => try views.updateGroup(arena, providers, &parsed),
            .delete => try views.deleteGroup(arena, providers, &parsed),
        };
        if (result.status != 200) {
            try self.respondAdminError(request, arena, result.status, result.message, &no_store);
            return;
        }
        const body = try views.routingGroupsBody(arena, providers, settings, keys, now);
        try respondJsonWith(request, 200, body, &no_store);
    }

    fn respondAdminError(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        status: u16,
        message: []const u8,
        extra: []const std.http.Header,
    ) !void {
        _ = self;
        try respondJsonWith(request, status, try views.adminErrorBody(arena, message), extra);
    }

    fn respondAdminUnimplemented(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        part: []const u8,
        action: []const u8,
        milestone: []const u8,
        extra: []const std.http.Header,
    ) !void {
        const message = if (action.len == 0)
            try std.fmt.allocPrint(
                arena,
                "/{s} is a Magpie admin API this port does not serve yet ({s} in zig/MIGRATION.md)",
                .{ part, milestone },
            )
        else
            try std.fmt.allocPrint(
                arena,
                "/{s}/{s} is a Magpie action this port does not serve yet ({s} in zig/MIGRATION.md)",
                .{ part, action, milestone },
            );
        try self.respondAdminError(request, arena, 501, message, extra);
    }
};

/// The Routing page's actions the management API names (adminGroupActions
/// in internal/gui/admin.go), less create and update, which this port
/// serves itself.
fn adminGroupActionKnown(action: []const u8) bool {
    const actions = [_][]const u8{
        "save",     "delete", "copy",   "switch", "arrange", "pick", "defaults",
        "template", "share",  "import", "show",
    };
    return adminActionKnown(&actions, action);
}

/// adminProviderActions in internal/gui/admin.go.
const admin_provider_actions = [_][]const u8{
    "save",          "delete",           "on",                 "off",
    "name",          "efforts",          "images",             "arrange",
    "accountmodels", "agentaccount",     "keylisted",          "accountcap",
    "accountname",   "windowcap",        "accountconcurrency", "keyspendcap",
    "keyownbalance", "keybalancerefill", "keyexpiring",        "accountweight",
    "route",         "affinity",         "sink",               "usefirst",
    "test",          "teststop",         "detect",             "balance",
    "models",        "list",
};

/// adminKeyActions in internal/gui/admin.go (every access action but
/// admin-key and copy-key).
const admin_key_actions = [_][]const u8{
    "add-key",         "rotate-key",   "rename-key",   "limit-key",   "reset-limit-key",
    "models-key",      "aliases-key",  "accounts-key", "mcp-key",     "quotas-key",
    "concurrency-key", "sessions-key", "tier-key",     "routing-key", "redact-key",
    "issuer-key",      "access-key",   "on-key",       "off-key",     "remove-key",
    "move-key",
};

fn adminActionKnown(actions: []const []const u8, action: []const u8) bool {
    for (actions) |known| {
        if (std.mem.eql(u8, known, action)) return true;
    }
    return false;
}

fn stringifyValue(arena: std.mem.Allocator, value: std.json.Value) ![]u8 {
    return try std.json.Stringify.valueAlloc(arena, value, .{});
}

fn identityOf(
    arena: std.mem.Allocator,
    values: auth.HeaderValues,
    keys: *const caller_keys.Store,
    now_ns: i96,
) !?caller_keys.Identity {
    const found = try auth.callerKeys(arena, values);
    for (found) |secret| {
        switch (caller_keys.check(keys, secret, now_ns, "")) {
            .who => |who| return who,
            else => {},
        }
    }
    return null;
}

fn isGatewayPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "/v1/messages") or
        std.mem.eql(u8, path, "/v1/messages/count_tokens") or
        std.mem.eql(u8, path, "/v1/chat/completions") or
        std.mem.eql(u8, path, "/v1/responses");
}

fn isOllamaPostPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "/api/show") or
        std.mem.eql(u8, path, "/api/chat") or
        std.mem.eql(u8, path, "/api/generate");
}

fn isGetPath(path: []const u8) bool {
    if (std.mem.eql(u8, path, "/") or
        std.mem.eql(u8, path, "/v1") or
        std.mem.eql(u8, path, "/v1/") or
        std.mem.eql(u8, path, "/api/hello") or
        std.mem.eql(u8, path, "/api/version") or
        std.mem.eql(u8, path, "/api/tags") or
        std.mem.eql(u8, path, "/v1/models") or
        std.mem.eql(u8, path, "/models"))
    {
        return true;
    }
    return std.mem.startsWith(u8, path, "/v1/models/");
}

/// The Magpie APIs this milestone knows by name and answers 501 for,
/// rather than 404, so a caller learns it is the port that lacks them.
fn isUnimplementedMagpie(path: []const u8) bool {
    const prefixes = [_][]const u8{
        "/v1/systemone",
        "/v1/images/",
        "/v1/videos",
        "/v1/magpie/native/",
        "/v1beta/",
        "/v1/embeddings",
        "/v1/rerank",
        "/v1/decisions",
        "/v1/audio/",
        "/v1/realtime",
        "/v1/magpie/quotas",
        "/v1/magpie/accounts",
        "/v1/magpie/usage",
        "/v1/magpie/route",
        "/v1/magpie/statusline",
        "/v1/magpie/trace",
        "/v1/magpie/mcp",
        "/mcp/",
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) return true;
    }
    return false;
}

fn readBody(
    io: std.Io,
    request: *std.http.Server.Request,
    arena: std.mem.Allocator,
    limit: usize,
) ![]const u8 {
    _ = io;
    if (!request.head.method.requestHasBody()) return "";
    if (request.head.content_length == null and request.head.transfer_encoding == .none) return "";

    var buffer: [16 * 1024]u8 = undefined;
    const reader = try request.readerExpectContinue(&buffer);
    return try reader.allocRemaining(arena, .limited(limit));
}

fn respondJson(request: *std.http.Server.Request, status: u16, body: []const u8) !void {
    try respondJsonWith(request, status, body, &.{});
}

/// `tagNamed` (models_wait.go): whether an If-None-Match value names the
/// tag, weak or strong, or `*`.
fn withoutWeakPrefix(value: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, value, "W/")) value[2..] else value;
}

fn tagNamed(if_none_match: []const u8, tag: []const u8) bool {
    const want = withoutWeakPrefix(tag);
    var rest = if_none_match;
    while (rest.len > 0) {
        const comma = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
        const candidate = std.mem.trim(u8, rest[0..comma], &std.ascii.whitespace);
        if (std.mem.eql(u8, candidate, "*") or
            (candidate.len > 0 and std.mem.eql(u8, withoutWeakPrefix(candidate), want)))
        {
            return true;
        }
        rest = if (comma < rest.len) rest[comma + 1 ..] else "";
    }
    return false;
}

fn respondJsonWith(
    request: *std.http.Server.Request,
    status: u16,
    body: []const u8,
    extra: []const std.http.Header,
) !void {
    var storage: [8]std.http.Header = undefined;
    storage[0] = .{ .name = "content-type", .value = "application/json" };
    const count = @min(extra.len, storage.len - 1);
    @memcpy(storage[1..][0..count], extra[0..count]);
    try request.respond(body, .{
        .status = @fromBackingInt(@intCast(status)),
        .extra_headers = storage[0 .. 1 + count],
    });
}

fn respondJsonError(
    request: *std.http.Server.Request,
    arena: std.mem.Allocator,
    status: u16,
    typ: []const u8,
    message: []const u8,
) !void {
    try respondJson(request, status, try auth.openAiErrorBody(arena, typ, message));
}

test "If-None-Match names a tag weak or strong, or *" {
    try std.testing.expect(tagNamed("\"ml-abc\"", "\"ml-abc\""));
    try std.testing.expect(tagNamed("W/\"ml-abc\"", "\"ml-abc\""));
    try std.testing.expect(tagNamed("\"other\", \"ml-abc\"", "\"ml-abc\""));
    try std.testing.expect(tagNamed("*", "\"ml-abc\""));
    try std.testing.expect(!tagNamed("\"ml-other\"", "\"ml-abc\""));
    try std.testing.expect(!tagNamed("", "\"ml-abc\""));
}

fn respondOllamaError(
    request: *std.http.Server.Request,
    arena: std.mem.Allocator,
    status: u16,
    message: []const u8,
) !void {
    var root: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&root, arena, "error", message);
    const body = try std.json.Stringify.valueAlloc(arena, root, .{});
    const with_newline = try std.mem.concat(arena, u8, &.{ body, "\n" });
    try respondJson(request, status, with_newline);
}

fn respondGuardRefusal(
    request: *std.http.Server.Request,
    arena: std.mem.Allocator,
    refusal: auth.GatewayRefusal,
) !void {
    if (refusal.status == 403) {
        // lanGuard's unshared refusal is http.Error's plain text.
        const body = try std.mem.concat(arena, u8, &.{ refusal.message, "\n" });
        try respondPlain(request, 403, body);
        return;
    }
    try respondJsonError(request, arena, refusal.status, "authentication_error", refusal.message);
}

fn respondAdminRefusal(
    request: *std.http.Server.Request,
    arena: std.mem.Allocator,
    refusal: auth.AdminRefusal,
    extra: []const std.http.Header,
) !void {
    try respondJsonWith(request, refusal.status, try auth.adminErrorBody(arena, refusal), extra);
}

/// Go's ServeMux has a "/" catch-all that answers anything not matched by a
/// method-specific route — an unknown path or a known path with the wrong
/// method — with this 404 error, so cabz answers it too.
const catch_all_message = "magpie serves /v1/chat/completions, /v1/responses, /v1/messages, /v1/systemone, /v1/images/generations, /v1/images/edits, /v1/videos, /v1/embeddings, /v1/rerank, /v1/decisions, /v1/audio/transcriptions, /v1/audio/translations, /v1/audio/speech, /v1/realtime (WebSocket) and /v1beta/models/*";

fn respondCatchAll404(
    request: *std.http.Server.Request,
    arena: std.mem.Allocator,
) !void {
    try respondJsonError(request, arena, 404, "not_found_error", catch_all_message);
}

fn respondPlain(request: *std.http.Server.Request, status: u16, body: []const u8) !void {
    try respondPlainWith(request, status, body, &.{});
}

fn respondPlainWith(
    request: *std.http.Server.Request,
    status: u16,
    body: []const u8,
    extra: []const std.http.Header,
) !void {
    var storage: [8]std.http.Header = undefined;
    storage[0] = .{ .name = "content-type", .value = "text/plain; charset=utf-8" };
    storage[1] = .{ .name = "x-content-type-options", .value = "nosniff" };
    const count = @min(extra.len, storage.len - 2);
    @memcpy(storage[2..][0..count], extra[0..count]);
    try request.respond(body, .{
        .status = @fromBackingInt(@intCast(status)),
        .extra_headers = storage[0 .. 2 + count],
    });
}

/// Start the gateway where the settings say (MAGPIE_ADDR over the saved
/// port over 3425): load providers.json into the shared config, then serve.
pub fn run(io: std.Io, allocator: std.mem.Allocator, options: StartOptions) !void {
    var server_arena_state = std.heap.ArenaAllocator.init(allocator);
    // The server runs for the process's life; its config and stores are
    // never freed.
    defer server_arena_state.deinit();
    const arena = server_arena_state.allocator();

    const settings_path = try std.fs.path.join(arena, &.{ options.config_dir, settings_json.file_name });
    var settings_store = try settings_json.Store.loadOrEmpty(arena, io, settings_path);
    defer settings_store.deinit();
    const settings = settings_store.settings();

    const addr_text = try settings.gatewayAddr(options.env.get("MAGPIE_ADDR"), arena);
    const listen_addr = parseListen(arena, addr_text) catch |err| {
        std.log.err("invalid MAGPIE_ADDR/port {s}: {t}", .{ addr_text, err });
        return err;
    };

    const providers_path = try std.fs.path.join(arena, &.{ options.config_dir, providers_json.file_name });
    const providers_data = std.Io.Dir.cwd().readFileAlloc(
        io,
        providers_path,
        arena,
        .limited(16 * 1024 * 1024),
    ) catch |err| switch (err) {
        // A missing providers.json is an empty file, as Magpie starts; any
        // other read failure is reported, not papered over.
        error.FileNotFound => "",
        else => {
            std.log.err("cannot read {s}: {t}", .{ providers_path, err });
            return err;
        },
    };
    const file = magpie_config.parse(arena, providers_data) catch |err| {
        std.log.err("cannot parse {s}: {t}", .{ providers_path, err });
        return err;
    };
    std.log.info("magpie config {s}: {d} providers, {d} groups", .{
        providers_path,
        file.providers.len,
        file.groups.len,
    });

    const config = try arena.create(config_mod.Config);
    config.* = try magpie_config.toConfig(arena, file);
    config.host = listen_addr.host;
    config.port = listen_addr.port;

    const config_store = try arena.create(config_store_mod.Store);
    config_store.* = config_store_mod.Store.init(io, arena, "", config, false);

    var client: std.http.Client = .{
        .allocator = allocator,
        .io = io,
    };
    defer client.deinit();
    std.http.Client.initDefaultProxies(&client, arena, options.env) catch |err| {
        std.log.warn("proxy environment ignored: {t}", .{err});
    };

    const affinity_path = try std.fs.path.join(arena, &.{ options.config_dir, "affinity.json" });

    var server = Server{
        .io = io,
        .allocator = allocator,
        .gateway = gateway_mod.Gateway.init(allocator, io, config_store, &client, affinity_path),
        .config_dir = options.config_dir,
        .bind_host = listen_addr.host,
        .hostname = try hostName(arena, options.env),
        .home = try homeDir(arena, options.env),
        .env = options.env,
        .on_network = onNetwork(listen_addr),
        .serves = options.serves,
        .bound_port = listen_addr.port,
    };
    try server.run(listen_addr);
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

test "listen addresses split as Go's SplitHostPort does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const loopback = try parseListen(arena, "127.0.0.1:3425");
    try testing.expectEqual(@as(u16, 3425), loopback.port);
    try testing.expectEqualStrings("127.0.0.1", loopback.host);
    try testing.expect(auth.local(loopback.address));
    try testing.expect(!onNetwork(loopback));

    const localhost = try parseListen(arena, "localhost:3425");
    try testing.expect(auth.local(localhost.address));
    try testing.expect(!onNetwork(localhost));

    const any = try parseListen(arena, "0.0.0.0:3425");
    try testing.expect(onNetwork(any));

    const v6 = try parseListen(arena, "[::1]:3426");
    try testing.expectEqual(@as(u16, 3426), v6.port);
    try testing.expect(auth.local(v6.address));

    try testing.expectError(error.InvalidAddress, parseListen(arena, "127.0.0.1"));
    try testing.expectError(error.InvalidAddress, parseListen(arena, "127.0.0.1:nope"));
}
