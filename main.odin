package editor

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import rl "vendor:raylib"

// ============================================================
// Constants
// ============================================================
WINDOW_W  :: 1100
WINDOW_H  :: 750
FONT_SIZE :: 20
PAD_L     :: 60
PAD_T     :: 10
STATUS_H  :: 28
TAB_WIDTH :: 4

COL_BG       :: rl.Color{30, 30, 40, 255}
COL_GUTTER   :: rl.Color{40, 40, 55, 255}
COL_LINENUM  :: rl.Color{110, 110, 135, 255}
COL_TEXT     :: rl.Color{220, 220, 230, 255}
COL_CURSOR   :: rl.Color{255, 220, 100, 255}
COL_SEL      :: rl.Color{80, 100, 160, 180}
COL_STATUS   :: rl.Color{20, 20, 30, 255}
COL_PROMPT   :: rl.Color{15, 15, 25, 255}
COL_INFO     :: rl.Color{200, 200, 220, 255}
COL_MSG      :: rl.Color{180, 220, 180, 255}
COL_HELP     :: rl.Color{120, 120, 140, 255}
COL_PROMPT_T :: rl.Color{255, 255, 180, 255}

// ============================================================
// Undo/Redo operation
// ============================================================
OpKind :: enum { Insert, Delete }

Op :: struct {
	kind:              OpKind,
	pos:               int,    // rune index where the change happened
	text:              []rune, // heap-owned
	cursor_before:     int,
	cursor_after:      int,
	anchor_before:     int,
}

// ============================================================
// Editor state
// ============================================================
PromptMode :: enum { None, Open, SaveAs }

Editor :: struct {
	buffer:        [dynamic]rune,
	cursor:        int,
	anchor:        int, // -1 = no selection
	preferred_col: int,
	scroll_line:   int,

	filename: string,
	dirty:    bool,

	undo: [dynamic]Op,
	redo: [dynamic]Op,

	font:   rl.Font,
	char_w: f32,
	line_h: f32,

	prompt_mode:   PromptMode,
	prompt_text:   [dynamic]rune,
	prompt_cursor: int,

	message:       string,
	message_timer: f32,

	mouse_down: bool,
}

// ============================================================
// Selection helpers
// ============================================================
has_selection :: proc(ed: ^Editor) -> bool {
	return ed.anchor >= 0 && ed.anchor != ed.cursor
}

sel_range :: proc(ed: ^Editor) -> (lo, hi: int) {
	if ed.anchor < ed.cursor { return ed.anchor, ed.cursor }
	return ed.cursor, ed.anchor
}

clear_sel :: proc(ed: ^Editor) { ed.anchor = -1 }

begin_sel_if_needed :: proc(ed: ^Editor, extend: bool) {
	if extend && ed.anchor < 0 do ed.anchor = ed.cursor
	if !extend                 do clear_sel(ed)
}

// ============================================================
// Message bar
// ============================================================
set_message :: proc(ed: ^Editor, msg: string) {
	if ed.message != "" do delete(ed.message)
	ed.message       = strings.clone(msg)
	ed.message_timer = 3.0
}

// ============================================================
// Line utilities (work on rune indices)
// ============================================================
line_count :: proc(ed: ^Editor) -> int {
	n := 1
	for r in ed.buffer do if r == '\n' do n += 1
	return n
}

line_start :: proc(ed: ^Editor, line: int) -> int {
	if line <= 0 do return 0
	seen := 0
	for i := 0; i < len(ed.buffer); i += 1 {
		if ed.buffer[i] == '\n' {
			seen += 1
			if seen == line do return i + 1
		}
	}
	return len(ed.buffer)
}

line_end :: proc(ed: ^Editor, line: int) -> int {
	s := line_start(ed, line)
	for i := s; i < len(ed.buffer); i += 1 {
		if ed.buffer[i] == '\n' do return i
	}
	return len(ed.buffer)
}

pos_to_line_col :: proc(ed: ^Editor, pos: int) -> (line, col: int) {
	for i := 0; i < pos && i < len(ed.buffer); i += 1 {
		if ed.buffer[i] == '\n' { line += 1; col = 0 } else { col += 1 }
	}
	return
}

line_col_to_pos :: proc(ed: ^Editor, line, col: int) -> int {
	s := line_start(ed, line)
	e := line_end(ed, line)
	p := s + col
	if p > e do return e
	return p
}

// ============================================================
// Core buffer edits (record undo)
// ============================================================
record :: proc(ed: ^Editor, op: Op) {
	append(&ed.undo, op)
	for &r in ed.redo do delete(r.text)
	clear(&ed.redo)
}

raw_insert :: proc(ed: ^Editor, pos: int, runes: []rune) {
	old := len(ed.buffer)
	resize(&ed.buffer, old + len(runes))
	copy(ed.buffer[pos + len(runes):], ed.buffer[pos:old])
	for r, i in runes do ed.buffer[pos + i] = r
}

raw_delete :: proc(ed: ^Editor, lo, hi: int) -> []rune {
	removed := make([]rune, hi - lo)
	copy(removed, ed.buffer[lo:hi])
	copy(ed.buffer[lo:], ed.buffer[hi:])
	resize(&ed.buffer, len(ed.buffer) - (hi - lo))
	return removed
}

delete_selection :: proc(ed: ^Editor) -> bool {
	if !has_selection(ed) do return false
	lo, hi         := sel_range(ed)
	cb             := ed.cursor
	ab             := ed.anchor
	removed        := raw_delete(ed, lo, hi)
	ed.cursor      = lo
	clear_sel(ed)
	record(ed, Op{
		kind          = .Delete,
		pos           = lo,
		text          = removed,
		cursor_before = cb,
		cursor_after  = lo,
		anchor_before = ab,
	})
	ed.dirty = true
	return true
}

insert_text :: proc(ed: ^Editor, text: []rune) {
	if len(text) == 0 do return
	delete_selection(ed)
	cb   := ed.cursor
	kept := make([]rune, len(text))
	copy(kept, text)
	raw_insert(ed, ed.cursor, text)
	ed.cursor += len(text)
	record(ed, Op{
		kind          = .Insert,
		pos           = cb,
		text          = kept,
		cursor_before = cb,
		cursor_after  = ed.cursor,
		anchor_before = -1,
	})
	clear_sel(ed)
	ed.dirty = true
	update_preferred_col(ed)
}

insert_one :: proc(ed: ^Editor, r: rune) {
	arr := [1]rune{r}
	insert_text(ed, arr[:])
}

backspace :: proc(ed: ^Editor) {
	if delete_selection(ed) do return
	if ed.cursor == 0       do return
	cb         := ed.cursor
	removed    := raw_delete(ed, ed.cursor - 1, ed.cursor)
	ed.cursor  -= 1
	record(ed, Op{
		kind          = .Delete,
		pos           = ed.cursor,
		text          = removed,
		cursor_before = cb,
		cursor_after  = ed.cursor,
		anchor_before = -1,
	})
	ed.dirty = true
	update_preferred_col(ed)
}

delete_forward :: proc(ed: ^Editor) {
	if delete_selection(ed)          do return
	if ed.cursor >= len(ed.buffer)   do return
	cb      := ed.cursor
	removed := raw_delete(ed, ed.cursor, ed.cursor + 1)
	record(ed, Op{
		kind          = .Delete,
		pos           = ed.cursor,
		text          = removed,
		cursor_before = cb,
		cursor_after  = ed.cursor,
		anchor_before = -1,
	})
	ed.dirty = true
	update_preferred_col(ed)
}

// ============================================================
// Undo / Redo
// ============================================================
do_undo :: proc(ed: ^Editor) {
	if len(ed.undo) == 0 do return
	op := pop(&ed.undo)
	switch op.kind {
	case .Insert: raw_delete(ed, op.pos, op.pos + len(op.text))
	case .Delete: raw_insert(ed, op.pos, op.text)
	}
	ed.cursor = op.cursor_before
	ed.anchor = op.anchor_before
	append(&ed.redo, op)
	ed.dirty = true
	update_preferred_col(ed)
}

do_redo :: proc(ed: ^Editor) {
	if len(ed.redo) == 0 do return
	op := pop(&ed.redo)
	switch op.kind {
	case .Insert: raw_insert(ed, op.pos, op.text)
	case .Delete: raw_delete(ed, op.pos, op.pos + len(op.text))
	}
	ed.cursor = op.cursor_after
	ed.anchor = -1
	append(&ed.undo, op)
	ed.dirty = true
	update_preferred_col(ed)
}

// ============================================================
// Cursor movement
// ============================================================
update_preferred_col :: proc(ed: ^Editor) {
	_, c := pos_to_line_col(ed, ed.cursor)
	ed.preferred_col = c
}

move_left :: proc(ed: ^Editor, extend: bool) {
	if !extend && has_selection(ed) {
		lo, _     := sel_range(ed)
		ed.cursor = lo
		clear_sel(ed)
	} else {
		begin_sel_if_needed(ed, extend)
		if ed.cursor > 0 do ed.cursor -= 1
	}
	update_preferred_col(ed)
}

move_right :: proc(ed: ^Editor, extend: bool) {
	if !extend && has_selection(ed) {
		_, hi     := sel_range(ed)
		ed.cursor = hi
		clear_sel(ed)
	} else {
		begin_sel_if_needed(ed, extend)
		if ed.cursor < len(ed.buffer) do ed.cursor += 1
	}
	update_preferred_col(ed)
}

move_up :: proc(ed: ^Editor, extend: bool) {
	begin_sel_if_needed(ed, extend)
	line, _ := pos_to_line_col(ed, ed.cursor)
	if line == 0 { ed.cursor = 0 }
	else         { ed.cursor = line_col_to_pos(ed, line - 1, ed.preferred_col) }
}

move_down :: proc(ed: ^Editor, extend: bool) {
	begin_sel_if_needed(ed, extend)
	line, _ := pos_to_line_col(ed, ed.cursor)
	total   := line_count(ed)
	if line >= total - 1 { ed.cursor = len(ed.buffer) }
	else                 { ed.cursor = line_col_to_pos(ed, line + 1, ed.preferred_col) }
}

move_home :: proc(ed: ^Editor, extend: bool) {
	begin_sel_if_needed(ed, extend)
	line, _   := pos_to_line_col(ed, ed.cursor)
	ed.cursor = line_start(ed, line)
	update_preferred_col(ed)
}

move_end :: proc(ed: ^Editor, extend: bool) {
	begin_sel_if_needed(ed, extend)
	line, _   := pos_to_line_col(ed, ed.cursor)
	ed.cursor = line_end(ed, line)
	update_preferred_col(ed)
}

move_doc_start :: proc(ed: ^Editor, extend: bool) {
	begin_sel_if_needed(ed, extend)
	ed.cursor = 0
	update_preferred_col(ed)
}

move_doc_end :: proc(ed: ^Editor, extend: bool) {
	begin_sel_if_needed(ed, extend)
	ed.cursor = len(ed.buffer)
	update_preferred_col(ed)
}

// ============================================================
// File I/O
// ============================================================
load_file :: proc(ed: ^Editor, path: string) -> bool {
	data, ok := os.read_entire_file(path)
	if !ok {
		set_message(ed, fmt.tprintf("Open failed: %s", path))
		return false
	}
	defer delete(data)

	clear(&ed.buffer)
	s := string(data)
	for r in s do append(&ed.buffer, r)

	ed.cursor        = 0
	ed.anchor        = -1
	ed.scroll_line   = 0
	ed.preferred_col = 0

	if ed.filename != "" do delete(ed.filename)
	ed.filename = strings.clone(path)
	ed.dirty    = false

	for &op in ed.undo do delete(op.text)
	clear(&ed.undo)
	for &op in ed.redo do delete(op.text)
	clear(&ed.redo)

	set_message(ed, fmt.tprintf("Opened %s", path))
	return true
}

save_file :: proc(ed: ^Editor, path: string) -> bool {
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for r in ed.buffer do strings.write_rune(&sb, r)

	if !os.write_entire_file(path, sb.buf[:]) {
		set_message(ed, fmt.tprintf("Save failed: %s", path))
		return false
	}
	if ed.filename != path {
		if ed.filename != "" do delete(ed.filename)
		ed.filename = strings.clone(path)
	}
	ed.dirty = false
	set_message(ed, fmt.tprintf("Saved %s", path))
	return true
}

// ============================================================
// Clipboard
// ============================================================
copy_sel :: proc(ed: ^Editor) {
	if !has_selection(ed) do return
	lo, hi := sel_range(ed)
	sb     := strings.builder_make(context.temp_allocator)
	for r in ed.buffer[lo:hi] do strings.write_rune(&sb, r)
	rl.SetClipboardText(strings.clone_to_cstring(strings.to_string(sb), context.temp_allocator))
}

cut_sel :: proc(ed: ^Editor) {
	if !has_selection(ed) do return
	copy_sel(ed)
	delete_selection(ed)
}

paste :: proc(ed: ^Editor) {
	cs := rl.GetClipboardText()
	if cs == nil do return
	s  := string(cs)
	rs := make([dynamic]rune, context.temp_allocator)
	for r in s do append(&rs, r)
	insert_text(ed, rs[:])
}

// ============================================================
// Prompt (mini-buffer) for open / save-as
// ============================================================
start_prompt :: proc(ed: ^Editor, mode: PromptMode) {
	ed.prompt_mode = mode
	clear(&ed.prompt_text)
	if mode == .SaveAs && ed.filename != "" {
		for r in ed.filename do append(&ed.prompt_text, r)
	}
	ed.prompt_cursor = len(ed.prompt_text)
}

cancel_prompt :: proc(ed: ^Editor) {
	ed.prompt_mode   = .None
	clear(&ed.prompt_text)
	ed.prompt_cursor = 0
}

commit_prompt :: proc(ed: ^Editor) {
	if len(ed.prompt_text) == 0 { cancel_prompt(ed); return }
	sb := strings.builder_make(context.temp_allocator)
	for r in ed.prompt_text do strings.write_rune(&sb, r)
	path := strings.to_string(sb)
	switch ed.prompt_mode {
	case .Open:   load_file(ed, path)
	case .SaveAs: save_file(ed, path)
	case .None:
	}
	cancel_prompt(ed)
}

handle_prompt_input :: proc(ed: ^Editor) {
	for {
		ch := rl.GetCharPressed()
		if ch == 0 do break
		if ch >= 32 {
			inject_at(&ed.prompt_text, ed.prompt_cursor, rune(ch))
			ed.prompt_cursor += 1
		}
	}
	if rl.IsKeyPressed(.ENTER)  { commit_prompt(ed); return }
	if rl.IsKeyPressed(.ESCAPE) { cancel_prompt(ed); return }
	if key_repeat(.BACKSPACE) && ed.prompt_cursor > 0 {
		ordered_remove(&ed.prompt_text, ed.prompt_cursor - 1)
		ed.prompt_cursor -= 1
	}
	if key_repeat(.DELETE) && ed.prompt_cursor < len(ed.prompt_text) {
		ordered_remove(&ed.prompt_text, ed.prompt_cursor)
	}
	if key_repeat(.LEFT)  && ed.prompt_cursor > 0                   do ed.prompt_cursor -= 1
	if key_repeat(.RIGHT) && ed.prompt_cursor < len(ed.prompt_text) do ed.prompt_cursor += 1
	if rl.IsKeyPressed(.HOME) do ed.prompt_cursor = 0
	if rl.IsKeyPressed(.END)  do ed.prompt_cursor = len(ed.prompt_text)
}

// ============================================================
// Input
// ============================================================
key_repeat :: proc(k: rl.KeyboardKey) -> bool {
	return rl.IsKeyPressed(k) || rl.IsKeyPressedRepeat(k)
}

handle_input :: proc(ed: ^Editor) {
	if ed.prompt_mode != .None {
		handle_prompt_input(ed)
		return
	}

	ctrl  := rl.IsKeyDown(.LEFT_CONTROL) || rl.IsKeyDown(.RIGHT_CONTROL) ||
	         rl.IsKeyDown(.LEFT_SUPER)   || rl.IsKeyDown(.RIGHT_SUPER)
	shift := rl.IsKeyDown(.LEFT_SHIFT)   || rl.IsKeyDown(.RIGHT_SHIFT)

	// Text input
	for {
		ch := rl.GetCharPressed()
		if ch == 0 do break
		if ctrl    do continue
		insert_one(ed, rune(ch))
	}

	// Shortcuts
	if ctrl {
		if rl.IsKeyPressed(.S) {
			if shift || ed.filename == "" do start_prompt(ed, .SaveAs)
			else                          do save_file(ed, ed.filename)
			return
		}
		if rl.IsKeyPressed(.O) { start_prompt(ed, .Open); return }
		if rl.IsKeyPressed(.Z) {
			if shift do do_redo(ed)
			else     do do_undo(ed)
			ensure_visible(ed); return
		}
		if rl.IsKeyPressed(.Y) { do_redo(ed); ensure_visible(ed); return }
		if rl.IsKeyPressed(.A) {
			ed.anchor = 0
			ed.cursor = len(ed.buffer)
			return
		}
		if rl.IsKeyPressed(.C) { copy_sel(ed); return }
		if rl.IsKeyPressed(.X) { cut_sel(ed); ensure_visible(ed); return }
		if rl.IsKeyPressed(.V) { paste(ed);   ensure_visible(ed); return }
		if rl.IsKeyPressed(.D) { delete_forward(ed); return }
		if rl.IsKeyPressed(.HOME) { move_doc_start(ed, shift); ensure_visible(ed); return }
		if rl.IsKeyPressed(.END)  { move_doc_end(ed, shift);   ensure_visible(ed); return }
	}

	// Editing keys
	if key_repeat(.ENTER)     do insert_one(ed, '\n')
	if key_repeat(.TAB) {
		for _ in 0..<TAB_WIDTH do insert_one(ed, ' ')
	}
	if key_repeat(.BACKSPACE) do backspace(ed)
	if key_repeat(.DELETE)    do delete_forward(ed)

	// Movement
	if key_repeat(.LEFT)  do move_left (ed, shift)
	if key_repeat(.RIGHT) do move_right(ed, shift)
	if key_repeat(.UP)    do move_up   (ed, shift)
	if key_repeat(.DOWN)  do move_down (ed, shift)
	if key_repeat(.HOME)  do move_home (ed, shift)
	if key_repeat(.END)   do move_end  (ed, shift)

	// Mouse
	mp := rl.GetMousePosition()
	if rl.IsMouseButtonPressed(.LEFT) && mp.y < f32(rl.GetScreenHeight() - STATUS_H*2) {
		pos         := mouse_to_pos(ed, mp)
		ed.cursor    = pos
		ed.anchor    = pos
		ed.mouse_down = true
		update_preferred_col(ed)
	}
	if rl.IsMouseButtonDown(.LEFT) && ed.mouse_down {
		pos := mouse_to_pos(ed, mp)
		if pos != ed.cursor {
			ed.cursor = pos
			update_preferred_col(ed)
		}
	}
	if rl.IsMouseButtonReleased(.LEFT) {
		ed.mouse_down = false
		if ed.anchor == ed.cursor do clear_sel(ed)
	}

	// Wheel scroll
	wheel := rl.GetMouseWheelMove()
	if wheel != 0 {
		ed.scroll_line -= int(wheel * 3)
		clamp_scroll(ed)
	}

	// Page up/down
	vis := visible_lines(ed)
	if key_repeat(.PAGE_UP)   do for _ in 0..<vis do move_up(ed, shift)
	if key_repeat(.PAGE_DOWN) do for _ in 0..<vis do move_down(ed, shift)

	ensure_visible(ed)
}

// ============================================================
// Layout
// ============================================================
visible_lines :: proc(ed: ^Editor) -> int {
	h := f32(rl.GetScreenHeight()) - f32(PAD_T) - f32(STATUS_H * 2)
	return max(1, int(h / ed.line_h))
}

clamp_scroll :: proc(ed: ^Editor) {
	if ed.scroll_line < 0 do ed.scroll_line = 0
	max_s := line_count(ed) - 1
	if ed.scroll_line > max_s do ed.scroll_line = max_s
	if ed.scroll_line < 0     do ed.scroll_line = 0
}

ensure_visible :: proc(ed: ^Editor) {
	line, _ := pos_to_line_col(ed, ed.cursor)
	if line < ed.scroll_line do ed.scroll_line = line
	vis := visible_lines(ed)
	if line >= ed.scroll_line + vis do ed.scroll_line = line - vis + 1
	clamp_scroll(ed)
}

mouse_to_pos :: proc(ed: ^Editor, mp: rl.Vector2) -> int {
	ry := mp.y - f32(PAD_T)
	if ry < 0 do ry = 0
	line := ed.scroll_line + int(ry / ed.line_h)
	total := line_count(ed)
	if line >= total do line = total - 1
	if line < 0      do line = 0

	rx := mp.x - f32(PAD_L)
	col := 0
	if rx > 0 do col = int(rx / ed.char_w + 0.5)
	return line_col_to_pos(ed, line, col)
}

// ============================================================
// Rendering
// ============================================================
draw :: proc(ed: ^Editor) {
	rl.BeginDrawing()
	defer rl.EndDrawing()
	rl.ClearBackground(COL_BG)

	sw  := i32(rl.GetScreenWidth())
	sh  := i32(rl.GetScreenHeight())
	vis := visible_lines(ed)
	tot := line_count(ed)

	// Gutter
	rl.DrawRectangle(0, 0, PAD_L - 8, sh, COL_GUTTER)

	sel_lo, sel_hi := 0, 0
	if has_selection(ed) do sel_lo, sel_hi = sel_range(ed)

	li  := ed.scroll_line
	ri  := line_start(ed, li)
	for row in 0..<vis {
		if li >= tot do break
		y  := f32(PAD_T) + f32(row) * ed.line_h
		le := line_end(ed, li)

		// Line number
		num := fmt.ctprintf("%d", li + 1)
		rl.DrawTextEx(ed.font, num, {6, y}, f32(FONT_SIZE), 0, COL_LINENUM)

		// Selection highlight
		if has_selection(ed) && sel_lo < sel_hi {
			a := max(sel_lo, ri)
			b := min(sel_hi, le)
			if b > a {
				x := f32(PAD_L) + f32(a - ri) * ed.char_w
				w := f32(b - a) * ed.char_w
				rl.DrawRectangleRec({x, y, w, ed.line_h}, COL_SEL)
			}
			// Selection crosses this line's \n — draw a small marker past EOL
			if sel_lo <= le && sel_hi > le && ri <= le {
				cend := le - ri
				if sel_lo > ri do cend = le - ri
				x := f32(PAD_L) + f32(cend) * ed.char_w
				rl.DrawRectangleRec({x, y, ed.char_w * 0.5, ed.line_h}, COL_SEL)
			}
		}

		// Text
		if le > ri {
			sb := strings.builder_make(context.temp_allocator)
			for r in ed.buffer[ri:le] do strings.write_rune(&sb, r)
			cs := strings.clone_to_cstring(strings.to_string(sb), context.temp_allocator)
			rl.DrawTextEx(ed.font, cs, {f32(PAD_L), y}, f32(FONT_SIZE), 0, COL_TEXT)
		}

		// Cursor
		if ed.cursor >= ri && ed.cursor <= le {
			col := ed.cursor - ri
			cx  := f32(PAD_L) + f32(col) * ed.char_w
			rl.DrawRectangleRec({cx, y, 2, ed.line_h}, COL_CURSOR)
		}

		li += 1
		ri  = le + 1
	}

	// Status bar
	rl.DrawRectangle(0, sh - STATUS_H*2, sw, STATUS_H, COL_STATUS)
	name  := ed.filename == "" ? "[No Name]" : ed.filename
	mark  := ed.dirty ? " *" : ""
	cl, cc := pos_to_line_col(ed, ed.cursor)
	status := fmt.ctprintf("%s%s  |  Ln %d, Col %d  |  %d lines  |  %d runes",
		name, mark, cl + 1, cc + 1, tot, len(ed.buffer))
	rl.DrawTextEx(ed.font, status, {8, f32(sh - STATUS_H*2 + 4)}, f32(FONT_SIZE - 4), 0, COL_INFO)

	// Prompt / message line
	rl.DrawRectangle(0, sh - STATUS_H, sw, STATUS_H, COL_PROMPT)
	if ed.prompt_mode != .None {
		label := ed.prompt_mode == .Open ? "Open: " : "Save as: "
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, label)
		for r in ed.prompt_text do strings.write_rune(&sb, r)
		cs := strings.clone_to_cstring(strings.to_string(sb), context.temp_allocator)
		rl.DrawTextEx(ed.font, cs, {8, f32(sh - STATUS_H + 4)}, f32(FONT_SIZE - 4), 0, COL_PROMPT_T)
		// caret in prompt
		lc  := strings.clone_to_cstring(label, context.temp_allocator)
		lw  := rl.MeasureTextEx(ed.font, lc, f32(FONT_SIZE - 4), 0).x
		pcw := rl.MeasureTextEx(ed.font, "M", f32(FONT_SIZE - 4), 0).x
		pcx := 8 + lw + f32(ed.prompt_cursor) * pcw
		rl.DrawRectangleRec({pcx, f32(sh - STATUS_H + 4), 2, f32(FONT_SIZE - 4) + 2}, COL_CURSOR)
	} else if ed.message != "" && ed.message_timer > 0 {
		rl.DrawTextEx(ed.font, strings.clone_to_cstring(ed.message, context.temp_allocator),
			{8, f32(sh - STATUS_H + 4)}, f32(FONT_SIZE - 4), 0, COL_MSG)
	} else {
		help : cstring = "Ctrl+S save  Ctrl+Shift+S save-as  Ctrl+O open  Ctrl+Z undo  Ctrl+Y redo  Ctrl+A all  Ctrl+C/X/V clip  Ctrl+D del"
		rl.DrawTextEx(ed.font, help, {8, f32(sh - STATUS_H + 4)}, f32(FONT_SIZE - 4), 0, COL_HELP)
	}

	free_all(context.temp_allocator)
}

// ============================================================
// Font setup — tries system monospace, falls back to default
// ============================================================
build_codepoints :: proc() -> [dynamic]c.int {
	cps := make([dynamic]c.int)
	for r in i32(32)..=i32(126)     do append(&cps, c.int(r)) // ASCII
	for r in i32(0xA0)..=i32(0xFF)  do append(&cps, c.int(r)) // Latin-1
	for r in i32(0x3000)..=i32(0x303F) do append(&cps, c.int(r)) // CJK sym
	for r in i32(0x3040)..=i32(0x309F) do append(&cps, c.int(r)) // Hiragana
	for r in i32(0x30A0)..=i32(0x30FF) do append(&cps, c.int(r)) // Katakana
	for r in i32(0xFF00)..=i32(0xFFEF) do append(&cps, c.int(r)) // Halfwidth/Fullwidth
	return cps
}

load_font :: proc() -> rl.Font {
	cps := build_codepoints()
	defer delete(cps)

	candidates := []cstring{
		"/System/Library/Fonts/Menlo.ttc",
		"/System/Library/Fonts/SFNSMono.ttf",
		"/Library/Fonts/Menlo.ttc",
		"/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
		"/usr/share/fonts/TTF/DejaVuSansMono.ttf",
		"C:/Windows/Fonts/consola.ttf",
	}
	for path in candidates {
		f := rl.LoadFontEx(path, FONT_SIZE, raw_data(cps), c.int(len(cps)))
		if f.baseSize > 0 && f.texture.id != 0 do return f
	}
	return rl.GetFontDefault()
}

// ============================================================
// Main
// ============================================================
main :: proc() {
	rl.SetConfigFlags({.WINDOW_RESIZABLE, .VSYNC_HINT})
	rl.InitWindow(WINDOW_W, WINDOW_H, "Odin Editor")
	rl.SetTargetFPS(60)
	rl.SetExitKey(.KEY_NULL)
	defer rl.CloseWindow()

	ed: Editor
	ed.anchor = -1
	ed.font   = load_font()
	rl.SetTextureFilter(ed.font.texture, .BILINEAR)

	mw := rl.MeasureTextEx(ed.font, "M", f32(FONT_SIZE), 0)
	ed.char_w = mw.x
	ed.line_h = f32(FONT_SIZE) + 4

	defer {
		delete(ed.buffer)
		for &op in ed.undo do delete(op.text)
		delete(ed.undo)
		for &op in ed.redo do delete(op.text)
		delete(ed.redo)
		if ed.filename != "" do delete(ed.filename)
		if ed.message  != "" do delete(ed.message)
		delete(ed.prompt_text)
	}

	if len(os.args) > 1 do load_file(&ed, os.args[1])

	for !rl.WindowShouldClose() {
		handle_input(&ed)
		if ed.message_timer > 0 do ed.message_timer -= rl.GetFrameTime()
		draw(&ed)
	}
}
