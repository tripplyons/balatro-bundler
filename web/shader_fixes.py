"""Make desktop GLSL shaders from mods compile as GLSL ES 1.00 (WebGL 1).

Desktop LOVE compiles shaders as GLSL 1.20, which converts int to float
where needed and allows `while` loops. GLSL ES 1.00 does neither, so some mod
shaders (Paperback's blindcolor, dichrome and fall) fail on the web and smods
swaps in a plain shader, which hides the effect. fix() rewrites:

1. Integer literals used as float operands: `t - 1` -> `t - 1.0`. Only in
   statements that mention no int variable, outside `[...]` and `for (...)`
   headers and preprocessor lines.
2. `while (cond) { ... }` -> `for (int i = 0; i < 256; i++) { if (!(cond)) break; ... }`.
   (WebGL 1 allows only for loops with a constant bound.)

fix() returns the text unchanged when nothing needs fixing.
"""
import re

_INT_DECL = re.compile(r"\b(?:int|ivec[234])\s+(\w+)")
_INT_LIT = re.compile(r"(?<![\w.])(\d+)(?![\w.])")
_STMT_END = set(";{}")
_WHILE = re.compile(r"\bwhile\s*\(")
_FUNC_INT = re.compile(r"\b(?:int|ivec[234])\s+\w+\s*\(")  # int-returning function


def _match_paren(text: str, i: int, open_ch: str, close_ch: str) -> int:
    """Index just past the bracket that closes text[i] (== open_ch)."""
    depth = 0
    for j in range(i, len(text)):
        c = text[j]
        if c == open_ch:
            depth += 1
        elif c == close_ch:
            depth -= 1
            if depth == 0:
                return j + 1
    raise ValueError("unbalanced " + open_ch)


def _strip_comments(text: str) -> str:
    """Same length as text, with comments blanked (newlines kept)."""
    def blank(m):
        return re.sub(r"[^\n]", " ", m.group(0))
    return re.sub(r"//[^\n]*|/\*.*?\*/", blank, text, flags=re.S)


def fix_while(text: str) -> tuple[str, int]:
    n = 0
    while True:
        code = _strip_comments(text)
        m = _WHILE.search(code)
        if not m:
            return text, n
        cond_start = m.end() - 1
        cond_end = _match_paren(code, cond_start, "(", ")")
        cond = text[cond_start + 1:cond_end - 1]
        k = cond_end
        while code[k].isspace():
            k += 1
        if code[k] != "{":
            return text, n  # single-statement body: leave it
        body_end = _match_paren(code, k, "{", "}")
        body = text[k + 1:body_end - 1]
        var = f"_wl{n}"
        new = (f"for (int {var} = 0; {var} < 256; {var}++) {{ if (!({cond})) break;"
               f"{body}}}")
        text = text[:m.start()] + new + text[body_end:]
        n += 1


def fix_int_literals(text: str) -> tuple[str, int]:
    code = _strip_comments(text)
    int_names = set(_INT_DECL.findall(code))
    out, n = [], 0
    # Walk statement by statement (split at ; { }), keeping every character.
    start = 0
    pieces = []
    for i, c in enumerate(code):
        if c in _STMT_END:
            pieces.append((start, i + 1))
            start = i + 1
    pieces.append((start, len(code)))
    for a, b in pieces:
        seg_code, seg = code[a:b], text[a:b]
        skip = (
            any(re.search(r"\b" + re.escape(v) + r"\b", seg_code) for v in int_names)
            or re.search(r"\b(?:int|ivec[234]|for|return)\b", seg_code)
            or seg_code.lstrip().startswith("#")
            or "#" in seg_code
        )
        if skip:
            out.append(seg)
            continue
        # Blank [...] index expressions so their literals stay int.
        masked = re.sub(r"\[[^\]]*\]", lambda m: " " * len(m.group(0)), seg_code)
        res, last = [], 0
        for m in _INT_LIT.finditer(masked):
            res.append(seg[last:m.end()])
            res.append(".0")
            last = m.end()
            n += 1
        res.append(seg[last:])
        out.append("".join(res))
    return "".join(out), n


def needs_fix(text: str) -> bool:
    code = _strip_comments(text)
    return bool(_WHILE.search(code)) or bool(
        re.search(r"[-+*/<>=]\s*\d+(?![\w.])|(?<![\w.])\d+\s*[-+*/<>]", code))


def fix(text: str) -> tuple[str, list[str]]:
    """Return (new text, list of change notes)."""
    notes = []
    text, w = fix_while(text)
    if w:
        notes.append(f"{w} while loop(s) bounded")
    new, k = fix_int_literals(text)
    if k:
        notes.append(f"{k} int literal(s) made float")
    return new, notes
