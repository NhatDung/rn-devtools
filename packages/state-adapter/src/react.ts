import { registerStore } from './index';
import type { StoreAdapter } from './index';

declare const __DEV__: boolean | undefined;

export const REACT_RENDERS_STORE_ID = 'react-renders';
export const REACT_TREE_STORE_ID = 'react-tree';

const PERFORMED_WORK = 1;
const PROFILE_MODE = 2;
const MAX_ROWS = 500;
const MAX_NODES = 5000;
const MAX_DEPTH = 120;
const MAX_NAMES = 5000;
const COMMIT_VISIT_BUDGET = 50000;
const RENDERS_EMIT_MS = 500;
const TREE_PING_MS = 1000;
/** The tree is only built while the tool keeps pulling it. */
const DEMAND_MS = 120000;
const BUCKETS = 60;
const HOOK_RETRIES = 5;

type Fiber = any;

function getHook(): any {
  const h = (globalThis as any).__REACT_DEVTOOLS_GLOBAL_HOOK__;
  return h && typeof h.getFiberRoots === 'function' && h.renderers ? h : undefined;
}

// Fiber tags (React 17-19).
const COMPOSITE_TAGS = new Set([0, 1, 2, 11, 15, 17, 28]);
const HOST_TAGS = new Set([5, 26, 27]);
const RENDER_TAGS = new Set([0, 1, 2, 11, 15, 28]);

const nameCache = new WeakMap<object, string>();

function typeName(t: any): string | undefined {
  if (!t) return undefined;
  if (typeof t === 'function') return t.displayName || t.name || undefined;
  if (typeof t === 'object') return t.displayName || typeName(t.render) || typeName(t.type);
  return undefined;
}

function nameOf(f: Fiber): string {
  const t = f.type;
  const cacheable = t && (typeof t === 'object' || typeof t === 'function');
  if (cacheable) {
    const hit = nameCache.get(t);
    if (hit !== undefined) return hit;
  }
  let name: string;
  switch (f.tag) {
    case 5:
    case 26:
    case 27:
      name = typeof t === 'string' ? t : 'Host';
      break;
    case 11: {
      const inner = typeName(t?.render);
      name = t?.displayName || (inner ? `ForwardRef(${inner})` : 'ForwardRef');
      break;
    }
    case 15: {
      const inner = typeName(t);
      name = f.elementType?.displayName || (inner ? `Memo(${inner})` : 'Memo');
      break;
    }
    default:
      name = typeName(t) || 'Anonymous';
  }
  if (cacheable) nameCache.set(t, name);
  return name;
}

interface Rec {
  id: number;
  renders: number;
  epoch: number;
}

interface Stat {
  count: number;
  timed: number;
  sumMs: number;
  lastMs: number;
  maxMs: number;
  wasted: number;
  lastReason: string;
  lastAt: number;
  stamps: Int32Array;
  buckets: Uint32Array;
}

function shallowDiffKeys(a: any, b: any): string[] {
  const out: string[] = [];
  if (!a || !b || typeof a !== 'object' || typeof b !== 'object') return a === b ? out : ['(props)'];
  for (const k in b) if (a[k] !== b[k]) out.push(k);
  for (const k in a) if (!(k in b)) out.push(k);
  return out;
}

function isEffect(v: any): boolean {
  return !!v && typeof v === 'object' && 'create' in v && 'deps' in v;
}

function hooksChanged(f: Fiber, alt: Fiber): boolean {
  let a = f.memoizedState;
  let b = alt.memoizedState;
  while (a && b && typeof a === 'object' && typeof b === 'object') {
    if (a.memoizedState !== b.memoizedState) {
      if (a.queue != null) return true;
      const v = a.memoizedState;
      const stateless = isEffect(v) || Array.isArray(v) || (v && typeof v === 'object' && 'current' in v);
      if (!stateless) return true;
    }
    a = a.next;
    b = b.next;
  }
  return false;
}

function contextChanged(f: Fiber, alt: Fiber): boolean {
  let c = f.dependencies?.firstContext;
  let d = alt.dependencies?.firstContext;
  while (c && d) {
    if (c.memoizedValue !== d.memoizedValue) return true;
    c = c.next;
    d = d.next;
  }
  return false;
}

function reasonOf(f: Fiber, alt: Fiber | null): { reason: string; wasted: boolean } {
  if (!alt) return { reason: 'mount', wasted: false };
  const np = f.memoizedProps;
  const pp = alt.memoizedProps;
  if (np !== pp) {
    const keys = shallowDiffKeys(pp, np);
    if (keys.length) return { reason: `props: ${keys.slice(0, 5).join(',')}${keys.length > 5 ? ',…' : ''}`, wasted: false };
  }
  if (f.tag === 1) {
    if (f.memoizedState !== alt.memoizedState) return { reason: 'state', wasted: false };
  } else if (hooksChanged(f, alt)) {
    return { reason: 'hooks', wasted: false };
  }
  if (contextChanged(f, alt)) return { reason: 'context', wasted: false };
  if (np !== pp) return { reason: 'parent', wasted: true };
  return { reason: 'unknown', wasted: false };
}

function selfDuration(f: Fiber): number | undefined {
  if (typeof f.actualDuration !== 'number' || !(f.mode & PROFILE_MODE)) return undefined;
  let sum = 0;
  for (let c = f.child; c; c = c.sibling) if (typeof c.actualDuration === 'number') sum += c.actualDuration;
  return Math.max(0, f.actualDuration - sum);
}

// Bounded, cycle-safe snapshot of arbitrary props/state; React internals never leave the app.
function snap(v: any, depth: number, budget: { n: number }, seen: WeakSet<object>): unknown {
  if (budget.n-- <= 0) return { $t: 'truncated' };
  switch (typeof v) {
    case 'function':
      return { $t: 'function' };
    case 'string':
      return v.length > 500 ? `${v.slice(0, 500)}… (${v.length} chars)` : v;
    case 'bigint':
      return { $t: 'bigint', v: v.toString() };
    case 'symbol':
      return { $t: 'symbol', v: String(v) };
    case 'undefined':
      return { $t: 'undefined' };
    case 'object':
      break;
    default:
      return v;
  }
  if (v === null) return null;
  if (seen.has(v)) return { $t: 'circular' };
  if (v.$$typeof !== undefined) return { $t: 'element', type: typeName(v.type) ?? (typeof v.type === 'string' ? v.type : 'Element') };
  if (v._internalFiberInstanceHandleDEV !== undefined || v._nativeTag !== undefined || v._internalInstanceHandle !== undefined) {
    return { $t: 'native', tag: v._nativeTag ?? null };
  }
  if (v.tag !== undefined && v.return !== undefined && 'stateNode' in v) return { $t: 'fiber' };
  if (v instanceof Date) return { $t: 'date', v: isNaN(+v) ? null : v.toISOString() };
  if (depth <= 0) return { $t: 'truncated' };
  seen.add(v);
  let out: unknown;
  if (Array.isArray(v)) {
    const arr = v.slice(0, 50).map((x) => snap(x, depth - 1, budget, seen));
    if (v.length > 50) arr.push({ $t: 'truncated', more: v.length - 50 });
    out = arr;
  } else if (v instanceof Map) {
    out = { $t: 'map', v: Array.from(v.entries()).slice(0, 50).map(([k, x]) => [snap(k, depth - 1, budget, seen), snap(x, depth - 1, budget, seen)]) };
  } else if (v instanceof Set) {
    out = { $t: 'set', v: Array.from(v.values()).slice(0, 50).map((x) => snap(x, depth - 1, budget, seen)) };
  } else {
    const o: Record<string, unknown> = {};
    let i = 0;
    for (const k of Object.keys(v)) {
      if (i++ >= 60) {
        o.$more = Object.keys(v).length - 60;
        break;
      }
      let x: any;
      try {
        x = v[k];
      } catch {
        x = { $t: 'error' };
      }
      o[k] = snap(x, depth - 1, budget, seen);
    }
    out = o;
  }
  seen.delete(v);
  return out;
}

function snapshotValue(v: unknown, depth = 4): unknown {
  return snap(v, depth, { n: 1500 }, new WeakSet());
}

const STATELESS_HOOKS = new Set(['useContext', 'useDebugValue', 'use', 'useFormStatus']);

function hooksOf(f: Fiber): unknown[] {
  const out: unknown[] = [];
  let count = 0;
  for (let n = f.memoizedState; n && typeof n === 'object' && count < 100; n = n.next) count++;
  const labels: string[] | undefined = Array.isArray(f._debugHookTypes) ? f._debugHookTypes.filter((t: string) => !STATELESS_HOOKS.has(t)) : undefined;
  // Labels are only trusted when they line up one-to-one with the hook nodes.
  const types = labels && labels.length === count ? labels : undefined;
  let h = f.memoizedState;
  let i = 0;
  while (h && typeof h === 'object' && i < 100) {
    const v = h.memoizedState;
    let kind = types?.[i];
    let value: unknown;
    if (isEffect(v)) {
      kind ??= 'effect';
      value = { deps: snapshotValue(v.deps, 2) };
    } else if (kind === 'useMemo' || kind === 'useCallback' || (!kind && h.queue == null && Array.isArray(v) && v.length === 2)) {
      kind ??= 'memo';
      value = snapshotValue(Array.isArray(v) ? v[0] : v);
    } else {
      kind ??= h.queue != null ? 'state' : v && typeof v === 'object' && 'current' in v ? 'ref' : 'hook';
      value = snapshotValue(v);
    }
    out.push({ i, kind, value });
    h = h.next;
    i++;
  }
  return out;
}

function contextsOf(f: Fiber): unknown[] {
  const out: unknown[] = [];
  for (let c = f.dependencies?.firstContext, n = 0; c && n < 20; c = c.next, n++) {
    out.push({ name: c.context?.displayName ?? c.context?._debugLabel ?? 'Context', value: snapshotValue(c.memoizedValue) });
  }
  return out;
}

function sourceOf(f: Fiber): unknown {
  const s = f._debugSource ?? f.type?.__source;
  return s && s.fileName ? { file: String(s.fileName), line: s.lineNumber ?? null, column: s.columnNumber ?? null } : null;
}

type Listener = () => void;

class Engine {
  hook: any;
  refs = 0;
  active = false;
  original: any;
  wrapped: any;
  listeners = new Set<Listener>();
  recs = new WeakMap<object, Rec>();
  nextId = 1;
  epoch = 0;
  stats = new Map<string, Stat>();
  commits = 0;
  totalRenders = 0;
  startedAt = Date.now();
  durations = false;
  windowSeconds = 10;
  selectedId: number | null = null;
  selectedRev = 0;
  includeHost = false;
  lastDemand = 0;
  nodeCount = 0;

  attach(hook: any) {
    this.refs++;
    this.active = true;
    if (this.wrapped && this.hook === hook) return;
    this.hook = hook;
    this.original = hook.onCommitFiberRoot;
    const self = this;
    const wrapped = function (this: any, ...args: any[]) {
      try {
        return typeof self.original === 'function' ? self.original.apply(this, args) : undefined;
      } finally {
        if (self.active) {
          try {
            self.onCommit(args[1]);
          } catch {}
        }
      }
    };
    this.wrapped = wrapped;
    hook.onCommitFiberRoot = wrapped;
  }

  // The wrapper stays installed as a passthrough; unhooking could break wrappers layered on top of it.
  detach() {
    if (--this.refs > 0) return;
    this.active = false;
  }

  recFor(f: Fiber): Rec {
    let r = this.recs.get(f);
    const alt = f.alternate;
    if (!r && alt) r = this.recs.get(alt);
    if (!r) r = { id: this.nextId++, renders: 0, epoch: this.epoch };
    this.recs.set(f, r);
    if (alt) this.recs.set(alt, r);
    return r;
  }

  notify() {
    this.listeners.forEach((l) => l());
  }

  reset() {
    this.epoch++;
    this.stats.clear();
    this.totalRenders = 0;
    this.commits = 0;
    this.startedAt = Date.now();
    this.selectedRev++;
    this.notify();
  }

  onCommit(root: any) {
    const cur = root?.current;
    if (!cur) return;
    this.commits++;
    const nowMs = Date.now();
    const sec = Math.floor(nowMs / 1000);
    const stack: Fiber[] = [cur];
    let visited = 0;
    while (stack.length) {
      const f = stack.pop()!;
      if (++visited > COMMIT_VISIT_BUDGET) break;
      const alt = f.alternate;
      if (RENDER_TAGS.has(f.tag) && (alt === null || (f.flags & PERFORMED_WORK) !== 0)) this.record(f, alt, nowMs, sec);
      const child = f.child;
      // Equal child pointers mean React reused the whole subtree untouched.
      if (!child || (alt !== null && alt.child === child)) continue;
      for (let c = child; c; c = c.sibling) stack.push(c);
    }
    this.notify();
  }

  record(f: Fiber, alt: Fiber | null, nowMs: number, sec: number) {
    const rec = this.recFor(f);
    if (rec.epoch !== this.epoch) {
      rec.epoch = this.epoch;
      rec.renders = 0;
    }
    rec.renders++;
    if (rec.id === this.selectedId) this.selectedRev++;
    this.totalRenders++;

    const name = nameOf(f);
    let s = this.stats.get(name);
    if (!s) {
      if (this.stats.size >= MAX_NAMES) return;
      s = { count: 0, timed: 0, sumMs: 0, lastMs: 0, maxMs: 0, wasted: 0, lastReason: '', lastAt: 0, stamps: new Int32Array(BUCKETS), buckets: new Uint32Array(BUCKETS) };
      this.stats.set(name, s);
    }
    s.count++;
    s.lastAt = nowMs;
    const b = sec % BUCKETS;
    if (s.stamps[b] !== sec) {
      s.stamps[b] = sec;
      s.buckets[b] = 0;
    }
    s.buckets[b]++;
    const { reason, wasted } = reasonOf(f, alt);
    s.lastReason = reason;
    if (wasted) s.wasted++;
    const ms = selfDuration(f);
    if (ms !== undefined) {
      this.durations = true;
      s.timed++;
      s.sumMs += ms;
      s.lastMs = ms;
      if (ms > s.maxMs) s.maxMs = ms;
    }
  }

  windowCount(s: Stat, nowSec: number): number {
    if (this.windowSeconds <= 0) return s.count;
    let n = 0;
    for (let i = 0; i < this.windowSeconds; i++) {
      const sec = nowSec - i;
      const b = sec % BUCKETS;
      if (s.stamps[b] === sec) n += s.buckets[b];
    }
    return n;
  }

  hasRecent(): boolean {
    if (this.windowSeconds <= 0) return false;
    const nowSec = Math.floor(Date.now() / 1000);
    for (const s of this.stats.values()) if (this.windowCount(s, nowSec) > 0) return true;
    return false;
  }

  rendersState() {
    const nowSec = Math.floor(Date.now() / 1000);
    const all: any[] = [];
    this.stats.forEach((s, name) => {
      all.push({
        name,
        count: s.count,
        windowCount: this.windowCount(s, nowSec),
        lastMs: s.timed ? round(s.lastMs) : null,
        meanMs: s.timed ? round(s.sumMs / s.timed) : null,
        maxMs: s.timed ? round(s.maxMs) : null,
        wasted: s.wasted,
        lastReason: s.lastReason,
        lastAt: s.lastAt,
      });
    });
    // Union of the leaders per sort key so every sort in the UI/MCP sees its own top rows, idle components included.
    const picked = new Set<any>();
    const top = (n: number, key: (r: any) => number) => {
      all.slice().sort((a, b) => key(b) - key(a)).slice(0, n).forEach((r) => picked.add(r));
    };
    top(200, (r) => r.windowCount * 1e9 + r.count);
    top(200, (r) => r.count);
    top(100, (r) => r.maxMs ?? -1);
    top(100, (r) => r.meanMs ?? -1);
    const rows = Array.from(picked).slice(0, MAX_ROWS);
    rows.sort((a, b) => b.windowCount - a.windowCount || b.count - a.count);
    return {
      profiling: this.durations,
      window: this.windowSeconds,
      commits: this.commits,
      totalRenders: this.totalRenders,
      components: this.stats.size,
      shown: rows.length,
      truncated: all.length > rows.length,
      startedAt: this.startedAt,
      rows,
    };
  }

  demanded(): boolean {
    return Date.now() - this.lastDemand < DEMAND_MS;
  }

  ping() {
    return { version: this.commits, nodeCount: this.nodeCount, selectedRev: this.selectedRev, enabled: this.demanded() };
  }

  isCurrent(f: Fiber): boolean {
    let top = f;
    while (top.return) top = top.return;
    const root = top.stateNode;
    return !!root && root.current === top;
  }

  buildTree() {
    const hook = this.hook;
    const nodes: any[] = [];
    const index = new Map<number, Fiber>();
    let truncated = false;
    const roots: Fiber[] = [];
    hook.renderers.forEach((_r: any, id: number) => {
      const set = hook.getFiberRoots(id);
      if (set) set.forEach((root: any) => root.current && roots.push(root.current));
    });
    const stack: { f: Fiber; parent: number; depth: number }[] = [];
    for (let i = roots.length - 1; i >= 0; i--) stack.push({ f: roots[i], parent: -1, depth: 0 });
    while (stack.length) {
      const { f, parent, depth } = stack.pop()!;
      let p = parent;
      let d = depth;
      const composite = COMPOSITE_TAGS.has(f.tag);
      if (composite || (this.includeHost && HOST_TAGS.has(f.tag))) {
        if (nodes.length >= MAX_NODES) {
          truncated = true;
          break;
        }
        if (d > MAX_DEPTH) {
          truncated = true;
          continue;
        }
        const rec = this.recFor(f);
        nodes.push({
          id: rec.id,
          parent: p,
          name: nameOf(f),
          key: f.key ?? null,
          kind: composite ? 'composite' : 'host',
          depth: d,
          renders: rec.epoch === this.epoch ? rec.renders : 0,
        });
        index.set(rec.id, f);
        p = rec.id;
        d++;
      }
      if (f.tag === 6) continue;
      const kids: Fiber[] = [];
      for (let c = f.child; c; c = c.sibling) kids.push(c);
      for (let i = kids.length - 1; i >= 0; i--) stack.push({ f: kids[i], parent: p, depth: d });
    }
    this.nodeCount = nodes.length;
    return { nodes, index, truncated };
  }

  treeState() {
    if (!this.demanded()) return { ...this.ping(), nodes: null };
    this.lastDemand = Date.now();
    const { nodes, index, truncated } = this.buildTree();
    const out: Record<string, unknown> = { ...this.ping(), truncated, includeHost: this.includeHost, selectedId: this.selectedId, nodes };
    if (this.selectedId !== null) {
      const found = index.get(this.selectedId);
      if (!found) {
        out.selected = { id: this.selectedId, missing: true };
      } else {
        const f = this.isCurrent(found) || !found.alternate ? found : found.alternate;
        const isClass = f.tag === 1;
        out.selected = {
          id: this.selectedId,
          name: nameOf(f),
          kind: HOST_TAGS.has(f.tag) ? 'host' : 'composite',
          key: f.key ?? null,
          renders: nodes.find((n) => n.id === this.selectedId)?.renders ?? 0,
          props: snapshotValue(f.memoizedProps),
          state: isClass ? snapshotValue(f.memoizedState) : null,
          hooks: isClass || HOST_TAGS.has(f.tag) ? [] : hooksOf(f),
          context: contextsOf(f),
          source: sourceOf(f),
        };
      }
    }
    return out;
  }

  dispatch(action: any) {
    const type = action?.type;
    if (type === 'select') {
      this.selectedId = typeof action.id === 'number' ? action.id : null;
      this.selectedRev++;
      this.lastDemand = Date.now();
    } else if (type === 'reset') {
      this.reset();
    } else if (type === 'window') {
      const s = Number(action.seconds);
      this.windowSeconds = s > 0 ? Math.min(BUCKETS, Math.floor(s)) : 0;
    } else if (type === 'refresh' || type === 'enable') {
      this.lastDemand = Date.now();
    } else if (type === 'config') {
      if (typeof action.includeHost === 'boolean') this.includeHost = action.includeHost;
      this.lastDemand = Date.now();
    }
    this.notify();
  }
}

function round(n: number): number {
  return Math.round(n * 100) / 100;
}

const engine = new Engine();

function throttled(ms: number, fn: () => void) {
  let timer: ReturnType<typeof setTimeout> | undefined;
  return {
    poke() {
      if (timer === undefined) {
        timer = setTimeout(() => {
          timer = undefined;
          fn();
        }, ms);
      }
    },
    cancel() {
      if (timer !== undefined) clearTimeout(timer);
      timer = undefined;
    },
  };
}

/** Both react stores. Throws if the React DevTools global hook is missing. */
export function reactAdapters(): StoreAdapter[] {
  const hook = getHook();
  if (!hook) throw new Error('rndt: __REACT_DEVTOOLS_GLOBAL_HOOK__ not found');
  const guard = (action: unknown) => engine.dispatch(action);
  return [
    {
      id: REACT_RENDERS_STORE_ID,
      library: 'react',
      getState: () => engine.rendersState(),
      dispatch: guard,
      subscribe(cb) {
        engine.attach(hook);
        let decay: ReturnType<typeof setTimeout> | undefined;
        // Window counts shrink while the app is idle, so keep re-emitting (1/s) until every window is empty.
        const armDecay = () => {
          if (decay !== undefined || !engine.hasRecent()) return;
          decay = setTimeout(() => {
            decay = undefined;
            cb(engine.rendersState());
            armDecay();
          }, 1000);
        };
        const t = throttled(RENDERS_EMIT_MS, () => {
          cb(engine.rendersState());
          armDecay();
        });
        const l = () => t.poke();
        engine.listeners.add(l);
        return () => {
          engine.listeners.delete(l);
          t.cancel();
          if (decay !== undefined) clearTimeout(decay);
          engine.detach();
        };
      },
    },
    {
      id: REACT_TREE_STORE_ID,
      library: 'react',
      getState: () => engine.treeState(),
      dispatch: guard,
      subscribe(cb) {
        engine.attach(hook);
        let last = -1;
        let lastSel = -1;
        const t = throttled(TREE_PING_MS, () => {
          if (engine.commits === last && engine.selectedRev === lastSel) return;
          last = engine.commits;
          lastSel = engine.selectedRev;
          cb(engine.ping());
        });
        const l = () => t.poke();
        engine.listeners.add(l);
        return () => {
          engine.listeners.delete(l);
          t.cancel();
          engine.detach();
        };
      },
    },
  ];
}

/**
 * Registers the `react-renders` and `react-tree` stores (re-render counts, component tree and props inspection).
 * No-op outside development builds or without the React DevTools global hook; a late hook is retried at startup.
 */
export function reactAdapter(): () => void {
  const dev = typeof __DEV__ === 'undefined' ? true : !!__DEV__;
  if (!dev) return () => {};
  let cancelled = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let offs: (() => void)[] = [];
  const attempt = (n: number) => {
    if (cancelled) return;
    if (getHook()) {
      offs = reactAdapters().map((a) => registerStore(a));
    } else if (n < HOOK_RETRIES) {
      timer = setTimeout(() => attempt(n + 1), 500 * 2 ** n);
    }
  };
  attempt(0);
  return () => {
    cancelled = true;
    if (timer !== undefined) clearTimeout(timer);
    offs.forEach((o) => o());
    offs = [];
  };
}
