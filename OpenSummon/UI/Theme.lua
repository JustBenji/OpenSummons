-- UI/Theme.lua
-- Classic WoW skin shared by every OpenSummons window: stock dialog and
-- tooltip backdrops, three-slice panel buttons and tabs, the animated summon
-- call-to-action button, choice cards, the window header and a custom
-- scrollbar. All values are cached on the frame (_os* fields) so repeated
-- paints skip redundant widget calls.

local _, OS = ...

local UITheme = {}
OS.UITheme = UITheme

-- ==== Small Widget Helpers ====

local function setTextColor(fontString, color)
  if fontString and fontString.SetTextColor and color then
    fontString:SetTextColor(color[1], color[2], color[3], color[4] or 1)
  end
end

local function setVertex(texture, color, brightness)
  if texture and texture.SetVertexColor and color then
    brightness = brightness or 1
    texture:SetVertexColor(color[1] * brightness, color[2] * brightness, color[3] * brightness, color[4] or 1)
  end
end
UITheme.SetVertex = setVertex

local function setShown(region, shown)
  if region then
    if shown then
      region:Show()
    else
      region:Hide()
    end
  end
end

local function setTexCoord(texture, left, right, top, bottom)
  if texture.SetTexCoord then
    texture:SetTexCoord(left, right, top, bottom)
  end
end

local function repoint(region, point, relativeTo, relativePoint, x, y)
  region:ClearAllPoints()
  region:SetPoint(point, relativeTo, relativePoint, x or 0, y or 0)
end
UITheme.Repoint = repoint

-- Returns nil for frames without CreateTexture (headless test stubs).
local function newTexture(frame, layer, subLevel)
  return (frame and type(frame.CreateTexture) == "function")
    and frame:CreateTexture(nil, layer or "ARTWORK", nil, subLevel or 0) or nil
end

local function fillInset(region, anchor, left, top, right, bottom)
  region:ClearAllPoints()
  region:SetPoint("TOPLEFT", anchor, "TOPLEFT", left or 0, top or 0)
  region:SetPoint("BOTTOMRIGHT", anchor, "BOTTOMRIGHT", right or 0, bottom or 0)
end

-- Returns GameTooltip when it is owned by `owner`, hiding it unless keep == 1.
-- IsOwned may return a secret value, so it is checked before use.
function UITheme.OwnedTip(owner, keep)
  local tip = _G.GameTooltip
  if not tip or type(tip.IsOwned) ~= "function" then
    return nil
  end
  local ok, owned = pcall(tip.IsOwned, tip, owner)
  if ok and not OS.IsSecret(owned) and owned then
    if keep ~= 1 and tip.Hide then
      tip:Hide()
    end
    return tip
  end
end

-- Returns one reused 2D vector so hot paths allocate nothing. Prefers the
-- client's CreateVector2D; otherwise falls back to a plain {x, y} table.
do
  local vec

  function UITheme.Vec2(x, y)
    local create = CreateVector2D
    if type(create) == "function" then
      if not vec or type(vec.SetXY) ~= "function" then
        vec = create(x, y)
      else
        vec:SetXY(x, y)
      end
      return vec
    end
    if not vec or type(vec) ~= "table" then
      vec = {
        x = x,
        y = y,
        GetXY = function(self)
          return self.x, self.y
        end,
      }
    else
      vec.x, vec.y = x, y
    end
    return vec
  end
end

-- ==== Assets, Stock Textures & Palette ====

local ASSETS = {
  logo64 = "Interface\\AddOns\\OpenSummon\\Media\\logo64.tga",
  pin_drop = "Interface\\AddOns\\OpenSummon\\Media\\pin_drop.tga",
}
UITheme.ASSETS = ASSETS

-- Stock client textures only; the addon ships just the two TGA files above.
local WOW = {
  dlgBd = "Interface\\DialogFrame\\UI-DialogBox-Border",
  dlgGoldBd = "Interface\\DialogFrame\\UI-DialogBox-Gold-Border",
  tipBd = "Interface\\Tooltips\\UI-Tooltip-Border",
  chatBg = "Interface\\ChatFrame\\ChatFrameBackground",
  hdrBg = "Interface\\PaperDollInfoFrame\\UI-GearManager-Title-Background",
  rockBg = "Interface\\FrameGeneral\\UI-Background-Rock",
  btnUp = "Interface\\Buttons\\UI-Panel-Button-Up",
  btnDn = "Interface\\Buttons\\UI-Panel-Button-Down",
  btnDis = "Interface\\Buttons\\UI-Panel-Button-Disabled",
  btnHl = "Interface\\Buttons\\UI-Panel-Button-Highlight",
  tabAct = "Interface\\OptionsFrame\\UI-OptionsFrame-ActiveTab",
  tabIn = "Interface\\OptionsFrame\\UI-OptionsFrame-InActiveTab",
  tabHl = "Interface\\PaperDollInfoFrame\\UI-Character-Tab-Highlight",
  sliderBg = "Interface\\Buttons\\UI-SliderBar-Background",
  questHl = "Interface\\QuestFrame\\UI-QuestTitleHighlight",
  slotBd = "Interface\\Buttons\\UI-ActionButton-Border",
  statusBar = "Interface\\TargetingFrame\\UI-StatusBar",
  goldRing = "Interface\\Common\\GoldRing",
  mmBg = "Interface\\Minimap\\UI-Minimap-Background",
  mmRing = "Interface\\Minimap\\MiniMap-TrackingBorder",
  mmHl = "Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight",
  iconList = "Interface\\Icons\\INV_Misc_Note_01",
  iconMap = "Interface\\Icons\\INV_Misc_Map_01",
  iconQuick = "Interface\\Icons\\INV_Misc_Coin_16",
}
UITheme.WOW = WOW

-- The classic skin is the only skin; callers still branch on this.
function UITheme.IsClassic()
  return true
end

-- Semantic palette keys used by callers. The classic skin remaps these
-- tables by identity (BG_MAP / BORDER_MAP below) to warm classic tones.
local PALETTE = {
  obsidian = { .063, .071, .102, .98 },
  cardBg = { .082, .094, .141, .96 },
  cardSubBg = { .106, .122, .184, .96 },
  cardSelected = { .145, .106, .235, .98 },
  inputBg = { .051, .059, .09, .98 },
  divider = { .145, .165, .247, .95 },
  stoneBorder = { .165, .188, .275, 1 },
  btnBorder = { .2, .227, .325, 1 },
  dangerBorder = { .78, .24, .34, 1 },
  warnBg = { .285, .165, .045, .98 },
  warnBorder = { .961, .62, .043, 1 },
  goldBorder = { .984, .749, .141, 1 },
  slateBorder = { .392, .455, .545, 1 },
  bannerBg = { .094, .082, .165, .98 },
  voidPurpleLight = { .659, .333, .969, 1 },
  runeLavender = { .753, .518, .988, 1 },
}
UITheme.PALETTE = PALETTE

-- ==== Backdrop Specs & Classic Colors ====

-- Backdrop specs are shared tables: SetBackdrop is skipped whenever a frame
-- already holds the same spec (see setBackdropOnce), so identity matters.
local BACKDROP_MAIN, BACKDROP_COMPACT, BACKDROP_GOLD_CARD, BACKDROP_PANEL
local BACKDROP_BOX, BACKDROP_PILL, BACKDROP_SCROLL
do
  local function makeBackdrop(bgFile, edgeFile, edgeSize, inset, tileSize)
    return {
      bgFile = bgFile,
      edgeFile = edgeFile,
      tile = tileSize ~= nil,
      tileSize = tileSize,
      edgeSize = edgeSize,
      insets = { left = inset, right = inset, top = inset, bottom = inset },
    }
  end

  BACKDROP_MAIN = makeBackdrop(WOW.chatBg, WOW.dlgBd, 32, 11, 16)
  -- The 32px dialog border art is one pixel heavier on the right and top.
  BACKDROP_MAIN.insets = { left = 11, right = 12, top = 12, bottom = 11 }
  BACKDROP_COMPACT = makeBackdrop(WOW.chatBg, WOW.dlgBd, 24, 7, 16)
  BACKDROP_GOLD_CARD = makeBackdrop(WOW.chatBg, WOW.dlgGoldBd, 24, 7, 16)
  BACKDROP_PANEL = makeBackdrop(WOW.chatBg, WOW.dlgBd, 18, 5, 16)
  BACKDROP_BOX = makeBackdrop(WOW.chatBg, WOW.tipBd, 10, 2, 16)
  BACKDROP_PILL = makeBackdrop(WOW.chatBg, WOW.tipBd, 8, 2, 16)
  BACKDROP_SCROLL = makeBackdrop(WOW.sliderBg, WOW.tipBd, 8, 2, 8)
end

local WHITE = { 1, 1, 1, 1 }
local GOLD_TEXT = { 1, .82, 0, 1 }
local DARK_BG = { .08, .072, .062, 1 }
local GOLD_BG = { .11, .085, .045, 1 }

-- Summon button subtitle colors: dimmed, gold, blue and normal.
local SUB_COLORS = {
  d = { .58, .58, .58, .9 },
  g = { .996, .941, .541, .98 },
  b = { .78, .92, 1, .98 },
  n = { .96, .9, .78, .96 },
}

local BG_MAP = {
  [PALETTE.obsidian] = DARK_BG,
  [PALETTE.cardBg] = { .045, .04, .035, 1 },
  [PALETTE.cardSubBg] = { .068, .06, .052, 1 },
  [PALETTE.cardSelected] = { .22, .16, .07, 1 },
  [PALETTE.inputBg] = { .03, .028, .024, 1 },
  [PALETTE.bannerBg] = { .11, .09, .06, 1 },
  [PALETTE.warnBg] = { .24, .14, .04, 1 },
}

local BORDER_MAP = {
  [PALETTE.stoneBorder] = { .68, .62, .5, .92 },
  [PALETTE.btnBorder] = { .62, .56, .45, .92 },
  [PALETTE.voidPurpleLight] = { .95, .78, .25, .98 },
  [PALETTE.runeLavender] = { 1, .84, .3, 1 },
  [PALETTE.goldBorder] = GOLD_TEXT,
  [PALETTE.dangerBorder] = { .88, .25, .25, 1 },
  [PALETTE.warnBorder] = { 1, .68, .12, 1 },
  [PALETTE.slateBorder] = { .58, .54, .46, .95 },
}

-- Panel button variants: { texture, tint, textColor }. Unknown variants
-- (including "purple" and "cta") fall back to default or primary.
local BUTTON_STYLES = {
  default = { WOW.btnUp, { .92, .88, .86, 1 }, GOLD_TEXT },
  primary = { WOW.btnUp, WHITE, { 1, .86, .1, 1 } },
  danger = { WOW.btnUp, { 1, .72, .72, 1 }, { 1, .86, .65, 1 } },
  gold = { WOW.btnDis, { 1, .82, .24, 1 }, { 1, .98, .88, 1 } },
  blue = { WOW.btnDis, { .36, .68, 1, 1 }, WHITE },
  success = { WOW.btnDis, { .3, .86, .42, 1 }, WHITE },
  warn = { WOW.btnDis, { 1, .68, .2, 1 }, WHITE },
  tabActive = { WOW.btnUp, WHITE, { 1, .92, .4, 1 } },
  subtle = { WOW.btnDis, { .78, .78, .78, 1 }, { .72, .72, .72, 1 } },
}

-- ==== Cached Backdrop Painting ====

local function resetBackdropCache(frame)
  if frame then
    frame._osBackdropSpec, frame._osBgR, frame._osBgG, frame._osBgB, frame._osBgA,
      frame._osBdR, frame._osBdG, frame._osBdB, frame._osBdA = nil
  end
end

local function setBackdropColorCached(frame, r, g, b, a)
  if frame._osBgR ~= r or frame._osBgG ~= g or frame._osBgB ~= b or frame._osBgA ~= a then
    frame:SetBackdropColor(r, g, b, a)
    frame._osBgR, frame._osBgG, frame._osBgB, frame._osBgA = r, g, b, a
  end
end

local function setBorderColor(frame, r, g, b, a)
  if not frame or not frame.SetBackdropBorderColor then
    return
  end
  a = a or 1
  if frame._osBdR ~= r or frame._osBdG ~= g or frame._osBdB ~= b or frame._osBdA ~= a then
    frame:SetBackdropBorderColor(r, g, b, a)
    frame._osBdR, frame._osBdG, frame._osBdB, frame._osBdA = r, g, b, a
  end
end
UITheme.SetBorderColor = setBorderColor

-- SetBackdrop rebuilds the border pieces, which also drops the colors, so
-- the color cache is cleared whenever the spec actually changes.
local function setBackdropOnce(frame, spec)
  if frame._osBackdropSpec ~= spec then
    frame:SetBackdrop(spec)
    resetBackdropCache(frame)
    frame._osBackdropSpec = spec
  end
end

-- Dialog-style frame: dark fill with a white border, or warm fill with a
-- gold border when `gold` is set.
local function paintDialog(frame, spec, gold)
  setBackdropOnce(frame, spec)
  local bg = gold and GOLD_BG or DARK_BG
  local border = gold and GOLD_TEXT or WHITE
  setBackdropColorCached(frame, bg[1], bg[2], bg[3], 1)
  setBorderColor(frame, border[1], border[2], border[3], 1)
end

-- Calls frame:method() protected and returns a finite number or nil.
local function safeNum(frame, method)
  if not frame or type(frame[method]) ~= "function" then
    return nil
  end
  local ok, value = pcall(frame[method], frame)
  return ok and OS.OptNum(value) or nil
end
UITheme.SafeNum = safeNum

-- kind: "panel", "pill", "scroll" or box (default). The kind is remembered
-- on the frame so later repaints without a kind keep the same shape.
local function paintBackdrop(frame, bg, border, kind)
  if not frame or not frame.SetBackdrop then
    return
  end
  if kind ~= nil then
    frame._osBoxKind = kind
  end
  local bgColor, borderKey = bg or PALETTE.cardBg, border or PALETTE.stoneBorder
  kind = frame._osBoxKind
  setBackdropOnce(frame, kind == "panel" and BACKDROP_PANEL
    or kind == "pill" and BACKDROP_PILL
    or kind == "scroll" and BACKDROP_SCROLL
    or BACKDROP_BOX)
  local fill = kind == "panel" and DARK_BG or BG_MAP[bgColor] or bgColor
  local edge = kind == "panel" and (border == nil or border == PALETTE.stoneBorder) and WHITE
    or (BORDER_MAP[borderKey] or borderKey)
  setBackdropColorCached(frame, fill[1], fill[2], fill[3], 1)
  setBorderColor(frame, edge[1], edge[2], edge[3], edge[4])
end
UITheme.PaintBackdrop = paintBackdrop

function UITheme.ApplyPanelFrame(frame, border)
  paintBackdrop(frame, PALETTE.obsidian, border or PALETTE.stoneBorder, "panel")
end

-- Solid-color texture with a value cache. Clients without SetColorTexture
-- get the white 8x8 texture tinted through the vertex color instead.
local function setSolid(texture, color)
  if not texture or not color then
    return
  end
  local r, g, b, a = color[1], color[2], color[3], color[4] or 1
  if texture._osSolidR == r and texture._osSolidG == g and texture._osSolidB == b and texture._osSolidA == a then
    return
  end
  texture._osSolidR, texture._osSolidG, texture._osSolidB, texture._osSolidA = r, g, b, a
  if type(texture.SetColorTexture) == "function" then
    texture:SetColorTexture(r, g, b, a)
  elseif type(texture.SetTexture) == "function" then
    if not texture._osSolidTexInit then
      texture:SetTexture("Interface\\Buttons\\WHITE8X8")
      texture._osSolidTexInit = true
    end
    setVertex(texture, color)
  end
end
UITheme.SetSolid = setSolid

-- ==== Three-Slice Panel Buttons & Tabs ====

-- Builds left cap, stretched middle and right cap textures (created in that
-- order) plus a hidden additive highlight, returned as { L, M, R, H }.
local function buildThreeSlice(frame, capWidth, leftEnd, rightStart, bottomCoord, highlightTex, highlightEnd)
  local left = newTexture(frame, "BACKGROUND", 0)
  local middle = newTexture(frame, "BACKGROUND", 0)
  local right = newTexture(frame, "BACKGROUND", 0)
  local highlight = newTexture(frame, "OVERLAY", 2)
  if not (left and middle and right) then
    return nil
  end
  left:SetPoint("TOPLEFT", frame, "TOPLEFT", 0, 0)
  left:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", 0, 0)
  left:SetWidth(capWidth)
  setTexCoord(left, 0, leftEnd, 0, bottomCoord)
  right:SetPoint("TOPRIGHT", frame, "TOPRIGHT", 0, 0)
  right:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", 0, 0)
  right:SetWidth(capWidth)
  setTexCoord(right, rightStart, highlightEnd or 1, 0, bottomCoord)
  middle:SetPoint("TOPLEFT", left, "TOPRIGHT", 0, 0)
  middle:SetPoint("BOTTOMRIGHT", right, "BOTTOMLEFT", 0, 0)
  setTexCoord(middle, leftEnd, rightStart, 0, bottomCoord)
  if highlight then
    fillInset(highlight, frame, 0, 0, 0, 0)
    highlight:SetTexture(highlightTex)
    if highlightEnd then
      setTexCoord(highlight, 0, highlightEnd, 0, bottomCoord)
    end
    if highlight.SetBlendMode then
      highlight:SetBlendMode("ADD")
    end
    highlight:Hide()
  end
  return { L = left, M = middle, R = right, H = highlight }
end

-- Lazily builds btn._osWowBtn. Cap width scales with the button width
-- (35%, at least 4px), capped at 10px or 16px for wide buttons.
local function ensureWowButton(btn, wide)
  if btn._osWowBtn then
    return btn._osWowBtn
  end
  local capWidth = math.min(wide and 16 or 10, math.max(4, math.floor((safeNum(btn, "GetWidth") or 64) * .35)))
  btn._osWowBtn = buildThreeSlice(btn, capWidth, .09375, .53125, .6875, WOW.btnHl, .625)
  return btn._osWowBtn
end

local function paintWowButton(btn, variant, pressed, wide)
  local slices = ensureWowButton(btn, wide)
  if not slices then
    return
  end
  local style = BUTTON_STYLES[variant] or BUTTON_STYLES.default
  local disabled = variant == "subtle" or btn._osDimmed == true
    or (btn.IsEnabled and btn:IsEnabled() == false)
  local texture = disabled and WOW.btnDis
    or pressed and (style[1] == WOW.btnUp and WOW.btnDn or WOW.btnDis)
    or style[1]
  local tint = disabled and BUTTON_STYLES.subtle[2] or style[2]
  local brightness = not disabled and pressed and .85 or 1
  slices.L:SetTexture(texture)
  setVertex(slices.L, tint, brightness)
  slices.L:Show()
  slices.M:SetTexture(texture)
  setVertex(slices.M, tint, brightness)
  slices.M:Show()
  slices.R:SetTexture(texture)
  setVertex(slices.R, tint, brightness)
  slices.R:Show()
  if disabled then
    setShown(slices.H, false)
  end
  setTextColor(btn.text, disabled and BUTTON_STYLES.subtle[3] or style[3])
  if btn.text and btn.text.SetShadowColor then
    btn.text:SetShadowColor(0, 0, 0, .95)
    btn.text:SetShadowOffset(1, -1)
  end
end

-- ==== Window Chrome & Header ====

-- chrome:Layout() repaints only when the gold/purple accent flips.
local function layoutChrome(chrome)
  local gold = chrome._accent == "gold"
  if chrome._lastGold == gold then
    return
  end
  chrome._lastGold = gold
  local panel = chrome._panel
  if panel.SetBackdrop then
    paintDialog(panel, chrome._compact and BACKDROP_COMPACT or BACKDROP_MAIN, gold)
  end
end

function UITheme.ApplyWindowChrome(frame, opts)
  if not frame then
    return nil
  end
  opts = type(opts) == "table" and opts or nil
  local chrome = {
    _panel = frame,
    _compact = not not (opts and opts.compact),
    _accent = "purple",
    Layout = layoutChrome,
  }
  -- Frames created without BackdropTemplate get a flat fill instead.
  if not frame.SetBackdrop then
    local fill = newTexture(frame, "BACKGROUND", -8)
    if fill then
      setSolid(fill, DARK_BG)
      fillInset(fill, frame, 6, -6, -6, 6)
      frame._osBgFill = fill
    end
  end
  chrome:Layout()
  frame._osChrome = chrome
  return chrome
end

function UITheme.SetWindowChromeAccent(frame, accent)
  local chrome = frame and frame._osChrome
  if not chrome then
    return
  end
  accent = accent == "gold" and "gold" or "purple"
  if chrome._accent ~= accent or chrome._lastGold == nil then
    chrome._accent = accent
    if chrome.Layout then
      chrome:Layout()
    end
  end
end

function UITheme.ApplyHeader(frame)
  if not frame then
    return nil
  end
  local bg = newTexture(frame, "BACKGROUND", -4)
  if bg then
    bg:SetTexture(WOW.hdrBg)
    bg:SetPoint("TOPLEFT", frame, "TOPLEFT", 18, -18)
    bg:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -18, -18)
    bg:SetHeight(42)
  end
  local line = newTexture(frame, "BORDER", 1)
  if line then
    setSolid(line, { .62, .52, .3, .9 })
    line:SetPoint("TOPLEFT", frame, "TOPLEFT", 18, -60)
    line:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -18, -60)
    line:SetHeight(1)
  end
  local logo = newTexture(frame, "ARTWORK", 1)
  if logo then
    logo:SetTexture(ASSETS.logo64)
    logo:SetSize(28, 28)
    logo:SetPoint("TOPLEFT", frame, "TOPLEFT", 44, -25)
  end
  local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  if logo then
    title:SetPoint("LEFT", logo, "RIGHT", 10, 0)
  else
    title:SetPoint("TOPLEFT", frame, "TOPLEFT", 44, -30)
  end
  title:SetText("|cffffd100OpenSummons|r  |cffc8b896v" .. OS.VERSION .. "|r")
  local header = { bg = bg, line = line, logo = logo, title = title }
  frame._osHeader = header
  return header
end

-- ==== Hover, Glow & Press Feedback ====

-- Static hover for tabs, choice cards and plain panel buttons. Glow buttons
-- drive their own highlight in AttachGlowHover; no hover rim is created.
function UITheme.SetButtonHover(btn, hovered)
  if not btn then
    return
  end
  if btn._osIsTab then
    if btn._osWowTab then
      setShown(btn._osWowTab.H, hovered and not btn._osTabActive)
    end
  elseif btn._osCardTracked then
    if btn._osClassicCard then
      setShown(btn._osClassicCard.hl, hovered and not btn._osDimmed)
    end
  elseif btn._osWowBtn and btn._osWowBtn.H then
    local lit = hovered and not btn._osDimmed and (not btn.IsEnabled or btn:IsEnabled())
    if lit then
      if btn._osWowBtn.H.SetAlpha then
        btn._osWowBtn.H:SetAlpha(1)
      end
      btn._osWowBtn.H:Show()
    else
      btn._osWowBtn.H:Hide()
    end
  end
end

local function isVisible(frame)
  if type(frame.IsVisible) == "function" then
    return not not frame:IsVisible()
  end
  return not frame.IsShown or frame:IsShown()
end
UITheme.IsVis = isVisible

-- Hover, press and "attention" pulse for summon buttons and choice cards.
-- The pulse runs on a child driver frame and its OnUpdate is detached
-- whenever the button is hidden, dimmed or not pulsing, so idle windows
-- cost nothing per frame.
function UITheme.AttachGlowHover(btn)
  if not btn or btn._osGlowReady then
    return btn
  end
  local createFrame = CreateFrame
  local hovered, held, attention, phase, driving, elapsed = false, false, false, 0, false, 0
  local driver = (not btn._osCardTracked and type(createFrame) == "function")
    and createFrame("Frame", nil, btn) or btn
  btn._osAnimDriver = driver

  local function refresh()
    if btn._osCardTracked then
      if btn._osClassicCard then
        setShown(btn._osClassicCard.hl, hovered and not btn._osDimmed)
      end
      return
    end
    local slices, pressed = btn._osWowBtn, held and not btn._osDimmed
    if slices and slices.H then
      if btn._osDimmed then
        slices.H:Hide()
      elseif hovered then
        if slices.H.SetAlpha then
          slices.H:SetAlpha(1)
        end
        slices.H:Show()
      elseif attention then
        local pulse = .5 - .5 * math.cos(phase * 3.6)
        if pulse < .04 then
          slices.H:Hide()
        else
          if slices.H.SetAlpha then
            slices.H:SetAlpha(.08 + pulse * .78)
          end
          slices.H:Show()
        end
      else
        slices.H:Hide()
      end
    end
    if btn._osPressed ~= pressed then
      btn._osPressed = pressed
      local accent = btn._osAccent
      paintWowButton(btn, btn._osDimmed and "subtle" or (accent == "gold" or accent == "blue") and accent or "primary",
        pressed, true)
      if btn.text then
        repoint(btn.text, "CENTER", btn, "CENTER", pressed and 1 or 0, 6 + (pressed and -1 or 0))
      end
      if btn.sub then
        repoint(btn.sub, "CENTER", btn, "CENTER", pressed and 1 or 0, -10 + (pressed and -1 or 0))
      end
    end
  end

  local function stopDriver()
    if driving then
      driving, elapsed = false, 0
      if driver and driver.SetScript then
        driver:SetScript("OnUpdate", nil)
      end
    end
  end

  -- Throttled to roughly 33 repaints per second; oversized frame deltas
  -- (loading screens, alt-tab) are clamped to one nominal frame.
  local function onUpdate(_, dt)
    if not attention or btn._osDimmed or not isVisible(btn) then
      stopDriver()
      refresh()
      return
    end
    elapsed = elapsed + (type(dt) == "number" and dt > 0 and dt < .25 and dt or .016)
    if elapsed < .03 then
      return
    end
    phase, elapsed = phase + elapsed, 0
    if not hovered then
      refresh()
    end
  end

  local function syncDriver()
    if attention and not btn._osDimmed and not btn._osCardTracked and isVisible(btn) then
      if not driving then
        driving, elapsed = true, .03
        if driver and driver.SetScript then
          driver:SetScript("OnUpdate", onUpdate)
        end
      end
    else
      stopDriver()
    end
  end

  btn._osSetAttention = function(on)
    on = not not on
    if attention == on then
      syncDriver()
      return
    end
    attention, btn._osAttention = on, on
    phase = on and .45 or 0
    refresh()
    syncDriver()
  end

  btn._osSyncDim = function()
    if btn._osDimmed then
      hovered, held = false, false
    end
    refresh()
    syncDriver()
  end

  refresh()
  btn._osAttention, btn._osGlowReady = false, true
  if btn.HookScript then
    btn:HookScript("OnShow", function()
      syncDriver()
      refresh()
    end)
    btn:HookScript("OnEnter", function()
      if not btn._osDimmed then
        hovered = true
        refresh()
      end
    end)
    btn:HookScript("OnLeave", function()
      hovered, held = false, false
      refresh()
    end)
    btn:HookScript("OnMouseDown", function()
      if not btn._osDimmed then
        held = true
        refresh()
      end
    end)
    btn:HookScript("OnMouseUp", function()
      held = false
      refresh()
    end)
    btn:HookScript("OnHide", function()
      hovered, held = false, false
      stopDriver()
      refresh()
    end)
  end
  return btn
end

function UITheme.SetButtonAttention(btn, on)
  if btn and btn._osSetAttention then
    btn._osSetAttention(on)
  end
end

-- Pressed-state art and a 1px text nudge for plain panel buttons.
function UITheme.AttachButtonPress(btn)
  if not btn or btn._osPressReady or btn._osIsTab or not btn.HookScript then
    return
  end
  btn._osPressReady = true
  local held = false

  local function release()
    if not held then
      return
    end
    held, btn._osPressed = false, false
    if btn.text then
      repoint(btn.text, "CENTER", btn, "CENTER", 0, 0)
    end
    paintWowButton(btn, btn._osVariant, false, false)
  end

  local function onEnableChanged()
    btn._osLastEn = not btn.IsEnabled or btn:IsEnabled() ~= false
    if held then
      release()
    else
      paintWowButton(btn, btn._osVariant, false, false)
    end
  end

  local function onLeave()
    UITheme.SetButtonHover(btn, false)
    release()
  end

  btn:HookScript("OnEnter", function()
    UITheme.SetButtonHover(btn, true)
  end)
  btn:HookScript("OnMouseDown", function()
    if btn._osIsTab or (btn.IsEnabled and btn:IsEnabled() == false) then
      return
    end
    held, btn._osPressed = true, true
    if btn.text then
      repoint(btn.text, "CENTER", btn, "CENTER", 1, -1)
    end
    paintWowButton(btn, btn._osVariant, true, false)
  end)
  btn:HookScript("OnMouseUp", release)
  btn:HookScript("OnLeave", onLeave)
  btn:HookScript("OnHide", onLeave)
  -- Not every frame type supports these script handlers; ignore failures.
  pcall(btn.HookScript, btn, "OnEnable", onEnableChanged)
  pcall(btn.HookScript, btn, "OnDisable", onEnableChanged)
end

-- ==== Scrollbar ====

do
  local THUMB_HOT = { .82, .66, .28, 1 }
  local THUMB_IDLE = { .58, .45, .2, 1 }
  local THUMB_BORDER = { .95, .8, .35, 1 }

  -- Cursor Y in the frame's coordinate space, or nil when unavailable.
  local function cursorY(frame)
    if type(GetCursorPosition) ~= "function" then
      return nil
    end
    local ok, _, y = pcall(GetCursorPosition)
    if not ok then
      return nil
    end
    y = OS.OptNum(y)
    local scale = safeNum(frame, "GetEffectiveScale") or 1
    return (y and scale > 0) and (y / scale) or nil
  end

  -- Vertical scrollbar with a draggable thumb. bar:Update(offset, visible,
  -- total) returns false and hides the bar when nothing overflows;
  -- onScroll(offset) fires on every user-driven offset change.
  function UITheme.CreateScrollbar(parent, width, height, onScroll)
    local createFrame = CreateFrame
    width = width or 8
    height = math.max(30, height or 200)
    local bar = createFrame("Frame", nil, parent, "BackdropTemplate")
    bar:SetSize(width, height)
    if bar.EnableMouse then
      bar:EnableMouse(true)
    end
    if bar.EnableMouseWheel then
      bar:EnableMouseWheel(true)
    end
    paintBackdrop(bar, PALETTE.inputBg, PALETTE.stoneBorder, "scroll")
    bar.offset, bar.visible, bar.total, bar.maxOffset, bar._trackH = 0, 1, 1, 0, height

    local thumb = createFrame("Button", nil, bar, "BackdropTemplate")
    thumb:SetSize(math.max(4, width - 2), 24)
    thumb:SetPoint("TOP", bar, "TOP", 0, 0)

    local function paintThumb(hot)
      paintBackdrop(thumb, hot and THUMB_HOT or THUMB_IDLE, THUMB_BORDER, "pill")
    end
    paintThumb(false)

    local function layoutThumb()
      local thumbH = math.max(24, math.floor(bar._trackH * (bar.visible / math.max(1, bar.total))))
      local thumbY = bar.maxOffset > 0
        and math.floor(math.max(1, bar._trackH - thumbH) * (bar.offset / bar.maxOffset)) or 0
      if bar._lastTh ~= thumbH then
        bar._lastTh = thumbH
        thumb:SetHeight(thumbH)
      end
      if bar._lastTy ~= thumbY then
        bar._lastTy = thumbY
        repoint(thumb, "TOP", bar, "TOP", 0, -thumbY)
      end
    end

    local function setOffset(value)
      value = math.max(0, math.min(bar.maxOffset, math.floor(value + .5)))
      if value ~= bar.offset then
        bar.offset = value
        layoutThumb()
        if onScroll then
          onScroll(value)
        end
      end
    end

    local origSetHeight = bar.SetHeight
    bar.SetHeight = function(self, h)
      h = math.max(24, h or 200)
      if self._trackH ~= h then
        self._trackH = h
        if origSetHeight then
          origSetHeight(self, h)
        end
        if self.maxOffset > 0 then
          layoutThumb()
        end
      end
    end

    bar.Update = function(self, offset, visible, total)
      self.visible, self.total = math.max(1, visible or 1), math.max(0, total or 0)
      self.maxOffset = math.max(0, self.total - self.visible)
      self.offset = math.max(0, math.min(self.maxOffset, offset or 0))
      if self.maxOffset <= 0 then
        self:Hide()
        return false
      end
      layoutThumb()
      self:Show()
      return true
    end

    -- Drag state: grabOffset is the cursor distance below the bar top at
    -- mouse-down; lastY skips repaints while the cursor is still.
    local grabOffset, lastY

    local function stopDrag()
      if grabOffset or lastY ~= nil then
        grabOffset, lastY = nil, nil
        thumb:SetScript("OnUpdate", nil)
        paintThumb(false)
      end
    end

    -- The button can be released outside the thumb, so the drag polls the
    -- mouse state each frame instead of relying on OnMouseUp alone.
    local function dragUpdate()
      if type(IsMouseButtonDown) == "function" then
        local ok, down = pcall(IsMouseButtonDown, "LeftButton")
        if ok and not OS.IsSecret(down) and not down then
          stopDrag()
          return
        end
      end
      local y = cursorY(bar)
      if not y or y == lastY or bar.maxOffset <= 0 then
        return
      end
      lastY = y
      local top = safeNum(bar, "GetTop")
      if top then
        local travel = math.max(1, bar._trackH - (safeNum(thumb, "GetHeight") or 24))
        setOffset(math.max(0, math.min(1, (top - y - grabOffset) / travel)) * bar.maxOffset)
      end
    end

    thumb:SetScript("OnEnter", function()
      paintThumb(true)
    end)
    thumb:SetScript("OnLeave", function()
      if not grabOffset then
        paintThumb(false)
      end
    end)
    thumb:SetScript("OnMouseDown", function()
      local y, top = cursorY(bar), safeNum(thumb, "GetTop")
      grabOffset, lastY = y and top and (top - y) or 0, nil
      thumb:SetScript("OnUpdate", dragUpdate)
    end)
    thumb:SetScript("OnMouseUp", stopDrag)
    thumb:SetScript("OnHide", stopDrag)
    bar:SetScript("OnHide", stopDrag)
    -- Clicking the track jumps straight to that position.
    bar:SetScript("OnMouseDown", function()
      local y, top = cursorY(bar), safeNum(bar, "GetTop")
      if y and top and bar.maxOffset > 0 then
        setOffset(math.max(0, math.min(1, (top - y) / math.max(1, bar._trackH))) * bar.maxOffset)
      end
    end)
    bar:SetScript("OnMouseWheel", function(_, delta)
      setOffset(bar.offset - (delta or 0))
    end)
    bar:Hide()
    return bar
  end
end

-- ==== Summon Button & Choice Cards ====

-- Repaints a summon button from its _osAccent / _osDimmed / _osPressed state.
local function paintSummonButton(btn)
  if not btn then
    return
  end
  local dimmed, accent = not not btn._osDimmed, btn._osAccent
  paintWowButton(btn, dimmed and "subtle" or (accent == "gold" or accent == "blue") and accent or "primary",
    btn._osPressed, true)
  setTextColor(btn.sub, SUB_COLORS[dimmed and "d" or accent == "gold" and "g" or accent == "blue" and "b" or "n"])
end

function UITheme.ApplySummonButton(btn)
  if not btn then
    return nil
  end
  btn._osVariant, btn._osAccent = "cta", "purple"
  if btn.text then
    repoint(btn.text, "CENTER", btn, "CENTER", 0, 6)
    if btn.text.SetFontObject then
      btn.text:SetFontObject("GameFontNormalLarge")
    end
    setTextColor(btn.text, WHITE)
  end
  if not btn.sub and btn.CreateFontString then
    local sub = btn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    sub:SetPoint("CENTER", btn, "CENTER", 0, -10)
    setTextColor(sub, SUB_COLORS.n)
    sub:SetText("")
    btn.sub = sub
  end
  ensureWowButton(btn, true)
  UITheme.AttachGlowHover(btn)
  paintSummonButton(btn)
  return btn._osWowBtn
end

-- Large icon card drawn on a mouse-transparent child frame; the button
-- underneath keeps all clicks. opts: { icon, title, sub }.
function UITheme.ApplyChoiceCard(btn, accent, opts)
  if not btn then
    return nil
  end
  btn._osVariant, btn._osCardTracked = "cta", true
  local createFrame = CreateFrame
  if type(createFrame) == "function" then
    local info, gold = opts or {}, accent == "gold"
    local card = createFrame("Frame", nil, btn, "BackdropTemplate")
    card:SetAllPoints(btn)
    if card.EnableMouse then
      card:EnableMouse(false)
    end
    paintDialog(card, gold and BACKDROP_GOLD_CARD or BACKDROP_PANEL, gold)

    local hl = newTexture(card, "OVERLAY", 2)
    if hl then
      hl:SetTexture(WOW.questHl)
      if hl.SetBlendMode then
        hl:SetBlendMode("ADD")
      end
      fillInset(hl, card, 6, -6, -6, 6)
      hl:Hide()
      card.hl = hl
    end

    local icon = newTexture(card, "ARTWORK", 1)
    if icon then
      icon:SetTexture(info.icon or WOW.iconList)
      icon:SetSize(44, 44)
      icon:SetPoint("LEFT", card, "LEFT", 20, 0)
    end

    local ring = newTexture(card, "OVERLAY", 1)
    if ring and icon then
      ring:SetTexture(WOW.slotBd)
      if ring.SetBlendMode then
        ring:SetBlendMode("ADD")
      end
      ring:SetSize(72, 72)
      ring:SetPoint("CENTER", icon, "CENTER", 0, 0)
      setVertex(ring, gold and { 1, .82, .2, .85 } or { .75, .65, .45, .75 })
    end

    if card.CreateFontString then
      local title = card:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
      local sub = card:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
      if icon then
        title:SetPoint("LEFT", icon, "RIGHT", 16, 10)
        sub:SetPoint("LEFT", icon, "RIGHT", 16, -12)
      else
        title:SetPoint("LEFT", card, "LEFT", 20, 10)
        sub:SetPoint("LEFT", card, "LEFT", 20, -12)
      end
      title:SetText((gold and "|cfffef08a" or "|cffffd100") .. (info.title or "") .. "|r")
      sub:SetText("|cffe8dcc4" .. (info.sub or "") .. "|r")
    end
    btn._osClassicCard = card
  end
  UITheme.AttachGlowHover(btn)
  return btn._osClassicCard
end

function UITheme.SetSummonButtonAccent(btn, accent)
  if not btn then
    return
  end
  accent = (accent == "gold" or accent == "blue") and accent or "purple"
  if btn._osAccent == accent then
    return
  end
  btn._osAccent = accent
  paintSummonButton(btn)
end

-- _osDimAccent also forces a repaint when the accent changed while dimmed.
function UITheme.SetSummonButtonDim(btn, dimmed)
  if not btn then
    return
  end
  dimmed = not not dimmed
  if btn._osDimmed == dimmed and btn._osDimAccent == btn._osAccent then
    return
  end
  btn._osDimmed, btn._osDimAccent = dimmed, btn._osAccent
  paintSummonButton(btn)
  if btn._osSyncDim then
    btn._osSyncDim()
  end
end

-- ==== Minimap, Cards, Buttons & Tabs ====

function UITheme.ApplyMinimapLogo(frame)
  if not frame then
    return nil
  end
  local logo = newTexture(frame, "ARTWORK", 1)
  if logo then
    logo:SetTexture(ASSETS.logo64)
    logo:SetSize(18, 18)
    logo:SetPoint("CENTER", frame, "CENTER", 0, 0)
    frame._osLogoTex = logo
  end
  return logo
end

function UITheme.ApplyCard(frame, selected)
  paintBackdrop(frame,
    selected and PALETTE.cardSelected or PALETTE.cardBg,
    selected and PALETTE.voidPurpleLight or PALETTE.stoneBorder)
end

-- Skips the repaint when variant, tab flag and enabled state are unchanged
-- unless `force` is set. Any earlier backdrop is removed in favor of the
-- three-slice art.
function UITheme.ApplyButtonStyle(btn, variant, force)
  if not btn then
    return
  end
  variant = variant or "default"
  local enabled = not btn.IsEnabled or btn:IsEnabled() ~= false
  if not force and btn._osIsTab == false and btn._osVariant == variant and btn._osLastEn == enabled then
    return
  end
  btn._osIsTab, btn._osVariant, btn._osLastEn = false, variant, enabled
  if btn._osBackdropSpec ~= nil and btn.SetBackdrop then
    btn:SetBackdrop(nil)
    resetBackdropCache(btn)
  end
  paintWowButton(btn, variant, btn._osPressed, false)
  UITheme.AttachButtonPress(btn)
end

function UITheme.ApplyTab(tab, active, force)
  if not tab then
    return
  end
  active = not not active
  if not force and tab._osIsTab == true and tab._osTabActive == active then
    return
  end
  tab._osIsTab, tab._osTabActive = true, active
  local slices = tab._osWowTab or buildThreeSlice(tab, 12, .15625, .84375, 1, WOW.tabHl)
  tab._osWowTab = slices
  if slices then
    local texture = active and WOW.tabAct or WOW.tabIn
    slices.L:SetTexture(texture)
    slices.M:SetTexture(texture)
    slices.R:SetTexture(texture)
    slices.L:Show()
    slices.M:Show()
    slices.R:Show()
    if active then
      setShown(slices.H, false)
    end
  end
  setTextColor(tab.text, active and WHITE or GOLD_TEXT)
end
