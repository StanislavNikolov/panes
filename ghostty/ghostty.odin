package ghostty

/*
Odin bindings for libghostty-vt 1.0.2, Ghostty's terminal emulation library:
the parts an app that hosts terminals needs. A terminal takes the bytes a
program writes and keeps the screen; a render state is a copy of what to draw;
the key encoder turns key presses into the bytes the program expects.

libghostty-vt.a is the macOS arm64 static library from the release's
XCFramework (release.files.ghostty.org/libghostty-vt/1.0.2), made with

	lipo libghostty-vt.a -thin arm64 -output libghostty-vt.a; strip -S libghostty-vt.a
	ar x libghostty-vt.a compiler_rt.o; nmedit -R dups.txt compiler_rt.o
	ar r libghostty-vt.a compiler_rt.o

where dups.txt names the nine helpers (___divti3, ___modti3, ___udivti3,
___umodti3, ___udivmodti4, ___floattidf, ___extendhfsf2, ___truncdfhf2,
___truncsfhf2) that Zig's compiler_rt and Odin's runtime both define. Made
local, ghostty keeps its copies and the link has one of each. The C headers
in the XCFramework are the reference for everything here.

Every `size` field of a struct must be set to size_of the struct before a get.
Allocator pointers can be nil: the library uses its own.
*/

foreign import lib "libghostty-vt.a"

Result :: enum i32 {
	Success        = 0,
	Out_Of_Memory  = -1,
	Invalid_Value  = -2,
	Out_Of_Space   = -3,
	No_Value       = -4,
	Io_Error       = -5,
	Limit_Exceeded = -6,
	Rejected       = -7,
	Unsupported    = -8,
}

String    :: struct { ptr: [^]u8, len: uint }
Buffer    :: struct { ptr: [^]u8, cap: uint, len: uint }
Rgb       :: struct { r, g, b: u8 }
Allocator :: struct { ctx: rawptr, vtable: rawptr }

Terminal     :: distinct rawptr
Render_State :: distinct rawptr
Row_Iterator :: distinct rawptr
Row_Cells    :: distinct rawptr
Key_Event    :: distinct rawptr
Key_Encoder  :: distinct rawptr
Mouse_Event   :: distinct rawptr
Mouse_Encoder :: distinct rawptr

Cursor_Style :: enum i32 { Bar, Block, Underline, Block_Hollow }

Style_Color :: struct {
	tag:   enum u8 { None, Palette, Rgb },
	value: struct #raw_union { palette: u8, rgb: Rgb },
}

// Bits 8 and up of the flags hold the underline kind (0 is none).
Style_Flag  :: enum u16 { Bold, Italic, Faint, Blink, Inverse, Invisible, Strikethrough, Overline }
Style_Flags :: bit_set[Style_Flag; u16]

Style :: struct {
	fg, bg, underline: Style_Color,
	flags:             Style_Flags,
	reserved:          u16,
}

underline :: proc "contextless" (s: Style) -> u16 { return transmute(u16)s.flags >> 8 & 0x7 }

// ---------------------------------------------------------------------------
// Terminal

// Values: Userdata a pointer, callbacks the proc itself, everything else a
// pointer to the value. nil restores the default.
Terminal_Option :: enum i32 {
	Invalid, Userdata, Write_Pty, Bell, Enquiry, Xtversion, Title_Changed, Size,
	Color_Scheme, Device_Attributes, Title, Pwd, Color_Foreground, Color_Background,
	Color_Cursor, Color_Palette, Kitty_Image_Storage_Limit, Kitty_Image_Medium_File,
	Kitty_Image_Medium_Temp_File, Kitty_Image_Medium_Shared_Mem, Apc_Max_Bytes,
	Apc_Max_Bytes_Kitty, Selection, Default_Cursor_Style, Default_Cursor_Blink,
	Glyph_Protocol, Pwd_Changed, Clipboard_Write, Scrollback_Max_Bytes,
	Scrollback_Max_Lines, Desktop_Notification, Progress_Report, Continuation_Max_Bytes,
	Title_Report, Mode_Default, Mode, Unknown_Sequence, Unknown_Max_Bytes, Terminfo_Name,
	Clipboard_Read, Clipboard_Write_Max_Bytes, Resize_Pull_Scrollback, Render_Hold,
	Semantic_Prompt, Reset, Xt_Checksum_Report, Xt_Checksum_Extension, Program_Status,
	Resize_Window,
}

Terminal_Data :: enum i32 {
	Invalid, Cols, Rows, Cursor_X, Cursor_Y, Cursor_Pending_Wrap, Active_Screen,
	Cursor_Visible, Kitty_Keyboard_Flags, Scrollbar, Cursor_Sgr_Style, Mouse_Tracking,
	Title, Pwd, Total_Rows, Scrollback_Rows, Width_Px, Height_Px, Color_Foreground,
	Color_Background, Color_Cursor, Color_Palette, Color_Foreground_Default,
	Color_Background_Default, Color_Cursor_Default, Color_Palette_Default,
	Kitty_Image_Storage_Limit, Kitty_Image_Medium_File, Kitty_Image_Medium_Temp_File,
	Kitty_Image_Medium_Shared_Mem, Kitty_Graphics, Selection, Viewport_Active,
	Vt_Processing_Error, Scrollback_Max_Bytes, Scrollback_Max_Lines,
	Continuation_Max_Bytes, Mode, Vt_Ground, Cursor_At_Prompt, Clipboard_Write_Max_Bytes,
	Mouse_Shape, Memory_Usage,
}

Screen :: enum i32 { Primary, Alternate }

Scroll_Viewport :: struct {
	tag:   enum i32 { Top, Bottom, Delta, Row, Delta_Prompt },
	value: struct #raw_union { delta: int, row: uint, delta_prompt: int, _: [2]u64 },
}

// Where the viewport is in the screen and its scrollback, in rows.
Scrollbar :: struct { total, offset, len: u64 }

// A mode number, with bit 15 set for ANSI modes rather than DEC private ones.
Mode :: distinct u16
mode :: proc "contextless" (value: u16, ansi := false) -> Mode { return Mode(value | u16(ansi) << 15) }

Mode_Config :: struct { mode: Mode, value: bool }

// Replies the terminal owes the program (to a status query, say): write them to the pty.
Write_Pty_Fn :: #type proc "c" (t: Terminal, userdata: rawptr, data: [^]u8, len: uint)

// ---------------------------------------------------------------------------
// Places and selections

// A cell, as the page that holds it. Good until the terminal next changes.
Grid_Ref :: struct { node: rawptr, x, y: u16 }

Point_Tag :: enum i32 { Active, Viewport, Screen, History }
Point_Coordinate :: struct { x: u16, y: u32 }
Point :: struct {
	tag:   Point_Tag,
	value: struct #raw_union { coordinate: Point_Coordinate, _: [2]u64 },
}

// Both ends included; start is where the drag began, so it may come after end.
Selection :: struct { start, end: Grid_Ref, rectangle: bool }

Surface_Position :: struct { x, y: f64 } // pixels from the surface's top left

// A gesture turns pointer events into selections: a drag selects cells, two
// clicks a word, three a line. Each event type is its own reusable object.
Selection_Gesture       :: distinct rawptr
Selection_Gesture_Event :: distinct rawptr

Gesture_Event_Type :: enum i32 { Press, Release, Drag, Autoscroll_Tick, Deep_Press }

Gesture_Event_Option :: enum i32 {
	Invalid, Ref, Position, Repeat_Distance, Time_Ns, Repeat_Interval_Ns,
	Word_Boundary_Codepoints, Behaviors, Rectangle, Geometry, Viewport,
}

Gesture_Data       :: enum i32 { Invalid, Click_Count, Dragged, Autoscroll, Behavior, Anchor }
Gesture_Autoscroll :: enum i32 { None, Up, Down }

// In surface pixels. screen_height is the whole surface's: a drag above or
// below it asks for autoscroll.
Gesture_Geometry :: struct { columns, cell_width, padding_left, screen_height: u32 }

// Search: a needle looked for in the active area and the scrollback of both
// screens, a bounded piece of work at a time. Matches are selections.
Search :: distinct rawptr

Search_Status :: enum i32 { Running, Feed_Required, Complete } // Feed_Required: search_feed, then tick again
Search_Scroll :: enum i32 { If_Needed, None } // what select_next and _prev do to the viewport

// Selected_Index counts from the newest match, at the bottom, up.
// Viewport_Matches: those on the pages under the viewport, as of the last feed.
Search_Data :: enum i32 {
	Invalid, Status, Needle, Total_Matches, Selected_Index, Selected_Match, Matches,
	Viewport_Matches, Select_Scroll,
}

// Needle: a ^String, copied; empty clears it. ASCII letters match either case.
Search_Option :: enum i32 { Invalid = 0, Needle = 1, Select_Scroll = 4 }

// ptr nil and cap 0 asks for the size: Out_Of_Space, with it in len.
Selection_Buffer :: struct { ptr: [^]Selection, cap, len: uint }

Formatter :: distinct rawptr

// Plain text by default; Unwrap and Trim both on give what Ghostty copies.
Formatter_Option :: enum i32 { Invalid, Emit, Unwrap, Trim, Selection, Extras }

// ---------------------------------------------------------------------------
// Render state

Dirty :: enum i32 { False, Partial, Full }

Render_Data :: enum i32 {
	Invalid, Cols, Rows, Dirty, Row_Iterator, Color_Background, Color_Foreground,
	Color_Cursor, Color_Cursor_Has_Value, Color_Palette, Cursor_Visual_Style,
	Cursor_Visible, Cursor_Blinking, Cursor_Password_Input, Cursor_Viewport_Has_Value,
	Cursor_Viewport_X, Cursor_Viewport_Y, Cursor_Viewport_Wide_Tail, Cursor, Colors,
	Overscan, Overscan_Request, Image_Iterator, Image_Placements_Generation,
}

Render_Option :: enum i32 { Invalid, Dirty, Overscan }

Row_Data :: enum i32 { Invalid, Dirty, Raw, Cells, Selection, Cells_Raw, Viewport_Y, Id }

// The selected columns of a row, both included. No_Value when none are.
Row_Selection :: struct { size: uint, start_x, end_x: u16 }

Cell_Data :: enum i32 {
	Invalid, Raw, Style, Graphemes_Len, Graphemes_Buf, Bg_Color, Fg_Color, Selected,
	Has_Styling, Graphemes_Utf8,
}

Render_Cursor :: struct {
	size:               uint,
	viewport_has_value: bool,
	viewport_x:         u16,
	viewport_y:         u16,
	wide_tail:          bool,
	visible:            bool,
	blinking:           bool,
	password_input:     bool,
	visual_style:       Cursor_Style,
}

Render_Colors :: struct {
	size:             uint,
	background:       Rgb,
	foreground:       Rgb,
	cursor:           Rgb,
	cursor_has_value: bool,
	palette:          [256]Rgb,
}

// ---------------------------------------------------------------------------
// Keys

Key_Action :: enum i32 { Release, Press, Repeat }

// Physical keys, by their place on a US layout.
Key :: enum i32 {
	Unidentified, Backquote, Backslash, Bracket_Left, Bracket_Right, Comma,
	Digit_0, Digit_1, Digit_2, Digit_3, Digit_4, Digit_5, Digit_6, Digit_7, Digit_8, Digit_9,
	Equal, Intl_Backslash, Intl_Ro, Intl_Yen,
	A, B, C, D, E, F, G, H, I, J, K, L, M, N, O, P, Q, R, S, T, U, V, W, X, Y, Z,
	Minus, Period, Quote, Semicolon, Slash, Alt_Left, Alt_Right, Backspace, Caps_Lock,
	Context_Menu, Control_Left, Control_Right, Enter, Meta_Left, Meta_Right, Shift_Left,
	Shift_Right, Space, Tab, Convert, Kana_Mode, Non_Convert, Delete, End, Help, Home,
	Insert, Page_Down, Page_Up, Arrow_Down, Arrow_Left, Arrow_Right, Arrow_Up, Num_Lock,
	Numpad_0, Numpad_1, Numpad_2, Numpad_3, Numpad_4, Numpad_5, Numpad_6, Numpad_7,
	Numpad_8, Numpad_9, Numpad_Add, Numpad_Backspace, Numpad_Clear, Numpad_Clear_Entry,
	Numpad_Comma, Numpad_Decimal, Numpad_Divide, Numpad_Enter, Numpad_Equal,
	Numpad_Memory_Add, Numpad_Memory_Clear, Numpad_Memory_Recall, Numpad_Memory_Store,
	Numpad_Memory_Subtract, Numpad_Multiply, Numpad_Paren_Left, Numpad_Paren_Right,
	Numpad_Subtract, Numpad_Separator, Numpad_Up, Numpad_Down, Numpad_Right, Numpad_Left,
	Numpad_Begin, Numpad_Home, Numpad_End, Numpad_Insert, Numpad_Delete, Numpad_Page_Up,
	Numpad_Page_Down, Escape,
	F1, F2, F3, F4, F5, F6, F7, F8, F9, F10, F11, F12, F13, F14, F15, F16, F17, F18, F19,
	F20, F21, F22, F23, F24, F25,
	Fn, Fn_Lock, Print_Screen, Scroll_Lock, Pause, Browser_Back, Browser_Favorites,
	Browser_Forward, Browser_Home, Browser_Refresh, Browser_Search, Browser_Stop, Eject,
	Launch_App_1, Launch_App_2, Launch_Mail, Media_Play_Pause, Media_Select, Media_Stop,
	Media_Track_Next, Media_Track_Previous, Power, Sleep, Audio_Volume_Down,
	Audio_Volume_Mute, Audio_Volume_Up, Wake_Up, Copy, Cut, Paste,
}

Mod  :: enum u16 { Shift, Ctrl, Alt, Super, Caps_Lock, Num_Lock, Shift_Side, Ctrl_Side, Alt_Side, Super_Side } // *_Side: the right-hand key
Mods :: bit_set[Mod; u16]

Key_Encoder_Option :: enum i32 {
	Invalid, Cursor_Key_Application, Keypad_Key_Application, Ignore_Keypad_With_Numlock,
	Alt_Esc_Prefix, Modify_Other_Keys_State_2, Kitty_Flags, Macos_Option_As_Alt,
	Backarrow_Key_Mode,
}

Mouse_Action :: enum i32 { Press, Release, Motion }
Mouse_Button :: enum i32 { Unknown, Left, Right, Middle, Four, Five, Six, Seven, Eight, Nine, Ten, Eleven } // Four, Five: the wheel up, down
Mouse_Position :: struct { x, y: f32 } // pixels from the surface's top left corner, padding included

Mouse_Encoder_Option :: enum i32 { Invalid, Event, Format, Size, Any_Button_Pressed, Track_Last_Cell }

// All in pixels.
Mouse_Encoder_Size :: struct {
	size: uint,
	screen_width, screen_height: u32,
	cell_width, cell_height: u32,
	padding_top, padding_bottom, padding_right, padding_left: u32,
}

// ---------------------------------------------------------------------------

@(default_calling_convention = "c", link_prefix = "ghostty_")
foreign lib {
	terminal_new             :: proc(allocator: ^Allocator, out: ^Terminal, cols, rows: u16) -> Result ---
	terminal_free            :: proc(t: Terminal) ---
	terminal_reset           :: proc(t: Terminal) ---
	terminal_resize          :: proc(t: Terminal, cols, rows: u16, cell_width_px, cell_height_px: u32) -> Result ---
	terminal_set             :: proc(t: Terminal, option: Terminal_Option, value: rawptr) -> Result ---
	terminal_get             :: proc(t: Terminal, data: Terminal_Data, out: rawptr) -> Result ---
	terminal_vt_write        :: proc(t: Terminal, data: [^]u8, len: uint) ---
	terminal_scroll_viewport :: proc(t: Terminal, behavior: Scroll_Viewport) -> Result ---
	terminal_grid_ref        :: proc(t: Terminal, point: Point, out: ^Grid_Ref) -> Result ---
	// No_Value when the cell is not in that coordinate system (scrolled out of the viewport, say).
	terminal_point_from_grid_ref :: proc(t: Terminal, ref: ^Grid_Ref, tag: Point_Tag, out: ^Point_Coordinate) -> Result ---

	// A search borrows its terminal; either can be freed first.
	search_new         :: proc(allocator: ^Allocator, out: ^Search, t: Terminal) -> Result ---
	search_free        :: proc(s: Search) ---
	search_feed        :: proc(s: Search) -> Result --- // reads the terminal: what changed, and the next piece of scrollback
	search_tick        :: proc(s: Search, out_status: ^Search_Status) -> Result --- // works on what was fed
	search_select_next :: proc(s: Search) -> Result --- // the next older match, wrapping; scrolls to it. No_Value: none
	search_select_prev :: proc(s: Search) -> Result --- // the next newer one
	search_set         :: proc(s: Search, option: Search_Option, value: rawptr) -> Result ---
	search_get         :: proc(s: Search, data: Search_Data, out: rawptr) -> Result ---

	// The selection a gesture makes is not the terminal's until it is set as
	// its Selection option. Release events never make one (No_Value).
	selection_gesture_new       :: proc(allocator: ^Allocator, out: ^Selection_Gesture) -> Result ---
	selection_gesture_free      :: proc(g: Selection_Gesture, t: Terminal) ---
	selection_gesture_reset     :: proc(g: Selection_Gesture, t: Terminal) ---
	selection_gesture_get       :: proc(g: Selection_Gesture, t: Terminal, data: Gesture_Data, out: rawptr) -> Result ---
	selection_gesture_event_new  :: proc(allocator: ^Allocator, out: ^Selection_Gesture_Event, type: Gesture_Event_Type) -> Result ---
	selection_gesture_event_free :: proc(e: Selection_Gesture_Event) ---
	selection_gesture_event_set  :: proc(e: Selection_Gesture_Event, option: Gesture_Event_Option, value: rawptr) -> Result ---
	selection_gesture_event      :: proc(g: Selection_Gesture, t: Terminal, e: Selection_Gesture_Event, out: ^Selection) -> Result ---

	formatter_terminal_new :: proc(allocator: ^Allocator, out: ^Formatter, t: Terminal) -> Result ---
	formatter_set          :: proc(f: Formatter, option: Formatter_Option, value: rawptr) -> Result ---
	// With buf nil, Out_Of_Space and the size it needs in out_written.
	formatter_format_buf   :: proc(f: Formatter, buf: [^]u8, buf_len: uint, out_written: ^uint) -> Result ---
	formatter_free         :: proc(f: Formatter) ---

	render_state_new    :: proc(allocator: ^Allocator, out: ^Render_State) -> Result ---
	render_state_free   :: proc(s: Render_State) ---
	render_state_update :: proc(s: Render_State, t: Terminal) -> Result ---
	render_state_get    :: proc(s: Render_State, data: Render_Data, out: rawptr) -> Result ---
	render_state_set    :: proc(s: Render_State, option: Render_Option, value: rawptr) -> Result ---
	render_state_clean  :: proc(s: Render_State) -> Result --- // every row read: nothing is dirty

	render_state_row_iterator_new  :: proc(allocator: ^Allocator, out: ^Row_Iterator) -> Result ---
	render_state_row_iterator_free :: proc(it: Row_Iterator) ---
	render_state_row_iterator_next :: proc(it: Row_Iterator) -> bool ---
	render_state_row_iterator_next_dirty :: proc(it: Row_Iterator, y: ^u16) -> bool --- // only the rows that changed
	render_state_row_get           :: proc(it: Row_Iterator, data: Row_Data, out: rawptr) -> Result ---

	render_state_row_cells_new    :: proc(allocator: ^Allocator, out: ^Row_Cells) -> Result ---
	render_state_row_cells_free   :: proc(cells: Row_Cells) ---
	render_state_row_cells_next   :: proc(cells: Row_Cells) -> bool ---
	render_state_row_cells_select :: proc(cells: Row_Cells, x: u16) -> Result ---
	render_state_row_cells_get    :: proc(cells: Row_Cells, data: Cell_Data, out: rawptr) -> Result ---

	key_event_new                   :: proc(allocator: ^Allocator, out: ^Key_Event) -> Result ---
	key_event_free                  :: proc(e: Key_Event) ---
	key_event_set_action            :: proc(e: Key_Event, action: Key_Action) -> Result ---
	key_event_set_key               :: proc(e: Key_Event, key: Key) -> Result ---
	key_event_set_mods              :: proc(e: Key_Event, mods: Mods) -> Result ---
	key_event_set_consumed_mods     :: proc(e: Key_Event, mods: Mods) -> Result ---
	key_event_set_composing         :: proc(e: Key_Event, composing: bool) -> Result ---
	key_event_set_utf8              :: proc(e: Key_Event, utf8: String) -> Result ---
	key_event_set_unshifted_codepoint :: proc(e: Key_Event, codepoint: u32) -> Result ---

	key_encoder_new               :: proc(allocator: ^Allocator, out: ^Key_Encoder) -> Result ---
	key_encoder_free              :: proc(enc: Key_Encoder) ---
	key_encoder_set               :: proc(enc: Key_Encoder, option: Key_Encoder_Option, value: rawptr) -> Result ---
	key_encoder_set_from_terminal :: proc(enc: Key_Encoder, t: Terminal) -> Result ---
	key_encoder_encode            :: proc(enc: Key_Encoder, e: Key_Event, buf: [^]u8, buf_len: uint, out_written: ^uint) -> Result ---

	// A mouse event as the program asked for it (tracking mode and format, set from the terminal).
	mouse_event_new                 :: proc(allocator: ^Allocator, out: ^Mouse_Event) -> Result ---
	mouse_event_set_action          :: proc(e: Mouse_Event, action: Mouse_Action) -> Result ---
	mouse_event_set_button          :: proc(e: Mouse_Event, button: Mouse_Button) -> Result ---
	mouse_event_set_mods            :: proc(e: Mouse_Event, mods: Mods) -> Result ---
	mouse_event_set_position        :: proc(e: Mouse_Event, pos: Mouse_Position) -> Result ---
	mouse_encoder_new               :: proc(allocator: ^Allocator, out: ^Mouse_Encoder) -> Result ---
	mouse_encoder_set               :: proc(enc: Mouse_Encoder, option: Mouse_Encoder_Option, value: rawptr) -> Result ---
	mouse_encoder_set_from_terminal :: proc(enc: Mouse_Encoder, t: Terminal) -> Result ---
	mouse_encoder_encode            :: proc(enc: Mouse_Encoder, e: Mouse_Event, buf: [^]u8, buf_len: uint, out_written: ^uint) -> Result ---

	// Makes pasted text safe to send (and brackets it if asked); data is changed in place.
	paste_encode  :: proc(data: [^]u8, data_len: uint, bracketed: bool, buf: [^]u8, buf_len: uint, out_written: ^uint) -> Result ---
	paste_is_safe :: proc(data: [^]u8, len: uint) -> bool ---
}
