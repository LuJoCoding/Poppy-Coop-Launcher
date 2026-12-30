// PoppyCoop Launcher 3 - system side: settings, chapters, Steam lookup, install, config, game process.
#pragma once
#ifndef UNICODE
#define UNICODE
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <shlobj.h>
#include <tlhelp32.h>
#include <iphlpapi.h>
#include <icmpapi.h>
#include <winhttp.h>
#include <string>
#include <vector>
#include <algorithm>
#include <memory>
#include <unordered_map>
#include <cwctype>
#include <random>
#include <cmath>

#ifndef MOD_VERSION
#define MOD_VERSION L"0.0.0"
#endif
#define LAUNCHER_VERSION L"1.9.2"   // the release (update check); MOD_VERSION = the embedded mod scripts
// Online features that need the poppycoop-api worker (tools/api-worker): automatic crash reports and the
// friends system. Off until the worker is deployed - then build with FEATURE_ONLINE 1 (or -DFEATURE_ONLINE=1).
#ifndef FEATURE_ONLINE
#define FEATURE_ONLINE 1
#endif

static const wchar_t* RELAY_URL = L"wss://poppycoop-relay.poppycoopnet.workers.dev";

// ------------------------------------------------------------------ resources (see launcher.rc)
enum {
    RES_DWMAPI = 101, RES_UE4SS = 102, RES_UE4SS_INI = 103, RES_MODS_TXT = 104, RES_CONSOLE = 105,
    RES_KEYBINDS = 106, RES_JSB = 107, RES_UEHELPERS = 108, RES_NET = 109, RES_MAIN = 110, RES_WORLD = 111,
    RES_COLORS = 112, RES_ENABLED = 113, RES_EXTRA = 114,
    // Chapter 5 (Unreal 5.6, MushyMeow): its own script, a newer UE4SS + proxy + settings, and AOB signatures
    RES_CH5 = 115, RES_UE4SS_56 = 116, RES_UE4SS_INI_56 = 117, RES_DWMAPI_56 = 118, RES_SIG_FIRST = 119,   // 119-123 signatures
    RES_CH3 = 124,      // Chapter 3 world sync script (coop_ch3.lua)
    RES_MAP3 = 125,     // Chapter 3 map picture (coop_map3.lua: baked colour maps, explored floor plan as fallback)
    RES_FIG3 = 126,     // Chapter 3 friend figure (coop_fig3.lua: Chapter-2-style toy figure with the GrabPack)
    RES_CH5W = 128,     // Chapter 5 world sync core (coop_ch5w.lua: doors, power, puzzle parts, carried things)
    RES_BOSS3 = 127     // 1.8.8: Chapter 3 shared monsters (coop_boss3.lua: teddy statue, Miss Delight, CatNap fight)
    // 130+: Chapter 3 baked map pictures (mod/maps3, listed by build.sh in build/maps3_res.h)
};
#include "build/maps3_res.h"

static bool load_res(int id, const void** data, DWORD* size) {
    HRSRC r = FindResourceW(nullptr, MAKEINTRESOURCEW(id), MAKEINTRESOURCEW(10));
    if (!r) return false;
    HGLOBAL g = LoadResource(nullptr, r);
    if (!g) return false;
    *data = LockResource(g);
    *size = SizeofResource(nullptr, r);
    return *data != nullptr || *size == 0;
}

// ------------------------------------------------------------------ small helpers
static std::wstring trim(const std::wstring& s) {
    size_t a = s.find_first_not_of(L" \t\r\n"), b = s.find_last_not_of(L" \t\r\n");
    return a == std::wstring::npos ? L"" : s.substr(a, b - a + 1);
}
static std::wstring lower(std::wstring s) { for (auto& c : s) c = (wchar_t)towlower(c); return s; }
static std::wstring upper(std::wstring s) { for (auto& c : s) c = (wchar_t)towupper(c); return s; }
static bool file_exists(const std::wstring& p) {
    DWORD a = GetFileAttributesW(p.c_str());
    return a != INVALID_FILE_ATTRIBUTES && !(a & FILE_ATTRIBUTE_DIRECTORY);
}
static bool dir_exists(const std::wstring& p) {
    DWORD a = GetFileAttributesW(p.c_str());
    return a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_DIRECTORY);
}
static std::wstring parent(const std::wstring& p) {
    size_t i = p.find_last_of(L"\\/");
    return i == std::wstring::npos ? L"" : p.substr(0, i);
}
static std::wstring strip_slash(std::wstring p) {
    while (p.size() > 3 && (p.back() == L'\\' || p.back() == L'/')) p.pop_back();
    return p;
}
static std::string utf8(const std::wstring& w) {
    if (w.empty()) return {};
    int n = WideCharToMultiByte(CP_UTF8, 0, w.c_str(), (int)w.size(), nullptr, 0, nullptr, nullptr);
    std::string s(n, 0);
    WideCharToMultiByte(CP_UTF8, 0, w.c_str(), (int)w.size(), &s[0], n, nullptr, nullptr);
    return s;
}
static std::wstring wide(const std::string& s) {
    if (s.empty()) return {};
    int n = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), nullptr, 0);
    std::wstring w(n, 0);
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), &w[0], n);
    return w;
}
static bool read_file(const std::wstring& p, std::string& out) {
    HANDLE h = CreateFileW(p.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING, 0, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    LARGE_INTEGER sz; GetFileSizeEx(h, &sz);
    out.assign((size_t)sz.QuadPart, 0);
    DWORD got = 0;
    bool ok = sz.QuadPart == 0 || ReadFile(h, &out[0], (DWORD)sz.QuadPart, &got, nullptr);
    CloseHandle(h);
    return ok && got == (DWORD)sz.QuadPart;
}
// write only when the content differs (a game that has the file open can still keep running)
static bool write_file(const std::wstring& p, const void* data, size_t n) {
    std::string cur;
    if (read_file(p, cur) && cur.size() == n && (n == 0 || memcmp(cur.data(), data, n) == 0)) return true;
    SHCreateDirectoryExW(nullptr, parent(p).c_str(), nullptr);
    std::wstring tmp = p + L".new";
    HANDLE h = CreateFileW(tmp.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, 0, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    DWORD put = 0;
    bool ok = n == 0 || WriteFile(h, data, (DWORD)n, &put, nullptr);
    CloseHandle(h);
    if (!ok || put != n) { DeleteFileW(tmp.c_str()); return false; }
    for (int i = 0; !MoveFileExW(tmp.c_str(), p.c_str(), MOVEFILE_REPLACE_EXISTING); i++) {
        DWORD a = GetFileAttributesW(p.c_str());
        if (a != INVALID_FILE_ATTRIBUTES && a & FILE_ATTRIBUTE_READONLY) SetFileAttributesW(p.c_str(), a & ~FILE_ATTRIBUTE_READONLY);   // (copied from a backup)
        else if (i >= 4) { DeleteFileW(tmp.c_str()); return false; }
        else Sleep(50);                                 // (a virus scanner / OneDrive has it open for a moment)
        if (i > 8) { DeleteFileW(tmp.c_str()); return false; }
    }
    return true;
}
static bool write_text(const std::wstring& p, const std::wstring& text) {
    std::string s = utf8(text);
    return write_file(p, s.data(), s.size());
}
static bool delete_tree(const std::wstring& dir) {
    if (!dir_exists(dir)) return true;
    std::wstring from = dir + L'\0';   // double-null terminated
    SHFILEOPSTRUCTW op = {};
    op.wFunc = FO_DELETE;
    op.pFrom = from.c_str();
    op.fFlags = FOF_NO_UI;
    return SHFileOperationW(&op) == 0;
}

// ------------------------------------------------------------------ settings (launcher.ini, same file as Launcher 2)
static std::wstring g_ini;
static void ini_init() {
    wchar_t buf[MAX_PATH];
    if (SUCCEEDED(SHGetFolderPathW(nullptr, CSIDL_APPDATA, nullptr, 0, buf))) {
        std::wstring d = std::wstring(buf) + L"\\PoppyCoop";
        CreateDirectoryW(d.c_str(), nullptr);
        g_ini = d + L"\\launcher.ini";
    } else {
        g_ini = L"PoppyCoopLauncher.ini";
    }
}
static std::wstring ini_get(const wchar_t* sec, const wchar_t* key, const wchar_t* def = L"") {
    std::vector<wchar_t> buf(2048);
    while (GetPrivateProfileStringW(sec, key, def, buf.data(), (DWORD)buf.size(), g_ini.c_str()) == buf.size() - 1 && buf.size() < 65536) buf.resize(buf.size() * 4);   // (cut off: a long friend list)
    return buf.data();
}
// Windows keeps an ini file in the PC's code page: other letters in a folder name would become "?" and the folder is gone at
// the next start. The file is only turned into Unicode (which the same functions read) when such a value comes.
static void ini_unicode() {
    std::string s;
    if (read_file(g_ini, s) && s.size() >= 2 && (unsigned char)s[0] == 0xFF && (unsigned char)s[1] == 0xFE) return;
    int n = s.empty() ? 0 : MultiByteToWideChar(CP_ACP, 0, s.data(), (int)s.size(), nullptr, 0);
    std::wstring w((size_t)n + 1, 0xFEFF);
    if (n) MultiByteToWideChar(CP_ACP, 0, s.data(), (int)s.size(), &w[1], n);
    WritePrivateProfileStringW(nullptr, nullptr, nullptr, g_ini.c_str());       // (Windows' own copy of the file is written first)
    write_file(g_ini, w.data(), w.size() * sizeof(wchar_t));
}
static void ini_set(const wchar_t* sec, const wchar_t* key, const std::wstring& v) {
    BOOL bad = FALSE;
    if (!v.empty()) WideCharToMultiByte(CP_ACP, WC_NO_BEST_FIT_CHARS, v.c_str(), (int)v.size(), nullptr, 0, nullptr, &bad);
    if (bad) ini_unicode();
    WritePrivateProfileStringW(sec, key, v.c_str(), g_ini.c_str());
}

// ------------------------------------------------------------------ chapters
enum class DirState { None, NotFound, Ok, OkUnknownVersion, OldVersion };

struct KeyBind { const wchar_t* id; const wchar_t* label; const wchar_t* def; std::wstring value; };
struct SyncOpt { const wchar_t* id; const wchar_t* label; const wchar_t* hint; int chapters; bool value; };

// 1.8.8: one copy of a chapter on this PC (e.g. the current Steam version and an older downpatch for speedruns)
struct GameInstall { std::wstring dir, where; bool downpatch = false; std::wstring date; };

struct Chapter {
    int num;
    const wchar_t* title;
    const wchar_t* badge;          // READY / BETA / nullptr = coming later
    const wchar_t* blurb;
    std::wstring exe;              // in the WindowsNoEditor folder (Chapters 3-5: found in the folder)
    std::wstring proj;             // project folder
    std::wstring shipping;         // process name
    const wchar_t* steam_folder;   // steamapps\common\<this>
    const wchar_t* appid;
    const wchar_t* ini_key;        // GameDir / GameDir2 (kept from Launcher 2)
    bool needs_ue5;                // Chapter 1: only v1.3 (Unreal Engine 5) is supported
    bool experimental = false;     // shows "Experimental" / needs the "Experimental chapters" switch while it has no badge (1.7.9: Chapter 3 is a beta)
    std::wstring dir;              // WindowsNoEditor folder
    DirState state = DirState::None;
    int detect = -1;               // Found as int: -1 = not searched (folder came from launcher.ini)
    std::wstring found_where;      // where the automatic search found it
    std::vector<KeyBind> keys;
    std::vector<SyncOpt> sync;
    std::wstring launch_opts;      // 1.7.9: own start options (chapter settings); empty = the ones set in Steam
    std::vector<GameInstall> installs;   // 1.8.8: every usable copy found (newest Steam version + downpatch)
};

static std::vector<KeyBind> default_keys() {
    return {
        { L"teleport", L"Teleport to a friend", L"F6", L"" },
        { L"buddy", L"Show / hide buddy figure", L"F7", L"" },
        { L"record", L"Record your movement", L"O", L"" },
        { L"play", L"Replay recorded movement", L"P", L"" },
        { L"ping", L"Ping a spot for everyone", L"T", L"" },
        { L"status", L"Show fps / ping / players", L"F11", L"" },   // F10 opens the UE4SS console
        { L"chat", L"Chat menu", L"Y", L"" },
        { L"minimap", L"Show / hide minimap", L"N", L"" },
        { L"bigmap", L"Open / close the big map", L"M", L"" },
    };
}
// chapters: bit 1 = Chapter 1, bit 2 = Chapter 2
static std::vector<SyncOpt> default_sync() {
    return {
        { L"speedrun", L"Speedrun mode", L"Only what a run needs (doors, inventory, hands), max fps", 1, false },
        { L"sync_activations", L"Doors, switches & puzzles", L"Doors, power, levers, puzzle parts", 23, true },
        { L"sync_destroy", L"Picked-up items", L"Gone for everyone once picked up", 7, true },
        { L"sync_inventory", L"Shared inventory", L"One team inventory for keys & items", 23, true },
        { L"sync_hands", L"Shared GrabPack hands", L"A new hand goes to everyone", 7, true },
        { L"sync_physics", L"Pullable objects", L"Boxes, barrels, chairs move for all", 3, true },
        { L"bg_levels", L"Keep friends' areas loaded", L"Off = safer: their enemies can't reach you", 3, false },
        { L"sync_minigames", L"Minigames", L"Musical Memory, Whack-a-Wuggy", 2, true },
        { L"auto_follow", L"Follow out of chases", L"Friend escaped a chase you're in: go to them", 2, true },
        { L"respawn_at_friend", L"Respawn at a friend", L"After dying you are teleported to a friend", 7, false },
        { L"boost", L"Solid friends", L"You can't walk through friends and can stand on their head", 2, true },
        { L"low_gfx", L"Performance mode", L"Fewer shadows and effects = more fps on weak PCs", 31, false },
        { L"hard_mode", L"Harder enemies", L"Enemies get faster with every extra player", 7, false },
        { L"sync_huggy", L"Shared monsters (experimental)", L"Huggy, Mommy & co. chase the same player for all", 3, false },
        { L"popups", L"On-screen messages", L"Joined / died / teleport messages", 31, true },
        { L"activity_popups", L"Friend activity messages", L"\"... opened a door\", \"... reached a checkpoint\"", 31, false },   // 1.8.2 (off by default)
        { L"minimap", L"Map", L"Minimap and big map. Off = no map at all", 7, true },
        { L"exp_world", L"Try world sync", L"Doors, items, puzzles - may not work or crash", 8, false },   // 1.7.9: not CH3 (own sync module)
    };
}

// 1.7.9: the chapter settings show the room options on tabs
enum { TAB_WORLD, TAB_PLAYERS, TAB_DISPLAY, SYNC_TABS };
static int sync_tab(const SyncOpt& o) {
    std::wstring id = o.id;
    for (const wchar_t* t : { L"speedrun", L"auto_follow", L"respawn_at_friend", L"boost", L"hard_mode" }) if (id == t) return TAB_PLAYERS;
    for (const wchar_t* t : { L"low_gfx", L"popups", L"activity_popups", L"minimap" }) if (id == t) return TAB_DISPLAY;
    return TAB_WORLD;
}
// map options (1.7.9, every chapter with the map): pictures per second and picture size (config map_hz / map_res)
static const int MAP_HZ[] = { 15, 30, 60 }, MAP_RES[] = { 512, 1024, 2048 };
static int g_map_hz = 0, g_map_res = 1;        // index into MAP_HZ / MAP_RES (default 15 / s, 1024 px)
static void map_prefs_load() {
    int hz = _wtoi(ini_get(L"Launcher", L"MapHz", L"15").c_str()), res = _wtoi(ini_get(L"Launcher", L"MapRes", L"1024").c_str());
    for (int i = 0; i < 3; i++) { if (MAP_HZ[i] == hz) g_map_hz = i; if (MAP_RES[i] == res) g_map_res = i; }
}
static bool has_map(const Chapter& c) { return c.num >= 1 && c.num <= 3; }   // 1.7.9: Chapter 3 too

static std::vector<Chapter> g_ch;
static bool g_experimental = false;   // Launcher settings: "Experimental chapters" (Chapter 4; 3 and 5 are betas)
static bool g_multi = false;          // Launcher settings: "Several games at once" (Nucleus Co-op / split screen)

static void chapters_init() {
    g_ch.push_back({ 1, L"A Tight Squeeze", L"READY",
        L"Explore the abandoned toy factory together. Doors, power, puzzles, items, pullable objects and loaded areas are shared with everyone in your room.",
        L"Poppy_Playtime.exe", L"Poppy_Playtime", L"Poppy_Playtime-Win64-Shipping.exe", L"Poppy Playtime", L"1721470", L"GameDir", true });
    g_ch.push_back({ 2, L"Fly in a Web", L"READY",
        L"Explore the Game Station together. Doors, keys and items, power, checkpoints, pullable objects and loaded areas are shared - and Musical Memory and Whack-a-Wuggy are played together.",
        L"Playtime_Prototype4.exe", L"Playtime_Prototype4", L"Playtime_Prototype4-Win64-Shipping.exe", L"Poppy Playtime Chapter 2", L"1817490", L"GameDir2", false });
    static const wchar_t* EXP_BLURB = L"Experimental: you see each other, can teleport, ping and chat. Doors, puzzles and items are NOT shared yet, and the game may crash.";
    // 1.7.9: Chapter 3 is a beta (no "Experimental chapters" switch needed); its folder is still found by search
    g_ch.push_back({ 3, L"Deep Sleep", L"BETA",
        L"Beta: you see each other with GrabPack hands, with minimap, teleport, ping and chat. Doors, levers, hand scanners, power, story progress, items and checkpoints are shared. Some puzzles aren't yet.",
        L"", L"", L"", L"Poppy Playtime Chapter 3", L"2555190", L"GameDir3", false, false });
    g_ch.push_back({ 4, L"Safe Haven", nullptr, EXP_BLURB, L"", L"", L"", L"Poppy Playtime Chapter 4", L"3008670", L"GameDir4", false, true });
    // 1.8.3: Chapter 5 is still in testing: badge TEST (playable without the "Experimental chapters" switch)
    g_ch.push_back({ 5, L"Broken Things", L"TEST",
        L"Test: you see each other, and levers, valves, hand scanners, doors, picked-up items and story progress are shared. Some puzzles and chases aren't yet.", L"", L"", L"", L"Poppy Playtime Chapter 5", L"", L"GameDir5", false, true });
}

static bool playable(const Chapter& c) { return c.badge != nullptr || (c.experimental && g_experimental); }
// Chapters 3-5: exe / project names aren't known in advance - found in the game folder (find_proj)
static bool by_folder(const Chapter& c) { return c.num >= 3; }
static const wchar_t* badge_of(const Chapter& c) { return c.badge ? c.badge : (c.experimental && g_experimental ? L"TEST" : nullptr); }
static std::wstring sec_name(const Chapter& c) { return L"Chapter" + std::to_wstring(c.num); }
static std::wstring bin_dir(const Chapter& c) { return c.dir + L"\\" + c.proj + L"\\Binaries\\Win64"; }
static std::wstring mod_dir(const Chapter& c) { return bin_dir(c) + L"\\ue4ss\\Mods\\PoppyCoop"; }

// ProductVersion of the shipping exe ("4.27..." = Unreal 4, "5.x" = Unreal 5); empty if unreadable
static std::wstring product_version(const std::wstring& exe) {
    DWORD h = 0, n = GetFileVersionInfoSizeW(exe.c_str(), &h);
    if (!n) return L"";
    std::vector<BYTE> buf(n);
    if (!GetFileVersionInfoW(exe.c_str(), 0, n, buf.data())) return L"";
    struct LangCp { WORD lang, cp; } *tr = nullptr;
    UINT len = 0;
    if (!VerQueryValueW(buf.data(), L"\\VarFileInfo\\Translation", (void**)&tr, &len) || len < sizeof(LangCp)) return L"";
    wchar_t key[128];
    swprintf(key, 128, L"\\StringFileInfo\\%04x%04x\\ProductVersion", tr->lang, tr->cp);
    wchar_t* val = nullptr;
    if (!VerQueryValueW(buf.data(), key, (void**)&val, &len) || !val) return L"";
    return val;
}

// Chapters 3-5: exe and project names aren't known in advance. A game folder holds <Proj>/Binaries/Win64/
// <Proj>-Win64-Shipping.exe and (normally) a small start exe next to it.
static bool find_proj(const std::wstring& dir, std::wstring& proj, std::wstring& exe) {
    if (dir.empty()) return false;
    WIN32_FIND_DATAW fd;
    HANDLE h = FindFirstFileW((dir + L"\\*").c_str(), &fd);
    if (h == INVALID_HANDLE_VALUE) return false;
    proj.clear(); exe.clear();
    std::wstring any_exe;
    do {
        std::wstring n = fd.cFileName;
        if (n == L"." || n == L"..") continue;
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
            if (proj.empty() && lower(n) != L"engine" && file_exists(dir + L"\\" + n + L"\\Binaries\\Win64\\" + n + L"-Win64-Shipping.exe")) proj = n;
        } else {
            std::wstring l = lower(n);
            if (l.size() > 4 && l.compare(l.size() - 4, 4, L".exe") == 0 && l.find(L"crash") == std::wstring::npos
                && l.find(L"unins") == std::wstring::npos && l.find(L"redist") == std::wstring::npos && any_exe.empty()) any_exe = n;
        }
    } while (FindNextFileW(h, &fd));
    FindClose(h);
    if (proj.empty()) return false;
    if (file_exists(dir + L"\\" + proj + L".exe")) exe = proj + L".exe";
    else if (!any_exe.empty()) exe = any_exe;
    else exe = proj + L"\\Binaries\\Win64\\" + proj + L"-Win64-Shipping.exe";
    return true;
}
// fills exe / project / process name of a Chapter 3-5 from its folder
static void bind_dir(Chapter& c) {
    if (!by_folder(c)) return;
    std::wstring pj, ex;
    if (find_proj(c.dir, pj, ex)) { c.proj = pj; c.exe = ex; c.shipping = pj + L"-Win64-Shipping.exe"; }
    else { c.proj.clear(); c.exe.clear(); c.shipping.clear(); }
}

// Accepts the WindowsNoEditor folder, the folder above it or anything inside Binaries\Win64.
static std::wstring normalize_dir(const Chapter& c, std::wstring p) {
    p = strip_slash(p);
    if (p.empty()) return p;
    if (by_folder(c)) {
        std::wstring pj, ex, up = p;
        for (const wchar_t* sub : { L"", L"\\Windows", L"\\WindowsNoEditor" }) if (find_proj(p + sub, pj, ex)) return p + sub;
        for (int i = 0; i < 4 && !up.empty(); i++) { up = parent(up); if (!up.empty() && find_proj(up, pj, ex)) return up; }
        return p;
    }
    if (file_exists(p + L"\\" + c.exe)) return p;
    if (file_exists(p + L"\\WindowsNoEditor\\" + c.exe)) return p + L"\\WindowsNoEditor";
    std::wstring up = p;
    for (int i = 0; i < 4 && !up.empty(); i++) {
        up = parent(up);
        if (!up.empty() && file_exists(up + L"\\" + c.exe)) return up;
    }
    return p;
}

static DirState check_dir(const Chapter& c, const std::wstring& dir) {
    if (dir.empty()) return DirState::None;
    if (by_folder(c)) { std::wstring pj, ex; return find_proj(dir, pj, ex) ? DirState::Ok : DirState::NotFound; }
    if (!file_exists(dir + L"\\" + c.exe)) return DirState::NotFound;
    if (!c.needs_ue5) return DirState::Ok;
    std::wstring v = product_version(dir + L"\\" + c.proj + L"\\Binaries\\Win64\\" + c.shipping);
    if (v.empty()) return DirState::OkUnknownVersion;
    if (v[0] == L'4' || v.find(L"UE4") != std::wstring::npos) return DirState::OldVersion;   // "++UE4+Release-4.27-CL-..."
    return DirState::Ok;
}

// OldVersion = Chapter 1 on Unreal Engine 4: playable, the launcher only points to 1.3
static bool dir_usable(DirState s) { return s == DirState::Ok || s == DirState::OkUnknownVersion || s == DirState::OldVersion; }

// ------------------------------------------------------------------ automatic game detection
// Linux path -> the Wine/Proton drive Z: path ("/home/x" -> "Z:\home\x")
static std::wstring unix_to_z(const std::wstring& p) {
    if (p.empty() || p[0] != L'/') return p;
    std::wstring r = L"Z:" + p;
    for (auto& ch : r) if (ch == L'/') ch = L'\\';
    return strip_slash(r);
}
static std::wstring env(const wchar_t* name) {
    wchar_t buf[2048];
    DWORD n = GetEnvironmentVariableW(name, buf, 2048);
    return n && n < 2048 ? std::wstring(buf, n) : L"";
}
static void add_unique(std::vector<std::wstring>& v, std::wstring p) {
    p = strip_slash(p);
    if (p.empty()) return;
    for (auto& x : v) if (lower(x) == lower(p)) return;
    v.push_back(p);
}
// "path" entries of steamapps\libraryfolders.vdf (Windows or Linux paths)
static void add_vdf_libraries(const std::wstring& root, std::vector<std::wstring>& libs) {
    std::string vdf;
    if (!read_file(root + L"\\steamapps\\libraryfolders.vdf", vdf)) return;
    size_t pos = 0;
    while ((pos = vdf.find("\"path\"", pos)) != std::string::npos) {
        size_t a = vdf.find('"', pos + 6);
        size_t b = a == std::string::npos ? a : vdf.find('"', a + 1);
        if (b == std::string::npos) break;
        std::string v = vdf.substr(a + 1, b - a - 1), un;
        for (size_t i = 0; i < v.size(); i++) { if (v[i] == '\\' && i + 1 < v.size() && v[i + 1] == '\\') i++; un += v[i]; }
        std::wstring w = wide(un);
        for (auto& ch : w) if (ch == L'/' && !w.empty() && w[0] != L'/') ch = L'\\';
        add_unique(libs, unix_to_z(w));
        pos = b + 1;
    }
}
// Steam install folders: the registry (Windows), and under Proton/Wine the real Linux Steam of the player
static std::vector<std::wstring> steam_roots() {
    std::vector<std::wstring> roots;
    wchar_t buf[MAX_PATH]; DWORD sz = sizeof(buf);
    HKEY k;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, L"Software\\Valve\\Steam", 0, KEY_READ, &k) == ERROR_SUCCESS) {
        if (RegQueryValueExW(k, L"SteamPath", nullptr, nullptr, (BYTE*)buf, &sz) == ERROR_SUCCESS) {
            std::wstring sp = buf;
            for (auto& ch : sp) if (ch == L'/') ch = L'\\';
            add_unique(roots, sp);
        }
        RegCloseKey(k);
    }
    add_unique(roots, L"C:\\Program Files (x86)\\Steam");
    add_unique(roots, unix_to_z(env(L"STEAM_COMPAT_CLIENT_INSTALL_PATH")));   // set by Proton
    std::wstring home = env(L"WINEHOMEDIR");                                    // "\??\Z:\home\name" under Wine
    if (home.rfind(L"\\??\\", 0) == 0) home = home.substr(4);
    if (!home.empty()) {
        for (const wchar_t* rel : { L"\\.steam\\steam", L"\\.local\\share\\Steam", L"\\snap\\steam\\common\\.local\\share\\Steam",
                                    L"\\.var\\app\\com.valvesoftware.Steam\\.local\\share\\Steam" })
            add_unique(roots, home + rel);
    }
    std::vector<std::wstring> out;
    for (auto& r : roots) if (dir_exists(r)) add_unique(out, r);
    return out;
}

enum class Found { Nothing, Ok, OldVersion };
struct Detect { Found what = Found::Nothing; std::wstring dir, where; };

// Places a chapter can be in: every Steam library (steamapps\common\<game>) and Steam's download folder,
// where a version downloaded with the Steam console (download_depot, i.e. a downpatch) always ends up:
// steamapps\content\app_<app>\depot_<app+1> (Windows) / ubuntu12_32\steamapps\content\... (Linux Steam).
// all candidate folders in search order (folder, where, downpatch?)
struct Cand { std::wstring dir, where; bool downpatch; };
static std::vector<Cand> game_candidates(const Chapter& c) {
    std::vector<Cand> cands;
    std::wstring depot = L"depot_" + std::to_wstring(_wtoi(c.appid) + 1);
    std::vector<std::wstring> roots = steam_roots(), libs;
    for (auto& r : roots) { add_unique(libs, r); add_vdf_libraries(r, libs); }
    std::vector<std::wstring> inside;
    if (c.num == 3) inside = { L"PoppyPlaytime_Chapter3", L"Chapter3" };
    if (c.num == 4) inside = { L"PoppyPlaytime_Chapter4", L"Chapter4" };
    if (c.num == 5) inside = { L"Chapter5", L"PoppyPlaytime_Chapter5" };
    // every depot_* folder of the app: the game's depot isn't always app+1 (Chapter 3: depot_2555198, and the game
    // sits one level deeper there: depot_2555198\PoppyPlaytime_Chapter3)
    auto add_depots = [&](const std::wstring& app_dir) {
        bool any = false;
        WIN32_FIND_DATAW fd;
        HANDLE h = FindFirstFileW((app_dir + L"\\depot_*").c_str(), &fd);
        if (h != INVALID_HANDLE_VALUE) {
            do {
                if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) continue;
                std::wstring dd = app_dir + L"\\" + fd.cFileName;
                cands.push_back({ dd, L"Steam console download folder", true });
                for (auto& sub : inside) cands.push_back({ dd + L"\\" + sub, L"Steam console download folder", true });
                any = true;
            }
            while (FindNextFileW(h, &fd));
            FindClose(h);
        }
        if (!any) cands.push_back({ app_dir + L"\\" + depot, L"Steam console download folder", true });
    };
    for (auto& r : roots) {
        if (!*c.appid) break;
        for (const wchar_t* sub : { L"\\steamapps", L"\\ubuntu12_32\\steamapps", L"\\steamrt64\\steamapps" })
            add_depots(r + sub + L"\\content\\app_" + c.appid);
    }
    // Since the Poppy Playtime launcher update every chapter can also be inside the one "Poppy Playtime" app folder
    // (seen: Poppy Playtime\Chapter5\ch5_pro, Poppy Playtime\PoppyPlaytime_Chapter3\Playtime_Chapter3)
    for (auto& l : libs) {
        cands.push_back({ l + L"\\steamapps\\common\\" + c.steam_folder, L"Steam library", false });
        if (c.num == 2) cands.push_back({ l + L"\\steamapps\\common\\Poppy Playtime", L"Steam library", false });   // (WindowsNoEditor, next to Chapter 1)
        for (auto& sub : inside) cands.push_back({ l + L"\\steamapps\\common\\Poppy Playtime\\" + sub, L"Steam library", false });
        if (*c.appid) add_depots(l + L"\\steamapps\\content\\app_" + c.appid);
    }
    return cands;
}
// date of the game's shipping exe ("2024-05-30"), to tell two copies apart
static std::wstring exe_date(const Chapter& c, const std::wstring& dir) {
    Chapter t = c; t.dir = dir;
    if (by_folder(t)) { std::wstring pj, ex; if (!find_proj(dir, pj, ex)) return L""; t.proj = pj; t.shipping = pj + L"-Win64-Shipping.exe"; }
    WIN32_FILE_ATTRIBUTE_DATA a;
    if (!GetFileAttributesExW((dir + L"\\" + t.proj + L"\\Binaries\\Win64\\" + t.shipping).c_str(), GetFileExInfoStandard, &a)) return L"";
    SYSTEMTIME st; FileTimeToSystemTime(&a.ftLastWriteTime, &st);
    wchar_t b[32]; swprintf(b, 32, L"%04d-%02d-%02d", st.wYear, st.wMonth, st.wDay);
    return b;
}
// identity of a copy = its shipping exe (the same folder is often reachable through several Steam paths / symlinks)
static std::wstring copy_id(const Chapter& c, const std::wstring& dir) {
    std::wstring pj = c.proj, sh = c.shipping;
    if (by_folder(c)) { std::wstring ex; if (!find_proj(dir, pj, ex)) return lower(dir); sh = pj + L"-Win64-Shipping.exe"; }
    std::wstring exe = dir + L"\\" + pj + L"\\Binaries\\Win64\\" + sh;
    HANDLE f = CreateFileW(exe.c_str(), 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING, 0, nullptr);
    if (f == INVALID_HANDLE_VALUE) return lower(dir);
    BY_HANDLE_FILE_INFORMATION fi = {};
    bool ok = GetFileInformationByHandle(f, &fi) != 0;
    CloseHandle(f);
    if (!ok) return lower(dir);
    wchar_t b[96];
    swprintf(b, 96, L"%08lx:%08lx%08lx:%08lx%08lx", fi.dwVolumeSerialNumber, fi.nFileIndexHigh, fi.nFileIndexLow, fi.nFileSizeHigh, fi.nFileSizeLow);
    return b;
}
// 1.8.8: every usable copy, each only once
static std::vector<GameInstall> detect_all(const Chapter& c) {
    std::vector<GameInstall> out;
    std::vector<std::wstring> ids;
    if (env(L"POPPYCOOP_LAUNCHER_TEST") == L"1" && env(L"POPPYCOOP_LAUNCHER_NODETECT") == L"1") return out;
    for (auto& cand : game_candidates(c)) {
        if (!dir_exists(cand.dir)) continue;
        std::wstring d = normalize_dir(c, cand.dir);
        if (!dir_usable(check_dir(c, d))) continue;
        std::wstring id = copy_id(c, d);
        if (env(L"POPPYCOOP_LAUNCHER_TEST") == L"1") {   // test: what was found
            FILE* lf = _wfopen((env(L"TEMP") + L"\\pc_detect.txt").c_str(), L"a");
            if (lf) { fwprintf(lf, L"ch%d %ls | %ls | %ls\n", c.num, d.c_str(), id.c_str(), cand.where.c_str()); fclose(lf); }
        }
        if (std::find(ids.begin(), ids.end(), id) != ids.end()) continue;
        ids.push_back(id);
        out.push_back({ d, cand.where, cand.downpatch, exe_date(c, d) });
    }
    // newest Steam version first, downpatches after it
    std::stable_sort(out.begin(), out.end(), [](const GameInstall& a, const GameInstall& b) { return !a.downpatch && b.downpatch; });
    return out;
}
// Places a chapter can be in: every Steam library (steamapps\common\<game>) and Steam's download folder,
// where a version downloaded with the Steam console (download_depot, i.e. a downpatch) always ends up.
static Detect detect_game(const Chapter& c) {
    Detect best;
    if (env(L"POPPYCOOP_LAUNCHER_TEST") == L"1" && env(L"POPPYCOOP_LAUNCHER_NODETECT") == L"1") return best;   // test: "not found" page
    for (auto& cand : game_candidates(c)) {
        if (!dir_exists(cand.dir)) continue;
        std::wstring d = normalize_dir(c, cand.dir);
        DirState st = check_dir(c, d);
        if (st == DirState::Ok || st == DirState::OkUnknownVersion) return { Found::Ok, d, cand.where };   // 1.3 before 1.2
        if (st == DirState::OldVersion && best.what == Found::Nothing) best = { Found::OldVersion, d, cand.where };
    }
    return best;
}
// 1.8.8: several copies found and the player hasn't picked one yet -> the chapter page asks
static bool needs_version_pick(const Chapter& c) {
    return c.installs.size() > 1 && ini_get(L"Launcher", (std::wstring(c.ini_key) + L"Picked").c_str()) != L"1";
}
static void pick_install(Chapter& c, const GameInstall& gi) {
    c.dir = gi.dir; c.found_where = gi.where; bind_dir(c); c.state = check_dir(c, c.dir);
    ini_set(L"Launcher", c.ini_key, c.dir);
    ini_set(L"Launcher", (std::wstring(c.ini_key) + L"Picked").c_str(), L"1");
}

// developer mode (1.7.8, Launcher settings): record / replay movement keys are developer tools.
// Off: hidden in the chapter settings, the mod doesn't bind them, and they don't block other keys.
static bool g_dev = false;
static void dev_mode_load() { g_dev = ini_get(L"Launcher", L"DevMode") == L"1"; }
static bool key_hidden(const KeyBind& k) {
    return !g_dev && (std::wstring(k.id) == L"record" || std::wstring(k.id) == L"play");
}
// the map keys are new (1.7.8) - older settings may already use M / N (e.g. play=M). Same rule as the mod
// (main.lua): move them to the first free key of M N J K U H G, so launcher and game show the same key.
static void fix_map_keys(Chapter& c) {
    for (const wchar_t* id : { L"minimap", L"bigmap" }) {
        auto taken = [&](const std::wstring& v) {
            for (auto& o : c.keys) if (std::wstring(o.id) != id && !key_hidden(o) && o.value == v) return true;
            return false;
        };
        for (auto& k : c.keys) {
            if (std::wstring(k.id) != id || !taken(k.value)) continue;
            for (const wchar_t* v : { L"M", L"N", L"J", L"K", L"U", L"H", L"G" })
                if (!taken(v)) { k.value = v; break; }
        }
    }
}

static void chapter_load(Chapter& c) {
    dev_mode_load();
    map_prefs_load();
    c.keys = default_keys();
    c.sync = default_sync();
    if (!playable(c)) return;
    c.dir = ini_get(L"Launcher", c.ini_key);
    bind_dir(c);
    if (c.dir.empty() || !dir_usable(check_dir(c, c.dir))) {
        Detect d = detect_game(c);
        c.detect = (int)d.what;
        if (d.what != Found::Nothing) { c.dir = d.dir; c.found_where = d.where; bind_dir(c); }
    }
    c.state = check_dir(c, c.dir);
    c.installs = detect_all(c);
    std::wstring s = sec_name(c);
    // keys: launcher.ini first, else what the mod already has in keybinds.txt
    std::string kb;
    bool have_file = !c.dir.empty() && read_file(mod_dir(c) + L"\\keybinds.txt", kb);
    for (auto& k : c.keys) {
        std::wstring v = ini_get(L"Keys", k.id);                     // 1.5: keys apply to every chapter
        if (v.empty()) v = ini_get(s.c_str(), (std::wstring(L"key_") + k.id).c_str());
        if (v.empty() && have_file) {
            std::string id = utf8(k.id) + "=";
            size_t p = kb.find("\n" + id);
            if (p == std::string::npos && kb.compare(0, id.size(), id) == 0) p = 0; else if (p != std::string::npos) p++;
            if (p != std::string::npos) {
                size_t e = kb.find_first_of("\r\n", p);
                v = trim(wide(kb.substr(p + id.size(), e == std::string::npos ? std::string::npos : e - p - id.size())));
            }
        }
        k.value = v.empty() ? k.def : upper(v);
        if (k.value == L"F10") k.value = std::wstring(k.id) == L"status" ? L"F11" : k.def;   // F10 opens the game console
    }
    fix_map_keys(c);
    c.launch_opts = ini_get(s.c_str(), L"LaunchOptions");
    for (auto& o : c.sync) {
        std::wstring v = ini_get(s.c_str(), o.id);
        if (!v.empty()) o.value = v != L"0" && lower(v) != L"false";
    }
}

static void chapter_save_settings(const Chapter& c) {
    std::wstring s = sec_name(c);
    for (auto& k : c.keys) { ini_set(s.c_str(), (std::wstring(L"key_") + k.id).c_str(), k.value); ini_set(L"Keys", k.id, k.value); }
    for (auto& o : c.sync) ini_set(s.c_str(), o.id, o.value ? L"1" : L"0");
    ini_set(s.c_str(), L"LaunchOptions", c.launch_opts);
}

// ------------------------------------------------------------------ install state
// Two builds can have the same version number (test builds, the release after them): without this the mod of the first one
// stayed in the game folder. A number made of the scripts in this exe, written to build.txt by the install.
static std::wstring mod_build() {
    static std::wstring id;
    if (!id.empty()) return id;
    unsigned long long h = 14695981039346656037ULL;
    for (int r : { RES_MAIN, RES_WORLD, RES_EXTRA, RES_CH5, RES_CH5W, RES_CH3, RES_MAP3, RES_FIG3, RES_BOSS3, RES_NET, RES_COLORS,
                    RES_DWMAPI, RES_DWMAPI_56, RES_UE4SS_INI, RES_UE4SS_INI_56, RES_UE4SS, RES_UE4SS_56 }) {
        const void* d = nullptr; DWORD n = 0;
        if (!load_res(r, &d, &n)) continue;
        const unsigned char* p = (const unsigned char*)d;
        if (n > 4000000) { h = (h ^ n) * 1099511628211ULL; p += n / 2; n = 65536; }      // (UE4SS.dll, 20 MB: only its size and a piece)
        for (DWORD i = 0; i < n; i++) h = (h ^ p[i]) * 1099511628211ULL;
    }
    wchar_t b[24]; swprintf(b, 24, L"%016llx", h);
    return id = b;
}
static std::wstring installed_version(const Chapter& c) {
    std::string v;
    if (c.dir.empty() || !read_file(mod_dir(c) + L"\\version.txt", v)) return L"";
    if (!file_exists(bin_dir(c) + L"\\dwmapi.dll") || !file_exists(bin_dir(c) + L"\\ue4ss\\UE4SS.dll")
        || !file_exists(mod_dir(c) + L"\\Scripts\\main.lua")) return L"";
    if (c.num == 3 && !file_exists(mod_dir(c) + L"\\maps3\\index.txt")) return L"";   // 1.8.0: map pictures missing
    std::wstring ver = trim(wide(v));
    std::string b;
    if (ver == MOD_VERSION && (!read_file(mod_dir(c) + L"\\build.txt", b) || trim(wide(b)) != mod_build())) ver += L"-old";
    return ver;
}
static bool up_to_date(const Chapter& c) { return installed_version(c) == MOD_VERSION; }

struct InstallItem { std::wstring rel; int res; bool keep_existing; };
static std::vector<InstallItem> install_items(const Chapter& c) {
    bool ue56 = c.num == 5;       // Chapter 5 needs a newer UE4SS than Chapters 1-4
    std::vector<InstallItem> v = {
        { L"ue4ss\\UE4SS.dll", ue56 ? RES_UE4SS_56 : RES_UE4SS, false },
        { L"dwmapi.dll", ue56 ? RES_DWMAPI_56 : RES_DWMAPI, false },
        { L"ue4ss\\UE4SS-settings.ini", ue56 ? RES_UE4SS_INI_56 : RES_UE4SS_INI, false },
        { L"ue4ss\\Mods\\mods.txt", RES_MODS_TXT, true },            // other mods the player set up stay as they are
        { L"ue4ss\\Mods\\ConsoleEnablerMod\\Scripts\\main.lua", RES_CONSOLE, true },
        { L"ue4ss\\Mods\\Keybinds\\Scripts\\main.lua", RES_KEYBINDS, true },
        { L"ue4ss\\Mods\\shared\\jsbProfiler\\jsbProfi.lua", RES_JSB, true },
        { L"ue4ss\\Mods\\shared\\UEHelpers\\UEHelpers.lua", RES_UEHELPERS, true },
        { L"ue4ss\\Mods\\PoppyCoop\\PoppyCoopNet.exe", RES_NET, false },
        { L"ue4ss\\Mods\\PoppyCoop\\Scripts\\main.lua", RES_MAIN, false },
        { L"ue4ss\\Mods\\PoppyCoop\\Scripts\\coop_world.lua", RES_WORLD, false },
        { L"ue4ss\\Mods\\PoppyCoop\\Scripts\\coop_extra.lua", RES_EXTRA, false },
        { L"ue4ss\\Mods\\PoppyCoop\\Scripts\\coop_ch5.lua", RES_CH5, false },      // (does nothing outside Chapter 5)
        { L"ue4ss\\Mods\\PoppyCoop\\Scripts\\coop_ch5w.lua", RES_CH5W, false },    // (does nothing outside Chapter 5)
        { L"ue4ss\\Mods\\PoppyCoop\\Scripts\\coop_ch3.lua", RES_CH3, false },      // (does nothing outside Chapter 3)
        { L"ue4ss\\Mods\\PoppyCoop\\Scripts\\coop_map3.lua", RES_MAP3, false },    // (does nothing outside Chapter 3)
        { L"ue4ss\\Mods\\PoppyCoop\\Scripts\\coop_fig3.lua", RES_FIG3, false },    // (does nothing outside Chapter 3)
        { L"ue4ss\\Mods\\PoppyCoop\\Scripts\\coop_boss3.lua", RES_BOSS3, false },  // (does nothing outside Chapter 3)
        { L"ue4ss\\Mods\\PoppyCoop\\colors.txt", RES_COLORS, false },
        { L"ue4ss\\Mods\\PoppyCoop\\enabled.txt", RES_ENABLED, false },
    };
    if (c.num == 3)       // 1.8.0: the baked colour maps of the Chapter 3 areas
        for (int i = 0; MAPS3_FILES[i].name; i++)
            v.push_back({ std::wstring(L"ue4ss\\Mods\\PoppyCoop\\maps3\\") + MAPS3_FILES[i].name, MAPS3_FILES[i].res, false });
    if (ue56) {
        // UE4SS can't find these engine functions in Chapter 5 by itself (same order as the resources 119-123;
        // the "_" one is a spare FText pattern UE4SS ignores)
        static const wchar_t* SIGS[] = { L"FText_Constructor", L"GNatives", L"GUObjectArray", L"StaticConstructObject", L"_FText_Constructor" };
        for (int i = 0; i < 5; i++) v.push_back({ std::wstring(L"ue4ss\\UE4SS_Signatures\\") + SIGS[i] + L".lua", RES_SIG_FIRST + i, false });
    }
    return v;
}

// ------------------------------------------------------------------ mod config files
// the server the game connects to (chosen on the Servers page)
struct Profile {
    std::wstring name, color, code, join_code; int tab = 0;
    std::wstring srv_mode = L"join", srv_addr = RELAY_URL; int srv_port = 27777;   // mode=host: this PC is the server
};

static std::wstring clean_name(const std::wstring& n) {
    std::wstring r;
    for (wchar_t ch : n) {
        if (iswalnum(ch) && ch < 128) r += ch;
        else if (ch == L'_' || ch == L'-') r += ch;
        else if (ch == L' ') r += L'_';
        if (r.size() >= 24) break;
    }
    return r;
}

static std::wstring room_for(const Profile& p) {
    if (p.tab == 1) return lower(p.code);
    if (p.tab == 2) return lower(p.join_code);
    return L"public";
}

// The player's friend-code number (Name#12345): made once, kept in launcher.ini. Names aren't unique - two
// players called "Max" are "Max#12345" and "Max#80211". Handed to the mod (config tag=) which tells the others.
static std::wstring& player_tag_cache() { static std::wstring tag; return tag; }
// the friends server said the number is taken: use the new one from now on
static void set_player_tag(const std::wstring& t) { player_tag_cache() = t; ini_set(L"Launcher", L"Tag", t); }
static std::wstring player_tag() {
    std::wstring& tag = player_tag_cache();
    if (!tag.empty()) return tag;
    tag = ini_get(L"Launcher", L"Tag", L"");
    bool ok = tag.size() == 5;
    for (wchar_t c : tag) if (c < L'0' || c > L'9') ok = false;
    if (!ok) {
        std::random_device rd;
        tag = std::to_wstring(10000 + rd() % 90000);
        ini_set(L"Launcher", L"Tag", tag);
    }
    return tag;
}

static bool write_mod_settings(const Chapter& c, const Profile& p) {
    std::wstring m = mod_dir(c);
    std::wstring cfg = L"# written by PoppyCoop Launcher " LAUNCHER_VERSION L"\n";
    std::wstring nm = clean_name(p.name);
    if (nm.empty()) nm = L"Player";
    cfg += L"mode=" + p.srv_mode + L"\nname=" + nm + L"\nhost_ip=" + (p.srv_mode == L"host" ? L"127.0.0.1" : p.srv_addr)
         + L"\nport=" + std::to_wstring(p.srv_port) + L"\n";
    cfg += L"room=" + room_for(p) + L"\ncolor=" + p.color + L"\nautostart_helper=true\nsend_hz=20\n";
    cfg += L"chapter=" + std::to_wstring(c.num) + L"\ntag=" + player_tag() + L"\n";        // Chapters 3+: the mod can't tell them apart by exe name
    cfg += std::wstring(L"devmode=") + (g_dev ? L"true" : L"false") + L"\n";      // 1.7.8: record / play keys
    if (has_map(c)) cfg += L"map_hz=" + std::to_wstring(MAP_HZ[g_map_hz]) + L"\nmap_res=" + std::to_wstring(MAP_RES[g_map_res]) + L"\n";
    for (auto& o : c.sync) if (o.chapters & (1 << (c.num - 1))) cfg += std::wstring(o.id) + L"=" + (o.value ? L"true" : L"false") + L"\n";
    std::wstring kb = L"# PoppyCoop keys - set in the launcher (chapter settings). F8/F9 are left free for other mods.\n";
    for (auto& k : c.keys) kb += std::wstring(k.id) + L"=" + k.value + L"\n";
    bool ok = write_text(m + L"\\config.txt", cfg);
    ok = write_text(m + L"\\keybinds.txt", kb) && ok;
    return ok;
}

// ------------------------------------------------------------------ game process
static bool process_running(const wchar_t* exe) {
    if (!exe || !*exe) return false;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return false;
    PROCESSENTRY32W pe = { sizeof(pe) };
    bool found = false;
    for (BOOL ok = Process32FirstW(snap, &pe); ok; ok = Process32NextW(snap, &pe))
        if (_wcsicmp(pe.szExeFile, exe) == 0) { found = true; break; }
    CloseHandle(snap);
    return found;
}
static bool game_running(const Chapter& c) { return playable(c) && process_running(c.shipping.c_str()); }
// 1.7.8: process ids of this chapter's game windows (oldest first) - "Close" buttons in the launcher
static std::vector<DWORD> game_pids(const Chapter& c) {
    std::vector<DWORD> v;
    if (!playable(c) || c.shipping.empty()) return v;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return v;
    PROCESSENTRY32W pe = { sizeof(pe) };
    for (BOOL ok = Process32FirstW(snap, &pe); ok; ok = Process32NextW(snap, &pe))
        if (_wcsicmp(pe.szExeFile, c.shipping.c_str()) == 0) v.push_back(pe.th32ProcessID);
    CloseHandle(snap);
    std::sort(v.begin(), v.end());
    return v;
}
// close one game process like a click on its X (WM_CLOSE, so it can finish saving), hard kill after 5 s
// (1.7.7: a hard kill while it was saving left empty save files)
static void close_pid(DWORD pid) {
    HANDLE ph = OpenProcess(PROCESS_TERMINATE | SYNCHRONIZE, FALSE, pid);
    if (!ph) return;
    EnumWindows([](HWND w, LPARAM lp) -> BOOL {
        DWORD wp = 0; GetWindowThreadProcessId(w, &wp);
        if (wp == (DWORD)lp && IsWindowVisible(w)) PostMessageW(w, WM_CLOSE, 0, 0);
        return TRUE;
    }, (LPARAM)pid);
    if (WaitForSingleObject(ph, 5000) != WAIT_OBJECT_0) TerminateProcess(ph, 0);
    CloseHandle(ph);
}
// the same in a background thread (the wait would freeze the launcher window for up to 5 s)
static void close_pids_async(const std::vector<DWORD>& pids) {
    if (pids.empty()) return;
    auto* job = new std::vector<DWORD>(pids);
    HANDLE t = CreateThread(nullptr, 0, [](LPVOID p) -> DWORD {
        std::unique_ptr<std::vector<DWORD>> j(static_cast<std::vector<DWORD>*>(p));
        for (DWORD pid : *j) close_pid(pid);
        return 0;
    }, job, 0, nullptr);
    if (t) CloseHandle(t); else delete job;
}
static int running_count(const Chapter& c) {
    if (!playable(c) || c.shipping.empty()) return 0;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return 0;
    PROCESSENTRY32W pe = { sizeof(pe) };
    int n = 0;
    for (BOOL ok = Process32FirstW(snap, &pe); ok; ok = Process32NextW(snap, &pe))
        if (_wcsicmp(pe.szExeFile, c.shipping.c_str()) == 0) n++;
    CloseHandle(snap);
    return n;
}

// (Chapter 2 in Steam's shared "Poppy Playtime" folder is only an add-on there: steam://rungameid/1817490 starts nothing)
static bool via_steam(const Chapter& c) {
    const std::wstring d = lower(c.dir) + L"\\";
    return d.find(L"\\steamapps\\common\\") != std::wstring::npos && !(c.num == 2 && d.find(L"\\steamapps\\common\\poppy playtime\\") != std::wstring::npos);
}

// window > 0: another game window on this PC (Nucleus Co-op / split screen) - started directly with its own
// name / colour / room in the environment (the mod reads POPPYCOOP_NAME / _COLOR / _ROOM / _INSTANCE)
static std::wstring bin_dir(const Chapter& c);
// UE4SS overwrites UE4SS.log when the game starts - keep the last session's log (the one that ends with a
// crash) as UE4SS_previous.log, so it can still be sent after the game was started again
static void keep_previous_log(const Chapter& c) {
    std::wstring dir = bin_dir(c) + L"\\ue4ss\\";
    CopyFileW((dir + L"UE4SS.log").c_str(), (dir + L"UE4SS_previous.log").c_str(), FALSE);
}
// The co-op mod only runs when the launcher started the game: right before a start the launcher writes the time
// (unix seconds) into <mod>\launch.txt and the mod checks it is fresh (main.lua started_by_launcher). Started from
// Steam or the exe directly, the game stays normal. Launcher setting "Co-op without the launcher" writes "always".
static bool g_coop_always = false;
static std::wstring mod_dir(const Chapter& c);
static void write_launch_mark(const Chapter& c) {
    if (c.dir.empty() || !dir_exists(mod_dir(c))) return;
    std::string v = g_coop_always ? "always\n" : std::to_string((long long)time(nullptr)) + "\n";
    HANDLE f = CreateFileW((mod_dir(c) + L"\\launch.txt").c_str(), GENERIC_WRITE, FILE_SHARE_READ, nullptr, CREATE_ALWAYS, 0, nullptr);
    if (f == INVALID_HANDLE_VALUE) return;
    DWORD w = 0;
    WriteFile(f, v.data(), (DWORD)v.size(), &w, nullptr);
    CloseHandle(f);
}
// ------------------------------------------------------------------ start options (1.7.9)
// Steam only applies a game's launch options when Steam starts it (steam://rungameid). The launcher has to start
// the exe itself for downpatched versions (steamapps\content\...), Chapters 3-5 and extra split-screen windows,
// so it reads the options from Steam's localconfig.vdf and applies them itself.
static std::wstring steam_launch_options(const Chapter& c) {
    if (!c.appid || !*c.appid) return L"";
    std::wstring best; FILETIME best_t = {};
    for (auto& root : steam_roots()) {
        WIN32_FIND_DATAW fd;
        HANDLE h = FindFirstFileW((root + L"\\userdata\\*").c_str(), &fd);
        if (h == INVALID_HANDLE_VALUE) continue;
        do {
            if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) || fd.cFileName[0] == L'.') continue;
            std::wstring f = root + L"\\userdata\\" + fd.cFileName + L"\\config\\localconfig.vdf";
            WIN32_FILE_ATTRIBUTE_DATA a;
            std::string vdf;
            if (!GetFileAttributesExW(f.c_str(), GetFileExInfoStandard, &a) || !read_file(f, vdf)) continue;
            if (!best.empty() && CompareFileTime(&a.ftLastWriteTime, &best_t) <= 0) continue;   // newest account wins
            size_t apps = vdf.find("\"apps\"");
            std::string key = "\"" + utf8(c.appid) + "\"";
            size_t p = apps == std::string::npos ? apps : vdf.find(key, apps);
            if (p == std::string::npos) continue;
            size_t open = vdf.find('{', p);
            if (open == std::string::npos) continue;
            int depth = 0; size_t end = open;
            for (; end < vdf.size(); end++) { if (vdf[end] == '{') depth++; else if (vdf[end] == '}' && --depth == 0) break; }
            size_t lo = vdf.find("\"LaunchOptions\"", open);
            if (lo == std::string::npos || lo > end) continue;
            size_t q = vdf.find('"', lo + 15);
            if (q == std::string::npos) continue;
            std::string v;
            for (size_t i = q + 1; i < vdf.size() && vdf[i] != '"'; i++) { if (vdf[i] == '\\' && i + 1 < vdf.size()) i++; v += vdf[i]; }
            best = wide(v); best_t = a.ftLastWriteTime;
        } while (FindNextFileW(h, &fd));
        FindClose(h);
    }
    return trim(best);
}
// the options that apply: the launcher's own field, else Steam's
static std::wstring launch_options(const Chapter& c) { return !trim(c.launch_opts).empty() ? trim(c.launch_opts) : steam_launch_options(c); }
// Steam syntax: "VAR=1 OTHER=2 %command% -arg1 -arg2" (or just "-arg1 -arg2"). Words before %command% that are
// VAR=value become environment variables of the game; programs there (gamemoderun, mangohud) can't be run from
// inside the game's Windows / Proton side and are skipped.
struct LaunchOpts { std::wstring args; std::vector<std::pair<std::wstring, std::wstring>> env; };
static LaunchOpts parse_launch_options(const std::wstring& s) {
    std::vector<std::wstring> words;
    std::wstring w; bool q = false, any = false;
    for (wchar_t ch : s) {
        if (ch == L'"') { q = !q; any = true; continue; }
        if (!q && iswspace(ch)) { if (any || !w.empty()) words.push_back(w); w.clear(); any = false; continue; }
        w += ch;
    }
    if (any || !w.empty()) words.push_back(w);
    LaunchOpts r;
    bool has_cmd = false;
    for (auto& x : words) if (x == L"%command%") has_cmd = true;
    bool after = !has_cmd;
    for (auto& x : words) {
        if (x == L"%command%") { after = true; continue; }
        if (!after) {
            size_t eq = x.find(L'=');
            if (eq != std::wstring::npos && eq > 0) r.env.push_back({ x.substr(0, eq), x.substr(eq + 1) });
            continue;
        }
        r.args += L" " + (x.find(L' ') != std::wstring::npos ? L"\"" + x + L"\"" : x);
    }
    return r;
}

// sets the variables for the game start and puts the launcher's own values back afterwards (RAII)
struct EnvScope {
    std::vector<std::pair<std::wstring, std::pair<bool, std::wstring>>> old;
    explicit EnvScope(const std::vector<std::pair<std::wstring, std::wstring>>& vars) {
        for (auto& v : vars) {
            wchar_t buf[4096];
            DWORD n = GetEnvironmentVariableW(v.first.c_str(), buf, 4096);
            old.push_back({ v.first, { n > 0 && n < 4096, n > 0 && n < 4096 ? std::wstring(buf, n) : L"" } });
            SetEnvironmentVariableW(v.first.c_str(), v.second.c_str());
        }
    }
    ~EnvScope() { for (auto it = old.rbegin(); it != old.rend(); ++it) SetEnvironmentVariableW(it->first.c_str(), it->second.first ? it->second.second.c_str() : nullptr); }
    EnvScope(const EnvScope&) = delete;
    EnvScope& operator=(const EnvScope&) = delete;
};

// 1.8.4: Proton - one set of game settings. Steam starts the chapters in the game's own Wine prefix
// (compatdata/<appid>), the launcher starts them in ITS prefix: two GameUserSettings.ini, so a setting changed
// in one never showed in the other (bug report 2026-12-01). Before a start and after the game closed the newer
// of the two is copied over the older one (the replaced file is kept as GameUserSettings.ini.poppycoop_bak).
// Only the settings - save games stay where they are.
static void sync_game_settings(const Chapter& c) {
    std::wstring own_pfx = unix_to_z(env(L"STEAM_COMPAT_DATA_PATH"));
    if (own_pfx.empty() || c.proj.empty()) return;
    wchar_t la[MAX_PATH];
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_LOCAL_APPDATA, nullptr, 0, la))) return;
    std::vector<std::wstring> roots;
    add_unique(roots, unix_to_z(env(L"STEAM_COMPAT_CLIENT_INSTALL_PATH")) + L"\\steamapps");
    {
        std::wstring libs = env(L"STEAM_COMPAT_LIBRARY_PATHS");   // "/a/steamapps:/b/steamapps"
        size_t p = 0;
        while (p <= libs.size()) {
            size_t e = libs.find(L':', p);
            std::wstring one = libs.substr(p, e == std::wstring::npos ? std::wstring::npos : e - p);
            if (!one.empty()) add_unique(roots, unix_to_z(one));
            if (e == std::wstring::npos) break;
            p = e + 1;
        }
    }
    static const wchar_t* SUBS[] = { L"Windows", L"WindowsNoEditor" };
    for (const wchar_t* sub : SUBS) {
        std::wstring rel = L"\\" + c.proj + L"\\Saved\\Config\\" + sub + L"\\GameUserSettings.ini";
        std::wstring own = std::wstring(la) + rel;
        // newest copy in the other prefixes (steamapps\compatdata\<id>\pfx\drive_c\users\steamuser\AppData\Local)
        std::wstring best; ULONGLONG best_t = 0;
        for (auto& r : roots) {
            WIN32_FIND_DATAW fd;
            HANDLE h = FindFirstFileW((r + L"\\compatdata\\*").c_str(), &fd);
            if (h == INVALID_HANDLE_VALUE) continue;
            do {
                std::wstring n = fd.cFileName;
                if (n == L"." || n == L".." || !(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) continue;
                std::wstring pfx = r + L"\\compatdata\\" + n;
                if (lower(strip_slash(pfx)) == lower(strip_slash(own_pfx))) continue;
                std::wstring f = pfx + L"\\pfx\\drive_c\\users\\steamuser\\AppData\\Local" + rel;
                WIN32_FILE_ATTRIBUTE_DATA d;
                if (!GetFileAttributesExW(f.c_str(), GetFileExInfoStandard, &d)) continue;
                ULONGLONG t = ((ULONGLONG)d.ftLastWriteTime.dwHighDateTime << 32) | d.ftLastWriteTime.dwLowDateTime;
                if (t > best_t) { best_t = t; best = f; }
            } while (FindNextFileW(h, &fd));
            FindClose(h);
        }
        if (best.empty()) continue;
        WIN32_FILE_ATTRIBUTE_DATA d;
        ULONGLONG own_t = 0;
        if (GetFileAttributesExW(own.c_str(), GetFileExInfoStandard, &d))
            own_t = ((ULONGLONG)d.ftLastWriteTime.dwHighDateTime << 32) | d.ftLastWriteTime.dwLowDateTime;
        const ULONGLONG SLACK = 2ULL * 10000000ULL;               // 2 s (FILETIME units)
        if (best_t > own_t + SLACK) {                              // changed through Steam -> the launcher's prefix
            std::wstring dir = own.substr(0, own.find_last_of(L'\\'));
            SHCreateDirectoryExW(nullptr, dir.c_str(), nullptr);
            if (own_t) CopyFileW(own.c_str(), (own + L".poppycoop_bak").c_str(), FALSE);
            CopyFileW(best.c_str(), own.c_str(), FALSE);
        } else if (own_t > best_t + SLACK) {                       // changed in a co-op game -> Steam's prefix
            CopyFileW(best.c_str(), (best + L".poppycoop_bak").c_str(), FALSE);
            CopyFileW(own.c_str(), best.c_str(), FALSE);
        }
    }
}

// Split screen ("Several games at once" + a layout): the games start windowed (-windowed); the launcher then
// places each window in its part of the screen and keeps it there (splitscreen.h). g_game_pid: window -> process.
static bool g_split_on = false;
static DWORD g_game_pid[8] = {};
// 1.8.7: the window's place + size go along at the start (-ResX/-ResY = the picture, -WinX/-WinY = where): the
// game window is born at its spot. Before, it started at 1280x720 and the launcher then stretched it - a
// player's game crashed in that resize (DXGI ResizeBuffers DXGI_ERROR_INVALID_CALL, 1280x720 -> 3440x1440,
// crash report 2026-12-03). Removing the frame afterwards keeps the picture size: no resize any more.
// (also stops the game from switching to the resolution in its own settings: the command line wins)
static std::wstring (*g_split_place)(int window) = nullptr;     // set by splitscreen.h
static std::wstring split_args(int window = 0) {
    if (!g_split_on) return L"";
    return L" -windowed" + (g_split_place ? g_split_place(window) : std::wstring());
}
static bool launch_game(const Chapter& c, int window = 0, const std::wstring& name = L"", const std::wstring& color = L"", const std::wstring& room = L"") {
    if (window == 0) { keep_previous_log(c); sync_game_settings(c); }   // (more windows of one game share these: only the first)
    write_launch_mark(c);
    if (window > 0 || by_folder(c) || !*c.appid) {
        std::wstring exe = c.dir + L"\\" + c.exe;
        LaunchOpts lo = parse_launch_options(launch_options(c));
        std::wstring cmd = L"\"" + exe + L"\"" + split_args(window) + lo.args;
        EnvScope env_scope(lo.env);
        std::pair<const wchar_t*, std::wstring> envs[] = { { L"POPPYCOOP_LAUNCHED", L"1" }, { L"POPPYCOOP_NAME", name }, { L"POPPYCOOP_COLOR", color },
            { L"POPPYCOOP_ROOM", room }, { L"POPPYCOOP_INSTANCE", window > 0 ? std::to_wstring(window) : L"" } };
        for (auto& e : envs) SetEnvironmentVariableW(e.first, e.second.empty() ? nullptr : e.second.c_str());
        STARTUPINFOW si = { sizeof(si) };
        PROCESS_INFORMATION pi = {};
        BOOL ok = CreateProcessW(exe.c_str(), &cmd[0], nullptr, nullptr, FALSE, 0, nullptr, c.dir.c_str(), &si, &pi);
        for (auto& e : envs) SetEnvironmentVariableW(e.first, nullptr);
        if (!ok) return false;
        if (window >= 0 && window < 8) g_game_pid[window] = pi.dwProcessId;
        CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
        return true;
    }
    if (via_steam(c)) {
        // Steam adds the launch options set in Steam itself; the launcher's own field goes on top (arguments only)
        std::wstring own = parse_launch_options(trim(c.launch_opts)).args;
        std::wstring extra = trim(split_args() + own);
        std::wstring url = !extra.empty() ? std::wstring(L"steam://run/") + c.appid + L"//" + extra + L"/" : std::wstring(L"steam://rungameid/") + c.appid;
        g_game_pid[0] = 0;                        // started by Steam: the window keeper finds it
        return (INT_PTR)ShellExecuteW(nullptr, L"open", url.c_str(), nullptr, nullptr, SW_SHOWNORMAL) > 32;
    }
    std::wstring exe = c.dir + L"\\" + c.exe;
    LaunchOpts lo = parse_launch_options(launch_options(c));
    std::wstring cmd = L"\"" + exe + L"\"" + split_args() + lo.args;
    lo.env.push_back({ L"POPPYCOOP_LAUNCHED", L"1" });   // the mod: started by the launcher (not by Steam later)
    EnvScope env_scope(lo.env);
    STARTUPINFOW si = { sizeof(si) };
    PROCESS_INFORMATION pi = {};
    BOOL ok = CreateProcessW(exe.c_str(), &cmd[0], nullptr, nullptr, FALSE, 0, nullptr, c.dir.c_str(), &si, &pi);
    if (!ok) return false;
    g_game_pid[0] = pi.dwProcessId;
    CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
    return true;
}

// ------------------------------------------------------------------ servers + connection quality
enum class SrvKind { Relay, Direct, Host };
struct Server { SrvKind kind; std::wstring name, addr; int port; bool builtin; };

// "wss://x/y" / "x.workers.dev" -> relay; "1.2.3.4" / "host:port" -> direct (UDP, a friend hosting)
static bool parse_server(const std::wstring& raw, Server& out) {
    std::wstring a = trim(raw);
    if (a.empty()) return false;
    std::wstring l = lower(a);
    if (l.rfind(L"wss://", 0) == 0 || l.rfind(L"ws://", 0) == 0 || l.find(L".workers.dev") != std::wstring::npos) {
        if (l.rfind(L"ws", 0) != 0) a = L"wss://" + a;
        if (a.size() < 9) return false;
        out.kind = SrvKind::Relay; out.addr = a; out.port = 27777; return true;
    }
    int port = 27777;
    size_t c = a.find_last_of(L':');
    if (c != std::wstring::npos && a.find(L':') == c) {          // host:port (not an IPv6 address)
        port = _wtoi(a.substr(c + 1).c_str());
        a = a.substr(0, c);
        if (port <= 0 || port > 65535) return false;
    }
    for (wchar_t ch : a) if (!(iswalnum(ch) || ch == L'.' || ch == L'-' || ch == L':')) return false;
    out.kind = SrvKind::Direct; out.addr = a; out.port = port; return true;
}

struct Probe {
    int ms = -1, jitter = 0, loss = 0;   // average round trip, its spread, % of probes that failed
    std::wstring colo, note;             // Cloudflare datacenter / why it couldn't be measured
    bool done = false;
};

// ------------------------------------------------------------------ update check
// newest release tag on GitHub ("v1.4.3" -> "1.4.3"); empty when offline / on any error
#define RELEASES_HOST L"api.github.com"
#define RELEASES_PATH L"/repos/LuJoCoding/Poppy-Coop-Launcher/releases/latest"
#define RELEASES_PAGE L"https://github.com/LuJoCoding/Poppy-Coop-Launcher/releases/latest"
static std::wstring g_latest_zip;   // download URL of the newest release's zip (empty: unknown)
static std::wstring g_latest_exe;   // ... and of its bare PoppyCoopLauncher.exe (1.5.7+; no unzipping needed)
static std::wstring latest_release() {
    std::wstring tag;
    HINTERNET s = WinHttpOpen(L"PoppyCoopLauncher/" LAUNCHER_VERSION, WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, nullptr, nullptr, 0);
    if (!s) return tag;
    WinHttpSetTimeouts(s, 5000, 5000, 5000, 5000);
    HINTERNET c = WinHttpConnect(s, RELEASES_HOST, INTERNET_DEFAULT_HTTPS_PORT, 0);
    HINTERNET q = c ? WinHttpOpenRequest(c, L"GET", RELEASES_PATH, nullptr, nullptr, nullptr, WINHTTP_FLAG_SECURE) : nullptr;
    if (q && WinHttpSendRequest(q, L"Accept: application/vnd.github+json\r\n", (DWORD)-1L, nullptr, 0, 0, 0) && WinHttpReceiveResponse(q, nullptr)) {
        std::string body;
        char buf[4096];
        DWORD n = 0;
        while (body.size() < 256 * 1024 && WinHttpReadData(q, buf, sizeof buf, &n) && n > 0) body.append(buf, n);
        size_t k = body.find("\"tag_name\"");
        if (k != std::string::npos) {
            size_t a = body.find('"', body.find(':', k) + 1);
            size_t b = a == std::string::npos ? a : body.find('"', a + 1);
            if (a != std::string::npos && b != std::string::npos && b - a < 32) {
                std::string t = body.substr(a + 1, b - a - 1);
                if (!t.empty() && (t[0] == 'v' || t[0] == 'V')) t.erase(0, 1);
                bool okchars = !t.empty();
                for (char ch : t) if (!((ch >= '0' && ch <= '9') || ch == '.')) okchars = false;
                if (okchars) tag.assign(t.begin(), t.end());
            }
        }
        // the release's zip (only from this repository's releases)
        const std::string pre = "https://github.com/LuJoCoding/Poppy-Coop-Launcher/releases/download/";
        for (size_t u = body.find("\"browser_download_url\""); u != std::string::npos; u = body.find("\"browser_download_url\"", u + 1)) {
            size_t a = body.find('"', body.find(':', u) + 1);
            size_t b = a == std::string::npos ? a : body.find('"', a + 1);
            if (a == std::string::npos || b == std::string::npos || b - a > 300) continue;
            std::string url = body.substr(a + 1, b - a - 1);
            if (url.compare(0, pre.size(), pre) != 0) continue;
            const std::string exe_name = "/PoppyCoopLauncher.exe";
            if (g_latest_exe.empty() && url.size() > exe_name.size() && url.substr(url.size() - exe_name.size()) == exe_name)
                g_latest_exe.assign(url.begin(), url.end());
            else if (g_latest_zip.empty() && url.size() > 4 && url.substr(url.size() - 4) == ".zip")
                g_latest_zip.assign(url.begin(), url.end());
        }
    }
    if (q) WinHttpCloseHandle(q);
    if (c) WinHttpCloseHandle(c);
    WinHttpCloseHandle(s);
    return tag;
}
// download a https URL to a file (follows GitHub's redirect to its download host)
static bool http_download(const std::wstring& url, const std::wstring& file) {
    URL_COMPONENTS uc = {};
    uc.dwStructSize = sizeof uc;
    wchar_t host[256] = {}, path[2048] = {};
    uc.lpszHostName = host; uc.dwHostNameLength = 255;
    uc.lpszUrlPath = path; uc.dwUrlPathLength = 2047;
    if (!WinHttpCrackUrl(url.c_str(), 0, 0, &uc) || uc.nScheme != INTERNET_SCHEME_HTTPS) return false;
    bool ok = false;
    HINTERNET s = WinHttpOpen(L"PoppyCoopLauncher/" LAUNCHER_VERSION, WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, nullptr, nullptr, 0);
    if (!s) return false;
    WinHttpSetTimeouts(s, 10000, 10000, 15000, 30000);
    HINTERNET c = WinHttpConnect(s, host, uc.nPort, 0);
    HINTERNET q = c ? WinHttpOpenRequest(c, L"GET", path, nullptr, nullptr, nullptr, WINHTTP_FLAG_SECURE) : nullptr;
    if (q && WinHttpSendRequest(q, nullptr, 0, nullptr, 0, 0, 0) && WinHttpReceiveResponse(q, nullptr)) {
        DWORD code = 0, sz = sizeof code;
        WinHttpQueryHeaders(q, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, nullptr, &code, &sz, nullptr);
        DWORD len = 0; sz = sizeof len;                 // (0 = not said)
        if (!WinHttpQueryHeaders(q, WINHTTP_QUERY_CONTENT_LENGTH | WINHTTP_QUERY_FLAG_NUMBER, nullptr, &len, &sz, nullptr)) len = 0;
        HANDLE f = code == 200 ? CreateFileW(file.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, 0, nullptr) : INVALID_HANDLE_VALUE;
        if (f != INVALID_HANDLE_VALUE) {
            char buf[65536];
            DWORD n = 0, w = 0;
            unsigned long long total = 0;
            ok = true;
            for (;;) {
                if (!WinHttpReadData(q, buf, sizeof buf, &n)) { ok = false; break; }       // the connection broke: half an exe is no update
                if (!n) break;
                if (!WriteFile(f, buf, n, &w, nullptr) || w != n) { ok = false; break; }
                total += n;
                if (total > 200ull * 1024 * 1024) { ok = false; break; }
            }
            CloseHandle(f);
            if (total < 1024 * 1024 || (len && total != len)) ok = false;       // the real zip is several MB
        }
    }
    if (q) WinHttpCloseHandle(q);
    if (c) WinHttpCloseHandle(c);
    WinHttpCloseHandle(s);
    return ok;
}
// run a program hidden and wait (max ms); true when it exited with 0
static bool run_wait(const std::wstring& cmdline, DWORD ms) {
    STARTUPINFOW si = { sizeof si };
    si.dwFlags = STARTF_USESHOWWINDOW; si.wShowWindow = SW_HIDE;
    PROCESS_INFORMATION pi = {};
    std::wstring cl = cmdline;
    if (!CreateProcessW(nullptr, &cl[0], nullptr, nullptr, FALSE, CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi)) return false;
    DWORD r = WaitForSingleObject(pi.hProcess, ms), code = 1;
    if (r == WAIT_OBJECT_0) GetExitCodeProcess(pi.hProcess, &code);
    else TerminateProcess(pi.hProcess, 1);
    CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
    return r == WAIT_OBJECT_0 && code == 0;
}
// self-update: download the release zip, unpack it with Windows' tar (Windows 10 1803+), swap the exe.
// Returns the path of the new exe that is now in place, or "" (the caller then opens the release page).
static bool is_pe_exe(const std::wstring& f) {
    std::string head;
    if (!read_file(f, head) || head.size() < 1024 * 1024) return false;
    return head[0] == 'M' && head[1] == 'Z';
}
// unpack the release zip with Windows' tar (Windows 10 1803+) and find PoppyCoopLauncher.exe in it: at the top
// or in its one folder ("PoppyCoop_Launcher_1.5.6\\"). neu/src get the exe and the folder it is in.
static bool exe_from_zip(const std::wstring& zip_url, const std::wstring& dir, const wchar_t* sys, std::wstring& neu, std::wstring& src) {
    std::wstring zip = dir + L".zip";
    if (zip_url.empty() || !http_download(zip_url, zip)) return false;
    std::wstring tar = std::wstring(sys) + L"\\tar.exe";
    if (GetFileAttributesW(tar.c_str()) == INVALID_FILE_ATTRIBUTES) return false;
    if (!run_wait(L"\"" + tar + L"\" -xf \"" + zip + L"\" -C \"" + dir + L"\"", 60000)) return false;
    if (GetFileAttributesW(neu.c_str()) != INVALID_FILE_ATTRIBUTES) return true;
    WIN32_FIND_DATAW fd;
    HANDLE fh = FindFirstFileW((dir + L"\\*").c_str(), &fd);
    if (fh == INVALID_HANDLE_VALUE) return false;
    bool found = false;
    do {
        std::wstring n = fd.cFileName;
        if (n == L"." || n == L".." || !(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) continue;
        std::wstring cand = dir + L"\\" + n + L"\\PoppyCoopLauncher.exe";
        if (GetFileAttributesW(cand.c_str()) != INVALID_FILE_ATTRIBUTES) { src = dir + L"\\" + n; neu = cand; found = true; }
    } while (!found && FindNextFileW(fh, &fd));
    FindClose(fh);
    return found;
}
static std::wstring self_update(const std::wstring& zip_url, const std::wstring& exe_url = L"") {
    wchar_t tmp[MAX_PATH], self[MAX_PATH], sys[MAX_PATH];
    if (!GetTempPathW(MAX_PATH, tmp) || !GetModuleFileNameW(nullptr, self, MAX_PATH) || !GetSystemDirectoryW(sys, MAX_PATH)) return L"";
    std::wstring dir = std::wstring(tmp) + L"PoppyCoopUpdate";
    run_wait(L"cmd.exe /c rmdir /s /q \"" + dir + L"\"", 15000);
    CreateDirectoryW(dir.c_str(), nullptr);
    std::wstring src = dir, neu = dir + L"\\PoppyCoopLauncher.exe";
    // the bare exe (works everywhere, also under Wine/Proton which has no tar.exe), else the zip
    if (exe_url.empty() || !http_download(exe_url, neu) || !is_pe_exe(neu)) {
        DeleteFileW(neu.c_str());
        if (!exe_from_zip(zip_url, dir, sys, neu, src)) return L"";
    }
    std::wstring me = self, old = me + L".old", fresh = me + L".new";
    // the new exe is completely there before the old one is touched (57 MB: a launcher closed meanwhile left none at all)
    if (!CopyFileW(neu.c_str(), fresh.c_str(), FALSE)) { DeleteFileW(fresh.c_str()); return L""; }
    DeleteFileW(old.c_str());
    if (!MoveFileExW(me.c_str(), old.c_str(), MOVEFILE_REPLACE_EXISTING)) { DeleteFileW(fresh.c_str()); return L""; }
    bool in = false;
    for (int i = 0; i < 20 && !(in = MoveFileExW(fresh.c_str(), me.c_str(), MOVEFILE_REPLACE_EXISTING)); i++) Sleep(100);      // (a virus scanner looks at it first)
    if (!in) { MoveFileExW(old.c_str(), me.c_str(), MOVEFILE_REPLACE_EXISTING); DeleteFileW(fresh.c_str()); return L""; }
    // the readmes next to the exe too
    std::wstring folder = me.substr(0, me.find_last_of(L"\\") + 1);
    for (const wchar_t* f : { L"README_PLAYERS.txt", L"LIESMICH.txt" }) CopyFileW((src + L"\\" + f).c_str(), (folder + f).c_str(), FALSE);
    return me;
}

// Discord Rich Presence over Discord's local IPC pipe ("Playing Poppy Playtime Chapter 2 - PoppyCoop co-op").
// Needs a Discord application id (launcher.ini [Launcher] DiscordAppId=...); without one it stays off.
struct DiscordRP {
    HANDLE pipe = INVALID_HANDLE_VALUE;
    int shown = 0;                 // chapter currently shown (0 = none)
    bool frame(int op, const std::string& json) {
        if (pipe == INVALID_HANDLE_VALUE) return false;
        std::string buf(8, '\0');
        int len = (int)json.size();
        memcpy(&buf[0], &op, 4); memcpy(&buf[4], &len, 4);
        buf += json;
        DWORD w = 0;
        if (!WriteFile(pipe, buf.data(), (DWORD)buf.size(), &w, nullptr) || w != buf.size()) { close(); return false; }
        char rd[2048]; DWORD n = 0, avail = 0;      // drain the reply if there is one
        if (PeekNamedPipe(pipe, nullptr, 0, nullptr, &avail, nullptr) && avail) ReadFile(pipe, rd, sizeof rd, &n, nullptr);
        return true;
    }
    void close() { if (pipe != INVALID_HANDLE_VALUE) CloseHandle(pipe); pipe = INVALID_HANDLE_VALUE; shown = 0; }
    bool open(const std::wstring& appid) {
        for (int i = 0; i < 10 && pipe == INVALID_HANDLE_VALUE; i++) {
            std::wstring name = L"\\\\.\\pipe\\discord-ipc-" + std::to_wstring(i);
            pipe = CreateFileW(name.c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
        }
        if (pipe == INVALID_HANDLE_VALUE) return false;
        std::string id(appid.begin(), appid.end());
        if (!frame(0, "{\"v\":1,\"client_id\":\"" + id + "\"}")) return false;
        Sleep(200);
        char rd[4096]; DWORD n = 0, avail = 0;
        if (PeekNamedPipe(pipe, nullptr, 0, nullptr, &avail, nullptr) && avail) ReadFile(pipe, rd, sizeof rd, &n, nullptr);
        return true;
    }
    // chapter: 0 = clear
    void update(const std::wstring& appid, int chapter) {
        if (appid.empty() || chapter == shown) return;
        for (wchar_t c : appid) if (c < L'0' || c > L'9') return;      // ids are numbers
        if (chapter == 0) { if (pipe != INVALID_HANDLE_VALUE) frame(1, "{\"cmd\":\"SET_ACTIVITY\",\"args\":{\"pid\":" + std::to_string(GetCurrentProcessId()) + "},\"nonce\":\"c\"}"); close(); return; }
        if (pipe == INVALID_HANDLE_VALUE && !open(appid)) return;
        std::string act = "{\"cmd\":\"SET_ACTIVITY\",\"args\":{\"pid\":" + std::to_string(GetCurrentProcessId())
            + ",\"activity\":{\"details\":\"Poppy Playtime Chapter " + std::to_string(chapter) + "\",\"state\":\"Playing co-op (PoppyCoop)\",\"timestamps\":{\"start\":"
            + std::to_string((long long)time(nullptr)) + "}}},\"nonce\":\"" + std::to_string(GetTickCount()) + "\"}";
        if (frame(1, act)) shown = chapter;
    }
};

// "1.4.10" > "1.4.9"
static bool version_newer(const std::wstring& a, const std::wstring& b) {
    size_t i = 0, j = 0;
    while (i < a.size() || j < b.size()) {
        long x = 0, y = 0;
        while (i < a.size() && a[i] != L'.') x = x * 10 + (a[i++] - L'0');
        while (j < b.size() && b[j] != L'.') y = y * 10 + (b[j++] - L'0');
        if (x != y) return x > y;
        i++; j++;
    }
    return false;
}

static Probe probe_relay(const std::wstring& url) {
    Probe r;
    std::wstring host = url.substr(url.find(L"://") + 3), path = L"/";
    size_t sl = host.find(L'/');
    if (sl != std::wstring::npos) { path = host.substr(sl); host = host.substr(0, sl); }
    bool secure = lower(url).rfind(L"wss", 0) == 0;
    HINTERNET s = WinHttpOpen(L"PoppyCoopLauncher/" LAUNCHER_VERSION, WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, nullptr, nullptr, 0);
    if (!s) { r.done = true; r.note = L"no network"; return r; }
    WinHttpSetTimeouts(s, 4000, 4000, 4000, 4000);
    HINTERNET c = WinHttpConnect(s, host.c_str(), secure ? INTERNET_DEFAULT_HTTPS_PORT : INTERNET_DEFAULT_HTTP_PORT, 0);
    std::vector<int> times;
    int fails = 0;
    const int N = 6;                       // the first one sets up TLS and is not counted
    for (int i = 0; c && i < N; i++) {
        HINTERNET q = WinHttpOpenRequest(c, L"HEAD", path.c_str(), nullptr, nullptr, nullptr, secure ? WINHTTP_FLAG_SECURE : 0);
        if (!q) { fails++; continue; }
        ULONGLONG t0 = GetTickCount64();
        bool ok = WinHttpSendRequest(q, nullptr, 0, nullptr, 0, 0, 0) && WinHttpReceiveResponse(q, nullptr);
        int ms = (int)(GetTickCount64() - t0);
        if (ok) {
            if (i > 0) times.push_back(ms);
            if (r.colo.empty()) {
                wchar_t buf[128] = {}; DWORD sz = sizeof(buf);
                if (WinHttpQueryHeaders(q, WINHTTP_QUERY_CUSTOM, L"cf-ray", buf, &sz, WINHTTP_NO_HEADER_INDEX)) {
                    std::wstring ray = buf;
                    size_t d = ray.find_last_of(L'-');
                    if (d != std::wstring::npos) r.colo = ray.substr(d + 1);
                }
            }
        } else if (i > 0) fails++;
        else { WinHttpCloseHandle(q); fails = N - 1; break; }      // not even the first one: unreachable
        WinHttpCloseHandle(q);
        Sleep(120);
    }
    if (c) WinHttpCloseHandle(c);
    WinHttpCloseHandle(s);
    if (!times.empty()) {
        double sum = 0; for (int t : times) sum += t;
        double avg = sum / times.size(), dev = 0;
        for (int t : times) dev += fabs(t - avg);
        r.ms = (int)(avg + 0.5); r.jitter = (int)(dev / times.size() + 0.5);
    }
    r.loss = fails * 100 / (N - 1);
    if (r.ms < 0) r.note = L"unreachable";
    r.done = true;
    return r;
}

// ICMP ping to a friend who hosts (the game itself uses UDP, which can't be tested without the game running)
static Probe probe_direct(const std::wstring& host) {
    Probe r;
    WSADATA wd; WSAStartup(MAKEWORD(2, 2), &wd);
    ADDRINFOW hints = {}, *res = nullptr;
    hints.ai_family = AF_INET;
    if (GetAddrInfoW(host.c_str(), nullptr, &hints, &res) != 0 || !res) { r.done = true; r.note = L"address not found"; return r; }
    IPAddr ip = ((sockaddr_in*)res->ai_addr)->sin_addr.s_addr;
    FreeAddrInfoW(res);
    HANDLE h = IcmpCreateFile();
    if (h == INVALID_HANDLE_VALUE) { r.done = true; r.note = L"can't measure"; return r; }
    char data[32] = "PoppyCoop";
    std::vector<BYTE> reply(sizeof(ICMP_ECHO_REPLY) + sizeof(data) + 64);
    std::vector<int> times;
    int fails = 0;
    for (int i = 0; i < 5; i++) {
        DWORD n = IcmpSendEcho(h, ip, data, sizeof(data), nullptr, reply.data(), (DWORD)reply.size(), 1500);
        auto* er = (ICMP_ECHO_REPLY*)reply.data();
        if (n > 0 && er->Status == IP_SUCCESS) times.push_back((int)er->RoundTripTime); else fails++;
        Sleep(100);
    }
    IcmpCloseHandle(h);
    if (!times.empty()) {
        double sum = 0; for (int t : times) sum += t;
        double avg = sum / times.size(), dev = 0;
        for (int t : times) dev += fabs(t - avg);
        r.ms = (int)(avg + 0.5); r.jitter = (int)(dev / times.size() + 0.5);
    } else r.note = L"no answer to ping (it may still work)";
    r.loss = fails * 20;
    r.done = true;
    return r;
}

// 0 = unknown / unreachable, 1 poor .. 4 excellent
static int quality(const Probe& p) {
    if (!p.done || p.ms < 0) return 0;
    double score = p.ms + p.jitter * 2.0 + p.loss * 8.0;
    // the HTTPS probe also counts the relay answering, so it reads ~20-40 ms above the game's own round trip
    return score < 100 ? 4 : score < 170 ? 3 : score < 280 ? 2 : 1;
}
static const wchar_t* quality_label(int q) {
    static const wchar_t* L[] = { L"No connection", L"Poor", L"OK", L"Good", L"Excellent" };
    return L[q < 0 ? 0 : q > 4 ? 4 : q];
}

// this PC's LAN addresses (shown on "Host on this PC")
static std::wstring lan_ips() {
    std::wstring out;
    ULONG sz = 16384;
    std::vector<BYTE> buf(sz);
    if (GetAdaptersAddresses(AF_INET, GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER, nullptr,
                             (IP_ADAPTER_ADDRESSES*)buf.data(), &sz) != NO_ERROR) return out;
    for (auto* a = (IP_ADAPTER_ADDRESSES*)buf.data(); a; a = a->Next) {
        if (a->OperStatus != IfOperStatusUp || a->IfType == IF_TYPE_SOFTWARE_LOOPBACK) continue;
        for (auto* u = a->FirstUnicastAddress; u; u = u->Next) {
            wchar_t ip[64]; DWORD n = 64;
            if (WSAAddressToStringW(u->Address.lpSockaddr, u->Address.iSockaddrLength, nullptr, ip, &n) == 0) {
                if (!out.empty()) out += L", ";
                out += ip;
            }
        }
    }
    return out;
}

// ------------------------------------------------------------------ invite links: poppycoop://join/CODE
static void register_protocol() {
    wchar_t exe[MAX_PATH];
    GetModuleFileNameW(nullptr, exe, MAX_PATH);
    HKEY k;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, L"Software\\Classes\\poppycoop", 0, nullptr, 0, KEY_WRITE, nullptr, &k, nullptr) == ERROR_SUCCESS) {
        const wchar_t* d = L"URL:PoppyCoop invite";
        RegSetValueExW(k, nullptr, 0, REG_SZ, (const BYTE*)d, (DWORD)((wcslen(d) + 1) * 2));
        RegSetValueExW(k, L"URL Protocol", 0, REG_SZ, (const BYTE*)L"", 2);
        RegCloseKey(k);
    }
    if (RegCreateKeyExW(HKEY_CURRENT_USER, L"Software\\Classes\\poppycoop\\shell\\open\\command", 0, nullptr, 0, KEY_WRITE, nullptr, &k, nullptr) == ERROR_SUCCESS) {
        std::wstring cmd = std::wstring(L"\"") + exe + L"\" \"%1\"";
        RegSetValueExW(k, nullptr, 0, REG_SZ, (const BYTE*)cmd.c_str(), (DWORD)((cmd.size() + 1) * 2));
        RegCloseKey(k);
    }
}
// room code out of "poppycoop://join/ABC123", an invite text or a bare code
static std::wstring extract_code(const std::wstring& text) {
    std::wstring t = text;
    size_t p = lower(t).find(L"poppycoop://join/");
    if (p != std::wstring::npos) t = t.substr(p + 17);
    else {
        size_t q = lower(t).find(L"room code:");
        if (q != std::wstring::npos) t = t.substr(q + 10);
    }
    std::wstring code;
    for (wchar_t ch : t) {
        if (iswalnum(ch) && ch < 128) { code += (wchar_t)towupper(ch); if (code.size() >= 12) break; }
        else if (!code.empty()) break;
    }
    return code;
}
static std::wstring new_code() {
    static const wchar_t* A = L"ABCDEFGHJKMNPQRSTUVWXYZ23456789";   // no 0/O/1/I/L: easy to read out
    std::random_device rd;
    std::wstring c;
    for (int i = 0; i < 6; i++) c += A[rd() % 31];
    return c;
}
