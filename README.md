# RN DevTools

A native macOS debugger for React Native (Hermes) apps. The core is written in Rust (Chrome DevTools Protocol client, network capture, state injection) and the UI is SwiftUI, connected through [UniFFI](https://github.com/mozilla/uniffi-rs). It also exposes a local **MCP server** so AI agents can read everything you see.

> Tested with React Native 0.76 (Hermes, Metro on `:8081`, iOS simulator), React Navigation 6, React Query v4 and Zustand. Not affiliated with Meta.

## Features

| Tab             | What it does                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| --------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Network**     | Live request list (middle-truncated URLs, status, size, time). Detail tabs: Headers / Request / Response with a JSON tree. Copy as URL, cURL, headers or bodies.                                                                                                                                                                                                                                                                                                                                                                                            |
| **State**       | Inspect, search and edit Zustand / Redux stores. Changed values are highlighted, double-click edits a leaf, with a JSON editor, history, and set-path / dispatch actions.                                                                                                                                                                                                                                                                                                                                                                                   |
| **Navigation**  | React Navigation state, route tree, current screen and breadcrumb, params, navigate / go back, history. Resolves the screen's source file from the registered tree and opens it in VS Code.                                                                                                                                                                                                                                                                                                                                                                 |
| **React Query** | Queries and mutations with status, data, observers and request URL (matched to the Network tab). Refetch / invalidate / remove / reset. Disabled when the adapter isn't registered.                                                                                                                                                                                                                                                                                                                                                                         |
| **Performance** | JS heap over time (polled via CDP, no app changes) with a Collect garbage button. With `performanceAdapter()` registered: JS FPS, worst frame and event-loop lag charts. **Frame timings and screenshots**: Record / Stop captures native frame durations (bar chart with 16.7 / 33 ms lines, FPS, p50/p95/max, janky, frozen and dropped counts) and a screenshot filmstrip; click a bar or thumbnail for the large screenshot. Needs RN with Fusebox Tracing (stable in 0.89). Frames arrive in one batch when you stop; recordings auto-stop after 60 s. |
| **Components**  | React component tree (built on demand, up to 5000 nodes) with search; selecting a node shows props, state, hooks, context and source. Needs `reactAdapter()`.                                                                                                                                                                                                                                                                                                                                                                                               |
| **Renders**     | Re-render counts per component (10 s / 60 s / all window), self render time when React profiling is available, wasted renders and the last reason (props: keys, state, hooks, context, parent). Needs `reactAdapter()`.                                                                                                                                                                                                                                                                                                                                     |
| **Console**     | App console output with levels, JSON lines rendered as a tree.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |

Also:

- Auto-connect and auto-reconnect to the last runtime, including after a reload.
- Duplicate-runtime handling: _Detect active runtime_ and an _Other runtimes_ menu.
- Large-data handling: batched updates, lazy tree rendering, capped history.
- Copy anywhere: select text in rows, right-click for Copy key, value or path, or use _Select text_ / _Copy all_.
- **Agent menu (MCP)**: see [AI agents](#ai-agents-mcp).

## Compared with React Native DevTools

RN DevTools is a companion, not a replacement: it covers app-level data (state, navigation, queries) and AI-agent access, while React Native DevTools remains the tool for breakpoints and deep profiling. Both can be connected at once on RN 0.85+ (Metro supports multiple CDP connections); on older versions Metro allows one debugger per device.

| Capability                                                          | RN DevTools (this app)                                                                           | React Native DevTools (built in)                         |
| ------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------ | -------------------------------------------------------- | --- |
| Console output                                                      | Yes, levels, JSON tree, symbolicated stacks. No REPL.                                            | Yes, with an evaluation prompt                           |
| Breakpoints, stepping, Sources                                      | No                                                                                               | Yes                                                      |
| Network inspector                                                   | Yes: filters, HAR export, cURL copy, body cache. Needs a runtime with native `Network.*` events. | Yes (stable from 0.83)                                   |
| Request mocking / throttling                                        | No                                                                                               | Throttling in the Performance panel only                 |
| App state (Zustand / Redux): view, edit, history, diff, time travel | **Yes**                                                                                          | No                                                       |
| React Navigation tree, params, navigate                             | **Yes**                                                                                          | No                                                       |
| React Query cache and actions                                       | **Yes**                                                                                          | No                                                       |
| React component tree and props                                      | Yes (needs `reactAdapter()`, tree capped at 5000 nodes)                                          | Yes, full React DevTools Components panel                |
| Re-render counts and reasons                                        | Basic counts per component (needs `reactAdapter()`)                                              | Full React Profiler with flame graph                     | .   |
| JS heap over time                                                   | Yes, plus Collect garbage                                                                        | Memory panel with heap snapshots and allocation tracking |
| JS FPS and event-loop lag                                           | Yes (needs `performanceAdapter()`)                                                               | Via performance traces                                   |
| Native frame timings and screenshots                                | Yes, record then view (needs RN with Fusebox Tracing, stable in 0.89)                            | Yes, in the Performance panel (0.89)                     |
| CPU profile, flame chart, React Scheduler tracks                    | No                                                                                               | Yes (Performance panel, 0.83+)                           |
| AI agent access (MCP) to all captured data                          | **Yes**, local MCP server with redaction and write gating                                        | No                                                       |
| Open from the app's dev menu / `j`                                  | Yes, with `@rndt/metro-launcher`                                                                 | Default                                                  |
| Platforms                                                           | macOS only                                                                                       | macOS, Windows, Linux                                    |
| Maturity                                                            | Early; tested on RN 0.76                                                                         | Maintained by Meta, ships with React Native              |

Practical split: use React Native DevTools to pause code, profile CPU or memory and read the full React Profiler. Use RN DevTools to watch and edit state, navigation and queries, export HAR, record frame timings, and let an AI agent read all of it.

## Requirements

- macOS 14+
- Xcode (Swift 6) and its command line tools
- Rust (stable) via [rustup](https://rustup.rs) or Homebrew
- Node 18+ (only for the in-app adapter typecheck)

## Build and run

```bash
git clone https://github.com/NhatDung/rn-devtools.git
cd rn-devtools

# Builds the Rust FFI, generates Swift bindings and the XCFramework (needed once, and after any Rust change)
./scripts/build-xcframework.sh

# Builds the Swift app and bundles build/RN DevTools.app
./scripts/bundle-app.sh
open "build/RN DevTools.app"
```

If you only change Swift code, re-run `./scripts/bundle-app.sh`. Use `cd swift && swift build` for a quick compile check.

`build-xcframework.sh` builds every installed macOS Rust target and patches the objects' minimum macOS version to 14.0 (matching `Package.swift`), so the linker emits no version warnings. With only one target (e.g. Homebrew Rust, arm64 only) the app is single-arch. For a universal app (Apple Silicon + Intel), use rustup, run `rustup target add aarch64-apple-darwin x86_64-apple-darwin` and re-run the scripts: the library is merged with `lipo` and `bundle-app.sh` builds with `--arch arm64 --arch x86_64`.

CI (`.github/workflows/ci.yml`) runs tests, the xcframework build, a release Swift build and the adapter typecheck. Pushing a `v*` tag runs `release.yml`, which uploads a zipped universal app to the GitHub release.

## Usage

1. Start your app and Metro (`npx react-native start`).
2. Open RN DevTools. It lists Hermes runtimes from Metro and connects automatically. Otherwise choose **Targets → Detect active runtime**.
3. Network and Console work immediately.

> Metro allows **one debugger per device**. Close the built-in React Native DevTools (`j`), Flipper and other debuggers first.

### Enabling State, Navigation, React Query and Performance FPS

These tabs need a tiny dev-only adapter inside your app.

1. Copy `packages/state-adapter/src` into your app (e.g. `src/devtools/`), or add it as a local package.
2. Register stores in a dev-only file imported once at startup:

```ts
import {
  registerStore,
  zustandAdapter,
  navigationAdapter,
  reactQueryAdapter,
  performanceAdapter,
  reactAdapter,
} from "./devtools";

if (__DEV__) {
  registerStore(zustandAdapter("bound", useBoundStore));
  registerStore(navigationAdapter(navigationRef)); // createNavigationContainerRef()
  registerStore(reactQueryAdapter(queryClient));
  registerStore(performanceAdapter()); // JS FPS and event-loop lag (heap needs no adapter)
  reactAdapter(); // registers react-tree + react-renders itself; needs the React DevTools hook (dev builds)
  // Redux: registerStore(reduxAdapter('main', store)) and wrap your root reducer with withRndtReplace
}
```

The adapter talks to the debugger via a Hermes runtime binding, so it adds no network server to your app.

### Open DevTools from the app menu

The app registers the `rndevtools://` URL scheme. To make the in-app dev menu's "Open DevTools" (and `j` in the Metro terminal) open RN DevTools instead of React Native DevTools, wrap your Metro config:

```js
const {
  withRNDevTools,
} = require("/path/to/rn-devtools/packages/metro-launcher");
module.exports = withRNDevTools(
  mergeConfig(getDefaultConfig(__dirname), config),
);
```

macOS only. If RN DevTools can't be launched, Metro falls back to React Native DevTools. Set `RNDT_LAUNCHER=0` to disable.

### Navigation source file

Click **Choose project…** in the Navigation tab and pick your app's repository. Screens are resolved from the live navigator tree to `<Screen name component>` declarations, and can be opened in VS Code, Finder or copied.

## AI agents (MCP)

RN DevTools runs a local MCP server (loopback only) at:

```
http://127.0.0.1:9230/mcp
```

Open the **Agent** toolbar menu to copy the URL, a JSON config, or a Claude Code command.

```bash
# Claude Code
claude mcp add --transport http rn-devtools http://127.0.0.1:9230/mcp
```

```json
{
  "mcpServers": {
    "rn-devtools": { "type": "http", "url": "http://127.0.0.1:9230/mcp" }
  }
}
```

For GitHub Copilot CLI or VS Code, add the same HTTP server URL through their MCP settings (see their docs for the config location).

| Tool                                              | Purpose                                                                                                        |
| ------------------------------------------------- | -------------------------------------------------------------------------------------------------------------- |
| `status`                                          | Connection state, registered stores (call first)                                                               |
| `list_requests` / `get_request`                   | Network requests, with filters, headers and bodies                                                             |
| `list_stores` / `get_state` / `get_state_history` | State stores, optional dotted path                                                                             |
| `get_state_diff`                                  | Read-only diff between two states (history index, `previous`, `current`); redacts secret keys, capped output   |
| `get_navigation`                                  | Raw React Navigation state                                                                                     |
| `get_react_query`                                 | Query / mutation cache, filter by key                                                                          |
| `get_component_tree`                              | React component tree (nested or flat), filter by name, depth and limit                                         |
| `get_component_props`                             | Props, state, hooks, context and source of one component by id or name (secrets redacted)                      |
| `get_render_stats`                                | Re-render counts, timings and reasons per component, sortable                                                  |
| `get_performance`                                 | JS heap samples, plus JS FPS and event-loop lag when `performanceAdapter` is registered                        |
| `get_frame_timings`                               | Summary and worst frames (`worst`, default 20, max 200) of the last frame recording, no images                 |
| `get_frame_screenshot`                            | Base64 screenshot for one frame (`seq`); downscaled to JPEG (about 1280 px) when the encoded size exceeds 1 MB |
| `start_frame_recording` / `stop_frame_recording`  | **Write**: record frames and screenshots. Disabled until you enable **Allow agent writes**                     |
| `get_console`                                     | Console logs, filter by level or text                                                                          |
| `explain_error`                                   | Read-only debugging bundle for a console error (see below)                                                     |
| `set_state_path`                                  | **Write** a state value. Disabled until you enable **Allow agent writes**                                      |

**Symbolication:** error stacks are mapped to original sources via Metro's `POST /symbolicate` (batched, cached). In Console, expanding an error's **Stack** symbolicates it lazily; project frames come first (click to open in VS Code when a project root is set), `node_modules` frames are grouped. `get_console` and `explain_error` return symbolicated stacks with a `symbolicated` flag, falling back to the raw stack if Metro is unreachable, has no matching map, or takes over ~2s. Local `.map` parsing is not implemented.

`explain_error` returns the error (timestamp, message, stack), nearby console lines, network requests around it (failed first, then in-flight, then recent), the focused route, React Query errors, and recent state actions. Defaults to the newest error; `errorIndex` (0 = newest), `messageContains`, `windowSeconds` (network, default 10, 1-60) and `nearbySeconds` (console, default 5, 0-30) narrow it, and `matchCount` reports how many errors matched. Values under authorization/cookie/token/api-key/password keys and matching URL query params are redacted; request headers and bodies are omitted. Each text is capped at 4000 chars, lists at 25-50 items, and the whole output at 100 KB (`truncated` is set when anything was dropped). Missing data is `null` or empty, with reasons in `notes`.

The same tools are available as plain JSON: `GET /api/<tool>?arg=value` (for example `/api/list_requests?status=5xx&limit=10`).

**Security:** the server binds to loopback, rejects requests carrying an `Origin` header (so web pages can't reach it), and is read-only unless you opt in. Captured data can contain tokens and personal data, so only connect agents you trust.

## Project layout

```
crates/core          CDP client, discovery, network, state, console, supervisor (Rust)
crates/ffi           UniFFI bindings and the Devtools object
swift/Sources/RNDevTools   SwiftUI app (views, model, agent server, source index)
packages/state-adapter     In-app adapters: zustand, redux, navigation, react-query, performance
scripts              build-xcframework.sh, bundle-app.sh, make-icon.swift
assets               App icon sources
```

Generated files (`generated/`, `swift/RndtFFI.xcframework`, `swift/Sources/RndtCore/rndt_ffi.swift`, `build/`) are git-ignored; `build-xcframework.sh` recreates them.

## Troubleshooting

- **"Connect failed" / nothing connects**: another debugger holds the device. Close it, then Refresh.
- **Several `React Native Bridge` entries**: use _Detect active runtime_; stale ones are leftovers from reloads.
- **Performance tab shows heap only**: register `performanceAdapter()` for FPS and lag. UI-thread FPS isn't measured (it needs a native module).
- **Frame recording fails or "needs RN with Fusebox Tracing"**: frame timings need an RN version with the Tracing domain (stable in 0.89; earlier behind `fuseboxFrameRecordingEnabled`; older versions such as 0.76 don't have it). Only one Tracing session can exist, and Metro allows one debugger per device, so close React Native DevTools or other debuggers first. Recording and screenshots add overhead to the app, so treat absolute numbers as approximate.
- **State tab empty**: the adapter isn't registered, or the app hasn't reloaded since you added it.
- **Linker warnings about macOS version**: harmless; the Rust library is built with a newer deployment target than the Swift package.
- **Port 9230 busy**: set `defaults write <bundle id> rndt.agentPort <port>` and relaunch.
- **Old Dock icon**: macOS caches icons; run `killall Dock`.

## Contributing

Issues and PRs welcome. Please run `cargo test`, `cargo clippy`, and `cd swift && swift build` before opening a PR.

## License

MIT, see [LICENSE](LICENSE).

---
