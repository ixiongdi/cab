/* ═══════════════════════════════════════════════════════════════
   CAB — REST API Client
   Communicates with the Rust backend on localhost:3125
   ═══════════════════════════════════════════════════════════════ */

import type {
  Provider,
  UpdateProvider,
  Model,
  ModelCatalogEntry,
  ModelEndpoint,
  UpdateModel,
  Route,
  CreateRoute,
  UpdateRoute,
  PaginatedLogs,
  LogFilter,
  DashboardStats,
  Settings,
  UpdateSettings,
  CatalogStatusResponse,
  SyncCatalogResponse,
  Agent,
  UpdateAgent,
  CheckUpdateResponse,
  InstallUpdateResponse,
  RouteExplainRequest,
  RouteExplainResult,
  StrategyBoardRequest,
  StrategyBoardResult,
  RoutableModel,
  UsageSummary,
  UsageRecord,
  ToolWeightSnapshot,
} from './types';

let resolvedBase: string | null = null;

/**
 * Resolve the management API base URL.
 *
 * The frontend is a standalone SPA:
 * - `VITE_CAB_API_BASE` wins (dev server / independent deployment).
 * - When the built SPA is served by the gateway, `/api` is same-origin.
 * - Otherwise fall back to the default local gateway port.
 */
export function getApiBase(): string {
  if (resolvedBase !== null) return resolvedBase;

  const configured = import.meta.env.VITE_CAB_API_BASE?.trim();
  if (configured) {
    resolvedBase = configured.replace(/\/+$/, '');
    return resolvedBase;
  }

  if (typeof window !== 'undefined' && /^https?:$/.test(window.location.protocol)) {
    resolvedBase = `${window.location.origin}/api`;
    return resolvedBase;
  }

  resolvedBase = 'http://127.0.0.1:3125/api';
  return resolvedBase;
}

class ApiError extends Error {
  status: number;
  constructor(message: string, status: number) {
    super(message);
    this.name = 'ApiError';
    this.status = status;
  }
}

async function request<T>(path: string, options?: RequestInit): Promise<T> {
  const apiBase = getApiBase();
  try {
    const res = await fetch(`${apiBase}${path}`, {
      cache: 'no-store',
      headers: {
        'Content-Type': 'application/json',
        Accept: 'application/json',
      },
      ...options,
    });

    if (!res.ok) {
      const text = await res.text().catch(() => 'Unknown error');
      throw new ApiError(text, res.status);
    }

    // Handle 204 No Content
    if (res.status === 204) {
      return undefined as T;
    }

    return await res.json();
  } catch (err) {
    if (err instanceof ApiError) throw err;
    throw new ApiError(
      err instanceof TypeError ? 'Cannot connect to CAB gateway. Is it running?' : String(err),
      0
    );
  }
}

export const api = {
  // ── Dashboard ─────────────────────────────────────────────
  dashboard: {
    getStats: () => request<DashboardStats>('/dashboard/stats'),
  },

  // ── Providers ─────────────────────────────────────────────
  providers: {
    list: () => request<Provider[]>('/providers'),

    get: (id: string) => request<Provider>(`/providers/${id}`),

    update: (id: string, data: UpdateProvider) =>
      request<Provider>(`/providers/${id}`, {
        method: 'PUT',
        body: JSON.stringify(data),
      }),

    setModelsEnabled: (id: string, enabled: boolean) =>
      request<{
        success: boolean;
        provider_id: string;
        enabled: boolean;
        updated: number;
        model_names: string[];
      }>(`/providers/${encodeURIComponent(id)}/models/enabled`, {
        method: 'PUT',
        body: JSON.stringify({ enabled }),
      }),
  },

  // ── Models ────────────────────────────────────────────────
  models: {
    list: () => request<Model[]>('/models'),

    listRoutable: () => request<RoutableModel[]>('/models/routable'),

    listCatalog: () => request<ModelCatalogEntry[]>('/models/catalog'),

    get: (id: string) => request<Model>(`/models/${encodeURIComponent(id)}`),

    endpoints: (modelName: string) =>
      request<ModelEndpoint[]>(`/models/${encodeURIComponent(modelName)}/endpoints`),

    updateEndpoint: (id: string, enabled: boolean) =>
      request<ModelEndpoint>('/model-endpoints', {
        method: 'PUT',
        body: JSON.stringify({ id, enabled }),
      }),

    update: (id: string, data: UpdateModel) =>
      request<Model>(`/models/${encodeURIComponent(id)}`, {
        method: 'PUT',
        body: JSON.stringify(data),
      }),
  },

  // ── Routes ────────────────────────────────────────────────
  routes: {
    list: () => request<Route[]>('/routes'),

    get: (id: string) => request<Route>(`/routes/${id}`),

    create: (data: CreateRoute) =>
      request<Route>('/routes', {
        method: 'POST',
        body: JSON.stringify(data),
      }),

    update: (id: string, data: UpdateRoute) =>
      request<Route>(`/routes/${id}`, {
        method: 'PUT',
        body: JSON.stringify(data),
      }),

    delete: (id: string) => request<void>(`/routes/${id}`, { method: 'DELETE' }),

    explain: (data: RouteExplainRequest) =>
      request<RouteExplainResult>('/routing/explain', {
        method: 'POST',
        body: JSON.stringify(data),
      }),

    strategyBoard: (data: StrategyBoardRequest) =>
      request<StrategyBoardResult>('/routing/strategy-board', {
        method: 'POST',
        body: JSON.stringify(data),
      }),
  },

  // ── Logs ──────────────────────────────────────────────────
  logs: {
    list: (filter?: LogFilter) => {
      const params = new URLSearchParams();
      if (filter) {
        Object.entries(filter).forEach(([key, value]) => {
          if (value !== undefined && value !== '') {
            params.set(key, String(value));
          }
        });
      }
      const qs = params.toString();
      return request<PaginatedLogs>(`/logs${qs ? `?${qs}` : ''}`);
    },
  },

  // ── Settings ──────────────────────────────────────────────
  settings: {
    get: () => request<Settings>('/settings'),

    update: (data: UpdateSettings) =>
      request<Settings>('/settings', {
        method: 'PUT',
        body: JSON.stringify(data),
      }),

    getCatalogStatus: () => request<CatalogStatusResponse>('/settings/catalog-status'),

    syncCatalog: () => request<SyncCatalogResponse>('/settings/sync-catalog', { method: 'POST' }),
  },

  // ── Updates ────────────────────────────────────────────────
  update: {
    check: () => request<CheckUpdateResponse>('/update/check'),
    install: () => request<InstallUpdateResponse>('/update/install', { method: 'POST' }),
  },

  // ── Agents ────────────────────────────────────────────────
  agents: {
    list: () => request<Agent[]>('/agents'),
    get: (id: string) => request<Agent>(`/agents/${id}`),
    update: (id: string, data: UpdateAgent) =>
      request<Agent>(`/agents/${id}`, {
        method: 'PUT',
        body: JSON.stringify(data),
      }),
  },

  usage: {
    getSummary: (range?: string) =>
      request<UsageSummary>(`/usage/summary${range ? `?range=${range}` : ''}`),
    getRecords: (range?: string, perPage?: number) =>
      request<{ data: UsageRecord[]; total: number }>(
        `/usage/records?range=${range ?? 'month'}&per_page=${perPage ?? 50}`
      ),
  },

  // ── Diagnostics ───────────────────────────────────────────
  diagnostics: {
    toolWeights: () => request<ToolWeightSnapshot[]>('/diagnostics/tool-weights'),
  },
};

export { ApiError };
