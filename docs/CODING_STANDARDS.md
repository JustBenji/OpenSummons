# OpenSummons Coding Standards

Authoritative Lua 5.1, *World of Warcraft: Forever* (`Interface: 16001`), module-boundary, and audit-safety rules for `OpenSummon/`.

## 1. Single Sources of Truth (Do Not Duplicate)

This document defines code-level engineering standards only. Do not copy or restate rules owned by:

- **[FAIRNESS.md](../FAIRNESS.md)** — Zero-VIP contract, `FairSort` 9-field sort order, Quick Ride pricing, and bridge fairness policy.
- **[PROTOCOL.md](PROTOCOL.md)** — `OPENSUM` v1 and `SUMUNION` v1 packet formats, ride stages, rate limits, and blocklist semantics.
- **[ADAPTERS.md](ADAPTERS.md)** — Adapter lifecycle interface, normalized sighting schema, and per-adapter transport rules.

## 2. Clean-Room MIT License & Attribution

- OpenSummons is clean-room **MIT-licensed** software ([LICENSE](../LICENSE), `## X-License: MIT`).
- **Zero GPL-3.0 code copying:** Never copy, translate, or adapt GPL-3.0 or proprietary third-party addon code into `OpenSummon/`. Interop bridges are written strictly clean-room from public wire behavior or MIT-licensed specifications.
- **Required MIT attribution:** Preserve the attribution header crediting **The Summoners Union** (`MIT License, Copyright (c) 2026 OrganicCarrots`) in `OpenSummon/Adapters/SummonersUnion.lua`.

## 3. Lua 5.1 & WoW Forever (`Interface: 16001`) Rules

WoW Forever embeds **Lua 5.1**, while local automated tests run on **Fengari (Lua 5.3)**. Every `.lua` file under `OpenSummon/` must remain valid Lua 5.1 in both runtimes.

### 3.1 Forbidden Lua 5.2+ / 5.3+ Syntax & Stdlib

`tests/fairness_audit.py` and `scripts/package_addon.py` reject the following Lua 5.2+/5.3+ constructs:

- **Syntax, literals & operators:** `goto`, `::label::`, empty statements `;;`, hexadecimal float literals (`0x...p...` in `fairness_audit.py`; exponent-less `0x1.8` / `0x.8` / `0x1.` in `package_addon.py`), floor division `//`, bitwise shifts `<<`/`>>`, bitwise AND `&`, bitwise OR `|`, and bitwise `~` (only inequality `~=` is valid in Lua 5.1).
- **Short-string escapes:** Lua 5.2+/5.3+ escapes `\z`, `\xHH`, and `\u{...}` (rejected by `fairness_audit.py`'s token scanner).
- **Stdlib APIs:** the Lua 5.2+ unpack helper on `table` (always call global `unpack` directly), `table.move`, `utf8.*`, `string.pack`, `string.unpack`, and `bit32.*`.
- **Lua 5.2+ unpack regex pitfall:** Defensive fallback idioms that reference the Lua 5.2+ unpack helper (even behind `unpack or ...`) fail `fairness_audit.py`'s static regex check. Always call Lua 5.1's global `unpack(...)` directly and refer to the newer API in prose simply as `"Lua 5.2+ unpack"`.

### 3.2 Lua 5.1 `;(` Ambiguous-Call Rule (Not Caught by Fengari)

Lua 5.1 rejects a statement ending in an expression or function call followed on the next line by a parenthesized expression with `ambiguous syntax (function call x new statement)`. Fengari (Lua 5.3) compiles this silently, so the defect only surfaces when WoW Forever loads the addon.

Always prefix any statement-leading `(` — including standalone IIFEs — with a leading semicolon `;` in both readable source and packaged output:

```lua
-- Bad: compiles in Fengari (Lua 5.3), fails to load in WoW Forever (Lua 5.1)
local ready = initModule()
(function()
  registerHandlers()
end)()

-- Good: unambiguous in both Lua 5.1 and Fengari
local ready = initModule()
;(function()
  registerHandlers()
end)()
```

Additional lexer hazards to avoid:

- Separate unary minus from binary minus with a space (`a - -b`), never `--b` (starts a line comment).
- `---[[` begins a single-line comment in Lua 5.1, not a long block comment (`--[[`).

## 4. Unified Lua 5.1 VM Ceilings & Reduction Order

WoW Forever enforces hard per-prototype Lua 5.1 VM limits at chunk compile time. Extended subtest `17n` in `tests/run_lua_tests.mjs` (`--limits-only`) verifies every `Proto` across all 20 `.toc` files:

| Metric | Hard Fail (`17n`) | Soft Target | Notes |
|---|---:|---:|---|
| Declared locals (`p.locvars.length`) | `<= 200` | `<= 160` | Total local declarations in a single `Proto` |
| Simultaneous active locals (`peakActive`) | `<= 200` | `<= 160` | Exact `startpc`/`endpc` interval peak (matches C Lua 5.1 `nactvar`) |
| Lua 5.1 upvalues (`uv51`) | `<= 60` | `<= 45` | Excludes Fengari's synthetic `_ENV` upvalue |
| Stack size (`p.maxstacksize`) | `<= 250` | `<= 180` | Prevents Lua 5.1 register overflow |
| Local `_ENV` declarations (`envLocVars`) | `=== 0` | `0` | Lua 5.1 has no lexical `_ENV` |

### 4.1 Three-Tier Ceiling Reduction Order (Avoid Table-Key Bloat)

Never solve local or upvalue pressure by dumping flat constants or public `OS.MainWindow` keys into multi-byte `Const.*` / `Helpers.*` lookup tables. String table keys cannot be alpha-renamed by `scripts/package_addon.py`, inflating packaged release bytes toward the `600 KiB` cap and adding `OP_GETTABLE` overhead in hot paths (`sf_bench.mjs` requires `OVER_50MS = 0`).

Reduce local/upvalue counts strictly in this order:

1. **Tier 1 — Un-hoist & de-shadow first (`0` key bloat, `0` `GETTABLE` cost):** Remove minified string/number/stdlib pooling locals and redundant shadowed re-declarations.
2. **Tier 2 — Lexical scoping second (`0` key bloat):** Group independent subsystems, event registrations, and modal/tab builders into `do ... end` blocks, `;(function() ... end)()` IIFEs, and focused sub-builders or per-packet sub-handlers so locals expire at block end and inner closures capture fewer upvalues.
3. **Tier 3 — Compact state table only where a single instance already exists:** Group cohesive mutable runtime state into one local state table *only* where a single per-module/per-instance table naturally belongs (for example, `Adapters/WuberBridge.lua`'s `local s` per-instance state table inside `CreateWuberCompatBridge`, or `Adapters/SummonersUnion.lua`'s `local state` table holding 16 cohesive state fields alongside its channel/pacer locals).

## 5. Formatting, Encoding & Naming

- **Encoding & line endings:** UTF-8 without BOM, LF-only (`\n`, `0` CR bytes), single trailing LF at EOF.
- **Indentation:** 2 spaces; no tabs.
- **Module header:** Begin every TOC module with `local _, OS = ...`.
- **Naming:**
  - `PascalCase` — exported modules, public `OS.*` functions, and submodule methods (`OS.FairSort.SortLocations`).
  - `camelCase` — local variables, parameters, and private local functions (`activeRide`, `parseStrictCopper`, `parsePriceInput`).
  - `UPPER_SNAKE_CASE` — module constants and immutable lookup tables (`GENERAL_MIN_COOLDOWN`, `EXCLUDE_WORDS`, `STAGE_RANK`).
  - `_prefix` — internal fields/hooks (preserve every live hook in Section 8 verbatim).
- **Section banners & comments:** Use `-- ==== Section Name ====` for major module divisions. Comments explain *why* (WoW Forever quirks, protocol guarantees, combat-lockdown constraints, fairness invariants), not what the next line mechanically executes.
- **Version parity:** `## Version:` in `OpenSummon/OpenSummon.toc` must match `OS.VERSION` in `OpenSummon/Core/Init.lua`.

## 6. Audit-Safe Comments & Static Scan Traps

`tests/fairness_audit.py` and `tests/run_lua_tests.mjs` run static checks at three lexical layers. Respect each layer when writing code or comments:

| Check / Rule | Scan Layer | Trap & Required Practice |
|---|---|---|
| `BANNED_NAMES` | `raw` (incl. comments) | Scans lowercase raw file text for banned player/character names under the Zero-VIP contract. Never quote banned names in comments, strings, or test fixtures. |
| `BANNED_VIP_PATTERNS` | `raw` (incl. comments) | Case-insensitive scan for banned VIP/creator/routing/proof identifiers. Describe VIP-stripping behavior in plain English (e.g. "discards third-party priority/proof fields") without naming banned symbols. |
| `BANNED_TOS_PATTERNS` | `raw` (incl. comments) | Scans raw text for the 28 Blizzard ToS-unsafe APIs (automated trade acceptance/money actions, automated mail, macro/script execution, protected spell/item/action casts, protected target/movement calls, and dynamic code-loading/environment APIs). Describe ToS boundaries in plain English; never write the banned API tokens in comments. (`load(` is also blocked on `code`.) |
| `17t-2` on `UI/WorldMapPins.lua` | `raw` (incl. comments) | `tests/run_lua_tests.mjs` scans raw `UI/WorldMapPins.lua` for `:SetAlpha(0)` and `SetBackdrop(`. Neither code nor comments in that file may contain those substrings. Across all files, `fairness_audit.py` also blocks `SetAlpha(0)` on `code` — use `:Hide()` / `:Show()`. |
| `SUMUNION_FORBIDDEN_PATTERNS` | `code_with_strings` | Blocks references to the third-party Summoners Union SavedVariables global, its channel-reordering helper, `1~Q` query payloads, and `1~[FRXYB]~` flag/sync payloads. Keep them out of strings, code, and comments. |
| `SwapChatChannelsByChannelIndex` | `code_with_strings` | Permitted **only** in `Core/Init.lua` (`OS.PushAddonChannelsBehindServer`). |
| `SendChatMessage` | `code` | Permitted **only** in `Adapters/PublicChat.lua`. |
| `_ENV`, `_G` access & single-line `rawget/rawset(_G, ...)` | `code` / `code_with_strings` | `_ENV` references (`ENV_REF_PATTERN`), `_G[...]` dynamic indexing (`DYNAMIC_GLOBAL_PATTERN`), and non-dot/aliased `_G` access (`GLOBAL_G_REF_PATTERN`) are forbidden everywhere; only `_G.<field>` dot access and the **4 allowlisted single-line sites** (`Core/Init.lua`: 1 `rawget(_G, "ChatFrame" .. ...)`; `UI/MainWindow.lua`: 3 `rawset(_G, "BINDING_NAME_CLICK ...", ...)`) are permitted. `RAW_GLOBAL_CALL_PATTERN` captures the second argument with `[^,\)\n]+` against the `ChatFrame` / `BINDING_NAME_CLICK` allowlist, so all 4 sites **must stay on a single line** in both readable and minified output. |
| `Core/Places.lua` `CATALOG` layout | `tokens` (`tokenize_lua51`) | `check_places_collisions()` tokenizes `Core/Places.lua` with `tokenize_lua51(src)` and matches `local CATALOG = { ... }` by brace depth (`depth == 0`) with 5-arg `P("key", "name", "kind", "faction", "zone")` or 6-arg `P("key", "name", "kind", "faction", "zone", { ... })` calls (5 required double-quoted string args plus optional 6th `{ ... }` aliases table). Keeping inline comments out of `P(...)` and closing `CATALOG` with column-0 `}` remain source style conventions, and `scripts/package_addon.py` preserves `CATALOG`, `P(...)` parentheses, and column-0 `\n}` via `catalog_close_braces`. |

## 7. Architecture, Secret Safety & SavedVariables

### 7.1 `.toc` Load DAG & Boundaries

`OpenSummon/OpenSummon.toc` defines a strict one-way load DAG across the 20 Lua files (`0` orphan `.lua` files allowed; `Bindings.xml` is auto-loaded by WoW and must **not** appear in `.toc`):

```text
Core (1-5) -> Engine (6-8) -> Adapters (9-14) -> UI (15-20)
```

- Lower layers must not assume higher layers exist at file-load time; cross-layer notifications flow through `OS.On` / `OS.Emit` or runtime checks.
- `Adapters/PublicChat.lua` parses channel/say/yell only (never `CHAT_MSG_WHISPER`).
- UI escape-key dismissal uses `UISpecialFrames` only (zero `SetPropagateKeyboardInput`).

### 7.2 Dot-Syntax `AdapterHost` Callbacks

All callbacks exposed on the `host` table passed to `Adapter:Init(host)` (`host.ReportDriver`, `host.OnIncomingRequest`, `host.OnRideEvent`, `host.RemoveDriver`, `host.IsEnabled`, `host.HasStructuredDriver`, `host.GetSightingCount`) use **dot syntax** (`.`), never colon syntax (`:`). See [ADAPTERS.md](ADAPTERS.md).

### 7.3 WoW Secret-Value & Input Sanitization (`Core/Init.lua`)

WoW Forever may pass tainted/secret values through chat, addon messages, or unit APIs. Never run string operations, comparisons, or formatting on untrusted inputs without passing through the `Core/Init.lua` guards:

- `OS.IsSecret(v)` — returns `true` if `v` is a secret value.
- `OS.Plain(v, fallback)` — returns `fallback` when `v` is secret, else `v`.
- `OS.Str(v, fallback)` — safe string coercion (`fallback or ""` on secrets/unsupported types).
- `OS.Num(v, fallback)` / `OS.OptNum(v)` — safe finite-number parsing (rejects secrets, `NaN`, and `±inf`; `OptNum` returns `nil`, `Num` returns `fallback or 0`).
- `OS.Sanitize(v, maxBytes)` — strips control chars, `~`, and `|`, collapses whitespace, trims, and UTF-8-safely caps at `maxBytes`.
- `OS.CleanTpl(v, maxBytes, default)` — validates non-secret string, runs `OS.Sanitize(v, maxBytes)`, and falls back to `default or ""` when blank.

### 7.4 `OpenSummonDB` SavedVariables Longevity (`schemaVersion = 2`)

- `OpenSummonDB` uses `schemaVersion = 2` (and `OpenSummonDB._osDefaultsApplied`).
- **Additive-only keys:** Never rename, repurpose, or delete existing `OpenSummonDB` keys within `schemaVersion = 2`. New keys must be added with defaults in `OS.DEFAULTS` and backfilled safely by `EnsureDB` so existing profiles load cleanly across upgrades and rollbacks.

## 8. Key Live Internal Hooks (Preservation Contract)

Test suites (`tests/run_lua_tests.mjs`, diagnostic probes) and cross-module callers depend directly on these internal keys, frame properties, and upvalue names. Preserve them verbatim during refactors; `scripts/package_addon.py` locks `PRESERVE_NAMES = frozenset({"OS", "CATALOG", "P", "hv", "hc"})`.

| Module | Live Internal Hooks / Upvalues (Must Preserve Verbatim) | Consumers |
|---|---|---|
| `Core/Init.lua` | `OS.VERSION`, `_G.OpenSummon`, `OpenSummonDB._osDefaultsApplied`, `OS._focusSoundPending`, `OS._focusAudioBusy`, `OS._suppressNotFoundUntil`, `OS.db.stats._focusAudioBackup`, `__OS_TEST_ERRORS` | `run_lua_tests.mjs`, `UI/MainWindow.lua` |
| `Core/Places.lua` | Catalog entry fields `key`, `name`, `kind`, `zone`, `aliases`, `_n`, `_z`, `_zoneStrip` | `Engine/Rider.lua`, `Engine/AdapterHost.lua` |
| `Engine/AdapterHost.lua` | Local upvalues **`hv`** (haystack version) and **`hc`** (haystack cache) inside `OS.SmarterFilter` (inspected via `debug.getupvalue`) | `tests/parity_v052b.mjs`, `sf_t1_smarter_filter.mjs` (untracked), `package_addon.py` |
| `Engine/Driver.lua` | `Driver._bgKick`, `_atAsked` (`.id`, `.came`), `_IsBgFree`, `_PumpBgFree`, `_FinishBgFree`, `_FlushBgKick`, `_openSince`, `_pendTrade`, `ScanRoster`, `lastCompleted`, `lastCompletedSum`, `lastCompletedMss`; entry flags `_statRec`, `_recCopper`, `_atOpened`, `_atAt`, `_atTries`, `_qrRestricted`, `_suOkSent`, `_testMode`, `thanked` | `Core/TestMode.lua`, `run_lua_tests.mjs`, driver probes |
| `Engine/Rider.lua` | `Rider._atTimer`, `_as`, `_es`, `Rider.active._atOpened`/`_atAt`/`_atTries`, `paidQrPrice`, `_arrivedLocal`, `_needLanded` | `run_lua_tests.mjs`, autotrade probes |
| `Adapters/WuberBridge.lua` / `Adapters/WyftBridge.lua` | **`wb._wd`**, **`wy._wd`** (`adapter._wd`), `adapter._sw`; **`OS._wuberScan`** top-level keys `{a, b, c, f, l, r, s, t, x}` and per-channel bucket keys `{n, md, mn, od, on, pr, pn, sm, p, j, d, c, r}` | `run_lua_tests.mjs`, Wuber/Wyft probes |
| `UI/Theme.lua` | **`btn._osWowBtn.{L, M, R, H}`** *(owned by `UI/Theme.lua`, not `WuberBridge.lua`)*; `._osAccent`, `._osDimmed`, `._osAttention`, `._osAnimDriver`, `._osBgFill`, `._osClassicCard`, `._osHeader`, `._osChrome._accent`, `._osGlowReady`, `._osHoverRim` (`nil` on glow buttons), `._osPressReady`, `._osPressed`, `._osVariant`, `._osWowTab`, `._osSolidTexInit`, `._osBackdropSpec`, `._osLogoTex` | `run_lua_tests.mjs`, `UI/MainWindow.lua`, split-HUD probes |
| `UI/StepBar.lua` | `stepBar.currentStep` | `run_lua_tests.mjs`, split-HUD probes |
| `UI/MinimapButton.lua` | `._osLogoTex`, `._osMmHl`, `._osMmRing`, frame `OpenSummonMinimapButton` | `run_lua_tests.mjs` |
| `UI/WorldMapPins.lua` | `._osDimmed`, `pop._osChrome._accent`, `pop.reqBtn._osAccent`/`_osGlowReady`/`_osAttention`; frames `OpenSummonMapPin`, `OpenSummonMapPopover`, `OpenSummonWorldMapToggle` | `run_lua_tests.mjs` (`17t-2`) |
| `UI/MainWindow.lua` / `UI/QuickBookMenu.lua` | `cb._osLastMacro`, `stepBar._osLastLabels` *(set in `UI/MainWindow.lua`, not `UI/StepBar.lua`)*, `._osTipTitle`, `._osTipBody` *(set in `UI/MainWindow.lua`, not `UI/Theme.lua`)*, `UI.castButtonDirty`, `UI.castScaleDirty`, `UI.riderBtnDirty`, `UI.panels.*`, `UI.Helpers.{MakeLabel, MakeClip, MakeCard, MakeBtn, MakeBox, HasFocusSafe, SetShown}`, `QBM.reqSubmitBtn._osVariant`, global frame names (`OpenSummonMainFrame`, `OpenSummonMiniHud`, `OpenSummonMageMiniHud`, `OpenSummonCastButton`, `OpenSummonMageCastButton`, `OpenSummonRiderHud`, `OpenSummonRiderHudBtn`, `OpenSummonRideActionBtn`, `OpenSummonQueueDrawer`, `OpenSummonMageQueueDrawer`, modals) | `UI/QuickBookMenu.lua`, `run_lua_tests.mjs`, `Bindings.xml`, split-HUD probes |

## 9. Local vs CI Enforcement Matrix

Tagged releases (`.github/workflows/release.yml`) ship readable `OpenSummon/` via `BigWigsMods/packager@v2` (Strategy A) behind a mandatory pre-package gate, while `scripts/package_addon.py` enforces the historical `< 600 KiB` (`614,400 B`) release-code budget (`dist/` stays excluded in `.gitignore` and `.pkgmeta`).

**Prerequisites:** **Python 3.10+** (for `tests/fairness_audit.py` and `scripts/package_addon.py`) and **Node.js** with `fengari` installed via `npm install --prefix tests --ignore-scripts --no-audit --no-fund` (`tests/package.json`) before running any `node tests/*.mjs` or `--verify` gate.

| Gate / Command | What It Enforces | Local Dev | CI / Release |
|---|---|---:|---:|
| `python tests/fairness_audit.py` | Source mode: stripped `< 1,400 KiB` (`1,433,600 B`), raw `< 2,048 KiB` (`2,097,152 B`), zero VIP/ToS/Lua 5.2+/TOC/Bindings/Places/Media errors | Required | Required |
| `node tests/run_lua_tests.mjs --limits-only` | Extended `17n` VM ceilings (`locvars <= 200`, `peakActive <= 200`, `uv51 <= 60`, `maxstacksize <= 250`, `envLocVars === 0`) | Required | Required |
| `node tests/run_lua_tests.mjs` | Full `17/17` Fengari test suite on readable `OpenSummon/` | Required | Required |
| `python -m unittest tests/test_package_addon.py` | Adversarial Lua 5.1 minifier unit fixtures | Packager edits | Required |
| `python scripts/package_addon.py --check --strict-budget --verify` | Clean-room minify dry-run + `< 600 KiB` (`614,400 B`) release budget (`fairness_audit.py --release-budget`) + extended `17n` on packaged output | Pre-PR | Required |
| `OPENSUMMON_ADDON_DIR=dist/OpenSummon node tests/run_lua_tests.mjs` | Full `17/17` suite against minified `dist/OpenSummon` | Release / refactor | Optional / Release |
| `node tests/parity_v052b.mjs --baseline-ref refs/tags/v0.5.2 --check-minified` | 3-VM differential parity (frozen baseline vs readable vs minified) | Refactor waves | Optional / Release |
| Solo `sf_bench.mjs` | Hot-path latency (`OVER_50MS = 0` across `n = 50, 100, 200, 250`) | Perf / sort / filter edits | Local / Manual (untracked) |
| WoW Forever `/reload` (`scripts/deploy.ps1` / `-Packaged`) | In-game `0` Lua errors, `/os status`, `/os fairness`, `/os testmode`, keybinds, `GetAddOnMemoryUsage("OpenSummon")` | Release sign-off | Manual |
