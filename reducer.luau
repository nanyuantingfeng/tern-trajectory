--!strict
-- Pure event-stream -> TrajectoryGraph reducer + built-in interactive demo scenario.
-- Handles:
--   1. Folding consecutive read-only exploration steps into compact Explore nodes (toggleable)
--   2. Automatic detection of key decision points (fork/join, plan shift, approval gate, error->rework)
--   3. Rework back-edge detection when a verify/tool failure triggers subsequent code edits
--   4. Progress & phase computation (checklist > node ratio > live indeterminate)

local schema = require("./schema")

type TrajectoryEvent = schema.TrajectoryEvent
type TrajectoryNode = schema.TrajectoryNode
type TrajectoryEdge = schema.TrajectoryEdge
type TrajectoryGraph = schema.TrajectoryGraph
type RunRecord = schema.RunRecord
type NodeKind = schema.NodeKind
type NodeStatus = schema.NodeStatus
type EdgeKind = schema.EdgeKind
type ChildStep = schema.ChildStep
type ChecklistItem = schema.ChecklistItem

local M = {}

export type ReduceOptions = {
	fold_reads: boolean?,
	decisions_only: boolean?,
	plan_outcomes_only: boolean?,
}

local READ_TOOLS: { [string]: boolean } = {
	read = true,
	grep = true,
	glob = true,
	find = true,
	ls = true,
	search = true,
	ast_grep = true,
	lsp = true,
	web_search = true,
	fetch = true,
	inspect = true,
}

local EDIT_TOOLS: { [string]: boolean } = {
	edit = true,
	write = true,
	ast_edit = true,
	patch = true,
	apply_patch = true,
	notebook_edit = true,
}

local function is_verify_command(tool_name: string?, target: string?): boolean
	if not target then
		return false
	end
	local tn = string.lower(tool_name or "")
	if tn ~= "bash" and tn ~= "shell" and tn ~= "terminal" and tn ~= "run" and tn ~= "" then
		return false
	end
	local t = string.lower(target)
	return string.find(t, "test", 1, true) ~= nil
		or string.find(t, "vitest", 1, true) ~= nil
		or string.find(t, "pytest", 1, true) ~= nil
		or string.find(t, "cargo check", 1, true) ~= nil
		or string.find(t, "typecheck", 1, true) ~= nil
		or string.find(t, "lint", 1, true) ~= nil
		or string.find(t, "tsc", 1, true) ~= nil
		or string.find(t, "luau-lsp", 1, true) ~= nil
		or string.find(t, "build", 1, true) ~= nil
end

local function is_read_tool(ev: TrajectoryEvent): boolean
	if ev.kind == "explore" then
		return true
	end
	if ev.access == "read" then
		return true
	end
	local tn = string.lower(ev.tool_name or "")
	if READ_TOOLS[tn] then
		return true
	end
	if tn == "bash" or tn == "shell" then
		local target = string.lower(ev.target or "")
		if
			string.match(target, "^%s*git%s+status")
			or string.match(target, "^%s*git%s+log")
			or string.match(target, "^%s*git%s+diff")
			or string.match(target, "^%s*rg%s")
			or string.match(target, "^%s*ls%s")
			or string.match(target, "^%s*cat%s")
			or string.match(target, "^%s*tern%s+docs")
		then
			return true
		end
	end
	return false
end

local function classify_event(ev: TrajectoryEvent): (NodeKind, boolean, string?)
	local k = string.lower(ev.kind or "tool")
	local st = schema.normalize_status(ev.status)
	local tn = string.lower(ev.tool_name or "")

	if k == "prompt" or k == "user" then
		return "prompt", false, nil
	elseif k == "plan" or k == "todo" or tn == "todo" then
		return "plan", true, ev.rationale or "Execution plan updated"
	elseif k == "decision" or k == "branch" then
		return "decision", true, ev.rationale or "Key branching decision"
	elseif k == "gate" or k == "approval" or st == "waiting" then
		return "gate", true, ev.rationale or "Waiting for human approval / input"
	elseif k == "subagent" or k == "subagent_spawn" or k == "delegate" or tn == "task" or tn == "agent" then
		return "subagent", true, ev.rationale or "Parallel delegation / subagent fork"
	elseif k == "rework" or k == "retry" then
		return "rework", true, ev.rationale or "Recovering from upstream blocker"
	elseif k == "milestone" or k == "commit" then
		return "milestone", true, ev.rationale or "Deliverable checkpoint reached"
	elseif k == "reply" or k == "assistant" or k == "deliver" then
		return "reply", false, nil
	elseif EDIT_TOOLS[tn] or ev.access == "write" or k == "edit" then
		return "edit", false, nil
	elseif is_verify_command(ev.tool_name, ev.target) or k == "verify" then
		if st == "error" then
			return "verify", true, ev.rationale or "Verification failed — forces strategy change"
		end
		return "verify", true, ev.rationale or "Verification checkpoint"
	elseif is_read_tool(ev) then
		return "explore", false, nil
	end

	if st == "error" then
		return "tool", true, ev.rationale or "Tool execution error"
	end
	return "tool", false, nil
end

local function has_string(list: { string }, item: string): boolean
	for _, x in list do
		if x == item then
			return true
		end
	end
	return false
end

local function compute_phase(nodes: { TrajectoryNode }, run_state: string): string
	if run_state == "waiting_input" then
		return "Waiting Input"
	elseif run_state == "error" then
		return "Blocked / Error"
	elseif run_state == "done" then
		return "Completed"
	end
	for i = #nodes, 1, -1 do
		local n = nodes[i]
		if n.status == "waiting" then
			return "Approval Gate"
		elseif n.status == "running" then
			return schema.kind_label(n.kind)
		end
	end
	local last = nodes[#nodes]
	if last then
		return schema.kind_label(last.kind)
	end
	return "Idle"
end

function M.reduce(run: RunRecord, opts: ReduceOptions?): TrajectoryGraph
	local fold_reads = if opts and opts.fold_reads ~= nil then opts.fold_reads else true
	local decisions_only = if opts and opts.decisions_only == true then true else false
	local plan_outcomes_only = if opts and opts.plan_outcomes_only == true then true else false
	local nodes: { TrajectoryNode } = {}
	local node_by_id: { [string]: TrajectoryNode } = {}
	local edges: { TrajectoryEdge } = {}
	local edge_seen: { [string]: boolean } = {}
	local checklist: { ChecklistItem } = {}
	if run.checklist then
		for _, item in run.checklist do
			table.insert(checklist, item)
		end
	end

	local function add_edge(from_id: string, to_id: string, kind: EdgeKind, label: string?)
		if from_id == to_id or from_id == "" or to_id == "" then
			return
		end
		if not node_by_id[from_id] or not node_by_id[to_id] then
			return
		end
		local key = from_id .. "->" .. to_id .. ":" .. kind
		if edge_seen[key] then
			return
		end
		edge_seen[key] = true
		table.insert(edges, {
			id = "e" .. tostring(#edges + 1),
			from = from_id,
			to = to_id,
			kind = kind,
			label = label,
		})
	end

	local last_node_id: string? = nil
	local last_error_node_id: string? = nil
	local seq = 0

	for idx, ev in run.events do
		if ev.checklist and #ev.checklist > 0 then
			checklist = {}
			for _, ci in ev.checklist do
				table.insert(checklist, ci)
			end
		end
		if ev.kind == "checklist" or ev.kind == "status" then
			continue
		end

		local kind, auto_decision, auto_reason = classify_event(ev)
		local status = schema.normalize_status(ev.status)
		local raw_id = ev.node_id or ev.id or ("n" .. tostring(idx))

		-- Merge updates targeting an existing node (e.g. tool_result updating tool_call)
		local existing = node_by_id[raw_id]
		if existing then
			existing.status = status
			if ev.took_ms then
				existing.took_ms = ev.took_ms
			end
			if ev.exit_code ~= nil then
				existing.exit_code = ev.exit_code
			end
			if ev.output and ev.output ~= "" then
				existing.output = ev.output
			end
			if ev.diff and ev.diff ~= "" then
				existing.diff = ev.diff
			end
			if ev.detail and ev.detail ~= "" then
				existing.detail = ev.detail
			end
			if ev.rationale and ev.rationale ~= "" then
				existing.is_decision = true
				existing.decision_reason = ev.rationale
			end
			if status == "error" then
				existing.is_decision = true
				if not existing.decision_reason then
					existing.decision_reason = "Step failed — triggers recovery path"
				end
				last_error_node_id = existing.id
			elseif status == "waiting" then
				existing.is_decision = true
				existing.kind = "gate"
			end
			continue
		end

		-- Determine explicit parents if provided
		local explicit_parents: { string } = {}
		if ev.parents and #ev.parents > 0 then
			for _, pid in ev.parents do
				if node_by_id[pid] and not has_string(explicit_parents, pid) then
					table.insert(explicit_parents, pid)
				end
			end
		elseif ev.parent_id and node_by_id[ev.parent_id] then
			table.insert(explicit_parents, ev.parent_id)
		end

		-- Fold consecutive non-decision read/explore steps on the linear spine
		local prev_node = if last_node_id then node_by_id[last_node_id] else nil
		local can_fold = fold_reads
			and kind == "explore"
			and not auto_decision
			and not ev.rationale
			and status ~= "error"
			and status ~= "waiting"
			and #explicit_parents == 0
			and prev_node ~= nil
			and prev_node.kind == "explore"
			and not prev_node.is_decision
			and prev_node.lane_hint == ev.lane_hint

		if can_fold and prev_node then
			local steps = prev_node.children_steps or {}
			table.insert(steps, {
				id = raw_id,
				title = ev.title or ev.tool_name or "Read",
				target = ev.target,
				status = status,
				took_ms = ev.took_ms,
				detail = ev.detail,
				tool_name = ev.tool_name,
				access = ev.access,
			})
			prev_node.children_steps = steps
			prev_node.folded_count = #steps
			prev_node.title = string.format("Explore (%d reads)", #steps)
			if ev.target then
				prev_node.subtitle = schema.short_path(ev.target)
			end
			if status == "running" then
				prev_node.status = "running"
			elseif prev_node.status ~= "running" then
				prev_node.status = status
			end
			prev_node.took_ms = (prev_node.took_ms or 0) + (ev.took_ms or 0)
			if ev.files then
				local files = prev_node.files or {}
				for _, f in ev.files do
					if not has_string(files, f) then
						table.insert(files, f)
					end
				end
				prev_node.files = files
			end
			node_by_id[raw_id] = prev_node
			continue
		end

		seq += 1
		local parents: { string } = {}
		if #explicit_parents > 0 then
			parents = explicit_parents
		elseif last_node_id then
			table.insert(parents, last_node_id)
		end

		-- Implicit rework detection: after an error/verify failure, next edit/rework starts a recovery branch
		local is_rework_transition = false
		if
			last_error_node_id
			and (kind == "edit" or kind == "rework" or kind == "decision")
			and last_error_node_id ~= raw_id
		then
			is_rework_transition = true
			if not has_string(parents, last_error_node_id) then
				table.insert(parents, last_error_node_id)
			end
		end

		local title = ev.title
		local generic_title = (
			not title
			or title == ""
			or title == "File"
			or title == "Read"
			or title == "Edit"
			or title == "Write"
			or title == "Run"
			or title == "Bash"
		)
		if generic_title then
			if kind == "explore" then
				title = if ev.target then ("Read · " .. schema.short_path(ev.target)) else "Explore (1 read)"
			elseif kind == "edit" and ev.target then
				title = "Edit · " .. schema.short_path(ev.target)
			elseif ev.tool_name and ev.tool_name ~= "" and ev.target then
				title = ev.tool_name .. " · " .. schema.short_path(ev.target)
			elseif ev.tool_name and ev.tool_name ~= "" then
				title = ev.tool_name
			else
				title = schema.kind_label(kind)
			end
		end

		local subtitle = ev.target and schema.short_path(ev.target) or ev.model
		local children_steps: { ChildStep }? = nil
		local folded_count = 1
		if kind == "explore" then
			children_steps = {
				{
					id = raw_id,
					title = ev.title or ev.tool_name or "Read",
					target = ev.target,
					status = status,
					took_ms = ev.took_ms,
					detail = ev.detail,
					tool_name = ev.tool_name,
					access = ev.access,
				},
			}
		end

		local is_decision = auto_decision or (ev.rationale ~= nil and ev.rationale ~= "") or is_rework_transition
		local reason = ev.rationale or auto_reason
		if is_rework_transition and not reason then
			reason = "Pivot / fix triggered by prior failure"
		end

		local node: TrajectoryNode = {
			id = raw_id,
			seq = seq,
			kind = if is_rework_transition and kind == "tool" then "rework" else kind,
			title = title,
			subtitle = subtitle,
			status = status,
			is_decision = is_decision,
			decision_reason = reason,
			tool_name = ev.tool_name,
			target = ev.target,
			access = ev.access,
			took_ms = ev.took_ms,
			exit_code = ev.exit_code,
			detail = ev.detail,
			output = ev.output,
			diff = ev.diff,
			files = ev.files,
			model = ev.model,
			lane_hint = ev.lane_hint,
			folded_count = folded_count,
			children_steps = children_steps,
			parents = parents,
			ts = ev.ts,
		}

		table.insert(nodes, node)
		node_by_id[raw_id] = node

		-- Wire edges
		for _, pid in parents do
			local ekind: EdgeKind = ev.edge_kind or "flow"
			local elabel: string? = nil
			if ekind == "flow" then
				if kind == "subagent" then
					ekind = "fork"
					elabel = "delegate"
				elseif #parents > 1 then
					ekind = "join"
					elabel = "converge"
				elseif kind == "rework" or is_rework_transition then
					ekind = "rework"
					elabel = "rework"
				elseif node.is_decision then
					ekind = "decision"
				end
			elseif ekind == "rework" then
				elabel = "rework"
			elseif ekind == "fork" then
				elabel = "fork"
			elseif ekind == "join" then
				elabel = "merge"
			end
			add_edge(pid, raw_id, ekind, elabel)
		end

		if status == "error" then
			last_error_node_id = raw_id
		elseif is_rework_transition or (kind == "verify" and status == "done") then
			last_error_node_id = nil
		end

		-- Only advance default spine pointer for non-branching nodes or explicit joins
		if #explicit_parents == 0 or kind ~= "subagent" then
			last_node_id = raw_id
		end
	end

	-- Projection filter: always preserves EVERY User Message (`prompt`), active/waiting/error, and endpoints
	if (decisions_only or plan_outcomes_only) and #nodes > 2 then
		local keep: { [string]: boolean } = {}
		for i, n in nodes do
			local keep_node = i == 1
				or i == #nodes
				or n.kind == "prompt"
				or n.is_decision
				or n.status == "running"
				or n.status == "waiting"
				or n.status == "error"
				or n.kind == "plan"
				or n.kind == "subagent"
				or n.kind == "gate"
				or n.kind == "rework"
				or n.kind == "milestone"
			if plan_outcomes_only and (n.kind == "edit" or n.kind == "verify" or n.kind == "reply") then
				keep_node = true
			end
			if keep_node then
				keep[n.id] = true
			end
		end

		-- Build adjacency for reachability projection across dropped nodes
		local outgoing: { [string]: { TrajectoryEdge } } = {}
		for _, e in edges do
			local list = outgoing[e.from]
			if not list then
				list = {}
				outgoing[e.from] = list
			end
			table.insert(list, e)
		end

		local filtered_nodes: { TrajectoryNode } = {}
		for _, n in nodes do
			if keep[n.id] then
				table.insert(filtered_nodes, n)
			end
		end

		local filtered_edges: { TrajectoryEdge } = {}
		local fseen: { [string]: boolean } = {}
		for _, n in filtered_nodes do
			-- BFS forward through dropped nodes to first kept descendants
			local queue: { { id: string, kind: EdgeKind, label: string? } } = {}
			local visited: { [string]: boolean } = { [n.id] = true }
			for _, e in (outgoing[n.id] or {}) do
				table.insert(queue, { id = e.to, kind = e.kind, label = e.label })
			end
			local head = 1
			while head <= #queue do
				local cur = queue[head]
				head += 1
				if visited[cur.id] then
					continue
				end
				visited[cur.id] = true
				if keep[cur.id] then
					local k = n.id .. "->" .. cur.id .. ":" .. cur.kind
					if not fseen[k] then
						fseen[k] = true
						table.insert(filtered_edges, {
							id = "fe" .. tostring(#filtered_edges + 1),
							from = n.id,
							to = cur.id,
							kind = cur.kind,
							label = cur.label,
						})
					end
				else
					for _, e in (outgoing[cur.id] or {}) do
						local ek: EdgeKind = if cur.kind ~= "flow" then cur.kind else e.kind
						table.insert(queue, { id = e.to, kind = ek, label = cur.label or e.label })
					end
				end
			end
		end

		nodes = filtered_nodes
		edges = filtered_edges
	end

	-- Compute progress summary
	local done_steps = 0
	local running_steps = 0
	local waiting_steps = 0
	local error_steps = 0
	local decision_count = 0
	local rework_count = 0
	local total_took_ms = 0

	for _, n in nodes do
		if n.status == "done" then
			done_steps += 1
		elseif n.status == "running" then
			running_steps += 1
		elseif n.status == "waiting" then
			waiting_steps += 1
		elseif n.status == "error" then
			error_steps += 1
		end
		if n.is_decision then
			decision_count += 1
		end
		if n.kind == "rework" then
			rework_count += 1
		end
		total_took_ms += (n.took_ms or 0)
	end

	local pct: number? = nil
	local pmode: "checklist" | "nodes" | "indeterminate" = "indeterminate"
	if #checklist > 0 then
		local cdone = 0
		for _, ci in checklist do
			if ci.done then
				cdone += 1
			end
		end
		pct = math.floor((cdone / #checklist) * 100 + 0.5)
		pmode = "checklist"
	elseif #nodes > 0 then
		if run.state == "done" or run.state == "exited" then
			pct = 100
			pmode = "nodes"
		elseif run.state == "working" or run.state == "waiting_input" or running_steps > 0 or waiting_steps > 0 then
			pct = math.min(95, math.floor((done_steps / math.max(1, #nodes)) * 100 + 0.5))
			pmode = "nodes"
		else
			pct = math.floor((done_steps / #nodes) * 100 + 0.5)
			pmode = "nodes"
		end
	end

	-- Aggregate concrete execution outcomes (files changed, verification checks, deliverable summary)
	local files_changed: { string } = {}
	local file_seen: { [string]: boolean } = {}
	local verifications: { schema.VerificationResult } = {}
	local final_summary: string? = run.final_summary

	local function add_changed_file(fp: string?)
		if not fp or fp == "" then
			return
		end
		local clean = string.gsub(fp, ":%d[%d%-:,]*$", "")
		if clean == "" or file_seen[clean] then
			return
		end
		file_seen[clean] = true
		table.insert(files_changed, clean)
	end

	for _, n in nodes do
		if n.kind == "edit" or n.kind == "rework" or n.access == "write" or n.kind == "subagent" then
			if n.files then
				for _, f in n.files do
					add_changed_file(f)
				end
			elseif n.target and (n.kind == "edit" or n.kind == "rework") then
				for part in string.gmatch(n.target, "[^,%s]+") do
					if string.find(part, "%.", 1) or string.find(part, "/", 1, true) then
						add_changed_file(part)
					end
				end
			end
		end
		if n.kind == "verify" then
			table.insert(verifications, {
				title = n.title,
				command = n.target,
				status = n.status,
				exit_code = n.exit_code,
				took_ms = n.took_ms,
			})
		end
		if (n.kind == "reply" or n.kind == "milestone") and (n.detail or n.decision_reason) then
			final_summary = n.detail or n.decision_reason
		end
	end

	return {
		run_id = run.run_id,
		title = run.title,
		tab_name = run.tab_name,
		pane_title = run.pane_title,
		session_id = run.session_id,
		session_name = run.session_name,
		repo_name = run.repo_name,
		source = run.source,
		pane = run.pane,
		cwd = run.cwd,
		agent = run.agent,
		model = run.model,
		state = run.state,
		updated_at = run.updated_at,
		nodes = nodes,
		edges = edges,
		checklist = checklist,
		outcomes = {
			files_changed = files_changed,
			verifications = verifications,
			final_summary = final_summary,
		},
		progress = {
			percent = pct,
			mode = pmode,
			phase = compute_phase(nodes, run.state),
			done_steps = done_steps,
			total_steps = #nodes,
			running_steps = running_steps,
			waiting_steps = waiting_steps,
			error_steps = error_steps,
			decision_count = decision_count,
			rework_count = rework_count,
			total_took_ms = total_took_ms,
		},
		raw_event_count = #run.events,
	}
end

--- Built-in rich MutuCode-style 1 + 3 + 1 trajectory scenario with decision gates,
--- parallel subagent fan-out, verification failure + rework back-edge, and live step replay.
function M.demo_events(): { TrajectoryEvent }
	return {
		{
			node_id = "p1",
			kind = "prompt",
			title = "Refactor Auth & Add OAuth PKCE",
			target = "src/auth/*",
			status = "done",
			took_ms = 120,
			detail = "Migrate legacy cookie auth to OAuth 2.1 PKCE with zero downtime, add integration tests, and verify token refresh race safety.",
			checklist = {
				{ text = "Audit existing session middleware", done = true, phase = "Explore" },
				{ text = "Choose PKCE storage & fan-out plan", done = true, phase = "Design" },
				{ text = "Implement PKCE core + store + UI callback", done = false, active = true, phase = "Build" },
				{ text = "Run integration suite & resolve regressions", done = false, phase = "Verify" },
				{ text = "Converge & summarize deliverables", done = false, phase = "Deliver" },
			},
		},
		{
			node_id = "r1",
			kind = "explore",
			tool_name = "read",
			access = "read",
			title = "Read middleware.ts",
			target = "src/auth/middleware.ts",
			status = "done",
			took_ms = 180,
			detail = "Inspected session cookie verification and CSRF guard.",
			files = { "src/auth/middleware.ts" },
		},
		{
			node_id = "r2",
			kind = "explore",
			tool_name = "grep",
			access = "read",
			title = "Grep session callers",
			target = "src/routes/**/*.ts",
			status = "done",
			took_ms = 240,
			detail = "Found 14 route handlers reading req.session.userId.",
			files = { "src/routes/api.ts", "src/routes/login.ts" },
		},
		{
			node_id = "r3",
			kind = "explore",
			tool_name = "read",
			access = "read",
			title = "Read token store schema",
			target = "db/migrations/004_tokens.sql",
			status = "done",
			took_ms = 150,
			detail = "Confirmed refresh_tokens table lacks PKCE verifier column.",
			files = { "db/migrations/004_tokens.sql" },
		},
		{
			node_id = "d1",
			parent_id = "r1",
			kind = "decision",
			title = "Decision: Dual-Write Session Cutover",
			target = "PKCE + Redis vs SQLite",
			status = "done",
			took_ms = 1420,
			model = "claude-sonnet",
			rationale = "Chose signed ephemeral PKCE state in existing SQLite + dual-read cookie fallback instead of introducing Redis ops dependency.",
			detail = "Rejected Redis (adds infra hop) and stateless-only (cannot revoke compromised refresh tokens). Fan out into 3 isolated workstreams.",
			checklist = {
				{ text = "Audit existing session middleware", done = true, phase = "Explore" },
				{ text = "Choose PKCE storage & fan-out plan", done = true, phase = "Design" },
				{ text = "Implement PKCE core + store + UI callback", done = false, active = true, phase = "Build" },
				{ text = "Run integration suite & resolve regressions", done = false, phase = "Verify" },
				{ text = "Converge & summarize deliverables", done = false, phase = "Deliver" },
			},
		},
		{
			node_id = "s1",
			parent_id = "d1",
			edge_kind = "fork",
			kind = "subagent",
			title = "Worker A: PKCE Core & Crypto",
			target = "src/auth/pkce.ts",
			status = "done",
			took_ms = 4200,
			model = "claude-sonnet",
			lane_hint = "lane-0",
			rationale = "Isolated pure crypto + S256 verifier generation",
			detail = "Implemented createChallenge(), verifyS256(), and constant-time comparison with 100% unit coverage.",
			diff = "@@ -1,3 +1,18 @@\n+export function createPkcePair() {\n+  const verifier = randomBytes(32).toString('base64url');\n+  const challenge = sha256(verifier).toString('base64url');\n+  return { verifier, challenge, method: 'S256' as const };\n+}",
			files = { "src/auth/pkce.ts", "tests/pkce.test.ts" },
		},
		{
			node_id = "s2",
			parent_id = "d1",
			edge_kind = "fork",
			kind = "subagent",
			title = "Worker B: Token Store & Migration",
			target = "db/migrations/009_pkce.sql",
			status = "done",
			took_ms = 5100,
			model = "gpt-codex",
			lane_hint = "lane-1",
			rationale = "Isolated DB migration + atomic refresh rotation",
			detail = "Added 009_pkce.sql and single-flight refresh lock keyed by token family id.",
			diff = "@@ -12,4 +12,9 @@\n+ALTER TABLE refresh_tokens ADD COLUMN pkce_challenge TEXT;\n+CREATE INDEX idx_refresh_family ON refresh_tokens(family_id);",
			files = { "db/migrations/009_pkce.sql", "src/auth/store.ts" },
		},
		{
			node_id = "s3",
			parent_id = "d1",
			edge_kind = "fork",
			kind = "subagent",
			title = "Worker C: Callback Route & UI",
			target = "src/routes/callback.ts",
			status = "done",
			took_ms = 3850,
			model = "gemini-neon",
			lane_hint = "lane-2",
			rationale = "Isolated OAuth redirect route + error boundary",
			detail = "Wired /oauth/callback with state nonce check and graceful fallback banner.",
			files = { "src/routes/callback.ts", "web/src/LoginBanner.tsx" },
		},
		{
			node_id = "g1",
			parents = { "s1", "s2", "s3" },
			edge_kind = "join",
			kind = "gate",
			title = "Gate: Approve Schema Migration",
			target = "db/migrations/009_pkce.sql",
			status = "done",
			took_ms = 2100,
			rationale = "Human approved additive migration before running live test DB migration.",
			detail = "Verified migration is purely additive and safe for rolling deploy.",
			checklist = {
				{ text = "Audit existing session middleware", done = true, phase = "Explore" },
				{ text = "Choose PKCE storage & fan-out plan", done = true, phase = "Design" },
				{ text = "Implement PKCE core + store + UI callback", done = true, phase = "Build" },
				{ text = "Run integration suite & resolve regressions", done = false, active = true, phase = "Verify" },
				{ text = "Converge & summarize deliverables", done = false, phase = "Deliver" },
			},
		},
		{
			node_id = "p2",
			parent_id = "g1",
			kind = "prompt",
			title = "Keep legacy cookies working 7d & stress-test",
			target = "User follow-up",
			status = "done",
			took_ms = 60,
			detail = "Please verify parallel token refresh under load and keep existing session cookies valid for 7 days during rollout.",
		},
		{
			node_id = "v1",
			parent_id = "p2",
			kind = "verify",
			tool_name = "bash",
			access = "execute",
			title = "Verify: vitest auth suite",
			target = "pnpm test tests/auth.spec.ts",
			status = "error",
			exit_code = 1,
			took_ms = 3400,
			rationale = "2 concurrent refresh tests failed with SQLITE_BUSY under parallel rotation.",
			output = "FAIL tests/auth.spec.ts\n  × concurrent refresh rotates once (SQLITE_BUSY: database is locked)\n  × expired verifier returns 401 (expected 401, got 500)",
		},
		{
			node_id = "rw1",
			parent_id = "v1",
			edge_kind = "rework",
			kind = "rework",
			tool_name = "edit",
			access = "write",
			title = "Rework: IMMEDIATE Tx + 401 Map",
			target = "src/auth/store.ts",
			status = "done",
			took_ms = 1950,
			rationale = "Switched rotation query to BEGIN IMMEDIATE + mapped InvalidVerifierError to HTTP 401.",
			detail = "Root cause: deferred SQLite transaction upgraded to write lock mid-flight under concurrent refresh calls.",
			diff = "@@ -44,6 +44,10 @@\n-  return db.transaction(() => {\n+  return db.transaction.immediate(() => {\n     const row = selectToken(familyId);\n+    if (!row || row.expired) throw new HttpError(401, 'INVALID_VERIFIER');",
			files = { "src/auth/store.ts", "src/routes/callback.ts" },
		},
		{
			node_id = "v2",
			parent_id = "rw1",
			kind = "verify",
			tool_name = "bash",
			access = "execute",
			title = "Verify: Full Auth Suite Green",
			target = "pnpm test tests/auth.spec.ts",
			status = "done",
			exit_code = 0,
			took_ms = 2890,
			rationale = "All 28 auth & race tests passed after SQLite IMMEDIATE lock fix.",
			output = "PASS tests/auth.spec.ts (28 passed, 0 failed) in 2.89s\nPASS tests/pkce.test.ts (12 passed, 0 failed) in 0.41s",
			checklist = {
				{ text = "Audit existing session middleware", done = true, phase = "Explore" },
				{ text = "Choose PKCE storage & fan-out plan", done = true, phase = "Design" },
				{ text = "Implement PKCE core + store + UI callback", done = true, phase = "Build" },
				{ text = "Run integration suite & resolve regressions", done = true, phase = "Verify" },
				{ text = "Converge & summarize deliverables", done = false, active = true, phase = "Deliver" },
			},
		},
		{
			node_id = "m1",
			parent_id = "v2",
			kind = "milestone",
			title = "Converge & Deliver Summary",
			target = "6 files · +184 −29 · 40 tests green",
			status = "done",
			took_ms = 860,
			rationale = "All parallel workstreams merged, migration verified, concurrency race eliminated.",
			detail = "Ready for PR review. Dual-write cookie fallback keeps existing sessions alive for 7 days.",
			checklist = {
				{ text = "Audit existing session middleware", done = true, phase = "Explore" },
				{ text = "Choose PKCE storage & fan-out plan", done = true, phase = "Design" },
				{ text = "Implement PKCE core + store + UI callback", done = true, phase = "Build" },
				{ text = "Run integration suite & resolve regressions", done = true, phase = "Verify" },
				{ text = "Converge & summarize deliverables", done = true, phase = "Deliver" },
			},
		},
	}
end

--- Builds a Demo RunRecord truncated to `step_limit` events (with the latest step shown as running if mid-playback).
function M.build_demo_run(step_limit: number?, now_ms: number): RunRecord
	local all = M.demo_events()
	local limit = if step_limit and step_limit > 0 then math.min(step_limit, #all) else #all
	local sliced: { TrajectoryEvent } = {}
	for i = 1, limit do
		local src = all[i]
		local copy: TrajectoryEvent = table.clone(src)
		if i == limit and limit < #all then
			if copy.kind == "gate" then
				copy.status = "waiting"
			elseif copy.status ~= "error" then
				copy.status = "running"
			end
		end
		table.insert(sliced, copy)
	end

	local state: "idle" | "working" | "waiting_input" | "done" | "error" | "exited" = "done"
	if limit < #all then
		local last = sliced[#sliced]
		if last and last.status == "waiting" then
			state = "waiting_input"
		elseif last and last.status == "error" then
			state = "error"
		else
			state = "working"
		end
	end

	return {
		run_id = "demo-pkce",
		title = "Demo · OAuth PKCE 1+3+1 DAG",
		source = "demo",
		pane = nil,
		cwd = "/workspace/auth-service",
		agent = "demo-council",
		model = "multi-agent",
		state = state,
		updated_at = now_ms,
		events = sliced,
	}
end

return M
