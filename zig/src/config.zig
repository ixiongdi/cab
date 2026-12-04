//! Runtime configuration for the Zig gateway.
//!
//! Pure std.json: no external dependencies. The config lives outside the
//! repository (default `~/.cabz/config.json`) because it contains API keys.

const std = @import("std");

pub const ProviderKind = enum {
    /// Anthropic Messages API (`/v1/messages`).
    anthropic,
    /// OpenAI Chat Completions API (`/v1/chat/completions`).
    openai,
    /// OpenAI Responses API (`/v1/responses`).
    openai_responses,
};

pub const Auth = enum {
    /// Pick based on provider kind: x-api-key for Anthropic, bearer for OpenAI.
    auto,
    /// Magpie's default for a third-party Anthropic API: the key in both
    /// x-api-key and Authorization. Chat/Responses still get Bearer, and
    /// Anthropic's own API gets x-api-key alone.
    both,
    x_api_key,
    bearer,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Endpoints = struct {
    anthropic: []const u8 = "",
    chat: []const u8 = "",
    responses: []const u8 = "",
    gemini: []const u8 = "",
};

pub const Key = struct {
    name: []const u8 = "",
    key: []const u8 = "",
    off: bool = false,
    protocol: []const u8 = "",
    weight: u32 = 0,
};

pub const Provider = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    kind: ProviderKind = .anthropic,
    base_url: []const u8 = "",
    /// Per-protocol bases, as Magpie's providers.json keeps them. Empty
    /// entries fall back to `base_url`/`kind`.
    endpoints: Endpoints = .{},
    api_key: []const u8 = "",
    /// Magpie keys/accounts. `api_key` is the first on key for code that
    /// still reads the single-key shape.
    keys: []const Key = &.{},
    /// Magpie's key routing: "" (smart), order, rotate, usage, weight, drain.
    routing: []const u8 = "",
    /// 429 with quota left goes behind the other providers.
    sink: bool = false,
    /// Magpie's `patience` seconds: -1 waits no patience round, 0 follows
    /// the group's (or the 60s default), positive is capped at 240.
    patience: i32 = 0,
    auth: Auth = .auto,
    models: []const []const u8 = &.{},
    /// Extra upstream headers, e.g. anthropic-beta.
    headers: []const Header = &.{},
    enabled: bool = true,
};

pub const Fallback = struct {
    provider: []const u8,
    model: []const u8,
};

pub const AffinityMode = enum {
    /// Keep a conversation on the provider/model that answered it, falling
    /// back when it is unavailable.
    auto,
    /// Same as auto; reserved for Magpie's per-request turn mode.
    session,
    /// Prefer the pinned provider but fail over when it is unavailable.
    off,
    /// Keep a conversation on the pinned provider; fail when it is gone.
    strict,
};

pub const Strategy = enum {
    /// Members are tried in the order written.
    ordered,
    /// Weights are kept for a weighted rotation; the first slice orders by
    /// the member list and leaves the distribution to the next milestone.
    weighted,
    /// `pick` is used, or the first member when it is empty.
    manual,
};

/// A routing group, as Magpie's `provider.Group` has it: an ordered list of
/// `provider/model` or `group/<id>` members. A request that names a group is
/// served by its members in that order.
pub const Group = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    strategy: Strategy = .ordered,
    members: []const []const u8 = &.{},
    /// Parallel to `members`; empty means every member weighs one.
    weights: []const u32 = &.{},
    /// Members switched off, kept in place for a later re-enable.
    off: []const []const u8 = &.{},
    /// Glob patterns over `provider/model` whose current models join the
    /// group after the named members.
    match: []const []const u8 = &.{},
    /// The member a manual group sends every request to.
    pick: []const u8 = "",
    /// 429 with quota left goes behind the others (kept for the next port).
    sink: bool = false,
    /// Seconds to wait for the first streamed token (kept for the next port).
    first_token: u32 = 0,
    /// Seconds to keep retrying after every member failed retryably;
    /// -1 turns patience off, 0 follows Magpie's GroupPatience setting
    /// (unported, so 60s).
    patience: i32 = 0,
    enabled: bool = true,
};

pub const Route = struct {
    /// Name the agent asks for (e.g. `auto`, `claude/cab/auto`).
    name: []const u8 = "auto",
    /// Provider id from `providers`; empty when `group` is set.
    provider: []const u8 = "",
    /// Upstream model id; empty when `group` is set.
    model: []const u8 = "",
    /// Routing group id or name; empty for a direct provider/model route.
    group: []const u8 = "",
    /// Glob patterns over the requested model (e.g. `claude-*`, `gpt-*`).
    match: []const []const u8 = &.{},
    /// Tried in order after the route's primary candidates.
    fallback: []const Fallback = &.{},
};

pub const Config = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 3125,
    /// When empty, auth is disabled (local development only).
    gateway_key: []const u8 = "",
    /// Directory for request logs. Empty means `~/.cabz/logs`.
    log_dir: []const u8 = "",
    /// Delete daily JSONL files older than this many days (0 = keep forever).
    log_retention_days: u32 = 30,
    /// Upstream attempts per request, across the route's fallback list.
    max_attempts: u32 = 3,
    /// How long a provider rests after a retryable failure.
    fallback_cooldown_seconds: u32 = 60,
    /// Conversation affinity: auto/session/off/strict.
    affinity: AffinityMode = .auto,
    /// Affinity file; empty means ~/.cabz/affinity.json.
    affinity_file: []const u8 = "",
    /// Static UI directory (e.g. web/dist); empty uses the embedded fallback.
    ui_dir: []const u8 = "",
    /// Drop affinity pins not seen for this long (0 keeps them forever).
    affinity_ttl_seconds: u32 = 7 * 24 * 60 * 60,
    max_body_bytes: usize = 100 * 1024 * 1024,
    providers: []const Provider = &.{},
    groups: []const Group = &.{},
    routes: []const Route = &.{},
};

pub const ParseError = error{
    ConfigTooLarge,
    OutOfMemory,
    InvalidJson,
};

/// Parse and validate a config document. The returned `Parsed` owns all
/// strings; keep it alive for as long as the config is used.
pub fn parse(
    allocator: std.mem.Allocator,
    data: []const u8,
) !std.json.Parsed(Config) {
    var parsed = std.json.parseFromSlice(Config, allocator, data, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    errdefer parsed.deinit();
    try validate(&parsed.value);
    return parsed;
}

/// Load and parse a config file. Caller owns the returned `Parsed`.
pub fn load(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) !std.json.Parsed(Config) {
    const data = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        allocator,
        .limited(8 * 1024 * 1024),
    ) catch |err| switch (err) {
        error.StreamTooLong => return error.ConfigTooLarge,
        else => return err,
    };
    defer allocator.free(data);
    return parse(allocator, data);
}

fn validate(config: *const Config) !void {
    if (config.port == 0) return error.InvalidJson;
    if (config.host.len == 0) return error.InvalidJson;
    if (config.max_attempts == 0) return error.InvalidJson;

    for (config.providers, 0..) |provider, index| {
        if (provider.id.len == 0) return error.InvalidJson;
        if (provider.base_url.len > 0 and
            !std.mem.startsWith(u8, provider.base_url, "http://") and
            !std.mem.startsWith(u8, provider.base_url, "https://"))
        {
            return error.InvalidJson;
        }
        inline for (.{ provider.endpoints.anthropic, provider.endpoints.chat, provider.endpoints.responses, provider.endpoints.gemini }) |url| {
            if (url.len > 0 and
                !std.mem.startsWith(u8, url, "http://") and
                !std.mem.startsWith(u8, url, "https://"))
            {
                return error.InvalidJson;
            }
        }
        if (provider.base_url.len == 0 and
            provider.endpoints.anthropic.len == 0 and
            provider.endpoints.chat.len == 0 and
            provider.endpoints.responses.len == 0 and
            provider.endpoints.gemini.len == 0)
        {
            return error.InvalidJson;
        }
        for (config.providers[0..index]) |other| {
            if (std.mem.eql(u8, provider.id, other.id)) return error.InvalidJson;
        }
    }

    for (config.groups, 0..) |group, index| {
        if (group.id.len == 0) return error.InvalidJson;
        if (group.weights.len != 0 and group.weights.len != group.members.len) return error.InvalidJson;
        for (config.groups[0..index]) |other| {
            if (std.mem.eql(u8, group.id, other.id)) return error.InvalidJson;
        }
        for (group.match) |pattern| {
            if (pattern.len == 0) return error.InvalidJson;
        }
        for (group.members) |member| {
            const parsed = parseMember(member) orelse return error.InvalidJson;
            switch (parsed) {
                .group => |id| if (findGroup(config, id) == null) return error.InvalidJson,
                .model => |target| {
                    if (findProvider(config, target.provider) == null) return error.InvalidJson;
                    if (target.model.len == 0) return error.InvalidJson;
                },
            }
        }
    }

    for (config.routes, 0..) |route, index| {
        if (route.name.len == 0) return error.InvalidJson;
        for (config.routes[0..index]) |other| {
            if (std.mem.eql(u8, route.name, other.name)) return error.InvalidJson;
        }
        if (route.group.len > 0) {
            if (findGroup(config, route.group) == null) return error.InvalidJson;
        } else {
            if (route.model.len == 0) return error.InvalidJson;
            _ = findProvider(config, route.provider) orelse return error.InvalidJson;
        }
        for (route.match) |pattern| {
            if (pattern.len == 0) return error.InvalidJson;
        }
        for (route.fallback) |fallback| {
            if (fallback.model.len == 0) return error.InvalidJson;
            _ = findProvider(config, fallback.provider) orelse return error.InvalidJson;
        }
    }
}

pub const Member = union(enum) {
    group: []const u8,
    model: struct { provider: []const u8, model: []const u8 },
};

/// Parse `group/<id>` or `provider/model` (the model may contain `/`).
pub fn parseMember(member: []const u8) ?Member {
    const text = std.mem.trim(u8, member, " \t");
    if (text.len == 0) return null;
    if (std.mem.startsWith(u8, text, "group/")) {
        const id = text["group/".len..];
        if (id.len == 0) return null;
        return .{ .group = id };
    }
    const slash = std.mem.findScalar(u8, text, '/') orelse return null;
    if (slash == 0 or slash + 1 >= text.len) return null;
    return .{ .model = .{ .provider = text[0..slash], .model = text[slash + 1 ..] } };
}

pub fn findGroup(config: *const Config, id_or_name: []const u8) ?*const Group {
    for (config.groups) |*group| {
        if (std.mem.eql(u8, group.id, id_or_name) or std.mem.eql(u8, group.name, id_or_name)) {
            return group;
        }
    }
    return null;
}

pub fn findProvider(config: *const Config, id: []const u8) ?*const Provider {
    for (config.providers) |*provider| {
        if (std.mem.eql(u8, provider.id, id)) return provider;
    }
    return null;
}

pub fn findRoute(config: *const Config, name: []const u8) ?*const Route {
    for (config.routes) |*route| {
        if (std.mem.eql(u8, route.name, name)) return route;
    }
    return null;
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "parse minimal config" {
    var parsed = try parse(testing.allocator,
        \\{"providers":[{"id":"p","base_url":"https://example.com","api_key":"k"}]}
    );
    defer parsed.deinit();

    const config = &parsed.value;
    try testing.expectEqual(@as(u16, 3125), config.port);
    try testing.expectEqualStrings("127.0.0.1", config.host);
    try testing.expectEqual(@as(usize, 1), config.providers.len);
    try testing.expectEqualStrings("p", config.providers[0].id);
    try testing.expectEqual(ProviderKind.anthropic, config.providers[0].kind);
    try testing.expect(config.providers[0].enabled);
}

test "parse full config with routes and unknown fields" {
    var parsed = try parse(testing.allocator,
        \\{
        \\  "host": "127.0.0.1",
        \\  "port": 4000,
        \\  "gateway_key": "secret",
        \\  "max_body_bytes": 1234,
        \\  "log_retention_days": 7,
        \\  "max_attempts": 2,
        \\  "fallback_cooldown_seconds": 15,
        \\  "future_field": {"ignored": true},
        \\  "providers": [{
        \\    "id": "up",
        \\    "kind": "openai",
        \\    "base_url": "https://example.com/v1",
        \\    "api_key": "sk-x",
        \\    "auth": "bearer",
        \\    "models": ["gpt-4o"],
        \\    "headers": [{"name":"x-test","value":"1"}]
        \\  }],
        \\  "routes": [{"name":"auto","provider":"up","model":"gpt-4o"}]
        \\}
    );
    defer parsed.deinit();

    const config = &parsed.value;
    try testing.expectEqual(@as(u16, 4000), config.port);
    try testing.expectEqualStrings("secret", config.gateway_key);
    try testing.expectEqual(@as(usize, 1234), config.max_body_bytes);
    try testing.expectEqual(@as(u32, 7), config.log_retention_days);
    try testing.expectEqual(@as(u32, 2), config.max_attempts);
    try testing.expectEqual(@as(u32, 15), config.fallback_cooldown_seconds);
    try testing.expectEqual(ProviderKind.openai, config.providers[0].kind);
    try testing.expectEqual(Auth.bearer, config.providers[0].auth);
    try testing.expectEqualStrings("gpt-4o", config.providers[0].models[0]);
    try testing.expectEqualStrings("x-test", config.providers[0].headers[0].name);
    try testing.expectEqualStrings("auto", config.routes[0].name);
}

test "reject invalid provider url" {
    try testing.expectError(error.InvalidJson, parse(testing.allocator,
        \\{"providers":[{"id":"p","base_url":"example.com"}]}
    ));
}

test "reject route with unknown provider" {
    try testing.expectError(error.InvalidJson, parse(testing.allocator,
        \\{
        \\  "providers":[{"id":"p","base_url":"https://example.com"}],
        \\  "routes":[{"name":"auto","provider":"missing","model":"m"}]
        \\}
    ));
}
