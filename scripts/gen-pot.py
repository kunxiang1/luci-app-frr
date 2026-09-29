#!/usr/bin/env python3
"""gen-pot.py — 从源码重扫 luci-app-frr 的 gettext 目录。

官方做法是用 LuCI 树里的 `feeds/luci/build/i18n-scan.pl htdocs root`，但本仓库只有
应用本体、没有 LuCI 源码树，所以这里做一个等价的轻量扫描器，保证 .pot/.po 不会
和界面文案漂移（曾出现过 .pot 里留着源码中已删除的 msgid 的情况）。

扫描来源：
  htdocs/**/*.js         -> _('...') / _("...")
  root/usr/share/luci/menu.d/*.json   -> title
  root/usr/share/rpcd/acl.d/*.json    -> description

用法：
  python3 scripts/gen-pot.py          # 写 po/templates/*.pot 与 po/zh_Hans/*.po
  python3 scripts/gen-pot.py --check   # 只比对，不一致退出 1（可进 CI）
"""
import argparse
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DOMAIN = "luci-app-frr"
JS_DIR = os.path.join(ROOT, "htdocs")
MENU_DIR = os.path.join(ROOT, "root", "usr", "share", "luci", "menu.d")
ACL_DIR = os.path.join(ROOT, "root", "usr", "share", "rpcd", "acl.d")

# _('...') / _("...")，允许里面出现转义字符
CALL_RE = re.compile(r"""_\(\s*(['"])((?:[^\\]|\\.)*?)\1""", re.S)


def unescape(s):
    out, i = [], 0
    while i < len(s):
        c = s[i]
        if c == "\\" and i + 1 < len(s):
            n = s[i + 1]
            out.append({"n": "\n", "t": "\t", "r": "\r", "\\": "\\", "'": "'", '"': '"'}.get(n, n))
            i += 2
        else:
            out.append(c)
            i += 1
    return "".join(out)


def norm(s):
    """gettext 约定：源码里的换行 + 缩进折成单个空格。"""
    return re.sub(r"\s*\n\s*", " ", s).strip()


def scan_js():
    found = {}
    for base, _dirs, files in os.walk(JS_DIR):
        for fn in files:
            if not fn.endswith(".js"):
                continue
            path = os.path.join(base, fn)
            rel = os.path.relpath(path, ROOT).replace(os.sep, "/")
            lines = open(path, encoding="utf-8").read().split("\n")
            text = "\n".join(lines)
            for m in CALL_RE.finditer(text):
                msg = norm(unescape(m.group(2)))
                if not msg:
                    continue
                lineno = text.count("\n", 0, m.start()) + 1
                found.setdefault(msg, []).append(f"{rel}:{lineno}")
    return found


def scan_json(path, rel):
    found = {}
    if not os.path.exists(path):
        return found
    data = open(path, encoding="utf-8").read()
    # 按行定位，方便给出来源行号
    for key in ("title", "description"):
        for m in re.finditer(r'"%s"\s*:\s*"((?:[^"\\]|\\.)*)"' % key, data):
            msg = norm(unescape(m.group(1)))
            if not msg:
                continue
            lineno = data.count("\n", 0, m.start()) + 1
            found.setdefault(msg, []).append(f"{rel}:{lineno}")
    return found


def collect():
    found = scan_js()
    for base, dirs, files in ((MENU_DIR, None, None), (ACL_DIR, None, None)):
        for fn in sorted(os.listdir(base)) if os.path.isdir(base) else []:
            if not fn.endswith(".json"):
                continue
            rel = os.path.relpath(os.path.join(base, fn), ROOT).replace(os.sep, "/")
            for msg, refs in scan_json(os.path.join(base, fn), rel).items():
                found.setdefault(msg, []).extend(refs)
    return found


def q(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


ENTRY_RE = re.compile(r'msgid\s+((?:"(?:[^"\\]|\\.)*"\s*)+)msgstr\s+((?:"(?:[^"\\]|\\.)*"\s*)+)')


def _literal(raw):
    return unescape("".join(x[1:-1] for x in re.findall(r'"(?:[^"\\]|\\.)*"', raw)))


def parse_existing_po(path):
    """读回已有 .po 的 msgid -> msgstr，用来保住别人已经改过的翻译。"""
    keep = {}
    if not os.path.exists(path):
        return keep
    text = open(path, encoding="utf-8").read()
    for m in ENTRY_RE.finditer(text):
        mid = _literal(m.group(1))
        val = _literal(m.group(2))
        if mid and val and val != mid:
            keep[mid] = val
    return keep


HEADER = """msgid ""
msgstr ""
"Project-Id-Version: {domain} 1.0.0\\n"
"Report-Msgid-Bugs-To: \\n"
"POT-Creation-Date: {date}\\n"
"PO-Revision-Date: {date}\\n"
"Last-Translator: \\n"
"Language-Team: \\n"
"Language: {lang}\\n"
"MIME-Version: 1.0\\n"
"Content-Type: text/plain; charset=UTF-8\\n"
"Content-Transfer-Encoding: 8bit\\n"
"Plural-Forms: nplurals=1; plural=0;\\n"
"""


def render(found, lang, keep=None):
    """lang='' -> .pot 模板（msgstr 空）；否则生成 .po（中文即源语言，恒等映射；
    keep 里已有的真实翻译优先保留，避免重新生成时把人家改过的译文刷掉）。"""
    import datetime
    keep = keep or {}
    body = [HEADER.format(domain=DOMAIN, lang=lang,
                          date=datetime.datetime.now().strftime("%Y-%m-%d %H:%M+0800"))]
    for msg in sorted(found):
        body.append("")
        for r in sorted(set(found[msg])):
            body.append("#: " + r)
        body.append("msgid " + q(msg))
        if not lang:
            body.append('msgstr ""')
        else:
            body.append("msgstr " + q(keep.get(msg, msg)))
    return "\n".join(body) + "\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true", help="只检查是否已同步")
    args = ap.parse_args()

    found = collect()
    po_path = os.path.join(ROOT, "po", "zh_Hans", DOMAIN + ".po")
    pot = render(found, "")
    po = render(found, "zh_Hans", parse_existing_po(po_path))

    pot_path = os.path.join(ROOT, "po", "templates", DOMAIN + ".pot")
    po_path = os.path.join(ROOT, "po", "zh_Hans", DOMAIN + ".po")

    if args.check:
        bad = 0
        for path, want in ((pot_path, pot), (po_path, po)):
            have = open(path, encoding="utf-8").read() if os.path.exists(path) else ""
            # 时间戳行不算差异
            strip = lambda t: re.sub(r'^"(POT-Creation-Date|PO-Revision-Date).*$', "", t, flags=re.M)
            if strip(have) != strip(want):
                print(f"不同步: {os.path.relpath(path, ROOT)}")
                bad += 1
        print(f"共 {len(found)} 条 msgid；{'需要重新生成' if bad else '已同步'}")
        return 1 if bad else 0

    for path, text in ((pot_path, pot), (po_path, po)):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        open(path, "w", encoding="utf-8", newline="\n").write(text)
        print(f"写入 {os.path.relpath(path, ROOT)}（{len(found)} 条 msgid）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
