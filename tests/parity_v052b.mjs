// OpenSummons v0.5.2b — 3-VM Differential Parity Harness (Fengari).
// Reuses { createLuaState, readTocFiles, runLua } from ./run_lua_tests.mjs (zero duplicate WoW mocks).
//
// Compares key-sorted canonical JSON across:
//   - VM A (baseline): frozen v0.5.2 extracted from git via `git show <ref>:OpenSummon/<relpath>`
//                      or local override via `--baseline-dir <path>`
//   - VM B (working):  working tree `OpenSummon/` (or `--working-dir <path>`)
//   - VM C (minified): optional packaged output via `--check-minified` (scripts/package_addon.py)
//                      or local override via `--minified-dir <path>`
//
// Usage:
//   node tests/parity_v052b.mjs [--baseline-ref refs/tags/v0.5.2] [--baseline-dir <path>]
//                              [--working-dir <path>] [--check-minified] [--minified-dir <path>]
//                              [--scenarios P0,P1,P2,P3,P4] [--verbose]

import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync, spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import fengari from "fengari";
import { createLuaState, readTocFiles, runLua } from "./run_lua_tests.mjs";

const { lua, to_luastring, to_jsstring } = fengari;

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, "..");
const DEFAULT_WORKING_DIR = path.join(REPO_ROOT, "OpenSummon");
const DEFAULT_BASELINE_REF = "refs/tags/v0.5.2";
const ALL_SCENARIO_IDS = ["P0", "P1", "P2", "P3", "P4"];
const PARITY_RNG_SEED = 133742;

// ---------------------------------------------------------------------------
// CLI Parsing
// ---------------------------------------------------------------------------

function printUsage() {
  console.log(`Usage: node tests/parity_v052b.mjs [options]

Options:
  --baseline-ref <git-ref>   Git ref for VM A baseline (default: ${DEFAULT_BASELINE_REF})
  --baseline-dir <path>      Local directory override for VM A baseline
  --working-dir <path>       Local directory override for VM B working addon (default: OpenSummon/)
  --check-minified           Build VM C via scripts/package_addon.py --strict-budget and compare
  --minified-dir <path>      Local directory override for VM C minified addon (enables VM C)
  --scenarios <csv>          Comma-separated scenarios from P0,P1,P2,P3,P4 (default: P0,P1,P2,P3,P4)
  --verbose                  Print per-scenario snapshot diagnostics
  -h, --help                 Show this help message`);
}

function parseArgs(argv) {
  const opts = {
    baselineRef: DEFAULT_BASELINE_REF,
    baselineDir: null,
    workingDir: DEFAULT_WORKING_DIR,
    checkMinified: false,
    minifiedDir: null,
    scenarios: [...ALL_SCENARIO_IDS],
    verbose: false,
    help: false,
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const nextVal = (flag) => {
      if (i + 1 >= argv.length) {
        throw new Error(`Missing value for ${flag}`);
      }
      return argv[++i];
    };

    if (arg === "-h" || arg === "--help") {
      opts.help = true;
    } else if (arg === "--baseline-ref") {
      opts.baselineRef = nextVal(arg);
    } else if (arg.startsWith("--baseline-ref=")) {
      opts.baselineRef = arg.slice("--baseline-ref=".length);
    } else if (arg === "--baseline-dir") {
      opts.baselineDir = path.resolve(nextVal(arg));
    } else if (arg.startsWith("--baseline-dir=")) {
      opts.baselineDir = path.resolve(arg.slice("--baseline-dir=".length));
    } else if (arg === "--working-dir") {
      opts.workingDir = path.resolve(nextVal(arg));
    } else if (arg.startsWith("--working-dir=")) {
      opts.workingDir = path.resolve(arg.slice("--working-dir=".length));
    } else if (arg === "--check-minified") {
      opts.checkMinified = true;
    } else if (arg === "--minified-dir") {
      opts.minifiedDir = path.resolve(nextVal(arg));
      opts.checkMinified = true;
    } else if (arg.startsWith("--minified-dir=")) {
      opts.minifiedDir = path.resolve(arg.slice("--minified-dir=".length));
      opts.checkMinified = true;
    } else if (arg === "--scenarios") {
      opts.scenarios = parseScenarioList(nextVal(arg));
    } else if (arg.startsWith("--scenarios=")) {
      opts.scenarios = parseScenarioList(arg.slice("--scenarios=".length));
    } else if (arg === "--verbose") {
      opts.verbose = true;
    } else {
      throw new Error(`Unknown CLI flag: ${arg}`);
    }
  }

  return opts;
}

function parseScenarioList(csv) {
  const raw = String(csv || "")
    .split(",")
    .map((s) => s.trim().toUpperCase())
    .filter(Boolean);
  if (raw.length === 0) {
    throw new Error("--scenarios must specify at least one scenario (P0..P4)");
  }
  const seen = new Set();
  const out = [];
  for (const id of raw) {
    if (!ALL_SCENARIO_IDS.includes(id)) {
      throw new Error(`Unknown scenario '${id}'. Allowed: ${ALL_SCENARIO_IDS.join(",")}`);
    }
    if (!seen.has(id)) {
      seen.add(id);
      out.push(id);
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// Baseline Extraction (Windows-Safe) & Optional Minified Build
// ---------------------------------------------------------------------------

function extractBaselineFromGit(ref, destDir) {
  let sha;
  try {
    sha = execFileSync("git", ["-C", REPO_ROOT, "rev-parse", "--verify", `${ref}^{commit}`], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
    }).trim();
  } catch (err) {
    const stderr = err && err.stderr ? String(err.stderr).trim() : String(err);
    throw new Error(`Failed to resolve --baseline-ref '${ref}': ${stderr}`);
  }

  const gitShowBuffer = (posixRel) => {
    try {
      return execFileSync("git", ["-C", REPO_ROOT, "show", `${ref}:OpenSummon/${posixRel}`], {
        maxBuffer: 16 * 1024 * 1024,
        stdio: ["ignore", "pipe", "pipe"],
      });
    } catch (err) {
      const stderr = err && err.stderr ? String(err.stderr).trim() : String(err);
      throw new Error(`git show ${ref}:OpenSummon/${posixRel} failed: ${stderr}`);
    }
  };

  fs.mkdirSync(destDir, { recursive: true });

  const tocBuf = gitShowBuffer("OpenSummon.toc");
  fs.writeFileSync(path.join(destDir, "OpenSummon.toc"), tocBuf);

  const bindingsBuf = gitShowBuffer("Bindings.xml");
  fs.writeFileSync(path.join(destDir, "Bindings.xml"), bindingsBuf);

  const tocLuaRels = tocBuf
    .toString("utf8")
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.length > 0 && !line.startsWith("#"));

  const resolvedDest = path.resolve(destDir);
  for (const rel of tocLuaRels) {
    const posixRel = rel.replace(/\\/g, "/");
    const segments = posixRel.split("/");
    if (
      posixRel.startsWith("/") ||
      /^[A-Za-z]:/.test(posixRel) ||
      segments.some((seg) => seg === "" || seg === "." || seg === "..")
    ) {
      throw new Error(`Unsafe path in baseline OpenSummon.toc: ${rel}`);
    }
    const outPath = path.resolve(resolvedDest, ...segments);
    const relCheck = path.relative(resolvedDest, outPath);
    if (!relCheck || relCheck.startsWith("..") || path.isAbsolute(relCheck)) {
      throw new Error(`Baseline TOC path escapes destination directory: ${rel}`);
    }
    fs.mkdirSync(path.dirname(outPath), { recursive: true });
    fs.writeFileSync(outPath, gitShowBuffer(posixRel));
  }

  return { sha, luaCount: tocLuaRels.length, totalFiles: tocLuaRels.length + 2 };
}

function findPython3() {
  const candidates = [];
  if (process.env.OPENSUMMON_PYTHON) candidates.push({ cmd: process.env.OPENSUMMON_PYTHON, args: [] });
  if (process.env.PYTHON) candidates.push({ cmd: process.env.PYTHON, args: [] });
  if (process.platform === "win32") candidates.push({ cmd: "py", args: ["-3"] });
  candidates.push({ cmd: "python3", args: [] }, { cmd: "python", args: [] });

  for (const cand of candidates) {
    const res = spawnSync(cand.cmd, [...cand.args, "--version"], { encoding: "utf8" });
    if (res.status === 0 && /Python 3\./i.test(`${res.stdout || ""}${res.stderr || ""}`)) {
      return cand;
    }
  }
  throw new Error("Could not find a Python 3 interpreter to run scripts/package_addon.py");
}

function buildMinifiedAddon(workingDir, outDir) {
  const python = findPython3();
  const packagerPath = path.join(REPO_ROOT, "scripts", "package_addon.py");
  if (!fs.existsSync(packagerPath)) {
    throw new Error(`Packager script not found: ${packagerPath}`);
  }
  const res = spawnSync(
    python.cmd,
    [...python.args, packagerPath, "--source", workingDir, "--out", outDir, "--strict-budget"],
    { cwd: REPO_ROOT, encoding: "utf8", maxBuffer: 16 * 1024 * 1024 }
  );
  if (res.status !== 0) {
    const out = [res.stdout, res.stderr].filter(Boolean).join("\n").trim();
    throw new Error(`package_addon.py exited with ${res.status}:\n${out}`);
  }
  return { pythonExe: [python.cmd, ...python.args].join(" "), summary: (res.stdout || "").trim() };
}

function verifyAddonDir(dir, label) {
  const tocPath = path.join(dir, "OpenSummon.toc");
  if (!fs.existsSync(tocPath)) {
    throw new Error(`${label} directory is missing OpenSummon.toc: ${dir}`);
  }
  const files = readTocFiles(dir);
  if (files.length !== 20) {
    throw new Error(`${label} expected 20 TOC Lua files, found ${files.length} in ${dir}`);
  }
  for (const file of files) {
    if (!fs.existsSync(file)) {
      throw new Error(`${label} missing TOC Lua file: ${file}`);
    }
  }
  return files;
}

function checkWorldMapPinsRawStatic(addonDir, label) {
  const wmpPath = path.join(addonDir, "UI", "WorldMapPins.lua");
  const raw = fs.readFileSync(wmpPath, "utf8");
  const hits = [];
  if (raw.includes(":SetAlpha(0)")) hits.push(":SetAlpha(0)");
  if (raw.includes("SetBackdrop(")) hits.push("SetBackdrop(");
  if (hits.length > 0) {
    throw new Error(
      `${label} static 17t-2 check failed on UI/WorldMapPins.lua: forbidden raw pattern(s) found: ${hits.join(", ")}`
    );
  }
}

// ---------------------------------------------------------------------------
// Deterministic Lua Harness Prelude (Zero Duplicate WoW Mocks)
// ---------------------------------------------------------------------------

const DETERMINISTIC_INIT_LUA = `
  math.randomseed(${PARITY_RNG_SEED})
  MockState.time = 1000
  MockState.epoch = 1735500000
  MockState.playerName = "ParityHost"
  MockState.playerClass = "WARLOCK"
  MockState.playerLevel = 60
  MockState.faction = "Horde"
  MockState.realm = "EU-PvE"
  MockState.guid = "Player-4454-00001234"
  MockState.zone = "Orgrimmar"
  MockState.subZone = ""
  MockState.mapID = 1454
  MockState.mapType = 3
  MockState.mapX = 0.452
  MockState.mapY = 0.638
  MockState.shards = 10
  MockState.resting = true
  MockState.liminalScrolls = 3
  MockState.liminalScrollCdStart = 0
  MockState.liminalScrollCdDur = 0
  MockState.uiErrors = {}
  MockState.texSetAllPoints = 0
  local function __wrapCreateTex(frame)
    if type(frame) ~= "table" or type(frame.CreateTexture) ~= "function" then return frame end
    local origCreateTex = frame.CreateTexture
    frame.CreateTexture = function(self, ...)
      local tex = origCreateTex(self, ...)
      if type(tex) == "table" and tex.SetAllPoints == nil then
        tex.SetAllPoints = function()
          MockState.texSetAllPoints = MockState.texSetAllPoints + 1
        end
      end
      return tex
    end
    return frame
  end
  __wrapCreateTex(UIParent)
  __wrapCreateTex(Minimap)
  __wrapCreateTex(GameTooltip)
  local __origCreateFrame = CreateFrame
  CreateFrame = function(...)
    return __wrapCreateTex(__origCreateFrame(...))
  end
  UISpecialFrames = {}
  UIErrorsFrame = {
    AddMessage = function(_, msg)
      MockState.uiErrors[#MockState.uiErrors + 1] = tostring(msg or "")
    end,
  }
`;

const PARITY_AFTER_INIT_LUA = `
  local OS = _G.OpenSummon
  assert(type(OS) == "table" and type(OS.Emit) == "function", "OpenSummon.Emit missing after Core/Init.lua")

  local function __isWidget(v)
    return type(v) == "table" and rawget(v, "_type") ~= nil and type(rawget(v, "_scripts")) == "table"
  end

  local function __sanitizeArg(v, seen, depth)
    depth = depth or 0
    if depth > 6 then return "<depth>" end
    local tv = type(v)
    if tv == "nil" or tv == "boolean" or tv == "number" or tv == "string" then
      return v
    elseif tv == "function" then
      return "<function>"
    elseif tv == "table" then
      if __isWidget(v) then
        return "<widget:" .. tostring(rawget(v, "_type")) .. ":" .. tostring(rawget(v, "_name") or "") .. ">"
      end
      seen = seen or {}
      if seen[v] then return "<cycle>" end
      seen[v] = true
      local out = {}
      for k, val in pairs(v) do
        out[k] = __sanitizeArg(val, seen, depth + 1)
      end
      seen[v] = nil
      return out
    end
    return "<" .. tv .. ">"
  end

  local __events = {}
  _G.__PARITY_EVENTS = __events
  _G.__PARITY_IS_WIDGET = __isWidget
  _G.__PARITY_SANITIZE_ARG = __sanitizeArg

  -- Intercept OS.Emit right after Core/Init.lua loads so modules that cache
  -- local Emit = OS.Emit (e.g. Core/TestMode.lua) route through the identical wrapper.
  local __origEmit = OS.Emit
  OS.Emit = function(ev, ...)
    local n = select("#", ...)
    local args = {}
    for i = 1, n do
      local v = select(i, ...)
      if v == nil then
        args[i] = "<nil>"
      else
        args[i] = __sanitizeArg(v)
      end
    end
    __events[#__events + 1] = {
      event = tostring(ev),
      argc = n,
      args = args,
    }
    return __origEmit(ev, ...)
  end
`;

const PARITY_PRELUDE_LUA = `
  math.randomseed(${PARITY_RNG_SEED})
  local OS = _G.OpenSummon
  assert(type(OS) == "table", "OpenSummon global table missing after TOC load")

  local __isWidget = _G.__PARITY_IS_WIDGET
  local __PARITY = {
    events = _G.__PARITY_EVENTS or {},
    macroCheckpoints = {},
    unorderedBatches = {},
    apiSurface = nil,
  }

  local function __escStr(s)
    local out = {}
    for i = 1, #s do
      local b = string.byte(s, i)
      if b == 92 then out[#out + 1] = "\\\\\\\\"
      elseif b == 34 then out[#out + 1] = '\\\\"'
      elseif b == 8 then out[#out + 1] = "\\\\b"
      elseif b == 12 then out[#out + 1] = "\\\\f"
      elseif b == 10 then out[#out + 1] = "\\\\n"
      elseif b == 13 then out[#out + 1] = "\\\\r"
      elseif b == 9 then out[#out + 1] = "\\\\t"
      elseif b < 32 then out[#out + 1] = string.format("\\\\u%04x", b)
      else out[#out + 1] = string.char(b) end
    end
    return table.concat(out)
  end

  local function __encodeKey(k)
    local tk = type(k)
    if tk == "string" then
      if k:sub(1, 1) == "<" and k:find("^<[a-z]+:") then
        return "<string:" .. k .. ">"
      end
      return k
    end
    return "<" .. tk .. ":" .. tostring(k) .. ">"
  end

  local function __encode(v, seen, depth)
    depth = depth or 0
    if depth > 24 then return '"<max_depth>"' end
    local tv = type(v)
    if tv == "nil" then
      return "null"
    elseif tv == "boolean" then
      return v and "true" or "false"
    elseif tv == "number" then
      if v ~= v then return '"__NAN__"' end
      if v == math.huge then return '"__INF__"' end
      if v == -math.huge then return '"__NEG_INF__"' end
      if v == 0 then return "0" end
      if math.floor(v) == v and math.abs(v) < 1e15 then
        return string.format("%.0f", v)
      end
      return string.format("%.15g", v)
    elseif tv == "string" then
      return '"' .. __escStr(v) .. '"'
    elseif tv == "function" then
      return '"<function>"'
    elseif tv == "table" then
      if __isWidget(v) then
        return '"<widget:' .. __escStr(tostring(rawget(v, "_type")) .. ":" .. tostring(rawget(v, "_name") or "")) .. '>"'
      end
      seen = seen or {}
      if seen[v] then return '"<cycle>"' end
      seen[v] = true
      local count, maxI, isArr = 0, 0, true
      for k in pairs(v) do
        count = count + 1
        if isArr then
          if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
            isArr = false
          elseif k > maxI then
            maxI = k
          end
        end
      end
      local res
      if count == 0 then
        res = "{}"
      elseif isArr and maxI == count then
        local parts = {}
        for i = 1, count do
          parts[i] = __encode(v[i], seen, depth + 1)
        end
        res = "[" .. table.concat(parts, ",") .. "]"
      else
        local keyList = {}
        for k in pairs(v) do
          keyList[#keyList + 1] = { raw = k, str = __encodeKey(k), tk = type(k) }
        end
        table.sort(keyList, function(a, b)
          if a.str ~= b.str then return a.str < b.str end
          return a.tk < b.tk
        end)
        local parts = {}
        for i = 1, #keyList do
          local item = keyList[i]
          parts[i] = '"' .. __escStr(item.str) .. '":' .. __encode(v[item.raw], seen, depth + 1)
        end
        res = "{" .. table.concat(parts, ",") .. "}"
      end
      seen[v] = nil
      return res
    end
    return '"<' .. __escStr(tv) .. '>"'
  end

  -- Canonical sorted-set normalization ONLY for explicitly marked unordered pairs() cleanup batches.
  -- Optional opts.addonPred / opts.chatPred restrict sorting in-place to matching entries so
  -- sequential beacons or unrelated traffic never have their temporal order masked.
  function __PARITY.unorderedTx(tag, fn, opts)
    opts = opts or {}
    local aStart = #MockState.sentAddon + 1
    local cStart = #MockState.sentChat + 1
    fn()
    local aEnd = #MockState.sentAddon
    local cEnd = #MockState.sentChat

    local function sortFiltered(list, sIdx, eIdx, pred)
      if eIdx < sIdx then return nil, 0 end
      local indices = {}
      local items = {}
      for i = sIdx, eIdx do
        local m = list[i]
        if not pred or pred(m) then
          indices[#indices + 1] = i
          items[#items + 1] = m
        end
      end
      if #items > 1 then
        table.sort(items, function(x, y) return __encode(x) < __encode(y) end)
        for i = 1, #indices do
          list[indices[i]] = items[i]
        end
      end
      if #indices == 0 then return nil, 0 end
      return { indices[1], indices[#indices] }, #indices
    end

    local addonRange, addonCount = sortFiltered(MockState.sentAddon, aStart, aEnd, opts.addonPred)
    local chatRange, chatCount = sortFiltered(MockState.sentChat, cStart, cEnd, opts.chatPred)

    local rec = {
      tag = tostring(tag),
      addonCount = addonCount,
      chatCount = chatCount,
    }
    if addonRange then rec.addonRange = addonRange end
    if chatRange then rec.chatRange = chatRange end
    __PARITY.unorderedBatches[#__PARITY.unorderedBatches + 1] = rec
  end

  local function __inspectModuleKeys(tbl)
    if type(tbl) ~= "table" then return type(tbl) end
    local out = {}
    for k, v in pairs(tbl) do
      local sk = tostring(k)
      local tv = type(v)
      if tv == "function" then
        out[sk] = "function"
      elseif tv == "string" or tv == "number" or tv == "boolean" then
        out[sk] = { type = tv, value = v }
      elseif tv == "table" then
        if __isWidget(v) then
          out[sk] = "widget:" .. tostring(rawget(v, "_type"))
        else
          out[sk] = "table"
        end
      else
        out[sk] = tv
      end
    end
    return out
  end

  function __PARITY.captureApiSurface()
    local top = {}
    for k, v in pairs(OS) do
      local sk = tostring(k)
      local tv = type(v)
      if tv == "function" then
        top[sk] = "function"
      elseif tv == "string" or tv == "number" or tv == "boolean" then
        top[sk] = { type = tv, value = v }
      elseif tv == "table" then
        top[sk] = "table"
      else
        top[sk] = tv
      end
    end

    local submodules = {}
    local subNames = {
      "Block", "Places", "FairSort", "TestMode", "AdapterHost",
      "Driver", "Rider", "ChannelOutbox", "UITheme", "StepBar",
      "MinimapButton", "WorldMapPins", "QuickBookMenu", "MainWindow",
    }
    for i = 1, #subNames do
      local nm = subNames[i]
      submodules[nm] = __inspectModuleKeys(OS[nm])
    end
    if OS.MainWindow and type(OS.MainWindow.Helpers) == "table" then
      submodules["MainWindow.Helpers"] = __inspectModuleKeys(OS.MainWindow.Helpers)
    end

    local adapters = {}
    if OS.AdapterHost and type(OS.AdapterHost.List) == "function" then
      local list = OS.AdapterHost.List()
      for i = 1, #list do
        local ad = list[i]
        local fnKeys = {}
        for k, v in pairs(ad) do
          if type(v) == "function" then fnKeys[#fnKeys + 1] = tostring(k) end
        end
        table.sort(fnKeys)
        adapters[i] = {
          id = ad.id,
          label = ad.label,
          prefix = ad.prefix,
          enabledDefault = ad.enabledDefault,
          readOnly = ad.readOnly,
          isStub = ad.isStub,
          stubNote = ad.stubNote,
          supportsQuickRide = ad.supportsQuickRide,
          fnKeys = fnKeys,
        }
      end
    end

    return {
      top = top,
      defaults = OS.DEFAULTS,
      smarterFilterSame = (OS.SmarterFilter ~= nil and OS.SmarterFilter == (OS.AdapterHost and OS.AdapterHost.SmarterFilter)),
      submodules = submodules,
      adapters = adapters,
    }
  end

  local function __snapSecureBtn(name)
    local b = _G[name]
    if not b then return { exists = false } end
    return {
      exists = true,
      shown = b:IsShown() == true,
      visible = b:IsVisible() == true,
      enabled = b:IsEnabled() == true,
      attrType = b:GetAttribute("type"),
      macrotext = b:GetAttribute("macrotext"),
      _osLastMacro = b._osLastMacro,
      _osAccent = b._osAccent,
      _osDimmed = b._osDimmed == true,
      _osAttention = b._osAttention == true,
      text = b.text and b.text:GetText() or b:GetText(),
      sub = b.sub and b.sub:GetText() or nil,
    }
  end

  local function __snapFrameVis(f)
    if not f then return { exists = false } end
    return {
      exists = true,
      shown = f:IsShown() == true,
      visible = f:IsVisible() == true,
    }
  end

  function __PARITY.captureMacros()
    local UI = OS.MainWindow
    return {
      OpenSummonCastButton = __snapSecureBtn("OpenSummonCastButton"),
      OpenSummonMageCastButton = __snapSecureBtn("OpenSummonMageCastButton"),
      OpenSummonRiderHudBtn = __snapSecureBtn("OpenSummonRiderHudBtn"),
      frames = {
        main = __snapFrameVis(UI and UI.frame),
        miniHud = __snapFrameVis(UI and UI.miniHud),
        mageMiniHud = __snapFrameVis(UI and UI.mageMiniHud),
        riderHud = __snapFrameVis(UI and UI.riderHud),
      },
    }
  end

  function __PARITY.checkpointMacros(label)
    __PARITY.macroCheckpoints[#__PARITY.macroCheckpoints + 1] = {
      label = tostring(label),
      buttons = __PARITY.captureMacros(),
    }
  end

  function __PARITY.finalize(results)
    if not __PARITY.apiSurface then
      __PARITY.apiSurface = __PARITY.captureApiSurface()
    end
    local payload = {
      apiSurface = __PARITY.apiSurface,
      tx = {
        sentAddon = MockState.sentAddon,
        sentChat = MockState.sentChat,
        unorderedBatches = __PARITY.unorderedBatches,
      },
      sideEffects = {
        prints = MockState.prints,
        uiErrors = MockState.uiErrors,
        invited = MockState.invited,
        uninvited = MockState.uninvited,
        initiatedTrade = MockState.initiatedTrade,
        leftParty = MockState.leftParty,
        acceptedGroup = MockState.acceptedGroup,
        declinedGroup = MockState.declinedGroup,
        confirmedSummon = MockState.confirmedSummon,
        hiddenPopups = MockState.hiddenPopups,
        soundCalls = MockState.soundCalls,
        flashedIcon = MockState.flashedIcon,
        cvars = MockState.cvars,
        chatOpened = MockState.chatOpened,
        tellsOpened = MockState.tellsOpened,
        joinedAttempts = MockState.joinedAttempts,
        removedChannels = MockState.removedChannels,
        setBackdropCalls = MockState.setBackdropCalls,
        setAlphaZeroCalls = MockState.setAlphaZeroCalls,
        texSetAllPoints = MockState.texSetAllPoints,
      },
      events = __PARITY.events,
      macros = {
        checkpoints = __PARITY.macroCheckpoints,
        final = __PARITY.captureMacros(),
      },
      db = _G.OpenSummonDB,
      results = results or {},
      errors = _G.__OS_TEST_ERRORS or {},
    }
    _G.__PARITY_JSON = __encode(payload)
  end

  _G.__PARITY = __PARITY
`;

// ---------------------------------------------------------------------------
// Deterministic Parity Scenarios P0..P4
// ---------------------------------------------------------------------------

const SCENARIO_SCRIPTS = {
  P0: {
    title: "Core (boot, EnsureDB, Places, Blocklist, FairSort, FormatMoney/Template, SmarterFilter)",
    lua: `
      local OS = _G.OpenSummon
      local P = _G.__PARITY
      OS.FireWowEvent("ADDON_LOADED", "OpenSummon")
      OS.FireWowEvent("PLAYER_LOGIN")
      P.apiSurface = P.captureApiSurface()

      -- 1. EnsureDB + ClampTipPct + whisperKeyword="" + secretSet + UTF-8 + identity helpers
      OS.EnsureDB()
      local clampSamples = {}
      local clampInputs = { "__NIL__", "", "20", "bad", -10, 0, 19.4, 19.7, 20.5, 100, 500, 999 }
      for i = 1, #clampInputs do
        local v = clampInputs[i]
        if v == "__NIL__" then v = nil end
        clampSamples[i] = OS.ClampTipPct(v)
      end
      OS.db.driver.tipThresholdPct = 19.7
      OS.EnsureDB()
      local ensureDbRoundedPct = OS.db.driver.tipThresholdPct
      OS.db.driver.tipThresholdPct = 20
      OS.db.driver.whisperKeyword = ""
      OS.EnsureDB()
      local ensureDbEmptyWhisperKw = OS.db.driver.whisperKeyword
      OS.db.driver.whisperKeyword = "summon"
      OS.EnsureDB()

      -- Secret-value sanitization checks (MockState.secretSet)
      local secSentinel = "__PARITY_SECRET_VAL__"
      MockState.secretSet[secSentinel] = true
      local secretChecks = {
        isSecretTrue = OS.IsSecret(secSentinel),
        isSecretFalse = OS.IsSecret("plain"),
        isSecretNil = OS.IsSecret(nil),
        plainFallback = OS.Plain(secSentinel, "fallback"),
        plainOk = OS.Plain("ok", "fallback"),
        strFallback = OS.Str(secSentinel, "fb"),
        numFallback = OS.Num(secSentinel, 42),
        optNumNil = OS.OptNum(secSentinel),
        sanitizeEmpty = OS.Sanitize(secSentinel, 40),
        cleanTplFallback = OS.CleanTpl(secSentinel, 40, "defTpl"),
        fmtTplSecret = OS.FormatTemplate("Hi {rider} {price}", { rider = secSentinel, price = 15000 }, 80),
      }
      MockState.secretSet[secSentinel] = nil

      -- Multi-byte UTF-8 helpers (Latin-1 & Cyrillic)
      local utf8Checks = {
        truncBoundary = OS.TruncUtf8("Caf\\195\\169\\208\\159\\209\\128\\208\\184\\208\\178\\208\\181\\209\\130", 6),
        lowerLatin = OS.LowerUtf8("CAF\\195\\137 \\195\\132\\195\\150\\195\\156"),
        lowerCyrillic = OS.LowerUtf8("\\208\\159\\208\\160\\208\\152\\208\\146\\208\\149\\208\\162 \\208\\129"),
      }

      -- Channel slot stats, addon-whisper suppression & peer metadata helpers
      OS.NoteAddonWhisper("GhostPeer-EU-PvE", 10)
      local coreMetaChecks = {
        channelSlots = OS.GetChannelSlotStats(),
        suppressedActive = OS.IsSuppressedNotFound("GhostPeer-EU-PvE"),
        suppressedOther = OS.IsSuppressedNotFound("OtherPeer-EU-PvE"),
        serverClaim = OS.NoteServerClaim("peerclaim1", "A4454"),
        peerVersion = OS.NotePeerVersion("0.5.9", "peerver1"),
      }

      local identity = {
        cleanOwn = OS.CleanName("Jean-Luc-EU-PvE"),
        cleanForeign = OS.CleanName("Jean-Luc-OtherRealm"),
        keyOwn = OS.Key("Two Word-EU-PvE"),
        cleanTplOk = OS.CleanTpl("  Hi |cff00ff00there~\\nworld  ", 40, "fallback"),
        cleanTplEmpty = OS.CleanTpl("   ||~   ", 40, "fallback"),
        parseMoney1 = OS.ParseMoney("2g 50s"),
        parseMoney2 = OS.ParseMoney("1.5g"),
        parseMoney3 = OS.ParseMoney("0"),
      }

      -- 2. Places normalize / match / GoesTo / Coords / Current / MiniMapPos
      local allPlaces = OS.Places.All()
      local n1Name, n1Key = OS.Places.Normalize("org")
      local n2Name, n2Key = OS.Places.Normalize("Swamp of Sorrows")
      local n3Name, n3Key = OS.Places.Normalize("  Booty Bay!  ")
      local n4Name, n4Key = OS.Places.Normalize("Custom Camp")
      local m1 = OS.Places.Match("WTS summon to brm 2g")
      local m2 = OS.Places.Match("lhc")
      local m3 = OS.Places.Match("sm cath")
      local m4 = OS.Places.Match("rog'mar")
      local cMap, cX, cY = OS.Places.Coords()
      local curName, curKey = OS.Places.Current()
      local mmX1, mmY1, mmC1 = OS.Places.MiniMapPos("orgrimmar")
      local mmX2, mmY2, mmC2 = OS.Places.MiniMapPos("kargath")
      local mmX3, mmY3, mmC3 = OS.Places.MiniMapPos("rog'mar")

      local placesRes = {
        count = #allPlaces,
        firstKey = allPlaces[1] and allPlaces[1].key or nil,
        lastKey = allPlaces[#allPlaces] and allPlaces[#allPlaces].key or nil,
        byKeyOrg = OS.Places.ByKey("orgrimmar"),
        byKeySt = OS.Places.ByKey("stonard"),
        byKeyMissing = OS.Places.ByKey("no_such_place_xyz"),
        norm = {
          { n1Name, n1Key },
          { n2Name, n2Key },
          { n3Name, n3Key },
          { n4Name, n4Key },
        },
        matches = {
          m1 and m1.key or nil,
          m2 and m2.key or nil,
          m3 and m3.key or nil,
          m4 and m4.key or nil,
        },
        goesTo = {
          stonardSwamp = OS.Places.GoesTo("Stonard", "Swamp of Sorrows"),
          orgDurotar = OS.Places.GoesTo("Orgrimmar", "Durotar"),
          orgSw = OS.Places.GoesTo("Orgrimmar", "Stormwind"),
        },
        coords = { cMap, cX, cY },
        current = { curName, curKey },
        miniMap = {
          { mmX1, mmY1, mmC1 },
          { mmX2, mmY2, mmC2 },
          { mmX3, mmY3, mmC3 },
        },
      }

      -- 3. Blocklist CRUD
      local bEmptyOk, bEmptyErr = OS.Block.Add("", "both")
      local bSelfOk, bSelfErr = OS.Block.Add("ParityHost", "both")
      OS.db.driver.crew = { "CrewBuddy" }
      local bCrewOk, bCrewErr = OS.Block.Add("CrewBuddy", "both")
      OS.db.driver.crew = {}
      local bAdd1Ok = OS.Block.Add("Spammer-EU-PvE", "rider", "spam note", "manual")
      local bAdd2Ok = OS.Block.Add("BadLock-OtherRealm", "driver", "overpriced", "manual")
      local bPromoteOk = OS.Block.Add("Spammer", "driver", "", "auto")
      local bListMid = OS.Block.List()
      local bCountMid = OS.Block.Count()
      local bChecks = {
        spamRider = OS.Block.IsBlocked("Spammer", "rider"),
        spamDriver = OS.Block.IsBlocked("Spammer-EU-PvE", "driver"),
        badDriver = OS.Block.IsBlocked("BadLock-OtherRealm", "driver"),
        badRider = OS.Block.IsBlocked("BadLock-OtherRealm", "rider"),
        innocent = OS.Block.IsBlocked("CleanPlayer", "any"),
      }
      local bGet = OS.Block.Get("Spammer")
      local bRemOk = OS.Block.Remove("Spammer-EU-PvE")
      local bRemMiss = OS.Block.Remove("NeverBlocked")
      local bListAfter = OS.Block.List()
      local bCountAfter = OS.Block.Count()

      local blockRes = {
        empty = { bEmptyOk, bEmptyErr },
        self = { bSelfOk, bSelfErr },
        crewProtected = { bCrewOk, bCrewErr },
        add1 = bAdd1Ok,
        add2 = bAdd2Ok,
        promote = bPromoteOk,
        countMid = bCountMid,
        listMid = bListMid,
        checks = bChecks,
        getSpammer = bGet,
        remOk = bRemOk,
        remMiss = bRemMiss,
        countAfter = bCountAfter,
        listAfter = bListAfter,
      }

      -- 4. FairSort comparator, Merge, SortLocations, QuickRidePrice, TieHash
      local stateRanks = {
        openFree = OS.FairSort.StateRank("open", 0, nil),
        openQueued = OS.FairSort.StateRank("open", 2, nil),
        openZeroSeats = OS.FairSort.StateRank("open", 0, 0),
        busy = OS.FairSort.StateRank("busy", 0, 2),
        paused = OS.FairSort.StateRank("paused", 0, 2),
        offline = OS.FairSort.StateRank("offline", 0, 2),
      }
      local tieHashes = {
        h1 = OS.FairSort.TieHash("alpha", "Orgrimmar", 1),
        h12 = OS.FairSort.TieHash("alpha", "Orgrimmar", 12),
        h23 = OS.FairSort.TieHash("bravo", "Orgrimmar", 23),
      }
      local letDownChecks = {
        active = OS.FairSort.IsLetDownActive(1735499000, 1735500000),
        expired = OS.FairSort.IsLetDownActive(1735400000, 1735500000),
        boolTrue = OS.FairSort.IsLetDownActive(true, 1735500000),
      }
      local qrPrices = {
        c0 = OS.FairSort.QuickRidePrice(0),
        c1 = OS.FairSort.QuickRidePrice(1),
        c4 = OS.FairSort.QuickRidePrice(4),
        c7 = OS.FairSort.QuickRidePrice(7),
        c12 = OS.FairSort.QuickRidePrice(12),
        withMedian = OS.FairSort.QuickRidePrice(2, { 12000, 14000, 16000 }),
      }
      local shouldRep = {
        readOnlyVsStruct = OS.FairSort.ShouldReplace(
          { adapterId = "chat", readOnly = true, state = "open", ts = 1000 },
          { adapterId = "native", readOnly = false, state = "open", ts = 990 }
        ),
        nativeOpenVsWuberPaused = OS.FairSort.ShouldReplace(
          { adapterId = "native", readOnly = false, state = "open", ts = 1000 },
          { adapterId = "wuber", readOnly = false, state = "paused", ts = 1010 }
        ),
        sameTsPriority = OS.FairSort.ShouldReplace(
          { adapterId = "wuber", readOnly = false, state = "open", ts = 1000 },
          { adapterId = "native", readOnly = false, state = "open", ts = 1000 }
        ),
      }

      local merged = OS.FairSort.Merge({
        native = {
          shared = {
            adapterId = "native", name = "SharedLock", dest = "Orgrimmar", price = 15000,
            state = "open", seats = nil, queue = 0, faction = "H", ts = 1000,
            quickRide = true, driverLevel = 60, mageScroll = true, magePrice = 5000, resting = true,
          },
          solo = {
            adapterId = "native", name = "SoloLock", dest = "Kargath", price = 20000,
            state = "open", seats = 2, queue = 1, faction = "H", ts = 1000,
          },
        },
        wuber = {
          shared = {
            adapterId = "wuber", name = "SharedLock-EU-PvE", dest = "Orgrimmar", price = 18000,
            state = "paused", seats = 3, queue = 0, faction = "H", ts = 1005,
            mapID = 1454, x = 0.45, y = 0.63, note = "wuber note",
          },
        },
        chat = {
          shared = {
            adapterId = "chat", name = "SharedLock", dest = "Orgrimmar", price = 25000,
            state = "open", readOnly = true, faction = "H", ts = 1000,
          },
        },
      }, "H")
      table.sort(merged, function(a, b) return a.key < b.key end)

      local sortedPrice = OS.FairSort.Sort({
        { key = "chatguy", name = "ChatGuy", dest = "Orgrimmar", state = "open", price = 15000, magePrice = 9000, queue = 0, readOnly = true },
        { key = "fullguy", name = "FullGuy", dest = "Orgrimmar", state = "open", price = 15000, magePrice = 4000, queue = 0, seats = 0 },
        { key = "favguy", name = "FavGuy", dest = "Orgrimmar", state = "open", price = 25000, magePrice = 8000, queue = 0 },
        { key = "letguy", name = "LetGuy", dest = "Orgrimmar", state = "open", price = 5000, magePrice = 1000, queue = 0 },
        { key = "openguy", name = "OpenGuy", dest = "Orgrimmar", state = "open", price = 15000, magePrice = 3000, queue = 0 },
      }, {
        hour = 10,
        epoch = 1735500000,
        dest = "Orgrimmar",
        favs = { favguy = true },
        letDown = { letguy = 1735499500 },
      })
      local sortedMage = OS.FairSort.Sort(sortedPrice, {
        hour = 10,
        epoch = 1735500000,
        dest = "Orgrimmar",
        priceField = "magePrice",
      })
      local sortedLocs = OS.FairSort.SortLocations({
        { key = "kargath", availTier = 2, displayPrice = 20000, freeCount = 1, openBookableCount = 1, minQueue = 0 },
        { key = "orgrimmar", availTier = 1, displayPrice = 15000, freeCount = 2, openBookableCount = 3, minQueue = 0 },
        { key = "gadgetzan", availTier = 1, displayPrice = 15000, freeCount = 1, openBookableCount = 2, minQueue = 0, allPenalized = true },
      })

      local function keysOf(list)
        local out = {}
        for i = 1, #list do out[i] = list[i].key end
        return out
      end

      local fairSortRes = {
        stateRanks = stateRanks,
        tieHashes = tieHashes,
        letDownChecks = letDownChecks,
        qrPrices = qrPrices,
        shouldRep = shouldRep,
        merged = merged,
        sortedPriceKeys = keysOf(sortedPrice),
        sortedMageKeys = keysOf(sortedMage),
        sortedLocKeys = keysOf(sortedLocs),
      }

      -- 5. FormatMoney & FormatTemplate (including {paid}, {tip}, literal % safety)
      local fmtRes = {
        moneyFree = OS.FormatMoney(0, "Free"),
        moneyZero = OS.FormatMoney(0),
        money50c = OS.FormatMoney(50),
        money1g25s = OS.FormatMoney(12500),
        money10g = OS.FormatMoney(100000),
        tplTip = OS.FormatTemplate(
          "Thanks for the {tip} tip ({paid} total, 100% legit), {rider}! Fare was {price} to {dest} by {driver}.",
          { rider = "Bob", driver = "ParityHost", dest = "Orgrimmar", price = "2g", paid = "2g 60s", tip = "60s", kw = "summon" },
          180
        ),
        tplAd = OS.FormatTemplate(
          "{dest} summon ({price}) - whisper {kw} to {driver}!",
          { dest = "Kargath", price = 15000, kw = "123", driver = "ParityHost" },
          180
        ),
        tplClamp = OS.FormatTemplate("Prefix {rider} " .. string.rep("x", 80), { rider = "Alice" }, 30),
      }

      -- 6. OS.SmarterFilter + hv/hc upvalue & cache invalidation + mapID fallback
      local origGetMapInfo = C_Map.GetMapInfo
      C_Map.GetMapInfo = function(id)
        if id == 9991 then return { mapID = 9991, name = "Silithus Wastes" } end
        return origGetMapInfo(id)
      end

      local function inspectSmarterFilterUpvalues()
        if type(debug) ~= "table" or type(debug.getupvalue) ~= "function" then
          return { available = false }
        end
        local foundHv, hvType, hvVal = false, nil, nil
        local foundHc, hcType, hcCount = false, nil, 0
        local idx = 1
        while true do
          local name, val = debug.getupvalue(OS.SmarterFilter, idx)
          if not name then break end
          if name == "hv" then
            foundHv, hvType, hvVal = true, type(val), val
          elseif name == "hc" then
            foundHc, hcType = true, type(val)
            if type(val) == "table" then
              for _ in pairs(val) do hcCount = hcCount + 1 end
            end
          end
          idx = idx + 1
        end
        return {
          available = true,
          foundHv = foundHv,
          hvType = hvType,
          hvVal = hvVal,
          foundHc = foundHc,
          hcType = hcType,
          hcCount = hcCount,
        }
      end

      OS.AdapterHost.ClearSightings()
      OS.AdapterHost.ReportDriver("native", { name = "Emi", dest = "Stonard", price = 15000, state = "open", seats = 3, faction = "H", note = "fast clickers ready" })
      OS.AdapterHost.ReportDriver("native", { name = "DuroHost", dest = "Orgrimmar", price = 10000, state = "open", seats = 3, faction = "H" })
      OS.AdapterHost.ReportDriver("native", { name = "StvHost", dest = "Booty Bay", price = 15000, state = "open", seats = 3, faction = "H" })
      OS.AdapterHost.ReportDriver("native", { name = "BrmHost", dest = "Blackrock Spire", price = 15000, state = "open", seats = 3, faction = "H" })
      OS.AdapterHost.ReportDriver("native", { name = "SmHost", dest = "Scarlet Monastery", price = 15000, state = "open", seats = 3, faction = "H" })
      local allDrivers = OS.AdapterHost.GetDrivers("", false)
      local function namesOf(list)
        local out = {}
        for i = 1, #list do out[i] = list[i].name end
        return out
      end
      local filterRes = {
        all = namesOf(allDrivers),
        blank = namesOf(OS.SmarterFilter(allDrivers, "   ")),
        swamp = namesOf(OS.SmarterFilter(allDrivers, "Swamp")),
        emiSwamp = namesOf(OS.SmarterFilter(allDrivers, "EMI Swamp")),
        emiDurotar = namesOf(OS.SmarterFilter(allDrivers, "EMI Durotar")),
        stv = namesOf(OS.SmarterFilter(allDrivers, "stv")),
        brm = namesOf(OS.SmarterFilter(allDrivers, "brm")),
        sm = namesOf(OS.SmarterFilter(allDrivers, "sm")),
        clickers = namesOf(OS.SmarterFilter(allDrivers, "clickers")),
      }
      local sfUpvaluesBefore = inspectSmarterFilterUpvalues()

      -- Report new driver with mapID fallback -> bumps driversVersion, invalidates hv/hc
      OS.AdapterHost.ReportDriver("native", { name = "MapHost", dest = "Custom Camp", mapID = 9991, x = 0.5, y = 0.5, price = 20000, state = "open", seats = 3, faction = "H" })
      local allDrivers2 = OS.AdapterHost.GetDrivers("", false)
      filterRes.mapFallback = namesOf(OS.SmarterFilter(allDrivers2, "Silithus"))
      filterRes.upvaluesBefore = sfUpvaluesBefore
      filterRes.upvaluesAfter = inspectSmarterFilterUpvalues()
      filterRes.hvMatchesVersion = (filterRes.upvaluesAfter.hvVal == OS.AdapterHost.GetDriversVersion())
      C_Map.GetMapInfo = origGetMapInfo

      P.finalize({
        clampSamples = clampSamples,
        ensureDbRoundedPct = ensureDbRoundedPct,
        ensureDbEmptyWhisperKw = ensureDbEmptyWhisperKw,
        secretChecks = secretChecks,
        utf8Checks = utf8Checks,
        coreMetaChecks = coreMetaChecks,
        identity = identity,
        places = placesRes,
        blocklist = blockRes,
        fairSort = fairSortRes,
        format = fmtRes,
        smarterFilter = filterRes,
      })
    `,
  },

  P1: {
    title: "Driver + Core (shifts, CanInvite, Whisper, invite/paid/tip/thank/dismiss/ClearLog, TestMode)",
    lua: `
      local OS = _G.OpenSummon
      local D = OS.Driver
      local P = _G.__PARITY
      OS.FireWowEvent("ADDON_LOADED", "OpenSummon")
      OS.FireWowEvent("PLAYER_LOGIN")
      P.apiSurface = P.captureApiSurface()

      -- 1. CanInvite matrix (solo / leader / member / raid assist / raid member)
      local canInviteMatrix = {}
      MockState.inGroup, MockState.inRaid, MockState.isLeader, MockState.isAssist = false, false, false, false
      canInviteMatrix.solo = D.CanInvite()
      MockState.inGroup, MockState.inRaid, MockState.isLeader, MockState.isAssist = true, false, true, false
      canInviteMatrix.partyLeader = D.CanInvite()
      MockState.inGroup, MockState.inRaid, MockState.isLeader, MockState.isAssist = true, false, false, false
      canInviteMatrix.partyMember = D.CanInvite()
      MockState.inGroup, MockState.inRaid, MockState.isLeader, MockState.isAssist = true, true, false, true
      canInviteMatrix.raidAssist = D.CanInvite()
      MockState.inGroup, MockState.inRaid, MockState.isLeader, MockState.isAssist = true, true, false, false
      canInviteMatrix.raidMember = D.CanInvite()

      -- 2. MageSS-only shift rejection when in group & not leader
      OS.db.driver.warlockEnabled = false
      OS.db.driver.mageScrollEnabled = false
      MockState.inGroup, MockState.inRaid, MockState.isLeader, MockState.isAssist = true, false, false, false
      local msRejectEnableOk, msRejectEnableErr = D.SetMageScrollEnabled(true)
      OS.db.driver.mageScrollEnabled = true
      local msRejectOpenState = D.Open("Orgrimmar", 0, 3, "NonLeader")

      -- 3. Solo Warlock + MageSS dual shift open
      MockState.inGroup, MockState.inRaid, MockState.isLeader, MockState.isAssist = false, false, true, false
      OS.db.driver.warlockEnabled = true
      OS.db.driver.autoInvite = false
      OS.db.driver.inviteText = "Inviting {rider} to {dest} ({price})!"
      OS.db.driver.tipThresholdPct = 20
      OS.db.driver.autoKickAfterThanks = true
      local msEnableSoloOk = D.SetMageScrollEnabled(true)
      D.SetMageScrollPrice(5000)
      local openDualState = D.Open("Orgrimmar", 20000, 3, "Dual shift")
      local shiftDual = D.GetShift()
      local planIdle = D.NextButtonPlan()

      -- 4. Group non-leader transition on dual shift keeps Warlock open with mageScroll=false
      MockState.inGroup, MockState.isLeader = true, false
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      local shiftNonLeaderDual = D.GetShift()
      MockState.inGroup, MockState.isLeader = false, true
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")

      -- 4b. Crew add/remove, seats, Pause/Resume & Focus Sound CVar backup/restore
      local crewAdd1Ok, crewAdd1Err = D.AddCrew("ClickerOne")
      local crewAddDupOk, crewAddDupErr = D.AddCrew("ClickerOne")
      local seatsWithCrew = D.ComputeSeats()
      local crewRemOk = D.RemoveCrew("ClickerOne")
      local pausedState = D.Pause("manual")
      local resumedState = D.Resume()

      OS.db.driver.focusSound = true
      local focusOnOk = OS.SyncFocusSound()
      local focusActiveOn = OS.IsFocusSoundActive()
      local focusBackupOn = OS.db.stats and OS.db.stats._focusAudioBackup ~= nil
      OS.db.driver.focusSound = false
      local focusOffOk = OS.SyncFocusSound()
      local focusActiveOff = OS.IsFocusSoundActive()
      local focusBackupAfterOff = OS.db.stats and OS.db.stats._focusAudioBackup ~= nil

      -- 5. Whisper keyword = "" (empty disables non-aggressive match), then "summon" enters queue
      OS.db.driver.aggressiveWhispers = false
      OS.db.driver.whisperKeyword = ""
      OS.FireWowEvent("CHAT_MSG_WHISPER", "summon please", "IgnoredWhisper-EU-PvE")
      local queueCountAfterEmptyKw = #D.queue
      OS.db.driver.whisperKeyword = "summon"
      OS.FireWowEvent("CHAT_MSG_WHISPER", "summon please", "WhisperRider-EU-PvE")
      local whisperReqId = D.queue[1] and D.queue[1].id or nil

      -- 6. Structured request -> accept/invite -> join -> summon -> tip trade -> TipInfo/BuildThanksText -> MarkDone -> ThankCompleted -> DismissCompleted (live SUM + MSS)
      OS.Emit("RIDE_REQUEST", {
        id = "P1TIPR",
        rider = "TippyRider",
        rawRider = "TippyRider-EU-PvE",
        adapterId = "native",
        dest = "Orgrimmar",
        price = 20000,
      })
      local acceptTipOk, acceptTipErr = D.AcceptById("P1TIPR", false)
      local planAfterAccept = D.NextButtonPlan()

      MockState.inGroup = true
      MockState.groupMembers = {
        { unit = "party1", name = "TippyRider", realm = "EU-PvE", connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      D.OnSummonClicked("P1TIPR")
      OS.FireWowEvent("UNIT_SPELLCAST_START", "player", "Ritual of Summoning", 698)
      OS.FireWowEvent("UNIT_SPELLCAST_CHANNEL_START", "player", "Ritual of Summoning", 698)
      OS.Emit("RIDE_EVENT", { kind = "Y", id = "P1TIPR", from = "TippyRider-EU-PvE" })
      OS.Emit("RIDE_EVENT", { kind = "L", id = "P1TIPR", from = "TippyRider-EU-PvE" })

      -- Trade with +60s tip (30% >= 20%)
      MockState.npcName = "TippyRider"
      MockState.npcRealm = "EU-PvE"
      MockState.targetTradeMoney = 26000
      MockState.playerTradeMoney = 0
      OS.FireWowEvent("TRADE_SHOW")
      OS.FireWowEvent("TRADE_MONEY_CHANGED")
      OS.FireWowEvent("TRADE_CLOSED")
      OS.FireWowEvent("UI_INFO_MESSAGE", 1, ERR_TRADE_COMPLETE)

      local tipEntry = nil
      for i = 1, #D.queue do
        if D.queue[i].id == "P1TIPR" then tipEntry = D.queue[i]; break end
      end
      local tipInfo20 = tipEntry and D.TipInfo(tipEntry, 20) or nil
      local tipInfo50 = tipEntry and D.TipInfo(tipEntry, 50) or nil
      local tipInfoDrift = D.TipInfo({ price = 14000, paidAmount = 15400 }, 10)
      local thanksTextTip = tipEntry and D.BuildThanksText(tipEntry, 180) or nil
      local planPaidTip = D.NextButtonPlan()

      local markDoneTipOk = D.MarkDone("P1TIPR")
      local lastCompAfterDone = D.lastCompletedSum and {
        id = D.lastCompletedSum.id,
        rider = D.lastCompletedSum.rider,
        price = D.lastCompletedSum.price,
        paidAmount = D.lastCompletedSum.paidAmount,
        thanked = D.lastCompletedSum.thanked == true,
      } or nil

      local thankComp1Ok, thankComp1Err = D.ThankCompleted("P1TIPR", "sum")
      local lastCompSumAfterThank = D.lastCompletedSum
      local thankComp2Ok, thankComp2Err = D.ThankCompleted("P1TIPR", "sum")

      -- Positive DismissCompleted("sum", id) on a second unthanked completed SUM record
      OS.Emit("RIDE_REQUEST", {
        id = "P1DISM",
        rider = "DismissRider",
        rawRider = "DismissRider-EU-PvE",
        adapterId = "native",
        dest = "Orgrimmar",
        price = 20000,
      })
      D.AcceptById("P1DISM", true)
      local markDoneDismOk = D.MarkDone("P1DISM")
      local dismissSumLiveOk = D.DismissCompleted("sum", "P1DISM")
      local lastCompSumAfterDismiss = D.lastCompletedSum
      local dismissSumEmptyOk = D.DismissCompleted("sum", "P1DISM")

      -- Paid MageSS completion: ThankCompleted("mss") + positive DismissCompleted("mss", id)
      OS.Emit("RIDE_REQUEST", {
        id = "P1MSS1",
        rider = "MssThankRider",
        rawRider = "MssThankRider-EU-PvE",
        adapterId = "native",
        dest = "Orgrimmar",
        price = 5000,
        isMageScroll = true,
      })
      D.AcceptById("P1MSS1", true)
      D.MarkPaid("P1MSS1")
      local markDoneMss1Ok = D.MarkDone("P1MSS1")
      local lastCompMssAfterDone = D.lastCompletedMss and {
        id = D.lastCompletedMss.id,
        rider = D.lastCompletedMss.rider,
        price = D.lastCompletedMss.price,
        isMageScroll = D.lastCompletedMss.isMageScroll == true,
      } or nil
      local thankMssOk = D.ThankCompleted("P1MSS1", "mss")
      local lastCompMssAfterThank = D.lastCompletedMss

      OS.Emit("RIDE_REQUEST", {
        id = "P1MSS2",
        rider = "MssDismRider",
        rawRider = "MssDismRider-EU-PvE",
        adapterId = "native",
        dest = "Orgrimmar",
        price = 5000,
        isMageScroll = true,
      })
      D.AcceptById("P1MSS2", true)
      D.MarkDone("P1MSS2")
      local dismissMssLiveOk = D.DismissCompleted("mss", "P1MSS2")
      local lastCompMssAfterDismiss = D.lastCompletedMss
      local dismissMssEmptyOk = D.DismissCompleted("mss", "P1MSS2")

      -- 7. WhisperRider: MarkPaid + OnThanksClicked, then free MageSS bg-finish -> 8s _FlushBgKick UninviteUnit
      local markPaidOk = whisperReqId and D.MarkPaid(whisperReqId) or false
      MockState.groupMembers = {
        { unit = "party1", name = "WhisperRider", realm = "EU-PvE", connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      local onThanksOk = whisperReqId and D.OnThanksClicked(whisperReqId) or false

      -- Free MageSS background finish + 8s auto-uninvite (_FinishBgFree -> _bgKick -> _FlushBgKick)
      MockState.inGroup = false
      MockState.groupMembers = {}
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      D.SetHudLayout("allinone")
      D.SetMageScrollPrice(0)
      OS.Emit("RIDE_REQUEST", {
        id = "P1BGFR",
        rider = "BgFreeMage",
        rawRider = "BgFreeMage",
        adapterId = "native",
        dest = "Orgrimmar",
        price = 0,
        isMageScroll = true,
      })
      local bgFreeInvitedStage = nil
      for i = 1, #D.queue do
        if D.queue[i].id == "P1BGFR" then bgFreeInvitedStage = D.queue[i].stage; break end
      end
      MockState.inGroup = true
      MockState.groupMembers = {
        { unit = "party1", name = "BgFreeMage", connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      OS.Emit("RIDE_EVENT", { kind = "L", id = "P1BGFR", from = "BgFreeMage" })
      local bgFreeUninvImmediate = #MockState.uninvited
      local bgFreeLastCompMss = D.lastCompletedMss and D.lastCompletedMss.rider or nil
      MockState.time = MockState.time + 8.5
      OS.RunTickers()
      local bgFreeUninvAfter8s = #MockState.uninvited
      D.SetMageScrollPrice(5000)

      -- 8. Unordered pairs() pendingInvites expiry cleanup batch (narrow WHISPER predicate) + ClearLog("sum" / "mss")
      MockState.inGroup = false
      MockState.groupMembers = {}
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      OS.Emit("RIDE_REQUEST", { id = "P1EXP1", rider = "ExpireOne", rawRider = "ExpireOne", adapterId = "native", dest = "Orgrimmar", price = 20000 })
      OS.Emit("RIDE_REQUEST", { id = "P1EXP2", rider = "ExpireTwo", rawRider = "ExpireTwo", adapterId = "native", dest = "Orgrimmar", price = 20000 })
      local invExp1Ok, invExp1Err = D.OnInviteClicked("P1EXP1", true)
      local invExp2Ok, invExp2Err = D.OnInviteClicked("P1EXP2", true)
      -- Advance just before 60s expiry outside unorderedTx so periodic CHANNEL beacons stay strictly ordered
      MockState.time = MockState.time + 58
      OS.RunTickers()
      P.unorderedTx("pendingInvites_expire", function()
        MockState.time = MockState.time + 3
        OS.RunTickers()
      end, {
        addonPred = function(m) return m.chatType == "WHISPER" end,
      })
      local expStagesAfter = {}
      for i = 1, #D.queue do
        if D.queue[i].id == "P1EXP1" or D.queue[i].id == "P1EXP2" then
          expStagesAfter[D.queue[i].id] = D.queue[i].stage
        end
      end

      OS.Emit("RIDE_REQUEST", { id = "P1CLR1", rider = "ClearMe", rawRider = "ClearMe", adapterId = "native", dest = "Orgrimmar", price = 20000 })
      OS.Emit("RIDE_REQUEST", { id = "P1CLRM", rider = "ClearMss", rawRider = "ClearMss", adapterId = "native", dest = "Orgrimmar", price = 5000, isMageScroll = true })
      local clearLogSumCount = D.ClearLog("sum")
      local clearLogMssCount = D.ClearLog("mss")

      -- 9. TestMode enable -> OnDriverOpen -> timers -> measure 0 TX DURING TestMode -> disable teardown
      local txBeforeTm = #MockState.sentAddon + #MockState.sentChat
      local tmOn = OS.TestMode.SetEnabled(true)
      local tmDriverOpen = OS.TestMode.OnDriverOpen()
      local tmQueueCountOn = #D.queue
      MockState.time = MockState.time + 3.0
      OS.RunTickers()
      local txDuringTm = #MockState.sentAddon + #MockState.sentChat
      local tmOff = OS.TestMode.SetEnabled(false)
      local txAfterTm = #MockState.sentAddon + #MockState.sentChat

      local tmEventCount = 0
      for i = 1, #P.events do
        if P.events[i].event == "TESTMODE_CHANGED" then
          tmEventCount = tmEventCount + 1
        end
      end

      local closeState = D.Close()

      P.finalize({
        canInviteMatrix = canInviteMatrix,
        msReject = { msRejectEnableOk, msRejectEnableErr, msRejectOpenState },
        msEnableSoloOk = msEnableSoloOk,
        openDualState = openDualState,
        shiftDual = shiftDual,
        shiftNonLeaderDual = shiftNonLeaderDual,
        crewAndPause = {
          add1 = { crewAdd1Ok, crewAdd1Err },
          addDup = { crewAddDupOk, crewAddDupErr },
          seatsWithCrew = seatsWithCrew,
          remOk = crewRemOk,
          pausedState = pausedState,
          resumedState = resumedState,
          focusSound = { focusOnOk, focusActiveOn, focusBackupOn, focusOffOk, focusActiveOff, focusBackupAfterOff },
        },
        planIdle = planIdle,
        queueCountAfterEmptyKw = queueCountAfterEmptyKw,
        whisperReqId = whisperReqId,
        acceptTip = { acceptTipOk, acceptTipErr },
        planAfterAccept = planAfterAccept,
        tipInfo20 = tipInfo20,
        tipInfo50 = tipInfo50,
        tipInfoDrift = tipInfoDrift,
        thanksTextTip = thanksTextTip,
        planPaidTip = planPaidTip,
        markDoneTipOk = markDoneTipOk,
        lastCompAfterDone = lastCompAfterDone,
        thankComp = { thankComp1Ok, thankComp1Err, thankComp2Ok, thankComp2Err },
        lastCompSumAfterThank = lastCompSumAfterThank,
        dismissSum = { markDoneDismOk, dismissSumLiveOk, lastCompSumAfterDismiss, dismissSumEmptyOk },
        mssCompleted = {
          markDoneMss1Ok = markDoneMss1Ok,
          lastCompMssAfterDone = lastCompMssAfterDone,
          thankMssOk = thankMssOk,
          lastCompMssAfterThank = lastCompMssAfterThank,
          dismissMss = { dismissMssLiveOk, lastCompMssAfterDismiss, dismissMssEmptyOk },
        },
        markPaidOk = markPaidOk,
        onThanksOk = onThanksOk,
        bgFree = {
          invitedStage = bgFreeInvitedStage,
          uninvImmediate = bgFreeUninvImmediate,
          lastCompMss = bgFreeLastCompMss,
          uninvAfter8s = bgFreeUninvAfter8s,
        },
        uninvited = MockState.uninvited,
        pendingInvitesExp = {
          inv1 = { invExp1Ok, invExp1Err },
          inv2 = { invExp2Ok, invExp2Err },
          stagesAfter = expStagesAfter,
        },
        clearLogSumCount = clearLogSumCount,
        clearLogMssCount = clearLogMssCount,
        testMode = {
          on = tmOn,
          driverOpen = tmDriverOpen,
          queueCountOn = tmQueueCountOn,
          off = tmOff,
          txDeltaDuring = txDuringTm - txBeforeTm,
          txDeltaAfterDisable = txAfterTm - txBeforeTm,
          tmEventCount = tmEventCount,
          queueCountAfter = #D.queue,
          lastCompAfterOff = D.lastCompleted,
          lastCompSumAfterOff = D.lastCompletedSum,
          lastCompMssAfterOff = D.lastCompletedMss,
        },
        closeState = closeState,
        driverStats = OS.GetDriverStats(),
      })
    `,
  },

  P2: {
    title: "Adapters (Native 19-field/Q/THROTTLED/ResetWalk, Wuber/Wyft VIP/16min/Conflict, SumUnion, PublicChat, Stubs)",
    lua: `
      local OS = _G.OpenSummon
      local AH = OS.AdapterHost
      local P = _G.__PARITY

      -- Provide C_AddOns mock for IsConflictLoaded checks (cleanly toggled below)
      local loadedAddons = {}
      C_AddOns = {
        IsAddOnLoaded = function(name)
          return loadedAddons[tostring(name or "")] == true
        end,
      }
      IsAddOnLoaded = C_AddOns.IsAddOnLoaded

      -- Ensure WyftRideH exists in MockState channels for Wyft testing
      MockState.channels["WyftRideH"] = 9
      MockState.channelById[9] = "WyftRideH"

      OS.FireWowEvent("ADDON_LOADED", "OpenSummon")
      OS.FireWowEvent("PLAYER_LOGIN")
      P.apiSurface = P.captureApiSurface()

      local native = AH.Get("native")
      local wuber = AH.Get("wuber")
      local wyft = AH.Get("wyft")
      local sumunion = AH.Get("sumunion")
      local chat = AH.Get("chat")

      -- 1. Native: 19-field (21-token) D beacon TX + RX, Q jitter reply, THROTTLED backoff, ResetWalk
      OS.db.driver.warlockEnabled = true
      OS.db.driver.mageScrollEnabled = true
      OS.db.driver.mageScrollPrice = 8000
      OS.Driver.Open("Orgrimmar", 20000, 3, "NativeBeacon")
      OS.ChannelOutbox.Drain()

      local nativeBeaconOk = native:BroadcastShift({
        dest = "Orgrimmar",
        mapID = 1454,
        x = 0.452,
        y = 0.638,
        price = 20000,
        state = "open",
        seats = 3,
        queue = 0,
        faction = "H",
        note = "19field",
        quickRide = true,
        mageScroll = true,
        magePrice = 8000,
        warlockOpen = true,
      })
      MockState.time = MockState.time + 2.0
      OS.RunTickers()

      -- Inbound 19-field (21-token) OPENSUM D beacon
      local rxBeaconD = table.concat({
        "D", "1", "Kargath", "1418", "520", "430", "15000", "open", "3", "0",
        "H", "0.5.2", "fast", "", "EU-PvE", "1", "WL:60", "P123", "1", "M:6000", "",
      }, "~")
      OS.FireWowEvent("CHAT_MSG_ADDON", "OPENSUM", rxBeaconD, "CHANNEL", "NatDriver-EU-PvE", nil, nil, 7, "OpenSummonH")

      -- Inbound Q triggers deterministic jittered D reply (0.5..2.5s), plus T~1~ probe
      MockState.time = MockState.time + 16.0
      OS.FireWowEvent("CHAT_MSG_ADDON", "OPENSUM", "Q~1~H~0.5.2", "CHANNEL", "NatRider-EU-PvE", nil, nil, 7, "OpenSummonH")
      OS.FireWowEvent("CHAT_MSG_ADDON", "OPENSUM", "T~1~probe1", "CHANNEL", "NatPeer-EU-PvE", nil, nil, 7, "OpenSummonH")
      MockState.time = MockState.time + 3.0
      OS.RunTickers()

      -- THROTTLED notice -> refusal + 10s backoff retry + NeedsManualJoin/ClearRefusal check
      OS.FireWowEvent("CHAT_MSG_CHANNEL_NOTICE", "THROTTLED", nil, nil, "7. OpenSummonH", nil, nil, nil, 7, "OpenSummonH")
      local natFactsThrottled = native.ReachFacts()
      local natNeedsManualMid = native.NeedsManualJoin()
      MockState.time = MockState.time + 10.5
      OS.RunTickers()
      local natFactsPostRetry = native.ReachFacts()

      native.ClearRefusal()
      native.ResetWalk(false)
      local natFactsAfterResetFalse = native.ReachFacts()
      native.ResetWalk(true)
      local natFactsAfterResetTrue = native.ReachFacts()

      -- 2. WuberBridge & WyftBridge: beacon, VIP strip, 16/min WD cap, IsConflictLoaded
      AH.SetEnabled("wuber", true)
      AH.SetEnabled("wyft", true)

      local fWub = {}
      for i = 1, 35 do fWub[i] = "" end
      fWub[1] = "Everlook"
      fWub[5] = "25000"
      fWub[7] = "open"
      fWub[9] = "2"
      fWub[10] = "H"
      fWub[11] = "2.9.31"
      fWub[13] = "0"
      fWub[17] = "WubDriver"
      fWub[25] = "1"
      fWub[34] = "SIGPROOF_FAKE"
      OS.FireWowEvent("CHAT_MSG_ADDON", "WUBER", "D~1~" .. table.concat(fWub, "~"), "CHANNEL", "WubDriver", nil, nil, 8, "WuberRideH")

      local fWyf = {}
      for i = 1, 35 do fWyf[i] = "" end
      fWyf[1] = "Booty Bay"
      fWyf[5] = "12000"
      fWyf[7] = "open"
      fWyf[9] = "3"
      fWyf[10] = "H"
      fWyf[11] = "2.9.31"
      fWyf[13] = "0"
      fWyf[17] = "WyfDriver"
      OS.FireWowEvent("CHAT_MSG_ADDON", "WUBER", "D~1~" .. table.concat(fWyf, "~"), "CHANNEL", "WyfDriver", nil, nil, 9, "WyftRideH")

      -- 16/min WD cap via K~1~ gossip names (18 names -> 16 in minute 1, remaining 2 after 61s)
      local wdStartCount = #MockState.sentAddon
      local wdT0 = MockState.time
      OS.FireWowEvent("CHAT_MSG_ADDON", "WUBER", "K~1~Gsp01~Gsp02~Gsp03~Gsp04~Gsp05~Gsp06~Gsp07~Gsp08", "WHISPER", "KP1")
      OS.FireWowEvent("CHAT_MSG_ADDON", "WUBER", "K~1~Gsp09~Gsp10~Gsp11~Gsp12~Gsp13~Gsp14~Gsp15~Gsp16", "WHISPER", "KP2")
      OS.FireWowEvent("CHAT_MSG_ADDON", "WUBER", "K~1~Gsp17~Gsp18", "WHISPER", "KP3")
      for _ = 1, 20 do
        MockState.time = MockState.time + 1.05
        OS.RunTickers()
      end
      local function countWuberWhisperQ(fromIdx)
        local n = 0
        for i = fromIdx + 1, #MockState.sentAddon do
          local m = MockState.sentAddon[i]
          if m.prefix == "WUBER" and m.chatType == "WHISPER" and type(m.msg) == "string" and m.msg:sub(1, 4) == "Q~1~" then
            n = n + 1
          end
        end
        return n
      end
      local wdCountAtCap = countWuberWhisperQ(wdStartCount)
      MockState.time = wdT0 + 61.0
      OS.RunTickers()
      for _ = 1, 4 do
        MockState.time = MockState.time + 1.05
        OS.RunTickers()
      end
      local wdCountAfterWindow = countWuberWhisperQ(wdStartCount)

      -- IsConflictLoaded matrix (absent, _G.Wuber, _G.Wyft, C_AddOns.IsAddOnLoaded Wuber/Wyft)
      local conflictMatrix = {
        baseWuber = wuber.IsConflictLoaded(),
        baseWyft = wyft.IsConflictLoaded(),
      }
      _G.Wuber = {}
      conflictMatrix.gWuber = { wuber.IsConflictLoaded(), wyft.IsConflictLoaded() }
      _G.Wuber = nil
      _G.Wyft = {}
      conflictMatrix.gWyft = { wuber.IsConflictLoaded(), wyft.IsConflictLoaded() }
      _G.Wyft = nil
      loadedAddons["Wuber"] = true
      conflictMatrix.addonWuber = { wuber.IsConflictLoaded(), wyft.IsConflictLoaded() }
      loadedAddons["Wuber"] = nil
      loadedAddons["Wyft"] = true
      conflictMatrix.addonWyft = { wuber.IsConflictLoaded(), wyft.IsConflictLoaded() }
      loadedAddons["Wyft"] = nil

      -- Direct wb._wd / wy._wd secret-safety & cross-isolation + VIP Q/VG strip
      local secWd = "__PARITY_WD_SECRET__"
      MockState.secretSet[secWd] = true
      local wdDirect = {
        wbSecretKey = wuber._wd(secWd, 1),
        wbSecretMode = wuber._wd("wubdriver", secWd),
        wySecretKey = wyft._wd(secWd, 1),
        wbSeenPeer = wuber._wd("wubdriver", 1) ~= false,
        wyCrossIsolated = wyft._wd("wubdriver", 1) == false,
      }
      MockState.secretSet[secWd] = nil
      OS.FireWowEvent("CHAT_MSG_ADDON", "WUBER", "Q~1~1~VIPTAG~~~~~2.9.31", "CHANNEL", "VipQPeer", nil, nil, 8, "WuberRideH")
      OS.FireWowEvent("CHAT_MSG_ADDON", "WUBER", "VG~1~ignored_vip_gossip", "CHANNEL", "VipGPeer", nil, nil, 8, "WuberRideH")

      -- 3. SummonersUnion: 1~S~ beacon, Ping=0 TX, SendRequest pacer, inbound 1~S~req & 1~S~off
      AH.SetEnabled("sumunion", true)
      local suTxBeforePing = #MockState.sentAddon
      local suPingOk, suPingMsg = sumunion:Ping()
      local suPingTxDelta = #MockState.sentAddon - suTxBeforePing

      OS.FireWowEvent("CHAT_MSG_ADDON", "SUMUNION", "1~S~on~15000~60~Gadgetzan~fast port", "CHANNEL", "UnionLock-EU-PvE", nil, nil, 6, "SummonersUnion")
      local suSeenAfterOn = AH.GetSightingCount("sumunion")
      local suReqOk, suReqRes = sumunion:SendRequest("UnionLock-EU-PvE", {
        id = "SU0001",
        dest = "Gadgetzan",
        price = 15000,
        fromZone = "Orgrimmar",
      })
      MockState.time = MockState.time + 2.0
      OS.RunTickers()
      local suReqDedupOk, suReqDedupErr = sumunion:SendRequest("UnionLock-EU-PvE", {
        id = "SU0001",
        dest = "Gadgetzan",
        price = 15000,
        fromZone = "Orgrimmar",
      })
      OS.FireWowEvent("CHAT_MSG_ADDON", "SUMUNION", "1~S~req~Durotar", "WHISPER", "UnionRider-EU-PvE")
      OS.FireWowEvent("CHAT_MSG_ADDON", "SUMUNION", "1~S~off", "CHANNEL", "UnionLock-EU-PvE", nil, nil, 6, "SummonersUnion")
      local suSeenAfterOff = AH.GetSightingCount("sumunion")

      -- 4. PublicChat: ParseLine + live CHAT_MSG_CHANNEL/SAY/YELL + CHAT_MSG_WHISPER ignore + OpenWhisper/SendWhisperSafe + whisperKeyword="" fallback
      local chatParseDriver = chat.ParseLine("WTS summon to Kargath 2g 50s clickers ready!", "ChatLock")
      local chatParseDemand = chat.ParseLine("WTB summon to Orgrimmar please", "ChatRider")
      local chatParseIgnore = chat.ParseLine("LFM UBRS tank healer dps", "DungeonGuy")

      local postSvc1Ok, postSvc1Ch = chat.PostServicesAd()
      local postSvc2Ok, postSvc2Err = chat.PostServicesAd()
      MockState.epoch = MockState.epoch + 65
      local postGen1Ok, postGen1Ch = chat.PostGeneralAd()

      OS.db.driver.whisperBack = true
      OS.db.driver.whisperKeyword = ""
      local wb1Ok, wb1Msg = chat.TryWhisperBack("ChatRider-EU-PvE", "orgrimmar")
      local wb2Ok, wb2Err = chat.TryWhisperBack("ChatRider-EU-PvE", "orgrimmar")
      OS.db.driver.whisperKeyword = "summon"

      -- Live chat event ingestion (CHANNEL driver + demand, SAY, YELL; WHISPER must be ignored)
      MockState.epoch = MockState.epoch + 10
      OS.FireWowEvent("CHAT_MSG_CHANNEL", "WTS summon to Booty Bay 2g clickers ready", "LiveChatLock-EU-PvE", "", "4. Services", "", "", 0, 4, "Services")
      OS.FireWowEvent("CHAT_MSG_CHANNEL", "WTB summon to Orgrimmar please", "LiveDemandRider-EU-PvE", "", "4. Services", "", "", 0, 4, "Services")
      OS.FireWowEvent("CHAT_MSG_SAY", "WTS summon to Kargath 1g 50s", "SayLock-EU-PvE")
      OS.FireWowEvent("CHAT_MSG_YELL", "WTS summon to Gadgetzan 2g", "YellLock-EU-PvE")
      local rxBeforeWhisper = chat:Stats().rx
      OS.FireWowEvent("CHAT_MSG_WHISPER", "WTS summon to Everlook 2g", "WhisAdLock-EU-PvE")
      local rxAfterWhisper = chat:Stats().rx
      local openWhisOk, openWhisCmd = chat.OpenWhisper("LiveChatLock-EU-PvE", "Booty Bay")
      local sendWhisOk, sendWhisErr = chat.SendWhisperSafe("LiveChatLock-EU-PvE", "On my way to Booty Bay!")

      -- 4b. OS._wuberScan 12-slot scanner lifecycle + nested keys snapshot
      local function snapWuberScan()
        local sc = OS._wuberScan
        if type(sc) ~= "table" then return nil end
        local topKeys = {}
        for k in pairs(sc) do topKeys[#topKeys + 1] = tostring(k) end
        table.sort(topKeys)
        local slots = {}
        if type(sc.s) == "table" then
          for i = 1, #sc.s do
            local e = sc.s[i]
            slots[i] = e and {
              n = e.n,
              mn = e.mn,
              on = e.on,
              pn = e.pn,
              sm = e.sm,
              p = e.p == true,
              j = e.j == true,
              d = e.d == true,
              c = e.c == true,
              r = e.r,
            } or nil
          end
        end
        return {
          topKeys = topKeys,
          a = sc.a == true,
          f = sc.f,
          r = sc.r,
          c = sc.c,
          x = sc.x,
          slots = slots,
        }
      end

      local wScanStartOk, wScanStartErr = OS.StartWuberScan()
      MockState.time = MockState.time + 4.0
      OS.RunTickers()
      OS.FireWowEvent("CHAT_MSG_CHANNEL_NOTICE", "WRONG_PASSWORD", "", "", "WuberRideH", "", "", 0, 0, "WuberRideH")
      local liftChanId = MockState.channels["WuberLiftH"]
      if liftChanId then
        local fScan = {}
        for i = 1, 35 do fScan[i] = "" end
        fScan[1], fScan[2], fScan[3], fScan[4], fScan[5], fScan[6], fScan[7], fScan[8], fScan[9], fScan[10], fScan[11], fScan[13], fScan[16], fScan[29], fScan[32] =
          "Orgrimmar", "1454", "452", "638", "20000", "summon", "open", "1", "3", "H", "2.9.31", "0", "1", "A", "A4454"
        OS.FireWowEvent("CHAT_MSG_ADDON", "WUBER", "D~1~" .. table.concat(fScan, "~"), "CHANNEL", "ScanMatchLock", "", "", liftChanId, liftChanId .. ". WuberLiftH")
        fScan[29], fScan[32] = "B", "B6940"
        OS.FireWowEvent("CHAT_MSG_ADDON", "WUBER", "D~1~" .. table.concat(fScan, "~"), "CHANNEL", "ScanOtherLock", "", "", liftChanId, liftChanId .. ". WuberLiftH")
        OS.FireWowEvent("CHAT_MSG_ADDON", "WUBER", "Q~1~1~~~~~~2.9.31", "CHANNEL", "ScanPeer", "", "", liftChanId, liftChanId .. ". WuberLiftH")
      end
      local wScanActiveSnap = snapWuberScan()
      local wScanStopOk = OS.StopWuberScan("parity_done")
      local wScanAfterStopSnap = snapWuberScan()

      -- 5. ExternalStubs metadata
      local stubs = {}
      local stubIds = { "demondash", "oddjobs" }
      for i = 1, #stubIds do
        local st = AH.Get(stubIds[i])
        stubs[stubIds[i]] = st and {
          id = st.id,
          label = st.label,
          enabledDefault = st.enabledDefault,
          readOnly = st.readOnly,
          isStub = st.isStub,
          stubNote = st.stubNote,
        } or nil
      end

      OS.Driver.Close()

      P.finalize({
        native = {
          beaconOk = nativeBeaconOk,
          factsThrottled = natFactsThrottled,
          needsManualMid = natNeedsManualMid,
          factsPostRetry = natFactsPostRetry,
          factsResetFalse = natFactsAfterResetFalse,
          factsResetTrue = natFactsAfterResetTrue,
          kargathDrivers = AH.GetDrivers("Kargath", false),
        },
        wuberWyft = {
          ignoredVigFlags = OS.db.stats.ignoredVigFlags,
          ignoredVigProofs = OS.db.stats.ignoredVigProofs,
          everlookDrivers = AH.GetDrivers("Everlook", false),
          bootyBayDrivers = AH.GetDrivers("Booty Bay", false),
          wdCountAtCap = wdCountAtCap,
          wdCountAfterWindow = wdCountAfterWindow,
          conflictMatrix = conflictMatrix,
          wdDirect = wdDirect,
          wuberScan = {
            start = { wScanStartOk, wScanStartErr },
            active = wScanActiveSnap,
            stopOk = wScanStopOk,
            afterStop = wScanAfterStopSnap,
          },
        },
        sumunion = {
          ping = { suPingOk, suPingMsg, suPingTxDelta },
          seenAfterOn = suSeenAfterOn,
          req = { suReqOk, suReqRes },
          reqDedup = { suReqDedupOk, suReqDedupErr },
          seenAfterOff = suSeenAfterOff,
          stats = sumunion:Stats(),
        },
        publicChat = {
          parseDriver = chatParseDriver,
          parseDemand = chatParseDemand,
          parseIgnore = chatParseIgnore,
          postSvc1 = { postSvc1Ok, postSvc1Ch },
          postSvc2 = { postSvc2Ok, postSvc2Err },
          postGen1 = { postGen1Ok, postGen1Ch },
          wb1 = { wb1Ok, wb1Msg },
          wb2 = { wb2Ok, wb2Err },
          whisperIgnored = (rxAfterWhisper == rxBeforeWhisper),
          openWhisper = { openWhisOk, openWhisCmd },
          sendWhisperSafe = { sendWhisOk, sendWhisErr },
          stats = chat:Stats(),
        },
        externalStubs = stubs,
      })
    `,
  },

  P3: {
    title: "Rider + AdapterHost (GetDrivers/mage/CountOpen/HasOpen, BookDriver, BookMageScroll, QuickRide, Trade, ThankAndLeave, Bounties, Cancel)",
    lua: `
      local OS = _G.OpenSummon
      local AH = OS.AdapterHost
      local R = OS.Rider
      local P = _G.__PARITY

      MockState.playerName = "ParityRider"
      MockState.playerClass = "MAGE"
      MockState.resting = true
      MockState.liminalScrolls = 3
      MockState.shards = 0

      OS.FireWowEvent("ADDON_LOADED", "OpenSummon")
      OS.FireWowEvent("PLAYER_LOGIN")
      P.apiSurface = P.captureApiSurface()

      -- 1. Seed diverse drivers across adapters (normal, quickRide, mageScroll-only, dual, busy)
      AH.ClearSightings()
      AH.ReportDriver("native", {
        name = "LockQrA", dest = "Orgrimmar", mapID = 1454, x = 0.45, y = 0.63,
        price = 15000, state = "open", seats = 3, queue = 0, faction = "H",
        quickRide = true, driverClass = "WARLOCK", driverLevel = 60,
      })
      AH.ReportDriver("native", {
        name = "LockQrB", dest = "Orgrimmar", mapID = 1454, x = 0.46, y = 0.64,
        price = 15000, state = "open", seats = 2, queue = 0, faction = "H",
        quickRide = true, driverClass = "WARLOCK", driverLevel = 60,
      })
      AH.ReportDriver("native", {
        name = "DualHost", dest = "Orgrimmar", mapID = 1454, x = 0.44, y = 0.62,
        price = 20000, state = "open", seats = 3, queue = 0, faction = "H",
        warlockOpen = true, mageScroll = true, magePrice = 8000, resting = true,
      })
      AH.ReportDriver("native", {
        name = "MageOnlyHost", dest = "Orgrimmar", mapID = 1454, x = 0.43, y = 0.61,
        price = 0, state = "open", seats = 3, queue = 0, faction = "H",
        warlockOpen = false, mageScroll = true, magePrice = 5000, resting = true,
      })
      AH.ReportDriver("wuber", {
        name = "WubKargath", dest = "Kargath", mapID = 1418, x = 0.50, y = 0.42,
        price = 18000, state = "open", seats = 2, queue = 0, faction = "H",
      })
      AH.ReportDriver("native", {
        name = "PausedGad", dest = "Gadgetzan", mapID = 1446, x = 0.51, y = 0.28,
        price = 10000, state = "paused", seats = 2, queue = 0, faction = "H",
      })

      local function summaryDrivers(list)
        local out = {}
        for i = 1, #list do
          local d = list[i]
          out[i] = {
            name = d.name, dest = d.dest, price = d.price, magePrice = d.magePrice,
            state = d.state, quickRide = d.quickRide == true, mageScroll = d.mageScroll == true,
            warlockOpen = d.warlockOpen, adapterId = d.adapterId,
          }
        end
        return out
      end

      local ahQueries = {
        orgNormal = summaryDrivers(AH.GetDrivers("Orgrimmar", false)),
        allOpen = summaryDrivers(AH.GetDrivers("", false)),
        allIncludePaused = summaryDrivers(AH.GetDrivers("", true)),
        orgMage = summaryDrivers(AH.GetDrivers("Orgrimmar", false, "mage")),
        allMage = summaryDrivers(AH.GetDrivers("", false, "mage")),
        countOpen = AH.CountOpenDrivers(),
        hasOpenOrg = AH.HasOpenDriverFor("Orgrimmar"),
        hasOpenGad = AH.HasOpenDriverFor("Gadgetzan"),
        hasOpenEverlook = AH.HasOpenDriverFor("Everlook"),
        driversVersion = AH.GetDriversVersion(),
      }
      -- Fresh driversVersion query so unfiltered GetDrivers("", false) exercises cold al path
      AH.ReportDriver("native", { name = "TmpBumpLock", dest = "Orgrimmar", price = 15000, state = "open", seats = 1, faction = "H" })
      AH.RemoveDriver("native", "TmpBumpLock")
      ahQueries.allOpenFresh = summaryDrivers(AH.GetDrivers("", false))
      ahQueries.connectionHealth = AH.ConnectionHealth()

      -- SaveDriverCache -> ClearSightings -> RestoreDriverCache
      local savedCacheCount = AH.SaveDriverCache()
      AH.ClearSightings()
      local countAfterClear = AH.CountOpenDrivers()
      local restoredCacheCount = AH.RestoreDriverCache()
      local countAfterRestore = AH.CountOpenDrivers()
      local pingCount, pingWait = AH.PingAll(true)

      -- 2. Bounties: RequestRideBounty -> GetRideBounty -> CancelRideBounty -> cooldown reject -> advance epoch -> b2 auto-cancel on open driver
      local b1Ok, b1Err = R.RequestRideBounty("Everlook", 25000)
      local b1Snap = R.GetRideBounty()
      local b1CancelOk, b1CancelErr = R.CancelRideBounty("cancel")
      local b1AfterCancel = R.GetRideBounty()

      local b2CdOk, b2CdErr = R.RequestRideBounty("Gadgetzan", 12000)
      MockState.epoch = MockState.epoch + 65
      local b2Ok, b2Err = R.RequestRideBounty("Gadgetzan", 12000)
      local b2Snap = R.GetRideBounty()
      AH.ReportDriver("native", {
        name = "FreshGadLock", dest = "Gadgetzan", price = 12000, state = "open", seats = 3, faction = "H",
      })
      local b2AfterAutoCancel = R.GetRideBounty()
      local b2SnapPresent = (b2Snap ~= nil)
      local b2AutoCancelled = (b2AfterAutoCancel == nil)
      assert(b2SnapPresent == true, "P3 b2Snap must be present before open driver auto-cancel")
      assert(b2AutoCancelled == true, "P3 b2AfterAutoCancel must be nil after open driver report")

      -- 3. Normal BookDriver -> accept -> PARTY_INVITE_REQUEST auto-accept -> join -> summon -> arrive -> OpenTradeWithDriver -> paid -> ThankAndLeave
      local orgList = AH.GetDrivers("Orgrimmar", false)
      local normalTarget = nil
      for i = 1, #orgList do
        if orgList[i].name == "DualHost" then normalTarget = orgList[i]; break end
      end
      local bookNormOk, bookNormErr = R.BookDriver(normalTarget)
      local normId = R.active and R.active.id or nil
      AH.OnRideEvent("native", { kind = "A", id = normId, from = "DualHost", price = 20000, eta = 20 })
      AH.OnRideEvent("native", { kind = "S", id = normId, from = "DualHost", stage = "invited", payee = "DualHost" })
      OS.FireWowEvent("PARTY_INVITE_REQUEST", "DualHost")
      MockState.inGroup = true
      MockState.groupMembers = {
        { unit = "party1", name = "DualHost", connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      AH.OnRideEvent("native", { kind = "S", id = normId, from = "DualHost", stage = "portal" })
      OS.FireWowEvent("CONFIRM_SUMMON")
      local acceptSumOk, acceptSumErr = R.AcceptPendingSummon()
      MockState.zone = "Orgrimmar"
      OS.FireWowEvent("ZONE_CHANGED_NEW_AREA")

      local openTradeOk, openTradeErr = R.OpenTradeWithDriver()
      local autoTradeBlockedAfterOpen = OS.IsAutoTradeBlocked()
      MockState.npcName = "DualHost"
      MockState.playerTradeMoney = 20000
      MockState.targetTradeMoney = 0
      OS.FireWowEvent("TRADE_SHOW")
      OS.FireWowEvent("TRADE_MONEY_CHANGED")
      OS.FireWowEvent("TRADE_CLOSED")
      OS.FireWowEvent("UI_INFO_MESSAGE", 1, ERR_TRADE_COMPLETE)

      OS.db.rider.autoThank = true
      local thankLeaveOk, thankLeaveErr = R.ThankAndLeave()
      local activeAfterThankLeave = R.active
      MockState.inGroup = false
      MockState.groupMembers = {}

      -- 4. BookMageScroll -> accept -> join -> BuildMageScrollMacro -> Cancel
      local mageList = AH.GetDrivers("Orgrimmar", false, "mage")
      local mageTarget = mageList[1]
      local bookMageOk, bookMageErr = R.BookMageScroll(mageTarget)
      local mageId = R.active and R.active.id or nil
      AH.OnRideEvent("native", { kind = "A", id = mageId, from = mageTarget.name, price = 5000, eta = 10 })
      MockState.inGroup = true
      MockState.groupMembers = {
        { unit = "party1", name = mageTarget.name, connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      local mageMacro = R.BuildMageScrollMacro()
      local magePlan = R.NextButtonPlan()
      local cancelMageOk, cancelMageErr = R.Cancel()
      MockState.inGroup = false
      MockState.groupMembers = {}

      -- 5. QuickRideLocation (deterministic Fisher-Yates under seeded RNG) + ToggleFav + Cancel
      local qrOk, qrErr = R.QuickRideLocation("orgrimmar", 20000)
      local qrActiveSnap = R.active and {
        id = R.active.id,
        driver = R.active.driver,
        dest = R.active.dest,
        price = R.active.price,
        isQuickRide = R.active.isQuickRide == true,
      } or nil
      local cancelQrOk, cancelQrErr = R.Cancel()
      local favOn = R.ToggleFav("lockqra")

      P.finalize({
        ahQueries = ahQueries,
        cacheAndPing = {
          savedCacheCount = savedCacheCount,
          countAfterClear = countAfterClear,
          restoredCacheCount = restoredCacheCount,
          countAfterRestore = countAfterRestore,
          pingAll = { pingCount, pingWait },
        },
        bounties = {
          b1 = { b1Ok, b1Err },
          b1Snap = b1Snap,
          b1Cancel = { b1CancelOk, b1CancelErr },
          b1AfterCancel = b1AfterCancel,
          b2Cooldown = { b2CdOk, b2CdErr },
          b2 = { b2Ok, b2Err },
          b2Snap = b2Snap,
          b2SnapPresent = b2SnapPresent,
          b2AfterAutoCancel = b2AfterAutoCancel,
          b2AutoCancelled = b2AutoCancelled,
        },
        normalRide = {
          bookNorm = { bookNormOk, bookNormErr },
          normId = normId,
          acceptSum = { acceptSumOk, acceptSumErr },
          openTrade = { openTradeOk, openTradeErr },
          initiatedTrade = MockState.initiatedTrade,
          autoTradeBlockedAfterOpen = autoTradeBlockedAfterOpen,
          thankLeave = { thankLeaveOk, thankLeaveErr },
          activeAfterThankLeave = activeAfterThankLeave,
          leftParty = MockState.leftParty,
        },
        mageRide = {
          bookMage = { bookMageOk, bookMageErr },
          mageId = mageId,
          mageMacro = mageMacro,
          magePlan = magePlan,
          cancelMage = { cancelMageOk, cancelMageErr },
        },
        quickRide = {
          qr = { qrOk, qrErr },
          qrActiveSnap = qrActiveSnap,
          cancelQr = { cancelQrOk, cancelQrErr },
          favOn = favOn,
        },
      })
    `,
  },

  P4: {
    title: "UI + Modals + Macros (MainWindow, MessagesModal, CompetitionModal, WorldMapPins, QuickBookMenu, MinimapButton, StepBar, Theme, Secure Macros)",
    lua: `
      local OS = _G.OpenSummon
      local UI = OS.MainWindow
      local AH = OS.AdapterHost
      local D = OS.Driver
      local R = OS.Rider
      local T = OS.UITheme
      local SB = OS.StepBar
      local MM = OS.MinimapButton
      local WMP = OS.WorldMapPins
      local QBM = OS.QuickBookMenu
      local P = _G.__PARITY

      -- Minimal WorldMapFrame container matching run_lua_tests.mjs WorldMapPins setup
      local fakeMapChild = CreateFrame("Frame", nil, UIParent)
      fakeMapChild:SetSize(1000, 500)
      fakeMapChild:SetScale(0.5)
      WorldMapFrame = CreateFrame("Frame", "WorldMapFrame", UIParent)
      WorldMapFrame.ScrollContainer = { Child = fakeMapChild }
      WorldMapFrame.GetMapID = function() return 1454 end
      WorldMapFrame:Show()

      OS.FireWowEvent("ADDON_LOADED", "OpenSummon")
      OS.FireWowEvent("PLAYER_LOGIN")
      P.apiSurface = P.captureApiSurface()

      -- 1. Theme checks
      local probeFrame = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
      probeFrame:SetSize(220, 120)
      T.ApplyWindowChrome(probeFrame, { compact = true })
      T.SetWindowChromeAccent(probeFrame, "gold")
      local probeBtn = CreateFrame("Button", nil, probeFrame)
      probeBtn:SetSize(160, 36)
      probeBtn.text = probeBtn:CreateFontString(nil, "OVERLAY", "GameFontNormal")
      T.ApplySummonButton(probeBtn)
      T.SetSummonButtonAccent(probeBtn, "blue")
      T.SetSummonButtonDim(probeBtn, true)
      T.SetSummonButtonDim(probeBtn, false)
      local themeRes = {
        isClassic = T.IsClassic(),
        assets = T.ASSETS,
        chromeAccent = probeFrame._osChrome and probeFrame._osChrome._accent or nil,
        btnAccent = probeBtn._osAccent,
        btnDimmed = probeBtn._osDimmed == true,
        btnHasLMRH = probeBtn._osWowBtn ~= nil
          and probeBtn._osWowBtn.L ~= nil
          and probeBtn._osWowBtn.M ~= nil
          and probeBtn._osWowBtn.R ~= nil
          and probeBtn._osWowBtn.H ~= nil,
        btnGlowReady = probeBtn._osGlowReady == true,
        hoverRimIsNil = (probeBtn._osHoverRim == nil),
      }
      assert(themeRes.btnHasLMRH == true, "P4 probeBtn must have _osWowBtn.{L,M,R,H}")
      assert(themeRes.btnGlowReady == true, "P4 probeBtn must set _osGlowReady == true")
      assert(themeRes.hoverRimIsNil == true, "P4 probeBtn must keep _osHoverRim == nil")

      -- 2. StepBar checks
      local sbWidget = SB.Create(UIParent, 280, 5, false)
      sbWidget:SetState(3, SB.MAGE_DRIVER_LABELS, "purple", "Waiting scroll")
      local rStep1, rCap1 = SB.RiderStep({ stage = "ingroup", price = 15000, isMageScroll = false })
      local rStep2, rCap2 = SB.RiderStep({ stage = "ingroup", price = 5000, isMageScroll = true })
      local dStep1, dCap1 = SB.DriverStep({ stage = "joined", price = 20000, isMageScroll = false })
      local dStep2, dCap2 = SB.DriverStep({ stage = "paid", price = 20000, isMageScroll = false })
      local stepBarRes = {
        progress = { SB.ComputeProgress(1, 5), SB.ComputeProgress(3, 5), SB.ComputeProgress(5, 5) },
        riderSteps = { { rStep1, rCap1 }, { rStep2, rCap2 } },
        driverSteps = { { dStep1, dCap1 }, { dStep2, dCap2 } },
        widgetState = {
          currentStep = sbWidget.currentStep,
          progress = sbWidget.progress,
          captionText = sbWidget.captionText,
          node3State = sbWidget.nodes[3] and sbWidget.nodes[3].state or nil,
        },
      }

      -- 3. Seed drivers & test MinimapButton
      AH.ClearSightings()
      AH.ReportDriver("native", {
        name = "QrMapLock", dest = "Orgrimmar", mapID = 1454, x = 0.50, y = 0.40,
        price = 15000, state = "open", seats = 3, queue = 0, faction = "H",
        quickRide = true, driverClass = "WARLOCK", driverLevel = 60,
      })
      AH.ReportDriver("native", {
        name = "MageOrgHost", dest = "Orgrimmar", mapID = 1454, x = 0.46, y = 0.44,
        price = 20000, state = "open", seats = 2, queue = 0, faction = "H",
        warlockOpen = true, mageScroll = true, magePrice = 5000, resting = true,
      })
      AH.ReportDriver("native", {
        name = "EmiStonard", dest = "Stonard", mapID = 1435, x = 0.45, y = 0.55,
        price = 18000, state = "open", seats = 3, queue = 0, faction = "H",
      })
      AH.ReportDriver("wuber", {
        name = "WubKargath", dest = "Kargath", mapID = 1418, x = 0.52, y = 0.43,
        price = 12000, state = "open", seats = 3, queue = 0, faction = "H",
      })

      MM.Create()
      MM.Refresh()
      local mmBtn = MM.button
      local mmBadgeBefore = mmBtn and mmBtn.badgeText and mmBtn.badgeText:GetText() or nil
      if mmBtn and mmBtn._scripts and mmBtn._scripts["OnEnter"] then
        mmBtn._scripts["OnEnter"](mmBtn)
      end
      local mmTooltipLines = {}
      for i = 1, #GameTooltip._lines do mmTooltipLines[i] = GameTooltip._lines[i] end
      if mmBtn and mmBtn._scripts and mmBtn._scripts["OnLeave"] then
        mmBtn._scripts["OnLeave"](mmBtn)
      end
      local mmToggleOff = MM.Toggle()
      local mmToggleOn = MM.SetShown(true)
      local minimapRes = {
        created = (mmBtn ~= nil and mmBtn == _G.OpenSummonMinimapButton),
        strata = mmBtn and mmBtn:GetFrameStrata() or nil,
        clamped = mmBtn and mmBtn._clamped == true or false,
        hasMmRing = mmBtn ~= nil and mmBtn._osMmRing ~= nil,
        mmRingTexture = mmBtn and mmBtn._osMmRing and mmBtn._osMmRing._texture or nil,
        hasMmHl = mmBtn ~= nil and mmBtn._osMmHl ~= nil,
        hasLogoTex = mmBtn ~= nil and mmBtn._osLogoTex ~= nil,
        badgeBefore = mmBadgeBefore,
        tooltipLines = mmTooltipLines,
        toggleOff = mmToggleOff,
        toggleOn = mmToggleOn,
      }

      -- 4. MainWindow create, tabs, RefreshRide (with SmarterFilter), RefreshDrive
      UI.Create()
      UI.ShowTab("ride")
      UI.SetRideMode("drivers")
      UI.RefreshRide()
      local rp = UI.panels.ride
      local rideCountAll = 0
      for i = 1, #rp.rows do if rp.rows[i]:IsShown() then rideCountAll = rideCountAll + 1 end end
      rp.filterBox:SetText("Swamp")
      rp.filterBox._scripts["OnTextChanged"](rp.filterBox)
      local rideFilteredFirst = rp.rows[1] and rp.rows[1]:IsShown() and rp.rows[1].text:GetText() or nil
      local rideFilteredSecondShown = rp.rows[2] and rp.rows[2]:IsShown() == true or false
      rp.clearFilterBtn._scripts["OnClick"](rp.clearFilterBtn)

      UI.ShowTab("drive")
      UI.RefreshDrive()
      UI.ShowTab("networks")
      UI.ShowTab("stats")
      UI.ShowTab("settings")

      -- 4b. Glow-button probe (_osGlowReady, _osHoverRim == nil, _osWowBtn.{L,M,R,H})
      local function snapGlowBtn(btn)
        if not btn then return { exists = false } end
        local w = btn._osWowBtn
        return {
          exists = true,
          glowReady = btn._osGlowReady == true,
          hoverRimIsNil = (btn._osHoverRim == nil),
          hasL = w ~= nil and w.L ~= nil,
          hasM = w ~= nil and w.M ~= nil,
          hasR = w ~= nil and w.R ~= nil,
          hasH = w ~= nil and w.H ~= nil,
          hasLMRH = w ~= nil and w.L ~= nil and w.M ~= nil and w.R ~= nil and w.H ~= nil,
        }
      end
      local glowButtons = {
        rideAction = snapGlowBtn(UI.panels and UI.panels.ride and UI.panels.ride.rideActionBtn),
        startService = snapGlowBtn(UI.panels and UI.panels.drive and UI.panels.drive.startServiceBtn),
        castBtn = snapGlowBtn(_G.OpenSummonCastButton),
      }
      local glowOrder = { "rideAction", "startService", "castBtn" }
      for i = 1, #glowOrder do
        local k = glowOrder[i]
        local g = glowButtons[k]
        assert(g and g.exists == true, "P4 glow button missing: " .. k)
        assert(g.glowReady == true, "P4 glow button _osGlowReady ~= true: " .. k)
        assert(g.hoverRimIsNil == true, "P4 glow button _osHoverRim ~= nil: " .. k)
        assert(g.hasLMRH == true, "P4 glow button _osWowBtn.{L,M,R,H} incomplete: " .. k)
      end

      -- 5. MessagesModal draft (firing OnTextChanged) / save / resetMsg / resetAll
      UI.ToggleMessagesModal()
      local mm = UI.messagesModal
      mm.SelectMessageType("ad")
      mm.editBox:SetText("Parity Ad {dest} {price} {kw}")
      if mm.editBox._scripts and mm.editBox._scripts["OnTextChanged"] then
        mm.editBox._scripts["OnTextChanged"](mm.editBox)
      end
      local dbAdPreSave = OS.db.driver.adText
      mm.SelectMessageType("tipThanks")
      mm.editBox:SetText("Huge {tip} tip ({paid}), {rider}!")
      if mm.editBox._scripts and mm.editBox._scripts["OnTextChanged"] then
        mm.editBox._scripts["OnTextChanged"](mm.editBox)
      end
      mm.tipPctBox:SetText("35")
      if mm.tipPctBox._scripts and mm.tipPctBox._scripts["OnTextChanged"] then
        mm.tipPctBox._scripts["OnTextChanged"](mm.tipPctBox)
      end
      local msgPreviewTip = mm.previewText and mm.previewText:GetText() or nil
      mm.saveBtn._scripts["OnClick"](mm.saveBtn)
      local dbAfterSave = {
        adText = OS.db.driver.adText,
        tipThanksText = OS.db.driver.tipThanksText,
        tipThresholdPct = OS.db.driver.tipThresholdPct,
      }
      mm.resetMsgBtn._scripts["OnClick"](mm.resetMsgBtn)
      local dbPreSaveAfterResetMsg = OS.db.driver.tipThanksText
      mm.saveBtn._scripts["OnClick"](mm.saveBtn)
      local dbAfterResetMsg = {
        tipThanksText = OS.db.driver.tipThanksText,
        tipThresholdPct = OS.db.driver.tipThresholdPct,
      }
      mm.resetBtn._scripts["OnClick"](mm.resetBtn)
      mm.saveBtn._scripts["OnClick"](mm.saveBtn)
      local dbAfterResetAll = {
        adText = OS.db.driver.adText,
        tipThanksText = OS.db.driver.tipThanksText,
        tipThresholdPct = OS.db.driver.tipThresholdPct,
      }
      mm.closeBtn._scripts["OnClick"](mm.closeBtn)

      -- 6. Split Driver HUD (Warlock + accepted MageSS) + thanks/tip + allinone + mounted/cross-realm + combat deferral + stepBar._osLastLabels
      OS.db.driver.hudLayout = "split"
      OS.db.driver.warlockEnabled = true
      OS.db.driver.mageScrollEnabled = true
      OS.db.driver.mageScrollPrice = 5000
      OS.db.driver.autoInvite = false
      OS.db.driver.autoKickAfterThanks = true
      D.Open("Orgrimmar", 20000, 3, "SplitP4")

      OS.Emit("RIDE_REQUEST", { id = "P4WL01", rider = "QueueRider1", rawRider = "QueueRider1", adapterId = "native", dest = "Orgrimmar", price = 20000 })
      OS.Emit("RIDE_REQUEST", { id = "P4MS01", rider = "MageRider2", rawRider = "MageRider2", adapterId = "native", dest = "Orgrimmar", price = 5000, isMageScroll = true })
      D.AcceptById("P4WL01", true)
      D.AcceptById("P4MS01", true)
      MockState.inGroup = true
      MockState.groupMembers = {
        { unit = "party1", name = "QueueRider1", connected = true },
        { unit = "party2", name = "MageRider2", connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      OS.Emit("RIDE_EVENT", { kind = "L", id = "P4MS01", from = "MageRider2" })
      if UI.frame and UI.frame:IsShown() then UI.frame:Hide() end
      UI.SyncCastButton()

      local builtMacro = UI.BuildSummonMacro({ rider = "QueueRider1", rawRider = "QueueRider1" })
      local miniStepBarLabels = UI.miniHud and UI.miniHud.stepBar and UI.miniHud.stepBar._osLastLabels or nil
      local mageStepBarLabels = UI.mageMiniHud and UI.mageMiniHud.stepBar and UI.mageMiniHud.stepBar._osLastLabels or nil
      P.checkpointMacros("driver_split_active_queue")

      -- Summon + arrive + pay QueueRider1 (+60s tip -> tipThanks macro) AND pay MageRider2 (MageSS thanks macro)
      D.OnSummonClicked("P4WL01")
      OS.FireWowEvent("UNIT_SPELLCAST_START", "player", "Ritual of Summoning", 698)
      OS.FireWowEvent("UNIT_SPELLCAST_CHANNEL_START", "player", "Ritual of Summoning", 698)
      OS.Emit("RIDE_EVENT", { kind = "Y", id = "P4WL01", from = "QueueRider1" })
      OS.Emit("RIDE_EVENT", { kind = "L", id = "P4WL01", from = "QueueRider1" })
      MockState.npcName = "QueueRider1"
      MockState.targetTradeMoney = 26000
      OS.FireWowEvent("TRADE_SHOW")
      OS.FireWowEvent("TRADE_MONEY_CHANGED")
      OS.FireWowEvent("TRADE_CLOSED")
      OS.FireWowEvent("UI_INFO_MESSAGE", 1, ERR_TRADE_COMPLETE)
      D.MarkPaid("P4MS01")
      UI.SyncCastButton()
      P.checkpointMacros("driver_split_thanks_tip_and_mss")

      -- Complete QueueRider1 with tip to verify QueueDrawer gold "Thank Tip" row
      D.MarkDone("P4WL01")
      D.MarkDone("P4MS01")
      UI.SyncCastButton()

      local qd = UI.miniHud and UI.miniHud.queueDrawer
      local qdRow1 = qd and qd.rows and qd.rows[1]
      local queueDrawerSnap = {
        shown = qd and qd:IsShown() == true or false,
        row1Text = qdRow1 and qdRow1.text and qdRow1.text:GetText() or nil,
        btn1Text = qdRow1 and qdRow1.btn1 and qdRow1.btn1.text and qdRow1.btn1.text:GetText() or nil,
        btn1Variant = qdRow1 and qdRow1.btn1 and qdRow1.btn1._osVariant or nil,
        btn2Text = qdRow1 and qdRow1.btn2 and qdRow1.btn2.text and qdRow1.btn2.text:GetText() or nil,
      }

      -- All-in-One layout: mounted + cross-realm /targetexact + castButtonDirty combat deferral
      D.SetHudLayout("allinone")
      OS.Emit("RIDE_REQUEST", { id = "P4XR01", rider = "XRealmRider-OtherRealm", rawRider = "XRealmRider-OtherRealm", adapterId = "native", dest = "Orgrimmar", price = 20000 })
      D.AcceptById("P4XR01", true)
      MockState.mounted = true
      MockState.groupMembers = {
        { unit = "party1", name = "XRealmRider", realm = "OtherRealm", connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      UI.SyncCastButton()
      P.checkpointMacros("driver_allinone_mounted_xrealm")

      -- Mutate during combat so PLAYER_REGEN_ENABLED must flush castButtonDirty -> thanks macro
      MockState.combat = true
      OS.FireWowEvent("PLAYER_REGEN_DISABLED")
      MockState.mounted = false
      D.MarkPaid("P4XR01")
      UI.SyncCastButton()
      local castDirtyInCombat = UI.castButtonDirty == true
      P.checkpointMacros("driver_allinone_combat_deferred")
      MockState.combat = false
      OS.FireWowEvent("PLAYER_REGEN_ENABLED")
      local castDirtyAfterCombat = UI.castButtonDirty == true
      P.checkpointMacros("driver_allinone_post_combat")
      D.MarkDone("P4XR01")
      D.SetHudLayout("split")

      -- 7. CompetitionModal open / filter / refresh
      UI.ToggleCompetitionModal()
      local cm = UI.compModal
      local compDestSnap = {
        shown = cm and cm:IsShown() == true or false,
        countLabel = cm and cm.countLabel and cm.countLabel:GetText() or nil,
        yourPrice = cm and cm.yourPriceText and cm.yourPriceText:GetText() or nil,
        marketText = cm and cm.marketText and cm.marketText:GetText() or nil,
        row1Name = cm and cm.rows and cm.rows[1] and cm.rows[1]:IsShown() and cm.rows[1].nameTxt and cm.rows[1].nameTxt:GetText() or nil,
        row1Price = cm and cm.rows and cm.rows[1] and cm.rows[1]:IsShown() and cm.rows[1].priceTxt and cm.rows[1].priceTxt:GetText() or nil,
      }
      if cm and cm.allFilterBtn and cm.allFilterBtn._scripts["OnClick"] then
        cm.allFilterBtn._scripts["OnClick"](cm.allFilterBtn)
      end
      UI.RefreshCompetitionModal()
      local compAllSnap = {
        countLabel = cm and cm.countLabel and cm.countLabel:GetText() or nil,
        shownRows = 0,
      }
      if cm and cm.rows then
        for i = 1, #cm.rows do
          if cm.rows[i]:IsShown() then compAllSnap.shownRows = compAllSnap.shownRows + 1 end
        end
      end
      if cm and cm.closeBtn and cm.closeBtn._scripts["OnClick"] then
        cm.closeBtn._scripts["OnClick"](cm.closeBtn)
      end

      D.Close()
      MockState.inGroup = false
      MockState.groupMembers = {}

      -- 8. SyncRiderHud + REAL combat mutation on OpenSummonRiderHudBtn (party1 -> party2 while in combat)
      MockState.playerClass = "MAGE"
      MockState.resting = true
      MockState.liminalScrolls = 3
      local mageDrivers = AH.GetDrivers("Orgrimmar", false, "mage")
      R.BookMageScroll(mageDrivers[1])
      AH.OnRideEvent("native", { kind = "A", id = R.active.id, from = mageDrivers[1].name, price = 5000, eta = 10 })
      MockState.inGroup = true
      MockState.groupMembers = {
        { unit = "party1", name = mageDrivers[1].name, connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      if UI.frame and UI.frame:IsShown() then UI.frame:Hide() end
      UI.SyncRiderHud()
      P.checkpointMacros("rider_magess_hud_ready")

      MockState.combat = true
      OS.FireWowEvent("PLAYER_REGEN_DISABLED")
      -- Mutate roster while in combat: shift MageSS host from party1 to party2
      MockState.groupMembers = {
        { unit = "party1", name = "OtherPartyMember", connected = true },
        { unit = "party2", name = mageDrivers[1].name, connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      UI.SyncRiderHud()
      local riderDirtyInCombat = UI.riderBtnDirty == true
      P.checkpointMacros("rider_magess_hud_combat")
      MockState.combat = false
      OS.FireWowEvent("PLAYER_REGEN_ENABLED")
      local riderDirtyAfterCombat = UI.riderBtnDirty == true
      P.checkpointMacros("rider_magess_hud_post_combat")

      R.Cancel()
      MockState.inGroup = false
      MockState.groupMembers = {}
      UI.SyncRiderHud()

      -- 9. WorldMapPins refresh / SyncToggleBtn (17t-2) / popover hooks
      local bdBeforeWmpToggle = MockState.setBackdropCalls
      local wmpToggle = WMP.SyncToggleBtn()
      local bdDeltaWmpToggle = MockState.setBackdropCalls - bdBeforeWmpToggle
      local wmpToggleSnap = wmpToggle and {
        exists = (wmpToggle == _G.OpenSummonWorldMapToggle),
        shown = wmpToggle:IsShown() == true,
        visible = wmpToggle:IsVisible() == true,
        level = wmpToggle:GetFrameLevel(),
        strata = wmpToggle:GetFrameStrata(),
        bdDelta = bdDeltaWmpToggle,
        on = wmpToggle._on == true,
      } or nil

      WMP.Refresh()
      local computedPins = WMP.ComputePins(1454)
      local pin1 = WMP.pins and WMP.pins[1]
      local pin1Shown = pin1 and pin1:IsShown() == true or false
      local pin1Dimmed = pin1 and pin1._osDimmed == true or false
      local pin1Pt = pin1 and pin1._lastPoint and { pin1._lastPoint[4], pin1._lastPoint[5] } or nil
      if pin1 and pin1._scripts and pin1._scripts["OnClick"] then
        pin1._scripts["OnClick"](pin1)
      end
      local pop = WMP.popover
      local popoverSnap = pop and {
        shown = pop:IsShown() == true,
        chromeAccent = pop._osChrome and pop._osChrome._accent or nil,
        reqAccent = pop.reqBtn and pop.reqBtn._osAccent or nil,
        reqGlowReady = pop.reqBtn and pop.reqBtn._osGlowReady == true or false,
        reqAttention = pop.reqBtn and pop.reqBtn._osAttention == true or false,
        reqText = pop.reqBtn and pop.reqBtn.text and pop.reqBtn.text:GetText() or nil,
        badgeText = pop.badgeTxt and pop.badgeTxt:GetText() or nil,
        offerIsQuick = pop.offer and pop.offer.isQuick == true or false,
      } or nil
      WMP.HidePopover()
      WMP.HideAll()

      -- 10. QuickBookMenu open / filter / reqSubmitBtn._osVariant / map clusters
      UI.ShowTab("ride")
      UI.SetRideMode("qb_list")
      QBM.Refresh("qb_list", "Org", false)
      local qbListShown = QBM.listWrap and QBM.listWrap:IsShown() == true or false
      local qbReqSubmitVariant = QBM.reqSubmitBtn and QBM.reqSubmitBtn._osVariant or nil
      local qbFilteredRows = 0
      if QBM.rows then
        for i = 1, #QBM.rows do
          if QBM.rows[i]:IsShown() then qbFilteredRows = qbFilteredRows + 1 end
        end
      end
      local qbRowHoverTipCount = 0
      local qbSelectedKeyAfterClick = nil
      local qbRow1 = QBM.rows and QBM.rows[1]
      if qbRow1 and qbRow1:IsShown() then
        if qbRow1._scripts and qbRow1._scripts["OnEnter"] then
          qbRow1._scripts["OnEnter"](qbRow1)
        end
        qbRowHoverTipCount = #GameTooltip._lines
        if qbRow1._scripts and qbRow1._scripts["OnLeave"] then
          qbRow1._scripts["OnLeave"](qbRow1)
        end
        if qbRow1._scripts and qbRow1._scripts["OnClick"] then
          qbRow1._scripts["OnClick"](qbRow1, "LeftButton")
        end
        qbSelectedKeyAfterClick = UI.selectedLocationKey
      end
      UI.SetRideMode("qb_map")
      local qbClusters = QBM.ComputeClusters({
        { key = "blackrock spire", name = "Blackrock Spire", displayPrice = 15000, freeCount = 1, openBookableCount = 1, availTier = 1, ax = 0.773, ay = 0.686 },
        { key = "blackrock depths", name = "Blackrock Depths", displayPrice = 15000, freeCount = 1, openBookableCount = 1, availTier = 1, ax = 0.773, ay = 0.686 },
        { key = "orgrimmar", name = "Orgrimmar", displayPrice = 15000, freeCount = 2, openBookableCount = 2, availTier = 1, ax = 0.295, ay = 0.455 },
      }, 462, 231)
      local qbClusterCount = type(qbClusters) == "table" and #qbClusters or 0
      QBM.HideAll()
      local qbTexSetAllPoints = MockState.texSetAllPoints
      assert(qbTexSetAllPoints == 0, "P4 textures must never call SetAllPoints, got " .. tostring(qbTexSetAllPoints))

      -- 11. HandleSlash smoke test & BINDING_NAME_CLICK globals
      UI.HandleSlash("fairness")
      UI.HandleSlash("hud split")
      local slashHudSplit = OS.db.driver.hudLayout
      UI.HandleSlash("hud allinone")
      local slashHudAll = OS.db.driver.hudLayout
      UI.HandleSlash("mappins")
      local slashMapPinsOff = OS.db.ui.showMapPins
      UI.HandleSlash("mappins")
      local slashMapPinsOn = OS.db.ui.showMapPins
      UI.HandleSlash("minimap")
      local slashMinimapOff = OS.db.ui.showMinimap
      UI.HandleSlash("minimap")
      local slashMinimapOn = OS.db.ui.showMinimap
      UI.HandleSlash("reach")
      local slashReachOpen = UI.reachModal and UI.reachModal:IsShown() == true or false
      UI.HandleSlash("reach")
      UI.HandleSlash("resize")
      UI.HandleSlash("resize")
      UI.HandleSlash("unknowncmd")

      local bindingGlobals = {
        cast = _G["BINDING_NAME_CLICK OpenSummonCastButton:LeftButton"],
        mageCast = _G["BINDING_NAME_CLICK OpenSummonMageCastButton:LeftButton"],
        riderHud = _G["BINDING_NAME_CLICK OpenSummonRiderHudBtn:LeftButton"],
      }
      assert(
        bindingGlobals.cast == "Driver Summon / Next Action",
        "Unexpected BINDING_NAME_CLICK OpenSummonCastButton:LeftButton: " .. tostring(bindingGlobals.cast)
      )
      assert(
        bindingGlobals.mageCast == "Driver MageSS / Next Action",
        "Unexpected BINDING_NAME_CLICK OpenSummonMageCastButton:LeftButton: " .. tostring(bindingGlobals.mageCast)
      )
      assert(
        bindingGlobals.riderHud == "Rider Action / MageSS Teleport",
        "Unexpected BINDING_NAME_CLICK OpenSummonRiderHudBtn:LeftButton: " .. tostring(bindingGlobals.riderHud)
      )

      -- 12. DRIVERS_CHANGED outer + inner :IsShown() modal matrix & 0.2s debounce/coalescing
      if not UI.channelsModal then UI.ToggleChannelsModal("wuber") end
      if not UI.reachModal then UI.ToggleReachModal() end
      if not UI.compModal then UI.ToggleCompetitionModal() end
      if UI.frame then UI.frame:Hide() end
      UI.channelsModal:Hide()
      UI.reachModal:Hide()
      UI.compModal:Hide()
      MockState.time = MockState.time + 1.1
      OS.RunTickers()

      local dcCounts = { channels = 0, reach = 0, comp = 0, ride = 0, conn = 0 }
      local function resetDcCounts()
        dcCounts.channels = 0
        dcCounts.reach = 0
        dcCounts.comp = 0
        dcCounts.ride = 0
        dcCounts.conn = 0
      end
      local function snapDcCounts(extra)
        local out = {
          channels = dcCounts.channels,
          reach = dcCounts.reach,
          comp = dcCounts.comp,
          ride = dcCounts.ride,
          conn = dcCounts.conn,
        }
        if extra then
          for k, v in pairs(extra) do out[k] = v end
        end
        return out
      end

      local origRefreshChannels = UI.RefreshChannelsModal
      local origRefreshReach = UI.RefreshReachModal
      local origRefreshComp = UI.RefreshCompetitionModal
      local origRefreshRide = UI.RefreshRide
      local origRefreshConn = UI.RefreshConnectionBadge
      UI.RefreshChannelsModal = function(...)
        dcCounts.channels = dcCounts.channels + 1
        return origRefreshChannels(...)
      end
      UI.RefreshReachModal = function(...)
        dcCounts.reach = dcCounts.reach + 1
        return origRefreshReach(...)
      end
      UI.RefreshCompetitionModal = function(...)
        dcCounts.comp = dcCounts.comp + 1
        return origRefreshComp(...)
      end
      UI.RefreshRide = function(...)
        dcCounts.ride = dcCounts.ride + 1
        return origRefreshRide(...)
      end
      UI.RefreshConnectionBadge = function(...)
        dcCounts.conn = dcCounts.conn + 1
        return origRefreshConn(...)
      end

      -- (a) All hidden -> 0 refreshes
      resetDcCounts()
      OS.Emit("DRIVERS_CHANGED")
      MockState.time = MockState.time + 0.25
      OS.RunTickers()
      local dcAllHidden = snapDcCounts()

      -- (b) channelsModal shown -> synchronous RefreshChannelsModal (+1), 0 deferred refreshes
      UI.channelsModal:Show()
      resetDcCounts()
      OS.Emit("DRIVERS_CHANGED")
      local dcChannelsImmediate = dcCounts.channels
      MockState.time = MockState.time + 0.25
      OS.RunTickers()
      local dcChannelsShown = snapDcCounts({ immediateChannels = dcChannelsImmediate })
      UI.channelsModal:Hide()

      -- (c) reachModal shown -> deferred 0.2s RefreshReachModal + RefreshConnectionBadge
      UI.reachModal:Show()
      resetDcCounts()
      OS.Emit("DRIVERS_CHANGED")
      local dcReachBeforeTick = dcCounts.reach
      MockState.time = MockState.time + 0.25
      OS.RunTickers()
      local dcReachShown = snapDcCounts({ beforeTick = dcReachBeforeTick })
      UI.reachModal:Hide()

      -- (d) compModal shown -> deferred 0.2s RefreshCompetitionModal only
      UI.compModal:Show()
      resetDcCounts()
      OS.Emit("DRIVERS_CHANGED")
      local dcCompBeforeTick = dcCounts.comp
      MockState.time = MockState.time + 0.25
      OS.RunTickers()
      local dcCompShown = snapDcCounts({ beforeTick = dcCompBeforeTick })
      UI.compModal:Hide()

      -- (e) Coalescing probe: 2 DRIVERS_CHANGED emits inside 0.2s -> exactly 1 deferred refresh
      UI.compModal:Show()
      resetDcCounts()
      OS.Emit("DRIVERS_CHANGED")
      MockState.time = MockState.time + 0.1
      OS.RunTickers()
      OS.Emit("DRIVERS_CHANGED")
      MockState.time = MockState.time + 0.15
      OS.RunTickers()
      MockState.time = MockState.time + 0.25
      OS.RunTickers()
      local dcCoalesceComp = snapDcCounts()
      UI.compModal:Hide()

      -- (f) Inner :IsShown() gate: emit while reachModal+compModal shown, hide BEFORE 0.2s fires -> 0 refreshes
      UI.reachModal:Show()
      UI.compModal:Show()
      resetDcCounts()
      OS.Emit("DRIVERS_CHANGED")
      UI.reachModal:Hide()
      UI.compModal:Hide()
      MockState.time = MockState.time + 0.25
      OS.RunTickers()
      local dcInnerGateHidden = snapDcCounts()

      -- (g) Main window shown on ride tab -> deferred RefreshRide (+1)
      UI.activeTab = "ride"
      UI.frame:Show()
      resetDcCounts()
      OS.Emit("DRIVERS_CHANGED")
      MockState.time = MockState.time + 0.25
      OS.RunTickers()
      local dcMainRideShown = snapDcCounts()
      UI.frame:Hide()

      -- (h) All hidden again -> 0 refreshes
      resetDcCounts()
      OS.Emit("DRIVERS_CHANGED")
      MockState.time = MockState.time + 0.25
      OS.RunTickers()
      local dcHiddenAgain = snapDcCounts()

      UI.RefreshChannelsModal = origRefreshChannels
      UI.RefreshReachModal = origRefreshReach
      UI.RefreshCompetitionModal = origRefreshComp
      UI.RefreshRide = origRefreshRide
      UI.RefreshConnectionBadge = origRefreshConn

      local driversChangedMatrix = {
        allHidden = dcAllHidden,
        channelsShown = dcChannelsShown,
        reachShown = dcReachShown,
        compShown = dcCompShown,
        coalesceComp = dcCoalesceComp,
        innerGateHidden = dcInnerGateHidden,
        mainRideShown = dcMainRideShown,
        hiddenAgain = dcHiddenAgain,
      }
      assert(
        dcAllHidden.channels == 0 and dcAllHidden.reach == 0 and dcAllHidden.comp == 0
          and dcAllHidden.ride == 0 and dcAllHidden.conn == 0,
        "DRIVERS_CHANGED with all modals hidden must perform 0 refreshes"
      )
      assert(
        dcChannelsShown.immediateChannels == 1 and dcChannelsShown.channels == 1
          and dcChannelsShown.reach == 0 and dcChannelsShown.comp == 0 and dcChannelsShown.ride == 0,
        "DRIVERS_CHANGED with channelsModal shown must refresh channelsModal synchronously once"
      )
      assert(
        dcReachShown.beforeTick == 0 and dcReachShown.reach == 1 and dcReachShown.conn == 1
          and dcReachShown.channels == 0 and dcReachShown.comp == 0 and dcReachShown.ride == 0,
        "DRIVERS_CHANGED with reachModal shown must defer RefreshReachModal by 0.2s"
      )
      assert(
        dcCompShown.beforeTick == 0 and dcCompShown.comp == 1
          and dcCompShown.channels == 0 and dcCompShown.reach == 0 and dcCompShown.ride == 0 and dcCompShown.conn == 0,
        "DRIVERS_CHANGED with compModal shown must defer RefreshCompetitionModal by 0.2s"
      )
      assert(
        dcCoalesceComp.comp == 1 and dcCoalesceComp.channels == 0 and dcCoalesceComp.reach == 0 and dcCoalesceComp.ride == 0,
        "DRIVERS_CHANGED must coalesce 2 emits within 0.2s into 1 deferred refresh"
      )
      assert(
        dcInnerGateHidden.channels == 0 and dcInnerGateHidden.reach == 0 and dcInnerGateHidden.comp == 0
          and dcInnerGateHidden.ride == 0 and dcInnerGateHidden.conn == 0,
        "DRIVERS_CHANGED inner :IsShown() gate must skip refreshes when modals hide before 0.2s"
      )
      assert(
        dcMainRideShown.ride == 1 and dcMainRideShown.channels == 0 and dcMainRideShown.reach == 0 and dcMainRideShown.comp == 0,
        "DRIVERS_CHANGED with main ride tab shown must defer RefreshRide once"
      )
      assert(
        dcHiddenAgain.channels == 0 and dcHiddenAgain.reach == 0 and dcHiddenAgain.comp == 0
          and dcHiddenAgain.ride == 0 and dcHiddenAgain.conn == 0,
        "DRIVERS_CHANGED after hiding all windows again must perform 0 refreshes"
      )

      -- 13. ToggleChannelsModal joined == false regression check (" · not joined")
      local prevGWuber = _G.Wuber
      _G.Wuber = {
        ChannelStatus = function()
          return {
            live = "WuberRideH",
            slot = 2,
            chatNum = 5,
            joined = false,
            speaking = false,
          }
        end,
      }
      UI.ToggleChannelsModal("wuber")
      local chModal = UI.channelsModal
      if chModal and chModal.extBtn and chModal.extBtn._scripts and chModal.extBtn._scripts["OnClick"] then
        chModal.extBtn._scripts["OnClick"](chModal.extBtn)
      end
      local chNotJoinedUi = chModal and chModal.extText and chModal.extText:GetText() or nil
      local chNotJoinedChat = MockState.prints[#MockState.prints]
      if chModal then chModal:Hide() end
      _G.Wuber = prevGWuber

      local channelsNotJoined = {
        uiText = chNotJoinedUi,
        chatPrint = chNotJoinedChat,
        uiHasNotJoined = type(chNotJoinedUi) == "string" and chNotJoinedUi:find(" · not joined", 1, true) ~= nil,
        chatHasNotJoined = type(chNotJoinedChat) == "string" and chNotJoinedChat:find(" · not joined", 1, true) ~= nil,
      }
      assert(
        channelsNotJoined.uiHasNotJoined == true and channelsNotJoined.chatHasNotJoined == true,
        "ToggleChannelsModal joined==false must emit ' · not joined', got ui="
          .. tostring(chNotJoinedUi) .. " chat=" .. tostring(chNotJoinedChat)
      )

      P.finalize({
        theme = themeRes,
        glowButtons = glowButtons,
        stepBar = stepBarRes,
        miniHudStepBarLabels = miniStepBarLabels,
        mageHudStepBarLabels = mageStepBarLabels,
        minimap = minimapRes,
        rideTab = {
          countAll = rideCountAll,
          filteredFirst = rideFilteredFirst,
          filteredSecondShown = rideFilteredSecondShown,
        },
        messagesModal = {
          dbAdPreSave = dbAdPreSave,
          previewTip = msgPreviewTip,
          afterSave = dbAfterSave,
          dbPreSaveAfterResetMsg = dbPreSaveAfterResetMsg,
          afterResetMsg = dbAfterResetMsg,
          afterResetAll = dbAfterResetAll,
        },
        builtMacro = builtMacro,
        queueDrawer = queueDrawerSnap,
        castCombat = {
          dirtyInCombat = castDirtyInCombat,
          dirtyAfterCombat = castDirtyAfterCombat,
        },
        competitionModal = {
          dest = compDestSnap,
          all = compAllSnap,
        },
        riderHudCombat = {
          dirtyInCombat = riderDirtyInCombat,
          dirtyAfterCombat = riderDirtyAfterCombat,
        },
        worldMapPins = {
          toggle = wmpToggleSnap,
          computedCount = type(computedPins) == "table" and #computedPins or 0,
          pin1Shown = pin1Shown,
          pin1Dimmed = pin1Dimmed,
          pin1Pt = pin1Pt,
          popover = popoverSnap,
        },
        quickBookMenu = {
          listShown = qbListShown,
          reqSubmitVariant = qbReqSubmitVariant,
          filteredRows = qbFilteredRows,
          rowHoverTipCount = qbRowHoverTipCount,
          selectedKeyAfterClick = qbSelectedKeyAfterClick,
          clusterCount = qbClusterCount,
          texSetAllPoints = qbTexSetAllPoints,
        },
        handleSlash = {
          hudSplit = slashHudSplit,
          hudAll = slashHudAll,
          mapPinsOff = slashMapPinsOff,
          mapPinsOn = slashMapPinsOn,
          minimapOff = slashMinimapOff,
          minimapOn = slashMinimapOn,
          reachOpen = slashReachOpen,
        },
        bindingGlobals = bindingGlobals,
        driversChangedMatrix = driversChangedMatrix,
        channelsNotJoined = channelsNotJoined,
        setAlphaZeroCalls = MockState.setAlphaZeroCalls,
        texSetAllPoints = MockState.texSetAllPoints,
        uiSpecialFrames = UISpecialFrames,
      })
    `,
  },
};

// ---------------------------------------------------------------------------
// VM Execution & Canonical Structural Diff
// ---------------------------------------------------------------------------

function ensureArray(val) {
  if (Array.isArray(val)) return val;
  if (val && typeof val === "object" && Object.keys(val).length === 0) return [];
  return val;
}

function normalizeSnapshot(snap) {
  const s = canonicalizeValue(snap);
  if (s && typeof s === "object") {
    if (s.tx && typeof s.tx === "object") {
      s.tx.sentAddon = ensureArray(s.tx.sentAddon);
      s.tx.sentChat = ensureArray(s.tx.sentChat);
      s.tx.unorderedBatches = ensureArray(s.tx.unorderedBatches);
    }
    if (s.sideEffects && typeof s.sideEffects === "object") {
      const arrayKeys = [
        "prints",
        "uiErrors",
        "invited",
        "uninvited",
        "initiatedTrade",
        "hiddenPopups",
        "soundCalls",
        "chatOpened",
        "tellsOpened",
        "joinedAttempts",
        "removedChannels",
      ];
      for (const k of arrayKeys) {
        s.sideEffects[k] = ensureArray(s.sideEffects[k]);
      }
    }
    s.events = ensureArray(s.events);
    if (Array.isArray(s.events)) {
      for (const ev of s.events) {
        if (ev && typeof ev === "object") {
          ev.args = ensureArray(ev.args);
        }
      }
    }
    s.errors = ensureArray(s.errors);
    if (s.macros && typeof s.macros === "object") {
      s.macros.checkpoints = ensureArray(s.macros.checkpoints);
    }
    if (s.apiSurface && typeof s.apiSurface === "object") {
      s.apiSurface.adapters = ensureArray(s.apiSurface.adapters);
    }
  }
  return s;
}

function extractErrors(errors) {
  if (Array.isArray(errors)) return errors.map((e) => (typeof e === "string" ? e : formatSnippet(e)));
  if (errors && typeof errors === "object") {
    return Object.entries(errors).map(([k, v]) => `${k}: ${formatSnippet(v)}`);
  }
  return errors == null ? [] : [String(errors)];
}

function executeScenarioOnVm(vm, scenarioId) {
  const spec = SCENARIO_SCRIPTS[scenarioId];
  const L = createLuaState(DETERMINISTIC_INIT_LUA, vm.dir, PARITY_AFTER_INIT_LUA);
  try {
    runLua(L, PARITY_PRELUDE_LUA, `${vm.name}/${scenarioId} prelude`);
    runLua(L, spec.lua, `${vm.name}/${scenarioId} body`);

    lua.lua_getglobal(L, to_luastring("__PARITY_JSON"));
    const rawPtr = lua.lua_tostring(L, -1);
    const rawJson = rawPtr ? to_jsstring(rawPtr) : "";
    lua.lua_pop(L, 1);
    if (!rawJson) {
      throw new Error(`${vm.name}/${scenarioId} did not produce __PARITY_JSON`);
    }
    return normalizeSnapshot(JSON.parse(rawJson));
  } finally {
    if (typeof lua.lua_close === "function") {
      lua.lua_close(L);
    }
  }
}

function canonicalizeValue(val) {
  if (val === null || typeof val !== "object") {
    return Object.is(val, -0) ? 0 : val;
  }
  if (Array.isArray(val)) {
    return val.map(canonicalizeValue);
  }
  const out = {};
  const keys = Object.keys(val).sort();
  for (const k of keys) {
    out[k] = canonicalizeValue(val[k]);
  }
  return out;
}

function formatSnippet(val, maxLen = 140) {
  const s = JSON.stringify(val);
  if (s === undefined) return "undefined";
  return s.length > maxLen ? `${s.slice(0, maxLen)}...` : s;
}

function collectDiffs(a, b, jsonPath, diffs, maxDiffs = 5) {
  if (diffs.length >= maxDiffs) return;
  if (Object.is(a, b)) return;

  const ta = a === null ? "null" : Array.isArray(a) ? "array" : typeof a;
  const tb = b === null ? "null" : Array.isArray(b) ? "array" : typeof b;
  if (ta !== tb) {
    diffs.push({ path: jsonPath, a, b, reason: `type mismatch (${ta} vs ${tb})` });
    return;
  }

  if (ta === "array") {
    if (a.length !== b.length) {
      diffs.push({
        path: `${jsonPath}.length`,
        a: a.length,
        b: b.length,
        reason: `array length mismatch (${a.length} vs ${b.length})`,
      });
    }
    const minLen = Math.min(a.length, b.length);
    for (let i = 0; i < minLen && diffs.length < maxDiffs; i++) {
      collectDiffs(a[i], b[i], `${jsonPath}[${i}]`, diffs, maxDiffs);
    }
    return;
  }

  if (ta === "object") {
    const keys = Array.from(new Set([...Object.keys(a), ...Object.keys(b)])).sort();
    for (const k of keys) {
      if (diffs.length >= maxDiffs) break;
      const childPath = /^[A-Za-z_][A-Za-z0-9_]*$/.test(k)
        ? `${jsonPath}.${k}`
        : `${jsonPath}[${JSON.stringify(k)}]`;
      if (!Object.prototype.hasOwnProperty.call(a, k)) {
        diffs.push({ path: childPath, a: undefined, b: b[k], reason: "missing in left VM" });
      } else if (!Object.prototype.hasOwnProperty.call(b, k)) {
        diffs.push({ path: childPath, a: a[k], b: undefined, reason: "missing in right VM" });
      } else {
        collectDiffs(a[k], b[k], childPath, diffs, maxDiffs);
      }
    }
    return;
  }

  diffs.push({ path: jsonPath, a, b, reason: "value mismatch" });
}

// ---------------------------------------------------------------------------
// Main Entrypoint
// ---------------------------------------------------------------------------

function main() {
  let opts;
  try {
    opts = parseArgs(process.argv.slice(2));
  } catch (err) {
    console.error(`ERROR: ${err.message}`);
    printUsage();
    process.exit(2);
  }

  if (opts.help) {
    printUsage();
    process.exit(0);
  }

  const needsTmp = !opts.baselineDir || (opts.checkMinified && !opts.minifiedDir);
  const tmpRoot = needsTmp ? fs.mkdtempSync(path.join(os.tmpdir(), "opensummon-parity-")) : null;
  let tmpCleaned = false;
  const cleanupTmp = () => {
    if (tmpRoot && !tmpCleaned) {
      tmpCleaned = true;
      try {
        fs.rmSync(tmpRoot, { recursive: true, force: true });
      } catch {
        // Best-effort cleanup on exit/signal.
      }
    }
  };
  const onSigInt = () => {
    cleanupTmp();
    process.exit(130);
  };
  const onSigTerm = () => {
    cleanupTmp();
    process.exit(143);
  };
  process.once("SIGINT", onSigInt);
  process.once("SIGTERM", onSigTerm);

  try {
    const vms = [];

    // VM A: Baseline
    let baselineDir;
    let baselineLabel;
    if (opts.baselineDir) {
      baselineDir = opts.baselineDir;
      baselineLabel = `baseline(${baselineDir})`;
    } else {
      baselineDir = path.join(tmpRoot, "vm_a_baseline");
      const ext = extractBaselineFromGit(opts.baselineRef, baselineDir);
      baselineLabel = `baseline(${opts.baselineRef}@${ext.sha.slice(0, 8)})`;
    }
    verifyAddonDir(baselineDir, "VM A baseline");
    vms.push({ id: "A", name: baselineLabel, dir: baselineDir });

    // VM B: Working OpenSummon/
    verifyAddonDir(opts.workingDir, "VM B working");
    checkWorldMapPinsRawStatic(opts.workingDir, "VM B working");
    vms.push({ id: "B", name: `working(${path.relative(REPO_ROOT, opts.workingDir) || opts.workingDir})`, dir: opts.workingDir });

    // VM C: Optional Minified
    if (opts.checkMinified) {
      let minifiedDir;
      let minifiedLabel;
      if (opts.minifiedDir) {
        minifiedDir = opts.minifiedDir;
        minifiedLabel = `minified(${minifiedDir})`;
      } else {
        minifiedDir = path.join(tmpRoot, "vm_c_minified");
        buildMinifiedAddon(opts.workingDir, minifiedDir);
        minifiedLabel = "minified(package_addon.py)";
      }
      verifyAddonDir(minifiedDir, "VM C minified");
      checkWorldMapPinsRawStatic(minifiedDir, "VM C minified");
      vms.push({ id: "C", name: minifiedLabel, dir: minifiedDir });
    }

    console.log(
      `OpenSummons v0.5.2b Differential Parity (${vms.length}-VM: ${vms.map((v) => `${v.id}=${v.name}`).join(" | ")})`
    );
    console.log(`Scenarios: ${opts.scenarios.join(", ")}`);

    let failedScenarios = 0;

    for (const scenarioId of opts.scenarios) {
      const spec = SCENARIO_SCRIPTS[scenarioId];
      const snapshots = new Map();
      const scenarioFailures = [];

      for (const vm of vms) {
        try {
          const snap = executeScenarioOnVm(vm, scenarioId);
          snapshots.set(vm.id, snap);
          const errs = extractErrors(snap.errors);
          if (errs.length > 0) {
            scenarioFailures.push(
              `VM ${vm.id} (${vm.name}) had ${errs.length} swallowed Lua error(s): ${errs.join(" | ")}`
            );
          }
        } catch (err) {
          scenarioFailures.push(
            `VM ${vm.id} (${vm.name}) runtime failure: ${err && err.message ? err.message : String(err)}`
          );
        }
      }

      const pairsToCheck = [];
      if (snapshots.has("A") && snapshots.has("B")) pairsToCheck.push(["A", "B"]);
      if (snapshots.has("A") && snapshots.has("C")) pairsToCheck.push(["A", "C"]);
      if (snapshots.has("B") && snapshots.has("C")) pairsToCheck.push(["B", "C"]);

      for (const [leftId, rightId] of pairsToCheck) {
        const leftSnap = snapshots.get(leftId);
        const rightSnap = snapshots.get(rightId);
        const leftStr = JSON.stringify(leftSnap);
        const rightStr = JSON.stringify(rightSnap);
        if (leftStr !== rightStr) {
          const diffs = [];
          collectDiffs(leftSnap, rightSnap, "$", diffs, 5);
          if (diffs.length === 0) {
            scenarioFailures.push(
              `VM ${leftId} vs VM ${rightId} diff at $ (canonical JSON mismatch): ` +
                `VM ${leftId}=${formatSnippet(leftStr)} | VM ${rightId}=${formatSnippet(rightStr)}`
            );
          } else {
            for (let idx = 0; idx < diffs.length; idx++) {
              const d = diffs[idx];
              scenarioFailures.push(
                `VM ${leftId} vs VM ${rightId} diff #${idx + 1}/${diffs.length} at ${d.path} (${d.reason}): ` +
                  `VM ${leftId}=${formatSnippet(d.a)} | VM ${rightId}=${formatSnippet(d.b)}`
              );
            }
          }
        }
      }

      if (scenarioFailures.length === 0) {
        const snapA = snapshots.get("A");
        const detail = opts.verbose
          ? ` [tx=${snapA.tx.sentAddon.length}a/${snapA.tx.sentChat.length}c, events=${snapA.events.length}, bytes=${JSON.stringify(snapA).length}]`
          : "";
        console.log(`PASS ${scenarioId}: ${spec.title}${detail}`);
      } else {
        failedScenarios++;
        console.error(`FAIL ${scenarioId}: ${spec.title}`);
        for (const msg of scenarioFailures) {
          console.error(`  - ${msg}`);
        }
      }
    }

    if (failedScenarios > 0) {
      console.error(
        `\nPARITY FAILED: ${failedScenarios}/${opts.scenarios.length} scenario(s) differed across ${vms.length} VMs.`
      );
      process.exitCode = 1;
      return;
    }

    console.log(
      `\nPARITY PASSED: ${opts.scenarios.length}/${opts.scenarios.length} scenarios, 0 diffs across ${vms.length} VMs.`
    );
  } finally {
    process.removeListener("SIGINT", onSigInt);
    process.removeListener("SIGTERM", onSigTerm);
    cleanupTmp();
  }
}

main();
