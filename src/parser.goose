// The VT100/ANSI escape sequence state machine, after Paul Williams' DEC
// parser: Ground, Escape, Csi*, OscString. It decodes UTF-8 first and hands
// whole code points to the buffer, which knows nothing about escape
// sequences.

namespace parser;

import std;
import gfx;
import slice_pool;
import .buffer;
import .pty;

enum State {
    Ground,
    Escape,
    EscapeIntermediate,
    CsiEntry,
    CsiParam,
    CsiIntermediate,
    CsiIgnore,
    OscString,
    DcsPassthrough,
}

const MAX_PARAMS: i64 = 32;

struct Parser {
    state: State = State.Ground,
    params: i32[32] = [0; 32],
    // Whether the parameter at this slot was introduced by ':' rather than
    // ';'. SGR uses it to tell sub-parameters (38:2::r:g:b) from the plain
    // semicolon form, and to skip them as codes of their own.
    colon: bool[32] = [false; 32],
    nparams: i64 = 0,
    cur: i64 = 0,
    has_cur: bool = false,
    prefix: u8 = 0,
    inter: u8 = 0,
    osc: u8[32768] = [0; 32768],
    osc_len: i64 = 0,
    osc_esc: bool = false,
    title: u8[..128] = [],
    title_changed: bool = false,
    // Bytes the program asked for in a query (a capability reply). The window
    // loop writes them to that tab's PTY once this read is parsed.
    reply: u8[64] = [0; 64],
    reply_len: i64 = 0,
    // The decoded OSC 52 payload is written into the front of `osc` in place
    // (it is always shorter than the base64 that produced it) and handed to
    // the clipboard as soon as the sequence completes, before the next OSC
    // can reuse the buffer.
    clipboard_len: i64 = 0,
    clipboard_primary: bool = false,
    utf8: u8[4] = [0; 4],
    utf8_len: i64 = 0,
    utf8_need: i64 = 0,
}

fn reset_csi(p: Parser&) {
    p.nparams = 0;
    p.cur = 0;
    p.has_cur = false;
    p.prefix = 0;
    p.inter = 0;
}

fn push_param(p: Parser&, colon: bool) {
    if p.nparams < MAX_PARAMS {
        p.params[p.nparams] = p.cur as i32;
        p.colon[p.nparams] = colon;
        p.nparams += 1;
    }
    p.cur = 0;
    p.has_cur = false;
}

// A parameter, or `dflt` where it is absent; 0 also means the default for
// the movements and erasures that use this.
fn param(p: Parser&, i: i64, dflt: i64) -> i64 {
    if i >= p.nparams { return dflt; }
    let v = p.params[i] as i64;
    if v == 0 { return dflt; }
    return v;
}

fn param_raw(p: Parser&, i: i64) -> i64 {
    if i >= p.nparams { return 0; }
    return p.params[i];
}

fn feed(p: Parser&, t: buffer::Terminal&, pool: slice_pool<buffer::Cell>&, data: u8[:]) {
    for b in data {
        step(p, t, pool, b);
    }
}

fn step(p: Parser&, t: buffer::Terminal&, pool: slice_pool<buffer::Cell>&, b: u8) {
    match p.state {
        Ground => ground(p, t, pool, b),
        Escape => escape_state(p, t, pool, b),
        EscapeIntermediate => { p.state = State.Ground; },
        CsiEntry => csi_entry(p, t, pool, b),
        CsiParam => csi_param(p, t, pool, b),
        CsiIntermediate => { if b >= 0x40 && b <= 0x7e { dispatch(p, t, pool, b); } },
        CsiIgnore => { if b >= 0x40 && b <= 0x7e { p.state = State.Ground; } },
        OscString => osc_byte(p, t, b),
        DcsPassthrough => {
            if b == 0x1b {
                p.osc_esc = true;
            } else if p.osc_esc && b == '\\' {
                p.osc_esc = false;
                p.state = State.Ground;
            }
        },
    }
}

fn ground(p: Parser&, t: buffer::Terminal&, pool: slice_pool<buffer::Cell>&, b: u8) {
    if p.utf8_len > 0 {
        if b >= 0x80 && b <= 0xbf {
            if p.utf8_len < 4 { p.utf8[p.utf8_len] = b; }
            p.utf8_len += 1;
            if p.utf8_len == p.utf8_need {
                let cp = decode_utf8(p);
                p.utf8_len = 0;
                p.utf8_need = 0;
                buffer::put_char(t, pool, cp);
            }
            return;
        }
        p.utf8_len = 0;
        p.utf8_need = 0;
        buffer::put_char(t, pool, 0xFFFD);
        // The byte that broke the sequence starts a new one.
    }

    if b < 0x20 || b == 0x7f {
        control(p, t, pool, b);
        return;
    }
    if b < 0x80 {
        buffer::put_char(t, pool, b);
        return;
    }
    if b == 0x9b {
        reset_csi(p);
        p.state = State.CsiEntry;
        return;
    }
    if b == 0x9d {
        p.osc_len = 0;
        p.osc_esc = false;
        p.state = State.OscString;
        return;
    }
    if b >= 0xc2 && b <= 0xdf {
        p.utf8[0] = b;
        p.utf8_len = 1;
        p.utf8_need = 2;
    } else if b >= 0xe0 && b <= 0xef {
        p.utf8[0] = b;
        p.utf8_len = 1;
        p.utf8_need = 3;
    } else if b >= 0xf0 && b <= 0xf4 {
        p.utf8[0] = b;
        p.utf8_len = 1;
        p.utf8_need = 4;
    } else {
        buffer::put_char(t, pool, 0xFFFD);
    }
}

fn decode_utf8(p: Parser&) -> u32 {
    let len = p.utf8_len;
    if len == 2 {
        let cp = (((p.utf8[0] as u32) & 0x1f) << 6) | ((p.utf8[1] as u32) & 0x3f);
        if cp < 0x80 { return 0xFFFD; }
        return cp;
    }
    if len == 3 {
        let cp = (((p.utf8[0] as u32) & 0x0f) << 12) | (((p.utf8[1] as u32) & 0x3f) << 6) |
                 ((p.utf8[2] as u32) & 0x3f);
        if cp < 0x800 { return 0xFFFD; }
        if cp >= 0xd800 && cp <= 0xdfff { return 0xFFFD; }
        return cp;
    }
    if len == 4 {
        let cp = (((p.utf8[0] as u32) & 0x07) << 18) | (((p.utf8[1] as u32) & 0x3f) << 12) |
                 (((p.utf8[2] as u32) & 0x3f) << 6) | ((p.utf8[3] as u32) & 0x3f);
        if cp < 0x10000 || cp > 0x10ffff { return 0xFFFD; }
        return cp;
    }
    return 0xFFFD;
}

fn control(p: Parser&, t: buffer::Terminal&, pool: slice_pool<buffer::Cell>&, b: u8) {
    if b == 0x1b {
        reset_csi(p);
        p.state = State.Escape;
    } else if b == 0x0a || b == 0x0b || b == 0x0c {
        buffer::line_feed(t, pool);
    } else if b == 0x0d {
        buffer::carriage_return(t);
    } else if b == 0x08 {
        buffer::backspace(t);
    } else if b == 0x09 {
        buffer::tab_forward(t, 1);
    } else if b == 0x18 || b == 0x1a {
        p.state = State.Ground;
    }
    // BEL (0x07) and the other C0 controls are ignored.
}

fn escape_state(p: Parser&, t: buffer::Terminal&, pool: slice_pool<buffer::Cell>&, b: u8) {
    if b == '[' {
        reset_csi(p);
        p.state = State.CsiEntry;
    } else if b == ']' {
        p.osc_len = 0;
        p.osc_esc = false;
        p.state = State.OscString;
    } else if b == 'P' || b == '^' || b == '_' {
        p.state = State.DcsPassthrough;
    } else if b == '(' || b == ')' || b == '*' || b == '+' {
        p.state = State.EscapeIntermediate;
    } else {
        p.state = State.Ground;
        if b == '7' {
            buffer::save_cursor(t);
        } else if b == '8' {
            buffer::restore_cursor(t);
        } else if b == 'D' {
            buffer::line_feed(t, pool);
        } else if b == 'E' {
            buffer::carriage_return(t);
            buffer::line_feed(t, pool);
        } else if b == 'M' {
            buffer::reverse_index(t, pool);
        } else if b == 'c' {
            buffer::reset(t, pool);
        }
    }
}

fn csi_entry(p: Parser&, t: buffer::Terminal&, pool: slice_pool<buffer::Cell>&, b: u8) {
    if b >= '0' && b <= '9' {
        p.cur = b - '0';
        p.has_cur = true;
        p.state = State.CsiParam;
    } else if b == ';' {
        push_param(p, false);
        p.state = State.CsiParam;
    } else if b >= 0x3c && b <= 0x3f {
        p.prefix = b;
    } else if b >= 0x20 && b <= 0x2f {
        p.inter = b;
        p.state = State.CsiIntermediate;
    } else if b >= 0x40 && b <= 0x7e {
        dispatch(p, t, pool, b);
    } else if b == 0x1b {
        reset_csi(p);
        p.state = State.Escape;
    }
}

fn csi_param(p: Parser&, t: buffer::Terminal&, pool: slice_pool<buffer::Cell>&, b: u8) {
    if b >= '0' && b <= '9' {
        p.cur = p.cur * 10 + (b - '0');
        if p.cur > 65535 { p.cur = 65535; }
        p.has_cur = true;
    } else if b == ';' || b == ':' {
        push_param(p, b == ':');
    } else if b >= 0x20 && b <= 0x2f {
        p.inter = b;
        p.state = State.CsiIntermediate;
    } else if b >= 0x40 && b <= 0x7e {
        dispatch(p, t, pool, b);
    } else if b == 0x1b {
        reset_csi(p);
        p.state = State.Escape;
    }
}

fn dispatch(p: Parser&, t: buffer::Terminal&, pool: slice_pool<buffer::Cell>&, final: u8) {
    if p.has_cur || p.nparams == 0 { push_param(p, false); }
    let count = param(p, 0, 1);

    // A private marker (? < > =) or an intermediate byte makes this a
    // terminal-mode or device sequence, not SGR or a cursor movement.
    // Claude sends CSI > 4 ; 2 m for modifyOtherKeys; read as SGR that is
    // underline plus dim, which then sticks to everything after it.
    if p.prefix != 0 {
        if p.prefix == '?' && (final == 'h' || final == 'l') {
            set_modes(p, t, pool, final == 'h');
        } else if p.prefix == '>' && final == 'm' {
            set_other_keys(p, t);
        } else if final == 'u' {
            kitty_key(p, t);
        }
        p.state = State.Ground;
        return;
    }
    if p.inter != 0 {
        p.state = State.Ground;
        return;
    }

    if final == 'A' { buffer::cursor_up(t, count); }
    else if final == 'B' { buffer::cursor_down(t, count); }
    else if final == 'C' { buffer::cursor_right(t, count); }
    else if final == 'D' { buffer::cursor_left(t, count); }
    else if final == 'E' {
        buffer::cursor_down(t, count);
        buffer::carriage_return(t);
    } else if final == 'F' {
        buffer::cursor_up(t, count);
        buffer::carriage_return(t);
    } else if final == 'I' {
        buffer::tab_forward(t, count);
    } else if final == 'Z' {
        buffer::tab_backward(t, count);
    } else if final == 'G' || final == '`' {
        buffer::set_column(t, count - 1);
    } else if final == 'd' {
        buffer::set_row(t, count - 1);
    } else if final == 'H' || final == 'f' {
        let row = param(p, 0, 1);
        let col = param(p, 1, 1);
        buffer::set_position(t, row - 1, col - 1);
    } else if final == 'J' {
        buffer::erase_display(t, pool, param_raw(p, 0));
    } else if final == 'K' {
        buffer::erase_line(t, pool, param_raw(p, 0));
    } else if final == 'L' {
        buffer::insert_lines(t, pool, count);
    } else if final == 'M' {
        buffer::delete_lines(t, pool, count);
    } else if final == '@' {
        buffer::insert_chars(t, pool, count);
    } else if final == 'P' {
        buffer::delete_chars(t, pool, count);
    } else if final == 'X' {
        buffer::erase_chars(t, pool, count);
    } else if final == 'S' {
        buffer::scroll_up(t, pool, count);
    } else if final == 'T' {
        buffer::scroll_down(t, pool, count);
    } else if final == 'r' {
        let top = param(p, 0, 1);
        let bottom = param(p, 1, t.rows);
        buffer::set_scroll_region(t, top - 1, bottom - 1);
    } else if final == 'm' {
        sgr(p, t);
    } else if final == 'h' || final == 'l' {
        set_modes(p, t, pool, final == 'h');
    } else if final == 's' {
        buffer::save_cursor(t);
    } else if final == 'u' {
        buffer::restore_cursor(t);
    } else if final == 'n' {
        // Device status report. Programs that cannot get the window size any
        // other way ask for the cursor position (6) and use it to probe the
        // screen; 5 is the plain "terminal is OK" report.
        let m = param_raw(p, 0);
        if m == 6 {
            var out: u8[>..] = [];
            out.append("\x1b[");
            format(out, t.cur_y + 1);
            out.push(';');
            format(out, t.cur_x + 1);
            out.push('R');
            queue_reply(p, out);
        } else if m == 5 {
            queue_reply(p, "\x1b[0n");
        }
    } else if final == 't' {
        // Window operations: report the text area size in cells for 18.
        if param_raw(p, 0) == 18 {
            var out: u8[>..] = [];
            out.append("\x1b[8;");
            format(out, t.rows);
            out.push(';');
            format(out, t.cols);
            out.push('t');
            queue_reply(p, out);
        }
    } else if final == 'c' {
        // Primary device attributes. Programs use it to learn what the
        // terminal is, and ones that also look for the kitty keyboard
        // protocol use the answer as the sentinel that ends their probe: with
        // only the CSI ? u reply, the probe never completes and the program
        // decides the terminal cannot disambiguate its keys.
        queue_reply(p, "\x1b[?1;2c");
    }
    p.state = State.Ground;
}

// The kitty keyboard protocol, keyed on the CSI prefix: ? asks which flags are
// on, > pushes a level and < pops, and = changes them in place.
fn kitty_key(p: Parser&, t: buffer::Terminal&) {
    if p.prefix == '?' {
        // Report what is on now, so a program that asks after pushing sees
        // its own flags.
        var out: u8[>..] = [];
        for b in "\x1b[?" { out.push(b); }
        format(out, t.kitty_flags);
        out.push('u');
        queue_reply(p, out);
    } else if p.prefix == '>' {
        kitty_push(p, t);
    } else if p.prefix == '<' {
        kitty_pop(p, t);
    } else if p.prefix == '=' {
        kitty_set(p, t);
    }
}

const KITTY_STACK_MAX: i64 = 16;

// CSI > flags u: save the level in force and turn on `flags`. The default
// when it is omitted is zero, and a full stack evicts its oldest entry.
fn kitty_push(p: Parser&, t: buffer::Terminal&) {
    if t.kitty_depth >= KITTY_STACK_MAX {
        var i = 1;
        while i < KITTY_STACK_MAX {
            t.kitty_stack[i - 1] = t.kitty_stack[i];
            i++;
        }
        t.kitty_depth = KITTY_STACK_MAX - 1;
    }
    t.kitty_stack[t.kitty_depth] = t.kitty_flags;
    t.kitty_depth += 1;
    t.kitty_flags = clamp(param_raw(p, 0), 0, 31) as i32;
}

// CSI < number u: pop that many levels, one by default. Emptying the stack
// turns every enhancement off, as the protocol asks.
fn kitty_pop(p: Parser&, t: buffer::Terminal&) {
    var n = if p.nparams >= 1 && p.params[0] > 0 { p.params[0] as i64 } else { 1 };
    while n > 0 && t.kitty_depth > 0 {
        t.kitty_depth -= 1;
        t.kitty_flags = t.kitty_stack[t.kitty_depth];
        n--;
    }
    if t.kitty_depth == 0 { t.kitty_flags = 0; }
}

// CSI = flags ; mode u: 1 replaces the flags, 2 sets the given bits and 3
// clears them.
fn kitty_set(p: Parser&, t: buffer::Terminal&) {
    let flags = clamp(param_raw(p, 0), 0, 31) as i32;
    let mode = if p.nparams >= 2 { param_raw(p, 1) } else { 1 };
    if mode == 1 { t.kitty_flags = flags; }
    else if mode == 2 { t.kitty_flags = t.kitty_flags | flags; }
    else if mode == 3 { t.kitty_flags = t.kitty_flags & ~flags; }
}

fn set_other_keys(p: Parser&, t: buffer::Terminal&) {
    if param_raw(p, 0) != 4 { return; }
    // CSI > 4 ; level m. Level 0 turns it off, 1 lets the keys that normally
    // carry no modifier (Return) report one, and 2 reports modifiers for every
    // key. A missing level means xterm's default, 1.
    let level = if p.nparams >= 2 { param_raw(p, 1) } else { 1 };
    t.other_keys = clamp(level, 0, 2) as i32;
}

fn queue_reply(p: Parser&, bytes: const u8[:]) {
    for b in bytes {
        if p.reply_len < p.reply.len {
            p.reply[p.reply_len] = b;
            p.reply_len += 1;
        }
    }
}

fn set_modes(p: Parser&, t: buffer::Terminal&, pool: slice_pool<buffer::Cell>&, on: bool) {
    if p.prefix != '?' {
        if param_raw(p, 0) == 4 {
            buffer::set_mode_bit(t, buffer::MODE_INSERT, on);
        }
        return;
    }
    var i = 0;
    while i < p.nparams {
        let m = p.params[i] as i64;
        if m == 2004 {
            buffer::set_mode_bit(t, buffer::MODE_BRACKETED_PASTE, on);
        } else if m == 25 {
            buffer::set_mode_bit(t, buffer::MODE_CURSOR_VISIBLE, on);
        } else if m == 7 {
            buffer::set_mode_bit(t, buffer::MODE_WRAP, on);
        } else if m == 1 {
            // DECCKM. less and vim send smkx on startup and then read SS3
            // arrows; a CSI arrow is not bound there, so scrolling with the
            // arrow keys would do nothing.
            buffer::set_mode_bit(t, buffer::MODE_APP_CURSOR, on);
        } else if m == 1049 || m == 1047 || m == 47 {
            buffer::set_alt_screen(t, pool, on);
        } else if m == 1048 {
            if on { buffer::save_cursor(t); } else { buffer::restore_cursor(t); }
        } else if m == 1004 {
            buffer::set_mode_bit(t, buffer::MODE_FOCUS_EVENTS, on);
        } else if m == 1005 {
            buffer::set_mode_bit(t, buffer::MODE_MOUSE_UTF8, on);
        } else if m == 1006 {
            buffer::set_mode_bit(t, buffer::MODE_MOUSE_SGR, on);
        } else if m == 9 || m == 1000 || m == 1002 || m == 1003 {
            // The tracking levels are alternatives; turning one on replaces
            // whichever level was active before.
            if on { t.modes = t.modes & ~(buffer::MODE_MOUSE_X10 | buffer::MODE_MOUSE_BUTTON |
                                          buffer::MODE_MOUSE_DRAG | buffer::MODE_MOUSE_MOVE); }
            if m == 9 { buffer::set_mode_bit(t, buffer::MODE_MOUSE_X10, on); }
            else if m == 1000 { buffer::set_mode_bit(t, buffer::MODE_MOUSE_BUTTON, on); }
            else if m == 1002 { buffer::set_mode_bit(t, buffer::MODE_MOUSE_DRAG, on); }
            else if m == 1003 { buffer::set_mode_bit(t, buffer::MODE_MOUSE_MOVE, on); }
        }
        i++;
    }
}

fn sgr(p: Parser&, t: buffer::Terminal&) {
    var i = 0;
    while i < p.nparams {
        // A colon introduces a sub-parameter of the code before it (4:3 is a
        // curly underline, not an italic after an underline), so it is never
        // an SGR code in its own right. Codes that read sub-parameters below
        // consume them and jump past them.
        if i > 0 && p.colon[i - 1] { i += 1; continue; }
        let v = p.params[i] as i64;
        if v == 0 {
            t.fg = buffer::DEFAULT_FG;
            t.bg = buffer::DEFAULT_BG;
            t.attrs = 0;
        } else if v == 1 {
            t.attrs = t.attrs | buffer::ATTR_BOLD;
        } else if v == 2 {
            t.attrs = t.attrs | buffer::ATTR_DIM;
        } else if v == 3 {
            t.attrs = t.attrs | buffer::ATTR_ITALIC;
        } else if v == 4 {
            t.attrs = t.attrs | buffer::ATTR_UNDERLINE;
        } else if v == 7 {
            t.attrs = t.attrs | buffer::ATTR_INVERSE;
        } else if v == 21 || v == 22 {
            t.attrs = t.attrs & ~(buffer::ATTR_BOLD | buffer::ATTR_DIM);
        } else if v == 23 {
            t.attrs = t.attrs & ~buffer::ATTR_ITALIC;
        } else if v == 24 {
            t.attrs = t.attrs & ~buffer::ATTR_UNDERLINE;
        } else if v == 27 {
            t.attrs = t.attrs & ~buffer::ATTR_INVERSE;
        } else if v >= 30 && v <= 37 {
            t.fg = buffer::ansi_color(v - 30);
        } else if v == 39 {
            t.fg = buffer::DEFAULT_FG;
        } else if v >= 40 && v <= 47 {
            t.bg = buffer::ansi_color(v - 40);
        } else if v == 49 {
            t.bg = buffer::DEFAULT_BG;
        } else if v >= 90 && v <= 97 {
            t.fg = buffer::ansi_color(v - 90 + 8);
        } else if v >= 100 && v <= 107 {
            t.bg = buffer::ansi_color(v - 100 + 8);
        } else if v == 38 || v == 48 {
            var color = buffer::DEFAULT_FG;
            var used = 0;
            if i + 1 < p.nparams {
                let kind = p.params[i + 1] as i64;
                if kind == 5 && i + 2 < p.nparams {
                    color = buffer::color256(p.params[i + 2]);
                    used = 2;
                } else if kind == 2 && p.colon[i] && i + 5 < p.nparams {
                    // CSI 38:2:<colorspace>:r:g:b. The colour space is
                    // optional and usually empty, but it still takes a
                    // parameter, so the triple sits one slot later.
                    color = buffer::pack_color(p.params[i + 3],
                                               p.params[i + 4],
                                               p.params[i + 5]);
                    used = 5;
                } else if kind == 2 && i + 4 < p.nparams {
                    // CSI 38;2;r;g;b, or the colon form without a colour
                    // space (CSI 38:2:r:g:b).
                    color = buffer::pack_color(p.params[i + 2],
                                               p.params[i + 3],
                                               p.params[i + 4]);
                    used = 4;
                }
            }
            if v == 38 { t.fg = color; } else { t.bg = color; }
            i += used;
        }
        i++;
    }
}

fn osc_byte(p: Parser&, t: buffer::Terminal&, b: u8) {
    if b == 0x07 {
        osc_finish(p, t);
        p.state = State.Ground;
        return;
    }
    if p.osc_esc {
        if b == '\\' {
            osc_finish(p, t);
            p.state = State.Ground;
            return;
        }
        p.osc_esc = false;
    }
    if b == 0x1b {
        p.osc_esc = true;
        return;
    }
    if p.osc_len < 32767 {
        p.osc[p.osc_len] = b;
        p.osc_len += 1;
    }
}

// OSC 0/2 title, OSC 8 hyperlink, OSC 52 clipboard. Everything else is
// dropped; OSC 52 reads are not supported (a terminal should never let a
// program fetch the user's clipboard without a prompt).
fn osc_finish(p: Parser&, t: buffer::Terminal&) {
    if p.osc_len < 2 { return; }
    let code = p.osc[0];
    if (code == '0' || code == '2') && p.osc[1] == ';' {
        p.title.clear();
        var i = 2;
        while i < p.osc_len && p.title.len < 127 {
            p.title.push(p.osc[i]);
            i++;
        }
        p.title_changed = true;
        return;
    }
    if code == '8' && p.osc[1] == ';' {
        var sep = 2;
        while sep < p.osc_len && p.osc[sep] != ';' { sep++; }
        if sep >= p.osc_len { return; }
        buffer::set_link(t, p.osc[sep + 1..p.osc_len]);
        return;
    }
    if code == '5' && p.osc_len >= 3 && p.osc[1] == '2' &&
       p.osc[2] == ';' {
        var sep = 3;
        while sep < p.osc_len && p.osc[sep] != ';' { sep++; }
        if sep >= p.osc_len { return; }
        p.clipboard_primary = sep > 3 && p.osc[3] == 'p';
        if decode_osc52(p, sep + 1) && p.clipboard_len > 0 {
            let payload = p.osc[..p.clipboard_len];
            if p.clipboard_primary {
                pty::set_primary(payload);
            } else {
                gfx::set_clipboard(payload);
            }
        }
    }
}

fn b64_value(b: u8) -> i64 {
    if b >= 'A' && b <= 'Z' { return b - 'A'; }
    if b >= 'a' && b <= 'z' { return (b - 'a') as i64 + 26; }
    if b >= '0' && b <= '9' { return (b - '0') as i64 + 52; }
    if b == '+' { return 62; }
    if b == '/' { return 63; }
    return -1;
}

const CLIPBOARD_MAX: i64 = 16384;

fn decode_osc52(p: Parser&, start: i64) -> bool {
    p.clipboard_len = 0;
    var acc: i64 = 0;
    var bits: i64 = 0;
    var i = start;
    while i < p.osc_len {
        let b = p.osc[i];
        i++;
        if b == '=' { break; }
        if b == ' ' || b == '\n' || b == '\r' || b == '\t' { continue; }
        let v = b64_value(b);
        if v < 0 {
            p.clipboard_len = 0;
            return false;
        }
        acc = (acc << 6) | v;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            if p.clipboard_len >= CLIPBOARD_MAX {
                p.clipboard_len = 0;
                return false;
            }
            // Decoding in place: the write index stays behind the read index,
            // since four base64 bytes carry three decoded ones.
            p.osc[p.clipboard_len] = ((acc >> bits) & 255) as u8;
            p.clipboard_len += 1;
        }
    }
    return true;
}
