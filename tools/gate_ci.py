#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""推前闸门判据（多个仓库共用这一份，真源只放在 ms-wallpaper-assistant 的 main 上）。

用法：
    python gate_ci.py <仓库根目录>

GitHub Actions 里的 gate.yml 只做薄壳：先把这个文件从受保护的 main 拉下来，
再拿它扫本次推送的仓库。这样提 PR 的人改不动判据本身。

判据只看「仓库里公开能看到的、可客观核对的事实」，不管程序跑得对不对
（程序体检是本机发版闸门 tool 的事）：

  1 README     仓库必须有 README，且不是空壳（正文 ≥ 600 字符）
  2 本机路径   不许出现只在本机成立的路由（本地盘符工作区、用户目录名）
  3 明文凭据   令牌 / 私钥 / .env 一律判红
  4 冲突标记   不许留 <<<<<<< ======= >>>>>>> 的合并残留
  5 体积       单文件 ≤ 50 MiB、整树 ≤ 1 GiB（GitHub 会拒超大文件，clone 也会变慢）

退出码：全绿 0；任何一项红 1。判红时只把红项原样打出来，不做「要不要放行」的判断。
"""
import os
import re
import sys

SKIP_DIRS = {".git", "target", "node_modules", "__pycache__", ".venv", "venv", "tmp",
             ".cargo", ".idea", ".vscode", "build", "dist", "backups"}
MAX_FILE = 50 * 1024 * 1024
MAX_TREE = 1024 * 1024 * 1024
TEXT_SNIFF = 8192
TEXT_LIMIT = 1024 * 1024

# 只在本机成立的路由：已废弃的旧工作区盘符、本机用户名目录。
# 现役工作区目录名（AgentWorkspace）在公开说明里是会用的，不判红。
LOCAL_PATH = re.compile(r"(?i)(?<![A-Za-z0-9])[A-Za-z]:[\\/]+Harness(?![A-Za-z0-9])"
                        r"|(?<![A-Za-z0-9])[A-Za-z]:[\\/]+Users[\\/]+(?:kele551|\u6d77\u98ce)(?![A-Za-z0-9])")
SECRETS = [
    ("GitHub 令牌", re.compile(r"(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{50,})")),
    ("AWS Access Key", re.compile(r"AKIA[0-9A-Z]{16}")),
    ("私钥块", re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----")),
    ("OpenAI 风格密钥", re.compile(r"(?<![A-Za-z0-9])sk-[A-Za-z0-9]{32,}")),
]
CONFLICT = re.compile(r"(?m)^(<{7}|={7}|>{7})(?: .*)?$")


def is_text(path):
    try:
        with open(path, "rb") as f:
            head = f.read(TEXT_SNIFF)
    except OSError:
        return False
    return b"\x00" not in head


def walk(root):
    for dirpath, dirs, names in os.walk(root):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
        for fn in sorted(names):
            yield os.path.join(dirpath, fn)


def check_readme(root):
    for name in ("README.md", "readme.md", "README.MD", "README.markdown"):
        p = os.path.join(root, name)
        if os.path.isfile(p):
            with open(p, "r", encoding="utf-8", errors="replace") as f:
                body = f.read()
            n = len(body.strip())
            if n < 600:
                return False, "%s 正文只有 %d 字符，像空壳（≥ 600 才算有交代）" % (name, n)
            return True, "%s 正文 %s 字符" % (name, format(n, ","))
    return False, "仓库根没有 README（README.md）"


def scan_tree(root):
    paths, secrets, conflicts, files = [], {}, [], 0
    total = 0
    for p in walk(root):
        files += 1
        try:
            size = os.path.getsize(p)
        except OSError:
            continue
        total += size
        rel = os.path.relpath(p, root).replace(os.sep, "/")
        base = os.path.basename(p).lower()
        if base == ".env" or (base.endswith(".env") and base != ".env.example"):
            secrets.setdefault(".env 文件入库", []).append(rel)
        if size > MAX_FILE:
            return paths, secrets, conflicts, files, total, "%s 有 %.1f MiB，超过单文件 50 MiB" % (
                rel, size / 1048576.0)
        if size > TEXT_LIMIT or not is_text(p):
            continue
        try:
            with open(p, "r", encoding="utf-8", errors="replace") as f:
                text = f.read(TEXT_LIMIT)
        except OSError:
            continue
        for m in LOCAL_PATH.finditer(text):
            paths.append((rel, m.group(0)))
        for label, rx in SECRETS:
            if rx.search(text):
                secrets.setdefault(label, []).append(rel)
        for m in CONFLICT.finditer(text):
            conflicts.append((rel, m.group(1)))
    if total > MAX_TREE:
        return paths, secrets, conflicts, files, total, "整树 %.0f MiB，超过 1 GiB" % (total / 1048576.0)
    return paths, secrets, conflicts, files, total, None


def main(argv):
    root = argv[1] if len(argv) > 1 else "."
    root = os.path.abspath(root)
    if not os.path.isdir(root):
        print("给的路径不是目录：%s" % root)
        return 1
    name = os.path.basename(root.rstrip("\\/")) or root
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    print("推前闸门 · %s" % name)

    rows = []
    ok, detail = check_readme(root)
    rows.append(("README", ok, detail))

    paths, secrets, conflicts, files, total, too_big = scan_tree(root)
    if paths:
        uniq = sorted({"{p} → {v}".format(p=p, v=v) for p, v in paths})
        rows.append(("本机路径", False, "%d 处：%s" % (len(uniq), "; ".join(uniq[:5]))))
    else:
        rows.append(("本机路径", True, "没有只在本机成立的路由"))

    if secrets:
        items = []
        for label, where in secrets.items():
            items.append("%s（%s）" % (label, ", ".join(sorted(set(where))[:4])))
        rows.append(("明文凭据", False, "; ".join(items)))
    else:
        rows.append(("明文凭据", True, "令牌 / 私钥 / .env 都没有"))

    if conflicts:
        uniq = sorted({"%s 出现 %s" % (p, m) for p, m in conflicts})
        rows.append(("冲突标记", False, "; ".join(uniq[:5])))
    else:
        rows.append(("冲突标记", True, "没有合并残留"))

    bound = "单文件 ≤ 50 MiB、整树 ≤ 1 GiB"
    if too_big:
        rows.append(("体积", False, too_big))
    else:
        rows.append(("体积", True, "%s（%s 个文件，%.1f MiB）" % (
            bound, format(files, ","), total / 1048576.0)))

    fails = 0
    for i, (label, ok_, detail_) in enumerate(rows, 1):
        print("  %d %-8s %s  %s" % (i, label, "PASS" if ok_ else "FAIL", detail_))
        if not ok_:
            fails += 1
    if fails:
        print("结论：%d 项红，不许推。红项见上，放不放行由人定。" % fails)
        return 1
    print("结论：%d 项全绿，可以推。" % len(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
