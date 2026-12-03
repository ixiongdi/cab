<script setup vapor lang="ts">
defineProps<{
  title: string;
  description?: string;
}>();
</script>

<template>
  <header class="page-header">
    <div class="header-text">
      <h1 class="header-title">{{ title }}</h1>
      <p v-if="description" class="header-description">{{ description }}</p>
    </div>
    <div class="header-actions">
      <slot />
    </div>
  </header>
</template>

<style scoped src="../styles/page-header.css"></style>
