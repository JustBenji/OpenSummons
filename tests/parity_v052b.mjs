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

  for (const rel of tocLuaRels) {
    const posixRel = rel.replace(/\\/g, "/");
    const outPath = path.join(destDir, ...posixRel.split("/"));
    fs.mkdirSync(path.dirname(outPath), { recursive: true });
    fs.writeFileSync(outPath, gitShowBuffer(posixRel));
  }

  return { sha, luaCount: tocLuaRels.length, totalFiles: tocLuaRels.length + 2 };
}

function findPython3() {
  const candidates = [];
  if (process.env.OPENSUMMON_PYTHON) candidates.push(process.env.OPENSUMMON_PYTHON);
  const winPy311 = "C:\\Users\\Fernando-PC\\AppData\\Local\\Programs\\Python\\Python311\\python.exe";
  if (fs.existsSync(winPy311)) candidates.push(winPy311);
  candidates.push("python3", "python");

  for (const exe of candidates) {
    const res = spawnSync(exe, ["--version"], { encoding: "utf8" });
    if (res.status === 0 && /Python 3\./i.test(`${res.stdout || ""}${res.stderr || ""}`)) {
      return exe;
    }
  }
  throw new Error("Could not find a Python 3 interpreter to run scripts/package_addon.py");
}

function buildMinifiedAddon(workingDir, outDir) {
  const pythonExe = findPython3();
  const packagerPath = path.join(REPO_ROOT, "scripts", "package_addon.py");
  if (!fs.existsSync(packagerPath)) {
    throw new Error(`Packager script not found: ${packagerPath}`);
  }
  const res = spawnSync(
    pythonExe,
    [packagerPath, "--source", workingDir, "--out", outDir, "--strict-budget"],
    { cwd: REPO_ROOT, encoding: "utf8", maxBuffer: 16 * 1024 * 1024 }
  );
  if (res.status !== 0) {
    const out = [res.stdout, res.stderr].filter(Boolean).join("\n").trim();
    throw new Error(`package_addon.py exited with ${res.status}:\n${out}`);
  }
  return { pythonExe, summary: (res.stdout || "").trim() };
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
  UISpecialFrames = {}
  UIErrorsFrame = {
    AddMessage = function(_, msg)
      MockState.uiErrors[#MockState.uiErrors + 1] = tostring(msg or "")
    end,
  }
`;

const PARITY_PRELUDE_LUA = `
  math.randomseed(${PARITY_RNG_SEED})
  local OS = _G.OpenSummon
  assert(type(OS) == "table", "OpenSummon global table missing after TOC load")

  local __PARITY = {
    events = {},
    macroCheckpoints = {},
    unorderedBatches = {},
    apiSurface = nil,
  }

  local function __isWidget(v)
    return type(v) == "table" and rawget(v, "_type") ~= nil and type(rawget(v, "_scripts")) == "table"
  end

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
      return string.format("%.10g", v)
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
          keyList[#keyList + 1] = { raw = k, str = tostring(k), tk = type(k) }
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

  -- Intercept OS.Emit without altering behavior or return values.
  local __origEmit = OS.Emit
  OS.Emit = function(ev, ...)
    local n = select("#", ...)
    local args = {}
    for i = 1, n do
      args[i] = __sanitizeArg(select(i, ...))
    end
    __PARITY.events[#__PARITY.events + 1] = {
      event = tostring(ev),
      args = args,
    }
    return __origEmit(ev, ...)
  end

  -- Canonical sorted-set normalization ONLY for explicitly marked unordered pairs() cleanup batches.
  function __PARITY.unorderedTx(tag, fn)
    local aStart = #MockState.sentAddon + 1
    local cStart = #MockState.sentChat + 1
    fn()
    local aEnd = #MockState.sentAddon
    local cEnd = #MockState.sentChat
    if aEnd > aStart then
      local slice = {}
      for i = aStart, aEnd do slice[#slice + 1] = MockState.sentAddon[i] end
      table.sort(slice, function(x, y) return __encode(x) < __encode(y) end)
      for i = 1, #slice do MockState.sentAddon[aStart + i - 1] = slice[i] end
    end
    if cEnd > cStart then
      local slice = {}
      for i = cStart, cEnd do slice[#slice + 1] = MockState.sentChat[i] end
      table.sort(slice, function(x, y) return __encode(x) < __encode(y) end)
      for i = 1, #slice do MockState.sentChat[cStart + i - 1] = slice[i] end
    end
    __PARITY.unorderedBatches[#__PARITY.unorderedBatches + 1] = {
      tag = tostring(tag),
      addonRange = { aStart, aEnd },
      chatRange = { cStart, cEnd },
    }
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

  function __PARITY.captureMacros()
    return {
      OpenSummonCastButton = __snapSecureBtn("OpenSummonCastButton"),
      OpenSummonMageCastButton = __snapSecureBtn("OpenSummonMageCastButton"),
      OpenSummonRiderHudBtn = __snapSecureBtn("OpenSummonRiderHudBtn"),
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

      -- 1. EnsureDB + ClampTipPct + CleanTpl + identity helpers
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
      OS.EnsureDB()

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

      -- 6. OS.SmarterFilter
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

      P.finalize({
        clampSamples = clampSamples,
        ensureDbRoundedPct = ensureDbRoundedPct,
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

      -- 5. Whisper keyword request enters queue
      OS.FireWowEvent("CHAT_MSG_WHISPER", "summon please", "WhisperRider-EU-PvE")
      local whisperReqId = D.queue[1] and D.queue[1].id or nil

      -- 6. Structured request -> accept/invite -> join -> summon -> tip trade -> TipInfo/BuildThanksText -> MarkDone -> ThankCompleted -> DismissCompleted
      OS.Emit("RIDE_REQUEST", {
        id = "P1TIPR",
        rider = "TippyRider",
        rawRider = "TippyRider-EU-PvE",
        adapterId = "native",
        dest = "Orgrimmar",
        price = 20000,
      })
      local acceptTipOk = D.AcceptById("P1TIPR", false)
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

      local thankComp1Ok = D.ThankCompleted("P1TIPR", "sum")
      local thankComp2Ok = D.ThankCompleted("P1TIPR", "sum")
      local dismissOk = D.DismissCompleted("P1TIPR", "sum")
      local dismissEmptyOk = D.DismissCompleted("P1TIPR", "sum")

      -- 7. WhisperRider: MarkPaid + OnThanksClicked + auto-kick quick-leave check
      local markPaidOk = whisperReqId and D.MarkPaid(whisperReqId) or false
      MockState.groupMembers = {
        { unit = "party1", name = "WhisperRider", realm = "EU-PvE", connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      local onThanksOk = whisperReqId and D.OnThanksClicked(whisperReqId) or false
      MockState.time = MockState.time + 2.5
      OS.RunTickers()

      -- 8. Unordered pairs() pendingInvites expiry cleanup batch + ClearLog
      MockState.inGroup = false
      MockState.groupMembers = {}
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      OS.Emit("RIDE_REQUEST", { id = "P1EXP1", rider = "ExpireOne", rawRider = "ExpireOne", adapterId = "native", dest = "Orgrimmar", price = 20000 })
      OS.Emit("RIDE_REQUEST", { id = "P1EXP2", rider = "ExpireTwo", rawRider = "ExpireTwo", adapterId = "native", dest = "Orgrimmar", price = 20000 })
      D.AcceptById("P1EXP1", true)
      D.AcceptById("P1EXP2", true)
      P.unorderedTx("pendingInvites_expire", function()
        MockState.time = MockState.time + 95
        OS.RunTickers()
      end)

      OS.Emit("RIDE_REQUEST", { id = "P1CLR1", rider = "ClearMe", rawRider = "ClearMe", adapterId = "native", dest = "Orgrimmar", price = 20000 })
      local clearLogCount = D.ClearLog("sum")

      -- 9. TestMode enable -> OnDriverOpen -> timers -> disable teardown
      local txBeforeTm = #MockState.sentAddon + #MockState.sentChat
      local tmOn = OS.TestMode.SetEnabled(true)
      local tmDriverOpen = OS.TestMode.OnDriverOpen()
      local tmQueueCountOn = #D.queue
      MockState.time = MockState.time + 3.0
      OS.RunTickers()
      local tmOff = OS.TestMode.SetEnabled(false)
      local txAfterTm = #MockState.sentAddon + #MockState.sentChat

      local closeState = D.Close()

      P.finalize({
        canInviteMatrix = canInviteMatrix,
        msReject = { msRejectEnableOk, msRejectEnableErr, msRejectOpenState },
        msEnableSoloOk = msEnableSoloOk,
        openDualState = openDualState,
        shiftDual = shiftDual,
        shiftNonLeaderDual = shiftNonLeaderDual,
        planIdle = planIdle,
        whisperReqId = whisperReqId,
        acceptTipOk = acceptTipOk,
        planAfterAccept = planAfterAccept,
        tipInfo20 = tipInfo20,
        tipInfo50 = tipInfo50,
        tipInfoDrift = tipInfoDrift,
        thanksTextTip = thanksTextTip,
        planPaidTip = planPaidTip,
        markDoneTipOk = markDoneTipOk,
        lastCompAfterDone = lastCompAfterDone,
        thankComp = { thankComp1Ok, thankComp2Ok },
        dismiss = { dismissOk, dismissEmptyOk },
        markPaidOk = markPaidOk,
        onThanksOk = onThanksOk,
        uninvited = MockState.uninvited,
        clearLogCount = clearLogCount,
        testMode = {
          on = tmOn,
          driverOpen = tmDriverOpen,
          queueCountOn = tmQueueCountOn,
          off = tmOff,
          txDelta = txAfterTm - txBeforeTm,
          queueCountAfter = #D.queue,
          lastCompAfterOff = D.lastCompleted,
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

      -- Inbound Q triggers deterministic jittered D reply (0.5..2.5s)
      MockState.time = MockState.time + 16.0
      OS.FireWowEvent("CHAT_MSG_ADDON", "OPENSUM", "Q~1~H~0.5.2", "CHANNEL", "NatRider-EU-PvE", nil, nil, 7, "OpenSummonH")
      MockState.time = MockState.time + 3.0
      OS.RunTickers()

      -- THROTTLED notice -> refusal + 10s backoff retry
      OS.FireWowEvent("CHAT_MSG_CHANNEL_NOTICE", "THROTTLED", nil, nil, "7. OpenSummonH", nil, nil, nil, 7, "OpenSummonH")
      local natFactsThrottled = native.ReachFacts()
      MockState.time = MockState.time + 10.5
      OS.RunTickers()
      local natFactsPostRetry = native.ReachFacts()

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

      -- IsConflictLoaded matrix (absent, _G.Wuber, _G.Wyft, C_AddOns.IsAddOnLoaded)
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

      -- 4. PublicChat: ParseLine + PostServicesAd + PostGeneralAd + TryWhisperBack
      local chatParseDriver = chat.ParseLine("WTS summon to Kargath 2g 50s clickers ready!", "ChatLock")
      local chatParseDemand = chat.ParseLine("WTB summon to Orgrimmar please", "ChatRider")
      local chatParseIgnore = chat.ParseLine("LFM UBRS tank healer dps", "DungeonGuy")

      local postSvc1Ok, postSvc1Ch = chat.PostServicesAd()
      local postSvc2Ok, postSvc2Err = chat.PostServicesAd()
      MockState.epoch = MockState.epoch + 65
      local postGen1Ok, postGen1Ch = chat.PostGeneralAd()

      OS.db.driver.whisperBack = true
      local wb1Ok, wb1Msg = chat.TryWhisperBack("ChatRider-EU-PvE", "orgrimmar")
      local wb2Ok, wb2Err = chat.TryWhisperBack("ChatRider-EU-PvE", "orgrimmar")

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

      -- 2. Bounties: RequestRideBounty -> GetRideBounty -> CancelRideBounty -> auto-cancel on open driver
      local b1Ok = R.RequestRideBounty("Everlook", 25000)
      local b1Snap = R.GetRideBounty()
      local b1CancelOk = R.CancelRideBounty("cancel")
      local b1AfterCancel = R.GetRideBounty()

      local b2Ok = R.RequestRideBounty("Gadgetzan", 12000)
      AH.ReportDriver("native", {
        name = "FreshGadLock", dest = "Gadgetzan", price = 12000, state = "open", seats = 3, faction = "H",
      })
      local b2AfterAutoCancel = R.GetRideBounty()

      -- 3. Normal BookDriver -> accept -> invite/join -> summon -> arrive -> OpenTradeWithDriver -> paid -> ThankAndLeave
      local orgList = AH.GetDrivers("Orgrimmar", false)
      local normalTarget = nil
      for i = 1, #orgList do
        if orgList[i].name == "DualHost" then normalTarget = orgList[i]; break end
      end
      local bookNormOk = R.BookDriver(normalTarget)
      local normId = R.active and R.active.id or nil
      AH.OnRideEvent("native", { kind = "A", id = normId, from = "DualHost", price = 20000, eta = 20 })
      AH.OnRideEvent("native", { kind = "S", id = normId, from = "DualHost", stage = "invited", payee = "DualHost" })
      MockState.inGroup = true
      MockState.groupMembers = {
        { unit = "party1", name = "DualHost", connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      AH.OnRideEvent("native", { kind = "S", id = normId, from = "DualHost", stage = "portal" })
      OS.FireWowEvent("CONFIRM_SUMMON")
      local acceptSumOk = R.AcceptPendingSummon()
      MockState.zone = "Orgrimmar"
      OS.FireWowEvent("ZONE_CHANGED_NEW_AREA")

      local openTradeOk = R.OpenTradeWithDriver()
      local autoTradeBlockedAfterOpen = OS.IsAutoTradeBlocked()
      MockState.npcName = "DualHost"
      MockState.playerTradeMoney = 20000
      MockState.targetTradeMoney = 0
      OS.FireWowEvent("TRADE_SHOW")
      OS.FireWowEvent("TRADE_MONEY_CHANGED")
      OS.FireWowEvent("TRADE_CLOSED")
      OS.FireWowEvent("UI_INFO_MESSAGE", 1, ERR_TRADE_COMPLETE)

      OS.db.rider.autoThank = true
      local thankLeaveOk = R.ThankAndLeave()
      local activeAfterThankLeave = R.active
      MockState.inGroup = false
      MockState.groupMembers = {}

      -- 4. BookMageScroll -> accept -> join -> BuildMageScrollMacro -> Cancel
      local mageList = AH.GetDrivers("Orgrimmar", false, "mage")
      local mageTarget = mageList[1]
      local bookMageOk = R.BookMageScroll(mageTarget)
      local mageId = R.active and R.active.id or nil
      AH.OnRideEvent("native", { kind = "A", id = mageId, from = mageTarget.name, price = 5000, eta = 10 })
      MockState.inGroup = true
      MockState.groupMembers = {
        { unit = "party1", name = mageTarget.name, connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      local mageMacro = R.BuildMageScrollMacro()
      local magePlan = R.NextButtonPlan()
      local cancelMageOk = R.Cancel()
      MockState.inGroup = false
      MockState.groupMembers = {}

      -- 5. QuickRideLocation (deterministic Fisher-Yates under seeded RNG) + ToggleFav + Cancel
      local qrOk = R.QuickRideLocation("orgrimmar", 20000)
      local qrActiveSnap = R.active and {
        id = R.active.id,
        driver = R.active.driver,
        dest = R.active.dest,
        price = R.active.price,
        isQuickRide = R.active.isQuickRide == true,
      } or nil
      local cancelQrOk = R.Cancel()
      local favOn = R.ToggleFav("lockqra")

      P.finalize({
        ahQueries = ahQueries,
        bounties = {
          b1Ok = b1Ok,
          b1Snap = b1Snap,
          b1CancelOk = b1CancelOk,
          b1AfterCancel = b1AfterCancel,
          b2Ok = b2Ok,
          b2AfterAutoCancel = b2AfterAutoCancel,
        },
        normalRide = {
          bookNormOk = bookNormOk,
          normId = normId,
          acceptSumOk = acceptSumOk,
          openTradeOk = openTradeOk,
          initiatedTrade = MockState.initiatedTrade,
          autoTradeBlockedAfterOpen = autoTradeBlockedAfterOpen,
          thankLeaveOk = thankLeaveOk,
          activeAfterThankLeave = activeAfterThankLeave,
          leftParty = MockState.leftParty,
        },
        mageRide = {
          bookMageOk = bookMageOk,
          mageId = mageId,
          mageMacro = mageMacro,
          magePlan = magePlan,
          cancelMageOk = cancelMageOk,
        },
        quickRide = {
          qrOk = qrOk,
          qrActiveSnap = qrActiveSnap,
          cancelQrOk = cancelQrOk,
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
        hoverRimIsNil = (probeBtn._osHoverRim == nil),
      }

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
      local mmBadgeBefore = MM.button and MM.button.badgeText and MM.button.badgeText:GetText() or nil
      local mmToggleOff = MM.Toggle()
      local mmToggleOn = MM.SetShown(true)
      local minimapRes = {
        created = (MM.button ~= nil and MM.button == _G.OpenSummonMinimapButton),
        strata = MM.button and MM.button:GetFrameStrata() or nil,
        badgeBefore = mmBadgeBefore,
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

      -- 5. MessagesModal draft / save / resetMsg / resetAll
      UI.ToggleMessagesModal()
      local mm = UI.messagesModal
      mm.SelectMessageType("ad")
      mm.editBox:SetText("Parity Ad {dest} {price} {kw}")
      local dbAdPreSave = OS.db.driver.adText
      mm.SelectMessageType("tipThanks")
      mm.editBox:SetText("Huge {tip} tip ({paid}), {rider}!")
      mm.tipPctBox:SetText("35")
      local msgPreviewTip = mm.previewText and mm.previewText:GetText() or nil
      mm.saveBtn._scripts["OnClick"](mm.saveBtn)
      local dbAfterSave = {
        adText = OS.db.driver.adText,
        tipThanksText = OS.db.driver.tipThanksText,
        tipThresholdPct = OS.db.driver.tipThresholdPct,
      }
      mm.resetMsgBtn._scripts["OnClick"](mm.resetMsgBtn)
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

      -- 6. Split Driver HUD + BuildSummonMacro + SyncCastButton + QueueDrawer completed tip row
      OS.db.driver.hudLayout = "split"
      OS.db.driver.warlockEnabled = true
      OS.db.driver.mageScrollEnabled = true
      OS.db.driver.mageScrollPrice = 5000
      OS.db.driver.autoInvite = false
      D.Open("Orgrimmar", 20000, 3, "SplitP4")

      OS.Emit("RIDE_REQUEST", { id = "P4WL01", rider = "QueueRider1", rawRider = "QueueRider1", adapterId = "native", dest = "Orgrimmar", price = 20000 })
      OS.Emit("RIDE_REQUEST", { id = "P4MS01", rider = "MageRider2", rawRider = "MageRider2", adapterId = "native", dest = "Orgrimmar", price = 5000, isMageScroll = true })
      D.AcceptById("P4WL01", true)
      MockState.inGroup = true
      MockState.groupMembers = {
        { unit = "party1", name = "QueueRider1", connected = true },
      }
      OS.FireWowEvent("GROUP_ROSTER_UPDATE")
      UI.SyncCastButton()

      local builtMacro = UI.BuildSummonMacro({ rider = "QueueRider1", rawRider = "QueueRider1" })
      P.checkpointMacros("driver_split_active_queue")

      -- Complete QueueRider1 with a tip to verify QueueDrawer gold "Thank Tip" row
      MockState.npcName = "QueueRider1"
      MockState.targetTradeMoney = 26000
      OS.FireWowEvent("TRADE_SHOW")
      OS.FireWowEvent("TRADE_MONEY_CHANGED")
      OS.FireWowEvent("TRADE_CLOSED")
      OS.FireWowEvent("UI_INFO_MESSAGE", 1, ERR_TRADE_COMPLETE)
      D.MarkDone("P4WL01")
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

      -- 8. SyncRiderHud + combat deferral on OpenSummonRiderHudBtn (MageSS blue macro)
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

      -- 9. WorldMapPins refresh / popover
      WMP.Refresh()
      local computedPins = WMP.ComputePins(1454)
      local pin1 = WMP.pins and WMP.pins[1]
      local pin1Shown = pin1 and pin1:IsShown() == true or false
      local pin1Pt = pin1 and pin1._lastPoint and { pin1._lastPoint[4], pin1._lastPoint[5] } or nil
      if pin1 and pin1._scripts and pin1._scripts["OnClick"] then
        pin1._scripts["OnClick"](pin1)
      end
      local pop = WMP.popover
      local popoverSnap = pop and {
        shown = pop:IsShown() == true,
        chromeAccent = pop._osChrome and pop._osChrome._accent or nil,
        reqAccent = pop.reqBtn and pop.reqBtn._osAccent or nil,
        reqText = pop.reqBtn and pop.reqBtn.text and pop.reqBtn.text:GetText() or nil,
        badgeText = pop.badgeTxt and pop.badgeTxt:GetText() or nil,
        offerIsQuick = pop.offer and pop.offer.isQuick == true or false,
      } or nil
      WMP.HidePopover()
      WMP.HideAll()

      -- 10. QuickBookMenu open / filter / map clusters
      UI.ShowTab("ride")
      UI.SetRideMode("qb_list")
      QBM.Refresh("qb_list", "Org", false)
      local qbListShown = QBM.listWrap and QBM.listWrap:IsShown() == true or false
      local qbFilteredRows = 0
      if QBM.rows then
        for i = 1, #QBM.rows do
          if QBM.rows[i]:IsShown() then qbFilteredRows = qbFilteredRows + 1 end
        end
      end
      UI.SetRideMode("qb_map")
      local qbClusters = QBM.ComputeClusters({
        { key = "blackrock spire", name = "Blackrock Spire", displayPrice = 15000, freeCount = 1, openBookableCount = 1, availTier = 1, ax = 0.773, ay = 0.686 },
        { key = "blackrock depths", name = "Blackrock Depths", displayPrice = 15000, freeCount = 1, openBookableCount = 1, availTier = 1, ax = 0.773, ay = 0.686 },
        { key = "orgrimmar", name = "Orgrimmar", displayPrice = 15000, freeCount = 2, openBookableCount = 2, availTier = 1, ax = 0.295, ay = 0.455 },
      }, 462, 231)
      local qbClusterCount = type(qbClusters) == "table" and #qbClusters or 0
      QBM.HideAll()

      P.finalize({
        theme = themeRes,
        stepBar = stepBarRes,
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
          afterResetMsg = dbAfterResetMsg,
          afterResetAll = dbAfterResetAll,
        },
        builtMacro = builtMacro,
        queueDrawer = queueDrawerSnap,
        competitionModal = {
          dest = compDestSnap,
          all = compAllSnap,
        },
        riderHudCombat = {
          dirtyInCombat = riderDirtyInCombat,
          dirtyAfterCombat = riderDirtyAfterCombat,
        },
        worldMapPins = {
          computedCount = type(computedPins) == "table" and #computedPins or 0,
          pin1Shown = pin1Shown,
          pin1Pt = pin1Pt,
          popover = popoverSnap,
        },
        quickBookMenu = {
          listShown = qbListShown,
          filteredRows = qbFilteredRows,
          clusterCount = qbClusterCount,
        },
        setAlphaZeroCalls = MockState.setAlphaZeroCalls,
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
    s.events = ensureArray(s.events);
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

function executeScenarioOnVm(vm, scenarioId) {
  const spec = SCENARIO_SCRIPTS[scenarioId];
  const L = createLuaState(DETERMINISTIC_INIT_LUA, vm.dir);
  try {
    runLua(L, PARITY_PRELUDE_LUA, `${vm.name}/${scenarioId} prelude`);
    runLua(L, spec.lua, `${vm.name}/${scenarioId} body`);

    lua.lua_getglobal(L, to_luastring("__PARITY_JSON"));
    const rawJson = to_jsstring(lua.lua_tostring(L, -1));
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

  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "opensummon-parity-"));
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
          if (Array.isArray(snap.errors) && snap.errors.length > 0) {
            scenarioFailures.push(
              `VM ${vm.id} (${vm.name}) had ${snap.errors.length} swallowed Lua error(s): ${snap.errors.join(" | ")}`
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
          const first = diffs[0];
          scenarioFailures.push(
            `VM ${leftId} vs VM ${rightId} diff at ${first ? first.path : "$"} (${first ? first.reason : "canonical JSON mismatch"}): ` +
              `VM ${leftId}=${formatSnippet(first ? first.a : leftStr)} | VM ${rightId}=${formatSnippet(first ? first.b : rightStr)}` +
              (diffs.length > 1 ? ` (+${diffs.length - 1} more diff(s))` : "")
          );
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
      process.exit(1);
    }

    console.log(
      `\nPARITY PASSED: ${opts.scenarios.length}/${opts.scenarios.length} scenarios, 0 diffs across ${vms.length} VMs.`
    );
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
}

main();
