export type PatchOp =
  | { op: 'add'; path: string; value: unknown }
  | { op: 'replace'; path: string; value: unknown }
  | { op: 'remove'; path: string };

export interface DiffLimits {
  /** Max nodes visited before giving up. */
  maxVisits: number;
  /** Max ops emitted before giving up. */
  maxOps: number;
}

export const DEFAULT_LIMITS: DiffLimits = { maxVisits: 50_000, maxOps: 500 };

const esc = (k: string) => k.replace(/~/g, '~0').replace(/\//g, '~1');

const isTagged = (v: any) => v !== null && typeof v === 'object' && !Array.isArray(v) && typeof v.$t === 'string';

const has = (o: object, k: string) => Object.prototype.hasOwnProperty.call(o, k);

class Abort extends Error {}

/**
 * Diffs two serialized (JSON-only) values into JSON-Patch-like ops with RFC 6901 paths.
 * Tagged `$t` values are atomic; arrays only get per-index ops when the length is unchanged.
 * Returns null when the work budget is exceeded so the caller can send a full snapshot.
 */
export function diffSerialized(base: unknown, next: unknown, limits: DiffLimits = DEFAULT_LIMITS): PatchOp[] | null {
  const ops: PatchOp[] = [];
  let visits = 0;

  const push = (op: PatchOp) => {
    if (ops.push(op) > limits.maxOps) throw new Abort();
  };
  const tick = () => {
    if (++visits > limits.maxVisits) throw new Abort();
  };

  const equal = (a: any, b: any): boolean => {
    tick();
    if (a === b) return true;
    if (a === null || b === null || typeof a !== 'object' || typeof b !== 'object') return false;
    if (Array.isArray(a) !== Array.isArray(b)) return false;
    if (Array.isArray(a)) {
      if (a.length !== b.length) return false;
      for (let i = 0; i < a.length; i++) if (!equal(a[i], b[i])) return false;
      return true;
    }
    const ka = Object.keys(a);
    if (ka.length !== Object.keys(b).length) return false;
    for (const k of ka) if (!has(b, k) || !equal(a[k], b[k])) return false;
    return true;
  };

  const walk = (a: any, b: any, path: string) => {
    tick();
    if (a === b) return;
    const ao = a !== null && typeof a === 'object';
    const bo = b !== null && typeof b === 'object';
    if (!ao || !bo || Array.isArray(a) !== Array.isArray(b) || isTagged(a) || isTagged(b)) {
      if (ao && bo && isTagged(a) && isTagged(b) && equal(a, b)) return;
      push({ op: 'replace', path, value: b });
      return;
    }
    if (Array.isArray(a)) {
      if (a.length !== b.length) return push({ op: 'replace', path, value: b });
      for (let i = 0; i < a.length; i++) walk(a[i], b[i], `${path}/${i}`);
      return;
    }
    for (const k of Object.keys(a)) {
      if (!has(b, k)) push({ op: 'remove', path: `${path}/${esc(k)}` });
    }
    for (const k of Object.keys(b)) {
      if (!has(a, k)) push({ op: 'add', path: `${path}/${esc(k)}`, value: b[k] });
      else walk(a[k], b[k], `${path}/${esc(k)}`);
    }
  };

  try {
    walk(base, next, '');
  } catch (e) {
    if (e instanceof Abort) return null;
    throw e;
  }
  return ops;
}

/** Reference applier (the Swift side mirrors this); mutates and returns the document. */
export function applyOps(doc: any, ops: PatchOp[]): any {
  for (const o of ops) {
    if (o.path === '') {
      if (o.op === 'remove') throw new Error('cannot remove root');
      doc = o.value;
      continue;
    }
    const parts = o.path.split('/').slice(1).map((p) => p.replace(/~1/g, '/').replace(/~0/g, '~'));
    let parent = doc;
    for (let i = 0; i < parts.length - 1; i++) {
      parent = parent?.[parts[i]];
      if (parent === null || typeof parent !== 'object') throw new Error(`missing parent for ${o.path}`);
    }
    const key = parts[parts.length - 1];
    if (o.op === 'remove') {
      if (Array.isArray(parent) || !has(parent, key)) throw new Error(`bad remove ${o.path}`);
      delete parent[key];
    } else if (Array.isArray(parent)) {
      if (o.op !== 'replace' || !(Number(key) < parent.length)) throw new Error(`bad array op ${o.path}`);
      parent[Number(key)] = o.value;
    } else {
      if ((o.op === 'replace') !== has(parent, key)) throw new Error(`bad ${o.op} ${o.path}`);
      parent[key] = o.value;
    }
  }
  return doc;
}
