//! What a vendor's error says, and how it is told (Magpie
//! `internal/provider/test.go` `APIError`/`VendorWords`/`ErrorType`,
//! `internal/gateway/upstream_said.go` `upstreamTold`/`upstreamNamed`/
//! `providerError`, `internal/gateway/kept_error.go`
//! `writeKeptError`/`setErrorField`, and `internal/gateway/fallback.go`
//! `streamEvent`/`streamStatus`/`namedStatusOf`).
//!
//! A reply the upstream answered with an error status is relayed to an
//! agent that speaks the same API by keeping the vendor's body byte for
//! byte except its `message`: the provider's name, the vendor's words and
//! what the vendor named the error by (`HTTP 429, rate_limit_exceeded`).
//! Every other field — the vendor's type, code and whatever Magpie doesn't
//! know — stays as the vendor wrote it. A client that speaks another API
//! gets the message in its own error shape.
//!
//! Ported exactly: the JSON message extraction (`error.message`, FastAPI's
//! `detail`, Cloudflare's `errors[0].message`, Tencent's `msg`, an error
//! that is a plain string), `withErrorFields`, `statusLine`, the empty-body
//! `NoDetails` answer, the web-page answer, `vendorCode`, the request id,
//! `upstreamTold`'s first line and magpie's second, the message splice, the
//! three error shapes' status types, and the stream event classification
//! for the frames of the three APIs cabz reads.
//!
//! Not ported yet, and named so nothing is silently approximated: the
//! vendor hints layered onto `APIError` (firewall block pages, Google's
//! verification advice, Command Code's plan note), secret scrubbing of a
//! quoted reply (`redact.ScrubJSON`), `saysBusy`, the full `tooLong` regex
//! (a subset of its phrases is read; `paceWords` and the `max_tokens` guard
//! are), the 413 request-byte hint, safety-filter refusal handover (such
//! events are told as refusals with status 400, without Magpie's handover
//! to another account), and the policy codes (`bio_policy` and the like).
//! JSON is read through `std.json.Value`, so a body whose fields have the
//! wrong JSON type where Go's struct decode would fail is read as far as
//! it can be; duplicate keys take the last, as Go's decoder does. Markup is
//! read with a small tag scanner rather than Go's html.UnescapeString
//! table, and entities beyond the five common ones stay as written.

const std = @import("std");
const ir = @import("protocol/ir.zig");
const util = @import("util.zig");

pub const NoDetails = "refused with no details (an empty reply, often from a firewall or proxy in front of the API rather than the API itself)";

/// Magpie's words a reply that says nothing fails with.
pub const empty_reply = "an empty reply (the model answered nothing; try again)";
/// Magpie's words for a reply whose reasoning looped before it spoke.
pub const relooped_error = "the model's reasoning was stuck in a loop before it said anything; asked again";
/// What a 200 stream the vendor ends with `finish_reason: "error"` says.
pub const finish_failed = "the reply ended with finish_reason \"error\"";
/// What a 200 Responses stream says that completed with nothing counted.
pub const empty_completed = "the reply completed with nothing in it and counted no tokens";
/// What a refusal with nothing said is answered as.
pub const refused_status: u16 = 400;

pub const Shape = enum {
    none,
    openai,
    anthropic,
};

pub fn shapeOf(proto: ir.Protocol) Shape {
    return switch (proto) {
        .chat, .responses => .openai,
        .anthropic => .anthropic,
    };
}

/// The type an OpenAI- or Anthropic-shaped answer names for a status.
pub fn errorTypeFor(status: u16) []const u8 {
    return switch (status) {
        400 => "invalid_request_error",
        401 => "authentication_error",
        403 => "permission_error",
        404 => "not_found_error",
        413 => "request_too_large",
        429 => "rate_limit_error",
        529 => "overloaded_error",
        else => "api_error",
    };
}

/// The google.rpc.Code a Gemini client is told an HTTP code's error with.
pub fn geminiStatus(status: u16) []const u8 {
    return switch (status) {
        400, 413, 422 => "INVALID_ARGUMENT",
        401 => "UNAUTHENTICATED",
        403 => "PERMISSION_DENIED",
        404 => "NOT_FOUND",
        408, 504 => "DEADLINE_EXCEEDED",
        409 => "ABORTED",
        429 => "RESOURCE_EXHAUSTED",
        499 => "CANCELLED",
        500 => "INTERNAL",
        501 => "UNIMPLEMENTED",
        502, 503, 529 => "UNAVAILABLE",
        else => "UNKNOWN",
    };
}

/// Go's `http.StatusText` for the error statuses a vendor answers with.
pub fn statusText(status: u16) []const u8 {
    return switch (status) {
        400 => "Bad Request",
        401 => "Unauthorized",
        402 => "Payment Required",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        406 => "Not Acceptable",
        407 => "Proxy Authentication Required",
        408 => "Request Timeout",
        409 => "Conflict",
        410 => "Gone",
        411 => "Length Required",
        412 => "Precondition Failed",
        413 => "Request Entity Too Large",
        414 => "Request URI Too Long",
        415 => "Unsupported Media Type",
        416 => "Requested Range Not Satisfiable",
        417 => "Expectation Failed",
        418 => "I'm a teapot",
        421 => "Misdirected Request",
        422 => "Unprocessable Entity",
        423 => "Locked",
        424 => "Failed Dependency",
        425 => "Too Early",
        426 => "Upgrade Required",
        428 => "Precondition Required",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        451 => "Unavailable For Legal Reasons",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        505 => "HTTP Version Not Supported",
        506 => "Variant Also Negotiates",
        507 => "Insufficient Storage",
        508 => "Loop Detected",
        510 => "Not Extended",
        511 => "Network Authentication Required",
        else => "",
    };
}

/// "429 Too Many Requests", as Go's `res.Status` says it.
pub fn statusLineFor(allocator: std.mem.Allocator, status: u16) []const u8 {
    const text = statusText(status);
    if (text.len == 0) return std.fmt.allocPrint(allocator, "{d}", .{status}) catch "";
    return std.fmt.allocPrint(allocator, "{d} {s}", .{ status, text }) catch "";
}

/// Whether a fallback is an HTTP error's status ("403 Forbidden", or its
/// text alone, "Forbidden") rather than a reader's own words.
pub fn statusLine(s: []const u8) bool {
    const t = trim(s);
    if (t.len >= 3 and t[0] >= '1' and t[0] <= '5' and
        t[1] >= '0' and t[1] <= '9' and t[2] >= '0' and t[2] <= '9' and
        (t.len == 3 or t[3] == ' '))
    {
        return true;
    }
    var code: u16 = 400;
    while (code < 600) : (code += 1) {
        const text = statusText(code);
        if (text.len > 0 and std.mem.eql(u8, text, t)) return true;
    }
    return false;
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

/// `s` with runs of whitespace folded to one space, trimmed.
fn foldWhitespace(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var space = false;
    for (s) |c| {
        if (isWhitespace(c)) {
            space = out.items.len > 0;
            continue;
        }
        if (space) {
            try out.append(allocator, ' ');
            space = false;
        }
        try out.append(allocator, c);
    }
    return out.items;
}

fn utf8Cut(allocator: std.mem.Allocator, s: []const u8, limit: usize) ![]const u8 {
    var runes: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] & 0xC0 == 0x80) continue;
        if (runes == limit) break;
        runes += 1;
    }
    if (i >= s.len) return s;
    return std.fmt.allocPrint(allocator, "{s}…", .{s[0..i]});
}

pub fn findIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return findIgnoreCase(haystack, needle) != null;
}

/// The five common HTML entities, plus numeric references.
fn unescapeEntities(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '&') {
            try out.append(allocator, s[i]);
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, s[i..], "&amp;")) {
            try out.append(allocator, '&');
            i += 5;
        } else if (std.mem.startsWith(u8, s[i..], "&lt;")) {
            try out.append(allocator, '<');
            i += 4;
        } else if (std.mem.startsWith(u8, s[i..], "&gt;")) {
            try out.append(allocator, '>');
            i += 4;
        } else if (std.mem.startsWith(u8, s[i..], "&quot;")) {
            try out.append(allocator, '"');
            i += 6;
        } else if (std.mem.startsWith(u8, s[i..], "&#39;") or std.mem.startsWith(u8, s[i..], "&apos;")) {
            try out.append(allocator, '\'');
            i += if (std.mem.startsWith(u8, s[i..], "&#39;")) 5 else 6;
        } else if (std.mem.startsWith(u8, s[i..], "&#x") or std.mem.startsWith(u8, s[i..], "&#X") or
            std.mem.startsWith(u8, s[i..], "&#"))
        {
            const hex = std.mem.startsWith(u8, s[i..], "&#x") or std.mem.startsWith(u8, s[i..], "&#X");
            const digits_start = if (hex) i + 3 else i + 2;
            const end = std.mem.findScalar(u8, s[digits_start..], ';');
            const code = if (end) |n|
                std.fmt.parseInt(u21, s[digits_start .. digits_start + n], if (hex) 16 else 10) catch 0
            else
                0;
            if (code > 0) {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(code, &buf) catch 0;
                try out.appendSlice(allocator, buf[0..n]);
                i = digits_start + end.? + 1;
            } else {
                try out.append(allocator, s[i]);
                i += 1;
            }
        } else {
            try out.append(allocator, s[i]);
            i += 1;
        }
    }
    return out.items;
}

/// One past a `<script ...>…</script>`, `<style ...>…</style>`, comment,
/// processing instruction or doctype starting at `i`, or null.
fn unshownEnd(allocator: std.mem.Allocator, s: []const u8, i: usize) ?usize {
    if (std.mem.startsWith(u8, s[i..], "<!--")) {
        const end = std.mem.find(u8, s[i + 4 ..], "-->") orelse return s.len;
        return i + 4 + end + 3;
    }
    if (std.mem.startsWith(u8, s[i..], "<?")) {
        const end = std.mem.find(u8, s[i + 2 ..], "?>") orelse return s.len;
        return i + 2 + end + 2;
    }
    if (std.ascii.startsWithIgnoreCase(s[i..], "<!doctype")) {
        const end = std.mem.findScalar(u8, s[i..], '>') orelse return s.len;
        return i + end + 1;
    }
    for ([_][]const u8{ "script", "style" }) |tag| {
        const open = std.fmt.allocPrint(allocator, "<{s}", .{tag}) catch return null;
        defer allocator.free(open);
        if (!std.ascii.startsWithIgnoreCase(s[i..], open)) continue;
        const open_end = std.mem.findScalar(u8, s[i..], '>') orelse return s.len;
        const close = std.fmt.allocPrint(allocator, "</{s}", .{tag}) catch return null;
        defer allocator.free(close);
        const rel = findIgnoreCase(s[i + open_end + 1 ..], close) orelse return s.len;
        const at = i + open_end + 1 + rel;
        const close_end = std.mem.findScalar(u8, s[at..], '>') orelse return s.len;
        return at + close_end + 1;
    }
    return null;
}

/// A markup body's words as plain words: scripts, styles and comments out,
/// tags out, entities read, whitespace folded.
fn markupText(allocator: std.mem.Allocator, body: []const u8) ![]const u8 {
    var stripped = std.ArrayList(u8).empty;
    errdefer stripped.deinit(allocator);
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] == '<') {
            if (unshownEnd(allocator, body, i)) |end| {
                try stripped.append(allocator, ' ');
                i = end;
                continue;
            }
            const end = std.mem.findScalar(u8, body[i..], '>') orelse break;
            try stripped.append(allocator, ' ');
            i += end + 1;
            continue;
        }
        try stripped.append(allocator, body[i]);
        i += 1;
    }
    const unescaped = try unescapeEntities(allocator, stripped.items);
    const folded = try foldWhitespace(allocator, unescaped);
    return utf8Cut(allocator, folded, 300);
}

/// A web page's title as plain words, cut to 120 runes; "" when none.
fn pageTitle(allocator: std.mem.Allocator, body: []const u8) ![]const u8 {
    const open = findIgnoreCase(body, "<title") orelse return "";
    const open_end = std.mem.findScalar(u8, body[open..], '>') orelse return "";
    const start = open + open_end + 1;
    const close = findIgnoreCase(body[start..], "</title") orelse return "";
    const inner = body[start .. start + close];
    const text = try markupText(allocator, inner);
    return utf8Cut(allocator, text, 120);
}

fn startsTag(t: []const u8, tag: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(t, tag)) return false;
    if (t.len == tag.len) return true;
    return isWhitespace(t[tag.len]) or t[tag.len] == '>';
}

/// A web page served in place of the API's answer, described by its title
/// or its words; null for a body that isn't one.
fn webPage(allocator: std.mem.Allocator, body: []const u8) !?[]const u8 {
    var t = std.mem.trim(u8, body, " \t\r\n");
    while (std.mem.startsWith(u8, t, "\xEF\xBB\xBF")) t = t[3..];
    const is_page = startsTag(t, "<!doctype") or
        startsTag(t, "<html") or startsTag(t, "<head") or startsTag(t, "<body") or
        startsTag(t, "<title") or startsTag(t, "<meta");
    if (!is_page) return null;
    const title = try pageTitle(allocator, t);
    if (title.len > 0) {
        return std.fmt.allocPrint(allocator, "a web page, not an API reply: “{s}”", .{title}) catch null;
    }
    const said = try markupText(allocator, t);
    if (said.len > 0) {
        return std.fmt.allocPrint(allocator, "a web page, not an API reply: “{s}”", .{said}) catch null;
    }
    return "a web page, not an API reply";
}

fn stringOf(value: ?std.json.Value) []const u8 {
    const v = value orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

fn scalarString(allocator: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    return switch (value) {
        .string => |s| s,
        .number_string => |s| s,
        .integer => |n| std.fmt.allocPrint(allocator, "{d}", .{n}),
        .float => |f| std.fmt.allocPrint(allocator, "{d}", .{f}),
        .bool => |b| if (b) "true" else "false",
        else => "",
    };
}

fn getField(value: std.json.Value, key: []const u8) ?std.json.Value {
    return switch (value) {
        .object => |object| object.get(key),
        else => null,
    };
}

fn partOf(value: std.json.Value, key: []const u8) std.json.Value {
    return getField(value, key) orelse .{ .object = .empty };
}

fn parseJson(allocator: std.mem.Allocator, body: []const u8) ?std.json.Value {
    if (body.len == 0) return null;
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{
        .parse_numbers = false,
    }) catch null;
}

/// A vendor's message with the error's own type, code and param after it
/// when the message is only an HTTP status's text ("Bad Request").
fn withErrorFields(
    allocator: std.mem.Allocator,
    msg: []const u8,
    typ: []const u8,
    code: []const u8,
    param: []const u8,
) ![]const u8 {
    if (!statusLine(trim(msg))) return msg;
    var fields: [3][]const u8 = undefined;
    var count: usize = 0;
    for ([_][]const u8{ typ, code, param }) |x| {
        if (x.len == 0) continue;
        var seen = false;
        for (fields[0..count]) |f| {
            if (std.mem.eql(u8, f, x)) seen = true;
        }
        if (!seen) {
            fields[count] = x;
            count += 1;
        }
    }
    if (count == 0) return msg;
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, msg);
    try out.appendSlice(allocator, " (");
    for (fields[0..count], 0..) |f, index| {
        if (index > 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, f);
    }
    try out.append(allocator, ')');
    return out.items;
}

fn fallbackAnswer(
    allocator: std.mem.Allocator,
    body: []const u8,
    fallback: []const u8,
) ![]const u8 {
    if (try webPage(allocator, body)) |said| {
        if (fallback.len == 0) return said;
        return std.fmt.allocPrint(allocator, "{s}: {s}", .{ fallback, said });
    }
    if (std.mem.trim(u8, body, " \t\r\n").len == 0) {
        if (statusLine(fallback)) {
            return std.fmt.allocPrint(allocator, "{s}: {s}", .{ fallback, NoDetails });
        }
        return fallback;
    }
    var said = try foldWhitespace(allocator, body);
    if (said.len > 0 and said[0] == '<') {
        said = try markupText(allocator, body);
        if (said.len == 0) return fallback;
    }
    said = try utf8Cut(allocator, said, 300);
    return std.fmt.allocPrint(allocator, "{s}: {s}", .{ fallback, said });
}

/// The human message out of an error body when there is one (Magpie's
/// `apiError`).
pub fn apiError(allocator: std.mem.Allocator, body: []const u8, fallback: []const u8) ![]const u8 {
    if (parseJson(allocator, body)) |root| {
        if (root == .object) {
            var err_value: ?std.json.Value = root.object.get("error");
            if (root.object.get("detail")) |detail| err_value = detail;
            if (root.object.get("errors")) |errors| {
                if (errors == .array and errors.array.items.len > 0) {
                    const first = errors.array.items[0];
                    const message = stringOf(getField(first, "message"));
                    if (message.len > 0) return message;
                }
            }
            if (err_value) |e| {
                if (e == .object) {
                    const msg = stringOf(e.object.get("message"));
                    if (msg.len > 0) {
                        const typ = stringOf(e.object.get("type"));
                        const code = if (e.object.get("code")) |c| try scalarString(allocator, c) else "";
                        const param = stringOf(e.object.get("param"));
                        return withErrorFields(allocator, msg, typ, code, param);
                    }
                } else if (e == .string and e.string.len > 0) {
                    return e.string;
                }
            }
            const top_message = stringOf(root.object.get("message"));
            if (top_message.len > 0) return top_message;
            const msg = stringOf(root.object.get("msg"));
            if (msg.len > 0) return msg;
        }
    }
    return fallbackAnswer(allocator, body, fallback);
}

/// A vendor's words alone, with none of Magpie's hints after them. "" for
/// a body that says nothing.
pub fn vendorWords(allocator: std.mem.Allocator, body: []const u8) ![]const u8 {
    const said = try apiError(allocator, body, "");
    if (std.mem.startsWith(u8, said, ": ")) return said[2..];
    return said;
}

/// The kind of error a vendor's body names, else its code, else.
pub fn errorType(allocator: std.mem.Allocator, body: []const u8) ![]const u8 {
    const root = parseJson(allocator, body) orelse return "";
    if (root != .object) return "";
    if (root.object.get("error")) |e| {
        if (e == .object) {
            const typ = stringOf(e.object.get("type"));
            if (typ.len > 0) return typ;
            if (e.object.get("code")) |c| {
                const code = trim(try scalarString(allocator, c));
                if (code.len > 0) return code;
            }
        }
    }
    if (root.object.get("code")) |c| {
        const code = trim(try scalarString(allocator, c));
        if (code.len > 0) return code;
    }
    const typ = stringOf(root.object.get("type"));
    if (typ.len > 0 and !std.mem.eql(u8, typ, "error")) return typ;
    return "";
}

/// The code a vendor's error body names its error by: the error's code (a
/// string or a number), else its type, else its status (Gemini's
/// RESOURCE_EXHAUSTED), at the top level for a body with no error object.
pub fn vendorCode(allocator: std.mem.Allocator, body: []const u8) ![]const u8 {
    const root = parseJson(allocator, body) orelse return "";
    if (root != .object) return "";
    var e = root;
    if (root.object.get("error")) |err_value| {
        if (err_value == .object) e = err_value;
    }
    for ([_][]const u8{ "code", "type", "status" }) |key| {
        const value = e.object.get(key) orelse continue;
        switch (value) {
            .string, .number_string, .integer => {},
            else => continue,
        }
        const s = trim(try scalarString(allocator, value));
        if (s.len > 0 and !std.mem.eql(u8, s, "error") and !std.mem.eql(u8, s, "0")) return s;
    }
    return "";
}

/// The id a vendor gave the failed request, for the user to quote to it.
pub fn vendorRequestId(allocator: std.mem.Allocator, head_bytes: []const u8, body: []const u8) ![]const u8 {
    if (util.headerValueInHead(head_bytes, "request-id")) |id| return id;
    if (util.headerValueInHead(head_bytes, "x-request-id")) |id| return id;
    const root = parseJson(allocator, body) orelse return "";
    if (root != .object) return "";
    if (root.object.get("request_id")) |id| {
        if (id == .string and trim(id.string).len > 0) return trim(id.string);
    }
    if (root.object.get("error")) |e| {
        if (getField(e, "request_id")) |id| {
            if (id == .string and trim(id.string).len > 0) return trim(id.string);
        }
    }
    if (root.object.get("requestId")) |id| {
        if (id == .string and trim(id.string).len > 0) return trim(id.string);
    }
    return "";
}

/// What a vendor named its error by: "HTTP 403, content_policy_rejected,
/// request id …", each part the vendor's words don't already hold.
pub fn upstreamNamed(
    allocator: std.mem.Allocator,
    status: u16,
    code: []const u8,
    request_id: []const u8,
    words: []const u8,
) ![]const u8 {
    var parts: [3][]const u8 = undefined;
    var count: usize = 0;
    if (status >= 400) {
        parts[count] = try std.fmt.allocPrint(allocator, "HTTP {d}", .{status});
        count += 1;
    }
    if (code.len > 0) {
        const as_number = std.fmt.allocPrint(allocator, "{d}", .{status}) catch "";
        if (!std.mem.eql(u8, code, as_number) and std.mem.find(u8, words, code) == null) {
            parts[count] = code;
            count += 1;
        }
    }
    if (request_id.len > 0 and std.mem.find(u8, words, request_id) == null) {
        parts[count] = try std.fmt.allocPrint(allocator, "request id {s}", .{request_id});
        count += 1;
    }
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (parts[0..count], 0..) |part, index| {
        if (index > 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, part);
    }
    return out.items;
}

/// A vendor's error as the agent is told it: on its first line the
/// provider's name, the vendor's own words and what it named the error by;
/// after it, on a line of its own, whatever Magpie said beyond those words.
pub fn upstreamTold(
    allocator: std.mem.Allocator,
    name: []const u8,
    status: u16,
    head_bytes: []const u8,
    body: []const u8,
    msg: []const u8,
) ![]const u8 {
    const words = try vendorWords(allocator, body);
    const prefix = try std.fmt.allocPrint(allocator, "{s}:", .{name});
    const head = try std.fmt.allocPrint(allocator, "{s}: ", .{name});
    var rest_words = words;
    if (std.mem.startsWith(u8, rest_words, prefix)) {
        rest_words = std.mem.trim(u8, rest_words[prefix.len..], " ");
    }
    var rest = msg;
    if (std.mem.startsWith(u8, rest, prefix)) rest = rest[prefix.len..];
    rest = std.mem.trimStart(u8, rest, " ");
    const status_prefix = try std.fmt.allocPrint(allocator, "{d} {s}: ", .{ status, statusText(status) });
    if (std.mem.startsWith(u8, rest, status_prefix)) rest = rest[status_prefix.len..];
    if (rest_words.len > 0 and std.mem.startsWith(u8, rest, rest_words)) {
        rest = rest[rest_words.len..];
    }
    rest = std.mem.trimStart(u8, rest, " —-:");
    const code = try vendorCode(allocator, body);
    const request_id = try vendorRequestId(allocator, head_bytes, body);
    const named = try upstreamNamed(allocator, status, code, request_id, words);
    var line: []const u8 = undefined;
    if (std.mem.startsWith(u8, words, prefix)) {
        line = words;
    } else {
        line = try std.fmt.allocPrint(allocator, "{s}{s}", .{ head, words });
    }
    if (words.len == 0 and named.len > 0) {
        line = try std.fmt.allocPrint(allocator, "{s}{s}", .{ head, named });
    } else if (named.len > 0) {
        line = try std.fmt.allocPrint(allocator, "{s} ({s})", .{ line, named });
    }
    if (rest.len == 0 or std.mem.eql(u8, rest, words)) return line;
    return std.fmt.allocPrint(allocator, "{s}\nmagpie: {s}", .{ line, rest });
}

/// The provider's error message, with its name added only when the words
/// did not already put that exact prefix on it (`nameOnce`).
pub fn providerError(
    allocator: std.mem.Allocator,
    name: []const u8,
    fallback: []const u8,
    body: []const u8,
) ![]const u8 {
    const msg = try apiError(allocator, body, fallback);
    var words = msg;
    const t = trim(msg);
    if (t.len > 0 and t[0] == '{') {
        if (parseJson(allocator, t)) |root| {
            if (root == .object) {
                var m = stringOf(root.object.get("message"));
                if (m.len == 0) {
                    if (root.object.get("error")) |e| m = stringOf(getField(e, "message"));
                }
                if (m.len > 0) words = m;
            }
        }
    }
    const prefix = try std.fmt.allocPrint(allocator, "{s}:", .{name});
    if (std.mem.startsWith(u8, words, prefix)) return msg;
    return std.fmt.allocPrint(allocator, "{s}: {s}", .{ name, msg });
}

// ── splicing a message into a vendor's body ─────────────────────────────

fn skipWs(json: []const u8, from: usize) usize {
    var i = from;
    while (i < json.len and isWhitespace(json[i])) : (i += 1) {}
    return i;
}

fn scanStringEnd(json: []const u8, start: usize) ?usize {
    if (start >= json.len or json[start] != '"') return null;
    var i = start + 1;
    while (i < json.len) {
        switch (json[i]) {
            '"' => return i + 1,
            '\\' => i += 2,
            else => i += 1,
        }
    }
    return null;
}

fn skipValueEnd(json: []const u8, start: usize) ?usize {
    const i = skipWs(json, start);
    if (i >= json.len) return null;
    switch (json[i]) {
        '"' => return scanStringEnd(json, i),
        '{', '[' => {
            var depth: usize = 0;
            var at = i;
            while (at < json.len) {
                switch (json[at]) {
                    '"' => {
                        at = scanStringEnd(json, at) orelse return null;
                        continue;
                    },
                    '{', '[' => {
                        depth += 1;
                        at += 1;
                    },
                    '}', ']' => {
                        depth -= 1;
                        at += 1;
                        if (depth == 0) return at;
                    },
                    else => at += 1,
                }
            }
            return null;
        },
        else => {
            var at = i;
            while (at < json.len and !isWhitespace(json[at]) and
                json[at] != ',' and json[at] != '}' and json[at] != ']') : (at += 1)
            {}
            return at;
        },
    }
}

const ValueSpan = struct { start: usize, end: usize };

/// The value span of `key` in the object starting at `obj_start` (`{`).
fn fieldSpan(json: []const u8, obj_start: usize, key: []const u8) ?ValueSpan {
    if (obj_start >= json.len or json[obj_start] != '{') return null;
    var i = skipWs(json, obj_start + 1);
    while (i < json.len and json[i] != '}') {
        const key_end = scanStringEnd(json, i) orelse return null;
        const name = json[i + 1 .. key_end - 1];
        i = skipWs(json, key_end);
        if (i >= json.len or json[i] != ':') return null;
        i = skipWs(json, i + 1);
        const end = skipValueEnd(json, i) orelse return null;
        if (std.mem.eql(u8, name, key)) return .{ .start = i, .end = end };
        i = skipWs(json, end);
        if (i < json.len and json[i] == ',') {
            i = skipWs(json, i + 1);
            continue;
        }
        return null;
    }
    return null;
}

fn splice(allocator: std.mem.Allocator, body: []const u8, start: usize, end: usize, with: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, body[0..start]);
    try out.appendSlice(allocator, with);
    try out.appendSlice(allocator, body[end..]);
    return out.items;
}

/// `body` with the error object's `name` set to `value_json`, splicing the
/// value where the field is (or first in the object when it isn't), so
/// every other byte stays as it was; `body` when it cannot or already does.
pub fn setErrorField(
    allocator: std.mem.Allocator,
    body: []const u8,
    name: []const u8,
    value_json: []const u8,
) []const u8 {
    const error_span = fieldSpan(body, 0, "error") orelse return body;
    if (error_span.start >= body.len or body[error_span.start] != '{') return body;
    if (fieldSpan(body, error_span.start, name)) |span| {
        if (std.mem.eql(u8, body[span.start..span.end], value_json)) return body;
        return splice(allocator, body, span.start, span.end, value_json) catch body;
    }
    const at = error_span.start + 1;
    const rest = std.mem.trim(u8, body[at .. error_span.end - 1], " \t\r\n");
    const key = std.json.Stringify.valueAlloc(allocator, name, .{}) catch return body;
    const field = std.fmt.allocPrint(
        allocator,
        "{s}:{s}{s}",
        .{ key, value_json, if (rest.len > 0) "," else "" },
    ) catch return body;
    return splice(allocator, body, at, at, field) catch body;
}

pub const Kept = struct {
    status: u16,
    body: []const u8,
    content_type: []const u8,
};

/// A vendor's error body kept as it came but for its message, when the
/// upstream speaks the client's own API; null when it doesn't or the body
/// isn't an error in that shape.
pub fn keptError(
    allocator: std.mem.Allocator,
    client: ir.Protocol,
    upstream: ir.Protocol,
    body: []const u8,
    content_type: []const u8,
    status: u16,
    msg: []const u8,
) ?Kept {
    const shape = shapeOf(client);
    if (shape == .none or shapeOf(upstream) != shape) return null;
    if (!(std.json.validate(allocator, body) catch false)) return null;
    const root = parseJson(allocator, body) orelse return null;
    if (root != .object) return null;
    const error_value = root.object.get("error") orelse return null;
    if (error_value != .object) return null;
    const message_value = error_value.object.get("message") orelse return null;
    if (message_value != .string) return null;
    const said = message_value.string;
    var text = msg;
    if (text.len == 0) {
        const fallback = statusLineFor(allocator, status);
        text = apiError(allocator, body, fallback) catch said;
    }
    var out = body;
    if (!std.mem.eql(u8, text, said)) {
        const quoted = std.json.Stringify.valueAlloc(allocator, text, .{}) catch return null;
        out = setErrorField(allocator, body, "message", quoted);
    }
    const ct = if (containsIgnoreCase(content_type, "json")) content_type else "application/json";
    return .{ .status = status, .body = out, .content_type = ct };
}

/// An error in the client's shape, as Magpie's `writeErrorAs` writes it.
pub fn errorBodyAs(
    allocator: std.mem.Allocator,
    proto: ir.Protocol,
    status: u16,
    typ: []const u8,
    msg: []const u8,
    code: ?[]const u8,
    param: ?[]const u8,
) ![]const u8 {
    // Gemini's shape, the one that writes the status into the body, isn't a
    // client protocol cabz answers in yet (the four-protocol surface is M3).
    _ = status;
    switch (proto) {
        .anthropic => return util.errorBody(allocator, typ, msg),
        .chat, .responses => {
            var error_object: std.json.ObjectMap = .empty;
            try ir.put(&error_object, allocator, "message", .{ .string = msg });
            try ir.put(&error_object, allocator, "type", .{ .string = typ });
            try ir.put(&error_object, allocator, "code", if (code) |c| .{ .string = c } else .null);
            try ir.put(&error_object, allocator, "param", if (param) |p| .{ .string = p } else .null);
            var root: std.json.ObjectMap = .empty;
            try ir.put(&root, allocator, "error", .{ .object = error_object });
            return ir.stringify(allocator, .{ .object = root });
        },
    }
}

pub const VendorFields = struct {
    code: ?[]const u8 = null,
    param: ?[]const u8 = null,
};

/// The vendor's string code and param, for an OpenAI-shaped answer that
/// keeps them.
pub fn vendorFields(allocator: std.mem.Allocator, body: []const u8) VendorFields {
    const root = parseJson(allocator, body) orelse return .{};
    if (root != .object) return .{};
    const error_value = root.object.get("error") orelse return .{};
    if (error_value != .object) return .{};
    var fields: VendorFields = .{};
    const code = stringOf(error_value.object.get("code"));
    if (code.len > 0) fields.code = code;
    const param = stringOf(error_value.object.get("param"));
    if (param.len > 0) fields.param = param;
    return fields;
}

// ── what an error says of itself, and what a stream event is ────────────

/// How vendors say "out of quota" or "slow down" when the status doesn't
/// (Magpie's `quotaWords`, narrowed to whole words a Zig scan can find).
fn quotaWords(msg: []const u8) bool {
    if (containsIgnoreCase(msg, "quota") or containsIgnoreCase(msg, "insufficient") or
        containsIgnoreCase(msg, "balance") or containsIgnoreCase(msg, "credit") or
        containsIgnoreCase(msg, "billing") or containsIgnoreCase(msg, "budget") or
        containsIgnoreCase(msg, "exceeded") or containsIgnoreCase(msg, "rate limit") or
        containsIgnoreCase(msg, "rate_limit") or containsIgnoreCase(msg, "usage limit") or
        containsIgnoreCase(msg, "usage_limit") or containsIgnoreCase(msg, "too many requests") or
        containsIgnoreCase(msg, "overloaded"))
    {
        return true;
    }
    return std.mem.find(u8, msg, "余额") != null or std.mem.find(u8, msg, "额度") != null or
        std.mem.find(u8, msg, "欠费") != null or std.mem.find(u8, msg, "限流") != null or
        std.mem.find(u8, msg, "频率") != null or std.mem.find(u8, msg, "频繁") != null or
        std.mem.find(u8, msg, "速率") != null or std.mem.find(u8, msg, "套餐") != null or
        std.mem.find(u8, msg, "用量") != null or std.mem.find(u8, msg, "上限") != null;
}

/// The `creditWords` regex `streamStatus` reads: the account's money.
fn streamCreditWords(msg: []const u8) bool {
    if (containsIgnoreCase(msg, "balance") or containsIgnoreCase(msg, "credit") or
        containsIgnoreCase(msg, "billing") or containsIgnoreCase(msg, "payment") or
        containsIgnoreCase(msg, "arrear") or containsIgnoreCase(msg, "overdue") or
        containsIgnoreCase(msg, "suspended") or containsIgnoreCase(msg, "insufficient"))
    {
        return true;
    }
    if (std.mem.find(u8, msg, "余额") != null or std.mem.find(u8, msg, "欠费") != null or
        std.mem.find(u8, msg, "充值") != null) return true;
    if (std.mem.find(u8, msg, "账户")) |at| {
        const after = msg[at + "账户".len ..];
        if (std.mem.find(u8, after, "不足") != null or std.mem.find(u8, after, "停") != null) return true;
    }
    return false;
}

/// Whether a limit is on how fast, not on the account's money.
fn minuteRate(msg: []const u8) bool {
    return containsIgnoreCase(msg, "rate limit") or containsIgnoreCase(msg, "rate_limit") or
        containsIgnoreCase(msg, "per minute") or containsIgnoreCase(msg, "per hour") or
        containsIgnoreCase(msg, "per day") or containsIgnoreCase(msg, "tpm") or
        containsIgnoreCase(msg, "rpm") or containsIgnoreCase(msg, "throttl") or
        containsIgnoreCase(msg, "too many requests") or
        std.mem.find(u8, msg, "速率") != null or std.mem.find(u8, msg, "限流") != null or
        std.mem.find(u8, msg, "并发") != null;
}

/// Whether an error is in Magpie's own words, not an upstream's.
fn magpieSaid(msg: []const u8) bool {
    return std.mem.find(u8, msg, "magpie ended this reply") != null or
        std.mem.find(u8, msg, empty_reply) != null or
        std.mem.find(u8, msg, relooped_error) != null;
}

/// A subset of Magpie's `tooLong`: the phrases its stream classification
/// must tell apart from quota words. The full regex and its vendor rows
/// are the M3 remainder.
fn tooLong(status: u16, msg: []const u8) bool {
    if (status < 400 or status >= 500 or status == 429) return false;
    const m = msg;
    if (containsIgnoreCase(m, "max_tokens") or containsIgnoreCase(m, "max_output_tokens") or
        containsIgnoreCase(m, "max_completion_tokens")) return false;
    if (containsIgnoreCase(m, "rate limit") or containsIgnoreCase(m, "rate_limit") or
        containsIgnoreCase(m, "per minute") or containsIgnoreCase(m, "please wait") or
        containsIgnoreCase(m, "try again later") or containsIgnoreCase(m, "throttl") or
        std.mem.find(u8, m, "速率") != null or std.mem.find(u8, m, "频繁") != null or
        std.mem.find(u8, m, "频率") != null or std.mem.find(u8, m, "限流") != null or
        std.mem.find(u8, m, "并发") != null or std.mem.find(u8, m, "稍后") != null)
    {
        return false;
    }
    return containsIgnoreCase(m, "context_length_exceeded") or
        containsIgnoreCase(m, "prompt is too long") or
        containsIgnoreCase(m, "input is too long") or
        containsIgnoreCase(m, "maximum context length") or
        containsIgnoreCase(m, "too many tokens") or
        containsIgnoreCase(m, "context window") or
        containsIgnoreCase(m, "context length") or
        std.mem.find(u8, m, "上下文") != null or
        std.mem.find(u8, m, "内容太长") != null or
        std.mem.find(u8, m, "输入太长") != null;
}

fn quotaSaid(msg: []const u8) bool {
    return quotaWords(msg) and !tooLong(400, msg);
}

/// The status an error in a stream stands for, as a vendor would have
/// answered it before streaming (Magpie's `streamStatus`).
pub fn streamStatus(msg: []const u8) u16 {
    if (containsIgnoreCase(msg, "Claude Code's interactive mode, on in Settings")) return 502;
    if (tooLong(400, msg)) return 400;
    if (containsIgnoreCase(msg, "overloaded")) return 529;
    if (streamCreditWords(msg) and !containsIgnoreCase(msg, "rate")) return 402;
    if (containsIgnoreCase(msg, "rate_limit") or containsIgnoreCase(msg, "rate limit") or
        containsIgnoreCase(msg, "too many") or quotaSaid(msg)) return 429;
    if (containsIgnoreCase(msg, "invalid") or containsIgnoreCase(msg, "context_length") or
        containsIgnoreCase(msg, "too long")) return 400;
    return 502;
}

/// The status an error names for itself: a number 400-599 on its `status`
/// or `code` member (a string code is the vendor's own), else the status
/// its words name as "(HTTP 503)". 0 when none.
fn namedStatusOf(value: std.json.Value) u16 {
    switch (value) {
        .string => |said| {
            if (magpieSaid(said) or tooLong(400, said)) return 0;
            return textStatus(said);
        },
        .object => |object| {
            const msg = stringOf(object.get("message"));
            if (magpieSaid(msg) or tooLong(400, msg)) return 0;
            for ([_][]const u8{ "status", "code" }) |key| {
                if (numericStatus(object.get(key))) |n| return n;
            }
            return textStatus(msg);
        },
        else => return 0,
    }
}

fn numericStatus(value: ?std.json.Value) ?u16 {
    const v = value orelse return null;
    switch (v) {
        .integer => |n| {
            if (n >= 400 and n < 600) return @intCast(n);
            return null;
        },
        .number_string => |s| {
            if (s.len == 0 or s[0] < '0' or s[0] > '9') return null;
            const n = std.fmt.parseInt(i64, s, 10) catch return null;
            if (n >= 400 and n < 600) return @intCast(n);
            return null;
        },
        else => return null,
    }
}

/// The status an error's words name as one: "(HTTP 503)" or "（HTTP 503）".
fn textStatus(msg: []const u8) u16 {
    if (magpieSaid(msg) or tooLong(400, msg)) return 0;
    var i: usize = 0;
    while (i < msg.len) : (i += 1) {
        if (msg[i] != '(' and msg[i] != '（') continue;
        var at = i + 1;
        while (at < msg.len and isWhitespace(msg[at])) at += 1;
        if (at + 4 > msg.len or !std.ascii.eqlIgnoreCase(msg[at .. at + 4], "HTTP")) continue;
        at += 4;
        while (at < msg.len and isWhitespace(msg[at])) at += 1;
        const digits_start = at;
        while (at < msg.len and msg[at] >= '0' and msg[at] <= '9') at += 1;
        if (at - digits_start != 3) continue;
        const n = std.fmt.parseInt(u16, msg[digits_start..at], 10) catch continue;
        while (at < msg.len and isWhitespace(msg[at])) at += 1;
        if (at >= msg.len or (msg[at] != ')' and msg[at] != '）')) continue;
        if (n == 429 or (n >= 500 and n < 600)) return n;
    }
    return 0;
}

pub const StreamKind = enum {
    content,
    lead,
    failure,
    refused,
    buffering,
    thinking,
    empty_end,
};

pub const StreamEvent = struct {
    kind: StreamKind,
    status: u16 = 0,
    message: []const u8 = "",
};

/// How vendors say their safety filter stopped a reply (Magpie's
/// `filterReasons`).
fn filterReason(code: []const u8) ?[]const u8 {
    const pairs = [_][2][]const u8{
        .{ "refusal", "refusal" },
        .{ "content_filter", "content_filter" },
        .{ "content_policy_violation", "content_filter" },
        .{ "content_policy_rejected", "content_policy_rejected" },
        .{ "content_check_rejected", "content_filter" },
        .{ "content_check_error", "content_filter" },
        .{ "censorship_blocked", "censorship_blocked" },
        .{ "sensitive", "sensitive" },
        .{ "data_inspection_failed", "data_inspection_failed" },
        .{ "DataInspectionFailed", "data_inspection_failed" },
        .{ "SAFETY", "safety" },
        .{ "PROHIBITED_CONTENT", "safety" },
        .{ "BLOCKLIST", "safety" },
        .{ "SPII", "safety" },
        .{ "IMAGE_SAFETY", "safety" },
    };
    for (pairs) |pair| {
        if (std.mem.eql(u8, code, pair[0])) return pair[1];
    }
    return null;
}

/// A refusal's note, "safety filter: <reason>".
fn refusedNote(allocator: std.mem.Allocator, reason: []const u8) []const u8 {
    return std.fmt.allocPrint(allocator, "safety filter: {s}", .{reason}) catch "";
}

fn refusedEvent(allocator: std.mem.Allocator, reason: []const u8) StreamEvent {
    return .{ .kind = .refused, .status = refused_status, .message = refusedNote(allocator, reason) };
}

/// Whether a reply part is reasoning, said or not yet.
fn partThought(part: std.json.Value) bool {
    if (part != .object) return false;
    const typ = stringOf(part.object.get("type"));
    return std.mem.eql(u8, typ, "thinking") or std.mem.eql(u8, typ, "redacted_thinking") or
        std.mem.eql(u8, typ, "summary_text") or std.mem.eql(u8, typ, "reasoning_text") or
        std.mem.eql(u8, typ, "reasoning");
}

/// Whether a reply part says anything an agent would show or act on.
fn partSaid(part: std.json.Value) bool {
    if (part != .object) return false;
    const typ = stringOf(part.object.get("type"));
    if (std.mem.eql(u8, typ, "text") or std.mem.eql(u8, typ, "output_text") or
        std.mem.eql(u8, typ, "summary_text") or std.mem.eql(u8, typ, "reasoning_text"))
    {
        return stringOf(part.object.get("text")).len > 0;
    }
    if (std.mem.eql(u8, typ, "thinking")) return stringOf(part.object.get("thinking")).len > 0;
    if (std.mem.eql(u8, typ, "redacted_thinking")) return false;
    if (std.mem.eql(u8, typ, "message")) {
        if (part.object.get("content")) |content| {
            if (content == .array) {
                for (content.array.items) |c| {
                    if (stringOf(getField(c, "text")).len > 0) return true;
                    if (stringOf(getField(c, "refusal")).len > 0) return true;
                }
            }
        }
        return false;
    }
    if (std.mem.eql(u8, typ, "reasoning")) {
        if (part.object.get("summary")) |summary| {
            if (summary == .array) {
                for (summary.array.items) |c| {
                    if (stringOf(getField(c, "text")).len > 0) return true;
                }
            }
        }
        if (part.object.get("content")) |content| {
            if (content == .array) {
                for (content.array.items) |c| {
                    if (stringOf(getField(c, "text")).len > 0) return true;
                }
            }
        }
        return false;
    }
    return std.mem.find(u8, typ, "call") != null or std.mem.find(u8, typ, "tool") != null or
        std.mem.startsWith(u8, typ, "mcp_");
}

fn anthropicDeltaThinks(delta: std.json.Value) bool {
    if (delta != .object) return false;
    return std.mem.eql(u8, stringOf(delta.object.get("type")), "thinking_delta") and
        stringOf(delta.object.get("thinking")).len > 0;
}

fn anthropicDeltaSays(delta: std.json.Value) bool {
    if (delta != .object) return true; // not a delta this reads
    const typ = stringOf(delta.object.get("type"));
    if (std.mem.eql(u8, typ, "text_delta")) return stringOf(delta.object.get("text")).len > 0;
    if (std.mem.eql(u8, typ, "thinking_delta")) return stringOf(delta.object.get("thinking")).len > 0;
    if (std.mem.eql(u8, typ, "signature_delta")) return false;
    return true;
}

fn endsEmptyAnthropic(stop: []const u8) bool {
    return std.mem.eql(u8, stop, "end_turn") or std.mem.eql(u8, stop, "stop_sequence") or
        std.mem.eql(u8, stop, "tool_use");
}

fn endsEmptyChat(fin: []const u8) bool {
    return fin.len > 0 and !std.mem.eql(u8, fin, "length") and !std.mem.eql(u8, fin, "error") and
        filterReason(fin) == null;
}

fn endsEmptyGemini(fin: []const u8) bool {
    return std.mem.eql(u8, fin, "STOP");
}

/// Whether a Responses reply named its output as carrying nothing.
fn outputEmpty(value: ?std.json.Value) bool {
    const v = value orelse return false;
    return v == .null or (v == .array and v.array.items.len == 0);
}

fn numberField(value: ?std.json.Value) i64 {
    const v = value orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch 0,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

/// Whether a usage counted no token at all (`uncounted` over `rUsage`).
fn usageUncounted(usage: std.json.Value) bool {
    if (usage != .object) return false;
    const input = numberField(usage.object.get("input_tokens"));
    const details = usage.object.get("input_tokens_details");
    var cached: i64 = 0;
    var cache_write: i64 = 0;
    if (details) |d| {
        if (d == .object) {
            cached = numberField(d.object.get("cached_tokens"));
            cache_write = numberField(d.object.get("cache_write_tokens"));
        }
    }
    const output = numberField(usage.object.get("output_tokens"));
    const prompt = @max(input - cached - cache_write, 0);
    return prompt + output + cached + cache_write == 0;
}

/// Whether an event, past the cases `streamEvent` tells apart, carries a
/// reply or ends it (Magpie's `replyEvent`).
fn replyEvent(typ: []const u8) bool {
    if (std.mem.eql(u8, typ, "content_block_start") or std.mem.eql(u8, typ, "content_block_delta") or
        std.mem.eql(u8, typ, "message_delta") or std.mem.eql(u8, typ, "message_stop") or
        std.mem.eql(u8, typ, "response.completed") or std.mem.eql(u8, typ, "response.incomplete") or
        std.mem.eql(u8, typ, "response.done")) return true;
    if (!std.mem.startsWith(u8, typ, "response.")) return false;
    const rest = typ["response.".len..];
    for ([_][]const u8{ "output_text.", "refusal.", "output_item.", "content_part.", "audio", "output_audio" }) |p| {
        if (std.mem.startsWith(u8, rest, p)) return true;
    }
    return std.mem.find(u8, rest, "_call") != null or std.mem.startsWith(u8, rest, "mcp_");
}

fn bodyHasKey(value: std.json.Value, key: []const u8) bool {
    return switch (value) {
        .object => |object| object.get(key) != null,
        else => false,
    };
}

fn stringifyValue(allocator: std.mem.Allocator, value: std.json.Value) []const u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{}) catch "";
}

fn isStringValue(value: ?std.json.Value, want: []const u8) bool {
    const v = value orelse return false;
    return v == .string and std.mem.eql(u8, v.string, want);
}

/// What one server-sent event of a reply is: a lead-in, content, a refusal,
/// or the vendor's error with the status it stands for. Ported from
/// Magpie's `streamEvent` for the frames of the three APIs cabz reads.
pub fn streamEvent(allocator: std.mem.Allocator, event: []const u8) StreamEvent {
    var name: []const u8 = "";
    var data = std.ArrayList(u8).empty;
    defer data.deinit(allocator);
    var rest = event;
    while (rest.len > 0) {
        const newline = std.mem.findScalar(u8, rest, '\n');
        const line_end = newline orelse rest.len;
        var line = rest[0..line_end];
        rest = if (newline) |n| rest[n + 1 ..] else rest[rest.len..];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (std.mem.startsWith(u8, line, "event:")) {
            name = trim(line["event:".len..]);
        } else if (std.mem.startsWith(u8, line, "data:")) {
            data.appendSlice(allocator, trim(line["data:".len..])) catch return .{ .kind = .content };
        }
    }
    if (name.len == 0 and data.items.len == 0) return .{ .kind = .lead };

    const root = parseJson(allocator, data.items) orelse return .{ .kind = .content };
    if (root == .null) return .{ .kind = .lead }; // Go's zero value: nothing either way
    if (root != .object) return .{ .kind = .content };

    const type_value = root.object.get("type");
    const typ = if (stringOf(type_value).len > 0) stringOf(type_value) else name;

    var error_value: ?std.json.Value = null;
    var response_value: ?std.json.Value = null;
    if (root.object.get("response")) |response| {
        if (response == .object) {
            response_value = response;
            if (response.object.get("error")) |e| {
                if (e != .null) error_value = e;
            }
        } else if (response != .null) {
            return .{ .kind = .content }; // Go's struct decode would fail
        }
    }
    if (error_value == null) {
        if (root.object.get("error")) |e| {
            if (e != .null) error_value = e;
        }
    }
    const top_message = stringOf(root.object.get("message"));

    const is_error_type = std.mem.eql(u8, typ, "error") or std.mem.eql(u8, typ, "response.failed");
    if (is_error_type or error_value != null) {
        const raw_text = if (error_value) |e| stringifyValue(allocator, e) else stringifyValue(allocator, root);
        var msg = raw_text;
        if (top_message.len > 0) {
            msg = std.fmt.allocPrint(allocator, "{s} {s}", .{ raw_text, top_message }) catch raw_text;
        }
        var status: u16 = 0;
        if (error_value) |e| status = namedStatusOf(e);
        if (status == 0) status = streamStatus(msg);
        return .{ .kind = .failure, .status = status, .message = msg };
    }

    // reasoning, before a word of the reply: held with it, and longer
    if ((std.mem.eql(u8, typ, "content_block_start") and partThought(partOf(root, "content_block"))) or
        (std.mem.eql(u8, typ, "content_block_delta") and anthropicDeltaThinks(partOf(root, "delta"))) or
        ((std.mem.eql(u8, typ, "response.output_item.added") or std.mem.eql(u8, typ, "response.output_item.done")) and partThought(partOf(root, "item"))) or
        ((std.mem.eql(u8, typ, "response.reasoning_summary_part.added") or std.mem.eql(u8, typ, "response.reasoning_summary_part.done")) and partThought(partOf(root, "part"))) or
        std.mem.eql(u8, typ, "response.reasoning_summary_text.delta") or std.mem.eql(u8, typ, "response.reasoning_text.delta") or
        std.mem.eql(u8, typ, "response.reasoning_summary_text.done") or std.mem.eql(u8, typ, "response.reasoning_text.done"))
    {
        return .{ .kind = .thinking };
    }

    // what only frames a reply, before anything is said in it
    if ((std.mem.eql(u8, typ, "content_block_start") and !partSaid(partOf(root, "content_block"))) or
        std.mem.eql(u8, typ, "content_block_stop") or
        (std.mem.eql(u8, typ, "content_block_delta") and !anthropicDeltaSays(partOf(root, "delta"))) or
        (std.mem.eql(u8, typ, "response.output_item.added") and !partSaid(partOf(root, "item"))) or
        (std.mem.eql(u8, typ, "response.output_item.done") and !partSaid(partOf(root, "item"))) or
        (std.mem.eql(u8, typ, "response.content_part.added") and !partSaid(partOf(root, "part"))) or
        (std.mem.eql(u8, typ, "response.content_part.done") and !partSaid(partOf(root, "part"))) or
        (std.mem.eql(u8, typ, "response.reasoning_summary_part.added") and !partSaid(partOf(root, "part"))) or
        (std.mem.eql(u8, typ, "response.reasoning_summary_part.done") and !partSaid(partOf(root, "part"))) or
        ((std.mem.eql(u8, typ, "response.output_text.delta") or std.mem.eql(u8, typ, "response.reasoning_summary_text.delta") or std.mem.eql(u8, typ, "response.reasoning_text.delta")) and
            isStringValue(root.object.get("delta"), "")) or
        ((std.mem.eql(u8, typ, "response.output_text.done") or std.mem.eql(u8, typ, "response.reasoning_summary_text.done") or std.mem.eql(u8, typ, "response.reasoning_text.done")) and
            isStringValue(root.object.get("text"), "")))
    {
        return .{ .kind = .lead };
    }

    if (std.mem.eql(u8, typ, "message_delta")) {
        if (root.object.get("delta")) |delta| {
            if (delta == .object) {
                const stop = stringOf(delta.object.get("stop_reason"));
                if (std.mem.eql(u8, stop, "refusal")) return refusedEvent(allocator, stop);
                if (endsEmptyAnthropic(stop)) return .{ .kind = .empty_end };
            }
        }
    }

    if (std.mem.eql(u8, typ, "response.incomplete") or
        (std.mem.eql(u8, typ, "response.completed") and response_value != null and
            std.mem.eql(u8, stringOf(response_value.?.object.get("status")), "incomplete")))
    {
        if (response_value) |response| {
            if (response.object.get("incomplete_details")) |details| {
                if (details == .object) {
                    if (filterReason(stringOf(details.object.get("reason")))) |reason| {
                        return refusedEvent(allocator, reason);
                    }
                }
            }
        }
    }

    if (std.mem.eql(u8, typ, "response.completed") and response_value != null) {
        const response = response_value.?;
        const status = stringOf(response.object.get("status"));
        if (!std.mem.eql(u8, status, "incomplete")) {
            const usage = response.object.get("usage");
            if (outputEmpty(response.object.get("output")) and usage != null and usage.? == .object and
                usageUncounted(usage.?))
            {
                return .{ .kind = .failure, .status = streamStatus(empty_completed), .message = empty_completed };
            }
        }
        if (std.mem.eql(u8, status, "completed")) return .{ .kind = .empty_end };
    }

    if (typ.len == 0) {
        if (root.object.get("choices")) |choices| {
            if (choices != .array) return .{ .kind = .content };
            var thinks = false;
            for (choices.array.items) |choice| {
                if (choice != .object) return .{ .kind = .content };
                if (choice.object.get("delta")) |delta| {
                    if (delta != .object) return .{ .kind = .content };
                    var it = delta.object.iterator();
                    while (it.next()) |entry| {
                        const key = entry.key_ptr.*;
                        const value = entry.value_ptr.*;
                        if (std.mem.eql(u8, key, "role")) continue;
                        if (value == .null) continue;
                        if (value == .string and value.string.len == 0) continue;
                        if (!std.mem.eql(u8, key, "reasoning_content") and !std.mem.eql(u8, key, "reasoning")) {
                            return .{ .kind = .content };
                        }
                        thinks = true;
                    }
                }
                const finish_value = choice.object.get("finish_reason");
                if (thinks and (finish_value == null or finish_value.? == .null)) continue;
                if (finish_value) |f| {
                    if (f != .null) {
                        if (f != .string) return .{ .kind = .content };
                        const fin = f.string;
                        if (filterReason(fin)) |reason| return refusedEvent(allocator, reason);
                        if (std.mem.eql(u8, fin, "error")) {
                            return .{ .kind = .failure, .status = streamStatus(finish_failed), .message = finish_failed };
                        }
                        if (!thinks and endsEmptyChat(fin)) return .{ .kind = .empty_end };
                        return .{ .kind = .content };
                    }
                }
            }
            if (thinks) return .{ .kind = .thinking };
            return .{ .kind = .lead };
        }
        if (root.object.get("candidates")) |candidates| {
            if (candidates != .array) return .{ .kind = .content };
            var thinks = false;
            if (root.object.get("promptFeedback")) |feedback| {
                if (feedback == .object) {
                    if (filterReason(stringOf(feedback.object.get("blockReason")))) |reason| {
                        return refusedEvent(allocator, reason);
                    }
                }
            }
            for (candidates.array.items) |candidate| {
                if (candidate != .object) return .{ .kind = .content };
                if (candidate.object.get("content")) |content| {
                    if (content == .object) {
                        if (content.object.get("parts")) |parts| {
                            if (parts == .array) {
                                for (parts.array.items) |p| {
                                    if (p != .object) return .{ .kind = .content };
                                    const text = stringOf(p.object.get("text"));
                                    const thought = p.object.get("thought");
                                    if (thought != null and thought.? == .bool and thought.?.bool and text.len > 0) {
                                        thinks = true;
                                        continue;
                                    }
                                    if (text.len > 0 or !bodyHasKey(p, "text")) return .{ .kind = .content };
                                }
                            }
                        }
                    }
                }
                const fin = stringOf(candidate.object.get("finishReason"));
                if (filterReason(fin)) |reason| return refusedEvent(allocator, reason);
                if (!thinks and endsEmptyGemini(fin)) return .{ .kind = .empty_end };
                if (fin.len > 0) return .{ .kind = .content };
            }
            if (thinks) return .{ .kind = .thinking };
            return .{ .kind = .lead };
        }
        if (root.object.get("promptFeedback")) |feedback| {
            if (feedback == .object) {
                if (filterReason(stringOf(feedback.object.get("blockReason")))) |reason| {
                    return refusedEvent(allocator, reason);
                }
            }
        }
    }

    if (std.mem.eql(u8, typ, "ping") or std.mem.eql(u8, typ, "message_start") or
        std.mem.eql(u8, typ, "response.created") or std.mem.eql(u8, typ, "response.in_progress") or
        std.mem.eql(u8, typ, "response.queued")) return .{ .kind = .lead };
    if (std.mem.eql(u8, typ, "response.metadata")) {
        if (std.mem.find(u8, data.items, "\"safety_buffering\"") != null) return .{ .kind = .buffering };
        return .{ .kind = .lead };
    }
    if (std.mem.startsWith(u8, typ, "codex.")) return .{ .kind = .lead };
    if (replyEvent(typ)) return .{ .kind = .content };
    return .{ .kind = .lead };
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

const stub_429 =
    \\{
    \\  "error": {
    \\    "message": "stub: rate limited",
    \\    "type": "rate_limit_error",
    \\    "code": "rate_limit_exceeded"
    \\  }
    \\}
;

test "the vendor's message is read from every shape" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("stub: rate limited", try apiError(arena, stub_429, "429 Too Many Requests"));
    try testing.expectEqualStrings("plain words", try apiError(arena, "{\"error\":\"plain words\"}", ""));
    try testing.expectEqualStrings("detail words", try apiError(arena, "{\"detail\":{\"message\":\"detail words\"}}", ""));
    try testing.expectEqualStrings("detail text", try apiError(arena, "{\"detail\":\"detail text\"}", ""));
    try testing.expectEqualStrings("first error", try apiError(arena, "{\"errors\":[{\"message\":\"first error\"}]}", ""));
    try testing.expectEqualStrings("top message", try apiError(arena, "{\"message\":\"top message\"}", ""));
    try testing.expectEqualStrings("tencent msg", try apiError(arena, "{\"code\":1,\"msg\":\"tencent msg\"}", ""));
    try testing.expectEqualStrings(
        "Bad Request (invalid_request_error, bad_param)",
        try apiError(arena, "{\"error\":{\"message\":\"Bad Request\",\"type\":\"invalid_request_error\",\"code\":\"bad_param\"}}", ""),
    );
    const empty = try apiError(arena, "", "403 Forbidden");
    try testing.expect(std.mem.endsWith(u8, empty, NoDetails));
    try testing.expectEqualStrings("wrapped by a proxy", try apiError(arena, "", "wrapped by a proxy"));
}

test "a web page says what it is" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const page = "<!DOCTYPE html><html><head><title>Blocked &amp; banned</title></head><body>no</body></html>";
    try testing.expectEqualStrings(
        "a web page, not an API reply: “Blocked & banned”",
        try apiError(arena, page, ""),
    );
    try testing.expectEqualStrings(
        "502 Bad Gateway: a web page, not an API reply: “Blocked & banned”",
        try apiError(arena, page, "502 Bad Gateway"),
    );
}

test "upstream told puts the provider's name, words and status on one line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const msg = try providerError(arena, "Stub Anthropic", "429 Too Many Requests", stub_429);
    try testing.expectEqualStrings("Stub Anthropic: stub: rate limited", msg);
    try testing.expectEqualStrings(
        "Stub Anthropic: stub: rate limited (HTTP 429, rate_limit_exceeded)",
        try upstreamTold(arena, "Stub Anthropic", 429, "", stub_429, msg),
    );
    try testing.expectEqualStrings(
        "Stub Anthropic: stub: rate limited",
        try providerError(arena, "Stub Anthropic", "", "{\"error\":{\"message\":\"Stub Anthropic: stub: rate limited\"}}"),
    );
    try testing.expectEqualStrings(
        "Stub Anthropic: nope (HTTP 429)",
        try upstreamTold(arena, "Stub Anthropic", 429, "", "{\"error\":{\"message\":\"nope\",\"code\":429}}", "Stub Anthropic: nope"),
    );
}

test "the message is spliced and every other byte kept" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = (keptError(arena, .anthropic, .anthropic, stub_429, "application/json", 429, "Stub Anthropic: stub: rate limited (HTTP 429, rate_limit_exceeded)")).?;
    try testing.expectEqual(@as(u16, 429), out.status);
    try testing.expectEqualStrings(
        \\{
        \\  "error": {
        \\    "message": "Stub Anthropic: stub: rate limited (HTTP 429, rate_limit_exceeded)",
        \\    "type": "rate_limit_error",
        \\    "code": "rate_limit_exceeded"
        \\  }
        \\}
    , out.body);
    try testing.expect(keptError(arena, .anthropic, .chat, stub_429, "application/json", 429, "x") == null);
    const chat = try errorBodyAs(arena, .chat, 429, "rate_limit_error", "x", "rate_limit_exceeded", null);
    try testing.expect(std.mem.find(u8, chat, "\"message\":\"x\"") != null);
    try testing.expect(std.mem.find(u8, chat, "\"code\":\"rate_limit_exceeded\"") != null);
}

test "an error event names what it fails as" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const anthropic_error = "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"stub: stream failed\"}}\n\n";
    const anthropic_event = streamEvent(arena, anthropic_error);
    switch (anthropic_event.kind) {
        .failure => {
            try testing.expectEqual(@as(u16, 502), anthropic_event.status);
            try testing.expect(std.mem.find(u8, anthropic_event.message, "stub: stream failed") != null);
        },
        else => return error.TestUnexpectedResult,
    }
    const rate = "data: {\"error\":{\"message\":\"rate limit reached\",\"type\":\"rate_limit_error\"}}\n\n";
    const rate_event = streamEvent(arena, rate);
    switch (rate_event.kind) {
        .failure => try testing.expectEqual(@as(u16, 429), rate_event.status),
        else => return error.TestUnexpectedResult,
    }
    const named = "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"permission_error\",\"status\":403,\"message\":\"no\"}}\n\n";
    const named_event = streamEvent(arena, named);
    switch (named_event.kind) {
        .failure => try testing.expectEqual(@as(u16, 403), named_event.status),
        else => return error.TestUnexpectedResult,
    }
    const cases = [_]struct { event: []const u8, want: StreamKind }{
        .{ .event = ": keepalive\n", .want = .lead },
        .{ .event = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"role\":\"assistant\"}}\n\n", .want = .lead },
        .{ .event = "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n", .want = .lead },
        .{ .event = "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}\n\n", .want = .content },
        .{ .event = "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"x\"}}\n\n", .want = .lead },
        .{ .event = "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}\n\n", .want = .lead },
        .{ .event = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n", .want = .content },
        .{ .event = "data: {\"choices\":[{\"delta\":{\"content\":\"\"},\"finish_reason\":\"stop\"}]}\n\n", .want = .empty_end },
        .{ .event = "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"r\"}}\n\n", .want = .lead },
        .{ .event = "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"hi\"}\n\n", .want = .content },
        .{ .event = "event: response.reasoning_summary_text.delta\ndata: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"hm\"}\n\n", .want = .thinking },
        .{ .event = "data: [DONE]\n\n", .want = .content },
    };
    for (cases) |case| {
        const got = streamEvent(arena, case.event);
        try testing.expectEqual(case.want, got.kind);
    }
}
