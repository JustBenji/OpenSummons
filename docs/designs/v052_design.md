# OpenSummons v0.5.2 — Driver UX, Tip Detection, Competition View, Persistent Thank & Coexistence

*   **Author:** JustBenji
*   **Status:** Resolved (Stage 1.2 EGM — ready for Stage 2 implementation)
*   **Date:** 2027-01-02
*   **Base Commit:** `406c7df` (`v0.5.1`) + restored `v0.5.2` working-tree base

--------------------------------------------------------------------------------

## Overview

OpenSummons `v0.5.2` builds on `v0.5.1` (`406c7df`) for *World of Warcraft: Forever* (`1.60.1`, `Interface: 16001`, Lua 5.1). Note that all 20 production `.lua` files in `OpenSummon/` are currently single-line minified (full readable de-minification is tracked separately in [v052b_readable_source.md](v052b_readable_source.md) for Issue `#8`).

`v0.5.2` combines an already-landed reliability base (MageSS party-leader/assistant/solo gating, consistent `MageSS` Ride List labels, and four Wuber/Wyft coexistence fixes) with four driver workflow features (`#27`, `#20`, `#21`, `#23`), two Stage 1.1 audit defect fixes (`HOST-BUG-01` and `OpenTradeWithDriver`), and a measured 20-file lossless byte-reclaim ledger summing to `24,418 B` conservative (`29,548 B` full Zero+Low) so total audited addon code stays comfortably below `614,400 B` (`600 KiB`).

The release covers six scoped workstreams:

1.  **v0.5.2 Base (Already Landed in Working Tree):** Enforce party-leader/assistant/solo gating and auto-pause for MageSS (Mage Scroll Service), unify Ride List labeling to `MageSS`, retain all four Wuber/Wyft coexistence fixes, and close two defects found during Stage 1.1 audits (`HOST-BUG-01` in `AdapterHost.lua` and `OpenTradeWithDriver` local shadowing in `Rider.lua`).
2.  **Issue #27 — Native-WoW Custom Messages Split Modal:** Replace the stacked 6-field form in `OpenSummonMessagesModal` with a clean-room native-WoW two-pane split modal (`640 x 510`) featuring a 7-type left menu, single active right editor, transactional `m._drafts` (covering `Reset Message` and `Reset All` until `Save`), 1-click placeholder chips, live formatted preview with worst-case macro byte warning, and explicit `Save`, `Reset Message`, `Reset All`, and `Close` actions.
3.  **Issue #20 — Driver Tip Detection & `tipThanksText`:** Detect tips above the agreed summon fare through one canonical helper `OS.Driver.TipInfo(entry, pct)` using exact integer cross-multiplication against `tipThresholdPct` (`0..500`, default `20%`, presets `0/10/20/50/100%` + `-5/+5%` stepper) and format `tipThanksText` supporting `{paid}` and `{tip}` alongside normal `thanksText`, strictly on player hardware clicks.
4.  **Issue #21 — `"Check competition"` Button & Modal:** Place `"Check competition"` buttons on the Drive Mini HUD (both Warlock/All-in-One and Split MageSS HUDs) and Drive Setup Card 1 Price row, opening `OpenSummonCompetitionModal` (`460 x 444`) with `My Destination` vs `All` filtering, single-pass objective sorting via `AdapterHost.GetDrivers(dest, includeAll, objective)`, active `open` non-full market stats, live updates, and rate-limited `Refresh` via `AdapterHost.PingAll()`.
5.  **Issue #23 — Persistent `"Thank"` / `"Thank Tip"` / `"Thanked"` + `"Dismiss"` on Recent Summons:** Upgrade completed rows in `OpenSummonQueueDrawer` to persistent `"Thank"` / gold `"Thank Tip"` / disabled dim `"Thanked"` alongside `"Dismiss"`, unify completed entries behind a single canonical completion record reference, harden quick-leave and trade-completion races (`<= 5s` `_pendTrade` TTL, copper-delta stats), protect unexpired unthanked rows from eviction by newer thanked rows, preserve `30s` expiry and `Clear`, and send whispers strictly on hardware clicks through `PublicChat.SendWhisperSafe`.
6.  **Measured Byte, Performance & Lua 5.1 Budget Trims:** Baseline audited code is `613,815 B` (`585 B` under `614,400 B`), while `UI/MainWindow.lua` sits at `195/200` locals and `55/60` Lua 5.1 upvalues (`56` raw Fengari with `_ENV`) and `Engine/Driver.lua` sits at `185/200` active locals (`195` declared) and `56/60` Lua 5.1 upvalues. Phase 0 executes verified lossless trims (`24,418 B` conservative across all 20 files), Option A-SweetSpot scoping in `MainWindow.lua` (using the `MiniHud` `do...end` sibling rule), Group B scoping in `Driver.lua`, and `AdapterHost.SmarterFilter` optimizations bringing solo `sf_bench.mjs` from baseline `OVER_50MS = 2` to `OVER_50MS = 0`.

### Terminology, Ecosystem & Minified Symbol Glossary

Because production files are single-line minified until `v0.5.2b`, this document uses semantic names in the high-level architecture and maps exact minified symbols in the Detailed Implementation Plan:

*   **Ecosystem networks & source tags:** `[OS]` = native OpenSummons (`OPENSUM` protocol); `[W]` = Wuber bridge (`Wuber`, paid `>= 1g`); `[WY]` = Wyft bridge (`Wyft`, supports `0c` free rides); `[U]` = Summoners Union bridge (`TheSummonersUnion` / `TSU`, `SUMUNION` `1~S~`); `[Whisp]` = direct whisper booking; `[Chat]` = passive `/Services` or `/General` ad sighting.
*   **Feature terms:** `MageSS` = Mage Scroll Service (resting city teleport via `Scroll of Liminal Passage`); `bgFree` = automatic background invite/finish lane for `0c` free MageSS requests; `{kw}` = driver whisper keyword (default `"summon"`); `ChannelOutbox` = paced outbound addon channel queue in `Core/Init.lua`; `_osDefaultsApplied` = fast-path DB normalization flag on `OpenSummonDB` cleared by `MigrateDB` (`Z`) on every `ADDON_LOADED` and paired with the O(1) `av(e, r)` / `aQ` validator in `EnsureDB()`.
*   **WoW `1.60.1` secret values:** WoW Forever marks certain protected API returns as tainted "secret values" (`issecretvalue(v) == true`) that throw Lua errors on comparison, concatenation, indexing, or `#len`. OpenSummons wraps external values with `OS.IsSecret`, `OS.Plain`, `OS.Str`, `OS.Num`, `OS.OptNum`, `OS.Sanitize`, and `OS.CleanTpl` (`nt`, string/secret-safe template sanitizer with fallback; fail-closed: secrets become `nil`, `0`, `false`, or `""`; `Driver.CanInvite()` fails closed to `false` if group-role APIs return secrets).
*   **Key minified symbols referenced in Detailed Implementation Plan:** `Core/Init.lua` (`Z` = `MigrateDB`, `U` = recursive default fill, `B` = `NormalizeDriver` chain, `av`/`aQ` = O(1) `EnsureDB()` fast-path validator + 15-key spec table incl. `mageScrollPrice`, `nt`/`OS.CleanTpl` = string/secret-safe template sanitizer); `Adapters/WuberBridge.lua` (`O()` = `IsConflictLoaded()`, `A.v`/`A.k` = secondary-channel close/leave outbox helper with `onSent` + `8s` fallback); `Adapters/Native.lua` (`a.tp` = throttle retry timer, `a.mn` = manually-left flag); `Engine/AdapterHost.lua` (`hv`/`hc` = `SmarterFilter` haystack version/cache upvalues, `a8` = `FairSort.Merge` cache builder); `Engine/Driver.lua` (`bh` = completed record builder, `an` = `RecordDriverRide` caller, `aY` = lane-scoped `DismissCompleted`/`ClearLog` matcher, `aq` = non-completion queue removal cleanup); `UI/MainWindow.lua` (`b.Helpers` = shared UI constructors exported to `QuickBookMenu.lua`, `a` = mixed array/keyed constant pool under Option A-SweetSpot, `c` = low-ref helper table with `c.u` = shared adapter badge formatter, `c.j` = `MakeModal`, `c.p`/`c.f`/`c.n`/`c.o`/`c.D`, `aD` = `EnsureMiniHud`, `b.SyncCastButton` = cast button sync, `at` = `RefreshQueueDrawer`, `G`/`v` = queue drawer builder & button click handler, `S` = row button styler).

## The Problem

Drivers running active summoning shifts face five concrete operational problems in `v0.5.1`:

1.  **Unusable MageSS shifts when not party leader/assistant and coexistence friction with Wuber/Wyft:** A non-leader/non-assistant group member could enable or start a MageSS-only shift even though WoW blocks non-leaders from inviting Mages, broadcasting unfulfillable beacons. Meanwhile, players co-loading OpenSummons with Wuber or Wyft hit chat channel swap wars, false `CHAT_MSG_SYSTEM` driver evictions from peer addon probes, stranded `OPENSUM` slot-1 joins after login channel bursts, and stale paused third-party beacons overriding live native `open` sightings (including `AdapterHost.lua` `CountOpenDrivers`/`HasOpenDriverFor` cold-cache divergence `HOST-BUG-01` and cross-destination MageSS bleed).
2.  **Error-prone custom message editing (`#27`):** `OpenSummonMessagesModal` stacks six narrow single-line text boxes with raw `{token}` syntax in labels, no live preview, no insert buttons, no per-message reset, auto-commits on blur (stripping trailing spaces), and no tip thank-you configuration.
3.  **No tip recognition (`#20`):** Drivers receiving generous tips (for example `2g 40s` on a `2g` summon, or `50s` on a `0c` free summon) get the exact same generic thank-you whisper as standard fares unless they pause to type manually.
4.  **Blind pricing while driving (`#21`):** Checking competing prices requires leaving the Mini HUD, switching to the `Ride` tab, scrolling past personal favorites, and returning to `Drive`. Drivers need one click from Drive mode to compare active competitor prices for their destination or across all destinations.
5.  **Missed thank-yous on quick-leave riders (`#23`):** Riders often pay or arrive and drop party within half a second—sometimes before WoW delivers `ERR_TRADE_COMPLETE` or before the driver clicks `OpenSummonCastButton`. `Driver.ScanRoster` moves them to `lastCompleted`, where `v0.5.1` shows only `Dismiss`, drops `paidAmount`/`paid`, and drops late-tip copper from `driverLog` if `_statRec` was already set.

Simultaneously, the addon faces two hard technical ceilings: `613,815 B / 614,400 B` audited code size (`585 B` remaining) and `55..56 / 60` Lua 5.1 upvalues (`195 / 200` locals in `MainWindow.lua`). Adding four features naively would fail `fairness_audit.py` and fail Lua 5.1 compilation at load time in WoW Forever.

## Goals

*   **G1 — Verified v0.5.2 Base & Audit Bugfixes:** Enforce MageSS leader/assistant/solo gating across `Driver.lua` and `MainWindow.lua`, standardize the Ride List `MageSS` badge, retain all four Wuber/Wyft coexistence fixes, fix `HOST-BUG-01` (`AdapterHost.lua`) and `OpenTradeWithDriver` (`Rider.lua`), and cover all base behavior in `v52_t5` and `v52_t6`.
*   **G2 — Accessible Custom Messages Setup (`#27`):** Deliver a clean-room native-WoW split modal (`640 x 510`) covering all 7 message types, transactional `m._drafts` (including `Reset Message` and `Reset All`), 1-click placeholder chips, live preview with worst-case macro byte warning (`"48 B"`), `Save`, `Close`, and `Escape` revert with `0` widget overlaps and `0` post-build `SetBackdrop` calls.
*   **G3 — Exact, Hardware-Click-Only Tip Detection (`#20`):** Persist `driver.tipThresholdPct` (`0..500`, default `20`) and `driver.tipThanksText` (`<= 180 B`), compute tips via one canonical `Driver.TipInfo(entry, pct)` using exact integer cross-multiplication, interpolate `{paid}`/`{tip}` via `FormatMoney(val, "0c")` and `"Free"` for `0c` agreed fares with zero `"Ask"` leakage, and send whispers strictly on hardware clicks.
*   **G4 — Fair, Lazy Competition View (`#21`):** Expose `"Check competition"` on Drive Mini HUD (Warlock and Split MageSS HUDs) and Drive Setup Card 1 opening `OpenSummonCompetitionModal` (`460 x 444`) with `My Destination` vs `All`, single-pass objective sorting (`AdapterHost.GetDrivers(dest, includeAll, objective)`), active `open` non-full market stats, rate-limited `Refresh` (`AdapterHost.PingAll()` without `force`), and zero `RefreshDrive` latency regression when closed.
*   **G5 — Persistent Hardware-Click Thanking (`#23`):** Show `"Thank"` / gold `"Thank Tip"` / disabled dim `"Thanked"` plus `"Dismiss"` on completed rows in `OpenSummonQueueDrawer`, unify completion state via a single canonical record reference, capture quick-leave riders across both `GROUP_ROSTER_UPDATE <-> UI_INFO_MESSAGE` orderings without dropping late-tip stats or false-completing cancelled trades, protect unexpired unthanked entries from eviction by thanked completions, and clear all completed entries on `Driver.Close()`, `PLAYER_LOGOUT`, `ClearLog()`, and `TestMode` teardown.
*   **G6 — Hard Budget, Performance & Audit Compliance:** Keep `tests/fairness_audit.py` passing at `<= 608,000 B` (`< 614,400 B` hard cap, backed by a `24,418 B` measured lossless trim ledger), keep every Lua prototype within Lua 5.1 limits (`locvars <= 200`, `peakActive <= 200`, `uv51 <= 60`, `maxstack <= 250`), maintain `OS.IsSecret` safety on every new boundary, pass `17/17` aligned `run_lua_tests.mjs` suites + `v52_t1..t6`, keep `RefreshDrive <= 5 ms` p50, and improve solo `sf_bench.mjs` from Stage 1.1 baseline `OVER_50MS = 2` to **`OVER_50MS = 0`**.

## Non-Goals

*   **No automatic background whispers on trade completion:** `UI_INFO_MESSAGE` never invokes `SendChatMessage` directly or via timers. Every whisper requires a player hardware click (Cast Button secure macro or Recent Summons `Thank` `OnClick`).
*   **No automatic trade confirmation or gold manipulation:** Zero use of trade-confirmation or gold-mutation APIs.
*   **No multi-entry configurable history/timeout overhaul (Issue #24):** Completed rows stay bounded to `1` slot per HUD lane (`lastCompleted`, `lastCompletedSum`, `lastCompletedMss`) with fixed `30s` expiry and manual `Dismiss`/`Clear`, matching Issue #24's closure and preserving `17x-2` / `17y-5k` single-slot invariants.
*   **No readable 20-file source rewrite in v0.5.2:** Full source de-minification (`Issue #8`), `CODING_STANDARDS.md`, dual-mode `fairness_audit.py`, and `scripts/package_addon.py` belong strictly to `v0.5.2b` ([v052b_readable_source.md](v052b_readable_source.md)).
*   **No `/os comp` slash alias:** Excluded to keep slash-command surface and byte budget lean.
*   **No VIP flags, price-undercutting automation, or competitor booking from the competition modal:** `OpenSummonCompetitionModal` is strictly read-only and follows [FAIRNESS.md](../../FAIRNESS.md).
*   **No GPL code copying or external publish:** All code is clean-room MIT; no `git push`, CurseForge upload, GitHub mutation, or Wuber/Wyft bridge simulations (`sim25_*`/`rev25_*`).

## Open Questions

None. Both Stage 1.1 open items are resolved in this specification:

*   **Byte-budget recovery (formerly Q1):** Resolved via the measured 20-file lossless trim ledger in Workstream 6 (`24,418 B` conservative, `29,548 B` full Zero+Low), projecting `600,117 B` worst-case (`14,283 B` below `614,400 B` and `7,883 B` below the `608,000 B` target).
*   **`sf_bench.mjs` cold-spike baseline (formerly Q2):** Resolved by calibrating the Stage 1.1 baseline (`OVER_50MS = 2`: `n=50 Swamp 60.77 ms`, `n=250 EMI Durotar 61.84 ms`) and landing the measured `AdapterHost.SmarterFilter` optimization (`opt_host.md`: `n=250` cold `22.25 -> 14.41 ms`, warm `9.53 -> 1.94 ms`, `n=350` warm `31.39 -> 2.52 ms`, preserving `hv`/`hc` upvalues) to achieve `OVER_50MS = 0`.

## Critical User Journeys (CUJs)

### CUJ 1: Non-Leader/Non-Assistant Blocked & Auto-Paused on MageSS

*   **Given:** A resting player in a party where another player is party leader and the player is neither party leader nor raid/party assistant (`warlockEnabled = false`, `mageScrollEnabled = true`).
*   **When:** The player tries to enable MageSS in Drive Setup, clicks Start Summon Service, or starts solo and later joins a party as a non-leader/non-assistant.
*   **Then:** Enabling MageSS is rejected with `"Only the party leader (or solo) can enable MageSS."` and starting MageSS-only is rejected with `"Only the party leader (or solo) can start MageSS."` (chat + `UIErrorsFrame`). Joining a party mid-shift as a non-leader/non-assistant pauses a MageSS-only shift immediately (`pauseReason = "not_leader"`) even if `autoPause` is OFF, flushes stats time, stops MageSS beacon flags, and displays `PAUSED (Not leader)` on the Mini HUD and `Not leader` on the Setup badge. Becoming leader/assistant or leaving the party re-evaluates `EvaluateAutoPause()` and auto-resumes the shift when not manually paused.

### CUJ 2: Configuring Custom Messages & Tip Threshold (`#27` + `#20`)

*   **Given:** A driver opens `Settings -> Custom Messages`.
*   **When:** The driver selects `Tip Thanks` from the 7-type left menu, clicks the `20%` preset or `+5%` stepper, clicks the `{tip}` and `{rider}` placeholder chips, inspects the live preview and byte count (`"48 B"` + macro-cap check), and clicks `Save`.
*   **Then:** The tokens insert at cursor without stripping trailing spaces, the live preview immediately renders formatted copper (`"+40s on 2g"` -> `"Thanks for the 40s tip, TestRider! Safe travels."`), `Reset Message` resets only the active text draft in `m._drafts` without altering `tipThresholdPct` or writing `OpenSummonDB`, `Save` sanitizes and commits all 7 drafts plus `tipThresholdPct` to `OpenSummonDB` and refreshes `OpenSummonCastButton` (or defers cleanly in combat), and `Close` discards all unsaved drafts without mutating `OpenSummonDB`.

### CUJ 3: Tipped Trade & Hardware-Click Tip Thank (`#20`)

*   **Given:** A Warlock shift at `2g` (`20000c`) with `tipThresholdPct = 20` and a rider at `stage = "arrived"`.
*   **When:** The rider trades `2g 40s` (`24000c`) and `ERR_TRADE_COMPLETE` fires.
*   **Then:** Zero whispers are sent automatically. `Driver.TipInfo(entry)` evaluates `tip = 4000`, `4000 * 100 >= 20000 * 20` (`true`), prints a local tip notice, switches `OpenSummonCastButton` to gold accent (`"gold"`, taking priority even on MageSS rides) `"Thank Tip: <rider> (+40s)"` with the word-boundary-truncated `tipThanksText` macro (`<= 255 B` with `/uninvite` preserved), and on the driver's single hardware click executes the whisper and stamps `thanked = true` so the Recent Summons entry shows disabled dim `"Thanked"`.

### CUJ 4: Checking Competition Prices from Drive Mode (`#21`)

*   **Given:** A driver (Warlock or non-Warlock MageSS host) is configuring an Orgrimmar shift in Drive Setup or actively running the Drive Mini HUD.
*   **When:** The driver clicks `"Check competition"`, reviews competing Orgrimmar drivers sorted via `AdapterHost.GetDrivers(dest, false, true)` (`StateRank` -> priced -> cheapest-first, `magePrice` for MageSS-only hosts), toggles to `All`, and clicks `Refresh`.
*   **Then:** `OpenSummonCompetitionModal` opens with zero internal widget overlaps (movable beside the Mini HUD, never parented to `OpenSummonCastButton`), excludes the driver's own character, shows your shift price alongside active `open` non-full market `Low / Med / High` and how many active `open` competitors are cheaper, sends `AdapterHost.PingAll()` (without `force`) respecting the `20s` cooldown (`"Refresh Ns"`), and updates live on `DRIVERS_CHANGED` strictly while shown.

### CUJ 5: Thanking a Quick-Leave Rider from Recent Summons (`#23`)

*   **Given:** A rider arrives, completes a `2g 50s` trade on a `2g` shift (or a `50s` tip on a `0c` free summon), and leaves the party immediately—even if `GROUP_ROSTER_UPDATE` fires 50ms before `UI_INFO_MESSAGE` (`ERR_TRADE_COMPLETE`).
*   **When:** `ScanRoster` moves the rider into the single canonical completion record referenced by `lastCompleted`, the lane slot, and `_pendTrade.entry`; `UI_INFO_MESSAGE` arrives shortly after; the driver then clicks the gold `"Thank Tip"` button on the Recent Summons row.
*   **Then:** `UI_INFO_MESSAGE` updates `paid = true` and `paidAmount = 25000` (or `5000` on `0c`) on the shared record and records any missing tip copper delta into `driverLog` without double-counting ride count; the drawer immediately upgrades button 1 to gold `"Thank Tip"` alongside `"Dismiss"`; clicking `"Thank Tip"` sends the formatted `tipThanksText` whisper once via `PublicChat.SendWhisperSafe`, sets `thanked = true` only on `ok == true` (simulating locally in Test Mode), flips button 1 to disabled dim `"Thanked"`, and expires automatically after `30s` (or earlier via `"Dismiss"`, `"Clear"`, `Driver.Close()`, or `PLAYER_LOGOUT`).

## Technical Plan (Architecture)

### Architectural Overview & Layer Boundaries

All `v0.5.2` changes remain inside OpenSummons' four existing `.toc` layers (`Core/` -> `Engine/` -> `Adapters/` -> `UI/`) with zero new `.lua` files and zero circular dependencies:

```text
+------------------------------------------------------------------------------+
| UI/MainWindow.lua (Option A-SweetSpot + Isolated Modal IIFEs; <= 95 locals)  |
|  - Drive Setup & Mini HUD: "Check competition" btn, MageSS Not-leader badge  |
|  - OpenSummonMessagesModal (640x510 split): 7 types, transactional m._drafts |
|  - OpenSummonCompetitionModal (460x444): My Dest/All, objective sort, Ping   |
|  - OpenSummonQueueDrawer: Thank / gold Thank Tip / dim Thanked + Dismiss     |
+------------------------------+----------------------------+------------------+
                               | reads/commands             | hardware OnClick
                               v                            v
+----------------------------------------------+   +---------------------------+
| Engine/Driver.lua & Engine/AdapterHost.lua   |   | Adapters/PublicChat.lua   |
|  - Driver.CanInvite(), MageSS leader gate    |   |  - SendWhisperSafe()      |
|  - Canonical Driver.TipInfo(entry, pct)      |   |    (ONLY SendChatMessage) |
|  - Driver.BuildThanksText / ThankCompleted   |   +---------------------------+
|  - Canonical completion ref + copper delta   |
|  - GetDrivers(dest, includeAll, objective)   |
|  - SmarterFilter fast-path (OVER_50MS = 0)   |
+------------------------------+---------------+
                               | uses
                               v
+------------------------------------------------------------------------------+
| Core/Init.lua & Core/FairSort.lua                                            |
|  - DEFAULTS: driver.tipThresholdPct (20), driver.tipThanksText               |
|  - OS.ClampTipPct(v), B(driver) string/secret guard on all 7 templates       |
|  - OS.FormatTemplate({paid},{tip} -> "0c", strips [%c|])                     |
|  - PushAddonChannelsBehindServer (skips TSU, Wuber, Wyft when co-loaded)     |
|  - FairSort.ShouldReplace exported (fixes HOST-BUG-01) + same-dest enrich    |
+------------------------------------------------------------------------------+
```

---

### Workstream 1: Already-Landed v0.5.2 Base & Stage 1.1 Audit Bugfixes

#### Scope & Contracts

Already landed in the working tree over `406c7df` across `OpenSummon.toc`, `Core/Init.lua`, `Core/FairSort.lua`, `Adapters/Native.lua`, `Adapters/WuberBridge.lua`, `Engine/Driver.lua`, and `UI/MainWindow.lua`, plus two zero-risk Stage 1.1 audit fixes:

1.  **MageSS Party-Leader / Assistant / Solo Gate & Auto-Pause (`Engine/Driver.lua`, `UI/MainWindow.lua`):**
    *   `Driver.CanInvite()` returns `true` when solo (`not (IsInGroup() or IsInRaid())`) or `UnitIsGroupLeader("player")` or `UnitIsGroupAssistant("player")`; fails closed (`false`) if WoW APIs return secret values or throw under `pcall`.
    *   **Entry gates:** `Driver.SetMageScrollEnabled(true)` rejects when `not CanInvite()` with `false, "not_leader"` and prints `"Only the party leader (or solo) can enable MageSS."` (chat + `UIErrorsFrame`). `Driver.Open()` and Drive Setup's Start button reject MageSS-only shifts when `not CanInvite()` with `"Only the party leader (or solo) can start MageSS."`.
    *   **Hard auto-pause, mid-shift loss & resume:** In `EvaluateAutoPause()`, a MageSS-only shift pauses immediately (`state = "paused"`, `pauseReason = "not_leader"`, `autoPausedReason = "not_leader"`, `_openSince = nil`, stats time flushed, shift rebroadcast) even when `db.driver.autoPause == false` (and takes precedence ahead of `not_resting` when `autoPause == true`). For dual Warlock + MageSS shifts, losing leader/assistant leaves the Warlock shift active while `GetShift().mageScroll` evaluates `false`, `_PumpBgFree()` halts, and inbound `isMageScroll` `RIDE_REQUEST` packets decline with `"not_leader"`. Regaining leader/assistant or leaving group triggers `GROUP_ROSTER_UPDATE`/`PARTY_LEADER_CHANGED` -> `EvaluateAutoPause()`, auto-resuming shifts that were auto-paused (never overriding manual pause).
    *   **UI state:** `NextButtonPlan()` returns `mode = "idle"`, `"Paused - Not Party Leader"`, `"Become party leader or leave group"`. Mini HUD renders `|cfffbbf24PAUSED (Not leader) · <dest> · <price>|r`; Drive Setup `mageRestBadge` renders `|cfffbbf24Not leader|r`.
2.  **Ride List `MageSS` Label (`UI/MainWindow.lua`):** Replaces `|cff38bdf8Mage|r` with `|cff38bdf8MageSS|r` for consistency across Ride List, Drive Setup, Mini HUD, Stats, and tooltips.
3.  **Four Wuber / Wyft Coexistence Fixes + `HOST-BUG-01` & `OpenTradeWithDriver`:**
    *   **Fix 1 — Channel swap exemption (`Core/Init.lua` `PushAddonChannelsBehindServer`):** Detects loaded peer addons (`TheSummonersUnion`, `Wuber`, `Wyft` via secret-safe table global or `C_AddOns.IsAddOnLoaded`/`IsAddOnLoaded`) and skips reordering channels matching `"summonersunion"`, prefix `"wuber"`, or prefix `"wyft"` when the corresponding peer addon is loaded, while still keeping `OpenSummon*` channels behind WoW server channels (`General`, `Trade`, `Services`).
    *   **Fix 2 — Conflict-aware `CHAT_MSG_SYSTEM` guard & `onSent` secondary-channel leave (`Adapters/WuberBridge.lua` & `Core/Init.lua`):** `IsConflictLoaded()` (`O()`) exits `CHAT_MSG_SYSTEM` early when standalone `Wuber` or `Wyft` is co-loaded so external probes cannot fire false `DRIVER_UNREACHABLE` events. On shift close, `A.v` passes `onSent = lv` into `A.k(b, "X", a5(f), lv)` (`ChannelOutbox.Enqueue`) with an `8s` (`k(8, lv)`) fallback timer so multi-adapter outbox queues taking `> 3s` do not drop `"X"` before drain and unrelated `Drain()` packets do not prematurely leave the secondary slot; `Core/Init.lua` `ChannelOutbox.FlushCloseNow()` invokes `onSent` when `SendAddonMsg` succeeds so deferred `LeaveChan` completes immediately upon flush (preserving `17q-2`).
    *   **Fix 3 — Native `OPENSUM` join & throttle recovery (`Adapters/Native.lua`):** Broadcasts active shift on initial slot join (`prevSlot ~= slot`), resets unjoined slot-1 skip state in `ResetWalk(false)`, retries after `10s` on `THROTTLED`/`MUTED`/`NO_CHAT_PERMISSION`, and self-recovers in the `30s` ticker whenever unjoined and not manually left.
    *   **Fix 4 — Live-native priority, `_openNat` transitivity & destination-scoped MageSS enrichment (`Core/FairSort.lua` + `HOST-BUG-01` in `Engine/AdapterHost.lua`):** In `FairSort.ShouldReplace(a, b)`, a live `open` native `OPENSUM` sighting for the **same driver** beats a non-`open` (`paused`/`busy`) third-party sighting (preventing stale paused Wuber beacons from hiding active MageSS-only or `< 1g` Free QR drivers), and `Merge` enrichment requires normalized destination equality (`normDest(a) == normDest(b)`) before copying `mageScroll`/`magePrice`/`resting`. To keep 3+ adapter merges transitive without Condorcet cycles, `FairSort.Merge` propagates `_openNat = true` across merged `open` rows whenever either side carries a live `open` `native` sighting (while still letting a newer `native` `paused` sighting supersede an older `native` `open` sighting), and strips `_openNat = nil` on export. Stage 2 exports `OS.FairSort.ShouldReplace`, aligns `AdapterHost.HasOpenDriverFor` with both same-destination `warlockOpen == false` enrichment shadowing and live-native `open` non-shadowing, and delegates `AdapterHost.CountOpenDrivers` cold counting to `FairSort.Merge` (`a8`) for 100% cold-vs-warm `_openNat` parity (fixing `HOST-BUG-01`).
    *   **Stage 1.1 Rider Shadowing Fix (`Engine/Rider.lua`):** Rename the unit-token local `b` -> `f` inside `OpenTradeWithDriver` (`[29274..29332)`) so `OS.ClearAutoTradeGuard()` resolves to `OS` rather than the string token (`0 B` delta).

#### Edge Cases & Invariants (`Workstream 1`)

*   **Mid-summon leader loss:** In-flight Warlock summons continue unaffected; active MageSS invites halt cleanly because WoW refuses `InviteUnit` for non-leaders/non-assistants, and `NextButtonPlan` switches to idle until leader/assistant/solo is restored.
*   **Documentation sync:** Update [ADAPTERS.md](../ADAPTERS.md) and [FAIRNESS.md](../../FAIRNESS.md) notes during Stage 2/3 to document Fix 4 live-native merge precedence, peer-channel coexistence exemptions, and `{kw}`/`{paid}`/`{tip}` placeholders.

---

### Workstream 2: Issue #27 — Native-WoW Custom Messages Split Modal

#### Component Layout & Geometry (`OpenSummonMessagesModal`: `640 x 510`)

```text
+------------------------------------------------------------------------------+
| Custom Messages                                                              |
| Select a message type on the left to customize templates, chips & tips.      |
| +-[menuCard 188x414]-----+ +-[editorCard 416x414]--------------------------+ |
| | Message Types          | | Tip Thanks                         48 / 180 B | |
| | [1. Post Ad          ] | | Sent instead of Driver Thanks when tip >= %   | |
| | [2. Whisper-Back     ] | | +-[editBox 392x86 (wrapped, no \n)]---------+ | |
| | [3. Invite Whisper   ] | | | Thanks for the {tip} tip, {rider}! ...    | | |
| | [4. Party Callout    ] | | +-------------------------------------------+ | |
| | [5. Driver Thanks    ] | | Insert Placeholder (1-click):                 | |
| | [6. Tip Thanks     * ] | | [{rider}] [{paid} ] [{tip}  ] [{price}]       | |
| | [7. Rider Thanks     ] | | [{dest} ] [{driver}]                          | |
| |                        | | +-[tipCard 392x58 (Tip Thanks only)]--------+ | |
| |                        | | | Tip Threshold: [-5%] [20] % [+5%] 0-500%  | | |
| |                        | | | Presets: [0%] [10%] [*20%*] [50%] [100%]  | | |
| |                        | | +-------------------------------------------+ | |
| |                        | | +-[previewCard 392x136 or 392x200 non-tip]--+ | |
| |                        | | | Live Preview         Example: +40s on 2g  | | |
| |                        | | | [Thanks for the 40s tip, TestRider! ...]  | | |
| |                        | | | Triggers at 2g 40s (+20% over 2g) · 48 B  | | |
| |                        | | +-------------------------------------------+ | |
| +------------------------+ +-----------------------------------------------+ |
| [ Save (144x26) ] [Reset Message 144x26] [Reset All 144x26] [Close 152x26]  |
+------------------------------------------------------------------------------+
```

*   `previewCard` height pairs with `tipCard`: `392 x 136` at `y = -266` when `tipCard` (`392 x 58` at `y = -202`) is shown (`Tip Thanks`); `392 x 200` at `y = -202` when `tipCard` is hidden (all other 6 types).
*   `partyText` uses a `160 B` cap (vs `180 B` for the other 6 types) so `/p <partyText>` always leaves room inside the `255 B` summon macro alongside `/stopmacro [combat]`, `/targetexact`, and `/cast Ritual of Summoning`.

#### Message Types, Defaults & Transactional Draft Flow

| # | Type ID | Label | DB Field | Max B | Blank Rule | Default Template | Valid Chips |
|---|---|---|---|---:|---|---|---|
| 1 | `ad` | `Post Ad` | `driver.adText` | `180` | Required -> default | `WTS Summon to {dest} - {price} (OpenSummons)` | `{dest}`, `{price}`, `{kw}`, `{driver}` |
| 2 | `whisperBack` | `Whisper-Back` | `driver.whisperBackText` | `180` | Required -> default | `{dest} summon ({price}) - whisper "{kw}" for an invite!` | `{dest}`, `{price}`, `{kw}`, `{driver}` |
| 3 | `invite` | `Invite Whisper` | `driver.inviteText` | `180` | Optional -> `""` (OFF) | `""` | `{rider}`, `{dest}`, `{price}`, `{driver}` |
| 4 | `party` | `Party Callout` | `driver.partyText` | `160` | Optional -> `""` (OFF) | `Summoning {rider} to {dest} - click the portal!` | `{rider}`, `{dest}`, `{price}`, `{driver}` |
| 5 | `driverThanks` | `Driver Thanks` | `driver.thanksText` | `180` | Required -> default | `Thanks for riding with OpenSummons! Safe travels.` | `{rider}`, `{dest}`, `{price}`, `{driver}` |
| 6 | `tipThanks` | `Tip Thanks` | `driver.tipThanksText` | `180` | Required -> default | `Thanks for the {tip} tip, {rider}! Safe travels.` | `{rider}`, `{paid}`, `{tip}`, `{price}`, `{dest}`, `{driver}` |
| 7 | `riderThanks` | `Rider Thanks` | `rider.thanksText` | `180` | Required -> default | `Thanks for the summon!` | `{driver}`, `{dest}`, `{price}` |

```text
[Open Modal] -> Load sanitized DB values into m._drafts[1..7] + m._draftTipPct
      |
      +--> [Click Left Menu Row] -> Save editBox text into m._drafts[prevId] (0 DB writes)
      |                          -> Load m._drafts[newId], show chips[1..k], toggle tipCard,
      |                             anchor previewCard, recompute preview & byte warning
      |
      +--> [Click Placeholder Chip] -> Use last tracked cursor position (captured before blur),
      |                                focus editBox, insert "{token}" (block if > maxBytes),
      |                                update m._drafts[activeId], refresh preview
      |
      +--> [Edit Text / Change Tip %] -> Update m._drafts[activeId] / m._draftTipPct
      |                               -> Mark dirty "*" on menu row, refresh preview
      |
      +--> [Escape in editBox] -> Blur focus, revert ONLY m._drafts[activeId] to saved DB
      +--> [Escape in tipPctBox] -> Blur focus, revert tipPctBox to m._draftTipPct (keep modal open)
      |
      +--> [Reset Message] -> TRANSACTIONAL (0 DB writes): blur focus, restore ONLY
      |                       m._drafts[activeId] to OS.DEFAULTS (decoupled: NEVER alters
      |                       m._draftTipPct!), mark "*" if different from saved DB, refresh UI
      |
      +--> [Reset All (resetBtn)] -> TRANSACTIONAL (0 DB writes): blur focus, restore all 7
      |                              m._drafts[*] AND m._draftTipPct = 20 in draft state,
      |                              refresh UI (commits ONLY when user clicks Save!)
      |
      +--> [Save] -> Blur focus, sanitize/clamp all 7 m._drafts + ClampTipPct(m._draftTipPct),
      |              commit to OpenSummonDB, SyncCastButton(), RefreshSettings(), refresh modal
      |
      +--> [Close / OnHide / Modal Escape (unfocused)] -> Blur, discard all unsaved m._drafts
                                                          & m._draftTipPct, Hide()
```

#### Edge Cases & Invariants (`#27`)

*   **Fully transactional draft lifecycle:** Neither switching types, `Reset Message`, nor `Reset All` mutates `OpenSummonDB` until the driver clicks `Save`. Clicking `Close` (or firing `OnHide` / unfocused modal `Escape`) discards all unsaved edits and resets cleanly.
*   **Decoupled `tipThresholdPct` reset:** `Reset Message` on `Tip Thanks` resets only `m._drafts["tipThanks"]` text, leaving `m._draftTipPct` intact. Drivers change the threshold independently via presets (`0/10/20/50/100%`), `-5/+5%` stepper, `tipPctBox`, or `Reset All` (staged in draft until `Save`).
*   **Cursor preservation, headless `Insert()` fallback & length guard on chip click:** Track `m._lastCursor` on `OnCursorChanged`/`OnTextChanged` before mouse-down blurs `editBox` so clicking a chip inserts at the exact caret without losing trailing spaces (`"Thanks "` + `{rider}` -> `"Thanks {rider}"`), using `if editBox.Insert then pcall(editBox.Insert, editBox, token) else ... end` (safe byte-slice/append fallback when minimal mocks lack `:Insert()`). If inserting the chip exceeds `maxBytes` (`160`/`180`), block insertion with a red byte-counter flash instead of inserting a truncated partial token.
*   **`tipPctBox` focus/blur/`Escape` validation:** `0` is valid (`0%`). Sync `m._draftTipPct` on `tipPctBox` `OnTextChanged` when `OS.OptNum` is valid, and clamp/normalize `0..500` on `OnEnterPressed`, `OnEditFocusLost`, menu switch, and `Save` (reverting empty/secret/non-numeric input to `m._draftTipPct`); `tipPctBox:OnEscapePressed` blurs and reverts `tipPctBox` to saved `db.driver.tipThresholdPct` (or current draft) without closing the modal.
*   **Worst-case macro byte warning (`"48 B"`, not `"48c"`):** All byte indicators use `"<N> B"` (never `"48c"`, which collides with copper notation). For `driverThanks`, `tipThanks`, and `party`, `previewNote` displays formatted whisper/callout bytes (`<= 200 B` for `SendWhisperSafe`) and warns explicitly when a worst-case 32-byte cross-realm target (`/stopmacro [combat]\n/w <32B> <msg>\n/uninvite <32B>`) would exceed the `255 B` WoW macro cap and trigger word-boundary truncation.
*   **`UISpecialFrames` guard, `SetPropagateKeyboardInput` ban & `0` post-build `SetBackdrop`:** Register `"OpenSummonMessagesModal"` once using `if type(UISpecialFrames) == "table" and not OS.IsSecret(UISpecialFrames)` with deduplication check. Explicitly ban `EnableKeyboard(true)` + `SetPropagateKeyboardInput` (combat-protected in WoW `1.60.1`, causing `ADDON_ACTION_BLOCKED`, `W-04.1`). Footer `closeBtn` anchors `BOTTOMRIGHT (-14, 12)` flush with `editorCard` (`x = 626`). All cards and buttons are created once at build time (`0` post-build `SetBackdrop` calls, avoiding WoW `1.60.1` backdrop churn/taint).
*   **Newline, control-char, `%` safety & live-refresh draft preservation:** `editBox` wraps visually (`SetMultiLine(true)`), `OnEnterPressed` blurs without `\n`, `OS.CleanTpl` (`nt`) and `OS.Sanitize` strip `[%c~|]`, and `OS.FormatTemplate` uses a function callback in `gsub` (safe with literal `%` such as `"20% tip!"`). `RefreshMessagesModal()` exits early when hidden (`not v or not v:IsShown()`) and tracks clean DB snapshots (`i.ss` per message type and `i.sp` for `tipThresholdPct`), refreshing only unedited unfocused fields so background `RefreshSettings()`/`DB_READY` updates never clobber active drafts.

---

### Workstream 3: Issue #20 — Driver Tip Detection & `tipThanksText`

#### Single Canonical `OS.Driver.TipInfo(entry, pct)` & Exact Integer Math

Floating-point percentage formulas such as `paid >= price * (1 + pct / 100)` fail on exact boundaries because IEEE-754 binary64 cannot represent `0.1` exactly: **`14000 * (1 + 10 / 100) = 15400.000000000002 > 15400`** (verified in Lua 5.1 / IEEE-754 binary64: an exact `10%` tip of `14s` on a `1g 40s` summon wrongly fails!). Similarly `7000 * 1.1 = 7700.000000000001 > 7700`.

OpenSummons consolidates all paid/tip calculations into **one canonical function** `OS.Driver.TipInfo(entry, pct)` returning `{ agreed, paid, pct, tip, isTip }` (recomputed dynamically from source facts `price`, `paidAmount`, `paid`, and `db.driver.tipThresholdPct` so changing `tipThresholdPct` takes effect immediately with zero stale derived snapshot fields):

*   `agreed = math.max(0, math.floor(OS.Num(entry.price, 0)))`
*   `paid = (entry.paidAmount ~= nil) and math.max(0, math.floor(OS.Num(entry.paidAmount, 0))) or (entry.paid == true and agreed or 0)`
*   `pct = OS.ClampTipPct(pct == nil and db.driver.tipThresholdPct or pct)` (clamped integer `0..500`, default `20`; `0` is preserved as valid)
*   `tip = math.max(0, paid - agreed)`
*   `isTip = (tip > 0) and (agreed == 0 or (tip * 100 >= agreed * pct))`

**Overflow bound:** With `agreed <= 999,999,999` and `pct <= 500`, `agreed * pct <= 499,999,999,500` (`~5e11`), and with WoW Classic's signed 32-bit copper cap `2,147,483,647`, `tip * 100 <= 214,748,364,700` (`~2.15e11`) — both more than `18,000x` below Lua 5.1's `2^53` (`9,007,199,254,740,992`) exact integer ceiling.

#### Edge-Case Truth Table

| Scenario | `agreed` | `paid` | `pct` | `tip` | `isTip` | Selected Template |
|---|---:|---:|---:|---:|---|---|
| Exact fare | `20000` | `20000` | `20` | `0` | `false` | `driver.thanksText` |
| `1c` short of `20%` | `20000` | `23999` | `20` | `3999` | `false` | `driver.thanksText` |
| Exact `10%` (IEEE-754 drift case) | `14000` | `15400` | `10` | `1400` | `true` | `driver.tipThanksText` |
| Exact `20%` | `20000` | `24000` | `20` | `4000` | `true` | `driver.tipThanksText` |
| `0%` threshold, exact fare | `20000` | `20000` | `0` | `0` | `false` | `driver.thanksText` |
| `0%` threshold, `+1c` over | `20000` | `20001` | `0` | `1` | `true` | `driver.tipThanksText` |
| `500%` threshold, exact `6x` | `10000` | `60000` | `500` | `50000` | `true` | `driver.tipThanksText` |
| `0c` free summon, no trade | `0` | `0` | `20` | `0` | `false` | `driver.thanksText` |
| `0c` free summon + `50s` tip (`20%`) | `0` | `5000` | `20` | `5000` | `true` | `driver.tipThanksText` |
| `0c` free summon + `50s` tip (`500%`) | `0` | `5000` | `500` | `5000` | `true` | `driver.tipThanksText` |
| Manual `MarkPaid` (no trade) | `20000` | `20000` | `20` | `0` | `false` | `driver.thanksText` |
| Manual `MarkPaid` + `+50s` trade 2 | `20000` | `25000` | `20` | `5000` | `true` | `driver.tipThanksText` |
| Secret `paidAmount` | `20000` | `0` | `20` | `0` | `false` | `driver.thanksText` |

#### Trade, Multi-Trade & `BuildThanksText` Flow

```text
TRADE_SHOW -> TRADE_MONEY_CHANGED -> TRADE_CLOSED (_pendTrade = { id, entry, offered, at })
                                           | (cleared on TRADE_REQUEST_CANCEL or
                                           |  cancelled 0c trade on priced summon)
                                           v
                            UI_INFO_MESSAGE(_G.ERR_TRADE_COMPLETE)
                                           |
        +----------------------------------+----------------------------------+
        |                                                                     |
        v (entry in queue)                                                    v (quick-left: entry is canonical
  base = TipInfo(d).paid                                                         completed record reference!)
  d.paidAmount = base + offered                                            d.paidAmount = TipInfo(d).paid + offered
  If price == 0 and offered > 0:                                           d.paid = true
    pre-summon -> paid=true + pre-tip chat note                            Record copper delta (newPaid - _recCopper)
    portal/summon_accepted/arrived -> stage="paid" + SendStage("paid")       (never lose tip copper to _statRec!)
  If already paid and offered > 0:                                         Emit DRIVER_CHANGED
    record copper delta if _statRec; re-eval TipInfo -> tip chat note             |
  If TipInfo(d).isTip: gold local chat alert (0 background whispers!)             v
  Emit DRIVER_CHANGED -> NextButtonPlan()                                  QueueDrawer upgrades btn1 to
        |                                                                  gold "Thank Tip" (hardware click)
        v
  OpenSummonCastButton: "gold" accent (takes priority over "blue" MageSS!)
  macro <= 255 B (word-boundary truncated; /uninvite preserved)
  (0 background whispers; fires ONLY on player hardware click / keybind)
```

#### Edge Cases & Invariants (`#20`)

*   **`OS.FormatTemplate` (`Core/Init.lua`):** Whitelist `H` adds `paid = true, tip = true`. Numeric `paid` and `tip` format via `OS.FormatMoney(val, "0c")` so `0` renders `"0c"` (never `"Ask"`). `FormatTemplate` strips `[%c|]` on output (while DB persistence via `OS.Sanitize` strips `[%c~|]`).
*   **`OS.Driver.BuildThanksText(entry, maxBytes)`:**
    *   Calls `info = Driver.TipInfo(entry)`.
    *   Template fallback chain: `EnsureDB()` (`B(b.driver)` and the O(1) `av(e, r)` fast-path validator) treats `tipThanksText` as `Required -> default`, normalizing blank/corrupt values back to `OS.DEFAULTS.driver.tipThanksText`. At runtime inside `BuildThanksText`, when `info.isTip`, it reads `db.driver.tipThanksText` via `OS.CleanTpl` (`not OS.IsSecret(v) and type(v) == "string"`, `<= 180 B`); if `tipThanksText` was blanked/corrupt in memory without an intervening `EnsureDB()` (or expands to `""` post-`FormatTemplate`), it falls back to **`db.driver.thanksText` -> `OS.DEFAULTS.driver.thanksText`** so a blank `tipThanksText` never sends an empty whisper. When `not info.isTip`, it reads `db.driver.thanksText` -> `OS.DEFAULTS.driver.thanksText`.
    *   **Zero `"Ask"` leakage:** Always passes `price = "Free"` whenever `info.agreed == 0` (regardless of `isQuickRide`/`isMageScroll`/`PriceZeroLabel`), and numeric `info.agreed` when `> 0`. Passes numeric `paid = info.paid` and `tip = info.tip` (`FormatMoney(val, "0c")`).
    *   **Zero-budget & word-boundary truncation inside `maxBytes`:** If `maxBytes ~= nil and maxBytes <= 0`, return `""` immediately (never falling back to an untruncated default that would overflow `255 B` and clip `/uninvite`). When formatted text exceeds `maxBytes`, truncate via `OS.TruncUtf8(msg, maxBytes)` and trim back to the last ASCII space boundary when that space sits past `50%` of `maxBytes`, preventing mid-word splits inside the `255 B` macro cap while always keeping trailing `\n/uninvite <target>` intact.
*   **`NextButtonPlan` & `SyncCastButton` accent precedence:**
    *   Guards `target == ""` or `maxMsgBytes <= 0` so malformed `/w` macros are never constructed.
    *   When `info.isTip`: returns `mode = "thanks"`, `isTip = true`, `tipAmount = info.tip`, `title = "Thank Tip: " .. OS.TruncUtf8(l.rider, 14) .. " (+" .. OS.FormatMoney(info.tip, "0c") .. ")"`, `sub = "Tip +" .. OS.FormatMoney(info.tip, "0c") .. " · Click: whispers tip thanks & finishes"`.
    *   **Accent precedence in `SyncCastButton` (`b.SyncCastButton`):** `"gold"` on `plan.mode == "thanks" and plan.isTip == true` **takes priority over `"blue"` MageSS** (and `"purple"` Warlock). Non-tip MageSS thanks stays `"blue"`; non-tip Warlock thanks stays `"purple"`. Confirm `"gold"` accent is defined in `UITheme.SetSummonButtonAccent`.
*   **Manual `MarkPaid` + Trade 2 tip:** Because `UI_INFO_MESSAGE` adds `offered` onto `TipInfo(d).paid` (not raw `d.paidAmount or 0`), marking a rider paid manually (`agreed = 20000`, `paid = true`, `paidAmount = nil`) and receiving a `50s` (`5000c`) follow-up trade accumulates `paidAmount = 25000` (`tip = 5000`, `isTip = true`).

---

### Workstream 4: Issue #21 — `"Check competition"` Button & `OpenSummonCompetitionModal`

#### Entry-Point Placements & Modal Geometry (`OpenSummonCompetitionModal`: `460 x 444`)

1.  **Drive Mini HUD (`OpenSummonMiniHud` and `OpenSummonMageMiniHud`):**
    *   Preserves `416 x 214` (`416 x 232` with All-in-One MageSS row), `pauseBtn (84)`, `stopBtn (108)`, and `shardsText (196)`.
    *   Bottom bar: `grip (34 x 28)` at `[10..44]` + `setupBtn (175 x 28)` at `[50..225]` + `compBtn (175 x 28, "Check competition")` at `[231..406]`.
2.  **Drive Setup (`panels.drive.overviewWrap`, Card 1 `Warlock Summon Setup`, Price row `y = -50`):**
    *   `priceBox` spans `x = [100..200]` (right edge `x = 200`).
    *   `compBtn` (`124 x 20`, `"Check competition"`) anchored `TOPRIGHT (card1, -10, -50)` -> `x = [330..454]`, aligned with `currentLocBtn` (`[330..452]`).
    *   Price hint shortened from `"e.g. 1g, 50s, 0 = free"` to **`"e.g. 1g, 50s, 0"`**, anchored `LEFT` at `x = 206` and clipped `RIGHT` to `compBtn, "LEFT", -6` (or `MakeClip` `rightInset = -140` from `card1` width `464`, **not** `-6` against `card1`, spanning `[206..324]` with 6px gap on both sides and `0` overlap).
    *   Card 1 Price row `"Check competition"` button stays visible and enabled for both Warlocks and non-Warlock MageSS hosts.

```text
+--------------------------------------------------------------------+ (0,0)->(460,444)
| Competition Prices                                                 | y=12..28
| Live network listings (excludes you)                               | y=32..43
| +-[summaryCard 432x46]-------------------------------------------+ | y=50..96
| | You (OPEN): Orgrimmar · SUM 2g · MSS FREE                      | |
| | Market (4 open / 6): Low 1g · Med 1g 50s · High 3g · 2 cheaper | |
| +----------------------------------------------------------------+ |
| [*My Destination* 148x22] [ All 84x22 ]          6 drivers · 4 open| y=102..124
| Driver            Destination        Price                  Status | y=130..141
| +-[listFrame 432x240: 8 rows x 27px + 8px scrollbar]-------------+ | y=146..386
| | Shadowlock      Orgrimmar          1g QR          open Q:0 [OS]| |
| | Felweaver       Orgrimmar          1g 50s         open Q:0 [W] | |
| | ...                                                            | |
| +----------------------------------------------------------------+ |
| Showing 1-8 of 12 (scroll wheel)                                   | y=390..401
| [    Refresh (212x26)    ]          [     Close (212x26)     ]     | y=406..432
+--------------------------------------------------------------------+
```

#### Single-Pass Objective Sort, Market Stats & Live Event Flow

```text
"Check competition" OnClick -> ToggleCompetitionModal()
      |
      v
  Read myDest (active shift dest, else db.driver.dest, else "Orgrimmar")
  wanted = (compFilterMode == "dest") and myDest or ""
  isMageOnly = (not wlOn and msOn)
  sorted = AdapterHost.GetDrivers(wanted, false, isMageOnly and "mage" or true)
           -- Single-pass objective sort: favs = {}, letDown = {}; self & blocklist excluded;
           -- FairSort order: StateRank (open > busy/paused) -> priced (>0) ahead of Ask ->
           -- ascending copper (magePrice when objective=="mage", else Warlock price) ->
           -- queue -> structured ahead of [Chat] -> hourly TieHash -> driverKey
      |
      +--> Compute summaryCard Market Stats strictly over active `open` non-full competitors
      |    (state == "open" and (seats == nil or seats > 0)), matching local service mode
      |    (magePrice when MageSS-only, else warlockOpen price): Low / Med / High / N cheaper
      +--> Render rows[1..8] + scrollbar (mutually exclusive with emptyLabel)
      +--> Refresh btn -> AdapterHost.PingAll() (NO force arg; 20s cooldown; _osLastTxt cache)
      +--> Live updates: BOTH outer guard & 0.2s debounced callback g() in DRIVERS_CHANGED,
           plus DRIVER_CHANGED / BLOCKLIST_CHANGED / TESTMODE_CHANGED / DB_READY / 1s ticker
           run ONLY when compModal:IsShown() (0 cost when hidden!)
```

#### Edge Cases & Invariants (`#21`)

*   **Single-sort objective `AdapterHost.GetDrivers(dest, includeAll, objective)`:** Eliminates double-sorting without mutating cached `AdapterHost` sighting rows. When `objective` is truthy (`true` for Warlock/dual, `"mage"` for MageSS-only), `GetDrivers` runs `FairSort.Sort` once with `{ favs = {}, letDown = {}, priceField = (objective == "mage" and "magePrice" or nil) }` (using an isolated cache slot or bypassing the rider `favs`/`letDown` cache so Ride List order is unaffected). In `"mage"` mode, rows filter to `c.mageScroll == true` and sort ascending by `magePrice` (`0c` = `FREE`).
*   **Active `open` non-full market statistics (`0c` `FREE` vs `[Chat] Ask` separated):** `summaryCard` computes `Low`, `Med` (integer `math.floor((p[n/2] + p[n/2+1]) / 2)` for even `n`), `High`, and `cheaper` exclusively over competitors with `state == "open" and (seats == nil or seats > 0)`:
    *   Warlock/dual mode: includes `warlockOpen ~= false` rows where `price > 0` OR genuine `0c` `FREE` (`price == 0 and not readOnly and (quickRide or adapterId == "wyft")`), strictly excluding unpriced passive `[Chat]` `"Ask"` (`readOnly == true and price == 0`) so `"WTS summon PST"` ads never corrupt `Low`/`Med`/`cheaper`.
    *   MageSS-only mode: includes `mageScroll == true` rows using `magePrice` (`0c` = `FREE`).
    *   Total vs active counts display clearly (`"Market (4 open / 6)"` and `"6 drivers · 4 open"`), handling `0` competitors, all-`FREE`, and all-`Ask` gracefully.
*   **`PingAll()` without `force`:** `refreshBtn` calls `AdapterHost.PingAll()` with zero arguments (never `PingAll(true)`), strictly enforcing the `20s` cooldown (`W-07`), and caches `refreshBtn.text` via `_osLastTxt` in the `1s` ticker.
*   **Session-only `compFilterMode` & no `/os comp`:** `compFilterMode` defaults to `"dest"` in memory per session (not persisted to `OpenSummonDB`). No `/os comp` slash alias is added.
*   **Shared adapter badge formatter:** Reuses `c.u` on helper table `c` (shared `FormatAdapterBadges`) — never moved inside `RefreshRide`.
*   **`UISpecialFrames` & secret safety:** Registered once in `UISpecialFrames` with `type(UISpecialFrames) == "table" and not OS.IsSecret(UISpecialFrames)` dedup guard (`0` post-build `SetBackdrop`, safe to open/close during combat as a non-secure frame). All sighting fields pass through `OS.Str`/`OS.Num`/`OS.Sanitize`.

---

### Workstream 5: Issue #23 — Persistent `"Thank"` / Gold `"Thank Tip"` / Dim `"Thanked"` + `"Dismiss"`

#### Canonical Completion Record & Quick-Leave Race Hardening

```text
Queue Entry -> MakeCompletedRecord(entry, ts) [SINGLE CANONICAL TABLE REFERENCE]
  Referenced simultaneously by:
    - Driver.lastCompleted
    - Lane slot: Driver.lastCompletedSum (Warlock) OR Driver.lastCompletedMss (MageSS)
    - _pendTrade.entry (when ScanRoster captures a rider with an unexpired _pendTrade!)

Lifecycle paths:
  1. CastButton "Thank & Finish" (OnThanksClicked) -> stamps entry.thanked = true -> MarkDone
     (protects existing unexpired thanked==false slot on same lane from eviction!)
  2. Queue row "Done" (MarkDone)                   -> entry.thanked = false -> [Thank / Thank Tip] [Dismiss]
  3. Free MageSS auto-finish (_FinishBgFree)       -> entry.thanked = false -> [Thank / Thank Tip] [Dismiss]
  4. Quick-leave party (ScanRoster):
       paid | arrived | portal | summon_accepted |
       paidAmount > 0 |
       (tradeState.open & tradeState.reqId == entry.id & offered > 0) |
       ((joined | summoning) & (whisper | (_farAt & _nearAt))) |
       (_pendTrade.id == entry.id and (now - _pendTrade.at <= (tradeState.open and 2 or 5)) and
        (_pendTrade.offered > 0 or entry.price == 0))
     -> entry.thanked = false; if _pendTrade matches, repoint _pendTrade.entry = canonicalRec
     -> When UI_INFO_MESSAGE arrives later: mutates canonicalRec.paid / paidAmount directly,
        records copper-only stats delta (newPaid - _recCopper) if _statRec == true, emits DRIVER_CHANGED!
```

#### Completed Row Layout inside `OpenSummonQueueDrawer` (`400 x 46` Row)

*   **Row text (budgeted for `400px` width):** `#<idx> <[NORM]|[QUICK]|[MageSS]><[OS]|[W]|[WY]|[U]|[Whisp]> <rider> · <price> [|cfffbbf24(+<tip> tip)|r] · |cff34d399completed|r · <rem>s` (truncates `rider` to `12` UTF-8 bytes via `OS.TruncUtf8` when `(+<tip> tip)` is shown, `16` bytes otherwise).
*   **Button 1 (`btn1`, `126 x 20` at `[6..132]`):**
    *   `entry.thanked == true`: label `"Thanked"`, style `"subtle"`, `SetEnabled(false)` (with `SetMotionScriptsWhileDisabled(true)` so hover tooltip `"Thank-you whisper already sent."` stays active), action `"thank"`.
    *   `else if TipInfo(entry).isTip`: label `"Thank Tip"`, style `"gold"`, `SetEnabled(true)`, tooltip `"Send tip thank-you whisper (tipped <tip>)."`, action `"thank"`.
    *   `else`: label `"Thank"`, style `"primary"`, `SetEnabled(true)`, tooltip `"Send thank-you whisper to <rider>."`, action `"thank"`.
*   **Button 2 (`btn2`, `126 x 20` at `[137..263]`):** label `"Dismiss"`, style `"subtle"`, `SetEnabled(true)`, tooltip `"Dismiss completed entry."`, action `"dismiss"` -> `Driver.DismissCompleted(laneKind, entry.id)`. (`137px` trailing row width left open.)
*   **Button 3 (`btn3`):** hidden (`w(row.btn3, false)`).

#### Edge Cases & Invariants (`#23`)

*   **Single canonical record reference:** Creating one record table in `MakeCompletedRecord` and assigning that same reference to `lastCompleted`, the lane slot (`lastCompletedSum`/`lastCompletedMss`), and `_pendTrade.entry` guarantees mutations to `paid`, `paidAmount`, `_recCopper`, and `thanked` are visible across all slots immediately with zero clone-desync loops (`W-05`).
*   **Protect unexpired `thanked == false` from eviction by `thanked == true`:** When a lane slot already holds an unexpired (`now < completedAt + 30`) record with `thanked == false`, a newer completion whose `thanked == true` (for instance, clicking Cast Button `"Thank & Finish"` on the next rider) does NOT overwrite that lane's unthanked quick-leave record. A newer `thanked == false` completion still replaces an older slot per Issue #24's 1-slot-per-lane contract.
*   **`_pendTrade` TTL (`2s` active-trade clamp), `ot` open-trade capture & cancel cleanup:** `ScanRoster` captures an active in-progress trade (`ot = tradeState.open and tradeState.reqId == entry.id and offered > 0`) and tightens `_pendTrade` TTL to `(now - pt.at) <= (tradeState.open and 2 or 5)` (`2s` while another trade is open, `5s` otherwise) with `(pt.offered > 0 or entry.price == 0)`. `TRADE_CLOSED` and `TRADE_REQUEST_CANCEL` prune expired `_pendTrade` (`now < pt.at or (now - pt.at) > 2`) and clear zero-copper priced `_pendTrade`; `ERR_TRADE_CANCELLED` resets `tradeState` when `tradeState.open`; `aq` clears `Driver._pendTrade` on non-completion queue removal (`not f`); `bh` (`MakeCompletedRecord`) clears a `0c` `_pendTrade` when `offered <= 0`; and `UI_INFO_MESSAGE` drops the `price == 0` fallback while another trade is open (`tradeState.open`, requiring `offered > 0` within `2s`). Cancelled or failed trades never spawn spurious `"Thank"` rows.
*   **Free-summon (`0c`) & late-tip copper-delta stats (`_statRec`):** Track `entry._recCopper` whenever `RecordDriverRide` runs (`_statRec = true`). If `UI_INFO_MESSAGE` later adds copper (`newPaid > entry._recCopper`, covering both `0c` free-summon quick-leave tips and Trade 2 tips after Trade 1 exact fare), add **only the copper delta (`newPaid - entry._recCopper`)** to `driverLog` (incrementing gold/copper totals without incrementing ride count `r`) and update `entry._recCopper = newPaid`. Zero tip copper is lost and zero rides are double-counted.
*   **`SendWhisperSafe == true` guard & Test Mode (`W-02`):** `Driver.ThankCompleted(reqId, kind)` checks `InCombat()`/`IsRestricted()` first (`false, "restricted"`), resolves `chat = AdapterHost.Get("chat")` (`false, "no_adapter"` if missing), and:
    *   In **Test Mode (`OS.IsTestMode()`)**: simulates locally (prints `[Test Mode] Simulated thank-you whisper to <rider>: <msg>`, emits `0` live whispers, sets `entry.thanked = true`, emits `DRIVER_CHANGED`, returns `true, "test_mode"`).
    *   In **Live Mode**: calls `ok, err = chat.SendWhisperSafe(target, msg)` strictly from hardware `OnClick` (no `UninviteUnit`), and sets `entry.thanked = true` **only if `ok == true`**. If `err == "combat" or err == "restricted"`, UI prints `"Finish combat before sending thank-you whisper."` and leaves `thanked = false` for retry.
*   **Recycled disabled-button trap:** Drawer button helper `S(...)` calls `btn:SetEnabled(true)` before `ApplyButtonStyle` for every non-`"Thanked"` state so recycled rows never inherit disabled state from a prior `"Thanked"` row.
*   **In-memory-only, lane-scoped `ClearLog(kind)` & full wipe (`W-09`):** Completed entries are never written to `OpenSummonDB`. `Driver.ClearLog(kind)` is lane-scoped via `aY(kind)` (`ClearLog("sum")` or `ClearLog("mss")` clears only the matching lane slot and falls back `lastCompleted = lastCompletedSum or lastCompletedMss`, matching `aY` and the `1s` expiry ticker so dismissing/expiring one lane in Split HUD keeps the opposite lane visible in All-in-One mode, per `17y-5k`/`T4-10`). `Driver.ClearLog()` (0-arg), `Driver.Close()`, `PLAYER_LOGOUT`, and `TestMode` disable cleanup all clear all 3 slots (`lastCompleted`, `lastCompletedSum`, and `lastCompletedMss`) cleanly.

---

### Workstream 6: Measured Byte-Budget Reclaim, Lua 5.1 Refactors & Performance

#### Exact Measured 20-File Lossless Trim Ledger (Zero Overlap)

Baseline measured via `tests/fairness_audit.py`: `612,544 B` across all 20 TOC Lua files + `800 B` `OpenSummon.toc` + `471 B` `Bindings.xml` = **`613,815 B`** (`585 B` under `614,400 B` cap).

Worst-case additions in `v0.5.2`: `+10,000 B` (upper-bound minified `#27/#20/#21/#23`) + `+370 B` (`MainWindow.lua` Option A-SweetSpot) + `+350 B` (`AdapterHost.lua` `SmarterFilter` fast-path) = **`+10,720 B`**.
Reclaim required to reach `<= 608,000 B` (`>= 6,400 B` margin under `614,400 B`): `613,815 + 10,720 - 608,000 = 16,535 B` (hard floor `10,135 B` to stay `< 614,400 B`).

Every byte figure below is verified non-overlapping from Stage 1.1 `opt_*.md` audits (Tier 2 `WuberScan` `4,234 B` is **excluded** and left untouched without owner approval):

| # | TOC File | Baseline B | Conservative Reclaim B | Full Zero+Low Reclaim B | Risk | Source Audit & Key Lossless Items |
|---|---:|---:|---:|---:|---|---|
| 1 | `Core/Init.lua` | 55,470 | 1,599 | 1,599 | Low | `opt_init.md`: 2-char swap (`545 B`), `IsAddOnLoaded` (`171 B`), LRU pruner (`141 B`), `GetItemCount` (`123 B`), dead Cyrillic/funcs/prechecks |
| 2 | `Core/Blocklist.lua` | 2,279 | 249 | 249 | Low | `opt_init.md`: `Remove` dedupe (`99 B`), `IsSelf` dup (`47 B`), `Count` (`31 B`), `Sanitize` (`29 B`), bool hoist (`25 B`), dead param (`18 B`) |
| 3 | `Core/FairSort.lua` | 7,689 | 358 | 358 | Low | `opt_init.md`: `s`/`x` dedupe (`165 B`), `not not` + bool hoist (`104 B`), `"native"` hoist (`52 B`), dead table guard (`37 B`) |
| 4 | `Core/Places.lua` | 17,380 | 2,089 | 2,089 | Low | `opt_init.md`: unified `ZONE_COORDS`+`HUB_COORDS` (`1,467 B`), non-`CATALOG` minify (`313 B`), 9 no-op aliases (`132 B`), 7 `"the "` aliases (`99 B`), array token index (`78 B`); keeps `CATALOG` & `P(...)` audit contract intact |
| 5 | `Core/TestMode.lua` | 14,425 | 3,535 | 3,735 | Zero / Low | `opt_testmode.md`: tuple `q` (`794 B`), arrival/book helpers (`888 B`), `DRIVER_CHANGED` scan helper (`681 B`), timer pool (`252 B`), `OnDriverOpen` (`243 B`), boot/flush/cleanup |
| 6 | `Engine/AdapterHost.lua` | 36,345 | 1,258 | 1,258 | Zero / Low | `opt_host.md`: 7 `Send*` loop (`312 B`), export/reuse `FairSort.ShouldReplace` (`265 B` net, fixes `HOST-BUG-01`), `ConnectionHealth` hoist (`150 B`), `not not` (`120 B`), `RunFix`/`SmarterFilter` dead branches |
| 7 | `Engine/Driver.lua` | 67,388 | 2,223 | 3,232 | Zero / Low | `opt_driver.md`: Groups A–E — no-op `nil`s (`482 B`), Group B const/stdlib inline (`113 B`, `-10` locals, `-2` upvals), dead checks (`673 B`), `not not`/aliases (`396 B`), helper extractions (`1,568 B`) |
| 8 | `Engine/Rider.lua` | 57,873 | 2,402 | 2,592 | Zero / Low | `opt_rider.md`: `R-01..R-18` — timer-cancel hoist (`335 B`), `not not` (`290 B`), `hooksecurefunc` (`255 B`), DB guards (`209 B`), `rd`/`fi`/`BuildMageScrollMacro`/consts (`-12` locals, `-2` `RIDE_EVENT` upvals) + `OpenTradeWithDriver` bugfix (`0 B`) |
| 9 | `Adapters/Native.lua` | 24,736 | 1,579 | 1,579 | Low | `opt_native.md`: Tier 1 `R01..R17, R19, R21a` — `aM(sr)` fast-path (`237 B`), TOC nil-guards (`202 B`), write-only `a.rs`/`a.rx` (`188 B`), local cache (`171 B`), `d[4..9]` (`94 B`) |
| 10 | `Adapters/WuberBridge.lua` | 69,105 | 1,815 | 1,815 | Low | `opt_wuber.md`: Tier 1 `R01..R21` — merge `aY`/`A.k` (`262 B`), dead `g.av`/`g.aj`/`bH` (`248 B`), direct aliases (`203 B`), `re` alias (`150 B`), `A` predicate helpers (`0` net `HandleMessage` upvals); excludes `WuberScan` (`4,234 B`) |
| 11 | `Adapters/WyftBridge.lua` | 363 | 84 | 101 | Zero / Low | `opt_testmode.md`: omit default config keys (`70 B`) + cache factory (`14 B`) |
| 12 | `Adapters/SummonersUnion.lua` | 18,463 | 165 | 398 | Zero / Low | `opt_suchat.md`: Tier A (`165 B`: `IsChanBlocked`, dead `on` checks, `CHANNEL_NOTICE`) + Tier B (`+233 B`: `PLAYER_LOGOUT`/`ap`, `ReportDriver` defaults) |
| 13 | `Adapters/PublicChat.lua` | 11,765 | 941 | 1,069 | Zero / Low | `opt_suchat.md`: Tier A (`941 B`: `PostServicesAd`/`PostGeneralAd` shared helpers `379 B`, bool hoist `267 B`, cooldown helper `99 B`, `SendWhisperSafe` dedupe `59 B`) + Tier B (`+128 B`) |
| 14 | `Adapters/ExternalStubs.lua` | 239 | 43 | 64 | Zero / Low | `opt_testmode.md`: drop `prefix=nil`, inline `Register{...}` (`43 B`) + optional `enabledDefault` (`21 B`) |
| 15 | `UI/Theme.lua` | 17,557 | 364 | 208 | Zero / Low | `opt_mapqb.md`: Tier A+B (`364 B`); full tier hosts Tier C (`-225 B` host delta, `+1,400 B` net across UI) + Tier D (`+69 B`) |
| 16 | `UI/StepBar.lua` | 9,712 | 269 | 472 | Zero / Low | `opt_mapqb.md`: Tier A+B (`269 B`: drop `an`/`am`, aliases) + Tier C/D (`+203 B`) |
| 17 | `UI/MinimapButton.lua` | 7,684 | 385 | 978 | Zero / Low | `opt_mapqb.md`: Tier A+B (`385 B`: `OnHide` pulse dedupe `118 B`, `GameTooltip` local `115 B`, aliases) + Tier C/D (`+593 B`) |
| 18 | `UI/WorldMapPins.lua` | 33,591 | 862 | 1,482 | Zero / Low | `opt_mapqb.md`: Tier A+B (`862 B`: dead `a(a,f)` closure `324 B`, dup `n(a)` `103 B`, aliases) + Tier C (`+620 B`) |
| 19 | `UI/MainWindow.lua` | 127,777 | 3,591 | 4,863 | Zero / Low | `opt_mainwin.md`: Tier 1 dead code (`2,065 B`: phantom `CountChannels` `328 B`, dead `SOUND_PRESETS` `334 B`, 9 dead `Driver.Set*` `728 B`, `PublicChat` fallbacks `236 B`) + Tier 2 (`1,526 B`: `MakeClip`, `bi`, aliases) + Tier 3 (`+1,272 B`) |
| 20 | `UI/QuickBookMenu.lua` | 32,703 | 607 | 1,407 | Zero / Low | `opt_mapqb.md`: Tier A+B UV-safe (`607 B`: dup `aF` `98 B` frees 1 upval, `a.Build`-local string aliases `237 B`, semicolons) + Tier C/D (`+800 B`) |
| **Total** | **All 20 TOC Lua files** | **612,544** | **24,418** | **29,548** | **Zero / Low** | **`613,815 - 24,418 + 10,720 = 600,117 B` (`14,283 B` under `614,400 B`; `7,883 B` under `608,000 B`)** |

*   **Fallback escalation order:** If `v0.5.2` feature code exceeds `10,000 B`, apply the `+5,130 B` Low-risk reserve (full Zero+Low column above, yielding `29,548 B` total) before considering any Tier 2 item. `WuberScan` (`4,234 B`) is never touched without explicit owner sign-off.

#### Lua 5.1 Budget Strategy (`MainWindow.lua` & `Driver.lua`)

*   **`UI/MainWindow.lua` — Option A-SweetSpot (`+370 B`, offset by `-3,591 B` Tier 1+2 trims -> net `-3,221 B`):**
    *   Measured baseline: `195/200` locals, `55/60` Lua 5.1 upvalues (`56` raw Fengari with `_ENV`), `200/250` maxstack.
    *   Inline 7 numeric constants + 3 single-builder table constants; group low-ref constants into `local a = {...}` (mixed array/keyed constant pool) and low-ref helpers into `local c = {...}` (`c.u` = shared adapter badge formatter, `c.j` = `MakeModal`, `c.p`/`c.f`/`c.n`/`c.o`/`c.D`, keeping `b.Helpers` direct); wrap `BuildSummonMacro`, tab builders + `b.Create`, `RefreshAll..ShowTab`, and `DRIVERS_CHANGED` in `do ... end` blocks; isolate `ChannelsModal`, `MessagesModal` (`#27/#20`), and `CompetitionModal` (`#21`) in `(function() ... end)()` IIFEs (capturing `c`, `c.j`, and `c.u` via upvalues).
    *   **Mandatory `MiniHud` `do ... end` sibling rule:** Place `EnsureMiniHud` (`aD`) and `BuildQueueDrawer` (`G`, containing queue button handler `v`) plus Mini HUD drag/action helpers as **siblings in a `do ... end` block** — NEVER nested inside `EnsureMiniHud` (nesting pushes `EnsureMiniHud` to `63/60` Lua 5.1 upvalues and fails Lua 5.1 compilation!). Keeps `EnsureMiniHud` well within `<= 45/60` uv51.
    *   **Mandatory shared badge formatter rule:** Keep the adapter badge formatter (`c.u` + short badge map) **shared on `c`** — NEVER move `c.u` inside `RefreshRide` — because `OpenSummonCompetitionModal` (`#21`) also consumes it.
    *   **Measured post-refactor (`v052_lua_metrics.mjs --strict`):** **`84` EOF locals**, **`89` peak** (strictly **`<= 95/200`**), **`42` Lua 5.1 upvalues** (strictly **`<= 45/60`**), and **`93` maxstack** (`<= 250`).
*   **`Engine/Driver.lua`:** Baseline `185/200` active locals (`195/200` `locvars`) and `56/60` Lua 5.1 upvalues (`HandleRideRequest` `56`, `NextButtonPlan` `51`). Apply Group B (`-10` root locals, `-2` upvalues in both `HandleRideRequest` `56->54` and `NextButtonPlan` `51->49`) plus `do ... end` scoping around single-event handlers (`< 145/200` locals) before adding `TipInfo`, `BuildThanksText`, and `ThankCompleted` directly on `OS.Driver` (`0` added file-scope locals).

#### Hot-Path Performance Hardening (`sf_bench.mjs` `OVER_50MS: 2 -> 0`)

*   **`Engine/AdapterHost.lua` `SmarterFilter` (`+250..350 B`):** Raise `hc` cap `300 -> 1024`, hoist `issecretvalue` check once at entry, fast-path warm `hc[x]` comparisons, guard `R()` punctuation scans behind `find("[^%w ]")` + remove dead `<= 13` check, eliminate `" "..H` inner-loop string allocations, and keep exact **`hv` and `hc` upvalues** intact for `sf_t1_smarter_filter.mjs`. Measured prototype speedup (`opt_host.md`): `n=250` cold `22.25 -> 14.41 ms` (`1.5x`), warm `9.53 -> 1.94 ms` (`4.9x`), `n=350` warm `31.39 -> 2.52 ms` (`12.4x`), achieving **`OVER_50MS = 0`**.
*   **`UI/MainWindow.lua`:** Guard `RefreshCompetitionModal` and `RefreshMessagesModal` behind `:IsShown()`; eliminate `bk`/`bJ` per-call closures, Split HUD double `bJ()`/`bk()` calls, and `PLAYER_UPDATE_RESTING` `4x` cascade; add `_osLastRowTxt` dirty-check in `RefreshQueueDrawer` and `_osLastTxt` on `compModal.refreshBtn`.

## Alternatives Considered

### Alternative A: 7 Stacked Per-Type EditBoxes vs 1 Active EditBox + Transactional `m._drafts` (`#27`)

*   **Mechanism:** Create 7 EditBox frames stacked inside `editorCard` (showing only the active one), keeping legacy `mm.adTextBox`..`mm.riderThanksBox` auto-commit on `OnEditFocusLost`.
*   **Pros:** Fewer edits to legacy `17t-3`/`17u-12`/`17v-2` box property names.
*   **Cons:** Adds 6 redundant EditBox frames and backdrops; auto-sanitizing on blur strips trailing spaces right before a placeholder chip click (`"Thanks "` + `{rider}` -> `"Thanks{rider}"`); breaks transactional `Close` (discard) and transactional `Reset Message`/`Reset All`.
*   **Reason for rejection:** 1 active `editBox` backed by transactional `m._drafts` eliminates focus-loss space stripping, keeps `Save`/`Close`/`Reset`/`Escape` semantics clean, uses fewer frames and bytes, and `run_lua_tests.mjs` is already updated for `v0.5.2`.

### Alternative B: Auto-Whisper on `UI_INFO_MESSAGE` for Tip Thanks (`#20`)

*   **Mechanism:** Call `PublicChat.SendWhisperSafe` directly inside `UI_INFO_MESSAGE` when `TipInfo(entry).isTip` is true.
*   **Pros:** Zero clicks required.
*   **Cons:** Calls `SendChatMessage` from a non-hardware game event, risking `ADDON_ACTION_BLOCKED` / chat-lockdown taint, spamming accidental trades, and double-whispering alongside `OpenSummonCastButton`.
*   **Reason for rejection:** Violates OpenSummons' hardware-click-only whisper contract (`W-01`). Every whisper must execute on an explicit player click (`OpenSummonCastButton` macro or Recent Summons `Thank` `OnClick`).

### Alternative C: Multi-Entry `completedLog` Ring Buffer (`MAX_COMPLETED = 5`) vs 1 Completed Slot per HUD Lane (`#23`)

*   **Mechanism:** Replace `lastCompleted` / `lastCompletedSum` / `lastCompletedMss` with a 5-entry scrolling `completedLog`.
*   **Pros:** Captures up to 5 simultaneous unthanked quick-leaves within `30s`.
*   **Cons:** Breaks `17x-2` (`max 1 completed`, `Cleared 3`) and `17y-5k` direct slot assertions; adds `+300..450 B` and state complexity in `Driver.lua` (`56/60` upvalues); reopens Issue #24's closed scope.
*   **Reason for rejection:** Keeping 1 canonical slot per lane while protecting unexpired `thanked == false` rows from eviction by newer `thanked == true` rows and passing `reqId` into `ThankCompleted(reqId, kind)` / `DismissCompleted(kind, reqId)` solves the main eviction edge case without breaking `17x-2`/`17y-5k` or reopening Issue #24.

### Alternative D: Floating-Point Tip Percentage Math (`paid >= price * (1 + pct / 100)`) (`#20`)

*   **Mechanism:** Evaluate `paid >= price * (1 + pct / 100)` or `(paid - price) / price >= pct / 100`.
*   **Pros:** Shorter expression.
*   **Cons:** Fails exact IEEE-754 binary64 boundaries (`14000 * (1 + 10 / 100) = 15400.000000000002 > 15400`, misclassifying an exact `10%` tip of `14s` on `1g 40s`), and divides by zero (`NaN`/`inf`) when `price == 0`.
*   **Reason for rejection:** Integer cross-multiplication `(tip > 0) and (agreed == 0 or tip * 100 >= agreed * pct)` is exact across WoW Classic's entire copper range (`<= 2,147,483,647`) with zero division.

### Alternative E: Reusing `Ride` Tab List Directly Instead of `OpenSummonCompetitionModal` (`#21`)

*   **Mechanism:** Make `"Check competition"` switch to `MainWindow` -> `Ride` tab pre-filtered to `driver.dest`.
*   **Pros:** Near-zero new UI code.
*   **Cons:** Covers the driver's screen with the `520 x 580` MainWindow, exposes `Book`/`Block`/`Fav` buttons (risking accidental rider bookings while driving), hides your shift price and active `open` market `Low/Med/High`, and distorts ordering with local rider `favs`/`letDown`.
*   **Reason for rejection:** A compact read-only `OpenSummonCompetitionModal` (`460 x 444`) keeps the Mini HUD visible, shows active market stats, and sorts objectively via `AdapterHost.GetDrivers(dest, false, objective)`.

### Alternative F: Blocking Only on Start vs Hard Auto-Pause on Non-Leader MageSS (`Workstream 1`)

*   **Mechanism:** Check `CanInvite()` only when clicking Start Summon Service (ignoring mid-shift group joins when `autoPause == false`).
*   **Pros:** Simpler `EvaluateAutoPause()`.
*   **Cons:** A solo MageSS driver who joins a party as a non-leader continues broadcasting unfulfillable MageSS beacons while every inbound invite fails in WoW.
*   **Reason for rejection:** Hard `not_leader` auto-pause (even with `autoPause == false`) guarantees MageSS listings never advertise uninvitable hosts, while preserving Warlock service on dual hosts and auto-resuming when leader/assistant/solo is regained.

### Alternative G: Extracting New Modals to Separate `.lua` Files vs Option A-SweetSpot + IIFEs (`Workstream 6`)

*   **Mechanism:** Add `UI/MessagesModal.lua` and `UI/CompetitionModal.lua` to `OpenSummon.toc` (each starting at `0/200` locals, `0/60` upvalues) instead of refactoring `MainWindow.lua` with Option A-SweetSpot.
*   **Pros:** Zero upvalue pressure in the new modal files.
*   **Cons:** Changes `OpenSummon.toc` topology right before `v0.5.2b`'s 1:1 20-file readable rewrite, forces private `MainWindow.lua` helpers onto `OS.MainWindow` (widening public surface), and still leaves `MainWindow.lua` itself at `195/200` locals and `55/60` upvalues when adding `#21` buttons to `buildDriveTab` (`55/60`) and `buildMiniHud` (`47/60`).
*   **Reason for rejection:** Option A-SweetSpot + `MiniHud` `do...end` sibling rule costs only `+370 B` (net `-3,221 B` with Tier 1+2 trims), drops `MainWindow.lua` to `84` EOF / `89` peak locals and `42/60` uv51 (`93` maxstack; giving `18+` free upvalue slots on every closure touched by `#27/#20/#21/#23`), and keeps `OpenSummon.toc` strictly at 20 files for clean `v0.5.2b` parity.

## Risks & Mitigations

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| `MainWindow.lua` or `Driver.lua` exceeds Lua 5.1 `200` locals or `60` upvalues (passes Fengari Lua 5.3, fails WoW Forever load) | High if unguarded | Critical (addon fails Lua 5.1 compilation) | Execute Phase 0 Option A-SweetSpot (`MiniHud` `do...end` sibling rule, keeping `c.u` shared on `c`, measured `84` EOF / `89` peak / `42` uv51) and `Driver.lua` Group B before adding features; verify Fengari Lua 5.1 proto audit (`locvars <= 200`, `peakActive <= 200`, `uv51 <= 60`, `maxstack <= 250`) after every phase. |
| Minified feature additions exceed `10,000 B` and approach `614,400 B` | Medium | High (blocks `fairness_audit.py`) | Conservative 20-file ledger reclaims `24,418 B` (`600,117 B` projected); `+5,130 B` full Zero+Low reserve (`29,548 B` total) provides fallback without touching `WuberScan` (`4,234 B`). |
| Quick-leave race (`GROUP_ROSTER_UPDATE` before `UI_INFO_MESSAGE`) drops tip or `driverLog` copper | Medium | High (missed `"Thank Tip"` or wrong stats) | Single canonical completion record shared across `lastCompleted`, lane slot, and `_pendTrade.entry`; `_pendTrade` `<= 5s` TTL + `(offered > 0 or price == 0)` + cancel clear; `_recCopper` copper-only stats delta. |
| Cancelled trade falsely spawns `"Thank"` row via `_pendTrade` | Medium | Medium (spurious completed row) | Clear `_pendTrade = nil` on `TRADE_REQUEST_CANCEL` and zero-copper priced `TRADE_CLOSED`; enforce `<= 5s` TTL and `(offered > 0 or price == 0)`. |
| Secure-frame attribute write or `SetPropagateKeyboardInput` during combat causes `ADDON_ACTION_BLOCKED` | Low | High (combat taint) | Non-secure modals registered via `not OS.IsSecret(UISpecialFrames)` dedup guard; zero `SetPropagateKeyboardInput`; `SyncCastButton` defers `SetAttribute` via `castButtonDirty = true`; never resize Mini HUD during combat (`W-04`). |
| Recycled QueueDrawer `btn1` stays disabled after `"Thanked"` row | Medium | High (unclickable `Accept`/`Invite`/`Paid`) | `S(...)` unconditionally calls `btn:SetEnabled(true)` before `ApplyButtonStyle` for every non-`"Thanked"` state (`v52_t4` regression assertion). |
| `sf_bench.mjs` cold GC spikes exceed `50 ms` (baseline `OVER_50MS = 2`) | Medium | Medium (perf gate fail) | Apply measured `AdapterHost.SmarterFilter` optimization (`hc` cap `1024`, hoisted `issecretvalue`, fast-path `R()`, zero inner-loop `" "..H` allocs, preserving `hv`/`hc`) and run solo `sf_bench.mjs` verifying `OVER_50MS = 0`. |
| Raw static scan in `fairness_audit.py` trips on banned API names written inside comments/strings | Low | Low (CI fail) | Never write banned API/VIP names or `:SetAlpha(0)` in Lua code or comments; run `fairness_audit.py` at every phase checkpoint. |

## Non-Functional Requirements

*   **Blizzard ToS & Hardware-Click Compliance:**
    *   `SendChatMessage` exists exclusively in `Adapters/PublicChat.lua` (enforced by [fairness_audit.py](../../tests/fairness_audit.py)).
    *   Zero auto-whisper timers or event-driven whispers; every whisper (`Thank & Finish` macro, Recent Summons `Thank` / `Thank Tip`) requires an explicit user hardware click (`W-01`).
    *   Zero banned automation APIs, zero `:SetAlpha(0)`, zero dynamic `_G[...]` lookups, and no secure-frame attribute writes during combat (`OpenSummonMessagesModal` and `OpenSummonCompetitionModal` are non-secure frames; `SyncCastButton()` defers secure attribute writes via `castButtonDirty = true` while `InCombat()` or `IsRestricted()`).
*   **WoW `1.60.1` Secret-Value Safety (`OS.IsSecret`):**
    *   Every DB template (`adText`, `whisperBackText`, `inviteText`, `partyText`, `driver.thanksText`, `tipThanksText`, `rider.thanksText`), numeric setting (`tipThresholdPct`), trade money return (`GetTargetTradeMoney`, `GetPlayerTradeMoney`), group-role check (`UnitIsGroupLeader`, `UnitIsGroupAssistant`), EditBox text, `UISpecialFrames` table check, and competitor sighting field (`name`, `dest`, `note`, `price`, `magePrice`) passes through `OS.IsSecret`, `OS.Plain`, `OS.Str`, `OS.OptNum`, `OS.Num`, or `OS.Sanitize`.
    *   Explicit `not OS.IsSecret(v) and type(v) == "string"` guard on all 7 templates before `OS.Sanitize` (`W-08`), because `OS.Sanitize` coerces numbers/booleans to `"123"`/`"false"`.
*   **Zero-VIP Fairness ([FAIRNESS.md](../../FAIRNESS.md)):**
    *   `OpenSummonCompetitionModal` sorts strictly via `AdapterHost.GetDrivers(dest, false, objective)` (`FairSort` with empty `favs`/`letDown`), never reads third-party VIP flags, never favors any character/guild/realm, and excludes self.
*   **Performance, Lua 5.1 & Byte Budgets:**
    *   `fairness_audit.py` total code `< 614,400 B` (target `<= 608,000 B`, projected `600,117 B`); media `< 1,638,400 B`.
    *   Every Lua prototype across all 20 `.toc` files: `locvars <= 200`, `peakActive <= 200`, `uv51 <= 60`, `maxstack <= 250`.
    *   `RefreshDrive <= 5 ms` p50 in Fengari (competition modal is lazy); `0` post-build `SetBackdrop` calls across modals and queue drawer refreshes; solo `sf_bench.mjs` `OVER_50MS = 0`.
*   **SavedVariables Longevity & Rollback:**
    *   `schemaVersion` stays `2`; `OS.VERSION` stays `"0.5.2"`.
    *   Additive keys (`driver.tipThresholdPct`, `driver.tipThanksText`) backfill automatically for `v0.1.x` (`v1 -> v2`) and `v0.4.x–v0.5.1` (`Z()` clears `_osDefaultsApplied` on `ADDON_LOADED`) and normalize inside `B(b.driver)` so direct `OS.EnsureDB()` calls on `schemaVersion == 2` tables also backfill and repair corrupt values.
    *   Downgrading `v0.5.2 -> v0.5.1` preserves both keys safely (`v0.5.1` does not strip unknown keys under `db.driver`). Identical DB keys carry unchanged into `v0.5.2b`.

## Additional Resources

*   Fairness contract: [FAIRNESS.md](../../FAIRNESS.md)
*   Adapter specification: [ADAPTERS.md](../ADAPTERS.md)
*   Native wire protocol: [PROTOCOL.md](../PROTOCOL.md)
*   Static policy & size audit: [fairness_audit.py](../../tests/fairness_audit.py)
*   Follow-up readable source & packaging design (`v0.5.2b`, Issue `#8`): [v052b_readable_source.md](v052b_readable_source.md)

## Future Improvements

*   **Multi-entry Recent Summons log (`MAX_COMPLETED = 3..5`):** Revisit if drivers report frequent simultaneous unthanked quick-leaves overwriting a single lane slot; `ThankCompleted(reqId, kind)` and `DismissCompleted(kind, reqId)` already pass `reqId`.
*   **Optional `_pendTrade` `1–2s` ticker hold & incremental `SmarterFilter` haystack caching:** Evaluate if real-world testing ever shows cancelled trades slip past the `<= 5s` TTL + cancel cleanup or if realm populations exceed `350` concurrent drivers.
*   **Readable 20-file source rewrite (`v0.5.2b`, Issue `#8`):** Switches `fairness_audit.py` to dual-mode source vs `--release-budget` checks and adds `scripts/package_addon.py` so readable, commented Lua 5.1 becomes the repository source of truth.

--------------------------------------------------------------------------------

## Detailed Implementation Plan

### Phased Execution Checkpoints (Mandatory Ordering)

*   **Phase 0 — Pre-Feature Budget, Lua 5.1 Scoping & Audit Bugfixes (Zero New Features):**
    1. Apply conservative lossless trims across the 20-file ledger (`-24,418 B` target) + fix `HOST-BUG-01` (`FairSort.ShouldReplace` export & reuse in `AdapterHost.lua`) + fix `Rider.lua` `OpenTradeWithDriver` local `b` shadowing (`0 B`) + apply `AdapterHost.SmarterFilter` perf fast-path (`+250..350 B`).
    2. Refactor `UI/MainWindow.lua` with Option A-SweetSpot (`+370 B`, `MiniHud` `do...end` sibling rule, shared `c.u` on `c`, constant pool `a`) and `Engine/Driver.lua` with Group B (`-10` locals, `-2` upvals) + `do...end` handler scoping.
    3. **Phase 0 Gate:** `fairness_audit.py` PASS (`<= 591,000 B`), Fengari Lua 5.1 proto check (`MainWindow <= 95` peak locals / `<= 42` uv51; `Driver <= 150` locals / `<= 54` uv51; all 20 files `<= 200 / <= 60 / <= 250`), solo `sf_bench.mjs` `OVER_50MS = 0`.
*   **Phase 1 — Core DB/Templates & Driver Engine (`Core/Init.lua`, `Engine/AdapterHost.lua`, `Engine/Driver.lua`, `Core/TestMode.lua`):**
    1. Implement `tipThresholdPct`, `tipThanksText`, `OS.ClampTipPct`, `B(b.driver)` 7-template string/secret guard, and `OS.FormatTemplate` (`{paid}`, `{tip}`, `[%c|]`) in `Core/Init.lua`.
    2. Implement `AdapterHost.GetDrivers(dest, includeAll, objective)` (`objective = true | "mage"`).
    3. Implement canonical `Driver.TipInfo(entry, pct)`, `Driver.BuildThanksText(entry, maxBytes)`, canonical completion record reference + unthanked eviction protection + `_pendTrade` TTL/cancel guard + `_recCopper` copper-delta stats + `Driver.ThankCompleted(reqId, kind)` + `PLAYER_LOGOUT`/`Close()` wipe in `Engine/Driver.lua`, plus `TestMode.lua` teardown cleanup.
    4. **Phase 1 Gate:** `fairness_audit.py` PASS, Lua 5.1 limits PASS.
*   **Phase 2 — UI Modals, Competition Buttons & Queue Drawer (`UI/MainWindow.lua`, `UI/Theme.lua`):**
    1. Verify/add `"gold"` accent in `UI/Theme.lua` `SetSummonButtonAccent` if not already present.
    2. Build `OpenSummonMessagesModal` (`#27/#20` IIFE), `"Check competition"` buttons + `OpenSummonCompetitionModal` (`#21` IIFE), `OpenSummonQueueDrawer` `"Thank"` / gold `"Thank Tip"` / dim `"Thanked"` + `"Dismiss"` (`#23`), and `SyncCastButton` `"gold"`-over-`"blue"` precedence.
    3. **Phase 2 Gate:** `fairness_audit.py` PASS (`<= 608,000 B`), Lua 5.1 limits PASS (`MainWindow <= 95` peak locals / `<= 45` uv51).
*   **Phase 3 — Test Alignment, Feature Suites & Final Performance Gate:**
    1. Align `tests/run_lua_tests.mjs` (`17/17` PASS) and run `v52_t1..t6` + solo `sf_bench.mjs` (`OVER_50MS = 0`) + `v052_perf_baseline.mjs`.

### DB Schema Invariants (`OpenSummonDB`)

*   `OpenSummonDB.version = "0.5.2"`, `OpenSummonDB.schemaVersion = 2`.
*   `OS.DEFAULTS.driver.tipThresholdPct = 20`: normalized by `OS.ClampTipPct(v)` (`OS.OptNum(v)` -> `nil` returns `20`; else `math.max(0, math.min(500, math.floor(n + 0.5)))`). `0` is preserved as valid.
*   `OS.DEFAULTS.driver.tipThanksText = "Thanks for the {tip} tip, {rider}! Safe travels."`: guarded by `not OS.IsSecret(v) and type(v) == "string"`, then `OS.Sanitize(v, 180)`.
*   **All 7 templates guarded (`W-08`):** `OS.CleanTpl` (`nt`) and `B(b.driver)` (plus `rider.thanksText` normalization and the O(1) `av(e, r)` / `aQ` fast-path validator in `EnsureDB()`) check `not OS.IsSecret(v) and type(v) == "string"` on `driver.adText`, `driver.whisperBackText`, `driver.inviteText`, `driver.partyText`, `driver.thanksText`, `driver.tipThanksText`, and `rider.thanksText` before `OS.Sanitize`. On `EnsureDB()`, required templates (`u=0..4`: `rider.thanksText`, `adText`, `whisperBackText`, `thanksText`, `tipThanksText`) blank/corrupt -> `OS.DEFAULTS`; `u=5` (`whisperKeyword`) preserves intentional `""` (`nil -> "summon"` via `U()`, secret/corrupt/whitespace -> `""`); optional (`inviteText`, `partyText`) blank/corrupt -> `""`. Runtime `Driver.BuildThanksText` separately retains a fallback from blank/corrupt `tipThanksText` to `driver.thanksText -> OS.DEFAULTS.driver.thanksText` when no `EnsureDB()` ran in between or when `FormatTemplate` expands to `""`.
*   **Defense-in-depth:** Normalized in `B(b.driver)` (covering both `ADDON_LOADED` where `Z(b)` clears `_osDefaultsApplied` and slow-path `EnsureDB()` on `schemaVersion == 2` tables, guarded on the fast path by `b._osDefaultsApplied == true`, `b.schemaVersion == 2`, `b.version == OS.VERSION`, and O(1) `av(e, b.rider)` checking `tipThresholdPct` `0..500`, `price` `0..2147483647`, `dest` string, `aQ` templates/fields, and 4 driver booleans `warlockEnabled`/`mageScrollEnabled`/`aggressiveWhispers`/`autoTrade`) AND validated in `MessagesModal` Save/stepper and `Driver.TipInfo`/`BuildThanksText`.

### Target Files to Create/Modify

#### 1. `OpenSummon/Core/Init.lua` (Modify)

*   Preserve `OS.VERSION = "0.5.2"` and `PushAddonChannelsBehindServer` exemptions (`TheSummonersUnion`, `Wuber`, `Wyft`).
*   Add `tipThresholdPct = 20` and `tipThanksText = "Thanks for the {tip} tip, {rider}! Safe travels."` to `OS.DEFAULTS.driver`.
*   Add `OS.ClampTipPct(v)` (`0..500`, default `20`) and export `OS.CleanTpl = nt` (`not IsSecret(v) and type(v) == "string"` -> `OS.Sanitize(v, maxBytes)`, fallback `default or ""`).
*   Extend `B(b.driver)` (and rider normalization) with `not OS.IsSecret(v) and type(v) == "string"` guards on all 7 templates (`W-08`) + `b.tipThresholdPct = OS.ClampTipPct(b.tipThresholdPct)`, and add the O(1) `av(e, r)` + 15-key `aQ` validator (incl. `mageScrollPrice`, alongside `b.version == OS.VERSION` and `b.schemaVersion == 2`) to `OS.EnsureDB()`'s fast-path guard.
*   In `ChannelOutbox.FlushCloseNow()`, invoke `if b(a.onSent) then H(a.onSent) end` when `W.SendAddonMsg` succeeds so `WuberBridge` `A.v` deferred `LeaveChan` completes immediately upon flush (`17q-2`).
*   Extend `OS.FormatTemplate` whitelist `H` with `paid = true, tip = true`; format numeric `paid`/`tip` via `OS.FormatMoney(val, "0c")`; strip `[%c|]` on formatted output.
*   Apply `opt_init.md` lossless trims (`1,599 B`).

#### 2. `OpenSummon/Core/FairSort.lua`, `Core/Places.lua` & `Core/Blocklist.lua` (Modify)

*   `Core/FairSort.lua`: Preserve Fix 4 (`ShouldReplace` live-native `open` priority, `_openNat = true` transitivity propagation in `Merge` stripped on export, and same-dest `Merge` enrichment); export `OS.FairSort.ShouldReplace` for `AdapterHost.lua` (`HOST-BUG-01`); support optional `opts.priceField == "magePrice"` for objective MageSS-only competition sorting; apply `opt_init.md` lossless trims (`358 B`).
*   `Core/Places.lua`: Apply `opt_init.md` lossless trims (`2,089 B` — unified `ZONE_COORDS`+`HUB_COORDS`, non-`CATALOG` minification, 9 no-op + 7 `"the "` aliases, 5-element array token index) while preserving `local CATALOG = {\n...\n}` column-0 `}` and 5-arg double-quoted `P(...)` calls for `fairness_audit.py`.
*   `Core/Blocklist.lua`: Apply `opt_init.md` lossless trims (`249 B`).

#### 3. `OpenSummon/Engine/AdapterHost.lua` (Modify)

*   Fix `HOST-BUG-01`: delegate `CountOpenDrivers` cold path directly to `FairSort.Merge` (`a8`) for 100% cold-vs-warm `_openNat` parity, and update `HasOpenDriverFor` shadowing loop to match both same-destination `warlockOpen == false` enrichment shadowing and live-native `open` precedence.
*   Extend `AdapterHost.GetDrivers(dest, includeAll, objective)`: when `objective` is truthy (`true` or `"mage"`), sort once via `FairSort.Sort` with `{ favs = {}, letDown = {}, priceField = (objective == "mage" and "magePrice" or nil) }` (filtering `c.mageScroll == true` when `objective == "mage"`) without polluting the rider `favs`/`letDown` cache.
*   Apply `opt_host.md` lossless trims (`1,258 B`) and `SmarterFilter` perf fast-path (`+250..350 B`, preserving exact `hv`/`hc` upvalues, achieving `OVER_50MS = 0`).

#### 4. `OpenSummon/Engine/Driver.lua` (Modify)

*   Apply Phase 0 Group B (`-10` locals, `-2` upvalues in `HandleRideRequest` & `NextButtonPlan`) + `do...end` handler scoping + `opt_driver.md` lossless trims (`2,223 B` Zero-risk, up to `3,232 B` Groups A–E).
*   Preserve MageSS party-leader/assistant/solo gate (`CanInvite()`, `Open`, `SetMageScrollEnabled`, hard `not_leader` `EvaluateAutoPause`, `_PumpBgFree`, `NextButtonPlan`, `RIDE_REQUEST`, `GROUP_ROSTER_UPDATE`/`PARTY_LEADER_CHANGED`).
*   Add canonical `Driver.TipInfo(entry, pct)` returning `{ agreed, paid, pct, tip, isTip }` (`nil` `pct` reads `db.driver.tipThresholdPct`).
*   Add `Driver.BuildThanksText(entry, maxBytes)`: calls `TipInfo(entry)`, passes `"Free"` whenever `agreed == 0`, uses `FormatMoney(val, "0c")` for `{paid}`/`{tip}`, falls back `tipThanksText -> driver.thanksText -> OS.DEFAULTS.driver.thanksText`, and word-boundary truncates within `maxBytes`.
*   Refactor `bh(entry, ts)` into a single canonical completion record table referenced by `lastCompleted`, lane slot (`lastCompletedSum`/`lastCompletedMss`), and `_pendTrade.entry` when captured on quick-leave; protect unexpired `thanked == false` on a lane from eviction by newer `thanked == true`.
*   Harden `ScanRoster()` and trade handlers:
    *   `_pendTrade` guard: `ot` open-trade capture (`tradeState.open and tradeState.reqId == entry.id and offered > 0`) plus `(now - pt.at) <= (tradeState.open and 2 or 5)` (`2s` active-trade clamp) AND `(pt.offered > 0 or entry.price == 0)`; `TRADE_CLOSED` and `TRADE_REQUEST_CANCEL` prune expired `_pendTrade` (`now < pt.at or (now - pt.at) > 2`) and clear zero-copper priced `_pendTrade`; `ERR_TRADE_CANCELLED` resets `tradeState` when `tradeState.open`; `aq` clears `Driver._pendTrade` on non-completion removal (`not f`); `bh` (`MakeCompletedRecord`) clears a `0c` `_pendTrade` when `offered <= 0`.
    *   Widen quick-leave check to `(stage == "joined" or stage == "summoning") and (adapterId == "whisper" or (_farAt and _nearAt))`.
    *   In `UI_INFO_MESSAGE`: accumulate `d.paidAmount = TipInfo(d).paid + offered` (handles manual `MarkPaid` + trade 2 tip, `0c` free-summon pre-arrival/post-arrival tips, and quick-left canonical completed record; drops `price == 0` fallback while `tradeState.open`, requiring `offered > 0` within `2s`); track `d._recCopper` and record copper-only delta (`newPaid - d._recCopper`) whenever `_statRec == true` so late-tip copper is never dropped and ride count `r` is never double-counted.
*   Update `OnThanksClicked(reqId)`: add a direct combat/restriction guard (`if not k() and (L() or w()) then return false, "restricted" end`) at function entry so direct calls or combat-race clicks where `/stopmacro [combat]` aborts the macro never stamp `thanked = true` or call `MarkDone`; when `k()` (Test Mode) is true, emit a `[Test Mode]` simulated thanks print (matching `ThankCompleted` parity) before stamping `entry.thanked = true` and calling `MarkDone(entry.id)`.
*   Update `NextButtonPlan` (extend `q(...)` return with `isTip`, `tipAmount`): call `BuildThanksText(l, maxMsgBytes)`, guard `target == ""` or `maxMsgBytes <= 0`, and emit gold tip title/subtitle when `info.isTip`.
*   Add `Driver.ThankCompleted(reqId, kind)`: resolve by `reqId` across `lastCompletedSum`/`lastCompletedMss`/`lastCompleted` (falling back to `kind`); guard `InCombat()`/`IsRestricted()` -> `false, "restricted"`; resolve `chat = AdapterHost.Get("chat")` -> `false, "no_adapter"` if missing; simulate locally in Test Mode (`0` live whispers, `thanked = true`, return `true, "test_mode"`); in live mode set `thanked = true` strictly when `chat.SendWhisperSafe(target, msg) == true`; emit `DRIVER_CHANGED`.
*   Update `Driver.DismissCompleted(kind, reqId)` to support optional `reqId` filtering; `Driver.ClearLog(kind)` is lane-scoped via `aY(kind)` (falling back `lastCompleted = lastCompletedSum or lastCompletedMss`, matching `aY` and the `1s` expiry ticker per `17y-5k`/`T4-10`), while `Driver.ClearLog()` (0-arg), `Driver.Close()`, and `PLAYER_LOGOUT` clear all 3 slots (`lastCompleted`, `lastCompletedSum`, and `lastCompletedMss`, `W-09`).

#### 5. `OpenSummon/UI/MainWindow.lua` & `OpenSummon/UI/Theme.lua` (Modify)

*   `UI/Theme.lua`: Verify `"gold"` accent support in `SetSummonButtonAccent` (add if absent); apply `opt_mapqb.md` lossless trims (`364 B`).
*   `UI/MainWindow.lua`:
    *   Apply Phase 0 Option A-SweetSpot (`+370 B`, `MiniHud` `do...end` sibling rule avoiding `63/60` compile failure, shared `c.u` on helper table `c`, constant pool `a`) + Tier 1+2 trims (`-3,591 B`, optional Tier 3 `-1,272 B`) + hot-path closure/dirty-check fixes (measured `--strict`: `84` EOF locals, `89` peak, `42` uv51, `93` maxstack).
    *   Preserve MageSS `Not leader` badge, `PAUSED (Not leader)` status, Start non-leader guard, and Ride List `|cff38bdf8MageSS|r` label.
    *   **`OpenSummonMessagesModal` (`#27/#20`, isolated IIFE capturing `c`/`c.j` upvalues):** `640 x 510` split modal exposing `menuBtns`, `editBox`, `chipBtns`, `tipCard`, `tipMinusBtn`, `tipPctBox`, `tipPlusBtn`, `tipPresetBtns`, `previewCard`, `previewText`, `previewNote`, `saveBtn`, `resetMsgBtn`, `resetBtn`, `closeBtn`, `SelectMessageType(id)`, `ToggleMessagesModal()`, `RefreshMessagesModal()` (early-exits when hidden via `:IsShown()` and preserves dirty drafts via `i.ss`/`i.sp` DB snapshots). Transactional `m._drafts` for edits, `Reset Message` (text only, decoupled `tipThresholdPct`), and `Reset All` (all 7 + `20%` draft); cursor capture before blur; `tipPctBox` validation & `Escape` revert; `OnHide` draft discard; `UISpecialFrames` `not OS.IsSecret(UISpecialFrames)` dedup guard; worst-case `255 B` macro warning in `previewNote` using `"48 B"`; `0` post-build `SetBackdrop`.
    *   **`"Check competition"` & `OpenSummonCompetitionModal` (`#21`, isolated IIFE capturing `c`/`c.j`/`c.u` upvalues):** Mini HUD (`grip 34 + setupBtn 175 + compBtn 175`); Drive Setup Card 1 `priceBox` right edge `x = 200`, hint `"e.g. 1g, 50s, 0"` (`[206..324]`), `compBtn (124 x 20)` at `TOPRIGHT (-10, -50)` (`[330..454]`, enabled for Warlocks & Mages); `460 x 444` modal exposing `summaryCard`, `yourPriceText`, `marketText`, `destFilterBtn`, `allFilterBtn`, `countLabel`, `listFrame`, `compScroll`, `rows[1..8]`, `emptyLabel`, `moreLabel`, `refreshBtn`, `closeBtn`, `ToggleCompetitionModal()`, `RefreshCompetitionModal()`. Uses `AdapterHost.GetDrivers(wanted, false, isMageOnly and "mage" or true)`, active `open` non-full market stats, `PingAll()` without `force`, `_osLastTxt` cache on `refreshBtn.text`, BOTH `DRIVERS_CHANGED` guards (`compModal:IsShown()`), `UISpecialFrames` secret/dedup guard, no `/os comp`, `0` post-build `SetBackdrop`.
    *   **`OpenSummonQueueDrawer` (`#23`) & `SyncCastButton` (`#20`):** Completed rows render `btn1` (`"Thank"` / gold `"Thank Tip"` / disabled dim `"Thanked"` with `SetMotionScriptsWhileDisabled(true)`) + `btn2` (`"Dismiss"`) + hidden `btn3`; `S(...)` re-enables `btn:SetEnabled(true)` for non-`"Thanked"` states; queue click handler `v` (inside `G`) handles `"thank"` -> `Driver.ThankCompleted(e.reqId, laneKind)` (checking `"combat"` and `"restricted"` returns) and `"dismiss"` -> `Driver.DismissCompleted(laneKind, e.reqId)` (note intentional reversed parameter order preserving legacy `DismissCompleted(kind)` compatibility!); `b.SyncCastButton` applies `"gold"` on `plan.mode == "thanks" and plan.isTip == true` with priority over `"blue"` MageSS.

#### 6. Remaining Lossless Trim & Fix Files (`Core/TestMode.lua`, `Engine/Rider.lua`, `Adapters/*`, `UI/*`) (Modify)

*   `Core/TestMode.lua`: Clear `Driver.lastCompletedSum` and `Driver.lastCompletedMss` alongside `Driver.lastCompleted` on Test Mode disable; apply `opt_testmode.md` lossless trims (`3,535 B` Zero-risk / `3,735 B` Zero+Low).
*   `Engine/Rider.lua`: Fix `OpenTradeWithDriver` local `b` shadowing `OS` (`0 B`); apply `opt_rider.md` lossless trims (`2,402 B` Zero-risk / `2,592 B` Zero+Low).
*   `Adapters/Native.lua` (`1,579 B` Tier 1), `Adapters/WuberBridge.lua` (`1,815 B` Tier 1, keeping `WuberScan` intact and preserving `A.v` `onSent` + `8s` fallback timer), `Adapters/WyftBridge.lua` (`84 B`), `Adapters/SummonersUnion.lua` (`165 B` Tier A / `398 B` A+B), `Adapters/PublicChat.lua` (`941 B` Tier A / `1,069 B` A+B; `OS.CleanTpl` sanitization + `PostGeneralAd` `600s` floor / `60s` cross-channel gap), `Adapters/ExternalStubs.lua` (`43 B`), `UI/WorldMapPins.lua` (`862 B` A+B), `UI/QuickBookMenu.lua` (`607 B` A+B UV-safe), `UI/MinimapButton.lua` (`385 B` A+B), `UI/StepBar.lua` (`269 B` A+B): preserve all landed `v0.5.2` coexistence fixes and apply strictly lossless verified trims from `opt_*.md`.

#### 7. `tests/run_lua_tests.mjs` (Modify)

*   `15f` (`L4008`): `"0.5.1"` -> `"0.5.2"`.
*   `17s-2` (`L8336-8356`): outbound `D f[11]` / `R f[6]` expected version `"0.5.1"` -> `"0.5.2"` (keep `Ping` `"2.6.5"`).
*   `17u-19` (`L11055-11109`, incl. `L11062`): shift newer peer version `"0.5.2" -> "0.5.3"`, secondary `"0.5.3" -> "0.5.4"`, add `"0.5.2"` to `badV`.
*   `17t-3` (`L9728-9904`), `17u-12` (`L10674-10715`), `17v-1` (`L11116-11198`), `17v-2` (`L11200-11297`): update `OpenSummonMessagesModal` assertions to the `640 x 510` 7-type split modal (`SelectMessageType`, `editBox`, `chipBtns`, `tipCard`, `previewText`, `saveBtn`, `resetMsgBtn`, `resetBtn`, `closeBtn`, transactional `m._drafts` where `OnEnterPressed`/`ClearFocus` no longer auto-commit to DB, `Reset Message` decoupled from `tipThresholdPct`, `0` overlaps, `0` post-build `SetBackdrop`, secret/blank/sanitize/`Escape` invariants). Keep `17v-3..5` intact.
*   `17x-2` (`L12306-12315`, `L12447`): update completed-row checks to `btn1 = Thank` + `btn2 = Dismiss` (clicking `btn2` for Dismiss), preserving single-slot and `Cleared 3` invariants.
*   `17y-1b` (`L14748-14771`): update expected badge `|cff38bdf8Mage|r` -> `|cff38bdf8MageSS|r` and error strings `v0.5.1 -> v0.5.2`.

#### 8. New `v0.5.2` Verification Suites (Create in Stage 3)

Location: `C:\Users\Fernando-PC\.gemini\antigravity\brain\e64a0a23-e51a-4c01-80e5-f7ccace3bdb4\scratch\` (or promoted to `F:\OpenSummon\tests\` after Stage 3 review):

*   `v52_t1_custom_messages.mjs` (`#27`: 7-type menu, transactional `m._drafts` across switches/`Reset Message`/`Reset All`/`Save`/`Close`, decoupled `tipThresholdPct`, cursor-preserving chip insertion, live preview + `"48 B"` + macro warning, `Escape` on `editBox` & `tipPctBox`, empty/corrupt/secret DB, combat lock, `0` overlaps, `0` post-build `SetBackdrop`).
*   `v52_t2_tip_thanks.mjs` (`#20`: `schemaVersion = 2` backfill & corrupt clamping `0..500`, UI presets/stepper, exact integer boundaries including `14000 * 1.1` IEEE-754 case, `0/10/20/100/500%`, `0c` free summon + tip with `"Free"` price & zero `"Ask"` leakage, manual `MarkPaid` + Trade 2 tip, `{paid}`/`{tip}` `"0c"` formatting, blank `tipThanksText` -> `driver.thanksText` -> default fallback, word-boundary `<= 255 B` macro + `/uninvite`, `"gold"`-over-`"blue"` MageSS cast accent, zero auto-whispers).
*   `v52_t3_competition.mjs` (`#21`: Mini HUD + MageSS Mini HUD + Drive Setup `x = 200` / `"e.g. 1g, 50s, 0"` / `compBtn` geometry, `460 x 444` modal `0` overlaps & `0` post-build `SetBackdrop`, `My Destination` vs `All`, single-pass objective `GetDrivers` with MageSS-only `magePrice` sort, active `open` non-full market stats, self-exclusion, `Refresh` -> `PingAll()` without `force` + `20s` cooldown, BOTH `DRIVERS_CHANGED` guards, combat/secret/empty DB, zero `/os comp`).
*   `v52_t4_recent_thank.mjs` (`#23`: `Thank` / gold `Thank Tip` / disabled dim `Thanked` + `Dismiss`, button recycle re-enable, canonical record sharing across quick-leave `GROUP_ROSTER_UPDATE <-> UI_INFO_MESSAGE`, `_pendTrade` `<= 5s` TTL + cancel clear, `0c` free-summon late-tip copper-delta stats without double-counting `r`, unexpired unthanked eviction protection, `SendWhisperSafe == true` guard, Test Mode local simulation, `OnThanksClicked` `thanked = true`, `30s` expiry, `ClearLog`, `Close()`, `PLAYER_LOGOUT`, combat/secret safety).
*   `v52_t5_magess_leader.mjs` (`CanInvite()` leader/assistant/solo matrix, `Open`/`SetMageScrollEnabled` error strings, hard `not_leader` auto-pause with `autoPause = false` and `true`, auto-resume vs manual pause, dual-host Warlock isolation, Mini HUD & Setup badges, Ride List `MageSS` label, combat/secret safety).
*   `v52_t6_wuber_coexist.mjs` (All 4 coexistence fixes + `HOST-BUG-01` `CountOpenDrivers`/`HasOpenDriverFor` cold-vs-warm parity + `OpenTradeWithDriver` `ClearAutoTradeGuard` fix).

### Verification Plan

*   **Static Policy, ToS, Lua 5.1 & Byte Budget Audit:**
    *   `C:\Users\Fernando-PC\AppData\Local\Programs\Python\Python311\python.exe F:\OpenSummon\tests\fairness_audit.py` -> Exit `0`, `code <= 608,000 B` (`< 614,400 B`), `media < 1,638,400 B`, `20` TOC Lua files, `0` orphans, `0` Places collisions, `0` banned names/VIP/ToS APIs, `SendChatMessage` only in `Adapters/PublicChat.lua`.
*   **Lua 5.1 Compiler Prototype Limits:**
    *   `node C:\Users\Fernando-PC\.gemini\antigravity\brain\e64a0a23-e51a-4c01-80e5-f7ccace3bdb4\scratch\v052_lua_metrics.mjs` -> All 20 `.toc` files: `locvars <= 200`, `peakActive <= 200`, `uv51 <= 60`, `maxstack <= 250`, `CR = 0` (`MainWindow <= 95` peak locals / `<= 45` uv51).
*   **Full Existing Regression Suite (`17/17`):**
    *   `node F:\OpenSummon\tests\run_lua_tests.mjs` -> `ALL 17/17 LUA TEST SUITES PASSED (fengari)`, `#__OS_TEST_ERRORS == 0`.
*   **New `v0.5.2` Feature & Base Suites (`v52_t1..t6`):**
    *   `node C:\Users\Fernando-PC\.gemini\antigravity\brain\e64a0a23-e51a-4c01-80e5-f7ccace3bdb4\scratch\v52_t<1..6>_*.mjs` -> `100%` assertions PASS, `0` frame overlaps, `0` OOB widgets, `0` post-build `SetBackdrop` calls, `#__OS_TEST_ERRORS == 0`.
*   **Performance Regression Gate:**
    *   Solo `node C:\Users\Fernando-PC\.gemini\antigravity\brain\e64a0a23-e51a-4c01-80e5-f7ccace3bdb4\scratch\sf_bench.mjs` -> Exit `0`, **`OVER_50MS = 0`** (improved from baseline `2`).
    *   `node --expose-gc C:\Users\Fernando-PC\.gemini\antigravity\brain\e64a0a23-e51a-4c01-80e5-f7ccace3bdb4\scratch\v052_perf_baseline.mjs` -> `RefreshDrive <= 5 ms` p50, warm `GetDrivers <= 0.2 ms` p50.
