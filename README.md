# Tern Trajectory (`trajectory`)

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Tern Plugin: Schema 1](https://img.shields.io/badge/Tern%20Plugin-Schema%201-0ea5e9)](https://docs.stencil.so/tern/)
[![Pure Luau · Zero Build](https://img.shields.io/badge/Pure%20Luau-Zero%20Build-10b981)](https://luau.org/)
[![CI](https://github.com/nanyuantingfeng/tern-trajectory/actions/workflows/ci.yml/badge.svg)](https://github.com/nanyuantingfeng/tern-trajectory/actions/workflows/ci.yml)

A native, read-only, zero-dependency Luau plugin for [Tern](https://docs.stencil.so/tern/) that visualizes live AI coding-agent trajectories as interactive DAGs alongside execution plans, key decision points, and outcomes.

No compilation, no external runtime, and no background sidecar — install straight from GitHub and Tern runs it natively in its embedded Luau VMs.

---

## Features

- **Passive Live Capture (Strictly Read-Only)**: Observes active Tern `omp` and ACP agent panes via `cx.session:surface(pane)`, falls back to shell command hooks (`command_started` / `command_finished`), and ingests external `*.traj.jsonl` traces. Never writes to agent panes or interferes with agent execution.
- **Full-Tab & Beside Split Workspaces**: Opens in a new tab (`⌘⌥⇧M` or status bar click) or beside the active agent (`Open Trajectory Map (Beside)` with **`Follow`** mode auto-tracking the focused pane):
  - **Left pane (25%)**: Live progress bar, Session / Repo / Agent metadata, phased `Execution Plan` checklist, `Outcome Summary`, `Verifications`, and `Files Changed`.
  - **Right pane (75%)**: Dot-grid interactive canvas rendering a theme-aware SVG DAG (light/dark reactive via Tern CSS variables). Narrow splits automatically stack the full-width canvas above the plan panel.
- **Session-Aligned Run Switcher**: Run titles match Tern's tab bar 1:1, defaulting to the current Tern Session in stable tab order with one-click expansion to other sessions (`s`).
- **Distinct User Message Nodes**: Multi-turn user prompts are retained across all filter views (`Plan`, `All`, `Dec`) and rendered as speech-bubble cards with dashed outlines and Tern's `--ink-pen` user tint.
- **Clickable Canvas & Floating Detail Sheet**: Every SVG node carries a 1:1 pixel-aligned hit-box with a native `hovercard` preview. Clicking any node opens a right-hand floating glass `overlay` sheet (full rationale, connected DAG edge jumps, folded step trace, diff, and output):
  - Pure-CSS node selection updates the highlight ring and detail sheet **in place** with zero SVG rebuilds, zero disk IO, and zero flicker.
  - Opening the detail sheet smoothly shifts the canvas left to avoid covering nodes.
  - Clicking empty canvas space, `×`, or pressing `Esc` dismisses the sheet (fullscreen image zoom is disabled).
- **Zero-Write Idle Capture**: When no `trajectory.map` block is open, background capture runs in lightweight metadata-only mode with zero disk writes; semantic content hashing avoids redundant writes while open.
- **Status Bar & Hover Widget**:
  - Zero-config clickable status segment (`tern.chrome.status`) in `#widgetbar` beside `Projects`.
  - Optional dedicated widget (`trajectory/trajectory` via **Edit widgets…**) with progress ring/bar and rich hover card listing active agents with one-click **Map** / **Beside** / **Focus** actions.
- **Tern Whiteboard Export**: Export any trajectory DAG into a native Tern Whiteboard tab (`w` or palette command) for freehand annotation.
- **Built-In Interactive Demo**: Explore a multi-turn `1+3+1` parallel fan-out, approval gate, and rework cycle without needing an active agent.

---

## Requirements & Architecture

- **Tern**: Desktop (macOS / Linux / Windows) with Plugin SDK (`schema = 1`).
- **External binaries on `PATH`**: **None** (100% pure Luau; `git` is only needed by `tern plugin install` when installing from a Git URL).

### Plugin Halves & Package Layout

| File | Context / Role | Responsibility |
| --- | --- | --- |
| `plugin.toml` | Manifest (`schema = 1`, `id = "trajectory"`) | Declares block `trajectory.map`, `*.traj.jsonl` route, entries, and styles |
| `host.luau` | Host half (session daemon worker) | Implements `trajectory.map` block, SVG hit-boxes, floating detail overlay, `spawn` env injection, shell hooks |
| `window.luau` | Window half (UI thread) | Passive agent surface capture, status bar button & `trajectory` widget, palette commands, `tern-trajectory://` & `*.traj.jsonl` routes |
| `reducer.luau` | Shared module | Reduces raw events into topological DAG nodes, decision flags, read-folding groups, rework edges, and outcomes |
| `layout_svg.luau` | Shared module | Layered TB/LR DAG layout engine, theme-aware live SVG renderer, and Whiteboard export |
| `schema.luau` | Shared module | Event/graph types, status normalization, and formatting helpers |
| `styles.css` | Global sheet (scoped to `plugin.trajectory.map`) | Full-tab layout, 1:1 clickable hit-box overlay, canvas shift transition, user-node SVG styling |
| `examples/sample.traj.jsonl` | Sample trace | Example external agent trace playable directly in Tern |

Runtime state is stored exclusively under `<state>/plugin-data/trajectory/` (`runs/`, `ingest/`, `whiteboard-export.json`). Nothing is written inside the plugin package directory.

---

## Installation

### CLI (Recommended)

```sh
tern plugin install github.com/nanyuantingfeng/tern-trajectory
```

### Tern Preferences UI

Open **Preferences › Plugins › Install…** and enter:

```text
github.com/nanyuantingfeng/tern-trajectory
```

### Updating, Disabling & Removing

```sh
# Update to the latest commit on main
tern plugin install github.com/nanyuantingfeng/tern-trajectory --force

# Inspect loaded status and diagnostics
tern plugin list --json

# Remove installed copy (keeps <state>/plugin-data/trajectory/)
tern plugin remove trajectory
```

To keep the plugin installed but unloaded, toggle it off in **Preferences › Plugins** or add `"trajectory"` to `"plugins_disabled"` in `settings.json`.

### Remote Hosts

Because this plugin uses both halves:

- Install on the **remote host** (run `tern plugin install ...` inside a remote pane) so the host half serves `trajectory.map` blocks and `spawn` hooks for remote panes.
- Install on your **local machine** so the window half provides commands, keybindings, status bar chrome, and passive surface capture.

### iOS / iPadOS

1. Download `tern-trajectory-vX.Y.Z.zip` from [GitHub Releases](https://github.com/nanyuantingfeng/tern-trajectory/releases).
2. Unzip the `trajectory/` folder and copy it into **On My iPhone (or iPad) › Tern › Plugins** using the Files app.
3. Run **Reload plugins** in Tern (iOS executes the window half; blocks render from attached desktop/remote hosts).

---

## Usage

### Palette Commands & Shortcuts

| Command | Command ID | Shortcut | Behavior |
| --- | --- | --- | --- |
| **Open Trajectory Map** | `plugin.trajectory.open` | `⌘⌥⇧M` (`cmd+alt+shift+m`) | Opens the focused agent's trajectory (or latest run) in a new tab |
| **Open Trajectory Map (Beside)** | `plugin.trajectory.open-beside` | — | Opens a 45% right split beside the current agent with `Follow` enabled |
| **Open Trajectory Map (Demo 1+3+1)** | `plugin.trajectory.demo` | — | Opens the built-in multi-turn parallel DAG simulation in a new tab |
| **Export Focused Agent Trajectory to Whiteboard** | `plugin.trajectory.export-whiteboard` | — | Exports the focused agent's trajectory into a native Tern Whiteboard tab |

### Status Bar & Widget

- A live status pill (`Traj · Working`, `Traj · 4/5`, `Traj · 1 active`, etc.) appears automatically in Tern's status bar; click it to open the trajectory tab.
- To enable the hover-card widget with progress ring/bar and per-agent **Map** / **Focus** actions, run **Edit widgets…** from the command palette and add **Trajectory Map** (`trajectory/trajectory`).

### In-Block Navigation & Shortcuts

| Input | Action |
| --- | --- |
| **Click any node** | Open floating detail sheet (or switch details in place if already open) |
| **Hover any node** | Show quick native `hovercard` preview |
| **Click empty canvas** / `Esc` | Close floating detail sheet |
| `Enter` | Toggle floating detail sheet for selected node |
| `j` / `k` or Arrow keys | Step selection forward / backward through trajectory nodes |
| `s` | Toggle switcher scope between **Current Session** and **All Sessions** |
| `a` | Toggle **Follow** mode (auto-follow focused agent pane) |
| `p` | Toggle **Plan & Outcomes** vs **All** view |
| `d` | Toggle **Key Decisions Only** view |
| `f` | Toggle folding of consecutive read/search steps |
| `t` | Toggle bottom **Steps** table under the canvas |
| `l` | Toggle **Top-to-Bottom (`TB`)** / **Left-to-Right (`LR`)** layout |
| `g` | Focus the underlying live agent pane |
| `w` | Export current graph to Tern Whiteboard |
| `r` | Trigger immediate live capture sync |
| `Space` / `n` | Play/pause or step forward (in Demo mode) |

---

## External Agent & Custom JSONL Traces (`*.traj.jsonl`)

Any external agent or script can stream or export NDJSON trajectory events with zero coupling to Tern internals:

1. **Open any trace file directly**:
   ```sh
   tern open examples/sample.traj.jsonl
   ```
2. **Live ingest from any pane**: the host `spawn` hook automatically sets these environment variables in panes it spawns:
   - `TRAJ_DATA_DIR` — plugin data directory (`<state>/plugin-data/trajectory`)
   - `TRAJ_INGEST_DIR` — directory scanned for `*.jsonl` runs (`<state>/plugin-data/trajectory/ingest`)
   - `TRAJ_INGEST_FILE` — per-pane default file path (`$TRAJ_INGEST_DIR/pane-$TERN_PANE.traj.jsonl`)

Each line is a JSON object. An optional `run_meta` header sets run metadata, followed by node events:

```jsonl
{"kind":"run_meta","run_id":"ext-ci-fix","title":"External Agent · Fix Flaky CI","agent":"claude-code","model":"claude-sonnet"}
{"node_id":"p1","kind":"prompt","title":"Investigate flaky CI timeout","status":"done","took_ms":90}
{"node_id":"d1","parent_id":"p1","kind":"decision","title":"Fix connection pool leak","status":"done","rationale":"Keep-alive sockets were not released on abort."}
{"node_id":"e1","parent_id":"d1","kind":"edit","tool_name":"edit","title":"Release aborted sockets","target":"src/http/pool.ts","status":"done"}
{"node_id":"v1","parent_id":"e1","kind":"verify","tool_name":"bash","title":"Run stress test","status":"done","exit_code":0,"took_ms":4120}
```

Supported `kind` values: `run_meta`, `prompt`, `plan`, `explore`, `decision`, `edit`, `verify`, `subagent`, `gate`, `rework`, `reply`, `milestone`, `tool_call`. See [`examples/sample.traj.jsonl`](examples/sample.traj.jsonl) for a complete example.

---

## Local Development

Tern supports live reload directly from a local checkout via `tern plugin link`:

```sh
git clone https://github.com/nanyuantingfeng/tern-trajectory.git
cd tern-trajectory

# Load directly from this checkout (watches files and auto-reloads on save)
tern plugin link .

# Regenerate tern.d.luau for your installed Tern version (luau-lsp type-checking)
tern plugin types .

# Manually reload and verify status/CSS
tern plugin reload trajectory
tern plugin list --json
tern ctl css
```

To detach your dev checkout later:

```sh
tern plugin unlink trajectory
```

> **Note:** `tern plugin install` copies everything in the repository except `.git` into `<config>/plugins/trajectory` and watches it for changes. Keep large assets and runtime artifacts out of the repository.

---

## Trust & Security

Tern plugins execute with your user permissions. This plugin is intentionally designed to be transparent and passive:

- **Strictly read-only toward agents**: never calls `tern.pane.write`, `cx.agents:ask`, or `cx.agents:interrupt`.
- **No network requests or subprocesses**: does not call `tern.fetch` or `tern.process.*`.
- **Filesystem scope**: reads/writes only under `tern.plugin.data` (`<state>/plugin-data/trajectory/`) and reads user-opened `*.traj.jsonl` files.

---

## License

[MIT](LICENSE) © 2026 nanyuantingfeng
