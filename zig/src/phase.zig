//! A Responses reply's assistant messages say their phase (Magpie
//! `internal/gateway/phase.go`): "commentary" for what was said on the way
//! (before a call), "final_answer" for the message that ends the turn. A
//! message's phase is known only from what follows it; a reply cut short
//! guesses no final answer, and a phase the upstream wrote is kept.
//!
//! A relayed reply's output_text parts also carry their annotations list,
//! empty or not, as OpenAI's own replies do (Magpie `output_text_shape.go`):
//! the AI SDK refuses a whole reply without it.
//!
//! A stream holds a message's `output_item.done` — with whatever follows —
//! until the next item that isn't reasoning (commentary) or the reply's end
//! (final answer); a reply that isn't a stream is held whole and gone
//! through at the end.

const std = @import("std");
const member = @import("member.zig");

const phase_commentary = "commentary";
const phase_final = "final_answer";

/// How many events may wait behind a message whose phase isn't known yet;
/// past it they go on, and the message without a phase.
const held_most = 512;

const type_path = [_][]const u8{"type"};
const item_type_path = [_][]const u8{ "item", "type" };
const item_role_path = [_][]const u8{ "item", "role" };
const item_phase_path = [_][]const u8{ "item", "phase" };

/// The unescaped string at a dotted path of a JSON object, "" for none.
/// Read in place, as Magpie reads it with gjson.
fn pathString(json: []const u8, path: []const []const u8) []const u8 {
    const span = member.findByPath(json, 0, path) orelse return "";
    return json[span.start + 1 .. span.end - 1];
}

/// An assistant message with no phase of its own.
fn isUnphased(item: *const std.json.Value) bool {
    if (item.* != .object) return false;
    const object = &item.object;
    const typ = object.get("type") orelse return false;
    if (typ != .string or !std.mem.eql(u8, typ.string, "message")) return false;
    if (object.get("role")) |role| {
        if (role != .string or !std.mem.eql(u8, role.string, "assistant")) return false;
    }
    if (object.get("phase")) |phase| {
        if (phase == .string and phase.string.len > 0) return false;
    }
    return true;
}

fn setPhase(allocator: std.mem.Allocator, item: *std.json.Value, phase: []const u8) !void {
    if (item.* == .object) try item.object.put(allocator, "phase", .{ .string = phase });
}

/// Give each assistant message in `output` its phase; true when any was
/// given. `done` is whether the reply ended completed: only then is the
/// last message the final answer.
pub fn phaseOutput(allocator: std.mem.Allocator, output: *std.json.Array, done: bool) !bool {
    // The last item that isn't reasoning: the message that would end the
    // turn. A non-object item never counts, as in Magpie's type assertion.
    var last: isize = -1;
    for (output.items, 0..) |*item, index| {
        const counts = switch (item.*) {
            .object => |object| blk: {
                const typ = object.get("type") orelse break :blk true;
                break :blk !(typ == .string and std.mem.eql(u8, typ.string, "reasoning"));
            },
            else => false,
        };
        if (counts) last = @intCast(index);
    }

    var changed = false;
    for (output.items, 0..) |*item, index| {
        if (!isUnphased(item)) continue;
        if (@as(isize, @intCast(index)) < last) {
            try setPhase(allocator, item, phase_commentary);
            changed = true;
        } else if (@as(isize, @intCast(index)) == last and done) {
            try setPhase(allocator, item, phase_final);
            changed = true;
        }
    }
    return changed;
}

// ── output_text parts carry their annotations ───────────────────────────

fn bareTextPart(part: *const std.json.Value) bool {
    if (part.* != .object) return false;
    const object = &part.object;
    const typ = object.get("type") orelse return false;
    if (typ != .string or !std.mem.eql(u8, typ.string, "output_text")) return false;
    const annotations = object.get("annotations") orelse return true;
    return annotations != .array;
}

fn bareTextItem(item: *const std.json.Value) bool {
    if (item.* != .object) return false;
    const object = &item.object;
    const typ = object.get("type") orelse return false;
    if (typ != .string or !std.mem.eql(u8, typ.string, "message")) return false;
    const content = object.get("content") orelse return false;
    if (content != .array) return false;
    for (content.array.items) |*part| {
        if (bareTextPart(part)) return true;
    }
    return false;
}

fn annotatePart(allocator: std.mem.Allocator, object: *std.json.ObjectMap) !bool {
    const typ = object.get("type") orelse return false;
    if (typ != .string or !std.mem.eql(u8, typ.string, "output_text")) return false;
    if (object.get("annotations")) |annotations| {
        if (annotations == .array) return false;
    }
    try object.put(allocator, "annotations", .{ .array = std.json.Array.init(allocator) });
    return true;
}

fn annotateItem(allocator: std.mem.Allocator, object: *std.json.ObjectMap) !bool {
    const typ = object.get("type") orelse return false;
    if (typ != .string or !std.mem.eql(u8, typ.string, "message")) return false;
    const content = object.getPtr("content") orelse return false;
    if (content.* != .array) return false;
    var changed = false;
    for (content.array.items) |*part| {
        if (part.* != .object) continue;
        if (try annotatePart(allocator, &part.object)) changed = true;
    }
    return changed;
}

/// Give a reply's output items their output_text parts' annotations list;
/// true when any was given.
fn annotateOutput(allocator: std.mem.Allocator, output: *std.json.Array) !bool {
    var changed = false;
    for (output.items) |*item| {
        if (item.* != .object) continue;
        if (try annotateItem(allocator, &item.object)) changed = true;
    }
    return changed;
}

/// A whole Responses reply with its messages' phases, or null when it is
/// no such reply or nothing changed.
pub fn phaseWhole(allocator: std.mem.Allocator, body: []const u8) !?[]const u8 {
    var root = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{
        .parse_numbers = false,
    }) catch return null;
    if (root != .object) return null;
    const object = &root.object;
    const object_type = object.get("object") orelse return null;
    if (object_type != .string or !std.mem.eql(u8, object_type.string, "response")) return null;
    const output = object.getPtr("output") orelse return null;
    if (output.* != .array) return null;
    const status = object.get("status");
    const done = status != null and status.? == .string and std.mem.eql(u8, status.?.string, "completed");
    const items = switch (output.*) {
        .array => |*array| array,
        else => return null,
    };
    const phased = try phaseOutput(allocator, items, done);
    const annotated = try annotateOutput(allocator, items);
    if (!phased and !annotated) return null;
    return std.json.Stringify.valueAlloc(allocator, root, .{}) catch null;
}

// ── relayed streams ─────────────────────────────────────────────────────

/// Where the first whole event in `bytes` ends (a blank line), or null.
pub fn eventEnd(bytes: []const u8) ?usize {
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 1) {
        if (bytes[i] != '\n') continue;
        if (bytes[i + 1] == '\n') return i + 2;
        if (bytes[i + 1] == '\r' and i + 2 < bytes.len and bytes[i + 2] == '\n') return i + 3;
    }
    return null;
}

/// An event's data, joined as SSE joins it.
pub fn eventData(allocator: std.mem.Allocator, ev: []const u8) ![]const u8 {
    var n: usize = 0;
    var first: []const u8 = "";
    var data: std.ArrayList(u8) = .empty;
    var rest = ev;
    while (rest.len > 0) {
        const newline = std.mem.findScalar(u8, rest, '\n');
        const line_end = newline orelse rest.len;
        var line = rest[0..line_end];
        rest = if (newline) |i| rest[i + 1 ..] else rest[rest.len..];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        var d = line["data:".len..];
        if (d.len > 0 and d[0] == ' ') d = d[1..];
        switch (n) {
            0 => first = d,
            1 => {
                try data.appendSlice(allocator, first);
                try data.append(allocator, '\n');
                try data.appendSlice(allocator, d);
            },
            else => {
                try data.append(allocator, '\n');
                try data.appendSlice(allocator, d);
            },
        }
        n += 1;
    }
    if (n == 1) return first;
    if (n == 0) return "";
    return data.items;
}

/// `ev` with its data lines put back as one data line.
fn withData(allocator: std.mem.Allocator, ev: []const u8, data: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var put = false;
    var rest = ev;
    while (rest.len > 0) {
        const newline = std.mem.findScalar(u8, rest, '\n');
        const line_end = if (newline) |i| i + 1 else rest.len;
        const line = rest[0..line_end];
        rest = rest[line_end..];
        var body: []const u8 = line;
        while (body.len > 0 and (body[body.len - 1] == '\n' or body[body.len - 1] == '\r')) {
            body = body[0 .. body.len - 1];
        }
        if (std.mem.startsWith(u8, body, "data:")) {
            if (!put) {
                try out.appendSlice(allocator, "data: ");
                try out.appendSlice(allocator, data);
                try out.appendSlice(allocator, line[body.len..]);
                put = true;
            }
            continue;
        }
        try out.appendSlice(allocator, line);
    }
    return out.items;
}

/// An event carrying a whole part or item, with the output_text part or
/// item it carries given its annotations; null when it carries none that
/// needed them.
fn annotatedEvent(allocator: std.mem.Allocator, typ: []const u8, data: []const u8) !?[]const u8 {
    const carries_item = std.mem.eql(u8, typ, "response.output_item.added") or
        std.mem.eql(u8, typ, "response.output_item.done");
    const carries_part = std.mem.eql(u8, typ, "response.content_part.added") or
        std.mem.eql(u8, typ, "response.content_part.done");
    if (!carries_item and !carries_part) return null;

    var root = std.json.parseFromSliceLeaky(std.json.Value, allocator, data, .{
        .parse_numbers = false,
    }) catch return null;
    if (root != .object) return null;
    const object = &root.object;
    if (carries_item) {
        const item = object.getPtr("item") orelse return null;
        if (!bareTextItem(item)) return null;
        if (item.* != .object) return null;
        if (!try annotateItem(allocator, &item.object)) return null;
    } else {
        const part = object.getPtr("part") orelse return null;
        if (!bareTextPart(part)) return null;
        if (part.* != .object) return null;
        if (!try annotatePart(allocator, &part.object)) return null;
    }
    return std.json.Stringify.valueAlloc(allocator, root, .{}) catch null;
}

/// An `output_item.done` event's data with its message given `phase`.
fn phasedEvent(
    allocator: std.mem.Allocator,
    data: []const u8,
    phase: []const u8,
) !?[]const u8 {
    var root = std.json.parseFromSliceLeaky(std.json.Value, allocator, data, .{
        .parse_numbers = false,
    }) catch return null;
    if (root != .object) return null;
    const item = root.object.getPtr("item") orelse return null;
    if (!isUnphased(item)) return null;
    if (item.* != .object) return null;
    try item.object.put(allocator, "phase", .{ .string = phase });
    return std.json.Stringify.valueAlloc(allocator, root, .{}) catch null;
}

fn join2(allocator: std.mem.Allocator, a: []const u8, b: []const u8) ![]const u8 {
    if (a.len == 0) return b;
    if (b.len == 0) return a;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, a);
    try out.appendSlice(allocator, b);
    return out.items;
}

/// Gives, in a relayed Responses reply, its assistant messages a phase
/// where the upstream wrote none, and their output_text parts the
/// annotations list an upstream left out.
pub const Tidy = struct {
    allocator: std.mem.Allocator,
    sse: bool,
    /// A stream's part of an event, or a whole reply.
    buf: std.ArrayList(u8) = .empty,
    /// Events waiting on the first's message's phase.
    held: ?std.ArrayList([]const u8) = null,

    pub fn init(allocator: std.mem.Allocator, sse: bool) Tidy {
        return .{ .allocator = allocator, .sse = sse };
    }

    pub fn deinit(self: *Tidy) void {
        self.buf.deinit(self.allocator);
        if (self.held) |held| held.deinit(self.allocator);
    }

    /// What of `bytes` may go on now; the rest is held.
    pub fn write(self: *Tidy, bytes: []const u8) ![]const u8 {
        if (bytes.len > 0) try self.buf.appendSlice(self.allocator, bytes);
        if (!self.sse) return "";
        var out: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        while (eventEnd(self.buf.items[at..])) |n| {
            const processed = try self.event(self.buf.items[at .. at + n]);
            if (processed.len > 0) try out.appendSlice(self.allocator, processed);
            at += n;
        }
        if (at > 0) {
            const rest_len = self.buf.items.len - at;
            std.mem.copyForwards(u8, self.buf.items[0..rest_len], self.buf.items[at..]);
            self.buf.shrinkRetainingCapacity(rest_len);
        }
        return out.items;
    }

    /// What the reply had left when it ended.
    pub fn flush(self: *Tidy) ![]const u8 {
        const bytes = self.buf.items;
        if (!self.sse) {
            if (try phaseWhole(self.allocator, bytes)) |phased| return phased;
            return bytes;
        }
        // a stream that ended with a message still waiting: nothing says it
        // ended the turn, so it goes as it came
        const released = try self.release("");
        if (released.len == 0) return bytes;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(self.allocator, released);
        try out.appendSlice(self.allocator, bytes);
        return out.items;
    }

    fn event(self: *Tidy, ev: []const u8) ![]const u8 {
        var current_ev = ev;
        var data = try eventData(self.allocator, ev);
        const typ = pathString(data, &type_path);
        if (try annotatedEvent(self.allocator, typ, data)) |annotated| {
            current_ev = try withData(self.allocator, ev, annotated);
            data = annotated;
        }
        if (self.held != null) {
            if (std.mem.eql(u8, typ, "response.output_item.added")) {
                if (std.mem.eql(u8, pathString(data, &item_type_path), "reasoning")) {
                    return self.hold(current_ev);
                }
                return join2(
                    self.allocator,
                    try self.release(phase_commentary),
                    try self.event(current_ev),
                );
            }
            if (std.mem.eql(u8, typ, "response.completed")) {
                return join2(
                    self.allocator,
                    try self.release(phase_final),
                    try self.ended(current_ev, data, true),
                );
            }
            if (std.mem.eql(u8, typ, "response.incomplete") or
                std.mem.eql(u8, typ, "response.failed") or
                std.mem.eql(u8, typ, "error"))
            {
                return join2(
                    self.allocator,
                    try self.release(""),
                    try self.ended(current_ev, data, false),
                );
            }
            return self.hold(current_ev);
        }
        if (std.mem.eql(u8, typ, "response.output_item.done")) {
            const item_type = pathString(data, &item_type_path);
            const role = pathString(data, &item_role_path);
            const phase = pathString(data, &item_phase_path);
            if (std.mem.eql(u8, item_type, "message") and
                !std.mem.eql(u8, role, "user") and
                phase.len == 0)
            {
                var held: std.ArrayList([]const u8) = .empty;
                try held.append(self.allocator, try self.allocator.dupe(u8, current_ev));
                self.held = held;
                return "";
            }
        }
        if (std.mem.eql(u8, typ, "response.completed")) return self.ended(current_ev, data, true);
        if (std.mem.eql(u8, typ, "response.incomplete")) return self.ended(current_ev, data, false);
        return current_ev;
    }

    fn hold(self: *Tidy, ev: []const u8) ![]const u8 {
        if (self.held) |*held| {
            try held.append(self.allocator, try self.allocator.dupe(u8, ev));
            if (held.items.len > held_most) return self.release("");
            return "";
        }
        self.held = std.ArrayList([]const u8).empty;
        return self.hold(ev);
    }

    /// The waiting events, the message among them given `phase` (or left
    /// as it came, for "").
    fn release(self: *Tidy, phase: []const u8) ![]const u8 {
        const held = self.held orelse return "";
        self.held = null;
        if (held.items.len == 0) return "";
        if (phase.len > 0) {
            const first_data = try eventData(self.allocator, held.items[0]);
            if (try phasedEvent(self.allocator, first_data, phase)) |named| {
                held.items[0] = try withData(self.allocator, held.items[0], named);
            }
        }
        var out: std.ArrayList(u8) = .empty;
        for (held.items) |text| try out.appendSlice(self.allocator, text);
        return out.items;
    }

    /// The reply's last event, its output's messages given their phase as
    /// the stream gave them.
    fn ended(self: *Tidy, ev: []const u8, data: []const u8, done: bool) ![]const u8 {
        var root = std.json.parseFromSliceLeaky(std.json.Value, self.allocator, data, .{
            .parse_numbers = false,
        }) catch return ev;
        if (root != .object) return ev;
        const response = root.object.getPtr("response") orelse return ev;
        if (response.* != .object) return ev;
        const output = response.object.getPtr("output") orelse return ev;
        if (output.* != .array) return ev;
        const items = switch (output.*) {
            .array => |*array| array,
            else => return ev,
        };
        const phased = try phaseOutput(self.allocator, items, done);
        const annotated = try annotateOutput(self.allocator, items);
        if (!phased and !annotated) return ev;
        const name = std.json.Stringify.valueAlloc(self.allocator, root, .{}) catch return ev;
        return withData(self.allocator, ev, name);
    }
};

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

fn message(arena: std.mem.Allocator, model_phase: ?[]const u8) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(arena, "type", .{ .string = "message" });
    try object.put(arena, "role", .{ .string = "assistant" });
    try object.put(arena, "content", .{ .array = std.json.Array.init(arena) });
    if (model_phase) |phase| try object.put(arena, "phase", .{ .string = phase });
    return .{ .object = object };
}

fn reasoning(arena: std.mem.Allocator) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(arena, "type", .{ .string = "reasoning" });
    return .{ .object = object };
}

test "phases follow what comes after a message" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // One message, completed: the final answer.
    {
        var output = std.json.Array.init(arena);
        try output.append(try message(arena, null));
        try testing.expect(try phaseOutput(arena, &output, true));
        try testing.expectEqualStrings(phase_final, output.items[0].object.get("phase").?.string);
    }
    // One message, cut short: no phase guessed.
    {
        var output = std.json.Array.init(arena);
        try output.append(try message(arena, null));
        try testing.expect(!try phaseOutput(arena, &output, false));
        try testing.expect(output.items[0].object.get("phase") == null);
    }
    // A message before a tool call: commentary; the last message the answer.
    {
        var output = std.json.Array.init(arena);
        try output.append(try message(arena, null));
        var call_object: std.json.ObjectMap = .empty;
        try call_object.put(arena, "type", .{ .string = "function_call" });
        try output.append(.{ .object = call_object });
        try output.append(try message(arena, null));
        try testing.expect(try phaseOutput(arena, &output, true));
        try testing.expectEqualStrings(phase_commentary, output.items[0].object.get("phase").?.string);
        try testing.expectEqualStrings(phase_final, output.items[2].object.get("phase").?.string);
    }
    // Reasoning after the message doesn't stop it being the answer.
    {
        var output = std.json.Array.init(arena);
        try output.append(try message(arena, null));
        try output.append(try reasoning(arena));
        try testing.expect(try phaseOutput(arena, &output, true));
        try testing.expectEqualStrings(phase_final, output.items[0].object.get("phase").?.string);
    }
    // A phase the upstream wrote is kept.
    {
        var output = std.json.Array.init(arena);
        try output.append(try message(arena, "commentary"));
        try testing.expect(!try phaseOutput(arena, &output, true));
        try testing.expectEqualStrings("commentary", output.items[0].object.get("phase").?.string);
    }
}

test "a whole reply is phased and annotated, and only when it changed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"id":"r1","object":"response","status":"completed","output":[{"type":"message","role":"assistant","content":[]}]}
    ;
    const phased = (try phaseWhole(arena, body)).?;
    try testing.expect(std.mem.find(u8, phased, "\"phase\":\"final_answer\"") != null);

    // A part with no annotations list gets one.
    const bare =
        \\{"object":"response","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"hi"}]}]}
    ;
    const annotated = (try phaseWhole(arena, bare)).?;
    try testing.expect(std.mem.find(u8, annotated, "\"annotations\":[]") != null);

    const chat = "{\"id\":\"c1\",\"object\":\"chat.completion\",\"choices\":[]}";
    try testing.expect((try phaseWhole(arena, chat)) == null);

    const already = "{\"id\":\"r2\",\"object\":\"response\",\"status\":\"completed\",\"output\":[]}";
    try testing.expect((try phaseWhole(arena, already)) == null);
}

test "event data joins as SSE joins it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { input: []const u8, want: []const u8 }{
        .{ .input = "event: x\ndata: {\"a\":1}\n\n", .want = "{\"a\":1}" },
        .{ .input = "data:{\"a\":1}\r\n\r\n", .want = "{\"a\":1}" },
        .{ .input = "data: a\ndata:  b\ndata: c\n\n", .want = "a\n b\nc" },
        .{ .input = ": ping\n\n", .want = "" },
        .{ .input = "id: 1\ndata: one\r\nretry: 5\n\n", .want = "one" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case.want, try eventData(arena, case.input));
    }
}

// One assistant message, held, then a call: commentary. Alone before the
// reply's end: the final answer. Cut short: no phase guessed.
const ev_msg = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Checking.\"}]}}";
const ev_rs_add = "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"reasoning\",\"id\":\"rs1\"}}";
const ev_rs = "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"reasoning\",\"id\":\"rs1\",\"summary\":[]}}";
const ev_fc_add = "data: {\"type\":\"response.output_item.added\",\"output_index\":2,\"item\":{\"type\":\"function_call\",\"id\":\"fc1\",\"call_id\":\"c1\",\"name\":\"shell\",\"arguments\":\"\"}}";
const ev_done = "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[]}],\"usage\":{\"input_tokens\":5,\"output_tokens\":2}}}";
const ev_cut = "data: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"r\",\"status\":\"incomplete\",\"output\":[{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[]}]}}";

fn bound(arena: std.mem.Allocator, lines: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines) |line| {
        try out.appendSlice(arena, line);
        try out.appendSlice(arena, "\n\n");
    }
    return out.items;
}

/// The phase an output_item.done's message got, "" for none.
fn streamedPhase(allocator: std.mem.Allocator, body: []const u8) ![]const u8 {
    var at: usize = 0;
    var found: []const u8 = "";
    while (eventEnd(body[at..])) |n| {
        const data = try eventData(allocator, body[at .. at + n]);
        at += n;
        if (!std.mem.eql(u8, pathString(data, &.{"type"}), "response.output_item.done")) continue;
        if (!std.mem.eql(u8, pathString(data, &item_type_path), "message")) continue;
        found = pathString(data, &item_phase_path);
    }
    return found;
}

test "a relayed stream says a message's phase" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { name: []const u8, chunks: []const []const u8, streamed: []const u8 }{
        .{ .name = "before a call", .chunks = &.{ ev_msg, ev_rs_add, ev_rs, ev_fc_add, ev_done }, .streamed = phase_commentary },
        .{ .name = "last, reasoning after", .chunks = &.{ ev_msg, ev_rs_add, ev_rs, ev_done }, .streamed = phase_final },
        .{ .name = "cut short", .chunks = &.{ ev_msg, ev_cut }, .streamed = "" },
        .{ .name = "stream ends without an end", .chunks = &.{ ev_msg, ev_rs_add }, .streamed = "" },
    };
    for (cases) |case| {
        const body = try bound(arena, case.chunks);
        // byte at a time, as an upstream may cut it
        var tidy = Tidy.init(arena, true);
        var out: std.ArrayList(u8) = .empty;
        for (body) |byte| {
            try out.appendSlice(arena, try tidy.write(&.{byte}));
        }
        try out.appendSlice(arena, try tidy.flush());
        try testing.expectEqualStrings(case.streamed, try streamedPhase(arena, out.items));
    }
}

test "a phase the upstream wrote is kept" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const phased_msg = try std.mem.replaceOwned(u8, arena, ev_msg, "\"role\":\"assistant\"", "\"role\":\"assistant\",\"phase\":\"commentary\"");
    const phased_done = try std.mem.replaceOwned(u8, arena, ev_done, "\"role\":\"assistant\"", "\"role\":\"assistant\",\"phase\":\"commentary\"");
    const body = try bound(arena, &.{ phased_msg, phased_done });
    var tidy = Tidy.init(arena, true);
    var out: std.ArrayList(u8) = .empty;
    for (body) |byte| {
        try out.appendSlice(arena, try tidy.write(&.{byte}));
    }
    try out.appendSlice(arena, try tidy.flush());
    try testing.expectEqualStrings(phase_commentary, try streamedPhase(arena, out.items));
    try testing.expect(std.mem.find(u8, out.items, "\"phase\":\"final_answer\"") == null);
    // the message's text part still got the annotations list it lacked
    try testing.expect(std.mem.find(u8, out.items, "\"annotations\":[]") != null);
}

test "a relayed whole reply is phased, its numbers kept" {
    const whole = "{\"id\":\"r\",\"object\":\"response\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[]},{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"shell\",\"arguments\":\"{}\"},{\"type\":\"message\",\"role\":\"assistant\",\"content\":[]}],\"usage\":{\"input_tokens\":12345678901234567890}}";
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tidy = Tidy.init(arena, false);
    _ = try tidy.write(whole);
    const got = try tidy.flush();
    try testing.expect(std.mem.find(u8, got, "\"phase\":\"commentary\"") != null);
    try testing.expect(std.mem.find(u8, got, "\"phase\":\"final_answer\"") != null);
    try testing.expect(std.mem.find(u8, got, "12345678901234567890") != null);
}

test "a relayed text part gets its annotations list" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const added = "data: {\"type\":\"response.content_part.added\",\"part\":{\"type\":\"output_text\",\"text\":\"\"}}";
    const body = try bound(arena, &.{added});
    var tidy = Tidy.init(arena, true);
    const got = try tidy.write(body);
    try testing.expect(std.mem.find(u8, got, "\"annotations\":[]") != null);
}

// A stream that needs nothing comes out as it went in, however its writes
// fall.
test "a clean stream is relayed byte for byte" {
    const stream = "event: response.output_item.added\ndata: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"id\":\"m1\",\"type\":\"message\"}}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"item_id\":\"m1\",\"delta\":\"hi\"}\r\n\r\n" ++
        "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"phase\":\"final_answer\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"output\":[{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"phase\":\"final_answer\"}]}}\n\n";
    const sizes = [_]usize{ 1, 7, 64, stream.len };
    for (sizes) |step| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tidy = Tidy.init(arena, true);
        var got: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < stream.len) : (i += step) {
            const end = @min(i + step, stream.len);
            try got.appendSlice(arena, try tidy.write(stream[i..end]));
        }
        try got.appendSlice(arena, try tidy.flush());
        try testing.expectEqualStrings(stream, got.items);
    }
}
