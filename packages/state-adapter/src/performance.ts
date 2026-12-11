import type { StoreAdapter } from './index';

export const PERFORMANCE_STORE_ID = 'performance';

export interface PerfSample {
  /** Epoch ms at the end of the interval. */
  t: number;
  /** JS frames per second (requestAnimationFrame callbacks). */
  fps: number;
  /** Worst gap between frames in the interval, ms. */
  maxFrameMs: number;
  /** Event-loop lag: how late a 100ms timer fired, worst in the interval. */
  lagMs: number;
}

const WINDOW = 120;

/** Samples JS-thread frame rate and event-loop lag once a second. Read-only. */
export function performanceAdapter(): StoreAdapter {
  const samples: PerfSample[] = [];
  return {
    id: PERFORMANCE_STORE_ID,
    library: 'performance',
    getState: () => ({ samples, latest: samples[samples.length - 1] ?? null }),
    subscribe(cb) {
      const g = globalThis as any;
      const raf: ((f: () => void) => number) | undefined = g.requestAnimationFrame;
      let frames = 0;
      let lastFrame = Date.now();
      let maxFrame = 0;
      let maxLag = 0;
      let rafId = 0;
      let stopped = false;

      const tick = () => {
        if (stopped) return;
        const now = Date.now();
        frames++;
        maxFrame = Math.max(maxFrame, now - lastFrame);
        lastFrame = now;
        rafId = raf!(tick);
      };
      if (raf) rafId = raf(tick);

      let expected = Date.now() + 100;
      const lag = setInterval(() => {
        const now = Date.now();
        maxLag = Math.max(maxLag, now - expected);
        expected = now + 100;
      }, 100);

      let windowStart = Date.now();
      const report = setInterval(() => {
        const now = Date.now();
        const secs = Math.max(0.001, (now - windowStart) / 1000);
        samples.push({ t: now, fps: Math.round(frames / secs), maxFrameMs: maxFrame, lagMs: Math.max(0, maxLag) });
        if (samples.length > WINDOW) samples.shift();
        frames = 0;
        maxFrame = 0;
        maxLag = 0;
        windowStart = now;
        cb({ samples, latest: samples[samples.length - 1] });
      }, 1000);

      return () => {
        stopped = true;
        clearInterval(lag);
        clearInterval(report);
        const caf = g.cancelAnimationFrame;
        if (caf) caf(rafId);
      };
    },
  };
}
