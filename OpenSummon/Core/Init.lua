-- OpenSummons Core/Init.lua
-- Addon bootstrap, secret-value guards, name/realm normalization, rulesets,
-- channel management, outbox throttling, SavedVariables lifecycle, audio,
-- driver stats, and safe trade guard.

local addonName, OS = ...
if type(OS) ~= "table" then
  OS = {}
end
_G.OpenSummon = OS

local type, pcall, pairs, tostring, tonumber, next = type, pcall, pairs, tostring, tonumber, next
local floor, max, min = math.floor, math.max, math.min
local sbyte, schar = string.byte, string.char

local function isFunc(v) return type(v) == "function" end
local function isTable(v) return type(v) == "table" end
local function isString(v) return type(v) == "string" end
local function isNum(v) return type(v) == "number" end
local function trim(s) return s:match("^%s*(.-)%s*$") or "" end

-- ==== Core Constants ====

OS.VERSION = "0.5.2"
OS.NAME = addonName or "OpenSummon"
OS.DISPLAY_NAME = "OpenSummons"
OS.PROTO = 1
OS.SOUL_SHARD_ID = 6265
OS.LIMINAL_SCROLL_ID = 213548
OS.LIMINAL_SCROLL_SPELL = 434752

-- ==== Secret-Value Guards & Safe Coercion ====

-- Look up issecretvalue dynamically on each call so tests and client builds
-- that inject or swap the predicate at runtime are always respected.
local function isSecret(v)
  if v == nil then return false end
  local fn = issecretvalue
  return type(fn) == "function" and not not fn(v)
end

local function notSecret(v)
  return not isSecret(v)
end

OS.IsSecret = isSecret

function OS.Plain(v, fallback)
  if isSecret(v) then return fallback end
  return v
end

local function toStr(v, fallback)
  if isSecret(v) then return fallback or "" end
  local tv = type(v)
  if tv == "string" then return v end
  if tv == "number" or tv == "boolean" then return tostring(v) end
  return fallback or ""
end

OS.Str = toStr

local optNum, num
do
  local HUGE = math.huge

  optNum = function(v)
    if v == nil or isSecret(v) then return nil end
    local n = type(v) == "number" and v or tonumber(v)
    if n == nil or n ~= n or n == HUGE or n == -HUGE then return nil end
    return n
  end

  num = function(v, fallback)
    local n = optNum(v)
    if n == nil then return fallback or 0 end
    return n
  end

  OS.OptNum, OS.Num = optNum, num
end

-- ==== UTF-8 Truncation & Input Sanitization ====

-- Truncates without splitting multi-byte UTF-8 sequences (backs up past
-- any trailing continuation bytes 0x80..0xBF and their lead byte).
function OS.TruncUtf8(v, maxBytes)
  local s, limit = toStr(v, ""), floor(num(maxBytes, 0))
  if limit <= 0 then return "" end
  if #s <= limit then return s end
  local cut, nextByte = limit, sbyte(s, limit + 1)
  if nextByte and nextByte >= 128 and nextByte <= 191 then
    while cut > 0 do
      local ch = sbyte(s, cut)
      cut = cut - 1
      if not ch or ch < 128 or ch > 191 then break end
    end
  end
  return cut <= 0 and "" or s:sub(1, cut)
end

function OS.Sanitize(v, maxBytes)
  local s = toStr(v, "")
  if s == "" then return "" end
  if sbyte(s, 1) == 32 or sbyte(s, #s) == 32 or s:find("  ", 1, true) or s:find("[%c~|]") then
    s = trim(s:gsub("[%c~|]", " "):gsub("%s+", " "))
  end
  if maxBytes and #s > maxBytes then
    s = trim(OS.TruncUtf8(s, maxBytes))
  end
  return s
end

-- ==== Shared Internal Helpers ====

local function resolveMethod(obj, key)
  local fn
  if key then
    fn = isTable(obj) and notSecret(obj) and obj[key]
  else
    fn = obj
  end
  return notSecret(fn) and isFunc(fn) and fn
end

local function isAddonLoaded(name)
  local fn = resolveMethod(C_AddOns, "IsAddOnLoaded") or resolveMethod(IsAddOnLoaded)
  if not fn then return false end
  local ok, loaded = pcall(fn, name)
  return ok and notSecret(loaded) and (loaded == true or loaded == 1)
end

local getItemCount
do
  local function readCount(fn, itemId)
    if isFunc(fn) then
      local ok, cnt = pcall(fn, itemId)
      if ok and notSecret(cnt) then
        cnt = optNum(cnt)
        if cnt ~= nil then return max(0, floor(cnt)) end
      end
    end
  end

  getItemCount = function(itemId)
    return readCount(GetItemCount, itemId)
      or (isTable(C_Item) and notSecret(C_Item) and readCount(C_Item.GetItemCount, itemId))
      or 0
  end
end

-- Prunes expired timestamped entries (and evicts the oldest entry when at
-- maxEntries), optionally counting entries within winSec and tracking latest.
local function pruneTimedMap(map, now, maxAge, winSec, maxEntries, inclusiveExpire)
  local kept, inWin, latestAt = 0, 0, 0
  local oldestKey, oldestAt
  for key, val in pairs(map) do
    local ts = isTable(val) and val.l or val
    if now < ts or (inclusiveExpire and (now - ts) >= maxAge or (now - ts) > maxAge) then
      map[key] = nil
    else
      kept = kept + 1
      if not oldestAt or ts < oldestAt then
        oldestAt, oldestKey = ts, key
      end
      if winSec and (now - ts) <= winSec then
        inWin = inWin + 1
        if ts > latestAt then
          latestAt = ts
        end
      end
    end
  end
  if maxEntries and kept >= maxEntries and oldestKey then
    map[oldestKey], kept = nil, kept - 1
  end
  return kept, inWin, latestAt
end

local function cleanTpl(v, maxBytes, fallback)
  local s = (notSecret(v) and isString(v)) and OS.Sanitize(v, maxBytes) or ""
  return s ~= "" and s or fallback or ""
end

OS.CleanTpl = cleanTpl

local lowerUtf8
do
  -- Case-folds 2-byte UTF-8 Latin-1 Supplement (0xC3) and Cyrillic (0xD0).
  local function foldUtf8Pair(lead, trail)
    local b1, b2 = sbyte(lead), sbyte(trail)
    if b1 == 195 then
      if b2 >= 128 and b2 <= 158 and b2 ~= 151 then
        return "\195" .. schar(b2 + 32)
      end
    elseif b2 == 129 then
      return "\209\145"
    elseif b2 >= 144 and b2 <= 159 then
      return "\208" .. schar(b2 + 32)
    elseif b2 >= 160 and b2 <= 175 then
      return "\209" .. schar(b2 - 32)
    end
  end

  lowerUtf8 = function(s)
    local lo = s:lower()
    if not lo:find("[\195\208]") then return lo end
    return (lo:gsub("([\195\208])([\128-\191])", foldUtf8Pair))
  end

  OS.LowerUtf8 = lowerUtf8
end

-- ==== Character Names, Keys & Realms ====

do
  local REALM_STRIP_PAT = "[%s'%-]+"
  local CAMWOW_PAT = "^camwow"
  local UNKNOWN_NAME = "Unknown"

  local function cleanNameRaw(s)
    if s == "" or not s:find("[%c~|%s]") then return s end
    return trim(s:gsub("[%c~|]", " "):gsub("%s+", " "))
  end

  function OS.FullName(v)
    return cleanNameRaw(toStr(v, ""))
  end

  local function readRealmApi(fn)
    if not isFunc(fn) then return "" end
    local ok, val = pcall(fn)
    return (ok and notSecret(val) and isString(val) and val ~= "") and val or ""
  end

  local function splitNameRealm(s)
    local dash = s:find("-", 1, true)
    if not dash then return nil end
    return trim(s:sub(1, dash - 1)), trim(s:sub(dash + 1))
  end

  local cachedRawRealm, cachedNormRealm

  -- Returns normalized self realm, or nil on realmless/synthetic realms
  -- where WoW Forever omits a meaningful realm suffix.
  local function normSelfRealm()
    local realm = OS.PlayerRealm()
    if realm == "" or realm == UNKNOWN_NAME or realm:lower():find(CAMWOW_PAT) then
      return nil
    end
    if realm ~= cachedRawRealm then
      cachedRawRealm = realm
      cachedNormRealm = lowerUtf8(realm):gsub(REALM_STRIP_PAT, "")
    end
    return cachedNormRealm ~= "" and cachedNormRealm or nil
  end

  local function stripRealmNoise(name)
    if not name:find("-", 1, true) then return name, false end
    local out, stripped = name, false
    local candidate = trim(out:gsub("%-[Cc][Aa][Mm][Ww][Oo][Ww][%w%s_%-]*$", ""))
    if candidate ~= "" and candidate ~= out then
      out, stripped = candidate, true
    end
    candidate = trim(out:gsub("%s*%-+$", ""))
    if candidate ~= "" and candidate ~= out then
      out, stripped = candidate, true
    end
    candidate = trim(out:gsub("%s*%-[Uu][Nn][Kk][Nn][Oo][Ww][Nn]$", ""))
    if candidate ~= "" and candidate ~= out then
      out, stripped = candidate, true
    end
    local twoWord = out:match("^(%S+ [^%s%-]+)%-.+$")
    if twoWord then return twoWord, true end
    local base, suffix = out:match("^(.-)%-([^%-]+)$")
    if base and suffix then
      base, suffix = trim(base), trim(suffix)
      if base ~= "" and suffix:find("%d") then
        local lo = suffix:lower()
        if lo:find("realm%d") or lo:find("^eu%d") or lo:find("^us%d") then
          return base, true
        end
      end
    end
    local selfRealm = normSelfRealm()
    if selfRealm then
      local pos = 1
      while true do
        local dash = out:find("-", pos, true)
        if not dash then break end
        local left, right = trim(out:sub(1, dash - 1)), trim(out:sub(dash + 1))
        if left ~= "" and right ~= "" and lowerUtf8(right):gsub(REALM_STRIP_PAT, "") == selfRealm then
          return left, true
        end
        pos = dash + 1
      end
    else
      local hyphenated = out:match("^([^%s%-]+%-[^%s%-]+)%-.+$")
      if hyphenated then return hyphenated, true end
    end
    return out, stripped
  end

  function OS.AltRealmlessKey(name)
    if not isString(name) or name == "" then return nil end
    if name:find(" ", 1, true) then
      return (name:gsub("%s+", "-"))
    end
    if name:find("-", 1, true) and normSelfRealm() == nil then
      return (name:gsub("%-", " "))
    end
    return nil
  end

  function OS.CleanName(v)
    local full = OS.FullName(v)
    if full == "" then return "" end
    return (stripRealmNoise(full))
  end

  function OS.Key(v)
    local s = toStr(v, "")
    if s == "" then return "" end
    if not s:find("[%c~|%s%-\195\208]") then return s:lower() end
    s = cleanNameRaw(s)
    if s == "" then return "" end
    local key = lowerUtf8((stripRealmNoise(s)))
    if normSelfRealm() then
      local base, realm = splitNameRealm(key)
      if base then
        realm = realm:gsub(REALM_STRIP_PAT, "")
        if base ~= "" and realm ~= "" then return base .. "-" .. realm end
        if base ~= "" then return base end
      end
    end
    return key
  end

  function OS.IsSelf(name)
    local selfKey = OS.Key(OS.PlayerName())
    if selfKey == "" then return false end
    local otherKey = OS.Key(name)
    if otherKey == "" then return false end
    if otherKey == selfKey then return true end
    if not isString(name) or not name:find("-", 1, true) then return false end
    if selfKey:find(" ", 1, true) then
      local dashed = selfKey:gsub("%s+", "-")
      if otherKey == dashed then return true end
      local cleaned = lowerUtf8(OS.CleanName(name))
      return cleaned == dashed
        or cleaned:sub(1, #selfKey + 1) == (selfKey .. "-")
        or cleaned:sub(1, #dashed + 1) == (dashed .. "-")
    end
    return false
  end

  function OS.CompactTarget(v, hyphenateSpaces)
    local name = OS.CleanName(v)
    if name == "" then return "" end
    if normSelfRealm() then
      local base, realm = splitNameRealm(name)
      if base then
        realm = realm:gsub(REALM_STRIP_PAT, "")
        if base ~= "" and realm ~= "" then
          return (hyphenateSpaces and (base:gsub("%s+", "-")) or base) .. "-" .. realm
        end
        name = base ~= "" and base or name
      end
    end
    return hyphenateSpaces and (name:gsub("%s+", "-")) or name
  end

  function OS.UnitFullNameKey(unit)
    if not isFunc(UnitName) then return nil, nil end
    local ok, name, realm = pcall(UnitName, unit)
    if not ok or isSecret(name) or not isString(name) or name == "" then
      return nil, nil
    end
    local full = name
    if notSecret(realm) and isString(realm) and realm ~= "" then
      local realmless = normSelfRealm() == nil
      if not (realmless and realm:lower():find(CAMWOW_PAT)) then
        full = name .. (realmless and " " or "-") .. realm
      end
    elseif isSecret(realm) then
      return nil, nil
    end
    local key = OS.Key(full)
    return key ~= "" and key or nil, full
  end

  function OS.PlayerName()
    if isFunc(UnitName) then
      local ok, name, realm = pcall(UnitName, "player")
      if ok and notSecret(name) and isString(name) and name ~= "" then
        local full = name
        if notSecret(realm) and isString(realm) and realm ~= "" and normSelfRealm() == nil then
          full = name .. " " .. realm
        end
        local cleaned = OS.CleanName(full)
        if cleaned ~= "" then return cleaned end
      end
    end
    return UNKNOWN_NAME
  end

  local cachedRealmRaw, cachedRealmClean = nil, ""

  function OS.PlayerRealm()
    local raw = readRealmApi(GetNormalizedRealmName)
    if raw == "" then raw = readRealmApi(GetRealmName) end
    if raw == "" then return "" end
    if raw ~= cachedRealmRaw then
      cachedRealmRaw = raw
      cachedRealmClean = OS.Sanitize(raw)
    end
    return cachedRealmClean
  end
end

-- ==== Splitting, IDs, Time, Money & Templates ====

function OS.Split(str, sep)
  local out, s = {}, toStr(str, "")
  if s == "" then return out end
  local delim, pos, count = sep or "~", 1, 1
  while true do
    local idx = s:find(delim, pos, true)
    if not idx then
      out[count] = s:sub(pos)
      break
    end
    out[count] = s:sub(pos, idx - 1)
    pos = idx + #delim
    count = count + 1
  end
  return out
end

do
  local idCounter, idBytes = 0, {}

  function OS.NewId()
    idCounter = idCounter + 1
    local seed = floor((OS.Now() * 1000) % 2147483647) + idCounter * 7919
    for idx = 1, 6 do
      seed = (seed * 1103515245 + 12345) % 2147483647
      local letter = seed % 52
      idBytes[idx] = letter < 26 and (65 + letter) or (71 + letter)
    end
    return schar(idBytes[1], idBytes[2], idBytes[3], idBytes[4], idBytes[5], idBytes[6])
  end
end

function OS.Now()
  if isFunc(GetTime) then
    local ok, now = pcall(GetTime)
    if ok and notSecret(now) and isNum(now) then return now end
  end
  return isFunc(time) and time() or 0
end

function OS.Epoch()
  if isFunc(time) then
    local ok, ep = pcall(time)
    if ok and notSecret(ep) and isNum(ep) then return ep end
  end
  return floor(OS.Now())
end

function OS.CurrentHour()
  return floor(OS.Epoch() / 3600)
end

function OS.FormatMoney(copper, zeroLabel)
  local amt = floor(num(copper, 0))
  if amt <= 0 then return zeroLabel or "Ask" end
  local g = floor(amt / 10000)
  local s = floor((amt % 10000) / 100)
  local c = amt % 100
  if g > 0 then
    return s > 0 and (g .. "g " .. s .. "s") or (g .. "g")
  end
  if s > 0 then
    return c > 0 and (s .. "s " .. c .. "c") or (s .. "s")
  end
  return c .. "c"
end

function OS.ParseMoney(str)
  local s = trim(toStr(str, ""):lower())
  if s == "" or s == "ask" or s == "free" or s == "0" or s:sub(1, 1) == "-" then
    return 0
  end
  local prev
  repeat
    prev = s
    s = s:gsub("(%d),(%d%d%d)(%D)", "%1%2%3"):gsub("(%d),(%d%d%d)$", "%1%2")
  until s == prev
  s = s:gsub(",", ".")

  local total, matched = 0, false
  local function addUnit(pattern, mult)
    local raw = s:match(pattern)
    if not raw then return end
    local val = optNum(raw)
    if val and val > 0 then
      total = total + min(999999999, floor(val * mult + (mult > 1 and 0.5 or 0)))
    end
    matched = true
  end

  addUnit("(%d+%.?%d*)%s*g", 10000)
  addUnit("(%d+%.?%d*)%s*s", 100)
  addUnit("(%d+)%s*c", 1)
  if not matched and s:find("^%d+%.?%d*$") then
    local val = optNum(s)
    if val and val > 0 then
      total = min(999999999, floor(val * 10000 + 0.5))
    end
  end
  return max(0, min(999999999, total))
end

do
  local TPL_TOKENS = {
    rider = true,
    driver = true,
    dest = true,
    price = true,
    kw = true,
    paid = true,
    tip = true,
  }
  local EMPTY_CTX = {}
  local activeCtx

  local function replaceToken(token)
    if not TPL_TOKENS[token] then return "{" .. token .. "}" end
    local val = activeCtx[token]
    if val == nil then return "" end
    if isNum(val) then
      if token == "price" then return OS.FormatMoney(val) end
      if token == "paid" or token == "tip" then return OS.FormatMoney(val, "0c") end
    end
    return trim(toStr(val, ""):gsub("[%c|]", " "):gsub("%s+", " "))
  end

  function OS.FormatTemplate(tpl, ctx, maxBytes)
    activeCtx = (isTable(ctx) and notSecret(ctx)) and ctx or EMPTY_CTX
    local out = trim(toStr(tpl, ""):gsub("{(%a+)}", replaceToken):gsub("[%c|]", " "):gsub("%s+", " "))
    activeCtx = nil
    return (maxBytes and maxBytes > 0) and OS.TruncUtf8(out, maxBytes) or out
  end
end

-- ==== IIFE 1: Player State, Lockdown & Server Rulesets ====

;(function()
  local RESTRICTION_DEFAULTS = {
    { "Combat", 0, "combat" },
    { "Encounter", 1, "encounter" },
    { "ChallengeMode", 2, "challenge" },
    { "PvPMatch", 3, "pvp" },
    { "Map", 4, "map" },
  }
  local RESTRICTION_REASONS = {
    [0] = "combat",
    "encounter",
    "challenge",
    "pvp",
    "map",
  }

  local function callBool(fn, arg)
    if not isFunc(fn) then return false end
    local ok, val
    if arg ~= nil then
      ok, val = pcall(fn, arg)
    else
      ok, val = pcall(fn)
    end
    return not not (ok and notSecret(val) and val)
  end

  function OS.InCombat()
    return callBool(InCombatLockdown) or callBool(UnitAffectingCombat, "player")
  end

  function OS.PlayerClassAndLevel()
    local cls, lvl = "", 0
    if isFunc(UnitClass) then
      local ok, _, token = pcall(UnitClass, "player")
      if ok and notSecret(token) and isString(token) then
        cls = token:upper()
      end
    end
    if isFunc(UnitLevel) then
      local ok, val = pcall(UnitLevel, "player")
      if ok and notSecret(val) and isNum(val) and val == val then
        lvl = max(0, floor(val))
      end
    end
    return cls, lvl
  end

  function OS.IsQuickRideEligible()
    local cls, lvl = OS.PlayerClassAndLevel()
    return cls == "WARLOCK" and lvl >= 20
  end

  local cachedRestrictEnum, cachedRestrictList

  local function getRestrictionList(enumTbl)
    if cachedRestrictList ~= nil and cachedRestrictEnum == enumTbl then
      return cachedRestrictList
    end
    local list, seen = {}, {}
    for idx = 1, #RESTRICTION_DEFAULTS do
      local spec = RESTRICTION_DEFAULTS[idx]
      local code = optNum(enumTbl and enumTbl[spec[1]] or nil) or spec[2]
      seen[code] = true
      list[#list + 1] = { code = code, reason = spec[3] }
    end
    if enumTbl then
      for name, rawCode in pairs(enumTbl) do
        local code = optNum(rawCode)
        if code ~= nil and not seen[code] then
          seen[code] = true
          list[#list + 1] = { code = code, reason = RESTRICTION_REASONS[code] or tostring(name):lower() }
        end
      end
    end
    cachedRestrictEnum, cachedRestrictList = enumTbl, list
    return list
  end

  function OS.IsRestricted()
    if OS.InCombat() then return true, "combat" end
    if isTable(C_ChatInfo) and callBool(C_ChatInfo.InChatMessagingLockdown) then
      return true, "lockdown"
    end
    if isTable(C_RestrictedActions) and isFunc(C_RestrictedActions.IsAddOnRestrictionActive) then
      local enumTbl = (isTable(Enum) and notSecret(Enum)
        and isTable(Enum.AddOnRestrictionType) and notSecret(Enum.AddOnRestrictionType))
        and Enum.AddOnRestrictionType or nil
      local checks = getRestrictionList(enumTbl)
      for idx = 1, #checks do
        local ok, active = pcall(C_RestrictedActions.IsAddOnRestrictionActive, checks[idx].code)
        if ok and notSecret(active) and active then
          return true, checks[idx].reason
        end
      end
    end
    return false, nil
  end

  function OS.PlayerFaction()
    if isFunc(UnitFactionGroup) then
      local ok, fac = pcall(UnitFactionGroup, "player")
      if ok and notSecret(fac) then
        if fac == "Horde" or fac == "H" then
          return "H"
        elseif fac == "Alliance" or fac == "A" then
          return "A"
        end
      end
    end
    return ""
  end

  function OS.ServerId()
    if isFunc(UnitGUID) then
      local ok, guid = pcall(UnitGUID, "player")
      if ok and notSecret(guid) then
        local plain = OS.Plain(guid, nil)
        if isString(plain) then
          local sid = tonumber(plain:match("^Player%-(%d+)%-") or "")
          if sid and sid > 0 and sid < 10000000 then return sid end
        end
      end
    end
    return nil
  end

  function OS.PlayerIsDead() return callBool(UnitIsDeadOrGhost, "player") end

  function OS.PlayerInInstance()
    if isFunc(IsInInstance) then
      local ok, inInst, instType = pcall(IsInInstance)
      if ok and notSecret(inInst) and inInst then
        return true, toStr(instType, "instance")
      end
    end
    return false, nil
  end

  function OS.PlayerOnTaxi() return callBool(UnitOnTaxi, "player") end
  function OS.PlayerIsAFK() return callBool(UnitIsAFK, "player") end
  function OS.PlayerIsResting() return callBool(IsResting) end
  function OS.ShardCount() return getItemCount(OS.SOUL_SHARD_ID) end

  local RULESET_TO_CODE = {
    ["EU-PVE"] = "A",
    ["EU-PVP"] = "B",
    ["EU-RP"] = "C",
    ["EU-RP-PVP"] = "D",
    ["EU-RPPVP"] = "D",
    ["EU-HC"] = "E",
    ["US-PVE"] = "F",
    ["US-PVP"] = "G",
    ["US-RP"] = "H",
    ["US-RP-PVP"] = "I",
    ["US-RPPVP"] = "I",
    ["US-HC"] = "J",
  }
  local CODE_TO_RULESET = {
    A = "EU-PvE",
    B = "EU-PvP",
    C = "EU-RP",
    D = "EU-RP-PvP",
    E = "EU-HC",
    F = "US-PvE",
    G = "US-PvP",
    H = "US-RP",
    I = "US-RP-PvP",
    J = "US-HC",
  }

  local SERVER_RULESETS = {}
  for code, ids in pairs({
    A = { 6841, 6855, 6937, 6939, 6941, 6945, 6947, 6949 },
    B = { 6842, 6856, 6938, 6940, 6942, 6946, 6948, 6950 },
    D = { 6943, 6951 },
    F = { 6794, 6796, 6797, 6921, 6923, 6925, 6929, 6931, 6933 },
    G = { 6798, 6800, 6801, 6922, 6924, 6926, 6930, 6932, 6934 },
    H = { 6928, 7055 },
    I = { 6927, 6935 },
  }) do
    for idx = 1, #ids do
      SERVER_RULESETS[ids[idx]] = code
    end
  end

  local RULESET_KIND_MAP = {
    rppvp = "RP-PVP",
    hardcore = "HC",
    hc = "HC",
    pvp = "PVP",
    pve = "PVE",
    normal = "PVE",
    rp = "RP",
  }
  local RULESET_SUFFIX_ORDER = { "rppvp", "hardcore", "normal", "pve", "pvp", "rp", "hc" }

  function OS.ParseRuleset(raw)
    local cleaned = trim(toStr(raw, ""))
    if cleaned == "" then return "" end
    local up = cleaned:upper()
    if CODE_TO_RULESET[up] then return CODE_TO_RULESET[up] end
    local directCode = RULESET_TO_CODE[up]
    if directCode then return CODE_TO_RULESET[directCode] end

    local lo = cleaned:lower():gsub("roleplay", "rp"):gsub("rp[%s%-]+pvp", "rppvp")
    local region, kind
    for tok in lo:gmatch("[%w%-]+") do
      local part = tok:gsub("^%-+", ""):gsub("%-+$", "")
      if not region then
        region = part:match("^(eu)%d*$") or part:match("^(us)%d*$")
      end
      if RULESET_KIND_MAP[part] then
        kind = RULESET_KIND_MAP[part]
      end
    end
    if not (region and kind) and not lo:find("%s") then
      region = region or (lo:find("eu%d") and "eu" or (lo:find("us%d") and "us" or nil))
      for idx = 1, 7 do
        local suf = RULESET_SUFFIX_ORDER[idx]
        if lo:sub(-#suf) == suf then
          kind = kind or RULESET_KIND_MAP[suf]
          break
        end
      end
    end
    local code = (region and kind) and RULESET_TO_CODE[region:upper() .. "-" .. kind] or nil
    return code and CODE_TO_RULESET[code] or ""
  end

  function OS.DetectRuleset()
    local override = OS.db and OS.db.driver and trim(toStr(OS.db.driver.ruleset, "")) or ""
    if override ~= "" then
      local parsed = OS.ParseRuleset(override)
      return parsed ~= "" and parsed or override
    end
    local fromRealm = OS.ParseRuleset(OS.PlayerRealm())
    if fromRealm ~= "" then return fromRealm end
    local sid = OS.ServerId()
    if sid then
      local helper = _G.WuberHelperData
      if isTable(helper) and notSecret(helper) and isTable(helper.servers) and notSecret(helper.servers) then
        local parsed = OS.ParseRuleset(helper.servers[sid] or helper.servers[tostring(sid)])
        if parsed ~= "" then return parsed end
      end
      if SERVER_RULESETS[sid] then
        return CODE_TO_RULESET[SERVER_RULESETS[sid]]
      end
      local learned = OS.db and OS.db.stats and OS.db.stats.learnedRuleset
      if isTable(learned) then
        local parsed = OS.ParseRuleset(learned[sid] or learned[tostring(sid)])
        if parsed ~= "" then return parsed end
      end
    end
    return ""
  end

  function OS.RulesetCode(raw)
    local s = trim(toStr(raw, ""))
    if s == "" then s = OS.DetectRuleset() end
    if s == "" then return "" end
    local parsed = OS.ParseRuleset(s)
    return RULESET_TO_CODE[(parsed ~= "" and parsed or s):upper()] or ""
  end

  function OS.SameServerClaim(claim)
    local sid = tonumber(toStr(claim, ""):upper():match("^[A-J@](%d+)$") or "")
    local selfSid = OS.ServerId()
    return not not (sid ~= nil and selfSid ~= nil and sid == selfSid)
  end

  local function saveLearnedRuleset(sid, ruleset)
    OS.EnsureDB()
    local stats = OS.db.stats
    if not isTable(stats.learnedRuleset) then
      stats.learnedRuleset = {}
    end
    if stats.learnedRuleset[sid] == ruleset then return false end
    stats.learnedRuleset[sid] = ruleset
    if isFunc(OS.Emit) then
      OS.Emit("NETWORKS_CHANGED")
      OS.Emit("DRIVERS_CHANGED")
    end
    return true
  end

  local serverClaims, serverClaimCount, serverClaimSid = {}, 0, nil

  -- Requires >= 3 distinct peers and > 2x runner-up consensus before locking
  -- in a learned ruleset for the current server ID.
  function OS.NoteServerClaim(peerKey, claim)
    local sid = OS.ServerId()
    if not sid or not isString(peerKey) or peerKey == "" then return false end
    local code, claimSid = toStr(claim, ""):upper():match("^([A-J])(%d+)$")
    if not code or tonumber(claimSid) ~= sid or not CODE_TO_RULESET[code] then
      return false
    end
    if serverClaimSid ~= sid then
      serverClaims, serverClaimCount, serverClaimSid = {}, 0, sid
    end
    if serverClaims[peerKey] == nil then
      if serverClaimCount >= 64 then return false end
      serverClaimCount = serverClaimCount + 1
    end
    serverClaims[peerKey] = code

    local counts = {}
    local bestCode, bestCount, runnerUp = nil, 0, 0
    for _, vote in pairs(serverClaims) do
      counts[vote] = (counts[vote] or 0) + 1
    end
    for voteCode, count in pairs(counts) do
      if count > bestCount or (count == bestCount and bestCode and voteCode < bestCode) then
        if bestCode then
          runnerUp = max(runnerUp, bestCount)
        end
        bestCode, bestCount = voteCode, count
      else
        runnerUp = max(runnerUp, count)
      end
    end
    if not bestCode or bestCount < 3 or bestCount <= 2 * runnerUp then
      return false
    end
    return saveLearnedRuleset(sid, CODE_TO_RULESET[bestCode])
  end

  function OS.LearnSelfRulesetFromPeer(code)
    if OS.IsTestMode() or not notSecret(code) or not isString(code) then return false end
    local ruleset = CODE_TO_RULESET[code:upper()]
    local sid = ruleset and OS.ServerId()
    if not sid or OS.DetectRuleset() ~= "" then return false end
    OS.EnsureDB()
    if OS.DetectRuleset() ~= "" then return false end
    return saveLearnedRuleset(sid, ruleset)
  end

  local otherRulesetSeen, otherRulesetCount = {}, 0
  local OTHER_RULESET_ADAPTERS = { "native", "wuber", "wyft", "sumunion" }

  function OS.NoteOtherRuleset(name)
    local key = OS.Key(name)
    if key == "" then return end
    local now = OS.Now()
    if not otherRulesetSeen[key] then
      if otherRulesetCount >= 250 then
        otherRulesetCount = pruneTimedMap(otherRulesetSeen, now, 600, nil, 250, true)
      end
      otherRulesetCount = otherRulesetCount + 1
    end
    otherRulesetSeen[key] = now
    local host = OS.AdapterHost
    if host and isFunc(host.RemoveDriver) then
      for idx = 1, 4 do
        host.RemoveDriver(OTHER_RULESET_ADAPTERS[idx], name)
      end
    end
  end

  function OS.IsOtherRuleset(name)
    local key = OS.Key(name)
    local alt = OS.AltRealmlessKey(key)
    while key do
      local ts = otherRulesetSeen[key]
      if ts then
        local now = OS.Now()
        if now < ts or (now - ts) >= 600 then
          otherRulesetCount = max(0, otherRulesetCount - 1)
          otherRulesetSeen[key] = nil
        else
          return true
        end
      end
      key, alt = alt, nil
    end
    return false
  end

  function OS.ClearOtherRuleset(name)
    if name == nil then
      otherRulesetSeen, otherRulesetCount = {}, 0
      return
    end
    local key = OS.Key(name)
    local alt = OS.AltRealmlessKey(key)
    while key do
      if otherRulesetSeen[key] then
        otherRulesetCount = max(0, otherRulesetCount - 1)
        otherRulesetSeen[key] = nil
      end
      key, alt = alt, nil
    end
  end
end)()

-- ==== Addon Messaging ====

do
  function OS.RegisterPrefix(prefix)
    local fn = resolveMethod(C_ChatInfo, "RegisterAddonMessagePrefix")
      or resolveMethod(RegisterAddonMessagePrefix)
    if fn then
      pcall(fn, prefix)
      return true
    end
    return false
  end

  local function isThrottleResult(code)
    if not isNum(code) then return false end
    local resEnum = isTable(Enum) and Enum.SendAddonMessageResult or nil
    if isTable(resEnum) and ((resEnum.AddonMessageThrottle ~= nil and code == resEnum.AddonMessageThrottle)
      or (resEnum.ChannelThrottle ~= nil and code == resEnum.ChannelThrottle)) then
      return true
    end
    return code == 3 or code == 8
  end

  local function mapSendResult(ok, res)
    if not ok then return false, "error" end
    if isSecret(res) then return false, "secret" end
    local resEnum = isTable(Enum) and Enum.SendAddonMessageResult or nil
    if res == nil or res == true or res == ((isTable(resEnum) and isNum(resEnum.Success)) and resEnum.Success or 0) then
      return true, nil
    end
    if isThrottleResult(res) then return false, "throttle" end
    if res == ((isTable(resEnum) and isNum(resEnum.AddOnMessageLockdown)) and resEnum.AddOnMessageLockdown or 11) then
      return false, "restricted"
    end
    if res == ((isTable(resEnum) and isNum(resEnum.InvalidChannel)) and resEnum.InvalidChannel or 7) then
      return false, "invalid_channel"
    end
    return false, res == false and "failed" or tostring(res)
  end

  function OS.IsTestMode()
    return not not (OS.db and OS.db.ui and OS.db.ui.testMode == true)
  end

  function OS.SendAddonMsg(prefix, msg, chatType, target)
    local payload = toStr(msg, "")
    if #payload == 0 or #payload > 255 then return false, "length" end
    if OS.IsTestMode() then return true, "test_mode" end
    if OS.IsRestricted() then return false, "restricted" end
    local fn = resolveMethod(C_ChatInfo, "SendAddonMessage") or resolveMethod(SendAddonMessage)
    if fn then
      if notSecret(chatType) and isString(chatType) and chatType:upper() == "WHISPER"
        and target ~= nil and not isSecret(target) and toStr(target, "") ~= "" then
        OS.NoteAddonWhisper(target, 10)
      end
      return mapSendResult(pcall(fn, prefix, payload, chatType, target))
    end
    return false, "unavailable"
  end
end

-- ==== IIFE 2: Channels & Server-Channel Ordering ====

local invalidateDisabledCache
local isAddonManagedChannel
local stripChannelNumber
local pendingChannelLeaves
local flushPendingLeaves
local pendingChannelReorder
local pushAddonChannelsBehindServer

;(function()
  local SUMUNION_CHAN = "summonersunion"

  local function rawChannelList()
    return { GetChannelList() }
  end

  local function fetchChannelList()
    if not isFunc(GetChannelList) then return nil, 3 end
    local ok, list = pcall(rawChannelList)
    if not ok or not isTable(list) then return nil, 3 end
    local stride = (#list >= 3 and (isSecret(list[3]) or type(list[3]) == "boolean")) and 3 or 2
    return list, stride
  end

  function OS.ScanChanList(cb)
    local list, stride = fetchChannelList()
    if not list then return end
    for idx = 1, #list, stride do
      local id = list[idx]
      local name = list[idx + 1]
      local disabled = stride == 3 and list[idx + 2]
      if notSecret(id) and notSecret(name) and isString(name) then
        cb(id, name, isSecret(disabled) or disabled == true)
      end
    end
  end

  function OS.HidePwd()
    if not OS.InCombat() and isFunc(StaticPopup_Hide) then
      pcall(StaticPopup_Hide, "CHAT_CHANNEL_PASSWORD")
    end
  end

  function OS.IsChanBlocked()
    if OS.IsRestricted() then return true end
    local inInst, instType = OS.PlayerInInstance()
    return not not (inInst and (instType == "pvp" or instType == "arena"))
  end

  local disabledCache, disabledCacheAt = {}, -99
  invalidateDisabledCache = function()
    disabledCacheAt = -99
  end

  local function collectDisabledIds(list, stride, out)
    if list and stride == 3 then
      for idx = 1, #list - 2, 3 do
        local id, disabled = list[idx], list[idx + 2]
        if notSecret(id) and isNum(id) and notSecret(disabled) and disabled == true then
          out[id] = true
        end
      end
    end
    return out
  end

  local function isChannelIdDisabled(chanId)
    local now = OS.Now()
    if now < disabledCacheAt or (now - disabledCacheAt) >= 2 then
      disabledCache, disabledCacheAt = {}, now
      local list, stride = fetchChannelList()
      collectDisabledIds(list, stride, disabledCache)
    end
    return disabledCache[chanId] == true
  end

  OS.channelCap = 20

  local function countChannelSlots()
    local list, stride = fetchChannelList()
    local count, disabledCount = 0, 0
    if list then
      for idx = 1, #list, stride do
        local id = list[idx]
        if isSecret(id) or (isNum(id) and id > 0) then
          count = count + 1
          if stride == 3 and notSecret(list[idx + 2]) and list[idx + 2] == true then
            disabledCount = disabledCount + 1
          end
        end
      end
    end
    local cap = max(1, floor(num(OS.channelCap, 20)))
    if count > cap then
      cap = count
      OS.channelCap = count
    end
    return count, disabledCount, cap
  end

  function OS.GetChannelSlotStats()
    local count, disabledCount, cap = countChannelSlots()
    return {
      count = count,
      disabled = disabledCount,
      cap = cap,
      free = max(0, cap - count),
      full = count >= cap,
    }
  end

  function OS.NoteChannelCapHit()
    local count = countChannelSlots()
    OS.channelCap = max(1, count)
    return OS.channelCap
  end

  local function normChanName(name)
    return trim(toStr(name, ""):gsub("^%d+%.%s*", "")):lower()
  end

  stripChannelNumber = normChanName

  local function findChannelByName(name)
    local target = normChanName(name)
    if target == "" then return 0, nil, false end
    if isFunc(GetChannelName) then
      local ok, id, resolved = pcall(GetChannelName, name)
      if ok and (isSecret(id) or isSecret(resolved)) then
        return 0, nil, false
      end
      if ok and isNum(id) and id > 0 then
        return id, toStr(resolved, name), isChannelIdDisabled(id)
      end
    end
    local list, stride = fetchChannelList()
    if list then
      for idx = 1, #list, stride do
        local id = list[idx]
        local cname = list[idx + 1]
        local disabled = stride == 3 and list[idx + 2] or false
        if notSecret(id) and notSecret(cname) and isNum(id) and id > 0
          and isString(cname) and normChanName(cname) == target then
          return id, cname, (notSecret(disabled) and disabled == true)
        end
      end
    end
    if isFunc(GetChannelName) then
      for slot = 1, 20 do
        local ok, id, cname = pcall(GetChannelName, slot)
        if ok and notSecret(id) and notSecret(cname) and isNum(id) and id > 0
          and isString(cname) and normChanName(cname) == target then
          return id, cname, isChannelIdDisabled(id)
        end
      end
    end
    return 0, nil, false
  end

  function OS.GetChannelIdByName(name)
    local id, cname, disabled = findChannelByName(name)
    if id > 0 and not disabled then return id, cname end
    return 0, nil
  end

  function OS.IsChannelDisabled(name)
    local id, _, disabled = findChannelByName(name)
    return id > 0 and disabled == true
  end

  function OS.ResolveAddonChan(chanId, chanName)
    if chanName ~= nil and not isSecret(chanName) and isString(chanName) then
      local cleaned = trim(chanName)
      if cleaned ~= "" then return cleaned end
    end
    local id = optNum(chanId)
    if id and id > 0 and isFunc(GetChannelName) then
      local ok, _, resolved = pcall(GetChannelName, floor(id))
      if ok and notSecret(resolved) and isString(resolved) then
        local cleaned = trim(resolved)
        if cleaned ~= "" then return cleaned end
      end
    end
    return ""
  end

  local function extractChannelBase(name)
    local stripped = toStr(name, ""):gsub("^%d+%.%s*", "")
    return lowerUtf8(trim(stripped:match("^(.-)%s*%-%s*") or stripped))
  end

  local servicesBases = {}
  for _, label in pairs({
    "services",
    "trade (services)",
    "handel (dienste)",
    "handel (dienstleistungen)",
    "dienste",
    "dienstleistungen",
    "commerce (services)",
    "comercio (servicios)",
    "servicios",
    "comércio (serviços)",
    "serviços",
    "торговля (услуги)",
    "услуги",
  }) do
    servicesBases[label] = true
  end
  OS.SERVICES_BASES = servicesBases

  local function matchesChannelBase(base, want)
    return base == want or (want == "services" and servicesBases[base] == true)
  end

  function OS.GetChannelIdBySubstr(sub)
    local want = lowerUtf8(trim(toStr(sub, "")))
    if want == "" then return 0, nil end
    local list, stride = fetchChannelList()
    local disabledMap = collectDisabledIds(list, stride, {})
    if isFunc(GetChannelName) then
      for slot = 1, 20 do
        local ok, id, cname = pcall(GetChannelName, slot)
        if ok and notSecret(id) and notSecret(cname) and isNum(id) and id > 0
          and isString(cname) and matchesChannelBase(extractChannelBase(cname), want)
          and not disabledMap[id] then
          return id, cname
        end
      end
      local ok, id, cname = pcall(GetChannelName, sub)
      if ok and notSecret(id) and notSecret(cname) and isNum(id) and id > 0 then
        local resolved = toStr(cname, sub)
        if matchesChannelBase(extractChannelBase(resolved), want) and not disabledMap[id] then
          return id, resolved
        end
      end
    end
    if list then
      for idx = 1, #list, stride do
        local id = list[idx]
        local cname = list[idx + 1]
        local disabled = stride == 3 and list[idx + 2] or false
        if notSecret(disabled) and not disabled and notSecret(id) and notSecret(cname)
          and isNum(id) and id > 0 and isString(cname)
          and matchesChannelBase(extractChannelBase(cname), want) then
          return id, cname
        end
      end
    end
    return 0, nil
  end

  local function isManagedChan(name)
    local norm = normChanName(name)
    return norm:sub(1, 10) == "opensummon"
      or norm:sub(1, 5) == "wuber"
      or norm:sub(1, 4) == "wyft"
      or norm == SUMUNION_CHAN
  end

  isAddonManagedChannel = isManagedChan

  local pendingLeaves, recentOwnLeaves = {}, {}
  pendingChannelLeaves = pendingLeaves

  function OS.CancelPendingLeave(name)
    local norm, cancelled = normChanName(name), false
    if norm == "" then return false end
    if norm:sub(-1) == "*" then
      local prefix = norm:sub(1, -2)
      if prefix ~= "" then
        for key in pairs(pendingLeaves) do
          if key:sub(1, #prefix) == prefix then
            pendingLeaves[key], cancelled = nil, true
          end
        end
      end
    elseif pendingLeaves[norm] ~= nil then
      pendingLeaves[norm], cancelled = nil, true
    end
    return cancelled
  end

  function OS.WasRecentOwnLeave(name, windowSec)
    local norm = normChanName(name)
    local ts = norm ~= "" and recentOwnLeaves[norm] or nil
    if not ts then return false end
    local age = OS.Now() - ts
    if age >= 0 and age <= num(windowSec, 2) then return true end
    if age < 0 or age > 10 then
      recentOwnLeaves[norm] = nil
    end
    return false
  end

  flushPendingLeaves = function()
    if OS.IsTestMode() or OS.IsChanBlocked() or not isFunc(LeaveChannelByName) then return end
    for key, cname in pairs(pendingLeaves) do
      pendingLeaves[key] = nil
      if isManagedChan(cname) then
        recentOwnLeaves[key] = OS.Now()
        invalidateDisabledCache()
        pcall(LeaveChannelByName, cname)
      end
    end
  end

  pendingChannelReorder = false

  do
    local reordering = false
    local scanChanList = OS.ScanChanList
    local isRestricted = OS.IsRestricted

    local function stripZoneSuffix(name)
      local s = trim(toStr(name, ""):gsub("^%d+%.%s*", ""):gsub("%s+%-%s*.*$", ""))
      return s ~= "" and lowerUtf8(s) or ""
    end

    local function isValidSlot(id)
      return notSecret(id) and isNum(id) and id >= 1 and id <= 20 and id == floor(id)
    end

    local function isValidTableResult(ok, val)
      return ok and notSecret(val) and isTable(val)
    end

    local function rawServerChannels()
      return { EnumerateServerChannels() }
    end

    local function getServerChannelAPIs()
      local infoFn = resolveMethod(C_ChatInfo, "GetChannelInfoFromIdentifier")
      local genIdFn = resolveMethod(C_ChatInfo, "GetGeneralChannelLocalID")
      local enumFn = resolveMethod(EnumerateServerChannels)
      local permEnum = isTable(Enum) and notSecret(Enum) and Enum.PermanentChatChannelType
      local zoneType = (isTable(permEnum) and notSecret(permEnum) and notSecret(permEnum.Zone)
        and isNum(permEnum.Zone)) and permEnum.Zone or 1
      local generalId, serverNames = nil, nil
      if genIdFn then
        local ok, id = pcall(genIdFn)
        if ok and isValidSlot(id) then generalId = id end
      end
      if enumFn then
        local ok, names = pcall(rawServerChannels)
        if isValidTableResult(ok, names) then
          for idx = 1, #names do
            local raw = names[idx]
            if notSecret(raw) and isString(raw) then
              local cleaned = stripZoneSuffix(raw)
              if cleaned ~= "" then
                serverNames = serverNames or {}
                serverNames[cleaned] = true
              end
            end
          end
        end
      end
      return infoFn, genIdFn, enumFn, zoneType, generalId, serverNames
    end

    local function isZoneInfo(infoFn, zoneType, ident)
      local ok, info = pcall(infoFn, ident)
      if isValidTableResult(ok, info) then
        local ctype, zid = info.channelType, info.zoneChannelID
        return (notSecret(ctype) and isNum(ctype) and ctype == zoneType)
          or (notSecret(zid) and isNum(zid) and zid > 0)
      end
    end

    local function isServerChannel(infoFn, zoneType, generalId, serverNames, slotId, chanName)
      if generalId and slotId == generalId then return true end
      if infoFn and (isZoneInfo(infoFn, zoneType, chanName)
        or isZoneInfo(infoFn, zoneType, tostring(slotId))
        or isZoneInfo(infoFn, zoneType, slotId)) then
        return true
      end
      if serverNames then
        local base = stripZoneSuffix(chanName)
        if base ~= "" and serverNames[base] then return true end
      end
      return false
    end

    local function isExternalActive(addonTitle, globalObj)
      return (notSecret(globalObj) and isTable(globalObj)) or isAddonLoaded(addonTitle)
    end

    function OS.AreServerChannelsReady()
      local infoFn, genIdFn, enumFn, zoneType, generalId, serverNames = getServerChannelAPIs()
      if not (infoFn or genIdFn or enumFn) then
        local hasSlot1, hasSlot2
        scanChanList(function(slotId, cname, disabled)
          if not disabled and not isManagedChan(cname) then
            if slotId == 1 then
              hasSlot1 = true
            elseif slotId == 2 then
              hasSlot2 = true
            end
          end
        end)
        return not not (hasSlot1 and hasSlot2)
      end
      local ready, generalDisabled = false, false
      scanChanList(function(slotId, cname, disabled)
        if ready then return end
        if isValidSlot(slotId) then
          if generalId and slotId == generalId and disabled then
            generalDisabled = true
          elseif not disabled and isServerChannel(infoFn, zoneType, generalId, serverNames, slotId, cname) then
            ready = true
          end
        end
      end)
      return ready or (generalId ~= nil and not generalDisabled)
    end

    -- Swaps OpenSummon-owned addon channels behind permanent server channels
    -- so /1 General and /2 Trade keep their expected slots, while leaving
    -- third-party channels untouched when their owning addon is loaded.
    local function reorderChannels(swapFn)
      local infoFn, _, _, zoneType, generalId, serverNames = getServerChannelAPIs()
      local suLoaded = isAddonLoaded("TheSummonersUnion")
      local wuberLoaded = isExternalActive("Wuber", _G.Wuber)
      local wyftLoaded = isExternalActive("Wyft", _G.Wyft)
      local slotKind, slotName = {}, {}
      local maxServer, minAddon

      scanChanList(function(slotId, cname)
        if isValidSlot(slotId) and not slotKind[slotId] then
          if isServerChannel(infoFn, zoneType, generalId, serverNames, slotId, cname) then
            slotKind[slotId], slotName[slotId] = 1, cname
            if not maxServer or slotId > maxServer then maxServer = slotId end
          elseif isManagedChan(cname) then
            local norm = normChanName(cname)
            if not (suLoaded and norm == SUMUNION_CHAN
              or wuberLoaded and norm:sub(1, 5) == "wuber"
              or wyftLoaded and norm:sub(1, 4) == "wyft") then
              slotKind[slotId], slotName[slotId] = 2, cname
              if not minAddon or slotId < minAddon then minAddon = slotId end
            end
          end
        end
      end)

      if not maxServer or not minAddon or minAddon > maxServer then return 0 end

      local slots, desired, curAt, posOf = {}, {}, {}, {}
      for slotId = 1, 20 do
        local kind = slotKind[slotId]
        if (kind == 1 and slotId > minAddon) or (kind == 2 and slotId < maxServer) then
          slots[#slots + 1] = slotId
          curAt[slotId] = slotId
          posOf[slotId] = slotId
        end
      end
      for kind = 1, 2 do
        for idx = 1, #slots do
          local slotId = slots[idx]
          if slotKind[slotId] == kind then
            desired[#desired + 1] = slotId
          end
        end
      end

      local swaps = 0
      for idx = 1, #slots do
        local dstSlot, wantOrig = slots[idx], desired[idx]
        if curAt[dstSlot] ~= wantOrig then
          if swaps >= 20 then break end
          if isRestricted() then
            pendingChannelReorder = true
            break
          end
          local srcSlot = posOf[wantOrig]
          if not srcSlot or srcSlot == dstSlot then break end
          local expDst, expSrc = normChanName(slotName[wantOrig]), normChanName(slotName[curAt[dstSlot]])
          local ok = pcall(swapFn, dstSlot, srcSlot)
          invalidateDisabledCache()
          if not ok then break end
          local gotDst, gotSrc
          scanChanList(function(slotId, cname)
            if slotId == dstSlot then
              gotDst = normChanName(cname)
            elseif slotId == srcSlot then
              gotSrc = normChanName(cname)
            end
          end)
          if gotDst ~= expDst or gotSrc ~= expSrc then break end
          local displaced = curAt[dstSlot]
          curAt[dstSlot], curAt[srcSlot] = wantOrig, displaced
          posOf[wantOrig], posOf[displaced] = dstSlot, srcSlot
          swaps = swaps + 1
        end
      end
      return swaps
    end

    pushAddonChannelsBehindServer = function()
      if reordering or OS.IsTestMode() then return 0 end
      if isRestricted() then
        pendingChannelReorder = true
        return 0
      end
      pendingChannelReorder = false
      -- Sole permitted SwapChatChannelsByChannelIndex call site in the addon.
      local swapFn = resolveMethod(C_ChatInfo, "SwapChatChannelsByChannelIndex")
        or resolveMethod(_G.SwapChatChannelsByChannelIndex)
      if not swapFn then return 0 end
      reordering = true
      local ok, moved = pcall(reorderChannels, swapFn)
      reordering = false
      if not ok or not isNum(moved) then return 0 end
      if moved > 0 then invalidateDisabledCache() end
      return moved
    end

    OS.PushAddonChannelsBehindServer = pushAddonChannelsBehindServer
  end

  function OS.JoinChan(name)
    if isSecret(name) then return 0, "invalid" end
    local cleaned = trim(toStr(name, ""))
    if cleaned == "" then return 0, "invalid" end
    pendingLeaves[cleaned:lower()] = nil
    if OS.IsTestMode() then return 99 end
    local existingId, existingName, existingDisabled = findChannelByName(cleaned)
    if existingId > 0 and not existingDisabled then
      if pushAddonChannelsBehindServer() > 0 then
        local movedId = OS.GetChannelIdByName(cleaned)
        if movedId > 0 then existingId = movedId end
      end
      return existingId
    end
    local count, _, cap = countChannelSlots()
    if existingId == 0 and count >= cap then return 0, "channel_cap" end
    if OS.IsChanBlocked() then return 0, "restricted" end
    local joinFn = resolveMethod(JoinTemporaryChannel) or resolveMethod(JoinChannelByName)
    if joinFn then
      invalidateDisabledCache()
      pcall(joinFn, existingName or cleaned)
    end
    local id, cname = OS.GetChannelIdByName(cleaned)
    if id > 0 and pushAddonChannelsBehindServer() > 0 then
      return OS.GetChannelIdByName(cleaned)
    end
    return id, cname
  end

  function OS.LeaveChan(name)
    local cleaned = trim(toStr(name, ""))
    if cleaned == "" or not isManagedChan(cleaned) then return false end
    if OS.IsTestMode() then return true end
    local lowerName = cleaned:lower()
    local _, existingName = findChannelByName(cleaned)
    local targetName = existingName or cleaned
    if OS.IsChanBlocked() then
      pendingLeaves[lowerName] = targetName
      return false
    end
    pendingLeaves[lowerName] = nil
    if not isFunc(LeaveChannelByName) then return false end
    recentOwnLeaves[lowerName] = OS.Now()
    invalidateDisabledCache()
    return not not pcall(LeaveChannelByName, targetName)
  end
end)()

-- ==== IIFE 3: Channel Activity, External Cross-Check & Chat Filters ====

local installChatFilters

;(function()
  local activityByKey, activityCount = {}, 0

  local function makeActKey(adapterId, chan)
    if isSecret(adapterId) or isSecret(chan) then return "" end
    local a = trim(toStr(adapterId, ""):gsub("%c", "")):lower()
    local b = stripChannelNumber(toStr(chan, ""):gsub("%c", ""))
    return (a ~= "" and b ~= "") and (a .. "\0" .. b) or ""
  end

  function OS.NoteChanAct(adapterId, chan, role, sender)
    local key = makeActKey(adapterId, chan)
    if key == "" or isSecret(role) or isSecret(sender) or not isString(sender)
      or (role ~= "d" and role ~= "r") then
      return
    end
    local senderKey = OS.Key(sender)
    if senderKey == "" or OS.IsSelf(sender) then return end
    local now, bucket = OS.Now(), activityByKey[key]
    if not bucket then
      if activityCount >= 64 then
        activityCount = pruneTimedMap(activityByKey, now, 3600, nil, 64)
      end
      bucket = { d = {}, r = {}, n = { d = 0, r = 0 }, l = 0, p = now }
      activityByKey[key] = bucket
      activityCount = activityCount + 1
    end
    if now < bucket.p or (now - bucket.p) >= 60 then
      bucket.n.d = pruneTimedMap(bucket.d, now, 60)
      bucket.n.r = pruneTimedMap(bucket.r, now, 60)
      bucket.p = now
    end
    local roleMap = bucket[role]
    if roleMap[senderKey] == nil then
      if bucket.n[role] >= 120 then
        bucket.n[role] = pruneTimedMap(roleMap, now, 60, nil, 120)
      end
      bucket.n[role] = bucket.n[role] + 1
    end
    roleMap[senderKey] = now
    bucket.l = now
  end

  function OS.GetChanAct(adapterId, chan, winSec)
    local key = makeActKey(adapterId, chan)
    local bucket = key ~= "" and activityByKey[key] or nil
    if not bucket then return { drv = 0, rdr = 0, lastAt = 0 } end
    winSec = optNum(winSec)
    if not winSec or winSec <= 0 then winSec = 60 end
    local now, maxAge = OS.Now(), max(60, winSec)
    local dKept, dInWin, dLatest = pruneTimedMap(bucket.d, now, maxAge, winSec)
    local rKept, rInWin, rLatest = pruneTimedMap(bucket.r, now, maxAge, winSec)
    bucket.n.d, bucket.n.r, bucket.p = dKept, rKept, now
    local lastAt = max(dLatest, rLatest)
    if lastAt == 0 and bucket.l > 0 and now >= bucket.l then
      lastAt = bucket.l
    end
    return {
      drv = dInWin,
      rdr = rInWin,
      lastAt = lastAt,
      age = (lastAt > 0 and now >= lastAt) and (now - lastAt) or nil,
    }
  end

  local function rawIndex(tbl, k) return tbl[k] end

  local function safeField(tbl, k)
    if isTable(tbl) and notSecret(tbl) and notSecret(k) then
      local ok, val = pcall(rawIndex, tbl, k)
      if ok and notSecret(val) then return val end
    end
  end

  local function safeCallArg(fn, arg)
    if isFunc(fn) and notSecret(fn) then
      local ok, val = pcall(fn, arg)
      if ok and notSecret(val) then return val end
    end
  end

  local function safeStrField(tbl, k)
    local val = safeField(tbl, k)
    if isString(val) then
      val = OS.Sanitize(val, 64)
      if val ~= "" then return val end
    end
  end

  local function toPosInt(v)
    local n = optNum(v)
    return n and n >= 1 and floor(n) or nil
  end

  local function getExternalGlobal(which)
    if which == "wuber" then
      return _G.Wuber
    elseif which == "wyft" then
      return _G.Wyft
    end
    return _G.WuberHelperData
  end

  function OS.ReadExternalAddonChannel(which)
    local key = isSecret(which) and "" or trim(toStr(which, "")):lower()
    if key ~= "wuber" and key ~= "wyft" then
      return { loaded = false, hint = "No cross-check" }
    end
    local label = key == "wuber" and "Wuber" or "Wyft"
    local ext = safeCallArg(getExternalGlobal, key)
    if not isTable(ext) then
      if isAddonLoaded(label) then
        return { loaded = true, name = label, hint = label .. " loaded (no API)" }
      end
      local hint = label .. " not loaded"
      if key == "wuber" and isTable(safeCallArg(getExternalGlobal, "h")) then
        hint = "Wuber not loaded (WuberHelperData)"
      end
      return { loaded = false, name = label, hint = hint }
    end

    local status = safeCallArg(safeField(ext, "ChannelStatus"), ext)
    if not isTable(status) then status = nil end
    local speakingRaw, getChanId = safeField(status, "speaking"), OS.GetChannelIdByName
    local liveName = safeStrField(status, "live")
      or safeStrField(status, "name")
      or safeStrField(status, "channel")
    local speakingName = isString(speakingRaw) and OS.Sanitize(speakingRaw, 64) or ""
    local slot = toPosInt(safeField(status, "index"))
      or toPosInt(safeField(status, "slot"))
      or toPosInt(safeField(ext, "slot"))
    local chatNum = toPosInt(safeField(status, "chatNum"))
      or toPosInt(safeField(status, "channelId"))
    local speakingNum = speakingName ~= "" and toPosInt(safeCallArg(getChanId, speakingName))
    local channel
    if speakingName ~= "" and (not liveName or (speakingName:lower() ~= liveName:lower() and speakingNum)) then
      channel = speakingName
      if liveName then slot = nil end
      chatNum = speakingNum or chatNum
    else
      channel = liveName or safeStrField(ext, "CHANNEL") or safeStrField(ext, "channel")
    end
    if not chatNum and channel then
      chatNum = toPosInt(safeCallArg(getChanId, channel))
    end

    local joinedRaw, joined = safeField(status, "joined"), nil
    if type(joinedRaw) == "boolean" then
      joined = joinedRaw
    else
      local onNet = safeCallArg(safeField(ext, "OnNetwork"), ext)
      if type(onNet) == "boolean" then
        joined = onNet
      elseif channel then
        joined = chatNum ~= nil
      end
    end

    local speaking
    if type(speakingRaw) == "boolean" then
      speaking = speakingRaw
    elseif isString(speakingRaw) then
      speaking = speakingName ~= "" and joined == true
    end

    local hint = not channel and (label .. " loaded (no channel)")
      or (safeField(status, "paused") == true and "Paused"
        or (safeField(status, "resting") == true and "Resting" or nil))

    return {
      loaded = true,
      name = label,
      channel = channel,
      slot = slot,
      chatNum = chatNum,
      joined = joined,
      speaking = speaking,
      hint = hint,
    }
  end

  local filtersInstalled = false
  local cachedNotFoundFmt, cachedNotFoundPat
  local cachedTooManyFmt, cachedTooManyPat
  local cachedLimitFmt, cachedLimitPat
  local POSITIONAL_FMT = "%%[1-9]%$[ds]"

  local function formatToPattern(fmt, capture)
    return "^"
      .. fmt:gsub(POSITIONAL_FMT, "\1")
        :gsub("%%[ds]", "\1")
        :gsub("([%^%$%(%)%.%[%]%*%+%-%?%%])", "%%%1")
        :gsub("\1", capture)
      .. "$"
  end

  function OS.MatchPlayerNotFound(msg)
    local text = toStr(msg, "")
    if text == "" then return nil end
    local fmt = OS.Plain(_G.ERR_CHAT_PLAYER_NOT_FOUND_S)
    if isString(fmt) and fmt ~= "" and (fmt:find("%%s") or fmt:find("%%[1-9]%$s")) then
      if fmt ~= cachedNotFoundFmt then
        cachedNotFoundFmt = fmt
        cachedNotFoundPat = formatToPattern(fmt, "(.+)")
      end
      local matched = text:match(cachedNotFoundPat)
      if matched and matched ~= "" then return matched end
    end
    local matched = text:match("No player named '(.+)' is currently playing")
      or text:match("No player named '(.+)'")
      or text:match("No player named ([^%.]+)")
    return (matched and matched ~= "") and matched or nil
  end

  local function matchGlobalFmt(text, fmt, cachedFmt, cachedPat)
    if not isString(fmt) or fmt == "" then return false, cachedFmt, cachedPat end
    if text == fmt then return true, cachedFmt, cachedPat end
    if fmt:find("%%[ds]") or fmt:find(POSITIONAL_FMT) then
      if fmt ~= cachedFmt then
        cachedFmt = fmt
        cachedPat = formatToPattern(fmt, ".+")
      end
      if text:match(cachedPat) then return true, cachedFmt, cachedPat end
    end
    return false, cachedFmt, cachedPat
  end

  function OS.IsChannelCapMessage(msg)
    local text = toStr(msg, "")
    if text == "" then return false end
    local lo = text:lower()
    if lo:find("maximum number of channels", 1, true)
      or lo:find("too many chat channels", 1, true) then
      return true
    end
    local matched
    matched, cachedTooManyFmt, cachedTooManyPat = matchGlobalFmt(
      text,
      OS.Plain(_G.ERR_TOO_MANY_CHAT_CHANNELS),
      cachedTooManyFmt,
      cachedTooManyPat
    )
    if matched then return true end
    matched, cachedLimitFmt, cachedLimitPat = matchGlobalFmt(
      text,
      OS.Plain(_G.ERR_CHAT_CHANNEL_LIMIT_EXCEEDED),
      cachedLimitFmt,
      cachedLimitPat
    )
    return matched
  end

  local REFUSAL_TEXTS = {
    NOT_ALLOWED_IN_CHANNEL = "Blocked by server (busy/full)",
    WRONG_PASSWORD = "Password locked",
    CHANNEL_PASSWORD_REQUEST = "Password locked",
    CHANNEL_FULL = "Channel full",
    BANNED = "Banned from channel",
    THROTTLED = "Join rate-limited",
    MUTED = "Chat muted",
    NO_CHAT_PERMISSION = "No chat permission",
    INVALID_NAME = "Invalid channel name",
  }

  function OS.RefusalText(code)
    local up = toStr(code, ""):upper()
    return REFUSAL_TEXTS[up] or (up ~= "" and ("Server refused (" .. up .. ")") or "Server refused")
  end

  OS._suppressNotFoundUntil = 0
  local suppressedTargets, suppressedCount = {}, 0

  local function trackSuppressedTarget(key, expiresAt, now, keepKey)
    local prev = suppressedTargets[key]
    if prev == nil then
      if suppressedCount >= 128 then
        local kept, oldestKey, oldestAt = 0, nil, nil
        for k, exp in pairs(suppressedTargets) do
          if now >= exp then
            suppressedTargets[k] = nil
          else
            kept = kept + 1
            if k ~= keepKey and (not oldestAt or exp < oldestAt) then
              oldestAt, oldestKey = exp, k
            end
          end
        end
        if kept >= 128 and oldestKey then
          suppressedTargets[oldestKey], kept = nil, kept - 1
        end
        suppressedCount = kept
      end
      suppressedCount = suppressedCount + 1
      suppressedTargets[key] = expiresAt
    elseif expiresAt > prev then
      suppressedTargets[key] = expiresAt
    end
  end

  function OS.NoteAddonWhisper(target, ttlSec)
    if isSecret(target) then return end
    local key = OS.Key(target)
    if key == "" then return end
    local now = OS.Now()
    local expiresAt = now + max(1, min(30, num(ttlSec, 10)))
    trackSuppressedTarget(key, expiresAt, now)
    local alt = OS.AltRealmlessKey(key)
    if alt and alt ~= key then
      trackSuppressedTarget(alt, expiresAt, now, key)
    end
  end

  local function isTargetSuppressed(key, now)
    local exp = suppressedTargets[key]
    if not exp then return false end
    if now < exp then return true end
    suppressedTargets[key] = nil
    suppressedCount = max(0, suppressedCount - 1)
    return false
  end

  function OS.IsSuppressedNotFound(target)
    local now = OS.Now()
    if now < num(OS._suppressNotFoundUntil, 0) then return true end
    if target ~= nil and not isSecret(target) then
      local key = OS.Key(target)
      if key ~= "" then
        if isTargetSuppressed(key, now) then return true end
        local alt = OS.AltRealmlessKey(key)
        if alt and isTargetSuppressed(alt, now) then return true end
      end
    end
    return false
  end

  installChatFilters = function()
    if filtersInstalled then return end
    local legacyFn = resolveMethod(ChatFrame_AddMessageEventFilter)
    local utilFn = resolveMethod(ChatFrameUtil, "AddMessageEventFilter")
    if not legacyFn and not utilFn then return end
    filtersInstalled = true
    local noticeFilter = function(_, _, _, _, _, chanFull, _, _, _, _, chanBase)
      return isAddonManagedChannel(chanBase) or isAddonManagedChannel(chanFull)
    end
    local sysFilter = function(_, _, msg)
      local who = OS.MatchPlayerNotFound(msg)
      return who ~= nil and OS.IsSuppressedNotFound(who)
    end
    if legacyFn then
      pcall(legacyFn, "CHAT_MSG_CHANNEL_NOTICE", noticeFilter)
      pcall(legacyFn, "CHAT_MSG_SYSTEM", sysFilter)
    end
    if utilFn and utilFn ~= legacyFn then
      pcall(utilFn, "CHAT_MSG_CHANNEL_NOTICE", noticeFilter)
      pcall(utilFn, "CHAT_MSG_SYSTEM", sysFilter)
    end
  end

  installChatFilters()

  function OS.HideAddonChannel(name)
    installChatFilters()
    local cleaned = trim(toStr(name, ""))
    if cleaned == "" or not isAddonManagedChannel(cleaned) then return false end
    local removeFn = resolveMethod(ChatFrameUtil, "RemoveChannel") or resolveMethod(ChatFrame_RemoveChannel)
    if not removeFn then return false end
    local _, resolvedName = OS.GetChannelIdByName(cleaned)
    for idx = 1, max(1, floor(num(NUM_CHAT_WINDOWS, 10))) do
      local frame = rawget(_G, "ChatFrame" .. idx)
      if isTable(frame) then
        pcall(removeFn, frame, cleaned)
        if resolvedName and resolvedName ~= cleaned then
          pcall(removeFn, frame, resolvedName)
        end
      end
    end
    return true
  end
end)()

-- ==== Protected Dispatch & Internal Event Bus ====

local function safeCall(fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then
    local errLog = _G.__OS_TEST_ERRORS
    if isTable(errLog) then
      errLog[#errLog + 1] = tostring(err)
    end
  end
  return ok, err
end

do
  local listeners = {}

  function OS.On(event, fn)
    if not isFunc(fn) then return end
    local list = listeners[event]
    if not list then
      list = {}
      listeners[event] = list
    end
    list[#list + 1] = fn
  end

  function OS.Emit(event, ...)
    local list = listeners[event]
    if list then
      for idx = 1, #list do
        safeCall(list[idx], ...)
      end
    end
  end
end

-- ==== SavedVariables Schema, Defaults & Migration ====

local function mergeDefaults(dst, src)
  for key, val in pairs(src) do
    if isTable(val) then
      if not isTable(dst[key]) then
        dst[key] = {}
      end
      mergeDefaults(dst[key], val)
    elseif dst[key] == nil then
      dst[key] = val
    end
  end
end

OS.DEFAULTS = {
  version = OS.VERSION,
  schemaVersion = 2,
  blocklist = {},
  adapters = {
    native = true,
    wuber = true,
    wyft = true,
    chat = true,
    sumunion = true,
    demondash = false,
    oddjobs = false,
  },
  driver = {
    dest = "Orgrimmar",
    price = 100000,
    seats = 3,
    seatsMode = "auto",
    ruleset = "",
    minShards = 1,
    note = "",
    autoPause = true,
    holdInCombat = false,
    adText = "WTS Summon to {dest} - {price} (OpenSummons)",
    adCooldown = 900,
    partyCallout = true,
    partyText = "Summoning {rider} to {dest} for {price} - click the portal!",
    sounds = true,
    soundFlash = true,
    soundChannel = "Master",
    soundPreset = "default",
    soundArrived = "default",
    soundCancel = "default",
    focusSound = false,
    focusSoundVolume = 1,
    focusSoundMuteOther = true,
    crew = {},
    autoInvite = true,
    acceptQuickRides = false,
    whisperKeyword = "summon",
    whisperBack = false,
    whisperBackText = "{dest} summon ({price}) - whisper \"{kw}\" for an invite!",
    inviteText = "",
    inviteWhisperEnabled = false,
    thanksText = "Thanks for riding with OpenSummons! Safe travels.",
    tipThanksEnabled = true,
    tipThresholdPct = 20,
    tipThanksText = "Thanks for the {tip} tip, {rider}! Safe travels.",
    autoKickAfterThanks = true,
    warlockEnabled = true,
    mageScrollEnabled = false,
    mageScrollPrice = 0,
    aggressiveWhispers = false,
    aggressiveWords = "sum, summ, +, +1, 1+, 1, inv",
    adChannel = "services",
    autoTrade = true,
    hudLayout = "allinone",
  },
  rider = {
    favs = {},
    letDown = {},
    freeCooldown = {},
    activeByChar = {},
    autoLeaveOnCancel = false,
    autoAcceptInvite = true,
    autoAcceptMageScroll = true,
    autoThank = true,
    thanksText = "Thanks for the summon!",
    bounty = nil,
    autoTrade = true,
  },
  history = {
    rides = 0,
    summons = 0,
  },
  stats = {
    ignoredVigProofs = 0,
    ignoredVigFlags = 0,
    chatAdsSeen = 0,
    servicesPosts = 0,
    lastServicesPostAt = 0,
    generalPosts = 0,
    lastGeneralPostAt = 0,
    wuberLiveChannel = {},
    driverLog = {
      all = { r = 0, g = 0, s = 0, by = {} },
      days = {},
    },
  },
  ui = {
    minimapAngle = 220,
    point = "CENTER",
    x = 0,
    y = 0,
    activeTab = "ride",
    showMinimap = true,
    showMapPins = true,
    mapIconSize = "large",
    testMode = false,
    scaleMain = 1,
    scaleDriver = 1,
    scaleRider = 1,
  },
}

function OS.ClampScale(val)
  local n = optNum(val)
  if not n then return 1 end
  return max(0.2, min(2, floor(n * 100 + 0.5) / 100))
end

function OS.ClampTipPct(val)
  local n = optNum(val)
  if n == nil then return 20 end
  return max(5, min(500, floor(n + 0.5)))
end

local validateDriverSettings

local function clampUIScales(ui)
  if isTable(ui) then
    local clamp = OS.ClampScale
    ui.scaleMain = clamp(ui.scaleMain)
    ui.scaleDriver = clamp(ui.scaleDriver)
    ui.scaleRider = clamp(ui.scaleRider)
  end
end

local function cleanRiderThanks(rider)
  if isTable(rider) then
    rider.thanksText = cleanTpl(rider.thanksText, 180, OS.DEFAULTS.rider.thanksText)
  end
end

local function migrateDBToV2(db)
  if not isTable(db) then return db end
  db._osDefaultsApplied = nil
  if floor(num(db.schemaVersion, 1)) < 2 then
    db.version, db.schemaVersion = OS.VERSION, 2
    if isTable(db.ui) and db.ui.activeTab == "fairness" then
      db.ui.activeTab = "ride"
    end
    if not isTable(db.blocklist) then
      db.blocklist = {}
    end
    if isTable(db.rider) then
      local now = OS.Epoch()
      if isTable(db.rider.hidden) then
        local backup = isTable(db.rider._hiddenBackupV1) and db.rider._hiddenBackupV1 or {}
        for name, flag in pairs(db.rider.hidden) do
          if flag then
            backup[name] = flag
            local key = OS.Key(name)
            if key ~= "" and not isTable(db.blocklist[key]) then
              db.blocklist[key] = { name = tostring(name), role = "driver", note = "", ts = now }
            end
          end
        end
        db.rider._hiddenBackupV1, db.rider.hidden = backup, {}
      end
      if isTable(db.rider.letDown) then
        for key, val in pairs(db.rider.letDown) do
          if val == true then
            db.rider.letDown[key] = now
          elseif not isNum(val) then
            db.rider.letDown[key] = nil
          end
        end
      end
    end
  else
    db.version = OS.VERSION
  end

  local rider = db.rider
  if isTable(rider) then
    if not isTable(rider.freeCooldown) then
      rider.freeCooldown = {}
    end
    local letDown = rider.letDown
    if isTable(letDown) then
      local now = OS.Epoch()
      for key, ts in pairs(letDown) do
        if not isNum(ts) or ts ~= ts or (now - ts) > 86400 then
          letDown[key] = nil
        end
      end
    end
    cleanRiderThanks(rider)
  end

  local drv = db.driver
  if isTable(drv) then
    if drv.minShards ~= nil then
      drv.minShards = max(0, floor(num(drv.minShards, 1)))
    end
    if drv.adCooldown ~= nil then
      drv.adCooldown = max(300, min(1800, floor(num(drv.adCooldown, 900))))
    end
    validateDriverSettings(drv)
  end

  clampUIScales(db.ui)
  if isTable(db.blocklist) then
    for key, entry in pairs(db.blocklist) do
      if not isTable(entry) then
        db.blocklist[key] = nil
      end
    end
  end
  return db
end

-- Ordered field table shared between EnsureDB's fast-path check and stage-2
-- driver settings validation:
--   1..4  non-empty templates (<= 180 B)
--   5..8  optional/empty-allowed templates (whisperKeyword <= 20, inviteText <= 180, partyText <= 160, note <= 48)
--   9..12 booleans (9 & 12 default true; 10 & 11 default false)
--   13..15 non-negative integers (tipThresholdPct <= 500; prices <= 2147483647)
local DRIVER_VALIDATED_KEYS = {
  "adText",
  "whisperBackText",
  "thanksText",
  "tipThanksText",
  "whisperKeyword",
  "inviteText",
  "partyText",
  "note",
  "warlockEnabled",
  "mageScrollEnabled",
  "aggressiveWhispers",
  "autoTrade",
  "tipThresholdPct",
  "price",
  "mageScrollPrice",
}

local function isDriverConfigValid(drv, rider)
  if not (notSecret(drv.dest) and isString(drv.dest)) then return end
  if not (notSecret(drv.inviteWhisperEnabled) and type(drv.inviteWhisperEnabled) == "boolean") then return end
  if not (notSecret(drv.tipThanksEnabled) and type(drv.tipThanksEnabled) == "boolean") then return end
  for idx = 0, 15 do
    local val
    if idx == 0 then
      val = rider.thanksText
    else
      val = drv[DRIVER_VALIDATED_KEYS[idx]]
    end
    if idx > 12 then
      local lo = idx == 13 and 5 or 0
      local hi = idx == 13 and 500 or 2147483647
      if not (notSecret(val) and isNum(val) and val >= lo and val <= hi and floor(val) == val) then
        return
      end
    elseif idx > 8 then
      if not (notSecret(val) and type(val) == "boolean") then
        return
      end
    else
      local limit = idx == 5 and 20 or idx == 7 and 160 or idx == 8 and 48 or 180
      if not (notSecret(val) and isString(val) and #val <= limit
        and (idx > 4 or val ~= "")
        and sbyte(val, 1) ~= 32 and sbyte(val, #val) ~= 32
        and not val:find("  ", 1, true)
        and not val:find("[%c~|]")) then
        return
      end
    end
  end
  return true
end

function OS.EnsureDB()
  local db = _G.OpenSummonDB
  if not isTable(db) then
    db = {}
    _G.OpenSummonDB = db
  end
  local drv, ui, stats = db.driver, db.ui, db.stats
  if OS.db == db
    and notSecret(db._osDefaultsApplied) and db._osDefaultsApplied == true
    and notSecret(db.schemaVersion) and db.schemaVersion == 2
    and notSecret(db.version) and db.version == OS.VERSION
    and isTable(drv) and isTable(db.rider) and isTable(db.rider.freeCooldown)
    and isTable(stats) and isTable(stats.driverLog)
    and isTable(stats.driverLog.all) and isTable(stats.driverLog.all.by)
    and isTable(stats.driverLog.days)
    and isTable(ui) and isTable(db.blocklist)
    and isTable(db.adapters) and isTable(db.history)
    and isDriverConfigValid(drv, db.rider) then
    drv.hudLayout = (notSecret(drv.hudLayout) and drv.hudLayout == "split") and "split" or "allinone"
    return db
  end

  if floor(num(db.schemaVersion, 1)) < 2 and next(db) ~= nil then
    migrateDBToV2(db)
  end
  mergeDefaults(db, OS.DEFAULTS)
  if isTable(db.adapters) then
    db.adapters.muber = nil
  end
  clampUIScales(db.ui)
  validateDriverSettings(db.driver)
  cleanRiderThanks(db.rider)
  db.version = OS.VERSION
  db._osDefaultsApplied = true
  OS.db = db
  return db
end

-- ==== History, Chat Output & Peer Version Notices ====

do
  local function bumpHistory(field)
    if OS.IsTestMode() then return 0 end
    OS.EnsureDB()
    local hist = OS.db.history
    if not isTable(hist) then
      hist = { rides = 0, summons = 0 }
      OS.db.history = hist
    end
    hist[field] = floor(num(hist[field], 0)) + 1
    return hist[field]
  end

  function OS.RecordRide() return bumpHistory("rides") end
  function OS.RecordSummon() return bumpHistory("summons") end
end

function OS.Print(msg)
  local line = "|cff38bdf8" .. OS.DISPLAY_NAME .. "|r: " .. toStr(msg, "")
  if isTable(DEFAULT_CHAT_FRAME) and isFunc(DEFAULT_CHAT_FRAME.AddMessage) then
    DEFAULT_CHAT_FRAME:AddMessage(line)
  elseif isFunc(print) then
    print(line)
  end
end

do
  local peerVersions, peerVersionCount, notifiedNewer = {}, 0, false

  local function parseSemver(verStr)
    if isSecret(verStr) or not isString(verStr) or #verStr > 16 then return nil end
    local maj, minor, pat = verStr:match("^(%d+)%.(%d+)%.(%d+)$")
    maj, minor, pat = tonumber(maj), tonumber(minor), tonumber(pat)
    if not maj or not minor or not pat or maj > 99 or minor > 99 or pat > 999 then
      return nil
    end
    return maj * 1000000 + minor * 1000 + pat, maj .. "." .. minor .. "." .. pat
  end

  function OS.NotePeerVersion(verStr, peerKey)
    if notifiedNewer or isSecret(peerKey) or not isString(peerKey) or peerKey == "" then
      return false
    end
    local myVer = parseSemver(OS.VERSION)
    local peerVer, normVer = parseSemver(verStr)
    if not myVer or not peerVer or peerVer <= myVer then return false end
    local peers = peerVersions[normVer]
    if not peers then
      if peerVersionCount >= 16 then return false end
      peers = {}
      peerVersions[normVer] = peers
      peerVersionCount = peerVersionCount + 1
    end
    peers[peerKey] = true
    local count = 0
    for _ in pairs(peers) do count = count + 1 end
    if count >= 2 then
      notifiedNewer, peerVersions, peerVersionCount = true, {}, 0
      OS.Print("|cffffd100A newer version (v" .. normVer .. ") is available on CurseForge (you have v" .. OS.VERSION .. ").|r")
      return true
    end
    return false
  end
end

-- ==== IIFE 4: WoW Event Frame, Timers & Channel Outbox ====

;(function()
  local tremove = table.remove
  local eventHandlers, eventFrame = {}, nil
  if isFunc(CreateFrame) then
    eventFrame = CreateFrame("Frame", "OpenSummonEventFrame")
    eventFrame:SetScript("OnEvent", function(_, ev, ...)
      local list = eventHandlers[ev]
      if list then
        for idx = 1, #list do
          safeCall(list[idx], ev, ...)
        end
      end
    end)
  end

  function OS.RegisterEvent(wowEvent, fn)
    if not isFunc(fn) then return end
    local list = eventHandlers[wowEvent]
    if not list then
      list = {}
      eventHandlers[wowEvent] = list
      if eventFrame and isFunc(eventFrame.RegisterEvent) then
        pcall(eventFrame.RegisterEvent, eventFrame, wowEvent)
      end
    end
    list[#list + 1] = fn
  end

  function OS.FireWowEvent(wowEvent, ...)
    local list = eventHandlers[wowEvent]
    if list then
      for idx = 1, #list do
        safeCall(list[idx], wowEvent, ...)
      end
    end
  end

  local tickers, afterTimers = {}, {}

  function OS.Every(interval, fn)
    if not isFunc(fn) then return nil end
    local entry = { interval = interval or 5, fn = fn, last = OS.Now() }
    tickers[#tickers + 1] = entry
    if isTable(C_Timer) and isFunc(C_Timer.NewTicker) then
      pcall(C_Timer.NewTicker, entry.interval, function() safeCall(fn) end)
    end
    return entry
  end

  function OS.After(delay, fn)
    if not isFunc(fn) then return nil end
    local wait = max(0, num(delay, 0))
    local handle = { due = OS.Now() + wait, fn = fn, fired = false, cancelled = false }
    function handle.Cancel()
      handle.cancelled = true
    end
    local function runOnce()
      if not handle.fired and not handle.cancelled then
        handle.fired = true
        safeCall(handle.fn)
      end
    end
    handle._run = runOnce
    if isTable(C_Timer) and isFunc(C_Timer.After) and pcall(C_Timer.After, wait, runOnce) then
      return handle
    end
    if #afterTimers >= 64 then
      local live = {}
      for idx = 1, #afterTimers do
        local item = afterTimers[idx]
        if not item.fired and not item.cancelled then
          live[#live + 1] = item
        end
      end
      afterTimers = live
    end
    afterTimers[#afterTimers + 1] = handle
    return handle
  end

  function OS.RunTickers()
    local now = OS.Now()
    for idx = 1, #tickers do
      local entry = tickers[idx]
      if now - entry.last >= entry.interval then
        entry.last = now
        safeCall(entry.fn)
      end
    end
    if #afterTimers > 0 then
      local due, pending = {}, {}
      for idx = 1, #afterTimers do
        local item = afterTimers[idx]
        if not item.fired and not item.cancelled then
          if now >= item.due then
            due[#due + 1] = item
          else
            pending[#pending + 1] = item
          end
        end
      end
      afterTimers = pending
      for idx = 1, #due do
        due[idx]._run()
      end
    end
  end

  local outbox = { BURST = 6, RATE = 1, MAX_QUEUE = 40 }
  OS.ChannelOutbox = outbox

  local tokens, lastRefill, backoffUntil = outbox.BURST, OS.Now(), 0
  local queue, byKey, drainScheduled = {}, {}, false

  local function refillTokens()
    local now = OS.Now()
    if now > lastRefill then
      tokens = min(outbox.BURST, tokens + (now - lastRefill) * outbox.RATE)
      lastRefill = now
    end
  end

  local function onDrainTimer()
    drainScheduled = false
    outbox.Drain()
  end

  local function scheduleDrain(delay)
    if not drainScheduled then
      drainScheduled = true
      OS.After(max(0.25, num(delay, 1)), onDrainTimer)
    end
  end

  local function popHead(item)
    tremove(queue, 1)
    byKey[item.key] = nil
  end

  function outbox.Drain()
    local now = OS.Now()
    if #queue == 0 then return 0 end
    if now < backoffUntil then
      scheduleDrain(backoffUntil - now)
      return 0
    end
    refillTokens()
    local sent = 0
    while #queue > 0 and tokens >= 1 do
      local item = queue[1]
      if item.adapterId and item.kind ~= "X"
        and not (OS.AdapterHost and OS.AdapterHost.IsEnabled(item.adapterId)) then
        popHead(item)
      elseif not OS.IsTestMode() and OS.IsRestricted() then
        scheduleDrain(1)
        break
      else
        local target, ok, reason = item.target, false, nil
        if item.chatType == "CHANNEL" and item.channelName and not OS.IsTestMode() then
          target = OS.GetChannelIdByName(item.channelName)
          if target <= 0 then reason = "left" end
        end
        if not reason then
          ok, reason = OS.SendAddonMsg(item.prefix, item.msg, item.chatType, target)
        end
        if ok then
          popHead(item)
          tokens = max(0, tokens - 1)
          sent = sent + 1
          if isFunc(item.onSent) then safeCall(item.onSent) end
        elseif reason == "throttle" then
          if item.chatType == "CHANNEL" then
            if (item.kind == "X" and (item.retries or 0) < 2)
              or ((item.kind == "D" or item.kind == "Q") and (item.retries or 0) < 1) then
              item.retries = (item.retries or 0) + 1
            else
              popHead(item)
            end
          end
          local ts = OS.Now()
          tokens, backoffUntil, lastRefill = 0, ts + 2, ts + 1
          scheduleDrain(2)
          break
        elseif reason == "restricted" then
          scheduleDrain(1)
          break
        elseif reason == "invalid_channel" then
          popHead(item)
          if isFunc(item.onInvalidChan) then
            safeCall(item.onInvalidChan, item.channelName)
          end
        else
          popHead(item)
        end
      end
    end
    if #queue > 0 and tokens < 1 then
      scheduleDrain((1 - tokens) / outbox.RATE)
    end
    return sent
  end

  function outbox.Enqueue(prefix, kind, msg, chatType, target, channelName, optsOrAdapterId, onInvalidChanArg)
    local payload = toStr(msg, "")
    if #payload == 0 or #payload > 255 then return false, "length" end
    local adapterId, onInvalidChan, coalesceKey, onSent
    if isTable(optsOrAdapterId) then
      adapterId = optsOrAdapterId.adapterId
      onInvalidChan = optsOrAdapterId.onInvalidChan
      coalesceKey = optsOrAdapterId.coalesceKey
      onSent = optsOrAdapterId.onSent
    else
      if isString(optsOrAdapterId) and optsOrAdapterId ~= "" then
        adapterId = optsOrAdapterId
      end
      if isFunc(onInvalidChanArg) then
        onInvalidChan = onInvalidChanArg
      end
    end

    local pfx, knd = toStr(prefix, ""), toStr(kind, "")
    local chanName = (isString(channelName) and channelName ~= "") and channelName or nil
    local ctype = toStr(chatType, "CHANNEL"):upper()
    local scope = pfx .. ":" .. ctype .. ":" .. ((ctype == "CHANNEL" and chanName) or toStr(target, "")):lower() .. ":"

    -- Preempt opposing open/close shift beacons ("D" vs "X") on the same channel.
    if knd == "D" or knd == "X" then
      local oppKey = scope .. (knd == "D" and "X" or "D")
      local opp = byKey[oppKey]
      if opp then
        byKey[oppKey] = nil
        for idx = #queue, 1, -1 do
          if queue[idx] == opp then
            tremove(queue, idx)
            break
          end
        end
      end
    end

    local qKey
    if isString(coalesceKey) and coalesceKey ~= "" then
      qKey = scope .. coalesceKey
    elseif knd == "W" then
      qKey = scope .. "W:" .. (payload:match("^W~[^~]*~([^~]*)") or ""):lower()
    else
      qKey = scope .. knd
    end

    local existing = byKey[qKey]
    if existing then
      existing.kind = kind
      existing.msg = payload
      existing.chatType = ctype
      existing.target = target
      existing.channelName = chanName
      existing.adapterId = adapterId
      existing.onInvalidChan = onInvalidChan
      existing.onSent = onSent
      existing.retries = nil
      for idx = 1, #queue do
        if queue[idx] == existing then
          tremove(queue, idx)
          break
        end
      end
      queue[#queue + 1] = existing
    else
      if #queue >= outbox.MAX_QUEUE then
        local dropped = tremove(queue, 1)
        if dropped then byKey[dropped.key] = nil end
      end
      local entry = {
        key = qKey,
        prefix = prefix,
        kind = kind,
        msg = payload,
        chatType = ctype,
        target = target,
        channelName = chanName,
        adapterId = adapterId,
        onInvalidChan = onInvalidChan,
        onSent = onSent,
      }
      queue[#queue + 1] = entry
      byKey[qKey] = entry
    end
    return true, outbox.Drain()
  end

  function outbox.FlushCloseNow()
    if #queue == 0 or (not OS.IsTestMode() and OS.IsRestricted()) then return 0 end
    local sent, idx = 0, 1
    while idx <= #queue do
      local item = queue[idx]
      if item and item.kind == "X" then
        tremove(queue, idx)
        if item.key and byKey[item.key] == item then
          byKey[item.key] = nil
        end
        local target = item.target
        if item.chatType == "CHANNEL" and item.channelName and not OS.IsTestMode() then
          target = OS.GetChannelIdByName(item.channelName)
        end
        if (target == nil or type(target) ~= "number" or target > 0)
          and OS.SendAddonMsg(item.prefix, item.msg, item.chatType, target) then
          sent = sent + 1
          if isFunc(item.onSent) then safeCall(item.onSent) end
        end
      else
        idx = idx + 1
      end
    end
    return sent
  end

  local function removeWhere(pred)
    local removed = 0
    for idx = #queue, 1, -1 do
      local item = queue[idx]
      if item and pred(item) then
        tremove(queue, idx)
        if item.key then byKey[item.key] = nil end
        removed = removed + 1
      end
    end
    return removed
  end

  function outbox.PurgeAdapter(adapterId)
    return adapterId and removeWhere(function(item) return item.adapterId == adapterId end) or 0
  end

  local function isShiftBeacon(item)
    return item.kind == "D" or (isString(item.msg) and item.msg:sub(1, 2) == "D~")
  end

  function outbox.DropShiftBeacons()
    return removeWhere(isShiftBeacon)
  end

  function outbox.Size() return #queue end

  function outbox.Clear()
    queue, byKey, drainScheduled = {}, {}, false
  end

  function outbox.Reset()
    outbox.Clear()
    tokens, lastRefill, backoffUntil = outbox.BURST, OS.Now(), 0
  end

  local function flushOnCombatExit()
    if OS.Driver and isFunc(OS.Driver.OnCombatExit) then
      OS.Driver.OnCombatExit()
    end
    if OS.AdapterHost and isFunc(OS.AdapterHost.FlushCombatDeferred) then
      OS.AdapterHost.FlushCombatDeferred()
    end
    outbox.Drain()
    flushPendingLeaves()
    if OS.TestMode and isFunc(OS.TestMode.FlushPendingRejoin) then
      OS.TestMode.FlushPendingRejoin()
    end
    if pendingChannelReorder then
      pushAddonChannelsBehindServer()
    end
    if OS._focusSoundPending then
      OS.SyncFocusSound()
    end
  end

  OS.Every(1, function()
    local hasPending = next(pendingChannelLeaves) ~= nil
      or (pendingChannelReorder and not OS.IsTestMode())
      or (OS.AdapterHost and isFunc(OS.AdapterHost.HasCombatDeferred) and OS.AdapterHost.HasCombatDeferred())
      or (OS.TestMode and isFunc(OS.TestMode.HasPendingRejoin) and OS.TestMode.HasPendingRejoin())
      or OS._focusSoundPending
    if (#queue > 0 or hasPending) and not OS.IsRestricted() then
      flushOnCombatExit()
    end
  end)

  OS.RegisterEvent("CHAT_MSG_CHANNEL_NOTICE", function(_, notice)
    invalidateDisabledCache()
    if isSecret(notice) then
      pendingChannelReorder = true
      return
    end
    if notice == "YOU_JOINED" or notice == "YOU_CHANGED" then
      pushAddonChannelsBehindServer()
    end
  end)

  OS.RegisterEvent("CHANNEL_UI_UPDATE", invalidateDisabledCache)
  OS.RegisterEvent("PLAYER_REGEN_ENABLED", flushOnCombatExit)
  OS.RegisterEvent("ADDON_RESTRICTION_STATE_CHANGED", function()
    if not OS.IsRestricted() then flushOnCombatExit() end
  end)
end)()

-- ==== IIFE 5: Sound Presets, Audio CVars & Focus Sound ====

;(function()
  local SOUND_PRESET_SPECS = {
    { "peon",     "Peon",         "FILE",                558147 },
    { "whisper",  "Whisper",      "TELL_MESSAGE",        3081 },
    { "ready",    "Ready Check",  "READY_CHECK",         8960 },
    { "raidwarn", "Raid Warning", "RAID_WARNING",        8959 },
    { "ping",     "Map Ping",     "MAP_PING",            3175 },
    { "angry",    "Angry Goblin", "GOBLIN_PISSED",       5960 },
    { "auction",  "Auction Bell", "AUCTION_WINDOW_OPEN", 5274 },
    { "levelup",  "Level Up",     "LEVELUP",             888 },
    { "goblin",   "Goblin",       "FILE",                550709 },
    { "gem",      "Gem",          "FILE",                567574 },
    { "none",     "None",         "NONE",                0 },
  }
  local presets = { { key = "default", label = "Default" } }
  local presetsByKey = { default = presets[1] }
  for idx = 1, #SOUND_PRESET_SPECS do
    local spec = SOUND_PRESET_SPECS[idx]
    local entry = { key = spec[1], label = spec[2], kit = spec[3], id = spec[4] }
    presets[#presets + 1] = entry
    presetsByKey[spec[1]] = entry
  end
  OS.SOUND_PRESETS = presets

  local SOUND_FIELD_BY_KIND = {
    "soundPreset",
    arrived = "soundArrived",
    cancel = "soundCancel",
  }
  local KIND_DEFAULTS = {
    invite = { kit = "IG_PLAYER_INVITE", id = 880 },
    summon = presetsByKey.ready,
    arrived = presetsByKey.gem,
    cancel = presetsByKey.angry,
  }

  -- Slot index encodes Focus Sound behavior and type:
  --   1..4  boolean enable CVars forced to 1 while active
  --   5..6  boolean enable CVars muted to 0 when focusSoundMuteOther is true
  --   7     volume CVar (Music) muted to 0 when focusSoundMuteOther is true
  --   8..10 volume CVars raised to focusSoundVolume while active
  local AUDIO_CVAR_NAMES = {
    "SoundWhenGameIsInBG", "AllSound", "SFX", "Dialog",
    "Ambience", "PetSounds",
    "Music", "Master", "Dialog", "SFX",
  }
  local AUDIO_CVARS = {}
  for idx = 1, #AUDIO_CVAR_NAMES do
    local name = AUDIO_CVAR_NAMES[idx]
    AUDIO_CVARS["Sound_" .. (idx < 7 and "Enable" .. name or name .. "Volume")] = idx
  end

  local focusActive = false

  local function normPresetKey(val)
    if notSecret(val) and isString(val) then
      local lo = val:lower()
      if presetsByKey[lo] then return lo end
    end
    return "default"
  end

  local function clampUnitVolume(val, minVal)
    local n = optNum(val)
    return n and floor(max(minVal or 0, min(1, n)) * 100 + 0.5) / 100
  end

  local function toBoolCVar(val)
    if type(val) == "boolean" then return val end
    local n = optNum(val)
    if n then return n ~= 0 end
  end

  local function normalizeSoundChannel(ch)
    local lo = notSecret(ch) and isString(ch) and ch:lower()
    return lo == "dialog" and "Dialog" or lo == "sfx" and "SFX" or "Master"
  end

  local function previewSound(presetKey, ch, kind)
    local drv = OS.db and OS.db.driver
    local kindKey = toStr(kind, ""):lower()
    drv = isTable(drv) and drv
    local chosen = presetsByKey[normPresetKey(
      presetKey == nil and drv and drv[SOUND_FIELD_BY_KIND[kindKey] or SOUND_FIELD_BY_KIND[1]] or presetKey
    )]
    chosen = chosen.kit and chosen or KIND_DEFAULTS[kindKey] or presetsByKey.peon
    if chosen.kit == "NONE" then return false end
    local chan = normalizeSoundChannel(ch == nil and drv and drv.soundChannel or ch)
    if chosen.kit == "FILE" then
      if isFunc(PlaySoundFile) then
        pcall(PlaySoundFile, chosen.id, chan)
      end
    elseif isFunc(PlaySound) then
      local kitId = isTable(SOUNDKIT) and SOUNDKIT[chosen.kit]
      pcall(PlaySound, notSecret(kitId) and isNum(kitId) and kitId or chosen.id, chan)
    end
    return true
  end

  validateDriverSettings = function(drv)
    if isTable(drv) then
      drv.soundChannel = normalizeSoundChannel(drv.soundChannel)
      drv.focusSoundVolume = clampUnitVolume(drv.focusSoundVolume, 0.1) or 1
      for _, field in pairs(SOUND_FIELD_BY_KIND) do
        drv[field] = normPresetKey(drv[field])
      end
    end
  end

  OS.NormalizeSoundChannel = normalizeSoundChannel
  OS.PreviewSound = previewSound

  function OS.PlayAlert(kind, previewOnly)
    local drv = OS.db and OS.db.driver
    if not previewOnly and not (isTable(drv) and drv.sounds) then return false end
    local played = previewSound(nil, nil, kind)
    if played and not previewOnly and drv.soundFlash ~= false and isFunc(FlashClientIcon) then
      pcall(FlashClientIcon)
    end
    return played
  end

  function OS.GetAudioCVar(name)
    local slot = notSecret(name) and isString(name) and AUDIO_CVARS[name]
    local getter = slot and (resolveMethod(C_CVar, "GetCVar") or resolveMethod(GetCVar))
    if getter then
      local ok, raw = pcall(getter, name)
      if ok and notSecret(raw) then
        if slot < 7 then return toBoolCVar(raw) end
        return clampUnitVolume(raw)
      end
    end
  end

  local function setAudioCVar(name, val, ignoreRestricted)
    local slot = notSecret(name) and isString(name) and notSecret(val) and val ~= nil and AUDIO_CVARS[name]
    if slot then
      if not ignoreRestricted and OS.IsRestricted() then
        return false, "combat"
      end
      local encoded
      if slot < 7 then
        local b = toBoolCVar(val)
        encoded = b ~= nil and (b and "1" or "0")
      else
        local v = clampUnitVolume(val)
        encoded = v and ("%.2f"):format(v)
      end
      local setter = encoded and (resolveMethod(C_CVar, "SetCVar") or resolveMethod(SetCVar))
      if setter then
        local ok, res = pcall(setter, name, encoded)
        if ok and notSecret(res) and res ~= false then return true end
      end
    end
    return false, "err"
  end

  OS.SetAudioCVar = setAudioCVar

  function OS.IsFocusSoundActive()
    return focusActive
  end

  local function syncFocusSound(forceRestore)
    forceRestore = forceRestore == true
    local db = OS.db
    local drv, stats = db and db.driver, db and db.stats
    local wantActive = not forceRestore
      and isTable(drv) and drv.focusSound == true
      and (OS.Driver and OS.Driver.state == "open" or OS.Rider and OS.Rider.active ~= nil)
      or false
    local backup = isTable(stats) and stats._focusAudioBackup
    if not (wantActive or focusActive or isTable(backup)) then
      OS._focusSoundPending = false
      return false
    end
    if (wantActive or not forceRestore) and OS.IsRestricted() then
      OS._focusSoundPending = true
      return false, "combat"
    end
    OS._focusAudioBusy = true
    if wantActive then
      if not isTable(stats) then
        stats = {}
        db.stats = stats
      end
      if not isTable(backup) then
        backup = {}
        local getter = resolveMethod(C_CVar, "GetCVar") or resolveMethod(GetCVar)
        if getter then
          for cvarName in pairs(AUDIO_CVARS) do
            local ok, raw = pcall(getter, cvarName)
            if ok and notSecret(raw) then
              local val = raw == true and "1" or raw == false and "0" or toStr(raw, "")
              if val ~= "" then backup[cvarName] = val end
            end
          end
        end
        stats._focusAudioBackup = backup
      end
      local vol = clampUnitVolume(drv.focusSoundVolume, 0.1) or 1
      local muteOther = drv.focusSoundMuteOther ~= false
      for cvarName, slot in pairs(AUDIO_CVARS) do
        local targetVal = slot < 5 and 1 or slot > 7 and vol or muteOther and 0 or backup[cvarName]
        if targetVal ~= nil then
          setAudioCVar(cvarName, targetVal)
        end
      end
    else
      if isTable(backup) then
        for cvarName, savedVal in pairs(backup) do
          setAudioCVar(cvarName, savedVal, forceRestore)
        end
      end
      if isTable(stats) then
        stats._focusAudioBackup = nil
      end
    end
    OS._focusAudioBusy = false
    focusActive = wantActive
    OS._focusSoundPending = false
    return true
  end

  OS.SyncFocusSound = syncFocusSound
  OS.On("DRIVER_CHANGED", syncFocusSound)
  OS.On("RIDER_CHANGED", syncFocusSound)
  OS.On("DB_READY", syncFocusSound)
  OS.RegisterEvent("PLAYER_LOGOUT", function() syncFocusSound(true) end)
end)()

-- ==== IIFE 6: Driver Validation Stage 2, Liminal Scroll & Driver Stats ====

;(function()
  local ceil = math.ceil
  local prevAudioValidate = validateDriverSettings

  local function nonNegInt(val)
    return max(0, floor(num(val, 0)))
  end

  validateDriverSettings = function(drv)
    if prevAudioValidate then prevAudioValidate(drv) end
    if isTable(drv) then
      local defs = OS.DEFAULTS.driver
      if drv.price ~= nil then
        drv.price = max(0, min(2147483647, floor(num(drv.price, 100000))))
      end
      drv.mageScrollPrice = min(2147483647, nonNegInt(drv.mageScrollPrice))
      local dest = drv.dest
      if dest ~= nil and (isSecret(dest) or not isString(dest)) then
        drv.dest = defs.dest
      end
      if drv.note ~= nil then
        drv.note = cleanTpl(drv.note, 48, "")
      end
      drv.adChannel = (toStr(drv.adChannel, ""):lower() == "general") and "general" or "services"
      drv.hudLayout = (notSecret(drv.hudLayout) and drv.hudLayout == "split") and "split" or "allinone"
      for idx = 9, 12 do
        local key = DRIVER_VALIDATED_KEYS[idx]
        local val = drv[key]
        if idx == 9 or idx == 12 then
          drv[key] = not notSecret(val) or val ~= false
        else
          drv[key] = notSecret(val) and val == true
        end
      end
      local words = cleanTpl(drv.aggressiveWords, 120, "")
      drv.aggressiveWords = (words ~= "" and words ~= "sum, summ, +, inv")
        and words or "sum, summ, +, +1, 1+, 1, inv"
      -- Preserve explicit "" so drivers can disable keyword auto-invites.
      if drv.whisperKeyword ~= nil then
        drv.whisperKeyword = cleanTpl(drv.whisperKeyword, 20, "")
      end
      if drv.tipThanksEnabled == nil then
        if notSecret(drv.tipThresholdPct) and drv.tipThresholdPct == 0 then
          drv.tipThanksEnabled = false
          drv.tipThresholdPct = 20
        else
          drv.tipThanksEnabled = true
        end
      else
        drv.tipThanksEnabled = not notSecret(drv.tipThanksEnabled) or drv.tipThanksEnabled ~= false
      end
      drv.tipThresholdPct = OS.ClampTipPct(drv.tipThresholdPct)
      for idx = 1, 4 do
        local key = DRIVER_VALIDATED_KEYS[idx]
        drv[key] = cleanTpl(drv[key], 180, defs[key])
      end
      if drv.inviteText ~= nil then
        drv.inviteText = cleanTpl(drv.inviteText, 180, "")
      end
      if drv.inviteWhisperEnabled == nil then
        drv.inviteWhisperEnabled = (drv.inviteText ~= nil and drv.inviteText ~= "")
      else
        drv.inviteWhisperEnabled = notSecret(drv.inviteWhisperEnabled) and drv.inviteWhisperEnabled == true
      end
      if drv.partyText ~= nil then
        drv.partyText = cleanTpl(drv.partyText, 160, "")
      end
    end
  end

  local function readCooldownRemaining(fn, itemId)
    if not isFunc(fn) then return nil end
    local ok, start, duration, enable = pcall(fn, itemId)
    if not ok or isSecret(start) or isSecret(duration) or isSecret(enable) then return nil end
    start, duration = optNum(start), optNum(duration)
    if start == nil or duration == nil then return nil end
    if start > 0 and duration > 1.5 then
      local rem = (start + duration) - OS.Now()
      return rem > 0 and ceil(rem) or 0
    end
    return 0
  end

  function OS.LiminalScrollStatus()
    local itemId = OS.LIMINAL_SCROLL_ID
    local cd = readCooldownRemaining(GetItemCooldown, itemId)
      or (isTable(C_Container) and notSecret(C_Container) and readCooldownRemaining(C_Container.GetItemCooldown, itemId))
      or (isTable(C_Item) and notSecret(C_Item) and readCooldownRemaining(C_Item.GetItemCooldown, itemId))
      or 0
    return getItemCount(itemId), cd
  end

  function OS.CanUseMageScroll()
    if OS.PlayerClassAndLevel() ~= "MAGE" then return false, "not_mage", 0 end
    if not OS.PlayerIsResting() then return false, "not_resting", 0 end
    local count, cd = OS.LiminalScrollStatus()
    if count <= 0 then return false, "no_scroll", 0 end
    if cd > 0 then return false, "scroll_cd", cd end
    return true, nil, 0
  end

  local STAT_SOURCES = { "native", "wuber", "wyft", "sumunion", "whisper", "mage" }
  local VALID_SOURCES = {}
  for idx = 1, #STAT_SOURCES do
    VALID_SOURCES[STAT_SOURCES[idx]] = true
  end

  local function normSource(src)
    if notSecret(src) and isString(src) then
      local lo = src:lower()
      if VALID_SOURCES[lo] then return lo end
    end
    return "native"
  end

  local function currentDay()
    local dayNum = floor(OS.Epoch() / 86400)
    return dayNum, tostring(dayNum)
  end

  local function flushDriverTimer()
    if isTable(OS.Driver) and isFunc(OS.Driver.FlushStatsTime) then
      pcall(OS.Driver.FlushStatsTime)
    end
  end

  local function ensureDayBucket(bucket)
    if not isTable(bucket) then bucket = {} end
    bucket.r = nonNegInt(bucket.r)
    bucket.g = nonNegInt(bucket.g)
    bucket.s = nonNegInt(bucket.s)
    if not isTable(bucket.by) then bucket.by = {} end
    return bucket
  end

  local function ensureDriverLog()
    OS.EnsureDB()
    local stats = OS.db.stats
    if not isTable(stats) then
      stats = {}
      OS.db.stats = stats
    end
    local log = stats.driverLog
    if not isTable(log) then
      log = {}
      stats.driverLog = log
    end
    log.all = ensureDayBucket(log.all)
    log.days = isTable(log.days) and log.days or {}
    log.imported = isTable(log.imported) and log.imported or {}
    return log
  end

  local function pruneOldDays(daysMap, todayDay)
    local cutoff = todayDay - 30
    for dayKey in pairs(daysMap) do
      local dayNum = optNum(dayKey)
      if dayNum == nil or dayNum < cutoff then
        daysMap[dayKey] = nil
      end
    end
  end

  local function addRideToBucket(bucket, copper, source, tipOnly)
    local ridesDelta = tipOnly and 0 or 1
    bucket.r = bucket.r + ridesDelta
    bucket.g = bucket.g + copper
    local sub = bucket.by[source]
    if isSecret(sub) or not isTable(sub) then
      sub = { r = 0, g = 0 }
      bucket.by[source] = sub
    end
    sub.r = nonNegInt(sub.r) + ridesDelta
    sub.g = nonNegInt(sub.g) + copper
  end

  local function ymdToEpochDay(year, month, day)
    if month <= 2 then
      year, month = year - 1, month + 9
    else
      month = month - 3
    end
    local era = floor(year / 400)
    local yoe = year - era * 400
    return era * 146097 + yoe * 365 + floor(yoe / 4) - floor(yoe / 100) + floor((153 * month + 2) / 5) + day - 719469
  end

  local function addImportedBucket(agg, srcBucket, source)
    if isTable(srcBucket) then
      local r, g, s = nonNegInt(srcBucket.r), nonNegInt(srcBucket.g), nonNegInt(srcBucket.s)
      agg.rides = agg.rides + r
      agg.gold = agg.gold + g
      agg.secs = agg.secs + s
      local sub = agg.by[source]
      if sub then
        sub.r = sub.r + r
        sub.g = sub.g + g
      end
    end
  end

  local function rollDayBuckets(daysMap, todayDay, adder, todayAgg, d7Agg, d30Agg, extraArg)
    for dayKey, entry in pairs(daysMap) do
      local dayNum = optNum(dayKey)
      if dayNum and isTable(entry) and dayNum <= todayDay then
        if dayNum == todayDay then adder(todayAgg, entry, extraArg) end
        if dayNum >= todayDay - 6 then adder(d7Agg, entry, extraArg) end
        if dayNum >= todayDay - 29 then adder(d30Agg, entry, extraArg) end
      end
    end
  end

  local function addRawDayTotals(dst, src)
    dst.r = dst.r + src.r
    dst.g = dst.g + src.g
    dst.s = dst.s + src.s
  end

  function OS.ScanImportStats(src)
    local srcKey = toStr(src, ""):lower()
    if srcKey ~= "wuber" and srcKey ~= "wyft" then return nil end
    local isWuber = srcKey == "wuber"
    local label = isWuber and "Wuber" or "Wyft"
    local extDB = isWuber and _G.WuberDB or _G.WyftDB
    local extObj = isWuber and _G.Wuber or _G.Wyft
    extDB = isTable(extDB) and extDB or ((isTable(extObj) and isTable(extObj.db)) and extObj.db or nil)

    local loaded = extDB ~= nil or isAddonLoaded(label)
    local drive = isTable(extDB) and isTable(extDB.drive) and extDB.drive
    local extStats = drive and isTable(drive.stats) and drive.stats
    local extLog = drive and isTable(drive.log) and drive.log
    local resetInfo = extLog and isTable(extLog.earningsReset) and extLog.earningsReset
    local resetRidesN = resetInfo and optNum(resetInfo.ridesN)
    local resetAt = resetInfo and optNum(resetInfo.at)
    local todayDay = currentDay()
    local days, logRides, logCopper, totalSecs = {}, 0, 0, 0

    local function getDay(dayNum)
      local dk = tostring(dayNum)
      local entry = days[dk] or { r = 0, g = 0, s = 0 }
      days[dk] = entry
      return entry
    end

    if extLog and isTable(extLog.rides) then
      for idx = 1, #extLog.rides do
        local tsRaw, copperRaw, rest = toStr(extLog.rides[idx], ""):match("^(%d+),(%d+),(.*)$")
        local ts = optNum(tsRaw)
        if ts then
          local col, col5 = 0, nil
          for field in (rest .. ","):gmatch("([^,]*),") do
            col = col + 1
            if col == 5 then
              col5 = field
              break
            end
          end
          local rideCnt = col5 == "0" and 0 or 1
          local copper = nonNegInt(copperRaw)
          if (resetRidesN and idx <= resetRidesN) or (not resetRidesN and resetAt and ts <= resetAt) then
            copper = 0
          end
          logRides = logRides + rideCnt
          logCopper = logCopper + copper
          local dayNum = floor(ts / 86400)
          if dayNum >= todayDay - 30 and dayNum <= todayDay then
            local bucket = getDay(dayNum)
            bucket.r = bucket.r + rideCnt
            bucket.g = bucket.g + copper
          end
        end
      end
    end

    if extLog and isTable(extLog.open) then
      for hourKey, mins in pairs(extLog.open) do
        local y, mo, d = toStr(hourKey, ""):match("^(%d%d%d%d)(%d%d)(%d%d)%d%d$")
        local secs = min(3600, nonNegInt(mins) * 60)
        if y and secs > 0 then
          local dayNum = ymdToEpochDay(optNum(y), optNum(mo), optNum(d))
          if dayNum == todayDay + 1 then dayNum = todayDay end
          if dayNum <= todayDay then
            totalSecs = totalSecs + secs
            if dayNum >= todayDay - 30 then
              local bucket = getDay(dayNum)
              bucket.s = bucket.s + secs
            end
          end
        end
      end
    end

    local allRides = max(logRides, nonNegInt(extStats and extStats.rides))
    local allCopper = max(logCopper, nonNegInt(extStats and extStats.copper))
    local todayTot = { r = 0, g = 0, s = 0 }
    local d7Tot = { r = 0, g = 0, s = 0 }
    local d30Tot = { r = 0, g = 0, s = 0 }
    rollDayBuckets(days, todayDay, addRawDayTotals, todayTot, d7Tot, d30Tot)
    local prev = ensureDriverLog().imported[srcKey]

    return {
      source = srcKey,
      label = label,
      loaded = loaded,
      found = allRides > 0 or allCopper > 0 or totalSecs > 0,
      alreadyImported = isTable(prev),
      prevAt = isTable(prev) and prev.at,
      all = { r = allRides, g = allCopper, s = totalSecs },
      today = todayTot,
      d7 = d7Tot,
      d30 = d30Tot,
      days = days,
    }
  end

  function OS.ListImportSources()
    return { OS.ScanImportStats("wuber"), OS.ScanImportStats("wyft") }
  end

  function OS.ApplyImportedStats(src)
    if OS.IsTestMode() then return false, "test_mode" end
    local scan = OS.ScanImportStats(src)
    if not scan or not scan.loaded then return false, "not_loaded" end
    if not scan.found then return false, "empty" end
    ensureDriverLog().imported[scan.source] = {
      at = OS.Epoch(),
      all = { r = scan.all.r, g = scan.all.g, s = scan.all.s },
      days = scan.days,
    }
    OS.Emit("DRIVER_CHANGED")
    return true, scan
  end

  function OS.RecordDriverRide(copper, source, tipOnly)
    if OS.IsTestMode() then return 0 end
    local isTipOnly = not isSecret(tipOnly) and tipOnly == true
    local amt = nonNegInt(copper)
    local srcKey = normSource(source)
    if isTipOnly and amt <= 0 then return 0 end
    if not isTipOnly then OS.RecordSummon() end
    local log = ensureDriverLog()
    local todayDay, todayKey = currentDay()
    local dayBucket = ensureDayBucket(log.days[todayKey])
    log.days[todayKey] = dayBucket
    addRideToBucket(log.all, amt, srcKey, isTipOnly)
    addRideToBucket(dayBucket, amt, srcKey, isTipOnly)
    pruneOldDays(log.days, todayDay)
    return log.all.r
  end

  function OS.RecordDriverTime(secs)
    if OS.IsTestMode() then return 0 end
    local clamped = min(3600, nonNegInt(secs))
    if clamped <= 0 then return 0 end
    local log = ensureDriverLog()
    local todayDay, todayKey = currentDay()
    local dayBucket = ensureDayBucket(log.days[todayKey])
    log.days[todayKey] = dayBucket
    log.all.s = log.all.s + clamped
    dayBucket.s = dayBucket.s + clamped
    pruneOldDays(log.days, todayDay)
    return log.all.s
  end

  local function newAggWindow()
    local by = {}
    for idx = 1, #STAT_SOURCES do
      by[STAT_SOURCES[idx]] = { r = 0, g = 0 }
    end
    return { rides = 0, gold = 0, secs = 0, by = by }
  end

  local function addNativeBucket(agg, srcBucket)
    if not isTable(srcBucket) then return end
    agg.rides = agg.rides + nonNegInt(srcBucket.r)
    agg.gold = agg.gold + nonNegInt(srcBucket.g)
    agg.secs = agg.secs + nonNegInt(srcBucket.s)
    if isTable(srcBucket.by) then
      for srcKey, sub in pairs(srcBucket.by) do
        if isTable(sub) then
          local dst = agg.by[normSource(srcKey)]
          dst.r = dst.r + nonNegInt(sub.r)
          dst.g = dst.g + nonNegInt(sub.g)
        end
      end
    end
  end

  local function finalizeWindow(agg)
    agg.avgPerHour = agg.secs >= 60 and floor(agg.gold * 3600 / agg.secs) or nil
    return agg
  end

  function OS.GetDriverStats()
    flushDriverTimer()
    local log = ensureDriverLog()
    local todayDay = currentDay()
    pruneOldDays(log.days, todayDay)
    local todayAgg, d7Agg, d30Agg, allAgg = newAggWindow(), newAggWindow(), newAggWindow(), newAggWindow()
    addNativeBucket(allAgg, log.all)
    rollDayBuckets(log.days, todayDay, addNativeBucket, todayAgg, d7Agg, d30Agg)
    if isTable(log.imported) then
      for srcKey, imp in pairs(log.imported) do
        if (srcKey == "wuber" or srcKey == "wyft") and isTable(imp) then
          if isTable(imp.all) then addImportedBucket(allAgg, imp.all, srcKey) end
          if isTable(imp.days) then
            pruneOldDays(imp.days, todayDay)
            rollDayBuckets(imp.days, todayDay, addImportedBucket, todayAgg, d7Agg, d30Agg, srcKey)
          end
        end
      end
    end
    return {
      today = finalizeWindow(todayAgg),
      d7 = finalizeWindow(d7Agg),
      d30 = finalizeWindow(d30Agg),
      all = finalizeWindow(allAgg),
    }
  end

  function OS.ResetDriverStats()
    flushDriverTimer()
    OS.EnsureDB()
    local stats = OS.db.stats
    if not isTable(stats) then
      stats = {}
      OS.db.stats = stats
    end
    stats.driverLog = { all = { r = 0, g = 0, s = 0, by = {} }, days = {}, imported = {} }
    if isTable(OS.Driver) and OS.Driver.state == "open" and OS.Driver._openSince ~= nil then
      OS.Driver._openSince = OS.Now()
    end
    OS.Emit("DRIVER_CHANGED")
  end
end)()

-- ==== Auto-Trade Guard ====

do
  local inTradeCall, tradeBlocked, tradeGuardAt = false, false, 0

  function OS.IsAutoTradeBlocked() return tradeBlocked == true end

  function OS.ResetAutoTradeBlocked()
    tradeBlocked, inTradeCall, tradeGuardAt = false, false, 0
  end

  function OS.ClearAutoTradeGuard()
    tradeGuardAt = 0
  end

  local function onActionBlocked(_, addon, funcName)
    if inTradeCall then
      tradeBlocked = true
      return
    end
    local src, now = toStr(addon, ""), OS.Now()
    if (src == OS.NAME or src == "" or src == "UNKNOWN" or isSecret(addon))
      and toStr(funcName, ""):find("InitiateTrade", 1, true)
      and tradeGuardAt > 0 and now >= tradeGuardAt and (now - tradeGuardAt) <= 0.5 then
      tradeBlocked = true
    end
  end

  OS.RegisterEvent("ADDON_ACTION_BLOCKED", onActionBlocked)
  OS.RegisterEvent("ADDON_ACTION_FORBIDDEN", onActionBlocked)

  function OS.SafeInitiateTrade(target, enableGuard)
    if isSecret(target) or not isString(target) or target == ""
      or OS.IsRestricted() or OS.PlayerIsDead() or OS.PlayerOnTaxi() then
      return false, "restricted"
    end
    if enableGuard and tradeBlocked then return false, "blocked" end
    if isFunc(UnitIsDeadOrGhost) then
      local ok, dead = pcall(UnitIsDeadOrGhost, target)
      if not ok or isSecret(dead) or dead then return false, "target_dead" end
    end
    if isFunc(CheckInteractDistance) then
      local ok, inRange = pcall(CheckInteractDistance, target, 2)
      if not ok or isSecret(inRange) or not inRange then return false, "out_of_range" end
    end
    if not isFunc(InitiateTrade) then return false, "unavailable" end
    if enableGuard then
      inTradeCall, tradeGuardAt = true, OS.Now()
    else
      tradeGuardAt = 0
    end
    local ok = pcall(InitiateTrade, target)
    local wasBlocked = enableGuard and tradeBlocked
    inTradeCall = false
    if wasBlocked then return false, "blocked" end
    if not ok then return false, "trade_failed" end
    return true
  end
end

-- ==== Default DB Bootstrap & Lifecycle Events ====

OS.db = {}
mergeDefaults(OS.db, OS.DEFAULTS)

OS.RegisterEvent("ADDON_LOADED", function(_, addon)
  if toStr(addon, "") == OS.NAME then
    if not isTable(_G.OpenSummonDB) then
      _G.OpenSummonDB = {}
    end
    migrateDBToV2(_G.OpenSummonDB)
    OS.EnsureDB()
    OS.Emit("DB_READY", OS.db)
  end
end)

OS.RegisterEvent("PLAYER_LOGIN", function()
  OS.EnsureDB()
  installChatFilters()
  OS.After(0.5, pushAddonChannelsBehindServer)
end)

OS.RegisterEvent("PLAYER_ENTERING_WORLD", function()
  OS.After(0.5, pushAddonChannelsBehindServer)
end)
