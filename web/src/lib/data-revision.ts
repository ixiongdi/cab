import { reactive } from 'vue';

/** Bump counters when catalog data changes so dependent pages can reload. */
export const dataRevision = reactive({
  models: 0,
  providers: 0,

  touchModels() {
    this.models++;
  },

  touchProviders() {
    this.providers++;
  },
});
