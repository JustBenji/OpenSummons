# OpenSummons v0.5.2b — Readable Source Rewrite & Clean-Room Packaging (Issue #8)

*   **Author:** JustBenji
*   **Status:** Resolved (Stage 1.2 EGM — ready for Stage 2 after `v0.5.2` commit & tag)
*   **Date:** 2027-01-02

--------------------------------------------------------------------------------

## Overview

OpenSummons currently ships all 20 Lua files inside [`OpenSummon/OpenSummon.toc`](../../OpenSummon/OpenSummon.toc) in single-line minified form with single-letter local variable names and zero comments. That layout was adopted solely to stay under the `614,400 B` (`600 KiB`) raw file-size cap in [`tests/fairness_audit.py`](../../tests/fairness_audit.py) (`MAX_CODE_BYTES`), where the pre-feature `v0.5.2` working tree sits at `613,815 B` (`585 B` of headroom before `v0.5.2` feature trims).

`v0.5.2b` (Issue `#8`) replaces all 20 minified `.lua` files with formatted, commented, readable Lua 5.1 source code while preserving exact frozen `v0.5.2` runtime behavior ("non-failure" rewrite; `OS.VERSION` and `OpenSummon.toc` stay at `"0.5.2"`). To make readable source sustainable without weakening zero-VIP or anti-bloat guarantees, this change introduces:

1.  [`docs/CODING_STANDARDS.md`](../CODING_STANDARDS.md) defining OpenSummons Lua 5.1, WoW Forever (`Interface: 16001`), module-boundary, SavedVariables, secret-value, clean-room MIT, and audit-safe commenting rules (linking [`FAIRNESS.md`](../../FAIRNESS.md), [`docs/PROTOCOL.md`](../PROTOCOL.md), and [`docs/ADAPTERS.md`](../ADAPTERS.md) as single authorities rather than duplicating rules).
2.  A wave-ordered rewrite of all 20 TOC-listed Lua files that keeps every exported API, live internal test hook, wire format, WoW event contract, and `OpenSummonDB` (`schemaVersion = 2`) key unchanged while pulling high-risk files back from Lua 5.1 local (`200`) and upvalue (`60`) ceilings by **leading with un-hoisting minified pooling locals + `do...end` / IIFE / sub-builder scoping** (avoiding unnecessary `State.*`/`Const.*` table-key bloat).
3.  A standalone, decoupled update to [`tests/fairness_audit.py`](../../tests/fairness_audit.py) (`--root`, `--mode source|release|auto`, `--release-budget`) keeping ALL policy, VIP, ToS, Lua 5.1, TOC, `Places.lua`, `Bindings.xml`, and `Media/` checks 100% intact and decoupled from any minifier, enforcing `MAX_STRIPPED_SOURCE_BYTES = 1400 * 1024` (`1,433,600 B`) on readable source and `MAX_RELEASE_CODE_BYTES = 600 * 1024` (`614,400 B`) on packaged release builds.
4.  [`scripts/package_addon.py`](../../scripts/package_addon.py), a clean-room stdlib-only Python packager and optional 5-pass Lua 5.1 minifier producing deterministic `dist/OpenSummon` directories and ZIP archives compatible with [`BigWigsMods/packager@v2`](../../.github/workflows/release.yml) and [`.pkgmeta`](../../.pkgmeta).
5.  A side-by-side Fengari differential parity harness (`tests/parity_v052b.mjs`) that **reuses** `tests/run_lua_tests.mjs`'s `createLuaState()` WoW mock layer (`OPENSUMMON_ADDON_DIR` env override) and extended subtest `17n` (`maxstacksize <= 250`, `envLocVars === 0`, `startpc`/`endpc` peak active locals) to prove frozen `v0.5.2`, readable `v0.5.2b`, and minified `v0.5.2b` behave identically across every module, all `17/17` suites, `v52_t1..t6`, and `sf_bench.mjs` (`OVER_50MS = 0`).

### Wave 0 Preconditions (Must Complete Before `v0.5.2b` Starts)

`v0.5.2b` does **not** begin until `v0.5.2` ([v052_design.md](v052_design.md)) is finished and frozen:

1.  **Complete `v0.5.2` & align `tests/run_lua_tests.mjs` to `OS.VERSION = "0.5.2"`:** Finish `#27`, `#20`, `#21`, `#23`, lossless trims, and update `tests/run_lua_tests.mjs` (`15f:4008`, `17s-2:8336-8356`, `17u-19:11055-11109`, `17t-3`, `17u-12`, `17v-1`, `17v-2`, `17x-2`, `17y-1b`) so `node tests/run_lua_tests.mjs` passes `17/17` unmodified on `v0.5.2`.
2.  **Commit and tag `v0.5.2` locally (`git tag v0.5.2`):** Creates the immutable git reference required by `tests/parity_v052b.mjs --baseline-ref v0.5.2` and per-file rollback (`git checkout v0.5.2 -- OpenSummon/<path>`).
3.  **Baseline metric disclaimer:** Byte, local, and upvalue figures tabulated below were measured on the current pre-feature `v0.5.2` working tree over `HEAD 406c7df` (`613,815 B`). Once `v0.5.2` is tagged, Wave 0 records the frozen `v0.5.2` commit SHA and updates the baseline column automatically before Wave 1 edits begin.

## The Problem

Four measured constraints make the current minified repository unsustainable for maintenance and open-source collaboration:

1.  **Unreviewable single-line diffs and broken stack traces:** Nineteen of the 20 `.lua` files place all code on line 1 (1–2 lines counting trailing LF, up to `127,777 B` on a single line in `UI/MainWindow.lua`). Only `Core/Places.lua` spans 59 lines (58 LFs), strictly because `check_places_collisions()` in [`tests/fairness_audit.py`](../../tests/fairness_audit.py) matches `local CATALOG = { ... \n}`. Every PR generates unreadable diffs, `git blame` collapses entire modules to line 1, and every WoW Lua error reports `:1:` instead of a real line number.
2.  **Raw byte cap forces minification (`585 B` pre-trim headroom):** [`tests/fairness_audit.py`](../../tests/fairness_audit.py) enforces `MAX_CODE_BYTES = 600 * 1024` (`614,400 B`) against raw on-disk UTF-8 file sizes (`OpenSummon.toc` `800 B` + `Bindings.xml` `471 B` + 20 `.lua` files `612,544 B` = `613,815 B`). Adding comments, newlines, or descriptive variable names immediately fails the audit.
3.  **Stripping comments and whitespace alone cannot fit `600 KiB` (measured):** Across the 20 Lua files, `59,290` local/parameter binding occurrences currently average `1.08` chars (`63,796` chars total; `63,177` 1–2 char identifier tokens across `79,498` total identifiers). Expanding those `59,290` local/param occurrences to readable `8–10` char names adds `410–530 KiB` in identifier text alone, plus `15–30 KiB` from un-hoisting string/stdlib pooling locals, plus `300–500 KiB` of newlines/indentation/comments:
    *   **Readable raw source size:** `1.3–1.7 MiB`
    *   **Comments & whitespace stripped (readable identifiers kept):** **`1.05–1.20 MiB`** — well above `600 KiB`!
    Therefore, `fairness_audit.py` must enforce a realistic stripped-source anti-bloat cap (`1,400 KiB`) on readable `OpenSummon/` while enforcing the historical `< 600 KiB` (`614,400 B`) release-artifact cap via `--release-budget` on `scripts/package_addon.py` output.
4.  **Lua 5.1 ceilings sit 4–5 slots from load-time failure, and Fengari alone does not catch `> 60` upvalues:** WoW Forever (`Interface: 16001`) embeds Lua 5.1 (`<= 200` simultaneous active locals `nactvar`, `<= 60` upvalues per closure, `<= 250` `maxstacksize`). Node's `fengari` `^0.1.5` runs Lua 5.3 (`MAXUPVAL = 255` and adds a synthetic `_ENV` upvalue when globals are referenced). Exact Lua 5.1 upvalue counts (excluding `_ENV`, reconciled across all 20 files) sit at the cliff:
    *   `UI/MainWindow.lua`: `195` `locvars` / `195` active, **`55/60` uv51** (`56` raw Fengari), `maxstack = 200`.
    *   `Engine/Driver.lua`: `195` `locvars` / `185` active, **`56/60` uv51** (`56` raw, no `_ENV`).
    *   `Adapters/WuberBridge.lua`: `126` `locvars` / `122` active, **`56/60` uv51** (`57` raw).
    *   `Engine/Rider.lua`: `182` `locvars` / `166` active, **`55/60` uv51** (`56` raw).
    *   `Adapters/Native.lua`: `117` `locvars` / `113` active, **`55/60` uv51** (`56` raw).
    *   `Adapters/SummonersUnion.lua`: `136` `locvars` / `136` active, **`55/60` uv51** (`55` raw).
    *   `UI/QuickBookMenu.lua`: `124` `locvars` / `119` active, **`55/60` uv51** (`56` raw).
    *   `Core/Init.lua`: `180` `locvars` / `166` active, `26/60` uv51 (`27` raw).
    *(Note: Fengari `p.locvars.length` counts total declared locals in a proto, whereas C Lua 5.1 enforces `nactvar <= 200` simultaneous live locals; subtest `17n` enforces BOTH `p.locvars.length <= 200` and simultaneous `startpc`/`endpc` peak `<= 200` for safety.)*

## Goals

*   **Readable repository source across all 20 files:** Every file in [`OpenSummon/OpenSummon.toc`](../../OpenSummon/OpenSummon.toc) uses 2-space indentation, LF-only line endings (`0` CR), descriptive identifiers, section banners, and concise domain comments explaining *why*.
*   **Zero behavioral change from frozen `v0.5.2`:** Keep `OS.VERSION = "0.5.2"`, `## Version: 0.5.2`, `schemaVersion = 2`, every exported `OS.*` symbol, every live internal test hook, every wire format, every WoW event handler, `Bindings.xml`, `Media/*.tga`, and all `v0.5.2` features (`#27`, `#20`, `#21`, `#23`, MageSS leader gate, Wuber coexistence fixes) unchanged.
*   **Verifiable 3-VM differential parity:** Prove identical behavior across frozen `v0.5.2`, readable `v0.5.2b`, and minified `v0.5.2b` by reusing `tests/run_lua_tests.mjs` (`OPENSUMMON_ADDON_DIR`, `17/17` suites), running `v52_t1..t6`, running `tests/parity_v052b.mjs`, and verifying `sf_bench.mjs` (`OVER_50MS = 0`) plus in-game `GetAddOnMemoryUsage("OpenSummon")`.
*   **Safe Lua 5.1 margins without table-key bloat:** Pull every file to `<= 160` soft-cap locals (`<= 200` hard), `<= 45` soft-cap Lua 5.1 upvalues (`<= 60` hard), `<= 250` `maxstacksize`, and `envLocVars === 0` by **leading with un-hoisting + `do...end` / IIFE / sub-builder scoping**, avoiding unnecessary `State.*`/`Const.*` table-key inflation that cannot be renamed by a minifier.
*   **Decoupled, unweakened fairness & dual-mode budget audit:** Keep `tests/fairness_audit.py` 100% standalone (zero `scripts` imports) with all policy/VIP/ToS/Lua 5.1/TOC/Bindings/Places/Media checks identical across `--mode source` (`< 1,400 KiB` stripped, `< 2,048 KiB` raw) and `--release-budget` (`< 600 KiB` packaged).
*   **Clean-room packaging compatible with CurseForge:** Ship readable source directly through `BigWigsMods/packager@v2` (Strategy A) while providing stdlib-only `scripts/package_addon.py` for local/CI `< 600 KiB` budget verification, deterministic ZIP builds, and optional minified builds (`scripts/deploy.ps1 -Packaged`).

## Non-Goals

*   **No new user-facing features or behavioral bugfixes bundled into `v0.5.2b`:** Any behavioral defect discovered during rewriting is filed as a separate issue; preserving frozen `v0.5.2` parity is mandatory.
*   **No version bump:** `OS.VERSION` and `## Version:` remain `"0.5.2"`.
*   **No file splitting or `.toc` topology changes:** Keep the exact 20 `.lua` files in `OpenSummon.toc` in the same load order, zero orphans, zero external libraries.
*   **No `OpenSummonDB` schema or key changes:** Existing `v0.5.2` SavedVariables load identically in either direction.
*   **No changes to wire formats, `Bindings.xml`, or `Media/*.tga`:** Exact byte parity on `OpenSummon.toc`, `Bindings.xml` (`471 B`), and TGAs (`29,038 B`).
*   **No external formatter/minifier dependencies:** Zero pip/npm minifiers or LuaRocks requirements.

## Open Questions

None. Both Stage 1.1 design decisions are locked:

*   **Release artifact format (formerly Q1 — Resolved: Strategy A):** Tagged releases via [`.github/workflows/release.yml`](../../.github/workflows/release.yml) (`BigWigsMods/packager@v2`) ship readable source directly from `OpenSummon/` (standard for CurseForge review, player auditability, and DEFLATE compression), while a pre-package audit step runs `fairness_audit.py` (source mode), `package_addon.py --check --strict-budget` (`< 600 KiB` release verification), and `run_lua_tests.mjs`. The `BigWigsMods/packager@v2` `-d -z` / `-c` working-tree caveat for optional Strategy B is documented below if minified CurseForge zips are ever desired later.
*   **Audit threshold & decoupling (formerly Q2 — Resolved):** `tests/fairness_audit.py` stays 100% standalone (never imports `scripts/package_addon.py`) with `--root`, `--mode source|release|auto`, and `--release-budget`: source mode enforces `MAX_STRIPPED_SOURCE_BYTES = 1400 * 1024` (`1,433,600 B`) and `MAX_RAW_SOURCE_BYTES = 2048 * 1024` (`2,097,152 B`); release mode enforces `MAX_RELEASE_CODE_BYTES = 600 * 1024` (`614,400 B`) on packaged output.

## Critical User Journeys (CUJs)

### CUJ 1: Contributor Opens a Pull Request on a Core or UI Module

*   **Given:** A contributor clones `OpenSummons` at `v0.5.2b` and reads [`docs/CODING_STANDARDS.md`](../CODING_STANDARDS.md).
*   **When:** They inspect a 20-line function in `Core/FairSort.lua` or `UI/MainWindow.lua`, edit 3 lines, and run `python tests/fairness_audit.py` and `node tests/run_lua_tests.mjs`.
*   **Then:** `git diff` shows a 3-line readable diff instead of a 127 KB single-line blob, `fairness_audit.py` validates policy/VIP/ToS and stripped source budget (`< 1,400 KiB`), and `run_lua_tests.mjs` (`17/17`, incl. extended `17n`) verifies behavior and Lua 5.1 limits (`locvars`, `peakActive`, `uv51`, `maxstacksize`, `envLocVars`).

### CUJ 2: Player Reports an In-Game Lua Error in WoW Forever

*   **Given:** A player installs `v0.5.2b` via CurseForge or `scripts/deploy.ps1` into `<WoW>\_forever_\Interface\AddOns\OpenSummon` and hits a runtime edge case.
*   **When:** WoW Forever prints a Lua stack trace.
*   **Then:** The stack trace reports the real file, function, and line number (for example `OpenSummon/Engine/Driver.lua:418`) instead of `:1:`.

### CUJ 3: Maintainer Verifies 3-VM Parity and Release Packageability

*   **Given:** All 5 rewrite waves have landed over the frozen `v0.5.2` git tag.
*   **When:** The maintainer runs `fairness_audit.py`, `package_addon.py --out dist/OpenSummon --strict-budget --verify`, `fairness_audit.py --root dist/OpenSummon --release-budget`, `run_lua_tests.mjs` (both default and `OPENSUMMON_ADDON_DIR=dist/OpenSummon`), `v52_t1..t6`, `parity_v052b.mjs --baseline-ref v0.5.2 --check-minified`, and `sf_bench.mjs`.
*   **Then:** Every gate exits `0`, VM A (`v0.5.2`), VM B (readable `v0.5.2b`), and VM C (minified `dist/OpenSummon`) produce identical outputs/wire traces/`OpenSummonDB` JSON, release code stays `< 614,400 B`, `OVER_50MS = 0`, and `dist/` stays ignored by git and `.pkgmeta`.

## Technical Plan (Architecture)

```text
                       v0.5.2b Architecture & Verification Flow
                       ========================================

  [Wave 0 Precondition: v0.5.2 committed & tagged (`git tag v0.5.2`), run_lua_tests 17/17]
               |
               v
  [docs/CODING_STANDARDS.md]   (Links FAIRNESS/PROTOCOL/ADAPTERS; Lua 5.1 & audit rules)
               |
               v
  [OpenSummon/ — 20 Readable .lua Files + .toc + Bindings.xml + Media/*.tga]
      |                    |                              |                    |
      |                    v                              v                    v
      |   [tests/fairness_audit.py (STANDALONE)]   [scripts/package_addon.py] [scripts/deploy.ps1]
      |    - 0 scripts/ imports (DECOUPLED!)        - 5-pass Lua 5.1 minifier  - Default: OpenSummon/
      |    - Policy/ToS/VIP/Places/Bindings/Media   - --out dist/OpenSummon    - -Packaged / -SourceDir
      |    - --mode source: stripped < 1400 KiB     - --zip / --check / --verify
      |    - --release-budget: raw < 600 KiB        - Calls fairness_audit.py --release-budget
      |                    |                              |
      +--------------------+--------------+---------------+
                                          v
          [tests/run_lua_tests.mjs (OPENSUMMON_ADDON_DIR + extended 17n)]
           - Shared createLuaState() WoW mock layer (0 duplicate mocks!)
           - 17n checks: locvars<=200, peakActive<=200, uv51<=60, maxstack<=250, envLocVars===0
           - 17/17 suites run identically on OpenSummon/ AND dist/OpenSummon/
                                          |
                                          v
          [tests/parity_v052b.mjs — Reuses run_lua_tests.mjs createLuaState()]
           - VM A: git show v0.5.2:OpenSummon/* (Windows-safe temp extraction)
           - VM B: Working OpenSummon/ (readable v0.5.2b)
           - VM C: dist/OpenSummon/ (package_addon.py minified output)
           - Canonical key-sorted JSON diff: API, Wire TX, OS.Emit, Macros, OpenSummonDB
                                          |
                                          v
          [v52_t1..t6 + sf_bench.mjs (OVER_50MS=0) + BigWigsMods/packager@v2 (Strategy A)]
```

### 1. `docs/CODING_STANDARDS.md`

A concise engineering standard covering OpenSummons rules while **linking** [`FAIRNESS.md`](../../FAIRNESS.md), [`docs/PROTOCOL.md`](../PROTOCOL.md), and [`docs/ADAPTERS.md`](../ADAPTERS.md) as single authorities (zero duplicated protocol/fairness prose):

*   **Clean-Room Licensing & Attribution:** MIT licensed clean-room implementation (`OrganicCarrots` / OpenSummons attribution preserved); **zero GPL-3.0 code copying** from third-party addons.
*   **Lua 5.1 & WoW Forever (`Interface: 16001`) Rules:**
    *   Strict Lua 5.1 syntax/stdlib only. Forbidden constructs checked by `fairness_audit.py`: `goto`, `::label::`, `//`, `<<`, `>>`, `&`, `|`, unary `~`, `table.unpack`, `table.move`, `utf8.*`, `string.pack`, `string.unpack`, `bit32.*`. (Note `table.unpack` regex pitfall: never write `table.unpack` even in comments or non-string code expressions; explain `"Lua 5.2+ unpack"` in prose.)
    *   **Lua 5.1 `;(` ambiguous-call rule (NOT caught by Fengari Lua 5.3!):** Lua 5.1 rejects a statement ending in an expression/call followed by `\n(expr)()` with `"ambiguous syntax (function call x new statement)"`, whereas Fengari (Lua 5.3) compiles it silently. Every statement-leading `(` (such as standalone `(function() ... end)()` IIFEs) MUST be preceded by `;` in both readable source and minified output!
    *   **Unified Lua 5.1 ceilings & scope hierarchy:** Hard fails enforced by extended `17n`: `locvars <= 200`, simultaneous `peakActive <= 200`, non-`_ENV` `uv51 <= 60`, `maxstacksize <= 250`, `envLocVars === 0`. Soft warning targets: `<= 160` locals, `<= 45` uv51, `<= 180` `maxstacksize`.
    *   **Ceiling reduction order (avoid table-key bloat!):**
        1. **First — Un-hoist** minified string/number/stdlib pooling locals and remove shadowed re-declarations (0 key bloat, 0 `OP_GETTABLE` cost).
        2. **Second — Lexical scoping** via `do ... end` blocks, IIFEs, and focused sub-builder/sub-handler functions (0 key bloat, lets locals expire cleanly at block end).
        3. **Third — Compact state table only where a single instance already exists** (e.g., `WuberBridge.lua`'s existing `local bridgeState` / `g` or `SummonersUnion.lua`'s 16 mutable state locals) — never wrap flat constants or public `OS.MainWindow` keys into multi-byte `Const.*`/`Helpers.*` tables that inflate release bytes and add `GETTABLE` overhead.
*   **Formatting & Naming:** 2-space indent, LF-only (`\n`, 0 CR), UTF-8 without BOM, trailing LF, `local _, OS = ...`, `PascalCase` exports, `camelCase` locals, `UPPER_SNAKE_CASE` constants, `-- ==== Section ==== ` banners, comments explain *why*.
*   **Audit-Safe Comments & Static Scan Rules:**
    *   `BANNED_NAMES`, `BANNED_VIP_PATTERNS`, and `BANNED_TOS_PATTERNS` scan **`raw`** file text (including Lua comments!); `SUMUNION_FORBIDDEN_PATTERNS` scans `code_with_strings`; Lua 5.2+ checks scan `code`; subtest `17t-2` scans raw `UI/WorldMapPins.lua` for `:SetAlpha(0)` and `SetBackdrop(`. Never quote banned player names, banned VIP/ToS symbols, or those substrings inside comments.
    *   **Single-line `rawget/rawset(_G, ...)` rule:** `RAW_GLOBAL_CALL_PATTERN` matches `[^,\)\n]+` — every `rawget(_G, ...)` and `rawset(_G, ...)` in `Core/Init.lua` and `UI/MainWindow.lua` MUST remain on a single line.
    *   **`Core/Places.lua` `CATALOG` rule:** Keep `local CATALOG = {\n  ...\n}` with closing `}` at column 0 and double-quoted 5-arg `P("key", "name", "kind", "faction", "zone", { ... })` calls with zero comments inside `P(...)`.
*   **Boundaries, Secret Safety, DB Longevity & Enforcement Scope:**
    *   Strict `.toc` DAG (`Core -> Engine -> Adapters -> UI`), dot-syntax `AdapterHost` callbacks, `OS.IsSecret`/`OS.Str`/`OS.Num`/`OS.OptNum`/`OS.Sanitize` on external WoW inputs, `OpenSummonDB` (`schemaVersion = 2`) additive-only keys, and explicit **Local vs CI Enforcement Matrix** (local pre-commit: `fairness_audit.py` + `run_lua_tests.mjs` + `sf_bench.mjs`; CI / release: adds `package_addon.py --check --strict-budget` + `fairness_audit.py --release-budget`).

### 2. Live Internal Test-Hook & Coupling Preservation Contract

Audited against `tests/run_lua_tests.mjs` and active `scratch/*.mjs` probes (`res_issue8_arch.md` §2). Every symbol below is **live** and MUST keep its exact table key or upvalue name during the readable rewrite:

| Module | Exact Live Symbol / Upvalue | Coupling Type | Consumer(s) |
|---|---|---|---|
| `Adapters/WuberBridge.lua` / `WyftBridge.lua` | `wb._wd`, `wy._wd` | Method on adapter | `run_lua_tests.mjs:10373,10922`, `fuzz25_all.mjs`, `rev25_wyft.mjs` |
| `Adapters/WuberBridge.lua` | `OS._wuberScan.{a, b, c, f, l, p, x, s, t}` | Table fields | `run_lua_tests.mjs:6632-6677`, `fuzz25_all.mjs`, `rev25_slot2.mjs` |
| `Adapters/WuberBridge.lua` | `wb.{L, M, R}` | Table fields | `sh_t5_split_blue_ui.mjs` |
| `Engine/AdapterHost.lua` | `hv`, `hc` locals inside `OS.SmarterFilter` | `debug.getupvalue` | `sf_t1_smarter_filter.mjs:1188-1208` |
| `Core/Init.lua` | `OS._focusSoundPending`, `OS._focusAudioBusy`, `OS._suppressNotFoundUntil`, `OS.db.stats._focusAudioBackup` | Table fields | `run_lua_tests.mjs`, `UI/MainWindow.lua` |
| `Core/Places.lua` | `entry._zoneStrip`, `entry.aliases` | Catalog entry fields | `Engine/Rider.lua`, `Engine/AdapterHost.lua` |
| `Engine/Driver.lua` | `Driver._bgKick`, `_atAsked`, `_IsBgFree`, `_PumpBgFree`, `_openSince`, `ScanRoster`, `lastCompleted*` | Fields / methods | `Core/TestMode.lua`, `run_lua_tests.mjs`, `bg_t7_tm.mjs`, `ms2_t7_trade_race.mjs` |
| `Engine/Rider.lua` | `Rider._atTimer`, `_as`, `_es`, `paidQrPrice` | Fields / methods | `r47_probe_autotrade.mjs`, `run_lua_tests.mjs` |
| `UI/MainWindow.lua` / `UI/Theme.lua` | `cb._osLastMacro`, `._osAccent`, `._osDimmed`, `._osAttention`, `._osAnimDriver`, `._osWowBtn.H`, `._osBgFill`, `._osClassicCard`, `._osHeader`, `UI.castButtonDirty`, `UI.castScaleDirty`, `UI.riderBtnDirty`, `UI.panels.*`, `UI.Helpers.*` | UI frame / module hooks | `run_lua_tests.mjs`, `UI/QuickBookMenu.lua` |

### 3. 20-File Readable Rewrite Plan (Reconciled Exact Baselines & Waves)

Every count below is reconciled directly against the codebase (exact Lua 5.1 upvalues excluding `_ENV`; exact WoW event registrations):

| Wave | # | TOC File | Baseline B | Locals (`locvars` / active) | Peak `uv51` (raw) | WoW Events | Primary Exported API & Subsystems |
|---|---:|---|---:|---:|---:|---:|---|
| 1 | 2 | `Core/Blocklist.lua` | 2,279 | 23 / 17 | 10 (10) | 0 | `OS.Block` (`Add`, `Remove`, `Get`, `IsBlocked`, `List`, `Count`) |
| 1 | 4 | `Core/FairSort.lua` | 7,689 | 42 / 42 | 14 (14) | 0 | `OS.FairSort` (`TieHash`, `StateRank`, `IsLetDownActive`, `QuickRidePrice`, `SortLocations`, `ShouldReplace`, `Merge`, `Sort` 9-field comparator) |
| 1 | 3 | `Core/Places.lua` | 17,380 | 38 / 33 | 7 (7) | 0 | `OS.Places` (`All`, `ByKey`, `Match`, `Normalize`, `GoesTo`, `Coords`, `Current`, `MiniMapPos`) |
| 1 | 5 | `Core/TestMode.lua` | 14,425 | 68 / 64 | 25 (25) | 1 | `OS.TestMode` (`SetEnabled`, `OnDriverOpen`, `OnRiderBook(3 params)`, `Simulate*`, `*PendingRejoin`) |
| 1 | 1 | `Core/Init.lua` | 55,470 | 180 / 166 | 26 (27) | **10** | `OS.*` (121 exports), `DEFAULTS`, `EnsureDB`, `ChannelOutbox`, audio/focus sound, ruleset learning, `driverLog` & stats import |
| 2 | 14 | `Adapters/ExternalStubs.lua` | 239 | 3 / 3 | 0 (1) | 0 | Disabled stubs (`demondash`, `oddjobs`) |
| 2 | 11 | `Adapters/WyftBridge.lua` | 363 | 2 / 2 | 0 (1) | 0 | `wyft` adapter via `OS.CreateWuberCompatBridge` |
| 2 | 13 | `Adapters/PublicChat.lua` | 11,765 | 65 / 55 | 22 (23) | **3** | `chat` adapter (`CHAT_MSG_CHANNEL`, `CHAT_MSG_SAY`, `CHAT_MSG_YELL` — never `CHAT_MSG_WHISPER`), filter tables (`K/M/N/O/E`), `SendWhisperSafe`, `OpenWhisper`, `PostAd`/`PostServicesAd`/`PostGeneralAd`, `TryWhisperBack` |
| 2 | 12 | `Adapters/SummonersUnion.lua` | 18,463 | 136 / 136 | 55 (55) | **15** | `sumunion` clean-room `SUMUNION` `1~S~` adapter, channel settle, refusal TTLs, TX pacer (`19/60s` vs `8/60s`) |
| 2 | 9 | `Adapters/Native.lua` | 24,736 | 117 / 113 | 55 (56) | **9** | `native` `OPENSUM` v1 adapter (`D` **19 fields / 21 tokens** `d[1]..d[21]`, `Q` jitter `0.5..2.5s`, `T` probe, walk/refusal/outbox) |
| 3 | 6 | `Engine/AdapterHost.lua` | 36,345 | 124 / 124 | 43 (44) | 2 | `OS.AdapterHost` (40 exports, `isMageScroll` handling, `ConnectionHealth`, `RunFix`, cache), `OS.SmarterFilter` (`hv`/`hc`) |
| 3 | 8 | `Engine/Rider.lua` | 57,873 | 182 / 166 | 55 (56) | 28 | `OS.Rider` (26 methods: `BookDriver`, `BookMageScroll`, `QuickRideLocation`, `QuickBookLocation`, bounties, `RestoreActive`, `ThankAndLeave`) |
| 3 | 7 | `Engine/Driver.lua` | 67,388 | 195 / 185 | 56 (56) | **36** | `OS.Driver` (50+ methods: shift/crew/auto-pause/MageSS leader gate/trade/`TipInfo`/`BuildThanksText`/`ThankCompleted`/`NextButtonPlan`) |
| 4 | 10 | `Adapters/WuberBridge.lua` | 69,105 | 126 / 122 | 56 (57) | **12+3** | `CreateWuberCompatBridge` (existing `local g` instance state, `16/min` WD cap), `wuber` adapter, `WuberScan` (3 events) |
| 4 | 15 | `UI/Theme.lua` | 17,557 | 86 / 86 | 20 (21) | 0 | `OS.UITheme` (23 exported keys/helpers) |
| 4 | 16 | `UI/StepBar.lua` | 9,712 | 33 / 33 | 24 (25) | 0 | `OS.StepBar` (`ComputeProgress`, `Create`, `DriverStep`, `RiderStep`) |
| 4 | 17 | `UI/MinimapButton.lua` | 7,684 | 33 / 33 | 20 (21) | 1 | `OS.MinimapButton` (`ApplyVisibility`, `Create`, `Refresh`, `SetShown`, `Toggle`) |
| 4 | 18 | `UI/WorldMapPins.lua` | 33,591 | 117 / 117 | 41 (42) | 2 | `OS.WorldMapPins` (4 singletons + 64 pooled pins; `17t-2` raw scan safe) |
| 4 | 20 | `UI/QuickBookMenu.lua` | 32,703 | 124 / 119 | 55 (56) | 0 | `OS.QuickBookMenu` (Azeroth 947 projection, clustering, consumes `MainWindow.Helpers`) |
| 5 | 19 | `UI/MainWindow.lua` | 127,777 | 195 / 195 | 55 (56) | **7** | `OS.MainWindow` (5 tabs incl. Statistics, Split HUD, `Helpers`, keybinds, 7 modals incl. `Messages` & `Competition`, slash router) |

### 4. Decoupled `tests/fairness_audit.py` Dual-Mode Contract

[`tests/fairness_audit.py`](../../tests/fairness_audit.py) stays **100% standalone stdlib Python** (never imports `scripts/package_addon.py`), keeping ALL policy, zero-VIP, Blizzard ToS, Lua 5.1, TOC/orphan, `Bindings.xml`, `Places.lua`, and `Media/*.tga` checks identical across both modes:

*   **CLI Flags:**
    *   `--root <path>` (default `OpenSummon/`): addon directory to audit.
    *   `--mode source|release|auto` (default `auto`: selects `source` when auditing repo `OpenSummon/` and `release` when `--release-budget` is passed).
    *   `--release-budget`: shorthand forcing `--mode release` (`< 614,400 B` packaged check).
*   **Dual Code-Size Budgets (with `\r\n -> \n` LF normalization on `.lua`, `OpenSummon.toc`, and `Bindings.xml`):**
    *   **Source mode (`OpenSummon/`):** Strips comments and collapses non-string whitespace using `fairness_audit.py`'s own built-in Lua 5.1 lexer and enforces **`MAX_STRIPPED_SOURCE_BYTES = 1400 * 1024`** (`1,433,600 B`, accommodating the measured `1.05–1.20 MiB` readable-identifier projection with headroom while blocking library bloat) and **`MAX_RAW_SOURCE_BYTES = 2048 * 1024`** (`2,097,152 B`).
    *   **Release mode (`--release-budget` on `dist/OpenSummon`):** Enforces historical **`MAX_RELEASE_CODE_BYTES = 600 * 1024`** (`614,400 B`) on packaged `OpenSummon.toc + Bindings.xml + 20 .lua` files.
*   **Regex & Structural Hardening:**
    *   `check_places_collisions()`: strip comments before matching `CATALOG`; compute **`total_p_calls` with `keep_strings=False`** so string literals containing `"P("` cannot skew the call count; require `local CATALOG = {\n...\n}` with closing `}` at column 0 and double-quoted 5-arg `P(...)` rows.
    *   Keep `BANNED_NAMES`, `BANNED_VIP_PATTERNS`, and `BANNED_TOS_PATTERNS` on `raw`; keep `SUMUNION_FORBIDDEN_PATTERNS`, `SwapChatChannelsByChannelIndex`, and single-line `RAW_GLOBAL_CALL_PATTERN` (`rawget/rawset(_G, ...)`) on `code_with_strings`; keep `load(`, `SendChatMessage`, `_G[...]`, `SetAlpha(0)`, and Lua 5.2+ checks on `code`.

### 5. `scripts/package_addon.py`, `BigWigsMods/packager@v2` & `.pkgmeta`

A minimal, stdlib-only Python 3 script (invoking `node` + `tests/node_modules/fengari` when `--verify` is passed) treating `OpenSummon/` as read-only input by default and writing to `dist/OpenSummon` (never dirtying `OpenSummon/` unless `--in-place` is explicitly supplied):

*   **CLI Contract:** `--source <dir>` (default `OpenSummon`), `--out <dir>` (default `dist/OpenSummon`), `--in-place` (mutually exclusive with `--out`), `--skip-minify` (readable pack), `--check` (temp-dir dry run + Fengari + `fairness_audit.py --release-budget`), `--zip <path>` (deterministic 24-entry ZIP: `OpenSummon/OpenSummon.toc`, `OpenSummon/Bindings.xml`, 20 `.lua` files, 2 `Media/*.tga` under `<stage-dir>/OpenSummon/` with POSIX slashes & fixed timestamps), `--strict-budget` (fail if `>= 614,400 B`), `--verify` (runs Fengari `17n` limit check + `fairness_audit.py --root <out> --release-budget`).
*   **5-Pass Lossless Lua 5.1 Minifier (Explicit Edge-Case Spec):**
    1.  **Pass 1 — Lexer Strip & Punctuation:** Handles `--` line comments, `---[[` (line comment, NOT long comment!), `--[=[...]=]` long comments, `[=[...]=]` long strings, escaped quotes, hex/float numbers, `- -x` unary-minus token separation, `\n(` / `;(` ambiguous-call guards, safe `;` and trailing table `,` stripping, and LF-only output.
    2.  **Pass 2 — Interference-Graph Alpha-Renaming + Isomorphism Proof:** Tracks Lua 5.1 lexical scopes strictly (`local x = x + 1` RHS evaluated before `x` enters scope; `local function f()` recursive binding; `repeat ... until cond` where body locals stay live inside `cond`; `for` loop variables; implicit colon `self` vs explicit `self`; skips `.field`, `:method`, table constructor keys `k =`, globals, `...`, keywords, and `preserve_names = {"OS", "CATALOG", "P", "hv", "hc"}`), then proves 1-to-1 binding-graph isomorphism on the emitted token stream before accepting.
    3.  **Pass 3 & 4 — Headroom-Gated String Pooling & Stdlib Hoisting:** Runs ONLY when file headroom permits (`maxLoc <= 170`, `maxUps <= 45`), skips `OS.VERSION`, `rawget/rawset(_G, ...)`, and `Core/Places.lua`, and rolls back automatically if any proto exceeds `maxLoc <= 195`, `maxLocVars <= 195`, `uv51 <= 55`, `maxStack <= 250`, or `envLocVars > 0`.
    4.  **Pass 5 — Bare-Call Paren Strip & Re-Color:** Converts `f("x") -> f"x"` and `f({...}) -> f{...}` (strictly skipping `load` and `Places.lua` `P(...)` calls), preserves column-0 `\n}` ending `CATALOG`, and re-runs Pass 2.
    5.  **Adversarial Unit Fixtures:** Tested on synthetic Lua 5.1 edge cases (`local x = x + 1`, `repeat local a=1 until a==1`, `---[[`, `- -x`, `\n(f)()`, colon `self`, `CATALOG` + `P(...)`) plus VM C 3-VM parity.
*   **`BigWigsMods/packager@v2`, `.pkgmeta`, `.gitignore` & `scripts/deploy.ps1`:**
    *   Add `dist` to [`.pkgmeta`](../../.pkgmeta) `ignore:` and `dist/` to `.gitignore` so local `dist/OpenSummon` builds are never packaged or committed.
    *   `.pkgmeta` sets `package-as: OpenSummon` and `move-folders: OpenSummon/OpenSummon: OpenSummon` (promoting the nested `OpenSummon/` subfolder to the ZIP root `OpenSummon/`). Because Python stdlib has no YAML parser, `scripts/package_addon.py` uses the authoritative `OpenSummon.toc` + `Bindings.xml` + `Media/*.tga` allowlist cross-checked by simple line parsing of `.pkgmeta` `ignore:` entries.
    *   **Strategy A (Default Release Workflow — Mandatory Pre-Package Gate):** Keep `BigWigsMods/packager@v2` shipping readable `OpenSummon/` directly, and add a **mandatory** pre-package CI step in `.github/workflows/release.yml` running `fairness_audit.py`, `run_lua_tests.mjs --limits-only`, `run_lua_tests.mjs`, and `package_addon.py --check --strict-budget --verify` before upload.
    *   **`BigWigsMods/packager@v2` `-d -z` / `-c` Caveat (If Strategy B Minified CurseForge Release Is Ever Enabled):** `BigWigsMods/packager@v2` (`release.sh`) checks out committed git `HEAD` by default and can ignore uncommitted working-tree edits! Any future switch to CI minification MUST dry-run verify with `args: -d -z` first; if `release.sh` ignores working-tree edits, stage output via `package_addon.py --out .release/OpenSummon` and invoke packager with `args: -c` (`Skip copying files into the package directory`), again dry-run verified with `-d` first.
    *   `scripts/deploy.ps1`: Works unchanged on readable `OpenSummon/`; add optional `-Packaged` switch and `-SourceDir` override (`dist\OpenSummon`) for testing packaged builds in-game.

### 6. Reused Mock Harness (`run_lua_tests.mjs` + `parity_v052b.mjs`)

Instead of duplicating the WoW API mock layer or building a redundant compiler checker:

1.  **`OPENSUMMON_ADDON_DIR` Override in `tests/run_lua_tests.mjs` (Line 14):** Resolve addon root from `process.env.OPENSUMMON_ADDON_DIR || path.resolve(__dirname, "..", "OpenSummon")`. The exact same `17/17` suite validates frozen `v0.5.2`, readable `OpenSummon/`, and minified `dist/OpenSummon/`.
2.  **Extend Subtest `17n` (No Duplicate Limit Checker):** Extend `17n` inside `tests/run_lua_tests.mjs` (plus optional `--limits-only` CLI flag so `package_addon.py --verify` invokes it cleanly) to assert across every `Proto` in all 20 `.toc` files (with POSIX path normalization on Windows):
    *   `p.locvars.length <= 200` AND exact `startpc`/`endpc` simultaneous `peakActive <= 200` (soft warn `> 160`)
    *   Non-`_ENV` Lua 5.1 upvalues `<= 60` (soft warn `> 45`)
    *   **`maxstacksize <= 250`** (soft warn `> 180`)
    *   **`envLocVars === 0`** (zero `_ENV` local declarations)
3.  **`tests/parity_v052b.mjs` Reusing `createLuaState()`:** Import/share `createLuaState()` from `tests/run_lua_tests.mjs` (zero duplicate WoW mocks!). Extract frozen `v0.5.2` on Windows reliably via `git show v0.5.2:OpenSummon/<relpath>` into a temp directory (`--baseline-ref v0.5.2` or `--baseline-dir <path>`, plus `--check-minified` and `--scenarios P0,P1,...`). Run deterministic scenarios `P0–P4` (fixed clock, seeded RNG, key-sorted canonical JSON diff, plus canonical sorted-set normalization for unordered `pairs()`-emitted cleanup batches such as `pendingInvites` expiry and pending channel leaves while keeping strict sequence equality on queue/protocol flows) across VM A (`v0.5.2`), VM B (readable `v0.5.2b`), and VM C (minified `dist/OpenSummon`).

## Alternatives Considered

### Alternative A: Mechanical Pretty-Printer Only (Auto-Formatter Without Renaming)

*   **Mechanism:** Run a Lua formatter on the 20 minified files to add newlines/indentation while keeping 1-letter locals and zero comments.
*   **Pros:** Fast execution; fixes `:1:` stack traces; keeps whitespace-stripped byte count unchanged.
*   **Cons:** Leaves `59,290` minified local/param bindings opaque; does nothing to relieve the `195` locals / `55–56` upvalues Lua 5.1 cliff; leaves zero domain comments.
*   **Reason for rejection:** Fails Issue `#8`'s core objective of making the codebase genuinely human-readable and maintainable for reviews and community contributions.

### Alternative B: Split the 20 Files into 40–60 Smaller Lua Modules

*   **Mechanism:** Split large files (`MainWindow.lua`, `WuberBridge.lua`, `Driver.lua`) into many smaller files and expand `OpenSummon.toc`.
*   **Pros:** Lowers per-file line counts naturally.
*   **Cons:** Alters `OpenSummon.toc` load topology, forces private helpers onto the global `OS` table, complicates 1:1 per-file rollback and differential parity against `v0.5.2`, and expands scope past a non-failure readability rewrite.
*   **Reason for rejection:** Un-hoisting minified pooling locals + `do...end`/IIFE/sub-builder scoping solves Lua 5.1 ceilings inside the existing 20 files with zero `.toc` churn; splitting `MainWindow.lua` can be evaluated separately in `v0.5.3+`.

### Alternative C: Drop the `614,400 B` Budget Entirely and Raise Raw Cap to `2 MiB`

*   **Mechanism:** Change `MAX_CODE_BYTES` in `tests/fairness_audit.py` from `600 * 1024` to `2048 * 1024` without a release-size check.
*   **Pros:** One-line edit; requires no `package_addon.py` minifier.
*   **Cons:** Removes the `600 KiB` (`614,400 B`) anti-bloat cap currently enforced by `tests/fairness_audit.py` (`MAX_CODE_BYTES`), allowing dead code or vendored bloat to grow unchecked behind comment headroom.
*   **Reason for rejection:** Dual-mode `fairness_audit.py` (`1,400 KiB` stripped source cap + `600 KiB` `--release-budget` cap via `package_addon.py`) preserves the exact `600 KiB` lean-addon guarantee while unlocking full readability.

### Alternative D: Author Readable Code in `src/` and Commit Generated Minified Output in `OpenSummon/`

*   **Mechanism:** Keep readable files in `src/` and overwrite minified `OpenSummon/*.lua` on every commit.
*   **Pros:** Keeps raw `OpenSummon/` `< 614,400 B` without changing `fairness_audit.py`.
*   **Cons:** Duplicates the codebase in git, creates noisy generated diffs on every PR, ships unreadable 1-line Lua to players/CurseForge reviewers (undermining open-source zero-VIP transparency), and invites drift if `OpenSummon/` is edited directly.
*   **Reason for rejection:** Readable source in `OpenSummon/` must be the single source of truth directly inspectable by players, CurseForge moderators, and contributors.

### Alternative E: Depend on an External npm/Node Lua Minifier (`luamin`) in `package_addon.py`

*   **Mechanism:** Shell out to a third-party npm minifier package.
*   **Pros:** Avoids writing a custom Lua 5.1 tokenizer/alpha-renamer.
*   **Cons:** Adds unmaintained third-party supply-chain risk with known Lua 5.1 edge-case bugs (`repeat..until`, nested long brackets, `Places.lua` `CATALOG` layout) and breaks OpenSummons' stdlib-only Python tooling policy.
*   **Reason for rejection:** A compact, auditable, stdlib-only Python 5-pass minifier verified by isomorphism proof, adversarial fixtures, and VM C Fengari parity is safer and self-contained.

## Risks & Mitigations

| Risk | Likelihood | Impact | Mitigation & Rollback |
|---|---|---|---|
| Rewritten file crosses Lua 5.1 `> 200` locals, `> 60` uv51, `> 250` stack, or `envLocVars > 0` | High if unguarded | Critical (fails WoW Forever load) | Un-hoist pooling locals + use `do...end`/IIFE scoping first; run extended `17n` after every single file. Rollback: `git checkout v0.5.2 -- OpenSummon/<file>`. |
| Unnecessary `State.*`/`Const.*` table-key wrappers push minified release `>= 614,400 B` or slow hot loops | Medium | High (blocks `--release-budget` or perf) | Lead with un-hoisting + scoping (0 table-key bloat); measure `package_addon.py --check --strict-budget`, `sf_bench.mjs` (`OVER_50MS=0`), and in-game `GetAddOnMemoryUsage("OpenSummon")` after Waves 1, 3, and 5. |
| Subtle behavioral drift during manual renaming (shadowing, `nil` vs `false`, dropped live test hook) | Medium | High (breaks zero-change contract) | Preserve Live Internal Test-Hook table verbatim; run 3-VM `parity_v052b.mjs` + `17/17` `run_lua_tests.mjs` + `v52_t1..t6` after every wave. Rollback single file via `git checkout v0.5.2 -- OpenSummon/<file>`. |
| Minifier bug in `scripts/package_addon.py` (`repeat..until`, `local x = x+1`, `---[[`, `CATALOG`/`P`) | Medium | High (corrupts minified build) | 1-to-1 binding-graph isomorphism proof + adversarial unit fixtures + VM C parity + post-minify `fairness_audit.py --release-budget`. Release ships Strategy A readable source so CurseForge is unaffected. |
| Readable Lua comment triggers raw static scan (`BANNED_*`, `:SetAlpha(0)`, `SetBackdrop(`, `table.unpack`) or breaks single-line `rawget/rawset(_G, ...)` | Medium | Low (immediate CI fail) | Documented in `CODING_STANDARDS.md`; caught immediately by `fairness_audit.py` and `17t-2`. Reword comment or keep `rawget/rawset` single-line. |
| `BigWigsMods/packager@v2` ignores working-tree edits if Strategy B is ever adopted | Low (Strategy A default) | Medium | Default Strategy A ships committed readable source directly; Strategy B requires `-d -z` dry-run and `.release/OpenSummon` + `-c` fallback. |
| Windows CRLF vs LF skews byte counts or `Places.lua` regex | Low | Medium | Enforce LF in `CODING_STANDARDS.md`; normalize `\r\n -> \n` across `.lua`, `.toc`, and `Bindings.xml` in `fairness_audit.py` and `package_addon.py`. |

**Rollback Procedure:** Each wave (Waves 0–5) lands in its own verified commit. Because `OS.*` exports, live hooks, `OpenSummonDB` (`schemaVersion = 2`), wire formats, and `.toc` topology stay identical, any individual file reverts via `git checkout v0.5.2 -- OpenSummon/<path>`, and the full release reverts cleanly to tag `v0.5.2` with zero SavedVariables migration risk.

## Non-Functional Requirements

*   **Security, Fairness & ToS Compliance:** Zero relaxation of [`FAIRNESS.md`](../../FAIRNESS.md) or [`tests/fairness_audit.py`](../../tests/fairness_audit.py). All policy, VIP, ToS, Lua 5.1, `Places.lua`, `Bindings.xml`, and `Media/` checks run identically on readable `OpenSummon/` and packaged `dist/OpenSummon/` with zero coupling to the minifier.
*   **Performance & Memory:** Preserve cached haystacks (`hv`/`hc`) in `OS.SmarterFilter`, hourly `TieHash` memoization, `AdapterHost.GetDrivers` caching, and frame/pin pooling. Required gates: solo `sf_bench.mjs` `OVER_50MS = 0` across `n = 50, 100, 200, 250` (cold & warm), plus in-game `GetAddOnMemoryUsage("OpenSummon")` comparison verifying no meaningful memory regression from readable structuring or `GETTABLE` lookups.
*   **Lua 5.1 VM Ceilings:** Every `Proto` across all 20 `.toc` files satisfies `p.locvars.length <= 200`, `peakActive <= 200`, `uv51 <= 60`, `maxstacksize <= 250`, and `envLocVars === 0` (soft targets `<= 160` locals, `<= 45` uv51).
*   **Code Budget:** Readable `OpenSummon/` stripped source `< 1,433,600 B` (`1,400 KiB`) and raw `< 2,097,152 B` (`2,048 KiB`); packaged minified `dist/OpenSummon/` `< 614,400 B` (`600 KiB`).

## Additional Resources

*   [`FAIRNESS.md`](../../FAIRNESS.md) — Zero-VIP contract, `FairSort` order, bridge policy.
*   [`docs/PROTOCOL.md`](../PROTOCOL.md) — `OPENSUM` v1 and `SUMUNION` v1 packet formats.
*   [`docs/ADAPTERS.md`](../ADAPTERS.md) — Adapter contract, dot-syntax `AdapterHost`, bridge rules *(optional cleanup: remove stale `muber` note during docs check)*.
*   [`docs/designs/v052_design.md`](v052_design.md) — Prerequisite `v0.5.2` specification.
*   [`tests/fairness_audit.py`](../../tests/fairness_audit.py), [`.github/workflows/release.yml`](../../.github/workflows/release.yml), [`.pkgmeta`](../../.pkgmeta), [`scripts/deploy.ps1`](../../scripts/deploy.ps1).

## Future Improvements

*   **Post-`v0.5.2b` `MainWindow.lua` decomposition (`v0.5.3+`):** Evaluate splitting `UI/MainWindow.lua` into tab/modal modules once readable source and 3-VM parity are established.
*   **Native `luac5.1 -p` CI cross-check:** Add an optional GitHub Actions check compiling all 20 files with a genuine Lua 5.1 binary alongside Fengari's extended `17n` check.
*   **Automated PR CI workflow (`.github/workflows/ci.yml`):** Run `fairness_audit.py`, `run_lua_tests.mjs` (`17/17` + `17n`), `package_addon.py --check --strict-budget --verify`, and `sf_bench.mjs` on every pull request.

--------------------------------------------------------------------------------

## Detailed Implementation Plan

### File Write-Allowlist

| Action | Files |
|---|---|
| **Create** | `docs/CODING_STANDARDS.md`, `scripts/package_addon.py`, `tests/parity_v052b.mjs`, `tests/test_package_addon.py` (adversarial minifier unit fixtures) |
| **Modify (Wave 0 Tooling)** | `tests/fairness_audit.py`, `tests/run_lua_tests.mjs` (`OPENSUMMON_ADDON_DIR` + extended `17n` only; **0 behavioral test assertion changes**), `.pkgmeta` (add `dist` to `ignore:`), `.gitignore` (add `dist/`), `scripts/deploy.ps1` (`-Packaged`, `-SourceDir`), `.github/workflows/release.yml` (**mandatory** pre-package audit & test gate) |
| **Modify (Waves 1–5 Source)** | All 20 `.lua` files listed in `OpenSummon/OpenSummon.toc` (readable rewrite, 0 behavior change) |
| **Read-Only / Byte-Identical** | `OpenSummon/OpenSummon.toc`, `OpenSummon/Bindings.xml`, `OpenSummon/Media/logo64.tga`, `OpenSummon/Media/pin_drop.tga`, `v52_t1..t6` suites |

### Wave 0: Standards, Decoupled Audit Gate, Packager & Reused Parity Harness

*(Precondition: `v0.5.2` committed & tagged `v0.5.2`, `run_lua_tests.mjs` aligned to `"0.5.2"` and passing `17/17`.)*

1.  **Create [`docs/CODING_STANDARDS.md`](../CODING_STANDARDS.md):** Link `FAIRNESS.md`/`PROTOCOL.md`/`ADAPTERS.md`; document MIT clean-room attribution (`OrganicCarrots`), zero GPL-3.0, Lua 5.1 syntax/stdlib rules, `table.unpack` & raw-comment scan pitfalls, single-line `rawget/rawset(_G, ...)`, `Places.lua` `CATALOG` layout, un-hoisting-first scoping hierarchy, unified soft caps (`<= 160` locals, `<= 45` uv51, `<= 250` stack, `envLocVars === 0`), live internal hooks, and Local vs CI enforcement matrix.
2.  **Modify [`tests/fairness_audit.py`](../../tests/fairness_audit.py):** Keep 100% standalone (0 `scripts` imports). Add `--root`, `--mode source|release|auto`, `--release-budget`. Implement built-in Lua 5.1 comment/whitespace stripper for source mode (`MAX_STRIPPED_SOURCE_BYTES = 1400 * 1024`, `MAX_RAW_SOURCE_BYTES = 2048 * 1024`) and release mode (`MAX_RELEASE_CODE_BYTES = 600 * 1024`). Normalize `\r\n -> \n` on `.lua`, `OpenSummon.toc`, and `Bindings.xml`. Fix `check_places_collisions()` to strip comments and count `total_p_calls` using `keep_strings=False`. Verify 0 relaxation on all policy/VIP/ToS/Lua 5.1/Bindings/Media checks.
3.  **Create [`scripts/package_addon.py`](../../scripts/package_addon.py) + `tests/test_package_addon.py`:** Implement the 5-pass stdlib-only Lua 5.1 minifier (lexer strip, interference-graph alpha-renaming + isomorphism proof, headroom-gated pooling `maxLoc<=170, maxUps<=45` with rollback, bare-call paren strip skipping `load`/`P(...)`, re-color), explicit Lua 5.1 scoping edge cases (`local x = x+1`, `local function`, `repeat..until`, `for`, `---[[`, `- -x`, `\n(`, explicit/implicit `self`, `preserve_names`), deterministic 24-entry ZIP builder (`<stage-dir>/OpenSummon/`), and `--verify` invoking extended `17n` + `fairness_audit.py --root <out> --release-budget`.
4.  **Modify [`tests/run_lua_tests.mjs`](../../tests/run_lua_tests.mjs):** Add `OPENSUMMON_ADDON_DIR` env override at line 14; extend `17n` with `startpc`/`endpc` peak active locals `<= 200`, `maxstacksize <= 250`, `envLocVars === 0`, POSIX path normalization, and optional `--limits-only` CLI flag; export/share `createLuaState()` bootstrap for `parity_v052b.mjs`.
5.  **Create [`tests/parity_v052b.mjs`](../../tests/parity_v052b.mjs):** Reuse `createLuaState()` from `run_lua_tests.mjs`. Support `--baseline-ref v0.5.2`, `--baseline-dir <path>`, `--check-minified`, and `--scenarios P0,P1,P2,P3,P4`. Extract frozen `v0.5.2` on Windows safely via `git show v0.5.2:OpenSummon/<relpath>` into a temp dir. Diff API surface, wire TX logs, `OS.Emit` streams, cast-button macros, and canonical key-sorted `OpenSummonDB` JSON across VM A, VM B, and VM C. Self-test on untouched `v0.5.2` before Wave 1.
6.  **Update [`.pkgmeta`](../../.pkgmeta), `.gitignore`, [`scripts/deploy.ps1`](../../scripts/deploy.ps1) & [`.github/workflows/release.yml`](../../.github/workflows/release.yml):** Add `dist` to `.pkgmeta` `ignore:` and `dist/` to `.gitignore`; add `-Packaged` / `-SourceDir` to `deploy.ps1`; add a **mandatory** pre-package audit & test job/step in `release.yml` (`fairness_audit.py`, `run_lua_tests.mjs --limits-only`, `run_lua_tests.mjs`, `package_addon.py --check --strict-budget --verify`) keeping Strategy A (`BigWigsMods/packager@v2` shipping readable source).

### Wave 1: Core Layer (5 Files, `97,243 B` Pre-Trim Baseline)

Order: `Core/Blocklist.lua` -> `Core/FairSort.lua` -> `Core/Places.lua` -> `Core/TestMode.lua` -> `Core/Init.lua`.

*   **`Core/Blocklist.lua` (`2,279 B`, `0` events):** Pilot file; preserve `OS.Block` (`Add/Remove/Get/IsBlocked/List/Count`), crew protection, dual-key lookup, and event emissions.
*   **`Core/FairSort.lua` (`7,689 B`, `0` events):** Preserve `TieHash`, `StateRank`, `IsLetDownActive`, `QuickRidePrice`, `SortLocations`, `ShouldReplace`, `Merge` (incl. `v0.5.2` Fix 4), and 9-field `Sort` comparator. Keep inner-loop locals for `sf_bench.mjs`.
*   **`Core/Places.lua` (`17,380 B`, `0` events):** Format `CATALOG` (column-0 closing `}`, double-quoted 5-arg `P(...)`, zero comments inside `P(...)`), coordinates, token normalization, and `_zoneStrip`/`aliases` fields.
*   **`Core/TestMode.lua` (`14,425 B`, `1` event):** Preserve `OnRiderBook` 3-parameter signature, sandbox timers, synthetic fixtures (0 collisions with `BANNED_NAMES`), and `v0.5.2` `lastCompletedSum`/`lastCompletedMss` teardown cleanup.
*   **`Core/Init.lua` (`55,470 B`, `10` WoW events, `180/166` locals, `26` uv51):** Un-hoist pooling locals and group independent subsystems (defaults/`EnsureDB`, event bus, secret helpers, money/templates, channels/`ChannelOutbox`, audio/focus sound, ruleset learning, `driverLog` & stats import) in `do...end` scopes to drop `locvars` to `<= 140`. Keep single-line `rawget(_G, "ChatFrame" .. ...)`, sole `SwapChatChannelsByChannelIndex` site, `OS.VERSION = "0.5.2"`, `schemaVersion = 2`, and all live `OS._*` fields.
*   **Wave 1 Gate:** `fairness_audit.py` + extended `17n` + `run_lua_tests.mjs` (`17/17`) + `v52_t1..t6` + `parity_v052b.mjs --scenarios P0,P1 --check-minified` + `sf_bench.mjs` (`OVER_50MS = 0`).

### Wave 2: Self-Contained Adapters (5 Files, `55,566 B` Pre-Trim Baseline)

Order: `Adapters/ExternalStubs.lua` -> `Adapters/WyftBridge.lua` -> `Adapters/PublicChat.lua` -> `Adapters/SummonersUnion.lua` -> `Adapters/Native.lua`.

*   **`Adapters/ExternalStubs.lua` (`239 B`, `0` events) & `Adapters/WyftBridge.lua` (`363 B`, `0` events):** Clean multi-line formatting preserving registration order and `wyft` config.
*   **`Adapters/PublicChat.lua` (`11,765 B`, `3` WoW events: `CHAT_MSG_CHANNEL`, `CHAT_MSG_SAY`, `CHAT_MSG_YELL` — never `CHAT_MSG_WHISPER`):** Preserve actual filter tables (`K/M/N/O/E`), money parser, sole `SendChatMessage` call site, `SendWhisperSafe`, `OpenWhisper`, `PostAd`/`PostServicesAd`/`PostGeneralAd`, `TryWhisperBack`, and dot-syntax `host.ReportDriver`.
*   **`Adapters/SummonersUnion.lua` (`18,463 B`, `15` WoW events, `55` uv51):** Un-hoist pooling locals and group the 16 mutable state locals into one compact `state` table to drop `HandleMessage` from `55` to `<= 39` uv51. Keep comments free of `SUMUNION_FORBIDDEN_PATTERNS`.
*   **`Adapters/Native.lua` (`24,736 B`, `9` WoW events, `55` uv51):** Split `HandleMessage` into per-packet sub-handlers (`HandleBeaconD`, `HandlePingQ`, `HandleWhisperRide`) and un-hoist literals to drop `HandleMessage` from `55` to `<= 35` uv51. Preserve **19-field (`21`-token)** `D` beacon codec, `Q` `0.5..2.5s` jitter, `T` probe, `W` bounty, and `v0.5.2` Fix 3 recovery.
*   **Wave 2 Gate:** `fairness_audit.py` + extended `17n` + `run_lua_tests.mjs` (`17/17`) + `v52_t1..t6` + `parity_v052b.mjs --scenarios P0,P1,P2 --check-minified`.

### Wave 3: Engine Layer (3 Files, `161,606 B` Pre-Trim Baseline)

Order: `Engine/AdapterHost.lua` -> `Engine/Rider.lua` -> `Engine/Driver.lua`.

*   **`Engine/AdapterHost.lua` (`36,345 B`, `2` events, `43` uv51):** Un-hoist pooled string literals (dropping `ConnectionHealth` from `43` to `<= 25` uv51); preserve all 40 exports, `isMageScroll` handling, `v0.5.2` `GetDrivers(dest, includeAll, objective)` & `HOST-BUG-01` fix, and exact **`hv`/`hc` upvalues** inside `OS.SmarterFilter`.
*   **`Engine/Rider.lua` (`57,873 B`, `28` events, `182/166` locals, `55` uv51):** Un-hoist pooling/numeric locals, move single-caller helpers inside callers, and scope event handler blocks via `do...end` to drop `locvars <= 135` and `RIDE_EVENT <= 40` uv51. Preserve all 26 methods, `_atTimer`/`_as`/`_es`, `paidQrPrice`, and `OpenTradeWithDriver` fix.
*   **`Engine/Driver.lua` (`67,388 B`, `36` WoW events, `195/185` locals, `56` uv51):** Un-hoist pooling/shadowed locals, split `NextButtonPlan` and `HandleRideRequest` helpers, and scope event blocks in `do...end` to drop `locvars <= 145` and `uv51 <= 42`. Preserve all `v0.5.2` features (`CanInvite()`, `TipInfo`, `BuildThanksText`, `ThankCompleted`, canonical completion record, copper-delta stats) and live hooks (`_bgKick`, `_atAsked`, `_IsBgFree`, `_PumpBgFree`, `ScanRoster`). Never mention banned ToS API names in comments.
*   **Wave 3 Gate:** `fairness_audit.py` + extended `17n` + `run_lua_tests.mjs` (`17/17`) + `v52_t1..t6` + `parity_v052b.mjs --scenarios P0,P1,P2,P3 --check-minified` + `sf_bench.mjs` (`OVER_50MS = 0`).

### Wave 4: Wuber Bridge & Standalone UI Modules (6 Files, `170,352 B` Pre-Trim Baseline)

Order: `Adapters/WuberBridge.lua` -> `UI/Theme.lua` -> `UI/StepBar.lua` -> `UI/MinimapButton.lua` -> `UI/WorldMapPins.lua` -> `UI/QuickBookMenu.lua`.

*   **`Adapters/WuberBridge.lua` (`69,105 B`, `12 + 3` WoW events, `56` uv51):** Note instance state already resides in `local g` (rename to `local s`); drop `HandleMessage` from `56` to `<= 38` uv51 by un-hoisting constant/stdlib pooling locals and splitting `HandleMessage` packet kinds into helper functions on existing helper table `A`. Preserve `16/min` whisper-discovery cap (`17s-3a`), `wb._wd`, `wb.{L,M,R}`, `OS._wuberScan.{a,b,c,f,l,p,x,s,t}`, VIP stripping, `v0.5.2` Fix 2 `IsConflictLoaded()`, and comment-safety against raw banned-name scans.
*   **`UI/Theme.lua` (`17,557 B`, `0` events, 23 exported keys), `UI/StepBar.lua` (`9,712 B`, `0` events), `UI/MinimapButton.lua` (`7,684 B`, `1` event):** Clean readable rewrite preserving `IsClassic()`, `_os*` hooks, B-52 `_osAnimDriver`, and zero `:SetAlpha(0)`.
*   **`UI/WorldMapPins.lua` (`33,591 B`, `2` events, 4 singletons + 64 pooled pins):** Preserve `17t-2` raw-text ban (neither code nor comments may contain `:SetAlpha(0)` or `SetBackdrop(`).
*   **`UI/QuickBookMenu.lua` (`32,703 B`, `0` events, `55` uv51):** Un-hoist `Build` strings and use `do...end`/sub-builder scoping to drop `Build` from `55` to `<= 38` uv51; preserve `MainWindow.Helpers` consumption and `NewMockTexture` compatibility (no `SetAllPoints` on textures).
*   **Wave 4 Gate:** `fairness_audit.py` + extended `17n` + `run_lua_tests.mjs` (`17/17`, incl. `17t-2`) + `v52_t1..t6` + `parity_v052b.mjs --scenarios P0,P1,P2,P3,P4 --check-minified`.

### Wave 5: `UI/MainWindow.lua` & Final Release Verification (1 File, `127,777 B` Pre-Trim Baseline)

*   **`UI/MainWindow.lua` (`7` WoW events, `195` locals, `55` uv51 baseline):** Un-hoist the 68 pooled string/font/anchor locals and eliminate the 42 shadowed declarations using `do...end` blocks + per-modal IIFEs (`Messages`, `Competition`, `Channels`, `Reach`, `Sounds`, `Import`, `ResetStats`, `Resize`, `Stats`), keeping all public `OS.MainWindow.*` keys, `UI.Helpers.*`, `UI.panels.*`, Statistics tab, Split HUD, bindings, single-line `rawget/rawset(_G, ...)`, `_os*` hooks, and all `v0.5.2` UI intact (`<= 140` locals, `<= 40` uv51).

### Verification Gates (Final Release Matrix)

1.  **Gate 1 — Standalone Policy & Dual-Mode Budget Audit:**
    *   `python tests/fairness_audit.py` (source mode: `stripped < 1,400 KiB`, `raw < 2,048 KiB`, `0` violations).
    *   `python scripts/package_addon.py --out dist/OpenSummon --strict-budget --verify` + `python tests/fairness_audit.py --root dist/OpenSummon --release-budget` (`release < 614,400 B`, `0` violations).
    *   `python -m unittest tests/test_package_addon.py` (adversarial Lua 5.1 minifier fixtures PASS).
2.  **Gate 2 — Extended Lua 5.1 Ceilings (`17n`):**
    *   `node tests/run_lua_tests.mjs --limits-only` on BOTH `OpenSummon/` and `OPENSUMMON_ADDON_DIR=dist/OpenSummon`: `locvars <= 200`, `peakActive <= 200`, `uv51 <= 60`, `maxstacksize <= 250`, `envLocVars === 0` across all 20 files.
3.  **Gate 3 — Full Core & Feature Suites (Readable & Packaged):**
    *   `node tests/run_lua_tests.mjs` (`17/17` PASS) AND `OPENSUMMON_ADDON_DIR=dist/OpenSummon node tests/run_lua_tests.mjs` (`17/17` PASS).
    *   Run all 6 `v52_t1..t6` suites unmodified on both `OpenSummon/` and `dist/OpenSummon/` (exact paths: `tests/v52_t*.mjs` if promoted, else scratch path from `v052_design.md`).
4.  **Gate 4 — 3-VM Side-by-Side Differential Parity:**
    *   `node tests/parity_v052b.mjs --baseline-ref v0.5.2 --check-minified` -> Exit `0`, `0` diffs across VM A (`v0.5.2`), VM B (readable `v0.5.2b`), and VM C (`dist/OpenSummon`) across `P0–P4`.
5.  **Gate 5 — Performance & Memory Verification:**
    *   Solo `sf_bench.mjs` -> Exit `0`, `OVER_50MS = 0` on both `OpenSummon/` and `dist/OpenSummon/`.
    *   Byte-identical SHA-256 on `OpenSummon.toc`, `Bindings.xml`, `Media/logo64.tga`, `Media/pin_drop.tga`.
6.  **Gate 6 — Deterministic Packaging & Local WoW Forever Deploy:**
    *   `python scripts/package_addon.py --skip-minify --zip dist/OpenSummon-0.5.2-readable.zip --verify` & `--zip dist/OpenSummon-0.5.2-min.zip --strict-budget --verify` (24 entries matching `.pkgmeta`).
    *   `scripts/deploy.ps1` (readable) and `scripts/deploy.ps1 -Packaged` (`dist\OpenSummon`) -> owner in-game `/reload` check: `0` Lua errors, verify `/os status`, `/os fairness`, `/os testmode`, keybinds, and `GetAddOnMemoryUsage("OpenSummon")`.
