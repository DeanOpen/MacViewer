#!/usr/bin/env python3
"""Verify core byte parity and keep the upstream integration surface explicit."""
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
CONFIG = json.loads((ROOT / "personal/upstream.json").read_text())


def git(*args):
    return subprocess.check_output(["git", "-C", str(ROOT), *args], text=True).strip()


base = CONFIG["commit"]
git("cat-file", "-e", base + "^{commit}")
changed = git("diff", "--name-only", base, "--", *CONFIG["protected_paths"])
# Include untracked source files in protected directories as well.
untracked = git("ls-files", "--others", "--exclude-standard", "--", *CONFIG["protected_paths"])
if changed or untracked:
    sys.exit("Lõi khác upstream:\n" + changed + "\n" + untracked)

upstream_files = set(git("ls-tree", "-r", "--name-only", base).splitlines())
modified = set(git("diff", "--name-only", base).splitlines()) & upstream_files
unexpected = modified - set(CONFIG["hook_files"])
if unexpected:
    sys.exit("Thay đổi chưa đăng ký ngoài lớp cá nhân:\n" + "\n".join(sorted(unexpected)))
for name in modified:
    if "PERSONAL-HOOK:" not in (ROOT / name).read_text():
        sys.exit("Thiếu đánh dấu PERSONAL-HOOK: " + name)
print("OK: lõi giữ nguyên tại " + base[:12] + "; " + str(len(modified)) + " tệp gắn lớp cá nhân.")
print("Kiểm tra phiên bản mới: git fetch origin main; git log --oneline " + base + "..origin/main")
