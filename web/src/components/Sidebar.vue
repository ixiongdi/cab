<script setup vapor lang="ts">
import { computed } from 'vue';
import { i18n } from '../lib/i18n';
import { gatewayHealth } from '../lib/gateway-health';
import { themeManager } from '../lib/theme';
import { currentPath, isActive, navigate } from '../lib/router';

const statusDotClass: Record<string, string> = {
  running: 'dot-active',
  stopped: 'dot-inactive',
  error: 'dot-error',
  checking: 'dot-inactive',
};

const navItems = computed(() => [
  {
    path: '/',
    label: i18n.t('nav.dashboard'),
    icon: 'M3 12l2-2m0 0l7-7 7 7M5 10v10a1 1 0 001 1h3m10-11l2 2m-2-2v10a1 1 0 01-1 1h-3m-4 0a1 1 0 01-1-1v-4a1 1 0 011-1h2a1 1 0 011 1v4a1 1 0 01-1 1h-2z',
  },
  {
    path: '/providers',
    label: i18n.t('nav.providers'),
    icon: 'M5 12h14M5 12a2 2 0 01-2-2V6a2 2 0 012-2h14a2 2 0 012 2v4a2 2 0 01-2 2M5 12a2 2 0 00-2 2v4a2 2 0 002 2h14a2 2 0 002-2v-4a2 2 0 00-2-2m-2-4h.01M17 16h.01',
  },
  {
    path: '/models',
    label: i18n.t('nav.models'),
    icon: 'M9.75 17L9 20l-1 1h8l-1-1-.75-3M3 13h18M5 17h14a2 2 0 002-2V5a2 2 0 00-2-2H5a2 2 0 00-2 2v10a2 2 0 002 2z',
  },
  {
    path: '/routes',
    label: i18n.t('nav.routes'),
    icon: 'M13 10V3L4 14h7v7l9-11h-7z',
  },
  {
    path: '/agents',
    label: i18n.t('nav.agents'),
    icon: 'M17 21v-2a4 4 0 00-4-4H5a4 4 0 00-4 4v2 M9 11a4 4 0 100-8 4 4 0 000 8z M23 21v-2a4 4 0 00-3-3.87 M16 3.13a4 4 0 010 7.75',
  },
  {
    path: '/logs',
    label: i18n.t('nav.logs'),
    icon: 'M9 5H7a2 2 0 00-2 2v10a2 2 0 002 2h8a2 2 0 002-2V7a2 2 0 00-2-2h-2M9 5a2 2 0 002 2h2a2 2 0 002-2M9 5a2 2 0 012-2h2a2 2 0 012 2m-3 7h3m-3 4h3m-6-4h.01M9 16h.01',
  },
  {
    path: '/usage',
    label: i18n.t('nav.usage'),
    icon: 'M9 19v-6a2 2 0 00-2-2H5a2 2 0 00-2 2v6a2 2 0 002 2h2a2 2 0 002-2zm0 0V9a2 2 0 012-2h2a2 2 0 012 2v10m-6 0a2 2 0 002 2h2a2 2 0 002-2m0 0V5a2 2 0 012-2h2a2 2 0 012 2v14a2 2 0 01-2 2h-2a2 2 0 01-2-2z',
  },
  {
    path: '/settings',
    label: i18n.t('nav.settings'),
    icon: 'M10.325 4.317c.426-1.756 2.924-1.756 3.35 0a1.724 1.724 0 002.573 1.066c1.543-.94 3.31.826 2.37 2.37a1.724 1.724 0 001.066 2.573c1.756.426 1.756 2.924 0 3.35a1.724 1.724 0 00-1.066 2.573c.94 1.543-.826 3.31-2.37 2.37a1.724 1.724 0 00-2.573 1.066c-.426 1.756-2.924 1.756-3.35 0a1.724 1.724 0 00-2.573-1.066c-1.543.94-3.31-.826-2.37-2.37a1.724 1.724 0 00-1.066-2.573c-1.756-.426-1.756-2.924 0-3.35a1.724 1.724 0 001.066-2.573c-.94-1.543.826-3.31 2.37-2.37.996.608 2.296.07 2.572-1.065z M15 12a3 3 0 11-6 0 3 3 0 016 0z',
  },
]);

const appVersion = __APP_VERSION__;
</script>

<template>
  <aside class="sidebar">
    <div class="sidebar-header">
      <div class="logo">
        <div class="logo-icon">
          <svg width="18" height="18" viewBox="0 0 24 24" aria-hidden="true">
            <path
              d="M6 16.5V7.5h3.4c2.6 0 4.1 1.3 4.1 3.4 0 1.5-.8 2.6-2 3l2.6 2.6h-3L9 14.2v2.3H6zm3.4-5.3c1.1 0 1.7-.6 1.7-1.5s-.6-1.5-1.7-1.5h-1v3h1z"
              fill="#38bdf8"
            />
            <path d="M14.6 16.5V7.5H18v9h-3.4z" fill="#ffffff" />
          </svg>
        </div>
        <div class="logo-text">
          <span class="logo-name">CAB</span>
          <span class="logo-subtitle">{{ i18n.t('common.app_subtitle') }}</span>
        </div>
      </div>
    </div>

    <nav class="sidebar-nav">
      <a
        v-for="item in navItems"
        :key="item.path"
        :href="item.path"
        class="nav-item"
        :class="{ active: isActive(currentPath, item.path) }"
        @click.prevent="navigate(item.path)"
      >
        <svg
          class="nav-icon"
          width="18"
          height="18"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="1.75"
          stroke-linecap="round"
          stroke-linejoin="round"
        >
          <path :d="item.icon" />
        </svg>
        <span class="nav-label">{{ item.label }}</span>
      </a>
    </nav>

    <div class="sidebar-footer-container">
      <div class="lang-switch">
        <button
          class="lang-btn"
          :class="{ active: i18n.currentLang === 'zh' }"
          @click="i18n.setLang('zh')"
        >
          中文
        </button>
        <button
          class="lang-btn"
          :class="{ active: i18n.currentLang === 'en' }"
          @click="i18n.setLang('en')"
        >
          English
        </button>
      </div>

      <div class="theme-switch">
        <button
          type="button"
          class="theme-btn"
          :class="{ active: themeManager.current === 'light' }"
          @click="themeManager.set('light')"
          :title="i18n.t('common.theme_light')"
        >
          <svg
            width="13"
            height="13"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <circle cx="12" cy="12" r="4" />
            <path
              d="M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41"
            />
          </svg>
        </button>
        <button
          type="button"
          class="theme-btn"
          :class="{ active: themeManager.current === 'dark' }"
          @click="themeManager.set('dark')"
          :title="i18n.t('common.theme_dark')"
        >
          <svg
            width="13"
            height="13"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <path d="M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z" />
          </svg>
        </button>
        <button
          type="button"
          class="theme-btn"
          :class="{ active: themeManager.current === 'system' }"
          @click="themeManager.set('system')"
          :title="i18n.t('common.theme_system')"
        >
          <svg
            width="13"
            height="13"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <rect width="20" height="14" x="2" y="3" rx="2" />
            <line x1="8" y1="21" x2="16" y2="21" />
            <line x1="12" y1="17" x2="12" y2="21" />
          </svg>
        </button>
      </div>

      <div class="sidebar-footer">
        <div class="gateway-status">
          <span class="dot" :class="statusDotClass[gatewayHealth.status]"></span>
          <span class="status-text">{{ i18n.t(`settings.${gatewayHealth.status}`) }}</span>
        </div>
        <span class="version">v{{ appVersion }}</span>
      </div>
    </div>
  </aside>
</template>

<style scoped src="../styles/sidebar.css"></style>
