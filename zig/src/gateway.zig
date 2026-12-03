//! Model selection and upstream proxying.
//!
//! Same-protocol requests are relayed byte for byte. Anthropic Messages and
//! OpenAI Chat Completions are translated in both directions (request,
//! non-streaming response, and SSE) through the protocol/ IR.

const std = @import("std");
const config_mod = @import("config.zig");
const anthropic_mod = @import("protocol/anthropic.zig");
const health_mod = @import("health.zig");
const chat_mod = @import("protocol/chat.zig");
const ir = @import("protocol/ir.zig");
const responses_mod = @import("protocol/responses.zig");
const translate_mod = @import("protocol/translate.zig");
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

const RetryInfo = struct {
    status: u16,
    message: []const u8 = "upstream error",
    retry_after_ms: i64 = 0,
};

const Attempt = union(enum) {
    done: Outcome,
    retry: RetryInfo,
};

pub const SelectError = error{
    NoProviders,
    ProviderDisabled,
    ModelNotFound,
};

pub const Gateway = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    config: *const Config,
    client: *std.http.Client,
    health: health_mod.Health,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: *const Config,
        client: *std.http.Client,
    ) Gateway {
        return .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .client = client,
            .health = health_mod.Health.init(io, allocator, config.fallback_cooldown_seconds),
        };
    }

    pub fn deinit(self: *Gateway) void {
        self.health.deinit();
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
        const parsed_value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{
            .parse_numbers = false,
        }) catch {
            util.respondError(req, .bad_request, "invalid_request_error", "request body must be a JSON object");
            return .{ .status = 400, .bytes_in = body.len, .error_message = "request body must be a JSON object" };
        };

        const object = switch (parsed_value) {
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

        const primary = select(self.config, requested_model) catch |err| {
            const message = switch (err) {
                error.NoProviders => "no enabled providers configured",
                error.ProviderDisabled => "selected provider is disabled",
                error.ModelNotFound => "no provider or route matches the requested model",
            };
            util.respondError(req, .not_found, "model_not_found", message);
            return .{ .status = 404, .bytes_in = body.len, .error_message = message };
        };

        const candidates = self.buildCandidates(arena, requested_model, primary) catch {
            util.respondError(req, .internal_server_error, "api_error", "out of memory");
            return .{ .status = 500, .bytes_in = body.len };
        };
        if (candidates.items.len == 0) {
            util.respondError(req, .not_found, "model_not_found", "no enabled provider candidate");
            return .{ .status = 404, .bytes_in = body.len, .error_message = "no enabled provider candidate" };
        }

        const client_protocol = protocolForPath(path);
        const max_attempts = @max(1, self.config.max_attempts);
        var last_status: u16 = 502;
        var last_message: []const u8 = "upstream failed";
        var last_selection = primary;
        var previous: ?Selection = null;
        var retry_after_ms: i64 = 0;
        var attempt: u32 = 0;

        while (attempt < max_attempts) : (attempt += 1) {
            const candidate = candidates.items[attempt % candidates.items.len];
            last_selection = candidate;

            // Switching to another provider is immediate, as a fallback
            // should be; only a retry of the same candidate waits (Magpie's
            // 429 backoff, or the vendor's Retry-After).
            if (attempt > 0 and previous != null and
                previous.?.provider == candidate.provider and
                std.mem.eql(u8, previous.?.model, candidate.model))
            {
                const delay = retryDelayMs(attempt, retry_after_ms);
                std.Io.sleep(self.io, .fromMilliseconds(delay), .awake) catch {};
            }

            const upstream_protocol = protocolForKind(candidate.provider.kind);
            const result: Attempt = if (client_protocol == null or client_protocol.? == upstream_protocol)
                attemptSame(self, req, parsed_value, requested_model, candidate, path, body, is_stream, headers, arena)
            else
                attemptTranslated(self, req, parsed_value, candidate, client_protocol.?, upstream_protocol, is_stream, body.len, headers, arena);

            switch (result) {
                .done => |outcome| {
                    self.health.recordSuccess(candidate.provider.id);
                    return outcome;
                },
                .retry => |info| {
                    self.health.recordFailure(candidate.provider.id, info.retry_after_ms);
                    last_status = info.status;
                    last_message = info.message;
                    retry_after_ms = info.retry_after_ms;
                },
            }
            previous = candidate;
        }

        respondClientError(req, client_protocol orelse .anthropic, last_status, last_message, arena);
        return .{
            .status = last_status,
            .provider = last_selection.provider.id,
            .model = last_selection.model,
            .stream = is_stream,
            .bytes_in = body.len,
            .error_message = last_message,
        };
    }

    fn buildCandidates(
        self: *Gateway,
        arena: std.mem.Allocator,
        requested: []const u8,
        primary: Selection,
    ) !std.ArrayList(Selection) {
        var list = std.ArrayList(Selection).empty;
        try list.append(arena, primary);

        if (resolveRoute(self.config, requested)) |route| {
            for (route.fallback) |fallback| {
                const provider = config_mod.findProvider(self.config, fallback.provider) orelse continue;
                if (!provider.enabled) continue;
                var duplicate = false;
                for (list.items) |candidate| {
                    if (candidate.provider == provider and std.mem.eql(u8, candidate.model, fallback.model)) {
                        duplicate = true;
                        break;
                    }
                }
                if (!duplicate) try list.append(arena, .{ .provider = provider, .model = fallback.model });
            }
        }

        // Healthy candidates first, resting ones at the back. If every
        // candidate is resting, keep the original order and try anyway.
        var healthy = std.ArrayList(Selection).empty;
        var resting = std.ArrayList(Selection).empty;
        for (list.items) |candidate| {
            const target = if (self.health.isAvailable(candidate.provider.id)) &healthy else &resting;
            try target.append(arena, candidate);
        }
        if (healthy.items.len == 0) return list;
        try healthy.appendSlice(arena, resting.items);
        return healthy;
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

fn resolveRoute(config: *const Config, requested: []const u8) ?*const config_mod.Route {
    const model = std.mem.trim(u8, requested, " \t\r\n");
    const auto = model.len == 0 or std.mem.eql(u8, model, "auto") or
        std.mem.eql(u8, model, "cab/auto") or std.mem.endsWith(u8, model, "/auto");
    if (auto) {
        if (config_mod.findRoute(config, "auto")) |route| return route;
        if (config.routes.len > 0) return &config.routes[0];
        return null;
    }
    return config_mod.findRoute(config, model);
}

fn retryableStatus(status: u16) bool {
    return switch (status) {
        401, 402, 403, 404, 408, 409, 425, 429 => true,
        else => status >= 500,
    };
}

fn retryAfterMs(response: *const std.http.Client.Response) i64 {
    var retry_after: i64 = 0;
    if (util.headerValueInHead(response.head.bytes, "retry-after-ms")) |value| {
        retry_after = std.fmt.parseInt(i64, std.mem.trim(u8, value, " \t"), 10) catch 0;
    } else if (util.headerValueInHead(response.head.bytes, "retry-after")) |value| {
        retry_after = (std.fmt.parseInt(i64, std.mem.trim(u8, value, " \t"), 10) catch 0) * 1000;
    }
    return @max(0, @min(retry_after, 60_000));
}

fn retryDelayMs(attempt: u32, retry_after_ms: i64) i64 {
    const shift: u5 = @intCast(@min(attempt, 4));
    const base: i64 = 500 * (@as(i64, 1) << shift);
    return @min(@max(base, retry_after_ms), 60_000);
}

fn bodyWithModel(arena: std.mem.Allocator, root: std.json.Value, model: []const u8) ![]u8 {
    if (root != .object) return error.InvalidRequest;
    var object: std.json.ObjectMap = .empty;
    var it = root.object.iterator();
    while (it.next()) |entry| {
        try object.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }
    try object.put(arena, "model", .{ .string = model });
    return ir.stringify(arena, .{ .object = object });
}

fn attemptSame(
    gateway: *Gateway,
    req: *std.http.Server.Request,
    root: std.json.Value,
    requested_model: []const u8,
    selection: Selection,
    path: []const u8,
    body: []const u8,
    is_stream: bool,
    headers: util.HeaderSnapshot,
    arena: std.mem.Allocator,
) Attempt {
    var upstream_body = body;
    if (!std.mem.eql(u8, requested_model, selection.model)) {
        upstream_body = bodyWithModel(arena, root, selection.model) catch {
            util.respondError(req, .internal_server_error, "api_error", "out of memory");
            return .{ .done = .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = body.len, .error_message = "out of memory" } };
        };
    }

    const upstream_url = joinUrl(arena, selection.provider.base_url, path) catch {
        util.respondError(req, .internal_server_error, "api_error", "out of memory");
        return .{ .done = .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = body.len, .error_message = "out of memory" } };
    };
    const upstream_headers = buildHeaders(arena, headers, selection.provider) catch {
        util.respondError(req, .internal_server_error, "api_error", "out of memory");
        return .{ .done = .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = body.len, .error_message = "out of memory" } };
    };
    const uri = std.Uri.parse(upstream_url) catch {
        util.respondError(req, .internal_server_error, "api_error", "invalid provider base_url");
        return .{ .done = .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = body.len, .error_message = "invalid provider base_url" } };
    };

    var upstream_req = gateway.client.request(.POST, uri, .{
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
        .extra_headers = upstream_headers,
    }) catch |err| {
        std.log.warn("upstream connect failed: {t}", .{err});
        return .{ .retry = .{ .status = 502, .message = "failed to reach upstream provider" } };
    };
    defer upstream_req.deinit();

    upstream_req.sendBodyComplete(@constCast(upstream_body)) catch |err| {
        std.log.warn("upstream send failed: {t}", .{err});
        return .{ .retry = .{ .status = 502, .message = "failed to send request to upstream provider" } };
    };

    var head_buffer: [16 * 1024]u8 = undefined;
    var response = upstream_req.receiveHead(&head_buffer) catch |err| {
        std.log.warn("upstream response failed: {t}", .{err});
        return .{ .retry = .{ .status = 502, .message = "invalid response from upstream provider" } };
    };

    const status_code: u16 = @intCast(@backingInt(response.head.status));
    const retry_after = retryAfterMs(&response);

    if (status_code >= 400) {
        const error_body = readUpstreamBody(gateway, &response, arena) catch "{}";
        const error_root = std.json.parseFromSliceLeaky(std.json.Value, arena, error_body, .{
            .parse_numbers = false,
        }) catch std.json.Value{ .object = .empty };
        const message = upstreamErrorMessage(error_root);
        if (retryableStatus(status_code)) {
            return .{ .retry = .{ .status = status_code, .message = message, .retry_after_ms = retry_after } };
        }
        respondClientError(req, protocolForKind(selection.provider.kind), status_code, message, arena);
        return .{ .done = .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = body.len, .error_message = message } };
    }

    const content_type = response.head.content_type orelse
        if (is_stream) "text/event-stream" else "application/json";

    if (is_stream or std.mem.startsWith(u8, content_type, "text/event-stream")) {
        return .{ .done = gateway.streamUpstream(req, &response, util.statusFromCode(status_code), content_type, selection, is_stream, body.len, arena) };
    }

    const upstream_response_body = readUpstreamBody(gateway, &response, arena) catch |err| {
        std.log.warn("upstream body read failed: {t}", .{err});
        return .{ .retry = .{ .status = 502, .message = "failed to read upstream response" } };
    };
    const used = usage_mod.fromJson(arena, upstream_response_body);

    var header_storage: [4]std.http.Header = undefined;
    header_storage[0] = .{ .name = "content-type", .value = content_type };
    header_storage[1] = .{ .name = "x-cab-provider", .value = selection.provider.id };
    header_storage[2] = .{ .name = "x-cab-model", .value = selection.model };
    header_storage[3] = .{ .name = "access-control-allow-origin", .value = "*" };

    req.respond(upstream_response_body, .{
        .status = util.statusFromCode(status_code),
        .extra_headers = &header_storage,
    }) catch |err| {
        std.log.debug("downstream write failed: {t}", .{err});
    };
    return .{ .done = .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = false, .bytes_in = body.len, .usage = used } };
}

fn attemptTranslated(
    gateway: *Gateway,
    req: *std.http.Server.Request,
    root: std.json.Value,
    selection: Selection,
    client_protocol: ir.Protocol,
    upstream_protocol: ir.Protocol,
    is_stream: bool,
    bytes_in: usize,
    headers: util.HeaderSnapshot,
    arena: std.mem.Allocator,
) Attempt {
    var retry: ?RetryInfo = null;
    const outcome = translate(gateway, req, root, selection, client_protocol, upstream_protocol, is_stream, bytes_in, headers, arena, &retry);
    if (retry) |info| return .{ .retry = info };
    return .{ .done = outcome };
}

fn protocolForPath(path: []const u8) ?ir.Protocol {
    if (std.mem.eql(u8, path, "/v1/messages") or std.mem.eql(u8, path, "/v1/messages/count_tokens")) return .anthropic;
    if (std.mem.eql(u8, path, "/v1/chat/completions")) return .chat;
    if (std.mem.eql(u8, path, "/v1/responses")) return .responses;
    return null;
}

fn protocolForKind(kind: config_mod.ProviderKind) ir.Protocol {
    return switch (kind) {
        .anthropic => .anthropic,
        .openai => .chat,
        .openai_responses => .responses,
    };
}

fn translatable(client: ir.Protocol, upstream: ir.Protocol) bool {
    return (client == .anthropic and upstream == .chat) or
        (client == .chat and upstream == .anthropic) or
        (client == .responses and (upstream == .chat or upstream == .anthropic)) or
        ((client == .anthropic or client == .chat) and upstream == .responses);
}

fn readUpstreamBody(
    gateway: *Gateway,
    response: *std.http.Client.Response,
    arena: std.mem.Allocator,
) ![]u8 {
    var transfer_buffer: [16 * 1024]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    return reader.allocRemaining(arena, .limited(gateway.config.max_body_bytes));
}

fn upstreamErrorMessage(root: std.json.Value) []const u8 {
    const object = ir.asObject(root) orelse return "upstream error";
    if (object.get("error")) |error_value| {
        if (ir.asObject(error_value)) |error_object| {
            const message = ir.getString(error_object, "message");
            if (message.len > 0) return message;
        } else if (error_value == .string and error_value.string.len > 0) {
            return error_value.string;
        }
    }
    const message = ir.getString(object, "message");
    if (message.len > 0) return message;
    return "upstream error";
}

fn respondClientError(
    req: *std.http.Server.Request,
    protocol: ir.Protocol,
    status_code: u16,
    message: []const u8,
    arena: std.mem.Allocator,
) void {
    const status = util.statusFromCode(status_code);
    if (protocol == .anthropic) {
        util.respondError(req, status, "api_error", message);
        return;
    }

    var error_object: std.json.ObjectMap = .empty;
    ir.put(&error_object, arena, "message", .{ .string = message }) catch {};
    ir.put(&error_object, arena, "type", .{ .string = "api_error" }) catch {};
    var root: std.json.ObjectMap = .empty;
    ir.put(&root, arena, "error", .{ .object = error_object }) catch {};
    const body = ir.stringify(arena, .{ .object = root }) catch {
        util.respondError(req, status, "api_error", message);
        return;
    };
    util.respondJson(req, status, body) catch {};
}

fn translate(
    gateway: *Gateway,
    req: *std.http.Server.Request,
    root: std.json.Value,
    selection: Selection,
    client_protocol: ir.Protocol,
    upstream_protocol: ir.Protocol,
    is_stream: bool,
    bytes_in: usize,
    headers: util.HeaderSnapshot,
    arena: std.mem.Allocator,
    retry_out: *?RetryInfo,
) Outcome {
    var request = switch (client_protocol) {
        .anthropic => anthropic_mod.read(arena, root) catch {
            util.respondError(req, .bad_request, "invalid_request_error", "invalid Anthropic request");
            return .{ .status = 400, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .error_message = "invalid Anthropic request" };
        },
        .chat => chat_mod.read(arena, root) catch {
            util.respondError(req, .bad_request, "invalid_request_error", "invalid Chat request");
            return .{ .status = 400, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .error_message = "invalid Chat request" };
        },
        .responses => responses_mod.read(arena, root) catch {
            util.respondError(req, .bad_request, "invalid_request_error", "invalid Responses request");
            return .{ .status = 400, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .error_message = "invalid Responses request" };
        },
    };
    request.stream = is_stream;

    const upstream_value = switch (upstream_protocol) {
        .anthropic => anthropic_mod.build(arena, request, selection.model) catch {
            util.respondError(req, .internal_server_error, "api_error", "failed to build the upstream request");
            return .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in };
        },
        .chat => chat_mod.build(arena, request, selection.model) catch {
            util.respondError(req, .internal_server_error, "api_error", "failed to build the upstream request");
            return .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in };
        },
        .responses => responses_mod.build(arena, request, selection.model) catch {
            util.respondError(req, .internal_server_error, "api_error", "failed to build the upstream request");
            return .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in };
        },
    };
    const upstream_body = ir.stringify(arena, upstream_value) catch {
        util.respondError(req, .internal_server_error, "api_error", "out of memory");
        return .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in };
    };

    const upstream_path = switch (upstream_protocol) {
        .chat => "/v1/chat/completions",
        .anthropic => "/v1/messages",
        .responses => "/v1/responses",
    };
    const upstream_url = joinUrl(arena, selection.provider.base_url, upstream_path) catch {
        util.respondError(req, .internal_server_error, "api_error", "out of memory");
        return .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in };
    };
    const upstream_headers = buildHeaders(arena, headers, selection.provider) catch {
        util.respondError(req, .internal_server_error, "api_error", "out of memory");
        return .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in };
    };
    const uri = std.Uri.parse(upstream_url) catch {
        util.respondError(req, .internal_server_error, "api_error", "invalid provider base_url");
        return .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in };
    };

    var upstream_req = gateway.client.request(.POST, uri, .{
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
        .extra_headers = upstream_headers,
    }) catch |err| {
        std.log.warn("upstream connect failed: {t}", .{err});
        retry_out.* = .{ .status = 502, .message = "failed to reach upstream provider" };
        return .{ .status = 502, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .error_message = "failed to reach upstream provider" };
    };
    defer upstream_req.deinit();

    upstream_req.sendBodyComplete(@constCast(upstream_body)) catch |err| {
        std.log.warn("upstream send failed: {t}", .{err});
        retry_out.* = .{ .status = 502, .message = "failed to send request to upstream provider" };
        return .{ .status = 502, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .error_message = "failed to send request to upstream provider" };
    };

    var head_buffer: [16 * 1024]u8 = undefined;
    var response = upstream_req.receiveHead(&head_buffer) catch |err| {
        std.log.warn("upstream response failed: {t}", .{err});
        retry_out.* = .{ .status = 502, .message = "invalid response from upstream provider" };
        return .{ .status = 502, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .error_message = "invalid response from upstream provider" };
    };

    const status_code: u16 = @intCast(@backingInt(response.head.status));
    const status = util.statusFromCode(status_code);

    if (status_code >= 400) {
        const retry_after = retryAfterMs(&response);
        const error_body = readUpstreamBody(gateway, &response, arena) catch "{}";
        const error_root = std.json.parseFromSliceLeaky(std.json.Value, arena, error_body, .{
            .parse_numbers = false,
        }) catch std.json.Value{ .object = .empty };
        const message = upstreamErrorMessage(error_root);
        if (retryableStatus(status_code)) {
            retry_out.* = .{ .status = status_code, .message = message, .retry_after_ms = retry_after };
            return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .error_message = message };
        }
        respondClientError(req, client_protocol, status_code, message, arena);
        return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .error_message = message };
    }

    const content_type = response.head.content_type orelse
        if (is_stream) "text/event-stream" else "application/json";

    if (is_stream) {
        var stream_headers: [5]std.http.Header = undefined;
        stream_headers[0] = .{ .name = "content-type", .value = "text/event-stream" };
        stream_headers[1] = .{ .name = "cache-control", .value = "no-cache" };
        stream_headers[2] = .{ .name = "x-cab-provider", .value = selection.provider.id };
        stream_headers[3] = .{ .name = "x-cab-model", .value = selection.model };
        stream_headers[4] = .{ .name = "access-control-allow-origin", .value = "*" };

        var body_buffer: [16 * 1024]u8 = undefined;
        var body_writer = req.respondStreaming(&body_buffer, .{
            .respond_options = .{
                .status = status,
                .extra_headers = &stream_headers,
            },
        }) catch |err| {
            std.log.debug("downstream streaming head failed: {t}", .{err});
            return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = true, .bytes_in = bytes_in };
        };

        if (std.mem.startsWith(u8, content_type, "text/event-stream")) {
            var translator = translate_mod.Translator.init(arena, client_protocol, upstream_protocol, &body_writer.writer) orelse {
                body_writer.end() catch {};
                util.respondError(req, .not_implemented, "not_implemented_error", "unsupported protocol pair");
                return .{ .status = 501, .provider = selection.provider.id, .model = selection.model, .stream = true, .bytes_in = bytes_in };
            };
            defer translator.deinit();

            var transfer_buffer: [16 * 1024]u8 = undefined;
            const reader = response.reader(&transfer_buffer);
            var chunk: [16 * 1024]u8 = undefined;
            while (true) {
                const n = reader.readSliceShort(&chunk) catch |err| {
                    std.log.debug("translated upstream read ended: {t}", .{err});
                    break;
                };
                if (n == 0) break;
                translator.feed(chunk[0..n], &body_writer.writer) catch break;
                body_writer.flush() catch break;
            }
            translator.finish(&body_writer.writer) catch {};
            const used = translator.usage();
            body_writer.end() catch {};
            return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = true, .bytes_in = bytes_in, .usage = used };
        }

        // The upstream ignored `stream: true`; synthesize the SSE sequence.
        const data = readUpstreamBody(gateway, &response, arena) catch {
            body_writer.end() catch {};
            return .{ .status = 502, .provider = selection.provider.id, .model = selection.model, .stream = true, .bytes_in = bytes_in, .error_message = "upstream body read failed" };
        };
        const parsed_body = std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{
            .parse_numbers = false,
        }) catch {
            body_writer.end() catch {};
            return .{ .status = 502, .provider = selection.provider.id, .model = selection.model, .stream = true, .bytes_in = bytes_in, .error_message = "invalid upstream response" };
        };
        const result = resultFrom(upstream_protocol, arena, parsed_body);
        switch (client_protocol) {
            .anthropic => translate_mod.writeAnthropicResultSse(arena, &body_writer.writer, result, selection.model) catch {},
            .chat => translate_mod.writeChatResultSse(arena, &body_writer.writer, result, selection.model, 0) catch {},
            .responses => responses_mod.writeResultSse(arena, &body_writer.writer, result, selection.model) catch {},
        }
        body_writer.end() catch {};
        return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = true, .bytes_in = bytes_in, .usage = result.usage };
    }

    if (std.mem.startsWith(u8, content_type, "text/event-stream")) {
        util.respondError(req, .bad_gateway, "api_error", "upstream returned a stream for a non-streaming request");
        return .{ .status = 502, .provider = selection.provider.id, .model = selection.model, .stream = false, .bytes_in = bytes_in, .error_message = "upstream returned a stream for a non-streaming request" };
    }

    const data = readUpstreamBody(gateway, &response, arena) catch {
        util.respondError(req, .bad_gateway, "api_error", "failed to read upstream response");
        return .{ .status = 502, .provider = selection.provider.id, .model = selection.model, .stream = false, .bytes_in = bytes_in, .error_message = "failed to read upstream response" };
    };
    const parsed_body = std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{
        .parse_numbers = false,
    }) catch {
        util.respondError(req, .bad_gateway, "api_error", "invalid upstream response");
        return .{ .status = 502, .provider = selection.provider.id, .model = selection.model, .stream = false, .bytes_in = bytes_in, .error_message = "invalid upstream response" };
    };
    const result = resultFrom(upstream_protocol, arena, parsed_body);
    const rendered = renderForClient(arena, client_protocol, result, selection.model) catch {
        util.respondError(req, .internal_server_error, "api_error", "failed to render the response");
        return .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = false, .bytes_in = bytes_in };
    };
    const rendered_body = ir.stringify(arena, rendered) catch {
        util.respondError(req, .internal_server_error, "api_error", "out of memory");
        return .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = false, .bytes_in = bytes_in };
    };

    var header_storage: [4]std.http.Header = undefined;
    header_storage[0] = .{ .name = "content-type", .value = "application/json" };
    header_storage[1] = .{ .name = "x-cab-provider", .value = selection.provider.id };
    header_storage[2] = .{ .name = "x-cab-model", .value = selection.model };
    header_storage[3] = .{ .name = "access-control-allow-origin", .value = "*" };
    req.respond(rendered_body, .{ .status = status, .extra_headers = &header_storage }) catch |err| {
        std.log.debug("downstream write failed: {t}", .{err});
        return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = false, .bytes_in = bytes_in, .usage = result.usage };
    };
    return .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = false, .bytes_in = bytes_in, .usage = result.usage };
}

fn resultFrom(protocol: ir.Protocol, arena: std.mem.Allocator, root: std.json.Value) ir.Result {
    return switch (protocol) {
        .anthropic => anthropic_mod.resultFromJson(arena, root),
        .chat => chat_mod.resultFromJson(arena, root),
        .responses => responses_mod.resultFromJson(arena, root),
    };
}

fn renderForClient(
    arena: std.mem.Allocator,
    protocol: ir.Protocol,
    result: ir.Result,
    model: []const u8,
) !std.json.Value {
    return switch (protocol) {
        .anthropic => anthropic_mod.render(arena, result, model, result.id),
        .chat => chat_mod.render(arena, result, model, 0),
        .responses => responses_mod.render(arena, result, model),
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
