"""Check repository file lengths, function lengths, and Zig test blocks."""

from __future__ import annotations

import sys
from pathlib import Path

from py_scan import scan_py
from sh_scan import scan_sh
from zig_scan import scan_zig

MAX_FILE_LINES = 200
MAX_FN_LINES = 50


def _collect_files(root: Path) -> list[Path]:
    files: list[Path] = []
    build_zig = root / "build.zig"
    if build_zig.is_file():
        files.append(build_zig)
    src_dir = root / "src"
    if src_dir.is_dir():
        files.extend(sorted(src_dir.rglob("*.zig")))
        files.extend(sorted(src_dir.rglob("*.css")))
    scripts_dir = root / "scripts"
    if scripts_dir.is_dir():
        files.extend(sorted(scripts_dir.rglob("*.sh")))
        files.extend(sorted(scripts_dir.rglob("*.py")))
    return files


def _check_one(
    path: Path,
    root: Path,
    violations: list[str],
) -> tuple[int, tuple[int, str, str] | None]:
    rel = path.relative_to(root).as_posix()
    text = path.read_text(encoding="utf-8")
    line_count = len(text.splitlines())
    if line_count > MAX_FILE_LINES:
        violations.append(f"{rel}:1: file too long ({line_count}/{MAX_FILE_LINES} lines)")

    suffix = path.suffix
    funcs: list[tuple[str, int, int, int]] = []
    errors: list[str] = []
    if suffix == ".zig":
        funcs, test_lines, errors = scan_zig(text)
        for tline in test_lines:
            violations.append(f"{rel}:{tline}: forbidden Zig test block")
    elif suffix == ".sh":
        funcs, errors = scan_sh(text)
    elif suffix == ".py":
        funcs, errors = scan_py(text, rel)

    for err in errors:
        violations.append(f"{rel}: {err}")

    max_fn: tuple[int, str, str] | None = None
    for name, sig_line, _, span in funcs:
        if span > MAX_FN_LINES:
            violations.append(
                f"{rel}:{sig_line}: function '{name}' too long ({span}/{MAX_FN_LINES} lines)"
            )
        if max_fn is None or span > max_fn[0]:
            max_fn = (span, f"{rel}:{sig_line}", name)

    return line_count, max_fn


def main(argv: list[str]) -> int:
    if len(argv) > 2:
        print("Usage: scripts/check-size.sh [repo-root]", file=sys.stderr)
        return 1
    if len(argv) == 2:
        root = Path(argv[1]).resolve()
    else:
        root = Path(__file__).resolve().parents[2]
    if not root.is_dir():
        print(f"Error: repo root not found: {root}", file=sys.stderr)
        return 1

    files = _collect_files(root)
    if not files:
        print(f"Error: no matching source files found under {root}", file=sys.stderr)
        return 1

    violations: list[str] = []
    max_file = (0, "")
    max_fn = (0, "-", "-")
    for path in files:
        line_count, file_max_fn = _check_one(path, root, violations)
        rel = path.relative_to(root).as_posix()
        if line_count > max_file[0]:
            max_file = (line_count, rel)
        if file_max_fn is not None and file_max_fn[0] > max_fn[0]:
            max_fn = file_max_fn

    if violations:
        for v in violations:
            print(v, file=sys.stderr)
        print(
            f"FAIL: {len(violations)} violation(s) across {len(files)} file(s) "
            f"(max file: {max_file[0]}L {max_file[1]}, max fn: {max_fn[0]}L {max_fn[1]} {max_fn[2]})",
            file=sys.stderr,
        )
        return 1

    print(
        f"PASS: {len(files)} file(s) checked, 0 violations "
        f"(max file: {max_file[0]}L {max_file[1]}, max fn: {max_fn[0]}L {max_fn[1]} {max_fn[2]})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
