#!/usr/bin/env python3
"""rexec.py - 轻量 SSH 执行 / 传文件辅助（paramiko）。

用于编译机、路由器联调：不写死任何主机或口令，全部由参数或环境变量提供，
方便脚本化（本项目联调时用 `--puttree` 推送 htdocs/root，用 `--shell` 跑自检）。

    REXEC_HOST / REXEC_USER / REXEC_PASSWORD / REXEC_PORT

用法：
    rexec.py --host 192.168.1.1 --user root -- /usr/sbin/frr-uci-export --stdout
    printf 'echo hi\\n' | rexec.py --host H --user root --shell /bin/sh
    rexec.py --host H --user root --put ./main.js:/www/luci-static/resources/view/frr/main.js
    rexec.py --host H --user root --puttree ./htdocs:/www

退出码 = 远端命令的退出码；连接/认证失败退出 255。
密码为空时传 `--password ''`（OpenWrt/dropbear 的典型情形）。
"""
import argparse
import os
import posixpath
import stat
import sys

try:
    import paramiko
except ImportError:  # pragma: no cover
    sys.exit("rexec: paramiko 未安装（pip install paramiko）")


def parse_map(spec):
    if ":" not in spec:
        raise argparse.ArgumentTypeError("需要 SRC:DST 形式，得到 %r" % spec)
    src, dst = spec.split(":", 1)
    return src, dst


def sftp_makedirs(sftp, path):
    if not path or path == "/":
        return
    parts = path.strip("/").split("/")
    cur = "/"
    for p in parts:
        cur = posixpath.join(cur, p)
        try:
            sftp.stat(cur)
        except IOError:
            sftp.mkdir(cur)


def put_file(sftp, local, remote, mode=None):
    sftp_makedirs(sftp, posixpath.dirname(remote))
    sftp.put(local, remote)
    if mode is None:
        mode = stat.S_IMODE(os.stat(local).st_mode)
    sftp.chmod(remote, mode)


def put_tree(sftp, local, remote):
    n = 0
    for root, dirs, files in os.walk(local):
        rel = os.path.relpath(root, local)
        rdir = remote if rel == "." else posixpath.join(remote, rel.replace(os.sep, "/"))
        sftp_makedirs(sftp, rdir)
        for f in files:
            lp = os.path.join(root, f)
            rp = posixpath.join(rdir, f)
            put_file(sftp, lp, rp)
            n += 1
    return n


def main():
    ap = argparse.ArgumentParser(add_help=True, description="paramiko 远程执行/传文件")
    ap.add_argument("--host", default=os.environ.get("REXEC_HOST"))
    ap.add_argument("--user", default=os.environ.get("REXEC_USER"))
    ap.add_argument("--password", default=os.environ.get("REXEC_PASSWORD", ""))
    ap.add_argument("--port", type=int, default=int(os.environ.get("REXEC_PORT", 22)))
    ap.add_argument("--timeout", type=float, default=30.0, help="连接与命令超时（秒）")
    ap.add_argument("--put", action="append", type=parse_map, default=[],
                    metavar="SRC:DST", help="上传单个文件（可重复）")
    ap.add_argument("--puttree", action="append", type=parse_map, default=[],
                    metavar="DIR:DIR", help="递归上传目录（可重复）")
    ap.add_argument("--shell", metavar="SHELL", help="把 stdin 当作脚本执行（如 /bin/sh）")
    ap.add_argument("cmd", nargs=argparse.REMAINDER, help="-- 之后的远端命令")
    args = ap.parse_args()

    if not args.host or not args.user:
        ap.error("必须提供 --host/--user（或 REXEC_HOST/REXEC_USER）")
    cmd = args.cmd[1:] if args.cmd[:1] == ["--"] else args.cmd

    cli = paramiko.SSHClient()
    cli.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    try:
        cli.connect(hostname=args.host, port=args.port, username=args.user,
                    password=args.password, look_for_keys=False, allow_agent=False,
                    timeout=args.timeout, banner_timeout=args.timeout,
                    auth_timeout=args.timeout)
    except Exception as e:  # noqa: BLE001
        sys.stderr.write("rexec: 连接失败 %s@%s:%d -> %s\n" % (args.user, args.host, args.port, e))
        return 255

    try:
        if args.put or args.puttree:
            sftp = cli.open_sftp()
            for src, dst in args.put:
                put_file(sftp, src, dst)
                sys.stderr.write("rexec: put %s -> %s\n" % (src, dst))
            for src, dst in args.puttree:
                n = put_tree(sftp, src, dst)
                sys.stderr.write("rexec: puttree %s -> %s (%d files)\n" % (src, dst, n))
            sftp.close()

        if args.shell:
            script = sys.stdin.read() if not sys.stdin.isatty() else ""
            cmd = [args.shell]

        if not cmd:
            return 0

        stdin, stdout, stderr = cli.exec_command(" ".join(_q(c) for c in cmd),
                                                 timeout=args.timeout, get_pty=False)
        if args.shell:
            stdin.write(script)
            stdin.channel.shutdown_write()
        out = stdout.read().decode("utf-8", "replace")
        err = stderr.read().decode("utf-8", "replace")
        rc = stdout.channel.recv_exit_status()
        sys.stdout.write(out)
        sys.stderr.write(err)
        return rc
    finally:
        cli.close()


def _q(s):
    """最小化引用：只给包含 shell 特殊字符的参数加单引号。"""
    if s == "" or any(c in s for c in " \t\"'$`\\|&;<>()*?[]#~"):
        return "'" + s.replace("'", "'\\''") + "'"
    return s


if __name__ == "__main__":
    sys.exit(main())
