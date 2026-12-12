# Changelog

All notable changes to **Tern Trajectory** (`trajectory`) are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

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

[Unreleased]: https://github.com/nanyuantingfeng/tern-trajectory/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/nanyuantingfeng/tern-trajectory/releases/tag/v0.1.0
