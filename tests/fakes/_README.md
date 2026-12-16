# 目录说明

- 用途：离线测试用的假防火墙/系统命令
- 创建者：agent-22（catSafety 实施子代理）
- 创建时间：2026-12-16
- 来源任务：`handoff/_tasks/20261216-pcc-governance/`
- 可否删除：否（被 `tests/test_v2_offline.sh` 使用）
- 保留期限：v2 扩展生命周期
- 内容概要：
  - `iptables`（`ip6tables` 为符号链接）：规则状态文件 + `-S/-C/-I/-D/-P`
  - `nft`：内存/文件版 table、chain、`-f` 加载（失败注入）
  - `ufw`：JSON 规则状态、active 开关、comment/编号删除、IPv4/IPv6 显示
  - `ss`/`docker`/`systemctl`/`crontab`：读取测试提供的文本状态
  - 状态目录由环境变量 `FAKE_STATE` 指定；不会触碰真实规则
