import type { StoreAdapter } from './index';

interface NavigationRef {
  isReady(): boolean;
  getRootState(): unknown;
  dispatch(action: unknown): void;
  addListener(event: 'state', cb: () => void): () => void;
}

/** Id the devtools Navigation tab looks for. */
export const NAVIGATION_STORE_ID = 'navigation';

/** React Navigation adapter: pass the ref from createNavigationContainerRef(). Read-only state, navigate via dispatch. */
export function navigationAdapter(ref: NavigationRef): StoreAdapter {
  return {
    id: NAVIGATION_STORE_ID,
    library: 'react-navigation',
    getState: () => (ref.isReady() ? ref.getRootState() : null),
    dispatch: (action) => ref.dispatch(action),
    subscribe(cb) {
      const emit = (action?: unknown) => cb(ref.isReady() ? ref.getRootState() : null, action);
      const off = ref.addListener('state', () => emit());
      // The container may not be ready yet when registered; publish once it is.
      const t = setTimeout(emit, 500);
      return () => {
        clearTimeout(t);
        off();
      };
    },
  };
}
