#ifndef CSYM_HAXE_STACK_H
#define CSYM_HAXE_STACK_H

// Platform-neutral bridge between haxe.NativeStackTrace (injected on windows
// cpp by Macros.buildNativeStackTrace) and the per-platform crash reporter.
// Each platform implementation (NativeCrashWindows.hx now, NativeCrashPosix.hx
// later) defines these three functions; shared table/prettification/line
// helpers live in csym_common.h. Frames are captured as raw return addresses
// on the exception path and symbolized lazily when a stack is actually read;
// normal (non-exception) execution pays nothing.

#include <hxcpp.h>
#include <cstdio>
#include <cstdint>

namespace csym {

// shared serializer for platform implementations: newline separated lowercase
// 0x-prefixed return addresses (consumed by NativeStackTrace.toHaxe)
static ::String haxeJoinAddresses(const uintptr_t* frames, int count) {
    char buf[1600];
    size_t len = 0;
    buf[0] = 0;
    for (int i = 0; i < count && len + 24 < sizeof(buf); ++i) {
        int w = snprintf(buf + len, sizeof(buf) - len, "%s0x%016llX",
                         i == 0 ? "" : "\n", (unsigned long long)frames[i]);
        if (w <= 0) break;
        len += (size_t)w;
    }
    return ::String(buf);
}

// current native stack as newline separated hex return addresses; skip counts
// frames from the top (our helper + NativeStackTrace wrapper + its Haxe caller)
::String haxeCallStackString(int skip);

// last C++ exception throw captured by the vectored exception handler, same
// hex address string format; empty when no throw has been recorded yet
::String haxeExceptionStackString();

// resolves one hex address into "Class::method::file.hx::line"; returns an
// empty string when the address has no Haxe source mapping
::String haxeResolveFrame(const ::String &addr);

} // namespace csym

#endif // CSYM_HAXE_STACK_H
