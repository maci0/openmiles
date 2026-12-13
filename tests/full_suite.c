#include "../deps/windows_stub.h"
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include "test_utils.h"

#define SMP_PLAYING 4
#define SEQ_PLAYING 4

/* PASSED goes to stdout with the report; FAILED goes to stderr, as in the
 * sibling harnesses, so a piped run's stdout stays the passing report. */
#define TEST_ASSERT(cond, msg) \
    if (!(cond)) { \
        fprintf(stderr, "FAILED: %s\n", msg); \
        return 1; \
    } else { \
        printf("PASSED: %s\n", msg); \
    }

static void __stdcall timer_cb(unsigned int user) {
    if (user) {
        *((volatile int*)(uintptr_t)user) = 1; /* NOLINT: user stores a truncated pointer via AIL_set_timer_user_data */
    }
}

typedef void (__stdcall *t_AIL_set_timer_user_data)(void*, unsigned int);
typedef unsigned int (__stdcall *t_AIL_set_timer_user)(void*, unsigned int);

int play_test_main(int argc, char** argv) {
    static const char* const SYNOPSIS = "[<wav> [<mid> [<sf2>]]]";
    static const char* const NOTES =
        "Drives the whole API surface in six sections. The three media\n"
        "arguments are positional and all optional: each defaults to the\n"
        "fixture under test_media/ next to the executable, which the build\n"
        "installs only when that directory is present in the tree.\n"
        "A section whose entry points this build does not export reports\n"
        "SKIPPED and the run continues.";

    char* pos[3] = {NULL, NULL, NULL};
    int code = 0;
    if (test_parse_args(argc, argv, pos, 3, SYNOPSIS, NOTES, &code) < 0) {
        return code;
    }
    /* All positionals are optional, so the count is unused; a fourth argument
     * was rejected above. */

    printf("--- OpenMiles Full API Suite ---\n");

    /* '/' is accepted by Win32 file APIs and by POSIX alike, so one spelling
     * serves both instead of branching on _WIN32 for the separator. */
    const char* wav_file = pos[0] ? pos[0] : "test_media/test.wav";
    const char* mid_file = pos[1] ? pos[1] : "test_media/test.mid";
    const char* sf2_file = pos[2] ? pos[2] : "test_media/test.sf2";

    HMODULE mss = LoadLibrary("mss32.dll");
    if (!mss) {
        fprintf(stderr, "Failed to load mss32.dll (Error %d)\n", (int)GetLastError());
        return 1;
    }

    t_AIL_startup p_AIL_startup;
    t_AIL_shutdown p_AIL_shutdown;
    t_AIL_set_redist_directory p_AIL_set_redist_directory;
    t_AIL_last_error p_AIL_last_error;
    t_AIL_get_preference p_AIL_get_preference;
    t_AIL_set_preference p_AIL_set_preference;
    t_AIL_open_digital_driver p_AIL_open_digital_driver;
    t_AIL_close_digital_driver p_AIL_close_digital_driver;
    t_AIL_set_digital_master_volume p_AIL_set_digital_master_volume;
    t_AIL_allocate_sample_handle p_AIL_allocate_sample_handle;
    t_AIL_release_sample_handle p_AIL_release_sample_handle;
    t_AIL_init_sample p_AIL_init_sample;
    t_AIL_set_sample_file p_AIL_set_sample_file;
    t_AIL_start_sample p_AIL_start_sample;
    t_AIL_stop_sample p_AIL_stop_sample;
    t_AIL_set_sample_volume p_AIL_set_sample_volume;
    t_AIL_sample_status p_AIL_sample_status;
    t_AIL_open_XMIDI_driver p_AIL_open_XMIDI_driver;
    t_AIL_close_XMIDI_driver p_AIL_close_XMIDI_driver;
    t_AIL_allocate_sequence_handle p_AIL_allocate_sequence_handle;
    t_AIL_release_sequence_handle p_AIL_release_sequence_handle;
    t_AIL_init_sequence p_AIL_init_sequence;
    t_AIL_start_sequence p_AIL_start_sequence;
    t_AIL_sequence_status p_AIL_sequence_status;
    t_AIL_release_timer_handle p_AIL_release_timer_handle;
    t_AIL_DLS_load_file p_AIL_DLS_load_file;
    t_AIL_allocate_3D_sample_handle p_AIL_allocate_3D_sample_handle;
    t_AIL_release_3D_sample_handle p_AIL_release_3D_sample_handle;
    t_AIL_set_3D_position p_AIL_set_3D_position;
    t_AIL_set_listener_3D_position p_AIL_set_listener_3D_position;
    t_AIL_register_timer p_AIL_register_timer;
    t_AIL_set_timer_frequency p_AIL_set_timer_frequency;
    t_AIL_set_timer_user_data p_AIL_set_timer_user_data;
    t_AIL_set_timer_user p_AIL_set_timer_user;
    t_AIL_start_timer p_AIL_start_timer;
    t_AIL_stop_timer p_AIL_stop_timer;
    t_AIL_quick_startup p_AIL_quick_startup;
    t_AIL_quick_shutdown p_AIL_quick_shutdown;
    t_AIL_quick_load p_AIL_quick_load;
    t_AIL_quick_unload p_AIL_quick_unload;

    LOAD_FUNC_EX(AIL_startup, 0);
    LOAD_FUNC_EX(AIL_shutdown, 0);
    LOAD_FUNC_EX(AIL_set_redist_directory, 4);
    LOAD_FUNC_EX(AIL_last_error, 0);
    LOAD_FUNC_EX(AIL_get_preference, 4);
    LOAD_FUNC_EX(AIL_set_preference, 8);
    LOAD_FUNC_EX(AIL_open_digital_driver, 16);
    LOAD_FUNC_EX(AIL_close_digital_driver, 4);
    LOAD_FUNC_OPT(AIL_set_digital_master_volume, 8);
    LOAD_FUNC_EX(AIL_allocate_sample_handle, 4);
    LOAD_FUNC_EX(AIL_release_sample_handle, 4);
    /* The v8+ table keeps the export name; AIL_init_sample_v8 is the internal
     * Zig symbol behind the @8 entry, never a PE export. */
    LOAD_FUNC_EX(AIL_init_sample, 8);
    LOAD_FUNC_EX(AIL_set_sample_file, 12);
    LOAD_FUNC_EX(AIL_start_sample, 4);
    LOAD_FUNC_EX(AIL_stop_sample, 4);
    LOAD_FUNC_OPT(AIL_set_sample_volume, 8);
    LOAD_FUNC_EX(AIL_sample_status, 4);
    /* The sequence surface is v6.1-v7.0 via the XMIDI-spelled driver pair
     * (AIL_open_midi_driver / AIL_close_midi_driver are in no Miles export
     * table); section 4 runs only where it exists. */
    LOAD_FUNC_OPT(AIL_open_XMIDI_driver, 4);
    LOAD_FUNC_OPT(AIL_close_XMIDI_driver, 4);
    LOAD_FUNC_OPT(AIL_allocate_sequence_handle, 4);
    LOAD_FUNC_OPT(AIL_release_sequence_handle, 4);
    LOAD_FUNC_OPT(AIL_init_sequence, 12);
    LOAD_FUNC_OPT(AIL_start_sequence, 4);
    LOAD_FUNC_OPT(AIL_sequence_status, 4);
    LOAD_FUNC_OPT(AIL_DLS_load_file, 12);
    /* The 3D sample handle surface stops at 6.6 and the quick API at 7.0;
     * sections 3 and 6 run only where they exist. */
    LOAD_FUNC_OPT(AIL_allocate_3D_sample_handle, 4);
    LOAD_FUNC_OPT(AIL_release_3D_sample_handle, 4);
    LOAD_FUNC_OPT(AIL_set_3D_position, 16);
    LOAD_FUNC_EX(AIL_set_listener_3D_position, 16);
    LOAD_FUNC_EX(AIL_register_timer, 4);
    LOAD_FUNC_EX(AIL_set_timer_frequency, 8);
    /* AIL_set_timer_user is the exported spelling; AIL_set_timer_user_data is
     * in no Miles export table. The callback's user word is set through the
     * first where it exists, else the second. */
    LOAD_FUNC_OPT(AIL_set_timer_user_data, 8);
    LOAD_FUNC_EX(AIL_set_timer_user, 8);
    LOAD_FUNC_EX(AIL_start_timer, 4);
    LOAD_FUNC_EX(AIL_stop_timer, 4);
    LOAD_FUNC_EX(AIL_release_timer_handle, 4);
    LOAD_FUNC_OPT(AIL_quick_startup, 20);
    LOAD_FUNC_OPT(AIL_quick_shutdown, 0);
    LOAD_FUNC_OPT(AIL_quick_load, 4);
    LOAD_FUNC_OPT(AIL_quick_unload, 4);

    printf("1. Core System Test\n");
    TEST_ASSERT(p_AIL_startup() != 0, "Startup");
    p_AIL_set_preference(1, 123);
    TEST_ASSERT(p_AIL_get_preference(1) == 123, "Preference set/get");

    printf("2. Digital Audio Test\n");
    void* dig = p_AIL_open_digital_driver(44100, 16, 2, 0);
    TEST_ASSERT(dig != NULL, "Open Digital Driver");
    if (p_AIL_set_digital_master_volume) p_AIL_set_digital_master_volume(dig, 100);

    void* S = p_AIL_allocate_sample_handle(dig);
    TEST_ASSERT(S != NULL, "Allocate Sample Handle");
    
    FILE* fwav = fopen(wav_file, "rb");
    TEST_ASSERT(fwav != NULL, "WAV file found");
    fseek(fwav, 0, SEEK_END);
    long sz = ftell(fwav);
    fseek(fwav, 0, SEEK_SET);
    void* wdata = malloc(sz > 0 ? (size_t)sz : 1);
    TEST_ASSERT(wdata != NULL, "WAV buffer allocated");
    TEST_ASSERT(sz > 0 && fread(wdata, 1, (size_t)sz, fwav) == (size_t)sz, "WAV file read in full");
    fclose(fwav);
    TEST_ASSERT(p_AIL_init_sample(S, 0) == 1, "Init Sample");
    TEST_ASSERT(p_AIL_set_sample_file(S, wdata, (int)sz) == 1, "Set Sample File");
    p_AIL_start_sample(S);
    TEST_ASSERT(p_AIL_sample_status(S) == SMP_PLAYING, "Sample playing status");
    p_AIL_stop_sample(S);
    free(wdata);
    p_AIL_release_sample_handle(S);

    printf("3. 3D Audio Test\n");
    if (!p_AIL_allocate_3D_sample_handle || !p_AIL_release_3D_sample_handle ||
        !p_AIL_set_3D_position) {
        printf("SKIPPED: this build exports no 3D sample handle surface; test a -Dmss-version=50 to 66 build\n");
    } else {
        void* S3D = p_AIL_allocate_3D_sample_handle(dig);
        TEST_ASSERT(S3D != NULL, "Allocate 3D Sample Handle");
        p_AIL_set_3D_position(S3D, 10.0f, 0.0f, 5.0f);
        p_AIL_set_listener_3D_position(dig, 0.0f, 0.0f, 0.0f);
        p_AIL_release_3D_sample_handle(S3D);
    }

    printf("4. MIDI Test\n");
    void* midi = p_AIL_open_XMIDI_driver ? p_AIL_open_XMIDI_driver(0) : NULL;
    if (!midi || !p_AIL_allocate_sequence_handle || !p_AIL_init_sequence ||
        !p_AIL_start_sequence || !p_AIL_sequence_status ||
        !p_AIL_release_sequence_handle ||
        !p_AIL_DLS_load_file || !p_AIL_close_XMIDI_driver) {
        printf("SKIPPED: this build exports no sequence surface; test a -Dmss-version=61 or 70 build\n");
    } else {
        TEST_ASSERT(midi != NULL, "Open MIDI Driver");
        TEST_ASSERT(p_AIL_DLS_load_file(midi, sf2_file, 0) != 0, "Load SoundFont");
        FILE* fm = fopen(mid_file, "rb");
        TEST_ASSERT(fm != NULL, "MIDI file found");
        fseek(fm, 0, SEEK_END);
        long msz = ftell(fm);
        fseek(fm, 0, SEEK_SET);
        void* mdata = malloc(msz > 0 ? (size_t)msz : 1);
        TEST_ASSERT(mdata != NULL, "MIDI buffer allocated");
        TEST_ASSERT(msz > 0 && fread(mdata, 1, (size_t)msz, fm) == (size_t)msz, "MIDI file read in full");
        fclose(fm);
        void* seq = p_AIL_allocate_sequence_handle(midi);
        TEST_ASSERT(seq != NULL, "Allocate Sequence Handle");
        TEST_ASSERT(p_AIL_init_sequence(seq, mdata, (int)msz) == 1, "Init Sequence");
        p_AIL_start_sequence(seq);
        /* A start that never plays reports SEQ_DONE forever; assert the
         * playing status, or a silent sequence passes (section 2 does
         * this for samples). Poll briefly, as section 5 polls its timer:
         * a service cycle may precede the status landing. */
        {
            unsigned int seq_status = p_AIL_sequence_status(seq);
            int seq_waited = 0;
            while (seq_status != SEQ_PLAYING && seq_waited < 500) {
                Sleep(10);
                seq_waited++;
                seq_status = p_AIL_sequence_status(seq);
            }
            TEST_ASSERT(seq_status == SEQ_PLAYING, "Sequence playing status");
        }
        p_AIL_release_sequence_handle(seq);
        free(mdata);
        p_AIL_close_XMIDI_driver(midi);
    }

    printf("5. Timer Test\n");
    volatile int timer_called = 0;
    void* T = p_AIL_register_timer(timer_cb);
    TEST_ASSERT(T != NULL, "Register Timer");
    /* set_timer_user returns the previous word (0 on a fresh timer); nonzero
     * means it was already set, i.e. failed to store below. */
    TEST_ASSERT(p_AIL_set_timer_user(T, (unsigned int)(uintptr_t)&timer_called) == 0, "Set Timer User");
    p_AIL_set_timer_frequency(T, 100);
    p_AIL_start_timer(T);
    int timeout = 500; // 5 seconds max
    while (timer_called == 0 && timeout > 0) { Sleep(10); timeout--; }
    TEST_ASSERT(timer_called == 1, "Timer callback execution");
    p_AIL_release_timer_handle(T);

    printf("6. Quick API Test\n");
    if (!p_AIL_quick_startup || !p_AIL_quick_shutdown) {
        printf("SKIPPED: this build exports no quick API; test a -Dmss-version=30 to 70 build\n");
    } else {
        p_AIL_quick_startup(1, 0, 44100, 16, 2);
        TEST_ASSERT(p_AIL_get_preference(1) == 123, "Preference survives Quick API cycle");
        /* quick_startup is void and swallows a failed driver open, so the
         * preference check alone passes with no driver at all. A quick
         * load needs the driver quick_startup opened: if it returns NULL
         * the startup did not happen, whatever the preference says. */
        if (p_AIL_quick_load && p_AIL_quick_unload) {
            void* quick = p_AIL_quick_load(wav_file);
            TEST_ASSERT(quick != NULL, "Quick startup opened a digital driver (quick load)");
            p_AIL_quick_unload(quick);
        }
        p_AIL_quick_shutdown();
    }

    p_AIL_close_digital_driver(dig);
    p_AIL_shutdown();
    FreeLibrary(mss);
    
    printf("\n--- ALL TESTS COMPLETED ---\n");
    return 0;
}
