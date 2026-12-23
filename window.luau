--!strict
-- Trajectory Map — Window Half (pure native Tern Luau plugin, strictly read-only, 50ms UI budget).
-- Owns:
--   1. Non-invasive live capture of Execution Plans (dock `checklist` + `todo` outputs),
--      User Messages (`prompt`), Decisions, and Outcomes across all Tern sessions.
--   2. Status bar button (`tern.chrome.status`, appears immediately in `#widgetbar`) AND
--      dedicated rich hover-card status bar widget (`tern.chrome.widget("trajectory")`).
--   3. Palette commands opening Trajectory Map in a **new tab** by default (`⌘⌥⇧M`).
--   4. Read-only `tern-trajectory://` link router (`focus`, `whiteboard`, `refresh`) & `*.traj.jsonl` route.

local schema = require("./schema")
local reducer = require("./reducer")
local layout_svg = require("./layout_svg")

type TrajectoryEvent = schema.TrajectoryEvent
type ChecklistItem = schema.ChecklistItem
type RunRecord = schema.RunRecord
type RunIndexEntry = schema.RunIndexEntry

local RUNS_DIR = tern.plugin.data .. "/runs"
local INDEX_FILE = RUNS_DIR .. "/index.json"
local EXPORT_WB_FILE = tern.plugin.data .. "/whiteboard-export.json"

local function ensure_dirs()
	pcall(tern.fs.mkdir, tern.plugin.data)
	pcall(tern.fs.mkdir, RUNS_DIR)
end

ensure_dirs()

local written_hashes: { [string]: string } = {}
local cached_entries: { [number]: RunIndexEntry } = {}
local cached_checklists: { [number]: { ChecklistItem } } = {}
local last_index_hash: string? = nil
local last_chrome_sig: string? = nil
local last_agent_pane: number? = nil
local current_session_id: number? = nil
local current_session_name: string? = nil
local rr_cursor = 1
local poll_scheduled = false

local function is_trajectory_map_pane(p: any): boolean
	if type(p) ~= "table" then
		return false
	end
	local b = p.block
	return b == "trajectory.map" or b == "plugin.trajectory.map"
end

type LayoutContext = {
	session_by_id: { [number]: SessionInfo },
	tab_by_id: { [number]: TabInfo },
	tab_by_pane: { [number]: TabInfo },
	pane_by_id: { [number]: PaneInfo },
	focused_pane: number?,
	current_session_id: number?,
	current_session_name: string?,
	has_open_map: boolean,
	map_sessions: { [string]: number },
}

local function collect_layout_context(cx: WindowCx): LayoutContext
	local session_by_id: { [number]: SessionInfo } = {}
	local tab_by_id: { [number]: TabInfo } = {}
	local tab_by_pane: { [number]: TabInfo } = {}
	local pane_by_id: { [number]: PaneInfo } = {}
	local map_sessions: { [string]: number } = {}
	local has_open_map = false

	local ok_foc, foc = pcall(function()
		return cx.session:focused()
	end)
	local focused_pane: number? = if ok_foc and type(foc) == "number" then foc else nil

	local cur_sid: number? = nil
	local cur_sname: string? = nil
	local ok_sess, sessions = pcall(function()
		return cx.session:sessions()
	end)
	if ok_sess and type(sessions) == "table" then
		for _, s in sessions do
			if type(s) == "table" and type(s.id) == "number" then
				session_by_id[s.id] = s
				if s.current == true then
					cur_sid = s.id
					cur_sname = schema.as_str(s.name)
				end
			end
		end
	end

	local ok_tabs, tabs = pcall(function()
		return cx.session:tabs()
	end)
	if ok_tabs and type(tabs) == "table" then
		for _, t in tabs do
			if type(t) == "table" and type(t.id) == "number" then
				tab_by_id[t.id] = t
				if type(t.pane) == "number" then
					tab_by_pane[t.pane] = t
				end
			end
		end
	end

	local ok_panes, panes = pcall(function()
		return cx.session:panes()
	end)
	if ok_panes and type(panes) == "table" then
		for _, p in panes do
			if type(p) == "table" and type(p.pane) == "number" then
				pane_by_id[p.pane] = p
				if is_trajectory_map_pane(p) then
					has_open_map = true
					local tid = if type(p.tab) == "number" then p.tab else nil
					local t = (if tid then tab_by_id[tid] else nil) or tab_by_pane[p.pane]
					if t and type(t.session) == "number" then
						map_sessions[tostring(p.pane)] = t.session
					end
				end
			end
		end
	end

	-- Fallback: derive current session from focused pane when SessionInfo.current is absent
	if not cur_sid and focused_pane then
		local fp = pane_by_id[focused_pane]
		local ftid = if fp and type(fp.tab) == "number" then fp.tab else nil
		local ft = (if ftid then tab_by_id[ftid] else nil) or tab_by_pane[focused_pane]
		if ft and type(ft.session) == "number" then
			cur_sid = ft.session
			local sinfo = session_by_id[ft.session]
			cur_sname = if sinfo then schema.as_str(sinfo.name) else nil
		end
	end

	current_session_id = cur_sid
	current_session_name = cur_sname

	return {
		session_by_id = session_by_id,
		tab_by_id = tab_by_id,
		tab_by_pane = tab_by_pane,
		pane_by_id = pane_by_id,
		focused_pane = focused_pane,
		current_session_id = cur_sid,
		current_session_name = cur_sname,
		has_open_map = has_open_map,
		map_sessions = map_sessions,
	}
end

type ResolvedPaneMeta = {
	display_title: string,
	tab_name: string?,
	pane_title: string?,
	session_id: number?,
	session_name: string?,
	tab_id: number?,
	tab_pos: number?,
	cwd: string,
	repo_name: string?,
	is_current_session: boolean,
	source: "live-omp" | "live-acp",
	agent_label: string,
}

local function clean_opt_str(v: any): string?
	if type(v) ~= "string" then
		return nil
	end
	local trimmed = string.gsub(v, "^%s+", "")
	trimmed = string.gsub(trimmed, "%s+$", "")
	if trimmed == "" then
		return nil
	end
	return trimmed
end

local function resolve_pane_meta(cx: WindowCx, pane_id: number, ag: any, lctx: LayoutContext): ResolvedPaneMeta
	local p = lctx.pane_by_id[pane_id]
	local tid: number? = if p and type(p.tab) == "number" then p.tab else nil
	if not tid then
		local ok_to, found_tid = pcall(function()
			return cx.session:tab_of(pane_id)
		end)
		if ok_to and type(found_tid) == "number" then
			tid = found_tid
		end
	end
	local t = (if tid then lctx.tab_by_id[tid] else nil) or lctx.tab_by_pane[pane_id]

	local sid: number? = if t and type(t.session) == "number" then t.session else nil
	local sinfo = if sid then lctx.session_by_id[sid] else nil
	local sname: string? = if sinfo
		then clean_opt_str(sinfo.name)
		elseif p and p.parked == true then "Parked"
		else nil

	local tab_name = if t then clean_opt_str(t.name) else nil
	local pane_title = (if p then clean_opt_str(p.title) else nil) or (if t then clean_opt_str(t.title) else nil)
	local cwd = schema.as_str(ag.cwd)
		or (if p then schema.as_str(p.cwd) else nil)
		or (if t then schema.as_str(t.cwd) else nil)
		or ""
	local repo_name = schema.repo_name(cwd)

	-- Tern tab bar display priority: user-assigned TabInfo.name > PaneInfo.title > repo basename
	local display_title = tab_name or pane_title or repo_name or ("Agent #" .. tostring(pane_id))
	local is_cur = (sid ~= nil and lctx.current_session_id ~= nil and sid == lctx.current_session_id)

	local cmd = schema.as_str(ag.command)
	local detect_src = string.lower((pane_title or "") .. " " .. display_title)
	local source: "live-omp" | "live-acp" = "live-omp"
	local agent_label = "omp"
	if cmd and not string.find(string.lower(cmd), "omp", 1, true) then
		source = "live-acp"
		agent_label = cmd
	elseif string.find(detect_src, "antigravity", 1, true) then
		source = "live-acp"
		agent_label = "antigravity"
	elseif string.find(detect_src, "claude", 1, true) then
		source = "live-acp"
		agent_label = "claude"
	elseif string.find(detect_src, "codex", 1, true) then
		source = "live-acp"
		agent_label = "codex"
	elseif string.find(detect_src, "copilot", 1, true) then
		source = "live-acp"
		agent_label = "copilot"
	end

	return {
		display_title = display_title,
		tab_name = tab_name,
		pane_title = pane_title,
		session_id = sid,
		session_name = sname,
		tab_id = if t then t.id else tid,
		tab_pos = if t and type(t.position) == "number" then t.position else nil,
		cwd = cwd,
		repo_name = repo_name,
		is_current_session = is_cur,
		source = source,
		agent_label = agent_label,
	}
end

local function spans_to_text(spans: any): string
	if type(spans) == "string" then
		return spans
	end
	if type(spans) ~= "table" then
		return ""
	end
	local parts: { string } = {}
	for _, s in spans do
		if type(s) == "string" then
			table.insert(parts, s)
		elseif type(s) == "table" and type(s.t) == "string" then
			table.insert(parts, s.t)
		end
	end
	return table.concat(parts)
end

local function collect_node_text(node: any, out: { string }, budget: { bytes: number })
	if type(node) ~= "table" or budget.bytes <= 0 then
		return
	end
	local p = node.p
	if type(p) == "table" then
		local t = schema.as_str(p.text)
		if t then
			local slice = schema.utf8_slice(t, budget.bytes)
			table.insert(out, slice)
			budget.bytes -= #slice
		elseif p.spans ~= nil then
			local st = spans_to_text(p.spans)
			if st ~= "" then
				local slice = schema.utf8_slice(st, budget.bytes)
				table.insert(out, slice)
				budget.bytes -= #slice
			end
		end
	end
	if type(node.c) == "table" and budget.bytes > 0 then
		for _, child in node.c do
			if type(child) == "table" and type(child.p) == "table" and child.p.chatPart == "thought" then
				continue
			end
			collect_node_text(child, out, budget)
			if budget.bytes <= 0 then
				break
			end
		end
	end
end

local function extract_text_snippet(node: any, max_bytes: number): string
	local parts: { string } = {}
	collect_node_text(node, parts, { bytes = max_bytes })
	local joined = table.concat(parts, "\n")
	-- Strip ANSI escapes and normalize stray CRs so `ui.code` never overprints lines
	joined = string.gsub(joined, "\27%[[0-9;?]*[A-Za-z]", "")
	joined = string.gsub(joined, "\r\n", "\n")
	joined = string.gsub(joined, "\r", "\n")
	joined = string.gsub(joined, "^%s+", "")
	joined = string.gsub(joined, "%s+$", "")
	return joined
end

local function extract_checklist_from_node(node: any): { ChecklistItem }
	local items: { ChecklistItem } = {}
	local p = if type(node) == "table" then node.p else nil
	if type(p) ~= "table" then
		return items
	end
	if type(p.phases) == "table" then
		for _, ph in p.phases do
			if type(ph) == "table" and type(ph.items) == "table" then
				local ph_title = spans_to_text(ph.title)
				for _, it in ph.items do
					if type(it) == "table" then
						local txt = spans_to_text(it.text)
						if txt ~= "" then
							local st = schema.as_str(it.status) or "pending"
							table.insert(items, {
								text = txt,
								done = (st == "done" or st == "dropped"),
								active = (st == "active"),
								phase = if ph_title ~= "" then ph_title else nil,
							})
						end
					end
				end
			end
		end
	end
	return items
end

local function extract_dock_checklist(cx: WindowCx, pane_id: number): { ChecklistItem }
	local ok, dock_surf = pcall(function()
		return cx.session:surface(pane_id, { root = "dock", depth = 6, nodes = 80, max_chars = 6000 })
	end)
	if not ok or type(dock_surf) ~= "table" then
		return {}
	end
	local found: { ChecklistItem } = {}
	local function scan(node: any, depth: number)
		if type(node) ~= "table" or depth > 6 or #found > 0 then
			return
		end
		if node.k == "checklist" then
			local ck = extract_checklist_from_node(node)
			if #ck > 0 then
				found = ck
				return
			end
		end
		if type(node.c) == "table" then
			for _, ch in node.c do
				scan(ch, depth + 1)
			end
		end
	end
	if type(dock_surf.dock) == "table" then
		scan(dock_surf.dock, 0)
	elseif type(dock_surf.main) == "table" then
		scan(dock_surf.main, 0)
	end
	return found
end

local function extract_surface_events(
	surf: any,
	pane_id: number,
	agent_state: string
): ({ TrajectoryEvent }, { ChecklistItem }, string?)
	local events: { TrajectoryEvent } = {}
	local checklist: { ChecklistItem } = {}
	local pending_thought: string? = nil
	local last_reply: string? = nil
	local idx = 0

	local function next_id(prefix: string, raw_id: any): string
		idx += 1
		if type(raw_id) == "string" and raw_id ~= "" then
			return prefix .. ":" .. raw_id
		end
		return prefix .. ":" .. tostring(idx)
	end

	local function walk(node: any, depth: number)
		if type(node) ~= "table" or depth > 10 or #events >= 80 then
			return
		end
		local k = schema.as_str(node.k) or ""
		local p = if type(node.p) == "table" then node.p else {}
		local chat_part = schema.as_str(p.chatPart)
		local role = schema.as_str(p.role) or ""

		if chat_part == "prompt" then
			local txt = extract_text_snippet(node, 320)
			if txt ~= "" then
				table.insert(events, {
					node_id = next_id("prompt", node.id),
					pane = pane_id,
					kind = "prompt",
					title = schema.truncate(txt, 44),
					detail = txt,
					status = "done",
				})
				pending_thought = nil
			end
			return
		end

		if chat_part == "thought" then
			local txt = extract_text_snippet(node, 220)
			if txt ~= "" then
				pending_thought = schema.truncate(txt, 160)
			end
			return
		end

		if k == "checklist" then
			local ck = extract_checklist_from_node(node)
			if #ck > 0 then
				checklist = ck
				table.insert(events, {
					node_id = next_id("plan", node.id),
					pane = pane_id,
					kind = "plan",
					title = string.format("Execution Plan (%d items)", #ck),
					status = "done",
					rationale = pending_thought,
					checklist = ck,
				})
				pending_thought = nil
			end
			return
		end

		if k == "questions" then
			local q_title = "User Decision Gate"
			if type(p.items) == "table" and type(p.items[1]) == "table" then
				local first_prompt = spans_to_text(p.items[1].prompt)
				if first_prompt ~= "" then
					q_title = schema.truncate(first_prompt, 44)
				end
			end
			table.insert(events, {
				node_id = next_id("gate", node.id),
				pane = pane_id,
				kind = "gate",
				title = q_title,
				status = if agent_state == "waiting_input" then "waiting" else "done",
				rationale = pending_thought or "Waiting for user input / choice",
			})
			pending_thought = nil
			return
		end

		if k == "agent" then
			local title = schema.as_str(p.title) or schema.as_str(p.name) or "Subagent"
			local st = schema.normalize_status(p.status)
			local model = schema.as_str(p.model)
			local took = schema.as_num(p.took) or schema.as_num(p.age)
			local detail = extract_text_snippet(node, 320)
			table.insert(events, {
				node_id = next_id("sub", node.id),
				pane = pane_id,
				kind = "subagent",
				edge_kind = "fork",
				tool_name = "agent",
				title = schema.truncate(title, 40),
				target = schema.as_str(p.target) or model,
				status = st,
				took_ms = took,
				model = model,
				rationale = pending_thought or "Parallel subagent delegation",
				detail = if detail ~= "" then detail else nil,
			})
			pending_thought = nil
			return
		end

		if k == "tool" then
			local tool_name = schema.as_str(p.name) or "tool"
			local intent = schema.as_str(p.intent)
			local title_raw = intent or schema.as_str(p.title) or tool_name
			local target_raw = schema.as_str(p.command) or spans_to_text(p.target)
			local target = if target_raw ~= "" then schema.utf8_slice(target_raw, 220) else nil
			local st = schema.normalize_status(p.status)
			local took = schema.as_num(p.took) or schema.as_num(p.age)
			local exit_code = schema.as_num(p.exit)
			local access = schema.as_str(p.access)
			local out_txt = extract_text_snippet(node, 560)
			local diff_txt: string? = nil

			if type(node.c) == "table" then
				for _, ch in node.c do
					if type(ch) == "table" and ch.k == "diff" and type(ch.p) == "table" then
						local dt = schema.as_str(ch.p.text)
						if dt then
							diff_txt = schema.utf8_slice(dt, 720)
						end
						break
					elseif type(ch) == "table" and ch.k == "checklist" then
						local ck = extract_checklist_from_node(ch)
						if #ck > 0 then
							checklist = ck
						end
					end
				end
			end

			local lower_tn = string.lower(tool_name)
			if lower_tn == "todo" or lower_tn == "todowrite" then
				local parsed_ck = schema.parse_todo_text(out_txt)
				if #parsed_ck > 0 then
					checklist = parsed_ck
				end
			end

			local ev_kind = if st == "waiting"
				then "gate"
				elseif lower_tn == "todo" or lower_tn == "todowrite" then "plan"
				else "tool_call"
			table.insert(events, {
				node_id = next_id("tool", node.id),
				pane = pane_id,
				kind = ev_kind,
				tool_name = tool_name,
				access = access,
				title = schema.truncate(title_raw, 42),
				target = target,
				status = st,
				took_ms = took,
				exit_code = exit_code,
				rationale = if st == "error" or st == "waiting" or ev_kind == "plan" then pending_thought else nil,
				output = if out_txt ~= "" and not diff_txt then out_txt else nil,
				diff = diff_txt,
				checklist = if ev_kind == "plan" and #checklist > 0 then checklist else nil,
			})
			if st == "error" or st == "waiting" or ev_kind == "plan" then
				pending_thought = nil
			end
			return
		end

		local omp_tool = string.match(role, "^omp%.tool%.([^%.]+)")
		if k == "card" and omp_tool and omp_tool ~= "spotlight" then
			local head = spans_to_text(p.head)
			local st = schema.normalize_status(p.status)
			local out_txt = extract_text_snippet(node, 420)
			table.insert(events, {
				node_id = next_id("card", node.id),
				pane = pane_id,
				kind = "tool_call",
				tool_name = omp_tool,
				title = schema.truncate(if head ~= "" then head else omp_tool, 42),
				status = st,
				output = if out_txt ~= "" then out_txt else nil,
			})
			return
		end

		if k == "trace" and type(p.lines) == "table" then
			for li, line in p.lines do
				if type(line) == "table" and #events < 80 then
					local ltitle = schema.as_str(line.title) or "Step"
					local ltarget = schema.as_str(line.target)
					local lst = schema.normalize_status(line.status)
					table.insert(events, {
						node_id = next_id("tr", schema.as_str(line.id) or tostring(li)),
						pane = pane_id,
						kind = "tool_call",
						title = schema.truncate(ltitle, 42),
						target = if ltarget then schema.utf8_slice(ltarget, 180) else nil,
						status = lst,
						took_ms = schema.as_num(line.took) or schema.as_num(line.age),
						detail = schema.as_str(line.detail),
					})
				end
			end
			return
		end

		if type(node.c) == "table" then
			for _, child in node.c do
				walk(child, depth + 1)
			end
		end

		if chat_part == "reply" and #events > 0 then
			local snippet = extract_text_snippet(node, 420)
			local is_thinking = string.match(snippet, "^Thinking") ~= nil or string.match(snippet, "^Thought for ") ~= nil
			if snippet ~= "" and #snippet >= 12 and not is_thinking then
				last_reply = snippet
				local last_ev = events[#events]
				if last_ev and last_ev.kind ~= "reply" then
					table.insert(events, {
						node_id = next_id("reply", node.id),
						pane = pane_id,
						kind = "reply",
						title = schema.truncate(snippet, 42),
						detail = snippet,
						status = if agent_state == "working" then "running" else "done",
					})
				end
			end
		end
	end

	if type(surf) == "table" and type(surf.main) == "table" then
		walk(surf.main, 0)
	end
	return events, checklist, last_reply
end

local function extract_transcript_events(
	cx: WindowCx,
	pane_id: number,
	agent_state: string
): ({ TrajectoryEvent }, { ChecklistItem }, string?)
	local ok, msgs = pcall(function()
		return cx.agents:transcript(pane_id, { last = 28 })
	end)
	if not ok or type(msgs) ~= "table" then
		return {}, {}, nil
	end
	local events: { TrajectoryEvent } = {}
	local checklist: { ChecklistItem } = {}
	local last_reply: string? = nil
	local seq = 0

	for _, msg in msgs do
		if type(msg) ~= "table" or #events >= 80 then
			continue
		end
		local role = schema.as_str(msg.role) or "assistant"
		local text = schema.as_str(msg.text) or ""
		if role == "user" and text ~= "" then
			seq += 1
			table.insert(events, {
				node_id = "msg-" .. tostring(seq),
				pane = pane_id,
				kind = "prompt",
				title = schema.truncate(text, 44),
				detail = schema.utf8_slice(text, 340),
				status = "done",
			})
		else
			if type(msg.tools) == "table" then
				for _, t in msg.tools do
					if type(t) == "table" and #events < 80 then
						seq += 1
						local tname = schema.as_str(t.name) or "tool"
						local target = schema.as_str(t.target)
						local st = schema.normalize_status(t.status)
						local raw_txt = schema.as_str(t.text)
						local lower_tn = string.lower(tname)

						if (lower_tn == "todo" or lower_tn == "todowrite") and raw_txt then
							local ck = schema.parse_todo_text(raw_txt)
							if #ck > 0 then
								checklist = ck
							end
						end

						local ev_kind = if lower_tn == "todo" or lower_tn == "todowrite"
							then "plan"
							elseif st == "waiting" then "gate"
							else "tool_call"

						table.insert(events, {
							node_id = "trtool-" .. tostring(seq),
							pane = pane_id,
							kind = ev_kind,
							tool_name = tname,
							title = schema.truncate(target or tname, 42),
							target = if target then schema.utf8_slice(target, 200) else nil,
							status = st,
							output = if raw_txt then schema.utf8_slice(raw_txt, 480) else nil,
							checklist = if ev_kind == "plan" and #checklist > 0 then checklist else nil,
						})
					end
				end
			end
			if text ~= "" and #events < 80 then
				local is_thinking = string.match(text, "^Thinking") ~= nil or string.match(text, "^Thought for ") ~= nil
				if not is_thinking then
					last_reply = schema.utf8_slice(text, 520)
					seq += 1
					table.insert(events, {
						node_id = "reply-" .. tostring(seq),
						pane = pane_id,
						kind = "reply",
						title = schema.truncate(text, 42),
						detail = schema.utf8_slice(text, 360),
						status = if agent_state == "working" then "running" else "done",
					})
				end
			end
		end
	end
	return events, checklist, last_reply
end

local function flush_index(
	live_panes: { [number]: boolean },
	lctx: LayoutContext,
	now_ms: number,
	write_disk: boolean
)
	local runs: { RunIndexEntry } = {}
	local sig_parts: { string } = {}
	for pane_id, entry in cached_entries do
		if live_panes[pane_id] then
			table.insert(runs, entry)
			table.insert(
				sig_parts,
				string.format(
					"%d:%s:%s:%s:%s:%s:%d:%s:%d/%d",
					pane_id,
					entry.state,
					entry.title,
					entry.session_name or "",
					if entry.is_current_session then "1" else "0",
					entry.phase or "",
					entry.tab_pos or 0,
					tostring(entry.progress_pct or -1),
					entry.plan_done or 0,
					entry.plan_total or 0
				)
			)
		else
			cached_entries[pane_id] = nil
			cached_checklists[pane_id] = nil
			written_hashes[RUNS_DIR .. "/pane-" .. tostring(pane_id) .. ".json"] = nil
		end
	end

	-- Deterministic order so semantic hash stays identical when nothing changed
	table.sort(runs, function(a, b)
		local ac = if a.is_current_session then 1 else 0
		local bc = if b.is_current_session then 1 else 0
		if ac ~= bc then
			return ac > bc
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

	-- Gate index.json disk I/O to when a Trajectory Map block is open (or being opened)
	if write_disk then
		local payload = {
			current_session_id = lctx.current_session_id,
			current_session_name = lctx.current_session_name,
			focused_pane = lctx.focused_pane,
			last_agent_pane = last_agent_pane,
			map_sessions = lctx.map_sessions,
			runs = tern.json.array(runs),
		}
		local semantic_json = tern.json.encode(payload)
		local ih = tern.sha256(semantic_json)
		if ih ~= last_index_hash then
			local out_json = tern.json.encode({
				updated_at = now_ms,
				current_session_id = lctx.current_session_id,
				current_session_name = lctx.current_session_name,
				focused_pane = lctx.focused_pane,
				last_agent_pane = last_agent_pane,
				map_sessions = lctx.map_sessions,
				runs = tern.json.array(runs),
			})
			if pcall(tern.fs.write, INDEX_FILE, out_json) then
				last_index_hash = ih
			end
		end
	end

	table.sort(sig_parts)
	local csig = tostring(lctx.current_session_id or 0)
		.. "#"
		.. tostring(lctx.focused_pane or 0)
		.. "#"
		.. table.concat(sig_parts, "|")
	if csig ~= last_chrome_sig then
		last_chrome_sig = csig
		pcall(tern.chrome.refresh)
	end
end

local function capture_one_agent(cx: WindowCx, ag: any, meta: ResolvedPaneMeta, now_ms: number)
	local pane_id = ag.pane
	local ag_state_raw = schema.as_str(ag.state) or "idle"
	local model = schema.as_str(ag.model)
	local last_msg = schema.as_str(ag.last_message)
	local display_title = meta.display_title
	local source = meta.source
	local agent_label = meta.agent_label
	local cwd = meta.cwd

	-- 1. Direct `dock` read (<0.5ms) for live Execution Plan checklist
	local checklist = extract_dock_checklist(cx, pane_id)

	-- 2. Shallow `main` surface read
	local ok_surf, surf = pcall(function()
		return cx.session:surface(pane_id, { depth = 4, nodes = 300, max_chars = 12000 })
	end)
	local events: { TrajectoryEvent } = {}
	local surf_ck: { ChecklistItem } = {}
	local last_reply: string? = nil
	local surf_truncated = false
	if ok_surf and type(surf) == "table" then
		events, surf_ck, last_reply = extract_surface_events(surf, pane_id, ag_state_raw)
		if #checklist == 0 and #surf_ck > 0 then
			checklist = surf_ck
		end
		if
			(type(surf.more) == "number" and surf.more > 0)
			or (type(surf.main) == "table" and type(surf.main.more) == "number" and surf.main.more > 0)
		then
			surf_truncated = true
		end
	end

	-- 3. Tail fallback via `transcript({ last = 28 })` so long sessions always show latest user prompts + steps
	if #events == 0 or (surf_truncated and source == "live-omp") then
		local tail_events, tail_ck, tail_reply = extract_transcript_events(cx, pane_id, ag_state_raw)
		if #tail_events > 0 then
			events = tail_events
		end
		if #checklist == 0 and #tail_ck > 0 then
			checklist = tail_ck
		end
		if tail_reply and tail_reply ~= "" then
			last_reply = tail_reply
		end
	end

	if #checklist > 0 then
		cached_checklists[pane_id] = checklist
	elseif cached_checklists[pane_id] then
		checklist = cached_checklists[pane_id]
	end

	local is_placeholder = false
	if #events == 0 then
		is_placeholder = true
		local init_status: schema.NodeStatus = if ag_state_raw == "working"
			then "running"
			elseif ag_state_raw == "waiting_input" then "waiting"
			else "pending"
		table.insert(events, {
			node_id = "init-" .. tostring(pane_id),
			pane = pane_id,
			kind = "prompt",
			title = schema.truncate(display_title, 44),
			detail = if last_msg then schema.utf8_slice(last_msg, 240) else ("Active " .. agent_label .. " session"),
			status = init_status,
			model = model,
		})
	end

	local run_state: "idle" | "working" | "waiting_input" | "done" | "error" | "exited" = "idle"
	if ag_state_raw == "working" then
		run_state = "working"
	elseif ag_state_raw == "waiting_input" then
		run_state = "waiting_input"
	elseif ag_state_raw == "exited" then
		run_state = "exited"
	elseif #events > 1 then
		run_state = "done"
	end

	local done_c = 0
	local err_c = 0
	local files_seen: { [string]: boolean } = {}
	local files_count = 0
	for _, ev in events do
		local st = schema.normalize_status(ev.status)
		if st == "done" then
			done_c += 1
		elseif st == "error" then
			err_c += 1
		end
		local tn = string.lower(ev.tool_name or "")
		if (tn == "edit" or tn == "write" or ev.kind == "edit") and type(ev.target) == "string" then
			for part in string.gmatch(ev.target, "[^,%s]+") do
				local clean = string.gsub(part, ":%d[%d%-:,]*$", "")
				if clean ~= "" and not files_seen[clean] and (string.find(clean, "%.", 1) or string.find(clean, "/", 1, true)) then
					files_seen[clean] = true
					files_count += 1
				end
			end
		end
	end

	local plan_done = 0
	local plan_total = #checklist
	for _, ci in checklist do
		if ci.done then
			plan_done += 1
		end
	end

	local pct: number? = nil
	if plan_total > 0 then
		pct = math.floor((plan_done / plan_total) * 100 + 0.5)
	elseif #events > 0 and not is_placeholder then
		pct = if run_state == "done" or run_state == "exited"
			then 100
			else math.min(95, math.floor((done_c / #events) * 100 + 0.5))
	end

	local phase = if run_state == "waiting_input"
		then "Waiting"
		elseif err_c > 0 and run_state ~= "done" then "Error"
		elseif run_state == "working" then "Working"
		elseif run_state == "done" then "Done"
		else "Idle"

	local final_summary = last_reply or (if last_msg then schema.utf8_slice(last_msg, 520) else nil)
	local run_id = "pane:" .. tostring(pane_id)
	local file_name = "pane-" .. tostring(pane_id) .. ".json"
	local file_path = RUNS_DIR .. "/" .. file_name
	local prev = cached_entries[pane_id]

	-- Hash semantic payload (excluding wall-clock updated_at) so idle panes trigger zero disk writes
	local record: RunRecord = {
		run_id = run_id,
		title = display_title,
		tab_name = meta.tab_name,
		pane_title = meta.pane_title,
		session_id = meta.session_id,
		session_name = meta.session_name,
		repo_name = meta.repo_name,
		source = source,
		pane = pane_id,
		cwd = cwd,
		agent = agent_label,
		model = model,
		state = run_state,
		updated_at = 0,
		events = events,
		checklist = if plan_total > 0 then checklist else nil,
		final_summary = final_summary,
	}

	local sem_hash = tern.sha256(tern.json.encode(record))
	local entry_updated_at = if prev and prev.updated_at then prev.updated_at else now_ms
	if written_hashes[file_path] ~= sem_hash then
		record.updated_at = now_ms
		if pcall(tern.fs.write, file_path, tern.json.encode(record)) then
			written_hashes[file_path] = sem_hash
			entry_updated_at = now_ms
		end
	end

	cached_entries[pane_id] = {
		run_id = run_id,
		title = display_title,
		tab_name = meta.tab_name,
		pane_title = meta.pane_title,
		session_id = meta.session_id,
		session_name = meta.session_name,
		tab_id = meta.tab_id,
		tab_pos = meta.tab_pos,
		repo_name = meta.repo_name,
		is_current_session = meta.is_current_session,
		content_hash = sem_hash,
		source = source,
		pane = pane_id,
		cwd = cwd,
		agent = agent_label,
		model = model,
		state = run_state,
		updated_at = entry_updated_at,
		file = file_name,
		node_count = #events,
		progress_pct = pct,
		phase = phase,
		plan_done = plan_done,
		plan_total = plan_total,
		files_count = files_count,
	}
end

local function capture_step(cx: WindowCx, target_pane: number?, max_deep: number, force_disk: boolean?): (boolean, boolean)
	ensure_dirs()
	local started = tern.now()
	local lctx = collect_layout_context(cx)

	local ok_list, agents = pcall(function()
		return cx.agents:list()
	end)
	if not ok_list or type(agents) ~= "table" then
		return false, lctx.has_open_map
	end

	local now_ms = math.floor(tern.now())
	local live_panes: { [number]: boolean } = {}
	local meta_by_pane: { [number]: ResolvedPaneMeta } = {}
	local allow_deep = (lctx.has_open_map or force_disk == true) and max_deep > 0
	local queue: { any } = {}
	local any_active = false

	for _, ag in agents do
		if type(ag) ~= "table" or type(ag.pane) ~= "number" then
			continue
		end
		local pid = ag.pane
		live_panes[pid] = true
		if lctx.focused_pane == pid then
			last_agent_pane = pid
		end

		local st = schema.as_str(ag.state) or "idle"
		if st == "working" or st == "waiting_input" then
			any_active = true
		end

		local meta = resolve_pane_meta(cx, pid, ag, lctx)
		meta_by_pane[pid] = meta

		local existing = cached_entries[pid]
		local file_path = RUNS_DIR .. "/pane-" .. tostring(pid) .. ".json"
		if not existing then
			cached_entries[pid] = {
				run_id = "pane:" .. tostring(pid),
				title = meta.display_title,
				tab_name = meta.tab_name,
				pane_title = meta.pane_title,
				session_id = meta.session_id,
				session_name = meta.session_name,
				tab_id = meta.tab_id,
				tab_pos = meta.tab_pos,
				repo_name = meta.repo_name,
				is_current_session = meta.is_current_session,
				content_hash = written_hashes[file_path],
				source = meta.source,
				pane = pid,
				cwd = meta.cwd,
				agent = meta.agent_label,
				model = schema.as_str(ag.model),
				state = st,
				updated_at = now_ms,
				file = "pane-" .. tostring(pid) .. ".json",
				phase = if st == "working"
					then "Working"
					elseif st == "waiting_input" then "Waiting"
					else "Idle",
			}
		else
			-- Always refresh Tab/Session/Title/State metadata immediately (pure in-memory, 0 surface I/O)
			existing.title = meta.display_title
			existing.tab_name = meta.tab_name
			existing.pane_title = meta.pane_title
			existing.session_id = meta.session_id
			existing.session_name = meta.session_name
			existing.tab_id = meta.tab_id
			existing.tab_pos = meta.tab_pos
			existing.repo_name = meta.repo_name
			existing.is_current_session = meta.is_current_session
			existing.cwd = meta.cwd
			existing.agent = meta.agent_label
			existing.model = schema.as_str(ag.model) or existing.model
			if st == "working" or st == "waiting_input" or st == "exited" then
				existing.state = st
				existing.phase = if st == "working"
					then "Working"
					elseif st == "waiting_input" then "Waiting"
					else "Exited"
			elseif st == "idle" and existing.state ~= "done" then
				existing.state = "idle"
				existing.phase = "Idle"
			end
		end

		if allow_deep then
			if target_pane and pid == target_pane then
				table.insert(queue, 1, ag)
			elseif
				st == "working"
				or st == "waiting_input"
				or (meta.is_current_session and not written_hashes[file_path])
			then
				table.insert(queue, ag)
			end
		end
	end

	-- Clear last_agent_pane if that agent closed
	if last_agent_pane and not live_panes[last_agent_pane] then
		last_agent_pane = nil
	end

	if allow_deep and #agents > 0 then
		if rr_cursor > #agents then
			rr_cursor = 1
		end
		local rr_ag = agents[rr_cursor]
		rr_cursor += 1
		if type(rr_ag) == "table" and type(rr_ag.pane) == "number" then
			table.insert(queue, rr_ag)
		end
	end

	if allow_deep then
		local captured = 0
		local seen_q: { [number]: boolean } = {}
		for _, ag in queue do
			if captured >= max_deep or (tern.now() - started) > 16 then
				break
			end
			if not seen_q[ag.pane] then
				seen_q[ag.pane] = true
				local meta = meta_by_pane[ag.pane]
				if meta then
					capture_one_agent(cx, ag, meta, now_ms)
					captured += 1
				end
			end
		end
	end

	flush_index(live_panes, lctx, now_ms, lctx.has_open_map or force_disk == true)
	return any_active, lctx.has_open_map
end

local function ensure_poll_loop()
	if poll_scheduled then
		return
	end
	poll_scheduled = true
	local function tick(cx: WindowCx?)
		if not cx then
			poll_scheduled = false
			return
		end
		local active, has_map = capture_step(cx, nil, 1, false)
		-- Idle throttle: 3s pure in-memory metadata check when no Trajectory Map is open
		local delay = if not has_map then 3000 elseif active then 1100 else 2500
		tern.timer(delay, tick)
	end
	tern.timer(350, tick)
end

tern.on("window_start", function(cx)
	capture_step(cx, cx.session:focused(), 1, false)
	ensure_poll_loop()
end)

tern.on("focus", function(ev, cx)
	local pid = ev.pane
	if type(pid) == "number" and cached_entries[pid] then
		last_agent_pane = pid
	end
	capture_step(cx, if type(pid) == "number" then pid else nil, 1, false)
end)

tern.on("title", function(_ev, cx)
	capture_step(cx, nil, 0, false)
end)

tern.on("cwd", function(_ev, cx)
	capture_step(cx, nil, 0, false)
end)

tern.on("tab_created", function(_ev, cx)
	capture_step(cx, nil, 0, false)
end)

tern.on("tab_closed", function(_ev, cx)
	capture_step(cx, nil, 0, false)
end)

tern.on("pane_created", function(ev, cx)
	capture_step(cx, if type(ev.pane) == "number" then ev.pane else nil, 1, false)
end)

tern.on("agent_state", function(ev, cx)
	capture_step(cx, ev.pane, 1, false)
end)

tern.on("agent_finished", function(ev, cx)
	capture_step(cx, ev.pane, 1, false)
end)

tern.on("pane_closed", function(_ev, cx)
	capture_step(cx, nil, 0, false)
end)

ensure_poll_loop()

-- ============================================================================
-- Status Bar Button (`tern.chrome.status`) & Rich Hover Widget (`tern.chrome.widget`)
-- Both are strictly pure, in-memory (<0.3ms, well within 4ms chrome formatter budget).
-- ============================================================================

local function summarize_for_chrome(focused_pane: number?): (string, string, number?, { WidgetCardRow })
	local active = 0
	local waiting = 0
	local total = 0
	local list: { RunIndexEntry } = {}
	for _, entry in cached_entries do
		total += 1
		if entry.state == "working" then
			active += 1
		elseif entry.state == "waiting_input" then
			waiting += 1
		end
		table.insert(list, entry)
	end
	table.sort(list, function(a, b)
		local ac = if a.is_current_session then 1 else 0
		local bc = if b.is_current_session then 1 else 0
		if ac ~= bc then
			return ac > bc
		end
		local aw = if a.state == "waiting_input" then 2 elseif a.state == "working" then 1 else 0
		local bw = if b.state == "waiting_input" then 2 elseif b.state == "working" then 1 else 0
		if aw ~= bw then
			return aw > bw
		end
		local at = a.tab_pos or 9999
		local bt = b.tab_pos or 9999
		if at ~= bt then
			return at < bt
		end
		return (a.pane or 0) < (b.pane or 0)
	end)

	local focused = if focused_pane then cached_entries[focused_pane] else nil
	local text = "Trajectory"
	local tone = "muted"
	local progress_val: number? = nil

	if focused then
		if focused.state == "waiting_input" then
			text = "Traj · Waiting"
			tone = "warning"
		elseif type(focused.plan_total) == "number" and focused.plan_total > 0 then
			text = string.format("Traj · %d/%d", focused.plan_done or 0, focused.plan_total)
			tone = if focused.state == "working" then "accent" else "success"
			progress_val = (focused.plan_done or 0) / focused.plan_total
		elseif type(focused.progress_pct) == "number" then
			text = string.format("Traj · %d%%", focused.progress_pct)
			tone = if focused.state == "working" then "accent" else "success"
			progress_val = focused.progress_pct / 100
		elseif focused.state == "working" then
			text = "Traj · Working"
			tone = "accent"
		else
			text = "Trajectory"
			tone = "neutral"
		end
	elseif waiting > 0 then
		text = string.format("Traj · %d gate", waiting)
		tone = "warning"
	elseif active > 0 then
		text = string.format("Traj · %d active", active)
		tone = "accent"
	elseif total > 0 then
		text = string.format("Traj · %d", total)
		tone = "neutral"
	end

	-- Rich hover card rows (shown when resting pointer on the widget in the status bar)
	local rows: { WidgetCardRow } = {}
	table.insert(rows, {
		id = "summary",
		label = "Agents",
		text = string.format("%d active · %d waiting · %d total", active, waiting, total),
		tone = if waiting > 0 then "warn" elseif active > 0 then "accent" else "muted",
		actions = { { id = "open_demo", label = "Demo" } },
	})

	if focused then
		local plan_txt = if type(focused.plan_total) == "number" and focused.plan_total > 0
			then string.format("Plan %d/%d", focused.plan_done or 0, focused.plan_total)
			elseif type(focused.progress_pct) == "number" then (tostring(focused.progress_pct) .. "%")
			else (focused.phase or focused.state)
		local ftxt = if type(focused.files_count) == "number" and focused.files_count > 0
			then string.format(" · %d files", focused.files_count)
			else ""
		table.insert(rows, {
			id = focused.run_id,
			label = "Current",
			text = string.format("%s · %s%s", schema.truncate(focused.title, 28), plan_txt, ftxt),
			tone = if focused.state == "waiting_input"
				then "warn"
				elseif focused.state == "working" then "accent"
				else "ok",
			actions = {
				{ id = "open_run", label = "Tab" },
				{ id = "open_beside", label = "Beside" },
			},
		})
	end

	for _, e in list do
		if #rows >= 10 then
			break
		end
		if not focused or e.run_id ~= focused.run_id then
			local pt = if type(e.plan_total) == "number" and e.plan_total > 0
				then string.format("%d/%d", e.plan_done or 0, e.plan_total)
				elseif type(e.progress_pct) == "number" then (tostring(e.progress_pct) .. "%")
				else (e.phase or e.state)
			local rtone = if e.state == "waiting_input"
				then "warn"
				elseif e.state == "error" then "error"
				elseif e.state == "working" then "accent"
				else "ok"
			local acts: { WidgetCardButton } = { { id = "open_run", label = "Map" } }
			if e.pane then
				table.insert(acts, { id = "focus_run", label = "Focus" })
			end
			local sess_tag = if not e.is_current_session and e.session_name
				then schema.truncate(e.session_name, 14)
				else (e.agent or "agent")
			table.insert(rows, {
				id = e.run_id,
				label = schema.truncate(sess_tag, 14),
				text = string.format("%s · %s", schema.truncate(e.title, 28), pt),
				tone = rtone,
				actions = acts,
			})
		end
	end

	return text, tone, progress_val, rows
end

-- 1. Immediate zero-config clickable status bar button (shows right beside `Projects` in `#widgetbar`)
tern.chrome.status(function(pane)
	local text, tone = summarize_for_chrome(if pane then pane.pane else nil)
	return {
		{
			text = text,
			icon = "flow",
			tone = tone,
			command = "plugin.trajectory.open",
		},
	}
end)

-- 2. Dedicated status bar widget (`trajectory/trajectory`) with rich hover card & progress ring/bar
tern.chrome.widget("trajectory", {
	name = "Trajectory Map",
	description = "Click to open trajectory in a new tab; hover for live plan progress & agent status",
	icon = "flow",
	styles = { "ring", "bar", "text" },
	render = function(pane)
		local text, tone, val, rows = summarize_for_chrome(if pane then pane.pane else nil)
		return {
			text = text,
			icon = "flow",
			tone = tone,
			value = val,
			command = "plugin.trajectory.open",
			card = rows,
		}
	end,
})

local function build_open_args(target_run: string?, follow_focused: boolean): { string }
	local args: { string } = {}
	if target_run and target_run ~= "" then
		table.insert(args, target_run)
	end
	if current_session_id then
		table.insert(args, "--session=" .. tostring(current_session_id))
	end
	if follow_focused then
		table.insert(args, "--follow")
	end
	return args
end

tern.on("widget_action", function(ev, cx)
	if ev.widget ~= "trajectory" then
		return false
	end
	if ev.act == "open_demo" then
		cx:new_block("trajectory.map", { "--demo" }, "tab")
		return true
	elseif (ev.act == "open_run" or ev.act == "open_beside") and type(ev.row) == "string" then
		local pid = tonumber(string.match(ev.row, "^pane:(%d+)$"))
		capture_step(cx, pid, 2, true)
		if ev.act == "open_beside" then
			cx:new_block("trajectory.map", build_open_args(ev.row, true), "beside", { ratio = 0.45 })
		else
			cx:new_block("trajectory.map", build_open_args(ev.row, false), "tab")
		end
		return true
	elseif ev.act == "focus_run" and type(ev.row) == "string" then
		local pid = tonumber(string.match(ev.row, "^pane:(%d+)$"))
		if pid then
			cx.layout:focus(pid)
			return true
		end
	end
	return false
end)

-- Read-only link router for Host Block -> Window Half actions
tern.route.link(function(link, cx)
	local rest = string.match(link.url, "^tern%-trajectory://(.+)$")
	if not rest then
		return nil
	end

	local cap_pane = tonumber(string.match(rest, "^capture%?pane=(%d+)$"))
	if cap_pane then
		capture_step(cx, cap_pane, 1, true)
		return { handled = true }
	end

	if rest == "refresh" then
		capture_step(cx, last_agent_pane or cx.session:focused(), 3, true)
		cx:toast("info", "Trajectory synced", "Captured latest agent plan & outcomes")
		return { handled = true }
	end

	local focus_pane = tonumber(string.match(rest, "^focus%?pane=(%d+)$"))
	if focus_pane then
		cx.layout:focus(focus_pane)
		return { handled = true }
	end

	if rest == "whiteboard" then
		if not tern.fs.exists(EXPORT_WB_FILE) then
			cx:toast("error", "Whiteboard export missing", "No trajectory data to export")
			return { handled = true }
		end
		local ok_r, raw = pcall(tern.fs.read, EXPORT_WB_FILE, 2 * 1024 * 1024)
		local ok_d, payload = pcall(tern.json.decode, if ok_r then raw else "")
		if not ok_d or type(payload) ~= "table" or type(payload.edits) ~= "table" then
			cx:toast("error", "Invalid whiteboard payload")
			return { handled = true }
		end
		local edits = payload.edits
		local title = schema.as_str(payload.title) or "Trajectory"
		cx.whiteboard:open({ how = "tab", focus = true }):next(function(wb_pane, err, wcx)
			if err or not wb_pane or not wcx then
				if wcx then
					wcx:toast("error", "Could not open Whiteboard", tostring(err))
				end
				return
			end
			local ok_e, eerr = pcall(function()
				wcx.whiteboard:edit(wb_pane, edits)
			end)
			if ok_e then
				wcx:toast("success", "Exported to Tern Whiteboard", title)
			else
				wcx:toast("error", "Whiteboard edit failed", tostring(eerr))
			end
		end)
		return { handled = true }
	end

	return { handled = true }
end)

-- File route: opening `*.traj.jsonl` launches Trajectory Map directly
tern.route.open(function(req, _cx)
	if string.match(string.lower(req.path), "%.traj%.jsonl$") and req.how ~= "replace" then
		return { block = "trajectory.map", args = { req.path } }
	end
	return nil
end)

-- Palette commands & shortcuts (default open in NEW TAB for full-window space; also offers Beside split!)
local function pick_open_target(focused: number?): string?
	if focused and cached_entries[focused] then
		return "pane:" .. tostring(focused)
	end
	if last_agent_pane then
		local le = cached_entries[last_agent_pane]
		if le and (current_session_id == nil or le.session_id == current_session_id) then
			return "pane:" .. tostring(last_agent_pane)
		end
	end
	-- Prefer first agent in the current session (lowest tab_pos) before falling back globally
	local best: RunIndexEntry? = nil
	for _, e in cached_entries do
		if current_session_id ~= nil and e.session_id == current_session_id then
			if not best or (e.tab_pos or 9999) < (best.tab_pos or 9999) then
				best = e
			end
		end
	end
	if best then
		return best.run_id
	end
	if last_agent_pane and cached_entries[last_agent_pane] then
		return "pane:" .. tostring(last_agent_pane)
	end
	return nil
end

tern.command({
	id = "open",
	title = "Open Trajectory Map",
	icon = "flow",
	keys = { "cmd+alt+shift+m" },
	run = function(cx)
		local focused = cx.session:focused()
		capture_step(cx, focused or last_agent_pane, 2, true)
		cx:new_block("trajectory.map", build_open_args(pick_open_target(focused), false), "tab")
	end,
})

tern.command({
	id = "open-beside",
	title = "Open Trajectory Map (Beside)",
	icon = "flow",
	run = function(cx)
		local focused = cx.session:focused()
		capture_step(cx, focused or last_agent_pane, 2, true)
		cx:new_block("trajectory.map", build_open_args(pick_open_target(focused), true), "beside", { ratio = 0.45 })
	end,
})

tern.command({
	id = "demo",
	title = "Open Trajectory Map (Demo 1+3+1)",
	icon = "sparkle",
	run = function(cx)
		cx:new_block("trajectory.map", { "--demo" }, "tab")
	end,
})

tern.command({
	id = "export-whiteboard",
	title = "Export Focused Agent Trajectory to Whiteboard",
	icon = "canvas",
	run = function(cx)
		local focused = cx.session:focused()
		capture_step(cx, focused, 1, true)
		local run_record: RunRecord? = nil
		if focused then
			local path = RUNS_DIR .. "/pane-" .. tostring(focused) .. ".json"
			if tern.fs.exists(path) then
				local ok_r, raw = pcall(tern.fs.read, path, 2 * 1024 * 1024)
				local ok_d, parsed = pcall(tern.json.decode, if ok_r then raw else "")
				if ok_d and type(parsed) == "table" then
					run_record = parsed :: RunRecord
				end
			end
		end
		local record = run_record or reducer.build_demo_run(nil, math.floor(tern.now()))
		local graph = reducer.reduce(record, { fold_reads = true, plan_outcomes_only = true })
		local edits = layout_svg.to_whiteboard_edits(graph, "TB")
		cx.whiteboard:open({ how = "tab", focus = true }):next(function(wb_pane, err, wcx)
			if err or not wb_pane or not wcx then
				if wcx then
					wcx:toast("error", "Whiteboard open failed", tostring(err))
				end
				return
			end
			local ok_e, eerr = pcall(function()
				wcx.whiteboard:edit(wb_pane, edits)
			end)
			if ok_e then
				wcx:toast("success", "Trajectory exported to Whiteboard", graph.title)
			else
				wcx:toast("error", "Whiteboard edit failed", tostring(eerr))
			end
		end)
	end,
})
