package tests

// The editor's vim keys, against what vim does. Run with: odin test tests

import "core:testing"
import "core:strings"
import "core:unicode/utf8"
import p ".."

// An editor holding text, after typing keys: <esc> <cr> <bs> and <c-x> for
// those keys, anything else as itself.
typed :: proc(text, keys: string) -> ^p.Editor {
	e := p.editor_open("/tmp")
	e.size = {80, 20}
	p.splice(e, 0, 0, text)
	for i := 0; i < len(keys); {
		special := [?]struct{ name: string, r: rune }{{"<esc>", p.ESC}, {"<cr>", p.ENTER}, {"<bs>", p.BS}, {"<del>", p.DEL}}
		found := false
		for s in special {
			if strings.has_prefix(keys[i:], s.name) {
				p.editor_key(e, s.r)
				i += len(s.name)
				found = true
				break
			}
		}
		if found do continue
		if strings.has_prefix(keys[i:], "<c-") && i + 5 <= len(keys) && keys[i + 4] == '>' {
			p.editor_key(e, p.ctrl(rune(keys[i + 3])))
			i += 5
			continue
		}
		r, n := utf8.decode_rune(keys[i:])
		p.editor_key(e, r)
		i += n
	}
	return e
}

expect :: proc(t: ^testing.T, text, keys, want: string, cursor := -1, loc := #caller_location) {
	e := typed(text, keys)
	defer p.editor_free(e)
	testing.expectf(t, string(e.text[:]) == want, "%q after %q: got %q, want %q", text, keys, string(e.text[:]), want, loc = loc)
	if cursor >= 0 do testing.expectf(t, e.cur == cursor, "%q after %q: cursor %d, want %d", text, keys, e.cur, cursor, loc = loc)
}

@(test) test_motions :: proc(t: ^testing.T) {
	expect(t, "one two three", "w", "one two three", 4)
	expect(t, "one two three", "2w", "one two three", 8)
	expect(t, "one two three", "e", "one two three", 2)
	expect(t, "one two three", "$b", "one two three", 8)
	expect(t, "foo.bar baz", "w", "foo.bar baz", 3)
	expect(t, "foo.bar baz", "W", "foo.bar baz", 8)
	expect(t, "ab\n\ncd", "w", "ab\n\ncd", 3) // an empty line is a word
	expect(t, "abc\ndefgh\nij", "$jj", "abc\ndefgh\nij", 11)
	expect(t, "abcdef\nab\nabcdef", "4ljj", "abcdef\nab\nabcdef", 14) // j keeps the column it aims for
	expect(t, "a\nb\nc\nd", "G", "a\nb\nc\nd", 6)
	expect(t, "a\nb\nc\nd", "3G", "a\nb\nc\nd", 4)
	expect(t, "a\nb\nc\nd", "Ggg", "a\nb\nc\nd", 0)
	expect(t, "x = foo(a, b)", "fa", "x = foo(a, b)", 8)
	expect(t, "x = foo(a, b)", "f,;", "x = foo(a, b)", 9) // ; with nothing more stays
	expect(t, "a,b,c,d", "f,;;,", "a,b,c,d", 3)
	expect(t, "a,b,c,d", "t,;", "a,b,c,d", 2)
	expect(t, "  indented", "$^", "  indented", 2)
	expect(t, "(a (b) c)", "%", "(a (b) c)", 8)
	expect(t, "a\n\nb\nc\n\nd", "}}", "a\n\nb\nc\n\nd", 7)
	expect(t, "find me and me", "/me<cr>n", "find me and me", 12)
	expect(t, "word x word", "*", "word x word", 7)
}

@(test) test_operators :: proc(t: ^testing.T) {
	expect(t, "one two three", "dw", "two three", 0)
	expect(t, "one two three", "d2w", "three", 0)
	expect(t, "one two three", "2dw", "three", 0)
	expect(t, "one two\nthree", "wdw", "one \nthree") // dw at the end of a line keeps the newline
	expect(t, "one two three", "de", " two three")
	expect(t, "one two three", "wdb", "two three")
	expect(t, "one two three", "d$", "")
	expect(t, "one two three", "wD", "one ", 3)
	expect(t, "one two three", "cwxx<esc>", "xx two three", 1)
	expect(t, "one two three", "wcwxx<esc>", "one xx three")
	expect(t, "a\nb\nc\nd", "jdd", "a\nc\nd", 2)
	expect(t, "a\nb\nc\nd", "jd2d", "a\nd")
	expect(t, "a\nb\nc\nd", "Gdd", "a\nb\nc", 4)
	expect(t, "a\nb\nc\nd", "dj", "c\nd")
	expect(t, "a\nb\nc\nd", "jdk", "c\nd")
	expect(t, "a\nb\nc\nd", "dG", "")
	expect(t, "  a\n  b", "ccx<esc>", "  x\n  b") // cc keeps the indent
	expect(t, "abc", "x", "bc")
	expect(t, "abc", "3x", "")
	expect(t, "abc", "$X", "ac")
	expect(t, "abc", "~~", "ABc")
	expect(t, "abc", "rx", "xbc")
	expect(t, "abc", "2rx", "xxc")
	expect(t, "a\nb", ">>", "\ta\nb")
	expect(t, "\ta\nb", "<<", "a\nb")
	expect(t, "a\n  b\nc", "J", "a b\nc")
	expect(t, "a\nb\nc", "3J", "a b c")
	expect(t, "a\nb", "gJ", "ab")
}

@(test) test_text_objects :: proc(t: ^testing.T) {
	expect(t, "say hello there", "wdiw", "say  there")
	expect(t, "say hello there", "wdaw", "say there")
	expect(t, "x = \"a string\" + y", "fsci\"new<esc>", "x = \"new\" + y")
	expect(t, "x = \"a string\" + y", "fsda\"", "x =  + y")
	expect(t, "f(a, (b), c)", "fadi(", "f()")
	expect(t, "f(a, (b), c)", "fbdi(", "f(a, (), c)")
	expect(t, "f(a, (b), c)", "fbd2i(", "f()")
	expect(t, "f(a, (b), c)", "fada(", "f")
	expect(t, "if x {\n\ta\n\tb\n}", "jdi{", "if x {\n}")
	expect(t, "[1, 2]", "lci]9<esc>", "[9]")
}

@(test) test_insert :: proc(t: ^testing.T) {
	expect(t, "abc", "ix<esc>", "xabc", 0)
	expect(t, "abc", "ax<esc>", "axbc", 1)
	expect(t, "abc", "Ax<esc>", "abcx", 3)
	expect(t, "  abc", "$Ix<esc>", "  xabc")
	expect(t, "abc", "ox<esc>", "abc\nx")
	expect(t, "abc", "Ox<esc>", "x\nabc")
	expect(t, "\tabc", "ox<esc>", "\tabc\n\tx") // o keeps the indent
	expect(t, "if x {", "ox<esc>", "if x {\n\tx") // and indents after a {
	expect(t, "ab", "a<cr><esc>", "a\nb")
	expect(t, "abc", "A<bs><bs>x<esc>", "ax")
	expect(t, "one two", "A<c-w>x<esc>", "one x")
	expect(t, "abc", "sx<esc>", "xbc")
	expect(t, "abc", "lSx<esc>", "x")
	expect(t, "héllo", "lx", "hllo") // characters, not bytes
	expect(t, "héllo", "llx", "hélo")
	expect(t, "abc", "iß<esc>", "ßabc")
}

@(test) test_undo_and_repeat :: proc(t: ^testing.T) {
	expect(t, "one two three", "dwu", "one two three", 0)
	expect(t, "one two three", "dwdwuu", "one two three")
	expect(t, "one two three", "dwu<c-r>", "two three")
	expect(t, "abc", "ixyz<esc>u", "abc") // an insert is one change
	expect(t, "abc", "cwx<esc>u", "abc")
	expect(t, "one two three", "dw.", "three")
	expect(t, "a b c d", "cwx<esc>w.w.", "x x x d")
	expect(t, "a\nb\nc", "A;<esc>j.j.", "a;\nb;\nc;")
	expect(t, "a b", "x.", "b")
	expect(t, "a b c", "dw2.", "")
	expect(t, "abc", "x.u", "bc") // . is a change of its own
}

@(test) test_registers :: proc(t: ^testing.T) {
	expect(t, "a\nb", "yyp", "a\na\nb", 2)
	expect(t, "a\nb", "yyP", "a\na\nb", 0)
	expect(t, "a\nb", "jyyp", "a\nb\nb")
	expect(t, "a\nb", "ddp", "b\na")
	expect(t, "abc", "xp", "bac")
	expect(t, "one two", "yw$p", "one twoone ")
	expect(t, "a\nb", "yy3p", "a\na\na\na\nb")
}

@(test) test_visual :: proc(t: ^testing.T) {
	expect(t, "one two three", "v$d", "")
	expect(t, "one two three", "vjd", "ne two three") // j has nowhere to go
	expect(t, "one two three", "wved", "one  three")
	expect(t, "one two three", "wvex", "one  three")
	expect(t, "one two three", "vecX<esc>", "X two three")
	expect(t, "a\nb\nc", "Vjd", "c")
	expect(t, "a\nb\nc", "jVd", "a\nc")
	expect(t, "a\nb\nc", "Vj>", "\ta\n\tb\nc")
	expect(t, "abc", "vlU", "ABc")
	expect(t, "one two", "viwy$p", "one twoone")
	expect(t, "one two", "yiwwviwp", "one one")
	expect(t, "abcd", "lvlohd", "d") // o moves the other end
}

@(test) test_ex :: proc(t: ^testing.T) {
	expect(t, "a\nb\nc", ":3<cr>", "a\nb\nc", 4)
	e := typed("abc", "x:q<cr>")
	testing.expect(t, !e.quit, ":q with changes does not quit")
	p.editor_free(e)
	e = typed("abc", "x:q!<cr>")
	testing.expect(t, e.quit, ":q! quits")
	p.editor_free(e)
}
