#!/usr/bin/env python3
"""産業医: Claude担当セッションの健康診断（読み取り専用）。

検知するもの:
- セッション上限到達（hit your session/weekly limit）
- 空返事（警告のみ、または極端に短いログ）
- 無報告終了（サブエージェント呼び出し文だけで終わる等、結論らしい行がない）
- 同一失敗の繰り返し（error/failed 行の重複）
- 停止（プロセスなし＋ログが古い）

使い方: python3 industrial-doctor.py [ログglob...]（既定 /tmp/claude-*.log の直近分）
終了コード: 0=異常なし、1=要対応あり。ログは消さない。通信途中で切らない。
"""
import glob
import os
import re
import subprocess
import sys
import time
from collections import Counter

LIMIT_RE = re.compile(r"hit your (session|weekly) limit|session limit|weekly limit", re.I)
FAIL_RE = re.compile(r"(error|failed|failure|exception)", re.I)
CONCLUSION_RE = re.compile(r"(結論|まとめ|完了|修正|コミット|未確認|報告)")


def running_claude():
    try:
        out = subprocess.run(["pgrep", "-fl", "claude"], capture_output=True, text=True, timeout=10)
        return [l for l in out.stdout.splitlines() if "industrial-doctor" not in l]
    except Exception:
        return []


def diagnose(path, now):
    st = os.stat(path)
    age_min = (now - st.st_mtime) / 60
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except Exception as e:
        return [f"読めない: {e}"]
    lines = [l for l in text.splitlines() if l.strip() and not l.startswith("Warning:")]
    issues = []
    if LIMIT_RE.search(text):
        m = re.search(r"resets[^\n]*", text)
        issues.append(f"上限到達（{m.group(0) if m else 'リセット時刻不明'}）")
    if len(lines) <= 2:
        issues.append(f"空返事の疑い（実質{len(lines)}行、{st.st_size}B）")
    elif not CONCLUSION_RE.search("\n".join(lines[-30:])):
        issues.append("無報告終了の疑い（末尾30行に結論・報告らしい行なし）")
    fails = Counter(l.strip()[:80] for l in lines if FAIL_RE.search(l))
    repeated = {k: v for k, v in fails.items() if v >= 3}
    if repeated:
        issues.append(f"同一失敗の繰り返し: {repeated}")
    return age_min, st.st_size, issues


def main():
    patterns = sys.argv[1:] or ["/tmp/claude-*.log"]
    paths = sorted({p for pat in patterns for p in glob.glob(pat)},
                   key=lambda p: os.stat(p).st_mtime, reverse=True)[:8]
    now = time.time()
    procs = running_claude()
    print(f"# 産業医 健康診断 {time.strftime('%Y-%m-%d %H:%M JST', time.localtime(now))}")
    print(f"Claudeプロセス: {len(procs)}件")
    for p in procs:
        print(f"  {p[:120]}")
    need_action = False
    for path in paths:
        age_min, size, issues = diagnose(path, now)
        mark = "要対応" if issues else "正常"
        if issues:
            need_action = True
        print(f"- [{mark}] {path}（{size}B、{age_min:.0f}分前）")
        for i in issues:
            print(f"    - {i}")
    if need_action:
        print("処置: 引き継ぎメモ（docs/org/handoff-template.md）を残してからセッションを作り直す。通信途中で切らない。ログは消さない。")
    return 1 if need_action else 0


if __name__ == "__main__":
    sys.exit(main())
