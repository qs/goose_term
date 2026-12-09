// Keyboard translation: gfx events to the byte sequences a VT100 terminal
// sends, and clipboard text to a bracketed or plain paste.

namespace input;

import std;
import gfx;

const ESC: u8 = 27;

fn push_text(out: u8[>..]&, cp: u32) {
    push_utf8(out, cp);
}

fn modifier(mods: i32) -> i64 {
    var m = 1;
    if (mods & gfx::MOD_SHIFT) != 0 { m += 1; }
    if (mods & gfx::MOD_ALT) != 0 { m += 2; }
    if (mods & gfx::MOD_CTRL) != 0 { m += 4; }
    if (mods & gfx::MOD_GUI) != 0 { m += 8; }
    m
}

// The kitty keyboard protocol's "disambiguate escape codes" flag. A program
// turns it on with CSI > 1 u (Claude Code pushes 5, which adds alternate
// keys), and then Enter with any modifier is reported as CSI 13 ; mod u.
const KITTY_DISAMBIGUATE: i32 = 1;

// SDL scancodes of the keys that carry a modifier and nothing else, plus the
// two locks. No terminal sends bytes for them. Their SDL keycodes are above
// U+10FFFF, so without this a bare Alt press escapes as ESC followed by a
// replacement character, which a shell shows as <ffffffff>.
fn is_modifier(scancode: i32) -> bool {
    if scancode >= 224 && scancode <= 231 { return true; }  // Ctrl, Shift, Alt, GUI
    if scancode == 57 { return true; }                      // Caps Lock
    if scancode == 83 { return true; }                      // Num Lock
    return false;
}

// The un-shifted code point of a key. The kitty protocol always reports the
// lower-case letter, so Ctrl+Shift+A is 97, never 65.
fn unshifted(keycode: i32) -> i32 {
    if keycode >= 'A' && keycode <= 'Z' { return keycode + 32; }
    return keycode;
}

// A key in the kitty protocol's form: CSI code ; modifier u. The code is the
// key's own code point: 13 for Enter, 9 for Tab, 127 for Backspace, 27 for
// Escape, and the character itself for a key that produces one.
fn csi_u(out: u8[>..]&, key: i64, mods: i32) {
    out.push(ESC);
    out.push('[');
    format(out, key);
    let m = modifier(mods);
    if m > 1 {
        out.push(';');
        format(out, m);
    }
    out.push('u');
}

fn arrow(out: u8[>..]&, final: u8, mods: i32, app_cursor: bool) {
    let m = modifier(mods);
    out.push(ESC);
    // DECCKM: a full-screen program that sent smkx (CSI ? 1 h) reads SS3
    // arrows, and does not bind the CSI form at all.
    if m == 1 && app_cursor {
        out.push('O');
        out.push(final);
        return;
    }
    out.push('[');
    if m == 1 {
        out.push(final);
    } else {
        out.push('1');
        out.push(';');
        format(out, m);
        out.push(final);
    }
}

fn home_end(out: u8[>..]&, final: u8, mods: i32, app_cursor: bool) {
    let m = modifier(mods);
    out.push(ESC);
    // Home and End follow the cursor keys into SS3 in application mode; that
    // is the \EOH / \EOF their terminfo entries name.
    if m == 1 && app_cursor {
        out.push('O');
        out.push(final);
        return;
    }
    out.push('[');
    if m > 1 {
        out.push('1');
        out.push(';');
        format(out, m);
    }
    out.push(final);
}

// xterm's modifyOtherKeys form for a key that carries modifiers:
// CSI 27 ; modifier ; key ~. It is how Enter keeps its Shift and Ctrl apart
// from a bare Return, which is what a multi-line prompt needs.
fn modified(out: u8[>..]&, key: i64, mods: i32) {
    out.push(ESC);
    out.push('[');
    out.push('2');
    out.push('7');
    out.push(';');
    format(out, modifier(mods));
    out.push(';');
    format(out, key);
    out.push('~');
}

fn tilde(out: u8[>..]&, code: i64, mods: i32) {
    let m = modifier(mods);
    out.push(ESC);
    out.push('[');
    format(out, code);
    if m > 1 {
        out.push(';');
        format(out, m);
    }
    out.push('~');
}

fn function_key(out: u8[>..]&, n: i64, mods: i32) {
    let m = modifier(mods);
    out.push(ESC);
    if n <= 4 {
        if m == 1 {
            out.push('O');
            out.push('P' + (n - 1) as u8);
        } else {
            out.push('[');
            out.push('1');
            out.push(';');
            format(out, m);
            out.push('P' + (n - 1) as u8);
        }
        return;
    }
    var code = 0;
    if n == 5 { code = 15; }
    else if n == 6 { code = 17; }
    else if n == 7 { code = 18; }
    else if n == 8 { code = 19; }
    else if n == 9 { code = 20; }
    else if n == 10 { code = 21; }
    else if n == 11 { code = 23; }
    else if n == 12 { code = 24; }
    if code != 0 {
        out.push('[');
        format(out, code);
        if m > 1 {
            out.push(';');
            format(out, m);
        }
        out.push('~');
    }
}

// Translate one key event. False when the key is ordinary typing, which the
// EVENT_TEXT events already carry. `other_keys` is the program's
// modifyOtherKeys level, `app_cursor` its DECCKM state and `kitty` its kitty
// keyboard flags, so Enter and the cursor keys follow whatever the program
// asked for.
fn encode_key(out: u8[>..]&, scancode: i32, keycode: i32, mods: i32,
              other_keys: i32, app_cursor: bool, kitty: i32) -> bool {
    // A modifier or a lock on its own is not text and not a key sequence.
    if is_modifier(scancode) { return true; }

    let name = gfx::key_name(scancode);
    let ctrl = (mods & gfx::MOD_CTRL) != 0;
    let shift = (mods & gfx::MOD_SHIFT) != 0;
    let alt = (mods & gfx::MOD_ALT) != 0;
    let disambiguate = (kitty & KITTY_DISAMBIGUATE) != 0;
    let any_mod = (mods & (gfx::MOD_SHIFT | gfx::MOD_CTRL | gfx::MOD_ALT |
                           gfx::MOD_GUI)) != 0;

    if name == "Up" { arrow(out, 'A', mods, app_cursor); return true; }
    if name == "Down" { arrow(out, 'B', mods, app_cursor); return true; }
    if name == "Right" { arrow(out, 'C', mods, app_cursor); return true; }
    if name == "Left" { arrow(out, 'D', mods, app_cursor); return true; }
    if name == "Home" { home_end(out, 'H', mods, app_cursor); return true; }
    if name == "End" { home_end(out, 'F', mods, app_cursor); return true; }
    if name == "Insert" { tilde(out, 2, mods); return true; }
    if name == "Delete" { tilde(out, 3, mods); return true; }
    if name == "PageUp" { tilde(out, 5, mods); return true; }
    if name == "PageDown" { tilde(out, 6, mods); return true; }
    if name == "Return" || name == "Enter" {
        if disambiguate && any_mod {
            // Shift+Enter and Ctrl+Enter are their own keys under the kitty
            // protocol; this is what a multi-line prompt listens for.
            csi_u(out, 13, mods);
        } else if other_keys >= 1 && any_mod {
            modified(out, 13, mods);
        } else if alt {
            // Meta+Enter is the spelling that predates modifyOtherKeys, and
            // the one readline-era programs expect from Alt.
            out.push(ESC);
            out.push(13);
        } else {
            out.push(13);
        }
        return true;
    }
    if name == "Backspace" {
        // A bare Backspace stays 0x7f even under the kitty protocol, so a
        // program that died without popping its flags cannot lock the user
        // out of the shell.
        if disambiguate && any_mod { csi_u(out, 127, mods); return true; }
        if alt { out.push(ESC); }
        // Legacy Ctrl+Backspace is ^H, not DEL: that is the byte readline and
        // the shell's word-delete bindings read.
        if ctrl { out.push(8); } else { out.push(127); }
        return true;
    }
    if name == "Tab" {
        if disambiguate && any_mod { csi_u(out, 9, mods); return true; }
        if shift {
            if alt { out.push(ESC); }
            out.push(ESC);
            out.push('[');
            out.push('Z');
        } else {
            if alt { out.push(ESC); }
            out.push(9);
        }
        return true;
    }
    if name == "Escape" {
        if disambiguate { csi_u(out, 27, mods); return true; }
        if alt { out.push(ESC); }
        out.push(ESC);
        return true;
    }
    if name == "Space" && ctrl && !disambiguate { out.push(0); return true; }

    var fnum = 0;
    if name.len == 2 && name[0] == 'F' && name[1] >= '1' && name[1] <= '9' {
        fnum = name[1] - '0';
    } else if name == "F10" { fnum = 10; }
    else if name == "F11" { fnum = 11; }
    else if name == "F12" { fnum = 12; }
    if fnum > 0 { function_key(out, fnum, mods); return true; }

    if ctrl {
        if disambiguate && keycode >= 32 && keycode <= 0x10FFFF {
            // Ctrl+I stops being Tab, and Ctrl+C reaches the program as a key
            // instead of a signal, exactly as the protocol specifies.
            csi_u(out, unshifted(keycode), mods);
            return true;
        }
        var ch = -1;
        if keycode >= 64 && keycode <= 95 { ch = keycode - 64; }
        else if keycode >= 97 && keycode <= 122 { ch = keycode - 96; }
        else if keycode == 32 { ch = 0; }
        else if keycode == 63 { ch = 127; }
        // The digits and the slash, whose control bytes the VT100 table left
        // out of the letters' range: ^2 NUL, ^3 ESC, ^4..^7 FS..US, ^8 DEL
        // and ^/ US, the same byte as ^_.
        else if keycode == 50 { ch = 0; }
        else if keycode >= 51 && keycode <= 55 { ch = keycode - 51 + 27; }
        else if keycode == 56 { ch = 127; }
        else if keycode == 47 { ch = 31; }
        if ch >= 0 {
            if alt { out.push(ESC); }
            out.push(ch as u8);
            return true;
        }
    }
    // Only a key that really is a character may be sent as one: the SDL
    // keycodes of the non-text keys (0x40000000 and up) would otherwise be
    // clamped to U+FFFD and arrive as garbage.
    if alt && keycode >= 32 && keycode <= 0x10FFFF {
        if disambiguate { csi_u(out, unshifted(keycode), mods); return true; }
        out.push(ESC);
        push_text(out, keycode as u32);
        return true;
    }
    return false;
}

// Mouse reporting. `button` is 0/1/2 for left/middle/right, or 64/65 for the
// wheel; `motion` adds the protocol's motion bit and `release` selects the
// release form. SGR (1006) is unambiguous for release; the legacy X10 form
// reports button 3 on release.
fn encode_mouse(out: u8[>..]&, button: i64, col: i64, row: i64, release: bool,
                motion: bool, mods: i32, sgr: bool, utf8: bool) {
    var b = button;
    if motion { b += 32; }
    var modbits: i64 = 0;
    if (mods & gfx::MOD_SHIFT) != 0 { modbits += 4; }
    if (mods & gfx::MOD_ALT) != 0 { modbits += 8; }
    if (mods & gfx::MOD_CTRL) != 0 { modbits += 16; }
    b += modbits;
    let x = max(col + 1, 1);
    let y = max(row + 1, 1);

    if sgr {
        out.push(ESC);
        out.push('[');
        out.push('<');
        format(out, b);
        out.push(';');
        format(out, x);
        out.push(';');
        format(out, y);
        if release { out.push('m'); } else { out.push('M'); }
        return;
    }

    out.push(ESC);
    out.push('[');
    out.push('M');
    if release { b = 3 + modbits; }
    out.push((32 + b) as u8);
    if utf8 {
        push_utf8(out, 32 + x);
        push_utf8(out, 32 + y);
    } else {
        out.push((32 + min(x, 223)) as u8);
        out.push((32 + min(y, 223)) as u8);
    }
}

fn focus(out: u8[>..]&, gained: bool) {
    out.push(ESC);
    out.push('[');
    if gained { out.push('I'); } else { out.push('O'); }
}

// Clipboard text as keystrokes. Newlines become carriage returns, and in
// bracketed paste mode the text is wrapped as the shell expects. Everything
// else a terminal treats as a control — C0, DEL, ESC — is dropped: a paste is
// text, and a clipboard that could smuggle ESC through it could drive the
// shell, or fake the end-of-paste marker.
fn paste(out: u8[>..]&, text: const u8[:], bracketed: bool) {
    if bracketed {
        out.push(ESC); out.push('['); out.push('2'); out.push('0'); out.push('0'); out.push('~');
    }
    for b in text {
        if b == 10 {
            out.push(13);
        } else if b == 9 || (b >= 32 && b != 127) {
            out.push(b);
        }
    }
    if bracketed {
        out.push(ESC); out.push('['); out.push('2'); out.push('0'); out.push('1'); out.push('~');
    }
}
