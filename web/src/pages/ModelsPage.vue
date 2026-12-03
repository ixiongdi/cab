<script setup vapor lang="ts">
import { computed, onMounted, ref } from 'vue';
import { api } from '../lib/api';
import type { ModelCatalogEntry, ModelEndpoint } from '../lib/types';
import PageHeader from '../components/PageHeader.vue';
import { toast } from '../lib/toast';
import { i18n } from '../lib/i18n';
import { dataRevision } from '../lib/data-revision';
import CatalogLogo from '../components/CatalogLogo.vue';
import { modelLabId } from '../lib/models-dev';

type SortKey = 'name' | 'id' | 'family' | 'context' | 'knowledge' | 'release_date' | 'enabled';

const entries = ref<ModelCatalogEntry[]>([]);
const loading = ref(true);
const searchQuery = ref('');
const statusFilter = ref<'all' | 'enabled' | 'disabled'>('all');
const sortKey = ref<SortKey>('name');
const sortDir = ref<'asc' | 'desc'>('asc');
const expandedCatalogId = ref<string | null>(null);
const endpointCache = ref<Record<string, ModelEndpoint[]>>({});
const endpointLoading = ref<string | null>(null);

function labId(entry: ModelCatalogEntry): string {
  return modelLabId(entry.catalog_id) ?? '';
}

function md(entry: ModelCatalogEntry): Record<string, unknown> {
  return entry.models_dev ?? {};
}

function displayName(entry: ModelCatalogEntry): string {
  const name = md(entry).name;
  return typeof name === 'string' && name.trim() ? name : entry.catalog_id;
}

function limitField(entry: ModelCatalogEntry, key: 'context' | 'output'): number | null {
  const limit = md(entry).limit;
  if (!limit || typeof limit !== 'object') return null;
  const value = (limit as Record<string, unknown>)[key];
  return typeof value === 'number' ? value : null;
}

function formatTokens(value: number | null): string {
  if (value == null || value <= 0) return '—';
  if (value >= 1_000_000) return `${(value / 1_000_000).toFixed(1)}M`;
  if (value >= 1_000) return `${Math.round(value / 1_000)}K`;
  return String(value);
}

function capabilityFlags(entry: ModelCatalogEntry): string[] {
  const data = md(entry);
  const flags: string[] = [];
  if (data.reasoning) flags.push(i18n.t('models.cap_reasoning'));
  if (data.tool_call) flags.push(i18n.t('models.cap_tools'));
  if (data.temperature) flags.push(i18n.t('models.cap_temperature'));
  if (data.attachment) flags.push(i18n.t('models.cap_files'));
  if (data.open_weights) flags.push(i18n.t('models.cap_open_weights'));
  return flags;
}

type BenchmarkRow = {
  name: string;
  score: string;
  metric: string;
  date: string;
  source?: string;
};

type WeightRow = {
  label: string;
  url: string;
};

function parseBenchmarks(value: unknown): BenchmarkRow[] {
  if (!Array.isArray(value)) return [];
  return value
    .map((item) => {
      if (!item || typeof item !== 'object') return null;
      const row = item as Record<string, unknown>;
      const name = String(row.name ?? '—');
      const scoreRaw = row.score;
      const score = typeof scoreRaw === 'number' ? scoreRaw.toFixed(1) : String(scoreRaw ?? '—');
      return {
        name,
        score,
        metric: String(row.metric ?? '—'),
        date: String(row.date ?? '—'),
        source: typeof row.source === 'string' ? row.source : undefined,
      } as BenchmarkRow;
    })
    .filter((row): row is BenchmarkRow => row !== null);
}

function parseWeights(value: unknown): WeightRow[] {
  if (!Array.isArray(value)) return [];
  return value
    .map((item) => {
      if (!item || typeof item !== 'object') return null;
      const row = item as Record<string, unknown>;
      const url = typeof row.url === 'string' ? row.url : '';
      if (!url) return null;
      return {
        label: String(row.label ?? url),
        url,
      };
    })
    .filter((row): row is WeightRow => row !== null);
}

function benchmarks(entry: ModelCatalogEntry): BenchmarkRow[] {
  return parseBenchmarks(md(entry).benchmarks);
}

function weights(entry: ModelCatalogEntry): WeightRow[] {
  return parseWeights(md(entry).weights);
}

function capabilityItems(entry: ModelCatalogEntry): Array<{ label: string; enabled: boolean }> {
  const data = md(entry);
  return [
    { label: i18n.t('models.reasoning'), enabled: !!data.reasoning },
    { label: i18n.t('models.tool_call'), enabled: !!data.tool_call },
    { label: i18n.t('models.temperature'), enabled: !!data.temperature },
    { label: i18n.t('models.attachment'), enabled: !!data.attachment },
    { label: i18n.t('models.open_weights'), enabled: !!data.open_weights },
  ];
}

function modalityChips(value: unknown): { input: string[]; output: string[] } {
  if (!value || typeof value !== 'object') return { input: [], output: [] };
  const modalities = value as Record<string, unknown>;
  return {
    input: Array.isArray(modalities.input) ? modalities.input.map(String) : [],
    output: Array.isArray(modalities.output) ? modalities.output.map(String) : [],
  };
}

function settingsPath(entry: ModelCatalogEntry): string {
  return `models["${entry.catalog_id}"]`;
}

function aaPerformanceRows(entry: ModelCatalogEntry): Array<{ label: string; value: string }> {
  const perf = entry.artificial_analysis?.performance;
  if (!perf) return [];
  const rows: Array<{ label: string; value: string }> = [];
  if (perf.median_output_tokens_per_second != null && perf.median_output_tokens_per_second > 0) {
    rows.push({
      label: i18n.t('models.aa_output_speed'),
      value: `${Number(perf.median_output_tokens_per_second).toFixed(1)} t/s`,
    });
  }
  if (perf.median_time_to_first_token_seconds != null) {
    rows.push({
      label: i18n.t('models.aa_ttft'),
      value: `${Number(perf.median_time_to_first_token_seconds).toFixed(2)} s`,
    });
  }
  return rows;
}

function aaScoreRows(entry: ModelCatalogEntry): Array<{ label: string; value: string }> {
  const aa = entry.artificial_analysis;
  if (!aa) return [];
  const evalLabels: Record<string, string> = {
    artificial_analysis_intelligence_index: i18n.t('models.aa_intelligence'),
    artificial_analysis_coding_index: i18n.t('models.aa_coding'),
    artificial_analysis_math_index: i18n.t('models.aa_math'),
    tau2: 'Tau-2',
    terminalbench_hard: 'TerminalBench Hard',
    livecodebench: 'LiveCodeBench',
    scicode: 'SciCode',
    gpqa: 'GPQA',
    hle: 'HLE',
  };
  return Object.entries(evalLabels)
    .map(([key, label]) => {
      const value = aa.evaluations[key as keyof typeof aa.evaluations];
      if (value == null) return null;
      return { label, value: Number(value).toFixed(1) };
    })
    .filter((row): row is { label: string; value: string } => row !== null);
}

const rows = computed(() => {
  const query = searchQuery.value.trim().toLowerCase();
  let result = entries.value.filter((entry) => {
    if (statusFilter.value === 'enabled' && !entry.enabled) return false;
    if (statusFilter.value === 'disabled' && entry.enabled) return false;
    if (!query) return true;
    const name = displayName(entry).toLowerCase();
    return name.includes(query) || entry.catalog_id.toLowerCase().includes(query);
  });

  result = [...result].sort((a, b) => {
    const order = sortDir.value === 'asc' ? 1 : -1;
    const compare = (left: string | number | boolean, right: string | number | boolean) => {
      if (typeof left === 'number' && typeof right === 'number') return (left - right) * order;
      if (typeof left === 'boolean' && typeof right === 'boolean') {
        return (Number(left) - Number(right)) * order;
      }
      return String(left ?? '').localeCompare(String(right ?? '')) * order;
    };

    switch (sortKey.value) {
      case 'id':
        return compare(a.catalog_id, b.catalog_id);
      case 'family':
        return compare(String(md(a).family ?? ''), String(md(b).family ?? ''));
      case 'context':
        return compare(limitField(a, 'context') ?? 0, limitField(b, 'context') ?? 0);
      case 'knowledge':
        return compare(String(md(a).knowledge ?? ''), String(md(b).knowledge ?? ''));
      case 'release_date':
        return compare(String(md(a).release_date ?? ''), String(md(b).release_date ?? ''));
      case 'enabled':
        return compare(a.enabled, b.enabled);
      default:
        return compare(displayName(a), displayName(b));
    }
  });

  return result;
});

onMounted(loadEntries);

async function loadEntries(options?: { silent?: boolean }) {
  if (!options?.silent) loading.value = true;
  try {
    entries.value = await api.models.listCatalog();
    if (
      expandedCatalogId.value &&
      !entries.value.some((e) => e.catalog_id === expandedCatalogId.value)
    ) {
      expandedCatalogId.value = null;
    }
  } catch (e) {
    entries.value = [];
    toast.error(e instanceof Error ? e.message : i18n.t('models.load_failed'));
  } finally {
    if (!options?.silent) loading.value = false;
  }
}

async function toggleExpanded(catalogId: string) {
  if (expandedCatalogId.value === catalogId) {
    expandedCatalogId.value = null;
    return;
  }
  expandedCatalogId.value = catalogId;
  if (endpointCache.value[catalogId]) return;
  endpointLoading.value = catalogId;
  try {
    const eps = await api.models.endpoints(catalogId);
    endpointCache.value = { ...endpointCache.value, [catalogId]: eps };
  } catch {
    endpointCache.value = { ...endpointCache.value, [catalogId]: [] };
  } finally {
    endpointLoading.value = null;
  }
}

async function toggleEndpoint(catalogId: string, ep: ModelEndpoint) {
  try {
    await api.models.updateEndpoint(ep.id, !ep.enabled);
    const eps = await api.models.endpoints(catalogId);
    endpointCache.value = { ...endpointCache.value, [catalogId]: eps };
    toast.success(
      i18n
        .t('models.endpoint_toggle_success')
        .replace('{name}', ep.provider_name)
        .replace('{status}', !ep.enabled ? i18n.t('common.enabled') : i18n.t('common.disabled'))
    );
    dataRevision.touchModels();
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('common.error'));
  }
}

function formatEndpointCost(value: number | null | undefined): string {
  if (value == null || value < 0) return '—';
  return `$${value.toFixed(4)}`;
}

async function toggleEnabled(entry: ModelCatalogEntry) {
  const nextEnabled = !entry.enabled;
  try {
    await api.models.update(entry.id, { enabled: nextEnabled });
    entries.value = entries.value.map((e) =>
      e.catalog_id === entry.catalog_id
        ? { ...e, enabled: nextEnabled, settings: { ...e.settings, enabled: nextEnabled } }
        : e
    );
    const statusText = nextEnabled ? i18n.t('common.enabled') : i18n.t('common.disabled');
    toast.success(
      i18n
        .t('models.toggle_success')
        .replace('{name}', displayName(entry))
        .replace('{status}', statusText)
    );
    dataRevision.touchModels();
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('common.error'));
  }
}
</script>

<template>
  <PageHeader :title="i18n.t('models.title')" :description="i18n.t('models.subtitle')" />

  <div v-if="loading" class="skeleton" style="height: 260px; border-radius: var(--radius-lg)"></div>
  <template v-else>
    <section class="model-toolbar">
      <div class="toolbar-col">
        <div class="search-wrap">
          <svg
            class="search-icon"
            width="15"
            height="15"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2.4"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <circle cx="11" cy="11" r="8" />
            <path d="m21 21-4.3-4.3" />
          </svg>
          <input
            class="input search-input"
            type="text"
            :placeholder="i18n.t('models.search_placeholder')"
            v-model="searchQuery"
          />
        </div>
      </div>
      <div class="toolbar-col">
        <div class="filter-segment" role="group">
          <button
            type="button"
            class="segment-btn"
            :class="{ active: statusFilter === 'all' }"
            @click="statusFilter = 'all'"
          >
            {{ i18n.t('models.filter_all_status') }}
          </button>
          <button
            type="button"
            class="segment-btn"
            :class="{ active: statusFilter === 'enabled' }"
            @click="statusFilter = 'enabled'"
          >
            {{ i18n.t('models.filter_enabled') }}
          </button>
          <button
            type="button"
            class="segment-btn"
            :class="{ active: statusFilter === 'disabled' }"
            @click="statusFilter = 'disabled'"
          >
            {{ i18n.t('models.filter_disabled') }}
          </button>
        </div>
      </div>
      <div class="toolbar-col toolbar-count">
        <span class="muted text-xs">{{ rows.length }} / {{ entries.length }}</span>
      </div>
    </section>

    <section class="model-table-wrap">
      <div class="model-table">
        <div
          v-for="entry in rows"
          :key="entry.catalog_id"
          class="model-block"
          :class="{ expanded: expandedCatalogId === entry.catalog_id }"
        >
          <button
            type="button"
            class="model-card-button"
            @click="toggleExpanded(entry.catalog_id)"
            :aria-expanded="expandedCatalogId === entry.catalog_id"
          >
            <div class="model-card-left">
              <div class="model-card-logo">
                <CatalogLogo
                  v-if="labId(entry)"
                  :id="labId(entry)"
                  kind="lab"
                  :size="22"
                  :alt="displayName(entry)"
                />
              </div>
              <div class="model-card-names">
                <strong class="model-card-title">{{ displayName(entry) }}</strong>
                <div class="model-card-meta-row">
                  <span class="model-card-id mono">{{ entry.catalog_id }}</span>
                  <span class="model-card-family">{{ String(md(entry).family ?? '—') }}</span>
                </div>
              </div>
            </div>

            <div class="model-card-middle">
              <span class="constraint-badge" :title="i18n.t('models.col_context')">
                <span class="badge-icon">CTX</span>
                <span class="badge-val mono">{{ formatTokens(limitField(entry, 'context')) }}</span>
              </span>
              <span class="constraint-badge" :title="i18n.t('models.col_output')">
                <span class="badge-icon">OUT</span>
                <span class="badge-val mono">{{ formatTokens(limitField(entry, 'output')) }}</span>
              </span>
            </div>

            <div class="model-card-right">
              <div v-if="capabilityFlags(entry).length > 0" class="cap-badges">
                <span
                  v-for="flag in capabilityFlags(entry).slice(0, 3)"
                  :key="flag"
                  class="badge-cap"
                  >{{ flag }}</span
                >
              </div>

              <span class="badge-status" :class="{ enabled: entry.enabled }">
                <span class="status-dot"></span>
                {{ entry.enabled ? i18n.t('common.enabled') : i18n.t('common.disabled') }}
              </span>

              <div class="model-card-chevron">
                <svg
                  width="14"
                  height="14"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="2.5"
                  :style="{
                    transform: `rotate(${expandedCatalogId === entry.catalog_id ? 180 : 0}deg)`,
                    transition: 'transform 0.2s',
                  }"
                >
                  <polyline points="6 9 12 15 18 9" />
                </svg>
              </div>
            </div>
          </button>

          <div v-if="expandedCatalogId === entry.catalog_id" class="detail-panel">
            <section class="detail-section">
              <div class="detail-section-head">
                <h4>{{ i18n.t('models.section_models_dev') }}</h4>
              </div>

              <div v-if="Object.keys(md(entry)).length === 0" class="detail-empty">
                {{ i18n.t('models.models_dev_empty') }}
              </div>
              <template v-else>
                <div class="detail-subsection">
                  <h5>{{ i18n.t('models.detail_basic') }}</h5>
                  <div class="spec-grid">
                    <div class="spec-item">
                      <span class="spec-label">{{ i18n.t('models.col_name') }}</span>
                      <span class="spec-value">{{ displayName(entry) }}</span>
                    </div>
                    <div class="spec-item">
                      <span class="spec-label">{{ i18n.t('models.col_id') }}</span>
                      <span class="spec-value mono">{{ entry.catalog_id }}</span>
                    </div>
                    <div class="spec-item">
                      <span class="spec-label">{{ i18n.t('models.family') }}</span>
                      <span class="spec-value">{{ String(md(entry).family ?? '—') }}</span>
                    </div>
                    <div class="spec-item">
                      <span class="spec-label">{{ i18n.t('models.knowledge_cutoff') }}</span>
                      <span class="spec-value">{{ String(md(entry).knowledge ?? '—') }}</span>
                    </div>
                    <div class="spec-item">
                      <span class="spec-label">{{ i18n.t('models.release_date') }}</span>
                      <span class="spec-value">{{ String(md(entry).release_date ?? '—') }}</span>
                    </div>
                    <div class="spec-item">
                      <span class="spec-label">{{ i18n.t('models.last_updated') }}</span>
                      <span class="spec-value">{{ String(md(entry).last_updated ?? '—') }}</span>
                    </div>
                  </div>
                </div>

                <div class="detail-subsection">
                  <h5>{{ i18n.t('models.detail_limits') }}</h5>
                  <div class="limit-cards">
                    <div class="limit-card">
                      <span class="limit-label">{{ i18n.t('models.col_context') }}</span>
                      <span class="limit-value mono">{{
                        formatTokens(limitField(entry, 'context'))
                      }}</span>
                    </div>
                    <div class="limit-card">
                      <span class="limit-label">{{ i18n.t('models.col_output') }}</span>
                      <span class="limit-value mono">{{
                        formatTokens(limitField(entry, 'output'))
                      }}</span>
                    </div>
                  </div>
                </div>

                <div class="detail-subsection">
                  <h5>{{ i18n.t('models.detail_capabilities') }}</h5>
                  <div class="cap-grid">
                    <span
                      v-for="cap in capabilityItems(entry)"
                      :key="cap.label"
                      class="cap-pill"
                      :class="{ on: cap.enabled }"
                      >{{ cap.label }} ·
                      {{
                        cap.enabled ? i18n.t('models.detail_yes') : i18n.t('models.detail_no')
                      }}</span
                    >
                  </div>
                </div>

                <div
                  v-if="
                    modalityChips(md(entry).modalities).input.length > 0 ||
                    modalityChips(md(entry).modalities).output.length > 0
                  "
                  class="detail-subsection"
                >
                  <h5>{{ i18n.t('models.detail_modalities') }}</h5>
                  <div class="modality-row">
                    <div
                      v-if="modalityChips(md(entry).modalities).input.length > 0"
                      class="modality-group"
                    >
                      <span class="modality-dir">{{ i18n.t('dashboard.inputs') }}</span>
                      <div class="chip-row">
                        <span
                          v-for="item in modalityChips(md(entry).modalities).input"
                          :key="item"
                          class="chip"
                          >{{ item }}</span
                        >
                      </div>
                    </div>
                    <div
                      v-if="modalityChips(md(entry).modalities).output.length > 0"
                      class="modality-group"
                    >
                      <span class="modality-dir">{{ i18n.t('dashboard.outputs') }}</span>
                      <div class="chip-row">
                        <span
                          v-for="item in modalityChips(md(entry).modalities).output"
                          :key="item"
                          class="chip"
                          >{{ item }}</span
                        >
                      </div>
                    </div>
                  </div>
                </div>

                <div v-if="benchmarks(entry).length > 0" class="detail-subsection">
                  <h5>{{ i18n.t('models.benchmarks') }}</h5>
                  <div class="mini-table-wrap">
                    <table class="mini-table">
                      <thead>
                        <tr>
                          <th>{{ i18n.t('models.detail_benchmark_name') }}</th>
                          <th>{{ i18n.t('models.detail_benchmark_score') }}</th>
                          <th>{{ i18n.t('models.detail_benchmark_metric') }}</th>
                          <th>{{ i18n.t('models.detail_benchmark_date') }}</th>
                        </tr>
                      </thead>
                      <tbody>
                        <tr v-for="bench in benchmarks(entry)" :key="`${bench.name}-${bench.date}`">
                          <td>
                            <a
                              v-if="bench.source"
                              :href="bench.source"
                              target="_blank"
                              rel="noopener noreferrer"
                              class="detail-link"
                              >{{ bench.name }}</a
                            >
                            <template v-else>{{ bench.name }}</template>
                          </td>
                          <td class="mono">{{ bench.score }}</td>
                          <td>{{ bench.metric }}</td>
                          <td>{{ bench.date }}</td>
                        </tr>
                      </tbody>
                    </table>
                  </div>
                </div>

                <div v-if="weights(entry).length > 0" class="detail-subsection">
                  <h5>{{ i18n.t('models.weights') }}</h5>
                  <div class="link-list">
                    <a
                      v-for="weight in weights(entry)"
                      :key="weight.url"
                      :href="weight.url"
                      target="_blank"
                      rel="noopener noreferrer"
                      class="detail-link"
                      >{{ weight.label }} ↗</a
                    >
                  </div>
                </div>
              </template>
            </section>

            <section class="detail-section">
              <div class="detail-section-head">
                <h4>{{ i18n.t('models.section_aa') }}</h4>
              </div>
              <template v-if="entry.artificial_analysis">
                <div class="spec-grid">
                  <div class="spec-item">
                    <span class="spec-label">{{ i18n.t('models.col_name') }}</span>
                    <span class="spec-value">{{ entry.artificial_analysis.name }}</span>
                  </div>
                  <div class="spec-item">
                    <span class="spec-label">slug</span>
                    <span class="spec-value mono">{{ entry.artificial_analysis.slug }}</span>
                  </div>
                  <div class="spec-item">
                    <span class="spec-label">{{ i18n.t('models.aa_creator') }}</span>
                    <span class="spec-value">{{
                      entry.artificial_analysis.creator_name ||
                      entry.artificial_analysis.creator_slug ||
                      '—'
                    }}</span>
                  </div>
                </div>
                <div
                  v-if="aaPerformanceRows(entry).length > 0"
                  class="detail-subsection compact-top"
                >
                  <h5>{{ i18n.t('models.aa_performance') }}</h5>
                  <div class="score-grid">
                    <div
                      v-for="score in aaPerformanceRows(entry)"
                      :key="score.label"
                      class="score-card"
                    >
                      <span class="score-label">{{ score.label }}</span>
                      <span class="score-value mono">{{ score.value }}</span>
                    </div>
                  </div>
                </div>
                <div v-if="aaScoreRows(entry).length > 0" class="detail-subsection compact-top">
                  <h5>{{ i18n.t('models.aa_scores') }}</h5>
                  <div class="score-grid">
                    <div v-for="score in aaScoreRows(entry)" :key="score.label" class="score-card">
                      <span class="score-label">{{ score.label }}</span>
                      <span class="score-value mono">{{ score.value }}</span>
                    </div>
                  </div>
                </div>
              </template>
              <div v-else class="detail-empty">{{ i18n.t('models.aa_empty') }}</div>
            </section>

            <section class="detail-section">
              <div class="detail-section-head">
                <h4>{{ i18n.t('models.section_gateways') }}</h4>
                <span v-if="endpointCache[entry.catalog_id]?.length" class="gateway-count">{{
                  endpointCache[entry.catalog_id].length
                }}</span>
              </div>
              <div v-if="endpointLoading === entry.catalog_id" class="detail-empty">
                {{ i18n.t('models.endpoints_loading') }}
              </div>
              <div
                v-else-if="(endpointCache[entry.catalog_id] ?? []).length === 0"
                class="detail-empty"
              >
                {{ i18n.t('models.no_sub_providers') }}
              </div>
              <div v-else class="gateway-grid">
                <article
                  v-for="ep in endpointCache[entry.catalog_id] ?? []"
                  :key="ep.id"
                  class="gateway-card"
                  :class="{ degraded: ep.status < 0 }"
                >
                  <div class="gateway-card-head">
                    <div class="gateway-title">
                      <CatalogLogo
                        v-if="ep.provider_tag"
                        :id="ep.provider_tag"
                        kind="provider"
                        :size="20"
                        :alt="ep.provider_name"
                      />
                      <span class="gateway-name">{{ ep.provider_name }}</span>
                    </div>
                    <button
                      type="button"
                      class="gateway-toggle"
                      :class="{ on: ep.enabled }"
                      @click="toggleEndpoint(entry.catalog_id, ep)"
                    >
                      {{ ep.enabled ? i18n.t('common.enabled') : i18n.t('common.disabled') }}
                    </button>
                  </div>
                  <div class="gateway-health" :class="{ ok: ep.status === 0 }">
                    {{
                      ep.status === 0
                        ? i18n.t('models.endpoint_online')
                        : i18n.t('models.endpoint_degraded')
                    }}
                  </div>
                  <div class="gateway-pricing mono">
                    <span
                      >{{ i18n.t('dashboard.inputs') }}
                      {{ formatEndpointCost(ep.input_cost) }}</span
                    >
                    <span class="gateway-sep">·</span>
                    <span
                      >{{ i18n.t('dashboard.outputs') }}
                      {{ formatEndpointCost(ep.output_cost) }}</span
                    >
                  </div>
                  <div v-if="ep.native_model_id" class="gateway-native mono">
                    {{ ep.native_model_id }}
                  </div>
                  <div class="gateway-meta">
                    <span v-if="ep.upstream_protocol" class="gateway-badge gateway-protocol mono">{{
                      ep.upstream_protocol
                    }}</span>
                    <span
                      v-if="ep.quantization && ep.quantization !== 'unknown'"
                      class="gateway-badge"
                      >{{ ep.quantization }}</span
                    >
                    <span v-if="ep.supports_tools" class="gateway-badge">{{
                      i18n.t('models.tool_call')
                    }}</span>
                    <span v-if="ep.context_length" class="gateway-badge">{{
                      i18n.tParams('models.gateway_context_badge', {
                        tokens: formatTokens(ep.context_length),
                      })
                    }}</span>
                    <span v-if="ep.uptime_30m != null" class="gateway-badge">{{
                      i18n.tParams('models.gateway_uptime_badge', { pct: ep.uptime_30m.toFixed(1) })
                    }}</span>
                  </div>
                </article>
              </div>
            </section>

            <section class="detail-section">
              <div class="detail-section-head">
                <h4>{{ i18n.t('models.section_settings') }}</h4>
              </div>
              <div class="settings-block">
                <div class="settings-toggle-row">
                  <label class="toggle" @click.stop>
                    <input
                      type="checkbox"
                      :checked="entry.enabled"
                      @change="toggleEnabled(entry)"
                    />
                    <span class="toggle-slider"></span>
                  </label>
                  <div>
                    <div class="settings-label">{{ i18n.t('models.enabled_label') }}</div>
                    <div class="settings-hint">{{ i18n.t('models.enabled_hint') }}</div>
                  </div>
                  <span class="status-badge" :class="{ enabled: entry.enabled }">
                    {{ entry.enabled ? i18n.t('common.enabled') : i18n.t('common.disabled') }}
                  </span>
                </div>
                <div class="settings-meta">
                  <span class="spec-label">{{ i18n.t('models.settings_path_hint') }}</span>
                  <code class="settings-path">{{ settingsPath(entry) }}</code>
                </div>
              </div>
            </section>
          </div>
        </div>
      </div>

      <div v-if="rows.length === 0" class="empty-row">{{ i18n.t('models.empty') }}</div>
    </section>
  </template>
</template>

<style scoped src="../styles/models.css"></style>
