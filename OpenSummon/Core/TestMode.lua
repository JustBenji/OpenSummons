local _, OS = ...

-- ==== Module Setup & Constants ====

local Key = OS.Key
local Str = OS.Str
local Sanitize = OS.Sanitize
local AltRealmlessKey = OS.AltRealmlessKey
local Emit = OS.Emit
local Print = OS.Print
local IsTestMode = OS.IsTestMode
local Num = OS.Num

local TestMode = {}
OS.TestMode = TestMode

local SYNTH_RIDER_NAME = "Test Rider"
local SYNTH_MAGE_NAME = "Test Mage"

-- Positional layout per synthetic driver row (keeps packaged bytes compact):
-- [1] adapterId, [2] name, [3] noteSuffix, [4] dest, [5] price,
-- [6] seats, [7] mapID, [8] x, [9] y, [10] quickRide, [11] mageScroll
local SYNTH_DRIVERS = {
  { "native", "Testlock Alpha", "Valley of Strength", "Orgrimmar", 15000, 3, 1454, 0.452, 0.638, true },
  { "native", "Testlock Beta", "The Drag", "Orgrimmar", 15000, 2, 1454, 0.458, 0.642, true },
  { "native", "Testlock Gamma", "Orgrimmar Gates", "Orgrimmar", 15000, 4, 1454, 0.446, 0.632, true, true },
  { "wuber", "Testwub Frost", "Wuber Everlook", "Everlook", 20000, 3, 1452, 0.61, 0.38 },
  { "native", "Testlock Spire", "BRM Balcony", "Blackrock Spire", 10000, 2, 1428, 0.29, 0.38 },
  { "native", "Testlock Sands", "Tanaris Inn", "Gadgetzan", 15000, 3, 1446, 0.515, 0.28 },
  { "native", "Testlock River", "Riverglades Hub", "Riverglades", 20000, 3, 947, 0.565, 0.335 },
  { "sumunion", "Testunion Ember", "Summoners Union", "Gadgetzan", 15000 },
}

local SYNTH_KEY_SET = {}
do
  for idx = 1, #SYNTH_DRIVERS do
    SYNTH_KEY_SET[SYNTH_DRIVERS[idx][2]:lower()] = true
  end
end

local inFlightJoinTimers = {}
local inFlightActionTimers = {}
local openedSynthShift = false
local pendingRejoin = false
local activeRiderBookId = nil

local function IsFunc(val)
  return type(val) == "function"
end

local function IsTable(val)
  return type(val) == "table"
end

local function PrintNotice(msg)
  Print("[Test Mode] " .. msg)
end

-- ==== Timer Pools & Stage Helpers ====

-- Slot 1 tracks rider-side simulation timers; slot 2 tracks driver-side timers.
local CancelTimerPool
local ScheduleTimer
do
  local timerPools = { {}, {} }

  function CancelTimerPool(slot)
    local pool = timerPools[slot]
    for idx = 1, #pool do
      local handle = pool[idx]
      if handle and IsFunc(handle.Cancel) then
        pcall(handle.Cancel)
      end
    end
    timerPools[slot] = {}
    if slot == 2 then
      inFlightJoinTimers = {}
      inFlightActionTimers = {}
    end
  end

  function ScheduleTimer(slot, delay, callback)
    local pool = timerPools[slot]
    if #pool >= 32 then
      local live = {}
      for idx = 1, #pool do
        local handle = pool[idx]
        if handle and not handle.fired and not handle.cancelled then
          live[#live + 1] = handle
        end
      end
      pool = live
      timerPools[slot] = live
    end
    local handle = OS.After(delay, callback)
    if handle then
      pool[#pool + 1] = handle
    end
  end
end

local function StageLessThan(curStage, targetStage)
  local ranks = OS.Rider and OS.Rider.STAGE_RANK
  return IsTable(ranks) and (ranks[Str(curStage, ""):lower()] or 0) < (ranks[targetStage] or 0)
end

local function ClearOutboxAndPending()
  local outbox = OS.ChannelOutbox
  if outbox and IsFunc(outbox.Clear) then
    outbox.Clear()
  end
  local host = OS.AdapterHost
  local sumunion = host and IsFunc(host.Get) and host.Get("sumunion")
  if sumunion and IsFunc(sumunion.ClearPending) then
    pcall(sumunion.ClearPending, sumunion)
  end
end

local PurgeSyntheticKeys
do
  local function DeleteKeyAndAlt(tbl, key)
    tbl[key] = nil
    local altKey = AltRealmlessKey(key)
    if altKey then
      tbl[altKey] = nil
    end
  end

  function PurgeSyntheticKeys(tbl)
    if not IsTable(tbl) then
      return
    end
    for key in pairs(SYNTH_KEY_SET) do
      DeleteKeyAndAlt(tbl, key)
    end
    DeleteKeyAndAlt(tbl, Key(SYNTH_RIDER_NAME))
    DeleteKeyAndAlt(tbl, Key(SYNTH_MAGE_NAME))
  end
end

local function FreshTradeState()
  return { open = false, offered = 0, closedAt = 0, printed = false }
end

-- ==== Teardown, Seeding & Live Rejoin ====

-- Must run while IsTestMode() is still true so downstream resets recognize sandbox state.
local function ClearSyntheticState()
  CancelTimerPool(2)
  CancelTimerPool(1)
  ClearOutboxAndPending()
  activeRiderBookId = nil

  local host = OS.AdapterHost
  local rider = OS.Rider
  local driver = OS.Driver
  local db = OS.db

  if host then
    if IsFunc(host.ClearCombatDeferred) then
      host.ClearCombatDeferred()
    end
    if IsFunc(host.RemoveDriver) then
      for idx = 1, #SYNTH_DRIVERS do
        host.RemoveDriver(SYNTH_DRIVERS[idx][1], SYNTH_DRIVERS[idx][2])
      end
    end
  end

  local riderDb = db and IsTable(db.rider) and db.rider
  if db then
    if riderDb then
      PurgeSyntheticKeys(riderDb.favs)
      PurgeSyntheticKeys(riderDb.letDown)
      PurgeSyntheticKeys(riderDb.freeCooldown)
    end
    PurgeSyntheticKeys(db.blocklist)
  end

  if rider then
    local active = rider.active
    if active and (active._testMode or SYNTH_KEY_SET[Key(active.driverKey or active.driver)]) then
      if IsFunc(rider.ResetTestState) then
        rider.ResetTestState()
      else
        rider.pendingSummon = false
        rider.active = nil
        rider.pendingInviteFrom = nil
        rider.pendingSummonFrom = nil
      end
    end
    if riderDb and IsTable(riderDb.activeByChar) then
      for charKey, saved in pairs(riderDb.activeByChar) do
        if IsTable(saved) and (saved._testMode or SYNTH_KEY_SET[Key(saved.driverKey or saved.driver)]) then
          riderDb.activeByChar[charKey] = nil
        end
      end
    end
  end

  if riderDb and IsTable(riderDb.bounty) and riderDb.bounty._testMode then
    riderDb.bounty = nil
    Emit("DEMAND_CHANGED")
  end

  if driver then
    if IsTable(driver.queue) then
      local queue = driver.queue
      local riderKey = Key(SYNTH_RIDER_NAME)
      local mageKey = Key(SYNTH_MAGE_NAME)
      for idx = #queue, 1, -1 do
        local entry = queue[idx]
        if entry and (entry._testMode or entry.key == riderKey or entry.key == mageKey) then
          if driver.pendingSummonReqId == entry.id then
            driver.pendingSummonAt = 0
            driver.pendingSummonReqId = nil
          end
          if driver.castingReqId == entry.id then
            driver.castingReqId = nil
          end
          if IsTable(driver.tradeState) and driver.tradeState.reqId == entry.id then
            driver.tradeState = FreshTradeState()
          end
          driver.pendingInvites[entry.key] = nil
          table.remove(queue, idx)
        end
      end
    end

    -- Reset transient driver bookkeeping and recent-completion/trade hooks.
    driver.lastRiderAskAt = 0
    driver.lastCompleted = nil
    driver.lastCompletedSum = nil
    driver.lastCompletedMss = nil
    driver._pendTrade = nil
    driver._atAsked = nil

    if openedSynthShift then
      openedSynthShift = false
      driver.state = "closed"
      driver.manualPause = false
      driver.pauseReason = nil
      driver.manualPauseReason = nil
      driver.autoPausedReason = nil
      driver._openSince = nil
      driver.tradeState = FreshTradeState()
      driver.pendingSummonAt = 0
      driver.pendingSummonReqId = nil
      driver.castingReqId = nil
    end
  end

  Emit("DRIVERS_CHANGED")
  Emit("RIDER_CHANGED")
  Emit("DRIVER_CHANGED")
  Emit("NETWORKS_CHANGED")
end

local function SeedDrivers()
  local host = OS.AdapterHost
  if not IsTestMode() or not host or not IsFunc(host.ReportDriver) then
    return 0
  end
  local faction = OS.PlayerFaction()
  local seeded = 0
  for idx = 1, #SYNTH_DRIVERS do
    local row = SYNTH_DRIVERS[idx]
    local isQuickRide = row[10]
    local hasMageScroll = row[11]
    if host.ReportDriver(row[1], {
      name = row[2],
      dest = row[4],
      mapID = row[7],
      x = row[8],
      y = row[9],
      price = row[5],
      seats = row[6],
      faction = faction,
      note = "[Test Mode] " .. row[3],
      quickRide = isQuickRide,
      driverClass = isQuickRide and "WARLOCK",
      driverLevel = isQuickRide and 60,
      mageScroll = hasMageScroll,
      magePrice = hasMageScroll and 10000,
      resting = hasMageScroll,
    }) then
      seeded = seeded + 1
    end
  end
  return seeded
end

local function RejoinLiveAdapters()
  if IsTestMode() or OS.IsRestricted() then
    return false
  end
  pendingRejoin = false
  local host = OS.AdapterHost
  if not (host and IsFunc(host.List)) then
    return false
  end
  local adapters = host.List()
  local rejoinedAny = false
  for idx = 1, #adapters do
    local adapter = adapters[idx]
    if adapter
      and not adapter.readOnly
      and host.IsEnabled(adapter.id)
      and IsFunc(adapter.SetEnabled)
      and IsFunc(adapter.ReachFacts)
    then
      local facts = adapter.ReachFacts()
      if IsTable(facts) and facts.joined == false and not facts.needsManualJoin then
        pcall(adapter.SetEnabled, adapter, true)
        rejoinedAny = true
      end
    end
  end
  if rejoinedAny then
    Emit("NETWORKS_CHANGED")
  end
  return rejoinedAny
end

function TestMode.HasPendingRejoin()
  return pendingRejoin
end

function TestMode.FlushPendingRejoin()
  return pendingRejoin and RejoinLiveAdapters() or false
end

function TestMode.SetEnabled(enabled)
  OS.EnsureDB()
  if not IsTable(OS.db.ui) then
    OS.db.ui = {}
  end
  enabled = not not enabled
  local driver = OS.Driver
  if driver and IsFunc(driver.FlushStatsTime) then
    driver.FlushStatsTime()
  end
  if enabled then
    pendingRejoin = false
    OS.db.ui.testMode = true
    CancelTimerPool(2)
    ClearOutboxAndPending()
    PrintNotice("Sandbox enabled (" .. SeedDrivers() .. " synthetic drivers seeded; zero live traffic).")
    Emit("NETWORKS_CHANGED")
    Emit("DRIVERS_CHANGED")
    Emit("RIDER_CHANGED")
    Emit("DRIVER_CHANGED")
  else
    ClearSyntheticState()
    OS.db.ui.testMode = false
    if OS.IsRestricted() then
      pendingRejoin = true
    else
      RejoinLiveAdapters()
    end
    PrintNotice("Sandbox disabled (synthetic drivers and state cleared).")
  end
  Emit("TESTMODE_CHANGED")
  return enabled
end

-- ==== Rider Sandbox Progression & Simulations ====

local function ScheduleRiderArrival(delay, reqId, dest, suffix, clearSummon)
  ScheduleTimer(1, delay, function()
    local active = IsTestMode() and OS.Rider and OS.Rider.active
    if active and active.id == reqId and StageLessThan(active.stage, "arrived") then
      if clearSummon then
        OS.Rider.pendingSummon = false
        OS.Rider.pendingSummonFrom = nil
      end
      active.stage = "arrived"
      active.arrivalSent = true
      PrintNotice("Arrived at " .. (dest or Str(active.dest, "destination")) .. suffix)
      Emit("RIDER_CHANGED")
    end
  end)
end

local function AdvanceRiderToAccepted(active, suffix)
  if StageLessThan(active.stage, "summon_accepted") then
    active.stage = "summon_accepted"
  end
  local reqId = active.id
  Emit("RIDER_CHANGED")
  ScheduleRiderArrival(1, reqId, nil, suffix)
end

function TestMode.OnRiderBook(driver, dest, price)
  local active = IsTestMode() and OS.Rider and OS.Rider.active
  if not active then
    return false
  end

  local driverIsTable = IsTable(driver)
  local driverFull = OS.FullName(driverIsTable and (driver.rawName or driver.name) or driver)
  if driverFull == "" then
    driverFull = "Testlock Alpha"
  end
  local driverName = OS.CleanName(driverFull)
  local adapterId = (driverIsTable and driver.adapterId) or active.adapterId or "native"
  dest = Sanitize(dest or (driverIsTable and driver.dest) or active.dest or "Orgrimmar", 40)
  price = math.max(0, math.floor(Num(price ~= nil and price or (driverIsTable and driver.price or 15000), 15000)))

  active._testMode = true
  local reqId = active.id
  if activeRiderBookId == reqId then
    return true
  end

  CancelTimerPool(1)
  activeRiderBookId = reqId

  local function GetActiveRide()
    local cur = IsTestMode() and OS.Rider and OS.Rider.active
    return cur and cur.id == reqId and cur
  end

  local function SendStageEvent(stage, payee)
    OS.AdapterHost.OnRideEvent(adapterId, {
      kind = "S",
      id = reqId,
      from = driverFull,
      stage = stage,
      payee = payee,
    })
  end

  ScheduleTimer(1, 0.5, function()
    if GetActiveRide() then
      OS.AdapterHost.OnRideEvent(adapterId, {
        kind = "A",
        id = reqId,
        from = driverFull,
        price = price,
        eta = 30,
      })
    end
  end)

  ScheduleTimer(1, 1.5, function()
    if not GetActiveRide() then
      return
    end
    SendStageEvent("invited", driverName)
    -- Re-check active ride in case OnRideEvent cancelled or replaced it synchronously.
    local cur = GetActiveRide()
    if cur and StageLessThan(cur.stage, "ingroup") then
      OS.Rider.pendingInviteFrom = driverName
      PrintNotice("Party invite received from " .. driverName .. " (simulated).")
      Emit("RIDER_CHANGED")
    end
  end)

  ScheduleTimer(1, 4, function()
    local cur = GetActiveRide()
    if cur and StageLessThan(cur.stage, "ingroup") then
      OS.Rider.pendingInviteFrom = nil
      SendStageEvent("ingroup")
    end
  end)

  if active.isMageScroll then
    ScheduleTimer(1, 5.5, function()
      local cur = GetActiveRide()
      if cur and StageLessThan(cur.stage, "summon_accepted") then
        SendStageEvent("summon_accepted")
        PrintNotice("Cast Scroll of Liminal Passage (simulated).")
        Emit("RIDER_CHANGED")
      end
    end)
    ScheduleRiderArrival(7.5, reqId, dest, " via MageSS (simulated).")
  else
    ScheduleTimer(1, 5.5, function()
      local cur = GetActiveRide()
      if cur and StageLessThan(cur.stage, "summoning") then
        SendStageEvent("summoning")
      end
    end)

    ScheduleTimer(1, 7, function()
      local cur = GetActiveRide()
      if cur and StageLessThan(cur.stage, "portal") then
        SendStageEvent("portal")
        if GetActiveRide() then
          OS.Rider.pendingSummon = true
          OS.Rider.pendingSummonFrom = driverName
          PrintNotice("Summon portal ready from " .. driverName .. " (simulated).")
          Emit("RIDER_CHANGED")
        end
      end
    end)
    ScheduleRiderArrival(10, reqId, dest, " (simulated).", true)
  end

  return true
end

function TestMode.OnDriverOpen()
  local driver = OS.Driver
  local queue = driver and driver.queue
  if not IsTestMode() or not IsTable(queue) then
    return false
  end

  openedSynthShift = true
  local driverCfg = OS.db and OS.db.driver or {}
  local shift = driver.GetShift and driver.GetShift() or {}
  local now = OS.Now()
  local dest = Sanitize(shift.dest or driverCfg.dest or "Orgrimmar", 40)
  local added = false

  local function EnqueueSynthetic(riderName, price, isQuickRide, isMageScroll)
    local riderKey = Key(riderName)
    for idx = 1, #queue do
      if queue[idx].key == riderKey then
        return
      end
    end
    local reqId = OS.NewId()
    queue[#queue + 1] = {
      id = reqId,
      rider = riderName,
      rawRider = riderName,
      key = riderKey,
      adapterId = "native",
      dest = dest,
      price = price,
      isQuickRide = isQuickRide,
      isMageScroll = isMageScroll,
      status = "pending",
      stage = "queued",
      ts = now,
      _testMode = true,
    }
    added = true
    return reqId
  end

  if shift.warlockOpen == true
    or (shift.warlockOpen == nil and driverCfg.warlockEnabled ~= false and OS.IsQuickRideEligible())
  then
    local isQuickRide = driverCfg.acceptQuickRides == true and driverCfg.autoInvite ~= false
    local price = math.max(0, math.floor(Num(shift.price ~= nil and shift.price or driverCfg.price, 15000)))
    if isQuickRide and price > 20000 then
      price = 20000
    end
    if EnqueueSynthetic(SYNTH_RIDER_NAME, price, isQuickRide, false) then
      PrintNotice(
        "Added synthetic rider: "
          .. SYNTH_RIDER_NAME
          .. " ("
          .. (isQuickRide and "Quick Ride" or "Normal")
          .. " · "
          .. OS.FormatMoney(price, isQuickRide and "Free" or nil)
          .. ")."
      )
    end
  end

  if driverCfg.mageScrollEnabled == true then
    local magePrice = math.max(0, math.floor(Num(shift.magePrice ~= nil and shift.magePrice or driverCfg.mageScrollPrice, 0)))
    local reqId = EnqueueSynthetic(SYNTH_MAGE_NAME, magePrice, false, true)
    if reqId then
      PrintNotice(
        "Added synthetic MageSS rider: "
          .. SYNTH_MAGE_NAME
          .. " (MageSS · "
          .. OS.FormatMoney(magePrice, "Free")
          .. ")."
      )
      -- Auto-invite free MageSS riders only when not in split HUD, resting, and group invite permission holds.
      if magePrice == 0
        and driverCfg.hudLayout ~= "split"
        and driver.state == "open"
        and (not OS.PlayerIsResting or OS.PlayerIsResting())
        and (not driver.CanInvite or driver.CanInvite())
        and IsFunc(driver.OnInviteClicked)
      then
        driver.OnInviteClicked(reqId, true)
      end
    end
  end

  if added then
    driver.lastRiderAskAt = now
    Emit("DRIVER_CHANGED")
    return true
  end
  return false
end

function TestMode.SimulateAccept()
  PrintNotice("Accepted group invite (simulated).")
  local rider = OS.Rider
  if rider and rider.active then
    rider.pendingInviteFrom = nil
    if StageLessThan(rider.active.stage, "ingroup") then
      rider.active.stage = "ingroup"
    end
    Emit("RIDER_CHANGED")
  end
  return true
end

function TestMode.SimulateSummon()
  PrintNotice("Accepted summon portal (simulated).")
  local rider = OS.Rider
  if rider then
    rider.pendingSummon = false
    rider.pendingSummonFrom = nil
    if rider.active then
      AdvanceRiderToAccepted(rider.active, " (simulated).")
    else
      Emit("RIDER_CHANGED")
    end
  end
  return true
end

function TestMode.SimulateMageScroll()
  PrintNotice("Cast Scroll of Liminal Passage (simulated).")
  local active = OS.Rider and OS.Rider.active
  if active and active.isMageScroll then
    AdvanceRiderToAccepted(active, " via MageSS (simulated).")
  end
  return true
end

function TestMode.SimulateTrade(idOrName)
  local targetKey = idOrName ~= nil and Key(idOrName)
  local active = OS.Rider and OS.Rider.active
  local amountText = nil

  if active and (idOrName == nil or targetKey == active.driverKey) and StageLessThan(active.stage, "paid") then
    active.paid = true
    active.stage = "paid"
    Emit("RIDER_CHANGED")
  end

  local queue = OS.Driver and OS.Driver.queue
  if idOrName ~= nil and IsTable(queue) then
    for idx = 1, #queue do
      local entry = queue[idx]
      if entry.id == idOrName or entry.key == targetKey then
        entry.paid = true
        entry.stage = "paid"
        amountText = OS.FormatMoney(entry.price, "Free")
        Emit("DRIVER_CHANGED")
        break
      end
    end
  end

  PrintNotice("Simulated trade completed" .. (amountText and (" (" .. amountText .. ")") or "") .. ".")
  return true
end

function TestMode.SimulateLeave()
  PrintNotice("Left group (simulated).")
  local rider = OS.Rider
  if rider then
    rider.pendingSummon = false
    rider.pendingInviteFrom = nil
    rider.pendingSummonFrom = nil
    Emit("RIDER_CHANGED")
  end
  return true
end

-- ==== Synthetic Driver Queue Progression & Boot Hooks ====

do
  local function FindDriverQueueEntry(reqId)
    local driver = IsTestMode() and OS.Driver
    if driver and IsTable(driver.queue) then
      for idx = 1, #driver.queue do
        local entry = driver.queue[idx]
        if entry.id == reqId then
          return entry, driver
        end
      end
    end
    return nil, driver
  end

  OS.On("DRIVER_CHANGED", function()
    local driver = OS.Driver
    local queue = driver and driver.queue
    if not IsTestMode() or not IsTable(queue) then
      return
    end

    for idx = 1, #queue do
      local entry = queue[idx]
      if entry and entry._testMode then
        local reqId = entry.id

        if entry.stage == "invited" and not inFlightJoinTimers[reqId] then
          inFlightJoinTimers[reqId] = true
          ScheduleTimer(2, 1.2, function()
            inFlightJoinTimers[reqId] = nil
            local cur = FindDriverQueueEntry(reqId)
            if cur and cur.stage == "invited" then
              cur.stage = "joined"
              PrintNotice(cur.rider .. " joined group (simulated).")
              Emit("DRIVER_CHANGED")
            end
          end)
        end

        if not inFlightActionTimers[reqId] then
          if entry.isMageScroll then
            if entry.stage == "joined" then
              inFlightActionTimers[reqId] = true
              ScheduleTimer(2, 1.2, function()
                local cur = FindDriverQueueEntry(reqId)
                if cur and cur.stage == "joined" then
                  cur.stage = "summon_accepted"
                  PrintNotice(cur.rider .. " used Scroll of Liminal Passage (simulated).")
                  Emit("DRIVER_CHANGED")
                else
                  inFlightActionTimers[reqId] = nil
                end
              end)
              ScheduleTimer(2, 2.4, function()
                inFlightActionTimers[reqId] = nil
                local cur, drv = FindDriverQueueEntry(reqId)
                if cur and (cur.stage == "joined" or cur.stage == "summon_accepted") then
                  if drv._IsBgFree and drv._IsBgFree(cur) then
                    drv.MarkDone(cur.id)
                    PrintNotice(cur.rider .. " arrived via free MageSS (auto-finished in background).")
                  else
                    cur.stage = "arrived"
                    cur._arrivedAt = OS.Now()
                    if OS.PlayAlert then
                      OS.PlayAlert("arrived")
                    end
                    PrintNotice(cur.rider .. " arrived via MageSS (simulated).")
                    Emit("DRIVER_CHANGED")
                  end
                end
              end)
            end
          elseif driver.pendingSummonReqId == reqId then
            inFlightActionTimers[reqId] = true
            ScheduleTimer(2, 0.3, function()
              local cur = FindDriverQueueEntry(reqId)
              if cur and (cur.stage == "joined" or cur.stage == "invited") then
                cur.stage = "summoning"
                Emit("DRIVER_CHANGED")
              end
            end)
            ScheduleTimer(2, 0.7, function()
              local cur = FindDriverQueueEntry(reqId)
              if cur and cur.stage == "summoning" then
                cur.stage = "portal"
                Emit("DRIVER_CHANGED")
              end
            end)
            ScheduleTimer(2, 1.2, function()
              inFlightActionTimers[reqId] = nil
              local cur, drv = FindDriverQueueEntry(reqId)
              if not drv then
                return
              end
              if drv.pendingSummonReqId == reqId then
                drv.pendingSummonAt = 0
                drv.pendingSummonReqId = nil
              end
              if cur and (cur.stage == "joined" or cur.stage == "invited" or cur.stage == "summoning" or cur.stage == "portal") then
                cur.stage = "arrived"
                PrintNotice(cur.rider .. " arrived via simulated summon.")
                Emit("DRIVER_CHANGED")
              end
            end)
          end
        end
      end
    end
  end)
end

OS.On("DB_READY", SeedDrivers)
OS.RegisterEvent("PLAYER_LOGIN", function()
  OS.EnsureDB()
  SeedDrivers()
end)
OS.Every(60, SeedDrivers)
