<script setup vapor lang="ts">
import { computed, ref, watch } from 'vue';
import { catalogBrandStyle } from '../lib/catalog-brand-colors';
import { catalogLogoUrl, providerLogoUrl, type CatalogLogoKind } from '../lib/models-dev';

const props = withDefaults(
  defineProps<{
    id: string;
    kind?: CatalogLogoKind;
    size?: number;
    alt?: string;
  }>(),
  { kind: 'provider', size: 20, alt: '' }
);

const svgCache = new Map<string, string>();
const failed = ref(false);
const svgMarkup = ref<string | null>(null);

const src = computed(() => catalogLogoUrl(props.id, props.kind));
const fallbackSrc = computed(() => (props.kind === 'lab' ? providerLogoUrl(props.id) : null));
const label = computed(() => props.alt || props.id);
const initial = computed(() => props.id.trim().charAt(0).toUpperCase() || '?');
const brand = computed(() => catalogBrandStyle(props.id));
const showFallback = computed(() => !props.id || failed.value);

async function loadSvg(url: string): Promise<string | null> {
  const cached = svgCache.get(url);
  if (cached) return cached;

  try {
    const response = await fetch(url);
    if (!response.ok) return null;
    let markup = await response.text();
    if (!markup.includes('<svg')) return null;
    markup = markup
      .replace(/<\?xml[^?]*\?>/gi, '')
      .replace(/\swidth="[^"]*"/i, '')
      .replace(/\sheight="[^"]*"/i, '');
    svgCache.set(url, markup);
    return markup;
  } catch {
    return null;
  }
}

watch(
  [() => props.id, () => props.kind],
  async () => {
    failed.value = false;
    svgMarkup.value = null;
    if (!props.id) return;

    const markup = await loadSvg(src.value);
    if (markup) {
      svgMarkup.value = markup;
      return;
    }

    if (fallbackSrc.value) {
      const fallbackMarkup = await loadSvg(fallbackSrc.value);
      if (fallbackMarkup) {
        svgMarkup.value = fallbackMarkup;
        return;
      }
    }
    failed.value = true;
  },
  { immediate: true }
);
</script>

<template>
  <span
    class="catalog-logo-shell"
    :class="{ 'is-fallback': showFallback }"
    :style="{
      width: `${size}px`,
      height: `${size}px`,
      color: brand.fg,
      background: brand.bg,
      borderColor: `${brand.bg}55`,
    }"
    :title="label"
  >
    <span
      v-if="svgMarkup"
      class="catalog-logo-inline"
      :aria-hidden="alt ? undefined : true"
      v-html="svgMarkup"
    ></span>
    <span
      v-else-if="showFallback"
      class="catalog-logo-fallback"
      :style="{ fontSize: `${Math.max(10, Math.round(size * 0.42))}px` }"
      :aria-hidden="alt ? undefined : true"
      >{{ initial }}</span
    >
    <span v-else class="catalog-logo-spinner" aria-hidden="true"></span>
  </span>
</template>

<style scoped src="../styles/catalog-logo.css"></style>
