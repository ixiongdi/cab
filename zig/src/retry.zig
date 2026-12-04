//! When a failed try is asked again (Magpie `internal/gateway/fallback.go`
//! `passing`, `busy`, `failure`, and `internal/gateway/patience.go`
//! `replan`).
//!
//! Two schedules, in this order, once the last candidate left has failed:
//!
//! 1. The same one again, after a pause: `retryPause` doubled per retry, or
//!    the vendor's Retry-After when it sent one, never longer than
//!    `longestPause` (8s). A rate limit gets `rateRetries` (3) such tries, a
//!    busy vendor `lastRetries` (2). Only while no patience round has begun
//!    (`waitFrom` zero), as Magpie's loop orders them.
//! 2. Patience: the busy members are asked again round after round, pausing
//!    `retryPause` doubled per round up to 30s and never less than the
//!    soonest Retry-After, for as long as the member's own patience (its
//!    provider's, else the group's, else 60s) covers the pause, counted
//!    from the first time the last one failed. A member is left out once
//!    its own budget is spent, or its patience is off. At most
//!    `replanRounds` (12) rounds. The chosen members are returned in
//!    Magpie's order: those whose Retry-After has come first, then those
//!    still asking for time. A Retry-After up to a second past a member's
//!    budget is read as the budget's end (vendors give whole seconds).
//!
//! The oracle's counts these produce, which the differential suite pins
//! (core `messages-429`, `messages-sse-error`): a 429 with Retry-After: 1
//! and a built-in 60s patience is asked 3 + 1 + 4 = 8 times; a 502 stream
//! error with no Retry-After is asked 2 + 1 + 4 = 7 times.
//!
//! Ported exactly: `busyStatus`, `busy`'s guards (`protectionRefused`,
//! `didNotStream`, `cutVoidWords`, `queued`), `passing`'s guards
//! (`restrictedSaid`'s three exact hints, `didNotStream`, `cutVoidWords`,
//! `emptyReply`), `moneySaid`'s minute-rate exemption, `walled`'s
//! `user_model_rate_limited` code (matched as the quoted code in the body),
//! `waitsOf`, `replan`'s per-member budgets, the 1s snap, the next/later
//! order and `noteBusy`'s dedupe key (restKey + effort, kept by the
//! caller).
//!
//! Not ported yet, and named here so nothing is silently approximated:
//! `routedThere` (another magpie's routed answer isn't asked again),
//! `regionRefused` (a refusal at the edge a new connection may pass),
//! `failure`'s vendor rows beyond rate/credit (auth, quota, restricted,
//! auth-reset, dashScope and Grok plan allowances), `passingFor`'s Qwen
//! plan-busy refinement, `protectionRefused`'s provider-level
//! `keepRetry`/refusal handover, `busyFor`'s codexBusy relaxation, the
//! `kept` affinity re-ask, and Magpie's rest/sink curves (cabz's own health
//! rests stay in place).

const std = @import("std");

/// The first pause before the last one left is asked again.
pub const retry_pause_ms: i64 = 1000;
/// How many times a rate limit is asked again in place.
pub const rate_retries: u32 = 3;
/// How many times a busy vendor (5xx, 408, 529, Cloudflare's 520-524) is.
pub const last_retries: u32 = 2;
/// The longest a vendor's Retry-After is waited for by the same-one tries.
pub const longest_pause_ms: i64 = 8000;
/// How many times patience asks the busy members again, at most.
pub const replan_rounds: u32 = 12;
/// The longest pause between patience rounds.
pub const replan_longest_ms: i64 = 30_000;
/// How long one provider, not a group, is kept by default.
pub const single_patience_ms: i64 = 60_000;
/// The longest patience a provider or group may set.
pub const patience_longest_s: i64 = 240;

/// Magpie's `didNotStream`: an upstream that answered a stream request with
/// a whole reply fails the same however often it is asked.
pub const did_not_stream = "did not stream";
/// Magpie's `cutVoidWords`: a void cut at its length burns the same budget
/// again if asked again.
pub const cut_void_words = "cut at its length, the whole output spent on reasoning";
/// Magpie's `emptyReply`, the same words `error_shape.empty_reply` carries.
pub const empty_reply = "an empty reply (the model answered nothing; try again)";
/// A 200 stream that ended with no content and no reasoning at all
/// (Magpie's `emptyEnded`).
pub const empty_ended = empty_reply ++ ": it ended with nothing in it";

/// Magpie's own words for an account its vendor restricted (`restrictedSaid`
/// reads exactly these, byte for byte).
pub const wb_restricted_hint = "WorkBuddy restricted this account for unusual activity; it stays out until WorkBuddy lifts that, which an appeal (Submit feedback in WorkBuddy) asks for";
pub const zcode_restricted_hint = "ZCode's risk control blocked this account for unusual activity (code 3012); it rests, and the group's other providers are used. If the ZCode app fails on this account too, only ZCode support can lift the block";
pub const copilot_tos_hint = "GitHub turned this account's Copilot requests away under its Terms of Service (its limits on automated and heavy use), not for its sign-in, so signing in again doesn't help; the account rests, and other accounts and providers are used. If it lasts, look for mail from GitHub about the account, or ask GitHub Support";

/// `response protection is unavailable`: the vendor turned the request's
/// content away, so the account isn't at fault.
pub const protection_words = "response protection is unavailable";
/// The Qoder plugin's queue answer (`queuedWords`): only the plugin's own
/// words, so a relay's "queue full" stays a moment's overload.
pub const queued_this_plan = "this plan's queue:";
pub const queued_the_request = "queued the request";

pub fn busyStatus(status: u16) bool {
    return switch (status) {
        408, 500, 502, 503, 504, 529, 520, 521, 522, 523, 524 => true,
        else => false,
    };
}

pub const Failure = enum {
    /// A limit that a moment clears.
    rate,
    /// The account's money or plan: no moment clears it.
    credit,
    /// Anything else (an overload, a bad gateway, a refusal).
    other,
};

fn findIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// A word as `\bword\b` reads it: letters and digits only, surrounded by
/// bytes that aren't word bytes.
fn wordIgnoreCase(haystack: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (from + word.len <= haystack.len) {
        const at = findIgnoreCaseIndex(haystack[from..], word) orelse return false;
        const start = from + at;
        const end = start + word.len;
        const before_ok = start == 0 or !isWordByte(haystack[start - 1]);
        const after_ok = end == haystack.len or !isWordByte(haystack[end]);
        if (before_ok and after_ok) return true;
        from = start + 1;
    }
    return false;
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn findIgnoreCaseIndex(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// `insufficient` with up to one byte between it and what it lacks
/// (`insufficient.?(balance|credit|fund)`).
fn insufficientWord(body: []const u8) bool {
    var from: usize = 0;
    while (from + "insufficient".len <= body.len) {
        const at = findIgnoreCaseIndex(body[from..], "insufficient") orelse return false;
        const i = from + at + "insufficient".len;
        for (0..2) |skip| {
            const j = i + skip;
            for ([_][]const u8{ "balance", "credit", "fund" }) |word| {
                if (j + word.len <= body.len and std.ascii.eqlIgnoreCase(body[j .. j + word.len], word)) return true;
            }
        }
        from += at + 1;
    }
    return false;
}

/// Words that say an account is out of what it pays for (Magpie's
/// `creditWords`, without its URL stripping: a link's path counts here, a
/// documented narrowing).
fn creditWords(body: []const u8) bool {
    if (insufficientWord(body)) return true;
    if (findIgnoreCase(body, "balance") or
        findIgnoreCase(body, "credit") or
        findIgnoreCase(body, "billing") or
        findIgnoreCase(body, "payment") or
        findIgnoreCase(body, "arrear") or
        findIgnoreCase(body, "overdue") or
        findIgnoreCase(body, "suspended"))
    {
        return true;
    }
    if (std.mem.find(u8, body, "余额") != null or
        std.mem.find(u8, body, "欠费") != null or
        std.mem.find(u8, body, "充值") != null) return true;
    if (std.mem.find(u8, body, "账户")) |at| {
        const after = body[at + "账户".len ..];
        if (std.mem.find(u8, after, "不足") != null or std.mem.find(u8, after, "停") != null) return true;
    }
    return false;
}

/// A 429 that says the balance itself is spent (Magpie's `brokeWords`).
fn brokeWords(body: []const u8) bool {
    if (insufficientWord(body)) return true;
    if (findIgnoreCase(body, "credits exhausted") or findIgnoreCase(body, "credit exhausted") or
        findIgnoreCase(body, "credits are exhausted") or findIgnoreCase(body, "credit is exhausted"))
    {
        return true;
    }
    if (findIgnoreCase(body, "credit_balance_exhausted") or
        findIgnoreCase(body, "credit balance exhausted") or
        findIgnoreCase(body, "credit-balance-exhausted")) return true;
    return std.mem.find(u8, body, "余额不足") != null or
        std.mem.find(u8, body, "欠费") != null or
        std.mem.find(u8, body, "请充值") != null;
}

/// A 429 whose words name a window of a minute or less, or the rate itself
/// (Magpie's `minuteWords`, as literal word checks).
fn minuteWords(body: []const u8) bool {
    if (findIgnoreCase(body, "per second") or findIgnoreCase(body, "per-second") or
        findIgnoreCase(body, "per minute") or findIgnoreCase(body, "per-minute") or
        findIgnoreCase(body, "per sec") or findIgnoreCase(body, "per-sec") or
        findIgnoreCase(body, "per min") or findIgnoreCase(body, "per-min"))
    {
        return true;
    }
    for ([_][]const u8{ "tpm", "rpm", "tps", "rps" }) |word| {
        if (wordIgnoreCase(body, word)) return true;
    }
    if (findIgnoreCase(body, "token rate limit") or findIgnoreCase(body, "call rate limit") or
        findIgnoreCase(body, "request rate limit")) return true;
    return std.mem.find(u8, body, "每分钟") != null or std.mem.find(u8, body, "每秒") != null;
}

/// A window longer than a minute, or a plan's own limit (Magpie's
/// `longWords`, as literal word checks).
fn longWords(body: []const u8) bool {
    if (findIgnoreCase(body, "usage limit") or findIgnoreCase(body, "usage_limit")) return true;
    for ([_][]const u8{ "hit your", "reached your" }) |lead| {
        if (findIgnoreCaseIndex(body, lead)) |at| {
            const rest = body[at + lead.len ..];
            if (findIgnoreCase(rest, "limit")) return true;
        }
    }
    if (findIgnoreCaseIndex(body, "limit")) |at| {
        const rest = body[at..];
        const window = rest[0..@min(rest.len, "limit".len + 24)];
        if (findIgnoreCase(window, "resets")) return true;
    }
    if (findIgnoreCase(body, "per hour") or findIgnoreCase(body, "per-hour") or
        findIgnoreCase(body, "per day") or findIgnoreCase(body, "per-day") or
        findIgnoreCase(body, "per week") or findIgnoreCase(body, "per-week") or
        findIgnoreCase(body, "per month") or findIgnoreCase(body, "per-month") or
        wordIgnoreCase(body, "hour") or wordIgnoreCase(body, "hours") or
        findIgnoreCase(body, "hourly") or findIgnoreCase(body, "daily") or
        findIgnoreCase(body, "weekly") or findIgnoreCase(body, "monthly"))
    {
        return true;
    }
    for ([_][]const u8{ "rpd", "tpd", "rph", "tph" }) |word| {
        if (wordIgnoreCase(body, word)) return true;
    }
    return std.mem.find(u8, body, "额度已用") != null or
        std.mem.find(u8, body, "用量") != null or
        std.mem.find(u8, body, "套餐") != null or
        std.mem.find(u8, body, "限额已用完") != null or
        std.mem.find(u8, body, "小时") != null or
        std.mem.find(u8, body, "每天") != null or
        std.mem.find(u8, body, "每日") != null or
        std.mem.find(u8, body, "每周") != null or
        std.mem.find(u8, body, "每月") != null;
}

/// A limit that names a minute or less, and nothing longer or spent beside
/// it (Magpie's `minuteRate`, without its URL stripping).
fn minuteRate(body: []const u8) bool {
    return minuteWords(body) and !longWords(body) and !brokeWords(body);
}

/// A rate limit's 429 that speaks of the account's money, which a moment
/// does not mend.
pub fn moneySaid(body: []const u8) bool {
    return creditWords(body) and !minuteRate(body);
}

/// Whether the body is Qoder's queue answer (the plugin's own words).
fn queued(body: []const u8) bool {
    return findIgnoreCase(body, queued_the_request) or findIgnoreCase(body, queued_this_plan);
}

/// Whether the vendor turned the request's content away (`protectionRefused`).
fn protectionRefused(status: u16, body: []const u8) bool {
    return status >= 400 and findIgnoreCase(body, protection_words);
}

fn codeIsWalled(body: []const u8) bool {
    // wallCodes: SenseTime Raccoon's user_model_rate_limited, a bucket that
    // refills over minutes; asked again in place it only draws it down.
    // Magpie reads it as the error's `code`; the quoted code is matched here
    // (a prompt quoting it is a documented, narrower reading).
    return std.mem.find(u8, body, "\"user_model_rate_limited\"") != null;
}

/// Why a reply failed, as far as the retry schedules read it.
pub fn failure(status: u16, body: []const u8) Failure {
    if (status == 429) {
        if (moneySaid(body)) return .credit;
        return .rate;
    }
    return .other;
}

/// Magpie's own words for an account its vendor restricted (`restrictedSaid`).
fn restrictedSaid(status: u16, body: []const u8) bool {
    if (status < 400) return false;
    return std.mem.find(u8, body, wb_restricted_hint) != null or
        std.mem.find(u8, body, zcode_restricted_hint) != null or
        std.mem.find(u8, body, copilot_tos_hint) != null;
}

/// Whether a failure is one a member may be over in a moment: a busy
/// status, or a rate limit that is not the account's money or a wall.
pub fn busy(status: u16, body: []const u8) bool {
    if (busyStatus(status)) {
        return failure(status, body) == .other and
            !restrictedSaid(status, body) and
            !protectionRefused(status, body) and
            !findIgnoreCase(body, did_not_stream) and
            !findIgnoreCase(body, cut_void_words) and
            !queued(body);
    }
    if (status == 429) return failure(status, body) == .rate and !moneySaid(body) and !codeIsWalled(body);
    return false;
}

/// A failure that may be gone a moment later, with the pause before the
/// same one is asked again, the `again`'th time (0 for the first retry);
/// null when it is not such a failure, or its pause is spent.
pub fn passing(status: u16, retry_after_ms: i64, body: []const u8, again: u32) ?i64 {
    var wait: i64 = retry_pause_ms << @as(u6, @intCast(@min(again, 16)));
    if (retry_after_ms > 0) wait = retry_after_ms;
    if (wait > longest_pause_ms) return null;
    if (busyStatus(status)) {
        // an account the vendor restricted is out till it lifts it
        if (restrictedSaid(status, body)) return null;
        // a reply that ignored stream:true fails the same however often
        if (findIgnoreCase(body, did_not_stream) or findIgnoreCase(body, cut_void_words)) return null;
        // a model that answered nothing is asked again in place once
        if (findIgnoreCase(body, empty_reply)) return if (again < 1) wait else null;
        return if (again < last_retries) wait else null;
    }
    if (status == 429) {
        return if (again < rate_retries and failure(status, body) == .rate and
            !moneySaid(body) and !codeIsWalled(body)) wait else null;
    }
    return null;
}

/// How long a member may be kept for patience: its provider's own seconds
/// when set (< 0 off, 0 the fallback, else capped at 240), else the
/// fallback (the group's patience, or the 60s default).
pub fn patienceMs(provider_patience_s: i32, fallback_ms: i64) i64 {
    if (provider_patience_s < 0) return 0;
    if (provider_patience_s == 0) return fallback_ms;
    return @min(@as(i64, provider_patience_s), patience_longest_s) * 1000;
}

/// A group's Waits: its own patience seconds (0: the default — Magpie's
/// GroupPatience setting, unported, so 60s; -1: off), capped at 240.
pub fn groupWaitsMs(group_patience_s: i32, default_ms: i64) i64 {
    if (group_patience_s == 0) return default_ms;
    if (group_patience_s < 0) return 0;
    return @min(@as(i64, group_patience_s), patience_longest_s) * 1000;
}

/// A member that failed in a way that passes: when it may be asked again
/// (ms since the epoch, as `Io.Clock.real` gives it), and its own patience
/// in seconds (0: the fallback's).
pub const Busy = struct {
    ready_ms: i64,
    patience_s: i32 = 0,
};

pub const Plan = struct {
    /// How long to pause before asking the members again.
    wait_ms: i64,
    /// Indices into the list, in Magpie's order: those whose Retry-After has
    /// come by `at` first, then those still asking for time. `scratch`'s
    /// first `members.len` slots hold them.
    members: []const usize,
};

/// A member's ready time, read as its budget's end when a vendor's whole
/// seconds put it up to one second past (`replan`'s snap).
fn snappedReady(b: Busy, wait_from_ms: i64, fallback_ms: i64) i64 {
    const budget = patienceMs(b.patience_s, fallback_ms);
    if (budget > 0) {
        const end = wait_from_ms + budget;
        if (b.ready_ms > end and b.ready_ms <= end + 1000) return end;
    }
    return b.ready_ms;
}

/// Of the members that failed so in this round, those to ask again and the
/// pause before, `round` starting at 0: `retryPause` doubled per round up to
/// 30s, and no shorter than the soonest Retry-After. Each member's own
/// patience budget is counted from `wait_from_ms`; a member whose budget is
/// spent, or off, is left out. `scratch` must hold one index per member.
/// null when the rounds are spent, or no member still has budget covering
/// the pause.
pub fn replan(
    list: []const Busy,
    round: u32,
    wait_from_ms: i64,
    now_ms: i64,
    fallback_ms: i64,
    scratch: []usize,
) ?Plan {
    if (list.len == 0 or round >= replan_rounds or scratch.len < list.len) return null;
    var wait = @min(
        retry_pause_ms << @as(u6, @intCast(@min(round + 1, 16))),
        replan_longest_ms,
    );
    var soonest = snappedReady(list[0], wait_from_ms, fallback_ms);
    for (list[1..]) |b| soonest = @min(soonest, snappedReady(b, wait_from_ms, fallback_ms));
    wait = @max(wait, soonest - now_ms);
    const at = now_ms + wait;
    var count: usize = 0;
    // those back by `at` first, in their order
    for (list, 0..) |b, index| {
        const budget = patienceMs(b.patience_s, fallback_ms);
        if (budget <= 0) continue;
        if (at > wait_from_ms + budget) continue; // this member's budget is spent
        if (snappedReady(b, wait_from_ms, fallback_ms) > at) continue;
        scratch[count] = index;
        count += 1;
    }
    // then those still asking for time
    for (list, 0..) |b, index| {
        const budget = patienceMs(b.patience_s, fallback_ms);
        if (budget <= 0) continue;
        if (at > wait_from_ms + budget) continue;
        if (snappedReady(b, wait_from_ms, fallback_ms) <= at) continue;
        scratch[count] = index;
        count += 1;
    }
    if (count == 0) return null;
    return .{ .wait_ms = wait, .members = scratch[0..count] };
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

const stub_sse_error = "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"stub: stream failed\"}}\n\n";

test "a rate limit passes three times, a busy vendor twice" {
    // No Retry-After: 1s, 2s, 4s; the fourth retry is refused.
    try testing.expectEqual(@as(?i64, 1000), passing(429, 0, stub_429, 0));
    try testing.expectEqual(@as(?i64, 2000), passing(429, 0, stub_429, 1));
    try testing.expectEqual(@as(?i64, 4000), passing(429, 0, stub_429, 2));
    try testing.expectEqual(@as(?i64, null), passing(429, 0, stub_429, 3));

    // A vendor's Retry-After wins over the doubling, each time.
    try testing.expectEqual(@as(?i64, 1000), passing(429, 1000, stub_429, 0));
    try testing.expectEqual(@as(?i64, 1000), passing(429, 1000, stub_429, 1));
    try testing.expectEqual(@as(?i64, 1000), passing(429, 1000, stub_429, 2));
    try testing.expectEqual(@as(?i64, null), passing(429, 1000, stub_429, 3));

    // A 502 passes twice, whatever its body says.
    try testing.expectEqual(@as(?i64, 1000), passing(502, 0, stub_sse_error, 0));
    try testing.expectEqual(@as(?i64, 2000), passing(502, 0, stub_sse_error, 1));
    try testing.expectEqual(@as(?i64, null), passing(502, 0, stub_sse_error, 2));

    // A pause longer than 8s is left to patience, never taken in place.
    try testing.expectEqual(@as(?i64, null), passing(429, 9000, stub_429, 0));
    try testing.expectEqual(@as(?i64, null), passing(503, 9000, stub_sse_error, 0));
}

test "a money 429 is no moment's rate limit" {
    const out_of_credit = "{\"error\":{\"message\":\"insufficient credit\",\"type\":\"rate_limit_error\"}}";
    try testing.expectEqual(Failure.credit, failure(429, out_of_credit));
    try testing.expect(!busy(429, out_of_credit));
    try testing.expectEqual(@as(?i64, null), passing(429, 0, out_of_credit, 0));

    // A per-minute limit beside billing advice is still a rate limit.
    const tpm = "Rate limit reached for gpt on tokens per min (TPM). You can increase your rate limit by adding a payment method to your account at https://example.invalid/billing.";
    try testing.expectEqual(Failure.rate, failure(429, tpm));
    try testing.expect(busy(429, tpm));
    try testing.expectEqual(@as(?i64, 1000), passing(429, 0, tpm, 0));

    // A walled bucket is not asked again in place.
    const walled = "{\"error\":{\"message\":\"rate limited\",\"code\":\"user_model_rate_limited\"}}";
    try testing.expect(!busy(429, walled));
    try testing.expectEqual(@as(?i64, null), passing(429, 0, walled, 0));
}

test "a failure asked again the same has the guards Magpie gives it" {
    // A whole reply to a stream request is not a moment's failure.
    const whole = "{\"error\":{\"message\":\"the upstream did not stream\"}}";
    try testing.expect(!busy(502, whole));
    try testing.expectEqual(@as(?i64, null), passing(502, 0, whole, 0));

    // A void cut at its length fails the same every ask.
    const cut = "{\"error\":{\"message\":\"an empty reply (the model answered nothing; try again) — cut at its length, the whole output spent on reasoning\"}}";
    try testing.expect(!busy(502, cut));
    try testing.expectEqual(@as(?i64, null), passing(502, 0, cut, 0));

    // An empty reply is asked again in place once, whatever the status.
    const empty = "{\"error\":{\"message\":\"an empty reply (the model answered nothing; try again)\"}}";
    try testing.expect(busy(502, empty));
    try testing.expectEqual(@as(?i64, 1000), passing(502, 0, empty, 0));
    try testing.expectEqual(@as(?i64, null), passing(502, 0, empty, 1));

    // Response protection is about the request, not the account.
    const protected = "{\"error\":{\"message\":\"response protection is unavailable\"}}";
    try testing.expect(!busy(502, protected));

    // Qoder's queue answer is not asked again in place.
    const queue = "{\"error\":{\"message\":\"Qoder queued the request for efficient (this plan's queue: p3, 3 ahead); try again in 30s\"}}";
    try testing.expect(!busy(503, queue));

    // A restricted account is not asked again, its hint being Magpie's.
    const restricted = "{\"error\":{\"message\":\"" ++ wb_restricted_hint ++ "\"}}";
    try testing.expect(!busy(502, restricted));
    try testing.expectEqual(@as(?i64, null), passing(502, 0, restricted, 0));
}

test "patience rounds wait longer each round within the budget" {
    var scratch: [2]usize = undefined;
    var list = [_]Busy{.{ .ready_ms = 0 }};
    const wait_from: i64 = 100_000;
    var now = wait_from;
    const waits = [_]i64{ 2000, 4000, 8000, 16000 };
    for (waits, 0..) |want, round| {
        const plan = replan(&list, @intCast(round), wait_from, now, single_patience_ms, &scratch).?;
        try testing.expectEqual(want, plan.wait_ms);
        try testing.expectEqual(@as(usize, 1), plan.members.len);
        try testing.expectEqual(@as(usize, 0), plan.members[0]);
        // the request itself takes a little time each round
        now += want + 3;
    }
    // 30s more is past the 60s budget counted from wait_from.
    try testing.expectEqual(@as(?Plan, null), replan(&list, 4, wait_from, now, single_patience_ms, &scratch));
}

test "patience waits the vendor's Retry-After when longer" {
    var scratch: [1]usize = undefined;
    var list = [_]Busy{.{ .ready_ms = 10_000 }};
    // Round 0 would wait 2s, but the vendor said 5s more.
    const plan = replan(&list, 0, 0, 5000, 60_000, &scratch).?;
    try testing.expectEqual(@as(i64, 5000), plan.wait_ms);
    try testing.expectEqual(@as(usize, 1), plan.members.len);
}

test "patience orders the members back first, the later ones after" {
    var scratch: [2]usize = undefined;
    var list = [_]Busy{
        .{ .ready_ms = 20_000 },
        .{ .ready_ms = 0 },
    };
    const plan = replan(&list, 0, 0, 0, 60_000, &scratch).?;
    // 2s pause: the member ready now is first, the one still waiting after.
    try testing.expectEqual(@as(i64, 2000), plan.wait_ms);
    try testing.expectEqualSlices(usize, &.{ 1, 0 }, plan.members);
}

test "patience counts each member's own budget and snaps a second past it" {
    var scratch: [2]usize = undefined;
    try testing.expectEqual(@as(i64, 0), patienceMs(-1, single_patience_ms));
    try testing.expectEqual(single_patience_ms, patienceMs(0, single_patience_ms));
    try testing.expectEqual(@as(i64, 240_000), patienceMs(400, single_patience_ms));

    // The first member's patience is off: it is left out, and replan
    // reports none once the other's budget is spent.
    var off_list = [_]Busy{
        .{ .ready_ms = 0, .patience_s = -1 },
        .{ .ready_ms = 0, .patience_s = 10 },
    };
    var plan = replan(&off_list, 0, 0, 0, single_patience_ms, &scratch).?;
    try testing.expectEqualSlices(usize, &.{1}, plan.members);
    // Round 3's 16s pause would end at 30s, past the 10s budget.
    try testing.expect(replan(&off_list, 3, 0, 14_000, single_patience_ms, &scratch) == null);

    // A Retry-After half a second past the budget is read as its end, so
    // the member is still asked as the budget ends.
    var snap_list = [_]Busy{.{ .ready_ms = 60_500, .patience_s = 60 }};
    plan = replan(&snap_list, 4, 0, 30_000, single_patience_ms, &scratch).?;
    try testing.expectEqual(@as(i64, 30_000), plan.wait_ms);
    try testing.expectEqualSlices(usize, &.{0}, plan.members);
    // A Retry-After two seconds past it is not the budget's end.
    var late_list = [_]Busy{.{ .ready_ms = 62_000, .patience_s = 60 }};
    try testing.expect(replan(&late_list, 4, 0, 30_000, single_patience_ms, &scratch) == null);
}

test "the oracle's attempt counts" {
    // Simulate the gateway: passing retries while allowed and before any
    // patience round, then patience rounds until replan refuses. Time is
    // simulated; a try costs 3ms. The counts are Magpie's, from the core
    // `messages-429` and `messages-sse-error` oracle runs.
    const Try = struct { status: u16, retry_after: i64, body: []const u8 };
    const cases = [_]struct { t: Try, want: u32 }{
        .{ .t = .{ .status = 429, .retry_after = 1000, .body = stub_429 }, .want = 8 },
        .{ .t = .{ .status = 502, .retry_after = 0, .body = stub_sse_error }, .want = 7 },
    };
    for (cases) |case| {
        var attempts: u32 = 0;
        var again: u32 = 0;
        var rounds: u32 = 0;
        var wait_from: i64 = 0;
        var now: i64 = 0;
        var list = [_]Busy{.{ .ready_ms = 0 }};
        var scratch: [1]usize = undefined;
        while (true) {
            attempts += 1;
            now += 3; // the try
            if (wait_from == 0) {
                if (passing(case.t.status, case.t.retry_after, case.t.body, again)) |wait| {
                    again += 1;
                    now += wait;
                    continue;
                }
            }
            if (!busy(case.t.status, case.t.body)) break;
            if (wait_from == 0) wait_from = now;
            list[0].ready_ms = now + case.t.retry_after;
            const plan = replan(&list, rounds, wait_from, now, single_patience_ms, &scratch) orelse break;
            rounds += 1;
            now += plan.wait_ms;
        }
        try testing.expectEqual(case.want, attempts);
    }
}
