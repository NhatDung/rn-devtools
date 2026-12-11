import type { StoreAdapter } from './index';

/** Structural subset of @tanstack/react-query's QueryClient (v4/v5), so no dependency is needed. */
interface QueryClientLike {
  getQueryCache(): {
    getAll(): any[];
    find?(...args: any[]): any;
    subscribe(cb: (event?: any) => void): () => void;
  };
  getMutationCache(): { getAll(): any[]; subscribe(cb: () => void): () => void };
  invalidateQueries(filters?: any): unknown;
  refetchQueries(filters?: any): unknown;
  removeQueries(filters?: any): unknown;
  resetQueries(filters?: any): unknown;
}

/** Id the devtools React Query tab looks for. */
export const REACT_QUERY_STORE_ID = 'react-query';

function snapshot(client: QueryClientLike, fetchStarts: Map<string, number>) {
  const queries = client
    .getQueryCache()
    .getAll()
    .map((q: any) => ({
      hash: q.queryHash,
      key: q.queryKey,
      status: q.state.status,
      fetchStatus: q.state.fetchStatus,
      stale: typeof q.isStale === 'function' ? q.isStale() : false,
      active: typeof q.isActive === 'function' ? q.isActive() : false,
      observers: typeof q.getObserversCount === 'function' ? q.getObserversCount() : 0,
      fetchStartedAt: fetchStarts.get(q.queryHash) ?? null,
      dataUpdatedAt: q.state.dataUpdatedAt,
      errorUpdatedAt: q.state.errorUpdatedAt,
      failureCount: q.state.fetchFailureCount ?? 0,
      invalidated: !!q.state.isInvalidated,
      data: q.state.data,
      error: q.state.error ? { message: String(q.state.error.message ?? q.state.error), raw: q.state.error } : null,
    }));
  const mutations = client
    .getMutationCache()
    .getAll()
    .map((m: any, i: number) => ({
      id: m.mutationId ?? i,
      key: m.options?.mutationKey ?? null,
      status: m.state.status,
      variables: m.state.variables,
      data: m.state.data,
      error: m.state.error ? { message: String(m.state.error.message ?? m.state.error) } : null,
      submittedAt: m.state.submittedAt,
    }));
  return { queries, mutations };
}

/**
 * React Query adapter (read-only state, actions via dispatch):
 * {type:'refetch'|'invalidate'|'remove'|'reset', hash?} — omit hash to target every query.
 */
export function reactQueryAdapter(client: QueryClientLike): StoreAdapter {
  // Query objects don't record when a fetch began; the tool uses it to match network requests to a query.
  const fetchStarts = new Map<string, number>();
  const byHash = (hash?: string) => (hash ? { predicate: (q: any) => q.queryHash === hash } : undefined);
  return {
    id: REACT_QUERY_STORE_ID,
    library: 'react-query',
    getState: () => snapshot(client, fetchStarts),
    dispatch(action: any) {
      const f = byHash(action?.hash);
      switch (action?.type) {
        case 'refetch': client.refetchQueries(f); break;
        case 'invalidate': client.invalidateQueries(f); break;
        case 'remove': client.removeQueries(f); break;
        case 'reset': client.resetQueries(f); break;
        default: throw new Error(`rndt: unknown react-query action "${action?.type}"`);
      }
    },
    subscribe(cb) {
      // Cache events are bursty; coalesce them.
      let timer: ReturnType<typeof setTimeout> | undefined;
      const emit = () => {
        clearTimeout(timer);
        timer = setTimeout(() => cb(snapshot(client, fetchStarts)), 150);
      };
      const offQ = client.getQueryCache().subscribe((e: any) => {
        if (e?.type === 'updated' && e.action?.type === 'fetch') fetchStarts.set(e.query.queryHash, Date.now());
        emit();
      });
      const offM = client.getMutationCache().subscribe(emit);
      return () => {
        clearTimeout(timer);
        offQ();
        offM();
      };
    },
  };
}
