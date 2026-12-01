# 项目技能目录(.dsh/skills)

本目录是 VPlayer 的项目级 Agent Skills,随仓库提交(仓库即系统记录)。
由 DSH Skills Manager 扫描加载;同名技能项目副本优先于用户级副本。
管理入口:DSH「设置 → 技能」;启停不改源文件。

## 已安装技能与来源(2026-11-20)

| 技能 | 上游仓库 | 提交 | 许可证 |
|------|----------|------|--------|
| test-driven-development | obra/superpowers | 22f0b46 | MIT(见各目录 LICENSE.upstream) |
| systematic-debugging | obra/superpowers | 22f0b46 | MIT |
| verification-before-completion | obra/superpowers | 22f0b46 | MIT |
| writing-plans | obra/superpowers | 22f0b46 | MIT |
| swift-concurrency-expert | Dimillian/Skills | 05ba982 | MIT |
| swiftui-performance-audit | Dimillian/Skills | 05ba982 | MIT |
| review-and-simplify-changes | Dimillian/Skills | 05ba982 | MIT |
| ios-simulator-skill | conorluddy/ios-simulator-skill | 86fb9ba | MIT |
| skill-creator | anthropics/skills | e4bb5d9 | Apache-2.0(见目录内 LICENSE.txt) |

选型理由与完整候选清单:`docs/references/agent-skills-catalog.md`。

## 维护规则

- 更新技能:优先走 Skills Manager 的「刷新并检查更新」(差异预览+备份);
  手动更新时同步修改上表的提交号与日期。
- 本地修改上游技能前先评估:更新会要求确认覆盖;项目专属规则更适合
  用 skill-creator 新写独立技能,而不是改上游正文。
- 新增技能必须在本表登记来源与许可证;限制性许可证技能需先审查。
- 运行环境依赖:ios-simulator-skill 需要 macOS 15+、完整 Xcode、
  Python 3.12+、idb(本机已于 2026-11-20 核实满足)。
- 自研技能 `lgpl-build-gate`:修改其脚本或 assets/rules.json 后必须运行
  `python3 lgpl-build-gate/tests/selftest.py` 回归(2026-11-20 基线 17/17 通过);
  规则数据与 `docs/design-docs/0001-ffmpeg-lgpl-boundary.md` 保持同步。