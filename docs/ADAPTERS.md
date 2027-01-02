# OpenSummons Adapter Specification

OpenSummons uses a pluggable **Phone + Apps** design (one universal client talking to multiple summon networks). `OpenSummon/Engine/AdapterHost.lua` owns the unified driver directory, TTL (time-to-live) pruning, deduplication, and fair sorting. Each adapter translates its network into standard driver sightings and ride events.

## Adapter Interface

Register an adapter with `OS.AdapterHost.Register(adapter)` and call `OS.RegisterPrefix(prefix)` plus self-register `CHAT_MSG_ADDON`:

```lua
local MyAdapter = {
  id = "mynet",          -- unique lowercase key
  label = "My Network",  -- short display label
  enabledDefault = true, -- initial enabled state in OpenSummonDB
  readOnly = false,      -- true for passive chat parsers
  prefix = "MYNET",      -- addon message prefix (optional)
  isStub = false,        -- optional: true marks Phase 2 stubs (blocked from RunFix)
  stubNote = nil,        -- optional: label shown on disabled stub rows
}

-- Required lifecycle / metadata
function MyAdapter:Init(host) ... end
function MyAdapter:SetEnabled(on) ... end
function MyAdapter:Stats() return { rx = 0, tx = 0, dropped = 0, seen = 0 } end

-- Read/write adapters (optional for readOnly adapters)
function MyAdapter:BroadcastShift(shift) ... end
function MyAdapter:CloseShift(shift) ... end
function MyAdapter:Ping() ... end
function MyAdapter:SendRequest(target, req) ... end
function MyAdapter:SendAccept(target, reqId, price, eta) ... end
function MyAdapter:SendDecline(target, reqId, reason) ... end
function MyAdapter:SendCancel(target, reqId) ... end
function MyAdapter:SendQueuePos(target, reqId, pos, eta, force) ... end
function MyAdapter:SendStage(target, reqId, stage, payee, crew) ... end
function MyAdapter:SendLanded(target, reqId) ... end
function MyAdapter:SendSummonAccepted(target, reqId) ... end

-- Optional hooks called by AdapterHost / Driver / UI
function MyAdapter:BroadcastBounty(place, copper, minsLeft) ... end
function MyAdapter.ReachFacts() ... end
function MyAdapter.ActiveChannelName() ... end
function MyAdapter.NeedsManualJoin() ... end
function MyAdapter.ResetWalk(startWalk) ... end
function MyAdapter.ClearRefusal() ... end
function MyAdapter.ResetReachProofs() ... end
-- Chat adapter helpers: OpenWhisper, SendWhisperSafe, PostServicesAd, PostGeneralAd, PostAd, GetAdChannel, ServicesCooldownRemaining, GeneralCooldownRemaining, AdCooldownRemaining
```

## Normalized Sighting Table

Adapters report sightings via **dot syntax**: `host.ReportDriver(adapterId, sighting)` (all `AdapterHost` callbacks — `ReportDriver`, `OnIncomingRequest`, `OnRideEvent`, `RemoveDriver`, `IsEnabled`, `HasStructuredDriver`, `GetSightingCount` — use dot syntax, never colon syntax).

`AdapterHost` rejects self-driver sightings and unknown or mismatched factions, clamps `ts <= OS.Now()` (`GetTime()` monotonic seconds), drops sightings when `OS.PlayerFaction() == ""`, enforces a `250`-sighting cap per adapter, and prunes stale entries (`180s` native/structured TTL, `660s` Wuber/Wyft TTL, `720s` Summoners Union TTL, `120s` read-only chat TTL). Only clean neutral fields are stored:

| Field | Type | Bounds / Notes |
|---|---|---|
| `name` | string | Display name (two-word and hyphenated Forever names preserved) |
| `rawName` | string | Optional canonical `Name-Realm` sender string for cross-realm whispers |
| `dest` | string | Canonical place key or display name |
| `destKey` | string | Normalized place key (computed by `AdapterHost`) |
| `destWire` | string | Original sanitized wire destination (`<= 32` bytes) |
| `mapID` | number | Optional WoW UI map ID (`1..100000`, zeroed if `x == 0 and y == 0`) |
| `x`, `y` | number | Optional normalized coordinates (`0..1`) |
| `price` | number | Copper (`0..999999999`; `0` = Free on Quick Ride, else `Ask`) |
| `state` | string | `"open"`, `"busy"`, `"paused"`, or `"offline"` |
| `seats` | number \| `nil` | Open party/raid seats (`0..39`; `nil` = unknown, NEVER coerced to `0`; `0` = full) |
| `queue` | number | Pending riders (`0..99`) |
| `faction` | string | Required `"H"` or `"A"` matching local player faction |
| `note` | string | Sanitized short note (`<= 64` bytes) |
| `quickRide` | boolean | Accepted only when `adapterId == "native"`, `driverClass == "WARLOCK"`, and `driverLevel >= 20` |
| `driverClass` | string | Inbound class hint (`"WARLOCK"` checked for Quick Ride eligibility) |
| `driverLevel` | number | Driver level (`0..80`) |
| `mageScroll` | boolean | Accepted only when `adapterId == "native"` (`true` if offering Mage Scroll Service) |
| `magePrice` | number | Mage Scroll Service copper price (`0..999999999`; `0` = `FREE`; accepted only when `adapterId == "native"` and `mageScroll == true`, else `0`) |
| `warlockOpen` | boolean | Whether the Warlock summon lane is open (`false` for MageSS-only shifts; defaults to `true`) |
| `resting` | boolean | Accepted only when `adapterId == "native"` (`true` when host is resting / eligible for MageSS) |
| `ts` | number | Sighting timestamp (`<= OS.Now()`) |
| `readOnly` | boolean | `true` if adapter cannot send structured bookings (demoted below structured peers on ties) |

Fields such as `version`, `realm`, `avgSummon`, `danger`, `guildHouse`, and `team` are **not** stored by `AdapterHost.ReportDriver` or preserved across merges in `Core/FairSort.lua`.

**Fairness Invariant (Do Not Forward):** Third-party priority/promotional fields (such as Wuber `f[25]` status flag, `f[33]` `wuberHour`, `f[34]` proof flag, `Q f[3]`, and `VG` messages) and Summoners Union player/guild flag/sync packets (`F`, `R`, `X`, `Y`, `B`, `Q`) are never forwarded into `AdapterHost`, `FairSort`, or `Blocklist` (no auto-blocklist). See [FAIRNESS.md](../FAIRNESS.md) and [CODING_STANDARDS.md](CODING_STANDARDS.md).

## Built-In Adapters

1. `native` (`OPENSUM` v1) — read/write open protocol, enabled by default. See [PROTOCOL.md](PROTOCOL.md).
2. `wuber` (`WUBER` v1) — clean-room bridge to third-party Wuber channels/whispers. Starts at `s.li = 48` (`slotScanLimit`, 4 rounds) and dynamically expands up to slot `400` (round `34`, `Wuber<Word><F>[round]`, round 1 omits number). Uses sender-bound `D`/`X`, `f[29]` ruleset codes (`A..J`), `f[32]` serverId fallback, `f[26]` monotonic ordering, `f[27]` slot voice voting, `f[28]` `ahead`, `f[35]` relay, `K` gossip, `W` bounties, `WuberHelperData` seeding, `WhisperDiscoveryRound`/`pumpWdQueue()` (up to `16/min`), `IsConflictLoaded()` `CHAT_MSG_SYSTEM` guard (exits early when standalone `Wuber` is co-loaded to prevent false `DRIVER_UNREACHABLE` evictions from peer probes), outbound skip below `minPrice = 10000` (`1g`, emits `X` if previously broadcasting), `portal <-> waiting` stage mapping (skips outbound `ingroup`, accepts `gift`), and VIP stripping (`f[25]`, `f[34]`, `Q f[3]`, `VG`). Enabled by default.
   - `pickSendAdapter` (local helper backing `AdapterHost.CanSendRequest` / `AdapterHost.SendRequest`) prefers native `OPENSUM` whenever `"native"` appears in the merged sighting's `sources` (so two OpenSummons peers talk natively even if a bridge carried the winning `ts`), otherwise routes via the winning merged sighting's `adapterId` (exported `FairSort.ShouldReplace` ranks structured over `readOnly`, gives a live `open` native `OPENSUM` sighting precedence over a non-`open` third-party sighting for the same driver, then picks newest `ts`, breaking exact ties via `native > wuber > wyft > sumunion`; secondary `MageSS` enrichment of `mageScroll`/`magePrice`/`resting` requires matching normalized destinations), and excludes `wuber`, `wyft`, and `sumunion` on both Quick Rides and Mage Scroll Service (`MageSS`).
3. `wyft` (`WYFT` / `WUBER` wire protocol, `OpenSummon/Adapters/WyftBridge.lua`) — separate clean-room read/write bridge instantiating `OS.CreateWuberCompatBridge` on `Wyft<Word><F>[round]` (up to slot `400`, round `34`) plus `WyftNet`. Allows `0c` Free rides (while `wuber` stays `>= 1g`), runs an independent `IsConflictLoaded()` (`IsAddOnLoaded("Wyft")`) conflict check including the `CHAT_MSG_SYSTEM` guard, and shares single-owner `"WUBER"` whisper routing with `wuber` so there are zero duplicate requests or declines. Enabled by default.
4. `sumunion` (`SUMUNION` v1, `OpenSummon/Adapters/SummonersUnion.lua`) — clean-room read/write interop with **The Summoners Union** (`MIT License, Copyright (c) 2026 OrganicCarrots`). Joins exact channel `"SummonersUnion"` (after login `/1`–`/2` settle; `Adapters/SummonersUnion.lua` still never calls `SwapChatChannelsByChannelIndex` or `KeepUnionChannelLast`, while centralized `Core/Init.lua` `OS.PushAddonChannelsBehindServer()` keeps OpenSummons network channels behind WoW server channels and skips reordering `"SummonersUnion"`, `Wuber*`, or `Wyft*` channels whenever `TheSummonersUnion`, `Wuber`, or `Wyft` is co-loaded; never leaves `"SummonersUnion"` when `TheSummonersUnion` is loaded, and never auto-rejoins on `YOU_LEFT`). Accepts/sends only `1~S~` summon packets (`on`/`off` on `CHANNEL` `"SummonersUnion"` strictly — zero `GUILD`/`PARTY`/`RAID` listening; `req`/`ok` on `WHISPER`, `<= 255` bytes, Warlock `level 20..100`, `seats = nil`, `mapID = 0`, `720s` sighting TTL). Enforces a `30s` advert gap, `300s` heartbeat, and TX pacing/cap of `19/60s` (`1.2s` gap) standalone or `8/60s` (`1.5s` gap) when `TheSummonersUnion` is loaded. **Never sends `1~Q~`** (`Ping()` = 0 TX), **ignores `F/R/X/Y/B/Q` flag/sync packets** (no auto-blocklist), **never reads `_G.SummonersUnionDB`**, and **never runs Quick Ride on `SUMUNION`** (`quickRide = false`). Enabled by default.
5. `chat` (`PublicChat`) — registers 5 events: `CHAT_MSG_CHANNEL`, `CHAT_MSG_SAY`, and `CHAT_MSG_YELL` to parse driver ads, plus `CHANNEL_UI_UPDATE` and `CHAT_MSG_CHANNEL_NOTICE` to invalidate its `ActiveChannelName()` channel cache (never `CHAT_MSG_WHISPER`). Handles `1g 50s` / `1,5g` / `1,000g` prices (ignores copper `c`), reports `seats = nil`, and excludes non-summon keywords (`tank`, `healer`, `heal`, `dps`, `lfg`, `boost`, `carry`, `layer`, `have summon`, `got summon`, `[wuber eats]`, `lf%d+m`; note `"mage"`/`"portal"` are not in `EXCLUDE_WORDS`). Also provides opt-in `TryWhisperBack` for `/Services` demand (`1x/player/hr`, `>= 8s` gap, `30/hr` cap, blocked in raids/instances/dead/combat/full), `SendWhisperSafe`, `OpenWhisper`, and manual ad posting via `PostServicesAd` (`/Services`, `300s` floor), `PostGeneralAd` (`/General`, `GENERAL_MIN_COOLDOWN = 600s` floor), and `PostAd` / `GetAdChannel` (`adCooldown` `300..1800s`, default `900s`, with `CROSS_CHANNEL_GAP = 60s` cross-channel gap enforced between `/Services` and `/General` posts). Templates are sanitized via `OS.CleanTpl(v, maxBytes, default)` (`not OS.IsSecret(v) and type(v) == "string"` -> `OS.Sanitize`, `<= 180 B`, fallback to default, plus post-`FormatTemplate` fallback to `OS.DEFAULTS.driver.adText` when blank) and formatted with `OS.FormatTemplate` placeholders `{rider}`, `{driver}`, `{dest}`, `{price}`, `{kw}`, `{paid}`, `{tip}` (numeric `{paid}`/`{tip}` format with `"0c"` zero fallback via `OS.FormatMoney(val, "0c")`, and `Driver.BuildThanksText` passes `"Free"` for `{price}` when `agreed == 0`). Enabled by default.
6. `demondash`, `oddjobs` (`OpenSummon/Adapters/ExternalStubs.lua`) — disabled-by-default Phase 2 stubs (`isStub = true`) reserved for future verified networks.
