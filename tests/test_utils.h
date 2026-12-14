#ifndef TEST_UTILS_H
#define TEST_UTILS_H

#include "../deps/windows_stub.h"
#include <stdio.h>
#include <string.h>

#ifdef _WIN32
/* MSVC stdcall decoration: leading underscore plus @<argbytes>, e.g.
 * _AIL_startup@0, matching the real mss32.dll export names. */
#define MSS_DECORATE(name, bytes) "_" #name "@" #bytes
#else
#define MSS_DECORATE(name, bytes) #name
#endif

/* Every harness reports the project version, as the scripts/ gates do.
 * build.zig.zon holds it once; build.zig passes -DTEST_VERSION=... to the C
 * compiles (see cFlagsFor's callers). This fallback is only for compiles
 * outside build.zig; `make check-release-version` checks the release version
 * against the copy build.zig injects. */
#ifndef TEST_VERSION
#define TEST_VERSION "0.14.37"
#endif

/* The four C harnesses share one CLI: a lone -h/--help prints usage on stdout,
 * exit 0; --version prints "<prog> <version>" on stdout, exit 0; a mistyped
 * flag or surplus positional prints usage on stderr, exit 2. --help beside
 * other tokens is a bad invocation, not help. Results go to stdout,
 * run-stopping diagnostics to stderr, so a piped report never interleaves
 * with the reason a run could not finish.
 *
 * `notes` may be NULL for a harness with nothing past its synopsis. */
static void test_usage(FILE* out, const char* prog, const char* synopsis,
                       const char* notes) {
    /* An empty synopsis drops the separator too: no trailing space. */
    if (*synopsis) {
        fprintf(out, "Usage: %s %s\n", prog, synopsis);
    } else {
        fprintf(out, "Usage: %s\n", prog);
    }
    if (notes && *notes) fprintf(out, "\n%s\n", notes);
    fprintf(out, "\nOptions:\n  -h, --help  show this help\n  --version   show this "
                 "harness's version\n");
    fprintf(out,
            "\nExit status: 0 the run completed, 1 a check failed, 2 bad invocation.\n");
}

/* Splits the command line into at most `cap` positionals, in order. Returns
 * their count, or -1 when the harness must stop: the reason is already
 * reported and *exit_code holds 0 for help, 2 for a bad invocation.
 *
 * A lone "-" is a positional, not a flag. "--" ends option parsing: later
 * tokens are positionals even when they start with '-' (a file named "--help"
 * still reaches the harness). */
static int test_parse_args(int argc, char** argv, char** pos, int cap,
                           const char* synopsis, const char* notes,
                           int* exit_code) {
    /* -h/--help and --version answer only as the sole argument: beside any
     * other token they are a bad invocation (stderr, exit 2), never help or
     * a version. A bad flag earlier on the line therefore beats a later
     * --help, as argparse does. */
    if (argc == 2 &&
        (strcmp(argv[1], "-h") == 0 || strcmp(argv[1], "--help") == 0)) {
        test_usage(stdout, argv[0], synopsis, notes);
        *exit_code = 0;
        return -1;
    }
    if (argc == 2 && strcmp(argv[1], "--version") == 0) {
        fprintf(stdout, "%s %s\n", argv[0], TEST_VERSION);
        *exit_code = 0;
        return -1;
    }
    int count = 0;
    int seen_dashdash = 0;
    for (int i = 1; i < argc; i++) {
        char* arg = argv[i];
        if (!seen_dashdash && strcmp(arg, "--") == 0) {
            seen_dashdash = 1;
            continue;
        }
        if (seen_dashdash || arg[0] != '-' || arg[1] == '\0') {
            if (count == cap) {
                fprintf(stderr, "error: unexpected argument: %s\n", arg);
                test_usage(stderr, argv[0], synopsis, notes);
                *exit_code = 2;
                return -1;
            }
            pos[count++] = arg;
            continue;
        }
        if (strcmp(arg, "--version") == 0) {
            fprintf(stderr, "error: --version takes no other arguments\n");
        } else if (strcmp(arg, "-h") == 0 || strcmp(arg, "--help") == 0) {
            fprintf(stderr, "error: --help takes no other arguments\n");
        } else {
            fprintf(stderr, "error: unknown option: %s\n", arg);
        }
        test_usage(stderr, argv[0], synopsis, notes);
        *exit_code = 2;
        return -1;
    }
    return count;
}

#define LOAD_FUNC_EX(name, bytes) \
    p_##name = (t_##name)GetProcAddress(mss, #name); \
    if (!p_##name) p_##name = (t_##name)GetProcAddress(mss, MSS_DECORATE(name, bytes)); \
    if (!p_##name) { \
        fprintf(stderr, "Failed to load function: %s\n", #name); \
        return 1; \
    }

/* A name this build may not export: the sequence and XMIDI driver entry
 * points are v6.1-v7.0 only, and AIL_ASI_provider_attribute and
 * AIL_set_timer_user_data are in no Miles export table, so the DLL never
 * provides them (never_export in src/main.zig; noted in src/mss.h). Requiring
 * one would fail the run over a function the build never claimed, so the
 * caller skips or narrows what needs it. */
#define LOAD_FUNC_OPT(name, bytes) \
    p_##name = (t_##name)GetProcAddress(mss, #name); \
    if (!p_##name) p_##name = (t_##name)GetProcAddress(mss, MSS_DECORATE(name, bytes)); \
    if (!p_##name) fprintf(stderr, "Not exported by this build, skipping what needs it: %s\n", #name);

/* Mirrors src/mss.h, what consumers compile against; a divergence hides a
 * header defect from the harness meant to exercise it. */
typedef int (__stdcall *t_AIL_startup)(void);
typedef void (__stdcall *t_AIL_shutdown)(void);
typedef void (__stdcall *t_AIL_set_redist_directory)(const char*);
typedef char* (__stdcall *t_AIL_last_error)(void);
typedef int (__stdcall *t_AIL_get_preference)(unsigned int);
typedef int (__stdcall *t_AIL_set_preference)(unsigned int, int);

typedef void* (__stdcall *t_AIL_open_digital_driver)(unsigned int, int, int, unsigned int);
typedef void (__stdcall *t_AIL_close_digital_driver)(void*);
typedef void (__stdcall *t_AIL_set_digital_master_volume)(void*, int);

typedef void* (__stdcall *t_AIL_allocate_sample_handle)(void*);
typedef void (__stdcall *t_AIL_release_sample_handle)(void*);
/* v8+ export: the entry is _AIL_init_sample@8, emitted from the internal
 * symbol AIL_init_sample_v8, S32 AIL_init_sample(HSAMPLE, S32 format) */
typedef int (__stdcall *t_AIL_init_sample)(void*, int);
typedef int (__stdcall *t_AIL_set_sample_file)(void*, const void*, int);
typedef void (__stdcall *t_AIL_start_sample)(void*);
typedef void (__stdcall *t_AIL_stop_sample)(void*);
typedef void (__stdcall *t_AIL_set_sample_volume)(void*, int);
typedef void (__stdcall *t_AIL_set_sample_pan)(void*, int);
typedef void (__stdcall *t_AIL_set_sample_loop_count)(void*, int);
typedef unsigned int (__stdcall *t_AIL_sample_status)(void*);

typedef void* (__stdcall *t_AIL_open_stream)(void*, const char*, int);
typedef void (__stdcall *t_AIL_close_stream)(void*);
typedef void (__stdcall *t_AIL_start_stream)(void*);
typedef int (__stdcall *t_AIL_stream_status)(void*);
typedef void (__stdcall *t_AIL_pause_stream)(void*, int);

typedef void* (__stdcall *t_AIL_open_XMIDI_driver)(unsigned int);
typedef void (__stdcall *t_AIL_close_XMIDI_driver)(void*);
typedef void* (__stdcall *t_AIL_allocate_sequence_handle)(void*);
typedef void (__stdcall *t_AIL_release_sequence_handle)(void*);
/* Returns 1 on success, 0 on a null handle or unusable MIDI data
 * (src/api/midi.zig AIL_init_sequence); a void return would let callers
 * ignore a failed load and start an empty sequence. */
typedef int (__stdcall *t_AIL_init_sequence)(void*, const void*, int);
typedef void (__stdcall *t_AIL_start_sequence)(void*);
typedef void (__stdcall *t_AIL_stop_sequence)(void*);
typedef unsigned int (__stdcall *t_AIL_sequence_status)(void*);
typedef void* (__stdcall *t_AIL_DLS_load_file)(void*, const char*, unsigned int);

typedef void* (__stdcall *t_AIL_allocate_3D_sample_handle)(void*);
typedef void (__stdcall *t_AIL_release_3D_sample_handle)(void*);
typedef void (__stdcall *t_AIL_set_3D_position)(void*, float, float, float);
typedef void (__stdcall *t_AIL_set_3D_sample_distances)(void*, float, float);
typedef void (__stdcall *t_AIL_set_listener_3D_position)(void*, float, float, float);

typedef void (__stdcall *t_AILTIMERCB)(unsigned int user);
typedef void* (__stdcall *t_AIL_register_timer)(t_AILTIMERCB callback);
typedef void (__stdcall *t_AIL_set_timer_frequency)(void*, unsigned int);
typedef void (__stdcall *t_AIL_start_timer)(void*);
typedef void (__stdcall *t_AIL_stop_timer)(void*);
typedef void (__stdcall *t_AIL_release_timer_handle)(void*);

typedef void (__stdcall *t_AIL_quick_startup)(int, int, unsigned int, int, int);
typedef void (__stdcall *t_AIL_quick_shutdown)(void);
typedef void* (__stdcall *t_AIL_quick_load)(const char*);
typedef void (__stdcall *t_AIL_quick_play)(void*, unsigned int);
typedef void (__stdcall *t_AIL_quick_unload)(void*);

#endif
