<script setup vapor lang="ts">
import { computed, onMounted, ref, watch } from 'vue';
import { api } from '../lib/api';
import { displayInputTokens, displayOutputTokens } from '../lib/cache-tokens';
import type { UsageSummary, UsageRecord, Column } from '../lib/types';
import PageHeader from '../components/PageHeader.vue';
import DataTable from '../components/DataTable.vue';
import { i18n } from '../lib/i18n';

const summary = ref<UsageSummary | null>(null);
const records = ref<UsageRecord[]>([]);
const loading = ref(true);
const range = ref('month');

const ranges = computed(() => [
  { value: 'day', label: i18n.t('usage.range_day') },
  { value: 'week', label: i18n.t('usage.range_week') },
  { value: 'month', label: i18n.t('usage.range_month') },
]);

async function loadData() {
  loading.value = true;
  try {
    const [s, r] = await Promise.all([
      api.usage.getSummary(range.value),
      api.usage.getRecords(range.value, 100),
    ]);
    summary.value = s;
    records.value = r.data;
  } catch (e) {
    console.error('Failed to load usage:', e);
  } finally {
    loading.value = false;
  }
}

onMounted(loadData);
watch(range, loadData);

const columns = computed((): Column[] => [
  {
    key: 'timestamp',
    label: i18n.t('usage.col_time'),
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
  { key: 'agent_id', label: i18n.t('usage.col_agent'), sortable: true },
  { key: 'provider_id', label: i18n.t('usage.col_provider'), sortable: true },
  { key: 'model_id', label: i18n.t('usage.col_model'), sortable: true },
  {
    key: 'input_tokens',
    label: i18n.t('usage.col_input'),
    sortable: true,
    render: (_v: number, row: UsageRecord) => displayInputTokens(row).toLocaleString(),
  },
  {
    key: 'output_tokens',
    label: i18n.t('usage.col_output'),
    sortable: true,
    render: (_v: number, row: UsageRecord) => displayOutputTokens(row).toLocaleString(),
  },
  {
    key: 'cost_usd',
    label: i18n.t('usage.col_cost'),
    sortable: true,
    render: (v: number) => `$${v.toFixed(4)}`,
  },
]);

function fmt(n: number): string {
  return n.toLocaleString();
}

function fmtCost(n: number): string {
  return `$${n.toFixed(4)}`;
}

const providerRows = computed(() =>
  summary.value
    ? Object.entries(summary.value.by_provider)
        .map(([id, s]) => ({ id, ...s }))
        .sort((a, b) => b.cost_usd - a.cost_usd)
    : []
);

const modelRows = computed(() =>
  summary.value
    ? Object.entries(summary.value.by_model)
        .map(([id, s]) => ({ id, ...s }))
        .sort((a, b) => b.cost_usd - a.cost_usd)
    : []
);

const agentRows = computed(() =>
  summary.value
    ? Object.entries(summary.value.by_agent)
        .map(([id, s]) => ({ id, ...s }))
        .sort((a, b) => b.requests - a.requests)
    : []
);

function pct(value: number, totalValue: number): number {
  return totalValue > 0 ? Math.max(2, Math.round((value / totalValue) * 100)) : 0;
}
</script>

<template>
  <PageHeader :title="i18n.t('usage.title')" :description="i18n.t('usage.subtitle')" />

  <div class="usage-page">
    <div class="range-selector">
      <button
        v-for="r in ranges"
        :key="r.value"
        class="range-btn"
        :class="{ active: range === r.value }"
        @click="range = r.value"
      >
        {{ r.label }}
      </button>
    </div>

    <div v-if="loading" class="loading">
      <svg
        class="spin"
        width="16"
        height="16"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        stroke-width="2.5"
      >
        <path d="M21 12a9 9 0 0 0-9-9 9.75 9.75 0 0 0-6.74 2.74L3 8" />
        <path d="M3 3v5h5" />
      </svg>
      &nbsp;{{ i18n.t('usage.loading') }}
    </div>
    <template v-else-if="summary">
      <div class="stats-grid">
        <div class="stat-card">
          <div class="stat-label">{{ i18n.t('usage.total_requests') }}</div>
          <div class="stat-value mono">{{ fmt(summary.total_requests) }}</div>
        </div>
        <div class="stat-card">
          <div class="stat-label">{{ i18n.t('usage.input_tokens') }}</div>
          <div class="stat-value mono">{{ fmt(summary.total_input_tokens) }}</div>
        </div>
        <div class="stat-card">
          <div class="stat-label">{{ i18n.t('usage.output_tokens') }}</div>
          <div class="stat-value mono">{{ fmt(summary.total_output_tokens) }}</div>
        </div>
        <div class="stat-card">
          <div class="stat-label">{{ i18n.t('usage.total_cost') }}</div>
          <div class="stat-value mono stat-value-accent">{{ fmtCost(summary.total_cost_usd) }}</div>
        </div>
      </div>

      <div class="breakdown-grid">
        <div class="breakdown-section">
          <h3>{{ i18n.t('usage.by_provider') }}</h3>
          <div class="breakdown-list">
            <div v-for="row in providerRows" :key="row.id" class="progress-item">
              <div class="progress-meta">
                <span class="progress-name">{{ row.id }}</span>
                <span class="progress-val mono">{{ fmtCost(row.cost_usd) }}</span>
              </div>
              <div class="progress-bar-track">
                <div
                  class="progress-bar-fill"
                  :style="{ width: `${pct(row.cost_usd, summary.total_cost_usd)}%` }"
                ></div>
              </div>
              <div class="progress-subinfo">
                <span>{{ fmt(row.requests) }} {{ i18n.t('usage.reqs') }}</span>
                <span
                  >{{ fmt(row.input_tokens + row.output_tokens) }}
                  {{ i18n.t('usage.tokens') }}</span
                >
              </div>
            </div>
            <div v-if="providerRows.length === 0" class="empty-list">
              {{ i18n.t('usage.no_provider_data') }}
            </div>
          </div>
        </div>

        <div class="breakdown-section">
          <h3>{{ i18n.t('usage.by_model') }}</h3>
          <div class="breakdown-list">
            <div v-for="row in modelRows" :key="row.id" class="progress-item">
              <div class="progress-meta">
                <span class="progress-name truncate" :title="row.id">{{ row.id }}</span>
                <span class="progress-val mono">{{ fmtCost(row.cost_usd) }}</span>
              </div>
              <div class="progress-bar-track">
                <div
                  class="progress-bar-fill highlight"
                  :style="{ width: `${pct(row.cost_usd, summary.total_cost_usd)}%` }"
                ></div>
              </div>
              <div class="progress-subinfo">
                <span>{{ fmt(row.requests) }} {{ i18n.t('usage.reqs') }}</span>
                <span
                  >{{ fmt(row.input_tokens + row.output_tokens) }}
                  {{ i18n.t('usage.tokens') }}</span
                >
              </div>
            </div>
            <div v-if="modelRows.length === 0" class="empty-list">
              {{ i18n.t('usage.no_model_data') }}
            </div>
          </div>
        </div>

        <div class="breakdown-section">
          <h3>{{ i18n.t('usage.by_agent') }}</h3>
          <div class="breakdown-list">
            <div v-for="row in agentRows" :key="row.id" class="progress-item">
              <div class="progress-meta">
                <span class="progress-name">{{ row.id }}</span>
                <span class="progress-val mono"
                  >{{ fmt(row.requests) }} {{ i18n.t('usage.reqs') }}</span
                >
              </div>
              <div class="progress-bar-track">
                <div
                  class="progress-bar-fill"
                  :style="{ width: `${pct(row.requests, summary.total_requests)}%` }"
                ></div>
              </div>
              <div class="progress-subinfo">
                <span
                  >{{ fmt(row.input_tokens + row.output_tokens) }}
                  {{ i18n.t('usage.tokens') }}</span
                >
                <span>{{ fmtCost(row.cost_usd) }} {{ i18n.t('usage.cost') }}</span>
              </div>
            </div>
            <div v-if="agentRows.length === 0" class="empty-list">
              {{ i18n.t('usage.no_agent_data') }}
            </div>
          </div>
        </div>
      </div>

      <div class="records-section">
        <h3>{{ i18n.t('usage.recent_records') }}</h3>
        <DataTable :columns="columns" :data="records" />
      </div>
    </template>
    <div v-else class="empty">{{ i18n.t('usage.empty') }}</div>
  </div>
</template>

<style scoped src="../styles/usage.css"></style>
