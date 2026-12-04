package panes

/*
Box drawing (U+2500..257F) and block elements (U+2580..259F) are drawn as
shapes that fill the cell exactly, as Ghostty does, rather than taken from
the font: a font's glyphs are made for its own line height and advance, so
on a terminal grid lines would not join and blocks would leave seams.
*/

import "core:math"
import ui "../058-frost/frost"

// The arms of each box drawing character from U+2500, as up, right, down,
// left: 0 none, 1 light, 2 heavy, 3 double. "...." are the dashed lines,
// arcs and diagonals, which are drawn on their own.
@(private="file")
ARMS := "0101020210102020................................0110021001200220" +
	"0011001200210022110012002100220010011002200120021110121021101120" +
	"2120221012202220101110122011102120212012102220220111011202110212" +
	"0121012202210222110111021201120221012102220122021111111212111212" +
	"211111212121211222111122122122121222212222212222................" +
	"0303303003100130033000130031003313003100330010033001300313103130" +
	"3330101330313033031301310333130331013303131331313333............" +
	"................000110000100001000022000020000200201102001022010"

// Draws r into cell c if it is one of ours; false if it is a glyph.
draw_cell_shape :: proc(r: rune, c: ui.Rect, color: ui.Color) -> bool {
	if r < 0x2500 || r > 0x259F do return false
	s := ui.ctx.scale
	snap :: proc(v: f32) -> f32 { return math.round(v * ui.ctx.scale) / ui.ctx.scale }
	x0, y0, x1, y1 := snap(c.x), snap(c.y), snap(c.x + c.w), snap(c.y + c.h)
	w, h := x1 - x0, y1 - y0
	fill :: proc(x0, y0, x1, y1: f32, color: ui.Color) { ui.draw_rect({x0, y0, x1 - x0, y1 - y0}, color) }

	if r >= 0x2580 { // blocks: eighths, halves, shades and quadrants
		ex :: proc(x0, w: f32, n: int) -> f32 { return math.round((x0 + w * f32(n) / 8) * ui.ctx.scale) / ui.ctx.scale } // n eighths along, in whole pixels
		switch r {
		case 0x2580:           fill(x0, y0, x1, ex(y0, h, 4), color)
		case 0x2581..=0x2588:  fill(x0, ex(y0, h, 8 - int(r - 0x2580)), x1, y1, color)
		case 0x2589..=0x258F:  fill(x0, y0, ex(x0, w, int(0x2590 - r)), y1, color)
		case 0x2590:           fill(ex(x0, w, 4), y0, x1, y1, color)
		case 0x2591..=0x2593:  fill(x0, y0, x1, y1, ui.alpha(color, f32(r - 0x2590) / 4))
		case 0x2594:           fill(x0, y0, x1, ex(y0, h, 1), color)
		case 0x2595:           fill(ex(x0, w, 7), y0, x1, y1, color)
		case: // quadrants: 1 upper left, 2 upper right, 4 lower left, 8 lower right
			QUAD := [10]u8{4, 8, 1, 1 | 4 | 8, 1 | 8, 1 | 2 | 4, 1 | 2 | 8, 2, 2 | 4, 2 | 4 | 8}
			q := QUAD[r - 0x2596]
			mx, my := ex(x0, w, 4), ex(y0, h, 4)
			if q & 1 != 0 do fill(x0, y0, mx, my, color)
			if q & 2 != 0 do fill(mx, y0, x1, my, color)
			if q & 4 != 0 do fill(x0, my, mx, y1, color)
			if q & 8 != 0 do fill(mx, my, x1, y1, color)
		}
		return true
	}

	t := max(math.round(s), 1) / s // a light line: one point, in whole pixels
	cx, cy := snap(x0 + w / 2 - t / 2), snap(y0 + h / 2 - t / 2) // where a light line starts
	i := int(r - 0x2500)
	arms := ARMS[i * 4:][:4]
	if arms[0] != '.' {
		// Each arm runs from its edge to the middle; a double one is two
		// light lines with a light line's gap between them.
		for a, k in arms {
			weight := int(a - '0')
			if weight == 0 do continue
			lines := [][2]f32{{-t, t}, {t, t}} if weight == 3 else [][2]f32{{-t / 2 * f32(weight - 1), t * f32(weight)}}
			for l in lines {
				off, th := l[0], l[1]
				switch k {
				case 0: fill(cx + off, y0, cx + off + th, cy + t, color)
				case 1: fill(cx, cy + off, x1, cy + off + th, color)
				case 2: fill(cx + off, cy, cx + off + th, y1, color)
				case 3: fill(x0, cy + off, cx + t, cy + off + th, color)
				}
			}
		}
		return true
	}
	switch r {
	case 0x2504..=0x250B, 0x254C..=0x254F: // dashed: 3, 4 or 2 dashes, across or down
		n := 3 if r <= 0x2507 else 4 if r <= 0x250B else 2
		j := int(r - 0x2504) if r <= 0x250B else int(r - 0x254C)
		th := t * f32(j % 2 + 1)
		down := (j / 2) % 2 == 1
		size := h if down else w
		for d in 0..<n {
			a := snap(f32(d) * size / f32(n) + size / f32(n) * 0.15)
			b := snap(f32(d + 1) * size / f32(n) - size / f32(n) * 0.15)
			if down do fill(cx - (th - t) / 2, y0 + a, cx - (th - t) / 2 + th, y0 + b, color)
			else do fill(x0 + a, cy - (th - t) / 2, x0 + b, cy - (th - t) / 2 + th, color)
		}
	case 0x256D..=0x2570: // arcs: the corner of a rounded box twice the cell, clipped to it
		k := int(r - 0x256D) // down right, down left, up left, up right
		right, down := k == 0 || k == 3, k <= 1
		box := ui.Rect{cx if right else cx + t - 2 * w, cy if down else cy + t - 2 * h, 2 * w, 2 * h}
		corners: [4]f32 // tl, tr, br, bl: the same order as the arcs
		corners[k] = w / 2
		ui.push_clip({x0, y0, w, h})
		ui.draw_box(box, {}, corners, t, color)
		ui.pop_clip()
	case 0x2571..=0x2573: // diagonals
		if r != 0x2572 do ui.draw_line({x0, y1}, {x1, y0}, t, color)
		if r != 0x2571 do ui.draw_line({x0, y0}, {x1, y1}, t, color)
	}
	return true
}
