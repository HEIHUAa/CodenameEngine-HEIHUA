package funkin.backend.system.crash;

import external.LinkerMacro;

/**
 * Windows implementation of NativeCrash.
 *
 * Release-build replacement for hxcpp's HXCPP_STACK_TRACE bookkeeping: instead
 * of paying a per-call cost to maintain a shadow stack, the OS unwinds the real
 * stack at the moment of the crash and every address is resolved through one of
 * two symbol sources:
 *
 *   CRASH_SYM builds (-Dcrash_sym):  crash.sym next to the exe -- small,
 *     self-contained, for shipped builds. A pdb is never consulted, so a stale
 *     sym from an older build is at least always the one that was shipped.
 *   Default builds:  dbghelp.dll loaded at runtime, reading the pdb the exe was
 *     linked with (export/<build>/windows/obj/engine.pdb on a dev machine).
 *     crash.sym is never opened, so leftovers from older builds cannot leak in.
 *   Neither available: frames degrade to "module+offset".
 *   Debug builds (-debug): never use CRASH_SYM; they keep HXCPP_STACK_LINE/
 *     HXCPP_STACK_TRACE and the original NativeStackTrace shadow stack.
 *
 * The same resolver also gives Haxe exception stacks back without the shadow
 * stack: a vectored exception handler snapshots native return addresses when a
 * C++ exception is thrown (plus RtlCaptureStackBackTrace for CallStack.callStack
 * and critical errors), and the haxe.NativeStackTrace override resolves them
 * lazily when a stack is actually read. Normal execution pays nothing.
 *
 * Crash coverage: UEH covers SEH faults, VEH records throw sites, and abort /
 * terminate / purecall / invalid CRT parameter handlers are installed as well.
 * Frames print a [module+offset] tag so symbolization can always be cross-checked.
 * Dynamic wrapper stubs folded by /OPT:ICF are filtered instead of mislabelled.
 * Shared Haxe bridge serialization lives in csym_haxe_stack.h for future platforms.
 * Fast-fail (0xC0000409) and stack overflow cannot be caught reliably in-process;
 * those are left to Windows Error Reporting / an external watcher.
 *
 * Everything platform-neutral (the crash.sym table, the MakeSym mirror
 * prettification, HXLINE() line mapping, exe-relative paths) lives in
 * csym_common.h and is shared with the future NativeCrashPosix side; this file
 * holds only the Windows-specific pieces: dbghelp symbol queries,
 * RtlVirtualUnwind stack walking, the unhandled-exception filter and the
 * Haxe stack bridge.
 */
#if (cpp && windows)
@:build(external.LinkerMacro.xml('csym_build.xml'))
@:cppFileCode('
// Windows crash reporting. The platform-neutral core (crash.sym table,
// prettification, line mapping, exe-relative paths) lives in csym_common.h;
// what remains here is the Windows-specific part only. Stack walking uses
// RtlVirtualUnwind over .pdata, which is mandatory on x64 and present in
// release builds too.
#include <windows.h>
#include <dbghelp.h>
#include <signal.h>
#include <stdlib.h>
#include <exception>
#include <cstddef>
#include <intrin.h>
#include <csym_common.h>
#include <csym_haxe_stack.h>

namespace csym {

// dbghelp (default builds): resolved at runtime so a system without the dll
// keeps running and reporting module+offset; the game never links dbghelp.
static HANDLE g_proc = 0;             // live-process handle, set by loadPdb()
static DWORD64 g_pdbBase = 0;
static bool g_pdbReady = false;
static HMODULE g_dbghelpDll = 0;

struct DbgHelp {
    BOOL    (WINAPI *SetOptions)(DWORD);
    BOOL    (WINAPI *Initialize)(HANDLE, PCSTR, BOOL);
    DWORD64 (WINAPI *LoadModuleEx)(HANDLE, HANDLE, PCSTR, PCSTR, DWORD64, DWORD, PMODLOAD_DATA, DWORD);
    BOOL    (WINAPI *FromAddr)(HANDLE, DWORD64, PDWORD64, PSYMBOL_INFO);
    BOOL    (WINAPI *LineFromAddr64)(HANDLE, DWORD64, PDWORD, PIMAGEHLP_LINE64);
    BOOL    (WINAPI *Cleanup)(HANDLE);
};
static DbgHelp g_dbg;

typedef BOOL (WINAPI *MiniDumpWriteDumpFn)(HANDLE, DWORD, HANDLE, MINIDUMP_TYPE,
    PMINIDUMP_EXCEPTION_INFORMATION, PMINIDUMP_USER_STREAM_INFORMATION, PMINIDUMP_CALLBACK_INFORMATION);
static MiniDumpWriteDumpFn g_miniDump = 0;

static bool g_installed = false;
static bool g_inCrash = false;
static bool g_modeSym = false;
static char g_buildCommit[96] = {0};

// latest C++ throw snapshot per thread, filled by the vectored exception handler
struct ThrowFrames {
    bool valid;
    int count;
    uintptr_t pcs[48];
};
static thread_local ThrowFrames t_lastThrow;

// minimal loader structures for the module list (x64 layout)
struct CSYM_UNICODE_STRING {
    USHORT Length;
    USHORT MaximumLength;
    PWSTR Buffer;
};
struct CSYM_LDR_ENTRY {
    LIST_ENTRY InLoadOrderLinks;
    LIST_ENTRY InMemoryOrderLinks;
    LIST_ENTRY InInitializationOrderLinks;
    PVOID DllBase;
    PVOID EntryPoint;
    ULONG SizeOfImage;
    CSYM_UNICODE_STRING FullDllName;
    CSYM_UNICODE_STRING BaseDllName;
};

// main module identity straight from the mapped PE headers
static void getMainModuleInfo(uint32_t* sizeOut, uint32_t* stampOut) {
    *sizeOut = 0;
    *stampOut = 0;
    char* base = (char*)GetModuleHandleA(0);
    if (!base) return;
    IMAGE_DOS_HEADER* dos = (IMAGE_DOS_HEADER*)base;
    if (dos->e_magic != 0x5A4D) return;
    IMAGE_NT_HEADERS* nt = (IMAGE_NT_HEADERS*)(base + dos->e_lfanew);
    if (nt->Signature != 0x00004550) return;
    *sizeOut = nt->OptionalHeader.SizeOfImage;
    *stampOut = nt->FileHeader.TimeDateStamp;
}

// module+offset tag for any address, used both for per-frame context and fault info
static void formatPcTag(char* out, size_t cap, uintptr_t pc) {
    HMODULE mod = 0;
    if (RtlPcToFileHeader((PVOID)pc, (PVOID*)&mod) && mod) {
        char p[MAX_PATH] = {0};
        GetModuleFileNameA(mod, p, MAX_PATH);
        const char* b1 = strrchr(p, 92);
        const char* b2 = strrchr(p, 47);
        const char* b = b1 > b2 ? b1 : b2;
        b = b ? b + 1 : p;
        snprintf(out, cap, "%s+0x%llX", b, (unsigned long long)(pc - (uintptr_t)mod));
        return;
    }
    snprintf(out, cap, "0x%llX", (unsigned long long)pc);
}

// pdb mode: register THIS live process with dbghelp (invaded=TRUE walks the
// loaded modules, so the exe lands at its real ASLR base automatically). A
// file-mode registration against a fabricated process handle proved unreliable
// here: SymLoadModuleEx "succeeds" but every later query fails with
// ERROR_MOD_NOT_FOUND.
static bool loadPdb() {
    HMODULE h = LoadLibraryA("dbghelp.dll");
    if (!h) {
        symNote("dbghelp.dll could not be loaded -- this system is missing the DLL");
        return false;
    }
    g_dbghelpDll = h;

    loadSourceMethods();   // prettification ground truth; optional, silently skipped
    g_dbg.SetOptions     = (BOOL (WINAPI*)(DWORD))GetProcAddress(h, "SymSetOptions");
    g_dbg.Initialize     = (BOOL (WINAPI*)(HANDLE, PCSTR, BOOL))GetProcAddress(h, "SymInitialize");
    g_dbg.LoadModuleEx   = (DWORD64 (WINAPI*)(HANDLE, HANDLE, PCSTR, PCSTR, DWORD64, DWORD, PMODLOAD_DATA, DWORD))GetProcAddress(h, "SymLoadModuleEx");
    g_dbg.FromAddr       = (BOOL (WINAPI*)(HANDLE, DWORD64, PDWORD64, PSYMBOL_INFO))GetProcAddress(h, "SymFromAddr");
    g_dbg.LineFromAddr64 = (BOOL (WINAPI*)(HANDLE, DWORD64, PDWORD, PIMAGEHLP_LINE64))GetProcAddress(h, "SymGetLineFromAddr64");
    g_dbg.Cleanup        = (BOOL (WINAPI*)(HANDLE))GetProcAddress(h, "SymCleanup");
    if (!(g_dbg.SetOptions && g_dbg.Initialize && g_dbg.LoadModuleEx
          && g_dbg.FromAddr && g_dbg.LineFromAddr64 && g_dbg.Cleanup)) {
        symNote("dbghelp.dll is present but too old (missing required functions)");
        return false;
    }

    // search path, in priority order: a pdb dropped beside the exe wins, then
    // the lime obj folder derived from the exe location (see objDirFor in
    // csym_common.h). The exe debug directory records the pdb under its bare
    // RELATIVE name ("engine.pdb", no machine path), so either location
    // resolves it -- on this machine or any other that keeps the layout.
    char search[MAX_PATH * 2];
    char exeDirStr[MAX_PATH];
    exeDir(exeDirStr, MAX_PATH);
    char objDir[MAX_PATH];
    objDirFor(objDir, sizeof(objDir));
    snprintf(search, sizeof(search), "%s;%s", exeDirStr, objDir);

    g_dbg.SetOptions(SYMOPT_LOAD_LINES | SYMOPT_UNDNAME | SYMOPT_DEFERRED_LOADS);
    g_proc = GetCurrentProcess();
    if (!g_dbg.Initialize(g_proc, search, TRUE)) {
        symNote("dbghelp could not initialise symbol handling");
        return false;
    }

    g_pdbBase = (DWORD64)GetModuleHandleA(0);
    g_base = (uintptr_t)g_pdbBase;
    uint32_t mainSize = 0, mainStamp = 0;
    getMainModuleInfo(&mainSize, &mainStamp);
    g_baseSize = mainSize;

    // deferred loads fetch the pdb on the first query, so a pdb problem would
    // otherwise surface mid-crash-report as a stack of "?()". Probe once at
    // startup: preloads the pdb and reports a missing/bad pdb through the
    // report note, falling back to module+offset frames.
    DWORD64 probePc = g_pdbBase + 0x10000;
    char* base = (char*)(uintptr_t)g_pdbBase;
    IMAGE_DOS_HEADER* dos = (IMAGE_DOS_HEADER*)base;
    if (dos->e_magic == 0x5A4D) {                       // "MZ"
        IMAGE_NT_HEADERS* nt = (IMAGE_NT_HEADERS*)(base + dos->e_lfanew);
        if (nt->OptionalHeader.AddressOfEntryPoint)
            probePc = g_pdbBase + nt->OptionalHeader.AddressOfEntryPoint;
    }
    char symBuf[sizeof(SYMBOL_INFO) + 500];
    memset(symBuf, 0, sizeof(symBuf));
    PSYMBOL_INFO si = (PSYMBOL_INFO)symBuf;
    si->SizeOfStruct = sizeof(SYMBOL_INFO);
    si->MaxNameLen = 500;
    DWORD64 disp = 0;
    bool probed = g_dbg.FromAddr(g_proc, probePc, &disp, si) && si->Name[0];
    if (probed) {
        // a name alone is not enough: dbghelp still reads public symbols out of
        // the exe export table when the pdb is gone. Line info only exists in
        // the pdb, so require it too -- otherwise every frame would be "?()".
        IMAGEHLP_LINE64 probeLn;
        memset(&probeLn, 0, sizeof(probeLn));
        probeLn.SizeOfStruct = sizeof(IMAGEHLP_LINE64);
        DWORD probeDisp = 0;
        if (!g_dbg.LineFromAddr64(g_proc, probePc, &probeDisp, &probeLn) || !probeLn.FileName)
            probed = false;
    }
    if (!probed) {
        DWORD err = GetLastError();
        // say exactly what is missing: no pdb in either search location vs a
        // pdb that is there but unusable (wrong build, stale, unreadable)
        char dir[MAX_PATH];
        exeDir(dir, MAX_PATH);
        char beside[MAX_PATH];
        snprintf(beside, sizeof(beside), "%sengine.pdb", dir);
        char objDir2[MAX_PATH];
        objDirFor(objDir2, sizeof(objDir2));
        char inObj[MAX_PATH];
        snprintf(inObj, sizeof(inObj), "%s%cengine.pdb", objDir2, 92);
        FILE* pf = fopen(beside, "rb");
        if (!pf) pf = fopen(inObj, "rb");
        bool havePdb = pf != 0;
        if (pf) fclose(pf);
        if (!havePdb) {
            symNote("engine.pdb not found (searched beside the exe and in obj/)");
        } else {
            char m[200];
            snprintf(m, sizeof(m), "engine.pdb is unusable (wrong build or unreadable, error %lu)", (unsigned long)err);
            symNote(m);
        }
        return false;
    }

    g_pdbReady = true;
    return true;
}

// pdb mode: resolve a pc to a prettified name + hx file/line. Returns false
// when dbghelp only found a nearest symbol (nonzero displacement outside the
// symbol size) and no usable line info -- callers then fall back to
// module+offset instead of printing a misleading name.
static bool formatFramePdb(char* out, size_t cap, uintptr_t pc) {
    if (!g_pdbReady) return false;
    HMODULE mainMod = GetModuleHandleA(0);
    HMODULE mod = 0;
    RtlPcToFileHeader((PVOID)pc, (PVOID*)&mod);
    bool isMain = (mod == mainMod);

    char symBuf[sizeof(SYMBOL_INFO) + 500];
    memset(symBuf, 0, sizeof(symBuf));
    PSYMBOL_INFO si = (PSYMBOL_INFO)symBuf;
    si->SizeOfStruct = sizeof(SYMBOL_INFO);
    si->MaxNameLen = 500;

    const char* nm = 0;
    DWORD64 disp = 0;
    if (g_dbg.FromAddr(g_proc, pc, &disp, si) && si->Name[0]) nm = si->Name;
    if (!nm) return false;
    if (isWrapperSymbol(nm)) return false;

    IMAGEHLP_LINE64 ln;
    memset(&ln, 0, sizeof(ln));
    ln.SizeOfStruct = sizeof(IMAGEHLP_LINE64);
    DWORD ldisp = 0;
    bool hasLine = g_dbg.LineFromAddr64(g_proc, pc, &ldisp, &ln) && ln.FileName != 0;
    // modules without a pdb only expose nearest exports; without line info a
    // name from them is guesswork (e.g. lime.ndll showing an unrelated export)
    if (!isMain && !hasLine) return false;
    bool exact = (si->Size > 0) ? (disp < (DWORD64)si->Size) : (disp == 0);
    if (!exact && !(isMain && hasLine)) return false;

    char pretty[256];
    prettifyName(nm, pretty, sizeof(pretty));

    if (hasLine) {
        char hxFile[MAX_PATH];
        int hxLine = 0;
        bool mapped = false;
        hxLineFor(ln.FileName, (int)ln.LineNumber, hxFile, sizeof(hxFile), &hxLine, &mapped);
        if (mapped) {
            snprintf(out, cap, "  %s()  %s:%d", pretty, hxFile, hxLine);
            return true;
        }
        const char* f = ln.FileName;
        const char* s1 = strrchr(f, 92);
        const char* s2 = strrchr(f, 47);
        const char* b = s1 > s2 ? s1 : s2;
        b = b ? b + 1 : f;
        snprintf(out, cap, "  %s()  %s:%lu", pretty, b, (unsigned long)ln.LineNumber);
        return true;
    }
    snprintf(out, cap, "  %s()", pretty);
    return true;
}

// unified frame formatter. lookupPc may be pc-1 for caller frames (return
// addresses point at the instruction after the call); pc itself is kept for
// the printed address tag. No trailing newline: caller adds tag/newline.
static void formatFrame(char* out, size_t cap, uintptr_t pc, bool adjust) {
    uintptr_t lookup = (adjust && pc > 1) ? (pc - 1) : pc;
    char body[520];
    body[0] = 0;
    bool ok = false;
    if (g_ready) {
        DWORD64 imageBase = 0;
        PRUNTIME_FUNCTION rf = RtlLookupFunctionEntry((DWORD64)lookup, &imageBase, 0);
        uint32_t refine = (rf && imageBase == (DWORD64)g_base) ? (uint32_t)rf->BeginAddress : 0;
        ok = formatFrameSym(body, sizeof(body), lookup, refine);
    } else if (g_pdbReady) {
        ok = formatFramePdb(body, sizeof(body), lookup);
    }
    if (!ok) formatFrameFallback(body, sizeof(body), pc);
    if (ok) {
        char tag[200];
        formatPcTag(tag, sizeof(tag), pc);
        snprintf(out, cap, "%s  [%s]", body, tag);
    } else {
        snprintf(out, cap, "%s", body);
    }
}

// unwinds a CONTEXT into control PCs, same shape as the onCrash loop but
// reusable for the VEH throw snapshot
static void collectContextFrames(const CONTEXT* src, uintptr_t* out, int max, int* countOut) {
    CONTEXT c = *src;
    int n = 0;
    for (int i = 0; i < max && c.Rip; ++i) {
        out[n++] = (uintptr_t)c.Rip;
        DWORD64 imageBase = 0;
        PRUNTIME_FUNCTION rf = RtlLookupFunctionEntry(c.Rip, &imageBase, 0);
        if (rf) {
            PVOID handlerData = 0;
            ULONG64 establisher = 0;
            RtlVirtualUnwind(UNW_FLAG_NHANDLER, imageBase, c.Rip, rf, &c,
                             &handlerData, &establisher, 0);
        } else {
            if (!c.Rsp) break;
            c.Rip = *(DWORD64*)c.Rsp;
            c.Rsp += 8;
        }
    }
    *countOut = n;
}

static void appendModules(char* report, size_t cap) {
    append(report, cap, "MODULES\\n");
    char exePath[MAX_PATH] = {0};
    GetModuleFileNameA(0, exePath, MAX_PATH);
    uint32_t imgSize = 0, stamp = 0;
    getMainModuleInfo(&imgSize, &stamp);
    appendf(report, cap, "  main %s\\n    base=0x%llX size=0x%X timestamp=0x%08X\\n",
            exePath, (unsigned long long)(uintptr_t)GetModuleHandleA(0), imgSize, stamp);
    // walk the PEB loader list: no heap allocation, capped in length and count
    __try {
        char* teb = (char*)NtCurrentTeb();
        char* peb = teb ? *(char**)(teb + 0x60) : 0;
        char* ldr = peb ? *(char**)(peb + 0x18) : 0;
        if (!ldr) return;
        LIST_ENTRY* head = (LIST_ENTRY*)(ldr + 0x20); // InMemoryOrderModuleList
        LIST_ENTRY* cur = head->Flink;
        int n = 0;
        while (cur && cur != head && n < 48) {
            CSYM_LDR_ENTRY* e = (CSYM_LDR_ENTRY*)((char*)cur - offsetof(CSYM_LDR_ENTRY, InMemoryOrderLinks));
            char name[280] = {0};
            if (e->FullDllName.Buffer && e->FullDllName.Length > 0) {
                int wlen = (int)(e->FullDllName.Length / 2);
                if (wlen > 259) wlen = 259;
                WideCharToMultiByte(CP_UTF8, 0, e->FullDllName.Buffer, wlen, name, sizeof(name) - 1, 0, 0);
            }
            appendf(report, cap, "  0x%llX 0x%X %s\\n",
                    (unsigned long long)(uintptr_t)e->DllBase, (unsigned)e->SizeOfImage, name);
            cur = cur->Flink;
            n++;
        }
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        append(report, cap, "  (module list walk failed)\\n");
    }
}

// shared report builder for both SEH crashes and the extra handlers
static void buildReport(char* report, size_t cap, EXCEPTION_POINTERS* ep, const char* what, DWORD code, bool haveContext) {
    report[0] = 0;
    appendf(report, cap, "ERROR\\n%s (0x%08X)\\n", what, code);
    if (ep && ep->ExceptionRecord) {
        EXCEPTION_RECORD* er = ep->ExceptionRecord;
        char tag[200];
        formatPcTag(tag, sizeof(tag), (uintptr_t)er->ExceptionAddress);
        appendf(report, cap, "FAULT ADDRESS\\n  0x%llX  [%s]\\n",
                (unsigned long long)(uintptr_t)er->ExceptionAddress, tag);
        if (code == 0xC0000005 && er->NumberParameters >= 2) {
            const char* acc = "unknown";
            if (er->ExceptionInformation[0] == 0) acc = "read";
            else if (er->ExceptionInformation[0] == 1) acc = "write";
            else if (er->ExceptionInformation[0] == 8) acc = "execute";
            appendf(report, cap, "  Access violation: %s at 0x%llX\\n",
                    acc, (unsigned long long)er->ExceptionInformation[1]);
        }
    }
    appendf(report, cap, "BUILD\\n  commit=%s  mode=%s  symbols=%s\\n",
            g_buildCommit[0] ? g_buildCommit : "unknown",
            g_modeSym ? "crash.sym" : "pdb",
            g_ready ? "crash.sym" : (g_pdbReady ? "pdb" : "none"));
    if (g_symNote[0]) {
        appendf(report, cap, "NOTE\\n  %s\\n", g_symNote);
    }
    append(report, cap, "STACK\\n");
    uintptr_t pcs[48];
    int count = 0;
    bool firstRaw = false;
    if (haveContext && ep && ep->ContextRecord) {
        collectContextFrames(ep->ContextRecord, pcs, 48, &count);
        firstRaw = true;
    } else {
        USHORT n = RtlCaptureStackBackTrace(2, 48, (PVOID*)pcs, 0);
        count = (int)n;
    }
    char line[800];
    for (int i = 0; i < count; ++i) {
        bool adjust = !(firstRaw && i == 0);
        formatFrame(line, sizeof(line), pcs[i], adjust);
        append(report, cap, line);
        append(report, cap, "\\n");
    }
    if (haveContext && ep && ep->ContextRecord) {
        CONTEXT* c = ep->ContextRecord;
        appendf(report, cap, "REGISTERS\\n");
        appendf(report, cap, "  rax=%016llX rbx=%016llX rcx=%016llX rdx=%016llX\\n",
                (unsigned long long)c->Rax, (unsigned long long)c->Rbx,
                (unsigned long long)c->Rcx, (unsigned long long)c->Rdx);
        appendf(report, cap, "  rsi=%016llX rdi=%016llX rbp=%016llX rsp=%016llX\\n",
                (unsigned long long)c->Rsi, (unsigned long long)c->Rdi,
                (unsigned long long)c->Rbp, (unsigned long long)c->Rsp);
        appendf(report, cap, "  r8=%016llX r9=%016llX r10=%016llX r11=%016llX\\n",
                (unsigned long long)c->R8, (unsigned long long)c->R9,
                (unsigned long long)c->R10, (unsigned long long)c->R11);
        appendf(report, cap, "  r12=%016llX r13=%016llX r14=%016llX r15=%016llX\\n",
                (unsigned long long)c->R12, (unsigned long long)c->R13,
                (unsigned long long)c->R14, (unsigned long long)c->R15);
        appendf(report, cap, "  rip=%016llX eflags=%08lX\\n",
                (unsigned long long)c->Rip, (unsigned long)c->EFlags);
    }
    appendModules(report, cap);
}

// picks a writable folder and opens crash.log there: exe folder first, then
// LOCALAPPDATA/CodenameEngine, then TEMP/CodenameEngine
static FILE* openCrashLog(char* dirOut, size_t dirCap) {
    char dir[MAX_PATH];
    char path[MAX_PATH * 2];
    exeDir(dir, MAX_PATH);
    snprintf(path, sizeof(path), "%scrash.log", dir);
    FILE* f = fopen(path, "ab");
    if (f) { snprintf(dirOut, dirCap, "%s", dir); return f; }

    char env[MAX_PATH];
    if (GetEnvironmentVariableA("LOCALAPPDATA", env, sizeof(env)) > 0 && env[0]) {
        snprintf(dir, sizeof(dir), "%s/CodenameEngine/", env);
        CreateDirectoryA(dir, 0);
        snprintf(path, sizeof(path), "%scrash.log", dir);
        f = fopen(path, "ab");
        if (f) { snprintf(dirOut, dirCap, "%s", dir); return f; }
    }
    const char* vars[2] = { "TEMP", "TMP" };
    for (int i = 0; i < 2; ++i) {
        if (GetEnvironmentVariableA(vars[i], env, sizeof(env)) > 0 && env[0]) {
            snprintf(dir, sizeof(dir), "%s/CodenameEngine/", env);
            CreateDirectoryA(dir, 0);
            snprintf(path, sizeof(path), "%scrash.log", dir);
            f = fopen(path, "ab");
            if (f) { snprintf(dirOut, dirCap, "%s", dir); return f; }
        }
    }
    return 0;
}

// optional minidump next to crash.log; failure never affects the text report
static bool writeMiniDump(EXCEPTION_POINTERS* ep, const char* dir, char* nameOut, size_t nameCap) {
    if (!g_miniDump || !dir || !dir[0]) return false;
    SYSTEMTIME st;
    GetLocalTime(&st);
    snprintf(nameOut, nameCap, "crash-%04u%02u%02u-%02u%02u%02u.dmp",
             st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond);
    char path[MAX_PATH * 2];
    snprintf(path, sizeof(path), "%s%s", dir, nameOut);
    HANDLE hFile = CreateFileA(path, GENERIC_WRITE, 0, 0, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
    if (hFile == INVALID_HANDLE_VALUE) return false;
    MINIDUMP_EXCEPTION_INFORMATION mei;
    mei.ThreadId = GetCurrentThreadId();
    mei.ExceptionPointers = ep;
    mei.ClientPointers = FALSE;
    BOOL ok = g_miniDump(GetCurrentProcess(), GetCurrentProcessId(), hFile, MiniDumpNormal,
                         (ep && ep->ExceptionRecord) ? &mei : 0, 0, 0);
    CloseHandle(hFile);
    if (!ok) {
        DeleteFileA(path);
        return false;
    }
    return true;
}

static LONG WINAPI onCrash(EXCEPTION_POINTERS* ep) {
    if (!ep || !ep->ExceptionRecord) return EXCEPTION_CONTINUE_SEARCH;
    if (g_inCrash) {
        TerminateProcess(GetCurrentProcess(), 3);
        return EXCEPTION_EXECUTE_HANDLER;
    }
    g_inCrash = true;
    static char report[32768];
    DWORD code = ep->ExceptionRecord->ExceptionCode;
    const char* what = "Unknown exception";
    switch (code) {
        case 0xC0000005: what = "Access violation (null or dangling pointer)"; break;
        case 0xC00000FD: what = "Stack overflow"; break;
        case 0xC0000094: what = "Integer division by zero"; break;
        case 0xC000001D: what = "Illegal instruction"; break;
        case 0xC0000096: what = "Privileged instruction"; break;
        case 0xC0000374: what = "Heap corruption"; break;
        case 0xC0000409: what = "Fail-fast exception"; break;
        case 0xE06D7363: what = "Unhandled C++ exception"; break;
    }
    buildReport(report, sizeof(report), ep, what, code, true);

    char dir[MAX_PATH];
    dir[0] = 0;
    FILE* f = openCrashLog(dir, sizeof(dir));
    char dmpName[96];
    dmpName[0] = 0;
    if (dir[0] && writeMiniDump(ep, dir, dmpName, sizeof(dmpName))) {
        char add[160];
        snprintf(add, sizeof(add), "MINIDUMP\\n  %s\\n", dmpName);
        append(report, sizeof(report), add);
    }

    SYSTEMTIME st;
    GetLocalTime(&st);
    char header[96];
    snprintf(header, sizeof(header), "=== %04u-%02u-%02u %02u:%02u:%02u ===\\n",
             st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond);

    // CrashHandler reads this on the next launch and shows it in the crash
    // screen. No MessageBox here: it would block the dying process and the
    // user cannot copy the text out of it.
    if (f) {
        fputs(header, f);
        fputs(report, f);
        fputc(10, f);
        fclose(f);
    }

    fputs(header, stderr);
    fputs(report, stderr);
    fflush(stderr);
    g_inCrash = false;
    return EXCEPTION_EXECUTE_HANDLER;
}

static void writeAuxReport(const char* what, DWORD code) {
    if (g_inCrash) {
        ExitProcess(3);
        return;
    }
    g_inCrash = true;
    static char report[32768];
    buildReport(report, sizeof(report), 0, what, code, false);
    char dir[MAX_PATH];
    dir[0] = 0;
    FILE* f = openCrashLog(dir, sizeof(dir));
    SYSTEMTIME st;
    GetLocalTime(&st);
    char header[96];
    snprintf(header, sizeof(header), "=== %04u-%02u-%02u %02u:%02u:%02u ===\\n",
             st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond);
    if (f) {
        fputs(header, f);
        fputs(report, f);
        fputc(10, f);
        fclose(f);
    }
    fputs(header, stderr);
    fputs(report, stderr);
    fflush(stderr);
    g_inCrash = false;
}

static void __cdecl onAbortSignal(int) {
    writeAuxReport("abort() (SIGABRT)", 3);
    ExitProcess(3);
}

static void onTerminate() {
    writeAuxReport("std::terminate", 3);
    ExitProcess(3);
}

static void __cdecl onPurecall() {
    writeAuxReport("Pure virtual function call", 3);
    ExitProcess(3);
}

static void __cdecl onInvalidParameter(const wchar_t*, const wchar_t*, const wchar_t*, unsigned int, uintptr_t) {
    writeAuxReport("Invalid CRT parameter", 3);
    ExitProcess(3);
}

// this LIVE process caught C++ throws at the moment of RaiseException (VEH
// runs before unwinding), which gives Haxe exception stacks a throw-site
// snapshot without any per-call shadow stack. Non-C++ exceptions are ignored.
static LONG CALLBACK onVectoredException(EXCEPTION_POINTERS* ep) {
    if (ep && ep->ExceptionRecord && ep->ContextRecord && ep->ExceptionRecord->ExceptionCode == 0xE06D7363) {
        int n = 0;
        collectContextFrames(ep->ContextRecord, t_lastThrow.pcs, 48, &n);
        t_lastThrow.count = n;
        t_lastThrow.valid = n > 0;
    }
    return EXCEPTION_CONTINUE_SEARCH;
}

// resolves one captured return address to the CallStack string format
// "Class::method::file.hx::line"; empty when it has no Haxe mapping
static bool resolveHaxeFrameSym(uintptr_t pc, char* cls, size_t ccap, char* method, size_t mcap, char* file, size_t fcap, int* lineOut) {
    if (!g_ready || !g_base) return false;
    if (pc < g_base) return false;
    uintptr_t off = pc - g_base;
    if (g_baseSize && off >= g_baseSize) return false;
    uint32_t rva = (uint32_t)off;
    uint32_t refine = 0;
    DWORD64 imageBase = 0;
    PRUNTIME_FUNCTION rf = RtlLookupFunctionEntry((DWORD64)pc, &imageBase, 0);
    if (rf && imageBase == (DWORD64)g_base) refine = rf->BeginAddress;
    const uint32_t* f = 0;
    if (refine) {
        f = findExact(refine);
        if (!f) f = findFloor(refine, 0xFFFFFFFFu);
    } else {
        f = findFloor(rva, 0x1000);
    }
    if (!f) return false;
    const char* nm = poolStr(f[1]);
    if (!nm[0] || nm[0] == 63) return false;
    const uint32_t* l = findLn(rva);
    if (!l || l[0] < f[0] || l[1] == 0) return false;
    char pretty[256];
    snprintf(pretty, sizeof(pretty), "%s", nm);
    if (!splitClassMethod(pretty, cls, ccap, method, mcap)) return false;
    snprintf(file, fcap, "%s", poolStr(l[2]));
    *lineOut = (int)l[1];
    return true;
}

static bool resolveHaxeFramePdb(uintptr_t pc, char* cls, size_t ccap, char* method, size_t mcap, char* file, size_t fcap, int* lineOut) {
    if (!g_pdbReady) return false;
    char symBuf[sizeof(SYMBOL_INFO) + 500];
    memset(symBuf, 0, sizeof(symBuf));
    PSYMBOL_INFO si = (PSYMBOL_INFO)symBuf;
    si->SizeOfStruct = sizeof(SYMBOL_INFO);
    si->MaxNameLen = 500;
    DWORD64 disp = 0;
    if (!g_dbg.FromAddr(g_proc, pc, &disp, si) || !si->Name[0]) return false;
    if (isWrapperSymbol(si->Name)) return false;
    if (si->Size > 0 && disp >= (DWORD64)si->Size) return false;
    char pretty[256];
    prettifyName(si->Name, pretty, sizeof(pretty));
    if (!splitClassMethod(pretty, cls, ccap, method, mcap)) return false;
    IMAGEHLP_LINE64 ln;
    memset(&ln, 0, sizeof(ln));
    ln.SizeOfStruct = sizeof(IMAGEHLP_LINE64);
    DWORD ldisp = 0;
    if (!g_dbg.LineFromAddr64(g_proc, pc, &ldisp, &ln) || !ln.FileName) return false;
    char hxFile[MAX_PATH];
    int hxLine = 0;
    bool mapped = false;
    hxLineFor(ln.FileName, (int)ln.LineNumber, hxFile, sizeof(hxFile), &hxLine, &mapped);
    if (!mapped) return false;
    snprintf(file, fcap, "%s", hxFile);
    *lineOut = hxLine;
    return true;
}

::String haxeResolveFrame(const ::String &addr) {
    const char* s = addr.utf8_str();
    if (!s) return ::String("");
    uintptr_t pc = (uintptr_t)strtoull(s, 0, 16);
    if (!pc) return ::String("");
    uintptr_t lookup = pc > 1 ? (pc - 1) : pc;
    char cls[256];
    char method[128];
    char file[MAX_PATH];
    int line = 0;
    bool ok = false;
    if (g_ready) ok = resolveHaxeFrameSym(lookup, cls, sizeof(cls), method, sizeof(method), file, sizeof(file), &line);
    else if (g_pdbReady) ok = resolveHaxeFramePdb(lookup, cls, sizeof(cls), method, sizeof(method), file, sizeof(file), &line);
    if (!ok) return ::String("");
    char out[640];
    snprintf(out, sizeof(out), "%s::%s::%s::%d", cls, method, file, line);
    return ::String(out);
}

::String haxeCallStackString(int skip) {
    uintptr_t frames[48];
    USHORT n = RtlCaptureStackBackTrace((DWORD)skip, 48, (PVOID*)frames, 0);
    return haxeJoinAddresses(frames, (int)n);
}

::String haxeExceptionStackString() {
    if (!t_lastThrow.valid || t_lastThrow.count <= 0) return ::String("");
    return haxeJoinAddresses(t_lastThrow.pcs, t_lastThrow.count);
}

// symMode (CRASH_SYM builds): crash.sym only, never a pdb. Default builds: pdb
// only, crash.sym is never opened. Either way the filter and the extra
// handlers install even when no symbols are available -- module+offset frames
// beat no report at all. CSYM_MODE=sym|pdb overrides the source for testing.
static bool install(bool symMode) {
    char env[32];
    if (GetEnvironmentVariableA("CSYM_MODE", env, sizeof(env)) > 0) {
        if (strcmp(env, "sym") == 0) symMode = true;
        else if (strcmp(env, "pdb") == 0) symMode = false;
    }
    g_modeSym = symMode;
    if (!g_installed) {
        g_installed = true;
        if (!g_dbghelpDll) g_dbghelpDll = LoadLibraryA("dbghelp.dll");
        if (g_dbghelpDll) g_miniDump = (MiniDumpWriteDumpFn)GetProcAddress(g_dbghelpDll, "MiniDumpWriteDump");
        AddVectoredExceptionHandler(1, onVectoredException);
        signal(SIGABRT, onAbortSignal);
        std::set_terminate(onTerminate);
        _set_purecall_handler(onPurecall);
        _set_invalid_parameter_handler(onInvalidParameter);
        SetUnhandledExceptionFilter(onCrash);
    }
    static bool loaded = false;
    static bool loadedOk = false;
    if (!loaded) {
        loaded = true;
        loadedOk = symMode ? load() : loadPdb();
    }
    return loadedOk;
}

static void setBuildInfo(const ::String &hash) {
    const char* s = hash.utf8_str();
    snprintf(g_buildCommit, sizeof(g_buildCommit), "%s", s ? s : "");
}

// Deliberate crashes for verifying the chain: run the exe with --test-crash
static void forceCrash() {
    volatile int* p = (volatile int*)0x10;
    *p = 1;
}

static void forceAbort() {
    abort();
}

static void forceTerminate() {
    std::terminate();
}

extern "C" int __cdecl _purecall(void);
extern "C" void __cdecl _invalid_parameter_noinfo_noreturn(void);

static void forcePureCall() {
    _purecall();
}

static void forceInvalidParameter() {
    _invalid_parameter_noinfo_noreturn();
}

static void forceFastFail() {
    __fastfail(7);
}

static volatile int g_soSink = 0;
static __declspec(noinline) void forceStackOverflowRecurse(int n) {
    volatile char buf[4096];
    buf[0] = (char)n;
    buf[2047] = (char)(n >> 1);
    g_soSink += buf[0] + buf[2047];
    forceStackOverflowRecurse(n + 1);
}

static void forceStackOverflow() {
    forceStackOverflowRecurse(0);
}

} // namespace csym
')
final class NativeCrashWindows {
	/**
	 * Installs the crash filter. CRASH_SYM builds load crash.sym next to the
	 * executable; default builds register the link pdb with dbghelp. Returns
	 * false when no symbols are available -- the filter is installed anyway and
	 * frames will show module+offset.
	 */
	public static function install():Bool {
		#if (cpp && windows)
		#if CRASH_SYM
		return untyped __cpp__("csym::install(true)");
		#else
		return untyped __cpp__("csym::install(false)");
		#end
		#else
		return false;
		#end
	}

	/** True when any symbol source is loaded; used to decide what to tell the user. */
	public static function ready():Bool {
		#if (cpp && windows)
		return untyped __cpp__("csym::g_ready || csym::g_pdbReady");
		#else
		return false;
		#end
	}

	/** Stores the build commit shown in native crash reports. */
	public static function setBuildInfo(commit:String):Void {
		#if (cpp && windows)
		if (Sys.args().length < 0) return;
		untyped __cpp__("csym::setBuildInfo({0})", commit);
		#end
	}

	/** Deliberate crash for verifying the chain: run the exe with --test-crash. */
	public static function testCrash(mode:String = "av"):Void {
		#if (cpp && windows)
		// A real Haxe statement first: gencpp marks raw __cpp__ lines with HXDLIN,
		// which expands to nothing, so this frame would otherwise carry no line number.
		if (Sys.args().length < 0) return;
		switch (mode) {
			case "abort": untyped __cpp__("csym::forceAbort()");
			case "terminate": untyped __cpp__("csym::forceTerminate()");
			case "purecall": untyped __cpp__("csym::forcePureCall()");
			case "invalid": untyped __cpp__("csym::forceInvalidParameter()");
			case "fastfail": untyped __cpp__("csym::forceFastFail()");
			case "stackoverflow": untyped __cpp__("csym::forceStackOverflow()");
			default: untyped __cpp__("csym::forceCrash()");
		}
		#end
	}
}
#end
