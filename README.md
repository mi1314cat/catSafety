# catSafety

防火墙 / 安全工具（UFW / nftables / Fail2ban）—— 为 Xray / Mihomo / Sing-box 三内核设计。

> **v2 端口契约（本分支）**：保留 v1 CLI/字段，新增逐端口 JSON、端口范围、地址族、
> lease、幂等 token、双栈校验、默认只报告模式、Docker 边界告警与更保守的接管流程。
> 详见下文“v2 端口契约”。

## 设计目标（按优先级）

1. **SSH 永不被自己的规则封死**
   - 启用任何策略前先放行 SSH，并校验规则真的进了后端；
   - 启用时挂 **180 秒 deadman**：超时没确认/校验失败自动回滚；
   - 开机守护 `catSafety-guard.timer`（每分钟）：
     - SSH 规则丢了自动补；
     - 账本里任何端口规则丢了按账本重放；
     - 发现第三方 iptables 针对 SSH 的 DROP/REJECT，在最前面插救急 ACCEPT；
     - sshd 没在监听会尝试拉起（仅主机命名空间）。
2. **接管第三方防火墙**
   - 一键导入现有 ACCEPT 规则、当前所有监听端口、三内核端口；
   - 停用第三方防火墙服务（nftables/`nftables-ufw-panel`/`sb-panel-nft`/firewalld），
     移除 `@reboot iptables-restore`（先备份 crontab）；
   - nft 模式下移除外来 `inet filter` 表（备份里可恢复）；
   - 全程备份：iptables/ip6tables/nft/ufw/crontab//etc 防火墙配置。
3. **与三个内核共用一套账本**
   - 自动扫描：Xray `conf/*.json`、Mihomo `conf/config.d/*.yaml`、Sing-box `config/*.json`；
   - 账本 `/etc/catSafety/ledger.tsv`（owner/proto/port/tag/时间）；
   - 不再相信三家历史的 `.fw-ports`（实测会漂移），配置里有才算。
4. **可归属、可回滚**
   - 规则统一带 `catSafety-<owner>`；
   - 只关账本里 owner 匹配的端口；SSH / 80 / 443 / 8443 永不自动关；
   - 备份/恢复/漂移检查/自检。

## 内核项目零改动

不修改 Xray / Mihomo / Sing-box 的任何代码也能兼容：

- **监听对账**：内核把端口 listen 起来后，catSafety 自动补放行；监听关掉、宽限后回收；
- **残留规则清扫**：UFW 后端下，内核留下的 `MIHOMO-Panel` / `SB-Panel` iptables 规则
  如果对应端口已不监听、也不在内核配置里，会被自动删除（只删带明确注释的规则）；
- 代价是回收不是"删除节点那一刻"，而是"监听消失 + 宽限期"（默认 15 分钟，可调）。

如果愿意改一行代码，也可以走 `source /opt/catSafety/api.sh` 的即时接口。

## 内核兼容（旧说明，已不要求改内核）

- **Mihomo**：`src/lib/fw.sh` 的 `fw_open_port/fw_close_port` 在检测到 catSafety 已启用时，
  改为调用 `catSafety open/close mihomo`，不再自己写 iptables；
- **Sing-box**：`conf/lib.sh` 的 `open_port/close_node_port`（以及 `install.sh` 的分享端口）
  同样优先调用 catSafety；自己的 `.fw-ports` 仍保留用于面板展示；
- **Xray**：本身没有放行代码，由 catSafety 的自动监听对账覆盖；
- 没有安装 catSafety 时，三者保持原来的行为（零依赖回退）。

## 给其它项目的联动（不依赖 UFW / nftables）

其他项目只需要认 catSafety 一个接口，**不用关心当前后端是什么**：

### 方式 A：声明式清单（推荐，零代码改动）

```bash
catSafety owner-set myapp tcp:8080 udp:51820
# 或直接写文件 /etc/catSafety/owners/myapp.ports:
#   tcp 8080
#   udp 51820
#   both 443
```

- catSafety 每分钟按清单放行；清单删掉端口 → 自动回收；
- 切换后端（UFW ↔ nftables）时账本保留，自动重放。

### 方式 B：source API

```bash
source /opt/catSafety/api.sh
catsafety_open  myapp 8080/tcp
catsafety_close myapp 8080/tcp
catsafety_set_ports myapp tcp:8080 udp:51820
catsafety_status_json
```

### 方式 C：直接 CLI

```bash
catSafety port open  <owner> <port[/proto]>
catSafety port close <owner> <port[/proto]>
catSafety json
catSafety switch nft     # 或 ufw；账本/端口自动迁移
```

### 后端切换与 hooks

- `catSafety switch ufw|nft|iptables`：停旧后端 → 设新后端 → 按账本重放；失败自动回退；
- 切换前后会执行（存在且可执行）：
  - `/etc/catSafety/hooks/pre-switch <old> <new>`
  - `/etc/catSafety/hooks/post-switch <old> <new>`

## 界面

- 启动有绿色加载条；顶部是猫咪横幅 + 渐变色标题（对齐 Catmiup 面板风格）；
- 「运行状态」卡片：SSH 守护 / 防火墙 / 自动开放 / Fail2ban，状态用绿/黄/红显示；
- 「功能菜单」卡片：编号、名称、说明三列按中文宽度对齐；
- 所有子菜单统一「状态 + 操作」两段，危险项标红。

## 快速开始

```bash
bash install.sh
catSafety status          # 总览
catSafety ssh status      # 只读：SSH 端口与放行状态
catSafety sync --dry-run  # 预演：三内核端口
catSafety takeover --dry-run
catSafety takeover        # 备份 → 导入 → 停第三方 → 启用（带 deadman）
```

失联时（服务商控制台/救援模式）：

```bash
catSafety panic
```

## 菜单

```
防火墙 / 安全工具
  1) UFW          安装 / 启用 / 停用 / 状态
  2) nftables     安装 / 启用 / 停用 / 规则
  3) Fail2ban     安装 / 状态 / 解封 / 白名单
  4) 一键接管
  5) SSH 保护     状态 / 自动抢救 / 守护 / PANIC
  6) 端口管理     列表 / 放行 / 关闭 / 漂移检查
  7) 三内核同步
  8) 备份 / 恢复
  9) 自检
```

## 后端行为

| 后端 | 规则位置 | 默认策略 | 持久化 |
|---|---|---|---|
| UFW | ufw 规则（带 comment） | deny incoming | ufw 自身持久 |
| nftables | 独立 `table inet catSafety`，priority -10 | policy drop | 自有 `catSafety-restore.service` 开机从账本重建 |
| iptables | INPUT 规则（带 comment） | POLICY DROP | restore 服务重建 + ip6tables |
| firewalld | `--add-port`（无 comment） | 依赖 firewalld | firewalld 自身 |

## 账本

`/etc/catSafety/ledger.tsv`：

```
owner    proto    port    tag          created_at  family  lease  range
xray     both     18300   kernel       1792...     both    0      10000-20000
mihomo   both     20523   kernel       1792...     both    0      (空)
share    tcp      9443    share-service ...        both    0
legacy   tcp      18090   imported-listening ...   v4      0
```

- v1 的 5 列旧行仍可读取：`family` 缺省 `both`、`lease` 缺省 `0`、`range` 缺省为空。
- `range` 非空时 `port` 是范围起点（如 `port=10000 range=10000-20000`），后端规则生成
  iptables/ufw 用 `10000:20000`、nft 用 `10000-20000`。
- `lease` 为 0 表示不过期；非 0 为 epoch 秒，`autosync/guard` 会回收过期记录。
- 升级旧账本：`catSafety ledger migrate`（先备份 `ledger.tsv.bak.<时间>`，幂等）。

## v2 端口契约

### 端口开放 / 关闭

```bash
# 单端口，v4+v6 双栈，TCP only（不会顺手开 UDP）
catSafety port open xray tcp:18300
# HY2 跳跃范围，UDP，双栈；range 用 start-end
catSafety port open hy2 udp:10000-20000 --tag hy2 --lease 3600
# 只开 IPv4；v4-only 后端会如实拒绝/报告，不会假装覆盖 v6
catSafety port open pcc tcp:8788 --family v4
# 幂等 token（同 token 同参数重放返回成功，不重复写规则；不同参数报冲突）
catSafety port open pcc tcp:8788 --token op-20261216-01 --json
# 关闭只缩小指定协议/地址族；both/both 记录部分关闭会拆成精确剩余单元
catSafety port close xray tcp:18300 --family v4
```

支持格式：`8080`、`8080/tcp`、`tcp:8080`、`10000-20000/udp`、`udp:10000-20000`；
`--proto tcp|udp|both` 可与 `--family v4|v6|both` 组合。owner 只能由字母数字 `._-`
组成（≤40），`ssh`/`web` 为保留名；SSH/80/443/8443 及包含它们的范围受保护。
open/close 全程持有 `flock` 锁，失败会回滚账本并撤回本次已写入的规则。

### JSON / plan / diff / verify

```bash
catSafety json              # 默认 v2（保留 v1 字段 + schema=2 + ports[] + capabilities/docker）
catSafety json --v2         # 同上
catSafety json --v1         # 旧字段形状（供严格旧调用方）
catSafety plan --json       # 只读：待 open/apply/close 动作，不写任何规则
catSafety diff --json       # 只读：账本/规则/监听/Docker 漂移
catSafety verify --json     # 校验 SSH/Web/账本逐条双栈；失败退出非 0
catSafety docker            # Docker 发布端口与绕过 INPUT 的告警/建议
```

`json` 的 `ports[]` 字段：`owner, proto, port, range, family, lease, tag, state, source,
listening, rule_ok`；`state` 为 `active|drift|expired`。`capabilities.family.v4/v6`
如实反映后端/UFW IPV6 配置能否覆盖对应地址族。

### 默认安全行为

- **自动扫描默认 `report`**：只把未登记的公网监听写入
  `/etc/catSafety/autoscan-report.tsv`，不自动放行。只有
  `catSafety autoscan allow` 且端口命中显式
  `/etc/catSafety/autoscan.allow`（如 `tcp 8080`、`udp 10000-20000`）才自动 open。
- 自动 open 按 `ss` 实际监听地址决定 family，按实际协议只开 TCP 或 UDP；
  Docker 发布端口（`docker ps` 可见）跳过自动放行并写入 `docker-publish-bypass` 报告，
  因为 Docker DNAT/FORWARD **绕过 INPUT**，不能假装 INPUT 规则能拦它；建议改为
  `127.0.0.1` 发布或显式配置 `DOCKER-USER`。
- Web 保护按协议区分：TCP 80/443/8443，以及**仅在监听到时**的 UDP/443（Nginx QUIC），
  不会为 80/8443 顺手开 UDP。
- nft/iptables 同时覆盖 v4/v6；UFW 通过 `/etc/default/ufw` 的 `IPV6=yes` 判断能力，
  不满足时对 `both/v6` 明确失败，不假通过。
- 三内核配置扫描会按配置推断协议（如 hysteria2/tuic/wireguard 为 UDP，shadowsocks 为
  both），不再一律 `both`；无法识别的旧 `.fw-ports` 回退仍按 both 并在报告中注明。

### 接管（更保守）

```bash
catSafety takeover --manifest       # 只读清单（后端/外部服务/SSH/监听/内核/Docker/计划动作）
catSafety takeover --dry-run        # 打印计划 + 清单，不备份/不改规则
catSafety takeover --yes            # 备份 → 导入 legacy → 启用（带 deadman）
catSafety takeover --yes --stop-foreign       # 显式停止第三方防火墙服务/自启动
catSafety takeover --yes --delete-inet-filter # 显式删除外来 nft table inet filter
```

默认**不停止**第三方防火墙服务、**不删除**外来规则；若后端为 nft 且检测到外来
`table inet filter`，未加 `--delete-inet-filter` 时接管会中止，避免 SSH 被先行 drop。
备份仍包含 iptables/ip6tables/nft/ufw/crontab/防火墙配置目录；启用仍带 180s deadman。

### 离线测试

```bash
CS_TEST_ROOT=/path/to/writable/testdir bash tests/test_v2_offline.sh
```

测试只使用 `tests/fakes/` 里的假 `iptables/ip6tables/nft/ufw/ss/docker/systemctl/crontab`，
不执行任何真实防火墙写操作。覆盖：v1/v2 JSON、账本迁移、range、family、v4-only 拒绝、
协议隔离、部分 close、owner 隔离、幂等 token、flock 锁、失败回滚、自动放行默认关闭、
显式 allowlist、Docker 告警、Web QUIC、nft/ufw 精确删除、verify/plan/diff、接管 manifest。

### 明确未验证

- 未在真实 ufw/nft/iptables 上执行；UFW 的从地址族规则、从 `show added`（未启用时）
  按 comment 删除、真实 `nft -f` 事务行为需在维护窗口/测试机验证。
- 未验证真实 SSH 断连/恢复、真实 systemd timer/guard/deadman、真实内核服务。
- 未改 PCC 或三个内核仓库，也未把端口声明从内核侧接进来；当前仍需通过 owner 清单/
  显式 open/接管 legacy 过渡。

## 验证记录（2026-10-18，RN 生产机）

- nft 模式：policy drop；SSH/443/内核端口/9443 从外部可达，未登记端口 timeout；
- 删除 M 端口规则后 60 秒内 guard 自动恢复；
- **删除 SSH 规则 → 外部立即不可达 → 约 60 秒内自动恢复**；
- UFW 模式：`ufw status` 200+ 条 ALLOW，外部可达性同上；同样验证 `ufw delete allow SSH` 后自动恢复；
- `catSafety check` 无漂移；站点 200；三内核服务均正常；
- 自动开放：起一个临时监听 → `autosync` 自动放行（外部可达）；停监听 → 宽限期后自动回收（外部不可达）；
- 内核委托：M 的 `fw_open_port`、SB 的 `open_port` 实测写入 catSafety 账本并由它放行/关闭；
- Fail2ban：`catSafety f2b check` 会检查当前登录 IP 是否被自己的 jail 封禁并自动解封。

## 安全边界

- 不做 `nft flush ruleset` / `iptables -F` / `ufw reset` / `rm -rf /etc/ufw`；
- 接管是显式动作（二次确认 + 备份 + deadman）；日常 open/close 只动账本里自己的端口；
- fail2ban 配置写入 `/etc/fail2ban/jail.d/zzz-catSafety.local`（最后加载），
  会把当前登录的管理 IP 自动加入 `ignoreip`；安装前请确认不会覆盖你的自定义 jail。

## 文件

- `catSafety.sh` 单文件主程序
- `install.sh` 安装/卸载/状态
- `tools/check.sh` 自检（语法/红线/账本/端口扫描/菜单入口）
