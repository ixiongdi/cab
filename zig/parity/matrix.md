# Parity matrix — Magpie oracle vs cabz

Reference: Magpie `fd47b45cd1ed5a404c950ac84e6608194a7e1083`, terminal build
(`nogui grpcnotrace`, Go 1.26.8). The oracle is built by
`zig/scripts/go-oracle.ps1`; the differential harness is
`zig/scripts/parity.ps1` + `zig/tools/parity_driver.py`.

States:

- **verified** — differential suite green for the listed scope.
- **ported** — implemented, not yet covered by a green differential case.
- **approximate** — implemented but known to differ from the oracle; the
  difference is listed.
- **missing** — not implemented; must fail loudly (404/501), never silently
  pretend.

## Harness

| Capability | State | Evidence |
| --- | --- | --- |
| Pinned oracle build (nogui, Go 1.26.8) | verified | `zig/.oracle/manifest.txt`; `magpie --version` = `oracle-fd47b45c` |
| Deterministic upstream stub (JSON/SSE, request log) | verified | `zig/tools/upstream_stub.py`; `stub.log` in each parity sandbox |
| Normalized HTTP/SSE comparison + first-diff reporting | verified | `parity_driver.py --self-test`; injected `PONG`/`PANG` detected |
| Upstream-request comparison (auth scheme, key identity, body) | verified | `core` run records both gateways' stub requests |
| Harness self-test fails on injected difference | verified | `python zig/tools/parity_driver.py ... --self-test` exits 1 on mutation |
| File-state capture | verified | `parity.ps1 -CaptureFiles` copies oracle `data/` (providers.json + `.bak`, caller-keys.json, usage.jsonl, routing/, affinity.json, served.json) and cabz logs into `zig/parity/out/<run>/` |
| Fixture corpus from Magpie `testdata` | verified | `zig/parity/fixtures/magpie/` (literal bytes) |
| Oracle isolation from live data | verified | portable `data/` sandbox under `%TEMP%`, loopback port, `MAGPIE_NO_ACCOUNTS=1`, `MAGPIE_PARTNERS=off` (the asynchronous usemagpie.ai partner fetch would change the oracle's preset rows 71→77 mid-run; partner presets are out of scope) |

## Gateway surface (current observed differences)

| Capability | State | Difference / evidence |
| --- | --- | --- |
| `GET /` info endpoint | verified | `magpie/views.zig` inserts the oracle's keys in sorted order and a unit test compares the exact bytes (`pid`/`serves` local only); `magpie/serve.zig` answers it in Magpie mode. Core `info` passes |
| `GET /v1/models` | verified | Magpie mode lists saved groups, found groups and provider model rows from `providers.json` (`views.entries`), with the oracle's `first_id`/`last_id`/`has_more`, `created_at`, `magpie_label`, `native_endpoints`, `cache-control` and `etag`/`If-None-Match`; core `models` passes. Catalog/account/alias rows and prices are M4 (a model the catalog would add is missing, and `imagesUnknown`/no-price fields are not in this endpoint) |
| Member naming (`X-Magpie-Provider`/`X-Magpie-Model`, body `model` echo) | verified | `src/member.zig` ports `member.go`: headers on every reply (count_tokens none), asked reference rewritten into `model`/`message.model`/`response.model` for whole JSON and each SSE line; core `messages-json`, `messages-sse`, `count_tokens`, `chat-*`, `responses-*` pass |
| Thinking injection (`thinking:{type:"disabled"}`) | verified | `gateway.zig` `thinkingOffUnlessAsked`: non-Claude model on an Anthropic-format upstream, count_tokens exempt; core `messages-json`/`messages-sse` pass |
| Responses phases and output_text annotations | verified | `src/phase.zig` ports `phase.go` + `output_text_shape.go`: whole replies phased/annotated at the end; streams hold an unphased message's `output_item.done` until the next non-reasoning item or the reply's end (512-event cap). Relay half verified by core `responses-json`/`responses-sse`; translated streams' phases not ported yet |
| Anthropic non-stream pass-through | verified | core `messages-json` passes |
| Anthropic SSE pass-through | verified | core `messages-sse` passes |
| `count_tokens` | verified | core `messages-count-tokens` passes; a candidate that would need translation is skipped and the request answers 501 — never a billed completion |
| OpenAI Chat (JSON/SSE) | verified | core `chat-json` and `chat-sse` pass |
| OpenAI Responses (JSON/SSE) | verified | core `responses-json` and `responses-sse` pass |
| Gemini `:generateContent` / `:streamGenerateContent` | missing | cabz has no Gemini client/upstream path; `/v1beta/*` answers 501 in Magpie mode |
| Upstream error bodies | verified | core `messages-429` passes: the vendor's body is kept byte for byte but for `error.message`, which says `Provider: vendor words (HTTP 429, rate_limit_exceeded)`; headers are the kept `content-type`, `x-magpie-provider`/`-model` and `retry-after`. Scoped to a status error on a same-protocol upstream; `saysBusy`/`tooLong`/413 hints and region/endpoint notes are not ported |
| Upstream SSE error events | verified | core `messages-sse-error` passes: nothing is sent until content, the patience pause's keepalives commit the stream's 200 (`text/event-stream; charset=utf-8`, no member headers), and the final answer replays the last try's held raw bytes (the vendor's own error event). Both sides make 7 upstream attempts (`stub.log`) |
| Retry scheduler (`passing` + patience `replan`) | verified | `src/retry.zig` + the `gateway.zig` queue: passing 1s/2s/4s (Retry-After ≤8s; 3 rate, 2 busy, 1 empty reply), patience 2s/4s/8s/16s/30s over 12 rounds with per-member budgets and Retry-After snap, `noteBusy` dedupe, chosen members appended after the current one. Core `messages-429` makes 8/8 upstream attempts and `messages-sse-error` 7/7 (`stub.log`). Bulk rest curves/sink queues stay approximate (next row) |
| Gateway auth (`sk-magpie-*`, caller keys, loopback rules) | verified | Magpie mode wires `magpie/auth.zig`: lanGuard on every route, unshared network refusal (plain text, as `http.Error`), dead/unknown keys 401, browser-rebound refusal; legacy `--cab` still checks only `gateway_key`. Core `admin-unknown-key` passes |
| Admin API `/v1/magpie/admin/*` | verified (read and group writes) / approximate (rest) | `views.zig` + `serve.zig`: GET `providers`, `gateway-keys`, `routing-groups` and one group (id or ref); POST `routing-groups/{create,update,delete}` with `adminGroupWrite`/`SaveGroup`/`DeleteGroup` semantics, persisted through `providers_json.save`; all `no-store`, browser/admin/own-host gates. Core `admin-providers`, `admin-gateway-keys`, `admin-routing-groups`, `admin-unknown-key`, `admin-group-{create,get,update,delete}` pass. Approximate: no catalog/presets/plugins/sign-ins, so providers lack `movable`/`movesTo`/`noNew`; models and members carry `imagesUnknown` and no prices/context; templates are computed from the price-less model set; `clock.offset` comes from the OS but has no IANA zone name (0 elsewhere); spend scans `usage.jsonl` by Magpie's counting rules but cost is 0/unpriced without the catalog, and the sandbox's protocol cases carry no caller key so it shows zeros; found-group deletion (hidden marker), the delete-time reference/classifier check, agent moves on rename/delete, member/pattern validation and the `moved` field are not ported; the router's provider snapshot is read at startup, so a new group reaches routing after a restart (views see it at once). Provider/keys/login mutations and group `save`/`copy`/`switch`/`arrange`/`pick`/`defaults`/`template`/`share`/`import`/`show` answer 501; an action the API doesn't name answers the oracle's 404 |
| `/api/*` Magpie endpoints | approximate | `hello`/`version`/`tags`/`show` implemented; `/api/chat` and `/api/generate` answer 501 with an Ollama-shaped error. Legacy CAB management stays on `/api/*` only in `--cab` mode |
| Affinity (`auto/session/turn/off/strict`) | approximate | `off` now reads no pin; no turn mode; Magpie file shape not used |
| Key routing modes (`smart/order/rotate/usage/weight/drain/pace/pace-drain`) | approximate | rotate/order/weight approximated; usage/drain/pace missing |
| Group modes (`match/off/pick/weights/former/found`) | approximate | subset; `former`/`re:`/rules/classifier missing |
| Retry/rest/sink/patience/firstToken | approximate | the passing/patience scheduler and its attempt counts match (row above); rest curves (`restAfterMarked`), sink queueing, firstToken waits, `routedThere`/`regionRefused`/`turnedAway` and the hold limits (`holdLongest` 15s, `holdMost` 1 MiB, watch clock) are not equivalent |
| Holding a 200 stream before content | verified | core `messages-sse-error`: events are held until one says content (or fails), so a try can still fail over; through a patience pause a streaming agent is kept alive after 3s with `: keepalive` every 5s, committing the 200 (Magpie's `pauseAlive`); a passing pause sends none. `Retry-After` on the final answer comes from the vendor's own header only, and hold limits are unported (MIGRATION) |
| CORS / OPTIONS | verified | Magpie mode answers the oracle's JSON catch-all 404 for unknown and wrong-method paths (core `options-messages` passes). Legacy `--cab` mode grants CORS only to loopback origins and answers OPTIONS 204, which stays a deliberate difference |
| Provider fallback chain | approximate | cabz `routes[].fallback`; Magpie provider `fallback` dropped by the importer |
| Usage ledger (`usage.jsonl`, `routing/<date>.jsonl`) | approximate | `magpie/usage_ledger.zig` ports storage: line append, tolerant replay, local-day routing files with numbered 256 MiB parts. Record schema/aggregation (M4/M5), affinity/`served.json`/`quotas.json`, and gateway wiring are still missing; non-Windows routing days are UTC |
| Quotas / caller-key limits / spend caps | missing | not implemented |
| Catalog / models.dev / presets | missing | not implemented |
| Drop-in appdir | approximate | `magpie/appdir.zig` ported with unit tests and used by default startup (`--data-dir`/`--magpie` override); Windows moved user folders (known-folder API) not recognized, see MIGRATION |
| Drop-in server (default mode, 3425) | verified | `magpie/serve.zig`: `MAGPIE_ADDR` > settings port > 3425, one listener, lanGuard on every route, info/Ollama reads/models/admin API (reads and routing-group writes), gateway delegation, explicit 501s, and the Go mux's JSON catch-all 404 for unknown/wrong-method paths. All 22 core cases pass through it |
| CLI (`serve`, `providers`, `groups`, `models`, `usage`, `gateway-key`) | approximate | default mode: `serve` and `gateway-key list` (secret-free TSV); `providers`/`provider`/`keys`/`models`/`groups`/`group`/`usage` exit 1 naming M4/M5/M6 (table output needs catalog/agents); `--cab` keeps the old read-only commands. `--help`/`--version` touch no folders |
| providers.json read/write | ported | `magpie/providers_json.zig`: lossless raw-document store, `keysOn`, groups, `.bak` recovery and edit-safe save; Magpie mode reads it at startup for routing and per request for the views; routing-group create/update/delete write through it (provider writes are M6). Validation is top-level only and `.bad-` stamps are UTC (semantic, not byte, parity) |
| settings.json read/write | approximate | `magpie/settings_json.zig`: gateway field views, `MAGPIE_ADDR` > saved port > 3425 (used at startup), `.bak` recovery, empty/BOM-only file as defaults, edit-safe lossless save; LAN/key views read per request. Known differences: Go's `saveOwn` `normal()` UI defaults and consent merge aren't reproduced, unknown fields are kept (Go drops them), and write validation covers the gateway fields' types only |
| Model refs (`auto/`, `group/`, `[1m]`, `:effort`, `#account`) | approximate | `magpie/refs.zig`: `sameModel`, `slug`, `autoGroupId`, `canonicalRef`/`groupIdOf`/`isGroupRef`/`sameRef`, member-effort levels, account split, `strip1m`/`splitProviderModel`, with the Go test tables as unit tests. `GroupFor`/`Resolve`/`PublicRef` (saved groups, catalog, group names) and account routing are M2/M4; case folding is ASCII only |
| Timeouts / cancellation / graceful shutdown | missing | only per-request arena lifetime; no upstream first-byte timeout |

## Reproduce

```powershell
# one-time oracle build (pinned toolchain)
powershell -File zig/scripts/go-oracle.ps1

# differential suite (isolated sandbox under %TEMP%)
powershell -File zig/scripts/parity.ps1 -Suite core

# one area
powershell -File zig/scripts/parity.ps1 -Filter messages-json -KeepSandbox
```

Every run writes `zig/parity/out/<run>/report.json` with both sides'
normalized responses and upstream requests. The sandbox is deleted on
success unless `-KeepSandbox`; evidence is kept on failure.

Never point the harness at `~/.config/magpie`, `~/.cabz`, or the live Magpie
on 3425. The sandbox seeds fake keys only.
