<script setup vapor lang="ts">
import { computed, onMounted, onUnmounted, reactive, ref, watch } from 'vue';
import { api } from '../lib/api';
import { dataRevision } from '../lib/data-revision';
import { gatewayHealth } from '../lib/gateway-health';
import type {
  Model,
  Provider,
  RankedModelSummary,
  RouteExplainResult,
  RoutableModel,
  StrategyBoardResult,
} from '../lib/types';
import PageHeader from '../components/PageHeader.vue';
import Card from '../components/Card.vue';
import { i18n } from '../lib/i18n';
import { toast } from '../lib/toast';

const routableModels = ref<RoutableModel[]>([]);
const providers = ref<Provider[]>([]);
const loading = ref(true);
const expandedStrategies = reactive<Record<string, boolean>>({});
const previewAgent = ref('codex');
const previewModel = ref('auto');
const previewPrompt = ref('Explain this Rust error and suggest a fix.');
const previewLoading = ref(false);
const previewResult = ref<RouteExplainResult | null>(null);
const strategyBoard = ref<StrategyBoardResult | null>(null);

const PREVIEW_AGENTS = ['codex', 'claude-code', 'opencode', 'grok-build'];

const STRATEGIES = [
  {
    id: 'auto',
    icon: '⚡',
    color: '#6366f1',
    bg: 'rgba(99,102,241,0.06)',
    glow: 'rgba(99,102,241,0.15)',
    border: 'rgba(99,102,241,0.25)',
  },
  {
    id: 'balanced',
    icon: '⚖️',
    color: 'var(--warning)',
    bg: 'rgba(245,158,11,0.06)',
    glow: 'rgba(245,158,11,0.15)',
    border: 'rgba(245,158,11,0.25)',
  },
  {
    id: 'cheapest',
    icon: '💰',
    color: 'var(--success)',
    bg: 'rgba(34,197,94,0.06)',
    glow: 'rgba(34,197,94,0.15)',
    border: 'rgba(34,197,94,0.25)',
  },
  {
    id: 'intelligent',
    icon: '🧠',
    color: 'var(--chart-purple)',
    bg: 'rgba(168,85,247,0.06)',
    glow: 'rgba(168,85,247,0.15)',
    border: 'rgba(168,85,247,0.25)',
  },
  {
    id: 'speed',
    icon: '🚀',
    color: '#06b6d4',
    bg: 'rgba(6,182,212,0.06)',
    glow: 'rgba(6,182,212,0.15)',
    border: 'rgba(6,182,212,0.25)',
  },
  {
    id: 'agentic',
    icon: '🤖',
    color: '#ff6b6b',
    bg: 'rgba(255,107,107,0.06)',
    glow: 'rgba(255,107,107,0.15)',
    border: 'rgba(255,107,107,0.25)',
  },
] as const;

const hasLoaded = ref(false);
let boardSeq = 0;

function boardRequest() {
  return {
    agent: previewAgent.value,
    body: { messages: [{ role: 'user', content: previewPrompt.value }] },
  };
}

async function loadStrategyBoard(options?: { silent?: boolean }) {
  const seq = ++boardSeq;
  try {
    const board = await api.routes.strategyBoard(boardRequest());
    if (seq !== boardSeq) return;
    strategyBoard.value = board;
  } catch (e) {
    if (seq !== boardSeq) return;
    if (!options?.silent) {
      toast.error(e instanceof Error ? e.message : i18n.t('routes.load_failed'));
    }
  }
}

async function loadRouteData(options?: { silent?: boolean }) {
  if (!options?.silent) loading.value = true;
  try {
    const [providersList, routableList] = await Promise.all([
      api.providers.list(),
      api.models.listRoutable(),
    ]);
    providers.value = providersList;
    routableModels.value = routableList;
    hasLoaded.value = true;
    await loadStrategyBoard({ silent: true });
  } catch (e) {
    toast.error(e instanceof Error ? e.message : i18n.t('routes.load_failed'));
  } finally {
    if (!options?.silent) loading.value = false;
  }
}

onMounted(() => {
  void loadRouteData();
});

watch([() => dataRevision.models, () => dataRevision.providers], () => {
  if (hasLoaded.value) void loadRouteData({ silent: true });
});

let previewBoardTimer: ReturnType<typeof setTimeout> | undefined;
watch([previewAgent, previewPrompt], () => {
  if (!hasLoaded.value) return;
  clearTimeout(previewBoardTimer);
  previewBoardTimer = setTimeout(() => {
    void loadStrategyBoard({ silent: true });
  }, 300);
});

let stopGatewayListener: (() => void) | undefined;
onMounted(() => {
  stopGatewayListener = gatewayHealth.onRunning(() => {
    if (hasLoaded.value) void loadStrategyBoard({ silent: true });
  });
});

watch(
  () => gatewayHealth.status,
  () => {
    if (hasLoaded.value && gatewayHealth.status === 'running' && !strategyBoard.value) {
      void loadStrategyBoard({ silent: true });
    }
  }
);

onUnmounted(() => {
  stopGatewayListener?.();
  clearTimeout(previewBoardTimer);
});

const providerMap = computed(() => new Map(providers.value.map((p) => [p.id, p])));

type StrategyCandidate = {
  route: RoutableModel;
  model: Model;
  rank: number;
  summary: RankedModelSummary;
  serviceProviderId: string;
  displayStrategy: string;
};

function resolveRoutesForStrategy(strategyId: string): {
  displayStrategy: string;
  candidates: StrategyCandidate[];
} {
  const board = strategyBoard.value?.strategies.find((strategy) => strategy.id === strategyId);
  if (!board) return { displayStrategy: strategyId, candidates: [] };

  const routeByKey = new Map(
    routableModels.value.map((route) => [`${route.name}\0${route.service_provider_id}`, route])
  );

  const candidates = board.candidates.flatMap((summary, index) => {
    const route = routeByKey.get(`${summary.model_id}\0${summary.provider_id}`);
    if (!route) return [];
    return [
      {
        route,
        model: route,
        rank: index + 1,
        summary,
        serviceProviderId: summary.provider_id,
        displayStrategy: board.display_strategy,
      },
    ];
  });

  return { displayStrategy: board.display_strategy, candidates };
}

function pools(strategyId: string) {
  return resolveRoutesForStrategy(strategyId);
}

function totalCandidates(strategyId: string): number {
  return pools(strategyId).candidates.length;
}

function isExpanded(strategyId: string): boolean {
  return expandedStrategies[strategyId] ?? false;
}

function toggleStrategy(strategyId: string) {
  expandedStrategies[strategyId] = !isExpanded(strategyId);
}

function shownCandidates(strategyId: string): StrategyCandidate[] {
  const candidates = pools(strategyId).candidates;
  return isExpanded(strategyId) ? candidates : candidates.slice(0, 5);
}

function strategyCardStyle(strategy: (typeof STRATEGIES)[number]) {
  return {
    '--sc': strategy.color,
    '--glow': strategy.glow,
    '--sborder': strategy.border,
  };
}

function resolveCost(
  primary: number | null | undefined,
  fallback: number | null | undefined
): number | null {
  const value = primary ?? fallback;
  return typeof value === 'number' && value >= 0 ? value : null;
}

function routeInputCost(route: RoutableModel): number | null {
  return resolveCost(route.endpoint_input_cost, route.input_cost);
}

function routeOutputCost(route: RoutableModel): number | null {
  return resolveCost(route.endpoint_output_cost, route.output_cost);
}

function formatPrice(value: number | null): string {
  return value == null ? '—' : `$${value.toFixed(2)}`;
}

function formatPricePair(route: RoutableModel): string {
  const input = routeInputCost(route);
  const output = routeOutputCost(route);
  if (input == null || output == null) return '—';
  return `${formatPrice(input)} / ${formatPrice(output)}`;
}

const INPUT_OUTPUT_RATIO = 10;
const INPUT_CACHE_HIT_RATE = 0.9;

function routeCacheReadCost(route: RoutableModel): number | undefined {
  const cache = route.endpoint_cache_read_cost ?? route.pricing?.cache_read;
  return typeof cache === 'number' && cache >= 0 ? cache : undefined;
}

function endpointEffectiveTokenCost(route: RoutableModel): number {
  const input = routeInputCost(route);
  const output = routeOutputCost(route);
  if (input == null || output == null) return Number.POSITIVE_INFINITY;
  const cacheRead = routeCacheReadCost(route);
  const blended =
    cacheRead !== undefined
      ? INPUT_CACHE_HIT_RATE * cacheRead + (1 - INPUT_CACHE_HIT_RATE) * input
      : input;
  return blended * INPUT_OUTPUT_RATIO + output;
}

function strategyMetricLabel(strategyId: string): string {
  if (strategyId === 'speed') return i18n.t('routes.speed');
  if (strategyId === 'cheapest') return i18n.t('routes.composite_price');
  if (strategyId === 'balanced' || strategyId === 'auto') return i18n.t('routes.value_score');
  if (strategyId === 'agentic') return i18n.t('routes.agentic_index');
  return i18n.t('routes.intel');
}

function formatStrategyMetric(
  displayStrategy: string,
  summary: RankedModelSummary,
  route: RoutableModel
): string {
  if (displayStrategy === 'speed') {
    if (summary.value == null || !Number.isFinite(summary.value)) return '—';
    return `${summary.value.toFixed(2)}s`;
  }
  if (displayStrategy === 'cheapest') {
    const cost = endpointEffectiveTokenCost(route);
    return Number.isFinite(cost) ? `$${cost.toFixed(2)}` : '—';
  }
  if (displayStrategy === 'balanced' || displayStrategy === 'auto') {
    return formatExplainValue(summary);
  }
  if (displayStrategy === 'intelligent' || displayStrategy === 'agentic') {
    return summary.value != null && Number.isFinite(summary.value) ? summary.value.toFixed(1) : '—';
  }
  return '—';
}

function formatExplainValue(candidate: RankedModelSummary, strategy?: string): string {
  if (candidate.value != null && Number.isFinite(candidate.value)) {
    if (strategy === 'speed') return `${candidate.value.toFixed(2)}s`;
    return candidate.value.toFixed(2);
  }
  if (candidate.value_unbounded) return '∞';
  return '—';
}

function previewRank(candidate: RankedModelSummary): number | string {
  if (!previewResult.value) return '—';
  const index = previewResult.value.ranked_candidates.findIndex(
    (c) => c.model_id === candidate.model_id && c.provider_id === candidate.provider_id
  );
  return index === -1 ? '—' : index + 1;
}

function providerName(id: string): string {
  return providerMap.value.get(id)?.name ?? id;
}

function previewStrategy(): string {
  return previewResult.value?.resolved?.strategy ?? '';
}

async function runRoutingPreview() {
  previewLoading.value = true;
  try {
    previewResult.value = await api.routes.explain({
      agent: previewAgent.value,
      model: previewModel.value,
      body: {
        messages: [{ role: 'user', content: previewPrompt.value }],
      },
    });
  } catch (e) {
    previewResult.value = null;
    toast.error(e instanceof Error ? e.message : i18n.t('routes.preview_failed'));
  } finally {
    previewLoading.value = false;
  }
}
</script>

<template>
  <PageHeader :title="i18n.t('routes.title')" :description="i18n.t('routes.page_desc')" />

  <div class="preview-card-wrap">
    <Card padding="24px">
      <h3 style="margin: 0 0 8px">{{ i18n.t('routes.preview_title') }}</h3>
      <p class="preview-desc">{{ i18n.t('routes.preview_desc') }}</p>
      <div class="preview-form">
        <label>
          <span>{{ i18n.t('routes.preview_agent') }}</span>
          <select v-model="previewAgent">
            <option v-for="agentId in PREVIEW_AGENTS" :key="agentId" :value="agentId">
              {{ agentId }}
            </option>
          </select>
        </label>
        <label>
          <span>{{ i18n.t('routes.preview_model') }}</span>
          <input v-model="previewModel" :placeholder="i18n.t('routes.preview_model_ph')" />
        </label>
        <label class="preview-prompt">
          <span>{{ i18n.t('routes.preview_prompt') }}</span>
          <textarea v-model="previewPrompt" rows="2"></textarea>
        </label>
        <button class="preview-btn" @click="runRoutingPreview" :disabled="previewLoading">
          {{ previewLoading ? i18n.t('routes.preview_running') : i18n.t('routes.preview_run') }}
        </button>
      </div>

      <div v-if="previewResult" class="preview-result">
        <div v-if="previewResult.resolved" class="preview-resolved-outlet">
          <div class="outlet-header">
            <span class="pulse-dot active"></span>
            <strong>{{ i18n.t('routes.preview_resolved') }}</strong>
          </div>
          <div class="outlet-body mono">
            <span class="resolved-model">{{ previewResult.resolved.model_id }}</span>
            <span class="resolved-divider">➜</span>
            <span class="resolved-provider">{{
              providerMap.get(previewResult.resolved.provider_id)?.name ??
              previewResult.resolved.provider_id
            }}</span>
            <span v-if="previewResult.resolved.strategy" class="resolved-strategy-tag">{{
              previewResult.resolved.strategy
            }}</span>
          </div>
        </div>

        <div class="preview-steps-container">
          <strong>{{ i18n.t('routes.preview_steps') }}</strong>
          <div class="decision-pipeline">
            <div
              v-for="step in previewResult.decision_steps"
              :key="step.step"
              class="decision-step"
              :class="{ matched: step.matched }"
            >
              <code class="step-code mono">{{ step.step }}</code>
              <span class="step-detail">{{ step.detail }}</span>
            </div>
          </div>
        </div>

        <div v-if="previewResult.ranked_candidates.length > 0" class="preview-block">
          <strong>{{ i18n.t('routes.preview_candidates') }}</strong>
          <div class="pb-table-wrap">
            <table class="pb-table">
              <thead>
                <tr>
                  <th>#</th>
                  <th>{{ i18n.t('routes.model_name') }}</th>
                  <th>{{ i18n.t('routes.provider') }}</th>
                  <th>{{ i18n.t('routes.intel') }}</th>
                  <th>{{ i18n.t('routes.value_score') }}</th>
                </tr>
              </thead>
              <tbody>
                <tr
                  v-for="candidate in previewResult.ranked_candidates"
                  :key="`${candidate.model_id}-${candidate.provider_id}`"
                >
                  <td>{{ previewRank(candidate) }}</td>
                  <td>{{ candidate.model_id }}</td>
                  <td>{{ providerName(candidate.provider_id) }}</td>
                  <td>
                    <template
                      v-if="previewStrategy() === 'intelligent' || previewStrategy() === 'agentic'"
                    >
                      {{
                        candidate.value != null && Number.isFinite(candidate.value)
                          ? candidate.value.toFixed(1)
                          : '—'
                      }}
                    </template>
                    <template v-else>{{
                      candidate.capability != null ? candidate.capability.toFixed(1) : '—'
                    }}</template>
                  </td>
                  <td>
                    <template
                      v-if="previewStrategy() === 'intelligent' || previewStrategy() === 'agentic'"
                    >
                      {{
                        candidate.capability != null && Number.isFinite(candidate.capability)
                          ? candidate.capability.toFixed(2)
                          : '—'
                      }}
                    </template>
                    <template v-else>{{
                      formatExplainValue(candidate, previewStrategy())
                    }}</template>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
      </div>
    </Card>
  </div>

  <div v-if="loading" class="strategy-list">
    <div
      v-for="i in 4"
      :key="i"
      class="skeleton"
      style="height: 320px; border-radius: var(--radius-lg)"
    ></div>
  </div>
  <div v-else class="strategy-list">
    <div
      v-for="s in STRATEGIES"
      :key="s.id"
      class="strategy-card-wrapper"
      :style="strategyCardStyle(s)"
    >
      <Card padding="24px">
        <div class="strategy-header">
          <div class="strategy-title">
            <span class="st-icon">{{ s.icon }}</span>
            <div class="st-text">
              <h3>{{ i18n.t('routes.strategies.' + s.id + '.label') }}</h3>
              <span class="st-id">strategy: {{ s.id }}</span>
            </div>
          </div>
          <span class="st-badge">
            <span class="st-dot"></span>
            {{ i18n.t('routes.active') }}
          </span>
        </div>

        <p class="strategy-desc">{{ i18n.t('routes.strategies.' + s.id + '.desc') }}</p>

        <div class="resolved-block">
          <span class="rb-title">{{ i18n.t('routes.policy_rules') }}</span>
          <div class="policy-desc-text">{{ i18n.t('routes.strategies.' + s.id + '.policy') }}</div>
          <div class="policy-meta">
            <span class="meta-badge">
              {{ i18n.t('routes.mechanism_label') }}
              <strong>{{ i18n.t('routes.strategies.' + s.id + '.mechanism') }}</strong>
            </span>
          </div>
        </div>

        <div class="pool-block">
          <span class="pb-title">{{ i18n.t('routes.candidate_range') }}</span>
          <template v-if="totalCandidates(s.id) > 0">
            <div class="pb-table-wrap">
              <table class="pb-table">
                <thead>
                  <tr>
                    <th style="width: 50px; text-align: center">{{ i18n.t('routes.rank') }}</th>
                    <th style="width: 90px">{{ i18n.t('routes.provider') }}</th>
                    <th>{{ i18n.t('routes.model_name') }}</th>
                    <th style="text-align: right; width: 130px">{{ i18n.t('routes.price') }}</th>
                    <th style="text-align: right; width: 70px">
                      {{ strategyMetricLabel(pools(s.id).displayStrategy) }}
                    </th>
                  </tr>
                </thead>
                <tbody>
                  <tr
                    v-for="c in shownCandidates(s.id)"
                    :key="`${c.route.name}-${c.serviceProviderId}`"
                  >
                    <td class="mono text-muted" style="text-align: center">{{ c.rank }}</td>
                    <td>
                      <span class="provider-badge">{{ providerName(c.serviceProviderId) }}</span>
                    </td>
                    <td>
                      <div class="c-model-cell">
                        <div class="c-model-row">
                          <span class="c-name">{{ c.model.display_name }}</span>
                        </div>
                        <span class="c-slug mono">{{ c.model.name }}</span>
                      </div>
                    </td>
                    <td style="text-align: right" class="mono text-secondary">
                      {{ formatPricePair(c.route) }}
                    </td>
                    <td style="text-align: right" class="mono text-accent">
                      {{ formatStrategyMetric(c.displayStrategy, c.summary, c.route) }}
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
            <div
              v-if="totalCandidates(s.id) > 5"
              style="display: flex; justify-content: center; margin-top: 8px"
            >
              <button
                class="btn btn-ghost btn-xs"
                style="color: var(--accent); font-weight: 600; font-size: 11px"
                @click="toggleStrategy(s.id)"
              >
                <template v-if="isExpanded(s.id)">{{ i18n.t('routes.show_less') }}</template>
                <template v-else>{{
                  i18n.tParams('routes.show_all_candidates', { count: totalCandidates(s.id) })
                }}</template>
              </button>
            </div>
          </template>
          <div v-else class="pb-empty">⚠️ {{ i18n.t('routes.no_models') }}</div>
        </div>
      </Card>
    </div>
  </div>
</template>

<style scoped src="../styles/routes.css"></style>
