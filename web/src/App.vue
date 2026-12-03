<script setup vapor lang="ts">
import { onMounted, onUnmounted, watchEffect } from 'vue';
import Sidebar from './components/Sidebar.vue';
import Toast from './components/Toast.vue';
import DashboardPage from './pages/DashboardPage.vue';
import ProvidersPage from './pages/ProvidersPage.vue';
import ModelsPage from './pages/ModelsPage.vue';
import RoutesPage from './pages/RoutesPage.vue';
import AgentsPage from './pages/AgentsPage.vue';
import LogsPage from './pages/LogsPage.vue';
import UsagePage from './pages/UsagePage.vue';
import SettingsPage from './pages/SettingsPage.vue';
import { currentPath, installRouter } from './lib/router';
import { gatewayHealth } from './lib/gateway-health';
import { i18n } from './lib/i18n';
import { themeManager } from './lib/theme';

onMounted(() => {
  installRouter();
  themeManager.apply();
  gatewayHealth.start(10_000);
});

onUnmounted(() => gatewayHealth.stop());

watchEffect(() => {
  if (typeof document === 'undefined') return;
  document.documentElement.lang = i18n.currentLang === 'zh' ? 'zh-CN' : 'en';
  document.title = i18n.t('meta.title');
});

function isSection(path: string, prefix: string) {
  return path === prefix || path.startsWith(`${prefix}/`);
}
</script>

<template>
  <div class="app-layout">
    <Sidebar />
    <main class="main-content">
      <div class="content-inner fade-in">
        <DashboardPage v-if="currentPath === '/'" />
        <ProvidersPage v-else-if="isSection(currentPath, '/providers')" />
        <ModelsPage v-else-if="isSection(currentPath, '/models')" />
        <RoutesPage v-else-if="isSection(currentPath, '/routes')" />
        <AgentsPage v-else-if="isSection(currentPath, '/agents')" />
        <LogsPage v-else-if="isSection(currentPath, '/logs')" />
        <UsagePage v-else-if="isSection(currentPath, '/usage')" />
        <SettingsPage v-else-if="isSection(currentPath, '/settings')" />
        <div v-else class="not-found">
          <h1>404</h1>
          <p>{{ currentPath }}</p>
        </div>
      </div>
    </main>
  </div>

  <Toast />
</template>

<style scoped>
.app-layout {
  display: flex;
  height: 100vh;
  overflow: hidden;
}

.main-content {
  flex: 1;
  margin-left: var(--sidebar-width);
  overflow-y: auto;
  overflow-x: hidden;
}

.content-inner {
  padding: 32px 36px 48px;
  width: 100%;
  min-height: 100%;
}

.not-found {
  padding: 48px;
  text-align: center;
  color: var(--text-muted);
}
</style>
