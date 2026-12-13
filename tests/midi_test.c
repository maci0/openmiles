#include "../deps/windows_stub.h"
#include <stdio.h>
#include <stdlib.h>
#include "test_utils.h"

int play_test_main(int argc, char** argv) {
    static const char* const SYNOPSIS = "<midi_file.mid> <soundfont.sf2>";
    static const char* const NOTES =
        "Loads the SoundFont into the MIDI driver and runs the MIDI file\n"
        "through the sequence API. The sequence surface is v6.1-v7.0 only, so\n"
        "a build outside that range reports SKIPPED and exits 0 rather than\n"
        "failing. The harness loads mss32.dll from the directory it is in, so\n"
        "run it from zig-out/bin next to the DLL.";

    char* pos[2];
    int code = 0;
    int n = test_parse_args(argc, argv, pos, 2, SYNOPSIS, NOTES, &code);
    if (n < 0) {
        return code;
    }
    if (n < 2) {
        fprintf(stderr, "error: <midi_file.mid> and <soundfont.sf2> are both required\n");
        test_usage(stderr, argv[0], SYNOPSIS, NOTES);
        return 2;
    }

    printf("OpenMiles MIDI Dynamic Test\n");

    HMODULE mss = LoadLibrary("mss32.dll");
    if (!mss) {
        fprintf(stderr, "Failed to load mss32.dll (Error %d)\n", (int)GetLastError());
        return 1;
    }

    t_AIL_startup p_AIL_startup;
    t_AIL_shutdown p_AIL_shutdown;
    t_AIL_last_error p_AIL_last_error;
    t_AIL_open_digital_driver p_AIL_open_digital_driver;
    t_AIL_close_digital_driver p_AIL_close_digital_driver;
    t_AIL_open_XMIDI_driver p_AIL_open_XMIDI_driver;
    t_AIL_close_XMIDI_driver p_AIL_close_XMIDI_driver;
    t_AIL_allocate_sequence_handle p_AIL_allocate_sequence_handle;
    t_AIL_release_sequence_handle p_AIL_release_sequence_handle;
    t_AIL_init_sequence p_AIL_init_sequence;
    t_AIL_start_sequence p_AIL_start_sequence;
    t_AIL_stop_sequence p_AIL_stop_sequence;
    t_AIL_sequence_status p_AIL_sequence_status;
    t_AIL_DLS_load_file p_AIL_DLS_load_file;

    LOAD_FUNC_EX(AIL_startup, 0);
    LOAD_FUNC_EX(AIL_shutdown, 0);
    LOAD_FUNC_EX(AIL_last_error, 0);
    LOAD_FUNC_EX(AIL_open_digital_driver, 16);
    LOAD_FUNC_EX(AIL_close_digital_driver, 4);
    /* This test's sequence surface is v6.1-v7.0; 8.0 and 9.0 export none of
     * it (AIL_open_midi_driver / AIL_close_midi_driver are in no Miles export
     * table; the XMIDI-spelled pair is exported, only to 7.0). A later build
     * skips, not fails. */
    LOAD_FUNC_OPT(AIL_open_XMIDI_driver, 4);
    LOAD_FUNC_OPT(AIL_close_XMIDI_driver, 4);
    LOAD_FUNC_OPT(AIL_allocate_sequence_handle, 4);
    LOAD_FUNC_OPT(AIL_release_sequence_handle, 4);
    LOAD_FUNC_OPT(AIL_init_sequence, 12);
    LOAD_FUNC_OPT(AIL_start_sequence, 4);
    LOAD_FUNC_OPT(AIL_stop_sequence, 4);
    LOAD_FUNC_OPT(AIL_sequence_status, 4);
    LOAD_FUNC_OPT(AIL_DLS_load_file, 12);

    if (!p_AIL_open_XMIDI_driver || !p_AIL_allocate_sequence_handle ||
        !p_AIL_init_sequence || !p_AIL_start_sequence || !p_AIL_stop_sequence ||
        !p_AIL_sequence_status ||
        !p_AIL_release_sequence_handle || !p_AIL_DLS_load_file ||
        !p_AIL_close_XMIDI_driver) {
        printf("SKIPPED: this build exports no sequence surface; test a -Dmss-version=61 or 70 build\n");
        FreeLibrary(mss);
        return 0;
    }

    if (p_AIL_startup() == 0) {
        fprintf(stderr, "Failed to start up: %s\n", p_AIL_last_error());
        FreeLibrary(mss);
        return 1;
    }

    void* dig = p_AIL_open_digital_driver(44100, 16, 2, 0);
    if (!dig) {
        fprintf(stderr, "Failed to open digital driver.\n");
        p_AIL_shutdown();
        FreeLibrary(mss);
        return 1;
    }
    void* midi = p_AIL_open_XMIDI_driver(0);
    if (!midi) {
        fprintf(stderr, "Failed to open MIDI driver.\n");
        p_AIL_close_digital_driver(dig);
        p_AIL_shutdown();
        FreeLibrary(mss);
        return 1;
    }

    printf("Loading SoundFont: %s\n", pos[1]);
    if (!p_AIL_DLS_load_file(midi, pos[1], 0)) {
        fprintf(stderr, "Failed to open SoundFont: %s\n", pos[1]);
        p_AIL_close_XMIDI_driver(midi);
        p_AIL_close_digital_driver(dig);
        p_AIL_shutdown();
        FreeLibrary(mss);
        return 1;
    }

    FILE* f = fopen(pos[0], "rb");
    if (!f) {
        fprintf(stderr, "Failed to open MIDI file: %s\n", pos[0]);
        p_AIL_close_XMIDI_driver(midi);
        p_AIL_close_digital_driver(dig);
        p_AIL_shutdown();
        FreeLibrary(mss);
        return 1;
    }
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    void* data = malloc(size > 0 ? (size_t)size : 1);
    if (!data || size <= 0 || fread(data, 1, (size_t)size, f) != (size_t)size) {
        fprintf(stderr, "Failed to read MIDI file in full: %s\n", pos[0]);
        free(data);
        fclose(f);
        p_AIL_close_XMIDI_driver(midi);
        p_AIL_close_digital_driver(dig);
        p_AIL_shutdown();
        FreeLibrary(mss);
        return 1;
    }
    fclose(f);

    void* seq = p_AIL_allocate_sequence_handle(midi);
    if (!seq) {
        fprintf(stderr, "FAILED: Allocate Sequence Handle returned NULL\n");
        free(data);
        p_AIL_close_XMIDI_driver(midi);
        p_AIL_close_digital_driver(dig);
        p_AIL_shutdown();
        FreeLibrary(mss);
        return 1;
    }
    if (p_AIL_init_sequence(seq, data, (int)size) != 1) {
        fprintf(stderr, "FAILED: Init Sequence rejected the file (is it MIDI?)\n");
        p_AIL_release_sequence_handle(seq);
        free(data);
        p_AIL_close_XMIDI_driver(midi);
        p_AIL_close_digital_driver(dig);
        p_AIL_shutdown();
        FreeLibrary(mss);
        return 1;
    }
    printf("Sequence initialized.\n");

    printf("Starting MIDI playback...\n");
    p_AIL_start_sequence(seq);
    /* A start that never sets is_playing (ma_sound_start or sound init
     * refused) reports SEQ_DONE forever and silences the sequence; the
     * harness must catch that, as play_test's stream poll does. SEQ_PLAYING
     * is set synchronously on a successful start, so one read suffices;
     * the poll only absorbs a service-cycle delay before it lands. */
    {
        unsigned int status = p_AIL_sequence_status(seq);
        int waited = 0;
        while (status != 4 && waited < 500) {
            Sleep(10);
            waited++;
            status = p_AIL_sequence_status(seq);
        }
        if (status != 4) {
            fprintf(stderr, "FAILED: sequence never reported playing after start (status %u)\n", status);
            p_AIL_stop_sequence(seq);
            p_AIL_release_sequence_handle(seq);
            free(data);
            p_AIL_close_XMIDI_driver(midi);
            p_AIL_close_digital_driver(dig);
            p_AIL_shutdown();
            FreeLibrary(mss);
            return 1;
        }
        printf("Sequence playing.\n");
    }

    p_AIL_stop_sequence(seq);
    p_AIL_release_sequence_handle(seq);
    p_AIL_close_XMIDI_driver(midi);
    p_AIL_close_digital_driver(dig);
    p_AIL_shutdown();
    FreeLibrary(mss);
    
    free(data);
    printf("Test finished.\n");

    return 0;
}
