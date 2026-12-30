// textedit.h - the launcher's text boxes: caret, selection, mouse, clipboard, undo (1.9.2; before, text could only be
// added / deleted at the end - Noku 2026-12-14). Included by main.cpp after the drawing helpers.
// The boxes are drawn every frame; each paint stores where its characters are (g_boxes), so the mouse / key handlers
// need no device context.
#pragma once

struct Field { std::wstring* value; size_t max; bool code; };
static Field g_focus = { nullptr, 0, false };
static bool g_caret_on = true;

struct EdLine { size_t a, b; std::vector<int> x; };            // characters [a, b), x[i] = right edge of character a+i in px
struct EdBox { RECT r, in; std::wstring* v; size_t max; bool code, multi; int lh, top, left; std::vector<EdLine> ln; HFONT f; std::wstring laid; };
// (laid = the text the lines were measured for: keys / clicks that come before the next paint re-measure, see ed_fresh)
static std::vector<EdBox> g_boxes;                             // this frame's boxes (cleared together with g_hits)
struct EdUndo { std::wstring t; size_t cur; };
static struct {
    std::wstring* v = nullptr;
    size_t cur = 0, anc = 0, seen = 0;                         // caret, other end of the selection, size after our last change
    int scroll = 0, hscroll = 0, goal_x = -1;
    bool follow = true, drag = false, typing = false;
    DWORD click_t = 0; POINT click_p = { -100, -100 };
    std::vector<EdUndo> undo;
} g_ed;

static void ed_changed();                                      // main.cpp: save what belongs to the field
static bool ed_char_ok(wchar_t& ch);                           // main.cpp: what may be typed into the focused field

// the focus is set in many places; a new field (or text changed by a button) -> caret at its end
static void ed_sync() {
    if (g_ed.v != g_focus.value) {
        g_ed.v = g_focus.value; g_ed.undo.clear(); g_ed.typing = false;
        g_ed.scroll = g_ed.hscroll = 0; g_ed.drag = false; g_ed.seen = (size_t)-1;
    }
    if (g_ed.v && g_ed.v->size() != g_ed.seen) { g_ed.cur = g_ed.anc = g_ed.seen = g_ed.v->size(); g_ed.follow = true; g_ed.goal_x = -1; }
    if (g_ed.v) { g_ed.cur = std::min(g_ed.cur, g_ed.v->size()); g_ed.anc = std::min(g_ed.anc, g_ed.v->size()); }   // (never past the end)
}
static size_t ed_lo() { return std::min(g_ed.cur, g_ed.anc); }
static size_t ed_hi() { return std::max(g_ed.cur, g_ed.anc); }
static size_t ed_prev(const std::wstring& s, size_t p) { if (!p) return 0; p--; if (p && IS_LOW_SURROGATE(s[p]) && IS_HIGH_SURROGATE(s[p - 1])) p--; return p; }
static size_t ed_next(const std::wstring& s, size_t p) { if (p >= s.size()) return s.size(); p++; if (p < s.size() && IS_LOW_SURROGATE(s[p]) && IS_HIGH_SURROGATE(s[p - 1])) p++; return p; }
static bool ed_word(wchar_t c) { return iswalnum(c) || c == L'_' || c == L'\'' || c >= 0xC0; }
static size_t ed_word_left(const std::wstring& s, size_t p) { while (p && !ed_word(s[p - 1])) p--; while (p && ed_word(s[p - 1])) p--; return p; }
static size_t ed_word_right(const std::wstring& s, size_t p) { while (p < s.size() && ed_word(s[p])) p++; while (p < s.size() && !ed_word(s[p])) p++; return p; }
static void ed_move(size_t p, bool keep) { g_ed.cur = p; if (!keep) g_ed.anc = p; g_ed.follow = g_caret_on = true; g_ed.goal_x = -1; g_ed.typing = false; }

static void ed_replace(size_t a, size_t b, const std::wstring& t, bool typing = false) {
    if (!(typing && g_ed.typing)) {                            // (typed letters in a row = one undo step)
        g_ed.undo.push_back({ *g_ed.v, g_ed.cur });
        if (g_ed.undo.size() > 100) g_ed.undo.erase(g_ed.undo.begin());
    }
    g_ed.v->replace(a, b - a, t);
    g_ed.seen = g_ed.v->size();
    ed_move(a + t.size(), false);
    g_ed.typing = typing;
    ed_changed();
}
static void ed_insert(std::wstring t, bool typing = false) {
    size_t room = g_focus.max - std::min(g_focus.max, g_ed.v->size() - (ed_hi() - ed_lo()));
    if (t.size() > room) { t.resize(room); if (!t.empty() && IS_HIGH_SURROGATE(t.back())) t.pop_back(); }
    if (t.empty()) return;
    ed_replace(ed_lo(), ed_hi(), t, typing);
}

// ------------------------------------------------------------------ layout + drawing
static void ed_layout(EdBox& b, HFONT f) {
    b.f = f; b.laid = *b.v; b.ln.clear();
    SelectObject(g_dc, f);
    TEXTMETRICW tm; GetTextMetricsW(g_dc, &tm);
    b.lh = tm.tmHeight + tm.tmExternalLeading;
    const std::wstring& s = *b.v;
    int w = std::max(20, (int)(b.in.right - b.in.left - S(2)));
    size_t p = 0;
    for (;;) {
        size_t e = b.multi ? s.find(L'\n', p) : std::wstring::npos;
        if (e == std::wstring::npos) e = s.size();
        do {                                                   // one paragraph -> its wrapped lines
            EdLine l; l.a = p; l.b = e;
            l.x.resize(e - p);
            if (e > p) {
                int fit = 0; SIZE sz;
                GetTextExtentExPointW(g_dc, s.c_str() + p, (int)(e - p), w, b.multi ? &fit : nullptr, l.x.data(), &sz);
                if (b.multi && fit < (int)(e - p)) {
                    size_t q = p + std::max(1, fit), c = q;
                    if (s[c] == L' ') c++;                     // (the space at the break hangs over the edge)
                    else { while (c > p && s[c - 1] != L' ') c--; if (c == p) { c = q; if (IS_LOW_SURROGATE(s[c]) && c > p + 1) c--; } }
                    // GetTextExtentExPoint fills only the characters that fit
                    l.b = c; l.x.resize(c - p);
                    if ((int)(c - p) > fit) { SIZE z; for (size_t i = fit; i < c - p; i++) { GetTextExtentPoint32W(g_dc, s.c_str() + p, (int)(i + 1), &z); l.x[i] = z.cx; } }
                }
            }
            p = l.b;
            b.ln.push_back(std::move(l));
        } while (p < e);
        if (e >= s.size()) break;
        p = e + 1;
    }
    // (a text that ends exactly at a wrap: the caret stays at the end of that line)
}
static size_t ed_line_of(const EdBox& b, size_t p) { size_t i = b.ln.size() - 1; while (i && b.ln[i].a > p) i--; return i; }
static int ed_x(const EdLine& l, size_t p) { return p <= l.a || l.x.empty() ? 0 : l.x[std::min(p, l.b) - l.a - 1]; }
static size_t ed_pos_in(const EdBox& b, size_t li, int x) {
    const EdLine& l = b.ln[li];
    size_t p = l.a;
    for (size_t i = 0; i < l.x.size(); i++) { int x0 = i ? l.x[i - 1] : 0; if (x < (x0 + l.x[i]) / 2) break; p = l.a + i + 1; }
    if (p == l.b && li + 1 < b.ln.size() && b.ln[li + 1].a == p && p > l.a) p = ed_prev(*b.v, p);   // (end of a wrapped line = start of the next one)
    if (p > l.a && p < b.v->size() && IS_LOW_SURROGATE((*b.v)[p]) && IS_HIGH_SURROGATE((*b.v)[p - 1])) p--;
    return p;
}
static size_t ed_pos_at(const EdBox& b, POINT m) {
    int li = b.multi ? (int)floor((m.y - b.top) / (double)std::max(1, b.lh)) : 0;
    if (li < 0) return 0;
    if (li >= (int)b.ln.size()) return b.v->size();
    return ed_pos_in(b, (size_t)li, m.x - b.left);
}
// draws the text of a box, scrolled so the caret is visible after it moved
static void ed_draw(const RECT& r, const RECT& in, std::wstring* v, size_t max, bool code, bool multi, HFONT f) {
    ed_sync();
    bool focused = g_focus.value == v;
    EdBox b = { r, in, v, max, code, multi, 0, 0, 0, {}, f, {} };
    ed_layout(b, f);
    int ih = in.bottom - in.top, iw = in.right - in.left, th = (int)b.ln.size() * b.lh;
    b.left = in.left;
    size_t cl = focused ? ed_line_of(b, g_ed.cur) : 0;
    int cx = focused ? ed_x(b.ln[cl], g_ed.cur) : 0;
    if (multi) {
        int sc = 0;
        if (focused) {
            if (g_ed.follow) g_ed.scroll = std::max((int)(cl + 1) * b.lh - ih, std::min((int)cl * b.lh, g_ed.scroll));
            g_ed.scroll = sc = std::max(0, std::min(std::max(0, th - ih), g_ed.scroll));
        }
        b.top = in.top - sc;
    } else {
        b.top = (r.top + r.bottom - b.lh) / 2;
        if (focused) {
            int tw = b.ln[0].x.empty() ? 0 : b.ln[0].x.back();
            if (g_ed.follow) g_ed.hscroll = std::max(cx + S(3) - iw, std::min(cx, g_ed.hscroll));
            g_ed.hscroll = std::max(0, std::min(std::max(0, tw + S(3) - iw), g_ed.hscroll));
            b.left -= g_ed.hscroll;
        }
    }
    if (focused) g_ed.follow = false;
    int saved = SaveDC(g_dc);
    IntersectClipRect(g_dc, in.left, multi ? in.top : r.top, in.right, multi ? in.bottom : r.bottom);
    SelectObject(g_dc, f);
    SetBkMode(g_dc, TRANSPARENT);
    for (size_t i = 0; i < b.ln.size(); i++) {
        const EdLine& l = b.ln[i];
        int y = b.top + (int)i * b.lh;
        if (y + b.lh <= r.top || y >= r.bottom) continue;
        if (focused && ed_hi() > ed_lo() && ed_lo() <= l.b && ed_hi() > l.a) {
            int x0 = ed_x(l, std::max(ed_lo(), l.a)), x1 = ed_x(l, std::min(ed_hi(), l.b));
            if (ed_hi() > l.b && l.b < v->size() && (*v)[l.b] == L'\n') x1 += S(5);      // (the line break is selected, too)
            if (x1 > x0) fill({ b.left + x0, y, b.left + x1, y + b.lh }, mix(C_BG, accent(), 0.4));
        }
        SelectObject(g_dc, f);
        SetTextColor(g_dc, C_TEXT);
        if (l.b > l.a) {                                       // (at the measured places: Wine draws a plain TextOut narrower than it measures)
            std::vector<int> dx(l.x);
            for (size_t k = dx.size() - 1; k > 0; k--) dx[k] -= dx[k - 1];
            ExtTextOutW(g_dc, b.left, y, 0, nullptr, v->c_str() + l.a, (UINT)(l.b - l.a), dx.data());
        }
    }
    if (focused && g_caret_on) { int y = b.top + (int)cl * b.lh; fill({ b.left + cx, y, b.left + cx + S(2), y + b.lh }, accent()); }
    RestoreDC(g_dc, saved);
    g_boxes.push_back(std::move(b));
}

// ------------------------------------------------------------------ mouse + keys
// 1.9.6: the lines come from the last paint, but WM_PAINT waits until the queue is empty - several keys in a row
// (fast typing, key repeat, a paste and then End / Home / arrows) used the OLD lines: End after Backspace put the
// caret past the end and the next letter threw std::out_of_range = the launcher closed. Measure again when the text
// is not the one the lines were made for.
static EdBox* ed_fresh(EdBox* b) {
    if (!b || b->laid == *b->v) return b;
    HDC dc = GetDC(g_wnd), keep = g_dc;
    g_dc = dc;
    int saved = SaveDC(dc);
    ed_layout(*b, b->f);
    RestoreDC(dc, saved);
    g_dc = keep;
    ReleaseDC(g_wnd, dc);
    return b;
}
static EdBox* ed_box_at_mouse() {                              // (only when no button lies on top of it)
    for (int i = (int)g_hits.size() - 1; i >= 0; i--) if (hover(g_hits[i].r)) {
        for (auto& b : g_boxes) if (EqualRect(&b.r, &g_hits[i].r)) return ed_fresh(&b);
        return nullptr;
    }
    return nullptr;
}
static EdBox* ed_box() { for (auto& b : g_boxes) if (b.v == g_focus.value) return ed_fresh(&b); return nullptr; }
static void ed_mouse_down() {
    EdBox* b = ed_box_at_mouse();
    if (!b) return;
    bool was = g_focus.value == b->v;
    g_focus = { b->v, b->max, b->code };
    g_capture = -1;
    ed_sync();
    size_t p = ed_pos_at(*b, g_mouse);
    DWORD t = GetTickCount();
    bool dbl = was && t - g_ed.click_t < GetDoubleClickTime() && abs(g_mouse.x - g_ed.click_p.x) < S(5) && abs(g_mouse.y - g_ed.click_p.y) < S(5);
    g_ed.click_t = dbl ? 0 : t; g_ed.click_p = g_mouse;
    if (dbl) {
        size_t a = p, e = p;
        while (a && ed_word((*b->v)[a - 1])) a--;
        while (e < b->v->size() && ed_word((*b->v)[e])) e++;
        ed_move(a, false); ed_move(e, true);
    } else { ed_move(p, was && (GetKeyState(VK_SHIFT) & 0x8000)); g_ed.drag = true; }
}
static void ed_mouse_move() { if (!g_ed.drag) return; if (EdBox* b = ed_box()) if (b->v == g_ed.v) ed_move(ed_pos_at(*b, g_mouse), true); }
static bool ed_wheel(int delta) {
    EdBox* b = ed_box_at_mouse();
    if (!b || !b->multi || b->v != g_focus.value) return false;
    g_ed.scroll -= delta * b->lh * 2 / WHEEL_DELTA;            // (limited when it is drawn)
    return true;
}
static void ed_paste() {
    std::wstring t = clipboard_text(), o;
    if (g_focus.code) { t = extract_code(t); if (!t.empty()) { g_ed.anc = 0; g_ed.cur = g_ed.v->size(); } }   // a pasted code replaces the old one
    EdBox* b = ed_box();
    for (wchar_t ch : t) {
        if (b && !b->multi && (ch == L'\n' || ch == L'\t')) ch = L' ';
        if (ch == L'\t') ch = L' ';
        if (ch >= 32 || ch == L'\n') o += g_focus.code ? (wchar_t)towupper(ch) : ch;
    }
    if (b && !b->multi) while (!o.empty() && o.back() == L' ') o.pop_back();
    ed_insert(o);
}
static bool ed_key(WPARAM k) {                                 // true = used
    if (!g_focus.value) return false;
    ed_sync();
    bool shift = GetKeyState(VK_SHIFT) & 0x8000, alt = GetKeyState(VK_MENU) & 0x8000, ctrl = (GetKeyState(VK_CONTROL) & 0x8000) && !alt;
    if (alt) return false;                                     // (AltGr = Ctrl + Alt: types characters)
    const std::wstring& s = *g_ed.v;
    EdBox* b = ed_box();
    bool sel = g_ed.cur != g_ed.anc;
    if (k == VK_INSERT && (shift || ctrl)) k = shift ? 'V' : 'C', ctrl = true;
    if (k == VK_DELETE && shift && sel) k = 'X', ctrl = true;
    if (ctrl) switch (k) {
    case 'A': g_ed.anc = 0; g_ed.cur = s.size(); g_caret_on = true; return true;
    case 'C': if (sel) copy_text(s.substr(ed_lo(), ed_hi() - ed_lo())); return true;
    case 'X': if (sel) { copy_text(s.substr(ed_lo(), ed_hi() - ed_lo())); ed_replace(ed_lo(), ed_hi(), L""); } return true;
    case 'V': ed_paste(); return true;
    case 'Z': if (!g_ed.undo.empty()) {
            EdUndo u = g_ed.undo.back(); g_ed.undo.pop_back();
            *g_ed.v = u.t; g_ed.seen = u.t.size(); ed_move(std::min(u.cur, u.t.size()), false); ed_changed();
        } return true;
    }
    switch (k) {
    case VK_LEFT: ed_move(ctrl ? ed_word_left(s, g_ed.cur) : sel && !shift ? ed_lo() : ed_prev(s, g_ed.cur), shift); return true;
    case VK_RIGHT: ed_move(ctrl ? ed_word_right(s, g_ed.cur) : sel && !shift ? ed_hi() : ed_next(s, g_ed.cur), shift); return true;
    case VK_HOME: case VK_END: {
        bool home = k == VK_HOME;
        if (ctrl || !b) { ed_move(home ? 0 : s.size(), shift); return true; }
        size_t li = ed_line_of(*b, g_ed.cur);
        size_t e = b->ln[li].b;
        if (!home && li + 1 < b->ln.size() && b->ln[li + 1].a == e) e = ed_prev(s, e);
        ed_move(home ? b->ln[li].a : e, shift); return true;
    }
    case VK_UP: case VK_DOWN: case VK_PRIOR: case VK_NEXT: {
        if (!b || !b->multi) return false;
        int step = k == VK_UP ? -1 : k == VK_DOWN ? 1 : std::max(1, (int)(b->in.bottom - b->in.top) / std::max(1, b->lh) - 1) * (k == VK_PRIOR ? -1 : 1);
        int li = (int)ed_line_of(*b, g_ed.cur), x = g_ed.goal_x >= 0 ? g_ed.goal_x : ed_x(b->ln[li], g_ed.cur), n = li + step;
        ed_move(n < 0 ? 0 : n >= (int)b->ln.size() ? s.size() : ed_pos_in(*b, (size_t)n, x), shift);
        g_ed.goal_x = x;                                       // (keeps its column over short lines)
        return true;
    }
    case VK_BACK:
        if (sel) ed_replace(ed_lo(), ed_hi(), L"");
        else if (g_ed.cur) ed_replace(ctrl ? ed_word_left(s, g_ed.cur) : ed_prev(s, g_ed.cur), g_ed.cur, L"");
        return true;
    case VK_DELETE:
        if (sel) ed_replace(ed_lo(), ed_hi(), L"");
        else if (g_ed.cur < s.size()) ed_replace(g_ed.cur, ctrl ? ed_word_right(s, g_ed.cur) : ed_next(s, g_ed.cur), L"");
        return true;
    case VK_RETURN: if (b && b->multi) { ed_insert(L"\n"); return true; } return false;
    }
    return false;
}
static void ed_type(wchar_t ch) {
    if (ch < 32 || ch == 127) return;                          // (Backspace, Ctrl + letter: ed_key)
    ed_sync();
    if (ed_char_ok(ch)) ed_insert(std::wstring(1, ch), true);
}
