//! HTTP/1.1 front door: routing, auth, model discovery, management API, and
//! request logging.

const std = @import("std");
const config_mod = @import("config.zig");
const config_store_mod = @import("config_store.zig");
const gateway_mod = @import("gateway.zig");
const ir = @import("protocol/ir.zig");
const store_mod = @import("store.zig");
const util = @import("util.zig");

pub const version = "0.1.0";

const ui_html = @embedFile("ui/index.html");

const ModelEntry = struct {
    type: []const u8 = "model",
    object: []const u8 = "model",
    id: []const u8,
    display_name: []const u8,
    created_at: []const u8 = "1970-01-01T00:00:00Z",
    owned_by: []const u8 = "cab",
};

const ModelList = struct {
    object: []const u8 = "list",
    data: []const ModelEntry,
    has_more: bool = false,
    first_id: []const u8 = "",
    last_id: []const u8 = "",
};

const UsageOut = struct {
    total_requests: i64,
    total_input_tokens: i64,
    total_output_tokens: i64,
    total_cost_usd: f64,
    by_provider: std.json.Value,
    by_model: std.json.Value,
    by_agent: std.json.Value,
};

const KeyView = struct {
    name: []const u8,
    off: bool,
    protocol: []const u8,
    weight: u32,
};

const ProviderView = struct {
    id: []const u8,
    name: []const u8,
    kind: config_mod.ProviderKind,
    base_url: []const u8,
    endpoints: config_mod.Endpoints,
    auth: config_mod.Auth,
    enabled: bool,
    models: []const []const u8,
    keys: []const KeyView,
};

const GroupView = struct {
    id: []const u8,
    name: []const u8,
    strategy: config_mod.Strategy,
    members: []const []const u8,
    weights: []const u32,
    pick: []const u8,
    sink: bool,
    first_token: u32,
    patience: i32,
    enabled: bool,
};

const RouteView = struct {
    name: []const u8,
    provider: []const u8,
    model: []const u8,
    group: []const u8,
    match: []const []const u8,
    fallback: []const config_mod.Fallback,
};

const UsageRecordView = struct {
    id: []const u8,
    timestamp: []const u8,
    provider_id: []const u8,
    model_id: []const u8,
    service_provider_id: []const u8,
    agent_id: []const u8,
    input_tokens: i64,
    output_tokens: i64,
    cache_read_tokens: i64,
    cache_creation_tokens: i64,
    cost_usd: f64,
    subscription: bool = false,
    request_id: []const u8,
};

const GatewayView = struct {
    host: []const u8,
    port: u16,
    version: []const u8,
    providers: usize,
    groups: usize,
    routes: usize,
};

const DashboardOut = struct {
    total_requests: i64,
    total_tokens: i64,
    active_providers: i64,
    active_models: i64,
    recent_requests: []store_mod.RequestRecord,
    requests_by_provider: std.json.Value,
    requests_by_model: std.json.Value,
};

pub const Server = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    config: *const config_mod.Config,
    config_store: *config_store_mod.Store,
    gateway: gateway_mod.Gateway,
    store: *store_mod.Store,

    pub fn run(self: *Server) !void {
        const address = try std.Io.net.IpAddress.parse(self.config_store.load().host, self.config_store.load().port);
        var listener = try address.listen(self.io, .{
            .mode = .stream,
            .reuse_address = true,
        });
        defer listener.deinit(self.io);

        std.log.info("cabz {s} listening on http://{s}:{d}", .{
            version,
            self.config_store.load().host,
            self.config_store.load().port,
        });
        if (self.config_store.load().gateway_key.len == 0) {
            std.log.warn("gateway_key is empty: authentication is disabled", .{});
        }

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
        self.handleConnection(stream) catch |err| {
            std.log.debug("connection closed: {t}", .{err});
        };
    }

    fn handleConnection(self: *Server, stream: std.Io.net.Stream) !void {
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
            try self.handleRequest(&request);
        }
    }

    fn handleRequest(self: *Server, request: *std.http.Server.Request) !void {
        const started = std.Io.Timestamp.now(self.io, .awake);
        util.captureOrigin(request);

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // The head buffer is invalidated as soon as the request body is read,
        // so keep our own copy for routing and logging.
        const target = try arena.dupe(u8, request.head.target);
        const path = util.pathOf(target);
        const started_iso = blk: {
            var buffer: [32]u8 = undefined;
            break :blk try arena.dupe(u8, util.nowIso(self.io, &buffer));
        };
        const request_id = util.newId(self.io, arena) catch "unknown";
        var agent: []const u8 = "unknown";
        var outcome: gateway_mod.Outcome = .{ .status = 404 };

        defer {
            // Request logs mirror the Rust gateway: LLM traffic only, not
            // dashboard/API calls.
            if (isGatewayPath(path)) {
                const finished = std.Io.Timestamp.now(self.io, .awake);
                self.store.append(.{
                    .id = request_id,
                    .timestamp = started_iso,
                    .agent = agent,
                    .provider = outcome.provider,
                    .model = outcome.model,
                    .input_tokens = outcome.usage.input_tokens,
                    .output_tokens = outcome.usage.output_tokens,
                    .total_tokens = outcome.usage.totalTokens(),
                    .cache_read_tokens = outcome.usage.cache_read_tokens,
                    .cache_creation_tokens = outcome.usage.cache_creation_tokens,
                    .latency_ms = started.durationTo(finished).toMilliseconds(),
                    .status_code = @intCast(outcome.status),
                    .error_message = outcome.error_message,
                    .path = target,
                    .stream = outcome.stream,
                    .cost_usd = outcome.usage.cost_usd,
                }) catch |err| {
                    std.log.warn("failed to append request log: {t}", .{err});
                };
            }
        }

        if ((request.head.method == .GET or request.head.method == .HEAD) and
            (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html")))
        {
            if (try self.serveUi(request, arena, path)) {
                outcome.status = 200;
                return;
            }
            try request.respond(ui_html, .{
                .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
            });
            outcome.status = 200;
            return;
        }

        if (request.head.method == .OPTIONS) {
            var cors_storage: [4]std.http.Header = undefined;
            const cors = util.corsHeaders(&cors_storage);
            try request.respond("", .{
                .status = .no_content,
                .extra_headers = cors,
            });
            outcome.status = 204;
            return;
        }

        if ((request.head.method == .GET or request.head.method == .HEAD) and
            (std.mem.eql(u8, path, "/health") or std.mem.eql(u8, path, "/api/health")))
        {
            const body = try std.fmt.allocPrint(
                arena,
                "{{\"status\":\"ok\",\"service\":\"cabz\",\"version\":\"{s}\"}}",
                .{version},
            );
            try util.respondJson(request, .ok, body);
            outcome.status = 200;
            return;
        }

        if (std.mem.startsWith(u8, path, "/api/")) {
            if (std.mem.eql(u8, path, "/api/logs")) {
                outcome.status = self.handleLogs(request, arena, target) catch statusAfterError(request, 500);
                return;
            }
            if (std.mem.eql(u8, path, "/api/usage/summary")) {
                outcome.status = self.handleUsage(request, arena, target) catch statusAfterError(request, 500);
                return;
            }
            if (std.mem.eql(u8, path, "/api/usage/records")) {
                outcome.status = self.handleUsageRecords(request, arena, target) catch statusAfterError(request, 500);
                return;
            }
            if (std.mem.eql(u8, path, "/api/dashboard/stats")) {
                outcome.status = self.handleDashboard(request, arena) catch statusAfterError(request, 500);
                return;
            }
            if (std.mem.eql(u8, path, "/api/providers")) {
                outcome.status = self.handleProviders(request, arena) catch statusAfterError(request, 500);
                return;
            }
            if (std.mem.startsWith(u8, path, "/api/providers/")) {
                outcome.status = self.handleProviderRoute(request, arena, path["/api/providers/".len..]) catch statusAfterError(request, 500);
                return;
            }
            if (std.mem.eql(u8, path, "/api/groups")) {
                outcome.status = self.handleGroups(request, arena) catch statusAfterError(request, 500);
                return;
            }
            if (std.mem.startsWith(u8, path, "/api/groups/")) {
                outcome.status = self.handleGroupRoute(request, arena, path["/api/groups/".len..]) catch statusAfterError(request, 500);
                return;
            }
            if (std.mem.eql(u8, path, "/api/routes")) {
                outcome.status = self.handleRoutes(request, arena) catch statusAfterError(request, 500);
                return;
            }
            if (std.mem.startsWith(u8, path, "/api/routes/")) {
                outcome.status = self.handleRouteRoute(request, arena, path["/api/routes/".len..]) catch statusAfterError(request, 500);
                return;
            }
            if (std.mem.eql(u8, path, "/api/gateway")) {
                outcome.status = self.handleGateway(request, arena) catch statusAfterError(request, 500);
                return;
            }
            outcome.status = 404;
            util.respondError(request, .not_found, "not_found_error", "unknown API endpoint");
            return;
        }

        if (std.mem.eql(u8, path, "/v1/models") and
            (request.head.method == .GET or request.head.method == .HEAD))
        {
            if (!self.authorized(request)) {
                outcome.status = 401;
                util.respondError(request, .unauthorized, "authentication_error", "invalid gateway key");
                return;
            }
            self.respondModels(request, arena) catch |err| {
                std.log.warn("models response failed: {t}", .{err});
                outcome.status = 500;
                return;
            };
            outcome.status = 200;
            return;
        }

        if (std.mem.startsWith(u8, path, "/v1/")) {
            if (!self.authorized(request)) {
                outcome.status = 401;
                util.respondError(request, .unauthorized, "authentication_error", "invalid gateway key");
                return;
            }
            if (!isGatewayPath(path)) {
                outcome.status = 404;
                util.respondError(request, .not_found, "not_found_error", "unknown endpoint");
                return;
            }
            if (request.head.method != .POST) {
                outcome.status = 405;
                util.respondError(request, .method_not_allowed, "invalid_request_error", "expected POST");
                return;
            }

            const snap = util.snapshotHeaders(request, arena) catch {
                outcome.status = 500;
                util.respondError(request, .internal_server_error, "api_error", "out of memory");
                return;
            };
            agent = util.agentId(snap);

            const body = self.readBody(request, arena) catch |err| {
                const status: std.http.Status = switch (err) {
                    error.StreamTooLong => .payload_too_large,
                    else => .bad_request,
                };
                outcome.status = @intCast(@backingInt(status));
                outcome.error_message = "failed to read request body";
                util.respondError(request, status, "invalid_request_error", "failed to read request body");
                return;
            };

            outcome = self.gateway.handle(request, path, body, snap, arena);
            return;
        }

        if ((request.head.method == .GET or request.head.method == .HEAD) and
            !std.mem.startsWith(u8, path, "/api/") and
            !std.mem.startsWith(u8, path, "/v1/"))
        {
            if (try self.serveUi(request, arena, path)) {
                outcome.status = 200;
                return;
            }
        }

        util.respondError(request, .not_found, "not_found_error", "not found");
    }

    fn authorized(self: *Server, request: *const std.http.Server.Request) bool {
        if (self.config_store.load().gateway_key.len == 0) return true;
        const presented = util.presentedKey(request) orelse return false;
        return util.eqlConstantTime(presented, self.config_store.load().gateway_key);
    }

    fn readBody(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
    ) ![]const u8 {
        if (!request.head.method.requestHasBody()) return "";
        if (request.head.content_length == null and request.head.transfer_encoding == .none) return "";

        var buffer: [16 * 1024]u8 = undefined;
        const reader = try request.readerExpectContinue(&buffer);
        return try reader.allocRemaining(arena, .limited(self.config_store.load().max_body_bytes));
    }

    fn respondModels(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
    ) !void {
        var models = std.ArrayList(ModelEntry).empty;
        defer models.deinit(arena);

        try appendModel(arena, &models, "claude/cab/auto");
        try appendModel(arena, &models, "auto");

        for (self.config_store.load().routes) |route| {
            try appendModel(arena, &models, route.name);
            try appendModel(arena, &models, route.model);
        }
        for (self.config_store.load().groups) |group| {
            if (!group.enabled) continue;
            try appendModel(arena, &models, group.id);
            try appendModel(arena, &models, group.name);
        }
        for (self.config_store.load().providers) |provider| {
            if (!provider.enabled) continue;
            for (provider.models) |model| {
                try appendModel(arena, &models, model);
            }
        }
        // Magpie's found groups: a model more than one provider serves is
        // also asked as auto/<model>.
        for (self.config_store.load().providers) |provider| {
            if (!provider.enabled) continue;
            for (provider.models) |model| {
                var servers: usize = 0;
                for (self.config_store.load().providers) |other| {
                    if (!other.enabled) continue;
                    for (other.models) |candidate| {
                        if (std.mem.eql(u8, candidate, model)) {
                            servers += 1;
                            break;
                        }
                    }
                }
                if (servers >= 2) {
                    const id = try std.fmt.allocPrint(arena, "auto/{s}", .{model});
                    try appendModel(arena, &models, id);
                }
            }
        }

        const body = try std.json.Stringify.valueAlloc(arena, ModelList{
            .data = models.items,
            .first_id = if (models.items.len > 0) models.items[0].id else "",
            .last_id = if (models.items.len > 0) models.items[models.items.len - 1].id else "",
        }, .{});
        try util.respondJson(request, .ok, body);
    }

    fn serveUi(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        path: []const u8,
    ) !bool {
        const config = self.config_store.load();
        if (config.ui_dir.len == 0) return false;

        var relative = if (std.mem.eql(u8, path, "/")) "index.html" else std.mem.trimStart(u8, path, "/");
        if (relative.len == 0) relative = "index.html";
        if (std.mem.find(u8, relative, "..") != null) return false;

        if (try readUiFile(self.io, arena, config.ui_dir, relative)) |content| {
            try request.respond(content, .{
                .extra_headers = &.{
                    .{ .name = "content-type", .value = mimeType(relative) },
                    .{ .name = "cache-control", .value = if (std.mem.startsWith(u8, relative, "assets/")) "public, max-age=31536000, immutable" else "no-cache" },
                },
            });
            return true;
        }

        // SPA fallback: a client route without an extension gets index.html.
        if (std.mem.findScalar(u8, relative, '.') == null) {
            if (try readUiFile(self.io, arena, config.ui_dir, "index.html")) |content| {
                try request.respond(content, .{
                    .extra_headers = &.{
                        .{ .name = "content-type", .value = "text/html; charset=utf-8" },
                        .{ .name = "cache-control", .value = "no-cache" },
                    },
                });
                return true;
            }
        }
        return false;
    }

    fn handleProviders(self: *Server, request: *std.http.Server.Request, arena: std.mem.Allocator) !u16 {
        if (request.head.method == .POST) return self.handleProviderCreate(request, arena);
        if (request.head.method != .GET and request.head.method != .HEAD) {
            util.respondError(request, .method_not_allowed, "invalid_request_error", "expected GET or POST");
            return 405;
        }
        var providers = std.ArrayList(ProviderView).empty;
        for (self.config_store.load().providers) |provider| {
            try providers.append(arena, try providerView(arena, provider));
        }
        const out = struct { providers: []const ProviderView }{ .providers = providers.items };
        const body = try std.json.Stringify.valueAlloc(arena, out, .{});
        try util.respondJson(request, .ok, body);
        return 200;
    }

    fn handleGroupRoute(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        id: []const u8,
    ) !u16 {
        return switch (request.head.method) {
            .GET, .HEAD => self.handleGroup(request, arena, id),
            .PUT => self.handleGroupPut(request, arena, id),
            .DELETE => self.handleGroupDelete(request, arena, id),
            else => {
                util.respondError(request, .method_not_allowed, "invalid_request_error", "expected GET, PUT, or DELETE");
                return 405;
            },
        };
    }

    fn handleGroupCreate(self: *Server, request: *std.http.Server.Request, arena: std.mem.Allocator) !u16 {
        if (!self.config_store.writable) {
            util.respondError(request, .conflict, "read_only", "config is read-only");
            return 409;
        }
        const body = self.readBody(request, arena) catch return bodyError(request);
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .parse_numbers = false }) catch {
            util.respondError(request, .bad_request, "invalid_request_error", "invalid JSON");
            return 400;
        };
        const object = ir.asObject(value) orelse {
            util.respondError(request, .bad_request, "invalid_request_error", "group must be a JSON object");
            return 400;
        };
        const id = ir.getString(object, "id");
        if (id.len == 0) {
            util.respondError(request, .bad_request, "invalid_request_error", "group id is required");
            return 400;
        }

        var doc = try self.currentDoc(arena);
        var groups = try groupArray(arena, &doc);
        for (groups.items) |item| {
            if (item == .object and std.mem.eql(u8, ir.getString(item.object, "id"), id)) {
                util.respondError(request, .conflict, "conflict_error", "group already exists");
                return 409;
            }
        }
        try groups.append(value);
        try doc.object.put(arena, "groups", .{ .array = groups });
        _ = self.saveDoc(arena, doc) catch |err| return writeError(request, err);

        const group = config_mod.findGroup(self.config_store.load(), id) orelse {
            util.respondError(request, .internal_server_error, "api_error", "group not found after save");
            return 500;
        };
        const out = groupView(group.*);
        try util.respondJson(request, .created, try std.json.Stringify.valueAlloc(arena, out, .{}));
        return 201;
    }

    fn handleGroupPut(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        id: []const u8,
    ) !u16 {
        if (!self.config_store.writable) {
            util.respondError(request, .conflict, "read_only", "config is read-only");
            return 409;
        }
        const body = self.readBody(request, arena) catch return bodyError(request);
        var value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .parse_numbers = false }) catch {
            util.respondError(request, .bad_request, "invalid_request_error", "invalid JSON");
            return 400;
        };
        const object = switch (value) {
            .object => |*obj| obj,
            else => {
                util.respondError(request, .bad_request, "invalid_request_error", "group must be a JSON object");
                return 400;
            },
        };
        try object.put(arena, "id", .{ .string = id });

        var doc = try self.currentDoc(arena);
        var groups = try groupArray(arena, &doc);
        var found = false;
        for (groups.items, 0..) |item, index| {
            if (item == .object and std.mem.eql(u8, ir.getString(item.object, "id"), id)) {
                groups.items[index] = value;
                found = true;
                break;
            }
        }
        if (!found) {
            util.respondError(request, .not_found, "not_found_error", "group not found");
            return 404;
        }
        try doc.object.put(arena, "groups", .{ .array = groups });
        _ = self.saveDoc(arena, doc) catch |err| return writeError(request, err);

        const group = config_mod.findGroup(self.config_store.load(), id) orelse {
            util.respondError(request, .internal_server_error, "api_error", "group not found after save");
            return 500;
        };
        const out = groupView(group.*);
        try util.respondJson(request, .ok, try std.json.Stringify.valueAlloc(arena, out, .{}));
        return 200;
    }

    fn handleGroupDelete(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        id: []const u8,
    ) !u16 {
        if (!self.config_store.writable) {
            util.respondError(request, .conflict, "read_only", "config is read-only");
            return 409;
        }
        var doc = try self.currentDoc(arena);
        var groups = try groupArray(arena, &doc);
        var found = false;
        for (groups.items, 0..) |item, index| {
            if (item == .object and std.mem.eql(u8, ir.getString(item.object, "id"), id)) {
                _ = groups.orderedRemove(index);
                found = true;
                break;
            }
        }
        if (!found) {
            util.respondError(request, .not_found, "not_found_error", "group not found");
            return 404;
        }
        try doc.object.put(arena, "groups", .{ .array = groups });
        _ = self.saveDoc(arena, doc) catch |err| return writeError(request, err);
        try util.respondJson(request, .ok, try std.fmt.allocPrint(arena, "{{\"deleted\":true,\"id\":\"{s}\"}}", .{id}));
        return 200;
    }

    fn handleRouteRoute(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        name: []const u8,
    ) !u16 {
        if (request.head.method == .GET or request.head.method == .HEAD) {
            const route = config_mod.findRoute(self.config_store.load(), name) orelse {
                util.respondError(request, .not_found, "not_found_error", "route not found");
                return 404;
            };
            try util.respondJson(request, .ok, try std.json.Stringify.valueAlloc(arena, routeView(route.*), .{}));
            return 200;
        }
        if (!self.config_store.writable) {
            util.respondError(request, .conflict, "read_only", "config is read-only");
            return 409;
        }
        const body = self.readBody(request, arena) catch return bodyError(request);
        switch (request.head.method) {
            .PUT => {},
            .DELETE => {
                var doc = try self.currentDoc(arena);
                var routes = try routeArray(arena, &doc);
                var found = false;
                for (routes.items, 0..) |item, index| {
                    if (item == .object and std.mem.eql(u8, ir.getString(item.object, "name"), name)) {
                        _ = routes.orderedRemove(index);
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    util.respondError(request, .not_found, "not_found_error", "route not found");
                    return 404;
                }
                try doc.object.put(arena, "routes", .{ .array = routes });
                _ = self.saveDoc(arena, doc) catch |err| return writeError(request, err);
                try util.respondJson(request, .ok, try std.fmt.allocPrint(arena, "{{\"deleted\":true,\"name\":\"{s}\"}}", .{name}));
                return 200;
            },
            else => {
                util.respondError(request, .method_not_allowed, "invalid_request_error", "expected PUT or DELETE");
                return 405;
            },
        }
        if (body.len == 0) {
            util.respondError(request, .bad_request, "invalid_request_error", "route body is required");
            return 400;
        }
        var value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .parse_numbers = false }) catch {
            util.respondError(request, .bad_request, "invalid_request_error", "invalid JSON");
            return 400;
        };
        const object = switch (value) {
            .object => |*obj| obj,
            else => {
                util.respondError(request, .bad_request, "invalid_request_error", "route must be a JSON object");
                return 400;
            },
        };
        try object.put(arena, "name", .{ .string = name });

        var doc = try self.currentDoc(arena);
        var routes = try routeArray(arena, &doc);
        var found = false;
        for (routes.items, 0..) |item, index| {
            if (item == .object and std.mem.eql(u8, ir.getString(item.object, "name"), name)) {
                routes.items[index] = value;
                found = true;
                break;
            }
        }
        if (!found) {
            util.respondError(request, .not_found, "not_found_error", "route not found");
            return 404;
        }
        try doc.object.put(arena, "routes", .{ .array = routes });
        _ = self.saveDoc(arena, doc) catch |err| return writeError(request, err);
        const route = config_mod.findRoute(self.config_store.load(), name) orelse {
            util.respondError(request, .internal_server_error, "api_error", "route not found after save");
            return 500;
        };
        try util.respondJson(request, .ok, try std.json.Stringify.valueAlloc(arena, routeView(route.*), .{}));
        return 200;
    }

    fn handleRouteCreate(self: *Server, request: *std.http.Server.Request, arena: std.mem.Allocator) !u16 {
        if (!self.config_store.writable) {
            util.respondError(request, .conflict, "read_only", "config is read-only");
            return 409;
        }
        const body = self.readBody(request, arena) catch return bodyError(request);
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .parse_numbers = false }) catch {
            util.respondError(request, .bad_request, "invalid_request_error", "invalid JSON");
            return 400;
        };
        const object = ir.asObject(value) orelse {
            util.respondError(request, .bad_request, "invalid_request_error", "route must be a JSON object");
            return 400;
        };
        const name = ir.getString(object, "name");
        if (name.len == 0) {
            util.respondError(request, .bad_request, "invalid_request_error", "route name is required");
            return 400;
        }
        var doc = try self.currentDoc(arena);
        var routes = try routeArray(arena, &doc);
        for (routes.items) |item| {
            if (item == .object and std.mem.eql(u8, ir.getString(item.object, "name"), name)) {
                util.respondError(request, .conflict, "conflict_error", "route already exists");
                return 409;
            }
        }
        try routes.append(value);
        try doc.object.put(arena, "routes", .{ .array = routes });
        _ = self.saveDoc(arena, doc) catch |err| return writeError(request, err);
        const route = config_mod.findRoute(self.config_store.load(), name) orelse {
            util.respondError(request, .internal_server_error, "api_error", "route not found after save");
            return 500;
        };
        try util.respondJson(request, .created, try std.json.Stringify.valueAlloc(arena, routeView(route.*), .{}));
        return 201;
    }

    fn bodyError(request: *std.http.Server.Request) u16 {
        util.respondError(request, .bad_request, "invalid_request_error", "failed to read body");
        return 400;
    }

    fn handleProviderRoute(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        id: []const u8,
    ) !u16 {
        return switch (request.head.method) {
            .GET, .HEAD => self.handleProvider(request, arena, id),
            .PUT => self.handleProviderPut(request, arena, id),
            .DELETE => self.handleProviderDelete(request, arena, id),
            else => {
                util.respondError(request, .method_not_allowed, "invalid_request_error", "expected GET, PUT, or DELETE");
                return 405;
            },
        };
    }

    fn handleProviderCreate(self: *Server, request: *std.http.Server.Request, arena: std.mem.Allocator) !u16 {
        if (!self.config_store.writable) {
            util.respondError(request, .conflict, "read_only", "config is read-only");
            return 409;
        }
        const body = self.readBody(request, arena) catch {
            util.respondError(request, .bad_request, "invalid_request_error", "failed to read body");
            return 400;
        };
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{
            .parse_numbers = false,
        }) catch {
            util.respondError(request, .bad_request, "invalid_request_error", "invalid JSON");
            return 400;
        };
        const object = ir.asObject(value) orelse {
            util.respondError(request, .bad_request, "invalid_request_error", "provider must be a JSON object");
            return 400;
        };
        const id = ir.getString(object, "id");
        if (id.len == 0) {
            util.respondError(request, .bad_request, "invalid_request_error", "provider id is required");
            return 400;
        }

        var doc = try self.currentDoc(arena);
        var providers = try providerArray(arena, &doc);
        for (providers.items) |item| {
            if (item == .object and std.mem.eql(u8, ir.getString(item.object, "id"), id)) {
                util.respondError(request, .conflict, "conflict_error", "provider already exists");
                return 409;
            }
        }
        try providers.append(value);
        try doc.object.put(arena, "providers", .{ .array = providers });

        const config = self.saveDoc(arena, doc) catch |err| {
            return writeError(request, err);
        };
        _ = config;
        const provider = config_mod.findProvider(self.config_store.load(), id) orelse {
            util.respondError(request, .internal_server_error, "api_error", "provider not found after save");
            return 500;
        };
        const out = try providerView(arena, provider.*);
        try util.respondJson(request, .created, try std.json.Stringify.valueAlloc(arena, out, .{}));
        return 201;
    }

    fn handleProviderPut(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        id: []const u8,
    ) !u16 {
        if (!self.config_store.writable) {
            util.respondError(request, .conflict, "read_only", "config is read-only");
            return 409;
        }
        const body = self.readBody(request, arena) catch {
            util.respondError(request, .bad_request, "invalid_request_error", "failed to read body");
            return 400;
        };
        var value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{
            .parse_numbers = false,
        }) catch {
            util.respondError(request, .bad_request, "invalid_request_error", "invalid JSON");
            return 400;
        };
        const object = switch (value) {
            .object => |*obj| obj,
            else => {
                util.respondError(request, .bad_request, "invalid_request_error", "provider must be a JSON object");
                return 400;
            },
        };
        try object.put(arena, "id", .{ .string = id });

        var doc = try self.currentDoc(arena);
        var providers = try providerArray(arena, &doc);
        var found = false;
        for (providers.items, 0..) |item, index| {
            if (item == .object and std.mem.eql(u8, ir.getString(item.object, "id"), id)) {
                providers.items[index] = value;
                found = true;
                break;
            }
        }
        if (!found) {
            util.respondError(request, .not_found, "not_found_error", "provider not found");
            return 404;
        }
        try doc.object.put(arena, "providers", .{ .array = providers });

        const config = self.saveDoc(arena, doc) catch |err| {
            return writeError(request, err);
        };
        _ = config;
        const provider = config_mod.findProvider(self.config_store.load(), id) orelse {
            util.respondError(request, .internal_server_error, "api_error", "provider not found after save");
            return 500;
        };
        const out = try providerView(arena, provider.*);
        try util.respondJson(request, .ok, try std.json.Stringify.valueAlloc(arena, out, .{}));
        return 200;
    }

    fn handleProviderDelete(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        id: []const u8,
    ) !u16 {
        if (!self.config_store.writable) {
            util.respondError(request, .conflict, "read_only", "config is read-only");
            return 409;
        }
        var doc = try self.currentDoc(arena);
        var providers = try providerArray(arena, &doc);
        var found = false;
        for (providers.items, 0..) |item, index| {
            if (item == .object and std.mem.eql(u8, ir.getString(item.object, "id"), id)) {
                _ = providers.orderedRemove(index);
                found = true;
                break;
            }
        }
        if (!found) {
            util.respondError(request, .not_found, "not_found_error", "provider not found");
            return 404;
        }
        try doc.object.put(arena, "providers", .{ .array = providers });

        _ = self.saveDoc(arena, doc) catch |err| {
            return writeError(request, err);
        };
        const body = try std.fmt.allocPrint(arena, "{{\"deleted\":true,\"id\":\"{s}\"}}", .{id});
        try util.respondJson(request, .ok, body);
        return 200;
    }

    fn currentDoc(self: *Server, arena: std.mem.Allocator) !std.json.Value {
        const json = try std.json.Stringify.valueAlloc(arena, self.config_store.load().*, .{});
        return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{
            .parse_numbers = false,
        }) catch error.InvalidJson;
    }

    fn saveDoc(self: *Server, arena: std.mem.Allocator, doc: std.json.Value) !*const config_mod.Config {
        const json = try std.json.Stringify.valueAlloc(arena, doc, .{});
        const parsed = config_mod.parse(self.config_store.allocator, json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidConfig,
        };
        // `Parsed.value` lives inside the local `Parsed`; the store needs a
        // heap-stable Config. Its strings stay in the parsed arena, which is
        // intentionally kept for process life.
        const snapshot = self.config_store.allocator.create(config_mod.Config) catch return error.OutOfMemory;
        snapshot.* = parsed.value;
        try self.config_store.replace(snapshot, json);
        return snapshot;
    }

    fn handleProvider(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        id: []const u8,
    ) !u16 {
        if (request.head.method != .GET and request.head.method != .HEAD) {
            util.respondError(request, .method_not_allowed, "invalid_request_error", "expected GET");
            return 405;
        }
        const provider = config_mod.findProvider(self.config_store.load(), id) orelse {
            util.respondError(request, .not_found, "not_found_error", "provider not found");
            return 404;
        };
        const out = try providerView(arena, provider.*);
        const body = try std.json.Stringify.valueAlloc(arena, out, .{});
        try util.respondJson(request, .ok, body);
        return 200;
    }

    fn handleGroups(self: *Server, request: *std.http.Server.Request, arena: std.mem.Allocator) !u16 {
        if (request.head.method == .POST) return self.handleGroupCreate(request, arena);
        if (request.head.method != .GET and request.head.method != .HEAD) {
            util.respondError(request, .method_not_allowed, "invalid_request_error", "expected GET or POST");
            return 405;
        }
        var groups = std.ArrayList(GroupView).empty;
        for (self.config_store.load().groups) |group| {
            try groups.append(arena, groupView(group));
        }
        const out = struct { groups: []const GroupView }{ .groups = groups.items };
        const body = try std.json.Stringify.valueAlloc(arena, out, .{});
        try util.respondJson(request, .ok, body);
        return 200;
    }

    fn handleGroup(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        id: []const u8,
    ) !u16 {
        if (request.head.method != .GET and request.head.method != .HEAD) {
            util.respondError(request, .method_not_allowed, "invalid_request_error", "expected GET");
            return 405;
        }
        const group = config_mod.findGroup(self.config_store.load(), id) orelse {
            util.respondError(request, .not_found, "not_found_error", "group not found");
            return 404;
        };
        const out = groupView(group.*);
        const body = try std.json.Stringify.valueAlloc(arena, out, .{});
        try util.respondJson(request, .ok, body);
        return 200;
    }

    fn handleRoutes(self: *Server, request: *std.http.Server.Request, arena: std.mem.Allocator) !u16 {
        if (request.head.method == .POST) return self.handleRouteCreate(request, arena);
        if (request.head.method != .GET and request.head.method != .HEAD) {
            util.respondError(request, .method_not_allowed, "invalid_request_error", "expected GET or POST");
            return 405;
        }
        var routes = std.ArrayList(RouteView).empty;
        for (self.config_store.load().routes) |route| {
            try routes.append(arena, .{
                .name = route.name,
                .provider = route.provider,
                .model = route.model,
                .group = route.group,
                .match = route.match,
                .fallback = route.fallback,
            });
        }
        const out = struct { routes: []const RouteView }{ .routes = routes.items };
        const body = try std.json.Stringify.valueAlloc(arena, out, .{});
        try util.respondJson(request, .ok, body);
        return 200;
    }

    fn handleGateway(self: *Server, request: *std.http.Server.Request, arena: std.mem.Allocator) !u16 {
        if (request.head.method != .GET and request.head.method != .HEAD) {
            util.respondError(request, .method_not_allowed, "invalid_request_error", "expected GET");
            return 405;
        }
        const out = GatewayView{
            .host = self.config_store.load().host,
            .port = self.config_store.load().port,
            .version = version,
            .providers = self.config_store.load().providers.len,
            .groups = self.config_store.load().groups.len,
            .routes = self.config_store.load().routes.len,
        };
        const body = try std.json.Stringify.valueAlloc(arena, out, .{});
        try util.respondJson(request, .ok, body);
        return 200;
    }

    fn handleLogs(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        target: []const u8,
    ) !u16 {
        if (request.head.method == .DELETE) {
            const deleted = try self.store.clear();
            const body = try std.fmt.allocPrint(arena, "{{\"deleted\":{d}}}", .{deleted});
            try util.respondJson(request, .ok, body);
            return 200;
        }
        if (request.head.method != .GET and request.head.method != .HEAD) {
            util.respondError(request, .method_not_allowed, "invalid_request_error", "expected GET or DELETE");
            return 405;
        }

        const result = try self.store.query(arena, .{
            .agent = try util.queryParam(arena, target, "agent"),
            .provider = try util.queryParam(arena, target, "provider"),
            .model = try util.queryParam(arena, target, "model"),
            .status = try util.queryParam(arena, target, "status"),
            .page = try intParam(arena, target, "page", 1),
            .per_page = try intParam(arena, target, "per_page", 20),
        });

        const body = try std.json.Stringify.valueAlloc(arena, result, .{});
        try util.respondJson(request, .ok, body);
        return 200;
    }

    fn handleUsage(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        target: []const u8,
    ) !u16 {
        if (request.head.method != .GET and request.head.method != .HEAD) {
            util.respondError(request, .method_not_allowed, "invalid_request_error", "expected GET");
            return 405;
        }

        const range_text = (try util.queryParam(arena, target, "range")) orelse "month";
        const summary = try self.store.summary(arena, store_mod.Range.parse(range_text));

        const out = UsageOut{
            .total_requests = summary.total.requests,
            .total_input_tokens = summary.total.input_tokens + summary.total.cache_read_tokens + summary.total.cache_creation_tokens,
            .total_output_tokens = summary.total.output_tokens,
            .total_cost_usd = summary.total.cost_usd,
            .by_provider = try usageMapValue(arena, summary.by_provider),
            .by_model = try usageMapValue(arena, summary.by_model),
            .by_agent = try usageMapValue(arena, summary.by_agent),
        };
        const body = try std.json.Stringify.valueAlloc(arena, out, .{});
        try util.respondJson(request, .ok, body);
        return 200;
    }

    fn handleUsageRecords(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
        target: []const u8,
    ) !u16 {
        if (request.head.method != .GET and request.head.method != .HEAD) {
            util.respondError(request, .method_not_allowed, "invalid_request_error", "expected GET");
            return 405;
        }
        const range_text = (try util.queryParam(arena, target, "range")) orelse "month";
        const range = store_mod.Range.parse(range_text);
        var cutoff_buffer: [10]u8 = undefined;
        const cutoff = store_mod.cutoffDate(self.io, range, &cutoff_buffer);
        const page = try intParam(arena, target, "page", 1);
        const per_page = try intParam(arena, target, "per_page", 50);

        const result = try self.store.query(arena, .{
            .since = cutoff,
            .page = page,
            .per_page = per_page,
        });

        var records = std.ArrayList(UsageRecordView).empty;
        for (result.data) |record| {
            try records.append(arena, .{
                .id = record.id,
                .timestamp = record.timestamp,
                .provider_id = record.provider,
                .model_id = record.model,
                .service_provider_id = record.provider,
                .agent_id = record.agent,
                .input_tokens = record.input_tokens,
                .output_tokens = record.output_tokens,
                .cache_read_tokens = record.cache_read_tokens,
                .cache_creation_tokens = record.cache_creation_tokens,
                .cost_usd = record.cost_usd,
                .request_id = record.id,
            });
        }
        const out = struct { data: []const UsageRecordView, total: i64 }{
            .data = records.items,
            .total = result.total,
        };
        try util.respondJson(request, .ok, try std.json.Stringify.valueAlloc(arena, out, .{}));
        return 200;
    }

    fn handleDashboard(
        self: *Server,
        request: *std.http.Server.Request,
        arena: std.mem.Allocator,
    ) !u16 {
        if (request.head.method != .GET and request.head.method != .HEAD) {
            util.respondError(request, .method_not_allowed, "invalid_request_error", "expected GET");
            return 405;
        }

        const stats = try self.store.stats(arena);
        const recent = try self.store.query(arena, .{ .per_page = 5 });

        var active_providers: i64 = 0;
        var active_models: i64 = 0;
        for (self.config_store.load().providers) |provider| {
            if (!provider.enabled) continue;
            if (provider.api_key.len == 0 and !std.mem.eql(u8, provider.id, "provider-ollama")) continue;
            active_providers += 1;
            active_models += @intCast(provider.models.len);
        }

        const out = DashboardOut{
            .total_requests = stats.total.requests,
            .total_tokens = stats.total.totalTokens(),
            .active_providers = active_providers,
            .active_models = active_models,
            .recent_requests = recent.data,
            .requests_by_provider = try countMapValue(arena, stats.by_provider),
            .requests_by_model = try countMapValue(arena, stats.by_model),
        };
        const body = try std.json.Stringify.valueAlloc(arena, out, .{});
        try util.respondJson(request, .ok, body);
        return 200;
    }
};

fn providerView(arena: std.mem.Allocator, provider: config_mod.Provider) !ProviderView {
    var keys = std.ArrayList(KeyView).empty;
    for (provider.keys) |key| {
        try keys.append(arena, .{
            .name = key.name,
            .off = key.off,
            .protocol = key.protocol,
            .weight = key.weight,
        });
    }
    return .{
        .id = provider.id,
        .name = if (provider.name.len > 0) provider.name else provider.id,
        .kind = provider.kind,
        .base_url = provider.base_url,
        .endpoints = provider.endpoints,
        .auth = provider.auth,
        .enabled = provider.enabled,
        .models = provider.models,
        .keys = keys.items,
    };
}

fn routeView(route: config_mod.Route) RouteView {
    return .{
        .name = route.name,
        .provider = route.provider,
        .model = route.model,
        .group = route.group,
        .match = route.match,
        .fallback = route.fallback,
    };
}

fn groupView(group: config_mod.Group) GroupView {
    return .{
        .id = group.id,
        .name = if (group.name.len > 0) group.name else group.id,
        .strategy = group.strategy,
        .members = group.members,
        .weights = group.weights,
        .pick = group.pick,
        .sink = group.sink,
        .first_token = group.first_token,
        .patience = group.patience,
        .enabled = group.enabled,
    };
}

fn groupArray(arena: std.mem.Allocator, doc: *std.json.Value) !std.json.Array {
    if (doc.* == .object) {
        if (doc.object.get("groups")) |value| {
            if (value == .array) return value.array;
        }
    }
    return std.json.Array.init(arena);
}

fn routeArray(arena: std.mem.Allocator, doc: *std.json.Value) !std.json.Array {
    if (doc.* == .object) {
        if (doc.object.get("routes")) |value| {
            if (value == .array) return value.array;
        }
    }
    return std.json.Array.init(arena);
}

fn readUiFile(
    io: std.Io,
    arena: std.mem.Allocator,
    dir: []const u8,
    relative: []const u8,
) !?[]u8 {
    const full = try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/\\"), relative });
    var file = if (std.fs.path.isAbsolute(full))
        std.Io.Dir.openFileAbsolute(io, full, .{}) catch return null
    else
        std.Io.Dir.cwd().openFile(io, full, .{}) catch return null;
    defer file.close(io);

    var buffer: [16 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return reader.interface.allocRemaining(arena, .limited(64 * 1024 * 1024)) catch null;
}

fn mimeType(path: []const u8) []const u8 {
    const table = .{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".js", "text/javascript; charset=utf-8" },
        .{ ".mjs", "text/javascript; charset=utf-8" },
        .{ ".css", "text/css; charset=utf-8" },
        .{ ".json", "application/json" },
        .{ ".svg", "image/svg+xml" },
        .{ ".png", "image/png" },
        .{ ".jpg", "image/jpeg" },
        .{ ".jpeg", "image/jpeg" },
        .{ ".webp", "image/webp" },
        .{ ".ico", "image/x-icon" },
        .{ ".woff", "font/woff" },
        .{ ".woff2", "font/woff2" },
        .{ ".ttf", "font/ttf" },
        .{ ".map", "application/json" },
        .{ ".txt", "text/plain; charset=utf-8" },
    };
    inline for (table) |entry| {
        if (std.mem.endsWith(u8, path, entry[0])) return entry[1];
    }
    return "application/octet-stream";
}

fn providerArray(arena: std.mem.Allocator, doc: *std.json.Value) !std.json.Array {
    if (doc.* == .object) {
        if (doc.object.get("providers")) |value| {
            if (value == .array) return value.array;
        }
    }
    return std.json.Array.init(arena);
}

fn writeError(request: *std.http.Server.Request, err: anyerror) u16 {
    return switch (err) {
        error.ReadOnly => blk: {
            util.respondError(request, .conflict, "read_only", "config is read-only");
            break :blk 409;
        },
        error.InvalidConfig => blk: {
            util.respondError(request, .bad_request, "invalid_config", "config validation failed");
            break :blk 400;
        },
        else => blk: {
            util.respondError(request, .internal_server_error, "api_error", "failed to save config");
            break :blk 500;
        },
    };
}

fn statusAfterError(request: *std.http.Server.Request, status: u16) u16 {
    util.respondError(request, util.statusFromCode(status), "api_error", "internal error");
    return status;
}

fn intParam(
    arena: std.mem.Allocator,
    target: []const u8,
    name: []const u8,
    default: i64,
) !i64 {
    const value = (try util.queryParam(arena, target, name)) orelse return default;
    if (value.len == 0) return default;
    return std.fmt.parseInt(i64, value, 10) catch default;
}

fn usageMapValue(
    arena: std.mem.Allocator,
    views: []const store_mod.BucketView,
) !std.json.Value {
    var map: std.json.ObjectMap = .empty;
    for (views) |view| {
        var item: std.json.ObjectMap = .empty;
        try item.put(arena, "requests", .{ .integer = view.agg.requests });
        try item.put(arena, "input_tokens", .{ .integer = view.agg.input_tokens + view.agg.cache_read_tokens + view.agg.cache_creation_tokens });
        try item.put(arena, "output_tokens", .{ .integer = view.agg.output_tokens });
        try item.put(arena, "cost_usd", .{ .float = view.agg.cost_usd });
        try map.put(arena, view.key, .{ .object = item });
    }
    return .{ .object = map };
}

fn countMapValue(
    arena: std.mem.Allocator,
    views: []const store_mod.BucketView,
) !std.json.Value {
    var map: std.json.ObjectMap = .empty;
    for (views) |view| {
        try map.put(arena, view.key, .{ .integer = view.agg.requests });
    }
    return .{ .object = map };
}

fn appendModel(
    arena: std.mem.Allocator,
    models: *std.ArrayList(ModelEntry),
    id: []const u8,
) !void {
    for (models.items) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return;
    }
    if (models.items.len >= 256) return;
    const owned = try arena.dupe(u8, id);
    try models.append(arena, .{
        .id = owned,
        .display_name = owned,
    });
}

fn isGatewayPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "/v1/messages") or
        std.mem.eql(u8, path, "/v1/messages/count_tokens") or
        std.mem.eql(u8, path, "/v1/chat/completions") or
        std.mem.eql(u8, path, "/v1/responses");
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

test "gateway paths" {
    try std.testing.expect(isGatewayPath("/v1/messages"));
    try std.testing.expect(isGatewayPath("/v1/messages/count_tokens"));
    try std.testing.expect(isGatewayPath("/v1/chat/completions"));
    try std.testing.expect(isGatewayPath("/v1/responses"));
    try std.testing.expect(!isGatewayPath("/v1/models"));
    try std.testing.expect(!isGatewayPath("/v2/messages"));
}
