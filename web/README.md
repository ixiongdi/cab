# CAB Web (Vue 3.6 Vapor)

> Vapor mode ships in Vue 3.6 (currently pinned to `3.6.0-rc.17`). Every SFC uses
> `<script setup vapor>`; upgrading Vue or the compiler plugin is a deliberate, tested change.

Standalone SPA for the CAB control plane. It has its own `package.json`, Vite config,
build output (`dist/`) and API base URL — the Rust gateway only exposes `/api` and
optionally serves the built files.

## Dependency policy

Application code may import **Vue first-party packages only**: `vue`, `vue/*`,
`@vue/*`. No UI kits, HTTP clients, state libraries or other runtime packages. The
history router, toast store, i18n, DataTable and all components are local code.
`npm run check` enforces the rule for `package.json` runtime dependencies and for every
import in `src/` (tests and build tooling are exempt). The only runtime dependency is `vue`.

## Development

```bash
# Terminal A — backend (gateway + API on :3125)
npm run dev:server

# Terminal B — this app (Vite on :5173)
npm run dev
```

`.env.development` points the app at `http://127.0.0.1:3125/api`. The backend trusts
loopback browser origins, so no Vite proxy is needed. To target another gateway set:

```bash
VITE_CAB_API_BASE=http://127.0.0.1:3125/api
```

## Build

```bash
npm run check      # vue-tsc
npm run test:unit  # vitest
npm run build      # -> web/dist
```

`npm run build` at the repository root delegates here. In production `cab serve`
serves `web/dist` when present (`CAB_FRONTEND_DIR` overrides the path); the SPA then
uses same-origin `/api`. For a fully separate deployment, build with
`VITE_CAB_API_BASE=https://gateway.example/api` and host `web/dist` anywhere.

## Structure

- `src/App.vue` — shell + tiny history router (`src/lib/router.ts`), all components use `<script setup vapor>`.
- `src/pages/*.vue` — dashboard, providers, models, routes, agents, logs, usage, settings.
- `src/components/*.vue` — Sidebar, DataTable, CatalogLogo, Toast, etc.
- `src/lib/*.ts` — API client, generated API types, i18n, theme, cache-token math.
- `public/` — favicons, provider logos, agent icons.
