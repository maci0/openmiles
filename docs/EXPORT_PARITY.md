# Export Parity vs Real Miles DLLs

Game import libraries bind decorated stdcall names (`_AIL_init_sample@8`). `scripts/check_exports.py <ours.dll> <ref.dll> [--names-only] [--strict]` reports `MISSING`/`DECORATION-MISMATCH`/`EXTRA` (exit 0 match, 1 diff, 2 bad args). `scripts/check_all_versions.sh [--strict]` sweeps canonical references (`REF_ENTRIES`, gitignored in `references/`): 3.6a, 4.0g, 5.0b, 6.1d, 6.5h, 7.0k, 8.0e, 9.1d. Use 4.0g (not `4.0h-mss32.dll`, which is byte-identical to `5.0h`; `4.0b` lacks stream ms position); for v5 use `5.0m`/`5.0r` (not atypical `nolf-sdk-plugins/mss32.dll`).

## Parity Verdict

Every swept version (`3`, `4`, `5`, `6.1`, `6.5`, `7`, `8`, `9`) achieves **0 MISSING / 0 DECORATION MISMATCH** against its canonical reference DLL. `-Dmss-version=6`/`6.6` (both encode 66) and `6.0` (60) are `UNSWEPT` (no committed ref DLL; `scripts/check_header.py` checks them, and `scripts/check_versions.py` fails on any accepted value neither swept nor listed under `UNSWEPT`). Default v9 emits **393** distinct exports (391 in `src/main.zig` + `/EXPORT:` variadics `AIL_sprintf`, `AIL_mem_printf`; `DllMainCRTStartup` is not exported).

## ABI & Calling-Convention Specifics

- **cdecl vs stdcall:** 26 exports use undecorated `__cdecl` (`callconv(.c)` + `.cdecl = true`, no `.DEF`): 12 `RIB_*` interface calls (cdecl v6-v8.0b, stdcall v8.0j+/v9) + 9 `DLS*` through v7 (v8 drops DLS), v8 debug helpers (`AIL_debug`, `AIL_debug_log`, `AIL_indent`, `AIL_sys_debug`, plus variadic `AIL_mem_printf`), and v9 `MilesEventSetAuditionFunctions`. All other `AIL_*`, RIB provider-management, and `DLSMSSGetCPU` are decorated `__stdcall`.
- **Per-version arities (dominant mainline family per major):**
  - `AIL_init_sample`: `@4` (v3-6.6) -> `@12` (v7) -> `@8` (v8+).
  - `AIL_sample_buffer_info`: `@20` (v3-7) -> `@24` (v8+).
  - `AIL_request_EOB_ASI_reset`: `@8` (v6.0-6.6) -> `@12` (v7+).
  - v6.5/6.6 sub-line: narrow low-pass cutoff (`@8`/`@4` in v65-70, `@12`/`@8` in v80+, absent in 6.0/6.1); 12 sub-line-only exports (`AIL_set/3D_sample_exclusion` v61-66; per-stream volume/pan/reverb/LPF, `AIL_DLS_*_reverb_levels`, `AIL_set_digital_master_room_type` v65-66).
  - `stream_background`: accidental internal export reproduced via no-op `mss_stream_background_stub` `/EXPORT:` (`@stream_background@0` in v61, `stream_background` in v65/66).
  - v9 targets 9.1+ (`bus_index` args); event builders widen (`add_apply_environment` `@8->@12`, `add_control_sounds` `@32->@40`, `add_persist_preset` `@16->@20`, `add_start_sound` `@76->@96`); `get_soundbank_filename` narrows `@8->@4`.
- **`never_export` (36 names in `src/main.zig`):** 32 absent from all Miles DLLs/headers (including unimplemented 6.x `AIL_open_library`, `AIL_close_library`, `AIL_library_resource_filename`, `AIL_load_sample_attributes`, `AIL_save_sample_attributes`) + 4 later-5.0 exports absent from 5.0b (`AIL_input_open`/`close`, `*_3D_sample_float_distances`). Callable from Zig tests only (`LOAD_FUNC_OPT` in C harnesses). `AIL_quick_load_named_mem` is a real v7-only export. `RIB_MAIN` renamed to `MIX_RIB_MAIN`.
- **`EXTRA` bounding:** Presence map across 148 reference DLLs bounded `[ver, ver_max]` (24 floors raised, 119 `ver_max` caps, `AIL_debug_printf` <=v8). Remaining `EXTRA` is benign sub-version superset variance (forcing `EXTRA=0` against one point release would break sibling point releases).
