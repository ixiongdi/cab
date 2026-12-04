//! The provider presets the add sheet offers, as the pinned oracle's
//! `provider.Presets()` emits them (`internal/provider/presets.go`).
//!
//! `presets.json` is the oracle build fd47b45cd's own `presets` array, as
//! `GET /v1/magpie/admin/providers` answered it on an empty sandbox: every
//! built-in preset with the fields `presetJSON` adds (`added`, `zhipuTeam`,
//! `accessKey…`, `vertex`, `ownClient`), which are fixed by the preset
//! table. It is kept as data rather than transcribed so a 71-row table
//! cannot drift field by field; the one per-request field, `added`, is
//! recomputed below. Plugin partners' presets are not here: the plugin
//! runtime is out of scope (`parity/matrix.md`), and a sandbox with no
//! plugins installed lists none.
//!
//! To regenerate after a new oracle pin: capture `presets` from that
//! build's `GET /v1/magpie/admin/providers` (the differential harness keeps
//! the body in `parity/out/<run>/report.json`) and write it here with two
//! spaces and a final newline.

const std = @import("std");
const json_doc = @import("json_doc.zig");
const providers_json = @import("providers_json.zig");

const document = @embedFile("presets.json");

/// The preset list for `GET /v1/magpie/admin/providers`, with `added` set
/// as `providersState` sets it: true once any provider is the preset's,
/// whatever its id — a provider's own id or its `preset` field.
pub fn list(allocator: std.mem.Allocator, store: *const providers_json.Store) !std.json.Value {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, document, .{
        .allocate = .alloc_always,
    });

    var have = std.ArrayList([]const u8).empty;
    for (store.providers()) |*value| {
        if (value.* != .object) continue;
        const provider = providers_json.Provider.init(value);
        if (provider.id().len > 0) try appendUnique(allocator, &have, provider.id());
        if (provider.preset().len > 0) try appendUnique(allocator, &have, provider.preset());
    }

    for (parsed.array.items) |*item| {
        const id = json_doc.getString(item, "id") orelse "";
        var added = false;
        for (have.items) |name| {
            if (std.mem.eql(u8, name, id)) added = true;
        }
        try json_doc.setBool(item, allocator, "added", added);
    }
    return parsed;
}

fn appendUnique(
    allocator: std.mem.Allocator,
    target: *std.ArrayList([]const u8),
    value: []const u8,
) !void {
    for (target.items) |seen| {
        if (std.mem.eql(u8, seen, value)) return;
    }
    try target.append(allocator, value);
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

test "presets carry the oracle's rows and mark an added one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var provider_doc = try json_doc.Doc.parse(arena,
        \\{"providers":[{"id":"mine","preset":"anthropic","key":"k","anthropic":"http://127.0.0.1:1"}]}
    );
    defer provider_doc.deinit();
    const store = providers_json.Store{
        .allocator = arena,
        .io = testing.io,
        .path = try arena.dupe(u8, "/nonexistent/providers.json"),
        .doc = provider_doc,
    };

    const value = try list(arena, &store);
    try testing.expectEqual(@as(usize, 71), value.array.items.len);

    const first = value.array.items[0].object;
    try testing.expectEqualStrings("anthropic", first.get("id").?.string);
    try testing.expect(first.get("added").?.bool);
    try testing.expect(!value.array.items[1].object.get("added").?.bool);
}
