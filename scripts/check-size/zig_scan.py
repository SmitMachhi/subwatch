"""Zig file scanner for function line spans and forbidden test blocks."""

from __future__ import annotations

_TYPE_BRACE_KWS = frozenset({"error", "struct", "enum", "union", "opaque"})


def _skip_quoted(src: str, i: int, quote: str, line: int) -> tuple[int, int]:
    """Skip a double-quoted string or single-quoted char literal."""
    n = len(src)
    i += 1
    while i < n:
        ch = src[i]
        if ch == "\\":
            i += 2
            continue
        if ch == "\n":
            line += 1
        if ch == quote:
            return i + 1, line
        i += 1
    return n, line


def _skip_ident(src: str, i: int) -> int:
    n = len(src)
    while i < n and (src[i].isalnum() or src[i] == "_"):
        i += 1
    return i


def _tokenize_step(src: str, i: int, line: int) -> tuple[tuple[str, str, int] | None, int, int]:
    n = len(src)
    ch = src[i]
    if ch == "\n":
        return None, i + 1, line + 1
    if ch in " \t\r":
        return None, i + 1, line
    if ch == "/" and i + 1 < n and src[i + 1] == "/":
        nl = src.find("\n", i + 2)
        return None, (n if nl == -1 else nl), line
    if ch == "\\" and i + 1 < n and src[i + 1] == "\\":
        nl = src.find("\n", i + 2)
        return ("str", "", line), (n if nl == -1 else nl), line
    if ch == '"' or ch == "'":
        end_i, end_line = _skip_quoted(src, i, ch, line)
        return ("str", "", line), end_i, end_line
    if ch == "@" and i + 1 < n and src[i + 1] == '"':
        end_i, end_line = _skip_quoted(src, i + 1, '"', line)
        return ("ident", src[i:end_i], line), end_i, end_line
    if ch.isalpha() or ch == "_":
        end_i = _skip_ident(src, i + 1)
        return ("ident", src[i:end_i], line), end_i, line
    return ("punct", ch, line), i + 1, line


def tokenize(src: str) -> list[tuple[str, str, int]]:
    """Tokenize Zig source, skipping comments, strings, \\\\ lines, and chars."""
    tokens: list[tuple[str, str, int]] = []
    i, n, line = 0, len(src), 1
    while i < n:
        tok, i, line = _tokenize_step(src, i, line)
        if tok is not None:
            tokens.append(tok)
    return tokens


def _skip_balanced(tokens: list[tuple[str, str, int]], i: int, open_ch: str, close_ch: str) -> int:
    depth = 1
    i += 1
    while i < len(tokens) and depth > 0:
        kind, text, _ = tokens[i]
        if kind == "punct" and text == open_ch:
            depth += 1
        elif kind == "punct" and text == close_ch:
            depth -= 1
        i += 1
    return i if depth == 0 else -1


def _find_fn_body(tokens: list[tuple[str, str, int]], fn_idx: int) -> int | None:
    """Return token index of function body '{', or None for types/prototypes."""
    n = len(tokens)
    i = fn_idx + 1
    if i >= n or tokens[i][0] != "ident":
        return None
    i += 1
    if i >= n or tokens[i][:2] != ("punct", "("):
        return None
    i = _skip_balanced(tokens, i, "(", ")")
    if i == -1:
        return None
    type_brace = False
    while i < n:
        kind, text, _ = tokens[i]
        if kind == "punct" and text in (";", "="):
            return None
        if kind == "punct" and text in ("!", ","):
            type_brace = False
        elif kind == "ident" and text in _TYPE_BRACE_KWS:
            type_brace = True
        elif kind == "punct" and text == "(":
            i = _skip_balanced(tokens, i, "(", ")")
            if i == -1:
                return None
            continue
        elif kind == "punct" and text == "{":
            if type_brace:
                type_brace = False
                i = _skip_balanced(tokens, i, "{", "}")
                if i == -1:
                    return None
                continue
            return i
        i += 1
    return None


def _is_test_block(tokens: list[tuple[str, str, int]], i: int) -> bool:
    if i > 0 and tokens[i - 1][:2] == ("punct", "."):
        return False
    nxt = i + 1
    if nxt < len(tokens) and tokens[nxt][0] in ("str", "ident"):
        nxt += 1
    return nxt < len(tokens) and tokens[nxt][:2] == ("punct", "{")


def scan_zig(src: str) -> tuple[list[tuple[str, int, int, int]], list[int], list[str]]:
    """Return (functions, test_lines, errors) for a Zig source file."""
    tokens = tokenize(src)
    pending: dict[int, tuple[str, int]] = {}
    tests: list[int] = []
    for i, (kind, text, line) in enumerate(tokens):
        if kind != "ident":
            continue
        if text == "fn" and not (i > 0 and tokens[i - 1][:2] == ("punct", ".")):
            body_idx = _find_fn_body(tokens, i)
            if body_idx is not None:
                pending[body_idx] = (tokens[i + 1][1], line)
        elif text == "test" and _is_test_block(tokens, i):
            tests.append(line)

    funcs: list[tuple[str, int, int, int]] = []
    errors: list[str] = []
    stack: list[tuple[str, int, int]] = []
    depth = 0
    for i, (kind, text, line) in enumerate(tokens):
        if kind == "punct" and text == "{":
            depth += 1
            if i in pending:
                stack.append((pending[i][0], pending[i][1], depth))
        elif kind == "punct" and text == "}":
            if stack and stack[-1][2] == depth:
                name, sig_line, _ = stack.pop()
                funcs.append((name, sig_line, line, line - sig_line + 1))
            depth -= 1
            if depth < 0:
                errors.append(f"line {line}: unbalanced '}}'")
                depth = 0
    if depth != 0:
        errors.append(f"EOF: unbalanced '{{' (remaining depth {depth})")
    return funcs, tests, errors
