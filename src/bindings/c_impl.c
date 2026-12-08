#define MA_NO_ENCODING
#define MA_NO_GENERATION
#define MA_NO_RESOURCE_MANAGER
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"

#define TSF_IMPLEMENTATION
#include "tsf.h"

#define TML_IMPLEMENTATION
#include "tml.h"

// Count active voices on a specific MIDI channel.
// TSF's internal voice array isn't cleanly exposed to Zig, so we iterate here.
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

// The SDK's AIL_sprintf takes no buffer length, so the limit below is the only
// bound this function can enforce, and it is the caller's buffer that has to
// be at least this large. MSS documents the same 4096-byte requirement for
// AIL_sprintf; a caller passing a smaller buffer overruns it, here and in the
// original.
#define AIL_SPRINTF_MAX 4096

void AIL_debug_printf(const char* fmt, ...) {
    (void)fmt; // no-op in every build, Debug included; the Zig logger is the debug path
}

char* AIL_sprintf(char* buf, const char* fmt, ...) {
    if (!buf || !fmt) return buf;
    va_list args;
    va_start(args, fmt);
    int written = vsnprintf(buf, AIL_SPRINTF_MAX, fmt, args);
    va_end(args);
    if (written < 0) buf[0] = '\0';
    return buf;
}

// AIL_mem_write behind a C calling convention. src/api/v8.zig stores it on
// every memory-stream create, so it is set before a live stream can reach
// AIL_mem_printf; a pointer rather than a symbol, so this object links into
// test binaries that do not include v8.zig.
__attribute__((visibility("hidden"))) int (*openmiles_mem_write_fn)(void* mem, const void* src, int n) = 0;

// Formats into a stack buffer capped at the AIL_sprintf ceiling (4096) and
// appends the result to the memory stream. A null stream or format, an empty
// result, or one that does not fit writes nothing and returns 0, rather than
// truncating mid-conversion. Returns the bytes written.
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

// Backing symbol for the undocumented `stream_background` export that leaked
// into the MSS 6.1-6.6 export tables (see the drectve block in main.zig). It
// is exported under a version-specific name to byte-match the reference export
// table; no game references it, so a no-op is faithful.
void mss_stream_background_stub(void) {}

// tml_message uses anonymous unions; Zig's @cImport cannot access anonymous
// union fields, so we provide these named accessor functions.
unsigned char openmiles_tml_get_key(tml_message* m) { return m->key; }
unsigned char openmiles_tml_get_velocity(tml_message* m) { return m->velocity; }
unsigned char openmiles_tml_get_control(tml_message* m) { return m->control; }
unsigned char openmiles_tml_get_control_value(tml_message* m) { return m->control_value; }
unsigned char openmiles_tml_get_program(tml_message* m) { return m->program; }
unsigned short openmiles_tml_get_pitch_bend(tml_message* m) { return m->pitch_bend; }
