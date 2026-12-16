# 目录说明

- 用途：catSafety 本地治理分支（v2 防火墙/端口契约扩展）的仓库根说明
- 创建者：agent-22（PCC 全体系治理 · catSafety 实施子代理）
- 创建时间：2026-12-16
- 来源任务：`handoff/_tasks/20261216-pcc-governance/`
- 可否删除：否（本分支实现文件所在仓库；本说明可随分支评估）
- 保留期限：v2 扩展验收后
- 内容概要：
  - 本地分支：`feat/pcc-governance-v2`，基线上游 `ffa0cbe`
  - 未推送、未部署 RN/CC、未执行真实主机防火墙写操作
  - 本次只改本仓库；PCC/三内核/One-click-script 不在范围内
  - 新增/修改详见 `README.md` 的“v2 端口契约”与任务报告
  - 离线测试：`CS_TEST_ROOT=<可写目录> bash tests/test_v2_offline.sh`
