-- Core/Blocklist.lua
-- Client-local blocklist with per-role scoping (driver, rider, or both),
-- dual-key realm/realmless lookup, and clicker-crew protection. Entries are
-- stored only in OpenSummonDB.blocklist and are never broadcast on the wire.

local _, OS = ...

-- ==== Module Setup & Role Normalization ====

local Block = {}
OS.Block = Block

local Str = OS.Str
local Key = OS.Key
local AltRealmlessKey = OS.AltRealmlessKey

local VALID_ROLES = {
  rider = true,
  driver = true,
  both = true,
}

local function normalizeRole(role)
  role = Str(role, "")
  -- Fast-path canonical lowercase roles to avoid allocating via :lower().
  role = VALID_ROLES[role] and role or role:lower()
  return VALID_ROLES[role] and role or "both"
end

-- ==== Internal Helpers ====

local function ensureBlocklistTable()
  OS.EnsureDB()
  if type(OS.db.blocklist) ~= "table" then
    OS.db.blocklist = {}
  end
  return OS.db.blocklist
end

local function emitChange()
  OS.Emit("BLOCKLIST_CHANGED")
  OS.Emit("DRIVERS_CHANGED")
  OS.Emit("DRIVER_CHANGED")
end

local function deleteKey(tbl, deletedAny, key)
  if key and key ~= "" and tbl[key] ~= nil then
    tbl[key] = nil
    return true
  end
  return deletedAny
end

local function compareListEntries(a, b)
  if a.ts ~= b.ts then
    return a.ts > b.ts
  end
  return a.key < b.key
end

-- ==== Public API ====

function Block.Add(name, role, note, source)
  local cleanName, key = OS.CleanName(name), Key(name)
  if key == "" then
    return false, "empty"
  end
  if OS.IsSelf(name) then
    return false, "self"
  end

  local db = ensureBlocklistTable()
  local altKey = AltRealmlessKey(key)
  local normRole = normalizeRole(role)
  local crew = OS.db and OS.db.driver and OS.db.driver.crew

  -- Prevent blocking an active clicker-crew member as a rider or across both
  -- roles; blocking them strictly as a driver remains allowed.
  if normRole ~= "driver" and type(crew) == "table" then
    for i = 1, #crew do
      local crewKey = Key(crew[i])
      if crewKey == key or crewKey == altKey then
        return false, "crew"
      end
    end
  end

  -- Reuse an existing realmless key when updating a legacy entry instead of
  -- creating a duplicate realm-qualified record.
  local targetKey, existing = key, db[key]
  if type(existing) ~= "table" and altKey and type(db[altKey]) == "table" then
    targetKey, existing = altKey, db[altKey]
  end

  local finalRole = normRole
  local cleanNote = OS.Sanitize(note, 80)
  local cleanSource = OS.Sanitize(source or "manual", 32)

  -- Non-manual updates merge with an existing entry rather than narrowing its
  -- role or clearing an existing note when no new note is supplied.
  if type(existing) == "table" and cleanSource ~= "manual" then
    if normalizeRole(existing.role) ~= normRole then
      finalRole = "both"
    end
    if cleanNote == "" then
      cleanNote = Str(existing.note, "")
    end
  end

  local entry = {
    name = cleanName ~= "" and cleanName or targetKey,
    role = finalRole,
    note = cleanNote,
    ts = OS.Epoch(),
  }
  db[targetKey] = entry
  emitChange()
  return true, entry
end

function Block.Remove(name)
  local db = ensureBlocklistTable()
  local rawName = Str(name, "")
  local key = Key(name)

  -- Run every key variant without short-circuiting so raw, mixed-case,
  -- canonical, and realmless aliases are all purged in a single call.
  local removed = deleteKey(db, false, rawName)
  removed = deleteKey(db, removed, rawName:lower())
  removed = deleteKey(db, removed, key)
  removed = deleteKey(db, removed, AltRealmlessKey(key))

  if removed then
    emitChange()
    return true
  end
  return false
end

function Block.Get(name)
  local db = OS.db and OS.db.blocklist
  if type(db) ~= "table" or next(db) == nil then
    return nil
  end
  local key = Key(name)
  if not key or key == "" then
    return nil
  end
  local entry = db[key]
  if type(entry) ~= "table" then
    local altKey = AltRealmlessKey(key)
    entry = altKey and db[altKey]
  end
  return type(entry) == "table" and entry or nil
end

function Block.IsBlocked(name, role)
  local entry = Block.Get(name)
  if not entry then
    return false
  end
  local entryRole = normalizeRole(entry.role)
  -- Check nil before coercing so WoW secret values are never compared raw.
  if entryRole == "both" or role == nil then
    return true
  end
  role = Str(role, "")
  if role == "" or role == "any" then
    return true
  end
  return entryRole == role or entryRole == role:lower()
end

function Block.List()
  local db = ensureBlocklistTable()
  local entries = {}
  for key, entry in pairs(db) do
    if type(entry) == "table" then
      entries[#entries + 1] = {
        key = key,
        name = Str(entry.name, key),
        role = normalizeRole(entry.role),
        note = Str(entry.note, ""),
        ts = OS.Num(entry.ts, 0),
      }
    end
  end
  table.sort(entries, compareListEntries)
  return entries
end

function Block.Count()
  local count = 0
  for _, entry in pairs(ensureBlocklistTable()) do
    if type(entry) == "table" then
      count = count + 1
    end
  end
  return count
end
