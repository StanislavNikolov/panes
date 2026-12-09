package panes

/*
⌘F: find text in a terminal, its scrollback included, as in Ghostty.

libghostty does the searching; this keeps it fed. While the find bar is open,
each frame the terminal is drawn gives the search what changed and lets it
work for a few milliseconds, and asks for another frame until it has caught
up, so a long scrollback is searched without holding a frame up.

The matches on screen are lit, the chosen one more. Enter or ⌘G goes to the
next one up, into the scrollback; ⇧Enter or ⇧⌘G back down. Escape closes the
bar. Typing goes to the bar until the terminal is clicked; ⌘F gives it back.

In an editor, ⌘F starts its own search, /, and ⌘G and ⇧⌘G are n and N.
*/

import "core:fmt"
import "core:strings"
import tm "core:time"
import ui "../058-frost/frost"
import gt "ghostty"

Find :: struct {
	open:   bool,
	typing: bool, // the keys go to the bar, not the shell
	search: gt.Search,
	needle: strings.Builder,
	caret, anchor: int,
	total:  int,
	index:  int,  // the chosen match, counted up from the newest; -1 for none
	done:   bool, // the search has caught up with the terminal
	hits:   [dynamic]Find_Hit, // the matches on screen, a piece per row
}

// Cells x0 to x1 of viewport row y.
Find_Hit :: struct { y, x0, x1: u16, chosen: bool }

FIND_WORK :: 3 * tm.Millisecond // of searching a frame

// Opens the find bar, or takes the typing back to it. What it holds is
// selected, so typing replaces the last search.
term_find_open :: proc(t: ^Term) {
	f := &t.find
	if f.search == nil && gt.search_new(nil, &f.search, t.vt) != .Success do return
	if !f.open {
		f.open, f.index = true, -1
		term_find_set_needle(t)
	}
	f.typing = true
	f.anchor, f.caret = 0, len(f.needle.buf)
	ui.request_redraw()
}

term_find_close :: proc(t: ^Term) {
	f := &t.find
	gt.search_free(f.search) // nil is fine
	f.search, f.open, f.typing = nil, false, false
	clear(&f.hits)
	ui.request_redraw()
}

term_find_free :: proc(t: ^Term) {
	gt.search_free(t.find.search)
	strings.builder_destroy(&t.find.needle)
	delete(t.find.hits)
}

term_find_set_needle :: proc(t: ^Term) {
	f := &t.find
	s := strings.to_string(f.needle)
	needle := gt.String{raw_data(s), len(s)}
	gt.search_set(f.search, .Needle, &needle) // the same needle again keeps what was found
	f.done = false
}

// Goes to the next match up the scrollback (dir 1) or down (-1). With the
// bar closed, it opens again on the last search, the typing left to the shell.
term_find_step :: proc(t: ^Term, dir: int) {
	f := &t.find
	if !f.open {
		if len(f.needle.buf) == 0 do return
		term_find_open(t)
		f.typing = false
	}
	if len(f.needle.buf) == 0 do return
	r := gt.search_select_next(f.search) if dir > 0 else gt.search_select_prev(f.search)
	if r == .Success {
		t.shift = 0 // the viewport is on a whole row now
		t.stale = true
	}
	ui.request_redraw()
}

// The typing, while it goes to the bar.
term_find_keys :: proc(t: ^Term) {
	f := &t.find
	if ui.key_pressed(.escape) {
		term_find_close(t)
		return
	}
	if ui.shortcut(.enter, {.Shift}) do term_find_step(t, -1)
	id := ui.make_id(#location(), u64(uintptr(t)))
	flags, _ := ui.edit_text(id, &f.needle, &f.caret, &f.anchor, false, false)
	if .Changed in flags do term_find_set_needle(t)
	if .Submitted in flags do term_find_step(t, 1)
	// The rest of the keys are dropped: none of them reach the shell.
}

// Lets the search catch up, and reads where its matches are on screen.
// Right after the terminal is brought up to date for drawing: the places
// it gives are good only until the terminal next changes.
term_find_update :: proc(t: ^Term) {
	f := &t.find
	if !f.open do return
	clear(&f.hits)
	if len(f.needle.buf) == 0 {
		f.total, f.index, f.done = 0, -1, true
		return
	}
	start := tm.tick_now()
	status: gt.Search_Status
	for {
		gt.search_feed(f.search)
		for {
			gt.search_tick(f.search, &status)
			if status != .Running || tm.tick_since(start) > FIND_WORK do break
		}
		if status == .Complete || tm.tick_since(start) > FIND_WORK do break
	}
	f.done = status == .Complete
	if !f.done do ui.request_redraw()

	total, index: uint
	gt.search_get(f.search, .Total_Matches, &total)
	f.total = int(total)
	f.index = int(index) if gt.search_get(f.search, .Selected_Index, &index) == .Success else -1

	buf: [128]gt.Selection
	matches := buf[:]
	sb := gt.Selection_Buffer{ptr = &buf[0], cap = len(buf)}
	r := gt.search_get(f.search, .Viewport_Matches, &sb)
	if r == .Out_Of_Space {
		matches = make([]gt.Selection, sb.len, context.temp_allocator)
		sb = {ptr = raw_data(matches), cap = len(matches)}
		r = gt.search_get(f.search, .Viewport_Matches, &sb)
	}
	if r == .Success do for &m in matches[:sb.len] do term_find_hit(t, &m, false)
	chosen: gt.Selection
	if gt.search_get(f.search, .Selected_Match, &chosen) == .Success do term_find_hit(t, &chosen, true)
}

// The rows of the screen a match covers. One not wholly on screen is left out.
@(private = "file")
term_find_hit :: proc(t: ^Term, m: ^gt.Selection, chosen: bool) {
	a, b: gt.Point_Coordinate
	if gt.terminal_point_from_grid_ref(t.vt, &m.start, .Viewport, &a) != .Success do return
	if gt.terminal_point_from_grid_ref(t.vt, &m.end, .Viewport, &b) != .Success do return
	if b.y < a.y || b.y == a.y && b.x < a.x do a, b = b, a
	for y in a.y..=b.y {
		x0 := a.x if y == a.y else 0
		x1 := b.x if y == b.y else u16(max(t.cols - 1, 0))
		append(&t.find.hits, Find_Hit{u16(y), x0, x1, chosen})
	}
}

// The find bar, in the top right corner of the terminal drawn in body,
// scaled by z.
find_bar :: proc(t: ^Term, body: ui.Rect, z: f32, focused: bool) {
	f := &t.find
	if !f.open do return
	th := &ui.ctx.theme
	W, H, M :: f32(340), f32(32), f32(8)
	r := ui.Rect{body.x + body.w - (W + M) * z, body.y + M * z, W * z, H * z}
	live := !overview // in the overview it is only a picture
	if live {
		res := ui.interact(ui.make_id(#location(), u64(uintptr(t))), r) // the bar takes its own clicks
		if res.pressed do f.typing = true
	}
	ui.draw_elevation(r, 8 * z, 2)
	ui.draw_box(r, th.raised, 8 * z, 1, th.border_strong)

	// Close, down and up, from the right.
	bs := 24 * z
	x := r.x + r.w - 4 * z
	button :: proc(t: ^Term, icon: ui.Icon, r: ui.Rect, z: f32, live: bool, n: u64) -> bool {
		th := &ui.ctx.theme
		res: ui.Interaction
		if live do res = ui.interact(ui.make_id(#location(), u64(uintptr(t)) ~ n), r)
		if res.hovered do ui.draw_box(r, th.hover, 6 * z)
		s := 14 * z
		ui.draw_icon(icon, {r.x + (r.w - s) / 2, r.y + (r.h - s) / 2, s, s}, th.text if res.hovered else th.text_muted, 2)
		return res.clicked
	}
	y := r.y + (r.h - bs) / 2
	x -= bs
	if button(t, .Close, {x, y, bs, bs}, z, live, 1) {
		term_find_close(t)
		return
	}
	x -= bs
	if button(t, .Chevron_Down, {x, y, bs, bs}, z, live, 2) do term_find_step(t, -1)
	x -= bs
	if button(t, .Chevron_Up, {x, y, bs, bs}, z, live, 3) do term_find_step(t, 1)

	// How many, and which.
	small := scaled(ui.text_style(.Small), z)
	count: string
	switch {
	case len(f.needle.buf) == 0:
	case f.total == 0 && f.done: count = "No matches"
	case f.index >= 0:           count = fmt.tprintf("%d of %d", f.index + 1, f.total)
	case f.total == 1:           count = "1 match"
	case:                        count = fmt.tprintf("%d matches", f.total)
	}
	if count != "" && !f.done do count = strings.concatenate({count, "…"}, context.temp_allocator)
	cw := ui.measure_text(count, small) if count != "" else 0
	x -= cw + 8 * z
	ui.draw_text_in({x, r.y, cw, r.h}, count, small, th.text_muted)

	// The text, scrolled to keep the caret in view.
	ui.draw_icon(.Search, {r.x + 10 * z, r.y + (r.h - 14 * z) / 2, 14 * z, 14 * z}, th.text_faint, 1.9)
	field := ui.Rect{r.x + 32 * z, r.y, x - 8 * z - (r.x + 32 * z), r.h}
	st := scaled(ui.text_style(.Body), z)
	s := strings.to_string(f.needle)
	caret, anchor := clamp(f.caret, 0, len(s)), clamp(f.anchor, 0, len(s))
	cx := ui.text_x_of(s, st, caret)
	ox := field.x - max(cx - field.w + 2 * z, 0)
	ui.push_clip(field)
	defer ui.pop_clip()
	typing := f.typing && focused && live
	if caret != anchor && typing {
		x0, x1 := ui.text_x_of(s, st, min(caret, anchor)), ui.text_x_of(s, st, max(caret, anchor))
		ui.draw_box({ox + x0, r.y + 7 * z, x1 - x0, r.h - 14 * z}, ui.alpha(th.accent, 0.32), 3 * z)
	}
	if s == "" do ui.draw_text_in(field, "Find", st, th.text_faint)
	else do ui.draw_text_in({ox, r.y, 0, r.h}, s, st, th.text)
	if typing {
		lh := ui.line_height(st)
		ui.draw_rect({ox + cx - 0.5, r.y + (r.h - lh) / 2, 1.5 if ui.ctx.scale > 1 else 1, lh}, th.accent)
	}
}

// ⌘F, ⌘G and ⇧⌘G for whatever the pane is.
pane_find :: proc(p: Pane) {
	switch v in p {
	case ^Term: term_find_open(v)
	case ^Editor:
		if v.mode != .Normal do editor_key(v, ESC)
		editor_key(v, '/')
	}
}

pane_find_step :: proc(p: Pane, dir: int) {
	switch v in p {
	case ^Term:   term_find_step(v, dir)
	case ^Editor: editor_key(v, 'n' if dir > 0 else 'N')
	}
}
