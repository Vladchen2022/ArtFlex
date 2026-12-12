# ArtFlex 工作区拆分与验收 · 2026-12-12

## 决策

把最容易影响画稿的操作拆成九个服务，分别管理状态、任务和取消。保留原来的菜单、工具调用方式、Metal 像素路径和工程格式。

复用了项目已有的文档生命周期、存档与恢复协调器、历史控制器、画布合成器和资源库写入队列。Swift 的弱引用、主线程隔离、任务取消和 Combine 已经能表达这些关系。没有引入第三方框架，也没有同时维护两套编辑器。取消任务不保证已经开始的计算能立即停下，因此在结果写回前还要检查它是否仍然属于当前请求。

**拆分并未彻底完成。** 主文件从 16,915 行变为 932 行。把同一个类型的所有扩展也算上，实际从 22,912 行变为 20,843 行，减少 2,069 行，约 9.0%。原先就有 9 个扩展，合计 5,997 行。这轮新增的 45 个扩展仍有 13,914 行，它们便于定位代码，仍能访问同一份工作区状态。

按 Git 中所有 Swift 和 Metal 源文件统计，排除 Tests 后从 114,158 行增至 114,489 行，增加 331 行。测试代码增加 253 行。新增的接口和保护逻辑计入总数。

## 实施顺序与代码变化

1. 分离每份画稿的保存、恢复和历史跳转，明确哪些操作可以延期、哪些必须拒绝。
2. 分离合成、导出、图案导入、缩略图和后台计算，限定旧结果的写回条件。
3. 按功能整理工作区入口，拆出快照、资源库、套索与笔尖草稿的状态。最后用真实画稿验证保存和重开，修正窄窗口中的对比界面。

### 九个服务如何分工

下列文件均位于 [Workspace](../Platform/macOS/App/Workspace/)。它们不直接引用 WorkspaceViewModel 或 AppBootstrap。文档和历史通过限定用途的协议弱引用编辑器。其余服务按需接收具体依赖、值和回调。

| 文件 | 持有的职责 | 防止的错误 |
|---|---|---|
| WorkspaceDocumentSession.swift | 每份文档的打开、保存、恢复、版本和文件占用 | 录像或恢复写入期间，后来的另存为被拒绝，不能清掉已排队的普通保存 |
| WorkspaceHistoryNavigator.swift | 撤销、重做、历史预览的起点和跳转任务 | 过期跳转不能继续改写当前历史位置 |
| WorkspaceComposites.swift | 按同一套图层与蒙版规则提交 Metal 合成 | 录制需要实时笔触时明确选择，避免把预览写进正式画稿 |
| WorkspaceRasterExport.swift | 导出设置、预览、尺寸检测与目标文件 | 选择路径期间画稿已变化，拒绝用过期结果覆盖目标 |
| WorkspacePatternImport.swift | 本次导入的选图、预览和擦除数据 | 关闭再打开后，前一次选图结果不能进入新窗口 |
| WorkspaceLayerThumbnails.swift | 缓存与失效版本 | 同一张纹理被修改后，迟到的旧缩略图不能覆盖它 |
| WorkspaceRasterJobs.swift | 七处区域计算共用任务归属和取消逻辑 | 旧选区计算完成后不能冲掉较新的生成器结果 |
| WorkspaceSnapshots.swift | 保存和对比互斥、快照列表、预览与对比槽 | 删除最后一张快照时清理对比任务，释放预览不计为改画 |
| WorkspaceLibraryPersistence.swift | 复用应用级资源库，按标签页应用起始画笔 | 打开多个标签页不重复载入整套资源 |

导出和图案导入界面直接观察各自的服务。工作区只需处理显示与关闭，以及真正影响画稿或资源库的变化。工作区仍统一发布画稿、场景和状态消息。

### 其他改动文件

- [工作区入口](../Platform/macOS/App/WorkspaceViewModel.swift)、[按功能整理的命令](../Platform/macOS/App/Workspace/Features/) 和 [编辑会话](../Platform/macOS/App/WorkspaceEditingSessions.swift) 负责协调各功能。SnapshotPreview.swift 校验像素布局，WorkspaceUncheckedBox.swift 集中已有的跨任务包装。
- [保存排队规则](../Core/Lifecycle/DeferredDocumentWrites.swift) 进入已有的 ArtFlexLifecycle 编译目标。[自动恢复](../Core/Application/RecoveryAutosaveCoordinator.swift) 移除原先三处等待标志。
- [选区几何](../Core/Selection/SelectionGestureGeometry.swift) 统一预览和提交的计算。[套索采样](../Core/Selection/LassoSamples.swift) 区分完整采样点、显示用轮廓和精确边界。[笔尖草稿](../Core/Tools/BrushTipDraft.swift) 区分清空蒙版与没有编辑。[资源合并](../Core/Application/WorkspaceLibraryMerge.swift) 区分应用资源与工程内容。
- [macOS 界面](../Platform/macOS/UI/) 修改 MainWindowView、SnapshotCompareGridView、RasterExportSheet、ExportPreviewPanel、PatternImportSheet。快照对比复用画布的宽度判断，空间不足时收起只读右栏，支持 Esc 退出。
- [Swift 测试](../Tests/ArtFlexTests/) 涉及 DeferredDocumentWritesTests、FileWorkflowSafetyTests、WorkspaceModuleTests、PatternLibraryStateTests 和 WorkspaceViewModelSafetyTests。

可用 `git diff --name-status 80dd1a9 c44336b` 查看全部 74 个源代码与测试文件的路径。

## 验证

在提交 c44336b 上运行完整测试，138 组共 1,261 项 Swift 测试通过，另有 5 项打包测试通过。

### 工作区寿命和操作结果

- `swift test` 覆盖新增 15 个测试，包括关闭画稿时仍被外部持有的九个服务。该用例保留未返回的保存窗口，确认工作区释放，模拟窗口随后选定路径，确认只回调一次失败且不创建文件。
- `python3 -m unittest discover -s Tests/Distribution -v` 用于检查打包流程。
- 在隔离的 macOS 验收版中画两笔，保存快照，再画第三笔，执行撤销、重做、保存和重新打开。重开后画稿有三笔，快照有两笔。切到空白标签页快照数为 0，切回已存画稿为 1。PNG 导出预览能打开和取消。
- 窄窗口曾经强制显示 560 点的右栏，遮住对比区和退出按钮。修改后在约 1,680、1,323 和 960 点宽的窗口检查，窄窗口右栏收起，取消按钮可见，Esc 退出后画稿仍显示已保存。
- **未通过界面验证的项目**为拖放快照到对比格。两次自动拖动后目标格仍为空。直接分配、移除和清理对比格的逻辑测试通过，尚不能判定是系统拖动未触发还是界面存在缺陷。

### 4K 同口径对照

基线 `80dd1a9` 和拆分版 `598913b` 分别构建后交替运行。后续 `8e9012d` 只改快照对比布局、快捷键及其测试，`c44336b` 只加生命周期测试。完整测试包括这两次提交，性能数字取自前面的拆分版。

使用已有 InteractiveWorkloadPerformanceTests，四个绘画图层、一个蒙版、稀疏存储。每轮分别跑 2,048 和 4,096 像素方形画布、8 位和 16 位，保存后重开检查图层数量和颜色标准。每组 19 次，第一次保存单列。每个版本共 10 轮，第 7 和第 8 轮所在时段有另一项测试构建，另补跑两轮后用无此干扰的 8 轮计算下表。每个版本每种位深的连续操作有 144 个样本，首次保存有 8 个。

| 4096 × 4096，毫秒 | 之前中位数 | 之后中位数 | 之前 P95 | 之后 P95 |
|---|---:|---:|---:|---:|
| 8 位连续保存 | 74.81 | 74.59 | 90.83 | 92.15 |
| 8 位撤销 | 1.039 | 1.001 | 1.445 | 1.541 |
| 8 位连续画笔采样 | 2.662 | 2.729 | 3.870 | 3.837 |
| 16 位连续保存 | 82.47 | 82.35 | 99.11 | 91.58 |
| 16 位撤销 | 1.154 | 1.107 | 1.821 | 1.609 |
| 16 位重做 | 1.002 | 0.965 | 1.494 | 1.540 |
| 16 位连续画笔采样 | 3.185 | 3.160 | 4.709 | 4.289 |

P95 表示约 95% 的样本在该时间内完成。连续保存的像素读取量中位数仍分别为 2 和 4 MiB。16 位首次保存中位数从 464.00 增至 483.83 毫秒。若包含全部 10 轮，则为 472.36 和 476.92 毫秒。首次保存样本少，无法判定差异是否稳定。连续保存总体接近，不能据此宣称全面提速或完全没有回归。

[完整统计表](Measurements/WORKSPACE_REFACTOR_20261212.tsv) 同时保留 8 轮和全部 10 轮的结果。isolated 和 all 两组有重复样本，不可相加。按每轮 sample 等于 0 的记录统计首次保存，其余记录合并计算中位数，P95 取升序第 ⌈0.95 × 样本数⌉ 个值。

在两个版本各自的源码目录中构建一次，随后交替执行第二条命令即可复测。

```sh
swift test -c release -Xswiftc -DDEBUG --filter InteractiveWorkloadPerformanceTests
ARTFLEX_RUN_WORKLOAD_BENCHMARK=1 ARTFLEX_WORKLOAD_SAMPLES=19 ARTFLEX_FORCE_DENSE_SELECTION=0 \
  swift test -c release --skip-build --filter InteractiveWorkloadPerformanceTests
```

## 剩余风险与回退

- 45 个新增扩展属于同一个类型。渐变、变形、体块编辑和笔触仍有跨功能访问。部分原本文件私有的成员为了跨文件使用改为模块内可见，其中包括 bootstrap。核心画稿、场景和状态的写入仍是 private(set)。九个服务在同一应用目标中，依赖方向主要靠类型接口和测试维护。
- 后续重点应是把一次笔触或变形从开始、预览、提交到取消的状态交给同一个对象。验收时检查取消后不留历史、切换画稿不串状态、预览与落笔像素一致。单纯把扩展拆得更小不会消除这些依赖。
- 改前标签为 `backup/before-workspace-split-20261212`，指向 `80dd1a9`。另有 `backup/before-workspace-split-20261212-dirty` 保存开始时未提交的 HANDOFF.md，原文件保留在工作区。已验证本机完整备份包 `.build/session-split-20261212/before.bundle`，清理构建目录会移除此包，Git 标签仍保留。
- 如需撤销本轮代码，可在干净分支上核对 `git log --oneline 80dd1a9..c44336b` 的 11 个提交，再执行 `git revert --no-commit 80dd1a9..c44336b`，检查差异、测试后提交。无需强制重置已有分支。
- 此次只在本地提交并运行隔离验收版。没有替换应用程序目录中的正式版，也没有推送远端。
