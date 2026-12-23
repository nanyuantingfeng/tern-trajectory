--!strict
-- Canonical Trajectory Event & Graph schema + safe Luau utility helpers.
-- Shared by host.luau, window.luau, reducer.luau, and layout_svg.luau.

local M = {}

export type NodeKind =
	"prompt"
	| "plan"
	| "explore"
	| "decision"
	| "tool"
	| "edit"
	| "verify"
	| "subagent"
	| "gate"
	| "rework"
	| "reply"
	| "milestone"

export type NodeStatus = "pending" | "running" | "waiting" | "done" | "error" | "reworked" | "cancelled"

export type EdgeKind = "flow" | "fork" | "join" | "rework" | "decision"

export type ChildStep = {
	id: string,
	title: string,
	target: string?,
	status: NodeStatus,
	took_ms: number?,
	detail: string?,
	tool_name: string?,
	access: string?,
}

export type ChecklistItem = {
	text: string,
	done: boolean,
	active: boolean?,
	phase: string?,
}

export type TrajectoryEvent = {
	id: string?,
	seq: number?,
	ts: number?,
	run_id: string?,
	pane: number?,
	kind: string, -- prompt | plan | tool_call | tool_result | decision | subagent_spawn | subagent_end | gate | rework | reply | milestone | checklist | status
	node_id: string?,
	parent_id: string?,
	parents: { string }?,
	edge_kind: EdgeKind?,
	title: string?,
	target: string?,
	tool_name: string?,
	access: string?, -- read | write | execute
	status: NodeStatus?,
	took_ms: number?,
	exit_code: number?,
	rationale: string?,
	detail: string?,
	output: string?,
	diff: string?,
	files: { string }?,
	model: string?,
	lane_hint: string?,
	checklist: { ChecklistItem }?,
}

export type TrajectoryNode = {
	id: string,
	seq: number,
	kind: NodeKind,
	title: string,
	subtitle: string?,
	status: NodeStatus,
	is_decision: boolean,
	decision_reason: string?,
	tool_name: string?,
	target: string?,
	access: string?,
	took_ms: number?,
	exit_code: number?,
	detail: string?,
	output: string?,
	diff: string?,
	files: { string }?,
	model: string?,
	lane_hint: string?,
	folded_count: number,
	children_steps: { ChildStep }?,
	parents: { string },
	ts: number?,
}

export type TrajectoryEdge = {
	id: string,
	from: string,
	to: string,
	kind: EdgeKind,
	label: string?,
}

export type ProgressSummary = {
	percent: number?, -- 0..100 when determinate, nil when indeterminate
	mode: "checklist" | "nodes" | "indeterminate",
	phase: string,
	done_steps: number,
	total_steps: number,
	running_steps: number,
	waiting_steps: number,
	error_steps: number,
	decision_count: number,
	rework_count: number,
	total_took_ms: number,
}

export type VerificationResult = {
	title: string,
	command: string?,
	status: NodeStatus,
	exit_code: number?,
	took_ms: number?,
}

export type RunOutcomes = {
	files_changed: { string },
	verifications: { VerificationResult },
	final_summary: string?,
}

export type TrajectoryGraph = {
	run_id: string,
	title: string,
	tab_name: string?,
	pane_title: string?,
	session_id: number?,
	session_name: string?,
	repo_name: string?,
	source: "live-omp" | "live-acp" | "jsonl" | "shell" | "demo",
	pane: number?,
	cwd: string?,
	agent: string?,
	model: string?,
	state: "idle" | "working" | "waiting_input" | "done" | "error" | "exited",
	updated_at: number,
	nodes: { TrajectoryNode },
	edges: { TrajectoryEdge },
	checklist: { ChecklistItem },
	outcomes: RunOutcomes,
	progress: ProgressSummary,
	raw_event_count: number,
}

export type RunRecord = {
	run_id: string,
	title: string,
	tab_name: string?,
	pane_title: string?,
	session_id: number?,
	session_name: string?,
	repo_name: string?,
	source: "live-omp" | "live-acp" | "jsonl" | "shell" | "demo",
	pane: number?,
	cwd: string?,
	agent: string?,
	model: string?,
	state: "idle" | "working" | "waiting_input" | "done" | "error" | "exited",
	updated_at: number,
	events: { TrajectoryEvent },
	checklist: { ChecklistItem }?,
	final_summary: string?,
}
--- UTF-8 safe byte-length truncation (never slices in the middle of a multibyte codepoint).
function M.utf8_slice(s: string, max_bytes: number): string
	if #s <= max_bytes then
		return s
	end
	if max_bytes <= 0 then
		return ""
	end
	local cut = max_bytes
	while cut > 0 do
		local b = string.byte(s, cut)
		-- UTF-8 continuation bytes are 10xxxxxx (0x80..0xBF); step back to lead byte
		if b < 0x80 or b >= 0xC0 then
			break
		end
		cut -= 1
	end
	if cut <= 0 then
		return ""
	end
	-- Check if the lead byte at `cut` has all its continuation bytes within `max_bytes`
	local lead = string.byte(s, cut)
	local char_len = 1
	if lead >= 0xF0 then
		char_len = 4
	elseif lead >= 0xE0 then
		char_len = 3
	elseif lead >= 0xC0 then
		char_len = 2
	end
	if cut + char_len - 1 > max_bytes then
		cut -= 1
	end
	if cut <= 0 then
		return ""
	end
	return string.sub(s, 1, cut)
end

--- Parses omp `todo` tool text or Markdown task lists into ChecklistItem[].
function M.parse_todo_text(text: string?): { ChecklistItem }
	local items: { ChecklistItem } = {}
	if not text or text == "" then
		return items
	end
	local current_phase: string? = nil
	for line in string.gmatch(text, "[^\r\n]+") do
		-- Detect phase header lines like "  Design & Setup:" (indented, ends with ":", not a bullet)
		local ph = string.match(line, "^%s*([^%-%*][^:]-):%s*$")
		if ph and not string.find(ph, "Remaining items", 1, true) and not string.find(ph, "Overall", 1, true) and #ph <= 48 then
			current_phase = ph
		else
			local mark, rest = string.match(line, "^%s*[%-%*]%s*%[([xX%s%-~])%]%s*(.+)$")
			if mark and rest then
				local active = false
				local clean = rest
				if string.find(clean, "(in progress)", 1, true) then
					active = true
					clean = string.gsub(clean, "%s*%(in progress%)%s*", "")
				end
				clean = string.gsub(clean, "^%s+", "")
				clean = string.gsub(clean, "%s+$", "")
				if clean ~= "" then
					local done = (mark == "x" or mark == "X" or mark == "-")
					table.insert(items, {
						text = clean,
						done = done,
						active = active,
						phase = current_phase,
					})
				end
			end
		end
	end
	return items
end


export type RunIndexEntry = {
	run_id: string,
	title: string,
	tab_name: string?,
	pane_title: string?,
	session_id: number?,
	session_name: string?,
	tab_id: number?,
	tab_pos: number?,
	repo_name: string?,
	is_current_session: boolean?,
	content_hash: string?,
	source: string,
	pane: number?,
	cwd: string?,
	agent: string?,
	model: string?,
	state: string,
	updated_at: number,
	file: string,
	node_count: number?,
	decision_count: number?,
	progress_pct: number?,
	phase: string?,
	plan_done: number?,
	plan_total: number?,
	files_count: number?,
	verifications_count: number?,
}

--- Extracts the trailing directory/repository basename from an absolute path.
function M.repo_name(path: string?): string?
	if not path or path == "" then
		return nil
	end
	local clean = string.gsub(path, "/+$", "")
	if clean == "" then
		return nil
	end
	local last = string.match(clean, "([^/]+)$")
	if last and last ~= "" then
		return last
	end
	return nil
end

--- Safely converts a value that may be `nil` or `tern.json.null` into a non-empty string or nil.
function M.as_str(v: any): string?
	if type(v) == "string" and v ~= "" then
		return v
	end
	return nil
end

function M.as_num(v: any): number?
	if type(v) == "number" and v == v then
		return v
	end
	return nil
end

function M.as_bool(v: any): boolean
	return v == true
end

--- Safe UTF-8 truncation by character/codepoint budget (avoids slicing mid-UTF8 sequence).
function M.truncate(s: string?, max_chars: number): string
	if not s or s == "" then
		return ""
	end
	local clean = string.gsub(s, "[\r\n\t]+", " ")
	clean = string.gsub(clean, "^%s+", "")
	clean = string.gsub(clean, "%s+$", "")
	if max_chars <= 1 then
		return "…"
	end
	local ok, len = pcall(utf8.len, clean)
	if ok and len then
		if len <= max_chars then
			return clean
		end
		local offset = utf8.offset(clean, max_chars)
		if offset then
			return string.sub(clean, 1, offset - 1) .. "…"
		end
	end
	if #clean <= max_chars then
		return clean
	end
	return string.sub(clean, 1, max_chars - 1) .. "…"
end

--- Estimate display width of text in Latin character units (CJK ~ 1.75x).
function M.display_width(s: string): number
	local w = 0
	local i = 1
	local n = #s
	while i <= n do
		local b = string.byte(s, i)
		if b < 0x80 then
			w += 1
			i += 1
		elseif b < 0xE0 then
			w += 1.2
			i += 2
		elseif b < 0xF0 then
			w += 1.85
			i += 3
		else
			w += 1.9
			i += 4
		end
	end
	return w
end

--- Truncate by approximate visual column budget so CJK and ASCII labels fit SVG boxes cleanly.
function M.truncate_visual(s: string?, max_cols: number): string
	if not s or s == "" then
		return ""
	end
	local clean = string.gsub(s, "[\r\n\t]+", " ")
	clean = string.gsub(clean, "^%s+", "")
	clean = string.gsub(clean, "%s+$", "")
	if M.display_width(clean) <= max_cols then
		return clean
	end
	local out = {}
	local w = 0
	local limit = math.max(2, max_cols - 1.2)
	local i = 1
	local n = #clean
	while i <= n do
		local b = string.byte(clean, i)
		local step = 1
		local cw = 1
		if b >= 0xF0 then
			step = 4
			cw = 1.9
		elseif b >= 0xE0 then
			step = 3
			cw = 1.85
		elseif b >= 0xC0 then
			step = 2
			cw = 1.2
		end
		if w + cw > limit then
			break
		end
		table.insert(out, string.sub(clean, i, math.min(n, i + step - 1)))
		w += cw
		i += step
	end
	return table.concat(out) .. "…"
end

function M.xml_escape(s: string?): string
	if not s then
		return ""
	end
	local out = string.gsub(s, "&", "&amp;")
	out = string.gsub(out, "<", "&lt;")
	out = string.gsub(out, ">", "&gt;")
	out = string.gsub(out, '"', "&quot;")
	out = string.gsub(out, "'", "&apos;")
	return out
end

function M.format_duration(ms: number?): string
	if not ms or ms <= 0 then
		return ""
	end
	if ms < 1000 then
		return string.format("%dms", math.floor(ms + 0.5))
	elseif ms < 60000 then
		return string.format("%.1fs", ms / 1000)
	else
		local mins = math.floor(ms / 60000)
		local secs = math.floor((ms % 60000) / 1000)
		return string.format("%dm%02ds", mins, secs)
	end
end

function M.short_path(p: string?): string
	if not p or p == "" then
		return ""
	end
	local clean = string.gsub(p, "/+$", "")
	local tail = string.match(clean, "([^/]+/[^/]+)$")
	if tail then
		return tail
	end
	return string.match(clean, "([^/]+)$") or clean
end

function M.normalize_status(raw: any): NodeStatus
	if type(raw) ~= "string" then
		return "done"
	end
	local s = string.lower(raw)
	if s == "pending" or s == "queued" then
		return "pending"
	elseif s == "running" or s == "working" or s == "in_progress" or s == "active" then
		return "running"
	elseif s == "ask" or s == "waiting" or s == "waiting_input" or s == "blocked" then
		return "waiting"
	elseif s == "error" or s == "failed" or s == "fail" then
		return "error"
	elseif s == "reworked" or s == "retry" then
		return "reworked"
	elseif s == "cancelled" or s == "canceled" or s == "aborted" then
		return "cancelled"
	end
	return "done"
end

function M.status_tone(status: NodeStatus): string
	if status == "running" then
		return "pending"
	elseif status == "waiting" then
		return "warning"
	elseif status == "done" then
		return "success"
	elseif status == "error" then
		return "error"
	elseif status == "reworked" then
		return "warning"
	elseif status == "cancelled" then
		return "muted"
	end
	return "neutral"
end

function M.kind_label(kind: NodeKind): string
	if kind == "prompt" then
		return "User"
	elseif kind == "plan" then
		return "Plan"
	elseif kind == "explore" then
		return "Explore"
	elseif kind == "decision" then
		return "Decision"
	elseif kind == "edit" then
		return "Edit"
	elseif kind == "verify" then
		return "Verify"
	elseif kind == "subagent" then
		return "Subagent"
	elseif kind == "gate" then
		return "Gate"
	elseif kind == "rework" then
		return "Rework"
	elseif kind == "reply" then
		return "Deliver"
	elseif kind == "milestone" then
		return "Milestone"
	end
	return "Tool"
end

function M.kind_icon(kind: NodeKind): string
	if kind == "prompt" then
		return "user"
	elseif kind == "plan" then
		return "list-checks"
	elseif kind == "explore" then
		return "search"
	elseif kind == "decision" then
		return "compass"
	elseif kind == "edit" then
		return "pen"
	elseif kind == "verify" then
		return "check"
	elseif kind == "subagent" then
		return "branch"
	elseif kind == "gate" then
		return "shield-alert"
	elseif kind == "rework" then
		return "revert"
	elseif kind == "reply" then
		return "sparkle"
	elseif kind == "milestone" then
		return "commit"
	end
	return "terminal"
end

return M
