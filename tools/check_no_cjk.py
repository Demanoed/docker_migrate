#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Fail if any Chinese/CJK characters remain in project text files."""
from __future__ import annotations

import pathlib
import re
import sys

CJK = re.compile(r"[\u4e00-\u9fff]")
SKIP_PARTS = {".git", "node_modules", "bundle", "__pycache__"}
SKIP_NAMES = {
    # tooling that intentionally stores ZH source phrases
    "apply_static_ru_dict.py",
    "auto_ru_cjk.py",
    "build_cjk_map.py",
    "cjk_phrases.txt",
    "cjk_to_ru_pass1.py",
    "cjk_to_ru_allowed.py",
}
SUFFIXES = {".sh", ".md", ".html", ".yml", ".yaml", ".py", ".txt", ".json", ".css", ".js"}
NAMES = {"Dockerfile", "host.Dockerfile", ".gitattributes", ".gitignore"}


def iter_files(root: pathlib.Path):
    for path in root.rglob("*"):
        if not path.is_file():
            continue
        if any(part in SKIP_PARTS for part in path.parts):
            continue
        if path.name in SKIP_NAMES:
            continue
        if path.suffix.lower() in SUFFIXES or path.name in NAMES:
            yield path


def main() -> int:
    root = pathlib.Path(__file__).resolve().parents[1]
    total = 0
    rows: list[tuple[int, str]] = []
    for path in iter_files(root):
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            text = path.read_text(encoding="utf-8", errors="ignore")
        count = len(CJK.findall(text))
        if count:
            total += count
            rows.append((count, str(path.relative_to(root)).replace("\\", "/")))
    rows.sort(reverse=True)
    for count, rel in rows:
        print(f"{count:5d}  {rel}")
    print(f"TOTAL_CJK {total} FILES {len(rows)}")
    return 1 if total else 0


if __name__ == "__main__":
    sys.exit(main())
