#!/usr/bin/env python3
"""Adversarial Lua 5.1 minifier & packager unit tests for scripts/package_addon.py."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import package_addon as pkg  # noqa: E402

FENGARI_EXEC_JS = r"""
const fs = require("fs");
const payload = JSON.parse(fs.readFileSync(0, "utf8"));
const fengari = require(payload.fengariPath);
const { lua, lauxlib, lualib, to_luastring, to_jsstring } = fengari;

const L = lauxlib.luaL_newstate();
lualib.luaL_openlibs(L);
try {
  const st = lauxlib.luaL_loadbuffer(L, to_luastring(payload.code), null, to_luastring("@test.lua"));
  if (st !== lua.LUA_OK) {
    process.stdout.write(JSON.stringify({ ok: false, stage: "load", error: lua.lua_tojsstring(L, -1) }));
    process.exit(0);
  }
  const pst = lua.lua_pcall(L, 0, lua.LUA_MULTRET, 0);
  if (pst !== lua.LUA_OK) {
    process.stdout.write(JSON.stringify({ ok: false, stage: "run", error: lua.lua_tojsstring(L, -1) }));
    process.exit(0);
  }
  const n = lua.lua_gettop(L);
  const vals = [];
  for (let i = 1; i <= n; i++) {
    const t = lua.lua_type(L, i);
    if (t === lua.LUA_TNIL) vals.push(null);
    else if (t === lua.LUA_TBOOLEAN) vals.push(Boolean(lua.lua_toboolean(L, i)));
    else if (t === lua.LUA_TNUMBER) vals.push(lua.lua_tonumber(L, i));
    else if (t === lua.LUA_TSTRING) vals.push(lua.lua_tojsstring(L, i));
    else vals.push(`<${to_jsstring(lua.lua_typename(L, t))}>`);
  }
  process.stdout.write(JSON.stringify({ ok: true, values: vals }));
} finally {
  lua.lua_close(L);
}
"""


def run_lua_in_fengari(code: str) -> list:
    """Execute a Lua chunk in Fengari and return its list of return values."""
    proc = subprocess.run(
        ["node", "-e", FENGARI_EXEC_JS],
        input=json.dumps({"fengariPath": str(pkg.FENGARI_DIR), "code": code}),
        capture_output=True,
        text=True,
        encoding="utf-8",
        check=True,
    )
    res = json.loads(proc.stdout)
    if not res.get("ok"):
        raise AssertionError(
            f"Fengari {res.get('stage')} error: {res.get('error')}\n--- CODE ---\n{code}"
        )
    return res["values"]


def run_chunks_with_shared_os(chunks: list[str]) -> list:
    """Load each chunk like a WoW addon file (`...` = addonName, OS) and return the last chunk's values."""
    parts = ["local OS = {}", "local r"]
    for code in chunks:
        level = "=" * 6
        assert f"]{level}]" not in code
        parts.append(f"r = {{assert(load([{level}[{code}]{level}]))('OpenSummon', OS)}}")
    parts.append("return (table.unpack or unpack)(r)")
    return run_lua_in_fengari("\n".join(parts))


class TestMinifierAdversarialFixtures(unittest.TestCase):
    """Covers all 12 mandatory checklist §2.3 adversarial Lua 5.1 fixtures and invariants."""

    def assert_runtime_parity(self, src: str, rel_posix: str = "Test.lua", expected=None) -> str:
        orig_res = run_lua_in_fengari(src)
        if expected is not None:
            self.assertEqual(orig_res, expected, f"Fixture expectation mismatch: {orig_res}")
        minified = pkg.minify_lua_source(src, rel_posix=rel_posix, use_fengari=True)
        self.assertNotIn("\r", minified)
        min_res = run_lua_in_fengari(minified)
        self.assertEqual(
            min_res,
            orig_res,
            f"Runtime divergence!\nORIG={orig_res}\nMIN={min_res}\n--- MINIFIED ---\n{minified}",
        )
        return minified

    # Fixture 1: local x = x + 1 (RHS outer binding vs LHS new binding)
    def test_01_local_rhs_outer_binding_before_lhs_scope(self) -> None:
        src = """
        local x = 10
        local function compute()
          local x = x + 1
          local y = x * 2
          local x = x + y
          return x
        end
        local a, b = 3, 7
        local a, b = b, a + 1
        return compute(), a, b, x
        """
        self.assert_runtime_parity(src, expected=[33, 7, 4, 10])

    # Fixture 2: local function f(n) recursive self-binding
    def test_02_local_function_recursive_self_binding(self) -> None:
        src = """
        local function fact(n)
          return n > 0 and n + fact(n - 1) or 0
        end
        local function f(n)
          return n > 0 and f(n - 1) or 0
        end
        return fact(5), f(4)
        """
        self.assert_runtime_parity(src, expected=[15, 0])

    # Fixture 3: repeat local a = 1 until a == 1 (body local live in until cond)
    def test_03_repeat_until_body_local_scope(self) -> None:
        src = """
        local outer = 100
        local sum = 0
        local steps = 0
        repeat
          local a = 1
          steps = steps + a
          sum = sum + outer
          local done = (steps >= 3)
        until a == 1 and done and outer == 100
        return steps, sum, outer
        """
        self.assert_runtime_parity(src, expected=[3, 300, 100])

    # Fixture 4: numeric & generic for loops (bounds/iter evaluated in outer scope)
    def test_04_numeric_and_generic_for_loops(self) -> None:
        src = """
        local i = 1
        local total = 0
        for i = i, i + 2 do
          total = total + i
        end
        local t = { alpha = 10, beta = 20 }
        local k, v = "outer_k", 99
        local gsum = 0
        for k, v in pairs(t) do
          gsum = gsum + v + #k
        end
        return i, total, gsum, k, v
        """
        self.assert_runtime_parity(src, expected=[1, 6, 39, "outer_k", 99])

    # Fixture 5: ---[[ line comment (NOT long comment!) + --[==[...]==] + [=[...]=]
    def test_05_triple_dash_line_comment_and_nested_long_brackets(self) -> None:
        src = """
        ---[[
        local active = 42
        --]]
        --[==[
        local dead = 999
        --[=[ nested inner ]=]
        ]==]
        local longStr = [=[hello [[world]] ]=]
        local escaped = "quote:\\" slash:\\\\ end"
        local hexVal = 0x10
        local expVal = 1.5e2
        return active, longStr, escaped, hexVal, expVal
        """
        minified = self.assert_runtime_parity(
            src, expected=[42, "hello [[world]] ", 'quote:" slash:\\ end', 16, 150]
        )
        self.assertNotIn("dead", minified)
        self.assertNotIn("999", minified)

    # Fixture 6: - -x unary minus separation (must NEVER collapse into --x comment!)
    def test_06_unary_minus_separation(self) -> None:
        src = """
        local val = 7
        local a = - -val
        local b = 10 - -val
        local c = -(-val)
        return a, b, c
        """
        minified = self.assert_runtime_parity(src, expected=[7, 17, 7])
        self.assertNotIn("--", minified)
        self.assertIn("- -", minified)

    # Fixture 7: Statement-leading \n(function() return 1 end)() must keep ;( guard for Lua 5.1
    def test_07_statement_leading_lparen_semicolon_guard(self) -> None:
        src = """
        local count = 0
        local function bump()
          count = count + 1
          return count
        end
        local zero = 0
        (function() count = count + 10 end)()
        local first = bump()
        ;(function() count = count + 100 end)()
        return zero, first, count
        """
        minified = self.assert_runtime_parity(src, expected=[0, 11, 111])
        # Both statement-leading IIFEs after prior statements MUST have ';(' guards!
        self.assertEqual(minified.count(";(function()"), 2, f"Missing ';(' guard in: {minified}")

        # Lua 5.1-invalid ambiguous newline '\n(' after a prefixexp MUST raise LuaSyntaxError
        # (never silently rewrite to ';(' or emit broken a=a;('hi'))
        for invalid_51 in (
            "local x = 0\nlocal function f() x = 1 return x end\nlocal y = f()\n(function() x = x + 5 end)()\nreturn y, x",
            "local function f(x) return x end\nlocal a = f\n('hi')\nreturn a",
            "local function f() return function() end end\n(f)()\n(function() end)()",
        ):
            with self.assertRaises(pkg.LuaSyntaxError, msg=f"Should reject Lua 5.1 ambiguous newline '(':\n{invalid_51}"):
                pkg.minify_lua_source(invalid_51, use_fengari=True)

        # Valid Lua 5.1 with explicit ';' separator preserves ';(' with full runtime parity
        valid_semi = (
            "local x = 0\nlocal function f() x = 1 return x end\n"
            "local y = f()\n;(function() x = x + 5 end)()\nreturn y, x"
        )
        min_semi = self.assert_runtime_parity(valid_semi, expected=[1, 6])
        self.assertIn(";(function()", min_semi)

        # Token.end_line: multi-line string before '(' on closing line MUST stay a chained call (never ';(')
        ml_chain = (
            "local function g() return 7 end\n"
            "local function f(s) return function(fn) return function() return #s + fn() end end end\n"
            "return f[[a\nb]](g)(), f([[a\nb]])(g)(), f(\"a\\\nb\")(g)()"
        )
        min_ml = self.assert_runtime_parity(ml_chain, expected=[10, 10, 10])
        self.assertNotIn(";(", min_ml)

        # Standalone pass2_alpha_rename on raw Lua with valid '\n(' after non-prefixexp must pass isomorphism
        raw_p2 = "local x = 1\n(function() return x end)()"
        p2_out = pkg.pass2_alpha_rename(raw_p2)
        self.assertIn(";(function()", p2_out)
        self.assertEqual(run_lua_in_fengari("local r=0 " + p2_out), [])

        # Ensure we do NOT emit illegal Lua 5.1 leading ';' at start of chunk
        top_iife = "(function() return 123 end)()"
        min_top = pkg.minify_lua_source(top_iife, use_fengari=True)
        self.assertFalse(min_top.startswith(";"), f"Illegal leading ';' in Lua 5.1: {min_top}")
        self.assertEqual(run_lua_in_fengari("return " + min_top), [123])

    # Fixture 8: Implicit colon self vs explicit self (including function obj:shadow(self))
    def test_08_implicit_colon_self_vs_explicit_self(self) -> None:
        src = """
        local obj = { x = 11, y = 22 }
        function obj:foo(delta)
          return self.x + delta
        end
        function obj.bar(self, delta)
          return self.y + delta
        end
        function obj:shadow(self)
          return self.z
        end
        return obj:foo(4), obj.bar(obj, 5), obj:shadow({ z = 99 })
        """
        minified = self.assert_runtime_parity(src, expected=[15, 27, 99])
        # Implicit colon self MUST remain 'self' inside obj:foo
        self.assertRegex(minified, r":foo\([^)]*\)return self\.x\+")
        # Explicit 'self' parameter in obj.bar(self, delta) should be alpha-renamed
        self.assertNotRegex(minified, r"\.bar\(self,")

    # Fixture 9: preserve_names (OS, CATALOG, P, hv, hc) + .field / :method / { k = v } never renamed
    def test_09_preserve_names_and_fields_methods_table_keys(self) -> None:
        src = """
        local OS = {}
        local hv, hc = 0, {}
        local function P(k) return { key = k } end
        local CATALOG = { P("org") }
        function OS.SmarterFilter(input)
          hv = hv + 1
          hc[input] = true
          return hv, hc[input], CATALOG[1].key
        end
        local obj = { fieldName = 5 }
        function obj:methodName()
          return self.fieldName
        end
        local a, b, c = OS.SmarterFilter("x")
        local u1, u2 = debug.getupvalue(OS.SmarterFilter, 1), debug.getupvalue(OS.SmarterFilter, 2)
        return a, b, c, obj:methodName(), u1, u2
        """
        minified = self.assert_runtime_parity(
            src, expected=[1, True, "org", 5, "hv", "hc"]
        )
        for kept in ("OS", "CATALOG", "P", "hv", "hc", "fieldName", "methodName", "SmarterFilter"):
            self.assertRegex(minified, rf"\b{re.escape(kept)}\b", f"Expected {kept} preserved in {minified}")

    # Fixture 10: Places.lua CATALOG column-0 \n}, double quotes, P(...) parens retained
    def test_10_places_catalog_and_p_calls_preserved(self) -> None:
        src = """
        local _, OS = ...
        local function P(k, n, d, f, z, a)
          return { key = k, name = n, kind = d, faction = f, zone = z, aliases = a or {} }
        end
        local CATALOG = {
          -- sample comment
          P("orgrimmar", "Orgrimmar", "capital", "H", "Durotar", { "org", "og" }),
          P("a", "A", "town", "N", "Z", { "al" }),
        }
        return #CATALOG, CATALOG[2].key, CATALOG[2].aliases[1]
        """
        minified = self.assert_runtime_parity(
            src, rel_posix="Core/Places.lua", expected=[2, "a", "al"]
        )
        # Verify exact fairness_audit.py CATALOG regex & P(...) 5-arg double-quoted call regex
        cat_m = re.search(r"\blocal\s+CATALOG\s*=\s*\{(.*?)\r?\n\}", minified, re.DOTALL)
        self.assertIsNotNone(cat_m, f"CATALOG column-0 \\n}} regex failed on:\n{minified}")
        p_re = re.compile(
            r'P\(\s*"([^"]+)"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"'
            r'(?:\s*,\s*\{([^}]*)\})?\s*\)'
        )
        matches = list(p_re.finditer(cat_m.group(1)))
        self.assertEqual(len(matches), 2)
        self.assertEqual(matches[1].group(1), "a")

    # Fixture 11: rawget/rawset(_G, ...) single-line and un-pooled allowlist string preservation
    def test_11_rawget_rawset_single_line_and_unpooled(self) -> None:
        src = """
        _G.ChatFrame1 = "cf1"
        local repeat1 = "ChatFrame"
        local repeat2 = "ChatFrame"
        local repeat3 = "ChatFrame"
        local b1 = "BINDING_NAME_CLICK OpenSummonCastButton:LeftButton"
        local b2 = "BINDING_NAME_CLICK OpenSummonCastButton:LeftButton"
        local i = 1
        local frame = rawget(
          _G,
          "ChatFrame" .. i
        )
        rawset(
          _G,
          "BINDING_NAME_CLICK OpenSummonCastButton:LeftButton",
          "Driver Summon / Next Action"
        )
        return frame, _G["BINDING_NAME_CLICK OpenSummonCastButton:LeftButton"], repeat1, repeat2, repeat3, b1, b2
        """
        minified = self.assert_runtime_parity(
            src,
            expected=[
                "cf1",
                "Driver Summon / Next Action",
                "ChatFrame",
                "ChatFrame",
                "ChatFrame",
                "BINDING_NAME_CLICK OpenSummonCastButton:LeftButton",
                "BINDING_NAME_CLICK OpenSummonCastButton:LeftButton",
            ],
        )
        # Verify exact fairness_audit.py RAW_GLOBAL_CALL_PATTERN & allowlist match!
        raw_any = re.compile(r"\braw(?:get|set)\s*\(\s*\(*\s*_G\b")
        raw_call = re.compile(r"\braw(?:get|set)\s*\(\s*\(*\s*_G\s*\)*\s*,\s*([^,\)\n]+)")
        allow = (
            re.compile(r"""^["']ChatFrame["']\s*\.\."""),
            re.compile(r"""^["']BINDING_NAME_CLICK\s+"""),
        )
        found = list(raw_any.finditer(minified))
        self.assertEqual(len(found), 2)
        for m in found:
            cm = raw_call.match(minified, m.start())
            self.assertIsNotNone(cm, f"Multi-line rawget/rawset in: {minified}")
            arg2 = cm.group(1).strip()
            self.assertTrue(
                any(pat.match(arg2) for pat in allow),
                f"rawget/rawset arg2 pooled or mangled: {arg2!r} in {minified}",
            )

    # Fixture 12: OS.VERSION = "0.5.2" un-pooled preservation
    def test_12_os_version_unpooled_preservation(self) -> None:
        src = """
        local OS = {}
        OS.VERSION = "0.5.2"
        local a = "0.5.2"
        local b = "0.5.2"
        local c = "0.5.2"
        local d = "0.5.2"
        local e = "0.5.2"
        return OS.VERSION, a, b, c, d, e
        """
        minified = self.assert_runtime_parity(
            src, expected=["0.5.2", "0.5.2", "0.5.2", "0.5.2", "0.5.2", "0.5.2"]
        )
        m = re.search(r"""\bOS\.VERSION\s*=\s*(["'])([^"']+)\1""", minified)
        self.assertIsNotNone(m, f"OS.VERSION string literal was pooled or renamed:\n{minified}")
        self.assertEqual(m.group(2), "0.5.2")

    # Additional invariants: bare-call strip skips load(), number norm skips 0*, trailing table sep, isomorphism guard
    def test_13_bare_call_strip_skips_load_and_preserves_zero_numbers(self) -> None:
        src = """
        local function takeStr(s) return s .. "!" end
        local function takeTbl(t) return t.a + t.b end
        local obj = { SetAlpha = function(self, v) return v end }
        local alpha = obj:SetAlpha(0.50)
        local zeroInt = 0
        local zeroFloat = 0.00
        local intVal = 1000
        local t = { a = 1, b = 2, }
        local s = takeStr("hello")
        local n = takeTbl({ a = 3, b = 4, })
        local function dummy() return; end
        dummy()
        return alpha, zeroInt, zeroFloat, tostring(intVal), t.a, s, n
        """
        minified = self.assert_runtime_parity(
            src, expected=[0.5, 0, 0.0, "1000", 1, "hello!", 7]
        )
        # Bare-call parens stripped for takeStr("hello") and takeTbl({...})
        self.assertIn('"hello"', minified)
        self.assertNotIn('("hello")', minified)
        self.assertNotIn("({", minified)
        # Number normalization: 0.50 -> .5, while 0 and 0.00 remain untouched and 1000 stays integer
        self.assertIn(".5", minified)
        self.assertIn("0.00", minified)
        # Ensure load("x") is NEVER stripped to load"x"
        load_src = 'local function check(flag) if flag then return load("return 1") end return 0 end return check(false)'
        min_load = pkg.minify_lua_source(load_src, use_fengari=True)
        self.assertIn('load("return 1")', min_load)

    def test_14_pass3_pooling_pass4_hoisting_and_rollback(self) -> None:
        # High-headroom chunk with repeated long strings & repeated math.floor/string.format
        src = """
        local function work(x)
          local s1 = "a_very_long_repeated_protocol_string_token"
          local s2 = "a_very_long_repeated_protocol_string_token"
          local s3 = "a_very_long_repeated_protocol_string_token"
          local s4 = "a_very_long_repeated_protocol_string_token"
          local v = math.floor(x) + math.floor(x + 1) + math.floor(x + 2) + math.floor(x + 3) + math.floor(x + 4)
          return string.format("%s:%d", s1, v), s2 == s3 and s3 == s4
        end
        return work(2.9)
        """
        minified = self.assert_runtime_parity(
            src, expected=["a_very_long_repeated_protocol_string_token:20", True]
        )
        # String should only appear ONCE after Pass 3 pooling
        self.assertEqual(minified.count("a_very_long_repeated_protocol_string_token"), 1)
        # math.floor should only appear ONCE after Pass 4 hoisting
        self.assertEqual(minified.count("math.floor"), 1)

        # Low-headroom chunk (> 170 locals): Pass 3 & Pass 4 MUST NOT trigger!
        many_locals = "\n".join(f"local v{i} = {i}" for i in range(175))
        low_headroom = (
            many_locals
            + '\nlocal r = "repeated_long_string_when_headroom_low" .. "repeated_long_string_when_headroom_low" .. "repeated_long_string_when_headroom_low"'
            + "\nreturn v174, r"
        )
        min_low = self.assert_runtime_parity(
            low_headroom,
            expected=[174, "repeated_long_string_when_headroom_low" * 3],
        )
        self.assertEqual(min_low.count("repeated_long_string_when_headroom_low"), 3)

    def test_15_isomorphism_proof_detects_broken_renaming(self) -> None:
        src = "local alpha = 1; local function f() return alpha + globalVal end; return f()"
        tokens = pkg.tokenize_lua51(src)
        analysis = pkg.analyze_lua51(tokens)
        # Valid rename passes
        pkg.prove_binding_isomorphism(
            tokens, analysis, "local a=1;local function b()return a+globalVal end;return b()"
        )
        # Capturing globalVal by renaming alpha -> globalVal MUST raise MinifierIsomorphismError!
        with self.assertRaises(pkg.MinifierIsomorphismError):
            pkg.prove_binding_isomorphism(
                tokens, analysis, "local globalVal=1;local function b()return globalVal+globalVal end;return b()"
            )
        # Mutating a field name MUST raise MinifierIsomorphismError!
        src_f = "local t = { foo = 1 }; return t.foo"
        tf = pkg.tokenize_lua51(src_f)
        af = pkg.analyze_lua51(tf)
        with self.assertRaises(pkg.MinifierIsomorphismError):
            pkg.prove_binding_isomorphism(tf, af, "local a={bar=1};return a.bar")


    def test_16_pass3b_bool_pooling_and_overflow_string_table(self) -> None:
        # Construct a file with 155 existing locals (still <= 170 headroom) + 60 distinct repeated
        # long strings + repeated true/false so Pass 3b exercises bool pooling AND overflow table!
        base_locals = "\n".join(f"local base_{i} = {i}" for i in range(155))
        str_lines = []
        for k in range(45):
            lit = f'"long_repeated_ui_label_string_entry_{k:02d}"'
            str_lines.append(f"out[#out+1] = {lit} .. '|' .. {lit} .. '|' .. {lit}")
        bool_lines = "\n".join(
            "flags[#flags+1] = (i % 2 == 0) and true or false"
            if i == 0
            else "flags[#flags+1] = true; flags[#flags+1] = false"
            for i in range(12)
        )
        src = (
            base_locals
            + "\nlocal out, flags = {}, {}\n"
            + "\n".join(str_lines)
            + "\nlocal i = 0\n"
            + bool_lines
            + "\nreturn base_154, #out, out[1], out[45], #flags, flags[1], flags[3]"
        )
        minified = self.assert_runtime_parity(
            src,
            expected=[
                154,
                45,
                "long_repeated_ui_label_string_entry_00|long_repeated_ui_label_string_entry_00|long_repeated_ui_label_string_entry_00",
                "long_repeated_ui_label_string_entry_44|long_repeated_ui_label_string_entry_44|long_repeated_ui_label_string_entry_44",
                23,
                True,
                False,
            ],
        )
        # Verify overflow table was used (strings appear once each!), bools were pooled, and Fengari limits stayed safe
        self.assertEqual(minified.count("long_repeated_ui_label_string_entry_44"), 1)
        self.assertEqual(len(re.findall(r"\btrue\b", minified)), 1, f"Expected true to be pooled:\n{minified}")
        self.assertEqual(len(re.findall(r"\bfalse\b", minified)), 1, f"Expected false to be pooled:\n{minified}")
        stats = pkg.probe_fengari_batch({"ov.lua": minified})
        self.assertIsNotNone(stats)
        self.assertTrue(pkg._fengari_within_rollback_limits(stats["ov.lua"]), stats["ov.lua"])

    def test_17_hex_concat_bounded_hex_norm_and_ascii_lexer(self) -> None:
        # P0-2: Lua 5.1 hex literal immediately followed by '..' concatenation
        # (Lua 5.3/Fengari rejects unspaced '0x10..' on raw input, while Lua 5.1 accepts it;
        # minifier must lex '0x10' + '..' and emit valid spaced '16 .."b"' for both 5.1 and 5.3)
        min_hex_concat = pkg.minify_lua_source('return 0x10 .. "a", 0x10.."b"', use_fengari=True)
        self.assertEqual(run_lua_in_fengari(min_hex_concat), ["16a", "16b"])
        min_float = self.assert_runtime_parity(
            'return 0x10 .. "a", 1.0, math.type(1.0)', expected=["16a", 1.0, "float"]
        )
        self.assertIn("1.0", min_float)

        # P0-3: > 0x7FFFFFFF padded hex stays hex so Lua 5.3 integer/float parity never diverges
        src_huge = (
            "local a = 0x000008000000000000000\n"
            "local b = 0x007FFFFFFF\n"
            "local c = 0x008000000000000000\n"
            "return a, math.type(a), b, math.type(b), c, math.type(c)"
        )
        min_huge = self.assert_runtime_parity(src_huge)
        self.assertIn("0x000008000000000000000", min_huge)
        self.assertIn("0x008000000000000000", min_huge)
        self.assertIn("2147483647", min_huge)

        # ASCII-only identifier lexer rejects non-ASCII identifiers per Lua 5.1
        with self.assertRaises(pkg.LuaSyntaxError):
            pkg.tokenize_lua51("local café = 1")

    def test_18_pass4_statement_level_hoisting_and_global_mutation_guards(self) -> None:
        # P2-1: statement-level table.insert / table.remove / table.sort / pcall MUST be hoisted by Pass 4
        src_stmt = """
        local t = {}
        table.insert(t, 30)
        table.insert(t, 10)
        table.insert(t, 20)
        table.insert(t, 40)
        table.sort(t)
        table.sort(t)
        table.sort(t)
        table.remove(t)
        table.remove(t)
        table.remove(t)
        local n = 0
        local function inc() n = n + 1 end
        pcall(inc)
        pcall(inc)
        pcall(inc)
        pcall(inc)
        pcall(inc)
        return #t, t[1], n
        """
        min_stmt = self.assert_runtime_parity(src_stmt, expected=[1, 10, 5])
        self.assertEqual(min_stmt.count("table.insert"), 1, f"table.insert not hoisted:\n{min_stmt}")
        self.assertEqual(min_stmt.count("table.sort"), 1, f"table.sort not hoisted:\n{min_stmt}")
        self.assertEqual(min_stmt.count("table.remove"), 1, f"table.remove not hoisted:\n{min_stmt}")
        self.assertEqual(min_stmt.count("pcall"), 1, f"pcall not hoisted:\n{min_stmt}")

        # P1: Pass 4 MUST NOT hoist globals/members reassigned or mutated via assignment/function/rawset
        mutation_cases = [
            (
                "tostring = function(x) return 'C:' .. x end\n"
                "return tostring(1), tostring(2), tostring(3), tostring(4)",
                ["C:1", "C:2", "C:3", "C:4"],
            ),
            (
                "math.floor = function(x) return 999 end\n"
                "return math.floor(1.5), math.floor(2.5), math.floor(3.5)",
                [999, 999, 999],
            ),
            (
                "function math.ceil(x) return 777 end\n"
                "return math.ceil(1.1), math.ceil(2.1), math.ceil(3.1)",
                [777, 777, 777],
            ),
            (
                "rawset(_G, 'tostring', function(x) return 'R:' .. x end)\n"
                "return tostring(1), tostring(2), tostring(3), tostring(4)",
                ["R:1", "R:2", "R:3", "R:4"],
            ),
            (
                "rawset(math, 'abs', function(x) return 42 end)\n"
                "return math.abs(-1), math.abs(-2), math.abs(-3)",
                [42, 42, 42],
            ),
            (
                "local k = 'tostring'\nrawset(_G, k, function(x) return 'D:' .. x end)\n"
                "return tostring(1), tostring(2), tostring(3), tostring(4)",
                ["D:1", "D:2", "D:3", "D:4"],
            ),
        ]
        for src_mut, exp in mutation_cases:
            self.assert_runtime_parity(src_mut, expected=exp)

        # Safe static rawset(_G, "BINDING_NAME_CLICK ...", ...) MUST still allow Pass 4 hoisting
        src_safe_raw = (
            'rawset(_G, "BINDING_NAME_CLICK OpenSummonCastButton:LeftButton", "Act")\n'
            "return math.floor(1.9) + math.floor(2.9) + math.floor(3.9) + math.floor(4.9)"
        )
        min_safe_raw = self.assert_runtime_parity(src_safe_raw, expected=[10])
        self.assertEqual(min_safe_raw.count("math.floor"), 1, f"Safe rawset blocked Pass 4:\n{min_safe_raw}")

    def test_19_transitive_enclosing_upvalues_rollback_retry_and_temp_collision(self) -> None:
        # P1-2: Nested closures (chunk -> outer -> 15 inner closures) with outer already at 44 upvalues!
        top_locals = "\n".join(f"local u{i} = {i}" for i in range(44))
        use_upvals = " + ".join(f"u{i}" for i in range(44))
        # Repeats are table-constructor items (never '..'-adjacent) so Pass 2b folding cannot fuse them
        inner_fns = "\n".join(
            f'  local function fn{k}() return table.concat({{"nested_closure_repeated_str_{k:02d}", '
            f'"nested_closure_repeated_str_{k:02d}", "nested_closure_repeated_str_{k:02d}"}}) end'
            for k in range(15)
        )
        call_inners = " + ".join(f"#fn{k}()" for k in range(15))
        nested_src = (
            f"{top_locals}\n"
            f"local function outer()\n"
            f"{inner_fns}\n"
            f"  return ({use_upvals}) + ({call_inners})\n"
            f"end\n"
            f"return outer()\n"
        )
        min_nested = self.assert_runtime_parity(nested_src)
        stats = pkg.probe_fengari_batch({"nested.lua": min_nested})
        self.assertIsNotNone(stats)
        self.assertTrue(pkg._fengari_within_rollback_limits(stats["nested.lua"]), stats["nested.lua"])
        # Transitive accounting lets ~8 strings pool cleanly instead of overflowing and rolling back all 15
        pooled_count = sum(
            1 for k in range(15) if min_nested.count(f"nested_closure_repeated_str_{k:02d}") == 1
        )
        self.assertGreaterEqual(pooled_count, 5, f"Expected partial pooling under uv cap, got {pooled_count}")

        # Genuine rollback + iterative halving retry from actual hoisted_count (not maxLocVars)
        retry_src = "\n".join(
            f'local s{k} = "rollback_retry_string_candidate_{k:02d}" .. '
            f'"rollback_retry_string_candidate_{k:02d}" .. "rollback_retry_string_candidate_{k:02d}"'
            for k in range(10)
        ) + "\nreturn " + " + ".join(f"#s{k}" for k in range(10))
        real_probe = pkg.probe_fengari_batch
        probe_calls = {"n": 0}

        def force_first_candidate_fail(files, fengari_dir=pkg.FENGARI_DIR):
            res = real_probe(files, fengari_dir=fengari_dir)
            if res is None:
                return None
            probe_calls["n"] += 1
            # Call 1 = headroom scan, Call 2 = initial candidate (force uv overflow!), Call 3 = half-cap retry (passes!)
            if probe_calls["n"] == 2:
                fake = dict(res)
                for k, v in fake.items():
                    fake[k] = dict(v, maxUps=99)
                return fake
            return res

        with mock.patch.object(pkg, "probe_fengari_batch", side_effect=force_first_candidate_fail):
            retried = pkg.pass3_string_pooling(retry_src, use_fengari=True)
        self.assertGreaterEqual(probe_calls["n"], 3)
        self.assertNotEqual(retried, retry_src, "Half-cap rollback retry should still pool half of candidates")
        self.assertEqual(run_lua_in_fengari(retried), run_lua_in_fengari(retry_src))

        # P2-3: Pre-existing user global starting with __os_s / __os_h must NOT fail _verify_hoisted_bindings
        src_glob = (
            "__os_sFoo = 'USER_S'; __os_hBar = 'USER_H'\n"
            'local s = "VERY_LONG_REPEAT_USER_STR" .. "VERY_LONG_REPEAT_USER_STR" .. "VERY_LONG_REPEAT_USER_STR"\n'
            "local n = math.floor(1.5) + math.floor(2.5) + math.floor(3.5)\n"
            "return __os_sFoo, __os_hBar, #s, n"
        )
        self.assert_runtime_parity(src_glob, expected=["USER_S", "USER_H", 75, 6])

    def test_20_qualified_rawget_long_brackets_paren_p_and_win_places_batch(self) -> None:
        # P1-5: _G.rawget(_G, "ChatFrame" .. i) must protect "ChatFrame" from Pass 3 pooling
        src_qraw = (
            '_G.ChatFrame1 = "ok"\n'
            'local r = "ChatFrame" .. "ChatFrame" .. "ChatFrame"\n'
            'local i = 1\n'
            'return _G.rawget(_G, "ChatFrame" .. i), #r'
        )
        min_qraw = self.assert_runtime_parity(src_qraw, expected=["ok", 27])
        self.assertIn('_G.rawget(_G,"ChatFrame"', min_qraw)

        # P2-2 / E06 / E41 + P2 #6: token-aware rawget/rawset(_G, ...) check ignores string literals
        # and ')' inside single-line long brackets, while rejecting inter-token and intra-token newlines
        self.assert_runtime_parity('local s = [=[rawget(_G, "a\nb")]=]; return s', expected=['rawget(_G, "a\nb")'])
        self.assert_runtime_parity('rawset(_G, "a\\nb", 55)\nreturn rawget(_G, "a\\nb")', expected=[55])
        self.assert_runtime_parity('rawset(_G, ")x", 88)\nreturn rawget(_G, [[)x]])', expected=[88])
        with self.assertRaises(pkg.MinifierError):
            pkg._verify_raw_global_calls_single_line('return rawget(\n_G,\n"k")')
        with self.assertRaises(pkg.MinifierError):
            pkg._verify_raw_global_calls_single_line('return rawget(_G, [[)x]]\n)')
        with self.assertRaises(pkg.MinifierError):
            pkg.minify_lua_source('rawset(_G, "a\\nb", 55)\nreturn rawget(_G, [[a\nb]])', use_fengari=True)
        with self.assertRaises(pkg.MinifierError):
            pkg.minify_lua_source('rawset(_G, ")\\nx", 88)\nreturn rawget(_G, [[)\nx]])', use_fengari=True)

        # E03: (P)("hello") and ((P))("hello") keep parens
        src_paren_p = 'local function P(x) return x end\nreturn (P)("hello"), ((P))("world")'
        min_paren_p = self.assert_runtime_parity(src_paren_p, expected=["hello", "world"])
        self.assertIn('(P)("hello")', min_paren_p)
        self.assertIn('((P))("world")', min_paren_p)

        # E42: Windows backslash 'Core\\Places.lua' in minify_lua_batch skips Pass 3 & Pass 4
        win_places = (
            'local function P(...) return select("#", ...) end\n'
            "local s = " + " .. ".join(f'string.format("%d", {i})' for i in range(6)) + "\n"
            "local r = " + " .. ".join('"REPEATED_PLACES_WIN_STR"' for _ in range(6)) + "\n"
            'return P("a"), s, #r'
        )
        batched = pkg.minify_lua_batch({r"Core\Places.lua": win_places}, use_fengari=True)[r"Core\Places.lua"]
        self.assertEqual(batched.count("string.format"), 6)
        self.assertEqual(batched.count('"REPEATED_PLACES_WIN_STR"'), 6)
        self.assertIn('P("a")', batched)
        self.assertEqual(run_lua_in_fengari(batched), run_lua_in_fengari(win_places))

    # ------------------------------------------------------------------
    # v0.5.2b headroom passes: 2b concat fold, 2c local merge, nil pool,
    # Pass 4-before-3 + OS.<Method> hoisting, single-table string pool
    # ------------------------------------------------------------------

    def test_21_pass2b_literal_concat_folding_and_safety_skips(self) -> None:
        src = (
            '_G.ChatFrame1 = "cf"\n'
            "local OS = {}\n"
            'OS.VERSION = "0." .. "5.2"\n'
            "local i = 2\n"
            'local a = "Hello, " .. "World" .. "!"\n'
            'local b = i .. "-" .. "x"\n'
            'local c = "p" .. "q" .. i\n'
            'local d = #"ab" .. "c"\n'
            "local e = \"m\" .. 'n'\n"
            'local f = "\\65" .. "B"\n'
            'local g = rawget(_G, "Chat" .. "Frame1")\n'
            'local h = "tab\\t" .. "quote\\"" .. "end"\n'
            "return OS.VERSION, a, b, c, d, e, f, g, h\n"
        )
        folded = pkg.pass2b_fold_string_concat(src)
        self.assertIn('"Hello, World!"', folded)
        self.assertIn('i.."-x"', folded)  # x .. ("-" .. "x") is grouped right-assoc -> safe
        self.assertIn('"p".."q"..i', folded)  # trailing non-literal operand -> never regrouped
        self.assertIn('#"ab".."c"', folded)  # '#' binds tighter than '..'
        self.assertIn("\"m\"..'n'", folded)  # mixed quotes skipped
        self.assertIn('"\\65".."B"', folded)  # numeric escapes skipped
        self.assertIn('rawget(_G,"Chat".."Frame1")', folded)  # rawget(_G, ...) args protected
        self.assertIn('OS.VERSION="0.".."5.2"', folded)  # OS.VERSION RHS protected
        self.assertIn('"tab\\tquote\\"end"', folded)  # escapes preserved byte-exactly
        self.assertEqual(pkg.pass2b_fold_string_concat(src, is_places_file=True), src)

        self.assertIsNone(pkg._fold_string_literals(['"a"', "'b'"]))
        self.assertIsNone(pkg._fold_string_literals(['"\\1"', '"2"']))
        self.assertIsNone(pkg._fold_string_literals(["[[a]]", "[[b]]"]))
        self.assertEqual(pkg._fold_string_literals(['"a\\\\"', '"n"']), '"a\\\\n"')

        minified = self.assert_runtime_parity(
            src,
            expected=["0.5.2", "Hello, World!", "2-x", "pq2", "2c", "mn", "AB", "cf", 'tab\tquote"end'],
        )
        self.assertIn('"Hello, World!"', minified)
        self.assertRegex(minified, r'OS\.VERSION="0\."\.\."5\.2"')

    def test_22_pass3b_safe_nil_pooling_gate_and_rollback(self) -> None:
        src = """
        local function pick(flag, a, b)
          if flag == nil then return nil end
          if a == nil and b == nil then return nil, nil end
          return a or nil, b or nil
        end
        local t = { k1 = nil, k2 = 1 }
        t.k2 = nil
        local x = nil
        local y
        local n1, n2 = pick(nil, nil, 1)
        local n3 = select("#", pick(true, nil, nil))
        local m1, m2 = pick(true, nil, 5)
        return x == nil, y == nil, n1 == nil, n2 == nil, n3, m1 == nil, m2, t.k2 == nil, next(t) == nil
        """
        minified = self.assert_runtime_parity(
            src, expected=[True, True, True, True, 2, True, 5, True, True]
        )
        self.assertEqual(len(re.findall(r"\bnil\b", minified)), 0, f"nil not pooled:\n{minified}")

        # Fewer than 10 nil uses -> never pooled
        few = "local a = nil\nlocal function f(v) if v == nil then return nil end return v end\nreturn f(nil) == nil, a == nil, f(3)"
        min_few = self.assert_runtime_parity(few, expected=[True, True, 3])
        self.assertEqual(len(re.findall(r"\bnil\b", min_few)), 6)

        # Headroom gate: maxLoc <= 170 and maxUps <= 45 (aligned with full-mode headroom)
        self.assertEqual(pkg.NIL_POOL_MAX_LOC, pkg.HEADROOM_MAX_LOC)
        self.assertEqual(pkg.NIL_POOL_MAX_UPS, pkg.HEADROOM_MAX_UPS)
        gate_src = pkg.pass2_alpha_rename(pkg.pass1_strip_and_punct(
            "local t = {}\n" + "\n".join(f"t[{i}] = nil" for i in range(1, 13)) + "\nreturn #t, t[1] == nil"
        ))
        base_stats = {"compile_ok": True, "maxLoc": 10, "maxLocVars": 10, "maxUps": 0, "maxStack": 10, "envLocVars": 0}
        cand_ok, count_ok = pkg._build_pass3_candidate_with_count(gate_src, dict(base_stats, maxUps=45))
        self.assertIsNotNone(cand_ok)
        self.assertEqual(count_ok, 1)
        self.assertEqual(len(re.findall(r"\bnil\b", cand_ok)), 0)
        self.assertEqual(run_lua_in_fengari(cand_ok), run_lua_in_fengari(gate_src))
        for bad in (dict(base_stats, maxUps=46), dict(base_stats, maxLoc=171, maxLocVars=171)):
            cand_bad, _ = pkg._build_pass3_candidate_with_count(gate_src, bad)
            self.assertIsNone(cand_bad, f"nil pooled despite gate {bad}")

        # Automatic rollback when the pooled candidate breaks the 17n ceiling
        real_probe = pkg.probe_fengari_batch
        calls = {"n": 0}

        def fail_candidate(files, fengari_dir=pkg.FENGARI_DIR):
            res = real_probe(files, fengari_dir=fengari_dir)
            calls["n"] += 1
            if calls["n"] == 2 and res is not None:
                return {k: dict(v, maxUps=99) for k, v in res.items()}
            return res

        with mock.patch.object(pkg, "probe_fengari_batch", side_effect=fail_candidate):
            rolled = pkg.pass3_string_pooling(gate_src, use_fengari=True)
        self.assertGreaterEqual(calls["n"], 2)
        self.assertEqual(rolled, gate_src)

    def test_23_pass2c_safe_consecutive_local_merging(self) -> None:
        src = """
        local order = {}
        local function f1() order[#order + 1] = "f1"; return 1 end
        local function f2() order[#order + 1] = "f2"; return 2 end
        local a = f1()
        local b = f2()
        local c
        local d
        local e = a + 1
        local g, h = f1()
        local i = 7
        local j = 1, f2()
        local hv, hc = 0, {}
        local p = 3
        local q = function() return p end
        return a, b, c, d, e, g, h, i, j, table.concat(order, ","), hv, q()
        """
        merged = pkg.pass2c_merge_locals(pkg.pass1_strip_and_punct(src))
        # Non-dependent initialized locals merge (RHS evaluated left-to-right before binding)
        self.assertIn("local a,b=f1(),f2()", merged)
        # Uninitialized locals never trail a multi-value call; they merge among themselves
        self.assertIn("local c,d local e,g,h=a+1,f1()", merged)
        # After a partial (#exprs < #names) statement nothing initialized may follow;
        # extra-expression statements and preserved names (hv/hc) never merge
        self.assertIn("local i=7 local j=1,f2()", merged)
        # Closure initializer referencing an earlier group local stays separate
        self.assertIn("local hv,hc=0,{}local p=3 local q=function()", merged)
        self.assertEqual(pkg.pass2c_merge_locals(src, is_places_file=True), src)

        self.assert_runtime_parity(
            src, expected=[1, 2, None, None, 2, 1, None, 7, 1, "f1,f2,f1,f2", 0, 3]
        )

        # Mapped isomorphism proof rejects a dependent merge (b = a would capture the global a)
        dep = "local a=1 local b=a"
        dep_toks = pkg.tokenize_lua51(dep)
        dep_an = pkg.analyze_lua51(dep_toks)
        bad_plan = [(0, "local"), (1, "a"), (-1, ","), (5, "b"), (2, "="), (3, "1"), (-1, ","), (7, "a")]
        with self.assertRaises(pkg.MinifierIsomorphismError):
            pkg._prove_mapped_isomorphism(dep_toks, dep_an, "local a,b=1,a", bad_plan)
        self.assertEqual(pkg.pass2c_merge_locals(dep), "local a=1 local b=a")

    def test_24_pass4_before_pass3_and_pure_os_method_hoisting(self) -> None:
        # Analyzer tracks OS.<Name> reads, writes, colon calls, dynamic writes and OS rebinding
        probe_src = (
            "local _, OS = ...\nOS.A = 1\nfunction OS.B() end\nOS:C()\nOS[k] = 2\nOS['F'] = 3\n"
            "local v = OS.D + OS.E.x\nOS = {}"
        )
        an = pkg.analyze_lua51(pkg.tokenize_lua51(probe_src))
        self.assertTrue({"A", "B", "F"} <= set(an.os_written_names))
        self.assertEqual(an.os_colon_names, {"C"})
        self.assertTrue(an.os_dynamic_write)
        self.assertEqual([r.name for r in an.os_member_refs], ["D", "E"])
        os_bid = next(b.id for b in an.bindings if b.orig_name == "OS")
        self.assertIn(os_bid, an.assigned_binding_ids)

        init_src = """
        local addonName, OS = ...
        OS.VERSION = "9.9.9"
        local calls = 0
        function OS.Now() calls = calls + 1 return 1000 + calls end
        OS.Str = function(v) return tostring(v) end
        function OS.Num(v) return tonumber(v) or 0 end
        function OS.Plain(self, v) return v end
        function OS.Emit(ev) OS.last = ev end
        ;(function()
          function OS.IsSecret(v) return v == "secret" end
        end)()
        local function later()
          function OS.Clamp(v) return v end
        end
        OS.Setup = later
        return true
        """
        x_src = """
        local _, OS = ...
        local M = {}
        function M.run()
          local a = OS.Now() + OS.Now() + OS.Now() + OS.Now() + OS.Now()
          local s = OS.Str(1) .. OS.Str(2) .. OS.Str(3) .. OS.Str(4) .. OS.Str(5)
          OS.Emit("a"); OS.Emit("b"); OS.Emit("c"); OS.Emit("d"); OS.Emit("e")
          local sec = OS.IsSecret("secret") and OS.IsSecret("x") == false and OS.IsSecret("secret")
          local n = OS.Num("4") + OS.Num("5") + OS.Num("x")
          local p = OS.Plain(nil, "p") .. OS.Plain(nil, "q") .. OS.Plain(nil, "r") .. OS.Plain(nil, "s") .. OS:Plain("t")
          return a, s, OS.last, sec, n, p
        end
        OS.Num = OS.Num
        return M.run()
        """
        batch = {"Core/Init.lua": init_src, "Adapters/X.lua": x_src}
        names = pkg.compute_os_hoist_names(batch)
        self.assertEqual(names["Core/Init.lua"], frozenset())
        self.assertTrue({"Now", "Str", "IsSecret", "Plain"} <= names["Adapters/X.lua"])
        for blocked in ("Num", "Clamp", "Emit"):  # written in X / defined lazily / not whitelisted
            self.assertNotIn(blocked, names["Adapters/X.lua"])
        # rawset(OS, "Str", ...) blocks Str; a dynamic rawset key on a non-_G table disables all names
        raw_names = pkg.compute_os_hoist_names(
            dict(batch, **{"Adapters/Y.lua": 'local _, OS = ...\nrawset(_G, "K", 1)\nrawset(OS, "Str", tostring)'})
        )
        self.assertNotIn("Str", raw_names["Adapters/X.lua"])
        self.assertIn("Now", raw_names["Adapters/X.lua"])
        dyn_names = pkg.compute_os_hoist_names(
            dict(batch, **{"Adapters/Y.lua": "local _, OS = ...\nlocal k = 'Now'\nrawset(OS, k, 1)"})
        )
        self.assertEqual(dyn_names, {})

        expected = [5015, "12345", "e", True, 9, "pqrst"]
        self.assertEqual(run_chunks_with_shared_os([init_src, x_src]), expected)
        out = pkg.minify_lua_batch(batch, use_fengari=True)
        xm = out["Adapters/X.lua"]
        self.assertEqual(run_chunks_with_shared_os([out["Core/Init.lua"], xm]), expected)
        self.assertEqual(xm.count("OS.Now"), 1, xm)
        self.assertEqual(xm.count("OS.Str"), 1, xm)
        self.assertEqual(xm.count("OS.IsSecret"), 1, xm)
        self.assertEqual(xm.count("OS.Emit"), 5, xm)  # not whitelisted (tests may wrap Emit)
        self.assertEqual(xm.count("OS.Num"), 5, xm)  # written in this file -> never hoisted
        self.assertEqual(xm.count("OS.Plain"), 4, xm)  # OS:Plain colon use -> never hoisted
        self.assertEqual(xm.count("OS:Plain"), 1, xm)
        # Alias declaration sits right after `local _, OS = ...` (never before OS is bound)
        self.assertRegex(xm, r"OS=\.\.\.local [\w,]+=[\w.,]*OS\.Now")
        # Without Core/Init.lua context (single-file API) OS hoisting stays disabled
        self.assertEqual(pkg.minify_lua_source(x_src, use_fengari=True).count("OS.Now"), 5)

        # Pass 4 runs BEFORE Pass 3: 40 profitable strings would otherwise eat the local budget
        # (150 + 39 pooled locals > 170 headroom) and starve math.floor hoisting
        base_locals = "\n".join(f"local v{i} = {i}" for i in range(150))
        lines = "\n".join(
            f'out[#out+1] = "starve_check_label_number_{k:02d}"' for k in range(40) for _ in range(3)
        )
        starve_src = (
            base_locals + "\nlocal out = {}\n" + lines + "\nlocal f = "
            + " + ".join(f"math.floor({i}.5)" for i in range(1, 7))
            + "\nreturn v149, #out, out[1], out[120], f"
        )
        min_starve = self.assert_runtime_parity(
            starve_src,
            expected=[149, 120, "starve_check_label_number_00", "starve_check_label_number_39", 21],
        )
        self.assertEqual(min_starve.count("math.floor"), 1, "Pass 4 starved by Pass 3")
        self.assertEqual(min_starve.count("starve_check_label_number_07"), 1)
        st = pkg.probe_fengari_batch({"starve.lua": min_starve})["starve.lua"]
        self.assertTrue(pkg._fengari_within_rollback_limits(st), st)

    def test_25_single_table_string_pool_per_function_uv_and_skips(self) -> None:
        ups = "\n".join(f"local u{i} = {i}" for i in range(55))
        use_all = " + ".join(f"u{i}" for i in range(55))
        src = f"""{ups}
local OS = {{}}
OS.VERSION = "single_table_pool_label_beta"
local function heavy()
  return ({use_all}), "single_table_pool_label_alpha", "single_table_pool_label_alpha"
end
local function light(k)
  local t = {{}}
  t[1] = "single_table_pool_label_alpha"
  t[2] = "single_table_pool_label_alpha"
  t[3] = "single_table_pool_label_alpha"
  t[4] = "single_table_pool_label_beta"
  t[5] = "single_table_pool_label_beta"
  t[6] = "single_table_pool_label_gamma"
  t[7] = "single_table_pool_label_gamma"
  return t[k]
end
local rg = rawget(_G, "single_table_pool_label_gamma") == nil
local a, b, c = heavy()
return a, b, c, light(1), light(4), light(7), OS.VERSION, rg
"""
        alpha, beta, gamma = (f"single_table_pool_label_{w}" for w in ("alpha", "beta", "gamma"))
        p2 = pkg.pass2c_merge_locals(pkg.pass2_alpha_rename(pkg.pass1_strip_and_punct(src)))
        st_p2 = pkg.probe_fengari_batch({"t.lua": p2})["t.lua"]
        self.assertEqual(st_p2["maxUps"], 55)
        self.assertEqual(pkg._pass3_mode(st_p2), "table")  # above the 45-uv headroom gate

        minified = self.assert_runtime_parity(
            src, expected=[1485, alpha, alpha, alpha, beta, gamma, beta, True]
        )
        # light()'s refs share ONE table; heavy() is at 55 upvalues so its refs stay literal
        self.assertEqual(minified.count(f'"{alpha}"'), 3, minified)
        self.assertEqual(minified.count(f'"{beta}"'), 2, minified)  # table + protected OS.VERSION
        self.assertEqual(minified.count(f'"{gamma}"'), 2, minified)  # table + protected rawget(_G, ...)
        self.assertRegex(minified, rf'OS\.VERSION="{beta}"')
        self.assertIn(f'rawget(_G,"{gamma}")', minified)
        self.assertRegex(minified, r"\w\[3\]")
        st = pkg.probe_fengari_batch({"t.lua": minified})["t.lua"]
        self.assertTrue(pkg._fengari_within_rollback_limits(st), st)
        self.assertEqual(st["maxUps"], 55)

        # Rollback: table candidate breaching the 17n ceiling is dropped entirely
        real_probe = pkg.probe_fengari_batch
        calls = {"n": 0}

        def fail_candidate(files, fengari_dir=pkg.FENGARI_DIR):
            res = real_probe(files, fengari_dir=fengari_dir)
            calls["n"] += 1
            if calls["n"] == 2 and res is not None:
                return {k: dict(v, maxUps=99) for k, v in res.items()}
            return res

        with mock.patch.object(pkg, "probe_fengari_batch", side_effect=fail_candidate):
            rolled = pkg.pass3_string_pooling(p2, use_fengari=True)
        self.assertGreaterEqual(calls["n"], 2)
        self.assertEqual(rolled, p2)
        self.assertEqual(pkg.pass3_string_pooling(p2, is_places_file=True), p2)

    def test_26_exact_per_function_upvalue_capacity(self) -> None:
        src = (
            "local a, b = 1, 2\nlocal function f() return a end\n"
            "local function g()\n  local function h() return a + b end\n  return h\nend\nreturn f, g"
        )
        an = pkg.analyze_lua51(pkg.tokenize_lua51(src))
        stats = pkg.probe_fengari_batch({"uv.lua": src})["uv.lua"]
        self.assertEqual(an.func_count, 4)
        self.assertEqual(stats["upsList"], [0, 1, 2, 2])  # Proto pre-order == parser func ids
        caps = pkg._uv_capacity(an, stats)
        self.assertEqual([caps[i] for i in range(4)], [55, 54, 53, 53])
        fallback = pkg._uv_capacity(an, dict(stats, upsList=[0]))
        self.assertEqual(fallback[3], pkg.ROLLBACK_MAX_UV51 - 3 - 2)

        tracker = pkg._UvTracker({0: 55, 1: 1, 2: 0})
        self.assertEqual(tracker.try_ref("x", (1,)), [1])
        self.assertIsNone(tracker.try_ref("y", (1,)))
        self.assertEqual(tracker.try_ref("x", (1,)), [])  # already captured: free
        self.assertIsNone(tracker.try_ref("z", (1, 2)))
        tracker.undo("x", [1])
        self.assertEqual(tracker.try_ref("y", (1,)), [1])

    def test_27_os_hoist_p1_mutation_guard_and_load_order_fixes(self) -> None:
        # Dead entries removed; live helpers included; mutable/test-hooked entries excluded
        for dead in ("Clamp", "Norm", "ShortName"):
            self.assertNotIn(dead, pkg.OS_HOIST_WHITELIST)
        for live in ("IsTestMode", "ClampScale", "Key", "CleanName", "AltRealmlessKey"):
            self.assertIn(live, pkg.OS_HOIST_WHITELIST)
        for excluded in (
            "Emit", "db", "channelCap", "GetChannelSlotStats", "VERSION",
            "_suppressNotFoundUntil", "_focusSoundPending", "RulesetCode",
        ):
            self.assertNotIn(excluded, pkg.OS_HOIST_WHITELIST)

        init_src = (
            "local _, OS = ...\n"
            "function OS.Now() return 1 end\n"
            "function OS.Str(v) return tostring(v) end\n"
            "function OS.On(e, fn) end\n"
            "function OS.Plain(v) return v end\n"
        )
        reader_src = (
            "local _, OS = ...\n"
            "local function f() return OS.Now() + OS.Now() + OS.Now() + OS.Now() end\n"
            "OS._run = f\n"
            "return f\n"
        )

        # P1-1a: non-OS vararg multi-LHS mutation `ns.Now, x = fn, 1` must block OS.Now hoisting
        mut_multi = (
            "local _, ns = ...\n"
            "local x\n"
            "ns.Now, x = function() return 99 end, 1\n"
            "return OS and OS._run and OS._run() or ns._run()\n"
        )
        batch_multi = {"Core/Init.lua": init_src, "Adapters/B.lua": reader_src, "Adapters/A.lua": mut_multi}
        names_multi = pkg.compute_os_hoist_names(batch_multi)
        self.assertNotIn("Now", names_multi["Adapters/B.lua"])
        self.assertIn("Str", names_multi["Adapters/B.lua"])
        out_multi = pkg.minify_lua_batch(batch_multi, use_fengari=True)
        self.assertEqual(
            run_chunks_with_shared_os([init_src, reader_src, mut_multi]),
            [396],
        )
        self.assertEqual(
            run_chunks_with_shared_os([out_multi["Core/Init.lua"], out_multi["Adapters/B.lua"], out_multi["Adapters/A.lua"]]),
            [396],
        )

        # P1-1b: (OS)[k], ns["Now"], (rawset)(...), aliased rawset, and Core/Init.lua dynamic OS[k]
        self.assertEqual(
            pkg.compute_os_hoist_names({
                "Core/Init.lua": init_src,
                "Adapters/X.lua": "local _, OS = ...\nlocal k = 'Now'\n(OS)[k] = function() return 2 end\n",
            }),
            {},
        )
        self.assertEqual(
            pkg.compute_os_hoist_names({
                "Core/Init.lua": init_src + "local function dyn(k, v) OS[k] = v end\n",
                "Adapters/X.lua": reader_src,
            }),
            {},
        )
        names_br = pkg.compute_os_hoist_names({
            "Core/Init.lua": init_src,
            "Adapters/X.lua": 'local _, ns = ...\nns["Now"] = function() return 3 end\n',
        })
        self.assertNotIn("Now", names_br["Adapters/X.lua"])
        names_prs = pkg.compute_os_hoist_names({
            "Core/Init.lua": init_src,
            "Adapters/X.lua": 'local _, OS = ...\n(rawset)(OS, "Now", function() return 4 end)\n',
        })
        self.assertNotIn("Now", names_prs["Adapters/X.lua"])
        names_ars = pkg.compute_os_hoist_names({
            "Core/Init.lua": init_src,
            "Adapters/X.lua": 'local _, OS = ...\nlocal rs = rawset\nrs(OS, "Str", tostring)\n',
        })
        self.assertNotIn("Str", names_ars["Adapters/X.lua"])
        self.assertIn("Now", names_ars["Adapters/X.lua"])

        # Table constructor keys `{ On = true, Plain = 1 }` must NOT falsely block OS.On / OS.Plain
        names_tbl = pkg.compute_os_hoist_names({
            "Core/Init.lua": init_src,
            "Adapters/X.lua": "local _, OS = ...\nlocal cfg = { On = true, Plain = 1 }\nreturn cfg\n",
        })
        self.assertIn("On", names_tbl["Adapters/X.lua"])
        self.assertIn("Plain", names_tbl["Adapters/X.lua"])

        # P1-2: Never hoist OS.<Method> above chunk-top `if type(OS) ~= "table" then return end`
        guarded_src = (
            'local _, OS = ...\n'
            'if type(OS) ~= "table" then return "guarded" end\n'
            'return OS.Now() + OS.Now() + OS.Now() + OS.Now()\n'
        )
        out_guarded = pkg.minify_lua_batch(
            {"Core/Init.lua": init_src, "Adapters/G.lua": guarded_src},
            use_fengari=True,
        )
        gm = out_guarded["Adapters/G.lua"]
        # Invoking with 0 args (OS == nil) must return "guarded", never crash indexing nil OS!
        self.assertEqual(run_lua_in_fengari(gm), ["guarded"])
        self.assertEqual(run_chunks_with_shared_os([out_guarded["Core/Init.lua"], gm]), [4])

        # P1-3: Strict .toc load-order enforcement (Init exports & cross-file modules)
        ordered = {
            "Core/PreInit.lua": "local _, OS = ...\nreturn OS.Now, OS.Now, OS.Now\n",
            "Core/Init.lua": init_src,
            "Core/TestMode.lua": "local _, OS = ...\nOS.TestMode = {}\nreturn OS.Driver, OS.Driver\n",
            "Engine/Driver.lua": "local _, OS = ...\nOS.Driver = {}\nreturn OS.Now\n",
            "Adapters/Native.lua": "local _, OS = ...\nreturn OS.Driver, OS.Driver, OS.Driver, OS.Now\n",
        }
        ord_names = pkg.compute_os_hoist_names(ordered, load_order=list(ordered.keys()))
        self.assertEqual(ord_names["Core/PreInit.lua"], frozenset())
        self.assertEqual(ord_names["Core/Init.lua"], frozenset())
        self.assertIn("Now", ord_names["Core/TestMode.lua"])
        self.assertNotIn("Driver", ord_names["Core/TestMode.lua"])  # Driver loads AFTER TestMode!
        self.assertNotIn("Driver", ord_names["Engine/Driver.lua"])  # Defining file never hoists itself
        self.assertIn("Driver", ord_names["Adapters/Native.lua"])  # Loads strictly after Driver.lua
        self.assertIn("TestMode", ord_names["Adapters/Native.lua"])

    def test_28_lua51_reject_hex_floats_52_escapes_stack_and_60uv_limit(self) -> None:
        self.assertEqual(pkg.ROLLBACK_MAX_STACK, 245)

        # Reject exponent-less and exponent Lua 5.2+ hex floats
        for bad_hex in ("local a = 0x1.8", "local a = 0x1.", "local a = 0x.8", "local a = 0x1p2", "local a = 0x1.8p-1"):
            with self.assertRaises(pkg.LuaSyntaxError, msg=f"Should reject Lua 5.2+ hex float: {bad_hex}"):
                pkg.tokenize_lua51(bad_hex)

        # Reject Lua 5.2+/5.3+ short-string escapes
        for bad_esc in ('local s = "\\x41"', 'local s = "\\u{41}"', 'local s = "a\\z   b"'):
            with self.assertRaises(pkg.LuaSyntaxError, msg=f"Should reject Lua 5.2+ escape: {bad_esc}"):
                pkg.tokenize_lua51(bad_esc)

        # Input with > 60 upvalues (compiles in Fengari 5.3, fatal in WoW Lua 5.1) MUST raise MinifierError
        ups62 = "\n".join(f"local u{i} = {i}" for i in range(62))
        sum62 = " + ".join(f"u{i}" for i in range(62))
        bad_uv_src = f"{ups62}\nlocal function f() return {sum62} end\nreturn f()\n"
        with self.assertRaises(pkg.MinifierError):
            pkg.minify_lua_source(bad_uv_src, use_fengari=True)
        with self.assertRaises(pkg.MinifierError):
            pkg.minify_lua_batch({"Core/Bad.lua": bad_uv_src}, use_fengari=True)

    def test_29_pass4_uv_cap_45_preserves_pass3_full_mode(self) -> None:
        # Start at 36 upvalues (<= 45) with 15 hoistable stdlib calls + repeated true/false/strings.
        # Uncapped Pass 4 would push maxUps to 51 (> 45) and downgrade Pass 3 from "full" to "table"!
        ups36 = "\n".join(f"local u{i} = {i}" for i in range(36))
        sum36 = " + ".join(f"u{i}" for i in range(36))
        stdlib_calls = "\n".join([
            "  r = r + math.floor(1.5) + math.floor(2.5) + math.floor(3.5) + math.floor(4.5)",
            "  r = r + math.ceil(1.1) + math.ceil(2.1) + math.ceil(3.1) + math.ceil(4.1)",
            "  r = r + math.max(1, 2) + math.max(2, 3) + math.max(3, 4) + math.max(4, 5)",
            "  r = r + math.min(1, 2) + math.min(2, 3) + math.min(3, 4) + math.min(4, 5)",
            "  r = r + math.abs(-1) + math.abs(-2) + math.abs(-3) + math.abs(-4)",
            "  r = r + math.sqrt(4) + math.sqrt(9) + math.sqrt(16) + math.sqrt(25)",
            "  r = r + #string.format('%d', 1) + #string.format('%d', 2) + #string.format('%d', 3)",
            "  r = r + #string.lower('A') + #string.lower('B') + #string.lower('C') + #string.lower('D')",
            "  r = r + #string.upper('a') + #string.upper('b') + #string.upper('c') + #string.upper('d')",
            "  r = r + #string.sub('ab', 1, 1) + #string.sub('cd', 1, 1) + #string.sub('ef', 1, 1)",
            "  r = r + #string.gsub('a', 'a', 'b') + #string.gsub('a', 'a', 'b') + #string.gsub('a', 'a', 'b')",
            "  r = r + #string.rep('x', 1) + #string.rep('x', 1) + #string.rep('x', 1) + #string.rep('x', 1)",
            "  r = r + (tonumber('1') or 0) + (tonumber('2') or 0) + (tonumber('3') or 0) + (tonumber('4') or 0)",
            "  r = r + #tostring(1) + #tostring(2) + #tostring(3) + #tostring(4) + #tostring(5)",
        ])
        bools = "\n".join("  b = (i == 1) and true or false; b = true; b = false" for _ in range(10))
        src = (
            f"{ups36}\n"
            "local function work(i)\n"
            f"  local r = {sum36}\n"
            f"{stdlib_calls}\n"
            "  local b\n"
            f"{bools}\n"
            "  return r, b\n"
            "end\n"
            "return work(1)\n"
        )
        base = pkg._base_passes(src, is_places=False)
        st_base = pkg.probe_fengari_batch({"w.lua": base})["w.lua"]
        self.assertEqual(st_base["maxUps"], 36)
        p4_cand = pkg._build_pass4_candidate(base, st_base)
        self.assertIsNotNone(p4_cand)
        st_p4 = pkg.probe_fengari_batch({"w.lua": p4_cand})["w.lua"]
        self.assertLessEqual(st_p4["maxUps"], pkg.HEADROOM_MAX_UPS, st_p4)
        self.assertEqual(pkg._pass3_mode(st_p4), "full")
        minified = self.assert_runtime_parity(src)
        self.assertEqual(len(re.findall(r"\bfalse\b", minified)), 1)

    def test_30_pass2d_fwd_decl_local_funcs_and_numeric_constant_pooling(self) -> None:
        # pass2d: groups multiple local functions, merges singleton with prior local, skips duplicate & pre-decl ref
        src_fd = """
        local base = 10
        local function f1(x) return x + base end
        local function f2(x) return f1(x) * 2 end
        local function outer()
          local before
          local function h() return 2 end
          before = g
          local function g() return h() end
          return before, g()
        end
        local function dup()
          local function d() return 1 end
          local r1 = d()
          local function d() return 2 end
          return r1 + d()
        end
        g = 77
        return f2(5), dup(), outer()
        """
        out_fd = pkg.pass2d_fwd_decl_local_funcs(pkg.pass1_strip_and_punct(src_fd))
        self.assertIn("local f1,f2,outer,dup f1=function(", out_fd)
        # g has a pre-decl ref (`before = g`) after `local function h()` -> MUST NOT hoist g above `before = g`!
        self.assertIn("local function g()", out_fd)
        # d is declared twice in same block -> both stay `local function`
        self.assertEqual(out_fd.count("local function d()"), 2)
        self.assert_runtime_parity(src_fd, expected=[30, 3, 77, 2])

        # Numeric constant pooling (non-zero repeated literals pooled; 0* never pooled; 1000 stays integer)
        src_num = """
        local function calc(x)
          local a = math.min(2147483647, x) + math.min(2147483647, x + 1) + math.min(2147483647, x + 2)
          local b = math.min(999999999, x) + math.min(999999999, x + 1) + math.min(999999999, x + 2)
          local z = 0 + 0 + 0 + 0 + 0 + 0 + 0.00 + 0.00 + 0.00
          return a, b, z, tostring(1000), math.type(1000)
        end
        return calc(5)
        """
        min_num = self.assert_runtime_parity(src_num, expected=[18, 18, 0.0, "1000", "integer"])
        self.assertEqual(min_num.count("2147483647"), 1, min_num)
        self.assertEqual(min_num.count("999999999"), 1, min_num)
        self.assertGreaterEqual(min_num.count("0.00"), 3, min_num)

    def test_31_os_hoist_whitelist_excludes_monkey_patched_methods(self) -> None:
        forbidden = {
            "ClearAutoTradeGuard",
            "PlayAlert",
            "NewId",
            "Split",
            "Emit",
            "Print",
            "Debug",
            "_focusAudioBusy",
        }
        self.assertTrue(
            pkg.OS_HOIST_WHITELIST.isdisjoint(forbidden),
            f"Unexpected monkey-patched methods in OS_HOIST_WHITELIST: {pkg.OS_HOIST_WHITELIST & forbidden}",
        )
        for name in sorted(forbidden):
            self.assertNotIn(name, pkg.OS_HOIST_WHITELIST)

    def test_32_pass4_loc_budget_preserves_pass3_mode_and_load_order_hardening(self) -> None:
        # 1. Full mode: 155 chunk locals + 22 hoistable stdlib calls (> 170 if uncapped) + bools/strings.
        # Capping Pass 4 loc_budget at HEADROOM_MAX_LOC (170) keeps _pass3_mode == "full".
        base_locals = "\n".join(f"local v{i} = {i}" for i in range(155))
        stdlib_calls = "\n".join([
            "local r = v154",
            "r = r + math.floor(1.5) + math.floor(2.5) + math.floor(3.5) + math.floor(4.5)",
            "r = r + math.ceil(1.1) + math.ceil(2.1) + math.ceil(3.1) + math.ceil(4.1)",
            "r = r + math.max(1, 2) + math.max(2, 3) + math.max(3, 4) + math.max(4, 5)",
            "r = r + math.min(1, 2) + math.min(2, 3) + math.min(3, 4) + math.min(4, 5)",
            "r = r + math.abs(-1) + math.abs(-2) + math.abs(-3) + math.abs(-4)",
            "r = r + math.sqrt(4) + math.sqrt(9) + math.sqrt(16) + math.sqrt(25)",
            "r = r + math.floor(math.sin(0) + math.sin(0) + math.sin(0) + math.sin(0))",
            "r = r + math.floor(math.cos(0) + math.cos(0) + math.cos(0) + math.cos(0))",
            "r = r + #string.format('%d', 1) + #string.format('%d', 2) + #string.format('%d', 3)",
            "r = r + #string.lower('A') + #string.lower('B') + #string.lower('C') + #string.lower('D')",
            "r = r + #string.upper('a') + #string.upper('b') + #string.upper('c') + #string.upper('d')",
            "r = r + #string.sub('ab', 1, 1) + #string.sub('cd', 1, 1) + #string.sub('ef', 1, 1)",
            "r = r + #string.gsub('a', 'a', 'b') + #string.gsub('a', 'a', 'b') + #string.gsub('a', 'a', 'b')",
            "r = r + #string.rep('x', 1) + #string.rep('x', 1) + #string.rep('x', 1) + #string.rep('x', 1)",
            "r = r + #string.char(65) + #string.char(66) + #string.char(67) + #string.char(68)",
            "r = r + string.byte('A') + string.byte('B') + string.byte('C') + string.byte('D')",
            "r = r + (string.find('abc', 'b') or 0) + (string.find('abc', 'b') or 0) + (string.find('abc', 'b') or 0)",
            "r = r + #(string.match('abc', 'b') or '') + #(string.match('abc', 'b') or '') + #(string.match('abc', 'b') or '')",
            "r = r + (tonumber('1') or 0) + (tonumber('2') or 0) + (tonumber('3') or 0) + (tonumber('4') or 0)",
            "r = r + #tostring(1) + #tostring(2) + #tostring(3) + #tostring(4) + #tostring(5)",
            "r = r + #type(1) + #type(2) + #type(3) + #type(4) + #type(5) + #type(6)",
            "local t = {} table.insert(t, 1) table.insert(t, 2) table.insert(t, 3) table.insert(t, 4)",
            "r = r + #table.concat(t, ',') + #table.concat(t, ',') + #table.concat(t, ',')",
        ])
        bools = "\n".join("b = (r > 0) and true or false; b = true; b = false" for _ in range(10))
        src_full = f"{base_locals}\n{stdlib_calls}\nlocal b\n{bools}\nreturn r, b\n"
        base_full = pkg._base_passes(src_full, is_places=False)
        st_full = pkg.probe_fengari_batch({"f.lua": base_full})["f.lua"]
        self.assertEqual(pkg._pass3_mode(st_full), "full")
        p4_full, p4_full_cnt = pkg._build_pass4_candidate_with_count(base_full, st_full)
        self.assertIsNotNone(p4_full)
        self.assertEqual(
            p4_full_cnt,
            pkg.HEADROOM_MAX_LOC - max(st_full["maxLoc"], st_full["maxLocVars"]),
        )
        st_p4_full = pkg.probe_fengari_batch({"f.lua": p4_full})["f.lua"]
        self.assertLessEqual(st_p4_full["maxLoc"], pkg.HEADROOM_MAX_LOC, st_p4_full)
        self.assertLessEqual(st_p4_full["maxLocVars"], pkg.HEADROOM_MAX_LOC, st_p4_full)
        self.assertEqual(pkg._pass3_mode(st_p4_full), "full")
        min_full = self.assert_runtime_parity(src_full)
        self.assertEqual(len(re.findall(r"\bfalse\b", min_full)), 1)

        # 2. Table mode: maxUps == 50 (> 45) and maxLoc == 165 with 10 hoistable stdlib calls.
        # Uncapped Pass 4 would push maxLoc to 175 (> 170) and drop _pass3_mode to None!
        tbl_locals = "\n".join(f"local v{i} = {i}" for i in range(163))
        sum50 = " + ".join(f"v{i}" for i in range(50))
        tbl_stdlib = "\n".join([
            "local r = v162",
            "r = r + math.floor(1.5) + math.floor(2.5) + math.floor(3.5) + math.floor(4.5)",
            "r = r + math.ceil(1.1) + math.ceil(2.1) + math.ceil(3.1) + math.ceil(4.1)",
            "r = r + math.max(1, 2) + math.max(2, 3) + math.max(3, 4) + math.max(4, 5)",
            "r = r + math.min(1, 2) + math.min(2, 3) + math.min(3, 4) + math.min(4, 5)",
            "r = r + math.abs(-1) + math.abs(-2) + math.abs(-3) + math.abs(-4)",
            "r = r + math.sqrt(4) + math.sqrt(9) + math.sqrt(16) + math.sqrt(25)",
            "r = r + #string.lower('A') + #string.lower('B') + #string.lower('C') + #string.lower('D')",
            "r = r + #string.upper('a') + #string.upper('b') + #string.upper('c') + #string.upper('d')",
            "r = r + #string.rep('x', 1) + #string.rep('x', 1) + #string.rep('x', 1) + #string.rep('x', 1)",
            "r = r + #tostring(1) + #tostring(2) + #tostring(3) + #tostring(4) + #tostring(5)",
        ])
        src_tbl = (
            f"{tbl_locals}\n{tbl_stdlib}\n"
            f"local function heavy() return {sum50} end\n"
            "local function light()\n"
            "  local t = {}\n"
            '  t[1] = "pass4_table_mode_preserved_alpha"\n'
            '  t[2] = "pass4_table_mode_preserved_alpha"\n'
            '  t[3] = "pass4_table_mode_preserved_beta"\n'
            '  t[4] = "pass4_table_mode_preserved_beta"\n'
            "  return t[1], t[2], t[3], t[4]\n"
            "end\n"
            "return r, heavy(), light()\n"
        )
        base_tbl = pkg._base_passes(src_tbl, is_places=False)
        st_tbl = pkg.probe_fengari_batch({"t.lua": base_tbl})["t.lua"]
        self.assertEqual(pkg._pass3_mode(st_tbl), "table", st_tbl)
        p4_tbl, p4_tbl_cnt = pkg._build_pass4_candidate_with_count(base_tbl, st_tbl)
        self.assertIsNotNone(p4_tbl)
        self.assertLessEqual(p4_tbl_cnt, pkg.HEADROOM_MAX_LOC - st_tbl["maxLoc"])
        st_p4_tbl = pkg.probe_fengari_batch({"t.lua": p4_tbl})["t.lua"]
        self.assertLessEqual(st_p4_tbl["maxLoc"], pkg.HEADROOM_MAX_LOC, st_p4_tbl)
        self.assertLess(st_p4_tbl["maxLocVars"], pkg.TABLE_POOL_MAX_LOCVARS, st_p4_tbl)
        self.assertEqual(pkg._pass3_mode(st_p4_tbl), "table", st_p4_tbl)
        min_tbl = self.assert_runtime_parity(src_tbl)
        self.assertEqual(min_tbl.count("pass4_table_mode_preserved_alpha"), 1, min_tbl)
        self.assertEqual(min_tbl.count("pass4_table_mode_preserved_beta"), 1, min_tbl)

        # Boundary: maxLocVars == TABLE_POOL_MAX_LOCVARS - 1 leaves the last slot for Pass 3 _S table
        at_edge = {
            "compile_ok": True,
            "envLocVars": 0,
            "maxLoc": 120,
            "maxLocVars": pkg.TABLE_POOL_MAX_LOCVARS - 1,
            "maxUps": 50,
        }
        self.assertEqual(pkg._pass3_mode(at_edge), "table")
        self.assertEqual(pkg._build_pass4_candidate_with_count(base_tbl, at_edge), (None, 0))

        # 3. compute_os_hoist_names(..., load_order=None) never hoists OS_MODULE_HOIST_WHITELIST
        #    and partial load_order still scans omitted files in sources for mutations.
        init_src = "local _, OS = ...\nfunction OS.Now() return 1 end\nfunction OS.Str(v) return tostring(v) end\n"
        ordered = {
            "Core/Init.lua": init_src,
            "Core/TestMode.lua": "local _, OS = ...\nOS.TestMode = {}\nreturn OS.Now\n",
            "Engine/Driver.lua": "local _, OS = ...\nOS.Driver = {}\nreturn OS.Now\n",
            "Adapters/Native.lua": "local _, OS = ...\nreturn OS.Driver, OS.TestMode, OS.Now\n",
        }
        no_order = pkg.compute_os_hoist_names(ordered, load_order=None)
        self.assertIn("Now", no_order["Adapters/Native.lua"])
        self.assertNotIn("Driver", no_order["Adapters/Native.lua"])
        self.assertNotIn("TestMode", no_order["Adapters/Native.lua"])

        with_order = pkg.compute_os_hoist_names(ordered, load_order=list(ordered.keys()))
        self.assertIn("Driver", with_order["Adapters/Native.lua"])
        self.assertIn("TestMode", with_order["Adapters/Native.lua"])

        # Omitted file mutating OS.Now / OS.Driver must still block them and map to frozenset()
        extra_mut = dict(ordered, **{"Adapters/Extra.lua": "local _, OS = ...\nOS.Now = function() return 2 end\nOS.Driver = {}\n"})
        partial = pkg.compute_os_hoist_names(extra_mut, load_order=list(ordered.keys()))
        self.assertEqual(partial["Adapters/Extra.lua"], frozenset())
        self.assertNotIn("Now", partial["Adapters/Native.lua"])
        self.assertNotIn("Driver", partial["Adapters/Native.lua"])
        self.assertIn("Str", partial["Adapters/Native.lua"])
        self.assertIn("TestMode", partial["Adapters/Native.lua"])

    def test_33_short_circuit_table_arg_multiline_rawglobal_os_version_vararg(self) -> None:
        # 1. P1 #1: Short-circuit `and`/`or` right-hand operands after `{...}` in _parse_funcargs
        #    and in OS.VERSION RHS tail must increment _conditional_depth so dead IIFE OS.* defs
        #    are NEVER marked unconditionally defined or hoisted into downstream files.
        init_src = (
            "local _, OS = ...\n"
            "local function sink(x) return x end\n"
            'sink({} or (function() function OS.FormatMoney(v) return "dead_fm:" .. tostring(v) end end)())\n'
            'sink({} and (function() function OS.Now() return -1 end end)())\n'
            'sink({} == nil and (function() function OS.Key(s) return "dead_key:" .. s end end)())\n'
            'OS.VERSION = "0.5.2" or (function() function OS.Trim(s) return "dead_trim:" .. s end end)()\n'
            'OS.VERSION = "0.5.2" and (function() function OS.Plain(s) return "dead_plain:" .. s end end)()\n'
            "function OS.Str(v) return tostring(v) end\n"
        )
        use_src = (
            "local _, OS = ...\n"
            "local function run()\n"
            '  return OS.FormatMoney(1) .. "|" .. OS.FormatMoney(2) .. "|" '
            '.. OS.Trim("a") .. "|" .. OS.Trim("b") .. "|" '
            ".. OS.Str(3) .. \"|\" .. OS.Str(4)\n"
            "end\n"
            "OS.RunCheck = run\n"
        )
        late_src = (
            "local _, OS = ...\n"
            'local raw = rawset\n'
            'raw(OS, "FormatMoney", function(v) return "live_fm:" .. tostring(v) end)\n'
            'raw(OS, "Trim", function(s) return "live_trim:" .. s end)\n'
            "return OS.RunCheck()\n"
        )
        # Check static hoist map on the 2-file pair (Core/Init.lua -> Engine/Use.lua) BEFORE late_src
        hoist_2 = pkg.compute_os_hoist_names(
            {"Core/Init.lua": init_src, "Engine/Use.lua": use_src},
            load_order=["Core/Init.lua", "Engine/Use.lua"],
        )
        for cond_name in ("FormatMoney", "Now", "Key", "Trim", "Plain"):
            self.assertNotIn(
                cond_name,
                hoist_2["Engine/Use.lua"],
                f"Short-circuited/conditional OS.{cond_name} was falsely hoisted!",
            )
        self.assertIn("Str", hoist_2["Engine/Use.lua"])

        # Runtime Fengari parity: even if FormatMoney/Trim are installed dynamically after Use.lua
        # loads (without tripping static write blockers in Use.lua), minified output must not hoist nil!
        batch_sources = {"Core/Init.lua": init_src, "Engine/Use.lua": use_src}
        minified_batch = pkg.minify_lua_batch(
            batch_sources,
            use_fengari=True,
            load_order=["Core/Init.lua", "Engine/Use.lua"],
        )
        expected_run = ["live_fm:1|live_fm:2|live_trim:a|live_trim:b|3|4"]
        orig_res = run_chunks_with_shared_os([init_src, use_src, late_src])
        min_res = run_chunks_with_shared_os([
            minified_batch["Core/Init.lua"],
            minified_batch["Engine/Use.lua"],
            late_src,
        ])
        self.assertEqual(orig_res, expected_run)
        self.assertEqual(min_res, orig_res)

        # Bare-call paren strip must still keep parens on `sink({} or other)`
        binop_tbl_src = (
            "local function sink(x) return type(x) end\n"
            "return sink({} or 123)\n"
        )
        min_binop_tbl = self.assert_runtime_parity(binop_tbl_src, expected=["table"])
        self.assertIn("({}or 123)", min_binop_tbl)

        # 2. P2 #6: _verify_raw_global_calls_single_line rejects intra-token newlines inside
        #    multiline [[...]] / [=[...]=] long strings and escaped-newline short strings.
        multiline_cases = [
            'rawset(_G, [[BINDING_NAME_CLICK\nA]], "val")\n',
            'local x = rawget(_G, [=[ChatFrame\n1]=])\nreturn x\n',
            'rawset(_G, "BINDING_NAME_CLICK\\\nA", "val")\n',
        ]
        for bad_src in multiline_cases:
            with self.assertRaises(pkg.MinifierError, msg=f"Direct check missed newline in: {bad_src!r}"):
                pkg._verify_raw_global_calls_single_line(bad_src)
            with self.assertRaises(pkg.MinifierError, msg=f"Minifier missed newline in: {bad_src!r}"):
                pkg.minify_lua_source(bad_src, use_fengari=True)

        # Valid single-line rawset with escaped `\n` (2 ASCII chars, no real newline) still passes
        valid_esc_src = (
            'rawset(_G, "BINDING_NAME_CLICK OpenSummonCastButton:LeftButton", "line1\\nline2")\n'
            'return _G["BINDING_NAME_CLICK OpenSummonCastButton:LeftButton"]\n'
        )
        pkg._verify_raw_global_calls_single_line(valid_esc_src)
        self.assert_runtime_parity(valid_esc_src, expected=["line1\nline2"])

        # 3. P2 #7a: Parenthesized OS.VERSION = ("0.5.2") (and nested/compound forms) are protected
        #    in protected_string_tokens and never pooled or concat-folded.
        ver_paren_src = (
            "local OS = {}\n"
            'OS.VERSION = ("0.5.2")\n'
            'local a = "0.5.2"\n'
            'local b = "0.5.2"\n'
            'local c = "0.5.2"\n'
            'local d = "0.5.2"\n'
            'local e = "0.5.2"\n'
            'local f = "0.5.2"\n'
            "return OS.VERSION, a, b, c, d, e, f\n"
        )
        toks_vp = pkg.tokenize_lua51(ver_paren_src)
        an_vp = pkg.analyze_lua51(toks_vp)
        ver_str_idxs = [i for i, t in enumerate(toks_vp) if t.kind == "STRING" and t.text == '"0.5.2"']
        self.assertIn(ver_str_idxs[0], an_vp.protected_string_tokens)
        self.assertNotIn(ver_str_idxs[1], an_vp.protected_string_tokens)
        min_vp = self.assert_runtime_parity(ver_paren_src, expected=["0.5.2"] * 7)
        self.assertIn('OS.VERSION=("0.5.2")', min_vp)
        # Other repeated occurrences were still pooled into a single literal alongside OS.VERSION
        self.assertEqual(min_vp.count('"0.5.2"'), 2, min_vp)

        # Nested parens & parenthesized concat on OS.VERSION stay protected from Pass 2b & Pass 3
        ver_nested_src = (
            "local OS = {}\n"
            'OS.VERSION = (("0." .. "5.2"))\n'
            'local x = "0." .. "5.2"\n'
            "return OS.VERSION, x\n"
        )
        min_vn = self.assert_runtime_parity(ver_nested_src, expected=["0.5.2", "0.5.2"])
        self.assertIn('OS.VERSION=(("0.".."5.2"))', min_vn)

        # 4. P2 #7b: needs_space separates '...' before '..' (and leading-dot numbers) so
        #    `... .. "x"` never collapses into `....."x"`.
        self.assertTrue(pkg.needs_space("OP", "...", "OP", ".."))
        self.assertTrue(pkg.needs_space("OP", "...", "NUMBER", ".5"))
        vararg_src = (
            "local function join(...)\n"
            '  return ... .. "x"\n'
            "end\n"
            'return join("a", "b")\n'
        )
        min_vararg = self.assert_runtime_parity(vararg_src, expected=["ax"])
        self.assertNotIn(".....", min_vararg)
        self.assertIn('... .."x"', min_vararg)


class TestPackagerAndDeterministicZip(unittest.TestCase):
    """Tests manifest validation, SHA-256 asset identity, deterministic 24-entry ZIP, and CLI safety."""

    def test_deterministic_24_entry_zip_and_sha256_assets(self) -> None:
        with tempfile.TemporaryDirectory(prefix="os_pkg_test_") as tmp_str:
            tmp = Path(tmp_str)
            # Snapshot OpenSummon/ first so concurrent live-workspace edits never flake determinism
            src_snap = tmp / "source_snapshot"
            shutil.copytree(pkg.DEFAULT_SOURCE_DIR, src_snap)

            out1 = tmp / "out1"
            out2 = tmp / "out2"
            zip1 = tmp / "OpenSummon_1.zip"
            zip2 = tmp / "OpenSummon_2.zip"

            rc1 = pkg.main([
                "--source", str(src_snap),
                "--out", str(out1),
                "--zip", str(zip1),
                "--strict-budget",
            ])
            self.assertEqual(rc1, 0)

            rc2 = pkg.main([
                "--source", str(src_snap),
                "--out", str(out2),
                "--zip", str(zip2),
                "--strict-budget",
            ])
            self.assertEqual(rc2, 0)

            # Deterministic byte-identical ZIPs across independent runs
            self.assertEqual(
                hashlib.sha256(zip1.read_bytes()).hexdigest(),
                hashlib.sha256(zip2.read_bytes()).hexdigest(),
                "ZIP archives are not byte-for-byte deterministic!",
            )

            with zipfile.ZipFile(zip1, "r") as zf:
                infos = zf.infolist()
                names = [zi.filename for zi in infos]
                self.assertEqual(len(names), 24, f"Expected 24 ZIP entries, got {len(names)}: {names}")
                self.assertEqual(names, sorted(names), "ZIP entries must be sorted")
                for zi in infos:
                    self.assertTrue(zi.filename.startswith("OpenSummon/"), zi.filename)
                    self.assertNotIn("\\", zi.filename)
                    self.assertEqual(zi.date_time, (2020, 1, 1, 0, 0, 0))
                    self.assertEqual(zi.compress_type, zipfile.ZIP_DEFLATED)

            # Verbatim SHA-256 identity for .toc, Bindings.xml, and Media/*.tga
            for rel in ("OpenSummon.toc", "Bindings.xml", "Media/logo64.tga", "Media/pin_drop.tga"):
                src_bytes = (src_snap / rel).read_bytes()
                dst_bytes = (out1 / rel).read_bytes()
                self.assertEqual(src_bytes, dst_bytes, f"Verbatim asset changed: {rel}")

            # Every emitted .lua file must be LF-only (0 CR bytes)
            lua_files = list(out1.rglob("*.lua"))
            self.assertEqual(len(lua_files), 20)
            for lf in lua_files:
                self.assertNotIn(b"\r", lf.read_bytes(), f"CR byte found in {lf}")

    def test_cli_safety_guards_and_skip_minify(self) -> None:
        # --out and --in-place are mutually exclusive
        with self.assertRaises(SystemExit) as ctx:
            pkg.main(["--out", "dist/tmp", "--in-place"])
        self.assertNotEqual(ctx.exception.code, 0)

        # --check --zip is rejected
        with self.assertRaises(SystemExit) as ctx_cz:
            pkg.main(["--check", "--zip", "dist/tmp.zip"])
        self.assertNotEqual(ctx_cz.exception.code, 0)

        # --out pointing at --source, ancestor of --source, descendant of --source, repo root, or non-dist repo dir
        with tempfile.TemporaryDirectory(prefix="os_guard_test_") as tmp_str:
            tmp = Path(tmp_str)
            src_snap = tmp / "addon" / "OpenSummon"
            shutil.copytree(pkg.DEFAULT_SOURCE_DIR, src_snap)

            # Equal to --source
            self.assertEqual(pkg.main(["--source", str(src_snap), "--out", str(src_snap)]), 2)
            # Ancestor of --source
            self.assertEqual(pkg.main(["--source", str(src_snap), "--out", str(src_snap.parent)]), 2)
            self.assertTrue((src_snap / "OpenSummon.toc").is_file())
            # Descendant of --source
            self.assertEqual(pkg.main(["--source", str(src_snap), "--out", str(src_snap / "sub")]), 2)
            # Repo root and non-dist subdirectory inside repo root
            self.assertEqual(pkg.main(["--source", str(src_snap), "--out", str(pkg.REPO_ROOT)]), 2)
            self.assertEqual(pkg.main(["--source", str(src_snap), "--out", str(pkg.REPO_ROOT / "scripts")]), 2)
            # --zip inside --source without --in-place
            self.assertEqual(
                pkg.main([
                    "--source", str(src_snap),
                    "--out", str(tmp / "clean_out"),
                    "--zip", str(src_snap / "evil.zip"),
                ]),
                2,
            )
            # Non-empty unrelated directory without OpenSummon.toc
            unrelated = tmp / "unrelated"
            unrelated.mkdir()
            (unrelated / "keep.txt").write_text("precious", encoding="utf-8")
            self.assertEqual(pkg.main(["--source", str(src_snap), "--out", str(unrelated)]), 2)
            self.assertTrue((unrelated / "keep.txt").is_file())

            # Symlink / Windows NTFS junction --out must be rejected BEFORE .resolve() / rmtree
            real_target = tmp / "real_target"
            real_target.mkdir()
            (real_target / "OpenSummon.toc").write_text("keep\n", encoding="utf-8")
            (real_target / "sentinel.txt").write_text("must_survive", encoding="utf-8")
            link_out = tmp / "link_out"
            link_created = False
            if os.name == "nt":
                cp = subprocess.run(
                    ["cmd", "/c", "mklink", "/J", str(link_out), str(real_target)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                link_created = cp.returncode == 0
            else:
                os.symlink(real_target, link_out)
                link_created = True
            if link_created:
                try:
                    self.assertEqual(pkg.main(["--source", str(src_snap), "--out", str(link_out)]), 2)
                    self.assertTrue((real_target / "sentinel.txt").is_file())
                finally:
                    if os.name == "nt":
                        subprocess.run(["cmd", "/c", "rmdir", str(link_out)], capture_output=True, check=False)
                    else:
                        link_out.unlink(missing_ok=True)

            # --skip-minify copies source Lua LF-normalized without minifying
            out_dir = tmp / "skip_out"
            rc = pkg.main([
                "--source", str(src_snap),
                "--out", str(out_dir),
                "--skip-minify",
            ])
            self.assertEqual(rc, 0)
            src_init = pkg.normalize_lf((src_snap / "Core" / "Init.lua").read_text(encoding="utf-8"))
            dst_init = (out_dir / "Core" / "Init.lua").read_text(encoding="utf-8")
            self.assertEqual(src_init, dst_init)

            # --strict-budget failure exits non-zero without creating --out
            strict_out = tmp / "strict_fail_out"
            with mock.patch.object(pkg, "MAX_RELEASE_CODE_BYTES", 100):
                rc_budget = pkg.main([
                    "--source", str(src_snap),
                    "--out", str(strict_out),
                    "--skip-minify",
                    "--strict-budget",
                ])
            self.assertEqual(rc_budget, 1)
            self.assertFalse(strict_out.exists())

    def test_verify_runs_before_overwrite_and_in_place_atomic(self) -> None:
        with tempfile.TemporaryDirectory(prefix="os_verify_order_") as tmp_str:
            tmp = Path(tmp_str)
            src_snap = tmp / "OpenSummon"
            shutil.copytree(pkg.DEFAULT_SOURCE_DIR, src_snap)

            # Inject a banned API comment/token so fairness_audit.py fails during --verify
            init_p = src_snap / "Core" / "Init.lua"
            init_p.write_text(init_p.read_text(encoding="utf-8") + "\n-- RunScript\n", encoding="utf-8")

            existing_out = tmp / "existing_out"
            existing_out.mkdir()
            (existing_out / "OpenSummon.toc").write_text("OLD_TOC\n", encoding="utf-8")
            (existing_out / "sentinel.txt").write_text("DO_NOT_WIPE", encoding="utf-8")
            existing_zip = tmp / "existing.zip"
            existing_zip.write_bytes(b"OLD_ZIP_BYTES")

            rc_fail = pkg.main([
                "--source", str(src_snap),
                "--out", str(existing_out),
                "--zip", str(existing_zip),
                "--skip-minify",
                "--verify",
            ])
            self.assertEqual(rc_fail, 1)
            # Verification ran BEFORE overwrite, so existing_out and existing_zip are untouched!
            self.assertEqual((existing_out / "sentinel.txt").read_text(encoding="utf-8"), "DO_NOT_WIPE")
            self.assertEqual(existing_zip.read_bytes(), b"OLD_ZIP_BYTES")

            # Clean snapshot supports --in-place --skip-minify --verify atomically
            clean_snap = tmp / "CleanAddon"
            shutil.copytree(pkg.DEFAULT_SOURCE_DIR, clean_snap)
            rc_ip = pkg.main([
                "--source", str(clean_snap),
                "--in-place",
                "--skip-minify",
                "--verify",
            ])
            self.assertEqual(rc_ip, 0)

    def test_collect_manifest_hardening_and_parse_pkgmeta(self) -> None:
        with tempfile.TemporaryDirectory(prefix="os_manifest_test_") as tmp_str:
            tmp = Path(tmp_str)

            def make_valid_addon(name: str) -> Path:
                d = tmp / name
                (d / "Media").mkdir(parents=True)
                (d / "Bindings.xml").write_text("<Bindings/>\n", encoding="utf-8")
                (d / "Media" / "logo64.tga").write_bytes(b"TGA1")
                (d / "Media" / "pin_drop.tga").write_bytes(b"TGA2")
                rels = []
                for idx in range(20):
                    rel = f"F{idx:02d}.lua"
                    (d / rel).write_text(f"local x = {idx}\n", encoding="utf-8")
                    rels.append(rel)
                (d / "OpenSummon.toc").write_text("\n".join(rels) + "\n", encoding="utf-8")
                return d

            # 1. Duplicate TOC entry rejected
            d_dup = make_valid_addon("dup")
            (d_dup / "F19.lua").unlink()
            lines = [f"F{idx:02d}.lua" for idx in range(19)] + ["F00.lua"]
            (d_dup / "OpenSummon.toc").write_text("\n".join(lines) + "\n", encoding="utf-8")
            with self.assertRaises(pkg.MinifierError):
                pkg.collect_manifest(d_dup)

            # 2. Path traversal '../escape.lua' rejected
            d_trav = make_valid_addon("trav")
            (tmp / "escape.lua").write_text("local evil = 1\n", encoding="utf-8")
            (d_trav / "F19.lua").unlink()
            lines_t = [f"F{idx:02d}.lua" for idx in range(19)] + ["../escape.lua"]
            (d_trav / "OpenSummon.toc").write_text("\n".join(lines_t) + "\n", encoding="utf-8")
            with self.assertRaises(pkg.MinifierError):
                pkg.collect_manifest(d_trav)

            # 3. Anchored / drive path rejected even under --check
            d_abs = make_valid_addon("abs")
            victim = tmp / "victim.lua"
            victim.write_text("local victim = 1\n", encoding="utf-8")
            (d_abs / "F19.lua").unlink()
            lines_a = [f"F{idx:02d}.lua" for idx in range(19)] + [str(victim)]
            (d_abs / "OpenSummon.toc").write_text("\n".join(lines_a) + "\n", encoding="utf-8")
            self.assertEqual(pkg.main(["--source", str(d_abs), "--check", "--skip-minify"]), 1)
            self.assertEqual(victim.read_text(encoding="utf-8"), "local victim = 1\n")

            # 4. parse_pkgmeta quotes, inline '#' comments, globs, and move-folders validation
            pm_path = tmp / ".pkgmeta"
            pm_path.write_text(
                'package-as: "OpenSummon" # main\n\n'
                'move-folders: # mapping\n'
                '  "OpenSummon/OpenSummon": "OpenSummon" # root\n\n'
                'ignore: # skip\n'
                '  - dist # build\n'
                '  - "*.md" # docs\n',
                encoding="utf-8",
            )
            pm = pkg.parse_pkgmeta(pm_path)
            self.assertEqual(pm.package_as, "OpenSummon")
            self.assertEqual(pm.move_folders, {"OpenSummon/OpenSummon": "OpenSummon"})
            self.assertEqual(pm.ignore, ["dist", "*.md"])
            self.assertTrue(pkg._matches_pkgmeta_ignore("README.md", pm.ignore))
            self.assertTrue(pkg._matches_pkgmeta_ignore("docs/foo.md", pm.ignore))
            self.assertFalse(pkg._matches_pkgmeta_ignore("Core/Init.lua", pm.ignore))


if __name__ == "__main__":
    unittest.main()
