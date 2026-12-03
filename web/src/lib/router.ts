import { ref } from 'vue';

/**
 * Minimal history-API router.
 *
 * Vue Router's `RouterView` is VDOM-based and does not render inside Vapor
 * components, so the dashboard keeps a tiny reactive path signal instead.
 */
function normalize(pathname: string): string {
  if (!pathname || pathname === '/index.html') return '/';
  return pathname.replace(/\/+$/, '') || '/';
}

export const currentPath = ref(
  typeof window === 'undefined' ? '/' : normalize(window.location.pathname)
);

let installed = false;

export function installRouter() {
  if (installed || typeof window === 'undefined') return;
  installed = true;

  window.addEventListener('popstate', () => {
    currentPath.value = normalize(window.location.pathname);
  });

  document.addEventListener('click', (event) => {
    if (event.defaultPrevented || event.button !== 0) return;
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    const target = (event.target as HTMLElement | null)?.closest?.('a');
    if (!target) return;
    const href = target.getAttribute('href');
    if (!href || target.target === '_blank' || target.hasAttribute('download')) return;
    if (!href.startsWith('/')) return;
    event.preventDefault();
    navigate(href);
  });
}

export function navigate(path: string, replace = false) {
  const next = normalize(path);
  if (typeof window !== 'undefined') {
    if (normalize(window.location.pathname) !== next) {
      if (replace) window.history.replaceState({}, '', next);
      else window.history.pushState({}, '', next);
    }
  }
  currentPath.value = next;
  if (typeof window !== 'undefined') {
    document.querySelector('.main-content')?.scrollTo({ top: 0 });
  }
}

export function isActive(path: string, itemPath: string): boolean {
  if (itemPath === '/') return path === '/';
  return path === itemPath || path.startsWith(`${itemPath}/`);
}
