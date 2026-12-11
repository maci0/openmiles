#define MA_NO_ENCODING
#define MA_NO_GENERATION
#define MA_NO_RESOURCE_MANAGER
/* No AVX2 path ships: the wide mix helpers have no caller and no
   measurement, and an AVX2-capable host compile must not pull the
   256-bit forms (or the cpuid probe that enables them) into the
   SSE2-baseline binary. SSE2 and the scalar fallbacks stay. */
#define MA_NO_AVX2
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"

#define TSF_NO_STDIO
#define TSF_IMPLEMENTATION
#include "tsf.h"

#define TML_NO_STDIO
#define TML_IMPLEMENTATION
#include "tml.h"

// Active voices on one MIDI channel; in C because TSF does not expose its
// voice array to Zig.
int openmiles_tsf_channel_note_count(tsf* f, int channel) {
    if (!f) return 0;
    int count = 0;
    for (int i = 0; i < f->voiceNum; i++) {
        struct tsf_voice* v = &f->voices[i];
        if (v->playingPreset != -1 && v->playingChannel == channel
            && v->ampenv.segment < TSF_SEGMENT_RELEASE) {
            count++;
        }
    }
    return count;
}

// AIL_debug_printf, AIL_sprintf and AIL_mem_printf: implemented in C because
// Zig's LLVM backend refuses C varargs (std.lang.VaList) on x86_64-windows.
#include <stdio.h>
#include <stdarg.h>

// AIL_sprintf takes no buffer length (as in the SDK). Formatting into a
// fixed 4096-byte stack buffer and copying back at most the caller's documented
// minimum would silently truncate honest 4096-byte callers; copying the full
// formatted length overruns a smaller caller buffer. So: refuse any format
// whose output does not fit the documented 4096-byte caller buffer whole
// (writing nothing past the NUL), rather than truncate or overrun. A caller
// with a smaller buffer than documented still overruns on short output, which
// no length-less ABI can prevent; this removes the game-data-driven overflow
// (a long %s from an asset name) that the cap was meant to bound.
#define AIL_SPRINTF_MAX 4096

void AIL_debug_printf(const char* fmt, ...) {
    (void)fmt; // no-op in every build, Debug included; the Zig logger is the debug path
}

char* AIL_sprintf(char* buf, const char* fmt, ...) {
    if (!buf || !fmt) return buf;
    char tmp[AIL_SPRINTF_MAX];
    va_list args;
    va_start(args, fmt);
    int written = vsnprintf(tmp, sizeof(tmp), fmt, args);
    va_end(args);
    if (written < 0 || written >= (int)sizeof(tmp)) {
        buf[0] = '\0';
        return buf;
    }
    memcpy(buf, tmp, (size_t)written + 1);
    return buf;
}

// AIL_mem_write behind a C calling convention. src/api/v8.zig sets it on every
// memory-stream create, so before a live stream can reach AIL_mem_printf. A
// pointer, not a symbol, so this object links into test binaries without v8.zig.
__attribute__((visibility("hidden"))) int (*openmiles_mem_write_fn)(void* mem, const void* src, int n) = 0;

// Formats into a stack buffer capped at the AIL_sprintf ceiling (4096) and
// appends it to the stream. Returns the bytes written; a null stream or format,
// or an empty or non-fitting result, writes nothing and returns 0 (no
// mid-conversion truncation).
int AIL_mem_printf(void* mem, const char* fmt, ...) {
    int (*write)(void*, const void*, int) = __atomic_load_n(&openmiles_mem_write_fn, __ATOMIC_ACQUIRE);
    if (!mem || !fmt || !write) return 0;
    char buf[AIL_SPRINTF_MAX];
    va_list args;
    va_start(args, fmt);
    int written = vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    if (written <= 0 || written >= (int)sizeof(buf)) return 0;
    return write(mem, buf, written);
}

// Backing symbol for the undocumented `stream_background` export in the MSS
// 6.1-6.6 export tables (see the drectve block in main.zig), exported under a
// version-specific name to byte-match the reference table. No game references
// it, so a no-op is faithful.
void mss_stream_background_stub(void) {}

// No openmiles_tml_get_* accessors: tml_message's anonymous-union fields are
// unreachable through Zig's @cImport, so src/engine/midi.zig reads the
// parameter bytes in place (tmlFirstByte/tmlSecondByte) instead of calling
// through this file once per played event.
