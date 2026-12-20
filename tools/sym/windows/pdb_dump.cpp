#include <windows.h>
#include <dbghelp.h>
#include <cstdio>
#include <cstdint>

static FILE* g_out;
static DWORD64 g_base;

struct DbgHelp {
    BOOL    (WINAPI *SetOptions)(DWORD);
    BOOL    (WINAPI *Initialize)(HANDLE, PCSTR, BOOL);
    DWORD64 (WINAPI *LoadModuleEx)(HANDLE, HANDLE, PCSTR, PCSTR, DWORD64, DWORD, PMODLOAD_DATA, DWORD);
    DWORD64 (WINAPI *GetModuleBase64)(HANDLE, DWORD64);
    BOOL    (WINAPI *EnumSymbols)(HANDLE, ULONG64, PCSTR, PSYM_ENUMERATESYMBOLS_CALLBACK, PVOID);
    BOOL    (WINAPI *EnumLines)(HANDLE, ULONG64, PCSTR, PCSTR, PSYM_ENUMLINES_CALLBACK, PVOID);
    BOOL    (WINAPI *UnloadModule64)(HANDLE, DWORD64);
    BOOL    (WINAPI *Cleanup)(HANDLE);
    DWORD   (WINAPI *UnDecorate)(PCSTR, PSTR, DWORD, DWORD);
};
static DbgHelp g_dbg;

static const DWORD SymTagFunction_ = 5;

static void explainMissingDbgHelp()
{
    fprintf(stderr,
        "ERROR: dbghelp.dll could not be loaded.\n"
        "       pdb_dump needs it to read engine.pdb. Trimmed Windows images\n"
        "       (Tiny/LTSC, WinPE, Server Core, some N editions) may lack it.\n"
        "\n"
        "       Fix it with either of these:\n"
        "         1) run  tools/sym/windows/get-dbghelp.ps1  -- copies the dll from this machine\n"
        "            (System32 or the Windows SDK debuggers) next to pdb_dump.exe\n"
        "         2) install \"Debugging Tools for Windows\" from the Windows SDK:\n"
        "            https://developer.microsoft.com/windows/downloads/windows-sdk/\n"
        "            (setup step: Debugging Tools for Windows)\n"
        "\n"
        "       Put the 64-bit dbghelp.dll next to pdb_dump.exe to override the\n"
        "       system one, which also fixes \"Symbols too old for this pdb\".\n"
        "       crash.sym will be skipped; the build and the game are unaffected.\n");
}

static bool loadDbgHelp()
{
    char flag[8];
    if (GetEnvironmentVariableA("PDB_DUMP_NO_DBGHELP", flag, sizeof(flag)) > 0)
        return false;

    HMODULE h = LoadLibraryA("dbghelp.dll");
    if (!h) return false;

    g_dbg.SetOptions       = (BOOL (WINAPI*)(DWORD))GetProcAddress(h, "SymSetOptions");
    g_dbg.Initialize       = (BOOL (WINAPI*)(HANDLE, PCSTR, BOOL))GetProcAddress(h, "SymInitialize");
    g_dbg.LoadModuleEx     = (DWORD64 (WINAPI*)(HANDLE, HANDLE, PCSTR, PCSTR, DWORD64, DWORD, PMODLOAD_DATA, DWORD))GetProcAddress(h, "SymLoadModuleEx");
    g_dbg.GetModuleBase64  = (DWORD64 (WINAPI*)(HANDLE, DWORD64))GetProcAddress(h, "SymGetModuleBase64");
    g_dbg.EnumSymbols      = (BOOL (WINAPI*)(HANDLE, ULONG64, PCSTR, PSYM_ENUMERATESYMBOLS_CALLBACK, PVOID))GetProcAddress(h, "SymEnumSymbols");
    g_dbg.EnumLines        = (BOOL (WINAPI*)(HANDLE, ULONG64, PCSTR, PCSTR, PSYM_ENUMLINES_CALLBACK, PVOID))GetProcAddress(h, "SymEnumLines");
    g_dbg.UnloadModule64   = (BOOL (WINAPI*)(HANDLE, DWORD64))GetProcAddress(h, "SymUnloadModule64");
    g_dbg.Cleanup          = (BOOL (WINAPI*)(HANDLE))GetProcAddress(h, "SymCleanup");
    g_dbg.UnDecorate       = (DWORD (WINAPI*)(PCSTR, PSTR, DWORD, DWORD))GetProcAddress(h, "UnDecorateSymbolName");

    return g_dbg.SetOptions && g_dbg.Initialize && g_dbg.LoadModuleEx && g_dbg.GetModuleBase64
        && g_dbg.EnumSymbols && g_dbg.EnumLines && g_dbg.UnloadModule64 && g_dbg.Cleanup
        && g_dbg.UnDecorate;
}

static BOOL CALLBACK enumSymbols(PSYMBOL_INFO info, ULONG, PVOID)
{
    if (info->Tag != SymTagFunction_) return TRUE;
    char und[2048];
    DWORD n = g_dbg.UnDecorate(info->Name, und, sizeof(und), UNDNAME_NAME_ONLY);
    fprintf(g_out, "F %llu %s\n", (unsigned long long)(info->Address - g_base),
            n ? und : info->Name);
    return TRUE;
}

// keep the path relative to the generated src root (e.g. funkin/backend/.../X.cpp)
// so MakeSym can tell apart same-named files in different packages; fall back to
// the bare file name when the path has no src segment
static void dumpLinePath(const char* full, char* out, size_t cap)
{
    const char* best = nullptr;
    for (const char* p = full; *p; ++p) {
        if ((*p == '\\' || *p == '/') && (p[1] == 's' || p[1] == 'S')
            && (p[2] == 'r') && (p[3] == 'c') && (p[4] == '\\' || p[4] == '/')) {
            best = p + 5;
        }
    }
    if (!best) {
        const char* b1 = strrchr(full, '\\');
        const char* b2 = strrchr(full, '/');
        best = (b1 > b2) ? (b1 ? b1 + 1 : full) : (b2 ? b2 + 1 : full);
    }
    size_t j = 0;
    for (const char* q = best; *q && j + 1 < cap; ++q) {
        out[j++] = (*q == '\\') ? '/' : *q;
    }
    out[j] = 0;
}

static BOOL CALLBACK enumLines(PSRCCODEINFO line, PVOID)
{
    char rel[1024];
    dumpLinePath(line->FileName, rel, sizeof(rel));
    fprintf(g_out, "L %llu %lu %s\n", (unsigned long long)(line->Address - g_base),
            line->LineNumber, rel);
    return TRUE;
}

int main(int argc, char** argv)
{
    if (argc < 3) { fprintf(stderr, "usage: pdb_dump <exe> <out.txt> [pdbSearchDir]\n"); return 2; }

    if (!loadDbgHelp()) {
        explainMissingDbgHelp();
        return 6;
    }

    HANDLE proc = (HANDLE)(ULONG_PTR)1;
    g_dbg.SetOptions(SYMOPT_LOAD_LINES | SYMOPT_UNDNAME | SYMOPT_DEFERRED_LOADS);

    LPCSTR searchPath = argc > 3 ? argv[3] : nullptr;
    if (!g_dbg.Initialize(proc, searchPath, FALSE)) {
        fprintf(stderr, "SymInitialize failed: %lu (dbghelp too old for this pdb?)\n", GetLastError());
        return 3;
    }

    g_base = g_dbg.LoadModuleEx(proc, nullptr, argv[1], nullptr, 0, 0, nullptr, 0);
    if (!g_base) {
        if (GetLastError() == ERROR_SUCCESS)
            g_base = g_dbg.GetModuleBase64(proc, 0);
        if (!g_base) {
            fprintf(stderr, "SymLoadModuleEx failed: %lu\n", GetLastError());
            return 4;
        }
    }

    g_out = fopen(argv[2], "w");
    if (!g_out) return 5;

    if (!g_dbg.EnumSymbols(proc, g_base, nullptr, enumSymbols, nullptr))
        fprintf(stderr, "SymEnumSymbols failed: %lu\n", GetLastError());

    if (!g_dbg.EnumLines(proc, g_base, nullptr, nullptr, enumLines, nullptr))
        fprintf(stderr, "SymEnumLines failed: %lu\n", GetLastError());

    fclose(g_out);
    g_dbg.UnloadModule64(proc, g_base);
    g_dbg.Cleanup(proc);
    return 0;
}
