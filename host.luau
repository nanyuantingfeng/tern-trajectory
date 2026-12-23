--!strict
-- Trajectory Map — Host Half (pure native Tern Luau plugin, strictly read-only).
-- Architecture:
--   - Full-tab 2-column workspace: Left (25%) Execution Plan & Outcomes | Right (75%) Clickable Live SVG DAG Canvas
--   - Every node on the SVG canvas has a pixel-aligned interactive hit-box inside `.sf-img-over`
--     with native `hovercard` preview and `click` action (disables full-screen image zoom!).
--   - Clicking any node opens a native floating `overlay` sheet in `layer` with full node details,
--     decision rationale, edge jumps, folded steps `trace`, diff & output (Esc / × / click outside closes).

local schema = require("./schema")
local reducer = require("./reducer")
local layout_svg = require("./layout_svg")

local ui = tern.ui

type RunRecord = schema.RunRecord
type RunIndexEntry = schema.RunIndexEntry
type TrajectoryEvent = schema.TrajectoryEvent
type TrajectoryGraph = schema.TrajectoryGraph
type TrajectoryNode = schema.TrajectoryNode
type TrajectoryEdge = schema.TrajectoryEdge

local RUNS_DIR = tern.plugin.data .. "/runs"
local INGEST_DIR = tern.plugin.data .. "/ingest"
local INDEX_FILE = RUNS_DIR .. "/index.json"
local POLL_MS = 850
local DEMO_TICK_MS = 1250

local function ensure_dirs()
	pcall(tern.fs.mkdir, tern.plugin.data)
	pcall(tern.fs.mkdir, RUNS_DIR)
	pcall(tern.fs.mkdir, INGEST_DIR)
end

ensure_dirs()

local function read_json_file(path: string, max_bytes: number?): any
	if not tern.fs.exists(path) then
		return nil
	end
	local ok, raw = pcall(tern.fs.read, path, max_bytes or (2 * 1024 * 1024))
	if not ok or type(raw) ~= "string" or raw == "" then
		return nil
	end
	local dok, parsed = pcall(tern.json.decode, raw)
	if not dok then
		return nil
	end
	return parsed
end

local function read_jsonl_run(path: string): RunRecord?
	if not tern.fs.exists(path) then
		return nil
	end
	local ok, raw = pcall(tern.fs.read, path, 2 * 1024 * 1024)
	if not ok or type(raw) ~= "string" then
		return nil
	end
	local events: { TrajectoryEvent } = {}
	local title = schema.short_path(path)
	local run_id = "jsonl:" .. tern.sha256(path):sub(1, 10)
	local agent_name: string? = "external-jsonl"
	local model_name: string? = nil
	local cwd: string? = nil
	local last_state: "idle" | "working" | "waiting_input" | "done" | "error" | "exited" = "done"

	for line in string.gmatch(raw, "[^\r\n]+") do
		local trimmed = string.gsub(line, "^%s+", "")
		if trimmed ~= "" and string.sub(trimmed, 1, 1) == "{" then
			local dok, obj = pcall(tern.json.decode, trimmed)
			if dok and type(obj) == "table" then
				local ev = obj :: TrajectoryEvent
				if ev.run_id and ev.run_id ~= "" then
					run_id = ev.run_id
				end
				if ev.kind == "run_meta" then
					if schema.as_str(obj.title) then
						title = obj.title
					end
					agent_name = schema.as_str(obj.agent) or agent_name
					model_name = schema.as_str(obj.model) or model_name
					cwd = schema.as_str(obj.cwd) or cwd
				else
					table.insert(events, ev)
					local st = schema.normalize_status(ev.status)
					if st == "running" then
						last_state = "working"
					elseif st == "waiting" then
						last_state = "waiting_input"
					elseif st == "error" then
						last_state = "error"
					end
				end
			end
		end
	end

	if #events == 0 then
		return nil
	end

	return {
		run_id = run_id,
		title = title,
		source = "jsonl",
		pane = nil,
		cwd = cwd,
		agent = agent_name,
		model = model_name,
		state = last_state,
		updated_at = math.floor(tern.now()),
		events = events,
	}
end

-- In-memory shell fallback event store (Tier 4)
local shell_runs: { [number]: { title: string, cwd: string?, events: { TrajectoryEvent }, updated_at: number } } = {}

local function shell_run_for(pane: number): { title: string, cwd: string?, events: { TrajectoryEvent }, updated_at: number }
	local r = shell_runs[pane]
	if not r then
		r = {
			title = "Shell pane " .. tostring(pane),
			cwd = nil,
			events = {},
			updated_at = math.floor(tern.now()),
		}
		shell_runs[pane] = r
	end
	return r
end

type IndexSnapshot = {
	raw_hash: string,
	runs: { RunIndexEntry },
	current_session_id: number?,
	current_session_name: string?,
	focused_pane: number?,
	last_agent_pane: number?,
	map_sessions: { [string]: number },
}

local function read_index_raw(): (string?, string)
	if not tern.fs.exists(INDEX_FILE) then
		return nil, ""
	end
	local ok, raw = pcall(tern.fs.read, INDEX_FILE, 512 * 1024)
	if not ok or type(raw) ~= "string" or raw == "" then
		return nil, ""
	end
	return raw, tern.sha256(raw)
end

local function decode_index_snapshot(raw: string?, raw_hash: string): IndexSnapshot
	local empty: IndexSnapshot = {
		raw_hash = raw_hash,
		runs = {},
		current_session_id = nil,
		current_session_name = nil,
		focused_pane = nil,
		last_agent_pane = nil,
		map_sessions = {},
	}
	if not raw or raw == "" then
		return empty
	end
	local dok, parsed = pcall(tern.json.decode, raw)
	if not dok or type(parsed) ~= "table" then
		return empty
	end

	local entries: { RunIndexEntry } = {}
	if type(parsed.runs) == "table" then
		for _, item in parsed.runs do
			if type(item) == "table" and type(item.run_id) == "string" and type(item.file) == "string" then
				table.insert(entries, item :: RunIndexEntry)
			end
		end
	end

	local map_sessions: { [string]: number } = {}
	if type(parsed.map_sessions) == "table" then
		for k, v in parsed.map_sessions do
			if type(k) == "string" and type(v) == "number" then
				map_sessions[k] = v
			end
		end
	end

	return {
		raw_hash = raw_hash,
		runs = entries,
		current_session_id = schema.as_num(parsed.current_session_id),
		current_session_name = schema.as_str(parsed.current_session_name),
		focused_pane = schema.as_num(parsed.focused_pane),
		last_agent_pane = schema.as_num(parsed.last_agent_pane),
		map_sessions = map_sessions,
	}
end

local function open_window_action(cx: BlockCx, path: string, win: string?)
	local url = "tern-trajectory://" .. path
	if win then
		cx:open(url, { window = win })
	else
		cx:open(url)
	end
end

local function list_ingest_files(): { string }
	local ok, names = pcall(tern.fs.list, INGEST_DIR)
	if not ok or type(names) ~= "table" then
		return {}
	end
	local paths: { string } = {}
	for _, name in names do
		if string.match(name, "%.jsonl$") then
			table.insert(paths, INGEST_DIR .. "/" .. name)
		end
	end
	return paths
end

local function pane_alive(pane: number): boolean
	for _, p in tern.pane.list() do
		if p.pane == pane then
			return true
		end
	end
	return false
end

-- Host hooks:
tern.on("spawn", function(spec)
	spec.env.TRAJ_DATA_DIR = tern.plugin.data
	spec.env.TRAJ_INGEST_DIR = INGEST_DIR
	if spec.env.TERN_PANE then
		spec.env.TRAJ_INGEST_FILE = INGEST_DIR .. "/pane-" .. spec.env.TERN_PANE .. ".traj.jsonl"
	end
	return spec
end)

tern.on("command_started", function(ev, _cx)
	local r = shell_run_for(ev.pane)
	r.cwd = ev.cwd or r.cwd
	r.updated_at = math.floor(tern.now())
	table.insert(r.events, {
		node_id = "cmd-" .. tostring(#r.events + 1),
		kind = "tool_call",
		tool_name = "bash",
		access = "execute",
		title = schema.truncate(ev.line, 36),
		target = ev.line,
		status = "running",
		ts = r.updated_at,
	})
	if #r.events > 80 then
		table.remove(r.events, 1)
	end
end)

tern.on("command_finished", function(ev, _cx)
	local r = shell_runs[ev.pane]
	if not r or #r.events == 0 then
		return
	end
	local last = r.events[#r.events]
	if last and last.status == "running" then
		last.status = if ev.status == 0 then "done" else "error"
		last.exit_code = ev.status
		last.took_ms = ev.took_ms
		r.updated_at = math.floor(tern.now())
	end
end)

tern.on("pane_exited", function(ev, _cx)
	shell_runs[ev.pane] = nil
end)

-- ============================================================================
-- Native Plugin Block: `trajectory.map`
-- ============================================================================

type MapState = {
	selected_run_id: string,
	external_file: string?,
	selected_node_id: string?,
	overlay_open: boolean,
	show_steps: boolean,
	follow_latest: boolean,
	follow_focused: boolean,
	session_scope: "session" | "all",
	my_session_id: number?,
	my_session_name: string?,
	last_agent_pane: number?,
	fold_reads: boolean,
	plan_outcomes_only: boolean,
	decisions_only: boolean,
	orientation: "TB" | "LR",
	split_sizes: { number },
	demo_step: number,
	demo_playing: boolean,
	runs_index: { RunIndexEntry },
	ingest_files: { string },
	current_graph: TrajectoryGraph?,
	svg_layers: { { TrajectoryNode } },
	svg_hash: string?,
	svg_blob: string?,
	svg_w: number,
	svg_h: number,
	last_index_raw_hash: string?,
	last_ingest_sig: string?,
	active_run_hash: string?,
	last_signature: string?,
	capture_requested: { [number]: number },
	last_window: string?,
	stopped: boolean,
}

local function entry_in_my_session(state: MapState, entry: RunIndexEntry): boolean
	if state.my_session_id ~= nil then
		return entry.session_id == state.my_session_id
	end
	return entry.is_current_session == true
end

local function sort_runs_stable(state: MapState, entries: { RunIndexEntry })
	-- Deterministic order matching Tern's Session & Tab bar (never jumps on background poll)
	table.sort(entries, function(a, b)
		local am = if entry_in_my_session(state, a) then 1 else 0
		local bm = if entry_in_my_session(state, b) then 1 else 0
		if am ~= bm then
			return am > bm
		end
		local as = a.session_name or ""
		local bs = b.session_name or ""
		if as ~= bs then
			return as < bs
		end
		local at = a.tab_pos or 9999
		local bt = b.tab_pos or 9999
		if at ~= bt then
			return at < bt
		end
		return (a.pane or 0) < (b.pane or 0)
	end)
end

local function find_entry_by_run_id(entries: { RunIndexEntry }, rid: string): RunIndexEntry?
	for _, entry in entries do
		if entry.run_id == rid then
			return entry
		end
	end
	return nil
end

local function pick_default_live_entry(state: MapState): RunIndexEntry?
	if #state.runs_index == 0 then
		return nil
	end
	if state.last_agent_pane then
		local le = find_entry_by_run_id(state.runs_index, "pane:" .. tostring(state.last_agent_pane))
		if le and (state.session_scope == "all" or entry_in_my_session(state, le)) then
			return le
		end
	end
	for _, e in state.runs_index do
		if entry_in_my_session(state, e) then
			return e
		end
	end
	return state.runs_index[1]
end

local function request_pane_capture(state: MapState, cx: BlockCx, pane_id: number)
	local now_ms = math.floor(tern.now())
	local prev = state.capture_requested[pane_id]
	if prev and (now_ms - prev) < 3500 then
		return
	end
	state.capture_requested[pane_id] = now_ms
	open_window_action(cx, "capture?pane=" .. tostring(pane_id), state.last_window)
end

local function normalize_run_source(src: string?): "live-omp" | "live-acp" | "jsonl" | "shell" | "demo"
	if src == "live-acp" then
		return "live-acp"
	elseif src == "jsonl" then
		return "jsonl"
	elseif src == "shell" then
		return "shell"
	elseif src == "demo" then
		return "demo"
	end
	return "live-omp"
end

local function normalize_run_state(st: string?): "idle" | "working" | "waiting_input" | "done" | "error" | "exited"
	if st == "working" or st == "waiting_input" or st == "done" or st == "error" or st == "exited" then
		return st
	end
	return "idle"
end

local function load_entry_record(state: MapState, cx: BlockCx, entry: RunIndexEntry, now_ms: number): RunRecord
	local parsed = read_json_file(RUNS_DIR .. "/" .. entry.file, 2 * 1024 * 1024)
	if type(parsed) == "table" and type(parsed.events) == "table" then
		local rec = parsed :: RunRecord
		-- Overlay freshest Tab/Session/Title metadata from index even before next deep capture
		rec.title = entry.title
		rec.tab_name = entry.tab_name
		rec.pane_title = entry.pane_title
		rec.session_id = entry.session_id
		rec.session_name = entry.session_name
		rec.repo_name = entry.repo_name
		return rec
	end

	-- Pane has not been deep-captured yet (idle-gated): trigger on-demand capture and show immediate metadata
	if entry.pane then
		request_pane_capture(state, cx, entry.pane)
	end
	local st = normalize_run_state(entry.state)
	local ev_st: schema.NodeStatus = if st == "working"
		then "running"
		elseif st == "waiting_input" then "waiting"
		else "pending"
	return {
		run_id = entry.run_id,
		title = entry.title,
		tab_name = entry.tab_name,
		pane_title = entry.pane_title,
		session_id = entry.session_id,
		session_name = entry.session_name,
		repo_name = entry.repo_name,
		source = normalize_run_source(entry.source),
		pane = entry.pane,
		cwd = entry.cwd,
		agent = entry.agent,
		model = entry.model,
		state = st,
		updated_at = entry.updated_at or now_ms,
		events = {
			{
				node_id = "sync-" .. tostring(entry.pane or 0),
				pane = entry.pane,
				kind = "prompt",
				title = schema.truncate(entry.pane_title or entry.title, 44),
				detail = "Syncing live trajectory from pane…",
				status = ev_st,
				model = entry.model,
			},
		},
	}
end

local function load_active_run(state: MapState, cx: BlockCx): RunRecord
	local now_ms = math.floor(tern.now())
	local rid = state.selected_run_id

	if state.external_file and rid == ("file:" .. state.external_file) then
		local r = read_jsonl_run(state.external_file)
		if r then
			return r
		end
	end

	if rid == "demo-pkce" then
		return reducer.build_demo_run(state.demo_step, now_ms)
	end

	if string.sub(rid, 1, 7) == "ingest:" then
		local r = read_jsonl_run(string.sub(rid, 8))
		if r then
			return r
		end
	end

	local direct = find_entry_by_run_id(state.runs_index, rid)
	if direct then
		return load_entry_record(state, cx, direct, now_ms)
	end

	local spane = tonumber(string.match(rid, "^shell:(%d+)$"))
	if spane and shell_runs[spane] then
		local sr = shell_runs[spane]
		return {
			run_id = rid,
			title = sr.title,
			source = "shell",
			pane = spane,
			cwd = sr.cwd,
			agent = "shell",
			state = "idle",
			updated_at = sr.updated_at,
			events = sr.events,
		}
	end

	local fallback = pick_default_live_entry(state)
	if fallback then
		state.selected_run_id = fallback.run_id
		return load_entry_record(state, cx, fallback, now_ms)
	end

	state.selected_run_id = "demo-pkce"
	return reducer.build_demo_run(state.demo_step, now_ms)
end

local function find_node(graph: TrajectoryGraph, id: string?): (TrajectoryNode?, number?)
	if not id then
		return nil, nil
	end
	for i, n in graph.nodes do
		if n.id == id then
			return n, i
		end
	end
	return nil, nil
end

--- Re-renders SVG from cached graph only (0 disk reads, 0 reducer calls) — used on TB/LR flip.
local function rebuild_svg_only(state: MapState, cx: BlockCx)
	local graph = state.current_graph
	if not graph then
		return
	end
	local svg_text, laid = layout_svg.render_svg(graph, {
		orientation = state.orientation,
	})
	state.svg_layers = laid.layers
	local hash = tern.sha256(svg_text)
	if hash ~= state.svg_hash then
		state.svg_hash = hash
		state.svg_blob = cx:blob(svg_text, "image/svg+xml")
		state.svg_w = laid.width
		state.svg_h = laid.height
	end
end

local function apply_index_snapshot(state: MapState, snap: IndexSnapshot, block_pane: number)
	local mapped_sid = snap.map_sessions[tostring(block_pane)]
	if mapped_sid ~= nil then
		state.my_session_id = mapped_sid
	elseif state.my_session_id == nil and snap.current_session_id ~= nil then
		state.my_session_id = snap.current_session_id
	end

	local sname: string? = nil
	if state.my_session_id ~= nil then
		if snap.current_session_id == state.my_session_id and snap.current_session_name then
			sname = snap.current_session_name
		else
			for _, e in snap.runs do
				if e.session_id == state.my_session_id and e.session_name then
					sname = e.session_name
					break
				end
			end
		end
	else
		sname = snap.current_session_name
	end
	if sname then
		state.my_session_name = sname
	end

	state.last_agent_pane = snap.last_agent_pane
	sort_runs_stable(state, snap.runs)
	state.runs_index = snap.runs
end

local function sync_graph_and_svg(state: MapState, cx: BlockCx, force: boolean?): boolean
	local ingests = list_ingest_files()
	local ingest_sig = table.concat(ingests, "\n")
	local raw_idx, raw_hash = read_index_raw()
	local index_changed = (raw_hash ~= state.last_index_raw_hash)
	local ingest_changed = (ingest_sig ~= state.last_ingest_sig)

	local is_live_pane = string.sub(state.selected_run_id, 1, 5) == "pane:"
	local is_static_demo = (state.selected_run_id == "demo-pkce" and not state.demo_playing)

	-- Fast path #1: nothing on disk changed and no state-driven rebuild requested -> 0 decode, 0 reduce, 0 SVG
	if
		not force
		and not index_changed
		and not ingest_changed
		and state.current_graph ~= nil
		and (is_live_pane or is_static_demo)
	then
		return false
	end

	state.ingest_files = ingests
	state.last_ingest_sig = ingest_sig

	if index_changed or state.last_index_raw_hash == nil then
		local snap = decode_index_snapshot(raw_idx, raw_hash)
		apply_index_snapshot(state, snap, cx.pane)
		state.last_index_raw_hash = raw_hash
	end

	-- Optional Follow Focused mode: switch automatically when user focuses another agent pane
	if state.follow_focused and state.last_agent_pane then
		local foc_rid = "pane:" .. tostring(state.last_agent_pane)
		if foc_rid ~= state.selected_run_id then
			local fe = find_entry_by_run_id(state.runs_index, foc_rid)
			if fe and (state.session_scope == "all" or entry_in_my_session(state, fe)) then
				state.selected_run_id = foc_rid
				state.selected_node_id = nil
				state.overlay_open = false
				state.follow_latest = true
				state.demo_playing = false
				force = true
			end
		end
	end

	local filter_key = table.concat({
		tostring(state.fold_reads),
		tostring(state.decisions_only),
		tostring(state.plan_outcomes_only),
		state.orientation,
	}, ":")

	-- Fast path #2: index changed only for OTHER panes (active run's content_hash & filters unchanged)
	local active_entry = find_entry_by_run_id(state.runs_index, state.selected_run_id)
	if not force and active_entry and active_entry.content_hash and state.current_graph ~= nil then
		local run_key = table.concat({
			state.selected_run_id,
			active_entry.content_hash,
			active_entry.title,
			active_entry.tab_name or "",
			active_entry.session_name or "",
			active_entry.state,
			filter_key,
		}, "|")
		if run_key == state.active_run_hash then
			local menu_sig = table.concat({
				raw_hash,
				ingest_sig,
				state.selected_run_id,
				state.session_scope,
				tostring(state.follow_focused),
			}, "|")
			local changed = (menu_sig ~= state.last_signature)
			state.last_signature = menu_sig
			return changed
		end
	end

	local run = load_active_run(state, cx)
	local graph = reducer.reduce(run, {
		fold_reads = state.fold_reads,
		decisions_only = state.decisions_only,
		plan_outcomes_only = state.plan_outcomes_only,
	})
	state.current_graph = graph

	local cur_node = find_node(graph, state.selected_node_id)
	if #graph.nodes == 0 then
		state.selected_node_id = nil
		state.overlay_open = false
	elseif not cur_node or state.follow_latest then
		local pick = graph.nodes[#graph.nodes].id
		for i = #graph.nodes, 1, -1 do
			local n = graph.nodes[i]
			if n.status == "waiting" or n.status == "running" then
				pick = n.id
				break
			end
		end
		state.selected_node_id = pick
	end

	rebuild_svg_only(state, cx)

	local cur_entry = find_entry_by_run_id(state.runs_index, state.selected_run_id)
	if cur_entry and cur_entry.content_hash then
		state.active_run_hash = table.concat({
			state.selected_run_id,
			cur_entry.content_hash,
			cur_entry.title,
			cur_entry.tab_name or "",
			cur_entry.session_name or "",
			cur_entry.state,
			filter_key,
		}, "|")
	else
		state.active_run_hash = nil
	end

	local sig = table.concat({
		raw_hash,
		ingest_sig,
		state.svg_hash or "",
		state.selected_run_id,
		state.session_scope,
		tostring(state.follow_focused),
		tostring(graph.state),
		tostring(graph.progress.percent or -1),
		tostring(#graph.checklist),
		tostring(state.demo_step),
		tostring(state.demo_playing),
	}, "|")

	local any_change = (sig ~= state.last_signature)
	state.last_signature = sig
	return any_change
end

local function step_selection(state: MapState, delta: number)
	local graph = state.current_graph
	if not graph or #graph.nodes == 0 then
		return
	end
	state.follow_latest = false
	local _, idx = find_node(graph, state.selected_node_id)
	local cur = idx or #graph.nodes
	state.selected_node_id = graph.nodes[math.clamp(cur + delta, 1, #graph.nodes)].id
end

local function format_entry_detail(entry: RunIndexEntry): string
	local parts: { string } = {}
	if entry.repo_name and entry.repo_name ~= "" then
		local lt = string.lower(entry.title)
		local lr = string.lower(entry.repo_name)
		if lt ~= lr and not string.find(lt, lr, 1, true) then
			table.insert(parts, entry.repo_name)
		end
	end
	if type(entry.plan_total) == "number" and entry.plan_total > 0 then
		table.insert(parts, string.format("Plan %d/%d", entry.plan_done or 0, entry.plan_total))
	elseif type(entry.progress_pct) == "number" then
		table.insert(parts, string.format("%s · %d%%", entry.phase or entry.state, entry.progress_pct))
	else
		table.insert(parts, entry.phase or entry.state)
	end
	if entry.tab_name and entry.pane_title and entry.pane_title ~= entry.tab_name then
		table.insert(parts, schema.truncate(entry.pane_title, 34))
	end
	return table.concat(parts, " · ")
end

local function append_run_menu_item(items: { any }, state: MapState, entry: RunIndexEntry)
	table.insert(items, {
		id = "run=" .. entry.run_id,
		label = schema.truncate(entry.title, 34),
		detail = format_entry_detail(entry),
		icon = if entry.source == "live-omp" then "app-omp" else "sparkle",
		radio = "run",
		checked = state.selected_run_id == entry.run_id,
	})
end

local function build_run_menu(state: MapState, graph: TrajectoryGraph): Node
	local items: { any } = {}
	if state.external_file then
		table.insert(items, { header = "Opened Trace File" })
		table.insert(items, {
			id = "run=file:" .. state.external_file,
			label = schema.short_path(state.external_file),
			icon = "file-code",
			radio = "run",
			checked = state.selected_run_id == ("file:" .. state.external_file),
		})
	end

	if #state.runs_index > 0 then
		local mine: { RunIndexEntry } = {}
		local others: { RunIndexEntry } = {}
		for _, entry in state.runs_index do
			if entry_in_my_session(state, entry) then
				table.insert(mine, entry)
			else
				table.insert(others, entry)
			end
		end

		local cur_sname = schema.truncate(state.my_session_name or "Current", 24)
		if #mine > 0 then
			table.insert(items, { header = string.format("Current · %s (%d)", cur_sname, #mine) })
			for _, entry in mine do
				append_run_menu_item(items, state, entry)
			end
		elseif state.my_session_id ~= nil then
			table.insert(items, { header = string.format("Current · %s (no agents)", cur_sname) })
		end

		local show_others = (state.session_scope == "all") or (#mine == 0)
		if #others > 0 then
			if show_others then
				local group_order: { string } = {}
				local groups: { [string]: { RunIndexEntry } } = {}
				for _, entry in others do
					local sname = entry.session_name or "Other"
					if not groups[sname] then
						groups[sname] = {}
						table.insert(group_order, sname)
					end
					table.insert(groups[sname], entry)
				end
				for _, sname in group_order do
					local list = groups[sname]
					table.insert(items, { header = string.format("Session · %s (%d)", schema.truncate(sname, 24), #list) })
					for _, entry in list do
						append_run_menu_item(items, state, entry)
					end
				end
				if #mine > 0 then
					table.insert(items, "-")
					table.insert(items, {
						id = "scope=session",
						label = "Only current session",
						detail = string.format("Hide %d agents from other sessions (s)", #others),
						icon = "sliders",
					})
				end
			else
				table.insert(items, "-")
				table.insert(items, {
					id = "scope=all",
					label = string.format("Show other sessions (+%d)", #others),
					detail = "List agents across all Tern sessions (s)",
					icon = "layers",
				})
			end
		end
	end

	if #state.ingest_files > 0 then
		table.insert(items, { header = "External JSONL Traces" })
		for _, p in state.ingest_files do
			table.insert(items, {
				id = "run=ingest:" .. p,
				label = schema.short_path(p),
				icon = "doc",
				radio = "run",
				checked = state.selected_run_id == ("ingest:" .. p),
			})
		end
	end

	table.insert(items, "-")
	table.insert(items, { header = "Interactive Simulation" })
	table.insert(items, {
		id = "run=demo-pkce",
		label = "Demo · OAuth PKCE 1+3+1 DAG",
		detail = "Multi-turn user prompts, parallel workers, gate & rework",
		icon = "flow",
		radio = "run",
		checked = state.selected_run_id == "demo-pkce",
	})

	return ui.node("menu", {
		key = "run_menu",
		text = schema.truncate(graph.title, 26),
		icon = if graph.source == "demo" then "flow" elseif graph.source == "live-omp" then "app-omp" else "sparkle",
		caret = true,
		items = items,
	})
end

local function build_header(state: MapState, graph: TrajectoryGraph): Node
	local p = graph.progress
	local dur = schema.format_duration(p.total_took_ms)
	local stat_parts: { string } = {}
	if p.percent ~= nil then
		table.insert(stat_parts, string.format("%d%%", p.percent))
	else
		table.insert(stat_parts, p.phase)
	end
	table.insert(stat_parts, string.format("%d/%d", p.done_steps, p.total_steps))
	if dur ~= "" then
		table.insert(stat_parts, dur)
	end

	local left: { Node } = {
		build_run_menu(state, graph),
		ui.badge(graph.state, schema.status_tone(schema.normalize_status(graph.state))),
		ui.badge(table.concat(stat_parts, " · "), "neutral"),
	}

	if graph.source == "demo" then
		local total_demo = #reducer.demo_events()
		table.insert(
			left,
			ui.node("buttons", { key = "demo_ctls", variant = "joined" }, {
				ui.button(if state.demo_playing then "Pause" else "Play", {
					key = "play",
					size = "sm",
					icon = if state.demo_playing then "pause" else "play",
					variant = if state.demo_playing then "primary" else "default",
					actions = { click = "demo_toggle" },
				}),
				ui.button(nil, {
					key = "step",
					size = "sm",
					icon = "frame-next",
					title = "Next step (n)",
					disabled = state.demo_step >= total_demo,
					actions = { click = "demo_step" },
				}),
				ui.button(nil, {
					key = "reset",
					size = "sm",
					icon = "rewind",
					title = "Reset demo",
					actions = { click = "demo_reset" },
				}),
				ui.button("All", {
					key = "all",
					size = "sm",
					actions = { click = "demo_full" },
				}),
			})
		)
	end

	local mode_active = if state.decisions_only
		then "decisions"
		elseif state.plan_outcomes_only then "outcomes"
		else "all"

	local right: { Node } = {
		ui.node("tabs", {
			key = "view_mode",
			variant = "segmented",
			active = mode_active,
			items = {
				{ id = "outcomes", label = "Plan" },
				{ id = "all", label = "All" },
				{ id = "decisions", label = "Dec" },
			},
		}),
		ui.node("buttons", { key = "view_opts", variant = "joined" }, {
			ui.button(if state.orientation == "TB" then "↕ TB" else "↔ LR", {
				key = "orient",
				size = "sm",
				title = "Toggle TB / LR DAG direction (l)",
				actions = { click = "toggle_orient" },
			}),
			ui.button("Fold", {
				key = "fold",
				size = "sm",
				on = state.fold_reads,
				title = "Fold consecutive reads (f)",
				actions = { click = "toggle_fold" },
			}),
			ui.button("Steps", {
				key = "steps_btn",
				size = "sm",
				on = state.show_steps,
				title = "Toggle step table under canvas (t)",
				actions = { click = "toggle_steps" },
			}),
		}),
	}

	if #state.runs_index > 0 then
		table.insert(
			right,
			ui.button("Follow", {
				key = "follow_btn",
				size = "sm",
				on = state.follow_focused,
				title = "Auto-follow focused agent pane (a)",
				actions = { click = "toggle_follow" },
			})
		)
	end

	if graph.pane then
		table.insert(
			right,
			ui.button("Focus", {
				key = "focus_pane",
				size = "sm",
				icon = "open",
				title = "Focus agent pane (g)",
				actions = { click = "focus_agent" },
			})
		)
	end

	table.insert(
		right,
		ui.button(nil, {
			key = "wb_export",
			size = "sm",
			icon = "canvas",
			title = "Export trajectory to Tern Whiteboard (w)",
			actions = { click = "export_whiteboard" },
		})
	)

	table.insert(
		right,
		ui.button(nil, {
			key = "refresh_btn",
			size = "sm",
			icon = "repeat",
			variant = "quiet",
			title = "Refresh live capture (r)",
			actions = { click = "refresh" },
		})
	)

	return ui.node("row", { key = "toolbar", role = "tm.toolbar", justify = "between", align = "center", gap = "sm", wrap = true }, {
		ui.node("row", { key = "left", gap = "xs", align = "center" }, left),
		ui.node("row", { key = "right", gap = "xs", align = "center" }, right),
	})
end

local function build_checklist_node(graph: TrajectoryGraph): Node
	if #graph.checklist == 0 then
		return ui.node("empty", {
			key = "empty_ck",
			variant = "inline",
			frame = true,
			icon = "list-checks",
			title = "No explicit checklist yet",
			text = "Steps & outcomes still sync live.",
		})
	end

	local phase_order: { string } = {}
	local phase_map: { [string]: { any } } = {}
	for i, ci in graph.checklist do
		local pname = ci.phase or "Execution Plan"
		if not phase_map[pname] then
			phase_map[pname] = {}
			table.insert(phase_order, pname)
		end
		local st = if ci.done then "done" elseif ci.active then "active" else "pending"
		table.insert(phase_map[pname], {
			id = "ci-" .. tostring(i),
			text = ci.text,
			status = st,
		})
	end

	local phases: { any } = {}
	for idx, pname in phase_order do
		table.insert(phases, {
			id = "ph-" .. tostring(idx),
			title = pname,
			items = phase_map[pname],
			collapsed = false,
		})
	end

	return ui.node("checklist", {
		key = "plan_checklist",
		mode = "full",
		phases = phases,
	})
end

--- Left column (25%): Progress bar + Execution Plan + Outcomes (Summary / Verifications / Files Changed).
local function build_plan_outcomes_pane(graph: TrajectoryGraph): Node
	local out = graph.outcomes
	local p = graph.progress
	local kids: { Node } = {}

	local val: number? = if p.percent ~= nil then (p.percent / 100) else nil
	local plabel = if p.percent ~= nil then string.format("%s · %d%%", p.phase, p.percent) else p.phase
	local prog = ui.progress(val, plabel)
	local pp: { [string]: any } = prog.p or {}
	pp.key = "plan_prog"
	if p.error_steps > 0 then
		pp.tone = "error"
	elseif p.waiting_steps > 0 then
		pp.tone = "warning"
	elseif p.running_steps > 0 then
		pp.tone = "accent"
	elseif p.percent == 100 then
		pp.tone = "success"
	end
	prog.p = pp
	table.insert(kids, prog)

	local ck_done = 0
	for _, ci in graph.checklist do
		if ci.done then
			ck_done += 1
		end
	end
	local plan_val = if #graph.checklist > 0
		then string.format("%d/%d", ck_done, #graph.checklist)
		else string.format("%d/%d", p.done_steps, p.total_steps)

	if graph.tab_name and graph.pane_title and graph.pane_title ~= graph.tab_name then
		table.insert(
			kids,
			ui.node("text", {
				key = "pane_subtitle",
				spans = { ui.span(schema.truncate(graph.pane_title, 72), "muted") },
			})
		)
	end

	local fact_pairs: { { any } } = {}
	if graph.session_name and graph.session_name ~= "" then
		table.insert(fact_pairs, { "Session", ui.span(schema.truncate(graph.session_name, 22), "strong") })
	end
	if graph.repo_name and graph.repo_name ~= "" then
		table.insert(fact_pairs, { "Repo", ui.span(schema.truncate(graph.repo_name, 22), "code") })
	end
	table.insert(
		fact_pairs,
		{ "Agent", ui.span((graph.agent or graph.source) .. (if graph.model then (" · " .. graph.model) else ""), "strong") }
	)
	table.insert(fact_pairs, { "Plan", ui.span(plan_val, "accent strong") })
	table.insert(fact_pairs, { "Files", ui.span(tostring(#out.files_changed), "num") })
	table.insert(fact_pairs, { "Checks", ui.span(tostring(#out.verifications), "num") })

	local summary_kv = ui.kv(fact_pairs)
	local skp: { [string]: any } = summary_kv.p or {}
	skp.key = "run_facts"
	skp.layout = "inline"
	summary_kv.p = skp
	table.insert(kids, summary_kv)

	table.insert(
		kids,
		ui.section(string.format("Execution Plan (%d)", #graph.checklist), {
			build_checklist_node(graph),
		})
	)

	if out.final_summary and out.final_summary ~= "" then
		table.insert(
			kids,
			ui.node("card", { key = "summary_card", head = "Outcome Summary", icon = "sparkle", tone = "success" }, {
				ui.text(out.final_summary),
			})
		)
	end

	if #out.verifications > 0 then
		local vlines: { any } = {}
		for i, v in out.verifications do
			table.insert(vlines, {
				id = "ver-" .. tostring(i),
				icon = if v.status == "done" then "check" elseif v.status == "error" then "x-circle" else "terminal",
				title = v.title,
				target = v.command,
				status = if v.status == "done" then "done" elseif v.status == "error" then "error" else "running",
				took = v.took_ms,
			})
		end
		table.insert(
			kids,
			ui.section(string.format("Verifications (%d)", #vlines), {
				ui.node("trace", { key = "ver_trace", lines = vlines }),
			})
		)
	end

	if #out.files_changed > 0 then
		local frows: { any } = {}
		for _, fp in out.files_changed do
			table.insert(frows, { label = schema.short_path(fp), detail = fp, icon = "file-code" })
		end
		table.insert(
			kids,
			ui.section(string.format("Files Changed (%d)", #out.files_changed), {
				ui.list(frows),
			})
		)
	end

	return ui.node("col", { key = "plan_pane", role = "tm.plan-pane", gap = "sm" }, kids)
end

--- Builds a lightweight native hovercard preview shown when resting pointer on a Canvas node.
local function build_node_hovercard(n: TrajectoryNode): Node
	local is_user = n.kind == "prompt"
	local dur = schema.format_duration(n.took_ms)
	local header_row = ui.node("row", { gap = "xs", align = "center" }, {
		ui.badge(schema.kind_label(n.kind), if is_user then "user" elseif n.is_decision then "accent" else "info"),
		ui.badge(n.status, schema.status_tone(n.status)),
		if dur ~= "" then ui.badge(dur, "neutral") else ui.text(""),
	})
	local kids: { Node } = {
		header_row,
		ui.text({ ui.span(string.format("#%d · %s", n.seq, schema.truncate(n.title, 48)), "strong") }),
	}
	local blurb = n.decision_reason or n.detail or n.target
	if blurb and blurb ~= "" and blurb ~= n.title then
		table.insert(kids, ui.text({ ui.span(schema.truncate(blurb, 110), "muted") }))
	end
	table.insert(kids, ui.text({ ui.span("Click to open full detail overlay", "accent") }))
	return ui.node("col", { gap = "xs" }, kids)
end

--- Builds pixel-aligned clickable hitbox overlay children rendered inside `.sf-img-over`.
--- Exact geometry match with layout_svg.luau guarantees 0px alignment in both TB and LR modes!
local function build_svg_hit_layer(state: MapState): { Node }
	if #state.svg_layers == 0 then
		return {}
	end
	local is_tb = state.orientation == "TB"
	local groups: { Node } = {}
	for r, layer in state.svg_layers do
		local boxes: { Node } = {}
		for _, n in layer do
			local shape_cls = if n.kind == "prompt"
				then " user"
				elseif n.kind == "milestone" or n.kind == "reply" then " pill"
				else ""
			local cls = "tm-hit-box" .. (if state.selected_node_id == n.id then " sel" else "") .. shape_cls
			table.insert(
				boxes,
				ui.el("div", {
					key = "h_" .. n.id,
					class = cls,
					aria = string.format("Inspect #%d %s", n.seq, n.title),
					hovercard = build_node_hovercard(n),
					actions = { click = "inspect=" .. n.id },
				})
			)
		end
		table.insert(
			groups,
			ui.el("div", {
				key = "r_" .. tostring(r),
				class = if is_tb then "tm-hit-row" else "tm-hit-col",
			}, boxes)
		)
	end
	return {
		ui.el("div", {
			key = "hits",
			class = if is_tb then "tm-hit-layer tm-hit-tb" else "tm-hit-layer tm-hit-lr",
		}, groups),
	}
end

--- Right main column (75%): Spacious Clickable SVG Canvas (+ optional bottom Step Table).
local function build_canvas_pane(state: MapState, graph: TrajectoryGraph): Node
	local graph_children: { Node } = {}
	if state.svg_blob then
		local flush_left = (state.orientation == "LR") or (state.overlay_open and state.svg_w > 540)
		table.insert(
			graph_children,
			ui.node("image", {
				key = "dag_svg",
				role = if flush_left then "tm.dag-svg-lr" else "tm.dag-svg",
				blob = state.svg_blob,
				w = state.svg_w,
				h = state.svg_h,
				alt = graph.title .. " trajectory DAG",
				-- Setting a click action on `image` disables Tern's built-in fullscreen image zoom!
				actions = { click = "close_overlay" },
			}, build_svg_hit_layer(state))
		)
	else
		table.insert(
			graph_children,
			ui.node("empty", {
				key = "no_svg",
				icon = "flow",
				title = "Building trajectory graph…",
				text = "Waiting for events.",
			})
		)
	end

	local well_role = if state.overlay_open then "tm.canvas-well-shifted" else "tm.canvas-well"
	local svg_well = ui.node("col", {
		key = "svg_box",
		role = well_role,
		gap = "xs",
		actions = { click = "close_overlay" },
	}, graph_children)
	if not state.show_steps then
		return svg_well
	end

	local rows: { any } = {}
	for _, n in graph.nodes do
		local is_user = n.kind == "prompt"
		local badge_tone = if is_user then "user" elseif n.is_decision then "accent" else "neutral"
		local kind_text = if is_user
			then "USER"
			elseif n.is_decision then ("◆ " .. schema.kind_label(n.kind))
			else schema.kind_label(n.kind)
		local row_label = if is_user then ("“" .. n.title .. "”") else n.title
		local dur = schema.format_duration(n.took_ms)
		table.insert(rows, {
			id = n.id,
			cells = {
				"#" .. tostring(n.seq),
				if is_user
					then { text = row_label, icon = "user", tone = "user" }
					else { text = row_label, dot = schema.status_tone(n.status) },
				{ badge = { text = kind_text, tone = badge_tone } },
				if dur ~= "" then dur else "—",
			},
		})
	end

	local steps_table = ui.table(
		{
			{ id = "seq", head = "#", mono = true, priority = 2 },
			{ id = "title", head = "Trajectory Node", grow = 1, truncate = "end" },
			{ id = "kind", head = "Kind", priority = 1 },
			{ id = "took", head = "Time", align = "end", mono = true, priority = 0 },
		},
		rows,
		{
			selectable = true,
			selected = state.selected_node_id,
			empty = "No trajectory nodes recorded yet",
		}
	)
	local tp: { [string]: any } = steps_table.p or {}
	tp.key = "steps_table"
	steps_table.p = tp

	return ui.node("split", {
		key = "canvas_split",
		dir = "col",
		variant = "hairline",
		sizes = { 0.72, 0.28 },
		min = { "10lines", "6lines" },
		grow = 1,
	}, {
		svg_well,
		ui.node("col", { key = "steps_box", role = "tm.steps-box", gap = "xs" }, { steps_table }),
	})
end

--- Native floating `overlay` sheet in `layer` displaying full Selected Node Details!
local function build_node_overlay(state: MapState, graph: TrajectoryGraph, is_narrow: boolean): Node?
	if not state.overlay_open then
		return nil
	end
	local node, idx = find_node(graph, state.selected_node_id)
	if not node then
		return nil
	end

	local upstream: { { node: TrajectoryNode, edge: TrajectoryEdge } } = {}
	local downstream: { { node: TrajectoryNode, edge: TrajectoryEdge } } = {}
	for _, e in graph.edges do
		if e.to == node.id then
			local pn = find_node(graph, e.from)
			if pn then
				table.insert(upstream, { node = pn, edge = e })
			end
		elseif e.from == node.id then
			local cn = find_node(graph, e.to)
			if cn then
				table.insert(downstream, { node = cn, edge = e })
			end
		end
	end

	local is_user = node.kind == "prompt"
	local dur = schema.format_duration(node.took_ms)
	local meta_parts: { string } = { schema.kind_label(node.kind), node.status }
	if dur ~= "" then
		table.insert(meta_parts, dur)
	end

	local children: { Node } = {}

	-- Header close button (`end` slot -> id = "layer.node_detail.close_btn")
	table.insert(
		children,
		ui.button(nil, {
			key = "close_btn",
			icon = "x",
			size = "sm",
			variant = "quiet",
			keys = { "esc" },
			title = "Close overlay (Esc)",
			actions = { click = "close_overlay" },
		})
	)

	-- Footer navigation bar (`foot` slot -> id = "layer.node_detail.foot_row")
	local foot_right: { Node } = {
		ui.button("Close", {
			key = "f_close",
			size = "sm",
			variant = "quiet",
			keys = { "esc" },
			actions = { click = "close_overlay" },
		}),
	}
	if graph.pane then
		table.insert(
			foot_right,
			1,
			ui.button("Focus Agent", {
				key = "f_focus",
				size = "sm",
				icon = "open",
				actions = { click = "focus_agent" },
			})
		)
	end
	table.insert(
		children,
		ui.node("row", { key = "foot_row", justify = "between", align = "center", gap = "sm" }, {
			ui.node("row", { key = "f_nav", gap = "xs", align = "center" }, {
				ui.node("buttons", { key = "seq_nav", variant = "joined" }, {
					ui.button("Prev", {
						key = "prev",
						size = "sm",
						icon = "arrow-left",
						disabled = (idx or 1) <= 1,
						actions = { click = "prev_node" },
					}),
					ui.button("Next", {
						key = "next",
						size = "sm",
						icon = "arrow-right",
						disabled = (idx or #graph.nodes) >= #graph.nodes,
						actions = { click = "next_node" },
					}),
				}),
				ui.text({ ui.span(string.format("%d / %d", idx or 0, #graph.nodes), "muted") }),
			}),
			ui.node("row", { key = "f_acts", gap = "xs", align = "center" }, foot_right),
		})
	)

	-- Badges row
	local badges: { Node } = {
		ui.badge(schema.kind_label(node.kind), if is_user then "user" elseif node.is_decision then "accent" else "info"),
		ui.badge(node.status, schema.status_tone(node.status)),
	}
	if node.is_decision then
		table.insert(badges, ui.badge("◆ Key Decision", "warning"))
	end
	if dur ~= "" then
		table.insert(badges, ui.badge(dur, "neutral"))
	end
	if node.exit_code ~= nil then
		table.insert(badges, ui.badge("exit " .. tostring(node.exit_code), if node.exit_code == 0 then "success" else "error"))
	end
	table.insert(children, ui.node("row", { key = "badges", gap = "xs", wrap = true }, badges))

	-- User message callout OR Decision Rationale callout
	if is_user and node.detail and node.detail ~= "" then
		table.insert(
			children,
			ui.node("card", { key = "user_msg", head = "User Message", icon = "user", tone = "user" }, {
				ui.text(node.detail),
			})
		)
	elseif node.decision_reason and node.decision_reason ~= "" then
		table.insert(
			children,
			ui.node("card", {
				key = "rationale",
				head = "Decision Rationale",
				icon = "lightbulb",
				tone = if node.status == "error" then "error" elseif node.kind == "rework" or node.kind == "gate" then "warning" else "accent",
			}, {
				ui.text(node.decision_reason),
			})
		)
	end

	-- Metadata kv
	local kv_pairs: { { any } } = {}
	if node.target and node.target ~= "" then
		table.insert(kv_pairs, { "Target", ui.span(node.target, "code") })
	end
	if node.tool_name and node.tool_name ~= "" then
		table.insert(kv_pairs, { "Tool", node.tool_name })
	end
	if node.model and node.model ~= "" then
		table.insert(kv_pairs, { "Model", ui.span(node.model, "accent") })
	end
	if node.files and #node.files > 0 then
		local fspans: { any } = {}
		for fi, fp in node.files do
			if fi > 1 then
				table.insert(fspans, ui.span(", ", "muted"))
			end
			table.insert(fspans, ui.path(fp, graph.cwd))
		end
		table.insert(kv_pairs, { "Files", fspans })
	end
	if #kv_pairs > 0 then
		local kv_node = ui.kv(kv_pairs)
		local kp: { [string]: any } = kv_node.p or {}
		kp.key = "meta_kv"
		kv_node.p = kp
		table.insert(children, kv_node)
	end

	if not is_user and node.detail and node.detail ~= "" then
		table.insert(children, ui.node("text", { key = "detail_txt", spans = { ui.span(node.detail) } }))
	end

	-- Connected DAG edges (clicking jumps directly inside the floating overlay!)
	if #upstream > 0 or #downstream > 0 then
		local edge_btns: { Node } = {}
		for i, u in upstream do
			table.insert(
				edge_btns,
				ui.button(string.format("↑ #%d %s", u.node.seq, schema.truncate(u.node.title, 20)), {
					key = "up_" .. tostring(i),
					size = "sm",
					variant = "quiet",
					actions = { click = "inspect=" .. u.node.id },
				})
			)
		end
		for i, d in downstream do
			local arrow = if d.edge.kind == "rework" then "↺" else "↓"
			table.insert(
				edge_btns,
				ui.button(string.format("%s #%d %s", arrow, d.node.seq, schema.truncate(d.node.title, 20)), {
					key = "dn_" .. tostring(i),
					size = "sm",
					variant = if d.edge.kind == "rework" then "danger" else "default",
					actions = { click = "inspect=" .. d.node.id },
				})
			)
		end
		table.insert(
			children,
			ui.section("Connected DAG Edges", {
				ui.node("row", { key = "edge_jumps", gap = "xs", wrap = true }, edge_btns),
			})
		)
	end

	-- Folded explore sub-steps
	if node.children_steps and #node.children_steps > 1 then
		local tlines: { any } = {}
		for _, cs in node.children_steps do
			table.insert(tlines, {
				id = cs.id,
				icon = "search",
				title = cs.title,
				target = cs.target,
				status = if cs.status == "done" then "done" elseif cs.status == "error" then "error" else "running",
				took = cs.took_ms,
				detail = cs.detail,
			})
		end
		table.insert(
			children,
			ui.section(string.format("Folded Steps (%d)", #tlines), {
				ui.node("trace", { key = "folded_trace", lines = tlines }),
			})
		)
	end

	if node.diff and node.diff ~= "" then
		local dnode = ui.diff(node.diff, node.target)
		local dp: { [string]: any } = dnode.p or {}
		dp.key = "node_diff"
		dnode.p = dp
		table.insert(children, ui.section("Code Diff", { dnode }))
	end

	if node.output and node.output ~= "" then
		local clean_out = string.gsub(node.output, "\27%[[0-9;?]*[A-Za-z]", "")
		clean_out = string.gsub(clean_out, "\r\n", "\n")
		clean_out = string.gsub(clean_out, "\r", "\n")
		local cnode = ui.el("pre", { key = "node_out", class = "tm-output", text = clean_out })
		table.insert(children, ui.section("Output", { cnode }))
	end

	return ui.node("overlay", {
		key = "node_detail",
		role = "tm.overlay",
		side = "right",
		variant = "inset",
		size = if is_narrow then "sm" else "md",
		modal = false,
		head = string.format("#%d · %s", node.seq, schema.truncate(node.title, if is_narrow then 24 else 38)),
		icon = schema.kind_icon(node.kind),
		meta = table.concat(meta_parts, " · "),
		["end"] = "layer.node_detail.close_btn",
		foot = "layer.node_detail.foot_row",
	}, children)
end

local function build_dock(state: MapState, graph: TrajectoryGraph, is_narrow: boolean): Node
	local left_spans: { any } = if is_narrow
		then {
			ui.span("click", "key"),
			ui.span(" inspect ", "muted"),
			ui.span("s", "key"),
			ui.span(" scope ", "muted"),
			ui.span("a", "key"),
			ui.span(" follow", "muted"),
		}
		else {
			ui.span("click", "key"),
			ui.span(" inspect  ", "muted"),
			ui.span("esc", "key"),
			ui.span(" close  ", "muted"),
			ui.span("j/k", "key"),
			ui.span(" step  ", "muted"),
			ui.span("s", "key"),
			ui.span(" scope  ", "muted"),
			ui.span("a", "key"),
			ui.span(" follow  ", "muted"),
			ui.span("l", "key"),
			ui.span(" TB/LR", "muted"),
		}
	if not is_narrow then
		if graph.source == "demo" then
			table.insert(left_spans, ui.span("  ", "muted"))
			table.insert(left_spans, ui.span("space", "key"))
			table.insert(left_spans, ui.span(" play", "muted"))
		elseif graph.pane then
			table.insert(left_spans, ui.span("  ", "muted"))
			table.insert(left_spans, ui.span("g", "key"))
			table.insert(left_spans, ui.span(" focus", "muted"))
		end
	end

	local mine_c = 0
	for _, e in state.runs_index do
		if entry_in_my_session(state, e) then
			mine_c += 1
		end
	end
	local short_sess = if state.my_session_name and state.my_session_name ~= ""
		then schema.truncate(state.my_session_name, if is_narrow then 14 else 22)
		else nil
	local scope_info = if short_sess
		then string.format("%s · %d/%d", short_sess, mine_c, #state.runs_index)
		else string.format("%d agents", #state.runs_index)
	local follow_info = if state.follow_focused then " · Follow" else ""
	local right_info = if is_narrow
		then string.format("%s%s", scope_info, follow_info)
		else string.format("Read-only · %s%s", scope_info, follow_info)

	return ui.node("row", { key = "dock_bar", role = "tm.dock", justify = "between", align = "center", gap = "sm" }, {
		ui.node("text", { key = "dock_keys", role = "tm.dock-left", spans = left_spans }),
		ui.node("text", { key = "dock_meta", role = "tm.dock-right", spans = { ui.span(right_info, "muted") } }),
	})
end

tern.block.define("map", {
	font = "sans",
	mode = "screen",

	init = function(cx, args, saved)
		ensure_dirs()
		local raw_idx, raw_hash = read_index_raw()
		local snap = decode_index_snapshot(raw_idx, raw_hash)
		local ingests = list_ingest_files()

		local ext_file: string? = nil
		local explicit_run: string? = nil
		local demo_step = #reducer.demo_events()
		local demo_playing = false
		local arg_session_id: number? = nil
		local arg_follow: boolean? = nil

		if args then
			for _, a in args do
				if a == "--demo" then
					explicit_run = "demo-pkce"
					demo_step = #reducer.demo_events()
				elseif a == "--demo-play" then
					explicit_run = "demo-pkce"
					demo_step = 3
					demo_playing = true
				elseif a == "--follow" then
					arg_follow = true
				else
					local sid_str = string.match(a, "^%-%-session=(%d+)$")
					if sid_str then
						arg_session_id = tonumber(sid_str)
					elseif string.match(a, "^pane:") or string.match(a, "^demo") then
						explicit_run = a
					elseif a ~= "" and tern.fs.exists(a) then
						ext_file = a
						explicit_run = "file:" .. a
					end
				end
			end
		end

		local saved_scope: "session" | "all" = if type(saved) == "table" and saved.session_scope == "all"
			then "all"
			else "session"
		local saved_follow = if type(saved) == "table" and saved.follow_focused == true then true else false
		local follow_focused = if arg_follow ~= nil
			then arg_follow
			elseif explicit_run == "demo-pkce" or ext_file ~= nil then false
			else saved_follow

		local state: MapState = {
			selected_run_id = explicit_run or "demo-pkce",
			external_file = ext_file,
			selected_node_id = if type(saved) == "table" then schema.as_str(saved.selected_node_id) else nil,
			overlay_open = false,
			show_steps = if type(saved) == "table" and saved.show_steps == true then true else false,
			follow_latest = if type(saved) == "table" and saved.follow_latest ~= nil then saved.follow_latest == true else true,
			follow_focused = follow_focused,
			session_scope = saved_scope,
			my_session_id = arg_session_id,
			my_session_name = nil,
			last_agent_pane = snap.last_agent_pane,
			fold_reads = if type(saved) == "table" and saved.fold_reads ~= nil then saved.fold_reads == true else true,
			plan_outcomes_only = if type(saved) == "table" and saved.plan_outcomes_only ~= nil
				then saved.plan_outcomes_only == true
				else true,
			decisions_only = if type(saved) == "table" and saved.decisions_only == true then true else false,
			orientation = if type(saved) == "table" and saved.orientation == "LR" then "LR" else "TB",
			split_sizes = if type(saved) == "table" and type(saved.split_sizes) == "table" and #saved.split_sizes == 2
				then saved.split_sizes
				else { 0.25, 0.75 },
			demo_step = demo_step,
			demo_playing = demo_playing,
			runs_index = {},
			ingest_files = ingests,
			current_graph = nil,
			svg_layers = {},
			svg_hash = nil,
			svg_blob = nil,
			svg_w = 520,
			svg_h = 300,
			last_index_raw_hash = nil,
			last_ingest_sig = nil,
			active_run_hash = nil,
			last_signature = nil,
			capture_requested = {},
			last_window = nil,
			stopped = false,
		}

		apply_index_snapshot(state, snap, cx.pane)
		state.last_index_raw_hash = raw_hash

		if not explicit_run then
			if type(saved) == "table" and type(saved.selected_run_id) == "string" then
				state.selected_run_id = saved.selected_run_id
				state.external_file = schema.as_str(saved.external_file)
				state.demo_step = schema.as_num(saved.demo_step) or demo_step
			else
				local pick = pick_default_live_entry(state)
				if pick then
					state.selected_run_id = pick.run_id
				end
			end
		end

		sync_graph_and_svg(state, cx, true)

		local function poll_tick()
			if state.stopped or not pane_alive(cx.pane) then
				return
			end
			if sync_graph_and_svg(state, cx, false) then
				cx:render()
			end
			tern.timer(POLL_MS, poll_tick)
		end
		tern.timer(POLL_MS, poll_tick)

		local function demo_tick()
			if state.stopped or not pane_alive(cx.pane) then
				return
			end
			if state.demo_playing and state.selected_run_id == "demo-pkce" then
				local total = #reducer.demo_events()
				if state.demo_step < total then
					state.demo_step += 1
					state.follow_latest = true
					sync_graph_and_svg(state, cx, true)
					cx:render()
				else
					state.demo_playing = false
					cx:render()
				end
			end
			tern.timer(DEMO_TICK_MS, demo_tick)
		end
		tern.timer(DEMO_TICK_MS, demo_tick)

		return state
	end,

	title = function(state)
		local g = state.current_graph
		if g then
			return "Trajectory · " .. schema.truncate(g.title, 26)
		end
		return "Trajectory Map"
	end,

	view = function(state, cx)
		if not state.current_graph then
			sync_graph_and_svg(state, cx)
		end
		local graph = state.current_graph
		if not graph then
			return { main = ui.col({ ui.text("Loading trajectory…") }) }
		end

		local is_narrow = (cx.cols > 0 and cx.cols < 72)
		local body_split = if is_narrow
			then ui.node("split", {
				key = "narrow_split",
				variant = "hairline",
				dir = "col",
				sizes = { 0.64, 0.36 },
				min = { "10lines", "6lines" },
				grow = 1,
			}, {
				build_canvas_pane(state, graph),
				build_plan_outcomes_pane(graph),
			})
			else ui.node("split", {
				key = "main_split",
				variant = "hairline",
				dir = "row",
				sizes = state.split_sizes,
				min = { "24ch", "36ch" },
				grow = 1,
			}, {
				build_plan_outcomes_pane(graph),
				build_canvas_pane(state, graph),
			})

		local overlay_node = build_node_overlay(state, graph, is_narrow)
		return {
			main = ui.node("col", { key = "root", role = "tm.root", gap = "xs" }, {
				build_header(state, graph),
				body_split,
			}),
			dock = build_dock(state, graph, is_narrow),
			layer = if overlay_node then ui.col({ overlay_node }) else nil,
		}
	end,

	event = function(state, ev, cx)
		state.last_window = schema.as_str(ev.window) or state.last_window

		if ev.ev == "select" then
			local eid = schema.as_str(ev.id) or ""
			if string.match(eid, "%.steps_table$") and type(ev.item) == "string" then
				-- Pure CSS selection: 0 disk I/O, 0 reduce, 0 SVG rebuild
				state.selected_node_id = ev.item
				state.overlay_open = true
				state.follow_latest = false
			elseif string.match(eid, "%.view_mode$") then
				if ev.item == "outcomes" then
					state.plan_outcomes_only = true
					state.decisions_only = false
				elseif ev.item == "decisions" then
					state.plan_outcomes_only = false
					state.decisions_only = true
				elseif ev.item == "all" then
					state.plan_outcomes_only = false
					state.decisions_only = false
				end
				sync_graph_and_svg(state, cx, true)
			end
			return
		end

		if ev.ev == "change" then
			local eid = schema.as_str(ev.id) or ""
			if string.match(eid, "main_split$") and type(ev.value) == "table" and #ev.value == 2 then
				state.split_sizes = ev.value
			end
			return
		end

		if ev.ev ~= "action" then
			return
		end

		local act = ev.act
		local run_val: string? = nil
		if act == "run" and type(ev.value) == "string" then
			run_val = ev.value
		elseif type(act) == "string" then
			run_val = string.match(act, "^run=(.+)$")
		end

		local inspect_val: string? = nil
		if (act == "inspect" or act == "jump") and type(ev.value) == "string" then
			inspect_val = ev.value
		elseif type(act) == "string" then
			inspect_val = string.match(act, "^inspect=(.+)$") or string.match(act, "^jump=(.+)$")
		end

		local scope_val: string? = nil
		if act == "scope" and type(ev.value) == "string" then
			scope_val = ev.value
		elseif type(act) == "string" then
			scope_val = string.match(act, "^scope=(.+)$")
		end

		if run_val then
			state.selected_run_id = run_val
			state.selected_node_id = nil
			state.overlay_open = false
			state.follow_latest = true
			state.follow_focused = false
			state.demo_playing = false
			sync_graph_and_svg(state, cx, true)
		elseif scope_val == "session" or scope_val == "all" then
			state.session_scope = scope_val
		elseif inspect_val then
			-- Pure CSS selection: 0 disk I/O, 0 reduce, 0 SVG rebuild, 0 new blob
			state.selected_node_id = inspect_val
			state.overlay_open = true
			state.follow_latest = false
		elseif act == "close_overlay" then
			state.overlay_open = false
		elseif act == "prev_node" then
			step_selection(state, -1)
		elseif act == "next_node" then
			step_selection(state, 1)
		elseif act == "toggle_orient" then
			state.orientation = if state.orientation == "TB" then "LR" else "TB"
			rebuild_svg_only(state, cx)
		elseif act == "toggle_fold" then
			state.fold_reads = not state.fold_reads
			sync_graph_and_svg(state, cx, true)
		elseif act == "toggle_steps" then
			state.show_steps = not state.show_steps
		elseif act == "toggle_follow" then
			state.follow_focused = not state.follow_focused
			if state.follow_focused then
				sync_graph_and_svg(state, cx, true)
			end
		elseif act == "demo_toggle" then
			local total = #reducer.demo_events()
			if not state.demo_playing and state.demo_step >= total then
				state.demo_step = 1
			end
			state.demo_playing = not state.demo_playing
			state.follow_latest = true
			sync_graph_and_svg(state, cx, true)
		elseif act == "demo_step" then
			state.demo_playing = false
			state.demo_step = math.min(#reducer.demo_events(), state.demo_step + 1)
			state.follow_latest = true
			sync_graph_and_svg(state, cx, true)
		elseif act == "demo_reset" then
			state.demo_playing = false
			state.demo_step = 1
			state.follow_latest = true
			sync_graph_and_svg(state, cx, true)
		elseif act == "demo_full" then
			state.demo_playing = false
			state.demo_step = #reducer.demo_events()
			state.follow_latest = true
			sync_graph_and_svg(state, cx, true)
		elseif act == "refresh" then
			open_window_action(cx, "refresh", state.last_window)
			sync_graph_and_svg(state, cx, true)
		elseif act == "focus_agent" then
			local g = state.current_graph
			if g and g.pane then
				open_window_action(cx, "focus?pane=" .. tostring(g.pane), state.last_window)
			end
		elseif act == "export_whiteboard" then
			local g = state.current_graph
			if g then
				local edits = layout_svg.to_whiteboard_edits(g, state.orientation)
				pcall(tern.fs.write, tern.plugin.data .. "/whiteboard-export.json", tern.json.encode({ title = g.title, edits = edits }))
				open_window_action(cx, "whiteboard", state.last_window)
			end
		end
	end,

	key = function(state, key, cx)
		local name = key.name
		if name == "escape" and state.overlay_open then
			state.overlay_open = false
			return true
		elseif name == "enter" and state.selected_node_id then
			state.overlay_open = not state.overlay_open
			return true
		elseif name == "j" or name == "down" or name == "right" then
			step_selection(state, 1)
			return true
		elseif name == "k" or name == "up" or name == "left" then
			step_selection(state, -1)
			return true
		elseif name == "s" then
			state.session_scope = if state.session_scope == "session" then "all" else "session"
			return true
		elseif name == "a" then
			state.follow_focused = not state.follow_focused
			if state.follow_focused then
				sync_graph_and_svg(state, cx, true)
			end
			return true
		elseif name == "p" then
			state.plan_outcomes_only = not state.plan_outcomes_only
			state.decisions_only = false
			sync_graph_and_svg(state, cx, true)
			return true
		elseif name == "d" then
			state.decisions_only = not state.decisions_only
			if state.decisions_only then
				state.plan_outcomes_only = false
			end
			sync_graph_and_svg(state, cx, true)
			return true
		elseif name == "f" then
			state.fold_reads = not state.fold_reads
			sync_graph_and_svg(state, cx, true)
			return true
		elseif name == "t" then
			state.show_steps = not state.show_steps
			return true
		elseif name == "l" then
			state.orientation = if state.orientation == "TB" then "LR" else "TB"
			rebuild_svg_only(state, cx)
			return true
		elseif name == "space" and state.selected_run_id == "demo-pkce" then
			local total = #reducer.demo_events()
			if not state.demo_playing and state.demo_step >= total then
				state.demo_step = 1
			end
			state.demo_playing = not state.demo_playing
			state.follow_latest = true
			sync_graph_and_svg(state, cx, true)
			return true
		elseif name == "n" and state.selected_run_id == "demo-pkce" then
			state.demo_playing = false
			state.demo_step = math.min(#reducer.demo_events(), state.demo_step + 1)
			state.follow_latest = true
			sync_graph_and_svg(state, cx, true)
			return true
		elseif name == "r" then
			open_window_action(cx, "refresh", state.last_window)
			sync_graph_and_svg(state, cx, true)
			return true
		elseif name == "g" then
			local g = state.current_graph
			if g and g.pane then
				open_window_action(cx, "focus?pane=" .. tostring(g.pane), state.last_window)
			end
			return true
		elseif name == "w" then
			local g = state.current_graph
			if g then
				local edits = layout_svg.to_whiteboard_edits(g, state.orientation)
				pcall(tern.fs.write, tern.plugin.data .. "/whiteboard-export.json", tern.json.encode({ title = g.title, edits = edits }))
				open_window_action(cx, "whiteboard", state.last_window)
			end
			return true
		end
		return false
	end,

	save = function(state)
		return {
			selected_run_id = state.selected_run_id,
			external_file = state.external_file,
			selected_node_id = state.selected_node_id,
			show_steps = state.show_steps,
			follow_latest = state.follow_latest,
			follow_focused = state.follow_focused,
			session_scope = state.session_scope,
			fold_reads = state.fold_reads,
			plan_outcomes_only = state.plan_outcomes_only,
			decisions_only = state.decisions_only,
			orientation = state.orientation,
			split_sizes = state.split_sizes,
			demo_step = state.demo_step,
		}
	end,
})
