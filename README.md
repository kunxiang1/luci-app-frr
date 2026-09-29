# luci-app-frr — OpenWrt FRR 动态路由套件 LuCI 管理界面

为 OpenWrt / ImmortalWrt 上的 [FRRouting](https://frrouting.org/) 提供一站式 Web 管理界面。
单页面标签式布局，覆盖 FRR 全部主流协议，配置以 UCI 为唯一事实来源，保存后自动生成
`/etc/frr/{daemons,frr.conf}` 并重载守护进程。

## 特性

- **一个页面管全部协议**：全局 / BGP / OSPFv2 / OSPFv3 / RIP / RIPng / IS-IS / EIGRP /
  Babel / PIM / LDP / Segment-Routing / VRRP / BFD / 原始配置，共 15 个标签，
  协议内部再分子标签（如 BGP：基本 / 邻居 / 宣告网段 / 路由重发布 / 聚合）。
- **UCI 单一事实来源**：所有设置写入 `/etc/config/frr`，`frr-uci-export` 生成器渲染出
  `frr.conf` 与 `daemons`。手工编辑 frr.conf 的内容会在下次保存时被覆盖。
- **未安装的协议自动跳过**：生成器按 `/usr/sbin/` 下是否存在对应守护进程二进制决定
  是否输出该协议配置、是否启用该 daemon——装了 `frr-bgp` 才有 BGP，没装不报错。
- **实时状态**：服务状态（vtysh 版本横幅）、13 协议"界面配置 × 守护进程运行"状态矩阵、
  IPv4/IPv6 路由表格式化展示（协议/目的网段/距离/度量/下一跳/出接口 6 列）。
- **接口下拉**：所有需要填接口名的地方（单值或多选）自动列举本机 `/sys/class/net` 接口。
- **原始配置兜底**：NHRP、PBR、FabricD 等未单独建模的协议，用"其他协议（原始配置）"
  标签逐行输入 vtysh 命令，每行一条，缩进保留。

## 支持的协议与生成内容

| 标签 | UCI section | 守护进程 | 生成配置块 |
|---|---|---|---|
| 全局 | `global` | — | hostname / log syslog / daemons 总开关 |
| BGP | `bgp` + `bgp_neighbor` + `bgp_aggregate` | bgpd | `router bgp`（v4/v6 地址族、邻居、聚合、重发布） |
| OSPFv2 | `ospf` + `ospf_area` + `ospf_network` + `ospf_interface` | ospfd | `router ospf` + `interface` 块（cost/网络类型/认证） |
| OSPFv3 | `ospf6` | ospf6d | `router ospf6` |
| RIP / RIPng | `rip` / `ripng` + `rip_interface` | ripd / ripngd | `router rip(ng)`（版本/定时器/认证/被动接口） |
| IS-IS | `isis` + `isis_interface` | isisd | `router isis` + `interface` 块（net/is-type/metric-style/SR） |
| EIGRP | `eigrp` | eigrpd | `router eigrp`（network/passive-interface/distance/variance） |
| Babel | `babel` + `babel_interface` | babeld | `router babel` + `interface` 块（wired/wireless） |
| PIM | `pim` / `pim6` + `pim_interface` | pimd / pim6d | `router pim(6)` + `interface` 块（ip pim/ip igmp） |
| LDP | `ldp` | ldpd | `mpls ldp`（router-id/address-family/interface） |
| Segment-Routing | `sr` + `sr_prefix` + `sr_seglist` + `sr_policy` | isisd + pathd | IS-IS 内 `segment-routing`（SRGB/Prefix SID）+ pathd `traffic-eng`（SR-TE Policy/Segment-List） |
| VRRP | `vrrp`（多实例） | vrrpd | `interface` 块 `vrrp` 命令族 |
| BFD | `bfd`（多实例） | bfdd | `peer` 块（检测定时器/乘数） |
| 其他协议 | `raw`（多段） | 任意 | 逐行透传 vtysh 配置 |

> 未单独建模的协议（NHRP / PBR / FabricD）用「其他协议（原始配置）」逐行写命令，但**守护进程
> 开关在「全局」标签页**（`frr.global.nhrpd` / `pbrd` / `fabricd`）——只写命令不开守护进程，
> 那些行没人读。

> 邻接 SID 说明：FRR 不支持手工指派邻接 SID，界面通过 Segment-List 的
> `nai adjacency <邻接器> <下一跳>` 条目引用，与官方行为一致。

## 安装

### 依赖

- OpenWrt 21.02+ / ImmortalWrt（LuCI 21.x 传统 `'require'` 脚本风格，非 ES module）
- FRR 软件包（`frr`、`frr-zebra`、`frr-watchfrr`、`frr-staticd`，按需加 `frr-bgp` 等）

### 从 ipk/apk 安装

```sh
# 编译（见下节）后，把 luci-app-frr-*.apk 拷到路由器：
apk add --allow-untrusted /tmp/luci-app-frr-1.0.0-r1.apk
# 或旧版 opkg：
opkg install luci-app-frr_1.0.0-r1_all.ipk
```

浏览器打开 **网络 → FRR 动态路由**（`/cgi-bin/luci/admin/network/frr`）。

### 从源码编译（OpenWrt SDK）

```sh
tar xzf openwrt-sdk-*.tar.xz && cd openwrt-sdk-*
./scripts/feeds update -i   # 需要 luci.mk
mkdir -p package/luci-app-frr
tar xzf /path/to/luci-app-frr.tgz -C package/luci-app-frr
make package/luci-app-frr/compile -j4
# 产物：bin/packages/<arch>/base/luci-app-frr-*.apk
```

### 手工部署（无编译环境时）

把 `root/` 与 `htdocs/` 内容按路径合并到路由器文件系统：

```
root/etc/config/frr                    -> /etc/config/frr          （仅首次）
root/usr/sbin/frr-uci-export           -> /usr/sbin/  + chmod +x
root/usr/sbin/frr-status               -> /usr/sbin/  + chmod +x
root/usr/share/luci/menu.d/*.json      -> /usr/share/luci/menu.d/
root/usr/share/rpcd/acl.d/*.json       -> /usr/share/rpcd/acl.d/   然后 /etc/init.d/rpcd restart
htdocs/luci-static/resources/...       -> /www/luci-static/resources/...
```

## 使用流程

1. 「全局」勾选 **启用 FRR**，填主机名/日志级别。
2. 进入协议标签填参数，需要接口的地方从下拉选择。
3. 点 **保存并应用** → 界面自动执行 `frr-uci-export`：写 `/etc/frr/{daemons,frr.conf}`
   并 `service frr restart`。
4. 回到「全局」标签查看状态矩阵与路由表确认生效。

> **「保存」和「保存并应用」的区别**（LuCI 原生语义，本应用刻意不改）：
> - **保存**：只把改动暂存到 rpcd 会话，磁盘上的 `/etc/config/frr` 还没变——所以此时
>   **不会**生成 frr.conf，界面会提示「配置已暂存但尚未写入 FRR」，右上角出现
>   LuCI 的「未保存的配置」计数。这是刻意的：早期版本在这里自己调 `uci.apply`，
>   把 LuCI 的 apply 抢掉，结果 apply 拿到空 delta 弹「没有待应用的更改」，
>   而那个计数再也没人重置，会永久挂着一个幽灵数字。
> - **保存并应用**：走 LuCI 完整的 apply 流程（含连接性变更的回滚保护），成功后
>   LuCI 会在 `document` 上派发 `uci-applied`，本应用就在这个信号里去生成 `/etc/frr/*`
>   并重载守护进程，计数由 LuCI 自己归零、页面自动刷新。
> - **强制应用**：`apply_unchecked` 路径 LuCI 不派发事件，本应用改为等会话 delta
>   清空后自己归零计数并生成配置。

命令行等价操作（调试用）：

```sh
/usr/sbin/frr-uci-export --stdout   # 预览将生成的 frr.conf，不落盘
/usr/sbin/frr-uci-export --check    # 已安装文件与 UCI 是否一致（exit 1 = 不一致）
frr-uci-export                      # 写入并重载
/usr/sbin/frr-status                # 状态快照（带硬超时，见"设计要点"）
```

## 目录结构

```
Makefile                                  # OpenWrt 包定义（luci.mk）
root/
  etc/config/frr                          # UCI 默认配置骨架（全部 section 预置）
  usr/sbin/frr-uci-export                 # UCI -> frr.conf/daemons 生成器（POSIX sh）
  usr/sbin/frr-status                     # 一次性状态快照（vtysh 硬超时包装）
  usr/share/luci/menu.d/luci-app-frr.json # 菜单：网络 → FRR 动态路由
  usr/share/rpcd/acl.d/luci-app-frr.json  # ACL：uci frr 读写 + file.exec 白名单
htdocs/luci-static/resources/
  frr.css                                 # 栏位加宽 / 表格撑满页面 / 列宽分配
  view/frr/api.js                         # apply/status/vtysh/ifaces + m.save() 挂钩
  view/frr/main.js                        # 单页标签式主界面（15 标签）
  po/
    templates/luci-app-frr.pot              # i18n 模板（scripts/gen-pot.py 生成；官方 i18n-scan.pl 亦可）
    zh_Hans/luci-app-frr.po                 # 简体中文（msgid=msgstr 恒等；改 msgstr 即出翻译）
  scripts/
    test-export.sh                          # 生成器自检（stub uci/service，断言输出，ALL PASSED）
    gen-pot.py                              # 从源码重扫 .pot/.po（官方 i18n-scan.pl 的轻量替代）
    rexec.py                                # 远程执行 / 传文件辅助（paramiko；联调用）
  screenshots/                              # 真机界面截图
  DESIGN.md                                 # 软件设计稿（架构与决策记录）
  设计要点与踩坑记录.md                      # 设计要点与踩坑记录（开发者向的独立文档）
```

> 调研存档（openwrt/packages 打包源码、FRR 文档副本、参考界面截图与 CDP 脚本）不随仓库分发，
> 需要时向维护者索取。


## 设计要点与踩坑记录

实现决策、每个协议的坑、真机排查手法与回归自检说明，已单独拆到
[设计要点与踩坑记录.md](./设计要点与踩坑记录.md)。

## 许可

与 FRR / OpenWrt 生态一致（ISC / GPL-2.0）。
