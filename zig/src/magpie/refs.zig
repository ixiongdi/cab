//! Model and group references: the spellings Magpie keeps and the ones
//! agents send, as the port of `internal/provider/{autoref,bare}.go`,
//! `group.go`'s `GroupPrefix`/`GroupIDOf`, `groupeffort.go`'s member
//! efforts, `groupaccount.go`'s account mark, `provider.go`'s `Slug` and
//! `internal/catalog/samemodel.go`.
//!
//! These are the pure string rules the gateway, the group editor and the
//! router share. A group magpie found is `group/auto-<slug>` inside magpie
//! and `auto/<model>` for agents (`canonicalRef`), a member may be fixed at
//! a reasoning effort after its last `:` (`memberEffort`), and the
//! spellings vendors give one model merge under `sameModel`.
//!
//! What needs the saved providers or the catalog is not here yet: `GroupFor`
//! (the saved groups by id, slug or name), `Resolve` (`provider/model`,
//! bare ids, the first provider that serves one) and `PublicRef`/`spelledIn`
//! (the names `/v1/models` and the usage log show, from the catalog). Those
//! arrive with the routing engine (M2) and the catalog (M4); the helpers
//! below are what they are built on.
//!
//! Known differences, recorded in `parity/matrix.md`:
//! - Case folding and trimming are ASCII: Go's `strings.ToLower` and
//!   `strings.TrimSpace` fold and trim the whole Unicode set, this port
//!   only ASCII. Model ids are ASCII in practice; a non-ASCII one can slug
//!   or trim differently.
//! - `singleDashes` leaves `\v` alone, as Go's `\s` doesn't match it: a
//!   vertical tab stays in the id on both sides.
//!
//! Accounts (`member#account`) are parsed and carried, not used for routing
//! yet: a caller that meets one must refuse it explicitly (M2) rather than
//! route it to every account.

const std = @import("std");

/// AutoPrefix starts the id agents are given for a group magpie found:
/// "auto/<model>", the model's own id as a vendor spells it.
pub const auto_prefix = "auto/";

/// GroupPrefix starts the id magpie keeps a group by: "group/<id>".
pub const group_prefix = "group/";

/// auto_id is the provider id that would take auto/<model> for its own.
pub const auto_id = "auto";

/// AccountMark separates a member from the account it names: "m#acct".
pub const account_mark: u8 = '#';

/// MemberEfforts are the levels a group's member may be fixed at, lowest
/// first: the words agents and vendors use for reasoning effort.
pub const member_efforts = [_][]const u8{
    "none", "minimal", "low", "medium", "high", "xhigh", "max",
};

/// The longest a member's levels can spell: every level once, joined by
/// "+" (38 bytes); a caller's buffer is never written past it.
pub const member_levels_capacity = 40;

comptime {
    var longest: usize = 0;
    for (member_efforts, 0..) |level, index| {
        longest += level.len;
        if (index > 0) longest += 1;
    }
    std.debug.assert(longest <= member_levels_capacity);
}

/// MemberAccount splits a member into the model it names and the account
/// after its last "#" ("" for none), as `MemberAccount` does. An account
/// that is empty or names a path ("/") is no account: the id is kept whole.
pub const MemberAccount = struct {
    member: []const u8,
    account: []const u8,
};

pub fn memberAccount(id: []const u8) MemberAccount {
    const at = std.mem.lastIndexOfScalar(u8, id, account_mark) orelse
        return .{ .member = id, .account = "" };
    if (at == 0) return .{ .member = id, .account = "" };
    const account = std.mem.trim(u8, id[at + 1 ..], &std.ascii.whitespace);
    if (account.len == 0 or std.mem.indexOfScalar(u8, account, '/') != null)
        return .{ .member = id, .account = "" };
    return .{ .member = id[0..at], .account = account };
}

/// WithMemberAccount is member on account: the member itself for "".
pub fn withMemberAccount(
    allocator: std.mem.Allocator,
    member: []const u8,
    account: []const u8,
) ![]u8 {
    if (account.len == 0) return allocator.dupe(u8, member);
    return std.fmt.allocPrint(allocator, "{s}#{s}", .{ member, account });
}

/// MemberEffort splits a group's member into the model it names and the
/// effort fixed on it ("" for none): "a/m:high" is a/m at high, unless the
/// whole id (with its account off) names a model of its own. A group in
/// the group ("group/<id>") takes none; one typed with one comes back
/// split, for SaveGroup to refuse.
///
/// `whole_id_is_model` is the caller's `isModel` of the account-stripped
/// id — a catalog entry, a model the user picked, or one its provider
/// lists — which is what keeps "or/odd:high" whole when a provider serves
/// that very id. When in doubt pass false: the suffix then splits, which
/// is what Go does for a model it can't find.
pub const MemberEffort = struct {
    model: []const u8,
    /// The levels as they are kept: lowercase, each once, lowest first,
    /// joined by "+". Points into the caller's buffer.
    effort: []const u8,
};

pub fn memberEffort(
    id: []const u8,
    whole_id_is_model: bool,
    levels: *[member_levels_capacity]u8,
) MemberEffort {
    const member = memberAccount(id).member;
    const colon = std.mem.lastIndexOfScalar(u8, member, ':') orelse
        return .{ .model = member, .effort = "" };
    if (colon == 0) return .{ .model = member, .effort = "" };
    const effort = memberLevelsSpelled(member[colon + 1 ..], levels) orelse
        return .{ .model = member, .effort = "" };
    if (!std.mem.startsWith(u8, member, group_prefix) and whole_id_is_model)
        return .{ .model = member, .effort = "" };
    return .{ .model = member[0..colon], .effort = effort };
}

/// memberLevelsSpelled is a member's effort suffix as it is kept: one
/// level, or several joined by "+" each once, lowest first, lowercase;
/// null when a part isn't a level (the suffix is the model's own, ":free",
/// ":7b", ":0").
pub fn memberLevelsSpelled(
    suffix: []const u8,
    out: *[member_levels_capacity]u8,
) ?[]const u8 {
    var fixed: [member_efforts.len]bool = @splat(false);
    var parts = std.mem.splitScalar(u8, suffix, '+');
    while (parts.next()) |part| {
        const index = memberLevelIndexLower(part) orelse return null;
        fixed[index] = true;
    }
    var length: usize = 0;
    for (member_efforts, 0..) |level, index| {
        if (!fixed[index]) continue;
        if (length > 0) {
            out[length] = '+';
            length += 1;
        }
        @memcpy(out[length..][0..level.len], level);
        length += level.len;
    }
    return out[0..length];
}

/// The index of part in `member_efforts`, compared as Go lowercases the
/// suffix; null for a part that isn't exactly a level's name.
fn memberLevelIndexLower(part: []const u8) ?usize {
    for (member_efforts, 0..) |level, index| {
        if (part.len != level.len) continue;
        var same = true;
        for (part, level) |a, b| {
            if (std.ascii.toLower(a) != b) {
                same = false;
                break;
            }
        }
        if (same) return index;
    }
    return null;
}

/// MemberLevels splits the effort `memberEffort` gives into the one a
/// member is fixed at and the several the agent picks among: "high" is
/// fixed at high (levels ""), "low+high" follows the agent among low and
/// high (fixed "", levels the "+"-joined list as kept). A caller iterates
/// `levels` by splitting on '+'.
pub const MemberLevels = struct {
    fixed: []const u8,
    levels: []const u8,
};

pub fn memberLevels(effort: []const u8) MemberLevels {
    if (std.mem.indexOfScalar(u8, effort, '+') == null)
        return .{ .fixed = effort, .levels = "" };
    return .{ .fixed = "", .levels = effort };
}

/// WithMemberEffort is the member id of model at effort: the model itself
/// for "".
pub fn withMemberEffort(
    allocator: std.mem.Allocator,
    model: []const u8,
    effort: []const u8,
) ![]u8 {
    if (effort.len == 0) return allocator.dupe(u8, model);
    return std.fmt.allocPrint(allocator, "{s}:{s}", .{ model, effort });
}

/// autoRefsOn reports whether auto/<model> names found groups: unless the
/// user has a provider of their own with the id "auto", saved before the
/// id was kept for found groups, whose models it stays.
pub fn autoRefsOn(provider_ids: []const []const u8) bool {
    for (provider_ids) |id| {
        if (std.mem.eql(u8, id, auto_id)) return false;
    }
    return true;
}

/// AutoGroupID is the id magpie gives the group it finds for a model, as
/// any vendor spells it: "auto-" + Slug(SameModel(model)). "" slugging
/// leaves "auto-", which names no group.
pub fn autoGroupId(allocator: std.mem.Allocator, model: []const u8) ![]u8 {
    const key = try sameModel(allocator, model);
    defer allocator.free(key);
    const id = try slug(allocator, key);
    defer allocator.free(id);
    return std.fmt.allocPrint(allocator, "auto-{s}", .{id});
}

/// CanonicalRef is ref as magpie keeps it: a found group's auto/<model> as
/// group/auto-<slug>, an effort after it (":high") and Claude Code's [1m]
/// mark kept; any other ref as it is. The gateway takes a request's model
/// back to it before key limits, routing and the usage log see it, so the
/// two ids of one group are one. `auto_refs_enabled` is `autoRefsOn` of
/// the saved providers.
pub fn canonicalRef(
    allocator: std.mem.Allocator,
    ref: []const u8,
    auto_refs_enabled: bool,
) ![]u8 {
    if (!std.mem.startsWith(u8, std.mem.trim(u8, ref, &std.ascii.whitespace), auto_prefix))
        return allocator.dupe(u8, ref);

    var text = std.mem.trim(u8, ref, &std.ascii.whitespace);
    var marked = false;
    if (std.mem.endsWith(u8, text, "[1m]")) {
        text = text[0 .. text.len - "[1m]".len];
        marked = true;
    }
    var model = text[auto_prefix.len..];
    if (std.mem.trim(u8, model, &std.ascii.whitespace).len == 0 or !auto_refs_enabled)
        return allocator.dupe(u8, ref);

    var level: []const u8 = "";
    if (std.mem.lastIndexOfScalar(u8, model, ':')) |colon| {
        if (colon > 0) {
            if (memberLevelIndexLower(model[colon + 1 ..])) |index|
                level = member_efforts[index];
            if (level.len > 0) model = model[0..colon];
        }
    }
    const id = try autoGroupId(allocator, model);
    defer allocator.free(id);
    if (std.mem.eql(u8, id, "auto-")) return allocator.dupe(u8, ref);
    return std.fmt.allocPrint(allocator, "{s}{s}{s}{s}{s}", .{
        group_prefix,
        id,
        if (level.len > 0) ":" else "",
        level,
        if (marked) "[1m]" else "",
    });
}

/// GroupIDOf is the group id ref names ("group/<id>", or a found group's
/// "auto/<model>": CanonicalRef), with spaces and the [1m] mark Claude Code
/// puts on a 1M window taken off, as an agent's own settings carry it.
/// null for a ref that isn't a group's. The result is allocated from
/// `allocator`; "" is a group ref with an empty id ("group/"), as Go's
/// CutPrefix takes it.
pub fn groupIdOf(
    allocator: std.mem.Allocator,
    ref: []const u8,
    auto_refs_enabled: bool,
) !?[]u8 {
    const trimmed = std.mem.trim(u8, ref, &std.ascii.whitespace);
    const no_mark = if (std.mem.endsWith(u8, trimmed, "[1m]"))
        trimmed[0 .. trimmed.len - "[1m]".len]
    else
        trimmed;
    const canonical = try canonicalRef(allocator, no_mark, auto_refs_enabled);
    defer allocator.free(canonical);
    if (!std.mem.startsWith(u8, canonical, group_prefix)) return null;
    return try allocator.dupe(u8, canonical[group_prefix.len..]);
}

/// IsGroupRef reports whether ref names a routing group: group/<id>, or a
/// found group's auto/<model>.
pub fn isGroupRef(
    allocator: std.mem.Allocator,
    ref: []const u8,
    auto_refs_enabled: bool,
) !bool {
    const id = try groupIdOf(allocator, ref, auto_refs_enabled) orelse return false;
    allocator.free(id);
    return true;
}

/// SameRef reports whether a and b name the same model or group, a found
/// group by either of its ids.
pub fn sameRef(
    allocator: std.mem.Allocator,
    a: []const u8,
    b: []const u8,
    auto_refs_enabled: bool,
) !bool {
    if (std.mem.eql(u8, a, b)) return true;
    const left = try canonicalRef(allocator, a, auto_refs_enabled);
    defer allocator.free(left);
    const right = try canonicalRef(allocator, b, auto_refs_enabled);
    defer allocator.free(right);
    return std.mem.eql(u8, left, right);
}

/// Strip1m is ref as a request's model is read: trimmed, without Claude
/// Code's "[1m]" mark. (Go's `ThroughSelf` is not ported: it belongs to
/// the vendor questions of `Resolve`, M2.)
pub fn strip1m(ref: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, ref, &std.ascii.whitespace);
    if (std.mem.endsWith(u8, trimmed, "[1m]"))
        return trimmed[0 .. trimmed.len - "[1m]".len];
    return trimmed;
}

/// A request's model read the way `Resolve` takes one: the provider id
/// before its first "/", the model after it. This is syntax only: a
/// "group/..." or "auto/..." ref answers a group's part here and the
/// caller is expected to ask `isGroupRef` first.
pub const ProviderModel = struct {
    provider: []const u8,
    model: []const u8,
};

pub fn splitProviderModel(id: []const u8) ?ProviderModel {
    const slash = std.mem.indexOfScalar(u8, id, '/') orelse return null;
    return .{ .provider = id[0..slash], .model = id[slash + 1 ..] };
}

/// SameModel is a model's name as vendors agree on it: lowercase, without
/// the vendor's own prefix ("anthropic/claude-sonnet-5" is
/// claude-sonnet-5), with a version's dot as Anthropic writes it
/// ("claude-opus-5.5" is claude-opus-5-5, and Fireworks' "p" for the dot),
/// a run of spaces, "_" and "-" as one "-", and without the snapshot date
/// some add ("claude-opus-5-5-20260801", Vertex's "@20260801", Ark's
/// "260910"). Anything else stays: a variant after ":" (":batch"), -flash,
/// -thinking, OpenAI's dashed date ("gpt-4o-2024-08-06") and a four-digit
/// release (qwen's -2507, kimi-k2-0905). The catalog finds a model
/// models.dev lists under another spelling by it.
pub fn sameModel(allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, id, &std.ascii.whitespace);
    const name = if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |slash|
        trimmed[slash + 1 ..]
    else
        trimmed;

    const buf = try allocator.alloc(u8, name.len);
    errdefer allocator.free(buf);
    var length: usize = 0;
    if (singleDashes(name)) {
        for (name) |c| {
            buf[length] = std.ascii.toLower(c);
            length += 1;
        }
    } else {
        var gap = false;
        var index: usize = 0;
        while (index < name.len) {
            const gap_length = gapLenAt(name[index..]);
            if (gap_length > 0) {
                gap = true;
                index += gap_length;
                continue;
            }
            if (gap) {
                buf[length] = '-';
                length += 1;
                gap = false;
            }
            buf[length] = std.ascii.toLower(name[index]);
            length += 1;
            index += 1;
        }
    }

    // strings.Trim(k, "-")
    var start: usize = 0;
    while (start < length and buf[start] == '-') start += 1;
    var end: usize = length;
    while (end > start and buf[end - 1] == '-') end -= 1;
    if (start > 0) std.mem.copyForwards(u8, buf[0 .. end - start], buf[start..end]);
    length = end - start;

    if (versionDotAt(buf[0..length], 1)) |first| {
        var index = first;
        while (index + 1 < length) : (index += 1) {
            const c = buf[index];
            if ((c == '.' or c == 'p') and isDigit(buf[index - 1]) and isDigit(buf[index + 1]))
                buf[index] = '-';
        }
    }

    var mark: ?usize = std.mem.lastIndexOfScalar(u8, buf[0..length], '-');
    if (std.mem.lastIndexOfScalar(u8, buf[0..length], '@')) |at| {
        if (mark == null or at > mark.?) mark = at;
    }
    if (mark) |at| {
        if (at > 0 and snapshotDate(buf[at + 1 .. length])) length = at;
    }

    if (length == buf.len) return buf;
    const out = try allocator.alloc(u8, length);
    @memcpy(out[0..length], buf[0..length]);
    allocator.free(buf);
    return out;
}

/// snapshotDate is whether s is the date a vendor dates a snapshot of a
/// model by: YYYYMMDD from 2000 on, or Ark's YYMMDD from 2023 on, with a
/// month and a day that are one.
fn snapshotDate(s: []const u8) bool {
    for (s) |c| {
        if (!isDigit(c)) return false;
    }
    return switch (s.len) {
        8 => std.mem.startsWith(u8, s, "20"),
        6 => blk: {
            const year = atoi2(s[0..2]);
            const month = atoi2(s[2..4]);
            const day = atoi2(s[4..6]);
            break :blk year >= 23 and year <= 39 and
                month >= 1 and month <= 12 and
                day >= 1 and day <= 31;
        },
        else => false,
    };
}

fn atoi2(s: []const u8) u8 {
    return (s[0] - '0') * 10 + (s[1] - '0');
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// versionDotAt is the first index from `from` of a version's dot (or "p")
/// in k, between two digits, null with none. `from` must be at least 1.
fn versionDotAt(k: []const u8, from: usize) ?usize {
    var index = from;
    while (index + 1 < k.len) : (index += 1) {
        if ((k[index] == '.' or k[index] == 'p') and
            isDigit(k[index - 1]) and isDigit(k[index + 1]))
            return index;
    }
    return null;
}

/// singleDashes is whether the model-gap rule leaves k as it is: no gap in
/// it but single "-"s. A vertical tab is no gap here, as Go's `\s` doesn't
/// match it either.
fn singleDashes(k: []const u8) bool {
    var index: usize = 0;
    while (index < k.len) : (index += 1) {
        switch (k[index]) {
            ' ', '_', '\t', '\n', '\x0c', '\r' => return false,
            '-' => {
                if (index + 1 < k.len and k[index + 1] == '-') return false;
            },
            else => {},
        }
        if (k[index] >= 0x80) {
            const size: usize = std.unicode.utf8ByteSequenceLength(k[index]) catch continue;
            if (size > k.len - index) continue;
            const code_point = std.unicode.utf8Decode(k[index..][0..size]) catch continue;
            if (isZs(code_point)) return false;
        }
    }
    return true;
}

/// gapLenAt is the length in bytes of a model gap at the start of s, 0
/// when s doesn't start with one: a run of spaces, "_" and "-" (a no-break
/// one too) is what SameModel spells as one "-".
fn gapLenAt(s: []const u8) usize {
    switch (s[0]) {
        ' ', '\t', '\n', '\x0c', '\r', '_', '-' => return 1,
        else => {},
    }
    if (s[0] < 0x80) return 0;
    const size: usize = std.unicode.utf8ByteSequenceLength(s[0]) catch return 0;
    if (size > s.len) return 0;
    const code_point = std.unicode.utf8Decode(s[0..size]) catch return 0;
    return if (isZs(code_point)) size else 0;
}

/// isZs is Unicode's Zs category (space separators): the spaces Go's
/// `\p{Zs}` matches besides ASCII's own, which `gapLenAt` handles first.
fn isZs(code_point: u21) bool {
    return switch (code_point) {
        0x0020, 0x00a0, 0x1680, 0x202f, 0x205f, 0x3000 => true,
        0x2000...0x200a => true,
        else => false,
    };
}

/// Slug derives an id from a name: "My Relay" is "my-relay". A run of
/// anything but lowercase letters and digits is one "-", none starts or
/// ends it.
pub fn slug(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const buf = try allocator.alloc(u8, name.len);
    errdefer allocator.free(buf);
    var length: usize = 0;
    var gap = false;
    for (name) |c| {
        const lower = std.ascii.toLower(c);
        if ((lower >= 'a' and lower <= 'z') or isDigit(lower)) {
            if (gap and length > 0) {
                buf[length] = '-';
                length += 1;
            }
            gap = false;
            buf[length] = lower;
            length += 1;
        } else {
            gap = true;
        }
    }
    if (length == buf.len) return buf;
    const out = try allocator.alloc(u8, length);
    @memcpy(out[0..length], buf[0..length]);
    allocator.free(buf);
    return out;
}

test "sameModel folds vendor spellings of one model" {
    const cases = [_][2][]const u8{
        .{ "deepseek-v4-1-flash-260910", "deepseek-v4-1-flash" },
        .{ "deepseek-v4.1-flash", "deepseek-v4-1-flash" },
        .{ "DeepSeek-V4.1-Flash", "deepseek-v4-1-flash" },
        .{ "deepseek-ai/DeepSeek-V4.1-Flash", "deepseek-v4-1-flash" },
        .{ "doubao-seed-1-6-250615", "doubao-seed-1-6" },
        .{ "doubao-seed-1.6-thinking-250715", "doubao-seed-1-6-thinking" },
        .{ "accounts/fireworks/models/deepseek-v4p1-flash", "deepseek-v4-1-flash" },
        .{ "accounts/fireworks/models/qwen2p5-72b", "qwen2-5-72b" },
        .{ "deepseek_v4_1_flash", "deepseek-v4-1-flash" },
        .{ "claude-opus-5-5@20260801", "claude-opus-5-5" },
        // not a date: kept
        .{ "deepseek-v4-1-flash-128000", "deepseek-v4-1-flash-128000" },
        .{ "m-221301", "m-221301" },
        .{ "m-261301", "m-261301" },
        .{ "m-260100", "m-260100" },
        .{ "qwen3-235b-a22b-2507", "qwen3-235b-a22b-2507" },
        .{ "kimi-k2-0905", "kimi-k2-0905" },
        .{ "gpt-4o", "gpt-4o" },
        .{ "o3-pro", "o3-pro" },
        .{ "llama-3p", "llama-3p" },
    };
    for (cases) |case| {
        const got = try sameModel(std.testing.allocator, case[0]);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }

    // genuinely different models: never one group
    const apart = [_][2][]const u8{
        .{ "deepseek-v4-1-flash-260910", "deepseek-v4.1" },
        .{ "deepseek-v4-1-260910", "deepseek-v4.1-flash" },
        .{ "deepseek-v4.1-thinking", "deepseek-v4.1" },
        .{ "qwen3-235b-a22b-2507", "qwen3-235b-a22b" },
        .{ "claude-opus-5.5:batch", "claude-opus-5.5" },
        .{ "deepseek-v4.1-flash", "deepseek-v4.11-flash" },
    };
    for (apart) |pair| {
        const left = try sameModel(std.testing.allocator, pair[0]);
        defer std.testing.allocator.free(left);
        const right = try sameModel(std.testing.allocator, pair[1]);
        defer std.testing.allocator.free(right);
        try std.testing.expect(!std.mem.eql(u8, left, right));
    }
}

test "sameModel folds a display name listed as an id" {
    const cases = [_][2][]const u8{
        .{ "GPT-6 Sol", "gpt-6-sol" },
        .{ "GPT 6 Sol", "gpt-6-sol" },
        .{ "gpt-6  sol", "gpt-6-sol" },
        .{ "GPT_6 - Sol", "gpt-6-sol" },
        .{ "\tGPT-6 Sol ", "gpt-6-sol" },
        .{ "relay/GPT-6.1 Sol", "gpt-6-1-sol" },
        .{ "GPT-6 Sol 20260901", "gpt-6-sol" },
        .{ "Claude Opus 5.5", "claude-opus-5-5" },
        .{ "gpt-4o-2024-08-06", "gpt-4o-2024-08-06" },
    };
    for (cases) |case| {
        const got = try sameModel(std.testing.allocator, case[0]);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }

    const apart = [_][2][]const u8{
        .{ "GPT-6 Sol", "gpt-6" },
        .{ "GPT-6", "gpt-6-sol" },
        .{ "GPT-6 Mini", "gpt-6" },
        .{ "GPT-6 Sol Mini", "gpt-6-sol" },
        .{ "GPT-6 Sol", "gpt-6-sol:batch" },
        .{ "gpt-4o-2024-08-06", "gpt-4o" },
    };
    for (apart) |pair| {
        const left = try sameModel(std.testing.allocator, pair[0]);
        defer std.testing.allocator.free(left);
        const right = try sameModel(std.testing.allocator, pair[1]);
        defer std.testing.allocator.free(right);
        try std.testing.expect(!std.mem.eql(u8, left, right));
    }
}

test "sameModel merges what a report's ids differ by, and nothing else" {
    const key = try sameModel(std.testing.allocator, "kimi-k3.1-pro");
    defer std.testing.allocator.free(key);
    const same = [_][]const u8{
        "kimi-k3-1-pro-261024", "kimi-k3-1-pro", "moonshotai/Kimi-K3.1-Pro", "kimi_k3_1_pro",
    };
    for (same) |id| {
        const got = try sameModel(std.testing.allocator, id);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(key, got);
    }
    const apart = [_][]const u8{
        "kimi-k3.1-pro-max", "kimi-k3.1-mini",     "kimi-k3.2-pro",
        "kimi-k3-pro",       "kimi-k3.1-pro-2610", "kimi-k31-pro",
    };
    for (apart) |id| {
        const got = try sameModel(std.testing.allocator, id);
        defer std.testing.allocator.free(got);
        try std.testing.expect(!std.mem.eql(u8, key, got));
    }
}

test "slug derives an id from a name" {
    const cases = [_][2][]const u8{
        .{ "My Relay", "my-relay" },
        .{ "b.ai", "b-ai" },
        .{ " a--b ", "a-b" },
        .{ "__x__", "x" },
        .{ "OpenCode Go", "opencode-go" },
        .{ "auto", "auto" },
        .{ "...", "" },
        .{ "", "" },
    };
    for (cases) |case| {
        const got = try slug(std.testing.allocator, case[0]);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }
}

test "autoGroupId is auto- plus the slug of the same model" {
    const got = try autoGroupId(std.testing.allocator, "gpt-6.1-sol");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("auto-gpt-6-1-sol", got);

    const plain = try autoGroupId(std.testing.allocator, "m");
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings("auto-m", plain);

    // no letter or digit to slug: "auto-" names no group
    const empty = try autoGroupId(std.testing.allocator, "...");
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqualStrings("auto-", empty);
}

test "canonicalRef keeps a found group by its internal id" {
    const cases = [_][2][]const u8{
        .{ "auto/claude-opus-5.5", "group/auto-claude-opus-5-5" },
        .{ "auto/anthropic/Claude-Opus-5.5", "group/auto-claude-opus-5-5" },
        .{ "auto/claude-opus-5-5", "group/auto-claude-opus-5-5" },
        .{ "auto/claude-opus-5.5:high[1m]", "group/auto-claude-opus-5-5:high[1m]" },
        .{ "auto/claude-opus-5.5:HIGH", "group/auto-claude-opus-5-5:high" },
        .{ "  auto/claude-opus-5.5  ", "group/auto-claude-opus-5-5" },
        .{ "group/auto-claude-opus-5-5", "group/auto-claude-opus-5-5" },
        .{ "a/claude-opus-5-5", "a/claude-opus-5-5" },
        .{ "auto/", "auto/" },
        .{ "auto/...", "auto/..." },
        .{ "openrouter/auto", "openrouter/auto" },
    };
    for (cases) |case| {
        const got = try canonicalRef(std.testing.allocator, case[0], true);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }
}

test "canonicalRef leaves auto/ alone while a provider owns it" {
    const cases = [_][2][]const u8{
        .{ "auto/claude-opus-5.5", "auto/claude-opus-5.5" },
        .{ "auto/claude-opus-5.5:high[1m]", "auto/claude-opus-5.5:high[1m]" },
        .{ "  auto/claude-opus-5.5  ", "  auto/claude-opus-5.5  " },
        // anything not auto/ is untouched either way
        .{ "group/auto-claude-opus-5-5", "group/auto-claude-opus-5-5" },
    };
    for (cases) |case| {
        const got = try canonicalRef(std.testing.allocator, case[0], false);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }
}

test "groupIdOf reads group/ and auto/ with the [1m] mark off" {
    const cases = [_]struct {
        ref: []const u8,
        enabled: bool,
        want: ?[]const u8,
    }{
        .{ .ref = "group/mine", .enabled = true, .want = "mine" },
        .{ .ref = " group/mine ", .enabled = true, .want = "mine" },
        .{ .ref = "group/auto-claude-opus-5-5:high[1m]", .enabled = true, .want = "auto-claude-opus-5-5:high" },
        .{ .ref = "auto/claude-opus-5.5[1m]", .enabled = true, .want = "auto-claude-opus-5-5" },
        .{ .ref = "auto/claude-opus-5.5", .enabled = false, .want = null },
        .{ .ref = "group/", .enabled = true, .want = "" },
        .{ .ref = "a/claude-opus-5-5", .enabled = true, .want = null },
        .{ .ref = "openrouter/auto", .enabled = true, .want = null },
        .{ .ref = "claude-opus-5-5", .enabled = true, .want = null },
    };
    for (cases) |case| {
        const got = try groupIdOf(std.testing.allocator, case.ref, case.enabled);
        defer if (got) |id| std.testing.allocator.free(id);
        if (case.want) |want| {
            try std.testing.expect(got != null);
            try std.testing.expectEqualStrings(want, got.?);
        } else {
            try std.testing.expect(got == null);
        }
        try std.testing.expectEqual(got != null, try isGroupRef(std.testing.allocator, case.ref, case.enabled));
    }
}

test "sameRef is one group by either id" {
    try std.testing.expect(try sameRef(std.testing.allocator, "auto/claude-opus-5.5", "group/auto-claude-opus-5-5", true));
    try std.testing.expect(try sameRef(std.testing.allocator, "auto/claude-opus-5.5[1m]", "group/auto-claude-opus-5-5[1m]", true));
    try std.testing.expect(try sameRef(std.testing.allocator, "auto/gone", "group/auto-gone", true));
    try std.testing.expect(!try sameRef(std.testing.allocator, "group/a", "group/b", true));
    try std.testing.expect(try sameRef(std.testing.allocator, "group/a", "group/a", true));
    // with a provider named auto, the spellings stay apart
    try std.testing.expect(!try sameRef(std.testing.allocator, "auto/x", "group/auto-x", false));
}

test "memberEffort splits a trailing level unless it is the model's own id" {
    const cases = [_]struct {
        in: []const u8,
        is_model: bool,
        model: []const u8,
        effort: []const u8,
    }{
        .{ .in = "a/m", .is_model = false, .model = "a/m", .effort = "" },
        .{ .in = "a/m:low", .is_model = false, .model = "a/m", .effort = "low" },
        .{ .in = "a/m:XHigh", .is_model = false, .model = "a/m", .effort = "xhigh" },
        .{ .in = "a/m:none", .is_model = false, .model = "a/m", .effort = "none" },
        .{ .in = "a/m:max", .is_model = false, .model = "a/m", .effort = "max" },
        .{ .in = "a/m:turbo", .is_model = false, .model = "a/m:turbo", .effort = "" },
        .{ .in = "or/deepseek/deepseek-r1:free", .is_model = false, .model = "or/deepseek/deepseek-r1:free", .effort = "" },
        .{ .in = "or/deepseek/deepseek-r1:free:medium", .is_model = false, .model = "or/deepseek/deepseek-r1:free", .effort = "medium" },
        .{ .in = "deepseek/deepseek-r1:free", .is_model = false, .model = "deepseek/deepseek-r1:free", .effort = "" },
        .{ .in = "ol/qwen:7b", .is_model = false, .model = "ol/qwen:7b", .effort = "" },
        .{ .in = "qwen:7b", .is_model = false, .model = "qwen:7b", .effort = "" },
        .{ .in = "ol/qwen:7b:high", .is_model = false, .model = "ol/qwen:7b", .effort = "high" },
        .{ .in = "bd/anthropic.claude-opus-4-v1:0", .is_model = false, .model = "bd/anthropic.claude-opus-4-v1:0", .effort = "" },
        .{ .in = "bd/anthropic.claude-opus-4-v1:0:high", .is_model = false, .model = "bd/anthropic.claude-opus-4-v1:0", .effort = "high" },
        // the model's own id, colon and all
        .{ .in = "or/odd:high", .is_model = true, .model = "or/odd:high", .effort = "" },
        .{ .in = "or/odd:high:low", .is_model = false, .model = "or/odd:high", .effort = "low" },
        // a group in the group takes none; SaveGroup refuses it
        .{ .in = "group/fast:low", .is_model = false, .model = "group/fast", .effort = "low" },
        .{ .in = ":low", .is_model = false, .model = ":low", .effort = "" },
        // the account comes after the effort
        .{ .in = "a/m:high#acct", .is_model = false, .model = "a/m", .effort = "high" },
    };
    for (cases) |case| {
        var levels: [member_levels_capacity]u8 = undefined;
        const got = memberEffort(case.in, case.is_model, &levels);
        try std.testing.expectEqualStrings(case.model, got.model);
        try std.testing.expectEqualStrings(case.effort, got.effort);
    }
}

test "memberEffort keeps several levels lowest first, each once" {
    const cases = [_]struct {
        in: []const u8,
        model: []const u8,
        effort: []const u8,
    }{
        .{ .in = "a/m:high+low", .model = "a/m", .effort = "low+high" },
        .{ .in = "a/m:HIGH+low+low", .model = "a/m", .effort = "low+high" },
        .{ .in = "a/m:low+low", .model = "a/m", .effort = "low" },
        .{ .in = "a/m:low+turbo", .model = "a/m:low+turbo", .effort = "" },
        .{ .in = "or/odd:high+max", .model = "or/odd", .effort = "high+max" },
        .{ .in = "a/m:max+none+minimal+low+medium+high+xhigh", .model = "a/m", .effort = "none+minimal+low+medium+high+xhigh+max" },
    };
    for (cases) |case| {
        var levels: [member_levels_capacity]u8 = undefined;
        const got = memberEffort(case.in, false, &levels);
        try std.testing.expectEqualStrings(case.model, got.model);
        try std.testing.expectEqualStrings(case.effort, got.effort);
    }
}

test "memberLevels tells a fixed level from the agent's choices" {
    const fixed = memberLevels("high");
    try std.testing.expectEqualStrings("high", fixed.fixed);
    try std.testing.expectEqualStrings("", fixed.levels);

    const choice = memberLevels("low+high");
    try std.testing.expectEqualStrings("", choice.fixed);
    try std.testing.expectEqualStrings("low+high", choice.levels);
}

test "memberAccount splits the account after the member" {
    const cases = [_]struct {
        in: []const u8,
        member: []const u8,
        account: []const u8,
    }{
        .{ .in = "a/m", .member = "a/m", .account = "" },
        .{ .in = "a/m#acct", .member = "a/m", .account = "acct" },
        .{ .in = "a/m:high#acct", .member = "a/m:high", .account = "acct" },
        .{ .in = "a/m# acct ", .member = "a/m", .account = "acct" },
        .{ .in = "a#b#c", .member = "a#b", .account = "c" },
        .{ .in = "#acct", .member = "#acct", .account = "" },
        .{ .in = "a/m#", .member = "a/m#", .account = "" },
        .{ .in = "a/b#x/y", .member = "a/b#x/y", .account = "" },
    };
    for (cases) |case| {
        const got = memberAccount(case.in);
        try std.testing.expectEqualStrings(case.member, got.member);
        try std.testing.expectEqualStrings(case.account, got.account);
    }

    const joined = try withMemberAccount(std.testing.allocator, "a/m", "acct");
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("a/m#acct", joined);
    const plain = try withMemberAccount(std.testing.allocator, "a/m", "");
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings("a/m", plain);
}

test "withMemberEffort is the model itself for no effort" {
    const none = try withMemberEffort(std.testing.allocator, "a/m", "");
    defer std.testing.allocator.free(none);
    try std.testing.expectEqualStrings("a/m", none);
    const high = try withMemberEffort(std.testing.allocator, "a/m", "low+high");
    defer std.testing.allocator.free(high);
    try std.testing.expectEqualStrings("a/m:low+high", high);
}

test "autoRefsOn follows the providers' ids" {
    try std.testing.expect(autoRefsOn(&.{}));
    try std.testing.expect(autoRefsOn(&.{ "anthropic", "grouped" }));
    try std.testing.expect(!autoRefsOn(&.{ "anthropic", "auto" }));
}

test "strip1m and splitProviderModel read a request's model" {
    try std.testing.expectEqualStrings("auto/claude-opus-5.5", strip1m(" auto/claude-opus-5.5[1m] "));
    try std.testing.expectEqualStrings("group/fast", strip1m("group/fast"));

    const pair = splitProviderModel("anthropic/claude-opus-5.5").?;
    try std.testing.expectEqualStrings("anthropic", pair.provider);
    try std.testing.expectEqualStrings("claude-opus-5.5", pair.model);

    const deep = splitProviderModel("accounts/fireworks/models/x").?;
    try std.testing.expectEqualStrings("accounts", deep.provider);
    try std.testing.expectEqualStrings("fireworks/models/x", deep.model);

    try std.testing.expect(splitProviderModel("claude-opus-5.5") == null);
    const empty = splitProviderModel("p/").?;
    try std.testing.expectEqualStrings("", empty.model);
    // syntax only: a group ref answers its "provider" here; ask isGroupRef first
    const group = splitProviderModel("group/fast").?;
    try std.testing.expectEqualStrings("group", group.provider);
}

test "a vertical tab is no model gap, as in Go" {
    const got = try sameModel(std.testing.allocator, "a\x0bb");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("a\x0bb", got);

    const gap = try sameModel(std.testing.allocator, "a\xc2\xa0b"); // U+00A0 NO-BREAK SPACE
    defer std.testing.allocator.free(gap);
    try std.testing.expectEqualStrings("a-b", gap);
}
