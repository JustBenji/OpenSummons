-- Adapters/WuberBridge.lua — Clean-room interop bridge for Wuber-protocol summon networks.
-- Exposes OS.CreateWuberCompatBridge (used by both the Wuber bridge at EOF and WyftBridge.lua)
-- plus the 12-slot diagnostic scanner (OS.StartWuberScan / OS.StopWuberScan / OS._wuberScan).

local _, OS = ...

-- ==== Shared Constants & Scanner State ====

-- 12-word slot rotation: round 1 omits suffix, rounds 2..34 append numeric suffix (cap slot 400).
local SLOT_WORDS = {
  "Ride", "Lift", "Road", "Trip", "Fare", "Route",
  "Wheel", "Lane", "Mile", "Path", "Hop", "Way",
}

-- WoW channel notice tokens treated as channel refusals or join failures.
local REFUSAL_EVENTS = {
  WRONG_PASSWORD = 1,
  CHANNEL_PASSWORD_REQUEST = 1,
  NOT_ALLOWED_IN_CHANNEL = 1,
  BANNED = 1,
  CHANNEL_FULL = 1,
  THROTTLED = 1,
  INVALID_NAME = 1,
  MUTED = 1,
  NO_CHAT_PERMISSION = 1,
}

-- Live diagnostic scanner state exposed on OS._wuberScan (preserved verbatim for tests/probes):
--   top-level: a=active, b=bucketsByLower, c=rulesetCode, f=faction, l=leavingUntil,
--              r=rulesetName, s=slots[1..12], t=timers, x=tempJoinedByLower
--   bucket:    n=name, md=matchedDrivers, mn=matchedCount, od=otherRulesetDrivers, on=otherCount,
--              pr=peers, pn=peerCount, sm=sampleNames, p=preExisting, j=joined, d=disabled,
--              c=capHit, r=refusalNotice
local wuberScan = { a = false, x = {}, l = {}, s = {}, b = {}, t = {} }
OS._wuberScan = wuberScan

local function isScanSuppressingChannel(lowerChan, checkLeaving)
  return (wuberScan.a and wuberScan.x[lowerChan] ~= nil)
    or (checkLeaving and wuberScan.l[lowerChan] ~= nil and OS.Now() < wuberScan.l[lowerChan])
end

local function cancelTimer(handle)
  if handle then
    handle.Cancel()
  end
  return nil
end

local function stripChannelNum(rawChan)
  return (rawChan ~= nil and not OS.IsSecret(rawChan))
    and (OS.Str(rawChan, ""):gsub("^%d+%.%s*", ""):match("^%s*(.-)%s*$") or "")
    or ""
end

local function resolveChannelToken(chanDisplay, chanName)
  local name = OS.Str(chanName, "")
  if name == "" then
    name = stripChannelNum(chanDisplay)
  end
  return name:match("^%s*(.-)%s*$") or ""
end

-- ==== Bridge Factory ====

function OS.CreateWuberCompatBridge(cfg)
  -- Hot OS helpers bound once per bridge (9/10 are in OS_HOIST_WHITELIST; only RulesetCode is not).
  local isTestMode = OS.IsTestMode
  local getChanId = OS.GetChannelIdByName
  local hideChan = OS.HideAddonChannel
  local isChanBlocked = OS.IsChanBlocked
  local hidePwd = OS.HidePwd
  local detectRuleset = OS.DetectRuleset
  local rulesetCode = OS.RulesetCode
  local cleanName = OS.CleanName
  local toKey = OS.Key
  local fullName = OS.FullName

  local slotWordIndex = {}
  for idx = 1, #SLOT_WORDS do
    slotWordIndex[SLOT_WORDS[idx]:lower()] = idx
  end

  local VALID_STATES = { open = true, busy = true, paused = true, offline = true }
  local minPrice = cfg.minPrice or 0
  local useHelper = (cfg.useHelper == true)

  -- Reusable scratch tables for slot-vote tallying and memoized channel names.
  local voteCounts, voteViaCh, voteLatest, slotNameCache = {}, {}, {}, { A = {}, H = {} }

  local chanPrefix = cfg.chanPrefix
  local chanPrefixLower = chanPrefix:lower()
  local legacyChan = cfg.legacyChan
  local addonName = cfg.addonName
  local slotChanPattern = "^" .. chanPrefixLower .. "([a-z]+)([ha])(%d*)$"
  local liveDbKey = cfg.liveDbKey
  local knownDbKey = cfg.knownDbKey
  local orderDbKey = cfg.orderDbKey
  local refusedDbKey = cfg.refusedDbKey or (cfg.id .. "RefusedChannels")
  local peerBridgeId = cfg.peerBridgeId
  local isPrimaryWhisperOwner = (cfg.isPrimaryWhisperOwner == true)

  -- Public adapter object registered on OS.AdapterHost.
  local adapter = {
    id = cfg.id,
    label = cfg.label,
    prefix = cfg.prefix or "WUBER",
    enabledDefault = true,
    readOnly = false,
    stats = { rx = 0, tx = 0, dropped = 0 },
  }
  local host = nil
  local stats = adapter.stats

  -- Internal helper dispatch table (2-char keys keep minified release size lean and uv51 low):
  --   wb=isWuber, sb=sightingScratch, sp=stopChanPattern,
  --   lv=leaveChanSafe, ab=shouldAbort, sd=schedLookDown, fd=finishLookDown, sh=eligibleShift,
  --   ok=slotUsable, bf=buildBeaconFields, wg=inWorldGrace, se=schedNextEval, ev=evalNextSlot,
  --   tx=sendChanPkt, rp=resetReachProofs, rc=nextRefusalCooldown, nl=nextLookDownAt,
  --   rf=isRefused, cn=cancelPendingNext, fp=flushPendingRefusals, ds=isChanDisabled,
  --   jc=joinCooldownRem, sf=syncRefusalsFromDb, cf=clearPersistRefusal, lx=leaveNextWithClose,
  --   mr=mirrorToNext, fg=flushGossipToQueue, ss=getSlotStats, nf=isNotFound, ou=inOutageRest,
  --   rb=getRefusedDb, fx=failNextSlot, fc=freeChanSlots, cq=sendColdNextQ, pb=startProbeStep,
  --   fu=firstUsableSlot, td=tryLookDown, ui=isUiShown, l3=leaveUpToThree, u1=unblockSlot1,
  --   pf=isPersistedRefused, pv=pickVotedSlot, ob=observeDriverSlot, pd=sendLookDownProbeD,
  --   ed=schedEarlyLookDown, sq=sendTableQ, tn=teardownShift, bq=buildColdQFields,
  --   dp=decodePackedPeer, uf=persistRefusal, db=touchLiveDb, nu=nextUsableAfter,
  --   cx=checkPassiveNext, aw=armEchoWatch, om=onEchoMissed, po=promoteFailover,
  --   rq=replyChanQWhisper, pk=promoteKeepAlive, ip=ingestRelayPeers, rv=recordDriverVer,
  --   il=ingestPeerList, bc=rebroadcastShift, ow=ownsWhisper, np=noteChanPeer, rw=replyWhisperQ,
  --   onD/onX/onQ/onK/onW/onWh=HandleMessage packet sub-handlers.
  local A = {
    wb = (cfg.id == "wuber"),
    sb = { readOnly = false },
    sp = "^" .. chanPrefixLower .. "stop[ha]%d+$",
  }

  -- Per-instance runtime state (2-char keys keep minified release size lean):
  --   Live:   ch=liveChan, sl=liveSlot, lk=locked, mj=needsManualJoin, lc=lastTargetChan,
  --           lp=lastPingedSlot, ph=pendingHopSlot, cd=conflictDisabled, ls=loginSettled,
  --           ja=joinedAt, oe=lastOwnEchoAt, oh=lastOtherHeardAt, db=liveDbSavedAt,
  --           fc=lastFaction, sp=sawPeerTraffic
  --   Walk:   ws=walkSlot, li=slotScanLimit, wi=walkInit, ww=walkWrapped, aw=allRefusedWait,
  --           jd=joinDeferred, ld=loginDeferred, ly=loginSettlePending, nj=nextJoinAt,
  --           jc=joiningChan, rc=replacingChan, dp=delayedPingChan, ca=capHit,
  --           hj=hadJoinDeferred, hl=hadLockTimer
  --   Next:   nc=nextChan, ns=nextSlot, pn=pendingNextChan, pq=pendingNextSlot,
  --           nv=nextVoice (explicit bool), pv=pendingNextVoice (explicit bool), nm=nextMirrored,
  --           nq=nextColdQSent, np=nextPeerHeardAt, nu=nextVoiceClearAt, na=nextActiveAt,
  --           lm=lastNextMirrorAt
  --   Probe/Watch/WD:
  --           pc=probeChan, px=probeSlot, pp=probePrevChan, pb=probeCleanupPending,
  --           nl=nextLookDownAt, ds=lookDownStep, s1=slot1Since, et=earlyLookDownTries,
  --           em=echoMissCount, ou=outageUntil, fo=failoverStartedAt, ea=echoArmedAt,
  --           lf=lockPollFails, we=worldEnteredAt, lg=loading, is=initShiftSent,
  --           sc=lastSelfCloseAt, wr=lastWhisperReplyAt, ba=lastBroadcastAt,
  --           dr=lastWdRoundAt, tq=lastTableQAt, wd=lastWdSentAt, qk=lastTableQKey,
  --           lr=lastPruneAt, sq=lastOrderSeq, hg=helperGossipSeeded
  --   Timers: tw=walk, tl=lock, tj=joinFail, td=delayedPing, tr=allRefused, te=nextEval,
  --           tm=mirrorDebounce, tk=lookDown, tp=probe, tx=echoWatch, tf=failover,
  --           tc=chanQReply, tz=wdDrain, ts=loginSettle
  --   Maps:   cu=cooldownUntil, ck=cooldownKind, cs=cooldownStrikes, pr=pendingRefusals,
  --           ir=importedRefusals, qp=lastQueuePos, ps=peerSlots, cp=chanPeers, so=senderOrders,
  --           dd=driverDest, dv=driverVersions, ha=heardAt, gd=gossipDrivers, nf=notFoundUntil,
  --           wt=wdSentAt, qt=tableQSentAt, wl=wdSendTimes, wq=wdQueue, rt=whisperReplyAt,
  --           sr=whisperSeenRaw, ct=coldQTags, pt=probeTriedAt, cl=chanQReplyTimes,
  --           cr=chanQPerRider, ec=evictCooldown, jp=joinPendingAt
  --   Counts: vc=versionCount, hc=heardCount, ny=notFoundCount, py=peerSlotCount,
  --           dc=destCount, oc=senderOrderCount (vc/hc/ny/py/dc indexed dynamically by boundedInsert)
  local s = {
    ws = 1, li = 48, oc = 0, nj = 0, sq = 0, ja = 0, oe = 0, oh = 0,
    wd = -1, dr = -15, tq = -45, ba = -15, sc = -999, wr = -999,
    db = 0, lr = 0, ls = false, dc = 0, vc = 0, hc = 0, ny = 0, py = 0,
    qk = "", na = 0, lm = -15, nm = false, nv = false, pv = false, nq = false,
    np = 0, nu = 0, lf = 0, nl = 0, ds = 0, s1 = 0, et = 0, pb = false,
    ea = 0, em = 0, fo = 0, we = -999, ou = 0,
    cu = {}, ck = {}, cs = {}, pr = {}, ir = {}, qp = {}, ps = {}, cp = {},
    so = {}, dd = {}, dv = {}, ha = {}, gd = {}, nf = {}, wt = {}, qt = {},
    wl = {}, wq = {}, rt = {}, sr = {}, ct = {}, pt = {}, cl = {}, cr = {},
    ec = {}, jp = {},
  }

  -- ==== Basic Predicates, Clock & Packet Codec ====

  function A.sh()
    if not (OS.Driver and OS.Driver.IsBroadcasting and OS.Driver.IsBroadcasting()) then
      return nil
    end
    local shift = OS.Driver.GetShift and OS.Driver.GetShift()
    return type(shift) == "table"
      and shift.warlockOpen ~= false
      and math.floor(OS.Num(shift.price, 0)) >= minPrice
      and shift
      or nil
  end

  local function isBlocked(name, role)
    return OS.Block and OS.Block.IsBlocked(name, role)
  end

  local function isDriving()
    return A.sh() ~= nil
  end

  local function emitNetworksChanged()
    OS.Emit("NETWORKS_CHANGED")
  end

  local function sortNewestFirst(left, right)
    return left.ts > right.ts
  end

  local function getDbStats()
    OS.EnsureDB()
    return OS.db.stats
  end

  local function incStat(statKey)
    local dbStats = getDbStats()
    dbStats[statKey] = (dbStats[statKey] or 0) + 1
  end

  local function countNonZeroStat(val, statKey)
    if val and val ~= "" and val ~= "0" then
      incStat(statKey)
    end
  end

  local function getServerEpoch()
    local ts = OS.Epoch()
    if type(GetServerTime) == "function" then
      local ok, srv = pcall(GetServerTime)
      if ok and not OS.IsSecret(srv) and type(srv) == "number" and srv > 0 and srv == srv then
        ts = srv
      end
    end
    return math.floor(ts)
  end

  local function orderClock()
    return math.max(1, getServerEpoch() - 1793491200)
  end

  local function lookupCaseInsensitive(tbl, key)
    if type(tbl) ~= "table" or type(key) ~= "string" or key == "" then
      return nil
    end
    if tbl[key] ~= nil then
      return tbl[key]
    end
    local upperKey = key:upper()
    if tbl[upperKey] ~= nil then
      return tbl[upperKey]
    end
    local lowerKey = key:lower()
    for k, v in pairs(tbl) do
      if type(k) == "string" and k:lower() == lowerKey then
        return v
      end
    end
    return nil
  end

  -- Encodes wire payload capped at 250 bytes, trimming D note/realm/dest fields before hard-truncating.
  local function encodePacket(kind, fields)
    local parts = { kind, tostring(OS.PROTO) }
    local maxLen = (kind == "S") and 64 or 48
    for idx = 1, #fields do
      parts[idx + 2] = OS.Sanitize(fields[idx], maxLen)
    end
    local wire = table.concat(parts, "~")
    if #wire > 250 and kind == "D" then
      for _, trimIdx in ipairs({ 25, 17, 3 }) do
        if #wire <= 250 then
          break
        end
        local val = parts[trimIdx]
        if val and val ~= "" then
          local excess = #wire - 250
          parts[trimIdx] = (excess >= #val) and "" or OS.TruncUtf8(val, #val - excess)
          wire = table.concat(parts, "~")
        end
      end
    end
    return (#wire > 250) and OS.TruncUtf8(wire, 250) or wire
  end

  local function parseStrictCopper(raw)
    local trimmed = type(raw) == "string" and (raw:match("^%s*(.-)%s*$") or "") or ""
    return (trimmed ~= "" and trimmed:find("^%d+$") ~= nil) and OS.OptNum(trimmed) or nil
  end

  local function isEnabled()
    return host and host.IsEnabled(adapter.id)
  end

  local function isLiveJoined()
    return s.ch ~= nil and getChanId(s.ch) > 0
  end

  local function hasSecondaryJoined()
    return s.nc ~= nil
      and (not s.ch or s.nc:lower() ~= s.ch:lower())
      and getChanId(s.nc) > 0
  end

  function A.bc()
    adapter:BroadcastShift(OS.Driver.GetShift())
  end

  -- Builds Q payload; leaves legacy priority slot 3 empty and advertises wire-compat version 2.6.5.
  local function buildQueryFields(modeFlag, nonce)
    return { s.sp and "1" or "", "", "", "", modeFlag or "", "", "2.6.5", nonce }
  end

  local function isLockedAndJoined()
    return s.lk and isLiveJoined()
  end

  local function countDropped()
    stats.dropped = stats.dropped + 1
  end

  -- Never cached permanently: tests and coexistence flows may toggle standalone addon state at runtime.
  local function isConflictLoaded()
    local ext = adapter.id == "wuber" and _G.Wuber or (adapter.id == "wyft" and _G.Wyft or nil)
    if type(ext) == "table" and not OS.IsSecret(ext) then
      return true
    end
    local fn = (type(C_AddOns) == "table" and not OS.IsSecret(C_AddOns)
      and type(C_AddOns.IsAddOnLoaded) == "function" and C_AddOns.IsAddOnLoaded)
      or (type(IsAddOnLoaded) == "function" and IsAddOnLoaded)
    if not fn then
      return false
    end
    local ok, loaded = pcall(fn, addonName)
    return (ok and not OS.IsSecret(loaded) and loaded) and true or false
  end
  adapter.IsConflictLoaded = isConflictLoaded

  local function shouldSuppressChannelOps()
    return isTestMode() or not isEnabled() or isConflictLoaded()
  end

  local function leaveIfDifferent(chan, keepLower)
    if chan and chan:lower() ~= keepLower then
      A.lv(chan)
    end
  end

  function adapter.ResetReachProofs()
    s.oe, s.oh = 0, 0
  end

  function A.lv(chan)
    if chan and not isConflictLoaded() then
      return OS.LeaveChan(chan)
    end
  end

  A.rp = adapter.ResetReachProofs
  A.ds = OS.IsChannelDisabled

  -- Dynamic lookup preserved so tests can mock OS.GetChannelSlotStats at runtime.
  function A.ss()
    return type(OS.GetChannelSlotStats) == "function" and OS.GetChannelSlotStats() or nil
  end

  function A.nf(key, now)
    local untilTs = s.nf[key]
    return untilTs and now < untilTs and untilTs <= now + 360
  end

  -- ==== Sender Ordering & Channel Slot Codec ====

  local function nextOrderSeq()
    local dbStats, clk = getDbStats(), orderClock()
    local ceiling = clk + 120
    s.sq = math.min(
      ceiling,
      math.max(math.min(ceiling, s.sq), math.min(ceiling, math.floor(OS.Num(dbStats[orderDbKey], 0))), clk - 1) + 1
    )
    dbStats[orderDbKey] = s.sq
    return s.sq
  end

  local function acceptSenderOrder(senderKey, rawOrd, isClose)
    local ord = OS.OptNum(rawOrd)
    if ord == nil or ord <= 0 then
      return true
    end
    ord = math.floor(ord)
    local clk, now = orderClock(), OS.Now()
    if ord > clk + 86400 then
      return false
    end
    local entry = s.so[senderKey]
    if entry and entry.ahead and (now - entry.ts) > 120 then
      s.so[senderKey], entry, s.oc = nil, nil, math.max(0, s.oc - 1)
    end
    if entry then
      if ord < entry.ord or (ord == entry.ord and entry.isX and not isClose) then
        return false
      end
    else
      if s.oc >= 200 then
        local kept, oldestKey, oldestTs = 0, nil, nil
        for k, item in pairs(s.so) do
          if (now - item.ts) > (item.ahead and 120 or 900) then
            s.so[k] = nil
          else
            kept = kept + 1
            if not oldestTs or item.ts < oldestTs then
              oldestTs, oldestKey = item.ts, k
            end
          end
        end
        if kept >= 200 and oldestKey then
          s.so[oldestKey], kept = nil, kept - 1
        end
        s.oc = kept
      end
      entry = {}
      s.so[senderKey], s.oc = entry, s.oc + 1
    end
    entry.ord = ord
    entry.ts = now
    entry.isX = isClose and true or false
    entry.ahead = ord > (clk + 120)
    return true
  end

  local function isInCooldown(lowerChan)
    local untilTs = s.cu[lowerChan]
    if not untilTs then
      return false
    end
    if OS.Now() > untilTs then
      s.cu[lowerChan], s.ck[lowerChan] = nil, nil
      return false
    end
    return true
  end

  adapter.RulesetCode = rulesetCode

  local function slotName(slot, faction)
    if type(slot) ~= "number" or slot < 1 or slot > 400 then
      return nil
    end
    local fac = faction or OS.PlayerFaction()
    local cache = slotNameCache[fac]
    if not cache then
      return nil
    end
    local cached = cache[slot]
    if cached then
      return cached
    end
    local round = math.floor((slot - 1) / 12) + 1
    cached = chanPrefix .. SLOT_WORDS[((slot - 1) % 12) + 1] .. fac .. (round == 1 and "" or tostring(round))
    cache[slot] = cached
    return cached
  end

  local function parseSlotChan(rawName)
    local fac = OS.PlayerFaction()
    if fac ~= "A" and fac ~= "H" then
      return nil
    end
    local word, facChar, roundStr = OS.Str(rawName, ""):lower():match(slotChanPattern)
    local wordIdx = (word and facChar == fac:lower()) and slotWordIndex[word] or nil
    local round = wordIdx and ((roundStr == "") and 1 or tonumber(roundStr)) or nil
    if not round or round < 1 or round > 34 or (roundStr ~= "" and round < 2) then
      return nil
    end
    local slot = (round - 1) * 12 + wordIdx
    return (slot >= 1 and slot <= 400) and slot or nil
  end

  local function expandScanLimit(slot)
    if type(slot) == "number" and slot > s.li and slot <= 400 then
      s.li = math.min(400, math.ceil(slot / 12) * 12)
    end
  end

  local function findJoinedSlot(skipRefused)
    local bestSlot, bestName = nil, nil
    if skipRefused then
      A.sf(isDriving())
    end
    OS.ScanChanList(function(chanId, chanName, disabled)
      if not disabled and type(chanId) == "number" and chanId > 0 then
        local slot = parseSlotChan(chanName)
        if slot and (not bestSlot or slot < bestSlot) then
          local lowerChan = skipRefused and chanName:lower()
          if not skipRefused or (not isInCooldown(lowerChan) and not A.rf(lowerChan, true)) then
            bestSlot, bestName = slot, slotName(slot)
          end
        end
      end
    end)
    if bestSlot then
      expandScanLimit(bestSlot)
      return bestSlot, bestName
    end
    for slot = 1, s.li do
      local name = slotName(slot)
      if name then
        local lowerChan = skipRefused and name:lower()
        if (not skipRefused or (not isInCooldown(lowerChan) and not A.rf(lowerChan, true)))
          and getChanId(name) > 0
        then
          return slot, name
        end
      end
    end
    return nil, nil
  end

  -- ==== Channel Lifecycle, State Reset & Bounded Caches ====

  local function clearNextState()
    s.te = cancelTimer(s.te)
    s.tm = cancelTimer(s.tm)
    s.tf = cancelTimer(s.tf)
    s.nc, s.ns, s.pn, s.pq = nil, nil, nil, nil
    s.na, s.nm, s.fo, s.nv, s.pv, s.nq, s.nu = 0, false, 0, false, false, false, 0
  end

  function A.cn(keepSlot)
    if s.pn and s.pq ~= keepSlot then
      A.lv(s.pn)
    end
    s.te = cancelTimer(s.te)
    s.pn, s.pq, s.pv, s.fo = nil, nil, false, 0
  end

  function A.jc(now)
    if s.nj > now + 4 then
      s.nj = now
    end
    return s.nj - now
  end

  function A.ou(now)
    return now < (s.ou or 0) and s.ou <= now + 120
  end

  function A.l3(c1, c2, c3)
    if not isTestMode() then
      A.lv(c1)
      if c2 ~= c1 then
        A.lv(c2)
      end
      if c3 ~= c1 and c3 ~= c2 then
        A.lv(c3)
      end
    end
  end

  function A.ok(chan, skipSync)
    local lowerChan = chan and chan:lower()
    return lowerChan and not isInCooldown(lowerChan) and not A.rf(lowerChan, skipSync) and not A.ds(chan) or false
  end

  local function evictIdleBridgeChans(keepLower)
    if isConflictLoaded() or not (type(OS.LeaveChan) == "function") then
      return false
    end
    local evicted, now = false, OS.Now()
    local function tryLeave(chan)
      local lowerChan = chan:lower()
      local lastEvict = s.ec[lowerChan]
      if lowerChan ~= keepLower
        and not A.ds(chan)
        and not (lastEvict and now >= lastEvict and now - lastEvict < 120)
        and OS.LeaveChan(chan)
      then
        s.ec[lowerChan], evicted = now, true
      end
    end
    if isLiveJoined() then
      tryLeave(s.ch)
    end
    if s.nc and s.nc:lower() ~= keepLower then
      if getChanId(s.nc) > 0 then
        tryLeave(s.nc)
      end
      clearNextState()
    end
    OS.ScanChanList(function(_, chanName, disabled)
      if not disabled and parseSlotChan(chanName) and not (A.wb and wuberScan.a and wuberScan.x[chanName:lower()]) then
        tryLeave(chanName)
      end
    end)
    return evicted
  end

  local function cancelAllTimers(includeGlobal)
    s.tw = cancelTimer(s.tw)
    s.tl = cancelTimer(s.tl)
    s.tj = cancelTimer(s.tj)
    s.td = cancelTimer(s.td)
    s.tr = cancelTimer(s.tr)
    s.te = cancelTimer(s.te)
    s.tm = cancelTimer(s.tm)
    s.tk = cancelTimer(s.tk)
    s.tp = cancelTimer(s.tp)
    s.tx = cancelTimer(s.tx)
    s.tf = cancelTimer(s.tf)
    if includeGlobal then
      s.tc = cancelTimer(s.tc)
      s.tz = cancelTimer(s.tz)
      s.ts = cancelTimer(s.ts)
    end
  end

  local function markChannelCapHit()
    s.ca = true
    OS.NoteChannelCapHit()
    cancelAllTimers(false)
    A.cn()
    s.jc, s.rc, s.dp, s.mj = nil, nil, nil, (s.ch == nil)
    emitNetworksChanged()
  end

  -- Forward declarations for mutually recursive walk/lock/connect helpers.
  local ensureWalkJoined
  local armLockTimeout
  local advanceWalkSlot
  local ensureConnected

  local function enterConflictSuppression()
    cancelAllTimers(false)
    s.ch, s.sl, s.lk, s.jc, s.rc, s.dp, s.mj, s.cd = nil, nil, false, nil, nil, nil, true, true
    s.pc, s.px, s.pp, s.em = nil, nil, nil, 0
    clearNextState()
    A.rp()
    emitNetworksChanged()
  end

  local function checkConflictReset()
    if not isConflictLoaded() then
      return false
    end
    if not s.cd then
      enterConflictSuppression()
    else
      cancelAllTimers(false)
    end
    return true
  end

  function A.ab()
    return isTestMode() or not isEnabled() or checkConflictReset()
  end

  function A.u1(slot, votes)
    if slot == 1 and votes >= 3 then
      local chan = slotName(1)
      local lowerChan = chan and chan:lower()
      if lowerChan and s.ck[lowerChan] ~= "lock" then
        s.cu[lowerChan], s.ck[lowerChan] = nil, nil
      end
    end
  end

  -- Inserts into a 250-entry bounded map, evicting expired or oldest entries.
  -- countKey MUST match a counter key on `s` ("vc", "hc", "ny", "py", or "dc").
  local function boundedInsert(tbl, countKey, key, val, ttl, isExpiryMap, now)
    if tbl[key] == nil then
      local nextCount = (s[countKey] or 0) + 1
      if nextCount >= 250 then
        local kept, oldestKey, oldestTs = 0, nil, nil
        for k, entry in pairs(tbl) do
          local ts = (countKey == "dc") and s.ha[k]
            or (isExpiryMap and entry or (type(entry) == "table" and entry.ts or entry))
          if type(ts) ~= "number"
            or (isExpiryMap and (now >= ts or ts > now + ttl))
            or (not isExpiryMap and (now < ts or (now - ts) > ttl))
          then
            tbl[k] = nil
            if countKey == "dc" then
              s.sr[k] = nil
            end
          else
            kept = kept + 1
            if not oldestTs or ts < oldestTs then
              oldestTs, oldestKey = ts, k
            end
          end
        end
        if kept >= 250 and oldestKey then
          tbl[oldestKey], kept = nil, kept - 1
          if countKey == "dc" then
            s.sr[oldestKey] = nil
          end
        end
        nextCount = kept + 1
      end
      s[countKey] = nextCount
    end
    tbl[key] = val
  end

  local function pruneStateTables(now)
    if (now - s.lr) < 60 and now >= s.lr then
      return
    end
    s.lr = now
    local nfCount, heardCount, slotCount, destCount, verCount = 0, 0, 0, 0, 0
    for k, exp in pairs(s.nf) do
      if now >= exp or exp > now + 360 then
        s.nf[k] = nil
      else
        nfCount = nfCount + 1
      end
    end
    for k, ts in pairs(s.wt) do
      if now < ts or now - ts >= 60 then
        s.wt[k] = nil
      end
    end
    for k, ts in pairs(s.qt) do
      if now < ts or now - ts >= 60 then
        s.qt[k] = nil
      end
    end
    for k, ts in pairs(s.ct) do
      if now < ts or now - ts >= 30 then
        s.ct[k] = nil
      end
    end
    for k, entry in pairs(s.gd) do
      if now < entry.ts or now - entry.ts > 900 then
        s.gd[k] = nil
      end
    end
    for k, ts in pairs(s.ha) do
      if now < ts or now - ts > 3600 then
        s.ha[k] = nil
      else
        heardCount = heardCount + 1
      end
    end
    for k, entry in pairs(s.so) do
      if now < entry.ts or (now - entry.ts) > (entry.ahead and 120 or 900) then
        s.so[k], s.oc = nil, math.max(0, s.oc - 1)
      end
    end
    for k, entry in pairs(s.ps) do
      if now < entry.ts or now - entry.ts > 600 then
        s.ps[k] = nil
      else
        slotCount = slotCount + 1
      end
    end
    for k in pairs(s.dd) do
      local ts = s.ha[k]
      if not ts or now < ts or now - ts > 900 then
        s.dd[k], s.sr[k] = nil, nil
      else
        destCount = destCount + 1
      end
    end
    for k in pairs(s.sr) do
      local ts = s.ha[k]
      if not ts or now < ts or now - ts > 660 or not s.dd[k] then
        s.sr[k] = nil
      end
    end
    for k, entry in pairs(s.dv) do
      if now < entry.ts or now - entry.ts > 600 then
        s.dv[k] = nil
      else
        verCount = verCount + 1
      end
    end
    s.ny, s.hc, s.py, s.dc, s.vc = nfCount, heardCount, slotCount, destCount, verCount
  end

  local function resetBridgeState(clearDiscovery)
    s.ws, s.li, s.wi, s.ww, s.ja, s.oc, s.py = 1, 48, false, false, 0, 0, 0
    s.ch, s.sl, s.lc, s.lp, s.ph, s.jc, s.rc, s.dp = nil, nil, nil, nil, nil, nil, nil, nil
    s.lk, s.mj, s.cd, s.aw, s.jd, s.hl, s.hj = false, false, isConflictLoaded(), false, false, false, false
    s.lm, s.np, s.lf = -15, 0, 0
    s.pc, s.px, s.pp = nil, nil, nil
    s.nl, s.ds, s.s1, s.et, s.pb, s.ea, s.em, s.ou = 0, 0, 0, 0, false, 0, 0, 0
    s.cu, s.ck, s.cs, s.pr, s.ir, s.ps, s.cp, s.so = {}, {}, {}, {}, {}, {}, {}, {}
    s.pt, s.cl, s.cr, s.ec, s.jp = {}, {}, {}, {}, {}
    clearNextState()
    cancelAllTimers(false)
    if clearDiscovery then
      A.rp()
      s.wq, s.sr, s.dv, s.ct, s.qt, s.wt, s.ha, s.gd, s.dd, s.nf = {}, {}, {}, {}, {}, {}, {}, {}, {}, {}
      s.vc, s.hc, s.dc, s.ny, s.qk, s.hg, s.is = 0, 0, 0, 0, "", false, false
    end
  end

  local function syncFactionChange(skipConnect)
    local fac = OS.PlayerFaction()
    if s.fc ~= fac then
      local changed = (s.fc ~= nil and s.fc ~= "")
      s.fc = fac
      if changed then
        local oldLive, oldNext, oldProbe = s.ch, s.nc, s.pc
        resetBridgeState(true)
        s.ca, s.db, s.lr, s.tz = false, 0, 0, cancelTimer(s.tz)
        A.l3(oldLive, oldNext, oldProbe)
        if host and type(host.ClearAdapterSightings) == "function" then
          host.ClearAdapterSightings(adapter.id)
        end
        emitNetworksChanged()
        if not skipConnect and not A.ab() and fac ~= "" and not s.lg then
          ensureConnected()
        end
      end
    end
  end

  -- ==== Ruleset DB Keys, Optional Helper Seeding & Refusal Persistence ====

  local function getBucketKey()
    local fac = OS.PlayerFaction()
    if fac ~= "A" and fac ~= "H" then
      return nil
    end
    local ruleset = detectRuleset()
    return (ruleset ~= "" and ruleset or "auto") .. "|" .. fac
  end

  local function readHelperSection()
    if not useHelper then
      return nil, nil
    end
    local data = _G.WuberHelperData
    if OS.IsSecret(data) or type(data) ~= "table" then
      return nil, nil
    end
    local fac, ruleset = OS.PlayerFaction(), detectRuleset()
    if fac == "" or ruleset == "" then
      return data, nil
    end
    local chans = not OS.IsSecret(data.channels) and type(data.channels) == "table" and data.channels or nil
    local byRuleset = chans and lookupCaseInsensitive(chans, ruleset) or nil
    local byFac = type(byRuleset) == "table"
      and (byRuleset[fac] or byRuleset[fac == "A" and "Alliance" or "Horde"])
      or nil
    return data, type(byFac) == "table" and byFac or nil
  end

  local function readHelperLiveSlot()
    local root, section = readHelperSection()
    if not section or OS.IsSecret(section.live) then
      return nil, 0
    end
    local live = section.live
    local chanRef = type(live) == "table" and (live.channel or live.name)
      or (type(live) == "string" and live)
      or (type(live) == "number" and slotName(math.floor(OS.Num(live, 0))))
      or nil
    local rawTs = (type(live) == "table" and (live.made or live.ts or live.updatedAt))
      or section.made or section.ts or section.updatedAt
      or (root and (root.made or root.ts or root.updatedAt))
    local epochNow = OS.Epoch()
    local ts = rawTs ~= nil and OS.Num(rawTs, 0) or 0
    if rawTs ~= nil and not (ts > 0 and ts <= (epochNow + 300) and (epochNow - ts) <= 21600) then
      return nil, 0
    end
    local slot = parseSlotChan(chanRef)
    local name = slot and slotName(slot) or nil
    if slot and A.ok(name) then
      expandScanLimit(slot)
      return slot, ts
    end
    return nil, 0
  end

  function A.rb()
    local bucketKey = getBucketKey()
    if not bucketKey then
      return nil
    end
    local dbStats, srvNow = getDbStats(), getServerEpoch()
    if type(dbStats[refusedDbKey]) ~= "table" then
      dbStats[refusedDbKey] = {}
    end
    if type(dbStats[refusedDbKey][bucketKey]) ~= "table" then
      dbStats[refusedDbKey][bucketKey] = {}
    end
    local refused = dbStats[refusedDbKey][bucketKey]
    for chanLower, ts in pairs(refused) do
      if type(ts) ~= "number" or ts <= 0 or ts > (srvNow + 300) or (srvNow - ts) > 21600 then
        refused[chanLower] = nil
      end
    end
    return refused, srvNow
  end

  function A.sf(includeSlot1)
    local refused, srvNow = A.rb()
    if not refused then
      return false
    end
    local now, importedAny = OS.Now(), false
    for chanLower, ts in pairs(refused) do
      local rem = 21600 - (srvNow - ts)
      if rem > 0 and (includeSlot1 or parseSlotChan(chanLower) ~= 1) then
        importedAny = true
        if not s.ir[chanLower] then
          s.ir[chanLower] = true
          local untilTs = now + math.min(rem, 1800)
          if not s.cu[chanLower] or s.cu[chanLower] < untilTs then
            s.cu[chanLower], s.ck[chanLower] = untilTs, "refused"
          end
        end
      end
    end
    return importedAny
  end

  function A.rf(lowerChan, skipSync)
    if lowerChan == "" then
      return false
    end
    if not skipSync then
      A.sf(isDriving())
    end
    return isInCooldown(lowerChan) and s.ck[lowerChan] == "refused"
  end

  function A.pf(lowerChan)
    if lowerChan == "" then
      return false
    end
    local refused = A.rb()
    return refused ~= nil and refused[lowerChan] ~= nil
  end

  function A.uf(lowerChan)
    if lowerChan ~= "" then
      local refused, srvNow = A.rb()
      if refused then
        refused[lowerChan] = srvNow
      end
    end
  end

  function A.cf(lowerChan)
    if lowerChan ~= "" then
      local refused = A.rb()
      if refused then
        refused[lowerChan] = nil
      end
      s.pr[lowerChan], s.ir[lowerChan] = nil, nil
    end
  end

  function A.fp()
    if not next(s.pr) then
      return
    end
    local liveLower = s.ch and s.ch:lower() or ""
    for chanLower in pairs(s.pr) do
      if chanLower ~= liveLower then
        A.uf(chanLower)
      end
    end
    s.pr = {}
  end

  function A.wg()
    return s.lg or (s.we > 0 and (OS.Now() - s.we) < 30)
  end

  function A.rc(lowerChan, slot)
    local strikes = (s.cs[lowerChan] or 0) + 1
    s.cs[lowerChan] = strikes
    if slot == 1 or strikes == 1 then
      return 1800
    end
    return strikes == 2 and 7200 or 28800
  end

  function A.fu()
    A.sf(isDriving())
    for slot = 1, 400 do
      local chan = slotName(slot)
      if A.ok(chan, true) then
        return slot, chan
      end
    end
    return 1, slotName(1)
  end

  -- ==== Primary Channel Walk, Lock & Adoption ====

  local function pickInitialWalkSlot()
    A.sf(isDriving())
    if isDriving() then
      return A.fu()
    end
    if isLockedAndJoined() and not isInCooldown(s.ch:lower()) and not A.rf(s.ch:lower(), true) then
      local slot = parseSlotChan(s.ch)
      if slot then
        expandScanLimit(slot)
        return slot
      end
    end
    local epochNow, dbSlot, dbTs = OS.Epoch(), nil, 0
    local liveDb = OS.db and OS.db.stats and OS.db.stats[liveDbKey]
    local bucketKey = getBucketKey()
    if type(liveDb) == "table" and bucketKey then
      local saved = liveDb[bucketKey]
      local slot = parseSlotChan(type(saved) == "table" and saved.name or (type(saved) == "string" and saved or nil))
      local chan = slot and slotName(slot) or nil
      if slot and A.ok(chan, true) then
        local savedTs = type(saved) == "table" and OS.Num(saved.ts, 0) or 0
        local validTs = (savedTs > 0 and savedTs <= (epochNow + 300)) and savedTs or 0
        if validTs > 0 and (epochNow - validTs) <= 1800 then
          dbSlot, dbTs = slot, validTs
        end
      end
    end
    local helperSlot, helperTs = readHelperLiveSlot()
    if helperSlot and helperTs > dbTs then
      expandScanLimit(helperSlot)
      return helperSlot
    end
    if dbSlot then
      expandScanLimit(dbSlot)
      return dbSlot
    end
    local joinedSlot = findJoinedSlot(true)
    if joinedSlot then
      return joinedSlot
    end
    if helperSlot then
      expandScanLimit(helperSlot)
      return helperSlot
    end
    return A.fu()
  end

  ensureConnected = function(allowWdFallback)
    if checkConflictReset() then
      return
    end
    if isChanBlocked() or s.ld or s.lg or OS.PlayerFaction() == "" then
      s.jd = true
      return
    end
    local chanId, _, freshlyJoined = ensureWalkJoined()
    if chanId > 0 and isDriving() and (not s.is or s.oe == 0) then
      A.bc()
    end
    if chanId > 0 and not freshlyJoined and not s.lk and s.lp ~= s.sl then
      s.lp = s.sl
      adapter:Ping()
    elseif allowWdFallback then
      adapter:WhisperDiscoveryRound(false)
    end
  end

  local function armJoinTimeout(chan, slot, prevChan)
    if s.lg then
      s.hj = true
      return
    end
    if prevChan and prevChan:lower() ~= chan:lower() then
      s.rc = prevChan
    end
    s.jc, s.mj, s.tj = chan, false, cancelTimer(s.tj)
    s.tj = OS.After(4, function()
      s.tj = nil
      if s.jc ~= chan then
        return
      end
      s.jc, s.rc = nil, nil
      if isTestMode() or s.lk or not isEnabled() then
        return
      end
      if isChanBlocked() or s.lg then
        s.jd = true
        return
      end
      if getChanId(chan) > 0 then
        return
      end
      s.ph = nil
      if A.ds(chan) then
        A.lv(chan)
      end
      if s.ca then
        s.mj = (s.ch == nil)
        emitNetworksChanged()
      elseif s.ch == nil then
        advanceWalkSlot(chan, slot, false, false)
      elseif not s.tl and s.sl then
        armLockTimeout(s.ch, s.sl)
      end
    end)
  end

  local function findNextWalkableSlot()
    if OS.PlayerFaction() == "" or s.ca then
      return false
    end
    A.sf(isDriving())
    for pass = 1, 2 do
      while s.ws <= s.li do
        if A.ok(slotName(s.ws), true) then
          return true
        end
        s.ws = s.ws + 1
      end
      if pass == 1 and not s.ww then
        s.ww, s.ws = true, 1
      else
        break
      end
    end
    local anyHardRefusal = false
    for slot = 1, s.li do
      local chan = slotName(slot)
      local lowerChan = chan and chan:lower() or ""
      if chan and ((isInCooldown(lowerChan) and s.ck[lowerChan]) or A.rf(lowerChan, true)) then
        anyHardRefusal = true
        break
      end
    end
    s.tr = cancelTimer(s.tr)
    if not anyHardRefusal then
      s.cu, s.ck, s.ww, s.ws, s.aw, s.mj = {}, {}, false, 1, true, false
      s.tr = OS.After(180, function()
        s.tr = nil
        s.aw, s.ww = false, false
      end)
      return true
    end
    s.mj = (s.ch == nil)
    emitNetworksChanged()
    adapter:WhisperDiscoveryRound(false)
    s.tr = OS.After(180, function()
      s.tr = nil
      if not isTestMode() and not s.lk and not s.ca and isEnabled() then
        s.ww, s.ws = false, 1
        ensureConnected(true)
      end
    end)
    return false
  end

  local function scheduleNextWalkAttempt(keepExisting)
    if s.lg then
      s.hj = true
      return false
    end
    if s.ca or s.ld or OS.PlayerFaction() == "" or isConflictLoaded() then
      return false
    end
    if keepExisting and s.tw then
      return true
    end
    s.tw = cancelTimer(s.tw)
    if isTestMode() or not findNextWalkableSlot() then
      return false
    end
    local now = OS.Now()
    local rem = A.jc(now)
    local delay = (rem > 0) and rem or 4
    if (s.ou or 0) > now then
      delay = math.max(delay, math.min(120, s.ou - now))
    end
    if s.nj <= now and delay <= 4 then
      s.nj = now + delay
    end
    s.tw = OS.After(delay, function()
      s.tw = nil
      if not A.ab() and not s.lk and not s.ca and not s.lg then
        ensureConnected()
      end
    end)
    return true
  end

  advanceWalkSlot = function(chan, slot, shouldLeave, reason)
    s.tl = cancelTimer(s.tl)
    s.tj = cancelTimer(s.tj)
    s.td = cancelTimer(s.td)
    s.tx = cancelTimer(s.tx)
    s.tf = cancelTimer(s.tf)
    s.lp, s.jc, s.dp, s.aw, s.em, s.fo = nil, nil, nil, false, 0, 0
    if isTestMode() then
      s.tw = cancelTimer(s.tw)
      return
    end
    local now, lowerChan, leftLive = OS.Now(), OS.Str(chan, ""):lower(), false
    local kind = (reason == true) and "refused"
      or ((reason == "lock" or reason == "refused") and reason or nil)
    if kind then
      s.lf = 0
    end
    if lowerChan ~= "" then
      local ttl
      if kind == "lock" then
        ttl = A.rc(lowerChan, slot)
      elseif kind == "refused" then
        s.pr[lowerChan] = true
        ttl = A.rc(lowerChan, slot)
      else
        ttl = isDriving() and A.rc(lowerChan, slot) or 180
      end
      s.cu[lowerChan], s.ck[lowerChan], s.cp[lowerChan] = now + ttl, kind, nil
      if s.ch and s.ch:lower() == lowerChan then
        s.ch, s.sl, s.lk, leftLive = nil, nil, false, true
        A.rp()
      end
      if s.ph and slot == s.ph then
        s.ph = nil
      end
      if shouldLeave then
        A.lv(chan)
      end
    end
    if slot and slot >= s.ws then
      s.ws = slot + 1
    elseif not slot then
      s.ws = s.ws + 1
    end
    s.nj = math.max(s.nj, now + 4)
    local scheduled = scheduleNextWalkAttempt(false)
    if leftLive and scheduled then
      emitNetworksChanged()
    end
  end

  armLockTimeout = function(chan, slot)
    if s.lk or isTestMode() or s.aw then
      return
    end
    if s.lg then
      s.hl = true
      return
    end
    s.tl = cancelTimer(s.tl)
    s.tl = OS.After(10, function()
      s.tl = nil
      if isTestMode() or s.lk or not isEnabled() then
        return
      end
      if isChanBlocked() or s.lg then
        s.jd = true
        return
      end
      if A.wg() then
        s.tl = OS.After(math.max(1, (s.we + 30) - OS.Now() + 0.5), function()
          s.tl = nil
          armLockTimeout(chan, slot)
        end)
        return
      end
      if s.ch and s.ch:lower() == chan:lower() then
        if s.oe > 0 and s.oe >= s.ja then
          return
        end
        if s.oe == 0 then
          s.lf = (s.lf or 0) + 1
          if s.lf >= 3 then
            s.lf, s.ou, s.lp = 0, OS.Now() + 120, nil
            scheduleNextWalkAttempt(false)
            return
          end
        end
        advanceWalkSlot(chan, slot, not isConflictLoaded(), false)
      end
    end)
  end

  local function saveLiveChannelDb(chan, slot)
    local bucketKey = getBucketKey()
    if not bucketKey then
      return
    end
    local epochNow, dbStats = OS.Epoch(), getDbStats()
    if type(dbStats[liveDbKey]) ~= "table" then
      dbStats[liveDbKey] = {}
    end
    dbStats[liveDbKey][bucketKey], s.db = { name = chan, slot = slot or 1, ts = epochNow }, epochNow
  end

  function A.db()
    local epochNow = OS.Epoch()
    if s.ch and (epochNow < s.db or epochNow - s.db >= 60) then
      saveLiveChannelDb(s.ch, s.sl)
    end
  end

  local function adoptJoinedChan(rawChan)
    if isConflictLoaded() then
      return
    end
    if s.lk and s.ch and not s.mj and s.fc == OS.PlayerFaction() then
      local epochNow = OS.Epoch()
      if epochNow >= s.db and (epochNow - s.db) < 60 then
        return
      end
    end
    syncFactionChange(true)
    local stripped = stripChannelNum(rawChan)
    local slot = (stripped ~= "") and parseSlotChan(stripped) or nil
    if stripped ~= "" and not slot then
      return
    end
    local chan = slot and slotName(slot) or nil
    if not chan and isLiveJoined() then
      slot = s.sl or parseSlotChan(s.ch)
      if slot then
        chan = s.ch
      end
    end
    if not chan then
      slot, chan = findJoinedSlot(false)
    end
    if not chan or getChanId(chan) <= 0 then
      return
    end
    local lowerChan = chan:lower()
    if isLockedAndJoined() and s.ch:lower() ~= lowerChan then
      return
    end
    expandScanLimit(slot)
    local epochNow = OS.Epoch()
    local changed = (not s.lk) or (not s.ch) or (s.ch:lower() ~= lowerChan) or (s.sl ~= slot) or s.mj
    if not changed and (epochNow - s.db) < 60 and epochNow >= s.db then
      return
    end
    saveLiveChannelDb(chan, slot)
    if not changed then
      return
    end
    if s.nc and s.nc:lower() == lowerChan then
      clearNextState()
    end
    s.ch, s.sl, s.lk, s.mj, s.ph, s.aw = chan, slot, true, false, nil, false
    s.dp, s.jc, s.rc, s.lf, s.cp = nil, nil, nil, 0, {}
    if slot then
      s.ws = slot
    end
    s.cu[lowerChan], s.ck[lowerChan], s.cs[lowerChan] = nil, nil, nil
    A.cf(lowerChan)
    A.fp()
    s.tw = cancelTimer(s.tw)
    s.tl = cancelTimer(s.tl)
    s.tj = cancelTimer(s.tj)
    s.td = cancelTimer(s.td)
    s.tr = cancelTimer(s.tr)
    if not s.nc then
      A.se()
    end
    emitNetworksChanged()
  end

  local function joinSlot(slot, isHop)
    if checkConflictReset() or s.ld or OS.PlayerFaction() == "" then
      return 0, nil, false
    end
    local chan, prevChan = slotName(slot), s.ch
    if not chan then
      return 0, nil, false
    end
    local lowerChan = chan:lower()
    OS.CancelPendingLeave(chan)
    expandScanLimit(slot)
    s.lc = chan
    local chanId, freshlyJoined, joinErr = getChanId(chan), false, nil
    if chanId <= 0 then
      local now = OS.Now()
      if A.jc(now) > 0.05 then
        if isHop and prevChan and prevChan:lower() ~= lowerChan then
          s.rc = prevChan
        end
        if isHop or not s.tw then
          scheduleNextWalkAttempt(true)
        end
        return 0, nil, false
      end
      local cap, slotStats = OS.Num(OS.channelCap, 20), A.ss()
      if slotStats then
        if OS.Num(slotStats.count, 0) >= cap then
          local evicted = evictIdleBridgeChans(lowerChan)
          local afterStats = evicted and A.ss() or slotStats
          if not afterStats or OS.Num(afterStats.count, 0) >= cap then
            if evicted then
              s.ch, s.sl = nil, nil
              scheduleNextWalkAttempt(false)
              emitNetworksChanged()
            else
              markChannelCapHit()
            end
            return 0, nil, false
          end
        end
      elseif not (type(OS.GetChannelSlotStats) == "function") and s.ca then
        return 0, nil, false
      end
      s.tw, s.nj, s.jp[lowerChan], freshlyJoined = cancelTimer(s.tw), now + 4, now, true
      chanId, joinErr = OS.JoinChan(chan)
      if joinErr == "channel_cap" then
        markChannelCapHit()
        return 0, nil, false
      end
    end
    if chanId > 0 then
      s.jc, s.rc, s.tj, s.ls = nil, nil, cancelTimer(s.tj), true
      if s.nc and s.nc:lower() == lowerChan then
        clearNextState()
      end
      local prevSlot = s.sl
      if s.sl ~= slot then
        s.ja = OS.Now()
      end
      s.ch, s.sl, s.mj = chan, slot, false
      if isHop then
        s.ph = nil
      end
      if slot == 1 and s.s1 == 0 then
        s.s1 = OS.Now()
      elseif slot > 1 then
        s.s1 = 0
        if isDriving() and (prevSlot == 1 or s.nl <= 0) then
          s.nl = A.nl(s.ds)
          A.sd()
        end
      end
      hideChan(chan)
      leaveIfDifferent(prevChan, lowerChan)
      armLockTimeout(chan, slot)
      s.dp, s.td = freshlyJoined and chan or nil, cancelTimer(s.td)
      if freshlyJoined then
        s.td = OS.After(3, function()
          s.td = nil
          if isTestMode() or s.lk or not isEnabled() or s.dp ~= chan then
            return
          end
          s.dp = nil
          if s.sl == slot and getChanId(chan) > 0 and s.lp ~= slot then
            s.lp = slot
            adapter:Ping()
          end
        end)
      elseif isHop and s.lp ~= slot then
        s.lp = slot
        adapter:Ping()
      end
      emitNetworksChanged()
      return chanId, chan, freshlyJoined
    end
    armJoinTimeout(chan, slot, isHop and prevChan or nil)
    return 0, nil, false
  end

  local function hopToSlot(slot)
    if A.ab() or type(slot) ~= "number" or slot < 1 or slot > 400 then
      return false
    end
    if isChanBlocked() or s.ld or s.ca or OS.PlayerFaction() == "" then
      s.jd = true
      return false
    end
    syncFactionChange(true)
    local chan = slotName(slot)
    if not A.ok(chan) or isLockedAndJoined() then
      return false
    end
    expandScanLimit(slot)
    s.lk, s.aw = false, false
    s.ws, s.wi, s.lp, s.ph = slot, true, nil, slot
    A.rp()
    cancelAllTimers(false)
    A.cn(slot)
    joinSlot(slot, true)
    return true
  end

  -- ==== Slot-Vote Election & Public Reachability Hooks ====

  function A.pv(excludeSlot, forNext, locked)
    local now = OS.Now()
    local counts, viaCh, latest = voteCounts, voteViaCh, voteLatest
    for k in pairs(counts) do
      counts[k], viaCh[k], latest[k] = nil, nil, nil
    end
    A.sf(isDriving())
    for key, entry in pairs(s.ps) do
      local chan = slotName(entry.slot)
      if now < entry.ts or (now - entry.ts) > 600 or isBlocked(key, "driver") then
        s.ps[key] = nil
      elseif A.ok(chan, true)
        or (not forNext and entry.slot == 1 and chan
          and not (isInCooldown(chan:lower()) and s.ck[chan:lower()] == "lock")
          and not A.ds(chan))
      then
        counts[entry.slot] = (counts[entry.slot] or 0) + 1
        if entry.viaCh then
          viaCh[entry.slot] = true
        end
        if not latest[entry.slot] or entry.ts > latest[entry.slot] then
          latest[entry.slot] = entry.ts
        end
      end
    end
    local bestSlot, bestCount, bestTs = nil, 0, -1
    for slot, count in pairs(counts) do
      local eligible = (slot ~= 1 or A.ok(slotName(1), true) or count >= 3)
        and (forNext and (slot ~= excludeSlot and ((viaCh[slot] and count >= 2) or count >= 3))
          or (not forNext and ((locked and count >= 3) or (not locked and (viaCh[slot] or count >= 3)))))
      if eligible then
        expandScanLimit(slot)
        local ts = latest[slot] or 0
        if count > bestCount or (count == bestCount and ts > bestTs) then
          bestSlot, bestCount, bestTs = slot, count, ts
        end
      end
    end
    return bestSlot, bestCount, counts
  end

  function A.ob(key, slotVal, chatType, price)
    if not key or key == "" or isBlocked(key, "driver") then
      return false
    end
    if chatType ~= "CHANNEL" and price ~= nil and price < minPrice then
      return false
    end
    local slot = OS.OptNum(slotVal)
    if slot == nil then
      return false
    end
    slot = math.floor(slot)
    if slot < 1 or slot > 400 then
      return false
    end
    local now, viaCh, existing = OS.Now(), (chatType == "CHANNEL"), s.ps[key]
    if viaCh then
      expandScanLimit(slot)
    end
    if existing then
      existing.viaCh = (existing.slot == slot) and (existing.viaCh or viaCh) or viaCh
      existing.slot, existing.ts = slot, now
    else
      boundedInsert(s.ps, "py", key, { slot = slot, ts = now, viaCh = viaCh }, 600, false, now)
    end
    s.nu = 0
    if isDriving() then
      if s.sl and isLiveJoined() and not s.pc and not s.jc and s.fo == 0 then
        A.ev()
      end
      return false
    end
    local locked = isLockedAndJoined()
    local bestSlot, bestCount, counts = A.pv(nil, false, locked)
    if locked then
      if bestSlot and bestSlot ~= s.sl and bestCount >= 3
        and bestCount > (counts[s.sl] or 0) * 2 and not isChanBlocked() and not s.ca
      then
        A.u1(bestSlot, bestCount)
        s.lk = false
        return hopToSlot(bestSlot)
      end
      if slot ~= s.sl and s.fo == 0 and (not s.nc or not s.nv or now < s.np or (now - s.np) >= 60) then
        A.se()
      end
      return false
    end
    if not bestSlot or (bestSlot == s.sl and isLiveJoined()) then
      return false
    end
    if isLiveJoined() and bestCount <= (counts[s.sl] or 0) + 1 then
      return false
    end
    local bestChan = slotName(bestSlot)
    if bestSlot == s.ph and (s.tw or (s.jc and bestChan and s.jc:lower() == bestChan:lower())) then
      return false
    end
    A.u1(bestSlot, bestCount)
    return hopToSlot(bestSlot)
  end

  ensureWalkJoined = function()
    syncFactionChange(true)
    if isTestMode() or OS.PlayerFaction() == "" or checkConflictReset() then
      return 0, s.ch, false
    end
    if isChanBlocked() or s.ld then
      s.jd = true
      return 0, s.ch, false
    end
    if not s.wi then
      s.ws = pickInitialWalkSlot()
      s.wi = true
    end
    if not findNextWalkableSlot() then
      return 0, nil, false
    end
    return joinSlot(s.ws, s.ph == s.ws)
  end

  local function ensureSendChannel()
    syncFactionChange(true)
    if isTestMode() or OS.PlayerFaction() == "" or checkConflictReset() then
      return 0, s.ch
    end
    if s.ch and not isInCooldown(s.ch:lower()) and not A.rf(s.ch:lower()) then
      local chanId = getChanId(s.ch)
      if chanId > 0 then
        return chanId, s.ch
      end
    end
    if not s.wi then
      local chanId, chan = ensureWalkJoined()
      return chanId, chan
    end
    local slot, chan = findJoinedSlot(true)
    if slot and chan and getChanId(chan) > 0 then
      if s.nc and s.nc:lower() == chan:lower() then
        clearNextState()
      end
      s.ch, s.sl, s.ws, s.mj, s.lk, s.ja = chan, slot, slot, false, false, OS.Now()
      armLockTimeout(chan, slot)
      return getChanId(chan), chan
    end
    local chanId, joinedChan = ensureWalkJoined()
    return chanId, joinedChan
  end

  function adapter.ResetWalk(startWalk)
    if isConflictLoaded() then
      s.cd = true
      return
    end
    if isTestMode() then
      return
    end
    local driving = isDriving()
    if not driving and s.lk then
      return
    end
    s.ca, s.cd = false, false
    for chanLower in pairs(s.cu) do
      if not s.ck[chanLower] then
        s.cu[chanLower] = nil
      end
    end
    s.ww, s.aw, s.tr = false, false, cancelTimer(s.tr)
    if driving then
      A.sf(true)
      s.ds, s.nl, s.et, s.ou, s.np, s.lf, s.pb = 0, 0, 0, 0, 0, 0, false
      s.s1 = (s.sl == 1) and OS.Now() or 0
      local targetSlot = A.fu()
      local slot1Fresh = (s.sl == 1 and s.oe > 0 and (OS.Now() - s.oe) <= 600 and isLiveJoined())
      if not slot1Fresh and (s.sl ~= targetSlot or not isLiveJoined()) then
        s.lk, s.ws, s.wi, s.ph, s.lp = false, targetSlot, true, nil, nil
        A.rp()
        cancelAllTimers(false)
        A.cn(targetSlot)
        if startWalk ~= false and isEnabled() and not s.ld and not isChanBlocked()
          and not s.lg and OS.PlayerFaction() ~= ""
        then
          local oldChan, nextChan = s.ch, slotName(targetSlot)
          s.ch, s.sl = nil, nil
          if oldChan and nextChan and oldChan:lower() ~= nextChan:lower() then
            A.lv(oldChan)
          end
          joinSlot(targetSlot, false)
        end
      end
      return
    end
    if startWalk ~= false and not isLiveJoined() and isEnabled() and not s.ld then
      s.ws = 1
      ensureConnected()
    end
  end

  function adapter.ActiveChannelName()
    syncFactionChange(true)
    if s.ch and s.ch ~= "" then
      return s.ch
    end
    local conflict = isConflictLoaded()
    if conflict then
      local ext = OS.ReadExternalAddonChannel and OS.ReadExternalAddonChannel(adapter.id)
      if type(ext) == "table" and ext.loaded and ext.channel and getChanId(ext.channel) > 0 then
        return ext.channel
      end
    end
    if conflict or not s.wi then
      local _, chan = findJoinedSlot(true)
      if chan then
        return chan
      end
    end
    return s.lc or slotName(1) or ""
  end

  function adapter.NeedsManualJoin()
    if not s.mj or s.cd or isConflictLoaded() then
      return false
    end
    local chan = adapter.ActiveChannelName()
    return not (chan ~= "" and getChanId(chan) > 0)
  end

  function adapter.ReachFacts()
    local enabled = isEnabled() and true or false
    local chan = enabled and adapter.ActiveChannelName() or (s.ch or "")
    local joined = (enabled and chan ~= "" and getChanId(chan) > 0) and true or false
    local conflict = enabled and (s.cd or isConflictLoaded()) and true or false
    local facts = {
      enabled = enabled,
      channel = chan,
      nextChannel = (enabled and s.nc) or "",
      nextVoice = (enabled and s.nc ~= nil and s.nv) and true or false,
      joined = joined,
      locked = enabled and s.lk and true or false,
      needsManualJoin = enabled and s.mj and not joined and not conflict and true or false,
      addonConflict = conflict,
      channelCapHit = enabled and s.ca and true or false,
      loginDeferred = enabled and s.ld and true or false,
      loginSettled = s.ls and true or false,
      lastOwnEchoAt = s.oe,
      lastOtherHeardAt = s.oh,
    }
    if A.wb then
      facts.wuberConflict = conflict
    elseif adapter.id == "wyft" then
      facts.wyftConflict = conflict
    end
    return facts
  end

  -- ==== Known Drivers, Gossip Pool & Helper Seeding ====

  local function getKnownDriversDb()
    local dbStats = getDbStats()
    if type(dbStats[knownDbKey]) ~= "table" then
      dbStats[knownDbKey] = {}
    end
    return dbStats[knownDbKey]
  end

  local function pruneKnownDriversDb()
    local known, epochNow, now, count = getKnownDriversDb(), OS.Epoch(), OS.Now(), 0
    pruneStateTables(now)
    for k, entry in pairs(known) do
      if type(entry) ~= "table"
        or OS.Str(entry.rawName or entry.name, "") == ""
        or (epochNow - OS.Num(entry.ts, 0)) > 1209600
      then
        known[k] = nil
      else
        count = count + 1
      end
    end
    if count > 120 then
      local list = {}
      for k, entry in pairs(known) do
        list[#list + 1] = { key = k, ts = OS.Num(entry.ts, 0) }
      end
      table.sort(list, sortNewestFirst)
      for idx = 121, #list do
        known[list[idx].key] = nil
      end
    end
    return known
  end

  local function recordKnownDriver(driverName, rawName, viaWhisper)
    local full = fullName(rawName or driverName)
    local clean, key = cleanName(full), toKey(full)
    if clean == "" or key == "" or OS.IsSelf(full) then
      return
    end
    local now = OS.Now()
    boundedInsert(s.ha, "hc", key, now, 3600, false, now)
    s.gd[key], s.nf[key], s.sr[key] = nil, nil, viaWhisper and full or nil
    local known, epochNow = getKnownDriversDb(), OS.Epoch()
    local ruleset, fac, realm = detectRuleset(), OS.PlayerFaction(), OS.PlayerRealm()
    local existing = known[key]
    if type(existing) == "table" then
      existing.name, existing.rawName, existing.realm = clean, full, realm
      existing.ts, existing.ruleset, existing.faction = epochNow, ruleset, fac
    else
      known[key] = {
        name = clean,
        rawName = full,
        realm = realm,
        ts = epochNow,
        ruleset = ruleset,
        faction = fac,
      }
      pruneKnownDriversDb()
    end
  end

  local function addGossipName(rawName, customTs)
    if type(rawName) ~= "string" or OS.IsSecret(rawName)
      or #rawName < 2 or #rawName > 60
      or rawName:find("[^%a%d %-'\128-\254]")
      or rawName:find("^'") or rawName:find("'$")
      or rawName:find("%-%-") or rawName:find(" .* ")
      or not rawName:find("[%a\128-\255]")
    then
      return false
    end
    local clean, key = cleanName(rawName), toKey(rawName)
    if clean == "" or key == "" or OS.IsSelf(rawName) or isBlocked(clean, "driver") then
      return false
    end
    local now, heardTs = OS.Now(), s.ha[key]
    if (heardTs and now >= heardTs and now - heardTs < 90) or A.nf(key, now) then
      return false
    end
    local ts = customTs or now
    if s.gd[key] then
      s.gd[key].name, s.gd[key].ts = clean, ts
      return true
    end
    local count, oldestKey, oldestTs = 0, nil, nil
    for k, entry in pairs(s.gd) do
      count = count + 1
      if not oldestTs or entry.ts < oldestTs then
        oldestTs, oldestKey = entry.ts, k
      end
    end
    if count >= 200 and oldestKey then
      s.gd[oldestKey] = nil
    end
    s.gd[key] = { name = clean, ts = ts }
    return true
  end

  local function ingestPipeGossipTable(tbl)
    if OS.IsSecret(tbl) or type(tbl) ~= "table" then
      return 0
    end
    local parsed, now = {}, OS.Now()
    for _, raw in pairs(tbl) do
      if type(raw) == "string" and not OS.IsSecret(raw) and raw:find("|", 1, true) then
        local parts = OS.Split(raw, "|")
        if parts[1] and parts[1] ~= "" and OS.Str(parts[2], ""):lower() == "d" then
          parsed[#parsed + 1] = { name = parts[1], heard = OS.Num(parts[3], 0) }
        end
      end
    end
    if #parsed == 0 then
      return 0
    end
    table.sort(parsed, function(a, b)
      return a.heard > b.heard
    end)
    local added = 0
    for idx = 1, math.min(120, #parsed) do
      if addGossipName(parsed[idx].name, now - idx * 0.001) then
        added = added + 1
      end
    end
    return added
  end

  local function ingestHelperDriverList(tbl)
    if OS.IsSecret(tbl) or type(tbl) ~= "table" then
      return
    end
    local fac, ruleset = OS.PlayerFaction(), detectRuleset()
    local longFac = (fac == "A") and "Alliance" or "Horde"
    local byRuleset = (ruleset ~= "") and lookupCaseInsensitive(tbl, ruleset) or nil
    if type(byRuleset) == "table" then
      tbl = type(byRuleset[fac] or byRuleset[longFac]) == "table"
        and (byRuleset[fac] or byRuleset[longFac])
        or byRuleset
    elseif type(tbl[fac] or tbl[longFac]) == "table" then
      tbl = tbl[fac] or tbl[longFac]
    end
    if ingestPipeGossipTable(tbl) > 0 then
      return
    end
    for k, v in pairs(tbl) do
      if not OS.IsSecret(v) then
        local candidate = (type(v) == "string" and not v:find("|", 1, true) and v)
          or (type(v) == "table" and (v.name or v.driver or (type(k) == "string" and k or nil)))
          or ((type(v) == "number" or type(v) == "boolean") and type(k) == "string" and k)
          or nil
        if candidate and not OS.IsSecret(candidate) then
          addGossipName(candidate)
        end
      end
    end
  end

  local function seedGossipFromHelperOnce()
    if not useHelper or s.hg then
      return
    end
    local root, section = readHelperSection()
    if not root then
      return
    end
    local ruleset, fac = detectRuleset(), OS.PlayerFaction()
    if ruleset ~= "" and fac ~= "" then
      s.hg = true
      local byRuleset = lookupCaseInsensitive(root, ruleset)
      local byFac = type(byRuleset) == "table"
        and (byRuleset[fac] or byRuleset[fac == "A" and "Alliance" or "Horde"])
        or nil
      if type(byFac) == "table" then
        ingestPipeGossipTable(byFac)
      end
    end
    if section and type(section.drivers) == "table" then
      ingestHelperDriverList(section.drivers)
    end
    if type(root.drivers) == "table" then
      ingestHelperDriverList(root.drivers)
    end
  end

  -- ==== Secondary Slot (#2), Channel Outbox & Look-Down / Failover ====

  function A.fx(chan, slot, kind, shouldLeave)
    if shouldLeave then
      A.lv(chan)
    end
    local lowerChan = chan:lower()
    s.cu[lowerChan], s.ck[lowerChan], s.np = OS.Now() + A.rc(lowerChan, slot), kind or nil, 0
    clearNextState()
    A.se(4)
    emitNetworksChanged()
  end

  local function onInvalidChan(rawChan)
    if shouldSuppressChannelOps() or A.wg() then
      return
    end
    local lowerChan, now = OS.Str(rawChan, ""):lower(), OS.Now()
    if lowerChan ~= "" and s.jp[lowerChan] and now >= s.jp[lowerChan] and now - s.jp[lowerChan] < 4 then
      if s.nc and lowerChan == s.nc:lower() then
        s.nq, s.nm = false, false
      elseif s.ch and lowerChan == s.ch:lower() then
        s.lp = nil
      end
      return
    end
    if s.pc and lowerChan == s.pc:lower() then
      A.fd(false, "silent")
      return
    end
    if s.nc and lowerChan == s.nc:lower() then
      A.fx(s.nc, s.ns, "refused", true)
      return
    end
    if not s.ch or (s.lk and getChanId(s.ch) > 0) then
      return
    end
    if lowerChan ~= "" and lowerChan ~= s.ch:lower() then
      return
    end
    s.lk = false
    advanceWalkSlot(s.ch, s.sl, not isConflictLoaded(), false)
  end

  function A.nu(fromSlot)
    if type(fromSlot) ~= "number" then
      return nil, nil
    end
    A.sf(isDriving())
    for slot = fromSlot + 1, 400 do
      local chan = slotName(slot)
      if A.ok(chan, true) then
        return slot, chan
      end
    end
    for slot = 1, fromSlot - 1 do
      local chan = slotName(slot)
      if A.ok(chan, true) then
        return slot, chan
      end
    end
    return nil, nil
  end

  function A.tx(chan, kind, fields, onSent)
    if isTestMode() then
      return true, "test_mode"
    end
    if not isEnabled() then
      return false
    end
    if checkConflictReset() then
      return false, adapter.id .. "_conflict"
    end
    local chanId
    if chan then
      chanId = getChanId(chan)
    else
      chanId, chan = ensureSendChannel()
    end
    if chanId <= 0 then
      return false
    end
    local ownerOrOpts = onSent
      and { adapterId = adapter.id, onInvalidChan = onInvalidChan, onSent = onSent }
      or adapter.id
    local ok, res = OS.ChannelOutbox.Enqueue(
      adapter.prefix, kind, encodePacket(kind, fields), "CHANNEL", chanId, chan, ownerOrOpts, onInvalidChan
    )
    if ok then
      stats.tx = stats.tx + 1
    end
    return ok, res
  end

  local function buildCloseFields(dest)
    local fields = {}
    for idx = 1, 25 do
      fields[idx] = ""
    end
    fields[1], fields[26] = OS.Sanitize(dest or "", 32), tostring(nextOrderSeq())
    return fields
  end

  -- Leaves secondary slot after sending X (if requested) via outbox onSent callback with 8s fallback.
  -- syncWindow guards against leaving if the same channel is re-adopted asynchronously as s.nc.
  function A.lx(nextChan, sendClose, dest)
    if not nextChan or nextChan == "" then
      return false
    end
    local syncWindow, leftDone, sent, reason = true, false, false, nil
    if sendClose and not isConflictLoaded() then
      local function leaveOnce()
        if leftDone then
          return
        end
        leftDone = true
        if not isConflictLoaded()
          and (not s.ch or nextChan:lower() ~= s.ch:lower())
          and (syncWindow or not s.nc or nextChan:lower() ~= s.nc:lower())
        then
          OS.LeaveChan(nextChan)
        end
      end
      sent, reason = A.tx(nextChan, "X", buildCloseFields(dest), leaveOnce)
      if not sent or reason == "test_mode" then
        leaveOnce()
      elseif not leftDone then
        OS.After(8, leaveOnce)
      end
    else
      if not isConflictLoaded() and (not s.ch or nextChan:lower() ~= s.ch:lower()) then
        OS.LeaveChan(nextChan)
      end
    end
    syncWindow = false
    return sent
  end

  function A.fc()
    local slotStats = A.ss()
    if type(slotStats) ~= "table" then
      return 20
    end
    local free = OS.OptNum(slotStats.free)
    return math.max(0, free ~= nil and free or OS.Num(slotStats.cap, OS.Num(OS.channelCap, 20)) - OS.Num(slotStats.count, 0))
  end

  function A.se(delay)
    if s.te or s.pc or s.jc or s.pn or not s.ch or not s.sl then
      return
    end
    if not isDriving() and (not s.lk or (not s.nc and A.fc() < 5)) then
      return
    end
    s.te = OS.After(math.max(delay or 0.1, A.jc(OS.Now())), function()
      s.te = nil
      A.ev()
    end)
  end

  function A.cx()
    if isTestMode() or not isEnabled() then
      return
    end
    if s.nc and not s.nq and getChanId(s.nc) > 0 then
      A.cq(s.nc)
    end
    if isDriving() or s.te or (not s.nc and not s.lk) then
      return
    end
    local freeSlots, now = A.fc(), OS.Now()
    if s.nc then
      if freeSlots < 3
        or (not A.wg() and getChanId(s.nc) <= 0)
        or (s.lk and freeSlots >= 5 and (now >= s.nu or s.nu > now + 60)
          and (now < s.np or now - s.np >= 60) and next(s.ps) ~= nil)
      then
        A.ev()
      end
    elseif freeSlots >= 5 then
      A.ev()
    end
  end

  function A.ev()
    if A.ab() or isChanBlocked() or s.lg or s.ld or s.jc or s.pc or s.fo > 0
      or s.pn or (A.wb and wuberScan.a)
    then
      return false
    end
    local driving, freeSlots = isDriving(), A.fc()
    if not driving and s.nc and freeSlots < 3 then
      A.lx(s.nc, false)
      clearNextState()
      emitNetworksChanged()
      return false
    end
    if s.ca or (not driving and not s.lk) or not s.sl or not isLiveJoined() then
      return false
    end
    local now, curNext = OS.Now(), s.nc
    local curNextValid = curNext and getChanId(curNext) > 0 and s.ns and s.ns ~= s.sl and A.ok(curNext)
    if not driving and not curNextValid and freeSlots < 5 then
      if curNext then
        A.lx(curNext, false)
        clearNextState()
        emitNetworksChanged()
      end
      return false
    end
    local votedSlot, votedCount, counts = A.pv(s.sl, true)
    local targetSlot = votedSlot
    local targetChan = votedSlot and slotName(votedSlot) or nil
    local targetVoice = (votedSlot ~= nil)
    if curNextValid then
      local recentPeer = (now >= s.np and now - s.np < 60)
      local tieCurrent = votedSlot and votedSlot ~= s.ns
        and (counts[s.ns] or 0) > 0 and votedCount <= (counts[s.ns] or 0)
      if (driving and s.nv and (recentPeer or tieCurrent))
        or (not driving and (not votedSlot or (votedSlot ~= s.ns and (freeSlots < 5 or recentPeer or (s.nv and tieCurrent)))))
      then
        targetSlot = s.ns
        targetChan = curNext
        targetVoice = s.nv and (votedSlot ~= nil or driving) and true or false
      end
    end
    if not targetSlot or not targetChan then
      targetSlot, targetChan = A.nu(s.sl)
      targetVoice = false
    end
    if not targetSlot or not targetChan then
      return false
    end
    local targetLower = targetChan:lower()
    if curNext and curNext:lower() == targetLower and getChanId(targetChan) > 0 then
      local prevVoice = s.nv
      s.ns, s.nv, s.nu = targetSlot, targetVoice, now + 60
      if targetVoice and (not prevVoice or s.np == 0) then
        s.np = now
      end
      if driving and targetVoice and not prevVoice and not s.nm then
        A.mr()
      end
      if prevVoice ~= targetVoice then
        emitNetworksChanged()
      end
      return true
    end
    local chanId = getChanId(targetChan)
    if chanId <= 0 and A.jc(now) > 0.05 then
      s.te = cancelTimer(s.te)
      A.se()
      return false
    end
    if curNext and curNext:lower() ~= targetLower then
      if driving then
        local shift = A.sh()
        local sentClose = A.lx(curNext, s.nm, shift and shift.dest or "")
        clearNextState()
        if sentClose and shift then
          A.tx(s.ch, "D", A.bf(shift))
        end
      else
        A.lx(curNext, false)
        clearNextState()
      end
    elseif curNext then
      clearNextState()
    end
    if chanId <= 0 then
      if A.fc() < (driving and 3 or 5) then
        return false
      end
      s.nj, s.jp[targetLower] = now + 4, now
      local joinedId, joinErr = OS.JoinChan(targetChan)
      if joinErr == "channel_cap" then
        return false
      end
      chanId = joinedId or getChanId(targetChan)
    end
    local function finalizeNextJoin(voiceFlag)
      s.nc, s.ns, s.pn, s.pq = targetChan, targetSlot, nil, nil
      s.na, s.nm, s.nv, s.pv, s.nq, s.nu = 0, false, voiceFlag, false, false, 0
      s.te = cancelTimer(s.te)
      hideChan(targetChan)
      if voiceFlag or not isDriving() then
        s.np = OS.Now()
      end
      if isDriving() and voiceFlag then
        A.mr()
      end
      A.cq(targetChan)
      emitNetworksChanged()
    end
    if chanId > 0 then
      finalizeNextJoin(targetVoice)
      return true
    end
    s.pn, s.pq, s.pv, s.te = targetChan, targetSlot, targetVoice, cancelTimer(s.te)
    s.te = OS.After(4, function()
      s.te = nil
      if s.pn == targetChan then
        if getChanId(targetChan) > 0 then
          finalizeNextJoin(s.pv)
        elseif isChanBlocked() or s.lg then
          s.pn, s.pq, s.pv = nil, nil, false
          A.se(4)
        else
          s.cu[targetLower], s.ck[targetLower] = OS.Now() + A.rc(targetLower, targetSlot), "refused"
          A.lv(targetChan)
          s.pn, s.pq, s.pv, s.np = nil, nil, false, 0
          A.se(4)
        end
      end
    end)
    return false
  end

  function A.mr(fields)
    if A.ab() or not isDriving() or not hasSecondaryJoined() then
      return false
    end
    if not fields then
      local shift = A.sh()
      if not shift then
        return false
      end
      fields = A.bf(shift)
    end
    local prevSlotField, prevMirrored = fields[27], s.nm
    fields[27] = tostring(s.sl or "")
    s.nm = true
    local ok, res = A.tx(s.nc, "D", fields)
    fields[27] = prevSlotField
    if ok then
      s.lm = OS.Now()
    else
      s.nm = prevMirrored
    end
    return ok, res
  end

  function A.pd(chan)
    local shift = A.sh()
    if not shift then
      A.fd(false, "silent")
      return false
    end
    local fields = A.bf(shift)
    fields[27] = ""
    return A.tx(chan, "D", fields)
  end

  function A.nl(step)
    local base = (step == 0 and 90) or (step == 1 and 180 or 300)
    return OS.Now() + base * (0.9 + math.random() * 0.2)
  end

  function A.sd(minDelay)
    if A.ab() or not isDriving() or not s.sl or s.sl <= 1 or s.pc or s.tk then
      return
    end
    local now = OS.Now()
    if (s.nl or 0) <= 0 then
      s.nl = A.nl(s.ds)
    end
    local delay = math.max(minDelay or 1, s.nl - now)
    if s.we > 0 and (now + delay) < (s.we + 30) then
      delay = (s.we + 30) - now + 0.5
    end
    s.tk = OS.After(delay, function()
      s.tk = nil
      if not A.td(false) then
        A.sd(15)
      end
    end)
  end

  function A.ed()
    s.tk = cancelTimer(s.tk)
    if A.ab() or not isDriving() or not s.sl or s.sl <= 1 or s.pc then
      return
    end
    local hasLowerRefused = false
    for slot = 1, s.sl - 1 do
      local chan = slotName(slot)
      if chan and A.pf(chan:lower()) then
        hasLowerRefused = true
        break
      end
    end
    if not hasLowerRefused then
      A.sd()
      return
    end
    s.tk = OS.After(3, function()
      s.tk = nil
      if A.ab() or not isDriving() or not s.sl or s.sl <= 1 or s.pc then
        return
      end
      if s.oe > 0 and s.oe >= s.ja then
        if not A.td(true) then
          A.sd()
        end
      elseif (s.et or 0) < 4 then
        s.et = (s.et or 0) + 1
        A.ed()
      else
        A.sd()
      end
    end)
  end

  function A.fd(ok, reason)
    local probeChan, probeSlot, prevChan = s.pc, s.px, s.pp
    if not probeChan then
      return false
    end
    s.tk = cancelTimer(s.tk)
    s.tp = cancelTimer(s.tp)
    s.pc, s.px, s.pp, s.pb, s.np = nil, nil, nil, false, 0
    local now, lowerChan = OS.Now(), probeChan:lower()
    if ok and probeSlot and getChanId(probeChan) > 0 then
      if probeSlot == 1 then
        s.s1 = now
      else
        s.s1 = 0
      end
      s.cu[lowerChan], s.ck[lowerChan], s.cs[lowerChan], s.cp[lowerChan] = nil, nil, nil, nil
      A.cf(lowerChan)
      A.fp()
      s.ch, s.sl, s.lk, s.mj, s.ws, s.oe = probeChan, probeSlot, true, false, probeSlot, now
      s.em, s.ou, s.lf = 0, 0, 0
      saveLiveChannelDb(probeChan, probeSlot)
      if prevChan and prevChan:lower() ~= lowerChan then
        A.lv(prevChan)
      end
      if isDriving() then
        local shift = A.sh()
        if shift then
          local fields = A.bf(shift)
          fields[27] = tostring(probeSlot)
          A.tx(probeChan, "D", fields)
        end
      end
      s.te = cancelTimer(s.te)
      s.te = OS.After(4, function()
        s.te = nil
        A.ev()
      end)
      if probeSlot > 1 then
        A.sd()
      end
      emitNetworksChanged()
      return true
    end
    if reason ~= "cap" then
      if reason == "refused" then
        s.pr[lowerChan] = true
        if s.oe > 0 and s.oe >= s.ja then
          A.fp()
        end
      end
      s.cu[lowerChan] = now + A.rc(lowerChan, probeSlot)
      s.ck[lowerChan] = (reason == "lock" or reason == "refused") and reason or nil
    end
    if not s.ch or lowerChan ~= s.ch:lower() then
      A.lv(probeChan)
    end
    s.te = cancelTimer(s.te)
    s.te = OS.After(4, function()
      s.te = nil
      A.ev()
    end)
    if s.sl and s.sl > 1 then
      A.sd()
    end
    emitNetworksChanged()
    return false
  end

  function A.pb()
    if not s.pc or not s.px then
      return false
    end
    if A.ab() or not isDriving() or isChanBlocked() or s.lg then
      A.fd(false, "cap")
      return false
    end
    local chan = s.pc
    local chanId = getChanId(chan)
    if chanId <= 0 and A.ds(chan) and not s.pb then
      s.pb = true
      A.lv(chan)
      s.tk = cancelTimer(s.tk)
      s.tk = OS.After(1, function()
        s.tk = nil
        A.pb()
      end)
      return false
    end
    s.pb = false
    if chanId <= 0 then
      local now = OS.Now()
      local rem = A.jc(now)
      if rem > 0.05 then
        s.tk = cancelTimer(s.tk)
        s.tk = OS.After(rem, function()
          s.tk = nil
          A.pb()
        end)
        return false
      end
      s.nj, s.jp[chan:lower()] = now + 4, now
      local joinedId, joinErr = OS.JoinChan(chan)
      if joinErr == "channel_cap" then
        A.fd(false, "cap")
        return false
      end
      chanId = joinedId or getChanId(chan)
    end
    s.tp = cancelTimer(s.tp)
    if chanId > 0 then
      hideChan(chan)
      A.pd(chan)
      s.tp = OS.After(10, function()
        s.tp = nil
        if s.pc == chan then
          A.fd(false, "silent")
        end
      end)
      return true
    end
    s.tp = OS.After(4, function()
      s.tp = nil
      if s.pc == chan and getChanId(chan) <= 0 then
        A.fd(false, "silent")
      end
    end)
    return false
  end

  function A.td(refusedOnly)
    if A.ab() or not isDriving() or isChanBlocked() or s.lg or s.ld or s.ca
      or s.jc or s.pc or (A.wb and wuberScan.a)
    then
      return false
    end
    if not refusedOnly and A.wg() then
      return false
    end
    if not s.sl or s.sl <= 1 or not isLiveJoined() then
      return false
    end
    local bestChan, bestSlot, oldestTried = nil, nil, nil
    for slot = 1, s.sl - 1 do
      local chan = slotName(slot)
      if chan then
        local lowerChan = chan:lower()
        if not (isInCooldown(lowerChan) and s.ck[lowerChan] == "lock")
          and (not refusedOnly or A.pf(lowerChan))
        then
          local triedAt = s.pt[lowerChan] or -1e9
          if not oldestTried or triedAt < oldestTried then
            bestChan, bestSlot, oldestTried = chan, slot, triedAt
          end
        end
      end
    end
    if not bestChan then
      return false
    end
    local hasNext = hasSecondaryJoined()
    local slotStats = A.ss()
    if slotStats and (OS.Num(OS.channelCap, 20) - 2 - OS.Num(slotStats.count, 0) + (hasNext and 1 or 0)) < 1 then
      return false
    end
    local now = OS.Now()
    if not refusedOnly then
      s.ds = s.ds + 1
      s.nl = A.nl(s.ds)
    end
    s.pt[bestChan:lower()], s.pc, s.px, s.pp, s.pb, s.np = now, bestChan, bestSlot, s.ch, false, 0
    if hasNext or s.pn then
      if s.nc and (not s.ch or s.nc:lower() ~= s.ch:lower()) then
        A.lv(s.nc)
      end
      clearNextState()
      s.tk = cancelTimer(s.tk)
      s.tk = OS.After(1, function()
        s.tk = nil
        A.pb()
      end)
    else
      A.pb()
    end
    return true
  end

  function A.aw()
    if A.ab() or not isDriving() or not s.ch or A.wg() or A.ou(OS.Now()) then
      return
    end
    s.ea = OS.Now()
    s.tx = cancelTimer(s.tx)
    s.tx = OS.After(10, function()
      s.tx = nil
      A.om()
    end)
  end

  function A.om()
    if A.ab() or not isDriving() or not s.ch or isChanBlocked() or A.wg() or A.ou(OS.Now()) then
      return
    end
    if s.oe >= s.ea and s.ea > 0 then
      s.em = 0
      return
    end
    s.em = (s.em or 0) + 1
    if s.em < 2 then
      return
    end
    if not hasSecondaryJoined() then
      A.ev()
    end
    if hasSecondaryJoined() then
      local now, nextChan = OS.Now(), s.nc
      s.fo = now
      local shift = A.sh()
      if shift then
        local fields = A.bf(shift)
        fields[27] = tostring(s.sl or "")
        A.tx(nextChan, "D", fields)
      end
      s.tf = cancelTimer(s.tf)
      s.tf = OS.After(10, function()
        s.tf = nil
        if s.fo == now then
          s.fo, s.em, s.ou = 0, 0, OS.Now() + 120
        end
      end)
    else
      s.em, s.ou = 0, OS.Now() + 120
    end
  end

  function A.po()
    if not isDriving() then
      return
    end
    local prevChan = s.ch
    local prevLower = prevChan and prevChan:lower() or ""
    local prevSlot, nextChan, nextSlot = s.sl, s.nc, s.ns
    s.tx = cancelTimer(s.tx)
    clearNextState()
    s.em, s.ou, s.np, s.lf = 0, 0, 0, 0
    s.ch, s.sl, s.lk, s.mj, s.ws, s.oe = nextChan, nextSlot, true, false, nextSlot or s.ws, OS.Now()
    local nextLower = nextChan:lower()
    A.cf(nextLower)
    A.fp()
    s.cs[nextLower] = nil
    saveLiveChannelDb(nextChan, nextSlot)
    if prevLower ~= "" and prevLower ~= nextLower then
      s.cu[prevLower], s.ck[prevLower], s.cp[prevLower] = OS.Now() + A.rc(prevLower, prevSlot), nil, nil
      A.lv(prevChan)
    end
    if isDriving() then
      local shift = A.sh()
      if shift then
        local fields = A.bf(shift)
        fields[27] = tostring(nextSlot or "")
        A.tx(nextChan, "D", fields)
      end
    end
    if nextSlot and nextSlot == 1 then
      s.s1 = OS.Now()
    elseif nextSlot and nextSlot > 1 then
      s.s1 = 0
      if prevSlot == 1 or (s.nl or 0) <= 0 then
        s.nl = A.nl(s.ds)
      end
      A.sd()
    end
    s.te = OS.After(4, function()
      s.te = nil
      A.ev()
    end)
    emitNetworksChanged()
  end

  function A.rq(senderFull, senderKey, now)
    local shift = A.sh()
    if not shift then
      return false
    end
    local times, kept = s.cl, 0
    for idx = 1, #times do
      if (now - times[idx]) < 60 then
        kept = kept + 1
        times[kept] = times[idx]
      end
    end
    for idx = kept + 1, #times do
      times[idx] = nil
    end
    for k, ts in pairs(s.cr) do
      if (now - ts) >= 30 then
        s.cr[k] = nil
      end
    end
    if #s.cl >= 6 or senderKey == "" or (now - (s.cr[senderKey] or -999)) < 30 then
      return false
    end
    local ok = adapter._sw(senderFull, "D", A.bf(shift))
    if ok then
      s.cr[senderKey], s.cl[#s.cl + 1] = now, now
      if OS.Driver.NoteRiderAsk then
        OS.Driver.NoteRiderAsk()
      end
      return true
    end
    return false
  end

  -- ==== Whisper Transport & 16/min Whisper Discovery (WD) ====

  local function sendWhisper(target, kind, fields)
    if isTestMode() then
      return true, "test_mode"
    end
    if not isEnabled() then
      return false, "disabled"
    end
    if checkConflictReset() then
      return false, adapter.id .. "_conflict"
    end
    local cleanTarget = cleanName(target)
    if cleanTarget == "" then
      return false, "target"
    end
    if cleanTarget:find("-", 1, true) and type(OS.CompactTarget) == "function" then
      local compact = OS.CompactTarget(cleanTarget)
      if compact ~= "" then
        cleanTarget = compact
      end
    end
    local ok, err = OS.SendAddonMsg(adapter.prefix, encodePacket(kind, fields), "WHISPER", cleanTarget)
    if ok then
      stats.tx = stats.tx + 1
    end
    return ok, err
  end
  adapter._sw = sendWhisper

  -- Sliding 60s window for whisper discovery (hard cap 16/min, resilient to backward clock jumps).
  local function countRecentWdSends(now)
    local times, maxTs = s.wl, now
    for idx = 1, #times do
      if times[idx] > maxTs then
        maxTs = times[idx]
      end
    end
    local shiftDelta, kept, unsorted = maxTs - now, 0, nil
    for idx = 1, #times do
      local adjusted = times[idx] - shiftDelta
      if adjusted <= now and (now - adjusted) < 60 then
        if kept > 0 and adjusted < times[kept] then
          unsorted = 1
        end
        kept = kept + 1
        times[kept] = adjusted
      end
    end
    for idx = kept + 1, #times do
      times[idx] = nil
    end
    if unsorted then
      table.sort(times)
    end
    return kept
  end

  local function canProbeWhisperDriver(key, name, now)
    local heardTs, sentTs = s.ha[key], s.wt[key]
    return key ~= ""
      and not OS.IsSelf(name)
      and not isBlocked(name, "driver")
      and not A.nf(key, now)
      and not (heardTs and now >= heardTs and now - heardTs < 90)
      and not (sentTs and now >= sentTs and now - sentTs < 60)
  end

  local function pumpWdQueue()
    s.tz = nil
    local queue = s.wq
    if A.ab() then
      s.wq = {}
      return
    end
    if #queue == 0 then
      return
    end
    if isChanBlocked() or s.lg then
      s.tz = OS.After(2, pumpWdQueue)
      return
    end
    local now = OS.Now()
    pruneStateTables(now)
    local function reschedule()
      local delay = countRecentWdSends(now) < 16 and 1 or math.max(1, (s.wl[1] or now) + 60.5 - now)
      s.tz = OS.After(delay, pumpWdQueue)
    end
    if countRecentWdSends(now) >= 16 then
      reschedule()
      return
    end
    if now >= s.wd and now - s.wd < 1 then
      s.tz = OS.After(1 - (now - s.wd), pumpWdQueue)
      return
    end
    if A.ui() and (now < s.tq or now - s.tq >= 45) and next(s.dv) ~= nil and A.sq() then
      reschedule()
      return
    end
    while #queue > 0 do
      local item = table.remove(queue, 1)
      local key = item and item.key or ""
      if item and item.ka and (not s.sr[key] or not s.ha[key] or now < s.ha[key] or now - s.ha[key] > 660) then
        -- Drop stale keep-alive entry no longer eligible for whisper refresh.
      elseif item and canProbeWhisperDriver(key, item.name, now) then
        OS._suppressNotFoundUntil = math.max(OS.Num(OS._suppressNotFoundUntil, 0), now + 6)
        local ok, err = sendWhisper(item.name, "Q", buildQueryFields())
        if ok then
          if item.isG then
            s.gd[key] = nil
          end
          s.wd, s.wt[key], s.wl[#s.wl + 1] = now, now, now
          if #queue > 0 then
            reschedule()
          end
          return
        elseif err == "restricted" or err == "throttle" then
          table.insert(queue, 1, item)
          s.tz = OS.After(2, pumpWdQueue)
          return
        elseif item.isG then
          s.gd[key] = nil
        end
      elseif item and item.isG and isBlocked(item.name, "driver") then
        s.gd[key] = nil
      end
    end
  end

  local function resolveKnownDriverCandidate(entry, myRulesetUpper, myFac, myRealm)
    local raw = OS.Str(entry.rawName, "") ~= "" and entry.rawName or OS.Str(entry.name, "")
    if raw == "" then
      return nil, nil
    end
    local entryRs = OS.Str(entry.ruleset, ""):upper()
    local entryRealm = OS.Str(entry.realm, "")
    if (myRulesetUpper ~= "" and entryRs ~= "" and entryRs ~= myRulesetUpper) or OS.Str(entry.faction, "") ~= myFac then
      return nil, nil
    end
    if not raw:find("-", 1, true) and entryRealm ~= "" and myRealm ~= "" and entryRealm:lower() ~= myRealm:lower() then
      return nil, nil
    end
    local key = toKey(raw)
    return (key ~= "" and not OS.IsSelf(raw)) and raw or nil, key
  end

  function A.fg(noDrain)
    if A.ab() then
      return 0
    end
    local queue = s.wq
    if not noDrain and not next(s.gd) then
      if #queue > 0 and not s.tz then
        pumpWdQueue()
      end
      return 0
    end
    local now, queuedKeys, incoming = OS.Now(), {}, {}
    for idx = 1, #queue do
      local item = queue[idx]
      if item and item.key then
        queuedKeys[item.key] = true
      end
    end
    for k, entry in pairs(s.gd) do
      if not queuedKeys[k] and canProbeWhisperDriver(k, entry.name, now) then
        incoming[#incoming + 1] = { name = entry.name, key = k, ts = OS.Num(entry.ts, 0), isG = true }
      end
    end
    local added = 0
    if #incoming > 0 then
      table.sort(incoming, sortNewestFirst)
      for idx = 1, math.min(#incoming, 120) do
        if #queue >= 120 then
          local evictIdx = nil
          for qIdx = #queue, 1, -1 do
            if not (queue[qIdx].ka or queue[qIdx].isG) then
              evictIdx = qIdx
              break
            end
          end
          if not evictIdx then
            for qIdx = 1, #queue do
              local qItem = queue[qIdx]
              if not qItem.ka and (not evictIdx or qItem.ts < queue[evictIdx].ts) then
                evictIdx = qIdx
              end
            end
          end
          if not evictIdx or (queue[evictIdx].isG and incoming[idx].ts <= queue[evictIdx].ts) then
            break
          end
          local removed = table.remove(queue, evictIdx)
          if removed.key then
            queuedKeys[removed.key] = nil
          end
        end
        local insertPos = #queue + 1
        for qIdx = 1, #queue do
          if not (queue[qIdx].ka or queue[qIdx].isG) then
            insertPos = qIdx
            break
          end
        end
        table.insert(queue, insertPos, incoming[idx])
        queuedKeys[incoming[idx].key], added = true, added + 1
      end
    end
    if not noDrain and #queue > 0 and not s.tz then
      pumpWdQueue()
    end
    return added, queuedKeys
  end

  function A.ui()
    for idx = 1, 2 do
      local mod = idx == 1 and OS.MainWindow or OS.QuickBookMenu
      local frame = mod and mod.frame
      if frame and type(frame.IsShown) == "function" then
        local ok, shown = pcall(frame.IsShown, frame)
        if ok and not OS.IsSecret(shown) and shown then
          return true
        end
      end
    end
    return false
  end

  function A.pk()
    if not next(s.sr) then
      return 0
    end
    local now, queue, indexByKey, candidates = OS.Now(), s.wq, nil, nil
    for k, rawName in pairs(s.sr) do
      local heardTs = s.ha[k]
      local age = (heardTs and now >= heardTs) and (now - heardTs) or 999
      if not heardTs or now < heardTs or age > 660 or not s.dd[k] then
        s.sr[k] = nil
      elseif age >= 540 and age <= 660 and canProbeWhisperDriver(k, rawName, now) then
        if not indexByKey then
          indexByKey = {}
          for idx = 1, #queue do
            local item = queue[idx]
            if item and item.key then
              indexByKey[item.key] = idx
            end
          end
        end
        if not indexByKey[k] or not queue[indexByKey[k]].ka then
          candidates = candidates or {}
          candidates[#candidates + 1] = { name = rawName, key = k, ts = heardTs, ka = true }
        end
      end
    end
    if not candidates then
      return 0
    end
    if #candidates > 1 then
      table.sort(candidates, sortNewestFirst)
    end
    local total = #candidates
    for idx = math.max(1, total - 1), total do
      local item = candidates[idx]
      if indexByKey[item.key] then
        for qIdx = #queue, 1, -1 do
          if queue[qIdx] and queue[qIdx].key == item.key then
            table.remove(queue, qIdx)
            break
          end
        end
      end
      table.insert(queue, 1, item)
      if #queue > 120 then
        table.remove(queue)
      end
    end
    return math.min(2, total)
  end

  function adapter:WhisperDiscoveryRound(force)
    if isTestMode() then
      s.tz, s.wq = cancelTimer(s.tz), {}
      return 0, "test_mode"
    end
    if not isEnabled() then
      return 0, "disabled"
    end
    if checkConflictReset() then
      return 0, adapter.id .. "_conflict"
    end
    local now, queue = OS.Now(), s.wq
    if not force and now >= s.dr and now - s.dr < 15 then
      return 0, "cooldown"
    end
    if countRecentWdSends(now) >= 16 then
      return 0, "rate_limit"
    end
    seedGossipFromHelperOnce()
    local added, queuedKeys = A.fg(true)
    if #queue < 120 then
      local myRsUpper, myFac, myRealm, extra = detectRuleset():upper(), OS.PlayerFaction(), OS.PlayerRealm(), {}
      for _, entry in pairs(pruneKnownDriversDb()) do
        local name, key = resolveKnownDriverCandidate(entry, myRsUpper, myFac, myRealm)
        local heardTs = key and s.ha[key]
        if name and not queuedKeys[key]
          and not (heardTs and now >= heardTs and now - heardTs < (force and 90 or 480))
          and canProbeWhisperDriver(key, name, now)
        then
          extra[#extra + 1] = { name = name, key = key, ts = OS.Num(entry.ts, 0), isG = false }
        end
      end
      table.sort(extra, sortNewestFirst)
      for idx = 1, #extra do
        if #queue >= 120 then
          break
        end
        local key = extra[idx].key
        if not queuedKeys[key] then
          queuedKeys[key], queue[#queue + 1], added = true, extra[idx], added + 1
        end
      end
    end
    if #queue == 0 then
      return 0
    end
    s.dr = now
    if not s.tz then
      pumpWdQueue()
    end
    return added
  end

  -- ==== Adapter Lifecycle & Public Outbound API ====

  local isServerReady
  local finishLoginSettle

  function adapter:Init(adapterHost)
    host = adapterHost
    OS.RegisterPrefix(adapter.prefix)
  end

  function adapter:SetEnabled(on)
    if on then
      OS.RegisterPrefix(adapter.prefix)
      s.ts = cancelTimer(s.ts)
      OS.CancelPendingLeave(chanPrefixLower .. "*")
      local prevChan = s.ch
      resetBridgeState()
      syncFactionChange(true)
      s.nj, s.is, s.ca = 0, false, false
      if not isTestMode() then
        if checkConflictReset() then
          s.ld, s.ly = false, false
        else
          if prevChan and getChanId(prevChan) > 0 then
            s.ch = prevChan
          end
          if OS.PlayerFaction() ~= "" and isServerReady() then
            s.ld, s.ly, s.ls = false, false, true
            ensureConnected(true)
          else
            s.ld, s.ly, s.ls, s.ts = true, false, false, OS.After(8, finishLoginSettle)
          end
        end
      end
    else
      local oldLive, oldNext, oldProbe = s.ch, s.nc, s.pc
      cancelAllTimers(true)
      resetBridgeState(true)
      s.ld, s.ly, s.ls = false, false, false
      A.l3(oldLive, oldNext, oldProbe)
    end
  end

  local function countOnlineCrew(shift)
    local crew = shift.onlineCrew
    if type(crew) == "number" then
      return math.floor(crew)
    end
    if type(crew) == "table" then
      return #crew
    end
    local roster = OS.Driver and OS.Driver.rosterKeys
    local savedCrew = OS.db and OS.db.driver and OS.db.driver.crew
    local altKeyFn = OS.AltRealmlessKey
    if type(roster) ~= "table" or type(savedCrew) ~= "table" then
      return 0
    end
    local count, seen = 0, {}
    for idx = 1, #savedCrew do
      local key = toKey(savedCrew[idx])
      if key ~= "" then
        local altKey = type(altKeyFn) == "function" and altKeyFn(key)
        local member = not (OS.IsSelf(key) or (altKey and OS.IsSelf(altKey)))
          and (roster[key] or (altKey and roster[altKey]))
        if member and member.online and not (seen[member] or seen[key]) then
          seen[member], seen[key], seen[altKey or key], count = 1, 1, 1, count + 1
        end
      end
    end
    return count
  end

  -- Builds 35-field D beacon; leaves third-party priority/proof slots 25, 33, 34 empty.
  function adapter.BuildBeaconFields(shift)
    shift = type(shift) == "table" and shift or {}
    local fields = {}
    for idx = 1, 35 do
      fields[idx] = ""
    end
    local mapId = math.floor(OS.Num(shift.mapID, 0))
    local rsCode = rulesetCode(shift.ruleset)
    local srvId = OS.ServerId() or nil
    local rawState = OS.Str(shift.state, "open"):lower()
    fields[1] = OS.Sanitize(shift.dest or "", 32)
    if mapId > 0 then
      fields[2] = tostring(mapId)
      fields[3] = tostring(math.floor(OS.Num(shift.x, 0) * 1000 + 0.5))
      fields[4] = tostring(math.floor(OS.Num(shift.y, 0) * 1000 + 0.5))
    end
    fields[5] = tostring(math.max(0, math.floor(OS.Num(shift.price, 0))))
    fields[7] = VALID_STATES[rawState] and rawState or "paused"
    fields[8] = tostring(math.min(3, math.max(1, 1 + countOnlineCrew(shift))))
    local seats = OS.OptNum(shift.seats)
    if seats ~= nil then
      fields[9] = tostring(math.max(0, math.floor(seats)))
    end
    fields[10] = OS.Str(shift.faction, OS.PlayerFaction())
    fields[11] = OS.VERSION
    fields[13] = tostring(math.max(0, math.floor(OS.Num(shift.queue, 0))))
    fields[14] = (s.oh > 0 and (OS.Now() - s.oh) <= 180) and "1" or ""
    fields[15] = OS.Sanitize(shift.realm or OS.PlayerRealm(), 32)
    fields[16] = "1"
    fields[23] = OS.Sanitize(shift.note or "", 48)
    fields[26] = tostring(nextOrderSeq())
    local showSlot = s.sl and rawState ~= "paused" and not A.ou(OS.Now())
      and (s.lk or (s.oe > 0 and (OS.Now() - s.oe) <= 600))
    fields[27] = showSlot and tostring(s.sl) or ""
    fields[29] = rsCode
    fields[32] = (rsCode ~= "" and type(srvId) == "number") and (rsCode .. tostring(srvId)) or ""
    return fields
  end
  A.bf = adapter.BuildBeaconFields

  function A.tn(dest, clearQueuePos)
    s.tc = cancelTimer(s.tc)
    s.tk = cancelTimer(s.tk)
    s.tp = cancelTimer(s.tp)
    s.tx = cancelTimer(s.tx)
    if clearQueuePos then
      s.qp = {}
    end
    local wasSent, oldNext, oldMirrored, oldProbe = s.is, s.nc, s.nm, s.pc
    s.is, s.em, s.np, s.ds, s.nl, s.et, s.s1, s.pb, s.ou = false, 0, 0, 0, 0, 0, 0, false, 0
    s.pc, s.px, s.pp = nil, nil, nil
    A.cn()
    clearNextState()
    if isTestMode() then
      return true, "test_mode"
    end
    if checkConflictReset() then
      return false, adapter.id .. "_conflict"
    end
    A.lv(oldProbe)
    A.lx(oldNext, oldMirrored, dest)
    if not wasSent or not isLiveJoined() then
      return false, "not_broadcasting"
    end
    return A.tx(s.ch, "X", buildCloseFields(dest))
  end

  function adapter:BroadcastShift(shift)
    if type(shift) ~= "table" then
      return false, "invalid"
    end
    if isTestMode() then
      return true, "test_mode"
    end
    if checkConflictReset() then
      return false, adapter.id .. "_conflict"
    end
    if shift.warlockOpen == false then
      if s.is then
        self:CloseShift(shift)
      end
      return false, "warlock_disabled"
    end
    if math.floor(OS.Num(shift.price, 0)) < minPrice then
      if s.is then
        A.tn(shift.dest, false)
      end
      return false, "price_below_" .. adapter.id .. "_min"
    end
    if A.ou(OS.Now()) then
      return false, "outage_rest"
    end
    local wasSent, fields = s.is, A.bf(shift)
    local ok, res = A.tx(nil, "D", fields)
    if ok then
      s.is = true
      if res == "test_mode" or (type(res) == "number" and res > 0) then
        s.ba = OS.Now()
      end
      if type(res) == "number" and not isConflictLoaded() then
        A.aw()
      end
      local prevNext, prevMirrored = s.nc, s.nm
      if not s.nc and not s.pn and not s.te and not s.pc then
        A.se(4)
      elseif s.nc and not s.pn and not s.te and not s.pc and s.fo == 0 then
        A.ev()
      end
      if hasSecondaryJoined()
        and (not s.nm or (s.nc == prevNext and prevMirrored))
        and (s.nv or (s.na > 0 and (OS.Now() - s.na) <= 660))
      then
        A.mr(fields)
      end
      if s.sl and s.sl > 1 then
        s.s1 = 0
        if not wasSent then
          s.et = 0
          s.nl = A.nl(0)
          A.ed()
        elseif not s.pc then
          if (s.nl or 0) <= 0 then
            s.nl = A.nl(0)
            A.sd()
          elseif OS.Now() >= s.nl then
            if not A.td(false) then
              A.sd()
            end
          elseif not s.tk then
            A.sd()
          end
        end
      elseif s.sl == 1 then
        local now = OS.Now()
        if s.s1 == 0 then
          s.s1 = now
        elseif (now - s.s1) >= 1800 then
          s.ds = 0
        end
      end
    end
    return ok, res
  end

  function adapter:CloseShift(shift)
    if not s.is and type(shift) == "table" and shift.price ~= nil and math.floor(OS.Num(shift.price, 0)) < minPrice then
      s.qp = {}
      return false, "price_below_" .. adapter.id .. "_min"
    end
    return A.tn(shift and shift.dest or "", true)
  end

  function adapter:Ping()
    if isTestMode() then
      return true, "test_mode"
    end
    local chanOk, chanRes = A.tx(nil, "Q", A.bq())
    local wdCount = self:WhisperDiscoveryRound(false)
    return (chanOk or (type(wdCount) == "number" and wdCount > 0)) and true or false, chanRes
  end

  function adapter:BroadcastBounty(place, copper, minsLeft)
    if isTestMode() then
      return true, "test_mode"
    end
    if not isEnabled() then
      return false, "disabled"
    end
    local amount = math.min(500000, math.max(0, math.floor(OS.Num(copper, 0))))
    local fac = OS.PlayerFaction()
    local dest = OS.Sanitize(place, 32)
    if dest == "" then
      return false, "place"
    end
    if fac == "" then
      return false, "faction"
    end
    local mins = math.max(1, math.min(60, math.floor(OS.Num(minsLeft, amount == 0 and 1 or 30))))
    local fields = { dest, tostring(amount), fac, tostring(mins) }
    local chanOk, chanRes = A.tx(nil, "W", fields)
    local now, myRsUpper, myRealm, targets = OS.Now(), detectRuleset():upper(), OS.PlayerRealm(), {}
    for _, entry in pairs(pruneKnownDriversDb()) do
      local name, key = resolveKnownDriverCandidate(entry, myRsUpper, fac, myRealm)
      local heardTs = key and s.ha[key] or nil
      if name and heardTs and now >= heardTs and (now - heardTs) <= 330
        and not isBlocked(name, "driver") and not A.nf(key, now)
      then
        targets[#targets + 1] = { name = name, rec = heardTs, ts = OS.Num(entry.ts, 0) }
      end
    end
    table.sort(targets, function(a, b)
      return a.rec ~= b.rec and a.rec > b.rec or a.ts > b.ts
    end)
    local whisperSent = 0
    for idx = 1, math.min(6, #targets) do
      if sendWhisper(targets[idx].name, "W", fields) then
        whisperSent = whisperSent + 1
      end
    end
    local totalSent = ((chanOk and type(chanRes) == "number") and chanRes or 0) + whisperSent
    local sentAny = (chanOk or whisperSent > 0)
    return sentAny and true or false, sentAny and totalSent or (chanRes or "no_channel")
  end

  function adapter:SendRequest(target, req)
    local wireDest = (req.destWire and req.destWire ~= "") and req.destWire or nil
    if not wireDest then
      local seenDest = s.dd[toKey(target)]
      if seenDest and seenDest ~= "" and req.dest and OS.Places and OS.Places.Normalize then
        local _, normSeen = OS.Places.Normalize(seenDest)
        local _, normReq = OS.Places.Normalize(req.dest)
        if normSeen ~= "" and normSeen == normReq then
          wireDest = seenDest
        end
      end
    end
    return sendWhisper(target, "R", { req.id, OS.Sanitize(wireDest or req.dest or "", 32), req.price or 0, "0", "0", OS.VERSION })
  end

  function adapter:SendAccept(target, reqId, price, eta)
    return sendWhisper(target, "A", { reqId, price or 0, eta or 0 })
  end

  function adapter:SendDecline(target, reqId, reason)
    if reqId then
      s.qp[OS.Str(reqId, "")] = nil
    end
    local raw = OS.Str(reason, ""):lower()
    local needle = raw ~= "" and ("," .. raw .. ",")
    local mapped = needle
      and ((",busy,full,closed,blocked,price,helper,crew,hold,group,invite,"):find(needle, 1, true) and raw
        or ((",shards,manual,afk,dead,taxi,instance,combat,encounter,challenge,pvp,map,lockdown,paused,"):find(needle, 1, true) and "closed"))
      or "busy"
    return sendWhisper(target, "N", { reqId, mapped })
  end

  function adapter:SendCancel(target, reqId)
    if reqId then
      s.qp[OS.Str(reqId, "")] = nil
    end
    return sendWhisper(target, "C", { reqId })
  end

  function adapter:SendQueuePos(target, reqId, pos, eta, force)
    local key, posInt = OS.Str(reqId, ""), math.floor(OS.Num(pos, 0))
    if not force and key ~= "" and s.qp[key] == posInt then
      return true
    end
    local ok, err = sendWhisper(target, "P", { reqId, posInt, math.floor(OS.Num(eta, 0)) })
    if ok and key ~= "" then
      if s.qp[key] == nil then
        local count = 0
        for _ in pairs(s.qp) do
          count = count + 1
        end
        if count >= 50 then
          s.qp = {}
        end
      end
      s.qp[key] = posInt
    end
    return ok, err
  end

  function adapter:SendStage(target, reqId, stage, payee, crew)
    stage = OS.Str(stage, "invited"):lower()
    if stage == "ingroup" then
      return true, "skipped"
    end
    if stage == "done" and reqId then
      s.qp[OS.Str(reqId, "")] = nil
    end
    if stage == "portal" then
      stage = "waiting"
    end
    local fields = { reqId, stage }
    if payee or (type(crew) == "table" and #crew > 0) then
      fields[3] = OS.Sanitize(payee or "", 64)
      if type(crew) == "table" then
        for idx = 1, math.min(6, #crew) do
          fields[3 + idx] = OS.Sanitize(crew[idx], 64)
        end
      end
    end
    return sendWhisper(target, "S", fields)
  end

  function adapter:SendLanded(target, reqId)
    return sendWhisper(target, "L", { reqId })
  end

  function adapter:SendSummonAccepted(target, reqId)
    return sendWhisper(target, "Y", { reqId })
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

  -- ==== Peer Discovery, Packed Relay & Shared Whisper Arbitration ====

  function A.bq()
    local nonce, now = OS.NewId():sub(1, 4), OS.Now()
    for tag, ts in pairs(s.ct) do
      if now < ts or now - ts >= 30 then
        s.ct[tag] = nil
      end
    end
    s.ct[nonce] = now
    return buildQueryFields(nil, nonce)
  end

  function A.cq(chan)
    chan = chan or s.nc
    if s.nq or shouldSuppressChannelOps() or isChanBlocked() or s.lg
      or (A.wb and wuberScan.a) or not chan or not s.nc
    then
      return false
    end
    local lowerChan = chan:lower()
    if lowerChan ~= s.nc:lower() or (s.ch and lowerChan == s.ch:lower()) or getChanId(chan) <= 0 then
      return false
    end
    s.nq = true
    local ok = A.tx(chan, "Q", A.bq())
    if not ok or not s.nc or s.nc:lower() ~= lowerChan then
      s.nq = false
    end
    return ok
  end

  -- Decodes a length-prefixed packed peer token (rejects secrets and flag == 3 entries).
  function A.dp(token)
    if OS.IsSecret(token) or type(token) ~= "string" or #token < 5 or #token > 60 then
      return ""
    end
    local b1 = token:byte(1)
    local code = (b1 >= 48 and b1 <= 57 and b1 - 48)
      or (b1 >= 65 and b1 <= 90 and b1 - 55)
      or (b1 >= 97 and b1 <= 122 and b1 - 61)
    if not code or code > 55 then
      return ""
    end
    local extraLen = math.floor(code / 8)
    local flag = math.floor((code % 8) / 2)
    return flag ~= 3
      and #token >= 5 + extraLen
      and token:byte(2) ~= 48
      and not token:sub(2, 4 + extraLen):find("[^0-9A-Za-z]")
      and (token:sub(5 + extraLen):match("^%s*(.-)%s*$") or "")
      or ""
  end

  function A.ip(relayField)
    local added, parsed = 0, 0
    for token in OS.Str(relayField, ""):gmatch("[^,;]+") do
      if parsed >= 8 then
        break
      end
      local name = token:find("@", 1, true)
        and A.dp(token:match("^([^@]+)@"))
        or (token:match("^([^|:]+)") or ""):match("^%s*(.-)%s*$")
        or ""
      if #name >= 2 and name:find("[%a\128-\255]") then
        parsed = parsed + 1
        if addGossipName(name) then
          added = added + 1
        end
      end
    end
    return added
  end

  function A.rv(key, rawName, verStr, st, now)
    local entry, cleanVer = s.dv[key], OS.Str(verStr, "")
    if not entry then
      entry = {}
      boundedInsert(s.dv, "vc", key, entry, 600, false, now)
    end
    if entry.s ~= cleanVer then
      local maj, min, pat = cleanVer:gsub("%-.*$", ""):match("^(%d+)%.(%d+)%.?(%d*)$")
      maj, min, pat = tonumber(maj), tonumber(min), tonumber(pat) or 0
      entry.v = maj and (maj > 2 or (maj == 2 and (min > 6 or (min == 6 and pat >= 5)))) or false
      entry.s = cleanVer
    end
    entry.n, entry.o, entry.ts = rawName, (st == "open"), now
  end

  function A.il(kind, parts, senderKey)
    if kind == "I" then
      return true
    end
    if (kind ~= "Z" and kind ~= "M") or OS.IsSecret(parts) or type(parts) ~= "table"
      or OS.IsSecret(parts[3]) or OS.IsSecret(parts[5])
    then
      countDropped()
      return false
    end
    local scope = OS.Str(parts[4], "")
    local maxEntries = (kind == "Z") and 12 or 6
    if (scope ~= "f" and scope ~= "c" and scope ~= "s") or (#parts - 6) > maxEntries or #OS.Str(parts[5], "") > 60 then
      countDropped()
      return false
    end
    if kind == "Z" then
      local rawSlot = OS.Str(parts[3], "")
      local slot = rawSlot:match("^[1-9]%d*$") and tonumber(rawSlot)
      if slot and slot <= 400 then
        A.ob(senderKey, slot, "WHISPER")
      end
    end
    s.sp, stats.rx = true, stats.rx + 1
    local added = 0
    for idx = 7, #parts do
      local entry, name = parts[idx], ""
      if kind == "Z" then
        name = A.dp(entry)
      elseif not OS.IsSecret(entry) and type(entry) == "string" and #entry <= 100 then
        local peerName, role, tail = entry:match("^([^:]+):([obpg]):%d+:%d+:[01](.*)$")
        if peerName and role ~= "g" and (tail == "" or tail:match("^:%d%d?$")) then
          name = peerName:match("^%s*(.-)%s*$") or ""
        end
      end
      if #name >= 2 and name:find("[%a\128-\255]") and not OS.IsSelf(name) and addGossipName(name) then
        added = added + 1
      end
    end
    if added > 0 then
      A.fg()
    end
    return true
  end

  function A.sq()
    if shouldSuppressChannelOps() or isChanBlocked() or s.lg or not A.ui() then
      return false
    end
    local now = OS.Now()
    if (now >= s.tq and now - s.tq < 45) or (now >= s.wd and now - s.wd < 1) or countRecentWdSends(now) >= 16 then
      return false
    end
    local tier1, tier2, tier3 = {}, {}, {}
    for k, entry in pairs(s.dv) do
      local heardTs, sentTs = s.ha[k], s.wt[k]
      if entry.o and heardTs and now >= heardTs and now - heardTs <= 600
        and not OS.IsSelf(entry.n) and not isBlocked(entry.n, "driver")
        and not A.nf(k, now) and not (sentTs and now >= sentTs and now - sentTs < 60)
      then
        local bucket = entry.v and (s.sr[k] and tier1 or tier2) or tier3
        bucket[#bucket + 1] = k
      end
    end
    local pool = #tier1 > 0 and tier1 or (#tier2 > 0 and tier2 or tier3)
    if #pool == 0 then
      return false
    end
    table.sort(pool)
    local targetKey = pool[1]
    for idx = 1, #pool do
      if pool[idx] > s.qk then
        targetKey = pool[idx]
        break
      end
    end
    local fields = buildQueryFields("l")
    if s.dd[targetKey] then
      fields[8], fields[9], fields[10] = "", "", "1"
    end
    OS._suppressNotFoundUntil = math.max(OS.Num(OS._suppressNotFoundUntil, 0), now + 6)
    local ok = sendWhisper(s.dv[targetKey].n, "Q", fields)
    if ok then
      s.tq, s.qk, s.wd, s.wt[targetKey], s.qt[targetKey], s.wl[#s.wl + 1] = now, targetKey, now, now, now, now
    end
    return ok and true or false
  end

  function A.np(chan, senderKey)
    if s.lk then
      return false
    end
    local lowerChan = chan:lower()
    if lowerChan == "" or senderKey == "" then
      return false
    end
    local peers = s.cp[lowerChan]
    if not peers then
      peers = {}
      s.cp[lowerChan] = peers
    end
    peers[senderKey] = true
    local count = 0
    for _ in pairs(peers) do
      count = count + 1
      if count >= 2 then
        return true
      end
    end
    return false
  end

  function A.rw(senderFull, senderClean)
    local shift = A.sh()
    if not shift then
      return
    end
    if OS.Driver.NoteRiderAsk then
      OS.Driver.NoteRiderAsk()
    end
    local key, now = toKey(senderClean), OS.Now()
    for k, ts in pairs(s.rt) do
      if (now - ts) >= 60 then
        s.rt[k] = nil
      end
    end
    if key ~= "" and (now - (s.rt[key] or -999)) >= 10 and (now - s.wr) >= 2 then
      if sendWhisper(senderFull, "D", A.bf(shift)) then
        s.rt[key], s.wr = now, now
      end
    end
  end

  local function noteInboundTraffic(chatType, isSpecialChan, isLiveChan, now, roleFlag, chanDisplay, senderKey)
    s.sp = true
    if chatType == "CHANNEL" then
      s.lf = 0
      local activeChan = chanDisplay ~= "" and chanDisplay or s.ch
      if activeChan and activeChan ~= "" then
        s.jp[activeChan:lower()] = nil
        if roleFlag and OS.NoteChanAct then
          OS.NoteChanAct(adapter.id, activeChan, roleFlag, senderKey)
        end
      end
      if not isSpecialChan and isLiveChan then
        local recovered = (s.oh <= 0 or (now - s.oh) > 300)
        s.oh = now
        if recovered then
          emitNetworksChanged()
        end
      end
    end
  end

  -- Internal whisper-discovery correlation probe (preserved verbatim for peer bridge & test suites).
  function adapter._wd(senderKey, tagOrKind)
    if OS.IsSecret(tagOrKind) or OS.IsSecret(senderKey) then
      return false
    end
    local now, key = OS.Now(), type(senderKey) == "string" and senderKey or ""
    if tagOrKind == 1 then
      local ts = key ~= "" and s.ha[key]
      return ts and now >= ts and now - ts <= 600 and ts or false
    end
    if type(tagOrKind) == "string" then
      if tagOrKind:byte(1) == 64 then
        local ts = s.ct[tagOrKind:sub(2)]
        return ts and now >= ts and now - ts < 30 and ts or false
      end
      local ts = key ~= "" and s.qt[key]
      return ts and now >= ts and now - ts < 60 and ts or false
    end
    local ts = key ~= "" and s.wt[key]
    return ts and now >= ts and now - ts < 60 and ts or false
  end

  -- Arbitrates shared WUBER whisper ownership between co-resident wuber and wyft bridges.
  function A.ow(kind, reqId, senderKey, tagOrMode, rawPrice)
    local peer = host and peerBridgeId and host.Get(peerBridgeId) or nil
    if kind == "R" or kind == "Q" then
      if isConflictLoaded() then
        return false
      end
      if peer and type(peer.IsConflictLoaded) == "function" and peer.IsConflictLoaded() then
        local shift = A.sh()
        if not shift then
          return false
        end
        local price = OS.Num(rawPrice, 0)
        return isPrimaryWhisperOwner and (kind == "Q" or price >= minPrice)
          or (not isPrimaryWhisperOwner and math.floor(OS.Num(shift.price, 0)) < 10000 and (kind == "Q" or price < 10000))
      end
    end
    if not peer or not host.IsEnabled(peer.id) then
      return true
    end
    if kind == "A" or kind == "N" or kind == "P" or kind == "S" then
      local active = OS.Rider and OS.Rider.active
      return (active and active.adapterId == adapter.id) and true
        or ((active and active.adapterId == peer.id) and false or isPrimaryWhisperOwner)
    elseif kind == "C" or kind == "L" or kind == "Y" then
      local queue = OS.Driver and OS.Driver.queue
      if type(queue) == "table" then
        for idx = 1, #queue do
          if queue[idx] and queue[idx].id == reqId then
            return queue[idx].adapterId == adapter.id
          end
        end
      end
      return isPrimaryWhisperOwner
    elseif kind == "R" or kind == "Q" then
      if OS.Driver and OS.Driver.IsBroadcasting and OS.Driver.IsBroadcasting() then
        local shift = OS.Driver.GetShift and OS.Driver.GetShift()
        if type(shift) == "table" and shift.warlockOpen ~= false then
          local shiftPrice = math.floor(OS.Num(shift.price, 0))
          if minPrice > 0 and shiftPrice < minPrice then
            return false
          end
          if not isPrimaryWhisperOwner and shiftPrice < 10000 then
            return true
          end
        end
      end
      if kind == "R" then
        local joined = isLiveJoined()
        local peerFacts = type(peer.ReachFacts) == "function" and peer.ReachFacts() or nil
        local peerJoined = peerFacts and peerFacts.joined
        if joined ~= peerJoined then
          return joined and true or false
        end
      end
      return isPrimaryWhisperOwner
    end
    local selfTs = adapter._wd(senderKey, tagOrMode)
    local peerTs = peer and type(peer._wd) == "function" and peer._wd(senderKey, tagOrMode) or false
    if selfTs or peerTs then
      return selfTs and (not peerTs or selfTs > peerTs or (selfTs == peerTs and isPrimaryWhisperOwner)) or false
    end
    if tagOrMode == "" then
      return not (peer and type(peer._wd) == "function" and peer._wd(senderKey, 1) and not adapter._wd(senderKey, 1))
        and isPrimaryWhisperOwner
    end
    return type(tagOrMode) ~= "string" and isPrimaryWhisperOwner
  end

  -- ==== Inbound Packet Sub-Handlers & Message Dispatcher ====

  function A.onD(parts, chatType, isSpecialChan, chanDisplay, senderFull, senderClean, senderKey, isSelf, isLiveChan, isNextChan, isProbeChan, now)
    if not isSelf and isBlocked(senderFull, "driver") then
      countDropped()
      return
    end
    local srvClaim = OS.Str(parts[34], "")
    if not isSelf and srvClaim ~= "" then
      OS.NoteServerClaim(senderKey, srvClaim)
    end
    local myRs, peerRs = rulesetCode(), OS.Str(parts[31], ""):upper()
    if peerRs == "" and type(OS.ParseRuleset) == "function" then
      local parsed = OS.ParseRuleset(parts[17])
      if parsed ~= "" then
        peerRs = rulesetCode(parsed)
      end
    end
    local sameSrv = srvClaim ~= "" and OS.SameServerClaim(srvClaim)
    if not isSelf and myRs ~= "" and peerRs ~= "" and peerRs:match("^[A-J]$") and peerRs ~= myRs and not sameSrv then
      OS.NoteOtherRuleset(senderClean)
      countDropped()
      return
    end
    if not isSelf and ((myRs ~= "" and peerRs == myRs) or sameSrv) then
      OS.ClearOtherRuleset(senderClean)
    end
    local myFac, peerFac = OS.PlayerFaction(), parts[12]
    peerFac = (peerFac == "H" or peerFac == "A") and peerFac or OS.Str(peerFac, ""):upper():sub(1, 1)
    if (peerFac ~= "H" and peerFac ~= "A") or myFac == "" or peerFac ~= myFac then
      countDropped()
      return
    end
    local dest, price = OS.Sanitize(parts[3] or "", 32), parseStrictCopper(parts[7])
    if dest == "" or price == nil or price < 0 or price > 999999999 or not acceptSenderOrder(senderKey, parts[28], false) then
      countDropped()
      return
    end
    local rawState = OS.Str(parts[9], ""):lower()
    local st = VALID_STATES[rawState] and rawState or "paused"
    local seats = (parts[11] and parts[11] ~= "") and OS.OptNum(parts[11]) or nil
    if not isSelf then
      noteInboundTraffic(
        chatType, isSpecialChan, isLiveChan, now,
        st ~= "offline" and not OS.IsOtherRuleset(senderFull) and "d",
        chanDisplay, senderKey
      )
    end
    -- Discard unsupported third-party priority and proof flags; only count telemetry stats.
    countNonZeroStat(parts[27], "ignoredVigFlags")
    countNonZeroStat(parts[36], "ignoredVigProofs")
    stats.rx = stats.rx + 1
    local mapId = (parts[4] and parts[4] ~= "") and math.floor(OS.Num(parts[4], 0)) or 0
    local aheadQ = (parts[30] and parts[30] ~= "") and math.max(0, math.floor(OS.Num(parts[30], 0))) or 0
    if st == "offline" then
      s.ps[senderKey], s.dd[senderKey], s.sr[senderKey], s.dv[senderKey] = nil, nil, nil, nil
    end
    local buf = A.sb
    buf.name, buf.rawName, buf.dest, buf.destWire, buf.mapID = senderClean, senderFull, dest, dest, mapId
    buf.x = (mapId > 0 and parts[5] and parts[5] ~= "") and (OS.Num(parts[5], 0) / 1000) or 0
    buf.y = (mapId > 0 and parts[6] and parts[6] ~= "") and (OS.Num(parts[6], 0) / 1000) or 0
    buf.price, buf.state = price, st
    buf.seats = seats and math.max(0, math.floor(seats)) or nil
    buf.faction = peerFac
    buf.queue = math.max(OS.Num(parts[15], 0), aheadQ)
    buf.note = parts[25] or ""
    local accepted = host.ReportDriver(adapter.id, buf)
    if accepted and st ~= "offline" and not isSelf then
      recordKnownDriver(senderClean, senderFull, chatType == "WHISPER")
      boundedInsert(s.dd, "dc", senderKey, dest, 900, false, now)
      A.rv(senderKey, senderFull, parts[13], st, now)
      if parts[37] and parts[37] ~= "" and A.ip(parts[37]) > 0 then
        A.fg()
      end
      local hopped = (st == "open" and parts[29] and parts[29] ~= "")
        and A.ob(senderKey, parts[29], chatType, price)
        or false
      if chatType == "CHANNEL" and not isSpecialChan and not isNextChan and not isProbeChan and not hopped then
        adoptJoinedChan(chanDisplay)
      end
    end
  end

  function A.onX(parts, chatType, isSpecialChan, chanDisplay, senderFull, senderClean, senderKey, isSelf, isLiveChan, now)
    local rawOrd = (parts[28] and parts[28] ~= "") and parts[28] or parts[4]
    if (not isSelf and isBlocked(senderFull, "driver")) or not acceptSenderOrder(senderKey, rawOrd, true) then
      countDropped()
      return
    end
    if not isSelf then
      noteInboundTraffic(chatType, isSpecialChan, isLiveChan, now)
    end
    stats.rx = stats.rx + 1
    s.ps[senderKey], s.dd[senderKey], s.sr[senderKey], s.dv[senderKey] = nil, nil, nil, nil
    if isSelf then
      if not isTestMode() and not isConflictLoaded() and isDriving() and (now - s.sc) >= 30 then
        s.sc = now
        A.bc()
      end
      return
    end
    host.RemoveDriver(adapter.id, senderClean)
  end

  function A.onQ(parts, chatType, isSpecialChan, isGroupChat, chanDisplay, senderFull, senderClean, senderKey, isSelf, isLiveChan, isNextChan, isProbeChan, now)
    if not isSelf and isBlocked(senderFull, "rider") then
      countDropped()
      return
    end
    if not isSelf then
      noteInboundTraffic(chatType, isSpecialChan, isLiveChan, now, "r", chanDisplay, senderKey)
    end
    stats.rx = stats.rx + 1
    if chatType == "CHANNEL" and not isSelf and not isSpecialChan and not isNextChan and not isProbeChan
      and A.np(chanDisplay ~= "" and chanDisplay or (s.ch or ""), senderKey)
    then
      adoptJoinedChan(chanDisplay)
    end
    -- Discard unsupported third-party priority flag on Q; only count telemetry stat.
    countNonZeroStat(parts[5], "ignoredVigFlags")
    if not isTestMode() and not isConflictLoaded() and isDriving() and not isSelf then
      local nonce = type(parts[10]) == "string" and parts[10]:match("^(%w%w%w%w)2?$") or nil
      local isRelayNonce = (nonce ~= nil and #parts[10] == 5)
      if chatType == "WHISPER" or isGroupChat then
        A.rw(senderFull, senderClean)
      elseif nonce and not isRelayNonce and not isSpecialChan and A.rq(senderFull, senderKey, now) then
        return
      elseif not isNextChan and not isProbeChan and (now - s.ba) >= 15 and not s.tc then
        s.tc = OS.After(0.5 + math.random() * 2.5, function()
          s.tc = nil
          if not isTestMode() and not isConflictLoaded() and isEnabled() and isDriving() and (OS.Now() - s.ba) >= 15 then
            A.bc()
          end
        end)
      end
    end
  end

  function A.onK(parts, senderFull, isSelf)
    if isSelf or isBlocked(senderFull, "driver") then
      countDropped()
      return
    end
    s.sp, stats.rx = true, stats.rx + 1
    local added = 0
    for idx = 3, math.min(10, #parts) do
      local entry = OS.Str(parts[idx], ""):match("^%s*(.-)%s*$") or ""
      if entry ~= "" then
        local peerName, scoreStr = entry:match("^(.-):(%-?%d+%.?%d*)$")
        local ok = true
        if peerName then
          local score = OS.Num(scoreStr, 10)
          if score < 0 or score >= 10 then
            ok = false
          else
            entry = peerName
          end
        elseif entry:find(":", 1, true) then
          ok = false
        end
        if ok and addGossipName(entry) then
          added = added + 1
        end
      end
    end
    if added > 0 then
      A.fg()
    end
  end

  function A.onW(parts, chatType, isSpecialChan, chanDisplay, senderFull, senderKey, isSelf, isLiveChan, now)
    if not isSelf and isBlocked(senderFull, "rider") then
      countDropped()
      return
    end
    local dest = OS.Sanitize(parts[3] or "", 32)
    local copper = OS.OptNum(parts[4])
    local fac = OS.Str(parts[5], ""):upper():sub(1, 1)
    if dest == "" or copper == nil or copper < 0 or copper > 500000
      or (fac ~= "H" and fac ~= "A") or fac ~= OS.PlayerFaction()
    then
      countDropped()
      return
    end
    if not isSelf then
      noteInboundTraffic(chatType, isSpecialChan, isLiveChan, now, "r", chanDisplay, senderKey)
    end
    stats.rx = stats.rx + 1
  end

  function A.onWh(kind, parts, senderFull, senderClean, senderKey, isSelf)
    if kind == "Z" or kind == "M" or kind == "I" then
      if kind ~= "I" and (isSelf or isBlocked(senderFull, "driver")) then
        countDropped()
        return
      end
      A.il(kind, parts, senderKey)
      return
    end
    local reqId = parts[3]
    if type(reqId) ~= "string" or #reqId ~= 6 or reqId:find("[^A-Za-z]") then
      countDropped()
      return
    end
    local countRx, rideEv = true, nil
    if kind == "R" then
      if isConflictLoaded() or (not isSelf and isBlocked(senderFull, "rider")) then
        countDropped()
        return
      end
      host.OnIncomingRequest(adapter.id, {
        id = reqId,
        rider = senderClean,
        rawRider = senderFull,
        dest = parts[4] or "",
        price = OS.Num(parts[5], 0),
        version = parts[8] or "",
      })
    elseif kind == "A" then
      if not isSelf and isBlocked(senderFull, "driver") then
        countDropped()
        return
      end
      rideEv = { price = parseStrictCopper(parts[4]), eta = OS.Num(parts[5], 0) }
    elseif kind == "N" then
      if not isSelf and isBlocked(senderFull, "driver") then
        countDropped()
        return
      end
      local reason = OS.Sanitize(parts[4] or "busy", 32)
      rideEv = { reason = reason ~= "" and reason or "busy" }
    elseif kind == "C" then
      s.qp[reqId], rideEv = nil, {}
    elseif kind == "P" then
      rideEv = { pos = OS.Num(parts[4], 0), eta = OS.Num(parts[5], 0) }
    elseif kind == "S" then
      if not isSelf and isBlocked(senderFull, "driver") then
        countDropped()
        return
      end
      local stage = OS.Str(parts[4], ""):lower()
      if stage == "waiting" then
        stage = "portal"
      elseif stage == "crew" then
        stage = "gift"
      end
      local isFree = (stage == "gift" and OS.Str(parts[5], ""):lower() == "g") or nil
      local payee = (not isFree and parts[5]) and cleanName(parts[5]) or ""
      local crew = nil
      for idx = 6, 11 do
        if parts[idx] and parts[idx] ~= "" then
          local member = cleanName(parts[idx])
          if member ~= "" then
            crew = crew or {}
            crew[#crew + 1] = member
          end
        end
      end
      rideEv = { stage = stage, free = isFree, payee = payee ~= "" and payee or nil, crew = crew }
    elseif kind == "L" or kind == "Y" then
      rideEv = {}
    elseif kind == "T" then
      return
    else
      countRx = false
      countDropped()
    end
    if rideEv then
      rideEv.kind, rideEv.id, rideEv.from = kind, reqId, senderClean
      host.OnRideEvent(adapter.id, rideEv)
    end
    if countRx then
      if not isSelf then
        s.sp = true
      end
      stats.rx = stats.rx + 1
    end
  end

  function adapter.HandleMessage(rawMsg, rawChatType, rawSender, rawChanName)
    if not isEnabled() then
      return
    end
    syncFactionChange()
    if OS.IsSecret(rawMsg) then
      countDropped()
      return
    end
    local msg = OS.Str(rawMsg, "")
    if msg == "" or #msg > 255 then
      if msg ~= "" then
        countDropped()
      end
      return
    end
    local chatType = (not OS.IsSecret(rawChatType) and (rawChatType == "CHANNEL" or rawChatType == "WHISPER"))
      and rawChatType
      or OS.Str(rawChatType, ""):upper()
    local chanDisplay, chanLower, isSpecialChan = "", "", false
    if chatType == "CHANNEL" then
      if OS.IsSecret(rawChanName) then
        countDropped()
        return
      end
      chanDisplay = stripChannelNum(rawChanName)
      chanLower = chanDisplay:lower()
      if (chanPrefixLower == "wuber" and chanLower:sub(1, 4) == "wyft")
        or (chanPrefixLower == "wyft" and chanLower:sub(1, 5) == "wuber")
      then
        return
      end
    end
    local parts = OS.Split(msg, "~")
    local kind, proto = parts[1], OS.Num(parts[2], 0)
    if not kind or proto ~= OS.PROTO then
      countDropped()
      return
    end
    local senderFull = fullName(rawSender)
    local senderClean = cleanName(senderFull)
    if senderClean == "" then
      countDropped()
      return
    end
    local isGroupChat = (chatType == "GUILD" or chatType == "PARTY" or chatType == "RAID")
    local validTransport = ((kind == "D" or kind == "X" or kind == "W" or kind == "VG")
      and (chatType == "CHANNEL" or chatType == "WHISPER"))
      or (kind == "Q" and (chatType == "CHANNEL" or chatType == "WHISPER" or isGroupChat))
      or (kind == "K" and (chatType == "WHISPER" or isGroupChat))
      or (chatType == "WHISPER")
    if not validTransport then
      countDropped()
      return
    end
    local isSelf, senderKey = OS.IsSelf(senderFull), toKey(senderFull)
    if chatType == "CHANNEL" then
      isSpecialChan = (chanLower == legacyChan or chanLower:match(A.sp) ~= nil)
      if A.wb and chanLower ~= "" and wuberScan.a and wuberScan.x[chanLower]
        and (not s.ch or chanLower ~= s.ch:lower())
      then
        return
      end
      if chanDisplay == "" and not isPrimaryWhisperOwner and peerBridgeId and host.IsEnabled(peerBridgeId) then
        return
      end
      if chanDisplay ~= "" and not isSpecialChan and not parseSlotChan(chanDisplay) then
        countDropped()
        return
      end
    elseif not A.ow(kind, parts[3], senderKey, (kind == "Z" or kind == "M") and (parts[6] or "") or nil, parts[5]) then
      return
    end
    -- Discard third-party proof packets unconditionally without decoding.
    if kind == "VG" then
      countDropped()
      if isSelf or not isBlocked(senderFull, "any") then
        incStat("ignoredVigProofs")
      end
      return
    end
    local now = OS.Now()
    pruneStateTables(now)
    local isNextChan, isProbeChan, isLiveChan = false, false, false
    if chatType == "CHANNEL" then
      isNextChan = s.nc ~= nil and chanLower ~= "" and chanLower == s.nc:lower()
      isProbeChan = s.pc ~= nil and chanLower ~= "" and chanLower == s.pc:lower()
      isLiveChan = s.ch ~= nil and ((chanDisplay == "" and rawChanName == nil) or chanLower == s.ch:lower())
    end
    if isSelf and chatType == "CHANNEL" and not isSpecialChan then
      if chanLower ~= "" then
        s.jp[chanLower] = nil
      end
      if kind == "D" and isProbeChan then
        A.fd(true)
        return
      end
      if kind == "D" and isNextChan and s.fo > 0 and (now - s.fo) <= 12 then
        A.po()
        return
      end
      if (kind == "D" or kind == "Q") and isLiveChan then
        local echoRecovered = (s.oe <= 0 or (now - s.oe) > 600)
        s.oe, s.em, s.ou, s.lf = now, 0, 0, 0
        s.tx = cancelTimer(s.tx)
        A.fp()
        if kind == "D" and isDriving() then
          A.db()
        end
        if echoRecovered then
          emitNetworksChanged()
        end
      end
    end
    if isNextChan and not isSelf and ((kind == "D" and parts[29] == tostring(s.ns)) or kind == "Q") then
      s.na = now
      if isDriving() and not isTestMode() and not isConflictLoaded() and (now - s.lm) >= 15 and not s.tm then
        s.tm = OS.After(2, function()
          s.tm = nil
          A.mr()
        end)
      end
    end
    if chatType == "WHISPER" and not isSelf and senderKey ~= "" then
      s.nf[senderKey] = nil
      OS.ClearOtherRuleset(senderClean)
    end
    if kind == "D" then
      A.onD(parts, chatType, isSpecialChan, chanDisplay, senderFull, senderClean, senderKey, isSelf, isLiveChan, isNextChan, isProbeChan, now)
    elseif kind == "X" then
      A.onX(parts, chatType, isSpecialChan, chanDisplay, senderFull, senderClean, senderKey, isSelf, isLiveChan, now)
    elseif kind == "Q" then
      A.onQ(parts, chatType, isSpecialChan, isGroupChat, chanDisplay, senderFull, senderClean, senderKey, isSelf, isLiveChan, isNextChan, isProbeChan, now)
    elseif kind == "K" then
      A.onK(parts, senderFull, isSelf)
    elseif kind == "W" then
      A.onW(parts, chatType, isSpecialChan, chanDisplay, senderFull, senderKey, isSelf, isLiveChan, now)
    elseif chatType == "WHISPER" then
      A.onWh(kind, parts, senderFull, senderClean, senderKey, isSelf)
    end
  end

  -- ==== WoW Event Handlers & Periodic Maintenance ====

  isServerReady = function()
    if OS.PlayerFaction() == "" then
      return false
    end
    return (OS.AreServerChannelsReady and OS.AreServerChannelsReady()) or (findJoinedSlot(false) ~= nil)
  end

  finishLoginSettle = function()
    s.ts = cancelTimer(s.ts)
    if OS.PlayerFaction() == "" then
      s.ld, s.ly = true, false
      return
    end
    s.ld, s.ly, s.ls = false, false, true
    if not isTestMode() and isEnabled() and not checkConflictReset() then
      ensureConnected(true)
    end
  end

  local function resumeDeferredWork()
    if isTestMode() or not isEnabled() then
      return
    end
    syncFactionChange()
    if isChanBlocked() or s.lg then
      return
    end
    if #s.wq > 0 and not s.tz then
      pumpWdQueue()
    end
    if s.nc and not s.nq and getChanId(s.nc) > 0 then
      A.cq(s.nc)
    end
    if s.ld then
      if isServerReady() and not s.ly then
        s.ly, s.ts = true, cancelTimer(s.ts)
        s.ts = OS.After(2, finishLoginSettle)
      end
      return
    end
    if not s.jd then
      return
    end
    s.jd = false
    if s.lk or s.ca or checkConflictReset() then
      return
    end
    if isLiveJoined() then
      if not s.tl then
        armLockTimeout(s.ch, s.sl)
      end
    else
      ensureConnected()
    end
  end

  local function failWalkSlot(slot, shouldLeave, reason)
    local chan = slotName(slot)
    if not chan then
      return
    end
    if s.jc and s.jc:lower() == chan:lower() then
      s.jc, s.tj = nil, cancelTimer(s.tj)
    end
    advanceWalkSlot(chan, slot, shouldLeave, reason)
  end

  local function onChannelNotice(_, notice, _, _, chanDisplay, _, _, _, chanIdx, chanName)
    if isTestMode() or not isEnabled() then
      return
    end
    if isConflictLoaded() then
      if not s.cd then
        enterConflictSuppression()
      end
      return
    end
    local ev = OS.Str(notice, ""):upper()
    if not REFUSAL_EVENTS[ev] and ev ~= "YOU_LEFT" and ev ~= "YOU_JOINED" and ev ~= "YOU_CHANGED" then
      return
    end
    if (ev == "YOU_JOINED" or ev == "YOU_CHANGED") and OS.OptNum(chanIdx) == 0 then
      return
    end
    if s.ca and ev == "YOU_LEFT" then
      s.ca = false
      if not s.cd then
        s.mj = false
      end
      emitNetworksChanged()
      if not s.ch and not s.lk and not s.ld then
        scheduleNextWalkAttempt(false)
      end
    end
    local token = resolveChannelToken(chanDisplay, chanName)
    syncFactionChange()
    local slot = (token ~= "") and parseSlotChan(token) or nil
    if not slot then
      if s.ld and ev == "YOU_JOINED" and isServerReady() and not s.ly then
        s.ly, s.ts = true, cancelTimer(s.ts)
        s.ts = OS.After(2, finishLoginSettle)
      end
      return
    end
    if s.ld and ev == "YOU_JOINED" then
      s.ts, s.ld, s.ly, s.ls = cancelTimer(s.ts), false, false, true
    end
    local chan = slotName(slot)
    if not chan then
      return
    end
    local lowerChan = chan:lower()
    expandScanLimit(slot)
    if A.wb and isScanSuppressingChannel(lowerChan, ev == "YOU_LEFT") and (not s.ch or lowerChan ~= s.ch:lower()) then
      return
    end
    if ev == "YOU_JOINED" or ev == "YOU_CHANGED" then
      s.jp[lowerChan] = nil
    end
    local isProbe = (s.px ~= nil and s.px == slot)
    local isNext = ((s.ns ~= nil and s.ns == slot) or (s.pq ~= nil and s.pq == slot))
    local refusalKind = (ev == "WRONG_PASSWORD" or ev == "CHANNEL_PASSWORD_REQUEST" or ev == "BANNED") and "lock"
      or (ev == "NOT_ALLOWED_IN_CHANNEL" and "refused" or false)
    if isProbe then
      if ev == "YOU_JOINED" or ev == "YOU_CHANGED" then
        hideChan(chan)
        A.pd(chan)
        s.tp = cancelTimer(s.tp)
        s.tp = OS.After(10, function()
          s.tp = nil
          if s.pc == chan then
            A.fd(false, "silent")
          end
        end)
        return
      end
      if ev == "YOU_LEFT" and (A.wg() or OS.WasRecentOwnLeave(chan, 2)) then
        return
      end
      if refusalKind == "lock" then
        hidePwd()
      end
      A.fd(false, refusalKind or "silent")
      return
    end
    if isNext then
      if ev == "YOU_JOINED" or ev == "YOU_CHANGED" then
        local wasSame = (s.nc ~= nil and s.nc:lower() == lowerChan)
        local voice = (s.pv or s.nv) and true or false
        hideChan(chan)
        A.cf(lowerChan)
        s.nc, s.ns, s.pn, s.pq, s.nv, s.pv, s.te = chan, slot, nil, nil, voice, false, cancelTimer(s.te)
        if not wasSame then
          s.nq, s.nu = false, 0
          if voice or not isDriving() then
            s.np = OS.Now()
          end
        end
        if voice and isDriving() and not s.nm then
          A.mr()
        end
        if not s.nq then
          A.cq(chan)
        end
        emitNetworksChanged()
        return
      end
      if ev == "YOU_LEFT" and (A.wg() or OS.WasRecentOwnLeave(chan, 2)) then
        return
      end
      if refusalKind == "lock" then
        hidePwd()
      end
      if ev == "NOT_ALLOWED_IN_CHANNEL" then
        s.pr[lowerChan] = true
        if s.oe > 0 and s.oe >= s.ja then
          A.fp()
        end
      end
      A.fx(chan, slot, refusalKind, ev ~= "YOU_LEFT")
      return
    end
    if ev == "YOU_JOINED" or ev == "YOU_CHANGED" then
      s.ca = false
      if checkConflictReset() then
        return
      end
      if isLockedAndJoined() and s.sl ~= slot then
        return
      end
      if s.sl ~= slot and isLiveJoined() and OS.WasRecentOwnLeave(chan, 2)
        and (not s.jc or s.jc:lower() ~= lowerChan)
      then
        A.lv(chan)
        return
      end
      local prevChan, prevSlot = s.rc or s.ch, s.sl
      s.jc, s.rc, s.dp, s.tj, s.td = nil, nil, nil, cancelTimer(s.tj), cancelTimer(s.td)
      if s.sl ~= slot then
        s.ja = OS.Now()
      end
      s.ch, s.sl, s.ws, s.wi, s.mj, s.cd = chan, slot, slot, true, false, false
      s.cu[lowerChan], s.ck[lowerChan], s.tw = nil, nil, cancelTimer(s.tw)
      A.cf(lowerChan)
      if s.ph == slot then
        s.ph = nil
      end
      if slot == 1 and s.s1 == 0 then
        s.s1 = OS.Now()
      elseif slot > 1 then
        s.s1 = 0
        if isDriving() and (prevSlot == 1 or (s.nl or 0) <= 0) then
          s.nl = A.nl(s.ds)
          A.sd()
        end
      end
      if ev == "YOU_JOINED" then
        hideChan(chan)
        leaveIfDifferent(prevChan, lowerChan)
      end
      if not s.lk then
        armLockTimeout(s.ch, slot)
        if s.lp ~= slot then
          s.lp = slot
          adapter:Ping()
        end
      end
      if ev == "YOU_JOINED" then
        if isDriving() then
          A.bc()
        elseif not s.nc then
          A.se()
        end
      end
      emitNetworksChanged()
      return
    end
    if ev == "YOU_LEFT" and ((s.sl ~= nil and slot ~= s.sl) or (s.sl == nil and isInCooldown(lowerChan)) or A.wg()) then
      return
    end
    if ev == "YOU_LEFT" and OS.WasRecentOwnLeave(chan, 2) then
      if s.sl == slot and getChanId(chan) <= 0 then
        s.ch, s.sl, s.lk, s.lp = nil, nil, false, nil
        A.rp()
        s.ws, s.nj = slot, 0
        ensureConnected()
        emitNetworksChanged()
      end
      return
    end
    if refusalKind == "lock" then
      hidePwd()
    end
    failWalkSlot(slot, ev ~= "YOU_LEFT", refusalKind)
  end

  local function lockOutSlot(slot, chan, shouldLeave)
    if s.px == slot then
      A.fd(false, "lock")
    elseif s.ns == slot or s.pq == slot then
      A.fx(chan, slot, "lock", true)
    else
      failWalkSlot(slot, shouldLeave, "lock")
    end
  end

  local function onChannelPasswordRequest(_, rawChan)
    if shouldSuppressChannelOps() then
      return
    end
    local slot = parseSlotChan(stripChannelNum(rawChan))
    if not slot then
      return
    end
    local chan = slotName(slot)
    if A.wb and chan and isScanSuppressingChannel(chan:lower(), true)
      and (not s.ch or chan:lower() ~= s.ch:lower())
    then
      return
    end
    hidePwd()
    lockOutSlot(slot, chan, true)
  end

  local function onChannelNoticeUser(_, notice, targetPlayer, _, chanDisplay, _, _, _, _, chanName)
    if shouldSuppressChannelOps() then
      return
    end
    local ev = OS.Str(notice, ""):upper()
    local isPwdChanged = (ev == "PASSWORD_CHANGED")
    if not isPwdChanged and ev ~= "PLAYER_KICKED" and ev ~= "PLAYER_BANNED" and ev ~= "BANNED" then
      return
    end
    local slot = parseSlotChan(resolveChannelToken(chanDisplay, chanName))
    if not slot then
      return
    end
    local chan = slotName(slot)
    if A.wb and chan and isScanSuppressingChannel(chan:lower(), true)
      and (not s.ch or chan:lower() ~= s.ch:lower())
    then
      return
    end
    if not isPwdChanged then
      if OS.IsSecret(targetPlayer) then
        return
      end
      local target = OS.Str(targetPlayer, "")
      if target == "" or not OS.IsSelf(target) then
        return
      end
    else
      hidePwd()
      if not (s.sl == slot or s.px == slot or s.ns == slot or s.pq == slot
        or (s.jc and chan and s.jc:lower() == chan:lower()))
      then
        return
      end
    end
    lockOutSlot(slot, chan, isPwdChanged)
  end

  -- Guarded by `not isConflictLoaded()` so standalone addon probes never evict drivers or flag cap hits.
  local function onSystemMessage(_, rawMsg)
    if not host or OS.IsSecret(rawMsg) or isTestMode() or not isEnabled() or isConflictLoaded() then
      return
    end
    local msg = OS.Str(rawMsg, "")
    if msg == "" then
      return
    end
    if OS.IsChannelCapMessage(msg) then
      if not (s.ch and getChanId(s.ch) > 0) then
        markChannelCapHit()
      else
        A.cn()
        OS.NoteChannelCapHit()
        emitNetworksChanged()
      end
      return
    end
    local missingPlayer = OS.MatchPlayerNotFound(msg) or nil
    if not missingPlayer then
      return
    end
    local key = toKey(missingPlayer)
    if key == "" then
      return
    end
    local now = OS.Now()
    pruneStateTables(now)
    boundedInsert(s.nf, "ny", key, now + 360, 360, true, now)
    s.gd[key], s.dd[key], s.sr[key], s.dv[key] = nil, nil, nil, nil
    for idx = #s.wq, 1, -1 do
      if s.wq[idx] and s.wq[idx].key == key then
        table.remove(s.wq, idx)
      end
    end
    host.RemoveDriver(adapter.id, missingPlayer)
    if not host.IsEnabled("native") and (isPrimaryWhisperOwner or not (peerBridgeId and host.IsEnabled(peerBridgeId))) then
      OS.Emit("DRIVER_UNREACHABLE", missingPlayer)
    end
  end

  -- Register 12 per-instance WoW events + 15s periodic maintenance ticker.
  OS.RegisterEvent("CHAT_MSG_ADDON", function(_, prefix, msg, chatType, sender, _, _, chanIdx, chanName)
    if not isTestMode() and OS.Str(prefix, "") == adapter.prefix then
      adapter.HandleMessage(msg, chatType, sender, OS.ResolveAddonChan(chanIdx, chanName))
    end
  end)
  OS.RegisterEvent("CHAT_MSG_CHANNEL_NOTICE", onChannelNotice)
  OS.RegisterEvent("CHAT_MSG_CHANNEL_NOTICE_USER", onChannelNoticeUser)
  OS.RegisterEvent("CHANNEL_PASSWORD_REQUEST", onChannelPasswordRequest)
  OS.RegisterEvent("CHAT_MSG_SYSTEM", onSystemMessage)
  for _, evName in ipairs({ "PLAYER_REGEN_ENABLED", "ADDON_RESTRICTION_STATE_CHANGED", "ZONE_CHANGED_NEW_AREA" }) do
    OS.RegisterEvent(evName, resumeDeferredWork)
  end
  OS.RegisterEvent("PLAYER_ENTERING_WORLD", function()
    s.we = OS.Now()
    resumeDeferredWork()
  end)
  -- Intentionally keeps s.tr (allRefusedTimer) alive across loading screens.
  OS.RegisterEvent("LOADING_SCREEN_ENABLED", function()
    s.lg = true
    s.hl = (s.tl ~= nil)
    s.hj = (s.tw ~= nil or s.tj ~= nil)
    s.jc, s.rc = nil, nil
    A.cn()
    s.tl = cancelTimer(s.tl)
    s.tw = cancelTimer(s.tw)
    s.tj = cancelTimer(s.tj)
    s.td = cancelTimer(s.td)
    s.tx = cancelTimer(s.tx)
    s.tf = cancelTimer(s.tf)
    s.tk = cancelTimer(s.tk)
    s.tp = cancelTimer(s.tp)
    s.te = cancelTimer(s.te)
    s.tm = cancelTimer(s.tm)
  end)
  OS.RegisterEvent("LOADING_SCREEN_DISABLED", function()
    s.lg, s.we = false, OS.Now()
    if isTestMode() or not isEnabled() then
      s.hl, s.hj = false, false
      return
    end
    if s.pc then
      A.fd(false, "cap")
    end
    local hadLock, hadJoin = s.hl, s.hj
    s.hl, s.hj = false, false
    if not s.lk and not s.ca then
      if hadLock and isLiveJoined() then
        armLockTimeout(s.ch, s.sl)
      elseif hadJoin then
        scheduleNextWalkAttempt(false)
      end
    end
    if isDriving() and not s.pc and s.sl and s.sl > 1 and not s.tk then
      A.sd()
    end
    if not s.nc then
      A.se(4)
    end
    resumeDeferredWork()
  end)
  OS.RegisterEvent("PLAYER_LOGIN", function()
    if isTestMode() or not isEnabled() then
      return
    end
    syncFactionChange(true)
    if checkConflictReset() then
      return
    end
    if isServerReady() then
      finishLoginSettle()
    else
      s.ld, s.ly, s.ls, s.ts = true, false, false, cancelTimer(s.ts)
      s.ts = OS.After(8, finishLoginSettle)
    end
  end)

  OS.Every(15, function()
    A.cx()
    if A.ab() or not A.ui() or isChanBlocked() or s.lg or s.ld then
      return
    end
    A.sq()
    if next(s.gd) then
      A.fg(true)
    end
    A.pk()
    local now = OS.Now()
    if now < s.dr or (now - s.dr) >= 60 then
      adapter:WhisperDiscoveryRound(false)
    end
    if #s.wq > 0 and not s.tz then
      pumpWdQueue()
    end
  end)

  OS.AdapterHost.Register(adapter)
  return adapter
end

-- ==== 12-Slot Wuber Diagnostic Scanner ====

local function scheduleScanTimer(delay, fn)
  local idx = #wuberScan.t + 1
  wuberScan.t[idx] = OS.After(delay, function()
    wuberScan.t[idx] = nil
    if wuberScan.a then
      fn()
    end
  end)
end

function OS.StopWuberScan(reason)
  if not wuberScan.a then
    OS.Print("No Wuber scan.")
    return false
  end
  for idx, timer in pairs(wuberScan.t) do
    cancelTimer(timer)
    wuberScan.t[idx] = nil
  end
  local slotStats = OS.GetChannelSlotStats()
  local rsLabel = wuberScan.r ~= "" and wuberScan.r or "Auto"
  local joinedCount, activeCount, driverTotal, leftTemp = 0, 0, 0, 0
  OS.Print("Wuber 12-slot scan " .. (reason or "complete (60s)") .. " [" .. rsLabel .. " " .. wuberScan.f .. "]:")
  for slot = 1, 12 do
    local bucket = wuberScan.s[slot]
    if OS.GetChannelIdByName(bucket.n) > 0 then
      bucket.j = true
    elseif OS.IsChannelDisabled(bucket.n) then
      bucket.d = true
    end
    if bucket.j then
      joinedCount = joinedCount + 1
    end
    if bucket.mn > 0 then
      activeCount = activeCount + 1
      driverTotal = driverTotal + bucket.mn
    end
    local statusText = bucket.c and ("CAP (" .. slotStats.count .. "/" .. slotStats.cap .. ")")
      or (bucket.r and OS.RefusalText(bucket.r))
      or (bucket.d and not bucket.j and "Disabled slot")
      or (bucket.j and "OK" or "Not joined")
    local detailText = (bucket.j or bucket.mn > 0 or bucket.on > 0 or bucket.pn > 0)
      and (" - " .. bucket.mn .. " " .. rsLabel .. " drv"
        .. (#bucket.sm > 0 and (" (" .. table.concat(bucket.sm, ", ") .. ")") or "")
        .. (bucket.on > 0 and (", " .. bucket.on .. " other-rs") or "")
        .. (bucket.pn > 0 and (", " .. bucket.pn .. " peers") or ""))
      or ""
    OS.Print("#" .. slot .. " " .. bucket.n .. (bucket.p and " (active)" or "") .. ": " .. statusText .. detailText)
  end
  for lowerChan, chanName in pairs(wuberScan.x) do
    wuberScan.l[lowerChan] = OS.Now() + 5
    if OS.LeaveChan(chanName) then
      leftTemp = leftTemp + 1
    end
  end
  wuberScan.a, wuberScan.x, wuberScan.b = false, {}, {}
  OS.Print("Summary: " .. joinedCount .. "/12 joined, " .. activeCount .. " active (" .. driverTotal .. " drv). Left " .. leftTemp .. " temp.")
  return true
end

function OS.StartWuberScan()
  local fac = OS.PlayerFaction()
  local inTest = OS.IsTestMode()
  local blocked = OS.InCombat() or OS.IsChanBlocked()
  if inTest or blocked or (fac ~= "A" and fac ~= "H") or wuberScan.a then
    OS.Print(inTest and "Off Test Mode." or (wuberScan.a and "Scan active." or "Blocked in combat/PvP."))
    return false, inTest and "test_mode" or (wuberScan.a and "running" or (blocked and "restricted" or "no_faction"))
  end
  OS.RegisterPrefix("WUBER")
  wuberScan.a, wuberScan.x, wuberScan.l = true, {}, {}
  wuberScan.s, wuberScan.b, wuberScan.t = {}, {}, {}
  wuberScan.f, wuberScan.r, wuberScan.c = fac, OS.DetectRuleset(), OS.RulesetCode()
  local joinOrder = 0
  for slot = 1, 12 do
    local chanName = "Wuber" .. SLOT_WORDS[slot] .. fac
    local lowerChan = chanName:lower()
    local bucket = { n = chanName, md = {}, mn = 0, od = {}, on = 0, pr = {}, pn = 0, sm = {} }
    wuberScan.s[slot], wuberScan.b[lowerChan] = bucket, bucket
    if OS.GetChannelIdByName(chanName) > 0 then
      bucket.p, bucket.j = true, true
    elseif OS.IsChannelDisabled(chanName) then
      bucket.p, bucket.d = true, true
    else
      joinOrder = joinOrder + 1
      local function joinSlotNow()
        if OS.IsChanBlocked() then
          return
        end
        if OS.GetChannelSlotStats().full then
          bucket.c = true
          return
        end
        wuberScan.x[lowerChan] = chanName
        local chanId, joinErr = OS.JoinChan(chanName)
        if joinErr == "channel_cap" then
          bucket.c, wuberScan.x[lowerChan] = true, nil
        elseif joinErr == "restricted" then
          wuberScan.x[lowerChan] = nil
        elseif chanId and chanId > 0 then
          bucket.j = true
          OS.HideAddonChannel(chanName)
        end
      end
      if joinOrder == 1 then
        joinSlotNow()
      else
        scheduleScanTimer((joinOrder - 1) * 0.25, joinSlotNow)
      end
    end
    scheduleScanTimer(3.5 + (slot - 1) * 0.25, function()
      local chanId = OS.GetChannelIdByName(chanName)
      if chanId > 0 then
        bucket.j = true
        OS.SendAddonMsg("WUBER", "Q~1~1~~~~~~" .. OS.VERSION .. "~" .. OS.NewId():sub(1, 4), "CHANNEL", chanId)
      end
    end)
  end
  scheduleScanTimer(60, function()
    OS.StopWuberScan("complete (60s)")
  end)
  OS.Print("Scanning 12 Wuber slots (60s)...")
  return true
end

-- Register 3 module-level WoW events for the diagnostic scanner.
OS.RegisterEvent("CHAT_MSG_ADDON", function(_, prefix, msg, chatType, sender, _, _, chanIdx, chanName)
  local bucket = wuberScan.a
    and OS.Str(prefix, "") == "WUBER"
    and OS.Str(chatType, ""):upper() == "CHANNEL"
    and not OS.IsSecret(msg)
    and wuberScan.b[stripChannelNum(OS.ResolveAddonChan(chanIdx, chanName)):lower()]
  local text = bucket and OS.Str(msg, "") or ""
  if text == "" or #text > 255 then
    return
  end
  local parts = OS.Split(text, "~")
  if not parts[1] or OS.Num(parts[2], 0) ~= OS.PROTO then
    return
  end
  local full = OS.FullName(sender)
  local clean, key = OS.CleanName(full), OS.Key(full)
  if clean == "" or key == "" then
    return
  end
  if OS.IsSelf(full) then
    bucket.j = true
    return
  end
  if parts[1] == "D" then
    if OS.Str(parts[12], ""):upper():sub(1, 1) ~= wuberScan.f then
      return
    end
    local srvClaim, peerRs = OS.Str(parts[34], ""), OS.Str(parts[31], ""):upper()
    if peerRs == "" then
      local parsed = OS.ParseRuleset(parts[17])
      peerRs = parsed ~= "" and OS.RulesetCode(parsed)
        or (srvClaim:match("^[A-Ja-j]%d+$") and srvClaim:sub(1, 1):upper() or "")
    end
    if wuberScan.c ~= "" and peerRs ~= "" and peerRs:match("^[A-J]$") and peerRs ~= wuberScan.c
      and not (srvClaim ~= "" and OS.SameServerClaim(srvClaim))
    then
      if not bucket.od[key] then
        bucket.od[key], bucket.on = true, bucket.on + 1
      end
    elseif not bucket.md[key] then
      bucket.md[key], bucket.mn = true, bucket.mn + 1
      if #bucket.sm < 3 then
        bucket.sm[#bucket.sm + 1] = clean
      end
    end
  elseif (parts[1] == "Q" or parts[1] == "X" or parts[1] == "W") and not bucket.pr[key] then
    bucket.pr[key], bucket.pn = true, bucket.pn + 1
  end
end)

OS.RegisterEvent("CHAT_MSG_CHANNEL_NOTICE", function(_, notice, _, _, chanDisplay, _, _, _, _, chanName)
  local bucket = wuberScan.a and wuberScan.b[resolveChannelToken(chanDisplay, chanName):lower()]
  local ev = bucket and OS.Str(notice, ""):upper()
  if ev == "YOU_JOINED" or ev == "YOU_CHANGED" then
    bucket.j = true
    OS.HideAddonChannel(bucket.n)
  elseif ev and REFUSAL_EVENTS[ev] then
    bucket.r = ev
    if ev == "WRONG_PASSWORD" or ev == "CHANNEL_PASSWORD_REQUEST" then
      OS.HidePwd()
    end
  end
end)

OS.RegisterEvent("CHANNEL_PASSWORD_REQUEST", function(_, rawChan)
  local bucket = wuberScan.a and wuberScan.b[stripChannelNum(rawChan):lower()]
  if bucket then
    bucket.r = "CHANNEL_PASSWORD_REQUEST"
    OS.HidePwd()
  end
end)

-- ==== Default Wuber Bridge Registration ====

OS.CreateWuberCompatBridge({
  id = "wuber",
  label = "Wuber Bridge (WUBER)",
  prefix = "WUBER",
  chanPrefix = "Wuber",
  legacyChan = "wubernet",
  addonName = "Wuber",
  minPrice = 10000,
  useHelper = true,
  liveDbKey = "wuberLiveChannel",
  knownDbKey = "wuberKnownDrivers",
  orderDbKey = "wuberOrderLast",
  peerBridgeId = "wyft",
  isPrimaryWhisperOwner = true,
})
