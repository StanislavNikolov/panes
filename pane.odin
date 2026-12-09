package panes

import ui "../058-frost/frost"

// What a window holds: a terminal or an editor. The rest of the app asks
// for what it needs through these, whichever it is.
Pane :: union { ^Term, ^Editor }

pane_free :: proc(p: Pane) {
	switch v in p {
	case ^Term:   term_free(v)
	case ^Editor: editor_free(v)
	}
}

pane_close :: proc(p: Pane) {
	if t, ok := p.(^Term); ok do term_close(t)
}

// It is done: the shell exited, or :q.
pane_gone :: proc(p: Pane) -> bool {
	switch v in p {
	case ^Term:   return v.dead
	case ^Editor: return v.quit
	}
	return false
}

pane_cwd :: proc(p: Pane) -> string {
	switch v in p {
	case ^Term:   return term_cwd(v)
	case ^Editor: return editor_cwd(v)
	}
	return ""
}

pane_title :: proc(p: Pane) -> string {
	switch v in p {
	case ^Term:   return term_title(v)
	case ^Editor: return editor_title(v)
	}
	return ""
}

// Rows of the wheel, positive towards the start.
pane_scroll :: proc(p: Pane, rows: f32) {
	switch v in p {
	case ^Term:   term_scroll(v, rows)
	case ^Editor: editor_scroll(v, rows)
	}
}

// Fits it to a window of w x h, without its title bar.
pane_fit :: proc(p: Pane, w, h: f32) {
	switch v in p {
	case ^Term:   term_fit(v, w, h)
	case ^Editor: editor_fit(v, w, h)
	}
}

// Draws it into body, the bottom of a window with corners of radius, scaled
// by z. pressed: the button went down on body this frame.
pane_draw :: proc(p: Pane, body: ui.Rect, z, radius: f32, focused, pressed: bool) {
	switch v in p {
	case ^Term:
		term_mouse(v, body, z, pressed)
		ui.push_clip(body)
		term_draw(v, body, z, radius, focused)
		find_bar(v, body, z, focused)
		ui.pop_clip()
	case ^Editor:
		ui.push_clip(body)
		editor_draw(v, body, z, radius, focused, pressed)
		ui.pop_clip()
	}
}

// The focused pane's keys: Command shortcuts stay the app's.
pane_keys :: proc(p: Pane) {
	switch v in p {
	case ^Term:   term_keys(v)
	case ^Editor: editor_keys(v)
	}
}

// Copies what is selected; returns it, empty if nothing is.
pane_copy :: proc(p: Pane) -> string {
	switch v in p {
	case ^Term:   return term_copy(v)
	case ^Editor: return editor_copy(v)
	}
	return ""
}

// text is changed in place.
pane_paste :: proc(p: Pane, text: []u8) {
	switch v in p {
	case ^Term:   term_paste(v, text)
	case ^Editor: editor_paste(v, string(text))
	}
}
