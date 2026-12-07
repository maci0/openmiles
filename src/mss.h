#ifndef OPENMILES_MSS_H
#define OPENMILES_MSS_H

/* NULL, which callers use to test every handle this header declares. */
#include <stddef.h>

/*
 * C declarations for the OpenMiles mss32 export table.
 *
 * The DLL is built for one historical Miles release at a time
 * (`-Dmss-version=3..9`, default 9) and each build exports only that
 * release's symbols. Define OPENMILES_MSS_VERSION to the matching encoded
 * version before including this header -- 30, 40, 50, 60, 61, 65, 66, 70, 80,
 * 90 -- so the declarations below match the DLL you link against. The default
 * is 90, the build `zig build` produces with no options.
 *
 * This header covers the core surface a title needs for playback, streaming,
 * MIDI, 3D, RIB, filters, timers, the Quick API, file I/O, and (from 8.0 on)
 * the Miles* event-system and SoundBank API. Nothing else is declared: the
 * v7 DSP-stage surface, the AIL_add_*_event_step event-text builders, the
 * per-bus v9 mixer calls, and the legacy midiOut/DLS spellings are exported by
 * the DLL but absent here. For the full per-function list see
 * docs/API_STATUS.md, and the export table itself in src/main.zig.
 */

#ifndef OPENMILES_MSS_VERSION
#define OPENMILES_MSS_VERSION 90
#endif

/* The version is the one build-time value a consumer supplies, and every guard
 * below compares it with >= and <, so an unsupported value is not a build this
 * project produces: it silently selects a declaration set that belongs to no
 * release (45 reads as "between 4 and 5", 95 as "at least 9") and the caller
 * only finds out at link time, or worse, links against a DLL whose
 * AILSOUNDINFO layout the header just misdescribed. Reject it here instead,
 * where the value came from and where the fix is. Keep this list and
 * SUPPORTED_VERSIONS in scripts/check_header.py in step; that script compiles
 * the header once per supported version and once per unsupported value, so a
 * version dropped from one and not the other is caught. */
#if OPENMILES_MSS_VERSION != 30 && \
    OPENMILES_MSS_VERSION != 40 && \
    OPENMILES_MSS_VERSION != 50 && \
    OPENMILES_MSS_VERSION != 60 && \
    OPENMILES_MSS_VERSION != 61 && \
    OPENMILES_MSS_VERSION != 65 && \
    OPENMILES_MSS_VERSION != 66 && \
    OPENMILES_MSS_VERSION != 70 && \
    OPENMILES_MSS_VERSION != 80 && \
    OPENMILES_MSS_VERSION != 90
#error "OPENMILES_MSS_VERSION must be one of 30, 40, 50, 60, 61, 65, 66, 70, 80, 90 (major*10+minor); it selects a -Dmss-version build, default 9 (90)"
#endif

#define MSS_AT_LEAST(v) (OPENMILES_MSS_VERSION >= (v))
#define MSS_BEFORE(v) (OPENMILES_MSS_VERSION < (v))

/* x86 AILSOUNDINFO layout this DLL build reads, asserted against the typedef
 * below. Kept next to the version macros because that is the only place the
 * version is known. */
#if MSS_AT_LEAST(80)
#define MSS_AILSOUNDINFO_SIZE 40
#define MSS_AILSOUNDINFO_CHANNEL_MASK_OFFSET 24
#define MSS_AILSOUNDINFO_SAMPLES_OFFSET 28
#define MSS_AILSOUNDINFO_BLOCK_SIZE_OFFSET 32
#else
#define MSS_AILSOUNDINFO_SIZE 36
#define MSS_AILSOUNDINFO_SAMPLES_OFFSET 24
#define MSS_AILSOUNDINFO_BLOCK_SIZE_OFFSET 28
#endif

#ifdef _WIN32
#define MSS_CALLBACK __stdcall
#define MSS_CDECL __cdecl
#else
#define MSS_CALLBACK
#define MSS_CDECL
#endif

/* RIB provider management switched from __cdecl to __stdcall in MSS 8.0, so a
 * caller built for a pre-8 DLL must push its arguments the other way. */
#if MSS_AT_LEAST(80)
#define MSS_RIB_CALL MSS_CALLBACK
#else
#define MSS_RIB_CALL MSS_CDECL
#endif

typedef int S32;
typedef unsigned int U32;
typedef float F32;
/* For the 64-bit-by-value fields the v8/v9 event API passes (queue IDs, label
 * filters, instance IDs). Only the layout of `unsigned long long` is assumed,
 * which every compiler agrees on for these eight bytes. */
typedef unsigned long long U64;

typedef void* HSAMPLE;
typedef void* HSTREAM;
typedef void* HDIGDRIVER;
typedef void* H3DSAMPLE;
typedef void* H3DPOBJECT;
typedef void* HPROVIDER;
typedef void* HFILTER;
typedef void* HMSSENUM;
typedef void* HTIMER;
typedef void* HREDBOOK;

#define SMP_FREE                 1
#define SMP_DONE                 2
#define SMP_PLAYING              4
#define SMP_STOPPED              8
#define SMP_PLAYINGBUTRELEASED   16

#define SEQ_FREE                 1
#define SEQ_DONE                 2
#define SEQ_PLAYING              4
#define SEQ_STOPPED              8
#define SEQ_PLAYINGBUTRELEASED   16

#define DIG_F_MONO_8             0
#define DIG_F_MONO_16            1
#define DIG_F_STEREO_8           2
#define DIG_F_STEREO_16          3
/* The bits of a DIG_F_* format word: bit 0 is 16-bit, bit 1 is stereo, so
 * DIG_F_MONO_16 == DIG_F_16BITS_MASK and DIG_F_STEREO_16 == both masks.
 * Bit 16 changed meaning at 8.0: before it marked DIG_F_USING_ASI, from 8.0
 * it is DIG_F_MULTICHANNEL_MASK with the channel count in the high 16 bits. */
#define DIG_F_16BITS_MASK        1
#define DIG_F_STEREO_MASK        2
#if MSS_AT_LEAST(80)
#define DIG_F_MULTICHANNEL_MASK  16
#else
#define DIG_F_USING_ASI          16
#endif

/* AIL_quick_status's own QSTAT_* codes, not the SMP_* bitmask above: a
 * loaded-never-played sample is QSTAT_LOADED here and SMP_DONE there. */
#define QSTAT_DONE               1
#define QSTAT_LOADED             2
#define QSTAT_PLAYING            3

/* AIL_file_type / AIL_file_type_named return one of these, the numbering MSS
 * 3.x-9.x gives its AILFILETYPE_* constants. Naming the result beats comparing
 * it against a bare number: a caller can switch on it. A buffer shorter than 8
 * bytes, and one no branch recognises, is AILFILETYPE_UNKNOWN. */
#define AILFILETYPE_UNKNOWN          0
#define AILFILETYPE_PCM_WAV          1
#define AILFILETYPE_ADPCM_WAV        2
#define AILFILETYPE_OTHER_WAV        3
#define AILFILETYPE_VOC              4
#define AILFILETYPE_MIDI             5
#define AILFILETYPE_XMIDI            6
#define AILFILETYPE_DLS              9
#define AILFILETYPE_MLS             10
#define AILFILETYPE_MPEG_L1_AUDIO   11
#define AILFILETYPE_MPEG_L2_AUDIO   12
#define AILFILETYPE_MPEG_L3_AUDIO   13
#define AILFILETYPE_XBOX_ADPCM_WAV  15
#define AILFILETYPE_OGG_VORBIS      16
#define AILFILETYPE_V12_VOICE       17
#define AILFILETYPE_V24_VOICE       18
#define AILFILETYPE_V29_VOICE       19
#define AILFILETYPE_OGG_SPEEX       20
#define AILFILETYPE_S8_VOICE        21
#define AILFILETYPE_S16_VOICE       22
#define AILFILETYPE_S32_VOICE       23
#define AILFILETYPE_BINKA           24

/* The head of a double-buffer ring, the slot AIL_load_sample_buffer resolves to
 * when the caller does not name one. */
#define MSS_BUFFER_HEAD        (-1)

/* AIL_get_preference / AIL_set_preference take a slot number, and the number is
 * ABI: MSS 9.0 renumbered the whole table, so one name is a different slot
 * before and after 9.0. A caller that hard-codes an index instead of naming it
 * therefore reads a neighbour of the setting it asked for, on the version it
 * did not test. These are the two tables, selected by the same
 * OPENMILES_MSS_VERSION as the declarations, and they are the slots the engine
 * gives a default to; a number with no default here is one this build does not
 * name, and the getter reads 0 for it. A number past the table itself (512
 * slots) is dropped by the setter and logged.
 *
 * The numbers are the table this build reads, seeded in `preferences` in
 * src/root.zig; scripts/check_header.py holds the two in step, so a slot that
 * moves fails the gate rather than the caller. */
/* BEGIN preference slots: everything between the two markers below is the
 * preference numbering, and scripts/check_header.py reads it from here to hold
 * it against the engine's table. */
#if MSS_AT_LEAST(90)
#define AIL_MM_PERIOD                    0
#define AIL_TIMERS                       1
#define AIL_ENABLE_MMX_SUPPORT           2
#define DIG_MIXER_CHANNELS               3
#define DIG_ENABLE_RESAMPLE_FILTER       4
#define DIG_RESAMPLING_TOLERANCE         5
#define DIG_DS_FRAGMENT_SIZE             6
#define DIG_DS_FRAGMENT_CNT              7
#define DIG_DS_MIX_FRAGMENT_CNT          8
#define DIG_LEVEL_RAMP_SAMPLES           9
#define DIG_MAX_PREDELAY_MS             10
#define DIG_3D_MUTE_AT_MAX              11
#define DIG_MAX_CHAIN_ELEMENT_SIZE      15
#define DIG_MIN_CHAIN_ELEMENT_TIME      16
#define DIG_OUTPUT_BUFFER_SIZE          18
#define DIG_PREFERRED_WO_DEVICE         19
#define MDI_SEQUENCES                   21
#define MDI_SERVICE_RATE                22
#define MDI_DEFAULT_VOLUME              23
#define MDI_QUANT_ADVANCE               24
#define MDI_DEFAULT_BEND_RANGE          26
#define MDI_SYSEX_BUFFER_SIZE           28
#define DLS_VOICE_LIMIT                 29
#define DLS_TIMEBASE                    30
#define DLS_STREAM_BOOTSTRAP            32
#define DLS_ENABLE_FILTERING            34
#define DLS_GM_PASSTHROUGH              35
#define DLS_ADPCM_TO_ASI_THRESHOLD      36
#else
#define DIG_RESAMPLING_TOLERANCE         0
#define DIG_MIXER_CHANNELS               1
#define DIG_DEFAULT_VOLUME               2
#define MDI_SERVICE_RATE                 3
#define MDI_SEQUENCES                    4
#define MDI_DEFAULT_VOLUME               5
#define MDI_QUANT_ADVANCE                6
#define MDI_ALLOW_LOOP_BRANCHING         7
#define MDI_DEFAULT_BEND_RANGE           8
#define MDI_DOUBLE_NOTE_OFF              9
#define MDI_SYSEX_BUFFER_SIZE           10
#define DIG_OUTPUT_BUFFER_SIZE          11
#define AIL_MM_PERIOD                   12
#define DIG_ENABLE_RESAMPLE_FILTER      31
#define DIG_DECODE_BUFFER_SIZE          32
#endif
/* END preference slots */

#define REDBOOK_STOPPED          0
#define REDBOOK_PLAYING          1
#define REDBOOK_PAUSED           2
#define REDBOOK_ERROR            3

/* Event-system constants (8.0 and later). A sound instance carries a
 * MILESEVENTSOUNDSTATUS mask; an instance that is in none of these states has
 * left the system. */
#define MILESEVENTSOUNDSTATUS_PENDING   0x1
#define MILESEVENTSOUNDSTATUS_PLAYING   0x2
#define MILESEVENTSOUNDSTATUS_COMPLETE  0x4

/* The event text handed to MilesEnqueueEvent is freed once the event has been
 * consumed rather than recycled into the command buffer. */
#define MILESEVENT_ENQUEUE_FREE_EVENT   0x2

/* Seeds an enumerator walk: write this into the enumeration cursor before the
 * first MilesEnumerate* call, and pass back what each call wrote. */
#define MSS_FIRST              ((HMSSENUM)-1)

/* MSS 8.0 inserted `channel_mask` (U32) between `channels` and `samples` for
 * multichannel WAVE_FORMAT_EXTENSIBLE data, taking the struct from 9 fields /
 * 36 bytes to 10 fields / 40 bytes. The v8 and v9 builds read channel_mask at
 * +0x18 and block_size at +0x20; declaring the pre-8 layout for a v8+ build
 * makes the caller write block_size where the DLL reads channel_mask, and the
 * DLL then reads 4 bytes past the caller's struct. Verified by disassembling
 * AIL_API_set_sample_info in the reference DLLs (see src/root.zig). */
#if MSS_AT_LEAST(80)
typedef struct _AILSOUNDINFO {
    S32 format;
    void const* data_ptr;
    U32 data_len;
    U32 rate;
    S32 bits;
    S32 channels;
    U32 channel_mask;
    U32 samples;
    U32 block_size;
    void const* initial_ptr;
} AILSOUNDINFO;
#else
typedef struct _AILSOUNDINFO {
    S32 format;
    void const* data_ptr;
    U32 data_len;
    U32 rate;
    S32 bits;
    S32 channels;
    U32 samples;
    U32 block_size;
    void const* initial_ptr;
} AILSOUNDINFO;
#endif

/* The offsets are ABI, not documentation: AIL_set_sample_info, AIL_compress_ADPCM
 * and AIL_decompress_ADPCM all take an AILSOUNDINFO* the DLL reads by offset.
 * Pin the x86 layout here so a drift in this header is a compile error in the
 * consumer's build instead of a misread at runtime. Pointer width is part of
 * it, which is why the check is conditioned on the 32-bit target this DLL is. */
#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
#if defined(_WIN32) && !defined(_WIN64)
_Static_assert(sizeof(AILSOUNDINFO) == MSS_AILSOUNDINFO_SIZE, "AILSOUNDINFO size does not match this MSS version");
_Static_assert(offsetof(AILSOUNDINFO, samples) == MSS_AILSOUNDINFO_SAMPLES_OFFSET, "AILSOUNDINFO.samples offset does not match this MSS version");
_Static_assert(offsetof(AILSOUNDINFO, block_size) == MSS_AILSOUNDINFO_BLOCK_SIZE_OFFSET, "AILSOUNDINFO.block_size offset does not match this MSS version");
#if MSS_AT_LEAST(80)
_Static_assert(offsetof(AILSOUNDINFO, channel_mask) == MSS_AILSOUNDINFO_CHANNEL_MASK_OFFSET, "AILSOUNDINFO.channel_mask offset does not match this MSS version");
#endif
#endif
#endif

/* MILESEVENTSTATE: the counters MilesGetEventSystemState fills in. */
typedef struct _MILESEVENTSTATE {
    S32 CommandBufferSize;
    S32 HeapSize;
    S32 HeapRemaining;
    S32 LoadedSoundCount;
    S32 PlayingSoundCount;
    S32 LoadedBankCount;
    S32 PersistCount;
    S32 SoundBankManagementMemory;
    S32 SoundDataMemory;
} MILESEVENTSTATE;

/* MILESEVENTSOUNDINFO: one live sound instance, as
 * MilesEnumerateSoundInstances reports it. The three leading U64s are
 * byte-aligned identically under either alignment rule, so a consumer
 * compiling this for the 32-bit x86 target reads the same offsets the DLL
 * writes. */
typedef struct _MILESEVENTSOUNDINFO {
    U64 QueuedID;
    U64 InstanceID;
    U64 EventID;
    void* Sample;
    void* Stream;
    void* UserBuffer;
    S32 UserBufferLen;
    S32 Status;
    U32 Flags;
    S32 UsedDelay;
    F32 UsedVolume;
    F32 UsedPitch;
    char const* UsedSound;
    S32 HasCompletionEvent;
} MILESEVENTSOUNDINFO;

typedef struct _AILREDBOOKTEXT {
    U32 count;
    struct {
        U32 type;
        char* text;
    } entries[1];
} AILREDBOOKTEXT;

typedef void (MSS_CALLBACK *AILTIMERCB)(U32 user);
/* End-of-sample and end-of-stream callbacks share one shape: the handle that
 * finished. HSAMPLE and HSTREAM are both void*, so one typedef covers both. */
typedef void (MSS_CALLBACK *AILSTREAMCB)(void* handle);
typedef S32  (MSS_CALLBACK *AILLENGTHYCB)(U32 done, U32 total);

/* VFS callbacks for AIL_set_file_callbacks. AIL_FILE_OPEN returns the file
 * length and writes the handle it opened to *FileHandle; a 0 length is
 * ambiguous (closed, or open-but-sizeless), so the DLL falls back to a
 * SEEK_END seek before giving up. AIL_FILE_READ returns the byte count, and
 * the DLL treats a short read as a failure. */
#define SEEK_SET 0
#define SEEK_CUR 1
#define SEEK_END 2
typedef U32  (MSS_CALLBACK *AIL_FILE_OPEN)(char const* filename, U32* file_handle);
typedef void (MSS_CALLBACK *AIL_FILE_CLOSE)(U32 file_handle);
typedef S32  (MSS_CALLBACK *AIL_FILE_SEEK)(U32 file_handle, S32 offset, U32 type);
typedef U32  (MSS_CALLBACK *AIL_FILE_READ)(U32 file_handle, void* buffer, U32 bytes_to_read);
/* The async completion callback, with the shape the original SDK declares it.
 * This build serves every async read synchronously, so it never calls one. */
typedef void (MSS_CALLBACK *AIL_FILE_ASYNC_CB)(void const* buffer, U32 bytes, U32 pos);

typedef void* HSEQUENCE;
typedef void* HDLSDRIVER;
typedef void* HDLSBANK;

#ifdef __cplusplus
extern "C" {
#endif

// Core System
/* AIL_startup is reference-counted and returns the number of live uses, so the
 * first call answers 1. Every start owes exactly one AIL_shutdown: a shutdown
 * that leaves uses outstanding returns without touching the engine, and the
 * last one closes the digital and MIDI drivers. A game that starts the DLL and
 * its own audio module can therefore hold the engine up for as long as it
 * wants, and a shutdown with no start behind it is harmless.
 *
 * AIL_last_error is the only error channel the API has, and the rules for
 * reading it matter more than the spelling:
 *   - it points into one static 256-byte buffer inside the DLL. The pointer is
 *     the same on every call and must never be freed or written to;
 *   - the text is overwritten by the next call that fails, so copy it before
 *     calling anything else if it has to outlive the next line;
 *   - the buffer is process-wide, not per-thread, so a failure on another
 *     thread lands in it too. Read it on the thread whose call failed;
 *   - it is never NULL, and an empty string means no error has been set. A
 *     call that succeeds does not clear it, so a caller that checks has to
 *     check right after the call it cares about.
 * A message too long for the buffer is reported as "Error message too long"
 * rather than a truncated string that reads as the whole error. */
S32        MSS_CALLBACK AIL_startup(void);
void       MSS_CALLBACK AIL_shutdown(void);
char*      MSS_CALLBACK AIL_last_error(void);
#if MSS_AT_LEAST(60)
char*      MSS_CALLBACK AIL_set_redist_directory(char const* dir);
#endif
/* `number` is one of the MSS_* preference names above, which the build's
 * version selects between two numberings. Both return the previous value of
 * the slot, 0 for a slot this build does not name and a number past the table. */
S32        MSS_CALLBACK AIL_get_preference(U32 number);
S32        MSS_CALLBACK AIL_set_preference(U32 number, S32 value);

// Digital Audio Driver
#if MSS_AT_LEAST(61)
/* The process has one output device, and the opens are counted: a second
 * AIL_open_digital_driver (or an AIL_waveOutOpen, which takes the same device)
 * returns the handle the first one built rather than a second engine. Each open
 * owes one AIL_close_digital_driver, and the device goes away with the last of
 * them. A close of a handle no open still holds is ignored. */
HDIGDRIVER MSS_CALLBACK AIL_open_digital_driver(U32 frequency, S32 bits, S32 channels, U32 flags);
void       MSS_CALLBACK AIL_close_digital_driver(HDIGDRIVER dig);
#endif
/* A game whose main loop already calls AIL_serve does not have to: the device
 * is mixed on the audio driver's own thread. What the call does on the calling
 * thread is advance the 3D sources that asked for automatic dead reckoning by
 * the time since the previous serve, so it belongs in a per-frame call, not in
 * a tight loop: a loop that has nothing to wait for keeps a core busy for as
 * long as it runs. */
void       MSS_CALLBACK AIL_serve(void);
#if MSS_BEFORE(62)
void       MSS_CALLBACK AIL_set_digital_master_volume(HDIGDRIVER dig, S32 master_volume);
S32        MSS_CALLBACK AIL_digital_master_volume(HDIGDRIVER dig);
#endif
#if MSS_BEFORE(67)
U32        MSS_CALLBACK AIL_waveOutOpen(HDIGDRIVER* drvr_ptr, U32* lphwo, S32 device_id, void* format);
#endif
/* The pair a game calls around a mode change or a modal pause, where the
 * device is wanted back afterwards. There is no device to hand over in this
 * build: the driver keeps its output, playback continues, and the calls exist
 * so the sequence links and returns success. Both answer 1 for a live driver
 * and 0 for NULL, so the return can be ignored safely. */
S32        MSS_CALLBACK AIL_digital_handle_release(HDIGDRIVER dig);
S32        MSS_CALLBACK AIL_digital_handle_reacquire(HDIGDRIVER dig);

// Sample Management
/* The handle comes from AIL_allocate_sample_handle and is released with
 * AIL_release_sample_handle, which is the only call that frees it; the image
 * the sample plays stays owned by the caller and must outlive the handle.
 * Every call in this section takes NULL as a no-op. The levels are 0-127, a pan
 * is -127 to 127, and a playback rate is the rate the file is to play at, in
 * the same units AIL_sample_playback_rate reports: the rate the file carries
 * is its own pitch, a rate of 0 or less leaves the current rate alone, and
 * AIL_set_sample_playback_rate_factor is the separate 0.0-1.0 multiplier a v7
 * build adds on top. A load that fails returns 0 with the reason in
 * AIL_last_error, and the handle stays allocated and reusable. */
HSAMPLE    MSS_CALLBACK AIL_allocate_sample_handle(HDIGDRIVER dig);
void       MSS_CALLBACK AIL_release_sample_handle(HSAMPLE S);
#if MSS_AT_LEAST(80)
/* v7 takes two extra S32 arguments; v8+ takes an output format and reports
 * success, v3-v6.6 takes none. The arity is part of the stdcall decoration,
 * so each range needs its own declaration. */
S32        MSS_CALLBACK AIL_init_sample(HSAMPLE S, S32 format);
#elif MSS_AT_LEAST(70)
void       MSS_CALLBACK AIL_init_sample(HSAMPLE S, S32 cb_type, S32 cb_param);
#else
void       MSS_CALLBACK AIL_init_sample(HSAMPLE S);
#endif
/* block is not meaningful here: the call always reads a whole file image out
 * of memory. Chunked double-buffered playback uses AIL_load_sample_buffer
 * instead. Pass 0. */
S32        MSS_CALLBACK AIL_set_sample_file(HSAMPLE S, void const* file_image, S32 block);
#if MSS_AT_LEAST(50)
S32        MSS_CALLBACK AIL_set_named_sample_file(HSAMPLE S, char const* file_type, void const* file_image, S32 size, U32 flags);
#endif
void       MSS_CALLBACK AIL_set_sample_address(HSAMPLE S, void const* start, U32 len);
#if MSS_BEFORE(67)
void       MSS_CALLBACK AIL_set_sample_type(HSAMPLE S, S32 format, U32 flags);
#endif
void       MSS_CALLBACK AIL_start_sample(HSAMPLE S);
void       MSS_CALLBACK AIL_stop_sample(HSAMPLE S);
void       MSS_CALLBACK AIL_resume_sample(HSAMPLE S);
void       MSS_CALLBACK AIL_end_sample(HSAMPLE S);
/* No AIL_pause_sample: no Miles release ever exported that name, so the DLL
 * does not provide it and a call to it would not link. */
U32        MSS_CALLBACK AIL_sample_status(HSAMPLE S);
#if MSS_BEFORE(62)
S32        MSS_CALLBACK AIL_sample_volume(HSAMPLE S);
S32        MSS_CALLBACK AIL_sample_pan(HSAMPLE S);
void       MSS_CALLBACK AIL_set_sample_volume(HSAMPLE S, S32 volume);
void       MSS_CALLBACK AIL_set_sample_pan(HSAMPLE S, S32 pan);
#endif
S32        MSS_CALLBACK AIL_sample_playback_rate(HSAMPLE S);
#if MSS_AT_LEAST(65)
void       MSS_CALLBACK AIL_set_sample_volume_pan(HSAMPLE S, S32 volume, S32 pan);
#endif
void       MSS_CALLBACK AIL_set_sample_playback_rate(HSAMPLE S, S32 rate);
void       MSS_CALLBACK AIL_set_sample_loop_count(HSAMPLE S, S32 count);
S32        MSS_CALLBACK AIL_sample_loop_count(HSAMPLE S);
#if MSS_AT_LEAST(50)
void       MSS_CALLBACK AIL_sample_ms_position(HSAMPLE S, S32* total_ms, S32* current_ms);
void       MSS_CALLBACK AIL_set_sample_ms_position(HSAMPLE S, S32 ms);
#endif
U32        MSS_CALLBACK AIL_sample_position(HSAMPLE S);
void       MSS_CALLBACK AIL_set_sample_position(HSAMPLE S, U32 pos);
U32        MSS_CALLBACK AIL_active_sample_count(HDIGDRIVER dig);
void*      MSS_CALLBACK AIL_register_EOS_callback(HSAMPLE S, AILSTREAMCB callback);

// Streaming Audio
HSTREAM    MSS_CALLBACK AIL_open_stream(HDIGDRIVER dig, char const* filename, S32 stream_mem);
void       MSS_CALLBACK AIL_close_stream(HSTREAM stream);
void       MSS_CALLBACK AIL_start_stream(HSTREAM stream);
void       MSS_CALLBACK AIL_pause_stream(HSTREAM stream, S32 onoff);
#if MSS_BEFORE(62)
void       MSS_CALLBACK AIL_set_stream_volume(HSTREAM stream, S32 volume);
void       MSS_CALLBACK AIL_set_stream_pan(HSTREAM stream, S32 pan);
S32        MSS_CALLBACK AIL_stream_volume(HSTREAM stream);
S32        MSS_CALLBACK AIL_stream_pan(HSTREAM stream);
#endif
#if MSS_BEFORE(67)
void       MSS_CALLBACK AIL_set_stream_playback_rate(HSTREAM stream, S32 rate);
S32        MSS_CALLBACK AIL_stream_playback_rate(HSTREAM stream);
#endif
void       MSS_CALLBACK AIL_set_stream_loop_count(HSTREAM stream, S32 count);
S32        MSS_CALLBACK AIL_stream_loop_count(HSTREAM stream);
#if MSS_AT_LEAST(50)
void       MSS_CALLBACK AIL_set_stream_ms_position(HSTREAM stream, S32 ms);
void       MSS_CALLBACK AIL_stream_ms_position(HSTREAM stream, S32* total_ms, S32* current_ms);
#endif
/* Signed: a null or errored stream reports -1, so a U32 return would read that
 * back as 4294967295 instead of a distinguishable failure. */
S32        MSS_CALLBACK AIL_stream_status(HSTREAM stream);
void*      MSS_CALLBACK AIL_register_stream_callback(HSTREAM stream, AILSTREAMCB callback);
void       MSS_CALLBACK AIL_auto_service_stream(HSTREAM stream, S32 onoff);

// Double-buffered streaming
/* The one route to playing a file the caller does not hold whole in memory:
 * a fixed-size ring of application-owned buffers the mixer plays while the
 * application fills the next one. AIL_open_stream covers the file case; this
 * covers an asset the title streams out of its own archive.
 *
 * The sample needs a format before the ring means anything, and where that
 * format comes from is the version split: a pre-6.7 build takes it from
 * AIL_set_sample_type, while 6.7 dropped that call and every later build takes
 * it from AIL_set_sample_info, which fills an AILSOUNDINFO's channels and bits
 * and is declared below. Without one, AIL_load_sample_buffer reads each buffer
 * as a complete encoded file image instead of as PCM.
 *
 * Each slot stays owned by the caller until the transport reports it free
 * again, so a buffer must not be refilled while a "ready" call below still
 * names it as in use. */
S32        MSS_CALLBACK AIL_load_sample_buffer(HSAMPLE S, S32 buffer_num, void* data, U32 len);
#if MSS_BEFORE(71)
/* The slot AIL_load_sample_buffer would fill next (MSS_BUFFER_HEAD), or -1 when
 * the ring is full. A whole-image sample reports 0 once it is finished and -1
 * while it is still playing. */
S32        MSS_CALLBACK AIL_sample_buffer_ready(HSAMPLE S);
#endif
#if MSS_AT_LEAST(80)
/* Ring size, 2 to 8; the setter returns 0 for a count outside that range and 1
 * when it took, and both default to 2. The setter is the only way to get a ring
 * deeper than 2, and it has to run before the first AIL_load_sample_buffer. */
S32        MSS_CALLBACK AIL_set_sample_buffer_count(HSAMPLE S, S32 count);
S32        MSS_CALLBACK AIL_sample_buffer_count(HSAMPLE S);
/* 8.0 replaced the pre-8 "which slot" question with a yes/no: 1 when at least
 * one slot is free to refill, 0 when the ring is full, -1 for a null handle.
 * AIL_sample_buffer_ready, which named the slot, is not exported by this
 * build. */
S32        MSS_CALLBACK AIL_sample_buffer_available(HSAMPLE S);
#endif
/* Start/end of buffer, fired as each AIL_load_sample_buffer is accepted. The
 * callback is handed the sample; which slot it concerns is asked for with the
 * "ready"/"available" call above, and the previous callback is returned so it
 * can be restored. A NULL callback unregisters. */
void*      MSS_CALLBACK AIL_register_SOB_callback(HSAMPLE S, AILSTREAMCB callback);

// MIDI API
/* The build exports the XMIDI-spelled driver pair, not AIL_open_midi_driver /
 * AIL_close_midi_driver: no Miles release exported those two names either. The
 * MIDI surface is therefore available on 6.1-7.0 builds only; from 8.0 on, use
 * the v8/v9 event and SoundBank APIs (docs/API_STATUS.md). */
#if MSS_AT_LEAST(61) && MSS_BEFORE(71)
HDLSDRIVER  MSS_CALLBACK AIL_open_XMIDI_driver(U32 flags);
void        MSS_CALLBACK AIL_close_XMIDI_driver(HDLSDRIVER driver);
#endif
#if MSS_BEFORE(71)
HSEQUENCE   MSS_CALLBACK AIL_allocate_sequence_handle(HDLSDRIVER driver);
void        MSS_CALLBACK AIL_release_sequence_handle(HSEQUENCE S);
S32         MSS_CALLBACK AIL_init_sequence(HSEQUENCE S, void const* start, S32 sequence_num);
void        MSS_CALLBACK AIL_start_sequence(HSEQUENCE S);
void        MSS_CALLBACK AIL_stop_sequence(HSEQUENCE S);
void        MSS_CALLBACK AIL_resume_sequence(HSEQUENCE S);
U32         MSS_CALLBACK AIL_sequence_status(HSEQUENCE S);
void        MSS_CALLBACK AIL_set_sequence_volume(HSEQUENCE S, S32 volume, S32 ms);
void        MSS_CALLBACK AIL_set_sequence_loop_count(HSEQUENCE S, S32 loop_count);
void        MSS_CALLBACK AIL_branch_index(HSEQUENCE S, U32 marker_number);
#endif

#if MSS_AT_LEAST(50) && MSS_BEFORE(71)
HDLSBANK    MSS_CALLBACK AIL_DLS_load_file(HDLSDRIVER driver, char const* filename, U32 flags);
#endif

// RIB functions
#if MSS_AT_LEAST(40)
// S32, not long: the exported symbol takes a 4-byte stack slot on every
// version and target (the SDK spells it long, which is 32-bit under LLP64 but
// 64-bit under LP64, so a long prototype miscompiles a 64-bit caller).
HPROVIDER   MSS_RIB_CALL RIB_alloc_provider_handle(S32 module);
void        MSS_RIB_CALL RIB_free_provider_handle(HPROVIDER provider);
void        MSS_RIB_CALL RIB_register_interface(HPROVIDER provider, char const* name, S32 count, void const* entries);
void        MSS_RIB_CALL RIB_unregister_interface(HPROVIDER provider, char const* name, S32 count, void const* entries);
S32         MSS_RIB_CALL RIB_request_interface(HPROVIDER provider, char const* name, S32 count, void* entries);
#endif
#if MSS_AT_LEAST(50)
#if MSS_BEFORE(62)
HPROVIDER   MSS_CALLBACK RIB_provider_library_handle(void);
#endif
S32         MSS_CALLBACK RIB_load_application_providers(char const* dir);
S32         MSS_CALLBACK RIB_enumerate_providers(char const* name, HMSSENUM* next, HPROVIDER* handle);
#endif
#if MSS_AT_LEAST(60)
HPROVIDER   MSS_CALLBACK RIB_find_files_provider(char const* name, char const* property, char const* filename, char const* search_dir, char const* file_ext);
#endif

// Filter API
/* Filtering is driven through the DSP-property names (AIL_*_property) in
 * v7+, and through AIL_filter_attribute below in 6.x; the
 * AIL_set_sample_filter / AIL_set_filter_attribute spellings were never
 * exported by any Miles release. In this build the v7+ AIL_filter_property
 * export drives the same clamped Cutoff/Order set on the filter opened
 * for the given provider (RIB_NOERR, or RIB_NOT_FOUND for an unknown
 * property or a provider with no opened filter), even though no
 * *_property filter names are declared below; the unified
 * AIL_set_sample_low_pass_cut_off (v6.5+)
 * stores the normalized cutoff and forwards it only when a filter is
 * attached. */
#if MSS_AT_LEAST(60)
HFILTER     MSS_CALLBACK AIL_open_filter(HPROVIDER lib, HDIGDRIVER dig);
void        MSS_CALLBACK AIL_close_filter(HFILTER filter);
#if MSS_BEFORE(67)
void        MSS_CALLBACK AIL_filter_attribute(HFILTER filter, char const* name, void* val);
#endif
S32         MSS_CALLBACK AIL_enumerate_filters(HMSSENUM* next, HPROVIDER* dest, char** name);
#endif

// 3D Audio API
#if MSS_AT_LEAST(50) && MSS_BEFORE(67)
H3DSAMPLE   MSS_CALLBACK AIL_allocate_3D_sample_handle(HDIGDRIVER dig);
void        MSS_CALLBACK AIL_release_3D_sample_handle(H3DSAMPLE S);
S32         MSS_CALLBACK AIL_set_3D_sample_file(H3DSAMPLE S, void const* file_image);
void        MSS_CALLBACK AIL_set_3D_position(H3DPOBJECT obj, F32 x, F32 y, F32 z);
void        MSS_CALLBACK AIL_set_3D_velocity(H3DPOBJECT obj, F32 x, F32 y, F32 z, F32 factor);
void        MSS_CALLBACK AIL_set_3D_orientation(H3DPOBJECT obj, F32 front_x, F32 front_y, F32 front_z, F32 up_x, F32 up_y, F32 up_z);
S32         MSS_CALLBACK AIL_enumerate_3D_providers(HMSSENUM* next, HPROVIDER* dest, char** name);
/* v4/v5 grew two extra F32 arguments; the arity is part of the stdcall
 * decoration, so each range needs its own declaration. */
#if MSS_BEFORE(60)
void        MSS_CALLBACK AIL_set_3D_sample_distances(H3DSAMPLE S, F32 max_dist, F32 min_dist, F32 cone_inner, F32 cone_outer);
#else
void        MSS_CALLBACK AIL_set_3D_sample_distances(H3DSAMPLE S, F32 max_dist, F32 min_dist);
#endif
#endif

#if MSS_AT_LEAST(70)
void        MSS_CALLBACK AIL_set_listener_3D_position(HDIGDRIVER dig, F32 x, F32 y, F32 z);
void        MSS_CALLBACK AIL_set_listener_3D_velocity(HDIGDRIVER dig, F32 x, F32 y, F32 z, F32 factor);
void        MSS_CALLBACK AIL_set_listener_3D_orientation(HDIGDRIVER dig, F32 front_x, F32 front_y, F32 front_z, F32 up_x, F32 up_y, F32 up_z);
#endif

// Unified audio API (v7 and later)
#if MSS_AT_LEAST(65)
/* v6.5 introduced the level/pan getters and the master level and reverb
 * calls on the ordinary HSAMPLE/HDIGDRIVER handles; v7 moved 3D onto the
 * same HSAMPLE and dropped the H3DSAMPLE family. A NULL handle is a no-op:
 * every call below returns without touching state. The low-pass cutoff widened
 * at 8.0 to take a channel,
 * and the master reverb and room-type calls widened at 9.0 to take a bus
 * index, so each arity needs its own declaration: the count is part of the
 * stdcall decoration. */
void        MSS_CALLBACK AIL_set_sample_volume_levels(HSAMPLE S, F32 left_level, F32 right_level);
void        MSS_CALLBACK AIL_sample_volume_levels(HSAMPLE S, F32* left_level, F32* right_level);
/* The unified getter, not the pre-8 AIL_set_sample_volume_pan(HSAMPLE, S32,
 * S32): this one reports the normalized 0.0-1.0 volume and pan the application
 * set (0.5 is a centred pan) through the pointers, and a null pointer leaves
 * that half untouched. */
void        MSS_CALLBACK AIL_sample_volume_pan(HSAMPLE S, F32* volume, F32* pan);
void        MSS_CALLBACK AIL_set_sample_reverb_levels(HSAMPLE S, F32 dry_level, F32 wet_level);
void        MSS_CALLBACK AIL_sample_reverb_levels(HSAMPLE S, F32* dry_level, F32* wet_level);
#if MSS_AT_LEAST(80)
void        MSS_CALLBACK AIL_set_sample_low_pass_cut_off(HSAMPLE S, S32 channel, F32 cut_off);
F32         MSS_CALLBACK AIL_sample_low_pass_cut_off(HSAMPLE S, S32 channel);
#else
void        MSS_CALLBACK AIL_set_sample_low_pass_cut_off(HSAMPLE S, F32 cut_off);
F32         MSS_CALLBACK AIL_sample_low_pass_cut_off(HSAMPLE S);
#endif
F32         MSS_CALLBACK AIL_digital_master_volume_level(HDIGDRIVER dig);
void        MSS_CALLBACK AIL_set_digital_master_volume_level(HDIGDRIVER dig, F32 master_volume);
#endif

#if MSS_AT_LEAST(65) && MSS_BEFORE(90)
void        MSS_CALLBACK AIL_set_digital_master_reverb(HDIGDRIVER dig, F32 reverb_decay_time, F32 reverb_predelay, F32 reverb_damping);
void        MSS_CALLBACK AIL_digital_master_reverb(HDIGDRIVER dig, F32* reverb_time, F32* reverb_predelay, F32* reverb_damping);
void        MSS_CALLBACK AIL_set_digital_master_reverb_levels(HDIGDRIVER dig, F32 dry_level, F32 wet_level);
void        MSS_CALLBACK AIL_digital_master_reverb_levels(HDIGDRIVER dig, F32* dry_level, F32* wet_level);
#elif MSS_AT_LEAST(90)
/* v9.0 put every master effect on a named bus, so each of these grew a bus
 * index as its first argument after the driver. */
void        MSS_CALLBACK AIL_set_digital_master_reverb(HDIGDRIVER dig, S32 bus_index, F32 reverb_decay_time, F32 reverb_predelay, F32 reverb_damping);
void        MSS_CALLBACK AIL_digital_master_reverb(HDIGDRIVER dig, S32 bus_index, F32* reverb_time, F32* reverb_predelay, F32* reverb_damping);
void        MSS_CALLBACK AIL_set_digital_master_reverb_levels(HDIGDRIVER dig, S32 bus_index, F32 dry_level, F32 wet_level);
void        MSS_CALLBACK AIL_digital_master_reverb_levels(HDIGDRIVER dig, S32 bus_index, F32* dry_level, F32* wet_level);
#endif

#if MSS_AT_LEAST(70) && MSS_BEFORE(90)
/* AIL_set_room_type returns void here, matching what the DLL actually
 * implements; the S32 the original SDK header spells is a return value it
 * never filled in. AIL_room_type is the one that reports the current setting. */
void        MSS_CALLBACK AIL_set_room_type(HDIGDRIVER dig, S32 room_type);
S32         MSS_CALLBACK AIL_room_type(HDIGDRIVER dig);
#elif MSS_AT_LEAST(90)
void        MSS_CALLBACK AIL_set_room_type(HDIGDRIVER dig, S32 bus_index, S32 room_type);
S32         MSS_CALLBACK AIL_room_type(HDIGDRIVER dig, S32 bus_index);
#endif

#if MSS_AT_LEAST(70)
/* 3D on the ordinary HSAMPLE: the H3DSAMPLE spellings above stop at 6.6, and
 * these are what a v7 or later build exports. The AIL_set_* forms take the
 * values, the AIL_sample_* forms read them back, and a null pointer on a
 * getter leaves that component unchanged. */
void        MSS_CALLBACK AIL_set_sample_3D_position(HSAMPLE S, F32 x, F32 y, F32 z);
S32         MSS_CALLBACK AIL_sample_3D_position(HSAMPLE S, F32* x, F32* y, F32* z);
void        MSS_CALLBACK AIL_set_sample_3D_velocity(HSAMPLE S, F32 dx, F32 dy, F32 dz, F32 magnitude);
void        MSS_CALLBACK AIL_set_sample_3D_velocity_vector(HSAMPLE S, F32 dx, F32 dy, F32 dz);
void        MSS_CALLBACK AIL_sample_3D_velocity(HSAMPLE S, F32* dx, F32* dy, F32* dz);
void        MSS_CALLBACK AIL_set_sample_3D_orientation(HSAMPLE S, F32 front_x, F32 front_y, F32 front_z, F32 up_x, F32 up_y, F32 up_z);
void        MSS_CALLBACK AIL_sample_3D_orientation(HSAMPLE S, F32* front_x, F32* front_y, F32* front_z, F32* up_x, F32* up_y, F32* up_z);
/* Angles are in degrees, and outer_volume_level is a 0.0-1.0 gain played
 * outside the cone; the getter reports back what was set. */
void        MSS_CALLBACK AIL_set_sample_3D_cone(HSAMPLE S, F32 inner_angle, F32 outer_angle, F32 outer_volume_level);
void        MSS_CALLBACK AIL_sample_3D_cone(HSAMPLE S, F32* inner_angle, F32* outer_angle, F32* outer_volume_level);
/* Distances are in world units, and auto_3D_wet_atten is stored and reported
 * back verbatim; it selects no routing in this build. */
void        MSS_CALLBACK AIL_set_sample_3D_distances(HSAMPLE S, F32 max_dist, F32 min_dist, S32 auto_3D_wet_atten);
void        MSS_CALLBACK AIL_sample_3D_distances(HSAMPLE S, F32* max_dist, F32* min_dist, S32* auto_3D_wet_atten);
/* Advance a source this build moves by hand: the position is advanced by the
 * velocity AIL_set_sample_3D_velocity stored, and nothing advances it
 * per frame, so a moving source needs this call. */
void        MSS_CALLBACK AIL_update_sample_3D_position(HSAMPLE S, F32 dt_ms);
void        MSS_CALLBACK AIL_set_sample_obstruction(HSAMPLE S, F32 obstruction);
F32         MSS_CALLBACK AIL_sample_obstruction(HSAMPLE S);
void        MSS_CALLBACK AIL_set_sample_occlusion(HSAMPLE S, F32 occlusion);
F32         MSS_CALLBACK AIL_sample_occlusion(HSAMPLE S);
void        MSS_CALLBACK AIL_set_sample_exclusion(HSAMPLE S, F32 exclusion);
F32         MSS_CALLBACK AIL_sample_exclusion(HSAMPLE S);
S32         MSS_CALLBACK AIL_set_sample_info(HSAMPLE S, AILSOUNDINFO const* info);
#endif

#if MSS_AT_LEAST(70)
void        MSS_CALLBACK AIL_listener_3D_position(HDIGDRIVER dig, F32* x, F32* y, F32* z);
void        MSS_CALLBACK AIL_listener_3D_velocity(HDIGDRIVER dig, F32* dx, F32* dy, F32* dz);
void        MSS_CALLBACK AIL_set_listener_3D_velocity_vector(HDIGDRIVER dig, F32 dx, F32 dy, F32 dz);
void        MSS_CALLBACK AIL_listener_3D_orientation(HDIGDRIVER dig, F32* front_x, F32* front_y, F32* front_z, F32* up_x, F32* up_y, F32* up_z);
void        MSS_CALLBACK AIL_update_listener_3D_position(HDIGDRIVER dig, F32 dt_ms);
#endif

#if MSS_AT_LEAST(65) && MSS_BEFORE(67)
/* 6.5-6.6 only: the per-stream half of the level/pan/reverb/low-pass family,
 * dropped again in 7.x when the stream handle lost its own controls. */
void        MSS_CALLBACK AIL_set_stream_volume_levels(HSTREAM stream, F32 left_level, F32 right_level);
void        MSS_CALLBACK AIL_stream_volume_levels(HSTREAM stream, F32* left_level, F32* right_level);
void        MSS_CALLBACK AIL_stream_volume_pan(HSTREAM stream, F32* volume, F32* pan);
void        MSS_CALLBACK AIL_set_stream_reverb_levels(HSTREAM stream, F32 dry_level, F32 wet_level);
void        MSS_CALLBACK AIL_stream_reverb_levels(HSTREAM stream, F32* dry_level, F32* wet_level);
void        MSS_CALLBACK AIL_set_stream_low_pass_cut_off(HSTREAM stream, F32 cut_off);
F32         MSS_CALLBACK AIL_stream_low_pass_cut_off(HSTREAM stream);
#endif

// Event system / SoundBank API (8.0 and later)
// The `Miles*` names are what the 8.0 and 9.x DLLs export; the 9.x SDK only
// aliases AIL_* spellings onto them, so calling Miles* directly is correct on
// both. Handles are opaque and are never freed by the DLL: a system from
// MilesStartupEventSystem lives until MilesShutdownEventSystem, a bank from
// MilesAddSoundBank until MilesReleaseSoundBank.
// Several calls take the 64-bit fields (queue IDs, label filters, instance IDs)
// by value, which on the 32-bit stdcall ABI occupies two stack slots. A 32-bit
// declaration there would corrupt the caller's stack, so U64 is the type.
#if MSS_AT_LEAST(80)

/* Start an event system over `driver` (an HDIGDRIVER, or NULL for a standalone
 * one) with a command buffer of `command_buf_len` bytes. `memory_buf` and
 * `memory_len` are accepted and ignored: persistent presets are heap-allocated
 * per name. Returns the system handle, or NULL with the reason in
 * AIL_last_error(). */
void*       MSS_CALLBACK MilesStartupEventSystem(void* driver, S32 command_buf_len, void* memory_buf, S32 memory_len);
void        MSS_CALLBACK MilesShutdownEventSystem(void);
#if MSS_AT_LEAST(90)
/* Attach a second system to an existing one; returns the new handle. */
void*       MSS_CALLBACK MilesAddEventSystem(void* driver);
#endif

/* Heap and instance counters for the system. `state` is left untouched when it
 * is NULL. A v9 build takes the system to read; a v8 build has one global
 * system and takes only the output. */
#if MSS_AT_LEAST(90)
void        MSS_CALLBACK MilesGetEventSystemState(void* system, MILESEVENTSTATE* state);
#else
void        MSS_CALLBACK MilesGetEventSystemState(MILESEVENTSTATE* state);
#endif

#if MSS_AT_LEAST(90)
/* Variables: the name is resolved against the system's own variable table, and
 * an unknown name is a no-op rather than an error. The Get forms report whether
 * the name resolved and write through `value` when it did, leaving it untouched
 * otherwise; `value` may be NULL. `system` is the handle
 * MilesStartupEventSystem returned, the same handle MilesGetEventSystemState
 * and MilesSetSoundLabelLimits take. A v8 build has one global system and does
 * not export these four at all. */
void        MSS_CALLBACK MilesSetVarI(void* system, char const* name, S32 value);
void        MSS_CALLBACK MilesSetVarF(void* system, char const* name, F32 value);
S32         MSS_CALLBACK MilesGetVarI(void* system, char const* name, S32* value);
S32         MSS_CALLBACK MilesGetVarF(void* system, char const* name, F32* value);
#endif

/* Queue a compiled event for playback. `event` points at event text, either
 * MilesFindEvent's result or one the DLL's AIL_create_event plus the
 * AIL_add_*_event_step builders produced; those constructors are exported but
 * not declared here, so their signatures are in docs/API_STATUS.md and the
 * export table in src/main.zig. `user_buffer` and `user_buffer_len` attach
 * caller data to the resulting instance, which the instance reports back
 * through MilesEnumerateSoundInstances. `flags` takes the
 * MILESEVENT_ENQUEUE_* values. The return is the queue ID that
 * MilesEnumerateSoundInstances matches on, or 0 if the event was rejected. */
U64         MSS_CALLBACK MilesEnqueueEvent(void const* event, void* user_buffer, S32 user_buffer_len, S32 flags, U64 event_filter);
#if MSS_AT_LEAST(90)
/* The same, against one named event system instead of the current one, and
 * against an event named rather than supplied as text. */
U64         MSS_CALLBACK MilesEnqueueEventContext(void* system, void const* event, void* user_buffer, S32 user_buffer_len, S32 flags, U64 event_filter);
U64         MSS_CALLBACK MilesEnqueueEventByName(char const* event_name);
#endif

/* Begin/Complete bracket the frames a game enqueues, so a batch of events all
 * resolve their variables against one consistent view. Both start their half
 * of that work (Begin moves pending instances to playing, Complete reaps the
 * finished ones) and return 0. */
S32         MSS_CALLBACK MilesBeginEventQueueProcessing(void);
S32         MSS_CALLBACK MilesCompleteEventQueueProcessing(void);
void        MSS_CALLBACK MilesClearEventQueue(void);

/* Start one sound. `sound_name` is a bank-relative name and `labels` the
 * label list attached to the instance; a NULL `sound_name` starts nothing and
 * returns 0, and NULL labels start every instance carrying the sound. Returns
 * the instance ID. `bank` is accepted and the name is resolved against every
 * loaded bank, so two banks carrying one sound name are not told apart here;
 * `loop_count`, `stream` and `user_buffer_flags` are accepted and stored as
 * the event VM leaves them, and the instance this build tracks plays no audio
 * (see docs/API_STATUS.md). */
U64         MSS_CALLBACK MilesStartSoundInstance(void* bank, char const* sound_name, U32 loop_count, S32 stream, char const* labels, void* user_buffer, S32 user_buffer_len, S32 user_buffer_flags);
/* Stop, pause, or resume every live instance carrying `labels`, or every
 * instance when `labels` is NULL. `filter` is a mask of MILESEVENTSOUNDSTATUS_*
 * states; 0 matches every state. Returns the number of instances affected. */
U64         MSS_CALLBACK MilesStopSoundInstances(char const* labels, U64 filter);
U64         MSS_CALLBACK MilesPauseSoundInstances(char const* labels, U64 filter);
U64         MSS_CALLBACK MilesResumeSoundInstances(char const* labels, U64 filter);

/* Enumerate live instances. Seed `*io_next` with MSS_FIRST for the first call
 * and pass back what the previous call wrote; 0 ends the walk. `status` is a
 * mask of MILESEVENTSOUNDSTATUS_* and 0 means every status. `labels` filters,
 * `search_for_id` is accepted and ignored, and `out_info` receives the
 * MILESEVENTSOUNDINFO for the instance that was found (NULL to skip it). The
 * v8 build narrows the instance filter to 32 bits, which is its only search
 * granularity. */
#if MSS_AT_LEAST(90)
S32         MSS_CALLBACK MilesEnumerateSoundInstances(void* system, void** io_next, S32 status, char const* labels, U64 search_for_id, void* out_info);
#else
S32         MSS_CALLBACK MilesEnumerateSoundInstances(void* system, void** io_next, S32 status, char const* labels, U32 search_for_id, void* out_info);
#endif

/* Enumerate the names held as persistent presets, with the same MSS_FIRST
 * seeding as the instance walk. `*out_name` receives a string that stays valid
 * until the bank is released. */
#if MSS_AT_LEAST(90)
S32         MSS_CALLBACK MilesEnumeratePresetPersists(void* system, void** io_next, char** out_name);
#else
S32         MSS_CALLBACK MilesEnumeratePresetPersists(void** io_next, char** out_name);
#endif

#if MSS_AT_LEAST(90)
/* Accepted and ignored: this build's instances have no start offset to seek, so
 * a call reports success and the instance keeps playing from where it was. The
 * instance comes from MilesStartSoundInstance, whose U64 ID is truncated to 32
 * bits for this call. */
void        MSS_CALLBACK MilesSetSoundStartOffset(U32 instance, S32 offset, S32 is_ms);
#endif

/* Cap how many instances may carry a label at once, as a colon-separated list
 * of `label count` pairs (`"footstep 4:door 2"`); matching is
 * case-insensitive and a count of 0 evicts every instance carrying the label
 * when the next one starts. A v8 build has one global system and takes only
 * the limits string. */
#if MSS_AT_LEAST(90)
S32         MSS_CALLBACK MilesSetSoundLabelLimits(void* system, char const* sound_limits);
#else
S32         MSS_CALLBACK MilesSetSoundLabelLimits(char const* sound_limits);
#endif

/* Load a bank from `filename` and return its handle, or NULL with the reason in
 * AIL_last_error(). The bank's assets resolve under the name the file carries;
 * `name` is accepted and dropped, so passing a different one neither renames
 * the bank nor rejects the load. A v8 build takes the filename alone. */
#if MSS_AT_LEAST(90)
void*       MSS_CALLBACK MilesAddSoundBank(char const* filename, char const* name);
#else
void*       MSS_CALLBACK MilesAddSoundBank(char const* filename);
#endif
S32         MSS_CALLBACK MilesReleaseSoundBank(void* bank);
/* Resolve a named event to its compiled text, or NULL if the bank has no such
 * event. The bytes stay valid until the bank is released. */
void const* MSS_CALLBACK MilesFindEvent(void* bank, char const* event_name);
#if MSS_AT_LEAST(90)
/* Duration in milliseconds of a named event across the loaded banks, or 0 if
 * no bank carries it or its first start sound has no resolvable duration. */
S32         MSS_CALLBACK MilesGetEventLength(char const* event_name);
#endif
/* A multi-line dump of the loaded banks and their assets, in a buffer the
 * caller frees with free() (or AIL_mem_free_lock). */
char const* MSS_CALLBACK MilesTextDumpEventSystem(void);

/* A 32-bit xorshift routine the event VM would draw random choices from, and
 * the callback that would receive an event the VM could not execute. This
 * build's VM does neither, so both are accepted and the pointer dropped: a
 * caller that installs one and expects to be called back will not be. Read
 * the outcome out of the instance state MilesEnumerateSoundInstances reports
 * instead. */
void        MSS_CALLBACK MilesRegisterRand(void* rand);
void        MSS_CALLBACK MilesSetEventErrorCallback(void* callback);
/* The bank loader's function table, accepted and dropped: this build has no
 * loader callbacks to bind it to. */
void        MSS_CALLBACK MilesSetBankFunctions(void const* functions);
#if MSS_AT_LEAST(90)
/* Function table the SDK's audition loader would install; it takes an opaque
 * table and is accepted and ignored. */
void        MSS_CDECL    MilesEventSetAuditionFunctions(void const* functions);
/* The bank loader's function table, which this build has no table to hand
 * back and answers with NULL. */
void const* MSS_CALLBACK MilesGetBankFunctions(void);
/* Opt into telemetry and the lightweight timer; both take the owning context
 * or NULL and are accepted and ignored. */
void        MSS_CALLBACK MilesUseTelemetry(void* context);
void        MSS_CALLBACK MilesUseTmLite(void* context);

/* Background file reads, bracketed by MilesAsyncStartup and
 * MilesAsyncShutdown, which both report success so a game's own bracket is
 * satisfied. The service itself is not in this build: MilesAsyncFileRead and
 * MilesAsyncFileCancel return 0 (failed) for every request and
 * MilesAsyncFileStatus reports 0, so no read is ever served in the background
 * and a poll loop on it never completes. Load assets through
 * MilesAddSoundBank, or through AIL_file_read for a VFS, which is served
 * synchronously. MilesAsyncSetPaused and MilesRequeueAsyncs accept the call
 * and do nothing. */
S32         MSS_CALLBACK MilesAsyncStartup(void);
S32         MSS_CALLBACK MilesAsyncShutdown(void);
S32         MSS_CALLBACK MilesAsyncFileRead(void* request);
S32         MSS_CALLBACK MilesAsyncFileCancel(void* request);
S32         MSS_CALLBACK MilesAsyncFileStatus(void* request, U32 ms);
void        MSS_CALLBACK MilesAsyncSetPaused(S32 is_paused);
void        MSS_CALLBACK MilesRequeueAsyncs(void);
#endif

#endif

// Timer API
/* A timer runs its callback on a thread of the library's own, one per started
 * timer, at the period set by AIL_set_timer_frequency (in hertz, 0 ignored) or
 * AIL_set_timer_period (in microseconds); the frequency is the rounded form of
 * the period, so a hertz that does not divide a second lands within a
 * microsecond. The handle comes from AIL_register_timer, which answers NULL
 * with the reason in AIL_last_error when the timer cannot be created, and
 * AIL_release_timer_handle is the only call that frees it: that call joins the
 * thread, so release it stopped. AIL_stop_timer joins the thread too, which is
 * why a callback must not stop or restart the timer it is running on: that is
 * answered without a join, because joining the current thread is fatal, and the
 * handle is reaped by the next stop from another thread. */
HTIMER      MSS_CALLBACK AIL_register_timer(AILTIMERCB callback);
void        MSS_CALLBACK AIL_set_timer_frequency(HTIMER timer, U32 hertz);
void        MSS_CALLBACK AIL_set_timer_period(HTIMER timer, U32 microseconds);
void        MSS_CALLBACK AIL_start_timer(HTIMER timer);
void        MSS_CALLBACK AIL_stop_timer(HTIMER timer);
void        MSS_CALLBACK AIL_release_timer_handle(HTIMER timer);
void        MSS_CALLBACK AIL_start_all_timers(void);
void        MSS_CALLBACK AIL_stop_all_timers(void);

// Quick API
/* The one-call entry point: AIL_quick_startup opens the drivers the two flags
 * ask for, AIL_quick_load takes a path or an image, and AIL_quick_play starts
 * it. A load that fails answers NULL with the reason in AIL_last_error.
 * AIL_quick_unload frees the handle; AIL_quick_status reports the QSTAT_*
 * constants. Every call takes NULL as a no-op. */
#if MSS_BEFORE(71)
void        MSS_CALLBACK AIL_quick_startup(S32 use_digital, S32 use_MIDI, U32 output_rate, S32 output_bits, S32 output_channels);
void        MSS_CALLBACK AIL_quick_shutdown(void);
HSAMPLE     MSS_CALLBACK AIL_quick_load(char const* filename);
#if MSS_AT_LEAST(50)
HSAMPLE     MSS_CALLBACK AIL_quick_load_mem(void const* buffer, U32 size);
#endif
HSAMPLE     MSS_CALLBACK AIL_quick_copy(HSAMPLE S);
void        MSS_CALLBACK AIL_quick_unload(HSAMPLE S);
S32         MSS_CALLBACK AIL_quick_play(HSAMPLE S, S32 loop_count);
S32         MSS_CALLBACK AIL_quick_status(HSAMPLE S);
/* The Quick API's stop entry point is AIL_quick_halt, not AIL_quick_stop: it
 * stops the sound, marks it done, and leaves the handle allocated, so
 * AIL_quick_play can be called on it again. (AIL_quick_stop is a separate
 * pre-4.0 name this build no longer exports.) */
void        MSS_CALLBACK AIL_quick_halt(HSAMPLE S);
/* Two 0-127 levels, and both are needed: the result is volume * extravol / 127,
 * so a caller that only wants one control passes 127 for the other. Passing
 * 127 for both is the unscaled level, and passing 0 for either is silence. */
void        MSS_CALLBACK AIL_quick_set_volume(HSAMPLE S, S32 volume, S32 extravol);
/* rate is the playback rate in the same units AIL_sample_playback_rate reports
 * (see Sample Management above): the loaded file's own rate plays at its own
 * pitch, and a rate of 0 or less leaves the current rate alone. */
void        MSS_CALLBACK AIL_quick_set_speed(HSAMPLE S, S32 rate);
#if MSS_AT_LEAST(50)
S32         MSS_CALLBACK AIL_quick_ms_length(HSAMPLE S);
S32         MSS_CALLBACK AIL_quick_ms_position(HSAMPLE S);
void        MSS_CALLBACK AIL_quick_set_ms_position(HSAMPLE S, S32 ms);
#endif
#endif

// Redbook (CD) API
#if MSS_BEFORE(71)
HREDBOOK    MSS_CALLBACK AIL_redbook_open(U32 drive);
void        MSS_CALLBACK AIL_redbook_close(HREDBOOK hb);
U32         MSS_CALLBACK AIL_redbook_play(HREDBOOK hb, U32 start_ms, U32 end_ms);
U32         MSS_CALLBACK AIL_redbook_stop(HREDBOOK hb);
U32         MSS_CALLBACK AIL_redbook_pause(HREDBOOK hb);
U32         MSS_CALLBACK AIL_redbook_resume(HREDBOOK hb);
U32         MSS_CALLBACK AIL_redbook_status(HREDBOOK hb);
U32         MSS_CALLBACK AIL_redbook_tracks(HREDBOOK hb);
#endif

// ASI API
/* No AIL_open_ASI_provider / AIL_close_ASI_provider / AIL_ASI_provider_attribute:
 * those names are in no Miles export table, so the DLL does not provide them.
 * Load external .asi codecs through RIB_load_application_providers instead. */

// Compression API
#if MSS_AT_LEAST(50)
#if MSS_BEFORE(71)
S32         MSS_CALLBACK AIL_compress_ASI(AILSOUNDINFO const* info, char const* filename_ext, void** outdata, U32* outsize, AILLENGTHYCB callback);
#endif
S32         MSS_CALLBACK AIL_decompress_ASI(void const* indata, U32 insize, char const* filename_ext, void** wav, U32* wavsize, AILLENGTHYCB callback);
#endif

// Memory
/* The allocator the API hands out its own buffers through, for the calls that
 * return one the caller has to release: the decompressed image from
 * AIL_decompress_ASI and the dump from MilesTextDumpEventSystem. It answers
 * NULL when the allocation fails, and AIL_mem_free_lock is the matching free.
 * The memory is the C library's, so free() releases it just as well, and the
 * two must not be mixed on one pointer. */
#if MSS_AT_LEAST(30)
void*      MSS_CALLBACK AIL_mem_alloc_lock(U32 size);
void       MSS_CALLBACK AIL_mem_free_lock(void* ptr);
#endif

// File I/O
/* AIL_file_* reads and classifies files through the application's own VFS when
 * AIL_set_file_callbacks has installed one, and from disk otherwise. Every
 * failure sets the string AIL_file_error returns, which is the only
 * programmatic signal these calls give: they report absence with 0/null.
 * The buffer is stable until the next AIL_file_* call. */
char*      MSS_CALLBACK AIL_file_error(void);
void*      MSS_CALLBACK AIL_file_read(char const* filename, void* dest);
U32        MSS_CALLBACK AIL_file_size(char const* filename);
S32        MSS_CALLBACK AIL_file_write(char const* filename, void const* data, U32 len);
#if MSS_AT_LEAST(50)
/* Returns one of the AILFILETYPE_* codes above, so the result can be named
 * rather than compared against a bare number. */
S32        MSS_CALLBACK AIL_file_type(void const* data, U32 size);
#endif
#if MSS_AT_LEAST(70)
/* AIL_file_type with the filename's extension consulted first, for the
 * Voxware/Speex voice suffixes that carry no distinguishing magic. Same codes,
 * and AIL_file_type_named is the one that can return the S8/S16/S32_VOICE
 * spellings. */
S32        MSS_CALLBACK AIL_file_type_named(void const* data, char const* filename, U32 size);
#endif

#if MSS_AT_LEAST(61)
/* Routes every later file access through the game's own VFS. The four
 * arguments are the AIL_FILE_* callbacks above, or 0 for all four to go back
 * to reading from disk; an open with a missing close or read is a partial set,
 * and every read then fails with the file error "Read failed" rather than
 * falling back per call. The
 * order is (open, close, seek, read), which is the SDK's, not the order the
 * typedefs above are declared in. The parameters carry the callback types so
 * a caller passes a function where a function is expected: ISO C forbids
 * converting a function pointer to `void *`, so the `void *` spelling this
 * replaces did not compile under -Wpedantic.
 * AIL_set_file_async_callbacks takes the same four plus a completion callback
 * the DLL ignores: the async path is served synchronously, so a callback
 * posted from a worker thread would never be the caller's own. */
void       MSS_CALLBACK AIL_set_file_callbacks(AIL_FILE_OPEN open_fn, AIL_FILE_CLOSE close_fn, AIL_FILE_SEEK seek_fn, AIL_FILE_READ read_fn);
#if MSS_BEFORE(81)
void       MSS_CALLBACK AIL_set_file_async_callbacks(AIL_FILE_OPEN open_fn, AIL_FILE_CLOSE close_fn, AIL_FILE_SEEK seek_fn, AIL_FILE_READ read_fn, AIL_FILE_ASYNC_CB callback_fn);
#endif
#endif

#ifdef __cplusplus
}
#endif

#endif // OPENMILES_MSS_H
