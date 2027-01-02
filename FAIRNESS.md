# OpenSummons Fairness Guarantee

OpenSummons makes one verifiable promise: **no hidden favorites, ever.**

## Zero-VIP Contract

- Zero hardcoded character names, guilds, or realm favorites.
- Zero author, founder, sponsor, or supporter priority tiers.
- Zero cryptographic signature backdoors or "signed VIP" queue jumping.
- Zero price-bypass routing: a more expensive driver can never jump ahead of a cheaper driver because of a network flag.
- Zero remote control lists, global blocklists, or external telemetry feeds.

## Exact Sort Order (`OpenSummon/Core/FairSort.lua`)

When displaying or booking drivers going to the same destination, OpenSummons compares two drivers `a` and `b` in this exact, fixed 9-field order:

1. **Recent let-down penalty (local only, 24h TTL):** Drivers you locally flagged as having let you down sort last while their 24-hour timestamp is active (clearable in the **Blocklist** tab).
2. **Local favorites (local only):** Drivers you personally clicked `Fav` on sort first. Nobody else can put a driver here.
3. **Availability state (`FairSort.StateRank`):**
   - Rank `1`: `open` with `queue == 0` (and `seats == nil` or `seats > 0`)
   - Rank `2`: `open` with `queue > 0` (and `seats == nil` or `seats > 0`)
   - Rank `3`: `open` with explicit `seats == 0` (full party/raid; `seats == nil` is treated as unknown, never full)
   - Rank `4`: `busy`
   - Rank `5`: `paused`
   - Rank `6`: unknown / offline fallback
4. **Price priority (`pricePriority`, descending):** For normal Warlock listings, priced drivers (`> 0`) rank ahead of unpriced (`0`, displayed as `Ask`) rows; for Mage Scroll Service (`priceField == "magePrice"`), `0c` `FREE` hosts rank ahead of paid `MageSS` hosts (objective competition queries in `OpenSummonCompetitionModal` also pass empty `favs = {}` and `letDown = {}`).
5. **Price (ascending):** Lower copper price ranks higher within the same price-priority bucket. During merge (`FairSort.ShouldReplace`), structured sightings beat read-only chat, a live `open` native `OPENSUM` sighting beats a non-`open` (`paused`/`busy`) third-party sighting for the same driver, and remaining ties follow newest `ts` then `OPENSUM > WUBER > WYFT > SUMUNION` (never letting a lower-priority bridge overwrite a higher-priority structured price); secondary `MageSS` enrichment (`mageScroll`, `magePrice`, `resting`) requires matching normalized destinations.
6. **Queue length (ascending):** Shorter queue ranks higher.
7. **Structured network preference (`readOnly`, ascending):** Structured addon listings (`[OS]`, `[W]`, `[WY]`, `[U]`) rank ahead of passive read-only `[Chat]` rows when state, price, and queue are equal.
8. **Deterministic hourly tie-hash (`TieHash`):** When all objective fields match, a deterministic pure-Lua 5.1 hash of `(driverKey, destination, currentHour)` rotates ties evenly across every driver once per hour so nobody permanently sits at index 1.
9. **Canonical key:** Alphabetical canonical `driverKey` as the final total-order tie-breaker.

## Quick Ride Pricing & Hub Sorting (`FairSort.QuickRidePrice`, `FairSort.SortLocations`)

- **Free (`0c`) Choice 1:** Native `OPENSUM` Warlocks (level 20+) who opt into Quick Ride at `0c` with `autoInvite` ON, `queue == 0`, `seats == nil or seats > 0` (explicit `seats == 0` excluded on rider sightings; broadcasting drivers require `ComputeSeats() > 0`), and leader/solo form Choice 1 ahead of paid Quick Ride hubs (subject to a local 10-minute per-driver `freeCooldown` if an accepted Free Quick Ride fails to summon or is cancelled).
- **Dynamic paid curve (`10s..2g`):** Uses `min(supplyCurve, median)` clamped to `[1000, 20000]` copper (`10s` step down past 10 competing Warlocks: `max(1000, 5000 - floor((n - 10) / 2) * 1000)`).
- **Hub sorting (`SortLocations`):** Non-penalized hubs sort ahead of `allPenalized` hubs, then Free/paid Quick Ride hubs, then normal hubs.
- **Fair pick:** Quick Ride picks randomly (Fisher-Yates) from eligible drivers, preferring clean drivers before locally let-down drivers.

## Cross-Network Bridge Policy & Live Verification

When OpenSummons listens on the `WUBER` wire protocol (`OpenSummon/Adapters/WuberBridge.lua`), it:

- Binds `D` sightings and `X` removals strictly to the authenticated addon message `sender` (ignoring attempts to spoof another player via field `17`).
- Reads standard neutral interop fields (destination, coordinates, price, seats, queue, state, note).
- **Explicitly ignores** beacon field `25` (status flag), beacon field `34` (proof flag), `Q` field `3`, and channel kind `VG`, and never passes `wuberHour` (field `33`) into `FairSort`.
- Increments local counters (`ignoredVigFlags`, `ignoredVigProofs`) whenever third-party priority flags or `VG` packets are discarded.
- Guards `CHAT_MSG_SYSTEM` via `IsConflictLoaded()` when standalone `Wuber` or `Wyft` is co-loaded so peer probes never fire false `DRIVER_UNREACHABLE` evictions.

When OpenSummons listens on **The Summoners Union** (`SUMUNION`, MIT License, Copyright (c) 2026 OrganicCarrots) clean-room bridge (`OpenSummon/Adapters/SummonersUnion.lua`), it:

- Accepts and sends only `1~S~` summon packets (`1~S~on`, `1~S~off`, `1~S~req`, `1~S~ok`), bound strictly to the authenticated `sender` argument.
- **Never sends `1~Q~`** (`Ping()` emits zero packets) and **never routes Quick Ride on `SUMUNION`** (Quick Ride is restricted to native `OPENSUM`).
- **Explicitly ignores** all `SUMUNION` player/guild flag, report, batch, and query packets (`F`, `R`, `X`, `Y`, `B`, `Q`), maintaining **no auto-blocklist** or remote blocklist.
- **Never reads `_G.SummonersUnionDB`** (reads only client-local `OpenSummonDB` and Blizzard `CHAT_MSG_ADDON` events).

Navigation uses 5 top-level tabs (`Ride` | `Drive` | `Networks` | `Blocklist (N)` | `Settings`). Live ignored-VIP counts can be printed anytime via `/os fairness`.

## Automated Enforcement

`tests/fairness_audit.py` and `tests/run_lua_tests.mjs` run against the production `.lua` files and fail if:

- Any hardcoded VIP/author name appears in `OpenSummon/`.
- Any banned priority function name appears in `OpenSummon/`.
- Any unsafe automatic trade or macro-bypass API (`AcceptTrade`, `SetTradeMoney`, `PickupTradeMoney`, `AddTradeMoney`, `RunMacroText`, etc.) appears in `OpenSummon/`.
- Any addon file references `SummonersUnionDB` or `KeepUnionChannelLast`, sends `1~Q~`, or calls `SwapChatChannelsByChannelIndex` outside `Core/Init.lua` (`Adapters/SummonersUnion.lua` still never calls `SwapChatChannelsByChannelIndex` or `KeepUnionChannelLast`, while centralized `Core/Init.lua` `OS.PushAddonChannelsBehindServer()` keeps OpenSummons network channels behind WoW server channels and skips reordering `"SummonersUnion"`, `Wuber*`, or `Wyft*` channels whenever `TheSummonersUnion`, `Wuber`, or `Wyft` is co-loaded).
- A driver with a higher price or a forged VIP flag ever outranks a cheaper driver with the same availability and no local favorite flag.
