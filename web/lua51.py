"""Rewrite LuaJIT-only syntax into plain Lua 5.1 syntax.

love.js runs PUC Lua 5.1, but Balatro and its mods target LuaJIT. This module
handles the two syntax gaps found in practice:

* forward `goto L` / `::L::` (the "continue" idiom). The statements from the
  first goto up to the label are wrapped in `repeat ... until true`, and each
  `goto L` becomes `do break end`.
* string escapes that 5.1 does not know (`\\xXX`, `\\z`, `\\u{XXXX}`). 5.1
  silently turns them into wrong text, so they are rewritten to `\\ddd`.

Edits never add or remove newlines, so line numbers in errors stay the same.
Anything the rewrite cannot prove safe raises Unsupported.
"""
import re

KEYWORDS = {
    "and", "break", "do", "else", "elseif", "end", "false", "for", "function",
    "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then",
    "true", "until", "while",
}


class Unsupported(Exception):
    pass


class Tok:
    __slots__ = ("kind", "val", "pos", "end", "line")

    def __init__(self, kind, val, pos, end, line):
        self.kind, self.val, self.pos, self.end, self.line = kind, val, pos, end, line

    def __repr__(self):
        return f"{self.kind}:{self.val!r}@{self.line}"


_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
_NUM = re.compile(r"0[xX][0-9a-fA-F]*(?:\.[0-9a-fA-F]*)?(?:[pP][+-]?[0-9]+)?(?:[uU]?[lL][lL]|[iI])?"
                  r"|(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?(?:[uU]?[lL][lL]|[iI])?")
_LONG_OPEN = re.compile(r"\[(=*)\[")
_OPS = ["...", "..", "::", "==", "~=", "<=", ">=", "<<", ">>", "//"]


def tokenize(src):
    toks, i, n, line = [], 0, len(src), 1
    while i < n:
        c = src[i]
        if c == "\n":
            line += 1; i += 1; continue
        if c in " \t\r\f\v":
            i += 1; continue
        if src.startswith("--", i):
            m = _LONG_OPEN.match(src, i + 2)
            if m:
                close = "]" + m.group(1) + "]"
                j = src.find(close, m.end())
                if j < 0:
                    raise Unsupported(f"line {line}: unfinished long comment")
                j += len(close)
            else:
                j = src.find("\n", i)
                j = n if j < 0 else j
            line += src.count("\n", i, j); i = j; continue
        if c == "#" and i == 0 and src.startswith("#!"):
            j = src.find("\n"); i = n if j < 0 else j; continue
        m = _LONG_OPEN.match(src, i) if c == "[" else None
        if m:
            close = "]" + m.group(1) + "]"
            j = src.find(close, m.end())
            if j < 0:
                raise Unsupported(f"line {line}: unfinished long string")
            j += len(close)
            toks.append(Tok("longstr", src[i:j], i, j, line))
            line += src.count("\n", i, j); i = j; continue
        if c in "\"'":
            j = i + 1
            while j < n and src[j] != c:
                if src[j] == "\\":
                    j += 1
                    if src[j] == "z":  # \z skips following whitespace, newlines included
                        while j + 1 < n and src[j + 1] in " \t\r\n\f\v":
                            j += 1
                elif src[j] == "\n":
                    raise Unsupported(f"line {line}: unfinished string")
                j += 1
            if j >= n:
                raise Unsupported(f"line {line}: unfinished string")
            j += 1
            toks.append(Tok("str", src[i:j], i, j, line))
            line += src.count("\n", i, j); i = j; continue
        if c.isdigit() or (c == "." and i + 1 < n and src[i + 1].isdigit()):
            m = _NUM.match(src, i)
            toks.append(Tok("num", m.group(0), i, m.end(), line)); i = m.end(); continue
        m = _NAME.match(src, i)
        if m:
            w = m.group(0)
            toks.append(Tok("kw" if w in KEYWORDS else "name", w, i, m.end(), line))
            i = m.end(); continue
        for op in _OPS:
            if src.startswith(op, i):
                toks.append(Tok("op", op, i, i + len(op), line)); i += len(op); break
        else:
            toks.append(Tok("op", c, i, i + 1, line)); i += 1
    return toks


# ---------------------------------------------------------------- escapes

def _fix_string(s):
    """Return a 5.1-safe spelling of a short string literal, or None if unchanged."""
    if "\\" not in s:
        return None
    q, body = s[0], s[1:-1]
    out, i, changed = [], 0, False
    while i < len(body):
        ch = body[i]
        if ch != "\\":
            out.append(ch); i += 1; continue
        nx = body[i + 1]
        if nx == "x":
            out.append("\\%03d" % int(body[i + 2:i + 4], 16)); i += 4; changed = True
        elif nx == "z":
            i += 2; changed = True
            nl = 0
            while i < len(body) and body[i] in " \t\r\n\f\v":
                nl += body[i] == "\n"; i += 1
            if nl:
                raise Unsupported("\\z escape spans lines")  # would shift line numbers
        elif nx == "u" and body[i + 2] == "{":
            j = body.index("}", i)
            cp = int(body[i + 3:j], 16)
            out.extend("\\%03d" % b for b in chr(cp).encode("utf-8", "surrogatepass"))
            i = j + 1; changed = True
        elif nx.isdigit():
            j = i + 1
            while j < len(body) and j < i + 4 and body[j].isdigit():
                j += 1
            out.append(body[i:j]); i = j
        else:
            out.append(body[i:i + 2]); i += 2
    return q + "".join(out) + q if changed else None


# ---------------------------------------------------------------- goto

class Frame:
    _ids = 0

    def __init__(self, kind, parent, stmt, opener):
        Frame._ids += 1
        self.id = Frame._ids
        self.kind = kind          # chunk | function | loop | do | branch
        self.parent = parent
        self.stmt = stmt          # token index where the owning statement starts
        self.opener = opener      # token index of for/while/repeat/do/if/function
        self.labels = {}          # name -> token index of the first ':'
        self.pending_do = False   # for/while waiting for its `do`
        self.close = None         # token index of the closing end/until

    def chain(self):
        f = self
        while f:
            yield f
            f = f.parent


def _scan(toks):
    """Build frames; return (gotos, labels, breaks, frame_at) with frame paths."""
    root = Frame("chunk", None, 0, 0)
    stack = [root]
    gotos, breaks = [], []
    frame_of = [None] * len(toks)
    i = 0
    while i < len(toks):
        t = toks[i]
        top = stack[-1]
        frame_of[i] = top
        v = t.val if t.kind in ("kw", "op") else None
        prev = toks[i - 1].val if i else None
        if v == "function":
            stack.append(Frame("function", top, i, i))
        elif v in ("for", "while"):
            f = Frame("loop", top, i, i); f.pending_do = True
            stack.append(f)
        elif v == "repeat":
            stack.append(Frame("loop", top, i, i))
        elif v == "do":
            if top.pending_do:
                top.pending_do = False
            else:
                stack.append(Frame("do", top, i, i))
        elif v == "if":
            stack.append(Frame("branch", top, i, i))
        elif v in ("elseif", "else"):
            if top.kind != "branch":
                raise Unsupported(f"line {t.line}: unexpected {v}")
            stack.pop().close = i
            stack.append(Frame("branch", top.parent, top.stmt, i))
        elif v == "end":
            if len(stack) == 1:
                raise Unsupported(f"line {t.line}: unexpected end")
            stack.pop().close = i
        elif v == "until":
            if top.kind != "loop" or toks[top.opener].val != "repeat":
                raise Unsupported(f"line {t.line}: unexpected until")
            stack.pop().close = i
        elif v == "goto" and i + 1 < len(toks) and toks[i + 1].kind == "name" and prev not in (".", ":"):
            gotos.append((i, toks[i + 1].val, top))
            i += 2; continue
        elif v == "::" and i + 2 < len(toks) and toks[i + 1].kind == "name" and toks[i + 2].val == "::":
            name = toks[i + 1].val
            if name in top.labels:
                raise Unsupported(f"line {t.line}: duplicate label {name}")
            top.labels[name] = i
            i += 3; continue
        elif v == "break":
            breaks.append((i, top))
        i += 1
    if len(stack) != 1:
        raise Unsupported("unbalanced blocks")
    return gotos, breaks, frame_of


def _child_toward(frame, block):
    """The frame directly inside `block` on the path from `frame` (or None if frame is block)."""
    prev = None
    for f in frame.chain():
        if f is block:
            return prev
        prev = f
    raise AssertionError


def _rewrite_gotos(src, toks):
    gotos, breaks, frame_of = _scan(toks)
    if not gotos:
        return []
    # Resolve each goto to (block, label index).
    regions = {}  # (block id, label name) -> dict
    for gi, name, frame in gotos:
        line = toks[gi].line
        block = None
        for f in frame.chain():
            if name in f.labels:
                block = f; break
            if f.kind == "function":
                break
        if block is None:
            raise Unsupported(f"line {line}: goto {name} has no visible label")
        li = block.labels[name]
        if li < gi:
            raise Unsupported(f"line {line}: backward goto {name}")
        if block.kind == "loop" and toks[block.opener].val == "repeat":
            raise Unsupported(f"line {line}: label {name} inside repeat-until")
        child = _child_toward(frame, block)
        start = gi if child is None else child.stmt
        key = (block.id, name)
        r = regions.setdefault(key, {"block": block, "label": li, "start": start, "gotos": [], "name": name})
        r["start"] = min(r["start"], start)
        r["gotos"].append((gi, frame))
    regs = sorted(regions.values(), key=lambda r: (r["start"], -r["label"]))

    # Regions must nest properly.
    for a in regs:
        for b in regs:
            if a is not b and a["start"] < b["start"] < a["label"] < b["label"]:
                raise Unsupported(f"line {toks[b['start']].line}: overlapping goto regions")

    def crossings(tok_index, frame, region):
        """Breakable constructs between a goto and its region, innermost first.

        Each item is (span_size, insert_pos) where insert_pos is just after the
        construct, the place for an `if FLAG then break end` check.
        """
        out = []
        for f in frame.chain():
            if f is region["block"]:
                break
            if f.kind == "function":
                raise Unsupported(f"line {toks[tok_index].line}: goto crosses a function")
            if f.kind == "loop":
                if toks[f.opener].val == "repeat":
                    raise Unsupported(f"line {toks[tok_index].line}: goto leaves a repeat-until loop")
                out.append((f.close - f.stmt, toks[f.close].end))
        for other in regs:
            if other is not region and region["start"] <= other["start"] and other["label"] <= region["label"] \
                    and other["start"] <= tok_index < other["label"] \
                    and any(f is other["block"] for f in frame.chain()) \
                    and any(f is region["block"] for f in other["block"].chain()):
                out.append((other["label"] - other["start"], toks[other["label"] + 2].end))
        return sorted(out)

    edits = []
    for n, r in enumerate(regs):
        # A bare `break` inside the region would now leave the wrapper, not the loop.
        for bi, frame in breaks:
            if r["start"] <= bi < r["label"] and any(f is r["block"] for f in frame.chain()):
                inner_loop = False
                for f in frame.chain():
                    if f is r["block"]:
                        break
                    if f.kind in ("loop", "function"):
                        inner_loop = True; break
                if not inner_loop:
                    raise Unsupported(f"line {toks[bi].line}: break inside goto region")
        flag = f"__goto_{r['name']}_{n}"
        uses_flag = False
        checks = set()
        for gi, frame in r["gotos"]:
            cr = crossings(gi, frame, r)
            if cr:
                uses_flag = True
                checks.update(pos for _, pos in cr)
                edits.append((toks[gi].pos, toks[gi + 1].end, f"{flag} = true do break end"))
            else:
                edits.append((toks[gi].pos, toks[gi + 1].end, "do break end"))
        s_tok, l = toks[r["start"]], r["label"]
        edits.append((s_tok.pos, s_tok.pos, f"repeat local {flag} = false " if uses_flag else "repeat "))
        edits.append((toks[l].pos, toks[l + 2].end, " until true "))
        for pos in checks:
            edits.append((pos, pos, f" if {flag} then break end"))
    return edits


def convert(src):
    """Return (new_src, notes). Raises Unsupported if a construct can't be converted."""
    toks = tokenize(src)
    edits, notes = [], []
    for t in toks:
        if t.kind == "str":
            fixed = _fix_string(t.val)
            if fixed is not None:
                edits.append((t.pos, t.end, fixed))
                notes.append(f"line {t.line}: string escape")
    g = _rewrite_gotos(src, toks)
    if g:
        notes.append(f"{sum(1 for e in g if e[2].startswith('repeat '))} goto region(s)")
    edits += g
    if not edits:
        return src, notes
    # Apply from the end. Inserts at the same position keep their list order.
    edits.sort(key=lambda e: (e[0], e[1]))
    out, last = [], len(src)
    for a, b, text in reversed(edits):
        out.append(src[b:last]); out.append(text); last = a
    out.append(src[:last])
    return "".join(reversed(out)), notes
