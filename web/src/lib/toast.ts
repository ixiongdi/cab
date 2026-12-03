import { ref } from 'vue';
import type { Toast as ToastData, ToastType } from './types';

export const toasts = ref<ToastData[]>([]);

export function addToast(type: ToastType, message: string, duration = 4000) {
  const id = crypto.randomUUID();
  toasts.value.push({ id, type, message, duration });

  if (duration > 0) {
    setTimeout(() => removeToast(id), duration);
  }

  return id;
}

export function removeToast(id: string) {
  toasts.value = toasts.value.filter((t) => t.id !== id);
}

type ToastFn = ((message: string) => string) & {
  success: (message: string) => string;
  error: (message: string) => string;
  warning: (message: string) => string;
};

export const toast: ToastFn = Object.assign((message: string) => addToast('info', message), {
  success: (message: string) => addToast('success', message),
  error: (message: string) => addToast('error', message, 6000),
  warning: (message: string) => addToast('warning', message, 5000),
});
