// trainer_template.cpp - standalone trainer for the AI Cheat Engine.
// Built once with MSVC (cl.exe) and shipped next to ai_cheat_engine.exe
// as trainer.exe. The app's "Export trainer" copies this exe plus a
// <name>.ctj table file (the app's own table JSON + a "hotkey" per entry)
// plus memory_engine.dll into a folder the user can give to a friend.
//
// The trainer:
//   - waits for the game process by name (retries until it starts),
//   - attaches through memory_engine.dll (me_attach / me_resolve_pointer_chain
//     / me_read_t / me_write_t - the same exports the app uses),
//   - shows each cheat with its hotkey and on/off state in a small window,
//   - toggles a cheat on its hotkey (RegisterHotKey, F1..F12) or on a
//     double-click in the list; while ON it re-writes the frozen value
//     every 250 ms, re-resolving pointer chains on every tick, so a cheat
//     keeps working after the game restarts,
//   - marks entries it cannot resolve/read as unavailable instead of
//     crashing, and goes back to "waiting for the game" when the game
//     exits, re-attaching when it starts again.
// Single-player only, like the app. No network, no global hooks beyond
// RegisterHotKey for the assigned cheat keys.
// Build: cl.exe /EHsc /O2 /MD trainer_template.cpp user32.lib gdi32.lib
//   /link /OUT:trainer.exe
#include <windows.h>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>
#include <fstream>
#include <sstream>
#include <algorithm>

// ---------- tiny JSON parser (machine-generated tables only) ----------
struct Json {
    enum Type { Null, Bool, Num, Str, Arr, Obj } type = Null;
    bool b = false;
    double num = 0;
    std::string str;
    std::vector<Json> arr;
    std::vector<std::pair<std::string, Json>> obj;
    const Json* find(const char* key) const {
        if (type != Obj) return nullptr;
        for (auto& kv : obj)
            if (kv.first == key) return &kv.second;
        return nullptr;
    }
};

struct JsonParser {
    const char* p;
    explicit JsonParser(const char* s) : p(s) {}
    void ws() {
        while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    }
    bool parse(Json& out) {
        ws();
        if (!value(out)) return false;
        ws();
        return *p == '\0';
    }
    bool value(Json& out) {
        ws();
        if (*p == '{') return object(out);
        if (*p == '[') return array(out);
        if (*p == '"') {
            std::string s;
            if (!str(s)) return false;
            out.type = Json::Str;
            out.str = s;
            return true;
        }
        if (strncmp(p, "true", 4) == 0) {
            p += 4;
            out.type = Json::Bool;
            out.b = true;
            return true;
        }
        if (strncmp(p, "false", 5) == 0) {
            p += 5;
            out.type = Json::Bool;
            out.b = false;
            return true;
        }
        if (strncmp(p, "null", 4) == 0) {
            p += 4;
            out.type = Json::Null;
            return true;
        }
        return number(out);
    }
    bool object(Json& out) {
        out.type = Json::Obj;
        p++;  // {
        ws();
        if (*p == '}') {
            p++;
            return true;
        }
        while (true) {
            ws();
            std::string k;
            if (*p != '"' || !str(k)) return false;
            ws();
            if (*p != ':') return false;
            p++;
            Json v;
            if (!value(v)) return false;
            out.obj.emplace_back(k, v);
            ws();
            if (*p == ',') {
                p++;
                continue;
            }
            if (*p == '}') {
                p++;
                return true;
            }
            return false;
        }
    }
    bool array(Json& out) {
        out.type = Json::Arr;
        p++;  // [
        ws();
        if (*p == ']') {
            p++;
            return true;
        }
        while (true) {
            Json v;
            if (!value(v)) return false;
            out.arr.push_back(v);
            ws();
            if (*p == ',') {
                p++;
                continue;
            }
            if (*p == ']') {
                p++;
                return true;
            }
            return false;
        }
    }
    bool str(std::string& out) {
        if (*p != '"') return false;
        p++;
        while (*p && *p != '"') {
            if (*p == '\\' && p[1]) {
                p++;
                switch (*p) {
                    case 'n': out += '\n'; break;
                    case 't': out += '\t'; break;
                    case 'r': out += '\r'; break;
                    default: out += *p; break;
                }
                p++;
            } else {
                out += *p++;
            }
        }
        if (*p != '"') return false;
        p++;
        return true;
    }
    bool number(Json& out) {
        char* end = nullptr;
        double v = strtod(p, &end);
        if (end == p) return false;
        p = end;
        out.type = Json::Num;
        out.num = v;
        return true;
    }
};

// ---------- trainer data ----------
enum { T_INT32 = 0, T_FLOAT = 1, T_DOUBLE = 2, T_BYTE = 3, T_STRING = 4 };

struct TrainerEntry {
    std::string description;
    std::string typeName = "int32";
    int typeCode = T_INT32;
    bool hasChain = false;
    std::string module;
    uint64_t baseOffset = 0;
    std::vector<uint64_t> offsets;
    uint64_t rawAddress = 0;
    bool frozen = false;  // has a frozen value to apply
    std::vector<uint8_t> valueBytes;
    std::string valueDisplay;
    int hotkeyVk = 0;  // VK_F1..VK_F12, or 0 = none
    std::string hotkeyLabel;
    bool on = false;
    bool available = false;
    uint64_t resolvedAddr = 0;
};

static std::string g_processName;
static std::vector<TrainerEntry> g_entries;
static std::string g_exeDir;   // folder of this trainer exe
static std::string g_exeBase;  // exe file name without extension
static std::string g_logPath;
static std::string g_tablePath;
static HWND g_hList = nullptr;
static HWND g_hStatus = nullptr;
static bool g_tableLoaded = false;
static std::string g_tableError;

static void logLine(const std::string& msg) {
    SYSTEMTIME st;
    GetLocalTime(&st);
    char ts[16];
    snprintf(ts, sizeof(ts), "%02d:%02d:%02d", st.wHour, st.wMinute,
             st.wSecond);
    std::ofstream f(g_logPath, std::ios::app);
    if (f) f << "[" << ts << "] " << msg << "\n";
}

static std::string toLowerStr(std::string s) {
    for (auto& c : s) c = (char)tolower((unsigned char)c);
    return s;
}

static int typeCodeFor(const std::string& name) {
    if (name == "float") return T_FLOAT;
    if (name == "double") return T_DOUBLE;
    if (name == "byte") return T_BYTE;
    if (name == "string") return T_STRING;
    return T_INT32;
}

static int typeSize(int code) {
    switch (code) {
        case T_INT32:
        case T_FLOAT: return 4;
        case T_DOUBLE: return 8;
        case T_BYTE: return 1;
        default: return 0;
    }
}

// Encode a frozen JSON value into the bytes me_write_t expects.
static bool encodeFrozen(const Json& v, int typeCode,
                         std::vector<uint8_t>& out, std::string& display) {
    if (typeCode == T_STRING) {
        if (v.type != Json::Str) return false;
        out.assign(v.str.begin(), v.str.end());
        display = v.str;
        return !out.empty() && out.size() <= 64;
    }
    if (v.type != Json::Num) return false;
    double d = v.num;
    if (typeCode == T_INT32 || typeCode == T_BYTE) {
        int64_t iv = (int64_t)d;
        if (typeCode == T_BYTE) {
            if (iv < 0 || iv > 255) return false;
            out = {(uint8_t)iv};
            display = std::to_string(iv);
            return true;
        }
        if (iv < -2147483648LL || iv > 2147483647LL) return false;
        int32_t i32 = (int32_t)iv;
        uint8_t* b = (uint8_t*)&i32;
        out.assign(b, b + 4);
        display = std::to_string(i32);
        return true;
    }
    if (typeCode == T_FLOAT) {
        float f = (float)d;
        uint8_t* b = (uint8_t*)&f;
        out.assign(b, b + 4);
        char buf[32];
        snprintf(buf, sizeof(buf), "%.7g", (double)f);
        display = buf;
        return true;
    }
    // double
    uint8_t* b = (uint8_t*)&d;
    out.assign(b, b + 8);
    char buf[32];
    snprintf(buf, sizeof(buf), "%.17g", d);
    display = buf;
    return true;
}

static bool parseTable(const std::string& text) {
    Json root;
    JsonParser parser(text.c_str());
    if (!parser.parse(root)) {
        g_tableError = "Table file is not valid JSON.";
        return false;
    }
    const Json* proc = root.find("process");
    if (!proc || proc->type != Json::Str || proc->str.empty()) {
        g_tableError = "Table file has no process name.";
        return false;
    }
    g_processName = proc->str;
    const Json* entries = root.find("entries");
    if (!entries || entries->type != Json::Arr) {
        g_tableError = "Table file has no entries list.";
        return false;
    }
    for (const Json& e : entries->arr) {
        TrainerEntry te;
        const Json* d = e.find("description");
        te.description =
            (d && d->type == Json::Str) ? d->str : "cheat";
        const Json* t = e.find("type");
        te.typeName = (t && t->type == Json::Str) ? t->str : "int32";
        te.typeCode = typeCodeFor(te.typeName);
        const Json* chain = e.find("chain");
        if (chain && chain->type == Json::Obj) {
            const Json* mod = chain->find("module");
            const Json* base = chain->find("baseOffset");
            const Json* offs = chain->find("offsets");
            if (mod && mod->type == Json::Str && base &&
                base->type == Json::Str && offs &&
                offs->type == Json::Arr && !offs->arr.empty()) {
                te.hasChain = true;
                te.module = mod->str;
                te.baseOffset =
                    strtoull(base->str.c_str(), nullptr, 0);
                for (const Json& o : offs->arr) {
                    if (o.type != Json::Str) {
                        te.hasChain = false;
                        break;
                    }
                    te.offsets.push_back(
                        strtoull(o.str.c_str(), nullptr, 0));
                }
            }
        }
        if (!te.hasChain) {
            const Json* addr = e.find("address");
            if (addr && addr->type == Json::Str) {
                te.rawAddress =
                    strtoull(addr->str.c_str(), nullptr, 0);
            }
        }
        const Json* frozen = e.find("frozen");
        const Json* fv = e.find("frozenValue");
        if (frozen && frozen->type == Json::Bool && frozen->b && fv) {
            if (encodeFrozen(*fv, te.typeCode, te.valueBytes,
                             te.valueDisplay)) {
                te.frozen = true;
            }
        }
        const Json* hk = e.find("hotkey");
        if (hk && hk->type == Json::Str && hk->str.size() >= 2 &&
            hk->str[0] == 'F') {
            int n = atoi(hk->str.c_str() + 1);
            if (n >= 1 && n <= 12) {
                te.hotkeyVk = VK_F1 + (n - 1);
                te.hotkeyLabel = hk->str;
            }
        }
        g_entries.push_back(te);
    }
    if (g_entries.empty()) {
        g_tableError = "Table file has no entries.";
        return false;
    }
    return true;
}

// ---------- memory_engine.dll ----------
typedef int32_t (*PFN_list_processes)(int32_t*, char*, int32_t);
typedef int64_t (*PFN_attach)(int32_t);
typedef void (*PFN_detach)(int64_t);
typedef int32_t (*PFN_resolve_chain)(int64_t, const char*, uint64_t,
                                     uint64_t*, int32_t, uint64_t*);
typedef int32_t (*PFN_read_t)(int64_t, int32_t, uint64_t, uint8_t*,
                              int32_t*);
typedef int32_t (*PFN_write_t)(int64_t, int32_t, uint64_t, const uint8_t*,
                               int32_t);

static HMODULE g_dll = nullptr;
static PFN_list_processes p_list = nullptr;
static PFN_attach p_attach = nullptr;
static PFN_detach p_detach = nullptr;
static PFN_resolve_chain p_resolve = nullptr;
static PFN_read_t p_read = nullptr;
static PFN_write_t p_write = nullptr;
static int64_t g_handle = 0;
static int g_pid = 0;
static HANDLE g_procWait = nullptr;  // SYNCHRONIZE handle on the game
static DWORD g_lastPollMs = 0;
static bool g_attachFailedLogged = false;

static bool loadEngine() {
    std::string path = g_exeDir + "\\memory_engine.dll";
    g_dll = LoadLibraryA(path.c_str());
    if (!g_dll) return false;
    p_list = (PFN_list_processes)GetProcAddress(g_dll, "me_list_processes");
    p_attach = (PFN_attach)GetProcAddress(g_dll, "me_attach");
    p_detach = (PFN_detach)GetProcAddress(g_dll, "me_detach");
    p_resolve = (PFN_resolve_chain)GetProcAddress(
        g_dll, "me_resolve_pointer_chain");
    p_read = (PFN_read_t)GetProcAddress(g_dll, "me_read_t");
    p_write = (PFN_write_t)GetProcAddress(g_dll, "me_write_t");
    return p_list && p_attach && p_detach && p_resolve && p_read &&
           p_write;
}

static void detachGame(const char* why) {
    if (g_handle) {
        p_detach(g_handle);
        g_handle = 0;
    }
    if (g_procWait) {
        CloseHandle(g_procWait);
        g_procWait = nullptr;
    }
    g_pid = 0;
    for (auto& e : g_entries) {
        e.available = false;
        e.resolvedAddr = 0;
    }
    if (why) logLine(why);
}

static bool resolveEntry(TrainerEntry& e, uint64_t& outAddr) {
    if (!g_handle) return false;
    uint64_t addr = 0;
    if (e.hasChain) {
        uint64_t* offs = e.offsets.empty()
                             ? nullptr
                             : (uint64_t*)e.offsets.data();
        if (p_resolve(g_handle, e.module.c_str(), e.baseOffset, offs,
                      (int32_t)e.offsets.size(), &addr) != 1) {
            return false;
        }
    } else if (e.rawAddress != 0) {
        addr = e.rawAddress;
    } else {
        return false;
    }
    // Availability = the value can actually be read right now.
    uint8_t buf[64];
    int32_t len = 0;
    if (p_read(g_handle, e.typeCode, addr, buf, &len) != 1) return false;
    outAddr = addr;
    return true;
}

static void refreshEntries() {
    for (auto& e : g_entries) {
        uint64_t addr = 0;
        bool ok = resolveEntry(e, addr);
        if (ok != e.available || (ok && addr != e.resolvedAddr)) {
            e.available = ok;
            e.resolvedAddr = ok ? addr : 0;
            if (!ok && e.on) {
                // Keep the ON state - the game may come back - but say so.
                char buf[256];
                snprintf(buf, sizeof(buf),
                         "%s unavailable while ON (chain/address broke)",
                         e.description.c_str());
                logLine(buf);
            }
        }
    }
}

static void applyFrozen() {
    for (auto& e : g_entries) {
        if (!e.on || !e.available || e.resolvedAddr == 0) continue;
        p_write(g_handle, e.typeCode, e.resolvedAddr,
                e.valueBytes.data(), (int32_t)e.valueBytes.size());
    }
}

static bool pollForGame() {
    int32_t pids[1024];
    char names[1024 * 260];
    int n = p_list(pids, names, 1024);
    std::string want = toLowerStr(g_processName);
    for (int i = 0; i < n; i++) {
        std::string name = names + i * 260;
        if (toLowerStr(name) == want) {
            int64_t h = p_attach(pids[i]);
            if (!h) {
                if (!g_attachFailedLogged) {
                    logLine("Could not attach to " + g_processName +
                            " - try running the trainer as administrator.");
                    g_attachFailedLogged = true;
                }
                return false;
            }
            g_attachFailedLogged = false;
            g_handle = h;
            g_pid = pids[i];
            g_procWait = OpenProcess(SYNCHRONIZE, FALSE, g_pid);
            char buf[256];
            snprintf(buf, sizeof(buf), "Attached to %s (%d)",
                     g_processName.c_str(), g_pid);
            logLine(buf);
            refreshEntries();
            for (auto& e : g_entries) {
                char eb[300];
                snprintf(eb, sizeof(eb), "  %s: %s",
                         e.description.c_str(),
                         e.available ? "available" : "unavailable");
                logLine(eb);
            }
            return true;
        }
    }
    return false;
}

// ---------- UI ----------
static std::string entryLine(const TrainerEntry& e) {
    std::string hk = e.hotkeyLabel.empty() ? "-" : e.hotkeyLabel;
    std::string state;
    if (!e.frozen) {
        state = "[---]";
    } else if (e.on) {
        state = "[ON ]";
    } else {
        state = "[off]";
    }
    std::string line = hk + "  " + state + "  " + e.description;
    if (e.frozen) {
        line += " = " + e.valueDisplay;
    } else {
        line += "  (no frozen value)";
    }
    if (!e.available) line += "  (unavailable)";
    return line;
}

static void refreshUi() {
    if (!g_hList || !g_hStatus) return;
    // Rebuild the list only when a line changed (keeps the selection).
    int count = (int)SendMessageA(g_hList, LB_GETCOUNT, 0, 0);
    bool same = count == (int)g_entries.size() ||
                (!g_tableLoaded && count == 1);
    if (same && g_tableLoaded) {
        for (int i = 0; i < (int)g_entries.size() && i < count; i++) {
            char buf[512];
            SendMessageA(g_hList, LB_GETTEXT, i, (LPARAM)buf);
            if (entryLine(g_entries[i]) != buf) {
                same = false;
                break;
            }
        }
    }
    if (!same) {
        int sel = (int)SendMessageA(g_hList, LB_GETCURSEL, 0, 0);
        SendMessageA(g_hList, LB_RESETCONTENT, 0, 0);
        if (!g_tableLoaded) {
            SendMessageA(g_hList, LB_ADDSTRING, 0,
                         (LPARAM)g_tableError.c_str());
        } else {
            for (auto& e : g_entries) {
                std::string line = entryLine(e);
                SendMessageA(g_hList, LB_ADDSTRING, 0, (LPARAM)line.c_str());
            }
        }
        if (sel >= 0 && sel < (int)g_entries.size()) {
            SendMessageA(g_hList, LB_SETCURSEL, sel, 0);
        }
    }
    std::string status;
    if (!g_tableLoaded) {
        status = g_tableError;
    } else if (!g_handle) {
        status = "Waiting for " + g_processName + " - start the game.";
    } else {
        int on = 0, unavail = 0;
        for (auto& e : g_entries) {
            if (e.on) on++;
            if (!e.available) unavail++;
        }
        char buf[256];
        snprintf(buf, sizeof(buf),
                 "Attached to %s (%d) - %d cheat(s) on, %d unavailable",
                 g_processName.c_str(), g_pid, on, unavail);
        status = buf;
    }
    char cur[512];
    GetWindowTextA(g_hStatus, cur, sizeof(cur));
    if (status != cur) SetWindowTextA(g_hStatus, status.c_str());
}

static void toggleEntry(int idx) {
    if (idx < 0 || idx >= (int)g_entries.size()) return;
    TrainerEntry& e = g_entries[idx];
    if (!e.frozen) return;  // nothing to apply
    e.on = !e.on;
    if (e.on && e.available && e.resolvedAddr != 0) {
        p_write(g_handle, e.typeCode, e.resolvedAddr,
                e.valueBytes.data(), (int32_t)e.valueBytes.size());
    }
    logLine(std::string(e.hotkeyLabel.empty() ? e.description
                                              : e.hotkeyLabel + " " +
                                                    e.description) +
            (e.on ? " ON" : " OFF") +
            (e.on ? " (" + e.valueDisplay + ")" : ""));
    refreshUi();
}

static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_CREATE: {
            HFONT font = (HFONT)GetStockObject(DEFAULT_GUI_FONT);
            g_hList = CreateWindowExA(0, "LISTBOX", nullptr,
                                      WS_CHILD | WS_VISIBLE | WS_VSCROLL |
                                          LBS_NOTIFY | LBS_HASSTRINGS,
                                      8, 8, 464, 300, hwnd,
                                      (HMENU)100, nullptr, nullptr);
            SendMessageA(g_hList, WM_SETFONT, (WPARAM)font, TRUE);
            g_hStatus = CreateWindowExA(
                0, "STATIC", "Starting...",
                WS_CHILD | WS_VISIBLE | SS_LEFT, 8, 316, 464, 28, hwnd,
                (HMENU)101, nullptr, nullptr);
            SendMessageA(g_hStatus, WM_SETFONT, (WPARAM)font, TRUE);
            SetTimer(hwnd, 1, 250, nullptr);
            return 0;
        }
        case WM_TIMER: {
            DWORD now = GetTickCount();
            if (g_handle) {
                if (g_procWait &&
                    WaitForSingleObject(g_procWait, 0) ==
                        WAIT_OBJECT_0) {
                    detachGame(("Process exited - waiting for " +
                                g_processName)
                                   .c_str());
                } else {
                    refreshEntries();
                    applyFrozen();
                }
            } else if (g_tableLoaded && now - g_lastPollMs >= 1000) {
                g_lastPollMs = now;
                pollForGame();
            }
            refreshUi();
            return 0;
        }
        case WM_HOTKEY: {
            int id = (int)wp - 100;
            toggleEntry(id);
            return 0;
        }
        case WM_COMMAND: {
            if (LOWORD(wp) == 100 && HIWORD(wp) == LBN_DBLCLK) {
                int sel = (int)SendMessageA(g_hList, LB_GETCURSEL, 0, 0);
                toggleEntry(sel);
            }
            return 0;
        }
        case WM_SIZE: {
            if (g_hList) {
                MoveWindow(g_hList, 8, 8, LOWORD(lp) - 16,
                           HIWORD(lp) - 52, TRUE);
            }
            if (g_hStatus) {
                MoveWindow(g_hStatus, 8, HIWORD(lp) - 36,
                           LOWORD(lp) - 16, 28, TRUE);
            }
            return 0;
        }
        case WM_DESTROY: {
            KillTimer(hwnd, 1);
            for (int i = 0; i < (int)g_entries.size(); i++) {
                if (g_entries[i].hotkeyVk)
                    UnregisterHotKey(hwnd, 100 + i);
            }
            if (g_handle) detachGame(nullptr);
            logLine("Trainer closed.");
            PostQuitMessage(0);
            return 0;
        }
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

int WINAPI WinMain(HINSTANCE hInst, HINSTANCE, LPSTR, int nCmdShow) {
    char exePath[MAX_PATH];
    GetModuleFileNameA(nullptr, exePath, MAX_PATH);
    std::string full = exePath;
    size_t slash = full.find_last_of("\\/");
    g_exeDir = (slash == std::string::npos) ? "." : full.substr(0, slash);
    std::string file =
        (slash == std::string::npos) ? full : full.substr(slash + 1);
    size_t dot = file.find_last_of('.');
    g_exeBase = (dot == std::string::npos) ? file : file.substr(0, dot);
    g_logPath = g_exeDir + "\\" + g_exeBase + ".log";
    g_tablePath = g_exeDir + "\\" + g_exeBase + ".ctj";

    logLine("Trainer started - " + g_exeBase + ".exe");

    if (!loadEngine()) {
        g_tableError =
            "Could not load memory_engine.dll - keep it next to the "
            "trainer.";
        logLine(g_tableError);
    } else {
        std::ifstream in(g_tablePath);
        if (!in) {
            g_tableError = "No table file found: " + g_exeBase +
                           ".ctj - put the .ctj next to the trainer.";
            logLine(g_tableError);
        } else {
            std::stringstream ss;
            ss << in.rdbuf();
            if (parseTable(ss.str())) {
                g_tableLoaded = true;
                char buf[256];
                snprintf(buf, sizeof(buf),
                         "Loaded %s: %d cheat(s) for %s",
                         (g_exeBase + ".ctj").c_str(),
                         (int)g_entries.size(), g_processName.c_str());
                logLine(buf);
            } else {
                logLine("Table failed to load: " + g_tableError);
            }
        }
    }

    WNDCLASSA wc = {};
    wc.lpfnWndProc = WndProc;
    wc.hInstance = hInst;
    wc.lpszClassName = "AceTrainerWindow";
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    if (!RegisterClassA(&wc)) return 1;

    std::string title = "Trainer - " +
                        (g_processName.empty() ? std::string("no game")
                                               : g_processName);
    HWND hwnd = CreateWindowExA(
        0, "AceTrainerWindow", title.c_str(),
        WS_OVERLAPPEDWINDOW & ~WS_MAXIMIZEBOX, CW_USEDEFAULT, CW_USEDEFAULT,
        496, 380, nullptr, nullptr, hInst, nullptr);
    if (!hwnd) {
        // No desktop (e.g. launched from a service/session 0): the
        // window cannot exist, so log and exit instead of hanging.
        logLine("Could not create the trainer window - no desktop.");
        return 1;
    }
    if (g_tableLoaded) {
        for (int i = 0; i < (int)g_entries.size(); i++) {
            if (g_entries[i].hotkeyVk && g_entries[i].frozen) {
                if (!RegisterHotKey(hwnd, 100 + i, 0,
                                    (UINT)g_entries[i].hotkeyVk)) {
                    logLine("Hotkey " + g_entries[i].hotkeyLabel +
                            " is already in use - double-click the cheat "
                            "instead.");
                }
            }
        }
    }
    ShowWindow(hwnd, nCmdShow);
    UpdateWindow(hwnd);
    MSG msg;
    while (GetMessageA(&msg, nullptr, 0, 0)) {
        TranslateMessage(&msg);
        DispatchMessageA(&msg);
    }
    return 0;
}
