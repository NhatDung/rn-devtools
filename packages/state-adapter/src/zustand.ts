import type { StoreAdapter } from './index';

interface ZustandStore {
  getState(): unknown;
  setState(partial: unknown, replace?: boolean): void;
  subscribe(listener: (state: unknown, prev: unknown) => void): () => void;
}

export function zustandAdapter(id: string, store: ZustandStore): StoreAdapter {
  return {
    id,
    library: 'zustand',
    getState: () => store.getState(),
    replaceState: (state) => store.setState(state, true),
    setPath(path, value) {
      // Zustand state is a flat-merge object, so a path edit is a partial update of the top key.
      const [head, ...rest] = path;
      const cur: any = store.getState();
      const next = rest.length
        ? { [head]: rest.reduceRight((acc, k) => ({ [k]: acc }), value as any) }
        : { [head]: value };
      store.setState(rest.length ? deepMerge(cur, next) : next);
    },
    subscribe: (cb) => store.subscribe((state) => cb(state)),
  };
}

function deepMerge(a: any, b: any): any {
  if (b === null || typeof b !== 'object' || Array.isArray(b)) return b;
  const out: any = { ...a };
  for (const k of Object.keys(b)) out[k] = deepMerge(a?.[k], b[k]);
  return out;
}
