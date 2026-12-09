package panes

/*
A shell on a pty, and the libghostty terminal that reads what it writes.

The pty is read by a dispatch source on the main queue: when the shell
writes, its output is fed to the terminal on the main thread and a frame is
asked for. Nothing polls, so an idle terminal costs nothing.

The screen is drawn from a copy of its cells, and only the rows libghostty
marks as changed are read again, so a frame costs nothing for a terminal that
has not changed, and a few rows for one that has.

Scrolling moves by pixels, not rows: the viewport moves by whole rows, and
the screen is drawn shifted up by what is left of a row, the row under the
viewport showing at the bottom. Once the scrolling stops it settles on a row.
*/

import "base:runtime"
import "core:c"
import "core:math"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "core:path/filepath"
import "core:sys/darwin"
import cf "core:sys/darwin/CoreFoundation"
import "core:sys/posix"
import ui "../058-frost/frost"
import glass "../058-frost/glass/glass"
import gt "ghostty"

Term :: struct {
	vt:     gt.Terminal,
	rs:     gt.Render_State,
	rows:   gt.Row_Iterator,
	cells:  gt.Row_Cells,
	pid:    posix.pid_t,
	fd:     posix.FD,
	source: cf.dispatch_source_t, // reads fd on the main queue
	size:   [2]u16,  // columns, rows
	dark:   Maybe(bool), // the theme its colors were set for
	scroll: f32,     // rows scrolled by the wheel and not yet sent (the alternate screen)
	body:   ui.Rect, // where it was last drawn, scaled by z
	z:      f32,
	shift:  f32,     // 0 to 1: how far up the screen is drawn, in rows, when scrolled between rows
	scrolled_at: f64, // when the wheel last moved it
	below:  gt.Render_State, // the screen a row further down, for the row under the viewport
	dead:   bool,    // the shell exited
	held:   f64,     // when the program began holding the screen (mode 2026), 0 if it is not
	resized: f64,    // when its size changed and the program has not answered since, 0 if it has

	// Selecting with the mouse
	gesture:   gt.Selection_Gesture,
	selecting: bool,   // the button went down on the screen and is held
	drag_at:   [2]f32, // the pointer at the last drag event
	tick_at:   f64,    // the last autoscroll tick

	find: Find, // ⌘F, see find.odin

	// The copy of the screen it is drawn from.
	stale:  bool,    // the terminal changed since the copy was made
	cols:   int,
	grid:   []Cell,  // rows of cols, and the row under the viewport
	lines:  []Line,  // what each of them draws, made from its cells
	colors: gt.Render_Colors,
	cursor: gt.Render_Cursor,
}

Cell :: struct {
	fg, bg: gt.Rgb, // inverse video already swapped
	flags:  Cell_Flags,
	n:      u8,     // bytes of text
	text:   [14]u8, // its grapheme, UTF-8
}
Cell_Flags :: bit_set[enum u8 { Bg, Bold, Faint, Underline }; u8]

// A row as draws: stretches of one background, and runs of text that look
// the same. A run is ASCII drawn a cell per character, or one other
// character in one cell (a box drawing shape, or a glyph).
Line :: struct {
	bgs:  [dynamic]Span,
	runs: [dynamic]Span,
	text: [dynamic]u8, // the runs' text, one after another
	sel:  Maybe([2]u16), // the selected cells, first and last
}
Span :: struct {
	x, n:   u16,  // cells
	at, len: u16, // its text in Line.text
	color:  gt.Rgb,
	flags:  Cell_Flags,
	ascii:  bool,
}

encoder:   gt.Key_Encoder
key_event: gt.Key_Event
mouse_encoder: gt.Mouse_Encoder
mouse_event:   gt.Mouse_Event
gesture_events: [gt.Gesture_Event_Type]gt.Selection_Gesture_Event

// Starts a shell in dir, or in the home folder without one (or if dir is gone).
term_open :: proc(dir := "") -> ^Term {
	if encoder == nil {
		gt.key_encoder_new(nil, &encoder)
		gt.key_event_new(nil, &key_event)
		gt.mouse_encoder_new(nil, &mouse_encoder)
		gt.mouse_event_new(nil, &mouse_event)
		posix.signal(.SIGCHLD, auto_cast posix.SIG_IGN) // exited shells are reaped by the system
		for &e, type in gesture_events do gt.selection_gesture_event_new(nil, &e, type)
		interval := u64(500_000_000) // a second click within it selects a word, a third a line
		gt.selection_gesture_event_set(gesture_events[.Press], .Repeat_Interval_Ns, &interval)
	}
	t := new(Term)
	t.size, t.stale = {COLS, 40}, true
	gt.terminal_new(nil, &t.vt, t.size.x, t.size.y)
	gt.terminal_set(t.vt, .Userdata, t)
	gt.terminal_set(t.vt, .Write_Pty, rawptr(write_pty))
	gt.render_state_new(nil, &t.rs)
	gt.render_state_new(nil, &t.below)
	gt.render_state_row_iterator_new(nil, &t.rows)
	gt.render_state_row_cells_new(nil, &t.cells)
	gt.selection_gesture_new(nil, &t.gesture)

	// Everything the child needs is made before the fork: after it, it only execs.
	shell := os.get_env("SHELL", context.temp_allocator)
	if shell == "" do shell = "/bin/zsh"
	argv := []cstring{strings.clone_to_cstring(strings.concatenate({"-", filepath.base(shell)}, context.temp_allocator), context.temp_allocator), nil} // "-": a login shell
	env, _ := os.environ(context.temp_allocator)
	envp: [dynamic]cstring
	envp.allocator = context.temp_allocator
	home := os.get_env("HOME", context.temp_allocator)
	start := dir if dir != "" else home
	for kv in env do if !strings.has_prefix(kv, "TERM=") && !strings.has_prefix(kv, "PWD=") do append(&envp, strings.clone_to_cstring(kv, context.temp_allocator))
	append(&envp, "TERM=xterm-256color", "COLORTERM=truecolor")
	append(&envp, strings.clone_to_cstring(strings.concatenate({"PWD=", start}, context.temp_allocator), context.temp_allocator), nil) // the shell keeps the path as given, symlinks and all
	path := strings.clone_to_cstring(shell, context.temp_allocator)
	cdir := strings.clone_to_cstring(start, context.temp_allocator)
	chome := strings.clone_to_cstring(home, context.temp_allocator)

	ws := Winsize{t.size.y, t.size.x, 0, 0}
	fd: c.int
	// The child is born in the folder: the app steps into it around the fork,
	// so the shell's folder never reads as the app's, even right after.
	here := posix.open(".", {.CLOEXEC}) // not passed on to the shell
	if chdir(cdir) != 0 do chdir(chome)
	t.pid = forkpty(&fd, nil, nil, &ws)
	if t.pid != 0 {
		fchdir(here)
		posix.close(here)
	}
	if t.pid == 0 {
		execve(path, raw_data(argv), raw_data(envp))
		_exit(127)
	}
	t.fd = posix.FD(fd)
	posix.fcntl(t.fd, .SETFL, posix.fcntl(t.fd, .GETFL) | posix.O_NONBLOCK)
	t.source = cf.dispatch_source_create(auto_cast &_dispatch_source_type_read, uintptr(fd), 0, auto_cast &_dispatch_main_q)
	cf.dispatch_set_context({_ds = t.source}, t)
	cf.dispatch_source_set_event_handler_f(t.source, on_readable)
	cf.dispatch_source_set_cancel_handler_f(t.source, on_cancel)
	cf.dispatch_resume({_ds = t.source})
	return t
}

// Hangs up on the shell. The terminal stays drawable until term_free.
term_close :: proc(t: ^Term) {
	if t.dead do return
	t.dead = true
	posix.kill(t.pid, .SIGHUP)
	cf.dispatch_source_cancel(t.source)
}

term_free :: proc(t: ^Term) {
	gt.render_state_row_cells_free(t.cells)
	gt.render_state_row_iterator_free(t.rows)
	gt.render_state_free(t.rs)
	gt.render_state_free(t.below)
	gt.selection_gesture_free(t.gesture, t.vt)
	term_find_free(t)
	gt.terminal_free(t.vt)
	delete(t.grid)
	for &l in t.lines do line_free(&l)
	delete(t.lines)
	free(t)
}

on_readable :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	t := (^Term)(ctx)
	buf: [1 << 16]u8
	for _ in 0..<16 { // then let a frame through
		n := posix.read(t.fd, &buf[0], len(buf))
		if n > 0 {
			gt.terminal_vt_write(t.vt, &buf[0], uint(n))
			t.stale, t.resized = true, 0
			continue
		}
		if n == 0 || posix.errno() != .EAGAIN { // the shell is gone
			t.dead = true
			cf.dispatch_source_cancel(t.source)
		}
		break
	}
	glass.request_frame(ui.ctx.window)
}

on_cancel :: proc "c" (ctx: rawptr) {
	t := (^Term)(ctx)
	posix.close(t.fd)
	cf.dispatch_release({_ds = t.source})
}

write_pty :: proc "c" (_: gt.Terminal, userdata: rawptr, data: [^]u8, len: uint) {
	term_send((^Term)(userdata), data[:len])
}

term_send :: proc "contextless" (t: ^Term, data: []u8) {
	if !t.dead && len(data) > 0 do posix.write(t.fd, raw_data(data), len(data))
}

// Fits the terminal to a window of size w x h (without its title bar).
term_fit :: proc(t: ^Term, w, h: f32) {
	size := [2]u16{u16(max((w - 2 * PAD) / char_w + 0.01, 1)), u16(max((h - 2 * PAD) / line_h + 0.01, 1))}
	if size == t.size do return
	t.size, t.stale = size, true
	if t.resized == 0 do t.resized = ui.ctx.time
	s := ui.ctx.scale
	gt.terminal_resize(t.vt, size.x, size.y, u32(char_w * s), u32(line_h * s))
	ws := Winsize{size.y, size.x, u16(f32(size.x) * char_w * s), u16(f32(size.y) * line_h * s)}
	darwin.syscall_ioctl(c.int(t.fd), TIOCSWINSZ, &ws)
}

// The shell's working folder, from the system: it needs nothing of the shell.
// Empty if the shell is gone.
term_cwd :: proc(t: ^Term) -> string {
	if t.dead do return ""
	// struct proc_vnodepathinfo: the current folder's vnode_info (152 bytes)
	// and path (MAXPATHLEN), then the same for the root folder.
	info: [2 * (152 + 1024)]u8
	if proc_pidinfo(c.int(t.pid), PROC_PIDVNODEPATHINFO, 0, &info, c.int(len(info))) != c.int(len(info)) do return ""
	return strings.clone_from_cstring(cstring(&info[152]), context.temp_allocator)
}

term_title :: proc(t: ^Term) -> string {
	s: gt.String
	if gt.terminal_get(t.vt, .Title, &s) == .Success && s.len > 0 do return strings.clone(string(s.ptr[:s.len]), context.temp_allocator)
	return filepath.base(os.get_env("SHELL", context.temp_allocator))
}

// Scrolls by rows (positive: back into the scrollback), as Ghostty does. A
// program that asked for the mouse (Claude Code, say) gets the wheel itself,
// a press of button 4 or 5 a row. Other full-screen programs, such as less
// and vim, have no scrollback, so they get arrow keys.
term_scroll :: proc(t: ^Term, rows: f32) {
	screen: gt.Screen
	gt.terminal_get(t.vt, .Active_Screen, &screen)
	tracking: bool
	gt.terminal_get(t.vt, .Mouse_Tracking, &tracking)
	arrows := gt.Mode_Config{mode = gt.mode(1007)} // alternate scroll: on unless the program turned it off
	gt.terminal_get(t.vt, .Mode, &arrows)
	if tracking || screen == .Alternate {
		t.scroll += rows
		n := int(t.scroll)
		t.scroll -= f32(n)
		if tracking {
			for _ in 0..<abs(n) do term_wheel(t, .Four if n > 0 else .Five)
		} else if arrows.value {
			for _ in 0..<abs(n) do term_key(t, .arrow_up if n > 0 else .arrow_down, {}, false)
		}
		return
	}
	scroll_to(t, scrolled_back(t) + rows)
	t.scrolled_at = ui.ctx.time
}

// Sends a turn of the wheel, at the pointer, to the program.
term_wheel :: proc(t: ^Term, button: gt.Mouse_Button) {
	s := ui.ctx.scale
	p := (ui.ctx.mouse - {t.body.x, t.body.y}) / t.z * s // pixels from the surface's corner
	size := gt.Mouse_Encoder_Size{
		size          = size_of(gt.Mouse_Encoder_Size),
		screen_width  = u32(t.body.w / t.z * s),
		screen_height = u32(t.body.h / t.z * s),
		cell_width    = u32(math.round(char_w * s)),
		cell_height   = u32(math.round(line_h * s)),
		padding_top   = u32(math.round(PAD * s)),
		padding_left  = u32(math.round(PAD * s)),
	}
	size.padding_right = size.screen_width - min(size.screen_width, size.padding_left + u32(t.size.x) * size.cell_width)
	size.padding_bottom = size.screen_height - min(size.screen_height, size.padding_top + u32(t.size.y) * size.cell_height)
	gt.mouse_encoder_set_from_terminal(mouse_encoder, t.vt)
	gt.mouse_encoder_set(mouse_encoder, .Size, &size)
	gt.mouse_event_set_action(mouse_event, .Press)
	gt.mouse_event_set_button(mouse_event, button)
	gt.mouse_event_set_mods(mouse_event, {})
	gt.mouse_event_set_position(mouse_event, {p.x, p.y})
	buf: [64]u8
	n: uint
	if gt.mouse_encoder_encode(mouse_encoder, mouse_event, &buf[0], len(buf), &n) == .Success do term_send(t, buf[:n])
}

// How far the screen is scrolled back, in rows.
scrolled_back :: proc(t: ^Term) -> f32 {
	sb: gt.Scrollbar
	gt.terminal_get(t.vt, .Scrollbar, &sb)
	return f32(sb.total - sb.offset - sb.len) - t.shift
}

// Scrolls to rows back from the bottom: the viewport to the next whole row
// back, and the screen drawn up by the rest.
scroll_to :: proc(t: ^Term, rows: f32) {
	sb: gt.Scrollbar
	gt.terminal_get(t.vt, .Scrollbar, &sb)
	at := clamp(rows, 0, f32(sb.total - sb.len))
	n := math.ceil(at - 0.001) // within a thousandth of a row is on it
	if back := f32(sb.total - sb.offset - sb.len); n != back {
		v := gt.Scroll_Viewport{tag = .Delta}
		v.value.delta = int(back - n)
		gt.terminal_scroll_viewport(t.vt, v)
	}
	t.shift = max(n - at, 0)
	t.stale = true
}

// Once the scrolling has stopped, a screen between rows glides to the nearer one.
settle :: proc(t: ^Term) {
	if t.shift == 0 do return
	if wait := t.scrolled_at + 0.1 - ui.ctx.time; wait > 0 {
		ui.wake_after(wait)
		return
	}
	at := scrolled_back(t)
	to := math.round(at)
	if abs(to - at) > 0.01 do to = at + (to - at) * min(ui.ctx.dt * 20, 1)
	scroll_to(t, to)
	ui.request_redraw()
}

// ---------------------------------------------------------------------------
// Input

// Sends a key press if it is one the terminal encodes: keys that type no
// text, and Control combinations. Text itself comes in as text (term_text).
term_key :: proc(t: ^Term, key: glass.Key, mods: glass.Modifiers, repeat: bool) -> bool {
	k, special := key_map(key)
	if k == .Unidentified || !special && .Control not_in mods do return false
	gm: gt.Mods
	if .Shift in mods   do gm += {.Shift}
	if .Control in mods do gm += {.Ctrl}
	if .Alt in mods     do gm += {.Alt}
	if .Super in mods   do gm += {.Super}
	// The unmodified character of the key, as the encoder wants it.
	ch: [1]u8
	#partial switch key {
	case .A..=.Z:       ch[0] = 'a' + u8(int(key) - int(glass.Key.A))
	case .num0..=.num9: ch[0] = '0' + u8(int(key) - int(glass.Key.num0))
	case .space:        ch[0] = ' '
	}
	text := string(ch[:1] if ch[0] != 0 else ch[:0])
	gt.key_event_set_action(key_event, .Repeat if repeat else .Press)
	gt.key_event_set_key(key_event, k)
	gt.key_event_set_mods(key_event, gm)
	gt.key_event_set_utf8(key_event, {raw_data(text), len(text)})
	gt.key_event_set_unshifted_codepoint(key_event, u32(text[0]) if len(text) > 0 else 0)
	gt.key_encoder_set_from_terminal(encoder, t.vt)
	buf: [64]u8
	n: uint
	if gt.key_encoder_encode(encoder, key_event, &buf[0], len(buf), &n) == .Success do term_send(t, buf[:n])
	return true
}

// This frame's typing, in order: keys the terminal encodes, and the text
// of the others.
term_keys :: proc(t: ^Term) {
	typed := false
	for &e in ui.ctx.keys { // F12 stays frost's: its frame-time overlay
		if e.key == .f12 || .Super in e.modifiers do continue
		if e.key != .none && term_key(t, e.key, e.modifiers, e.repeat) {
			ui.consume(&e)
			typed = true
		} else if e.char != 0 {
			buf, n := utf8.encode_rune(e.char)
			term_send(t, buf[:n])
			ui.consume(&e)
			typed = true
		}
	}
	if typed do term_unselect(t) // typing replaces what was selected, as in Ghostty
}

// Sends pasted text, made safe and bracketed if the program asked for it.
// The text is changed in place: control bytes that could run commands become spaces.
term_paste :: proc(t: ^Term, data: []u8) {
	if len(data) == 0 do return
	bracketed := gt.Mode_Config{mode = gt.mode(2004)}
	gt.terminal_get(t.vt, .Mode, &bracketed)
	out := make([]u8, len(data) + 12, context.temp_allocator) // the brackets are 6 bytes each
	n: uint
	if gt.paste_encode(raw_data(data), len(data), bracketed.value, raw_data(out), len(out), &n) == .Success do term_send(t, out[:n])
}

// Selects with the mouse, as Ghostty does: a drag selects cells, a double
// click a word, a triple click a line, and holding the pointer above or below
// the screen scrolls it. body is where the screen is drawn, scaled by z;
// pressed: the button went down on it this frame.
term_mouse :: proc(t: ^Term, body: ui.Rect, z: f32, pressed: bool) {
	t.body, t.z = body, z // for the wheel
	if pressed do t.find.typing = false // the keys go to the shell again
	if !pressed && !t.selecting do return
	s := ui.ctx.scale
	p := (ui.ctx.mouse - {body.x, body.y}) / z // points from the surface's corner
	pos := gt.Surface_Position{f64(p.x * s), f64(p.y * s)}
	cell := gt.Point_Coordinate{
		u16(clamp(math.floor((p.x - PAD) / char_w), 0, f32(t.size.x) - 1)),
		u32(clamp(math.floor((p.y - PAD) / line_h + t.shift), 0, f32(t.size.y) - 1)),
	}
	ref: gt.Grid_Ref
	if gt.terminal_grid_ref(t.vt, {tag = .Viewport, value = {coordinate = cell}}, &ref) != .Success do return
	geometry := gt.Gesture_Geometry{
		columns       = u32(t.size.x),
		cell_width    = u32(math.round(char_w * s)),
		padding_left  = u32(math.round(PAD * s)),
		screen_height = u32(body.h / z * s),
	}
	events := &gesture_events
	set :: gt.selection_gesture_event_set
	sel: gt.Selection

	if pressed {
		t.selecting, t.drag_at, t.tick_at = true, ui.ctx.mouse, ui.ctx.time
		time := u64(ui.ctx.time * 1e9)
		set(events[.Press], .Ref, &ref)
		set(events[.Press], .Position, &pos)
		set(events[.Press], .Time_Ns, &time)
		term_select(t, gt.selection_gesture_event(t.gesture, t.vt, events[.Press], &sel), &sel)
		return
	}
	if !ui.ctx.mouse_down[0] {
		set(events[.Release], .Ref, &ref)
		gt.selection_gesture_event(t.gesture, t.vt, events[.Release], nil)
		t.selecting = false
		return
	}
	if ui.ctx.mouse != t.drag_at {
		t.drag_at = ui.ctx.mouse
		set(events[.Drag], .Ref, &ref)
		set(events[.Drag], .Position, &pos)
		set(events[.Drag], .Geometry, &geometry)
		term_select(t, gt.selection_gesture_event(t.gesture, t.vt, events[.Drag], &sel), &sel)
	}
	// Held above or below the screen: scroll a row at a time, and keep frames coming.
	scroll: gt.Gesture_Autoscroll
	gt.selection_gesture_get(t.gesture, t.vt, .Autoscroll, &scroll)
	if scroll == .None do return
	TICK :: 1.0 / 25
	if ui.ctx.time - t.tick_at >= TICK {
		t.tick_at = ui.ctx.time
		set(events[.Autoscroll_Tick], .Viewport, &cell)
		set(events[.Autoscroll_Tick], .Position, &pos)
		set(events[.Autoscroll_Tick], .Geometry, &geometry)
		t.stale = true // the viewport moved
		term_select(t, gt.selection_gesture_event(t.gesture, t.vt, events[.Autoscroll_Tick], &sel), &sel)
	}
	ui.wake_after(TICK - (ui.ctx.time - t.tick_at))
}

// Makes sel the terminal's selection if the gesture made one (r is
// Success), or clears it if the gesture made none (No_Value).
term_select :: proc(t: ^Term, r: gt.Result, sel: ^gt.Selection) {
	if r == .Success {
		gt.terminal_set(t.vt, .Selection, sel)
		t.stale = true
	} else if r == .No_Value {
		term_unselect(t)
	}
}

term_unselect :: proc(t: ^Term) {
	sel: gt.Selection
	if gt.terminal_get(t.vt, .Selection, &sel) != .Success do return // none: nothing to redraw
	gt.terminal_set(t.vt, .Selection, nil)
	t.stale = true
}

// Puts the selected text on the clipboard, wrapped lines joined and trailing
// blanks trimmed, and returns it (in the temp allocator). Empty if nothing
// is selected.
term_copy :: proc(t: ^Term) -> string {
	sel: gt.Selection
	if gt.terminal_get(t.vt, .Selection, &sel) != .Success do return ""
	f: gt.Formatter
	if gt.formatter_terminal_new(nil, &f, t.vt) != .Success do return ""
	defer gt.formatter_free(f)
	unwrap := true
	gt.formatter_set(f, .Unwrap, &unwrap)
	gt.formatter_set(f, .Selection, &sel)
	n: uint
	if gt.formatter_format_buf(f, nil, 0, &n) != .Out_Of_Space do return "" // an error, or no text
	buf := make([]u8, n, context.temp_allocator)
	if gt.formatter_format_buf(f, raw_data(buf), n, &n) != .Success do return ""
	glass.clipboard_set(string(buf[:n]))
	return string(buf[:n])
}

// The ghostty key for a glass key, and whether it types no text of its own.
key_map :: proc(k: glass.Key) -> (gt.Key, bool) {
	#partial switch k {
	case .A..=.Z:      return gt.Key(int(gt.Key.A) + int(k) - int(glass.Key.A)), false
	case .num0..=.num9: return gt.Key(int(gt.Key.Digit_0) + int(k) - int(glass.Key.num0)), false
	case .f1..=.f12:   return gt.Key(int(gt.Key.F1) + int(k) - int(glass.Key.f1)), true
	case .enter:       return .Enter, true
	case .tab:         return .Tab, true
	case .backspace:   return .Backspace, true
	case .escape:      return .Escape, true
	case .delete:      return .Delete, true
	case .insert:      return .Insert, true
	case .home:        return .Home, true
	case .end:         return .End, true
	case .page_up:     return .Page_Up, true
	case .page_down:   return .Page_Down, true
	case .arrow_left:  return .Arrow_Left, true
	case .arrow_right: return .Arrow_Right, true
	case .arrow_up:    return .Arrow_Up, true
	case .arrow_down:  return .Arrow_Down, true
	case .space:       return .Space, false
	case .left_bracket:  return .Bracket_Left, false
	case .right_bracket: return .Bracket_Right, false
	case .back_slash:    return .Backslash, false
	case .minus:         return .Minus, false
	case .equals:        return .Equal, false
	case .semicolon:     return .Semicolon, false
	case .apostrophe:    return .Quote, false
	case .comma:         return .Comma, false
	case .dot:           return .Period, false
	case .forward_slash: return .Slash, false
	case .quote:         return .Backquote, false
	}
	return .Unidentified, false
}

// ---------------------------------------------------------------------------
// Drawing

// Brings the copy of the screen up to date, reading only the rows that changed.
term_sync :: proc(t: ^Term) {
	if d, ok := t.dark.?; !ok || d != ui.ctx.theme.dark do term_colors(t)
	if !t.stale do return
	// Resized, the screen shows what the program drew last until it answers
	// with one of the new size (Claude Code does in about 10 ms), for 0.1 s at
	// most. The screen as resized here is not what it means to show: in full
	// screen, the rows it keeps at the bottom are gone, or no longer there.
	if t.resized != 0 {
		if wait := t.resized + 0.1 - ui.ctx.time; wait > 0 {
			ui.wake_after(wait) // on_readable asks for a frame when it answers
			return
		}
		t.resized = 0
	}
	// A program redrawing inside a synchronized update (mode 2026) is shown
	// when the update ends, not half done; but for a second at most, as in Ghostty.
	sync := gt.Mode_Config{mode = gt.mode(2026)}
	gt.terminal_get(t.vt, .Mode, &sync)
	if !sync.value {
		t.held = 0
	} else {
		if t.held == 0 do t.held = ui.ctx.time
		if wait := t.held + 1 - ui.ctx.time; wait > 0 {
			ui.wake_after(wait) // on_readable asks for a frame when it ends
			return
		}
	}
	t.stale = false
	gt.render_state_update(t.rs, t.vt)
	t.colors = {size = size_of(gt.Render_Colors)}
	gt.render_state_get(t.rs, .Colors, &t.colors)
	t.cursor = {size = size_of(gt.Render_Cursor)}
	gt.render_state_get(t.rs, .Cursor, &t.cursor)
	cols, rows: u16
	gt.render_state_get(t.rs, .Cols, &cols)
	gt.render_state_get(t.rs, .Rows, &rows)
	if int(cols) != t.cols || int(cols) * (int(rows) + 1) != len(t.grid) { // a new size, or new colors
		delete(t.grid)
		for &l in t.lines do line_free(&l)
		delete(t.lines)
		t.cols, t.grid, t.lines = int(cols), make([]Cell, int(cols) * (int(rows) + 1)), make([]Line, int(rows) + 1)
		full := gt.Dirty.Full
		gt.render_state_set(t.rs, .Dirty, &full)
	}
	gt.render_state_get(t.rs, .Row_Iterator, &t.rows)
	y: u16
	for gt.render_state_row_iterator_next_dirty(t.rows, &y) {
		if y < rows do read_row(t, int(y))
	}
	gt.render_state_clean(t.rs)

	// Scrolled between rows: the row under the viewport shows at the bottom.
	// It is the last row of a second render state, made with the viewport a
	// row further down for a moment.
	if t.shift > 0 {
		v := gt.Scroll_Viewport{tag = .Delta}
		v.value.delta = 1
		gt.terminal_scroll_viewport(t.vt, v)
		gt.render_state_update(t.below, t.vt)
		v.value.delta = -1
		gt.terminal_scroll_viewport(t.vt, v)
		gt.render_state_get(t.below, .Row_Iterator, &t.rows)
		for _ in 0..<rows do gt.render_state_row_iterator_next(t.rows)
		read_row(t, int(rows))
		gt.render_state_clean(t.below)
	}
}

// Reads the row the iterator is on into row y of the copy.
read_row :: proc(t: ^Term, y: int) {
	gt.render_state_row_get(t.rows, .Cells, &t.cells)
	row := t.grid[y * t.cols:][:t.cols]
	defer line_make(&t.lines[y], row)
	rsel := gt.Row_Selection{size = size_of(gt.Row_Selection)}
	t.lines[y].sel = nil
	if gt.render_state_row_get(t.rows, .Selection, &rsel) == .Success do t.lines[y].sel = [2]u16{rsel.start_x, rsel.end_x}
	for &c in row {
		c = {}
		if !gt.render_state_row_cells_next(t.cells) do continue
		if gt.render_state_row_cells_get(t.cells, .Bg_Color, &c.bg) == .Success do c.flags += {.Bg}
		if gt.render_state_row_cells_get(t.cells, .Fg_Color, &c.fg) != .Success do c.fg = t.colors.foreground
		style: gt.Style
		styled: bool
		gt.render_state_row_cells_get(t.cells, .Has_Styling, &styled)
		if styled do gt.render_state_row_cells_get(t.cells, .Style, &style)
		if .Inverse in style.flags {
			c.fg, c.bg = c.bg if .Bg in c.flags else t.colors.background, c.fg
			c.flags += {.Bg}
		}
		if .Bold in style.flags do c.flags += {.Bold}
		if .Faint in style.flags do c.flags += {.Faint}
		if gt.underline(style) != 0 do c.flags += {.Underline}
		if .Invisible in style.flags do continue
		buf: [32]u8
		text := gt.Buffer{ptr = &buf[0], cap = len(buf)}
		gt.render_state_row_cells_get(t.cells, .Graphemes_Utf8, &text)
		n := int(text.len)
		if n > len(c.text) do _, n = utf8.decode_rune(buf[:n]) // too long a cluster: its first character
		copy(c.text[:], buf[:n])
		c.n = u8(n)
	}
}

line_make :: proc(l: ^Line, row: []Cell) {
	clear(&l.bgs); clear(&l.runs); clear(&l.text)
	for x := 0; x < len(row); {
		c := row[x]
		e := x + 1
		if .Bg in c.flags {
			for e < len(row) && (.Bg in row[e].flags) && row[e].bg == c.bg do e += 1
			append(&l.bgs, Span{x = u16(x), n = u16(e - x), color = c.bg})
		}
		x = e
	}
	LOOKS :: Cell_Flags{.Bold, .Faint, .Underline}
	for x := 0; x < len(row); {
		c := row[x]
		run := Span{x = u16(x), n = 1, at = u16(len(l.text)), color = c.fg, flags = c.flags & LOOKS, ascii = c.n == 0 || c.text[0] < 0x80}
		if run.ascii {
			for x + int(run.n) < len(row) {
				d := row[x + int(run.n)]
				if !(d.n == 0 || d.text[0] < 0x80) || d.flags & LOOKS != run.flags || d.fg != run.color && (d.n > 0 && d.text[0] != ' ' || .Underline in d.flags) do break // a blank takes any color
				run.n += 1
			}
			for i in 0..<int(run.n) {
				d := &row[x + i]
				append(&l.text, d.text[0] if d.n > 0 else ' ')
			}
			for len(l.text) > int(run.at) && l.text[len(l.text) - 1] == ' ' do pop(&l.text) // trailing blanks draw nothing
		} else {
			append(&l.text, ..c.text[:c.n])
		}
		run.len = u16(len(l.text)) - run.at
		if run.len > 0 || .Underline in run.flags do append(&l.runs, run)
		x += int(run.n)
	}
}

line_free :: proc(l: ^Line) { delete(l.bgs); delete(l.runs); delete(l.text) }

// Draws the screen into body, the bottom of a window with corners of radius,
// scaled by z.
term_draw :: proc(t: ^Term, body: ui.Rect, z, radius: f32, focused: bool) {
	settle(t)
	term_sync(t)
	term_find_update(t)
	th := &ui.ctx.theme
	colors, cursor := &t.colors, &t.cursor
	ui.draw_box(body, color(colors.background), {0, 0, radius, radius})
	if t.cols == 0 do return

	cw, lh := char_w * z, line_h * z
	sel_color := ui.alpha(th.accent, 0.35) // under the text, so it keeps its colors
	o := [2]f32{body.x + PAD * z, body.y + (PAD - t.shift * line_h) * z}
	// A screen of the old size, while the program has not answered a resize:
	// against the bottom if the cursor is in its lower half, as Claude Code's
	// prompt is, so that stays put.
	if old := len(t.lines) - 1; old != int(t.size.y) && int(cursor.viewport_y) >= old / 2 {
		o.y += f32(int(t.size.y) - old) * lh
	}
	lines := t.lines[:len(t.lines) - (0 if t.shift > 0 else 1)] // the row under the viewport only when it shows
	// Between rows, the rows slide under the edges of the grid, not into the
	// padding around it: there a row would show before it is drawn.
	between := t.shift > 0
	if between do ui.push_clip({body.x, body.y + PAD * z, body.w, f32(len(t.lines) - 1) * lh})
	defer if between do ui.pop_clip()
	regular := scaled({size = mono.size, font = .Mono}, z)
	regular.cell = cw
	bold := regular
	bold.weight = .Bold
	clip := ui.clip_rect()
	for &l, y in lines {
		ry := o.y + f32(y) * lh
		if ry > clip.y + clip.h || ry + lh < clip.y do continue
		// Backgrounds on the edge of the grid fill the padding next to them too.
		for b in l.bgs {
			r := ui.Rect{o.x + f32(b.x) * cw, ry, f32(b.n) * cw, lh}
			corners: [4]f32
			if b.x == 0 do r.x, r.w, corners[3] = body.x, r.w + r.x - body.x, radius
			if y == 0 do r.y, r.h = body.y, r.h + ry - body.y
			if int(b.x + b.n) == t.cols do r.w, corners[2] = body.x + body.w - r.x, radius
			if y == len(lines) - 1 do r.h = body.y + body.h - r.y
			else do corners[2], corners[3] = 0, 0
			ui.draw_box(r, color(b.color), corners)
		}
		if s, ok := l.sel.?; ok do ui.draw_rect({o.x + f32(s[0]) * cw, ry, f32(s[1] - s[0] + 1) * cw, lh}, sel_color)
		for h in t.find.hits do if int(h.y) == y { // under the text too, and the chosen one on top of its own
			ui.draw_rect({o.x + f32(h.x0) * cw, ry, f32(h.x1 - h.x0 + 1) * cw, lh}, ui.alpha(th.warning, 0.55 if h.chosen else 0.28))
		}
		for r in l.runs {
			cx := o.x + f32(r.x) * cw
			fc := ui.alpha(color(r.color), 0.6) if .Faint in r.flags else color(r.color)
			st := bold if .Bold in r.flags else regular
			s := string(l.text[r.at:][:r.len])
			if .Underline in r.flags do ui.draw_rect({cx, ry + lh - max(z, 1) - 1 * z, f32(r.n) * cw, max(z, 1)}, fc)
			if r.ascii do ui.draw_text_in({cx, ry, 0, lh}, s, st, fc)
			else if ch, _ := utf8.decode_rune_in_string(s); !draw_cell_shape(ch, {cx, ry, cw, lh}, fc) do ui.draw_text_in({cx, ry, 0, lh}, s, st, fc)
		}
	}

	// The cursor, over its cell.
	x, y := int(cursor.viewport_x), int(cursor.viewport_y)
	if !cursor.visible || !cursor.viewport_has_value || y >= len(t.lines) - 1 || x >= t.cols do return
	c := t.grid[y * t.cols + x]
	r := ui.Rect{o.x + f32(x) * cw, o.y + f32(y) * lh, cw, lh}
	cc := color(colors.cursor) if colors.cursor_has_value else th.accent
	switch {
	case !focused:                             ui.draw_box(r, {}, 0, 1, cc)
	case cursor.visual_style == .Bar:          ui.draw_rect({r.x, r.y, max(2 * z, 1), r.h}, cc)
	case cursor.visual_style == .Underline:    ui.draw_rect({r.x, r.y + r.h - max(2 * z, 1), r.w, max(2 * z, 1)}, cc)
	case cursor.visual_style == .Block_Hollow: ui.draw_box(r, {}, 0, 1, cc)
	case: // a block, with the character cut out of it
		ui.draw_rect(r, cc)
		s := string(c.text[:c.n])
		fc := color(c.bg if .Bg in c.flags else colors.background)
		if ch, _ := utf8.decode_rune_in_string(s); c.n > 0 && !draw_cell_shape(ch, r, fc) {
			ui.draw_text_in({r.x, r.y, 0, lh}, s, bold if .Bold in c.flags else regular, fc)
		}
	}
}

color :: proc(c: gt.Rgb) -> ui.Color { return {c.r, c.g, c.b, 255} }

// The terminal's default colors follow the app's theme.
term_colors :: proc(t: ^Term) {
	th := &ui.ctx.theme
	t.dark, t.stale = th.dark, true
	t.cols = 0 // every cell's colors change: read them all again
	rgb :: proc(c: ui.Color) -> gt.Rgb { return {c.r, c.g, c.b} }
	fg, bg, cur := rgb(th.text), rgb(th.surface), rgb(th.accent)
	gt.terminal_set(t.vt, .Color_Foreground, &fg)
	gt.terminal_set(t.vt, .Color_Background, &bg)
	gt.terminal_set(t.vt, .Color_Cursor, &cur)
	palette: [256]gt.Rgb
	gt.terminal_get(t.vt, .Color_Palette_Default, &palette)
	ansi := ANSI_DARK if th.dark else ANSI_LIGHT
	for hex, i in ansi do palette[i] = {u8(hex >> 16), u8(hex >> 8), u8(hex)}
	gt.terminal_set(t.vt, .Color_Palette, &palette)
}

ANSI_DARK  :: [16]u32{0x3a3a40, 0xec5d5e, 0x3dc27e, 0xf0b03c, 0x4aa3ff, 0xe06cc0, 0x4cc4dc, 0xc8c8cf, 0x6e6f7a, 0xff7b7b, 0x5fdc98, 0xffc95c, 0x74b9ff, 0xf08ad6, 0x72d9ec, 0xededf0}
ANSI_LIGHT :: [16]u32{0x2b2b30, 0xc8373a, 0x1a9254, 0xa86f00, 0x2f6fdb, 0xa83c96, 0x11879e, 0x9a9aa2, 0x6e6f7a, 0xe5484d, 0x24a865, 0xc08400, 0x3b82f6, 0xc04fae, 0x1a9db5, 0xc8c8ce}

// ---------------------------------------------------------------------------
// The system: pty and dispatch

Winsize :: struct { row, col, xpixel, ypixel: u16 }
TIOCSWINSZ :: 0x80087467
PROC_PIDVNODEPATHINFO :: 9

foreign import system "system:System.framework"

@(default_calling_convention = "c")
foreign system {
	_dispatch_main_q:           u8
	_dispatch_source_type_read: u8

	forkpty :: proc(master: ^c.int, name: cstring, termp: rawptr, winp: ^Winsize) -> posix.pid_t ---
	execve  :: proc(path: cstring, argv, envp: [^]cstring) -> c.int ---
	chdir   :: proc(path: cstring) -> c.int ---
	fchdir  :: proc(fd: posix.FD) -> c.int ---
	_exit   :: proc(status: c.int) -> ! ---
	proc_pidinfo :: proc(pid, flavor: c.int, arg: u64, buffer: rawptr, size: c.int) -> c.int ---
}
