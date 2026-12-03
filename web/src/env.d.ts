/// <reference types="vite/client" />

declare const __APP_VERSION__: string;

interface ImportMetaEnv {
  /** Base URL of the CAB management API, e.g. http://127.0.0.1:3125/api */
  readonly VITE_CAB_API_BASE?: string;
}

interface ImportMeta {
  readonly env: ImportMetaEnv;
}
