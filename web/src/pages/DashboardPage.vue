<script setup vapor lang="ts">
import { computed, onMounted, ref } from 'vue';
import { api } from '../lib/api';
import type { DashboardStats, Column } from '../lib/types';
import PageHeader from '../components/PageHeader.vue';
import Card from '../components/Card.vue';
import DataTable from '../components/DataTable.vue';
import { i18n } from '../lib/i18n';
import { gatewayHealth } from '../lib/gateway-health';
import {
  aggregateCacheHitRatePct,
  cacheHitRatePct,
  formatCacheHitRatePct,
  freshInputTokens,
} from '../lib/cache-tokens';

const stats = ref<DashboardStats | null>(null);
const loading = ref(true);
const error = ref('');
const expandedRowId = ref<string | null>(null);

const averageLatency = computed(() => {
  if (!stats.value || !stats.value.recent_requests || stats.value.recent_requests.length === 0) {
    return 0;
  }
  const sum = stats.value.recent_requests.reduce((acc, r) => acc + r.latency_ms, 0);
  return Math.round(sum / stats.value.recent_requests.length);
});

const successRate = computed(() => {
  if (!stats.value || !stats.value.recent_requests || stats.value.recent_requests.length === 0) {
    return 100;
  }
  const successCount = stats.value.recent_requests.filter(
    (r) => r.status_code >= 200 && r.status_code < 400
  ).length;
  return Math.round((successCount / stats.value.recent_requests.length) * 100);
});

const cacheHitRate = computed(() => {
  if (!stats.value || !stats.value.recent_requests || stats.value.recent_requests.length === 0) {
    return 0;
  }
  return aggregateCacheHitRatePct(stats.value.recent_requests);
});

const requestsByAgent = computed(() => {
  if (!stats.value || !stats.value.recent_requests) return {};
  const dist: Record<string, number> = {};
  for (const r of stats.value.recent_requests) {
    const agent = r.agent || 'unknown';
    dist[agent] = (dist[agent] || 0) + 1;
  }
  return dist;
});

function sortedEntries(values: Record<string, number>) {
  return Object.entries(values)
    .sort((a, b) => b[1] - a[1])
    .map(([name, count]) => ({ name, count }));
}

function maxValue(values: Record<string, number>): number {
  return Math.max(...Object.values(values), 1);
}

const recentColumns = computed((): Column[] => [
  {
    key: 'timestamp',
    label: i18n.t('logs.time'),
    sortable: true,
    render: (v: string) => {
      try {
        return new Date(v).toLocaleTimeString();
      } catch {
        return v;
      }
    },
  },
  {
    key: 'agent',
    label: i18n.t('logs.agent'),
    sortable: true,
    render: (v: string) => {
      const lower = (v || '').toLowerCase();
      let cls = 'badge-agent-generic';
      if (lower.includes('claude')) cls = 'badge-agent-claude';
      else if (lower.includes('codex') || lower.includes('code')) cls = 'badge-agent-code';
      else if (lower.includes('grok')) cls = 'badge-agent-grok';
      else if (lower.includes('opencode')) cls = 'badge-agent-opencode';
      return `<span class="badge-agent ${cls}">${v || i18n.t('common.unknown')}</span>`;
    },
  },
  {
    key: 'model',
    label: i18n.t('logs.model'),
    sortable: true,
    render: (v: string, row: any) =>
      `<div class="model-flow-cell"><span class="model-provider-badge">${row.provider}</span><span class="flow-arrow">➔</span><span class="model-name-badge">${v}</span></div>`,
  },
  {
    key: 'total_tokens',
    label: i18n.t('dashboard.tokens'),
    sortable: true,
    align: 'right' as const,
    render: (v: number) => `<span class="mono-text">${v?.toLocaleString() ?? '0'}</span>`,
  },
  {
    key: 'latency_ms',
    label: i18n.t('logs.latency'),
    sortable: true,
    align: 'right' as const,
    render: (v: number) => `<span class="mono-text">${v}ms</span>`,
  },
  {
    key: 'status_code',
    label: i18n.t('logs.status_code'),
    align: 'center' as const,
    render: (v: number) => {
      const cls =
        v < 300 ? 'status-glow-success' : v < 500 ? 'status-glow-warning' : 'status-glow-error';
      return `<span class="status-dot-badge ${cls}"><span class="status-dot-core"></span>${v}</span>`;
    },
  },
]);

onMounted(async () => {
  try {
    stats.value = await api.dashboard.getStats();
  } catch (e) {
    error.value = e instanceof Error ? e.message : i18n.t('dashboard.load_failed');
    stats.value = {
      total_requests: 0,
      total_tokens: 0,
      active_providers: 0,
      active_models: 0,
      requests_by_provider: {},
      requests_by_model: {},
      recent_requests: [],
    };
  } finally {
    loading.value = false;
  }
});

function formatNumber(n: number): string {
  if (n >= 1_000_000) return (n / 1_000_000).toFixed(1) + 'M';
  if (n >= 1_000) return (n / 1_000).toFixed(1) + 'K';
  return n.toString();
}

function handleRowClick(row: any) {
  expandedRowId.value = expandedRowId.value === row.id ? null : row.id;
}

function isRowExpanded(row: any) {
  return expandedRowId.value === row.id;
}

function tokenBreakdown(row: any) {
  const cacheRead = row.cache_read_tokens ?? 0;
  const freshIn = freshInputTokens(row);
  const out = row.output_tokens ?? 0;
  const tot = Math.max(1, row.total_tokens || freshIn + cacheRead + out);
  return {
    cacheRead,
    freshIn,
    out,
    tot,
    cachePct: Math.round((cacheRead / tot) * 100),
    freshPct: Math.round((freshIn / tot) * 100),
    outPct: Math.round((out / tot) * 100),
  };
}

function tokensPerSecond(row: any): string {
  const value = Math.round((row.output_tokens / (row.latency_ms / 1000)) * 10) / 10;
  return i18n.tParams('common.tokens_per_sec', { value: String(value) });
}
</script>

<template>
  <PageHeader :title="i18n.t('dashboard.title')" :description="i18n.t('dashboard.subtitle')" />

  <template v-if="loading">
    <div
      class="gateway-center-card skeleton-loading"
      style="height: 160px; margin-bottom: 24px"
    ></div>
    <div class="metrics-grid">
      <div
        v-for="i in 4"
        :key="i"
        class="skeleton"
        style="height: 96px; border-radius: var(--radius-lg)"
      ></div>
    </div>
    <div
      class="skeleton"
      style="height: 300px; border-radius: var(--radius-lg); margin-top: 24px"
    ></div>
  </template>
  <template v-else-if="stats">
    <div class="gateway-center-card">
      <div class="control-header">
        <div class="gateway-title-wrapper">
          <div class="pulse-ring">
            <span class="pulse-dot" :class="gatewayHealth.status"></span>
          </div>
          <div class="gateway-meta">
            <h3>{{ i18n.t('dashboard.gateway_center_title') }}</h3>
            <span class="gateway-subtitle">
              <template v-if="gatewayHealth.status === 'running'">
                {{ i18n.tParams('dashboard.gateway_running_subtitle', { port: '3125' }) }}
              </template>
              <template v-else>{{ i18n.t('dashboard.gateway_stopped_subtitle') }}</template>
            </span>
          </div>
        </div>
        <div class="port-badge-wrapper">
          <span class="port-badge">{{
            i18n.tParams('dashboard.port_badge', { port: '3125' })
          }}</span>
        </div>
      </div>

      <div class="gateway-performance-grid">
        <div class="perf-card">
          <div class="perf-icon-bg perf-icon-bg--green">
            <svg
              width="16"
              height="16"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="2"
            >
              <path
                d="M9 12l2 2 4-4M7.835 4.697a3.42 3.42 0 001.946-.806 3.42 3.42 0 014.438 0 3.42 3.42 0 001.946.806 3.42 3.42 0 013.138 3.138 3.42 3.42 0 00.806 1.946 3.42 3.42 0 010 4.438 3.42 3.42 0 00-.806 1.946 3.42 3.42 0 01-3.138 3.138 3.42 3.42 0 00-1.946.806 3.42 3.42 0 01-4.438 0 3.42 3.42 0 00-1.946-.806 3.42 3.42 0 01-3.138-3.138 3.42 3.42 0 00-.806-1.946 3.42 3.42 0 010-4.438 3.42 3.42 0 00.806-1.946 3.42 3.42 0 013.138-3.138z"
              />
            </svg>
          </div>
          <div class="perf-card-body">
            <span class="perf-card-value font-mono">{{ successRate }}%</span>
            <span class="perf-card-label">{{ i18n.t('dashboard.recent_success_rate') }}</span>
          </div>
        </div>

        <div class="perf-card">
          <div class="perf-icon-bg perf-icon-bg--blue">
            <svg
              width="16"
              height="16"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="2"
            >
              <path d="M13 10V3L4 14h7v7l9-11h-7z" />
            </svg>
          </div>
          <div class="perf-card-body">
            <span class="perf-card-value font-mono">{{ averageLatency }}ms</span>
            <span class="perf-card-label">{{ i18n.t('dashboard.recent_avg_latency') }}</span>
          </div>
        </div>

        <div class="perf-card">
          <div class="perf-icon-bg perf-icon-bg--purple">
            <svg
              width="16"
              height="16"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="2"
            >
              <path
                d="M4 7v10c0 2.21 3.582 4 8 4s8-1.79 8-4V7M4 7c0 2.21 3.582 4 8 4s8-1.79 8-4M4 7c0-2.21 3.582-4 8-4s8 1.79 8 4m0 5c0 2.21-3.582 4-8 4s-8-1.79-8-4"
              />
            </svg>
          </div>
          <div class="perf-card-body">
            <span class="perf-card-value font-mono"
              >{{ formatCacheHitRatePct(cacheHitRate) }}%</span
            >
            <span class="perf-card-label">{{ i18n.t('dashboard.cache_hit_rate') }}</span>
          </div>
        </div>
      </div>
    </div>

    <div class="metrics-grid">
      <div class="metric-card metric-card--requests">
        <div class="metric-icon metric-icon--blue">
          <svg
            width="18"
            height="18"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="1.75"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <path
              d="M9 19v-6a2 2 0 00-2-2H5a2 2 0 00-2 2v6a2 2 0 002 2h2a2 2 0 002-2zm0 0V9a2 2 0 012-2h2a2 2 0 012 2v10m-6 0a2 2 0 002 2h2a2 2 0 002-2m0 0V5a2 2 0 012-2h2a2 2 0 012 2v14a2 2 0 01-2 2h-2a2 2 0 01-2-2z"
            />
          </svg>
        </div>
        <div class="metric-body">
          <span class="metric-value font-mono">{{ formatNumber(stats.total_requests) }}</span>
          <span class="metric-label">{{ i18n.t('dashboard.total_requests') }}</span>
        </div>
      </div>
      <div class="metric-card metric-card--tokens">
        <div class="metric-icon metric-icon--purple">
          <svg
            width="18"
            height="18"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="1.75"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <path
              d="M7 8h10M7 12h4m1 8l-4-4H5a2 2 0 01-2-2V6a2 2 0 012-2h14a2 2 0 012 2v8a2 2 0 01-2 2h-3l-4 4z"
            />
          </svg>
        </div>
        <div class="metric-body">
          <span class="metric-value font-mono">{{ formatNumber(stats.total_tokens) }}</span>
          <span class="metric-label">{{ i18n.t('dashboard.total_tokens') }}</span>
        </div>
      </div>
      <div class="metric-card metric-card--providers">
        <div class="metric-icon metric-icon--green">
          <svg
            width="18"
            height="18"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="1.75"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <path
              d="M5 12h14M5 12a2 2 0 01-2-2V6a2 2 0 012-2h14a2 2 0 012 2v4a2 2 0 01-2 2M5 12a2 2 0 00-2 2v4a2 2 0 002 2h14a2 2 0 002-2v-4a2 2 0 00-2-2"
            />
          </svg>
        </div>
        <div class="metric-body">
          <span class="metric-value font-mono">{{ stats.active_providers }}</span>
          <span class="metric-label">{{ i18n.t('dashboard.active_providers') }}</span>
        </div>
      </div>
      <div class="metric-card metric-card--models">
        <div class="metric-icon metric-icon--amber">
          <svg
            width="18"
            height="18"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="1.75"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <path
              d="M9.75 17L9 20l-1 1h8l-1-1-.75-3M3 13h18M5 17h14a2 2 0 002-2V5a2 2 0 00-2-2H5a2 2 0 00-2 2v10a2 2 0 002 2z"
            />
          </svg>
        </div>
        <div class="metric-body">
          <span class="metric-value font-mono">{{ stats.active_models }}</span>
          <span class="metric-label">{{ i18n.t('dashboard.active_models') }}</span>
        </div>
      </div>
    </div>

    <div class="breakdown-grid">
      <Card padding="0">
        <div class="section-card-header">
          <svg
            width="16"
            height="16"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="1.75"
            stroke-linecap="round"
            stroke-linejoin="round"
            style="color: var(--chart-blue); flex-shrink: 0"
          >
            <path
              d="M5 12h14M5 12a2 2 0 01-2-2V6a2 2 0 012-2h14a2 2 0 012 2v4a2 2 0 01-2 2M5 12a2 2 0 00-2 2v4a2 2 0 002 2h14a2 2 0 002-2v-4a2 2 0 00-2-2"
            />
          </svg>
          <h3>{{ i18n.t('dashboard.req_by_provider') }}</h3>
        </div>
        <div class="section-card-body">
          <div v-if="Object.keys(stats.requests_by_provider).length === 0" class="breakdown-empty">
            {{ i18n.t('dashboard.no_data_yet') }}
          </div>
          <div
            v-for="item in sortedEntries(stats.requests_by_provider)"
            :key="item.name"
            class="breakdown-row"
          >
            <span class="breakdown-label" :title="item.name">{{ item.name }}</span>
            <div class="breakdown-track">
              <div
                class="breakdown-fill breakdown-fill--blue"
                :style="{
                  width: `${Math.max(2, (item.count / maxValue(stats.requests_by_provider)) * 100)}%`,
                }"
              ></div>
            </div>
            <span class="breakdown-value font-mono">{{ formatNumber(item.count) }}</span>
          </div>
        </div>
      </Card>

      <Card padding="0">
        <div class="section-card-header">
          <svg
            width="16"
            height="16"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="1.75"
            stroke-linecap="round"
            stroke-linejoin="round"
            style="color: var(--chart-purple); flex-shrink: 0"
          >
            <path
              d="M9.75 17L9 20l-1 1h8l-1-1-.75-3M3 13h18M5 17h14a2 2 0 002-2V5a2 2 0 00-2-2H5a2 2 0 00-2 2v10a2 2 0 002 2z"
            />
          </svg>
          <h3>{{ i18n.t('dashboard.req_by_model') }}</h3>
        </div>
        <div class="section-card-body">
          <div v-if="Object.keys(stats.requests_by_model).length === 0" class="breakdown-empty">
            {{ i18n.t('dashboard.no_data_yet') }}
          </div>
          <div
            v-for="item in sortedEntries(stats.requests_by_model)"
            :key="item.name"
            class="breakdown-row"
          >
            <span class="breakdown-label" :title="item.name">{{ item.name }}</span>
            <div class="breakdown-track">
              <div
                class="breakdown-fill breakdown-fill--purple"
                :style="{
                  width: `${Math.max(2, (item.count / maxValue(stats.requests_by_model)) * 100)}%`,
                }"
              ></div>
            </div>
            <span class="breakdown-value font-mono">{{ formatNumber(item.count) }}</span>
          </div>
        </div>
      </Card>

      <Card padding="0">
        <div class="section-card-header">
          <svg
            width="16"
            height="16"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="1.75"
            stroke-linecap="round"
            stroke-linejoin="round"
            style="color: var(--success-text); flex-shrink: 0"
          >
            <path d="M17 21v-2a4 4 0 00-4-4H5a4 4 0 00-4 4v2M9 11a4 4 0 100-8 4 4 0 000 8z" />
          </svg>
          <h3>{{ i18n.t('dashboard.req_by_agent') }}</h3>
        </div>
        <div class="section-card-body">
          <div v-if="Object.keys(requestsByAgent).length === 0" class="breakdown-empty">
            {{ i18n.t('dashboard.no_data_yet') }}
          </div>
          <div
            v-for="item in sortedEntries(requestsByAgent)"
            :key="item.name"
            class="breakdown-row"
          >
            <span class="breakdown-label" :title="item.name">{{ item.name }}</span>
            <div class="breakdown-track">
              <div
                class="breakdown-fill breakdown-fill--green"
                :style="{
                  width: `${Math.max(2, (item.count / maxValue(requestsByAgent)) * 100)}%`,
                }"
              ></div>
            </div>
            <span class="breakdown-value font-mono">{{ formatNumber(item.count) }}</span>
          </div>
        </div>
      </Card>
    </div>

    <section class="recent-section">
      <div class="recent-header">
        <div class="recent-header-left">
          <svg
            width="16"
            height="16"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="1.75"
            stroke-linecap="round"
            stroke-linejoin="round"
            style="color: var(--text-muted); flex-shrink: 0"
          >
            <path
              d="M9 5H7a2 2 0 00-2 2v10a2 2 0 002 2h8a2 2 0 002-2V7a2 2 0 00-2-2h-2M9 5a2 2 0 002 2h2a2 2 0 002-2M9 5a2 2 0 012-2h2a2 2 0 012 2m-3 7h3m-3 4h3m-6-4h.01M9 16h.01"
            />
          </svg>
          <h3>{{ i18n.t('dashboard.recent_requests') }}</h3>
        </div>
      </div>
      <DataTable
        :columns="recentColumns"
        :data="stats.recent_requests"
        :empty-message="i18n.t('dashboard.empty_recent')"
        :search-placeholder="i18n.t('common.search')"
        :show-search="false"
        :on-row-click="handleRowClick"
        :is-row-expanded="isRowExpanded"
      >
        <template #expandedRow="{ row }">
          <div class="expanded-detail-panel">
            <div class="detail-grid">
              <div class="detail-section">
                <h4 class="detail-section-title">
                  {{ i18n.t('dashboard.detail_token_distribution') }}
                </h4>
                <div class="token-breakdown-container">
                  <template v-if="row.total_tokens != null || row.input_tokens != null">
                    <div class="token-progress-bar">
                      <div
                        v-if="tokenBreakdown(row).cacheRead > 0"
                        class="token-bar token-bar--cache"
                        :style="{
                          width: `${(tokenBreakdown(row).cacheRead / tokenBreakdown(row).tot) * 100}%`,
                        }"
                        :title="
                          i18n.tParams('dashboard.legend_cache_hit', {
                            tokens: String(tokenBreakdown(row).cacheRead),
                            pct: String(tokenBreakdown(row).cachePct),
                          })
                        "
                      ></div>
                      <div
                        class="token-bar token-bar--input"
                        :style="{
                          width: `${(tokenBreakdown(row).freshIn / tokenBreakdown(row).tot) * 100}%`,
                        }"
                        :title="
                          i18n.tParams('dashboard.legend_input', {
                            tokens: String(tokenBreakdown(row).freshIn),
                            pct: String(tokenBreakdown(row).freshPct),
                          })
                        "
                      ></div>
                      <div
                        class="token-bar token-bar--output"
                        :style="{
                          width: `${(tokenBreakdown(row).out / tokenBreakdown(row).tot) * 100}%`,
                        }"
                        :title="
                          i18n.tParams('dashboard.legend_output', {
                            tokens: String(tokenBreakdown(row).out),
                            pct: String(tokenBreakdown(row).outPct),
                          })
                        "
                      ></div>
                    </div>

                    <div class="token-legend">
                      <span v-if="tokenBreakdown(row).cacheRead > 0" class="legend-item">
                        <span class="legend-dot legend-dot--cache"></span>
                        {{
                          i18n.tParams('dashboard.legend_cache_hit', {
                            tokens: String(tokenBreakdown(row).cacheRead),
                            pct: String(tokenBreakdown(row).cachePct),
                          })
                        }}
                      </span>
                      <span class="legend-item">
                        <span class="legend-dot legend-dot--input"></span>
                        {{
                          i18n.tParams('dashboard.legend_input', {
                            tokens: String(tokenBreakdown(row).freshIn),
                            pct: String(tokenBreakdown(row).freshPct),
                          })
                        }}
                      </span>
                      <span class="legend-item">
                        <span class="legend-dot legend-dot--output"></span>
                        {{
                          i18n.tParams('dashboard.legend_output', {
                            tokens: String(tokenBreakdown(row).out),
                            pct: String(tokenBreakdown(row).outPct),
                          })
                        }}
                      </span>
                    </div>
                  </template>
                </div>
              </div>

              <div
                v-if="row.status_code >= 400 || row.error_message"
                class="detail-section detail-section--full"
              >
                <h4 class="detail-section-title error-text">
                  <svg
                    width="14"
                    height="14"
                    viewBox="0 0 24 24"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2"
                    style="margin-right: 4px; vertical-align: middle"
                  >
                    <path
                      d="M12 9v2m0 4h.01m-6.938 4h13.856c1.54 0 2.502-1.667 1.732-2.5L13.732 4c-.77-.833-1.964-.833-2.732 0L3.34 16.5c-.77.833.192 2.5 1.732 2.5z"
                    />
                  </svg>
                  {{ i18n.t('dashboard.gateway_diag_error') }}
                </h4>
                <div class="error-terminal">
                  <div class="terminal-header">
                    <span class="terminal-dot red"></span>
                    <span class="terminal-dot yellow"></span>
                    <span class="terminal-dot green"></span>
                    <span class="terminal-title">status_{{ row.status_code }}.log</span>
                  </div>
                  <pre class="terminal-body">{{
                    row.error_message ||
                    i18n.tParams('dashboard.request_failed_fallback', { code: row.status_code })
                  }}</pre>
                </div>
              </div>
              <div v-else class="detail-section">
                <h4 class="detail-section-title">{{ i18n.t('logs.detail_performance') }}</h4>
                <div class="performance-metrics-list">
                  <div class="perf-metric">
                    <span class="perf-label">{{ i18n.t('dashboard.perf_cache_status') }}</span>
                    <span class="perf-value">
                      <span
                        v-if="(row.cache_read_tokens ?? 0) > 0"
                        class="badge-cache badge-cache--hit"
                      >
                        {{
                          i18n.tParams('dashboard.perf_cache_hit', {
                            pct: formatCacheHitRatePct(cacheHitRatePct(row) ?? 0),
                          })
                        }}
                      </span>
                      <span v-else class="badge-cache badge-cache--miss">{{
                        i18n.t('dashboard.perf_cache_miss')
                      }}</span>
                    </span>
                  </div>
                  <div class="perf-metric">
                    <span class="perf-label">{{ i18n.t('dashboard.perf_efficiency') }}</span>
                    <span class="perf-value">
                      <span v-if="row.output_tokens > 0 && row.latency_ms > 0" class="mono-text">{{
                        tokensPerSecond(row)
                      }}</span>
                      <template v-else>-</template>
                    </span>
                  </div>
                  <div class="perf-metric">
                    <span class="perf-label">{{ i18n.t('dashboard.request_id') }}</span>
                    <span class="perf-value mono-text text-small">{{ row.id }}</span>
                  </div>
                </div>
              </div>
            </div>
          </div>
        </template>
      </DataTable>
    </section>
  </template>

  <div v-if="error" class="error-banner">
    <svg
      width="16"
      height="16"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2"
      stroke-linecap="round"
      stroke-linejoin="round"
    >
      <path
        d="M12 9v2m0 4h.01m-6.938 4h13.856c1.54 0 2.502-1.667 1.732-2.5L13.732 4c-.77-.833-1.964-.833-2.732 0L3.34 16.5c-.77.833.192 2.5 1.732 2.5z"
      />
    </svg>
    {{ error }}
  </div>
</template>

<style scoped src="../styles/dashboard.css"></style>
