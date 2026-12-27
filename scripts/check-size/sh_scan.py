"""Shell file scanner for function line spans (quotes, heredocs, ${})."""

from __future__ import annotations

import re

_NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_-]*$")
_KEYWORDS = frozenset({
    "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done",
    "case", "esac", "in", "select", "time", "coproc", "!",
})
_DELIMS = frozenset(" \t\r\n;|&(){}<>")
_WORD_STOP = frozenset(" \t\r\n;|&(){}<>'\"\\#")


def _parse_heredoc_delim(line: str, i: int) -> tuple[str, bool, int] | None:
    """Parse <<[-]DELIM starting right after '<<'."""
    n = len(line)
    if i < n and line[i] == "<":
        return None
    strip_tabs = i < n and line[i] == "-"
    i += int(strip_tabs)
    while i < n and line[i] in " \t":
        i += 1
    chars: list[str] = []
    while i < n and line[i] not in " \t\r\n;|&()<>":
        ch = line[i]
        if ch == "\\" and i + 1 < n:
            chars.append(line[i + 1])
            i += 2
        elif ch in ("'", '"'):
            i += 1
            while i < n and line[i] != ch:
                chars.append(line[i])
                i += 1
            i += int(i < n)
        else:
            chars.append(ch)
            i += 1
    return ("".join(chars), strip_tabs, i) if chars else None


def _is_boundary(line: str, idx: int) -> bool:
    return idx < 0 or idx >= len(line) or line[idx] in _DELIMS


def _step_quoted(line: str, i: int, state: list[object]) -> int:
    """Advance one step while inside single, ansi_c, or double quotes."""
    ch = line[i]
    quote = state[0]
    param_depth = int(state[1])  # type: ignore[arg-type]
    if quote == "single":
        if ch == "'":
            state[0] = None
        return i + 1
    if quote == "ansi_c":
        if ch == "\\":
            return i + 2
        if ch == "'":
            state[0] = None
        return i + 1
    if ch == "\\":
        return i + 2
    if ch == "$" and i + 1 < len(line) and line[i + 1] == "{":
        state[1] = param_depth + 1
        return i + 2
    if ch == "}" and param_depth > 0:
        state[1] = param_depth - 1
        return i + 1
    if ch == '"':
        state[0] = None
    return i + 1


def _step_unquoted(
    line: str, i: int, line_no: int, state: list[object],
    tokens: list[tuple[str, str, int]], heredocs: list[tuple[str, bool]],
) -> int:
    n, ch, param_depth = len(line), line[i], int(state[1])  # type: ignore[arg-type]
    if ch == "\\":
        return i + 2
    if ch == "$" and i + 1 < n and line[i + 1] == "'":
        state[0] = "ansi_c"
        return i + 2
    if ch in ("'", '"'):
        state[0] = "single" if ch == "'" else "double"
        return i + 1
    if ch == "$" and i + 1 < n and line[i + 1] == "{":
        state[1] = param_depth + 1
        return i + 2
    if ch == "}" and param_depth > 0:
        state[1] = param_depth - 1
        return i + 1
    if param_depth > 0 or ch in " \t\r":
        return i + 1
    if ch == "#" and _is_boundary(line, i - 1):
        return n
    if ch == "<" and i + 1 < n and line[i + 1] == "<":
        if i + 2 < n and line[i + 2] == "<":
            return i + 3
        hd = _parse_heredoc_delim(line, i + 2)
        if hd is not None:
            heredocs.append((hd[0], hd[1]))
            return hd[2]
    if ch in ("{", "}") and _is_boundary(line, i - 1) and _is_boundary(line, i + 1):
        tokens.append(("lbrace" if ch == "{" else "rbrace", ch, line_no))
        return i + 1
    if ch in "();|&":
        tokens.append((ch, ch, line_no))
        return i + 1
    if ch in "<>{}#":
        return i + 1
    start = i
    while i < n and line[i] not in _WORD_STOP:
        i += 1
    tokens.append(("word", line[start:i], line_no))
    return i


def _tokenize_sh(src: str) -> list[tuple[str, str, int]]:
    tokens: list[tuple[str, str, int]] = []
    heredocs: list[tuple[str, bool]] = []
    state: list[object] = [None, 0]
    for line_no, raw in enumerate(src.splitlines(), 1):
        if heredocs:
            delim, strip_tabs = heredocs[0]
            if (raw.lstrip("\t") if strip_tabs else raw) == delim:
                heredocs.pop(0)
            continue
        i, n = 0, len(raw)
        while i < n:
            if state[0] is not None:
                i = _step_quoted(raw, i, state)
            else:
                i = _step_unquoted(raw, i, line_no, state, tokens, heredocs)
        tokens.append(("nl", "\n", line_no))
    return tokens


def _match_fn_header(tokens: list[tuple[str, str, int]], i: int) -> tuple[str, int, int] | None:
    n = len(tokens)
    kind, text, line = tokens[i]
    if kind != "word":
        return None
    if text == "function" and i + 1 < n and tokens[i + 1][0] == "word":
        name = tokens[i + 1][1]
        j = i + 2
        if j + 1 < n and tokens[j][0] == "(" and tokens[j + 1][0] == ")":
            j += 2
        while j < n and tokens[j][0] == "nl":
            j += 1
        if j < n and tokens[j][0] == "lbrace" and _NAME_RE.match(name):
            return name, line, j
        return None
    if text not in _KEYWORDS and _NAME_RE.match(text):
        if i + 2 < n and tokens[i + 1][0] == "(" and tokens[i + 2][0] == ")":
            j = i + 3
            while j < n and tokens[j][0] == "nl":
                j += 1
            if j < n and tokens[j][0] == "lbrace":
                return text, line, j
    return None


def scan_sh(src: str) -> tuple[list[tuple[str, int, int, int]], list[str]]:
    """Return (functions, errors) for a shell script."""
    tokens = _tokenize_sh(src)
    pending: dict[int, tuple[str, int]] = {}
    for i in range(len(tokens)):
        if i > 0 and tokens[i - 1][0] not in ("nl", ";", "|", "&", "lbrace", "rbrace", "("):
            continue
        hdr = _match_fn_header(tokens, i)
        if hdr is not None:
            pending[hdr[2]] = (hdr[0], hdr[1])

    funcs: list[tuple[str, int, int, int]] = []
    errors: list[str] = []
    stack: list[tuple[str, int, int]] = []
    depth = 0
    for i, (kind, _, line) in enumerate(tokens):
        if kind == "lbrace":
            depth += 1
            if i in pending:
                stack.append((pending[i][0], pending[i][1], depth))
        elif kind == "rbrace":
            if stack and stack[-1][2] == depth:
                name, sig_line, _ = stack.pop()
                funcs.append((name, sig_line, line, line - sig_line + 1))
            depth -= 1
            if depth < 0:
                errors.append(f"line {line}: unbalanced '}}'")
                depth = 0
    if depth != 0:
        errors.append(f"EOF: unbalanced '{{' (remaining depth {depth})")
    return funcs, errors
