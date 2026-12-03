import { reactive } from 'vue';

export type Theme = 'light' | 'dark' | 'system';

const state = reactive<{ current: Theme }>({ current: 'system' });

function effectiveTheme(): 'light' | 'dark' {
  if (state.current === 'system') {
    return typeof window !== 'undefined' &&
      window.matchMedia('(prefers-color-scheme: dark)').matches
      ? 'dark'
      : 'light';
  }
  return state.current;
}

function apply() {
  if (typeof document === 'undefined') return;
  document.documentElement.setAttribute('data-theme', effectiveTheme());
}

if (typeof window !== 'undefined') {
  const saved = localStorage.getItem('cab-theme') as Theme | null;
  if (saved === 'light' || saved === 'dark' || saved === 'system') state.current = saved;
  apply();

  window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', () => {
    if (state.current === 'system') apply();
  });
}

export const themeManager = {
  get current(): Theme {
    return state.current;
  },

  set(theme: Theme) {
    state.current = theme;
    if (typeof window !== 'undefined') localStorage.setItem('cab-theme', theme);
    apply();
  },

  apply,
  /** Resolved (non-system) theme currently painted. */
  effective(): 'light' | 'dark' {
    return effectiveTheme();
  },
};
