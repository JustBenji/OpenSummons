local _, OS = ...

-- ==== Wyft Bridge Registration ====
-- Instantiates the clean-room Wyft bridge via WuberBridge's shared factory
-- (loaded immediately before this file in OpenSummon.toc).
-- Omitted optional keys intentionally take OS.CreateWuberCompatBridge defaults:
--   prefix = "WUBER" (shared wire prefix)
--   minPrice = 0 (allows 0c Free rides, unlike wuber's 1g minimum)
--   useHelper = false (never reads external WuberHelperData)
--   refusedDbKey = "wyftRefusedChannels"
--   isPrimaryWhisperOwner = false (yields shared whisper ties to wuber)
local createBridge = OS.CreateWuberCompatBridge
if type(createBridge) == "function" then
  createBridge({
    id = "wyft",
    label = "Wyft Bridge (WYFT)",
    chanPrefix = "Wyft",
    legacyChan = "wyftnet",
    addonName = "Wyft",
    liveDbKey = "wyftLiveChannel",
    knownDbKey = "wyftKnownDrivers",
    orderDbKey = "wyftOrderLast",
    peerBridgeId = "wuber",
  })
end
