<script setup vapor lang="ts">
import { onMounted, ref } from 'vue';
import { api } from '../lib/api';
import type { Agent, Model, Provider, RoutableModel, UpdateAgent, Settings } from '../lib/types';
import PageHeader from '../components/PageHeader.vue';
import Card from '../components/Card.vue';
import { toast } from '../lib/toast';
import { i18n } from '../lib/i18n';
import { modeBadgeClass, normalizeLoadedMode } from '../lib/agents';

const agents = ref<Agent[]>([]);
const models = ref<Model[]>([]);
const providers = ref<Provider[]>([]);
const routes = ref<any[]>([]);
const settings = ref<Settings | null>(null);
const loading = ref(true);
const savingId = ref<string | null>(null);
const agentForms = ref<Record<string, { model_id: string; api_key: string; endpoint: string }>>({});
const routableModels = ref<RoutableModel[]>([]);

const CLAUDE_CMD = 'export ANTHROPIC_BASE_URL="http://localhost:3125"';
const CODEX_CMD = 'export CODEX_API_BASE="http://localhost:3125/v1"';
const OPENCODE_CMD = 'export OPENAI_BASE_URL="http://localhost:3125/v1"';
const GROK_CMD = 'curl -fsSL https://x.ai/cli/install.sh | bash';

function providerHasKey(p: Provider): boolean {
  return (
    p.id === 'provider-ollama' ||
    (p.api_key?.trim() ?? '').length > 0 ||
    p.api_keys.some((k) => k.enabled && (k.key?.trim() ?? '').length > 0)
  );
}

function countManualModels(allModels: Model[], allProviders: Provider[]): number {
  const activeProviderIds = new Set(
    allProviders.filter((p) => p.enabled && providerHasKey(p)).map((p) => p.id)
  );
  const routableNames = new Set(routableModels.value.map((m) => m.name));
  return allModels.filter(
    (m) => m.enabled && (activeProviderIds.has(m.provider_id) || routableNames.has(m.name))
  ).length;
}

function modeLabel(mode: Agent['mode']): string {
  if (mode === 'native') return i18n.t('agents.mode_native');
  if (mode === 'auto') return i18n.t('agents.mode_auto');
  return i18n.t('agents.mode_manual');
}

function modeShortLabel(mode: Agent['mode']): string {
  if (mode === 'native') return i18n.t('agents.mode_native_short');
  if (mode === 'auto') return i18n.t('agents.mode_auto_short');
  return i18n.t('agents.mode_manual_short');
}

function getRouteDisplayName(id: string | null | undefined): string {
  if (!id) return '';
  if (id === 'auto') return i18n.t('routes.strategies.auto.label');
  if (id === 'balanced') return i18n.t('routes.strategies.balanced.label');
  if (id === 'intelligent') return i18n.t('routes.strategies.intelligent.label');
  if (id === 'agentic') return i18n.t('routes.strategies.agentic.label');
  if (id === 'price') return i18n.t('routes.strategies.cheapest.label');
  if (id === 'speed') return i18n.t('routes.strategies.speed.label');
  return routes.value.find((r) => r.id === id)?.name || id;
}

onMounted(async () => {
  loading.value = true;
  try {
    const [rawAgents, rawModels, rawProviders, rawRoutes, rawSettings, rawRoutable] =
      await Promise.all([
        api.agents.list(),
        api.models.list(),
        api.providers.list(),
        api.routes.list(),
        api.settings.get().catch(() => ({ gateway_port: 3125 }) as Settings),
        api.models.listRoutable().catch(() => [] as RoutableModel[]),
      ]);
    agents.value = rawAgents.map((a) => ({
      ...a,
      mode: normalizeLoadedMode(a.mode),
    }));
    models.value = rawModels.filter((m) => m.enabled);
    providers.value = rawProviders;
    routes.value = rawRoutes;
    settings.value = rawSettings;
    routableModels.value = rawRoutable;

    const initialForms: Record<string, { model_id: string; api_key: string; endpoint: string }> =
      {};
    for (const a of rawAgents) {
      const normalizedMode = normalizeLoadedMode(a.mode);
      initialForms[a.id] = {
        model_id: normalizedMode === 'manual' ? '' : a.model_id || 'auto',
        api_key: a.api_key || '',
        endpoint: a.endpoint || '',
      };
    }
    agentForms.value = initialForms;
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('common.error'));
  } finally {
    loading.value = false;
  }
});

async function handleModeChange(agent: Agent, mode: Agent['mode']) {
  if (agent.mode === mode) return;
  savingId.value = agent.id;
  try {
    const updates: UpdateAgent = { mode };
    if (mode === 'manual') {
      updates.model_id = null;
    } else if (mode === 'auto' && !agentForms.value[agent.id]?.model_id) {
      updates.model_id = 'auto';
      agentForms.value[agent.id] = { ...agentForms.value[agent.id], model_id: 'auto' };
    }
    const updated = await api.agents.update(agent.id, updates);
    const idx = agents.value.findIndex((a) => a.id === agent.id);
    if (idx !== -1) {
      agents.value[idx] = {
        ...updated,
        mode: normalizeLoadedMode(updated.mode),
        model_name: getRouteDisplayName(updated.model_id) || undefined,
      };
    }
    toast.success(
      i18n
        .t('agents.mode_switched')
        .replace('{name}', agent.name)
        .replace('{mode}', modeShortLabel(mode))
    );
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('common.error'));
  } finally {
    savingId.value = null;
  }
}

async function handleSaveDetails(agentId: string) {
  const form = agentForms.value[agentId];
  if (!form) return;
  const agent = agents.value.find((a) => a.id === agentId);
  if (!agent) return;

  savingId.value = agentId;
  try {
    const updates: UpdateAgent = {
      api_key: '',
      endpoint: '',
    };
    if (agent.mode === 'auto') {
      updates.model_id = form.model_id || 'auto';
    } else if (agent.mode === 'manual') {
      updates.model_id = null;
    }

    const updated = await api.agents.update(agentId, updates);
    const idx = agents.value.findIndex((a) => a.id === agentId);
    if (idx !== -1) {
      agents.value[idx] = {
        ...updated,
        model_name: getRouteDisplayName(updated.model_id) || undefined,
      };
    }
    toast.success(i18n.t('agents.save_success'));
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('agents.save_details_failed'));
  } finally {
    savingId.value = null;
  }
}

async function handleCopyText(text: string) {
  try {
    await navigator.clipboard.writeText(text);
    toast.success(i18n.t('settings.key_copied'));
  } catch {
    toast.error(i18n.t('common.copy_failed'));
  }
}
</script>

<template>
  <PageHeader :title="i18n.t('agents.title')" :description="i18n.t('agents.subtitle')" />

  <div v-if="loading" class="skeleton-grid">
    <div
      v-for="i in 3"
      :key="i"
      class="skeleton"
      style="height: 380px; border-radius: var(--radius-lg)"
    ></div>
  </div>
  <template v-else>
    <div class="agents-grid">
      <Card
        v-for="agent in agents"
        :key="agent.id"
        padding="24px"
        :hover="true"
        :glow="agent.mode !== 'native'"
      >
        <div class="agent-card-content">
          <div class="agent-header">
            <div class="agent-icon" :class="{ native: agent.mode === 'native' }">
              <img :src="`/agent-icons/${agent.id}.svg`" :alt="agent.name" loading="lazy" />
            </div>
            <div class="agent-title-block">
              <h3>{{ agent.name }}</h3>
              <span class="badge" :class="modeBadgeClass(agent.mode)">
                {{ modeLabel(agent.mode) }}
              </span>
            </div>
          </div>

          <p class="agent-desc">
            <template v-if="agent.mode === 'native'">{{ i18n.t('agents.native_desc') }}</template>
            <template v-else-if="agent.mode === 'auto'">{{ i18n.t('agents.auto_desc') }}</template>
            <template v-else>{{ i18n.t('agents.manual_desc') }}</template>
          </p>

          <div class="mode-segment">
            <button
              class="segment-btn"
              :class="{ active: agent.mode === 'native' }"
              @click="handleModeChange(agent, 'native')"
              :disabled="savingId === agent.id"
            >
              {{ i18n.t('agents.mode_native_short') }}
            </button>
            <button
              class="segment-btn"
              :class="{ active: agent.mode === 'auto' }"
              @click="handleModeChange(agent, 'auto')"
              :disabled="savingId === agent.id"
            >
              {{ i18n.t('agents.mode_auto_short') }}
            </button>
            <button
              class="segment-btn"
              :class="{ active: agent.mode === 'manual' }"
              @click="handleModeChange(agent, 'manual')"
              :disabled="savingId === agent.id"
            >
              {{ i18n.t('agents.mode_manual_short') }}
            </button>
          </div>

          <div v-if="agent.mode !== 'native' && agentForms[agent.id]" class="agent-inputs fade-in">
            <div v-if="agent.mode === 'auto'" class="form-group">
              <label class="label" :for="`${agent.id}-model`">{{
                i18n.t('agents.routing_strategy')
              }}</label>
              <select
                class="select select-sm"
                :id="`${agent.id}-model`"
                v-model="agentForms[agent.id].model_id"
              >
                <option value="">{{ i18n.t('agents.select_routing_strategy') }}</option>

                <optgroup :label="i18n.t('agents.builtin_system_routes')">
                  <option value="auto">{{ i18n.t('agents.system_routes.auto') }}</option>
                  <option value="balanced">{{ i18n.t('agents.system_routes.balanced') }}</option>
                  <option value="intelligent">
                    {{ i18n.t('agents.system_routes.intelligent') }}
                  </option>
                  <option value="agentic">{{ i18n.t('agents.system_routes.agentic') }}</option>
                  <option value="price">{{ i18n.t('agents.system_routes.price') }}</option>
                  <option value="speed">{{ i18n.t('agents.system_routes.speed') }}</option>
                </optgroup>

                <optgroup v-if="routes.length > 0" :label="i18n.t('agents.custom_routing_rules')">
                  <option v-for="r in routes" :key="r.id" :value="r.id">
                    ⚡ {{ r.name }} ({{ r.agent_pattern }})
                  </option>
                </optgroup>
              </select>
            </div>
            <p v-else class="manual-hint">
              {{
                i18n
                  .t('agents.manual_hint')
                  .replace('{count}', countManualModels(models, providers).toString())
              }}
            </p>

            <div class="save-actions">
              <button
                class="btn btn-primary btn-sm btn-full"
                @click="handleSaveDetails(agent.id)"
                :disabled="savingId === agent.id"
              >
                {{ savingId === agent.id ? i18n.t('common.loading') : i18n.t('common.save') }}
              </button>
            </div>
          </div>
        </div>
      </Card>
    </div>

    <div style="margin-top: 40px">
      <Card padding="28px">
        <div class="guide-section">
          <h3 class="guide-title">
            <svg
              width="20"
              height="20"
              viewBox="0 0 24 24"
              fill="none"
              stroke="var(--accent)"
              stroke-width="2"
              stroke-linecap="round"
              stroke-linejoin="round"
            >
              <circle cx="12" cy="12" r="10" />
              <path d="M12 16v-4" />
              <path d="M12 8h.01" />
            </svg>
            <span>{{ i18n.t('agents.integration_guide_title') }}</span>
          </h3>

          <div class="guides-tabs">
            <div class="guide-item">
              <h4>1. Claude Code</h4>
              <p class="guide-desc">{{ i18n.t('agents.guide_claude_code') }}</p>
              <div class="terminal-block">
                <span class="mono text-xs">export ANTHROPIC_BASE_URL="http://localhost:3125"</span>
                <button
                  type="button"
                  class="terminal-copy-btn"
                  @click="handleCopyText(CLAUDE_CMD)"
                  :title="i18n.t('common.copy_command')"
                >
                  <svg
                    width="12"
                    height="12"
                    viewBox="0 0 24 24"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2.5"
                  >
                    <rect width="14" height="14" x="8" y="8" rx="2" ry="2" />
                    <path d="M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2" />
                  </svg>
                </button>
              </div>
            </div>
            <div class="guide-item">
              <h4>2. Codex</h4>
              <p class="guide-desc">{{ i18n.t('agents.guide_codex') }}</p>
              <div class="terminal-block">
                <span class="mono text-xs">export CODEX_API_BASE="http://localhost:3125/v1"</span>
                <button
                  type="button"
                  class="terminal-copy-btn"
                  @click="handleCopyText(CODEX_CMD)"
                  :title="i18n.t('common.copy_command')"
                >
                  <svg
                    width="12"
                    height="12"
                    viewBox="0 0 24 24"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2.5"
                  >
                    <rect width="14" height="14" x="8" y="8" rx="2" ry="2" />
                    <path d="M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2" />
                  </svg>
                </button>
              </div>
            </div>
            <div class="guide-item">
              <h4>3. OpenCode</h4>
              <p class="guide-desc">{{ i18n.t('agents.guide_opencode') }}</p>
              <div class="terminal-block">
                <span class="mono text-xs">export OPENAI_BASE_URL="http://localhost:3125/v1"</span>
                <button
                  type="button"
                  class="terminal-copy-btn"
                  @click="handleCopyText(OPENCODE_CMD)"
                  :title="i18n.t('common.copy_command')"
                >
                  <svg
                    width="12"
                    height="12"
                    viewBox="0 0 24 24"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2.5"
                  >
                    <rect width="14" height="14" x="8" y="8" rx="2" ry="2" />
                    <path d="M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2" />
                  </svg>
                </button>
              </div>
            </div>
            <div class="guide-item">
              <h4>4. Grok Build</h4>
              <p class="guide-desc">{{ i18n.t('agents.guide_grok_build') }}</p>
              <div class="terminal-block">
                <span class="mono text-xs">curl -fsSL https://x.ai/cli/install.sh | bash</span>
                <button
                  type="button"
                  class="terminal-copy-btn"
                  @click="handleCopyText(GROK_CMD)"
                  :title="i18n.t('common.copy_command')"
                >
                  <svg
                    width="12"
                    height="12"
                    viewBox="0 0 24 24"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2.5"
                  >
                    <rect width="14" height="14" x="8" y="8" rx="2" ry="2" />
                    <path d="M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2" />
                  </svg>
                </button>
              </div>
            </div>
          </div>
        </div>
      </Card>
    </div>
  </template>
</template>

<style scoped src="../styles/agents.css"></style>
