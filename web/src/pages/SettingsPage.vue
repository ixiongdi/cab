<script setup vapor lang="ts">
import { onMounted, ref } from 'vue';
import { api } from '../lib/api';
import type {
  Settings,
  UpdateSettings,
  CatalogSourceStatus,
  CheckUpdateResponse,
} from '../lib/types';
import PageHeader from '../components/PageHeader.vue';
import { toast } from '../lib/toast';
import { i18n } from '../lib/i18n';
import { gatewayHealth } from '../lib/gateway-health';
import { themeManager } from '../lib/theme';

const appVersion = __APP_VERSION__;

const settings = ref<Settings | null>(null);
const loading = ref(true);
const saving = ref(false);
const catalogSources = ref<CatalogSourceStatus[]>([]);
const catalogSyncing = ref(false);

const formPort = ref(3125);
const formRetention = ref(30);
const formKey = ref('');
const formArtificialAnalysisKey = ref('');
const formCacheAffinity = ref(true);
const formCacheShaping = ref(true);
const showKey = ref(false);
const showArtificialAnalysisKey = ref(false);

const updateChecking = ref(false);
const updateInstalling = ref(false);
const updateInfo = ref<CheckUpdateResponse | null>(null);
const updateChecked = ref(false);

function formatSyncedAt(value: string | null | undefined) {
  if (!value) return i18n.t('settings.catalog_not_cached');
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return value;
  return date.toLocaleString();
}

function catalogRecordSummary(source: CatalogSourceStatus) {
  const parts: string[] = [];
  if (source.providers != null) parts.push(`${source.providers} gateways`);
  if (source.models != null) parts.push(`${source.models} models`);
  return parts.length > 0 ? parts.join(' · ') : i18n.t('settings.catalog_not_cached');
}

async function loadCatalogStatus() {
  try {
    const res = await api.settings.getCatalogStatus();
    catalogSources.value = res.sources;
  } catch {
    catalogSources.value = [];
  }
}

async function handleCheckUpdate() {
  updateChecking.value = true;
  try {
    updateInfo.value = await api.update.check();
    updateChecked.value = true;
    if (!updateInfo.value.available) {
      toast.success(i18n.t('settings.update_not_available'));
    } else {
      toast.success(
        i18n.t('settings.update_available').replace('{version}', updateInfo.value.latest_version)
      );
    }
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('common.error'));
  } finally {
    updateChecking.value = false;
  }
}

async function handleInstallUpdate() {
  updateInstalling.value = true;
  try {
    const res = await api.update.install();
    if (res.success) toast.success(i18n.t('settings.update_success'));
    else toast.error(res.message);
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('common.error'));
  } finally {
    updateInstalling.value = false;
  }
}

onMounted(async () => {
  loading.value = true;
  try {
    settings.value = await api.settings.get();
    formPort.value = settings.value.gateway_port;
    formRetention.value = settings.value.log_retention_days;
    formKey.value = settings.value.gateway_key || '';
    formArtificialAnalysisKey.value = settings.value.artificial_analysis_api_key || '';
    formCacheAffinity.value = settings.value.cache_affinity_enabled ?? true;
    formCacheShaping.value = settings.value.cache_request_shaping_enabled ?? true;
  } catch {
    settings.value = {
      gateway_port: 3125,
      log_retention_days: 30,
      gateway_key: '',
      cache_affinity_enabled: true,
      cache_request_shaping_enabled: true,
      artificial_analysis_api_key: '',
    };
    formPort.value = 3125;
    formRetention.value = 30;
    formKey.value = '';
    formArtificialAnalysisKey.value = '';
    formCacheAffinity.value = true;
    formCacheShaping.value = true;
  } finally {
    loading.value = false;
  }

  await loadCatalogStatus();

  try {
    updateInfo.value = await api.update.check();
    updateChecked.value = true;
  } catch {
    // Silent check fail
  }
});

async function handleSave(showSyncToast = false) {
  saving.value = true;
  try {
    const data: UpdateSettings = {
      gateway_port: formPort.value,
      log_retention_days: formRetention.value,
      gateway_key: formKey.value,
      cache_affinity_enabled: formCacheAffinity.value,
      cache_request_shaping_enabled: formCacheShaping.value,
      artificial_analysis_api_key: formArtificialAnalysisKey.value.trim() || null,
    };
    settings.value = await api.settings.update(data);
    if (showSyncToast) toast.success(i18n.t('settings.sync_success'));
    else toast.success(i18n.t('common.success'));
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('common.error'));
  } finally {
    saving.value = false;
  }
}

async function handleCopy() {
  if (!formKey.value) {
    toast.warning(i18n.t('settings.key_empty'));
    return;
  }
  try {
    await navigator.clipboard.writeText(formKey.value);
    toast.success(i18n.t('settings.key_copied'));
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('common.error'));
  }
}

function handleRefreshKey() {
  formKey.value = 'cab-token-' + crypto.randomUUID();
  toast(i18n.t('settings.key_refreshed'));
}

function handleSync() {
  handleSave(true);
}

async function handleCatalogSync() {
  catalogSyncing.value = true;
  try {
    const aaKeyChanged =
      (settings.value?.artificial_analysis_api_key || '') !==
      formArtificialAnalysisKey.value.trim();
    if (aaKeyChanged) await handleSave(false);

    const res = await api.settings.syncCatalog();
    catalogSources.value = res.sources;
    const benchmarks =
      res.sources.find((source) => source.id === 'artificial-analysis')?.models ?? 0;
    toast.success(
      i18n
        .t('settings.catalog_update_success')
        .replace('{providers}', String(res.providers))
        .replace('{models}', String(res.applied_models))
        .replace('{benchmarks}', String(benchmarks))
    );
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('common.error'));
  } finally {
    catalogSyncing.value = false;
  }
}

const statusColors: Record<string, string> = {
  running: 'var(--success)',
  stopped: 'var(--text-muted)',
  error: 'var(--error)',
  checking: 'var(--text-muted)',
};

const statusDotClass: Record<string, string> = {
  running: 'dot-active',
  stopped: 'dot-inactive',
  error: 'dot-error',
  checking: 'dot-inactive',
};
</script>

<template>
  <PageHeader :title="i18n.t('settings.title')" :description="i18n.t('settings.subtitle')" />

  <div v-if="loading" class="settings-layout skeleton-loading">
    <div class="skeleton" style="height: 400px; border-radius: var(--radius-lg)"></div>
    <div class="skeleton" style="height: 500px; border-radius: var(--radius-lg)"></div>
  </div>
  <div v-else class="settings-layout">
    <aside class="settings-sidebar">
      <div class="sidebar-widget profile-widget">
        <div class="widget-avatar-shell">
          <div class="widget-avatar">CAB</div>
        </div>
        <div class="widget-meta">
          <h4>{{ i18n.t('settings.about') }}</h4>
          <span class="widget-version">{{ i18n.t('settings.version') }} {{ appVersion }}</span>
        </div>

        <div class="widget-status-list">
          <div class="widget-status-item">
            <span class="widget-status-label">{{ i18n.t('common.status') }}</span>
            <span class="widget-status-value">
              <span class="pulse-dot" :class="statusDotClass[gatewayHealth.status]"></span>
              <span
                :style="{
                  color: statusColors[gatewayHealth.status],
                  textTransform: 'capitalize',
                  fontWeight: 600,
                }"
              >
                {{ i18n.t(`settings.${gatewayHealth.status}`) }}
              </span>
            </span>
          </div>
          <div class="widget-status-item">
            <span class="widget-status-label">{{ i18n.t('settings.api_base') }}</span>
            <span class="widget-status-value mono text-xs select-all"
              >http://localhost:{{ settings?.gateway_port ?? formPort }}</span
            >
          </div>
          <div class="widget-status-item">
            <span class="widget-status-label">{{ i18n.t('settings.backend') }}</span>
            <span class="widget-status-value">{{ i18n.t('settings.runtime_stack') }}</span>
          </div>
        </div>

        <div class="widget-actions">
          <button
            type="button"
            class="btn btn-secondary btn-sm btn-full"
            @click="handleCheckUpdate"
            :disabled="updateChecking || updateInstalling"
          >
            <template v-if="updateChecking">
              <svg
                class="spin"
                width="12"
                height="12"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2.5"
              >
                <path d="M21 12a9 9 0 0 0-9-9 9.75 9.75 0 0 0-6.74 2.74L3 8" />
                <path d="M3 3v5h5" />
              </svg>
              &nbsp;{{ i18n.t('settings.checking_update') }}
            </template>
            <template v-else>{{ i18n.t('settings.check_update') }}</template>
          </button>
        </div>
      </div>

      <div class="sidebar-widget sync-widget">
        <div class="widget-header">
          <h5>{{ i18n.t('settings.catalog_title') }}</h5>
          <button
            type="button"
            class="btn-sync-icon"
            @click="handleCatalogSync"
            :disabled="catalogSyncing || saving"
            :title="i18n.t('settings.catalog_update_btn')"
          >
            <svg
              :class="{ spin: catalogSyncing }"
              width="13"
              height="13"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="2.5"
            >
              <path d="M21 12a9 9 0 0 0-9-9 9.75 9.75 0 0 0-6.74 2.74L3 8" />
              <path d="M3 3v5h5" />
              <path d="M3 12a9 9 0 0 0 9 9 9.75 9.75 0 0 0 6.74-2.74L21 16" />
              <path d="M16 16h5v5" />
            </svg>
          </button>
        </div>

        <div class="catalog-mini-list">
          <div v-for="source in catalogSources" :key="source.id" class="catalog-mini-item">
            <div class="catalog-mini-meta">
              <span class="source-name">{{ source.name }}</span>
              <span class="source-records">{{ catalogRecordSummary(source) }}</span>
            </div>
            <span class="source-time">{{ formatSyncedAt(source.synced_at) }}</span>
          </div>
          <div v-if="catalogSources.length === 0" class="catalog-mini-empty">
            {{ i18n.t('settings.catalog_not_cached') }}
          </div>
        </div>
      </div>
    </aside>

    <main class="settings-main">
      <section class="settings-panel">
        <div class="panel-header">
          <h3>{{ i18n.t('settings.auth_panel_title') }}</h3>
          <p>{{ i18n.t('settings.auth_panel_desc') }}</p>
        </div>

        <form @submit.prevent="handleSave()">
          <div class="panel-body">
            <div class="option-row">
              <div class="option-info">
                <label for="s-port" class="option-title">{{ i18n.t('settings.port') }}</label>
                <span class="option-desc">{{ i18n.t('settings.port_desc') }}</span>
              </div>
              <div class="option-control">
                <input
                  class="input mono port-input"
                  id="s-port"
                  type="number"
                  v-model.number="formPort"
                  min="1024"
                  max="65535"
                />
              </div>
            </div>

            <div class="option-row">
              <div class="option-info">
                <label for="s-retention" class="option-title">{{
                  i18n.t('settings.retention')
                }}</label>
                <span class="option-desc">{{ i18n.t('settings.retention_desc') }}</span>
              </div>
              <div class="option-control">
                <input
                  class="input mono retention-input"
                  id="s-retention"
                  type="number"
                  v-model.number="formRetention"
                  min="1"
                  max="365"
                />
              </div>
            </div>

            <div class="option-row option-row--vertical">
              <div class="option-info">
                <label for="s-key" class="option-title">{{ i18n.t('settings.gateway_key') }}</label>
                <span class="option-desc">{{ i18n.t('settings.gateway_key_tip') }}</span>
              </div>
              <div class="option-control-group">
                <div class="key-field-wrapper">
                  <input
                    class="input mono key-field"
                    id="s-key"
                    :type="showKey ? 'text' : 'password'"
                    v-model="formKey"
                    :placeholder="i18n.t('settings.gateway_key_placeholder')"
                  />
                  <div class="key-action-buttons">
                    <button
                      type="button"
                      class="icon-action-btn"
                      @click="showKey = !showKey"
                      :title="showKey ? i18n.t('settings.hide') : i18n.t('settings.show')"
                    >
                      <svg
                        v-if="showKey"
                        width="14"
                        height="14"
                        viewBox="0 0 24 24"
                        fill="none"
                        stroke="currentColor"
                        stroke-width="2"
                      >
                        <path d="M9.88 9.88a3 3 0 1 0 4.24 4.24" />
                        <path
                          d="M10.73 5.08A10.43 10.43 0 0 1 12 5c7 0 10 7 10 7a13.16 13.16 0 0 1-1.67 2.68"
                        />
                        <path
                          d="M6.61 6.61A13.52 13.52 0 0 0 2 12s3 7 10 7a9.74 9.74 0 0 0 5.39-1.61"
                        />
                        <line x1="2" y1="2" x2="22" y2="22" />
                      </svg>
                      <svg
                        v-else
                        width="14"
                        height="14"
                        viewBox="0 0 24 24"
                        fill="none"
                        stroke="currentColor"
                        stroke-width="2"
                      >
                        <path d="M2 12s3-7 10-7 10 7 10 7-3 7-10 7-10-7-10-7Z" />
                        <circle cx="12" cy="12" r="3" />
                      </svg>
                    </button>
                    <button
                      type="button"
                      class="icon-action-btn"
                      @click="handleCopy"
                      :title="i18n.t('settings.copy_key')"
                    >
                      <svg
                        width="14"
                        height="14"
                        viewBox="0 0 24 24"
                        fill="none"
                        stroke="currentColor"
                        stroke-width="2"
                      >
                        <rect width="14" height="14" x="8" y="8" rx="2" ry="2" />
                        <path d="M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2" />
                      </svg>
                    </button>
                    <button
                      type="button"
                      class="icon-action-btn"
                      @click="handleRefreshKey"
                      :title="i18n.t('settings.refresh_key')"
                    >
                      <svg
                        width="14"
                        height="14"
                        viewBox="0 0 24 24"
                        fill="none"
                        stroke="currentColor"
                        stroke-width="2"
                      >
                        <path d="M3 12a9 9 0 0 1 9-9 9.75 9.75 0 0 1 6.74 2.74L21 8" />
                        <path d="M16 3h5v5" />
                        <path d="M21 12a9 9 0 0 1-9 9 9.75 9.75 0 0 1-6.74-2.74L3 16" />
                        <path d="M8 21H3v-5" />
                      </svg>
                    </button>
                    <button
                      type="button"
                      class="icon-action-btn"
                      @click="handleSync"
                      :title="i18n.t('settings.sync_key')"
                      :disabled="saving"
                    >
                      <svg
                        width="14"
                        height="14"
                        viewBox="0 0 24 24"
                        fill="none"
                        stroke="currentColor"
                        stroke-width="2"
                      >
                        <path d="M21 12a9 9 0 0 0-9-9 9.75 9.75 0 0 0-6.74 2.74L3 8" />
                        <path d="M3 3v5h5" />
                        <path d="M3 12a9 9 0 0 0 9 9 9.75 9.75 0 0 0 6.74-2.74L21 16" />
                        <path d="M16 16h5v5" />
                      </svg>
                    </button>
                  </div>
                </div>
              </div>
            </div>

            <div class="option-row option-row--vertical">
              <div class="option-info">
                <label for="s-aa-key" class="option-title">{{
                  i18n.t('settings.artificial_analysis_key')
                }}</label>
                <span class="option-desc">{{
                  i18n.t('settings.artificial_analysis_key_tip')
                }}</span>
              </div>
              <div class="option-control-group">
                <div class="key-field-wrapper">
                  <input
                    class="input mono key-field"
                    id="s-aa-key"
                    :type="showArtificialAnalysisKey ? 'text' : 'password'"
                    v-model="formArtificialAnalysisKey"
                    :placeholder="i18n.t('settings.aa_key_placeholder')"
                  />
                  <div class="key-action-buttons">
                    <button
                      type="button"
                      class="icon-action-btn"
                      @click="showArtificialAnalysisKey = !showArtificialAnalysisKey"
                      :title="
                        showArtificialAnalysisKey
                          ? i18n.t('settings.hide')
                          : i18n.t('settings.show')
                      "
                    >
                      <svg
                        v-if="showArtificialAnalysisKey"
                        width="14"
                        height="14"
                        viewBox="0 0 24 24"
                        fill="none"
                        stroke="currentColor"
                        stroke-width="2"
                      >
                        <path d="M9.88 9.88a3 3 0 1 0 4.24 4.24" />
                        <path
                          d="M10.73 5.08A10.43 10.43 0 0 1 12 5c7 0 10 7 10 7a13.16 13.16 0 0 1-1.67 2.68"
                        />
                        <path
                          d="M6.61 6.61A13.52 13.52 0 0 0 2 12s3 7 10 7a9.74 9.74 0 0 0 5.39-1.61"
                        />
                        <line x1="2" y1="2" x2="22" y2="22" />
                      </svg>
                      <svg
                        v-else
                        width="14"
                        height="14"
                        viewBox="0 0 24 24"
                        fill="none"
                        stroke="currentColor"
                        stroke-width="2"
                      >
                        <path d="M2 12s3-7 10-7 10 7 10 7-3 7-10 7-10-7-10-7Z" />
                        <circle cx="12" cy="12" r="3" />
                      </svg>
                    </button>
                  </div>
                </div>
              </div>
            </div>
          </div>

          <div class="panel-footer">
            <span class="footer-tip">💡 {{ i18n.t('settings.footer_port_restart_tip') }}</span>
            <button type="submit" class="btn btn-primary" :disabled="saving">
              {{ saving ? i18n.t('common.loading') : i18n.t('common.save') }}
            </button>
          </div>
        </form>
      </section>

      <section class="settings-panel">
        <div class="panel-header">
          <h3>{{ i18n.t('settings.perf_panel_title') }}</h3>
          <p>{{ i18n.t('settings.perf_panel_desc') }}</p>
        </div>

        <form @submit.prevent="handleSave()">
          <div class="panel-body">
            <div class="option-row">
              <div class="option-info">
                <span class="option-title">{{ i18n.t('settings.cache_affinity') }}</span>
                <span class="option-desc">{{ i18n.t('settings.cache_affinity_tip') }}</span>
              </div>
              <div class="option-control">
                <label class="toggle">
                  <input type="checkbox" v-model="formCacheAffinity" />
                  <span class="toggle-slider"></span>
                </label>
              </div>
            </div>

            <div class="option-row">
              <div class="option-info">
                <span class="option-title">{{ i18n.t('settings.cache_shaping') }}</span>
                <span class="option-desc">{{ i18n.t('settings.cache_shaping_tip') }}</span>
              </div>
              <div class="option-control">
                <label class="toggle">
                  <input type="checkbox" v-model="formCacheShaping" />
                  <span class="toggle-slider"></span>
                </label>
              </div>
            </div>

            <div class="option-row">
              <div class="option-info">
                <span class="option-title">{{ i18n.t('settings.theme_section_title') }}</span>
                <span class="option-desc">{{ i18n.t('settings.theme_section_desc') }}</span>
              </div>
              <div class="option-control">
                <div class="theme-segment">
                  <button
                    type="button"
                    class="theme-segment-btn"
                    :class="{ active: themeManager.current === 'light' }"
                    @click="themeManager.set('light')"
                  >
                    {{ i18n.t('settings.theme_light') }}
                  </button>
                  <button
                    type="button"
                    class="theme-segment-btn"
                    :class="{ active: themeManager.current === 'dark' }"
                    @click="themeManager.set('dark')"
                  >
                    {{ i18n.t('settings.theme_dark') }}
                  </button>
                  <button
                    type="button"
                    class="theme-segment-btn"
                    :class="{ active: themeManager.current === 'system' }"
                    @click="themeManager.set('system')"
                  >
                    {{ i18n.t('settings.theme_system') }}
                  </button>
                </div>
              </div>
            </div>
          </div>

          <div class="panel-footer">
            <span class="footer-tip">{{ i18n.t('settings.footer_affinity_tip') }}</span>
            <button type="submit" class="btn btn-primary" :disabled="saving">
              {{ saving ? i18n.t('common.loading') : i18n.t('common.save') }}
            </button>
          </div>
        </form>
      </section>

      <section v-if="updateInfo && updateInfo.available" class="settings-panel panel-update">
        <div class="panel-header">
          <h3 class="update-title">
            <svg
              width="18"
              height="18"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="2.5"
              class="update-icon"
            >
              <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4" />
              <polyline points="7 10 12 15 17 10" />
              <line x1="12" y1="15" x2="12" y2="3" />
            </svg>
            <span>{{
              i18n.t('settings.update_available').replace('{version}', updateInfo.latest_version)
            }}</span>
          </h3>
          <span v-if="updateInfo.published_at" class="update-date">{{
            i18n.tParams('settings.update_published_at', {
              date: new Date(updateInfo.published_at).toLocaleDateString(),
            })
          }}</span>
        </div>

        <div class="panel-body">
          <div v-if="updateInfo.release_notes" class="update-notes">
            <span class="update-notes-title">{{ i18n.t('settings.release_notes') }}</span>
            <pre class="update-notes-content">{{ updateInfo.release_notes }}</pre>
          </div>
        </div>

        <div class="panel-footer panel-footer--update">
          <span class="footer-tip text-accent">{{ i18n.t('settings.update_ready_tip') }}</span>
          <div class="update-actions">
            <button
              type="button"
              class="btn btn-primary btn-sm"
              @click="handleInstallUpdate"
              :disabled="updateInstalling"
            >
              <template v-if="updateInstalling">
                <svg
                  class="spin"
                  width="12"
                  height="12"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="2.5"
                >
                  <path d="M21 12a9 9 0 0 0-9-9 9.75 9.75 0 0 0-6.74 2.74L3 8" />
                  <path d="M3 3v5h5" />
                </svg>
                &nbsp;{{ i18n.t('settings.updating') }}
              </template>
              <template v-else>{{ i18n.t('settings.update_btn') }}</template>
            </button>
            <a
              v-if="updateInfo.download_url"
              :href="updateInfo.download_url"
              target="_blank"
              rel="noopener noreferrer"
              class="btn btn-secondary btn-sm"
            >
              {{ i18n.t('settings.update_manual_download') }}
            </a>
          </div>
        </div>
      </section>
    </main>
  </div>
</template>

<style scoped src="../styles/settings.css"></style>
