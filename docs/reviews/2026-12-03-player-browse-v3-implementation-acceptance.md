# 播放器与浏览改版 v3 实现验收复核

2026-12-03，复核本地 `main` 工作树，基线提交为 `364bd06`，实现尚未提交。结论为**可进入定向内测，未达到 v3 完整交付标准**。A/B/C 选源与自动接段已有可重复的成功结果。续播数据丢失、在线库队列丢失和后台播放冲突会影响实际使用。基准来自[实施矩阵](../../openspec/changes/modernize-player-and-browse-ux/tasks.md#L125)和[完整交付条件](../../openspec/changes/modernize-player-and-browse-ux/stitch-visual-acceptance.md#L71)。

## 优先修复

| 项目 | 触发条件和后果 | 修复后应看到的结果 |
| --- | --- | --- |
| D · 已启用本机回退的断点丢失，已复现 | 本机自选 C → A，已有 C 的 2 分钟断点，继续到 4 分钟后正常退出。服务器查询成功但返回空列表。保存流程将原本机位置写为 null，本机续播卡也随之消失。空响应与网络异常在这条路径下的处理恰好不同。[退出时判定](../../lib/data/emby_api.dart#L1228) · [覆盖历史](../../lib/playback/multipart_history.dart#L148) | 已确认使用本机回退、文件和版本仍有效时保住本次可信 4 分钟位置。另测新用户首次空响应，确保不会仅凭一次空响应误判续播能力。 |
| D · 可独立同步的分段被永久留在本机，代码路径确认 | 离线记录有分段线索，进一步核实后，代码只区分是否需要重试；其他结果均标成本机终态，提前跳出。即使目标服务器已确认该段的读写独立、版本相同，较新的本机进度也无法传给另一设备。[离线同步分支](../../lib/offline/offline_progress_sync.dart#L123) · [v3 独立段契约](../../openspec/changes/modernize-player-and-browse-ux/specs/multipart-media-playback/spec.md#L130) | 仅在已核实的同一段、同一时轴上处理同步。分别验证独立和共享两种情况，共享时不覆盖其他段；未确认前保守保留。 |
| E · 在线“全部播放／随机播放”丢队列，代码路径确认 | 媒体库已经构建并传入队列，若第一项是已下载的普通单文件，起播入口转到本地下载播放器并直接返回，没有把队列传过去。第一项能播放，后续项目无法按原顺序接播。[库入口](../../lib/ui/library_screen.dart#L2689) · [缓存短路](../../lib/ui/media_playback_launcher.dart#L108) · [本地播放器](../../lib/ui/offline_playback_entry.dart#L59) | 在线选择全部或随机，首项已下载、第二项未下载时，播完首项仍能进入原队列第二项；显式仅播一个下载文件时维持单文件行为。 |
| M · 开启后台听剧后仍有第二个暂停入口，代码与锁定依赖确认 | 页面在后台音频开关开启时跳过暂停，但生产 `Video` 未覆盖 `media_kit_video 2.0.1` 的 `pauseUponEnteringBackgroundMode`。其默认值为 true，收到 `paused` 或 `detached` 时会直接暂停正在播放的引擎。哪种设备动作会发出该回调须由真机验证。[视频组件](../../lib/ui/widgets/configured_playback_video.dart#L30) · [页面生命周期](../../lib/ui/player_screen.dart#L1334) | 播放状态由同一套生命周期逻辑决定。后台听剧开启时锁屏仍有声，关闭时暂停，用户手动暂停后回前台仍暂停。 |

## 其他验收落差

- **D · 首页去重。** 重开应用后，若本机有根项 A 的 C → A 记录而服务端返回子项 C，首页只用进程内映射求逻辑根，可能同时显示 A 和 C。持久记录已保存 C 与 A 的关系。[货架合并](../../lib/ui/home_screen.dart#L205) · [持久关系](../../lib/playback/multipart_history.dart#L134)
- **L · 搜索顺序。** 搜索渲染把全部横版结果放到竖版之前，打乱同一媒体分区的服务端相关度顺序。加载下一页时，新单集也会插到已读电影前面。[结果渲染](../../lib/ui/search_screen.dart#L619)
- **1.3 · 已勾选的骨架屏仍漏了媒体库入口。** 首次从主导航进入媒体库，库列表未返回时仍是中央转圈。下钻网格采用骨架屏，两条路由需要分别核对。[一级媒体库加载](../../lib/ui/library_screen.dart#L174)
- **M · 固定睡眠定时。** 切段时提前捕获“准备好就播放”，后续异步配置期间若定时到点，启动仍可能写回旧播放意图。应在带可控延迟的路由测试中复核这条时序。[捕获播放意图](../../lib/ui/player_screen.dart#L567) · [起播时写回](../../lib/playback/playback_controller.dart#L416)
- **V5/N · 导入外挂副轨。** 导入 SRT 会先使它成为实际主轨。若再把它选为副轨，原生层在它与主轨相同的情况下写入 `secondary-sid=no`，仍返回成功，界面可能显示“副字幕已开启”。外挂双轨是按平台能力提供的增强，但用户所见状态必须准确。需用保留排版的 ASS 主轨和 SRT 副轨核对实际画面。[导入](../../lib/playback/playback_engine.dart#L1163) · [副轨设置](../../lib/playback/playback_engine.dart#L1122) · [界面状态](../../lib/ui/player_screen.dart#L619)

## 验证记录

- 本次重跑 OpenSpec 严格校验，通过。针对当前生产代码，在仓库外用现有测试接口和内存偏好存储运行三项 Flutter 用例。A/B/C 发现及物理选源、自选 C → A 的零点接段与按文件上报均通过。新增的本机断点用例先验证旧值为 2 分钟，随后断言期望 4 分钟，读回 null，复现失败。
- 核对 Sol 留存的全量日志和基线日志。当前 Windows 全量为 2093 项通过、3 项跳过、92 项失败。基线有 103 个失败用例名，包含当前全部 92 个失败名。这个结果能排除新增失败用例名，仍不能算全量通过或证明每一次失败原因完全相同。Sol 的定向回归日志为 93 项通过，静态分析日志通过，Android 调试 APK 存在。
- 按实施聊天和工作区记录，Android 13 模拟器用合成视频跑通自选 C → A、B 起播只接 C、显式单文件播完返回。画中画下 B 能到片尾并发起 C 的协商，之后模拟器进程退出，尚无 C 首帧证据。退出原因未定。[实施记录](../../openspec/changes/modernize-player-and-browse-ux/tasks.md#L146)
- 目标 Emby 上的跨设备断点回读、真实 STRM 直连与转码非零续播、Android/iPadOS 真机后台声音和字幕绘制、iPadOS 构建及核心 Stitch 场景仍缺验收证据。任务表勾选 7/33，未勾选项中包含已实施但证据不足的内容，不能据此计算代码完成百分比。[开放验收项](../../openspec/changes/modernize-player-and-browse-ux/tasks.md#L147)
