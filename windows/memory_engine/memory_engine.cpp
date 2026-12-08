// memory_engine.cpp — native memory scanning engine for AI Cheat Engine.
// Flat C ABI for Dart FFI. Value types: 0=int32, 1=float, 2=double,
// 3=byte, 4=string (ASCII, exact match). Typed scan/read/write functions
// (me_*_t) are the real implementation; the plain int32 functions are thin
// wrappers kept for ABI compatibility.
// Build: cl.exe /LD /EHsc /O2 /MD /I C:\Users\AAA\capstone\include memory_engine.cpp C:\Users\AAA\capstone\build\Release\capstone.lib
// (/MD matches Capstone, which was built with the dynamic CRT —
// capstone.lib's directives say DEFAULTLIB:MSVCRT.)
#include <windows.h>
#include <tlhelp32.h>
#include <shellapi.h>
#include <gdiplus.h>
#include <capstone/capstone.h>
#pragma comment(lib, "gdiplus.lib")
#pragma comment(lib, "shell32.lib")
#include <vector>
#include <unordered_map>
#include <algorithm>
#include <array>
#include <cctype>
#include <set>
#include <string>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
#include <thread>

#define ME_API extern "C" __declspec(dllexport)

// Value types. Must match ValueType.index in lib/memory_engine.dart.
#define ME_INT32 0
#define ME_FLOAT 1
#define ME_DOUBLE 2
#define ME_BYTE 3
#define ME_STRING 4

struct HandleState {
    HANDLE hProcess = nullptr;
    DWORD pid = 0;
    std::vector<uint64_t> addrs;
    // Raw bytes of each result's value at the last scan (for next-scan
    // changed/unchanged/increased/decreased comparisons).
    std::vector<std::vector<uint8_t>> values;
    int scanType = ME_INT32;
    int scanValueSize = 4;  // bytes per value for the last scan
};

static std::unordered_map<int64_t, HandleState> g_handles;
static int64_t g_nextHandle = 1;

// One live what-writes watch: a worker thread debugs the target with a
// hardware write breakpoint (DR0 = address, DR7 = write, length 1/2/4/8)
// and records the address of every distinct instruction that writes to it.
struct WatchState {
    DWORD pid = 0;
    HANDLE hProcess = nullptr;
    uint64_t address = 0;
    int length = 4;
    std::thread worker;
    std::mutex mutex;
    std::vector<uint64_t> writers;
    std::atomic<bool> stop{false};
    std::atomic<bool> done{false};
    std::atomic<bool> started{false};  // DebugActiveProcess succeeded
};

static std::unordered_map<int64_t, std::unique_ptr<WatchState>> g_watches;
static std::mutex g_watchesMutex;
static int64_t g_nextWatch = 1;

// Defined below (after the disassembly helpers).
ME_API void me_what_writes_stop(int64_t watchId);

// Fixed byte size of a value type; for strings the size is the search
// string's length. Returns 0 for an unknown type or an empty string.
static int s_typeSize(int type, int strLen) {
    switch (type) {
        case ME_INT32:
        case ME_FLOAT:
            return 4;
        case ME_DOUBLE:
            return 8;
        case ME_BYTE:
            return 1;
        case ME_STRING:
            return strLen > 0 && strLen <= 64 ? strLen : 0;
        default:
            return 0;
    }
}

// Numeric comparison of two values decoded as `type`: -1/0/+1.
// Strings have no ordering — returns 0 for them.
static int s_compareNumeric(const uint8_t* a, const uint8_t* b, int type) {
    double da = 0, db = 0;
    switch (type) {
        case ME_INT32: {
            int32_t x, y;
            memcpy(&x, a, 4);
            memcpy(&y, b, 4);
            da = (double)x;
            db = (double)y;
            break;
        }
        case ME_FLOAT: {
            float x, y;
            memcpy(&x, a, 4);
            memcpy(&y, b, 4);
            da = (double)x;
            db = (double)y;
            break;
        }
        case ME_DOUBLE: {
            double x, y;
            memcpy(&x, a, 8);
            memcpy(&y, b, 8);
            da = x;
            db = y;
            break;
        }
        case ME_BYTE:
            da = (double)a[0];
            db = (double)b[0];
            break;
        default:
            return 0;
    }
    if (da < db) return -1;
    if (da > db) return 1;
    return 0;
}

static bool s_isReadable(DWORD protect) {
    if (protect & PAGE_GUARD) return false;
    if (protect & PAGE_NOACCESS) return false;
    DWORD base = protect & 0xFF;
    return base == PAGE_READONLY || base == PAGE_READWRITE ||
           base == PAGE_WRITECOPY || base == PAGE_EXECUTE_READ ||
           base == PAGE_EXECUTE_READWRITE || base == PAGE_EXECUTE_WRITECOPY;
}

// names buffer: max_count * 260 bytes, one null-terminated name per entry.
ME_API int me_list_processes(int32_t* pids, char* names, int max_count) {
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return 0;
    PROCESSENTRY32 pe;
    pe.dwSize = sizeof(pe);
    int count = 0;
    if (Process32First(snap, &pe)) {
        do {
            if (count >= max_count) break;
            pids[count] = (int32_t)pe.th32ProcessID;
            strncpy_s(names + (size_t)count * 260, 260, pe.szExeFile, _TRUNCATE);
            count++;
        } while (Process32Next(snap, &pe));
    }
    CloseHandle(snap);
    return count;
}

// ---- process icons (v1.8.4) ----

// PNG encoder CLSID lookup (GDI+). Returns 1 on success.
static int s_getPngEncoderClsid(CLSID* clsid) {
    UINT num = 0, size = 0;
    if (Gdiplus::GetImageEncodersSize(&num, &size) != Gdiplus::Ok ||
        size == 0) {
        return 0;
    }
    std::vector<uint8_t> buf(size);
    auto* info = reinterpret_cast<Gdiplus::ImageCodecInfo*>(buf.data());
    if (Gdiplus::GetImageEncoders(num, size, info) != Gdiplus::Ok) {
        return 0;
    }
    for (UINT i = 0; i < num; i++) {
        if (wcscmp(info[i].MimeType, L"image/png") == 0) {
            *clsid = info[i].Clsid;
            return 1;
        }
    }
    return 0;
}

// Encodes an HICON as PNG bytes into `out` (max_len). Returns byte count,
// or 0 on failure. GDI+ is started once, on first use.
static int s_iconToPng(HICON hIcon, uint8_t* out, int maxLen) {
    static std::once_flag gdiInit;
    static ULONG_PTR gdiToken = 0;
    std::call_once(gdiInit, [] {
        Gdiplus::GdiplusStartupInput input;
        Gdiplus::GdiplusStartup(&gdiToken, &input, nullptr);
    });
    if (gdiToken == 0) return 0;
    CLSID pngClsid;
    if (!s_getPngEncoderClsid(&pngClsid)) return 0;
    std::unique_ptr<Gdiplus::Bitmap> bmp(Gdiplus::Bitmap::FromHICON(hIcon));
    if (!bmp || bmp->GetLastStatus() != Gdiplus::Ok) return 0;
    IStream* stream = nullptr;
    if (CreateStreamOnHGlobal(nullptr, TRUE, &stream) != S_OK) return 0;
    int result = 0;
    if (bmp->Save(stream, &pngClsid, nullptr) == Gdiplus::Ok) {
        HGLOBAL hg = nullptr;
        if (GetHGlobalFromStream(stream, &hg) == S_OK && hg != nullptr) {
            SIZE_T size = GlobalSize(hg);
            if (size > 0 && size <= (SIZE_T)maxLen) {
                void* data = GlobalLock(hg);
                if (data) {
                    memcpy(out, data, size);
                    result = (int)size;
                    GlobalUnlock(hg);
                }
            }
        }
    }
    stream->Release();
    return result;
}

// Returns the PNG bytes of a process's own icon (like Task Manager shows),
// plus the exe path. `out_png` receives at most max_len PNG bytes;
// `out_path` (path_len bytes) is filled with the UTF-8 exe path whenever
// it can be determined — even when the icon is missing — so callers can
// cache "no icon" per path. Returns the PNG byte count (>0) on success,
// 0 when the process has no extractable icon or cannot be queried
// (protected/system process), -1 on bad arguments. Never throws.
ME_API int me_process_icon(int32_t pid, uint8_t* out_png, int max_len,
                           char* out_path, int path_len) {
    if (out_path == nullptr || path_len <= 0) return -1;
    out_path[0] = '\0';
    if (pid <= 0) return 0;
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE,
                           (DWORD)pid);
    if (!h) return 0;
    wchar_t wpath[MAX_PATH];
    DWORD wlen = MAX_PATH;
    if (!QueryFullProcessImageNameW(h, 0, wpath, &wlen)) {
        CloseHandle(h);
        return 0;
    }
    CloseHandle(h);
    int ulen = WideCharToMultiByte(CP_UTF8, 0, wpath, -1, out_path, path_len,
                                   nullptr, nullptr);
    if (ulen <= 0) {
        out_path[0] = '\0';
        return 0;
    }
    if (out_png == nullptr || max_len <= 0) return 0;

    HICON hIcon = nullptr;
    // Prefer the exe's own embedded icon; fall back to the shell's icon
    // (covers exes with no embedded icon — they get the default app icon).
    if (ExtractIconExW(wpath, 0, &hIcon, nullptr, 1) == 0 ||
        hIcon == nullptr) {
        SHFILEINFOW sfi{};
        if (SHGetFileInfoW(wpath, 0, &sfi, sizeof(sfi),
                           SHGFI_ICON | SHGFI_LARGEICON)) {
            hIcon = sfi.hIcon;
        }
    }
    if (hIcon == nullptr) return 0;
    int pngLen = s_iconToPng(hIcon, out_png, max_len);
    DestroyIcon(hIcon);
    return pngLen;
}

ME_API int64_t me_attach(int32_t pid) {
    HANDLE h = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ |
                               PROCESS_VM_WRITE | PROCESS_VM_OPERATION,
                           FALSE, (DWORD)pid);
    if (!h) return 0;
    int64_t id = g_nextHandle++;
    g_handles[id].hProcess = h;
    g_handles[id].pid = (DWORD)pid;
    return id;
}

ME_API void me_detach(int64_t handle) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return;
    // Stop any running what-writes watches on this process first — the
    // watch thread uses this handle, so it must be joined before the
    // handle is closed. (me_what_writes_stop is defined below.)
    {
        DWORD pid = it->second.pid;
        std::vector<int64_t> toStop;
        {
            std::lock_guard<std::mutex> lk(g_watchesMutex);
            for (auto& kv : g_watches) {
                if (kv.second->pid == pid) toStop.push_back(kv.first);
            }
        }
        for (int64_t id : toStop) me_what_writes_stop(id);
    }
    if (it->second.hProcess) CloseHandle(it->second.hProcess);
    g_handles.erase(it);
}

// Full byte-step scan of all committed readable memory for a value.
// `type`: 0=int32, 1=float, 2=double, 3=byte, 4=string. For strings,
// `value` is the string bytes and `valueLen` its length (1..64); the match
// is a byte-wise compare, so an exact string finds every occurrence.
// out_values is a flat buffer of max_count * valueSize bytes holding the
// matched bytes per hit. Returns number of hits (capped at max_count);
// -1 if not attached, 0 if the type/length is invalid.
ME_API int me_first_scan_t(int64_t handle, int type, const uint8_t* value,
                           int valueLen, uint64_t* out_addrs,
                           uint8_t* out_values, int max_count) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return -1;
    HandleState& st = it->second;
    int vsize = s_typeSize(type, valueLen);
    if (vsize <= 0 || value == nullptr) return 0;
    st.addrs.clear();
    st.values.clear();
    st.scanType = type;
    st.scanValueSize = vsize;

    MEMORY_BASIC_INFORMATION mbi;
    uint64_t addr = 0;
    const uint64_t kMaxUser = 0x7FFFFFFFFFFFULL;
    const uint64_t kChunk = 1024 * 1024;  // 1 MB reads, (vsize-1) overlap
    const uint64_t overlap = (uint64_t)(vsize - 1);
    std::vector<uint8_t> buf;
    bool full = false;

    while (addr < kMaxUser && !full) {
        SIZE_T q = VirtualQueryEx(st.hProcess, (LPCVOID)addr, &mbi, sizeof(mbi));
        if (q == 0) break;
        uint64_t base = (uint64_t)mbi.BaseAddress;
        uint64_t size = (uint64_t)mbi.RegionSize;
        if (mbi.State == MEM_COMMIT && s_isReadable(mbi.Protect)) {
            for (uint64_t off = 0; off < size && !full;) {
                uint64_t chunkSize = size - off;
                if (chunkSize > kChunk + overlap) chunkSize = kChunk + overlap;
                buf.resize((size_t)chunkSize);
                SIZE_T read = 0;
                if (ReadProcessMemory(st.hProcess, (LPCVOID)(base + off),
                                      buf.data(), (SIZE_T)chunkSize, &read) &&
                    read >= (SIZE_T)vsize) {
                    for (SIZE_T i = 0; i + (SIZE_T)vsize <= read; i++) {
                        if (memcmp(buf.data() + i, value, (size_t)vsize) ==
                            0) {
                            st.addrs.push_back(base + off + i);
                            st.values.emplace_back(buf.data() + i,
                                                 buf.data() + i + vsize);
                            if ((int)st.addrs.size() >= max_count) {
                                full = true;
                                break;
                            }
                        }
                    }
                }
                if (size - off <= kChunk) break;
                off += kChunk;
            }
        }
        if (base + size <= addr) break;  // overflow guard
        addr = base + size;
    }

    int n = (int)st.addrs.size();
    for (int i = 0; i < n; i++) {
        out_addrs[i] = st.addrs[i];
        memcpy(out_values + (size_t)i * vsize, st.values[i].data(),
               (size_t)vsize);
    }
    return n;
}

// mode: 0=changed, 1=unchanged, 2=increased, 3=decreased, 4=exact value.
// Filters the previous result set in place. Returns new count; -1 if not
// attached or the type changed since the first scan (the stored values no
// longer line up — run a new first scan instead). For mode 4 (exact), the
// value size comes from `exactLen` (strings may narrow to a different
// length); for modes 0-3 the size must match the first scan.
ME_API int me_next_scan_t(int64_t handle, int type, int mode,
                          const uint8_t* exactValue, int exactLen,
                          uint64_t* out_addrs, uint8_t* out_values,
                          int max_count) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return -1;
    HandleState& st = it->second;
    int vsize;
    if (mode == 4) {
        vsize = s_typeSize(type, exactLen);
        if (vsize <= 0 || exactValue == nullptr) return 0;
    } else {
        if (type != st.scanType) return -1;
        vsize = st.scanValueSize;
        if (vsize <= 0) return 0;
    }
    std::vector<uint64_t> na;
    std::vector<std::vector<uint8_t>> nv;
    na.reserve(st.addrs.size());
    nv.reserve(st.addrs.size());
    std::vector<uint8_t> cur((size_t)vsize);
    for (size_t i = 0; i < st.addrs.size(); i++) {
        SIZE_T read = 0;
        if (!ReadProcessMemory(st.hProcess, (LPCVOID)st.addrs[i], cur.data(),
                               (SIZE_T)vsize, &read) ||
            (int)read != vsize) {
            continue;
        }
        const uint8_t* prev = st.values[i].data();
        bool keep = false;
        switch (mode) {
            case 0:
                keep = (memcmp(cur.data(), prev, (size_t)vsize) != 0);
                break;
            case 1:
                keep = (memcmp(cur.data(), prev, (size_t)vsize) == 0);
                break;
            case 2:
                keep = (type != ME_STRING &&
                        s_compareNumeric(cur.data(), prev, type) > 0);
                break;
            case 3:
                keep = (type != ME_STRING &&
                        s_compareNumeric(cur.data(), prev, type) < 0);
                break;
            case 4:
                keep = (memcmp(cur.data(), exactValue, (size_t)vsize) == 0);
                break;
            default:
                keep = false;
                break;
        }
        if (keep) {
            na.push_back(st.addrs[i]);
            nv.emplace_back(cur.begin(), cur.end());
            if ((int)na.size() >= max_count) break;
        }
    }
    st.addrs.swap(na);
    st.values.swap(nv);
    if (mode == 4) {
        st.scanType = type;
        st.scanValueSize = vsize;
    }
    int n = (int)st.addrs.size();
    for (int i = 0; i < n; i++) {
        out_addrs[i] = st.addrs[i];
        memcpy(out_values + (size_t)i * vsize, st.values[i].data(),
               (size_t)vsize);
    }
    return n;
}

// int32 wrappers (ABI compatibility): the old functions delegate to the
// typed ones with type 0.
ME_API int me_first_scan(int64_t handle, int32_t value, uint64_t* out_addrs,
                         int32_t* out_values, int max_count) {
    uint8_t vb[4];
    memcpy(vb, &value, 4);
    return me_first_scan_t(handle, ME_INT32, vb, 4, out_addrs,
                           (uint8_t*)out_values, max_count);
}

ME_API int me_next_scan(int64_t handle, int mode, int32_t exact_value,
                        uint64_t* out_addrs, int32_t* out_values,
                        int max_count) {
    uint8_t vb[4];
    memcpy(vb, &exact_value, 4);
    return me_next_scan_t(handle, ME_INT32, mode, vb, 4, out_addrs,
                          (uint8_t*)out_values, max_count);
}

// Typed read: returns 1 on success. For strings, reads up to 64 bytes and
// stops at the first NUL; *outLen is the string length without the NUL.
// For numeric types *outLen is the fixed size.
ME_API int me_read_t(int64_t handle, int type, uint64_t addr, uint8_t* out,
                     int* outLen) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return 0;
    if (type == ME_STRING) {
        uint8_t buf[64];
        SIZE_T read = 0;
        if (!ReadProcessMemory(it->second.hProcess, (LPCVOID)addr, buf, 64,
                               &read)) {
            return 0;
        }
        int n = 0;
        while (n < (int)read && buf[n] != 0) n++;
        memcpy(out, buf, (size_t)n);
        if (outLen) *outLen = n;
        return 1;
    }
    int sz = s_typeSize(type, 0);
    if (sz <= 0) return 0;
    SIZE_T read = 0;
    if (!ReadProcessMemory(it->second.hProcess, (LPCVOID)addr, out,
                           (SIZE_T)sz, &read) ||
        (int)read != sz) {
        return 0;
    }
    if (outLen) *outLen = sz;
    return 1;
}

// Typed write: returns 1 on success. Numeric types write exactly their
// fixed size (len must match). Strings write the bytes plus a NUL
// terminator (len 1..64).
ME_API int me_write_t(int64_t handle, int type, uint64_t addr,
                      const uint8_t* value, int len) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return 0;
    if (type == ME_STRING) {
        if (value == nullptr || len <= 0 || len > 64) return 0;
        std::vector<uint8_t> buf(value, value + len);
        buf.push_back(0);
        SIZE_T written = 0;
        return WriteProcessMemory(it->second.hProcess, (LPVOID)addr,
                                  buf.data(), buf.size(), &written) &&
                       written == buf.size()
                   ? 1
                   : 0;
    }
    int sz = s_typeSize(type, 0);
    if (sz <= 0 || len != sz) return 0;
    SIZE_T written = 0;
    return WriteProcessMemory(it->second.hProcess, (LPVOID)addr, value,
                              (SIZE_T)sz, &written) &&
                   (int)written == sz
               ? 1
               : 0;
}

ME_API int me_read_int32(int64_t handle, uint64_t addr, int32_t* out) {
    return me_read_t(handle, ME_INT32, addr, (uint8_t*)out, nullptr);
}

ME_API int me_write_int32(int64_t handle, uint64_t addr, int32_t value) {
    return me_write_t(handle, ME_INT32, addr, (const uint8_t*)&value, 4);
}

// ---------- AOB (array-of-bytes) scan ----------

// Scan all committed readable memory for a byte pattern with wildcards.
// pattern: bytes to match; mask: 1 = byte must match, 0 = wildcard.
// Returns the TOTAL number of matches (may exceed maxOut); out is filled
// with the first maxOut matches. -1 if not attached, 0 if the pattern has
// no fixed byte or len <= 0. Patterns are capped by the caller (64 bytes).
// Match starts are counted once: each chunk scans only positions whose
// start lies inside its own 1 MB window; the len-1 overlap tail is picked
// up by the next chunk.
ME_API int me_aob_scan(int64_t handle, const uint8_t* pattern,
                       const uint8_t* mask, int len, uint64_t* out,
                       int maxOut) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return -1;
    if (len <= 0 || pattern == nullptr || mask == nullptr) return 0;
    int firstFixed = -1;
    for (int i = 0; i < len; i++) {
        if (mask[i]) {
            firstFixed = i;
            break;
        }
    }
    if (firstFixed < 0) return 0;  // all wildcards: nothing to anchor on
    HandleState& st = it->second;
    const uint64_t kMaxUser = 0x7FFFFFFFFFFFULL;
    const uint64_t kChunk = 1024 * 1024;
    const uint64_t overlap = (uint64_t)(len - 1);
    std::vector<uint8_t> buf;
    int total = 0;
    int stored = 0;
    MEMORY_BASIC_INFORMATION mbi;
    uint64_t addr = 0;
    while (addr < kMaxUser) {
        SIZE_T q = VirtualQueryEx(st.hProcess, (LPCVOID)addr, &mbi, sizeof(mbi));
        if (q == 0) break;
        uint64_t base = (uint64_t)mbi.BaseAddress;
        uint64_t size = (uint64_t)mbi.RegionSize;
        if (mbi.State == MEM_COMMIT && s_isReadable(mbi.Protect)) {
            for (uint64_t off = 0; off < size;) {
                uint64_t chunkSize = size - off;
                if (chunkSize > kChunk + overlap) chunkSize = kChunk + overlap;
                uint64_t windowEnd = size - off;
                if (windowEnd > kChunk) windowEnd = kChunk;
                buf.resize((size_t)chunkSize);
                SIZE_T read = 0;
                if (ReadProcessMemory(st.hProcess, (LPCVOID)(base + off),
                                      buf.data(), (SIZE_T)chunkSize, &read) &&
                    read >= (SIZE_T)len) {
                    for (SIZE_T i = 0;
                         i + (SIZE_T)len <= read && i < windowEnd; i++) {
                        if (buf[i + firstFixed] != pattern[firstFixed]) {
                            continue;
                        }
                        bool match = true;
                        for (int j = 0; j < len; j++) {
                            if (mask[j] && buf[i + j] != pattern[j]) {
                                match = false;
                                break;
                            }
                        }
                        if (match) {
                            total++;
                            if (stored < maxOut) {
                                out[stored++] = base + off + i;
                            }
                        }
                    }
                }
                if (size - off <= kChunk) break;
                off += kChunk;
            }
        }
        if (base + size <= addr) break;  // overflow guard
        addr = base + size;
    }
    return total;
}

// ---------- modules & pointer scanning ----------

struct ModuleInfo {
    char name[260];
    uint64_t base;
    uint64_t size;
};

static std::vector<ModuleInfo> s_listModules(DWORD pid) {
    std::vector<ModuleInfo> out;
    HANDLE snap =
        CreateToolhelp32Snapshot(TH32CS_SNAPMODULE | TH32CS_SNAPMODULE32, pid);
    if (snap == INVALID_HANDLE_VALUE) return out;
    MODULEENTRY32 me;
    me.dwSize = sizeof(me);
    if (Module32First(snap, &me)) {
        do {
            ModuleInfo m;
            strncpy_s(m.name, 260, me.szModule, _TRUNCATE);
            m.base = (uint64_t)me.modBaseAddr;
            m.size = (uint64_t)me.modBaseSize;
            out.push_back(m);
        } while (Module32Next(snap, &me));
    }
    CloseHandle(snap);
    return out;
}

// names buffer: max_count * 260 bytes, one null-terminated name per entry.
// Returns module count; -1 if not attached.
ME_API int me_list_modules(int64_t handle, char* names, uint64_t* bases,
                           uint64_t* sizes, int max_count) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return -1;
    auto mods = s_listModules(it->second.pid);
    int n = (int)mods.size();
    if (n > max_count) n = max_count;
    for (int i = 0; i < n; i++) {
        strncpy_s(names + (size_t)i * 260, 260, mods[i].name, _TRUNCATE);
        bases[i] = mods[i].base;
        sizes[i] = mods[i].size;
    }
    return n;
}

// One hit: a slot address whose 8-byte value points at (or just before) a
// wanted address. `wantIdx` indexes into `wanted` (sorted ascending).
struct PtrHit {
    uint64_t slot;
    uint64_t offset;  // wanted - value
    int wantIdx;
};

// Scan all readable committed memory for 8-byte aligned values V where some
// wanted address W satisfies V <= W <= V + maxOffset. A value can hit several
// wanted addresses if they are close together — all are reported.
static void s_scanForPointerTargets(HandleState& st,
                                    const std::vector<uint64_t>& wanted,
                                    uint64_t maxOffset,
                                    std::vector<PtrHit>& out, int cap) {
    if (wanted.empty() || (int)out.size() >= cap) return;
    MEMORY_BASIC_INFORMATION mbi;
    uint64_t addr = 0;
    const uint64_t kMaxUser = 0x7FFFFFFFFFFFULL;
    const uint64_t kChunk = 4 * 1024 * 1024;
    std::vector<uint8_t> buf;
    while (addr < kMaxUser && (int)out.size() < cap) {
        SIZE_T q = VirtualQueryEx(st.hProcess, (LPCVOID)addr, &mbi, sizeof(mbi));
        if (q == 0) break;
        uint64_t base = (uint64_t)mbi.BaseAddress;
        uint64_t size = (uint64_t)mbi.RegionSize;
        if (mbi.State == MEM_COMMIT && s_isReadable(mbi.Protect)) {
            uint64_t off = 0;
            while (off + 8 <= size && (int)out.size() < cap) {
                uint64_t chunkSize = size - off;
                if (chunkSize > kChunk) chunkSize = kChunk;
                chunkSize &= ~7ULL;  // keep 8-byte alignment
                if (chunkSize < 8) break;
                buf.resize((size_t)chunkSize);
                SIZE_T read = 0;
                if (ReadProcessMemory(st.hProcess, (LPCVOID)(base + off),
                                      buf.data(), (SIZE_T)chunkSize, &read) &&
                    read >= 8) {
                    read &= ~7ULL;
                    for (SIZE_T i = 0; i + 8 <= read; i += 8) {
                        uint64_t v;
                        memcpy(&v, buf.data() + i, 8);
                        // First wanted >= v, then every wanted within range.
                        auto itw =
                            std::lower_bound(wanted.begin(), wanted.end(), v);
                        for (auto it2 = itw; it2 != wanted.end(); it2++) {
                            if (*it2 - v > maxOffset) break;
                            out.push_back(PtrHit{base + off + i, *it2 - v,
                                                 (int)(it2 - wanted.begin())});
                            if ((int)out.size() >= cap) break;
                        }
                    }
                }
                off += chunkSize;
            }
        }
        if (base + size <= addr) break;  // overflow guard
        addr = base + size;
    }
}

// A partial chain: `slot` is this level's pointer-slot address, `offsets`
// are the offsets from this slot down to the target, in root->leaf order
// (offsets[0] is applied right after dereferencing the slot ABOVE this one).
struct ChainNode {
    uint64_t slot;
    std::vector<uint64_t> offsets;
};

// Find stable multi-level pointer chains to `target`.
// outChains: records of 8 uint64:
//   [0] moduleBase  [1] baseOffset  [2] nOffsets  [3..7] offsets (max 5)
// Returns number of chains found (capped at maxChains); -1 if not attached.
// A chain is complete when its root slot lands inside a loaded module image
// (module base + offset), so it survives a process restart.
ME_API int me_find_pointers(int64_t handle, uint64_t target, int maxLevel,
                            uint64_t maxOffset, uint64_t* outChains,
                            int maxChains) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return -1;
    HandleState& st = it->second;
    if (maxLevel < 1) maxLevel = 1;
    if (maxLevel > 5) maxLevel = 5;
    if (maxChains < 0) maxChains = 0;
    auto mods = s_listModules(st.pid);
    auto moduleBaseFor = [&](uint64_t addr, uint64_t* baseOut) {
        for (auto& m : mods) {
            if (addr >= m.base && addr < m.base + m.size) {
                *baseOut = m.base;
                return true;
            }
        }
        return false;
    };

    const int kCapPerLevel = 4096;
    std::set<std::string> seenChains;
    std::vector<std::array<uint64_t, 8>> chains;

    auto emitChain = [&](uint64_t slot, const std::vector<uint64_t>& offs) {
        if ((int)chains.size() >= maxChains) return;
        uint64_t modBase = 0;
        if (!moduleBaseFor(slot, &modBase)) return;
        std::string key = std::to_string(modBase) + "+" +
                          std::to_string(slot - modBase);
        for (auto o : offs) key += "," + std::to_string(o);
        if (!seenChains.insert(key).second) return;  // duplicate chain
        std::array<uint64_t, 8> rec{};
        rec[0] = modBase;
        rec[1] = slot - modBase;
        rec[2] = (uint64_t)offs.size();
        for (size_t i = 0; i < offs.size() && i < 5; i++) rec[3 + i] = offs[i];
        chains.push_back(rec);
    };

    auto nodeKey = [](uint64_t slot, const std::vector<uint64_t>& offs) {
        std::string key = std::to_string(slot);
        for (auto o : offs) key += "," + std::to_string(o);
        return key;
    };

    // Level 1: pointers at (or just before) the target.
    std::vector<ChainNode> frontier;
    {
        std::vector<uint64_t> wanted{target};
        std::vector<PtrHit> hits;
        s_scanForPointerTargets(st, wanted, maxOffset, hits, kCapPerLevel);
        for (auto& h : hits) {
            std::vector<uint64_t> offs{h.offset};
            uint64_t modBase = 0;
            if (moduleBaseFor(h.slot, &modBase)) {
                emitChain(h.slot, offs);
            } else if (maxLevel > 1) {
                frontier.push_back(ChainNode{h.slot, offs});
            }
        }
    }

    // Deeper levels: pointers at (or just before) a frontier slot.
    for (int level = 2; level <= maxLevel && !frontier.empty() &&
                        (int)chains.size() < maxChains;
         level++) {
        std::vector<uint64_t> wanted;
        wanted.reserve(frontier.size());
        for (auto& n : frontier) wanted.push_back(n.slot);
        std::sort(wanted.begin(), wanted.end());
        wanted.erase(std::unique(wanted.begin(), wanted.end()), wanted.end());
        // Map each wanted slot to all frontier nodes that use it.
        std::unordered_map<uint64_t, std::vector<int>> nodesBySlot;
        for (int i = 0; i < (int)frontier.size(); i++) {
            nodesBySlot[frontier[i].slot].push_back(i);
        }
        std::vector<PtrHit> hits;
        s_scanForPointerTargets(st, wanted, maxOffset, hits, kCapPerLevel);
        std::vector<ChainNode> next;
        std::set<std::string> seenNodes;
        for (auto& h : hits) {
            auto fit = nodesBySlot.find(wanted[h.wantIdx]);
            if (fit == nodesBySlot.end()) continue;
            for (int ni : fit->second) {
                const ChainNode& node = frontier[ni];
                std::vector<uint64_t> offs;
                offs.reserve(node.offsets.size() + 1);
                offs.push_back(h.offset);
                offs.insert(offs.end(), node.offsets.begin(),
                            node.offsets.end());
                uint64_t modBase = 0;
                if (moduleBaseFor(h.slot, &modBase)) {
                    emitChain(h.slot, offs);
                } else if (level < maxLevel) {
                    if (seenNodes.insert(nodeKey(h.slot, offs)).second) {
                        next.push_back(ChainNode{h.slot, offs});
                    }
                }
                if ((int)chains.size() >= maxChains) break;
            }
            if ((int)chains.size() >= maxChains) break;
        }
        frontier.swap(next);
    }

    int n = (int)chains.size();
    for (int i = 0; i < n; i++)
        for (int j = 0; j < 8; j++) outChains[i * 8 + j] = chains[i][j];
    return n;
}

// Resolve a pointer chain: addr = moduleBase + baseOffset, then for each
// offset: read the 8-byte pointer at addr, addr = pointer + offset.
// Returns 1 and the final address in outAddr, or 0 if the chain breaks.
ME_API int me_resolve_pointer_chain(int64_t handle, const char* moduleName,
                                    uint64_t baseOffset,
                                    const uint64_t* offsets, int nOffsets,
                                    uint64_t* outAddr) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return 0;
    auto mods = s_listModules(it->second.pid);
    uint64_t base = 0;
    bool found = false;
    for (auto& m : mods) {
        if (_stricmp(m.name, moduleName) == 0) {
            base = m.base;
            found = true;
            break;
        }
    }
    if (!found) return 0;
    uint64_t addr = base + baseOffset;
    for (int i = 0; i < nOffsets; i++) {
        uint64_t ptr = 0;
        SIZE_T read = 0;
        if (!ReadProcessMemory(it->second.hProcess, (LPCVOID)addr, &ptr, 8,
                               &read) ||
            read != 8) {
            return 0;
        }
        addr = ptr + offsets[i];
    }
    *outAddr = addr;
    return 1;
}

// ---------- disassembly (Capstone, x86-64) ----------

// Disassemble up to `count` instructions at `address` in the target.
// outAddrs/outSizes: per instruction. outMnemonic/outOperands: maxCount*64
// byte buffers. outBytesHex: maxCount*48 bytes ("48 8B 05 ..." per insn).
// Returns instructions written; -1 if not attached, 0 on read failure.
ME_API int me_disassemble(int64_t handle, uint64_t address, int count,
                          uint64_t* outAddrs, int* outSizes,
                          char* outMnemonic, char* outOperands,
                          char* outBytesHex, int maxCount) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return -1;
    if (count <= 0 || maxCount <= 0) return 0;
    if (count > maxCount) count = maxCount;
    uint8_t code[256];
    SIZE_T read = 0;
    if (!ReadProcessMemory(it->second.hProcess, (LPCVOID)address, code,
                           sizeof(code), &read) ||
        read == 0) {
        return 0;
    }
    csh csHandle;
    if (cs_open(CS_ARCH_X86, CS_MODE_64, &csHandle) != CS_ERR_OK) return 0;
    // Skip undecodable bytes instead of stopping at the first one: a data
    // address (e.g. a heap int) starts with bytes that are not valid code
    // (0x67 0x1F ...), and without this cs_disasm returns 0 instructions
    // even though the read succeeded. With skipdata the dialog still shows
    // the bytes (as .byte lines) and any real instructions after them.
    cs_option(csHandle, CS_OPT_SKIPDATA, CS_OPT_ON);
    cs_insn* insn = nullptr;
    size_t n = cs_disasm(csHandle, code, (size_t)read, address, (size_t)count,
                         &insn);
    int written = 0;
    for (size_t i = 0; i < n; i++) {
        outAddrs[i] = (uint64_t)insn[i].address;
        outSizes[i] = (int)insn[i].size;
        strncpy_s(outMnemonic + (size_t)i * 64, 64, insn[i].mnemonic,
                  _TRUNCATE);
        strncpy_s(outOperands + (size_t)i * 64, 64, insn[i].op_str,
                  _TRUNCATE);
        char* dst = outBytesHex + (size_t)i * 48;
        int pos = 0;
        for (uint16_t b = 0; b < insn[i].size && pos < 45; b++) {
            pos += sprintf_s(dst + pos, 48 - pos, "%02X%s", insn[i].bytes[b],
                             b + 1 < insn[i].size ? " " : "");
        }
        dst[pos] = '\0';
        written++;
    }
    if (n > 0) cs_free(insn, n);
    cs_close(&csHandle);
    return written;
}

// ---------- structure dissect ----------

// Float/double plausibility: finite, non-zero, and a "game-like" magnitude.
// A health of 100 read as float is a denormal (~1e-43) and fails this;
// a position of 12.5f passes. Zero is not plausible as a float — it is
// equally an int 0, and the int reading is the better guess.
static bool s_floatPlausible(float f) {
    if (!std::isfinite(f) || f == 0.0f) return false;
    float a = fabsf(f);
    return a >= 1e-4f && a <= 1e6f;
}

static bool s_doublePlausible(double d) {
    if (!std::isfinite(d) || d == 0.0) return false;
    double a = fabs(d);
    return a >= 1e-4 && a <= 1e6;
}

static bool s_isPrintableAscii(uint8_t b) {
    return b >= 0x20 && b <= 0x7E;
}

// Map the structure around `address`: read `size` bytes (4..1024) and, for
// each 4-byte-aligned offset, report the candidate interpretations:
// int32, float, double (where 8 bytes fit), a printable-ASCII string
// preview (run of 4+ chars), and whether the 8-byte value is a pointer
// into readable memory (with the target's module name when it lands in
// one). Returns the number of records written (one per 4-byte offset),
// -1 if not attached, 0 if the size is invalid or the address is
// unreadable. outString is maxRecords * 64 bytes, outPointerModule is
// maxRecords * 260 bytes.
ME_API int me_dissect(int64_t handle, uint64_t address, int size,
                      int32_t* outInt32, float* outFloat, double* outDouble,
                      uint8_t* outString, int32_t* outStrLen,
                      int32_t* outFloatPlausible, int32_t* outDoublePlausible,
                      uint64_t* outPointerTarget, int32_t* outIsPointer,
                      uint8_t* outPointerModule, int maxRecords) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return -1;
    if (size < 4 || size > 1024 || maxRecords <= 0) return 0;
    // Clamp to the readable region the address sits in, so a struct near
    // the end of a page still dissects instead of failing the whole read.
    MEMORY_BASIC_INFORMATION mbi;
    SIZE_T q = VirtualQueryEx(it->second.hProcess, (LPCVOID)address, &mbi,
                              sizeof(mbi));
    if (q == 0 || mbi.State != MEM_COMMIT || !s_isReadable(mbi.Protect)) {
        return 0;
    }
    uint64_t regionEnd = (uint64_t)mbi.BaseAddress + (uint64_t)mbi.RegionSize;
    if (address + (uint64_t)size > regionEnd) {
        size = (int)(regionEnd - address);
    }
    if (size < 4) return 0;
    std::vector<uint8_t> buf((size_t)size);
    SIZE_T read = 0;
    if (!ReadProcessMemory(it->second.hProcess, (LPCVOID)address, buf.data(),
                           (SIZE_T)size, &read) ||
        (int)read < 4) {
        return 0;
    }
    int nRecords = ((int)read - 4) / 4 + 1;
    if (nRecords > maxRecords) nRecords = maxRecords;
    auto mods = s_listModules(it->second.pid);
    for (int i = 0; i < nRecords; i++) {
        int off = i * 4;
        int32_t iv;
        float fv;
        memcpy(&iv, buf.data() + off, 4);
        memcpy(&fv, buf.data() + off, 4);
        outInt32[i] = iv;
        outFloat[i] = fv;
        outFloatPlausible[i] = s_floatPlausible(fv) ? 1 : 0;
        if (off + 8 <= (int)read) {
            double dv;
            memcpy(&dv, buf.data() + off, 8);
            outDouble[i] = dv;
            outDoublePlausible[i] = s_doublePlausible(dv) ? 1 : 0;
        } else {
            outDouble[i] = 0.0;
            outDoublePlausible[i] = 0;
        }
        // Printable-ASCII run starting at this offset (4+ chars to count).
        int run = 0;
        while (off + run < (int)read && run < 63 &&
               s_isPrintableAscii(buf[off + run])) {
            run++;
        }
        if (run >= 4) {
            memcpy(outString + (size_t)i * 64, buf.data() + off, (size_t)run);
            outString[(size_t)i * 64 + run] = '\0';
            outStrLen[i] = run;
        } else {
            outString[(size_t)i * 64] = '\0';
            outStrLen[i] = 0;
        }
        // Pointer: the 8-byte value points into committed readable memory.
        outIsPointer[i] = 0;
        outPointerTarget[i] = 0;
        outPointerModule[(size_t)i * 260] = '\0';
        if (off + 8 <= (int)read) {
            uint64_t v;
            memcpy(&v, buf.data() + off, 8);
            MEMORY_BASIC_INFORMATION pmbi;
            SIZE_T pq = VirtualQueryEx(it->second.hProcess, (LPCVOID)v,
                                       &pmbi, sizeof(pmbi));
            if (pq != 0 && pmbi.State == MEM_COMMIT &&
                s_isReadable(pmbi.Protect)) {
                outIsPointer[i] = 1;
                outPointerTarget[i] = v;
                for (const auto& m : mods) {
                    if (v >= m.base && v < m.base + m.size) {
                        strncpy_s((char*)outPointerModule + (size_t)i * 260,
                                  260, m.name, _TRUNCATE);
                        break;
                    }
                }
            }
        }
    }
    return nRecords;
}

// ---------- what-writes (hardware write breakpoint) ----------

static uint64_t s_regValue(const CONTEXT& ctx, x86_reg reg) {
    switch (reg) {
        case X86_REG_RAX:
            return ctx.Rax;
        case X86_REG_RBX:
            return ctx.Rbx;
        case X86_REG_RCX:
            return ctx.Rcx;
        case X86_REG_RDX:
            return ctx.Rdx;
        case X86_REG_RSI:
            return ctx.Rsi;
        case X86_REG_RDI:
            return ctx.Rdi;
        case X86_REG_RBP:
            return ctx.Rbp;
        case X86_REG_RSP:
            return ctx.Rsp;
        case X86_REG_R8:
            return ctx.R8;
        case X86_REG_R9:
            return ctx.R9;
        case X86_REG_R10:
            return ctx.R10;
        case X86_REG_R11:
            return ctx.R11;
        case X86_REG_R12:
            return ctx.R12;
        case X86_REG_R13:
            return ctx.R13;
        case X86_REG_R14:
            return ctx.R14;
        case X86_REG_R15:
            return ctx.R15;
        default:
            return 0;
    }
}

// True when this instruction writes to memory at `watched` (effective
// address computed from the thread's registers at the breakpoint hit).
// Needs Capstone detail mode (CS_OPT_DETAIL).
static bool s_insnWritesAddress(const cs_insn& insn, const CONTEXT& ctx,
                                uint64_t watched) {
    if (insn.detail == nullptr) return false;
    const cs_x86& x = insn.detail->x86;
    for (uint8_t i = 0; i < x.op_count; i++) {
        const cs_x86_op& op = x.operands[i];
        if (op.type != X86_OP_MEM) continue;
        if (!(op.access & CS_AC_WRITE)) continue;
        uint64_t ea = 0;
        if (op.mem.base == X86_REG_RIP) {
            // RIP-relative: effective address is next-insn + displacement.
            ea = (uint64_t)insn.address + (uint64_t)insn.size +
                 (uint64_t)(int64_t)op.mem.disp;
        } else {
            ea = s_regValue(ctx, (x86_reg)op.mem.base);
            if (op.mem.index != X86_REG_INVALID) {
                ea += s_regValue(ctx, (x86_reg)op.mem.index) *
                      (uint64_t)op.mem.scale;
            }
            ea += (uint64_t)(int64_t)op.mem.disp;
        }
        if (ea == watched) return true;
    }
    return false;
}

// True when this instruction writes to any memory (used as a fallback when
// the register context cannot prove the exact address).
static bool s_insnWritesAnyMemory(const cs_insn& insn) {
    if (insn.detail == nullptr) return false;
    const cs_x86& x = insn.detail->x86;
    for (uint8_t i = 0; i < x.op_count; i++) {
        if (x.operands[i].type == X86_OP_MEM &&
            (x.operands[i].access & CS_AC_WRITE)) {
            return true;
        }
    }
    return false;
}

// Find the instruction that wrote to `watched`, given the exception address
// `ea` from a hardware data-breakpoint hit. For a data breakpoint the CPU
// raises #DB as a trap AFTER the instruction runs, so `ea` is usually the
// NEXT instruction — the writer is the instruction ending exactly at `ea`.
// But some paths report the writer itself, so both candidates are checked:
// the instruction starting at `ea`, and any instruction ending at `ea`
// (found by decoding backwards from ea-15..ea-1). A candidate only counts
// when its memory operand's effective address is the watched address;
// otherwise the first memory-writing candidate is returned as a fallback.
static uint64_t s_findWriter(uint64_t watched, uint64_t ea, HANDLE hProc,
                             const CONTEXT& ctx) {
    csh cs;
    if (cs_open(CS_ARCH_X86, CS_MODE_64, &cs) != CS_ERR_OK) return 0;
    cs_option(cs, CS_OPT_DETAIL, CS_OPT_ON);
    uint64_t firstMemWrite = 0;

    // Candidate 1: the instruction starting at ea.
    {
        uint8_t buf[64];
        SIZE_T read = 0;
        if (ReadProcessMemory(hProc, (LPCVOID)ea, buf, sizeof(buf), &read) &&
            read >= 1) {
            cs_insn* insn = nullptr;
            size_t n = cs_disasm(cs, buf, (size_t)read, ea, 3, &insn);
            if (n > 0) {
                if (s_insnWritesAddress(insn[0], ctx, watched)) {
                    uint64_t w = (uint64_t)insn[0].address;
                    cs_free(insn, n);
                    cs_close(&cs);
                    return w;
                }
                if (firstMemWrite == 0 && s_insnWritesAnyMemory(insn[0])) {
                    firstMemWrite = (uint64_t)insn[0].address;
                }
            }
            if (n > 0) cs_free(insn, n);
        }
    }

    // Candidates 2: instructions ending exactly at ea.
    uint64_t winStart = ea >= 32 ? ea - 32 : 0;
    if (winStart != 0) {
        uint8_t window[32];
        SIZE_T wread = 0;
        if (ReadProcessMemory(hProc, (LPCVOID)winStart, window,
                              sizeof(window), &wread)) {
            for (uint64_t s = ea >= 15 ? ea - 15 : winStart; s < ea; s++) {
                if (s < winStart) continue;
                size_t off = (size_t)(s - winStart);
                size_t len = (size_t)(ea - s);
                if (off + len > (size_t)wread) continue;
                cs_insn* insn = nullptr;
                size_t n = cs_disasm(cs, window + off, len, s, 0, &insn);
                for (size_t i = 0; i < n; i++) {
                    if ((uint64_t)insn[i].address + insn[i].size == ea) {
                        if (s_insnWritesAddress(insn[i], ctx, watched)) {
                            uint64_t w = (uint64_t)insn[i].address;
                            cs_free(insn, n);
                            cs_close(&cs);
                            return w;
                        }
                        if (firstMemWrite == 0 &&
                            s_insnWritesAnyMemory(insn[i])) {
                            firstMemWrite = (uint64_t)insn[i].address;
                        }
                        break;
                    }
                }
                if (n > 0) cs_free(insn, n);
            }
        }
    }

    cs_close(&cs);
    return firstMemWrite;
}

// Debug-event loop for one watch. Runs on its own thread: attaches the
// debugger, arms DR0/DR7 (write breakpoint) on every thread, and records
// writers until stop is set or the target exits. Clears the debug registers
// and detaches before returning — the target is left running normally.
static void s_watchLoop(WatchState* w) {
    if (!DebugActiveProcess(w->pid)) {
        w->done = true;
        return;
    }
    w->started = true;

    uint64_t lenBits;
    switch (w->length) {
        case 1:
            lenBits = 0;
            break;
        case 2:
            lenBits = 1;
            break;
        case 8:
            lenBits = 2;
            break;
        default:
            lenBits = 3;
            break;
    }
    const uint64_t dr7 = 0x1ULL | (0x1ULL << 16) | (lenBits << 18);

    auto setRegs = [&](HANDLE hThread) {
        CONTEXT ctx{};
        ctx.ContextFlags = CONTEXT_DEBUG_REGISTERS;
        if (!GetThreadContext(hThread, &ctx)) return;
        ctx.Dr0 = w->address;
        ctx.Dr6 = 0;
        ctx.Dr7 = dr7;
        SetThreadContext(hThread, &ctx);
    };
    auto clearRegs = [&](HANDLE hThread) {
        CONTEXT ctx{};
        ctx.ContextFlags = CONTEXT_DEBUG_REGISTERS;
        if (!GetThreadContext(hThread, &ctx)) return;
        ctx.Dr0 = 0;
        ctx.Dr6 = 0;
        ctx.Dr7 = 0;
        SetThreadContext(hThread, &ctx);
    };
    auto forEachThread = [&](auto fn) {
        HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
        if (snap == INVALID_HANDLE_VALUE) return;
        THREADENTRY32 te;
        te.dwSize = sizeof(te);
        if (Thread32First(snap, &te)) {
            do {
                if (te.th32OwnerProcessID == w->pid) {
                    HANDLE h = OpenThread(THREAD_GET_CONTEXT |
                                              THREAD_SET_CONTEXT |
                                              THREAD_SUSPEND_RESUME,
                                          FALSE, te.th32ThreadID);
                    if (h) {
                        SuspendThread(h);
                        fn(h);
                        ResumeThread(h);
                        CloseHandle(h);
                    }
                }
            } while (Thread32Next(snap, &te));
        }
        CloseHandle(snap);
    };

    forEachThread(setRegs);

    DEBUG_EVENT ev{};
    while (!w->stop) {
        if (!WaitForDebugEventEx(&ev, 100)) continue;  // timeout: recheck stop
        DWORD cont = DBG_CONTINUE;
        switch (ev.dwDebugEventCode) {
            case CREATE_THREAD_DEBUG_EVENT: {
                // New threads need the breakpoint armed too.
                HANDLE h = ev.u.CreateThread.hThread;
                if (h) {
                    SuspendThread(h);
                    setRegs(h);
                    ResumeThread(h);
                }
                break;
            }
            case EXCEPTION_DEBUG_EVENT: {
                auto& ex = ev.u.Exception;
                if (ex.ExceptionRecord.ExceptionCode ==
                    EXCEPTION_SINGLE_STEP) {
                    uint64_t ea =
                        (uint64_t)ex.ExceptionRecord.ExceptionAddress;
                    HANDLE h = OpenThread(THREAD_GET_CONTEXT |
                                              THREAD_SET_CONTEXT |
                                              THREAD_SUSPEND_RESUME,
                                          FALSE, ev.dwThreadId);
                    CONTEXT ctx{};
                    bool haveCtx = false;
                    if (h) {
                        ctx.ContextFlags =
                            CONTEXT_FULL | CONTEXT_DEBUG_REGISTERS;
                        haveCtx = GetThreadContext(h, &ctx) != 0;
                    }
                    if (haveCtx && (ctx.Dr6 & 0x1)) {
                        uint64_t writer = s_findWriter(w->address, ea,
                                                       w->hProcess, ctx);
                        if (writer != 0) {
                            std::lock_guard<std::mutex> lk(w->mutex);
                            if (std::find(w->writers.begin(), w->writers.end(),
                                          writer) == w->writers.end()) {
                                w->writers.push_back(writer);
                            }
                        }
                        ctx.Dr6 = 0;
                        SetThreadContext(h, &ctx);
                    }
                    if (h) CloseHandle(h);
                } else if (ex.ExceptionRecord.ExceptionCode !=
                           EXCEPTION_BREAKPOINT) {
                    // Any other first-chance exception belongs to the
                    // target — let its own handlers deal with it.
                    cont = DBG_EXCEPTION_NOT_HANDLED;
                }
                break;
            }
            case EXIT_PROCESS_DEBUG_EVENT:
                w->stop = true;
                break;
            default:
                break;
        }
        ContinueDebugEvent(ev.dwProcessId, ev.dwThreadId, cont);
    }

    forEachThread(clearRegs);
    DebugActiveProcessStop(w->pid);
    w->done = true;
}

// Start watching `address` for writes. Returns a watch id (>0), or 0 if the
// handle is invalid. Whether the debugger actually attached is reported by
// me_what_writes_poll's startedOk flag (DebugActiveProcess can fail when
// another debugger is already attached). `length` is the breakpoint size
// (1/2/4/8 bytes, default 4).
ME_API int64_t me_what_writes_start(int64_t handle, uint64_t address,
                                    int length) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return 0;
    if (length != 1 && length != 2 && length != 4 && length != 8) {
        length = 4;
    }
    auto w = std::make_unique<WatchState>();
    w->pid = it->second.pid;
    w->hProcess = it->second.hProcess;
    w->address = address;
    w->length = length;
    int64_t id = g_nextWatch++;
    w->worker = std::thread(s_watchLoop, w.get());
    {
        std::lock_guard<std::mutex> lk(g_watchesMutex);
        g_watches[id] = std::move(w);
    }
    return id;
}

// Poll a watch. Returns the number of distinct writer addresses found so
// far (up to maxOut, stored in outAddrs). *isDone is 1 when the watch
// thread has finished (target exited, or stopped); *startedOk is 1 when
// the debugger attached successfully, 0 when DebugActiveProcess failed.
// Returns -1 when the watch id is unknown (already stopped).
ME_API int me_what_writes_poll(int64_t watchId, uint64_t* outAddrs,
                               int maxOut, int* isDone, int* startedOk) {
    std::lock_guard<std::mutex> lk(g_watchesMutex);
    auto it = g_watches.find(watchId);
    if (it == g_watches.end()) return -1;
    WatchState* w = it->second.get();
    std::lock_guard<std::mutex> wlk(w->mutex);
    int n = (int)w->writers.size();
    if (n > maxOut) n = maxOut;
    for (int i = 0; i < n; i++) outAddrs[i] = w->writers[i];
    if (isDone) *isDone = w->done ? 1 : 0;
    if (startedOk) *startedOk = w->started ? 1 : 0;
    return n;
}

// Stop a watch: signals the worker, joins it (it clears the debug
// registers and detaches), then frees the watch.
ME_API void me_what_writes_stop(int64_t watchId) {
    std::unique_ptr<WatchState> w;
    {
        std::lock_guard<std::mutex> lk(g_watchesMutex);
        auto it = g_watches.find(watchId);
        if (it == g_watches.end()) return;
        w = std::move(it->second);
        g_watches.erase(it);
    }
    w->stop = true;
    if (w->worker.joinable()) w->worker.join();
}

// ---------- engine detection & Unreal/Unity traversal (v1.7.0) ----------
// Reference: Cheat Engine AITools `unreal-engine` skill (GEngine/GWorld/
// GNames/GUObjectArray traversal) and `monoscript` skill (Mono/Unity
// IL2CPP class and field resolution). Only detection + traversal live
// here — full class enumeration is a later step.
// Engine kinds. Must match EngineKind.index in lib/memory_engine.dart.
#define ME_ENGINE_UNKNOWN 0
#define ME_ENGINE_UNREAL 1
#define ME_ENGINE_UNITY_IL2CPP 2
#define ME_ENGINE_UNITY_MONO 3

static std::string s_lower(const std::string& s) {
    std::string out = s;
    for (char& c : out) c = (char)tolower((unsigned char)c);
    return out;
}

static bool s_readMem(HANDLE h, uint64_t addr, void* buf, SIZE_T len) {
    SIZE_T read = 0;
    return ReadProcessMemory(h, (LPCVOID)addr, buf, len, &read) &&
           read == len;
}

static bool s_read64(HANDLE h, uint64_t addr, uint64_t* out) {
    return s_readMem(h, addr, out, 8);
}

static bool s_read32(HANDLE h, uint64_t addr, uint32_t* out) {
    return s_readMem(h, addr, out, 4);
}

// True when the address lies in a committed readable region.
static bool s_isValidPtr(HANDLE h, uint64_t addr) {
    if (addr == 0) return false;
    MEMORY_BASIC_INFORMATION mbi;
    SIZE_T q = VirtualQueryEx(h, (LPCVOID)addr, &mbi, sizeof(mbi));
    return q != 0 && mbi.State == MEM_COMMIT && s_isReadable(mbi.Protect);
}

// Scan one module's committed readable memory for a byte pattern
// (mask[i] == 1 means the byte must match). Returns the number of matches
// stored in out (capped at maxOut). A match never spans two memory
// regions — the GWorld signature and the name-table marker both live
// inside a single region, so that is fine here.
static int s_scanPatternInModule(HandleState& st, uint64_t modBase,
                                 uint64_t modSize, const uint8_t* pattern,
                                 const uint8_t* mask, int len,
                                 uint64_t* out, int maxOut) {
    if (len <= 0 || pattern == nullptr || mask == nullptr) return 0;
    int firstFixed = -1;
    for (int i = 0; i < len; i++) {
        if (mask[i]) {
            firstFixed = i;
            break;
        }
    }
    if (firstFixed < 0) return 0;  // all wildcards: nothing to anchor on
    const uint64_t kChunk = 1024 * 1024;
    const uint64_t overlap = (uint64_t)(len - 1);
    uint64_t modEnd = modBase + modSize;
    uint64_t addr = modBase;
    int stored = 0;
    std::vector<uint8_t> buf;
    MEMORY_BASIC_INFORMATION mbi;
    while (addr < modEnd) {
        SIZE_T q =
            VirtualQueryEx(st.hProcess, (LPCVOID)addr, &mbi, sizeof(mbi));
        if (q == 0) break;
        uint64_t base = (uint64_t)mbi.BaseAddress;
        uint64_t size = (uint64_t)mbi.RegionSize;
        uint64_t regionEnd = base + size;
        if (regionEnd > modEnd) regionEnd = modEnd;
        if (mbi.State == MEM_COMMIT && s_isReadable(mbi.Protect) &&
            base < modEnd) {
            for (uint64_t off = base; off < regionEnd;) {
                uint64_t chunkSize = regionEnd - off;
                if (chunkSize > kChunk + overlap) chunkSize = kChunk + overlap;
                uint64_t windowEnd = regionEnd - off;
                if (windowEnd > kChunk) windowEnd = kChunk;
                buf.resize((size_t)chunkSize);
                SIZE_T read = 0;
                if (ReadProcessMemory(st.hProcess, (LPCVOID)off, buf.data(),
                                      (SIZE_T)chunkSize, &read) &&
                    read >= (SIZE_T)len) {
                    for (SIZE_T i = 0;
                         i + (SIZE_T)len <= read && i < windowEnd; i++) {
                        if (buf[i + firstFixed] != pattern[firstFixed]) {
                            continue;
                        }
                        bool match = true;
                        for (int j = 0; j < len; j++) {
                            if (mask[j] && buf[i + j] != pattern[j]) {
                                match = false;
                                break;
                            }
                        }
                        if (match && stored < maxOut) {
                            out[stored++] = off + i;
                        }
                    }
                }
                if (regionEnd - off <= kChunk) break;
                off += kChunk;
            }
        }
        if (base + size <= addr) break;  // overflow guard
        addr = base + size;
    }
    return stored;
}

// Find candidate GWorld pointers (UWorld*): every signature match whose
// RIP-relative target holds a non-null pointer into committed readable
// memory. A match alone is NOT proof — real code contains look-alike
// `mov rax, [rip+..]` / `mov rcx, [rax+..]` sequences whose resolved
// pointer happens to be readable. The real validation is the walk
// (s_walkToPawn): detect_engine only needs one candidate to exist, while
// me_ue_find_player tries each candidate until one walks all the way to
// a pawn. Returns the number of candidates stored (capped at maxOut,
// deduplicated by value).
//   Pattern 1: 48 8B 05 ?? ?? ?? ?? 48 8B 88 ?? ?? 00 00
//     mov rax, [rip+rel32] ; mov rcx, [rax+disp32]
//   Pattern 2: 48 8B 1D ?? ?? ?? ?? 48 85 DB 74 ?? 48 8B 83
//     mov rbx, [rip+rel32] ; test rbx,rbx ; jz .. ; mov rax, [rbx+..]
static int s_findGWorldCandidates(HandleState& st,
                                  const std::vector<ModuleInfo>& mods,
                                  uint64_t* out, int maxOut) {
    if (mods.empty() || maxOut <= 0) return 0;
    // Main module first, then modules with "Engine" in the name, then the
    // rest — GWorld usually lives in the game exe or the Engine DLL.
    std::vector<size_t> order;
    order.push_back(0);
    for (size_t i = 1; i < mods.size(); i++) {
        if (s_lower(mods[i].name).find("engine") != std::string::npos) {
            order.push_back(i);
        }
    }
    for (size_t i = 1; i < mods.size(); i++) {
        if (s_lower(mods[i].name).find("engine") == std::string::npos) {
            order.push_back(i);
        }
    }
    static const uint8_t kPat1[] = {0x48, 0x8B, 0x05, 0, 0, 0, 0,
                                    0x48, 0x8B, 0x88, 0, 0, 0x00, 0x00};
    static const uint8_t kMask1[] = {1, 1, 1, 0, 0, 0, 0,
                                     1, 1, 1, 0, 0, 1, 1};
    static const uint8_t kPat2[] = {0x48, 0x8B, 0x1D, 0, 0, 0, 0,
                                    0x48, 0x85, 0xDB, 0x74, 0,
                                    0x48, 0x8B, 0x83};
    static const uint8_t kMask2[] = {1, 1, 1, 0, 0, 0, 0,
                                     1, 1, 1, 1, 0, 1, 1, 1};
    uint64_t matches[64];
    int stored = 0;
    for (size_t idx : order) {
        const ModuleInfo& m = mods[idx];
        for (int p = 0; p < 2 && stored < maxOut; p++) {
            const uint8_t* pat = p == 0 ? kPat1 : kPat2;
            const uint8_t* msk = p == 0 ? kMask1 : kMask2;
            int patLen = p == 0 ? 14 : 15;
            int n = s_scanPatternInModule(st, m.base, m.size, pat, msk,
                                          patLen, matches, 64);
            for (int i = 0; i < n && stored < maxOut; i++) {
                int32_t rel = 0;
                if (!s_readMem(st.hProcess, matches[i] + 3, &rel, 4)) {
                    continue;
                }
                uint64_t target = matches[i] + 7 + (int64_t)rel;
                uint64_t gworld = 0;
                if (!s_read64(st.hProcess, target, &gworld)) continue;
                if (gworld == 0 || !s_isValidPtr(st.hProcess, gworld)) {
                    continue;
                }
                bool dup = false;
                for (int j = 0; j < stored; j++) {
                    if (out[j] == gworld) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) out[stored++] = gworld;
            }
        }
    }
    return stored;
}

// Read a pointer field and validate it: non-null and pointing into
// committed readable memory. Returns false on any failure — the caller
// tries the next candidate offset or gives up, never a guessed address.
static bool s_readPtrField(HANDLE h, uint64_t base, uint64_t offset,
                           uint64_t* out) {
    uint64_t v = 0;
    if (!s_read64(h, base + offset, &v)) return false;
    if (v == 0 || !s_isValidPtr(h, v)) return false;
    *out = v;
    return true;
}

// Detect the engine of the attached process. Unity first — the runtime
// DLL name is unambiguous (GameAssembly.dll = IL2CPP, mono.dll =
// Mono) — then Unreal via the GWorld signature scan, else unknown.
// Returns 1; -1 when not attached. *outKind is one of ME_ENGINE_*;
// *outModuleName/*outModuleBase describe the module the answer came from
// (the game exe for Unreal, the runtime DLL for Unity, empty/0 for
// unknown).
ME_API int me_detect_engine(int64_t handle, int32_t* outKind,
                            char* outModuleName, uint64_t* outModuleBase) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return -1;
    HandleState& st = it->second;
    auto mods = s_listModules(st.pid);
    int kind = ME_ENGINE_UNKNOWN;
    const ModuleInfo* hit = nullptr;
    for (const auto& m : mods) {
        if (s_lower(m.name) == "gameassembly.dll") {
            kind = ME_ENGINE_UNITY_IL2CPP;
            hit = &m;
            break;
        }
    }
    if (kind == ME_ENGINE_UNKNOWN) {
        for (const auto& m : mods) {
            std::string low = s_lower(m.name);
            if (low == "mono.dll" || low == "mono-2.0-bdwgc.dll") {
                kind = ME_ENGINE_UNITY_MONO;
                hit = &m;
                break;
            }
        }
    }
    if (kind == ME_ENGINE_UNKNOWN) {
        uint64_t candidates[32];
        if (s_findGWorldCandidates(st, mods, candidates, 32) > 0) {
            kind = ME_ENGINE_UNREAL;
            hit = mods.empty() ? nullptr : &mods[0];
        }
    }
    if (outKind) *outKind = kind;
    if (outModuleName) {
        if (hit) {
            strncpy_s(outModuleName, 260, hit->name, _TRUNCATE);
        } else {
            outModuleName[0] = '\0';
        }
    }
    if (outModuleBase) *outModuleBase = hit ? hit->base : 0;
    return 1;
}

// Walk one GWorld candidate to the player pawn:
// GWorld -> OwningGameInstance -> LocalPlayers[0] -> PlayerController
// -> AcknowledgedPawn (UE4/UE5 layout from the AITools unreal-engine
// skill). Every step is validated; any failure returns false — the
// caller tries the next GWorld candidate or gives up, never a guessed
// address.
//   UWorld.OwningGameInstance: 0x1B8 (UE4) or 0x1C0 (UE5)
//   UGameInstance.LocalPlayers TArray: data 0x38, count 0x40
//   ULocalPlayer.PlayerController: 0x30
//   APlayerController.AcknowledgedPawn: 0x2A0 (UE4), 0x330/0x338 (UE5)
static bool s_walkToPawn(HandleState& st, uint64_t gworld,
                         uint64_t* outPawn) {
    static const uint64_t kGameInstanceOffs[] = {0x1B8, 0x1C0};
    uint64_t gameInstance = 0;
    for (uint64_t off : kGameInstanceOffs) {
        if (s_readPtrField(st.hProcess, gworld, off, &gameInstance)) break;
    }
    if (gameInstance == 0) return false;
    uint64_t playersData = 0;
    uint32_t playersCount = 0;
    if (!s_read64(st.hProcess, gameInstance + 0x38, &playersData)) {
        return false;
    }
    if (!s_read32(st.hProcess, gameInstance + 0x40, &playersCount)) {
        return false;
    }
    if (playersData == 0 || playersCount == 0 || playersCount > 64) {
        return false;
    }
    if (!s_isValidPtr(st.hProcess, playersData)) return false;
    uint64_t localPlayer = 0;
    if (!s_readPtrField(st.hProcess, playersData, 0, &localPlayer)) {
        return false;
    }
    uint64_t controller = 0;
    if (!s_readPtrField(st.hProcess, localPlayer, 0x30, &controller)) {
        return false;
    }
    static const uint64_t kPawnOffs[] = {0x2A0, 0x330, 0x338};
    uint64_t pawn = 0;
    for (uint64_t off : kPawnOffs) {
        if (s_readPtrField(st.hProcess, controller, off, &pawn)) break;
    }
    if (pawn == 0) return false;
    *outPawn = pawn;
    return true;
}

// Walk GWorld -> OwningGameInstance -> LocalPlayers[0] -> PlayerController
// -> AcknowledgedPawn. Tries every GWorld candidate in turn — the walk
// itself is the validation, so a look-alike signature that resolves to a
// readable pointer still fails here unless the whole chain validates.
// Returns 1 and stores the pawn address in *outPawn, or 0 (the caller
// reports "unsupported UE layout").
ME_API int me_ue_find_player(int64_t handle, uint64_t* outPawn) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end() || outPawn == nullptr) return 0;
    HandleState& st = it->second;
    auto mods = s_listModules(st.pid);
    uint64_t candidates[32];
    int n = s_findGWorldCandidates(st, mods, candidates, 32);
    for (int i = 0; i < n; i++) {
        if (s_walkToPawn(st, candidates[i], outPawn)) return 1;
    }
    return 0;
}

// Locate the simulated name table: the 8 bytes "UE_NAMES" in the main
// module, followed immediately by a pointer to an array of const char*
// names. Real UE games keep names in the FNamePool — parsing that is a
// future step; for them this returns false and me_ue_object_name reports
// "name table not located" instead of guessing.
static bool s_findNameTable(HandleState& st,
                            const std::vector<ModuleInfo>& mods,
                            uint64_t* outTable) {
    if (mods.empty()) return false;
    static const uint8_t kMarker[] = {'U', 'E', '_', 'N', 'A', 'M', 'E',
                                      'S'};
    static const uint8_t kMask[] = {1, 1, 1, 1, 1, 1, 1, 1};
    uint64_t matches[8];
    int n = s_scanPatternInModule(st, mods[0].base, mods[0].size, kMarker,
                                  kMask, 8, matches, 8);
    for (int i = 0; i < n; i++) {
        uint64_t table = 0;
        if (s_read64(st.hProcess, matches[i] + 8, &table) && table != 0 &&
            s_isValidPtr(st.hProcess, table)) {
            *outTable = table;
            return true;
        }
    }
    return false;
}

// Read the name of the UObject at `address`: its FName index lives at
// +0x18 (UObject layout: VTable 0x00, ObjectFlags 0x08, InternalIndex
// 0x0C, ClassPrivate 0x10, NamePrivate 0x18, OuterPrivate 0x20).
// Returns 1 and stores the NUL-terminated name in outName, or 0 when the
// name table is not located or the name cannot be read.
ME_API int me_ue_object_name(int64_t handle, uint64_t address,
                             char* outName, int maxLen) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end() || outName == nullptr || maxLen <= 0) {
        return 0;
    }
    HandleState& st = it->second;
    int32_t nameIndex = 0;
    if (!s_read32(st.hProcess, address + 0x18, (uint32_t*)&nameIndex)) {
        return 0;
    }
    if (nameIndex < 0 || nameIndex > 100000) return 0;
    auto mods = s_listModules(st.pid);
    uint64_t table = 0;
    if (!s_findNameTable(st, mods, &table)) return 0;
    uint64_t strPtr = 0;
    if (!s_read64(st.hProcess, table + (uint64_t)nameIndex * 8, &strPtr)) {
        return 0;
    }
    if (strPtr == 0 || !s_isValidPtr(st.hProcess, strPtr)) return 0;
    // Names are short; one 64-byte read covers them. (A longer read could
    // cross a page boundary and fail on a short string near the edge.)
    char buf[64];
    if (!s_readMem(st.hProcess, strPtr, buf, 64)) return 0;
    buf[63] = '\0';
    strncpy_s(outName, (size_t)maxLen, buf, _TRUNCATE);
    return 1;
}

// Parse the PE export table of a loaded module (read from the target's
// memory at the module base) and list the exported names starting with
// `prefix`, one NUL-terminated name per 128-byte slot in outNames.
// Returns the number stored (capped at maxNames), or -1 when the export
// table cannot be parsed at all.
static int s_listModuleExports(HandleState& st, uint64_t modBase,
                               const char* prefix, char* outNames,
                               int maxNames) {
    uint16_t mz = 0;
    if (!s_readMem(st.hProcess, modBase, &mz, 2) || mz != 0x5A4D) {
        return -1;
    }
    int32_t lfanew = 0;
    if (!s_read32(st.hProcess, modBase + 0x3C, (uint32_t*)&lfanew)) {
        return -1;
    }
    if (lfanew <= 0 || lfanew > 4096) return -1;
    uint64_t nt = modBase + (uint64_t)lfanew;
    uint32_t sig = 0;
    if (!s_read32(st.hProcess, nt, &sig) || sig != 0x00004550) {
        return -1;  // "PE\0\0"
    }
    uint16_t optMagic = 0;
    if (!s_readMem(st.hProcess, nt + 24, &optMagic, 2)) return -1;
    if (optMagic != 0x20B) return -1;  // PE32+ only (64-bit games)
    // Export directory is data directory [0], at optional header + 112.
    uint64_t dd = nt + 24 + 112;
    uint32_t expRva = 0;
    if (!s_read32(st.hProcess, dd, &expRva)) return -1;
    if (expRva == 0) return -1;
    uint64_t expDir = modBase + expRva;
    uint32_t numNames = 0, addrNames = 0;
    // IMAGE_EXPORT_DIRECTORY: NumberOfNames at +24, AddressOfNames at +32.
    if (!s_read32(st.hProcess, expDir + 24, &numNames)) return -1;
    if (!s_read32(st.hProcess, expDir + 32, &addrNames)) return -1;
    if (numNames == 0 || numNames > 100000) return -1;
    size_t prefixLen = strlen(prefix);
    int stored = 0;
    uint32_t limit = numNames > 512 ? 512 : numNames;
    for (uint32_t i = 0; i < limit && stored < maxNames; i++) {
        uint32_t nameRva = 0;
        if (!s_read32(st.hProcess, modBase + addrNames + (uint64_t)i * 4,
                      &nameRva)) {
            break;
        }
        // Read the name in 16-byte chunks until the NUL — a single long
        // read could cross a page boundary and fail on a short name near
        // the edge of its section.
        char name[128];
        name[0] = '\0';
        bool gotName = false;
        for (int chunk = 0; chunk < 8 && !gotName; chunk++) {
            char part[16];
            if (!s_readMem(st.hProcess,
                           modBase + nameRva + (uint64_t)chunk * 16, part,
                           16)) {
                break;
            }
            for (int k = 0; k < 16; k++) {
                name[chunk * 16 + k] = part[k];
                if (part[k] == '\0') {
                    gotName = true;
                    break;
                }
            }
        }
        if (!gotName) continue;  // name longer than 127 or unreadable
        name[127] = '\0';
        if (strncmp(name, prefix, prefixLen) == 0) {
            strncpy_s(outNames + (size_t)stored * 128, 128, name,
                      _TRUNCATE);
            stored++;
        }
    }
    return stored;
}

// Unity runtime info: find GameAssembly.dll (IL2CPP) or mono.dll (Mono),
// parse its export table, and list the exported il2cpp_* / mono_*
// runtime functions — the entry point for class/field resolution.
// Returns 1 on success (Unity found), 0 when not a Unity game, -1 when
// not attached. *outCount may be 0 when the module was found but its
// export table could not be parsed.
ME_API int me_unity_info(int64_t handle, int32_t* outKind,
                         uint64_t* outModuleBase, char* outNames,
                         int maxNames, int32_t* outCount) {
    auto it = g_handles.find(handle);
    if (it == g_handles.end()) return -1;
    HandleState& st = it->second;
    auto mods = s_listModules(st.pid);
    int kind = ME_ENGINE_UNKNOWN;
    uint64_t base = 0;
    const char* prefix = nullptr;
    for (const auto& m : mods) {
        if (s_lower(m.name) == "gameassembly.dll") {
            kind = ME_ENGINE_UNITY_IL2CPP;
            base = m.base;
            prefix = "il2cpp_";
            break;
        }
    }
    if (kind == ME_ENGINE_UNKNOWN) {
        for (const auto& m : mods) {
            std::string low = s_lower(m.name);
            if (low == "mono.dll" || low == "mono-2.0-bdwgc.dll") {
                kind = ME_ENGINE_UNITY_MONO;
                base = m.base;
                prefix = "mono_";
                break;
            }
        }
    }
    if (outKind) *outKind = kind;
    if (outModuleBase) *outModuleBase = base;
    if (outCount) *outCount = 0;
    if (kind == ME_ENGINE_UNKNOWN || prefix == nullptr) return 0;
    int n = s_listModuleExports(st, base, prefix, outNames, maxNames);
    if (n < 0) n = 0;
    if (outCount) *outCount = n;
    return 1;
}
