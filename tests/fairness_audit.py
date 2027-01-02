#!/usr/bin/env python3
"""Policy, ToS-safety, TOC/orphan, Bindings XML, Places alias, and size audit for OpenSummon."""

import argparse
import os
from pathlib import Path
import re
import stat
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

UTF8_BOM = b"\xef\xbb\xbf"

MAX_RELEASE_CODE_BYTES = 640 * 1024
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
LOAD_CALL_PATTERN = re.compile(r"""(?<![.:])\bload\s*(?:\(|["']|\[=*\[)""")
LOAD_REF_PATTERN = re.compile(r"(?:[.:]\s*)?\bload\b(?!\s*=(?!=))")

SEND_CHAT_PATTERN = re.compile(r"\bSendChatMessage\b")
SEND_CHAT_ALLOWED = {"Adapters/PublicChat.lua"}
SWAP_CHANNEL_PATTERN = re.compile(r"\bSwapChatChannelsByChannelIndex\b")
SWAP_CHANNEL_ALLOWED = {"Core/Init.lua"}

DYNAMIC_GLOBAL_PATTERN = re.compile(r"(?:\b_G|\(\s*_G\s*\))\s*\[")
ENV_REF_PATTERN = re.compile(r"(?:[.:]\s*)?\b_ENV\b")
GLOBAL_G_REF_PATTERN = re.compile(r"(?:[.:]\s*)?\b_G\b")
RAW_ANY_REF_PATTERN = re.compile(r"(?:[.:]\s*)?\braw(?:get|set)\b")
RAW_GLOBAL_ANY_PATTERN = re.compile(r"\braw(?:get|set)\s*\(\s*\(*\s*_G\b")
RAW_GLOBAL_CALL_PATTERN = re.compile(
    r"\braw(?:get|set)\s*\(\s*\(*\s*_G\s*\)*\s*,\s*([^,\)\n]+)([,\)])"
)
RAW_GLOBAL_ALLOWLIST = (
    re.compile(r"""^(["'])ChatFrame\1\s*\.\.\s*[A-Za-z_][A-Za-z0-9_]*$"""),
    re.compile(r"""^(["'])ChatFrame\d+\1$"""),
    re.compile(r"""^(["'])BINDING_NAME_CLICK\s+OpenSummon[A-Za-z0-9_]+:[A-Za-z0-9_]+\1$"""),
)

ZERO_NUM = r"[+-]?(?:0[xX]0+(?:\.0*)?(?:[pP][+-]?\d+)?|(?:0+(?:\.0*)?|\.0+)(?:[eE][+-]?\d+)?)"
SET_ALPHA_ZERO_PATTERN = re.compile(
    rf"[:.]SetAlpha\s*\(\s*(?:[^,\)\n]+,\s*)?{ZERO_NUM}\s*\)"
)

SUMUNION_FORBIDDEN_PATTERNS = [
    (re.compile(r"\bSummonersUnionDB\b"), "disallowed SummonersUnionDB reference"),
    (re.compile(r"\bKeepUnionChannelLast\b"), "disallowed KeepUnionChannelLast reference"),
    (re.compile(r"""1~Q(?:~|["'\]]|$)"""), "disallowed 1~Q query payload"),
    (re.compile(r"1~[FRXYB]~"), "disallowed SUMUNION flag/sync payload 1~[FRXYB]~"),
]

XML_FORBIDDEN_DECL_PATTERN = re.compile(r"<!\s*(?:DOCTYPE|ENTITY)\b", re.IGNORECASE)
BINDING_NAME_PATTERN = re.compile(
    r"^(?:OPENSUMMON_[A-Z0-9_]+|CLICK OpenSummon[A-Za-z0-9_]+:[A-Za-z0-9_]+)$"
)

LONG_BRACKET_OPEN = re.compile(r"\[(=*)\[")
SHORT_COMMENT_END = re.compile(r"[\r\n]")
LUA_IDENT_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
LUA_NUMBER_RE = re.compile(
    r"0[xX](?:[0-9a-fA-F]+\.(?!\.)[0-9a-fA-F]*|\.[0-9a-fA-F]+|[0-9a-fA-F]+)(?:[pP][+-]?\d+)?"
    r"|(?:\d+\.\d+|\d+\.(?!\.)|\.\d+|\d+)(?:[eE][+-]?\d+)?"
)
LUA_WS_RE = re.compile(r"[ \t\f\v\r\n]+")
LUA_PUNCT_RE = re.compile(
    r"\.\.\.|\.\.|==|~=|<=|>=|//|<<|>>|::|[+\-*/%^#<>=(){}\[\];:,.&|~]"
)
LUA_51_KEYWORDS = frozenset({
    "and", "break", "do", "else", "elseif", "end", "false", "for",
    "function", "if", "in", "local", "nil", "not", "or", "repeat",
    "return", "then", "true", "until", "while",
})
LUA_SHORT_ESCAPES = {
    "a": 0x07,
    "b": 0x08,
    "f": 0x0C,
    "n": 0x0A,
    "r": 0x0D,
    "t": 0x09,
    "v": 0x0B,
    "\\": ord("\\"),
    '"': ord('"'),
    "'": ord("'"),
    "\n": ord("\n"),
}


def _display_path(path: Path) -> str:
    try:
        return path.relative_to(ROOT).as_posix()
    except ValueError:
        return str(path)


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


def _has_symlink_component(base: Path, target: Path) -> bool:
    """Return True if target or any intermediate component below base is a symlink/junction."""
    try:
        rel_parts = target.relative_to(base).parts
    except ValueError:
        return _is_symlink_or_junction(target)
    cur = base
    for part in rel_parts:
        cur = cur / part
        if _is_symlink_or_junction(cur):
            return True
    return False


def read_text_lf(path: Path) -> str:
    """Read UTF-8 text with CRLF and lone CR normalized to LF."""
    return path.read_bytes().replace(b"\r\n", b"\n").replace(b"\r", b"\n").decode("utf-8")


def read_audited_text(path: Path, label: str, errors: list[str]) -> str:
    """Read UTF-8 text, flagging UTF-8 BOM and normalizing CRLF/CR to LF."""
    raw_bytes = path.read_bytes()
    if raw_bytes.startswith(UTF8_BOM):
        errors.append(f"{label}: UTF-8 BOM is not allowed")
        raw_bytes = raw_bytes[len(UTF8_BOM):]
    normalized = raw_bytes.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
    try:
        return normalized.decode("utf-8")
    except UnicodeDecodeError as exc:
        errors.append(f"{label}: invalid UTF-8 encoding: {exc}")
        return ""


def utf8_len(text: str) -> int:
    return len(text.encode("utf-8"))


def _scan_banned_metadata(label: str, raw: str) -> list[str]:
    errs: list[str] = []
    lower = raw.lower()
    for banned in BANNED_NAMES:
        if banned in lower:
            errs.append(f"{label}: contains banned hardcoded name '{banned}'")
    for pat, desc in BANNED_VIP_PATTERNS:
        if pat.search(raw):
            errs.append(f"{label}: contains {desc}")
    return errs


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


def tokenize_lua51(src: str) -> list[tuple[str, str, int, int]]:
    """Standalone Lua 5.1 lexer returning (kind, text, start_line, end_line) tokens."""
    src = src.replace("\r\n", "\n").replace("\r", "\n")
    tokens: list[tuple[str, str, int, int]] = []
    i = 0
    n = len(src)
    line = 1

    while i < n:
        ch = src[i]
        if ch in " \t\f\v\r\n":
            m = LUA_WS_RE.match(src, i)
            end_pos = m.end() if m else i + 1
            line += src.count("\n", i, end_pos)
            i = end_pos
            continue
        if ch == "-" and src.startswith("--", i):
            m = LONG_BRACKET_OPEN.match(src, i + 2)
            if m:
                closer = "]" + m.group(1) + "]"
                end = src.find(closer, m.end())
                end_pos = n if end == -1 else end + len(closer)
                line += src.count("\n", i, end_pos)
                i = end_pos
            else:
                m_end = SHORT_COMMENT_END.search(src, i + 2)
                if m_end is None:
                    i = n
                else:
                    line += 1
                    i = m_end.end()
            continue
        if ch == "[":
            m = LONG_BRACKET_OPEN.match(src, i)
            if m:
                closer = "]" + m.group(1) + "]"
                end = src.find(closer, m.end())
                end_pos = n if end == -1 else end + len(closer)
                start_line = line
                line += src.count("\n", i, end_pos)
                tokens.append(("string", src[i:end_pos], start_line, line))
                i = end_pos
                continue
        if ch in ('"', "'"):
            quote = ch
            start = i
            start_line = line
            i += 1
            while i < n:
                c = src[i]
                if c == "\\" and i + 1 < n:
                    if src[i + 1] == "\n":
                        line += 1
                    i += 2
                    continue
                if c == quote:
                    i += 1
                    break
                if c in ("\n", "\r"):
                    break
                i += 1
            tokens.append(("string", src[start:i], start_line, line))
            continue
        if ("a" <= ch <= "z") or ("A" <= ch <= "Z") or ch == "_":
            m = LUA_IDENT_RE.match(src, i)
            if m:
                tokens.append(("word", m.group(0), line, line))
                i = m.end()
                continue
        if ("0" <= ch <= "9") or (ch == "." and i + 1 < n and "0" <= src[i + 1] <= "9"):
            m = LUA_NUMBER_RE.match(src, i)
            if m:
                tokens.append(("number", m.group(0), line, line))
                i = m.end()
                continue
        m = LUA_PUNCT_RE.match(src, i)
        if m:
            tokens.append(("punct", m.group(0), line, line))
            i = m.end()
        else:
            tokens.append(("punct", ch, line, line))
            i += 1

    return tokens


def decode_lua_string_token(tok: str) -> str:
    """Decode a Lua 5.1 short or long-bracket string token to its runtime text."""
    if tok.startswith("["):
        m = LONG_BRACKET_OPEN.match(tok)
        if not m:
            return tok
        closer = "]" + m.group(1) + "]"
        body = tok[m.end() : len(tok) - len(closer)] if tok.endswith(closer) else tok[m.end() :]
        body = body.replace("\r\n", "\n").replace("\r", "\n")
        if body.startswith("\n"):
            body = body[1:]
        return body

    if len(tok) >= 2 and tok[0] in ('"', "'") and tok[-1] == tok[0]:
        inner = tok[1:-1]
    elif tok and tok[0] in ('"', "'"):
        inner = tok[1:]
    else:
        return tok

    buf = bytearray()
    j = 0
    m_len = len(inner)
    while j < m_len:
        c = inner[j]
        if c == "\\" and j + 1 < m_len:
            nxt = inner[j + 1]
            if nxt in LUA_SHORT_ESCAPES:
                buf.append(LUA_SHORT_ESCAPES[nxt])
                j += 2
                continue
            if "0" <= nxt <= "9":
                k = j + 1
                digits = []
                while k < m_len and len(digits) < 3 and "0" <= inner[k] <= "9":
                    digits.append(inner[k])
                    k += 1
                val = int("".join(digits))
                if val <= 255:
                    buf.append(val)
                else:
                    buf.extend(inner[j:k].encode("utf-8"))
                j = k
                continue
            buf.extend(nxt.encode("utf-8"))
            j += 2
            continue
        buf.extend(c.encode("utf-8"))
        j += 1
    return buf.decode("utf-8", errors="replace")


def strip_lua_source_for_size(src: str) -> str:
    """Standalone Lua 5.1 lexer/stripper removing comments and collapsing non-string whitespace."""
    src = src.replace("\r\n", "\n").replace("\r", "\n")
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
                m_end = SHORT_COMMENT_END.search(src, i + 2)
                i = n if m_end is None else m_end.end()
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
                if c in ("\n", "\r"):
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
    src = src.replace("\r\n", "\n").replace("\r", "\n")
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
                m_end = SHORT_COMMENT_END.search(src, i + 2)
                i = n if m_end is None else m_end.start()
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
                c = src[i]
                if c == "\\" and i + 1 < n:
                    i += 2
                    continue
                if c == quote:
                    i += 1
                    break
                if c in ("\n", "\r"):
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
    if re.search(
        r"\b0[xX](?:[0-9a-fA-F]*\.(?!\.)[0-9a-fA-F]*(?:[pP][+-]?\d+)?|[0-9a-fA-F]+[pP])",
        code,
    ):
        errs.append(f"{path.name}: Lua 5.2+ hexadecimal float literal found")
    if re.search(r"\b0[xX](?![0-9a-fA-F]|\.(?!\.))", code):
        errs.append(f"{path.name}: malformed bare hexadecimal literal '0x' found")
    if re.search(r";\s*;", code):
        errs.append(f"{path.name}: Lua 5.2+ empty statement ';;' found")
    for pat, desc in LUA_52_53_STDLIB_PATTERNS:
        if pat.search(code):
            errs.append(f"{path.name}: {desc} found")
    return errs


def _ends_lua_51_callable_expr(tokens: list[tuple[str, str, int, int]], idx: int) -> bool:
    """Return True if tokens[idx] ends a Lua 5.1 primaryexp (including bare string/table calls)."""
    cur = idx
    while cur >= 0:
        kind, text = tokens[cur][0], tokens[cur][1]
        if kind == "word":
            return text not in LUA_51_KEYWORDS
        if kind == "punct" and text in (")", "]"):
            return True
        if kind == "string":
            cur -= 1
            continue
        if kind == "punct" and text == "}":
            depth = 1
            j = cur - 1
            while j >= 0 and depth > 0:
                if tokens[j][0] == "punct":
                    if tokens[j][1] == "}":
                        depth += 1
                    elif tokens[j][1] == "{":
                        depth -= 1
                j -= 1
            if depth != 0:
                return False
            cur = j
            continue
        return False
    return False


def _check_lua_51_tokens(label: str, tokens: list[tuple[str, str, int, int]]) -> list[str]:
    """Check Lua 5.2+ short-string escapes and Lua 5.1 ambiguous newline-before-'('."""
    errs: list[str] = []
    reported_esc = False
    reported_ambig = False

    for idx, (kind, text, start_line, _end_line) in enumerate(tokens):
        if not reported_esc and kind == "string" and text and text[0] in ('"', "'"):
            inner = text[1:-1] if len(text) >= 2 and text[-1] == text[0] else text[1:]
            j = 0
            m_len = len(inner)
            while j < m_len:
                if inner[j] == "\\" and j + 1 < m_len:
                    nxt = inner[j + 1]
                    if (
                        nxt == "z"
                        or (
                            nxt == "x"
                            and j + 3 < m_len
                            and re.match(r"[0-9a-fA-F]{2}", inner[j + 2 : j + 4])
                        )
                        or (nxt == "u" and j + 2 < m_len and inner[j + 2] == "{")
                    ):
                        errs.append(
                            f"{label}: Lua 5.2+ string escape '\\{nxt}' on line {start_line}"
                        )
                        reported_esc = True
                        break
                    j += 2
                    continue
                j += 1

        if not reported_ambig and idx > 0 and kind == "punct" and text == "(":
            pk, pt, _psl, pel = tokens[idx - 1]
            if start_line > pel and _ends_lua_51_callable_expr(tokens, idx - 1):
                is_func_header = False
                if pk == "word":
                    j = idx - 1
                    while (
                        j >= 2
                        and tokens[j - 1][0] == "punct"
                        and tokens[j - 1][1] in (".", ":")
                        and tokens[j - 2][0] == "word"
                        and tokens[j - 2][1] not in LUA_51_KEYWORDS
                    ):
                        j -= 2
                    if j >= 1 and tokens[j - 1][0] == "word" and tokens[j - 1][1] == "function":
                        is_func_header = True
                if not is_func_header:
                    errs.append(
                        f"{label}: Lua 5.1 ambiguous newline before '(' on line {start_line} (add leading ';')"
                    )
                    reported_ambig = True

    return errs


def norm_place_token(text: str) -> str:
    t = text.replace("\u2019", "'").lower()
    t = t.replace("'", "").replace("`", "")
    t = re.sub(r"[\x00-\x1f\x7f!\"#$%&'()*+,\-./:;<=>?@\[\\\]^_`{|}~]", " ", t)
    t = re.sub(r"\s+", " ", t).strip()
    return t


def parse_lua_string_literals(expr: str) -> list[str]:
    vals: list[str] = []
    for kind, text, _sl, _el in tokenize_lua51(expr):
        if kind == "string":
            vals.append(decode_lua_string_token(text))
    return vals


def _split_top_level_tokens(
    tokens: list[tuple[str, str, int, int]],
    separators: tuple[str, ...],
    allow_trailing: bool = False,
) -> tuple[list[list[tuple[str, str, int, int]]], bool]:
    """Split a token slice by top-level separators; returns (items, has_empty_item)."""
    items: list[list[tuple[str, str, int, int]]] = []
    current: list[tuple[str, str, int, int]] = []
    depth = 0
    has_empty = False
    for tok in tokens:
        kind, text = tok[0], tok[1]
        if kind == "punct":
            if text in ("(", "{", "["):
                depth += 1
            elif text in (")", "}", "]"):
                depth -= 1
            elif depth == 0 and text in separators:
                if not current:
                    has_empty = True
                else:
                    items.append(current)
                    current = []
                continue
        current.append(tok)
    if current:
        items.append(current)
    elif items and not allow_trailing:
        has_empty = True
    return items, has_empty


def check_places_collisions(places_path: Path, check_bom: bool = True) -> list[str]:
    errs: list[str] = []
    if not places_path.exists():
        return [f"Missing {_display_path(places_path)}"]
    if check_bom:
        src = read_audited_text(places_path, "Core/Places.lua", errs)
    else:
        raw_bytes = places_path.read_bytes()
        if raw_bytes.startswith(UTF8_BOM):
            raw_bytes = raw_bytes[len(UTF8_BOM):]
        src = raw_bytes.replace(b"\r\n", b"\n").replace(b"\r", b"\n").decode("utf-8")

    tokens = tokenize_lua51(src)
    n_tok = len(tokens)

    catalog_starts: list[int] = []
    for idx in range(n_tok - 3):
        if (
            tokens[idx][0] == "word"
            and tokens[idx][1] == "local"
            and tokens[idx + 1][0] == "word"
            and tokens[idx + 1][1] == "CATALOG"
            and tokens[idx + 2][0] == "punct"
            and tokens[idx + 2][1] == "="
            and tokens[idx + 3][0] == "punct"
            and tokens[idx + 3][1] == "{"
        ):
            catalog_starts.append(idx + 3)

    if not catalog_starts:
        errs.append("Places.lua: could not locate CATALOG table")
        return errs
    if len(catalog_starts) > 1:
        errs.append(f"Places.lua: found {len(catalog_starts)} CATALOG table definitions (expected 1)")

    open_idx = catalog_starts[0]
    depth = 1
    close_idx = -1
    for idx in range(open_idx + 1, n_tok):
        kind, text = tokens[idx][0], tokens[idx][1]
        if kind == "punct" and text == "{":
            depth += 1
        elif kind == "punct" and text == "}":
            depth -= 1
            if depth == 0:
                close_idx = idx
                break
    if close_idx == -1:
        errs.append("Places.lua: unterminated CATALOG table")
        return errs

    catalog_tokens = tokens[open_idx + 1 : close_idx]
    items, has_empty_entry = _split_top_level_tokens(catalog_tokens, (",", ";"), allow_trailing=True)
    if has_empty_entry:
        errs.append("Places.lua: empty separator in CATALOG table")
    if not items:
        errs.append("Places.lua: no CATALOG P(...) entries parsed")
        return errs

    # Count all P(...) calls across the entire file (excluding local/table function definitions & members).
    total_p_calls = 0
    for idx in range(n_tok - 1):
        if (
            tokens[idx][0] == "word"
            and tokens[idx][1] == "P"
            and tokens[idx + 1][0] == "punct"
            and tokens[idx + 1][1] == "("
        ):
            if idx > 0 and (
                (tokens[idx - 1][0] == "word" and tokens[idx - 1][1] == "function")
                or (tokens[idx - 1][0] == "punct" and tokens[idx - 1][1] in (".", ":"))
            ):
                continue
            total_p_calls += 1

    parsed_entries: list[tuple[str, str, list[str]]] = []
    valid_p_count = 0

    for entry_idx, item in enumerate(items, 1):
        if (
            len(item) < 4
            or item[0][0] != "word"
            or item[0][1] != "P"
            or item[1][0] != "punct"
            or item[1][1] != "("
            or item[-1][0] != "punct"
            or item[-1][1] != ")"
        ):
            errs.append(f"Places.lua: CATALOG entry #{entry_idx} must be a P(...) call")
            continue

        # Ensure the closing ')' matches item[1] '(' and no trailing tokens follow.
        p_depth = 0
        matched_close = -1
        for k, tok in enumerate(item[1:], 1):
            if tok[0] == "punct" and tok[1] == "(":
                p_depth += 1
            elif tok[0] == "punct" and tok[1] == ")":
                p_depth -= 1
                if p_depth == 0:
                    matched_close = k
                    break
        if matched_close != len(item) - 1:
            errs.append(f"Places.lua: CATALOG entry #{entry_idx} has unexpected tokens after P(...)")
            continue

        arg_slices, has_empty_arg = _split_top_level_tokens(item[2:-1], (",",), allow_trailing=False)
        if has_empty_arg or len(arg_slices) not in (5, 6):
            errs.append(
                f"Places.lua: CATALOG P(...) entry #{entry_idx} must have 5 or 6 arguments (got {len(arg_slices)})"
            )
            continue

        entry_ok = True
        str_args: list[str] = []
        for arg_no in range(5):
            arg_toks = arg_slices[arg_no]
            if len(arg_toks) != 1 or arg_toks[0][0] != "string":
                errs.append(
                    f"Places.lua: CATALOG P(...) entry #{entry_idx} arg #{arg_no + 1} must be a double-quoted string"
                )
                entry_ok = False
                continue
            raw_lit = arg_toks[0][1]
            if not (len(raw_lit) >= 2 and raw_lit[0] == '"' and raw_lit[-1] == '"'):
                errs.append(
                    f"Places.lua: CATALOG P(...) entry #{entry_idx} arg #{arg_no + 1} must be a double-quoted string"
                )
                entry_ok = False
            decoded = decode_lua_string_token(raw_lit)
            if not decoded:
                errs.append(
                    f"Places.lua: CATALOG P(...) entry #{entry_idx} arg #{arg_no + 1} must be non-empty"
                )
                entry_ok = False
            str_args.append(decoded)

        aliases_raw: list[str] = []
        if len(arg_slices) == 6:
            a_toks = arg_slices[5]
            if (
                len(a_toks) < 2
                or a_toks[0][0] != "punct"
                or a_toks[0][1] != "{"
                or a_toks[-1][0] != "punct"
                or a_toks[-1][1] != "}"
            ):
                errs.append(
                    f"Places.lua: CATALOG P(...) entry #{entry_idx} arg #6 must be an alias table {{ ... }}"
                )
                entry_ok = False
            else:
                alias_items, has_empty_alias = _split_top_level_tokens(
                    a_toks[1:-1], (",", ";"), allow_trailing=True
                )
                if has_empty_alias:
                    errs.append(
                        f"Places.lua: CATALOG P(...) entry #{entry_idx} has empty alias separator"
                    )
                    entry_ok = False
                for alias_idx, at in enumerate(alias_items, 1):
                    if len(at) != 1 or at[0][0] != "string":
                        errs.append(
                            f"Places.lua: CATALOG P(...) entry #{entry_idx} alias #{alias_idx} must be a string literal"
                        )
                        entry_ok = False
                    else:
                        aliases_raw.append(decode_lua_string_token(at[0][1]))

        if len(str_args) == 5:
            parsed_entries.append((str_args[0], str_args[1], aliases_raw))
        if entry_ok:
            valid_p_count += 1

    if not parsed_entries:
        errs.append("Places.lua: no CATALOG P(...) entries parsed")
        return errs

    if valid_p_count != total_p_calls:
        errs.append(
            f"Places.lua: parsed {valid_p_count} CATALOG P(...) entries, but found {total_p_calls} P(...) calls"
        )

    seen_tokens: dict[str, str] = {}
    for key_raw, name_raw, aliases_raw in parsed_entries:
        tokens_set = set()
        for candidate in (key_raw, name_raw, *aliases_raw):
            tok = norm_place_token(candidate)
            if tok:
                tokens_set.add(tok)
        stripped_key = re.sub(r"^the\s+", "", norm_place_token(key_raw))
        if stripped_key:
            tokens_set.add(stripped_key)
        for tok in sorted(tokens_set):
            owner = seen_tokens.get(tok)
            if owner is not None and owner != key_raw:
                errs.append(f"Places.lua alias collision on '{tok}': '{owner}' vs '{key_raw}'")
            else:
                seen_tokens[tok] = key_raw
    return errs


def audit_lua_source(label: str, raw: str, rel_posix: str = "") -> list[str]:
    errs: list[str] = []
    if raw.startswith("\ufeff"):
        errs.append(f"{label}: UTF-8 BOM is not allowed")
        raw = raw[1:]

    code = strip_lua_comments_and_strings(raw)
    code_with_strings = strip_lua_comments_and_strings(raw, keep_strings=True)
    tokens = tokenize_lua51(raw)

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

    load_found = bool(LOAD_CALL_PATTERN.search(code))
    if not load_found:
        for m in LOAD_REF_PATTERN.finditer(code):
            if not m.group(0).startswith((".", ":")):
                load_found = True
                break
    if load_found:
        errs.append(f"{label}: ToS-unsafe/banned API load()")

    if SEND_CHAT_PATTERN.search(code) and rel_posix not in SEND_CHAT_ALLOWED:
        errs.append(f"{label}: SendChatMessage only allowed in {sorted(SEND_CHAT_ALLOWED)}")

    if SWAP_CHANNEL_PATTERN.search(code_with_strings) and rel_posix not in SWAP_CHANNEL_ALLOWED:
        errs.append(
            f"{label}: SwapChatChannelsByChannelIndex only allowed in {sorted(SWAP_CHANNEL_ALLOWED)}"
        )

    dynamic_g_flagged = False
    if DYNAMIC_GLOBAL_PATTERN.search(code):
        errs.append(f"{label}: disallowed dynamic _G[...] lookup")
        dynamic_g_flagged = True

    for m in ENV_REF_PATTERN.finditer(code):
        if not m.group(0).startswith((".", ":")):
            errs.append(f"{label}: disallowed _ENV reference")
            break

    allowed_raw_spans: list[tuple[int, int]] = []
    raw_violation = False
    for m in RAW_ANY_REF_PATTERN.finditer(code_with_strings):
        if m.group(0).startswith((".", ":")):
            continue
        fn_name = m.group(0).strip()
        cm = RAW_GLOBAL_CALL_PATTERN.match(code_with_strings, m.start())
        is_allowed = False
        if cm is not None:
            prefix = cm.group(0).split(",", 1)[0]
            parens_ok = (prefix.count("(") - 1) == prefix.count(")")
            delim_ok = (fn_name == "rawget" and cm.group(2) == ")") or (
                fn_name == "rawset" and cm.group(2) == ","
            )
            arg2 = cm.group(1).strip()
            if parens_ok and delim_ok and any(pat.match(arg2) for pat in RAW_GLOBAL_ALLOWLIST):
                is_allowed = True
                allowed_raw_spans.append((cm.start(), cm.end()))
        if not is_allowed and not raw_violation:
            errs.append(f"{label}: disallowed rawget/rawset(_G, ...) call")
            raw_violation = True

    for m in GLOBAL_G_REF_PATTERN.finditer(code_with_strings):
        if m.group(0).startswith((".", ":")):
            continue
        if any(s <= m.start() and m.end() <= e for s, e in allowed_raw_spans):
            continue
        tail = code_with_strings[m.end() :]
        if re.match(r"\s*\.(?!\.)", tail):
            continue
        if dynamic_g_flagged and re.match(r"\s*\[", tail):
            continue
        errs.append(f"{label}: disallowed dynamic/aliased _G access")
        break

    if SET_ALPHA_ZERO_PATTERN.search(code):
        errs.append(f"{label}: disallowed SetAlpha(0) call")

    decoded_strings = [decode_lua_string_token(t) for k, t, _sl, _el in tokens if k == "string"]
    for banned in BANNED_NAMES:
        if any(banned in s.lower() for s in decoded_strings) and banned not in lower:
            errs.append(f"{label}: contains escaped banned hardcoded name '{banned}'")

    for pat, desc in SUMUNION_FORBIDDEN_PATTERNS:
        if pat.search(code_with_strings) or any(pat.search(s) for s in decoded_strings):
            errs.append(f"{label}: {desc}")

    errs.extend(check_lua_51_keywords(Path(label), code))
    errs.extend(_check_lua_51_tokens(label, tokens))
    return errs


def check_bindings_xml(bindings_path: Path, toc_rel_set: set[str]) -> tuple[list[str], int]:
    errs: list[str] = []
    if _is_symlink_or_junction(bindings_path):
        return ["Bindings.xml must not be a symlink/junction"], 0
    if not bindings_path.exists():
        return [f"Missing {_display_path(bindings_path)}"], 0
    if "Bindings.xml" in toc_rel_set:
        errs.append("OpenSummon.toc must NOT list Bindings.xml (WoW auto-loads it)")
    raw = read_audited_text(bindings_path, "Bindings.xml", errs)
    errs.extend(_scan_banned_metadata("Bindings.xml", raw))
    if XML_FORBIDDEN_DECL_PATTERN.search(raw):
        errs.append("Bindings.xml must not contain <!DOCTYPE or <!ENTITY declarations")
        return errs, utf8_len(raw)
    try:
        root = ET.fromstring(raw)
        if root.tag != "Bindings":
            errs.append(f"Bindings.xml root tag must be <Bindings>, got <{root.tag}>")
        else:
            for child in root:
                if child.tag != "Binding":
                    errs.append(f"Bindings.xml disallowed child tag <{child.tag}>")
            for idx, elem in enumerate(root.iter("Binding"), 1):
                bname = elem.attrib.get("name", "")
                bname_label = bname or f"#{idx}"
                if not bname or not BINDING_NAME_PATTERN.match(bname):
                    errs.append(
                        f"Bindings.xml[{bname_label}]: disallowed or missing <Binding name=...>"
                    )
                if len(elem) > 0:
                    errs.append(
                        f"Bindings.xml[{bname_label}]: nested child elements are not allowed inside <Binding>"
                    )
                body = "".join(elem.itertext()).strip()
                if body:
                    errs.extend(audit_lua_source(f"Bindings.xml[{bname_label}]", body, "Bindings.xml"))
    except ET.ParseError as exc:
        errs.append(f"Bindings.xml invalid XML: {exc}")
    return errs, utf8_len(raw)


def check_media(media_dir: Path) -> tuple[list[str], int, int]:
    errs: list[str] = []
    if _is_symlink_or_junction(media_dir):
        return ["Media directory must not be a symlink/junction"], 0, 0
    if not media_dir.exists():
        return [f"Missing media directory {_display_path(media_dir)}"], 0, 0
    media_resolved = media_dir.resolve()
    tga_files: list[Path] = []
    for p in sorted(media_dir.iterdir()):
        if _is_symlink_or_junction(p):
            errs.append(f"Media/{p.name}: symlink/junction is not allowed")
            continue
        if p.is_file() and p.suffix.lower() == ".tga":
            if not p.resolve().is_relative_to(media_resolved):
                errs.append(f"Media/{p.name}: resolves outside Media directory")
                continue
            if p.suffix != ".tga":
                errs.append(f"Media/{p.name}: must use lowercase .tga extension")
            tga_files.append(p)
        else:
            errs.append(f"Media/{p.name}: unexpected non-TGA entry in Media/")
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
        help="Force release mode (enforce 640 KiB packaged code budget).",
    )
    args = parser.parse_args(argv)
    if args.mode == "source" and args.release_budget:
        parser.error("--release-budget cannot be combined with --mode source")
    return args


def resolve_mode(mode: str, release_budget: bool) -> str:
    if mode == "source" and release_budget:
        raise ValueError("--release-budget cannot be combined with --mode source")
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

    if _is_symlink_or_junction(toc_path):
        print(f"FAIL: TOC must not be a symlink/junction: {toc_path}")
        return 1
    if not toc_path.exists():
        print(f"FAIL: missing TOC {toc_path}")
        return 1

    toc_text = read_audited_text(toc_path, "OpenSummon.toc", errors)
    toc_bytes = utf8_len(toc_text)
    errors.extend(_scan_banned_metadata("OpenSummon.toc", toc_text))
    toc_ver_m = re.search(r"^##\s*Version:\s*(.+?)\s*$", toc_text, re.MULTILINE)
    toc_version = toc_ver_m.group(1).strip() if toc_ver_m else ""
    if not toc_version:
        errors.append("OpenSummon.toc missing ## Version:")

    init_ver = ""
    if _has_symlink_component(addon_dir, init_lua):
        errors.append("Core/Init.lua must not be or traverse a symlink/junction")
    elif init_lua.exists():
        init_raw_bytes = init_lua.read_bytes()
        if init_raw_bytes.startswith(UTF8_BOM):
            init_raw_bytes = init_raw_bytes[len(UTF8_BOM):]
        init_text = init_raw_bytes.replace(b"\r\n", b"\n").replace(b"\r", b"\n").decode(
            "utf-8", errors="replace"
        )
        init_code_with_strings = strip_lua_comments_and_strings(init_text, keep_strings=True)
        init_ver_matches = re.findall(
            r"""\bOS\.VERSION\s*=\s*(["'])([^"']+)\1""", init_code_with_strings
        )
        if not init_ver_matches:
            errors.append("Core/Init.lua missing OS.VERSION")
        else:
            if len(init_ver_matches) > 1:
                errors.append(
                    f"Core/Init.lua has multiple OS.VERSION assignments ({len(init_ver_matches)})"
                )
            init_ver = init_ver_matches[0][1].strip()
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
    toc_rel_set: set[str] = set()
    reported_toc_bad: set[str] = set()
    for rel in toc_rel_posix:
        if rel in toc_rel_set:
            errors.append(f"OpenSummon.toc lists duplicate entry: {rel}")
        toc_rel_set.add(rel)

        if not rel.endswith(".lua"):
            errors.append(f"OpenSummon.toc lists non-Lua or wrong-case file: {rel}")
            reported_toc_bad.add(rel)

        parts = rel.split("/")
        if (
            Path(rel).is_absolute()
            or rel.startswith("/")
            or ":" in rel
            or any(part in ("", ".", "..") for part in parts)
        ):
            errors.append(f"OpenSummon.toc lists unsafe path: {rel}")
            reported_toc_bad.add(rel)
            continue

        candidate = addon_dir / rel
        if _has_symlink_component(addon_dir, candidate):
            errors.append(f"OpenSummon.toc entry is or traverses a symlink/junction: {rel}")
            reported_toc_bad.add(rel)
            continue

        resolved = candidate.resolve()
        if not resolved.is_relative_to(addon_dir):
            errors.append(f"OpenSummon.toc entry escapes addon directory: {rel}")
            reported_toc_bad.add(rel)
            continue

        if not candidate.is_file():
            errors.append(f"TOC file missing on disk: {rel}")
            reported_toc_bad.add(rel)

    lua_files: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(addon_dir, followlinks=False):
        cur_dir = Path(dirpath)
        dirnames.sort()
        filenames.sort()
        kept_dirs: list[str] = []
        for dname in dirnames:
            dpath = cur_dir / dname
            if _is_symlink_or_junction(dpath):
                rel_d = dpath.relative_to(addon_dir).as_posix()
                errors.append(f"Symlink/junction not allowed inside addon directory: {rel_d}")
                continue
            kept_dirs.append(dname)
        dirnames[:] = kept_dirs
        for fname in filenames:
            p = cur_dir / fname
            rel_p = p.relative_to(addon_dir).as_posix()
            if _is_symlink_or_junction(p):
                errors.append(f"Symlink/junction not allowed inside addon directory: {rel_p}")
                continue
            if p.suffix.lower() == ".lua":
                if not p.resolve().is_relative_to(addon_dir):
                    errors.append(f"Lua file resolves outside addon directory: {rel_p}")
                    continue
                if p.suffix != ".lua":
                    errors.append(f"Lua file must use lowercase .lua extension: {rel_p}")
                lua_files.append(p)
            elif rel_p in ("OpenSummon.toc", "Bindings.xml"):
                continue
            elif rel_p.startswith("Media/") and "/" not in rel_p[len("Media/"):] and p.suffix.lower() == ".tga":
                continue
            else:
                errors.append(f"Unexpected file inside addon directory: {rel_p}")
    lua_files.sort()

    disk_lua_rel = {lf.relative_to(addon_dir).as_posix() for lf in lua_files}
    for orphan in sorted(disk_lua_rel - toc_rel_set):
        errors.append(f"Orphan Lua file not listed in OpenSummon.toc: {orphan}")
    for missing in sorted(toc_rel_set - disk_lua_rel):
        if missing not in reported_toc_bad:
            errors.append(f"OpenSummon.toc entry missing or case-mismatched on disk: {missing}")

    bindings_errs, bindings_bytes = check_bindings_xml(bindings_path, toc_rel_set)
    errors.extend(bindings_errs)

    raw_code_bytes = toc_bytes + bindings_bytes
    stripped_code_bytes = toc_bytes + bindings_bytes
    for lf in lua_files:
        rel_posix = lf.relative_to(addon_dir).as_posix()
        raw = read_audited_text(lf, rel_posix, errors)
        raw_code_bytes += utf8_len(raw)
        if effective_mode == "source":
            stripped_code_bytes += utf8_len(strip_lua_source_for_size(raw))
        errors.extend(audit_lua_source(rel_posix, raw, rel_posix))

    if _has_symlink_component(addon_dir, places_lua):
        errors.append("Core/Places.lua must not be or traverse a symlink/junction")
    else:
        places_in_lua_files = any(lf.resolve() == places_lua.resolve() for lf in lua_files) if places_lua.exists() else False
        errors.extend(check_places_collisions(places_lua, check_bom=not places_in_lua_files))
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
