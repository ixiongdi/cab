<script setup vapor lang="ts">
import { computed, onMounted, onUnmounted, ref } from 'vue';
import { api } from '../lib/api';
import type {
  RequestLog,
  PaginatedLogs,
  Column,
  LogFilter,
  ToolWeightSnapshot,
} from '../lib/types';
import PageHeader from '../components/PageHeader.vue';
import DataTable from '../components/DataTable.vue';
import { i18n } from '../lib/i18n';
import {
  cacheHitRatePct,
  displayInputTokens,
  displayOutputTokens,
  formatCacheHitRatePct,
  freshInputTokens,
  promptTokens,
} from '../lib/cache-tokens';

const logs = ref<RequestLog[]>([]);
const total = ref(0);
const page = ref(1);
const perPage = ref(25);
const totalPages = ref(0);
const loading = ref(true);
const autoRefresh = ref(false);
let refreshInterval: ReturnType<typeof setInterval> | null = null;
const expandedLogId = ref<string | null>(null);
const modalContent = ref<string | null>(null);
const modalLabel = ref('');
const toolWeights = ref<ToolWeightSnapshot[]>([]);

const filterAgent = ref('');
const filterProvider = ref('');
const filterModel = ref('');
const filterStatus = ref('');

function isRowExpanded(row: RequestLog): boolean {
  return expandedLogId.value === row.id;
}

function toggleRow(row: RequestLog) {
  expandedLogId.value = expandedLogId.value === row.id ? null : row.id;
}

function openBodyModal(body: string | undefined | null, label: string) {
  if (!body) return;
  modalContent.value = formatJson(body);
  modalLabel.value = label;
}

function closeBodyModal() {
  modalContent.value = null;
  modalLabel.value = '';
}

function formatTimestamp(ts: string): string {
  try {
    return new Date(ts).toLocaleString();
  } catch {
    return ts;
  }
}

function timeAgo(ts: string): string {
  try {
    const diff = Date.now() - new Date(ts).getTime();
    const secs = Math.floor(diff / 1000);
    if (secs < 60) return `${secs}s ago`;
    const mins = Math.floor(secs / 60);
    if (mins < 60) return `${mins}m ago`;
    const hrs = Math.floor(mins / 60);
    if (hrs < 24) return `${hrs}h ago`;
    return `${Math.floor(hrs / 24)}d ago`;
  } catch {
    return '';
  }
}

function formatJson(raw: string | undefined | null): string {
  if (!raw) return '';
  try {
    return JSON.stringify(JSON.parse(raw), null, 2);
  } catch {
    return raw;
  }
}

function agentProtocol(row: RequestLog): string {
  if (row.agent_protocol) return row.agent_protocol;
  if (row.path === '/v1/messages') return 'anthropic-messages';
  if (row.path === '/v1/responses') return 'openai-responses';
  if (row.path === '/v1/chat/completions') return 'openai-compatible';
  return '—';
}

function providerProtocol(row: RequestLog): string {
  if (row.provider_protocol) return row.provider_protocol;
  if (row.provider.toLowerCase().includes('opencode')) {
    const model = row.model.split('/').pop()?.toLowerCase();
    if (model === 'hy4-preview') return 'openai-compatible';
  }
  return '—';
}

const columns = computed((): Column[] => [
  {
    key: 'timestamp',
    label: i18n.t('logs.time'),
    sortable: true,
    render: (v: string) => {
      try {
        const d = new Date(v);
        return `<span class="mono" style="font-size:11px">${d.toLocaleDateString()} ${d.toLocaleTimeString()}</span>`;
      } catch {
        return v;
      }
    },
  },
  { key: 'agent', label: i18n.t('logs.agent'), sortable: true },
  { key: 'provider', label: i18n.t('logs.provider'), sortable: true },
  {
    key: 'model',
    label: i18n.t('logs.model'),
    sortable: true,
    render: (v: string) => `<span class="mono" style="font-size:12px">${v}</span>`,
  },
  {
    key: 'input_tokens',
    label: i18n.t('dashboard.inputs'),
    sortable: true,
    align: 'right' as const,
    render: (_v: number, row: RequestLog) =>
      `<span class="mono">${displayInputTokens(row).toLocaleString()}</span>`,
  },
  {
    key: 'output_tokens',
    label: i18n.t('dashboard.outputs'),
    sortable: true,
    align: 'right' as const,
    render: (_v: number, row: RequestLog) =>
      `<span class="mono">${displayOutputTokens(row).toLocaleString()}</span>`,
  },
  {
    key: 'cache_read_tokens',
    label: i18n.t('logs.cache_hit'),
    sortable: true,
    align: 'right' as const,
    render: (v: number, row: RequestLog) => {
      const cacheRead = v ?? 0;
      const prompt = promptTokens(row);
      const pct = cacheHitRatePct(row);
      if (prompt <= 0 || cacheRead <= 0 || pct == null) {
        return '<span class="mono" style="color:var(--text-muted)">—</span>';
      }
      const color =
        pct >= 50 ? 'var(--success)' : pct > 0 ? 'var(--text-secondary)' : 'var(--text-muted)';
      const tooltip = i18n
        .tParams('logs.cache_hit_tooltip', {
          cached: cacheRead.toLocaleString(),
          total: prompt.toLocaleString(),
        })
        .replace(/"/g, '&quot;');
      return `<span class="mono" style="color:${color}" title="${tooltip}">${formatCacheHitRatePct(pct)}%</span>`;
    },
  },
  {
    key: 'latency_ms',
    label: i18n.t('logs.latency'),
    sortable: true,
    align: 'right' as const,
    render: (v: number) => `<span class="mono">${v}ms</span>`,
  },
  {
    key: 'status_code',
    label: i18n.t('logs.status_code'),
    align: 'center' as const,
    render: (v: number) => {
      const cls = v < 300 ? 'badge-success' : v < 500 ? 'badge-warning' : 'badge-error';
      return `<span class="badge ${cls}">${v}</span>`;
    },
  },
]);

onMounted(() => {
  loadLogs();
  loadToolWeights();
});

onUnmounted(() => {
  if (refreshInterval) clearInterval(refreshInterval);
});

function toggleAutoRefresh() {
  autoRefresh.value = !autoRefresh.value;
  if (autoRefresh.value) {
    refreshInterval = setInterval(() => {
      loadLogs();
      loadToolWeights();
    }, 5000);
  } else {
    if (refreshInterval) clearInterval(refreshInterval);
    refreshInterval = null;
  }
}

async function loadLogs() {
  loading.value = true;
  try {
    const filter: LogFilter = { page: page.value, per_page: perPage.value };
    if (filterAgent.value) filter.agent = filterAgent.value;
    if (filterProvider.value) filter.provider = filterProvider.value;
    if (filterModel.value) filter.model = filterModel.value;
    if (filterStatus.value) filter.status = filterStatus.value;

    const result: PaginatedLogs = await api.logs.list(filter);
    logs.value = result.data;
    total.value = result.total;
    totalPages.value = result.total_pages;
  } catch {
    logs.value = [];
    total.value = 0;
    totalPages.value = 0;
  } finally {
    loading.value = false;
  }
}

async function loadToolWeights() {
  try {
    toolWeights.value = await api.diagnostics.toolWeights();
  } catch {
    toolWeights.value = [];
  }
}

function capturedAgo(ms: number): string {
  const secs = Math.max(0, Math.round((Date.now() - ms) / 1000));
  if (secs < 60) return i18n.tParams('logs.tool_weights_ago_s', { n: secs });
  const mins = Math.round(secs / 60);
  if (mins < 60) return i18n.tParams('logs.tool_weights_ago_m', { n: mins });
  const hrs = Math.round(mins / 60);
  return i18n.tParams('logs.tool_weights_ago_h', { n: hrs });
}

function goPage(p: number) {
  page.value = p;
  loadLogs();
}

function applyFilters() {
  page.value = 1;
  loadLogs();
}

function clearFilters() {
  filterAgent.value = '';
  filterProvider.value = '';
  filterModel.value = '';
  filterStatus.value = '';
  page.value = 1;
  loadLogs();
}

const pageNumbers = computed(() => {
  const tp = totalPages.value;
  if (tp <= 1) return [];
  const count = Math.min(tp, 7);
  return Array.from({ length: count }, (_, i) => {
    if (tp <= 7) return i + 1;
    if (page.value <= 4) return i + 1;
    if (page.value >= tp - 3) return tp - 6 + i;
    return page.value - 3 + i;
  });
});
</script>

<template>
  <PageHeader :title="i18n.t('logs.title')" :description="i18n.t('logs.subtitle')">
    <button
      class="btn"
      :class="autoRefresh ? 'btn-primary' : 'btn-secondary'"
      @click="toggleAutoRefresh"
    >
      <svg
        width="14"
        height="14"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        stroke-width="2"
        stroke-linecap="round"
        stroke-linejoin="round"
      >
        <path
          d="M4 4v5h.582m15.356 2A8.001 8.001 0 004.582 9m0 0H9m11 11v-5h-.581m0 0a8.003 8.003 0 01-15.357-2m15.357 2H15"
        />
      </svg>
      {{ autoRefresh ? i18n.t('logs.auto_refresh_on') : i18n.t('logs.auto_refresh') }}
    </button>
  </PageHeader>

  <div class="filter-bar">
    <input
      class="input filter-input"
      type="text"
      :placeholder="i18n.t('logs.filter_agent_ph')"
      v-model="filterAgent"
      @change="applyFilters"
    />
    <input
      class="input filter-input"
      type="text"
      :placeholder="i18n.t('logs.filter_provider_ph')"
      v-model="filterProvider"
      @change="applyFilters"
    />
    <input
      class="input filter-input"
      type="text"
      :placeholder="i18n.t('logs.filter_model_ph')"
      v-model="filterModel"
      @change="applyFilters"
    />
    <select class="select filter-input" v-model="filterStatus" @change="applyFilters">
      <option value="">{{ i18n.t('logs.all_status') }}</option>
      <option value="2xx">{{ i18n.t('logs.status_2xx') }}</option>
      <option value="4xx">{{ i18n.t('logs.status_4xx') }}</option>
      <option value="5xx">{{ i18n.t('logs.status_5xx') }}</option>
    </select>
    <button class="btn btn-ghost btn-sm" @click="clearFilters">{{ i18n.t('common.clear') }}</button>
  </div>

  <details v-if="toolWeights.length > 0" class="weights-panel">
    <summary>
      <span class="weights-title">{{ i18n.t('logs.tool_weights_title') }}</span>
      <span class="weights-hint">{{ i18n.t('logs.tool_weights_hint') }}</span>
    </summary>
    <div class="weights-body">
      <div v-for="snap in toolWeights" :key="snap.agent" class="weights-agent">
        <div class="weights-agent-head">
          <span class="weights-agent-name mono">{{ snap.agent }}</span>
          <span class="weights-agent-meta">
            {{
              i18n.tParams('logs.tool_weights_summary', {
                count: snap.tool_count,
                tokens: snap.total_tokens.toLocaleString(),
              })
            }}
            · {{ capturedAgo(snap.captured_at_ms) }}
          </span>
        </div>
        <ul class="weights-list">
          <li v-for="tool in snap.tools.slice(0, 12)" :key="tool.name" class="weights-row">
            <span class="weights-name mono" :title="tool.name">{{ tool.name }}</span>
            <span class="weights-bar-track">
              <span
                class="weights-bar-fill"
                :style="{
                  width: `${
                    (snap.tools[0]?.tokens ?? 0) > 0
                      ? Math.max(2, Math.round((tool.tokens / (snap.tools[0]?.tokens ?? 1)) * 100))
                      : 0
                  }%`,
                }"
              ></span>
            </span>
            <span class="weights-tokens mono">~{{ tool.tokens.toLocaleString() }}</span>
          </li>
        </ul>
        <div v-if="snap.tools.length > 12" class="weights-more">
          {{ i18n.tParams('logs.tool_weights_more', { n: snap.tools.length - 12 }) }}
        </div>
      </div>
    </div>
  </details>

  <div
    v-if="loading && logs.length === 0"
    class="skeleton"
    style="height: 300px; border-radius: var(--radius-lg)"
  ></div>
  <template v-else>
    <DataTable
      :columns="columns"
      :data="logs"
      :empty-message="i18n.t('logs.empty_filtered')"
      :search-placeholder="i18n.t('common.search')"
      :is-row-expanded="isRowExpanded"
      :on-row-click="toggleRow"
    >
      <template #expandedRow="{ row }">
        <div class="log-detail-panel">
          <div class="detail-grid">
            <div class="detail-section">
              <div class="detail-section-title">{{ i18n.t('logs.time') }}</div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('logs.detail_timestamp') }}</span>
                <span class="detail-value mono">{{ formatTimestamp(row.timestamp) }}</span>
              </div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('common.relative') }}</span>
                <span class="detail-value mono">{{ timeAgo(row.timestamp) }}</span>
              </div>
            </div>

            <div class="detail-section">
              <div class="detail-section-title">{{ i18n.t('logs.detail_routing') }}</div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('logs.agent') }}</span>
                <span class="detail-value">{{ row.agent }}</span>
              </div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('logs.agent_protocol') }}</span>
                <span class="detail-value mono">{{ agentProtocol(row) }}</span>
              </div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('logs.provider') }}</span>
                <span class="detail-value">{{ row.provider }}</span>
              </div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('logs.provider_protocol') }}</span>
                <span class="detail-value mono">{{ providerProtocol(row) }}</span>
              </div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('logs.model') }}</span>
                <span class="detail-value mono">{{ row.model }}</span>
              </div>
            </div>

            <div class="detail-section">
              <div class="detail-section-title">{{ i18n.t('logs.detail_tokens') }}</div>
              <div class="token-ratio-bar">
                <div
                  v-if="freshInputTokens(row) > 0"
                  class="bar-segment input"
                  :style="{ flex: freshInputTokens(row) }"
                  :title="i18n.t('logs.detail_input_tokens_title')"
                ></div>
                <div
                  v-if="(row.cache_read_tokens || 0) > 0"
                  class="bar-segment cache"
                  :style="{ flex: row.cache_read_tokens }"
                  :title="i18n.t('logs.detail_cache_read_title')"
                ></div>
                <div
                  v-if="(row.output_tokens || 0) > 0"
                  class="bar-segment output"
                  :style="{ flex: row.output_tokens }"
                  :title="i18n.t('logs.detail_output_tokens_title')"
                ></div>
              </div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('dashboard.inputs') }}</span>
                <span class="detail-value mono">{{
                  displayInputTokens(row).toLocaleString()
                }}</span>
              </div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('dashboard.outputs') }}</span>
                <span class="detail-value mono">{{
                  displayOutputTokens(row).toLocaleString()
                }}</span>
              </div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('logs.cache_hit') }}</span>
                <span class="detail-value mono">{{
                  row.cache_read_tokens?.toLocaleString() ?? '0'
                }}</span>
              </div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('logs.detail_cache_creation') }}</span>
                <span class="detail-value mono">{{
                  row.cache_creation_tokens?.toLocaleString() ?? '0'
                }}</span>
              </div>
              <div class="detail-row detail-row--total">
                <span class="detail-label">{{ i18n.t('common.total') }}</span>
                <span class="detail-value mono">{{
                  row.total_tokens?.toLocaleString() ?? '0'
                }}</span>
              </div>
            </div>

            <div class="detail-section">
              <div class="detail-section-title">{{ i18n.t('logs.detail_performance') }}</div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('logs.latency') }}</span>
                <span class="detail-value mono">{{ row.latency_ms }}ms</span>
              </div>
              <div
                v-if="(row.output_tokens || 0) > 0 && (row.latency_ms || 0) > 0"
                class="detail-row"
              >
                <span class="detail-label">{{ i18n.t('common.speed') }}</span>
                <span class="detail-value mono detail-speed">
                  {{
                    i18n.tParams('common.tokens_per_sec', {
                      value: ((row.output_tokens ?? 0) / ((row.latency_ms ?? 1) / 1000)).toFixed(1),
                    })
                  }}
                </span>
              </div>
              <div class="detail-row">
                <span class="detail-label">{{ i18n.t('common.status') }}</span>
                <span class="detail-value">
                  <span
                    class="badge"
                    :class="
                      row.status_code < 300
                        ? 'badge-success'
                        : row.status_code < 500
                          ? 'badge-warning'
                          : 'badge-error'
                    "
                    >{{ row.status_code }}</span
                  >
                </span>
              </div>
            </div>
          </div>

          <div v-if="row.error_message" class="terminal-error-diagnoser">
            <div class="diag-header">
              <span class="diag-dot red"></span>
              <span class="diag-dot yellow"></span>
              <span class="diag-dot green"></span>
              <span class="diag-title mono">{{ i18n.t('logs.diag_terminal_title') }}</span>
            </div>
            <pre
              class="diag-content mono"
            ><code>{{ i18n.tParams('logs.diag_error_prefix', { code: row.status_code }) }}
{{ row.error_message }}</code></pre>
          </div>

          <div class="detail-bodies">
            <button
              v-if="row.request_body"
              class="body-btn"
              @click="openBodyModal(row.request_body, i18n.t('logs.detail_request_body'))"
            >
              <svg
                width="14"
                height="14"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="1.75"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <path d="M10 20l4-16m4 4l4 4-4 4M6 16l-4-4 4-4M6 12h12" />
              </svg>
              <span>{{ i18n.t('logs.detail_request_body') }}</span>
              <svg
                width="12"
                height="12"
                class="body-btn-arrow"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <path d="M9 18l6-6-6-6" />
              </svg>
            </button>
            <button
              v-if="row.response_body"
              class="body-btn"
              @click="openBodyModal(row.response_body, i18n.t('logs.detail_response_body'))"
            >
              <svg
                width="14"
                height="14"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="1.75"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <path d="M14 4l-4 16m-4-4l-4-4 4-4M18 16l4-4-4-4" />
              </svg>
              <span>{{ i18n.t('logs.detail_response_body') }}</span>
              <svg
                width="12"
                height="12"
                class="body-btn-arrow"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <path d="M9 18l6-6-6-6" />
              </svg>
            </button>
          </div>
        </div>
      </template>
    </DataTable>

    <div v-if="totalPages > 1" class="pagination">
      <span class="page-info">
        {{
          i18n.tParams('logs.page_range', {
            start: (page - 1) * perPage + 1,
            end: Math.min(page * perPage, total),
            total,
          })
        }}
      </span>
      <div class="page-controls">
        <button class="btn btn-ghost btn-sm" :disabled="page <= 1" @click="goPage(page - 1)">
          <svg
            width="14"
            height="14"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <path d="M15 19l-7-7 7-7" />
          </svg>
          {{ i18n.t('common.previous') }}
        </button>
        <button
          v-for="p in pageNumbers"
          :key="p"
          class="page-btn"
          :class="{ active: p === page }"
          @click="goPage(p)"
        >
          {{ p }}
        </button>
        <button
          class="btn btn-ghost btn-sm"
          :disabled="page >= totalPages"
          @click="goPage(page + 1)"
        >
          {{ i18n.t('common.next') }}
          <svg
            width="14"
            height="14"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <path d="M9 5l7 7-7 7" />
          </svg>
        </button>
      </div>
    </div>
  </template>

  <div v-if="modalContent" class="modal-overlay" @click="closeBodyModal" role="presentation">
    <div class="modal-container" @click.stop role="dialog" :aria-label="modalLabel">
      <div class="modal-header">
        <span class="modal-label">{{ modalLabel }}</span>
        <button class="modal-close-btn" @click="closeBodyModal">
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
            <path d="M18 6L6 18M6 6l12 12" />
          </svg>
        </button>
      </div>
      <div class="modal-scroll">
        <pre class="modal-code"><code>{{ modalContent }}</code></pre>
      </div>
    </div>
  </div>
</template>

<style scoped src="../styles/logs.css"></style>
