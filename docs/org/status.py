#!/usr/bin/env python3
"""FreeCapture組織ステータス収集（読み取り専用、Claudeを起動しない）。

組織図（roster.md）・未対応一覧（backlog.md）・直近コミット・
稼働中バイナリ・Claudeプロセス・産業医診断を集めてJSONを標準出力へ書く。
状態表示のためにLLMは一切呼ばない。

使い方: python3 docs/org/status.py > /tmp/freecapture-org-status.json
"""
import json
import os
import re
import subprocess
import time

ORG = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(ORG))


def run(cmd, cwd=None):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=20, cwd=cwd).stdout.strip()
    except Exception:
        return ""


def parse_table(path):
    rows = []
    try:
        lines = open(path, encoding="utf-8").read().splitlines()
    except Exception:
        return rows
    for line in lines:
        if not line.startswith("|") or "---" in line:
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if cells and cells[0] not in ("名前", "ID", "内容"):
            rows.append(cells)
    return rows


def parse_backlog(path):
    items, section = [], ""
    try:
        lines = open(path, encoding="utf-8").read().splitlines()
    except Exception:
        return items
    for line in lines:
        if line.startswith("## "):
            section = line[3:].strip()
        elif line.startswith("| B"):
            cells = [c.strip() for c in line.strip().strip("|").split("|")]
            items.append({
                "section": section,
                "id": cells[0] if len(cells) > 0 else "",
                "title": cells[1] if len(cells) > 1 else "",
                "state": cells[2] if len(cells) > 2 else "",
                "owner": cells[3] if len(cells) > 3 else "",
                "criterion": cells[4] if len(cells) > 4 else "",
            })
    return items


def main():
    now = time.time()
    roster = [
        {"name": r[0], "role": r[1] if len(r) > 1 else "",
         "assignee": r[2] if len(r) > 2 else "",
         "model": r[3] if len(r) > 3 else "",
         "state": r[4] if len(r) > 4 else ""}
        for r in parse_table(os.path.join(ORG, "roster.md"))
    ]
    commits = []
    for line in run(["git", "log", "--format=%h|%ad|%s", "--date=format:%Y-%m-%d %H:%M", "-8"], cwd=REPO).splitlines():
        parts = line.split("|", 2)
        if len(parts) == 3:
            commits.append({"hash": parts[0], "date": parts[1], "subject": parts[2]})
    ahead = run(["git", "rev-list", "--count", "origin/main..HEAD"], cwd=REPO)
    dirty = run(["git", "status", "--porcelain"], cwd=REPO)
    app = os.path.expanduser("~/Applications/FreeCapture.app/Contents/MacOS/GTAOverlay")
    binary = {"path": app, "running": bool(run(["pgrep", "-fl", "Applications/FreeCapture"])),
              "mtime": ""}
    if os.path.exists(app):
        binary["mtime"] = time.strftime("%Y-%m-%d %H:%M JST", time.localtime(os.path.getmtime(app)))
    claude_procs = [l[:140] for l in run(["pgrep", "-fl", "claude -p"]).splitlines() if l.strip()]
    doctor = run(["python3", os.path.join(ORG, "industrial-doctor.py")])
    reports = []
    rep_dir = os.path.join(ORG, "reports")
    if os.path.isdir(rep_dir):
        for name in sorted(os.listdir(rep_dir), reverse=True)[:6]:
            reports.append(name)
    health = run(["curl", "-s", "-m", "3", "http://127.0.0.1:18082/health"])
    print(json.dumps({
        "generated_at": time.strftime("%Y-%m-%d %H:%M JST", time.localtime(now)),
        "roster": roster,
        "backlog": parse_backlog(os.path.join(ORG, "backlog.md")),
        "commits": commits,
        "ahead_of_origin": int(ahead) if ahead.isdigit() else None,
        "working_tree_dirty": bool(dirty),
        "binary": binary,
        "plamo_health": health,
        "claude_processes": claude_procs,
        "doctor": doctor,
        "reports": reports,
        "note": "このJSONはスクリプト実行のみで生成され、Claudeは起動していない。",
    }, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
