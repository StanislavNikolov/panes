package panes

/*
Cmd P: find a file under the focused window's folder by typing a few of
its letters, and open it in an editor.

The folder is read on another thread, nearest files first, and what it finds
comes to the main thread in batches, so the list fills in while you type. It
stops at MAX_FILES or after MAX_TIME: a home folder holds far more than anyone
means to search. Hidden folders and ones full of what nobody edits by hand
(node_modules, build products) are skipped.

Only the best SHOWN matches are sorted. A query made longer is matched only
against what matched before it, and a batch only its own files; anything
else matches every file again. The selection stays on
its file as better matches arrive above it, so Enter opens what you see.
*/

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import tm "core:time"
import cf "core:sys/darwin/CoreFoundation"
import ui "../058-frost/frost"
import glass "../058-frost/glass/glass"

MAX_FILES :: 200_000
MAX_TIME  :: 3 * tm.Second
BATCH     :: 40 * tm.Millisecond // how often what is found is passed on
SHOWN     :: 12                  // matches listed

Hit :: struct { i, score: int } // i: the file's index in files

finder: struct {
	open:     bool,
	root:     string,
	files:    [dynamic]string, // relative to root
	lower:    [dynamic]string, // the same, lower case, to match against
	walk:     ^Walk,           // the reading going on, if one is
	partial:  bool,            // the reading stopped before the end
	query:    strings.Builder,
	q:        string,          // the query the matches are for, lower case
	matched:  [dynamic]int,    // every file that matches, in order
	hits:     [dynamic]Hit,    // the best SHOWN of them, best first
	floor:    int,             // the score a match must beat to be one of them
	sel:      int,             // the row selected
	sel_file: int,             // and its file, -1 for none
}

// One reading of a folder. The thread reading owns it until it passes on
// its last batch; the main thread frees it then.
Walk :: struct {
	root, home: string,
	stop:       bool, // atomic: the finder closed or opened again
}

// What a walk found since its last batch, passed to the main thread.
Batch :: struct {
	walk:          ^Walk,
	files, lower:  [dynamic]string,
	partial, done: bool,
}

finder_open :: proc(dir: string) {
	f := &finder
	finder_stop()
	for s in f.files do delete(s)
	for s in f.lower do delete(s)
	clear(&f.files)
	clear(&f.lower)
	clear(&f.hits)
	clear(&f.matched)
	delete(f.root)
	delete(f.q)
	home := os.get_env("HOME", context.temp_allocator)
	f.root = strings.clone(dir if dir != "" else home)
	f.q = ""
	f.open, f.partial, f.sel, f.sel_file, f.floor = true, false, 0, -1, min(int)
	strings.builder_reset(&f.query)

	f.walk = new(Walk)
	f.walk.root, f.walk.home = strings.clone(f.root), strings.clone(home)
	cf.dispatch_async_f(auto_cast cf.dispatch_get_global_queue(QOS_USER_INITIATED, 0), f.walk, walk)
}

QOS_USER_INITIATED :: 0x19

// Tells the walk going on to stop; its batches from now on are dropped.
finder_stop :: proc() {
	f := &finder
	if f.walk != nil do sync.atomic_store(&f.walk.stop, true)
	f.walk = nil
}

// On a thread of its own: reads the folders breadth first.
walk :: proc "c" (data: rawptr) {
	context = runtime.default_context()
	w := (^Walk)(data)
	start, sent := tm.tick_now(), tm.Tick{}
	b := new_clone(Batch{walk = w})
	total := 0
	queue: [dynamic]string // folders to read, relative to root
	append(&queue, strings.clone(""))
	for i := 0; i < len(queue); i += 1 {
		if sync.atomic_load(&w.stop) do break
		if total >= MAX_FILES || tm.tick_since(start) > MAX_TIME {
			b.partial = true
			break
		}
		rel := queue[i]
		path, _ := filepath.join({w.root, rel}, context.temp_allocator)
		infos, err := os.read_all_directory_by_path(path, context.temp_allocator)
		if err == nil {
			slice.sort_by(infos, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
			for fi in infos {
				name := fi.name
				if fi.type == .Directory {
					if skip_dir(name) || rel == "" && w.root == w.home && name == "Library" do continue
					append(&queue, filepath.join({rel, name}) or_else "")
				} else if fi.type == .Regular || fi.type == .Symlink && !os.is_dir(fi.fullpath) {
					if name == ".DS_Store" do continue
					r, _ := filepath.join({rel, name})
					append(&b.files, r)
					append(&b.lower, strings.to_lower(r))
					total += 1
				}
			}
		}
		free_all(context.temp_allocator)
		// The first files found go at once: they are the nearest.
		if len(b.files) > 0 && (sent == {} || tm.tick_since(sent) > BATCH) {
			cf.dispatch_async_f(auto_cast &_dispatch_main_q, b, on_batch)
			b, sent = new_clone(Batch{walk = w}), tm.tick_now()
		}
	}
	for s in queue do delete(s)
	delete(queue)
	b.done = true
	cf.dispatch_async_f(auto_cast &_dispatch_main_q, b, on_batch) // w is not touched after this
}

// On the main thread: takes a batch's files, if its walk is still wanted.
on_batch :: proc "c" (data: rawptr) {
	context = runtime.default_context()
	b := (^Batch)(data)
	f := &finder
	if b.walk == f.walk {
		from := len(f.files)
		append(&f.files, ..b.files[:])
		append(&f.lower, ..b.lower[:])
		f.partial ||= b.partial
		if b.done do f.walk = nil
		match(from)
		glass.request_frame(ui.ctx.window)
	} else {
		for s in b.files do delete(s)
		for s in b.lower do delete(s)
	}
	delete(b.files)
	delete(b.lower)
	if b.done {
		delete(b.walk.root)
		delete(b.walk.home)
		free(b.walk)
	}
	free(b)
}

// Matches the files from index from on against the query, or with narrow,
// only those that matched before: the query only grew.
match :: proc(from: int, narrow := false) {
	f := &finder
	consider :: proc(f: type_of(&finder), i, score: int) {
		if score <= f.floor do return // files come in order: a tie loses
		append(&f.hits, Hit{i, score})
		if len(f.hits) >= 8 * SHOWN do keep_best(f)
	}
	if narrow {
		n := 0
		for i in f.matched {
			score := fuzzy(f.q, f.lower[i]) or_continue
			f.matched[n] = i
			n += 1
			consider(f, i, score)
		}
		resize(&f.matched, n)
	} else {
		for s, i in f.lower[from:] {
			score := fuzzy(f.q, s) or_continue
			append(&f.matched, from + i)
			consider(f, from + i, score)
		}
	}
	keep_best(f)
	// The selection stays on its file; failing that, on the best match.
	for h, row in f.hits do if h.i == f.sel_file {
		f.sel = row
		return
	}
	f.sel = 0
	f.sel_file = f.hits[0].i if len(f.hits) > 0 else -1
}

keep_best :: proc(f: type_of(&finder)) {
	slice.sort_by(f.hits[:], proc(a, b: Hit) -> bool { return a.score > b.score || a.score == b.score && a.i < b.i })
	resize(&f.hits, min(len(f.hits), SHOWN))
	if len(f.hits) == SHOWN do f.floor = f.hits[SHOWN - 1].score
}

skip_dir :: proc(name: string) -> bool {
	switch name {
	case "node_modules", "__pycache__", "zig-out", "target", "dist", "build": return true
	}
	return strings.has_prefix(name, ".") || strings.has_suffix(name, ".app") || strings.has_suffix(name, ".dSYM")
}

// The finder, over everything, when it is open. Returns the file chosen, if one was.
finder_ui :: proc() -> (path: string, chosen: bool) {
	f := &finder
	if !f.open do return
	th := &ui.ctx.theme
	if ui.modal(&f.open, "", 640, top = 80, pad = 8) {
		// Ctrl N and P, or J and K, move as the arrows do.
		ctrl :: proc(k: glass.Key) -> bool { return ui.shortcut(k, {.Control}) }
		move := 0
		if ui.key_pressed(.arrow_down) || ctrl(.N) || ctrl(.J) do move = 1
		if ui.key_pressed(.arrow_up) || ctrl(.P) || ctrl(.K) do move = -1
		if move != 0 && len(f.hits) > 0 {
			f.sel = clamp(f.sel + move, 0, len(f.hits) - 1)
			f.sel_file = f.hits[f.sel].i
		}
		folder := pretty_path(f.root)
		res := ui.text_box(&f.query, strings.concatenate({"Open a file in ", folder, "…"}, context.temp_allocator), icon = .Search, autofocus = true, h = 38)

		if q := strings.to_lower(strings.to_string(f.query), context.temp_allocator); q != f.q {
			narrow := f.q != "" && strings.has_prefix(q, f.q)
			delete(f.q)
			f.q = strings.clone(q)
			clear(&f.hits)
			if !narrow do clear(&f.matched)
			f.sel_file, f.floor = -1, min(int)
			match(0, narrow)
		}
		if ui.column(gap = 2) do for h, i in f.hits {
			rel := f.files[h.i]
			ui.scope(rel)
			if ui.box(.Row, pad = 7, gap = 10, radius = 6, selected = i == f.sel) {
				ui.draw_icon(.File, ui.place({16, 16}), th.text_muted, 1.8)
				ui.label(filepath.base(rel))
				if dir := filepath.dir(rel); dir != "." do ui.label(dir, .Small_Muted)
				ui.spacer()
				if i == f.sel do ui.kbd("↩")
				if ui.box_clicked() do path, chosen = rel, true
			}
		}
		if len(f.hits) == 0 do ui.label("Reading…" if f.walk != nil else "No matching files", .Muted)
		if ui.row(h = 22, pad = 0) {
			ui.space(6)
			ui.label(fmt_count(len(f.matched), len(f.files), f.walk != nil, f.partial), .Small_Muted)
		}
		if .Submitted in res && len(f.hits) > 0 do path, chosen = f.files[f.hits[f.sel].i], true
	}
	if chosen do f.open = false
	if !f.open do finder_stop()
	if chosen {
		full, _ := filepath.join({f.root, path}, context.temp_allocator)
		return full, true
	}
	return
}

fmt_count :: proc(hits, files: int, reading, partial: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_int(&b, hits)
	strings.write_string(&b, " of ")
	strings.write_int(&b, files)
	strings.write_string(&b, " files")
	if reading do strings.write_string(&b, ", reading…")
	else if partial do strings.write_string(&b, " (the first found: the folder holds more)")
	return strings.to_string(b)
}

// The path with the home folder as ~.
pretty_path :: proc(p: string) -> string {
	home := os.get_env("HOME", context.temp_allocator)
	if home != "" && strings.has_prefix(p, home) do return strings.concatenate({"~", p[len(home):]}, context.temp_allocator)
	return p
}

// The characters of q in order in s, scoring runs of them and ones that
// start a word, and more for a match in the file's name than its folders.
fuzzy :: proc(q, s: string) -> (score: int, ok: bool) #no_bounds_check {
	if len(q) == 0 do return 0, true
	// Most files don't match at all: find out before scoring.
	at := 0
	for c in transmute([]u8)q {
		i := strings.index_byte(s[at:], c)
		if i < 0 do return
		at += i + 1
	}
	match :: proc(q, s: string) -> (score: int, ok: bool) #no_bounds_check {
		qi, prev := 0, -2
		for i in 0..<len(s) {
			if s[i] != q[qi] do continue
			score += 1
			if prev == i - 1 do score += 5
			if i == 0 do score += 10 // the very start beats a word's
			else {
				switch s[i - 1] { case '/', '_', '-', '.', ' ': score += 8 }
			}
			prev = i
			qi += 1
			if qi == len(q) do return score - len(s) / 8, true
		}
		return
	}
	score, _ = match(q, s)
	name := strings.last_index_byte(s, '/') + 1
	if name_score, in_name := match(q, s[name:]); in_name do score = max(score, name_score + 20)
	return score, true
}
