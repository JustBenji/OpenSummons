# OpenSummons

> **"They are the app. We are the phone."** *(One universal addon that connects to multiple summon networks at once.)*

A lean, clean-room, MIT-licensed universal summoning addon for *World of Warcraft: Forever* (`1.60.1`, `Interface: 16001`).

OpenSummons lets riders and warlock drivers see, compare, and coordinate summons across multiple independent addon networks and public chat in one fair, transparent window — with **zero VIP overrides, zero hardcoded players, and zero hidden routing**.

- **CurseForge Project ID:** `1917668`
- **Repository:** https://github.com/JustBenji/OpenSummons
- **Specs:** [FAIRNESS.md](FAIRNESS.md) · [docs/PROTOCOL.md](docs/PROTOCOL.md) · [docs/ADAPTERS.md](docs/ADAPTERS.md) · [docs/CODING_STANDARDS.md](docs/CODING_STANDARDS.md)

## Why OpenSummons Exists

1. **Universal ("Phone + Pluggable Apps"):** Runs its own open `OPENSUM` protocol and loads pluggable network adapters — including clean-room read/write bridges to `WUBER` (with dynamic overflow channel discovery), **Wyft** (`WYFT`, supporting `0c` Free rides and `WyftRide*`/`WyftNet` channels), and **The Summoners Union** (`SUMUNION`, MIT License, Copyright (c) 2026 OrganicCarrots), public chat parsing, plus stubs for future adapters.
2. **Provably Fair (Zero-VIP):** Every player's sort position comes strictly from transparent, client-side rules in [FAIRNESS.md](FAIRNESS.md), enforced by automated tests.
3. **Lean & ToS-Safe:** Native Classic WoW UI with only the OpenSummons emblem and World Map teardrop pin (`2` TGA textures, `logo64.tga` + `pin_drop.tga`, `29,038 B`). Protected actions — casting *Ritual of Summoning*, entering or confirming Trade, kicking, and posting `/Services` ads — always require a real player click. Default-ON convenience helpers (`autoInvite`, `autoAcceptInvite`, `driver.autoTrade` and `rider.autoTrade` — opens Trade only, never puts gold or confirms — `autoAcceptMageScroll`, and `autoKickAfterThanks` after clicking `Thank & Finish`) plus opt-in `autoLeaveOnCancel` (default OFF), automated Wuber whisper discovery (`<= 16/min`), whisper `Q` replies, bounty whispers, and opt-in `Whisper Services` are documented openly below.

## Features

- **Ride tab:** Three-mode chooser (`List` | `Map` | `Quick Ride`), `Where to or driver?` search + `X` clear, `Mage friendly` filter, `Refresh` button, scrollable deduplicated driver list (mouse wheel + scrollbar) with `[S]` `Book MageSS` (`Mage Scroll Service`) row action, cropped Azeroth hub map, `Quick Ride` (5 tries, 6s failover; Free `0c` Choice 1 or dynamic `10s..2g` curve) vs normal `QuickBook` (3 tries), `Request a Ride` bounty card, World Map Pins with solid popover, active ride banner (`Cancel` + 5-step `StepBar`), bottom `OpenSummonRideActionBtn`, and detached `OpenSummonRiderHud`.
- **Drive tab:** `Setup` | `Statistics` sub-views; `Warlock Summon Setup` card (`Warlock` toggle, `Destination`, `Current Location`, `Price`, `Check competition` modal, `Note`, `Quick Rides` opt-in, `Whisper Services` opt-in), `MageSS (Mage Scroll Service)` card (`OFF`/`ON`, price/`FREE`, `HUD:` `All-in-One` / `Split HUD`), 3-slot Clicker Crew with Friends/Guild pre-invite status + `Invite Crew`, and `Start Summon Service` / `Return to Mini HUD`.
- **Driver Mini HUD & Queue Drawer:** Shift controls (`Pause`/`Resume`, `Stop Service`, `Post Ad in Services` / `Post Ad in General` with `Wait MM:SS` cooldown, `Whisper Services: ON/OFF`, `QR: ON/OFF`, `Reachability` badge, `Setup`, and `Check competition`), 5-step `StepBar`, optional Split HUD (`OpenSummonMageMiniHud` + `OpenSummonMageQueueDrawer`), and 3-row scrollable `OpenSummonQueueDrawer` (showing `[MageSS]` rows plus `Accept`/`Decline`/`Block`, `Invite`/`Whisper`/`Decline`, `Paid`/`Trade`/`Kick`, free-arrival `Done`/`Whisper`/`Kick`, active-stage `Done`/`Trade`/`Kick`, and completed-row `Thank` / `Thank Tip` / `Dismiss`).
- **Combat-safe Summon Buttons & Keybinds (`Bindings.xml`):** `OpenSummonCastButton` (`UIParent` `SecureActionButtonTemplate`) stays shown while driving or paused (deferred to `PLAYER_REGEN_ENABLED` if toggled in combat), handling `invite` (including 5s Quick Ride accept), `summon` (with `/p` or `/ra` callout trimmed to `<= 255` bytes), `thanks` (`/w` + `/uninvite` when `autoKickAfterThanks` is ON, and stays available on the big Driver HUD button for 5s when a paid/arrived rider leaves early under `#34`, skipping `/uninvite`), `wait`, and `idle`; Split HUD adds `OpenSummonMageCastButton` (MageSS button), and riders get `OpenSummonRiderHudBtn` (Rider Action / MageSS Teleport). All 3 click buttons plus `OPENSUMMON_TOGGLE` are bindable under *ESC -> Key Bindings -> AddOns -> OpenSummons*.
- **Networks tab:** 7 adapter rows (`OPENSUM` native `[OS]`, `WUBER` bridge `[W]` with live channel status, `Wyft Bridge (WYFT)` `[WY]` with live channel status, `Summoners Union` clean-room `SUMUNION` bridge `[U]` with `SummonersUnion` channel status, `PublicChat` with `Ads` / `/Services` counts, plus disabled-by-default stubs for Demon Dash and Odd Jobs) and per-row one-click `Fix` buttons. Header status button opens `OpenSummonReachModal` diagnostics. Use `/os fairness` for ignored-VIP counts.
- **Blocklist & Settings tabs:** 5 top-level tabs (`Ride`, `Drive`, `Networks`, `Blocklist (N)`, `Settings`). Blocklist manages local silent-drop rider/driver blocks and `Clear Let-Downs`. Settings includes `Auto-Invite Riders`, `Whisper Services`, `Auto-Thank Driver (Rider)`, `Alert Sounds & Flash`, `Auto-Pause Driver Shift`, `Auto-Leave Party on Cancel`, `Party Callout in Macro`, `Show Minimap Button`, `Show World Map Pins`, `Map icon size` (`Large Pin` / `Small Pin` / `Logo`), `Auto-Open Trade (Driver)`, `Auto-Open Trade (Rider)`, `Auto-Teleport (MageSS)`, `Realm Ruleset` (`Auto` / `EU-PvE..US-HC`), `Seats Mode` (`Auto`/`Raid`/`Manual` + count), `Min Shards`, `CD(s)` (`300..1800s`), `Whisper word`, `Aggressive whispers` + `Words:`, `Custom Messages` modal (ad + Services/General channel, whisper-back, invite whisper ON/OFF, party callout, driver/tip/rider thank-you messages, Tip Thanks ON/OFF, and `5%`–`500%` tip threshold), `Alert Sounds` (`Sounds...` modal), `Resize HUDs`, local ride/summon history, `Save Settings`, and `Test Mode (UI Sandbox)`.
- **Minimap Button & Slash Commands:** Live numeric badge (queue count when driving, else open drivers), border pulse on driver queue or rider `pendingInviteFrom`/`pendingSummon`, right-click for `Settings`, and `/os` / `/opensummon` / `/opensummons`: `show`, `toggle`, `ride`, `qb`, `locations`, `map`, `drive`, `stats`, `mini`, `hud`, `reach`, `resize`, `sounds`, `testmode`, `mappins`, `networks`, `blocklist`, `block`, `settings`, `config`, `minimap`, `fairness`, `open`, `available`, `pause`, `resume`, `close`, `unavailable`, `status`.

## Safety Note on Other Addons

Before installing other third-party summoning addons (such as community-linked forks or *Summoners Union* packs), always inspect `.toc` and `.lua` files for unexpected external scripts, unverified trade hooks, or auto-whisper spam. In accordance with Blizzard's Terms of Service (ToS) and UI Add-On Development Policy, OpenSummons never automates trades or protected actions and never calls `AcceptTrade`, `SetTradeMoney`, `PickupTradeMoney`, `AddTradeMoney`, or `RunMacroText`. OpenSummons' built-in clean-room `SUMUNION` adapter connects over `SUMUNION` without requiring The Summoners Union addon, ignores `F/R/X/Y/B/Q` flag packets (no auto-blocklist), never sends `1~Q~`, never reads `_G.SummonersUnionDB`, and disables Quick Ride on `SUMUNION`.

## Install / Deploy

- **Players (recommended):** Install from **CurseForge** (Project ID `1917668`) or download the latest release ZIP from [GitHub Releases](https://github.com/JustBenji/OpenSummons/releases), extract into `<WoW>\_forever_\Interface\AddOns\OpenSummon`, and run `/reload` (or restart WoW).
- **Developers (`deploy.ps1`):** Deploys readable `OpenSummon\` by default; pass `-Packaged` to deploy minified `dist\OpenSummon` or `-SourceDir <dir>` for a custom source folder. Note that `scripts\deploy.ps1` **deletes all existing files** in the target `OpenSummon` folder before copying, and `-TargetDir` must end with `\OpenSummon`:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\deploy.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\deploy.ps1 -Packaged
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\deploy.ps1 -SourceDir "<path>" -TargetDir "<WoW>\_forever_\Interface\AddOns\OpenSummon"
```

Run `/reload` in-game after deploying.

## Verify Locally

Requires **Python 3.10+** and **Node.js** (install `fengari` once with `npm install --prefix tests`):

```powershell
npm install --prefix tests --ignore-scripts --no-audit --no-fund
python tests\fairness_audit.py                                    # Source-mode audit (zero-VIP, ToS-API, Lua 5.1, TOC, <1400 KiB stripped / <2048 KiB raw)
node tests\run_lua_tests.mjs --limits-only                        # Extended 17n Lua 5.1 VM ceiling checks
node tests\run_lua_tests.mjs                                      # Full Fengari Lua 5.1 unit & multi-client integration suite
python -m unittest tests\test_package_addon.py                    # Packager minifier unit tests
python scripts\package_addon.py --check --strict-budget --verify  # Release-mode budget (<640 KiB via --release-budget) + 17n verification
```

## License

MIT — see [LICENSE](LICENSE). Built from scratch as a clean-room implementation. No source code, media, or localization tables are copied from Wuber, The Summoners Union (MIT License, Copyright (c) 2026 OrganicCarrots), or any GPL-3.0 addon.
