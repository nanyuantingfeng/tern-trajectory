--!strict
-- Trajectory Map — Window Half (pure native Tern Luau plugin, strictly read-only, 50ms UI budget).
-- Owns:
--   1. Non-invasive live capture of Execution Plans (dock `checklist` + `todo` outputs),
--      User Messages (`prompt`), Decisions, and Outcomes across all Tern sessions.
--   2. Status bar button (`tern.chrome.status`, appears immediately in `#widgetbar`) AND
--      dedicated rich hover-card status bar widget (`tern.chrome.widget("trajectory")`).
--   3. Palette commands opening Trajectory Map in a **new tab** by default (`⌘⌥⇧M`).
--   4. Read-only `tern-trajectory-map://` link router (`focus`, `whiteboard`, `refresh`) & `*.traj.jsonl` route.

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
local rr_cursor = 1
local poll_scheduled = false

local function write_if_changed(path: string, content: string): boolean
	local h = tern.sha256(content)
	if written_hashes[path] == h then
		return false
	end
	local ok = pcall(tern.fs.write, path, content)
	if ok then
		written_hashes[path] = h
		return true
	end
	return false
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

local function flush_index(live_panes: { [number]: boolean }, now_ms: number)
	local runs: { RunIndexEntry } = {}
	local sig_parts: { string } = {}
	for pane_id, entry in cached_entries do
		if live_panes[pane_id] then
			table.insert(runs, entry)
			table.insert(
				sig_parts,
				string.format(
					"%d:%s:%s:%s:%d/%d",
					pane_id,
					entry.state,
					entry.phase or "",
					tostring(entry.progress_pct or -1),
					entry.plan_done or 0,
					entry.plan_total or 0
				)
			)
		else
			cached_entries[pane_id] = nil
			cached_checklists[pane_id] = nil
		end
	end

	local idx_json = tern.json.encode({
		updated_at = now_ms,
		runs = tern.json.array(runs),
	})
	local ih = tern.sha256(idx_json)
	if ih ~= last_index_hash then
		if pcall(tern.fs.write, INDEX_FILE, idx_json) then
			last_index_hash = ih
		end
	end

	table.sort(sig_parts)
	local csig = table.concat(sig_parts, "|")
	if csig ~= last_chrome_sig then
		last_chrome_sig = csig
		pcall(tern.chrome.refresh)
	end
end

local function capture_one_agent(
	cx: WindowCx,
	ag: any,
	title_by_pane: { [number]: string },
	now_ms: number
)
	local pane_id = ag.pane
	local ag_state_raw = schema.as_str(ag.state) or "idle"
	local cmd = schema.as_str(ag.command)
	local model = schema.as_str(ag.model)
	local cwd = schema.as_str(ag.cwd) or ""
	local last_msg = schema.as_str(ag.last_message)
	local pane_title = title_by_pane[pane_id]
	local display_title = if pane_title and pane_title ~= ""
		then pane_title
		elseif cwd ~= "" then schema.short_path(cwd)
		else ("Agent #" .. tostring(pane_id))

	local lower_title = string.lower(display_title)
	local source: "live-omp" | "live-acp" = "live-omp"
	local agent_label = "omp"
	if cmd and not string.find(string.lower(cmd), "omp", 1, true) then
		source = "live-acp"
		agent_label = cmd
	elseif string.find(lower_title, "antigravity", 1, true) then
		source = "live-acp"
		agent_label = "antigravity"
	elseif string.find(lower_title, "claude", 1, true) then
		source = "live-acp"
		agent_label = "claude"
	elseif string.find(lower_title, "codex", 1, true) then
		source = "live-acp"
		agent_label = "codex"
	elseif string.find(lower_title, "copilot", 1, true) then
		source = "live-acp"
		agent_label = "copilot"
	end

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
	local record: RunRecord = {
		run_id = run_id,
		title = display_title,
		source = source,
		pane = pane_id,
		cwd = cwd,
		agent = agent_label,
		model = model,
		state = run_state,
		updated_at = now_ms,
		events = events,
		checklist = if plan_total > 0 then checklist else nil,
		final_summary = final_summary,
	}

	write_if_changed(RUNS_DIR .. "/" .. file_name, tern.json.encode(record))

	cached_entries[pane_id] = {
		run_id = run_id,
		title = display_title,
		source = source,
		pane = pane_id,
		cwd = cwd,
		agent = agent_label,
		model = model,
		state = run_state,
		updated_at = now_ms,
		file = file_name,
		node_count = #events,
		progress_pct = pct,
		phase = phase,
		plan_done = plan_done,
		plan_total = plan_total,
		files_count = files_count,
	}
end

local function capture_step(cx: WindowCx, target_pane: number?, max_deep: number): boolean
	ensure_dirs()
	local started = tern.now()
	local ok_list, agents = pcall(function()
		return cx.agents:list()
	end)
	if not ok_list or type(agents) ~= "table" then
		return false
	end

	local title_by_pane: { [number]: string } = {}
	local ok_panes, panes = pcall(function()
		return cx.session:panes()
	end)
	if ok_panes and type(panes) == "table" then
		for _, p in panes do
			if type(p) == "table" and type(p.pane) == "number" and type(p.title) == "string" then
				title_by_pane[p.pane] = p.title
			end
		end
	end

	local now_ms = math.floor(tern.now())
	local live_panes: { [number]: boolean } = {}
	local queue: { any } = {}
	local any_active = false

	for _, ag in agents do
		if type(ag) ~= "table" or type(ag.pane) ~= "number" then
			continue
		end
		local pid = ag.pane
		live_panes[pid] = true
		local st = schema.as_str(ag.state) or "idle"
		if st == "working" or st == "waiting_input" then
			any_active = true
		end

		if not cached_entries[pid] then
			local cwd = schema.as_str(ag.cwd) or ""
			local ptitle = title_by_pane[pid]
			local cmd = schema.as_str(ag.command)
			local is_omp = (cmd == nil or string.find(cmd, "omp", 1, true) ~= nil)
			cached_entries[pid] = {
				run_id = "pane:" .. tostring(pid),
				title = if ptitle and ptitle ~= "" then ptitle else schema.short_path(cwd),
				source = if is_omp then "live-omp" else "live-acp",
				pane = pid,
				cwd = cwd,
				agent = if is_omp then "omp" else (cmd or "acp"),
				model = schema.as_str(ag.model),
				state = st,
				updated_at = now_ms,
				file = "pane-" .. tostring(pid) .. ".json",
				phase = st,
			}
		end

		if target_pane and pid == target_pane then
			table.insert(queue, 1, ag)
		elseif st == "working" or st == "waiting_input" or not written_hashes[RUNS_DIR .. "/pane-" .. tostring(pid) .. ".json"] then
			table.insert(queue, ag)
		end
	end

	if #agents > 0 then
		if rr_cursor > #agents then
			rr_cursor = 1
		end
		local rr_ag = agents[rr_cursor]
		rr_cursor += 1
		if type(rr_ag) == "table" and type(rr_ag.pane) == "number" then
			table.insert(queue, rr_ag)
		end
	end

	local captured = 0
	local seen_q: { [number]: boolean } = {}
	for _, ag in queue do
		if captured >= max_deep or (tern.now() - started) > 16 then
			break
		end
		if not seen_q[ag.pane] then
			seen_q[ag.pane] = true
			capture_one_agent(cx, ag, title_by_pane, now_ms)
			captured += 1
		end
	end

	flush_index(live_panes, now_ms)
	return any_active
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
		local active = capture_step(cx, nil, 1)
		local delay = if active then 1100 else 2500
		tern.timer(delay, tick)
	end
	tern.timer(350, tick)
end

tern.on("window_start", function(cx)
	capture_step(cx, cx.session:focused(), 1)
	ensure_poll_loop()
end)

tern.on("agent_state", function(ev, cx)
	capture_step(cx, ev.pane, 1)
end)

tern.on("agent_finished", function(ev, cx)
	capture_step(cx, ev.pane, 1)
end)

tern.on("pane_closed", function(_ev, cx)
	capture_step(cx, nil, 0)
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
		local aw = if a.state == "waiting_input" then 2 elseif a.state == "working" then 1 else 0
		local bw = if b.state == "waiting_input" then 2 elseif b.state == "working" then 1 else 0
		if aw ~= bw then
			return aw > bw
		end
		return (a.updated_at or 0) > (b.updated_at or 0)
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
			actions = { { id = "open_run", label = "Open" } },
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
			table.insert(rows, {
				id = e.run_id,
				label = schema.truncate(e.agent or "agent", 12),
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
			command = "plugin.trajectory-map.open",
		},
	}
end)

-- 2. Dedicated status bar widget (`trajectory-map/trajectory`) with rich hover card & progress ring/bar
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
			command = "plugin.trajectory-map.open",
			card = rows,
		}
	end,
})

tern.on("widget_action", function(ev, cx)
	if ev.widget ~= "trajectory" then
		return false
	end
	if ev.act == "open_demo" then
		cx:new_block("trajectory-map.map", { "--demo" }, "tab")
		return true
	elseif ev.act == "open_run" and type(ev.row) == "string" then
		cx:new_block("trajectory-map.map", { ev.row }, "tab")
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
	local rest = string.match(link.url, "^tern%-trajectory%-map://(.+)$")
	if not rest then
		return nil
	end

	if rest == "refresh" then
		capture_step(cx, cx.session:focused(), 2)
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
		return { block = "trajectory-map.map", args = { req.path } }
	end
	return nil
end)

-- Palette commands & shortcuts (default open in NEW TAB for full-window 3-column space!)
tern.command({
	id = "open",
	title = "Open Trajectory Map",
	icon = "flow",
	keys = { "cmd+alt+shift+m" },
	run = function(cx)
		local focused = cx.session:focused()
		capture_step(cx, focused, 1)
		local args: { string } = {}
		if focused and cached_entries[focused] then
			args = { "pane:" .. tostring(focused) }
		end
		cx:new_block("trajectory-map.map", args, "tab")
	end,
})

tern.command({
	id = "demo",
	title = "Open Trajectory Map (Demo 1+3+1)",
	icon = "sparkle",
	run = function(cx)
		cx:new_block("trajectory-map.map", { "--demo" }, "tab")
	end,
})

tern.command({
	id = "export-whiteboard",
	title = "Export Focused Agent Trajectory to Whiteboard",
	icon = "canvas",
	run = function(cx)
		local focused = cx.session:focused()
		capture_step(cx, focused, 1)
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
