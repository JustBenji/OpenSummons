#!/usr/bin/env python3
"""Policy, ToS-safety, TOC/orphan, Bindings XML, Places alias, and size audit for OpenSummon."""

import argparse
from pathlib import Path
import re
import struct
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parent.parent
ADDON = ROOT / "OpenSummon"
TOC = ADDON / "OpenSummon.toc"
BINDINGS = ADDON / "Bindings.xml"
INIT_LUA = ADDON / "Core" / "Init.lua"
PLACES_LUA = ADDON / "Core" / "Places.lua"
MEDIA_DIR = ADDON / "Media"

MAX_RELEASE_CODE_BYTES = 600 * 1024
MAX_CODE_BYTES = MAX_RELEASE_CODE_BYTES
MAX_STRIPPED_SOURCE_BYTES = 1400 * 1024
MAX_RAW_SOURCE_BYTES = 2048 * 1024
MAX_MEDIA_BYTES = 1600 * 1024

EXPECTED_MEDIA = (
    "logo64.tga",
    "pin_drop.tga",
)

BANNED_NAMES = (
    "doc porter",
    "bloodthirsty demon",
    "jmy kargath",
)

BANNED_VIP_PATTERNS = [
    (re.compile(r"\bIsVig\b", re.IGNORECASE), "banned VIP function IsVig"),
    (re.compile(r"\bIsCreator\b", re.IGNORECASE), "banned creator function IsCreator"),
    (re.compile(r"\bVigStanding\b", re.IGNORECASE), "banned routing function VigStanding"),
    (re.compile(r"\bPickBefore\b", re.IGNORECASE), "banned routing function PickBefore"),
    (re.compile(r"\bProofCheck\b", re.IGNORECASE), "banned proof function ProofCheck"),
    (re.compile(r"\bvigProofs\b", re.IGNORECASE), "banned identifier vigProofs"),
]

BANNED_TOS_APIS = [
    "AcceptTrade",
    "SetTradeMoney",
    "PickupTradeMoney",
    "AddTradeMoney",
    "ClickTradeButton",
    "SendMail",
    "RunMacro",
    "RunMacroText",
    "RunScript",
    "CastSpell",
    "CastSpellByName",
    "CastSpellByID",
    "UseAction",
    "UseItemByName",
    "UseContainerItem",
    "TargetUnit",
    "TargetByName",
    "FocusUnit",
    "AssistUnit",
    "MoveForwardStart",
    "JumpOrAscendStart",
    "TurnLeftStart",
    "TurnRightStart",
    "loadstring",
    "loadfile",
    "dofile",
    "getfenv",
    "setfenv",
]
BANNED_TOS_PATTERNS = [
    (re.compile(rf"\b{api}\b"), f"ToS-unsafe/banned API {api}")
    for api in BANNED_TOS_APIS
]
LOAD_CALL_PATTERN = re.compile(r"\bload\s*\(")

SEND_CHAT_PATTERN = re.compile(r"\bSendChatMessage\b")
SEND_CHAT_ALLOWED = {"Adapters/PublicChat.lua"}
SWAP_CHANNEL_PATTERN = re.compile(r"\bSwapChatChannelsByChannelIndex\b")
SWAP_CHANNEL_ALLOWED = {"Core/Init.lua"}

DYNAMIC_GLOBAL_PATTERN = re.compile(r"(?:\b_G|\(\s*_G\s*\))\s*\[")
RAW_GLOBAL_ANY_PATTERN = re.compile(r"\braw(?:get|set)\s*\(\s*\(*\s*_G\b")
RAW_GLOBAL_CALL_PATTERN = re.compile(r"\braw(?:get|set)\s*\(\s*\(*\s*_G\s*\)*\s*,\s*([^,\)\n]+)")
RAW_GLOBAL_ALLOWLIST = (
    re.compile(r"""^["']ChatFrame["']\s*\.\."""),
    re.compile(r"""^["']ChatFrame\d+["']$"""),
    re.compile(r"""^["']BINDING_NAME_CLICK\s+"""),
)

ZERO_NUM = r"[+-]?(?:0[xX]0+(?:\.0*)?(?:[pP][+-]?\d+)?|(?:0+(?:\.0*)?|\.0+)(?:[eE][+-]?\d+)?)"
SET_ALPHA_ZERO_PATTERN = re.compile(
    rf"[:.]SetAlpha\s*\(\s*(?:[^,\)\n]+,\s*)?{ZERO_NUM}\s*\)"
)

SUMUNION_FORBIDDEN_PATTERNS = [
    (re.compile(r"\bSummonersUnionDB\b"), "disallowed SummonersUnionDB reference"),
    (re.compile(r"\bKeepUnionChannelLast\b"), "disallowed KeepUnionChannelLast reference"),
    (re.compile(r"""1~Q(?:~|["'])"""), "disallowed 1~Q query payload"),
    (re.compile(r"1~[FRXYB]~"), "disallowed SUMUNION flag/sync payload 1~[FRXYB]~"),
]


LONG_BRACKET_OPEN = re.compile(r"\[(=*)\[")
LUA_IDENT_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
LUA_NUMBER_RE = re.compile(
    r"0[xX][0-9a-fA-F]+"
    r"|(?:\d+\.\d+|\d+\.(?!\.)|\.\d+|\d+)(?:[eE][+-]?\d+)?"
)
LUA_WS_RE = re.compile(r"[ \t\f\v\r\n]+")
LUA_PUNCT_RE = re.compile(
    r"\.\.\.|\.\.|==|~=|<=|>=|//|<<|>>|::|[+\-*/%^#<>=(){}\[\];:,.&|~]"
)


def _display_path(path: Path) -> str:
    try:
        return path.relative_to(ROOT).as_posix()
    except ValueError:
        return str(path)


def read_text_lf(path: Path) -> str:
    """Read UTF-8 text with CRLF normalized to LF."""
    return path.read_bytes().replace(b"\r\n", b"\n").decode("utf-8")


def utf8_len(text: str) -> int:
    return len(text.encode("utf-8"))


def _needs_token_space(prev_kind: str, prev_text: str, kind: str, text: str) -> bool:
    if prev_kind in ("word", "number") and kind in ("word", "number"):
        return True
    if prev_kind == "number" and text.startswith("."):
        return True
    if prev_text.endswith(".") and (
        text.startswith(".") or (prev_text == "." and kind == "number")
    ):
        return True
    if prev_text == "-" and text.startswith("-"):
        return True
    if prev_text == "[" and (text.startswith("[") or text.startswith("=")):
        return True
    if prev_text in ("=", "<", ">", "~") and text.startswith("="):
        return True
    if prev_text == "/" and text.startswith("/"):
        return True
    if prev_text == "<" and text.startswith("<"):
        return True
    if prev_text == ">" and text.startswith(">"):
        return True
    if prev_text == ":" and text.startswith(":"):
        return True
    return False


def strip_lua_source_for_size(src: str) -> str:
    """Standalone Lua 5.1 lexer/stripper removing comments and collapsing non-string whitespace."""
    out: list[str] = []
    prev_kind = ""
    prev_text = ""
    i = 0
    n = len(src)

    def emit(kind: str, text: str) -> None:
        nonlocal prev_kind, prev_text
        if prev_kind and _needs_token_space(prev_kind, prev_text, kind, text):
            out.append(" ")
        out.append(text)
        prev_kind = kind
        prev_text = text

    while i < n:
        ch = src[i]
        if ch in " \t\f\v\r\n":
            m = LUA_WS_RE.match(src, i)
            i = m.end() if m else i + 1
            continue
        if ch == "-" and src.startswith("--", i):
            m = LONG_BRACKET_OPEN.match(src, i + 2)
            if m:
                closer = "]" + m.group(1) + "]"
                end = src.find(closer, m.end())
                i = n if end == -1 else end + len(closer)
            else:
                end = src.find("\n", i + 2)
                i = n if end == -1 else end + 1
            continue
        if ch == "[":
            m = LONG_BRACKET_OPEN.match(src, i)
            if m:
                closer = "]" + m.group(1) + "]"
                end = src.find(closer, m.end())
                end_pos = n if end == -1 else end + len(closer)
                emit("string", src[i:end_pos])
                i = end_pos
                continue
        if ch in ('"', "'"):
            quote = ch
            start = i
            i += 1
            while i < n:
                c = src[i]
                if c == "\\" and i + 1 < n:
                    i += 2
                    continue
                if c == quote:
                    i += 1
                    break
                i += 1
            emit("string", src[start:i])
            continue
        if ("a" <= ch <= "z") or ("A" <= ch <= "Z") or ch == "_":
            m = LUA_IDENT_RE.match(src, i)
            if m:
                emit("word", m.group(0))
                i = m.end()
                continue
        if ("0" <= ch <= "9") or (ch == "." and i + 1 < n and "0" <= src[i + 1] <= "9"):
            m = LUA_NUMBER_RE.match(src, i)
            if m:
                emit("number", m.group(0))
                i = m.end()
                continue
        m = LUA_PUNCT_RE.match(src, i)
        if m:
            emit("punct", m.group(0))
            i = m.end()
        else:
            emit("punct", ch)
            i += 1

    return "".join(out)


def strip_lua_comments_and_strings(src: str, keep_strings: bool = False) -> str:
    """Remove Lua comments and (unless keep_strings) quoted strings so checks avoid prose."""
    out = []
    i = 0
    n = len(src)
    while i < n:
        ch = src[i]
        if src.startswith("--", i):
            m = LONG_BRACKET_OPEN.match(src, i + 2)
            if m:
                closer = "]" + m.group(1) + "]"
                end = src.find(closer, m.end())
                i = n if end == -1 else end + len(closer)
            else:
                end = src.find("\n", i + 2)
                i = n if end == -1 else end
            out.append(" ")
        elif ch == "[":
            m = LONG_BRACKET_OPEN.match(src, i)
            if m:
                closer = "]" + m.group(1) + "]"
                end = src.find(closer, m.end())
                end_pos = n if end == -1 else end + len(closer)
                out.append(src[i:end_pos] if keep_strings else '""')
                i = end_pos
            else:
                out.append(ch)
                i += 1
        elif ch in ('"', "'"):
            quote = ch
            start = i
            i += 1
            while i < n:
                if src[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                if src[i] == quote:
                    i += 1
                    break
                i += 1
            out.append(src[start:i] if keep_strings else '""')
        else:
            out.append(ch)
            i += 1
    return "".join(out)


LUA_52_53_STDLIB_PATTERNS = [
    (re.compile(r"\btable\s*\.\s*unpack\b"), "Lua 5.2+ 'table.unpack'"),
    (re.compile(r"\btable\s*\.\s*move\b"), "Lua 5.3+ 'table.move'"),
    (re.compile(r"\butf8\s*\."), "Lua 5.3+ 'utf8.*'"),
    (re.compile(r"\bstring\s*\.\s*pack\b"), "Lua 5.3+ 'string.pack'"),
    (re.compile(r"\bstring\s*\.\s*unpack\b"), "Lua 5.3+ 'string.unpack'"),
    (re.compile(r"\bbit32\s*\."), "Lua 5.2+ 'bit32.*'"),
]


def check_lua_51_keywords(path: Path, code: str) -> list[str]:
    """Quick Lua 5.2+/5.3+ construct check; full syntax is verified by fengari."""
    errs = []
    if re.search(r"\bgoto\b", code):
        errs.append(f"{path.name}: Lua 5.2+ 'goto' keyword found")
    if re.search(r"::[A-Za-z_]\w*::", code):
        errs.append(f"{path.name}: Lua 5.2+ label '::name::' found")
    if "//" in code:
        errs.append(f"{path.name}: Lua 5.3+ floor division '//' found")
    if re.search(r"<<|>>", code):
        errs.append(f"{path.name}: Lua 5.3+ bitwise shift '<<'/'>>' found")
    if "&" in code:
        errs.append(f"{path.name}: Lua 5.3+ bitwise AND '&' found")
    if "|" in code:
        errs.append(f"{path.name}: Lua 5.3+ bitwise OR '|' found")
    if re.search(r"~(?!=)", code):
        errs.append(f"{path.name}: Lua 5.3+ bitwise operator '~' found")
    for pat, desc in LUA_52_53_STDLIB_PATTERNS:
        if pat.search(code):
            errs.append(f"{path.name}: {desc} found")
    return errs


def norm_place_token(text: str) -> str:
    t = text.lower()
    t = t.replace("'", "").replace("`", "")
    t = re.sub(r"[\x00-\x1f\x7f!\"#$%&'()*+,\-./:;<=>?@\[\\\]^_`{|}~]", " ", t)
    t = re.sub(r"\s+", " ", t).strip()
    return t


def parse_lua_string_literals(expr: str) -> list[str]:
    vals: list[str] = []
    for m in re.finditer(r'"((?:[^"\\]|\\.)*)"|\'((?:[^\'\\]|\\.)*)\'', expr):
        raw = m.group(1) if m.group(1) is not None else m.group(2)
        vals.append(raw.replace('\\"', '"').replace("\\'", "'"))
    return vals


def check_places_collisions(places_path: Path) -> list[str]:
    errs: list[str] = []
    if not places_path.exists():
        return [f"Missing {_display_path(places_path)}"]
    src = read_text_lf(places_path)
    src_no_comments = strip_lua_comments_and_strings(src, keep_strings=True)
    cat_m = re.search(r"\blocal\s+CATALOG\s*=\s*\{(.*?)\r?\n\}", src_no_comments, re.DOTALL)
    if not cat_m:
        return ["Places.lua: could not locate CATALOG table"]
    catalog_body = cat_m.group(1)
    p_call_re = re.compile(
        r'P\(\s*"([^"]+)"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"'
        r'(?:\s*,\s*\{([^}]*)\})?\s*\)'
    )
    entries = list(p_call_re.finditer(catalog_body))
    if not entries:
        return ["Places.lua: no CATALOG P(...) entries parsed"]
    total_p_calls = len(
        re.findall(r"\bP\s*\(", strip_lua_comments_and_strings(catalog_body, keep_strings=False))
    )
    if len(entries) != total_p_calls:
        errs.append(
            f"Places.lua: parsed {len(entries)} CATALOG P(...) entries, but found {total_p_calls} P(...) calls"
        )

    seen_tokens: dict[str, str] = {}
    for m in entries:
        key_raw, name_raw = m.group(1), m.group(2)
        aliases_raw = parse_lua_string_literals(m.group(6) or "")
        tokens = set()
        for candidate in (key_raw, name_raw, *aliases_raw):
            tok = norm_place_token(candidate)
            if tok:
                tokens.add(tok)
        stripped_key = re.sub(r"^the\s+", "", norm_place_token(key_raw))
        if stripped_key:
            tokens.add(stripped_key)
        for tok in sorted(tokens):
            owner = seen_tokens.get(tok)
            if owner is not None and owner != key_raw:
                errs.append(f"Places.lua alias collision on '{tok}': '{owner}' vs '{key_raw}'")
            else:
                seen_tokens[tok] = key_raw
    return errs


def audit_lua_source(label: str, raw: str, rel_posix: str = "") -> list[str]:
    errs: list[str] = []
    code = strip_lua_comments_and_strings(raw)
    code_with_strings = strip_lua_comments_and_strings(raw, keep_strings=True)

    lower = raw.lower()
    for banned in BANNED_NAMES:
        if banned in lower:
            errs.append(f"{label}: contains banned hardcoded name '{banned}'")
    for pat, desc in BANNED_VIP_PATTERNS:
        if pat.search(raw):
            errs.append(f"{label}: contains {desc}")
    for pat, desc in BANNED_TOS_PATTERNS:
        if pat.search(raw):
            errs.append(f"{label}: contains {desc}")
    if LOAD_CALL_PATTERN.search(code):
        errs.append(f"{label}: ToS-unsafe/banned API load()")

    if SEND_CHAT_PATTERN.search(code) and rel_posix not in SEND_CHAT_ALLOWED:
        errs.append(f"{label}: SendChatMessage only allowed in {sorted(SEND_CHAT_ALLOWED)}")

    if SWAP_CHANNEL_PATTERN.search(code_with_strings) and rel_posix not in SWAP_CHANNEL_ALLOWED:
        errs.append(
            f"{label}: SwapChatChannelsByChannelIndex only allowed in {sorted(SWAP_CHANNEL_ALLOWED)}"
        )

    if DYNAMIC_GLOBAL_PATTERN.search(code):
        errs.append(f"{label}: disallowed dynamic _G[...] lookup")

    for m in RAW_GLOBAL_ANY_PATTERN.finditer(code_with_strings):
        cm = RAW_GLOBAL_CALL_PATTERN.match(code_with_strings, m.start())
        arg2 = cm.group(1).strip() if cm else ""
        if not any(pat.match(arg2) for pat in RAW_GLOBAL_ALLOWLIST):
            errs.append(f"{label}: disallowed rawget/rawset(_G, ...) call")
            break

    if SET_ALPHA_ZERO_PATTERN.search(code):
        errs.append(f"{label}: disallowed SetAlpha(0) call")

    for pat, desc in SUMUNION_FORBIDDEN_PATTERNS:
        if pat.search(code_with_strings):
            errs.append(f"{label}: {desc}")

    errs.extend(check_lua_51_keywords(Path(label), code))
    return errs


def check_bindings_xml(bindings_path: Path, toc_rel_set: set[str]) -> tuple[list[str], int]:
    errs: list[str] = []
    if not bindings_path.exists():
        return [f"Missing {_display_path(bindings_path)}"], 0
    if "Bindings.xml" in toc_rel_set:
        errs.append("OpenSummon.toc must NOT list Bindings.xml (WoW auto-loads it)")
    raw = read_text_lf(bindings_path)
    try:
        root = ET.fromstring(raw)
        if root.tag != "Bindings":
            errs.append(f"Bindings.xml root tag must be <Bindings>, got <{root.tag}>")
        else:
            for child in root:
                if child.tag != "Binding":
                    errs.append(f"Bindings.xml disallowed child tag <{child.tag}>")
            for idx, elem in enumerate(root.iter("Binding"), 1):
                body = (elem.text or "").strip()
                if body:
                    bname = elem.attrib.get("name", f"#{idx}")
                    errs.extend(audit_lua_source(f"Bindings.xml[{bname}]", body, "Bindings.xml"))
    except ET.ParseError as exc:
        errs.append(f"Bindings.xml invalid XML: {exc}")
    return errs, utf8_len(raw)


def check_media(media_dir: Path) -> tuple[list[str], int, int]:
    errs: list[str] = []
    if not media_dir.exists():
        return [f"Missing media directory {_display_path(media_dir)}"], 0, 0
    tga_files = sorted(media_dir.glob("*.tga"))
    tga_names = {p.name for p in tga_files}
    for req in EXPECTED_MEDIA:
        if req not in tga_names:
            errs.append(f"Missing expected texture Media/{req}")
    total_media_bytes = 0
    for p in tga_files:
        data = p.read_bytes()
        total_media_bytes += len(data)
        if len(data) < 18:
            errs.append(f"Media/{p.name}: invalid TGA (<18 bytes)")
            continue
        w, h = struct.unpack("<HH", data[12:16])
        if w <= 0 or h <= 0 or (w & (w - 1)) != 0 or (h & (h - 1)) != 0:
            errs.append(f"Media/{p.name}: non-power-of-two dimensions {w}x{h}")
    if total_media_bytes >= MAX_MEDIA_BYTES:
        errs.append(f"Media total {total_media_bytes} bytes exceeds {MAX_MEDIA_BYTES} bytes")
    return errs, len(tga_files), total_media_bytes


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Policy, ToS-safety, TOC/orphan, Bindings XML, Places alias, and size audit for OpenSummon."
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=ADDON,
        help="Addon directory to audit (default: OpenSummon/).",
    )
    parser.add_argument(
        "--mode",
        choices=("source", "release", "auto"),
        default="auto",
        help="Budget mode: source, release, or auto (default: auto).",
    )
    parser.add_argument(
        "--release-budget",
        action="store_true",
        help="Force release mode (enforce 600 KiB packaged code budget).",
    )
    return parser.parse_args(argv)


def resolve_mode(mode: str, release_budget: bool) -> str:
    if release_budget:
        return "release"
    if mode == "auto":
        return "source"
    return mode


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    effective_mode = resolve_mode(args.mode, args.release_budget)

    addon_dir = args.root.resolve()
    toc_path = addon_dir / "OpenSummon.toc"
    bindings_path = addon_dir / "Bindings.xml"
    init_lua = addon_dir / "Core" / "Init.lua"
    places_lua = addon_dir / "Core" / "Places.lua"
    media_dir = addon_dir / "Media"

    errors: list[str] = []

    if not toc_path.exists():
        print(f"FAIL: missing TOC {toc_path}")
        return 1

    toc_text = read_text_lf(toc_path)
    toc_bytes = utf8_len(toc_text)
    toc_ver_m = re.search(r"^##\s*Version:\s*(\S+)", toc_text, re.MULTILINE)
    toc_version = toc_ver_m.group(1).strip() if toc_ver_m else ""
    if not toc_version:
        errors.append("OpenSummon.toc missing ## Version:")

    init_ver = ""
    if init_lua.exists():
        init_text = read_text_lf(init_lua)
        init_ver_m = re.search(r"""\bOS\.VERSION\s*=\s*(["'])([^"']+)\1""", init_text)
        init_ver = init_ver_m.group(2).strip() if init_ver_m else ""
        if not init_ver:
            errors.append("Core/Init.lua missing OS.VERSION")
    else:
        errors.append("Missing Core/Init.lua")

    if toc_version and init_ver and toc_version != init_ver:
        errors.append(f"Version mismatch: OpenSummon.toc={toc_version} vs OS.VERSION={init_ver}")

    toc_lines = [
        line.strip()
        for line in toc_text.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    if not toc_lines:
        errors.append("OpenSummon.toc lists no Lua files")

    toc_rel_posix = [rel.replace("\\", "/") for rel in toc_lines]
    toc_rel_set = set(toc_rel_posix)
    for rel in toc_rel_posix:
        if not rel.lower().endswith(".lua"):
            errors.append(f"OpenSummon.toc lists non-Lua file: {rel}")
        if not (addon_dir / rel).exists():
            errors.append(f"TOC file missing on disk: {rel}")

    lua_files = sorted(addon_dir.rglob("*.lua"))
    disk_lua_rel = {lf.relative_to(addon_dir).as_posix() for lf in lua_files}
    for orphan in sorted(disk_lua_rel - toc_rel_set):
        errors.append(f"Orphan Lua file not listed in OpenSummon.toc: {orphan}")

    bindings_errs, bindings_bytes = check_bindings_xml(bindings_path, toc_rel_set)
    errors.extend(bindings_errs)

    raw_code_bytes = toc_bytes + bindings_bytes
    stripped_code_bytes = toc_bytes + bindings_bytes
    for lf in lua_files:
        rel_posix = lf.relative_to(addon_dir).as_posix()
        raw = read_text_lf(lf)
        raw_code_bytes += utf8_len(raw)
        if effective_mode == "source":
            stripped_code_bytes += utf8_len(strip_lua_source_for_size(raw))
        errors.extend(audit_lua_source(rel_posix, raw, rel_posix))

    errors.extend(check_places_collisions(places_lua))
    media_errs, media_count, media_bytes = check_media(media_dir)
    errors.extend(media_errs)

    if effective_mode == "source":
        if raw_code_bytes >= MAX_RAW_SOURCE_BYTES:
            errors.append(
                f"Total raw source size {raw_code_bytes} bytes ({raw_code_bytes / 1024:.1f} KiB) "
                f"exceeds limit {MAX_RAW_SOURCE_BYTES} bytes ({MAX_RAW_SOURCE_BYTES // 1024} KiB)"
            )
        if stripped_code_bytes >= MAX_STRIPPED_SOURCE_BYTES:
            errors.append(
                f"Total stripped source size {stripped_code_bytes} bytes ({stripped_code_bytes / 1024:.1f} KiB) "
                f"exceeds limit {MAX_STRIPPED_SOURCE_BYTES} bytes ({MAX_STRIPPED_SOURCE_BYTES // 1024} KiB)"
            )
        size_summary = (
            f"raw={raw_code_bytes} B ({raw_code_bytes / 1024:.1f} KiB < {MAX_RAW_SOURCE_BYTES // 1024} KiB), "
            f"stripped={stripped_code_bytes} B ({stripped_code_bytes / 1024:.1f} KiB < {MAX_STRIPPED_SOURCE_BYTES // 1024} KiB)"
        )
    else:
        if raw_code_bytes >= MAX_RELEASE_CODE_BYTES:
            errors.append(
                f"Total release code size {raw_code_bytes} bytes ({raw_code_bytes / 1024:.1f} KiB) "
                f"exceeds limit {MAX_RELEASE_CODE_BYTES} bytes ({MAX_RELEASE_CODE_BYTES // 1024} KiB)"
            )
        size_summary = (
            f"release={raw_code_bytes} B ({raw_code_bytes / 1024:.1f} KiB < {MAX_RELEASE_CODE_BYTES // 1024} KiB)"
        )

    if errors:
        print(f"FAIRNESS AUDIT FAILED [{effective_mode}]:")
        for e in errors:
            print(f"  - {e}")
        return 1

    print(
        f"FAIRNESS AUDIT PASSED: [{effective_mode}] v{toc_version}, {len(lua_files)} Lua files ({len(toc_lines)} TOC, 0 orphans), "
        f"Bindings.xml valid, 0 Places collisions, "
        f"{size_summary}, "
        f"media={media_count} TGAs ({media_bytes} B / {media_bytes / 1024:.1f} KiB < {MAX_MEDIA_BYTES // 1024} KiB), "
        f"0 banned names/VIP/ToS APIs."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
