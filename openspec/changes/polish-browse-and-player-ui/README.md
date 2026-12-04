# `polish-browse-and-player-ui` OpenSpec 变更包

本包是 EmoEmby 浏览与播放器 UI 精修计划的 2026-12-04 修订版。源码对照基线为 `7849dde`。提案、设计、三个能力规格和 T1–T10 验收矩阵已同步修订。

## 安装位置

将本目录整体复制到仓库：

```text
openspec/changes/polish-browse-and-player-ui/
```

目标分支已有同名 change 时更新该目录。`modernize-player-and-browse-ux` 是本轮承接的上一轮变更，两者各自保留实施记录。

## 基线注意事项

- 本变更的源码审查参考基线：`7849dde4771c224934ef5e6725cab96043cd2f3d`。
- 本次检查时 GitHub `main` 为 `d0d1af470f86f223b6a68e75c6b1d30b2e8e5b8f`，相对 `7849dde` 落后 7 个提交；`7849dde` 并非当时的 `main` HEAD。
- 因此实施前必须确认目标工作分支已包含 `7849dde` 对应的代码基线，或先将计划涉及的代码变更与目标分支逐项对齐。不得把基于 `7849dde` 的源码判断直接套用到较旧的 `main`。
- 基线中上一轮仍是活动变更，对应正式要求尚未进入 `openspec/specs/`。本轮用 `REMOVED` 退役含宽屏左栏的旧导航要求，用 `ADDED` 接续窄屏底栏、加载骨架及新的顶部导航；搜索通过 `MODIFIED` 更新原要求。正式归档时先应用上一轮，再应用本轮。此顺序不影响两份变更活动期间的实施和校验。

## 正式规格的用途说明

在 `7849dde` 的仓库副本中按「上一轮 → 本轮」归档时，上一轮首次创建的五份正式规格带有 OpenSpec 自动生成的 `## Purpose` 占位句。严格校验会报告这五项。实际归档后若仍存在占位句，在对应 `openspec/specs/<能力>/spec.md` 的 `## Purpose` 填入用途。已有正式说明的文件沿用原文。

| 能力 | 用途 |
|---|---|
| `browse-home-library-and-detail` | 用户通过首页、媒体库、搜索和详情页查找媒体并进入播放。本规格约定不同屏幕下的导航、货架和卡片布局，以及分页、筛选、离线浏览和返回页面时保留位置的行为。 |
| `multipart-media-playback` | 一部影片由多个物理文件组成时，用户可以选定播放文件及顺序。本规格约定段间衔接、版本选择和段内续播，并说明如何区分各段的服务端观看记录与设备上的可信断点。 |
| `player-hud-and-sheets` | 用户通过控制栏、时间轴和设置面板调整播放并查看当前状态。本规格约定片头片尾提示、下一项预告和错误恢复的入口，以及面板在不同视口里对操作和字幕的避让。 |
| `player-audio-subtitles-and-system` | 用户在播放期间调节声音、选择和配置字幕，按当前画面选择屏幕方向，并可查看播放统计。本规格同时约定画中画、后台播放、睡眠定时和外接键盘输入的行为。 |
| `player-gestures-and-zoom` | 用户通过手势缩放和平移画面、临时改变倍速或微调音画同步。本规格说明手势与锁定控制、边缘防误触的配合，以及相册内视频转至全屏播放时的交接。 |

完成后运行 `openspec validate --specs --strict --no-interactive` 校验正式规格。此检查适用于归档阶段，不必在客户端开发前归档。

## 文件说明

- `proposal.md`：变更原因、目标、范围和非目标。
- `design.md`：关键设计决策、状态边界、复用方式和兼容策略。
- `tasks.md`：实施步骤、T1–T10 验收矩阵与交付门禁。
- `specs/`：本次新增/调整的可观察行为规格，按 browse、multipart、player 三个能力域组织。

## 校验与实施

在仓库根目录执行 `openspec validate polish-browse-and-player-ui --strict --no-interactive` 可检查修订包格式。实施从 `tasks.md` 的 Phase 0 开始。前一轮未完成的实机验收按实记录。本轮 Flutter、CI、真实服务器与 Android/iPadOS 结果在实施后分别填写。
