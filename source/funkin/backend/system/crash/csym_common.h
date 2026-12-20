#ifndef CSYM_COMMON_H
#define CSYM_COMMON_H

// csym_common.h -- platform-neutral core of the native crash reporter.
// Included by every NativeCrash<Platform> implementation: the Windows side is
// NativeCrashWindows.hx, the future Linux/macOS side is NativeCrashPosix.hx.
// Platform-specific code (dbghelp, RtlVirtualUnwind, signal handling) stays in
// those files; everything here compiles on all cpp targets.
//
// Contents:
//   crash.sym table     load() + findExact/findFloor/findLn + formatFrameSym
//                       (crash.sym is the shared cross-platform format that
//                       MakeSym.hx writes, so -Dcrash_sym works on any target)
//   name prettification loadSourceMethods + stripDecoration/spellings/
//                       displayName/prettifyName -- the runtime mirror of
//                       tools/sym/MakeSym.hx, shared by run-time symbol sources
//   line mapping        hxLineFor (generated .cpp line -> .hx line via HXLINE())
//   exe-relative paths  exeDir/objDirFor/findPathSeg (lime output layout)
//   report helpers      append/appendf/splitClassMethod/isWrapperSymbol --
//                       platform-neutral pieces reused by NativeCrash<Platform>

#include <cstdio>
#include <cstdarg>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

#ifdef _WIN32
#include <windows.h>
#define CSYM_SEP '\\'
#else
#include <dlfcn.h>
#include <unistd.h>
#define CSYM_SEP '/'
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
#endif

#ifndef MAX_PATH
#define MAX_PATH 1024
#endif

namespace csym {

// ---- crash.sym table (shared cross-platform format, written by MakeSym.hx) ----
static std::vector<unsigned char> g_blob;
static const uint32_t* g_fn = 0;      // rva, nameOff
static const uint32_t* g_ln = 0;      // rva, line, fileOff
static const char* g_pool = 0;
static uint32_t g_fnCount = 0;
static uint32_t g_lnCount = 0;
static uintptr_t g_base = 0;
static uint32_t g_baseSize = 0;       // main module SizeOfImage, 0 when unknown
static bool g_ready = false;          // crash.sym loaded (CRASH_SYM builds only)

// Why no symbol source is available, when that is the case; rendered as a
// framed note after the STACK section of crash reports. Empty = symbols loaded.
static char g_symNote[256] = {0};

static void symNote(const char* s) {
    snprintf(g_symNote, sizeof(g_symNote), "%s", s);
}

// directory of the running executable, with a trailing separator
static void exeDir(char* out, size_t cap) {
#ifdef _WIN32
    GetModuleFileNameA(0, out, (DWORD)cap);
    char* p = strrchr(out, '\\');
    if (p) p[1] = 0; else out[0] = 0;
#elif defined(__APPLE__)
    uint32_t size = (uint32_t)cap;
    if (_NSGetExecutablePath(out, &size) != 0) { out[0] = 0; return; }
    char* p = strrchr(out, '/');
    if (p) p[1] = 0; else out[0] = 0;
#else
    ssize_t n = readlink("/proc/self/exe", out, cap - 1);
    if (n <= 0) { out[0] = 0; return; }
    out[n] = 0;
    char* p = strrchr(out, '/');
    if (p) p[1] = 0; else out[0] = 0;
#endif
}

// the exe dir parent + "obj" (lime layout, absolute and normalized), derived from
// the exe location alone -- every machine rebuild resolves it with zero config.
// Shared by symbol-source search paths and the local obj/src fallback of hxLineFor.
static void objDirFor(char* out, size_t cap) {
    char dir[MAX_PATH];
    exeDir(dir, MAX_PATH);
    char parent[MAX_PATH];
    snprintf(parent, sizeof(parent), "%s", dir);
    char* slash = strrchr(parent, CSYM_SEP);   // the separator after "bin"
    if (slash) *slash = 0;
    slash = strrchr(parent, CSYM_SEP);         // separator before "bin"
    if (slash) slash[1] = 0;                   // keep it: "...windows/"
    snprintf(out, cap, "%sobj", parent);
}

// first occurrence of "<sep><seg><sep>" in s, compared char-wise
static const char* findPathSeg(const char* s, const char* seg, int len) {
    for (const char* q = s; *q; ++q)
        if (q[0] == CSYM_SEP && !memcmp(q + 1, seg, len) && q[1 + len] == CSYM_SEP) return q;
    return 0;
}

static const char* poolStr(uint32_t off) { return g_pool + off; }

// exact match on function start
static const uint32_t* findExact(uint32_t rva) {
    uint32_t lo = 0, hi = g_fnCount;
    while (lo < hi) {
        uint32_t mid = (lo + hi) / 2;
        if (g_fn[mid * 2] < rva) lo = mid + 1; else hi = mid;
    }
    if (lo < g_fnCount && g_fn[lo * 2] == rva) return &g_fn[lo * 2];
    return 0;
}

// greatest entry <= rva, accepted only when it is within maxDelta bytes
static const uint32_t* findFloor(uint32_t rva, uint32_t maxDelta) {
    uint32_t lo = 0, hi = g_fnCount;
    while (lo < hi) {
        uint32_t mid = (lo + hi) / 2;
        if (g_fn[mid * 2] <= rva) lo = mid + 1; else hi = mid;
    }
    if (lo == 0) return 0;
    const uint32_t* e = &g_fn[(lo - 1) * 2];
    if (rva - e[0] > maxDelta) return 0;
    return e;
}

// greatest line entry <= rva
static const uint32_t* findLn(uint32_t rva) {
    uint32_t lo = 0, hi = g_lnCount;
    while (lo < hi) {
        uint32_t mid = (lo + hi) / 2;
        if (g_ln[mid * 3] <= rva) lo = mid + 1; else hi = mid;
    }
    if (lo == 0) return 0;
    return &g_ln[(lo - 1) * 3];
}

// reads crash.sym next to the executable; the module base is resolved per
// platform (Windows module handle, POSIX dladdr on an address in this file).
// Header (little endian, 24 bytes):
//   u32 magic "CSY2", u32 fnCount, u32 lnCount, u32 poolSize,
//   u32 exeTimeDateStamp, u32 exeImageSize
// The exe fields bind the table to the binary it was generated from; a stale
// sym from another link is rejected instead of silently resolving wrong names.
static bool load() {
    char dir[MAX_PATH];
    exeDir(dir, MAX_PATH);
    char path[MAX_PATH];
    snprintf(path, sizeof(path), "%scrash.sym", dir);

    FILE* f = fopen(path, "rb");
    if (!f) { symNote("crash.sym not found next to the executable (CRASH_SYM build)"); return false; }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (n < 24) { fclose(f); symNote("crash.sym is too small or corrupt"); return false; }

    g_blob.resize((size_t)n);
    size_t got = fread(g_blob.data(), 1, (size_t)n, f);
    fclose(f);
    if (got != (size_t)n) { symNote("crash.sym could not be read"); return false; }

    const uint32_t* h = (const uint32_t*)g_blob.data();
    if (h[0] != 0x32535943) { symNote("crash.sym is corrupt or from another build"); return false; }   // "CSY2"
    g_fnCount = h[1];
    g_lnCount = h[2];
    uint32_t poolSize = h[3];
    uint32_t exeStamp = h[4];
    uint32_t exeImageSize = h[5];

    size_t need = 24 + (size_t)g_fnCount * 8 + (size_t)g_lnCount * 12 + poolSize;
    if (need > g_blob.size()) { symNote("crash.sym is truncated or corrupt"); return false; }

    g_fn = h + 6;
    g_ln = (const uint32_t*)(g_blob.data() + 24 + (size_t)g_fnCount * 8);
    g_pool = (const char*)(g_blob.data() + 24 + (size_t)g_fnCount * 8 + (size_t)g_lnCount * 12);
#ifdef _WIN32
    g_base = (uintptr_t)GetModuleHandleA(0);
    g_baseSize = 0;
    uint32_t liveStamp = 0;
    uint32_t liveSize = 0;
    // identity comes from the live image headers, so a rebuilt exe cannot reuse
    // a symbol table produced for the previous link
    IMAGE_DOS_HEADER* dos = (IMAGE_DOS_HEADER*)g_base;
    if (dos && dos->e_magic == 0x5A4D) {
        IMAGE_NT_HEADERS* nt = (IMAGE_NT_HEADERS*)((char*)g_base + dos->e_lfanew);
        if (nt->Signature == 0x00004550) {
            liveStamp = nt->FileHeader.TimeDateStamp;
            liveSize = nt->OptionalHeader.SizeOfImage;
        }
    }
    g_baseSize = liveSize;
    if (exeStamp != liveStamp || exeImageSize != liveSize) {
        symNote("crash.sym does not match this executable (stale or wrong build)");
        g_ready = false;
        return false;
    }
#else
    Dl_info info;
    if (dladdr((void*)&exeDir, &info) && info.dli_fbase) g_base = (uintptr_t)info.dli_fbase;
#endif
    g_ready = true;
    return true;
}

static void append(char* out, size_t cap, const char* s) {
    size_t len = strlen(out);
    if (len + 1 >= cap) return;
    strncat(out, s, cap - len - 1);
}

static void appendf(char* out, size_t cap, const char* fmt, ...) {
    char tmp[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(tmp, sizeof(tmp), fmt, ap);
    va_end(ap);
    append(out, cap, tmp);
}

// splits "Class.method" / "pkg.Class.method" at the last dot; false when the
// symbol is not a method shape (free C function etc., not useful for CallStack)
static bool splitClassMethod(const char* pretty, char* cls, size_t ccap, char* method, size_t mcap) {
    const char* last = strrchr(pretty, 46); // .
    if (!last || last == pretty || last[1] == 0) return false;
    size_t len = (size_t)(last - pretty);
    if (len >= ccap) len = ccap - 1;
    memcpy(cls, pretty, len);
    cls[len] = 0;
    snprintf(method, mcap, "%s", last + 1);
    return true;
}

// ---- name prettification (runtime mirror of tools/sym/MakeSym.hx) ----
// Run-time symbol sources hand over raw C++ names and generated .cpp lines; the
// same cleanup MakeSym applies to crash.sym runs here: decoration stripping
// checked against source-methods.txt, and HXLINE() macros read out of obj/src
// to map the reported line back to the .hx source.
static std::unordered_map<std::string, bool> g_srcFull;       // pkg.Class.method
static std::unordered_map<std::string, int> g_srcShortCount;  // Class.method -> occurrences
static bool g_srcMethodsReady = false;

// repo root sits four levels up from export/<build>/<platform>/bin/<exe>
static void loadSourceMethods() {
    char exePath[MAX_PATH];
#ifdef _WIN32
    GetModuleFileNameA(0, exePath, (DWORD)sizeof(exePath));
#else
    ssize_t n = readlink("/proc/self/exe", exePath, sizeof(exePath) - 1);
    if (n <= 0) return;
    exePath[n] = 0;
#endif
    for (int i = 0; i < 4; ++i) {
        char* s = strrchr(exePath, CSYM_SEP);
        if (!s) return;
        *s = 0;
    }
    char path[MAX_PATH];
    snprintf(path, sizeof(path), "%s%ctools%csym%csource-methods.txt", exePath, CSYM_SEP, CSYM_SEP, CSYM_SEP);
    FILE* f = fopen(path, "rb");
    if (!f) return;
    char line[512];
    while (fgets(line, sizeof(line), f)) {
        size_t n = strlen(line);
        while (n && (line[n - 1] == '\n' || line[n - 1] == '\r' || line[n - 1] == ' ')) line[--n] = 0;
        if (n == 0 || line[0] == '#') continue;
        g_srcFull[line] = true;
        const char* last = strrchr(line, '.');
        const char* second = 0;
        if (last) for (const char* q = line; (q = strchr(q, '.')) != 0 && q < last; ++q) second = q;
        char short_[256];
        snprintf(short_, sizeof(short_), "%s", second ? second + 1 : line);
        ++g_srcShortCount[short_];
    }
    fclose(f);
    g_srcMethodsReady = true;
}

// strips hxcpp name decorations on one segment (MakeSym.stripDecoration).
// A leading "__" is never stripped here: whether it is real is decided by the
// source-methods check, not by guessing.
static void stripDecoration(char* s) {
    for (int guard = 0; guard < 8; ++guard) {
        bool changed = false;
        size_t n = strlen(s);
        if (n > 4 && !strncmp(s, "_hx_", 4)) { memmove(s, s + 4, n - 3); changed = true; }
        else if (n > 4 && s[0] == 'h' && s[1] == 'x' && s[2] == '_' && s[3] == '_') { memmove(s, s + 3, n - 2); changed = true; }
        else if (n > 10 && !strncmp(s, "_HX_SUPER__", 10)) { memmove(s, s + 10, n - 9); changed = true; }
        char* mid = strstr(s, "__hx_");
        if (mid > s) { memmove(mid, mid + 5, strlen(mid + 5) + 1); changed = true; }
        n = strlen(s);
        if (n > 4 && (!strncmp(s + n - 4, "_obj", 4) || !strncmp(s + n - 4, "_HSC", 4) || !strncmp(s + n - 4, "_HSX", 4))) {
            s[n - 4] = 0; changed = true;
        }
        n = strlen(s);
        while (n > 1 && s[n - 1] == '_') { s[--n] = 0; changed = true; }
        if (!changed) break;
    }
}

// all plausible undecorated spellings of one name (MakeSym.spellings)
static int spellings(const char* in, char out[][128]) {
    int count = 0;
    char cur[128];
    snprintf(cur, sizeof(cur), "%s", in);
    snprintf(out[count++], 128, "%s", cur);
    for (int guard = 0; guard < 12 && count < 16; ++guard) {
        char next[128]; next[0] = 0;
        size_t n = strlen(cur);
        if (n > 2 && cur[0] == '_' && cur[1] == '_') snprintf(next, sizeof(next), "%s", cur + 2);
        else if (n > 4 && !strncmp(cur, "_hx_", 4)) snprintf(next, sizeof(next), "%s", cur + 4);
        else if (n > 3 && !strncmp(cur, "hx_", 3)) snprintf(next, sizeof(next), "%s", cur + 3);
        else if (n > 10 && !strncmp(cur, "HX_SUPER__", 10)) snprintf(next, sizeof(next), "%s", cur + 10);
        else if (n > 11 && !strncmp(cur, "_HX_SUPER__", 11)) snprintf(next, sizeof(next), "%s", cur + 11);
        else if (n > 4 && !strncmp(cur + n - 4, "_dyn", 4)) snprintf(next, sizeof(next), "%.*s", (int)(n - 4), cur);
        else if (n > 5 && !strncmp(cur + n - 5, "_Impl", 5)) snprintf(next, sizeof(next), "%.*s", (int)(n - 5), cur);
        if (!next[0] || !strcmp(next, cur)) break;
        snprintf(cur, sizeof(cur), "%s", next);
        snprintf(out[count++], 128, "%s", cur);
    }
    return count;
}

// short name normally; full pkg path only when the short one is ambiguous
static void displayName(const char* full, char* out, size_t cap) {
    const char* last = strrchr(full, '.');
    if (!last) { snprintf(out, cap, "%s", full); return; }
    const char* second = 0;
    for (const char* q = full; (q = strchr(q, '.')) != 0 && q < last; ++q) second = q;
    if (!second) { snprintf(out, cap, "%s", full); return; }   // already short
    auto it = g_srcShortCount.find(second + 1);
    if (it == g_srcShortCount.end() || it->second <= 1) snprintf(out, cap, "%s", second + 1);
    else snprintf(out, cap, "%s", full);
}

// hxcpp dynamic wrapper stubs look like "...::__CrashOverlay_objonFrame":
// compiler plumbing, not user frames. /OPT:ICF can fold identical stubs from
// different classes to one address, so the symbol name is not trustworthy.
static bool isWrapperSymbol(const char* raw) {
    if (!raw || !raw[0]) return false;
    const char* p = strstr(raw, "::__");
    if (!p) return false;
    return strstr(p + 2, "_obj") != 0;
}

// turns "funkin::backend::_hx_system::crash::NativeCrashWindows_obj::testCrash"
// into "NativeCrashWindows.testCrash" (or the full pkg path when ambiguous).
// Template names (STL, hxcpp containers) are passed through untouched: they are
// not Haxe names, and guessing a "clean" form would be a lie.
static void prettifyName(const char* raw, char* out, size_t cap) {
    // mirror MakeSym.stripTemplates: templates are dropped instead of leaking
    // raw <...> argument lists into the stack, and the remaining segments are
    // still cleaned/prettified the same way
    char cleaned[512];
    const char* src = raw;
    if (strchr(raw, '<')) {
        size_t o = 0;
        int depth = 0;
        for (const char* q = raw; *q && o + 1 < sizeof(cleaned); ++q) {
            if (*q == '<') { depth++; continue; }
            if (*q == '>') { if (depth > 0) depth--; continue; }
            if (depth == 0) cleaned[o++] = *q;
        }
        cleaned[o] = 0;
        src = cleaned;
    }
    char segs[16][128];
    int nsegs = 0;
    const char* p = src;
    while (*p && nsegs < 16) {
        const char* sep = strstr(p, "::");
        size_t len = sep ? (size_t)(sep - p) : strlen(p);
        if (len >= 128) len = 127;
        memcpy(segs[nsegs], p, len);
        segs[nsegs][len] = 0;
        nsegs++;
        if (!sep) break;
        p = sep + 2;
    }
    if (nsegs == 0) { snprintf(out, cap, "%s", src); return; }

    char method[128];
    snprintf(method, sizeof(method), "%s", segs[nsegs - 1]);
    char cls[128];
    snprintf(cls, sizeof(cls), "%s", nsegs >= 2 ? segs[nsegs - 2] : "");
    char pkg[512]; pkg[0] = 0;
    for (int i = 0; i + 2 < nsegs; ++i) {
        if (pkg[0]) strcat(pkg, ".");
        stripDecoration(segs[i]);
        strcat(pkg, segs[i]);
    }

    // "ImGuiTabBarFlags_HSC_obj_sMarkStatics" -- class and static field glued
    char* glue = strstr(method, "_obj_");
    if (glue && glue != method) {
        *glue = 0;
        snprintf(cls, sizeof(cls), "%s", method);
        memmove(method, glue + 5, strlen(glue + 5) + 1);
    }
    // "__CrashOverlay_objonFrame" -- class and method glued without separator
    if (method[0] == '_' && method[1] == '_') {
        char* objp = strstr(method + 2, "_obj");
        if (objp) {
            size_t cl = (size_t)(objp - (method + 2));
            char c2[128];
            memcpy(c2, method + 2, cl); c2[cl] = 0;
            char m2[128];
            snprintf(m2, sizeof(m2), "%s", objp + 4);
            snprintf(cls, sizeof(cls), "%s", c2);
            snprintf(method, sizeof(method), "%s", m2);
        }
    }
    stripDecoration(method);
    stripDecoration(cls);

    if (!cls[0] || !strcmp(cls, method)) { snprintf(out, cap, "%s", method); return; }

    char clsCands[16][128]; int nCls = spellings(cls, clsCands);
    char mCands[16][128]; int nM = spellings(method, mCands);

    if (g_srcMethodsReady) {
        if (pkg[0]) {
            for (int i = 0; i < nCls; ++i) for (int j = 0; j < nM; ++j) {
                char full[512];
                snprintf(full, sizeof(full), "%s.%s.%s", pkg, clsCands[i], mCands[j]);
                if (g_srcFull.count(full)) { displayName(full, out, cap); return; }
            }
        }
        for (int i = 0; i < nCls; ++i) for (int j = 0; j < nM; ++j) {
            char sh[300];
            snprintf(sh, sizeof(sh), "%s.%s", clsCands[i], mCands[j]);
            if (g_srcShortCount.count(sh)) { displayName(sh, out, cap); return; }
        }
    }
    // nothing matched: the most stripped form, like the MakeSym fallback
    snprintf(out, cap, "%s.%s", clsCands[nCls - 1], mCands[nM - 1]);
}

// HX_DEFINE_STACK_FRAME / HX_LOCAL_STACK_FRAME carry the real .hx file path as
// their fourth quoted argument; take it straight from the generated cpp so
// classes that gencpp places in their own cpp (secondary types) still report
// the actual source file instead of a derived, non-existent .hx name
static bool extractFrameHxName(const char* line, char* out, size_t cap) {
    const char* p = strstr(line, "HX_LOCAL_STACK_FRAME(");
    const char* d = strstr(line, "HX_DEFINE_STACK_FRAME(");
    if (d && (!p || d < p)) p = d;
    if (!p) return false;
    const char* q = strchr(p, 40); // (
    if (!q) return false;
    int idx = 0;
    while (true) {
        const char* qs = strchr(q, 34); // "
        if (!qs) return false;
        qs++;
        const char* qe = strchr(qs, 34);
        if (!qe) return false;
        idx++;
        if (idx == 4) {
            size_t len = (size_t)(qe - qs);
            if (len < 4) return false;
            // synthetic compiler frames can carry a placeholder "?" path; only
            // accept real Haxe source names so the file mapping is not poisoned
            if (strncmp(qe - 3, ".hx", 3) != 0) return false;
            if (len >= cap) len = cap - 1;
            memcpy(out, qs, len);
            out[len] = 0;
            return len > 0;
        }
        q = qe + 1;
    }
}

// normalizes the macro-recorded source path: std files keep std/..., project
// files stay relative, foreign absolute paths collapse to their base name
static void normalizeHxPath(const char* in, char* out, size_t cap) {
    char tmp[MAX_PATH];
    snprintf(tmp, sizeof(tmp), "%s", in);
    for (char* q = tmp; *q; ++q) if (*q == 92) *q = 47;
    const char* p = strstr(tmp, "/std/");
    if (p) { snprintf(out, cap, "std/%s", p + 5); return; }
    p = strstr(tmp, "/source/");
    if (p) { snprintf(out, cap, "%s", p + 8); return; }
    if (tmp[0] && tmp[1] == 58) { // drive-letter absolute path
        const char* b = strrchr(tmp, 47);
        snprintf(out, cap, "%s", b ? b + 1 : tmp);
        return;
    }
    snprintf(out, cap, "%s", tmp);
}

// maps the reported generated line back to the .hx line recorded by HXLINE(),
// and the .cpp path to an .hx path. Falls back gracefully: caller keeps the
// plain cpp name/line whenever ok stays false (obj/ cleaned, no macro, etc).
static void hxLineFor(const char* cppPath, int cppLine, char* fileOut, size_t fcap, int* lineOut, bool* ok) {
    *ok = false;
    const char* stdp = findPathSeg(cppPath, "std", 3);
    const char* srcp = findPathSeg(cppPath, "src", 3);
    const char* after = stdp ? stdp + 5 : (srcp ? srcp + 5 : 0);
    if (after) {
        char tmp[MAX_PATH];
        snprintf(tmp, sizeof(tmp), "%s", after);
        size_t n = strlen(tmp);
        if (n > 4 && !strncmp(tmp + n - 4, ".cpp", 4)) { tmp[n - 4] = 0; strcat(tmp, ".hx"); }
        for (char* q = tmp; *q; ++q) if (*q == 92) *q = 47;
        snprintf(fileOut, fcap, "%s%s", stdp ? "std/" : "", tmp);
    } else {
        const char* b = strrchr(cppPath, CSYM_SEP);
        b = b ? b + 1 : cppPath;
        snprintf(fileOut, fcap, "%s", b);
    }

    // HXLINE() normally sits exactly on the reported line (the pdb line table
    // records the macro statement); walk back up to five lines when it does not
    // (multi-line statements) -- every mapped frame in testing stayed accurate.
    FILE* f = fopen(cppPath, "rb");
    if (!f) {
        // the pdb records the build machine absolute path; when the whole
        // output tree was moved, retry relative to THIS exe: the lime obj/src
        // layout first, then a src folder beside the exe (pdb kept next to it).
        const char* segAfter = stdp ? stdp + 5 : (srcp ? srcp + 5 : 0);
        if (segAfter) {
            char objDir[MAX_PATH];
            objDirFor(objDir, sizeof(objDir));
            char local[MAX_PATH];
            snprintf(local, sizeof(local), "%s%csrc%c%s", objDir, CSYM_SEP, CSYM_SEP, segAfter);
            f = fopen(local, "rb");
            if (!f) {
                char dir[MAX_PATH];
                exeDir(dir, MAX_PATH);
                snprintf(local, sizeof(local), "%ssrc%c%s", dir, CSYM_SEP, segAfter);
                f = fopen(local, "rb");
            }
        }
        if (!f) return;
    }
    enum { RING = 5 };
    static char ring[RING][2048];
    int lineNo = 0, head = 0;
    char buf[2048];
    char hxName[MAX_PATH];
    hxName[0] = 0;
    while (fgets(buf, sizeof(buf), f)) {
        lineNo++;
        if (!hxName[0]) extractFrameHxName(buf, hxName, sizeof(hxName));
        head = (head + 1) % RING;
        snprintf(ring[head], sizeof(ring[head]), "%s", buf);
        if (lineNo >= cppLine) break;
    }
    fclose(f);
    if (lineNo < cppLine) return;                 // file shorter than expected
    if (hxName[0]) normalizeHxPath(hxName, fileOut, fcap);
    for (int back = 0; back < RING; ++back) {     // target line first, then upwards
        const char* line = ring[(head - back + RING) % RING];
        const char* hx = strstr(line, "HXLINE(");
        if (!hx) hx = strstr(line, "HXDLIN(");
        if (hx) {
            int v = atoi(hx + 7);
            if (v > 0) { *lineOut = v; *ok = true; return; }
        }
    }
}

// ---- frame formatting, shared paths ----

// crash.sym path: resolve pc against the loaded table. refinedStart is the real
// function start when the platform can provide one (Windows passes the .pdata
// BeginAddress so mid-function pcs and /OPT:ICF folded chunks resolve right);
// platforms without an equivalent pass 0. Returns false when nothing matched,
// leaving the module+offset fallback to the caller.
static bool formatFrameSym(char* out, size_t cap, uintptr_t pc, uint32_t refinedStart) {
    if (!g_ready || !g_base) return false;
    if (pc < g_base) return false;
    uintptr_t off = pc - g_base;
    if (g_baseSize && off >= g_baseSize) return false;
    uint32_t rva = (uint32_t)off;
    const uint32_t* f = 0;
    bool floor = false;
    if (refinedStart) {
        // .pdata gives the real function start; linker-split functions expose
        // extra fragments whose BeginAddress is not a PDB symbol address, so
        // fall back to the symbol range containing that fragment start
        f = findExact(refinedStart);
        if (!f) f = findFloor(refinedStart, 0xFFFFFFFFu);
    } else {
        f = findExact(rva);
        if (!f) { f = findFloor(rva, 0x1000); floor = true; }
    }
    if (!f) return false;
    const char* nm = poolStr(f[1]);
    // "?" marks a filtered hxcpp dynamic wrapper stub (see MakeSym)
    if (!nm[0] || nm[0] == 63) return false;
    const uint32_t* l = findLn(rva);
    if (floor && rva > f[0]) {
        char nmBuf[320];
        snprintf(nmBuf, sizeof(nmBuf), "%s+0x%X", nm, rva - f[0]);
        if (l && l[0] >= f[0] && l[1] > 0)
            snprintf(out, cap, "  %s()  %s:%u", nmBuf, poolStr(l[2]), l[1]);
        else
            snprintf(out, cap, "  %s()", nmBuf);
        return true;
    }
    if (l && l[0] >= f[0] && l[1] > 0)
        snprintf(out, cap, "  %s()  %s:%u", nm, poolStr(l[2]), l[1]);
    else
        snprintf(out, cap, "  %s()", nm);
    return true;
}

// module+offset fallback: platform module lookup, absolute offset otherwise
static void formatFrameFallback(char* out, size_t cap, uintptr_t pc) {
#ifdef _WIN32
    HMODULE mod = 0;
    if (RtlPcToFileHeader((PVOID)pc, (PVOID*)&mod) && mod) {
        char p[MAX_PATH] = {0};
        GetModuleFileNameA(mod, p, MAX_PATH);
        const char* b = strrchr(p, '\\');
        b = b ? b + 1 : p;
        snprintf(out, cap, "  %s+0x%llX", b, (unsigned long long)(pc - (uintptr_t)mod));
        return;
    }
#else
    Dl_info info;
    if (dladdr((void*)pc, &info) && info.dli_fname) {
        const char* b = strrchr(info.dli_fname, '/');
        b = b ? b + 1 : info.dli_fname;
        snprintf(out, cap, "  %s+0x%llX", b, (unsigned long long)(pc - (uintptr_t)info.dli_fbase));
        return;
    }
#endif
    snprintf(out, cap, "  +0x%llX", (unsigned long long)(pc - g_base));
}

} // namespace csym
#endif // CSYM_COMMON_H
