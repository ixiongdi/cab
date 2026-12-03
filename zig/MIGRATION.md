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
| providers.json reader | `internal/provider/provider.go` | providers, multi-endpoint, multi-key, groups, baseAPI |
| providers / keys / accounts | `internal/provider/keys.go`, `account.go` | keys parsed; rotate/order/weight; per-key cooldown; accounts pending |
| groups | `internal/provider/group.go` | members, nesting, manual/ordered/weighted; match/off; patience; firstToken (passthrough) |
| routing / fallback | `internal/gateway/routing.go`, `fallback.go` | core candidates, retry, health, fallback |
| gateway | `internal/gateway/gateway.go` | core HTTP/SSE, Anthropic/Chat/Responses |
| management API | `internal/gui` | provider/group/route CRUD + persistence/hot reload |
| CLI | `internal/cli` | `--config`, `--magpie`, `--init`, run; read-only `providers`/`groups`/`routes`/`gateway` |
| GUI (Wails) | `internal/gui` | embedded management SPA: providers/groups/routes/gateway/usage; Wails shell not ported |
| plugins / MCP / artifacts | `internal/plugin`, `internal/artifact` | not ported |
| agents / sessions / catalog | `internal/agent`, `internal/sessions`, `internal/catalog` | not ported |
| quotas / affinity / usage ledger | `internal/gateway`, `internal/usage` | session/key affinity persisted with TTL; usage summary + records |

## Ported this pass

- `src/magpie_config.zig`: reads Magpie `providers.json` (providers, keys,
  groups, base API choice) and maps to the cabz runtime config.
- `--magpie PATH`: run directly against `~/.config/magpie/providers.json`.
- Read-only `/api/providers`, `/api/groups`, `/api/routes`, `/api/gateway`.
- Provider health, retry, fallback; group candidate expansion.

## GUI

`src/ui/index.html` is embedded with `@embedFile` and served at `/`. It is a
plain HTML/CSS/JS management page for the APIs above; no Node build, no
external assets. Wails-specific desktop shell and agents/plugins pages remain
out of the Zig port.

## Next

1. Key routing supports rotate/order/weight with cooldown and protocol
   filtering; smart/usage/drain are approximate, accounts and usage seats
   still pending.
2. Gemini endpoint selection and native Gemini protocol.
3. Group routing modes (`smart`/`rotate`/`usage`/`weight`/`drain`),
   `sink`, `firstToken`, `patience`, rules/classifier; account pinning and
   affinity session cleanup.
4. Provider/group/route CRUD and atomic persistence/hot reload are done.
5. Differential harness: build Magpie with Go 1.26.8, replay recorded
   requests against both binaries, normalize SSE/usage/error shapes.
6. Protocol parity: Gemini, full Responses events, error event shapes,
   header forwarding, cancellation/timeouts.

## Oracle

Go 1.26.8 is not installed on this machine yet. Until it is, fixtures come
from Magpie's own test data and the local `~/.config/magpie/providers.json`;
the differential harness is the next step after installing Go.
