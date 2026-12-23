# Changelog

All notable changes to **Tern Trajectory** (`trajectory`) are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-23

### Added

- **Session-Aware Run Switcher & Title Alignment**:
  - Resolves Tern Session, Tab (`tab_name`), Pane (`pane_title`), `tab_pos`, and repository metadata (`repo_name`) so run titles match Tern's tab bar 1:1 instead of showing mismatched OSC/chat titles.
  - Groups runs by Tern Session in the switcher dropdown, defaulting to `Current · <Session>` sorted stably by tab position, with one-click `Show other sessions` (`s`) toggle.
  - Displays current `Session`, `Repo`, and original `pane_title` context in the left panel.
- **Beside Split & Follow Focused Mode**:
  - Added palette command **Open Trajectory Map (Beside)** (`plugin.trajectory.open-beside`) and hover-widget `Beside` button to open a 45% right split with **`Follow`** (`a`) enabled by default, automatically following whichever agent pane is focused.
  - Adaptive narrow-pane layout (`< 72` cols) stacks the full-width DAG canvas above the Execution Plan / Outcomes section and trims footer/overlay chrome to prevent overlap.
- **On-Demand Surface Capture**:
  - Clicking an uncaptured agent in the switcher triggers immediate capture via `tern-trajectory://capture?pane=<id>`.

### Changed

- **Zero-Redraw Pure-CSS Node Selection**:
  - Moved active node selection styling from SVG regeneration to CSS (`.tm-hit-box.sel`), eliminating disk reads, reducer passes, SVG rebuilds, and `cx:blob` uploads when clicking nodes, stepping with `j`/`k`, or using `Prev`/`Next`.
  - Switching `TB`/`LR` layout now reuses the in-memory graph without re-reading disk state.
- **Zero-Write Idle Capture & Semantic Hashing**:
  - Excluded `updated_at` timestamps from run/index SHA-256 content hashes and added two-level hash short-circuiting in `host.luau` so unchanged runs trigger zero disk writes and zero re-renders.
  - When no `trajectory.map` block is open, `window.luau` drops to a 3s metadata-only cycle (zero `surface()` / `transcript()` reads and zero disk writes) while keeping the status bar and hover widget live.

## [0.1.0] - 2026-12-13

### Added

- **Pure Luau Tern Plugin (`schema = 1`, zero build / zero external processes)**:
  - Host half (`host.luau`) defining the native `trajectory.map` block, `TRAJ_*` spawn environment injection, and passive shell command fallback hooks.
  - Window half (`window.luau`) providing passive live capture of Tern `omp` and ACP agent surfaces, palette commands (`⌘⌥⇧M`), `tern-trajectory://` link router, and `*.traj.jsonl` file route.
- **Full-Tab Two-Column Workspace**:
  - Left pane displaying live progress bar, agent facts, phased `Execution Plan` checklist, `Outcome Summary`, `Verifications`, and `Files Changed`.
  - Right dot-grid canvas rendering a theme-aware layered DAG SVG (`layout_svg.luau`, `reducer.luau`, `schema.luau`) with `TB`/`LR` orientation, `Plan`/`All`/`Dec` filters, consecutive read folding, and optional `Steps` table.
- **Distinct User Message Nodes**:
  - Preserves every user prompt turn across filter modes and renders them as coral speech-bubble cards with dashed frames and turn-separator edges.
- **Direct Clickable Canvas & Floating Detail Sheet**:
  - Pixel-aligned 1:1 node hit-boxes inside `.sf-img-over` with native `hovercard` previews.
  - Right-hand inset floating glass `overlay` sheet showing decision rationale, connected DAG edge jumps, folded step traces, code diffs, and wrapped output.
  - Disables fullscreen image zoom on canvas clicks; smoothly shifts the canvas left when the detail sheet opens and updates details in place without close/reopen wobble when switching nodes.
- **Status Bar & Whiteboard Integration**:
  - Zero-config clickable `tern.chrome.status` segment plus optional `trajectory/trajectory` hover-card status widget.
  - One-click export of trajectory DAGs to native Tern Whiteboard tabs.
- **External Trace Support & Demo**:
  - Sample `examples/sample.traj.jsonl` external trace and interactive `1+3+1` parallel DAG demo simulation.
- **Repository Infrastructure**:
  - MIT `LICENSE`, `.editorconfig`, `.gitignore`, GitHub issue/PR templates, zero-build GitHub Actions CI (`ci.yml`), and tag-driven GitHub Release packaging workflow (`release.yml`).

[Unreleased]: https://github.com/nanyuantingfeng/tern-trajectory/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/nanyuantingfeng/tern-trajectory/compare/dc90429...v0.2.0
[0.1.0]: https://github.com/nanyuantingfeng/tern-trajectory/releases/tag/v0.1.0
