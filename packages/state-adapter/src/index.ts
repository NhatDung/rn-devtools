import { diffSerialized } from './diff';

declare const __DEV__: boolean | undefined;

export interface StoreAdapter {
  id: string;
  library: string;
  getState(): unknown;
  /** Replace the whole state. Omit to make the store read-only for full replacement. */
  replaceState?(state: unknown): void;
  /** Set a value at a path. Omit (together with the others) for a read-only store. */
  setPath?(path: string[], value: unknown): void;
  dispatch?(action: unknown): void;
  subscribe(cb: (state: unknown, action?: unknown) => void): () => void;
}

type Send = (msg: unknown) => void;

interface StoreEntry {
  adapter: StoreAdapter;
  unsubscribe: () => void;
  /** Last sequence number sent for this store; every state message carries the next one. */
  seq: number;
  /** Last serialized state the tool has, i.e. the diff baseline. Undefined until a full message was sent. */
  base: unknown;
  baseSize: number;
  sinceFull: number;
  /** Latest unsent change; state is serialized only when the throttle timer fires. */
  pending?: { state: unknown; action: unknown; count: number };
  timer?: ReturnType<typeof setTimeout>;
}

interface Registry {
  stores: Map<string, StoreEntry>;
  announce(): void;
  resync(id: string): void;
  getState(id: string): unknown;
  setPath(id: string, path: string[], value: unknown): void;
  replaceState(id: string, state: unknown): void;
  dispatch(id: string, action: unknown): void;
}

const isDev = typeof __DEV__ === 'undefined' ? true : !!__DEV__;
const g = globalThis as any;

// Cycle-safe JSON with tagged non-JSON values so the tool can round-trip them.
export function serialize(value: unknown): unknown {
  return serializeSized(value).value;
}

function serializeSized(value: unknown): { value: unknown; size: number } {
  const seen = new WeakSet<object>();
  const json =
    JSON.stringify(value, (_k, v) => {
      if (typeof v === 'function') return { $t: 'function' };
      if (typeof v === 'bigint') return { $t: 'bigint', v: v.toString() };
      if (v instanceof Date) return { $t: 'date', v: v.toISOString() };
      if (v instanceof Map) return { $t: 'map', v: Array.from(v.entries()) };
      if (v instanceof Set) return { $t: 'set', v: Array.from(v.values()) };
      if (v && typeof v === 'object') {
        if (seen.has(v)) return { $t: 'circular' };
        seen.add(v);
      }
      return v;
    }) ?? 'null';
  return { value: JSON.parse(json), size: json.length };
}

function sendRaw(payload: string) {
  const binding = g.__rndt_send as ((payload: string) => void) | undefined;
  binding?.(payload);
}

function send(msg: unknown) {
  sendRaw(JSON.stringify(msg));
}

/** Minimum spacing between messages of one store; bursts coalesce into one trailing message. */
const THROTTLE_MS = 100;
const CHECKPOINT_EVERY = 100;
/** A patch bigger than this fraction of the full snapshot is not worth sending. */
const MAX_PATCH_RATIO = 0.5;

/** Sends the whole state and makes it the diff baseline. */
function sendFull(
  e: StoreEntry,
  type: 'snapshot' | 'update',
  state: unknown,
  size: number,
  action?: unknown,
  coalesced?: number,
) {
  e.seq += 1;
  e.base = state;
  e.baseSize = size;
  e.sinceFull = 0;
  const msg: Record<string, unknown> = { type, store: e.adapter.id, seq: e.seq, state };
  if (type === 'update') msg.action = action ?? null;
  if (coalesced && coalesced > 1) msg.coalesced = coalesced;
  send(msg);
}

function cancelPending(e: StoreEntry) {
  if (e.timer !== undefined) clearTimeout(e.timer);
  e.timer = undefined;
  e.pending = undefined;
}

function sendFullSnapshot(e: StoreEntry) {
  cancelPending(e);
  const { value, size } = serializeSized(e.adapter.getState());
  sendFull(e, 'snapshot', value, size);
}

/** Queues a change; the latest state wins and the last action is kept. */
function sendChange(e: StoreEntry, state: unknown, action: unknown) {
  e.pending = { state, action, count: (e.pending?.count ?? 0) + 1 };
  if (e.timer !== undefined) return;
  e.timer = setTimeout(() => flushPending(e), THROTTLE_MS);
}

function flushPending(e: StoreEntry) {
  const p = e.pending;
  e.timer = undefined;
  e.pending = undefined;
  if (!p) return;
  sendChangeNow(e, p.state, p.action, p.count);
}

function sendChangeNow(e: StoreEntry, state: unknown, action: unknown, count: number) {
  const { value, size } = serializeSized(state);
  const ops = e.base === undefined || e.sinceFull + 1 >= CHECKPOINT_EVERY ? null : diffSerialized(e.base, value);
  if (ops) {
    const payload = JSON.stringify({
      type: 'patch',
      store: e.adapter.id,
      seq: e.seq + 1,
      baseSeq: e.seq,
      action: action ?? null,
      ops,
      ...(count > 1 ? { coalesced: count } : {}),
    });
    if (payload.length <= size * MAX_PATCH_RATIO) {
      e.seq += 1;
      e.base = value;
      e.baseSize = size;
      e.sinceFull += 1;
      sendRaw(payload);
      return;
    }
  }
  sendFull(e, 'update', value, size, action, count);
}

function setIn(obj: any, path: string[], value: unknown): any {
  if (path.length === 0) return value;
  const [head, ...rest] = path;
  const base = Array.isArray(obj) ? [...obj] : { ...(obj ?? {}) };
  base[head] = setIn(base[head], rest, value);
  return base;
}

function createRegistry(): Registry {
  const stores: Registry['stores'] = new Map();
  const need = (id: string) => {
    const s = stores.get(id);
    if (!s) throw new Error(`rndt: unknown store "${id}"`);
    return s.adapter;
  };
  return {
    stores,
    announce() {
      stores.forEach((entry) => {
        const { adapter } = entry;
        send({
          type: 'register',
          store: adapter.id,
          library: adapter.library,
          writable: !!(adapter.setPath || adapter.replaceState),
        });
        sendFullSnapshot(entry);
      });
    },
    resync(id) {
      const e = stores.get(id);
      if (!e) throw new Error(`rndt: unknown store "${id}"`);
      sendFullSnapshot(e);
    },
    getState: (id) => serialize(need(id).getState()),
    setPath(id, path, value) {
      const a = need(id);
      if (a.setPath) return a.setPath(path, value);
      if (a.replaceState) return a.replaceState(setIn(a.getState(), path, value));
      throw new Error(`rndt: store "${id}" is read-only`);
    },
    replaceState(id, state) {
      const a = need(id);
      if (!a.replaceState) throw new Error(`rndt: store "${id}" does not support replaceState`);
      a.replaceState(state);
    },
    dispatch(id, action) {
      const a = need(id);
      if (!a.dispatch) throw new Error(`rndt: store "${id}" does not support dispatch`);
      a.dispatch(action);
    },
  };
}

function registry(): Registry {
  return (g.__RNDT__ ??= createRegistry());
}

/** Registers a store with the devtools. No-op outside development builds. */
export function registerStore(adapter: StoreAdapter): () => void {
  if (!isDev) return () => {};
  const reg = registry();
  const prev = reg.stores.get(adapter.id);
  if (prev) {
    cancelPending(prev);
    prev.unsubscribe();
  }
  const entry: StoreEntry = { adapter, unsubscribe: () => {}, seq: 0, base: undefined, baseSize: 0, sinceFull: 0 };
  const unsubscribe = adapter.subscribe((state, action) => sendChange(entry, state, action));
  entry.unsubscribe = unsubscribe;
  reg.stores.set(adapter.id, entry);
  reg.announce();
  return () => {
    unsubscribe();
    cancelPending(entry);
    if (reg.stores.get(adapter.id) === entry) reg.stores.delete(adapter.id);
  };
}

export { zustandAdapter } from './zustand';
export { reduxAdapter, withRndtReplace } from './redux';
export { navigationAdapter, NAVIGATION_STORE_ID } from './navigation';
export { reactQueryAdapter, REACT_QUERY_STORE_ID } from './reactQuery';
export { performanceAdapter, PERFORMANCE_STORE_ID } from './performance';
export { reactAdapter, reactAdapters, REACT_RENDERS_STORE_ID, REACT_TREE_STORE_ID } from './react';
