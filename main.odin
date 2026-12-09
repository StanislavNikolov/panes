package panes

/*
A scrolling tiling window system of live terminals.

Each window holds a pane (pane.odin): a shell (term.odin) or a text editor
(editor.odin). Windows are leaves of a split tree: a
Row puts its children side by side, a Column stacks them. The root is a Row,
and it is a carousel: every window is 100 columns wide, and when they do not fit the strip scrolls sideways
instead of squeezing them. When they do fit, they stretch to fill the width.

Every node has a size: its width in a Row, as a multiple of 100 columns,
or its share of the height in a Column. Dragging the gap after a window sets
it. Dragging a window by its title bar moves it next to another one.

Every window rect is a spring, so splits, closes and scrolling all animate.
The overview pulls every window into a grid, springboard style: each window
is drawn at a mix of where it lives and its grid cell, scaled with its content.
*/

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import ui "../058-frost/frost"
import glass "../058-frost/glass/glass"

COLS    :: 100
PAD     :: f32(6)
TITLE_H :: f32(30)
GAP     :: f32(10)
BAR_H   :: f32(44)
TEXT    :: f32(12) // the terminals' text size, until ⌘+ and ⌘- change it

Kind :: enum u8 { Window, Row, Column }

Node :: struct {
	kind:     Kind,
	parent:   ^Node,
	children: [dynamic]^Node,
	target:   ui.Rect, // where layout put it, in strip coordinates
	size:     f32,     // see the top of the file

	// windows
	num:      int,
	at:       [4]Spring, // x, y, w, h, following target
	cell:     [4]Spring, // its place in the overview, on screen
	life:     Spring,    // 0 -> 1 when it opens, back to 0 when it closes
	last_z:   f32,       // how much its content was scaled the last frame
	closing:  bool,
	pane:     Pane,
}

Spring :: struct { x, v, to: f32 }

root:     ^Node
focused:  ^Node
windows:  [dynamic]^Node // every window drawn, the closing ones too
next_num: int

view:     ui.Rect // where the windows go
resized:  bool    // the window changed size since the last frame: no animating to fit it
char_w:   f32     // a terminal cell, in whole pixels as Ghostty draws them
line_h:   f32
win_w:    f32
cam:      Spring  // how far the strip is scrolled
max_cam:  f32
follow:   bool    // scroll the focused window into view after the next layout
drawn:    ^Node   // the focus the last frame started with
overview: bool
ov:       Spring  // 0 tiled, 1 overview
mono      := ui.Text_Style{size = TEXT, font = .Mono} // every terminal's text

// The strip scrolled by hand (a swipe, the minimap, a window held at an
// edge). It snaps to a window edge once that stops.
swipe: struct {
	on: bool,
	at: f64, // when it last moved
}

// The minimap held: a click focuses a window, a drag moves the frame.
map_drag: struct {
	on:   bool, // it moved past a click
	from: f32,  // the pointer at the last frame
}

// A gap held to resize windows: they follow it without springing.
grip: struct {
	on:     bool, // held this frame
	right:  bool, // it resizes the window on its right
	off:    f32,  // from the pointer to the edge being moved
	anchor: f32,  // that window's right edge on screen when the gap was grabbed
}

// A window held by its title bar: it leaves its spot once the pointer has
// moved a few points, and drops beside the window under the pointer.
move: struct {
	w:    ^Node,
	grab: [2]f32, // where it was grabbed, from its corner
	from: [2]f32, // where the press began
}

main :: proc() {
	parse_args()
	ui.run("Panes", frame, 1440, 900, init, unified_titlebar = true, titlebar_height = BAR_H)
}

init :: proc() {
	root = new(Node)
	root.kind = .Row
	dock_init()
	for _ in 0..<3 do open_window(top_level(focused), .Row)
	focused = root.children[0]
}

frame :: proc() {
	t := &ui.ctx.theme
	s := ui.ctx.scale
	char_w = math.round(ui.measure_text("0", mono) * s) / s
	line_h = math.round(ui.font_line_height(mono) * s) / s
	win_w = math.round(char_w * COLS + 2 * PAD)
	resized = view.w != ui.ctx.size.x || view.h != ui.ctx.size.y - BAR_H
	view = {0, BAR_H, ui.ctx.size.x, ui.ctx.size.y - BAR_H}

	ui.draw_box(view, ui.mix(t.bg, t.accent, 0.16), fill2 = ui.mix(t.bg, t.series[3], 0.08))
	top_bar()
	keys()

	strip_w := max(natural_w(root), view.w - 2 * GAP)
	if len(root.children) > 0 do layout(root, {GAP, view.y + GAP, strip_w, view.h - 2 * GAP})
	max_cam = max(strip_w + 2 * GAP - view.w, 0)
	if follow {
		if focused != nil do reveal(focused)
		follow = false
	}
	carousel()
	place_cells()
	if resized {
		cam.to = clamp(cam.to, 0, max_cam)
		cam = {x = cam.to, to = cam.to}
	}

	spring(&cam, 280, 34)
	spring(&ov, 210, 23)
	#reverse for w, i in windows {
		if w.closing && w.life.x == 0 {
			ordered_remove(&windows, i)
			pane_free(w.pane)
			free(w)
			continue
		}
		if !w.closing && !(w == move.w && dragging()) do aim(&w.at, w.target, w.at[2].to == 0 || grip.on || resized)
		for &s in w.at do spring(&s, 320, 34)
		for &s in w.cell do spring(&s, 260, 28)
		spring(&w.life, 300, 32)
	}

	minimap()
	ui.push_clip(view)
	for w in windows do if w != move.w do draw_window(w)
	grip.on = false
	if !overview && ov.x == 0 do dividers(root)
	held_window()
	ui.pop_clip()
	if len(windows) == 0 {
		ui.draw_text_in(view, "No windows. ⌘N opens one.", ui.text_style(.Body), t.text_muted, .Center)
	}
	if path, ok := finder_ui(); ok do open_file(path)
	// A click moved the focus mid-frame, after some windows were drawn, or
	// wants a scroll that the next layout does: that frame has to come.
	if follow || focused != drawn do ui.request_redraw()
	drawn = focused
}

// ---------------------------------------------------------------------------
// The tree

natural_w :: proc(n: ^Node) -> f32 {
	w: f32
	switch n.kind {
	case .Window: w = win_w
	case .Row:    for c in n.children do w += natural_w(c) * c.size + GAP; w -= GAP
	case .Column: for c in n.children do w = max(w, natural_w(c))
	}
	return w
}

layout :: proc(n: ^Node, r: ui.Rect) {
	n.target = r
	gaps := GAP * f32(len(n.children) - 1)
	switch n.kind {
	case .Window:
	case .Row:
		k := (r.w - gaps) / (natural_w(n) - gaps) // > 1 when there is room to spare
		x := r.x
		for c in n.children {
			w := natural_w(c) * c.size * k
			x0, x1 := math.round(x), math.round(x + w)
			layout(c, {x0, r.y, x1 - x0, r.h})
			x += w + GAP
		}
	case .Column:
		total: f32
		for c in n.children do total += c.size
		y := r.y
		for c in n.children {
			h := (r.h - gaps) * c.size / total
			y0, y1 := math.round(y), math.round(y + h)
			layout(c, {r.x, y0, r.w, y1 - y0})
			y += h + GAP
		}
	}
}

// Opens a window to the right of `at` in a Row, below it in a Column, with
// a shell or (edit) an editor. Either starts in the focused window's folder.
open_window :: proc(at: ^Node, kind: Kind, edit := false) {
	dir := pane_cwd(focused.pane) if focused != nil else start_dir
	next_num += 1
	w := new(Node)
	w.kind, w.num = .Window, next_num
	w.pane = editor_open(dir) if edit else term_open(dir)
	w.life.to = 1
	append(&windows, w)
	attach(w, at, kind, true)
	focused, follow = w, true
}

// Opens path in the focused editor if it has nothing unsaved, else in a new
// editor beside the focused window.
open_file :: proc(path: string) {
	if focused != nil {
		if e, ok := focused.pane.(^Editor); ok && !modified(e) {
			load(e, path)
			return
		}
	}
	open_window(focused if focused != nil else top_level(focused), .Row, edit = true)
	load(focused.pane.(^Editor), path)
}

close_window :: proc(w: ^Node) {
	if move.w == w do move.w = nil
	detach(w)
	pane_close(w.pane)
	w.closing, w.life.to = true, 0
	if focused == w {
		focused = nil
		best := max(f32)
		for o in windows {
			if o.closing do continue
			if d := dist(key_rect(o), key_rect(w)); d < best do focused, best = o, d
		}
		follow = true
	}
}

// Puts w next to `at` (at the end of the strip without one): beside it in a
// Row, above or below it in a Column.
attach :: proc(w, at: ^Node, kind: Kind, after: bool) {
	w.size = 1
	if at == nil {
		append(&root.children, w)
		w.parent = root
		return
	}
	p := at.parent
	i, _ := slice.linear_search(p.children[:], at)
	if p.kind != kind { // put `at` in a new container of the right kind
		c := new(Node)
		c.kind, c.parent, c.size, at.size = kind, p, at.size, 1
		p.children[i] = c
		append(&c.children, at)
		at.parent = c
		p, i = c, 0
	}
	inject_at(&p.children, i + int(after), w)
	w.parent = p
}

// Takes w out of the tree.
detach :: proc(w: ^Node) {
	p := w.parent
	i, _ := slice.linear_search(p.children[:], w)
	ordered_remove(&p.children, i)
	if p != root && len(p.children) == 1 { // a container of one is just that one
		only := p.children[0]
		g := p.parent
		j, _ := slice.linear_search(g.children[:], p)
		if only.kind == g.kind {
			ordered_remove(&g.children, j)
			k := p.size // so the children keep their widths, or together p's share of the height
			if g.kind == .Column {
				t: f32
				for c in only.children do t += c.size
				k /= t
			}
			for c, n in only.children {
				inject_at(&g.children, j + n, c)
				c.parent = g
				c.size *= k
			}
			delete(only.children)
			free(only)
		} else {
			g.children[j] = only
			only.parent, only.size = g, p.size
		}
		delete(p.children)
		free(p)
	}
}

top_level :: proc(n: ^Node) -> ^Node {
	n := n
	for n != nil && n.parent != root do n = n.parent
	return n
}

leaves :: proc(n: ^Node, out: ^[dynamic]^Node) {
	if n.kind == .Window do append(out, n)
	for c in n.children do leaves(c, out)
}

// ---------------------------------------------------------------------------
// Input

keys :: proc() {
	for w in windows do if !w.closing && pane_gone(w.pane) do close_window(w) // its shell exited, or :q
	if ui.shortcut(.P) do finder_open(pane_cwd(focused.pane) if focused != nil else "")
	if finder.open do return // its typing is its own
	if ui.shortcut(.O) || overview && (ui.key_pressed(.escape) || ui.key_pressed(.enter)) do toggle_overview()
	if ui.shortcut(.N) do open_window(top_level(focused), .Row)
	if ui.shortcut(.N, {ui.PRIMARY, .Shift}) do new_instance() // another Panes, see dock.odin
	// ⌘+ (with or without Shift: the key is =), ⌘- and ⌘0 size the text of
	// every terminal. Windows stay 100 columns wide, so the strip grows with it.
	if ui.shortcut(.equals) || ui.shortcut(.equals, {ui.PRIMARY, .Shift}) do mono.size = min(mono.size + 1, 32)
	if ui.shortcut(.minus) do mono.size = max(mono.size - 1, 8)
	if ui.shortcut(.num0) do mono.size = TEXT
	if focused != nil {
		if ui.shortcut(.D) do open_window(focused, .Row)
		if ui.shortcut(.E) do open_window(focused, .Row, edit = true)
		if ui.shortcut(.D, {ui.PRIMARY, .Shift}) do open_window(focused, .Column)
		if ui.shortcut(.W) do close_window(focused)
	}
	// Command with hjkl or an arrow moves the focus; in the overview plain
	// arrows do too. Not Option: it types text (Option-h is ˙), starts dead
	// keys on some layouts, and is Meta for the programs in the terminals.
	if ui.shortcut(.H) || ui.shortcut(.arrow_left)  || overview && ui.key_pressed(.arrow_left)  do move_focus({-1, 0})
	if ui.shortcut(.L) || ui.shortcut(.arrow_right) || overview && ui.key_pressed(.arrow_right) do move_focus({1, 0})
	if ui.shortcut(.K) || ui.shortcut(.arrow_up)    || overview && ui.key_pressed(.arrow_up)    do move_focus({0, -1})
	if ui.shortcut(.J) || ui.shortcut(.arrow_down)  || overview && ui.key_pressed(.arrow_down)  do move_focus({0, 1})

	// The rest of the typing goes to the focused pane.
	if overview || focused == nil do return
	if ui.shortcut(.F) do pane_find(focused.pane)
	if ui.shortcut(.G) do pane_find_step(focused.pane, 1)
	if ui.shortcut(.G, {ui.PRIMARY, .Shift}) do pane_find_step(focused.pane, -1)
	if t, ok := focused.pane.(^Term); ok && t.find.open && t.find.typing { // its find bar's, ⌘V and all
		term_find_keys(t)
		return
	}
	if ui.shortcut(.C) do if text := pane_copy(focused.pane); text != "" do toast_copied(text)
	if ui.shortcut(.V) do pane_paste(focused.pane, transmute([]u8)glass.clipboard_get(context.temp_allocator)) // a fresh copy: it may be changed
	pane_keys(focused.pane)
}

// Says what was copied: a short line itself, more as a count of lines.
toast_copied :: proc(text: string) {
	lines := strings.count(text, "\n") + 1
	msg: string
	switch {
	case lines > 1:                       msg = fmt.tprintf("Copied %d lines", lines)
	case utf8.rune_count(text) <= 40:     msg = fmt.tprintf("Copied “%s”", text)
	case:                                 msg = fmt.tprintf("Copied %d characters", utf8.rune_count(text))
	}
	ui.push_toast(msg, .Success, 1.5)
}

// Focuses the nearest window in direction d, preferring ones in line.
move_focus :: proc(d: [2]f32) {
	if focused == nil do return
	a := center(key_rect(focused))
	best := max(f32)
	for w in windows {
		if w.closing || w == focused do continue
		v := center(key_rect(w)) - a
		along, across := v.x * d.x + v.y * d.y, abs(v.x * d.y - v.y * d.x)
		if along > 1 && along + 2 * across < best do focused, best, follow = w, along + 2 * across, true
	}
}

toggle_overview :: proc() {
	overview = !overview
	ov.to = 1 if overview else 0
	if !overview && focused != nil { // the camera is out of sight until the windows fly back
		reveal(focused)
		cam = {x = cam.to, to = cam.to}
	}
}

// Scrolls the strip the least that shows all of w.
reveal :: proc(w: ^Node) {
	r := w.target
	if r.x + r.w + GAP - cam.to > view.w do cam.to = r.x + r.w + GAP - view.w
	if r.x - GAP < cam.to do cam.to = r.x - GAP
	cam.to = clamp(cam.to, 0, max_cam)
}

// Sideways scrolling moves the strip with the fingers, past the ends with
// resistance. When it stops, the strip settles on the nearest window edge.
// Momentum, once the fingers have lifted, carries the strip only a little
// past an end, slowing hard, and the strip springs back as soon as the
// fingers' last movement is 0.12 s old: momentum would otherwise hold it out
// there until it ran out.
carousel :: proc() {
	if dragging() { // a window held near an edge scrolls the strip
		m := ui.ctx.mouse.x
		push := clamp((m - view.x - 80) / 80, -1, 0) + clamp((m - view.x - view.w + 80) / 80, 0, 1)
		if push != 0 && (cam.x > 0 || push > 0) && (cam.x < max_cam || push < 0) {
			x := clamp(cam.x + push * 1200 * ui.ctx.dt, 0, max_cam)
			cam = {x = x, to = x}
			swipe.at, swipe.on = ui.ctx.time, true
			ui.request_redraw()
		}
	}
	d := ui.ctx.scroll_px
	if !overview && abs(d.x) > abs(d.y) && ui.contains(view, ui.ctx.mouse) {
		dx := -d.x
		past := cam.x + dx < 0 || cam.x + dx > max_cam
		if past && ui.ctx.scroll_momentum {
			if swipe.on { // not springing back yet
				over := max(-cam.x, cam.x - max_cam, 0) // how far past the end it is already
				dx *= 0.35 * max(1 - over / 60, 0)
				cam = {x = cam.x + dx, to = cam.x + dx}
			}
		} else {
			if past do dx *= 0.35
			cam = {x = cam.x + dx, to = cam.x + dx}
			swipe.at, swipe.on = ui.ctx.time, true
		}
	}
	if !swipe.on {
		cam.to = clamp(cam.to, 0, max_cam)
		return
	}
	if wait := 0.12 - (ui.ctx.time - swipe.at); wait > 0 {
		ui.wake_after(wait)
		return
	}
	swipe.on = false
	best := max(f32)
	for c in root.children {
		edges := [2]f32{c.target.x - GAP, c.target.x + c.target.w + GAP - view.w}
		for x in edges {
			x := clamp(x, 0, max_cam)
			if abs(x - cam.x) < best do cam.to, best = x, abs(x - cam.x)
		}
	}
	// The focus stays on screen: if it scrolled away, take the most visible window.
	shown :: proc(r: ui.Rect) -> f32 { return min(r.x + r.w, cam.to + view.w) - max(r.x, cam.to) }
	if focused != nil && shown(focused.target) < focused.target.w - 1 {
		for w in windows do if !w.closing && shown(w.target) > shown(focused.target) do focused = w
	}
}

// The gaps after windows are handles. Where windows fill their space (a
// Column, or a Row with room to spare, stretched to fit), a gap moves the
// space between its two windows and the rest stay. In a Row that scrolls,
// the half of a gap nearer a window resizes just that one, by the edge next
// to the gap: the left one grows to the right, the right one to the left,
// the strip scrolling to keep its far edge still.
dividers :: proc(n: ^Node) {
	t := &ui.ctx.theme
	for c in n.children do dividers(c)
	row := n.kind == .Row
	for a, i in n.children {
		b := n.children[i + 1] if i + 1 < len(n.children) else nil
		if !row && b == nil do break
		r := a.target
		r.x -= cam.x
		r = {r.x + r.w - 2, r.y, GAP + 4, r.h} if row else {r.x, r.y + r.h - 2, r.w, GAP + 4}
		id := ui.make_id(#location(), u64(uintptr(a)))
		res := ui.interact(id, r)
		on := res.hovered || res.down
		// The edges fade in and out, so the gaps a scrolling strip sweeps
		// under a still pointer barely show.
		lit := ui.anim(id, 0, 1 if on else 0, 14)
		if !on && lit == 0 do continue
		trade := b != nil && (!row || a.target.w > natural_w(a) * a.size + 1)
		right := !trade && b != nil && ui.ctx.mouse.x > r.x + r.w / 2 // which window the pointer is nearer
		if res.pressed do grip.right = right
		if res.down do right = grip.right && !trade
		if row { // the edges that move light up
			if !right do ui.draw_rect({a.target.x + a.target.w - 2 - cam.x, a.target.y, 2, a.target.h}, ui.alpha(t.accent, 0.8 * lit))
			if right || trade do ui.draw_rect({b.target.x - cam.x, b.target.y, 2, b.target.h}, ui.alpha(t.accent, 0.8 * lit))
		}
		if !on do continue
		if res.down || cam.x == cam.to do ui.set_cursor(.Resize_Horizontal if row else .Resize_Vertical) // not for gaps the strip sweeps past
		if res.pressed { // the edge keeps its distance from the pointer
			e := (b if right else a).target
			grip.off = (e.x - cam.x if right else e.x + e.w - cam.x) - ui.ctx.mouse.x if row else e.y + e.h - ui.ctx.mouse.y
			grip.anchor = e.x + e.w - cam.x
		}
		if !res.down do continue
		grip.on = true
		min_w := 20 * char_w + 2 * PAD if row else TITLE_H + 3 * line_h
		edge := (ui.ctx.mouse.x if row else ui.ctx.mouse.y) + grip.off
		set_w :: proc(w: ^Node, want, min_w: f32) -> bool {
			want := max(want, min_w)
			if abs(want - w.target.w) < 1 do return false
			w.size = max(w.size * want / w.target.w, min_w / natural_w(w))
			return true
		}
		changed: bool
		switch {
		case trade:
			start, la, lb := a.target.x - cam.x, a.target.w, b.target.w
			if !row do start, la, lb = a.target.y, a.target.h, b.target.h
			l := clamp(edge - start, min_w, la + lb - min_w)
			if abs(l - la) < 1 do continue
			a.size, b.size = a.size * l / la, b.size * (la + lb - l) / lb
			changed = true
		case right:
			// The strip scrolls so the window left of the gap moves with the
			// pointer; where it cannot scroll further, that window gives or
			// takes the difference.
			x := clamp(a.target.x + a.target.w + GAP - edge, 0, max_cam)
			changed = set_w(b, grip.anchor - edge, min_w)
			changed = set_w(a, edge - GAP + x - a.target.x, min_w) || changed
			if abs(x - cam.x) > 0.5 {
				cam = {x = x, to = x}
				changed = true
			}
		case:
			changed = set_w(a, edge + cam.x - a.target.x, min_w)
		}
		if changed do ui.ctx.relayout = true // lay out again before drawing, so the edge stays under the pointer
	}
}

// The held window has left its spot once the pointer moved a few points.
dragging :: proc() -> bool {
	d := ui.ctx.mouse - move.from
	return move.w != nil && d.x * d.x + d.y * d.y > 16
}

// The window held by its title bar: it follows the pointer, drawn over the
// others, and drops where drop_zone says when the button comes up.
held_window :: proc() {
	w := move.w
	if w == nil do return
	if dragging() {
		ui.set_cursor(.Grabbing)
		aim(&w.at, {ui.ctx.mouse.x - move.grab.x + cam.x, ui.ctx.mouse.y - move.grab.y, w.target.w, w.target.h}, true)
		if at, kind, after, zone, ok := drop_zone(); ok {
			ui.draw_box(zone, ui.alpha(ui.ctx.theme.accent, 0.18), 12, 2, ui.ctx.theme.accent)
			if !ui.ctx.mouse_down[0] {
				detach(w)
				attach(w, at, kind, after)
				follow = true
				ui.request_redraw() // this frame's layout is out of date, and nothing else is moving yet
			}
		}
	}
	draw_window(w)
	if !ui.ctx.mouse_down[0] do move.w = nil
}

// Where the held window would land: beside the window under the pointer, on
// the side of the edge the pointer is nearest.
drop_zone :: proc() -> (at: ^Node, kind: Kind, after: bool, zone: ui.Rect, ok: bool) {
	if !dragging() do return
	for w in windows {
		r := w.target
		r.x -= cam.x
		if w.closing || w == move.w || !ui.contains(r, ui.ctx.mouse) do continue
		u := (ui.ctx.mouse - {r.x, r.y}) / {r.w, r.h}
		edge := slice.min_index([]f32{u.x, 1 - u.x, u.y, 1 - u.y})
		kind, after = Kind.Row if edge < 2 else .Column, edge % 2 == 1
		zone = r
		if kind == .Row do zone.w /= 2
		else do zone.h /= 2
		if after && kind == .Row do zone.x += zone.w
		if after && kind == .Column do zone.y += zone.h
		return w, kind, after, zone, true
	}
	return
}

// ---------------------------------------------------------------------------
// Overview

// Lays the windows out in the grid that shows them largest, in tree order.
place_cells :: proc() {
	ws: [dynamic]^Node
	ws.allocator = context.temp_allocator
	leaves(root, &ws)
	n := len(ws)
	if n == 0 do return
	LABEL :: f32(28)
	GX, GY :: f32(40), f32(28)
	area := ui.inset_xy(view, 64, 40)
	ref := [2]f32{win_w, view.h - 2 * GAP}
	s, cols: f32 = 0, 1
	for c in 1..=n {
		rows := f32((n + c - 1) / c)
		cs := min((area.w - GX * f32(c - 1)) / (f32(c) * ref.x), (area.h - GY * (rows - 1) - LABEL * rows) / (rows * ref.y), 0.5)
		if cs > s do s, cols = cs, f32(c)
	}
	rows := math.ceil(f32(n) / cols)
	cell := ref * s
	o := [2]f32{area.x, area.y} + ([2]f32{area.w, area.h} - {cols * (cell.x + GX) - GX, rows * (cell.y + LABEL + GY) - GY}) / 2
	for w, i in ws {
		p := o + {f32(i) - f32(i / int(cols)) * cols, f32(i / int(cols))} * (cell + {GX, LABEL + GY})
		k := min(s, cell.x / w.target.w, cell.y / w.target.h)
		size := [2]f32{w.target.w, w.target.h} * k
		aim(&w.cell, {p.x + (cell.x - size.x) / 2, p.y + (cell.y - size.y) / 2, size.x, size.y}, !overview || w.at[2].to == 0 || resized)
	}
}

// ---------------------------------------------------------------------------
// Drawing

top_bar :: proc() {
	t := &ui.ctx.theme
	ui.draw_rect({0, 0, ui.ctx.size.x, BAR_H}, t.panel)
	ui.draw_rect({0, BAR_H - 1, ui.ctx.size.x, 1}, t.divider)
	if ui.row(h = BAR_H, pad = 8, gap = 2) {
		ui.window_drag_region()
		ui.space(ui.ctx.titlebar_inset.x)
		ui.label("Panes", .Strong)
		ui.spacer()
		if ui.icon_button(.Plus, "New window  ⌘N") do open_window(top_level(focused), .Row)
		if ui.icon_button(.Split, "Split right  ⌘D") && focused != nil do open_window(focused, .Row)
		if ui.icon_button(.Split_Down, "Split down  ⇧⌘D") && focused != nil do open_window(focused, .Column)
		if ui.icon_button(.Search, "Open a file  ⌘P") do finder_open(pane_cwd(focused.pane) if focused != nil else "")
		if ui.icon_button(.Pencil, "Edit  ⌘E") do open_window(focused if focused != nil else top_level(focused), .Row, edit = true)
		if ui.icon_button(.Close, "Close  ⌘W") && focused != nil do close_window(focused)
		ui.space(8)
		if ui.icon_button(.Grid, "Overview  ⌘O", selected = overview) do toggle_overview()
	}
}

// A small picture of the whole strip in the title bar: every window, the
// focused one lit, and a frame around what is on screen. Clicking a window
// focuses it; dragging moves the frame.
minimap :: proc() {
	t := &ui.ctx.theme
	if max_cam == 0 do return
	ui.ctx.opacity = 1 - clamp(ov.x, 0, 1)
	defer ui.ctx.opacity = 1
	total := max_cam + view.w
	s := min(28 / view.h, 420 / total)
	m := ui.Rect{math.round((ui.ctx.size.x - total * s) / 2), math.round((BAR_H - view.h * s) / 2), total * s, view.h * s}
	to_map :: proc(r: ui.Rect, m: ui.Rect, s: f32) -> ui.Rect { return {m.x + r.x * s, m.y + (r.y - view.y) * s, r.w * s, r.h * s} }

	id := ui.make_id(#location())
	res := ui.interact(id, ui.inset(m, -4))
	if res.pressed do map_drag.from, map_drag.on = ui.ctx.mouse.x, false
	if res.down && abs(ui.ctx.mouse.x - map_drag.from) > 3 do map_drag.on = true
	if res.down && map_drag.on {
		x := clamp(cam.x + (ui.ctx.mouse.x - map_drag.from) / s, 0, max_cam)
		cam = {x = x, to = x}
		map_drag.from = ui.ctx.mouse.x
		swipe.at, swipe.on = ui.ctx.time, true
	}
	if res.clicked && !map_drag.on {
		for w in windows do if !w.closing && ui.contains(ui.inset(to_map(w.target, m, s), -GAP * s / 2), ui.ctx.mouse) do focused, follow = w, true
	}
	if res.hovered || res.down do ui.set_cursor(.Grabbing if map_drag.on && res.down else .Pointing_Hand)

	ui.draw_box(ui.inset(m, -3), ui.mix(t.bg, t.accent, 0.16), 5, 1, t.border)
	for w in windows {
		ui.ctx.opacity = (1 - clamp(ov.x, 0, 1)) * clamp(w.life.x, 0, 1)
		r := ui.inset(to_map(rect(w.at), m, s), 1)
		if w == focused do ui.draw_box(r, t.accent, 2)
		else do ui.draw_box(r, t.surface, 2, 1, t.border_strong)
	}
	ui.ctx.opacity = 1 - clamp(ov.x, 0, 1)
	ui.draw_box(ui.inset({m.x + cam.x * s, m.y, view.w * s, m.h}, -2), {}, 4, 1.5, t.text)
}

draw_window :: proc(w: ^Node) {
	t := &ui.ctx.theme
	b := rect(w.at)
	b.x -= cam.x
	d := lerp_rect(b, rect(w.cell), ov.x)
	id := ui.make_id(#location(), u64(w.num))
	cid := ui.make_id(#location(), u64(w.num))
	res: ui.Interaction
	if !w.closing do res = ui.interact(id, d)
	lift := ui.anim(id, 0, 1 if overview && (res.hovered || ui.ctx.hot == cid) else 0, 18)
	d = scale_rect(d, (0.9 + 0.1 * w.life.x) * (1 + 0.04 * lift))
	z := d.w / b.w // how much the content is scaled
	zooming = z != w.last_z
	w.last_z = z
	ui.ctx.opacity = clamp(w.life.x, 0, 1)
	defer ui.ctx.opacity = 1

	if overview && res.hovered do ui.set_cursor(.Pointing_Hand)
	if res.pressed && !overview {
		focused = w
		if ui.ctx.mouse.y < d.y + TITLE_H do move = {w, ui.ctx.mouse - {d.x, d.y}, ui.ctx.mouse}
	}
	if res.clicked && !overview && !dragging() do follow = true
	if res.clicked && overview {
		focused = w
		toggle_overview()
	}
	if res.hovered && !overview && abs(ui.ctx.scroll_px.y) > abs(ui.ctx.scroll_px.x) do pane_scroll(w.pane, ui.ctx.scroll_px.y / line_h)
	if !w.closing do pane_fit(w.pane, w.target.w, w.target.h - TITLE_H)

	radius := 10 + 6 * clamp(ov.x, 0, 1)
	ui.draw_elevation(d, radius, 2)
	// No box under the title bar and the pane: they cover all of it, and
	// each layer over the whole window costs the GPU a lot on a big screen.
	ui.push_clip(d)

	th := TITLE_H * z
	title := pane_title(w.pane)
	ui.draw_box({d.x, d.y, d.w, th}, t.panel, {radius, radius, 0, 0})
	// Under the divider, which is translucent, and the pixel after it: 1
	// would be a hairline, one physical pixel. The pane covers the rest.
	ui.draw_rect({d.x, d.y + th, d.w, 2}, t.surface)
	ui.draw_rect({d.x, d.y + th, d.w, 1}, t.divider)
	ui.draw_text_in({d.x + PAD * z, d.y, d.w, th}, title, scaled({size = 12, weight = .Medium}, z), t.text if w == focused else t.text_muted)

	body := ui.Rect{d.x, d.y + th + 1, d.w, d.h - th - 1}
	pressed := !overview && !w.closing && res.pressed && ui.contains(body, ui.ctx.mouse) // a press on the title bar moves the window instead
	pane_draw(w.pane, body, z, radius, w == focused && !overview, pressed)
	ui.pop_clip()

	if w == focused do ui.draw_box(ui.inset(d, -3), {}, radius + 3, 2, ui.alpha(t.accent, 0.9))

	if ov.x > 0.6 { // the label under its card, once the card is nearly there
		ui.ctx.opacity = clamp(min(w.life.x, (ov.x - 0.6) / 0.4), 0, 1)
		ui.draw_text_in({d.x - 40, d.y + d.h + 6, d.w + 80, 20}, title, ui.text_style(.Strong), t.text, .Center)
		ui.ctx.opacity = clamp(w.life.x, 0, 1)
	}

	// Close: in the title bar, or a badge on the corner of a hovered card.
	if w.closing || overview && lift < 0.01 do return
	cb := ui.Rect{d.x - 9, d.y - 9, 22, 22} if overview else ui.Rect{d.x + d.w - th, d.y, th, th}
	cres := ui.interact(cid, cb)
	if cres.clicked do close_window(w)
	if overview {
		ui.ctx.opacity *= lift
		ui.draw_elevation(cb, 11, 1)
		ui.draw_box(cb, t.raised, 11, 1, t.border_strong)
	} else if cres.hovered {
		ui.draw_box(ui.inset(cb, 5 * z), t.hover, 6 * z)
	}
	is := 12 * (1 if overview else z)
	ui.draw_icon(.Close, {cb.x + (cb.w - is) / 2, cb.y + (cb.h - is) / 2, is, is}, t.text if cres.hovered else t.text_muted, 2)
}

// ---------------------------------------------------------------------------
// Springs and rects

// Moves s towards s.to like a damped spring and keeps frames coming until it rests.
// st, z times bigger. While z changes from frame to frame, the glyphs at
// st's own size are scaled: at each frame's size they would all be
// rasterized again, every frame, which takes longer than a frame has. Once
// it stops, the text is drawn crisp at its size.
zooming: bool // the window being drawn is changing size

scaled :: proc(st: ui.Text_Style, z: f32) -> ui.Text_Style {
	st := st
	if z == 1 do return st
	if zooming do st.zoom = z
	else do st.size *= z
	return st
}

spring :: proc(s: ^Spring, stiffness, damping: f32) {
	if s.x == s.to && s.v == 0 do return
	ui.request_redraw()
	before := s.x
	for dt := ui.ctx.dt; dt > 0; dt -= 1.0 / 240 {
		h := min(dt, 1.0 / 240)
		s.v += (stiffness * (s.to - s.x) - damping * s.v) * h
		s.x += s.v * h
	}
	// Far from 0 an f32 can't take the tiny steps of the last stretch: x stops
	// short of to, and would ask for frames forever.
	stuck := s.x == before && ui.ctx.dt > 0 && abs(s.to - s.x) < 1
	if stuck || abs(s.to - s.x) < 0.002 && abs(s.v) < 0.02 do s^ = {x = s.to, to = s.to}
}

aim :: proc(s: ^[4]Spring, r: ui.Rect, snap: bool) {
	v := [4]f32{r.x, r.y, r.w, r.h}
	for &sp, i in s {
		sp.to = v[i]
		if snap do sp = {x = v[i], to = v[i]}
	}
}

rect :: proc(s: [4]Spring) -> ui.Rect { return {s[0].x, s[1].x, s[2].x, s[3].x} }

// Where w is for keyboard navigation: its grid cell or its tile.
key_rect :: proc(w: ^Node) -> ui.Rect {
	return {w.cell[0].to, w.cell[1].to, w.cell[2].to, w.cell[3].to} if overview else w.target
}

center :: proc(r: ui.Rect) -> [2]f32 { return {r.x + r.w / 2, r.y + r.h / 2} }

dist :: proc(a, b: ui.Rect) -> f32 { d := center(a) - center(b); return math.sqrt(d.x * d.x + d.y * d.y) }

lerp_rect :: proc(a, b: ui.Rect, t: f32) -> ui.Rect {
	return {a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.w + (b.w - a.w) * t, a.h + (b.h - a.h) * t}
}

scale_rect :: proc(r: ui.Rect, s: f32) -> ui.Rect {
	return {r.x + r.w * (1 - s) / 2, r.y + r.h * (1 - s) / 2, r.w * s, r.h * s}
}
