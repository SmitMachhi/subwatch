"""Python file scanner using stdlib ast for function line spans."""

from __future__ import annotations

import ast


def scan_py(src: str, filename: str) -> tuple[list[tuple[str, int, int, int]], list[str]]:
    """Return (functions, errors) for a Python source file."""
    try:
        tree = ast.parse(src, filename=filename)
    except SyntaxError as exc:
        line = exc.lineno or 0
        return [], [f"line {line}: SyntaxError: {exc.msg}"]

    funcs: list[tuple[str, int, int, int]] = []
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            end_line = node.end_lineno or node.lineno
            span = end_line - node.lineno + 1
            funcs.append((node.name, node.lineno, end_line, span))

    funcs.sort(key=lambda item: (item[1], item[0]))
    return funcs, []
