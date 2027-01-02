#!/usr/bin/env python3
"""Clean-room stdlib-only OpenSummon packager and 5-pass lossless Lua 5.1 minifier.

Default behavior treats OpenSummon/ as read-only input and writes to dist/OpenSummon.
Never mutates --source unless --in-place is explicitly passed.
"""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass, field
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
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

MAX_RELEASE_CODE_BYTES = 600 * 1024  # 614,400 bytes
EXPECTED_MEDIA = ("logo64.tga", "pin_drop.tga")
EXPECTED_MANIFEST_COUNT = 24  # 1 .toc + 1 Bindings.xml + 20 .lua + 2 Media/*.tga
FIXED_ZIP_DATE_TIME = (2020, 1, 1, 0, 0, 0)

# Headroom thresholds for Pass 3 (string pooling) and Pass 4 (stdlib hoisting)
HEADROOM_MAX_LOC = 170
HEADROOM_MAX_UPS = 45
ROLLBACK_MAX_LOC = 195
ROLLBACK_MAX_LOCVARS = 195
ROLLBACK_MAX_UV51 = 55
ROLLBACK_MAX_STACK = 250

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
                raw = src[i:end + len(closer)]
                tokens.append(Token("STRING", raw, line, col))
                nl_count = raw.count("\n")
                if nl_count:
                    line += nl_count
                    line_start = i + raw.rfind("\n") + 1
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
                    if src[i + 1] == "\n":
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
            tokens.append(Token("STRING", src[start:i], start_line, col))
            continue

        # Identifiers and keywords
        if ch.isalpha() or ch == "_":
            start = i
            i += 1
            while i < n and (src[i].isalnum() or src[i] == "_"):
                i += 1
            word = src[start:i]
            kind = "KW" if word in LUA51_KEYWORDS else "IDENT"
            tokens.append(Token(kind, word, line, col))
            continue

        # Numbers (hex, float, decimal, exponent, leading-dot float .5)
        if ch.isdigit() or (ch == "." and i + 1 < n and src[i + 1].isdigit()):
            start = i
            if ch == "0" and i + 1 < n and src[i + 1] in ("x", "X"):
                i += 2
                hex_digits = 0
                while i < n and src[i] in "0123456789abcdefABCDEF":
                    i += 1
                    hex_digits += 1
                if i < n and src[i] == ".":
                    i += 1
                    while i < n and src[i] in "0123456789abcdefABCDEF":
                        i += 1
                        hex_digits += 1
                if hex_digits == 0:
                    raise LuaSyntaxError(f"Malformed hex number at line {line}:{col}")
                if i < n and src[i] in ("p", "P"):
                    i += 1
                    if i < n and src[i] in ("+", "-"):
                        i += 1
                    exp_digits = 0
                    while i < n and src[i].isdigit():
                        i += 1
                        exp_digits += 1
                    if exp_digits == 0:
                        raise LuaSyntaxError(f"Malformed hex exponent at line {line}:{col}")
            else:
                while i < n and src[i].isdigit():
                    i += 1
                if i < n and src[i] == ".":
                    # Only consume '.' if NOT '..'
                    if not (i + 1 < n and src[i + 1] == "."):
                        i += 1
                        while i < n and src[i].isdigit():
                            i += 1
                if i < n and src[i] in ("e", "E"):
                    i += 1
                    if i < n and src[i] in ("+", "-"):
                        i += 1
                    exp_digits = 0
                    while i < n and src[i].isdigit():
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


@dataclass
class StdlibRef:
    start_idx: int
    end_idx: int  # exclusive
    canon_name: str
    func_id: int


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

        # Scope stack: list of (scope_id, func_id, list[Binding])
        self._next_scope_id = 0
        self._next_func_id = 0
        self._scopes: list[tuple[int, int, list[Binding]]] = []
        self._func_stack: list[int] = []
        self._in_catalog_depth = 0
        self._in_raw_global_depth = 0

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
        if self._in_catalog_depth > 0 or self._in_raw_global_depth > 0:
            self.protected_string_tokens.add(tok_idx)
            return
        self.string_refs.append(
            StringRef(
                tok_idx=tok_idx,
                raw_text=self.tokens[tok_idx].text,
                func_id=self._cur_func_id(),
                is_bare_arg=is_bare_arg,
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
        )

    def _parse_block(self, is_chunk: bool = False) -> None:
        stat_count = 0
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

            is_last = self._parse_stat()
            stat_count += 1

            # Optional statement-terminating ';'
            if self._at_text(";"):
                semi_idx = self.pos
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
        self._expect_text("local")
        if self._at_text("function"):
            self._expect_text("function")
            name_idx = self._expect_ident()
            name = self.tokens[name_idx].text
            # Recursive binding: f enters current scope BEFORE its own parameters/body!
            self._declare_group([(name, name_idx)])
            self._parse_funcbody(implicit_self=False)
            return

        decls: list[tuple[str, int]] = []
        first_idx = self._expect_ident()
        decls.append((self.tokens[first_idx].text, first_idx))
        while self._at_text(","):
            self.pos += 1
            idx = self._expect_ident()
            decls.append((self.tokens[idx].text, idx))

        # CRITICAL Lua 5.1 rule: parse RHS explist BEFORE declaring LHS locals!
        if self._at_text("="):
            self.pos += 1
            is_catalog = (
                len(decls) == 1
                and decls[0][0] == "CATALOG"
                and self._at_text("{")
            )
            if is_catalog:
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
                self._parse_explist()

        self._declare_group(decls)

    def _parse_function_stat(self) -> None:
        self._expect_text("function")
        base_idx = self._expect_ident()
        self._resolve_ident(base_idx)
        while self._at_text("."):
            self.pos += 1
            fld = self._expect_ident()
            self._mark_field(fld)
        has_colon = False
        if self._at_text(":"):
            has_colon = True
            self.pos += 1
            meth = self._expect_ident()
            self._mark_field(meth)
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
        self._expect_text("if")
        self._parse_exp()
        self._expect_text("then")
        self._push_scope()
        self._parse_block()
        self._pop_scope()
        while self._at_text("elseif"):
            self.pos += 1
            self._parse_exp()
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

    def _parse_while_stat(self) -> None:
        self._expect_text("while")
        self._parse_exp()
        self._expect_text("do")
        self._push_scope()
        self._parse_block()
        self._expect_text("end")
        self._pop_scope()

    def _parse_repeat_stat(self) -> None:
        self._expect_text("repeat")
        self._push_scope()
        self._parse_block()
        self._expect_text("until")
        # CRITICAL Lua 5.1 rule: locals declared inside repeat body ARE in scope in until cond!
        self._parse_exp()
        self._pop_scope()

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
            self._push_scope()
            self._declare_group([(first_name, first_idx)])
            self._parse_block()
            self._expect_text("end")
            self._pop_scope()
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
            self._push_scope()
            self._declare_group(decls)
            self._parse_block()
            self._expect_text("end")
            self._pop_scope()

    def _parse_return_stat(self) -> None:
        self._expect_text("return")
        tok = self._cur()
        if tok is None:
            return
        if tok.text == ";" or (tok.kind == "KW" and tok.text in BLOCK_FOLLOW):
            return
        self._parse_explist()

    def _parse_expr_stat(self) -> None:
        lhs_list: list[tuple[int, int, str | None]] = []
        start = self.pos
        info = self._parse_prefixexp(allow_stdlib_record=False)
        lhs_list.append((start, self.pos, info["dotted_name"]))

        if self._at_text(",") or self._at_text("="):
            # Assignment statement: varlist = explist
            while self._at_text(","):
                self.pos += 1
                s2 = self.pos
                info2 = self._parse_prefixexp(allow_stdlib_record=False)
                lhs_list.append((s2, self.pos, info2["dotted_name"]))
            self._expect_text("=")

            # Protect OS.VERSION = "..." RHS string from Pass 3 string pooling
            is_os_version_rhs_indices = {
                idx for idx, (_, _, dname) in enumerate(lhs_list) if dname == "OS.VERSION"
            }
            rhs_idx = 0
            while True:
                if rhs_idx in is_os_version_rhs_indices and self._at_kind("STRING"):
                    self.protected_string_tokens.add(self.pos)
                    self.pos += 1
                    # Handle any trailing operators if someone wrote OS.VERSION = "0.5.2" .. ""
                    while self.pos < self.n and self.tokens[self.pos].text in BINOP_PREC:
                        self.pos += 1
                        self._parse_exp()
                else:
                    self._parse_exp()
                if not self._at_text(","):
                    break
                self.pos += 1
                rhs_idx += 1
        else:
            # Function call statement: check if it was a plain stdlib call (never a bare var)
            if info["stdlib_candidate"] is not None:
                self.stdlib_refs.append(info["stdlib_candidate"])

    def _parse_explist(self) -> int:
        count = 1
        self._parse_exp()
        while self._at_text(","):
            self.pos += 1
            self._parse_exp()
            count += 1
        return count

    def _parse_exp(self, min_prec: int = 1) -> None:
        tok = self._cur()
        if tok is None:
            raise LuaSyntaxError("Unexpected EOF in expression")

        if tok.text in ("-", "not", "#"):
            self.pos += 1
            self._parse_exp(UNOP_PREC)
        else:
            self._parse_simple_exp()

        while self.pos < self.n:
            op_tok = self.tokens[self.pos]
            if op_tok.text not in BINOP_PREC:
                break
            left_p, right_p = BINOP_PREC[op_tok.text]
            if left_p < min_prec:
                break
            self.pos += 1
            self._parse_exp(right_p)

    def _parse_simple_exp(self) -> None:
        tok = self._cur()
        if tok is None:
            raise LuaSyntaxError("Unexpected EOF in simple expression")
        if tok.kind == "NUMBER":
            self.pos += 1
            return
        if tok.kind == "STRING":
            self._record_string(self.pos, is_bare_arg=False)
            self.pos += 1
            return
        if tok.kind == "KW" and tok.text in ("nil", "true", "false"):
            self.pos += 1
            return
        if tok.text == "...":
            self.pos += 1
            return
        if tok.kind == "KW" and tok.text == "function":
            self.pos += 1
            self._parse_funcbody(implicit_self=False)
            return
        if tok.text == "{":
            self._parse_table_constructor()
            return
        info = self._parse_prefixexp(allow_stdlib_record=True)
        if info["stdlib_candidate"] is not None:
            self.stdlib_refs.append(info["stdlib_candidate"])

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

        if tok.text == "(":
            self.pos += 1
            self._parse_exp()
            self._expect_text(")")
        elif tok.kind == "IDENT":
            role = self._resolve_ident(self.pos)
            base_name = tok.text
            last_ident_name = tok.text
            base_is_global = role[0] == "GLOBAL"
            dotted_parts = [tok.text]
            self.pos += 1
            if base_is_global and base_name in SAFE_STDLIB_GLOBALS:
                stdlib_candidate = StdlibRef(
                    start_idx=base_start,
                    end_idx=self.pos,
                    canon_name=base_name,
                    func_id=self._cur_func_id(),
                )
        else:
            raise LuaSyntaxError(f"Unexpected token {tok.text!r} at {tok.line}:{tok.col}")

        # Parse suffix chain: .field | [exp] | :method args | args
        saw_suffix = False
        while self.pos < self.n:
            cur = self.tokens[self.pos]
            prev = self.tokens[self.pos - 1]

            if cur.text == ".":
                self.pos += 1
                fld_idx = self._expect_ident()
                self._mark_field(fld_idx)
                fld_name = self.tokens[fld_idx].text
                last_ident_name = fld_name
                if dotted_parts is not None:
                    dotted_parts.append(fld_name)
                if not saw_suffix and base_is_global and base_name is not None:
                    member = f"{base_name}.{fld_name}"
                    if member in SAFE_STDLIB_MEMBERS:
                        stdlib_candidate = StdlibRef(
                            start_idx=base_start,
                            end_idx=self.pos,
                            canon_name=member,
                            func_id=self._cur_func_id(),
                        )
                    else:
                        stdlib_candidate = None
                else:
                    stdlib_candidate = None
                saw_suffix = True
                continue

            if cur.text == "[":
                stdlib_candidate = None
                dotted_parts = None
                last_ident_name = None
                self.pos += 1
                self._parse_exp()
                self._expect_text("]")
                saw_suffix = True
                continue

            if cur.text == ":":
                # Colon call: do NOT hoist the receiver as a stdlib function!
                stdlib_candidate = None
                dotted_parts = None
                self.pos += 1
                meth_idx = self._expect_ident()
                self._mark_field(meth_idx)
                callee_name = self.tokens[meth_idx].text
                last_ident_name = None
                self._parse_funcargs(callee_name=callee_name, is_raw_global_call=False)
                saw_suffix = True
                continue

            # Function call args: '(' (ONLY on same line in Lua 5.1!), '{', or STRING
            if cur.text == "(":
                # Lua 5.1 rule: '(' on a new line cannot be funcargs; it starts a new statement!
                if cur.line != prev.line:
                    break
                # Record stdlib candidate right before consuming call args (so e.g. math.floor(x) is captured!)
                if allow_stdlib_record and stdlib_candidate is not None:
                    self.stdlib_refs.append(stdlib_candidate)
                    stdlib_candidate = None
                is_raw_g = base_is_global and not saw_suffix and base_name in ("rawget", "rawset")
                self._parse_funcargs(callee_name=last_ident_name, is_raw_global_call=is_raw_g)
                dotted_parts = None
                last_ident_name = None
                saw_suffix = True
                continue

            if cur.text == "{" or cur.kind == "STRING":
                if allow_stdlib_record and stdlib_candidate is not None:
                    self.stdlib_refs.append(stdlib_candidate)
                    stdlib_candidate = None
                self._parse_funcargs(callee_name=last_ident_name, is_raw_global_call=False)
                dotted_parts = None
                last_ident_name = None
                saw_suffix = True
                continue

            break

        return {
            "dotted_name": ".".join(dotted_parts) if dotted_parts is not None else None,
            "stdlib_candidate": stdlib_candidate if allow_stdlib_record else None,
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
                # Check if first arg mentions _G (e.g. rawget(_G, ...) or rawget((_G), ...))
                scan = self.pos
                while scan < self.n and self.tokens[scan].text == "(":
                    scan += 1
                if scan < self.n and self.tokens[scan].text == "_G":
                    self._in_raw_global_depth += 1
                    entered_raw_g = True
            try:
                arg_count = 0
                single_table_close: int | None = None
                if not self._at_text(")"):
                    arg1_start = self.pos
                    if self._at_text("{"):
                        single_table_close = self._parse_table_constructor()
                        # Check if the table is followed by an operator (e.g. {} or x)
                        if self.pos < self.n and self.tokens[self.pos].text in BINOP_PREC:
                            single_table_close = None
                            while self.pos < self.n and self.tokens[self.pos].text in BINOP_PREC:
                                self.pos += 1
                                self._parse_exp()
                        arg_count = 1
                        while self._at_text(","):
                            single_table_close = None
                            self.pos += 1
                            self._parse_exp()
                            arg_count += 1
                    else:
                        arg_count = self._parse_explist()
                        _ = arg1_start
                rparen_idx = self._expect_text(")")
            finally:
                if entered_raw_g:
                    self._in_raw_global_depth -= 1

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

    # Hex integer -> shorter decimal integer (stays integer in Lua 5.3, same double in Lua 5.1)
    m = _HEX_INT_RE.match(text)
    if m:
        val = int(m.group(1), 16)
        if val != 0:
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
    # '.' or '..' followed by '.' or leading-dot number (.5)
    if prev_text in (".", "..") and curr_text.startswith("."):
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
) -> str:
    """Emit a lossless single-line (LF-only, column-0 CATALOG '}') Lua 5.1 token stream."""
    drop = drop_indices or set()
    repl = replace_text or {}
    rkind = replace_kind or {}
    guards = lparen_guards or set()
    nl_before = newline_before or set()

    out: list[str] = []
    prev_kind: str | None = None
    prev_text: str | None = None

    for idx, tok in enumerate(tokens):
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

    if len(new_tokens) != len(orig_tokens):
        raise MinifierIsomorphismError(
            f"Token count mismatch: orig={len(orig_tokens)} vs emitted={len(new_tokens)}"
        )
    if len(new_analysis.bindings) != len(orig_analysis.bindings):
        raise MinifierIsomorphismError(
            f"Binding count mismatch: orig={len(orig_analysis.bindings)} vs emitted={len(new_analysis.bindings)}"
        )

    orig_to_new: dict[int, int] = {}
    new_to_orig: dict[int, int] = {}

    for i, (ot, nt) in enumerate(zip(orig_tokens, new_tokens)):
        if ot.kind != nt.kind:
            raise MinifierIsomorphismError(
                f"Token #{i} kind mismatch: orig=({ot.kind},{ot.text!r}) vs new=({nt.kind},{nt.text!r})"
            )
        if ot.kind != "IDENT":
            if ot.text != nt.text:
                raise MinifierIsomorphismError(
                    f"Token #{i} non-IDENT text mismatch: orig={ot.text!r} vs new={nt.text!r}"
                )
            continue

        orole = orig_analysis.token_roles.get(i)
        nrole = new_analysis.token_roles.get(i)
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

    # Mandatory 1-to-1 binding-graph isomorphism proof!
    prove_binding_isomorphism(tokens, analysis, emitted, is_places_file=is_places_file)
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
        if role[0] == "GLOBAL" and isinstance(role[1], str) and (
            role[1].startswith("__os_s") or role[1].startswith("__os_h")
        ):
            raise MinifierError(f"Hoisted temp identifier leaked as GLOBAL: {role[1]!r}")


def _build_pass3_candidate(
    src: str,
    headroom_stats: dict,
    max_candidates: int | None = None,
) -> str | None:
    """Build a Pass 3 string/bool-pooled candidate (with overflow string table) preserving audit invariants."""
    tokens = tokenize_lua51(src)
    analysis = analyze_lua51(tokens, is_places_file=False)

    loc_budget = max(0, ROLLBACK_MAX_LOC - 5 - max(headroom_stats["maxLoc"], headroom_stats["maxLocVars"]))
    uv_budget = max(0, ROLLBACK_MAX_UV51 - 3 - headroom_stats["maxUps"])
    if loc_budget <= 0:
        return None

    # Identify func_id for every token so bool pooling respects per-closure upvalue budgets too
    bool_refs: dict[str, list[tuple[int, int]]] = {"true": [], "false": []}
    # Compute token -> func_id quickly by tracking bindings/functions? Use conservative top+inner estimate:
    # Check if bool tokens appear inside inner functions (after any 'function' keyword).
    # Note: Fengari rollback enforces exact per-proto uv51 <= 55 regardless!
    first_fn_idx = next((i for i, t in enumerate(tokens) if t.kind == "KW" and t.text == "function"), len(tokens))
    for i, t in enumerate(tokens):
        if t.kind == "KW" and t.text in ("true", "false"):
            bool_refs[t.text].append((i, 1 if i > first_fn_idx else 0))

    # Group non-protected string occurrences by exact raw literal text
    by_lit: dict[str, list[StringRef]] = defaultdict(list)
    for ref in analysis.string_refs:
        if ref.tok_idx in analysis.protected_string_tokens:
            continue
        by_lit[ref.raw_text].append(ref)

    # Rank string candidates by net byte savings assuming 2-char minified local name
    ranked_strings: list[tuple[int, str, list[StringRef]]] = []
    for raw_lit, refs in by_lit.items():
        if len(refs) < 2:
            continue
        lit_len = len(raw_lit)
        bare_penalty = sum(2 for r in refs if r.is_bare_arg)
        savings = (lit_len - 2) * len(refs) - bare_penalty - (lit_len + 4)
        if savings >= 4:
            ranked_strings.append((savings, raw_lit, refs))
    ranked_strings.sort(key=lambda item: (-item[0], item[1]))

    # Choose individual locals: optional bools (true/false) + top repeated strings
    func_uv_added: Counter[int] = Counter()
    used_locs = 0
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
    replace_text: dict[int, str] = {}
    replace_kind: dict[int, str] = {}
    expected_refs: dict[str, int] = {}

    # 1. Optional bool pooling (only when clearly net-positive and within uv/loc budget)
    for bkw in ("false", "true"):
        b_list = bool_refs[bkw]
        b_sav = (len(bkw) - 1) * len(b_list) - (len(bkw) + 3)
        if b_sav >= 8 and used_locs < loc_budget and (max_candidates is None or used_locs < max_candidates):
            uses_inner = any(fid > 0 for _, fid in b_list)
            if not uses_inner or uv_budget >= 1:
                vname = next_temp("__os_s")
                decl_names.append(vname)
                decl_exprs.append(bkw)
                expected_refs[vname] = len(b_list)
                for tidx, _ in b_list:
                    replace_text[tidx] = vname
                    replace_kind[tidx] = "IDENT"
                used_locs += 1
                if uses_inner:
                    uv_budget = max(0, uv_budget - 1)

    # 2. Individual string locals (reserve 1 local slot for overflow string table if many strings remain)
    indiv_cap = loc_budget - used_locs
    if max_candidates is not None:
        indiv_cap = min(indiv_cap, max(0, max_candidates - used_locs))

    need_overflow_slot = len(ranked_strings) > indiv_cap + 1 and indiv_cap >= 2
    indiv_limit = indiv_cap - (1 if need_overflow_slot else 0)

    leftover_strings: list[tuple[str, list[StringRef]]] = []
    indiv_chosen = 0
    for _, raw_lit, refs in ranked_strings:
        inner_funcs = {r.func_id for r in refs if r.func_id > 0}
        can_indiv = (
            indiv_chosen < indiv_limit
            and all(func_uv_added[fid] + 1 <= uv_budget for fid in inner_funcs)
        )
        if can_indiv:
            for fid in inner_funcs:
                func_uv_added[fid] += 1
            vname = next_temp("__os_s")
            decl_names.append(vname)
            decl_exprs.append(raw_lit)
            expected_refs[vname] = len(refs)
            for r in refs:
                if r.is_bare_arg:
                    replace_text[r.tok_idx] = f"({vname})"
                else:
                    replace_text[r.tok_idx] = vname
                    replace_kind[r.tok_idx] = "IDENT"
            indiv_chosen += 1
            used_locs += 1
        else:
            leftover_strings.append((raw_lit, refs))

    # 3. Overflow string table: pack remaining profitable strings into 1 local table (__os_st)
    if leftover_strings and used_locs < loc_budget and (max_candidates is None or used_locs < max_candidates):
        overflow_entries: list[tuple[int, str, list[StringRef]]] = []
        total_ov_savings = 0
        ov_funcs: set[int] = set()
        for raw_lit, refs in leftover_strings:
            slot_idx = len(overflow_entries) + 1
            # Cost of a[1] = 4 B (1..9), a[10] = 5 B (10..99), a[100] = 6 B
            idx_cost = 4 if slot_idx < 10 else (5 if slot_idx < 100 else 6)
            bare_penalty = sum(2 for r in refs if r.is_bare_arg)
            net = (len(raw_lit) - idx_cost) * len(refs) - bare_penalty - (len(raw_lit) + 1)
            if net >= 2:
                cand_funcs = {r.func_id for r in refs if r.func_id > 0}
                if all(func_uv_added[fid] + 1 <= uv_budget for fid in cand_funcs):
                    overflow_entries.append((slot_idx, raw_lit, refs))
                    total_ov_savings += net
                    ov_funcs.update(cand_funcs)
        if len(overflow_entries) >= 2 and total_ov_savings >= 10:
            tname = next_temp("__os_s")
            tbl_literal = "{" + ",".join(lit for _, lit, _ in overflow_entries) + "}"
            decl_names.append(tname)
            decl_exprs.append(tbl_literal)
            total_ov_refs = 0
            for slot_idx, _, refs in overflow_entries:
                for r in refs:
                    expr = f"{tname}[{slot_idx}]"
                    replace_text[r.tok_idx] = f"({expr})" if r.is_bare_arg else expr
                    total_ov_refs += 1
            expected_refs[tname] = total_ov_refs
            for fid in ov_funcs:
                func_uv_added[fid] += 1
            used_locs += 1

    if not decl_names:
        return None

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
    decl_lhs = ",".join(decl_names)
    decl_rhs = ",".join(decl_exprs)
    sep = ""
    if body and decl_exprs[-1] in ("true", "false") and (body[0].isalnum() or body[0] == "_"):
        sep = " "
    candidate = f"local {decl_lhs}={decl_rhs}{sep}{body}"
    _verify_hoisted_bindings(candidate, expected_refs)
    return candidate


def pass3_string_pooling(
    src: str,
    is_places_file: bool = False,
    headroom_stats: dict | None = None,
    use_fengari: bool = True,
) -> str:
    """Pass 3: Headroom-gated string pooling with automatic Fengari ceiling rollback."""
    if is_places_file:
        return src

    if headroom_stats is None and use_fengari:
        res = probe_fengari_batch({"chunk.lua": src})
        headroom_stats = res.get("chunk.lua") if res else None

    if not _fengari_has_headroom(headroom_stats):
        return src

    assert headroom_stats is not None
    candidate = _build_pass3_candidate(src, headroom_stats)
    if candidate is None:
        return src

    if use_fengari:
        check = probe_fengari_batch({"chunk.lua": candidate})
        stats = check.get("chunk.lua") if check else None
        if not _fengari_within_rollback_limits(stats):
            # Retry once with half as many pooled strings before full rollback
            tokens = tokenize_lua51(src)
            half_cap = max(1, (ROLLBACK_MAX_LOC - 5 - headroom_stats["maxLocVars"]) // 2)
            _ = tokens
            candidate2 = _build_pass3_candidate(src, headroom_stats, max_candidates=half_cap)
            if candidate2 is not None and candidate2 != candidate:
                check2 = probe_fengari_batch({"chunk.lua": candidate2})
                stats2 = check2.get("chunk.lua") if check2 else None
                if _fengari_within_rollback_limits(stats2):
                    return candidate2
            return src
    return candidate


def _build_pass4_candidate(
    src: str,
    headroom_stats: dict,
    max_candidates: int | None = None,
) -> str | None:
    """Build a Pass 4 pure Lua 5.1 stdlib-hoisted candidate."""
    tokens = tokenize_lua51(src)
    analysis = analyze_lua51(tokens, is_places_file=False)

    by_name: dict[str, list[StdlibRef]] = defaultdict(list)
    for ref in analysis.stdlib_refs:
        by_name[ref.canon_name].append(ref)

    ranked: list[tuple[int, str, list[StdlibRef]]] = []
    for cname, refs in by_name.items():
        if len(refs) < 2:
            continue
        clen = len(cname)
        savings = (clen - 2) * len(refs) - (clen + 4)
        if savings >= 4:
            ranked.append((savings, cname, refs))

    if not ranked:
        return None

    ranked.sort(key=lambda item: (-item[0], item[1]))

    loc_budget = max(0, ROLLBACK_MAX_LOC - 5 - max(headroom_stats["maxLoc"], headroom_stats["maxLocVars"]))
    uv_budget = max(0, ROLLBACK_MAX_UV51 - 3 - headroom_stats["maxUps"])
    cap = min(loc_budget, len(ranked))
    if max_candidates is not None:
        cap = min(cap, max_candidates)
    if cap <= 0:
        return None

    func_uv_added: Counter[int] = Counter()
    chosen: list[tuple[str, list[StdlibRef]]] = []
    for _, cname, refs in ranked:
        if len(chosen) >= cap:
            break
        inner_funcs = {r.func_id for r in refs if r.func_id > 0}
        if any(func_uv_added[fid] + 1 > uv_budget for fid in inner_funcs):
            continue
        for fid in inner_funcs:
            func_uv_added[fid] += 1
        chosen.append((cname, refs))

    if not chosen:
        return None

    existing_idents = {t.text for t in tokens if t.kind == "IDENT"}
    temp_names: list[str] = []
    counter = 0
    for _ in chosen:
        while f"__os_h{counter}" in existing_idents:
            counter += 1
        temp_names.append(f"__os_h{counter}")
        counter += 1

    replace_text: dict[int, str] = {}
    replace_kind: dict[int, str] = {}
    drop_indices: set[int] = set()
    expected_refs: dict[str, int] = {}
    for var_name, (_, refs) in zip(temp_names, chosen):
        expected_refs[var_name] = len(refs)
        for r in refs:
            replace_text[r.start_idx] = var_name
            replace_kind[r.start_idx] = "IDENT"
            for drop_i in range(r.start_idx + 1, r.end_idx):
                drop_indices.add(drop_i)

    guards = set(analysis.statement_lparen_guards)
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
    decl_lhs = ",".join(temp_names)
    decl_rhs = ",".join(cname for cname, _ in chosen)
    prefix = f"local {decl_lhs}={decl_rhs}"
    sep = " " if body and (body[0].isalnum() or body[0] == "_") else ""
    candidate = prefix + sep + body
    _verify_hoisted_bindings(candidate, expected_refs)
    return candidate


def pass4_stdlib_hoisting(
    src: str,
    is_places_file: bool = False,
    headroom_stats: dict | None = None,
    use_fengari: bool = True,
) -> str:
    """Pass 4: Headroom-gated pure Lua 5.1 stdlib hoisting with automatic Fengari rollback."""
    if is_places_file:
        return src

    if headroom_stats is None and use_fengari:
        res = probe_fengari_batch({"chunk.lua": src})
        headroom_stats = res.get("chunk.lua") if res else None

    if not _fengari_has_headroom(headroom_stats):
        return src

    assert headroom_stats is not None
    candidate = _build_pass4_candidate(src, headroom_stats)
    if candidate is None:
        return src

    if use_fengari:
        check = probe_fengari_batch({"chunk.lua": candidate})
        stats = check.get("chunk.lua") if check else None
        if not _fengari_within_rollback_limits(stats):
            half_cap = max(1, (ROLLBACK_MAX_LOC - 5 - headroom_stats["maxLocVars"]) // 2)
            candidate2 = _build_pass4_candidate(src, headroom_stats, max_candidates=half_cap)
            if candidate2 is not None and candidate2 != candidate:
                check2 = probe_fengari_batch({"chunk.lua": candidate2})
                stats2 = check2.get("chunk.lua") if check2 else None
                if _fengari_within_rollback_limits(stats2):
                    return candidate2
            return src
    return candidate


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

    # Post-invariant check: every rawget/rawset(_G, ...) call must stay single-line
    for m in RAW_GLOBAL_CALL_CHECK_RE.finditer(final):
        # Scan forward to matching ')' and confirm zero newlines inside the call
        paren_pos = final.find("(", m.start())
        depth = 0
        i = paren_pos
        while i < len(final):
            ch = final[i]
            if ch in ('"', "'"):
                q = ch
                i += 1
                while i < len(final):
                    if final[i] == "\\":
                        i += 2
                        continue
                    if final[i] == q:
                        break
                    i += 1
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    if "\n" in final[m.start():i + 1]:
                        raise MinifierError("rawget/rawset(_G, ...) call spanned multiple lines")
                    break
            i += 1

    return final


def minify_lua_source(
    src: str,
    rel_posix: str = "",
    use_fengari: bool = True,
) -> str:
    """Run the full 5-pass lossless Lua 5.1 minifier on a single Lua source string."""
    is_places = rel_posix.replace("\\", "/").endswith("Core/Places.lua")
    s1 = pass1_strip_and_punct(src, is_places_file=is_places)
    s2 = pass2_alpha_rename(s1, is_places_file=is_places)
    s3 = pass3_string_pooling(s2, is_places_file=is_places, use_fengari=use_fengari)
    s4 = pass4_stdlib_hoisting(s3, is_places_file=is_places, use_fengari=use_fengari)
    s5 = pass5_bare_calls_and_recolor(s4, is_places_file=is_places)
    # Keep smaller of Pass 2 vs Pass 5 if Passes 3/4 did not save bytes after re-coloring
    if s3 != s2 or s4 != s3:
        s5_no_hoist = pass5_bare_calls_and_recolor(s2, is_places_file=is_places)
        if len(s5_no_hoist.encode("utf-8")) < len(s5.encode("utf-8")):
            return s5_no_hoist
    return s5


def minify_lua_batch(
    sources: dict[str, str],
    use_fengari: bool = True,
) -> dict[str, str]:
    """Run all 5 minifier passes across a dict of {rel_posix: src} using batched Fengari probes."""
    # Pass 1 + Pass 2 on every file
    p2: dict[str, str] = {}
    for rel, src in sources.items():
        is_places = rel.replace("\\", "/").endswith("Core/Places.lua")
        s1 = pass1_strip_and_punct(src, is_places_file=is_places)
        p2[rel] = pass2_alpha_rename(s1, is_places_file=is_places)

    # Batch Fengari headroom scan for Pass 3
    p3 = dict(p2)
    if use_fengari:
        stats_p2 = probe_fengari_batch(p2)
        if stats_p2 is not None:
            p3_cands: dict[str, str] = {}
            for rel, code in p2.items():
                if rel.endswith("Core/Places.lua"):
                    continue
                st = stats_p2.get(rel)
                if _fengari_has_headroom(st):
                    cand = _build_pass3_candidate(code, st)
                    if cand is not None:
                        p3_cands[rel] = cand
            if p3_cands:
                stats_p3 = probe_fengari_batch(p3_cands) or {}
                for rel, cand in p3_cands.items():
                    if _fengari_within_rollback_limits(stats_p3.get(rel)):
                        p3[rel] = cand
                    else:
                        # Retry once with half cap via single-file pass3 helper
                        p3[rel] = pass3_string_pooling(
                            p2[rel],
                            is_places_file=False,
                            headroom_stats=stats_p2.get(rel),
                            use_fengari=True,
                        )

    # Batch Fengari headroom scan for Pass 4
    p4 = dict(p3)
    if use_fengari:
        stats_p3_all = probe_fengari_batch(p3)
        if stats_p3_all is not None:
            p4_cands: dict[str, str] = {}
            for rel, code in p3.items():
                if rel.endswith("Core/Places.lua"):
                    continue
                st = stats_p3_all.get(rel)
                if _fengari_has_headroom(st):
                    cand = _build_pass4_candidate(code, st)
                    if cand is not None:
                        p4_cands[rel] = cand
            if p4_cands:
                stats_p4 = probe_fengari_batch(p4_cands) or {}
                for rel, cand in p4_cands.items():
                    if _fengari_within_rollback_limits(stats_p4.get(rel)):
                        p4[rel] = cand
                    else:
                        p4[rel] = pass4_stdlib_hoisting(
                            p3[rel],
                            is_places_file=False,
                            headroom_stats=stats_p3_all.get(rel),
                            use_fengari=True,
                        )

    # Pass 5 (bare-call paren strip + Pass 2 re-color + isomorphism proof)
    out: dict[str, str] = {}
    for rel, code in p4.items():
        is_places = rel.replace("\\", "/").endswith("Core/Places.lua")
        final = pass5_bare_calls_and_recolor(code, is_places_file=is_places)
        if code != p2[rel]:
            alt = pass5_bare_calls_and_recolor(p2[rel], is_places_file=is_places)
            if len(alt.encode("utf-8")) < len(final.encode("utf-8")):
                final = alt
        out[rel] = final

    # Final batch Fengari verification on emitted minified Lua (auto-fallback to Pass 5 over Pass 2 if needed)
    if use_fengari:
        final_stats = probe_fengari_batch(out)
        if final_stats is not None:
            for rel, st in final_stats.items():
                if not st.get("compile_ok"):
                    raise MinifierError(f"Fengari compile error in minified {rel}: {st.get('error')}")
                if not _fengari_within_rollback_limits(st) and p4[rel] != p2[rel]:
                    is_places = rel.replace("\\", "/").endswith("Core/Places.lua")
                    out[rel] = pass5_bare_calls_and_recolor(p2[rel], is_places_file=is_places)

    return out


# =============================================================================
# 5. Manifest Validation, .pkgmeta Cross-Check, SHA-256 Parity & Deterministic ZIP
# =============================================================================

@dataclass
class PkgmetaInfo:
    package_as: str
    move_folders: dict[str, str]
    ignore: list[str]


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
            if stripped.startswith("package-as:"):
                package_as = stripped.split(":", 1)[1].strip()
                section = ""
            elif stripped == "move-folders:":
                section = "move-folders"
            elif stripped == "ignore:":
                section = "ignore"
            else:
                section = ""
        else:
            if section == "ignore" and stripped.startswith("-"):
                entry = stripped[1:].strip().strip("\"'")
                if entry:
                    ignore.append(entry)
            elif section == "move-folders" and ":" in stripped:
                k, v = stripped.split(":", 1)
                move_folders[k.strip()] = v.strip()

    return PkgmetaInfo(package_as=package_as, move_folders=move_folders, ignore=ignore)


def _matches_pkgmeta_ignore(rel_posix: str, ignore_entries: list[str]) -> bool:
    """Check if a manifest relative path under OpenSummon/ matches any .pkgmeta ignore entry."""
    candidates = (rel_posix, f"OpenSummon/{rel_posix}")
    for ign in ignore_entries:
        pat = ign.strip("/").replace("\\", "/")
        if not pat:
            continue
        for cand in candidates:
            if cand == pat or cand.startswith(pat + "/"):
                return True
    return False


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def collect_manifest(source_dir: Path, pkgmeta_path: Path | None = None) -> tuple[list[str], list[str], list[str]]:
    """Validate and return (lua_rels, verbatim_rels, all_24_rels) in deterministic POSIX form."""
    toc_path = source_dir / "OpenSummon.toc"
    bindings_path = source_dir / "Bindings.xml"
    media_dir = source_dir / "Media"

    if not toc_path.is_file():
        raise MinifierError(f"Missing OpenSummon.toc in {source_dir}")
    if not bindings_path.is_file():
        raise MinifierError(f"Missing Bindings.xml in {source_dir}")

    toc_text = normalize_lf(toc_path.read_text(encoding="utf-8"))
    toc_entries = [
        line.strip().replace("\\", "/")
        for line in toc_text.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    if not toc_entries:
        raise MinifierError("OpenSummon.toc lists no Lua files")

    toc_set = set(toc_entries)
    if "Bindings.xml" in toc_set:
        raise MinifierError("OpenSummon.toc must NOT list Bindings.xml")

    for rel in toc_entries:
        if not rel.lower().endswith(".lua"):
            raise MinifierError(f"OpenSummon.toc lists non-Lua file: {rel}")
        if not (source_dir / rel).is_file():
            raise MinifierError(f"TOC Lua file missing on disk: {rel}")

    disk_lua = {p.relative_to(source_dir).as_posix() for p in source_dir.rglob("*.lua")}
    orphans = sorted(disk_lua - toc_set)
    if orphans:
        raise MinifierError(f"Orphan Lua files not listed in OpenSummon.toc: {', '.join(orphans)}")

    if len(toc_entries) != 20:
        raise MinifierError(f"Expected 20 TOC Lua files, found {len(toc_entries)}")

    media_rels: list[str] = []
    for name in EXPECTED_MEDIA:
        mp = media_dir / name
        if not mp.is_file():
            raise MinifierError(f"Missing required texture: Media/{name}")
        media_rels.append(f"Media/{name}")

    verbatim_rels = ["OpenSummon.toc", "Bindings.xml"] + media_rels
    all_rels = sorted(verbatim_rels + toc_entries)
    if len(all_rels) != EXPECTED_MANIFEST_COUNT:
        raise MinifierError(
            f"Expected {EXPECTED_MANIFEST_COUNT} manifest entries, got {len(all_rels)}"
        )

    # Cross-check against .pkgmeta ignore: rules when available
    if pkgmeta_path is not None and pkgmeta_path.is_file():
        pm = parse_pkgmeta(pkgmeta_path)
        if pm.package_as and pm.package_as != "OpenSummon":
            raise MinifierError(f".pkgmeta package-as mismatch: expected 'OpenSummon', got {pm.package_as!r}")
        for rel in all_rels:
            if _matches_pkgmeta_ignore(rel, pm.ignore):
                raise MinifierError(f"Manifest entry {rel!r} is excluded by .pkgmeta ignore list")

    return toc_entries, verbatim_rels, all_rels


def write_deterministic_zip(addon_dir: Path, manifest_rels: list[str], zip_path: Path) -> int:
    """Create a deterministic 24-entry DEFLATE ZIP under OpenSummon/ with POSIX slashes & fixed timestamps."""
    zip_path.parent.mkdir(parents=True, exist_ok=True)
    sorted_rels = sorted(r.replace("\\", "/") for r in manifest_rels)
    if len(sorted_rels) != EXPECTED_MANIFEST_COUNT:
        raise MinifierError(f"ZIP requires exactly {EXPECTED_MANIFEST_COUNT} entries, got {len(sorted_rels)}")

    with zipfile.ZipFile(zip_path, mode="w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for rel in sorted_rels:
            src_file = addon_dir / rel
            data = src_file.read_bytes()
            arcname = f"OpenSummon/{rel}"
            zi = zipfile.ZipInfo(filename=arcname, date_time=FIXED_ZIP_DATE_TIME)
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.create_system = 3  # Unix for cross-platform determinism
            zi.external_attr = 0o644 << 16
            zf.writestr(zi, data)

    # Verify archive count & entry names
    with zipfile.ZipFile(zip_path, mode="r") as zf:
        names = zf.namelist()
        if len(names) != EXPECTED_MANIFEST_COUNT:
            raise MinifierError(f"ZIP entry count verification failed: {len(names)} != {EXPECTED_MANIFEST_COUNT}")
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
        out_lua = minify_lua_batch(raw_lua, use_fengari=use_fengari)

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
        help=f"Exit non-zero if LF-normalized TOC+Bindings+20 Lua >= {MAX_RELEASE_CODE_BYTES} B (600 KiB).",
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

    source_dir = args.source.resolve()
    pkgmeta = PKGMETA_PATH if PKGMETA_PATH.is_file() else None

    if not args.check and not args.in_place:
        out_dir = (args.out if args.out is not None else DEFAULT_OUT_DIR).resolve()
        if out_dir == source_dir:
            print(
                f"ERROR: --out ({out_dir}) matches --source ({source_dir}). "
                "Pass --in-place explicitly to mutate source.",
                file=sys.stderr,
            )
            return 2
    else:
        out_dir = source_dir if args.in_place else None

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
                    f">= strict release budget {MAX_RELEASE_CODE_BYTES} B (600.0 KiB).",
                    file=sys.stderr,
                )
                return 1

            # Determine where verification runs (temp stage_dir for --check, final out_dir otherwise)
            verify_target = stage_dir

            if not args.check:
                assert out_dir is not None
                if args.in_place:
                    # Copy validated staged files over source_dir atomically per file
                    for rel in stats["all_rels"]:
                        src_f = stage_dir / rel
                        dst_f = out_dir / rel
                        dst_f.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copyfile(src_f, dst_f)
                else:
                    if out_dir.exists():
                        shutil.rmtree(out_dir)
                    shutil.copytree(stage_dir, out_dir)
                verify_target = out_dir

            if args.zip_path is not None and not args.check:
                zip_count = write_deterministic_zip(verify_target, stats["all_rels"], args.zip_path.resolve())
                print(f"ZIP: {args.zip_path} ({zip_count} entries, deterministic DEFLATE)")

            do_verify = args.verify or args.check
            if do_verify:
                v_ok, v_msgs = run_verification(verify_target, skip_minify=args.skip_minify)
                for msg in v_msgs:
                    print(msg)
                if not v_ok:
                    return 1

            mode_label = "skip-minify" if args.skip_minify else "minified"
            dest_label = "(dry-run temp; 0 files written)" if args.check else str(out_dir)
            delta = code_bytes - source_code_bytes
            print(
                f"PACKAGE OK [{mode_label}]: {len(stats['all_rels'])} files "
                f"(20 Lua + TOC + Bindings.xml + 2 TGAs SHA-256 verified), "
                f"code={code_bytes} B ({code_bytes / 1024:.1f} KiB / 600.0 KiB, "
                f"source={source_code_bytes} B, delta={delta:+d} B) -> {dest_label}"
            )
            return 0
    except MinifierError as exc:
        print(f"PACKAGE FAILED: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
