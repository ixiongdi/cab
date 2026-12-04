# Magpie Go → Zig migration

Reference checkout: `C:\Users\ixion\workspace\magpie`
Pinned commit: `fd47b45cd` (2026-12-03)
Target: this directory (`cab/zig`), a private Zig Magpie.

Method follows the tsc/Bun pattern: **port, don't redesign**.

- Keep Magpie's data files, module boundaries, API shapes, and behavior.
- The Go implementation is the oracle; differential tests compare normalized
  config/routing/HTTP/SSE output.
- Port one verifiable module at a time; unimplemented features stay out
  behind a clear error rather than being silently approximated.
- Reuse Magpie fixtures and tests where possible.

## Status

| Magpie area | Go source | Zig status |
| --- | --- | --- |
| appdir | `internal/appdir/appdir.go` | `magpie/appdir.zig`: portable `data/`/`.portable`, XDG config/cache, logs; Windows known-folder lookup is a documented gap |
| providers.json reader | `internal/provider/provider.go` | `magpie/providers_json.zig`: raw-document store with typed `Provider`/`KeyAccount`/`Group` views, multi-endpoint, multi-key, groups, baseAPI; unknown fields preserved |
| providers.json writer | `internal/provider/provider.go`, `internal/lastgood`, `internal/steady` | atomic temp+sync+rename, last-good `.bak`, hand-edit refusal, `.bad-<time>` for zeroed files, derived `matched` stripped; `internal/edit/file.go` symlink/hardlink rules not yet ported |
| settings.json | `internal/settings` | `magpie/settings_json.zig`: raw-document store, gateway field views (port/LAN/CORS/allowIPs, group defaults, bare ids, per-model maps, retention), `MAGPIE_ADDR` > saved port > 3425, `.bak` recovery, empty file as defaults, edit-safe save; Go's save-time `normal()` defaults and consent merge are documented gaps |
| model refs | `internal/provider/{autoref,bare}.go`, `group.go`, `groupeffort.go`, `groupaccount.go`, `internal/catalog/samemodel.go`, `provider.go` `Slug` | `magpie/refs.zig`: `sameModel`/`slug`/`autoGroupId`, `canonicalRef`/`groupIdOf`/`isGroupRef`/`sameRef` (`auto/<model>` ⇄ `group/auto-<slug>`, `[1m]`, `:effort`), member-effort levels, account split, `strip1m`/`splitProviderModel`; `GroupFor`/`Resolve`/`PublicRef` need saved groups/catalog and arrive with M2/M4 |
| caller keys / auth | `internal/access`, `internal/gateway/lan.go`, `admin.go` | `magpie/caller_keys.zig` + `magpie/auth.zig`: key order, constant-time match, scopes, admin 401/403 shapes; **wired in Magpie mode** (`magpie/serve.zig`): lanGuard on every route, browser/own-host refusals, admin scope; the CAB-native mode still checks only `gateway_key` |
| providers / keys / accounts | `internal/provider/keys.go`, `account.go` | keys parsed; rotate/order/weight; per-key cooldown; accounts pending |
| groups | `internal/provider/group.go` | members, nesting, manual/ordered/weighted; match/off; patience; firstToken (passthrough) |
| routing / fallback | `internal/gateway/routing.go`, `fallback.go`, `patience.go` | `retry.zig`: Magpie's passing pauses (1s, 2s, 4s, or Retry-After ≤8s; 3 for a rate limit, 2 for a busy 5xx, once for an empty reply) and patience rounds (`replan`: 2s, 4s, 8s, 16s, then 30s; 12 rounds; each member's 60s/group/provider budget, Retry-After snap); `gateway.zig` runs the queue with `noteBusy` dedupe and keeps a streaming agent alive through patience pauses (core `messages-429`: 8/8 attempts, `messages-sse-error`: 7/7) |
| gateway | `internal/gateway/gateway.go` | core HTTP/SSE, Anthropic/Chat/Responses; held streams (nothing reaches the agent until content, so a try can still fail over; keepalives commit the 200 after 3s); a vendor status error is held too and answered from the vendor's own body with the message spliced (`error_shape.keptError`), or rebuilt in the client's shape; `magpie/serve.zig` is the drop-in server: info, `/api/{hello,version,tags,show}`, `/v1/models`, `/api/{chat,generate}` 501 |
| management API | `internal/gui` | Magpie admin API in `magpie/serve.zig` + `magpie/views.zig`: read-only GETs `providers`, `gateway-keys`, `routing-groups`, one routing group (by id or ref), and POST `routing-groups/{create,update,delete}` with the editor's save/delete semantics; other named actions answer 501, unknown ones 404, all with `Cache-Control: no-store`. CAB-native provider/group/route CRUD stays on `/api/*` only with `--cab` |
| CLI | `internal/cli` | default Magpie mode: `serve`, `gateway-key list`; the listing commands exit 1 with the milestone; `--cab` keeps the old `providers`/`groups`/`routes`/`gateway` |
| GUI (Wails) | `internal/gui` | embedded management SPA: providers/groups/routes/gateway/usage; Wails shell not ported |
| plugins / MCP / artifacts | `internal/plugin`, `internal/artifact` | not ported |
| agents / sessions / catalog | `internal/agent`, `internal/sessions`, `internal/catalog` | not ported; Magpie mode's model/group views use saved providers only |
| quota / affinity | `internal/gateway`, `internal/provider` | session/key affinity persisted with TTL; `affinity.json`/`served.json`/`quotas.json` shapes pending M2/M5; `off` now reads no pin |
| usage ledger (storage) | `internal/usage/usage.go`, `internal/gateway/history.go` | `magpie/usage_ledger.zig`: `usage.jsonl` append + tolerant replay, `routing/<day>.jsonl` with numbered parts, local-day naming (Windows; UTC elsewhere); not yet wired to requests |
| differential harness | oracle + `internal/gateway/testdata` | M0 done: pinned oracle, Python stub, normalized HTTP/SSE + upstream-request diff, literal fixtures |

## M0 — differential harness (done)

- Pinned toolchain: Go 1.26.8 at
  `%LOCALAPPDATA%\cab-tools\go1.26.8` (checksum verified against go.dev).
- `scripts/go-oracle.ps1` verifies the Magpie pin `fd47b45cd`, refuses a
  dirty tree, builds `nogui grpcnotrace` with `GOTOOLCHAIN=local`, and writes
  `zig/.oracle/manifest.txt` (version, hash, `go version -m`).
- `tools/upstream_stub.py` serves the fixtures in
  `parity/fixtures/upstream/`, logs every upstream request (method, path,
  headers, body) as JSONL, and injects deterministic 429/500/SSE-error
  responses by model name (`stub-429`, `stub-500`, `stub-sse-error`).
- `tools/parity_driver.py` sends each case to the oracle and to cabz,
  normalizes JSON/SSE (`id`, timestamps, latency, version, `sequence_number`,
  ports), compares an allowlisted header set and the upstream requests both
  gateways made, and reports the first difference by path. `--self-test`
  proves an injected difference exits 1.
- `scripts/parity.ps1` starts the stub, the oracle (portable `data/` sandbox
  under `%TEMP%`, `MAGPIE_ADDR`, `MAGPIE_NO_ACCOUNTS=1`,
  `MAGPIE_PARTNERS=off`) and cabz in its
  default Magpie mode (`--data-dir`, same copied `providers.json` and
  `caller-keys.json`), on free 13000+ ports; `-CabzMode legacy` switches to
  the old `--config` mode. It never touches `~/.config/magpie`, `~/.cabz`,
  or the live Magpie on 3425. `MAGPIE_PARTNERS=off` keeps the oracle from
  fetching `usemagpie.ai/api/partners`: the plugin-market presets are out of
  scope (`parity/matrix.md`), and the oracle's asynchronous fetch made its
  preset list change mid-run (71 rows before, 77 after), which is not a
  gateway difference.
- `parity/matrix.md` is the per-capability ledger; `parity/fixtures/magpie/`
  holds literal copies of Magpie's recorded SSE/JSON fixtures
  (`clinepass_stream.sse`, `copilot_rotating_ids.sse`,
  `grok_reasoning_then_call.sse`, `reasoning-uncounted-deepseek-anthropic.sse`,
  `responses_text_no_annotations.*`, `vertex_openai_thoughts.sse`,
  Claude Code tool/toolsearch captures, `workdir/codex-0.162.0.json`,
  models.dev/OpenCode/Zen snapshots).

First parity gaps found by the core suite: retry counts and the final error
body/error-SSE headers are closed by the M2/M3 pass below (both error cases
now match the oracle byte for byte after normalization, including the 8 and
7 upstream attempts). The `/v1/models` cache fields/list ids and the admin
views and routing-group writes are closed by the M1/M6 slices below: the
core suite now passes 22/22. Remaining approximations are catalog-derived
(no prices/context/images, M4) and the wider admin actions (M5/M6); they
are listed in `parity/matrix.md`.

## M1 — drop-in wiring (this pass)

`src/magpie/serve.zig` is the Magpie-mode server: the default when `cabz` is
started without `--cab`.

- Address: `MAGPIE_ADDR` > `settings.json` `port` (0/out-of-range → 3425) >
  3425, split like Go's `SplitHostPort`; `localhost` maps to loopback; an
  address that cannot be parsed fails the start, never falls back. The
  listener is shared by one thread per connection, as the legacy server is.
- Every route runs `lanGuard`: a request from another computer is refused
  unless `settings.lan` or listening beyond loopback, and needs an enabled
  caller key; a dead key (expired, issuer gone, off) is refused on loopback
  too; a browser that reached loopback under a foreign `Host` is refused.
- `/` (and `/v1`, `/v1/`) answers the oracle's info JSON (36 APIs, catalog
  count, pid/serves only for local requests) from
  `magpie/views.zig`; `/api/hello`, `/api/version`, `/api/tags`,
  `/api/show`, `/v1/models`, `/models` are read-only views over the raw
  `providers.json`; `/api/chat` and `/api/generate` answer 501.
- `/v1/magpie/admin/*` answers the oracle's read-only GETs (`providers`,
  `gateway-keys`, `routing-groups`, and one group by id or ref) and the
  routing-group writes `create`, `update` and `delete`, each answered as
  `groupsState` with `Cache-Control: no-store`; browser refusal, admin
  scope and `OwnHost` gate every admin request. The views are reduced where
  catalog or sign-in data is missing: no prices/context/images (members and
  models carry `imagesUnknown: true`), spend is zero and unpriced when no
  caller key is on the usage record, and `clock` has the OS offset but no
  IANA zone name. Named admin actions this port lacks answer 501 (M5/M6);
  unknown actions and unlisted paths answer the oracle's 404.
- `/v1/messages`, `/v1/messages/count_tokens`, `/v1/chat/completions`,
  `/v1/responses` are handed to the existing gateway core; other known
  Magpie APIs answer 501 with the path and milestone. Unknown paths and
  known paths with the wrong method answer the Go mux's JSON catch-all 404
  (`not_found_error`, the list of served APIs), not a plain-text 404/405.
- Magpie `authHeader` now maps to the upstream key headers: `""` (the
  default) sends both `x-api-key` and `Authorization: Bearer` to a
  third-party Anthropic endpoint, `"x-api-key"`/`"bearer"` narrow to one;
  `api.anthropic.com` always gets `x-api-key` alone, and Chat/Responses
  get Bearer. A cabz-native config still chooses with `auth` (`auto`,
  `both`, `x-api-key`, `bearer`). The old hardcoded Bearer 401'd Anthropic
  keys; the old single-header default failed relays that check both.
- Upstream `accept` is `application/json, text/event-stream`, matching the
  oracle byte for byte (the order is part of the request).
- `count_tokens` is forwarded only to an Anthropic endpoint; a provider
  that would need translation answers 501 instead of running a billed
  completion.
- `affinity = off` reads no pin (recording was already gated).
- The legacy CAB management API's CORS grant is now echoed only for
  loopback origins (`localhost`, `127.0.0.1`, `[::1]`, any port); other
  origins get `Vary: Origin` and no grant, so a web site can no longer read
  `/api/*` from this computer.
- CLI: default mode accepts `serve` and `gateway-key list` (secret-free
  TSV: id, name, admin, on/off); the listing commands exit 1 naming
  M4/M5/M6; `--cab` keeps the old commands. `--help`/`--version` touch no
  folders. `scripts/test-cc.ps1` gained `-MagpieHome` (address from
  `MAGPIE_ADDR`/settings, key from `caller-keys.json`, model derived from
  `providers.json`) and now kills only the `claude.exe` PID it started.
- Magpie mode loads `providers.json` once at start for routing and reads
  settings/caller-keys per request for the auth gates and views; provider
  file edits are not hot-reloaded yet (M2/M6). No request log or
  `usage.jsonl` is written yet (M5); the legacy `--cab` mode keeps its own
  JSONL log.

Known differences of the Magpie mode are listed in `parity/matrix.md`.
The differential core suite (22 cases) passes 22/22: `info`, `models`,
`messages-json`, `messages-sse`, `messages-count-tokens`, `messages-429`,
`messages-sse-error`, `chat-json`, `chat-sse`, `responses-json`,
`responses-sse`, `admin-providers`, `admin-gateway-keys`,
`admin-routing-groups`, `admin-unknown-key`, `admin-group-create`,
`admin-group-get`, `admin-group-update`, `admin-group-delete`,
`keep-alive`, `chunked-request`, `options-messages`. The run is
`zig/parity/out/<run>/report.json`; the oracle is the pinned
`fd47b45cd` build with `MAGPIE_PARTNERS=off` (see M0), so the
plugin-market preset fetch cannot change its answer mid-run.

### Admin views and routing-group writes (M6 slice)

`views.routingGroupsBody` is `groupsState`: the saved groups then the ones
magpie finds (`auto/<model>`), each with resolved `memberInfo` rows
(`of`, `imagesUnknown`), `ready`, `holds`/`offers`/`shared`/`patterns`,
the models a group can be made of, the skippable providers, the editor's
six templates, `clock` (`offset` only), `defaults`, and the caller keys
(masked with `spend`). `views.groupById` takes an id or a ref (`group/…`,
`auto/…`, lowercase, trimmed, `magpie/` stripped) as `adminGroup` does.
`views.createGroup`/`updateGroup`/`deleteGroup` port `adminGroupWrite` and
the app's `save`/`delete` for the fields parity sends:

- create refuses `from` (400), an id any group or found group has (409),
  a bad slug (400); the id defaults to `GroupSlug(name)`; an empty
  `members` and `match` is 400 with SaveGroup's words.
- update names the group to change with `from` (else `id`), merges the
  body's allowed fields over the stored group (renaming keeps its
  position), can save over a found group (a stored group then overrides
  it), and 404s an unknown group.
- delete takes `ids` (all or nothing) or `id`, 404s a missing group, and
  removes stored groups; deleting a found-only group (Magpie's hidden
  marker) is not ported and 404s.
- every write persists through `providers_json.save` (`.bak`, atomic
  rename) and answers the new `groupsState`.

Known differences in this slice (M2/M5 detail, recorded in the matrix):
member existence/pattern matching, the delete-time check for a group that
another group or classifier still names, `former`/`off`/weights/effort-map
cleaning, account checks, agent moves on rename/delete, the `moved`
answer field, hidden markers for found groups, and catalog-derived
prices/context/images. The serving router's provider snapshot is loaded
at startup, so a written group shows in the admin answers and in routing
after a restart, not in routing of the already-running process (M2 hot
reload). `gateway-keys` spend scans `usage.jsonl` with
Magpie's counting rules (rejected/reported/probe/computer excluded,
`handed_on` adds no calls, tokens are input+output+cache_write, unpriced
calls counted); the protocol cases carry no caller key, so the sandbox
shows zeros, and cost is 0 pending the catalog (M4).

### Relay behaviors ported (M1 continuation)

- `src/member.zig` (`internal/gateway/member.go`): every reply names its
  member — `X-Magpie-Provider` (provider id) and `X-Magpie-Model`
  (`provider/model` served) — and the body's `model` says the reference
  the agent asked for whenever the try went out under another name
  (`model`, `message.model`, `response.model`; count_tokens replies carry
  no member headers, as the oracle's countOn sets none). Whole JSON and
  each `data:` line are rewritten in place, lines buffered across chunk
  boundaries, every other byte kept. 5 tests from Go's member tests.
- `src/phase.zig` (`internal/gateway/phase.go` +
  `output_text_shape.go`): a relayed Responses reply's assistant messages
  get `phase` "commentary" (before a later non-reasoning item) or
  "final_answer" (the last non-reasoning item, completed reply only), and
  its `output_text` parts get the `annotations:[]` list OpenAI's own
  replies carry. Whole replies are phased at the end; streams hold a
  message's `output_item.done`, with what follows, until the next
  non-reasoning item (commentary) or the reply's end (final answer;
  incomplete/failed/error release unphased), up to 512 held events. Runs
  before member naming, so a re-marshaled event is named like the rest.
- `gateway.zig` relay details: upstream `accept` order
  (`application/json, text/event-stream`), `anthropic-version`/`-beta`
  only for an Anthropic upstream, `thinking:{type:"disabled"}` injection
  for a non-Claude model on an Anthropic-format upstream (count_tokens
  exempt), `authHeader` auth scheme, and the Go mux's JSON catch-all 404
  for unknown and wrong-method paths (`not_found_error`).

### Retry scheduler and error shaping (M2/M3 pass)

`src/retry.zig` ports `internal/gateway/{fallback,patience,routing}.go`'s
decision functions and `src/error_shape.zig` ports the error/stream-event
reading (`upstream_said.go`, `kept_error.go`, `provider/test.go`'s
`APIError`/`streamEvent`, `fallback.go`'s scanner). `gateway.zig` now runs
Magpie's queue:

- **passing**: the same last candidate again after 1s, 2s, 4s (or the
  vendor's `Retry-After`/`Retry-After-Ms`, whichever is ≤8s): three times
  for a rate limit (`failure == rate`, no money/wall words), twice for a
  busy status (408, 500, 502, 503, 504, 529, 520–524) unless the words say
  the account is restricted, the reply ignored `stream:true`, it was cut
  on reasoning, it was an empty reply (once), or it was queued. `again`
  counts passing retries globally and only while no patience round has
  begun.
- **patience**: once the last candidate fails in a way that passes and the
  fallback has a budget (`patience_ms` = the longest member budget), a
  busy member is noted (`noteBusy`, deduped by provider+model, ready at its
  Retry-After) and `replan` picks the members and the pause: 2s, 4s, 8s,
  16s, then 30s, no shorter than the soonest ready time, each member's
  budget counted from the round's start with Magpie's one-second snap.
  Gaps of 12 rounds or a spent budget end the loop. Members chosen are
  appended after the current one, as Magpie asks them in turn. A group's
  patience is `-1` off, `0` the default (Magpie's GroupPatience setting is
  not ported, so 60s), else capped at 240s; a provider's `patience` wins
  over the group's.
- **holding**: a 200 stream's events are held until one says content, so
  an error in it (or a group member's stream that ended empty) can still
  fail over with no byte of it sent. Through a patience pause a streaming
  agent is kept alive (Magpie's `pauseAlive`): after 3s without a word, a
  `: keepalive` comment at most every 5s, which commits the stream's 200
  with `content-type: text/event-stream; charset=utf-8` and no member
  headers — from then on the final answer is the stream's error, never a
  status. A passing pause sends no keepalive (Magpie's
  `pauseUntilReaddressed`).
- **final answer**: a vendor status error whose upstream speaks the
  client's shape is kept byte for byte but for `error.message`, which is
  Magpie's words (`Provider: vendor words (HTTP <status>, <code>, request
  id …)`); other shapes are rebuilt in the client's shape, keeping an
  OpenAI-shaped vendor's string `code`/`param`. The headers are the kept
  content type, `X-Magpie-Provider`/`X-Magpie-Model` and `Retry-After`
  (rounded up to whole seconds) when the vendor named one. A stream that
  was committed replays the held raw bytes (the vendor's own error event).
  `messages-429` and `messages-sse-error` pass with the oracle's 8 and 7
  upstream attempts (counted in `stub.log`).
- **real agent check** (2026-12-04): the real Claude Code CLI, headless with
  a 120s hard timeout, printed `CAB ok` through `cabz serve` on an isolated
  ephemeral port against the Anthropic SSE stub (`scripts/test-cc.ps1
  -MagpieHome` over a temp data dir; no live Magpie or `~/.config/magpie`
  touched, fake keys only).

Known differences not yet ported (kept out of the parity claims):

- `routedThere`, `regionRefused`, `protected`/`sameRefusal`, `turnedAway`,
  `lastSpent`, `codexReset`/codexBusy, `tooQuiet`/`outlives` and the
  auto-reset branches of the Go loop.
- `saysBusy`, `tooLong` (context-length rewrites), `requestBytesHint`
  (413), policy/refusal handover, `rightAPINote`, `Explain`/region
  notices, redaction and `retell`'s HTML-escaped string variant.
- `Rest` curves: cabz still rests on its own retryable set and
  `fallback_cooldown_seconds`, not Magpie's per-vendor `restAfterMarked`;
  the sink queue is a health marker, not the pause-and-turn queue.
- `Retry-After` is read as whole seconds only (no fractional floats, dates
  or reset headers) and capped at 60s (Magpie's `longestWait` is longer);
  the final `Retry-After` is written from the vendor's own header, not the
  soonest computed rest when the vendor said nothing.
- Hold limits: `holdLongest` 15s, `holdMost` 1 MiB, the watch clock's
  `onClock`/`holdLead`/`holdThinking` releases and Codex's quiet limits
  (a vendor that only sends leads can hold a stream longer than Magpie
  would); `settle`'s refusal detection with nothing said.
- Translated (cross-protocol) SSE replies still commit on the first byte
  and do not classify an in-stream error; their status errors now feed the
  same retry loop and final answer.
- A lone provider's empty 200 reply is relayed as it came (Magpie's
  `emptyFails` is a group member with another after it); refusals are
  relayed as content instead of being handed to the next member.


## Ported this pass

- `src/magpie_config.zig`: reads Magpie `providers.json` (providers, keys,
  groups, base API choice) and maps to the cabz runtime config.
- `--magpie PATH`: run directly against `~/.config/magpie/providers.json`.
- Read-only `/api/providers`, `/api/groups`, `/api/routes`, `/api/gateway`.
- Provider health, retry, fallback; group candidate expansion.
- `src/magpie/appdir.zig`: `internal/appdir` — portable `data/`/`.portable`,
  XDG config/cache/state folders, shared-folder refusal, mac `.app` and Linux
  AppImage exe placement, executable symlinks followed. 9 unit tests.
- `src/magpie/fsutil.zig`: `steady`/`lastgood`/`edit.WriteAtomic` — Windows
  retry reads/renames (50×10ms), temp+sync+rename writes, `<file>.bak` of
  the last good generation, refusal of a hand edit that doesn't parse
  (`error.Edited`), `.bad-<time>` copies of empty/all-zero files, stale temp
  reaping. 6 unit tests.
- `src/magpie/json_doc.zig`: lossless parsed JSON with insertion order and
  exact large numbers; writes two-space indent + trailing newline. 4 tests.
- `src/magpie/caller_keys.zig`: `internal/access` — key store, constant-time
  key match, admin scope gates, masking, RFC 3339 expiry, default sharing
  key. 11 tests.
- `src/magpie/auth.zig`: `internal/gateway/lan.go` + `admin.go` — key order
  (Bearer, x-api-key, x-goog-api-key, `?key=`), loopback test, own-host
  test, browser refusal, admin 401/403 bodies. 6 tests.
- `src/magpie/providers_json.zig`: `internal/provider` — raw-document
  `Store` with `Provider`/`KeyAccount`/`Group` views, `keysOn` (first key +
  on accounts, deduped), fallbacks/models/headers, `.bak` recovery,
  edit-safe lossless `save`, derived `matched` stripping. 9 tests.
- `src/magpie/settings_json.zig`: `internal/settings` — raw-document
  `Store` with views for the gateway fields (`port`, `lan`/`lanKey`/
  `lanKeyId`, `corsOrigins`/`allowIPs`, `groupSink`/`groupFirstToken`/
  `groupPatience`, `bareModelIDs`/`bareModelIDsOnly`, `fullContext`/
  `compactAt`, `modelNames`/`modelIDs`/`modelSameAs`/`modelWires`/
  `modelAPIs`/`modelCompacts`/`modelOutputs`, `gatewayKeepDays`/`MB`),
  `checkPort` (0 or 1024–65535) and `gatewayAddr` (`MAGPIE_ADDR` > saved
  port > 3425), `.bak` recovery, an empty or BOM-only file as the defaults
  (unlike providers.json), and edit-safe lossless `save`. 10 tests.
- `src/magpie/usage_ledger.zig`: `internal/usage`'s log and
  `internal/gateway/history.go` — `usage.jsonl` appends one line (folder
  0755, file 0600) and replays the complete lines tolerantly (broken lines
  skipped, an unfinished last line left for the next read);
  `routing/<local day>.jsonl` with the day's numbered 256 MiB parts. 6
  tests.
- `src/magpie/refs.zig`: `internal/provider/{autoref,bare}.go`,
  `group.go`'s `GroupIDOf`, `groupeffort.go`, `groupaccount.go`,
  `internal/catalog/samemodel.go` and `Slug` — `sameModel` (vendor
  prefix, version dots, gap runs of spaces/"_"/"-", snapshot dates),
  `slug`, `autoGroupId`, `canonicalRef`/`groupIdOf`/`isGroupRef`/`sameRef`
  (`auto/<model>` ⇄ `group/auto-<slug>`, `:effort`, `[1m]`), the member
  effort split and its canonical levels, the account split,
  `strip1m`/`splitProviderModel`. 17 tests, using the literal Go test
  tables; `GroupFor`/`Resolve`/`PublicRef` (saved groups, catalog, group
  names) are M2/M4.
- `src/magpie/views.zig`: `gateway.info` and the read-only views —
  the exact info body (APIs, catalog count, pid/serves for local requests),
  `/api/hello`, Ollama's `/api/version` and `/api/tags` (sha256 digests),
  `/api/show`, `/v1/models`, `admin/providers`, `admin/gateway-keys`,
  `admin/routing-groups` (saved fields only; no catalog/presets/plugins),
  with Magpie's key masking and provider key fingerprints. 6 tests,
  including the oracle's info bytes.
- `src/magpie/serve.zig`: the drop-in server (address chain, lanGuard,
  admin GETs, Ollama read endpoints, gateway delegation, explicit 501s) and
  `main.zig`'s default Magpie mode with `--data-dir`/`--magpie` and the
  `--cab` legacy switch.

Known differences recorded in `parity/matrix.md`:
- appdir: Windows moved user folders (known-folder API) are not recognized.
- providers.json: `.bad-` timestamps are UTC; write-back is semantic parity,
  not byte parity (Go escapes `<>&`); validation before a write checks the
  top-level shape only, so a nested provider field with the wrong type may
  be accepted where Go falls back to the `.bak`; symlink/hardlink write
  rules of `edit.WriteAtomic` are not ported yet (a config symlinked into a
  dotfiles repo is written where the link sits instead of at its target).
- settings.json: like providers.json, `.bad-` stamps are UTC and writes are
  semantic parity. Reads follow `settings.parse` (missing → defaults, BOM
  stripped, bad file → `.bak`, empty/BOM-only → defaults, `null` root →
  defaults, otherwise `error.Unreadable`). Writes follow `saveOwn`'s order
  (`CheckPort` before keeping the file) and store, but Go's save also runs
  `normal()` and writes its UI defaults (theme, language, tray, currency,
  text size, …) into the file and merges the stored recording consent;
  this port writes the document as it was read, so the two files differ
  while the gateway fields agree. Unknown fields are kept (Go drops them),
  and validation covers the types of the gateway fields only.
- usage ledger: `routing/<day>` uses the local date on Windows
  (`SystemTimeToTzSpecificLocalTime`); other targets name the day in UTC
  because Zig's std has no time zone database. Appends stat the file and
  seek to its end rather than opening with `O_APPEND`, so two processes
  appending at the same instant are not atomic (Go's `O_APPEND` is); within
  one process the gateway serializes its appends.
- refs: case folding and trimming are ASCII only (Go's `strings.ToLower` /
  `strings.TrimSpace` fold and trim the whole Unicode set); a `\v` in an id
  stays, as it does in Go (`\s` doesn't match it either). Accounts
  (`member#account`) are parsed and carried but not routable yet: the
  gateway must refuse one explicitly in M2 rather than route it to every
  account. `GroupFor`, `Resolve` and `PublicRef` are not ported yet.

## GUI

`src/ui/index.html` is embedded with `@embedFile` and served at `/`. It is a
plain HTML/CSS/JS management page for the APIs above; no Node build, no
external assets. Wails-specific desktop shell and agents/plugins pages remain
out of the Zig port.

## Next

1. M1 remainder: lossless CAB CRUD views (the legacy mode still drops
   group/route fields on PUT); wire the Magpie key rings into the
   Magpie-mode gateway config once M2's selector exists (today the importer
   uses the first on key per provider); README rewrite.
2. M2: routing engine equivalence (key modes, group modes, rest/patience/sink/
   firstToken, affinity, `/v1/magpie/route`).
3. M3: protocol parity — retry counts and the final error body/error SSE
   shape are done (above); remaining: parallel tools and `signature_delta`,
   translated Responses streams' phases and error events (the relay half is
   ported), Gemini, and the hold/rest details listed above.
4. M4 catalog, M5 usage/cost/limits, M6 admin mutations, M7 hardening.
5. Keep `parity/matrix.md` and this file updated in the same commit as each
   behavior change.

## Oracle

Go 1.26.8 is installed under `%LOCALAPPDATA%\cab-tools\go1.26.8`; the pinned
Magpie commit is built by `scripts/go-oracle.ps1` into `zig/.oracle/`
(gitignored). `scripts/parity.ps1` runs the differential suite. Do not use the
installed Magpie 0.1.5478 on 3425 as the oracle: it is one patch newer than
the pin and may hold live user state.
