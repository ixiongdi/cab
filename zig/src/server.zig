//! HTTP/1.1 front door: routing, auth, model discovery, and request logging.

const std = @import("std");
const config_mod = @import("config.zig");
const gateway_mod = @import("gateway.zig");
const logger_mod = @import("logger.zig");
const util = @import("util.zig");

pub const version = "0.1.0";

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

pub const Server = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    config: *const config_mod.Config,
    gateway: gateway_mod.Gateway,
    logger: *logger_mod.Logger,

    pub fn run(self: *Server) !void {
        const address = try std.Io.net.IpAddress.parse(self.config.host, self.config.port);
        var listener = try address.listen(self.io, .{
            .mode = .stream,
            .reuse_address = true,
        });
        defer listener.deinit(self.io);

        std.log.info("cabz {s} listening on http://{s}:{d}", .{
            version,
            self.config.host,
            self.config.port,
        });
        if (self.config.gateway_key.len == 0) {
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

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // The head buffer is invalidated as soon as the request body is read,
        // so keep our own copy for routing and logging.
        const target = try arena.dupe(u8, request.head.target);
        const path = util.pathOf(target);
        var outcome: gateway_mod.Outcome = .{ .status = 404 };

        defer {
            const finished = std.Io.Timestamp.now(self.io, .awake);
            const elapsed_ms = started.durationTo(finished).toMilliseconds();
            var ts_buffer: [32]u8 = undefined;
            self.logger.write(.{
                .ts = util.nowIso(self.io, &ts_buffer),
                .method = @tagName(request.head.method),
                .path = target,
                .model = outcome.model,
                .provider = outcome.provider,
                .status = outcome.status,
                .duration_ms = elapsed_ms,
                .bytes_in = outcome.bytes_in,
                .stream = outcome.stream,
            });
        }

        if (request.head.method == .OPTIONS) {
            try request.respond("", .{
                .status = .no_content,
                .extra_headers = &util.cors_headers,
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

        if (std.mem.eql(u8, path, "/v1/models") and
            (request.head.method == .GET or request.head.method == .HEAD))
        {
            if (!self.authorized(request)) {
                outcome.status = 401;
                util.respondError(request, .unauthorized, "authentication_error", "invalid gateway key");
                return;
            }
            try self.respondModels(request, arena);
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

            const body = self.readBody(request, arena) catch |err| {
                const status: std.http.Status = switch (err) {
                    error.StreamTooLong => .payload_too_large,
                    else => .bad_request,
                };
                outcome.status = @intCast(@backingInt(status));
                util.respondError(request, status, "invalid_request_error", "failed to read request body");
                return;
            };

            outcome = self.gateway.handle(request, path, body, snap, arena);
            return;
        }

        util.respondError(request, .not_found, "not_found_error", "not found");
    }

    fn authorized(self: *Server, request: *const std.http.Server.Request) bool {
        if (self.config.gateway_key.len == 0) return true;
        const presented = util.presentedKey(request) orelse return false;
        return util.eqlConstantTime(presented, self.config.gateway_key);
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
        return try reader.allocRemaining(arena, .limited(self.config.max_body_bytes));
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

        for (self.config.routes) |route| {
            try appendModel(arena, &models, route.name);
            try appendModel(arena, &models, route.model);
        }
        for (self.config.providers) |provider| {
            if (!provider.enabled) continue;
            for (provider.models) |model| {
                try appendModel(arena, &models, model);
            }
        }

        const body = try std.json.Stringify.valueAlloc(arena, ModelList{
            .data = models.items,
            .first_id = if (models.items.len > 0) models.items[0].id else "",
            .last_id = if (models.items.len > 0) models.items[models.items.len - 1].id else "",
        }, .{});
        try util.respondJson(request, .ok, body);
    }
};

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
