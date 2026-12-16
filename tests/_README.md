# 目录说明

- 用途：catSafety v2 的离线回归测试
- 创建者：agent-22（catSafety 实施子代理）
- 创建时间：2026-12-16
- 来源任务：`handoff/_tasks/20261216-pcc-governance/`
- 可否删除：否（验收证据，随仓库保留）
- 保留期限：v2 扩展生命周期
- 内容概要：
  - `test_v2_offline.sh`：使用 fake 防火墙命令的离线测试
  - `fakes/`：假 `iptables/ip6tables/nft/ufw/ss/docker/systemctl/crontab`
  - 测试不调用真实防火墙，也不启动服务/监听端口
