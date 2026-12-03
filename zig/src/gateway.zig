//! Model selection and upstream proxying.
//!
//! Same-protocol requests are relayed byte for byte. Anthropic Messages and
//! OpenAI Chat Completions are translated in both directions (request,
//! non-streaming response, and SSE) through the protocol/ IR.

const std = @import("std");
const config_mod = @import("config.zig");
const anthropic_mod = @import("protocol/anthropic.zig");
const affinity_mod = @import("affinity.zig");
const config_store_mod = @import("config_store.zig");
const health_mod = @import("health.zig");
const key_health_mod = @import("key_health.zig");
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
    store: *config_store_mod.Store,
    client: *std.http.Client,
    health: health_mod.Health,
    key_health: key_health_mod.KeyHealth,
    affinity: affinity_mod.Store,
    rotation_seq: std.atomic.Value(u64) = .init(0),

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        store: *config_store_mod.Store,
        client: *std.http.Client,
        affinity_path: []const u8,
    ) Gateway {
        const config = store.load();
        return .{
            .allocator = allocator,
            .io = io,
            .store = store,
            .client = client,
            .health = health_mod.Health.init(io, allocator, config.fallback_cooldown_seconds),
            .key_health = key_health_mod.KeyHealth.init(io, allocator, config.fallback_cooldown_seconds),
            .affinity = affinity_mod.Store.init(io, allocator, affinity_path, config.affinity_ttl_seconds),
        };
    }

    pub fn deinit(self: *Gateway) void {
        self.health.deinit();
        self.key_health.deinit();
        self.affinity.deinit();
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

        const config = self.store.load();
        const rotation = self.rotation_seq.fetchAdd(1, .monotonic);
        var resolved = resolveRequestRotated(config, requested_model, arena, rotation) catch |err| {
            if (err == error.OutOfMemory) {
                util.respondError(req, .internal_server_error, "api_error", "out of memory");
                return .{ .status = 500, .bytes_in = body.len };
            }
            const message = switch (err) {
                error.NoProviders => "no enabled providers configured",
                error.ProviderDisabled => "selected provider is disabled",
                error.ModelNotFound => "no provider, route, or group matches the requested model",
                error.OutOfMemory => unreachable,
            };
            util.respondError(req, .not_found, "model_not_found", message);
            return .{ .status = 404, .bytes_in = body.len, .error_message = message };
        };

        const session = util.affinitySession(headers);
        var affinity_pin: ?affinity_mod.Pin = null;
        if (session) |session_id| {
            if (self.affinity.get(session_id)) |pin| {
                affinity_pin = pin;
                var pinned: ?Selection = null;
                for (resolved.items) |candidate| {
                    if (std.mem.eql(u8, candidate.provider.id, pin.provider_id) and
                        std.mem.eql(u8, candidate.model, pin.model))
                    {
                        pinned = candidate;
                        break;
                    }
                }
                if (pinned) |match| {
                    var reordered = std.ArrayList(Selection).empty;
                    reordered.append(arena, match) catch {
                        util.respondError(req, .internal_server_error, "api_error", "out of memory");
                        return .{ .status = 500, .provider = match.provider.id, .model = match.model, .stream = is_stream, .bytes_in = body.len, .error_message = "out of memory" };
                    };
                    for (resolved.items) |candidate| {
                        if (candidate.provider == match.provider and std.mem.eql(u8, candidate.model, match.model)) continue;
                        reordered.append(arena, candidate) catch {
                            util.respondError(req, .internal_server_error, "api_error", "out of memory");
                            return .{ .status = 500, .provider = match.provider.id, .model = match.model, .stream = is_stream, .bytes_in = body.len, .error_message = "out of memory" };
                        };
                    }
                    resolved = reordered;
                } else if (config.affinity == .strict) {
                    util.respondError(req, .service_unavailable, "affinity_error", "affinity provider is unavailable");
                    return .{
                        .status = 503,
                        .provider = pin.provider_id,
                        .model = pin.model,
                        .stream = is_stream,
                        .bytes_in = body.len,
                        .error_message = "affinity provider is unavailable",
                    };
                }
            }
        }

        const candidates = self.orderCandidates(arena, resolved) catch {
            util.respondError(req, .internal_server_error, "api_error", "out of memory");
            return .{ .status = 500, .bytes_in = body.len };
        };
        if (candidates.items.len == 0) {
            util.respondError(req, .not_found, "model_not_found", "no enabled provider candidate");
            return .{ .status = 404, .bytes_in = body.len, .error_message = "no enabled provider candidate" };
        }
        const primary = candidates.items[0];

        const client_protocol = protocolForPath(path);
        const max_attempts = @max(1, config.max_attempts);
        const selected_group = requestedGroup(config, requested_model);
        const patience_attempts = if (selected_group) |group| @min(group.patience, 60) else 0;
        const first_token = if (selected_group) |group| group.first_token else 0;
        const total_attempts = @min(max_attempts + patience_attempts, 120);
        var last_status: u16 = 502;
        var last_message: []const u8 = "upstream failed";
        var last_selection = primary;
        var previous: ?Selection = null;
        var retry_after_ms: i64 = 0;
        var attempt: u32 = 0;

        while (attempt < total_attempts) : (attempt += 1) {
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

            const client = client_protocol orelse protocolForKind(candidate.provider.kind);
            const upstream_protocol = upstreamProtocol(candidate.provider, client) orelse {
                last_status = 501;
                last_message = "provider has no supported endpoint";
                self.health.recordFailure(candidate.provider.id, 0);
                continue;
            };
            const key = selectKey(
                self,
                candidate.provider,
                upstream_protocol,
                attempt,
                rotation,
                if (affinity_pin) |pin| pin.key_hash else 0,
            );
            const result: Attempt = if (client == upstream_protocol)
                attemptSame(self, req, parsed_value, requested_model, candidate, upstream_protocol, path, body, is_stream, headers, key, first_token, arena)
            else
                attemptTranslated(self, req, parsed_value, candidate, client, upstream_protocol, is_stream, body.len, headers, key, arena);

            switch (result) {
                .done => |outcome| {
                    self.health.recordSuccess(candidate.provider.id);
                    self.key_health.recordSuccess(candidate.provider.id, key);
                    if (outcome.status < 400) {
                        if (session) |session_id| {
                            if (config.affinity != .off) {
                                self.affinity.record(session_id, candidate.provider.id, candidate.model, std.hash.Wyhash.hash(0, key));
                            }
                        }
                    }
                    return outcome;
                },
                .retry => |info| {
                    const sink = info.status == 429 and (candidate.provider.sink or
                        (selected_group != null and selected_group.?.sink));
                    if (sink) {
                        self.health.sink(candidate.provider.id, 60);
                    } else {
                        self.health.recordFailure(candidate.provider.id, info.retry_after_ms);
                    }
                    self.key_health.recordFailure(candidate.provider.id, key, info.retry_after_ms);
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

    fn orderCandidates(
        self: *Gateway,
        arena: std.mem.Allocator,
        list: std.ArrayList(Selection),
    ) !std.ArrayList(Selection) {
        // Healthy candidates first, resting ones at the back. If every
        // candidate is resting, keep the original order and try anyway.
        var healthy = std.ArrayList(Selection).empty;
        var sunk = std.ArrayList(Selection).empty;
        var resting = std.ArrayList(Selection).empty;
        for (list.items) |candidate| {
            const target = if (!self.health.isAvailable(candidate.provider.id))
                &resting
            else if (self.health.isSunk(candidate.provider.id))
                &sunk
            else
                &healthy;
            try target.append(arena, candidate);
        }
        if (healthy.items.len == 0) {
            try healthy.appendSlice(arena, sunk.items);
            try healthy.appendSlice(arena, resting.items);
            return healthy;
        }
        try healthy.appendSlice(arena, sunk.items);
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
        first_token: u32,
        arena: std.mem.Allocator,
    ) Attempt {
        const status_code: u16 = @intCast(@backingInt(status));

        var transfer_buffer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buffer);
        var first_chunk: [16 * 1024]u8 = undefined;
        var first_n: usize = 0;

        // For a group with firstToken, wait for the upstream's first byte
        // before sending downstream headers, so a timeout can still move to
        // the next candidate with a clean reply.
        if (first_token > 0) {
            const stream = &(response.request.connection orelse {
                return .{ .retry = .{ .status = 502, .message = "upstream connection unavailable" } };
            }).stream_reader.stream;
            const guard = FirstByteGuard.start(self.io, arena, stream, first_token) catch null;
            first_n = reader.readSliceShort(&first_chunk) catch |err| {
                const expired = if (guard) |g| g.finish() else false;
                std.log.debug("upstream first token failed: {t}", .{err});
                return .{ .retry = .{
                    .status = 502,
                    .message = if (expired) "upstream first token timeout" else "upstream stream failed",
                } };
            };
            if (guard) |g| _ = g.finish();
        }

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
            return .{ .done = .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = true, .bytes_in = bytes_in } };
        };

        var chunk: [16 * 1024]u8 = undefined;
        var usage_parser: usage_mod.StreamParser = .{};

        if (first_n > 0) {
            usage_parser.feed(arena, first_chunk[0..first_n]);
            body_writer.writer.writeAll(first_chunk[0..first_n]) catch {
                return .{ .done = .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .usage = usage_parser.finish(arena) } };
            };
            body_writer.flush() catch {
                return .{ .done = .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .usage = usage_parser.finish(arena) } };
            };
        }

        while (true) {
            const n = reader.readSliceShort(&chunk) catch |err| {
                std.log.debug("upstream stream read ended: {t}", .{err});
                break;
            };
            if (n == 0) break;

            usage_parser.feed(arena, chunk[0..n]);
            body_writer.writer.writeAll(chunk[0..n]) catch {
                return .{ .done = .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .usage = usage_parser.finish(arena) } };
            };
            body_writer.flush() catch {
                return .{ .done = .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .usage = usage_parser.finish(arena) } };
            };
        }

        body_writer.end() catch {};
        return .{ .done = .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in, .usage = usage_parser.finish(arena) } };
    }
};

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

const FirstByteGuard = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    stream: *const std.Io.net.Stream,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    done: bool = false,
    expired: bool = false,
    thread: std.Thread,

    fn start(
        io: std.Io,
        allocator: std.mem.Allocator,
        stream: *const std.Io.net.Stream,
        seconds: u32,
    ) !*FirstByteGuard {
        const guard = try allocator.create(FirstByteGuard);
        guard.* = .{
            .io = io,
            .allocator = allocator,
            .stream = stream,
            .thread = undefined,
        };
        guard.thread = std.Thread.spawn(.{}, wait, .{ guard, seconds }) catch |err| {
            allocator.destroy(guard);
            return err;
        };
        return guard;
    }

    fn wait(guard: *FirstByteGuard, seconds: u32) void {
        guard.mutex.lock(guard.io) catch return;
        if (!guard.done) {
            guard.cond.waitTimeout(guard.io, &guard.mutex, .{
                .duration = .{
                    .raw = std.Io.Duration.fromSeconds(seconds),
                    .clock = .awake,
                },
            }) catch |err| {
                if (err == error.Timeout and !guard.done) {
                    guard.expired = true;
                    guard.stream.shutdown(guard.io, .both) catch {};
                }
            };
        }
        guard.mutex.unlock(guard.io);
    }

    fn finish(guard: *FirstByteGuard) bool {
        guard.mutex.lock(guard.io) catch {
            guard.thread.join();
            const expired = guard.expired;
            guard.allocator.destroy(guard);
            return expired;
        };
        guard.done = true;
        guard.cond.signal(guard.io);
        guard.mutex.unlock(guard.io);
        guard.thread.join();
        const expired = guard.expired;
        guard.allocator.destroy(guard);
        return expired;
    }
};

fn attemptSame(
    gateway: *Gateway,
    req: *std.http.Server.Request,
    root: std.json.Value,
    requested_model: []const u8,
    selection: Selection,
    upstream_protocol: ir.Protocol,
    path: []const u8,
    body: []const u8,
    is_stream: bool,
    headers: util.HeaderSnapshot,
    key: []const u8,
    first_token: u32,
    arena: std.mem.Allocator,
) Attempt {
    var upstream_body = body;
    if (!std.mem.eql(u8, requested_model, selection.model)) {
        upstream_body = bodyWithModel(arena, root, selection.model) catch {
            util.respondError(req, .internal_server_error, "api_error", "out of memory");
            return .{ .done = .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = body.len, .error_message = "out of memory" } };
        };
    }

    const upstream_url = joinUrl(arena, baseFor(selection.provider, upstream_protocol), path) catch {
        util.respondError(req, .internal_server_error, "api_error", "out of memory");
        return .{ .done = .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = body.len, .error_message = "out of memory" } };
    };
    const upstream_headers = buildHeaders(arena, headers, selection.provider, upstream_protocol, key) catch {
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
        respondClientError(req, protocolForPath(path) orelse upstream_protocol, status_code, message, arena);
        return .{ .done = .{ .status = status_code, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = body.len, .error_message = message } };
    }

    const content_type = response.head.content_type orelse
        if (is_stream) "text/event-stream" else "application/json";

    if (is_stream or std.mem.startsWith(u8, content_type, "text/event-stream")) {
        return gateway.streamUpstream(req, &response, util.statusFromCode(status_code), content_type, selection, is_stream, body.len, first_token, arena);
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
    key: []const u8,
    arena: std.mem.Allocator,
) Attempt {
    var retry: ?RetryInfo = null;
    const outcome = translate(gateway, req, root, selection, client_protocol, upstream_protocol, is_stream, bytes_in, headers, key, arena, &retry);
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

/// The protocol cabz will speak to this provider. Prefer the client's own
/// protocol when the provider has its URL; otherwise translate to the first
/// endpoint it does have.
fn upstreamProtocol(provider: *const Provider, client: ir.Protocol) ?ir.Protocol {
    if (endpointFor(provider, client).len > 0) return client;
    if (provider.endpoints.chat.len > 0) return .chat;
    if (provider.endpoints.responses.len > 0) return .responses;
    if (provider.endpoints.anthropic.len > 0) return .anthropic;
    if (provider.base_url.len > 0) return protocolForKind(provider.kind);
    return null;
}

fn endpointFor(provider: *const Provider, protocol: ir.Protocol) []const u8 {
    return switch (protocol) {
        .anthropic => provider.endpoints.anthropic,
        .chat => provider.endpoints.chat,
        .responses => provider.endpoints.responses,
    };
}

fn baseFor(provider: *const Provider, protocol: ir.Protocol) []const u8 {
    const endpoint = endpointFor(provider, protocol);
    return if (endpoint.len > 0) endpoint else provider.base_url;
}

fn keySuitable(key: config_mod.Key, protocol: ir.Protocol) bool {
    if (key.off or key.key.len == 0) return false;
    if (key.protocol.len == 0) return true;
    return std.mem.eql(u8, key.protocol, @tagName(protocol));
}

fn selectKey(
    gateway: *Gateway,
    provider: *const Provider,
    protocol: ir.Protocol,
    attempt: u32,
    rotation: u64,
    preferred_hash: u64,
) []const u8 {
    if (preferred_hash != 0) {
        for (provider.keys) |key| {
            if (!keySuitable(key, protocol)) continue;
            if (std.hash.Wyhash.hash(0, key.key) != preferred_hash) continue;
            if (gateway.key_health.isAvailable(provider.id, key.key)) return key.key;
        }
    }

    var suitable: u32 = 0;
    var available: u32 = 0;
    for (provider.keys) |key| {
        if (!keySuitable(key, protocol)) continue;
        suitable += 1;
        if (gateway.key_health.isAvailable(provider.id, key.key)) available += 1;
    }
    if (suitable == 0) return provider.api_key;

    if (std.mem.eql(u8, provider.routing, "weight")) {
        var total: u64 = 0;
        for (provider.keys) |key| {
            if (!keySuitable(key, protocol)) continue;
            if (available > 0 and !gateway.key_health.isAvailable(provider.id, key.key)) continue;
            total += if (key.weight > 0) key.weight else 1;
        }
        if (total > 0) {
            var slot = (rotation + attempt) % total;
            for (provider.keys) |key| {
                if (!keySuitable(key, protocol)) continue;
                if (available > 0 and !gateway.key_health.isAvailable(provider.id, key.key)) continue;
                const weight: u64 = if (key.weight > 0) key.weight else 1;
                if (slot < weight) return key.key;
                slot -= weight;
            }
        }
    }

    const usable = if (available > 0) available else suitable;
    const ordered = std.mem.eql(u8, provider.routing, "order");
    var wanted: u64 = if (ordered)
        attempt
    else
        rotation + attempt;
    wanted %= usable;

    for (provider.keys) |key| {
        if (!keySuitable(key, protocol)) continue;
        if (available > 0 and !gateway.key_health.isAvailable(provider.id, key.key)) continue;
        if (wanted == 0) return key.key;
        wanted -= 1;
    }
    return provider.api_key;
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
    return reader.allocRemaining(arena, .limited(gateway.store.load().max_body_bytes));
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
    key: []const u8,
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
    const upstream_url = joinUrl(arena, baseFor(selection.provider, upstream_protocol), upstream_path) catch {
        util.respondError(req, .internal_server_error, "api_error", "out of memory");
        return .{ .status = 500, .provider = selection.provider.id, .model = selection.model, .stream = is_stream, .bytes_in = bytes_in };
    };
    const upstream_headers = buildHeaders(arena, headers, selection.provider, upstream_protocol, key) catch {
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
    protocol: ir.Protocol,
    key: []const u8,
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

    if (key.len > 0) {
        const auth_mode = switch (provider.auth) {
            .auto => if (protocol == .anthropic) config_mod.Auth.x_api_key else config_mod.Auth.bearer,
            else => provider.auth,
        };
        switch (auth_mode) {
            .x_api_key => try headers.append(arena, .{
                .name = "x-api-key",
                .value = key,
            }),
            .bearer => {
                const value = try std.fmt.allocPrint(arena, "Bearer {s}", .{key});
                try headers.append(arena, .{ .name = "authorization", .value = value });
            },
            .auto => unreachable,
        }
    }

    for (provider.headers) |header| {
        try headers.append(arena, .{ .name = header.name, .value = header.value });
    }

    return headers.items;
}

fn requestedGroup(config: *const Config, requested: []const u8) ?*const config_mod.Group {
    const model = std.mem.trim(u8, requested, " \t\r\n");

    if (isAuto(model)) {
        if (config_mod.findRoute(config, "auto")) |route| {
            if (route.group.len > 0) return config_mod.findGroup(config, route.group);
        }
        if (config.routes.len > 0 and config.routes[0].group.len > 0) {
            return config_mod.findGroup(config, config.routes[0].group);
        }
        return null;
    }
    if (std.mem.startsWith(u8, model, "group/")) {
        return config_mod.findGroup(config, model["group/".len..]);
    }
    if (config_mod.findGroup(config, model)) |group| return group;
    if (config_mod.findRoute(config, model)) |route| {
        if (route.group.len > 0) return config_mod.findGroup(config, route.group);
    }
    for (config.routes) |*route| {
        for (route.match) |pattern| {
            if (globMatch(pattern, model) and route.group.len > 0) {
                return config_mod.findGroup(config, route.group);
            }
        }
    }
    return null;
}

pub fn resolveRequest(
    config: *const Config,
    requested: []const u8,
    arena: std.mem.Allocator,
) !std.ArrayList(Selection) {
    return resolveRequestRotated(config, requested, arena, 0);
}

pub fn resolveRequestRotated(
    config: *const Config,
    requested: []const u8,
    arena: std.mem.Allocator,
    rotation: u64,
) !std.ArrayList(Selection) {
    if (config.providers.len == 0) return error.NoProviders;
    const model = std.mem.trim(u8, requested, " \t\r\n");
    var out = std.ArrayList(Selection).empty;

    if (isAuto(model)) {
        if (config_mod.findRoute(config, "auto")) |route| {
            try resolveRouteCandidates(config, route, arena, &out, rotation);
            return out;
        }
        if (config.routes.len > 0) {
            try resolveRouteCandidates(config, &config.routes[0], arena, &out, rotation);
            return out;
        }
        try appendUnique(arena, &out, try firstEnabled(config));
        return out;
    }

    if (std.mem.startsWith(u8, model, "auto/")) {
        // Magpie's found group: every provider whose model list has this
        // model, in provider order.
        const wanted = model["auto/".len..];
        if (wanted.len > 0) {
            for (config.providers) |*provider| {
                if (!provider.enabled) continue;
                for (provider.models) |candidate| {
                    if (std.mem.eql(u8, candidate, wanted)) {
                        try appendUnique(arena, &out, .{ .provider = provider, .model = wanted });
                        break;
                    }
                }
            }
            if (out.items.len > 0) return out;
        }
        return error.ModelNotFound;
    }

    if (std.mem.startsWith(u8, model, "group/")) {
        const id = model["group/".len..];
        if (config_mod.findGroup(config, id)) |group| {
            var stack: [16][]const u8 = undefined;
            try expandGroup(config, group, arena, &out, 0, &stack, rotation);
            if (out.items.len > 0) return out;
        }
        return error.ModelNotFound;
    }

    if (config_mod.findGroup(config, model)) |group| {
        var stack: [16][]const u8 = undefined;
        try expandGroup(config, group, arena, &out, 0, &stack, rotation);
        if (out.items.len > 0) return out;
        return error.ModelNotFound;
    }

    if (config_mod.findRoute(config, model)) |route| {
        try resolveRouteCandidates(config, route, arena, &out, rotation);
        if (out.items.len > 0) return out;
        return error.ModelNotFound;
    }

    for (config.routes) |*route| {
        for (route.match) |pattern| {
            if (globMatch(pattern, model)) {
                try resolveRouteCandidates(config, route, arena, &out, rotation);
                if (out.items.len > 0) return out;
                return error.ModelNotFound;
            }
        }
    }

    for (config.providers) |*provider| {
        if (!provider.enabled) continue;
        for (provider.models) |candidate| {
            if (std.mem.eql(u8, candidate, model)) {
                try appendUnique(arena, &out, .{ .provider = provider, .model = model });
                return out;
            }
        }
    }

    if (std.mem.findScalar(u8, model, '/')) |slash| {
        if (slash > 0 and slash + 1 < model.len) {
            if (config_mod.findProvider(config, model[0..slash])) |provider| {
                if (provider.enabled) {
                    try appendUnique(arena, &out, .{ .provider = provider, .model = model[slash + 1 ..] });
                    return out;
                }
            }
        }
    }

    var enabled_count: usize = 0;
    var only: ?*const Provider = null;
    for (config.providers) |*provider| {
        if (!provider.enabled) continue;
        enabled_count += 1;
        only = provider;
    }
    if (enabled_count == 1) {
        try appendUnique(arena, &out, .{ .provider = only.?, .model = model });
        return out;
    }

    return error.ModelNotFound;
}

fn resolveRouteCandidates(
    config: *const Config,
    route: *const config_mod.Route,
    arena: std.mem.Allocator,
    out: *std.ArrayList(Selection),
    rotation: u64,
) !void {
    if (route.group.len > 0) {
        if (config_mod.findGroup(config, route.group)) |group| {
            var stack: [16][]const u8 = undefined;
            try expandGroup(config, group, arena, out, 0, &stack, rotation);
        }
    } else {
        if (config_mod.findProvider(config, route.provider)) |provider| {
            if (provider.enabled) {
                try appendUnique(arena, out, .{ .provider = provider, .model = route.model });
            }
        }
    }

    for (route.fallback) |fallback| {
        if (config_mod.findProvider(config, fallback.provider)) |provider| {
            if (provider.enabled) {
                try appendUnique(arena, out, .{ .provider = provider, .model = fallback.model });
            }
        }
    }
}

fn expandGroup(
    config: *const Config,
    group: *const config_mod.Group,
    arena: std.mem.Allocator,
    out: *std.ArrayList(Selection),
    depth: usize,
    stack: *[16][]const u8,
    rotation: u64,
) std.mem.Allocator.Error!void {
    if (!group.enabled or depth >= stack.len) return;
    for (stack[0..depth]) |id| {
        if (std.mem.eql(u8, id, group.id)) return;
    }
    stack[depth] = group.id;

    var members: []const []const u8 = group.members;
    if (group.strategy == .manual) {
        var picked: ?usize = null;
        if (group.pick.len > 0) {
            for (group.members, 0..) |member, index| {
                if (std.mem.eql(u8, member, group.pick)) {
                    picked = index;
                    break;
                }
            }
        }
        if (picked) |index| {
            members = group.members[index .. index + 1];
        } else if (members.len > 1) {
            members = group.members[0..1];
        }
        try appendMembers(config, group, members, arena, out, depth, stack, rotation);
        return;
    }

    if (group.strategy == .weighted and group.members.len > 1) {
        const start = weightedStart(group, rotation);
        // Members from the weighted start, wrapping around, keep the
        // fallback order and spread first choices by weight.
        try appendMembers(config, group, group.members[start..], arena, out, depth, stack, rotation);
        try appendMembers(config, group, group.members[0..start], arena, out, depth, stack, rotation);
    } else {
        try appendMembers(config, group, members, arena, out, depth, stack, rotation);
    }

    // The group's patterns join after the named members, following the
    // catalog as Magpie's Group.Match does.
    if (group.match.len > 0) {
        for (group.match) |pattern| {
            for (config.providers) |*provider| {
                if (!provider.enabled) continue;
                for (provider.models) |model| {
                    const id = try std.fmt.allocPrint(arena, "{s}/{s}", .{ provider.id, model });
                    if (!memberOff(group, id) and globMatch(pattern, id)) {
                        try appendUnique(arena, out, .{ .provider = provider, .model = model });
                    }
                }
            }
        }
    }
}

fn appendMembers(
    config: *const Config,
    group: *const config_mod.Group,
    members: []const []const u8,
    arena: std.mem.Allocator,
    out: *std.ArrayList(Selection),
    depth: usize,
    stack: *[16][]const u8,
    rotation: u64,
) std.mem.Allocator.Error!void {
    for (members) |member| {
        if (memberOff(group, member)) continue;

        const parsed = config_mod.parseMember(member) orelse continue;
        switch (parsed) {
            .group => |id| {
                if (config_mod.findGroup(config, id)) |nested| {
                    try expandGroup(config, nested, arena, out, depth + 1, stack, rotation);
                }
            },
            .model => |target| {
                const provider = config_mod.findProvider(config, target.provider) orelse continue;
                if (!provider.enabled) continue;
                try appendUnique(arena, out, .{ .provider = provider, .model = target.model });
            },
        }
    }
}

fn memberOff(group: *const config_mod.Group, member: []const u8) bool {
    for (group.off) |disabled| {
        if (std.mem.eql(u8, disabled, member)) return true;
    }
    return false;
}

fn weightedStart(group: *const config_mod.Group, rotation: u64) usize {
    var total: u64 = 0;
    for (group.members, 0..) |_, index| total += memberWeight(group, index);
    if (total == 0) return 0;
    var slot = rotation % total;
    for (group.members, 0..) |_, index| {
        const weight = memberWeight(group, index);
        if (slot < weight) return index;
        slot -= weight;
    }
    return 0;
}

fn memberWeight(group: *const config_mod.Group, index: usize) u64 {
    if (index < group.weights.len and group.weights[index] > 0) return group.weights[index];
    return 1;
}

fn appendUnique(arena: std.mem.Allocator, out: *std.ArrayList(Selection), selection: Selection) !void {
    for (out.items) |candidate| {
        if (candidate.provider == selection.provider and
            std.mem.eql(u8, candidate.model, selection.model))
        {
            return;
        }
    }
    try out.append(arena, selection);
}

fn globMatch(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var star_text: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == text[t])) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_text = t;
            p += 1;
        } else if (star) |star_index| {
            p = star_index + 1;
            star_text += 1;
            t = star_text;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

pub fn select(config: *const Config, requested: []const u8) SelectError!Selection {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const list = resolveRequest(config, requested, arena.allocator()) catch |err| switch (err) {
        error.OutOfMemory => return error.ModelNotFound,
        else => |e| return e,
    };
    if (list.items.len == 0) return error.ModelNotFound;
    return list.items[0];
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

fn groupConfig(allocator: std.mem.Allocator) !std.json.Parsed(Config) {
    return config_mod.parse(allocator,
        \\{
        \\  "providers": [
        \\    {"id": "a", "base_url": "https://a.example", "models": ["m-a"]},
        \\    {"id": "b", "kind": "openai", "base_url": "https://b.example", "models": ["m-b"]},
        \\    {"id": "c", "base_url": "https://c.example", "models": ["m-c"]}
        \\  ],
        \\  "groups": [
        \\    {"id": "g1", "name": "Main", "members": ["a/m-a", "b/m-b", "group/g2"]},
        \\    {"id": "g2", "name": "Fallback", "members": ["c/m-c"]},
        \\    {"id": "manual", "strategy": "manual", "members": ["a/m-a", "b/m-b"], "pick": "b/m-b"}
        \\  ],
        \\  "routes": [
        \\    {"name": "auto", "group": "g1"},
        \\    {"name": "claude", "group": "g2", "match": ["claude-*"]}
        \\  ]
        \\}
    );
}

test "routing groups expand in order" {
    var parsed = try groupConfig(testing.allocator);
    defer parsed.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const candidates = try resolveRequest(&parsed.value, "auto", arena);
    try testing.expectEqual(@as(usize, 3), candidates.items.len);
    try testing.expectEqualStrings("a", candidates.items[0].provider.id);
    try testing.expectEqualStrings("m-a", candidates.items[0].model);
    try testing.expectEqualStrings("b", candidates.items[1].provider.id);
    try testing.expectEqualStrings("c", candidates.items[2].provider.id);
}

test "group name, nested group, and manual pick" {
    var parsed = try groupConfig(testing.allocator);
    defer parsed.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const nested = try resolveRequest(&parsed.value, "group/g2", arena);
    try testing.expectEqual(@as(usize, 1), nested.items.len);
    try testing.expectEqualStrings("c", nested.items[0].provider.id);

    const manual = try resolveRequest(&parsed.value, "manual", arena);
    try testing.expectEqual(@as(usize, 1), manual.items.len);
    try testing.expectEqualStrings("b", manual.items[0].provider.id);
}

test "route match glob and provider prefix" {
    var parsed = try groupConfig(testing.allocator);
    defer parsed.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const matched = try resolveRequest(&parsed.value, "claude-sonnet-4-5", arena);
    try testing.expectEqualStrings("c", matched.items[0].provider.id);

    const prefixed = try resolveRequest(&parsed.value, "b/m-b", arena);
    try testing.expectEqualStrings("b", prefixed.items[0].provider.id);
    try testing.expectEqualStrings("m-b", prefixed.items[0].model);
}

test "group cycle is bounded" {
    var parsed = try config_mod.parse(testing.allocator,
        \\{
        \\  "providers": [{"id": "a", "base_url": "https://a.example", "models": ["m"]}],
        \\  "groups": [
        \\    {"id": "x", "members": ["group/y"]},
        \\    {"id": "y", "members": ["group/x"]}
        \\  ],
        \\  "routes": [{"name": "auto", "group": "x"}]
        \\}
    );
    defer parsed.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const result = try resolveRequest(&parsed.value, "auto", arena_state.allocator());
    try testing.expectEqual(@as(usize, 0), result.items.len);
}

test "config rejects unknown group member" {
    try testing.expectError(error.InvalidJson, config_mod.parse(testing.allocator,
        \\{
        \\  "providers": [{"id": "a", "base_url": "https://a.example"}],
        \\  "groups": [{"id": "g", "members": ["missing/model"]}]
        \\}
    ));
}

test "group match patterns and off members" {
    var parsed = try config_mod.parse(testing.allocator,
        \\{
        \\  "providers": [
        \\    {"id": "a", "base_url": "https://a.example", "models": ["m-a", "m-a2"]},
        \\    {"id": "b", "kind": "openai", "base_url": "https://b.example", "models": ["m-b"]}
        \\  ],
        \\  "groups": [
        \\    {"id": "matched", "match": ["a/*"], "off": ["a/m-a2"]},
        \\    {"id": "named", "members": ["a/m-a", "b/m-b"], "off": ["a/m-a"]}
        \\  ],
        \\  "routes": [{"name": "auto", "group": "matched"}]
        \\}
    );
    defer parsed.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const matched = try resolveRequest(&parsed.value, "group/matched", arena);
    try testing.expectEqual(@as(usize, 1), matched.items.len);
    try testing.expectEqualStrings("a", matched.items[0].provider.id);
    try testing.expectEqualStrings("m-a", matched.items[0].model);

    _ = arena_state.reset(.retain_capacity);
    const named = try resolveRequest(&parsed.value, "group/named", arena);
    try testing.expectEqual(@as(usize, 1), named.items.len);
    try testing.expectEqualStrings("b", named.items[0].provider.id);
}

test "weighted group spreads the first candidate" {
    var parsed = try config_mod.parse(testing.allocator,
        \\{
        \\  "providers": [
        \\    {"id": "a", "base_url": "https://a.example", "models": ["m-a"]},
        \\    {"id": "b", "kind": "openai", "base_url": "https://b.example", "models": ["m-b"]}
        \\  ],
        \\  "groups": [
        \\    {"id": "w", "strategy": "weighted", "members": ["a/m-a", "b/m-b"], "weights": [1, 3]}
        \\  ],
        \\  "routes": [{"name": "auto", "group": "w"}]
        \\}
    );
    defer parsed.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first_ids = [_][]const u8{ "a", "b", "b", "b" };
    for (first_ids, 0..) |want, rotation| {
        _ = arena_state.reset(.retain_capacity);
        const list = try resolveRequestRotated(&parsed.value, "auto", arena, rotation);
        try testing.expectEqual(@as(usize, 2), list.items.len);
        try testing.expectEqualStrings(want, list.items[0].provider.id);
    }
}

test "auto/<model> finds every provider that serves it" {
    var parsed = try config_mod.parse(testing.allocator,
        \\{
        \\  "providers": [
        \\    {"id": "a", "base_url": "https://a.example", "models": ["shared", "a-only"]},
        \\    {"id": "b", "kind": "openai", "base_url": "https://b.example", "models": ["shared"]}
        \\  ]
        \\}
    );
    defer parsed.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const shared = try resolveRequest(&parsed.value, "auto/shared", arena);
    try testing.expectEqual(@as(usize, 2), shared.items.len);
    try testing.expectEqualStrings("a", shared.items[0].provider.id);
    try testing.expectEqualStrings("b", shared.items[1].provider.id);

    _ = arena_state.reset(.retain_capacity);
    const single = try resolveRequest(&parsed.value, "auto/a-only", arena);
    try testing.expectEqual(@as(usize, 1), single.items.len);
    try testing.expectEqualStrings("a", single.items[0].provider.id);
}
