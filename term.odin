package panes

/*
A shell on a pty, and the libghostty terminal that reads what it writes.

The pty is read by a dispatch source on the main queue: when the shell
writes, its output is fed to the terminal on the main thread and a frame is
asked for. Nothing polls, so an idle terminal costs nothing.
*/

import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"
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
	scroll: f32,     // rows scrolled by the wheel and not yet applied
	dead:   bool,    // the shell exited
}

encoder:   gt.Key_Encoder
key_event: gt.Key_Event

term_open :: proc() -> ^Term {
	if encoder == nil {
		gt.key_encoder_new(nil, &encoder)
		gt.key_event_new(nil, &key_event)
		posix.signal(.SIGCHLD, auto_cast posix.SIG_IGN) // exited shells are reaped by the system
	}
	t := new(Term)
	t.size = {COLS, 40}
	gt.terminal_new(nil, &t.vt, t.size.x, t.size.y)
	gt.terminal_set(t.vt, .Userdata, t)
	gt.terminal_set(t.vt, .Write_Pty, rawptr(write_pty))
	gt.render_state_new(nil, &t.rs)
	gt.render_state_row_iterator_new(nil, &t.rows)
	gt.render_state_row_cells_new(nil, &t.cells)

	// Everything the child needs is made before the fork: after it, it only execs.
	shell := os.get_env("SHELL", context.temp_allocator)
	if shell == "" do shell = "/bin/zsh"
	argv := []cstring{strings.clone_to_cstring(strings.concatenate({"-", filepath.base(shell)}, context.temp_allocator), context.temp_allocator), nil} // "-": a login shell
	env, _ := os.environ(context.temp_allocator)
	envp: [dynamic]cstring
	envp.allocator = context.temp_allocator
	for kv in env do if !strings.has_prefix(kv, "TERM=") do append(&envp, strings.clone_to_cstring(kv, context.temp_allocator))
	append(&envp, "TERM=xterm-256color", "COLORTERM=truecolor", nil)
	path := strings.clone_to_cstring(shell, context.temp_allocator)
	home := strings.clone_to_cstring(os.get_env("HOME", context.temp_allocator), context.temp_allocator)

	ws := Winsize{t.size.y, t.size.x, 0, 0}
	fd: c.int
	t.pid = forkpty(&fd, nil, nil, &ws)
	if t.pid == 0 {
		chdir(home)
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
	gt.terminal_free(t.vt)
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
	t.size = size
	s := ui.ctx.scale
	gt.terminal_resize(t.vt, size.x, size.y, u32(char_w * s), u32(line_h * s))
	ws := Winsize{size.y, size.x, u16(f32(size.x) * char_w * s), u16(f32(size.y) * line_h * s)}
	darwin.syscall_ioctl(c.int(t.fd), TIOCSWINSZ, &ws)
}

term_title :: proc(t: ^Term) -> string {
	s: gt.String
	if gt.terminal_get(t.vt, .Title, &s) == .Success && s.len > 0 do return strings.clone(string(s.ptr[:s.len]), context.temp_allocator)
	return filepath.base(os.get_env("SHELL", context.temp_allocator))
}

// Scrolls by rows (positive: back into the scrollback). Full-screen programs
// such as less and vim have no scrollback, so they get arrow keys instead.
term_scroll :: proc(t: ^Term, rows: f32) {
	t.scroll += rows
	n := int(t.scroll)
	if n == 0 do return
	t.scroll -= f32(n)
	screen: gt.Screen
	gt.terminal_get(t.vt, .Active_Screen, &screen)
	if screen == .Alternate {
		for _ in 0..<abs(n) do term_key(t, .arrow_up if n > 0 else .arrow_down, {}, false)
		return
	}
	v := gt.Scroll_Viewport{tag = .Delta}
	v.value.delta = -n
	gt.terminal_scroll_viewport(t.vt, v)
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

term_text :: proc(t: ^Term, text: []u8) { term_send(t, text) }

term_paste :: proc(t: ^Term, text: string) {
	if len(text) == 0 do return
	bracketed := gt.Mode_Config{mode = gt.mode(2004)}
	gt.terminal_get(t.vt, .Mode, &bracketed)
	data := transmute([]u8)strings.clone(text, context.temp_allocator)
	out := make([]u8, len(data) + 16, context.temp_allocator)
	n: uint
	if gt.paste_encode(raw_data(data), len(data), bracketed.value, raw_data(out), len(out), &n) == .Success do term_send(t, out[:n])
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

// Draws the screen into body, the bottom of a window with corners of radius,
// scaled by z.
term_draw :: proc(t: ^Term, body: ui.Rect, z, radius: f32, focused: bool) {
	th := &ui.ctx.theme
	if d, ok := t.dark.?; !ok || d != th.dark do term_colors(t)
	gt.render_state_update(t.rs, t.vt)
	colors := gt.Render_Colors{size = size_of(gt.Render_Colors)}
	gt.render_state_get(t.rs, .Colors, &colors)
	ui.draw_box(body, color(colors.background), {0, 0, radius, radius})

	cw, lh := char_w * z, line_h * z
	o := [2]f32{body.x + PAD * z, body.y + PAD * z}
	regular := ui.Text_Style{size = MONO.size * z, font = .Mono, cell = cw}
	bold := regular
	bold.weight = .Bold

	cursor := gt.Render_Cursor{size = size_of(gt.Render_Cursor)}
	gt.render_state_get(t.rs, .Cursor, &cursor)
	cur := [2]f32{-1, -1} // its cell: it is drawn there, over the cell's background
	if cursor.visible && cursor.viewport_has_value do cur = {f32(cursor.viewport_x), f32(cursor.viewport_y)}
	cc := color(colors.cursor) if colors.cursor_has_value else th.accent

	// Text goes out in runs of single-width ASCII cells that look the same,
	// so a row is a handful of draws rather than a hundred.
	run: strings.Builder
	strings.builder_init(&run, context.temp_allocator)
	run_x: f32
	run_color: ui.Color
	run_style: ui.Text_Style
	y: f32
	flush :: proc(run: ^strings.Builder, x, y, lh: f32, st: ui.Text_Style, c: ui.Color) {
		if strings.builder_len(run^) > 0 do ui.draw_text_in({x, y, 0, lh}, strings.trim_right_space(strings.to_string(run^)), st, c)
		strings.builder_reset(run)
	}

	gt.render_state_get(t.rs, .Row_Iterator, &t.rows)
	for gt.render_state_row_iterator_next(t.rows) {
		gt.render_state_row_get(t.rows, .Cells, &t.cells)
		ry := o.y + y * lh
		x: f32
		for gt.render_state_row_cells_next(t.cells) {
			fg, bg: gt.Rgb
			has_bg := gt.render_state_row_cells_get(t.cells, .Bg_Color, &bg) == .Success
			if gt.render_state_row_cells_get(t.cells, .Fg_Color, &fg) != .Success do fg = colors.foreground
			style: gt.Style
			styled: bool
			gt.render_state_row_cells_get(t.cells, .Has_Styling, &styled)
			if styled do gt.render_state_row_cells_get(t.cells, .Style, &style)
			if .Inverse in style.flags {
				fg, bg = bg if has_bg else colors.background, fg
				has_bg = true
			}
			buf: [32]u8
			text := gt.Buffer{ptr = &buf[0], cap = len(buf)}
			gt.render_state_row_cells_get(t.cells, .Graphemes_Utf8, &text)
			s := string(buf[:text.len])
			if .Invisible in style.flags do s = ""

			cx := o.x + x * cw
			if has_bg { // cells on the edge of the grid fill the padding next to them too
				r := ui.Rect{cx, ry, cw, lh}
				corners: [4]f32
				if x == 0 do r.x, r.w, corners[3] = body.x, r.w + cx - body.x, radius
				if y == 0 do r.y, r.h = body.y, r.h + ry - body.y
				if x == f32(t.size.x) - 1 do r.w, corners[2] = body.x + body.w - r.x, radius
				if y == f32(t.size.y) - 1 do r.h = body.y + body.h - r.y
				else do corners[2], corners[3] = 0, 0
				ui.draw_box(r, color(bg), corners)
			}
			fc := color(fg)
			if x == cur.x && y == cur.y {
				r := ui.Rect{cx, ry, cw, lh}
				switch {
				case !focused:                             ui.draw_box(r, {}, 0, 1, cc)
				case cursor.visual_style == .Bar:          ui.draw_rect({r.x, r.y, max(2 * z, 1), r.h}, cc)
				case cursor.visual_style == .Underline:    ui.draw_rect({r.x, r.y + r.h - max(2 * z, 1), r.w, max(2 * z, 1)}, cc)
				case cursor.visual_style == .Block_Hollow: ui.draw_box(r, {}, 0, 1, cc)
				case: // a block, with the character cut out of it
					ui.draw_rect(r, cc)
					fc = color(bg if has_bg else colors.background)
				}
			}
			if .Faint in style.flags do fc = ui.alpha(fc, 0.6)
			st := bold if .Bold in style.flags else regular
			if gt.underline(style) != 0 do ui.draw_rect({cx, ry + lh - max(z, 1) - 1 * z, cw, max(z, 1)}, fc)

			ascii := len(s) <= 1 && (len(s) == 0 || s[0] < 0x80)
			if !ascii || fc != run_color || st != run_style {
				flush(&run, run_x, ry, lh, run_style, run_color)
				run_x, run_color, run_style = cx, fc, st
			}
			if ascii {
				strings.write_byte(&run, s[0] if len(s) == 1 else ' ')
			} else {
				ui.draw_text_in({cx, ry, 0, lh}, s, st, fc)
				run_x = cx + cw
			}
			x += 1
		}
		flush(&run, run_x, ry, lh, run_style, run_color)
		run_x = o.x
		y += 1
	}
}

color :: proc(c: gt.Rgb) -> ui.Color { return {c.r, c.g, c.b, 255} }

// The terminal's default colors follow the app's theme.
term_colors :: proc(t: ^Term) {
	th := &ui.ctx.theme
	t.dark = th.dark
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

foreign import system "system:System.framework"

@(default_calling_convention = "c")
foreign system {
	_dispatch_main_q:           u8
	_dispatch_source_type_read: u8

	forkpty :: proc(master: ^c.int, name: cstring, termp: rawptr, winp: ^Winsize) -> posix.pid_t ---
	execve  :: proc(path: cstring, argv, envp: [^]cstring) -> c.int ---
	chdir   :: proc(path: cstring) -> c.int ---
	_exit   :: proc(status: c.int) -> ! ---
}
