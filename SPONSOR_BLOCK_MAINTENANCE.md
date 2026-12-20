# PiliPlus 端侧空降助手维护手册

遇到“广告识别过，重开却没跳”时，先确认播放器是不是同一个 BV 和 CID，再分清三件事：面板里有什么、数据库保存了什么、这套模型是否已经扫完整片。这三个状态可以不同。

## 先按现象找入口

| 现象 | 先查哪里 | 判断依据 |
| --- | --- | --- |
| 只想使用已导入的标记 | 空降助手 → 识别模型 → 关闭 AI 识别 | 总开关保持开启。不会为识别创建音轨旁路、加载 ORT 或重扫。已有正式标记仍按分类规则生效，部分识别不参与跳过。|
| 开头/片尾提示音频不完整 | `sb_audio_fetcher.dart` → `SbPcmTimeline.kt` → `sb_audio_timeline.dart` | 对照 SIDX、媒体时间、输出 PTS、有效覆盖。不要直接拿视频时长减 PCM 长度。|
| 拖动后仍在分析旧位置 | `sb_scan_scheduler.dart`、`_SbScanJob.seek / _scan` | 看窗口范围，不看累计秒数。只取消过时的分片，不能关掉播放器共用连接。|
| 扫描中途退出后重算 | `sb_scan_journal.dart`、`_SbScanJob._prepareCache / _refill` | 已评估区间不是驻留特征。接缝和缺页需要重读，只有完成键才能免整片重扫。|
| 导入后标记复活或手动编辑丢失 | `sb_archive_codec.dart`、`sb_database.dart` | 看来源、UUID、导出时的有效性和实际提交数量。不要把显示顺序当成覆盖顺序。|
| 更新失败、版本显示错误 | `sb_model_manager.dart`、`sb_lite_store.dart`、`sb_custom_store.dart` | 区分当前在跑的版本与下一任务所选版本。先保留已知可用目录，再排查版本标记和模型角色。|

Dart 服务位于 `lib/services/sponsor_block/`，界面与播放器适配位于 `lib/pages/sponsor_block/`。Android 通道位于 `android/app/src/main/kotlin/com/example/piliplus/`。

## 哪个模块负责什么

- **会话与设备**：`SbAiEngine.startStreamingAnalysis` 是启动入口，负责校验、取消旧任务、绑定 owner、转交任务和异常收尾。模型常驻和 ORT 会话仅由引擎管理。不要再在入口里嵌套新的调度循环。
- **单次识别**：`sb_scan_job.dart` 中的 `_SbScanJob` 持有本次策略、游标、失败计数、临时限速和待处理集合。准备模型、计划、读取、增量预测、最终合并分别走 `_bindModel`、`_prepareCache`、`_readNext`、`_predict`、`_finish`。改任务节奏从这里开始。
- **播放与标记**：`BlockMixin` 负责页面生命周期、查询、暂停、跳过和人工操作。增量写入、重扫预览和失败恢复集中在 `scan_updates.dart`。该模块与页面共享同一把写入锁，不能绕开它在 UI 回调里直接写库。
- **事务**：`SbDatabase` 管理连接、迁移、标记与统计。`SbScanJournal` 只用调用方交给它的连接或事务，负责策略元信息、范围和完成记录。不要在事务内部重新打开连接。
- **模型管理**：弹窗 `model_dialog.dart` 仅负责选择和确认，`SbModelManager` 持有安装任务及状态，`SbCustomStore` 管理单槽迁移，`SbLiteStore` 维护内置更新及回退。安装先暂存、验证，再在发布锁内切换；网络和耗时验证不长期持有发布锁。只读查更不会激活任何版本。

## 一次扫描的关键约束

1. BV/CID、播放器 owner、任务代次、窗口取消令牌是不同的作用域。切 P 清旧媒体状态，保留本页手动暂停；离页清本次暂停。仅本地数据库是持久选择，不是暂停。
2. 智能档按**播放点前方连续覆盖秒数**决定：≤45 回全速，≥75 进均衡，≥210 进省电，省电在 ≤150 时退回均衡。未闭合前沿只延缓降速，拖动重置。超前上限另有回差，10 分钟上限需回落至 9 分钟以下才补扫。
3. 视频始终用原始绝对坐标。SIDX 标明音轨范围，tfdt 结合单位速率编辑列表对齐到呈现时间。整轨首尾差限为 2 秒与片长 5% 的较小值。只有真实首尾允许最多 120 ms 裁剪；内部只留 2 ms 时间戳舍入余量。Android 根据每个非空输出缓冲的真实帧数和采样率记录连续段。仅余量缺失可以接受，核心断裂不能拼接。下文列出定位方法。
4. 特征率 4 Hz，单页 30 秒，最多常驻 60 页。两组浮点载荷约 14.28 MiB，不是整个进程的内存上限。固定 Head 窗口 20 分钟、步长 15 分钟，保留紧凑输出；末窗按有效终点对齐。重取时保留分数边界的原写入者。大跨度乱序拖动增加额外读取，不能用静音填充换取命中率。
5. 跨会话恢复只复用同一模型和策略的已评估范围。开放接缝保留 120 秒上下文，重新验证真实轨首和轨尾。强制重扫不能在启动时清除旧结果或旧完成键；中断则还原旧视图。成功且允许保存后在同一事务替换 AI 行与完成键，显式重扫真零命中可清除旧 AI。关闭自动保存时，新命中先预览，点保存再替换。

### 怎样核对片头和片尾

- 先看 `SbAudioStreamFetcher.buildPlans`。解码含首片（`startsAtTrackHead`）与负责首段核心（`isFirst`）是两件事。第二个计划也可能把片头当成前置余量；只能前者放行负预卷，只有后者能放宽核心边界并提交轨首。最后不足 5 秒的孤立尾片并入前片。模型子块另算：带真实上下文后超过 620 帧就分开，不能截尾当作已覆盖。
- `tfdt` 是媒体时钟，编辑列表只应用一次。无符号 SIDX 起点为 0 时允许可解释的负预卷。提取器可能给媒体时间、呈现时间或把本片归零；先匹配原点，首片跳包且两种解释都落在容差内时取离原点最近的前向候选。它是消歧规则，不能替代真机对照。
- `SbPcmTimeline.input` 记原始首包时间；入队统一平移，输出还原。先按源采样时钟拒绝大于 2 ms 的回卷，再由 Dart 校验整张重采样偏移及时间表，只截取能独立覆盖必达区间的唯一连续段。复现至少记下 SIDX 范围、tfdt、编辑偏移、首个输入 PTS、输出 runs 和核心边界。

## 数据、阈值和备份

SQLite 保留 `user_version=2`，老库按需补列。修改 schema 时同时测老 v2 和曾使用 v3 的升级路径。

| 来源 | 语义 |
| --- | --- |
| 0 | 社区或普通导入标记 |
| 1 | 已保存的正式识别结果；模型升级不自动撤销 |
| 2 | 手动添加或改类，UUID 可以仍以 ai- 开头 |
| 3 | 仅本次预览，不写入备份 |
| 4 | 部分识别，必须匹配完整 scanProfile，不能阻挡续扫 |

同 UUID 冲突优先级为 **2 > 1 > 0 > 4**。正式行按两位小数阈值键判断是否生效；完成键、部分结果和已评估范围还绑定真实模型及解码规则。阈值不变不写入。修改前先为历史无键正式行补原值；切回可恢复尚未替换的旧行。

个人 ZIP 使用 `piliplus-sponsorblock-hybrid-v2`。正式行通过 `piliplus_ai_state` 明示有效或停用，停用项保留原阈值。SQLite 快照通过 `sb_policy_meta.active_policy_key` 判断导出时状态。有效行在接收端按当前阈值采信；停用行不能覆盖本地同 UUID 的有效行，计为跳过。UUID 为单列主键，不提供历史多版本。旧包、没有元信息的快照和普通外部 CSV 沿用主动导入采信规则。分享不含停用正式项、部分结果和扫描历史。

## 如何维护模型

### 更换 APK 轻量模型

当前为 [SponsorSkipperNet v1.6.0](https://github.com/std-microblock/SponsorSkipperNet/releases/tag/v1.6.0) 的 v1.6。更新时取官方独立模型 ZIP，对照上游发布摘要，核对 `assets/models/` 中的 Encoder、Head、CMVN 和元数据。以元数据的 `model_version` 为准，不以文件大小判断权重相同。保留 16 kHz 单声道、512 维隐藏层、8 维声学特征、3 维位置、4 Hz 与类别顺序。用 `SbModelProbe.kt` 分角色试跑并验证错配会被拒绝。

### 只更新轻量模型，不升级 APK

只有用户点击“识别模型 → 内置模型 → ••• → 检查模型更新”时才读清单。检查状态随弹窗关闭丢弃。确认下载后回设置主页查看进度或取消。下载、安装、恢复都不改变所选档位。发布端在自有仓库的独立 `model-updates` 分支根目录维护 `stable.json`。无更新可设置为 `{"schema":1,"revision":0}`。

1. 选择从未用过且递增的正整数 revision。发布 `sponsor-model-lite-<revision>` 标签，资产名 `lite-model.zip`。包内包含 `sensevoice_encoder.onnx`、`sponsor_head.onnx`、`sensevoice_cmvn.json`，可含 `sponsor_head_meta.json`。
2. 验证资产可下载，记录实际字节数与 SHA-256。清单包含 `schema:1`、`tier:"lite"`、`protocol:1`、`revision`、`archiveBytes`、`sha256`，最后更新清单。不要在同一 revision 下替换内容。
3. 当前热更客户端依赖 HTTPS 默认信任根，逐跳限定域名并验证包摘要。没有固定 GitHub 证书或独立清单签名。若需防范受信任 CA 或分发端篡改，优先单独设计离线签名的版本清单，不复用 APK 签名私钥。
4. 新版首次真实 Head 通过后才确认为可用版。确认和故障回调都要核对完整键（revision 和包摘要），不能只看序号。失败按当前轻量 → 上一已验证版 → APK 版回退。取消、网络中断不应判坏。回退后检查下一次启动使用的实际键，尤其是零命中视频。

### 自定义包与旧 Full 升级

点“识别模型”打开三行弹窗。点行或选择框切换，点横向三点（•••）展开菜单，不切档。仅数据库时也可管理模型。点“待导入”可粘贴链接或直接选择本地 ZIP；系统只保留一个自定义模型。替换、删除、恢复内置版本需要二次确认。删除当前自定义模型回到内置，删除未选中包不改档位。替换使用中的包保留选择，现有任务继续使用已绑定的会话和版本，下一次使用新 ID。

链接安装后，点设置底部“音频识别模型”复制当前实际使用的原地址。链接可能含临时参数，请勿放进日志。无原地址时不跳网页。通过“••• → 导出模型”从本地白名单文件生成 ZIP；Android 用系统文档选择器流式写出。回导创建新 ID，不恢复原链接。需要 [v1-full 教师模型](https://github.com/std-microblock/SponsorSkipperNet/releases/tag/v1.4.0) 时也用此通道，不再提供独立下载入口。

| 旧安装 | 升级行为 |
| --- | --- |
| 只有完整的 `v1_full` | 离线移入 `custom`。选中 1 改为 3；0 内置与 2 仅数据库不变。旧包带 `custom.id` 则保留原 ID 和可信链接；无 ID 的官方包本地分配身份，缺元数据时显示 v1-full，不推断下载链接。 |
| `custom` 与 `v1_full` 并存 | 两份均保留。“处理旧完整模型”可先导出任一份，再明确替换或移除。仍选 1 时三行不勾，入口标注“当前”。切走不删除旧包；运行故障回内置，不动独立自定义。 |
| 只有 `v1_full_previous` | 选 1 时优先恢复完整前版；否则无法区分中断与旧版删除残留，保留待处理，不自动装回。 |
| 中断或缺件 | 先检查正式目录和 `custom_rollback`，从未发布的 staging 不参与恢复。缺件目录隔离。无可用来源的旧选择回内置，不联网。 |

排查时先保留原目录和偏好。不要重排 0/1/2/3。迁移在发布锁中执行，`migrated-from-full` 记录来源，`migrate-selection` 跨目录重命名续写旧选择，`legacy-pending` 防止删除独立自定义时擅自迁入另一份。确认移除前先处理旧回退路径。恢复旧设置后也需核对模型身份，不能把任意自定义包当成旧 Full。正式标记仍按阈值判定。

## 修改后的最小验证

在已有项目环境中使用 PowerShell 7，Flutter 3.50.3、JDK 21、Gradle 9.5.0。按项目既有方式准备依赖和生成文件后执行：

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$tests = Get-ChildItem -LiteralPath test/utils -Filter 'sb_*_test.dart' | ForEach-Object FullName
flutter analyze
flutter test --no-pub @tests
Push-Location android
try { gradle :app:testReleaseUnitTest --no-daemon '-Pandroid.onlyEnableUnitTestForTheTestedBuildType=false' } finally { Pop-Location }
```

AGP 9 默认只为受测构建类型（本项目为 debug）创建单测任务。上面的参数仅为这次调用开启 release 单测；复现 PR 的 DEV 构建时再加 `-Pdev=1`。

真机优先测：44.1/48 kHz 与 Hi-Res 分片首尾、开头广告、多 P 切换、拖动时暂停、仅数据库模式不加载模型、下载坏包与恢复、断网导出自定义 ZIP 再导入。发现回归时记录 BV/CID、播放点、轨道、模式、版本、实际扫描范围和操作顺序，不记录私有下载地址。

**发布边界**：功能分支普通推送会触发 Android 工作流。代码审查、允许推送、允许发版是三个不同决定；不要用推送代替本地测试。
