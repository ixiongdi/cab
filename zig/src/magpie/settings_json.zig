//! `settings.json`: Magpie's user settings — the gateway-relevant fields
//! read through typed views, and the whole document written back
//! losslessly, as the port of `internal/settings`.
//!
//! The Go original decodes the file into its `Settings` struct, whose
//! fields this port mostly doesn't use yet; a round trip through a partial
//! struct would drop them. Here the document is the source of truth
//! (`json_doc`), exactly as `providers_json` does it.
//!
//! Reading follows `settings.parse`/`loadChecked`: a missing file is the
//! defaults (the Go zero `Settings`); a UTF-8 BOM is stripped; a file that
//! doesn't parse is read from its last good generation
//! (`settings.json.bak`) when that parses; a file that is there, doesn't
//! parse and has no good generation is `error.Unreadable`, never defaults
//! to write over — with one deliberate difference from `providers.json`:
//! an empty (or BOM-only) file is "no settings" and not an error, the case
//! `Save` writes over (`LoadChecked`). A JSON `null` root reads as the
//! defaults too, as Go's decoder leaves the struct zero for it.
//!
//! Writing follows `saveOwn`: the gateway fields are validated first
//! (`CheckPort`), the last good generation is kept as `.bak`, a hand edit
//! that doesn't parse is refused (`error.Edited`), and a file left empty or
//! all zero by a crash is copied aside as `.bad-<time>` before the atomic
//! 0600 write. Two known differences, recorded in `parity/matrix.md`:
//! Go's save also runs `normal()` and writes its UI defaults (theme,
//! language, tray, currency, ...) into the file, and preserves recording
//! consent; this port writes the document as it was read. Validation
//! checks the gateway fields' types at the top level, so a field this port
//! doesn't read with a wrong type is accepted where Go's decode falls back
//! to the `.bak`.

const std = @import("std");
const json_doc = @import("json_doc.zig");
const fsutil = @import("fsutil.zig");

pub const file_name = "settings.json";

/// DefaultPort: the gateway's port unless settings.json or `MAGPIE_ADDR`
/// say another.
pub const default_port: i64 = 3425;

/// What a file that was never written holds: every field of the Go zero
/// `Settings` has `omitempty`, so it encodes as `{}`.
const empty_document = "{}";

pub const StringEntry = struct {
    key: []const u8,
    value: []const u8,
};

pub const IntEntry = struct {
    key: []const u8,
    value: i64,
};

fn valueInt(value: std.json.Value) ?i64 {
    return switch (value) {
        .integer => |number| number,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}

/// A per-model string setting (`modelNames`, `modelIDs`, `modelSameAs`,
/// `modelWires`, `modelAPIs`), keyed "<provider id>/<model id>". The view
/// borrows from the settings document.
pub const StringMap = struct {
    value: ?std.json.Value = null,

    pub fn count(self: StringMap) usize {
        const found = self.value orelse return 0;
        return switch (found) {
            .object => |object| object.count(),
            else => 0,
        };
    }

    pub fn at(self: StringMap, index: usize) ?StringEntry {
        const found = self.value orelse return null;
        const object = switch (found) {
            .object => |object| object,
            else => return null,
        };
        if (index >= object.count()) return null;
        const text = switch (object.values()[index]) {
            .string => |text| text,
            else => return null,
        };
        return .{ .key = object.keys()[index], .value = text };
    }

    pub fn get(self: StringMap, key: []const u8) ?[]const u8 {
        const found = self.value orelse return null;
        const object = switch (found) {
            .object => |object| object,
            else => return null,
        };
        const value = object.get(key) orelse return null;
        return switch (value) {
            .string => |text| text,
            else => null,
        };
    }
};

/// A per-model integer setting (`modelCompacts`, `modelOutputs`).
pub const IntMap = struct {
    value: ?std.json.Value = null,

    pub fn count(self: IntMap) usize {
        const found = self.value orelse return 0;
        return switch (found) {
            .object => |object| object.count(),
            else => 0,
        };
    }

    pub fn at(self: IntMap, index: usize) ?IntEntry {
        const found = self.value orelse return null;
        const object = switch (found) {
            .object => |object| object,
            else => return null,
        };
        if (index >= object.count()) return null;
        const number = valueInt(object.values()[index]) orelse return null;
        return .{ .key = object.keys()[index], .value = number };
    }

    pub fn get(self: IntMap, key: []const u8) ?i64 {
        const found = self.value orelse return null;
        const object = switch (found) {
            .object => |object| object,
            else => return null,
        };
        const value = object.get(key) orelse return null;
        return valueInt(value);
    }
};

/// Settings is a typed view of the root object, borrowing from the
/// document. A null `value` is a missing or empty file: the defaults.
pub const Settings = struct {
    value: ?*const std.json.Value = null,

    pub fn init(value: *const std.json.Value) Settings {
        return .{ .value = value };
    }

    fn str(self: Settings, key: []const u8) []const u8 {
        const document = self.value orelse return "";
        return json_doc.getString(document, key) orelse "";
    }

    fn flag(self: Settings, key: []const u8) bool {
        const document = self.value orelse return false;
        return json_doc.getBool(document, key) orelse false;
    }

    fn number(self: Settings, key: []const u8) i64 {
        const document = self.value orelse return 0;
        return json_doc.getInt(document, key) orelse 0;
    }

    fn strings(self: Settings, allocator: std.mem.Allocator, key: []const u8) ![][]const u8 {
        const document = self.value orelse return allocator.alloc([]const u8, 0);
        const items = json_doc.getArray(document, key) orelse return allocator.alloc([]const u8, 0);
        return json_doc.stringArray(allocator, items);
    }

    fn mapValue(self: Settings, key: []const u8) ?std.json.Value {
        const document = self.value orelse return null;
        const found = json_doc.get(document, key) orelse return null;
        if (found != .object) return null;
        return found;
    }

    /// The gateway's own name, as the GUI shows it.
    pub fn name(self: Settings) []const u8 {
        return self.str("name");
    }

    /// `port`: 0 when unset (and therefore `DefaultPort`).
    pub fn port(self: Settings) i64 {
        return self.number("port");
    }

    /// `lan`: the gateway serves the network, not only this machine.
    pub fn lan(self: Settings) bool {
        return self.flag("lan");
    }

    /// `lanKey`: the shared key of a LAN gateway.
    pub fn lanKey(self: Settings) []const u8 {
        return self.str("lanKey");
    }

    /// `lanKeyId`: which key `lanKey` is, as the GUI names it.
    pub fn lanKeyId(self: Settings) []const u8 {
        return self.str("lanKeyId");
    }

    /// `corsOrigins`: the browser origins allowed to call the gateway.
    pub fn corsOrigins(self: Settings, allocator: std.mem.Allocator) ![][]const u8 {
        return self.strings(allocator, "corsOrigins");
    }

    /// `allowIPs`: client addresses the gateway answers on the network.
    pub fn allowIPs(self: Settings, allocator: std.mem.Allocator) ![][]const u8 {
        return self.strings(allocator, "allowIPs");
    }

    /// `groupSink`: a routing group's default sink.
    pub fn groupSink(self: Settings) bool {
        return self.flag("groupSink");
    }

    /// `groupFirstToken`: a group's default first-token wait, in seconds.
    pub fn groupFirstToken(self: Settings) i64 {
        return self.number("groupFirstToken");
    }

    /// `groupPatience`: a group's default patience, in seconds.
    pub fn groupPatience(self: Settings) i64 {
        return self.number("groupPatience");
    }

    /// `requestArchiveLocal`: keep request bodies in `request-archive/`
    /// here (the local archive; S3 sync is a different switch).
    pub fn requestArchiveLocal(self: Settings) bool {
        return self.flag("requestArchiveLocal");
    }

    /// `requestArchiveLocalMB`: the local archive's cap in MiB, 1024 when
    /// unset or not positive.
    pub fn requestArchiveLocalMB(self: Settings) i64 {
        return self.number("requestArchiveLocalMB");
    }

    /// `bareModelIDs`: `/v1/models` lists each model by its bare id as well.
    pub fn bareModelIDs(self: Settings) bool {
        return self.flag("bareModelIDs");
    }

    /// `bareModelIDsOnly`: the bare ids stand in place of the
    /// `provider/model` ones.
    pub fn bareModelIDsOnly(self: Settings) bool {
        return self.flag("bareModelIDsOnly");
    }

    /// `fullContext`: agents are told each model's whole window, over
    /// `compactAt`.
    pub fn fullContext(self: Settings) bool {
        return self.flag("fullContext");
    }

    /// `compactAt`: the window agents compact a conversation at, unless a
    /// model's own `modelCompacts` entry says another.
    pub fn compactAt(self: Settings) i64 {
        return self.number("compactAt");
    }

    /// `modelNames`: the names the user gave models.
    pub fn modelNames(self: Settings) StringMap {
        return .{ .value = self.mapValue("modelNames") };
    }

    /// `modelEfforts` is `map[string][]string`; its lists are read through
    /// the document when a caller needs them.
    pub fn modelIDs(self: Settings) StringMap {
        return .{ .value = self.mapValue("modelIDs") };
    }

    /// `modelSameAs`: the model another vendor sells under another name
    /// that a model is.
    pub fn modelSameAs(self: Settings) StringMap {
        return .{ .value = self.mapValue("modelSameAs") };
    }

    /// `modelWires`: the name to send a vendor for a model.
    pub fn modelWires(self: Settings) StringMap {
        return .{ .value = self.mapValue("modelWires") };
    }

    /// `modelAPIs`: the one API a model is asked on at its provider.
    pub fn modelAPIs(self: Settings) StringMap {
        return .{ .value = self.mapValue("modelAPIs") };
    }

    /// `modelCompacts`: where Codex and Claude Code compact a model.
    pub fn modelCompacts(self: Settings) IntMap {
        return .{ .value = self.mapValue("modelCompacts") };
    }

    /// `modelOutputs`: the most a reply of a model may hold.
    pub fn modelOutputs(self: Settings) IntMap {
        return .{ .value = self.mapValue("modelOutputs") };
    }

    /// `gatewayKeepDays`: how long the gateway's conversations are kept.
    pub fn gatewayKeepDays(self: Settings) i64 {
        return self.number("gatewayKeepDays");
    }

    /// `gatewayKeepMB`: the most space those conversations may take.
    pub fn gatewayKeepMB(self: Settings) i64 {
        return self.number("gatewayKeepMB");
    }

    /// SavedAddr: where this settings' gateway listens, `127.0.0.1:<port>`,
    /// with `undefined`/out-of-range ports falling back to DefaultPort.
    pub fn savedAddr(self: Settings, allocator: std.mem.Allocator) ![]u8 {
        var port_number = self.port();
        if (port_number == 0 or !checkPort(port_number)) port_number = default_port;
        return std.fmt.allocPrint(allocator, "127.0.0.1:{d}", .{port_number});
    }

    /// GatewayAddr: `MAGPIE_ADDR` when it is set and not empty, else
    /// SavedAddr. The caller passes the environment's value.
    pub fn gatewayAddr(
        self: Settings,
        magpie_addr: ?[]const u8,
        allocator: std.mem.Allocator,
    ) ![]u8 {
        if (magpie_addr) |addr| {
            if (addr.len > 0) return allocator.dupe(u8, addr);
        }
        return self.savedAddr(allocator);
    }
};

/// CheckPort: a port from 1024 to 65535, or 0 for the default (below 1024
/// a system wants an administrator to listen on it).
pub fn checkPort(port_number: i64) bool {
    return port_number == 0 or (port_number >= 1024 and port_number <= 65535);
}

/// Store is settings.json as it is worked on: the raw document, or nothing
/// when the file is not there, is empty, or holds `null`.
pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    doc: ?json_doc.Doc = null,
    /// The file that was there didn't parse and its `.bak` was read
    /// instead (`parse`'s last-good fallback).
    from_bak: bool = false,

    pub fn deinit(self: *Store) void {
        if (self.doc) |*doc| doc.deinit();
        self.allocator.free(self.path);
        self.* = undefined;
    }

    /// Load as `Edit`/`LoadChecked` do: a file that is there but unreadable
    /// is an error, never the defaults to write over.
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

    /// Load as `Load` does: a file that can't be read is the defaults.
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

    /// The document's root object, made as the Go zero `Settings` when the
    /// file is not there yet.
    pub fn root(self: *Store) !*std.json.Value {
        if (self.doc == null) {
            self.doc = try json_doc.Doc.parse(self.allocator, empty_document);
        }
        if (self.doc) |*doc| return doc.root();
        unreachable;
    }

    pub fn settings(self: *const Store) Settings {
        return .{ .value = self.rootConst() };
    }

    /// Save as `saveOwn` does: the gateway fields validated first, the last
    /// good generation kept as `.bak`, and the file written through a temp
    /// file renamed over it. A file that doesn't parse and is someone's
    /// edit is error.Edited and left as it is.
    pub fn save(self: *Store) !void {
        const document = try self.root();
        if (!validRoot(document)) return error.InvalidSettings;
        if (!checkPort(Settings.init(document).port())) return error.InvalidPort;

        const doc = if (self.doc) |*doc| doc else unreachable;
        const bytes = try doc.toBytes(self.allocator);
        defer self.allocator.free(bytes);

        _ = try fsutil.keepEdited(self.io, self.allocator, self.path, validFile, 0o600);
        try fsutil.writeFileAtomic(self.io, self.allocator, self.path, bytes, 0o600);
    }
};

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

    if (docOrDefaults(allocator, current)) |doc| {
        return doc;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }

    // lastgood.Fallback: a crash leaves a file all zero or cut short, and
    // what it held last is the `.bak`.
    const bak_path = try fsutil.bakPath(allocator, path);
    defer allocator.free(bak_path);
    const bak = fsutil.readFileOptional(io, allocator, bak_path, fsutil.default_read_limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (bak) |data| {
        defer allocator.free(data);
        if (docOrDefaults(allocator, data)) |doc| {
            from_bak.* = true;
            return doc;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }

    // Unlike providers.json, an empty or BOM-only file is "no settings" and
    // not an unreadable one: the case Save writes over (settings.LoadChecked).
    if (std.mem.trim(u8, json_doc.stripBom(current), &std.ascii.whitespace).len == 0) return null;
    return error.Unreadable;
}

/// parse a file's contents; a JSON `null` root is the defaults (`null`),
/// as Go's decoder leaves the Settings zero for it.
fn docOrDefaults(allocator: std.mem.Allocator, raw: []const u8) !?json_doc.Doc {
    var doc = try parseFile(allocator, raw);
    if (doc.rootConst().* == .null) {
        doc.deinit();
        return null;
    }
    return doc;
}

fn parseFile(allocator: std.mem.Allocator, raw: []const u8) !json_doc.Doc {
    var doc = try json_doc.Doc.parse(allocator, json_doc.stripBom(raw));
    errdefer doc.deinit();
    if (!validRoot(doc.rootConst())) return error.InvalidJson;
    return doc;
}

/// validFile is `validSettings`: contents that decode as the settings this
/// port reads. The types of fields outside the gateway subset are not
/// checked (a known difference from Go's whole-struct decode).
pub fn validFile(data: []const u8) bool {
    var doc = parseFile(std.heap.page_allocator, data) catch return false;
    doc.deinit();
    return true;
}

fn validRoot(root: *const std.json.Value) bool {
    // Go's decoder leaves a struct untouched for a JSON null root and
    // reports no error.
    if (root.* == .null) return true;
    if (root.* != .object) return false;

    if (!nullOrInt(json_doc.get(root, "port"))) return false;
    if (!nullOrBool(json_doc.get(root, "lan"))) return false;
    if (!nullOrString(json_doc.get(root, "lanKey"))) return false;
    if (!nullOrString(json_doc.get(root, "lanKeyId"))) return false;
    if (!nullOrStrings(json_doc.get(root, "corsOrigins"))) return false;
    if (!nullOrStrings(json_doc.get(root, "allowIPs"))) return false;

    if (!nullOrBool(json_doc.get(root, "groupSink"))) return false;
    if (!nullOrInt(json_doc.get(root, "groupFirstToken"))) return false;
    if (!nullOrInt(json_doc.get(root, "groupPatience"))) return false;

    if (!nullOrBool(json_doc.get(root, "bareModelIDs"))) return false;
    if (!nullOrBool(json_doc.get(root, "bareModelIDsOnly"))) return false;
    if (!nullOrBool(json_doc.get(root, "fullContext"))) return false;
    if (!nullOrInt(json_doc.get(root, "compactAt"))) return false;

    if (!nullOrStringMap(json_doc.get(root, "modelNames"))) return false;
    if (!nullOrStringMap(json_doc.get(root, "modelIDs"))) return false;
    if (!nullOrStringMap(json_doc.get(root, "modelSameAs"))) return false;
    if (!nullOrStringMap(json_doc.get(root, "modelWires"))) return false;
    if (!nullOrStringMap(json_doc.get(root, "modelAPIs"))) return false;
    if (!nullOrIntMap(json_doc.get(root, "modelCompacts"))) return false;
    if (!nullOrIntMap(json_doc.get(root, "modelOutputs"))) return false;

    if (!nullOrInt(json_doc.get(root, "gatewayKeepDays"))) return false;
    if (!nullOrInt(json_doc.get(root, "gatewayKeepMB"))) return false;

    return true;
}

/// Go's decoder accepts null anywhere a value could be: it leaves the field
/// at its zero value.
fn nullOrBool(value: ?std.json.Value) bool {
    const found = value orelse return true;
    return switch (found) {
        .null, .bool => true,
        else => false,
    };
}

fn nullOrString(value: ?std.json.Value) bool {
    const found = value orelse return true;
    return switch (found) {
        .null, .string => true,
        else => false,
    };
}

fn nullOrInt(value: ?std.json.Value) bool {
    const found = value orelse return true;
    return switch (found) {
        .null, .integer => true,
        .number_string => |text| if (std.fmt.parseInt(i64, text, 10)) |_| true else |_| false,
        else => false,
    };
}

fn nullOrStrings(value: ?std.json.Value) bool {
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

fn nullOrStringMap(value: ?std.json.Value) bool {
    const found = value orelse return true;
    const object = switch (found) {
        .null => return true,
        .object => |object| object,
        else => return false,
    };
    for (object.values()) |item| {
        if (item != .null and item != .string) return false;
    }
    return true;
}

fn nullOrIntMap(value: ?std.json.Value) bool {
    const found = value orelse return true;
    const object = switch (found) {
        .null => return true,
        .object => |object| object,
        else => return false,
    };
    for (object.values()) |item| {
        if (item == .null) continue;
        if (valueInt(item) == null) return false;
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
    \\  "port": 4123,
    \\  "lan": true,
    \\  "lanKey": "sk-lan-secret",
    \\  "lanKeyId": "lan-1",
    \\  "corsOrigins": ["https://a.test", "https://b.test"],
    \\  "allowIPs": ["10.0.0.0/8"],
    \\  "groupSink": true,
    \\  "groupFirstToken": 25,
    \\  "groupPatience": 8,
    \\  "bareModelIDs": true,
    \\  "bareModelIDsOnly": false,
    \\  "fullContext": true,
    \\  "compactAt": 180000,
    \\  "gatewayKeepDays": 14,
    \\  "gatewayKeepMB": 200,
    \\  "modelNames": {"p/m": "M"},
    \\  "modelIDs": {"p/m": "vendor-m"},
    \\  "modelSameAs": {"p/m": "openai/m"},
    \\  "modelCompacts": {"p/m": 120000},
    \\  "modelWires": {"p/m": "vendor/m-1"},
    \\  "modelAPIs": {"p/m": "anthropic"},
    \\  "modelOutputs": {"p/m": 8192},
    \\  "unknownFuture": {"keep": true}
    \\}
    \\
;

fn writeSample(path: []const u8) !void {
    try fsutil.writeFileAtomic(testing.io, testing.allocator, path, sample, 0o600);
}

fn readAll(path: []const u8) ![]u8 {
    return fsutil.readFileAlloc(testing.io, testing.allocator, path, 1 << 20);
}

test "settings are read through the typed views" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);
    try writeSample(path);

    var store = try Store.load(testing.allocator, testing.io, path);
    defer store.deinit();
    try testing.expect(!store.from_bak);
    const settings = store.settings();

    try testing.expectEqual(@as(i64, 4123), settings.port());
    try testing.expect(settings.lan());
    try testing.expectEqualStrings("sk-lan-secret", settings.lanKey());
    try testing.expectEqualStrings("lan-1", settings.lanKeyId());

    const origins = try settings.corsOrigins(testing.allocator);
    defer testing.allocator.free(origins);
    try testing.expectEqual(@as(usize, 2), origins.len);
    try testing.expectEqualStrings("https://b.test", origins[1]);

    const allowed = try settings.allowIPs(testing.allocator);
    defer testing.allocator.free(allowed);
    try testing.expectEqual(@as(usize, 1), allowed.len);
    try testing.expectEqualStrings("10.0.0.0/8", allowed[0]);

    try testing.expect(settings.groupSink());
    try testing.expectEqual(@as(i64, 25), settings.groupFirstToken());
    try testing.expectEqual(@as(i64, 8), settings.groupPatience());
    try testing.expect(settings.bareModelIDs());
    try testing.expect(!settings.bareModelIDsOnly());
    try testing.expect(settings.fullContext());
    try testing.expectEqual(@as(i64, 180000), settings.compactAt());

    try testing.expectEqualStrings("M", settings.modelNames().get("p/m").?);
    try testing.expectEqualStrings("vendor-m", settings.modelIDs().get("p/m").?);
    try testing.expectEqualStrings("openai/m", settings.modelSameAs().get("p/m").?);
    try testing.expectEqualStrings("vendor/m-1", settings.modelWires().get("p/m").?);
    try testing.expectEqualStrings("anthropic", settings.modelAPIs().get("p/m").?);
    try testing.expectEqual(@as(i64, 120000), settings.modelCompacts().get("p/m").?);
    try testing.expectEqual(@as(i64, 8192), settings.modelOutputs().get("p/m").?);

    try testing.expectEqual(@as(usize, 1), settings.modelNames().count());
    try testing.expectEqualStrings("p/m", settings.modelNames().at(0).?.key);
    try testing.expectEqualStrings("M", settings.modelNames().at(0).?.value);
    try testing.expect(settings.modelNames().get("q/n") == null);

    try testing.expectEqual(@as(i64, 14), settings.gatewayKeepDays());
    try testing.expectEqual(@as(i64, 200), settings.gatewayKeepMB());
}

test "the gateway address is MAGPIE_ADDR, then port, then 3425" {
    var doc = try json_doc.Doc.parse(testing.allocator, "{\"port\": 4123}");
    defer doc.deinit();
    const settings = Settings.init(doc.root());

    const saved = try settings.savedAddr(testing.allocator);
    defer testing.allocator.free(saved);
    try testing.expectEqualStrings("127.0.0.1:4123", saved);

    const from_env = try settings.gatewayAddr("127.0.0.1:9", testing.allocator);
    defer testing.allocator.free(from_env);
    try testing.expectEqualStrings("127.0.0.1:9", from_env);

    const empty_env = try settings.gatewayAddr("", testing.allocator);
    defer testing.allocator.free(empty_env);
    try testing.expectEqualStrings("127.0.0.1:4123", empty_env);

    try testing.expect(checkPort(0));
    try testing.expect(checkPort(1024));
    try testing.expect(checkPort(65535));
    try testing.expect(!checkPort(-1));
    try testing.expect(!checkPort(80));
    try testing.expect(!checkPort(70000));

    // An unset or out-of-range port falls back to DefaultPort.
    for ([_][]const u8{ "{}", "{\"port\": 0}", "{\"port\": 80}", "{\"port\": 70000}" }) |text| {
        var other = try json_doc.Doc.parse(testing.allocator, text);
        defer other.deinit();
        const default_addr = try Settings.init(other.root()).savedAddr(testing.allocator);
        defer testing.allocator.free(default_addr);
        try testing.expectEqualStrings("127.0.0.1:3425", default_addr);
    }

    // A missing file's defaults are the same address.
    const defaults_addr = try (Settings{}).savedAddr(testing.allocator);
    defer testing.allocator.free(defaults_addr);
    try testing.expectEqualStrings("127.0.0.1:3425", defaults_addr);
}

test "save is lossless and keeps the last good generation as .bak" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);
    try writeSample(path);

    var store = try Store.load(testing.allocator, testing.io, path);
    defer store.deinit();
    try store.save();

    const bytes = try readAll(path);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.endsWith(u8, bytes, "\n"));
    try testing.expect(std.mem.containsAtLeast(u8, bytes, 1, "\"unknownFuture\": {"));
    try testing.expect(std.mem.containsAtLeast(u8, bytes, 1, "\"port\": 4123"));
    try testing.expect(std.mem.containsAtLeast(u8, bytes, 1, "\"modelIDs\": {"));

    const bak = try fsutil.bakPath(testing.allocator, path);
    defer testing.allocator.free(bak);
    const kept = try readAll(bak);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(sample, kept);
}

test "a missing file reads as defaults and saves an empty document" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);

    var store = try Store.load(testing.allocator, testing.io, path);
    defer store.deinit();
    const settings = store.settings();
    try testing.expectEqual(@as(i64, 0), settings.port());
    try testing.expect(!settings.lan());
    try testing.expectEqualStrings("", settings.lanKey());
    try testing.expectEqual(@as(usize, 0), settings.modelNames().count());

    // Go's saveOwn also normalizes UI defaults into the file; this port
    // writes the document as it was read (see MIGRATION.md).
    try store.save();
    const bytes = try readAll(path);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("{}\n", bytes);
}

test "a broken file is read from its .bak and never written over" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);
    const bad = "{\"port\":";
    try fsutil.writeFileAtomic(testing.io, testing.allocator, path, bad, 0o600);

    const bak = try fsutil.bakPath(testing.allocator, path);
    defer testing.allocator.free(bak);
    try fsutil.writeFileAtomic(testing.io, testing.allocator, bak, sample, 0o600);

    var store = try Store.load(testing.allocator, testing.io, path);
    defer store.deinit();
    try testing.expect(store.from_bak);
    try testing.expectEqual(@as(i64, 4123), store.settings().port());

    try testing.expectError(error.Edited, store.save());
    const current = try readAll(path);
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

    const bytes = try readAll(path);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.containsAtLeast(u8, bytes, 1, "\"port\": 4123"));

    var kept_aside = false;
    var iterable = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer iterable.close(testing.io);
    var it = iterable.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "settings.json.bad-")) kept_aside = true;
    }
    try testing.expect(kept_aside);
}

test "an empty or BOM-only file is no settings, not an unreadable one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);
    try fsutil.writeFileAtomic(testing.io, testing.allocator, path, "", 0o600);

    var store = try Store.load(testing.allocator, testing.io, path);
    defer store.deinit();
    try testing.expect(!store.from_bak);
    try testing.expectEqual(@as(i64, 0), store.settings().port());
    try store.save();

    const bytes = try readAll(path);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("{}\n", bytes);

    // An editor's byte-order mark alone is no settings either.
    try fsutil.writeFileAtomic(testing.io, testing.allocator, path, "\xEF\xBB\xBF", 0o600);
    var bom_store = try Store.load(testing.allocator, testing.io, path);
    defer bom_store.deinit();
    try testing.expect(!bom_store.from_bak);
    try testing.expectEqual(@as(i64, 0), bom_store.settings().port());

    // A JSON null root is the defaults, as Go decodes it.
    try fsutil.writeFileAtomic(testing.io, testing.allocator, path, "null", 0o600);
    var null_store = try Store.load(testing.allocator, testing.io, path);
    defer null_store.deinit();
    try testing.expectEqual(@as(i64, 0), null_store.settings().port());
}

test "a file that is there but unreadable is an error, not defaults" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);
    try fsutil.writeFileAtomic(testing.io, testing.allocator, path, "not json", 0o600);

    try testing.expectError(error.Unreadable, Store.load(testing.allocator, testing.io, path));

    var loose = try Store.loadOrEmpty(testing.allocator, testing.io, path);
    defer loose.deinit();
    try testing.expectEqual(@as(i64, 0), loose.settings().port());
}

test "validFile has Go's settings shape for the gateway fields" {
    try testing.expect(validFile("{}"));
    try testing.expect(validFile("null"));
    try testing.expect(validFile("{\"port\": 80, \"unknown\": 1}"));
    try testing.expect(validFile("{\"lan\": true, \"corsOrigins\": [\"a\", null]}"));
    try testing.expect(validFile("{\"modelIDs\": {\"p/m\": \"wire\", \"q/n\": null}}"));
    try testing.expect(validFile("{\"modelCompacts\": {\"p/m\": 120000}}"));
    try testing.expect(!validFile("[]"));
    try testing.expect(!validFile("{\"port\": \"4123\"}"));
    try testing.expect(!validFile("{\"port\": 3.5}"));
    try testing.expect(!validFile("{\"lan\": 1}"));
    try testing.expect(!validFile("{\"corsOrigins\": [1]}"));
    try testing.expect(!validFile("{\"modelNames\": {\"p/m\": 1}}"));
    try testing.expect(!validFile("{\"modelCompacts\": {\"p/m\": \"x\"}}"));
    try testing.expect(!validFile(""));
    try testing.expect(!validFile("{\"port\":"));
}

test "save refuses a port CheckPort rejects and leaves the file unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(testing.allocator, &tmp, file_name);
    defer testing.allocator.free(path);
    const bad = "{\"port\": 80, \"unknown\": 1}";
    try fsutil.writeFileAtomic(testing.io, testing.allocator, path, bad, 0o600);

    var store = try Store.load(testing.allocator, testing.io, path);
    defer store.deinit();
    try testing.expectEqual(@as(i64, 80), store.settings().port());

    // validSettings accepts the file; saveOwn's CheckPort refuses the save.
    try testing.expectError(error.InvalidPort, store.save());
    const after = try readAll(path);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(bad, after);

    // Validation comes before the file is kept, so no .bak was made.
    const bak = try fsutil.bakPath(testing.allocator, path);
    defer testing.allocator.free(bak);
    try testing.expectError(
        error.FileNotFound,
        fsutil.readFileAlloc(testing.io, testing.allocator, bak, 1024),
    );
}
