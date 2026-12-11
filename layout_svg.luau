--!strict
-- Layered topological DAG layout engine + Tern Theme-Aware Live SVG renderer
-- + Tern WhiteboardEdit exporter.
--
-- IMPORTANT Tern Live-SVG contract (docs: elements/data#image):
--   - Max 256 KiB, explicit viewBox + width/height
--   - NO <style> tag and NO inline `style="..."` attributes so Tern mounts the SVG
--     as live DOM elements inside `.sf-img-svg` (allowing styles.css to style `.tm-node-user`, `.tm-pulse`, etc.)
--   - Theme colors ONLY via var(--fg), var(--muted), var(--surface), var(--border),
--     var(--accent), var(--success), var(--warning), var(--error), var(--c1)..var(--c6).

local schema = require("./schema")

type TrajectoryGraph = schema.TrajectoryGraph
type TrajectoryNode = schema.TrajectoryNode
type TrajectoryEdge = schema.TrajectoryEdge
type NodeKind = schema.NodeKind
type NodeStatus = schema.NodeStatus

local M = {}

export type LayoutBox = {
	node: TrajectoryNode,
	rank: number,
	lane: number,
	x: number,
	y: number,
	w: number,
	h: number,
}

export type LayoutResult = {
	boxes: { LayoutBox },
	box_by_id: { [string]: LayoutBox },
	layers: { { TrajectoryNode } },
	width: number,
	height: number,
	orientation: "TB" | "LR",
	ranks: number,
	max_lanes: number,
}

export type RenderOptions = {
	selected_id: string?,
	orientation: ("TB" | "LR")?,
	compact: boolean?,
}

local NODE_W = 200
local NODE_H = 56
local GAP_X = 24
local GAP_Y = 30
local PAD_X = 22
local PAD_Y = 16

--- Computes a deterministic layered topological layout (Sugiyama-lite).
function M.layout(graph: TrajectoryGraph, orientation_opt: ("TB" | "LR")?): LayoutResult
	local orientation: "TB" | "LR" = orientation_opt or "TB"
	local nodes = graph.nodes
	local edges = graph.edges

	if #nodes == 0 then
		return {
			boxes = {},
			box_by_id = {},
			layers = {},
			width = 460,
			height = 150,
			orientation = orientation,
			ranks = 0,
			max_lanes = 0,
		}
	end

	local order_index: { [string]: number } = {}
	for i, n in nodes do
		order_index[n.id] = i
	end

	local incoming: { [string]: { string } } = {}
	local outgoing: { [string]: { string } } = {}
	for _, n in nodes do
		incoming[n.id] = {}
		outgoing[n.id] = {}
	end
	for _, e in edges do
		local fi = order_index[e.from]
		local ti = order_index[e.to]
		if fi and ti and fi < ti then
			table.insert(outgoing[e.from], e.to)
			table.insert(incoming[e.to], e.from)
		end
	end

	local rank_of: { [string]: number } = {}
	local max_rank = 0
	for _, n in nodes do
		local r = 0
		for _, pid in incoming[n.id] do
			local pr = rank_of[pid] or 0
			if pr + 1 > r then
				r = pr + 1
			end
		end
		rank_of[n.id] = r
		if r > max_rank then
			max_rank = r
		end
	end

	local layers: { { TrajectoryNode } } = {}
	for r = 0, max_rank do
		layers[r + 1] = {}
	end
	for _, n in nodes do
		table.insert(layers[(rank_of[n.id] or 0) + 1], n)
	end

	local lane_of: { [string]: number } = {}
	local max_lanes = 1
	for r = 0, max_rank do
		local layer = layers[r + 1]
		if #layer > 1 and r > 0 then
			table.sort(layer, function(a, b)
				local function bary(node: TrajectoryNode): number
					local inc = incoming[node.id]
					if not inc or #inc == 0 then
						return order_index[node.id] or 0
					end
					local sum = 0
					for _, pid in inc do
						sum += (lane_of[pid] or 0)
					end
					return sum / #inc
				end
				local ba, bb = bary(a), bary(b)
				if math.abs(ba - bb) > 0.001 then
					return ba < bb
				end
				return (order_index[a.id] or 0) < (order_index[b.id] or 0)
			end)
		end
		for idx, n in layer do
			lane_of[n.id] = idx - 1
		end
		if #layer > max_lanes then
			max_lanes = #layer
		end
	end

	local boxes: { LayoutBox } = {}
	local box_by_id: { [string]: LayoutBox } = {}
	local total_w: number
	local total_h: number

	if orientation == "TB" then
		local canvas_inner_w = max_lanes * NODE_W + math.max(0, max_lanes - 1) * GAP_X
		total_w = math.max(320, PAD_X * 2 + canvas_inner_w)
		total_h = PAD_Y * 2 + (max_rank + 1) * NODE_H + max_rank * GAP_Y

		for r = 0, max_rank do
			local layer = layers[r + 1]
			local count = #layer
			local row_w = count * NODE_W + math.max(0, count - 1) * GAP_X
			local start_x = math.floor((total_w - row_w) / 2)
			local y = PAD_Y + r * (NODE_H + GAP_Y)
			for idx, n in layer do
				local x = start_x + (idx - 1) * (NODE_W + GAP_X)
				local box: LayoutBox = {
					node = n,
					rank = r,
					lane = idx - 1,
					x = x,
					y = y,
					w = NODE_W,
					h = NODE_H,
				}
				table.insert(boxes, box)
				box_by_id[n.id] = box
			end
		end
	else
		local lr_gap_x = 44
		local lr_gap_y = 22
		local canvas_inner_h = max_lanes * NODE_H + math.max(0, max_lanes - 1) * lr_gap_y
		total_w = PAD_X * 2 + (max_rank + 1) * NODE_W + max_rank * lr_gap_x
		total_h = math.max(220, PAD_Y * 2 + canvas_inner_h)

		for r = 0, max_rank do
			local layer = layers[r + 1]
			local count = #layer
			local col_h = count * NODE_H + math.max(0, count - 1) * lr_gap_y
			local start_y = math.floor((total_h - col_h) / 2)
			local x = PAD_X + r * (NODE_W + lr_gap_x)
			for idx, n in layer do
				local y = start_y + (idx - 1) * (NODE_H + lr_gap_y)
				local box: LayoutBox = {
					node = n,
					rank = r,
					lane = idx - 1,
					x = x,
					y = y,
					w = NODE_W,
					h = NODE_H,
				}
				table.insert(boxes, box)
				box_by_id[n.id] = box
			end
		end
	end

	return {
		boxes = boxes,
		box_by_id = box_by_id,
		layers = layers,
		width = total_w,
		height = total_h,
		orientation = orientation,
		ranks = max_rank + 1,
		max_lanes = max_lanes,
	}
end

local function status_color_var(status: NodeStatus, kind: NodeKind): string
	if kind == "prompt" then
		return "var(--c5)"
	elseif status == "error" then
		return "var(--error)"
	elseif status == "waiting" then
		return "var(--warning)"
	elseif status == "running" then
		return "var(--accent)"
	elseif status == "reworked" or kind == "rework" then
		return "var(--warning)"
	elseif kind == "decision" or kind == "plan" then
		return "var(--c4)"
	elseif kind == "subagent" then
		return "var(--c2)"
	elseif kind == "milestone" or kind == "reply" then
		return "var(--success)"
	elseif status == "done" then
		return "var(--success)"
	end
	return "var(--muted)"
end

local function edge_color_var(kind: schema.EdgeKind): string
	if kind == "rework" then
		return "var(--warning)"
	elseif kind == "fork" then
		return "var(--c2)"
	elseif kind == "join" then
		return "var(--success)"
	elseif kind == "decision" then
		return "var(--c4)"
	end
	return "var(--border)"
end

local function status_glyph(status: NodeStatus): string
	if status == "done" then
		return "✓"
	elseif status == "error" then
		return "✕"
	elseif status == "waiting" then
		return "?"
	elseif status == "running" then
		return "●"
	elseif status == "reworked" then
		return "↺"
	elseif status == "cancelled" then
		return "⊘"
	end
	return "○"
end

local function kind_tag(node: TrajectoryNode): string
	if node.kind == "explore" and node.folded_count > 1 then
		return string.format("EXPLORE ×%d", node.folded_count)
	elseif node.kind == "decision" then
		return "DECISION"
	elseif node.kind == "gate" then
		return "GATE"
	elseif node.kind == "subagent" then
		return "SUBAGENT"
	elseif node.kind == "rework" then
		return "REWORK"
	elseif node.kind == "verify" then
		return "VERIFY"
	elseif node.kind == "edit" then
		return "EDIT"
	elseif node.kind == "milestone" then
		return "MILESTONE"
	elseif node.kind == "prompt" then
		return "USER"
	elseif node.kind == "plan" then
		return "PLAN"
	elseif node.kind == "reply" then
		return "DELIVER"
	end
	return string.upper(node.tool_name or "TOOL")
end

--- Renders the TrajectoryGraph into a Tern live-mountable theme-aware SVG string (no <style>/style=).
--- User Message (`kind == "prompt"`) nodes render as warm speech-bubble cards with dashed double
--- border, tinted fill (via styles.css `.tm-node-user`), and a solid filled `USER` pill badge.
function M.render_svg(graph: TrajectoryGraph, opts: RenderOptions?): (string, LayoutResult)
	local orientation: "TB" | "LR" = if opts and opts.orientation then opts.orientation else "TB"
	local selected_id = if opts then opts.selected_id else nil
	local laid = M.layout(graph, orientation)

	local w = laid.width
	local h = laid.height
	local buf: { string } = {}
	local function push(s: string)
		table.insert(buf, s)
	end

	push(
		string.format(
			'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" width="%d" height="%d" class="tm-svg">',
			w,
			h,
			w,
			h
		)
	)

	push("<defs>")
	local markers = {
		{ id = "arr-flow", color = "var(--muted)" },
		{ id = "arr-fork", color = "var(--c2)" },
		{ id = "arr-join", color = "var(--success)" },
		{ id = "arr-rework", color = "var(--warning)" },
		{ id = "arr-decision", color = "var(--c4)" },
		{ id = "arr-user", color = "var(--c5)" },
		{ id = "arr-active", color = "var(--accent)" },
	}
	for _, m in markers do
		push(
			string.format(
				'<marker id="%s" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse"><path d="M 1 1.5 L 8.5 5 L 1 8.5 z" fill="%s"/></marker>',
				m.id,
				m.color
			)
		)
	end
	push("</defs>")

	if #laid.boxes == 0 then
		push(
			string.format(
				'<rect x="20" y="20" width="%d" height="%d" rx="12" fill="var(--surface)" stroke="var(--border)" stroke-width="1.2" stroke-dasharray="5 4"/>',
				w - 40,
				h - 40
			)
		)
		push(
			string.format(
				'<text x="%d" y="%d" text-anchor="middle" font-size="13.5" font-weight="600" fill="var(--fg)">No trajectory events yet</text>',
				math.floor(w / 2),
				math.floor(h / 2) - 5
			)
		)
		push(
			string.format(
				'<text x="%d" y="%d" text-anchor="middle" font-size="11.5" fill="var(--muted)">Run an omp/ACP agent or pick Demo from the run menu</text>',
				math.floor(w / 2),
				math.floor(h / 2) + 15
			)
		)
		push("</svg>")
		return table.concat(buf, "\n"), laid
	end

	local highlight_edge: { [string]: boolean } = {}
	if selected_id then
		for _, e in graph.edges do
			if e.from == selected_id or e.to == selected_id then
				highlight_edge[e.id] = true
			end
		end
	end

	-- Layer 1: Edges
	push('<g class="tm-edges">')
	for _, e in graph.edges do
		local fb = laid.box_by_id[e.from]
		local tb = laid.box_by_id[e.to]
		if not fb or not tb then
			continue
		end

		local is_hl = highlight_edge[e.id] == true
		local from_user = fb.node.kind == "prompt"
		local to_user = tb.node.kind == "prompt"
		local stroke = if is_hl
			then "var(--accent)"
			elseif from_user or to_user then "var(--c5)"
			else edge_color_var(e.kind)
		local marker = if is_hl
			then "arr-active"
			elseif from_user or to_user then "arr-user"
			else ("arr-" .. e.kind)
		local sw = if is_hl then "2.2" elseif e.kind == "rework" then "1.8" else "1.4"
		local dash = if e.kind == "rework"
			then ' stroke-dasharray="6 4"'
			elseif to_user then ' stroke-dasharray="2 3"'
			elseif e.kind == "fork" then ' stroke-dasharray="3 2"'
			else ""
		local opacity = if selected_id and not is_hl then "0.52" else "0.92"

		local path_d: string
		local lx: number
		local ly: number

		if orientation == "TB" then
			local x1 = fb.x + fb.w / 2
			local y1 = fb.y + fb.h
			local x2 = tb.x + tb.w / 2
			local y2 = tb.y

			if (e.kind == "rework" and y2 <= y1) or (tb.rank - fb.rank > 1 and math.abs(x1 - x2) < 20) then
				local side_x = math.max(fb.x + fb.w, tb.x + tb.w) + 26
				path_d = string.format(
					"M %.1f %.1f C %.1f %.1f, %.1f %.1f, %.1f %.1f",
					fb.x + fb.w,
					fb.y + fb.h / 2,
					side_x,
					fb.y + fb.h / 2,
					side_x,
					tb.y + tb.h / 2,
					tb.x + tb.w,
					tb.y + tb.h / 2
				)
				lx = side_x - 4
				ly = (fb.y + tb.y + fb.h) / 2
			else
				local mid_y = (y1 + y2) / 2
				path_d = string.format(
					"M %.1f %.1f C %.1f %.1f, %.1f %.1f, %.1f %.1f",
					x1,
					y1,
					x1,
					mid_y,
					x2,
					mid_y,
					x2,
					y2 - 2
				)
				lx = (x1 + x2) / 2
				ly = mid_y - 3
			end
		else
			local x1 = fb.x + fb.w
			local y1 = fb.y + fb.h / 2
			local x2 = tb.x
			local y2 = tb.y + tb.h / 2
			local mid_x = (x1 + x2) / 2
			path_d = string.format(
				"M %.1f %.1f C %.1f %.1f, %.1f %.1f, %.1f %.1f",
				x1,
				y1,
				mid_x,
				y1,
				mid_x,
				y2,
				x2 - 2,
				y2
			)
			lx = mid_x
			ly = (y1 + y2) / 2 - 4
		end

		local edge_cls = "tm-edge tm-edge-" .. e.kind .. (if from_user or to_user then " tm-edge-user" else "")
		push(
			string.format(
				'<path class="%s" d="%s" fill="none" stroke="%s" stroke-width="%s"%s opacity="%s" marker-end="url(#%s)"/>',
				edge_cls,
				path_d,
				stroke,
				sw,
				dash,
				opacity,
				marker
			)
		)

		local label = e.label or (if to_user then "next turn" else nil)
		if label and label ~= "" and (e.kind == "rework" or e.kind == "fork" or e.kind == "join" or to_user) then
			push(
				string.format(
					'<text x="%.1f" y="%.1f" text-anchor="middle" font-size="9.5" font-weight="600" fill="%s" opacity="0.9">%s</text>',
					lx,
					ly,
					stroke,
					schema.xml_escape(label)
				)
			)
		end
	end
	push("</g>")

	-- Layer 2: Nodes
	push('<g class="tm-nodes">')
	for _, box in laid.boxes do
		local n = box.node
		local is_sel = selected_id == n.id
		local is_user = n.kind == "prompt"
		local accent = status_color_var(n.status, n.kind)

		if is_user then
			-- Distinct USER MESSAGE node: warm tinted speech-bubble card + dashed outer frame + filled USER pill
			local state_cls = "tm-node tm-node-user tm-st-" .. n.status .. (if is_sel then " tm-selected" else "")
			push(string.format('<g class="%s">', state_cls))

			-- Outer dashed frame (or stronger selection halo when selected)
			if is_sel then
				push(
					string.format(
						'<rect class="tm-sel-ring" x="%d" y="%d" width="%d" height="%d" rx="18" fill="none" stroke="var(--accent)" stroke-width="2.4" opacity="0.45"/>',
						box.x - 5,
						box.y - 5,
						box.w + 10,
						box.h + 10
					)
				)
			else
				push(
					string.format(
						'<rect class="tm-user-outer" x="%d" y="%d" width="%d" height="%d" rx="17" fill="none" stroke="var(--c5)" stroke-width="1.1" stroke-dasharray="4 3" opacity="0.55"/>',
						box.x - 4,
						box.y - 4,
						box.w + 8,
						box.h + 8
					)
				)
			end

			-- Main speech-bubble body (styles.css tints .tm-node-user .tm-card-bg with Tern --ink-pen)
			push(
				string.format(
					'<rect class="tm-card-bg" x="%d" y="%d" width="%d" height="%d" rx="14" fill="var(--surface)" stroke="%s" stroke-width="%s"/>',
					box.x,
					box.y,
					box.w,
					box.h,
					if is_sel then "var(--accent)" else "var(--c5)",
					if is_sel then "2.4" else "2.0"
				)
			)

			-- Left speech-bubble notch marker
			local ty = box.y + math.floor(box.h / 2)
			push(
				string.format(
					'<polygon class="tm-user-tail" points="%d,%d %d,%d %d,%d" fill="%s"/>',
					box.x - 7,
					ty,
					box.x + 1,
					ty - 5,
					box.x + 1,
					ty + 5,
					if is_sel then "var(--accent)" else "var(--c5)"
				)
			)

			-- Filled USER pill chip at top-left
			local pill_txt = string.format("USER · #%d", n.seq)
			local pill_w = 64
			push(
				string.format(
					'<rect class="tm-user-pill" x="%d" y="%d" width="%d" height="15" rx="7.5" fill="var(--c5)"/>',
					box.x + 10,
					box.y + 7,
					pill_w
				)
			)
			push(
				string.format(
					'<text class="tm-user-pill-txt" x="%d" y="%d" text-anchor="middle" font-size="9" font-weight="700" fill="var(--surface)">%s</text>',
					box.x + 10 + math.floor(pill_w / 2),
					box.y + 17.5,
					schema.xml_escape(pill_txt)
				)
			)

			-- Right-aligned "prompt" turn indicator
			push(
				string.format(
					'<text class="tm-user-meta" x="%d" y="%d" text-anchor="end" font-size="9.5" font-weight="600" fill="var(--c5)">Message ↩</text>',
					box.x + box.w - 10,
					box.y + 17
				)
			)

			-- Quoted user message headline
			local msg_title = "“" .. schema.truncate_visual(n.title, 22) .. "”"
			push(
				string.format(
					'<text x="%d" y="%d" font-size="12" font-weight="700" fill="var(--fg)">%s</text>',
					box.x + 11,
					box.y + 36,
					schema.xml_escape(msg_title)
				)
			)

			-- Secondary detail line (if different from title)
			local sub = n.subtitle or n.detail or ""
			if sub ~= "" and sub ~= n.title then
				push(
					string.format(
						'<text x="%d" y="%d" font-size="10" fill="var(--muted)">%s</text>',
						box.x + 11,
						box.y + 49,
						schema.xml_escape(schema.truncate_visual(sub, 27))
					)
				)
			end

			push("</g>")
		else
			-- Standard Agent / Decision / Tool / Outcome card
			local stroke = if is_sel
				then "var(--accent)"
				elseif n.is_decision or n.status == "error" or n.status == "waiting" then accent
				else "var(--border)"
			local sw = if is_sel
				then "2.3"
				elseif n.is_decision or n.status == "running" or n.status == "waiting" then "1.7"
				else "1.1"
			local rx = if n.kind == "milestone" or n.kind == "reply" then 13 else 9
			local state_cls = "tm-node tm-kind-"
				.. n.kind
				.. " tm-st-"
				.. n.status
				.. (if is_sel then " tm-selected" else "")
				.. (if n.is_decision then " tm-decision" else "")

			push(string.format('<g class="%s">', state_cls))

			if is_sel then
				push(
					string.format(
						'<rect class="tm-sel-ring" x="%d" y="%d" width="%d" height="%d" rx="%d" fill="none" stroke="var(--accent)" stroke-width="2" opacity="0.38"/>',
						box.x - 4,
						box.y - 4,
						box.w + 8,
						box.h + 8,
						rx + 3
					)
				)
			elseif n.status == "running" or n.status == "waiting" then
				push(
					string.format(
						'<rect class="tm-pulse" x="%d" y="%d" width="%d" height="%d" rx="%d" fill="none" stroke="%s" stroke-width="2" opacity="0.45"/>',
						box.x - 3,
						box.y - 3,
						box.w + 6,
						box.h + 6,
						rx + 2,
						accent
					)
				)
			end

			push(
				string.format(
					'<rect class="tm-card-bg" x="%d" y="%d" width="%d" height="%d" rx="%d" fill="var(--surface)" stroke="%s" stroke-width="%s"/>',
					box.x,
					box.y,
					box.w,
					box.h,
					rx,
					stroke,
					sw
				)
			)

			push(
				string.format(
					'<rect x="%d" y="%d" width="3.5" height="%d" rx="2" fill="%s"/>',
					box.x + 1,
					box.y + 7,
					box.h - 14,
					accent
				)
			)

			local tag_x = box.x + 12
			if n.is_decision then
				local dx = box.x + 14
				local dy = box.y + 13
				push(
					string.format(
						'<polygon points="%d,%d %d,%d %d,%d %d,%d" fill="%s"/>',
						dx,
						dy - 3.5,
						dx + 3.5,
						dy,
						dx,
						dy + 3.5,
						dx - 3.5,
						dy,
						accent
					)
				)
				tag_x = box.x + 22
			end

			local tag_txt = string.format("#%d · %s", n.seq, kind_tag(n))
			push(
				string.format(
					'<text x="%d" y="%d" font-size="9.5" font-weight="700" fill="%s">%s</text>',
					tag_x,
					box.y + 16,
					accent,
					schema.xml_escape(tag_txt)
				)
			)

			local dur = schema.format_duration(n.took_ms)
			local right_meta = if dur ~= "" then (dur .. " " .. status_glyph(n.status)) else status_glyph(n.status)
			push(
				string.format(
					'<text x="%d" y="%d" text-anchor="end" font-size="10" font-weight="700" fill="%s">%s</text>',
					box.x + box.w - 9,
					box.y + 16,
					accent,
					schema.xml_escape(right_meta)
				)
			)

			local title_str = schema.truncate_visual(n.title, 24)
			push(
				string.format(
					'<text x="%d" y="%d" font-size="12" font-weight="600" fill="var(--fg)">%s</text>',
					box.x + 12,
					box.y + 33,
					schema.xml_escape(title_str)
				)
			)

			local sub = n.subtitle or n.decision_reason or n.model or ""
			if sub ~= "" then
				push(
					string.format(
						'<text x="%d" y="%d" font-size="10" fill="var(--muted)">%s</text>',
						box.x + 12,
						box.y + 47,
						schema.xml_escape(schema.truncate_visual(sub, 27))
					)
				)
			end

			push("</g>")
		end
	end
	push("</g>")

	push("</svg>")
	return table.concat(buf, "\n"), laid
end

--- Converts the laid-out TrajectoryGraph into Tern `cx.whiteboard:edit` operations.
function M.to_whiteboard_edits(graph: TrajectoryGraph, orientation: ("TB" | "LR")?): { { [string]: any } }
	local laid = M.layout(graph, orientation or "TB")
	local edits: { { [string]: any } } = {
		{ op = "look", look = "clean" },
		{ op = "paper", paper = "dots" },
		{
			op = "add",
			type = "text",
			x = 24,
			y = 12,
			w = 600,
			text = string.format(
				"%s  (%d steps · %d decisions · %s)",
				graph.title,
				graph.progress.total_steps,
				graph.progress.decision_count,
				graph.progress.phase
			),
			font_size = 18,
			bold = true,
		},
	}

	local offset_y = 48
	for _, box in laid.boxes do
		local n = box.node
		local shape_type = if n.kind == "decision" or n.kind == "gate"
			then "diamond"
			elseif n.kind == "prompt" or n.kind == "milestone" then "pill"
			else "rect"
		local color = if n.kind == "prompt"
			then "#e8552d"
			elseif n.status == "error" then "#e5484d"
			elseif n.status == "waiting" or n.kind == "rework" then "#d98a0b"
			elseif n.kind == "decision" or n.kind == "plan" then "#8a3fd6"
			elseif n.kind == "subagent" then "#0e89a8"
			elseif n.status == "done" then "#2fae74"
			else "#3d6fff"
		local label = if n.kind == "prompt"
			then string.format("USER #%d\n“%s”", n.seq, schema.truncate(n.title, 24))
			else string.format("#%d %s\n%s", n.seq, schema.kind_label(n.kind), schema.truncate(n.title, 26))
		local bw = if shape_type == "diamond" then math.floor(box.w * 1.1) else box.w
		local bh = if shape_type == "diamond" then math.floor(box.h * 1.35) else box.h
		table.insert(edits, {
			op = "add",
			type = shape_type,
			ref = n.id,
			x = box.x,
			y = box.y + offset_y,
			w = bw,
			h = bh,
			text = label,
			color = color,
			font_size = 12,
		})
	end

	for _, e in graph.edges do
		if laid.box_by_id[e.from] and laid.box_by_id[e.to] then
			local ecolor = if e.kind == "rework"
				then "#d98a0b"
				elseif e.kind == "fork" then "#0e89a8"
				elseif e.kind == "join" then "#2fae74"
				else "#6a6c74"
			local edit: { [string]: any } = {
				op = "add",
				type = "arrow",
				from_shape = e.from,
				to_shape = e.to,
				color = ecolor,
				route = if e.kind == "rework" then "curve" else "elbow",
			}
			if e.label and e.label ~= "" then
				edit.text = e.label
			end
			if e.kind == "rework" then
				edit.dash = "dashed"
			end
			table.insert(edits, edit)
		end
	end

	table.insert(edits, {
		op = "show",
		x = 0,
		y = 0,
		w = laid.width + 60,
		h = laid.height + offset_y + 60,
	})

	return edits
end

return M
