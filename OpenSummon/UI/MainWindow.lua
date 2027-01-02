-- UI/MainWindow.lua
-- Primary OpenSummons interface: Ride/Drive/Networks/Blocklist/Settings tabs,
-- Driver Mini HUD + Queue Drawer + secure Cast Buttons, Rider Floating HUD,
-- diagnostic/config/stats/messages/competition modals, live Resize Mode,
-- WoW/bus event wiring, keybindings, and the /os slash router.

local _, OS = ...

-- ==== Module State & Core Aliases ====

local UI = {
  activeTab = "ride",
  rideMode = "choose",
  driveMode = "overview",
  statsPeriod = "all",
  mageOnlyFilter = false,
  compFilterMode = "dest",
  driverScrollOffset = 0,
  blockScrollOffset = 0,
  queueScrollOffset = 0,
  mageQueueScrollOffset = 0,
  compScrollOffset = 0,
  selectedReqId = nil,
  selectedMageReqId = nil,
  selectedDriverKey = nil,
  blockRoleIdx = 1,
  castButtonDirty = false,
  riderBtnDirty = false,
  castScaleDirty = false,
  resizeMode = false,
  lastRideId = nil,
  lastReachTick = 0,
  listHovering = false,
  listDirty = false,
}
OS.MainWindow = UI

local UITheme = OS.UITheme
local PALETTE = UITheme.PALETTE
local PaintBackdrop = UITheme.PaintBackdrop
local ApplyButtonStyle = UITheme.ApplyButtonStyle
local SetButtonAttention = UITheme.SetButtonAttention
local SetButtonDim = UITheme.SetSummonButtonDim
local SafeNum = UITheme.SafeNum

local floor, max, min, tconcat = math.floor, math.max, math.min, table.concat
local AdapterHost, Driver, Rider, Block = OS.AdapterHost, OS.Driver, OS.Rider, OS.Block
local Str, Num, Sanitize, FormatMoney, TruncUtf8 = OS.Str, OS.Num, OS.Sanitize, OS.FormatMoney, OS.TruncUtf8
local IsSecret, EnsureDB = OS.IsSecret, OS.EnsureDB
local Print, InCombat, IsRestricted, IsTestMode = OS.Print, OS.InCombat, OS.IsRestricted, OS.IsTestMode

local EMPTY = {}
local CYAN_BORDER = { 0.22, 0.741, 0.973, 0.7 }
local ADAPTER_TAGS = {
  native = "[|cff38bdf8OS|r]",
  wuber = "[|cffa855f7W|r]",
  wyft = "[|cff2dd4bfWY|r]",
  sumunion = "[|cff34d399U|r]",
  chat = "[|cff94a3b8Chat|r]",
  whisper = "[|cff94a3b8Whisp|r]",
}

-- ==== Core Predicates & Widget Helpers ====

local function isFunc(v)
  return type(v) == "function"
end

local function isTable(v)
  return type(v) == "table"
end

local function getDriverDb()
  return OS.db and OS.db.driver
end

local function createFs(parent, font)
  return parent:CreateFontString(nil, "OVERLAY", font or "GameFontHighlightSmall")
end

local function setShown(widget, shown)
  if not widget then return end
  if shown then
    if not widget:IsShown() then widget:Show() end
  else
    if widget:IsShown() then widget:Hide() end
  end
end

local function isMainShown()
  return UI.frame and UI.frame:IsShown()
end

local function anchor(widget, point, rel, x, y)
  widget:SetPoint(point, rel, point, x or 0, y or 0)
  return widget
end

local function anchorRel(widget, point, rel, relPoint, x, y)
  widget:SetPoint(point, rel, relPoint, x or 0, y or 0)
  return widget
end

local function repoint(widget, point, rel, x, y)
  widget:ClearAllPoints()
  widget:SetPoint(point, rel, point, x or 0, y or 0)
  return widget
end

local function setToggleVisual(btn, enabled)
  btn.text:SetText(enabled and "ON" or "OFF")
  ApplyButtonStyle(btn, enabled and "primary" or "subtle")
end

local function hasFocusSafe(editBox)
  if not editBox or not isFunc(editBox.HasFocus) then return false end
  local ok, focused = pcall(editBox.HasFocus, editBox)
  return not not (ok and not IsSecret(focused) and focused)
end

local function qrEligibleTooltip()
  local ddb = getDriverDb()
  return (ddb and ddb.autoInvite == false)
    and "Auto-invite must be enabled"
    or "Opt in to the Quick Ride pool (Free or 10s - 2g)."
end

local function syncQuickRideBtn(btn, onLabel, offLabel)
  if not btn then return end
  local ddb = getDriverDb()
  local canQr = OS.IsQuickRideEligible() and not (ddb and ddb.autoInvite == false)
  local active = canQr and ddb and ddb.acceptQuickRides == true
  local changed = (btn._osLastCanQr ~= canQr)
  btn._osLastCanQr = canQr
  -- SetEnabled must precede ApplyButtonStyle so Theme reads the updated state.
  btn:SetEnabled(canQr)
  btn.text:SetText(active and onLabel or offLabel)
  ApplyButtonStyle(btn, active and "gold" or "subtle", changed)
end

local function setStepBarState(bar, step, labels, accent, caption)
  if not bar or not bar.SetState then return end
  local cap = caption or ""
  if bar.currentStep == step
    and bar.accent == accent
    and bar._osLastStep == step
    and bar._osLastAccent == accent
    and bar._osLastCaption == cap
    and bar._osLastLabels == labels then
    return
  end
  bar._osLastStep = step
  bar._osLastAccent = accent
  bar._osLastCaption = cap
  bar._osLastLabels = labels
  bar:SetState(step, labels, accent, caption)
end

local function runRiderNextAction()
  local plan = Rider.NextButtonPlan()
  if not plan or not plan.enabled then return end
  if plan.kind == "summon" then
    Rider.AcceptPendingSummon()
  elseif plan.kind == "invite" then
    Rider.AcceptPendingInvite()
  elseif plan.kind == "trade" then
    Rider.OpenTradeWithDriver()
  elseif plan.kind == "mage_scroll" then
    if not IsTestMode() and isMainShown() then
      setShown(UI.frame)
      UI.SyncRiderHud()
    elseif Rider.OnMageScrollClicked then
      Rider.OnMageScrollClicked()
    end
  elseif plan.kind == "thanks" then
    Rider.ThankAndLeave()
  end
end

local function safeStopMoving(frame)
  if frame and frame.StopMovingOrSizing then
    pcall(frame.StopMovingOrSizing, frame)
  end
end

local function hookOnHide(frame, handler)
  if frame.HookScript then
    frame:HookScript("OnHide", handler)
  else
    frame:SetScript("OnHide", handler)
  end
end

local function clearFocusAll(boxes)
  for _, box in ipairs(boxes) do
    if box and isFunc(box.ClearFocus) then
      pcall(box.ClearFocus, box)
    end
  end
end

local function findQueueEntry(reqId)
  local queue = Driver and Driver.queue
  if not reqId or not isTable(queue) then return nil end
  for i = 1, #queue do
    if queue[i].id == reqId then return queue[i] end
  end
  return nil
end

local function setBtnTexts(btn, title, sub)
  if btn.text and btn._osLastTitle ~= title then
    btn._osLastTitle = title
    btn.text:SetText(title)
  end
  if btn.sub and btn._osLastSub ~= sub then
    btn._osLastSub = sub
    btn.sub:SetText(sub)
  end
end

-- Deduplicates Escape-key frame names while guarding against tainted/secret entries.
local function addSpecialFrame(frameName)
  local frames = UISpecialFrames
  if not IsSecret(frames) and isTable(frames) then
    for i = 1, #frames do
      local entry = frames[i]
      if not IsSecret(entry) and entry == frameName then return end
    end
    frames[#frames + 1] = frameName
  end
end

local function enableDisabledMotion(btn)
  if btn and btn.SetMotionScriptsWhileDisabled then
    btn:SetMotionScriptsWhileDisabled(true)
  end
end

local attachTooltip
do
  local function onTipEnter(widget)
    UITheme.SetButtonHover(widget, true)
    if not GameTooltip or not widget._osTipTitle then return end
    local title = isFunc(widget._osTipTitle) and widget._osTipTitle(widget) or widget._osTipTitle
    local body = isFunc(widget._osTipBody) and widget._osTipBody(widget) or widget._osTipBody
    if not title or title == "" then return end
    GameTooltip:SetOwner(widget, "ANCHOR_TOP")
    GameTooltip:AddLine(title, 0.753, 0.518, 0.988)
    if body and body ~= "" then
      GameTooltip:AddLine(body, 0.85, 0.88, 0.94, true)
    end
    GameTooltip:Show()
  end

  local function onTipLeave(widget)
    UITheme.SetButtonHover(widget, false)
    if GameTooltip then GameTooltip:Hide() end
  end

  local function onTipHide(widget)
    UITheme.SetButtonHover(widget, false)
    if GameTooltip and isFunc(GameTooltip.IsOwned) then
      local ok, owned = pcall(GameTooltip.IsOwned, GameTooltip, widget)
      if ok and not IsSecret(owned) and owned then GameTooltip:Hide() end
    end
  end

  attachTooltip = function(widget, title, body)
    if not widget then return end
    widget._osTipTitle = title
    widget._osTipBody = body
    widget:SetScript("OnEnter", onTipEnter)
    widget:SetScript("OnLeave", onTipLeave)
    widget:SetScript("OnHide", onTipHide)
  end
end

local formatAdapterBadges
do
  local ADAPTER_BADGE_INNER = {
    native = "|cff38bdf8OS|r",
    wuber = "|cffa855f7W|r",
    wyft = "|cff2dd4bfWY|r",
    sumunion = "|cff34d399U|r",
    chat = "|cff94a3b8Chat|r",
    whisper = "|cff94a3b8Whisp|r",
  }
  local badgeBuf = {}

  formatAdapterBadges = function(entry)
    local sources = entry.sources
    if not sources then
      return ADAPTER_TAGS[entry.adapterId]
        or (entry.adapterId and ("[" .. entry.adapterId .. "]") or "[?]")
    end
    local count = #sources
    if count == 1 then
      local src = sources[1]
      return ADAPTER_TAGS[src] or ("[" .. src .. "]")
    end
    if count == 0 then return "[?]" end
    for i = 1, count do
      local src = sources[i]
      badgeBuf[i] = ADAPTER_BADGE_INNER[src] or src
    end
    return "[" .. tconcat(badgeBuf, "+", 1, count) .. "]"
  end
end

-- ==== Primitive UI Builders (Exported via UI.Helpers) ====

local function makeLabel(parent, text, font, x, y, point)
  local fs = createFs(parent, font or "GameFontHighlightSmall")
  anchor(fs, point or "TOPLEFT", parent, x, y)
  fs:SetText(text or "")
  return fs
end

local function makeClip(parent, text, font, x, y, rightRef, rightPoint, rightOff, wrap)
  local fs = createFs(parent, font or "GameFontHighlightSmall")
  if y ~= nil then
    anchor(fs, "TOPLEFT", parent, x or 8, y)
    anchorRel(
      fs,
      "TOPRIGHT",
      rightRef or parent,
      rightRef and (rightPoint or "TOPLEFT") or "TOPRIGHT",
      rightOff or -8,
      rightRef and 0 or y
    )
  else
    anchor(fs, "LEFT", parent, x or 8, 0)
    anchorRel(
      fs,
      "RIGHT",
      rightRef or parent,
      rightRef and (rightPoint or "LEFT") or "RIGHT",
      rightOff or -8,
      0
    )
  end
  fs:SetWordWrap(wrap == true)
  fs:SetJustifyH("LEFT")
  fs:SetText(text or "")
  return fs
end

local function makeCard(parent, w, h, x, y, bg, border)
  local card = CreateFrame("Frame", nil, parent, "BackdropTemplate")
  card:SetSize(w, h)
  anchor(card, "TOPLEFT", parent, x, y)
  PaintBackdrop(card, bg or PALETTE.cardBg, border or PALETTE.stoneBorder)
  return card
end

local function makeBtn(parent, text, w, h, onClick, variant, tipTitle, tipBody)
  local btn = CreateFrame("Button", nil, parent, variant == "tab" and nil or "BackdropTemplate")
  btn:SetSize(w, h)
  local fs = createFs(btn, "GameFontHighlightSmall")
  fs:SetPoint("CENTER", 0, 0)
  fs:SetText(text)
  btn.text = fs
  if onClick then btn:SetScript("OnClick", onClick) end
  attachTooltip(btn, tipTitle or text, tipBody)
  if variant == "tab" then
    UITheme.ApplyTab(btn, false)
  else
    ApplyButtonStyle(btn, variant or "default")
  end
  return btn
end

local makeBox
do
  local function blurBox(box)
    box:ClearFocus()
  end

  makeBox = function(parent, w, h, onCommit, onEscapeReset)
    local box = CreateFrame("EditBox", nil, parent, "BackdropTemplate")
    box:SetSize(w, h)
    box:SetAutoFocus(false)
    if box.SetFontObject then box:SetFontObject("ChatFontNormal") end
    box:SetTextInsets(6, 6, 2, 2)
    PaintBackdrop(box, PALETTE.inputBg, PALETTE.stoneBorder)
    box:SetScript("OnEscapePressed", function(self)
      self._osEsc = true
      blurBox(self)
      self._osEsc = nil
      local resetFn = onEscapeReset or (onCommit and UI.RefreshSettings)
      if resetFn then resetFn() end
    end)
    if onCommit then
      local committed
      box:SetScript("OnEnterPressed", function(self)
        committed = false
        blurBox(self)
        if not committed then onCommit(self) end
      end)
      box:SetScript("OnEditFocusLost", function(self)
        if self._osEsc then
          self._osEsc = nil
          return
        end
        committed = true
        onCommit(self)
      end)
    else
      box:SetScript("OnEnterPressed", blurBox)
    end
    return box
  end
end

-- ==== Driver Summon Macro Builder ====

do
  local cachedSummonSpell
  local macroLines, macroVars = {}, {}

  local function getSummonSpellName()
    if cachedSummonSpell then return cachedSummonSpell end
    local getter = (isTable(C_Spell) and isFunc(C_Spell.GetSpellName)) and C_Spell.GetSpellName
      or (isFunc(GetSpellInfo) and GetSpellInfo or nil)
    if getter then
      local ok, name = pcall(getter, 698)
      if ok and not IsSecret(name) and type(name) == "string" and name ~= "" then
        cachedSummonSpell = Sanitize(name, 48)
        return cachedSummonSpell
      end
    end
    return "Ritual of Summoning"
  end

  local function safeBoolCall(fn)
    if not isFunc(fn) then return false end
    local ok, res = pcall(fn)
    return not not (ok and not IsSecret(res) and res)
  end

  function UI.BuildSummonMacro(rider)
    local n = 1
    macroLines[1] = "/stopmacro [combat]"
    if safeBoolCall(IsMounted) then
      n = n + 1
      macroLines[n] = "/dismount"
    end
    if rider then
      local unit = Driver and Driver.FindUnitToken
        and Driver.FindUnitToken(OS.Plain(rider.rawRider) or rider.rider) or nil
      if unit then
        n = n + 1
        macroLines[n] = "/target [@" .. unit .. "]"
      else
        local clean = Sanitize(rider.rider, 48):gsub("[%[%];]", "")
        if clean ~= "" then
          n = n + 1
          macroLines[n] = "/targetexact " .. clean
        end
      end
    end
    n = n + 1
    macroLines[n] = "/cast " .. getSummonSpellName()
    local macro = tconcat(macroLines, "\n", 1, n)

    if rider and getDriverDb() and getDriverDb().partyCallout then
      local ddb = OS.db.driver
      local rawTpl = ddb.partyText
      local tpl = (not IsSecret(rawTpl) and type(rawTpl) == "string") and Sanitize(rawTpl, 160) or ""
      if tpl ~= "" then
        macroVars.rider = rider.rider
        macroVars.driver = OS.PlayerName()
        macroVars.dest = Str(ddb.dest, "")
        macroVars.price = (rider.isQuickRide or rider.adapterId == "sumunion" or rider.adapterId == "wyft")
          and FormatMoney(rider.price, "Free")
          or (OS.OptNum(rider.price) or floor(Num(ddb.price, 0)))
        local callout = OS.FormatTemplate(tpl, macroVars)
        local prefix = safeBoolCall(IsInRaid) and "/ra " or "/p "
        -- Trim optional party callout first so core /target + /cast lines always fit <= 255 B.
        local avail = 255 - #macro - (#prefix + 1)
        if callout ~= "" and avail > 0 then
          local trimmed = TruncUtf8(callout, avail)
          if trimmed ~= "" then
            macro = macro .. "\n" .. prefix .. trimmed
          end
        end
      end
    end
    return #macro > 255 and TruncUtf8(macro, 255) or macro
  end
end

-- ==== Driver Mini HUD, Queue Drawer & Secure Cast Buttons ====

local function isSplitHud()
  return getDriverDb() and getDriverDb().hudLayout == "split"
end

local function formatWaitClock(sec)
  local clamped = max(0, floor(Num(sec, 0)))
  return string.format("Wait %02d:%02d", floor(clamped / 60), clamped % 60)
end

local function isGeneralAdChannel()
  return getDriverDb() and Str(getDriverDb().adChannel, ""):lower() == "general"
end

local updatePostAdButtons, updateReachabilityButtons
do
  local function setPostAdBtnText(hud, text)
    if hud and hud.postAdBtn and hud.postAdBtn._osLastTxt ~= text then
      hud.postAdBtn._osLastTxt = text
      hud.postAdBtn.text:SetText(text)
    end
  end

  updatePostAdButtons = function(targetHud)
    local mainHud = targetHud or UI.miniHud
    local mageHud = targetHud and nil or UI.mageMiniHud
    if not ((mainHud and mainHud.postAdBtn) or (mageHud and mageHud.postAdBtn)) then return end
    local chat = AdapterHost.Get("chat")
    local cd = (chat and isFunc(chat.AdCooldownRemaining) and chat.AdCooldownRemaining()) or 0
    local label = cd > 0 and formatWaitClock(cd) or (isGeneralAdChannel() and "Post Ad in General" or "Post Ad in Services")
    setPostAdBtnText(mainHud, label)
    setPostAdBtnText(mageHud, label)
  end

  local function applyReachBtn(hud, summary, fixText, label, style)
    if hud and hud.reachBtn then
      hud.lastReachSummary = summary
      hud.lastReachFix = fixText
      if hud.reachBtn._osLastTxt ~= label then
        hud.reachBtn._osLastTxt = label
        hud.reachBtn.text:SetText(label)
      end
      ApplyButtonStyle(hud.reachBtn, style)
    end
  end

  updateReachabilityButtons = function(targetHud)
    local mainHud = targetHud or UI.miniHud
    local mageHud = targetHud and nil or UI.mageMiniHud
    if not ((mainHud and mainHud.reachBtn) or (mageHud and mageHud.reachBtn))
      or not Driver or not Driver.ReachabilityStatus then
      return
    end
    local st = Driver.ReachabilityStatus()
    local summary = st.summary or "Checking"
    local fixText = st.fixText or "Open live reachability & network diagnostics."
    local label = (st.level == "ok") and "Visible" or ((st.level == "bad") and "Fix" or "Check")
    local style = (st.level == "ok") and "success" or ((st.level == "bad") and "danger" or "default")
    applyReachBtn(mainHud, summary, fixText, label, style)
    applyReachBtn(mageHud, summary, fixText, label, style)
  end
end

local function positionQueueDrawer(hud, height)
  local drawer = hud and hud.queueDrawer
  if not drawer then return end
  drawer:ClearAllPoints()
  local bottom = SafeNum(hud, "GetBottom")
  if bottom and bottom < (height + 12) then
    local scale = SafeNum(hud, "GetScale") or 1
    if scale <= 0 then scale = 1 end
    local left = SafeNum(hud, "GetLeft")
    local uiWidth = (SafeNum(UIParent, "GetWidth") or 1024) / scale
    if left and (left + 416) > (uiWidth - 428) and left >= 420 then
      anchorRel(drawer, "TOPRIGHT", hud, "TOPLEFT", -4, 0)
    else
      anchorRel(drawer, "TOPLEFT", hud, "TOPRIGHT", 4, 0)
    end
  else
    anchorRel(drawer, "TOP", hud, "BOTTOM", 0, -4)
  end
end

local refreshQueueDrawer, refreshMiniHud
do
  local function matchesLaneFilter(entry, lane)
    return entry and (not lane or ((lane == "mss") == (entry.isMageScroll == true)))
  end

  local qBuf = {}

  local function setQueueActionBtn(btn, label, style, tipBody, action, disabled)
    if btn._osLastLbl ~= label then
      btn._osLastLbl = label
      btn.text:SetText(label)
    end
    btn._qAction = action
    btn._osTipTitle = label
    btn._osTipBody = tipBody
    -- Update enabled state before styling so disabled buttons receive muted chrome.
    btn:SetEnabled(not disabled)
    ApplyButtonStyle(btn, style)
    setShown(btn, true)
  end

  refreshQueueDrawer = function(forceReposition, isMage)
    local hud = UI[isMage and "mageMiniHud" or "miniHud"]
    if not hud or not hud.queueDrawer then return end
    local drawer = hud.queueDrawer
    local split = isSplitHud()
    local queue = (Driver and Driver.queue) or EMPTY
    local lane = isMage and "mss" or (split and "sum" or nil)

    local list, count, completed
    if lane then
      count = 0
      for i = 1, #queue do
        local entry = queue[i]
        if matchesLaneFilter(entry, lane) then
          count = count + 1
          qBuf[count] = entry
        end
      end
      for i = count + 1, #qBuf do qBuf[i] = nil end
      list = qBuf
      completed = Driver and Driver[lane == "mss" and "lastCompletedMss" or "lastCompletedSum"] or nil
    else
      list = queue
      count = #queue
      completed = Driver and Driver.lastCompleted
    end

    local scrollKey = isMage and "mageQueueScrollOffset" or "queueScrollOffset"
    local selectedId = UI[isMage and "selectedMageReqId" or "selectedReqId"]
    local total = count + (completed and 1 or 0)
    if not hud:IsShown() or total == 0 then
      UI[scrollKey] = 0
      drawer._lastH = nil
      setShown(drawer)
      return
    end

    UI[scrollKey] = max(0, min(UI[scrollKey], max(0, total - 3)))
    local offset = UI[scrollKey]
    local visible = min(3, total)
    local showMore = (total > 3)
    local height = 30 + visible * 50
    if forceReposition or drawer._lastH ~= height then
      drawer._lastH = height
      drawer:SetSize(416, height)
      positionQueueDrawer(hud, height)
    end

    for idx = 1, 3 do
      local row = drawer.rows[idx]
      local pos = offset + idx
      local entry = (pos <= count and list[pos]) or (pos == count + 1 and completed or nil)
      if entry then
        local stage = Str(entry.stage, entry.status)
        local freeLabel = (entry.isQuickRide or entry.isMageScroll
          or entry.adapterId == "sumunion" or entry.adapterId == "wyft") and "Free" or nil
        local isSelected = (stage ~= "completed") and (entry.id == selectedId)
        PaintBackdrop(
          row,
          isSelected and PALETTE.cardSelected or PALETTE.cardBg,
          entry.isQuickRide and PALETTE.goldBorder or (isSelected and PALETTE.voidPurpleLight or CYAN_BORDER)
        )
        row.reqId = entry.id
        row.rawR = entry.rawRider or entry.rider
        row.dest = entry.dest
        row._c = (stage == "completed")
        row._thanked = (entry.thanked == true)

        local stageLabel, tipCopper, isTip = stage, 0, false
        if row._c then
          local now = OS.Now()
          local rem = max(0, math.ceil(30 - (now - (entry.completedAt or now))))
          stageLabel = "|cff34d399completed|r" .. (rem > 0 and (" · " .. rem .. "s") or "")
          local tipInfo = (Driver and isFunc(Driver.TipInfo)) and Driver.TipInfo(entry) or nil
          if isTable(tipInfo) then
            isTip = (tipInfo.isTip == true)
            tipCopper = max(0, floor(Num(tipInfo.tip, 0)))
          end
        end

        local kindTag = entry.isMageScroll and "|cff38bdf8[MageSS]|r"
          or (entry.isQuickRide and "|cfffbbf24[QUICK]|r" or "|cff38bdf8[NORM]|r")
        local riderName = TruncUtf8(Str(entry.rider, ""), (row._c and tipCopper > 0) and 12 or 16)
        local priceStr = FormatMoney(entry.price, freeLabel)
          .. ((row._c and tipCopper > 0) and (" |cfffbbf24(+" .. FormatMoney(tipCopper, "0c") .. " tip)|r") or "")
        local rowText = "#" .. pos .. " " .. kindTag .. (ADAPTER_TAGS[entry.adapterId] or "")
          .. " " .. riderName .. " · " .. priceStr .. " · " .. stageLabel
        if row._osLastRowTxt ~= rowText then
          row._osLastRowTxt = rowText
          row.text:SetText(rowText)
        end

        if stage == "completed" then
          if entry.thanked == true then
            setQueueActionBtn(row.btn1, "Thanked", "subtle", "Thank-you whisper already sent.", "thank", true)
          elseif isTip then
            setQueueActionBtn(
              row.btn1,
              "Thank Tip",
              "gold",
              "Send tip thank-you whisper (tipped " .. FormatMoney(tipCopper, "0c") .. ").",
              "thank"
            )
          else
            setQueueActionBtn(
              row.btn1,
              "Thank",
              "primary",
              "Send thank-you whisper to " .. TruncUtf8(Str(entry.rider, ""), 20) .. ".",
              "thank"
            )
          end
          setQueueActionBtn(row.btn2, "Dismiss", "subtle", "Dismiss completed entry.", "dismiss")
          setShown(row.btn3, false)
        elseif stage == "queued" or entry.status == "pending" then
          setQueueActionBtn(row.btn1, "Accept", "primary", "Accept request.", "accept")
          setQueueActionBtn(row.btn2, "Decline", "default", "Decline request.", "decline")
          setQueueActionBtn(row.btn3, "Block", "danger", "Block rider locally.", "block")
        elseif stage == "accepted" or stage == "invited" then
          setQueueActionBtn(row.btn1, "Invite", "primary", "Send party invite.", "invite")
          setQueueActionBtn(row.btn2, "Whisper", "default", "Open manual whisper.", "whisper")
          setQueueActionBtn(row.btn3, "Decline", "subtle", "Decline request.", "decline")
        elseif stage == "arrived" then
          if floor(Num(entry.price, 0)) > 0 then
            setQueueActionBtn(row.btn1, "Paid", "primary", "Mark payment received (manual/crew).", "paid")
            setQueueActionBtn(row.btn2, "Trade", "default", "Open trade window.", "trade")
          else
            setQueueActionBtn(
              row.btn1,
              "Done",
              "primary",
              freeLabel and "Mark free summon complete." or "Mark summon complete.",
              "done"
            )
            setQueueActionBtn(row.btn2, "Whisper", "default", "Open manual whisper.", "whisper")
          end
          setQueueActionBtn(row.btn3, "Kick", "danger", "Remove from group.", "kick")
        else
          setQueueActionBtn(row.btn1, "Done", "primary", "Mark summon complete.", "done")
          setQueueActionBtn(row.btn2, "Trade", "default", "Open trade window.", "trade")
          setQueueActionBtn(row.btn3, "Kick", "danger", "Remove from group.", "kick")
        end
        setShown(row, true)
      else
        row.reqId = nil
        row._c = false
        row._thanked = false
        setShown(row, false)
      end
    end

    if showMore then
      local moreTxt = "Showing " .. (offset + 1) .. "-" .. min(total, offset + visible) .. " of " .. total .. " (scroll wheel)"
      if drawer.moreLabel._osLastTxt ~= moreTxt then
        drawer.moreLabel._osLastTxt = moreTxt
        drawer.moreLabel:SetText(moreTxt)
      end
      drawer.moreLabel:Show()
    else
      setShown(drawer.moreLabel)
    end
    drawer:Show()
  end

  local function pickActiveEntry(lane, selectedId)
    local queue = Driver and Driver.queue
    if not isTable(queue) or #queue == 0 then return nil end
    local plan = (Driver.NextButtonPlan and Driver.NextButtonPlan(nil, selectedId, lane)) or nil
    local planned = plan and plan.reqId and findQueueEntry(plan.reqId)
    if matchesLaneFilter(planned, lane) then return planned end
    local selected = selectedId and findQueueEntry(selectedId)
    if matchesLaneFilter(selected, lane) then return selected end
    for i = 1, #queue do
      if matchesLaneFilter(queue[i], lane) then return queue[i] end
    end
    return nil
  end

  local function formatMageHudStatus(testTag, state, shift, mageOn)
    local prefix = testTag .. "|cff38bdf8[MSS]|r "
    local dest = Str(shift.dest, "")
    local price = FormatMoney(shift.magePrice, "Free")
    local resting = isFunc(OS.PlayerIsResting) and OS.PlayerIsResting()
    local canInvite = (not Driver or not isFunc(Driver.CanInvite) or Driver.CanInvite())
    if mageOn and not canInvite and (state == "open" or (state == "paused" and Driver.pauseReason == "not_leader")) then
      return prefix .. "|cfffbbf24PAUSED (Not leader) · " .. dest .. " · " .. price .. "|r"
    end
    if mageOn and state == "open" and resting then
      return prefix .. "|cff34d399AVAILABLE · " .. dest .. " · " .. price .. "|r"
    elseif mageOn and ((state == "open" and not resting) or (state == "paused" and Driver.pauseReason == "not_resting")) then
      return prefix .. "|cfff59e0bNOT RESTING · " .. dest .. " · " .. price .. "|r"
    elseif mageOn and state == "paused" then
      return prefix .. "|cfffbbf24PAUSED"
        .. (Driver.pauseReason and (" (" .. Driver.pauseReason .. ")") or "")
        .. " · " .. dest .. " · " .. price .. "|r"
    end
    return prefix .. "|cff94a3b8UNAVAILABLE · " .. dest .. " · " .. price .. "|r"
  end

  refreshMiniHud = function(isMage, skipStatus)
    local hud = UI[isMage and "mageMiniHud" or "miniHud"]
    if not hud then return end
    EnsureDB()
    local ddb = getDriverDb()
    local state = Driver and Driver.state or "closed"
    local shift = Driver and Driver.GetShift and Driver.GetShift() or EMPTY
    local testTag = IsTestMode() and "|cfffbbf24[TEST] |r" or ""
    local split = isSplitHud()
    local warlockOn = (ddb and ddb.warlockEnabled ~= false and OS.IsQuickRideEligible())
    local mageOn = (ddb and ddb.mageScrollEnabled == true)

    if isMage then
      hud.statusText:SetText(formatMageHudStatus(testTag, state, shift, mageOn))
      if hud.mageToggleBtn then
        hud.mageToggleBtn.text:SetText("MageSS: " .. (mageOn and "ON" or "OFF"))
        ApplyButtonStyle(hud.mageToggleBtn, mageOn and "blue" or "subtle")
      end
    else
      local wbOn = not not (ddb and ddb.whisperBack)
      local showMageRow = not not (not split and mageOn)
      if hud._lastMageRow ~= showMageRow and not InCombat() then
        hud._lastMageRow = showMageRow
        local extra = showMageRow and 18 or 0
        hud:SetSize(416, 214 + extra)
        if hud.statusCard then hud.statusCard:SetSize(396, 30 + extra) end
        if hud.statusText and hud.statusCard then
          hud.statusText:ClearAllPoints()
          hud.statusText:SetFontObject(showMageRow and "GameFontHighlightSmall" or "GameFontHighlight")
          if showMageRow then
            anchor(hud.statusText, "TOPLEFT", hud.statusCard, 8, -6)
            anchor(hud.statusText, "TOPRIGHT", hud.statusCard, -84, -6)
          else
            anchor(hud.statusText, "LEFT", hud.statusCard, 8, 0)
            anchor(hud.statusText, "RIGHT", hud.statusCard, -84, 0)
          end
        end
        if hud.stepBar then repoint(hud.stepBar, "TOPLEFT", hud, 10, -60 - extra) end
        if hud.wbBtn then repoint(hud.wbBtn, "TOPLEFT", hud, 10, -100 - extra) end
        if hud.pauseBtn then repoint(hud.pauseBtn, "TOPLEFT", hud, 10, -136 - extra) end
        if hud.stopBtn then repoint(hud.stopBtn, "TOPRIGHT", hud, -10, -136 - extra) end
        if hud.queueDrawer and hud.queueDrawer:IsShown() then
          positionQueueDrawer(hud, hud.queueDrawer._lastH or 80)
        end
      end

      local dest = Str(shift.dest, "")
      local priceStr = FormatMoney(shift.price, (ddb and ddb.acceptQuickRides) and "Free" or nil)
      local sumPrefix = testTag .. "|cffc084fc[SUM]|r "
      if state == "open" and warlockOn then
        hud.statusText:SetText(sumPrefix .. "|cff34d399AVAILABLE · " .. dest .. " · " .. priceStr .. "|r")
      elseif state == "paused" and warlockOn then
        hud.statusText:SetText(
          sumPrefix .. "|cfffbbf24PAUSED"
            .. (Driver.pauseReason and (" (" .. Driver.pauseReason .. ")") or "")
            .. " · " .. dest .. " · " .. priceStr .. "|r"
        )
      elseif state ~= "closed" and not warlockOn then
        hud.statusText:SetText(sumPrefix .. "|cff94a3b8UNAVAILABLE · " .. dest .. "|r")
      else
        hud.statusText:SetText(sumPrefix .. "|cff94a3b8UNAVAILABLE|r")
      end

      if hud.mageStatusText then
        if showMageRow and hud._lastMageRow then
          hud.mageStatusText:SetText(formatMageHudStatus("", state, shift, true))
          setShown(hud.mageStatusText, true)
        else
          setShown(hud.mageStatusText, false)
        end
      end

      hud.wbBtn.text:SetText("Whisper Services: " .. (wbOn and "ON" or "OFF"))
      ApplyButtonStyle(hud.wbBtn, wbOn and "primary" or "subtle")
      syncQuickRideBtn(hud.qrBtn, "QR: ON", "QR: OFF")
    end

    if not skipStatus then
      updateReachabilityButtons(hud)
      updatePostAdButtons(hud)
    end
    hud.pauseBtn.text:SetText(state == "paused" and "Resume" or "Pause")
    local seatsLabel = tostring(shift.seats or 0) .. " Seats"
    if isMage or not warlockOn then
      local resting = isFunc(OS.PlayerIsResting) and OS.PlayerIsResting()
      hud.shardsText:SetText((resting and "|cff34d399Resting|r" or "|cfff59e0bNot resting|r") .. " · " .. seatsLabel)
    else
      hud.shardsText:SetText(
        "|cffc084fc" .. OS.ShardCount() .. " Shards|r · " .. seatsLabel
          .. ((mageOn and not split) and " · |cff38bdf8MageSS|r" or "")
      )
    end

    if hud.stepBar and OS.StepBar and isFunc(OS.StepBar.DriverStep) then
      local active = pickActiveEntry(
        isMage and "mss" or (split and "sum" or nil),
        UI[isMage and "selectedMageReqId" or "selectedReqId"]
      )
      local step, caption = OS.StepBar.DriverStep(active, Driver and Driver.tradeState)
      local labels = (isMage or (active and active.isMageScroll))
        and (OS.StepBar.MAGE_DRIVER_LABELS or OS.StepBar.DRIVER_LABELS)
        or OS.StepBar.DRIVER_LABELS
      setStepBarState(hud.stepBar, step, labels, (step >= 5) and "green" or "purple", caption)
    end
    refreshQueueDrawer(false, isMage)
  end
end

local ensureCastBtn
-- Keep buildQueueDrawer and ensureMiniHud as strict siblings inside this do...end
-- so neither captures the other's locals (nesting spikes Lua 5.1 upvalues past 60).
do
  local function postAdClick()
    local chat = AdapterHost.Get("chat")
    local postFn = chat and chat.PostAd
    if not postFn then return end
    local chanName = isGeneralAdChannel() and "General" or "Services"
    local ok, reason, rem = postFn()
    if ok and reason ~= "test_mode" then
      Print("Posted ad to /" .. chanName .. ".")
    elseif reason == "cooldown" and rem then
      Print(chanName .. " cooldown: " .. formatWaitClock(rem))
    elseif reason == "general_only" then
      Print("Post Ad (General) requires an active /General channel.")
    elseif reason == "services_only" then
      Print(
        OS.IsChannelDisabled("Services")
          and "Post Ad only works in capital cities where the /Services channel is active."
          or "Post Ad only works in capital cities with the /Services channel (/join Services in a city)."
      )
    elseif reason == "combat" or reason == "restricted" then
      Print("Finish combat before posting an ad.")
    elseif reason ~= "test_mode" then
      Print("Could not post to /" .. chanName .. " right now.")
    end
    updatePostAdButtons()
  end

  local function postAdTipTitle()
    return isGeneralAdChannel() and "Post Ad in General" or "Post Ad in Services"
  end

  local function postAdTipBody()
    return isGeneralAdChannel()
      and "Post your ad to /General (10m anti-spam cooldown). Switch to Services in Settings -> Custom Messages -> Post Ad."
      or "Post your ad to /Services (cooldown enforced). Switch to General in Settings -> Custom Messages -> Post Ad."
  end

  local function stopMiniDrag(reposition, isMage)
    local hud = UI[isMage and "mageMiniHud" or "miniHud"]
    if not hud then return end
    local wasDragging = hud._dragging
    hud._dragging = false
    if InCombat() then
      if wasDragging then hud._stopDragOnRegen = true end
      return
    end
    hud._stopDragOnRegen = false
    if wasDragging or reposition then safeStopMoving(hud) end
    if reposition then refreshQueueDrawer(true, isMage) end
  end

  local function buildQueueDrawer(parentHud, globalName, isMage)
    local function onQueueActionClick(btn)
      local action, row, drv = btn._qAction, btn._qRow, OS.Driver
      if not (action and row) then return end
      local lane = row._isMss and "mss" or (isSplitHud() and "sum" or nil)
      if action == "dismiss" then
        if drv and drv.DismissCompleted then drv.DismissCompleted(lane, row.reqId) end
        return
      end
      local reqId = row.reqId
      if not reqId then return end
      if action == "thank" then
        if row._thanked then return end
        if drv and drv.ThankCompleted then
          local ok, err = drv.ThankCompleted(reqId, lane)
          if not ok then
            if err == "combat" or err == "restricted" then
              Print("Finish combat before sending thank-you whisper.")
            elseif err ~= "already_thanked" then
              Print("Could not send thank-you whisper: " .. Str(err, "error"))
            end
          end
        end
      elseif action == "accept" then
        drv.AcceptById(reqId)
      elseif action == "decline" then
        drv.Decline(reqId, "busy")
      elseif action == "invite" then
        drv.OnInviteClicked(reqId)
      elseif action == "paid" then
        drv.MarkPaid(reqId)
      elseif action == "trade" then
        drv.OpenTradeWith(reqId)
      elseif action == "done" then
        drv.MarkDone(reqId)
      elseif action == "kick" then
        drv.KickRider(reqId)
      elseif action == "whisper" then
        local chat = AdapterHost.Get("chat")
        if chat and chat.OpenWhisper then chat.OpenWhisper(row.rawR, row.dest) end
      elseif action == "block" then
        local entry = findQueueEntry(reqId)
        local rawName = row.rawR
        local isCrew = false
        local key = OS.Key(rawName)
        local crew = getDriverDb() and getDriverDb().crew
        if isTable(crew) then
          for i = 1, #crew do
            if OS.Key(crew[i]) == key then
              isCrew = true
              break
            end
          end
        end
        if entry and key ~= "" and key ~= OS.Key(OS.PlayerName()) and not isCrew then
          drv.Decline(reqId, "blocked")
        end
        Block.Add(rawName, "rider", "", "queue_row")
      end
    end

    local drawer = CreateFrame("Frame", globalName, parentHud, "BackdropTemplate")
    drawer:SetSize(416, 80)
    anchorRel(drawer, "TOP", parentHud, "BOTTOM", 0, -4)
    drawer:SetFrameStrata("DIALOG")
    drawer:SetClampedToScreen(true)
    if drawer.EnableMouseWheel then
      drawer:EnableMouseWheel(true)
      drawer:SetScript("OnMouseWheel", function(_, delta)
        local scrollKey = isMage and "mageQueueScrollOffset" or "queueScrollOffset"
        UI[scrollKey] = max(0, UI[scrollKey] - (delta or 0))
        refreshQueueDrawer(false, isMage)
      end)
    end
    UITheme.ApplyPanelFrame(drawer, PALETTE.stoneBorder)
    drawer.rows = {}

    for idx = 1, 3 do
      local row = CreateFrame("Button", nil, drawer, "BackdropTemplate")
      row:SetSize(400, 46)
      anchor(row, "TOPLEFT", drawer, 8, -6 - (idx - 1) * 50)
      UITheme.ApplyCard(row, false)
      row._isMss = isMage
      row:SetScript("OnClick", function(self)
        if self.reqId and not self._c then
          if isMage then
            UI.selectedMageReqId = self.reqId
          else
            if Driver then
              Driver.pendingSummonReqId = nil
              Driver.pendingSummonAt = 0
            end
            UI.selectedReqId = self.reqId
          end
          if UI[isMage and "mageCastBtn" or "castBtn"] then
            UI.SyncCastButton()
          else
            refreshQueueDrawer(false, isMage)
          end
        end
      end)
      row.text = makeClip(row, "", "GameFontHighlightSmall", 6, -4, nil, nil, -6)
      row.btn1 = anchor(makeBtn(row, "Accept", 126, 20, onQueueActionClick, "primary", "Action", "Contextual queue action."), "BOTTOMLEFT", row, 6, 4)
      row.btn1._qRow = row
      enableDisabledMotion(row.btn1)
      row.btn2 = anchorRel(makeBtn(row, "Decline", 126, 20, onQueueActionClick, "default", "Action", "Contextual queue action."), "LEFT", row.btn1, "RIGHT", 5, 0)
      row.btn2._qRow = row
      row.btn3 = anchorRel(makeBtn(row, "Block", 126, 20, onQueueActionClick, "subtle", "Action", "Contextual queue action."), "LEFT", row.btn2, "RIGHT", 5, 0)
      row.btn3._qRow = row
      row:Hide()
      drawer.rows[idx] = row
    end

    drawer.clearBtn = anchor(
      makeBtn(drawer, "Clear", 66, 18, function()
        if Driver and Driver.ClearLog then
          local cleared = Driver.ClearLog(isMage and "mss" or (isSplitHud() and "sum" or nil))
          if cleared > 0 then
            Print("Cleared " .. cleared .. " finished/stale driver log " .. (cleared == 1 and "entry." or "entries."))
          end
        end
      end, "subtle", "Clear Log", "Clear completed and stale ungrouped rows (keeps active party riders)."),
      "BOTTOMRIGHT", drawer, -8, 4
    )
    drawer.moreLabel = createFs(drawer, "GameFontDisableSmall")
    anchor(drawer.moreLabel, "BOTTOMLEFT", drawer, 8, 7)
    anchorRel(drawer.moreLabel, "RIGHT", drawer.clearBtn, "LEFT", -6, 0)
    drawer.moreLabel:SetWordWrap(false)
    drawer.moreLabel:SetJustifyH("LEFT")
    drawer.moreLabel:Hide()
    drawer:Hide()
    parentHud.queueDrawer = drawer
    return drawer
  end

  local function ensureMiniHud(isMage)
    local hudKey = isMage and "mageMiniHud" or "miniHud"
    if UI[hudKey] or not isFunc(CreateFrame) then return UI[hudKey] end
    local mainHud = isMage and (UI.miniHud or ensureMiniHud(false)) or nil
    local hud = CreateFrame("Frame", isMage and "OpenSummonMageMiniHud" or "OpenSummonMiniHud", UIParent, "BackdropTemplate")
    hud:SetSize(416, 214)
    if isMage and mainHud then
      anchorRel(hud, "TOPLEFT", mainHud, "TOPRIGHT", 12, 0)
    else
      anchor(hud, "CENTER", UIParent, 260, -40)
    end
    hud:SetFrameStrata("DIALOG")
    hud:SetMovable(true)
    hud:EnableMouse(true)
    hud:SetClampedToScreen(true)
    -- Leave 72px top clearance so the floating secure Cast Button stays onscreen.
    hud:SetClampRectInsets(0, 0, 72, 0)
    hookOnHide(hud, function() stopMiniDrag(false, isMage) end)
    UITheme.ApplyPanelFrame(hud, PALETTE.stoneBorder)

    local statusCard = makeCard(hud, 396, 30, 10, -10, PALETTE.inputBg, PALETTE.stoneBorder)
    hud.statusCard = statusCard
    hud.reachBtn = anchor(
      makeBtn(
        statusCard, "Check", 74, 22,
        function() UI.ToggleReachModal() end,
        "default",
        function() return "Reachability: " .. (hud.lastReachSummary or "Checking") end,
        function() return hud.lastReachFix or "Open live reachability & network diagnostics." end
      ),
      "RIGHT", statusCard, -4, 0
    )
    hud.statusText = makeClip(statusCard, "", "GameFontHighlight", 8, nil, statusCard, "RIGHT", -84)
    if not isMage then
      hud._lastMageRow = false
      hud.mageStatusText = makeClip(statusCard, "", "GameFontHighlightSmall", 8, -26, nil, nil, -84)
      hud.mageStatusText:Hide()
    end

    hud.stepBar = (OS.StepBar and isFunc(OS.StepBar.Create)) and OS.StepBar.Create(hud, 396, 5, true) or nil
    if hud.stepBar then anchor(hud.stepBar, "TOPLEFT", hud, 10, -60) end

    if isMage then
      hud.mageToggleBtn = anchor(
        makeBtn(hud, "MageSS: OFF", 195, 28, function()
          EnsureDB()
          Driver.SetMageScrollEnabled(not (getDriverDb().mageScrollEnabled == true))
        end, "subtle", "MageSS (Mage Scroll Service)", "Enable or disable MageSS (Mage Scroll Service) on this shift."),
        "TOPLEFT", hud, 10, -100
      )
      hud.postAdBtn = anchorRel(
        makeBtn(hud, "Post Ad in Services", 195, 28, postAdClick, "default", postAdTipTitle, postAdTipBody),
        "LEFT", hud.mageToggleBtn, "RIGHT", 6, 0
      )
    else
      hud.wbBtn = anchor(
        makeBtn(hud, "Whisper Services: OFF", 158, 28, function()
          EnsureDB()
          getDriverDb().whisperBack = not getDriverDb().whisperBack
          refreshMiniHud()
          if isMainShown() then
            if UI.activeTab == "drive" then
              UI.RefreshDrive()
            elseif UI.activeTab == "settings" then
              UI.RefreshSettings()
            end
          end
        end, "subtle", "Whisper Services", "Watches /Services chat only. When a player posts 'WTB summon' for your destination, auto-whispers your price & keyword (1x/player/hr, >=8s gap). When they whisper your keyword back, OpenSummons queues/auto-invites them."),
        "TOPLEFT", hud, 10, -100
      )
      hud.qrBtn = anchorRel(
        makeBtn(hud, "QR: OFF", 74, 28, function()
          EnsureDB()
          Driver.SetAcceptQuickRides(not (getDriverDb().acceptQuickRides == true))
        end, "subtle", "Quick Rides", qrEligibleTooltip),
        "LEFT", hud.wbBtn, "RIGHT", 6, 0
      )
      enableDisabledMotion(hud.qrBtn)
      hud.postAdBtn = anchorRel(
        makeBtn(hud, "Post Ad in Services", 152, 28, postAdClick, "default", postAdTipTitle, postAdTipBody),
        "LEFT", hud.qrBtn, "RIGHT", 6, 0
      )
    end

    hud.pauseBtn = anchor(
      makeBtn(hud, "Pause", 84, 28, function()
        if Driver.state == "paused" then Driver.Resume() else Driver.Pause("manual") end
      end, "default", "Pause / Resume", "Pause or resume taking new riders."),
      "TOPLEFT", hud, 10, -136
    )
    hud.stopBtn = anchor(
      makeBtn(hud, "Stop Service", 108, 28, function() Driver.Close() end, "danger", "Stop Service", "Close shift, decline queued riders, and hide Mini HUD."),
      "TOPRIGHT", hud, -10, -136
    )

    local shardsText = createFs(hud, "GameFontHighlight")
    anchorRel(shardsText, "LEFT", hud.pauseBtn, "RIGHT", 4, 0)
    anchorRel(shardsText, "RIGHT", hud.stopBtn, "LEFT", -4, 0)
    shardsText:SetWordWrap(false)
    shardsText:SetJustifyH("CENTER")
    hud.shardsText = shardsText

    hud.grip = anchor(
      makeBtn(hud, "::", 34, 28, nil, "subtle", isMage and "Drag MageSS HUD" or "Drag Mini HUD", "Drag to reposition (disabled in combat)."),
      "BOTTOMLEFT", hud, 10, 10
    )
    hud.grip:RegisterForDrag("LeftButton")
    hud.grip:SetScript("OnDragStart", function()
      if not InCombat() then
        hud._dragging = true
        hud._stopDragOnRegen = false
        hud:StartMoving()
      end
    end)
    hud.grip:SetScript("OnDragStop", function() stopMiniDrag(true, isMage) end)

    hud.setupBtn = anchorRel(
      makeBtn(hud, "Setup", 175, 28, function()
        UI.driveMode = "overview"
        UI.ShowTab("drive")
      end, "default", "Drive Setup", "Edit Destination, Price, Note, and Clicker Crew."),
      "LEFT", hud.grip, "RIGHT", 6, 0
    )
    hud.compBtn = anchorRel(
      makeBtn(hud, "Check competition", 175, 28, function() UI.ToggleCompetitionModal() end, "default", "Check competition", "See other active summon drivers and compare prices."),
      "LEFT", hud.setupBtn, "RIGHT", 6, 0
    )

    buildQueueDrawer(hud, isMage and "OpenSummonMageQueueDrawer" or "OpenSummonQueueDrawer", isMage)
    hud:Hide()
    UI[hudKey] = hud
    UI.ApplyAllScales()
    return hud
  end

  ensureCastBtn = function(isMage)
    local btnKey = isMage and "mageCastBtn" or "castBtn"
    if UI[btnKey] or not isFunc(CreateFrame) then return UI[btnKey] end
    if isMage and (InCombat() or IsRestricted()) then
      UI.castButtonDirty = true
      return nil
    end
    local hud = ensureMiniHud(isMage)
    if not hud or InCombat() or IsRestricted() then
      UI.castButtonDirty = true
      return nil
    end

    local cb = CreateFrame(
      "Button",
      isMage and "OpenSummonMageCastButton" or "OpenSummonCastButton",
      UIParent,
      "SecureActionButtonTemplate"
    )
    cb:SetSize(416, 66)
    anchorRel(cb, "BOTTOM", hud, "TOP", 0, 6)
    cb:SetFrameStrata("DIALOG")
    if hud.GetFrameLevel and cb.SetFrameLevel then
      cb:SetFrameLevel((SafeNum(hud, "GetFrameLevel") or 1) + 4)
    end
    cb:RegisterForClicks("LeftButtonUp")
    if cb.SetAttribute then
      cb:SetAttribute("type", "macro")
      cb:SetAttribute("useOnKeyDown", false)
      cb:SetAttribute("macrotext", "")
      cb._osLastMacro = ""
    end
    cb.text = makeLabel(cb, isMage and "MageSS" or "Summon Portal", "GameFontNormalLarge", 0, 0, "CENTER")
    attachTooltip(
      cb,
      function()
        local plan = UI[isMage and "lastMagePlan" or "lastDrivePlan"]
        return (plan and plan.title) or (isMage and "MageSS" or "Summon Portal")
      end,
      function()
        local plan = UI[isMage and "lastMagePlan" or "lastDrivePlan"]
        return (plan and plan.sub) or (
          isMage
            and "Shown while hosting MageSS in Split HUD (bindable in Key Bindings)."
            or "Shown while driving (bindable in Key Bindings)."
        )
      end
    )
    UITheme.ApplySummonButton(cb)
    if isMage then UITheme.SetSummonButtonAccent(cb, "blue") end

    local combatOverlay = CreateFrame("Frame", nil, cb)
    combatOverlay:SetAllPoints(cb)
    local combatText = anchor(createFs(combatOverlay, "GameFontNormalSmall"), "BOTTOM", combatOverlay, 0, 4)
    combatText:SetText("|cfff59e0bPaused during combat|r")
    setShown(combatOverlay)
    cb.combatLabel = combatOverlay
    cb.combatText = combatText
    cb.boundReqId = nil
    cb.actionMode = "idle"

    -- Snapshot bound request on PreClick so PostClick matches the exact click target.
    cb:SetScript("PreClick", function(self, _, down)
      self._hasClick = false
      self._clickReqId = nil
      self._clickMode = nil
      if down == true or InCombat() or IsRestricted() then return end
      self._hasClick = true
      self._clickReqId = self.boundReqId
      self._clickMode = self.actionMode
      if not isMage and self.actionMode == "summon" and self.boundReqId and Driver and findQueueEntry(self.boundReqId) then
        Driver.pendingSummonReqId = self.boundReqId
        Driver.pendingSummonAt = OS.Now()
      end
    end)
    cb:SetScript("PostClick", function(self, _, down)
      local reqId, mode = self.boundReqId, self.actionMode
      if self._hasClick then
        reqId, mode = self._clickReqId, self._clickMode
        self._hasClick = false
        self._clickReqId = nil
        self._clickMode = nil
      end
      if down == true or InCombat() or IsRestricted() or not Driver or IsSecret(reqId) or not reqId
        or (mode ~= "thanks" and not findQueueEntry(reqId)) then
        return
      end
      if mode == "thanks" then
        if isFunc(Driver.OnThanksClicked) then Driver.OnThanksClicked(reqId) end
      elseif mode == "invite" then
        Driver.OnInviteClicked(reqId)
      elseif not isMage and mode == "summon" then
        Driver.OnSummonClicked(reqId)
      elseif mode == "trade" then
        Driver.OpenTradeWith(reqId)
      end
    end)

    setShown(cb)
    UI[btnKey] = cb
    UI.ApplyAllScales()
    return cb
  end
end

do
  local IDLE_CAST_PLAN = {
    mode = "idle",
    title = "Unavailable",
    sub = "Start Summon Service in Drive",
    macro = "",
    reqId = nil,
  }

  local function syncOneCast(cb, hud, wantShow, isMage, skipMini, inCombat, restricted, forceMacro)
    local blocked = inCombat or restricted
    local showHud = wantShow or (inCombat and cb ~= nil and cb:IsShown())
    if isMage and inCombat and not (cb and cb:IsShown()) then showHud = false end

    local refreshedHud = false
    if hud then
      setShown(hud, showHud)
      if showHud and not skipMini then
        refreshMiniHud(isMage, true)
        refreshedHud = true
      elseif not showHud and hud.queueDrawer then
        setShown(hud.queueDrawer)
      end
    end

    if not cb then
      if blocked and wantShow then UI.castButtonDirty = true end
      return refreshedHud
    end

    if cb.combatText then
      local cbtText = inCombat and "|cfff59e0bPaused during combat|r" or "|cfff59e0bPaused (restricted)|r"
      if cb._osLastCbtTxt ~= cbtText then
        cb._osLastCbtTxt = cbtText
        cb.combatText:SetText(cbtText)
      end
    end
    setShown(cb.combatLabel, blocked and showHud)
    SetButtonDim(cb, blocked and showHud)

    if inCombat then
      SetButtonAttention(cb, false)
      UI.castButtonDirty = true
      return refreshedHud
    end

    if not wantShow or restricted then
      if not wantShow then
        if isMage then UI.lastMagePlan = nil else UI.lastDrivePlan = nil end
      else
        UI.castButtonDirty = true
      end
      cb.boundReqId = nil
      cb.actionMode = "idle"
      if cb.SetAttribute and cb._osLastMacro ~= "" then
        cb._osLastMacro = ""
        cb:SetAttribute("macrotext", "")
      end
      if restricted and wantShow then setBtnTexts(cb, "Paused (restricted)", "") end
      SetButtonAttention(cb, false)
      setShown(cb, wantShow and restricted)
      return refreshedHud
    end

    local lane = isMage and "mss" or (isSplitHud() and "sum" or nil)
    local selectedId = UI[isMage and "selectedMageReqId" or "selectedReqId"]
    local plan = (Driver and Driver.NextButtonPlan)
      and Driver.NextButtonPlan((not isMage) and UI.BuildSummonMacro or nil, selectedId, lane)
      or IDLE_CAST_PLAN
    if isMage then UI.lastMagePlan = plan else UI.lastDrivePlan = plan end
    cb.boundReqId = plan.reqId
    cb.actionMode = plan.mode
    if cb.SetAttribute then
      local macro = IsTestMode() and "" or (plan.macro or "")
      if forceMacro or cb._osLastMacro ~= macro then
        cb._osLastMacro = macro
        cb:SetAttribute("macrotext", macro)
      end
    end
    setBtnTexts(cb, plan.title or "", plan.sub or "")
    -- Tip-thanks gold takes precedence over MageSS blue and Quick Ride invite gold.
    UITheme.SetSummonButtonAccent(
      cb,
      (plan.mode == "thanks" and plan.isTip == true) and "gold"
        or ((isMage or plan.isMageScroll == true) and "blue"
        or ((plan.mode == "invite" and plan.isQuickRide == true) and "gold" or "purple"))
    )
    SetButtonAttention(
      cb,
      not blocked and (plan.mode == "invite" or plan.mode == "summon" or plan.mode == "trade" or plan.mode == "thanks")
    )
    setShown(cb, true)
    return refreshedHud
  end

  function UI.SyncCastButton(skipMini)
    local inCombat, restricted, split = InCombat(), IsRestricted(), isSplitHud()
    if not UI.castBtn and not inCombat and isFunc(ensureCastBtn) then ensureCastBtn(false) end
    if split and not UI.mageCastBtn and not inCombat and isFunc(ensureCastBtn) then ensureCastBtn(true) end
    if not inCombat and UI.castScaleDirty then UI.ApplyAllScales() end

    local isOpen = not not (Driver and Driver.state ~= "closed")
    if not isOpen then
      UI.selectedReqId = nil
      UI.selectedMageReqId = nil
    end

    local showMain, showMage = isOpen, false
    if isOpen and split then
      local ddb = getDriverDb()
      local wlOn = not not (ddb and ddb.warlockEnabled ~= false and OS.IsQuickRideEligible())
      local msOn = not not (ddb and ddb.mageScrollEnabled == true)
      local hasSum, hasMss = false, false
      local queue = Driver and Driver.queue
      if isTable(queue) then
        for i = 1, #queue do
          if queue[i].isMageScroll then hasMss = true else hasSum = true end
        end
      end
      if Driver then
        local now = OS.Now()
        local r = Driver.lastCompletedSum
        if not hasSum and isTable(r) then
          local t, u = r.thanked, r.thanksUntil
          if not IsSecret(t) and t ~= true and not IsSecret(u) and type(u) == "number" and now < u then hasSum = true end
        end
        r = Driver.lastCompletedMss
        if not hasMss and isTable(r) then
          local t, u = r.thanked, r.thanksUntil
          if not IsSecret(t) and t ~= true and not IsSecret(u) and type(u) == "number" and now < u then hasMss = true end
        end
      end
      showMain = (wlOn or hasSum or (not wlOn and not msOn))
      showMage = (msOn or hasMss)
    end

    local forceMacro = UI.castButtonDirty
    if not inCombat and not restricted then UI.castButtonDirty = false end
    local mainRefreshed = syncOneCast(UI.castBtn, UI.miniHud, showMain, false, skipMini, inCombat, restricted, forceMacro)
    local mageRefreshed = false
    if UI.mageCastBtn or UI.mageMiniHud or showMage then
      mageRefreshed = syncOneCast(UI.mageCastBtn, UI.mageMiniHud, showMage, true, skipMini, inCombat, restricted, forceMacro)
    end
    if mainRefreshed or mageRefreshed then
      updateReachabilityButtons()
      updatePostAdButtons()
    end
  end
end

-- ==== Rider Floating HUD ====

do
  local WAIT_RIDER_PLAN = {
    kind = "wait",
    title = "Requested",
    sub = "",
    enabled = false,
  }

  local function ensureRiderHud()
    if UI.riderHud or not isFunc(CreateFrame) then return UI.riderHud end
    if InCombat() or IsRestricted() then
      UI.riderBtnDirty = true
      return nil
    end

    local hud = CreateFrame("Frame", "OpenSummonRiderHud", UIParent, "BackdropTemplate")
    hud:SetSize(420, 168)
    anchor(hud, "CENTER", UIParent, 0, -140)
    hud:SetFrameStrata("DIALOG")
    hud:SetMovable(true)
    hud:EnableMouse(true)
    hud:SetClampedToScreen(true)
    hud:RegisterForDrag("LeftButton")
    hud:SetScript("OnDragStart", function()
      if not InCombat() then
        hud._dragging = true
        hud._stopDragOnRegen = nil
        hud:StartMoving()
      end
    end)
    hud:SetScript("OnDragStop", function()
      hud._dragging = nil
      if InCombat() then
        hud._stopDragOnRegen = true
      else
        safeStopMoving(hud)
      end
    end)
    hookOnHide(hud, function(self)
      if not InCombat() then
        self._dragging = nil
        safeStopMoving(self)
      elseif self._dragging then
        self._stopDragOnRegen = true
      end
    end)
    UITheme.ApplyPanelFrame(hud, PALETTE.stoneBorder)

    local actBtn = CreateFrame("Button", "OpenSummonRiderHudBtn", hud, "SecureActionButtonTemplate")
    actBtn:SetSize(400, 62)
    anchor(actBtn, "TOPLEFT", hud, 10, -10)
    actBtn:RegisterForClicks("LeftButtonUp", "LeftButtonDown")
    if actBtn.SetAttribute then
      actBtn:SetAttribute("type", "macro")
      actBtn:SetAttribute("useOnKeyDown", false)
      actBtn:SetAttribute("macrotext", "")
      actBtn._osLastMacro = ""
    end
    actBtn.text = makeLabel(actBtn, "Waiting...", "GameFontNormalLarge", 0, 0, "CENTER")
    attachTooltip(
      actBtn,
      function() return (UI.lastRiderHudPlan and UI.lastRiderHudPlan.title) or "Summon Status" end,
      function() return (UI.lastRiderHudPlan and UI.lastRiderHudPlan.sub) or "Follow the step shown on the button." end
    )
    UITheme.ApplySummonButton(actBtn)
    actBtn:SetScript("PostClick", function(_, _, down)
      if down == true or InCombat() or IsRestricted() then return end
      if Rider.active then runRiderNextAction() end
    end)

    hud.actionBtn = actBtn
    hud.cancelBtn = anchor(
      makeBtn(hud, "X", 20, 20, function() if Rider.Cancel then Rider.Cancel() end end, "danger", "Cancel Ride", "Cancel active summon request."),
      "TOPRIGHT", hud, -10, -77
    )
    setShown(hud.cancelBtn)
    hud.dismissBtn = anchor(
      makeBtn(hud, "X", 20, 20, function() if Rider.EndRide then Rider.EndRide() end end, "subtle", "Finish / Dismiss", "Dismiss arrived or completed ride."),
      "TOPRIGHT", hud, -10, -77
    )
    setShown(hud.dismissBtn)
    hud.infoText = makeClip(hud, "", "GameFontHighlight", 12, -79, hud.cancelBtn, "TOPLEFT", -8)
    hud.stepBar = (OS.StepBar and isFunc(OS.StepBar.Create)) and OS.StepBar.Create(hud, 400, 5, false) or nil
    if hud.stepBar then anchor(hud.stepBar, "TOPLEFT", hud, 10, -104) end
    setShown(hud)
    UI.riderHud = hud
    UI.ApplyAllScales()
    return hud
  end

  function UI.SyncRiderHud()
    if InCombat() or IsRestricted() then
      UI.riderBtnDirty = true
      if UI.riderHud and UI.riderHud.actionBtn then
        SetButtonDim(UI.riderHud.actionBtn, true)
        SetButtonAttention(UI.riderHud.actionBtn, false)
      end
      return
    end

    local forceMacro = UI.riderBtnDirty
    UI.riderBtnDirty = false
    if not UI.riderHud and isFunc(CreateFrame) then ensureRiderHud() end
    local hud = UI.riderHud
    if not hud then return end

    local active = Rider.active
    if not active or isMainShown() then
      if hud.actionBtn and hud.actionBtn.SetAttribute and (forceMacro or hud.actionBtn._osLastMacro ~= "") then
        hud.actionBtn._osLastMacro = ""
        hud.actionBtn:SetAttribute("macrotext", "")
      end
      SetButtonAttention(hud.actionBtn, false)
      setShown(hud, false)
      return
    end

    local plan = (Rider.NextButtonPlan and Rider.NextButtonPlan()) or WAIT_RIDER_PLAN
    UI.lastRiderHudPlan = plan
    if hud.actionBtn then
      local macro = (plan.enabled and not IsTestMode()) and (plan.macro or "") or ""
      if hud.actionBtn.SetAttribute and (forceMacro or hud.actionBtn._osLastMacro ~= macro) then
        hud.actionBtn._osLastMacro = macro
        hud.actionBtn:SetAttribute("macrotext", macro)
      end
      setBtnTexts(hud.actionBtn, plan.title or "Summon", plan.sub or "")
      UITheme.SetSummonButtonAccent(hud.actionBtn, (active.isMageScroll == true) and "blue" or "purple")
      SetButtonDim(hud.actionBtn, not plan.enabled)
    end

    local arrivedRank = (Rider.STAGE_RANK and Rider.STAGE_RANK.arrived) or 8
    local stageRank = (Rider.STAGE_RANK and Rider.STAGE_RANK[active.stage]) or 0
    setShown(hud.cancelBtn, stageRank < arrivedRank)
    setShown(hud.dismissBtn, stageRank >= arrivedRank)

    local step, caption = 1, Str(active.stage, active.status)
    if OS.StepBar and isFunc(OS.StepBar.RiderStep) then
      step, caption = OS.StepBar.RiderStep(active, Rider.pendingInviteFrom, Rider.pendingSummon)
    end
    local freeLabel = (Rider.PriceZeroLabel and Rider.PriceZeroLabel(active))
      or ((active.isQuickRide or active.isMageScroll or active.adapterId == "sumunion" or active.gifted) and "Free" or nil)
    local kindTag = active.isMageScroll and "|cff38bdf8[MageSS]|r "
      or (active.isQuickRide and "|cfffbbf24[QUICK]|r " or "|cff38bdf8[NORMAL]|r ")
    if hud.infoText then
      local info = kindTag .. Str(active.dest, "") .. " (" .. FormatMoney(active.price, freeLabel) .. ") · " .. Str(caption, "")
      if hud.infoText._osLastTxt ~= info then
        hud.infoText._osLastTxt = info
        hud.infoText:SetText(info)
      end
    end

    local labels = active.isMageScroll
      and (OS.StepBar and (OS.StepBar.MAGE_RIDER_LABELS or OS.StepBar.RIDER_LABELS))
      or (OS.StepBar and OS.StepBar.RIDER_LABELS)
    if hud.stepBar then
      setStepBarState(hud.stepBar, step, labels, (step >= 5) and "green" or "purple", nil)
      setShown(hud.stepBar, true)
    end
    SetButtonAttention(hud.actionBtn, plan.enabled)
    setShown(hud, true)
  end
end

-- ==== Driver Statistics Sub-View ====

local formatDurationHM, buildStatsPanel, refreshStatsPanel
;(function()
  local PERIODS = {
    { id = "today", k = "today", l = "Today" },
    { id = "7d", k = "d7", l = "7 Days" },
    { id = "30d", k = "d30", l = "30 Days" },
    { id = "all", k = "all", l = "All Time" },
  }
  local SERVICES = {
    { "native", "|cff38bdf8[OS]|r OpenSummons" },
    { "wuber", "|cffa855f7[W]|r Wuber" },
    { "wyft", "|cff2dd4bf[WY]|r Wyft" },
    { "sumunion", "|cff34d399[U]|r Union" },
    { "whisper", "|cff94a3b8[Whisp]|r Whisper" },
    { "mage", "|cff38bdf8[MageSS]|r Scroll Service" },
  }

  local wrap, card2Title, periodRows, serviceRows, resetBtn = nil, nil, {}, {}, nil

  formatDurationHM = function(secs)
    local mins = floor(max(0, Num(secs, 0)) / 60)
    local hours = floor(mins / 60)
    return hours > 0 and (hours .. "h " .. (mins % 60) .. "m") or (mins .. "m")
  end

  local function makeHeaderCell(parent, text, left, right, y)
    return makeClip(parent, text, "GameFontDisableSmall", left, y, nil, nil, right - 464)
  end

  local function makeRowCell(parent, left, right)
    return makeClip(parent, "", "GameFontHighlightSmall", left, nil, nil, nil, right - 444)
  end

  buildStatsPanel = function(drivePanel)
    wrap = CreateFrame("Frame", nil, drivePanel)
    wrap:SetSize(464, 422)
    anchor(wrap, "TOPLEFT", drivePanel, 8, -34)
    wrap:Hide()

    local card1 = makeCard(wrap, 464, 162, 0, 0)
    makeClip(card1, "|cffc084fcDriver Statistics|r", "GameFontNormalSmall", 12, -10, nil, nil, -12)
    makeHeaderCell(card1, "Period", 12, 111, -29)
    makeHeaderCell(card1, "Rides", 115, 176, -29)
    makeHeaderCell(card1, "Gold", 180, 271, -29)
    makeHeaderCell(card1, "Time", 275, 351, -29)
    makeHeaderCell(card1, "Avg / hr", 355, 452, -29)

    periodRows = {}
    for i = 1, #PERIODS do
      local spec = PERIODS[i]
      local row = CreateFrame("Button", nil, card1, "BackdropTemplate")
      row:SetSize(444, 24)
      anchor(row, "TOPLEFT", card1, 10, -48 - (i - 1) * 27)
      PaintBackdrop(row)
      row:SetScript("OnClick", function()
        UI.statsPeriod = spec.id
        refreshStatsPanel()
      end)
      attachTooltip(row, spec.l, "Show Earnings by Service for " .. spec.l .. ".")
      row.periodText = makeRowCell(row, 6, 101)
      row.ridesText = makeRowCell(row, 105, 166)
      row.goldText = makeRowCell(row, 170, 261)
      row.timeText = makeRowCell(row, 265, 341)
      row.avgText = makeRowCell(row, 345, 438)
      row.periodText:SetText(spec.l)
      periodRows[i] = row
    end

    local card2 = makeCard(wrap, 464, 214, 0, -170)
    card2Title = makeClip(card2, "|cffc084fcEarnings by Service — All Time|r", "GameFontNormalSmall", 12, -10, nil, nil, -12)
    makeHeaderCell(card2, "Service", 12, 181, -28)
    makeHeaderCell(card2, "Rides", 185, 261, -28)
    makeHeaderCell(card2, "Gold Earned", 265, 366, -28)
    makeHeaderCell(card2, "Share", 370, 452, -28)

    serviceRows = {}
    for i = 1, #SERVICES do
      local svc = SERVICES[i]
      local row = makeCard(card2, 444, 23, 10, -46 - (i - 1) * 26, PALETTE.cardSubBg, PALETTE.btnBorder)
      row.svcText = makeRowCell(row, 6, 171)
      row.ridesText = makeRowCell(row, 175, 251)
      row.goldText = makeRowCell(row, 255, 356)
      row.shareText = makeRowCell(row, 360, 438)
      row.svcText:SetText(svc[2])
      serviceRows[i] = row
    end

    resetBtn = anchor(
      makeBtn(wrap, "Reset Stats", 108, 24, function() UI.ToggleResetStatsModal() end, "subtle", "Reset Stats", "Clear all local driver statistics."),
      "TOPRIGHT", wrap, 0, -392
    )
    local importBtn = anchorRel(
      makeBtn(wrap, "Import", 76, 24, function() UI.ToggleImportModal() end, "default", "Import", "Import Wuber/Wyft stats."),
      "RIGHT", resetBtn, "LEFT", -6, 0
    )
    local footerLabel = makeClip(wrap, "Tracked locally · excludes Test Mode", "GameFontDisableSmall", 4, -398, nil, nil, -196)
    wrap:SetScript("OnHide", function()
      if UI.resetStatsModal then setShown(UI.resetStatsModal) end
    end)

    wrap.card1 = card1
    wrap.card2 = card2
    wrap.card2Title = card2Title
    wrap.periodRows = periodRows
    wrap.serviceRows = serviceRows
    wrap.resetBtn = resetBtn
    wrap.importBtn = importBtn
    wrap.footerLabel = footerLabel

    drivePanel.statsWrap = wrap
    drivePanel.statsPeriodRows = periodRows
    drivePanel.statsServiceRows = serviceRows
    drivePanel.resetStatsBtn = resetBtn
    drivePanel.importStatsBtn = importBtn
  end

  refreshStatsPanel = function()
    if not wrap then return end
    local stats = isFunc(OS.GetDriverStats) and OS.GetDriverStats() or EMPTY
    local wanted = UI.statsPeriod or "all"
    local activePeriod = PERIODS[4]
    for i = 1, #PERIODS do
      if PERIODS[i].id == wanted then
        activePeriod = PERIODS[i]
        break
      end
    end
    UI.statsPeriod = activePeriod.id

    for i = 1, #PERIODS do
      local spec = PERIODS[i]
      local row = periodRows[i]
      local bucket = isTable(stats[spec.k]) and stats[spec.k] or EMPTY
      local selected = (spec.id == activePeriod.id)
      if row._sel ~= selected then
        row._sel = selected
        PaintBackdrop(
          row,
          selected and PALETTE.cardSelected or PALETTE.cardBg,
          selected and PALETTE.voidPurpleLight or PALETTE.stoneBorder
        )
      end
      row.periodText:SetText(selected and ("|cfffef08a" .. spec.l .. "|r") or spec.l)
      row.ridesText:SetText(tostring(floor(Num(bucket.rides, 0))))
      row.goldText:SetText(FormatMoney(bucket.gold, "0c"))
      row.timeText:SetText(formatDurationHM(bucket.secs))
      row.avgText:SetText(bucket.avgPerHour and FormatMoney(bucket.avgPerHour, "0c") or "--")
    end

    card2Title:SetText("|cffc084fcEarnings by Service — " .. activePeriod.l .. "|r")
    local selBucket = isTable(stats[activePeriod.k]) and stats[activePeriod.k] or EMPTY
    local totalGold = max(0, floor(Num(selBucket.gold, 0)))
    local bySvc = isTable(selBucket.by) and selBucket.by or EMPTY
    for i = 1, #SERVICES do
      local svc = SERVICES[i]
      local row = serviceRows[i]
      local entry = isTable(bySvc[svc[1]]) and bySvc[svc[1]] or EMPTY
      local gold = max(0, floor(Num(entry.g, 0)))
      row.ridesText:SetText(tostring(max(0, floor(Num(entry.r, 0)))))
      row.goldText:SetText(FormatMoney(gold, "0c"))
      row.shareText:SetText(totalGold > 0 and (floor(gold * 100 / totalGold + 0.5) .. "%") or "--")
    end
  end
end)()

-- ==== Connection Diagnostics, Tabs & Modal Frame Factory ====

local getConnectionHealth, refreshConnThrottled, runConnectionFix
do
  local lastReachCheckAt = -1

  getConnectionHealth = function()
    if AdapterHost and isFunc(AdapterHost.ConnectionHealth) then
      local ok, health = pcall(AdapterHost.ConnectionHealth)
      if ok and isTable(health) then return health end
    end
    return { level = "loading", summary = "Checking networks...", rows = EMPTY, primaryFix = nil }
  end

  refreshConnThrottled = function(force)
    local reachOpen = UI.reachModal and UI.reachModal:IsShown()
    if not (isMainShown() or reachOpen) then return end
    local now = OS.Now()
    if not force and not reachOpen
      and UI.connBtn and UI.connBtn._osLastConnLbl == "OK"
      and lastReachCheckAt >= 0 and now >= lastReachCheckAt and (now - lastReachCheckAt) < 1 then
      return
    end
    lastReachCheckAt = now
    local health = UI.RefreshConnectionBadge()
    if reachOpen then UI.RefreshReachModal(health) end
  end

  runConnectionFix = function(fix)
    if not fix then return end
    if AdapterHost and isFunc(AdapterHost.RunFix) then AdapterHost.RunFix(fix) end
    refreshConnThrottled(true)
    if isMainShown() then UI.RefreshAll() end
  end

  function UI.RefreshConnectionBadge(preloaded)
    if not UI.connBtn then return preloaded end
    lastReachCheckAt = OS.Now()
    local health = preloaded or getConnectionHealth()
    local level = health and health.level or "loading"
    local style = (level == "ok") and "success" or ((level == "error") and "danger" or "warn")
    local label = (level == "ok") and "OK" or ((level == "error") and "!" or "..")
    if UI.connBtn._osLastConnLbl ~= label then
      UI.connBtn._osLastConnLbl = label
      UI.connBtn.text:SetText(label)
    end
    ApplyButtonStyle(UI.connBtn, style)
    UI.connBtn._osTipTitle = "Connection: " .. Str(health and health.summary, level)
    UI.connBtn._osTipBody = (health and health.primaryFix and health.primaryFix.label)
      and ("Click to open diagnostics · Fix: " .. health.primaryFix.label)
      or "Click to open Connection & Fix diagnostics."
    return health
  end
end

local function refreshTabs()
  if not UI.tabs then return end
  local count = Block.Count and Block.Count() or 0
  if UI.tabs.blocklist and UI.tabs.blocklist.text and UI._lastBlockCnt ~= count then
    UI._lastBlockCnt = count
    UI.tabs.blocklist.text:SetText("Blocklist (" .. count .. ")")
  end
  for id, tab in pairs(UI.tabs) do
    UITheme.ApplyTab(tab, id == UI.activeTab)
  end
end

local createModalFrame
do
  local function onModalDragStart(self)
    self:StartMoving()
  end

  createModalFrame = function(name, w, h, strata, noBackdrop)
    local modal = CreateFrame("Frame", name, UIParent, noBackdrop and nil or "BackdropTemplate")
    modal:SetSize(w, h)
    anchor(modal, "CENTER", UIParent, 0, 0)
    modal:SetFrameStrata(strata or "FULLSCREEN_DIALOG")
    modal:SetMovable(true)
    modal:EnableMouse(true)
    modal:RegisterForDrag("LeftButton")
    modal:SetClampedToScreen(true)
    modal:SetScript("OnDragStart", onModalDragStart)
    modal:SetScript("OnDragStop", safeStopMoving)
    hookOnHide(modal, safeStopMoving)
    if not noBackdrop then
      UITheme.ApplyPanelFrame(modal, strata and PALETTE.stoneBorder or PALETTE.voidPurpleLight)
    end
    return modal
  end
end

function UI.RefreshTestBadge()
  setShown(UI.testBadge, IsTestMode())
end

-- ==== Ride & Drive Tab Refreshers ====

do
  local SELECT_HUB_PLAN = { title = "Select a hub", sub = "", enabled = false }
  local DEFAULT_RIDE_PLAN = { title = "Quick Ride Summons", sub = "Select bookings with fair drivers", enabled = true }
  local mageFilteredBuf, ridePlanBuf = {}, {}

  local function setRideActionBtn(btn, plan, title, sub, dimmed)
    if plan and plan.kind == "mage_scroll" and plan.enabled and not IsTestMode() then
      sub = "Click to open Floating Teleport Button"
    end
    UI.lastRidePlan = plan
    local t, s = title or "", sub or ""
    if btn._osLastTitle ~= t then
      btn._osLastTitle = t
      btn.text:SetText(t)
    end
    if btn.sub and btn._osLastSub ~= s then
      btn._osLastSub = s
      btn.sub:SetText(s)
    end
    SetButtonDim(btn, dimmed)
  end

  local function formatDriverState(state)
    if state == "open" then
      return "|cff34d399available|r"
    elseif state == "busy" then
      return "|cfff59e0bbusy|r"
    elseif state == "paused" then
      return "|cfffb7185paused|r"
    end
    return "|cff94a3b8" .. Str(state, "?") .. "|r"
  end

  function UI.RefreshRide(force)
    local panel = UI.panels and UI.panels.ride
    if not panel then return end
    EnsureDB()

    local pingCd = AdapterHost.PingCooldownRemaining and AdapterHost.PingCooldownRemaining() or 0
    local pingTxt = pingCd > 0 and ("Refresh " .. pingCd .. "s") or "Refresh"
    if panel.pingBtn._osLastTxt ~= pingTxt then
      panel.pingBtn._osLastTxt = pingTxt
      panel.pingBtn.text:SetText(pingTxt)
    end

    local active = Rider.active
    local mode = UI.rideMode or "choose"
    if mode == "choose" and active then
      mode = "drivers"
      UI.rideMode = "drivers"
    end

    if panel._lastMode ~= mode then
      panel._lastMode = mode
      if panel.modeListBtn then ApplyButtonStyle(panel.modeListBtn, mode == "drivers" and "tabActive" or "default") end
      if panel.modeMapBtn then ApplyButtonStyle(panel.modeMapBtn, mode == "qb_map" and "tabActive" or "default") end
      if panel.modeQuickBtn then ApplyButtonStyle(panel.modeQuickBtn, mode == "qb_list" and "tabActive" or "default") end
    end

    local qbm = OS.QuickBookMenu
    if mode == "choose" then
      setShown(panel.chooseWrap, true)
      setShown(panel.filterCard, false)
      setShown(panel.banner)
      setShown(panel.listFrame)
      setShown(panel.emptyLabel)
      setShown(panel.moreLabel)
      setShown(panel.rideActionBtn, false)
      if qbm and qbm.HideAll then qbm.HideAll() end
      return
    end

    setShown(panel.chooseWrap, false)
    setShown(panel.filterCard, true)
    setShown(panel.rideActionBtn, true)

    local listTop = active and -134 or -72
    if active then
      local ranks = Rider.STAGE_RANK or EMPTY
      local isArrived = (ranks[active.stage] or 0) >= (ranks.arrived or 8)
      local step, caption = 1, Str(active.stage, active.status)
      if OS.StepBar and isFunc(OS.StepBar.RiderStep) then
        step, caption = OS.StepBar.RiderStep(active, Rider.pendingInviteFrom, Rider.pendingSummon)
      end
      local queueMeta = (Num(active.queuePos, 0) > 0 and (" Q#" .. floor(active.queuePos)) or "")
        .. (Num(active.eta, 0) > 0 and (" ~" .. floor(active.eta) .. "s") or "")
      if panel.banner._lastIsArr ~= isArrived then
        panel.banner._lastIsArr = isArrived
        panel.banner.actionBtn._isDismiss = isArrived
        panel.banner.actionBtn.text:SetText(isArrived and "Dismiss" or "Cancel")
        ApplyButtonStyle(panel.banner.actionBtn, isArrived and "subtle" or "danger")
        panel.banner.actionBtn._osTipTitle = isArrived and "Finish / Dismiss" or "Cancel Ride"
        panel.banner.actionBtn._osTipBody = isArrived and "Dismiss arrived or completed ride." or "Cancel active summon request."
      end
      local freeLabel = (Rider.PriceZeroLabel and Rider.PriceZeroLabel(active))
        or ((active.isQuickRide or active.isMageScroll or active.adapterId == "sumunion" or active.gifted) and "Free" or nil)
      local kindTag = active.isMageScroll and "|cff38bdf8[MageSS]|r "
        or (active.isQuickRide and "|cfffbbf24[QUICK]|r " or "|cff38bdf8[NORMAL]|r ")
      local bannerTxt = kindTag .. active.driver .. " -> " .. active.dest
        .. " (" .. FormatMoney(active.price, freeLabel) .. ") · " .. caption .. queueMeta
      if panel.banner._lastTxt ~= bannerTxt then
        panel.banner._lastTxt = bannerTxt
        panel.banner.text:SetText(bannerTxt)
      end
      setShown(panel.banner.actionBtn, true)
      if panel.banner.stepBar then
        local labels = active.isMageScroll
          and (OS.StepBar.MAGE_RIDER_LABELS or OS.StepBar.RIDER_LABELS)
          or OS.StepBar.RIDER_LABELS
        setStepBarState(panel.banner.stepBar, step, labels, (step >= 5) and "green" or "purple", nil)
        setShown(panel.banner.stepBar, true)
      end
      setShown(panel.banner, true)
    elseif panel.banner:IsShown() then
      setShown(panel.banner.actionBtn)
      if panel.banner.stepBar then
        setStepBarState(panel.banner.stepBar, 0, OS.StepBar.RIDER_LABELS, "purple", nil)
        setShown(panel.banner.stepBar)
      end
      setShown(panel.banner)
    end

    if panel._lastListY ~= listTop then
      panel._lastListY = listTop
      if qbm and qbm.SetTopOffset then qbm.SetTopOffset(listTop) end
      repoint(panel.listFrame, "TOPLEFT", panel, 8, listTop)
      panel.listFrame:SetSize(464, active and 240 or 300)
      repoint(panel.emptyLabel, "TOPLEFT", panel, 16, listTop - 16)
      anchor(panel.emptyLabel, "TOPRIGHT", panel, -16, listTop - 16)
    end

    local query = panel.filterBox and Str(panel.filterBox:GetText(), "") or ""
    local isQb = (mode == "qb_list" or mode == "qb_map")
    if panel._lastFilterQb ~= isQb then
      panel._lastFilterQb = isQb
      setShown(panel.mageFilterBtn, not isQb)
      if panel.pingBtn then
        panel.pingBtn:ClearAllPoints()
        anchorRel(panel.pingBtn, "LEFT", isQb and panel.clearFilterBtn or panel.mageFilterBtn, "RIGHT", isQb and 6 or 4, 0)
      end
      if panel.countLabel then
        repoint(panel.countLabel, "LEFT", panel.filterCard, isQb and 280 or 358, 0)
        anchor(panel.countLabel, "RIGHT", panel.filterCard, -8, 0)
      end
    end
    if not isQb and panel.mageFilterBtn then
      ApplyButtonStyle(panel.mageFilterBtn, UI.mageOnlyFilter and "blue" or "subtle")
    end

    if isQb then
      setShown(panel.listFrame)
      setShown(panel.emptyLabel)
      setShown(panel.moreLabel)
      local loc, meta
      if qbm and qbm.Refresh then loc, meta = qbm.Refresh(mode, query, force) end
      local countTxt = (meta and meta.totalLocations or 0) .. " hubs · |cfffbbf24"
        .. (meta and meta.qrLocations or 0) .. " Quick|r"
      if panel._lastCountTxt ~= countTxt then
        panel._lastCountTxt = countTxt
        panel.countLabel:SetText(countTxt)
      end
      if panel.rideActionBtn then
        local blocked = InCombat() or IsRestricted()
        if active then
          local plan = Rider.NextButtonPlan()
          setRideActionBtn(panel.rideActionBtn, plan, plan.title or "Ride", plan.sub or "", not plan.enabled)
        elseif loc and loc.bestIsQr then
          local sub = "Quick Ride · " .. loc.qrCount .. " open"
          ridePlanBuf.title = "Quick Ride: " .. loc.name
          ridePlanBuf.sub = sub
          ridePlanBuf.enabled = not blocked
          setRideActionBtn(
            panel.rideActionBtn,
            ridePlanBuf,
            "Quick Ride: " .. TruncUtf8(loc.name, 16) .. " (" .. FormatMoney(loc.qrPrice, "Free") .. ")",
            sub,
            blocked
          )
        elseif loc and loc.canBookNormal then
          local sub = loc.qrAvailable and "Cheapest open · normal list" or "No Quick Ride available · normal list"
          ridePlanBuf.title = "Book Normal: " .. loc.name
          ridePlanBuf.sub = sub
          ridePlanBuf.enabled = not blocked
          setRideActionBtn(
            panel.rideActionBtn,
            ridePlanBuf,
            "Book Normal: " .. TruncUtf8(loc.name, 14) .. " ("
              .. FormatMoney(loc.normalBookPrice, loc.normalIsFree and "Free" or nil) .. ")",
            sub,
            blocked
          )
        else
          setRideActionBtn(panel.rideActionBtn, SELECT_HUB_PLAN, "Select a hub", "", true)
        end
        UITheme.SetSummonButtonAccent(panel.rideActionBtn, (active and active.isMageScroll == true) and "blue" or "purple")
        SetButtonAttention(panel.rideActionBtn, active ~= nil and UI.lastRidePlan and UI.lastRidePlan.enabled)
      end
      return
    end

    if qbm and qbm.HideAll then qbm.HideAll() end
    -- Pause background row re-sorting while the cursor hovers over a populated driver list.
    if panel.listFrame:IsShown() then
      if UI.listHovering and panel.listFrame.IsMouseOver and not panel.listFrame:IsMouseOver() then
        UI.listHovering = false
      end
      if not force and UI.listHovering and (panel._lastListCount or 0) > 0 then
        UI.listDirty = true
        return
      end
    end
    if force then UI.listDirty = false end

    panel.listFrame:Show()
    panel.moreLabel:Show()
    local drivers = AdapterHost.GetDrivers("", false)
    local pageSize = active and 8 or 10
    if query ~= "" then
      drivers = AdapterHost.SmarterFilter and AdapterHost.SmarterFilter(drivers, query)
        or AdapterHost.GetDrivers(query, false)
    end
    local count = #drivers
    if UI.mageOnlyFilter then
      local n = 0
      for i = 1, count do
        if drivers[i].mageScroll == true then
          n = n + 1
          mageFilteredBuf[n] = drivers[i]
        end
      end
      for i = n + 1, #mageFilteredBuf do mageFilteredBuf[i] = nil end
      drivers = mageFilteredBuf
      count = n
    end

    panel._lastListCount = count
    UI.driverScrollOffset = min(UI.driverScrollOffset, max(0, count - pageSize))
    local hasScroll = false
    if panel.driverScroll then
      panel.driverScroll:SetHeight(pageSize * 30 - 3)
      hasScroll = panel.driverScroll:Update(UI.driverScrollOffset, pageSize, count)
    end

    local rowWidth = hasScroll and 452 or 464
    local favs = OS.db and OS.db.rider and OS.db.rider.favs
    favs = (not IsSecret(favs) and type(favs) == "table") and favs or EMPTY
    local hasFavs = next(favs) ~= nil

    if panel.emptyLabel then
      local emptyTxt = UI.mageOnlyFilter
        and "No MageSS drivers resting right now. Click Refresh."
        or "No drivers heard yet. Click Refresh or open Quick Ride."
      if panel._lastEmptyTxt ~= emptyTxt then
        panel._lastEmptyTxt = emptyTxt
        panel.emptyLabel:SetText(emptyTxt)
      end
    end
    setShown(panel.emptyLabel, count == 0)

    local countTxt = count .. (count == 1 and " driver" or " drivers")
    if panel._lastCountTxt ~= countTxt then
      panel._lastCountTxt = countTxt
      panel.countLabel:SetText(countTxt)
    end

    for idx = 1, 10 do
      local row = panel.rows[idx]
      local drv = (idx <= pageSize) and drivers[UI.driverScrollOffset + idx] or nil
      if drv then
        if row._lastW ~= rowWidth then
          row._lastW = rowWidth
          row:SetWidth(rowWidth)
        end
        local isSelected = (drv.key == UI.selectedDriverKey)
        if row._lastSel ~= isSelected then
          row._lastSel = isSelected
          UITheme.ApplyCard(row, isSelected)
        end

        local isFav = false
        if hasFavs then
          if favs[drv.key] then
            isFav = true
          elseif OS.AltRealmlessKey then
            local altKey = OS.AltRealmlessKey(drv.key)
            if altKey and favs[altKey] then isFav = true end
          end
        end

        local readOnly = not not drv.readOnly
        local showScrollBtn = (not readOnly) and (not UI.mageOnlyFilter)
          and (drv.warlockOpen ~= false) and (drv.mageScroll == true)
        local actMode = readOnly and "whisp"
          or ((UI.mageOnlyFilter or (drv.warlockOpen == false and drv.mageScroll == true)) and "scroll" or "book")

        if row._lastDrv ~= drv or row._lastFav ~= isFav
          or row._lastActMode ~= actMode or row._lastShowS ~= showScrollBtn then
          row._lastDrv = drv
          row.driverKey = drv.key
          local magePriceStr = (drv.mageScroll == true)
            and ((floor(Num(drv.magePrice, 0)) <= 0) and "FREE" or FormatMoney(drv.magePrice)) or nil
          local warlockClosed = (drv.warlockOpen == false)
          local sumPart = (not warlockClosed)
            and ("|cffc084fcSUM|r |cffffffff" .. FormatMoney(drv.price, drv.quickRide and "Free" or nil) .. "|r") or nil
          local magePart = magePriceStr and ("|cff38bdf8MageSS|r |cffffffff" .. magePriceStr .. "|r") or nil

          local line = (isFav and "|cfffbbf24*|r " or "")
            .. (sumPart and magePart and (
              TruncUtf8(drv.name, 9) .. "-" .. TruncUtf8(drv.dest, 9) .. " " .. sumPart .. " " .. magePart .. " "
                .. (drv.state == "open" and "|cff34d399open|r" or formatDriverState(drv.state))
            ) or (sumPart and (
              drv.name .. " - " .. drv.dest .. "  " .. sumPart .. "  " .. formatDriverState(drv.state)
            ) or (
              TruncUtf8(drv.name, 11) .. "-" .. TruncUtf8(drv.dest, 10)
                .. (magePart and (" " .. magePart) or "") .. " " .. formatDriverState(drv.state)
            )))
            .. ((drv.seats ~= nil and drv.seats == 0) and " |cfffb7185FULL|r" or "")
            .. " Q:" .. drv.queue .. " " .. formatAdapterBadges(drv)

          if row._lastLine ~= line then
            row._lastLine = line
            row.text:SetText(line)
          end
          row.scrollBtn.driver = drv
          row.actBtn.driver = drv
          row.favBtn.driver = drv
          row.blockBtn.driver = drv
          setShown(row.scrollBtn, showScrollBtn)
          if row._lastShowS ~= showScrollBtn then
            row._lastShowS = showScrollBtn
            row.text:ClearAllPoints()
            anchorRel(row.text, "LEFT", row, "LEFT", 8, 0)
            anchorRel(row.text, "RIGHT", showScrollBtn and row.scrollBtn or row.actBtn, "LEFT", -6, 0)
          end
          if row._lastActMode ~= actMode then
            row._lastActMode = actMode
            row.actBtn._isMageAct = (actMode == "scroll")
            row.actBtn.text:SetText(actMode == "whisp" and "Whisper" or (actMode == "scroll" and "Scroll" or "Book"))
            ApplyButtonStyle(row.actBtn, actMode == "whisp" and "default" or (actMode == "scroll" and "blue" or "primary"))
          end
          if row._lastFav ~= isFav then
            row._lastFav = isFav
            row.favBtn.text:SetText(isFav and "Unfav" or "Fav")
          end
        end
        if not row:IsShown() then row:Show() end
      else
        row.driverKey = nil
        row._lastDrv = nil
        if row:IsShown() then setShown(row) end
      end
    end

    local moreTxt = count > pageSize
      and ("Showing " .. (UI.driverScrollOffset + 1) .. "-" .. min(count, UI.driverScrollOffset + pageSize) .. " of " .. count)
      or ""
    if panel._lastMoreTxt ~= moreTxt then
      panel._lastMoreTxt = moreTxt
      panel.moreLabel:SetText(moreTxt)
    end

    if panel.rideActionBtn then
      if active and Rider.NextButtonPlan then
        local plan = Rider.NextButtonPlan()
        setRideActionBtn(panel.rideActionBtn, plan, plan.title or "Quick Ride Summons", plan.sub or "", not plan.enabled)
      else
        setRideActionBtn(
          panel.rideActionBtn,
          DEFAULT_RIDE_PLAN,
          "Quick Ride Summons",
          "Select bookings with fair drivers",
          false
        )
      end
      UITheme.SetSummonButtonAccent(panel.rideActionBtn, (active and active.isMageScroll == true) and "blue" or "purple")
      SetButtonAttention(panel.rideActionBtn, active ~= nil and UI.lastRidePlan and UI.lastRidePlan.enabled)
    end
  end
end

function UI.RefreshDrive()
  local panel = UI.panels and UI.panels.drive
  if not panel then return end
  EnsureDB()

  local mode = (UI.driveMode == "stats") and "stats" or "overview"
  if panel._lastDriveMode ~= mode then
    panel._lastDriveMode = mode
    if panel.modeOverviewBtn then ApplyButtonStyle(panel.modeOverviewBtn, mode == "overview" and "tabActive" or "default") end
    if panel.modeStatsBtn then ApplyButtonStyle(panel.modeStatsBtn, mode == "stats" and "tabActive" or "default") end
    setShown(panel.overviewWrap, mode == "overview")
    setShown(panel.statsWrap, mode == "stats")
  end
  if mode == "stats" then
    refreshStatsPanel()
    if UI.reachModal and UI.reachModal:IsShown() then UI.RefreshReachModal() end
    UI.SyncCastButton()
    return
  end

  local ddb = getDriverDb()
  local dest, price, note = ddb.dest, floor(Num(ddb.price, 0)), ddb.note
  dest = (not IsSecret(dest) and type(dest) == "string") and Sanitize(dest, 40) or ""
  if dest == "" then dest = "Orgrimmar" end
  note = (not IsSecret(note) and type(note) == "string") and Sanitize(note, 48) or ""
  local priceStr = price > 0 and FormatMoney(price) or "0"
  local magePrice = max(0, floor(Num(ddb.mageScrollPrice, 0)))
  local magePriceStr = magePrice > 0 and FormatMoney(magePrice) or "FREE"

  if not hasFocusSafe(panel.destBox) and panel._lastDbDest ~= dest then
    panel._lastDbDest = dest
    panel.destBox:SetText(dest)
  end
  if not hasFocusSafe(panel.priceBox) and panel._lastDbPrice ~= priceStr then
    panel._lastDbPrice = priceStr
    panel.priceBox:SetText(priceStr)
  end
  if not hasFocusSafe(panel.noteBox) and panel._lastDbNote ~= note then
    panel._lastDbNote = note
    panel.noteBox:SetText(note)
  end
  if panel.magePriceBox and not hasFocusSafe(panel.magePriceBox) and panel._lastDbMagePrice ~= magePriceStr then
    panel._lastDbMagePrice = magePriceStr
    panel.magePriceBox:SetText(magePriceStr)
  end

  if panel.warlockToggleBtn then
    local eligible = OS.IsQuickRideEligible()
    local changed = (panel.warlockToggleBtn._osLastCanWl ~= eligible)
    panel.warlockToggleBtn._osLastCanWl = eligible
    panel.warlockToggleBtn:SetEnabled(eligible)
    if eligible then
      local on = ddb.warlockEnabled ~= false
      panel.warlockToggleBtn.text:SetText(on and "ON" or "OFF")
      ApplyButtonStyle(panel.warlockToggleBtn, on and "primary" or "subtle", changed)
    else
      panel.warlockToggleBtn.text:SetText("N/A")
      ApplyButtonStyle(panel.warlockToggleBtn, "subtle", changed)
    end
  end

  if panel.mageScrollBtn then
    local on = ddb.mageScrollEnabled == true
    panel.mageScrollBtn.text:SetText(on and "ON" or "OFF")
    ApplyButtonStyle(panel.mageScrollBtn, on and "blue" or "subtle")
  end

  if panel.mageRestBadge then
    local badgeTxt
    if Driver and isFunc(Driver.CanInvite) and not Driver.CanInvite() then
      badgeTxt = "|cfffbbf24Not leader|r"
    else
      local resting = isFunc(OS.PlayerIsResting) and OS.PlayerIsResting()
      badgeTxt = resting and "|cff34d399Resting|r" or "|cfff59e0bNot resting|r"
    end
    if panel.mageRestBadge._osLastTxt ~= badgeTxt then
      panel.mageRestBadge._osLastTxt = badgeTxt
      panel.mageRestBadge:SetText(badgeTxt)
    end
  end

  if panel.hudLayoutBtn then
    local split = isSplitHud()
    panel.hudLayoutBtn.text:SetText(split and "Split HUD" or "All-in-One")
    ApplyButtonStyle(panel.hudLayoutBtn, split and "blue" or "default")
  end

  syncQuickRideBtn(panel.qrOptInBtn, "ON", "OFF")
  if panel.wbSetupBtn then setToggleVisual(panel.wbSetupBtn, ddb.whisperBack) end

  local crew = Driver.CrewList()
  setShown(panel.crewEmptyLabel, #crew == 0)
  for i = 1, 3 do
    local row, member = panel.crewRows[i], crew[i]
    if member then
      row.text:SetText(TruncUtf8(member.name, 26))
      row.statusBadge:SetText(
        (member.status == "group") and "|cff34d399In Group|r"
          or ((member.status == "online") and "|cff38bdf8Online|r" or "|cff94a3b8Offline|r")
      )
      row.rmBtn.crewName = member.name
      row:Show()
    else
      setShown(row)
    end
  end

  if panel.startServiceBtn then
    local isOpen = Driver.state ~= "closed"
    panel.startServiceBtn.text:SetText(isOpen and "Return to Mini HUD" or "Start Summon Service")
    if panel.startServiceBtn.sub then
      panel.startServiceBtn.sub:SetText(isOpen and "Show active shift Mini HUD" or "Opens Mini HUD & Summon Portal")
    end
  end

  if UI.reachModal and UI.reachModal:IsShown() then UI.RefreshReachModal() end
  UI.SyncCastButton()
end

-- ==== Connection & Reachability Diagnostics Modal ====

function UI.RefreshReachModal(preloaded)
  local modal = UI.reachModal
  if not modal then return end
  local function levelColor(lvl)
    return lvl == "ok" and "|cff34d399"
      or (lvl == "error" and "|cfffb7185" or (lvl == "loading" and "|cfff59e0b" or "|cff94a3b8"))
  end

  local health = preloaded or getConnectionHealth()
  local rows = (health and isTable(health.rows)) and health.rows or EMPTY
  if modal.subText then
    modal.subText:SetText(levelColor(health and health.level) .. Str(health and health.summary, "Checking connection...") .. "|r")
  end

  for i = 1, 15 do
    local row, info = modal.rows[i], rows[i]
    if row and info then
      row.lbl:SetText(Str(info.label, ""))
      row.val:SetText(levelColor(info.level) .. Str(info.value, "") .. "|r")
      row.val:ClearAllPoints()
      if info.fix then
        row.fixBtn.fix = info.fix
        row.fixBtn._osTipTitle = Str(info.fix.label, "Fix")
        row.fixBtn._osTipBody = "Run one-click fix for " .. Str(info.label, "issue") .. "."
        row.fixBtn.text:SetText(Str(info.fix.label, "Fix"))
        row.fixBtn:Show()
        anchorRel(row.val, "RIGHT", row.fixBtn, "LEFT", -6, 0)
      else
        row.fixBtn.fix = nil
        setShown(row.fixBtn)
        anchor(row.val, "RIGHT", row, -8, 0)
      end
      row:Show()
    elseif row then
      row.fixBtn.fix = nil
      setShown(row.fixBtn)
      setShown(row)
    end
  end

  local count = max(1, min(15, #rows))
  repoint(modal.fixCard, "TOPLEFT", modal, 14, -(56 + count * 24))
  local showFixCard = false
  if health and health.primaryFix then
    showFixCard = true
    modal.primaryFixBtn.fix = health.primaryFix
    modal.primaryFixBtn._osTipTitle = Str(health.primaryFix.label, "Fix")
    modal.primaryFixBtn._osTipBody = "Apply recommended one-click fix."
    modal.primaryFixBtn.text:SetText(Str(health.primaryFix.label, "Fix"))
    modal.primaryFixBtn:Show()
    repoint(modal.fixText, "LEFT", modal.fixCard, 10, 0)
    anchorRel(modal.fixText, "RIGHT", modal.primaryFixBtn, "LEFT", -8, 0)
    modal.fixText:SetText("Fix first: " .. Str(health.primaryFix.label, health.summary))
  elseif health and health.level ~= "ok" and health.summary and health.summary ~= "" then
    showFixCard = true
    modal.primaryFixBtn.fix = nil
    setShown(modal.primaryFixBtn)
    repoint(modal.fixText, "LEFT", modal.fixCard, 10, 0)
    anchor(modal.fixText, "RIGHT", modal.fixCard, -10, 0)
    modal.fixText:SetText(health.summary)
  else
    modal.primaryFixBtn.fix = nil
    setShown(modal.primaryFixBtn)
  end

  if showFixCard then
    PaintBackdrop(
      modal.fixCard,
      PALETTE.bannerBg,
      (health.level == "error") and PALETTE.dangerBorder
        or ((health.level == "loading") and PALETTE.warnBorder or PALETTE.stoneBorder)
    )
    modal.fixCard:Show()
    modal:SetSize(380, 148 + count * 24)
  else
    setShown(modal.fixCard)
    modal:SetSize(380, 100 + count * 24)
  end
end

function UI.ToggleReachModal()
  if not UI.reachModal then
    if not isFunc(CreateFrame) then return end
    local modal = createModalFrame("OpenSummonReachModal", 380, 296)
    makeLabel(modal, "|cfff8fafcConnection & Diagnostics|r", "GameFontNormalLarge", 14, -12)
    modal.subText = makeClip(modal, "|cff94a3b8Checking network status...|r", "GameFontDisableSmall", 14, -32, nil, nil, -14)
    modal.rows = {}
    for i = 1, 15 do
      local row = makeCard(modal, 352, 22, 14, -52 - (i - 1) * 24)
      row.fixBtn = anchor(
        makeBtn(row, "Fix", 64, 18, function(self) if self.fix then runConnectionFix(self.fix) end end, "warn", "Fix", "Run one-click fix."),
        "RIGHT", row, -4, 0
      )
      setShown(row.fixBtn)
      row.lbl = makeClip(row, "", "GameFontHighlightSmall", 8, nil, nil, nil, -175)
      row.val = anchor(createFs(row, "GameFontHighlightSmall"), "RIGHT", row, -8, 0)
      setShown(row)
      modal.rows[i] = row
    end

    modal.fixCard = makeCard(modal, 352, 42, 14, -200, PALETTE.bannerBg, PALETTE.dangerBorder)
    modal.primaryFixBtn = anchor(
      makeBtn(modal.fixCard, "Fix", 72, 22, function(self) if self.fix then runConnectionFix(self.fix) end end, "warn", "Fix", "Run recommended one-click fix."),
      "RIGHT", modal.fixCard, -8, 0
    )
    setShown(modal.primaryFixBtn)
    modal.fixText = anchor(anchor(createFs(modal.fixCard, "GameFontHighlightSmall"), "LEFT", modal.fixCard, 10, 0), "RIGHT", modal.fixCard, -10, 0)
    modal.fixText:SetWordWrap(true)
    modal.fixText:SetJustifyH("LEFT")

    anchor(
      makeBtn(modal, "Check again", 170, 26, function()
        if Driver and Driver.CheckReachabilityNow then Driver.CheckReachabilityNow() end
        if AdapterHost and AdapterHost.PingAll then AdapterHost.PingAll() end
        UI.RefreshReachModal(UI.RefreshConnectionBadge())
      end, "primary", "Check Again", "Send a fresh beacon and ping now."),
      "BOTTOMLEFT", modal, 14, 12
    )
    anchor(
      makeBtn(modal, "Close", 170, 26, function() setShown(modal) end, "default", "Close", "Close diagnostics."),
      "BOTTOMRIGHT", modal, -14, 12
    )
    setShown(modal)
    UI.reachModal = modal
  end

  if UI.reachModal:IsShown() then
    setShown(UI.reachModal)
  else
    UI.RefreshReachModal(UI.RefreshConnectionBadge())
    UI.reachModal:Show()
  end
end

-- ==== Network Channels Inspection Modal ====

;(function()
  local function formatAge(sec)
    sec = max(0, floor(Num(sec, 0)))
    return sec < 60 and (sec .. "s") or (sec < 3600 and (floor(sec / 60) .. "m") or (floor(sec / 3600) .. "h"))
  end

  local function trimNonSecret(a, b, c)
    local s = (a ~= nil and not IsSecret(a)) and (Str(a, ""):match("^%s*(.-)%s*$") or "") or ""
    return s ~= "" and s or ((b ~= nil or c ~= nil) and trimNonSecret(b, c) or "")
  end

  function UI.RefreshChannelsModal(fromTicker)
    local modal = UI.channelsModal
    if not modal then return end
    local aid = trimNonSecret(modal.adapterId, "wuber"):lower()
    modal.adapterId = aid
    local adapter = (AdapterHost and isFunc(AdapterHost.Get)) and AdapterHost.Get(aid) or nil
    local enabled = not not ((AdapterHost and isFunc(AdapterHost.IsEnabled)) and AdapterHost.IsEnabled(aid))
    modal.titleText:SetText("|cfff8fafc" .. trimNonSecret(adapter and adapter.label, adapter and adapter.name, aid) .. " - Channels|r")

    local now = OS.Now()
    if not fromTicker or not modal.lastRefreshAt then modal.lastRefreshAt = now end
    local age = max(0, floor(now - modal.lastRefreshAt))
    local slotStats = OS.GetChannelSlotStats()
    local slotCount = floor(Num(slotStats and slotStats.count, 0))
    local slotCap = floor(Num(slotStats and slotStats.cap, 20))
    local slotDisabled = floor(Num(slotStats and slotStats.disabled, 0))
    modal.subText:SetText(
      "|cff94a3b8Updated " .. (age < 2 and "just now" or (formatAge(age) .. " ago")) .. " · WoW slots: |r"
        .. (slotCount >= slotCap and "|cfffb7185" or "|cff94a3b8") .. slotCount .. "/" .. slotCap .. "|r"
        .. (slotDisabled > 0 and (" |cfff59e0b(" .. slotDisabled .. " disabled)|r") or "")
    )

    local facts = (adapter and isFunc(adapter.ReachFacts)) and adapter.ReachFacts() or nil
    local stats = (adapter and isFunc(adapter.Stats)) and adapter:Stats() or nil
    if not isTable(facts) then facts = nil end
    if not isTable(stats) then stats = nil end

    local getChanId = isFunc(OS.GetChannelIdByName) and OS.GetChannelIdByName
    local getChanSub = isFunc(OS.GetChannelIdBySubstr) and OS.GetChannelIdBySubstr
    local isChanDisabled = isFunc(OS.IsChannelDisabled) and OS.IsChannelDisabled
    local getChanAct = isFunc(OS.GetChanAct) and OS.GetChanAct

    local mainChan = trimNonSecret(
      adapter and isFunc(adapter.ActiveChannelName) and adapter.ActiveChannelName() or nil,
      facts and facts.channel,
      stats and stats.channel
    )
    if mainChan == "" then
      if aid == "sumunion" then
        mainChan = "SummonersUnion"
      elseif aid == "chat" then
        local _, found = getChanSub and getChanSub("services")
        mainChan = trimNonSecret(found, "Services")
      end
    end

    local entries, seen = {}, {}
    local isBridge = (aid == "wuber" or aid == "wyft")
    local hasConflict = facts and (facts.addonConflict or facts.wuberConflict or facts.wyftConflict)
    local function pushEntry(role, color, chName, isMain, isVoice)
      if #entries >= 3 then return end
      local key = chName:lower()
      if key ~= "" then
        if seen[key] then return end
        seen[key] = true
      end
      entries[#entries + 1] = { r = role, cl = color, ch = chName, mn = isMain, vc = isVoice }
    end

    if isBridge then
      pushEntry("LIVE", hasConflict and "|cfff59e0b" or "|cff34d399", mainChan, true)
      local nextChan = trimNonSecret(
        facts and facts.nextChannel,
        adapter and isFunc(adapter.NextChannelName) and adapter.NextChannelName() or nil,
        stats and (stats.nextChannel or stats.nx)
      )
      if nextChan ~= "" then
        local isVoice = facts and not IsSecret(facts.nextVoice) and facts.nextVoice == true
        pushEntry(isVoice and "Most Active" or "NEXT", isVoice and "|cfffbbf24" or "|cff38bdf8", nextChan, false, isVoice)
      end
      local lookChan = trimNonSecret(facts and facts.lookChannel)
      if lookChan ~= "" then pushEntry("LOOK", "|cff94a3b8", lookChan) end
      if enabled and #entries < 3 and isFunc(OS.ScanChanList) then
        local prefix = aid == "wuber" and "wuber" or "wyft"
        OS.ScanChanList(function(id, name, disabled)
          if #entries < 3 and not disabled and type(id) == "number" and id > 0 then
            local clean = trimNonSecret(name)
            if clean ~= "" and clean:lower():sub(1, #prefix) == prefix then
              pushEntry("OTHER", "|cff94a3b8", clean)
            end
          end
        end)
      end
    else
      pushEntry("Active", "|cff38bdf8", mainChan, true)
    end

    local cardCount = #entries
    for i = 1, 3 do
      local card, item = modal.cards[i], entries[i]
      if item then
        local chName, chatNum = item.ch, 0
        if chName ~= "" and getChanId then chatNum = floor(Num(getChanId(chName), 0)) end
        if chatNum <= 0 and aid == "chat" and getChanSub then
          local id, found = getChanSub("services")
          id = floor(Num(id, 0))
          if id > 0 then
            chatNum = id
            local clean = trimNonSecret(found)
            if clean ~= "" then chName = clean end
          end
        end

        card.channel = chName
        card.role = item.r
        card.chatNum = chatNum
        card.head:SetText(item.cl .. "[" .. item.r .. "]|r " .. (chName ~= "" and chName or "|cff94a3b8(none)|r"))
        card.slot:SetText(chatNum > 0 and ("|cff34d399/" .. chatNum .. "|r") or "|cff94a3b8not joined|r")

        local isDisabled = not not (chName ~= "" and isChanDisabled and isChanDisabled(chName))
        local statusTxt, helpTitle, helpBody
        if not enabled then
          statusTxt = "|cff94a3b8Disabled|r"
        elseif IsTestMode() then
          statusTxt = "|cff34d399Test Mode|r"
        elseif item.mn then
          if hasConflict then
            local brand = aid == "wyft" and "Wyft" or "Wuber"
            helpTitle = brand .. " & OpenSummons Both Loaded"
            helpBody = "OpenSummons paused its " .. brand
              .. " sender so both addons do not fight over chat channels. Disable the " .. brand
              .. " addon and /reload for full OpenSummons control, or keep " .. brand .. " enabled and open for refreshes."
          elseif facts and facts.tsuConflict then
            helpTitle = "Summoners Union & OpenSummons Both Loaded"
            helpBody = "OpenSummons paused its Summoners Union sender so both addons do not collide. Disable Summoners Union and /reload for full control, or keep it enabled."
          end
          if hasConflict then
            statusTxt = chatNum > 0 and "|cfff59e0bAddon conflict (paused)|r" or "|cfffb7185Addon conflict|r"
          elseif facts and facts.tsuConflict then
            statusTxt = "|cfff59e0bTSU active|r"
          elseif facts and facts.channelCapHit then
            statusTxt = "|cfffb7185Channels full|r"
          elseif facts and facts.refusedReason then
            statusTxt = "|cfffb7185"
              .. trimNonSecret(isFunc(OS.RefusalText) and OS.RefusalText(facts.refusedReason) or facts.refusedReason) .. "|r"
          elseif facts and facts.needsManualJoin then
            statusTxt = "|cfff59e0bManual /join needed|r"
          elseif chatNum > 0 then
            statusTxt = (facts and facts.locked) and "|cff34d399Live (locked)|r"
              or (isBridge and "|cfff59e0bJoined (checking)|r" or "|cff34d399Joined|r")
          elseif isDisabled then
            statusTxt = "|cfff59e0bDisabled slot|r"
          elseif facts and facts.loginDeferred then
            statusTxt = "|cfff59e0bJoining...|r"
          else
            statusTxt = "|cfff59e0bNot joined|r"
          end
        else
          statusTxt = chatNum > 0
            and ("|cff34d399" .. (item.vc and "Joined (voice)|r" or "Joined|r"))
            or ("|cfff59e0b" .. (isDisabled and "Disabled slot|r" or "Not joined|r"))
        end

        card.status:SetText(statusTxt)
        if card.helpBtn then
          if helpTitle then
            card.helpBtn._osTipTitle = helpTitle
            card.helpBtn._osTipBody = helpBody
            card.helpBtn:Show()
          else
            setShown(card.helpBtn)
          end
          repoint(card.status, "TOPLEFT", card, helpTitle and 30 or 10, -27)
          anchorRel(card.status, "TOPRIGHT", card.act, "TOPLEFT", -8, 0)
        end

        local act = (chName ~= "" and getChanAct) and getChanAct(aid, chName, 60) or nil
        local drvCnt = isTable(act) and floor(Num(act.drv, 0)) or 0
        local rdrCnt = isTable(act) and floor(Num(act.rdr, 0)) or 0
        local actAge = isTable(act) and OS.OptNum(act.age) or nil
        local ageLabel = actAge and (formatAge(actAge) .. " ago") or "idle"
        card.act:SetText(
          ((drvCnt > 0 or rdrCnt > 0) and "|cffe2e8f0" or "|cff94a3b8")
            .. (aid == "chat" and (drvCnt .. " WTS · " .. rdrCnt .. " WTB · " .. ageLabel)
              or (drvCnt .. " drv · " .. rdrCnt .. " rdr · " .. ageLabel))
            .. "|r"
        )
        card:Show()
      else
        card.channel = nil
        card.role = nil
        card.chatNum = nil
        if card.helpBtn then setShown(card.helpBtn) end
        setShown(card)
      end
    end

    local extBtn, extCard, extText = modal.extBtn, modal.extCard, modal.extText
    if isBridge then
      local label = aid == "wuber" and "Wuber Ch" or "Wyft Ch"
      extBtn.text:SetText(label)
      extBtn._osTipTitle = label
      extBtn._osTipBody = "Cross-check external addon channel."
      repoint(extCard, "TOPLEFT", modal, 14, -(60 + cardCount * 52))
      extText:SetText(
        (modal._extRes and modal._extRes.aid == aid) and modal._extRes.text
          or ("|cff94a3b8Click " .. label .. " to cross-check external addon.|r")
      )
      extBtn:Show()
      extCard:Show()
      modal:SetSize(400, 152 + cardCount * 52)
    else
      setShown(extBtn)
      setShown(extCard)
      modal:SetSize(400, 104 + cardCount * 52)
    end
  end

  function UI.ToggleChannelsModal(adapterId)
    if not UI.channelsModal then
      if not isFunc(CreateFrame) then return end
      local modal = createModalFrame("OpenSummonChannelsModal", 400, 256)
      modal.titleText = makeClip(modal, "|cfff8fafcChannels|r", "GameFontNormalLarge", 14, -12, nil, nil, -14)
      modal.subText = makeClip(modal, "", "GameFontDisableSmall", 14, -34, nil, nil, -14)
      modal.cards = {}
      for i = 1, 3 do
        local card = makeCard(modal, 372, 48, 14, -56 - (i - 1) * 52)
        card.slot = anchor(createFs(card, "GameFontHighlightSmall"), "TOPRIGHT", card, -10, -8)
        card.head = makeClip(card, "", "GameFontNormal", 10, -7, card.slot, "TOPLEFT", -8)
        card.act = anchor(createFs(card, "GameFontHighlightSmall"), "TOPRIGHT", card, -10, -27)
        card.status = makeClip(card, "", "GameFontDisableSmall", 10, -27, card.act, "TOPLEFT", -8)
        card.helpBtn = anchor(makeBtn(card, "?", 16, 16, nil, "default"), "TOPLEFT", card, 10, -25)
        card.helpBtn:Hide()
        card:Hide()
        modal.cards[i] = card
      end

      local extCard = makeCard(modal, 372, 44, 14, -164, PALETTE.bannerBg, PALETTE.stoneBorder)
      modal.extCard = extCard
      local extBtn = anchor(
        makeBtn(extCard, "Wuber Ch", 76, 22, function()
          local aid = modal.adapterId or "wuber"
          local res = isFunc(OS.ReadExternalAddonChannel) and OS.ReadExternalAddonChannel(aid) or nil
          if not isTable(res) then res = { loaded = false, hint = "unavailable" } end
          local loaded = (not IsSecret(res.loaded)) and res.loaded == true
          local name = trimNonSecret(res.name)
          local chName = trimNonSecret(res.channel)
          local hint = trimNonSecret(res.hint)
          if name == "" then name = aid == "wyft" and "Wyft" or "Wuber" end
          local slot = OS.OptNum(res.slot)
          local chatNum = OS.OptNum(res.chatNum)
          if (not chatNum or chatNum <= 0) and chName ~= "" and isFunc(OS.GetChannelIdByName) then
            chatNum = floor(Num(OS.GetChannelIdByName(chName), 0))
          end
          local joined, speaking = OS.Plain(res.joined, nil), OS.Plain(res.speaking, nil)
          local slotStr = (chatNum and chatNum > 0) and ("/" .. floor(chatNum)) or "not joined"

          local uiMsg, chatMsg
          if loaded and chName ~= "" then
            local suffix = ((slot and slot > 0) and (" #" .. floor(slot)) or "")
              .. (speaking == true and " · speaking" or (joined == false and chatNum and chatNum > 0 and " · not joined" or ""))
              .. (hint ~= "" and (" · " .. hint) or "")
            uiMsg = "|cff34d399" .. name .. "|r: " .. chName .. " (" .. slotStr .. ")" .. suffix
            chatMsg = name .. " channel: " .. chName .. " (" .. slotStr .. ")" .. suffix .. "."
          elseif loaded then
            local msg = hint ~= "" and hint or (name .. " loaded (no channel)")
            uiMsg = "|cfff59e0b" .. msg .. "|r"
            chatMsg = msg .. "."
          elseif chName ~= "" then
            local msg = hint ~= "" and hint or (name .. " not loaded")
            uiMsg = "|cff94a3b8" .. msg .. "|r · " .. chName .. " (" .. slotStr .. ")"
            chatMsg = msg .. " (" .. chName .. " " .. slotStr .. ")."
          else
            local msg = hint ~= "" and hint or (name .. " not loaded")
            uiMsg = "|cff94a3b8" .. msg .. "|r"
            chatMsg = msg .. "."
          end
          modal._extRes = { aid = aid, text = uiMsg, res = res }
          modal.extText:SetText(uiMsg)
          Print(chatMsg)
        end, "default", "Wuber Ch", "Cross-check external addon."),
        "RIGHT", extCard, -8, 0
      )
      local extText = anchorRel(anchor(createFs(extCard, "GameFontHighlightSmall"), "LEFT", extCard, 10, 0), "RIGHT", extBtn, "LEFT", -8, 0)
      extText:SetWordWrap(true)
      extText:SetJustifyH("LEFT")
      modal.extBtn = extBtn
      modal.extText = extText
      extCard:Hide()

      modal.refreshBtn = anchor(
        makeBtn(modal, "Refresh", 180, 26, function()
          modal.lastRefreshAt = OS.Now()
          UI.RefreshChannelsModal()
        end, "primary", "Refresh", "Refresh channels."),
        "BOTTOMLEFT", modal, 14, 12
      )
      modal.closeBtn = anchor(
        makeBtn(modal, "Close", 180, 26, function() setShown(modal) end, "default", "Close", "Close channels."),
        "BOTTOMRIGHT", modal, -14, 12
      )
      modal:Hide()
      UI.channelsModal = modal
    end

    local modal = UI.channelsModal
    local aid = trimNonSecret(adapterId):lower()
    if aid == "" then
      if modal:IsShown() then
        modal:Hide()
        return
      end
      aid = modal.adapterId or "wuber"
    elseif modal:IsShown() and modal.adapterId == aid then
      modal:Hide()
      return
    end
    if not modal:IsShown() or modal.adapterId ~= aid then modal._extRes = nil end
    modal.adapterId = aid
    modal.lastRefreshAt = OS.Now()
    UI.RefreshChannelsModal()
    modal:Show()
  end
end)()

-- ==== Custom Messages & Tip Threshold Modal ====

;(function()
  local TOK_RIDER, TOK_DRIVER, TOK_DEST = "{rider}", "{driver}", "{dest}"
  local TOK_PRICE, TOK_KW, TOK_PAID, TOK_TIP = "{price}", "{kw}", "{paid}", "{tip}"

  local modal
  local TYPES = {
    { "ad", "Post Ad", "adText", 180, 1, 0, "Posted to /Services or /General on Post Ad click.", "/Services or /General", { TOK_DEST, TOK_PRICE, TOK_KW, TOK_DRIVER } },
    { "whisperBack", "Whisper-Back", "whisperBackText", 180, 1, 0, "Opt-in reply to matching /Services demand (1x/hr).", "/Services auto-reply", { TOK_DEST, TOK_PRICE, TOK_KW, TOK_DRIVER } },
    { "invite", "Invite Whisper", "inviteText", 180, 0, 0, "Optional whisper sent when you manually click Invite (never on auto-invite).", "Optional", { TOK_RIDER, TOK_DEST, TOK_PRICE, TOK_DRIVER } },
    { "party", "Party Callout", "partyText", 160, 0, 0, "Optional /p callout in summon macro (blank = OFF, <=160).", "Optional", { TOK_RIDER, TOK_DEST, TOK_PRICE, TOK_DRIVER } },
    { "driverThanks", "Driver Thanks", "thanksText", 180, 1, 0, "Whispered on Thank click for standard fares.", "After summon / payment", { TOK_RIDER, TOK_DEST, TOK_PRICE, TOK_DRIVER } },
    { "tipThanks", "Tip Thanks", "tipThanksText", 180, 1, 0, "Sent instead of Driver Thanks when tip >= threshold.", "Tip", { TOK_RIDER, TOK_PAID, TOK_TIP, TOK_PRICE, TOK_DEST, TOK_DRIVER } },
    { "riderThanks", "Rider Thanks", "thanksText", 180, 1, 1, "Whispered to your driver on Thank & Leave click.", "Rider Thank & Leave", { TOK_DRIVER, TOK_DEST, TOK_PRICE } },
  }
  local TOKEN_TIPS = {
    [TOK_RIDER] = "Rider name (e.g. TestRider).",
    [TOK_DRIVER] = "Your character name.",
    [TOK_DEST] = "Shift destination (e.g. Orgrimmar).",
    [TOK_PRICE] = "Agreed price (e.g. 2g or Free).",
    [TOK_KW] = "Whisper keyword (e.g. summon).",
    [TOK_PAID] = "Total paid (e.g. 2g 40s).",
    [TOK_TIP] = "Tip above price (e.g. 40s).",
  }
  local TIP_PRESETS = { 5, 10, 20, 50, 100 }
  local PRESET_X = { 72, 130, 190, 250, 310 }
  local PRESET_W = { 52, 54, 54, 54, 62 }
  local TYPE_BY_ID = {}
  for idx = 1, #TYPES do TYPE_BY_ID[TYPES[idx][1]] = TYPES[idx] end

  -- Transactional draft tracking state (never persisted to DB until Save click).
  local suppressEdit, suppressTip, trackedCursor, knownBoxText
  local savedSnapshot, savedTipPct, focusedTipPct, maxFlash, previewIsTip

  local function getDefaultText(spec)
    local defs = OS.DEFAULTS
    local bucket = defs and (spec[6] == 1 and defs.rider or defs.driver)
    return Str(bucket and bucket[spec[3]], "")
  end

  local function cleanString(val, maxBytes)
    return (not IsSecret(val) and type(val) == "string") and Sanitize(val, maxBytes) or ""
  end

  local function readSavedText(spec)
    EnsureDB()
    local raw = (spec[6] == 1 and OS.db.rider or getDriverDb())[spec[3]]
    local cleaned = cleanString(raw, spec[4])
    return (cleaned == "" and spec[5] == 1) and getDefaultText(spec) or cleaned
  end

  local function readSavedAdChan()
    EnsureDB()
    return isGeneralAdChannel() and "general" or "services"
  end

  local function readSavedTipPct()
    EnsureDB()
    return OS.ClampTipPct(getDriverDb() and getDriverDb().tipThresholdPct)
  end

  local function readSavedTipEnabled()
    EnsureDB()
    local val = getDriverDb() and getDriverDb().tipThanksEnabled
    return not IsSecret(val) and val ~= false
  end

  local function readSavedInvEnabled()
    EnsureDB()
    local val = getDriverDb() and getDriverDb().inviteWhisperEnabled
    return not IsSecret(val) and val == true
  end

  local function parseTipPctInput(raw)
    if IsSecret(raw) then return nil end
    local text = Str(raw, ""):match("^%s*(.-)%s*$") or ""
    local parsed = OS.OptNum(text)
    if parsed ~= nil then
      return max(5, min(500, floor(parsed + 0.5)))
    end
    return nil
  end

  local function readEditText()
    local raw = modal and modal.editBox:GetText()
    return (not IsSecret(raw) and type(raw) == "string") and raw or ""
  end

  local function setEditText(text, cursorPos)
    local box = modal and modal.editBox
    if not box then return end
    suppressEdit = true
    box:SetText(text)
    suppressEdit = nil
    local pos = cursorPos ~= nil and max(0, min(#text, floor(cursorPos))) or #text
    if isFunc(box.SetCursorPosition) then pcall(box.SetCursorPosition, box, pos) end
    modal._lastCursor = pos
    trackedCursor = pos
    knownBoxText = text
  end

  local function setTipBoxValue(pct)
    if modal then
      suppressTip = true
      modal.tipPctBox:SetText(tostring(pct))
      suppressTip = nil
    end
  end

  local function blurInputsSafely()
    if not modal then return end
    modal.editBox._osEsc = true
    modal.tipPctBox._osEsc = true
    clearFocusAll({ modal.editBox, modal.tipPctBox })
    modal.editBox._osEsc = nil
    modal.tipPctBox._osEsc = nil
  end

  local function captureCursor()
    local box = modal and modal.editBox
    if not box then return end
    local text, pos = readEditText(), nil
    if isFunc(box.GetCursorPosition) then
      local ok, cur = pcall(box.GetCursorPosition, box)
      local n = ok and OS.OptNum(cur)
      if n ~= nil then pos = max(0, min(#text, floor(n))) end
    end
    pos = pos or #text
    modal._lastCursor = pos
    trackedCursor = pos
    knownBoxText = text
  end

  local function flushActiveDraft()
    if modal and modal._drafts then
      modal._drafts[modal._activeId or "ad"] = readEditText()
    end
  end

  local function flushTipPctInput()
    if not modal then return end
    local parsed = parseTipPctInput(modal.tipPctBox:GetText())
    if parsed ~= nil then
      modal._draftTipPct = parsed
    elseif modal._draftTipPct == nil then
      modal._draftTipPct = readSavedTipPct()
    end
    focusedTipPct = modal._draftTipPct
    setTipBoxValue(modal._draftTipPct)
  end

  local function refreshEditorVisuals()
    local drafts = modal and modal._drafts
    if not drafts then return end
    EnsureDB()
    local activeSpec = TYPE_BY_ID[modal._activeId or "ad"] or TYPES[1]
    local draftTip = modal._draftTipPct ~= nil and modal._draftTipPct or readSavedTipPct()
    local savedTip = readSavedTipPct()
    local savedTipOn = readSavedTipEnabled()
    local draftTipOn = savedTipOn
    if modal._draftTipOn ~= nil then draftTipOn = modal._draftTipOn end
    local savedInvOn = readSavedInvEnabled()
    local draftInvOn = savedInvOn
    if modal._draftInvOn ~= nil then draftInvOn = modal._draftInvOn end
    local draftAdChan = modal._draftAdChan or readSavedAdChan()
    local savedAdChan = readSavedAdChan()

    for idx = 1, #TYPES do
      local spec = TYPES[idx]
      local btn = modal.menuBtns[idx]
      local isSel = (spec[1] == activeSpec[1])
      if btn._osSel ~= isSel then
        btn._osSel = isSel
        UITheme.ApplyCard(btn, isSel)
      end
      local rawDraft = drafts[spec[1]] or ""
      local saved = readSavedText(spec)
      local normDraft = Sanitize(rawDraft, spec[4])
      if normDraft == "" and spec[5] == 1 then normDraft = getDefaultText(spec) end
      local isDirty = (normDraft ~= saved)
        or (spec[1] == "tipThanks" and (draftTip ~= savedTip or draftTipOn ~= savedTipOn))
        or (spec[1] == "invite" and draftInvOn ~= savedInvOn)
        or (spec[1] == "ad" and draftAdChan ~= savedAdChan)
      local titleTxt = (isSel and "|cfffef08a" or "|cfff8fafc") .. idx .. ". " .. spec[2]
        .. (isDirty and " |cfffbbf24*|r" or "") .. "|r"
      if btn._lt ~= titleTxt then
        btn._lt = titleTxt
        btn.text:SetText(titleTxt)
      end
      local metaTxt
      if spec[1] == "invite" then
        metaTxt = draftInvOn
          and (normDraft ~= "" and "|cff34d399ON|r" or "|cfffbbf24ON · empty|r")
          or "|cff94a3b8OFF|r"
      elseif spec[5] == 0 then
        metaTxt = normDraft ~= "" and "|cff34d399Optional · ON|r" or "|cff94a3b8Optional · Off|r"
      elseif spec[1] == "tipThanks" then
        metaTxt = draftTipOn and ("|cfffbbf24Tip >= +" .. draftTip .. "%|r") or "|cff94a3b8OFF|r"
      elseif spec[1] == "ad" then
        metaTxt = draftAdChan == "general" and "|cfffbbf24/General|r" or "|cff94a3b8/Services|r"
      else
        metaTxt = "|cff94a3b8" .. spec[8] .. "|r"
      end
      if btn._lm ~= metaTxt then
        btn._lm = metaTxt
        btn.meta:SetText(metaTxt)
      end
    end

    if modal.typeToggleBtn then
      if activeSpec[1] == "invite" then
        setToggleVisual(modal.typeToggleBtn, draftInvOn)
        modal.typeToggleBtn._osTipTitle = "Invite Whisper"
        modal.typeToggleBtn._osTipBody = "Toggle optional whisper sent on manual Invite click (save to apply)."
      elseif activeSpec[1] == "tipThanks" then
        modal.typeToggleBtn.text:SetText(draftTipOn and "ON" or "OFF")
        ApplyButtonStyle(modal.typeToggleBtn, draftTipOn and "gold" or "subtle")
        modal.typeToggleBtn._osTipTitle = "Tip Thanks"
        modal.typeToggleBtn._osTipBody = "Enable or disable Tip Thanks (when OFF, always uses Driver Thanks)."
      end
    end

    for idx = 1, 5 do
      ApplyButtonStyle(modal.tipPresetBtns[idx], (draftTipOn and draftTip == TIP_PRESETS[idx]) and "gold" or "subtle")
    end
    if modal.adServicesBtn and modal.adGeneralBtn then
      ApplyButtonStyle(modal.adServicesBtn, draftAdChan ~= "general" and "primary" or "subtle")
      ApplyButtonStyle(modal.adGeneralBtn, draftAdChan == "general" and "warn" or "subtle")
    end

    local activeRaw = drafts[activeSpec[1]] or ""
    local activeClean = Sanitize(activeRaw, activeSpec[4])
    local byteLen = #activeRaw
    if not maxFlash then
      modal.charCount:SetText((byteLen > activeSpec[4] and "|cfffb7185" or "|cff94a3b8") .. byteLen .. " / " .. activeSpec[4] .. "|r")
    end

    if activeSpec[1] == "tipThanks" and not draftTipOn then
      modal.previewSample:SetText("Tip Thanks is OFF")
      modal.previewText:SetText("|cff94a3b8(Disabled — Tip Thanks is OFF; uses Driver Thanks)|r")
      modal.previewNote:SetText("Tip Thanks is OFF · Toggle ON in the top right to enable")
      return
    end
    if activeSpec[1] == "invite" and not draftInvOn then
      modal.previewSample:SetText("Invite Whisper is OFF")
      modal.previewText:SetText("|cff94a3b8(Disabled — Invite Whisper is OFF)|r")
      modal.previewNote:SetText("Invite Whisper is OFF · Toggle ON in the top right to enable")
      return
    end

    local ddb = getDriverDb()
    local playerName = OS.PlayerName()
    local dest = cleanString(ddb and ddb.dest, 40)
    local kw = cleanString(ddb and ddb.whisperKeyword, 20)
    local basePrice = max(0, floor(Num(ddb and ddb.price, 0)))
    if playerName == "" or playerName == "Unknown" then playerName = "YourName" end
    if dest == "" then dest = "Orgrimmar" end
    if kw == "" then kw = "summon" end

    local samplePrice, samplePaid, sampleTip, sampleHdr
    if activeSpec[1] == "tipThanks" then
      if basePrice == 0 then
        samplePrice, sampleTip, samplePaid = "Free", 5000, 5000
        sampleHdr = "Example: +50s on Free"
      else
        samplePrice = basePrice
        sampleTip = floor((basePrice * draftTip + 99) / 100)
        samplePaid = basePrice + sampleTip
        sampleHdr = "Example: +" .. FormatMoney(sampleTip, "0c") .. " on " .. FormatMoney(basePrice, "0c")
      end
    else
      samplePrice = (basePrice == 0 and ddb and ddb.acceptQuickRides) and "Free" or (basePrice > 0 and basePrice or 20000)
      samplePaid, sampleTip = 0, 0
      sampleHdr = "Sample: " .. dest .. " · " .. (type(samplePrice) == "string" and samplePrice or FormatMoney(samplePrice, "0c"))
    end
    modal.previewSample:SetText(sampleHdr)

    if activeClean == "" and activeSpec[5] == 0 then
      if activeSpec[1] == "invite" and draftInvOn then
        modal.previewText:SetText("|cff94a3b8(ON — type a message to send on manual Invite)|r")
        modal.previewNote:SetText("0 · Type text to whisper on manual Invite")
      else
        modal.previewText:SetText("|cff94a3b8(Disabled — blank text sends no message)|r")
        modal.previewNote:SetText("0 · Optional message is OFF")
      end
    else
      local vars = {
        rider = "TestRider",
        driver = playerName,
        dest = dest,
        price = samplePrice,
        kw = kw,
        paid = samplePaid,
        tip = sampleTip,
      }
      local rendered = OS.FormatTemplate((activeClean == "" and activeSpec[5] == 1) and getDefaultText(activeSpec) or activeClean, vars, 200)
      if rendered == "" and activeSpec[5] == 1 then
        rendered = OS.FormatTemplate(getDefaultText(activeSpec), vars, 200)
      end
      modal.previewText:SetText(rendered)

      local renderedLen, id = #rendered, activeSpec[1]
      local trimWarn = renderedLen > (id == "party" and 150 or 156)
        and " · |cfff59e0bMacro >255 (trims on long names)|r" or ""
      local blankNotice = activeClean == "" and "|cfffbbf24Blank -> restores default on Save|r" or nil
      if id == "tipThanks" then
        local triggerInfo = blankNotice
          or (basePrice == 0 and "Triggers on any tip (>0c) on Free"
            or ("Triggers at " .. FormatMoney(samplePaid, "0c") .. " (+" .. draftTip .. "% over " .. FormatMoney(basePrice, "0c") .. ")"))
        modal.previewNote:SetText(triggerInfo .. " · " .. renderedLen .. trimWarn)
      elseif id == "driverThanks" then
        modal.previewNote:SetText((blankNotice and (blankNotice .. " · ") or "Whisper · ") .. renderedLen .. trimWarn)
      elseif id == "party" then
        modal.previewNote:SetText("Macro /p line · " .. renderedLen .. trimWarn)
      else
        modal.previewNote:SetText((blankNotice and (blankNotice .. " · ") or "Preview · ") .. renderedLen .. " / 200")
      end
    end
  end

  local function initDrafts()
    local drafts, snap = {}, {}
    modal._drafts = drafts
    savedSnapshot = snap
    for idx = 1, #TYPES do
      local spec = TYPES[idx]
      local val = readSavedText(spec)
      drafts[spec[1]] = val
      snap[spec[1]] = val
    end
    local tipPct = readSavedTipPct()
    modal._draftTipPct = tipPct
    savedTipPct = tipPct
    focusedTipPct = tipPct
    setTipBoxValue(tipPct)
    local tipOn = readSavedTipEnabled()
    modal._draftTipOn = tipOn
    modal._savedTipOn = tipOn
    local invOn = readSavedInvEnabled()
    modal._draftInvOn = invOn
    modal._savedInvOn = invOn
    local adChan = readSavedAdChan()
    modal._draftAdChan = adChan
    modal._savedAdChan = adChan
  end

  local function selectType(typeId, skipFlush)
    if not modal then return end
    if not modal._drafts then initDrafts() end
    if not skipFlush and modal._activeId then
      flushActiveDraft()
      if modal._activeId == "tipThanks" then flushTipPctInput() end
      blurInputsSafely()
    end
    local spec = TYPE_BY_ID[typeId] or TYPES[1]
    modal._activeId = spec[1]
    maxFlash = nil
    modal.editorTitle:SetText("|cfffef08a" .. spec[2] .. "|r")
    modal.editorWhen:SetText("|cff94a3b8" .. spec[7] .. "|r")
    setEditText(modal._drafts[spec[1]] or "")

    for idx = 1, 6 do
      local chip = modal.chipBtns[idx]
      local tok = spec[9][idx]
      if tok then
        chip._tok = tok
        if chip._osLastLbl ~= tok then
          chip._osLastLbl = tok
          chip.text:SetText(tok)
        end
        chip._osTipTitle = "Insert " .. tok
        chip._osTipBody = TOKEN_TIPS[tok] or tok
        setShown(chip, true)
      else
        chip._tok = nil
        setShown(chip, false)
      end
    end

    local isTip = (spec[1] == "tipThanks")
    local isAd = (spec[1] == "ad")
    local hasSubCard = isTip or isAd
    local hasTopToggle = (spec[1] == "invite" or isTip)
    setShown(modal.tipCard, isTip)
    setShown(modal.adChannelCard, isAd)
    setShown(modal.typeToggleBtn, hasTopToggle)
    if hasTopToggle then
      repoint(modal.charCount, "TOPLEFT", modal.editorCard, 250, -11)
      anchor(modal.charCount, "TOPRIGHT", modal.editorCard, -72, -11)
    else
      repoint(modal.charCount, "TOPLEFT", modal.editorCard, 286, -11)
      anchor(modal.charCount, "TOPRIGHT", modal.editorCard, -12, -11)
    end
    if isTip then setTipBoxValue(modal._draftTipPct) end
    if previewIsTip ~= hasSubCard then
      previewIsTip = hasSubCard
      modal.previewCard:SetSize(392, hasSubCard and 136 or 200)
      repoint(modal.previewCard, "TOPLEFT", modal.editorCard, 12, hasSubCard and -266 or -202)
      modal.previewBubble:SetSize(372, hasSubCard and 74 or 138)
      repoint(modal.previewNote, "TOPLEFT", modal.previewCard, 10, hasSubCard and -106 or -170)
      anchor(modal.previewNote, "TOPRIGHT", modal.previewCard, -10, hasSubCard and -106 or -170)
    end
    refreshEditorVisuals()
  end

  local function setDraftTipPct(pct)
    if not modal then return end
    if not modal._drafts then initDrafts() end
    local clamped = OS.ClampTipPct(pct)
    modal._draftTipPct = clamped
    focusedTipPct = clamped
    setTipBoxValue(clamped)
    refreshEditorVisuals()
  end

  local function insertTokenChip(tok)
    if not modal or not tok then return end
    if not modal._drafts then initDrafts() end
    local spec = TYPE_BY_ID[modal._activeId or "ad"] or TYPES[1]
    local box = modal.editBox
    local text = readEditText()
    if (#text + #tok) > spec[4] then
      maxFlash = true
      modal.charCount:SetText("|cfffb7185" .. #text .. " / " .. spec[4] .. " (max)|r")
      return
    end
    maxFlash = nil

    local pos
    if modal._lastCursor ~= nil and (text == knownBoxText or modal._lastCursor ~= trackedCursor) then
      pos = max(0, min(#text, floor(Num(modal._lastCursor, #text))))
    elseif isFunc(box.GetCursorPosition) then
      local ok, cur = pcall(box.GetCursorPosition, box)
      local n = ok and OS.OptNum(cur)
      pos = n ~= nil and max(0, min(#text, floor(n))) or #text
    else
      pos = #text
    end

    if isFunc(box.SetFocus) then pcall(box.SetFocus, box) end
    local inserted
    if isFunc(box.Insert) then
      if isFunc(box.SetCursorPosition) then pcall(box.SetCursorPosition, box, pos) end
      if pcall(box.Insert, box, tok) then
        local updated = readEditText()
        if updated ~= text then
          text, inserted = updated, true
          if isFunc(box.GetCursorPosition) then
            local ok, cur = pcall(box.GetCursorPosition, box)
            local n = ok and OS.OptNum(cur)
            pos = n ~= nil and max(0, min(#text, floor(n))) or (pos + #tok)
          else
            pos = pos + #tok
          end
          modal._lastCursor = pos
          trackedCursor = pos
          knownBoxText = text
        end
      end
    end
    if not inserted then
      text = text:sub(1, pos) .. tok .. text:sub(pos + 1)
      setEditText(text, pos + #tok)
    end
    modal._drafts[spec[1]] = text
    refreshEditorVisuals()
  end

  local function discardDrafts()
    if not modal then return end
    blurInputsSafely()
    modal._drafts = nil
    modal._draftTipPct = nil
    modal._draftTipOn = nil
    modal._savedTipOn = nil
    modal._draftInvOn = nil
    modal._savedInvOn = nil
    modal._draftAdChan = nil
    modal._savedAdChan = nil
    savedSnapshot = nil
    focusedTipPct = nil
    maxFlash = nil
  end

  function UI.RefreshMessagesModal()
    if not modal or not modal:IsShown() then return end
    EnsureDB()
    local drafts = modal._drafts
    if not drafts then
      initDrafts()
      selectType(modal._activeId or "ad", true)
      return
    end
    local activeId = modal._activeId or "ad"
    local editing = hasFocusSafe(modal.editBox)
    if editing then flushActiveDraft() end
    -- Preserve dirty user drafts when DB updates externally; sync only unmodified entries.
    for idx = 1, #TYPES do
      local spec = TYPES[idx]
      local saved = readSavedText(spec)
      if drafts[spec[1]] == savedSnapshot[spec[1]] and (spec[1] ~= activeId or not editing) then
        drafts[spec[1]] = saved
      end
      savedSnapshot[spec[1]] = saved
    end
    local savedTip = readSavedTipPct()
    if modal._draftTipPct == savedTipPct and not hasFocusSafe(modal.tipPctBox) then
      modal._draftTipPct = savedTip
      focusedTipPct = savedTip
      setTipBoxValue(savedTip)
    end
    savedTipPct = savedTip
    local savedTipOn = readSavedTipEnabled()
    if modal._draftTipOn == modal._savedTipOn then
      modal._draftTipOn = savedTipOn
    end
    modal._savedTipOn = savedTipOn
    local savedInvOn = readSavedInvEnabled()
    if modal._draftInvOn == modal._savedInvOn then
      modal._draftInvOn = savedInvOn
    end
    modal._savedInvOn = savedInvOn
    local savedAdChan = readSavedAdChan()
    if modal._draftAdChan == modal._savedAdChan then
      modal._draftAdChan = savedAdChan
    end
    modal._savedAdChan = savedAdChan
    local activeSpec = TYPE_BY_ID[activeId] or TYPES[1]
    if not editing and readEditText() ~= (drafts[activeSpec[1]] or "") then
      setEditText(drafts[activeSpec[1]] or "")
    end
    refreshEditorVisuals()
  end

  local function makeMsgInput(parent, w, h, x, y, inset, multi)
    local box = CreateFrame("EditBox", nil, parent, "BackdropTemplate")
    box:SetSize(w, h)
    anchor(box, "TOPLEFT", parent, x, y)
    box:SetAutoFocus(false)
    if multi then box:SetMultiLine(true) end
    box:SetFontObject("ChatFontNormal")
    box:SetTextInsets(inset, inset, multi and 6 or 2, multi and 6 or 2)
    PaintBackdrop(box, PALETTE.inputBg, PALETTE.stoneBorder)
    return box
  end

  local function onEditTextChanged()
    if suppressEdit then return end
    maxFlash = nil
    local text = readEditText()
    if text:find("[\r\n]") then
      setEditText(text:gsub("[\r\n]+", " "))
    else
      captureCursor()
    end
    flushActiveDraft()
    refreshEditorVisuals()
  end

  local function onEditEnterPressed(self)
    flushActiveDraft()
    self._osEsc = true
    self:ClearFocus()
    self._osEsc = nil
    refreshEditorVisuals()
  end

  local function onEditFocusLost(self)
    if self._osEsc then
      self._osEsc = nil
      return
    end
    if readEditText() ~= knownBoxText then captureCursor() end
    flushActiveDraft()
    refreshEditorVisuals()
  end

  local function onEditEscapePressed(self)
    self._osEsc = true
    self:ClearFocus()
    self._osEsc = nil
    if modal._drafts then
      local spec = TYPE_BY_ID[modal._activeId or "ad"] or TYPES[1]
      local saved = readSavedText(spec)
      modal._drafts[spec[1]] = saved
      maxFlash = nil
      setEditText(saved)
      refreshEditorVisuals()
    end
  end

  local function onChipClick(self)
    insertTokenChip(self._tok)
  end

  local function onChipMouseDown()
    if modal and hasFocusSafe(modal.editBox) then captureCursor() end
  end

  local function onTipMinusClick()
    flushTipPctInput()
    setDraftTipPct(modal._draftTipPct - 5)
  end

  local function onTipPlusClick()
    flushTipPctInput()
    setDraftTipPct(modal._draftTipPct + 5)
  end

  local function onTipFocusGained()
    if modal._draftTipPct ~= nil then focusedTipPct = modal._draftTipPct end
  end

  local function onTipTextChanged(self)
    if suppressTip then return end
    local parsed = parseTipPctInput(self:GetText())
    if parsed ~= nil then
      modal._draftTipPct = parsed
      refreshEditorVisuals()
    end
  end

  local function onTipEnterPressed(self)
    flushTipPctInput()
    self._osEsc = true
    self:ClearFocus()
    self._osEsc = nil
    refreshEditorVisuals()
  end

  local function onTipFocusLost(self)
    if self._osEsc then
      self._osEsc = nil
      return
    end
    flushTipPctInput()
    refreshEditorVisuals()
  end

  local function onTipEscapePressed(self)
    self._osEsc = true
    self:ClearFocus()
    self._osEsc = nil
    local revert = focusedTipPct ~= nil and focusedTipPct or readSavedTipPct()
    modal._draftTipPct = revert
    setTipBoxValue(revert)
    refreshEditorVisuals()
  end

  local function onSaveClick()
    if not modal._drafts then initDrafts() end
    flushActiveDraft()
    -- Flush un-blurred tip threshold input before writing DB.
    if modal._activeId == "tipThanks" then flushTipPctInput() end
    blurInputsSafely()
    EnsureDB()
    local drafts = modal._drafts
    for idx = 1, #TYPES do
      local spec = TYPES[idx]
      local clean = Sanitize(drafts[spec[1]], spec[4])
      if clean == "" and spec[5] == 1 then clean = getDefaultText(spec) end
      local targetTbl = spec[6] == 1 and OS.db.rider or getDriverDb()
      targetTbl[spec[3]] = clean
      drafts[spec[1]] = clean
      savedSnapshot[spec[1]] = clean
    end
    local tipPct = OS.ClampTipPct(modal._draftTipPct)
    getDriverDb().tipThresholdPct = tipPct
    modal._draftTipPct = tipPct
    savedTipPct = tipPct
    focusedTipPct = tipPct
    local tipOn = modal._draftTipOn ~= false
    getDriverDb().tipThanksEnabled = tipOn
    modal._draftTipOn = tipOn
    modal._savedTipOn = tipOn
    local invOn = modal._draftInvOn == true
    getDriverDb().inviteWhisperEnabled = invOn
    modal._draftInvOn = invOn
    modal._savedInvOn = invOn
    local adChan = (modal._draftAdChan == "general") and "general" or "services"
    getDriverDb().adChannel = adChan
    modal._draftAdChan = adChan
    modal._savedAdChan = adChan
    maxFlash = nil
    setEditText(drafts[modal._activeId or "ad"] or "")
    setTipBoxValue(tipPct)
    updatePostAdButtons()
    UI.SyncCastButton()
    if UI.activeTab == "drive" then UI.RefreshDrive() end
    UI.RefreshSettings()
    refreshEditorVisuals()
    Print("Custom messages saved.")
  end

  local function onResetMsgClick()
    if not modal._drafts then initDrafts() end
    blurInputsSafely()
    -- Keep tip threshold decoupled when resetting only the active message draft.
    if modal._activeId == "tipThanks" then setTipBoxValue(modal._draftTipPct) end
    local spec = TYPE_BY_ID[modal._activeId or "ad"] or TYPES[1]
    local def = getDefaultText(spec)
    modal._drafts[spec[1]] = def
    maxFlash = nil
    setEditText(def)
    refreshEditorVisuals()
    Print("Reset " .. spec[2] .. " draft to default.")
  end

  local function onResetAllClick()
    if not modal._drafts then initDrafts() end
    blurInputsSafely()
    local drafts = modal._drafts
    for idx = 1, #TYPES do
      local spec = TYPES[idx]
      drafts[spec[1]] = getDefaultText(spec)
    end
    modal._draftTipPct = 20
    modal._draftTipOn = true
    modal._draftInvOn = false
    modal._draftAdChan = "services"
    focusedTipPct = 20
    maxFlash = nil
    setEditText(drafts[modal._activeId or "ad"] or "")
    setTipBoxValue(20)
    refreshEditorVisuals()
    Print("Reset all message drafts to defaults.")
  end

  local function onCloseClick()
    discardDrafts()
    setShown(modal)
  end

  local function selectTypePublic(id)
    selectType(id)
  end

  local function wireEditorBox(editorCard)
    local editBox = makeMsgInput(editorCard, 392, 86, 12, -42, 6, true)
    editBox:SetScript("OnCursorChanged", captureCursor)
    editBox:SetScript("OnTextChanged", onEditTextChanged)
    editBox:SetScript("OnEnterPressed", onEditEnterPressed)
    editBox:SetScript("OnEditFocusLost", onEditFocusLost)
    editBox:SetScript("OnEscapePressed", onEditEscapePressed)

    modal.editBox = editBox
    modal.chipsLabel = makeClip(editorCard, "Insert Placeholder (1-click):", "GameFontDisableSmall", 12, -134, nil, nil, -12)
    modal.chipBtns = {}
    for idx = 1, 6 do
      local chip = anchor(
        makeBtn(editorCard, "", 94, 21, onChipClick, "default"),
        "TOPLEFT", editorCard, 12 + ((idx - 1) % 4) * 99, idx <= 4 and -150 or -175
      )
      if chip.HookScript then chip:HookScript("OnMouseDown", onChipMouseDown) end
      chip:Hide()
      modal.chipBtns[idx] = chip
    end
  end

  local function wireTipCard(editorCard)
    local tipCard = makeCard(editorCard, 392, 58, 12, -202, PALETTE.cardSubBg, PALETTE.goldBorder)
    makeClip(tipCard, "Tip Threshold:", "GameFontHighlightSmall", 10, -10, nil, nil, -220)
    modal.tipMinusBtn = anchor(
      makeBtn(tipCard, "-5%", 38, 20, onTipMinusClick, "default", "-5%", "Decrease by 5%."),
      "TOPLEFT", tipCard, 178, -6
    )

    local tipPctBox = makeMsgInput(tipCard, 44, 20, 222, -6, 4)
    tipPctBox:SetScript("OnEditFocusGained", onTipFocusGained)
    tipPctBox:SetScript("OnTextChanged", onTipTextChanged)
    tipPctBox:SetScript("OnEnterPressed", onTipEnterPressed)
    tipPctBox:SetScript("OnEditFocusLost", onTipFocusLost)
    tipPctBox:SetScript("OnEscapePressed", onTipEscapePressed)
    modal.tipPctBox = tipPctBox

    modal.tipPctUnit = makeClip(tipCard, "%", "GameFontHighlightSmall", 269, -10, nil, nil, -108)
    modal.tipPlusBtn = anchor(
      makeBtn(tipCard, "+5%", 38, 20, onTipPlusClick, "default", "+5%", "Increase by 5%."),
      "TOPLEFT", tipCard, 288, -6
    )
    makeClip(tipCard, "5-500%", "GameFontDisableSmall", 332, -10, nil, nil, -8)
    makeClip(tipCard, "Presets:", "GameFontDisableSmall", 10, -36, nil, nil, -326)
    modal.tipPresetBtns = {}
    for idx = 1, 5 do
      local pct = TIP_PRESETS[idx]
      local label = pct .. "%"
      local tipBody = "Set tip threshold to " .. pct .. "%."
      modal.tipPresetBtns[idx] = anchor(
        makeBtn(tipCard, label, PRESET_W[idx], 20, function() setDraftTipPct(pct) end, "subtle", label, tipBody),
        "TOPLEFT", tipCard, PRESET_X[idx], -32
      )
    end
    tipCard:Hide()
    modal.tipCard = tipCard
  end

  local function wireAdChannelCard(editorCard)
    local adCard = makeCard(editorCard, 392, 58, 12, -202, PALETTE.cardSubBg, PALETTE.stoneBorder)
    makeClip(adCard, "Post Ad Channel:", "GameFontHighlightSmall", 10, -10, nil, nil, -230)
    modal.adServicesBtn = anchor(
      makeBtn(adCard, "Services", 102, 20, function()
        modal._draftAdChan = "services"
        refreshEditorVisuals()
      end, "primary", "Post Ad in Services", "Send Post Ad to /Services (cooldown enforced)."),
      "TOPLEFT", adCard, 174, -6
    )
    modal.adGeneralBtn = anchor(
      makeBtn(adCard, "General", 102, 20, function()
        modal._draftAdChan = "general"
        refreshEditorVisuals()
      end, "subtle", "Post Ad in General", "Send Post Ad to /General (10m cooldown & 60s cross-channel gap)."),
      "TOPLEFT", adCard, 282, -6
    )
    makeClip(adCard, "Default: /Services. /General enforces a 10m cooldown & 60s gap.", "GameFontDisableSmall", 10, -36, nil, nil, -10)
    adCard:Hide()
    modal.adChannelCard = adCard
  end

  local function wireFooterBtns()
    modal.saveBtn = anchor(
      makeBtn(modal, "Save", 144, 26, onSaveClick, "primary", "Save", "Save all messages, Post Ad channel, and tip threshold."),
      "BOTTOMLEFT", modal, 14, 12
    )
    modal.resetMsgBtn = anchorRel(
      makeBtn(modal, "Reset Message", 144, 26, onResetMsgClick, "subtle", "Reset Message", "Reset active message draft to default."),
      "LEFT", modal.saveBtn, "RIGHT", 8, 0
    )
    modal.resetBtn = anchorRel(
      makeBtn(modal, "Reset All", 144, 26, onResetAllClick, "subtle", "Reset All", "Reset all 7 drafts, Post Ad channel, and tip % to defaults."),
      "LEFT", modal.resetMsgBtn, "RIGHT", 8, 0
    )
    modal.closeBtn = anchor(
      makeBtn(modal, "Close", 152, 26, onCloseClick, "default", "Close", "Discard unsaved changes and close."),
      "BOTTOMRIGHT", modal, -14, 12
    )
    hookOnHide(modal, discardDrafts)
    modal.SelectMessageType = selectTypePublic
  end

  function UI.ToggleMessagesModal()
    if not modal then
      if not isFunc(CreateFrame) then return end
      modal = createModalFrame("OpenSummonMessagesModal", 640, 510)
      addSpecialFrame("OpenSummonMessagesModal")
      modal.titleText = makeClip(modal, "|cfff8fafcCustom Messages|r", "GameFontNormalLarge", 14, -12, nil, nil, -14)
      modal.subText = makeClip(
        modal,
        "|cff94a3b8Select a message type on the left to customize templates, chips & tips.|r",
        "GameFontDisableSmall", 14, -32, nil, nil, -14
      )

      local menuCard = makeCard(modal, 188, 414, 14, -52)
      local editorCard = makeCard(modal, 416, 414, 210, -52)
      modal.menuCard = menuCard
      modal.editorCard = editorCard
      modal.cards = { menuCard, editorCard }
      modal.menuBtns = {}
      makeClip(menuCard, "|cffc084fcMessage Types|r", "GameFontNormalSmall", 10, -8, nil, nil, -10)

      for idx = 1, #TYPES do
        local spec = TYPES[idx]
        local btn = CreateFrame("Button", nil, menuCard, "BackdropTemplate")
        btn:SetSize(168, 50)
        anchor(btn, "TOPLEFT", menuCard, 10, -24 - (idx - 1) * 55)
        UITheme.ApplyCard(btn, false)
        btn._osSel = false
        btn.msgId = spec[1]
        btn.text = makeClip(btn, "", "GameFontHighlightSmall", 8, -8, nil, nil, -8)
        btn.meta = makeClip(btn, "", "GameFontDisableSmall", 8, -26, nil, nil, -8)
        btn:SetScript("OnClick", function() selectType(spec[1]) end)
        attachTooltip(btn, spec[2], spec[7])
        modal.menuBtns[idx] = btn
      end

      modal.editorTitle = makeClip(editorCard, "", "GameFontNormal", 12, -10, nil, nil, -172)
      modal.charCount = makeClip(editorCard, "", "GameFontDisableSmall", 286, -11, nil, nil, -12)
      modal.charCount:SetJustifyH("RIGHT")
      modal.typeToggleBtn = anchor(
        makeBtn(editorCard, "OFF", 54, 18, function()
          if not modal._drafts then initDrafts() end
          if modal._activeId == "invite" then
            modal._draftInvOn = not (modal._draftInvOn == true)
          elseif modal._activeId == "tipThanks" then
            modal._draftTipOn = (modal._draftTipOn == false)
          end
          refreshEditorVisuals()
        end, "subtle", "Toggle Message", "Enable or disable this message."),
        "TOPRIGHT", editorCard, -12, -7
      )
      modal.typeToggleBtn:Hide()
      modal.editorWhen = makeClip(editorCard, "", "GameFontDisableSmall", 12, -26, nil, nil, -12)

      wireEditorBox(editorCard)
      wireTipCard(editorCard)
      wireAdChannelCard(editorCard)

      local previewCard = makeCard(editorCard, 392, 200, 12, -202, PALETTE.cardSubBg, PALETTE.stoneBorder)
      modal.previewHdr = makeClip(previewCard, "|cffc084fcLive Preview|r", "GameFontNormalSmall", 10, -8, nil, nil, -260)
      modal.previewSample = makeClip(previewCard, "", "GameFontDisableSmall", 138, -8, nil, nil, -10)
      modal.previewSample:SetJustifyH("RIGHT")
      local previewBubble = makeCard(previewCard, 372, 138, 10, -26, PALETTE.inputBg, PALETTE.btnBorder)
      modal.previewText = makeClip(previewBubble, "", "GameFontHighlightSmall", 10, -8, nil, nil, -10, true)
      modal.previewNote = makeClip(previewCard, "", "GameFontDisableSmall", 10, -170, nil, nil, -10)
      modal.previewCard = previewCard
      modal.previewBubble = previewBubble
      previewIsTip = false

      wireFooterBtns()
      modal:Hide()
      UI.messagesModal = modal
    end

    if modal:IsShown() then
      modal:Hide()
    else
      initDrafts()
      selectType(modal._activeId or "ad", true)
      modal:Show()
    end
  end
end)()

-- ==== Competition Prices Modal ====

local syncCompRefreshBtn
;(function()
  local modal
  local priceBuf, driverBuf = {}, {}

  local function formatFreePrice(copper)
    return copper <= 0 and "FREE" or FormatMoney(copper)
  end

  syncCompRefreshBtn = function()
    if not modal or not modal.refreshBtn then return end
    local cd = AdapterHost.PingCooldownRemaining and AdapterHost.PingCooldownRemaining() or 0
    local txt = cd > 0 and ("Refresh " .. cd .. "s") or "Refresh"
    if modal.refreshBtn._osLastTxt ~= txt then
      modal.refreshBtn._osLastTxt = txt
      modal.refreshBtn.text:SetText(txt)
    end
  end

  function UI.RefreshCompetitionModal()
    if not modal then return end
    EnsureDB()
    syncCompRefreshBtn()

    local ddb = getDriverDb() or EMPTY
    local shift = (Driver and Driver.state ~= "closed" and isFunc(Driver.GetShift)) and Driver.GetShift() or nil
    local rawDest = shift and shift.dest or ddb.dest
    local dest = (not IsSecret(rawDest) and type(rawDest) == "string") and Sanitize(rawDest, 40) or ""
    if dest == "" then dest = "Orgrimmar" end

    local wlOn = ddb.warlockEnabled ~= false and OS.IsQuickRideEligible()
    local mageOn = ddb.mageScrollEnabled == true
    local mageOnly = not wlOn and mageOn
    local filterMode = UI.compFilterMode == "all" and "all" or "dest"
    if modal._lf ~= filterMode then
      modal._lf = filterMode
      ApplyButtonStyle(modal.destFilterBtn, filterMode == "dest" and "tabActive" or "default")
      ApplyButtonStyle(modal.allFilterBtn, filterMode == "all" and "tabActive" or "default")
    end

    local rawDrivers = AdapterHost.GetDrivers(filterMode == "all" and "" or dest, false, mageOnly and "mage" or true) or EMPTY
    local count = 0
    for idx = 1, #rawDrivers do
      local drv = rawDrivers[idx]
      if isTable(drv) and not IsSecret(drv) then
        local selfCheck = Str(drv.rawName, "")
        if selfCheck == "" then selfCheck = Str(drv.name, "") end
        if selfCheck == "" then selfCheck = Str(drv.key, "") end
        if not OS.IsSelf(selfCheck) then
          count = count + 1
          driverBuf[count] = drv
        end
      end
    end
    for idx = count + 1, #driverBuf do driverBuf[idx] = nil end

    local mySumPrice = max(0, floor(Num(shift and shift.price or ddb.price, 0)))
    local myMagePrice = max(0, floor(Num(shift and shift.magePrice or ddb.mageScrollPrice, 0)))
    local myPrice = mageOnly and myMagePrice or (wlOn and mySumPrice or (mageOn and myMagePrice or 0))
    local hasMyPrice = mageOnly or wlOn or mageOn

    local openCount, cheaperCount = 0, 0
    for idx = 1, count do
      local drv = driverBuf[idx]
      local state = Str(drv.state, "")
      local seats = OS.OptNum(drv.seats)
      if state == "open" and (seats == nil or seats > 0) then
        local listedPrice
        if mageOnly then
          if drv.mageScroll == true then
            listedPrice = max(0, floor(Num(drv.magePrice, 0)))
          end
        elseif drv.warlockOpen ~= false then
          local p = max(0, floor(Num(drv.price, 0)))
          if p > 0 or (p == 0 and not drv.readOnly and (drv.quickRide == true or Str(drv.adapterId, "") == "wyft")) then
            listedPrice = p
          end
        end
        if listedPrice ~= nil then
          openCount = openCount + 1
          priceBuf[openCount] = listedPrice
          if hasMyPrice and myPrice > 0 and listedPrice < myPrice then
            cheaperCount = cheaperCount + 1
          end
        end
      end
    end
    for idx = openCount + 1, #priceBuf do priceBuf[idx] = nil end
    if openCount > 1 then table.sort(priceBuf) end

    local shiftBadge = (Driver and Driver.state == "open") and "|cff34d399OPEN|r"
      or ((Driver and Driver.state == "paused") and "|cfffbbf24PAUSED|r" or "|cff94a3b8SETUP|r")
    modal.yourPriceText:SetText(
      "You (" .. shiftBadge .. "): |cfff8fafc" .. TruncUtf8(dest, 16) .. "|r · SUM "
        .. (wlOn and ("|cfffef08a" .. FormatMoney(mySumPrice, ddb.acceptQuickRides == true and "Free" or nil) .. "|r") or "|cff94a3b8OFF|r")
        .. (mageOn and (" · MSS |cff38bdf8" .. formatFreePrice(myMagePrice) .. "|r") or "")
    )

    if count == 0 then
      modal.marketText:SetText("Market (0 open / 0): No competing drivers found.")
    elseif openCount == 0 then
      modal.marketText:SetText("Market (0 open / " .. count .. "): No priced open listings.")
    else
      local low = priceBuf[1]
      local high = priceBuf[openCount]
      local med = openCount % 2 == 1
        and priceBuf[(openCount + 1) / 2]
        or floor((priceBuf[openCount / 2] + priceBuf[openCount / 2 + 1]) / 2)
      modal.marketText:SetText(
        "Market (" .. openCount .. " open / " .. count .. "): Low " .. formatFreePrice(low)
          .. " · Med " .. formatFreePrice(med) .. " · High " .. formatFreePrice(high)
          .. ((hasMyPrice and myPrice > 0)
            and (cheaperCount == 0 and " · |cff34d399Lowest|r" or (" · |cfffbbf24" .. cheaperCount .. " cheaper|r"))
            or "")
      )
    end

    modal.countLabel:SetText(count .. (count == 1 and " driver" or " drivers") .. " · " .. openCount .. " open")
    UI.compScrollOffset = min(max(0, UI.compScrollOffset or 0), max(0, count - 8))
    local rowWidth = (modal.compScroll and modal.compScroll:Update(UI.compScrollOffset, 8, count)) and 420 or 432
    setShown(modal.listFrame, count > 0)
    setShown(modal.emptyLabel, count == 0)
    if count == 0 then
      modal.emptyLabel:SetText(
        filterMode == "dest"
          and ("No other drivers heard for " .. TruncUtf8(dest, 24) .. ". Click All or Refresh.")
          or "No other drivers heard yet. Click Refresh."
      )
    end

    for idx = 1, 8 do
      local row, drv = modal.rows[idx], driverBuf[UI.compScrollOffset + idx]
      if drv then
        if row._lw ~= rowWidth then
          row._lw = rowWidth
          row:SetWidth(rowWidth)
        end
        row.driver = drv
        local name = Sanitize(Str(drv.name, ""), 32)
        if name == "" then name = Sanitize(Str(drv.key, "?"), 32) end
        local drvDest = Sanitize(Str(drv.dest, ""), 32)
        local st = Str(drv.state, "?")
        local seats = OS.OptNum(drv.seats)
        local qLen = max(0, floor(Num(drv.queue, 0)))
        local sumPrice = max(0, floor(Num(drv.price, 0)))
        local magePrice = max(0, floor(Num(drv.magePrice, 0)))

        local priceTxt
        if mageOnly or (drv.warlockOpen == false and drv.mageScroll == true) then
          priceTxt = "|cff38bdf8MSS|r " .. formatFreePrice(magePrice)
        else
          local freeLbl = (drv.quickRide == true or (not drv.readOnly and Str(drv.adapterId, "") == "wyft")) and "Free" or nil
          priceTxt = FormatMoney(sumPrice, freeLbl)
            .. (drv.quickRide == true and " |cfffbbf24QR|r" or "")
            .. (drv.mageScroll == true and " |cff38bdf8+M|r" or "")
        end

        local statusTxt
        if st == "open" and seats ~= nil and seats <= 0 then
          statusTxt = "|cfffb7185FULL|r"
        elseif st == "open" then
          statusTxt = "|cff34d399open|r"
        elseif st == "busy" then
          statusTxt = "|cfff59e0bbusy|r"
        elseif st == "paused" then
          statusTxt = "|cfffb7185paus|r"
        else
          statusTxt = "|cff94a3b8" .. st .. "|r"
        end

        row.nameTxt:SetText(TruncUtf8(name, 15))
        row.destTxt:SetText(TruncUtf8(drvDest, 15))
        row.priceTxt:SetText(priceTxt)
        row.metaTxt:SetText(statusTxt .. " Q:" .. qLen .. " " .. formatAdapterBadges(drv))
        setShown(row, true)
      elseif row.driver ~= nil or row:IsShown() then
        row.driver = nil
        row.nameTxt:SetText("")
        row.destTxt:SetText("")
        row.priceTxt:SetText("")
        row.metaTxt:SetText("")
        setShown(row, false)
      end
    end

    if count > 8 then
      modal.moreLabel:SetText(
        "Showing " .. (UI.compScrollOffset + 1) .. "-" .. min(count, UI.compScrollOffset + 8) .. " of " .. count .. " (scroll wheel)"
      )
      setShown(modal.moreLabel, true)
    elseif modal.moreLabel:IsShown() then
      modal.moreLabel:SetText("")
      setShown(modal.moreLabel, false)
    end
  end

  function UI.ToggleCompetitionModal()
    if not modal then
      if not isFunc(CreateFrame) then return end
      modal = createModalFrame("OpenSummonCompetitionModal", 460, 444)
      addSpecialFrame("OpenSummonCompetitionModal")
      modal.titleText = makeClip(modal, "|cfff8fafcCompetition Prices|r", "GameFontNormalLarge", 14, -12, nil, nil, -14)
      modal.subText = makeClip(modal, "|cff94a3b8Live network listings (excludes you)|r", "GameFontDisableSmall", 14, -32, nil, nil, -14)

      local summaryCard = makeCard(modal, 432, 46, 14, -50, PALETTE.bannerBg, PALETTE.voidPurpleLight)
      modal.yourPriceText = makeClip(summaryCard, "", "GameFontHighlightSmall", 10, -7, nil, nil, -10)
      modal.marketText = makeClip(summaryCard, "", "GameFontDisableSmall", 10, -26, nil, nil, -10)
      modal.summaryCard = summaryCard

      modal.destFilterBtn = anchor(
        makeBtn(modal, "My Destination", 148, 22, function()
          UI.compFilterMode = "dest"
          UI.compScrollOffset = 0
          UI.RefreshCompetitionModal()
        end, "default", "My Destination", "Filter to your shift destination."),
        "TOPLEFT", modal, 14, -102
      )
      modal.allFilterBtn = anchorRel(
        makeBtn(modal, "All", 84, 22, function()
          UI.compFilterMode = "all"
          UI.compScrollOffset = 0
          UI.RefreshCompetitionModal()
        end, "default", "All Destinations", "Show all destinations."),
        "LEFT", modal.destFilterBtn, "RIGHT", 4, 0
      )
      modal.countLabel = makeClip(modal, "", "GameFontDisableSmall", 258, -107, nil, nil, -14)
      modal.countLabel:SetJustifyH("RIGHT")

      modal.hdrDriver = makeClip(modal, "Driver", "GameFontDisableSmall", 22, -130, nil, nil, -330)
      modal.hdrDest = makeClip(modal, "Destination", "GameFontDisableSmall", 134, -130, nil, nil, -226)
      modal.hdrPrice = makeClip(modal, "Price", "GameFontDisableSmall", 238, -130, nil, nil, -132)
      modal.hdrStatus = makeClip(modal, "Status", "GameFontDisableSmall", 332, -130, nil, nil, -22)
      modal.hdrStatus:SetJustifyH("RIGHT")

      local listFrame = CreateFrame("Frame", nil, modal)
      listFrame:SetSize(432, 240)
      anchor(listFrame, "TOPLEFT", modal, 14, -146)
      if listFrame.EnableMouseWheel then
        listFrame:EnableMouseWheel(true)
        listFrame:SetScript("OnMouseWheel", function(_, delta)
          UI.compScrollOffset = max(0, (UI.compScrollOffset or 0) - (delta or 0))
          UI.RefreshCompetitionModal()
        end)
      end
      modal.compScroll = anchor(
        UITheme.CreateScrollbar(listFrame, 8, 237, function(off)
          UI.compScrollOffset = off
          UI.RefreshCompetitionModal()
        end),
        "TOPRIGHT", listFrame, 0, 0
      )
      modal.listFrame = listFrame
      modal.rows = {}

      local function rowTipTitle(row)
        local drv = row.driver
        return drv and (Sanitize(Str(drv.name, "?"), 32) .. " — " .. Sanitize(Str(drv.dest, ""), 32)) or ""
      end

      local function rowTipBody(row)
        local drv = row.driver
        if not drv then return "" end
        local sumPrice = max(0, floor(Num(drv.price, 0)))
        local magePrice = max(0, floor(Num(drv.magePrice, 0)))
        local seats = OS.OptNum(drv.seats)
        local note = Sanitize(Str(drv.note, ""), 64)
        local freeLbl = (drv.quickRide == true or (not drv.readOnly and Str(drv.adapterId, "") == "wyft")) and "Free" or nil
        return "SUM: " .. (drv.warlockOpen == false and "OFF" or FormatMoney(sumPrice, freeLbl))
          .. (drv.mageScroll == true and (" · MageSS: " .. formatFreePrice(magePrice)) or "")
          .. " · " .. Str(drv.state, "?")
          .. " · Seats: " .. (seats ~= nil and tostring(floor(seats)) or "?")
          .. " · Q:" .. max(0, floor(Num(drv.queue, 0)))
          .. " · " .. formatAdapterBadges(drv)
          .. " · " .. max(0, floor(OS.Now() - Num(drv.ts, OS.Now()))) .. "s ago"
          .. (note ~= "" and ("\nNote: " .. note) or "")
      end

      for idx = 1, 8 do
        -- Competition rows are strictly read-only frames (tooltips only, no booking clicks).
        local row = CreateFrame("Frame", nil, listFrame, "BackdropTemplate")
        row:SetSize(432, 27)
        anchor(row, "TOPLEFT", listFrame, 0, -(idx - 1) * 30)
        UITheme.ApplyCard(row, false)
        row._lw = 432
        row:EnableMouse(true)
        attachTooltip(row, rowTipTitle, rowTipBody)
        row.nameTxt = makeClip(row, "", "GameFontHighlightSmall", 8, nil, row, "LEFT", 116)
        row.destTxt = makeClip(row, "", "GameFontHighlightSmall", 120, nil, row, "LEFT", 220)
        row.priceTxt = makeClip(row, "", "GameFontHighlightSmall", 224, nil, row, "LEFT", 314)
        row.metaTxt = makeClip(row, "", "GameFontHighlightSmall", 318, nil, nil, nil, -8)
        row.metaTxt:SetJustifyH("RIGHT")
        row:Hide()
        modal.rows[idx] = row
      end

      modal.emptyLabel = makeClip(modal, "", "GameFontDisableSmall", 24, -172, nil, nil, -24)
      modal.emptyLabel:Hide()
      modal.moreLabel = makeClip(modal, "", "GameFontDisableSmall", 14, -390, nil, nil, -14)
      modal.refreshBtn = anchor(
        makeBtn(modal, "Refresh", 212, 26, function()
          local sent, cd = AdapterHost.PingAll()
          if sent > 0 then
            Print("Refreshed active networks for competition prices.")
          elseif cd and cd > 0 then
            Print("Refresh cooldown: " .. cd .. "s.")
          end
          UI.RefreshCompetitionModal()
        end, "primary", "Refresh Networks", "Ping active summon networks (20s cooldown)."),
        "BOTTOMLEFT", modal, 14, 12
      )
      modal.closeBtn = anchor(
        makeBtn(modal, "Close", 212, 26, function() setShown(modal) end, "default", "Close", "Close competition prices."),
        "BOTTOMRIGHT", modal, -14, 12
      )
      modal:Hide()
      UI.compModal = modal
    end

    if modal:IsShown() then
      modal:Hide()
    else
      UI.compScrollOffset = 0
      UI.RefreshCompetitionModal()
      modal:Show()
    end
  end
end)()

-- ==== Stats Import & Reset Modals ====

;(function()
  local modal
  local IMPORT_PERIODS = {
    { "All Time", "all" },
    { "30 Days", "d30" },
    { "7 Days", "d7" },
    { "Today", "today" },
  }

  local function formatSummary(entry)
    return floor(Num(entry and entry.r, 0)) .. " rides · "
      .. FormatMoney(entry and entry.g, "0c") .. " · " .. formatDurationHM(entry and entry.s)
  end

  local function makeStepPane(parent)
    local pane = CreateFrame("Frame", nil, parent)
    pane:SetSize(420, 234)
    anchor(pane, "TOPLEFT", parent, 0, -52)
    return pane
  end

  local function makeStepBtn(parent, label, w, onClick, style, pt, x, rel, relPt)
    local btn = makeBtn(parent, label, w, 26, onClick, style)
    return rel and anchorRel(btn, pt, rel, relPt, x, 0) or anchor(btn, pt, parent, x, 12)
  end

  local function refreshImport()
    if not modal then return end
    local step = modal.step or 1
    local sources = isFunc(OS.ListImportSources) and OS.ListImportSources() or EMPTY
    setShown(modal.step1, step == 1)
    setShown(modal.step2, step == 2)
    setShown(modal.step3, step == 3)

    if step == 1 then
      modal.subText:SetText("|cff94a3b8Select a connection.|r")
      for idx = 1, 2 do
        local card = modal.cards[idx]
        local src = sources[idx] or { source = idx == 1 and "wuber" or "wyft", label = idx == 1 and "Wuber" or "Wyft" }
        local btn, found = card.btn, (src.found == true)
        btn.src = src.source
        card.head:SetText(src.label .. (src.alreadyImported and " |cff34d399(Imported)|r" or ""))
        card.meta:SetText(found and formatSummary(src.all) or (src.loaded and "No stats" or ("Enable " .. src.label .. " & /reload")))
        btn.text:SetText(found and "Select" or "No data")
        btn:SetEnabled(found)
        ApplyButtonStyle(btn, found and "primary" or "subtle")
        btn._osTipTitle = src.label
        btn._osTipBody = found and ("Import from " .. src.label) or ("Enable " .. src.label .. ", /reload, import.")
      end
    elseif step == 2 then
      local preview = isFunc(OS.ScanImportStats) and OS.ScanImportStats(modal.sel) or nil
      if not preview or not preview.found then
        modal.step = 1
        refreshImport()
        return
      end
      modal.subText:SetText("|cff94a3b8Review before importing.|r")
      modal.pHead:SetText("|cffc084fc" .. preview.label .. " — Preview|r")
      for idx = 1, 4 do
        local p = IMPORT_PERIODS[idx]
        modal.pRows[idx]:SetText(p[1] .. ": " .. formatSummary(preview[p[2]]))
      end
      modal.pNote:SetText(
        preview.alreadyImported
          and ("|cfffbbf24Replaces previous " .. preview.label .. " import (live stats untouched).|r")
          or ""
      )
      setShown(modal.pNote, preview.alreadyImported == true)
      modal.confirmText:SetText("Do you want to import these statistics from " .. preview.label .. " in OpenSummon?")
    elseif step == 3 then
      local done = modal.doneRes or EMPTY
      local label = Str(done.label, "addon")
      modal.subText:SetText("|cff34d399Import complete.|r")
      modal.dHead:SetText("|cff34d399Imported from " .. label .. "!|r")
      modal.dSummary:SetText("All Time: " .. formatSummary(done.all))
      modal.dHint:SetText("Merged under " .. (done.source == "wyft" and "|cff2dd4bf[WY]|r " or "|cffa855f7[W]|r ") .. label .. ".")
    end
  end
  UI.RefreshImportModal = refreshImport

  function UI.ToggleImportModal()
    if not modal then
      if not isFunc(CreateFrame) then return end
      modal = createModalFrame("OpenSummonImportModal", 420, 286)
      modal.titleText = makeClip(modal, "|cfff8fafcImport Statistics|r", "GameFontNormalLarge", 14, -12, nil, nil, -14)
      modal.subText = makeClip(modal, "", "GameFontDisableSmall", 14, -32, nil, nil, -14)

      local step1 = makeStepPane(modal)
      modal.step1 = step1
      modal.cards = {}
      for idx = 1, 2 do
        local card = makeCard(step1, 392, 62, 14, -(idx - 1) * 70)
        card.btn = anchor(
          makeBtn(card, "Select", 80, 24, function(self)
            if self.src then
              modal.sel = self.src
              modal.step = 2
              refreshImport()
            end
          end, "primary"),
          "RIGHT", card, -10, 0
        )
        enableDisabledMotion(card.btn)
        card.head = makeClip(card, "", "GameFontNormal", 12, -12, card.btn, "LEFT", -8)
        card.meta = makeClip(card, "", "GameFontDisableSmall", 12, -34, card.btn, "LEFT", -8)
        modal.cards[idx] = card
      end
      makeClip(step1, "Re-importing replaces prior import (live stats stay).", "GameFontDisableSmall", 14, -142, nil, nil, -14, true)
      modal.refreshBtn = makeStepBtn(step1, "Refresh", 190, refreshImport, "default", "BOTTOMLEFT", 14)
      modal.closeBtn = makeStepBtn(step1, "Close", 190, function() setShown(modal) end, "default", "BOTTOMRIGHT", -14)

      local step2 = makeStepPane(modal)
      modal.step2 = step2
      modal.pRows = {}
      local previewCard = makeCard(step2, 392, 112, 14, 0)
      modal.pHead = makeClip(previewCard, "", "GameFontNormalSmall", 12, -8, nil, nil, -12)
      for idx = 1, 4 do
        modal.pRows[idx] = makeClip(previewCard, "", "GameFontHighlightSmall", 12, -28 - (idx - 1) * 16, nil, nil, -12)
      end
      modal.pNote = makeClip(previewCard, "", "GameFontDisableSmall", 12, -93, nil, nil, -12)
      modal.confirmText = makeClip(step2, "", "GameFontHighlight", 14, -120, nil, nil, -14, true)
      modal.yesBtn = makeStepBtn(step2, "Yes", 126, function()
        local ok, res
        if isFunc(OS.ApplyImportedStats) then ok, res = OS.ApplyImportedStats(modal.sel) end
        if ok then
          modal.doneRes = res
          modal.step = 3
          if isMainShown() and UI.activeTab == "drive" then UI.RefreshDrive() end
          Print("Imported from " .. Str(res.label, "addon") .. ".")
          refreshImport()
        else
          Print(res == "test_mode" and "[Test Mode] Disabled in Test Mode." or ("Import failed: " .. Str(res, "error")))
        end
      end, "primary", "BOTTOMLEFT", 14)
      modal.noBtn = makeStepBtn(step2, "No", 126, function() setShown(modal) end, "default", "LEFT", 7, modal.yesBtn, "RIGHT")
      modal.backBtn = makeStepBtn(step2, "Back", 126, function()
        modal.step = 1
        refreshImport()
      end, "subtle", "BOTTOMRIGHT", -14)

      local step3 = makeStepPane(modal)
      modal.step3 = step3
      local doneCard = makeCard(step3, 392, 132, 14, 0)
      modal.dHead = makeClip(doneCard, "", "GameFontNormalLarge", 12, -14, nil, nil, -12)
      modal.dSummary = makeClip(doneCard, "", "GameFontHighlight", 12, -46, nil, nil, -12)
      modal.dHint = makeClip(doneCard, "", "GameFontDisableSmall", 12, -76, nil, nil, -12, true)
      modal.anotherBtn = makeStepBtn(step3, "Import Another", 190, function()
        modal.step = 1
        refreshImport()
      end, "default", "BOTTOMLEFT", 14)
      modal.doneBtn = makeStepBtn(step3, "Done", 190, function() setShown(modal) end, "primary", "BOTTOMRIGHT", -14)

      setShown(modal)
      UI.importModal = modal
    end

    if modal:IsShown() then
      setShown(modal)
    else
      modal.step = 1
      modal.sel = nil
      modal.doneRes = nil
      refreshImport()
      modal:Show()
    end
  end
end)()

function UI.ToggleResetStatsModal()
  local modal = UI.resetStatsModal
  if not modal then
    if not isFunc(CreateFrame) then return end
    modal = createModalFrame("OpenSummonResetStatsModal", 340, 126)
    modal.titleText = makeClip(modal, "|cfff8fafcReset Statistics|r", "GameFontNormalLarge", 14, -12, nil, nil, -14)
    modal.promptText = makeClip(modal, "Are you sure you want to reset your statistics?", "GameFontHighlight", 14, -44, nil, nil, -14, true)
    modal.confirmBtn = anchor(
      makeBtn(modal, "Yes, reset", 150, 26, function()
        setShown(modal)
        if isFunc(OS.ResetDriverStats) then OS.ResetDriverStats() end
        if isMainShown() and UI.activeTab == "drive" then UI.RefreshDrive() end
      end, "danger", "Reset Statistics", "Clear local driver stats."),
      "BOTTOMLEFT", modal, 14, 12
    )
    modal.cancelBtn = anchor(
      makeBtn(modal, "Cancel", 150, 26, function() setShown(modal) end, "default", "Cancel", "Keep statistics."),
      "BOTTOMRIGHT", modal, -14, 12
    )
    setShown(modal)
    UI.resetStatsModal = modal
  end
  if modal:IsShown() then setShown(modal) else modal:Show() end
end

-- ==== Networks & Blocklist Tab Refreshers ====

function UI.RefreshNetworks()
  local panel = UI.panels and UI.panels.networks
  if not panel then return end
  EnsureDB()

  local function findAdapterFix(adapter, enabled, health)
    if not adapter or adapter.isStub then return nil end
    local label = Str(adapter.label or adapter.name, adapter.id)
    if not enabled then return { label = "Enable " .. label, kind = "enable_nets", target = adapter.id } end
    if isFunc(adapter.NeedsManualJoin) and adapter.NeedsManualJoin() then
      local chName = isFunc(adapter.ActiveChannelName) and adapter.ActiveChannelName() or ""
      local target = (type(chName) == "string" and chName ~= "") and chName
        or (adapter.id == "sumunion" and "SummonersUnion" or adapter.id)
      if OS.GetChannelIdByName(target) <= 0 then
        return { label = "Join " .. target, kind = "join", target = target }
      end
    end
    if health and isTable(health.rows) then
      local aidLow, lblLow = Str(adapter.id, ""):lower(), label:lower()
      for i = 1, #health.rows do
        local row = health.rows[i]
        if row and row.fix and row.level ~= "ok" then
          local rLbl = Str(row.label, ""):lower()
          local rTgt = Str(row.fix.target, ""):lower()
          if (row.adapterId and row.adapterId == adapter.id)
            or (aidLow ~= "" and (rLbl:find(aidLow, 1, true) or rTgt == aidLow))
            or (aidLow == "native" and (rLbl:find("opensummon", 1, true) or rLbl:find("opensum", 1, true)))
            or (lblLow ~= "" and rLbl:find(lblLow, 1, true)) then
            return row.fix
          end
        end
      end
    end
    return nil
  end

  local dbStats = OS.db.stats or EMPTY
  local adapters = AdapterHost.List()
  local health = getConnectionHealth()

  for idx = 1, 8 do
    local row, adapter = panel.rows[idx], adapters[idx]
    if adapter then
      local enabled = AdapterHost.IsEnabled(adapter.id)
      local st = isFunc(adapter.Stats) and adapter:Stats() or EMPTY
      local label = Str(adapter.label or adapter.name, adapter.id)
      local tag = (not adapter.isStub) and ADAPTER_TAGS[adapter.id] or nil
      row.title:SetText(label .. (tag and (" " .. tag) or "") .. "  " .. (enabled and "|cff34d399ON|r" or "|cff94a3b8OFF|r"))

      if adapter.isStub then
        row.meta:SetText(adapter.stubNote or "Stub")
      elseif adapter.id == "chat" then
        row.meta:SetText(
          "RX: " .. (st.rx or 0) .. "  Seen: " .. (st.seen or 0)
            .. "  Ads: " .. (dbStats.chatAdsSeen or 0)
            .. "  /Services: " .. (dbStats.servicesPosts or 0)
            .. ((Num(dbStats.generalPosts, 0) > 0) and ("  Gen: " .. floor(Num(dbStats.generalPosts, 0))) or "")
        )
      elseif adapter.id == "native" or adapter.id == "wuber" or adapter.id == "wyft" or adapter.id == "sumunion" then
        local facts = isFunc(adapter.ReachFacts) and adapter.ReachFacts() or nil
        local rawCh = (isFunc(adapter.ActiveChannelName) and adapter.ActiveChannelName()) or (facts and facts.channel) or ""
        local chName = (type(rawCh) == "string" and rawCh ~= "") and rawCh or (adapter.id == "sumunion" and "SummonersUnion" or nil)
        local needsManual = (isFunc(adapter.NeedsManualJoin) and adapter.NeedsManualJoin()) or (facts and facts.needsManualJoin) or false
        local isJoined = enabled and ((facts and facts.joined) or (chName and chName ~= "" and OS.GetChannelIdByName(chName) > 0))
        local chanSuffix = ""
        if enabled and chName and chName ~= "" then
          if facts and facts.channelCapHit then
            chanSuffix = "  |cfffb7185Channels full|r"
          elseif facts and facts.refusedReason then
            chanSuffix = "  |cfffb7185" .. OS.RefusalText(facts.refusedReason) .. "|r"
          elseif isJoined then
            chanSuffix = "  Ch: " .. chName
          elseif needsManual then
            chanSuffix = "  |cfff59e0bFix: /join " .. chName .. "|r"
          elseif OS.IsChannelDisabled(chName) then
            chanSuffix = "  |cfff59e0bDisabled slot|r"
          elseif facts and facts.loginDeferred then
            chanSuffix = "  |cfff59e0bJoining...|r"
          else
            chanSuffix = "  |cfff59e0bNot joined|r"
          end
        end
        local suNote = (adapter.id == "sumunion" and not (enabled and (needsManual or (facts and (facts.refusedReason or facts.channelCapHit)))))
          and (chanSuffix ~= "" and " · Passive; ignores flag sync" or "  Passive; ignores flag sync")
          or ""
        row.meta:SetText("RX:" .. (st.rx or 0) .. " TX:" .. (st.tx or 0) .. " Seen:" .. (st.seen or 0) .. chanSuffix .. suNote)
      else
        row.meta:SetText(
          "RX: " .. (st.rx or 0) .. "  TX: " .. (st.tx or 0) .. "  Seen: " .. (st.seen or 0) .. "  Dropped: " .. (st.dropped or 0)
        )
      end

      row.aid = adapter.id
      row.toggleBtn.adapterId = adapter.id
      row.toggleBtn.text:SetText(enabled and "Disable" or "Enable")
      row.toggleBtn._osTipBody = adapter.id == "sumunion"
        and "Enable or disable Summoners Union (Passive; ignores flag sync)."
        or "Enable or disable network adapter."

      local showCh = not adapter.isStub
      if showCh then
        row.chBtn.adapterId = adapter.id
        row.chBtn._osTipTitle = label .. " - Channels"
        row.chBtn:Show()
      else
        row.chBtn.adapterId = nil
        setShown(row.chBtn)
      end

      local fix = findAdapterFix(adapter, enabled, health)
      local rightInset = fix ~= nil and -188 or (showCh and -128 or -88)
      if row._lastRI ~= rightInset then
        row._lastRI = rightInset
        repoint(row.title, "TOPLEFT", row, 10, -8)
        anchor(row.title, "TOPRIGHT", row, rightInset, -8)
        repoint(row.meta, "TOPLEFT", row, 10, -27)
        anchor(row.meta, "TOPRIGHT", row, rightInset, -27)
      end
      if fix then
        row.fixBtn.fix = fix
        row.fixBtn._osTipTitle = Str(fix.label, "Fix Network")
        row.fixBtn._osTipBody = "Run one-click fix for " .. label .. "."
        row.fixBtn:Show()
      else
        row.fixBtn.fix = nil
        setShown(row.fixBtn)
      end
      row:Show()
    else
      row.aid = nil
      row.chBtn.adapterId = nil
      row.fixBtn.fix = nil
      setShown(row)
    end
  end
end

do
  local letDownBuf = {}

  function UI.RefreshBlocklist()
    local panel = UI.panels and UI.panels.blocklist
    if not panel then return end
    EnsureDB()
    local entries = Block.List()
    UI.blockScrollOffset = min(UI.blockScrollOffset, max(0, #entries - 9))

    local epoch = OS.Epoch()
    local count = 0
    local rawLetDown = OS.db.rider.letDown
    for name, ts in pairs((not IsSecret(rawLetDown) and isTable(rawLetDown)) and rawLetDown or EMPTY) do
      if OS.FairSort.IsLetDownActive(ts, epoch) then
        count = count + 1
        letDownBuf[count] = name
      end
    end
    for i = count + 1, #letDownBuf do letDownBuf[i] = nil end
    if count > 1 then table.sort(letDownBuf) end

    panel.letDownLabel:SetText(
      count > 0
        and ("Active let-downs (" .. count .. "): " .. tconcat(letDownBuf, ", ", 1, count))
        or "Active let-downs (24h local penalty): none."
    )
    setShown(panel.emptyLabel, #entries == 0)

    for idx = 1, 9 do
      local row, entry = panel.rows[idx], entries[UI.blockScrollOffset + idx]
      if entry then
        row.text:SetText(
          entry.name .. " |cffa855f7[" .. entry.role .. "]|r"
            .. ((entry.note and entry.note ~= "") and (" - " .. entry.note) or "")
        )
        row.unblockBtn.entryKey = entry.key
        row.unblockBtn.entryName = entry.name
        row:Show()
      else
        setShown(row)
      end
    end

    local remaining = #entries - (UI.blockScrollOffset + 9)
    panel.moreLabel:SetText(remaining > 0 and ("+" .. remaining .. " more blocked (scroll wheel)") or ("Total blocked: " .. #entries))
  end
end

local function syncSettingsTestModeBtn()
  local btn = UI.panels and UI.panels.settings and UI.panels.settings.testModeBtn
  if not btn then return end
  local on = IsTestMode()
  btn.text:SetText(on and "ON" or "OFF")
  ApplyButtonStyle(btn, on and "warn" or "subtle")
end

-- ==== Alert Sounds & Focus Audio Modal ====

local refreshSoundsIfShown, onSoundsCvarUpdate
;(function()
  local modal
  local CHANNELS = { "Master", "Dialog", "SFX" }
  local VOL_STEPS = { 0, 0.25, 0.5, 0.75, 1 }
  local EVENTS = { "Request", "Arrived", "Cancel" }

  local function clampVol(val, minVal)
    return max(minVal, min(1, floor(Num(val, 1) * 100 + 0.5) / 100))
  end

  local function formatPct(val)
    return floor(max(0, min(1, val)) * 100 + 0.5) .. "%"
  end

  local function nextVolStep(cur, startIdx)
    for i = startIdx, 5 do
      if VOL_STEPS[i] > cur + 0.005 then return VOL_STEPS[i] end
    end
    return VOL_STEPS[startIdx]
  end

  local function eventDbKey(idx)
    return "sound" .. (EVENTS[idx] and idx > 1 and EVENTS[idx] or "Preset")
  end

  local function setCvarToggleVisual(btn, val)
    if val == nil then
      btn.text:SetText("--")
      ApplyButtonStyle(btn, "subtle")
    else
      setToggleVisual(btn, val)
    end
  end

  local function refreshSounds()
    if not modal then return end
    EnsureDB()
    local ddb = getDriverDb()
    local activeEv = modal.activeEvent or 1
    setToggleVisual(modal.soundsBtn, ddb.sounds)
    setToggleVisual(modal.flashBtn, ddb.soundFlash ~= false)

    local chan = OS.NormalizeSoundChannel(ddb.soundChannel)
    local curPreset = Str(ddb[eventDbKey(activeEv)], "default"):lower()
    local matched
    for i = 1, 3 do
      local chBtn = modal.chanBtns[i]
      ApplyButtonStyle(chBtn, chBtn.channel == chan and "gold" or "subtle")
      ApplyButtonStyle(modal.eventBtns[i], i == activeEv and "primary" or "subtle")
    end
    for i = 1, #modal.presetBtns do
      local btn = modal.presetBtns[i]
      local isSel = (btn.presetKey == curPreset)
      if isSel then matched = true end
      ApplyButtonStyle(btn, isSel and "gold" or "subtle")
    end
    if not matched and modal.presetBtns[1] then
      ApplyButtonStyle(modal.presetBtns[1], "gold")
    end

    modal.focusTitle:SetText(
      "|cffc084fcFocus Sound — active during shift or ride|r"
        .. (OS.IsFocusSoundActive() and " |cff34d399(Active)|r" or "")
    )
    setToggleVisual(modal.focusBtn, ddb.focusSound)
    setToggleVisual(modal.muteOtherBtn, ddb.focusSoundMuteOther ~= false)
    modal.focusVolBtn.text:SetText(formatPct(clampVol(ddb.focusSoundVolume, 0.1)))
    setCvarToggleVisual(modal.bgSoundBtn, OS.GetAudioCVar("Sound_EnableSoundWhenGameIsInBG"))

    for i = 1, 3 do
      local row = modal.cvarRows[i]
      local vol = OS.GetAudioCVar(row.cvar)
      row.valBtn.text:SetText(vol == nil and "--" or formatPct(vol))
      setCvarToggleVisual(row.enBtn, OS.GetAudioCVar(row.enCvar))
    end
  end
  UI.RefreshSoundsModal = refreshSounds

  refreshSoundsIfShown = function()
    if modal and modal:IsShown() then refreshSounds() end
  end

  onSoundsCvarUpdate = function(_, cvar)
    if OS._focusAudioBusy or not (modal and modal:IsShown()) or IsSecret(cvar)
      or (type(cvar) == "string" and cvar ~= "" and not cvar:lower():find("sound", 1, true)) then
      return
    end
    refreshSounds()
  end

  local function adjustFocusVol(delta)
    EnsureDB()
    local cur = clampVol(getDriverDb().focusSoundVolume, 0.1)
    getDriverDb().focusSoundVolume = clampVol(delta and (cur + delta) or nextVolStep(cur, 2), 0.1)
    OS.SyncFocusSound()
    refreshSounds()
  end

  local function adjustAudioCvar(cvar, delta)
    local cur = OS.GetAudioCVar(cvar)
    if cur == nil then
      if InCombat() or IsRestricted() then Print("Finish combat before changing WoW audio settings.") end
      return
    end
    local nextVal
    if type(cur) == "boolean" then
      nextVal = (cur ~= true)
    else
      nextVal = delta and clampVol(cur + delta, 0) or nextVolStep(cur, 1)
    end
    local ok, err = OS.SetAudioCVar(cvar, nextVal)
    if not ok and err == "combat" then Print("Finish combat before changing WoW audio settings.") end
    refreshSounds()
  end

  local function makeSectionCard(parent, h, y, title)
    local card = makeCard(parent, 420, h, 14, y)
    return card, makeClip(card, "|cffc084fc" .. title .. "|r", "GameFontNormalSmall", 10, h == 150 and -7 or -6, nil, nil, -10)
  end

  -- Col 0 keys (sounds, focusSound) default false when nil; col 1 keys (soundFlash, focusSoundMuteOther) default true.
  local function makeToggleRow(card, col, label, tip, dbKey, onToggle)
    local isLeft = (col == 0)
    makeClip(card, label, nil, isLeft and 10 or 214, -24, nil, nil, isLeft and -274 or -64)
    return anchor(
      makeBtn(card, "ON", 48, 18, function()
        EnsureDB()
        local ddb = getDriverDb()
        if isLeft then
          ddb[dbKey] = (ddb[dbKey] ~= true)
        else
          ddb[dbKey] = (ddb[dbKey] == false)
        end
        if onToggle then onToggle() end
        refreshSounds()
      end, "default", label, tip),
      isLeft and "TOPLEFT" or "TOPRIGHT", card, isLeft and 152 or -10, -21
    )
  end

  local function makeVolumeRow(card, y, title, cycleHint, onChange)
    local upBtn = anchor(makeBtn(card, "+", 26, 18, function() onChange(0.1) end, "default", title, "+10%"), "TOPRIGHT", card, -10, y)
    local valBtn = anchorRel(makeBtn(card, "100%", 66, 18, function() onChange() end, "default", title, "Cycle " .. cycleHint), "RIGHT", upBtn, "LEFT", -4, 0)
    local downBtn = anchorRel(makeBtn(card, "-", 26, 18, function() onChange(-0.1) end, "default", title, "-10%"), "RIGHT", valBtn, "LEFT", -4, 0)
    return downBtn, valBtn, upBtn
  end

  function UI.ToggleSoundsModal()
    if not modal then
      if not isFunc(CreateFrame) then return end
      local frame = createModalFrame("OpenSummonSoundsModal", 448, 532)
      frame.titleText = makeClip(frame, "|cfff8fafcAlert Sounds & Focus Audio|r", "GameFontNormalLarge", 14, -12, nil, nil, -14)
      frame.subText = makeClip(frame, "|cff94a3b8Choose alert cue, Focus Sound & WoW client volume.|r", "GameFontDisableSmall", 14, -32, nil, nil, -14)

      local alertsCard = makeSectionCard(frame, 66, -48, "Addon Alerts")
      frame.soundsBtn = makeToggleRow(alertsCard, 0, "Alert Sounds", "Toggle alerts.", "sounds", UI.RefreshSettings)
      frame.flashBtn = makeToggleRow(alertsCard, 1, "Flash Taskbar", "Flash icon.", "soundFlash")
      makeClip(alertsCard, "Channel:", nil, 10, -46, nil, nil, -310)
      frame.chanBtns = {}
      for i = 1, 3 do
        local chName = CHANNELS[i]
        local btn = anchor(
          makeBtn(alertsCard, chName, 92, 18, function()
            EnsureDB()
            getDriverDb().soundChannel = chName
            refreshSounds()
          end, "default"),
          "TOPLEFT", alertsCard, 122 + (i - 1) * 98, -43
        )
        btn.channel = chName
        frame.chanBtns[i] = btn
      end

      local presetsCard = makeSectionCard(frame, 150, -120, "Alert Sound — click to select & preview")
      frame.activeEvent = 1
      frame.eventBtns = {}
      for i = 1, 3 do
        local btn = anchor(
          makeBtn(presetsCard, EVENTS[i], 130, 20, function()
            frame.activeEvent = i
            refreshSounds()
          end, "default"),
          "TOPLEFT", presetsCard, 10 + (i - 1) * 135, -24
        )
        frame.eventBtns[i] = btn
      end

      local presets = OS.SOUND_PRESETS
      frame.presetBtns = {}
      for i = 1, min(12, #presets) do
        local spec = presets[i]
        local pKey = Str(spec.key, "default"):lower()
        local pLbl = Str(spec.label, "Default")
        local btn = anchor(
          makeBtn(presetsCard, pLbl, 94, 26, function()
            EnsureDB()
            local ev = frame.activeEvent
            getDriverDb()[eventDbKey(ev)] = pKey
            refreshSounds()
            OS.PreviewSound(pKey, getDriverDb().soundChannel, (EVENTS[ev] or EVENTS[1]):lower())
          end, "default", nil, "Preview."),
          "TOPLEFT", presetsCard, 10 + ((i - 1) % 4) * 102, -50 - floor((i - 1) / 4) * 32
        )
        btn.presetKey = pKey
        frame.presetBtns[i] = btn
      end

      local focusCard, focusTitle = makeSectionCard(frame, 84, -276, "Focus Sound — active during shift or ride")
      frame.focusTitle = focusTitle
      frame.focusBtn = makeToggleRow(focusCard, 0, "Focus Sound", "Shift/ride audio.", "focusSound", OS.SyncFocusSound)
      frame.muteOtherBtn = makeToggleRow(focusCard, 1, "Mute Music/Amb.", "Mute music/amb.", "focusSoundMuteOther", OS.SyncFocusSound)
      makeClip(focusCard, "Focus Volume:", nil, 10, -46, nil, nil, -148)
      frame.focusVolDown, frame.focusVolBtn, frame.focusVolUp = makeVolumeRow(focusCard, -43, "Focus Volume", "25/50/75/100%", adjustFocusVol)
      makeClip(focusCard, "Auto-enables BG sound while active & restores on stop/logout.", "GameFontDisableSmall", 10, -66, nil, nil, -10)

      local wowCard = makeSectionCard(frame, 114, -366, "WoW Client Audio (Global)")
      makeClip(wowCard, "Sound in Background", nil, 10, -24, nil, nil, -148)
      frame.bgSoundBtn = anchor(
        makeBtn(wowCard, "ON", 48, 18, function() adjustAudioCvar("Sound_EnableSoundWhenGameIsInBG") end, "default", "BG Sound"),
        "TOPRIGHT", wowCard, -10, -21
      )
      frame.cvarRows = {}
      for i = 1, 3 do
        local chName = CHANNELS[i]
        local enCvar = "Sound_Enable" .. (i == 1 and "AllSound" or chName)
        local volLabel = chName .. " Volume"
        local volCvar = "Sound_" .. chName .. "Volume"
        local y = -43 - (i - 1) * 23
        makeClip(wowCard, volLabel, nil, 10, y - 3, nil, nil, -200)
        local downBtn, valBtn, upBtn = makeVolumeRow(wowCard, y, volLabel, "0/25/50/75/100%", function(delta)
          adjustAudioCvar(volCvar, delta)
        end)
        local enBtn = anchorRel(
          makeBtn(wowCard, "ON", 48, 18, function() adjustAudioCvar(enCvar) end, "default", chName .. " Sound", "Toggle WoW " .. chName .. " audio."),
          "RIGHT", downBtn, "LEFT", -6, 0
        )
        frame.cvarRows[i] = {
          key = chName:lower(),
          cvar = volCvar,
          enCvar = enCvar,
          enBtn = enBtn,
          downBtn = downBtn,
          valBtn = valBtn,
          upBtn = upBtn,
        }
      end

      frame.cards = { alertsCard, presetsCard, focusCard, wowCard }
      frame.testBtn = anchor(
        makeBtn(frame, "Test", 136, 26, function()
          EnsureDB()
          OS.PreviewSound(nil, getDriverDb().soundChannel, (EVENTS[frame.activeEvent] or EVENTS[1]):lower())
        end, "primary"),
        "BOTTOMLEFT", frame, 14, 12
      )
      frame.resetBtn = anchorRel(
        makeBtn(frame, "Reset", 136, 26, function()
          EnsureDB()
          local ddb = getDriverDb()
          ddb.sounds = true
          ddb.soundFlash = true
          ddb.soundChannel = CHANNELS[1]
          ddb.focusSound = false
          ddb.focusSoundVolume = 1
          ddb.focusSoundMuteOther = true
          frame.activeEvent = 1
          for i = 1, 3 do ddb[eventDbKey(i)] = "default" end
          OS.SyncFocusSound()
          UI.RefreshSettings()
          refreshSounds()
          Print("Sound settings reset.")
        end, "subtle"),
        "LEFT", frame.testBtn, "RIGHT", 6, 0
      )
      frame.closeBtn = anchor(
        makeBtn(frame, "Close", 136, 26, function() setShown(frame) end, "default"),
        "BOTTOMRIGHT", frame, -14, 12
      )
      frame:SetScript("OnShow", refreshSounds)
      frame:Hide()
      modal = frame
      UI.soundsModal = frame
    end

    if modal:IsShown() then
      modal:Hide()
    else
      refreshSounds()
      modal:Show()
    end
  end
end)()

-- ==== Settings Tab Refresher ====

function UI.RefreshSettings()
  local panel = UI.panels and UI.panels.settings
  if not panel then return end
  EnsureDB()
  local ddb, rdb, hist = OS.db.driver, OS.db.rider, OS.db.history or EMPTY

  setToggleVisual(panel.autoInviteBtn, ddb.autoInvite ~= false)
  setToggleVisual(panel.whisperBackBtn, ddb.whisperBack)
  setToggleVisual(panel.autoThankBtn, rdb.autoThank ~= false)
  setToggleVisual(panel.soundsBtn, ddb.sounds)
  setToggleVisual(panel.autoPauseBtn, ddb.autoPause)
  setToggleVisual(panel.autoLeaveBtn, rdb.autoLeaveOnCancel)
  setToggleVisual(panel.partyCalloutBtn, ddb.partyCallout)
  setToggleVisual(panel.minimapBtn, OS.db.ui.showMinimap ~= false)
  if panel.mapPinsBtn then setToggleVisual(panel.mapPinsBtn, OS.db.ui.showMapPins ~= false) end
  if panel.driverAutoTradeBtn then setToggleVisual(panel.driverAutoTradeBtn, ddb.autoTrade ~= false) end
  if panel.riderAutoTradeBtn then setToggleVisual(panel.riderAutoTradeBtn, rdb.autoTrade ~= false) end
  if panel.autoAcceptMageScrollBtn then setToggleVisual(panel.autoAcceptMageScrollBtn, rdb.autoAcceptMageScroll ~= false) end

  if panel.mapIconSizeBtn then
    local mode = Str(OS.db.ui.mapIconSize, "large"):lower()
    panel.mapIconSizeBtn.text:SetText(mode == "small" and "Small Pin" or (mode == "logo" and "Logo" or "Large Pin"))
  end

  local detected, savedRuleset = OS.DetectRuleset() or "", Str(ddb.ruleset, "")
  panel.rulesetBtn.text:SetText(
    savedRuleset ~= "" and savedRuleset or (detected ~= "" and ("Auto (" .. detected .. ")") or "Auto")
  )

  if panel.seatsModeBtn then
    local mode = Str(ddb.seatsMode, "auto"):lower()
    panel.seatsModeBtn.text:SetText(mode:sub(1, 1):upper() .. mode:sub(2))
    if panel.seatsBox and not hasFocusSafe(panel.seatsBox) then
      panel.seatsBox:SetText(tostring(floor(Num(ddb.seats, 3))))
    end
    if panel.seatsBox and panel.seatsBox.SetEnabled then
      panel.seatsBox:SetEnabled(mode == "manual")
    end
  end

  if not hasFocusSafe(panel.minShardsBox) then panel.minShardsBox:SetText(tostring(floor(Num(ddb.minShards, 1)))) end
  if not hasFocusSafe(panel.adCooldownBox) then panel.adCooldownBox:SetText(tostring(floor(Num(ddb.adCooldown, 900)))) end
  if not hasFocusSafe(panel.kwBox) then panel.kwBox:SetText(Str(ddb.whisperKeyword, "summon")) end
  if panel.aggWhispBtn then setToggleVisual(panel.aggWhispBtn, ddb.aggressiveWhispers == true) end
  if panel.aggWordsBox and not hasFocusSafe(panel.aggWordsBox) then
    local words = Str(ddb.aggressiveWords, "")
    panel.aggWordsBox:SetText(words ~= "" and words or "sum, summ, +, +1, 1+, 1, inv")
  end

  syncSettingsTestModeBtn()
  if panel.historyLabel then
    panel.historyLabel:SetText(
      "Local history: " .. floor(Num(hist.rides, 0)) .. " rides | " .. floor(Num(hist.summons, 0)) .. " summons"
    )
  end
  if UI.messagesModal and UI.messagesModal:IsShown() then UI.RefreshMessagesModal() end
  refreshSoundsIfShown()
end

-- ==== Tab Navigation & Window Geometry ====

do
  local function refreshActivePanel(tabId, force)
    if tabId == "ride" then
      UI.RefreshRide(force)
    elseif tabId == "drive" then
      UI.RefreshDrive()
    elseif tabId == "networks" then
      UI.RefreshNetworks()
    elseif tabId == "blocklist" then
      UI.RefreshBlocklist()
    elseif tabId == "settings" then
      UI.RefreshSettings()
    end
  end

  function UI.RefreshAll()
    if not isMainShown() then return end
    refreshTabs()
    UI.RefreshTestBadge()
    UI.RefreshConnectionBadge()
    refreshActivePanel(UI.activeTab, true)
  end

  function UI.SetDriveMode(mode)
    UI.driveMode = (mode == "stats") and "stats" or "overview"
    if not UI.frame then UI.Create() end
    if UI.panels and UI.panels.drive then
      if isMainShown() and UI.activeTab == "drive" then
        UI.RefreshDrive()
      else
        UI.ShowTab("drive")
      end
    end
  end

  function UI.SetRideMode(mode)
    UI.rideMode = (mode == "qb_list" or mode == "qb_map" or mode == "choose") and mode or "drivers"
    UI.qbScrollOffset = 0
    UI.listHovering = false
    UI.listDirty = false
    local qbm = OS.QuickBookMenu
    if qbm then
      qbm.hovering = false
      qbm.dirty = false
    end
    if UI.panels and UI.panels.ride then
      if isMainShown() and UI.activeTab == "ride" then
        UI.RefreshRide(true)
      else
        UI.ShowTab("ride")
      end
    end
  end

  function UI.OpenDriversFiltered(query, driverKey, mageOnly)
    if not UI.frame then UI.Create() end
    UI.rideMode = "drivers"
    UI.selectedDriverKey = driverKey
    UI.mageOnlyFilter = (mageOnly == true)
    local panel = UI.panels and UI.panels.ride
    if panel and panel.filterBox and query ~= nil then
      local txt = Str(query, "")
      panel._suppressFilterChange = true
      panel.filterBox:SetText(txt)
      panel._suppressFilterChange = false
      setShown(panel.filterHint, txt == "")
      UI.driverScrollOffset = 0
    end
    UI.ShowTab("ride")
  end

  function UI.ShowTab(tabId)
    if not UI.frame then UI.Create() end
    if not UI.frame then return end
    local id = Str(tabId, "ride"):lower()
    if not UI.panels[id] then id = "ride" end
    local wasShown = UI.frame:IsShown()
    UI.activeTab = id
    EnsureDB()
    OS.db.ui.activeTab = id
    if id == "drive" and Driver and Driver.RequestCrewExternalRefresh then
      Driver.RequestCrewExternalRefresh()
    end
    for key, panel in pairs(UI.panels) do
      if key == id then panel:Show() else setShown(panel) end
    end
    UI.frame:Show()
    UI.SyncRiderHud()
    refreshTabs()
    if not wasShown then
      UI.RefreshTestBadge()
      UI.RefreshConnectionBadge()
    end
    refreshActivePanel(id, true)
  end

  function UI.Toggle()
    if not UI.frame then UI.Create() end
    if not UI.frame then return end
    if UI.frame:IsShown() then
      setShown(UI.frame)
      UI.SyncCastButton()
      UI.SyncRiderHud()
    else
      UI.ShowTab(OS.db and OS.db.ui and OS.db.ui.activeTab or "ride")
    end
  end
end

local restoreMainWindowPos, saveMainWindowPos
do
  local VALID_ANCHOR_POINTS = {
    TOPLEFT = true, TOP = true, TOPRIGHT = true,
    LEFT = true, CENTER = true, RIGHT = true,
    BOTTOMLEFT = true, BOTTOM = true, BOTTOMRIGHT = true,
  }

  restoreMainWindowPos = function(frame)
    if not frame then return end
    local udb = OS.db and OS.db.ui
    frame:SetScale(OS.ClampScale(isTable(udb) and udb.scaleMain or 1))
    local pt = (isTable(udb) and not IsSecret(udb.point) and type(udb.point) == "string" and VALID_ANCHOR_POINTS[udb.point])
      and udb.point or "CENTER"
    local x = OS.OptNum(isTable(udb) and udb.x or nil) or 0
    local y = OS.OptNum(isTable(udb) and udb.y or nil) or 0
    if math.abs(x) > 12000 or math.abs(y) > 12000 then
      pt, x, y = "CENTER", 0, 0
    end
    repoint(frame, pt, UIParent, x, y)
  end

  saveMainWindowPos = function(frame, returnOnly)
    if not frame or not isFunc(frame.GetPoint) then return end
    local ok, pt, _, _, rawX, rawY = pcall(frame.GetPoint, frame, 1)
    if not ok or IsSecret(pt) or type(pt) ~= "string" or not VALID_ANCHOR_POINTS[pt] then return end
    local x, y = OS.OptNum(rawX), OS.OptNum(rawY)
    if not x or not y or math.abs(x) > 12000 or math.abs(y) > 12000 then return end
    if returnOnly then return { pt, x, y } end
    EnsureDB()
    OS.db.ui.point = pt
    OS.db.ui.x = floor(x + 0.5)
    OS.db.ui.y = floor(y + 0.5)
  end
end

-- ==== Live HUD Resize Mode ====

local exitResizeMode
;(function()
  local SCALE_PRESETS = { 0.5, 0.75, 1, 1.25, 1.5 }
  local BAR_PREFIXES = { "Main ", "Driver ", "Rider " }
  local draftScales = { 1, 1, 1 }
  local savedScales = { 1, 1, 1 }
  local resizeTargets = {}
  local activeDrag, savedMainPos

  local function setScaleSafe(frame, scale)
    if frame and frame.SetScale then frame:SetScale(scale) end
  end

  local function getScaleSafe(frame, fallback)
    local s = SafeNum(frame, "GetScale") or fallback or 1
    return s > 0 and s or 1
  end

  local function readSavedScales()
    EnsureDB()
    local udb = OS.db.ui
    return OS.ClampScale(udb.scaleMain), OS.ClampScale(udb.scaleDriver), OS.ClampScale(udb.scaleRider)
  end

  local function safePairCall(fn, arg)
    if isFunc(fn) then
      local ok, a, b = pcall(fn, arg)
      a, b = ok and OS.OptNum(a), ok and OS.OptNum(b)
      if a and b then return a, b end
    end
  end

  local function rescaleCentered(frame, newScale, prevScale)
    if not frame then return end
    local oldScale = getScaleSafe(frame, prevScale)
    local cx, cy = safePairCall(frame.GetCenter, frame)
    local targetScale = newScale and OS.ClampScale(newScale) or oldScale
    if newScale then setScaleSafe(frame, targetScale) end
    if cx then
      local uiW = SafeNum(UIParent, "GetWidth") or 1024
      local uiH = SafeNum(UIParent, "GetHeight") or 768
      repoint(frame, "CENTER", UIParent, (cx * oldScale - uiW * 0.5) / targetScale, (cy * oldScale - uiH * 0.5) / targetScale)
    end
  end

  local function refreshScaleLabels()
    local bar = UI.resizeBar
    for idx = 1, 3 do
      local pctTxt = floor(OS.ClampScale(draftScales[idx]) * 100 + 0.5) .. "%"
      if resizeTargets[idx] then
        local pill = resizeTargets[idx].pill
        pill.text:SetText(pctTxt)
        pill._osTipTitle = pctTxt
      end
      if bar then
        local btn = bar._b[idx]
        local barTxt = BAR_PREFIXES[idx] .. pctTxt
        btn.text:SetText(barTxt)
        btn._osTipTitle = barTxt
      end
    end
  end

  local function stopDrag(skipCenter)
    local drag = activeDrag
    if drag then
      activeDrag = nil
      if drag.h then drag.h:SetScript("OnUpdate", nil) end
      if not skipCenter then rescaleCentered(drag.f, nil, drag.s) end
    end
  end

  exitResizeMode = function(save)
    stopDrag(not save)
    if not UI.resizeMode then return end
    UI.resizeMode = false
    for idx = 1, 3 do setShown(resizeTargets[idx]) end
    setShown(UI.resizeMage)
    setShown(UI.resizeBar)
    local mainFrame = UI.frame
    if save then
      EnsureDB()
      local udb = OS.db.ui
      udb.scaleMain = OS.ClampScale(draftScales[1])
      udb.scaleDriver = OS.ClampScale(draftScales[2])
      udb.scaleRider = OS.ClampScale(draftScales[3])
      if mainFrame then saveMainWindowPos(mainFrame) end
      UI.ApplyAllScales()
      Print("HUD scales saved.")
    elseif mainFrame then
      setScaleSafe(mainFrame, savedScales[1] or 1)
      if savedMainPos then
        repoint(mainFrame, savedMainPos[1], UIParent, savedMainPos[2], savedMainPos[3])
      else
        restoreMainWindowPos(mainFrame)
      end
    end
  end

  local function onDragUpdate()
    local drag = activeDrag
    if not drag then return end
    if InCombat() or not UI.resizeMode then
      exitResizeMode()
      return
    end
    if not drag.f or not drag.f:IsShown() then
      stopDrag()
      return
    end
    if isFunc(IsMouseButtonDown) then
      local ok, held = pcall(IsMouseButtonDown, "LeftButton")
      if ok and not IsSecret(held) and not held then
        stopDrag()
        return
      end
    end
    local curX, curY = safePairCall(GetCursorPosition)
    if not curX then return end
    local dx = curX / drag.u + drag.x - drag.l
    local dy = drag.t - (curY / drag.u - drag.y)
    local nextScale = OS.ClampScale((dx * drag.w + dy * drag.H) / (drag.w * drag.w + drag.H * drag.H))
    if nextScale ~= drag.s then
      drag.s = nextScale
      draftScales[drag.k] = nextScale
      setScaleSafe(drag.f, nextScale)
      if drag.k == 2 and UI.resizeMage and UI.resizeMage:IsShown() then
        setScaleSafe(UI.resizeMage, nextScale)
      end
      drag.f:ClearAllPoints()
      anchorRel(drag.f, "TOPLEFT", UIParent, "BOTTOMLEFT", drag.l / nextScale, drag.t / nextScale)
      refreshScaleLabels()
    end
  end

  local function applyTargetScale(idx, scale)
    scale = OS.ClampScale(scale)
    draftScales[idx] = scale
    rescaleCentered(idx == 1 and UI.frame or resizeTargets[idx], scale)
    if idx == 2 and UI.resizeMage and UI.resizeMage:IsShown() then
      setScaleSafe(UI.resizeMage, scale)
    end
    refreshScaleLabels()
  end

  local function cyclePreset(idx)
    if InCombat() or not UI.resizeMode then return end
    stopDrag()
    local cur, nextVal = draftScales[idx] or 1, 0.5
    for i = 1, 5 do
      if SCALE_PRESETS[i] > cur + 0.005 then
        nextVal = SCALE_PRESETS[i]
        break
      end
    end
    applyTargetScale(idx, nextVal)
  end

  local function attachResizeHandle(owner, targetFrame, idx, baseW, baseH, offX, offY)
    local handle = CreateFrame("Button", nil, owner)
    local level = (SafeNum(owner, "GetFrameLevel") or 1) + 10
    local texPrefix = "Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-"
    handle:SetSize(18, 18)
    anchor(handle, "BOTTOMRIGHT", owner, offX, offY)
    handle:EnableMouse(true)
    handle:SetFrameLevel(level)
    if handle.SetNormalTexture then
      handle:SetNormalTexture(texPrefix .. "Up")
      if handle.SetHighlightTexture then handle:SetHighlightTexture(texPrefix .. "Highlight") end
      if handle.SetPushedTexture then handle:SetPushedTexture(texPrefix .. "Down") end
    elseif handle.CreateTexture then
      local tex = handle:CreateTexture(nil, "OVERLAY")
      if tex then
        tex:SetSize(18, 18)
        anchor(tex, "CENTER", handle)
        tex:SetTexture(texPrefix .. "Up")
      end
    end

    handle:SetScript("OnMouseDown", function(_, mouseBtn)
      if (mouseBtn and mouseBtn ~= "LeftButton") or InCombat() or not UI.resizeMode then return end
      stopDrag()
      local uiScale = SafeNum(UIParent, "GetEffectiveScale") or 1
      local curX, curY = safePairCall(GetCursorPosition)
      uiScale = uiScale > 0 and uiScale or 1
      if not curX then return end
      local curScale = getScaleSafe(targetFrame)
      local left = (SafeNum(targetFrame, "GetLeft") or 0) * curScale
      local top = (SafeNum(targetFrame, "GetTop") or 0) * curScale
      activeDrag = {
        k = idx, f = targetFrame, h = handle, w = baseW, H = baseH, u = uiScale,
        l = left, t = top,
        x = left + baseW * curScale - curX / uiScale,
        y = curY / uiScale - (top - baseH * curScale),
        s = curScale,
      }
      handle:SetScript("OnUpdate", onDragUpdate)
    end)

    local function releaseDrag()
      if activeDrag and activeDrag.h == handle then stopDrag() end
    end
    handle:SetScript("OnMouseUp", releaseDrag)
    hookOnHide(handle, releaseDrag)

    local pill = anchorRel(makeBtn(owner, "100%", 54, 20, function() cyclePreset(idx) end), "RIGHT", handle, "LEFT", -4, 0)
    pill:SetFrameLevel(level)
    owner.handle = handle
    owner.pill = pill
  end

  local function makeMockSummonBtn(parent, w, h, x, y, title, sub, accent)
    local btn = CreateFrame("Button", nil, parent)
    btn:SetSize(w, h)
    anchor(btn, "TOPLEFT", parent, x, y)
    btn.text = makeLabel(btn, title, "GameFontNormalLarge", 0, 0, "CENTER")
    UITheme.ApplySummonButton(btn)
    if accent then UITheme.SetSummonButtonAccent(btn, accent) end
    if btn.sub then btn.sub:SetText(sub) end
    btn:EnableMouse(false)
  end

  local function makeMockStepBar(parent, w, y, isDriver, caption, customLabels)
    local sb = OS.StepBar
    local bar = (sb and isFunc(sb.Create)) and sb.Create(parent, w, 5, isDriver)
    if bar then
      anchor(bar, "TOPLEFT", parent, 10, y)
      setStepBarState(bar, 3, customLabels or (isDriver and sb.DRIVER_LABELS or sb.RIDER_LABELS), "purple", caption)
    end
  end

  local function makeMockSubPanel(parent, h, y)
    local f = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    f:SetSize(416, h)
    anchor(f, "TOPLEFT", parent, 0, y)
    UITheme.ApplyPanelFrame(f, PALETTE.stoneBorder)
    return f
  end

  local function ensureResizePreviews()
    if not isFunc(CreateFrame) then return end
    local mainFrame = UI.frame
    if not UI.resizeOverlay and mainFrame then
      local overlay = CreateFrame("Frame", nil, mainFrame)
      overlay:SetSize(80, 24)
      anchor(overlay, "BOTTOMRIGHT", mainFrame, -10, 10)
      overlay:EnableMouse(false)
      overlay:SetFrameLevel((SafeNum(mainFrame, "GetFrameLevel") or 1) + 20)
      attachResizeHandle(overlay, mainFrame, 1, 520, 580, 0, 0)
      overlay:Hide()
      UI.resizeOverlay = overlay
      resizeTargets[1] = overlay
    end

    local function buildDriverPreview(name, btnTitle, btnSub, accent, statusTxt, stepCap, stepLabels, row1Txt, row2Txt, queueTxt)
      local box = createModalFrame(name, 416, 352, "DIALOG", true)
      makeMockSummonBtn(box, 416, 66, 0, 0, btnTitle, btnSub, accent)
      local mini = makeMockSubPanel(box, 214, -72)
      makeClip(makeCard(mini, 396, 30, 10, -10, PALETTE.inputBg, PALETTE.stoneBorder), statusTxt, "GameFontHighlight", 8, nil, nil, nil, -8)
      makeMockStepBar(mini, 396, -60, true, stepCap, stepLabels)
      makeLabel(mini, row1Txt, "GameFontHighlightSmall", 10, -106)
      makeLabel(mini, row2Txt, "GameFontHighlightSmall", 10, -142)
      makeClip(makeCard(makeMockSubPanel(box, 62, -290), 400, 46, 8, -8, PALETTE.cardBg, CYAN_BORDER), queueTxt, "GameFontHighlightSmall", 6, -4, nil, nil, -6)
      setShown(box)
      return box
    end

    if not UI.resizeDriver then
      local drv = buildDriverPreview(
        "OpenSummonResizeDriver",
        "Summon: DemoRider", "Click or press keybind", nil,
        "|cffc084fc[SUM]|r |cff34d399AVAILABLE · Orgrimmar · 2g|r",
        "In group - click Summon", nil,
        "Whisper Services: ON | QR: ON | Post Ad in Services",
        "Pause · 12 Shards · Stop Service",
        "#1 |cff38bdf8[NORM]|r[|cff38bdf8OS|r] DemoRider · 2g · joined"
      )
      attachResizeHandle(drv, drv, 2, 416, 352, -4, 4)
      UI.resizeDriver = drv
      resizeTargets[2] = drv
    end

    if not UI.resizeMage then
      UI.resizeMage = buildDriverPreview(
        "OpenSummonResizeMage",
        "Invite DemoMage", "MageSS · Click to invite", "blue",
        "|cff38bdf8[MSS]|r |cff34d399AVAILABLE · Orgrimmar · FREE|r",
        "In group - waiting for MageSS scroll", OS.StepBar and OS.StepBar.MAGE_DRIVER_LABELS,
        "MageSS: ON | Post Ad in Services",
        "Pause · Resting · 3 Seats · Stop Service",
        "#1 |cff38bdf8[MageSS]|r[|cff38bdf8OS|r] DemoMage · FREE · joined"
      )
    end

    if not UI.resizeRider then
      local rdr = createModalFrame("OpenSummonResizeRider", 420, 168, "DIALOG")
      makeMockSummonBtn(rdr, 400, 62, 10, -10, "Accept Summon", "Click to accept portal")
      makeClip(rdr, "|cff38bdf8[NORMAL]|r Orgrimmar (2g) · Portal up", "GameFontHighlight", 12, -79, nil, nil, -70)
      makeMockStepBar(rdr, 400, -104, false)
      attachResizeHandle(rdr, rdr, 3, 420, 168, -4, 4)
      repoint(rdr.pill, "TOPRIGHT", rdr, -10, -76)
      rdr:Hide()
      UI.resizeRider = rdr
      resizeTargets[3] = rdr
    end

    if not UI.resizeBar then
      local bar = createModalFrame("OpenSummonResizeBar", 400, 78)
      repoint(bar, "TOP", UIParent, 0, -40)
      hookOnHide(bar, function() if UI.resizeMode then exitResizeMode() end end)
      makeClip(bar, "Resize HUDs — Drag corners (20-200%) or click % (50-150%)", "GameFontHighlightSmall", 10, -8, nil, nil, -10)
      bar._b = {}
      for idx, field in ipairs({ "mainBtn", "driverBtn", "riderBtn" }) do
        bar[field] = anchor(
          makeBtn(bar, BAR_PREFIXES[idx] .. "100%", 122, 20, function() cyclePreset(idx) end),
          "TOPLEFT", bar, 11 + (idx - 1) * 128, -26
        )
        bar._b[idx] = bar[field]
      end
      bar.saveBtn = anchor(makeBtn(bar, "Save / Done", 122, 20, function() exitResizeMode(true) end, "primary"), "TOPLEFT", bar, 11, -50)
      bar.resetBtn = anchor(
        makeBtn(bar, "Reset 100%", 122, 20, function()
          if not InCombat() and UI.resizeMode then
            stopDrag()
            for idx = 1, 3 do applyTargetScale(idx, 1) end
          end
        end, "subtle"),
        "TOPLEFT", bar, 139, -50
      )
      bar.cancelBtn = anchor(makeBtn(bar, "Cancel", 122, 20, function() exitResizeMode() end), "TOPLEFT", bar, 267, -50)
      bar:Hide()
      UI.resizeBar = bar
    end
  end

  function UI.ApplyAllScales()
    local sMain, sDriver, sRider = readSavedScales()
    setScaleSafe(UI.frame, sMain)
    if InCombat() then
      UI.castScaleDirty = true
      UI.castButtonDirty = true
      return
    end
    local mainHud, mageHud = UI.miniHud, UI.mageMiniHud
    UI.castScaleDirty = false
    setScaleSafe(UI.riderHud, sRider)
    setScaleSafe(mainHud, sDriver)
    setScaleSafe(UI.castBtn, sDriver)
    setScaleSafe(mageHud, sDriver)
    setScaleSafe(UI.mageCastBtn, sDriver)
    if mainHud and mainHud.queueDrawer then positionQueueDrawer(mainHud, mainHud.queueDrawer._lastH or 80) end
    if mageHud and mageHud.queueDrawer then positionQueueDrawer(mageHud, mageHud.queueDrawer._lastH or 80) end
  end

  function UI.ToggleResizeMode()
    if UI.resizeMode then
      exitResizeMode()
      return
    end
    if InCombat() then
      Print("Finish combat before resizing HUDs.")
      return
    end
    EnsureDB()
    local mainFrame = UI.frame or UI.Create()
    if not mainFrame then return end
    local sMain, sDriver, sRider = readSavedScales()
    savedScales = { sMain, sDriver, sRider }
    draftScales = { sMain, sDriver, sRider }
    savedMainPos = saveMainWindowPos(mainFrame, true)
    ensureResizePreviews()
    UI.resizeMode = true
    if not mainFrame:IsShown() then UI.ShowTab(OS.db.ui.activeTab or "ride") end
    setScaleSafe(mainFrame, sMain)

    local split = isSplitHud()
    local uiW = SafeNum(UIParent, "GetWidth") or 1024
    local driverX = split and max(8 + 208 * draftScales[2] - uiW * 0.5, min(260, uiW * 0.5 - 8 - 636 * draftScales[2])) or 260
    for idx, offset in ipairs({ { driverX, 0 }, { -260, -180 } }) do
      local target, scale = resizeTargets[idx + 1], draftScales[idx + 1]
      if target then
        setScaleSafe(target, scale)
        repoint(target, "CENTER", UIParent, offset[1] / scale, offset[2] / scale)
        target:Show()
      end
    end
    if UI.resizeMage then
      if split and resizeTargets[2] then
        setScaleSafe(UI.resizeMage, draftScales[2])
        UI.resizeMage:ClearAllPoints()
        anchorRel(UI.resizeMage, "TOPLEFT", resizeTargets[2], "TOPRIGHT", 12, 0)
        UI.resizeMage:Show()
      else
        setShown(UI.resizeMage)
      end
    end
    setShown(resizeTargets[1], true)
    setShown(UI.resizeBar, true)
    refreshScaleLabels()
  end
end)()

-- ==== Main Window Tab Builders & Frame Creation ====

do
  local function buildRide(panel)
    panel.modeListBtn = anchor(
      makeBtn(panel, "List", 152, 24, function() UI.SetRideMode("drivers") end, "default", "List", "Browse all active summon drivers."),
      "TOPLEFT", panel, 8, -6
    )
    panel.modeMapBtn = anchorRel(
      makeBtn(panel, "Map", 152, 24, function() UI.SetRideMode("qb_map") end, "default", "Map", "View active summon hubs on the Azeroth map."),
      "LEFT", panel.modeListBtn, "RIGHT", 4, 0
    )
    panel.modeQuickBtn = anchorRel(
      makeBtn(panel, "Quick Ride", 152, 24, function() UI.SetRideMode("qb_list") end, "default", "Quick Ride", "Fair-price Quick Ride hub list."),
      "LEFT", panel.modeMapBtn, "RIGHT", 4, 0
    )

    local chooseWrap = CreateFrame("Frame", nil, panel)
    chooseWrap:SetSize(464, 404)
    anchor(chooseWrap, "TOPLEFT", panel, 8, -40)
    makeLabel(chooseWrap, "|cfff8fafcChoose how to find a summon|r", "GameFontNormalLarge", 0, -10, "TOP")

    local quickIcon = UITheme.WOW.iconQuick
    local spellTexFn = (isTable(C_Spell) and isFunc(C_Spell.GetSpellTexture) and C_Spell.GetSpellTexture)
      or (isFunc(GetSpellTexture) and GetSpellTexture) or nil
    if spellTexFn then
      local ok, tex = pcall(spellTexFn, 698)
      tex = ok and OS.Plain(tex, nil) or nil
      if tex and tex ~= "" then quickIcon = tex end
    end

    local choiceSpecs = {
      { key = "list", title = "List", sub = "Browse every active driver and price", mode = "drivers", icon = UITheme.WOW.iconList, accent = "purple", w = 396, h = 90, y = -42 },
      { key = "map", title = "Map", sub = "Pick a hub on the Azeroth map", mode = "qb_map", icon = UITheme.WOW.iconMap, accent = "purple", w = 396, h = 90, y = -144 },
      { key = "quick", title = "Quick Ride", sub = "Fair-price hubs · Free or 10s - 2g", mode = "qb_list", icon = quickIcon, accent = "gold", w = 464, h = 126, y = -250 },
    }
    chooseWrap.btns = {}
    for idx = 1, #choiceSpecs do
      local spec = choiceSpecs[idx]
      local btn = CreateFrame("Button", nil, chooseWrap)
      btn:SetSize(spec.w, spec.h)
      anchor(btn, "TOP", chooseWrap, 0, spec.y)
      btn:SetScript("OnClick", function() UI.SetRideMode(spec.mode) end)
      attachTooltip(btn, spec.title, spec.sub)
      UITheme.ApplyChoiceCard(btn, spec.accent, spec)
      chooseWrap.btns[spec.key] = btn
    end
    chooseWrap:Hide()
    panel.chooseWrap = chooseWrap

    local filterCard = makeCard(panel, 464, 34, 8, -34)
    panel.filterCard = filterCard
    panel.filterBox = anchor(makeBox(filterCard, 146, 22), "TOPLEFT", filterCard, 8, -6)
    panel.filterHint = makeLabel(panel.filterBox, "|cff64748bWhere to or driver?|r", "GameFontHighlightSmall", 8, -5)
    panel.filterBox:SetScript("OnTextChanged", function(self)
      if Str(self:GetText(), "") ~= "" then
        setShown(panel.filterHint)
      else
        panel.filterHint:Show()
      end
      if not panel._suppressFilterChange then
        UI.driverScrollOffset = 0
        UI.qbScrollOffset = 0
        UI.RefreshRide(true)
      end
    end)
    panel.filterBox:SetScript("OnEnterPressed", function(self)
      self:ClearFocus()
      UI.RefreshRide(true)
    end)

    panel.clearFilterBtn = anchorRel(
      makeBtn(filterCard, "X", 20, 22, function()
        panel._suppressFilterChange = true
        panel.filterBox:SetText("")
        panel._suppressFilterChange = false
        if panel.filterHint then panel.filterHint:Show() end
        UI.driverScrollOffset = 0
        UI.qbScrollOffset = 0
        UI.RefreshRide(true)
      end, "subtle", "Clear Filter", "Reset destination search."),
      "LEFT", panel.filterBox, "RIGHT", 2, 0
    )
    panel.mageFilterBtn = anchorRel(
      makeBtn(filterCard, "Mage friendly", 96, 22, function()
        UI.mageOnlyFilter = not (UI.mageOnlyFilter == true)
        UI.driverScrollOffset = 0
        UI.RefreshRide(true)
      end, "subtle", "Mage Friendly", "Filter driver list to Resting drivers offering MageSS (Mage Scroll Service)."),
      "LEFT", panel.clearFilterBtn, "RIGHT", 4, 0
    )
    panel.pingBtn = anchorRel(
      makeBtn(filterCard, "Refresh", 74, 22, function()
        local sent, cd = AdapterHost.PingAll()
        if sent > 0 then
          Print("Refreshed active networks for drivers.")
        elseif cd and cd > 0 then
          Print("Refresh cooldown: " .. cd .. "s.")
        end
        UI.RefreshRide(true)
      end, "default", "Refresh Networks", "Refresh active summon networks (20s cooldown)."),
      "LEFT", panel.mageFilterBtn, "RIGHT", 4, 0
    )
    panel.countLabel = makeClip(filterCard, "", "GameFontDisableSmall", 358, nil, filterCard, "RIGHT", -8)
    panel.countLabel:SetJustifyH("RIGHT")

    local banner = makeCard(panel, 464, 58, 8, -72, PALETTE.bannerBg, PALETTE.voidPurpleLight)
    banner.actionBtn = anchor(
      makeBtn(banner, "Cancel", 58, 18, function(self)
        if self._isDismiss then
          if Rider.EndRide then Rider.EndRide() end
        else
          Rider.Cancel()
        end
      end, "danger", "Cancel Ride", "Cancel active summon request."),
      "TOPRIGHT", banner, -6, -4
    )
    banner.actionBtn:Hide()
    banner.text = makeClip(banner, "", "GameFontHighlightSmall", 10, -7, nil, nil, -70)
    banner.stepBar = (OS.StepBar and isFunc(OS.StepBar.Create)) and OS.StepBar.Create(banner, 444, 5, true) or nil
    if banner.stepBar then
      anchor(banner.stepBar, "BOTTOMLEFT", banner, 10, 2)
      banner.stepBar:Hide()
    end
    banner:Hide()
    panel.banner = banner

    local listFrame = CreateFrame("Frame", nil, panel)
    listFrame:SetSize(464, 300)
    anchor(listFrame, "TOPLEFT", panel, 8, -72)
    local function onListEnter() UI.listHovering = true end
    local function onListLeave()
      if listFrame.IsMouseOver and listFrame:IsMouseOver() then return end
      UI.listHovering = false
      if UI.listDirty then
        UI.listDirty = false
        if listFrame:IsShown() then UI.RefreshRide(true) end
      end
    end
    listFrame:EnableMouse(true)
    listFrame:SetScript("OnEnter", onListEnter)
    listFrame:SetScript("OnLeave", onListLeave)
    listFrame:SetScript("OnHide", function()
      UI.listHovering = false
      UI.listDirty = false
    end)
    if listFrame.EnableMouseWheel then
      listFrame:EnableMouseWheel(true)
      listFrame:SetScript("OnMouseWheel", function(_, delta)
        UI.driverScrollOffset = max(0, UI.driverScrollOffset - (delta or 0))
        UI.RefreshRide(true)
      end)
    end

    panel.listFrame = listFrame
    panel.rows = {}
    panel.driverScroll = anchor(
      UITheme.CreateScrollbar(listFrame, 8, 297, function(off)
        UI.driverScrollOffset = off
        UI.RefreshRide(true)
      end),
      "TOPRIGHT", listFrame, 0, 0
    )
    if panel.driverScroll.HookScript then panel.driverScroll:HookScript("OnLeave", onListLeave) end

    for idx = 1, 10 do
      local row = CreateFrame("Button", nil, listFrame, "BackdropTemplate")
      row:SetSize(464, 27)
      anchor(row, "TOPLEFT", listFrame, 0, -(idx - 1) * 30)
      UITheme.ApplyCard(row, false)
      row._lastW = 464
      row._lastSel = false
      row._lastFav = false
      row._lastLine = ""
      row._lastShowS = false
      row:SetScript("OnEnter", onListEnter)
      row:SetScript("OnLeave", onListLeave)
      row:SetScript("OnClick", function(self)
        local key = self.driverKey
        if not key or UI.selectedDriverKey == key then return end
        local prevKey = UI.selectedDriverKey
        UI.selectedDriverKey = key
        for i = 1, 10 do
          local r = panel.rows[i]
          if r and r.driverKey then
            if r.driverKey == prevKey and r._lastSel ~= false then
              r._lastSel = false
              UITheme.ApplyCard(r, false)
            elseif r.driverKey == key and r._lastSel ~= true then
              r._lastSel = true
              UITheme.ApplyCard(r, true)
            end
          end
        end
      end)

      row.blockBtn = anchor(
        makeBtn(row, "Block", 42, 20, function(self)
          if self.driver then Block.Add(self.driver.name, "driver", "", "ride_row") end
        end, "subtle", "Block Driver", "Hide driver locally."),
        "RIGHT", row, -6, 0
      )
      row.favBtn = anchorRel(
        makeBtn(row, "Fav", 42, 20, function(self)
          if self.driver then
            Rider.ToggleFav(self.driver.name)
            UI.RefreshRide(true)
          end
        end, "default", "Favorite", "Pin driver locally."),
        "RIGHT", row.blockBtn, "LEFT", -4, 0
      )
      row.actBtn = anchorRel(
        makeBtn(row, "Book", 56, 20, function(self)
          local drv = self.driver
          if not drv then return end
          if drv.readOnly then
            local chat = AdapterHost.Get("chat")
            if chat and chat.OpenWhisper then chat.OpenWhisper(drv.name, drv.dest) end
          elseif self._isMageAct or UI.mageOnlyFilter or drv.warlockOpen == false then
            if Rider.BookMageScroll then
              local ok, err = Rider.BookMageScroll(drv)
              if not ok and (err == "invalid" or err == "no_adapter" or err == "send_failed") then
                Print("Book failed: " .. Str(err, "error"))
              end
            end
          else
            local ok, err = Rider.BookDriver(drv)
            if not ok then Print("Book failed: " .. Str(err, "error")) end
          end
        end, "primary", "Book / Scroll / Whisper", "Book driver, request MageSS (Mage Scroll Service), or whisper [Chat] listing."),
        "RIGHT", row.favBtn, "LEFT", -4, 0
      )
      row.scrollBtn = anchorRel(
        makeBtn(row, "S", 22, 20, function(self)
          local drv = self.driver
          if drv and Rider.BookMageScroll then
            local ok, err = Rider.BookMageScroll(drv)
            if not ok and (err == "invalid" or err == "no_adapter" or err == "send_failed") then
              Print("Book failed: " .. Str(err, "error"))
            end
          end
        end, "blue", "Book MageSS", "Request Mage Scroll Service (Scroll of Liminal Passage)."),
        "RIGHT", row.actBtn, "LEFT", -4, 0
      )
      row.scrollBtn:Hide()

      for _, child in ipairs({ row.scrollBtn, row.actBtn, row.favBtn, row.blockBtn }) do
        if child.HookScript then
          child:HookScript("OnEnter", onListEnter)
          child:HookScript("OnLeave", onListLeave)
        end
      end
      row.text = makeClip(row, "", "GameFontHighlightSmall", 8, nil, row.actBtn, "LEFT", -6)
      row:Hide()
      panel.rows[idx] = row
    end

    panel.emptyLabel = makeClip(panel, "No drivers heard yet. Click Refresh or open Quick Ride.", "GameFontDisableSmall", 16, -94, nil, nil, -16)
    panel.moreLabel = makeClip(panel, "", "GameFontDisableSmall", 16, -380, nil, nil, -16)

    local actionBtn = CreateFrame("Button", "OpenSummonRideActionBtn", panel)
    actionBtn:SetSize(436, 46)
    anchor(actionBtn, "TOPLEFT", panel, 22, -408)
    actionBtn.text = makeLabel(actionBtn, "Quick Ride Summons", "GameFontNormalLarge", 0, 0, "CENTER")
    attachTooltip(
      actionBtn,
      function() return (UI.lastRidePlan and UI.lastRidePlan.title) or "Quick Ride Summons" end,
      function() return (UI.lastRidePlan and UI.lastRidePlan.sub) or "Select bookings with fair drivers." end
    )
    UITheme.ApplySummonButton(actionBtn)
    if actionBtn.sub then actionBtn.sub:SetText("Select bookings with fair drivers") end
    actionBtn:SetScript("OnClick", function()
      if actionBtn._osDimmed then return end
      if Rider.active then
        local plan = Rider.NextButtonPlan and Rider.NextButtonPlan()
        if plan and plan.kind == "mage_scroll" and not IsTestMode() then
          if UI.frame then setShown(UI.frame) end
          UI.SyncRiderHud()
          return
        end
        runRiderNextAction()
        return
      end
      if UI.rideMode == "qb_list" or UI.rideMode == "qb_map" then
        local qbm = OS.QuickBookMenu
        local loc = qbm and qbm.lastLoc
        if loc and loc.bestIsQr then
          Rider.QuickRideLocation(loc.key, loc.qrPrice)
        elseif loc and loc.canBookNormal then
          Rider.QuickBookLocation(loc.key, loc.normalBookPrice)
        end
        return
      end
      UI.SetRideMode("qb_list")
    end)
    panel.rideActionBtn = actionBtn
  end

  local function buildDrive(panel)
    panel.modeOverviewBtn = anchor(
      makeBtn(panel, "Setup", 230, 24, function()
        UI.driveMode = "overview"
        UI.RefreshDrive()
      end, "default", "Setup", "Configure Warlock shift, MageSS (Mage Scroll Service), and Clicker Crew."),
      "TOPLEFT", panel, 8, -6
    )
    panel.modeStatsBtn = anchor(
      makeBtn(panel, "Statistics", 230, 24, function()
        UI.driveMode = "stats"
        UI.RefreshDrive()
      end, "default", "Statistics", "View local driver statistics and earnings by service."),
      "TOPLEFT", panel, 242, -6
    )

    local overview = CreateFrame("Frame", nil, panel)
    overview:SetSize(480, 428)
    anchor(overview, "TOPLEFT", panel, 0, -34)
    panel.overviewWrap = overview

    local shiftCard = makeCard(overview, 464, 150, 8, 0)
    panel.shiftTitle = makeClip(shiftCard, "|cffc084fcWarlock Summon Setup|r", "GameFontNormalSmall", 10, -7, nil, nil, -140)
    local wlLbl = makeClip(shiftCard, "Warlock:", "GameFontHighlightSmall", 336, -8, nil, nil, -68)
    wlLbl:SetJustifyH("RIGHT")
    panel.warlockToggleBtn = anchor(
      makeBtn(
        shiftCard, "ON", 54, 18,
        function()
          if not OS.IsQuickRideEligible() then return end
          EnsureDB()
          Driver.SetWarlockEnabled(not (getDriverDb().warlockEnabled ~= false))
        end,
        "primary",
        "Warlock Summons",
        function()
          return OS.IsQuickRideEligible()
            and "Enable or disable Warlock Ritual of Summoning on this shift."
            or "Requires Warlock (level 20+)."
        end
      ),
      "TOPRIGHT", shiftCard, -10, -5
    )
    enableDisabledMotion(panel.warlockToggleBtn)

    makeClip(shiftCard, "Destination:", "GameFontHighlightSmall", 10, -30, nil, nil, -368)
    panel.destBox = anchor(makeBox(shiftCard, 224, 20), "TOPLEFT", shiftCard, 100, -26)
    panel.currentLocBtn = anchorRel(
      makeBtn(shiftCard, "Current Location", 122, 20, function()
        local zone = OS.Places.Current()
        if zone and zone ~= "" then
          panel.destBox:SetText(zone)
          Driver.UpdateShiftFields(zone, nil, nil)
        else
          Print("Could not read your current zone.")
        end
      end, "default", "Use Current Location", "Fill Destination with your current WoW zone or subzone."),
      "LEFT", panel.destBox, "RIGHT", 6, 0
    )

    makeClip(shiftCard, "Price:", "GameFontHighlightSmall", 10, -54, nil, nil, -368)
    panel.priceBox = anchor(makeBox(shiftCard, 100, 20), "TOPLEFT", shiftCard, 100, -50)
    makeClip(shiftCard, "e.g. 1g, 50s, 0", "GameFontDisableSmall", 206, -54, nil, nil, -140)
    panel.compBtn = anchor(
      makeBtn(shiftCard, "Check competition", 124, 20, function() UI.ToggleCompetitionModal() end, "default", "Check competition", "See other active summon drivers and compare prices."),
      "TOPRIGHT", shiftCard, -10, -50
    )

    makeClip(shiftCard, "Note:", "GameFontHighlightSmall", 10, -78, nil, nil, -368)
    panel.noteBox = anchor(makeBox(shiftCard, 352, 20), "TOPLEFT", shiftCard, 100, -74)

    makeClip(shiftCard, "Quick Rides:", "GameFontHighlightSmall", 10, -102, nil, nil, -368)
    makeClip(shiftCard, "Free or 10s - 2g", "GameFontDisableSmall", 100, -102, nil, nil, -92)
    panel.qrOptInBtn = anchor(
      makeBtn(shiftCard, "OFF", 76, 20, function()
        EnsureDB()
        Driver.SetAcceptQuickRides(not (getDriverDb().acceptQuickRides == true))
        syncQuickRideBtn(panel.qrOptInBtn, "ON", "OFF")
      end, "subtle", "Quick Rides", qrEligibleTooltip),
      "TOPRIGHT", shiftCard, -10, -98
    )
    enableDisabledMotion(panel.qrOptInBtn)

    makeClip(shiftCard, "Whisper Services:", "GameFontHighlightSmall", 10, -126, nil, nil, -352)
    makeClip(shiftCard, "Auto-whisper /Services WTB posts", "GameFontDisableSmall", 116, -126, nil, nil, -92)
    panel.wbSetupBtn = anchor(
      makeBtn(shiftCard, "OFF", 76, 20, function()
        EnsureDB()
        getDriverDb().whisperBack = not getDriverDb().whisperBack
        UI.RefreshDrive()
      end, "subtle", "Whisper Services", "Watches /Services chat only. When a player posts 'WTB summon' for your destination, auto-whispers your price & keyword (1x/player/hr, >=8s gap). When they whisper your keyword back, OpenSummons queues/auto-invites them."),
      "TOPRIGHT", shiftCard, -10, -122
    )

    local mageCard = makeCard(overview, 464, 86, 8, -156)
    makeClip(mageCard, "|cff38bdf8MageSS (Mage Scroll Service)|r", "GameFontNormalSmall", 10, -7, nil, nil, -190)
    panel.mageRestBadge = makeClip(mageCard, "", "GameFontHighlightSmall", 280, -8, nil, nil, -70)
    panel.mageRestBadge:SetJustifyH("RIGHT")
    panel.mageScrollBtn = anchor(
      makeBtn(mageCard, "OFF", 54, 18, function()
        EnsureDB()
        Driver.SetMageScrollEnabled(not (getDriverDb().mageScrollEnabled == true))
      end, "subtle", "MageSS (Mage Scroll Service)", "Allow Mages to teleport to you with Scroll of Liminal Passage while you are Resting."),
      "TOPRIGHT", mageCard, -10, -5
    )

    local mageInfo = createFs(mageCard, "GameFontDisableSmall")
    anchor(mageInfo, "TOPLEFT", mageCard, 10, -26)
    anchor(mageInfo, "TOPRIGHT", mageCard, -10, -26)
    mageInfo:SetWidth(444)
    mageInfo:SetWordWrap(true)
    mageInfo:SetJustifyH("LEFT")
    mageInfo:SetText("Mages can teleport with a scroll towards a City or Inn, wanna help? (Scroll of Liminal Passage)")

    local function parsePriceInput(raw)
      local copper = OS.ParseMoney(raw)
      local low = raw:lower()
      local isFree = low == ""
        or low:find("^0+%.?0*%s*[gsc]?$") ~= nil
        or low:find("^0+%s*g%s+0+%s*s$") ~= nil
        or low:find("free", 1, true) ~= nil
        or low:find("ask", 1, true) ~= nil
      return copper, (copper > 0 or isFree)
    end

    local function resetMagePriceBox()
      EnsureDB()
      local copper = max(0, floor(Num(getDriverDb().mageScrollPrice, 0)))
      local label = copper > 0 and FormatMoney(copper) or "FREE"
      panel._lastDbMagePrice = label
      panel.magePriceBox:SetText(label)
      UI.RefreshDrive()
    end

    local function commitMagePrice()
      EnsureDB()
      local raw = Sanitize(panel.magePriceBox:GetText(), 24)
      local copper, valid = parsePriceInput(raw)
      if not valid then
        Print("Invalid MageSS Price '" .. raw .. "' — use e.g. 50s, 1g, or FREE.")
        resetMagePriceBox()
        return false
      end
      Driver.SetMageScrollPrice(copper)
      resetMagePriceBox()
      return true
    end

    makeClip(mageCard, "Price:", "GameFontHighlightSmall", 10, -60, nil, nil, -368)
    panel.magePriceBox = anchor(makeBox(mageCard, 94, 20, commitMagePrice, resetMagePriceBox), "TOPLEFT", mageCard, 100, -57)
    panel.mageFreeBtn = anchor(
      makeBtn(mageCard, "FREE", 52, 20, function()
        EnsureDB()
        panel.magePriceBox._osEsc = true
        panel.magePriceBox:ClearFocus()
        panel.magePriceBox._osEsc = nil
        Driver.SetMageScrollPrice(0)
        panel._lastDbMagePrice = "FREE"
        panel.magePriceBox:SetText("FREE")
      end, "default", "Free MageSS", "Set MageSS (Mage Scroll Service) price to FREE (0c)."),
      "TOPLEFT", mageCard, 200, -57
    )
    makeClip(mageCard, "HUD:", "GameFontHighlightSmall", 260, -60, nil, nil, -170)
    panel.hudLayoutBtn = anchor(
      makeBtn(mageCard, "All-in-One", 156, 20, function()
        EnsureDB()
        Driver.SetHudLayout(isSplitHud() and "allinone" or "split")
      end, "default", "Driver HUD Layout", "All-in-One uses one Mini HUD. Split HUD adds a separate blue MageSS HUD beside the Warlock HUD."),
      "TOPRIGHT", mageCard, -10, -57
    )

    local crewCard = makeCard(overview, 464, 124, 8, -248)
    makeClip(crewCard, "|cffc084fcClicker Crew|r", "GameFontNormalSmall", 10, -7, nil, nil, -112)
    panel.inviteCrewBtn = anchor(
      makeBtn(crewCard, "Invite Crew", 96, 20, function()
        local count, err = Driver.InviteCrew()
        if count and count > 0 then
          Print("Invited " .. count .. " crew member(s).")
        elseif err then
          Print("Invite Crew failed: " .. err)
        end
      end, "default", "Invite Crew", "Invite listed clicker crew to party/raid."),
      "TOPRIGHT", crewCard, -10, -5
    )

    local function submitCrewAdd()
      local ok, err = Driver.AddCrew(panel.crewBox:GetText())
      if ok then
        panel.crewBox:SetText("")
      else
        Print("Crew add failed: " .. Str(err, "error"))
      end
    end

    panel.crewBox = anchor(makeBox(crewCard, 386, 20), "TOPLEFT", crewCard, 10, -27)
    panel.crewBox:SetScript("OnEnterPressed", function(self)
      submitCrewAdd()
      self:ClearFocus()
    end)
    panel.addCrewBtn = anchorRel(
      makeBtn(crewCard, "Add", 52, 20, submitCrewAdd, "default", "Add Crew", "Add clicker character name (max 3)."),
      "LEFT", panel.crewBox, "RIGHT", 6, 0
    )
    panel.crewEmptyLabel = makeClip(crewCard, "Add up to 3 clicker names (Friends/Guild for pre-invite online status).", "GameFontDisableSmall", 12, -62, nil, nil, -12)
    panel.crewRows = {}
    for idx = 1, 3 do
      local row = makeCard(crewCard, 444, 20, 10, -52 - (idx - 1) * 23, PALETTE.cardSubBg, PALETTE.btnBorder)
      row.rmBtn = anchor(
        makeBtn(row, "x", 20, 16, function(self) if self.crewName then Driver.RemoveCrew(self.crewName) end end, "danger", "Remove Crew", "Remove clicker from list."),
        "RIGHT", row, -3, 0
      )
      row.statusBadge = anchorRel(createFs(row, "GameFontHighlightSmall"), "RIGHT", row.rmBtn, "LEFT", -8, 0)
      row.statusBadge:SetWidth(60)
      row.statusBadge:SetJustifyH("RIGHT")
      row.text = makeClip(row, "", "GameFontHighlightSmall", 8, nil, row.statusBadge, "LEFT", -8)
      row:Hide()
      panel.crewRows[idx] = row
    end

    local startBtn = CreateFrame("Button", nil, overview)
    startBtn:SetSize(436, 44)
    anchor(startBtn, "TOPLEFT", overview, 22, -378)
    startBtn.text = makeLabel(startBtn, "Start Summon Service", "GameFontNormalLarge", 0, 0, "CENTER")
    attachTooltip(startBtn, "Start / Return", "Open the Mini HUD as your only active shift window.")
    UITheme.ApplySummonButton(startBtn)
    if startBtn.sub then startBtn.sub:SetText("Opens Mini HUD & Summon Portal") end
    startBtn:SetScript("OnClick", function()
      EnsureDB()
      local eligible = OS.IsQuickRideEligible()
      local wlOn = (getDriverDb().warlockEnabled ~= false and eligible)
      local mageOn = (getDriverDb().mageScrollEnabled == true)
      if not wlOn and not mageOn then
        Print(
          eligible
            and "Enable Warlock Summons or MageSS (Mage Scroll Service) in Drive Setup first."
            or "Warlock Summons require a Warlock (level 20+). Enable MageSS (Mage Scroll Service) to host Resting Mages."
        )
        return
      end
      if not wlOn and mageOn and Driver and isFunc(Driver.CanInvite) and not Driver.CanInvite() then
        local msg = "Only the party leader (or solo) can start MageSS."
        Print(msg)
        if UIErrorsFrame and isFunc(UIErrorsFrame.AddMessage) then
          pcall(UIErrorsFrame.AddMessage, UIErrorsFrame, msg, 1, 0.25, 0.25)
        end
        return
      end

      local dest = Sanitize(panel.destBox:GetText(), 40)
      local rawPrice = Sanitize(panel.priceBox:GetText(), 24)
      local note = Sanitize(panel.noteBox:GetText(), 48)
      local rawMagePrice = Sanitize(panel.magePriceBox:GetText(), 24)
      if dest == "" then
        Print("Enter a Destination or click Current Location first.")
        return
      end

      local sumCopper
      if wlOn then
        local parsed, valid = parsePriceInput(rawPrice)
        if not valid then
          Print("Invalid Price '" .. rawPrice .. "' — use e.g. 1g, 1g 50s, or 0 for free.")
          return
        end
        sumCopper = parsed
      end

      local mageCopper
      if mageOn then
        local parsed, valid = parsePriceInput(rawMagePrice)
        if not valid then
          Print("Invalid MageSS Price '" .. rawMagePrice .. "' — use e.g. 50s, 1g, or FREE.")
          return
        end
        mageCopper = parsed
      end

      panel.magePriceBox._osEsc = true
      clearFocusAll({ panel.destBox, panel.priceBox, panel.noteBox, panel.crewBox, panel.magePriceBox })
      panel.magePriceBox._osEsc = nil
      panel._lastDbDest = nil
      panel._lastDbPrice = nil
      panel._lastDbNote = nil
      panel._lastDbMagePrice = nil
      if mageCopper ~= nil then Driver.SetMageScrollPrice(mageCopper) end
      if UI.frame then setShown(UI.frame) end
      if Driver.state == "closed" then
        Driver.Open(dest, sumCopper, nil, note)
      elseif not Driver.UpdateShiftFields(dest, sumCopper, note) then
        UI.SyncCastButton()
      end
    end)
    panel.startServiceBtn = startBtn
    buildStatsPanel(panel)
  end

  local function buildNetworks(panel)
    panel.rows = {}
    for idx = 1, 8 do
      local row = makeCard(panel, 464, 48, 8, -8 - (idx - 1) * 53)
      row.toggleBtn = anchor(
        makeBtn(row, "Toggle", 72, 24, function(self)
          if not self.adapterId then return end
          if InCombat() or IsRestricted() then
            Print("Finish combat/restriction before toggling networks.")
            return
          end
          AdapterHost.SetEnabled(self.adapterId, not AdapterHost.IsEnabled(self.adapterId))
        end, "default", "Toggle Adapter", "Enable or disable network adapter."),
        "RIGHT", row, -10, 0
      )
      row.chBtn = anchorRel(
        makeBtn(row, "CH", 34, 24, function(self)
          local aid = self.adapterId or row.aid
          if aid then UI.ToggleChannelsModal(aid) end
        end, "default", "Channels", "Inspect live/next channels, WoW slots, and activity."),
        "RIGHT", row.toggleBtn, "LEFT", -6, 0
      )
      setShown(row.chBtn)
      row.fixBtn = anchorRel(
        makeBtn(row, "Fix", 54, 24, function(self)
          if self.fix then runConnectionFix(self.fix) end
        end, "warn", "Fix Network", "Run one-click fix for this network."),
        "RIGHT", row.chBtn, "LEFT", -6, 0
      )
      setShown(row.fixBtn)
      row.title = makeClip(row, "", "GameFontNormal", 10, -8, nil, nil, -188)
      row.meta = makeClip(row, "", "GameFontDisableSmall", 10, -27, nil, nil, -188)
      row._lastRI = -188
      setShown(row)
      panel.rows[idx] = row
    end
  end

  local function buildBlocklist(panel)
    local ROLES = { "both", "driver", "rider" }
    local topCard = makeCard(panel, 464, 62, 8, -6)
    makeLabel(topCard, "Name:", "GameFontHighlightSmall", 8, -13)
    panel.nameBox = anchor(makeBox(topCard, 156, 22), "TOPLEFT", topCard, 50, -8)
    makeLabel(topCard, "Role:", "GameFontHighlightSmall", 214, -13)
    panel.roleBtn = anchor(
      makeBtn(topCard, "both", 68, 22, function()
        UI.blockRoleIdx = (UI.blockRoleIdx % #ROLES) + 1
        panel.roleBtn.text:SetText(ROLES[UI.blockRoleIdx])
      end, "default", "Block Role", "Cycle both / driver / rider."),
      "TOPLEFT", topCard, 248, -8
    )
    panel.addBtn = anchor(
      makeBtn(topCard, "Add Block", 132, 22, function()
        local ok, err = Block.Add(panel.nameBox:GetText(), ROLES[UI.blockRoleIdx] or "both", panel.noteBox:GetText(), "manual")
        if ok then
          panel.nameBox:SetText("")
          panel.noteBox:SetText("")
        else
          Print("Block failed: " .. Str(err, "invalid"))
        end
      end, "primary", "Add Block", "Add player to local blocklist (silent drop)."),
      "TOPLEFT", topCard, 324, -8
    )
    makeLabel(topCard, "Note:", "GameFontHighlightSmall", 8, -39)
    panel.noteBox = anchor(makeBox(topCard, 266, 22), "TOPLEFT", topCard, 50, -34)
    panel.clearLetDownBtn = anchor(
      makeBtn(topCard, "Clear Let-Downs", 132, 22, function()
        Rider.ClearLetDown()
        Print("Cleared local let-down penalties.")
        UI.RefreshBlocklist()
      end, "subtle", "Clear Let-Downs", "Clear active 24h let-down penalties."),
      "TOPLEFT", topCard, 324, -34
    )

    panel.letDownLabel = makeClip(panel, "", "GameFontDisableSmall", 10, -76, nil, nil, -10)
    local listFrame = CreateFrame("Frame", nil, panel)
    listFrame:SetSize(464, 290)
    anchor(listFrame, "TOPLEFT", panel, 8, -96)
    if listFrame.EnableMouseWheel then
      listFrame:EnableMouseWheel(true)
      listFrame:SetScript("OnMouseWheel", function(_, delta)
        UI.blockScrollOffset = max(0, UI.blockScrollOffset - (delta or 0))
        UI.RefreshBlocklist()
      end)
    end

    panel.rows = {}
    for idx = 1, 9 do
      local row = makeCard(listFrame, 464, 28, 0, -(idx - 1) * 32)
      row.unblockBtn = anchor(
        makeBtn(row, "Unblock", 66, 20, function(self)
          if self.entryKey or self.entryName then Block.Remove(self.entryKey or self.entryName) end
        end, "default", "Unblock", "Remove from blocklist."),
        "RIGHT", row, -6, 0
      )
      row.text = makeClip(row, "", "GameFontHighlightSmall", 8, nil, row.unblockBtn, "LEFT", -6)
      setShown(row)
      panel.rows[idx] = row
    end

    panel.emptyLabel = makeClip(panel, "Blocklist is empty.", "GameFontDisableSmall", 16, -110, nil, nil, -16)
    panel.moreLabel = makeClip(panel, "", "GameFontDisableSmall", 24, -418, nil, nil, -24)
  end

  local function buildSettings(panel)
    local RULESETS = { "", "EU-PvE", "EU-PvP", "EU-RP", "EU-RP-PvP", "EU-HC", "US-PvE", "US-PvP", "US-RP", "US-RP-PvP", "US-HC" }
    local SEATS_MODES = { "auto", "raid", "manual" }
    local card = makeCard(panel, 464, 436, 8, -2)
    makeClip(card, "OpenSummons Settings (saved locally per account):", "GameFontNormal", 12, -6, nil, nil, -12)

    local function addToggle(col, y, label, tip, keyOrGetter, modeOrSetter)
      makeClip(card, label, "GameFontHighlightSmall", col == 0 and 12 or 237, y - 3, nil, nil, col == 0 and -288 or -63)
      local btn = makeBtn(card, "ON", 46, 17, function()
        if type(keyOrGetter) == "string" then
          local tbl = modeOrSetter < 2 and OS.db.rider or getDriverDb()
          if modeOrSetter % 2 == 1 then
            tbl[keyOrGetter] = (tbl[keyOrGetter] == false)
          else
            tbl[keyOrGetter] = not tbl[keyOrGetter]
          end
        else
          modeOrSetter(not keyOrGetter())
        end
        UI.RefreshSettings()
      end, "default", label, tip)
      return col == 0 and anchor(btn, "TOPLEFT", card, 181, y) or anchor(btn, "TOPRIGHT", card, -12, y)
    end

    panel.autoInviteBtn = addToggle(
      0, -22, "Auto-Invite Riders", "Invite incoming riders automatically when Available.",
      function() return getDriverDb().autoInvite ~= false end,
      function(val)
        Driver.SetAutoInvite(val)
        if UI.panels and UI.panels.drive then syncQuickRideBtn(UI.panels.drive.qrOptInBtn, "ON", "OFF") end
      end
    )
    panel.whisperBackBtn = addToggle(
      1, -22, "Whisper Services", "Watches /Services chat only. When a player posts 'WTB summon' for your destination, auto-whispers your price & keyword (1x/player/hr, >=8s gap). When they whisper your keyword back, OpenSummons queues/auto-invites them.",
      function() return not not getDriverDb().whisperBack end,
      function(val)
        getDriverDb().whisperBack = val
        if UI.miniHud and UI.miniHud:IsShown() then refreshMiniHud() end
      end
    )
    panel.autoThankBtn = addToggle(0, -41, "Auto-Thank Driver (Rider)", "Whisper thanks on Thank & Leave click.", "autoThank", 1)
    panel.soundsBtn = addToggle(1, -41, "Alert Sounds & Flash", "Sound & flash on request, invite, summon.", "sounds", 2)
    panel.autoPauseBtn = addToggle(
      0, -60, "Auto-Pause Driver Shift", "Auto-pause on combat, death, shards, AFK, taxi, instance.",
      function() return not not getDriverDb().autoPause end,
      function(val)
        getDriverDb().autoPause = val
        Driver.EvaluateAutoPause()
      end
    )
    panel.autoLeaveBtn = addToggle(1, -60, "Auto-Leave Party on Cancel", "Leave group automatically when clicking Cancel.", "autoLeaveOnCancel", 0)
    panel.partyCalloutBtn = addToggle(
      0, -79, "Party Callout in Macro", "Append /p callout trimmed first to <=255B.",
      function() return not not getDriverDb().partyCallout end,
      function(val)
        getDriverDb().partyCallout = val
        UI.SyncCastButton()
      end
    )
    panel.minimapBtn = addToggle(
      1, -79, "Show Minimap Button", "Show/hide minimap icon (/os minimap).",
      function() return OS.db.ui.showMinimap ~= false end,
      function(val)
        if OS.MinimapButton then OS.MinimapButton.SetShown(val) else OS.db.ui.showMinimap = val end
      end
    )
    panel.mapPinsBtn = addToggle(
      0, -98, "Show World Map Pins", "Show OpenSummons logo pins on World Map (/os mappins).",
      function() return OS.db.ui.showMapPins ~= false end,
      function(val)
        OS.db.ui.showMapPins = val
        if OS.WorldMapPins and OS.WorldMapPins.Refresh then OS.WorldMapPins.Refresh() end
      end
    )
    makeClip(card, "Map icon size", "GameFontHighlightSmall", 237, -101, nil, nil, -112)
    panel.mapIconSizeBtn = anchor(
      makeBtn(card, "Large Pin", 94, 17, function()
        EnsureDB()
        local cur = Str(OS.db.ui.mapIconSize, "large"):lower()
        OS.db.ui.mapIconSize = (cur == "small") and "logo" or ((cur == "logo") and "large" or "small")
        if OS.WorldMapPins and OS.WorldMapPins.Refresh then OS.WorldMapPins.Refresh() end
        UI.RefreshSettings()
      end, "default", "Map icon size", "Cycle World Map pin style: Large Pin / Small Pin / Logo."),
      "TOPRIGHT", card, -12, -98
    )

    panel.driverAutoTradeBtn = addToggle(
      0, -117, "Auto-Open Trade (Driver)",
      "Automatically open trade when a paid rider arrives (never puts gold or accepts).",
      "autoTrade", 3
    )
    panel.riderAutoTradeBtn = addToggle(
      1, -117, "Auto-Open Trade (Rider)",
      "Automatically open trade with your driver after arriving (never puts gold or accepts).",
      "autoTrade", 1
    )
    panel.autoAcceptMageScrollBtn = addToggle(
      0, -136, "Auto-Teleport (MageSS)",
      "ON: auto-accepts MageSS scroll teleport popup. OFF: click Accept Summon manually.",
      "autoAcceptMageScroll", 1
    )

    makeClip(card, "Realm Ruleset", "GameFontHighlightSmall", 12, -162, nil, nil, -108)
    panel.rulesetBtn = anchor(
      makeBtn(card, "Auto", 78, 20, function()
        EnsureDB()
        local cur, nextVal = Str(getDriverDb().ruleset, ""), RULESETS[1]
        for i = 1, #RULESETS do
          if RULESETS[i]:lower() == cur:lower() then
            nextVal = RULESETS[(i % #RULESETS) + 1]
            break
          end
        end
        getDriverDb().ruleset = nextVal
        if OS.ClearOtherRuleset then OS.ClearOtherRuleset() end
        if AdapterHost and AdapterHost.RemoveDriver then
          for _, drv in ipairs(AdapterHost.GetDrivers("", true)) do
            local name = drv.rawName or drv.name
            for _, aid in ipairs({ "native", "wuber", "wyft", "sumunion" }) do
              AdapterHost.RemoveDriver(aid, name)
            end
          end
        end
        if AdapterHost and AdapterHost.PingAll then AdapterHost.PingAll(true) end
        if Driver.IsBroadcasting() then AdapterHost.BroadcastShift(Driver.GetShift()) end
        UI.RefreshSettings()
      end, "default", "Realm Ruleset", "Cycle Auto / EU-PvE..US-HC ruleset code."),
      "TOPRIGHT", card, -12, -158
    )

    makeClip(card, "Seats Mode", "GameFontHighlightSmall", 12, -186, nil, nil, -168)
    panel.seatsModeBtn = anchor(
      makeBtn(card, "Auto", 78, 20, function()
        EnsureDB()
        local cur, nextVal = Str(getDriverDb().seatsMode, "auto"):lower(), SEATS_MODES[1]
        for i = 1, #SEATS_MODES do
          if SEATS_MODES[i] == cur then
            nextVal = SEATS_MODES[(i % #SEATS_MODES) + 1]
            break
          end
        end
        Driver.SetSeatsMode(nextVal)
        UI.RefreshSettings()
      end, "default", "Seats Mode", "Auto detects party (5) / raid (40); Manual uses the count beside it."),
      "TOPRIGHT", card, -62, -182
    )

    local settingsBoxes = {}
    local function addTrackedBox(...)
      local box = makeBox(...)
      settingsBoxes[#settingsBoxes + 1] = box
      return box
    end

    panel.seatsBox = anchor(
      addTrackedBox(card, 42, 20, function(self)
        local n = floor(Num(self:GetText(), -1))
        if n >= 0 then Driver.SetSeats(n) end
        UI.RefreshSettings()
      end),
      "TOPRIGHT", card, -12, -182
    )

    local function saveMinShards()
      EnsureDB()
      getDriverDb().minShards = max(0, floor(Num(panel.minShardsBox:GetText(), 1)))
      Driver.EvaluateAutoPause()
    end

    local function saveAdCooldown()
      EnsureDB()
      getDriverDb().adCooldown = max(300, min(1800, floor(Num(panel.adCooldownBox:GetText(), 900))))
    end

    local function saveKeyword()
      EnsureDB()
      local kw = Sanitize(panel.kwBox:GetText(), 20)
      if kw ~= "" then getDriverDb().whisperKeyword = kw end
    end

    local function saveAggWords()
      EnsureDB()
      local words = Sanitize(panel.aggWordsBox:GetText(), 120)
      getDriverDb().aggressiveWords = words ~= "" and words or "sum, summ, +, +1, 1+, 1, inv"
    end

    makeLabel(card, "Min Shards:", "GameFontHighlightSmall", 12, -210)
    panel.minShardsBox = anchor(addTrackedBox(card, 38, 20, function() saveMinShards(); UI.RefreshSettings() end), "TOPLEFT", card, 84, -207)
    makeLabel(card, "CD(s):", "GameFontHighlightSmall", 132, -210)
    panel.adCooldownBox = anchor(addTrackedBox(card, 52, 20, function() saveAdCooldown(); UI.RefreshSettings() end), "TOPLEFT", card, 170, -207)
    makeLabel(card, "Whisper word:", "GameFontHighlightSmall", 232, -210)
    panel.kwBox = anchor(addTrackedBox(card, 134, 20, function() saveKeyword(); UI.RefreshSettings(); UI.SyncCastButton() end), "TOPRIGHT", card, -12, -207)

    makeClip(card, "Aggressive whispers:", "GameFontHighlightSmall", 12, -234, nil, nil, -334)
    panel.aggWhispBtn = anchor(
      makeBtn(card, "OFF", 44, 20, function()
        EnsureDB()
        getDriverDb().aggressiveWhispers = not (getDriverDb().aggressiveWhispers == true)
        UI.RefreshSettings()
      end, "subtle", "Aggressive Whispers", "Also accept whispers containing any comma-separated word below (ignores '?' and thanks/cancel)."),
      "TOPLEFT", card, 132, -231
    )
    makeClip(card, "Words:", "GameFontHighlightSmall", 184, -234, nil, nil, -240)
    panel.aggWordsBox = anchor(addTrackedBox(card, 224, 20, function() saveAggWords(); UI.RefreshSettings() end), "TOPRIGHT", card, -12, -231)

    makeClip(card, "Custom Messages", "GameFontHighlightSmall", 12, -262, nil, nil, -154)
    panel.customMsgsBtn = anchor(
      makeBtn(card, "Custom Messages", 134, 22, function() UI.ToggleMessagesModal() end, "default", "Custom Messages", "Edit ad, whisper-back, invite, party & thank-you messages."),
      "TOPRIGHT", card, -12, -258
    )
    makeClip(card, "Alert Sounds", "GameFontHighlightSmall", 12, -288, nil, nil, -154)
    panel.soundsModalBtn = anchor(
      makeBtn(card, "Sounds...", 134, 22, function() UI.ToggleSoundsModal() end, "default", "Alert Sounds", "Configure alert cue, audio channel, Focus Sound & WoW volume (/os sounds)."),
      "TOPRIGHT", card, -12, -284
    )
    makeClip(card, "Resize HUDs", "GameFontHighlightSmall", 12, -314, nil, nil, -154)
    panel.resizeHudsBtn = anchor(
      makeBtn(card, "Resize HUDs", 134, 22, function() UI.ToggleResizeMode() end, "default", "Resize HUDs", "Resize Main Panel, Driver HUD, and Rider HUD with live previews (/os resize)."),
      "TOPRIGHT", card, -12, -310
    )

    panel.saveBtn = anchor(
      makeBtn(card, "Save Settings", 112, 24, function()
        clearFocusAll(settingsBoxes)
        saveMinShards()
        saveAdCooldown()
        saveKeyword()
        saveAggWords()
        Print("Settings saved.")
        UI.RefreshAll()
      end, "primary", "Save Settings", "Apply numeric and keyword settings."),
      "TOPLEFT", card, 12, -340
    )
    panel.historyLabel = makeClip(card, "", "GameFontNormalSmall", 136, -346, nil, nil, -12)

    makeClip(card, "Test Mode (UI Sandbox)", "GameFontHighlightSmall", 12, -376, nil, nil, -108)
    panel.testModeBtn = anchor(
      makeBtn(card, "OFF", 78, 20, function() OS.TestMode.SetEnabled(not IsTestMode()) end, "subtle", "Test Mode (UI Sandbox)", "Seed local synthetic drivers to test UI without sending network traffic (/os testmode)."),
      "TOPRIGHT", card, -12, -372
    )
    makeClip(card, "Keybindings: ESC -> Key Bindings -> AddOns -> OpenSummons", "GameFontDisableSmall", 12, -402, nil, nil, -12)
  end

  function UI.Create()
    if UI.frame or not isFunc(CreateFrame) then return UI.frame end
    local frame = CreateFrame("Frame", "OpenSummonMainFrame", UIParent, "BackdropTemplate")
    frame:SetSize(520, 580)
    restoreMainWindowPos(frame)
    frame:SetFrameStrata("DIALOG")
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:SetClampedToScreen(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", function(self)
      self._dragging = true
      self:StartMoving()
    end)
    frame:SetScript("OnDragStop", function(self)
      self._dragging = false
      self:StopMovingOrSizing()
      if not UI.resizeMode then saveMainWindowPos(self) end
    end)
    hookOnHide(frame, function(self)
      local wasDragging = self._dragging
      self._dragging = false
      safeStopMoving(self)
      if wasDragging and not UI.resizeMode then saveMainWindowPos(self) end
    end)

    UITheme.ApplyWindowChrome(frame)
    UITheme.ApplyHeader(frame)

    local testBadge = CreateFrame("Frame", nil, frame, "BackdropTemplate")
    testBadge:SetSize(48, 18)
    if frame._osHeader and frame._osHeader.title then
      anchorRel(testBadge, "LEFT", frame._osHeader.title, "RIGHT", 8, 0)
    else
      anchor(testBadge, "TOPLEFT", frame, 240, -30)
    end
    PaintBackdrop(testBadge, PALETTE.warnBg, PALETTE.warnBorder)
    testBadge.text = makeLabel(testBadge, "|cfffbbf24[TEST]|r", "GameFontHighlightSmall", 0, 0, "CENTER")
    testBadge:Hide()
    UI.testBadge = testBadge

    UI.connBtn = anchor(
      makeBtn(frame, "..", 24, 24, function() UI.ToggleReachModal() end, "warn", "Connection Status", "Click to open Connection & Fix diagnostics."),
      "TOPRIGHT", frame, -74, -27
    )
    anchor(
      makeBtn(frame, "X", 24, 24, function()
        setShown(frame)
        UI.SyncCastButton()
        UI.SyncRiderHud()
      end, "danger", "Close", "Hide OpenSummons."),
      "TOPRIGHT", frame, -44, -27
    )

    local tabStrip = frame:CreateTexture(nil, "BACKGROUND", nil, -3)
    UITheme.SetSolid(tabStrip, { 0.06, 0.055, 0.048, 1 })
    anchor(tabStrip, "TOPLEFT", frame, 18, -61)
    anchor(tabStrip, "TOPRIGHT", frame, -18, -61)
    tabStrip:SetHeight(34)

    local tabDivider = frame:CreateTexture(nil, "BORDER", nil, 1)
    UITheme.SetSolid(tabDivider, { 0.62, 0.52, 0.3, 0.9 })
    anchor(tabDivider, "TOPLEFT", frame, 18, -95)
    anchor(tabDivider, "TOPRIGHT", frame, -18, -95)
    tabDivider:SetHeight(1)

    UI.tabs = {}
    UI.panels = {}
    local tabSpecs = {
      { "ride", "Ride", 26, 54, "Browse drivers and book summons." },
      { "drive", "Drive", 86, 58, "Run a Warlock shift, crew, and queue." },
      { "networks", "Networks", 150, 78, "Enable or disable summon networks." },
      { "blocklist", "Blocklist (0)", 322, 96, "Manage local blocklist and let-downs." },
      { "settings", "Settings", 424, 68, "Configure alerts, ruleset, and templates." },
    }
    for idx = 1, #tabSpecs do
      local spec = tabSpecs[idx]
      UI.tabs[spec[1]] = anchor(
        makeBtn(frame, spec[2], spec[4], 32, function() UI.ShowTab(spec[1]) end, "tab", spec[2], spec[5]),
        "TOPLEFT", frame, spec[3], -62
      )
      local panel = CreateFrame("Frame", nil, frame)
      panel:SetSize(480, 462)
      anchor(panel, "TOPLEFT", frame, 20, -98)
      panel:Hide()
      UI.panels[spec[1]] = panel
    end

    buildRide(UI.panels.ride)
    local qbm = OS.QuickBookMenu
    if qbm and qbm.Build then qbm.Build(UI.panels.ride) end
    buildDrive(UI.panels.drive)
    buildNetworks(UI.panels.networks)
    buildBlocklist(UI.panels.blocklist)
    buildSettings(UI.panels.settings)

    frame:Hide()
    UI.frame = frame
    ensureCastBtn(false)
    if isSplitHud() then ensureCastBtn(true) end
    UI.SyncRiderHud()
    refreshTabs()
    UI.RefreshTestBadge()
    UI.RefreshConnectionBadge()
    return frame
  end
end

-- ==== Event Bus, WoW Events & Periodic Ticker ====

-- Debounce DRIVERS_CHANGED (0.2s) with both outer and inner :IsShown() guards
-- so hidden windows/modals schedule zero timers and perform zero refreshes.
do
  local driversPending = false

  local function flushDriversChanged()
    driversPending = false
    local compShown = UI.compModal and UI.compModal:IsShown()
    if not (isMainShown() or (UI.reachModal and UI.reachModal:IsShown()) or compShown) then return end
    refreshConnThrottled()
    if isMainShown() and UI.activeTab == "ride" then UI.RefreshRide() end
    if compShown then UI.RefreshCompetitionModal() end
  end

  OS.On("DRIVERS_CHANGED", function()
    if UI.channelsModal and UI.channelsModal:IsShown() then UI.RefreshChannelsModal() end
    if driversPending then return end
    if not (isMainShown() or (UI.reachModal and UI.reachModal:IsShown()) or (UI.compModal and UI.compModal:IsShown())) then
      return
    end
    driversPending = true
    OS.After(0.2, flushDriversChanged)
  end)
end

OS.On("DEMAND_CHANGED", function()
  if isMainShown() and UI.activeTab == "ride" and (UI.rideMode == "qb_list" or UI.rideMode == "qb_map") then
    UI.RefreshRide()
  end
end)

OS.On("RIDER_CHANGED", function()
  local qbm = OS.QuickBookMenu
  if qbm then qbm._cache = nil end
  local rideId = Rider.active and (Rider.active.id or Rider.active) or nil
  if rideId and rideId ~= UI.lastRideId and isMainShown() then setShown(UI.frame) end
  UI.lastRideId = rideId
  UI.SyncRiderHud()
  if isMainShown() and UI.activeTab == "ride" then UI.RefreshRide(true) end
  refreshSoundsIfShown()
end)

OS.On("DRIVER_CHANGED", function()
  refreshConnThrottled()
  if isMainShown() and UI.activeTab == "drive" then
    UI.RefreshDrive()
  else
    UI.SyncCastButton()
  end
  if UI.compModal and UI.compModal:IsShown() then UI.RefreshCompetitionModal() end
  refreshSoundsIfShown()
end)

OS.On("NETWORKS_CHANGED", function()
  refreshConnThrottled(true)
  if isMainShown() and UI.activeTab == "networks" then UI.RefreshNetworks() end
  if UI.channelsModal and UI.channelsModal:IsShown() then UI.RefreshChannelsModal() end
end)

OS.On("TESTMODE_CHANGED", function()
  if not IsTestMode() then
    UI.selectedReqId = nil
    UI.selectedMageReqId = nil
  end
  UI.SyncCastButton()
  UI.SyncRiderHud()
  syncSettingsTestModeBtn()
  if isMainShown() then UI.RefreshAll() else UI.RefreshTestBadge() end
  if UI.compModal and UI.compModal:IsShown() then UI.RefreshCompetitionModal() end
end)

OS.On("BLOCKLIST_CHANGED", function()
  refreshTabs()
  if isMainShown() then
    if UI.activeTab == "blocklist" then
      UI.RefreshBlocklist()
    elseif UI.activeTab == "ride" then
      UI.RefreshRide(true)
    end
  end
  if UI.compModal and UI.compModal:IsShown() then UI.RefreshCompetitionModal() end
end)

OS.On("DB_READY", function()
  UI.lastRideId = Rider.active and (Rider.active.id or Rider.active) or nil
  if UI.frame then restoreMainWindowPos(UI.frame) end
  UI.ApplyAllScales()
  UI.SyncCastButton()
  UI.SyncRiderHud()
  if isMainShown() then UI.RefreshAll() end
  if UI.compModal and UI.compModal:IsShown() then UI.RefreshCompetitionModal() end
  refreshSoundsIfShown()
end)

do
  local function dimCastOnCombat(cb, showOverlay)
    if not cb then return end
    UI.castButtonDirty = true
    if cb.combatText and cb._osLastCbtTxt ~= "|cfff59e0bPaused during combat|r" then
      cb._osLastCbtTxt = "|cfff59e0bPaused during combat|r"
      cb.combatText:SetText("|cfff59e0bPaused during combat|r")
    end
    if cb.combatLabel and showOverlay then cb.combatLabel:Show() end
    SetButtonDim(cb, true)
    SetButtonAttention(cb, false)
  end

  local function flushDeferredDrag(hud, isMage)
    if hud and hud._stopDragOnRegen then
      hud._stopDragOnRegen = false
      safeStopMoving(hud)
      refreshQueueDrawer(true, isMage)
    end
  end

  local function clearCastAfterCombat(cb)
    if not cb then return end
    if cb.combatLabel then setShown(cb.combatLabel) end
    SetButtonDim(cb, false)
    if UI.castButtonDirty then cb._osLastMacro = nil end
  end

  OS.RegisterEvent("PLAYER_REGEN_DISABLED", function()
    if UI.resizeMode then exitResizeMode() end
    dimCastOnCombat(UI.castBtn, UI.castBtn and (UI.castBtn:IsShown() or (not isSplitHud() and Driver and Driver.state ~= "closed")))
    dimCastOnCombat(UI.mageCastBtn, UI.mageCastBtn and UI.mageCastBtn:IsShown())
    if UI.riderHud and UI.riderHud.actionBtn then
      UI.riderBtnDirty = true
      SetButtonDim(UI.riderHud.actionBtn, true)
      SetButtonAttention(UI.riderHud.actionBtn, false)
    end
    if isMainShown() and UI.activeTab == "ride" then UI.RefreshRide(true) end
  end)

  OS.RegisterEvent("PLAYER_REGEN_ENABLED", function()
    flushDeferredDrag(UI.miniHud)
    flushDeferredDrag(UI.mageMiniHud, true)
    if UI.riderHud and UI.riderHud._stopDragOnRegen then
      UI.riderHud._stopDragOnRegen = nil
      UI.riderHud._dragging = nil
      safeStopMoving(UI.riderHud)
    end
    if UI.castScaleDirty then UI.ApplyAllScales() end
    clearCastAfterCombat(UI.castBtn)
    clearCastAfterCombat(UI.mageCastBtn)
    if UI.castButtonDirty or (Driver and Driver.state ~= "closed") then UI.SyncCastButton() end
    if UI.riderBtnDirty and UI.riderHud and UI.riderHud.actionBtn then
      UI.riderHud.actionBtn._osLastMacro = nil
    end
    UI.SyncRiderHud()
    if isMainShown() and UI.activeTab == "ride" then UI.RefreshRide(true) end
    refreshSoundsIfShown()
  end)
end

OS.RegisterEvent("CVAR_UPDATE", onSoundsCvarUpdate)

OS.RegisterEvent("PLAYER_UPDATE_RESTING", function()
  if isMainShown() and UI.activeTab == "drive" then
    UI.RefreshDrive()
  elseif Driver and Driver.state ~= "closed" and isSplitHud() then
    UI.SyncCastButton()
  else
    if UI.miniHud and UI.miniHud:IsShown() then refreshMiniHud() end
    if UI.mageMiniHud and UI.mageMiniHud:IsShown() then refreshMiniHud(true) end
  end
end)

OS.RegisterEvent("ADDON_RESTRICTION_STATE_CHANGED", function()
  UI.SyncCastButton()
  UI.SyncRiderHud()
  if isMainShown() and UI.activeTab == "ride" then UI.RefreshRide(true) end
end)

OS.RegisterEvent("PLAYER_MOUNT_DISPLAY_CHANGED", function()
  if Driver and Driver.state ~= "closed" then UI.SyncCastButton() end
end)

OS.Every(1, function()
  local mainHudShown = (UI.miniHud and UI.miniHud:IsShown())
  local mageHudShown = (UI.mageMiniHud and UI.mageMiniHud:IsShown())
  if mainHudShown or mageHudShown then updatePostAdButtons() end
  if mainHudShown and Driver and (Driver.lastCompleted ~= nil or Driver.lastCompletedSum ~= nil) then
    refreshQueueDrawer()
  end
  if mageHudShown and Driver and Driver.lastCompletedMss ~= nil then
    refreshQueueDrawer(false, true)
  end
  if Driver and not InCombat() and not IsRestricted()
    and ((isFunc(Driver.HasPendingQuickRide) and Driver.HasPendingQuickRide())
      or (isFunc(Driver.HasPendingEarlyThanks) and Driver.HasPendingEarlyThanks())) then
    UI.SyncCastButton(true)
  end

  local now = OS.Now()
  if (now - UI.lastReachTick) >= 5 then
    UI.lastReachTick = now
    if mainHudShown or mageHudShown then updateReachabilityButtons() end
    if isMainShown() and UI.activeTab == "drive" and UI.driveMode == "stats" then refreshStatsPanel() end
    local health = (UI.connBtn and isMainShown()) and UI.RefreshConnectionBadge() or nil
    if UI.reachModal and UI.reachModal:IsShown() then UI.RefreshReachModal(health) end
    if UI.channelsModal and UI.channelsModal:IsShown() then UI.RefreshChannelsModal(true) end
  end

  if UI.compModal and UI.compModal:IsShown() then syncCompRefreshBtn() end
  if isMainShown() and UI.activeTab == "ride" and UI.panels and UI.panels.ride and UI.panels.ride.pingBtn then
    local pingBtn = UI.panels.ride.pingBtn
    local cd = AdapterHost.PingCooldownRemaining and AdapterHost.PingCooldownRemaining() or 0
    local txt = cd > 0 and ("Refresh " .. cd .. "s") or "Refresh"
    if pingBtn._osLastTxt ~= txt then
      pingBtn._osLastTxt = txt
      pingBtn.text:SetText(txt)
    end
  end
end)

-- ==== Slash Command Router ====

function UI.HandleSlash(msg)
  local cmd = Str(msg, ""):lower():match("^%s*(.-)%s*$") or ""
  if cmd == "" or cmd == "show" or cmd == "toggle" then
    UI.Toggle()
  elseif cmd == "open" or cmd == "available" then
    local st = Driver.Open()
    Print(
      st == "open"
        and ("Now AVAILABLE (" .. Driver.GetShift().dest .. ").")
        or ("Shift " .. st:upper() .. (Driver.pauseReason and (" (" .. Driver.pauseReason .. ")") or "") .. ".")
    )
  elseif cmd == "pause" then
    if Driver.state == "closed" then
      Print("Shift is UNAVAILABLE. Start Summon Service first.")
    else
      Driver.Pause("manual")
      Print("Driver shift PAUSED.")
    end
  elseif cmd == "resume" then
    if Driver.state == "closed" then
      Print("Shift is UNAVAILABLE. Start Summon Service first.")
    else
      local st = Driver.Resume()
      Print("Driver shift " .. st:upper() .. (Driver.pauseReason and (" (" .. Driver.pauseReason .. ")") or "") .. ".")
    end
  elseif cmd == "close" or cmd == "unavailable" then
    Driver.Close()
    Print("Now UNAVAILABLE.")
  elseif cmd == "mini" then
    if Driver and Driver.state ~= "closed" then
      if UI.frame then setShown(UI.frame) end
      UI.SyncCastButton()
    else
      UI.ShowTab("drive")
    end
  elseif cmd == "hud" or cmd:sub(1, 4) == "hud " then
    EnsureDB()
    local arg = cmd:sub(5):match("^%s*(.-)%s*$") or ""
    if arg ~= "" and arg ~= "split" and arg ~= "allinone" then
      Print("Usage: /os hud [split|allinone]")
      return
    end
    local layout = Driver.SetHudLayout((arg ~= "") and arg or (isSplitHud() and "allinone" or "split"))
    Print("Driver HUD layout: " .. (layout == "split" and "Split HUD" or "All-in-One") .. ".")
    if isMainShown() and UI.activeTab == "drive" then UI.RefreshDrive() else UI.SyncCastButton() end
  elseif cmd == "qb" or cmd == "locations" then
    UI.SetRideMode("qb_list")
  elseif cmd == "map" then
    UI.SetRideMode("qb_map")
  elseif cmd == "reach" then
    UI.ToggleReachModal()
  elseif cmd == "resize" then
    UI.ToggleResizeMode()
  elseif cmd == "sounds" then
    UI.ToggleSoundsModal()
  elseif cmd == "testmode" then
    OS.TestMode.SetEnabled(not IsTestMode())
  elseif cmd == "mappins" then
    EnsureDB()
    OS.db.ui.showMapPins = not (OS.db.ui.showMapPins ~= false)
    if OS.WorldMapPins and OS.WorldMapPins.Refresh then OS.WorldMapPins.Refresh() end
    if isMainShown() then UI.RefreshSettings() end
    Print("World Map pins " .. (OS.db.ui.showMapPins and "shown." or "hidden."))
  elseif cmd == "fairness" then
    EnsureDB()
    local st = OS.db.stats or EMPTY
    Print(
      "Zero-VIP Guarantee: every driver sorts strictly by local prefs, availability, price, queue, and hourly TieHash (ignored VIP: "
        .. (st.ignoredVigFlags or 0) .. " flags / " .. (st.ignoredVigProofs or 0) .. " proofs). See FAIRNESS.md."
    )
  elseif cmd == "networks" or cmd == "drive" or cmd == "ride" then
    UI.ShowTab(cmd)
  elseif cmd == "stats" then
    UI.SetDriveMode("stats")
  elseif cmd == "blocklist" or cmd == "block" then
    UI.ShowTab("blocklist")
  elseif cmd == "settings" or cmd == "config" then
    UI.ShowTab("settings")
  elseif cmd == "minimap" then
    if OS.MinimapButton and OS.MinimapButton.Toggle then
      Print("Minimap button " .. (OS.MinimapButton.Toggle() and "shown." or "hidden."))
      if isMainShown() then UI.RefreshSettings() end
    end
  elseif cmd == "status" then
    EnsureDB()
    local shift, drivers = Driver.GetShift(), AdapterHost.GetDrivers("")
    Print(
      "Shift=" .. Driver.state .. " Dest=" .. shift.dest .. " Shards=" .. OS.ShardCount()
        .. " Drivers=" .. #drivers .. " IgnoredProofs=" .. (OS.db.stats.ignoredVigProofs or 0)
    )
  else
    Print("Commands: /os [toggle, ride, qb, map, drive, stats, mini, hud, reach, resize, sounds, testmode, mappins, networks, blocklist, settings, minimap, fairness, available, pause, resume, unavailable, status]")
  end
end

-- ==== Shared Helpers Export, Keybindings & Login Bootstrap ====

UI.Helpers = {
  MakeLabel = makeLabel,
  MakeClip = makeClip,
  MakeCard = makeCard,
  MakeBtn = makeBtn,
  MakeBox = makeBox,
  HasFocusSafe = hasFocusSafe,
  SetShown = setShown,
}

_G.BINDING_HEADER_OPENSUMMON = "OpenSummons"
_G.BINDING_NAME_OPENSUMMON_TOGGLE = "Toggle OpenSummons Window"
rawset(_G, "BINDING_NAME_CLICK OpenSummonCastButton:LeftButton", "Driver Summon / Next Action")
rawset(_G, "BINDING_NAME_CLICK OpenSummonMageCastButton:LeftButton", "Driver MageSS / Next Action")
rawset(_G, "BINDING_NAME_CLICK OpenSummonRiderHudBtn:LeftButton", "Rider Action / MageSS Teleport")

_G.SLASH_OPENSUMMON1, _G.SLASH_OPENSUMMON2, _G.SLASH_OPENSUMMON3 = "/os", "/opensummon", "/opensummons"
if not isTable(_G.SlashCmdList) then _G.SlashCmdList = {} end
_G.SlashCmdList["OPENSUMMON"] = UI.HandleSlash

OS.RegisterEvent("PLAYER_LOGIN", function() UI.Create() end)
