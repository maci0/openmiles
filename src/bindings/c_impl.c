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

// AIL_debug_printf and AIL_sprintf: implemented in C to avoid Zig stage2_llvm
// miscompilation of C varargs on Windows.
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

// Variadic formatting bridge for the Zig AIL_mem_printf: formats into a
// fresh malloc'd buffer with vsnprintf and hands it to Zig along with its
// length. The buffer is capped at the AIL_sprintf ceiling (4096): a longer
// formatted result reports failure (NULL) rather than allocating unboundedly
// or truncating mid-conversion. Returns NULL on any failure. The ap pointer
// is dereferenced the same way vsnprintf does. Caller frees.
char* openmiles_vformat_dup(const char* fmt, va_list* ap, unsigned long* out_len) {
    char stack_buf[AIL_SPRINTF_MAX];
    int written = vsnprintf(stack_buf, sizeof(stack_buf), fmt, *ap);
    if (written < 0 || written >= (int)sizeof(stack_buf)) return NULL;
    char* dup = (char*)malloc((size_t)written + 1);
    if (!dup) return NULL;
    memcpy(dup, stack_buf, (size_t)written + 1);
    *out_len = (unsigned long)written;
    return dup;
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
