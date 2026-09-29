#!/bin/sh
# test-export.sh — frr-uci-export 回归自检
#
# 用 stub 的 `uci` / `service` 和一堆空的"守护进程二进制"，在临时目录里跑真正的
# 生成器并断言输出。不碰 /etc/frr，可以在路由器上直接跑，也可以在开发机上跑。
#
#   sh scripts/test-export.sh        # 全通过时打印 "== ALL PASSED ==" 并 exit 0
#
# 覆盖的回归点：
#   * 空标识符绝不输出关键字（否则整份 frr.conf 被 FRR 拒绝）
#   * RIP MD5 生成 key chain + key-chain 引用
#   * BGP 邻居"激活"未勾选时输出 no bgp default ipv4-unicast
#   * 全局的 nhrpd/pbrd/fabricd 开关真正让守护进程起来
#   * vrrp/bfd 只填了半个实例时不拉起守护进程
#   * 手工写的带点 section 名仍能被 secids 找到
#   * --check 与写盘结果一致
set -u

SRC=$(cd "$(dirname "$0")/.." && pwd)
GEN=${GEN:-$SRC/root/usr/sbin/frr-uci-export}
# 脚本被单独拷走（比如 scp 到 /tmp）时 $0 推导不出仓库，退回当前目录
if [ ! -x "$GEN" ] && [ -x "./root/usr/sbin/frr-uci-export" ]; then
	GEN=$(pwd)/root/usr/sbin/frr-uci-export
fi
[ -x "$GEN" ] || { echo "找不到生成器: $GEN" >&2; exit 2; }

# Windows 上的 Git Bash 会把 TMPDIR/TMP 设成 "C:\Users\...\Temp"：这种带盘符的
# 路径一旦拼进 PATH，冒号会被当成 PATH 分隔符，stub 就再也找不到；`rm -rf` 也会
# 被安全守卫拒绝。统一退回 POSIX 的 /tmp。
case "$(printf '%s' "${TMPDIR:-/tmp}")" in *:*|*\\*) TMPDIR=/tmp ;; esac

BASE=$(mktemp -d "${TMPDIR:-/tmp}/frr-export-test.XXXXXX") || exit 2
BIN=$BASE/bin
mkdir -p "$BIN" "$BASE/conf"
trap '[ -n "${KEEP:-}" ] || rm -rf "$BASE"' EXIT INT TERM

# ---- 假守护进程二进制：hasbin 会按 -x 判定"包是否安装" ----
for d in zebra mgmtd staticd bgpd ospfd ospf6d ripd ripngd isisd eigrpd babeld \
         pimd pim6d ldpd nhrpd pathd pbrd fabricd vrrpd bfdd; do
	: > "$BIN/$d"
	chmod 0755 "$BIN/$d"
done

# ---- stub: uci（读一份 `uci show` 形状的 db） ----
cat > "$BIN/uci" <<'UCIEOF'
#!/bin/sh
db=${FRR_TEST_DB:?FRR_TEST_DB 未设置}
[ "$1" = "-q" ] && shift
case "$1" in
get)
	# 注意：生成器传的是完整键名（uci -q get frr.bgp.as），别再加 frr. 前缀。
	# 只匹配行首的 "<key>="，所以 frr.peer.1 不会误命中 frr.peer.1.address
	awk -v k="$2=" 'index($0,k)==1 { sub(/^[^=]*=/,""); print; exit }' "$db" \
		| sed "s/'//g; s/[[:space:]]*$//"
	;;
show)
	# `uci show frr` 传的是配置名（整体 dump），`uci show frr.x.y` 传的是完整键名
	case "${2:-}" in
	''|frr) cat "$db" ;;
	*)      awk -v k="$2=" 'index($0,k)==1' "$db" ;;
	esac
	;;
esac
UCIEOF
chmod 0755 "$BIN/uci"

# ---- stub: python3（让增量下发路径可断言，不需要真 python） ----
cat > "$BIN/python3" <<'PYEOF'
#!/bin/sh
echo "python3 $*" >> "$FRR_TEST_SVCLOG"
exit 0
PYEOF
chmod 0755 "$BIN/python3"
: > "$BIN/frr-reload.py"; chmod 0755 "$BIN/frr-reload.py"

# ---- stub: pidof（让 frr_running 判定为"在跑"，用于测下发前校验闸） ----
cat > "$BIN/pidof" <<'PIDEOF'
#!/bin/sh
exit 0
PIDEOF
chmod 0755 "$BIN/pidof"

# ---- stub: vtysh（模拟 `vtysh -C` 试解析：默认没有输出；FRR_TEST_BADCONF=1 时报错） ----
cat > "$BIN/vtysh" <<'VTYEOF'
#!/bin/sh
if [ "${FRR_TEST_BADCONF:-0}" = 1 ]; then
	echo "line 3: % Unknown command[25]:  distance 120"
	echo "Configuration file[/etc/frr/frr.conf] processing failure: 2"
	exit 2
fi
exit 0
VTYEOF
chmod 0755 "$BIN/vtysh"

# ---- stub: service（绝不能真的重启 frr） ----
cat > "$BIN/service" <<'SVCEOF'
#!/bin/sh
echo "service $*" >> "$FRR_TEST_SVCLOG"
exit 0
SVCEOF
chmod 0755 "$BIN/service"

export PATH="$BIN:$PATH"
export FRR_TEST_SVCLOG=$BASE/service.log

# stub 自检：它一旦不工作，下面所有正向断言都会变成"假性失败"，很难查
mkdir -p "$BASE/selfcheck"
printf "frr.probe='ok'\n" > "$BASE/selfcheck/uci.db"
if [ "$(FRR_TEST_DB=$BASE/selfcheck/uci.db uci -q get frr.probe)" != "ok" ]; then
	echo "stub uci 不可用（PATH 首项应为 $BIN）" >&2
	exit 2
fi
if [ "$(FRR_TEST_DB=$BASE/selfcheck/uci.db uci -q show frr)" != "frr.probe='ok'" ]; then
	echo "stub uci show frr 不可用" >&2
	exit 2
fi
if [ "$(FRR_TEST_DB=$BASE/selfcheck/uci.db uci -q show frr.probe)" != "frr.probe='ok'" ]; then
	echo "stub uci show frr.<key> 不可用" >&2
	exit 2
fi
if [ "$(FRR_TEST_DB=$BASE/selfcheck/uci.db uci -q show frr.nope)" != "" ]; then
	echo "stub uci show 不该命中不存在的键" >&2
	exit 2
fi

# ---- 断言工具 ----
pass=0; fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; }
want()    { grep -qF -- "$2" "$3" && ok "$1" || bad "$1 -- 期望包含 [$2]"; }
wantnot() { grep -qF -- "$2" "$3" && bad "$1 -- 不该出现 [$2]" || ok "$1"; }
wantre()  { grep -qE -- "$2" "$3" && ok "$1" || bad "$1 -- 期望匹配 /$2/"; }
wantnore(){ grep -qE -- "$2" "$3" && bad "$1 -- 不该匹配 /$2/" || ok "$1"; }

# gen <fixture> [--stdout]  ->  $BASE/conf/frr.conf / daemons
gen() {
	FRR_TEST_DB=$1 FRR_TEST_SVCLOG=$FRR_TEST_SVCLOG RELOAD_PY=$BIN/frr-reload.py VTYSH=$BIN/vtysh \
	CONFDIR=$BASE/conf DAEMONS=$BASE/conf/daemons FFCONF=$BASE/conf/frr.conf \
	UCICONF=$BASE/conf/uci LOG=$BASE/export.log BINDIR=$BIN \
	"$GEN" > "$BASE/stdout.txt" 2> "$BASE/stderr.txt"
	return $?
}
conf=$BASE/conf/frr.conf
daemons=$BASE/conf/daemons

echo "== A. 空标识符不输出关键字（否则整份配置非法） =="
cat > "$BASE/a.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.bgp=bgp
frr.bgp.enabled='1'
frr.bgp.as='65001'
frr.ospf=ospf
frr.ospf.enabled='1'
frr.ospf6=ospf6
frr.ospf6.enabled='1'
frr.isis=isis
frr.isis.enabled='1'
frr.eigrp=eigrp
frr.eigrp.enabled='1'
frr.ldp=ldp
frr.ldp.enabled='1'
frr.cfgv1=vrrp
frr.cfgv1.ifname='br-lan'
frr.cfgv1.vrid='5'
EOF
gen "$BASE/a.db" && ok "生成器退出码 0" || bad "生成器退出码非 0：$(cat "$BASE/stderr.txt")"
want    "BGP 有 AS 时生成 router bgp"            "router bgp 65001" "$conf"
wantnot "router_id 为空时不生成 bgp router-id"    "bgp router-id"    "$conf"
wantnot "ospf6.router_id 为空时整块跳过"          "router ospf6"     "$conf"
wantnot "isis.name 为空时整块跳过"                "router isis"      "$conf"
wantnot "eigrp.name 为空时整块跳过"               "router eigrp"     "$conf"
want    "LDP 不受空 router-id 影响"               "mpls ldp"         "$conf"
want    "vrrp 无优先级时输出裸 vrrp"              " vrrp 5"          "$conf"
wantnot "vrrp 空优先级不输出 priority 关键字"      "vrrp 5 priority"  "$conf"
wantre  "hostname 回退到默认值"                   "^hostname "       "$conf"
wantnore "没有任何"关键字+空值"的孤行"             "^[[:space:]]+(router-id|priority|timers|hostname|log syslog|maximum-paths|distance|router|network)[[:space:]]*$" "$conf"
wantre  "配置以 line vty 收尾"                    "^line vty$"       "$conf"

echo "== B. RIP MD5 认证要生成 key chain =="
cat > "$BASE/b.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.rip=rip
frr.rip.enabled='1'
frr.rip.version='2'
frr.cfgr1=rip_interface
frr.cfgr1.ifname='br-lan'
frr.cfgr1.auth_mode='md5'
frr.cfgr1.auth_key='s3cret'
EOF
gen "$BASE/b.db" >/dev/null
want "生成 key chain 块"                 "key chain RIP-br-lan"                 "$conf"
want "key chain 带 key-string"           "key-string s3cret"                    "$conf"
want "接口打开 md5 认证"                 "ip rip authentication mode md5"       "$conf"
want "接口引用 key-chain"                "ip rip authentication key-chain RIP-br-lan" "$conf"

echo "== C. BGP 邻居"激活"必须真正生效 =="
cat > "$BASE/c1.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.bgp=bgp
frr.bgp.enabled='1'
frr.bgp.as='65001'
frr.n1=bgp_neighbor
frr.n1.address='10.0.0.1'
frr.n1.remote_as='65002'
frr.n1.activate='1'
frr.n2=bgp_neighbor
frr.n2.address='10.0.0.2'
frr.n2.remote_as='65002'
EOF
gen "$BASE/c1.db" >/dev/null
want    "有未激活邻居时关闭默认 v4 激活"  "no bgp default ipv4-unicast" "$conf"
want    "勾选的邻居在 v4 AF 内激活"       "  neighbor 10.0.0.1 activate" "$conf"
wantnot "未勾选的邻居不被激活"            "  neighbor 10.0.0.2 activate" "$conf"
cat > "$BASE/c2.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.bgp=bgp
frr.bgp.enabled='1'
frr.bgp.as='65001'
frr.n1=bgp_neighbor
frr.n1.address='10.0.0.1'
frr.n1.remote_as='65002'
frr.n1.activate='1'
frr.n2=bgp_neighbor
frr.n2.address='10.0.0.2'
frr.n2.remote_as='65002'
frr.n2.activate='1'
EOF
gen "$BASE/c2.db" >/dev/null
wantnot "全部勾选时不额外关闭默认激活"    "no bgp default ipv4-unicast" "$conf"

echo "== D. nhrpd/pbrd/fabricd 开关 + 原始配置 =="
cat > "$BASE/d1.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.global.nhrpd='1'
frr.cfgraw=raw
frr.cfgraw.enabled='1'
frr.cfgraw.lines='router nhrp' ' network 10.9.0.0/16'
EOF
gen "$BASE/d1.db" >/dev/null
want "开关打开时 daemons 置 nhrpd=yes"    "nhrpd=yes"        "$daemons"
wantnot "未打开的 pbrd 仍为 no"           "pbrd=yes"         "$daemons"
want "原始配置行透传"                     "router nhrp"      "$conf"
cat > "$BASE/d2.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
EOF
gen "$BASE/d2.db" >/dev/null
want "开关关闭时 nhrpd=no"                "nhrpd=no"         "$daemons"

echo "== E. 手工写的带点 section 名 =="
cat > "$BASE/e.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.bgp=bgp
frr.bgp.enabled='1'
frr.bgp.as='65001'
frr.peer.1=bgp_neighbor
frr.peer.1.address='10.0.0.9'
frr.peer.1.remote_as='65009'
EOF
gen "$BASE/e.db" >/dev/null
want "带点 section 名被 secids 找到"      "neighbor 10.0.0.9 remote-as 65009" "$conf"

echo "== F. vrrp/bfd 空实例不拉守护进程 =="
cat > "$BASE/f1.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.cfgv1=vrrp
frr.cfgv1.ifname='br-lan'
EOF
gen "$BASE/f1.db" >/dev/null
want "只填接口不填 VRID -> vrrpd=no"      "vrrpd=no"         "$daemons"
cat > "$BASE/f2.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.cfgv1=vrrp
frr.cfgv1.ifname='br-lan'
frr.cfgv1.vrid='7'
EOF
gen "$BASE/f2.db" >/dev/null
want "填齐接口+VRID -> vrrpd=yes"         "vrrpd=yes"        "$daemons"

echo "== G. --check 与写盘结果一致 =="
FRR_TEST_DB=$BASE/f2.db CONFDIR=$BASE/conf DAEMONS=$BASE/conf/daemons FFCONF=$BASE/conf/frr.conf \
	UCICONF=$BASE/conf/uci LOG=$BASE/export.log BINDIR=$BIN "$GEN" --check \
	&& ok "--check 在刚写盘后返回 0" || bad "--check 在刚写盘后应返回 0"
cat > "$BASE/g.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.cfgv1=vrrp
frr.cfgv1.ifname='br-lan'
frr.cfgv1.vrid='8'
EOF
FRR_TEST_DB=$BASE/g.db CONFDIR=$BASE/conf DAEMONS=$BASE/conf/daemons FFCONF=$BASE/conf/frr.conf \
	UCICONF=$BASE/conf/uci LOG=$BASE/export.log BINDIR=$BIN "$GEN" --check \
	&& bad "--check 在 UCI 变化后应返回 1" || ok "--check 在 UCI 变化后返回非 0"

echo "== H. 变更分级下发（只改配置不重启 / 新增走 reload / 移除走 restart） =="
# H1: 只改配置、守护进程集合不变 -> 纯增量下发，一个守护进程都不碰
cat > "$BASE/h1.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.rip=rip
frr.rip.enabled='1'
frr.rip.distance='120'
EOF
cat > "$BASE/h1b.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.rip=rip
frr.rip.enabled='1'
frr.rip.distance='121'
EOF
gen "$BASE/h1.db" >/dev/null            # 首次：daemons 从无到有 -> 新增 ripd -> reload
: > "$FRR_TEST_SVCLOG"
gen "$BASE/h1b.db" >/dev/null           # 第二次：只改配置 -> 应走 frr-reload.py
wantre  "只改配置走 frr-reload.py --reload" "^python3 .*--reload"                "$FRR_TEST_SVCLOG"
wantre  "增量下发带上新配置文件的路径"      "--reload .*--confdir"                 "$FRR_TEST_SVCLOG"
wantnot "只改配置时不动 service（无重启/无 reload）" "service frr"               "$FRR_TEST_SVCLOG"

# H2: 新增守护进程 -> 交给 init 的 reload（它会把新守护进程拉起来，且不重启其它的）
cat > "$BASE/h2.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.rip=rip
frr.rip.enabled='1'
frr.rip.distance='121'
frr.bgp=bgp
frr.bgp.enabled='1'
frr.bgp.as='65001'
EOF
: > "$FRR_TEST_SVCLOG"
gen "$BASE/h2.db" >/dev/null
wantre "新增守护进程走 reload" "^service frr reload$" "$FRR_TEST_SVCLOG"

# H3: 移除守护进程 -> 只能 restart（FRR 文档：没有单独停某个 daemon 的办法）
cat > "$BASE/h3.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.rip=rip
frr.rip.enabled='1'
frr.rip.distance='121'
EOF
: > "$FRR_TEST_SVCLOG"
gen "$BASE/h3.db" >/dev/null
wantre "移除守护进程走 restart" "^service frr restart$" "$FRR_TEST_SVCLOG"

echo "== I. 每协议只输出它认的命令（ripng 没有 distance）+ EIGRP 重发布 =="
cat > "$BASE/i1.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.rip=rip
frr.rip.enabled='1'
frr.rip.distance='120'
frr.ripng=ripng
frr.ripng.enabled='1'
frr.ripng.distance='120'
EOF
gen "$BASE/i1.db" >/dev/null
want   "rip 的 distance 照常输出"          " distance 120"        "$conf"
sed -n '/^router ripng/,/^!/p' "$conf" > "$BASE/ripng-block.txt"
wantre  "ripng 块存在"                            "^router ripng$" "$BASE/ripng-block.txt"
wantnot "ripng 块内没有 distance（ripngd 没这命令）" "distance"     "$BASE/ripng-block.txt"

cat > "$BASE/i3.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.eigrp=eigrp
frr.eigrp.enabled='1'
frr.eigrp.name='1'
frr.eigrp.network='192.168.1.0/24'
frr.eigrp.redistribute='static'
EOF
gen "$BASE/i3.db" >/dev/null
want "EIGRP 输出 redistribute static"  " redistribute static"          "$conf"

cat > "$BASE/i4.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.eigrp=eigrp
frr.eigrp.enabled='1'
frr.eigrp.name='1'
frr.eigrp.redistribute='connected:1000,100,255,1,1500:RM1'
EOF
gen "$BASE/i4.db" >/dev/null
want "EIGRP 五元组度量值用逗号写、展开成空格" " redistribute connected metric 1000 100 255 1 1500 route-map RM1" "$conf"

echo "== J. 下发前校验：配置不合法就拒绝写入 =="
cat > "$BASE/j1.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.rip=rip
frr.rip.enabled='1'
frr.rip.distance='120'
EOF
gen "$BASE/j1.db" >/dev/null            # 先写一份合法配置作为"上一次"
BEFORE=$(md5sum "$conf" | cut -d' ' -f1)
cat > "$BASE/j2.db" <<'EOF'
frr.global=frr
frr.global.enabled='1'
frr.rip=rip
frr.rip.enabled='1'
frr.rip.distance='121'
EOF
FRR_TEST_BADCONF=1 FRR_TEST_DB=$BASE/j2.db FRR_TEST_SVCLOG=$FRR_TEST_SVCLOG \
	RELOAD_PY=$BIN/frr-reload.py VTYSH=$BIN/vtysh \
	CONFDIR=$BASE/conf DAEMONS=$BASE/conf/daemons FFCONF=$BASE/conf/frr.conf \
	UCICONF=$BASE/conf/uci LOG=$BASE/export.log BINDIR=$BIN "$GEN" >/dev/null 2>"$BASE/stderr.txt"
rc=$?
[ "$rc" != 0 ] && ok "校验失败时退出码非 0（rc=$rc）" || bad "校验失败时退出码应非 0"
wantre "把 vtysh 的报错回给前端" "Unknown command" "$BASE/stderr.txt"
[ "$(md5sum "$conf" | cut -d' ' -f1)" = "$BEFORE" ] && ok "校验失败时**不覆盖**已装配置" || bad "校验失败却把配置写下去了"
FRR_TEST_DB=$BASE/j2.db FRR_TEST_SVCLOG=$FRR_TEST_SVCLOG RELOAD_PY=$BIN/frr-reload.py VTYSH=$BIN/vtysh \
	CONFDIR=$BASE/conf DAEMONS=$BASE/conf/daemons FFCONF=$BASE/conf/frr.conf \
	UCICONF=$BASE/conf/uci LOG=$BASE/export.log BINDIR=$BIN "$GEN" >/dev/null 2>&1 \
	&& ok "校验通过时照常写入" || bad "校验通过时应当写入"

echo
printf '通过 %d，失败 %d\n' "$pass" "$fail"
[ -n "${KEEP:-}" ] && echo "工作目录保留在 $BASE（KEEP=1）"
[ "$fail" = 0 ] && { echo "== ALL PASSED =="; exit 0; } || { echo "== FAILED =="; exit 1; }
