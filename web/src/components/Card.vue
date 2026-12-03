<script setup vapor lang="ts">
withDefaults(
  defineProps<{
    padding?: string;
    hover?: boolean;
    glow?: boolean;
  }>(),
  { padding: '20px', hover: false, glow: false }
);
</script>

<template>
  <div class="card" :class="{ 'card-hover': hover, 'card-glow': glow }" :style="{ padding }">
    <slot />
  </div>
</template>

<style scoped src="../styles/card.css"></style>
