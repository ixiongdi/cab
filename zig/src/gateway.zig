//! Model selection and upstream proxying.
//!
//! MVP scope: same-protocol passthrough (Anthropic -> Anthropic,
//! OpenAI -> OpenAI) with SSE streaming. Cross-protocol translation is a later
//! milestone and returns 501 for now.

const std = @import("std");
const config_mod = @import("config.zig");
const usage_mod = @import("usage.zig");
const util = @import("util.zig");

const Config = config_mod.Config;
const Provider = config_mod.Provider;

pub const Selection = struct {
    provider: *const Provider,
    model: []const u8,
};

pub const Outcome = struct {
    status: u16,
    provider: []const u8 = "",
    model: []const u8 = "",
    stream: bool = false,
    bytes_in: usize = 0,
    error_message: ?[]const u8 = null,
    usage: usage_mod.Usage = .{},
};

pub const SelectError = error{
    NoProviders,
    ProviderDisabled,
    ModelNotFound,
};

pub const Gateway = struct {
    allocator: std.mem.Allocator,
    config: *const Config,
    client: *std.http.Client,

    pub fn init(
        allocator: std.mem.Allocator,
        config: *const Config,
        client: *std.http.Client,
    ) Gateway {
        return .{
            .allocator = allocator,
            .config = config,
            .client = client,
        };
    }

    /// Handle `/v1/messages`, `/v1/chat/completions`, or `/v1/responses`.
    /// Returns the HTTP status written to the downstream client.
    pub fn handle(
        self: *Gateway,
        req: *std.http.Server.Request,
        path: []const u8,
        body: []const u8,
        headers: util.HeaderSnapshot,
        arena: std.mem.Allocator,
    ) Outcome {
        var parsed = std.json.parseFromSlice(std.json.Value, arena, body, .{
            .parse_numbers = false,
        }) catch {
            util.respondError(req, .bad_request, "invalid_request_error", "request body must be a JSON object");
            return .{ .status = 400, .bytes_in = body.len, .error_message = "request body must be a JSON object" };
        };
        defer parsed.deinit();

        const object = switch (parsed.value) {
            .object => |*obj| obj,
            else => {
                util.respondError(req, .bad_request, "invalid_request_error", "request body must be a JSON object");
                return .{ .status = 400, .bytes_in = body.len };
            },
        };

        const requested_model = if (object.get("model")) |value| switch (value) {
            .string => |model| model,
            else => "",
        } else "";
        const is_stream = if (object.get("stream")) |value| switch (value) {
            .bool => |stream| stream,
            else => false,
        } else false;

        const selection = select(self.config, requested_model) catch |err| {
            const message = switch (err) {
                error.NoProviders => "no enabled providers configured",
                error.ProviderDisabled => "selected provider is disabled",
                error.ModelNotFound => "no provider or route matches the requested model",
            };
            util.respondError(req, .not_found, "model_not_found", message);
            return .{ .status = 404, .bytes_in = body.len, .error_message = message };
        };

        if (!protocolMatches(selection.provider.kind, path)) {
            util.respondError(
                req,
                .not_implemented,
                "not_implemented_error",
                "cross-protocol translation is not implemented in the Zig MVP yet",
            );
            return .{ .status = 501, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = body.len };
        }

        // Rewrite `model` to the concrete upstream id selected by the route.
        // The rest of the JSON document is preserved (numbers stay raw).
        var upstream_body = body;
        if (!std.mem.eql(u8, requested_model, selection.model)) {
            object.put(arena, "model", .{ .string = selection.model }) catch {
                util.respondError(req, .internal_server_error, "api_error", "out of memory");
                return .{ .status = 500, .bytes_in = body.len };
            };
            upstream_body = std.json.Stringify.valueAlloc(arena, parsed.value, .{}) catch {
                util.respondError(req, .internal_server_error, "api_error", "out of memory");
                return .{ .status = 500, .bytes_in = body.len };
            };
        }

        const upstream_url = joinUrl(arena, selection.provider.base_url, path) catch {
            util.respondError(req, .internal_server_error, "api_error", "out of memory");
            return .{ .status = 500, .bytes_in = body.len };
        };

        const upstream_headers = buildHeaders(arena, headers, selection.provider) catch {
            util.respondError(req, .internal_server_error, "api_error", "out of memory");
            return .{ .status = 500, .bytes_in = body.len };
        };

        const uri = std.Uri.parse(upstream_url) catch {
            util.respondError(req, .internal_server_error, "api_error", "invalid provider base_url");
            return .{ .status = 500, .bytes_in = body.len };
        };

        var upstream_req = self.client.request(.POST, uri, .{
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
            .extra_headers = upstream_headers,
        }) catch |err| {
            std.log.warn("upstream connect failed: {t}", .{err});
            util.respondError(req, .bad_gateway, "api_error", "failed to reach upstream provider");
            return .{ .status = 502, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = body.len, .error_message = "failed to reach upstream provider" };
        };
        defer upstream_req.deinit();

        upstream_req.sendBodyComplete(@constCast(upstream_body)) catch |err| {
            std.log.warn("upstream send failed: {t}", .{err});
            util.respondError(req, .bad_gateway, "api_error", "failed to send request to upstream provider");
            return .{ .status = 502, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = body.len, .error_message = "failed to send request to upstream provider" };
        };

        var head_buffer: [16 * 1024]u8 = undefined;
        var response = upstream_req.receiveHead(&head_buffer) catch |err| {
            std.log.warn("upstream response failed: {t}", .{err});
            util.respondError(req, .bad_gateway, "api_error", "invalid response from upstream provider");
            return .{ .status = 502, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = body.len, .error_message = "invalid response from upstream provider" };
        };

        const status_code: u16 = @intCast(@backingInt(response.head.status));
        const status = util.statusFromCode(status_code);
        const content_type = response.head.content_type orelse
            if (is_stream) "text/event-stream" else "application/json";

        if (is_stream or std.mem.startsWith(u8, content_type, "text/event-stream")) {
            return self.streamUpstream(req, &response, status, content_type, selection, is_stream, body.len, arena);
        }

        const upstream_response_body = blk: {
            var transfer_buffer: [16 * 1024]u8 = undefined;
            const reader = response.reader(&transfer_buffer);
            break :blk reader.allocRemaining(arena, .limited(self.config.max_body_bytes)) catch |err| {
                std.log.warn("upstream body read failed: {t}", .{err});
                util.respondError(req, .bad_gateway, "api_error", "failed to read upstream response");
                return .{ .status = 502, .provider = selection.provider.id, .model = selection.model, .stream = false, .bytes_in = body.len };
            };
        };

        const used = usage_mod.fromJson(arena, upstream_response_body);

        var header_storage: [4]std.http.Header = undefined;
        header_storage[0] = .{ .name = "content-type", .value = content_type };
        header_storage[1] = .{ .name = "x-cab-provider", .value = selection.provider.id };
        header_storage[2] = .{ .name = "x-cab-model", .value = selection.model };
        header_storage[3] = .{ .name = "access-control-allow-origin", .value = "*" };

        req.respond(upstream_response_body, .{
            .status = status,
            .extra_headers = &header_storage,
        }) catch |err| {
            std.log.debug("downstream write failed: {t}", .{err});
            return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = false, .bytes_in = body.len, .usage = used };
        };
        return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = false, .bytes_in = body.len, .usage = used };
    }

    fn streamUpstream(
        self: *Gateway,
        req: *std.http.Server.Request,
        response: *std.http.Client.Response,
        status: std.http.Status,
        content_type: []const u8,
        selection: Selection,
        is_stream: bool,
        bytes_in: usize,
        arena: std.mem.Allocator,
    ) Outcome {
        _ = self;

        const status_code: u16 = @intCast(@backingInt(status));

        var header_storage: [5]std.http.Header = undefined;
        header_storage[0] = .{ .name = "content-type", .value = content_type };
        header_storage[1] = .{ .name = "cache-control", .value = "no-cache" };
        header_storage[2] = .{ .name = "x-cab-provider", .value = selection.provider.id };
        header_storage[3] = .{ .name = "x-cab-model", .value = selection.model };
        header_storage[4] = .{ .name = "access-control-allow-origin", .value = "*" };

        var body_buffer: [16 * 1024]u8 = undefined;
        var body_writer = req.respondStreaming(&body_buffer, .{
            .respond_options = .{
                .status = status,
                .extra_headers = &header_storage,
            },
        }) catch |err| {
            std.log.debug("downstream streaming head failed: {t}", .{err});
            return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = true, .bytes_in = bytes_in };
        };

        var transfer_buffer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buffer);
        var chunk: [16 * 1024]u8 = undefined;
        var usage_parser: usage_mod.StreamParser = .{};

        while (true) {
            const n = reader.readSliceShort(&chunk) catch |err| {
                std.log.debug("upstream stream read ended: {t}", .{err});
                break;
            };
            if (n == 0) break;

            usage_parser.feed(arena, chunk[0..n]);
            body_writer.writer.writeAll(chunk[0..n]) catch {
                // Downstream went away; stop pulling from upstream.
                return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .usage = usage_parser.finish(arena) };
            };
            body_writer.flush() catch {
                return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .usage = usage_parser.finish(arena) };
            };
        }

        body_writer.end() catch {};
        return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .usage = usage_parser.finish(arena) };
    }
};

fn protocolMatches(kind: config_mod.ProviderKind, path: []const u8) bool {
    return switch (kind) {
        .anthropic => std.mem.eql(u8, path, "/v1/messages") or
            std.mem.eql(u8, path, "/v1/messages/count_tokens"),
        .openai => std.mem.eql(u8, path, "/v1/chat/completions"),
        .openai_responses => std.mem.eql(u8, path, "/v1/responses"),
    };
}

fn joinUrl(arena: std.mem.Allocator, base_url: []const u8, path: []const u8) ![]u8 {
    const base = std.mem.trimEnd(u8, base_url, "/");
    // Accept both `https://host` and `https://host/v1` as base URLs without
    // duplicating the version prefix.
    const suffix = if (std.mem.endsWith(u8, base, "/v1") and std.mem.startsWith(u8, path, "/v1/"))
        path[3..]
    else
        path;
    return std.fmt.allocPrint(arena, "{s}{s}", .{ base, suffix });
}

fn buildHeaders(
    arena: std.mem.Allocator,
    snapshot: util.HeaderSnapshot,
    provider: *const Provider,
) ![]std.http.Header {
    var headers = std.ArrayList(std.http.Header).empty;
    errdefer headers.deinit(arena);

    try headers.append(arena, .{ .name = "content-type", .value = "application/json" });
    try headers.append(arena, .{ .name = "accept", .value = "text/event-stream, application/json" });

    if (snapshot.user_agent) |value| {
        try headers.append(arena, .{ .name = "user-agent", .value = value });
    } else {
        try headers.append(arena, .{ .name = "user-agent", .value = "cabz/0.1.0" });
    }

    if (snapshot.anthropic_version) |value| {
        try headers.append(arena, .{ .name = "anthropic-version", .value = value });
    } else if (provider.kind == .anthropic) {
        try headers.append(arena, .{ .name = "anthropic-version", .value = "2023-06-01" });
    }

    if (snapshot.anthropic_beta) |value| {
        try headers.append(arena, .{ .name = "anthropic-beta", .value = value });
    }
    if (snapshot.openai_beta) |value| {
        try headers.append(arena, .{ .name = "openai-beta", .value = value });
    }

    const auth_mode = switch (provider.auth) {
        .auto => if (provider.kind == .anthropic) config_mod.Auth.x_api_key else config_mod.Auth.bearer,
        else => provider.auth,
    };
    switch (auth_mode) {
        .x_api_key => try headers.append(arena, .{
            .name = "x-api-key",
            .value = provider.api_key,
        }),
        .bearer => {
            const value = try std.fmt.allocPrint(arena, "Bearer {s}", .{provider.api_key});
            try headers.append(arena, .{ .name = "authorization", .value = value });
        },
        .auto => unreachable,
    }

    for (provider.headers) |header| {
        try headers.append(arena, .{ .name = header.name, .value = header.value });
    }

    return headers.items;
}

pub fn select(config: *const Config, requested: []const u8) SelectError!Selection {
    if (config.providers.len == 0) return error.NoProviders;

    const model = std.mem.trim(u8, requested, " \t\r\n");

    if (isAuto(model)) {
        if (config_mod.findRoute(config, "auto")) |route| return fromRoute(config, route);
        if (config.routes.len > 0) return fromRoute(config, &config.routes[0]);
        return firstEnabled(config);
    }

    if (config_mod.findRoute(config, model)) |route| return fromRoute(config, route);

    for (config.providers) |*provider| {
        if (!provider.enabled) continue;
        for (provider.models) |candidate| {
            if (std.mem.eql(u8, candidate, model)) {
                return .{ .provider = provider, .model = model };
            }
        }
    }

    // "<provider-id>/<model>" prefix.
    if (std.mem.findScalar(u8, model, '/')) |slash| {
        if (slash > 0 and slash + 1 < model.len) {
            if (config_mod.findProvider(config, model[0..slash])) |provider| {
                if (provider.enabled) {
                    return .{ .provider = provider, .model = model[slash + 1 ..] };
                }
            }
        }
    }

    // One provider: let the upstream decide about unknown/new model ids.
    var enabled_count: usize = 0;
    var only: ?*const Provider = null;
    for (config.providers) |*provider| {
        if (!provider.enabled) continue;
        enabled_count += 1;
        only = provider;
    }
    if (enabled_count == 1) {
        return .{ .provider = only.?, .model = model };
    }

    return error.ModelNotFound;
}

fn isAuto(model: []const u8) bool {
    if (model.len == 0) return true;
    if (std.mem.eql(u8, model, "auto")) return true;
    if (std.mem.eql(u8, model, "cab/auto")) return true;
    return std.mem.endsWith(u8, model, "/auto");
}

fn fromRoute(config: *const Config, route: *const config_mod.Route) SelectError!Selection {
    const provider = config_mod.findProvider(config, route.provider) orelse
        return error.ModelNotFound;
    if (!provider.enabled) return error.ProviderDisabled;
    return .{ .provider = provider, .model = route.model };
}

fn firstEnabled(config: *const Config) SelectError!Selection {
    for (config.providers) |*provider| {
        if (!provider.enabled) continue;
        const model = if (provider.models.len > 0) provider.models[0] else "auto";
        return .{ .provider = provider, .model = model };
    }
    return error.NoProviders;
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn testConfig(allocator: std.mem.Allocator) !std.json.Parsed(Config) {
    return config_mod.parse(allocator,
        \\{
        \\  "providers": [
        \\    {"id": "a", "base_url": "https://a.example", "models": ["m-a"]},
        \\    {"id": "b", "kind": "openai", "base_url": "https://b.example", "models": ["m-b"]}
        \\  ],
        \\  "routes": [
        \\    {"name": "auto", "provider": "a", "model": "m-a"},
        \\    {"name": "smart", "provider": "b", "model": "m-b"}
        \\  ]
        \\}
    );
}

test "select auto route" {
    var parsed = try testConfig(testing.allocator);
    defer parsed.deinit();

    const selection = try select(&parsed.value, "auto");
    try testing.expectEqualStrings("a", selection.provider.id);
    try testing.expectEqualStrings("m-a", selection.model);

    const cc = try select(&parsed.value, "claude/cab/auto");
    try testing.expectEqualStrings("m-a", cc.model);
}

test "select named route and exact model" {
    var parsed = try testConfig(testing.allocator);
    defer parsed.deinit();

    const smart = try select(&parsed.value, "smart");
    try testing.expectEqualStrings("b", smart.provider.id);

    const exact = try select(&parsed.value, "m-b");
    try testing.expectEqualStrings("m-b", exact.model);
    try testing.expectEqualStrings("b", exact.provider.id);
}

test "select provider prefix" {
    var parsed = try testConfig(testing.allocator);
    defer parsed.deinit();

    const prefixed = try select(&parsed.value, "a/unknown-model");
    try testing.expectEqualStrings("a", prefixed.provider.id);
    try testing.expectEqualStrings("unknown-model", prefixed.model);
}

test "unknown model with multiple providers is rejected" {
    var parsed = try testConfig(testing.allocator);
    defer parsed.deinit();

    try testing.expectError(error.ModelNotFound, select(&parsed.value, "totally-unknown"));
}

test "single provider passes unknown model through" {
    var parsed = try config_mod.parse(testing.allocator,
        \\{"providers":[{"id":"only","base_url":"https://only.example"}]}
    );
    defer parsed.deinit();

    const selection = try select(&parsed.value, "some-new-model");
    try testing.expectEqualStrings("some-new-model", selection.model);
}

test "url join" {
    const arena = testing.allocator;

    const url = try joinUrl(arena, "https://example.com/", "/v1/messages");
    defer arena.free(url);
    try testing.expectEqualStrings("https://example.com/v1/messages", url);

    const versioned = try joinUrl(arena, "https://example.com/v1", "/v1/messages");
    defer arena.free(versioned);
    try testing.expectEqualStrings("https://example.com/v1/messages", versioned);
}
