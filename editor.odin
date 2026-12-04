package panes

/*
A text editor pane with vim's keys.

The text is UTF-8 in one array, without the newline that ends the file (it
is written back on save). lines holds where each line starts. replace is
the one way the text changes: it keeps lines up to date and records the
edit, so a command's edits are undone together.

Keys go through a small vim grammar: [count] command, or [count] operator
[count] target, where the operator is d c y < > and the target a motion, a
text object (iw, a", i( ...) or the operator again for whole lines (dd).
Visual mode (v, V) applies operators to the selection instead. The keys of
the last change are kept and typed again by `.`.

Yanks and deletes go to one register shared by every editor, and to the
system clipboard; p puts the clipboard, as whole lines if that is how the
register holds it.
*/

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import ui "../058-frost/frost"
import glass "../058-frost/glass/glass"

TAB_W :: 4 // a tab reaches to the next multiple of this many columns
SCROLLOFF :: 3 // lines kept between the cursor and the top or bottom

Mode :: enum u8 { Normal, Insert, Visual, Visual_Line, Command, Search }

Editor :: struct {
	path:     string, // the file; "" until it has one
	dir:      string, // where relative paths in :e and :w start
	text:     [dynamic]u8,
	lines:    [dynamic]int, // where each line starts in text
	indent:   string,       // one level of indentation in this file
	cur:      int,          // the cursor, at the start of a character
	want:     int,          // the column j and k aim for; max(int) after $
	anchor:   int,          // the other end of a visual selection
	mode:     Mode,
	keys:     [dynamic]rune, // the command typed so far
	cmd:      [dynamic]u8,   // what was typed after : / or ?
	back:     bool,          // the search being typed goes backwards (?)
	message:  string,        // in the status line until the next key
	error:    bool,
	saved:    int,           // the change the file on disk has
	quit:     bool,          // :q asked to close the window

	// Undo: every command is one change; one that enters insert mode goes
	// on until Escape.
	undo, redo: [dynamic]Change,
	open:     bool, // edits go into the last change
	next_id:  int,

	search:   string,
	find:     [2]rune, // the last f F t T and its character, for ; and ,
	dot:      [dynamic]rune, // the keys of the last change
	rec:      [dynamic]rune, // the keys of the change being made
	recording, replaying: bool,

	// The view
	size:     [2]int, // columns and rows of text on screen
	top:      f32,    // the first line on screen; between lines while it moves
	top_to:   f32,
	left:     int,    // the first column on screen
	held:     bool,   // the button went down on the text and is held
}

Change :: struct { edits: [dynamic]Edit, cur, id: int }
Edit   :: struct { at: int, old, new: string }

// What every editor yanks to and puts from, also put on the clipboard.
// Per thread for the tests, which run side by side.
@(thread_local) register: struct { text: string, lines: bool }

// Keys that type no text, as runes.
ESC   :: rune(27)
ENTER :: rune('\r')
BS    :: rune(8)
DEL   :: rune(127)
LEFT  :: rune(0xF700)
RIGHT :: rune(0xF701)
UP    :: rune(0xF702)
DOWN  :: rune(0xF703)
HOME  :: rune(0xF704)
END   :: rune(0xF705)
PG_UP :: rune(0xF706)
PG_DN :: rune(0xF707)

ctrl :: proc(c: rune) -> rune { return c - 'a' + 1 }

// Opens path in a new editor; an empty one without a path. dir is where
// relative paths start.
editor_open :: proc(dir: string, path := "") -> ^Editor {
	e := new(Editor)
	e.dir = strings.clone(dir if dir != "" else os.get_env("HOME", context.temp_allocator))
	append(&e.lines, 0)
	e.indent = "\t"
	if path != "" do load(e, path)
	return e
}

editor_free :: proc(e: ^Editor) {
	clear_changes(&e.undo)
	clear_changes(&e.redo)
	delete(e.undo); delete(e.redo)
	delete(e.text); delete(e.lines); delete(e.keys); delete(e.cmd)
	delete(e.dot); delete(e.rec)
	delete(e.path); delete(e.dir); delete(e.message); delete(e.search)
	free(e)
}

clear_changes :: proc(cs: ^[dynamic]Change) {
	for &c in cs {
		for ed in c.edits { delete(ed.old); delete(ed.new) }
		delete(c.edits)
	}
	clear(cs)
}

editor_title :: proc(e: ^Editor) -> string {
	name := filepath.base(e.path) if e.path != "" else "[No Name]"
	return fmt.tprintf("%s ●", name) if modified(e) else name
}

modified :: proc(e: ^Editor) -> bool { return change_id(e) != e.saved }

change_id :: proc(e: ^Editor) -> int { return e.undo[len(e.undo) - 1].id if len(e.undo) > 0 else 0 }

// ---------------------------------------------------------------------------
// Files

full_path :: proc(e: ^Editor, p: string) -> string {
	p := p
	if strings.has_prefix(p, "~/") do p, _ = filepath.join({os.get_env("HOME", context.temp_allocator), p[2:]}, context.temp_allocator)
	if !filepath.is_abs(p) do p, _ = filepath.join({e.dir, p}, context.temp_allocator)
	return p
}

// Replaces the text with the file at path; a path that is not there yet is a new file.
load :: proc(e: ^Editor, path: string) {
	p := full_path(e, path)
	data, err := os.read_entire_file(p, context.allocator)
	defer delete(data)
	if err != nil && os.exists(p) {
		say(e, true, "Can't read %s: %v", path, err)
		return
	}
	// A NUL near the start: not text, and editing it would break it.
	if slice.contains(data[:min(len(data), 8000)], 0) {
		say(e, true, "Not a text file: %s", path)
		return
	}
	clear_changes(&e.undo)
	clear_changes(&e.redo)
	clear(&e.text)
	clear(&e.lines)
	append(&e.lines, 0)
	text := string(data)
	if strings.has_suffix(text, "\n") do text = text[:len(text) - 1]
	splice(e, 0, 0, text)
	delete(e.path)
	e.path = strings.clone(p)
	delete(e.dir)
	e.dir = strings.clone(filepath.dir(p))
	e.cur, e.want, e.top, e.top_to, e.left, e.saved = 0, 0, 0, 0, 0, 0
	e.mode = .Normal
	clear(&e.keys)
	e.indent = detect_indent(e)
	if err != nil do say(e, false, "\"%s\" [New]", path)
	else do say(e, false, "\"%s\" %dL, %dB", path, len(e.lines), len(data))
}

save :: proc(e: ^Editor, path: string) -> bool {
	if path != "" {
		delete(e.path)
		e.path = strings.clone(full_path(e, path))
	}
	if e.path == "" {
		say(e, true, "No file name")
		return false
	}
	out := make([]u8, len(e.text) + 1, context.temp_allocator)
	copy(out, e.text[:])
	out[len(e.text)] = '\n'
	if err := os.write_entire_file(e.path, out); err != nil {
		say(e, true, "Can't write %s: %v", e.path, err)
		return false
	}
	e.saved = change_id(e)
	say(e, false, "\"%s\" %dL, %dB written", filepath.base(e.path), len(e.lines), len(out))
	return true
}

// A tab if a line starts with one, else the fewest spaces (more than one) a line starts with.
detect_indent :: proc(e: ^Editor) -> string {
	least := 9
	for l in 0..<len(e.lines) {
		s := line_text(e, l)
		n := 0
		for n < len(s) && s[n] == ' ' do n += 1
		if len(s) > 0 && s[0] == '\t' do return "\t"
		if n > 1 && n < len(s) do least = min(least, n)
	}
	SPACES := "        "
	return "\t" if least == 9 else SPACES[:least]
}

say :: proc(e: ^Editor, error: bool, format: string, args: ..any) {
	delete(e.message)
	e.message, e.error = fmt.aprintf(format, ..args), error
}

// ---------------------------------------------------------------------------
// The text

// Replaces text[from:to] with s and records it for undo.
replace :: proc(e: ^Editor, from, to: int, s: string) {
	if from == to && len(s) == 0 do return
	if !e.open || len(e.undo) == 0 {
		e.next_id += 1
		append(&e.undo, Change{cur = e.cur, id = e.next_id})
		clear_changes(&e.redo)
		e.open = true
	}
	ch := &e.undo[len(e.undo) - 1]
	append(&ch.edits, Edit{from, strings.clone(string(e.text[from:to])), strings.clone(s)})
	splice(e, from, to, s)
}

// Replaces text[from:to] with s and moves the line starts to match.
splice :: proc(e: ^Editor, from, to: int, s: string) {
	n := len(e.text)
	delta := len(s) - (to - from)
	if delta > 0 do resize(&e.text, n + delta)
	copy(e.text[from + len(s):], e.text[to:n])
	if delta < 0 do resize(&e.text, n + delta)
	copy(e.text[from:], s)
	// Lines that started after a newline in from..to are gone, the newlines
	// in s start new ones, and the lines after move with the text.
	a, b := line_of(e, from) + 1, line_of(e, to) + 1
	remove_range(&e.lines, a, b)
	for &l in e.lines[a:] do l += delta
	starts: [dynamic]int
	starts.allocator = context.temp_allocator
	for c, i in s do if c == '\n' do append(&starts, from + i + 1)
	inject_at(&e.lines, a, ..starts[:])
}

undo :: proc(e: ^Editor) {
	if len(e.undo) == 0 {
		say(e, false, "Already at oldest change")
		return
	}
	ch := pop(&e.undo)
	#reverse for ed in ch.edits do splice(e, ed.at, ed.at + len(ed.new), ed.old)
	e.cur = ch.cur
	append(&e.redo, ch)
}

redo :: proc(e: ^Editor) {
	if len(e.redo) == 0 {
		say(e, false, "Already at newest change")
		return
	}
	ch := pop(&e.redo)
	for ed in ch.edits do splice(e, ed.at, ed.at + len(ed.old), ed.new)
	e.cur = ch.edits[0].at
	append(&e.undo, ch)
}

// The line at byte p.
line_of :: proc(e: ^Editor, p: int) -> int {
	lo, hi := 0, len(e.lines) - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if e.lines[mid] <= p do lo = mid
		else do hi = mid - 1
	}
	return lo
}

line_start :: proc(e: ^Editor, l: int) -> int { return e.lines[l] }
line_end   :: proc(e: ^Editor, l: int) -> int { return e.lines[l + 1] - 1 if l + 1 < len(e.lines) else len(e.text) } // its newline
line_text  :: proc(e: ^Editor, l: int) -> string { return string(e.text[line_start(e, l):line_end(e, l)]) }
last_line  :: proc(e: ^Editor) -> int { return len(e.lines) - 1 }

rune_at :: proc(e: ^Editor, p: int) -> rune {
	if p >= len(e.text) do return '\n'
	if e.text[p] < 0x80 do return rune(e.text[p])
	r, _ := utf8.decode_rune(e.text[p:])
	return r
}

next :: proc(e: ^Editor, p: int) -> int {
	if p >= len(e.text) do return len(e.text)
	p := p + 1
	for p < len(e.text) && e.text[p] & 0xC0 == 0x80 do p += 1
	return p
}

prev :: proc(e: ^Editor, p: int) -> int {
	p := max(p - 1, 0)
	for p > 0 && e.text[p] & 0xC0 == 0x80 do p -= 1
	return p
}

// The screen column of byte p in its line, with tabs expanded.
col_of :: proc(e: ^Editor, p: int) -> int {
	col := 0
	for i := line_start(e, line_of(e, p)); i < p; i = next(e, i) {
		col = (col / TAB_W + 1) * TAB_W if e.text[i] == '\t' else col + 1
	}
	return col
}

// The character of line l under column col; its last character (or its
// newline, if past is set) if the line is shorter.
at_col :: proc(e: ^Editor, l, col: int, past := false) -> int {
	p, c, end := line_start(e, l), 0, line_end(e, l)
	for p < end {
		w := (c / TAB_W + 1) * TAB_W - c if e.text[p] == '\t' else 1
		if c + w > col do return p
		c += w
		q := next(e, p)
		if q >= end && !past do return p
		p = q
	}
	return p
}

first_nonblank :: proc(e: ^Editor, l: int) -> int {
	p, end := line_start(e, l), line_end(e, l)
	for p < end && (e.text[p] == ' ' || e.text[p] == '\t') do p += 1
	return p
}

Class :: enum u8 { Blank, Word, Punct }

class :: proc(r: rune, big: bool) -> Class {
	switch {
	case r == ' ' || r == '\t' || r == '\n': return .Blank
	case big || r == '_' || unicode.is_letter(r) || unicode.is_digit(r): return .Word
	}
	return .Punct
}

// In normal mode the cursor sits on a character, not after the last one.
settle_cursor :: proc(e: ^Editor) {
	e.cur = clamp(e.cur, 0, len(e.text))
	if e.mode == .Insert do return
	l := line_of(e, e.cur)
	if e.cur == line_end(e, l) && e.cur > line_start(e, l) do e.cur = prev(e, e.cur)
}

// ---------------------------------------------------------------------------
// Keys

// Handles this frame's key presses, in order: everything but Command
// shortcuts, which are the app's.
editor_keys :: proc(e: ^Editor) {
	for &ev in ui.ctx.keys {
		if .Super in ev.modifiers || ev.key == .f12 do continue
		if r := key_rune(ev); r != 0 {
			ui.consume(&ev)
			editor_key(e, r)
		}
	}
}

key_rune :: proc(ev: glass.Event) -> rune {
	if .Control in ev.modifiers {
		#partial switch ev.key {
		case .A..=.Z:        return rune(1 + int(ev.key) - int(glass.Key.A))
		case .left_bracket:  return ESC
		}
	}
	#partial switch ev.key {
	case .escape:      return ESC
	case .enter:       return ENTER
	case .tab:         return '\t'
	case .backspace:   return BS
	case .delete:      return DEL
	case .arrow_left:  return LEFT
	case .arrow_right: return RIGHT
	case .arrow_up:    return UP
	case .arrow_down:  return DOWN
	case .home:        return HOME
	case .end:         return END
	case .page_up:     return PG_UP
	case .page_down:   return PG_DN
	}
	return ev.char if ev.char >= ' ' && ev.char != DEL else 0
}

editor_key :: proc(e: ^Editor, r: rune) {
	if len(e.message) > 0 {
		delete(e.message)
		e.message = ""
	}
	switch e.mode {
	case .Insert:                        insert_key(e, r)
	case .Command, .Search:              line_key(e, r)
	case .Normal, .Visual, .Visual_Line: normal_key(e, r)
	}
	e.cur = clamp(e.cur, 0, len(e.text))
	reveal_cursor(e)
}

Parsed :: struct {
	count:   int,  // 1 if none was typed
	counted: bool, // one was typed
	op:      rune, // d c y < >, or 0
	prefix:  rune, // g z Z, or i a for a text object
	key:     rune,
	arg:     rune, // the character after f F t T r
}

Parse :: enum u8 { More, Bad, Done }

// Reads one command from keys: whether it is complete, can't be, or needs more.
parse :: proc(keys: []rune, visual: bool) -> (p: Parsed, state: Parse) {
	i := 0
	number :: proc(keys: []rune, i: ^int) -> int {
		n := 0
		for i^ < len(keys) && (keys[i^] >= '1' && keys[i^] <= '9' || n > 0 && keys[i^] == '0') {
			n = n * 10 + int(keys[i^] - '0')
			i^ += 1
		}
		return n
	}
	more :: proc(keys: []rune, i: int) -> bool { return i >= len(keys) }
	c1 := number(keys, &i)
	if more(keys, i) do return p, .More
	if !visual && strings.contains_rune("dcy<>", keys[i]) {
		p.op = keys[i]
		i += 1
	}
	c2 := number(keys, &i) if p.op != 0 else 0
	p.count, p.counted = max(c1, 1) * max(c2, 1), c1 > 0 || c2 > 0
	if more(keys, i) do return p, .More
	k := keys[i]
	i += 1
	switch {
	case p.op != 0 && k == p.op:                    p.key = k
	case (p.op != 0 || visual) && (k == 'i' || k == 'a'): p.prefix = k
	case k == 'g' || k == 'z' || k == 'Z':          p.prefix = k
	case:                                           p.key = k
	}
	if p.prefix != 0 {
		if more(keys, i) do return p, .More
		p.key = keys[i]
		i += 1
	}
	if p.prefix == 0 && strings.contains_rune("fFtTr", p.key) {
		if more(keys, i) do return p, .More
		p.arg = keys[i]
	}
	if p.key == ESC || p.arg == ESC do return p, .Bad
	return p, .Done
}

normal_key :: proc(e: ^Editor, r: rune) {
	visual := e.mode == .Visual || e.mode == .Visual_Line
	if (r == ESC || r == ctrl('c')) && len(e.keys) == 0 {
		if visual do e.mode = .Normal
		settle_cursor(e)
		return
	}
	append(&e.keys, r)
	p, state := parse(e.keys[:], visual)
	if state == .More do return
	typed := slice.clone(e.keys[:], context.temp_allocator)
	clear(&e.keys)
	if state == .Bad do return
	change, keep_want := run(e, p, visual)
	if change && !e.replaying && !visual {
		clear(&e.rec)
		append(&e.rec, ..typed)
		e.recording = e.mode == .Insert
		if !e.recording do finish_dot(e)
	}
	if e.mode != .Insert do e.open = false
	settle_cursor(e)
	if !keep_want do e.want = col_of(e, e.cur)
}

finish_dot :: proc(e: ^Editor) {
	clear(&e.dot)
	append(&e.dot, ..e.rec[:])
	e.recording = false
}

// Runs a command. change: it changed the text in a way . can repeat.
// keep_want: it set the column j and k aim for itself.
run :: proc(e: ^Editor, p: Parsed, visual: bool) -> (change, keep_want: bool) {
	if p.op != 0 {
		if p.key == p.op { // dd yy cc >> <<: count lines from this one
			l := line_of(e, e.cur)
			operate(e, p.op, line_start(e, l), line_start(e, min(l + p.count - 1, last_line(e))), .Lines)
		} else {
			from, to, kind, ok := target(e, p, true)
			if !ok do return
			operate(e, p.op, from, to, kind)
		}
		return p.op != 'y', false
	}
	if visual && p.prefix != 'i' && p.prefix != 'a' {
		if done, ch := visual_command(e, p); done do return ch, false
	}
	if p.prefix == 'i' || p.prefix == 'a' { // a text object makes the selection
		if from, to, ok := text_object(e, p.key, p.prefix == 'i', p.count); ok {
			e.anchor, e.cur = from, prev(e, to)
		}
		return
	}
	if to, kind, ok := motion(e, p, false); ok {
		e.cur = to
		switch {
		case kind != .Lines:
			e.want = max(int) if p.key == '$' || p.key == END else col_of(e, to)
		case p.prefix == 0 && strings.contains_rune("jk", p.key) || p.key == UP || p.key == DOWN || p.key == ctrl('n') || p.key == ctrl('p'):
			// j and k keep the column they aim for
		case:
			e.cur = first_nonblank(e, line_of(e, to))
			e.want = col_of(e, e.cur)
		}
		return false, true
	}
	return command(e, p)
}

Reach :: enum u8 { Exclusive, Inclusive, Lines } // what a motion covers

// Where a motion takes the cursor. for_op: it is the target of an operator,
// which changes what w does at the end of a line.
motion :: proc(e: ^Editor, p: Parsed, for_op: bool) -> (to: int, kind: Reach, ok: bool) {
	n := p.count
	c := e.cur
	l := line_of(e, c)
	ok = true
	if p.prefix == 'g' {
		switch p.key {
		case 'g': return line_start(e, clamp(n - 1 if p.counted else 0, 0, last_line(e))), .Lines, true
		case 'e', 'E':
			for _ in 0..<n do c = word_end_back(e, c, p.key == 'E')
			return c, .Inclusive, true
		case '_':
			end := line_end(e, min(l + n - 1, last_line(e)))
			for end > line_start(e, line_of(e, end)) && (rune_at(e, prev(e, end)) == ' ' || rune_at(e, prev(e, end)) == '\t') do end = prev(e, end)
			return max(prev(e, end), line_start(e, line_of(e, end))), .Inclusive, true
		}
		return 0, .Exclusive, false
	}
	if p.prefix != 0 do return 0, .Exclusive, false
	switch p.key {
	case 'h', LEFT, BS:
		for _ in 0..<n do if c > line_start(e, l) do c = prev(e, c)
		return c, .Exclusive, true
	case 'l', RIGHT, ' ':
		for _ in 0..<n {
			q := next(e, c)
			if q >= line_end(e, l) && !(for_op && c < line_end(e, l)) do break
			c = q
		}
		return c, .Exclusive, true
	case 'j', DOWN, ctrl('n'):
		if l == last_line(e) do return c, .Lines, false
		return at_col(e, min(l + n, last_line(e)), e.want), .Lines, true
	case 'k', UP, ctrl('p'):
		if l == 0 do return c, .Lines, false
		return at_col(e, max(l - n, 0), e.want), .Lines, true
	case ENTER, '+':
		if l == last_line(e) do return c, .Lines, false
		return line_start(e, min(l + n, last_line(e))), .Lines, true
	case '-':
		if l == 0 do return c, .Lines, false
		return line_start(e, max(l - n, 0)), .Lines, true
	case 'G':
		return line_start(e, clamp(n - 1 if p.counted else last_line(e), 0, last_line(e))), .Lines, true
	case 'H': return line_start(e, clamp(int(e.top_to) + max(n - 1, SCROLLOFF), 0, last_line(e))), .Lines, true
	case 'L': return line_start(e, clamp(int(e.top_to) + e.size.y - 1 - max(n - 1, SCROLLOFF), 0, last_line(e))), .Lines, true
	case 'M': return line_start(e, clamp(int(e.top_to) + e.size.y / 2, 0, last_line(e))), .Lines, true
	case '0', HOME: return line_start(e, l), .Exclusive, true
	case '^':       return first_nonblank(e, l), .Exclusive, true
	case '$', END:
		end := line_end(e, min(l + n - 1, last_line(e)))
		if for_op do return end, .Exclusive, true
		return max(prev(e, end), line_start(e, line_of(e, end))) if end > line_start(e, line_of(e, end)) else end, .Inclusive, true
	case 'w', 'W':
		for i in 0..<n {
			q := next_word(e, c, p.key == 'W')
			// The last word of a line, as an operator's target, ends at the
			// end of the line: dw does not join lines.
			if for_op && i == n - 1 && line_of(e, q) != line_of(e, c) && c < line_end(e, line_of(e, c)) {
				q = line_end(e, line_of(e, c))
			}
			c = q
		}
		return c, .Exclusive, true
	case 'b', 'B':
		for _ in 0..<n do c = word_start(e, c, p.key == 'B')
		return c, .Exclusive, true
	case 'e', 'E':
		for _ in 0..<n do c = word_end(e, c, p.key == 'E')
		return c, .Inclusive, true
	case 'f', 'F', 't', 'T':
		e.find = {p.key, p.arg}
		return find_char(e, c, p.key, p.arg, n)
	case ';', ',':
		if e.find[0] == 0 do return c, .Exclusive, false
		k := e.find[0]
		if p.key == ',' { // the other way
			switch k {
			case 'f': k = 'F'
			case 'F': k = 'f'
			case 't': k = 'T'
			case 'T': k = 't'
			}
		}
		return find_char(e, c, k, e.find[1], n, true)
	case '}':
		for _ in 0..<n do c = paragraph(e, c, 1)
		return c, .Exclusive, true
	case '{':
		for _ in 0..<n do c = paragraph(e, c, -1)
		return c, .Exclusive, true
	case '%':
		if m, found := match_bracket(e, c); found do return m, .Inclusive, true
		return c, .Exclusive, false
	case 'n', 'N':
		if m, found := find_text(e, c, e.search, (p.key == 'N') != e.back, n); found do return m, .Exclusive, true
		say(e, true, "Pattern not found: %s", e.search)
		return c, .Exclusive, false
	}
	return c, .Exclusive, false
}

// The range an operator works on, from p's motion or text object.
target :: proc(e: ^Editor, p: Parsed, for_op: bool) -> (from, to: int, kind: Reach, ok: bool) {
	if p.prefix == 'i' || p.prefix == 'a' {
		from, to, ok = text_object(e, p.key, p.prefix == 'i', p.count)
		return from, to, .Exclusive, ok
	}
	key := p.key
	q := p
	// cw on a word changes to its end, like ce, not up to the next word.
	if p.op == 'c' && (key == 'w' || key == 'W') && class(rune_at(e, e.cur), false) != .Blank {
		q.key = 'e' if key == 'w' else 'E'
		// ...unless it is the last character of the word: then just that.
		if c := class(rune_at(e, e.cur), key == 'W'); class(rune_at(e, next(e, e.cur)), key == 'W') != c && q.count == 1 {
			return e.cur, next(e, e.cur), .Exclusive, true
		}
	}
	m: int
	m, kind, ok = motion(e, q, for_op)
	if !ok do return
	from, to = min(e.cur, m), max(e.cur, m)
	if kind == .Inclusive do to = next(e, to)
	if kind == .Lines do from, to = line_start(e, line_of(e, from)), line_start(e, line_of(e, to))
	return from, to, kind, true
}

// Applies an operator to from..to (exclusive), or for .Lines to the lines
// that start at from and at to, both included.
operate :: proc(e: ^Editor, op: rune, from, to: int, kind: Reach) {
	if kind == .Lines {
		a, b := line_of(e, from), line_of(e, to)
		start, end := line_start(e, a), line_end(e, b)
		text := string(e.text[start:end])
		switch op {
		case 'y':
			yank(text, true)
			e.cur = min(e.cur, start)
			if b > a do say(e, false, "%d lines yanked", b - a + 1)
		case 'd':
			yank(text, true)
			switch { // take a newline with the lines
			case end < len(e.text): replace(e, start, end + 1, "")
			case start > 0:         replace(e, start - 1, end, "")
			case:                   replace(e, start, end, "")
			}
			e.cur = first_nonblank(e, min(a, last_line(e)))
		case 'c':
			yank(text, true)
			ind := string(e.text[start:first_nonblank(e, a)])
			ind = strings.clone(ind, context.temp_allocator)
			replace(e, start, end, ind)
			e.cur = start + len(ind)
			e.mode = .Insert
		case '>', '<':
			for l in a..=b do shift_line(e, l, op == '>')
			e.cur = first_nonblank(e, a)
		}
		return
	}
	text := strings.clone(string(e.text[from:to]), context.temp_allocator)
	switch op {
	case 'y':
		yank(text, false)
		e.cur = from
	case 'd':
		yank(text, false)
		replace(e, from, to, "")
		e.cur = from
	case 'c':
		yank(text, false)
		replace(e, from, to, "")
		e.cur = from
		e.mode = .Insert
	case '>', '<':
		for l in line_of(e, from)..=line_of(e, max(from, to - 1)) do shift_line(e, l, op == '>')
		e.cur = first_nonblank(e, line_of(e, from))
	case '~', 'u', 'U':
		b := strings.builder_make(context.temp_allocator)
		for r in text {
			switch op {
			case 'u': strings.write_rune(&b, unicode.to_lower(r))
			case 'U': strings.write_rune(&b, unicode.to_upper(r))
			case:     strings.write_rune(&b, unicode.to_lower(r) if unicode.is_upper(r) else unicode.to_upper(r))
			}
		}
		replace(e, from, to, strings.to_string(b))
		e.cur = from
	}
}

shift_line :: proc(e: ^Editor, l: int, right: bool) {
	s := line_start(e, l)
	if right {
		if line_end(e, l) > s do replace(e, s, s, e.indent)
		return
	}
	n := 0
	if s < len(e.text) && e.text[s] == '\t' {
		n = 1
	} else {
		for n < len(e.indent) && s + n < line_end(e, l) && e.text[s + n] == ' ' do n += 1
	}
	replace(e, s, s + n, "")
}

yank :: proc(text: string, lines: bool) {
	delete(register.text)
	register.text, register.lines = strings.clone(text), lines
	if ui.ctx.window != nil do glass.clipboard_set(strings.concatenate({text, "\n"}, context.temp_allocator) if lines else text)
}

// What p puts: the clipboard, as whole lines if the register holds it so or
// it ends with a newline.
put_text :: proc() -> (text: string, lines: bool) {
	text, lines = register.text, register.lines
	if ui.ctx.window == nil do return
	clip := glass.clipboard_get(context.temp_allocator)
	if clip == "" || clip == text || lines && clip == strings.concatenate({text, "\n"}, context.temp_allocator) do return
	if strings.has_suffix(clip, "\n") do return clip[:len(clip) - 1], true
	return clip, false
}

// Puts text after the cursor (before, with P), count times.
put :: proc(e: ^Editor, after: bool, count: int) {
	text, lines := put_text()
	if text == "" && !lines do return
	all := strings.repeat(text, count, context.temp_allocator)
	if lines {
		all = strings.repeat(strings.concatenate({text, "\n"}, context.temp_allocator), count, context.temp_allocator)
		l := line_of(e, e.cur)
		if after {
			if l == last_line(e) {
				replace(e, len(e.text), len(e.text), strings.concatenate({"\n", all[:len(all) - 1]}, context.temp_allocator))
			} else {
				replace(e, line_start(e, l + 1), line_start(e, l + 1), all)
			}
			e.cur = first_nonblank(e, l + 1)
		} else {
			replace(e, line_start(e, l), line_start(e, l), all)
			e.cur = first_nonblank(e, l)
		}
		return
	}
	at := e.cur
	if after && at < line_end(e, line_of(e, at)) do at = next(e, at)
	replace(e, at, at, all)
	e.cur = prev(e, at + len(all))
}

// Commands that are not motions or operators.
command :: proc(e: ^Editor, p: Parsed) -> (change, keep_want: bool) {
	n := p.count
	l := line_of(e, e.cur)
	if p.prefix == 'g' {
		switch p.key {
		case 'J': join(e, max(n, 2) - 1, false); return true, false
		}
		return
	}
	if p.prefix == 'z' {
		switch p.key {
		case 'z', '.': e.top_to = f32(max(l - e.size.y / 2, 0))
		case 't', ENTER: e.top_to = f32(l)
		case 'b', '-': e.top_to = f32(max(l - e.size.y + 1, 0))
		}
		return false, true
	}
	if p.prefix == 'Z' {
		switch p.key {
		case 'Z': if !modified(e) || save(e, "") do e.quit = true
		case 'Q': e.quit = true
		}
		return
	}
	switch p.key {
	case 'i': e.mode = .Insert
	case 'a':
		e.mode = .Insert
		if e.cur < line_end(e, l) do e.cur = next(e, e.cur)
	case 'I':
		e.mode = .Insert
		e.cur = first_nonblank(e, l)
	case 'A':
		e.mode = .Insert
		e.cur = line_end(e, l)
	case 'o', 'O':
		ind := indent_for(e, l, p.key == 'o')
		if p.key == 'o' {
			replace(e, line_end(e, l), line_end(e, l), strings.concatenate({"\n", ind}, context.temp_allocator))
			e.cur = line_start(e, l + 1) + len(ind)
		} else {
			replace(e, line_start(e, l), line_start(e, l), strings.concatenate({ind, "\n"}, context.temp_allocator))
			e.cur = line_start(e, l) + len(ind)
		}
		e.mode = .Insert
	case 'x', DEL:
		if e.cur == line_end(e, l) do return
		end := e.cur
		for _ in 0..<n do if end < line_end(e, l) do end = next(e, end)
		operate(e, 'd', e.cur, end, .Exclusive)
	case 'X':
		start := e.cur
		for _ in 0..<n do if start > line_start(e, l) do start = prev(e, start)
		if start == e.cur do return
		operate(e, 'd', start, e.cur, .Exclusive)
	case 's':
		end := e.cur
		for _ in 0..<n do if end < line_end(e, l) do end = next(e, end)
		operate(e, 'c', e.cur, end, .Exclusive)
	case 'S': operate(e, 'c', line_start(e, l), line_start(e, min(l + n - 1, last_line(e))), .Lines)
	case 'C', 'D':
		end := line_end(e, min(l + n - 1, last_line(e)))
		operate(e, 'c' if p.key == 'C' else 'd', e.cur, end, .Exclusive)
	case 'Y': operate(e, 'y', line_start(e, l), line_start(e, min(l + n - 1, last_line(e))), .Lines)
	case 'p', 'P': put(e, p.key == 'p', n)
	case 'J': join(e, max(n, 2) - 1, true)
	case 'r':
		end := e.cur
		for _ in 0..<n {
			if end >= line_end(e, l) do return
			end = next(e, end)
		}
		if p.arg == ENTER {
			replace(e, e.cur, end, "\n")
			e.cur += 1
		} else {
			buf, k := utf8.encode_rune(p.arg)
			replace(e, e.cur, end, strings.repeat(string(buf[:k]), n, context.temp_allocator))
			e.cur += (n - 1) * k
		}
	case '~':
		end := e.cur
		for _ in 0..<n do if end < line_end(e, l) do end = next(e, end)
		if end == e.cur do return
		operate(e, '~', e.cur, end, .Exclusive)
		e.cur = min(end, line_end(e, l))
	case 'u':      undo(e)
	case ctrl('r'): redo(e)
	case '.':
		if len(e.dot) == 0 do return
		keys := slice.clone(e.dot[:], context.temp_allocator)
		e.replaying = true
		for _ in 0..<n do for k in keys do editor_key(e, k)
		e.replaying = false
	case 'v':
		e.mode, e.anchor = .Visual, e.cur
	case 'V':
		e.mode, e.anchor = .Visual_Line, e.cur
	case ':':
		e.mode = .Command
		clear(&e.cmd)
	case '/', '?':
		e.mode, e.back = .Search, p.key == '?'
		clear(&e.cmd)
	case '*', '#':
		from, to, ok := text_object(e, 'w', true, 1)
		if !ok || class(rune_at(e, from), false) != .Word do return
		delete(e.search)
		e.search, e.back = strings.clone(string(e.text[from:to])), p.key == '#'
		if m, found := find_text(e, e.cur, e.search, e.back, n); found do e.cur = m
	case ctrl('d'), ctrl('u'), ctrl('f'), ctrl('b'), PG_DN, PG_UP:
		page := max(e.size.y / 2, 1) if p.key == ctrl('d') || p.key == ctrl('u') else max(e.size.y - 2, 1)
		dir := 1 if p.key == ctrl('d') || p.key == ctrl('f') || p.key == PG_DN else -1
		e.top_to = clamp(e.top_to + f32(dir * page), 0, f32(last_line(e)))
		e.cur = at_col(e, clamp(l + dir * page, 0, last_line(e)), e.want)
		return false, true
	case ctrl('e'), ctrl('y'):
		e.top_to = clamp(e.top_to + f32(n if p.key == ctrl('e') else -n), 0, f32(last_line(e)))
		keep_in_view(e)
		return false, true
	case ctrl('g'):
		say(e, false, "\"%s\"%s %d lines --%d%%--", e.path if e.path != "" else "[No Name]", " [Modified]" if modified(e) else "", len(e.lines), 100 * (l + 1) / len(e.lines))
	}
	return strings.contains_rune("aiIAoOxXsSCDpPJr~", p.key) || p.key == DEL, false
}

// The indent a new line after (or before) line l gets: l's, and one more
// after a line that opens a block.
indent_for :: proc(e: ^Editor, l: int, after: bool) -> string {
	s := line_text(e, l)
	n := 0
	for n < len(s) && (s[n] == ' ' || s[n] == '\t') do n += 1
	ind := s[:n]
	t := strings.trim_right_space(s)
	if after && len(t) > 0 && strings.contains_rune("{([", rune(t[len(t) - 1])) do return strings.concatenate({ind, e.indent}, context.temp_allocator)
	return strings.clone(ind, context.temp_allocator)
}

// J: joins the next count lines onto this one, with a space between unless
// spaces is false (gJ).
join :: proc(e: ^Editor, count: int, spaces: bool) {
	for _ in 0..<count {
		l := line_of(e, e.cur)
		if l == last_line(e) do return
		end := line_end(e, l)
		next_text := first_nonblank(e, l + 1)
		sep := ""
		if spaces {
			r := rune_at(e, next_text)
			before := e.text[end - 1] if end > line_start(e, l) else '\n'
			if r != '\n' && r != ')' && before != ' ' && before != '\t' do sep = " "
			replace(e, end, next_text, sep)
		} else {
			replace(e, end, end + 1, "")
		}
		e.cur = end
	}
}

// Commands that only mean something in visual mode. done: it was one.
visual_command :: proc(e: ^Editor, p: Parsed) -> (done, change: bool) {
	from, to := min(e.anchor, e.cur), max(e.anchor, e.cur)
	lines := e.mode == .Visual_Line
	if !lines do to = next(e, to)
	kind := Reach.Lines if lines else .Exclusive
	if lines do from, to = line_start(e, line_of(e, from)), line_start(e, line_of(e, to))
	switch p.key {
	case 'o':  e.anchor, e.cur = e.cur, e.anchor; return true, false
	case 'v':  e.mode = .Normal if e.mode == .Visual else .Visual; return true, false
	case 'V':  e.mode = .Normal if e.mode == .Visual_Line else .Visual_Line; return true, false
	case 'd', 'x', DEL, 'y', 'c', 's', '>', '<', '~', 'u', 'U':
		op := p.key
		switch op {
		case 'x', DEL: op = 'd'
		case 's':      op = 'c'
		}
		e.mode = .Normal
		if lines && (op == '~' || op == 'u' || op == 'U') do from, to, kind = from, line_end(e, line_of(e, to)), .Exclusive
		if op == '>' || op == '<' do for _ in 0..<p.count do operate(e, op, from, to, kind)
		else do operate(e, op, from, to, kind)
		return true, op != 'y'
	case 'J':
		e.mode = .Normal
		e.cur = from
		join(e, max(line_of(e, to) - line_of(e, from), 1), true)
		return true, true
	case 'p', 'P': // the selection is replaced, and goes to the register
		text, reg_lines := put_text()
		text = strings.clone(text, context.temp_allocator)
		if lines do to = line_end(e, line_of(e, to))
		old := strings.clone(string(e.text[from:to]), context.temp_allocator)
		if reg_lines && !lines do text = strings.concatenate({"\n", text, "\n"}, context.temp_allocator)
		e.mode = .Normal
		replace(e, from, to, text)
		e.cur = from
		yank(old, lines)
		return true, true
	case ':', '*', '#', '/', '?':
		return false, false
	}
	return false, false
}

// ---------------------------------------------------------------------------
// Motions and text objects

// w: the start of the next word, an empty line counting as one.
next_word :: proc(e: ^Editor, p: int, big: bool) -> int {
	n := len(e.text)
	q := p
	if c := class(rune_at(e, q), big); c != .Blank {
		for q < n && class(rune_at(e, q), big) == c do q = next(e, q)
	}
	for q < n {
		r := rune_at(e, q)
		if r == '\n' {
			q += 1
			if q >= n || e.text[q] == '\n' do return q
			continue
		}
		if class(r, big) != .Blank do return q
		q = next(e, q)
	}
	return q
}

// e: the end of this word, or of the next if already at its end.
word_end :: proc(e: ^Editor, p: int, big: bool) -> int {
	n := len(e.text)
	q := next(e, p)
	for q < n && class(rune_at(e, q), big) == .Blank do q = next(e, q)
	if q >= n do return p
	c := class(rune_at(e, q), big)
	for {
		nq := next(e, q)
		if nq >= n || class(rune_at(e, nq), big) != c do return q
		q = nq
	}
}

// b: the start of this word, or of the one before if already at its start.
word_start :: proc(e: ^Editor, p: int, big: bool) -> int {
	if p == 0 do return 0
	q := prev(e, p)
	for q > 0 && class(rune_at(e, q), big) == .Blank {
		if e.text[q] == '\n' && e.text[q - 1] == '\n' do return q // an empty line
		q = prev(e, q)
	}
	c := class(rune_at(e, q), big)
	for q > 0 {
		pq := prev(e, q)
		if class(rune_at(e, pq), big) != c do break
		q = pq
	}
	return q
}

// ge: the end of the word before.
word_end_back :: proc(e: ^Editor, p: int, big: bool) -> int {
	q := p
	c := class(rune_at(e, q), big)
	for q > 0 && class(rune_at(e, q), big) == c && c != .Blank do q = prev(e, q)
	for q > 0 && class(rune_at(e, q), big) == .Blank do q = prev(e, q)
	return q
}

find_char :: proc(e: ^Editor, p: int, key, r: rune, count: int, again := false) -> (to: int, kind: Reach, ok: bool) {
	l := line_of(e, p)
	start, end := line_start(e, l), line_end(e, l)
	forward := key == 'f' || key == 't'
	q := p
	for i in 0..<count {
		for {
			q = next(e, q) if forward else (prev(e, q) if q > start else start - 1)
			if q < start || q >= end do return p, .Exclusive, false
			// ; after t starts past the character it stopped before
			if rune_at(e, q) == r {
				if again && i == 0 && (key == 't' && q == next(e, p) || key == 'T' && next(e, q) == p) do continue
				break
			}
		}
	}
	switch key {
	case 't': q = prev(e, q)
	case 'T': q = next(e, q)
	}
	return q, .Inclusive if forward else .Exclusive, true
}

// } and {: the next (dir 1) or previous empty line.
paragraph :: proc(e: ^Editor, p: int, dir: int) -> int {
	l := line_of(e, p)
	blank :: proc(e: ^Editor, l: int) -> bool { return line_end(e, l) == line_start(e, l) }
	for blank(e, l) && l + dir >= 0 && l + dir <= last_line(e) && blank(e, l + dir) do l += dir // from among blank lines, past them
	for {
		l += dir
		if l <= 0 do return 0
		if l >= last_line(e) do return line_end(e, last_line(e))
		if blank(e, l) do return line_start(e, l)
	}
}

match_bracket :: proc(e: ^Editor, p: int) -> (int, bool) {
	l := line_of(e, p)
	q := p
	for q < line_end(e, l) && !strings.contains_rune("()[]{}", rune_at(e, q)) do q = next(e, q)
	if q >= line_end(e, l) do return p, false
	r := rune_at(e, q)
	switch r {
	case '(', '[', '{': return find_close(e, q + 1, r)
	case:               return find_open(e, q - 1, r)
	}
}

pair :: proc(r: rune) -> (open, close: rune) {
	switch r {
	case '(', ')', 'b': return '(', ')'
	case '[', ']':      return '[', ']'
	case '{', '}', 'B': return '{', '}'
	case '<', '>':      return '<', '>'
	}
	return 0, 0
}

// The close of the bracket open before p, skipping nested pairs.
find_close :: proc(e: ^Editor, p: int, r: rune) -> (int, bool) {
	open, close := pair(r)
	depth := 0
	for q := p; q < len(e.text); q += 1 {
		switch rune(e.text[q]) {
		case open:  depth += 1
		case close:
			if depth == 0 do return q, true
			depth -= 1
		}
	}
	return p, false
}

// The open of the bracket that closes after p, skipping nested pairs.
find_open :: proc(e: ^Editor, p: int, r: rune) -> (int, bool) {
	open, close := pair(r)
	depth := 0
	for q := p; q >= 0; q -= 1 {
		switch rune(e.text[q]) {
		case close: depth += 1
		case open:
			if depth == 0 do return q, true
			depth -= 1
		}
	}
	return p, false
}

// iw aw iW aW, i" a" i' a' i` a`, i( a( ib ab i{ a{ iB aB i[ a[ i< a<: the
// range, from..to exclusive.
text_object :: proc(e: ^Editor, key: rune, inner: bool, count: int) -> (from, to: int, ok: bool) {
	c := e.cur
	switch key {
	case 'w', 'W':
		big := key == 'W'
		k := class(rune_at(e, c), big)
		from, to = c, c
		for from > line_start(e, line_of(e, c)) && class(rune_at(e, prev(e, from)), big) == k do from = prev(e, from)
		for to < line_end(e, line_of(e, c)) && class(rune_at(e, to), big) == k do to = next(e, to)
		if !inner { // a word takes the blanks after it, or before it if none follow
			end := to
			for to < line_end(e, line_of(e, c)) && class(rune_at(e, to), big) == .Blank do to = next(e, to)
			if to == end do for from > line_start(e, line_of(e, c)) && class(rune_at(e, prev(e, from)), big) == .Blank do from = prev(e, from)
		}
		return from, to, to > from
	case '"', '\'', '`':
		l := line_of(e, c)
		quotes: [dynamic]int
		quotes.allocator = context.temp_allocator
		for q := line_start(e, l); q < line_end(e, l); q += 1 {
			if rune(e.text[q]) == key && (q == line_start(e, l) || e.text[q - 1] != '\\') do append(&quotes, q)
		}
		for i := 0; i + 1 < len(quotes); i += 2 {
			a, b := quotes[i], quotes[i + 1]
			if c <= b {
				if inner do return a + 1, b, true
				return a, b + 1, true
			}
		}
		return c, c, false
	case 'b', '(', ')', 'B', '{', '}', '[', ']', '<', '>':
		open, _ := pair(key)
		a := c
		if rune_at(e, c) != open {
			found: bool
			a, found = find_open(e, c - 1, open)
			if !found do return c, c, false
		}
		for _ in 1..<count {
			found: bool
			a, found = find_open(e, a - 1, open)
			if !found do return c, c, false
		}
		b, found := find_close(e, a + 1, open)
		if !found do return c, c, false
		if !inner do return a, b + 1, true
		from, to = a + 1, b
		// Brackets on lines of their own: the lines between them.
		if from < len(e.text) && e.text[from] == '\n' do from += 1
		if to > from && line_of(e, to) > line_of(e, from) && first_nonblank(e, line_of(e, to)) == to do to = line_start(e, line_of(e, to))
		return from, to, true
	}
	return c, c, false
}

// The count-th match of s from p, forwards or back, around the ends.
find_text :: proc(e: ^Editor, p: int, s: string, back: bool, count: int) -> (int, bool) {
	if s == "" do return p, false
	text := string(e.text[:])
	q := p
	for _ in 0..<count {
		if !back {
			i := strings.index(text[min(q + 1, len(text)):], s)
			if i >= 0 {
				q = q + 1 + i
			} else {
				i = strings.index(text, s)
				if i < 0 do return p, false
				q = i
			}
		} else {
			i := strings.last_index(text[:q], s)
			if i < 0 do i = strings.last_index(text, s)
			if i < 0 do return p, false
			q = i
		}
	}
	return q, true
}

// ---------------------------------------------------------------------------
// Insert mode and the command line

insert_key :: proc(e: ^Editor, r: rune) {
	if e.recording do append(&e.rec, r)
	l := line_of(e, e.cur)
	switch r {
	case ESC, ctrl('c'):
		e.mode = .Normal
		e.open = false
		if e.cur > line_start(e, l) do e.cur = prev(e, e.cur)
		e.want = col_of(e, e.cur)
		if e.recording do finish_dot(e)
		return
	case ENTER:
		ind := indent_for(e, l, true)
		// The blanks the cursor stands before go: the new line starts with its indent.
		end := e.cur
		for end < line_end(e, l) && (e.text[end] == ' ' || e.text[end] == '\t') do end += 1
		replace(e, e.cur, end, strings.concatenate({"\n", ind}, context.temp_allocator))
		e.cur += 1 + len(ind)
	case BS:
		if e.cur > 0 {
			q := prev(e, e.cur)
			replace(e, q, e.cur, "")
			e.cur = q
		}
	case DEL:
		if e.cur < len(e.text) do replace(e, e.cur, next(e, e.cur), "")
	case ctrl('w'):
		q := e.cur
		for q > line_start(e, l) && class(rune_at(e, prev(e, q)), false) == .Blank do q = prev(e, q)
		if q > line_start(e, l) {
			k := class(rune_at(e, prev(e, q)), false)
			for q > line_start(e, l) && class(rune_at(e, prev(e, q)), false) == k do q = prev(e, q)
		}
		if q == e.cur && q > 0 do q = prev(e, q) // at the start of a line: join it to the one before
		replace(e, q, e.cur, "")
		e.cur = q
	case ctrl('u'):
		q := first_nonblank(e, l)
		if q >= e.cur do q = line_start(e, l)
		replace(e, q, e.cur, "")
		e.cur = q
	case LEFT:  if e.cur > line_start(e, l) do e.cur = prev(e, e.cur)
	case RIGHT: if e.cur < line_end(e, l) do e.cur = next(e, e.cur)
	case UP:    if l > 0 do e.cur = at_col(e, l - 1, col_of(e, e.cur), true)
	case DOWN:  if l < last_line(e) do e.cur = at_col(e, l + 1, col_of(e, e.cur), true)
	case HOME:  e.cur = line_start(e, l)
	case END:   e.cur = line_end(e, l)
	case:
		if r < ' ' && r != '\t' || r >= 0xF700 && r <= 0xF8FF do return
		buf, n := utf8.encode_rune(r)
		replace(e, e.cur, e.cur, string(buf[:n]))
		e.cur += n
	}
	e.want = col_of(e, e.cur)
}

// Typing after : or / or ?.
line_key :: proc(e: ^Editor, r: rune) {
	switch r {
	case ESC, ctrl('c'):
		e.mode = .Normal
	case BS:
		if len(e.cmd) == 0 {
			e.mode = .Normal
			return
		}
		_, n := utf8.decode_last_rune(e.cmd[:])
		resize(&e.cmd, len(e.cmd) - n)
	case ctrl('u'):
		clear(&e.cmd)
	case ENTER:
		line := strings.clone(string(e.cmd[:]), context.temp_allocator)
		searching := e.mode == .Search
		e.mode = .Normal
		if !searching {
			ex(e, strings.trim_space(line))
			settle_cursor(e)
			return
		}
		if line != "" {
			delete(e.search)
			e.search = strings.clone(line)
		}
		if m, found := find_text(e, e.cur, e.search, e.back, 1); found do e.cur = m
		else do say(e, true, "Pattern not found: %s", e.search)
		e.want = col_of(e, e.cur)
	case:
		if r >= ' ' && !(r >= 0xF700 && r <= 0xF8FF) {
			buf, n := utf8.encode_rune(r)
			append(&e.cmd, ..buf[:n])
		}
	}
}

// Runs a command line: w, q, wq, x, e, a line number, noh.
ex :: proc(e: ^Editor, line: string) {
	name, arg := line, ""
	if i := strings.index_byte(line, ' '); i >= 0 do name, arg = line[:i], strings.trim_space(line[i + 1:])
	if n, ok := line_number(name); ok {
		e.cur = first_nonblank(e, clamp(n - 1, 0, last_line(e)))
		return
	}
	switch name {
	case "":
	case "w", "w!":         save(e, arg)
	case "q":
		if modified(e) do say(e, true, "No write since last change (add ! to override)")
		else do e.quit = true
	case "q!":              e.quit = true
	case "wq", "x", "wq!", "x!":
		if (name[0] == 'x' && !modified(e) && arg == "") || save(e, arg) do e.quit = true
	case "e", "e!", "edit":
		if arg == "" && e.path == "" {
			say(e, true, "No file name")
		} else if modified(e) && name != "e!" {
			say(e, true, "No write since last change (add ! to override)")
		} else {
			load(e, arg if arg != "" else e.path)
		}
	case "noh", "nohlsearch":
		delete(e.search)
		e.search = ""
	case:
		say(e, true, "Not an editor command: %s", line)
	}
}

line_number :: proc(s: string) -> (n: int, ok: bool) {
	if s == "" || len(s) > 9 do return
	for c in s {
		if c < '0' || c > '9' do return
		n = n * 10 + int(c - '0')
	}
	return n, true
}

// ---------------------------------------------------------------------------
// The view

// Scrolls so the cursor is on screen, SCROLLOFF lines from the edges.
reveal_cursor :: proc(e: ^Editor) {
	if e.size.y == 0 do return
	l := f32(line_of(e, e.cur))
	so := f32(min(SCROLLOFF, (e.size.y - 1) / 2))
	if l < e.top_to + so do e.top_to = l - so
	if l > e.top_to + f32(e.size.y) - 1 - so do e.top_to = l - f32(e.size.y) + 1 + so
	e.top_to = clamp(e.top_to, 0, f32(last_line(e)))
	col := col_of(e, e.cur)
	if col < e.left do e.left = col
	if col >= e.left + e.size.x do e.left = col - e.size.x + 1
}

// Moves the cursor onto the screen after it scrolled.
keep_in_view :: proc(e: ^Editor) {
	if e.size.y == 0 do return
	l := line_of(e, e.cur)
	so := min(SCROLLOFF, (e.size.y - 1) / 2)
	top := int(e.top_to + 0.999)
	lo, hi := min(top + so, last_line(e)), max(int(e.top_to) + e.size.y - 1 - so, 0)
	if e.top_to == 0 do lo = 0
	if l < lo do e.cur = at_col(e, lo, e.want)
	else if l > hi do e.cur = at_col(e, min(hi, last_line(e)), e.want)
}

editor_scroll :: proc(e: ^Editor, rows: f32) {
	e.top_to = clamp(e.top_to - rows, 0, f32(last_line(e)))
	e.top = e.top_to // the wheel moves smoothly already
	keep_in_view(e)
}

editor_fit :: proc(e: ^Editor, w, h: f32) {
	e.size = {int((w - 2 * PAD - gutter_w(e)) / char_w), int((h - 2 * PAD) / line_h) - 1} // a line for the status
	e.size = {max(e.size.x, 1), max(e.size.y, 1)}
}

gutter_w :: proc(e: ^Editor) -> f32 {
	digits := len(fmt.tprint(len(e.lines)))
	return f32(max(digits, 3) + 1) * char_w
}

editor_cwd :: proc(e: ^Editor) -> string { return e.dir }

// Cmd C: copies the visual selection.
editor_copy :: proc(e: ^Editor) -> string {
	if e.mode != .Visual && e.mode != .Visual_Line do return ""
	visual_command(e, {key = 'y', count = 1})
	settle_cursor(e)
	return register.text
}

// Cmd V: types the clipboard in insert mode, and puts it before the cursor otherwise.
editor_paste :: proc(e: ^Editor, text: string) {
	if text == "" do return
	if e.mode == .Insert {
		replace(e, e.cur, e.cur, text)
		e.cur += len(text)
	} else {
		if e.mode == .Visual || e.mode == .Visual_Line do e.mode = .Normal
		replace(e, e.cur, e.cur, text)
		e.cur = prev(e, e.cur + len(text))
		e.open = false
	}
	reveal_cursor(e)
}

// Clicks put the cursor; a drag selects.
editor_mouse :: proc(e: ^Editor, text: ui.Rect, z: f32, pressed: bool) {
	if !pressed && !e.held do return
	if !ui.ctx.mouse_down[0] && !pressed {
		e.held = false
		return
	}
	p := (ui.ctx.mouse - {text.x, text.y}) / z
	l := clamp(int(e.top + p.y / line_h), 0, last_line(e))
	col := max(int(p.x / char_w + 0.5 if e.mode == .Insert else p.x / char_w), 0) + e.left
	at := at_col(e, l, col, e.mode == .Insert)
	if pressed {
		e.held = true
		if e.mode == .Visual || e.mode == .Visual_Line do e.mode = .Normal
		if e.mode == .Command || e.mode == .Search do e.mode = .Normal
		clear(&e.keys)
		e.cur, e.anchor = at, at
		if ui.ctx.click_count == 2 {
			if from, to, ok := text_object(e, 'w', true, 1); ok do e.mode, e.anchor, e.cur = .Visual, from, prev(e, to)
		} else if ui.ctx.click_count >= 3 {
			e.mode = .Visual_Line
		}
	} else if at != e.cur {
		if e.mode == .Normal do e.mode = .Visual
		e.cur = at
	}
	e.want = col_of(e, e.cur)
	settle_cursor(e)
	reveal_cursor(e)
}

// ---------------------------------------------------------------------------
// Drawing

editor_draw :: proc(e: ^Editor, body: ui.Rect, z, radius: f32, focused, pressed: bool) {
	th := &ui.ctx.theme
	if e.top != e.top_to {
		e.top += (e.top_to - e.top) * min(ui.ctx.dt * 22, 1)
		if abs(e.top - e.top_to) < 0.01 do e.top = e.top_to
		ui.request_redraw()
	}
	ui.draw_box(body, th.surface, {0, 0, radius, radius})
	cw, lh := char_w * z, line_h * z
	regular := scaled({size = mono.size, font = .Mono}, z)
	regular.cell = cw
	gw := gutter_w(e) * z
	status := ui.Rect{body.x, body.y + body.h - lh - PAD * z, body.w, lh + PAD * z}
	text := ui.Rect{body.x + PAD * z + gw, body.y + PAD * z, body.w - 2 * PAD * z - gw, status.y - body.y - PAD * z}
	editor_mouse(e, text, z, pressed && ui.contains(text, ui.ctx.mouse))

	// The selection, as a range of bytes, and whole lines for V.
	sel_from, sel_to := -1, -1
	if e.mode == .Visual || e.mode == .Visual_Line {
		sel_from, sel_to = min(e.anchor, e.cur), next(e, max(e.anchor, e.cur))
		if e.mode == .Visual_Line do sel_from, sel_to = line_start(e, line_of(e, sel_from)), line_end(e, line_of(e, sel_to - 1)) + 1
	}
	cur_line := line_of(e, e.cur)
	// Lines slide under the top edge of the text, not into the padding above
	// it: there a line would vanish while it still shows.
	ui.push_clip({body.x, text.y, body.w, status.y - text.y})
	first := max(int(e.top), 0)
	for l := first; l <= last_line(e); l += 1 {
		y := text.y + (f32(l) - e.top) * lh
		if y > status.y do break
		if l == cur_line && focused do ui.draw_rect({body.x, y, body.w, lh}, ui.alpha(th.text, 0.04))
		num := fmt.tprint(l + 1)
		ui.draw_text_in({body.x + PAD * z, y, gw - cw, lh}, num, regular, th.text if l == cur_line else th.text_faint, .End)

		// The visible columns of the line: tabs as spaces, and where each byte
		// lands, for the selection and search matches.
		start, end := line_start(e, l), line_end(e, l)
		buf: [dynamic]u8
		buf.allocator = context.temp_allocator
		col := 0
		x0 := text.x - f32(e.left) * cw
		mark :: proc(e: ^Editor, from, to: int, start, l: int, x0, y, cw, lh: f32, color: ui.Color) {
			a, b := max(from, start), min(to, line_end(e, l) + 1)
			if a >= b do return
			ca := col_of(e, a)
			cb := col_of(e, b) if b <= line_end(e, l) else col_of(e, line_end(e, l)) + 1
			ui.draw_rect({x0 + f32(ca) * cw, y, f32(max(cb - ca, 1)) * cw, lh}, color)
		}
		if sel_from >= 0 do mark(e, sel_from, sel_to, start, l, x0, y, cw, lh, ui.alpha(th.accent, 0.35))
		if e.search != "" {
			s := string(e.text[start:end])
			for i := 0; true; {
				k := strings.index(s[i:], e.search)
				if k < 0 do break
				mark(e, start + i + k, start + i + k + len(e.search), start, l, x0, y, cw, lh, ui.alpha(th.warning, 0.3))
				i += k + max(len(e.search), 1)
			}
		}
		for p := start; p < end && col < e.left + e.size.x + 1; {
			q := next(e, p)
			if e.text[p] == '	' {
				w := (col / TAB_W + 1) * TAB_W - col
				for i in 0..<w do if col + i >= e.left do append(&buf, ' ')
				col += w
			} else {
				if col >= e.left do append(&buf, ..e.text[p:q])
				col += 1
			}
			p = q
		}
		ui.draw_text_in({text.x, y, 0, lh}, string(buf[:]), regular, th.text)
	}

	// The cursor
	if e.mode != .Command && e.mode != .Search {
		col := col_of(e, e.cur) - e.left
		r := ui.Rect{text.x + f32(col) * cw, text.y + (f32(cur_line) - e.top) * lh, cw, lh}
		switch {
		case !focused:          ui.draw_box(r, {}, 0, 1, th.accent)
		case e.mode == .Insert: ui.draw_rect({r.x, r.y, max(2 * z, 1), r.h}, th.accent)
		case:
			ui.draw_rect(r, th.accent)
			if ch := rune_at(e, e.cur); ch != '\n' && ch != '\t' {
				buf, n := utf8.encode_rune(ch)
				ui.draw_text_in({r.x, r.y, 0, lh}, string(buf[:n]), regular, th.surface)
			}
		}
	}
	ui.pop_clip()

	// The status line: the mode or what is being typed after : and /, then
	// a message, and on the right the keys typed so far and the position.
	ui.draw_rect({body.x, status.y, body.w, 1}, th.divider)
	sy := status.y + PAD * z / 2
	x := body.x + PAD * z
	left: string
	color := th.text_muted
	switch e.mode {
	case .Command: left, color = fmt.tprintf(":%s", string(e.cmd[:])), th.text
	case .Search:  left, color = fmt.tprintf("%s%s", "?" if e.back else "/", string(e.cmd[:])), th.text
	case .Insert:  left = "-- INSERT --"
	case .Visual:  left = "-- VISUAL --"
	case .Visual_Line: left = "-- VISUAL LINE --"
	case .Normal:
	}
	if e.message != "" && (e.mode == .Normal || e.mode == .Insert) {
		left, color = e.message, th.danger if e.error else th.text_muted
	}
	ui.draw_text_in({x, sy, 0, lh}, left, regular, color)
	if e.mode == .Command || e.mode == .Search { // the line's cursor
		ui.draw_rect({x + f32(utf8.rune_count(left)) * cw, sy, max(2 * z, 1), lh}, th.accent)
	}
	pending: [dynamic]u8
	pending.allocator = context.temp_allocator
	for k in e.keys {
		if k >= ' ' && k < 0xF700 {
			buf, n := utf8.encode_rune(k)
			append(&pending, ..buf[:n])
		}
	}
	right := fmt.tprintf("%s   %d,%d", string(pending[:]), cur_line + 1, col_of(e, e.cur) + 1)
	rw := f32(utf8.rune_count(right)) * cw
	ui.draw_text_in({body.x + body.w - PAD * z - rw, sy, 0, lh}, right, regular, th.text_muted)
}
