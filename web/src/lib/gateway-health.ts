import { reactive } from 'vue';
import { api, ApiError } from './api';

export type GatewayStatus = 'running' | 'stopped' | 'error';

export async function probeGatewayHealth(): Promise<GatewayStatus> {
  try {
    await api.dashboard.getStats();
    return 'running';
  } catch (err) {
    if (err instanceof ApiError && err.status > 0) return 'error';
    return 'stopped';
  }
}

const state = reactive<{ status: GatewayStatus | 'checking' }>({ status: 'checking' });

let timer: ReturnType<typeof setInterval> | null = null;
const onRunningListeners = new Set<() => void>();

async function refresh() {
  const next = await probeGatewayHealth();
  const prev = state.status;
  state.status = next;
  if (prev !== 'running' && next === 'running') {
    for (const listener of onRunningListeners) listener();
  }
}

export const gatewayHealth = {
  get status(): GatewayStatus | 'checking' {
    return state.status;
  },

  refresh,

  onRunning(listener: () => void) {
    onRunningListeners.add(listener);
    return () => onRunningListeners.delete(listener);
  },

  start(intervalMs = 15_000) {
    void refresh();
    if (typeof window === 'undefined') return;
    this.stop();
    timer = setInterval(() => void refresh(), intervalMs);
  },

  stop() {
    if (timer) {
      clearInterval(timer);
      timer = null;
    }
  },
};
