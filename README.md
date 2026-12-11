# RN DevTools

A native macOS debugger for React Native (Hermes) apps. The core is written in Rust (Chrome DevTools Protocol client, network capture, state injection) and the UI is SwiftUI, connected through [UniFFI](https://github.com/mozilla/uniffi-rs). It also exposes a local **MCP server** so AI agents can read everything you see.

> Tested with React Native 0.76 (Hermes, Metro on `:8081`, iOS simulator), React Navigation 6, React Query v4 and Zustand. Not affiliated with Meta.

## Features

| Tab | What it does |
| --- | --- |
| **Network** | Live request list (middle-truncated URLs, status, size, time). Detail tabs: Headers / Request / Response with a JSON tree. Copy as URL, cURL, headers or bodies. |
| **State** | Inspect, search and edit Zustand / Redux stores. Changed values are highlighted, double-click edits a leaf, with a JSON editor, history, and set-path / dispatch actions. |
| **Navigation** | React Navigation state, route tree, current screen and breadcrumb, params, navigate / go back, history. Resolves the screen's source file from the registered tree and opens it in VS Code. |
| **React Query** | Queries and mutations with status, data, observers and request URL (matched to the Network tab). Refetch / invalidate / remove / reset. Disabled when the adapter isn't registered. |
| **Performance** | JS heap over time (polled via CDP, no app changes) with a Collect garbage button. With `performanceAdapter()` registered: JS FPS, worst frame and event-loop lag charts. |
| **Components** | React component tree (built on demand, up to 5000 nodes) with search; selecting a node shows props, state, hooks, context and source. Needs `reactAdapter()`. |
| **Renders** | Re-render counts per component (10 s / 60 s / all window), self render time when React profiling is available, wasted renders and the last reason (props: keys, state, hooks, context, parent). Needs `reactAdapter()`. |
| **Console** | App console output with levels, JSON lines rendered as a tree. |

Also:

- Auto-connect and auto-reconnect to the last runtime, including after a reload.
- Duplicate-runtime handling: *Detect active runtime* and an *Other runtimes* menu.
- Large-data handling: batched updates, lazy tree rendering, capped history.
- Copy anywhere: select text in rows, right-click for Copy key, value or path, or use *Select text* / *Copy all*.
- **Agent menu (MCP)**: see [AI agents](#ai-agents-mcp).

## Requirements

- macOS 14+
- Xcode (Swift 6) and its command line tools
- Rust (stable) via [rustup](https://rustup.rs) or Homebrew
- Node 18+ (only for the in-app adapter typecheck)

## Build and run

```bash
git clone https://github.com/<you>/rn-devtools.git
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
import { registerStore, zustandAdapter, navigationAdapter, reactQueryAdapter, performanceAdapter, reactAdapter } from './devtools';

if (__DEV__) {
  registerStore(zustandAdapter('bound', useBoundStore));
  registerStore(navigationAdapter(navigationRef));      // createNavigationContainerRef()
  registerStore(reactQueryAdapter(queryClient));
  registerStore(performanceAdapter());                  // JS FPS and event-loop lag (heap needs no adapter)
  reactAdapter();                                       // registers react-tree + react-renders itself; needs the React DevTools hook (dev builds)
  // Redux: registerStore(reduxAdapter('main', store)) and wrap your root reducer with withRndtReplace
}
```

The adapter talks to the debugger via a Hermes runtime binding, so it adds no network server to your app.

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
{ "mcpServers": { "rn-devtools": { "type": "http", "url": "http://127.0.0.1:9230/mcp" } } }
```

For GitHub Copilot CLI or VS Code, add the same HTTP server URL through their MCP settings (see their docs for the config location).

| Tool | Purpose |
| --- | --- |
| `status` | Connection state, registered stores (call first) |
| `list_requests` / `get_request` | Network requests, with filters, headers and bodies |
| `list_stores` / `get_state` / `get_state_history` | State stores, optional dotted path |
| `get_state_diff` | Read-only diff between two states (history index, `previous`, `current`); redacts secret keys, capped output |
| `get_navigation` | Raw React Navigation state |
| `get_react_query` | Query / mutation cache, filter by key |
| `get_component_tree` | React component tree (nested or flat), filter by name, depth and limit |
| `get_component_props` | Props, state, hooks, context and source of one component by id or name (secrets redacted) |
| `get_render_stats` | Re-render counts, timings and reasons per component, sortable |
| `get_performance` | JS heap samples, plus JS FPS and event-loop lag when `performanceAdapter` is registered |
| `get_console` | Console logs, filter by level or text |
| `explain_error` | Read-only debugging bundle for a console error (see below) |
| `set_state_path` | **Write** a state value. Disabled until you enable **Allow agent writes** |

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
- **Several `React Native Bridge` entries**: use *Detect active runtime*; stale ones are leftovers from reloads.
- **Performance tab shows heap only**: register `performanceAdapter()` for FPS and lag. UI-thread FPS isn't measured (it needs a native module).
- **State tab empty**: the adapter isn't registered, or the app hasn't reloaded since you added it.
- **Linker warnings about macOS version**: harmless; the Rust library is built with a newer deployment target than the Swift package.
- **Port 9230 busy**: set `defaults write <bundle id> rndt.agentPort <port>` and relaunch.
- **Old Dock icon**: macOS caches icons; run `killall Dock`.

## Contributing

Issues and PRs welcome. Please run `cargo test`, `cargo clippy`, and `cd swift && swift build` before opening a PR.

## License

MIT, see [LICENSE](LICENSE).

---

## Publishing to GitHub

```bash
cd rn-devtools

# 1. Add a license and confirm secrets and build output are ignored
#    (create LICENSE, e.g. MIT, with your name)
cat .gitignore                 # must include target, build, generated, node_modules, swift/.build

# 2. Commit
git init -b main               # skip if already a repo
git add .
git status                     # review: no build/, target/, node_modules/
git commit -m "Initial commit: RN DevTools"

# 3. Create the repo and push (GitHub CLI)
gh repo create rn-devtools --public --source=. --remote=origin --push
#    or, without gh:
#    git remote add origin git@github.com:<you>/rn-devtools.git && git push -u origin main
```

Then, on GitHub:

1. Add topics: `react-native`, `devtools`, `rust`, `swiftui`, `mcp`, `hermes`.
2. Add a screenshot to `docs/` and reference it at the top of this README.
3. Optional release: zip the app and attach it.
   ```bash
   ./scripts/build-xcframework.sh && ./scripts/bundle-app.sh
   ditto -c -k --keepParent "build/RN DevTools.app" RN-DevTools.zip
   gh release create v0.1.0 RN-DevTools.zip --title "v0.1.0" --notes "First release"
   ```
   The app is unsigned: users must right-click → Open the first time, or you can sign and notarize it with an Apple Developer ID (`codesign`, `xcrun notarytool`).
4. Optional CI (macOS runner): `.github/workflows/ci.yml` running `cargo test`, `./scripts/build-xcframework.sh` and `cd swift && swift build`.
5. Do not commit anything from your private app (for example FWD_Cube_Frontend code, URLs or tokens captured in logs or screenshots).
