//! Pure-Zig, zero-dependency persistence for request logs and usage.
//!
//! Layout: one append-only JSONL file per UTC day (`YYYY-MM-DD.jsonl`) in the
//! log directory. JSONL is the source of truth; in-memory aggregates are built
//! by replaying the retained files at startup. No SQLite, no C, no snapshot
//! file — at local-gateway scale replaying a month of logs is fast.

const std = @import("std");
const util = @import("util.zig");

pub const RequestRecord = struct {
    id: []const u8,
    timestamp: []const u8,
    agent: []const u8 = "unknown",
    provider: []const u8 = "",
    model: []const u8 = "",
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    total_tokens: i64 = 0,
    cache_read_tokens: i64 = 0,
    cache_creation_tokens: i64 = 0,
    latency_ms: i64 = 0,
    status_code: i64 = 0,
    error_message: ?[]const u8 = null,
    path: []const u8 = "",
    stream: bool = false,
    cost_usd: f64 = 0,
};

pub const Aggregate = struct {
    requests: i64 = 0,
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    cache_read_tokens: i64 = 0,
    cache_creation_tokens: i64 = 0,
    cost_usd: f64 = 0,

    pub fn totalTokens(self: Aggregate) i64 {
        return self.input_tokens + self.cache_read_tokens + self.cache_creation_tokens + self.output_tokens;
    }

    pub fn addRecord(self: *Aggregate, record: RequestRecord) void {
        self.requests += 1;
        self.input_tokens += record.input_tokens;
        self.output_tokens += record.output_tokens;
        self.cache_read_tokens += record.cache_read_tokens;
        self.cache_creation_tokens += record.cache_creation_tokens;
        self.cost_usd += record.cost_usd;
    }

    pub fn add(self: *Aggregate, other: Aggregate) void {
        self.requests += other.requests;
        self.input_tokens += other.input_tokens;
        self.output_tokens += other.output_tokens;
        self.cache_read_tokens += other.cache_read_tokens;
        self.cache_creation_tokens += other.cache_creation_tokens;
        self.cost_usd += other.cost_usd;
    }
};

const Bucket = struct {
    key: []const u8,
    agg: Aggregate = .{},
};

const Day = struct {
    date: []const u8,
    total: Aggregate = .{},
    providers: std.ArrayList(Bucket) = .empty,
    models: std.ArrayList(Bucket) = .empty,
    agents: std.ArrayList(Bucket) = .empty,
};

pub const LogQuery = struct {
    agent: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    status: ?[]const u8 = null,
    /// ISO timestamp/date lower bound, inclusive.
    since: ?[]const u8 = null,
    page: i64 = 1,
    per_page: i64 = 20,
};

pub const Paginated = struct {
    data: []RequestRecord,
    total: i64,
    page: i64,
    per_page: i64,
    total_pages: i64,
};

pub const BucketView = struct {
    key: []const u8,
    agg: Aggregate,
};

pub const Range = enum {
    day,
    week,
    month,
    all,

    pub fn parse(text: []const u8) Range {
        if (std.mem.eql(u8, text, "day")) return .day;
        if (std.mem.eql(u8, text, "week")) return .week;
        if (std.mem.eql(u8, text, "month")) return .month;
        if (std.mem.eql(u8, text, "all")) return .all;
        return .month;
    }

    pub fn days(self: Range) u32 {
        return switch (self) {
            .day => 1,
            .week => 7,
            .month => 30,
            .all => 0,
        };
    }
};

pub const Summary = struct {
    total: Aggregate,
    by_provider: []BucketView,
    by_model: []BucketView,
    by_agent: []BucketView,
};

pub const Stats = struct {
    total: Aggregate,
    by_provider: []BucketView,
    by_model: []BucketView,
};

pub const Store = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    retention_days: u32,
    mutex: std.Io.Mutex = .init,

    agg_arena: std.heap.ArenaAllocator,
    total: Aggregate = .{},
    providers: std.ArrayList(Bucket) = .empty,
    models: std.ArrayList(Bucket) = .empty,
    agents: std.ArrayList(Bucket) = .empty,
    days: std.ArrayList(Day) = .empty,

    file: ?std.Io.File = null,
    writer: ?std.Io.File.Writer = null,
    write_buffer: [16 * 1024]u8 = undefined,
    file_date: [10]u8 = undefined,
    has_file_date: bool = false,

    /// `dir` is borrowed: the caller keeps it open for the store's lifetime.
    /// It must be opened with `.iterate = true`.
    pub fn open(
        io: std.Io,
        allocator: std.mem.Allocator,
        dir: std.Io.Dir,
        retention_days: u32,
    ) !*Store {
        const self = try allocator.create(Store);
        self.* = .{
            .io = io,
            .allocator = allocator,
            .dir = dir,
            .retention_days = retention_days,
            .agg_arena = .init(allocator),
        };
        errdefer {
            self.closeFile();
            self.agg_arena.deinit();
            allocator.destroy(self);
        }
        try self.load();
        return self;
    }

    pub fn deinit(self: *Store) void {
        self.closeFile();
        const arena = self.agg_arena.allocator();
        self.providers.deinit(arena);
        self.models.deinit(arena);
        self.agents.deinit(arena);
        for (self.days.items) |*day| {
            day.providers.deinit(arena);
            day.models.deinit(arena);
            day.agents.deinit(arena);
        }
        self.days.deinit(arena);
        self.agg_arena.deinit();
        self.allocator.destroy(self);
    }

    /// Append one record. The JSONL write happens before aggregates are
    /// updated; a failed aggregate allocation is repaired on next startup.
    pub fn append(self: *Store, record: RequestRecord) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        var date_buffer: [10]u8 = undefined;
        const date = recordDate(record) orelse todayDate(self.io, &date_buffer);
        try self.ensureDate(date);

        const line = try std.json.Stringify.valueAlloc(self.allocator, record, .{});
        defer self.allocator.free(line);

        try self.writer.?.interface.writeAll(line);
        try self.writer.?.interface.writeAll("\n");
        try self.writer.?.interface.flush();

        const arena = self.agg_arena.allocator();
        try self.addRecord(arena, record, date);
    }

    pub fn query(
        self: *Store,
        arena: std.mem.Allocator,
        filter: LogQuery,
    ) !Paginated {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        const page = @min(@max(1, filter.page), 1_000_000);
        const per_page = @min(@max(1, filter.per_page), 100);
        const status_int: ?i64 = if (filter.status) |status|
            if (status.len > 0) std.fmt.parseInt(i64, status, 10) catch null else null
        else
            null;

        var names = std.ArrayList([]const u8).empty;
        defer {
            for (names.items) |name| self.allocator.free(name);
            names.deinit(self.allocator);
        }
        try self.collectFiles(self.allocator, &names);
        std.mem.sort([]const u8, names.items, {}, lessThan);

        var total: i64 = 0;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();

        var i = names.items.len;
        while (i > 0) {
            i -= 1;
            const data = self.readFile(self.allocator, names.items[i]) catch continue;
            defer self.allocator.free(data);
            _ = scratch.reset(.retain_capacity);

            var lines = std.mem.splitBackwardsScalar(u8, data, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                const record = parseRecord(scratch.allocator(), line, false) orelse continue;
                if (matches(record, filter, status_int)) total += 1;
            }
        }

        const offset = (page - 1) * per_page;
        var records = std.ArrayList(RequestRecord).empty;

        if (offset < total) {
            var skip = offset;
            var taken: i64 = 0;

            collect: {
                var file_index = names.items.len;
                while (file_index > 0) {
                    file_index -= 1;
                    const data = self.readFile(self.allocator, names.items[file_index]) catch continue;
                    defer self.allocator.free(data);

                    var lines = std.mem.splitBackwardsScalar(u8, data, '\n');
                    while (lines.next()) |line| {
                        if (line.len == 0) continue;
                        const record = parseRecord(arena, line, true) orelse continue;
                        if (!matches(record, filter, status_int)) continue;
                        if (skip > 0) {
                            skip -= 1;
                            continue;
                        }
                        try records.append(arena, record);
                        taken += 1;
                        if (taken >= per_page) break :collect;
                    }
                }
            }
        }

        const total_pages = if (per_page > 0) @divTrunc(total + per_page - 1, per_page) else 0;
        return .{
            .data = records.items,
            .total = total,
            .page = page,
            .per_page = per_page,
            .total_pages = total_pages,
        };
    }

    pub fn summary(
        self: *Store,
        arena: std.mem.Allocator,
        range: Range,
    ) !Summary {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        var cutoff_buffer: [10]u8 = undefined;
        const cutoff: []const u8 = if (range == .all)
            ""
        else
            dateDaysAgo(self.io, range.days(), &cutoff_buffer);

        var provider_map: std.array_hash_map.String(Aggregate) = .empty;
        defer provider_map.deinit(arena);
        var model_map: std.array_hash_map.String(Aggregate) = .empty;
        defer model_map.deinit(arena);
        var agent_map: std.array_hash_map.String(Aggregate) = .empty;
        defer agent_map.deinit(arena);

        var total: Aggregate = .{};
        for (self.days.items) |day| {
            if (cutoff.len > 0 and std.mem.order(u8, day.date, cutoff) == .lt) continue;
            total.add(day.total);
            try mergeBuckets(arena, &provider_map, day.providers.items);
            try mergeBuckets(arena, &model_map, day.models.items);
            try mergeBuckets(arena, &agent_map, day.agents.items);
        }

        return .{
            .total = total,
            .by_provider = try views(arena, &provider_map),
            .by_model = try views(arena, &model_map),
            .by_agent = try views(arena, &agent_map),
        };
    }

    pub fn stats(self: *Store, arena: std.mem.Allocator) !Stats {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        return .{
            .total = self.total,
            .by_provider = try bucketViews(arena, self.providers.items),
            .by_model = try bucketViews(arena, self.models.items),
        };
    }

    pub fn clear(self: *Store) !i64 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        self.closeFile();

        var names = std.ArrayList([]const u8).empty;
        defer {
            for (names.items) |name| self.allocator.free(name);
            names.deinit(self.allocator);
        }
        try self.collectFiles(self.allocator, &names);

        var deleted: i64 = 0;
        for (names.items) |name| {
            self.dir.deleteFile(self.io, name) catch continue;
            deleted += 1;
        }

        const arena = self.agg_arena.allocator();
        self.providers.deinit(arena);
        self.models.deinit(arena);
        self.agents.deinit(arena);
        for (self.days.items) |*day| {
            day.providers.deinit(arena);
            day.models.deinit(arena);
            day.agents.deinit(arena);
        }
        self.days.deinit(arena);
        self.agg_arena.deinit();
        self.agg_arena = .init(self.allocator);

        self.total = .{};
        self.providers = .empty;
        self.models = .empty;
        self.agents = .empty;
        self.days = .empty;

        var date_buffer: [10]u8 = undefined;
        try self.ensureDate(todayDate(self.io, &date_buffer));
        return deleted;
    }

    fn load(self: *Store) !void {
        var names = std.ArrayList([]const u8).empty;
        defer {
            for (names.items) |name| self.allocator.free(name);
            names.deinit(self.allocator);
        }
        try self.collectFiles(self.allocator, &names);
        std.mem.sort([]const u8, names.items, {}, lessThan);

        var cutoff_buffer: [10]u8 = undefined;
        const cutoff = if (self.retention_days > 0)
            dateDaysAgo(self.io, self.retention_days, &cutoff_buffer)
        else
            "";

        const scratch = self.agg_arena.allocator();

        for (names.items) |name| {
            const date = name[0..10];
            if (cutoff.len > 0 and std.mem.order(u8, date, cutoff) == .lt) {
                self.dir.deleteFile(self.io, name) catch {};
                continue;
            }

            const data = self.readFile(self.allocator, name) catch continue;
            defer self.allocator.free(data);

            var lines = std.mem.splitScalar(u8, data, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                const record = parseRecord(scratch, line, true) orelse continue;
                const record_date = recordDate(record) orelse date;
                if (cutoff.len > 0 and std.mem.order(u8, record_date, cutoff) == .lt) continue;
                self.addRecord(scratch, record, record_date) catch continue;
            }
        }

        var today_buffer: [10]u8 = undefined;
        try self.ensureDate(todayDate(self.io, &today_buffer));
    }

    fn addRecord(
        self: *Store,
        arena: std.mem.Allocator,
        record: RequestRecord,
        date: []const u8,
    ) !void {
        self.total.addRecord(record);
        const provider_agg = try getBucket(arena, &self.providers, record.provider);
        provider_agg.addRecord(record);
        const model_agg = try getBucket(arena, &self.models, record.model);
        model_agg.addRecord(record);
        const agent_agg = try getBucket(arena, &self.agents, record.agent);
        agent_agg.addRecord(record);

        const day = try getDay(arena, &self.days, date);
        day.total.addRecord(record);
        const day_provider = try getBucket(arena, &day.providers, record.provider);
        day_provider.addRecord(record);
        const day_model = try getBucket(arena, &day.models, record.model);
        day_model.addRecord(record);
        const day_agent = try getBucket(arena, &day.agents, record.agent);
        day_agent.addRecord(record);
    }

    fn ensureDate(self: *Store, date: []const u8) !void {
        if (self.has_file_date and std.mem.eql(u8, &self.file_date, date)) return;

        self.closeFile();
        if (date.len != 10) return error.InvalidDate;

        var name_buffer: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "{s}.jsonl", .{date});

        var file = try self.dir.createFile(self.io, name, .{ .truncate = false });
        errdefer file.close(self.io);

        var writer = file.writerStreaming(self.io, &self.write_buffer);
        try writer.seekTo(try file.length(self.io));

        self.file = file;
        self.writer = writer;
        @memcpy(&self.file_date, date);
        self.has_file_date = true;
    }

    fn closeFile(self: *Store) void {
        if (self.writer) |*writer| writer.interface.flush() catch {};
        self.writer = null;
        if (self.file) |file| file.close(self.io);
        self.file = null;
        self.has_file_date = false;
    }

    fn collectFiles(
        self: *Store,
        allocator: std.mem.Allocator,
        out: *std.ArrayList([]const u8),
    ) !void {
        var it = self.dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            if (!isLogName(entry.name)) continue;
            try out.append(allocator, try allocator.dupe(u8, entry.name));
        }
    }

    fn readFile(self: *Store, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        return self.dir.readFileAlloc(self.io, name, allocator, .limited(64 * 1024 * 1024));
    }
};

fn parseRecord(
    arena: std.mem.Allocator,
    line: []const u8,
    allocate: bool,
) ?RequestRecord {
    return std.json.parseFromSliceLeaky(RequestRecord, arena, line, .{
        .ignore_unknown_fields = true,
        .allocate = if (allocate) .alloc_always else .alloc_if_needed,
    }) catch null;
}

fn matches(record: RequestRecord, query: LogQuery, status_int: ?i64) bool {
    if (query.agent) |agent| {
        if (agent.len > 0 and !std.mem.eql(u8, record.agent, agent)) return false;
    }
    if (query.provider) |provider| {
        if (provider.len > 0 and !std.mem.eql(u8, record.provider, provider)) return false;
    }
    if (query.model) |model| {
        if (model.len > 0 and !std.mem.eql(u8, record.model, model)) return false;
    }
    if (status_int) |status| {
        if (record.status_code != status) return false;
    }
    if (query.since) |since| {
        if (since.len > 0 and std.mem.order(u8, record.timestamp, since) == .lt) return false;
    }
    return true;
}

fn getBucket(
    arena: std.mem.Allocator,
    list: *std.ArrayList(Bucket),
    key: []const u8,
) !*Aggregate {
    for (list.items) |*bucket| {
        if (std.mem.eql(u8, bucket.key, key)) return &bucket.agg;
    }
    const owned = try arena.dupe(u8, key);
    try list.append(arena, .{ .key = owned });
    return &list.items[list.items.len - 1].agg;
}

fn getDay(
    arena: std.mem.Allocator,
    list: *std.ArrayList(Day),
    date: []const u8,
) !*Day {
    for (list.items) |*day| {
        if (std.mem.eql(u8, day.date, date)) return day;
    }
    const owned = try arena.dupe(u8, date);
    try list.append(arena, .{ .date = owned });
    return &list.items[list.items.len - 1];
}

fn mergeBuckets(
    arena: std.mem.Allocator,
    map: *std.array_hash_map.String(Aggregate),
    buckets: []const Bucket,
) !void {
    for (buckets) |bucket| {
        const gop = try map.getOrPut(arena, bucket.key);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.add(bucket.agg);
    }
}

fn views(
    arena: std.mem.Allocator,
    map: *std.array_hash_map.String(Aggregate),
) ![]BucketView {
    var list = std.ArrayList(BucketView).empty;
    var it = map.iterator();
    while (it.next()) |entry| {
        try list.append(arena, .{ .key = entry.key_ptr.*, .agg = entry.value_ptr.* });
    }
    return list.items;
}

fn bucketViews(arena: std.mem.Allocator, buckets: []const Bucket) ![]BucketView {
    var list = std.ArrayList(BucketView).empty;
    for (buckets) |bucket| {
        try list.append(arena, .{ .key = bucket.key, .agg = bucket.agg });
    }
    return list.items;
}

fn recordDate(record: RequestRecord) ?[]const u8 {
    if (record.timestamp.len < 10) return null;
    const date = record.timestamp[0..10];
    if (date[4] != '-' or date[7] != '-') return null;
    for (date, 0..) |c, index| {
        if (index == 4 or index == 7) continue;
        if (!std.ascii.isDigit(c)) return null;
    }
    return date;
}

fn isLogName(name: []const u8) bool {
    if (name.len != "YYYY-MM-DD.jsonl".len) return false;
    if (!std.mem.endsWith(u8, name, ".jsonl")) return false;
    if (name[4] != '-' or name[7] != '-') return false;
    for (name[0..10], 0..) |c, index| {
        if (index == 4 or index == 7) continue;
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn cutoffDate(io: std.Io, range: Range, buffer: []u8) []const u8 {
    if (range == .all) return "";
    return dateDaysAgo(io, range.days(), buffer);
}

fn todayDate(io: std.Io, buffer: []u8) []const u8 {
    return dateDaysAgo(io, 0, buffer);
}

fn dateDaysAgo(io: std.Io, days: u32, buffer: []u8) []const u8 {
    const timestamp = std.Io.Timestamp.now(io, .real);
    const seconds: u64 = @intCast(@max(0, timestamp.toSeconds()));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const today = epoch.getEpochDay().day;
    const target = if (today >= days) today - days else 0;
    const epoch_day: std.time.epoch.EpochDay = .{ .day = target };
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
    }) catch "1970-01-01";
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn sample(id: []const u8, timestamp: []const u8, provider: []const u8, model: []const u8, status: i64) RequestRecord {
    return .{
        .id = id,
        .timestamp = timestamp,
        .agent = "claude-code",
        .provider = provider,
        .model = model,
        .input_tokens = 10,
        .output_tokens = 5,
        .cache_read_tokens = 2,
        .total_tokens = 17,
        .latency_ms = 12,
        .status_code = status,
        .path = "/v1/messages",
        .stream = true,
    };
}

fn testStore() !struct { tmp: testing.TmpDir, store: *Store } {
    const tmp = testing.tmpDir(.{ .iterate = true });
    const store = try Store.open(testing.io, testing.allocator, tmp.dir, 30);
    return .{ .tmp = tmp, .store = store };
}

test "append, query, filters and pagination" {
    var ctx = try testStore();
    defer {
        ctx.store.deinit();
        ctx.tmp.cleanup();
    }

    try ctx.store.append(sample("1", "2026-01-01T00:00:00Z", "p1", "m1", 200));
    try ctx.store.append(sample("2", "2026-01-01T00:00:01Z", "p2", "m2", 500));
    try ctx.store.append(sample("3", "2026-01-02T00:00:00Z", "p1", "m2", 200));

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const all = try ctx.store.query(arena, .{});
    try testing.expectEqual(@as(i64, 3), all.total);
    try testing.expectEqualStrings("3", all.data[0].id);
    try testing.expectEqualStrings("1", all.data[2].id);

    const filtered = try ctx.store.query(arena, .{ .provider = "p1", .status = "200" });
    try testing.expectEqual(@as(i64, 2), filtered.total);

    const page = try ctx.store.query(arena, .{ .page = 2, .per_page = 2 });
    try testing.expectEqual(@as(i64, 3), page.total);
    try testing.expectEqual(@as(usize, 1), page.data.len);
    try testing.expectEqualStrings("1", page.data[0].id);
}

test "summary aggregates tokens and dimensions" {
    var ctx = try testStore();
    defer {
        ctx.store.deinit();
        ctx.tmp.cleanup();
    }

    var ts_buffer: [32]u8 = undefined;
    const timestamp = util.nowIso(testing.io, &ts_buffer);
    try ctx.store.append(sample("1", timestamp, "p1", "m1", 200));
    try ctx.store.append(sample("2", timestamp, "p1", "m2", 200));

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const summary = try ctx.store.summary(arena, .month);
    try testing.expectEqual(@as(i64, 2), summary.total.requests);
    try testing.expectEqual(@as(i64, 20), summary.total.input_tokens);
    try testing.expectEqual(@as(i64, 34), summary.total.totalTokens());
    try testing.expectEqual(@as(usize, 1), summary.by_provider.len);
    try testing.expectEqual(@as(usize, 2), summary.by_model.len);
}

test "reopen replays files, retention drops old days" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store = try Store.open(testing.io, testing.allocator, tmp.dir, 30);

    var old_date_buffer: [10]u8 = undefined;
    const old_date = dateDaysAgo(testing.io, 60, &old_date_buffer);
    var old_ts_buffer: [32]u8 = undefined;
    const old_timestamp = try std.fmt.bufPrint(&old_ts_buffer, "{s}T00:00:00Z", .{old_date});

    var new_date_buffer: [10]u8 = undefined;
    const new_date = dateDaysAgo(testing.io, 1, &new_date_buffer);
    var new_ts_buffer: [32]u8 = undefined;
    const new_timestamp = try std.fmt.bufPrint(&new_ts_buffer, "{s}T00:00:00Z", .{new_date});

    try store.append(sample("old", old_timestamp, "p1", "m1", 200));
    try store.append(sample("new", new_timestamp, "p1", "m1", 200));

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const before = try store.query(arena, .{});
    try testing.expectEqual(@as(i64, 2), before.total);

    store.deinit();

    var reopened = try Store.open(testing.io, testing.allocator, tmp.dir, 30);
    defer reopened.deinit();

    _ = arena_state.reset(.retain_capacity);
    const after = try reopened.query(arena, .{});
    try testing.expectEqual(@as(i64, 1), after.total);

    // Clear removes files and aggregates.
    const deleted = try reopened.clear();
    try testing.expectEqual(@as(i64, 2), deleted);
    _ = arena_state.reset(.retain_capacity);
    const empty = try reopened.query(arena, .{});
    try testing.expectEqual(@as(i64, 0), empty.total);
}

test "malformed lines are ignored" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store = try Store.open(testing.io, testing.allocator, tmp.dir, 30);
    defer store.deinit();

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "2026-01-01.jsonl",
        .data = "not json\n" ++
            "{\"id\":\"ok\",\"timestamp\":\"2026-01-01T00:00:00Z\",\"provider\":\"p\",\"model\":\"m\",\"status_code\":200}\n" ++
            "{\"id\":\"partial\"",
    });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const result = try store.query(arena_state.allocator(), .{});
    try testing.expectEqual(@as(i64, 1), result.total);
    try testing.expectEqualStrings("ok", result.data[0].id);
}
