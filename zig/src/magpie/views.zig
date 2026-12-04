//! Magpie-mode JSON bodies: the info endpoint, the Ollama compatibility
//! views, the model list, and the management API's read-only views.
//!
//! Everything here is built from the raw providers.json/settings.json/
//! caller-keys.json documents, never from the lossy cabz config, and never
//! carries a secret: provider keys are masked, and caller keys are shown as
//! `access.Mask` shows them. The management views are a reduced form of the
//! Go GUI's answers: the fields a script needs are there with the same
//! names, while catalog-derived fields (efforts, context windows, images)
//! and M6's mutations are not yet (see parity/matrix.md).

const std = @import("std");
const json_doc = @import("json_doc.zig");
const agents = @import("agents.zig");
const presets = @import("presets.zig");
const providers_json = @import("providers_json.zig");
const caller_keys = @import("caller_keys.zig");
const fsutil = @import("fsutil.zig");
const refs = @import("refs.zig");
const settings_json = @import("settings_json.zig");
const usage_ledger = @import("usage_ledger.zig");

/// The APIs `GET /` names: `gateway.info`'s list, in its order.
pub const apis = [_][]const u8{
    "/v1/chat/completions",
    "/v1/responses",
    "/v1/messages",
    "/v1/systemone",
    "/v1beta/models/{model}:generateContent",
    "/v1/images/generations",
    "/v1/images/edits",
    "/v1/videos",
    "/v1/magpie/native/{provider}/{path}",
    "/v1/embeddings",
    "/v1/rerank",
    "/v1/decisions",
    "/v1/audio/transcriptions",
    "/v1/audio/translations",
    "/v1/audio/speech",
    "/v1/realtime",
    "/v1/magpie/quotas",
    "/v1/magpie/quotas/history",
    "/v1/magpie/accounts",
    "/v1/magpie/usage",
    "/v1/magpie/usage/requests",
    "/v1/magpie/route",
    "/v1/magpie/statusline",
    "/v1/magpie/trace",
    "/v1/magpie/mcp",
    "/mcp/magpie/web-search",
    "/mcp/magpie/vision",
    "/mcp/magpie/memory",
    "/mcp/magpie/sessions",
    "/mcp/magpie/settings",
    "/mcp/magpie/artifacts",
    "/mcp/magpie/image",
    "/mcp/magpie/browser",
    "/mcp/magpie/tools",
    "/mcp/magpie/hub",
    "/mcp/magpie/hub/{agent}",
};

pub const InfoOptions = struct {
    version: []const u8,
    models: usize,
    /// Told only to a request from this computer, as `gateway.info` does.
    pid: ?i32 = null,
    serves: ?[]const u8 = null,
};

/// One model row, as `/api/tags`, `/v1/models` and the CLI list it: a
/// saved group (`group/<id>`), a found group (`auto/<model>`) or a
/// `provider/model`.
pub const Entry = struct {
    id: []const u8,
    name: []const u8,
    provider_id: []const u8 = "",
    provider_name: []const u8 = "",
    model: []const u8 = "",
    group: []const u8 = "",
    auto: bool = false,
    /// `owned_by`: the provider the row is served by (a found group's is
    /// its first member's, as `buildGroupEntries` takes `ms[0].Provider`).
    owned_by: []const u8 = "",
    /// `display_name`: `Entry.PlainName`, the name alone.
    display_name: []const u8 = "",
    /// `magpie_label`: `Entry.Label`, the name and its provider (or
    /// "routing group") after it.
    label: []const u8 = "",
    /// `native_endpoints`: the APIs a request for the model is relayed on
    /// as it is. None for a group or a Gemini-only provider, as
    /// `provider.NativeEndpoints` filters Gemini out (`Protocols` is Chat,
    /// Responses, Anthropic).
    native: []const []const u8 = &.{},
    /// A group row's members (`provider/model`), the providers' names and
    /// their icons, one each, as `gwGroupJSON` lists them. Empty for a
    /// model's row.
    group_members: []const []const u8 = &.{},
    group_providers: []const []const u8 = &.{},
    group_icons: []const []const u8 = &.{},
};

/// A routing group as `gwGroupJSON` lists it in the admin view: the id a
/// request names (`auto/<model>` or `group/<id>`), its name, its
/// providers' names and icons, and its members' ids.
pub const GatewayGroup = struct {
    id: []const u8,
    name: []const u8,
    icons: []const []const u8,
    providers: []const []const u8,
    members: []const []const u8,
};

pub const GatewayView = struct {
    url: []const u8,
    lan: bool,
    models: usize,
    /// The serving process: its version, pid and how it was started, as
    /// `servedBy` tells another magpie (#2606).
    version: []const u8 = "",
    pid: i32 = 0,
    serves: []const u8 = "",
    /// `archive`: the local request archive's switch, folder and cap.
    archive_on: bool = false,
    archive_folder: []const u8 = "",
    archive_cap: i64 = 0,
};

fn arrayValue(allocator: std.mem.Allocator) std.json.Value {
    return .{ .array = std.json.Array.init(allocator) };
}

fn stringArray(allocator: std.mem.Allocator, items: []const []const u8) !std.json.Value {
    var array: std.json.Array = .init(allocator);
    errdefer array.deinit();
    for (items) |item| try array.append(.{ .string = item });
    return .{ .array = array };
}

fn stringify(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    const body = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(body);
    const out = try allocator.alloc(u8, body.len + 1);
    @memcpy(out[0..body.len], body);
    out[body.len] = '\n';
    return out;
}

/// Info is `GET /`: the name, the version, the catalog size, the APIs, and
/// for a request from this computer the pid and how it was started.
pub fn infoBody(allocator: std.mem.Allocator, options: InfoOptions) ![]u8 {
    var root: std.json.Value = .{ .object = .{} };
    try json_doc.set(&root, allocator, "apis", try stringArray(allocator, &apis));
    try json_doc.setInt(&root, allocator, "models", @intCast(options.models));
    try json_doc.setString(&root, allocator, "name", "magpie");
    if (options.pid) |pid| try json_doc.setInt(&root, allocator, "pid", pid);
    if (options.serves) |serves| try json_doc.setString(&root, allocator, "serves", serves);
    try json_doc.setString(&root, allocator, "version", options.version);
    try json_doc.setBool(&root, allocator, "window", false);
    return stringify(allocator, root);
}

pub fn helloBody(allocator: std.mem.Allocator, version: []const u8) ![]u8 {
    var root: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&root, allocator, "name", "magpie");
    try json_doc.setString(&root, allocator, "version", version);
    return stringify(allocator, root);
}

pub fn ollamaVersionBody(allocator: std.mem.Allocator) ![]u8 {
    var root: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&root, allocator, "version", "0.12.6");
    return stringify(allocator, root);
}

/// A provider is ready, as `Provider.Ready` has it: it has a key. A
/// signed-in provider (whose `login`/`accounts` fields this port keeps but
/// does not read yet) and a preset's no-key provider are not recognized
/// until sign-ins and presets arrive (M4); such a provider is listed by no
/// view here.
fn providerReady(provider: providers_json.Provider) bool {
    if (provider.key().len > 0) return true;
    if (json_doc.get(provider.value, "login") != null) return true;
    if (json_doc.get(provider.value, "accounts") != null) return true;
    return false;
}

fn providerLabel(provider: providers_json.Provider) []const u8 {
    return if (provider.name().len > 0) provider.name() else provider.id();
}

fn skippedProviders(allocator: std.mem.Allocator, store: *const providers_json.Store) ![][]const u8 {
    const document = store.rootConst() orelse return allocator.alloc([]const u8, 0);
    const items = json_doc.getArray(document, "autoGroupSkip") orelse return allocator.alloc([]const u8, 0);
    return json_doc.stringArray(allocator, items);
}

const FoundBucket = struct {
    key: []u8,
    members: std.ArrayList(Entry),
};

fn bucketFor(buckets: *std.ArrayList(FoundBucket), key: []const u8) ?*FoundBucket {
    for (buckets.items) |*bucket| {
        if (std.mem.eql(u8, bucket.key, key)) return bucket;
    }
    return null;
}

fn providerInBucket(bucket: *const FoundBucket, provider_id: []const u8) bool {
    for (bucket.members.items) |member| {
        if (std.mem.eql(u8, member.provider_id, provider_id)) return true;
    }
    return false;
}

fn savedGroupCount(store: *const providers_json.Store) usize {
    var count: usize = 0;
    for (store.groups()) |*value| {
        if (value.* != .object) continue;
        if (providers_json.Group.init(value).id().len > 0) count += 1;
    }
    return count;
}

/// The paths a model is relayed on as it is, in `provider.Protocols`'
/// order (Chat, Responses, Anthropic): `relayed` keeps only the APIs
/// `Speaks` lists that are relayable protocols, so Gemini alone has none.
fn providerNativeEndpoints(allocator: std.mem.Allocator, provider: providers_json.Provider) ![][]const u8 {
    var out = std.ArrayList([]const u8).empty;
    if (provider.chat().len > 0) try out.append(allocator, "/v1/chat/completions");
    if (provider.responses().len > 0) try out.append(allocator, "/v1/responses");
    if (provider.anthropic().len > 0) try out.append(allocator, "/v1/messages");
    return out.toOwnedSlice(allocator);
}

/// The provider lists model (after Claude Code's `[1m]` mark is dropped).
fn providerLists(provider: providers_json.Provider, model: []const u8) bool {
    for (provider.models()) |item| {
        if (item == .string and std.mem.eql(u8, item.string, model)) return true;
    }
    return false;
}

/// A saved group's member resolved the way `membersIn` takes one: the
/// provider exists, lists the model, and the member is not itself a group.
/// A nested group's members are not expanded yet (M2): such a member is
/// skipped, as one for a model its provider does not list is.
const ResolvedMember = struct {
    provider: providers_json.Provider,
    model: []const u8,
};

fn savedGroupMembers(
    allocator: std.mem.Allocator,
    store: *const providers_json.Store,
    group: providers_json.Group,
) ![]ResolvedMember {
    var out = std.ArrayList(ResolvedMember).empty;
    for (group.members()) |item| {
        if (item != .string) continue;
        var levels: [refs.member_levels_capacity]u8 = undefined;
        const member = refs.strip1m(refs.memberEffort(item.string, false, &levels).model);
        const split = refs.splitProviderModel(member) orelse continue;
        const provider = store.providerById(split.provider) orelse continue;
        if (!providerLists(provider, split.model)) continue;
        try out.append(allocator, .{ .provider = provider, .model = split.model });
    }
    return out.toOwnedSlice(allocator);
}

/// The route a saved group's row carries: owned by its first resolved
/// member's provider, with the APIs every member takes it on natively
/// (`GroupEndpoints`: a member that translates every request to the model
/// has none, and none is common then).
const GroupRoute = struct {
    owner: []const u8 = "",
    native: []const []const u8 = &.{},
};

fn savedGroupRoute(
    allocator: std.mem.Allocator,
    resolved: []const ResolvedMember,
) !GroupRoute {
    var route: GroupRoute = .{};
    var common: ?[]const []const u8 = null;
    for (resolved) |member| {
        if (route.owner.len == 0) route.owner = member.provider.id();
        const ends = try providerNativeEndpoints(allocator, member.provider);
        if (common) |previous| {
            var kept = std.ArrayList([]const u8).empty;
            for (previous) |path| {
                for (ends) |end| {
                    if (std.mem.eql(u8, path, end)) {
                        try kept.append(allocator, path);
                        break;
                    }
                }
            }
            common = kept.items;
        } else {
            common = ends;
        }
    }
    route.native = common orelse &.{};
    return route;
}

/// A group's `gwGroupJSON` lists: its members' `provider/model` ids, its
/// providers' names (each once, as Go keeps them) and their icons, one per
/// provider. Custom providers have no icon, so each is "".
const GroupLists = struct {
    members: []const []const u8 = &.{},
    providers: []const []const u8 = &.{},
    icons: []const []const u8 = &.{},
};

fn uniqueAppend(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), value: []const u8) !void {
    for (list.items) |seen| {
        if (std.mem.eql(u8, seen, value)) return;
    }
    try list.append(allocator, value);
}

fn groupListsFromResolved(
    allocator: std.mem.Allocator,
    resolved: []const ResolvedMember,
) !GroupLists {
    var members = std.ArrayList([]const u8).empty;
    var providers = std.ArrayList([]const u8).empty;
    for (resolved) |member| {
        try uniqueAppend(
            allocator,
            &members,
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ member.provider.id(), member.model }),
        );
        try uniqueAppend(allocator, &providers, providerLabel(member.provider));
    }
    var icons = std.ArrayList([]const u8).empty;
    for (providers.items) |_| try icons.append(allocator, "");
    return .{ .members = members.items, .providers = providers.items, .icons = icons.items };
}

fn groupListsFromRows(allocator: std.mem.Allocator, rows: []const Entry) !GroupLists {
    var members = std.ArrayList([]const u8).empty;
    var providers = std.ArrayList([]const u8).empty;
    for (rows) |row| {
        try uniqueAppend(allocator, &members, row.id);
        try uniqueAppend(allocator, &providers, row.provider_name);
    }
    var icons = std.ArrayList([]const u8).empty;
    for (providers.items) |_| try icons.append(allocator, "");
    return .{ .members = members.items, .providers = providers.items, .icons = icons.items };
}

/// Entries is the catalog order `Catalog` has it: the saved routing groups,
/// then the groups found from the providers' models, then every ready
/// provider's models. A found group is a model at least two providers
/// serve under the same name (`AutoGroupsOfOne` makes it one), unless
/// `noAutoGroups`. `groupOrder` is not applied yet (M2).
pub fn entries(
    allocator: std.mem.Allocator,
    store: *const providers_json.Store,
) ![]Entry {
    var out = std.ArrayList(Entry).empty;
    errdefer out.deinit(allocator);

    for (store.groups()) |*value| {
        if (value.* != .object) continue;
        const group = providers_json.Group.init(value);
        if (group.id().len == 0) continue;
        const name = if (group.name().len > 0) group.name() else group.id();
        const resolved = try savedGroupMembers(allocator, store, group);
        const route = try savedGroupRoute(allocator, resolved);
        const lists = try groupListsFromResolved(allocator, resolved);
        try out.append(allocator, .{
            .id = try std.fmt.allocPrint(allocator, "group/{s}", .{group.id()}),
            .name = name,
            .group = group.id(),
            .owned_by = route.owner,
            .display_name = name,
            .label = try std.fmt.allocPrint(allocator, "{s} · routing group", .{name}),
            .native = route.native,
            .group_members = lists.members,
            .group_providers = lists.providers,
            .group_icons = lists.icons,
        });
    }

    const skipped = try skippedProviders(allocator, store);
    var buckets = std.ArrayList(FoundBucket).empty;
    defer {
        for (buckets.items) |*bucket| bucket.members.deinit(allocator);
        buckets.deinit(allocator);
    }

    for (store.providers()) |*value| {
        if (value.* != .object) continue;
        const provider = providers_json.Provider.init(value);
        if (provider.off() or !providerReady(provider)) continue;

        var skip_this = false;
        for (skipped) |skip| {
            if (std.mem.eql(u8, skip, provider.id())) skip_this = true;
        }

        const label = providerLabel(provider);
        for (provider.models()) |item| {
            if (item != .string) continue;
            const model = item.string;
            if (model.len == 0) continue;

            const row = Entry{
                .id = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ provider.id(), model }),
                .name = model,
                .provider_id = provider.id(),
                .provider_name = label,
                .model = model,
                .owned_by = provider.id(),
                .display_name = model,
                .label = try std.fmt.allocPrint(allocator, "{s} · {s}", .{ model, label }),
                .native = try providerNativeEndpoints(allocator, provider),
            };
            try out.append(allocator, row);

            if (skip_this) continue;
            const key = try refs.sameModel(allocator, model);
            if (bucketFor(&buckets, key)) |bucket| {
                if (!providerInBucket(bucket, provider.id())) {
                    try bucket.members.append(allocator, row);
                }
            } else {
                var members = std.ArrayList(Entry).empty;
                errdefer members.deinit(allocator);
                try members.append(allocator, row);
                try buckets.append(allocator, .{ .key = key, .members = members });
            }
        }
    }

    // Found groups go after the saved ones, as `buildGroupsIn` appends
    // them, and today's catalog is groups first, providers' models after.
    if (!store.noAutoGroups()) {
        const least: usize = if (store.autoGroupsOfOne()) 1 else 2;
        var found = std.ArrayList(Entry).empty;
        errdefer found.deinit(allocator);
        for (buckets.items) |bucket| {
            if (bucket.members.items.len < least) continue;
            const first = bucket.members.items[0];
            const slug = try refs.slug(allocator, bucket.key);
            var saved = false;
            for (out.items) |existing| {
                if (existing.group.len > 0 and std.mem.eql(u8, existing.group, slug)) saved = true;
            }
            if (saved) continue;
            const lists = try groupListsFromRows(allocator, bucket.members.items);
            try found.append(allocator, .{
                .id = try std.fmt.allocPrint(allocator, "auto/{s}", .{first.model}),
                .name = first.model,
                .group = try std.fmt.allocPrint(allocator, "auto-{s}", .{slug}),
                .auto = true,
                .owned_by = first.provider_id,
                .display_name = first.model,
                .label = try std.fmt.allocPrint(allocator, "{s} · routing group", .{first.model}),
                .group_members = lists.members,
                .group_providers = lists.providers,
                .group_icons = lists.icons,
            });
        }
        try out.insertSlice(allocator, savedGroupCount(store), found.items);
    }

    return out.toOwnedSlice(allocator);
}

pub fn catalogCount(allocator: std.mem.Allocator, store: *const providers_json.Store) !usize {
    const list = try entries(allocator, store);
    defer allocator.free(list);
    return list.len;
}

fn modelObject(allocator: std.mem.Allocator, entry: Entry) !std.json.Value {
    var row: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&row, allocator, "id", entry.id);
    try json_doc.setString(&row, allocator, "name", entry.name);
    if (entry.provider_id.len > 0) {
        try json_doc.setString(&row, allocator, "provider", entry.provider_id);
        try json_doc.setString(&row, allocator, "providerName", entry.provider_name);
    }
    return row;
}

/// One `/v1/models` row, `modelObject` + `toolsTold`: the fields clients
/// read of a model mail (created, name, owner, reasoning and reasoning
/// levels), the ones another magpie reads (native_endpoints, type,
/// magpie_label) and the tool flags (tool_call, supported_parameters).
/// Catalog-derived fields (windows, prices, efforts, images) stay with M4,
/// so a model models.dev knows is listed with the unknown model's defaults
/// here. Fields are inserted in Go's map-key order so the bytes, and the
/// ETag hashed from them, match the oracle for a list they agree on.
fn modelRow(allocator: std.mem.Allocator, entry: Entry) !std.json.Value {
    var row: std.json.Value = .{ .object = .{} };
    try json_doc.setInt(&row, allocator, "created", 0);
    try json_doc.setString(&row, allocator, "created_at", "2025-01-01T00:00:00Z");
    try json_doc.setString(&row, allocator, "display_name", entry.display_name);
    try json_doc.setString(&row, allocator, "id", entry.id);
    try json_doc.setString(&row, allocator, "magpie_label", entry.label);
    if (entry.native.len > 0) {
        try json_doc.set(&row, allocator, "native_endpoints", try stringArray(allocator, entry.native));
    }
    try json_doc.setString(&row, allocator, "object", "model");
    try json_doc.setString(&row, allocator, "owned_by", entry.owned_by);
    try json_doc.setBool(&row, allocator, "reasoning", false);
    try json_doc.set(&row, allocator, "reasoning_levels", try stringArray(allocator, &.{}));
    try json_doc.set(
        &row,
        allocator,
        "supported_parameters",
        try stringArray(allocator, &.{ "tools", "tool_choice" }),
    );
    try json_doc.set(&row, allocator, "supported_reasoning_levels", try stringArray(allocator, &.{}));
    try json_doc.setBool(&row, allocator, "tool_call", true);
    try json_doc.setString(&row, allocator, "type", "model");
    return row;
}

/// Models is `GET /v1/models` (and `/models`): OpenAI's list of the
/// catalog's rows, with `first_id`/`last_id` and `has_more` as
/// `listModels` gives them. The row details arrive with the catalog in M4.
pub fn modelsBody(allocator: std.mem.Allocator, store: *const providers_json.Store) ![]u8 {
    const list = try entries(allocator, store);
    defer allocator.free(list);

    var data: std.json.Array = .init(allocator);
    errdefer data.deinit();
    for (list) |entry| try data.append(try modelRow(allocator, entry));

    var root: std.json.Value = .{ .object = .{} };
    try json_doc.set(&root, allocator, "data", .{ .array = data });
    if (list.len > 0) {
        try json_doc.setString(&root, allocator, "first_id", list[0].id);
    }
    try json_doc.setBool(&root, allocator, "has_more", false);
    if (list.len > 0) {
        try json_doc.setString(&root, allocator, "last_id", list[list.len - 1].id);
    }
    try json_doc.setString(&root, allocator, "object", "list");
    return stringify(allocator, root);
}

/// `listTag` (models_wait.go): the ETag of a list answer, of the status's
/// decimal text and the body's bytes, so it moves exactly when what another
/// magpie would fetch does. 96 bits is enough to tell two lists apart.
pub fn listTag(allocator: std.mem.Allocator, status: u16, body: []const u8) ![]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var status_buffer: [3]u8 = undefined;
    const status_text = try std.fmt.bufPrint(&status_buffer, "{d}", .{status});
    hasher.update(status_text);
    hasher.update(body);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest[0..12].*, .lower);
    return std.fmt.allocPrint(allocator, "\"ml-{s}\"", .{hex});
}

fn hexLower(allocator: std.mem.Allocator, bytes: anytype) ![]u8 {
    const digits = std.fmt.bytesToHex(bytes, .lower);
    const out = try allocator.alloc(u8, digits.len);
    @memcpy(out, &digits);
    return out;
}

fn ollamaDigest(allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(id, &sum, .{});
    return hexLower(allocator, sum);
}

fn ollamaDetailsObject(allocator: std.mem.Allocator) !std.json.Value {
    var details: std.json.Value = .{ .object = .{} };
    try json_doc.set(&details, allocator, "families", try stringArray(allocator, &.{"magpie"}));
    try json_doc.setString(&details, allocator, "family", "magpie");
    try json_doc.setString(&details, allocator, "format", "");
    try json_doc.setString(&details, allocator, "parent_model", "");
    try json_doc.setString(&details, allocator, "parameter_size", "");
    try json_doc.setString(&details, allocator, "quantization_level", "");
    return details;
}

fn capabilities(allocator: std.mem.Allocator) !std.json.Value {
    return stringArray(allocator, &.{ "completion", "tools" });
}

/// Tags is `GET /api/tags`, the Ollama API's model list: every catalog
/// entry with the digest `ollamaDigest` gives it.
pub fn tagsBody(allocator: std.mem.Allocator, store: *const providers_json.Store) ![]u8 {
    const list = try entries(allocator, store);
    defer allocator.free(list);

    var models: std.json.Array = .init(allocator);
    errdefer models.deinit();
    for (list) |entry| {
        var row: std.json.Value = .{ .object = .{} };
        try json_doc.setString(&row, allocator, "name", entry.id);
        try json_doc.setString(&row, allocator, "model", entry.id);
        try json_doc.setString(&row, allocator, "modified_at", "2025-01-01T00:00:00Z");
        try json_doc.setInt(&row, allocator, "size", 0);
        try json_doc.setString(&row, allocator, "digest", try ollamaDigest(allocator, entry.id));
        try json_doc.set(&row, allocator, "details", try ollamaDetailsObject(allocator));
        try json_doc.set(&row, allocator, "capabilities", try capabilities(allocator));
        try models.append(row);
    }

    var root: std.json.Value = .{ .object = .{} };
    try json_doc.set(&root, allocator, "models", .{ .array = models });
    return stringify(allocator, root);
}

fn findEntry(list: []const Entry, id: []const u8) ?Entry {
    for (list) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry;
    }
    return null;
}

/// ShowBody is `POST /api/show`'s answer for the model id, or null when
/// no catalog entry has it (the caller answers 404 as `ollamaShow` does).
/// A trailing `:latest` is dropped when the bare id is a model, as
/// `ollamaName` does.
pub fn showBody(
    allocator: std.mem.Allocator,
    store: *const providers_json.Store,
    id: []const u8,
) !?[]u8 {
    const list = try entries(allocator, store);
    defer allocator.free(list);

    const trimmed = std.mem.trim(u8, id, " \t\r\n");
    var entry = findEntry(list, trimmed);
    if (entry == null) {
        if (std.mem.endsWith(u8, trimmed, ":latest")) {
            entry = findEntry(list, trimmed[0 .. trimmed.len - ":latest".len]);
        }
    }
    const found = entry orelse return null;

    var info: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&info, allocator, "general.architecture", "magpie");
    try json_doc.setString(&info, allocator, "general.basename", found.name);
    try json_doc.setInt(&info, allocator, "general.parameter_count", 0);
    try json_doc.setInt(&info, allocator, "magpie.embedding_length", 0);

    var root: std.json.Value = .{ .object = .{} };
    try json_doc.set(&root, allocator, "capabilities", try capabilities(allocator));
    try json_doc.set(&root, allocator, "details", try ollamaDetailsObject(allocator));
    try json_doc.set(&root, allocator, "model_info", info);
    try json_doc.setString(&root, allocator, "modelfile", "");
    try json_doc.setString(&root, allocator, "modified_at", "2025-01-01T00:00:00Z");
    try json_doc.setString(&root, allocator, "parameters", "");
    try json_doc.setString(&root, allocator, "template", "");
    return try stringify(allocator, root);
}

/// hostOf is `provider.HostOf`: the host of a base URL, lower case.
fn hostOf(allocator: std.mem.Allocator, url: []const u8) ![]const u8 {
    var value = std.mem.trim(u8, url, " \t\r\n");
    if (std.mem.indexOf(u8, value, "://")) |index| value = value[index + 3 ..];
    if (std.mem.indexOfAny(u8, value, "/?#")) |index| value = value[0..index];
    const out = try allocator.alloc(u8, value.len);
    for (value, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

fn providerHost(allocator: std.mem.Allocator, provider: providers_json.Provider) ![]const u8 {
    const urls = [_][]const u8{
        provider.chat(),
        provider.responses(),
        provider.anthropic(),
        provider.gemini(),
    };
    for (urls) |url| {
        if (url.len > 0) return hostOf(allocator, url);
    }
    return allocator.dupe(u8, "");
}

/// Mask is `provider.Mask`: bullets for a short secret, the first and last
/// four characters of a long one.
fn providerMask(allocator: std.mem.Allocator, secret: []const u8) ![]u8 {
    if (secret.len <= 8) {
        const out = try allocator.alloc(u8, secret.len * "•".len);
        var index: usize = 0;
        for (0..secret.len) |_| {
            @memcpy(out[index .. index + "•".len], "•");
            index += "•".len;
        }
        return out;
    }
    return std.fmt.allocPrint(allocator, "{s}…{s}", .{ secret[0..4], secret[secret.len - 4 ..] });
}

/// keyFingerprint is `provider.KeyID`: the first five bytes of sha256, in
/// hex, which names a key in lists without giving it away.
fn keyFingerprint(allocator: std.mem.Allocator, key: []const u8) ![]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &sum, .{});
    return hexLower(allocator, sum[0..5].*);
}

fn headersJson(allocator: std.mem.Allocator, provider: providers_json.Provider) !?std.json.Value {
    const value = json_doc.get(provider.value, "headers") orelse return null;
    if (value != .object) return null;
    if (value.object.count() == 0) return null;
    var out: std.json.Value = .{ .object = .{} };
    for (value.object.keys(), value.object.values()) |name, header| {
        if (header != .string) continue;
        try json_doc.setString(&out, allocator, name, header.string);
    }
    return out;
}

fn providerKeyJson(allocator: std.mem.Allocator, provider: providers_json.Provider) !std.json.Value {
    const secret = provider.key();
    var out: std.json.Value = .{ .object = .{} };
    try json_doc.setBool(&out, allocator, "set", secret.len > 0);
    try json_doc.setString(&out, allocator, "masked", if (secret.len > 0) try providerMask(allocator, secret) else "");
    // `providerInfoWith`: a key not set, on a provider that is ready all
    // the same (a preset's no-key provider), is optional.
    try json_doc.setBool(&out, allocator, "optional", secret.len == 0 and providerReady(provider));
    return out;
}

/// One model row of the admin providers view (`modelJSON`): what the page
/// draws and its editor ticks. A pick the vendor's fetched list lacks —
/// every model today, since no list is fetched yet (M4) — is a row with
/// the seven levels every model can be given (`provider.Levels`), marked
/// `given`, on, and (for a Chat or Responses provider) offered Fast.
fn providerModelJson(
    allocator: std.mem.Allocator,
    model: []const u8,
    offers: bool,
    ids: bool,
) !std.json.Value {
    const levels = [_][]const u8{ "none", "minimal", "low", "medium", "high", "xhigh", "max" };
    var out: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&out, allocator, "id", model);
    try json_doc.setString(&out, allocator, "name", model);
    try json_doc.set(&out, allocator, "efforts", try stringArray(allocator, &levels));
    try json_doc.setBool(&out, allocator, "given", true);
    try json_doc.setBool(&out, allocator, "images", false);
    try json_doc.setBool(&out, allocator, "on", true);
    if (offers) try json_doc.setBool(&out, allocator, "offers", true);
    if (ids) try json_doc.setBool(&out, allocator, "ids", true);
    return out;
}

fn keyListJson(allocator: std.mem.Allocator, provider: providers_json.Provider) !std.json.Value {
    const keys = try provider.keyList(allocator);
    defer allocator.free(keys);

    var out: std.json.Array = .init(allocator);
    errdefer out.deinit();
    for (keys, 0..) |key, index| {
        var row: std.json.Value = .{ .object = .{} };
        try json_doc.setString(&row, allocator, "id", try keyFingerprint(allocator, key.key));
        if (key.name.len > 0) try json_doc.setString(&row, allocator, "name", key.name);
        try json_doc.setString(&row, allocator, "masked", try providerMask(allocator, key.key));
        try json_doc.setBool(&row, allocator, "active", index == 0);
        try json_doc.setBool(&row, allocator, "on", index == 0 or key.on());
        if (key.off_until.len > 0) {
            try json_doc.setString(&row, allocator, "offUntil", key.off_until);
        }
        if (key.protocol.len > 0) try json_doc.setString(&row, allocator, "protocol", key.protocol);
        if (key.weight != 0) try json_doc.setInt(&row, allocator, "weight", key.weight);
        if (key.plan.len > 0) try json_doc.setString(&row, allocator, "plan", key.plan);
        try out.append(row);
    }
    return .{ .array = out };
}

fn speaksJson(allocator: std.mem.Allocator, provider: providers_json.Provider) !std.json.Value {
    const names = [_]struct { name: []const u8, url: []const u8 }{
        .{ .name = "chat", .url = provider.chat() },
        .{ .name = "responses", .url = provider.responses() },
        .{ .name = "anthropic", .url = provider.anthropic() },
        .{ .name = "gemini", .url = provider.gemini() },
    };
    var out: std.json.Array = .init(allocator);
    errdefer out.deinit();
    for (names) |entry| {
        if (entry.url.len > 0) try out.append(.{ .string = entry.name });
    }
    return .{ .array = out };
}

/// The ids `provider.accountIDs` names: a subscription's provider, whose
/// endpoints, certificates and local model pickers magpie's own wiring
/// owns. In this port a subscription's account is not read yet (M5), so
/// such a provider is listed by its saved fields alone; the takes* flags
/// below still answer as the Go view does for one.
const subscription_ids = [_][]const u8{
    "antigravity", "chatgpt-api",  "claude",   "codex",   "commandcode-plan",
    "copilot",     "cursor",       "devin",    "factory", "gemini",
    "grok",        "kiro",         "mimo-app", "qoder",   "qoder-cn",
    "workbuddy",   "workbuddy-ai", "zcode",    "zed",
};

fn isSubscriptionId(id: []const u8) bool {
    for (subscription_ids) |known| {
        if (std.mem.eql(u8, known, id)) return true;
    }
    return false;
}

fn storedBool(value: *const std.json.Value, key: []const u8) bool {
    return json_doc.getBool(value, key) orelse false;
}

fn storedText(value: *const std.json.Value, key: []const u8) []const u8 {
    return json_doc.getString(value, key) orelse "";
}

/// Whether one of the provider's conversation endpoints is at a host of
/// `names`: the vendors whose balance or plan magpie reads by itself.
fn hostedAt(
    allocator: std.mem.Allocator,
    provider: providers_json.Provider,
    names: []const []const u8,
) !bool {
    for ([_][]const u8{ provider.chat(), provider.responses(), provider.anthropic() }) |url| {
        const host = try hostOf(allocator, url);
        for (names) |name| {
            if (std.mem.eql(u8, host, name)) return true;
        }
    }
    return false;
}

/// `balanceSourceOf`'s hosts: a key there is told its balance, so it takes
/// no balance typed by hand.
const balance_hosts = [_][]const u8{
    "api.deepseek.com",            "api.moonshot.cn",    "api.moonshot.ai",
    "openrouter.ai",               "api.siliconflow.cn", "api.siliconflow.com",
    "api.stepfun.com",             "api.stepfun.ai",     "api.commandcode.ai",
    "api-inference.modelscope.cn", "ollama.com",         "aihubmix.com",
    "open.bigmodel.cn",            "api.z.ai",
};

/// `planQuotaSourceOf`'s hosts: a plan key is told its windows there.
const plan_hosts = [_][]const u8{
    "open.bigmodel.cn",   "api.z.ai",         "api.kimi.com",      "api.kimi.ai",
    "api.commandcode.ai", "api.minimaxi.com", "api.minimax.cn",    "api.minimax.io",
    "ollama.com",         "api.mistral.ai",   "api.synthetic.new",
};

/// `errNotSeen`: the answer for Claude Code before it has come through
/// magpie, as `TestsAs` gives it.
const err_not_seen = "no Claude Code request has come through magpie yet: run Claude Code through magpie once, then test again";

/// `clientShape`: whether a shape of the client was kept in
/// `client-shapes.json` beside providers.json. Claude Code's are written
/// when a request of its comes through the gateway (`SawClient`).
fn clientSeen(
    allocator: std.mem.Allocator,
    store: *const providers_json.Store,
    client: []const u8,
) bool {
    const dir = std.fs.path.dirname(store.path) orelse return false;
    const path = std.fs.path.join(allocator, &.{ dir, "client-shapes.json" }) catch return false;
    defer allocator.free(path);
    const data = std.Io.Dir.cwd().readFileAlloc(store.io, path, allocator, .limited(1 << 20)) catch return false;
    defer allocator.free(data);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, data, .{
        .allocate = .alloc_always,
    }) catch return false;
    return json_doc.get(&parsed, client) != null;
}

/// `TestClients`: the agents a model's test can be asked as, each with why
/// it can't be yet ("" when it can), of a provider of a key. Codex asks on
/// Responses, else Chat; Claude Code on Anthropic's Messages, of a relay
/// only.
fn providerTestsAs(
    allocator: std.mem.Allocator,
    provider: providers_json.Provider,
    store: *const providers_json.Store,
    preset: []const u8,
    vertex: bool,
) !?std.json.Value {
    const anthropic = provider.anthropic();
    const relay = anthropic.len > 0 and !vertex and !std.mem.eql(u8, preset, "azure") and blk: {
        const host = try hostOf(allocator, anthropic);
        const excluded = endsWithAny(host, &.{ "anthropic.com", "googleapis.com" }) or
            std.mem.startsWith(u8, host, "bedrock-runtime.") or
            std.mem.startsWith(u8, preset, "bedrock");
        break :blk !excluded;
    };

    var out: std.json.Value = .{ .object = .{} };
    if (provider.responses().len > 0 or provider.chat().len > 0) {
        try json_doc.setString(&out, allocator, "codex", "");
    }
    if (relay) {
        const why = if (clientSeen(allocator, store, "claude-code")) "" else err_not_seen;
        try json_doc.setString(&out, allocator, "claude-code", why);
    }
    if (out.object.count() == 0) return null;
    return out;
}

fn endsWithAny(text: []const u8, suffixes: []const []const u8) bool {
    for (suffixes) |suffix| {
        if (std.mem.endsWith(u8, text, suffix)) return true;
    }
    return false;
}

/// The routing groups each model is in, by its "provider/model" id
/// (`MemberGroups`): what a provider kept for routing groups alone is
/// reached through.
const GroupIndex = std.StringHashMap(std.ArrayList([]const u8));

fn buildGroupIndex(
    allocator: std.mem.Allocator,
    store: *const providers_json.Store,
) !GroupIndex {
    var index: GroupIndex = .init(allocator);
    const list = try entries(allocator, store);
    for (list) |entry| {
        if (entry.group.len == 0 or entry.group_members.len == 0) continue;
        const ref = try std.fmt.allocPrint(allocator, "group/{s}", .{entry.group});
        for (entry.group_members) |member| {
            const gop = try index.getOrPut(member);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            var seen = false;
            for (gop.value_ptr.items) |have| {
                if (std.mem.eql(u8, have, ref)) seen = true;
            }
            if (!seen) try gop.value_ptr.append(allocator, ref);
        }
    }
    return index;
}

/// One provider as `providerJSON` gives it (`internal/gui/providers.go`):
/// the saved fields, what the editor offers of its endpoints and keys, its
/// keys' masked list, its picks and the routing groups they are in. The
/// fields are inserted in the Go struct's order. Catalog-derived rows
/// (efforts, windows, prices, images) and signed-in accounts stay with
/// M4/M5: today every pick reads as a model the vendor's fetched list
/// lacks, with the seven levels any model can be given.
fn providerJson(
    allocator: std.mem.Allocator,
    value: *const std.json.Value,
    store: *const providers_json.Store,
    detected: []const agents.Detected,
    group_index: *const GroupIndex,
) !std.json.Value {
    const provider = providers_json.Provider.init(value);
    const preset = provider.preset();
    const vertex = std.mem.eql(u8, preset, "google-vertex");
    const remote = std.mem.eql(u8, preset, "remote-magpie");
    const decide = storedText(value, "decide");
    const anthropic = provider.anthropic();
    const key = provider.key();
    const has_endpoint = provider.chat().len > 0 or provider.responses().len > 0 or
        anthropic.len > 0 or provider.gemini().len > 0 or decide.len > 0 or vertex;
    const decide_only = decide.len > 0 and provider.chat().len == 0 and
        provider.responses().len == 0 and anthropic.len == 0 and provider.gemini().len == 0;
    const subscription = isSubscriptionId(provider.id());
    // Signed-in accounts and plugins are not read yet (M5): the flags
    // below are those of a provider of a key.
    const account = false;

    const takes_insecure = !account and preset.len == 0 and !vertex and has_endpoint and !subscription;
    const takes_client_cert = !account and (preset.len == 0 or remote) and !vertex and has_endpoint and !subscription;
    const takes_http1 = takes_client_cert;
    const takes_resolve = takes_insecure or takes_client_cert;
    const takes_server_pin = takes_client_cert;
    const takes_limit_rest_off = !account and preset.len == 0 and has_endpoint and !subscription;
    const takes_pass_errors = !account and has_endpoint and !subscription;
    const mistral = std.mem.eql(u8, preset, "mistral") or
        std.mem.eql(u8, try hostOf(allocator, provider.responses()), "api.mistral.ai");
    const takes_socket = !account and provider.responses().len > 0 and !vertex and !mistral;
    const carries_compaction = provider.responses().len > 0 and !mistral;
    const marks_kinds = !account and !remote and !decide_only and
        (provider.chat().len > 0 or provider.responses().len > 0);
    const takes_list_off = !account and !decide_only;
    const takes_model_headers = !account;
    const decide_api_kind = !account and !remote and !vertex;
    const balance_read = try hostedAt(allocator, provider, &balance_hosts);
    const plan_read = try hostedAt(allocator, provider, &plan_hosts);
    const takes_own_balance = !account and key.len > 0 and !balance_read and !plan_read;
    const balance_token_takes = storedText(value, "balanceURL").len > 0 or
        try hostedAt(allocator, provider, &.{"aihubmix.com"});

    const both_auth = bothAuth(allocator, provider, preset, vertex, account) catch false;

    const picks = try provider.stringList(allocator, "models");
    defer allocator.free(picks);

    var out: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&out, allocator, "id", provider.id());
    try json_doc.setString(&out, allocator, "name", provider.name());
    try json_doc.setString(&out, allocator, "icon", storedText(value, "icon"));
    if (storedText(value, "iconFrom").len > 0) {
        try json_doc.setString(&out, allocator, "iconFrom", storedText(value, "iconFrom"));
    }
    try json_doc.setString(&out, allocator, "preset", preset);
    try json_doc.setString(&out, allocator, "host", try providerHost(allocator, provider));
    try json_doc.setString(&out, allocator, "chat", provider.chat());
    try json_doc.setString(&out, allocator, "responses", provider.responses());
    try json_doc.setString(&out, allocator, "anthropic", anthropic);
    if (provider.gemini().len > 0) {
        try json_doc.setString(&out, allocator, "gemini", provider.gemini());
    }
    if (decide.len > 0) try json_doc.setString(&out, allocator, "decide", decide);
    try json_doc.setString(&out, allocator, "catalog", storedText(value, "catalog"));
    try json_doc.setString(&out, allocator, "website", storedText(value, "website"));
    try json_doc.setString(&out, allocator, "keysUrl", storedText(value, "keysUrl"));
    if (try headersJson(allocator, provider)) |headers| {
        try json_doc.set(&out, allocator, "headers", headers);
    }
    if (provider.baseApi().len > 0) {
        try json_doc.setString(&out, allocator, "baseAPI", provider.baseApi());
    }
    try json_doc.setBool(&out, allocator, "searches", storedBool(value, "searches"));
    try json_doc.setBool(&out, allocator, "pinUpstream", storedBool(value, "pinUpstream"));
    try json_doc.setBool(&out, allocator, "unredacted", storedBool(value, "unredacted"));
    try json_doc.setBool(&out, allocator, "insecureTLS", storedBool(value, "insecureTLS"));
    try json_doc.setBool(&out, allocator, "takesInsecureTLS", takes_insecure);
    try json_doc.setBool(&out, allocator, "http1", storedBool(value, "http1"));
    try json_doc.setBool(&out, allocator, "takesHTTP1", takes_http1);
    if (storedText(value, "clientCert").len > 0) {
        try json_doc.setString(&out, allocator, "clientCert", storedText(value, "clientCert"));
    }
    if (storedText(value, "clientKey").len > 0) {
        try json_doc.setString(&out, allocator, "clientKey", storedText(value, "clientKey"));
    }
    if (storedText(value, "serverCA").len > 0) {
        try json_doc.setString(&out, allocator, "serverCA", storedText(value, "serverCA"));
    }
    if (takes_client_cert) try json_doc.setBool(&out, allocator, "takesClientCert", true);
    if (storedText(value, "serverPin").len > 0) {
        try json_doc.setString(&out, allocator, "serverPin", storedText(value, "serverPin"));
    }
    if (takes_resolve) try json_doc.setBool(&out, allocator, "takesResolve", true);
    if (takes_server_pin) try json_doc.setBool(&out, allocator, "takesServerPin", true);
    try json_doc.setString(&out, allocator, "socket", storedText(value, "socket"));
    try json_doc.setBool(&out, allocator, "takesSocket", takes_socket);
    try json_doc.setBool(&out, allocator, "limitRestOff", storedBool(value, "limitRestOff"));
    if (takes_limit_rest_off) try json_doc.setBool(&out, allocator, "takesLimitRestOff", true);
    try json_doc.setBool(&out, allocator, "imageFilesOff", storedBool(value, "imageFilesOff"));
    try json_doc.setBool(&out, allocator, "nativeCompaction", storedBool(value, "nativeCompaction"));
    if (carries_compaction) try json_doc.setBool(&out, allocator, "carriesCompaction", true);
    try json_doc.setBool(&out, allocator, "passUserAgent", !storedBool(value, "magpieUserAgent"));
    try json_doc.setBool(&out, allocator, "passErrors", storedBool(value, "passErrors"));
    if (takes_pass_errors) try json_doc.setBool(&out, allocator, "takesPassErrors", true);
    try json_doc.setBool(&out, allocator, "streamOff", storedBool(value, "streamOff"));
    try json_doc.setString(&out, allocator, "authHeader", storedText(value, "authHeader"));
    if (both_auth) try json_doc.setBool(&out, allocator, "bothAuth", true);
    try json_doc.setString(&out, allocator, "proxy", storedText(value, "proxy"));
    if (takes_own_balance) try json_doc.setBool(&out, allocator, "takesOwnBalance", true);
    if (takes_list_off) try json_doc.setBool(&out, allocator, "takesListOff", true);
    if (takes_model_headers) try json_doc.setBool(&out, allocator, "takesModelHeaders", true);
    if (decide_api_kind) try json_doc.setBool(&out, allocator, "decideAPIKind", true);
    var balance_token: std.json.Value = .{ .object = .{} };
    try json_doc.setBool(&balance_token, allocator, "takes", balance_token_takes);
    try json_doc.setBool(&balance_token, allocator, "set", storedText(value, "balanceToken").len > 0);
    try json_doc.set(&out, allocator, "balanceToken", balance_token);
    if (try providerTestsAs(allocator, provider, store, preset, vertex)) |tests| {
        try json_doc.set(&out, allocator, "testsAs", tests);
    }
    if (marks_kinds) try json_doc.setBool(&out, allocator, "marksKinds", true);
    try json_doc.set(&out, allocator, "key", try providerKeyJson(allocator, provider));
    try json_doc.setBool(&out, allocator, "ready", providerReady(provider));
    try json_doc.set(&out, allocator, "chosen", try stringArray(allocator, picks));
    const speaks = try speaksJson(allocator, provider);
    if (speaks.array.items.len > 0) try json_doc.set(&out, allocator, "speaks", speaks);
    try json_doc.set(&out, allocator, "fallback", try stringArray(allocator, try provider.stringList(allocator, "fallback")));
    try json_doc.setString(&out, allocator, "routing", provider.routing());
    try json_doc.setString(&out, allocator, "affinity", provider.affinity());
    if (provider.sink()) try json_doc.setBool(&out, allocator, "sink", true);
    if (provider.useFirst()) try json_doc.setBool(&out, allocator, "useFirst", true);
    if (provider.noStandIn()) try json_doc.setBool(&out, allocator, "noStandIn", true);
    if (json_doc.getInt(value, "maxConcurrency")) |limit| {
        try json_doc.setInt(&out, allocator, "maxConcurrency", limit);
    } else {
        try json_doc.set(&out, allocator, "maxConcurrency", .null);
    }
    if (json_doc.getInt(value, "maxAccounts")) |limit| {
        try json_doc.setInt(&out, allocator, "maxAccounts", limit);
    } else {
        try json_doc.set(&out, allocator, "maxAccounts", .null);
    }
    if (json_doc.getInt(value, "queueLimit")) |number| {
        if (number != 0) try json_doc.setInt(&out, allocator, "queueLimit", number);
    }
    if (json_doc.getInt(value, "queueWait")) |number| {
        if (number != 0) try json_doc.setInt(&out, allocator, "queueWait", number);
    }
    if (json_doc.getInt(value, "firstToken")) |number| {
        if (number != 0) try json_doc.setInt(&out, allocator, "firstToken", number);
    }
    if (json_doc.getInt(value, "maxRPM")) |number| {
        if (number != 0) try json_doc.setInt(&out, allocator, "maxRPM", number);
    }
    if (json_doc.getInt(value, "maxSessions")) |number| {
        if (number != 0) try json_doc.setInt(&out, allocator, "maxSessions", number);
    }

    // The vendor's list is not fetched yet (M4), so every pick is a row
    // the list lacks: `ExposedOf` keeps the picks' order and the page puts
    // them in front, last picked foremost (`front` reversed).
    const offers = provider.chat().len > 0 or provider.responses().len > 0;
    const ids = !decide_only;
    var models: std.json.Array = .init(allocator);
    errdefer models.deinit();
    var index = picks.len;
    while (index > 0) {
        index -= 1;
        try models.append(try providerModelJson(allocator, picks[index], offers, ids));
    }
    try json_doc.set(&out, allocator, "models", .{ .array = models });
    try json_doc.setInt(&out, allocator, "exposed", @intCast(picks.len));
    try json_doc.setBool(&out, allocator, "unlisted", storedBool(value, "unlisted"));
    const serves_none = storedBool(value, "noModels") and picks.len == 0;
    try json_doc.setBool(&out, allocator, "noModels", serves_none);
    const best_in_family = storedBool(value, "bestInFamily") and picks.len == 0 and !serves_none;
    try json_doc.setBool(&out, allocator, "bestInFamily", best_in_family);
    const free_only = storedBool(value, "freeOnly") and picks.len == 0 and !serves_none;
    try json_doc.setBool(&out, allocator, "freeOnly", free_only);

    var groups: std.json.Value = .{ .object = .{} };
    var have_groups = false;
    for (picks) |model| {
        const ref = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ provider.id(), model });
        const in_groups = group_index.get(ref) orelse continue;
        try json_doc.set(&groups, allocator, model, try stringArray(allocator, in_groups.items));
        have_groups = true;
    }
    if (have_groups) try json_doc.set(&out, allocator, "groups", groups);

    try json_doc.setBool(&out, allocator, "off", provider.off());

    var detected_json: std.json.Array = .init(allocator);
    errdefer detected_json.deinit();
    for (detected) |agent| {
        var row: std.json.Value = .{ .object = .{} };
        try json_doc.setString(&row, allocator, "id", agent.id);
        try json_doc.setString(&row, allocator, "name", agent.name);
        try json_doc.setString(&row, allocator, "icon", agent.icon);
        try json_doc.setBool(&row, allocator, "current", false);
        try detected_json.append(row);
    }
    try json_doc.set(&out, allocator, "agents", .{ .array = detected_json });
    try json_doc.setBool(&out, allocator, "sponsored", false);
    try json_doc.set(&out, allocator, "keyList", try keyListJson(allocator, provider));
    return out;
}

/// `BothAuth`: a third-party Anthropic API's key goes in both x-api-key and
/// Authorization by default, which `AuthHeader` narrows to one.
fn bothAuth(
    allocator: std.mem.Allocator,
    provider: providers_json.Provider,
    preset: []const u8,
    vertex: bool,
    account: bool,
) !bool {
    if (account or provider.anthropic().len == 0 or provider.key().len == 0) return false;
    if (vertex or std.mem.eql(u8, preset, "azure")) return false;
    if (storedText(provider.value, "authHeader").len > 0) return false;
    if (std.mem.startsWith(u8, preset, "bedrock")) return false;
    const host = try hostOf(allocator, provider.anthropic());
    if (std.mem.endsWith(u8, host, "anthropic.com")) return false;
    if (std.mem.startsWith(u8, host, "bedrock-runtime.") and std.mem.endsWith(u8, host, ".amazonaws.com")) return false;
    return true;
}

/// The catalog's routing groups, in its order (saved groups, then found
/// ones), as the Gateway page lists them.
pub fn gatewayGroups(allocator: std.mem.Allocator, store: *const providers_json.Store) ![]GatewayGroup {
    const list = try entries(allocator, store);
    defer allocator.free(list);
    var out = std.ArrayList(GatewayGroup).empty;
    for (list) |entry| {
        if (entry.group.len == 0) continue;
        try out.append(allocator, .{
            .id = entry.id,
            .name = entry.name,
            .icons = entry.group_icons,
            .providers = entry.group_providers,
            .members = entry.group_members,
        });
    }
    return out.toOwnedSlice(allocator);
}

fn gatewayJson(
    allocator: std.mem.Allocator,
    view: GatewayView,
    groups: []const GatewayGroup,
) !std.json.Value {
    var out: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&out, allocator, "url", view.url);
    try json_doc.setBool(&out, allocator, "lan", view.lan);
    try json_doc.setBool(&out, allocator, "running", true);
    // `mine`: this process serves the gateway as the app's own. A serve is
    // told there is a gateway, not that it is the app's (providersState's
    // served.Load() is the app's).
    try json_doc.setBool(&out, allocator, "mine", false);
    try json_doc.setBool(&out, allocator, "window", false);
    if (view.version.len > 0) try json_doc.setString(&out, allocator, "version", view.version);
    if (view.pid != 0) try json_doc.setInt(&out, allocator, "pid", view.pid);
    if (view.serves.len > 0) try json_doc.setString(&out, allocator, "serves", view.serves);
    try json_doc.setInt(&out, allocator, "models", @intCast(view.models));
    try json_doc.set(&out, allocator, "calls", arrayValue(allocator));

    var group_array: std.json.Array = .init(allocator);
    errdefer group_array.deinit();
    for (groups) |group| {
        var row: std.json.Value = .{ .object = .{} };
        try json_doc.setString(&row, allocator, "id", group.id);
        try json_doc.setString(&row, allocator, "name", group.name);
        try json_doc.set(&row, allocator, "icons", try stringArray(allocator, group.icons));
        try json_doc.set(&row, allocator, "providers", try stringArray(allocator, group.providers));
        if (group.members.len > 0) {
            try json_doc.set(&row, allocator, "members", try stringArray(allocator, group.members));
        }
        try group_array.append(row);
    }
    try json_doc.set(&out, allocator, "groups", .{ .array = group_array });

    var archive: std.json.Value = .{ .object = .{} };
    try json_doc.setBool(&archive, allocator, "on", view.archive_on);
    if (view.archive_folder.len > 0) {
        try json_doc.setString(&archive, allocator, "folder", view.archive_folder);
    }
    if (view.archive_cap != 0) try json_doc.setInt(&archive, allocator, "cap", view.archive_cap);
    try json_doc.set(&out, allocator, "archive", archive);
    return out;
}

/// The built-in subscriptions a community plugin can run, by id
/// (`provider.MovableIDs`, its `movers` map in `migrate*.go`). The page
/// marks them deprecated, moved or not; the ids are sorted as Go sorts
/// them.
pub const movable = [_][]const u8{
    "antigravity",
    "commandcode-plan",
    "cursor",
    "devin",
    "factory",
    "grok",
    "kiro",
    "mimo-app",
    "qoder",
    "qoder-cn",
    "workbuddy",
    "workbuddy-ai",
    "zcode",
    "zed",
};

/// The plugin each movable built-in goes to (`provider.MovePackage`), for
/// the add sheet's offer to install it before signing in.
pub const moves_to = [_]struct { id: []const u8, package: []const u8 }{
    .{ .id = "antigravity", .package = "@magpie-community/opencode-antigravity-auth" },
    .{ .id = "commandcode-plan", .package = "@magpie-community/opencode-commandcode-auth" },
    .{ .id = "cursor", .package = "@magpie-community/opencode-cursor-auth" },
    .{ .id = "devin", .package = "@magpie-community/opencode-devin-auth" },
    .{ .id = "factory", .package = "@magpie-community/opencode-factory-auth" },
    .{ .id = "grok", .package = "@magpie-community/opencode-grok-auth" },
    .{ .id = "kiro", .package = "@magpie-community/opencode-kiro-auth" },
    .{ .id = "mimo-app", .package = "@magpie-community/opencode-mimo-auth" },
    .{ .id = "qoder", .package = "@magpie-community/opencode-qoder-auth" },
    .{ .id = "qoder-cn", .package = "@magpie-community/opencode-qoder-auth" },
    .{ .id = "workbuddy", .package = "@magpie-community/opencode-workbuddy-auth" },
    .{ .id = "workbuddy-ai", .package = "@magpie-community/opencode-workbuddy-auth" },
    .{ .id = "zcode", .package = "@magpie-community/opencode-zcode-auth" },
    .{ .id = "zed", .package = "@magpie-community/opencode-zed-auth" },
};

/// The movable ones whose plugin magpie gives to nobody new
/// (`plugin.WithdrawnOf`): only Antigravity's, whose accounts it points to
/// the local `agy` CLI instead.
pub const no_new = [_][]const u8{"antigravity"};

/// ProvidersBody is `GET /v1/magpie/admin/providers`: each provider's
/// saved fields, the endpoints and keys it takes, its picks' routing
/// groups, the agents detected here, and the page's gateway summary.
/// Catalog-derived rows and signed-in accounts stay with M4/M5.
pub fn providersBody(
    allocator: std.mem.Allocator,
    store: *const providers_json.Store,
    view: GatewayView,
    detected: []const agents.Detected,
) ![]u8 {
    const group_index = try buildGroupIndex(allocator, store);

    var providers: std.json.Array = .init(allocator);
    errdefer providers.deinit();
    for (store.providers()) |*value| {
        if (value.* != .object) continue;
        try providers.append(try providerJson(allocator, value, store, detected, &group_index));
    }

    const groups = try gatewayGroups(allocator, store);

    var root: std.json.Value = .{ .object = .{} };
    try json_doc.set(&root, allocator, "providers", .{ .array = providers });
    try json_doc.set(&root, allocator, "presets", try presets.list(allocator, store));
    try json_doc.set(&root, allocator, "excluded", arrayValue(allocator));
    try json_doc.set(&root, allocator, "plugins", arrayValue(allocator));
    try json_doc.set(&root, allocator, "gateway", try gatewayJson(allocator, view, groups));
    try json_doc.set(&root, allocator, "movable", try stringArray(allocator, &movable));
    var moves: std.json.Value = .{ .object = .{} };
    for (moves_to) |move| try json_doc.setString(&moves, allocator, move.id, move.package);
    try json_doc.set(&root, allocator, "movesTo", moves);
    try json_doc.set(&root, allocator, "noNew", try stringArray(allocator, &no_new));
    return stringify(allocator, root);
}

const MemberView = struct {
    json: std.json.Value,
    ready: bool,
};

const member_efforts = [_][]const u8{ "none", "minimal", "low", "medium", "high", "xhigh", "max" };

fn isMemberEffort(text: []const u8) bool {
    for (member_efforts) |level| {
        if (std.ascii.eqlIgnoreCase(text, level)) return true;
    }
    return false;
}

const MemberParts = struct {
    /// The member without its effort and account: "provider/model".
    of: []const u8,
    effort: []const u8 = "",
    account: []const u8 = "",
};

/// MemberAccount then MemberEffort (`internal/provider/groupaccount.go`,
/// `groupeffort.go`): the account after '#', then the effort after ':' when
/// every part is a level and the id isn't a model of that name itself.
fn memberParts(store: *const providers_json.Store, member: []const u8) MemberParts {
    var id = member;
    var account: []const u8 = "";
    if (std.mem.lastIndexOfScalar(u8, id, '#')) |at| {
        if (at > 0) {
            const rest = std.mem.trim(u8, id[at + 1 ..], &std.ascii.whitespace);
            if (rest.len > 0 and std.mem.indexOfScalar(u8, rest, '/') == null) {
                account = rest;
                id = id[0..at];
            }
        }
    }
    var effort: []const u8 = "";
    if (std.mem.lastIndexOfScalar(u8, id, ':')) |at| {
        if (at > 0 and !std.mem.startsWith(u8, id, "group/")) {
            const suffix = id[at + 1 ..];
            var valid = suffix.len > 0;
            var parts = std.mem.splitScalar(u8, suffix, '+');
            while (parts.next()) |part| {
                if (!isMemberEffort(part)) {
                    valid = false;
                    break;
                }
            }
            if (valid and providerListsModel(store, id)) valid = false;
            if (valid) {
                effort = suffix;
                id = id[0..at];
            }
        }
    }
    return .{ .of = id, .effort = effort, .account = account };
}

/// isModel: the id, colon and all, is one of a provider's models.
fn providerListsModel(store: *const providers_json.Store, id: []const u8) bool {
    const split = refs.splitProviderModel(id) orelse return false;
    const provider = store.providerById(split.provider) orelse return false;
    for (provider.models()) |item| {
        if (item == .string and std.mem.eql(u8, item.string, split.model)) return true;
    }
    return false;
}

fn groupMemberInfo(
    allocator: std.mem.Allocator,
    member: []const u8,
    store: *const providers_json.Store,
) !MemberView {
    var out: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&out, allocator, "id", member);

    if (std.mem.startsWith(u8, member, "group/")) {
        // a group in the group: what agents see of it
        const gid = member["group/".len..];
        try json_doc.setBool(&out, allocator, "group", true);
        var ready = false;
        var name = gid;
        var on: i64 = 0;
        if (store.groupById(gid)) |inner| {
            ready = true;
            if (inner.name().len > 0) name = inner.name();
            on = @intCast(inner.members().len);
        }
        try json_doc.setBool(&out, allocator, "ready", ready);
        try json_doc.setString(&out, allocator, "name", name);
        try json_doc.setInt(&out, allocator, "on", on);
        return .{ .json = out, .ready = ready };
    }

    const parts = memberParts(store, member);
    var ready = false;
    var on: i64 = 1;
    try json_doc.setString(&out, allocator, "of", parts.of);
    if (parts.effort.len > 0) try json_doc.setString(&out, allocator, "effort", parts.effort);
    if (parts.account.len > 0) {
        if (refs.splitProviderModel(parts.of)) |pm| {
            try json_doc.setString(
                &out,
                allocator,
                "account",
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ pm.provider, parts.account }),
            );
        }
    }
    if (refs.splitProviderModel(parts.of)) |pm| {
        if (store.providerById(pm.provider)) |provider| {
            ready = true;
            try json_doc.setString(&out, allocator, "provider", provider.id());
            if (provider.name().len > 0) try json_doc.setString(&out, allocator, "name", provider.name());
            try json_doc.setString(&out, allocator, "model", pm.model);
            const keys = try provider.keysOn(allocator);
            defer allocator.free(keys);
            on = @intCast(@max(keys.len, 1));
            if (parts.account.len > 0) on = 1;
        }
    }
    try json_doc.setBool(&out, allocator, "ready", ready);
    try json_doc.setInt(&out, allocator, "on", on);
    // Nothing is read of the model's images in this port (no catalog yet),
    // so it counts text-only for a describer without a list saying it takes
    // none — `imagesUnknown` is exactly that state in the Go JSON.
    try json_doc.setBool(&out, allocator, "imagesUnknown", true);
    return .{ .json = out, .ready = ready };
}

fn memberInfoArray(
    allocator: std.mem.Allocator,
    members: []const std.json.Value,
    store: *const providers_json.Store,
    ready: *bool,
) !std.json.Array {
    var member_info: std.json.Array = .init(allocator);
    errdefer member_info.deinit();
    for (members) |item| {
        if (item != .string) continue;
        const row = try groupMemberInfo(allocator, item.string, store);
        if (row.ready) ready.* = true;
        try member_info.append(row.json);
    }
    return member_info;
}

fn groupJson(
    allocator: std.mem.Allocator,
    value: *const std.json.Value,
    store: *const providers_json.Store,
) !std.json.Value {
    const group = providers_json.Group.init(value);

    var out: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&out, allocator, "id", group.id());
    try json_doc.setString(&out, allocator, "name", group.name());
    if (group.note().len > 0) try json_doc.setString(&out, allocator, "note", group.note());
    try json_doc.set(&out, allocator, "members", try stringArray(allocator, try group.stringList(allocator, "members")));

    var ready = false;
    const member_info = try memberInfoArray(allocator, group.members(), store, &ready);

    if (json_doc.getBool(value, "auto") orelse false) try json_doc.setBool(&out, allocator, "auto", true);
    if (group.former().len > 0) {
        try json_doc.set(&out, allocator, "former", try stringArray(allocator, try group.stringList(allocator, "former")));
    }
    if (group.match().len > 0) {
        try json_doc.set(&out, allocator, "match", try stringArray(allocator, try group.stringList(allocator, "match")));
    }
    if (group.placed().len > 0) {
        try json_doc.set(&out, allocator, "placed", try stringArray(allocator, try group.stringList(allocator, "placed")));
    }
    if (group.routing().len > 0) try json_doc.setString(&out, allocator, "routing", group.routing());
    if (group.affinity().len > 0) try json_doc.setString(&out, allocator, "affinity", group.affinity());
    if (group.sink()) try json_doc.setBool(&out, allocator, "sink", true);
    if (group.noSink()) try json_doc.setBool(&out, allocator, "noSink", true);
    if (group.firstToken() != 0) try json_doc.setInt(&out, allocator, "firstToken", group.firstToken());
    if (group.patience() != 0) try json_doc.setInt(&out, allocator, "patience", group.patience());
    if (group.offMembers().len > 0) {
        try json_doc.set(&out, allocator, "off", try stringArray(allocator, try group.stringList(allocator, "off")));
    }
    if (group.pick().len > 0) try json_doc.setString(&out, allocator, "pick", group.pick());
    if (std.mem.eql(u8, group.routing(), "manual")) {
        const picked = if (group.pick().len > 0) group.pick() else blk: {
            const members = try group.stringList(allocator, "members");
            break :blk if (members.len > 0) members[0] else "";
        };
        if (picked.len > 0) try json_doc.setString(&out, allocator, "picked", picked);
    }
    try json_doc.setBool(&out, allocator, "ready", ready);
    try json_doc.set(&out, allocator, "memberInfo", .{ .array = member_info });
    try json_doc.set(&out, allocator, "holds", arrayValue(allocator));
    try json_doc.set(&out, allocator, "offers", arrayValue(allocator));
    try json_doc.set(&out, allocator, "shared", arrayValue(allocator));
    try json_doc.set(&out, allocator, "patterns", arrayValue(allocator));
    try json_doc.setString(&out, allocator, "ref", try std.fmt.allocPrint(allocator, "group/{s}", .{group.id()}));
    return out;
}

/// A group magpie found (`auto-<slug>`), as `groupsState` builds it: the
/// providers' models of one name in order, its ref the `auto/<model>` an
/// agent picks it by.
fn foundGroupJson(
    allocator: std.mem.Allocator,
    entry: Entry,
    store: *const providers_json.Store,
) !std.json.Value {
    var out: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&out, allocator, "id", entry.group);
    try json_doc.setString(&out, allocator, "name", entry.name);
    try json_doc.set(&out, allocator, "members", try stringArray(allocator, entry.group_members));
    try json_doc.setBool(&out, allocator, "auto", true);

    var ready = false;
    var member_info: std.json.Array = .init(allocator);
    errdefer member_info.deinit();
    for (entry.group_members) |member| {
        const row = try groupMemberInfo(allocator, member, store);
        if (row.ready) ready = true;
        try member_info.append(row.json);
    }
    try json_doc.setBool(&out, allocator, "ready", ready);
    try json_doc.set(&out, allocator, "memberInfo", .{ .array = member_info });
    try json_doc.set(&out, allocator, "holds", arrayValue(allocator));
    try json_doc.set(&out, allocator, "offers", arrayValue(allocator));
    try json_doc.set(&out, allocator, "shared", arrayValue(allocator));
    try json_doc.set(&out, allocator, "patterns", arrayValue(allocator));
    try json_doc.setString(&out, allocator, "ref", entry.id);
    return out;
}

// ── templates ───────────────────────────────────────────────────────────
//
// `internal/provider/grouptemplate.go`: six groups made of the user's own
// models. Only the parts that decide which group a template makes are
// ported: the best model by the catalog's prices (none known here, so the
// catalog order stands), a cheap one beside it, and the three-provider and
// four-provider picks. Prices, release days and maker marks are M4 work;
// with no price known `rated` weighs every model alike, which is what the
// oracle does on a sandbox with no catalog either.

const Rated = struct {
    id: []const u8,
    model: []const u8,
    provider_id: []const u8,
    provider_name: []const u8,
    out: f64 = 0,
    maker: bool = false,
    small: bool = false,
    tiny: bool = false,
};

const small_words = [_][]const u8{ "mini", "nano", "flash", "haiku", "lite", "small", "air", "turbo", "fast", "instant", "tiny", "highspeed" };
const tiny_words = [_][]const u8{ "nano", "lite", "tiny" };

fn sizeOf(model: []const u8) struct { small: bool, tiny: bool } {
    var small = false;
    var tiny = false;
    var words = std.mem.tokenizeAny(u8, model, " \t-_/:.@#");
    while (words.next()) |word| {
        if (word.len >= 2 and std.ascii.toLower(word[word.len - 1]) == 'b') {
            const number = word[0 .. word.len - 1];
            var digits = number.len > 0;
            var dots: usize = 0;
            for (number) |c| {
                if (c == '.') {
                    dots += 1;
                } else if (!std.ascii.isDigit(c)) {
                    digits = false;
                }
            }
            if (digits and dots <= 1) {
                if (std.fmt.parseFloat(f64, number)) |bytes| {
                    small = small or bytes <= 72;
                    tiny = tiny or bytes <= 15;
                } else |_| {}
                continue;
            }
        }
        for (small_words) |word_lower| {
            if (std.ascii.eqlIgnoreCase(word, word_lower)) small = true;
        }
        for (tiny_words) |word_lower| {
            if (std.ascii.eqlIgnoreCase(word, word_lower)) tiny = true;
        }
    }
    return .{ .small = small, .tiny = tiny };
}

fn ratedIn(allocator: std.mem.Allocator, list: []const Entry) ![]Rated {
    var out = std.ArrayList(Rated).empty;
    errdefer out.deinit(allocator);
    for (list) |entry| {
        if (entry.provider_id.len == 0) continue;
        const size = sizeOf(entry.model);
        try out.append(allocator, .{
            .id = entry.id,
            .model = entry.model,
            .provider_id = entry.provider_id,
            .provider_name = entry.provider_name,
            .small = size.small,
            .tiny = size.tiny,
        });
    }
    return out.toOwnedSlice(allocator);
}

fn ratedLess(_: void, a: Rated, b: Rated) bool {
    if (a.maker != b.maker) return a.maker;
    if ((a.out >= 10.0) != (b.out >= 10.0)) return a.out >= 10.0;
    if (a.small != b.small) return !a.small;
    if (a.out != b.out) return a.out > b.out;
    return false;
}

fn cheapestLess(_: void, a: Rated, b: Rated) bool {
    if (a.maker != b.maker) return a.maker;
    if (a.tiny != b.tiny) return !a.tiny;
    if (a.out != b.out) return a.out > b.out;
    return false;
}

fn strongest(allocator: std.mem.Allocator, models: []const Rated) ![]Rated {
    var out = std.ArrayList(Rated).empty;
    errdefer out.deinit(allocator);
    for (models) |model| {
        if (model.out <= 100.0) try out.append(allocator, model);
    }
    std.sort.insertion(Rated, out.items, {}, ratedLess);
    return out.toOwnedSlice(allocator);
}

fn cheapest(allocator: std.mem.Allocator, models: []const Rated, strong: Rated) ![]Rated {
    var out = std.ArrayList(Rated).empty;
    errdefer out.deinit(allocator);
    for (models) |model| {
        if (std.mem.eql(u8, model.id, strong.id)) continue;
        if (strong.out > 0 and model.out > 0) {
            if (model.out <= strong.out / 4 or (model.out < strong.out and model.small and !strong.small)) {
                try out.append(allocator, model);
            }
        } else if (model.small and !strong.small) {
            try out.append(allocator, model);
        }
    }
    std.sort.insertion(Rated, out.items, {}, cheapestLess);
    return out.toOwnedSlice(allocator);
}

fn groupIsPlan(store: *const providers_json.Store, provider_id: []const u8) bool {
    const provider = store.providerById(provider_id) orelse return false;
    if (json_doc.get(provider.value, "login") != null) return true;
    if (json_doc.get(provider.value, "accounts") != null) return true;
    const keys = provider.keyList(store.allocator) catch return false;
    defer store.allocator.free(keys);
    for (keys) |key| {
        if (key.plan.len > 0) return true;
    }
    return false;
}

fn templateGroupJson(
    allocator: std.mem.Allocator,
    id: []const u8,
    name: []const u8,
    members: []const []const u8,
    routing: []const u8,
) !std.json.Value {
    var group: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&group, allocator, "id", id);
    try json_doc.setString(&group, allocator, "name", name);
    try json_doc.set(&group, allocator, "members", try stringArray(allocator, members));
    try json_doc.setString(&group, allocator, "routing", routing);
    return group;
}

fn templateJson(
    allocator: std.mem.Allocator,
    kind: []const u8,
    id: []const u8,
    name: []const u8,
    group: std.json.Value,
    why: []const u8,
    need: []const u8,
    of: []const u8,
) !std.json.Value {
    // the id and name are the group's own, which `group` already carries
    _ = id;
    _ = name;
    var out: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&out, allocator, "kind", kind);
    try json_doc.set(&out, allocator, "group", group);
    if (why.len > 0) try json_doc.setString(&out, allocator, "why", why);
    if (need.len > 0) try json_doc.setString(&out, allocator, "need", need);
    if (of.len > 0) try json_doc.setString(&out, allocator, "of", of);
    return out;
}

/// Whether a "provider/model" member is served by provider_id.
fn memberProviderIs(member: []const u8, provider_id: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, member, '/') orelse return false;
    return std.mem.eql(u8, member[0..slash], provider_id);
}

fn templatesJson(
    allocator: std.mem.Allocator,
    list: []const Entry,
    store: *const providers_json.Store,
) !std.json.Value {
    const models = try ratedIn(allocator, list);
    defer allocator.free(models);
    const strong = try strongest(allocator, models);
    defer allocator.free(strong);

    var out: std.json.Array = .init(allocator);
    errdefer out.deinit();

    // smart and thrifty both need a cheap model beside the strongest
    var cheap: []Rated = &.{};
    defer if (cheap.len > 0) allocator.free(cheap);
    if (strong.len > 0) cheap = try cheapest(allocator, models, strong[0]);

    const best = if (strong.len > 0) strong[0] else Rated{ .id = "", .model = "", .provider_id = "", .provider_name = "" };
    const best_name = if (best.model.len > 0) best.model else "";

    const smart = if (strong.len == 0) blk: {
        break :blk try templateJson(
            allocator,
            "smart",
            "smart-split",
            "Hard to strong, easy to cheap",
            try templateGroupJson(allocator, "smart-split", "Hard to strong, easy to cheap", &.{}, "order"),
            "no model to make it of: add a provider first",
            "provider",
            "",
        );
    } else if (cheap.len == 0) blk: {
        const why = try std.fmt.allocPrint(allocator, "no model cheap beside {s} to send the easy turns to", .{best_name});
        break :blk try templateJson(
            allocator,
            "smart",
            "smart-split",
            "Hard to strong, easy to cheap",
            try templateGroupJson(allocator, "smart-split", "Hard to strong, easy to cheap", &.{}, "order"),
            why,
            "cheap",
            best_name,
        );
    } else blk: {
        const members = [_][]const u8{ best.id, cheap[0].id };
        break :blk try templateJson(
            allocator,
            "smart",
            "smart-split",
            "Hard to strong, easy to cheap",
            try templateGroupJson(allocator, "smart-split", "Hard to strong, easy to cheap", &members, "order"),
            "",
            "",
            "",
        );
    };
    try out.append(smart);

    const thrifty = if (strong.len == 0) blk: {
        break :blk try templateJson(
            allocator,
            "thrifty",
            "cheap-first",
            "Cheap first",
            try templateGroupJson(allocator, "cheap-first", "Cheap first", &.{}, "order"),
            "no model to make it of: add a provider first",
            "provider",
            "",
        );
    } else if (cheap.len == 0) blk: {
        const why = try std.fmt.allocPrint(allocator, "no model cheap beside {s} to send the easy turns to", .{best_name});
        break :blk try templateJson(
            allocator,
            "thrifty",
            "cheap-first",
            "Cheap first",
            try templateGroupJson(allocator, "cheap-first", "Cheap first", &.{}, "order"),
            why,
            "cheap",
            best_name,
        );
    } else blk: {
        var members = std.ArrayList([]const u8).empty;
        defer members.deinit(allocator);
        try members.append(allocator, cheap[0].id);
        var picked_other = false;
        // a second cheap one from another provider, another model when
        // there is one: a model that fails on one provider for what was
        // asked likely fails on the next too
        for (cheap) |option| {
            if (!std.mem.eql(u8, option.provider_id, cheap[0].provider_id) and
                !std.mem.eql(u8, option.model, cheap[0].model))
            {
                try members.append(allocator, option.id);
                picked_other = true;
                break;
            }
        }
        if (!picked_other) {
            for (cheap) |option| {
                if (!std.mem.eql(u8, option.provider_id, cheap[0].provider_id)) {
                    try members.append(allocator, option.id);
                    break;
                }
            }
        }
        try members.append(allocator, best.id);
        break :blk try templateJson(
            allocator,
            "thrifty",
            "cheap-first",
            "Cheap first",
            try templateGroupJson(allocator, "cheap-first", "Cheap first", members.items, "order"),
            "",
            "",
            "",
        );
    };
    try out.append(thrifty);

    // steady, plan and fast: the strongest of each provider, up to three
    var steady_members = std.ArrayList([]const u8).empty;
    defer steady_members.deinit(allocator);
    for (strong) |model| {
        if (steady_members.items.len == 3) break;
        var seen = false;
        for (steady_members.items) |member| {
            if (memberProviderIs(member, model.provider_id)) {
                seen = true;
                break;
            }
        }
        if (!seen) try steady_members.append(allocator, model.id);
    }
    const steady_why = if (steady_members.items.len < 2) blk: {
        const why = try std.fmt.allocPrint(allocator, "it needs models from two providers: {s} is the only one", .{best.provider_name});
        break :blk why;
    } else "";
    const steady = try templateJson(
        allocator,
        "steady",
        "never-stuck",
        "Never stuck",
        try templateGroupJson(
            allocator,
            "never-stuck",
            "Never stuck",
            if (steady_members.items.len < 2) &.{} else steady_members.items,
            "order",
        ),
        steady_why,
        if (steady_members.items.len < 2) "providers" else "",
        if (steady_members.items.len < 2) best.provider_name else "",
    );
    try out.append(steady);

    var plan_found = false;
    for (strong) |model| {
        if (groupIsPlan(store, model.provider_id)) plan_found = true;
    }
    var plan_why: []const u8 = "";
    var plan_members: []const []const u8 = &.{};
    if (steady_members.items.len < 2) {
        plan_why = steady_why;
    } else if (!plan_found) {
        plan_why = "no provider of yours is billed by a plan: add a subscription or token plan";
        plan_members = &.{};
    } else {
        plan_members = steady_members.items;
    }
    const plan = try templateJson(
        allocator,
        "plan",
        "plan-first",
        "Plan first",
        try templateGroupJson(allocator, "plan-first", "Plan first", plan_members, "order"),
        plan_why,
        if (steady_members.items.len < 2) "providers" else if (!plan_found) "plan" else "",
        if (steady_members.items.len < 2) best.provider_name else "",
    );
    try out.append(plan);

    const fast = try templateJson(
        allocator,
        "fast",
        "fastest-first",
        "Fastest first",
        try templateGroupJson(
            allocator,
            "fastest-first",
            "Fastest first",
            if (steady_members.items.len < 2) &.{} else steady_members.items,
            "fast",
        ),
        steady_why,
        if (steady_members.items.len < 2) "providers" else "",
        if (steady_members.items.len < 2) best.provider_name else "",
    );
    try out.append(fast);

    // even: the strongest model, from each provider that serves it
    var even_members = std.ArrayList([]const u8).empty;
    defer even_members.deinit(allocator);
    if (strong.len > 0) {
        const bare = best.model[(std.mem.lastIndexOfScalar(u8, best.model, '/') orelse 0)..];
        for (strong) |model| {
            if (even_members.items.len == 4) break;
            const other_bare = model.model[(std.mem.lastIndexOfScalar(u8, model.model, '/') orelse 0)..];
            if (!std.ascii.eqlIgnoreCase(bare, other_bare)) continue;
            var seen = false;
            for (even_members.items) |member| {
                if (memberProviderIs(member, model.provider_id)) seen = true;
            }
            if (!seen) try even_members.append(allocator, model.id);
        }
    }
    try out.append(try templateJson(
        allocator,
        "even",
        "spread-evenly",
        "Spread evenly",
        try templateGroupJson(allocator, "spread-evenly", "Spread evenly", even_members.items, "rotate"),
        "",
        "",
        "",
    ));

    return .{ .array = out };
}

fn groupKeyListJson(
    allocator: std.mem.Allocator,
    keys: *const caller_keys.Store,
) !std.json.Value {
    var out: std.json.Array = .init(allocator);
    errdefer out.deinit();
    for (keys.items()) |*item| {
        if (item.* != .object) continue;
        const key: caller_keys.Key = .{ .value = item };
        // A key that may not ask for models is not offered, as groupKeys
        // leaves it out: an issued, read-only or browser key.
        if (key.issuer().len > 0 or key.readOnly() or key.browser()) continue;
        var row: std.json.Value = .{ .object = .{} };
        try json_doc.setString(&row, allocator, "id", key.id());
        try json_doc.setString(&row, allocator, "name", key.name());
        try json_doc.setString(&row, allocator, "masked", try caller_keys.mask(allocator, key));
        if (key.off()) try json_doc.setBool(&row, allocator, "off", true);
        try out.append(row);
    }
    return .{ .array = out };
}

fn findGroupEntry(list: []const Entry, id: []const u8) ?Entry {
    for (list) |entry| {
        if (entry.group.len == 0) continue;
        if (std.mem.eql(u8, entry.group, id) or std.mem.eql(u8, entry.id, id)) return entry;
    }
    return null;
}

/// RoutingGroupsBody is `GET /v1/magpie/admin/routing-groups`: the user's
/// saved groups and the ones magpie finds, each with its resolved member
/// rows, the models a group can be made of, the templates, and the
/// provider models. Prices, catalog-derived efforts/context/images and the
/// decision/drawer lists are M4 work; `clock` is the system's offset, with
/// no IANA zone name (Zig's std has no time zone database).
pub fn routingGroupsBody(
    allocator: std.mem.Allocator,
    store: *const providers_json.Store,
    settings: settings_json.Settings,
    keys: *const caller_keys.Store,
    now: std.Io.Timestamp,
) ![]u8 {
    const list = try entries(allocator, store);
    defer allocator.free(list);

    var groups: std.json.Array = .init(allocator);
    errdefer groups.deinit();
    for (list) |entry| {
        if (entry.group.len == 0) continue;
        if (entry.auto) {
            try groups.append(try foundGroupJson(allocator, entry, store));
        } else if (store.groupById(entry.group)) |group| {
            try groups.append(try groupJson(allocator, group.value, store));
        }
    }

    var models: std.json.Array = .init(allocator);
    errdefer models.deinit();
    for (list) |entry| {
        if (entry.provider_id.len == 0) continue;
        const row = try modelObject(allocator, entry);
        var row_value = row;
        try json_doc.setBool(&row_value, allocator, "imagesUnknown", true);
        try models.append(row_value);
    }

    var skippable: std.json.Array = .init(allocator);
    errdefer skippable.deinit();
    for (store.providers()) |*value| {
        if (value.* != .object) continue;
        const provider = providers_json.Provider.init(value);
        if (!providerReady(provider)) continue;
        var row: std.json.Value = .{ .object = .{} };
        try json_doc.setString(&row, allocator, "id", provider.id());
        try json_doc.setString(&row, allocator, "name", providerLabel(provider));
        try skippable.append(row);
    }

    var defaults: std.json.Value = .{ .object = .{} };
    try json_doc.setBool(&defaults, allocator, "sink", settings.groupSink());
    try json_doc.setInt(&defaults, allocator, "firstToken", settings.groupFirstToken());
    try json_doc.setInt(&defaults, allocator, "patience", settings.groupPatience());

    var clock: std.json.Value = .{ .object = .{} };
    try json_doc.setInt(&clock, allocator, "offset", usage_ledger.localOffsetSeconds(now) orelse 0);

    var root: std.json.Value = .{ .object = .{} };
    try json_doc.set(&root, allocator, "groups", .{ .array = groups });
    try json_doc.set(&root, allocator, "models", .{ .array = models });
    try json_doc.set(&root, allocator, "pools", arrayValue(allocator));
    try json_doc.set(&root, allocator, "deciders", arrayValue(allocator));
    try json_doc.set(&root, allocator, "drawers", arrayValue(allocator));
    try json_doc.setBool(&root, allocator, "found", !store.noAutoGroups());
    try json_doc.setBool(&root, allocator, "ofOne", store.autoGroupsOfOne());
    try json_doc.set(&root, allocator, "skip", try stringArray(allocator, try skippedProviders(allocator, store)));
    try json_doc.set(&root, allocator, "skippable", .{ .array = skippable });
    try json_doc.set(&root, allocator, "templates", try templatesJson(allocator, list, store));
    try json_doc.set(&root, allocator, "clock", clock);
    try json_doc.set(&root, allocator, "links", .{ .object = .{} });
    try json_doc.set(&root, allocator, "from", .{ .object = .{} });
    try json_doc.set(&root, allocator, "accounts", .{ .object = .{} });
    try json_doc.set(&root, allocator, "gatewayKeys", try groupKeyListJson(allocator, keys));
    try json_doc.set(&root, allocator, "defaults", defaults);
    try json_doc.set(&root, allocator, "jsRoutings", arrayValue(allocator));
    return stringify(allocator, root);
}

/// The one group `GET /routing-groups/{id}` answers: by its id or by the
/// ref agents pick it by (`group/<id>`, `auto/<model>`), as `adminGroup`
/// looks it up.
pub fn groupById(allocator: std.mem.Allocator, store: *const providers_json.Store, raw: []const u8) !?std.json.Value {
    var id = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (std.mem.startsWith(u8, id, "magpie/")) id = id["magpie/".len..];
    const list = try entries(allocator, store);
    defer allocator.free(list);
    const entry = findGroupEntry(list, id) orelse {
        // the id may be the group's own, not its ref
        var lowered_buf: [256]u8 = undefined;
        if (id.len > lowered_buf.len) return null;
        const lowered = std.ascii.lowerString(&lowered_buf, id);
        const found = findGroupEntry(list, lowered) orelse return null;
        if (found.auto) return try foundGroupJson(allocator, found, store);
        const group = store.groupById(found.group) orelse return null;
        return try groupJson(allocator, group.value, store);
    };
    if (entry.auto) return try foundGroupJson(allocator, entry, store);
    const group = store.groupById(entry.group) orelse return null;
    return try groupJson(allocator, group.value, store);
}

// ── group writes ────────────────────────────────────────────────────────
//
// `POST /routing-groups/{create,update,delete}`: the Go management API's
// `adminGroupWrite` and the app's `/api/groups/save` and `delete` actions.
// A group is checked as `provider.SaveGroup` checks it for the fields a
// parity case sends; the rest of the editor's validation (rules, patterns,
// member accounts) is M2/M6 work and is refused rather than saved blindly.

pub const GroupWrite = struct {
    status: u16 = 200,
    message: []const u8 = "",
};

const group_fields = [_][]const u8{
    "name",           "note",          "members",    "former",         "match",
    "placed",         "routing",       "affinity",   "routedAt",       "sink",
    "noSink",         "firstToken",    "patience",   "off",            "pick",
    "review",         "rules",         "classifier", "classifierMore", "intentSure",
    "classifyPrompt", "classifyImage", "effort",     "levels",         "fast",
    "ultra",          "accounts",      "seen",       "keys",           "weights",
    "effortMaps",     "template",      "hidden",     "compact",        "family",
    "context",        "disabled",      "redact",     "unlists",        "auto",
};

fn groupFieldAllowed(name: []const u8) bool {
    for (group_fields) |field| {
        if (std.mem.eql(u8, field, name)) return true;
    }
    return false;
}

fn copyValue(allocator: std.mem.Allocator, value: std.json.Value) error{OutOfMemory}!std.json.Value {
    return switch (value) {
        .null => .null,
        .bool => |flag| .{ .bool = flag },
        .integer => |number| .{ .integer = number },
        .float => |number| .{ .float = number },
        .number_string => |text| .{ .number_string = try allocator.dupe(u8, text) },
        .string => |text| .{ .string = try allocator.dupe(u8, text) },
        .array => |array| blk: {
            var out = std.json.Array.init(allocator);
            for (array.items) |item| try out.append(try copyValue(allocator, item));
            break :blk .{ .array = out };
        },
        .object => |object| blk: {
            var out: std.json.ObjectMap = .empty;
            var it = object.iterator();
            while (it.next()) |entry| {
                try out.put(allocator, try allocator.dupe(u8, entry.key_ptr.*), try copyValue(allocator, entry.value_ptr.*));
            }
            break :blk .{ .object = out };
        },
    };
}

fn groupSlug(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var gap = false;
    for (name) |c| {
        const lower = std.ascii.toLower(c);
        if ((lower >= 'a' and lower <= 'z') or (lower >= '0' and lower <= '9') or lower == '.') {
            if (gap and out.items.len > 0) try out.append(allocator, '-');
            gap = false;
            try out.append(allocator, lower);
        } else {
            gap = true;
        }
    }
    // a run of dots is one, and none starts or ends the id
    var index: usize = 0;
    while (index < out.items.len) {
        if (out.items[index] == '.' and index > 0 and out.items[index - 1] == '.') {
            _ = out.orderedRemove(index);
        } else {
            index += 1;
        }
    }
    var start: usize = 0;
    var end = out.items.len;
    while (start < end and (out.items[start] == '-' or out.items[start] == '.')) start += 1;
    while (end > start and (out.items[end - 1] == '-' or out.items[end - 1] == '.')) end -= 1;
    return allocator.dupe(u8, out.items[start..end]);
}

fn groupString(body: *const std.json.Value, key: []const u8) []const u8 {
    return json_doc.getString(body, key) orelse "";
}

fn groupMembersJson(allocator: std.mem.Allocator, body: *const std.json.Value) !?std.json.Value {
    const items = json_doc.getArray(body, "members") orelse return null;
    var out = std.json.Array.init(allocator);
    for (items) |item| {
        if (item == .string) try out.append(.{ .string = item.string });
    }
    return .{ .array = out };
}

/// The stored group object a write makes of `base` and `body`: the allowed
/// fields of body over base, with the id and name cleaned as SaveGroup
/// cleans them.
fn groupObject(
    allocator: std.mem.Allocator,
    base: ?*const std.json.Value,
    body: *const std.json.Value,
    id: []const u8,
    result: *GroupWrite,
) !?std.json.Value {
    var out: std.json.Value = .{ .object = .{} };
    if (base) |value| {
        const object = switch (value.*) {
            .object => |object| object,
            else => return null,
        };
        var it = object.iterator();
        while (it.next()) |entry| {
            if (!groupFieldAllowed(entry.key_ptr.*)) continue;
            try json_doc.set(&out, allocator, entry.key_ptr.*, try copyValue(allocator, entry.value_ptr.*));
        }
    }
    if (body.* == .object) {
        var it = body.object.iterator();
        while (it.next()) |entry| {
            if (!groupFieldAllowed(entry.key_ptr.*)) continue;
            try json_doc.set(&out, allocator, entry.key_ptr.*, try copyValue(allocator, entry.value_ptr.*));
        }
    }

    var name = std.mem.trim(u8, groupString(&out, "name"), &std.ascii.whitespace);
    // the id comes from the caller's buffers (a stack copy in the write
    // paths); the stored group must own its strings
    const owned_id = try allocator.dupe(u8, id);
    try json_doc.setString(&out, allocator, "id", owned_id);
    if (name.len == 0) name = owned_id;
    try json_doc.setString(&out, allocator, "name", try allocator.dupe(u8, name));
    if (json_doc.get(&out, "members") == null) {
        try json_doc.set(&out, allocator, "members", .{ .array = std.json.Array.init(allocator) });
    }
    const members = json_doc.getArray(&out, "members");
    const match = json_doc.getArray(&out, "match");
    const members_len = if (members) |list| list.len else 0;
    const match_len = if (match) |list| list.len else 0;
    if (members_len == 0 and match_len == 0) {
        result.* = .{ .status = 400, .message = "a group needs a model in it, or a pattern its models match" };
        return null;
    }
    return out;
}

fn groupWriteError(status: u16, message: []const u8) GroupWrite {
    return .{ .status = status, .message = message };
}

/// adminError's answer: `{"error": message}` and its newline.
pub fn adminErrorBody(allocator: std.mem.Allocator, message: []const u8) ![]u8 {
    var root: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&root, allocator, "error", message);
    return stringify(allocator, root);
}

pub fn createGroup(
    allocator: std.mem.Allocator,
    store: *providers_json.Store,
    body: *const std.json.Value,
) !GroupWrite {
    if (body.* != .object) return groupWriteError(400, "the body is a routing group as JSON");
    const raw_id = std.mem.trim(u8, groupString(body, "id"), &std.ascii.whitespace);
    const name = std.mem.trim(u8, groupString(body, "name"), &std.ascii.whitespace);
    var lowered_buf: [1024]u8 = undefined;
    if (raw_id.len > lowered_buf.len) return groupWriteError(400, "the group's id is too long");
    var id = std.ascii.lowerString(&lowered_buf, raw_id);
    if (id.len == 0) id = try groupSlug(allocator, name);
    if (groupString(body, "from").len > 0) {
        return groupWriteError(400, "create makes a new group: it takes no \"from\" (rename one with update)");
    }
    const list = try entries(allocator, store);
    defer allocator.free(list);
    if (id.len > 0 and findGroupEntry(list, id) != null) {
        const message = try std.fmt.allocPrint(allocator, "magpie has a routing group \"{s}\" already: change it with update", .{id});
        return groupWriteError(409, message);
    }
    if (id.len == 0) return groupWriteError(400, "a group's id must be lowercase letters, digits, dots and dashes");
    if (!std.mem.eql(u8, try groupSlug(allocator, id), id)) {
        const message = try std.fmt.allocPrint(allocator, "a group's id must be lowercase letters, digits, dots and dashes, not \"{s}\"", .{id});
        return groupWriteError(400, message);
    }

    var result = GroupWrite{};
    const maybe_object = try groupObject(allocator, null, body, id, &result);
    const object = maybe_object orelse return result;

    const root = try store.root();
    var groups = switch (root.*) {
        .object => |*map| map.getPtr("groups"),
        else => null,
    };
    if (groups == null) {
        try json_doc.set(root, store.allocator, "groups", .{ .array = std.json.Array.init(store.allocator) });
        groups = switch (root.*) {
            .object => |*map| map.getPtr("groups"),
            else => null,
        };
    }
    const array = switch (groups.?.*) {
        .array => |*array| array,
        else => return groupWriteError(500, "providers.json's groups is not a list"),
    };
    try array.append(object);
    store.save() catch |err| return groupWriteError(500, @errorName(err));
    return result;
}

pub fn updateGroup(
    allocator: std.mem.Allocator,
    store: *providers_json.Store,
    body: *const std.json.Value,
) !GroupWrite {
    if (body.* != .object) return groupWriteError(400, "the body is a routing group as JSON");
    var from_buf: [1024]u8 = undefined;
    const raw_from = std.mem.trim(u8, groupString(body, "from"), &std.ascii.whitespace);
    const raw_id = std.mem.trim(u8, groupString(body, "id"), &std.ascii.whitespace);
    if (raw_from.len > from_buf.len or raw_id.len > from_buf.len) {
        return groupWriteError(400, "the group's id is too long");
    }
    var id = std.ascii.lowerString(&from_buf, raw_id);
    var from_buf2: [1024]u8 = undefined;
    var from = std.ascii.lowerString(&from_buf2, raw_from);
    if (from.len == 0) from = id;
    if (from.len == 0) return groupWriteError(404, "magpie has no routing group \"\"");
    if (id.len == 0) id = from;

    var index: ?usize = null;
    var found_entry: ?Entry = null;
    for (store.groups(), 0..) |*value, i| {
        if (value.* != .object) continue;
        if (std.mem.eql(u8, providers_json.Group.init(value).id(), from)) {
            index = i;
            break;
        }
    }
    if (index == null) {
        const list = try entries(allocator, store);
        defer allocator.free(list);
        const entry = findGroupEntry(list, from);
        if (entry) |found| {
            if (!found.auto) return groupWriteError(404, "magpie has no routing group");
            found_entry = found;
        }
    }
    if (index == null and found_entry == null) {
        const message = try std.fmt.allocPrint(allocator, "magpie has no routing group \"{s}\"", .{from});
        return groupWriteError(404, message);
    }
    if (!std.mem.eql(u8, id, from)) {
        const list = try entries(allocator, store);
        defer allocator.free(list);
        if (findGroupEntry(list, id) != null) {
            const message = try std.fmt.allocPrint(allocator, "magpie has a routing group \"{s}\" already", .{id});
            return groupWriteError(409, message);
        }
    }
    if (!std.mem.eql(u8, try groupSlug(allocator, id), id)) {
        const message = try std.fmt.allocPrint(allocator, "a group's id must be lowercase letters, digits, dots and dashes, not \"{s}\"", .{id});
        return groupWriteError(400, message);
    }

    var base: std.json.Value = undefined;
    if (index) |i| {
        base = store.groups()[i];
    } else {
        const found = found_entry.?;
        var object: std.json.Value = .{ .object = .{} };
        try json_doc.setString(&object, allocator, "id", found.group);
        try json_doc.setString(&object, allocator, "name", found.name);
        try json_doc.set(&object, allocator, "members", try stringArray(allocator, found.group_members));
        try json_doc.setBool(&object, allocator, "auto", true);
        base = object;
    }
    var result = GroupWrite{};
    const maybe_object = try groupObject(allocator, &base, body, id, &result);
    const object = maybe_object orelse return result;

    const root = try store.root();
    const array = switch (root.*) {
        .object => |*map| blk: {
            const groups = map.getPtr("groups") orelse return groupWriteError(500, "providers.json has no groups list");
            break :blk switch (groups.*) {
                .array => |*list| list,
                else => return groupWriteError(500, "providers.json's groups is not a list"),
            };
        },
        else => return groupWriteError(500, "providers.json is not an object"),
    };
    if (index) |i| {
        array.items[i] = object;
    } else {
        try array.append(object);
    }
    store.save() catch |err| return groupWriteError(500, @errorName(err));
    return result;
}

pub fn deleteGroup(
    allocator: std.mem.Allocator,
    store: *providers_json.Store,
    body: *const std.json.Value,
) !GroupWrite {
    if (body.* != .object) return groupWriteError(400, "the body is a routing group as JSON");
    var ids = std.ArrayList([]const u8).empty;
    defer ids.deinit(allocator);
    if (json_doc.getArray(body, "ids")) |items| {
        for (items) |item| {
            if (item == .string) try ids.append(allocator, item.string);
        }
    }
    if (ids.items.len == 0) {
        try ids.append(allocator, groupString(body, "id"));
    }

    const root = try store.root();
    const array = switch (root.*) {
        .object => |*map| blk: {
            const groups = map.getPtr("groups") orelse break :blk null;
            break :blk switch (groups.*) {
                .array => |*list| list,
                else => null,
            };
        },
        else => null,
    };

    for (ids.items) |raw| {
        var id_buf: [1024]u8 = undefined;
        if (raw.len > id_buf.len) return groupWriteError(404, raw);
        const id = std.ascii.lowerString(&id_buf, std.mem.trim(u8, raw, &std.ascii.whitespace));
        var found = false;
        if (array) |list| {
            for (list.items) |item| {
                if (item != .object) continue;
                if (std.mem.eql(u8, providers_json.Group.init(&item).id(), id)) {
                    found = true;
                    break;
                }
            }
        }
        if (!found) {
            const message = try std.fmt.allocPrint(allocator, "no group \"{s}\"", .{id});
            return groupWriteError(404, message);
        }
    }
    if (array) |list| {
        for (ids.items) |raw| {
            const id = std.mem.trim(u8, raw, &std.ascii.whitespace);
            var i: usize = 0;
            while (i < list.items.len) : (i += 1) {
                const item = &list.items[i];
                if (item.* != .object) continue;
                if (std.ascii.eqlIgnoreCase(providers_json.Group.init(item).id(), id)) {
                    _ = list.orderedRemove(i);
                    break;
                }
            }
        }
    }
    store.save() catch |err| return groupWriteError(500, @errorName(err));
    return .{};
}

fn accountNames(allocator: std.mem.Allocator, store: *const providers_json.Store) !std.json.Value {
    var out: std.json.Value = .{ .object = .{} };
    for (store.providers()) |*value| {
        if (value.* != .object) continue;
        const provider = providers_json.Provider.init(value);
        const keys = try provider.keyList(allocator);
        defer allocator.free(keys);
        for (keys) |key| {
            if (key.key.len == 0) continue;
            const fingerprint = try keyFingerprint(allocator, key.key);
            const name = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ provider.id(), fingerprint });
            const shown = if (key.name.len > 0)
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ provider.id(), key.name })
            else
                try std.fmt.allocPrint(
                    allocator,
                    "{s}/{s}",
                    .{ provider.id(), try providerMask(allocator, key.key) },
                );
            try json_doc.setString(&out, allocator, name, shown);
        }
    }
    return out;
}

const SpendWindow = struct {
    calls: i64 = 0,
    tokens: i64 = 0,
    cost: f64 = 0,
    unpriced: i64 = 0,
};

/// `budget.Spending`: what a gateway key used today, this month and in
/// all, as the Gateway page shows under every key. Calls are the key's own
/// and those of keys issued under it; tokens are input, output and cache
/// writes, as a limit counts them.
const Spending = struct {
    today: SpendWindow = .{},
    month: SpendWindow = .{},
    total: SpendWindow = .{},
};

fn spendWindowJson(allocator: std.mem.Allocator, window: SpendWindow) !std.json.Value {
    var out: std.json.Value = .{ .object = .{} };
    try json_doc.setInt(&out, allocator, "calls", window.calls);
    try json_doc.setInt(&out, allocator, "tokens", window.tokens);
    try json_doc.set(&out, allocator, "cost", .{ .number_string = try std.fmt.allocPrint(allocator, "{d}", .{window.cost}) });
    if (window.unpriced > 0) try json_doc.setInt(&out, allocator, "unpriced", window.unpriced);
    return out;
}

fn spendingJson(allocator: std.mem.Allocator, spending: Spending) !std.json.Value {
    var out: std.json.Value = .{ .object = .{} };
    try json_doc.set(&out, allocator, "today", try spendWindowJson(allocator, spending.today));
    try json_doc.set(&out, allocator, "month", try spendWindowJson(allocator, spending.month));
    try json_doc.set(&out, allocator, "total", try spendWindowJson(allocator, spending.total));
    return out;
}

const SpendScan = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMap(Spending),
    today: []const u8,
    month: []const u8,
};

fn addSpendWindow(window: *SpendWindow, handed_on: bool, input: i64, output: i64, cache_write: i64) void {
    if (!handed_on) window.calls += 1;
    window.tokens += input + output + cache_write;
    // No price table is read yet (M4/M5): every counted call is unpriced.
    window.unpriced += 1;
}

fn spendRecord(context: *SpendScan, line: []const u8, value: *const std.json.Value) !void {
    _ = line;
    // counts(): a call refused before an upstream, reported by an app, a
    // probe, or one made on another computer is none of the key's spend.
    if (json_doc.getBool(value, "rejected") orelse false) return;
    const provider = json_doc.getString(value, "provider") orelse "";
    const status = json_doc.getInt(value, "status") orelse 0;
    if (provider.len == 0 and status >= 400) return;
    const source = json_doc.getString(value, "source") orelse "";
    if (std.mem.eql(u8, source, "reported") or
        std.mem.eql(u8, source, "probe") or
        std.mem.eql(u8, source, "mcp") or
        std.mem.eql(u8, source, "search")) return;
    const computer = json_doc.getString(value, "computer") orelse "";
    if (computer.len > 0) return;

    const caller = json_doc.getString(value, "callerKeyId") orelse "";
    const issuer = json_doc.getString(value, "callerIssuerId") orelse "";
    if (caller.len == 0 and issuer.len == 0) return;

    const when = json_doc.getString(value, "t") orelse "";
    const handed_on = json_doc.getBool(value, "handed_on") orelse false;
    const input = json_doc.getInt(value, "in") orelse 0;
    const output = json_doc.getInt(value, "out") orelse 0;
    const cache_write = json_doc.getInt(value, "cache_write") orelse 0;

    const ids = [_][]const u8{ caller, issuer };
    for (ids, 0..) |id, index| {
        if (id.len == 0) continue;
        if (index == 1 and std.mem.eql(u8, id, caller)) continue;
        const entry = try context.map.getOrPut(id);
        if (!entry.found_existing) entry.key_ptr.* = try context.allocator.dupe(u8, id);
        addSpendWindow(&entry.value_ptr.total, handed_on, input, output, cache_write);
        if (when.len >= 7 and context.month.len >= 7 and std.mem.eql(u8, when[0..7], context.month[0..7])) {
            addSpendWindow(&entry.value_ptr.month, handed_on, input, output, cache_write);
        }
        if (when.len >= 10 and context.today.len >= 10 and std.mem.eql(u8, when[0..10], context.today[0..10])) {
            addSpendWindow(&entry.value_ptr.today, handed_on, input, output, cache_write);
        }
    }
}

fn spendingOf(map: *const std.StringHashMap(Spending), id: []const u8) Spending {
    return map.get(id) orelse .{};
}

fn callerKeyJson(allocator: std.mem.Allocator, key: caller_keys.Key, spending: Spending) !std.json.Value {
    var out: std.json.Value = .{ .object = .{} };
    try json_doc.setString(&out, allocator, "id", key.id());
    try json_doc.setString(&out, allocator, "name", key.name());
    if (key.admin().len > 0) try json_doc.setString(&out, allocator, "admin", key.admin());
    if (key.off()) try json_doc.setBool(&out, allocator, "off", true);
    if (key.lan()) try json_doc.setBool(&out, allocator, "lan", true);
    const masked = try caller_keys.mask(allocator, key);
    if (masked.len > 0) try json_doc.setString(&out, allocator, "masked", masked);
    if (key.memory()) try json_doc.setBool(&out, allocator, "memory", true);
    if (key.readOnly()) try json_doc.setBool(&out, allocator, "readOnly", true);
    if (key.browser()) try json_doc.setBool(&out, allocator, "browser", true);
    if (key.issuer().len > 0) try json_doc.setString(&out, allocator, "issuer", key.issuer());
    if (key.expires() != 0) {
        var buffer: [20]u8 = undefined;
        try json_doc.setString(
            &out,
            allocator,
            "expires",
            try allocator.dupe(u8, caller_keys.formatUtcRfc3339(key.expires(), &buffer)),
        );
    }
    try json_doc.set(&out, allocator, "spend", try spendingJson(allocator, spending));
    return out;
}

/// GatewayKeysBody is `GET /v1/magpie/admin/gateway-keys`: every caller
/// key masked with what it spent, and the account names the Providers page
/// shows.
pub fn gatewayKeysBody(
    allocator: std.mem.Allocator,
    store: *const providers_json.Store,
    keys: *const caller_keys.Store,
    io: std.Io,
    data_dir: []const u8,
    now: std.Io.Timestamp,
) ![]u8 {
    var day_buffer: [10]u8 = undefined;
    const today = try usage_ledger.localDay(&day_buffer, now);
    var scan = SpendScan{
        .allocator = allocator,
        .map = std.StringHashMap(Spending).init(allocator),
        .today = today,
        .month = today[0..7],
    };
    usage_ledger.replayUsage(io, allocator, data_dir, &scan, spendRecord) catch {};

    var list: std.json.Array = .init(allocator);
    errdefer list.deinit();
    for (keys.items()) |*item| {
        if (item.* != .object) continue;
        const key: caller_keys.Key = .{ .value = item };
        try list.append(try callerKeyJson(allocator, key, spendingOf(&scan.map, key.id())));
    }

    var root: std.json.Value = .{ .object = .{} };
    try json_doc.set(&root, allocator, "keys", .{ .array = list });
    try json_doc.set(&root, allocator, "accountNames", try accountNames(allocator, store));
    try json_doc.set(&root, allocator, "accountGroups", arrayValue(allocator));
    return stringify(allocator, root);
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

fn testStore(allocator: std.mem.Allocator, data: []const u8) !providers_json.Store {
    return .{
        .allocator = allocator,
        .io = testing.io,
        .path = try allocator.dupe(u8, "/nonexistent/providers.json"),
        .doc = try json_doc.Doc.parse(allocator, data),
    };
}

const sandbox_providers =
    \\{"providers":[
    \\{"id":"stub-anthropic","name":"Stub Anthropic","key":"sk-sandbox-upstream","anthropic":"http://127.0.0.1:19999","models":["stub-model","stub-429","stub-sse-error"]},
    \\{"id":"stub-chat","name":"Stub Chat","key":"sk-sandbox-upstream","chat":"http://127.0.0.1:19999/v1","models":["stub-model","stub-429","stub-sse-error"]},
    \\{"id":"stub-responses","name":"Stub Responses","key":"sk-sandbox-upstream","responses":"http://127.0.0.1:19999/v1","models":["stub-model","stub-429","stub-sse-error"]},
    \\{"id":"stub-gemini","name":"Stub Gemini","key":"sk-sandbox-upstream","gemini":"http://127.0.0.1:19999/v1beta","models":["stub-model","stub-429","stub-sse-error"]}
    \\],"groups":[]}
;

test "info body is the oracle's byte for byte" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = try infoBody(arena, .{
        .version = "0.12.6",
        .models = 15,
        .pid = 19672,
        .serves = "serve",
    });
    const expected =
        \\{"apis":["/v1/chat/completions","/v1/responses","/v1/messages","/v1/systemone","/v1beta/models/{model}:generateContent","/v1/images/generations","/v1/images/edits","/v1/videos","/v1/magpie/native/{provider}/{path}","/v1/embeddings","/v1/rerank","/v1/decisions","/v1/audio/transcriptions","/v1/audio/translations","/v1/audio/speech","/v1/realtime","/v1/magpie/quotas","/v1/magpie/quotas/history","/v1/magpie/accounts","/v1/magpie/usage","/v1/magpie/usage/requests","/v1/magpie/route","/v1/magpie/statusline","/v1/magpie/trace","/v1/magpie/mcp","/mcp/magpie/web-search","/mcp/magpie/vision","/mcp/magpie/memory","/mcp/magpie/sessions","/mcp/magpie/settings","/mcp/magpie/artifacts","/mcp/magpie/image","/mcp/magpie/browser","/mcp/magpie/tools","/mcp/magpie/hub","/mcp/magpie/hub/{agent}"],"models":15,"name":"magpie","pid":19672,"serves":"serve","version":"0.12.6","window":false}
        \\
    ;
    try testing.expectEqualStrings(expected, body);
}

test "info body leaves pid and serves out for another machine" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = try infoBody(arena, .{ .version = "x", .models = 0 });
    try testing.expect(std.mem.indexOf(u8, body, "\"pid\"") == null);
    try testing.expect(std.mem.indexOf(u8, body, "\"serves\"") == null);
    try testing.expect(std.mem.endsWith(u8, body, "\n"));
}

test "entries are the oracle's catalog: found groups, then provider models" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var store = try testStore(arena, sandbox_providers);
    defer store.deinit();

    const list = try entries(arena, &store);
    try testing.expectEqual(@as(usize, 15), list.len);
    try testing.expectEqualStrings("auto/stub-model", list[0].id);
    try testing.expectEqualStrings("auto-stub-model", list[0].group);
    try testing.expectEqualStrings("auto/stub-429", list[1].id);
    try testing.expectEqualStrings("auto/stub-sse-error", list[2].id);
    try testing.expectEqualStrings("stub-anthropic/stub-model", list[3].id);
    try testing.expectEqualStrings("stub-gemini/stub-sse-error", list[14].id);
}

test "models body is the oracle's byte for byte, and its ETag" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var store = try testStore(arena, sandbox_providers);
    defer store.deinit();

    const body = try modelsBody(arena, &store);
    const expected =
        \\{"data":[{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-model","id":"auto/stub-model","magpie_label":"stub-model · routing group","object":"model","owned_by":"stub-anthropic","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-429","id":"auto/stub-429","magpie_label":"stub-429 · routing group","object":"model","owned_by":"stub-anthropic","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-sse-error","id":"auto/stub-sse-error","magpie_label":"stub-sse-error · routing group","object":"model","owned_by":"stub-anthropic","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-model","id":"stub-anthropic/stub-model","magpie_label":"stub-model · Stub Anthropic","native_endpoints":["/v1/messages"],"object":"model","owned_by":"stub-anthropic","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-429","id":"stub-anthropic/stub-429","magpie_label":"stub-429 · Stub Anthropic","native_endpoints":["/v1/messages"],"object":"model","owned_by":"stub-anthropic","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-sse-error","id":"stub-anthropic/stub-sse-error","magpie_label":"stub-sse-error · Stub Anthropic","native_endpoints":["/v1/messages"],"object":"model","owned_by":"stub-anthropic","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-model","id":"stub-chat/stub-model","magpie_label":"stub-model · Stub Chat","native_endpoints":["/v1/chat/completions"],"object":"model","owned_by":"stub-chat","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-429","id":"stub-chat/stub-429","magpie_label":"stub-429 · Stub Chat","native_endpoints":["/v1/chat/completions"],"object":"model","owned_by":"stub-chat","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-sse-error","id":"stub-chat/stub-sse-error","magpie_label":"stub-sse-error · Stub Chat","native_endpoints":["/v1/chat/completions"],"object":"model","owned_by":"stub-chat","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-model","id":"stub-responses/stub-model","magpie_label":"stub-model · Stub Responses","native_endpoints":["/v1/responses"],"object":"model","owned_by":"stub-responses","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-429","id":"stub-responses/stub-429","magpie_label":"stub-429 · Stub Responses","native_endpoints":["/v1/responses"],"object":"model","owned_by":"stub-responses","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-sse-error","id":"stub-responses/stub-sse-error","magpie_label":"stub-sse-error · Stub Responses","native_endpoints":["/v1/responses"],"object":"model","owned_by":"stub-responses","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-model","id":"stub-gemini/stub-model","magpie_label":"stub-model · Stub Gemini","object":"model","owned_by":"stub-gemini","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-429","id":"stub-gemini/stub-429","magpie_label":"stub-429 · Stub Gemini","object":"model","owned_by":"stub-gemini","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"},{"created":0,"created_at":"2025-01-01T00:00:00Z","display_name":"stub-sse-error","id":"stub-gemini/stub-sse-error","magpie_label":"stub-sse-error · Stub Gemini","object":"model","owned_by":"stub-gemini","reasoning":false,"reasoning_levels":[],"supported_parameters":["tools","tool_choice"],"supported_reasoning_levels":[],"tool_call":true,"type":"model"}],"first_id":"auto/stub-model","has_more":false,"last_id":"stub-gemini/stub-sse-error","object":"list"}
        \\
    ;
    try testing.expectEqualStrings(expected, body);

    const tag = try listTag(arena, 200, body);
    try testing.expectEqualStrings("\"ml-cd1d30a673c884657adf14b0\"", tag);
}

test "tags carry sha256 digests and never a key" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var store = try testStore(arena, sandbox_providers);
    defer store.deinit();

    const body = try tagsBody(arena, &store);
    try testing.expect(std.mem.containsAtLeast(
        u8,
        body,
        1,
        "\"digest\":\"32a10225aa623236b3c32d0239f458bb3674d9427ec93e65ef884682c7b13652\"",
    ));
    try testing.expect(std.mem.indexOf(u8, body, "sk-sandbox-upstream") == null);
}

test "provider view masks keys and lists the saved fields" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var store = try testStore(arena, sandbox_providers);
    defer store.deinit();

    const body = try providersBody(arena, &store, .{
        .url = "http://127.0.0.1:3425",
        .lan = false,
        .models = 15,
    }, &.{});
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const providers = parsed.object.get("providers").?.array;
    try testing.expectEqual(@as(usize, 4), providers.items.len);

    const first = providers.items[0].object;
    try testing.expectEqualStrings("stub-anthropic", first.get("id").?.string);
    try testing.expectEqualStrings("127.0.0.1:19999", first.get("host").?.string);
    try testing.expectEqualStrings("sk-s…ream", first.get("key").?.object.get("masked").?.string);
    try testing.expect(first.get("ready").?.bool);
    try testing.expect(std.mem.indexOf(u8, body, "sk-sandbox-upstream") == null);
}

test "gateway keys view masks caller secrets" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var keys = try caller_keys.parse(arena,
        \\[{"id":"parity-admin","name":"parity admin","secret":"sk-magpie-parity-admin","admin":"any"}]
    );
    defer keys.deinit();
    var store = try testStore(arena, sandbox_providers);
    defer store.deinit();

    const body = try gatewayKeysBody(arena, &store, &keys, testing.io, "/nonexistent", std.Io.Timestamp.now(testing.io, .real));
    try testing.expect(std.mem.indexOf(u8, body, "sk-magpie-parity-admin") == null);
    try testing.expect(std.mem.containsAtLeast(u8, body, 1, "\"masked\":\"sk-magpie-…-admin\""));
    try testing.expect(std.mem.containsAtLeast(
        u8,
        body,
        1,
        "\"stub-anthropic/575dce2cfd\":\"stub-anthropic/sk-s…ream\"",
    ));
}

fn testPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    const cwd = try std.process.currentPathAlloc(testing.io, allocator);
    defer allocator.free(cwd);
    const root = try std.fs.path.resolveAlloc(allocator, &.{ cwd, ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(root);
    return std.fs.path.join(allocator, &.{ root, name });
}

test "group create, update and delete write providers.json as SaveGroup does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(testing.allocator, &tmp, providers_json.file_name);
    defer testing.allocator.free(path);
    try fsutil.writeFileAtomic(testing.io, testing.allocator, path, sandbox_providers, 0o600);

    var store = try providers_json.Store.load(testing.allocator, testing.io, path);
    defer store.deinit();

    const created = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        \\{"name":"Parity CRUD","members":["stub-anthropic/stub-model"]}
    ,
        .{},
    );
    const made = try createGroup(arena, &store, &created);
    try testing.expectEqual(@as(u16, 200), made.status);
    const group = store.groupById("parity-crud").?;
    try testing.expectEqualStrings("Parity CRUD", group.name());
    try testing.expectEqual(@as(usize, 1), group.members().len);

    const again = try createGroup(arena, &store, &created);
    try testing.expectEqual(@as(u16, 409), again.status);
    try testing.expectEqualStrings("magpie has a routing group \"parity-crud\" already: change it with update", again.message);

    const updated = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        \\{"id":"parity-crud","note":"updated by parity"}
    ,
        .{},
    );
    const changed = try updateGroup(arena, &store, &updated);
    try testing.expectEqual(@as(u16, 200), changed.status);
    const merged = store.groupById("parity-crud").?;
    try testing.expectEqualStrings("updated by parity", merged.note());
    try testing.expectEqualStrings("Parity CRUD", merged.name());
    try testing.expectEqual(@as(usize, 1), merged.members().len);

    const missing = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        \\{"id":"nothing-here","name":"Nothing","members":["stub-anthropic/stub-model"]}
    ,
        .{},
    );
    const absent = try updateGroup(arena, &store, &missing);
    try testing.expectEqual(@as(u16, 404), absent.status);

    const deleted = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        \\{"id":"parity-crud"}
    ,
        .{},
    );
    const gone = try deleteGroup(arena, &store, &deleted);
    try testing.expectEqual(@as(u16, 200), gone.status);
    try testing.expect(store.groupById("parity-crud") == null);

    const twice = try deleteGroup(arena, &store, &deleted);
    try testing.expectEqual(@as(u16, 404), twice.status);
    try testing.expectEqualStrings("no group \"parity-crud\"", twice.message);
}
