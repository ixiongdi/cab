import { reactive } from 'vue';
import { translations } from './translations';

export type Lang = 'zh' | 'en';

const state = reactive<{ lang: Lang }>({ lang: 'zh' });

if (typeof window !== 'undefined') {
  const stored = localStorage.getItem('cab_lang');
  if (stored === 'zh' || stored === 'en') state.lang = stored;
}

function translate(lang: Lang, key: string): string {
  const dict = translations[lang] as unknown as Record<string, unknown>;
  const parts = key.split('.');
  let current: unknown = dict;

  for (const part of parts) {
    if (current && typeof current === 'object' && part in current) {
      current = (current as Record<string, unknown>)[part];
    } else {
      return key;
    }
  }

  return typeof current === 'string' ? current : key;
}

export const i18n = {
  get currentLang(): Lang {
    return state.lang;
  },

  setLang(lang: Lang) {
    state.lang = lang;
    if (typeof window !== 'undefined') localStorage.setItem('cab_lang', lang);
  },

  t(key: string): string {
    return translate(state.lang, key);
  },

  /** Translate with `{name}`-style placeholders. */
  tParams(key: string, params: Record<string, string | number>): string {
    let text = translate(state.lang, key);
    for (const [name, value] of Object.entries(params)) {
      text = text.replaceAll(`{${name}}`, String(value));
    }
    return text;
  },
};
