-- Public Chat adapter: passive parser for /Services, /say, and /yell ads,
-- opt-in /Services demand whisper-back, and manual /Services or /General ad posting.
-- Never listens to CHAT_MSG_WHISPER (owned exclusively by Engine/Driver.lua).
local _, OS = ...

-- ==== Adapter Metadata & Constants ====

local stats = { rx = 0, tx = 0, dropped = 0 }

local adapter = {
  id = "chat",
  label = "Public Chat (/Services)",
  enabledDefault = true,
  readOnly = true,
  stats = stats,
}

local host
local cachedChannelName
local cachedChannelAt

local SERVICES_MIN_COOLDOWN = 300
local GENERAL_MIN_COOLDOWN = 600
local CROSS_CHANNEL_GAP = 60
local MAX_AD_COOLDOWN = 1800
local DEFAULT_AD_COOLDOWN = 900

-- Localized base names for the server /General channel so EU/CN/KR/RU clients
-- resolve /General safely without falling back to unrelated custom channels.
local GENERAL_BASES = {
  general = true,
  algemeen = true,
  allgemein = true,
  ["général"] = true,
  geral = true,
  generale = true,
  ["общий"] = true,
  ["综合"] = true,
  ["綜合"] = true,
  ["공개"] = true,
}

do
  local globalGeneral = _G.GENERAL
  if type(globalGeneral) == "string" and not OS.IsSecret(globalGeneral) and globalGeneral ~= "" then
    GENERAL_BASES[OS.LowerUtf8(globalGeneral)] = true
  end
end

adapter.GENERAL_BASES = GENERAL_BASES
adapter.GENERAL_MIN_COOLDOWN = GENERAL_MIN_COOLDOWN
adapter.CROSS_CHANNEL_GAP = CROSS_CHANNEL_GAP

local function isFn(fn)
  return type(fn) == "function"
end

function adapter:Init(hostRef)
  host = hostRef
end

function adapter.ActiveChannelName()
  local now = OS.Now()
  if cachedChannelName and now >= cachedChannelAt and (now - cachedChannelAt) < 2 then
    return cachedChannelName
  end
  local _, channelName = OS.GetChannelIdBySubstr("services")
  cachedChannelName = (type(channelName) == "string" and channelName ~= "") and channelName or "Services"
  cachedChannelAt = now
  return cachedChannelName
end

function adapter:Stats()
  return {
    rx = stats.rx,
    tx = stats.tx,
    dropped = stats.dropped,
    seen = host and host.GetSightingCount(adapter.id) or 0,
    channel = adapter.ActiveChannelName(),
  }
end

-- ==== Price Extraction & Message Parsing ====

-- Scrub duration phrases ("in 30s", "10s cd", "5 sec") before silver parsing so
-- timer suffixes are not mistaken for silver prices.
local DURATION_PATTERNS = {
  "([^%w])%d+%.?%d*%s*sec[a-z]*([^%a])",
  "([^%w])in%s+%d+%.?%d*%s*s([^%a])",
  "([^%w])within%s+%d+%.?%d*%s*s([^%a])",
  "([^%w])under%s+%d+%.?%d*%s*s([^%a])",
  "([^%w])after%s+%d+%.?%d*%s*s([^%a])",
  "([^%w])every%s+%d+%.?%d*%s*s([^%a])",
  "([^%w])takes%s+%d+%.?%d*%s*s([^%a])",
  "([^%w])%d+%.?%d*%s*s%s+cd([^%a])",
  "([^%w])%d+%.?%d*%s*s%s+cast([^%a])",
  "([^%w])%d+%.?%d*%s*s%s+eta([^%a])",
  "([^%w])%d+%.?%d*%s*s%s+wait([^%a])",
}

local function extractPrice(text)
  local s = OS.Str(text, "")
  if not s:find("%d") then
    return 0
  end
  s = " " .. s .. " "

  if s:find("%d%.?%s*s") then
    for i = 1, #DURATION_PATTERNS do
      s = s:gsub(DURATION_PATTERNS[i], "%1 %2")
    end
  end

  -- Strip grouped thousands commas (1,000g) before converting decimal commas (1,5g).
  if s:find(",", 1, true) then
    local prev
    repeat
      prev = s
      s = s:gsub("(%d),(%d%d%d)(%D)", "%1%2%3")
    until s == prev
    s = s:gsub("(%d),(%d)", "%1.%2")
  end

  local goldStr, silverStr = s:match("[^%w](%d+)%s*g%s*(%d+)%s*s[^%a]")
  if not goldStr then
    goldStr, silverStr = s:match("[^%w](%d+)%s*gold%s*(%d+)%s*s[^%a]")
  end
  if goldStr and silverStr then
    local gold, silver = OS.Num(goldStr, 0), OS.Num(silverStr, 0)
    if gold >= 0 and gold <= 10000 and silver >= 0 and silver <= 9999 then
      local copper = math.floor(gold * 10000 + silver * 100 + 0.5)
      if copper > 0 then
        return copper
      end
    end
  end

  local goldOnly = s:match("[^%w](%d+%.?%d*)%s*g[^%a]")
    or s:match("[^%w](%d+%.?%d*)%s*gold[^%a]")
  if goldOnly then
    local gold = OS.Num(goldOnly, 0)
    if gold > 0 and gold <= 10000 then
      return math.floor(gold * 10000 + 0.5)
    end
  end

  local silverOnly = s:match("[^%w](%d+%.?%d*)%s*s[^%a]")
    or s:match("[^%w](%d+%.?%d*)%s*silver[^%a]")
  if silverOnly then
    local silver = OS.Num(silverOnly, 0)
    if silver > 0 and silver <= 99999 then
      return math.floor(silver * 100 + 0.5)
    end
  end

  return 0
end

adapter.ExtractPrice = extractPrice

local function containsAnyWord(paddedText, words)
  for i = 1, #words do
    if paddedText:find(words[i], 1, true) then
      return true
    end
  end
  return false
end

-- Padded lowercase word lists matched against space-normalized message text.
local SUMMON_WORDS = {
  " summon ",
  " summons ",
  " summoning ",
  " sum ",
  " sums ",
  " summ ",
  " wuber ",
}

local EXCLUDE_WORDS = {
  " tank ",
  " healer ",
  " heal ",
  " dps ",
  " lfg ",
  " boost ",
  " carry ",
  " layer ",
  " have summon ",
  " got summon ",
}

local SELL_WORDS = {
  " wts ",
  " selling ",
  " offering ",
  " clickers ",
}

local INVITE_WORDS = {
  " 123 ",
  " inv ",
}

local BUY_WORDS = {
  " need ",
  " wtb ",
  " lf ",
  " looking ",
  " buying ",
}

local function parseRaw(msg, sender)
  local lowerRaw = OS.Str(msg, ""):lower()
  if lowerRaw:find("[wuber eats]", 1, true)
    or not (lowerRaw:find("sum", 1, true) or lowerRaw:find("wuber", 1, true))
  then
    return
  end

  local cleanMsg = OS.Sanitize(msg, 220)
  if cleanMsg == "" then
    return
  end

  local lowerClean = (cleanMsg == msg) and lowerRaw or cleanMsg:lower()
  local padded = " " .. lowerClean:gsub("[%c%p]", " "):gsub("%s+", " ") .. " "
  if not containsAnyWord(padded, SUMMON_WORDS)
    or containsAnyWord(padded, EXCLUDE_WORDS)
    or padded:find(" lf%d+m ")
  then
    return
  end

  local cleanSender = OS.CleanName(sender)
  if cleanSender == "" then
    return
  end

  local place = OS.Places.Match(cleanMsg)
  if not place then
    return
  end

  local isBuy = containsAnyWord(padded, BUY_WORDS)
  local isSell = containsAnyWord(padded, SELL_WORDS)
  if isBuy and not isSell then
    return "demand", cleanSender, place.name, place.key
  end

  local price = extractPrice(lowerClean)
  if isSell
    or containsAnyWord(padded, INVITE_WORDS)
    or price > 0
    or (not lowerClean:find("?", 1, true)
      and (lowerClean:find("summon to", 1, true) or lowerClean:find("sum to", 1, true)))
  then
    return "driver", cleanSender, place.name, place.key, price, cleanMsg
  end
end

function adapter.ParseLine(msg, sender)
  local kind, cleanSender, dest, destKey, price, note = parseRaw(msg, sender)
  if not kind then
    return nil
  end
  if kind == "driver" then
    return {
      kind = kind,
      sender = cleanSender,
      dest = dest,
      destKey = destKey,
      price = price,
      note = note,
    }
  end
  return {
    kind = kind,
    sender = cleanSender,
    dest = dest,
    destKey = destKey,
  }
end

-- ==== Outbound Chat & Whisper Helpers ====

-- Sole SendChatMessage call site across the entire addon (enforced by fairness_audit.py).
-- Whispers disable legacy fallback when C_ChatInfo.SendChatMessage is present so a
-- rejected modern call never double-sends through the legacy global.
local function sendChatRaw(msg, chatType, targetOrChanId, tryLegacyFallback)
  local modernSend = (type(C_ChatInfo) == "table" and isFn(C_ChatInfo.SendChatMessage))
    and C_ChatInfo.SendChatMessage
    or nil
  if modernSend then
    local ok, ret = pcall(modernSend, msg, chatType, nil, targetOrChanId)
    if ok and not OS.IsSecret(ret) and ret ~= false then
      return true
    end
    if not tryLegacyFallback then
      return false, "send_failed"
    end
  end
  if isFn(_G.SendChatMessage) then
    local ok, ret = pcall(_G.SendChatMessage, msg, chatType, nil, targetOrChanId)
    if ok and not OS.IsSecret(ret) and ret ~= false then
      return true
    end
    return false, "send_failed"
  end
  return false, modernSend and "send_failed" or "send_unavailable"
end

local function sendWhisperInternal(target, msg, maxBytes)
  local cleanTarget = OS.CleanName(target)
  local cleanMsg = OS.Sanitize(msg, maxBytes or 220)
  if cleanTarget == "" or cleanMsg == "" then
    return false, "invalid"
  end
  if cleanTarget:find("-", 1, true) then
    local compact = OS.CompactTarget(cleanTarget)
    if compact ~= "" then
      cleanTarget = compact
    end
  end
  if OS.IsTestMode() then
    OS.Print("[Test Mode] Blocked whisper to " .. cleanTarget .. ": " .. OS.TruncUtf8(cleanMsg, 80))
    return true, "test_mode"
  end
  local ok, err = sendChatRaw(cleanMsg, "WHISPER", cleanTarget, false)
  if ok then
    stats.tx = stats.tx + 1
    return true
  end
  return false, err
end

function adapter.SendWhisperSafe(target, msg)
  if OS.InCombat() or OS.IsRestricted() then
    return false, "combat"
  end
  return sendWhisperInternal(target, msg, 200)
end

function adapter.OpenWhisper(target, dest)
  local cleanTarget = OS.CleanName(target)
  if cleanTarget == "" then
    return false
  end
  local tellTarget = OS.CompactTarget(target) or cleanTarget
  if tellTarget == "" then
    tellTarget = cleanTarget
  end
  local slashTarget = OS.CompactTarget(target, true) or ""
  if slashTarget == "" then
    slashTarget = tellTarget
  end
  local cleanDest = OS.Sanitize(dest, 40)
  local cmd = "/w "
    .. slashTarget
    .. " "
    .. (cleanDest ~= "" and ("Hi, summon to " .. cleanDest .. "?") or "Hi, summon available?")
  if OS.IsTestMode() then
    OS.Print("[Test Mode] Blocked OpenWhisper: " .. cmd)
    return true, cmd
  end
  if isFn(ChatFrame_SendTell) and pcall(ChatFrame_SendTell, tellTarget) then
    return true, cmd
  end
  if isFn(ChatFrame_OpenChat) then
    pcall(ChatFrame_OpenChat, cmd)
  end
  return true, cmd
end

-- ==== Channel Matching & Whisper-Back ====

local function matchesChannelBase(chanName, bases)
  local baseSet = bases or OS.SERVICES_BASES
  if type(baseSet) ~= "table" then
    return false
  end
  -- Strip leading channel slot ("4. ") and zone suffix (" - Orgrimmar") before lookup.
  local cleaned = OS.Str(chanName, ""):gsub("^%d+%.%s*", "")
  cleaned = (cleaned:match("^(.-)%s*%-%s*") or cleaned):match("^%s*(.-)%s*$") or ""
  return baseSet[cleaned] == true or baseSet[OS.LowerUtf8(cleaned)] == true
end

local WHISPER_BACK_WINDOW = 3600
local WHISPER_BACK_HOURLY_CAP = 30
local WHISPER_BACK_GAP = 8
local whisperBackByPlayer = {}
local whisperBackHistory = {}

-- Opt-in auto-whisper to /Services demand posts: 16 pre-send guards (17 total error exits
-- incl. send failure) for safety, eligibility, destination, per-player 1/hr, 30/hr, 8s gap.
function adapter.TryWhisperBack(sender, destKey)
  if OS.IsTestMode() then
    OS.Print("[Test Mode] Blocked auto-whisper back to " .. OS.CleanName(sender) .. ".")
    return false, "test_mode"
  end

  OS.EnsureDB()
  local drv = OS.db.driver or {}
  if OS.IsSecret(drv.whisperBack) or drv.whisperBack ~= true then
    return false, "disabled"
  end
  if OS.IsSecret(drv.warlockEnabled)
    or drv.warlockEnabled == false
    or (isFn(OS.IsQuickRideEligible) and not OS.IsQuickRideEligible())
  then
    return false, "warlock_disabled"
  end
  if not OS.Driver or OS.Driver.state ~= "open" then
    return false, "not_open"
  end
  if OS.Driver.ComputeSeats and OS.Driver.ComputeSeats() <= 0 then
    return false, "full"
  end
  if OS.InCombat() or OS.IsRestricted() then
    return false, "combat"
  end
  if OS.PlayerIsDead and OS.PlayerIsDead() then
    return false, "dead"
  end
  if OS.PlayerInInstance and OS.PlayerInInstance() then
    return false, "instance"
  end
  if isFn(IsInRaid) then
    local ok, inRaid = pcall(IsInRaid)
    if ok and not OS.IsSecret(inRaid) and inRaid then
      return false, "raid"
    end
  end

  local cleanSender, senderKey = OS.CleanName(sender), OS.Key(sender)
  if cleanSender == "" or senderKey == "" or senderKey == OS.Key(OS.PlayerName()) then
    return false, "self"
  end
  if OS.Driver.rosterKeys and OS.Driver.rosterKeys[senderKey] then
    return false, "in_group"
  end

  local normDest, normDestKey = OS.Places.Normalize(OS.Str(drv.dest, ""))
  if normDestKey == "" or destKey ~= normDestKey then
    return false, "dest_mismatch"
  end
  if host and host.HasStructuredDriver(senderKey) then
    return false, "driver"
  end

  local now = OS.Epoch()
  for playerKey, sentAt in pairs(whisperBackByPlayer) do
    if (now - sentAt) >= WHISPER_BACK_WINDOW then
      whisperBackByPlayer[playerKey] = nil
    end
  end
  if whisperBackByPlayer[senderKey] and (now - whisperBackByPlayer[senderKey]) < WHISPER_BACK_WINDOW then
    return false, "player_cd"
  end

  local kept = 0
  for i = 1, #whisperBackHistory do
    local sentAt = whisperBackHistory[i]
    whisperBackHistory[i] = nil
    if (now - sentAt) < WHISPER_BACK_WINDOW then
      kept = kept + 1
      whisperBackHistory[kept] = sentAt
    end
  end
  if kept >= WHISPER_BACK_HOURLY_CAP then
    return false, "hourly_cap"
  end
  if kept > 0 and (now - whisperBackHistory[kept]) < WHISPER_BACK_GAP then
    return false, "gap"
  end

  local defaultTpl = OS.DEFAULTS.driver.whisperBackText
  local vars = {
    dest = normDest,
    price = OS.FormatMoney(
      drv.price,
      (not OS.IsSecret(drv.acceptQuickRides) and drv.acceptQuickRides == true) and "Free" or nil
    ),
    kw = OS.CleanTpl(drv.whisperKeyword, 20, "summon"),
    driver = OS.PlayerName(),
  }
  local msg = OS.FormatTemplate(OS.CleanTpl(drv.whisperBackText, 180, defaultTpl), vars, 200)
  if msg == "" then
    msg = OS.FormatTemplate(defaultTpl, vars, 200)
  end

  local sentOk, sentErr = sendWhisperInternal(cleanSender, msg)
  if not sentOk then
    return false, sentErr
  end

  whisperBackByPlayer[senderKey] = now
  whisperBackHistory[#whisperBackHistory + 1] = now
  return true, msg
end

function adapter.ResetWhisperBackLimits()
  whisperBackByPlayer = {}
  whisperBackHistory = {}
end

-- ==== Inbound Chat Event Handler ====

-- Reusable scratch table; AdapterHost.ReportDriver copies fields synchronously.
local reusableSighting = { state = "open", queue = 0, readOnly = true }

function adapter.HandleChatEvent(event, msg, sender, _, chanName, _, _, _, _, chanBaseName)
  if OS.IsTestMode() or not host or not host.IsEnabled(adapter.id) then
    return
  end

  event = OS.Str(event, "")
  if event == "CHAT_MSG_WHISPER" then
    return
  end
  if OS.IsSecret(msg) or OS.IsSecret(sender) then
    stats.dropped = stats.dropped + 1
    return
  end

  local kind, cleanSender, dest, destKey, price, note = parseRaw(msg, sender)
  if not kind then
    return
  end

  local isDemand = (kind == "demand")
  if OS.Block and OS.Block.IsBlocked(sender, isDemand and "rider" or "driver") then
    return
  end

  stats.rx = stats.rx + 1
  OS.EnsureDB()
  local dbStats = OS.db.stats
  dbStats.chatAdsSeen = math.max(0, math.floor(OS.Num(dbStats.chatAdsSeen, 0))) + 1

  if event == "CHAT_MSG_CHANNEL" then
    local baseName = (not OS.IsSecret(chanBaseName) and OS.Str(chanBaseName, "") ~= "")
      and chanBaseName
      or chanName
    if not OS.IsSecret(baseName) and matchesChannelBase(baseName) then
      if OS.NoteChanAct and not OS.IsSelf(sender) then
        OS.NoteChanAct(adapter.id, adapter.ActiveChannelName(), isDemand and "r" or "d", OS.Key(sender))
      end
      if isDemand then
        adapter.TryWhisperBack(sender, destKey)
      end
    end
  end

  if kind == "driver" then
    reusableSighting.name = cleanSender
    reusableSighting.rawName = OS.FullName(sender)
    reusableSighting.dest = dest
    reusableSighting.price = price
    reusableSighting.faction = OS.PlayerFaction()
    reusableSighting.note = note
    host.ReportDriver(adapter.id, reusableSighting)
  end
end

-- ==== Ad Formatting, Cooldowns & Posting ====

-- Clamps corrupt far-future timestamps on the primary channel key while keeping
-- cross-channel checks read-only so one channel never mutates the other's timer.
local function computeRemainingCooldown(dbStats, tsKey, cooldownSecs, now, readOnly)
  local lastAt = math.floor(OS.Num(dbStats[tsKey], 0))
  if lastAt <= 0 then
    return 0
  end
  if lastAt > now then
    if not readOnly and lastAt > now + cooldownSecs then
      dbStats[tsKey] = now
    end
    return cooldownSecs
  end
  local elapsed = now - lastAt
  return elapsed < cooldownSecs and (cooldownSecs - elapsed) or 0
end

local function buildAdText(customTpl, maxOutBytes)
  local drv = OS.db.driver or {}
  local defaultAdTpl = OS.DEFAULTS.driver.adText
  local tpl = customTpl ~= nil
    and OS.CleanTpl(customTpl, maxOutBytes or 200)
    or OS.CleanTpl(drv.adText, 180, defaultAdTpl)
  if tpl == "" then
    return ""
  end

  local shift = (OS.Driver and isFn(OS.Driver.GetShift)) and OS.Driver.GetShift() or {}
  local isMageOnly = not OS.IsSecret(shift.warlockOpen) and shift.warlockOpen == false
  local rawPrice
  if isMageOnly then
    rawPrice = shift.magePrice
    if rawPrice == nil then
      rawPrice = drv.mageScrollPrice
    end
  else
    rawPrice = shift.price
    if rawPrice == nil then
      rawPrice = drv.price
    end
  end
  rawPrice = math.max(0, math.floor(OS.Num(rawPrice, 0)))

  local vars = {
    dest = OS.CleanTpl(shift.dest, 40, OS.CleanTpl(drv.dest, 40, "Orgrimmar")),
    price = (rawPrice == 0 and (isMageOnly or (not OS.IsSecret(drv.acceptQuickRides) and drv.acceptQuickRides == true)))
      and "Free"
      or rawPrice,
    driver = OS.PlayerName(),
    kw = OS.CleanTpl(drv.whisperKeyword, 20, "summon"),
  }

  local formatted = OS.FormatTemplate(tpl, vars, maxOutBytes)
  if formatted == "" and customTpl == nil then
    formatted = OS.FormatTemplate(defaultAdTpl, vars, maxOutBytes)
  end
  return formatted
end

function adapter.GetAdChannel()
  return (OS.db and OS.db.driver and OS.Str(OS.db.driver.adChannel, ""):lower() == "general")
    and "general"
    or "services"
end

local function computeChannelCooldown(minFloor, ownKey, otherKey)
  OS.EnsureDB()
  local dbStats, now = OS.db.stats, OS.Epoch()
  local configured = math.max(
    minFloor,
    math.min(MAX_AD_COOLDOWN, math.floor(OS.Num(OS.db.driver and OS.db.driver.adCooldown, DEFAULT_AD_COOLDOWN)))
  )
  return math.max(
    computeRemainingCooldown(dbStats, ownKey, configured, now),
    computeRemainingCooldown(dbStats, otherKey, CROSS_CHANNEL_GAP, now, true)
  )
end

function adapter.ServicesCooldownRemaining()
  return computeChannelCooldown(SERVICES_MIN_COOLDOWN, "lastServicesPostAt", "lastGeneralPostAt")
end

function adapter.GeneralCooldownRemaining()
  return computeChannelCooldown(GENERAL_MIN_COOLDOWN, "lastGeneralPostAt", "lastServicesPostAt")
end

function adapter.AdCooldownRemaining()
  if adapter.GetAdChannel() == "general" then
    return adapter.GeneralCooldownRemaining()
  end
  return adapter.ServicesCooldownRemaining()
end

local function resolveChannelById(chanRef)
  if isFn(GetChannelName) then
    local ok, id, name = pcall(GetChannelName, chanRef)
    if ok and not OS.IsSecret(id) and not OS.IsSecret(name) then
      id = OS.Num(id, 0)
      if id > 0 then
        return id, OS.Str(name, "")
      end
    end
  end
  return 0, ""
end

local function sendChannelAd(text, chanId, countKey, tsKey)
  if sendChatRaw(text, "CHANNEL", chanId, true) then
    stats.tx = stats.tx + 1
    local dbStats = OS.db.stats
    dbStats[countKey] = math.max(0, math.floor(OS.Num(dbStats[countKey], 0))) + 1
    dbStats[tsKey] = OS.Epoch()
    return true, chanId
  end
  if isFn(ChatFrame_OpenChat)
    and pcall(ChatFrame_OpenChat, OS.TruncUtf8("/" .. tostring(chanId) .. " " .. text, 255))
  then
    return true, chanId, "chatbox"
  end
  return false, "send_unavailable"
end

local function isChannelDisabled(chanName)
  return isFn(OS.IsChannelDisabled) and OS.IsChannelDisabled(chanName)
end

function adapter.PostServicesAd(customTpl, explicitChanId)
  if OS.IsTestMode() then
    OS.Print("[Test Mode] Blocked /Services ad post (no chat traffic sent).")
    return false, "test_mode"
  end
  OS.EnsureDB()
  local restricted, reason = OS.IsRestricted()
  if restricted then
    return false, reason or "restricted"
  end
  local text = buildAdText(customTpl, 200)
  if text == "" then
    return false, "empty"
  end
  local chanId, chanName
  if explicitChanId ~= nil then
    chanId, chanName = resolveChannelById(explicitChanId)
  else
    chanId, chanName = OS.GetChannelIdBySubstr("services")
  end
  if chanId <= 0 or not matchesChannelBase(chanName) or isChannelDisabled(chanName) then
    return false, "services_only"
  end
  local remaining = adapter.ServicesCooldownRemaining()
  if remaining > 0 then
    return false, "cooldown", remaining
  end
  return sendChannelAd(text, chanId, "servicesPosts", "lastServicesPostAt")
end

function adapter.PostGeneralAd(customTpl, explicitChanId)
  if OS.IsTestMode() then
    OS.Print("[Test Mode] Blocked /General ad post (no chat traffic sent).")
    return false, "test_mode"
  end
  OS.EnsureDB()
  if OS.InCombat() or OS.IsRestricted() then
    return false, "combat"
  end
  local remaining = adapter.GeneralCooldownRemaining()
  if remaining > 0 then
    return false, "cooldown", remaining
  end
  local chanId, chanName
  if explicitChanId ~= nil then
    chanId, chanName = resolveChannelById(explicitChanId)
  else
    chanId, chanName = OS.GetChannelIdBySubstr("general")
    if chanId <= 0 then
      for baseName in pairs(GENERAL_BASES) do
        if baseName ~= "general" then
          local foundId, foundName = OS.GetChannelIdBySubstr(baseName)
          if foundId > 0 then
            chanId, chanName = foundId, foundName
            break
          end
        end
      end
    end
    if chanId <= 0 and isFn(GetChannelName) then
      for slot = 1, 20 do
        local foundId, foundName = resolveChannelById(slot)
        if foundId > 0 and matchesChannelBase(foundName, GENERAL_BASES) and not isChannelDisabled(foundName) then
          chanId, chanName = foundId, foundName
          break
        end
      end
    end
  end
  if chanId <= 0 or not matchesChannelBase(chanName, GENERAL_BASES) or isChannelDisabled(chanName) then
    return false, "general_only"
  end
  local text = buildAdText(customTpl, 255)
  if text == "" then
    return false, "empty"
  end
  return sendChannelAd(text, chanId, "generalPosts", "lastGeneralPostAt")
end

function adapter.PostAd(customTpl, explicitChanId)
  if adapter.GetAdChannel() == "general" then
    return adapter.PostGeneralAd(customTpl, explicitChanId)
  end
  return adapter.PostServicesAd(customTpl, explicitChanId)
end

-- ==== Event Registration & Adapter Registration ====

local function invalidateChannelCache()
  cachedChannelName = nil
end

do
  local registerEvent = OS.RegisterEvent
  registerEvent("CHAT_MSG_CHANNEL", adapter.HandleChatEvent)
  registerEvent("CHAT_MSG_SAY", adapter.HandleChatEvent)
  registerEvent("CHAT_MSG_YELL", adapter.HandleChatEvent)
  registerEvent("CHANNEL_UI_UPDATE", invalidateChannelCache)
  registerEvent("CHAT_MSG_CHANNEL_NOTICE", invalidateChannelCache)
end

OS.AdapterHost.Register(adapter)
