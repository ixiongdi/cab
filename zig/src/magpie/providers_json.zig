//! `providers.json`: Magpie's provider catalog — providers, routing groups,
//! search APIs and the file's top-level settings — read from the parsed
//! raw document and written back losslessly, as the port of
//! `internal/provider/provider.go`, `group.go` and `keys.go`.
//!
//! The Go original decodes the whole file into one enormous struct and
//! encodes it again, so a field this port doesn't know yet would be lost.
//! Here the document is the source of truth (`json_doc`), and typed views
//! (`Provider`, `KeyAccount`, `Group`) borrow from it. Account and plugin
//! fields this milestone doesn't use are kept as they are.
//!
//! Reading follows `provider.read`: a missing file is an empty catalog; a
//! file with a UTF-8 BOM is read without it; a file that doesn't parse is
//! replaced by its last good generation (`providers.json.bak`) when that
//! parses; a file that is there and neither it nor its `.bak` parses is
//! unreadable, never an empty catalog. Writing follows `store`:
//! `json.MarshalIndent(f, "", "  ")` plus a newline, the last good
//! generation kept as `.bak` first, a hand-edited file that doesn't parse
//! left as it is, and the derived `matched` members taken off the groups
//! before they are written (`Group.stored`). `placed` is written back: the
//! Go original keeps it.
//!
//! Validation before a write is the Go parser's shape at the top level
//! (object root; providers/groups/searches arrays of objects; the known
//! boolean and string-list fields). A nested provider field with the wrong
//! type is accepted here where Go's decoder would fall back to the `.bak`;
//! this is recorded in `parity/matrix.md`.

const std = @import("std");
const json_doc = @import("json_doc.zig");
const fsutil = @import("fsutil.zig");

pub const file_name = "providers.json";

/// What a file that was never written holds: the Go zero `file` encodes
/// `providers` (which has no omitempty) as null.
const empty_document = "{\"providers\": null}";

pub const Protocol = enum {
    chat,
    responses,
    anthropic,
    gemini,

    pub fn name(self: Protocol) []const u8 {
        return @tagName(self);
    }

    pub fn parse(text: []const u8) ?Protocol {
        inline for (std.meta.fields(Protocol)) |field| {
            if (std.mem.eql(u8, field.name, text)) return @fromBackingInt(@intCast(field.value));
        }
        return null;
    }
};

/// One of a provider's saved keys, the first or one of `keys`.
pub const KeyAccount = struct {
    name: []const u8 = "",
    key: []const u8 = "",
    off: bool = false,
    off_until: []const u8 = "",
    protocol: []const u8 = "",
    weight: i64 = 0,
    plan: []const u8 = "",

    pub fn on(self: KeyAccount) bool {
        return !self.off and self.key.len > 0;
    }
};

fn objectField(value: *const std.json.Value, key: []const u8) ?std.json.Value {
    return json_doc.get(value, key);
}

/// Provider is a typed view of one entry in `providers`, borrowing from
/// the document. Unknown fields stay in the document and are written back.
pub const Provider = struct {
    value: *const std.json.Value,

    pub fn init(value: *const std.json.Value) Provider {
        return .{ .value = value };
    }

    fn str(self: Provider, field: []const u8) []const u8 {
        return json_doc.getString(self.value, field) orelse "";
    }

    fn flag(self: Provider, field: []const u8) bool {
        return json_doc.getBool(self.value, field) orelse false;
    }

    fn number(self: Provider, field: []const u8) i64 {
        return json_doc.getInt(self.value, field) orelse 0;
    }

    pub fn id(self: Provider) []const u8 {
        return self.str("id");
    }

    pub fn name(self: Provider) []const u8 {
        return self.str("name");
    }

    pub fn preset(self: Provider) []const u8 {
        return self.str("preset");
    }

    pub fn key(self: Provider) []const u8 {
        return self.str("key");
    }

    pub fn keyName(self: Provider) []const u8 {
        return self.str("keyName");
    }

    pub fn keyProtocol(self: Provider) []const u8 {
        return self.str("keyProtocol");
    }

    pub fn keyWeight(self: Provider) i64 {
        return self.number("keyWeight");
    }

    pub fn keyPlan(self: Provider) []const u8 {
        return self.str("keyPlan");
    }

    /// The base URLs, one per protocol the vendor serves natively.
    pub fn chat(self: Provider) []const u8 {
        return self.str("chat");
    }

    pub fn responses(self: Provider) []const u8 {
        return self.str("responses");
    }

    pub fn anthropic(self: Provider) []const u8 {
        return self.str("anthropic");
    }

    pub fn gemini(self: Provider) []const u8 {
        return self.str("gemini");
    }

    pub fn baseApi(self: Provider) []const u8 {
        return self.str("baseAPI");
    }

    pub fn endpoint(self: Provider, protocol: Protocol) []const u8 {
        return switch (protocol) {
            .chat => self.chat(),
            .responses => self.responses(),
            .anthropic => self.anthropic(),
            .gemini => self.gemini(),
        };
    }

    /// `""` is the default (Smart) routing.
    pub fn routing(self: Provider) []const u8 {
        return self.str("routing");
    }

    pub fn affinity(self: Provider) []const u8 {
        return self.str("affinity");
    }

    pub fn sink(self: Provider) bool {
        return self.flag("sink");
    }

    pub fn useFirst(self: Provider) bool {
        return self.flag("useFirst");
    }

    pub fn noStandIn(self: Provider) bool {
        return self.flag("noStandIn");
    }

    pub fn off(self: Provider) bool {
        return self.flag("off");
    }

    pub fn listOff(self: Provider) bool {
        return self.flag("listOff");
    }

    pub fn noModels(self: Provider) bool {
        return self.flag("noModels");
    }

    /// The raw `keys` array (the accounts after the first).
    pub fn accounts(self: Provider) []const std.json.Value {
        return json_doc.getArray(self.value, "keys") orelse &.{};
    }

    pub fn fallback(self: Provider) []const std.json.Value {
        return json_doc.getArray(self.value, "fallback") orelse &.{};
    }

    pub fn models(self: Provider) []const std.json.Value {
        return json_doc.getArray(self.value, "models") orelse &.{};
    }

    pub fn pickedFrom(self: Provider) []const std.json.Value {
        return json_doc.getArray(self.value, "pickedFrom") orelse &.{};
    }

    pub fn delisted(self: Provider) []const std.json.Value {
        return json_doc.getArray(self.value, "delisted") orelse &.{};
    }

    pub fn was(self: Provider) []const std.json.Value {
        return json_doc.getArray(self.value, "was") orelse &.{};
    }

    /// The string items of one of the provider's string arrays, in order.
    pub fn stringList(self: Provider, allocator: std.mem.Allocator, field: []const u8) ![][]const u8 {
        const items = json_doc.getArray(self.value, field) orelse return allocator.alloc([]const u8, 0);
        return json_doc.stringArray(allocator, items);
    }

    /// The extra headers sent to the vendor, in file order.
    pub fn headerAt(self: Provider, index: usize) ?struct { name: []const u8, value: []const u8 } {
        const value = objectField(self.value, "headers") orelse return null;
        const object = switch (value) {
            .object => |object| object,
            else => return null,
        };
        if (index >= object.count()) return null;
        const header_name = object.keys()[index];
        const header = object.values()[index];
        const text = switch (header) {
            .string => |text| text,
            else => return null,
        };
        return .{ .name = header_name, .value = text };
    }

    /// The first key as a KeyAccount: `key`/`keyName`/`keyProtocol`/...
    pub fn firstKey(self: Provider) KeyAccount {
        return .{
            .name = self.keyName(),
            .key = self.key(),
            .protocol = self.keyProtocol(),
            .weight = self.keyWeight(),
            .plan = self.keyPlan(),
        };
    }

    /// Every key, the first one included, in the order `KeyList` lists them.
    /// The caller frees the slice.
    pub fn keyList(self: Provider, allocator: std.mem.Allocator) ![]KeyAccount {
        var out = std.ArrayList(KeyAccount).empty;
        errdefer out.deinit(allocator);
        const first = self.key();
        if (first.len > 0) try out.append(allocator, self.firstKey());
        for (self.accounts()) |account| {
            if (account != .object) continue;
            try out.append(allocator, keyAccountOf(&account));
        }
        return out.toOwnedSlice(allocator);
    }

    /// KeysOn: the keys a request may go to, first to last — the first key,
    /// then every saved one that is on. A key listed twice is asked once.
    /// The caller frees the slice.
    pub fn keysOn(self: Provider, allocator: std.mem.Allocator) ![]KeyAccount {
        var out = std.ArrayList(KeyAccount).empty;
        errdefer out.deinit(allocator);
        if (self.key().len == 0) return out.toOwnedSlice(allocator);

        try out.append(allocator, self.firstKey());
        for (self.accounts()) |account| {
            if (account != .object) continue;
            const account_key = keyAccountOf(&account);
            if (!account_key.on()) continue;
            var seen = false;
            for (out.items) |existing| {
                if (std.mem.eql(u8, existing.key, account_key.key)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try out.append(allocator, account_key);
        }
        return out.toOwnedSlice(allocator);
    }
};

fn keyAccountOf(value: *const std.json.Value) KeyAccount {
    return .{
        .name = json_doc.getString(value, "name") orelse "",
        .key = json_doc.getString(value, "key") orelse "",
        .off = json_doc.getBool(value, "off") orelse false,
        .off_until = json_doc.getString(value, "offUntil") orelse "",
        .protocol = json_doc.getString(value, "protocol") orelse "",
        .weight = json_doc.getInt(value, "weight") orelse 0,
        .plan = json_doc.getString(value, "plan") orelse "",
    };
}

/// Group is a typed view of one entry in `groups`, borrowing from the
/// document. `matched` is derived each time the group is read and stripped
/// before it is written; `placed` is stored.
pub const Group = struct {
    value: *const std.json.Value,

    pub fn init(value: *const std.json.Value) Group {
        return .{ .value = value };
    }

    fn str(self: Group, key: []const u8) []const u8 {
        return json_doc.getString(self.value, key) orelse "";
    }

    fn flag(self: Group, key: []const u8) bool {
        return json_doc.getBool(self.value, key) orelse false;
    }

    fn number(self: Group, key: []const u8) i64 {
        return json_doc.getInt(self.value, key) orelse 0;
    }

    pub fn id(self: Group) []const u8 {
        return self.str("id");
    }

    pub fn name(self: Group) []const u8 {
        return self.str("name");
    }

    pub fn note(self: Group) []const u8 {
        return self.str("note");
    }

    pub fn routing(self: Group) []const u8 {
        return self.str("routing");
    }

    pub fn affinity(self: Group) []const u8 {
        return self.str("affinity");
    }

    pub fn pick(self: Group) []const u8 {
        return self.str("pick");
    }

    pub fn sink(self: Group) bool {
        return self.flag("sink");
    }

    pub fn noSink(self: Group) bool {
        return self.flag("noSink");
    }

    pub fn firstToken(self: Group) i64 {
        return self.number("firstToken");
    }

    pub fn patience(self: Group) i64 {
        return self.number("patience");
    }

    pub fn members(self: Group) []const std.json.Value {
        return json_doc.getArray(self.value, "members") orelse &.{};
    }

    pub fn former(self: Group) []const std.json.Value {
        return json_doc.getArray(self.value, "former") orelse &.{};
    }

    pub fn match(self: Group) []const std.json.Value {
        return json_doc.getArray(self.value, "match") orelse &.{};
    }

    pub fn matched(self: Group) []const std.json.Value {
        return json_doc.getArray(self.value, "matched") orelse &.{};
    }

    pub fn placed(self: Group) []const std.json.Value {
        return json_doc.getArray(self.value, "placed") orelse &.{};
    }

    pub fn offMembers(self: Group) []const std.json.Value {
        return json_doc.getArray(self.value, "off") orelse &.{};
    }

    /// The string items of one of the group's string arrays, in order.
    pub fn stringList(self: Group, allocator: std.mem.Allocator, key: []const u8) ![][]const u8 {
        const items = json_doc.getArray(self.value, key) orelse return allocator.alloc([]const u8, 0);
        return json_doc.stringArray(allocator, items);
    }
};

/// Store is providers.json as it is worked on: the raw document, or
/// nothing when the file is not there yet.
pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    doc: ?json_doc.Doc = null,
    /// The file that was there didn't parse and its `.bak` was read
    /// instead (`read`'s recovery).
    from_bak: bool = false,

    pub fn deinit(self: *Store) void {
        if (self.doc) |*doc| doc.deinit();
        self.allocator.free(self.path);
        self.* = undefined;
    }

    /// Load as an edit does: a file that is there but unreadable is an
    /// error, never an empty catalog to write over.
    pub fn load(
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
    ) !Store {
        var store = Store{
            .allocator = allocator,
            .io = io,
            .path = try allocator.dupe(u8, path),
        };
        errdefer store.deinit();
        store.doc = try readDoc(allocator, io, path, &store.from_bak);
        return store;
    }

    /// Load as the gateway and the model lists do (`load` in Go): a file
    /// that can't be read is taken as an empty catalog, and what lists the
    /// providers to the user says so from `from_bak`/`path`.
    pub fn loadOrEmpty(
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
    ) !Store {
        return load(allocator, io, path) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => Store{
                .allocator = allocator,
                .io = io,
                .path = try allocator.dupe(u8, path),
            },
        };
    }

    pub fn rootConst(self: *const Store) ?*const std.json.Value {
        if (self.doc) |*doc| return doc.rootConst();
        return null;
    }

    /// The document's root object, made as the Go zero `file` when the file
    /// is not there yet.
    pub fn root(self: *Store) !*std.json.Value {
        if (self.doc == null) {
            self.doc = try json_doc.Doc.parse(self.allocator, empty_document);
        }
        if (self.doc) |*doc| return doc.root();
        unreachable;
    }

    pub fn providers(self: *const Store) []const std.json.Value {
        const document = self.rootConst() orelse return &.{};
        return json_doc.getArray(document, "providers") orelse &.{};
    }

    pub fn groups(self: *const Store) []const std.json.Value {
        const document = self.rootConst() orelse return &.{};
        return json_doc.getArray(document, "groups") orelse &.{};
    }

    pub fn searches(self: *const Store) []const std.json.Value {
        const document = self.rootConst() orelse return &.{};
        return json_doc.getArray(document, "searches") orelse &.{};
    }

    pub fn order(self: *const Store, allocator: std.mem.Allocator) ![][]const u8 {
        const document = self.rootConst() orelse return allocator.alloc([]const u8, 0);
        const items = json_doc.getArray(document, "order") orelse return allocator.alloc([]const u8, 0);
        return json_doc.stringArray(allocator, items);
    }

    pub fn groupOrder(self: *const Store, allocator: std.mem.Allocator) ![][]const u8 {
        const document = self.rootConst() orelse return allocator.alloc([]const u8, 0);
        const items = json_doc.getArray(document, "groupOrder") orelse return allocator.alloc([]const u8, 0);
        return json_doc.stringArray(allocator, items);
    }

    pub fn noAutoGroups(self: *const Store) bool {
        const document = self.rootConst() orelse return false;
        return json_doc.getBool(document, "noAutoGroups") orelse false;
    }

    pub fn autoGroupsOfOne(self: *const Store) bool {
        const document = self.rootConst() orelse return false;
        return json_doc.getBool(document, "autoGroupsOfOne") orelse false;
    }

    pub fn providerById(self: *const Store, id: []const u8) ?Provider {
        for (self.providers()) |*value| {
            if (value.* != .object) continue;
            const provider = Provider.init(value);
            if (std.mem.eql(u8, provider.id(), id)) return provider;
        }
        return null;
    }

    pub fn groupById(self: *const Store, id: []const u8) ?Group {
        for (self.groups()) |*value| {
            if (value.* != .object) continue;
            const group = Group.init(value);
            if (std.mem.eql(u8, group.id(), id)) return group;
        }
        return null;
    }

    /// Save as `store` does: the derived match members taken off the
    /// groups, the last good generation kept as `.bak`, and the file
    /// written through a temp file renamed over it. A file that doesn't
    /// parse and is someone's edit is error.Edited and left as it is.
    pub fn save(self: *Store) !void {
        const document = try self.root();
        try stripMatched(document);

        const doc = if (self.doc) |*doc| doc else unreachable;
        const bytes = try doc.toBytes(self.allocator);
        defer self.allocator.free(bytes);

        // store() makes the folder 0755 before anything else.
        if (std.fs.path.dirname(self.path)) |dir| {
            if (dir.len > 0 and !std.mem.eql(u8, dir, ".")) {
                std.Io.Dir.cwd().createDirPath(self.io, dir) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                };
            }
        }

        _ = try fsutil.keepEdited(self.io, self.allocator, self.path, validFile, 0o600);
        try fsutil.writeFileAtomic(self.io, self.allocator, self.path, bytes, 0o600);
    }
};

/// The matching members a group was read with are derived, never stored:
/// they leave `members` and the `matched` field itself (Group.stored).
fn stripMatched(root: *std.json.Value) !void {
    const document_object = switch (root.*) {
        .object => |*object| object,
        else => return,
    };
    const groups = document_object.getPtr("groups") orelse return;
    if (groups.* != .array) return;

    for (groups.array.items) |*group| {
        const group_object = switch (group.*) {
            .object => |*object| object,
            else => continue,
        };
        const matched_value = group_object.get("matched") orelse continue;
        const matched_items = switch (matched_value) {
            .array => |array| array.items,
            else => continue,
        };
        if (matched_items.len == 0) continue;

        if (group_object.getPtr("members")) |members| {
            if (members.* == .array) {
                var index = members.array.items.len;
                while (index > 0) {
                    index -= 1;
                    const item = members.array.items[index];
                    if (item == .string and containsString(matched_items, item.string)) {
                        _ = members.array.orderedRemove(index);
                    }
                }
            }
        }
        _ = group_object.orderedRemove("matched");
    }
}

fn containsString(items: []const std.json.Value, needle: []const u8) bool {
    for (items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, needle)) return true;
    }
    return false;
}

fn readDoc(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    from_bak: *bool,
) !?json_doc.Doc {
    const current = fsutil.readFileAlloc(io, allocator, path, fsutil.default_read_limit) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unreadable,
    };
    defer allocator.free(current);

    if (parseFile(allocator, current)) |doc| {
        return doc;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }

    // A crash leaves a file all zero or cut short; what it held last is the
    // `.bak` (lastgood.Fallback).
    const bak_path = try fsutil.bakPath(allocator, path);
    defer allocator.free(bak_path);
    const bak = fsutil.readFileOptional(io, allocator, bak_path, fsutil.default_read_limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unreadable,
    } orelse return error.Unreadable;
    defer allocator.free(bak);

    if (parseFile(allocator, bak)) |doc| {
        from_bak.* = true;
        return doc;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unreadable,
    }
}

fn parseFile(allocator: std.mem.Allocator, raw: []const u8) !json_doc.Doc {
    var doc = try json_doc.Doc.parse(allocator, json_doc.stripBom(raw));
    errdefer doc.deinit();
    if (!validRoot(doc.rootConst())) return error.InvalidJson;
    return doc;
}

/// validFile is `validProviders`: contents that decode as the catalog.
pub fn validFile(data: []const u8) bool {
    var doc = parseFile(std.heap.page_allocator, data) catch return false;
    doc.deinit();
    return true;
}

fn validRoot(root: *const std.json.Value) bool {
    if (root.* != .object) return false;

    if (!nullOrTag(json_doc.get(root, "providers"), .array)) return false;
    if (!nullOrTag(json_doc.get(root, "groups"), .array)) return false;
    if (!nullOrTag(json_doc.get(root, "searches"), .array)) return false;
    if (!nullOrTag(json_doc.get(root, "pluginLeft"), .array)) return false;
    if (!nullOrTag(json_doc.get(root, "deleted"), .array)) return false;

    if (!nullOrTag(json_doc.get(root, "searchesSet"), .bool)) return false;
    if (!nullOrTag(json_doc.get(root, "quietSearchesDropped"), .bool)) return false;
    if (!nullOrTag(json_doc.get(root, "noAutoGroups"), .bool)) return false;
    if (!nullOrTag(json_doc.get(root, "autoGroupsOfOne"), .bool)) return false;

    if (!nullOrStringArray(json_doc.get(root, "searchesCarried"))) return false;
    if (!nullOrStringArray(json_doc.get(root, "autoGroupSkip"))) return false;
    if (!nullOrStringArray(json_doc.get(root, "order"))) return false;
    if (!nullOrStringArray(json_doc.get(root, "groupOrder"))) return false;

    return nullOrObjects(json_doc.get(root, "providers")) and
        nullOrObjects(json_doc.get(root, "groups")) and
        nullOrObjects(json_doc.get(root, "searches")) and
        nullOrObjects(json_doc.get(root, "pluginLeft")) and
        nullOrObjects(json_doc.get(root, "deleted"));
}

fn nullOrTag(value: ?std.json.Value, tag: std.meta.Tag(std.json.Value)) bool {
    const found = value orelse return true;
    if (found == .null) return true;
    return std.meta.activeTag(found) == tag;
}

fn nullOrStringArray(value: ?std.json.Value) bool {
    const found = value orelse return true;
    const items = switch (found) {
        .null => return true,
        .array => |array| array.items,
        else => return false,
    };
    for (items) |item| {
        if (item != .null and item != .string) return false;
    }
    return true;
}

/// Go's `[]Provider` and friends accept null entries (a null object leaves
/// the zero value).
fn nullOrObjects(value: ?std.json.Value) bool {
    const found = value orelse return true;
    const items = switch (found) {
        .null => return true,
        .array => |array| array.items,
        else => return false,
    };
    for (items) |item| {
        if (item != .null and item != .object) return false;
    }
    return true;
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn tmpPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    const cwd = try std.process.currentPathAlloc(testing.io, allocator);
    defer allocator.free(cwd);
    const root = try std.fs.path.resolveAlloc(allocator, &.{ cwd, ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(root);
    return std.fs.path.join(allocator, &.{ root, name });
}

const sample =
    \\{
    \\  "providers": [
    \\    {
    \\      "id": "opencode-go",
    \\      "name": "OpenCode Go",
    \\      "preset": "opencode-go",
    \\      "key": "sk-test-1",
    \\      "keyName": "main",
    \\      "keys": [
    \\        {"name": "second", "key": "sk-test-2", "off": true, "protocol": "anthropic", "weight": 3, "plan": "pro"}
    \\      ],
    \\      "chat": "https://example.test/v1",
    \\      "responses": "https://example.test/v1",
    \\      "anthropic": "https://example.test",
    \\      "gemini": "https://example.test/v1beta",
    \\      "baseAPI": "chat",
    \\      "fallback": ["other/model"],
    \\      "routing": "smart",
    \\      "sink": true,
    \\      "useFirst": true,
    \\      "affinity": "session",
    \\      "models": ["a", "b"],
    \\      "pickedFrom": ["a"],
    \\      "delisted": ["old"],
    \\      "headers": {"x-custom": "1"},
    \\      "unknownFuture": {"keep": true}
    \\    }
    \\  ],
    \\  "groups": [
    \\    {
    \\      "id": "g",
    \\      "name": "G",
    \\      "members": ["opencode-go/a", "other/x"],
    \\      "match": ["other/*"],
    \\      "matched": ["other/x"],
    \\      "placed": ["other/x"],
    \\      "routing": "manual",
    \\      "sink": true,
    \\      "firstToken": 30,
    \\      "patience": 10,
    \\      "off": ["opencode-go/a"],
    \\      "pick": "opencode-go/a"
    \\    }
    \\  ],
    \\  "order": ["opencode-go"],
    \\  "groupOrder": ["g"],
    \\  "noAutoGroups": true,
    \\  "futureTop": 7
    \\}
    \\
;

fn writeSample(tmp: *std.testing.TmpDir, path: []const u8) !void {
    _ = tmp;
    try fsutil.writeFileAtomic(testing.io, testing.allocator, path, sample, 0o600);
}

test "providers and groups read through the typed views" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);
    try writeSample(&tmp, path);

    var store = try Store.load(testing.allocator, testing.io, path);
    defer store.deinit();

    try testing.expectEqual(@as(usize, 1), store.providers().len);
    const provider = store.providerById("opencode-go").?;
    try testing.expectEqualStrings("OpenCode Go", provider.name());
    try testing.expectEqualStrings("sk-test-1", provider.key());
    try testing.expectEqualStrings("https://example.test/v1beta", provider.gemini());
    try testing.expectEqualStrings("https://example.test", provider.endpoint(.anthropic));
    try testing.expect(provider.sink());
    try testing.expect(provider.useFirst());
    try testing.expectEqualStrings("session", provider.affinity());
    try testing.expectEqual(@as(usize, 1), provider.accounts().len);

    const keys = try provider.keyList(testing.allocator);
    defer testing.allocator.free(keys);
    try testing.expectEqual(@as(usize, 2), keys.len);
    try testing.expectEqualStrings("main", keys[0].name);
    try testing.expectEqualStrings("anthropic", keys[1].protocol);
    try testing.expectEqual(@as(i64, 3), keys[1].weight);
    try testing.expect(keys[1].off);

    const on = try provider.keysOn(testing.allocator);
    defer testing.allocator.free(on);
    try testing.expectEqual(@as(usize, 1), on.len);
    try testing.expectEqualStrings("sk-test-1", on[0].key);

    const fallback = try provider.stringList(testing.allocator, "fallback");
    defer testing.allocator.free(fallback);
    try testing.expectEqual(@as(usize, 1), fallback.len);
    try testing.expectEqualStrings("other/model", fallback[0]);

    const header = provider.headerAt(0).?;
    try testing.expectEqualStrings("x-custom", header.name);
    try testing.expectEqualStrings("1", header.value);

    const group = store.groupById("g").?;
    try testing.expectEqualStrings("G", group.name());
    try testing.expectEqualStrings("manual", group.routing());
    try testing.expectEqual(@as(i64, 30), group.firstToken());
    try testing.expectEqual(@as(usize, 2), group.members().len);
    try testing.expectEqual(@as(usize, 1), group.matched().len);

    const order = try store.order(testing.allocator);
    defer testing.allocator.free(order);
    try testing.expectEqualStrings("opencode-go", order[0]);
    try testing.expect(store.noAutoGroups());
}

test "save is lossless, strips matched, keeps placed, and keeps a .bak" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);
    try writeSample(&tmp, path);

    var store = try Store.load(testing.allocator, testing.io, path);
    defer store.deinit();
    try store.save();

    const bytes = try fsutil.readFileAlloc(testing.io, testing.allocator, path, 1 << 20);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.endsWith(u8, bytes, "\n"));
    try testing.expect(std.mem.containsAtLeast(u8, bytes, 1, "\"unknownFuture\": {"));
    try testing.expect(std.mem.containsAtLeast(u8, bytes, 1, "\"futureTop\": 7"));
    try testing.expect(std.mem.containsAtLeast(u8, bytes, 1, "\"placed\""));

    var reread = try json_doc.Doc.parse(testing.allocator, bytes);
    defer reread.deinit();
    const groups = json_doc.getArray(reread.rootConst(), "groups").?;
    const group = Group.init(&groups[0]);
    try testing.expectEqual(@as(usize, 0), group.matched().len);
    const members = try group.stringList(testing.allocator, "members");
    defer testing.allocator.free(members);
    try testing.expectEqual(@as(usize, 1), members.len);
    try testing.expectEqualStrings("opencode-go/a", members[0]);

    const bak = try fsutil.bakPath(testing.allocator, path);
    defer testing.allocator.free(bak);
    const kept = try fsutil.readFileAlloc(testing.io, testing.allocator, bak, 1 << 20);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(sample, kept);
}

test "a missing file is an empty catalog and saves the Go zero file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);

    var store = try Store.load(testing.allocator, testing.io, path);
    defer store.deinit();
    try testing.expectEqual(@as(usize, 0), store.providers().len);
    try testing.expect(store.providerById("nothing") == null);

    try store.save();
    const bytes = try fsutil.readFileAlloc(testing.io, testing.allocator, path, 1 << 20);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("{\n  \"providers\": null\n}\n", bytes);
}

test "a broken file is read from its .bak and never written over" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);
    const bad = "{\"providers\": [";
    try fsutil.writeFileAtomic(testing.io, testing.allocator, path, bad, 0o600);

    const bak = try fsutil.bakPath(testing.allocator, path);
    defer testing.allocator.free(bak);
    try fsutil.writeFileAtomic(testing.io, testing.allocator, bak, sample, 0o600);

    var store = try Store.load(testing.allocator, testing.io, path);
    defer store.deinit();
    try testing.expect(store.from_bak);
    try testing.expect(store.providerById("opencode-go") != null);

    try testing.expectError(error.Edited, store.save());
    const current = try fsutil.readFileAlloc(testing.io, testing.allocator, path, 1 << 20);
    defer testing.allocator.free(current);
    try testing.expectEqualStrings(bad, current);
}

test "a zeroed file is recovered and then kept aside before the write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);
    const zeroed: [64]u8 = @splat(0);
    try fsutil.writeFileAtomic(testing.io, testing.allocator, path, &zeroed, 0o600);

    const bak = try fsutil.bakPath(testing.allocator, path);
    defer testing.allocator.free(bak);
    try fsutil.writeFileAtomic(testing.io, testing.allocator, bak, sample, 0o600);

    var store = try Store.load(testing.allocator, testing.io, path);
    defer store.deinit();
    try testing.expect(store.from_bak);
    try store.save();

    const bytes = try fsutil.readFileAlloc(testing.io, testing.allocator, path, 1 << 20);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.containsAtLeast(u8, bytes, 1, "opencode-go"));

    var kept_aside = false;
    var iterable = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer iterable.close(testing.io);
    var it = iterable.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "providers.json.bad-")) kept_aside = true;
    }
    try testing.expect(kept_aside);
}

test "a file that is there but unreadable is an error, not an empty catalog" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);
    try fsutil.writeFileAtomic(testing.io, testing.allocator, path, "not json", 0o600);

    try testing.expectError(error.Unreadable, Store.load(testing.allocator, testing.io, path));

    // the gateway's read takes it as empty and keeps going
    var loose = try Store.loadOrEmpty(testing.allocator, testing.io, path);
    defer loose.deinit();
    try testing.expectEqual(@as(usize, 0), loose.providers().len);
}

test "keysOn lists the first key, skips off and the first key listed again" {
    const document =
        \\{"providers": [{
        \\  "id": "p",
        \\  "key": "k1",
        \\  "keys": [
        \\    {"key": "k1"},
        \\    {"key": "k2"},
        \\    {"key": "k3", "off": true},
        \\    {"key": ""}
        \\  ]
        \\}]}
    ;
    var doc = try json_doc.Doc.parse(testing.allocator, document);
    defer doc.deinit();
    const providers = json_doc.getArray(doc.rootConst(), "providers").?;
    const provider = Provider.init(&providers[0]);

    const on = try provider.keysOn(testing.allocator);
    defer testing.allocator.free(on);
    try testing.expectEqual(@as(usize, 2), on.len);
    try testing.expectEqualStrings("k1", on[0].key);
    try testing.expectEqualStrings("k2", on[1].key);
}

test "a provider with no key has no keys on" {
    const document =
        \\{"providers": [{"id": "p", "keys": [{"key": "k2"}]}]}
    ;
    var doc = try json_doc.Doc.parse(testing.allocator, document);
    defer doc.deinit();
    const providers = json_doc.getArray(doc.rootConst(), "providers").?;
    const provider = Provider.init(&providers[0]);
    const on = try provider.keysOn(testing.allocator);
    defer testing.allocator.free(on);
    try testing.expectEqual(@as(usize, 0), on.len);

    // KeyList still lists the saved account.
    const all = try provider.keyList(testing.allocator);
    defer testing.allocator.free(all);
    try testing.expectEqual(@as(usize, 1), all.len);
}

test "validFile has Go's top-level shape" {
    try testing.expect(validFile("{}"));
    try testing.expect(validFile("{\"providers\": null}"));
    try testing.expect(validFile("{\"providers\": [{\"id\": \"p\"}], \"unknown\": 1}"));
    try testing.expect(!validFile("[]"));
    try testing.expect(!validFile("{\"providers\": 5}"));
    try testing.expect(!validFile("{\"groups\": \"x\"}"));
    try testing.expect(!validFile("{\"order\": [1]}"));
    try testing.expect(!validFile(""));
    try testing.expect(!validFile("{\"providers\": ["));
}

test "a second save keeps the first save as the .bak" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);
    try writeSample(&tmp, path);

    var store = try Store.load(testing.allocator, testing.io, path);
    defer store.deinit();
    try store.save();

    const bak = try fsutil.bakPath(testing.allocator, path);
    defer testing.allocator.free(bak);
    const kept = try fsutil.readFileAlloc(testing.io, testing.allocator, bak, 1 << 20);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(sample, kept);

    // Keep writes the file there now as the .bak before every save, as
    // lastgood.Keep does; the second save's own bytes are unchanged.
    const first_save = try fsutil.readFileAlloc(testing.io, testing.allocator, path, 1 << 20);
    defer testing.allocator.free(first_save);
    try store.save();
    const second_bak = try fsutil.readFileAlloc(testing.io, testing.allocator, bak, 1 << 20);
    defer testing.allocator.free(second_bak);
    try testing.expectEqualStrings(first_save, second_bak);
}
