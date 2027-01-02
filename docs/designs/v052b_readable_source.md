# OpenSummons v0.5.2b — Readable Source Rewrite & Clean-Room Packaging (Issue #8)

*   **Author:** JustBenji
*   **Status:** Implemented over `refs/tags/v0.5.2` @ `bea2d73` (Waves 0–5 + `opt-w0-pkg2` `336a548` + Loop 1 `51c02b8` + Loop 2 fixes landed; Loop 2 complete, Loop 3 pending)
*   **Date:** 2027-01-02

--------------------------------------------------------------------------------

## Overview

Prior to `v0.5.2b`, OpenSummons shipped all 20 Lua files inside [`OpenSummon/OpenSummon.toc`](../../OpenSummon/OpenSummon.toc) in single-line minified form with single-letter local variable names and zero comments. That layout was adopted solely to stay under the `614,400 B` (`600 KiB`) raw file-size cap in [`tests/fairness_audit.py`](../../tests/fairness_audit.py) (`MAX_CODE_BYTES`), where the pre-trim `v0.5.2` working tree sat at `613,815 B` (`585 B` headroom) and the frozen `refs/tags/v0.5.2` (`bea2d73`) tag measured `604,726 B` total code (`603,455 B` Lua + `800 B` `.toc` + `471 B` `Bindings.xml`). At Loop 2 (over `51c02b8`), the readable source measures `1,253,234 B` raw (`957,326 B` stripped) and packages to `606,792 B` minified (`7,608 B` headroom under `614,400 B`).

`v0.5.2b` (Issue `#8`) replaces all 20 minified `.lua` files with formatted, commented, readable Lua 5.1 source code while preserving exact frozen `v0.5.2` runtime behavior ("non-failure" rewrite; `OS.VERSION` and `OpenSummon.toc` stay at `"0.5.2"`). To make readable source sustainable without weakening zero-VIP or anti-bloat guarantees, this change introduces:

1.  [`docs/CODING_STANDARDS.md`](../CODING_STANDARDS.md) defining OpenSummons Lua 5.1, WoW Forever (`Interface: 16001`), module-boundary, SavedVariables, secret-value, clean-room MIT, and audit-safe commenting rules (linking [`FAIRNESS.md`](../../FAIRNESS.md), [`docs/PROTOCOL.md`](../PROTOCOL.md), and [`docs/ADAPTERS.md`](../ADAPTERS.md) as single authorities rather than duplicating rules).
2.  A wave-ordered rewrite of all 20 TOC-listed Lua files that keeps every exported API, live internal test hook, wire format, WoW event contract, and `OpenSummonDB` (`schemaVersion = 2`) key unchanged while pulling high-risk files back from Lua 5.1 local (`200`) and upvalue (`60`) ceilings by **leading with un-hoisting minified pooling locals + `do...end` / IIFE / sub-builder scoping** (avoiding unnecessary `State.*`/`Const.*` table-key bloat).
3.  A standalone, decoupled update to [`tests/fairness_audit.py`](../../tests/fairness_audit.py) (`Python >= 3.10`, `--root`, `--mode source|release|auto`, `--release-budget`) keeping ALL policy, VIP, ToS, Lua 5.1, TOC, `Places.lua`, `Bindings.xml`, and `Media/` checks intact (plus Wave 0 & Loop 2 security/lexical hardenings) and decoupled from any minifier, enforcing `MAX_STRIPPED_SOURCE_BYTES = 1400 * 1024` (`1,433,600 B`) on readable source and `MAX_RELEASE_CODE_BYTES = 600 * 1024` (`614,400 B`) on packaged release builds.
4.  [`scripts/package_addon.py`](../../scripts/package_addon.py), a clean-room stdlib-only Python packager and optional multi-pass Lua 5.1 minifier (`opt-w0-pkg2` + Loop 2 Pass 4 `loc_budget` cap: Passes `1`, `2d`, `2c`, `2`, `2b`, `2c`, `4`, `3`, `2c`, `5` + Fengari verification) producing deterministic `dist/OpenSummon` directories and ZIP archives compatible with [`BigWigsMods/packager@v2`](../../.github/workflows/release.yml) and [`.pkgmeta`](../../.pkgmeta).
5.  A side-by-side Fengari differential parity harness (`tests/parity_v052b.mjs`) that **reuses** `tests/run_lua_tests.mjs`'s `createLuaState()` WoW mock layer (`OPENSUMMON_ADDON_DIR` env override) and extended subtest `17n` (`maxstacksize <= 250`, `envLocVars === 0`, `startpc`/`endpc` peak active locals) to prove frozen `refs/tags/v0.5.2`, readable `v0.5.2b`, and minified `v0.5.2b` behave identically across every module, all `17/17` suites, local/scratch probes (`v52_t1..t6`, `sf_bench.mjs` `OVER_50MS = 0`), and real C Lua 5.1 (`lupa.lua51` via Python `3.11.9` at `C:\Users\Fernando-PC\AppData\Local\Programs\Python\Python311\python.exe`, Loop 2 `40/40` PASS: `20/20` readable + `20/20` `dist/`).

### Wave 0 Preconditions (Completed at `refs/tags/v0.5.2` @ `bea2d73`)

`v0.5.2b` did **not** begin until `v0.5.2` ([v052_design.md](v052_design.md)) was finished and frozen:

1.  **Complete `v0.5.2` & align `tests/run_lua_tests.mjs` to `OS.VERSION = "0.5.2"` (Done):** Finished `#27`, `#20`, `#21`, `#23`, lossless trims, and updated `tests/run_lua_tests.mjs` (`15f:4008`, `17s-2:8336-8356`, `17u-19:11055-11109`, `17t-3`, `17u-12`, `17v-1`, `17v-2`, `17x-2`, `17y-1b`) so `node tests/run_lua_tests.mjs` passes `17/17` unmodified on `v0.5.2`.
2.  **Commit and tag `v0.5.2` locally (`refs/tags/v0.5.2` @ `bea2d73`, Done):** Created the immutable git reference required by `tests/parity_v052b.mjs --baseline-ref refs/tags/v0.5.2` and per-file rollback (`git checkout refs/tags/v0.5.2 -- OpenSummon/<path>`).
3.  **Baseline reconciliation:** The pre-feature `v0.5.2` working tree over `406c7df` measured `613,815 B`. Frozen `refs/tags/v0.5.2` (`bea2d73`) measured `604,726 B` code (`603,455 B` Lua + `800 B` `.toc` + `471 B` `Bindings.xml`) and is reconciled alongside Loop 2 readable and minified (`opt-w0-pkg2` + Pass 4 `loc_budget` cap) metrics in §3 below.

## The Problem

Four measured constraints made the minified repository unsustainable for maintenance and open-source collaboration:

1.  **Unreviewable single-line diffs and broken stack traces:** Prior to `v0.5.2b`, nineteen of the 20 `.lua` files placed all code on line 1 (up to `139,690 B` on a single line in `UI/MainWindow.lua` at `refs/tags/v0.5.2`, `127,777 B` pre-feature). Historically at `v0.5.1` (`406c7df`), only `Core/Places.lua` spanned multiple lines (`58` `\n`s / `59`-line baseline in editors counting trailing LF) so `CATALOG` stayed inspectable; by frozen `refs/tags/v0.5.2` (`bea2d73`), `Core/Places.lua` had already been compacted to `2` lines (`CATALOG` on line 1, `\n}` on line 2), so all `20/20` `.lua` files at `bea2d73` were `1–2` lines (`check_places_collisions()` in [`tests/fairness_audit.py`](../../tests/fairness_audit.py) now parses `CATALOG` via `tokenize_lua51()` brace-depth matching rather than a regex `\n}`). Every PR generated unreadable diffs, `git blame` collapsed entire modules to line 1, and every WoW Lua error reported `:1:` instead of a real line number.
2.  **Raw byte cap forced minification (`585 B` pre-trim / `9,674 B` tag headroom):** [`tests/fairness_audit.py`](../../tests/fairness_audit.py) enforced `MAX_CODE_BYTES = 600 * 1024` (`614,400 B`) against raw on-disk UTF-8 file sizes (`613,815 B` pre-feature; `604,726 B` at `refs/tags/v0.5.2` = `OpenSummon.toc` `800 B` + `Bindings.xml` `471 B` + 20 `.lua` files `603,455 B`). Adding comments, newlines, or descriptive variable names immediately failed the audit.
3.  **Stripping comments and whitespace alone cannot fit `600 KiB` (forecast & measured):** Across the 20 pre-rewrite Lua files, `59,290` local/parameter binding occurrences averaged `1.08` chars (`63,796` chars total; `63,177` 1–2 char identifier tokens across `79,498` total identifiers). Pre-rewrite forecasts projected `1.3–1.7 MiB` raw source and `1.05–1.20 MiB` stripped source:
    *   **Pre-rewrite forecast:** `1.3–1.7 MiB` raw / `1.05–1.20 MiB` stripped.
    *   **Measured readable source (Loop 2):** **`1,253,234 B` (`1,223.9 KiB`) raw code** (`1,251,963 B` Lua) and **`957,326 B` (`934.9 KiB`) stripped code** (`956,055 B` Lua) — still well above `600 KiB`!
    Therefore, `fairness_audit.py` enforces a realistic stripped-source anti-bloat cap (`1,400 KiB`) on readable `OpenSummon/` while enforcing the historical `< 600 KiB` (`614,400 B`) release-artifact cap via `--release-budget` on `scripts/package_addon.py` output (`606,792 B` at Loop 2, `7,608 B` headroom).
4.  **Lua 5.1 ceilings sat 5–6 upvalues from load-time failure at `refs/tags/v0.5.2`, and Fengari alone does not catch `> 60` upvalues:** WoW Forever (`Interface: 16001`) embeds Lua 5.1 (`<= 200` simultaneous active locals `nactvar`, `<= 60` upvalues per closure, `<= 250` `maxstacksize`). Node's `fengari` `^0.1.5` runs Lua 5.3 (`MAXUPVAL = 255` and adds a synthetic `_ENV` upvalue when globals are referenced). Reconciled `--limits-only` measurements on frozen `refs/tags/v0.5.2` (`bea2d73`, excluding `_ENV`):
    *   `Engine/Rider.lua`: `185` `locvars` / `167` peak active, **`55/60` uv51**.
    *   `Adapters/Native.lua`: `141` `locvars` / `137` peak active, **`55/60` uv51**.
    *   `Adapters/SummonersUnion.lua`: `136` `locvars` / `136` peak active, **`55/60` uv51**.
    *   `Engine/Driver.lua`: `158` `locvars` / `139` peak active, **`54/60` uv51** (`maxstack = 142`).
    *   `Adapters/WuberBridge.lua`: `131` `locvars` / `127` peak active, **`54/60` uv51**.
    *   `UI/QuickBookMenu.lua`: `124` `locvars` / `119` peak active, **`54/60` uv51**.
    *   `Engine/AdapterHost.lua`: `130` `locvars` / `125` peak active, `48/60` uv51.
    *   `UI/MainWindow.lua`: `126` `locvars` / `89` peak active, `42/60` uv51 (`maxstack = 93`).
    *   `Core/Init.lua`: `108` `locvars` / `80` peak active, `37/60` uv51.
    *   **Measured Loop 2 readable peaks:** `locvars <= 134`, `peakActive <= 119`, `uv51 <= 37`, `maxstack <= 122`, `envLocVars === 0` (`0` `17n` warnings across all 20 files), independently confirmed on real PUC-Rio C Lua 5.1 (`lupa.lua51` via Python `3.11.9` at `C:\Users\Fernando-PC\AppData\Local\Programs\Python\Python311\python.exe`, Loop 2 `#2568` & `#2581`: `40/40` PASS across `20/20` readable + `20/20` `dist/` minified files, `1,894` `Proto`s each, `0` diffs vs Fengari on `upsList`/`maxLoc`/`maxLocVars`; C51 `dist/` peaks `loc=178 <= 200`, `lv=190 <= 195`, `uv=55 <= 60`, `stk=181 <= 250`, `k=455`, with `MainWindow.lua` `146/190/55/150/331`; `dist/` `17n` `warnings=14`).
    *(Note: Fengari `p.locvars.length` counts total declared locals in a proto, whereas C Lua 5.1 enforces `nactvar <= 200` simultaneous live locals; subtest `17n` enforces BOTH `p.locvars.length <= 200` and simultaneous `startpc`/`endpc` peak `<= 200` for safety.)*

## Goals

*   **Readable repository source across all 20 files:** Every file in [`OpenSummon/OpenSummon.toc`](../../OpenSummon/OpenSummon.toc) uses 2-space indentation, LF-only line endings (`0` CR), descriptive identifiers, section banners, and concise domain comments explaining *why*.
*   **Zero behavioral change from frozen `v0.5.2`:** Keep `OS.VERSION = "0.5.2"`, `## Version: 0.5.2`, `schemaVersion = 2`, every exported `OS.*` symbol, every live internal test hook, every wire format, every WoW event handler, `Bindings.xml`, `Media/*.tga`, and all `v0.5.2` features (`#27`, `#20`, `#21`, `#23`, MageSS leader gate, Wuber coexistence fixes) unchanged.
*   **Verifiable 3-VM differential parity:** Prove identical behavior across frozen `refs/tags/v0.5.2`, readable `v0.5.2b`, and minified `v0.5.2b` by reusing `tests/run_lua_tests.mjs` (`OPENSUMMON_ADDON_DIR`, `17/17` suites), running `tests/parity_v052b.mjs`, cross-checking real C Lua 5.1 (`lupa.lua51`, `40/40` PASS), running local/scratch probes (`v52_t1..t6` and `sf_bench.mjs` `OVER_50MS = 0`), and verifying in-game `GetAddOnMemoryUsage("OpenSummon")`.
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

*   **Release artifact format (formerly Q1 — Resolved: Strategy A):** Tagged releases via [`.github/workflows/release.yml`](../../.github/workflows/release.yml) (`BigWigsMods/packager@v2`) ship readable source directly from `OpenSummon/` (standard for CurseForge review, player auditability, and DEFLATE compression), while a mandatory pre-package `verify` job runs `fairness_audit.py` (source mode), `run_lua_tests.mjs --limits-only`, `run_lua_tests.mjs` (readable `17/17`), `python3 -m unittest tests/test_package_addon.py`, and `package_addon.py --check --strict-budget --verify` (`< 600 KiB` release verification). The `BigWigsMods/packager@v2` `-d -z` / `-c` working-tree caveat for optional Strategy B is documented below if minified CurseForge zips are ever desired later.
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
*   **When:** The maintainer runs `fairness_audit.py`, `package_addon.py --out dist/OpenSummon --strict-budget --verify`, `fairness_audit.py --root dist/OpenSummon --release-budget`, `run_lua_tests.mjs` (both default and `OPENSUMMON_ADDON_DIR=dist/OpenSummon`), `parity_v052b.mjs --baseline-ref refs/tags/v0.5.2 --check-minified`, real C Lua 5.1 `lupa.lua51` verification, and local/scratch probes (`v52_t1..t6`, `sf_bench.mjs`).
*   **Then:** Every gate exits `0`, VM A (`v0.5.2`), VM B (readable `v0.5.2b`), and VM C (minified `dist/OpenSummon`) produce identical outputs/wire traces/`OpenSummonDB` JSON, release code stays `< 614,400 B`, `OVER_50MS = 0`, and `dist/` stays ignored by git and `.pkgmeta`.

## Technical Plan (Architecture)

```text
                       v0.5.2b Architecture & Verification Flow
                       ========================================

  [Wave 0 Precondition (Done): refs/tags/v0.5.2 @ bea2d73, run_lua_tests 17/17]
               |
               v
  [docs/CODING_STANDARDS.md]   (Links FAIRNESS/PROTOCOL/ADAPTERS; Lua 5.1 & audit rules)
               |
               v
  [OpenSummon/ — 20 Readable .lua Files + .toc + Bindings.xml + Media/*.tga]
      |                    |                              |                    |
      |                    v                              v                    v
      |   [tests/fairness_audit.py (STANDALONE)]   [scripts/package_addon.py] [scripts/deploy.ps1]
      |    - Python >= 3.10, 0 scripts/ imports     - Multi-pass (1,2d,2c,2,   - 350-line rewrite:
      |    - tokenize_lua51, BOM/reparse/ToS/VIP      2b,2c,4,3,2c,5) + P4       containment, 8.3
      |    - --mode source: stripped < 1400 KiB       loc_budget cap + guards    Resolve-CanonicalPath,
      |    - --release-budget: raw < 600 KiB        - --verify: source w/        ReparsePoint, 36x
      |                                               --skip-minify, else rel    -LiteralPath, -Packaged
      +--------------------+--------------+---------------+
                                          v
          [tests/run_lua_tests.mjs (OPENSUMMON_ADDON_DIR + extended 17n)]
           - Shared createLuaState() WoW mock layer (0 duplicate mocks!)
           - 17n checks: locvars<=200, peakActive<=200, uv51<=60, maxstack<=250, envLocVars===0
           - 17/17 suites run identically on OpenSummon/ AND dist/OpenSummon/
                                          |
                                          v
          [tests/parity_v052b.mjs — Reuses run_lua_tests.mjs createLuaState()]
           - VM A: git show refs/tags/v0.5.2:OpenSummon/* (Windows-safe temp extraction)
           - VM B: Working OpenSummon/ (readable v0.5.2b)
           - VM C: dist/OpenSummon/ (package_addon.py minified output)
           - Canonical key-sorted JSON diff: API, Wire TX, OS.Emit, Macros, OpenSummonDB
                                          |
                                          v
          [CI (release.yml verify): fairness + 17n + 17/17 + unittest + package_addon --check --verify]
          [Local/Release & Scratch: dist/ 17/17 + parity + C Lua 5.1 lupa.lua51 (40/40) + v52_t1..t6 + sf_bench]
```

### 1. `docs/CODING_STANDARDS.md`

A concise engineering standard covering OpenSummons rules while **linking** [`FAIRNESS.md`](../../FAIRNESS.md), [`docs/PROTOCOL.md`](../PROTOCOL.md), and [`docs/ADAPTERS.md`](../ADAPTERS.md) as single authorities (zero duplicated protocol/fairness prose):

*   **Clean-Room Licensing & Attribution:** MIT licensed clean-room implementation (`OrganicCarrots` / OpenSummons attribution preserved); **zero GPL-3.0 code copying** from third-party addons.
*   **Lua 5.1 & WoW Forever (`Interface: 16001`) Rules:**
    *   Strict Lua 5.1 syntax/stdlib only. Forbidden constructs checked by `fairness_audit.py` / `package_addon.py`: `goto`, `::label::`, `//`, `<<`, `>>`, `&`, `|`, unary `~`, `;;` empty statements, Lua 5.2+ hex floats (`0x1.8`, `0x.8`, `0x1.`, `0x...p...`) and bare/malformed `0x` (full parity between `tests/fairness_audit.py:546–552` and `scripts/package_addon.py:484–494` — comment at `L484`, guards at `L485–494` — while allowing Lua 5.1 `0x10.."b"`), short-string escapes `\xHH`/`\u{...}`/`\z`, `table.unpack`, `table.move`, `utf8.*`, `string.pack`, `string.unpack`, `bit32.*`. (Note `table.unpack` regex pitfall: never write `table.unpack` even in comments or non-string code expressions; explain `"Lua 5.2+ unpack"` in prose.)
    *   **Lua 5.1 `;(` ambiguous-call rule (NOT caught by Fengari Lua 5.3!):** Lua 5.1 rejects a statement ending in an expression/call followed by `\n(expr)()` with `"ambiguous syntax (function call x new statement)"`, whereas Fengari (Lua 5.3) compiles it silently. Every statement-leading `(` (such as standalone `(function() ... end)()` IIFEs) MUST be preceded by `;` in both readable source and minified output!
    *   **Unified Lua 5.1 ceilings & scope hierarchy:** Hard fails enforced by extended `17n`: `locvars <= 200`, simultaneous `peakActive <= 200`, non-`_ENV` `uv51 <= 60`, `maxstacksize <= 250`, `envLocVars === 0`. Soft warning targets: `<= 160` locals, `<= 45` uv51, `<= 180` `maxstacksize`.
    *   **Ceiling reduction order (avoid table-key bloat!):**
        1. **First — Un-hoist** minified string/number/stdlib pooling locals and remove shadowed re-declarations (0 key bloat, 0 `OP_GETTABLE` cost).
        2. **Second — Lexical scoping** via `do ... end` blocks, IIFEs, and focused sub-builder/sub-handler functions (0 key bloat, lets locals expire cleanly at block end).
        3. **Third — Compact state table only where a single instance already exists** (e.g., `WuberBridge.lua`'s existing `local s` state table — `local g` at tag — or `SummonersUnion.lua`'s `local state` table holding 16 cohesive mutable fields, noting the measured `+1,945 B` minified field-key cost vs `bea2d73`) — never wrap flat constants or public `OS.MainWindow` keys into multi-byte `Const.*`/`Helpers.*` tables that inflate release bytes and add `GETTABLE` overhead.
*   **Formatting & Naming:** 2-space indent, LF-only (`\n`, 0 CR), UTF-8 without BOM, trailing LF, `local _, OS = ...`, `PascalCase` exports, `camelCase` locals, `UPPER_SNAKE_CASE` constants, `-- ==== Section ==== ` banners, comments explain *why*.
*   **Audit-Safe Comments & Static Scan Rules:**
    *   `BANNED_NAMES`, `BANNED_VIP_PATTERNS`, and `BANNED_TOS_PATTERNS` scan **`raw`** file text (including Lua comments!); `SUMUNION_FORBIDDEN_PATTERNS` scans `code_with_strings` and decoded strings; `fairness_audit.py` also bans `_ENV`, aliased/non-dot `_G`, and aliased `load` on `code`; Lua 5.2+ checks scan `code`; subtest `17t-2` scans raw `UI/WorldMapPins.lua` for `:SetAlpha(0)` and `SetBackdrop(`. Never quote banned player names, banned VIP/ToS symbols, or those substrings inside comments.
    *   **Single-line `rawget/rawset(_G, ...)` rule:** `RAW_GLOBAL_CALL_PATTERN` matches `[^,\)\n]+` — every `rawget(_G, ...)` and `rawset(_G, ...)` in `Core/Init.lua` and `UI/MainWindow.lua` MUST remain on a single line.
    *   **`Core/Places.lua` `CATALOG` rule:** `check_places_collisions()` uses `tokenize_lua51()` brace-depth matching (not regex `\n}` or column-0 enforcement) and validates **5- or 6-arg** double-quoted `P("key", "name", "kind", "faction", "zone"[, { ... }])` calls with zero comments inside `P(...)`. Readable source and `scripts/package_addon.py` keep `local CATALOG = {\n  ...\n}` with closing `}` at column `0` as a source/packager style convention.
*   **Boundaries, Secret Safety, DB Longevity & Enforcement Scope:**
    *   Strict `.toc` DAG (`Core -> Engine -> Adapters -> UI`), dot-syntax `AdapterHost` callbacks, `OS.IsSecret`/`OS.Str`/`OS.Num`/`OS.OptNum`/`OS.Sanitize` on external WoW inputs, `OpenSummonDB` (`schemaVersion = 2`) additive-only keys, and explicit **Local vs CI Enforcement Matrix** (aligned with `.github/workflows/release.yml` and `docs/CODING_STANDARDS.md` §9):
        *   **CI (`release.yml` `verify` job):** `fairness_audit.py` (source), `run_lua_tests.mjs --limits-only`, `run_lua_tests.mjs` (readable `17/17`), `python3 -m unittest tests/test_package_addon.py`, `package_addon.py --check --strict-budget --verify`.
        *   **Local / Release Verification:** `OPENSUMMON_ADDON_DIR=dist/OpenSummon node tests/run_lua_tests.mjs`, `parity_v052b.mjs --baseline-ref refs/tags/v0.5.2 --check-minified`, and real C Lua 5.1 (`lupa.lua51`) compile/boot cross-check.
        *   **Local / Scratch Probes (external/gitignored, not in tracked `tests/`):** `v52_t1..t6`, `sf_bench.mjs`, `v052_perf_baseline.mjs`.

### 2. Live Internal Test-Hook & Coupling Preservation Contract

Audited against tracked `tests/run_lua_tests.mjs`, `tests/parity_v052b.mjs`, and external/gitignored local `scratch/*.mjs` probes (`sh_t5_split_blue_ui.mjs`, `sf_t1_smarter_filter.mjs`, `r47_probe_autotrade.mjs`, `bg_t7_tm.mjs`, `ms2_t7_trade_race.mjs`, `fuzz25_all.mjs`, `rev25_wyft.mjs`, `rev25_slot2.mjs` — not tracked in the repo). Every symbol below is **live** and MUST keep its exact table key or upvalue name during the readable rewrite:

| Module | Exact Live Symbol / Upvalue | Coupling Type | Consumer(s) |
|---|---|---|---|
| `Adapters/WuberBridge.lua` / `WyftBridge.lua` | `wb._wd`, `wy._wd` | Method on adapter | `run_lua_tests.mjs:10373,10922`, local scratch `fuzz25_all.mjs`, `rev25_wyft.mjs` |
| `Adapters/WuberBridge.lua` | `OS._wuberScan.{a, b, c, f, l, r, s, t, x}` (`c, f, r` lazy on `OS.StartWuberScan()`; `p` is NOT top-level) + per-slot bucket keys `s[1..12]` / `b[lower]` `{n, md, mn, od, on, pr, pn, sm, p, j, d, c, r}` | Table fields | `run_lua_tests.mjs:6632-6677`, local scratch `fuzz25_all.mjs`, `rev25_slot2.mjs` |
| `Engine/AdapterHost.lua` | `hv`, `hc` locals inside `OS.SmarterFilter` | `debug.getupvalue` | `parity_v052b.mjs`, `package_addon.py`, local scratch `sf_t1_smarter_filter.mjs` |
| `Core/Init.lua` | `OS._focusSoundPending`, `OS._focusAudioBusy`, `OS._suppressNotFoundUntil`, `OS.db.stats._focusAudioBackup` | Table fields | `run_lua_tests.mjs`, `UI/MainWindow.lua` |
| `Core/Places.lua` | `entry._zoneStrip`, `entry.aliases` | Catalog entry fields | `Engine/Rider.lua`, `Engine/AdapterHost.lua` |
| `Engine/Driver.lua` | `Driver._bgKick`, `_atAsked`, `_IsBgFree`, `_PumpBgFree`, `_openSince`, `ScanRoster`, `lastCompleted*` | Fields / methods | `Core/TestMode.lua`, `run_lua_tests.mjs`, local scratch `bg_t7_tm.mjs`, `ms2_t7_trade_race.mjs` |
| `Engine/Rider.lua` | `Rider._atTimer`, `_as`, `_es`, `paidQrPrice` | Fields / methods | `run_lua_tests.mjs`, local scratch `r47_probe_autotrade.mjs` |
| `UI/Theme.lua` / `UI/MainWindow.lua` | `btn._osWowBtn.{L, M, R, H}` (`UI/Theme.lua` owner — NOT `WuberBridge.lua`), `._osHoverRim` (`nil` on glow buttons), `cb._osLastMacro`, `._osAccent`, `._osDimmed`, `._osAttention`, `._osAnimDriver`, `._osBgFill`, `._osClassicCard`, `._osHeader`, `UI.castButtonDirty`, `UI.castScaleDirty`, `UI.riderBtnDirty`, `UI.panels.*`, `UI.Helpers.*`, global HUD/button frames `OpenSummonMiniHud`, `OpenSummonMageMiniHud`, `OpenSummonMageQueueDrawer`, `OpenSummonRideActionBtn` | UI frame / module hooks | `run_lua_tests.mjs`, `parity_v052b.mjs`, `UI/QuickBookMenu.lua`, local scratch `sh_t5_split_blue_ui.mjs` |

### 3. 20-File Readable Rewrite Plan (Reconciled `refs/tags/v0.5.2 @ bea2d73` vs Loop 2 over `51c02b8`)

Every count below is measured directly against frozen `refs/tags/v0.5.2` (`bea2d73`) and the Loop 2 working tree over `51c02b8` (readable `OpenSummon/` and `opt-w0-pkg2` + Loop 2 Pass 4 `loc_budget`-capped minified `dist/OpenSummon/`, exact Lua 5.1 upvalues excluding `_ENV`, exact `RegisterEvent` / `OS.On` / `OS.Every` counts):

| Wave | # | TOC File | Tag `bea2d73` B | Tag `lv/pk/uv51` | Loop 2 Readable B (Lines) | Loop 2 `lv/pk/uv51` | Loop 2 Minified B | Loop 2 Events (`RegEv`/`On`/`Every`) | Primary Exported API & Subsystems |
|---|---:|---|---:|---|---:|---|---:|---|---|
| 1 | 1 | `Core/Init.lua` | 55,023 | 108/80/37 | 112,454 (3,534) | 78/49/27 | 55,092 | 10 / 4 / 2 | `OS.*` (`122` Init exports, `141` total post-load), `DEFAULTS`, `EnsureDB`, `ChannelOutbox`, audio/focus sound, ruleset learning, `driverLog` & stats import |
| 1 | 2 | `Core/Blocklist.lua` | 2,025 | 21/21/12 | 5,129 (200) | 21/16/7 | 2,066 | 0 / 0 / 0 | `OS.Block` (`Add`, `Remove`, `Get`, `IsBlocked`, `List`, `Count`) |
| 1 | 3 | `Core/Places.lua` | 15,060 | 61/46/10 | 22,965 (544) | 54/35/6 | 15,427 | 0 / 0 / 0 | `OS.Places` (`All`, `ByKey`, `Match`, `Normalize`, `GoesTo`, `Coords`, `Current`, `MiniMapPos`) |
| 1 | 4 | `Core/FairSort.lua` | 7,398 | 51/51/17 | 17,792 (591) | 44/36/14 | 7,330 | 0 / 0 / 0 | `OS.FairSort` (`TieHash`, `StateRank`, `IsLetDownActive`, `QuickRidePrice`, `SortLocations`, `ShouldReplace`, `Merge`, `Sort` 9-field comparator) |
| 1 | 5 | `Core/TestMode.lua` | 10,707 | 72/68/29 | 23,504 (794) | 41/35/15 | 10,877 | 1 / 2 / 1 | `OS.TestMode` (`SetEnabled`, `OnDriverOpen`, `OnRiderBook(3 params)`, `Simulate*`, `*PendingRejoin`; `+4 B` min vs `336a548` from hoist exclusions) |
| 3 | 6 | `Engine/AdapterHost.lua` | 34,742 | 130/125/48 | 80,204 (2,492) | 83/59/26 | 33,928 | 2 / 4 / 1 | `OS.AdapterHost` (`40` exports, `isMageScroll` handling, `ConnectionHealth`, `RunFix`, cache), `OS.SmarterFilter` (`hv`/`hc`) |
| 3 | 7 | `Engine/Driver.lua` | 69,254 | 158/139/54 | 145,300 (4,633) | 71/70/31 | 67,864 | 36 / 5 / 2 | `OS.Driver` (`55` methods / `67` keys: shift/crew/auto-pause/MageSS leader gate/trade/`TipInfo`/`BuildThanksText`/`ThankCompleted`/`NextButtonPlan`; `+18 B` min vs `336a548`) |
| 3 | 8 | `Engine/Rider.lua` | 53,833 | 185/167/55 | 109,769 (3,142) | 120/108/32 | 53,483 | 28 / 9 / 3 | `OS.Rider` (`26` methods: `BookDriver`, `BookMageScroll`, `QuickRideLocation`, `QuickBookLocation`, bounties, `RestoreActive`, `ThankAndLeave`; `+31 B` min vs `336a548`) |
| 2 | 9 | `Adapters/Native.lua` | 22,501 | 141/137/55 | 52,693 (1,691) | 120/97/37 | 22,587 | 9 / 0 / 1 | `native` `OPENSUM` v1 adapter (`D` **19 fields / 21 tokens** `d[1]..d[21]`, `Q` jitter `0.5..2.5s`, `T` probe, walk/refusal/outbox) |
| 4 | 10 | `Adapters/WuberBridge.lua` | 66,618 | 131/127/54 | 151,467 (4,802) | 123/119/32 | 68,355 | 12+3 / 0 / 1 | `CreateWuberCompatBridge` (`local s` state, `16/min` WD cap), `wuber` adapter (`33` keys, `wb._wd`; no `wb.{L,M,R}`), `OS._wuberScan` (3 events) |
| 2 | 11 | `Adapters/WyftBridge.lua` | 279 | 3/3/0 | 939 (25) | 3/3/0 | 280 | 0 (12 via factory) / 0 / 0 (1) | `wyft` adapter via `OS.CreateWuberCompatBridge` |
| 2 | 12 | `Adapters/SummonersUnion.lua` | 18,319 | 136/136/55 | 45,219 (1,609) | 80/80/25 | 20,264 | 15 / 2 / 1 | `sumunion` clean-room `SUMUNION` `1~S~` adapter, channel settle, refusal TTLs, TX pacer (`19/60s` vs `8/60s`) |
| 2 | 13 | `Adapters/PublicChat.lua` | 10,989 | 90/80/28 | 23,054 (796) | 41/40/9 | 11,051 | **5** / 0 / 0 | `chat` adapter (`CHAT_MSG_CHANNEL`, `CHAT_MSG_SAY`, `CHAT_MSG_YELL`, `CHANNEL_UI_UPDATE`, `CHAT_MSG_CHANNEL_NOTICE`; never registers `CHAT_MSG_WHISPER`), filter tables (`SUMMON_WORDS`, `EXCLUDE_WORDS`, `SELL_WORDS`, `INVITE_WORDS`, `BUY_WORDS`), `SendWhisperSafe`, `OpenWhisper`, `PostAd`/`PostServicesAd`/`PostGeneralAd`, `TryWhisperBack` |
| 2 | 14 | `Adapters/ExternalStubs.lua` | 196 | 3/3/1 | 669 (21) | 3/3/1 | 197 | 0 / 0 / 0 | Disabled stubs (`demondash`, `oddjobs`) |
| 4 | 15 | `UI/Theme.lua` | 17,718 | 97/97/28 | 36,587 (1,142) | 48/45/12 | 17,869 | 0 / 0 / 0 | `OS.UITheme` (**`30`** exported keys/helpers, owns `btn._osWowBtn.{L,M,R,H}` & `._osHoverRim`) |
| 4 | 16 | `UI/StepBar.lua` | 9,203 | 50/50/24 | 18,082 (524) | 27/27/8 | 9,118 | 0 / 0 / 0 | `OS.StepBar` (`ComputeProgress`, `Create`, `DriverStep`, `RiderStep`) |
| 4 | 17 | `UI/MinimapButton.lua` | 6,767 | 38/38/23 | 13,890 (363) | 20/17/10 | 6,596 | 1 / 4 / 0 | `OS.MinimapButton` (`ApplyVisibility`, `Create`, `Refresh`, `SetShown`, `Toggle`) |
| 4 | 18 | `UI/WorldMapPins.lua` | 31,738 | 127/127/45 | 65,157 (1,672) | 80/51/28 | 31,295 | 2 / 3 / 1 | `OS.WorldMapPins` (4 singletons + 64 pooled pins; `17t-2` raw scan safe) |
| 5 | 19 | `UI/MainWindow.lua` | 139,690 | 126/89/42 | 262,239 (6,642) | 134/90/33 | 140,405 | 7 / 8 / 1 | `OS.MainWindow` (`5` tabs; `Drive` includes `Setup` \| `Statistics` sub-view; `33` methods / `62` keys; Split HUD, `Helpers`, keybinds, `7` modals: `Reach`, `Channels`, `Messages`, `Competition`, `Import`, `ResetStats`, `Sounds`; slash router) |
| 4 | 20 | `UI/QuickBookMenu.lua` | 31,395 | 124/119/54 | 64,850 (1,980) | 98/60/16 | 31,437 | 0 / 5 / 0 | `OS.QuickBookMenu` (Azeroth 947 projection, clustering, consumes `MainWindow.Helpers`) |
| — | — | **20 Lua Total** | **603,455** | — | **1,251,963 (37,197)** | — | **605,521** | — | `0` `17n` warnings on readable source (max `134/119/37`, `maxstack=122`); `dist/` `warnings=14` |
| — | — | **Code Total (`+800` TOC `+471` Bindings)** | **604,726** | — | **1,253,234** (stripped `957,326`) | — | **606,792** | — | **`7,608 B` headroom** under `614,400 B` (`600 KiB`) release cap |

### 4. Decoupled `tests/fairness_audit.py` Dual-Mode Contract

[`tests/fairness_audit.py`](../../tests/fairness_audit.py) stays **100% standalone stdlib Python `>= 3.10`** (never imports `scripts/package_addon.py`; note line `1078` uses `list[str] | None` without `from __future__ import annotations`, so Python `3.9.x` fails at import — run with Python `3.10+` / `3.11`), keeping ALL policy, zero-VIP, Blizzard ToS, Lua 5.1, TOC/orphan, `Bindings.xml`, `Places.lua`, and `Media/*.tga` checks intact across both modes plus Wave 0 & Loop 2 security & lexical hardenings:

*   **CLI Flags:**
    *   `--root <path>` (default `OpenSummon/`): addon directory to audit.
    *   `--mode source|release|auto` (default `auto`: selects `source` when auditing repo `OpenSummon/` and `release` when `--release-budget` is passed).
    *   `--release-budget`: shorthand forcing `--mode release` (`< 614,400 B` packaged check).
*   **Dual Code-Size Budgets (with `\r\n -> \n` LF normalization on `.lua`, `OpenSummon.toc`, and `Bindings.xml`):**
    *   **Source mode (`OpenSummon/`):** Strips comments and collapses non-string whitespace using `fairness_audit.py`'s own built-in Lua 5.1 lexer (`tokenize_lua51`) and enforces **`MAX_STRIPPED_SOURCE_BYTES = 1400 * 1024`** (`1,433,600 B`; Loop 2 measures `957,326 B` / `934.9 KiB`) and **`MAX_RAW_SOURCE_BYTES = 2048 * 1024`** (`2,097,152 B`; Loop 2 measures `1,253,234 B` / `1,223.9 KiB`).
    *   **Release mode (`--release-budget` on `dist/OpenSummon`):** Enforces historical **`MAX_RELEASE_CODE_BYTES = 600 * 1024`** (`614,400 B`; Loop 2 measures `606,792 B` / `592.6 KiB`, `7,608 B` headroom) on packaged `OpenSummon.toc + Bindings.xml + 20 .lua` files.
*   **Wave 0 & Loop 2 Lexical, Security & Structural Hardening:**
    *   `check_places_collisions()`: parses `Core/Places.lua` via `tokenize_lua51(src)`, locates `local CATALOG = { ... }` by brace depth (`depth == 0`, naturally excluding string-token `"P("` without enforcing column `0`), and validates **5- or 6-arg** double-quoted `P("key", "name", "kind", "faction", "zone"[, { ... }])` rows (keeping column-0 `}` as a source/packager style convention).
    *   Added integrity & lexical checks: symlink & NTFS junction refusal via `_is_symlink_or_junction()` (`L160–184`: `Path.is_symlink()`, `os.path.islink()`, and Windows `os.lstat().st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT`, replacing `rglob("*")` with `os.walk(..., followlinks=False)` pruning symlink/junction directories before descent), path-traversal, case-mismatch, and unexpected-file refusal inside `--root`; UTF-8 BOM rejection; `OpenSummon.toc` `## Version:` == `OS.VERSION` equality check and TOC/`Bindings.xml` metadata scans; `<!DOCTYPE`/`<!ENTITY` XML declaration ban and nested `<Binding>` rejection; decoded-string `BANNED_NAMES` and `SUMUNION_FORBIDDEN_PATTERNS` checks; `_ENV`, aliased/non-dot `_G`, and aliased `load` bans; `:SetAlpha(0)` regex check; `LUA_NUMBER_RE` (`L125–128`, negative lookahead `(?!\.)` preserving `0x10.."b"`), widened hex-float (`0x1.8`, `0x.8`, `0x1.`, `0x.`, `0x...p...`) and bare/malformed `0x` (`0x`, `0X`, `0x.."b"`, `0xG`, `0xp2`) checks (`L546–552`) in 100% parity with `scripts/package_addon.py:484–494`; `;;` and `\x`/`\u{`/`\z` checks; and `_ends_lua_51_callable_expr()` + `_check_lua_51_tokens()` (`L561–626`) flagging bare-string and balanced bare-table calls (including chained/method calls) followed by `\n(` while allowing plain assignments.
    *   Keep `BANNED_NAMES`, `BANNED_VIP_PATTERNS`, and `BANNED_TOS_PATTERNS` on `raw`; keep `SUMUNION_FORBIDDEN_PATTERNS`, `SwapChatChannelsByChannelIndex`, and single-line `RAW_GLOBAL_CALL_PATTERN` (`rawget/rawset(_G, ...)`) on `code_with_strings`; keep `load(`, `SendChatMessage`, `_G[...]`, `SetAlpha(0)`, and Lua 5.2+ checks on `code`.

### 5. `scripts/package_addon.py`, `BigWigsMods/packager@v2`, `.pkgmeta` & `scripts/deploy.ps1`

A stdlib-only Python 3 script (invoking `node` + `tests/node_modules/fengari` for limit gating and `--verify`) treating `OpenSummon/` as read-only input by default and writing to `dist/OpenSummon` (never dirtying `OpenSummon/` unless `--in-place` is explicitly supplied):

*   **CLI Contract & Safety Guards:** `--source <dir>` (default `OpenSummon`), `--out <dir>` (default `dist/OpenSummon`), `--in-place` (mutually exclusive with `--out`), `--skip-minify` (readable pack), `--check` (temp-dir dry run + Fengari + `fairness_audit.py`), `--zip <path>` (deterministic 24-entry ZIP: `OpenSummon/OpenSummon.toc`, `OpenSummon/Bindings.xml`, 20 `.lua` files, 2 `Media/*.tga` under `<stage-dir>/OpenSummon/` with POSIX slashes & fixed `(2020, 1, 1, 0, 0, 0)` timestamps), `--strict-budget` (fail if `>= 614,400 B`), `--verify` (runs Fengari `17n` limit check + `fairness_audit.py --root <stage> --mode source` when `--skip-minify` is set, or `--release-budget` otherwise). Enforces `--out` containment inside repo `dist/`, symlink/junction rejection, non-empty unexpected target refusal, atomic per-file `--in-place` replacement, pre-mutation `--verify` before touching `--out`/`--zip`, and `.pkgmeta` YAML/glob validation. Note `emit_token_stream` omits the final trailing LF on the 20 minified `.lua` files in `dist/OpenSummon/` (`20 B` saved, valid in WoW/C Lua 5.1; `Places.lua` keeps its internal `\n}` closing `CATALOG`).
*   **Multi-Pass Lua 5.1 Minifier (`opt-w0-pkg2` Pipeline & Edge-Case Spec):**
    1.  **Pass 1 — Lexer Strip, Punctuation & Number Norm (`tokenize_lua51`):** Handles `--` line comments, `---[[` (line comment, NOT long comment), `--[=[...]=]` long comments, `[=[...]=]` long strings, escaped quotes, number normalization, `- -x` unary-minus separation, `\n(` / `;(` ambiguous-call guards, safe `;` and trailing table `,` stripping, and rejects Lua 5.2+ `0x1.8`/`0x1p2` hex floats and `\x`/`\u{`/`\z` escapes.
    2.  **Pass 2d — Local Function Forward-Declaration (`pass2d_fwd_decl_local_funcs`):** Runs in block-mode with `run`-mode fallback if `maxLoc > 170`, followed by binding/isomorphism verification.
    3.  **Pass 2c — Consecutive `local` Merging (`pass2c_merge_locals`, cap `50` names):** Merges adjacent `local` declarations with mapped isomorphism proof; runs before Pass 2, after Pass 2b, and again after Pass 3.
    4.  **Pass 2 — Interference-Graph Alpha-Renaming + Isomorphism Proof:** Tracks Lua 5.1 lexical scopes strictly (`local x = x + 1` RHS evaluated before `x` enters scope; `local function f()` recursive binding; `repeat ... until cond`; `for` loop variables; implicit/explicit `self`; skips `.field`, `:method`, table keys `k =`, globals, `...`, keywords, and `PRESERVE_NAMES = {"OS", "CATALOG", "P", "hv", "hc"}`), then proves 1-to-1 binding-graph isomorphism on the emitted token stream before accepting.
    5.  **Pass 2b — Literal String-Concatenation Folding (`pass2b_fold_string_concat`):** Folds constant string concatenations with mapped isomorphism proof, followed by Pass 2c re-merge.
    6.  **Pass 4 — Stdlib & `OS.<Method>`/`OS.<Module>` Hoisting (Runs BEFORE Pass 3):** Hoists pure Lua 5.1 stdlib globals/members, `OS_HOIST_WHITELIST` (`110` verified read-only `Core/Init.lua` exports after Loop 1 exclusion of test-patched `{"ClearAutoTradeGuard", "PlayAlert", "NewId", "Split"}`, down from `114` at `336a548`; `OS_HOIST_MIN_REFS = 2`, explicitly excluding `Emit`, `Print`, `Debug`, `db`, `VERSION`, `_focusAudioBusy`, etc.), and `OS_MODULE_HOIST_WHITELIST` (`13` cross-file modules, strictly TOC-load-order gated — Loop 2 `compute_os_hoist_names` disables `OS_MODULE_HOIST_WHITELIST` when `load_order is None`, deduplicates `load_order`, and scans all `sources` files for mutations even under partial `load_order`). Tracks non-`OS` vararg aliases, local aliases, multi-LHS (`ns.Now, x = ...`), `(OS)[k]`, `(rawset)(...)`, and chunk-top `OS` guards (`_os_hoist_site`), caps `_uv_capacity` at `HEADROOM_MAX_UPS = 45` when starting `<= 45` so Pass 4 never starves Pass 3 on `WuberBridge`/`Driver`, and (Loop 2) caps `loc_budget` in `_build_pass4_candidate_with_count` to preserve the incoming `_pass3_mode(headroom_stats)` tier (`HEADROOM_MAX_LOC` `170` in `"full"` mode: `HEADROOM_MAX_LOC - max(maxLoc, maxLocVars)`; `TABLE_POOL_MAX_LOCVARS - 1` [`189`, `< 190`] in `"table"` mode: `min(HEADROOM_MAX_LOC - maxLoc, TABLE_POOL_MAX_LOCVARS - 1 - maxLocVars)`; `0` otherwise) — preventing `51c02b8`'s `OS.Plain` calls from bumping `MainWindow.lua` `maxLocVars` `170 -> 171` and downgrading Pass 3 `"full" -> "table"` (`+3,628 B`), reclaiming `MainWindow.lua` `144,033 -> 140,405 B` and total code `610,420 -> 606,792 B` (`7,608 B` headroom). **Load-time snapshot caveat:** hoisting `OS.*` snapshots function values at file load and is not lossless under post-load monkey-patching of whitelisted `OS.*` functions. Verified via `_verify_hoisted_bindings` + Fengari limits (not full binding-graph isomorphism).
    7.  **Pass 3 — Headroom-Gated String, Numeric & `nil` Pooling:** Includes full-mode string & non-zero numeric constant pooling (`len >= 3`, skipping `0*`), Pass 3b `nil` pooling (`NIL_POOL_MIN_REFS = 10`, gated at `maxLoc <= 170, maxLocVars <= 170, maxUps <= 45`), and single-table string-pool `"table"` mode (triggered when `_fengari_has_headroom()` is `False` — i.e., `maxUps > 45` or `maxLocVars > 170` — while `maxLoc <= 170`, `maxLocVars < TABLE_POOL_MAX_LOCVARS` [`190`], `maxUps <= 55`, and `envLocVars == 0`). Skips `OS.VERSION`, `rawget/rawset(_G, ...)`, and `Core/Places.lua`, rolls back automatically if any proto exceeds `ROLLBACK_MAX_LOC = 195`, `ROLLBACK_MAX_LOCVARS = 195`, `ROLLBACK_MAX_UV51 = 55`, `ROLLBACK_MAX_STACK = 245`, or `envLocVars > 0`, and runs post-Pass-3 Pass 2c re-merge. Verified via `_verify_hoisted_bindings` + Fengari limits.
    8.  **Pass 5 — Bare-Call Paren Strip, Single-Line Guard & Re-Color:** Converts `f("x") -> f"x"` and `f({...}) -> f{...}` while skipping `NO_BARE_CALL_CALLEES = {"load", "P", "rawget", "rawset", "SetBackdrop"}`, verifies single-line `rawget/rawset(_G, ...)` (`_verify_raw_global_calls_single_line`), preserves column-0 `\n}` ending `CATALOG`, and re-runs Pass 2 (+ isomorphism proof).
    9.  **Final Batch Fengari Gate & Hard Lua 5.1 Enforcement:** Enforces hard Lua 5.1 ceilings (`maxLoc <= 200`, `maxUps <= 60`, `maxStack <= 250`, `envLocVars == 0`) via `MinifierError` whenever Fengari is available (even without `--verify`), with automatic fallback to un-hoisted Pass 5 on rollback.
    10. **Unit Test Suite (`tests/test_package_addon.py`):** **`37` unit tests** (`test_01`–`test_33` + `4` tests in `TestPackagerAndDeterministicZip`, including `test_31` `OS_HOIST_WHITELIST` exclusions for `ClearAutoTradeGuard`, `PlayAlert`, `NewId`, `Split`, `Emit`, `Print`, `Debug`, `_focusAudioBusy`, `test_32` verifying Pass 4 `loc_budget` preserves `_pass3_mode` + `compute_os_hoist_names` `load_order=None` hardening, and `test_33` covering short-circuit table-arg/`OS.VERSION` `_conditional_depth`, multiline raw-global rejection, parenthesized `OS.VERSION` protection, and `... ..` spacing), covering Lua 5.1 edge cases, Pass `2b`/`2c`/`2d`/`3`/`4`/`5`, rollback, deterministic ZIPs, and VM C parity.
*   **`BigWigsMods/packager@v2`, `.pkgmeta`, `.gitignore` & `scripts/deploy.ps1`:**
    *   Add `dist` to [`.pkgmeta`](../../.pkgmeta) `ignore:` and `dist/` to `.gitignore` so local `dist/OpenSummon` builds are never packaged or committed.
    *   `.pkgmeta` sets `package-as: OpenSummon` and `move-folders: OpenSummon/OpenSummon: OpenSummon` (promoting the nested `OpenSummon/` subfolder to the ZIP root `OpenSummon/`). Because Python stdlib has no YAML parser, `scripts/package_addon.py` uses the authoritative `OpenSummon.toc` + `Bindings.xml` + `Media/*.tga` allowlist cross-checked by line parsing of `.pkgmeta` `ignore:` entries.
    *   **Strategy A (Default Release Workflow — Mandatory Pre-Package `verify` Job):** Keep `BigWigsMods/packager@v2` shipping readable `OpenSummon/` directly (`release` job gated by `needs: verify`), with `.github/workflows/release.yml` hardened (`timeout-minutes: 15`, `persist-credentials: false`, `npm ci`/`npm install --prefix tests --ignore-scripts --no-audit --no-fund`) and running: `fairness_audit.py` (source), `run_lua_tests.mjs --limits-only`, `run_lua_tests.mjs` (readable `17/17`), `python3 -m unittest tests/test_package_addon.py`, and `package_addon.py --check --strict-budget --verify` (`--limits-only` + `fairness_audit.py --release-budget`). CI does **not** run `dist/` `17/17`, `parity_v052b.mjs`, `v52_t1..t6`, or `sf_bench.mjs` (those remain local/release or external scratch gates).
    *   **`BigWigsMods/packager@v2` `-d -z` / `-c` Caveat (If Strategy B Minified CurseForge Release Is Ever Enabled):** `BigWigsMods/packager@v2` (`release.sh`) checks out committed git `HEAD` by default and can ignore uncommitted working-tree edits! Any future switch to CI minification MUST dry-run verify with `args: -d -z` first; if `release.sh` ignores working-tree edits, stage output via `package_addon.py --out .release/OpenSummon` and invoke packager with `args: -c` (`Skip copying files into the package directory`), again dry-run verified with `-d` first.
    *   `scripts/deploy.ps1` (**`350`-line containment & parity rewrite**): Adds `-Packaged` and `-SourceDir` switches (mutually exclusive; missing `dist\OpenSummon` prints a `package_addon.py` hint), `Resolve-CanonicalPath` (`L53–90`) expanding Windows 8.3 short paths (`LONGSO~1`, `OPENSU~1`) by walking up to the deepest existing ancestor before `[System.IO.Path]::GetFullPath(...)` with lazy `Expand-Win32LongPath` (`L21–51`, `kernel32.dll!GetLongPathNameW`) fallback (routed across all 4 `Resolve-Path` sites and `$TargetDir` join), repo-root and source-dir ancestor/descendant containment checks, `OpenSummon` target leaf enforcement, `.git` target refusal, `ReparsePoint` (symlink/junction) scans across target, parents, and children, **`36`** `-LiteralPath` calls (`100%` coverage), pre-wipe validation of all 20 TOC `.lua` files + `OpenSummon.toc` + `Bindings.xml` + `Media/*.tga`, and post-copy byte-parity verification.

### 6. Reused Mock Harness (`run_lua_tests.mjs` + `parity_v052b.mjs`) & Real C Lua 5.1 Verification

Instead of duplicating the WoW API mock layer or building a redundant compiler checker:

1.  **`OPENSUMMON_ADDON_DIR` Override & Exports in `tests/run_lua_tests.mjs` (Line 14):** Resolve addon root from `process.env.OPENSUMMON_ADDON_DIR || path.resolve(__dirname, "..", "OpenSummon")`. Exports `{ createLuaState, readTocFiles, runLua, runLimitsOnly }` behind an `isMain` CLI guard, with `createLuaState(initOverridesLua = "", addonDir, afterInitLua = "")` (actively called by [`tests/parity_v052b.mjs:2883`](../../tests/parity_v052b.mjs#L2883) passing `PARITY_AFTER_INIT_LUA` to wrap `OS.Emit` after `Core/Init.lua` loads). The exact same `17/17` suite validates frozen `refs/tags/v0.5.2`, readable `OpenSummon/`, and minified `dist/OpenSummon/`.
2.  **Extend Subtest `17n` (No Duplicate Limit Checker):** Extend `17n` inside `tests/run_lua_tests.mjs` (plus `--limits-only` CLI flag invoked by `package_addon.py --verify` and CI) to assert across every `Proto` in all 20 `.toc` files (with POSIX path normalization on Windows):
    *   `p.locvars.length <= 200` AND exact `startpc`/`endpc` simultaneous `peakActive <= 200` (soft warn `> 160`)
    *   Non-`_ENV` Lua 5.1 upvalues `<= 60` (soft warn `> 45`)
    *   **`maxstacksize <= 250`** (soft warn `> 180`)
    *   **`envLocVars === 0`** (zero `_ENV` local declarations)
3.  **`tests/parity_v052b.mjs` Reusing `createLuaState()`:** Imports `createLuaState()` from `tests/run_lua_tests.mjs` (zero duplicate WoW mocks!). Extracts frozen `refs/tags/v0.5.2` on Windows reliably via `git show refs/tags/v0.5.2:OpenSummon/<relpath>` into a temp directory. CLI flags: `--baseline-ref` (default `refs/tags/v0.5.2`), `--baseline-dir <path>`, `--working-dir <path>`, `--minified-dir <path>`, `--check-minified`, `--scenarios P0,P1,...`, `--verbose`. Runs deterministic scenarios `P0–P4` (fixed clock, seeded RNG, key-sorted canonical JSON diff, plus canonical sorted-set normalization for unordered `pairs()`-emitted cleanup batches while keeping strict sequence equality on queue/protocol flows) across VM A (`refs/tags/v0.5.2`), VM B (readable `v0.5.2b`), and VM C (minified `dist/OpenSummon`). Includes `51c02b8` regression probes: `checkWorldMapPinsRawStatic` (static `17t-2` scan on VM B/C), `MockState.texSetAllPoints` (`== 0` texture guard), `P0` secret/UTF-8/meta checks, `P4` glow-button & QuickBookMenu hover/click probes, the `DRIVERS_CHANGED` 8-case outer/inner `:IsShown()` + `0.2s` coalescing matrix, and `ToggleChannelsModal` `joined == false` regression verification.
4.  **Real C Lua 5.1 (`lupa.lua51`) Differential Cross-Check (Loop 2 `#2568` & `#2581`, `40/40` PASS):** Independently compiled all 20 readable `OpenSummon/` files and all 20 minified `dist/OpenSummon/` files (`1,894` `Proto`s each / `3,788` total) under genuine PUC-Rio C Lua 5.1 (`lupa.lua51` via Python `3.11.9` at `C:\Users\Fernando-PC\AppData\Local\Programs\Python\Python311\python.exe`) — **`40/40` PASS** (`20/20` readable + `20/20` `dist/` minified, `0` compile/runtime errors, `0` diffs vs Fengari on `upsList`/`maxLoc`/`maxLocVars`, `0` files where C51 `maxStack` exceeds Fengari; C51 readable peaks `loc=119, lv=134, uv=37, stk=122, k=455`; C51 `dist/` peaks `loc=178 <= 200, lv=190 <= 195, uv=55 <= 60, stk=181 <= 250, k=455`, with `MainWindow.lua` `140,405 B`, `392` `Proto`s, `loc=146 / lv=190 / uv=55 / stk=150 / k=331 / env=0`), plus 20-file C Lua 5.1 runtime boot (`ADDON_LOADED`/`PLAYER_LOGIN`) achieving `EXACT_PARITY = True` (`topKeys=141`, `places=120`, `adapters=7`, `SmarterFilter` `hv`/`hc` intact, `errs=0`).

## Alternatives Considered

### Alternative A: Mechanical Pretty-Printer Only (Auto-Formatter Without Renaming)

*   **Mechanism:** Run a Lua formatter on the 20 minified files to add newlines/indentation while keeping 1-letter locals and zero comments.
*   **Pros:** Fast execution; fixes `:1:` stack traces; keeps whitespace-stripped byte count unchanged.
*   **Cons:** Leaves `59,290` minified local/param bindings opaque; does nothing to relieve the `185` locals / `54–55` upvalues (`refs/tags/v0.5.2`) Lua 5.1 cliff; leaves zero domain comments.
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
*   **Reason for rejection:** A compact, auditable, stdlib-only Python multi-pass minifier (`opt-w0-pkg2` + Loop 2 Pass 4 `loc_budget` cap) verified by isomorphism proofs (Passes `2`, `2b`, `2c`, `2d`, `5`), `_verify_hoisted_bindings` + Fengari rollback (Passes `3`/`4`), `37` unit tests, real C Lua 5.1 (`lupa.lua51` via Python `3.11.9`) `40/40` verification, and VM C Fengari parity is safer and self-contained.

## Risks & Mitigations

| Risk | Likelihood | Impact | Mitigation & Rollback |
|---|---|---|---|
| Rewritten file crosses Lua 5.1 `> 200` locals, `> 60` uv51, `> 250` stack, or `envLocVars > 0` | High if unguarded | Critical (fails WoW Forever load) | Un-hoist pooling locals + use `do...end`/IIFE scoping first; run extended `17n` after every single file and cross-check under real C Lua 5.1 (`lupa.lua51`, `40/40` PASS). Rollback: `git checkout refs/tags/v0.5.2 -- OpenSummon/<file>`. |
| Unnecessary `State.*`/`Const.*` table-key wrappers push minified release `>= 614,400 B` or slow hot loops | Medium | High (blocks `--release-budget` or perf) | Lead with un-hoisting + scoping (0 table-key bloat); measure `package_addon.py --check --strict-budget --verify`, solo `sf_bench.mjs` (`OVER_50MS=0`), and in-game `GetAddOnMemoryUsage("OpenSummon")`. |
| Release headroom pressure (`7,608 B`), `SummonersUnion.lua` `state.*` overhead (`+1,945 B`), & Pass 4 `OS.*` load-time snapshot assumptions | Medium | High (blocks `--strict-budget` or breaks post-load monkey-patches) | Batch B (`5c9de93`) narrowed headroom to `414 B` (`613,986 / 614,400 B`) before `opt-w0-pkg2` (`336a548`) restored `7,635 B` (`606,765 B`). Loop 1 (`51c02b8`) temporarily dropped headroom to `3,980 B` (`610,420 B`) when `OS.Plain` calls bumped `MainWindow.lua` `maxLocVars` `170 -> 171` (downgrading Pass 3 `"full" -> "table"`, `+3,602 B`, plus `+53 B` on `TestMode`/`Driver`/`Rider`), until Loop 2 capped Pass 4 `loc_budget` to preserve `_pass3_mode`, restoring `7,608 B` (`606,792 / 614,400 B`). `SummonersUnion.lua` `state.*` adds `+1,945 B` minified vs `bea2d73`. Pass 4 `OS.<Method>` hoisting snapshots functions at load time and is not lossless under post-load monkey-patching — explicitly exclude `ClearAutoTradeGuard`, `PlayAlert`, `NewId`, `Split` (alongside `Emit`, `Print`, `Debug`, `_focusAudioBusy`, etc.) and re-run `--check --strict-budget --verify` + `parity_v052b.mjs --check-minified` + local scratch suites after changes. |
| Subtle behavioral drift during manual renaming (shadowing, `nil` vs `false`, dropped live test hook) | Medium | High (breaks zero-change contract) | Preserve Live Internal Test-Hook table verbatim; run 3-VM `parity_v052b.mjs --baseline-ref refs/tags/v0.5.2 --check-minified` + `17/17` `run_lua_tests.mjs` + local/scratch `v52_t1..t6`. Rollback single file via `git checkout refs/tags/v0.5.2 -- OpenSummon/<file>`. |
| Minifier bug in `scripts/package_addon.py` (`repeat..until`, `local x = x+1`, `---[[`, `CATALOG`/`P`, Pass `2d`/`3`/`4`) | Medium | High (corrupts minified build) | Passes `2/2b/2c/2d/5` isomorphism proofs + Passes `3/4` `_verify_hoisted_bindings` & Fengari rollback + `37` unit tests + real C Lua 5.1 `lupa.lua51` `40/40` verification + VM C parity + post-minify `fairness_audit.py --release-budget`. Release ships Strategy A readable source so CurseForge is unaffected. |
| Readable Lua comment triggers raw static scan (`BANNED_*`, `:SetAlpha(0)`, `SetBackdrop(`, `table.unpack`) or breaks single-line `rawget/rawset(_G, ...)` | Medium | Low (immediate CI fail) | Documented in `CODING_STANDARDS.md`; caught immediately by `fairness_audit.py` and `17t-2`. Reword comment or keep `rawget/rawset` single-line. |
| `BigWigsMods/packager@v2` ignores working-tree edits if Strategy B is ever adopted | Low (Strategy A default) | Medium | Default Strategy A ships committed readable source directly; Strategy B requires `-d -z` dry-run and `.release/OpenSummon` + `-c` fallback. |
| Windows CRLF vs LF skews byte counts or `Places.lua` parsing | Low | Medium | Enforce LF in `CODING_STANDARDS.md`; normalize `\r\n -> \n` across `.lua`, `.toc`, and `Bindings.xml` in `fairness_audit.py` and `package_addon.py`. |

**Rollback Procedure:** Each wave (Waves 0–5) lands in its own verified commit. Because `OS.*` exports, live hooks, `OpenSummonDB` (`schemaVersion = 2`), wire formats, and `.toc` topology stay identical, any individual file reverts via `git checkout refs/tags/v0.5.2 -- OpenSummon/<path>`, and the full release reverts cleanly to `refs/tags/v0.5.2` (`bea2d73`) with zero SavedVariables migration risk.

## Non-Functional Requirements

*   **Security, Fairness & ToS Compliance:** Zero relaxation of [`FAIRNESS.md`](../../FAIRNESS.md) or [`tests/fairness_audit.py`](../../tests/fairness_audit.py). All policy, VIP, ToS, Lua 5.1, `Places.lua`, `Bindings.xml`, and `Media/` checks (plus Wave 0 & Loop 2 symlink/`FILE_ATTRIBUTE_REPARSE_POINT`/BOM/XML/hex-float/`\n(`/decoded-string hardenings) run identically on readable `OpenSummon/` and packaged `dist/OpenSummon/` with zero coupling to the minifier.
*   **Performance & Memory:** Preserve cached haystacks (`hv`/`hc`) in `OS.SmarterFilter`, hourly `TieHash` memoization, `AdapterHost.GetDrivers` caching, and frame/pin pooling. Required gates: solo local/scratch `sf_bench.mjs` `OVER_50MS = 0` across `n = 50, 100, 200, 250` (cold & warm) and solo `v052_perf_baseline.mjs` (`RefreshDrive <= 5.0 ms`, `GetDrivers <= 0.2 ms`, `SetBackdropDelta = (0, 0)`, `Errors = 0`), plus in-game `GetAddOnMemoryUsage("OpenSummon")` comparison verifying no meaningful memory regression.
*   **Lua 5.1 VM Ceilings:** Every `Proto` across all 20 `.toc` files satisfies `p.locvars.length <= 200`, `peakActive <= 200`, `uv51 <= 60`, `maxstacksize <= 250`, and `envLocVars === 0` (soft targets `<= 160` locals, `<= 45` uv51). Measured at Loop 2: readable peaks `134 / 119 / 37 / 122 / 0` (`0` warnings); `dist/` `17n` `warnings=14`; real C Lua 5.1 (`lupa.lua51` via Python `3.11.9` at `C:\Users\Fernando-PC\AppData\Local\Programs\Python\Python311\python.exe`, Loop 2 `#2568` & `#2581`) `40/40` PASS (`20/20` readable + `20/20` `dist/` minified, C51 `dist/` peaks `loc=178 <= 200`, `lv=190 <= 195`, `uv=55 <= 60`, `stk=181 <= 250`, `k=455`, `MainWindow.lua` `146/190/55/150/331`).
*   **Code Budget:** Readable `OpenSummon/` stripped source `< 1,433,600 B` (`1,400 KiB`; measured `957,326 B`) and raw `< 2,097,152 B` (`2,048 KiB`; measured `1,253,234 B`); packaged minified `dist/OpenSummon/` `< 614,400 B` (`600 KiB`; measured `606,792 B`, `7,608 B` headroom).

## Additional Resources

*   [`FAIRNESS.md`](../../FAIRNESS.md) — Zero-VIP contract, `FairSort` order, bridge policy.
*   [`docs/PROTOCOL.md`](../PROTOCOL.md) — `OPENSUM` v1 and `SUMUNION` v1 packet formats.
*   [`docs/ADAPTERS.md`](../ADAPTERS.md) — Adapter contract, dot-syntax `AdapterHost`, bridge rules.
*   [`docs/designs/v052_design.md`](v052_design.md) — Prerequisite `v0.5.2` specification.
*   [`tests/fairness_audit.py`](../../tests/fairness_audit.py), [`.github/workflows/release.yml`](../../.github/workflows/release.yml), [`.pkgmeta`](../../.pkgmeta), [`scripts/deploy.ps1`](../../scripts/deploy.ps1).

## Future Improvements

*   **Post-`v0.5.2b` `MainWindow.lua` decomposition (`v0.5.3+`):** Evaluate splitting `UI/MainWindow.lua` into tab/modal modules once readable source and 3-VM parity are established.
*   **Automated CI real C Lua 5.1 (`luac5.1` / `lupa.lua51`) cross-check:** Local `lupa.lua51` verification already passes `40/40` (`20` readable + `20` minified); promote a genuine C Lua 5.1 compile step into GitHub Actions alongside Fengari's extended `17n` check.
*   **Automated PR CI workflow (`.github/workflows/ci.yml`):** Run `fairness_audit.py`, `run_lua_tests.mjs` (`17/17` + `17n`), `unittest tests/test_package_addon.py`, `package_addon.py --check --strict-budget --verify`, and `parity_v052b.mjs` on every pull request.

--------------------------------------------------------------------------------

## Detailed Implementation Plan

### File Write-Allowlist

| Action | Files |
|---|---|
| **Create** | `docs/CODING_STANDARDS.md`, `scripts/package_addon.py`, `tests/parity_v052b.mjs`, `tests/test_package_addon.py` (`37` unit tests) |
| **Modify (Wave 0 Tooling)** | `tests/fairness_audit.py` (`Python >= 3.10`, `tokenize_lua51`, hex-float/bare-`0x`/`\n(`/reparse-point security hardenings), `tests/run_lua_tests.mjs` (`OPENSUMMON_ADDON_DIR`, exports, `afterInitLua`, extended `17n`; **0 behavioral test assertion changes**), `.pkgmeta` (add `dist` to `ignore:`), `.gitignore` (add `dist/`), `scripts/deploy.ps1` (`350`-line containment/`Resolve-CanonicalPath` 8.3/`ReparsePoint`/`36` `-LiteralPath`/byte-parity rewrite + `-Packaged`/`-SourceDir`), `.github/workflows/release.yml` (**mandatory** pre-package `verify` job w/ `unittest`, `timeout-minutes: 15`, `persist-credentials: false`, `--ignore-scripts`) |
| **Modify (Waves 1–5 Source)** | All 20 `.lua` files listed in `OpenSummon/OpenSummon.toc` (readable rewrite, 0 behavior change) |
| **Read-Only / Byte-Identical** | `OpenSummon/OpenSummon.toc`, `OpenSummon/Bindings.xml`, `OpenSummon/Media/logo64.tga`, `OpenSummon/Media/pin_drop.tga`, external/scratch `v52_t1..t6` suites |

### Wave 0: Standards, Decoupled Audit Gate, Packager & Reused Parity Harness (Completed: `7b7b003` + `opt-w0-pkg2` `336a548` + Loop 1 `51c02b8` + Loop 2 fixes)

*(Precondition completed: `refs/tags/v0.5.2` @ `bea2d73`, `run_lua_tests.mjs` aligned to `"0.5.2"` and passing `17/17`.)*

1.  **Create [`docs/CODING_STANDARDS.md`](../CODING_STANDARDS.md):** Link `FAIRNESS.md`/`PROTOCOL.md`/`ADAPTERS.md`; document MIT clean-room attribution (`OrganicCarrots`), zero GPL-3.0, Lua 5.1 syntax/stdlib rules (incl. hex floats, bare `0x`, `;;`, `\x`/`\u{`/`\z`), `table.unpack` & raw-comment scan pitfalls, single-line `rawget/rawset(_G, ...)`, `Places.lua` `CATALOG` `tokenize_lua51` rule, un-hoisting-first scoping hierarchy, unified soft caps (`<= 160` locals, `<= 45` uv51, `<= 250` stack, `envLocVars === 0`), live internal hooks, and Local vs CI enforcement matrix.
2.  **Modify [`tests/fairness_audit.py`](../../tests/fairness_audit.py):** Keep 100% standalone stdlib (`Python >= 3.10`, 0 `scripts` imports). Add `--root`, `--mode source|release|auto`, `--release-budget`. Implement built-in `tokenize_lua51` lexer for source mode (`MAX_STRIPPED_SOURCE_BYTES = 1400 * 1024`, `MAX_RAW_SOURCE_BYTES = 2048 * 1024`) and release mode (`MAX_RELEASE_CODE_BYTES = 600 * 1024`). Normalize `\r\n -> \n` on `.lua`, `OpenSummon.toc`, and `Bindings.xml`. Update `check_places_collisions()` to use `tokenize_lua51()` brace-depth extraction and validate 5- or 6-arg `P(...)` calls. Add symlink/`FILE_ATTRIBUTE_REPARSE_POINT` junction (`os.walk` pruning), traversal, BOM, version, XML, decoded-string, `_ENV`, aliased-`_G`, hex-float (`0x1.8` & `[pP]`), bare-`0x`, and bare-string/bare-table `\n(` hardenings in full parity with `scripts/package_addon.py:484–494`.
3.  **Create [`scripts/package_addon.py`](../../scripts/package_addon.py) + `tests/test_package_addon.py`:** Implement the `opt-w0-pkg2` + Loop 2 multi-pass stdlib-only Lua 5.1 minifier (Passes `1`, `2d` fwd-decl, `2c` local merge, `2` alpha-rename + isomorphism, `2b` concat fold, `2c`, `4` stdlib + `OS_HOIST_WHITELIST` [`110` exports excluding `ClearAutoTradeGuard`/`PlayAlert`/`NewId`/`Split`, `13` modules gated on explicit `load_order`, `45`-uv cap, and `loc_budget` cap preserving `_pass3_mode`: `HEADROOM_MAX_LOC` `170` in `"full"` mode / `TABLE_POOL_MAX_LOCVARS - 1` in `"table"` mode], `3` string/numeric/`nil`/table pooling, `2c`, `5` bare-call strip skipping `load`/`P`/`rawget`/`rawset`/`SetBackdrop` + re-color, final Fengari gate `ROLLBACK_MAX_STACK = 245` + hard Lua 5.1 limits), deterministic 24-entry ZIP builder (`<stage-dir>/OpenSummon/`), CLI containment/symlink/atomic guards, `--verify` (`--mode source` with `--skip-minify`, else `--release-budget`), and **`37` unit tests** (`test_01`–`test_33` + `4` tests in `TestPackagerAndDeterministicZip`).
4.  **Modify [`tests/run_lua_tests.mjs`](../../tests/run_lua_tests.mjs):** Add `OPENSUMMON_ADDON_DIR` env override at line 14; extend `17n` with `startpc`/`endpc` peak active locals `<= 200`, `maxstacksize <= 250`, `envLocVars === 0`, POSIX path normalization, and `--limits-only` CLI flag; export `{ createLuaState, readTocFiles, runLua, runLimitsOnly }` behind `isMain` (`createLuaState(initOverridesLua, addonDir, afterInitLua)` — invoked with `PARITY_AFTER_INIT_LUA` at `tests/parity_v052b.mjs:2883`).
5.  **Create [`tests/parity_v052b.mjs`](../../tests/parity_v052b.mjs):** Reuse `createLuaState()` from `run_lua_tests.mjs`. Support `--baseline-ref` (default `refs/tags/v0.5.2`), `--baseline-dir <path>`, `--working-dir <path>`, `--minified-dir <path>`, `--check-minified`, `--scenarios P0,P1,P2,P3,P4`, and `--verbose`. Extract frozen `refs/tags/v0.5.2` on Windows safely via `git show refs/tags/v0.5.2:OpenSummon/<relpath>` into a temp dir. Diff API surface, wire TX logs, `OS.Emit` streams (via `PARITY_AFTER_INIT_LUA`), cast-button macros, and canonical key-sorted `OpenSummonDB` JSON across VM A, VM B, and VM C, plus `checkWorldMapPinsRawStatic`, `MockState.texSetAllPoints`, `DRIVERS_CHANGED` 8-case modal/coalescing matrix, and `ToggleChannelsModal` `joined == false` checks.
6.  **Update [`.pkgmeta`](../../.pkgmeta), `.gitignore`, [`scripts/deploy.ps1`](../../scripts/deploy.ps1) & [`.github/workflows/release.yml`](../../.github/workflows/release.yml):** Add `dist` to `.pkgmeta` `ignore:` and `dist/` to `.gitignore`; rewrite `deploy.ps1` (`350` lines) with `Resolve-CanonicalPath` 8.3 short-path expansion (`Expand-Win32LongPath` fallback), containment, `OpenSummon` leaf, `.git` refusal, `ReparsePoint` scans, **`36`** `-LiteralPath` calls, pre-wipe/post-copy byte parity, and mutually exclusive `-Packaged` / `-SourceDir`; add hardened pre-package `verify` job in `release.yml` (`timeout-minutes: 15`, `persist-credentials: false`, `--ignore-scripts`, `fairness_audit.py`, `run_lua_tests.mjs --limits-only`, `run_lua_tests.mjs`, `unittest tests/test_package_addon.py`, `package_addon.py --check --strict-budget --verify`) gating Strategy A `release` via `needs: verify`.

### Wave 1: Core Layer (5 Files, `90,213 B` Tag Baseline -> `181,844 B` Readable)

Order: `Core/Blocklist.lua` -> `Core/FairSort.lua` -> `Core/Places.lua` -> `Core/TestMode.lua` -> `Core/Init.lua`.

*   **`Core/Blocklist.lua` (`2,025 B` tag -> `5,129 B` readable, `0` events):** Pilot file; preserve `OS.Block` (`Add/Remove/Get/IsBlocked/List/Count`), crew protection, dual-key lookup, and event emissions (`21/16/7`).
*   **`Core/FairSort.lua` (`7,398 B` tag -> `17,792 B` readable, `0` events):** Preserve `TieHash`, `StateRank`, `IsLetDownActive`, `QuickRidePrice`, `SortLocations`, `ShouldReplace`, `Merge` (incl. `v0.5.2` Fix 4), and 9-field `Sort` comparator (`44/36/14`). Keep inner-loop locals for `sf_bench.mjs`.
*   **`Core/Places.lua` (`15,060 B` tag -> `22,965 B` readable, `0` events):** Format `CATALOG` (column-0 closing `}` convention, double-quoted 5-/6-arg `P(...)`, zero comments inside `P(...)`), coordinates, token normalization, and `_zoneStrip`/`aliases` fields (`54/35/6`).
*   **`Core/TestMode.lua` (`10,707 B` tag -> `23,504 B` readable / `10,877 B` min, `1` event):** Preserve `OnRiderBook` 3-parameter signature, sandbox timers, synthetic fixtures (0 collisions with `BANNED_NAMES`), and `v0.5.2` `lastCompletedSum`/`lastCompletedMss` teardown cleanup (`41/35/15`).
*   **`Core/Init.lua` (`55,023 B` tag -> `112,454 B` readable / `55,092 B` min, `10` WoW events, `122` Init `OS` exports / `141` total):** Un-hoist pooling locals and group independent subsystems (defaults/`EnsureDB`, event bus, secret helpers, money/templates, channels/`ChannelOutbox`, audio/focus sound, ruleset learning, `driverLog` & stats import) across `6` `;(function()` IIFEs plus `do...end` scopes, achieving `78/49/27`. Keep single-line `rawget(_G, "ChatFrame" .. idx)`, sole `SwapChatChannelsByChannelIndex` site, `OS.VERSION = "0.5.2"`, `schemaVersion = 2`, and all live `OS._*` fields.
*   **Wave 1 Gate:** `fairness_audit.py` + extended `17n` + `run_lua_tests.mjs` (`17/17`) + `parity_v052b.mjs --baseline-ref refs/tags/v0.5.2 --scenarios P0,P1 --check-minified` + local/scratch `v52_t1..t6` & `sf_bench.mjs` (`OVER_50MS = 0`).

### Wave 2: Self-Contained Adapters (5 Files, `52,284 B` Tag Baseline -> `122,574 B` Readable)

Order: `Adapters/ExternalStubs.lua` -> `Adapters/WyftBridge.lua` -> `Adapters/PublicChat.lua` -> `Adapters/SummonersUnion.lua` -> `Adapters/Native.lua`.

*   **`Adapters/ExternalStubs.lua` (`196 B` tag -> `669 B` readable, `0` events) & `Adapters/WyftBridge.lua` (`279 B` tag -> `939 B` readable, `0` direct / `12` via factory):** Clean multi-line formatting preserving registration order and `wyft` config.
*   **`Adapters/PublicChat.lua` (`10,989 B` tag -> `23,054 B` readable, **`5` WoW events**: `CHAT_MSG_CHANNEL`, `CHAT_MSG_SAY`, `CHAT_MSG_YELL`, `CHANNEL_UI_UPDATE`, `CHAT_MSG_CHANNEL_NOTICE` — never registers `CHAT_MSG_WHISPER`, plus defensive `CHAT_MSG_WHISPER` guard):** Descriptive filter tables (`SUMMON_WORDS`, `EXCLUDE_WORDS`, `SELL_WORDS`, `INVITE_WORDS`, `BUY_WORDS`), money parser, sole `SendChatMessage` call site, `SendWhisperSafe`, `OpenWhisper`, `PostAd`/`PostServicesAd`/`PostGeneralAd`, `TryWhisperBack`, and dot-syntax `host.ReportDriver` (`41/40/9`).
*   **`Adapters/SummonersUnion.lua` (`18,319 B` tag -> `45,219 B` readable / `20,264 B` min [`+1,945 B` `state.*` overhead], `15` WoW events):** Un-hoist pooling locals and group the 16 mutable state locals into one compact `local state` table, dropping peak `uv51` from `55` to `25` (`80/80/25`). Keep code, strings, and comments free of `SUMUNION_FORBIDDEN_PATTERNS`.
*   **`Adapters/Native.lua` (`22,501 B` tag -> `52,693 B` readable, `9` WoW events):** Split `HandleMessage` into per-packet sub-handlers (`HandleBeaconD`, `HandlePingQ`, `HandleWhisperRide`, `HandleCapHit`) and un-hoist literals, dropping `HandleMessage` to `22` uv51 (file peak `37` in `CHAT_MSG_CHANNEL_NOTICE`, `120/97/37`). Preserve **19-field (`21`-token)** `D` beacon codec, `Q` `0.5..2.5s` jitter, `T` probe, `W` bounty, and `v0.5.2` Fix 3 recovery.
*   **Wave 2 Gate:** `fairness_audit.py` + extended `17n` + `run_lua_tests.mjs` (`17/17`) + `parity_v052b.mjs --baseline-ref refs/tags/v0.5.2 --scenarios P0,P1,P2 --check-minified` + local/scratch `v52_t1..t6`.

### Wave 3: Engine Layer (3 Files, `157,829 B` Tag Baseline -> `335,273 B` Readable)

Order: `Engine/AdapterHost.lua` -> `Engine/Rider.lua` -> `Engine/Driver.lua`.

*   **`Engine/AdapterHost.lua` (`34,742 B` tag -> `80,204 B` readable, `2` events):** Un-hoist pooled string literals, dropping `ConnectionHealth` to `17` uv51 and file max to `26` (`83/59/26`); preserve all 40 exports, `isMageScroll` handling, `v0.5.2` `GetDrivers(dest, includeAll, objective)` & `HOST-BUG-01` fix, and exact **`hv`/`hc` upvalues** inside `OS.SmarterFilter`.
*   **`Engine/Rider.lua` (`53,833 B` tag -> `109,769 B` readable / `53,483 B` min, `28` events):** Un-hoist pooling/numeric locals, move single-caller helpers inside callers, and scope event handler blocks via `do...end` / IIFEs, achieving `120/108/32`. Preserve all 26 methods, `_atTimer`/`_as`/`_es`, `paidQrPrice`, and `OpenTradeWithDriver` fix.
*   **`Engine/Driver.lua` (`69,254 B` tag -> `145,300 B` readable / `67,864 B` min, `36` WoW events):** Un-hoist pooling/shadowed locals, split `NextButtonPlan` and `HandleRideRequest` helpers, and scope event blocks in `do...end` / `;(` IIFEs, achieving `71/70/31`. Preserve all `55` methods (`67` keys), `v0.5.2` features (`CanInvite()`, `TipInfo`, `BuildThanksText`, `ThankCompleted`, canonical completion record, copper-delta stats), and live hooks (`_bgKick`, `_atAsked`, `_IsBgFree`, `_PumpBgFree`, `ScanRoster`). Never mention banned ToS API names in comments.
*   **Wave 3 Gate:** `fairness_audit.py` + extended `17n` + `run_lua_tests.mjs` (`17/17`) + `parity_v052b.mjs --baseline-ref refs/tags/v0.5.2 --scenarios P0,P1,P2,P3 --check-minified` + local/scratch `v52_t1..t6` & `sf_bench.mjs` (`OVER_50MS = 0`).

### Wave 4: Wuber Bridge & Standalone UI Modules (6 Files, `163,439 B` Tag Baseline -> `350,033 B` Readable)

Order: `Adapters/WuberBridge.lua` -> `UI/Theme.lua` -> `UI/StepBar.lua` -> `UI/MinimapButton.lua` -> `UI/WorldMapPins.lua` -> `UI/QuickBookMenu.lua`.

*   **`Adapters/WuberBridge.lua` (`66,618 B` tag -> `151,467 B` readable, `12 + 3` WoW events):** Rename instance state `local g` -> `local s` and split `HandleMessage` packet kinds into `A.onD`/`onX`/`onQ`/`onK`/`onW`/`onWh`, dropping `HandleMessage` to `25` uv51 and file peak to `32` (`123/119/32`). Preserve `16/min` whisper-discovery cap (`17s-3a`), `33` adapter keys (`wb._wd`; `wb.{L,M,R}` does not exist on `WuberBridge`), `OS._wuberScan.{a,b,c,f,l,r,s,t,x}` + per-slot bucket keys, VIP stripping, `v0.5.2` Fix 2 `IsConflictLoaded()`, and comment-safety against raw banned-name scans.
*   **`UI/Theme.lua` (`17,718 B` tag -> `36,587 B` readable, `0` events, `30` exported keys), `UI/StepBar.lua` (`9,203 B` -> `18,082 B`, `0` events), `UI/MinimapButton.lua` (`6,767 B` -> `13,890 B`, `1` event):** Clean readable rewrite preserving `IsClassic()`, `btn._osWowBtn.{L,M,R,H}`, `._osHoverRim` (`nil` on glow buttons), `_os*` hooks, B-52 `_osAnimDriver`, and zero `:SetAlpha(0)`.
*   **`UI/WorldMapPins.lua` (`31,738 B` tag -> `65,157 B` readable, `2` events, 4 singletons + 64 pooled pins, `80/51/28`):** Preserve `17t-2` raw-text ban (neither code nor comments may contain `:SetAlpha(0)` or `SetBackdrop(`).
*   **`UI/QuickBookMenu.lua` (`31,395 B` tag -> `64,850 B` readable, `0` events):** Un-hoist `Build` strings and use `do...end`/sub-builder scoping, achieving `98/60/16` (`Build <= 16` uv51); preserve `MainWindow.Helpers` consumption and `NewMockTexture` compatibility (no `SetAllPoints` on textures).
*   **Wave 4 Gate:** `fairness_audit.py` + extended `17n` + `run_lua_tests.mjs` (`17/17`, incl. `17t-2`) + `parity_v052b.mjs --baseline-ref refs/tags/v0.5.2 --scenarios P0,P1,P2,P3,P4 --check-minified` + local/scratch `v52_t1..t6`.

### Wave 5: `UI/MainWindow.lua` & Final Release Verification (1 File, `139,690 B` Tag Baseline -> `262,239 B` Readable)

*   **`UI/MainWindow.lua` (`7` WoW events, `139,690 B` tag -> `262,239 B` readable / `140,405 B` min, achieved `134/90/33`):** Un-hoist pooled string/font/anchor locals and eliminate shadowed declarations using `do...end` blocks plus `7` `;(function()` IIFEs (`Stats`, `Channels`, `Messages`, `Competition`, `Import`, `Sounds`, `Resize`) alongside top-level `Reach` and `ResetStats` modals. Preserves all `33` methods (`62` keys), `UI.Helpers.*`, `UI.panels.*`, `5` top-level tabs (`Drive` includes `Setup` | `Statistics` sub-view), Split HUD + global HUD/button frame names (`OpenSummonMiniHud`, `OpenSummonMageMiniHud`, `OpenSummonMageQueueDrawer`, `OpenSummonRideActionBtn`), keybinds, single-line `rawset(_G, "BINDING_NAME_CLICK ...", ...)`, `_os*` hooks, and all `v0.5.2` UI intact.

### Verification Gates (Final Release Matrix — CI vs Local/Release vs Local/Scratch)

1.  **Gate 1 — Standalone Policy, Dual-Mode Budget Audit & Packager Unit Tests (`CI-Enforced`):**
    *   `python tests/fairness_audit.py` (`Python >= 3.10`, source mode: `raw=1,253,234 B < 2,048 KiB`, `stripped=957,326 B < 1,400 KiB`, `0` violations).
    *   `python scripts/package_addon.py --check --strict-budget --verify` (CI) and `--out dist/OpenSummon --strict-budget --verify` + `python tests/fairness_audit.py --root dist/OpenSummon --release-budget` (`release=606,792 B < 614,400 B`, `605,521 B` Lua, `7,608 B` headroom, `0` violations).
    *   `python -m unittest tests/test_package_addon.py` (`37` tests PASS).
2.  **Gate 2 — Extended Lua 5.1 Ceilings (`17n`, `CI-Enforced`) & Real C Lua 5.1 Cross-Check (`Local/Release`):**
    *   `node tests/run_lua_tests.mjs --limits-only` on BOTH `OpenSummon/` (`20/20` PASS, `warnings=0`, peak `134/119/37/122/0`) and `OPENSUMMON_ADDON_DIR=dist/OpenSummon` (`20/20` PASS, `warnings=14`, peak `190/178/55/181/0`, `MainWindow.lua` `190/146/55/150/0`).
    *   Real PUC-Rio C Lua 5.1 (`lupa.lua51` via Python `3.11.9` at `C:\Users\Fernando-PC\AppData\Local\Programs\Python\Python311\python.exe`, Loop 2 `#2568` & `#2581`): **`40/40` PASS** (`20/20` readable + `20/20` `dist/` minified, `1,894` `Proto`s each, `0` `upsList`/`maxLoc`/`maxLocVars` diffs vs Fengari, C51 `dist/` peaks `loc=178/lv=190/uv=55/stk=181/k=455`, `MainWindow.lua` `146/190/55/150/331`, 20-file runtime boot `ADDON_LOADED`/`PLAYER_LOGIN` `EXACT_PARITY = True`).
3.  **Gate 3 — Full Core & Feature Suites (`CI-Enforced` Readable; `Local/Release` Packaged & `Local/Scratch` Probes):**
    *   **CI-Enforced:** `node tests/run_lua_tests.mjs` (`17/17` PASS on readable `OpenSummon/`).
    *   **Local/Release:** `OPENSUMMON_ADDON_DIR=dist/OpenSummon node tests/run_lua_tests.mjs` (`17/17` PASS on packaged output).
    *   **Local/Scratch (external/gitignored):** Run `v52_t1..t6` and regression probes on both `OpenSummon/` and `dist/OpenSummon/` (Loop 1 removal of `ClearAutoTradeGuard`, `PlayAlert`, `NewId`, `Split` from `OS_HOIST_WHITELIST` ensures `v52_t6` and `bg_t7_tm` pass on `dist/`).
4.  **Gate 4 — 3-VM Side-by-Side Differential Parity (`Local/Release`):**
    *   `node tests/parity_v052b.mjs --baseline-ref refs/tags/v0.5.2 --check-minified` -> Exit `0`, `5/5 scenarios, 0 diffs` across VM A (`refs/tags/v0.5.2` @ `bea2d73`), VM B (readable `v0.5.2b`), and VM C (`dist/OpenSummon`) across `P0–P4`.
5.  **Gate 5 — Performance, Memory & Asset Parity (`Local/Scratch` & `Local/Release`):**
    *   Solo `sf_bench.mjs` (`OVER_50MS = 0`) and solo `v052_perf_baseline.mjs` (`RefreshDrive <= 5.0 ms`, `GetDrivers <= 0.2 ms`, `SetBackdropDelta = (0, 0)`, `Errors = 0`) on both `OpenSummon/` and `dist/OpenSummon/`.
    *   Verbatim SHA-256 parity across `refs/tags/v0.5.2`, `OpenSummon/`, `dist/OpenSummon/`, and ZIPs on `OpenSummon.toc` (`800 B`), `Bindings.xml` (`471 B`), `Media/logo64.tga` (`14,232 B`), `Media/pin_drop.tga` (`14,806 B`).
6.  **Gate 6 — Deterministic Packaging & Local WoW Forever Deploy (`Local/Release`):**
    *   `python scripts/package_addon.py --skip-minify --zip %TEMP%\OpenSummon-0.5.2-readable.zip --verify` (audits in `--mode source`) & `--zip %TEMP%\OpenSummon-0.5.2-min.zip --strict-budget --verify` (`24` deterministic entries matching `.pkgmeta`; target `%TEMP%` to avoid leaving untracked ZIPs inside `dist/`).
    *   `scripts/deploy.ps1` (readable) and `scripts/deploy.ps1 -Packaged` (`dist\OpenSummon`, verifying containment/`ReparsePoint`/`-LiteralPath`/byte-parity guards) -> owner in-game `/reload` check: `0` Lua errors, verify `/os status`, `/os fairness`, `/os testmode`, keybinds, and `GetAddOnMemoryUsage("OpenSummon")`.
