//! Magpie-compatible `providers.json` reader.
//!
//! This is the first ported Magpie module: it reads the same file Magpie
//! keeps at `~/.config/magpie/providers.json` and maps the common shape
//! (providers, keys, groups, fallback models) onto cabz's runtime config.
//! Unknown Magpie fields are ignored, so a newer Magpie file still loads.

const std = @import("std");
const config_mod = @import("config.zig");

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
    key: []const u8 = "",
    keys: []const Key = &.{},
    chat: []const u8 = "",
    responses: []const u8 = "",
    anthropic: []const u8 = "",
    gemini: []const u8 = "",
    baseAPI: []const u8 = "",
    models: []const []const u8 = &.{},
    fallback: []const []const u8 = &.{},
    routing: []const u8 = "",
    sink: bool = false,
    off: bool = false,
    /// Magpie's `patience` seconds: -1 waits no patience round, 0 follows
    /// the group's (or the 60s default), positive is capped at 240.
    patience: i32 = 0,
    /// Magpie's `authHeader`: "" sends both x-api-key and Authorization,
    /// "x-api-key" or "bearer" narrows it to one.
    authHeader: []const u8 = "",
};

pub const Group = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    members: []const []const u8 = &.{},
    match: []const []const u8 = &.{},
    off: []const []const u8 = &.{},
    pick: []const u8 = "",
    routing: []const u8 = "",
    strategy: []const u8 = "",
    sink: bool = false,
    firstToken: u32 = 0,
    patience: i32 = 0,
};

pub const File = struct {
    providers: []const Provider = &.{},
    groups: []const Group = &.{},
};

pub const LoadError = error{
    OutOfMemory,
    InvalidJson,
    TooLarge,
};

pub fn parse(allocator: std.mem.Allocator, data: []const u8) LoadError!File {
    return std.json.parseFromSliceLeaky(File, allocator, data, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
}

pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) LoadError!File {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.StreamTooLong => return error.TooLarge,
        else => return error.InvalidJson,
    };
    return parse(allocator, data);
}

/// Map Magpie's providers/groups onto cabz's runtime config. The first
/// usable endpoint becomes the provider's kind; a group named `auto` or the
/// first group becomes the `auto` route. Multi-key and multi-endpoint
/// selection is the next ported module; today the first on key is used.
pub fn toConfig(allocator: std.mem.Allocator, file: File) !config_mod.Config {
    var providers = std.ArrayList(config_mod.Provider).empty;
    for (file.providers) |provider| {
        if (provider.off or provider.id.len == 0) continue;
        const endpoint = chooseEndpoint(provider) orelse continue;
        const api_key = firstKey(provider) orelse continue;
        try providers.append(allocator, .{
            .id = try allocator.dupe(u8, provider.id),
            .name = try allocator.dupe(u8, if (provider.name.len > 0) provider.name else provider.id),
            .kind = endpoint.kind,
            .base_url = try allocator.dupe(u8, endpoint.url),
            .endpoints = .{
                .anthropic = try allocator.dupe(u8, provider.anthropic),
                .chat = try allocator.dupe(u8, provider.chat),
                .responses = try allocator.dupe(u8, provider.responses),
                .gemini = try allocator.dupe(u8, provider.gemini),
            },
            .api_key = try allocator.dupe(u8, api_key),
            .keys = try mapKeys(allocator, provider.keys),
            .routing = try allocator.dupe(u8, provider.routing),
            .sink = provider.sink,
            .patience = provider.patience,
            // Magpie's default for a third-party Anthropic API: the key in
            // both x-api-key and Authorization (authHeader narrows it to
            // one); Chat/Responses use Bearer.
            .auth = authMode(provider.authHeader),
            .models = try dupeList(allocator, provider.models),
            .enabled = true,
        });
    }

    var groups = std.ArrayList(config_mod.Group).empty;
    for (file.groups) |group| {
        if (group.id.len == 0) continue;
        try groups.append(allocator, .{
            .id = try allocator.dupe(u8, group.id),
            .name = try allocator.dupe(u8, if (group.name.len > 0) group.name else group.id),
            .strategy = if (group.pick.len > 0) .manual else .ordered,
            .members = try dupeList(allocator, group.members),
            .off = try dupeList(allocator, group.off),
            .match = try dupeList(allocator, group.match),
            .pick = try allocator.dupe(u8, group.pick),
            .sink = group.sink,
            .first_token = group.firstToken,
            .patience = group.patience,
            .enabled = true,
        });
    }

    var routes = std.ArrayList(config_mod.Route).empty;
    if (groups.items.len > 0) {
        var auto_group = groups.items[0];
        for (groups.items) |group| {
            if (std.mem.eql(u8, group.id, "auto")) {
                auto_group = group;
                break;
            }
        }
        try routes.append(allocator, .{
            .name = try allocator.dupe(u8, "auto"),
            .group = try allocator.dupe(u8, auto_group.id),
        });
    } else if (providers.items.len > 0) {
        const provider = providers.items[0];
        const model = if (provider.models.len > 0) provider.models[0] else "auto";
        try routes.append(allocator, .{
            .name = try allocator.dupe(u8, "auto"),
            .provider = try allocator.dupe(u8, provider.id),
            .model = try allocator.dupe(u8, model),
        });
    }

    return .{
        .host = "127.0.0.1",
        .port = 3125,
        .gateway_key = "",
        .providers = providers.items,
        .groups = groups.items,
        .routes = routes.items,
    };
}

const Endpoint = struct {
    kind: config_mod.ProviderKind,
    url: []const u8,
};

/// Magpie's `authHeader`: "" sends the key in both x-api-key and
/// Authorization (its default for a third-party Anthropic API),
/// "x-api-key" and "bearer" narrow it to one. Any other value falls back
/// to both, as Magpie's switch does.
fn authMode(value: []const u8) config_mod.Auth {
    if (std.mem.eql(u8, value, "x-api-key")) return .x_api_key;
    if (std.mem.eql(u8, value, "bearer")) return .bearer;
    return .both;
}

fn chooseEndpoint(provider: Provider) ?Endpoint {
    // The user's Base API pick wins when it points at a URL they set.
    if (std.mem.eql(u8, provider.baseAPI, "chat") and provider.chat.len > 0) {
        return .{ .kind = .openai, .url = provider.chat };
    }
    if (std.mem.eql(u8, provider.baseAPI, "responses") and provider.responses.len > 0) {
        return .{ .kind = .openai_responses, .url = provider.responses };
    }
    if (std.mem.eql(u8, provider.baseAPI, "anthropic") and provider.anthropic.len > 0) {
        return .{ .kind = .anthropic, .url = provider.anthropic };
    }
    if (provider.chat.len > 0) return .{ .kind = .openai, .url = provider.chat };
    if (provider.responses.len > 0) return .{ .kind = .openai_responses, .url = provider.responses };
    if (provider.anthropic.len > 0) return .{ .kind = .anthropic, .url = provider.anthropic };
    return null;
}

fn firstKey(provider: Provider) ?[]const u8 {
    if (provider.key.len > 0) return provider.key;
    for (provider.keys) |key| {
        if (!key.off and key.key.len > 0) return key.key;
    }
    return null;
}

fn mapKeys(allocator: std.mem.Allocator, keys: []const Key) ![]const config_mod.Key {
    var list = std.ArrayList(config_mod.Key).empty;
    for (keys) |key| {
        try list.append(allocator, .{
            .name = try allocator.dupe(u8, key.name),
            .key = try allocator.dupe(u8, key.key),
            .off = key.off,
            .protocol = try allocator.dupe(u8, key.protocol),
            .weight = key.weight,
        });
    }
    return list.items;
}

fn dupeList(allocator: std.mem.Allocator, values: []const []const u8) ![]const []const u8 {
    var list = std.ArrayList([]const u8).empty;
    for (values) |value| try list.append(allocator, try allocator.dupe(u8, value));
    return list.items;
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

test "read Magpie providers and groups" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const file = try parse(arena,
        \\{
        \\  "providers": [
        \\    {"id": "p1", "name": "P1", "key": "k1", "chat": "https://p1.example/v1",
        \\     "anthropic": "https://p1.example", "models": ["m1", "m2"], "fallback": ["p2/m3"]},
        \\    {"id": "p2", "name": "P2", "keys": [{"key": "k2", "off": false}],
        \\     "responses": "https://p2.example/v1", "models": ["m3"]},
        \\    {"id": "off", "off": true, "chat": "https://off.example/v1", "models": ["x"]}
        \\  ],
        \\  "groups": [
        \\    {"id": "coding", "name": "Coding", "members": ["p1/m1", "p2/m3", "p1/m2"], "off": ["p1/m2"]},
        \\    {"id": "manual", "members": ["p1/m1", "p2/m3"], "pick": "p2/m3"}
        \\  ]
        \\}
    );

    try testing.expectEqual(@as(usize, 3), file.providers.len);

    const config = try toConfig(arena, file);
    try testing.expectEqual(@as(usize, 2), config.providers.len);
    try testing.expectEqual(config_mod.ProviderKind.openai, config.providers[0].kind);
    try testing.expectEqualStrings("k1", config.providers[0].api_key);
    try testing.expectEqual(@as(usize, 2), config.groups.len);
    try testing.expectEqual(@as(usize, 3), config.groups[0].members.len);
    try testing.expectEqual(@as(usize, 1), config.groups[0].off.len);
    try testing.expectEqual(config_mod.Strategy.manual, config.groups[1].strategy);
    try testing.expectEqualStrings("coding", config.routes[0].group);
}

test "base API pick wins" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const file = try parse(arena,
        \\{"providers":[{"id":"p","key":"k","chat":"https://chat.example/v1",
        \\"anthropic":"https://anthropic.example","baseAPI":"anthropic","models":["m"]}]}
    );
    try testing.expectEqualStrings("anthropic", file.providers[0].baseAPI);
    const config = try toConfig(arena, file);
    try testing.expectEqual(config_mod.ProviderKind.anthropic, config.providers[0].kind);
}

test "authHeader maps to Magpie's header choice" {
    try testing.expectEqual(config_mod.Auth.both, authMode(""));
    try testing.expectEqual(config_mod.Auth.x_api_key, authMode("x-api-key"));
    try testing.expectEqual(config_mod.Auth.bearer, authMode("bearer"));
    try testing.expectEqual(config_mod.Auth.both, authMode("anything else"));
}
