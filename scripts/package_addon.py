#!/usr/bin/env python3
"""Clean-room stdlib-only OpenSummon packager and lossless Lua 5.1 minifier.

Passes: 1 strip/punct, 2 alpha-rename (+ isomorphism proof), 2b literal concat folding,
2c consecutive `local` merging, 4 stdlib + pure OS.<Method> hoisting, 3 string/bool/nil pooling
(+ single-table string pool), 5 bare-call strip + re-color. Passes 3/4 are Fengari-gated with
exact per-function upvalue accounting and automatic 17n rollback.

Default behavior treats OpenSummon/ as read-only input and writes to dist/OpenSummon.
Never mutates --source unless --in-place is explicitly passed.
"""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass, field
import fnmatch
import hashlib
import json
import os
from pathlib import Path, PurePosixPath, PureWindowsPath
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile


REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_SOURCE_DIR = REPO_ROOT / "OpenSummon"
DEFAULT_OUT_DIR = REPO_ROOT / "dist" / "OpenSummon"
PKGMETA_PATH = REPO_ROOT / ".pkgmeta"
FAIRNESS_AUDIT_PATH = REPO_ROOT / "tests" / "fairness_audit.py"
RUN_LUA_TESTS_PATH = REPO_ROOT / "tests" / "run_lua_tests.mjs"
FENGARI_DIR = REPO_ROOT / "tests" / "node_modules" / "fengari"

MAX_RELEASE_CODE_BYTES = 640 * 1024  # 655,360 bytes
EXPECTED_MEDIA = ("logo64.tga", "pin_drop.tga")
EXPECTED_MANIFEST_COUNT = 24  # 1 .toc + 1 Bindings.xml + 20 .lua + 2 Media/*.tga
FIXED_ZIP_DATE_TIME = (2020, 1, 1, 0, 0, 0)

# Headroom thresholds for Pass 3 (string/number pooling) and Pass 4 (stdlib/OS hoisting)
HEADROOM_MAX_LOC = 170
HEADROOM_MAX_UPS = 45
ROLLBACK_MAX_LOC = 195
ROLLBACK_MAX_LOCVARS = 195
ROLLBACK_MAX_UV51 = 55
ROLLBACK_MAX_STACK = 245

# Hard Lua 5.1 VM compiler ceilings (enforced whenever Fengari is available, even without --verify)
LUA51_HARD_MAX_LOC = 200
LUA51_HARD_MAX_UV51 = 60
LUA51_HARD_MAX_STACK = 250

# Safe nil pooling gate (Pass 3b): aligned with full-mode headroom (170 locals / 45 upvalues)
NIL_POOL_MIN_REFS = 10
NIL_POOL_MAX_LOC = HEADROOM_MAX_LOC
NIL_POOL_MAX_UPS = HEADROOM_MAX_UPS
# Single-table string pool (Pass 3 table mode) for files above the 45-upvalue headroom gate
TABLE_POOL_MAX_LOCVARS = ROLLBACK_MAX_LOCVARS - 5
# Consecutive `local` merging & forward-declaration cap (names per merged statement)
MERGE_LOCALS_MAX_NAMES = 50
# Pass 4 OS.<Method> hoisting: verified read-only Core/Init.lua exports only.
# Explicitly excludes Emit, Print, Debug, db, channelCap, GetChannelSlotStats, VERSION,
# _suppressNotFoundUntil, _focusSoundPending, _focusAudioBusy, RulesetCode, and test-patched
# methods (ClearAutoTradeGuard, PlayAlert, NewId, Split).
OS_HOIST_MIN_REFS = 2
OS_HOIST_WHITELIST = frozenset({
    # Immutable Core/Init.lua constants & static tables
    "NAME", "DISPLAY_NAME", "PROTO", "SOUL_SHARD_ID", "LIMINAL_SCROLL_ID", "LIMINAL_SCROLL_SPELL",
    "DEFAULTS", "ChannelOutbox", "SOUND_PRESETS", "SERVICES_BASES",
    # Verified read-only Core/Init.lua utility functions (unconditionally defined at load time)
    "IsSecret", "Plain", "Str", "Num", "OptNum", "Sanitize", "CleanTpl", "LowerUtf8", "TruncUtf8",
    "FullName", "AltRealmlessKey", "CleanName", "Key", "IsSelf", "CompactTarget", "UnitFullNameKey",
    "PlayerName", "PlayerRealm", "Now", "Epoch", "CurrentHour",
    "FormatMoney", "ParseMoney", "FormatTemplate",
    "InCombat", "PlayerClassAndLevel", "IsQuickRideEligible", "IsRestricted", "PlayerFaction",
    "ServerId", "PlayerIsDead", "PlayerInInstance", "PlayerOnTaxi", "PlayerIsAFK", "PlayerIsResting",
    "ShardCount", "ParseRuleset", "DetectRuleset", "SameServerClaim", "NoteServerClaim",
    "LearnSelfRulesetFromPeer", "NoteOtherRuleset", "IsOtherRuleset", "ClearOtherRuleset",
    "RegisterPrefix", "IsTestMode", "SendAddonMsg", "ScanChanList", "HidePwd", "IsChanBlocked",
    "NoteChannelCapHit", "GetChannelIdByName", "IsChannelDisabled", "ResolveAddonChan",
    "GetChannelIdBySubstr", "CancelPendingLeave", "WasRecentOwnLeave", "AreServerChannelsReady",
    "PushAddonChannelsBehindServer", "JoinChan", "LeaveChan", "NoteChanAct", "GetChanAct",
    "ReadExternalAddonChannel", "MatchPlayerNotFound", "IsChannelCapMessage", "RefusalText",
    "NoteAddonWhisper", "IsSuppressedNotFound", "HideAddonChannel",
    "On", "ClampScale", "ClampTipPct", "EnsureDB", "RecordRide", "RecordSummon", "NotePeerVersion",
    "RegisterEvent", "FireWowEvent", "Every", "After", "RunTickers",
    "NormalizeSoundChannel", "PreviewSound", "GetAudioCVar", "SetAudioCVar",
    "IsFocusSoundActive", "SyncFocusSound", "LiminalScrollStatus", "CanUseMageScroll",
    "ScanImportStats", "ListImportSources", "ApplyImportedStats", "RecordDriverRide",
    "RecordDriverTime", "GetDriverStats", "ResetDriverStats",
    "IsAutoTradeBlocked", "ResetAutoTradeBlocked", "SafeInitiateTrade",
})
# Cross-file OS.<Module> tables hoisted ONLY in files loaded strictly after their defining file in .toc
OS_MODULE_HOIST_WHITELIST = frozenset({
    "Block", "Places", "FairSort", "TestMode", "AdapterHost", "Driver", "Rider",
    "UITheme", "StepBar", "MinimapButton", "WorldMapPins", "MainWindow", "QuickBookMenu",
})
OS_ALL_HOIST_WHITELIST = OS_HOIST_WHITELIST | OS_MODULE_HOIST_WHITELIST

LUA51_KEYWORDS = frozenset({
    "and", "break", "do", "else", "elseif", "end", "false", "for",
    "function", "if", "in", "local", "nil", "not", "or", "repeat",
    "return", "then", "true", "until", "while",
})

# Never rename these bindings (audit/upvalue/hook invariants) and never generate them as aliases
PRESERVE_NAMES = frozenset({"OS", "CATALOG", "P", "hv", "hc"})

# Never generate these identifiers during alpha-renaming
FORBIDDEN_GENERATED_NAMES = (
    LUA51_KEYWORDS
    | PRESERVE_NAMES
    | frozenset({"goto", "_ENV", "_G", "self"})
)

# Pure Lua 5.1 stdlib globals & library members safe for Pass 4 hoisting.
# Excludes math.random/randomseed (tests may mock RNG), load/loadstring/rawget/rawset,
# debug/os/io, and all WoW API globals.
SAFE_STDLIB_GLOBALS = frozenset({
    "type", "pairs", "ipairs", "next", "tostring", "tonumber",
    "select", "unpack", "pcall",
})
SAFE_STDLIB_MEMBERS = frozenset({
    "math.floor", "math.ceil", "math.max", "math.min", "math.abs",
    "math.sin", "math.cos", "math.sqrt", "math.huge",
    "string.format", "string.lower", "string.upper", "string.sub",
    "string.gsub", "string.match", "string.gmatch", "string.find",
    "string.byte", "string.char", "string.rep",
    "table.insert", "table.remove", "table.concat", "table.sort",
})
STDLIB_ROOTS = SAFE_STDLIB_GLOBALS | frozenset({"math", "string", "table"})

# Callees where bare-call paren stripping f("x") -> f"x" / f({...}) -> f{...} is forbidden
NO_BARE_CALL_CALLEES = frozenset({"load", "P", "rawget", "rawset", "SetBackdrop"})

LONG_BRACKET_RE = re.compile(r"\[(=*)\[")
RAW_GLOBAL_CALL_CHECK_RE = re.compile(r"\braw(?:get|set)\s*\(\s*\(*\s*_G\b")

# Fengari Node probe script (reads JSON {files:[{name,src}]} on stdin, writes JSON results)
FENGARI_PROBE_JS = r"""
const fs = require("fs");
const input = JSON.parse(fs.readFileSync(0, "utf8"));
const fengari = require(input.fengariPath);
const { lua, lauxlib, lualib, to_luastring, to_jsstring } = fengari;

function luaStr(obj) {
  if (!obj) return "";
  if (typeof obj === "string") return obj;
  if (obj instanceof Uint8Array) return to_jsstring(obj);
  if (typeof obj.getstr === "function") return to_jsstring(obj.getstr());
  if (obj.realstring instanceof Uint8Array) return to_jsstring(obj.realstring);
  return String(obj);
}

function peakActiveLocals(locvars) {
  if (!locvars || locvars.length === 0) return 0;
  const events = [];
  for (let i = 0; i < locvars.length; i++) {
    const lv = locvars[i];
    const s = lv.startpc | 0;
    const e = lv.endpc | 0;
    if (e > s) {
      events.push([s, 1]);
      events.push([e, -1]);
    }
  }
  events.sort((a, b) => (a[0] - b[0]) || (a[1] - b[1]));
  let cur = 0, peak = 0;
  for (let i = 0; i < events.length; i++) {
    cur += events[i][1];
    if (cur > peak) peak = cur;
  }
  return peak;
}

const L = lauxlib.luaL_newstate();
lualib.luaL_openlibs(L);
const results = {};

try {
  for (const item of input.files) {
    const st = lauxlib.luaL_loadbuffer(
      L,
      to_luastring(item.src),
      null,
      to_luastring("@" + item.name)
    );
    if (st !== lua.LUA_OK) {
      const err = lua.lua_tojsstring(L, -1);
      lua.lua_pop(L, 1);
      results[item.name] = {
        compile_ok: false,
        error: err,
        maxLoc: 9999,
        maxLocVars: 9999,
        maxUps: 9999,
        maxStack: 9999,
        envLocVars: 0,
        protos: 0,
        upsList: [],
      };
      continue;
    }
    const cl = L.stack[L.top - 1].value;
    let maxLoc = 0;
    let maxLocVars = 0;
    let maxUps = 0;
    let maxStack = 0;
    let envLocVars = 0;
    let protos = 0;
    const upsList = [];

    const walk = (p) => {
      protos++;
      const lvs = p.locvars || [];
      if (lvs.length > maxLocVars) maxLocVars = lvs.length;
      const peak = peakActiveLocals(lvs);
      if (peak > maxLoc) maxLoc = peak;
      for (let i = 0; i < lvs.length; i++) {
        if (luaStr(lvs[i].varname) === "_ENV") envLocVars++;
      }
      let uv51 = 0;
      const ups = p.upvalues || [];
      for (let i = 0; i < ups.length; i++) {
        if (luaStr(ups[i].name) !== "_ENV") uv51++;
      }
      if (uv51 > maxUps) maxUps = uv51;
      upsList.push(uv51);
      const stk = p.maxstacksize | 0;
      if (stk > maxStack) maxStack = stk;
      const subs = p.p || [];
      for (let i = 0; i < subs.length; i++) walk(subs[i]);
    };
    walk(cl.p);
    lua.lua_pop(L, 1);
    results[item.name] = {
      compile_ok: true,
      error: null,
      maxLoc,
      maxLocVars,
      maxUps,
      maxStack,
      envLocVars,
      protos,
      upsList,
    };
  }
} finally {
  lua.lua_close(L);
}

process.stdout.write(JSON.stringify({ ok: true, results }));
"""


class MinifierError(Exception):
    """Base error raised by the Lua 5.1 minifier or packager."""


class LuaSyntaxError(MinifierError):
    """Raised when Lua 5.1 lexing or parsing fails."""


class MinifierIsomorphismError(MinifierError):
    """Raised when the emitted Lua fails the mandatory 1-to-1 binding-graph proof."""


# =============================================================================
# 1. Exact Lua 5.1 Lexer
# =============================================================================

@dataclass(frozen=True)
class Token:
    kind: str  # "KW", "IDENT", "NUMBER", "STRING", "OP"
    text: str
    line: int
    col: int
    end_line: int = 0

    def __post_init__(self) -> None:
        if self.end_line == 0:
            object.__setattr__(self, "end_line", self.line)


def _is_ascii_alpha(ch: str) -> bool:
    return ("a" <= ch <= "z") or ("A" <= ch <= "Z")


def _is_ascii_digit(ch: str) -> bool:
    return "0" <= ch <= "9"


def _is_ascii_alnum(ch: str) -> bool:
    return _is_ascii_alpha(ch) or _is_ascii_digit(ch)


def _decode_simple_lua_string(raw: str) -> str | None:
    """Decode a Lua string literal without numeric/ambiguous escapes; None if uncertain."""
    if not raw:
        return None
    if raw[0] == "[":
        m = LONG_BRACKET_RE.match(raw)
        if not m:
            return None
        closer = "]" + m.group(1) + "]"
        if not raw.endswith(closer):
            return None
        body = raw[m.end():len(raw) - len(closer)]
        if body.startswith("\n"):
            body = body[1:]
        return body
    if raw[0] in ('"', "'") and len(raw) >= 2 and raw[-1] == raw[0]:
        inner = raw[1:-1]
        if "\\" not in inner:
            return inner
        esc_map = {
            "a": "\a", "b": "\b", "f": "\f", "n": "\n",
            "r": "\r", "t": "\t", "v": "\v", "\\": "\\",
            '"': '"', "'": "'", "\n": "\n",
        }
        out: list[str] = []
        i = 0
        n = len(inner)
        while i < n:
            if inner[i] == "\\":
                if i + 1 >= n:
                    return None
                nxt = inner[i + 1]
                if nxt in esc_map:
                    out.append(esc_map[nxt])
                    i += 2
                else:
                    return None
            else:
                out.append(inner[i])
                i += 1
        return "".join(out)
    return None


def normalize_lf(text: str) -> str:
    """Normalize CRLF and stray CR to LF and strip leading UTF-8 BOM."""
    if text.startswith("\ufeff"):
        text = text[1:]
    return text.replace("\r\n", "\n").replace("\r", "\n")


def tokenize_lua51(src: str) -> list[Token]:
    """Exact Lua 5.1 tokenizer handling comments (incl. ---[[), long brackets, escapes, numbers."""
    src = normalize_lf(src)
    tokens: list[Token] = []
    n = len(src)
    i = 0
    line = 1
    line_start = 0

    # Optional Unix shebang on line 1
    if src.startswith("#"):
        nl = src.find("\n")
        if nl == -1:
            return tokens
        i = nl + 1
        line = 2
        line_start = i

    while i < n:
        ch = src[i]

        # Whitespace
        if ch in (" ", "\t", "\f", "\v", "\n"):
            if ch == "\n":
                line += 1
                line_start = i + 1
            i += 1
            continue

        col = i - line_start + 1

        # Comments: -- line comment OR --[=[...]=] long comment
        # CRITICAL: ---[[ has '-' at i+2 (NOT '['), so it is a LINE comment!
        if ch == "-" and i + 1 < n and src[i + 1] == "-":
            m = LONG_BRACKET_RE.match(src, i + 2)
            if m:
                closer = "]" + m.group(1) + "]"
                end = src.find(closer, m.end())
                if end == -1:
                    raise LuaSyntaxError(f"Unclosed long comment starting at line {line}:{col}")
                comment_body = src[i:end + len(closer)]
                nl_count = comment_body.count("\n")
                if nl_count:
                    line += nl_count
                    line_start = i + comment_body.rfind("\n") + 1
                i = end + len(closer)
            else:
                nl = src.find("\n", i + 2)
                if nl == -1:
                    i = n
                else:
                    i = nl + 1
                    line += 1
                    line_start = i
            continue

        # Long string literal [=[...]=]
        if ch == "[":
            m = LONG_BRACKET_RE.match(src, i)
            if m:
                closer = "]" + m.group(1) + "]"
                end = src.find(closer, m.end())
                if end == -1:
                    raise LuaSyntaxError(f"Unclosed long string starting at line {line}:{col}")
                start_line = line
                raw = src[i:end + len(closer)]
                nl_count = raw.count("\n")
                if nl_count:
                    line += nl_count
                    line_start = i + raw.rfind("\n") + 1
                tokens.append(Token("STRING", raw, start_line, col, line))
                i = end + len(closer)
                continue
            tokens.append(Token("OP", "[", line, col))
            i += 1
            continue

        # Short string literal '...' or "..."
        if ch in ('"', "'"):
            quote = ch
            start = i
            start_line = line
            i += 1
            closed = False
            while i < n:
                c = src[i]
                if c == "\\":
                    if i + 1 >= n:
                        raise LuaSyntaxError(f"Unclosed string escape at line {start_line}:{col}")
                    esc = src[i + 1]
                    if esc == "x" or esc == "z" or (esc == "u" and i + 2 < n and src[i + 2] == "{"):
                        raise LuaSyntaxError(
                            f"Lua 5.2+ string escape '\\{esc}' forbidden in Lua 5.1 at line {line}:{i - line_start + 1}"
                        )
                    if esc == "\n":
                        line += 1
                        line_start = i + 2
                    i += 2
                    continue
                if c == "\n":
                    raise LuaSyntaxError(f"Unclosed short string at line {start_line}:{col}")
                if c == quote:
                    i += 1
                    closed = True
                    break
                i += 1
            if not closed:
                raise LuaSyntaxError(f"Unclosed short string at line {start_line}:{col}")
            tokens.append(Token("STRING", src[start:i], start_line, col, line))
            continue

        # Identifiers and keywords (strictly ASCII per Lua 5.1)
        if _is_ascii_alpha(ch) or ch == "_":
            start = i
            i += 1
            while i < n and (_is_ascii_alnum(src[i]) or src[i] == "_"):
                i += 1
            word = src[start:i]
            kind = "KW" if word in LUA51_KEYWORDS else "IDENT"
            tokens.append(Token(kind, word, line, col))
            continue

        # Numbers (Lua 5.1 hex integer, decimal, float, decimal exponent, leading-dot float .5)
        if _is_ascii_digit(ch) or (ch == "." and i + 1 < n and _is_ascii_digit(src[i + 1])):
            start = i
            if ch == "0" and i + 1 < n and src[i + 1] in ("x", "X"):
                i += 2
                hex_digits = 0
                while i < n and src[i] in "0123456789abcdefABCDEF":
                    i += 1
                    hex_digits += 1
                # Reject Lua 5.2+ hex floats (0x1.8, 0x.8, 0x1., 0x1p2/0x1P-2) and empty 0x, while allowing Lua 5.1 '0x10.."b"'
                if i < n and src[i] == "." and not (i + 1 < n and src[i + 1] == "."):
                    raise LuaSyntaxError(
                        f"Lua 5.2+ hexadecimal float literal forbidden in Lua 5.1 at line {line}:{col}"
                    )
                if hex_digits == 0:
                    raise LuaSyntaxError(f"Malformed hex number at line {line}:{col}")
                if i < n and src[i] in ("p", "P"):
                    raise LuaSyntaxError(
                        f"Lua 5.2+ hexadecimal float exponent forbidden in Lua 5.1 at line {line}:{col}"
                    )
            else:
                while i < n and _is_ascii_digit(src[i]):
                    i += 1
                if i < n and src[i] == ".":
                    # Only consume '.' if NOT '..'
                    if not (i + 1 < n and src[i + 1] == "."):
                        i += 1
                        while i < n and _is_ascii_digit(src[i]):
                            i += 1
                if i < n and src[i] in ("e", "E"):
                    i += 1
                    if i < n and src[i] in ("+", "-"):
                        i += 1
                    exp_digits = 0
                    while i < n and _is_ascii_digit(src[i]):
                        i += 1
                        exp_digits += 1
                    if exp_digits == 0:
                        raise LuaSyntaxError(f"Malformed exponent at line {line}:{col}")
            tokens.append(Token("NUMBER", src[start:i], line, col))
            continue

        # Multi-character operators & punctuation
        if ch == ".":
            if src.startswith("...", i):
                tokens.append(Token("OP", "...", line, col))
                i += 3
            elif src.startswith("..", i):
                tokens.append(Token("OP", "..", line, col))
                i += 2
            else:
                tokens.append(Token("OP", ".", line, col))
                i += 1
            continue

        two = src[i:i + 2]
        if two in ("==", "~=", "<=", ">="):
            tokens.append(Token("OP", two, line, col))
            i += 2
            continue

        if ch in "+-*/%^#<>=(){}[];:,":
            tokens.append(Token("OP", ch, line, col))
            i += 1
            continue

        raise LuaSyntaxError(f"Unexpected character {ch!r} at line {line}:{col}")

    return tokens


# =============================================================================
# 2. Exact Lua 5.1 Parser & Lexical Scope Analyzer
# =============================================================================

@dataclass
class Binding:
    id: int
    orig_name: str
    decl_tok_idx: int  # -1 for implicit colon 'self'
    func_id: int
    scope_id: int
    is_implicit_self: bool = False
    pinned: bool = False
    ref_tok_indices: list[int] = field(default_factory=list)


@dataclass
class StringRef:
    tok_idx: int
    raw_text: str
    func_id: int
    is_bare_arg: bool
    func_ancestors: tuple[int, ...] = ()


@dataclass
class BoolRef:
    tok_idx: int
    kw: str
    func_id: int
    func_ancestors: tuple[int, ...] = ()


@dataclass
class NumRef:
    tok_idx: int
    raw_text: str
    func_id: int
    func_ancestors: tuple[int, ...] = ()


@dataclass
class StdlibRef:
    start_idx: int
    end_idx: int  # exclusive
    canon_name: str
    func_id: int
    func_ancestors: tuple[int, ...] = ()


@dataclass
class OsMemberRef:
    """A read of `OS.<Name>` (dot access, never colon) through a local OS binding."""
    start_idx: int
    end_idx: int  # exclusive (OS . Name)
    name: str
    binding_id: int
    func_ancestors: tuple[int, ...] = ()


@dataclass
class LocalStat:
    """A plain `local n1, n2 = e1, e2` statement (never `local function`)."""
    start_idx: int  # 'local' keyword
    end_idx: int  # exclusive, after the last name/expression (excludes any ';')
    name_idxs: list[int]
    eq_idx: int  # -1 when uninitialized
    expr_spans: list[tuple[int, int]]
    last_multret: bool  # last expression is a call or '...'


@dataclass
class LocalFuncStat:
    """A `local function name(...) ... end` statement."""
    local_idx: int
    func_kw_idx: int
    name_idx: int
    end_idx: int  # exclusive, after 'end'
    name: str
    binding_id: int
    scope_id: int


@dataclass
class AnalysisResult:
    tokens: list[Token]
    bindings: list[Binding]
    # token_idx -> ("DECL", bid) | ("REF", bid) | ("GLOBAL", name) | ("FIELD", name)
    token_roles: dict[int, tuple[str, int | str]]
    interference: dict[int, set[int]]
    forbidden_names: dict[int, set[str]]
    statement_lparen_guards: set[int]
    elidable_semis: set[int]
    table_trailing_seps: set[int]
    catalog_close_braces: set[int]
    bare_call_parens: list[tuple[int, int]]
    protected_string_tokens: set[int]
    string_refs: list[StringRef]
    stdlib_refs: list[StdlibRef]
    bool_refs: list[BoolRef] = field(default_factory=list)
    num_refs: list[NumRef] = field(default_factory=list)
    mutated_stdlib_roots: set[str] = field(default_factory=set)
    mutated_stdlib_members: set[str] = field(default_factory=set)
    all_stdlib_mutated: bool = False
    func_count: int = 0
    os_member_refs: list[OsMemberRef] = field(default_factory=list)
    # name -> list of enclosing non-chunk function chains of every write to OS.<name>
    os_written_names: dict[str, list[tuple[int, ...]]] = field(default_factory=dict)
    # name -> list of (func_ancestors, is_unconditional) for direct OS.<name> writes
    os_write_uncond: dict[str, list[bool]] = field(default_factory=dict)
    os_alias_written_names: set[str] = field(default_factory=set)
    other_table_written_fields: set[str] = field(default_factory=set)
    rawset_written_keys: set[str] = field(default_factory=set)
    os_colon_names: set[str] = field(default_factory=set)
    os_dynamic_write: bool = False
    chunk_has_os_guard: bool = False
    assigned_binding_ids: set[int] = field(default_factory=set)
    iife_func_ids: set[int] = field(default_factory=set)
    # Per block: ordered list of (start_idx, end_idx_excl, semi_idx or -1, LocalStat | None)
    block_stats: list[list[tuple[int, int, int, LocalStat | None]]] = field(default_factory=list)
    # Per block: ordered list of (stat_index_in_block, LocalFuncStat)
    block_local_funcs: list[list[tuple[int, LocalFuncStat]]] = field(default_factory=list)
    scope_decl_name_counts: dict[tuple[int, str], int] = field(default_factory=dict)


BINOP_PREC: dict[str, tuple[int, int]] = {
    "or": (1, 1),
    "and": (2, 2),
    "<": (3, 3),
    ">": (3, 3),
    "<=": (3, 3),
    ">=": (3, 3),
    "~=": (3, 3),
    "==": (3, 3),
    "..": (4, 3),  # right-associative
    "+": (5, 5),
    "-": (5, 5),
    "*": (6, 6),
    "/": (6, 6),
    "%": (6, 6),
    "^": (10, 9),  # right-associative, higher than unary (8)
}
UNOP_PREC = 8
BLOCK_FOLLOW = frozenset({"end", "else", "elseif", "until"})


class Lua51Analyzer:
    """Exact Lua 5.1 recursive-descent parser + lexical scope & interference analyzer."""

    def __init__(self, tokens: list[Token], is_places_file: bool = False) -> None:
        self.tokens = tokens
        self.n = len(tokens)
        self.pos = 0
        self.is_places_file = is_places_file

        self.bindings: list[Binding] = []
        self.token_roles: dict[int, tuple[str, int | str]] = {}
        self.interference: dict[int, set[int]] = defaultdict(set)
        self.forbidden_names: dict[int, set[str]] = defaultdict(set)

        self.statement_lparen_guards: set[int] = set()
        self.elidable_semis: set[int] = set()
        self.table_trailing_seps: set[int] = set()
        self.catalog_close_braces: set[int] = set()
        self.bare_call_parens: list[tuple[int, int]] = []
        self.protected_string_tokens: set[int] = set()
        self.string_refs: list[StringRef] = []
        self.stdlib_refs: list[StdlibRef] = []
        self.bool_refs: list[BoolRef] = []
        self.num_refs: list[NumRef] = []
        self.mutated_stdlib_roots: set[str] = set()
        self.mutated_stdlib_members: set[str] = set()
        self.all_stdlib_mutated: bool = False
        self.os_member_refs: list[OsMemberRef] = []
        self.os_written_names: dict[str, list[tuple[int, ...]]] = defaultdict(list)
        self.os_write_uncond: dict[str, list[bool]] = defaultdict(list)
        self.os_alias_written_names: set[str] = set()
        self.other_table_written_fields: set[str] = set()
        self.rawset_written_keys: set[str] = set()
        self.os_colon_names: set[str] = set()
        self.os_dynamic_write: bool = False
        self.chunk_has_os_guard: bool = False
        self.assigned_binding_ids: set[int] = set()
        self.iife_func_ids: set[int] = set()
        self.block_stats: list[list[tuple[int, int, int, LocalStat | None]]] = []
        self.block_local_funcs: list[list[tuple[int, LocalFuncStat]]] = []
        self.scope_decl_name_counts: dict[tuple[int, str], int] = defaultdict(int)
        self._last_funcexpr: tuple[int, int, int] | None = None  # (start, end_excl, func_id)

        # Scope stack: list of (scope_id, func_id, list[Binding])
        self._next_scope_id = 0
        self._next_func_id = 0
        self._scopes: list[tuple[int, int, list[Binding]]] = []
        self._func_stack: list[int] = []
        self._in_catalog_depth = 0
        self._in_raw_global_depth = 0
        self._in_os_version_depth = 0
        self._conditional_depth = 0
        self._os_binding_ids: set[int] = set()
        self._addon_os_bid: int | None = None
        self._rawset_binding_ids: set[int] = set()
        self._last_local_stat: LocalStat | None = None
        self._last_local_func: LocalFuncStat | None = None

    def _cur(self) -> Token | None:
        return self.tokens[self.pos] if self.pos < self.n else None

    def _peek(self, offset: int = 1) -> Token | None:
        idx = self.pos + offset
        return self.tokens[idx] if 0 <= idx < self.n else None

    def _at_text(self, text: str) -> bool:
        return self.pos < self.n and self.tokens[self.pos].text == text

    def _at_kind(self, kind: str) -> bool:
        return self.pos < self.n and self.tokens[self.pos].kind == kind

    def _expect_text(self, text: str) -> int:
        tok = self._cur()
        if tok is None or tok.text != text:
            got = f"{tok.text!r} at {tok.line}:{tok.col}" if tok else "EOF"
            raise LuaSyntaxError(f"Expected {text!r}, got {got}")
        idx = self.pos
        self.pos += 1
        return idx

    def _expect_ident(self) -> int:
        tok = self._cur()
        if tok is None or tok.kind != "IDENT":
            got = f"{tok.text!r} at {tok.line}:{tok.col}" if tok else "EOF"
            raise LuaSyntaxError(f"Expected identifier, got {got}")
        idx = self.pos
        self.pos += 1
        return idx

    def _push_scope(self, new_func: bool = False) -> int:
        if new_func:
            fid = self._next_func_id
            self._next_func_id += 1
            self._func_stack.append(fid)
        else:
            fid = self._func_stack[-1]
        sid = self._next_scope_id
        self._next_scope_id += 1
        self._scopes.append((sid, fid, []))
        return sid

    def _pop_scope(self, pop_func: bool = False) -> None:
        self._scopes.pop()
        if pop_func:
            self._func_stack.pop()

    def _cur_func_id(self) -> int:
        return self._func_stack[-1]

    def _cur_func_ancestors(self) -> tuple[int, ...]:
        """All enclosing non-chunk function IDs (for transitive Lua 5.1 upvalue accounting)."""
        return tuple(self._func_stack[1:])

    def _unwrap_parens(self, start: int, end: int) -> tuple[int, int]:
        """Strip balanced outer '(' ... ')' pairs around tokens[start:end]."""
        s, e = start, end
        while (
            e - s >= 2
            and self.tokens[s].text == "("
            and self.tokens[e - 1].text == ")"
        ):
            depth = 0
            wraps = True
            for k in range(s, e - 1):
                t_k = self.tokens[k].text
                if t_k == "(":
                    depth += 1
                elif t_k == ")":
                    depth -= 1
                    if depth == 0:
                        wraps = False
                        break
            if not wraps:
                break
            s += 1
            e -= 1
        return s, e

    def _extract_static_string_key(self, start: int, end: int) -> str | None:
        s, e = self._unwrap_parens(start, end)
        if e - s == 1 and self.tokens[s].kind == "STRING":
            return _decode_simple_lua_string(self.tokens[s].text)
        return None

    def _record_lhs_stdlib_mutation(
        self,
        base_is_global: bool,
        base_name: str | None,
        has_call: bool,
        lhs_chain: list[tuple[str, str | None]],
    ) -> None:
        if not base_is_global or has_call or base_name is None:
            return
        if base_name in STDLIB_ROOTS:
            if not lhs_chain:
                self.mutated_stdlib_roots.add(base_name)
            else:
                _, v1 = lhs_chain[0]
                if v1 is None:
                    self.mutated_stdlib_roots.add(base_name)
                elif len(lhs_chain) == 1:
                    cand = f"{base_name}.{v1}"
                    if cand in SAFE_STDLIB_MEMBERS:
                        self.mutated_stdlib_members.add(cand)
        elif base_name == "_G":
            if not lhs_chain:
                self.all_stdlib_mutated = True
            else:
                _, v1 = lhs_chain[0]
                if v1 is None:
                    self.all_stdlib_mutated = True
                elif v1 in STDLIB_ROOTS:
                    if len(lhs_chain) == 1:
                        self.mutated_stdlib_roots.add(v1)
                    else:
                        _, v2 = lhs_chain[1]
                        if v2 is None:
                            self.mutated_stdlib_roots.add(v1)
                        elif len(lhs_chain) == 2:
                            cand = f"{v1}.{v2}"
                            if cand in SAFE_STDLIB_MEMBERS:
                                self.mutated_stdlib_members.add(cand)

    def _record_rawset_stdlib_mutation(
        self,
        arg1_span: tuple[int, int],
        arg2_span: tuple[int, int],
    ) -> None:
        a1_s, a1_e = self._unwrap_parens(*arg1_span)
        a2_s, a2_e = self._unwrap_parens(*arg2_span)
        is_g_target = (
            a1_e - a1_s == 1
            and self.token_roles.get(a1_s) == ("GLOBAL", "_G")
        )
        # Track rawset(non-_G, key, val) for OS.<Method> hoisting soundness
        if not is_g_target:
            key_val = self._extract_static_string_key(a2_s, a2_e)
            if key_val is None:
                self.os_dynamic_write = True
            else:
                self.rawset_written_keys.add(key_val)

        if a1_e - a1_s != 1:
            return
        role = self.token_roles.get(a1_s)
        if role is None or role[0] != "GLOBAL":
            return
        target_name = str(role[1])

        if target_name == "_G":
            if a2_e - a2_s == 1 and self.tokens[a2_s].kind == "STRING":
                decoded = _decode_simple_lua_string(self.tokens[a2_s].text)
                if decoded is None:
                    self.all_stdlib_mutated = True
                elif decoded in STDLIB_ROOTS:
                    self.mutated_stdlib_roots.add(decoded)
            elif (
                a2_e - a2_s >= 2
                and self.tokens[a2_s].kind == "STRING"
                and self.tokens[a2_s + 1].text == ".."
            ):
                prefix = _decode_simple_lua_string(self.tokens[a2_s].text)
                if prefix is None:
                    self.all_stdlib_mutated = True
                else:
                    for root in STDLIB_ROOTS:
                        if root.startswith(prefix):
                            self.mutated_stdlib_roots.add(root)
            else:
                self.all_stdlib_mutated = True
        elif target_name in ("math", "string", "table"):
            if a2_e - a2_s == 1 and self.tokens[a2_s].kind == "STRING":
                decoded = _decode_simple_lua_string(self.tokens[a2_s].text)
                if decoded is None:
                    self.mutated_stdlib_roots.add(target_name)
                else:
                    cand = f"{target_name}.{decoded}"
                    if cand in SAFE_STDLIB_MEMBERS:
                        self.mutated_stdlib_members.add(cand)
            else:
                self.mutated_stdlib_roots.add(target_name)

    def _expr_is_os_alias(self, start: int, end: int) -> bool:
        s, e = self._unwrap_parens(start, end)
        if e - s == 1 and self.tokens[s].kind == "IDENT":
            role = self.token_roles.get(s)
            if role == ("GLOBAL", "OpenSummon"):
                return True
            if role is not None and role[0] == "REF" and int(role[1]) in self._os_binding_ids:
                return True
        if (
            e - s == 3
            and self.tokens[s].kind == "IDENT"
            and self.tokens[s + 1].text == "."
            and self.tokens[s + 2].kind == "IDENT"
            and self.token_roles.get(s) == ("GLOBAL", "_G")
            and self.tokens[s + 2].text == "OpenSummon"
        ):
            return True
        return False

    def _expr_is_rawset_alias(self, start: int, end: int) -> bool:
        s, e = self._unwrap_parens(start, end)
        if e - s == 1 and self.tokens[s].kind == "IDENT":
            role = self.token_roles.get(s)
            if role == ("GLOBAL", "rawset"):
                return True
            if role is not None and role[0] == "REF" and int(role[1]) in self._rawset_binding_ids:
                return True
        if (
            e - s == 3
            and self.tokens[s].kind == "IDENT"
            and self.tokens[s + 1].text == "."
            and self.tokens[s + 2].kind == "IDENT"
            and self.token_roles.get(s) == ("GLOBAL", "_G")
            and self.tokens[s + 2].text == "rawset"
        ):
            return True
        return False

    def _span_has_direct_os_ref(self, start: int, end: int) -> bool:
        """Return True iff tokens[start:end] references OS as a value (e.g. type(OS), not OS), not OS.Field."""
        for idx in range(start, end):
            role = self.token_roles.get(idx)
            if role is not None and role[0] == "REF" and int(role[1]) in self._os_binding_ids:
                nxt = self.tokens[idx + 1].text if idx + 1 < end else ""
                if nxt not in (".", ":", "["):
                    return True
        return False

    def _add_interference(self, b1: Binding, b2: Binding) -> None:
        if b1.id == b2.id:
            return
        self.interference[b1.id].add(b2.id)
        self.interference[b2.id].add(b1.id)
        if b1.pinned:
            self.forbidden_names[b2.id].add(b1.orig_name)
        if b2.pinned:
            self.forbidden_names[b1.id].add(b2.orig_name)

    def _declare_binding(
        self,
        name: str,
        tok_idx: int,
        is_implicit_self: bool = False,
    ) -> Binding:
        sid, fid, blist = self._scopes[-1]
        pinned = is_implicit_self or (name in PRESERVE_NAMES)
        b = Binding(
            id=len(self.bindings),
            orig_name=name,
            decl_tok_idx=tok_idx,
            func_id=fid,
            scope_id=sid,
            is_implicit_self=is_implicit_self,
            pinned=pinned,
        )
        self.bindings.append(b)
        blist.append(b)
        self.scope_decl_name_counts[(sid, name)] += 1
        if name == "OS" and not is_implicit_self:
            self._os_binding_ids.add(b.id)
        if tok_idx >= 0:
            self.token_roles[tok_idx] = ("DECL", b.id)
        return b

    def _declare_group(self, decls: list[tuple[str, int]], implicit_self: bool = False) -> list[Binding]:
        created: list[Binding] = []
        if implicit_self:
            created.append(self._declare_binding("self", -1, is_implicit_self=True))
        for name, tok_idx in decls:
            created.append(self._declare_binding(name, tok_idx, is_implicit_self=False))
        # Bindings in the same declaration group (local list / params / for list) pairwise interfere
        for i in range(len(created)):
            for j in range(i + 1, len(created)):
                self._add_interference(created[i], created[j])
        return created

    def _all_in_scope_bindings_newest_first(self) -> list[Binding]:
        out: list[Binding] = []
        for _, _, blist in reversed(self._scopes):
            for b in reversed(blist):
                out.append(b)
        return out

    def _resolve_ident(self, tok_idx: int) -> tuple[str, int | str]:
        name = self.tokens[tok_idx].text
        newest_first = self._all_in_scope_bindings_newest_first()
        for idx, b in enumerate(newest_first):
            if b.orig_name == name:
                # Every binding declared more recently/innerly than b is currently in scope here
                # and would shadow b if assigned the same name -> interference edge!
                for inner in newest_first[:idx]:
                    self._add_interference(inner, b)
                b.ref_tok_indices.append(tok_idx)
                role: tuple[str, int | str] = ("REF", b.id)
                self.token_roles[tok_idx] = role
                return role
        # Global reference: NO currently in-scope binding may be renamed to this global's name!
        for b in newest_first:
            self.forbidden_names[b.id].add(name)
        role = ("GLOBAL", name)
        self.token_roles[tok_idx] = role
        return role

    def _mark_field(self, tok_idx: int) -> None:
        self.token_roles[tok_idx] = ("FIELD", self.tokens[tok_idx].text)

    def _record_string(self, tok_idx: int, is_bare_arg: bool) -> None:
        if self._in_catalog_depth > 0 or self._in_raw_global_depth > 0 or self._in_os_version_depth > 0:
            self.protected_string_tokens.add(tok_idx)
            return
        self.string_refs.append(
            StringRef(
                tok_idx=tok_idx,
                raw_text=self.tokens[tok_idx].text,
                func_id=self._cur_func_id(),
                is_bare_arg=is_bare_arg,
                func_ancestors=self._cur_func_ancestors(),
            )
        )

    def parse_chunk(self) -> AnalysisResult:
        self._push_scope(new_func=True)
        self._parse_block(is_chunk=True)
        if self.pos < self.n:
            tok = self.tokens[self.pos]
            raise LuaSyntaxError(f"Unexpected token {tok.text!r} at {tok.line}:{tok.col}")
        self._pop_scope(pop_func=True)
        return AnalysisResult(
            tokens=self.tokens,
            bindings=self.bindings,
            token_roles=self.token_roles,
            interference=dict(self.interference),
            forbidden_names=dict(self.forbidden_names),
            statement_lparen_guards=self.statement_lparen_guards,
            elidable_semis=self.elidable_semis,
            table_trailing_seps=self.table_trailing_seps,
            catalog_close_braces=self.catalog_close_braces,
            bare_call_parens=self.bare_call_parens,
            protected_string_tokens=self.protected_string_tokens,
            string_refs=self.string_refs,
            stdlib_refs=self.stdlib_refs,
            bool_refs=self.bool_refs,
            num_refs=self.num_refs,
            mutated_stdlib_roots=self.mutated_stdlib_roots,
            mutated_stdlib_members=self.mutated_stdlib_members,
            all_stdlib_mutated=self.all_stdlib_mutated,
            func_count=self._next_func_id,
            os_member_refs=self.os_member_refs,
            os_written_names=dict(self.os_written_names),
            os_write_uncond=dict(self.os_write_uncond),
            os_alias_written_names=self.os_alias_written_names,
            other_table_written_fields=self.other_table_written_fields,
            rawset_written_keys=self.rawset_written_keys,
            os_colon_names=self.os_colon_names,
            os_dynamic_write=self.os_dynamic_write,
            chunk_has_os_guard=self.chunk_has_os_guard,
            assigned_binding_ids=self.assigned_binding_ids,
            iife_func_ids=self.iife_func_ids,
            block_stats=self.block_stats,
            block_local_funcs=self.block_local_funcs,
            scope_decl_name_counts=dict(self.scope_decl_name_counts),
        )

    def _parse_block(self, is_chunk: bool = False) -> None:
        stat_count = 0
        stats: list[tuple[int, int, int, LocalStat | None]] = []
        lfuncs: list[tuple[int, LocalFuncStat]] = []
        self.block_stats.append(stats)
        self.block_local_funcs.append(lfuncs)
        while self.pos < self.n:
            tok = self.tokens[self.pos]
            if not is_chunk and tok.kind == "KW" and tok.text in BLOCK_FOLLOW:
                break
            # Stray extra semicolon (Lua 5.2+ empty statement) -> elide safely
            if tok.text == ";":
                self.elidable_semis.add(self.pos)
                self.pos += 1
                continue

            # If this statement starts with '(' and follows a prior statement in the same block,
            # Lua 5.1 REQUIRES ';' before '(' to prevent ambiguous-syntax error!
            if stat_count > 0 and tok.text == "(":
                self.statement_lparen_guards.add(self.pos)

            stat_start = self.pos
            self._last_local_stat = None
            self._last_local_func = None
            is_last = self._parse_stat()
            local_info = self._last_local_stat
            local_func = self._last_local_func
            self._last_local_stat = None
            self._last_local_func = None
            stat_end = self.pos
            stat_idx = len(stats)
            stat_count += 1
            semi_pos = -1

            # Optional statement-terminating ';'
            if self._at_text(";"):
                semi_idx = self.pos
                semi_pos = semi_idx
                prev_tok = self.tokens[semi_idx - 1] if semi_idx > 0 else None
                next_tok = self._peek(1)
                keep_semi = False
                # Never elide ';' before '(', '{', string literal, or right after return/break
                if prev_tok is not None and prev_tok.kind == "KW" and prev_tok.text in ("return", "break"):
                    keep_semi = True
                if next_tok is not None and (
                    next_tok.text in ("(", "{") or next_tok.kind == "STRING"
                ):
                    keep_semi = True
                if not keep_semi:
                    self.elidable_semis.add(semi_idx)
                self.pos += 1

            stats.append((stat_start, stat_end, semi_pos, local_info))
            if local_func is not None:
                lfuncs.append((stat_idx, local_func))

            if is_last:
                # Consume any trailing stray semicolons after laststat before block end
                while self._at_text(";"):
                    self.elidable_semis.add(self.pos)
                    self.pos += 1
                break

    def _parse_stat(self) -> bool:
        """Parse one statement. Returns True iff it was a laststat (return/break)."""
        tok = self.tokens[self.pos]
        if tok.kind == "KW":
            kw = tok.text
            if kw == "local":
                self._parse_local_stat()
                return False
            if kw == "function":
                self._parse_function_stat()
                return False
            if kw == "if":
                self._parse_if_stat()
                return False
            if kw == "while":
                self._parse_while_stat()
                return False
            if kw == "do":
                self._expect_text("do")
                self._push_scope()
                self._parse_block()
                self._expect_text("end")
                self._pop_scope()
                return False
            if kw == "repeat":
                self._parse_repeat_stat()
                return False
            if kw == "for":
                self._parse_for_stat()
                return False
            if kw == "return":
                self._parse_return_stat()
                return True
            if kw == "break":
                self._expect_text("break")
                return True
            raise LuaSyntaxError(f"Unexpected keyword {kw!r} at {tok.line}:{tok.col}")

        # Assignment (varlist = explist) or functioncall
        self._parse_expr_stat()
        return False

    def _parse_local_stat(self) -> None:
        local_idx = self._expect_text("local")
        if self._at_text("function"):
            func_kw_idx = self._expect_text("function")
            name_idx = self._expect_ident()
            name = self.tokens[name_idx].text
            # Recursive binding: f enters current scope BEFORE its own parameters/body!
            created = self._declare_group([(name, name_idx)])
            b = created[0]
            self._parse_funcbody(implicit_self=False)
            self._last_local_func = LocalFuncStat(
                local_idx=local_idx,
                func_kw_idx=func_kw_idx,
                name_idx=name_idx,
                end_idx=self.pos,
                name=name,
                binding_id=b.id,
                scope_id=b.scope_id,
            )
            return

        decls: list[tuple[str, int]] = []
        first_idx = self._expect_ident()
        decls.append((self.tokens[first_idx].text, first_idx))
        while self._at_text(","):
            self.pos += 1
            idx = self._expect_ident()
            decls.append((self.tokens[idx].text, idx))

        # CRITICAL Lua 5.1 rule: parse RHS explist BEFORE declaring LHS locals!
        eq_idx = -1
        expr_spans: list[tuple[int, int]] = []
        last_multret = False
        mergeable = True
        if self._at_text("="):
            eq_idx = self.pos
            self.pos += 1
            is_catalog = (
                len(decls) == 1
                and decls[0][0] == "CATALOG"
                and self._at_text("{")
            )
            if is_catalog:
                mergeable = False
                self._in_catalog_depth += 1
                try:
                    close_idx = self._parse_table_constructor()
                    self.catalog_close_braces.add(close_idx)
                finally:
                    self._in_catalog_depth -= 1
                # Handle any remaining comma-separated RHS expressions if present
                while self._at_text(","):
                    self.pos += 1
                    self._parse_exp()
            else:
                while True:
                    e_start = self.pos
                    last_multret = bool(self._parse_exp())
                    expr_spans.append((e_start, self.pos))
                    if not self._at_text(","):
                        break
                    self.pos += 1

        created = self._declare_group(decls)
        # Track 2nd chunk vararg binding (`local _, ns = ...`) regardless of identifier name
        if (
            self._cur_func_id() == 0
            and len(created) >= 2
            and len(expr_spans) == 1
            and expr_spans[0][1] - expr_spans[0][0] == 1
            and self.tokens[expr_spans[0][0]].text == "..."
        ):
            self._os_binding_ids.add(created[1].id)
            if self._addon_os_bid is None:
                self._addon_os_bid = created[1].id
        # Track simple local aliases of OS / _G.OpenSummon and rawset / _G.rawset
        for d_idx, (es, ee) in enumerate(expr_spans):
            if d_idx >= len(created):
                break
            if self._expr_is_os_alias(es, ee):
                self._os_binding_ids.add(created[d_idx].id)
            if self._expr_is_rawset_alias(es, ee):
                self._rawset_binding_ids.add(created[d_idx].id)

        if mergeable:
            self._last_local_stat = LocalStat(
                start_idx=local_idx,
                end_idx=self.pos,
                name_idxs=[idx for _, idx in decls],
                eq_idx=eq_idx,
                expr_spans=expr_spans,
                last_multret=last_multret,
            )

    def _parse_function_stat(self) -> None:
        self._expect_text("function")
        base_idx = self._expect_ident()
        base_role = self._resolve_ident(base_idx)
        base_name = self.tokens[base_idx].text
        lhs_chain: list[tuple[str, str | None]] = []
        while self._at_text("."):
            self.pos += 1
            fld = self._expect_ident()
            self._mark_field(fld)
            lhs_chain.append(("dot", self.tokens[fld].text))
        has_colon = False
        if self._at_text(":"):
            has_colon = True
            self.pos += 1
            meth = self._expect_ident()
            self._mark_field(meth)
            lhs_chain.append(("dot", self.tokens[meth].text))
        self._record_lhs_stdlib_mutation(
            base_is_global=(base_role[0] == "GLOBAL"),
            base_name=base_name,
            has_call=False,
            lhs_chain=lhs_chain,
        )
        is_direct_os_write = (
            base_role[0] == "REF"
            and base_name == "OS"
            and (self._addon_os_bid is None or int(base_role[1]) == self._addon_os_bid)
            and len(lhs_chain) == 1
        )
        if is_direct_os_write:
            fname = str(lhs_chain[0][1])
            self.os_written_names[fname].append(self._cur_func_ancestors())
            self.os_write_uncond[fname].append(self._conditional_depth == 0)
        elif lhs_chain:
            last_k = lhs_chain[-1][1]
            if last_k is not None:
                self.other_table_written_fields.add(last_k)
                if (
                    (base_role[0] == "REF" and int(base_role[1]) in self._os_binding_ids and len(lhs_chain) == 1)
                    or (base_role == ("GLOBAL", "OpenSummon") and len(lhs_chain) == 1)
                    or (base_role == ("GLOBAL", "_G") and len(lhs_chain) == 2 and lhs_chain[0][1] == "OpenSummon")
                ):
                    self.os_alias_written_names.add(last_k)
        self._parse_funcbody(implicit_self=has_colon)

    def _parse_funcbody(self, implicit_self: bool) -> None:
        self._expect_text("(")
        params: list[tuple[str, int]] = []
        if not self._at_text(")"):
            if self._at_text("..."):
                self.pos += 1
            else:
                idx = self._expect_ident()
                params.append((self.tokens[idx].text, idx))
                while self._at_text(","):
                    self.pos += 1
                    if self._at_text("..."):
                        self.pos += 1
                        break
                    idx = self._expect_ident()
                    params.append((self.tokens[idx].text, idx))
        self._expect_text(")")

        self._push_scope(new_func=True)
        self._declare_group(params, implicit_self=implicit_self)
        self._parse_block()
        self._expect_text("end")
        self._pop_scope(pop_func=True)

    def _parse_if_stat(self) -> None:
        at_chunk = self._cur_func_id() == 0
        self._expect_text("if")
        cond_start = self.pos
        self._parse_exp()
        if at_chunk and self._span_has_direct_os_ref(cond_start, self.pos):
            self.chunk_has_os_guard = True
        self._expect_text("then")
        self._conditional_depth += 1
        try:
            self._push_scope()
            self._parse_block()
            self._pop_scope()
            while self._at_text("elseif"):
                self.pos += 1
                ec_start = self.pos
                self._parse_exp()
                if at_chunk and self._span_has_direct_os_ref(ec_start, self.pos):
                    self.chunk_has_os_guard = True
                self._expect_text("then")
                self._push_scope()
                self._parse_block()
                self._pop_scope()
            if self._at_text("else"):
                self.pos += 1
                self._push_scope()
                self._parse_block()
                self._pop_scope()
            self._expect_text("end")
        finally:
            self._conditional_depth -= 1

    def _parse_while_stat(self) -> None:
        self._expect_text("while")
        self._parse_exp()
        self._expect_text("do")
        self._conditional_depth += 1
        try:
            self._push_scope()
            self._parse_block()
            self._expect_text("end")
            self._pop_scope()
        finally:
            self._conditional_depth -= 1

    def _parse_repeat_stat(self) -> None:
        self._expect_text("repeat")
        self._conditional_depth += 1
        try:
            self._push_scope()
            self._parse_block()
            self._expect_text("until")
            # CRITICAL Lua 5.1 rule: locals declared inside repeat body ARE in scope in until cond!
            self._parse_exp()
            self._pop_scope()
        finally:
            self._conditional_depth -= 1

    def _parse_for_stat(self) -> None:
        self._expect_text("for")
        first_idx = self._expect_ident()
        first_name = self.tokens[first_idx].text
        if self._at_text("="):
            # Numeric for: evaluate bounds in OUTER scope, then bind loop var in body scope
            self.pos += 1
            self._parse_exp()
            self._expect_text(",")
            self._parse_exp()
            if self._at_text(","):
                self.pos += 1
                self._parse_exp()
            self._expect_text("do")
            self._conditional_depth += 1
            try:
                self._push_scope()
                self._declare_group([(first_name, first_idx)])
                self._parse_block()
                self._expect_text("end")
                self._pop_scope()
            finally:
                self._conditional_depth -= 1
        else:
            # Generic for: evaluate explist in OUTER scope, then bind vars in body scope
            decls: list[tuple[str, int]] = [(first_name, first_idx)]
            while self._at_text(","):
                self.pos += 1
                idx = self._expect_ident()
                decls.append((self.tokens[idx].text, idx))
            self._expect_text("in")
            self._parse_explist()
            self._expect_text("do")
            self._conditional_depth += 1
            try:
                self._push_scope()
                self._declare_group(decls)
                self._parse_block()
                self._expect_text("end")
                self._pop_scope()
            finally:
                self._conditional_depth -= 1

    def _parse_return_stat(self) -> None:
        self._expect_text("return")
        if self._cur_func_id() == 0 and self._conditional_depth > 0:
            self.chunk_has_os_guard = True
        tok = self._cur()
        if tok is None:
            return
        if tok.text == ";" or (tok.kind == "KW" and tok.text in BLOCK_FOLLOW):
            return
        self._parse_explist()

    def _parse_expr_stat(self) -> None:
        lhs_list: list[tuple[int, int, dict]] = []
        start = self.pos
        info = self._parse_prefixexp(allow_stdlib_record=False)
        lhs_list.append((start, self.pos, info))

        if self._at_text(",") or self._at_text("="):
            # Assignment statement: varlist = explist (every LHS must be a valid var!)
            if not info["is_var"]:
                tok = self.tokens[start]
                raise LuaSyntaxError(
                    f"Invalid assignment target starting at {tok.line}:{tok.col}"
                )
            while self._at_text(","):
                self.pos += 1
                s2 = self.pos
                info2 = self._parse_prefixexp(allow_stdlib_record=False)
                if not info2["is_var"]:
                    tok = self.tokens[s2]
                    raise LuaSyntaxError(
                        f"Invalid assignment target starting at {tok.line}:{tok.col}"
                    )
                lhs_list.append((s2, self.pos, info2))
            self._expect_text("=")

            for _, _, lhs_info in lhs_list:
                self._record_lhs_stdlib_mutation(
                    base_is_global=lhs_info["base_is_global"],
                    base_name=lhs_info["base_name"],
                    has_call=lhs_info["has_call"],
                    lhs_chain=lhs_info["lhs_chain"],
                )
                lhs_chain = lhs_info["lhs_chain"]
                has_call = lhs_info["has_call"]
                if lhs_info["base_bid"] is not None and not lhs_chain and not has_call:
                    self.assigned_binding_ids.add(int(lhs_info["base_bid"]))
                is_direct_os_def = (
                    lhs_info["is_direct_os_ident"]
                    and not has_call
                    and (self._addon_os_bid is None or lhs_info["base_bid"] == self._addon_os_bid)
                    and len(lhs_chain) == 1
                )
                is_g_opensummon = (
                    lhs_info["base_is_global"]
                    and lhs_info["base_name"] == "_G"
                    and not has_call
                    and len(lhs_chain) == 2
                    and lhs_chain[0][1] == "OpenSummon"
                )
                if is_direct_os_def:
                    key = lhs_chain[0][1]
                    if key is None:
                        self.os_dynamic_write = True
                    else:
                        self.os_written_names[str(key)].append(self._cur_func_ancestors())
                        self.os_write_uncond[str(key)].append(self._conditional_depth == 0)
                elif (lhs_info["is_os_write_base"] and not has_call and len(lhs_chain) == 1) or is_g_opensummon:
                    key = lhs_chain[-1][1]
                    if key is None:
                        self.os_dynamic_write = True
                    else:
                        self.os_alias_written_names.add(str(key))
                        self.other_table_written_fields.add(str(key))
                elif lhs_chain:
                    last_key = lhs_chain[-1][1]
                    if last_key is not None:
                        self.other_table_written_fields.add(str(last_key))

            # Protect OS.VERSION = "..." (including parenthesized/compound RHS) from Pass 2b/3
            is_os_version_rhs_indices = {
                idx for idx, (_, _, lhs_info) in enumerate(lhs_list) if lhs_info["dotted_name"] == "OS.VERSION"
            }
            rhs_spans: list[tuple[int, int]] = []
            rhs_idx = 0
            while True:
                r_start = self.pos
                in_os_ver = rhs_idx in is_os_version_rhs_indices
                if in_os_ver:
                    self._in_os_version_depth += 1
                try:
                    self._parse_exp()
                finally:
                    if in_os_ver:
                        self._in_os_version_depth -= 1
                rhs_spans.append((r_start, self.pos))
                if not self._at_text(","):
                    break
                self.pos += 1
                rhs_idx += 1
            # Propagate alias tracking for `alias = OS` / `rs = rawset` assignments
            for idx_a, (_, _, lhs_info) in enumerate(lhs_list):
                if idx_a >= len(rhs_spans):
                    break
                if lhs_info["base_bid"] is not None and not lhs_info["lhs_chain"] and not lhs_info["has_call"]:
                    es, ee = rhs_spans[idx_a]
                    if self._expr_is_os_alias(es, ee):
                        self._os_binding_ids.add(int(lhs_info["base_bid"]))
                    if self._expr_is_rawset_alias(es, ee):
                        self._rawset_binding_ids.add(int(lhs_info["base_bid"]))
        else:
            # Non-assignment expression statement MUST be a function call in Lua 5.1!
            if not info["is_call"]:
                tok = self.tokens[start]
                raise LuaSyntaxError(
                    f"Syntax error: expression statement is not a function call or assignment at {tok.line}:{tok.col}"
                )

    def _parse_explist(self) -> int:
        count = 1
        self._parse_exp()
        while self._at_text(","):
            self.pos += 1
            self._parse_exp()
            count += 1
        return count

    def _parse_binop_tail(self, min_prec: int = 1) -> bool:
        """Parse trailing binary operators with precedence >= min_prec; return True if any consumed."""
        consumed = False
        while self.pos < self.n:
            op_tok = self.tokens[self.pos]
            if op_tok.text not in BINOP_PREC:
                break
            left_p, right_p = BINOP_PREC[op_tok.text]
            if left_p < min_prec:
                break
            consumed = True
            self.pos += 1
            is_short_circuit = op_tok.text in ("and", "or")
            if is_short_circuit:
                self._conditional_depth += 1
            try:
                self._parse_exp(right_p)
            finally:
                if is_short_circuit:
                    self._conditional_depth -= 1
        return consumed

    def _parse_exp(self, min_prec: int = 1) -> bool:
        """Parse an expression; return True iff it is a bare multi-value call or '...'."""
        tok = self._cur()
        if tok is None:
            raise LuaSyntaxError("Unexpected EOF in expression")

        multret = False
        if tok.text in ("-", "not", "#"):
            self.pos += 1
            self._parse_exp(UNOP_PREC)
        else:
            multret = bool(self._parse_simple_exp())

        if self._parse_binop_tail(min_prec):
            multret = False
        return multret

    def _parse_simple_exp(self) -> bool:
        tok = self._cur()
        if tok is None:
            raise LuaSyntaxError("Unexpected EOF in simple expression")
        if tok.kind == "NUMBER":
            if self._in_catalog_depth == 0 and self._in_raw_global_depth == 0:
                self.num_refs.append(
                    NumRef(
                        tok_idx=self.pos,
                        raw_text=tok.text,
                        func_id=self._cur_func_id(),
                        func_ancestors=self._cur_func_ancestors(),
                    )
                )
            self.pos += 1
            return False
        if tok.kind == "STRING":
            self._record_string(self.pos, is_bare_arg=False)
            self.pos += 1
            return False
        if tok.kind == "KW" and tok.text in ("nil", "true", "false"):
            self.bool_refs.append(
                BoolRef(
                    tok_idx=self.pos,
                    kw=tok.text,
                    func_id=self._cur_func_id(),
                    func_ancestors=self._cur_func_ancestors(),
                )
            )
            self.pos += 1
            return False
        if tok.text == "...":
            self.pos += 1
            return True
        if tok.kind == "KW" and tok.text == "function":
            f_start = self.pos
            fid = self._next_func_id
            self.pos += 1
            self._parse_funcbody(implicit_self=False)
            self._last_funcexpr = (f_start, self.pos, fid)
            return False
        if tok.text == "{":
            self._parse_table_constructor()
            return False
        info = self._parse_prefixexp(allow_stdlib_record=True)
        if info["stdlib_candidate"] is not None:
            self.stdlib_refs.append(info["stdlib_candidate"])
        if info["os_pending"] is not None:
            self.os_member_refs.append(info["os_pending"])
        return bool(info["is_call"])

    def _parse_prefixexp(self, allow_stdlib_record: bool) -> dict:
        tok = self._cur()
        if tok is None:
            raise LuaSyntaxError("Unexpected EOF in prefixexp")

        base_start = self.pos
        base_is_global = False
        base_name: str | None = None
        last_ident_name: str | None = None
        dotted_parts: list[str] | None = None
        stdlib_candidate: StdlibRef | None = None
        lhs_chain: list[tuple[str, str | None]] = []
        has_call = False
        last_suffix_kind = ""
        base_bid: int | None = None
        os_pending: OsMemberRef | None = None
        os_bracket_pending: tuple[bool, str | None] | None = None
        is_direct_os_ident = False
        is_os_write_base = False
        pending_iife: int | None = None

        if tok.text == "(":
            lp_idx = self.pos
            self.pos += 1
            fid_before = self._next_func_id
            self._last_funcexpr = None
            self._parse_exp()
            rp_idx = self._expect_text(")")
            last_suffix_kind = "paren"
            if (
                self._last_funcexpr == (lp_idx + 1, rp_idx, fid_before)
                and self._conditional_depth == 0
                and all(fid in self.iife_func_ids for fid in self._cur_func_ancestors())
            ):
                pending_iife = fid_before
            # Preserve callee identity & OS/rawset alias identity across parens: (P), ((load)), (OS), (rawset)
            in_s, in_e = self._unwrap_parens(lp_idx + 1, rp_idx)
            if in_e > in_s:
                if self._expr_is_os_alias(in_s, in_e):
                    is_os_write_base = True
                if self._expr_is_rawset_alias(in_s, in_e):
                    last_ident_name = "rawset"
                else:
                    inner = self.tokens[in_s:in_e]
                    if len(inner) == 1 and inner[0].kind == "IDENT":
                        last_ident_name = inner[0].text
                    elif (
                        len(inner) >= 3
                        and len(inner) % 2 == 1
                        and all(
                            (inner[k].kind == "IDENT" if k % 2 == 0 else inner[k].text == ".")
                            for k in range(len(inner))
                        )
                    ):
                        last_ident_name = inner[-1].text
        elif tok.kind == "IDENT":
            role = self._resolve_ident(self.pos)
            base_name = tok.text
            last_ident_name = tok.text
            base_is_global = role[0] == "GLOBAL"
            if role[0] == "REF":
                base_bid = int(role[1])
                is_direct_os_ident = base_name == "OS"
                is_os_write_base = base_bid in self._os_binding_ids
                if base_bid in self._rawset_binding_ids:
                    last_ident_name = "rawset"
            elif role == ("GLOBAL", "OpenSummon"):
                is_os_write_base = True
            dotted_parts = [tok.text]
            last_suffix_kind = "ident"
            self.pos += 1
            if base_is_global and base_name in SAFE_STDLIB_GLOBALS:
                stdlib_candidate = StdlibRef(
                    start_idx=base_start,
                    end_idx=self.pos,
                    canon_name=base_name,
                    func_id=self._cur_func_id(),
                    func_ancestors=self._cur_func_ancestors(),
                )
        else:
            raise LuaSyntaxError(f"Unexpected token {tok.text!r} at {tok.line}:{tok.col}")

        # Parse suffix chain: .field | [exp] | :method args | args
        saw_suffix = False
        while self.pos < self.n:
            cur = self.tokens[self.pos]
            prev = self.tokens[self.pos - 1]

            if cur.text in (".", "[", ":", "(", "{") or cur.kind == "STRING":
                # Any further suffix proves a pending OS.<Name> is read (never the assignment target)
                if os_pending is not None:
                    self.os_member_refs.append(os_pending)
                    os_pending = None
                os_bracket_pending = None
                if pending_iife is not None:
                    if cur.text in ("(", "{") or cur.kind == "STRING":
                        self.iife_func_ids.add(pending_iife)
                    pending_iife = None

            if cur.text == ".":
                self.pos += 1
                fld_idx = self._expect_ident()
                self._mark_field(fld_idx)
                fld_name = self.tokens[fld_idx].text
                last_ident_name = fld_name
                if not saw_suffix and is_direct_os_ident and base_bid is not None:
                    os_pending = OsMemberRef(
                        start_idx=base_start,
                        end_idx=self.pos,
                        name=fld_name,
                        binding_id=base_bid,
                        func_ancestors=self._cur_func_ancestors(),
                    )
                if dotted_parts is not None:
                    dotted_parts.append(fld_name)
                if not has_call:
                    lhs_chain.append(("dot", fld_name))
                if not saw_suffix and base_is_global and base_name is not None:
                    member = f"{base_name}.{fld_name}"
                    if member in SAFE_STDLIB_MEMBERS:
                        stdlib_candidate = StdlibRef(
                            start_idx=base_start,
                            end_idx=self.pos,
                            canon_name=member,
                            func_id=self._cur_func_id(),
                            func_ancestors=self._cur_func_ancestors(),
                        )
                    else:
                        stdlib_candidate = None
                else:
                    stdlib_candidate = None
                saw_suffix = True
                last_suffix_kind = "index"
                continue

            if cur.text == "[":
                stdlib_candidate = None
                dotted_parts = None
                last_ident_name = None
                self.pos += 1
                key_start = self.pos
                self._parse_exp()
                key_end = self.pos
                self._expect_text("]")
                if not saw_suffix and is_os_write_base:
                    os_bracket_pending = (True, self._extract_static_string_key(key_start, key_end))
                if not has_call:
                    lhs_chain.append(("bracket", self._extract_static_string_key(key_start, key_end)))
                saw_suffix = True
                last_suffix_kind = "index"
                continue

            if cur.text == ":":
                # Colon call: do NOT hoist the receiver as a stdlib function!
                stdlib_candidate = None
                dotted_parts = None
                self.pos += 1
                meth_idx = self._expect_ident()
                self._mark_field(meth_idx)
                callee_name = self.tokens[meth_idx].text
                if not saw_suffix and is_os_write_base:
                    self.os_colon_names.add(callee_name)
                last_ident_name = None
                self._parse_funcargs(callee_name=callee_name, is_raw_global_call=False)
                saw_suffix = True
                has_call = True
                last_suffix_kind = "call"
                continue

            # Function call args: '(' (MUST be on same line as prev.end_line in Lua 5.1!), '{', or STRING
            if cur.text == "(":
                # Exact Lua 5.1 lparser.c rule: newline before '(' after a prefixexp is a syntax error!
                if cur.line != prev.end_line:
                    raise LuaSyntaxError(
                        f"Ambiguous syntax (function call x new statement) near '(' at {cur.line}:{cur.col}"
                    )
                # Call suffix proves stdlib_candidate is called (read), including statement-level calls!
                if stdlib_candidate is not None:
                    self.stdlib_refs.append(stdlib_candidate)
                    stdlib_candidate = None
                is_raw_g = last_ident_name in ("rawget", "rawset")
                self._parse_funcargs(callee_name=last_ident_name, is_raw_global_call=is_raw_g)
                dotted_parts = None
                last_ident_name = None
                saw_suffix = True
                has_call = True
                last_suffix_kind = "call"
                continue

            if cur.text == "{" or cur.kind == "STRING":
                if stdlib_candidate is not None:
                    self.stdlib_refs.append(stdlib_candidate)
                    stdlib_candidate = None
                self._parse_funcargs(callee_name=last_ident_name, is_raw_global_call=False)
                dotted_parts = None
                last_ident_name = None
                saw_suffix = True
                has_call = True
                last_suffix_kind = "call"
                continue

            break

        return {
            "dotted_name": ".".join(dotted_parts) if dotted_parts is not None else None,
            "stdlib_candidate": stdlib_candidate if allow_stdlib_record else None,
            "is_var": last_suffix_kind in ("ident", "index"),
            "is_call": last_suffix_kind == "call",
            "base_is_global": base_is_global,
            "base_name": base_name,
            "has_call": has_call,
            "lhs_chain": lhs_chain,
            "base_bid": base_bid,
            "os_pending": os_pending,
            "os_bracket_pending": os_bracket_pending,
            "is_direct_os_ident": is_direct_os_ident,
            "is_os_write_base": is_os_write_base,
        }

    def _parse_funcargs(self, callee_name: str | None, is_raw_global_call: bool) -> None:
        tok = self._cur()
        if tok is None:
            raise LuaSyntaxError("Expected function arguments, got EOF")
        if tok.text == "(":
            lparen_idx = self.pos
            self.pos += 1
            entered_raw_g = False
            if is_raw_global_call:
                # Check if first arg mentions _G (e.g. rawget(_G, ...) or _G.rawget((_G), ...))
                scan = self.pos
                while scan < self.n and self.tokens[scan].text == "(":
                    scan += 1
                if scan < self.n and self.tokens[scan].text == "_G":
                    self._in_raw_global_depth += 1
                    entered_raw_g = True
            arg_spans: list[tuple[int, int]] = []
            try:
                arg_count = 0
                single_table_close: int | None = None
                if not self._at_text(")"):
                    if self._at_text("{"):
                        a1_start = self.pos
                        single_table_close = self._parse_table_constructor()
                        # Check if the table is followed by an operator (e.g. {} or x)
                        if self._parse_binop_tail():
                            single_table_close = None
                        arg_spans.append((a1_start, self.pos))
                        while self._at_text(","):
                            single_table_close = None
                            self.pos += 1
                            ai_start = self.pos
                            self._parse_exp()
                            arg_spans.append((ai_start, self.pos))
                        arg_count = len(arg_spans)
                    else:
                        while True:
                            ai_start = self.pos
                            self._parse_exp()
                            arg_spans.append((ai_start, self.pos))
                            if not self._at_text(","):
                                break
                            self.pos += 1
                        arg_count = len(arg_spans)
                rparen_idx = self._expect_text(")")
            finally:
                if entered_raw_g:
                    self._in_raw_global_depth -= 1

            if callee_name == "rawset" and len(arg_spans) >= 2:
                self._record_rawset_stdlib_mutation(arg_spans[0], arg_spans[1])

            # Check if safe for Pass 5 bare-call paren strip: f("x") -> f"x" / f({...}) -> f{...}
            if (
                arg_count == 1
                and self._in_catalog_depth == 0
                and callee_name not in NO_BARE_CALL_CALLEES
                and not (self.is_places_file and callee_name == "P")
            ):
                is_single_string = (
                    rparen_idx == lparen_idx + 2
                    and self.tokens[lparen_idx + 1].kind == "STRING"
                )
                is_single_table = (
                    single_table_close is not None
                    and single_table_close == rparen_idx - 1
                )
                if is_single_string or is_single_table:
                    self.bare_call_parens.append((lparen_idx, rparen_idx))
            return

        if tok.text == "{":
            self._parse_table_constructor()
            return

        if tok.kind == "STRING":
            self._record_string(self.pos, is_bare_arg=True)
            self.pos += 1
            return

        raise LuaSyntaxError(f"Expected function arguments at {tok.line}:{tok.col}, got {tok.text!r}")

    def _parse_table_constructor(self) -> int:
        self._expect_text("{")
        while not self._at_text("}"):
            tok = self._cur()
            if tok is None:
                raise LuaSyntaxError("Unclosed table constructor")
            if tok.text == "[":
                self.pos += 1
                self._parse_exp()
                self._expect_text("]")
                self._expect_text("=")
                self._parse_exp()
            elif tok.kind == "IDENT" and self._peek(1) is not None and self._peek(1).text == "=":
                self._mark_field(self.pos)
                self.pos += 1
                self._expect_text("=")
                self._parse_exp()
            else:
                self._parse_exp()

            if self._at_text(",") or self._at_text(";"):
                sep_idx = self.pos
                self.pos += 1
                if self._at_text("}"):
                    # Trailing table separator right before '}' -> safe to strip!
                    self.table_trailing_seps.add(sep_idx)
                    break
            else:
                break
        return self._expect_text("}")


def analyze_lua51(tokens: list[Token], is_places_file: bool = False) -> AnalysisResult:
    return Lua51Analyzer(tokens, is_places_file=is_places_file).parse_chunk()


# =============================================================================
# 3. Token Serialization, Number Normalization & Isomorphism Proof
# =============================================================================

_ZERO_NUM_RE = re.compile(
    r"^(?:0[xX]0+(?:\.0*)?(?:[pP][+-]?\d+)?|(?:0+(?:\.0*)?|\.0+)(?:[eE][+-]?\d+)?)$"
)
_LEADING_ZERO_FLOAT_RE = re.compile(r"^0\.(\d+)$")
_DECIMAL_FLOAT_RE = re.compile(r"^([1-9]\d*)\.(\d+)$")
_HEX_INT_RE = re.compile(r"^0[xX]([0-9a-fA-F]+)$")


def normalize_number_literal(text: str) -> str:
    """Lossless number normalization preserving Lua 5.1 double & Lua 5.3 int/float parity.

    Strictly skips all zero-valued / 0* zero literals for SetAlpha(0) safety.
    """
    if _ZERO_NUM_RE.match(text):
        return text

    # Leading-zero non-zero decimal float: 0.50 -> .5, 0.62 -> .62 (stays float in Lua 5.3)
    m = _LEADING_ZERO_FLOAT_RE.match(text)
    if m:
        frac = m.group(1).rstrip("0")
        if frac:
            return "." + frac
        return text

    # Non-zero decimal float with trailing fraction zeros: 1.50 -> 1.5 (never strips all decimals!)
    m = _DECIMAL_FLOAT_RE.match(text)
    if m:
        whole, frac = m.group(1), m.group(2)
        stripped = frac.rstrip("0")
        if stripped and len(stripped) < len(frac):
            return f"{whole}.{stripped}"
        return text

    # Hex integer -> shorter decimal integer (bounded to 0 < val <= 0x7FFFFFFF
    # for Lua 5.1 32-bit strtoul and Lua 5.3 int/float parity)
    m = _HEX_INT_RE.match(text)
    if m:
        val = int(m.group(1), 16)
        if 0 < val <= 0x7FFFFFFF:
            dec = str(val)
            if len(dec) < len(text):
                return dec

    return text


def _is_word_like(kind: str) -> bool:
    return kind in ("KW", "IDENT", "NUMBER")


def needs_space(prev_kind: str, prev_text: str, curr_kind: str, curr_text: str) -> bool:
    """Return True iff omitting whitespace between prev and curr would alter Lua 5.1 lexing."""
    # Word-like adjacent to word-like
    if _is_word_like(prev_kind) and _is_word_like(curr_kind):
        return True
    # Unary minus separation: NEVER emit '--' (comment opener!)
    if prev_text == "-" and curr_text == "-":
        return True
    # Number followed by '.', '..', '...' (1..x would lex as 1. followed by .x!)
    if prev_kind == "NUMBER" and curr_text.startswith("."):
        return True
    # '.', '..', or '...' followed by '.', '..', '...', or leading-dot number (.5)
    if prev_text in (".", "..", "...") and curr_text.startswith("."):
        return True
    # '[' followed by '[' or '=' (e.g. t[ [[x]] ] would lex as long string [[[x]]]!)
    if prev_text == "[" and (curr_text.startswith("[") or curr_text.startswith("=")):
        return True
    # Guard against forming two-char operators or Lua 5.2/5.3 operators (::, //, <<, >>, ==, ~=, <=, >=)
    if prev_text in ("=", "~", "<", ">") and curr_text == "=":
        return True
    if prev_text == ":" and curr_text == ":":
        return True
    if prev_text == "/" and curr_text == "/":
        return True
    if prev_text == "<" and curr_text == "<":
        return True
    if prev_text == ">" and curr_text == ">":
        return True
    return False


def emit_token_stream(
    tokens: list[Token],
    drop_indices: set[int] | None = None,
    replace_text: dict[int, str] | None = None,
    replace_kind: dict[int, str] | None = None,
    lparen_guards: set[int] | None = None,
    newline_before: set[int] | None = None,
    normalize_numbers: bool = False,
    insert_before: dict[int, str] | None = None,
) -> str:
    """Emit a lossless single-line (LF-only, column-0 CATALOG '}') Lua 5.1 token stream.

    insert_before maps a token index to raw Lua text (e.g. a hoisted `local` declaration)
    emitted immediately before that token with exact lexical spacing.
    """
    drop = drop_indices or set()
    repl = replace_text or {}
    rkind = replace_kind or {}
    guards = lparen_guards or set()
    nl_before = newline_before or set()
    inserts = insert_before or {}

    out: list[str] = []
    prev_kind: str | None = None
    prev_text: str | None = None

    for idx, tok in enumerate(tokens):
        if idx in inserts:
            ins_text = inserts[idx]
            ins_toks = tokenize_lua51(ins_text)
            if ins_toks:
                if prev_kind is not None and prev_text is not None and needs_space(
                    prev_kind, prev_text, ins_toks[0].kind, ins_toks[0].text
                ):
                    out.append(" ")
                out.append(ins_text)
                prev_kind = ins_toks[-1].kind
                prev_text = ins_toks[-1].text

        if idx in drop:
            continue

        if idx in repl:
            text = repl[idx]
            if text.startswith("(") and text.endswith(")"):
                open_kind, open_text = "OP", "("
                close_kind, close_text = "OP", ")"
            elif "[" in text and text.endswith("]"):
                open_kind, open_text = "IDENT", text.split("[", 1)[0]
                close_kind, close_text = "OP", "]"
            else:
                k = rkind.get(idx, tok.kind)
                open_kind = close_kind = k
                open_text = close_text = text
        else:
            text = normalize_number_literal(tok.text) if (normalize_numbers and tok.kind == "NUMBER") else tok.text
            open_kind = close_kind = tok.kind
            open_text = close_text = text

        # Ensure ';' precedes any statement-leading '(' that follows another statement
        if idx in guards and prev_text != ";":
            out.append(";")
            prev_kind = "OP"
            prev_text = ";"

        if idx in nl_before:
            out.append("\n")
            prev_kind = None
            prev_text = None
        elif prev_kind is not None and prev_text is not None:
            if needs_space(prev_kind, prev_text, open_kind, open_text):
                out.append(" ")

        out.append(text)
        prev_kind = close_kind
        prev_text = close_text

    return "".join(out)


def prove_binding_isomorphism(
    orig_tokens: list[Token],
    orig_analysis: AnalysisResult,
    emitted_src: str,
    is_places_file: bool = False,
    inserted_semi_before: set[int] | None = None,
) -> None:
    """Mandatory 1-to-1 binding-graph isomorphism proof on re-lexed, re-scoped output.

    Aborts with MinifierIsomorphismError on ANY token, role, global, field, pinned-name,
    or binding-bijection mismatch.
    """
    if "\r" in emitted_src:
        raise MinifierIsomorphismError("Emitted Lua contains CR byte(s)")

    try:
        new_tokens = tokenize_lua51(emitted_src)
        new_analysis = analyze_lua51(new_tokens, is_places_file=is_places_file)
    except LuaSyntaxError as exc:
        raise MinifierIsomorphismError(f"Re-parse failed during isomorphism proof: {exc}") from exc

    extra_semis = inserted_semi_before or set()
    if len(new_tokens) != len(orig_tokens) + len(extra_semis):
        raise MinifierIsomorphismError(
            f"Token count mismatch: orig={len(orig_tokens)} (+{len(extra_semis)} guard ';') "
            f"vs emitted={len(new_tokens)}"
        )
    if len(new_analysis.bindings) != len(orig_analysis.bindings):
        raise MinifierIsomorphismError(
            f"Binding count mismatch: orig={len(orig_analysis.bindings)} vs emitted={len(new_analysis.bindings)}"
        )

    orig_to_new: dict[int, int] = {}
    new_to_orig: dict[int, int] = {}

    new_idx = 0
    for i, ot in enumerate(orig_tokens):
        if i in extra_semis:
            guard_tok = new_tokens[new_idx]
            if guard_tok.kind != "OP" or guard_tok.text != ";":
                raise MinifierIsomorphismError(
                    f"Expected guard ';' before orig token #{i}, got ({guard_tok.kind}, {guard_tok.text!r})"
                )
            new_idx += 1
        nt = new_tokens[new_idx]
        if ot.kind != nt.kind:
            raise MinifierIsomorphismError(
                f"Token #{i} kind mismatch: orig=({ot.kind},{ot.text!r}) vs new=({nt.kind},{nt.text!r})"
            )
        if ot.kind != "IDENT":
            if ot.text != nt.text:
                raise MinifierIsomorphismError(
                    f"Token #{i} non-IDENT text mismatch: orig={ot.text!r} vs new={nt.text!r}"
                )
            new_idx += 1
            continue

        orole = orig_analysis.token_roles.get(i)
        nrole = new_analysis.token_roles.get(new_idx)
        if orole is None or nrole is None or orole[0] != nrole[0]:
            raise MinifierIsomorphismError(
                f"Token #{i} ({ot.text!r}->{nt.text!r}) role mismatch: orig={orole} vs new={nrole}"
            )

        rtype = orole[0]
        if rtype in ("GLOBAL", "FIELD"):
            if orole[1] != nrole[1] or ot.text != nt.text:
                raise MinifierIsomorphismError(
                    f"Token #{i} {rtype} mutated: orig={ot.text!r} vs new={nt.text!r}"
                )
        else:
            obid = int(orole[1])
            nbid = int(nrole[1])
            ob = orig_analysis.bindings[obid]
            nb = new_analysis.bindings[nbid]
            if ob.is_implicit_self != nb.is_implicit_self:
                raise MinifierIsomorphismError(
                    f"Token #{i} implicit-self mismatch: orig={ob} vs new={nb}"
                )
            if ob.pinned and nt.text != ob.orig_name:
                raise MinifierIsomorphismError(
                    f"Token #{i} pinned binding {ob.orig_name!r} was renamed to {nt.text!r}"
                )
            prev_n = orig_to_new.get(obid)
            prev_o = new_to_orig.get(nbid)
            if prev_n is not None and prev_n != nbid:
                raise MinifierIsomorphismError(
                    f"Binding bijection broken at token #{i}: orig {obid} -> {prev_n} and {nbid}"
                )
            if prev_o is not None and prev_o != obid:
                raise MinifierIsomorphismError(
                    f"Reverse bijection broken at token #{i}: new {nbid} -> {prev_o} and {obid}"
                )
            orig_to_new[obid] = nbid
            new_to_orig[nbid] = obid
        new_idx += 1


# =============================================================================
# 4. Five-Pass Lossless Lua 5.1 Minifier
# =============================================================================

_IDENT_FIRST = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_"
_IDENT_REST = _IDENT_FIRST + "0123456789"


def _iter_candidate_names():
    """Yield shortest valid Lua 5.1 identifiers (1-char, 2-char, 3-char), skipping forbidden names."""
    for c1 in _IDENT_FIRST:
        if c1 not in FORBIDDEN_GENERATED_NAMES:
            yield c1
    for c1 in _IDENT_FIRST:
        for c2 in _IDENT_REST:
            name = c1 + c2
            if name not in FORBIDDEN_GENERATED_NAMES:
                yield name
    for c1 in _IDENT_FIRST:
        for c2 in _IDENT_REST:
            for c3 in _IDENT_REST:
                name = c1 + c2 + c3
                if name not in FORBIDDEN_GENERATED_NAMES:
                    yield name


def pass1_strip_and_punct(src: str, is_places_file: bool = False) -> str:
    """Pass 1: Exact Lua 5.1 comment/whitespace strip, ;( guard, safe ;/comma elision, number norm."""
    tokens = tokenize_lua51(src)
    analysis = analyze_lua51(tokens, is_places_file=is_places_file)
    drop = analysis.elidable_semis | analysis.table_trailing_seps
    emitted = emit_token_stream(
        tokens,
        drop_indices=drop,
        lparen_guards=analysis.statement_lparen_guards,
        newline_before=analysis.catalog_close_braces,
        normalize_numbers=True,
    )
    # Verify Pass 1 output re-parses cleanly
    _ = analyze_lua51(tokenize_lua51(emitted), is_places_file=is_places_file)
    return emitted


def pass2_alpha_rename(src: str, is_places_file: bool = False) -> str:
    """Pass 2: Interference-graph frequency-weighted alpha-renaming + mandatory isomorphism proof."""
    tokens = tokenize_lua51(src)
    analysis = analyze_lua51(tokens, is_places_file=is_places_file)

    # Frequency-weighted greedy graph coloring
    assigned: dict[int, str] = {}
    for b in analysis.bindings:
        if b.pinned:
            assigned[b.id] = b.orig_name

    # Sort non-pinned bindings by occurrence count descending (decl + refs)
    renamable = [b for b in analysis.bindings if not b.pinned]
    renamable.sort(key=lambda b: (-(1 + len(b.ref_tok_indices)), b.id))

    for b in renamable:
        blocked = set(analysis.forbidden_names.get(b.id, ()))
        for nb_id in analysis.interference.get(b.id, ()):
            nb_name = assigned.get(nb_id)
            if nb_name is not None:
                blocked.add(nb_name)
        chosen = None
        for cand in _iter_candidate_names():
            if cand not in blocked:
                chosen = cand
                break
        if chosen is None:
            raise MinifierError(f"Exhausted identifier candidates for binding {b.orig_name}")
        assigned[b.id] = chosen

    replace_text: dict[int, str] = {}
    for idx, role in analysis.token_roles.items():
        if role[0] in ("DECL", "REF"):
            bid = int(role[1])
            replace_text[idx] = assigned[bid]

    emitted = emit_token_stream(
        tokens,
        replace_text=replace_text,
        lparen_guards=analysis.statement_lparen_guards,
        newline_before=analysis.catalog_close_braces,
        normalize_numbers=False,
    )

    inserted_semi_before = {
        idx
        for idx in analysis.statement_lparen_guards
        if idx > 0 and tokens[idx - 1].text != ";"
    }

    # Mandatory 1-to-1 binding-graph isomorphism proof!
    prove_binding_isomorphism(
        tokens,
        analysis,
        emitted,
        is_places_file=is_places_file,
        inserted_semi_before=inserted_semi_before,
    )
    return emitted


def _fengari_within_rollback_limits(stats: dict | None) -> bool:
    if not stats or not stats.get("compile_ok"):
        return False
    return (
        stats["maxLoc"] <= ROLLBACK_MAX_LOC
        and stats["maxLocVars"] <= ROLLBACK_MAX_LOCVARS
        and stats["maxUps"] <= ROLLBACK_MAX_UV51
        and stats["maxStack"] <= ROLLBACK_MAX_STACK
        and stats["envLocVars"] == 0
    )


def _fengari_has_headroom(stats: dict | None) -> bool:
    if not stats or not stats.get("compile_ok"):
        return False
    return (
        stats["maxLoc"] <= HEADROOM_MAX_LOC
        and stats["maxLocVars"] <= HEADROOM_MAX_LOC
        and stats["maxUps"] <= HEADROOM_MAX_UPS
        and stats["envLocVars"] == 0
    )


def probe_fengari_batch(
    files: dict[str, str],
    fengari_dir: Path = FENGARI_DIR,
) -> dict[str, dict] | None:
    """Inspect Proto limits for a batch of Lua sources in one Node/Fengari invocation."""
    if not files:
        return {}
    if not fengari_dir.exists():
        return None
    payload = {
        "fengariPath": str(fengari_dir),
        "files": [{"name": name, "src": src} for name, src in files.items()],
    }
    try:
        proc = subprocess.run(
            ["node", "-e", FENGARI_PROBE_JS],
            input=json.dumps(payload),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
    except FileNotFoundError:
        return None
    if proc.returncode != 0:
        return None
    try:
        data = json.loads(proc.stdout)
        if data.get("ok") and isinstance(data.get("results"), dict):
            return data["results"]
    except json.JSONDecodeError:
        return None
    return None


def _verify_hoisted_bindings(candidate: str, expected_refs: dict[str, int]) -> None:
    """Verify every hoisted temp local re-parses with exact REF count and 0 leaked GLOBAL tokens."""
    toks = tokenize_lua51(candidate)
    ana = analyze_lua51(toks, is_places_file=False)
    by_name: dict[str, Binding] = {}
    for b in ana.bindings:
        if b.orig_name in expected_refs:
            by_name[b.orig_name] = b
    for name, exp_count in expected_refs.items():
        b = by_name.get(name)
        if b is None or len(b.ref_tok_indices) != exp_count:
            got = len(b.ref_tok_indices) if b is not None else -1
            raise MinifierError(
                f"Hoisted binding verification failed for {name}: expected {exp_count} refs, got {got}"
            )
    for role in ana.token_roles.values():
        if role[0] == "GLOBAL" and isinstance(role[1], str) and role[1] in expected_refs:
            raise MinifierError(f"Hoisted temp identifier leaked as GLOBAL: {role[1]!r}")


def _prove_mapped_isomorphism(
    orig_tokens: list[Token],
    orig_analysis: AnalysisResult,
    emitted_src: str,
    plan: list[tuple[int, str]],
    is_places_file: bool = False,
) -> None:
    """Prove a token-level rewrite (reorder/drop/fold) keeps every binding, global and field role.

    plan lists the intended emitted token sequence as (orig_token_idx or -1 for inserted, text).
    Extra ';' guard tokens are tolerated only immediately before a planned '('.
    """
    if "\r" in emitted_src:
        raise MinifierIsomorphismError("Emitted Lua contains CR byte(s)")
    try:
        new_tokens = tokenize_lua51(emitted_src)
        new_analysis = analyze_lua51(new_tokens, is_places_file=is_places_file)
    except LuaSyntaxError as exc:
        raise MinifierIsomorphismError(f"Re-parse failed during mapped isomorphism proof: {exc}") from exc
    if len(new_analysis.bindings) != len(orig_analysis.bindings):
        raise MinifierIsomorphismError(
            f"Binding count mismatch: orig={len(orig_analysis.bindings)} vs emitted={len(new_analysis.bindings)}"
        )

    orig_to_new: dict[int, int] = {}
    new_to_orig: dict[int, int] = {}
    k = 0
    for j, nt in enumerate(new_tokens):
        if k >= len(plan):
            raise MinifierIsomorphismError(f"Emitted token #{j} {nt.text!r} beyond planned sequence")
        oi, exp_text = plan[k]
        if nt.kind == "OP" and nt.text == ";" and exp_text == "(":
            continue  # statement-leading ';(' guard
        if nt.text != exp_text:
            raise MinifierIsomorphismError(
                f"Emitted token #{j} text mismatch: expected {exp_text!r}, got {nt.text!r}"
            )
        k += 1
        if oi < 0:
            if nt.kind != "OP" or nt.text != ",":
                raise MinifierIsomorphismError(f"Inserted token #{j} must be ',' (got {nt.text!r})")
            continue
        ot = orig_tokens[oi]
        if ot.kind != nt.kind:
            raise MinifierIsomorphismError(
                f"Token kind mismatch at emitted #{j}: orig=({ot.kind},{ot.text!r}) vs new=({nt.kind},{nt.text!r})"
            )
        if nt.kind != "IDENT":
            continue
        orole = orig_analysis.token_roles.get(oi)
        nrole = new_analysis.token_roles.get(j)
        if orole is None or nrole is None or orole[0] != nrole[0]:
            raise MinifierIsomorphismError(f"Role mismatch for {nt.text!r}: orig={orole} vs new={nrole}")
        if orole[0] in ("GLOBAL", "FIELD"):
            if orole[1] != nrole[1]:
                raise MinifierIsomorphismError(f"{orole[0]} mutated: {orole[1]!r} -> {nrole[1]!r}")
            continue
        obid = int(orole[1])
        nbid = int(nrole[1])
        ob = orig_analysis.bindings[obid]
        nb = new_analysis.bindings[nbid]
        if ob.is_implicit_self != nb.is_implicit_self or ob.orig_name != nb.orig_name:
            raise MinifierIsomorphismError(f"Binding identity mismatch: orig={ob} vs new={nb}")
        prev_n = orig_to_new.get(obid)
        prev_o = new_to_orig.get(nbid)
        if (prev_n is not None and prev_n != nbid) or (prev_o is not None and prev_o != obid):
            raise MinifierIsomorphismError(f"Binding bijection broken for {nt.text!r} (orig {obid} / new {nbid})")
        orig_to_new[obid] = nbid
        new_to_orig[nbid] = obid
    if k != len(plan):
        raise MinifierIsomorphismError(f"Emitted stream ended early: {k}/{len(plan)} planned tokens matched")


# -----------------------------------------------------------------------------
# Pass 2b: literal string-concat folding ("a" .. "b" -> "ab")
# -----------------------------------------------------------------------------

# A literal run is a concat operand only if no tighter-binding operator touches its ends
# (Lua 5.1: arithmetic/unary bind tighter than '..'; a trailing '..' would regroup the run
# with a non-literal operand and could change __concat metamethod order).
_CONCAT_TIGHTER_BEFORE = frozenset({"+", "-", "*", "/", "%", "^", "#", "not"})
_CONCAT_TIGHTER_AFTER = frozenset({"+", "-", "*", "/", "%", "^", ".."})


def _fold_string_literals(raws: list[str]) -> str | None:
    """Fold same-quoted simple Lua 5.1 string literals into one literal; None when unsafe."""
    if not raws:
        return None
    q = raws[0][:1]
    if q not in ('"', "'"):
        return None
    values: list[str] = []
    for raw in raws:
        if len(raw) < 2 or raw[0] != q or raw[-1] != q:
            return None
        val = _decode_simple_lua_string(raw)
        if val is None:
            return None
        values.append(val)
    folded = q + "".join(raw[1:-1] for raw in raws) + q
    # Byte-exact self-check: the folded literal must decode to the concatenated value
    if _decode_simple_lua_string(folded) != "".join(values):
        return None
    return folded


def pass2b_fold_string_concat(src: str, is_places_file: bool = False) -> str:
    """Pass 2b: fold adjacent constant string literals joined by '..' (strictly lossless)."""
    if is_places_file:
        return src
    tokens = tokenize_lua51(src)
    analysis = analyze_lua51(tokens, is_places_file=False)
    protected = analysis.protected_string_tokens
    eligible = {
        ref.tok_idx
        for ref in analysis.string_refs
        if not ref.is_bare_arg
        and ref.tok_idx not in protected
        and tokens[ref.tok_idx].line == tokens[ref.tok_idx].end_line
        and tokens[ref.tok_idx].text[:1] in ('"', "'")
    }
    n = len(tokens)
    drop: set[int] = set()
    repl: dict[int, str] = {}

    def is_op(tok: Token | None, ops: frozenset[str]) -> bool:
        return tok is not None and tok.kind in ("OP", "KW") and tok.text in ops

    i = 0
    while i < n:
        if (
            i in eligible
            and i + 2 < n
            and tokens[i + 1].kind == "OP"
            and tokens[i + 1].text == ".."
            and (i + 2) in eligible
        ):
            j = i + 2
            while (
                j + 2 < n
                and tokens[j + 1].kind == "OP"
                and tokens[j + 1].text == ".."
                and (j + 2) in eligible
            ):
                j += 2
            prev_tok = tokens[i - 1] if i > 0 else None
            next_tok = tokens[j + 1] if j + 1 < n else None
            if not is_op(prev_tok, _CONCAT_TIGHTER_BEFORE) and not is_op(next_tok, _CONCAT_TIGHTER_AFTER):
                folded = _fold_string_literals([tokens[k].text for k in range(i, j + 1, 2)])
                if folded is not None:
                    repl[i] = folded
                    drop.update(range(i + 1, j + 1))
            i = j + 1
            continue
        i += 1

    if not repl:
        return src

    emitted = emit_token_stream(
        tokens,
        drop_indices=drop,
        replace_text=repl,
        lparen_guards=analysis.statement_lparen_guards,
        newline_before=analysis.catalog_close_braces,
    )
    plan = [(idx, repl.get(idx, tok.text)) for idx, tok in enumerate(tokens) if idx not in drop]
    _prove_mapped_isomorphism(tokens, analysis, emitted, plan)
    return emitted


# -----------------------------------------------------------------------------
# Pass 2c: safe consecutive `local` merging
# -----------------------------------------------------------------------------

def _find_local_merge_groups(tokens: list[Token], analysis: AnalysisResult) -> list[list[LocalStat]]:
    """Group adjacent `local` statements whose merge is provably order- and value-preserving.

    Rules (Lua 5.1 evaluates the whole RHS list before binding any LHS name):
      * no initializer may reference a local declared earlier in the same group;
      * initialized statements merge only while every prior statement is balanced (#names == #exprs);
      * uninitialized statements may only trail, and never after a multi-value call/'...';
      * statements with more expressions than names, `local function`, CATALOG and
        preserved names (OS/CATALOG/P/hv/hc) are never merged.
    """
    roles = analysis.token_roles
    groups: list[list[LocalStat]] = []
    for stats in analysis.block_stats:
        cur: list[LocalStat] = []
        cur_bids: set[int] = set()
        cur_names = 0
        has_exprs = False
        can_add_init = False
        last_multret = False
        next_start = -1

        def flush() -> None:
            if len(cur) >= 2:
                groups.append(list(cur))

        for s_start, s_end, semi, info in stats:
            mergeable = (
                info is not None
                and len(info.expr_spans) <= len(info.name_idxs)
                and not any(tokens[t].text in PRESERVE_NAMES for t in info.name_idxs)
            )
            if not mergeable:
                flush()
                cur = []
                next_start = -1
                continue
            assert info is not None
            n_names = len(info.name_idxs)
            n_exprs = len(info.expr_spans)
            addable = False
            if cur and s_start == next_start and cur_names + n_names <= MERGE_LOCALS_MAX_NAMES:
                depends = False
                for a, b in info.expr_spans:
                    for t in range(a, b):
                        role = roles.get(t)
                        if role is not None and role[0] == "REF" and int(role[1]) in cur_bids:
                            depends = True
                            break
                    if depends:
                        break
                if not depends:
                    if n_exprs == 0:
                        addable = (not has_exprs) or (not last_multret)
                    else:
                        addable = has_exprs and can_add_init
            decl_bids = {int(roles[t][1]) for t in info.name_idxs if roles.get(t, ("",))[0] == "DECL"}
            if addable:
                cur.append(info)
                cur_bids |= decl_bids
                cur_names += n_names
                if n_exprs:
                    has_exprs = True
                    last_multret = info.last_multret
                    can_add_init = can_add_init and n_exprs == n_names
                else:
                    can_add_init = False
            else:
                flush()
                cur = [info]
                cur_bids = set(decl_bids)
                cur_names = n_names
                has_exprs = n_exprs > 0
                can_add_init = n_exprs > 0 and n_exprs == n_names
                last_multret = info.last_multret if n_exprs else False
            next_start = (semi + 1) if semi >= 0 else s_end
        flush()
    return groups


def pass2c_merge_locals(src: str, is_places_file: bool = False) -> str:
    """Pass 2c: merge adjacent non-dependent `local` statements into one (mapped isomorphism proof)."""
    if is_places_file:
        return src
    tokens = tokenize_lua51(src)
    analysis = analyze_lua51(tokens, is_places_file=False)
    groups = _find_local_merge_groups(tokens, analysis)
    if not groups:
        return src

    group_at = {g[0].start_idx: g for g in groups}
    plan: list[tuple[int, str]] = []
    n = len(tokens)
    i = 0
    while i < n:
        g = group_at.get(i)
        if g is None:
            plan.append((i, tokens[i].text))
            i += 1
            continue
        plan.append((g[0].start_idx, "local"))
        for k, st in enumerate(g):
            if k:
                plan.append((-1, ","))
            for t in range(st.name_idxs[0], st.name_idxs[-1] + 1):
                plan.append((t, tokens[t].text))
        inits = [st for st in g if st.expr_spans]
        if inits:
            plan.append((inits[0].eq_idx, "="))
            for k, st in enumerate(inits):
                if k:
                    plan.append((-1, ","))
                for t in range(st.expr_spans[0][0], st.expr_spans[-1][1]):
                    plan.append((t, tokens[t].text))
        i = g[-1].end_idx

    new_tokens: list[Token] = []
    old_to_new: dict[int, int] = {}
    for oi, text in plan:
        if oi >= 0:
            old_to_new[oi] = len(new_tokens)
            new_tokens.append(tokens[oi])
        else:
            anchor = new_tokens[-1]
            new_tokens.append(Token("OP", text, anchor.end_line, anchor.col))
    guards = {old_to_new[g] for g in analysis.statement_lparen_guards if g in old_to_new}
    nl_before = {old_to_new[c] for c in analysis.catalog_close_braces if c in old_to_new}
    emitted = emit_token_stream(new_tokens, lparen_guards=guards, newline_before=nl_before)
    _prove_mapped_isomorphism(tokens, analysis, emitted, plan)
    return emitted


# -----------------------------------------------------------------------------
# Pass 2d: forward-declare `local function` groups (`local a,b` + `a=function`)
# -----------------------------------------------------------------------------

def _find_fwd_decl_groups(
    tokens: list[Token],
    analysis: AnalysisResult,
    mode: str = "block",
) -> list[list[LocalFuncStat]]:
    """Collect safe `local function` forward-declaration groups per block.

    mode == 'block': groups block-scoped `local function` statements skipping duplicate block
    names, PRESERVE_NAMES, and any function whose name appears as a non-FIELD identifier
    between the group's first declaration and its own declaration. Singletons are included only
    when immediately preceded by a mergeable `LocalStat` (so pass2c merges them cleanly).
    mode == 'run': restricts groups to immediately adjacent `local function` statements.
    """
    if mode == "none":
        return []
    roles = analysis.token_roles
    counts = analysis.scope_decl_name_counts
    groups: list[list[LocalFuncStat]] = []

    for stats, lfuncs in zip(analysis.block_stats, analysis.block_local_funcs):
        eligible = [
            (si, lf)
            for si, lf in lfuncs
            if lf.name not in PRESERVE_NAMES and counts.get((lf.scope_id, lf.name), 0) == 1
        ]
        if not eligible:
            continue

        def can_merge_with_prior_local(si0: int, lf0: LocalFuncStat) -> bool:
            if si0 <= 0:
                return False
            _, prev_end, prev_semi, prev_info = stats[si0 - 1]
            if prev_info is None:
                return False
            if (prev_semi + 1 if prev_semi >= 0 else prev_end) != lf0.local_idx:
                return False
            if len(prev_info.expr_spans) > len(prev_info.name_idxs):
                return False
            if any(tokens[t].text in PRESERVE_NAMES for t in prev_info.name_idxs):
                return False
            if prev_info.expr_spans and prev_info.last_multret:
                return False
            if len(prev_info.name_idxs) + 1 > MERGE_LOCALS_MAX_NAMES:
                return False
            return True

        used = [False] * len(eligible)
        for i in range(len(eligible)):
            if used[i]:
                continue
            si0, lf0 = eligible[i]
            group: list[LocalFuncStat] = [lf0]
            group_indices = [i]
            last_si = si0
            t0 = lf0.local_idx

            for j in range(i + 1, len(eligible)):
                if used[j]:
                    continue
                if len(group) >= MERGE_LOCALS_MAX_NAMES:
                    break
                sij, lfj = eligible[j]
                if mode == "run" and sij != last_si + 1:
                    break
                # Skip if any non-FIELD token in [t0, lfj.local_idx) matches lfj.name
                has_pre_ref = False
                for k in range(t0, lfj.local_idx):
                    tk = tokens[k]
                    if tk.kind == "IDENT" and tk.text == lfj.name:
                        r = roles.get(k)
                        if r is None or r[0] != "FIELD":
                            has_pre_ref = True
                            break
                if has_pre_ref:
                    if mode == "run":
                        break
                    continue
                group.append(lfj)
                group_indices.append(j)
                last_si = sij

            if len(group) >= 2 or can_merge_with_prior_local(si0, lf0):
                groups.append(group)
                for idx_u in group_indices:
                    used[idx_u] = True
            else:
                used[i] = True

    return groups


def pass2d_fwd_decl_local_funcs(
    src: str,
    is_places_file: bool = False,
    mode: str = "block",
) -> str:
    """Forward-declare `local function` groups (`local a,b` + `a=function`) with binding proof."""
    if is_places_file or mode == "none":
        return src
    tokens = tokenize_lua51(src)
    analysis = analyze_lua51(tokens, is_places_file=False)
    groups = _find_fwd_decl_groups(tokens, analysis, mode=mode)
    if not groups:
        return src

    insert_before: dict[int, str] = {}
    drop_indices: set[int] = set()
    replace_text: dict[int, str] = {}
    replace_kind: dict[int, str] = {}
    hoisted_bids: dict[int, str] = {}

    for grp in groups:
        insert_before[grp[0].local_idx] = "local " + ",".join(lf.name for lf in grp)
        for lf in grp:
            drop_indices.add(lf.local_idx)
            replace_text[lf.func_kw_idx] = lf.name
            replace_kind[lf.func_kw_idx] = "IDENT"
            replace_text[lf.name_idx] = "=function"
            replace_kind[lf.name_idx] = "OP"
            hoisted_bids[lf.binding_id] = lf.name

    emitted = emit_token_stream(
        tokens,
        drop_indices=drop_indices,
        replace_text=replace_text,
        replace_kind=replace_kind,
        lparen_guards=analysis.statement_lparen_guards,
        newline_before=analysis.catalog_close_braces,
        insert_before=insert_before,
    )

    # Binding-graph proof: exact binding count, exact global/field multisets, and exact +1 LHS ref per hoisted func
    if "\r" in emitted:
        raise MinifierIsomorphismError("Emitted Lua contains CR byte(s) in pass2d")
    try:
        new_tokens = tokenize_lua51(emitted)
        new_analysis = analyze_lua51(new_tokens, is_places_file=False)
    except LuaSyntaxError as exc:
        raise MinifierIsomorphismError(f"Re-parse failed in pass2d: {exc}") from exc
    if len(new_analysis.bindings) != len(analysis.bindings):
        raise MinifierIsomorphismError(
            f"pass2d binding count mismatch: {len(analysis.bindings)} vs {len(new_analysis.bindings)}"
        )
    orig_globals = Counter(r[1] for r in analysis.token_roles.values() if r[0] == "GLOBAL")
    new_globals = Counter(r[1] for r in new_analysis.token_roles.values() if r[0] == "GLOBAL")
    if orig_globals != new_globals:
        raise MinifierIsomorphismError("pass2d altered GLOBAL reference counts")
    orig_fields = Counter(r[1] for r in analysis.token_roles.values() if r[0] == "FIELD")
    new_fields = Counter(r[1] for r in new_analysis.token_roles.values() if r[0] == "FIELD")
    if orig_fields != new_fields:
        raise MinifierIsomorphismError("pass2d altered FIELD token counts")
    orig_sig = Counter(
        (b.orig_name, b.is_implicit_self, len(b.ref_tok_indices) + (1 if b.id in hoisted_bids else 0))
        for b in analysis.bindings
    )
    new_sig = Counter(
        (b.orig_name, b.is_implicit_self, len(b.ref_tok_indices))
        for b in new_analysis.bindings
    )
    if orig_sig != new_sig:
        raise MinifierIsomorphismError("pass2d binding signature mismatch")
    return emitted


# -----------------------------------------------------------------------------
# Exact per-function Lua 5.1 upvalue accounting (Fengari Proto pre-order == parser func ids)
# -----------------------------------------------------------------------------

def _uv_capacity(
    analysis: AnalysisResult,
    stats: dict | None,
    uv_ceiling: int = ROLLBACK_MAX_UV51,
) -> dict[int, int]:
    """Remaining uv51 capacity per function id (exact when Fengari upsList matches the parse)."""
    lst = stats.get("upsList") if stats else None
    if isinstance(lst, list) and analysis.func_count > 0 and len(lst) == analysis.func_count:
        return {fid: max(0, uv_ceiling - int(u)) for fid, u in enumerate(lst)}
    max_ups = int(stats.get("maxUps", uv_ceiling)) if stats else uv_ceiling
    base = max(0, uv_ceiling - 3 - max_ups)
    return defaultdict(lambda: base)


class _UvTracker:
    """Tracks hoisted chunk locals captured as upvalues per enclosing function (transitively)."""

    def __init__(self, caps: dict[int, int]) -> None:
        self.caps = caps
        self.added: dict[int, set[str]] = defaultdict(set)

    def try_ref(self, var: str, chain: tuple[int, ...]) -> list[int] | None:
        need = [fid for fid in chain if var not in self.added[fid]]
        for fid in need:
            if len(self.added[fid]) + 1 > self.caps[fid]:
                return None
        for fid in need:
            self.added[fid].add(var)
        return need

    def take(self, var: str, refs: list, chain_of=lambda r: r.func_ancestors) -> tuple[list, list[int]]:
        accepted: list = []
        newly: list[int] = []
        for r in refs:
            got = self.try_ref(var, chain_of(r))
            if got is None:
                continue
            accepted.append(r)
            newly.extend(got)
        return accepted, newly

    def undo(self, var: str, fids: list[int]) -> None:
        for fid in fids:
            self.added[fid].discard(var)


def _decl_join(decl: str, body: str) -> str:
    sep = ""
    if body and decl and (_is_ascii_alnum(decl[-1]) or decl[-1] == "_") and (
        _is_ascii_alnum(body[0]) or body[0] == "_"
    ):
        sep = " "
    return decl + sep + body


def _pass3_mode(stats: dict | None) -> str | None:
    """'full' (bools/nil/locals/nums/table) within 170/45 headroom, 'table' (single _S table) above 45 uv."""
    if _fengari_has_headroom(stats):
        return "full"
    if (
        stats
        and stats.get("compile_ok")
        and stats["envLocVars"] == 0
        and stats["maxLoc"] <= HEADROOM_MAX_LOC
        and stats["maxLocVars"] < TABLE_POOL_MAX_LOCVARS
        and stats["maxUps"] <= ROLLBACK_MAX_UV51
    ):
        return "table"
    return None


def _build_pass3_candidate_with_count(
    src: str,
    headroom_stats: dict,
    max_candidates: int | None = None,
    allow_overflow: bool = True,
    table_only: bool = False,
) -> tuple[str | None, int]:
    """Build a Pass 3 string/number/bool/nil-pooled candidate and return (code, hoisted_local_count).

    table_only packs every profitable repeated string into ONE local table (1 local + at most
    1 upvalue per function) for files whose upvalue pressure blocks individual locals.
    """
    tokens = tokenize_lua51(src)
    analysis = analyze_lua51(tokens, is_places_file=False)

    loc_budget = max(0, ROLLBACK_MAX_LOC - 5 - max(headroom_stats["maxLoc"], headroom_stats["maxLocVars"]))
    if loc_budget <= 0:
        return None, 0
    tracker = _UvTracker(_uv_capacity(analysis, headroom_stats))

    # Group non-protected string occurrences by exact raw literal text
    by_lit: dict[str, list[StringRef]] = defaultdict(list)
    for ref in analysis.string_refs:
        if ref.tok_idx in analysis.protected_string_tokens:
            continue
        by_lit[ref.raw_text].append(ref)

    # Group non-zero repeated numeric constants (never pool 0* for SetAlpha(0) & audit safety)
    by_num: dict[str, list[NumRef]] = defaultdict(list)
    for nref in analysis.num_refs:
        if len(nref.raw_text) >= 3 and not _ZERO_NUM_RE.match(nref.raw_text):
            by_num[nref.raw_text].append(nref)

    existing_idents = {t.text for t in tokens if t.kind == "IDENT"}
    temp_counter = 0

    def next_temp(prefix: str) -> str:
        nonlocal temp_counter
        while f"{prefix}{temp_counter}" in existing_idents:
            temp_counter += 1
        name = f"{prefix}{temp_counter}"
        existing_idents.add(name)
        temp_counter += 1
        return name

    decl_names: list[str] = []
    decl_exprs: list[str] = []
    nil_name: str | None = None
    replace_text: dict[int, str] = {}
    replace_kind: dict[int, str] = {}
    expected_refs: dict[str, int] = {}
    used_locs = 0

    def can_add_local() -> bool:
        return used_locs < loc_budget and (max_candidates is None or used_locs < max_candidates)

    def bare_penalty(refs: list[StringRef]) -> int:
        return sum(2 for r in refs if r.is_bare_arg)

    def replace_string_refs(refs: list[StringRef], expr: str) -> None:
        for r in refs:
            if r.is_bare_arg:
                replace_text[r.tok_idx] = f"({expr})"
            else:
                replace_text[r.tok_idx] = expr
                if "[" not in expr:
                    replace_kind[r.tok_idx] = "IDENT"

    leftover_strings: list[tuple[str, list[StringRef]]] = []
    if not table_only:
        # 1. Keyword pooling: false/true (>= 8 B net) and safe nil (uninitialized local, gated at 170/45)
        kw_refs: dict[str, list[BoolRef]] = defaultdict(list)
        for bref in analysis.bool_refs:
            kw_refs[bref.kw].append(bref)
        for bkw in ("false", "true", "nil"):
            b_list = kw_refs.get(bkw, [])
            if not b_list or not can_add_local():
                continue
            if bkw == "nil" and (
                len(b_list) < NIL_POOL_MIN_REFS
                or headroom_stats["maxLoc"] > NIL_POOL_MAX_LOC
                or headroom_stats["maxUps"] > NIL_POOL_MAX_UPS
            ):
                continue
            vname = next_temp("__os_s")
            accepted, newly = tracker.take(vname, b_list)
            if bkw == "nil" and len(accepted) < NIL_POOL_MIN_REFS:
                tracker.undo(vname, newly)
                continue
            decl_cost = (2 if decl_names else 8) if bkw == "nil" else (len(bkw) + 3)
            if (len(bkw) - 1) * len(accepted) - decl_cost < 8:
                tracker.undo(vname, newly)
                continue
            if bkw == "nil":
                nil_name = vname
            else:
                decl_names.append(vname)
                decl_exprs.append(bkw)
            expected_refs[vname] = len(accepted)
            for bref in accepted:
                replace_text[bref.tok_idx] = vname
                replace_kind[bref.tok_idx] = "IDENT"
            used_locs += 1

        # 2. Individual string & non-zero number locals ranked together by net savings (2-char alias gate)
        ranked_items: list[tuple[int, str, str, list]] = []
        for raw_lit, refs in by_lit.items():
            if len(refs) < 2:
                continue
            lit_len = len(raw_lit)
            savings = (lit_len - 2) * len(refs) - bare_penalty(refs) - (lit_len + 4)
            if savings >= 4:
                ranked_items.append((savings, "S", raw_lit, refs))
        for raw_num, nrefs in by_num.items():
            if len(nrefs) < 2:
                continue
            num_len = len(raw_num)
            savings = (num_len - 2) * len(nrefs) - (num_len + 4)
            if savings >= 2:
                ranked_items.append((savings, "N", raw_num, nrefs))
        ranked_items.sort(key=lambda item: (-item[0], item[1], item[2]))

        indiv_cap = loc_budget - used_locs
        if max_candidates is not None:
            indiv_cap = min(indiv_cap, max(0, max_candidates - used_locs))
        ranked_str_count = sum(1 for item in ranked_items if item[1] == "S")
        need_overflow_slot = allow_overflow and ranked_str_count > indiv_cap + 1 and indiv_cap >= 2
        indiv_limit = indiv_cap - (1 if need_overflow_slot else 0)

        indiv_chosen = 0
        ranked_str_set: set[str] = set()
        for _, kind_tag, raw_lit, refs in ranked_items:
            if kind_tag == "S":
                ranked_str_set.add(raw_lit)
            if indiv_chosen < indiv_limit:
                vname = next_temp("__os_s")
                accepted, newly = tracker.take(vname, refs)
                lit_len = len(raw_lit)
                if kind_tag == "S":
                    if (lit_len - 2) * len(accepted) - bare_penalty(accepted) - (lit_len + 4) >= 4:
                        decl_names.append(vname)
                        decl_exprs.append(raw_lit)
                        expected_refs[vname] = len(accepted)
                        replace_string_refs(accepted, vname)
                        indiv_chosen += 1
                        used_locs += 1
                        acc_ids = {id(r) for r in accepted}
                        rest = [r for r in refs if id(r) not in acc_ids]
                        if rest:
                            leftover_strings.append((raw_lit, rest))
                        continue
                else:
                    if (lit_len - 2) * len(accepted) - (lit_len + 4) >= 2:
                        decl_names.append(vname)
                        decl_exprs.append(raw_lit)
                        expected_refs[vname] = len(accepted)
                        for nref in accepted:
                            replace_text[nref.tok_idx] = vname
                            replace_kind[nref.tok_idx] = "IDENT"
                        indiv_chosen += 1
                        used_locs += 1
                        continue
                tracker.undo(vname, newly)
            if kind_tag == "S":
                leftover_strings.append((raw_lit, refs))
        for raw_lit, refs in by_lit.items():
            if raw_lit not in ranked_str_set and len(refs) >= 2:
                leftover_strings.append((raw_lit, refs))
    else:
        leftover_strings = [(lit, refs) for lit, refs in by_lit.items() if len(refs) >= 2]

    # 3. String table (overflow in full mode, single _S pool in table mode): 1 local + 1 uv/function
    if (allow_overflow or table_only) and leftover_strings and can_add_local():
        leftover_strings.sort(key=lambda item: (-(len(item[0]) - 4) * len(item[1]), item[0]))
        tname = next_temp("__os_s")
        entries: list[tuple[int, str, list[StringRef]]] = []
        total_savings = 0
        tbl_newly: list[int] = []
        for raw_lit, refs in leftover_strings:
            slot_idx = len(entries) + 1
            # Cost of a[1] = 4 B (1..9), a[10] = 5 B (10..99), a[100] = 6 B
            idx_cost = 4 if slot_idx < 10 else (5 if slot_idx < 100 else 6)
            lit_len = len(raw_lit)
            if (lit_len - idx_cost) * len(refs) - (lit_len + 1) < 2:
                continue
            accepted, newly = tracker.take(tname, refs)
            net = (lit_len - idx_cost) * len(accepted) - bare_penalty(accepted) - (lit_len + 1)
            if net >= 2:
                entries.append((slot_idx, raw_lit, accepted))
                total_savings += net
                tbl_newly.extend(newly)
            else:
                tracker.undo(tname, newly)
        if len(entries) >= 2 and total_savings >= 10:
            decl_names.append(tname)
            decl_exprs.append("{" + ",".join(lit for _, lit, _ in entries) + "}")
            total_refs = 0
            for slot_idx, _, accepted in entries:
                replace_string_refs(accepted, f"{tname}[{slot_idx}]")
                total_refs += len(accepted)
            expected_refs[tname] = total_refs
            used_locs += 1
        else:
            tracker.undo(tname, tbl_newly)

    if not decl_names and nil_name is None:
        return None, 0

    # If the first token is '(', ensure ';' separates our inserted local statement from '('
    guards = set(analysis.statement_lparen_guards)
    if tokens and tokens[0].text == "(":
        guards.add(0)

    body = emit_token_stream(
        tokens,
        replace_text=replace_text,
        replace_kind=replace_kind,
        lparen_guards=guards,
        newline_before=analysis.catalog_close_braces,
    )
    # nil is pooled as a trailing uninitialized local (RHS list never ends in a multi-value call)
    all_names = decl_names + ([nil_name] if nil_name is not None else [])
    decl = "local " + ",".join(all_names)
    if decl_exprs:
        decl += "=" + ",".join(decl_exprs)
    candidate = _decl_join(decl, body)
    _verify_hoisted_bindings(candidate, expected_refs)
    return candidate, len(all_names)


def _build_pass3_candidate(
    src: str,
    headroom_stats: dict,
    max_candidates: int | None = None,
    table_only: bool = False,
) -> str | None:
    """Build a Pass 3 string/bool/nil-pooled candidate (with string table) preserving audit invariants."""
    candidate, _ = _build_pass3_candidate_with_count(
        src,
        headroom_stats,
        max_candidates=max_candidates,
        table_only=table_only,
    )
    return candidate


def pass3_string_pooling(
    src: str,
    is_places_file: bool = False,
    headroom_stats: dict | None = None,
    use_fengari: bool = True,
) -> str:
    """Pass 3: Headroom-gated string/bool/nil pooling with automatic Fengari ceiling rollback."""
    if is_places_file:
        return src

    if headroom_stats is None and use_fengari:
        res = probe_fengari_batch({"chunk.lua": src})
        headroom_stats = res.get("chunk.lua") if res else None

    mode = _pass3_mode(headroom_stats)
    if mode is None:
        return src

    assert headroom_stats is not None
    table_only = mode == "table"
    candidate, hoisted_count = _build_pass3_candidate_with_count(src, headroom_stats, table_only=table_only)
    if candidate is None:
        return src

    if use_fengari:
        check = probe_fengari_batch({"chunk.lua": candidate})
        stats = check.get("chunk.lua") if check else None
        if not _fengari_within_rollback_limits(stats):
            if table_only:
                return src
            # Halve from actual hoisted count (without overflow) until limits pass or cap reaches 0
            cap = hoisted_count // 2
            last_cand = candidate
            while cap >= 1:
                candidate2, count2 = _build_pass3_candidate_with_count(
                    src,
                    headroom_stats,
                    max_candidates=cap,
                    allow_overflow=False,
                )
                if candidate2 is not None and candidate2 != last_cand:
                    check2 = probe_fengari_batch({"chunk.lua": candidate2})
                    stats2 = check2.get("chunk.lua") if check2 else None
                    if _fengari_within_rollback_limits(stats2):
                        return candidate2
                    last_cand = candidate2
                next_cap = min(cap - 1, (count2 if count2 > 0 else cap) // 2)
                if next_cap >= cap:
                    next_cap = cap // 2
                cap = next_cap
            return src
    return candidate


def _os_hoist_site(tokens: list[Token], analysis: AnalysisResult) -> tuple[int, int] | None:
    """Return (insert_idx, OS binding id) when chunk starts with `local <a>, OS = ...` and has no OS guard."""
    if analysis.chunk_has_os_guard:
        return None
    if not analysis.block_stats or not analysis.block_stats[0]:
        return None
    s_start, s_end, semi, info = analysis.block_stats[0][0]
    if info is None or s_start != 0 or len(info.name_idxs) != 2:
        return None
    os_idx = info.name_idxs[1]
    if tokens[os_idx].text != "OS" or len(info.expr_spans) != 1:
        return None
    e_start, e_end = info.expr_spans[0]
    if e_end - e_start != 1 or tokens[e_start].text != "...":
        return None
    role = analysis.token_roles.get(os_idx)
    if role is None or role[0] != "DECL":
        return None
    ins = (semi + 1) if semi >= 0 else s_end
    if ins >= len(tokens):
        return None
    return ins, int(role[1])


def _build_pass4_candidate_with_count(
    src: str,
    headroom_stats: dict,
    max_candidates: int | None = None,
    os_names: frozenset[str] | None = None,
) -> tuple[str | None, int]:
    """Build a Pass 4 stdlib + pure OS.<Method> hoisted candidate and return (code, hoisted_count)."""
    tokens = tokenize_lua51(src)
    analysis = analyze_lua51(tokens, is_places_file=False)

    # OS.<Method> hoisting site: right after `local _, OS = ...` (never above OS guards or rebinds)
    os_site: tuple[int, int] | None = None
    if os_names:
        site = _os_hoist_site(tokens, analysis)
        if (
            site is not None
            and site[1] not in analysis.assigned_binding_ids
            and not analysis.os_dynamic_write
        ):
            os_site = site
    min_start = os_site[0] if os_site is not None else 0

    # (expr_text, [(start_idx, end_idx, func_ancestors)])
    groups: list[tuple[str, list[tuple[int, int, tuple[int, ...]]]]] = []
    if not analysis.all_stdlib_mutated:
        by_name: dict[str, list[tuple[int, int, tuple[int, ...]]]] = defaultdict(list)
        for ref in analysis.stdlib_refs:
            root = ref.canon_name.split(".", 1)[0]
            if root in analysis.mutated_stdlib_roots or ref.canon_name in analysis.mutated_stdlib_members:
                continue
            if ref.start_idx < min_start:
                continue
            by_name[ref.canon_name].append((ref.start_idx, ref.end_idx, ref.func_ancestors))
        groups.extend((cname, refs) for cname, refs in by_name.items() if len(refs) >= 2)
    if os_site is not None:
        assert os_names is not None
        by_os: dict[str, list[tuple[int, int, tuple[int, ...]]]] = defaultdict(list)
        for oref in analysis.os_member_refs:
            if (
                oref.binding_id != os_site[1]
                or oref.name not in os_names
                or oref.name not in OS_ALL_HOIST_WHITELIST
                or oref.name in analysis.os_written_names
                or oref.name in analysis.os_alias_written_names
                or oref.name in analysis.os_colon_names
                or oref.start_idx < min_start
            ):
                continue
            by_os[oref.name].append((oref.start_idx, oref.end_idx, oref.func_ancestors))
        groups.extend((f"OS.{name}", refs) for name, refs in by_os.items() if len(refs) >= OS_HOIST_MIN_REFS)

    def savings_of(expr: str, count: int) -> int:
        return (len(expr) - 2) * count - (len(expr) + 4)

    ranked = [(savings_of(expr, len(refs)), expr, refs) for expr, refs in groups]
    ranked = [item for item in ranked if item[0] >= 4]
    if not ranked:
        return None, 0
    ranked.sort(key=lambda item: (-item[0], item[1]))

    # Cap Pass 4 locals to preserve the incoming _pass3_mode tier ("full" <= 170/170;
    # "table" maxLoc <= 170 and maxLocVars < TABLE_POOL_MAX_LOCVARS) so Pass 4 never
    # downgrades Pass 3 from "full" to "table" or disables Pass 3 altogether.
    start_mode = _pass3_mode(headroom_stats)
    if start_mode == "full":
        loc_budget = max(0, HEADROOM_MAX_LOC - max(headroom_stats["maxLoc"], headroom_stats["maxLocVars"]))
    elif start_mode == "table":
        loc_budget = max(
            0,
            min(
                HEADROOM_MAX_LOC - headroom_stats["maxLoc"],
                TABLE_POOL_MAX_LOCVARS - 1 - headroom_stats["maxLocVars"],
            ),
        )
    else:
        loc_budget = 0
    cap = min(loc_budget, len(ranked))
    if max_candidates is not None:
        cap = min(cap, max_candidates)
    if cap <= 0:
        return None, 0

    # Cap Pass 4 at HEADROOM_MAX_UPS (45) whenever the file starts <= 45 upvalues so Pass 4
    # never pushes WuberBridge.lua / Driver.lua over 45 uv and starves Pass 3 full-mode pooling.
    start_max_ups = int(headroom_stats.get("maxUps", ROLLBACK_MAX_UV51))
    p4_uv_ceiling = HEADROOM_MAX_UPS if start_max_ups <= HEADROOM_MAX_UPS else ROLLBACK_MAX_UV51
    tracker = _UvTracker(_uv_capacity(analysis, headroom_stats, uv_ceiling=p4_uv_ceiling))
    existing_idents = {t.text for t in tokens if t.kind == "IDENT"}
    counter = 0
    chosen: list[tuple[str, str, list[tuple[int, int, tuple[int, ...]]]]] = []
    for _, expr, refs in ranked:
        if len(chosen) >= cap:
            break
        while f"__os_h{counter}" in existing_idents:
            counter += 1
        var_name = f"__os_h{counter}"
        accepted, newly = tracker.take(var_name, refs, chain_of=lambda r: r[2])
        if savings_of(expr, len(accepted)) < 4:
            tracker.undo(var_name, newly)
            continue
        counter += 1
        chosen.append((var_name, expr, accepted))

    if not chosen:
        return None, 0

    replace_text: dict[int, str] = {}
    replace_kind: dict[int, str] = {}
    drop_indices: set[int] = set()
    expected_refs: dict[str, int] = {}
    for var_name, _, refs in chosen:
        expected_refs[var_name] = len(refs)
        for start_idx, end_idx, _ in refs:
            replace_text[start_idx] = var_name
            replace_kind[start_idx] = "IDENT"
            for drop_i in range(start_idx + 1, end_idx):
                drop_indices.add(drop_i)

    decl = "local " + ",".join(v for v, _, _ in chosen) + "=" + ",".join(e for _, e, _ in chosen)
    uses_os = any(expr.startswith("OS.") for _, expr, _ in chosen)
    guards = set(analysis.statement_lparen_guards)
    if uses_os:
        assert os_site is not None
        candidate = emit_token_stream(
            tokens,
            drop_indices=drop_indices,
            replace_text=replace_text,
            replace_kind=replace_kind,
            lparen_guards=guards,
            newline_before=analysis.catalog_close_braces,
            insert_before={os_site[0]: decl},
        )
    else:
        if tokens and tokens[0].text == "(":
            guards.add(0)
        body = emit_token_stream(
            tokens,
            drop_indices=drop_indices,
            replace_text=replace_text,
            replace_kind=replace_kind,
            lparen_guards=guards,
            newline_before=analysis.catalog_close_braces,
        )
        candidate = _decl_join(decl, body)
    _verify_hoisted_bindings(candidate, expected_refs)
    return candidate, len(chosen)


def _build_pass4_candidate(
    src: str,
    headroom_stats: dict,
    max_candidates: int | None = None,
    os_names: frozenset[str] | None = None,
) -> str | None:
    """Build a Pass 4 pure Lua 5.1 stdlib (+ pure OS.<Method>) hoisted candidate."""
    candidate, _ = _build_pass4_candidate_with_count(
        src,
        headroom_stats,
        max_candidates=max_candidates,
        os_names=os_names,
    )
    return candidate


def pass4_stdlib_hoisting(
    src: str,
    is_places_file: bool = False,
    headroom_stats: dict | None = None,
    use_fengari: bool = True,
    os_names: frozenset[str] | None = None,
) -> str:
    """Pass 4: Headroom-gated stdlib + pure OS.<Method> hoisting with automatic Fengari rollback."""
    if is_places_file:
        return src

    if headroom_stats is None and use_fengari:
        res = probe_fengari_batch({"chunk.lua": src})
        headroom_stats = res.get("chunk.lua") if res else None

    if _pass3_mode(headroom_stats) is None:
        return src

    assert headroom_stats is not None
    candidate, hoisted_count = _build_pass4_candidate_with_count(src, headroom_stats, os_names=os_names)
    if candidate is None:
        return src

    if use_fengari:
        check = probe_fengari_batch({"chunk.lua": candidate})
        stats = check.get("chunk.lua") if check else None
        if not _fengari_within_rollback_limits(stats):
            cap = hoisted_count // 2
            last_cand = candidate
            while cap >= 1:
                candidate2, count2 = _build_pass4_candidate_with_count(
                    src,
                    headroom_stats,
                    max_candidates=cap,
                    os_names=os_names,
                )
                if candidate2 is not None and candidate2 != last_cand:
                    check2 = probe_fengari_batch({"chunk.lua": candidate2})
                    stats2 = check2.get("chunk.lua") if check2 else None
                    if _fengari_within_rollback_limits(stats2):
                        return candidate2
                    last_cand = candidate2
                next_cap = min(cap - 1, (count2 if count2 > 0 else cap) // 2)
                if next_cap >= cap:
                    next_cap = cap // 2
                cap = next_cap
            return src
    return candidate


def compute_os_hoist_names(
    sources: dict[str, str],
    load_order: list[str] | None = None,
) -> dict[str, frozenset[str]]:
    """Per-file whitelisted OS.<Method>/<Module> names safe to hoist (batch-wide, TOC load-order).

    * Core/Init.lua exports (OS_HOIST_WHITELIST) qualify ONLY in files loaded strictly AFTER
      Core/Init.lua, when unconditionally defined at Init load time (top level, do-blocks, or
      unconditional top-level IIFEs).
    * Cross-file module tables (OS_MODULE_HOIST_WHITELIST) qualify ONLY when an explicit
      ``load_order`` is supplied, in files loaded strictly AFTER their single defining file,
      when unconditionally defined at load time (never inferred from dict iteration order).
    * Any mutation via OS, non-OS vararg alias, local alias, parenthesized (OS)[k], multi-LHS
      (`ns.Now, x = ...`), any other table field write (`x.Name = ...` / `function x.Name`),
      or `(rawset)(non-_G, ...)` in ANY file in ``sources`` blocks that name; any dynamic
      `OS[k]` / `(OS)[k]` / dynamic `rawset(non-_G, k, v)` in ANY file (including Core/Init.lua)
      disables hoisting batch-wide.
    """
    raw_order = load_order if load_order is not None else list(sources.keys())
    order = list(dict.fromkeys(r for r in raw_order if r in sources))
    init_idx = next((i for i, r in enumerate(order) if r.replace("\\", "/").endswith("Core/Init.lua")), None)
    if init_idx is None:
        return {}
    init_rel = order[init_idx]

    analyses: dict[str, AnalysisResult] = {}
    for rel, src in sources.items():
        toks = tokenize_lua51(src)
        analyses[rel] = analyze_lua51(toks, is_places_file=_is_places_path(rel))

    # Any dynamic OS[k] / (OS)[k] / ns[k] / rawset(non-_G, dynamic) in ANY file (incl. Init.lua) aborts
    blocked: set[str] = set()
    for an in analyses.values():
        if an.os_dynamic_write:
            return {}
        blocked |= an.os_alias_written_names
        blocked |= an.other_table_written_fields
        blocked |= an.rawset_written_keys

    def is_unconditional_load_def(an: AnalysisResult, name: str) -> bool:
        chains = an.os_written_names.get(name)
        unconds = an.os_write_uncond.get(name)
        if not chains or not unconds or len(chains) != len(unconds):
            return False
        return all(
            u and all(fid in an.iife_func_ids for fid in chain)
            for chain, u in zip(chains, unconds)
        )

    # 1. Core/Init.lua read-only exports (must not be written in any other file in sources)
    init_an = analyses[init_rel]
    init_exports: set[str] = set()
    other_direct_writes: set[str] = set()
    for rel, an in analyses.items():
        if rel != init_rel:
            other_direct_writes |= set(an.os_written_names)
    for name in OS_HOIST_WHITELIST:
        if (
            name not in blocked
            and name not in other_direct_writes
            and is_unconditional_load_def(init_an, name)
        ):
            init_exports.add(name)

    # 2. Cross-file module exports (requires explicit TOC load_order; must be defined
    # unconditionally in exactly ONE file across the entire batch)
    module_def_idx: dict[str, int] = {}
    if load_order is not None:
        order_idx = {r: i for i, r in enumerate(order)}
        for name in OS_MODULE_HOIST_WHITELIST:
            if name in blocked:
                continue
            writers = [r for r, an in analyses.items() if name in an.os_written_names]
            if len(writers) == 1 and writers[0] in order_idx:
                di = order_idx[writers[0]]
                if is_unconditional_load_def(analyses[order[di]], name):
                    module_def_idx[name] = di

    result: dict[str, frozenset[str]] = {rel: frozenset() for rel in sources}
    for idx, rel in enumerate(order):
        if rel == init_rel or _is_places_path(rel):
            continue
        allowed: set[str] = set()
        if idx > init_idx:
            allowed |= init_exports
        for mod_name, di in module_def_idx.items():
            if idx > di:
                allowed.add(mod_name)
        result[rel] = frozenset(allowed)
    return result


def _verify_raw_global_calls_single_line(src: str) -> None:
    """Verify every rawget/rawset(_G, ...) call has zero inter-token or intra-token newlines (token-aware)."""
    toks = tokenize_lua51(src)
    n = len(toks)
    i = 0
    while i < n:
        tok = toks[i]
        if tok.kind == "IDENT" and tok.text in ("rawget", "rawset"):
            nxt = i + 1
            while nxt < n and toks[nxt].text == ")":
                nxt += 1
            if nxt < n and toks[nxt].text == "(":
                lp_idx = nxt
                scan = lp_idx + 1
                while scan < n and toks[scan].text == "(":
                    scan += 1
                if scan < n and toks[scan].kind == "IDENT" and toks[scan].text == "_G":
                    depth = 0
                    j = lp_idx
                    while j < n:
                        if toks[j].text == "(":
                            depth += 1
                        elif toks[j].text == ")":
                            depth -= 1
                            if depth == 0:
                                for k in range(i + 1, j + 1):
                                    if (
                                        toks[k].line != toks[k - 1].end_line
                                        or toks[k].end_line != toks[k].line
                                        or "\n" in toks[k].text
                                    ):
                                        raise MinifierError(
                                            "rawget/rawset(_G, ...) call spanned multiple lines"
                                        )
                                break
                        j += 1
        i += 1


def pass5_bare_calls_and_recolor(src: str, is_places_file: bool = False) -> str:
    """Pass 5: Safe bare-call paren strip + CATALOG/rawget preservation + Pass 2 re-color & proof."""
    tokens = tokenize_lua51(src)
    analysis = analyze_lua51(tokens, is_places_file=is_places_file)

    drop_parens: set[int] = set()
    for lp, rp in analysis.bare_call_parens:
        drop_parens.add(lp)
        drop_parens.add(rp)

    stripped = emit_token_stream(
        tokens,
        drop_indices=drop_parens,
        lparen_guards=analysis.statement_lparen_guards,
        newline_before=analysis.catalog_close_braces,
        normalize_numbers=False,
    )

    # Re-run Pass 2 alpha-renaming + mandatory 1-to-1 binding-graph isomorphism proof!
    final = pass2_alpha_rename(stripped, is_places_file=is_places_file)

    # Post-invariant check: every rawget/rawset(_G, ...) call must stay single-line (token-aware)
    _verify_raw_global_calls_single_line(final)

    return final


def _is_places_path(rel: str) -> bool:
    return rel.replace("\\", "/").endswith("Core/Places.lua")


def _fengari_within_lua51_hard_limits(stats: dict | None) -> bool:
    """Return True iff Fengari Proto stats satisfy WoW Lua 5.1 hard VM compiler limits."""
    if not stats or not stats.get("compile_ok"):
        return False
    return (
        stats["maxLoc"] <= LUA51_HARD_MAX_LOC
        and stats["maxUps"] <= LUA51_HARD_MAX_UV51
        and stats["maxStack"] <= LUA51_HARD_MAX_STACK
        and stats["envLocVars"] == 0
    )


def _base_passes(src: str, is_places: bool, fwd_decl_mode: str = "block") -> str:
    """Passes 1, 2d (local function fwd-decl), 2c (local merge), 2 (alpha-rename), 2b (concat fold), 2c."""
    s1 = pass1_strip_and_punct(src, is_places_file=is_places)
    s1d = pass2d_fwd_decl_local_funcs(s1, is_places_file=is_places, mode=fwd_decl_mode)
    s1m = pass2c_merge_locals(s1d, is_places_file=is_places)
    s2 = pass2_alpha_rename(s1m, is_places_file=is_places)
    s2b = pass2b_fold_string_concat(s2, is_places_file=is_places)
    return pass2c_merge_locals(s2b, is_places_file=is_places)


def minify_lua_source(
    src: str,
    rel_posix: str = "",
    use_fengari: bool = True,
    os_hoist_names: frozenset[str] | None = None,
) -> str:
    """Run the full lossless Lua 5.1 minifier on a single Lua source string.

    os_hoist_names (OS.<Method> hoisting) is only safe when Core/Init.lua context is known;
    minify_lua_batch computes it via compute_os_hoist_names. Default: disabled.
    """
    is_places = _is_places_path(rel_posix)
    base = _base_passes(src, is_places, fwd_decl_mode="block")
    if use_fengari:
        st_b_res = probe_fengari_batch({"chunk.lua": base})
        st_b = st_b_res.get("chunk.lua") if st_b_res else None
        if st_b is not None and (st_b["maxLoc"] > HEADROOM_MAX_LOC or not _fengari_within_rollback_limits(st_b)):
            alt_base = _base_passes(src, is_places, fwd_decl_mode="run")
            st_a_res = probe_fengari_batch({"chunk.lua": alt_base})
            st_a = st_a_res.get("chunk.lua") if st_a_res else None
            if st_a is not None and st_a["maxLoc"] < st_b["maxLoc"]:
                base = alt_base

    # Pass 4 (stdlib + OS hoisting) runs BEFORE Pass 3 (string/number/bool/nil pooling)
    s4 = pass4_stdlib_hoisting(base, is_places_file=is_places, use_fengari=use_fengari, os_names=os_hoist_names)
    s3 = pass3_string_pooling(s4, is_places_file=is_places, use_fengari=use_fengari)
    s3m = pass2c_merge_locals(s3, is_places_file=is_places) if s3 != base else s3
    s5 = pass5_bare_calls_and_recolor(s3m, is_places_file=is_places)
    # Keep smaller of base vs hoisted Pass 5 if Passes 3/4 did not save bytes after re-coloring
    hoisted = s3 != base
    if hoisted:
        s5_no_hoist = pass5_bare_calls_and_recolor(base, is_places_file=is_places)
        if len(s5_no_hoist.encode("utf-8")) < len(s5.encode("utf-8")):
            s5 = s5_no_hoist
            hoisted = False

    if use_fengari:
        label = rel_posix or "chunk.lua"
        fin_res = probe_fengari_batch({label: s5})
        if fin_res is not None:
            st = fin_res.get(label)
            if not st or not st.get("compile_ok"):
                raise MinifierError(f"Fengari compile error in minified {label}: {st.get('error') if st else 'probe failed'}")
            if hoisted and not _fengari_within_rollback_limits(st):
                s5 = pass5_bare_calls_and_recolor(base, is_places_file=is_places)
                hoisted = False
                fb_res = probe_fengari_batch({label: s5})
                st = fb_res.get(label) if fb_res else None
                if not st or not st.get("compile_ok"):
                    raise MinifierError(f"Fengari compile error in fallback {label}: {st.get('error') if st else 'probe failed'}")
            if not _fengari_within_lua51_hard_limits(st):
                raise MinifierError(f"Minified {label} exceeds Lua 5.1 compiler limits: {st}")
    return s5


def minify_lua_batch(
    sources: dict[str, str],
    use_fengari: bool = True,
    load_order: list[str] | None = None,
) -> dict[str, str]:
    """Run all minifier passes across a dict of {rel_posix: src} using batched Fengari probes."""
    # Passes 1, 2d, 2c, 2, 2b, 2c on every file
    base: dict[str, str] = {}
    for rel, src in sources.items():
        base[rel] = _base_passes(src, _is_places_path(rel), fwd_decl_mode="block")

    stats_base: dict[str, dict] | None = None
    if use_fengari:
        stats_base = probe_fengari_batch(base)
        if stats_base is not None:
            # If block-mode local function fwd-decl pushed a file above 170 locals, fall back to run-mode
            run_cands: dict[str, str] = {}
            for rel, st in stats_base.items():
                if st.get("compile_ok") and (st["maxLoc"] > HEADROOM_MAX_LOC or not _fengari_within_rollback_limits(st)):
                    alt = _base_passes(sources[rel], _is_places_path(rel), fwd_decl_mode="run")
                    if alt != base[rel]:
                        run_cands[rel] = alt
            if run_cands:
                run_stats = probe_fengari_batch(run_cands) or {}
                for rel, alt in run_cands.items():
                    rst = run_stats.get(rel)
                    if rst and rst.get("compile_ok") and rst["maxLoc"] < stats_base[rel]["maxLoc"]:
                        base[rel] = alt
                        stats_base[rel] = rst

    os_map = compute_os_hoist_names(base, load_order=load_order)

    # Pass 4 (stdlib + pure OS.<Method>/<Module> hoisting) FIRST so large files never starve it
    p4 = dict(base)
    if use_fengari and stats_base is not None:
        p4_cands: dict[str, str] = {}
        for rel, code in base.items():
            if _is_places_path(rel):
                continue
            st = stats_base.get(rel)
            if _pass3_mode(st) is not None:
                cand = _build_pass4_candidate(code, st, os_names=os_map.get(rel))
                if cand is not None:
                    p4_cands[rel] = cand
        if p4_cands:
            stats_p4 = probe_fengari_batch(p4_cands) or {}
            for rel, cand in p4_cands.items():
                if _fengari_within_rollback_limits(stats_p4.get(rel)):
                    p4[rel] = cand
                else:
                    p4[rel] = pass4_stdlib_hoisting(
                        base[rel],
                        is_places_file=False,
                        headroom_stats=stats_base.get(rel),
                        use_fengari=True,
                        os_names=os_map.get(rel),
                    )

    # Pass 3 (string/number/bool/nil pooling + single-table string pool) on the Pass 4 output
    p3 = dict(p4)
    if use_fengari:
        stats_p4_all = probe_fengari_batch(p4)
        if stats_p4_all is not None:
            p3_cands: dict[str, str] = {}
            for rel, code in p4.items():
                if _is_places_path(rel):
                    continue
                st = stats_p4_all.get(rel)
                mode = _pass3_mode(st)
                if mode is not None:
                    cand = _build_pass3_candidate(code, st, table_only=(mode == "table"))
                    if cand is not None:
                        p3_cands[rel] = cand
            if p3_cands:
                stats_p3 = probe_fengari_batch(p3_cands) or {}
                for rel, cand in p3_cands.items():
                    if _fengari_within_rollback_limits(stats_p3.get(rel)):
                        p3[rel] = cand
                    else:
                        # Retry iteratively with halved cap via single-file pass3 helper
                        p3[rel] = pass3_string_pooling(
                            p4[rel],
                            is_places_file=False,
                            headroom_stats=stats_p4_all.get(rel),
                            use_fengari=True,
                        )

    # Pass 5 (bare-call paren strip + Pass 2 re-color + isomorphism proof)
    out: dict[str, str] = {}
    for rel, code in p3.items():
        is_places = _is_places_path(rel)
        if code != base[rel]:
            # Re-merge hoisted pool declarations with adjacent independent `local`s
            code = pass2c_merge_locals(code, is_places_file=is_places)
        final = pass5_bare_calls_and_recolor(code, is_places_file=is_places)
        if code != base[rel]:
            alt = pass5_bare_calls_and_recolor(base[rel], is_places_file=is_places)
            if len(alt.encode("utf-8")) < len(final.encode("utf-8")):
                final = alt
        out[rel] = final

    # Final batch Fengari verification on emitted minified Lua (auto-fallback + hard Lua 5.1 limit enforcement)
    if use_fengari:
        final_stats = probe_fengari_batch(out)
        if final_stats is not None:
            fallbacks: dict[str, str] = {}
            for rel, st in final_stats.items():
                if not st.get("compile_ok"):
                    raise MinifierError(f"Fengari compile error in minified {rel}: {st.get('error')}")
                if not _fengari_within_rollback_limits(st):
                    if p3[rel] != base[rel]:
                        is_places = _is_places_path(rel)
                        fb = pass5_bare_calls_and_recolor(base[rel], is_places_file=is_places)
                        out[rel] = fb
                        fallbacks[rel] = fb
                    elif not _fengari_within_lua51_hard_limits(st):
                        raise MinifierError(
                            f"Minified {rel} exceeds Lua 5.1 compiler limits: {st}"
                        )
            if fallbacks:
                fb_stats = probe_fengari_batch(fallbacks)
                if fb_stats is not None:
                    for rel, st in fb_stats.items():
                        if not st.get("compile_ok"):
                            raise MinifierError(
                                f"Fengari compile error in fallback {rel}: {st.get('error')}"
                            )
                        if not _fengari_within_lua51_hard_limits(st):
                            raise MinifierError(
                                f"Fallback output for {rel} still exceeds Lua 5.1 limits: {st}"
                            )

    return out


# =============================================================================
# 5. Manifest Validation, .pkgmeta Cross-Check, SHA-256 Parity & Deterministic ZIP
# =============================================================================

@dataclass
class PkgmetaInfo:
    package_as: str
    move_folders: dict[str, str]
    ignore: list[str]


def _strip_yaml_comment_and_quotes(raw: str) -> str:
    """Strip inline YAML '#' comments outside quotes and matching outer single/double quotes."""
    in_quote: str | None = None
    cut = len(raw)
    for idx, ch in enumerate(raw):
        if in_quote is not None:
            if ch == in_quote:
                in_quote = None
        else:
            if ch in ("'", '"'):
                in_quote = ch
            elif ch == "#" and (idx == 0 or raw[idx - 1].isspace()):
                cut = idx
                break
    val = raw[:cut].strip()
    if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
        val = val[1:-1]
    return val


def parse_pkgmeta(pkgmeta_path: Path) -> PkgmetaInfo:
    """Simple stdlib line parser for CurseForge/BigWigs .pkgmeta (package-as, move-folders, ignore)."""
    package_as = ""
    move_folders: dict[str, str] = {}
    ignore: list[str] = []
    section = ""

    for raw_line in normalize_lf(pkgmeta_path.read_text(encoding="utf-8")).splitlines():
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if not raw_line[0].isspace():
            header = _strip_yaml_comment_and_quotes(stripped)
            if stripped.startswith("package-as:"):
                package_as = _strip_yaml_comment_and_quotes(stripped.split(":", 1)[1])
                section = ""
            elif header == "move-folders:":
                section = "move-folders"
            elif header == "ignore:":
                section = "ignore"
            else:
                section = ""
        else:
            if section == "ignore" and stripped.startswith("-"):
                entry = _strip_yaml_comment_and_quotes(stripped[1:])
                if entry:
                    ignore.append(entry)
            elif section == "move-folders" and ":" in stripped:
                k, v = stripped.split(":", 1)
                k_clean = _strip_yaml_comment_and_quotes(k)
                v_clean = _strip_yaml_comment_and_quotes(v)
                if k_clean:
                    move_folders[k_clean] = v_clean

    return PkgmetaInfo(package_as=package_as, move_folders=move_folders, ignore=ignore)


def _matches_pkgmeta_ignore(rel_posix: str, ignore_entries: list[str]) -> bool:
    """Check if a manifest relative path under OpenSummon/ matches any .pkgmeta ignore entry/glob."""
    candidates = (rel_posix, f"OpenSummon/{rel_posix}")
    for ign in ignore_entries:
        pat = ign.strip("/").replace("\\", "/")
        if not pat:
            continue
        has_slash = "/" in pat
        for cand in candidates:
            if cand == pat or cand.startswith(pat + "/"):
                return True
            if fnmatch.fnmatch(cand, pat):
                return True
            if not has_slash and fnmatch.fnmatch(PurePosixPath(cand).name, pat):
                return True
    return False


def _is_symlink_or_junction(path: Path) -> bool:
    """Return True if path is a POSIX/Windows symlink or NTFS directory junction/reparse point."""
    if path.is_symlink() or os.path.islink(path):
        return True
    try:
        st = os.lstat(path)
    except OSError:
        return False
    reparse = getattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT", 0)
    attrs = getattr(st, "st_file_attributes", 0)
    return bool(reparse and (attrs & reparse))


def _validate_rel_posix_syntax(rel: str) -> str:
    """Validate that a manifest path is strictly relative, normalized POSIX, with no '..' or drive."""
    if not rel:
        raise MinifierError("Empty relative path in addon manifest")
    win_p = PureWindowsPath(rel)
    rel_norm = rel.replace("\\", "/")
    posix_p = PurePosixPath(rel_norm)
    if win_p.drive or win_p.is_absolute() or posix_p.is_absolute() or Path(rel).is_absolute():
        raise MinifierError(f"Absolute or drive-anchored path forbidden in manifest: {rel!r}")
    parts = rel_norm.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise MinifierError(f"Path traversal or invalid segment forbidden in manifest: {rel!r}")
    return rel_norm


def _validate_source_rel_path(source_dir: Path, source_root: Path, rel: str) -> Path:
    """Validate a manifest entry stays inside source_dir with zero symlinks/junctions."""
    rel_norm = _validate_rel_posix_syntax(rel)
    cur = source_dir
    for part in rel_norm.split("/"):
        cur = cur / part
        if _is_symlink_or_junction(cur):
            raise MinifierError(f"Symlink/junction forbidden in addon manifest: {rel_norm!r}")
    if not cur.is_file():
        raise MinifierError(f"Manifest file missing on disk: {rel_norm!r}")
    resolved = cur.resolve()
    if not resolved.is_relative_to(source_root):
        raise MinifierError(f"Manifest path escapes source directory: {rel_norm!r}")
    return cur


def _atomic_write_bytes(dst_path: Path, data: bytes) -> None:
    """Write bytes to a sibling temp file and atomically replace dst_path."""
    if _is_symlink_or_junction(dst_path):
        raise MinifierError(f"Refusing to overwrite symlink/junction target: {dst_path}")
    dst_path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=str(dst_path.parent), prefix=".opensummon_tmp_")
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        os.replace(tmp_path, dst_path)
    except Exception:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def collect_manifest(source_dir: Path, pkgmeta_path: Path | None = None) -> tuple[list[str], list[str], list[str]]:
    """Validate and return (lua_rels, verbatim_rels, all_24_rels) in deterministic POSIX form."""
    source_root = source_dir.resolve()
    toc_path = _validate_source_rel_path(source_dir, source_root, "OpenSummon.toc")
    _validate_source_rel_path(source_dir, source_root, "Bindings.xml")

    toc_text = normalize_lf(toc_path.read_text(encoding="utf-8"))
    toc_entries = [
        line.strip().replace("\\", "/")
        for line in toc_text.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    if not toc_entries:
        raise MinifierError("OpenSummon.toc lists no Lua files")

    toc_set = set(toc_entries)
    if len(toc_set) != len(toc_entries):
        dupes = sorted(k for k, count in Counter(toc_entries).items() if count > 1)
        raise MinifierError(f"Duplicate entries in OpenSummon.toc: {', '.join(dupes)}")

    if "Bindings.xml" in toc_set:
        raise MinifierError("OpenSummon.toc must NOT list Bindings.xml")

    normalized_toc_entries: list[str] = []
    for rel in toc_entries:
        rel_norm = _validate_rel_posix_syntax(rel)
        if not rel_norm.lower().endswith(".lua"):
            raise MinifierError(f"OpenSummon.toc lists non-Lua file: {rel_norm}")
        _validate_source_rel_path(source_dir, source_root, rel_norm)
        normalized_toc_entries.append(rel_norm)

    toc_entries = normalized_toc_entries
    toc_set = set(toc_entries)

    # Walk disk without following symlinks and reject any symlinked subdir or .lua file
    disk_lua: set[str] = set()
    for dirpath, dirnames, filenames in os.walk(source_dir, followlinks=False):
        cur_dir = Path(dirpath)
        for dname in list(dirnames):
            dpath = cur_dir / dname
            if _is_symlink_or_junction(dpath):
                rel_d = dpath.relative_to(source_dir).as_posix()
                raise MinifierError(f"Symlink/junction directory forbidden inside source: {rel_d!r}")
        for fname in filenames:
            if fname.lower().endswith(".lua"):
                fpath = cur_dir / fname
                rel_f = fpath.relative_to(source_dir).as_posix()
                if _is_symlink_or_junction(fpath):
                    raise MinifierError(f"Symlink/junction Lua file forbidden inside source: {rel_f!r}")
                disk_lua.add(rel_f)

    if toc_set != disk_lua:
        orphans = sorted(disk_lua - toc_set)
        missing = sorted(toc_set - disk_lua)
        parts: list[str] = []
        if orphans:
            parts.append(f"orphan Lua files not in OpenSummon.toc: {', '.join(orphans)}")
        if missing:
            parts.append(f"TOC Lua files not matched on disk: {', '.join(missing)}")
        raise MinifierError("; ".join(parts))

    if len(toc_entries) != 20:
        raise MinifierError(f"Expected 20 TOC Lua files, found {len(toc_entries)}")

    media_rels: list[str] = []
    for name in EXPECTED_MEDIA:
        rel_m = f"Media/{name}"
        _validate_source_rel_path(source_dir, source_root, rel_m)
        media_rels.append(rel_m)

    verbatim_rels = ["OpenSummon.toc", "Bindings.xml"] + media_rels
    all_rels = sorted(verbatim_rels + toc_entries)
    if len(all_rels) != EXPECTED_MANIFEST_COUNT or len(set(all_rels)) != EXPECTED_MANIFEST_COUNT:
        raise MinifierError(
            f"Expected {EXPECTED_MANIFEST_COUNT} unique manifest entries, "
            f"got {len(all_rels)} ({len(set(all_rels))} unique)"
        )

    # Cross-check against .pkgmeta rules when available
    if pkgmeta_path is not None and pkgmeta_path.is_file():
        pm = parse_pkgmeta(pkgmeta_path)
        if pm.package_as and pm.package_as != "OpenSummon":
            raise MinifierError(f".pkgmeta package-as mismatch: expected 'OpenSummon', got {pm.package_as!r}")
        if "OpenSummon/OpenSummon" in pm.move_folders and pm.move_folders["OpenSummon/OpenSummon"] != "OpenSummon":
            raise MinifierError(
                f".pkgmeta move-folders mismatch: expected 'OpenSummon', "
                f"got {pm.move_folders['OpenSummon/OpenSummon']!r}"
            )
        for rel in all_rels:
            if _matches_pkgmeta_ignore(rel, pm.ignore):
                raise MinifierError(f"Manifest entry {rel!r} is excluded by .pkgmeta ignore list")

    return toc_entries, verbatim_rels, all_rels


def write_deterministic_zip(addon_dir: Path, manifest_rels: list[str], zip_path: Path) -> int:
    """Create a deterministic 24-entry DEFLATE ZIP under OpenSummon/ with POSIX slashes & fixed timestamps."""
    zip_path.parent.mkdir(parents=True, exist_ok=True)
    addon_root = addon_dir.resolve()
    sorted_rels = sorted(_validate_rel_posix_syntax(r) for r in manifest_rels)
    if len(sorted_rels) != EXPECTED_MANIFEST_COUNT or len(set(sorted_rels)) != EXPECTED_MANIFEST_COUNT:
        raise MinifierError(
            f"ZIP requires exactly {EXPECTED_MANIFEST_COUNT} unique entries, "
            f"got {len(sorted_rels)} ({len(set(sorted_rels))} unique)"
        )

    fd, tmp_zip_name = tempfile.mkstemp(dir=str(zip_path.parent), prefix=".opensummon_zip_", suffix=".tmp")
    os.close(fd)
    tmp_zip_path = Path(tmp_zip_name)
    try:
        with zipfile.ZipFile(tmp_zip_path, mode="w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
            for rel in sorted_rels:
                src_file = _validate_source_rel_path(addon_dir, addon_root, rel)
                data = src_file.read_bytes()
                arcname = f"OpenSummon/{rel}"
                zi = zipfile.ZipInfo(filename=arcname, date_time=FIXED_ZIP_DATE_TIME)
                zi.compress_type = zipfile.ZIP_DEFLATED
                zi.create_system = 3  # Unix for cross-platform determinism
                zi.external_attr = 0o644 << 16
                zf.writestr(zi, data)

        # Verify archive count & unique entry names before atomic publish
        with zipfile.ZipFile(tmp_zip_path, mode="r") as zf:
            names = zf.namelist()
            if len(names) != EXPECTED_MANIFEST_COUNT or len(set(names)) != EXPECTED_MANIFEST_COUNT:
                raise MinifierError(
                    f"ZIP entry count verification failed: {len(names)} ({len(set(names))} unique) "
                    f"!= {EXPECTED_MANIFEST_COUNT}"
                )
        os.replace(tmp_zip_path, zip_path)
    except Exception:
        try:
            tmp_zip_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    return len(sorted_rels)


def compute_lf_code_bytes(addon_dir: Path, lua_rels: list[str]) -> int:
    """Compute LF-normalized UTF-8 byte count of OpenSummon.toc + Bindings.xml + 20 .lua files."""
    total = 0
    for rel in ["OpenSummon.toc", "Bindings.xml", *lua_rels]:
        text = normalize_lf((addon_dir / rel).read_text(encoding="utf-8"))
        total += len(text.encode("utf-8"))
    return total


def stage_package(
    source_dir: Path,
    stage_dir: Path,
    skip_minify: bool = False,
    pkgmeta_path: Path | None = None,
    use_fengari: bool = True,
) -> dict:
    """Build the packaged addon into stage_dir (read-only on source_dir) and return stats."""
    lua_rels, verbatim_rels, all_rels = collect_manifest(source_dir, pkgmeta_path=pkgmeta_path)

    if stage_dir.exists():
        shutil.rmtree(stage_dir)
    stage_dir.mkdir(parents=True, exist_ok=True)

    # 1. Copy verbatim assets (.toc, Bindings.xml, Media/*.tga) and verify SHA-256 byte identity
    sha_map: dict[str, str] = {}
    for rel in verbatim_rels:
        src_path = source_dir / rel
        dst_path = stage_dir / rel
        dst_path.parent.mkdir(parents=True, exist_ok=True)
        src_bytes = src_path.read_bytes()
        dst_path.write_bytes(src_bytes)
        dst_bytes = dst_path.read_bytes()
        src_sha = sha256_bytes(src_bytes)
        dst_sha = sha256_bytes(dst_bytes)
        if src_sha != dst_sha or src_bytes != dst_bytes:
            raise MinifierError(f"SHA-256 parity check failed on verbatim asset: {rel}")
        sha_map[rel] = dst_sha

    # 2. Read and process all 20 .lua files (LF-only output, 0 CR bytes)
    raw_lua: dict[str, str] = {}
    raw_lua_bytes = 0
    for rel in lua_rels:
        text = normalize_lf((source_dir / rel).read_text(encoding="utf-8"))
        raw_lua[rel] = text
        raw_lua_bytes += len(text.encode("utf-8"))

    if skip_minify:
        out_lua = raw_lua
    else:
        out_lua = minify_lua_batch(raw_lua, use_fengari=use_fengari, load_order=lua_rels)

    per_file_bytes: dict[str, int] = {}
    out_lua_bytes = 0
    for rel in lua_rels:
        content = out_lua[rel]
        if "\r" in content:
            raise MinifierError(f"CR byte detected in output {rel}")
        encoded = content.encode("utf-8")
        dst_path = stage_dir / rel
        dst_path.parent.mkdir(parents=True, exist_ok=True)
        dst_path.write_bytes(encoded)
        per_file_bytes[rel] = len(encoded)
        out_lua_bytes += len(encoded)

    code_bytes = compute_lf_code_bytes(stage_dir, lua_rels)
    source_code_bytes = compute_lf_code_bytes(source_dir, lua_rels)

    return {
        "lua_rels": lua_rels,
        "verbatim_rels": verbatim_rels,
        "all_rels": all_rels,
        "sha_map": sha_map,
        "source_code_bytes": source_code_bytes,
        "code_bytes": code_bytes,
        "raw_lua_bytes": raw_lua_bytes,
        "out_lua_bytes": out_lua_bytes,
        "per_file_bytes": per_file_bytes,
    }


def run_verification(target_dir: Path, skip_minify: bool = False) -> tuple[bool, list[str]]:
    """Run Fengari 17n (--limits-only) and fairness_audit.py against target_dir."""
    messages: list[str] = []
    ok = True

    # 1. Fengari 17n limit gate via tests/run_lua_tests.mjs --limits-only
    env = os.environ.copy()
    env["OPENSUMMON_ADDON_DIR"] = str(target_dir.resolve())
    try:
        proc_limits = subprocess.run(
            ["node", str(RUN_LUA_TESTS_PATH), "--limits-only"],
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        if proc_limits.returncode != 0:
            ok = False
            messages.append(
                f"FAIL: run_lua_tests.mjs --limits-only (exit {proc_limits.returncode}):\n"
                f"{proc_limits.stdout}{proc_limits.stderr}".strip()
            )
        else:
            last_line = [ln for ln in proc_limits.stdout.splitlines() if ln.strip()][-1:]
            messages.append(f"OK [17n]: {last_line[0] if last_line else 'PASS'}")
    except FileNotFoundError as exc:
        ok = False
        messages.append(f"FAIL: could not invoke node: {exc}")

    # 2. fairness_audit.py (--release-budget unless --skip-minify -> --mode source)
    audit_cmd = [sys.executable, str(FAIRNESS_AUDIT_PATH), "--root", str(target_dir.resolve())]
    if skip_minify:
        audit_cmd.extend(["--mode", "source"])
    else:
        audit_cmd.append("--release-budget")
    proc_audit = subprocess.run(
        audit_cmd,
        capture_output=True,
        text=True,
        encoding="utf-8",
        check=False,
    )
    if proc_audit.returncode != 0:
        ok = False
        messages.append(
            f"FAIL: fairness_audit.py (exit {proc_audit.returncode}):\n"
            f"{proc_audit.stdout}{proc_audit.stderr}".strip()
        )
    else:
        messages.append(f"OK [audit]: {proc_audit.stdout.strip()}")

    return ok, messages


# =============================================================================
# 6. CLI Entrypoint
# =============================================================================

def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Package and optionally minify OpenSummon (clean-room stdlib Lua 5.1 bundler)."
    )
    parser.add_argument(
        "--source",
        type=Path,
        default=DEFAULT_SOURCE_DIR,
        help="Input addon directory (default: OpenSummon; read-only unless --in-place).",
    )
    dest_group = parser.add_mutually_exclusive_group()
    dest_group.add_argument(
        "--out",
        type=Path,
        default=None,
        help="Output addon directory (default: dist/OpenSummon; mutually exclusive with --in-place).",
    )
    dest_group.add_argument(
        "--in-place",
        action="store_true",
        help="Overwrite --source in place (mutually exclusive with --out).",
    )
    parser.add_argument(
        "--skip-minify",
        action="store_true",
        help="Copy/validate readable source without running the 5-pass minifier.",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Dry-run in a temp directory (+ Fengari 17n + fairness_audit.py), leaving 0 files behind.",
    )
    parser.add_argument(
        "--zip",
        dest="zip_path",
        type=Path,
        default=None,
        help="Write a deterministic 24-entry ZIP archive under OpenSummon/.",
    )
    parser.add_argument(
        "--strict-budget",
        action="store_true",
        help=f"Exit non-zero if LF-normalized TOC+Bindings+20 Lua >= {MAX_RELEASE_CODE_BYTES} B ({MAX_RELEASE_CODE_BYTES // 1024} KiB).",
    )
    parser.add_argument(
        "--verify",
        action="store_true",
        help="Run node tests/run_lua_tests.mjs --limits-only and tests/fairness_audit.py on output.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    if args.check and (args.in_place or args.out is not None):
        parser.error("--check cannot be combined with --out or --in-place")
    if args.check and args.zip_path is not None:
        parser.error("--check cannot be combined with --zip")

    repo_root_resolved = REPO_ROOT.resolve()
    dist_root = (REPO_ROOT / "dist").resolve()

    if args.in_place and _is_symlink_or_junction(args.source):
        print(
            f"ERROR: --source ({args.source}) is a symlink/junction; refusing --in-place mutation.",
            file=sys.stderr,
        )
        return 2

    source_dir = args.source.resolve()
    if not source_dir.is_dir():
        print(f"ERROR: --source ({source_dir}) is not an existing directory.", file=sys.stderr)
        return 2

    if args.in_place and (source_dir == repo_root_resolved or (source_dir / ".git").exists()):
        print(
            f"ERROR: refusing --in-place on repository root / .git directory ({source_dir}).",
            file=sys.stderr,
        )
        return 2

    pkgmeta = PKGMETA_PATH if PKGMETA_PATH.is_file() else None

    if not args.check and not args.in_place:
        raw_out = args.out if args.out is not None else DEFAULT_OUT_DIR
        if _is_symlink_or_junction(raw_out):
            print(
                f"ERROR: --out ({raw_out}) is a symlink/junction; refusing destructive delete.",
                file=sys.stderr,
            )
            return 2
        out_dir = raw_out.resolve()
        if out_dir == Path(out_dir.anchor):
            print(
                f"ERROR: --out ({out_dir}) is a filesystem root; refusing destructive delete.",
                file=sys.stderr,
            )
            return 2
        if out_dir == source_dir:
            print(
                f"ERROR: --out ({out_dir}) matches --source ({source_dir}). "
                "Pass --in-place explicitly to mutate source.",
                file=sys.stderr,
            )
            return 2
        if source_dir.is_relative_to(out_dir):
            print(
                f"ERROR: --out ({out_dir}) is an ancestor of --source ({source_dir}); "
                "refusing destructive delete.",
                file=sys.stderr,
            )
            return 2
        if out_dir.is_relative_to(source_dir):
            print(
                f"ERROR: --out ({out_dir}) is inside --source ({source_dir}); "
                "refusing to mutate read-only source.",
                file=sys.stderr,
            )
            return 2
        if repo_root_resolved.is_relative_to(out_dir):
            print(
                f"ERROR: --out ({out_dir}) is repository root or its ancestor ({repo_root_resolved}); "
                "refusing destructive delete.",
                file=sys.stderr,
            )
            return 2
        if out_dir.is_relative_to(repo_root_resolved) and not out_dir.is_relative_to(dist_root):
            print(
                f"ERROR: --out ({out_dir}) is inside repository root ({repo_root_resolved}) "
                "outside dist/; refusing destructive delete.",
                file=sys.stderr,
            )
            return 2
        if out_dir.exists() and not out_dir.is_dir():
            print(f"ERROR: --out ({out_dir}) exists and is not a directory.", file=sys.stderr)
            return 2
        if out_dir.exists() and (out_dir / ".git").exists():
            print(
                f"ERROR: --out ({out_dir}) contains a .git directory; refusing destructive delete.",
                file=sys.stderr,
            )
            return 2
        if out_dir.exists() and any(out_dir.iterdir()) and not (out_dir / "OpenSummon.toc").is_file():
            print(
                f"ERROR: --out ({out_dir}) is a non-empty directory without OpenSummon.toc; "
                "refusing destructive delete.",
                file=sys.stderr,
            )
            return 2
    else:
        out_dir = source_dir if args.in_place else None

    zip_resolved: Path | None = None
    if args.zip_path is not None:
        if _is_symlink_or_junction(args.zip_path):
            print(
                f"ERROR: --zip ({args.zip_path}) is a symlink/junction; refusing overwrite.",
                file=sys.stderr,
            )
            return 2
        zip_resolved = args.zip_path.resolve()
        if not args.in_place and zip_resolved.is_relative_to(source_dir):
            print(
                f"ERROR: --zip ({zip_resolved}) is inside --source ({source_dir}); "
                "refusing to mutate read-only source.",
                file=sys.stderr,
            )
            return 2
        if zip_resolved.exists() and zip_resolved.is_dir():
            print(f"ERROR: --zip ({zip_resolved}) is an existing directory.", file=sys.stderr)
            return 2

    try:
        with tempfile.TemporaryDirectory(prefix="opensummon_pkg_") as tmp_root_str:
            stage_dir = Path(tmp_root_str) / "OpenSummon"
            stats = stage_package(
                source_dir=source_dir,
                stage_dir=stage_dir,
                skip_minify=args.skip_minify,
                pkgmeta_path=pkgmeta,
                use_fengari=True,
            )

            code_bytes = stats["code_bytes"]
            source_code_bytes = stats["source_code_bytes"]
            budget_ok = code_bytes < MAX_RELEASE_CODE_BYTES

            if args.strict_budget and not budget_ok:
                print(
                    f"FAIL: packaged code size {code_bytes} B ({code_bytes / 1024:.1f} KiB) "
                    f">= strict release budget {MAX_RELEASE_CODE_BYTES} B ({MAX_RELEASE_CODE_BYTES / 1024:.1f} KiB).",
                    file=sys.stderr,
                )
                return 1

            # Always run --verify / --check on staged output BEFORE mutating --out, --source, or --zip!
            do_verify = args.verify or args.check
            if do_verify:
                v_ok, v_msgs = run_verification(stage_dir, skip_minify=args.skip_minify)
                for msg in v_msgs:
                    print(msg)
                if not v_ok:
                    return 1

            if not args.check:
                assert out_dir is not None
                if args.in_place:
                    # Atomically replace each validated file in source_dir via sibling temp + os.replace
                    for rel in stats["all_rels"]:
                        src_f = stage_dir / rel
                        dst_f = out_dir / rel
                        _atomic_write_bytes(dst_f, src_f.read_bytes())
                else:
                    if out_dir.exists():
                        shutil.rmtree(out_dir)
                    shutil.copytree(stage_dir, out_dir)

            if zip_resolved is not None and not args.check:
                assert out_dir is not None
                zip_count = write_deterministic_zip(out_dir, stats["all_rels"], zip_resolved)
                print(f"ZIP: {args.zip_path} ({zip_count} entries, deterministic DEFLATE)")

            mode_label = "skip-minify" if args.skip_minify else "minified"
            dest_label = "(dry-run temp; 0 files written)" if args.check else str(out_dir)
            delta = code_bytes - source_code_bytes
            print(
                f"PACKAGE OK [{mode_label}]: {len(stats['all_rels'])} files "
                f"(20 Lua + TOC + Bindings.xml + 2 TGAs SHA-256 verified), "
                f"code={code_bytes} B ({code_bytes / 1024:.1f} KiB / {MAX_RELEASE_CODE_BYTES / 1024:.1f} KiB, "
                f"source={source_code_bytes} B, delta={delta:+d} B) -> {dest_label}"
            )
            return 0
    except MinifierError as exc:
        print(f"PACKAGE FAILED: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
