local _, OS = ...

-- ==== Module Setup & Catalog Constructor ====

local Places = {}
local EMPTY_ALIASES = {}

OS.Places = Places

-- Keep constructor named P with a 5-arg signature so fairness_audit.py can
-- verify alias uniqueness across CATALOG. The faction argument is audit-only
-- metadata and intentionally omitted from runtime place entries.
local function P(key, name, kind, _faction, zone, aliases)
  return {
    key = key,
    name = name,
    kind = kind,
    zone = zone,
    aliases = aliases or EMPTY_ALIASES,
  }
end

-- ==== Place Catalog (Audit-Checked Layout: column-0 closing '}') ====

local CATALOG = {
  -- Capitals
  P("orgrimmar", "Orgrimmar", "capital", "H", "Durotar", { "org", "og" }),
  P("undercity", "Undercity", "capital", "H", "Tirisfal Glades", { "uc" }),
  P("thunder bluff", "Thunder Bluff", "capital", "H", "Mulgore", { "tb" }),
  P("stormwind", "Stormwind", "capital", "A", "Elwynn Forest", { "sw", "stormwind city" }),
  P("ironforge", "Ironforge", "capital", "A", "Dun Morogh", { "iron forge" }),
  P("darnassus", "Darnassus", "capital", "A", "Teldrassil", { "darn" }),

  -- Neutral Towns
  P("booty bay", "Booty Bay", "town", "N", "Stranglethorn Vale", { "bb" }),
  P("gadgetzan", "Gadgetzan", "town", "N", "Tanaris", { "gad", "gadget", "tanaris" }),
  P("ratchet", "Ratchet", "town", "N", "The Barrens", { "ratch" }),
  P("everlook", "Everlook", "town", "N", "Winterspring", { "winterspring" }),
  P("cenarion hold", "Cenarion Hold", "town", "N", "Silithus", { "silithus" }),
  P("light's hope chapel", "Light's Hope Chapel", "town", "N", "Eastern Plaguelands", { "lhc", "lights hope" }),
  P("thorium point", "Thorium Point", "town", "N", "Searing Gorge", { "tp", "searing gorge" }),
  P("nighthaven", "Nighthaven", "town", "N", "Moonglade", { "moonglade" }),

  -- Faction Towns
  P("morgan's vigil", "Morgan's Vigil", "town", "A", "Burning Steppes"),
  P("flame crest", "Flame Crest", "town", "H", "Burning Steppes", { "fc" }),
  P("kargath", "Kargath", "town", "H", "Badlands", { "karg", "badlands" }),
  P("grom'gol", "Grom'gol", "town", "H", "Stranglethorn Vale", { "gg" }),
  P("crossroads", "Crossroads", "town", "H", "The Barrens", { "xr", "xroads" }),
  P("camp taurajo", "Camp Taurajo", "town", "H", "The Barrens", { "taurajo" }),
  P("tarren mill", "Tarren Mill", "town", "H", "Hillsbrad Foothills", { "tm" }),
  P("the sepulcher", "The Sepulcher", "town", "H", "Silverpine Forest"),
  P("hammerfall", "Hammerfall", "town", "H", "Arathi Highlands", { "hf" }),
  P("stonard", "Stonard", "town", "H", "Swamp of Sorrows", { "swamp of sorrows" }),
  P("revantusk village", "Revantusk Village", "town", "H", "The Hinterlands", { "revantusk" }),
  P("camp mojache", "Camp Mojache", "town", "H", "Feralas", { "mojache" }),
  P("shadowprey village", "Shadowprey Village", "town", "H", "Desolace", { "shadowprey" }),
  P("sun rock retreat", "Sun Rock Retreat", "town", "H", "Stonetalon Mountains", { "sun rock" }),
  P("freewind post", "Freewind Post", "town", "H", "Thousand Needles", { "freewind" }),
  P("brackenwall village", "Brackenwall Village", "town", "H", "Dustwallow Marsh", { "brackenwall" }),
  P("splintertree post", "Splintertree Post", "town", "H", "Ashenvale", { "splintertree" }),
  P("valormok", "Valormok", "town", "H", "Azshara", { "azshara" }),
  P("southshore", "Southshore", "town", "A", "Hillsbrad Foothills", { "ss" }),
  P("menethil harbor", "Menethil Harbor", "town", "A", "Wetlands", { "menethil", "wetlands" }),
  P("theramore", "Theramore", "town", "A", "Dustwallow Marsh", { "theramore isle" }),
  P("feathermoon stronghold", "Feathermoon Stronghold", "town", "A", "Feralas", { "feathermoon" }),
  P("refuge pointe", "Refuge Pointe", "town", "A", "Arathi Highlands", { "refuge" }),
  P("aerie peak", "Aerie Peak", "town", "A", "The Hinterlands", { "aerie" }),
  P("chillwind camp", "Chillwind Camp", "town", "A", "Western Plaguelands", { "chillwind" }),
  P("nijel's point", "Nijel's Point", "town", "A", "Desolace"),
  P("astranaar", "Astranaar", "town", "A", "Ashenvale"),
  P("auberdine", "Auberdine", "town", "A", "Darkshore", { "darkshore" }),
  P("rut'theran village", "Rut'theran Village", "town", "A", "Teldrassil", { "ruttheran" }),
  P("darkshire", "Darkshire", "town", "A", "Duskwood", { "duskwood" }),
  P("lakeshire", "Lakeshire", "town", "A", "Redridge Mountains", { "redridge", "redridge mountains" }),
  P("sentinel hill", "Sentinel Hill", "town", "A", "Westfall", { "westfall" }),
  P("thelsamar", "Thelsamar", "town", "A", "Loch Modan", { "loch modan" }),
  P("nethergarde keep", "Nethergarde Keep", "town", "A", "Blasted Lands", { "nethergarde" }),

  -- WoW Forever Towns, Zones & Instances
  P("rog'mar", "Rog'mar", "town", "H", "Riverglades", { "rog mar" }),
  P("powderfuse port", "Powderfuse Port", "town", "N", "Riverglades", { "powderfuse" }),
  P("farholde keep", "Farholde Keep", "town", "A", "Riverglades", { "farholde" }),
  P("tidegear coast", "Tidegear Coast", "town", "A", "Tidegear Coast", { "tidegear" }),
  P("krol'dok stronghold", "Krol'dok Stronghold", "dungeon", "H", "Riverglades", { "kroldok", "krol dok" }),
  P("riverglades", "Riverglades", "zone", "N", "Riverglades"),
  P("mount hyjal", "Mount Hyjal", "zone", "N", "Mount Hyjal", { "hyjal" }),
  P("shen'dralas", "Shen'dralas", "zone", "N", "Feralas"),
  P("zephras isle", "Zephras Isle", "zone", "N", "Zephras Isle", { "zephras" }),
  P("city of dalaran", "City of Dalaran", "town", "N", "Alterac Mountains", { "dalaran" }),
  P("alcaz prison", "Alcaz Prison", "dungeon", "N", "Dustwallow Marsh", { "alcaz" }),
  P("blackmaw hold", "Blackmaw Hold", "dungeon", "N", "Azshara", { "blackmaw" }),
  P("excavation site wetlands", "Excavation Site: Wetlands", "dungeon", "N", "Wetlands", { "wetlands excavation" }),
  P("ruins of lordaeron", "Ruins of Lordaeron", "dungeon", "N", "Tirisfal Glades", { "lordaeron" }),
  P("the drowned city", "The Drowned City", "dungeon", "N", "Stranglethorn Vale"),
  P("the hall of thanes", "The Hall of Thanes", "dungeon", "N", "Ironforge"),
  P("the shaper's terrace", "The Shaper's Terrace", "dungeon", "N", "Un'Goro Crater"),
  P("the barrow deeps", "The Barrow Deeps", "dungeon", "N", "Winterspring"),
  P("hyjal summit", "Hyjal Summit", "raid", "N", "Mount Hyjal"),

  -- Classic Dungeons
  P("ragefire chasm", "Ragefire Chasm", "dungeon", "H", "Orgrimmar", { "rfc" }),
  P("wailing caverns", "Wailing Caverns", "dungeon", "N", "The Barrens", { "wc" }),
  P("deadmines", "Deadmines", "dungeon", "N", "Westfall", { "vc" }),
  P("shadowfang keep", "Shadowfang Keep", "dungeon", "N", "Silverpine Forest", { "sfk" }),
  P("blackfathom deeps", "Blackfathom Deeps", "dungeon", "N", "Ashenvale", { "bfd" }),
  P("stockade", "The Stockade", "dungeon", "A", "Stormwind", { "stocks", "stockades", "stormwind stockade" }),
  P("gnomeregan", "Gnomeregan", "dungeon", "N", "Dun Morogh", { "gnomer", "gnom" }),
  P("razorfen kraul", "Razorfen Kraul", "dungeon", "N", "The Barrens", { "rfk" }),
  P("razorfen downs", "Razorfen Downs", "dungeon", "N", "The Barrens", { "rfd" }),
  P("scarlet monastery", "Scarlet Monastery", "dungeon", "N", "Tirisfal Glades", { "sm", "sm cath", "sm arm", "sm lib", "sm gy" }),
  P("uldaman", "Uldaman", "dungeon", "N", "Badlands", { "ulda" }),
  P("zulfarrak", "Zul'Farrak", "dungeon", "N", "Tanaris", { "zf", "zul farrak" }),
  P("maraudon", "Maraudon", "dungeon", "N", "Desolace", { "mara" }),
  P("sunken temple", "Sunken Temple", "dungeon", "N", "Swamp of Sorrows", { "st", "temple of atal'hakkar" }),
  P("blackrock depths", "Blackrock Depths", "dungeon", "N", "Burning Steppes", { "brd" }),
  P("blackrock spire", "Blackrock Spire", "dungeon", "N", "Burning Steppes", { "lbrs", "ubrs", "brm", "blackrock mountain" }),
  P("dire maul", "Dire Maul", "dungeon", "N", "Feralas", { "dme", "dmw", "dmn", "dmt", "dm e", "dm w", "dm n", "dm t", "dm north", "dm east", "dm west", "dm tribute" }),
  P("scholomance", "Scholomance", "dungeon", "N", "Western Plaguelands", { "scholo" }),
  P("stratholme", "Stratholme", "dungeon", "N", "Eastern Plaguelands", { "strat", "strat ud", "strat live" }),

  -- Classic Raids
  P("molten core", "Molten Core", "raid", "N", "Burning Steppes", { "mc" }),
  P("onyxia's lair", "Onyxia's Lair", "raid", "N", "Dustwallow Marsh", { "ony", "onyxia", "ony lair" }),
  P("blackwing lair", "Blackwing Lair", "raid", "N", "Burning Steppes", { "bwl" }),
  P("zul'gurub", "Zul'Gurub", "raid", "N", "Stranglethorn Vale", { "zg", "yojamba" }),
  P("aq20", "Ruins of Ahn'Qiraj", "raid", "N", "Silithus", { "aq 20" }),
  P("aq40", "Temple of Ahn'Qiraj", "raid", "N", "Silithus", { "aq", "aq 40", "ahnqiraj" }),
  P("naxxramas", "Naxxramas", "raid", "N", "Eastern Plaguelands", { "naxx" }),

  -- Classic Zones
  P("felwood", "Felwood", "zone", "N", "Felwood", { "songflower", "bloodvenom" }),
  P("un'goro crater", "Un'Goro Crater", "zone", "N", "Un'Goro Crater", { "ungoro", "marshal's refuge" }),
  P("feralas", "Feralas", "zone", "N", "Feralas"),
  P("stranglethorn vale", "Stranglethorn Vale", "zone", "N", "Stranglethorn Vale", { "stv" }),
  P("burning steppes", "Burning Steppes", "zone", "N", "Burning Steppes"),
  P("eastern plaguelands", "Eastern Plaguelands", "zone", "N", "Eastern Plaguelands", { "epl" }),
  P("western plaguelands", "Western Plaguelands", "zone", "N", "Western Plaguelands", { "wpl" }),
  P("the barrens", "The Barrens", "zone", "N", "The Barrens"),
  P("hillsbrad foothills", "Hillsbrad Foothills", "zone", "N", "Hillsbrad Foothills", { "hillsbrad" }),
  P("desolace", "Desolace", "zone", "N", "Desolace"),
  P("dustwallow marsh", "Dustwallow Marsh", "zone", "N", "Dustwallow Marsh", { "dustwallow" }),
  P("arathi highlands", "Arathi Highlands", "zone", "N", "Arathi Highlands", { "arathi" }),
  P("blasted lands", "Blasted Lands", "zone", "N", "Blasted Lands", { "blasted" }),
  P("elwynn forest", "Elwynn Forest", "zone", "A", "Elwynn Forest", { "elwynn" }),
  P("mulgore", "Mulgore", "zone", "H", "Mulgore"),
  P("ashenvale", "Ashenvale", "zone", "N", "Ashenvale"),
  P("the hinterlands", "The Hinterlands", "zone", "N", "The Hinterlands"),
  P("durotar", "Durotar", "zone", "H", "Durotar"),
  P("teldrassil", "Teldrassil", "zone", "A", "Teldrassil"),
  P("tirisfal glades", "Tirisfal Glades", "zone", "H", "Tirisfal Glades"),
  P("silverpine forest", "Silverpine Forest", "zone", "H", "Silverpine Forest"),
  P("dun morogh", "Dun Morogh", "zone", "A", "Dun Morogh"),
  P("alterac mountains", "Alterac Mountains", "zone", "N", "Alterac Mountains"),
  P("stonetalon mountains", "Stonetalon Mountains", "zone", "N", "Stonetalon Mountains"),
  P("thousand needles", "Thousand Needles", "zone", "N", "Thousand Needles"),
  P("deadwind pass", "Deadwind Pass", "zone", "N", "Deadwind Pass"),
  P("deeprun tram", "Deeprun Tram", "zone", "A", "Deeprun Tram"),
}

-- ==== Normalization & Index Build ====

local IsSecret = OS.IsSecret
local Str = OS.Str

local byKey = {}
local byNorm = {}
local byExact = {}
local boundaryMatchers = {}

local function ExactCachedMatch(value)
  return type(value) == "string" and not IsSecret(value) and byExact[value]
end

local function NormalizeToken(text)
  local s = Str(text, "")
  -- Fast path for already-normalized ASCII tokens (avoids gsub allocations).
  if s == "" or not (
    s:find("[^a-z0-9 ]")
    or s:byte(1) == 32
    or s:byte(#s) == 32
    or s:find("  ", 1, true)
  ) then
    return s
  end
  -- Fold UTF-8 right single quote before stripping apostrophes/backticks.
  s = s:gsub("\226\128\153", "'"):lower():gsub("['`]", ""):gsub("[%c%p]", " "):gsub("%s+", " ")
  return s:match("^%s*(.-)%s*$") or ""
end

local function StripThe(token)
  return (token:gsub("^the%s+", ""))
end

do
  local seenTokens = {}

  local function AddBoundaryMatcher(token, entry, catIndex, subOrder, minLen)
    if #token >= minLen and not seenTokens[token] then
      seenTokens[token] = true
      boundaryMatchers[#boundaryMatchers + 1] = {
        " " .. token .. " ",
        #token,
        entry,
        catIndex,
        subOrder,
      }
    end
  end

  for catIndex = 1, #CATALOG do
    local entry = CATALOG[catIndex]
    local normKey = NormalizeToken(entry.key)
    local normName = NormalizeToken(entry.name)
    local normZone = entry.zone and NormalizeToken(entry.zone) or ""

    -- Precomputed fields consumed by GoesTo and Rider arrival zone checks.
    entry._n = StripThe(normName)
    entry._z = normZone
    entry._zoneStrip = StripThe(normZone)

    byKey[entry.key] = entry
    byExact[entry.key] = entry
    byExact[entry.name] = entry
    byNorm[normKey] = entry
    byNorm[normName] = entry

    local subOrder = 1
    AddBoundaryMatcher(normKey, entry, catIndex, subOrder, 2)
    subOrder = subOrder + 1
    AddBoundaryMatcher(normName, entry, catIndex, subOrder, 1)

    local strippedKey = StripThe(normKey)
    if strippedKey ~= "" and not byNorm[strippedKey] then
      byNorm[strippedKey] = entry
      subOrder = subOrder + 1
      AddBoundaryMatcher(strippedKey, entry, catIndex, subOrder, 2)
    end

    for aliasIndex = 1, #entry.aliases do
      local normAlias = NormalizeToken(entry.aliases[aliasIndex])
      byNorm[normAlias] = entry
      subOrder = subOrder + 1
      AddBoundaryMatcher(normAlias, entry, catIndex, subOrder, 2)
    end
  end

  -- Sort longest token first so multi-word names win over shorter sub-tokens.
  table.sort(boundaryMatchers, function(a, b)
    if a[2] ~= b[2] then
      return a[2] > b[2]
    end
    if a[4] ~= b[4] then
      return a[4] < b[4]
    end
    return a[5] < b[5]
  end)
end

-- ==== Public Lookup & Matching API ====

function Places.All()
  local list = {}
  for i = 1, #CATALOG do
    list[i] = CATALOG[i]
  end
  return list
end

function Places.ByKey(query)
  local exact = ExactCachedMatch(query)
  if exact then
    return exact
  end
  local trimmed = Str(query, ""):lower():match("^%s*(.-)%s*$") or ""
  if trimmed == "" then
    return nil
  end
  if byKey[trimmed] then
    return byKey[trimmed]
  end
  local norm = NormalizeToken(trimmed)
  if byNorm[norm] then
    return byNorm[norm]
  end
  local stripped = StripThe(norm)
  return (stripped ~= norm and stripped ~= "") and (byKey[stripped] or byNorm[stripped]) or nil
end

local function MatchNormalized(norm)
  if norm == "" then
    return nil
  end
  if byNorm[norm] then
    return byNorm[norm]
  end
  -- Single-token inputs cannot contain an embedded multi-word boundary match
  -- or a leading "the " prefix, so skip the linear scan.
  if not norm:find(" ", 1, true) then
    return nil
  end
  local stripped = StripThe(norm)
  if stripped ~= norm and byNorm[stripped] then
    return byNorm[stripped]
  end
  local padded = " " .. norm .. " "
  for i = 1, #boundaryMatchers do
    local matcher = boundaryMatchers[i]
    if padded:find(matcher[1], 1, true) then
      return matcher[3]
    end
  end
  return nil
end

function Places.Match(query)
  return ExactCachedMatch(query) or MatchNormalized(NormalizeToken(query))
end

function Places.Normalize(query)
  local entry = ExactCachedMatch(query) or MatchNormalized(NormalizeToken(query))
  if entry then
    return entry.name, entry.key
  end
  local clean = OS.Sanitize(query, 40)
  return clean, clean:lower()
end

function Places.GoesTo(driverDest, riderWanted)
  local exactWanted = ExactCachedMatch(riderWanted)
  local exactDriver = ExactCachedMatch(driverDest)
  if exactDriver and exactWanted and exactDriver.key == exactWanted.key then
    return true
  end

  local wantNorm = NormalizeToken(riderWanted)
  if wantNorm == "" then
    return true
  end

  local driverEntry = exactDriver
  local driverNorm = nil
  if not driverEntry then
    driverNorm = NormalizeToken(driverDest)
    driverEntry = MatchNormalized(driverNorm)
  end

  local wantEntry = exactWanted or MatchNormalized(wantNorm)
  local driverZoneNorm = driverEntry and driverEntry._z or ""

  if driverEntry and wantEntry then
    if driverEntry.key == wantEntry.key then
      return true
    end
    if driverZoneNorm ~= "" then
      if driverZoneNorm == wantNorm or driverEntry._zoneStrip == StripThe(wantNorm) then
        return true
      end
      if (wantEntry.kind == "zone" or wantEntry.kind == "capital")
        and driverEntry._zoneStrip == wantEntry._n
      then
        return true
      end
    end
    return false
  end

  if driverZoneNorm ~= ""
    and (driverZoneNorm == wantNorm or driverEntry._zoneStrip == StripThe(wantNorm))
  then
    return true
  end

  if not driverNorm then
    driverNorm = NormalizeToken(driverDest)
  end
  return driverNorm ~= "" and #wantNorm >= 3 and driverNorm:find(wantNorm, 1, true) ~= nil
end

-- ==== Map Coordinates & Minimap Clusters ====

do
  local mapTypeCache = {}
  local lastGetMapInfo = nil

  function Places.Coords()
    local mapApi = C_Map
    if type(mapApi) ~= "table" then
      return 0, 0, 0
    end
    local getBestMap = mapApi.GetBestMapForUnit
    local getPlayerPos = mapApi.GetPlayerMapPosition
    if type(getBestMap) ~= "function" or type(getPlayerPos) ~= "function" then
      return 0, 0, 0
    end

    local okMap, rawMapID = pcall(getBestMap, "player")
    if not okMap or IsSecret(rawMapID) or type(rawMapID) ~= "number" or rawMapID <= 0 then
      return 0, 0, 0
    end

    local mapID = math.floor(rawMapID)
    local getMapInfo = mapApi.GetMapInfo
    if type(getMapInfo) == "function" then
      -- Reset cache when GetMapInfo function reference changes across environments/mocks.
      if getMapInfo ~= lastGetMapInfo then
        lastGetMapInfo = getMapInfo
        mapTypeCache = {}
      end
      local mapType = mapTypeCache[mapID]
      if mapType == nil then
        local okInfo, info = pcall(getMapInfo, rawMapID)
        if okInfo
          and not IsSecret(info)
          and type(info) == "table"
          and not IsSecret(info.mapType)
          and type(info.mapType) == "number"
        then
          mapType = info.mapType
          mapTypeCache[mapID] = mapType
        end
      end
      -- Exclude Cosmic (0), World (1), and Continent (2) map types.
      if type(mapType) == "number" and mapType <= 2 then
        return 0, 0, 0
      end
    end

    local okPos, pos = pcall(getPlayerPos, rawMapID, "player")
    if not okPos or IsSecret(pos) or type(pos) ~= "table" or type(pos.GetXY) ~= "function" then
      return 0, 0, 0
    end

    local okXY, x, y = pcall(pos.GetXY, pos)
    if not okXY
      or IsSecret(x)
      or IsSecret(y)
      or type(x) ~= "number"
      or type(y) ~= "number"
      or x ~= x
      or y ~= y
      or (x == 0 and y == 0)
    then
      return 0, 0, 0
    end

    if x < 0 then
      x = 0
    elseif x > 1 then
      x = 1
    end
    if y < 0 then
      y = 0
    elseif y > 1 then
      y = 1
    end

    return mapID, x, y
  end
end

local function SafeZoneText(getter)
  if type(getter) == "function" then
    local ok, text = pcall(getter)
    if ok then
      return Str(text, "")
    end
  end
  return ""
end

function Places.Current()
  local realZone = SafeZoneText(GetRealZoneText)
  local subZone = SafeZoneText(GetSubZoneText)
  -- Prefer listed subzones (e.g., capitals) and fall back to the parent zone.
  local entry = Places.Match(subZone) or Places.Match(realZone)
  if entry then
    return entry.name, entry.key
  end
  local fallback = realZone ~= "" and realZone or subZone
  return fallback, NormalizeToken(fallback)
end

local MINIMAP_COORDS = {}

do
  -- Packed "key1,key2:xxxyyy;" coordinate specs (normalized 0..1 map positions * 1000)
  -- grouped by continent code: K (Kalimdor), EK (Eastern Kingdoms), WF (WoW Forever).
  local packedByContinent = {
    K = "teldrassil:131122;darkshore:176237;moonglade:233167;winterspring:290212;"
      .. "felwood:222282;mount hyjal:261288;ashenvale:205385;azshara:301372;"
      .. "stonetalon mountains:153455;durotar:301506;the barrens:233551;mulgore:176583;"
      .. "desolace:119571;dustwallow marsh:278673;feralas:142724;thousand needles:233763;"
      .. "silithus:142859;un'goro crater:210859;tanaris:284859;orgrimmar,ragefire chasm:295455;"
      .. "crossroads:233519;wailing caverns:222532;ratchet:267545;camp taurajo:227590;"
      .. "razorfen kraul:216635;razorfen downs:239647;rut'theran village:148154;blackfathom deeps:165359;"
      .. "splintertree post:250391;blackmaw hold:335353;nijel's point:142538;shadowprey village:102596;"
      .. "brackenwall village:261654;alcaz prison:318647;theramore:301686;onyxia's lair:278712;"
      .. "feathermoon stronghold:108718;dire maul,shen'dralas:153692;camp mojache:176731;"
      .. "aq20,aq40:125904;zulfarrak:267827;the shaper's terrace:200848",
    EK = "tirisfal glades:722224;western plaguelands:778224;eastern plaguelands:852218;"
      .. "silverpine forest:693301;alterac mountains:750327;hillsbrad foothills:767359;"
      .. "the hinterlands:841346;arathi highlands:830423;wetlands:795506;dun morogh:756590;"
      .. "loch modan:841596;searing gorge:767647;badlands:845673;burning steppes:790705;"
      .. "elwynn forest:716731;redridge mountains:801763;westfall:682788;duskwood:744808;"
      .. "swamp of sorrows:855801;blasted lands:835878;stranglethorn vale:733904;deadwind pass:800815;"
      .. "deeprun tram:730642;blackrock spire,blackrock depths,molten core,blackwing lair:773686;"
      .. "thorium point:760640;morgan's vigil:813724;scarlet monastery:750192;chillwind camp:773263;"
      .. "scholomance:801256;stratholme:835186;naxxramas:869199;light's hope chapel:875224;"
      .. "shadowfang keep:693333;southshore:761391;aerie peak:818333;revantusk village:875365;"
      .. "refuge pointe:813417;hammerfall:852423;menethil harbor:756506;"
      .. "excavation site wetlands:807519;gnomeregan:727583;ironforge:761571;"
      .. "the hall of thanes:778590;kargath:824673;uldaman:864654;stormwind,stockade:699712;"
      .. "deadmines:670814;stonard:847801;sunken temple:869801;zul'gurub:756865;"
      .. "grom'gol:716885;booty bay:722942;the drowned city:744917",
    WF = "rog'mar:415440;powderfuse port:485675;farholde keep:560495;krol'dok stronghold:425775;"
      .. "tidegear coast:445555;zephras isle:500365;riverglades:565335",
  }

  for continent, encoded in pairs(packedByContinent) do
    for keys, xMilli, yMilli in encoded:gmatch("([^:;]+):(%d%d%d)(%d%d%d)") do
      local coord = { xMilli / 1000, yMilli / 1000, continent }
      for key in keys:gmatch("[^,]+") do
        MINIMAP_COORDS[key] = coord
      end
    end
  end
end

function Places.MiniMapPos(placeOrQuery)
  local entry = type(placeOrQuery) == "table" and placeOrQuery
    or (Places.ByKey(placeOrQuery) or Places.Match(placeOrQuery))
  local coord = entry
    and (
      MINIMAP_COORDS[entry.key]
      or MINIMAP_COORDS[(entry.zone or ""):lower()]
      or MINIMAP_COORDS[(entry.key or ""):lower()]
    )
    or MINIMAP_COORDS[NormalizeToken(placeOrQuery)]
  if not coord then
    return nil, nil, nil
  end
  return coord[1], coord[2], coord[3]
end
