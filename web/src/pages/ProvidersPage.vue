<script setup vapor lang="ts">
import { computed, onMounted, ref } from 'vue';
import { api } from '../lib/api';
import type { Provider, ApiKeyConfig, ProviderEndpoint, Model } from '../lib/types';
import PageHeader from '../components/PageHeader.vue';
import { toast } from '../lib/toast';
import { i18n } from '../lib/i18n';
import { dataRevision } from '../lib/data-revision';
import CatalogLogo from '../components/CatalogLogo.vue';
import { modelLabId } from '../lib/models-dev';

type ProviderRow = Provider & { has_key: boolean };
type SortKey = 'name' | 'id' | 'model_count' | 'enabled';

const providers = ref<Provider[]>([]);
const allModels = ref<Model[]>([]);
const providerModelNames = ref<Record<string, string[]>>({});
const loading = ref(true);
const enablingAllFor = ref<string | null>(null);
const disablingAllFor = ref<string | null>(null);
const searchQuery = ref('');
const statusFilter = ref<'all' | 'enabled' | 'disabled'>('all');
const keyFilter = ref<'all' | 'configured' | 'missing'>('all');
const sortKey = ref<SortKey>('name');
const sortDir = ref<'asc' | 'desc'>('asc');
const enabledDrafts = ref<Record<string, boolean>>({});
const keyListDrafts = ref<Record<string, ApiKeyConfig[]>>({});
const endpointDrafts = ref<Record<string, ProviderEndpoint[]>>({});
const expandedProviderId = ref<string | null>(null);
const togglingModelId = ref<string | null>(null);

const providerRows = computed<ProviderRow[]>(() =>
  providers.value.map((provider) => {
    const draftKeys = keyListDrafts.value[provider.id] || [];
    return {
      ...provider,
      has_key: draftKeys.some((k) => k.key.trim().length > 0),
    };
  })
);

const rows = computed(() => {
  const query = searchQuery.value.trim().toLowerCase();
  let result = providerRows.value.filter((provider) => {
    if (keyFilter.value === 'configured' && !provider.has_key) return false;
    if (keyFilter.value === 'missing' && provider.has_key) return false;
    if (statusFilter.value === 'enabled' && !enabledDrafts.value[provider.id]) return false;
    if (statusFilter.value === 'disabled' && enabledDrafts.value[provider.id]) return false;

    if (!query) return true;
    return provider.name.toLowerCase().includes(query) || provider.id.toLowerCase().includes(query);
  });

  result = [...result].sort((a, b) => {
    const left = a[sortKey.value];
    const right = b[sortKey.value];
    const order = sortDir.value === 'asc' ? 1 : -1;
    if (typeof left === 'number' && typeof right === 'number') return (left - right) * order;
    if (typeof left === 'boolean' && typeof right === 'boolean')
      return (Number(left) - Number(right)) * order;
    return String(left ?? '').localeCompare(String(right ?? '')) * order;
  });

  return result;
});

onMounted(loadData);

function rebuildProviderModelNames(models: Model[]) {
  const map: Record<string, Set<string>> = {};
  for (const model of models) {
    const gatewayIds = new Set<string>();
    if (model.provider_id) gatewayIds.add(model.provider_id);
    const topId = model.top_provider?.id;
    if (typeof topId === 'string') gatewayIds.add(topId);
    const labId = modelLabId(model.name);
    if (labId) gatewayIds.add(labId);

    for (const gatewayId of gatewayIds) {
      if (!map[gatewayId]) map[gatewayId] = new Set();
      map[gatewayId].add(model.name);
    }
  }

  providerModelNames.value = Object.fromEntries(
    Object.entries(map).map(([id, names]) => [id, [...names].sort()])
  );
}

function modelsForProvider(provider: ProviderRow): string[] {
  if (provider.catalog_models && provider.catalog_models.length > 0) {
    return provider.catalog_models;
  }
  if (provider.models && provider.models.length > 0) {
    return provider.models.map((model) => model.name);
  }
  return providerModelNames.value[provider.id] || [];
}

function modelRecordsForProvider(provider: ProviderRow): Model[] {
  if (provider.models && provider.models.length > 0) {
    return provider.models;
  }
  const names = new Set(modelsForProvider(provider));
  return allModels.value.filter(
    (model) => model.provider_id === provider.id || names.has(model.name)
  );
}

type OrderedModelEntry =
  | { key: string; name: string; notInDb: true }
  | { key: string; name: string; notInDb: false; model: Model };

function buildOrderedModels(provider: ProviderRow): OrderedModelEntry[] {
  const records = modelRecordsForProvider(provider);
  const byName = new Map(records.map((m) => [m.name, m]));
  const byId = new Map(records.map((m) => [m.id, m]));
  return modelsForProvider(provider).map((name) => {
    const match = byName.get(name) ?? byId.get(name);
    if (match) {
      return { key: match.id, name: match.name, notInDb: false as const, model: match };
    }
    return { key: `name-${name}`, name, notInDb: true as const };
  });
}

async function toggleModelEnabled(model: Model) {
  const next = !model.enabled;
  togglingModelId.value = model.id;
  try {
    await api.models.update(model.id, { enabled: next });
    allModels.value = allModels.value.map((m) => (m.id === model.id ? { ...m, enabled: next } : m));
    const statusText = next ? i18n.t('common.enabled') : i18n.t('common.disabled');
    toast.success(
      i18n
        .t('providers.toggle_model_success')
        .replace('{name}', model.display_name || model.name)
        .replace('{status}', statusText)
    );
    dataRevision.touchModels();
  } catch (e) {
    toast.error(
      (e instanceof Error ? e.message : '') ||
        i18n.t('providers.toggle_model_failed').replace('{name}', model.display_name || model.name)
    );
  } finally {
    togglingModelId.value = null;
  }
}

async function enableAllModels(provider: ProviderRow) {
  enablingAllFor.value = provider.id;
  try {
    const result = await api.providers.setModelsEnabled(provider.id, true);
    if (result.updated === 0) {
      toast(i18n.t('providers.enable_all_models_none'));
      return;
    }
    const names = new Set(result.model_names);
    allModels.value = allModels.value.map((model) =>
      names.has(model.name) ? { ...model, enabled: true } : model
    );
    toast.success(
      i18n.t('providers.enable_all_models_success').replace('{count}', String(result.updated))
    );
    dataRevision.touchModels();
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('providers.enable_all_models_failed'));
  } finally {
    enablingAllFor.value = null;
  }
}

async function disableAllModels(provider: ProviderRow) {
  disablingAllFor.value = provider.id;
  try {
    const result = await api.providers.setModelsEnabled(provider.id, false);
    if (result.updated === 0) {
      toast(i18n.t('providers.disable_all_models_none'));
      return;
    }
    const names = new Set(result.model_names);
    allModels.value = allModels.value.map((model) =>
      names.has(model.name) ? { ...model, enabled: false } : model
    );
    toast.success(
      i18n.t('providers.disable_all_models_success').replace('{count}', String(result.updated))
    );
    dataRevision.touchModels();
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('providers.disable_all_models_failed'));
  } finally {
    disablingAllFor.value = null;
  }
}

async function loadData() {
  loading.value = true;
  try {
    const [rawProviders, rawModels] = await Promise.all([api.providers.list(), api.models.list()]);
    providers.value = rawProviders;
    allModels.value = rawModels;
    rebuildProviderModelNames(rawModels);
    enabledDrafts.value = Object.fromEntries(rawProviders.map((p) => [p.id, p.enabled]));
    keyListDrafts.value = Object.fromEntries(
      rawProviders.map((p) => [p.id, p.api_keys ? p.api_keys.map((k) => ({ ...k })) : []])
    );
    endpointDrafts.value = Object.fromEntries(
      rawProviders.map((p) => [p.id, p.endpoints ? p.endpoints.map((e) => ({ ...e })) : []])
    );
    if (expandedProviderId.value && !rawProviders.some((p) => p.id === expandedProviderId.value)) {
      expandedProviderId.value = null;
    }
  } catch (e) {
    providers.value = [];
    allModels.value = [];
    providerModelNames.value = {};
    toast.error(e instanceof Error ? e.message : i18n.t('providers.load_failed'));
  } finally {
    loading.value = false;
  }
}

function toggleExpanded(providerId: string) {
  expandedProviderId.value = expandedProviderId.value === providerId ? null : providerId;
}

function endpointProtocols(providerId: string): string[] {
  const eps = endpointDrafts.value[providerId] || [];
  return [...new Set(eps.map((ep) => ep.protocol))].sort();
}

function keyCount(providerId: string): number {
  return (keyListDrafts.value[providerId] || []).filter((k) => k.key.trim().length > 0).length;
}

function isKeyRateLimited(keyConfig: ApiKeyConfig): boolean {
  if (!keyConfig.quota_reset_at) return false;
  const resetAt = Date.parse(keyConfig.quota_reset_at);
  return Number.isFinite(resetAt) && resetAt > Date.now();
}

function formatQuotaReset(keyConfig: ApiKeyConfig): string | null {
  if (!isKeyRateLimited(keyConfig) || !keyConfig.quota_reset_at) return null;
  return new Date(keyConfig.quota_reset_at).toLocaleString();
}

function formatEnv(env: string[] | null | undefined) {
  return env && env.length > 0 ? env : [];
}

function addKey(providerId: string) {
  if (!keyListDrafts.value[providerId]) keyListDrafts.value[providerId] = [];
  keyListDrafts.value[providerId].push({ key: '', enabled: true });
}

async function removeKey(provider: ProviderRow, index: number) {
  if (keyListDrafts.value[provider.id]) {
    keyListDrafts.value[provider.id].splice(index, 1);
    await autoSaveKeys(provider);
  }
}

async function toggleStatus(provider: ProviderRow) {
  const currentEnabled = enabledDrafts.value[provider.id];
  const newEnabled = !currentEnabled;

  const draftKeys = keyListDrafts.value[provider.id] || [];
  const hasEnabledKey = draftKeys.some((k) => k.enabled && k.key.trim().length > 0);

  if (newEnabled && !hasEnabledKey) {
    toast.error(i18n.t('providers.enable_requires_key'));
    return;
  }

  enabledDrafts.value[provider.id] = newEnabled;
  try {
    await api.providers.update(provider.id, { enabled: newEnabled });
    toast.success(i18n.t('providers.status_updated').replace('{name}', provider.name));
    dataRevision.touchProviders();
    await loadData();
  } catch (e) {
    enabledDrafts.value[provider.id] = currentEnabled;
    toast.error(e instanceof Error ? e.message : i18n.t('providers.status_update_failed'));
  }
}

async function autoSaveKeys(provider: ProviderRow) {
  const draftKeys = keyListDrafts.value[provider.id] || [];
  const enabled = enabledDrafts.value[provider.id] ?? false;
  const keysToSave = draftKeys.filter((k) => k.key.trim().length > 0);
  const hasEnabledKey = keysToSave.some((k) => k.enabled);

  if (enabled && !hasEnabledKey) {
    toast.error(i18n.t('providers.enabled_requires_key'));
    enabledDrafts.value[provider.id] = false;
    try {
      await api.providers.update(provider.id, { api_keys: keysToSave, enabled: false });
      dataRevision.touchProviders();
      await loadData();
    } catch (e) {
      toast.error(e instanceof Error ? e.message : i18n.t('providers.status_update_failed'));
    }
    return;
  }

  try {
    await api.providers.update(provider.id, { api_keys: keysToSave });
    toast.success(i18n.t('providers.keys_saved').replace('{name}', provider.name));
    dataRevision.touchProviders();
    await loadData();
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('providers.keys_save_failed'));
  }
}

function addEndpoint(providerId: string) {
  if (!endpointDrafts.value[providerId]) endpointDrafts.value[providerId] = [];
  endpointDrafts.value[providerId].push({
    id: crypto.randomUUID(),
    protocol: 'openai-compatible',
    url: '',
    label: null,
    priority: 50,
    enabled: true,
  });
}

async function removeEndpoint(provider: ProviderRow, index: number) {
  if (endpointDrafts.value[provider.id]) {
    endpointDrafts.value[provider.id].splice(index, 1);
    await autoSaveEndpoints(provider);
  }
}

async function autoSaveEndpoints(provider: ProviderRow) {
  const endpoints = endpointDrafts.value[provider.id] || [];

  for (const ep of endpoints) {
    if (ep.url.trim() && !ep.url.startsWith('http://') && !ep.url.startsWith('https://')) {
      toast.error(i18n.t('providers.endpoint_invalid_url'));
      return;
    }
  }

  try {
    await api.providers.update(provider.id, { endpoints });
    toast.success(i18n.t('providers.endpoints_saved').replace('{name}', provider.name));
    dataRevision.touchProviders();
    await loadData();
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('providers.endpoints_save_failed'));
  }
}

function blurOnEnter(event: KeyboardEvent) {
  if (event.key === 'Enter') (event.target as HTMLInputElement).blur();
}
</script>

<template>
  <PageHeader :title="i18n.t('providers.title')" :description="i18n.t('providers.subtitle')" />

  <div v-if="loading" class="skeleton" style="height: 260px; border-radius: var(--radius-lg)"></div>
  <template v-else>
    <section class="provider-toolbar">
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
            :placeholder="i18n.t('providers.search_placeholder')"
            v-model="searchQuery"
          />
        </div>
      </div>
      <div class="toolbar-col">
        <div class="filter-segment" role="group" :aria-label="i18n.t('providers.filter_key_group')">
          <button
            type="button"
            class="segment-btn"
            :class="{ active: keyFilter === 'all' }"
            @click="keyFilter = 'all'"
          >
            {{ i18n.t('providers.filter_all_keys') }}
          </button>
          <button
            type="button"
            class="segment-btn"
            :class="{ active: keyFilter === 'configured' }"
            @click="keyFilter = 'configured'"
          >
            {{ i18n.t('providers.filter_has_key') }}
          </button>
          <button
            type="button"
            class="segment-btn"
            :class="{ active: keyFilter === 'missing' }"
            @click="keyFilter = 'missing'"
          >
            {{ i18n.t('providers.filter_no_key') }}
          </button>
        </div>
      </div>
      <div class="toolbar-col">
        <div
          class="filter-segment"
          role="group"
          :aria-label="i18n.t('providers.filter_status_group')"
        >
          <button
            type="button"
            class="segment-btn"
            :class="{ active: statusFilter === 'all' }"
            @click="statusFilter = 'all'"
          >
            {{ i18n.t('providers.filter_all_status') }}
          </button>
          <button
            type="button"
            class="segment-btn"
            :class="{ active: statusFilter === 'enabled' }"
            @click="statusFilter = 'enabled'"
          >
            {{ i18n.t('providers.filter_enabled') }}
          </button>
          <button
            type="button"
            class="segment-btn"
            :class="{ active: statusFilter === 'disabled' }"
            @click="statusFilter = 'disabled'"
          >
            {{ i18n.t('providers.filter_disabled') }}
          </button>
        </div>
      </div>
    </section>

    <section class="provider-table-wrap">
      <div class="provider-table">
        <div
          v-for="provider in rows"
          :key="provider.id"
          class="provider-block"
          :class="{ expanded: expandedProviderId === provider.id }"
        >
          <button
            type="button"
            class="provider-card-button"
            @click="toggleExpanded(provider.id)"
            :aria-expanded="expandedProviderId === provider.id"
          >
            <div class="provider-card-header">
              <div class="provider-card-logo">
                <CatalogLogo :id="provider.id" kind="provider" :size="26" :alt="provider.name" />
              </div>
              <div class="provider-card-title-group">
                <strong class="provider-card-name">{{ provider.name }}</strong>
                <span class="provider-card-id mono">{{ provider.id }}</span>
              </div>
              <div class="provider-card-chevron">
                <svg
                  width="14"
                  height="14"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="2.5"
                  :style="{
                    transform: `rotate(${expandedProviderId === provider.id ? 180 : 0}deg)`,
                    transition: 'transform 0.2s',
                  }"
                >
                  <polyline points="6 9 12 15 18 9" />
                </svg>
              </div>
            </div>

            <div class="provider-card-badges">
              <span class="badge-indicator">
                <span class="badge-label">{{ i18n.t('providers.col_models') }}</span>
                <span class="badge-val">{{ provider.model_count ?? 0 }}</span>
              </span>
              <span class="badge-indicator">
                <span class="badge-label">{{ i18n.t('providers.col_keys') }}</span>
                <span class="badge-val">{{ keyCount(provider.id) }}</span>
              </span>

              <div v-if="endpointProtocols(provider.id).length > 0" class="badge-protocols">
                <span
                  v-for="protocol in endpointProtocols(provider.id)"
                  :key="protocol"
                  class="badge-proto mono"
                  >{{ protocol }}</span
                >
              </div>

              <span class="badge-status" :class="{ enabled: enabledDrafts[provider.id] }">
                <span class="status-dot"></span>
                {{
                  enabledDrafts[provider.id] ? i18n.t('common.enabled') : i18n.t('common.disabled')
                }}
              </span>
            </div>
          </button>

          <div v-if="expandedProviderId === provider.id" class="detail-panel">
            <div class="detail-meta">
              <div class="detail-field">
                <span class="detail-label">{{ i18n.t('providers.detail_api') }}</span>
                <span v-if="provider.api" class="detail-value mono">{{ provider.api }}</span>
                <span v-else class="detail-value muted">—</span>
              </div>
              <div class="detail-field">
                <span class="detail-label">{{ i18n.t('providers.detail_doc') }}</span>
                <a
                  v-if="provider.doc"
                  :href="provider.doc"
                  target="_blank"
                  rel="noopener noreferrer"
                  class="detail-link"
                  >{{ provider.doc }}</a
                >
                <span v-else class="detail-value muted">—</span>
              </div>
              <div class="detail-field">
                <span class="detail-label">{{ i18n.t('providers.detail_env') }}</span>
                <div class="env-list">
                  <template v-if="formatEnv(provider.env).length > 0">
                    <span
                      v-for="env in formatEnv(provider.env)"
                      :key="env"
                      class="badge badge-secondary mono"
                      >{{ env }}</span
                    >
                  </template>
                  <span v-else class="muted">—</span>
                </div>
              </div>
            </div>

            <section class="detail-section">
              <div class="detail-section-head">
                <h4>{{ i18n.t('providers.detail_models') }}</h4>
                <span class="muted text-xs">{{
                  i18n
                    .t('providers.models_total')
                    .replace('{count}', String(provider.model_count ?? 0))
                }}</span>
              </div>
              <div v-if="modelsForProvider(provider).length > 0">
                <div class="model-detail-grid">
                  <template v-for="entry in buildOrderedModels(provider)" :key="entry.key">
                    <div v-if="entry.notInDb" class="model-list-row not-in-db">
                      <div class="model-list-name mono muted">
                        {{ entry.name }}
                        <span class="model-list-hint"
                          >— {{ i18n.t('providers.models_not_in_db') }}</span
                        >
                      </div>
                    </div>
                    <div v-else class="model-list-row" :class="{ enabled: entry.model?.enabled }">
                      <div class="model-list-name mono">
                        <template
                          v-if="
                            entry.model?.display_name &&
                            entry.model.display_name !== entry.model.name
                          "
                        >
                          <strong>{{ entry.model.display_name }}</strong>
                          <span class="muted">· {{ entry.model.name }}</span>
                        </template>
                        <template v-else>{{ entry.model?.name }}</template>
                        <span
                          v-if="entry.model?.upstream_protocol || entry.model?.protocol"
                          class="badge-proto mono proto-inline"
                          >{{ entry.model.upstream_protocol || entry.model.protocol }}</span
                        >
                      </div>
                      <label
                        class="toggle model-enable-toggle"
                        :title="
                          entry.model?.enabled
                            ? i18n.t('common.enabled')
                            : i18n.t('common.disabled')
                        "
                        :aria-busy="togglingModelId === entry.model?.id"
                      >
                        <input
                          type="checkbox"
                          :checked="entry.model?.enabled"
                          :disabled="togglingModelId === entry.model?.id"
                          @change="entry.model && toggleModelEnabled(entry.model)"
                        />
                        <span class="toggle-slider"></span>
                      </label>
                    </div>
                  </template>
                  <div
                    v-if="modelRecordsForProvider(provider).length > 0"
                    class="model-list-footer-note muted text-xs"
                  >
                    {{
                      i18n
                        .t('providers.models_loaded_count')
                        .replace('{count}', String(modelRecordsForProvider(provider).length))
                    }}
                  </div>
                </div>
                <div class="model-actions">
                  <button
                    type="button"
                    class="btn btn-xs btn-accent"
                    :disabled="enablingAllFor === provider.id || disablingAllFor === provider.id"
                    @click="enableAllModels(provider)"
                  >
                    {{
                      enablingAllFor === provider.id
                        ? i18n.t('common.loading')
                        : i18n.t('providers.enable_all_models')
                    }}
                  </button>
                  <button
                    type="button"
                    class="btn btn-xs btn-neutral"
                    :disabled="enablingAllFor === provider.id || disablingAllFor === provider.id"
                    @click="disableAllModels(provider)"
                  >
                    {{
                      disablingAllFor === provider.id
                        ? i18n.t('common.loading')
                        : i18n.t('providers.disable_all_models')
                    }}
                  </button>
                </div>
              </div>
              <div v-else class="detail-empty">{{ i18n.t('providers.no_models') }}</div>
            </section>

            <section class="detail-section">
              <div class="detail-section-head">
                <h4>{{ i18n.t('providers.detail_endpoints') }}</h4>
                <button
                  type="button"
                  class="btn btn-xs btn-accent"
                  @click="addEndpoint(provider.id)"
                >
                  + {{ i18n.t('providers.add_endpoint') }}
                </button>
              </div>
              <div v-if="(endpointDrafts[provider.id] || []).length === 0" class="detail-empty">
                {{ i18n.t('providers.endpoint_no_endpoints') }}
              </div>
              <div v-else class="endpoint-list">
                <div
                  v-for="(ep, index) in endpointDrafts[provider.id] || []"
                  :key="ep.id"
                  class="endpoint-row"
                >
                  <select
                    class="select ep-protocol-select"
                    v-model="ep.protocol"
                    @change="autoSaveEndpoints(provider)"
                  >
                    <option value="openai-compatible">openai-compatible</option>
                    <option value="anthropic-messages">anthropic-messages</option>
                    <option value="openai-responses">openai-responses</option>
                  </select>
                  <input
                    class="input ep-url-input"
                    type="text"
                    placeholder="https://api.example.com/v1"
                    v-model="ep.url"
                    @blur="autoSaveEndpoints(provider)"
                    @keydown="blurOnEnter"
                  />
                  <input
                    class="input ep-label-input"
                    type="text"
                    :placeholder="i18n.t('providers.endpoint_label')"
                    v-model="ep.label"
                    @blur="autoSaveEndpoints(provider)"
                  />
                  <label
                    class="toggle ep-enabled-toggle"
                    :title="ep.enabled ? i18n.t('common.enabled') : i18n.t('common.disabled')"
                  >
                    <input
                      type="checkbox"
                      v-model="ep.enabled"
                      @change="autoSaveEndpoints(provider)"
                    />
                    <span class="toggle-slider"></span>
                  </label>
                  <button
                    type="button"
                    class="btn-icon-delete"
                    @click="removeEndpoint(provider, index)"
                    :title="i18n.t('providers.endpoint_delete')"
                    :aria-label="i18n.t('providers.endpoint_delete')"
                  >
                    <svg
                      width="12"
                      height="12"
                      viewBox="0 0 24 24"
                      fill="none"
                      stroke="currentColor"
                      stroke-width="2"
                      aria-hidden="true"
                    >
                      <path
                        d="M3 6h18M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6m3 0V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"
                      />
                    </svg>
                    <span class="btn-icon-text">{{ i18n.t('providers.endpoint_delete') }}</span>
                  </button>
                </div>
              </div>
            </section>

            <section class="detail-section">
              <div class="detail-section-head">
                <h4>{{ i18n.t('providers.detail_keys') }}</h4>
                <button type="button" class="btn btn-xs btn-neutral" @click="addKey(provider.id)">
                  + {{ i18n.t('providers.add_key') }}
                </button>
              </div>
              <p class="billing-tip">{{ i18n.t('providers.billing_providers_tip') }}</p>
              <div class="keys-container">
                <div
                  v-for="(keyConfig, index) in keyListDrafts[provider.id] || []"
                  :key="index"
                  class="key-row"
                >
                  <input
                    class="input mono key-input-field"
                    type="password"
                    :placeholder="i18n.t('providers.placeholder_key')"
                    v-model="keyConfig.key"
                    @blur="autoSaveKeys(provider)"
                    @keydown="blurOnEnter"
                  />
                  <label
                    class="toggle key-toggle"
                    :title="
                      keyConfig.enabled ? i18n.t('common.enabled') : i18n.t('common.disabled')
                    "
                  >
                    <input
                      type="checkbox"
                      v-model="keyConfig.enabled"
                      @change="autoSaveKeys(provider)"
                    />
                    <span class="toggle-slider"></span>
                  </label>
                  <span
                    v-if="isKeyRateLimited(keyConfig)"
                    class="quota-badge"
                    :title="formatQuotaReset(keyConfig) || ''"
                  >
                    {{ i18n.t('providers.key_quota_limited') }}
                  </span>
                  <button
                    type="button"
                    class="btn-icon-delete"
                    @click="removeKey(provider, index)"
                    :title="i18n.t('providers.delete_key')"
                    :aria-label="i18n.t('providers.delete_key')"
                  >
                    <svg
                      width="12"
                      height="12"
                      viewBox="0 0 24 24"
                      fill="none"
                      stroke="currentColor"
                      stroke-width="2"
                      aria-hidden="true"
                    >
                      <path
                        d="M3 6h18M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6m3 0V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"
                      />
                    </svg>
                    <span class="btn-icon-text">{{ i18n.t('providers.delete_key') }}</span>
                  </button>
                </div>
              </div>
            </section>

            <section class="detail-section detail-status-section">
              <div class="detail-section-head">
                <h4>{{ i18n.t('providers.detail_status') }}</h4>
              </div>
              <div class="status-row">
                <label class="toggle">
                  <input
                    type="checkbox"
                    :checked="enabledDrafts[provider.id]"
                    @click.prevent="toggleStatus(provider)"
                  />
                  <span class="toggle-slider"></span>
                </label>
                <span class="status-badge" :class="{ enabled: enabledDrafts[provider.id] }">
                  {{
                    enabledDrafts[provider.id]
                      ? i18n.t('common.enabled')
                      : i18n.t('common.disabled')
                  }}
                </span>
              </div>
            </section>
          </div>
        </div>
      </div>

      <div v-if="rows.length === 0" class="empty-row">{{ i18n.t('providers.empty') }}</div>
    </section>
  </template>
</template>

<style scoped src="../styles/providers.css"></style>
