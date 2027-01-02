#!/usr/bin/env python3
"""Adversarial Lua 5.1 minifier & packager unit tests for scripts/package_addon.py."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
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

        # Also verify a Lua 5.1 ambiguous-newline '\n(function()...)' after a call gets guarded with ';('
        ambig = "local x = 0\nlocal function f() x = 1 return x end\nlocal y = f()\n(function() x = x + 5 end)()\nreturn y, x"
        min_ambig = pkg.minify_lua_source(ambig, use_fengari=True)
        self.assertIn(";(function()", min_ambig)
        self.assertEqual(run_lua_in_fengari(min_ambig), [1, 6])

        # Ensure we do NOT emit illegal Lua 5.1 leading ';' at start of chunk
        top_iife = "(function() return 123 end)()"
        min_top = pkg.minify_lua_source(top_iife, use_fengari=True)
        self.assertFalse(min_top.startswith(";"), f"Illegal leading ';' in Lua 5.1: {min_top}")
        self.assertEqual(run_lua_in_fengari("return " + min_top), [123])

    # Fixture 8: Implicit colon self vs explicit self
    def test_08_implicit_colon_self_vs_explicit_self(self) -> None:
        src = """
        local obj = { x = 11, y = 22 }
        function obj:foo(delta)
          return self.x + delta
        end
        function obj.bar(self, delta)
          return self.y + delta
        end
        return obj:foo(4), obj.bar(obj, 5)
        """
        minified = self.assert_runtime_parity(src, expected=[15, 27])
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
        # Verify overflow table was used (strings appear once each!) and Fengari limits stayed safe
        self.assertEqual(minified.count("long_repeated_ui_label_string_entry_44"), 1)
        stats = pkg.probe_fengari_batch({"ov.lua": minified})
        self.assertIsNotNone(stats)
        self.assertTrue(pkg._fengari_within_rollback_limits(stats["ov.lua"]), stats["ov.lua"])


class TestPackagerAndDeterministicZip(unittest.TestCase):
    """Tests manifest validation, SHA-256 asset identity, deterministic 24-entry ZIP, and CLI safety."""

    def test_deterministic_24_entry_zip_and_sha256_assets(self) -> None:
        with tempfile.TemporaryDirectory(prefix="os_pkg_test_") as tmp_str:
            tmp = Path(tmp_str)
            out1 = tmp / "out1"
            out2 = tmp / "out2"
            zip1 = tmp / "OpenSummon_1.zip"
            zip2 = tmp / "OpenSummon_2.zip"

            rc1 = pkg.main([
                "--source", str(pkg.DEFAULT_SOURCE_DIR),
                "--out", str(out1),
                "--zip", str(zip1),
                "--strict-budget",
            ])
            self.assertEqual(rc1, 0)

            rc2 = pkg.main([
                "--source", str(pkg.DEFAULT_SOURCE_DIR),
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
                src_bytes = (pkg.DEFAULT_SOURCE_DIR / rel).read_bytes()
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

        # --out pointing at --source without --in-place must refuse to mutate source
        rc_same = pkg.main(["--source", str(pkg.DEFAULT_SOURCE_DIR), "--out", str(pkg.DEFAULT_SOURCE_DIR)])
        self.assertNotEqual(rc_same, 0)

        # --skip-minify copies source Lua LF-normalized without minifying
        with tempfile.TemporaryDirectory(prefix="os_skip_test_") as tmp_str:
            out_dir = Path(tmp_str) / "OpenSummon"
            rc = pkg.main([
                "--source", str(pkg.DEFAULT_SOURCE_DIR),
                "--out", str(out_dir),
                "--skip-minify",
            ])
            self.assertEqual(rc, 0)
            src_init = pkg.normalize_lf((pkg.DEFAULT_SOURCE_DIR / "Core" / "Init.lua").read_text(encoding="utf-8"))
            dst_init = (out_dir / "Core" / "Init.lua").read_text(encoding="utf-8")
            self.assertEqual(src_init, dst_init)


if __name__ == "__main__":
    unittest.main()
