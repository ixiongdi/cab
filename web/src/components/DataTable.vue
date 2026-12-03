<script setup vapor lang="ts">
import { computed, ref, watch } from 'vue';
import type { Column } from '../lib/types';
import { i18n } from '../lib/i18n';
import EmptyState from './EmptyState.vue';

const props = withDefaults(
  defineProps<{
    columns: Column[];
    data: any[];
    emptyMessage?: string;
    emptyIcon?: string;
    showSearch?: boolean;
    pageSize?: number;
    searchPlaceholder?: string;
    ontoggleStatus?: (row: any) => void;
    isRowExpanded?: (row: any) => boolean;
    onRowClick?: (row: any) => void;
  }>(),
  {
    emptyIcon:
      'M20 13V6a2 2 0 00-2-2H6a2 2 0 00-2 2v7m16 0v5a2 2 0 01-2 2H6a2 2 0 01-2-2v-5m16 0h-2.586a1 1 0 00-.707.293l-2.414 2.414a1 1 0 01-.707.293h-3.172a1 1 0 01-.707-.293l-2.414-2.414A1 1 0 006.586 13H4',
    showSearch: true,
    pageSize: 50,
  }
);

defineSlots<{
  rowActions?: (props: { row: any }) => any;
  expandedRow?: (props: { row: any }) => any;
}>();

const sortKey = ref('');
const sortDir = ref<'asc' | 'desc'>('asc');
const searchQuery = ref('');
const currentPage = ref(1);

const selectedProvider = ref('all');
const selectedProtocol = ref('all');
const selectedStatus = ref('all');
const selectedContext = ref('all');
const selectedPrice = ref('all');

watch(
  [searchQuery, selectedProvider, selectedProtocol, selectedStatus, selectedContext, selectedPrice],
  () => {
    currentPage.value = 1;
  }
);

function handleSort(key: string) {
  if (sortKey.value === key) {
    sortDir.value = sortDir.value === 'asc' ? 'desc' : 'asc';
  } else {
    sortKey.value = key;
    sortDir.value = 'asc';
  }
}

function clearAllFilters() {
  searchQuery.value = '';
  selectedProvider.value = 'all';
  selectedProtocol.value = 'all';
  selectedStatus.value = 'all';
  selectedContext.value = 'all';
  selectedPrice.value = 'all';
}

const uniqueProviders = computed(() => {
  const set = new Set<string>();
  for (const item of props.data) {
    const p = item.provider_name || item.provider || item.provider_id;
    if (p) set.add(p);
  }
  return Array.from(set).sort();
});

function tokenMatchRow(row: any, query: string): boolean {
  if (!query) return true;
  const tokens = query
    .toLowerCase()
    .split(/\s+/)
    .filter((t) => t.length > 0);
  if (tokens.length === 0) return true;

  return tokens.every((token) => {
    return (
      props.columns.some((col) => {
        const val = row[col.key];
        if (val == null) return false;
        return String(val).toLowerCase().includes(token);
      }) ||
      (row.name && String(row.name).toLowerCase().includes(token)) ||
      (row.id && String(row.id).toLowerCase().includes(token)) ||
      (row.display_name && String(row.display_name).toLowerCase().includes(token)) ||
      (row.provider_name && String(row.provider_name).toLowerCase().includes(token))
    );
  });
}

const filteredData = computed(() => {
  return props.data.filter((row) => {
    if (!tokenMatchRow(row, searchQuery.value)) return false;

    if (selectedProvider.value !== 'all') {
      const p = row.provider_name || row.provider || row.provider_id;
      if (p !== selectedProvider.value) return false;
    }

    if (selectedProtocol.value !== 'all') {
      if (row.protocol !== selectedProtocol.value) return false;
    }

    if (selectedStatus.value !== 'all') {
      const isActive = row.enabled === 1 || row.enabled === true;
      const wantActive = selectedStatus.value === 'active';
      if (isActive !== wantActive) return false;
    }

    if (selectedContext.value !== 'all') {
      const len = row.context_length || 0;
      if (selectedContext.value === '8k' && len < 8192) return false;
      if (selectedContext.value === '32k' && len < 32768) return false;
      if (selectedContext.value === '128k' && len < 131072) return false;
    }

    if (selectedPrice.value !== 'all') {
      const cost = row.input_cost ?? 0;
      if (selectedPrice.value === 'free' && cost > 0) return false;
      if (selectedPrice.value === 'budget' && (cost <= 0 || cost > 1)) return false;
      if (selectedPrice.value === 'mid' && (cost <= 1 || cost > 10)) return false;
      if (selectedPrice.value === 'premium' && cost <= 10) return false;
    }

    return true;
  });
});

const sortedData = computed(() => {
  const key = sortKey.value;
  if (!key) return filteredData.value;
  return [...filteredData.value].sort((a, b) => {
    const aVal = a[key];
    const bVal = b[key];
    if (aVal == null) return 1;
    if (bVal == null) return -1;

    if (typeof aVal === 'string') {
      return sortDir.value === 'asc' ? aVal.localeCompare(bVal) : bVal.localeCompare(aVal);
    }
    return sortDir.value === 'asc' ? aVal - bVal : bVal - aVal;
  });
});

const totalPages = computed(() => Math.max(1, Math.ceil(sortedData.value.length / props.pageSize)));

const paginatedData = computed(() => {
  if (props.pageSize <= 0) return sortedData.value;
  const start = (currentPage.value - 1) * props.pageSize;
  return sortedData.value.slice(start, start + props.pageSize);
});

function getVisiblePages(current: number, total: number) {
  const pages: number[] = [];
  if (total <= 5) {
    for (let i = 1; i <= total; i++) pages.push(i);
  } else {
    pages.push(1);
    if (current > 3) pages.push(-1);
    const start = Math.max(2, current - 1);
    const end = Math.min(total - 1, current + 1);
    for (let i = start; i <= end; i++) {
      if (!pages.includes(i)) pages.push(i);
    }
    if (current < total - 2) pages.push(-1);
    if (!pages.includes(total)) pages.push(total);
  }
  return pages;
}

function handleRowClick(event: MouseEvent, row: any) {
  const target = event.target as HTMLElement;
  if (target.closest('a, button, input, select, label')) return;
  props.onRowClick?.(row);
}

const enabledColumnKeys = computed(() => new Set(['enabled', 'effective_enabled']));
</script>

<template>
  <div class="data-table-container">
    <div v-if="showSearch && data.length > 0" class="search-bar-container fade-in">
      <div class="search-input-wrapper">
        <svg
          class="search-icon"
          width="15"
          height="15"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2.5"
          stroke-linecap="round"
          stroke-linejoin="round"
        >
          <circle cx="11" cy="11" r="8" />
          <path d="m21 21-4.3-4.3" />
        </svg>
        <input
          type="text"
          class="input search-input"
          :placeholder="searchPlaceholder ?? i18n.t('datatable.search_placeholder')"
          v-model="searchQuery"
        />
        <button
          v-if="searchQuery"
          class="clear-btn"
          @click="searchQuery = ''"
          :aria-label="i18n.t('datatable.clear_search')"
          type="button"
        >
          <svg
            width="12"
            height="12"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2.5"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <path d="M18 6 6 18M6 6l12 12" />
          </svg>
        </button>
      </div>

      <div class="filters-wrapper">
        <select
          v-if="uniqueProviders.length > 1"
          class="select filter-select"
          v-model="selectedProvider"
        >
          <option value="all">{{ i18n.t('datatable.all_providers') }}</option>
          <option v-for="provider in uniqueProviders" :key="provider" :value="provider">
            {{ provider }}
          </option>
        </select>

        <select
          v-if="columns.some((c) => c.key === 'protocol')"
          class="select filter-select"
          v-model="selectedProtocol"
        >
          <option value="all">{{ i18n.t('datatable.all_protocols') }}</option>
          <option value="openai">{{ i18n.t('datatable.protocol_openai') }}</option>
          <option value="anthropic-messages">{{ i18n.t('datatable.protocol_anthropic') }}</option>
        </select>

        <select
          v-if="columns.some((c) => c.key === 'context_length')"
          class="select filter-select"
          v-model="selectedContext"
        >
          <option value="all">{{ i18n.t('datatable.all_context') }}</option>
          <option value="8k">≥ 8K</option>
          <option value="32k">≥ 32K</option>
          <option value="128k">≥ 128K</option>
        </select>

        <select
          v-if="columns.some((c) => c.key === 'input_cost')"
          class="select filter-select"
          v-model="selectedPrice"
        >
          <option value="all">{{ i18n.t('datatable.all_price') }}</option>
          <option value="free">{{ i18n.t('datatable.price_free') }}</option>
          <option value="budget">{{ i18n.t('datatable.price_budget') }}</option>
          <option value="mid">{{ i18n.t('datatable.price_mid') }}</option>
          <option value="premium">{{ i18n.t('datatable.price_premium') }}</option>
        </select>

        <select
          v-if="columns.some((c) => c.key === 'enabled' || c.key === 'effective_enabled')"
          class="select filter-select"
          v-model="selectedStatus"
        >
          <option value="all">{{ i18n.t('datatable.all_status') }}</option>
          <option value="active">{{ i18n.t('datatable.status_active') }}</option>
          <option value="inactive">{{ i18n.t('datatable.status_inactive') }}</option>
        </select>
      </div>
    </div>

    <div
      v-if="
        showSearch &&
        data.length > 0 &&
        (searchQuery ||
          selectedProvider !== 'all' ||
          selectedProtocol !== 'all' ||
          selectedStatus !== 'all' ||
          selectedContext !== 'all' ||
          selectedPrice !== 'all')
      "
      class="active-filters-chips fade-in"
    >
      <span class="chips-label text-muted">{{ i18n.t('datatable.filters') }}</span>

      <div v-if="searchQuery" class="filter-chip">
        <span class="chip-key">{{ i18n.t('datatable.filter_query') }}:</span>
        <span class="chip-val">{{ searchQuery }}</span>
        <button class="chip-remove" @click="searchQuery = ''">✕</button>
      </div>

      <div v-if="selectedProvider !== 'all'" class="filter-chip">
        <span class="chip-key">{{ i18n.t('datatable.filter_provider') }}:</span>
        <span class="chip-val">{{ selectedProvider }}</span>
        <button class="chip-remove" @click="selectedProvider = 'all'">✕</button>
      </div>

      <div v-if="selectedProtocol !== 'all'" class="filter-chip">
        <span class="chip-key">{{ i18n.t('datatable.filter_protocol') }}:</span>
        <span class="chip-val">{{ selectedProtocol }}</span>
        <button class="chip-remove" @click="selectedProtocol = 'all'">✕</button>
      </div>

      <div v-if="selectedContext !== 'all'" class="filter-chip">
        <span class="chip-key">{{ i18n.t('datatable.filter_context') }}:</span>
        <span class="chip-val">≥ {{ selectedContext.toUpperCase() }}</span>
        <button class="chip-remove" @click="selectedContext = 'all'">✕</button>
      </div>

      <div v-if="selectedPrice !== 'all'" class="filter-chip">
        <span class="chip-key">{{ i18n.t('datatable.filter_price') }}:</span>
        <span class="chip-val">{{
          selectedPrice === 'free'
            ? i18n.t('datatable.price_free')
            : selectedPrice === 'budget'
              ? i18n.t('datatable.price_budget')
              : selectedPrice === 'mid'
                ? i18n.t('datatable.price_mid')
                : i18n.t('datatable.price_premium')
        }}</span>
        <button class="chip-remove" @click="selectedPrice = 'all'">✕</button>
      </div>

      <div v-if="selectedStatus !== 'all'" class="filter-chip">
        <span class="chip-key">{{ i18n.t('datatable.filter_status') }}:</span>
        <span class="chip-val">{{
          selectedStatus === 'active'
            ? i18n.t('datatable.status_active')
            : i18n.t('datatable.status_inactive')
        }}</span>
        <button class="chip-remove" @click="selectedStatus = 'all'">✕</button>
      </div>

      <button class="btn btn-ghost btn-sm clear-all-btn" @click="clearAllFilters" type="button">
        {{ i18n.t('datatable.clear_all') }}
      </button>

      <div style="flex-grow: 1"></div>

      <div class="search-results-count mono">
        {{
          i18n.tParams('datatable.found_count', {
            found: filteredData.length,
            total: data.length,
          })
        }}
      </div>
    </div>

    <EmptyState
      v-if="filteredData.length === 0"
      :message="emptyMessage ?? i18n.t('datatable.empty')"
      :icon="emptyIcon"
    />
    <template v-else>
      <div class="table-wrapper">
        <table>
          <thead>
            <tr>
              <th
                v-for="col in columns"
                :key="col.key"
                :style="{ width: col.width, textAlign: col.align ?? 'left' }"
                :class="{ sortable: col.sortable }"
                @click="col.sortable && handleSort(col.key)"
              >
                <span class="th-content">
                  {{ col.label }}
                  <svg
                    v-if="col.sortable && sortKey === col.key"
                    class="sort-icon"
                    width="10"
                    height="10"
                    viewBox="0 0 24 24"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2.5"
                    stroke-linecap="round"
                    stroke-linejoin="round"
                  >
                    <path v-if="sortDir === 'asc'" d="M18 15l-6-6-6 6" />
                    <path v-else d="M6 9l6 6 6-6" />
                  </svg>
                </span>
              </th>
              <th v-if="$slots.rowActions" style="width: 100px; text-align: right">
                {{ i18n.t('datatable.actions') }}
              </th>
            </tr>
          </thead>
          <tbody>
            <template v-for="(row, i) in paginatedData" :key="row.id ?? i">
              <tr
                class="fade-in"
                :class="{ clickable: onRowClick }"
                :style="{ animationDelay: `${Math.min(i * 15, 150)}ms` }"
                @click="handleRowClick($event, row)"
              >
                <td
                  v-for="col in columns"
                  :key="col.key"
                  :style="{ textAlign: col.align ?? 'left' }"
                >
                  <label
                    v-if="enabledColumnKeys.has(col.key) && ontoggleStatus"
                    class="toggle"
                    style="transform: scale(0.85); display: inline-block"
                    @click.stop
                    role="presentation"
                  >
                    <input
                      type="checkbox"
                      :checked="row[col.key]"
                      @change="ontoggleStatus?.(row)"
                    />
                    <span class="toggle-slider"></span>
                  </label>
                  <span v-else-if="col.render" v-html="col.render(row[col.key], row)"></span>
                  <template v-else>{{ row[col.key] ?? '—' }}</template>
                </td>
                <td v-if="$slots.rowActions" style="text-align: right" @click.stop>
                  <slot name="rowActions" :row="row" />
                </td>
              </tr>
              <tr v-if="$slots.expandedRow && isRowExpanded?.(row)" class="expanded-row-tr">
                <td
                  :colspan="columns.length + ($slots.rowActions ? 1 : 0)"
                  style="padding: 0; border-top: none"
                >
                  <slot name="expandedRow" :row="row" />
                </td>
              </tr>
            </template>
          </tbody>
        </table>
      </div>

      <div v-if="pageSize > 0 && totalPages > 1" class="pagination-container fade-in">
        <div class="pagination-info">
          {{
            i18n.tParams('datatable.showing_range', {
              start: Math.min(filteredData.length, (currentPage - 1) * pageSize + 1),
              end: Math.min(filteredData.length, currentPage * pageSize),
              total: filteredData.length,
            })
          }}
        </div>
        <div class="pagination-buttons">
          <button
            class="btn btn-secondary btn-sm"
            :disabled="currentPage === 1"
            @click="currentPage = Math.max(1, currentPage - 1)"
            type="button"
          >
            {{ i18n.t('common.previous') }}
          </button>

          <div class="pagination-pages">
            <template v-for="(p, index) in getVisiblePages(currentPage, totalPages)" :key="index">
              <span v-if="p === -1" class="pagination-ellipsis">...</span>
              <button
                v-else
                class="btn btn-sm page-num-btn"
                :class="{ 'active-page': currentPage === p }"
                @click="currentPage = p"
                type="button"
              >
                {{ p }}
              </button>
            </template>
          </div>

          <button
            class="btn btn-secondary btn-sm"
            :disabled="currentPage === totalPages"
            @click="currentPage = Math.min(totalPages, currentPage + 1)"
            type="button"
          >
            {{ i18n.t('common.next') }}
          </button>
        </div>
      </div>
    </template>
  </div>
</template>

<style scoped src="../styles/data-table.css"></style>
