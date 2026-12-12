# ArtFlex 20261212.66 改造与验收记录

## 结论

三项独立操作的中位耗时缩短到原来的百分之一以下。1,024 层批量移组约快 1,165 倍，整理 1,024 级父子关系约快 623 倍，4K 16 位无蒙版图层生成小缩略图约快 107 倍。它们分别测量图层数据处理和预览生成，整套软件没有提速 100 倍。

四层加一张蒙版的 4K 16 位工程，首次保存中位数从 580 毫秒降到 395 毫秒，首次从显存取回的像素从 528 MiB 降到 148 MiB。平时小范围画一笔再保存，旧版已实现局部读回，两版在这组测试中都只读了 4 MiB。连续保存和撤销的变化小得多，有些场景变慢了。

统计 Git 跟踪的 Swift 和 Metal 文件，排除 Tests，代码从 116,972 行降到 114,158 行，净减 2,814 行（2.41%）。移到新文件的内容已计入。单独统计测试，净增 438 行。继续强行删除 55,672 行才能到原来的一半，目前没有证据表明这些代码可以在保留功能的条件下直接删除。

## 画稿安全和使用体验

| 场景 | 旧行为 | 当前行为和验证 |
| --- | --- | --- |
| 同一底稿分出两个方案，各改一次 | 编辑次数相同，自动恢复可能复用另一个方案的像素 | 按分块核对改动身份。测试把两个方案的笔触画在不同块，验证旧笔触消失、新笔触保留。 |
| 删除蒙版再在原层重建 | 可能沿用原蒙版的保存记录 | 纹理创建时分配独立身份。用黑色旧蒙版和白色新蒙版复测保存和重开。 |
| 恢复副本中的文件被原地改坏 | 硬链接会把同一损坏带到其他代 | 先克隆或复制，再校验目标。测试用文件句柄截断旧代文件，当代仍可完整打开。 |
| 相同内容反复出现在分块清单中 | 重复压缩、解压和拷贝 | 同次写入中按内容去重，打开时只保留上一次解码的块，零块可跳过拷贝。拒绝相同摘要却声明不同长度的记录。 |
| 只改边角、跨块或恢复空白 | 首存、整层失效时连未分配的区域都要读回 | 按 Metal 实际映射判断。只要块内有一处已映射就读完整块。8 位和 16 位都与完整像素快照比对。 |
| 多级剪贴中底层隐藏 | 吸管和画布的结果可能不同，合并还会移除看不见的笔触 | 渲染、吸管、填充参考和可见层合并共用可见层列表。只剩一层实际可见时，合并不新增撤销记录。 |
| 折叠组或拖到图层列表底部 | 折叠的子项会重新出现在末尾，末端插入位置可能差一层 | 折叠时保留归属，逐个测试列表所有插入间隙，包括末端。 |
| 文件有循环父级、无效父级、重复标识 | 可能拆散有效子树，重复标识可能触发构造字典的前置条件 | 遍历带已访问标识，修复时只切断出错关系，导入重复标识返回可处理错误。 |
| 从其他方案导入组 | 未选中原活动层时可能把组当作可绘画层 | 优先选中导入的原活动层，再找可画的层。只导入空组时保持目标活动层。 |
| 同一图层请求不同大小的预览 | 缓存仅按图层命中，可能返回旧尺寸 | 同时比对输出宽高。拒绝无效尺寸，避免除零。 |

旧合并测试曾要求把不参与显示的剪贴层合掉。现在分别测试向下合并与合并可见层，核对画面、隐藏层原始像素、剪贴关系和撤销。这里有一处有意的产品行为变化，隐藏底层保护的剪贴内容会留下。

## 设计取舍

- **图层**　[临时索引](../Core/Layer/LayerHierarchy.swift)只在当前文档快照中有效。移动一批层时，从目标组向上查一次即可发现循环。层级修复、选择依赖和面板展开均使用迭代遍历，不用递归调用栈。没有向文档添加第二套需要同步的树。
- **文件**　[正式工程](../Infrastructure/FileFormat/TiledProjectArchive.swift)和[自动恢复](../Infrastructure/FileFormat/IncrementalRecoveryArchive.swift)复用[分块编码](../Infrastructure/FileFormat/ProjectTileEncoder.swift)、已有网格和压缩校验。保留原有 SQLite 工程、旧版读取和临时文件替换流程。旧恢复清单没有编辑标识时，第一次重新捕获全部所需内容。无文件克隆支持时退回普通复制，可能花更多磁盘空间。
- **绘画**　沿用原像素格式和预乘透明度规则。只有确认未映射的稀疏区域才按零处理，依据为 [Apple 的稀疏纹理说明](https://developer.apple.com/documentation/metal/reading-and-writing-to-sparse-textures)。密集纹理和不匹配的冻结资源保留正常读回。此优化不会让照片铺满的每一层都自动变小。
- **预览**　[图层缩略图](../Rendering/Canvas/LayerThumbnailRenderer.swift)沿用旧版按整数坐标取点的算法。系统双线性缩放会混合邻近像素，无法逐点复现该规则。GPU 直接输出 40 × 40 × 8 = 12,800 字节的线性半精度结果，再由原颜色转换生成面板图片。异常时保留完整读回后缩小的路径。带蒙版的图层仍需先合成，未把无蒙版测试结果套用到该场景。
- **界面**　保留顶部、左右侧栏、画布和简易模式布局。颜色、导航器、笔尖编辑和长按拖动各自独立。移除无调用入口的旧组合笔刷页面、旧预览和 CPU 涂抹代码，保留 Metal 涂抹、当前组合笔刷编辑器及旧工程解码。右侧检查器主文件从 8,462 行到 6,090 行，工作区主文件从 17,280 行到 16,915 行。

### 连续保存的追加检查

第一版候选构建中，4K 16 位连续保存的中位数从 70.62 ms 到 71.68 ms，P95 从 83.90 ms 到 109.07 ms。慢样本集中在前面几轮，仅凭这组结果无法判定原因。检查发现打包结束后相同的工程信息会重复加载，而且已有扁平归档仍会再写一份临时文件。第二版把预算和文件内容校验合并为一次读取，逐块比较数据库中的字节和已生成的归档，再解包核验。文档打开前仍可只检查预算。新增损坏资源断言，确保实际校验会拒绝损坏的像素。没有关闭文件同步、版本备份或校验。

## 同机测量

机器为 Apple M4 Max，macOS 27.3，Swift 6.4。基线取 Git 提交 `3ea7045`，与已安装 .65 的 `8f20c74` 产品代码一致。最终候选取 `2b076d8`。性能构建与正式源码有一处等效写法差别，小画布旧格式校验的返回值在正式版显式用 `_ =` 忽略，计时用例走大画布分块格式。对两边使用完全相同的三个测试文件。以下是开启测试钩子的 Release 优化构建，各项计时单独运行。图层和文件测试按旧、新、新、旧运行。连续绘画在此基础上再运行新、旧、旧、新和旧、新、新、旧两个循环。端到端交互测试的保存完成状态每 10 毫秒轮询一次，小于这一量级的差别要谨慎解读。样本来自一台机器，不能外推到所有设备。

### 图层与文件操作

时间单位为毫秒。每轮排除第一次预热，图层及文件各 12 个样本，缩略图 14 个样本。P95 表示约 95% 的样本不超过此值，小样本下接近最慢的一次。

| 操作 | 旧版中位数 | 新版中位数 | 旧版 P95 | 新版 P95 |
| --- | ---: | ---: | ---: | ---: |
| 1,024 层批量移组 | 155.1178 | 0.1332 | 164.2084 | 0.1878 |
| 整理 1,024 级父子关系 | 65.4966 | 0.1052 | 69.0999 | 0.1576 |
| 导入 1,024 层时计算依赖 | 0.9132 | 0.3160 | 1.0340 | 0.4069 |
| 4K 16 位完整图层生成 40 × 40 缩略图 | 16.7764 | 0.1567 | 19.8697 | 0.2951 |
| 两层稀疏 4K 16 位保存到新文件 | 161.6861 | 46.8122 | 168.9373 | 50.2860 |
| 重开该文件 | 181.9741 | 17.2268 | 188.1412 | 25.5614 |

图层测试只计算文档数据，不含界面刷新。稀疏工程在四块交界画 2 × 2 像素，每次保存后重开并逐字节比较两层数据。该用例的像素读回从 256 MiB 降到 8 MiB。缩略图用八个不同的图层标识读取相同的白色内容，排除缓存命中。另用不规则颜色、透明度和非整数缩放验证 8 位和 16 位缩略图取点。

### 连续绘画、保存、撤销

每轮测试 2K 和 4K 两种尺寸及两种精度。每个组合 19 次，在四个绘画层及一个蒙版上绘制、撤销、重做、选区填充、保存并在最后重开。4K 指 4096 × 4096。首存单列，各 6 次，后续每项各 108 次。时间单位为毫秒。

| 操作 | 旧版中位数 | 新版中位数 | 旧版 P95 | 新版 P95 |
| --- | ---: | ---: | ---: | ---: |
| 4K 8 位 连续保存 | 72.599 | 70.438 | 111.888 | 120.443 |
| 4K 8 位 撤销 | 0.844 | 0.867 | 1.161 | 1.312 |
| 4K 8 位 重做 | 0.790 | 0.784 | 1.069 | 1.178 |
| 4K 8 位 笔画 | 2.275 | 2.250 | 3.331 | 3.202 |
| 4K 8 位 选区填充 | 1.460 | 1.429 | 1.984 | 1.976 |
| 4K 16 位 连续保存 | 82.000 | 77.097 | 126.904 | 120.712 |
| 4K 16 位 撤销 | 0.973 | 0.959 | 1.359 | 1.546 |
| 4K 16 位 重做 | 0.898 | 0.911 | 1.221 | 1.223 |
| 4K 16 位 笔画 | 2.543 | 2.573 | 3.265 | 3.532 |
| 4K 16 位 选区填充 | 1.677 | 1.692 | 2.149 | 2.376 |
| 2K 8 位 连续保存 | 66.639 | 66.708 | 98.312 | 91.900 |
| 2K 8 位 撤销 | 0.837 | 0.850 | 1.190 | 1.101 |
| 2K 8 位 重做 | 0.779 | 0.789 | 1.091 | 1.059 |
| 2K 8 位 笔画 | 2.139 | 2.124 | 2.780 | 2.891 |
| 2K 8 位 选区填充 | 1.442 | 1.419 | 1.946 | 1.828 |
| 2K 16 位 连续保存 | 71.767 | 74.690 | 89.567 | 99.144 |
| 2K 16 位 撤销 | 0.957 | 0.986 | 1.297 | 1.401 |
| 2K 16 位 重做 | 0.920 | 0.913 | 1.157 | 1.296 |
| 2K 16 位 笔画 | 2.466 | 2.335 | 3.211 | 3.157 |
| 2K 16 位 选区填充 | 1.672 | 1.675 | 2.204 | 2.183 |

首存各 6 个样本，以下列中位耗时。表中读回量只统计图层与蒙版像素，文件实际写入还包含缩略图、元数据和压缩数据。

| 画布 | 旧版首存 ms | 新版首存 ms | 旧版首存读回 MiB | 新版首存读回 MiB | 新版后续读回 MiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4K 8 位 | 473.73 | 351.51 | 272 | 82 | 2 |
| 4K 16 位 | 580.14 | 395.20 | 528 | 148 | 4 |
| 2K 8 位 | 643.07 | 596.70 | 68 | 22 | 2 |
| 2K 16 位 | 387.85 | 340.92 | 132 | 40 | 4 |

4K 8 位连续保存的 P95 增加了 8.56 毫秒，2K 16 位连续保存的中位数增加了 2.92 毫秒。4K 16 位的笔画、重做和填充中位数分别增加了 0.030、0.013 和 0.015 毫秒。六轮中，4K 16 位撤销中位数三轮向上、三轮向下。两版都没有为撤销克隆整层，历史记录占用中位数都为 324,360 字节。不能据此断言所有场景都变快。

### 更长的连续绘画复测

首轮 108 个样本里，4K 16 位撤销中位数基本持平，P95 增加 0.187 毫秒。为判断慢样本是否反复出现，保持同一测试程序和同一台机器，每轮增加到 51 次，按新旧旧新、旧新新旧各跑一轮。排除每轮首存后，每种画布和版本各有 200 个样本。下面单列这次复测，单位为毫秒。

| 操作 | 旧版中位数 | 新版中位数 | 旧版 P95 | 新版 P95 |
| --- | ---: | ---: | ---: | ---: |
| 4K 16 位 撤销 | 1.416 | 1.413 | 2.781 | 1.997 |
| 4K 16 位 连续保存 | 88.115 | 81.319 | 199.462 | 176.263 |
| 4K 8 位 撤销 | 1.282 | 1.203 | 2.682 | 1.918 |
| 4K 8 位 连续保存 | 82.192 | 76.442 | 205.256 | 186.538 |
| 2K 16 位 撤销 | 1.377 | 1.421 | 2.137 | 2.688 |
| 2K 16 位 连续保存 | 79.093 | 80.517 | 157.850 | 191.393 |
| 2K 8 位 撤销 | 1.199 | 1.247 | 1.790 | 2.202 |
| 2K 8 位 连续保存 | 72.653 | 74.017 | 128.914 | 125.292 |

加长复测中，4K 两种精度的连续保存中位数、P95 都下降了。4K 16 位撤销的 P95 这次下降 0.785 毫秒，两个测试长度方向相反，不能认定慢样本已稳定改善。4K 16 位的进程峰值内存中位数从约 635 MiB 降至 372 MiB。

两组测试里 2K 16 位的连续保存中位数都增加了，分别多 2.92 和 1.42 毫秒。长测 P95 增加 33.54 毫秒，单看写入阶段的 P95 也从 127.65 增至 153.60 毫秒。两个阶段的 P95 可能来自不同样本，不能直接相减推断原因。2K 两种精度的撤销中位数也增加了约 0.04 至 0.05 毫秒。后续需要在单独运行 2K 画布时分开计量备份、SQLite 提交、磁盘同步和元数据校验。当前测试总是先运行 2K 再运行 4K，无法排除启动开销与机器负载的影响。

[两轮测量统计表](Measurements/REBUILD_20261212.tsv)保留每项样本数、中位数及 P95。时间以毫秒计，容量以字节计。进程峰值内存为进程创建以来的最高值，包含同轮先前画布的影响。表中 scale 的 read 是像素读回量，其余 scale 项是耗时。

## 检查方法和证据

[完整应用测试记录](../.build/rebuild-20261212/recheck.log) · [发行测试](../.build/rebuild-20261212/distribution-final.log) · [文档测试](../Tests/ArtFlexTests/DocumentScaleBenchmarkTests.swift) · [缩略图测试](../Tests/ArtFlexTests/LayerThumbnailPerformanceTests.swift) · [交互测试](../Tests/ArtFlexTests/InteractiveWorkloadPerformanceTests.swift)

1. 完整 `swift test` 通过 136 个套件、1,246 个测试。性能用例需要主动设置环境变量，下面另行执行。
2. `python3 -m unittest discover -s Tests/Distribution -v` 通过 5 项，`git diff --check` 通过。
3. 复现时在两个独立目录分别展开上述提交，把新版的两个新增计时文件也复制到旧版的 Tests/ArtFlexTests 目录。三个测试文件已逐字节比对。每次只运行一个计时套件。

```sh
swift test -c release -Xswiftc -DDEBUG --filter DocumentScaleBenchmarkTests
ARTFLEX_DOCUMENT_BENCH=1 swift test -c release --skip-build --filter DocumentScaleBenchmarkTests
ARTFLEX_DOCUMENT_BENCH=1 swift test -c release --skip-build --filter LayerThumbnailPerformanceTests
ARTFLEX_RUN_WORKLOAD_BENCHMARK=1 ARTFLEX_WORKLOAD_SAMPLES=19 ARTFLEX_FORCE_DENSE_SELECTION=0 swift test -c release --skip-build --filter InteractiveWorkloadPerformanceTests
```

### 实际画稿与安装

- 候选版使用单独的应用标识和数据目录。通过界面打开 .65 的 4096 × 2160、16 位双层[验收稿副本](../.build/rebuild-20261212/acceptance/4K16位重构验收.artflex)，续画后撤销回到“已保存”，重做回到“有未保存内容”。保存后检查磁盘上的 SQLite 完整性、清单和分块摘要，解压重组两层。背景逐字节一致，80 块中只有绘画层的 4 块像素改变。原始文件摘要保持不变。[首次核对](../.build/rebuild-20261212/ui-pixels.json)
- 真实界面第一次保存时，“检查工程”持续超过 10 秒，之后保存成功。采样时进程已回到等待事件状态，未捕捉到停顿原因。在同一文档撤掉新笔迹后保存、重做再保存、打开另一份 .65 原稿副本后画一笔再保存，三次均在下一次界面读取时显示已保存。暂时无法复现，不能认定已修复。自动测试的毫秒数据不代表这次实际等待。
- 在图层面板建组并加入子层，折叠只见原来的图层 2 和背景，展开后图层 4 出现一次。撤销建层和建组回到已保存状态。关闭后从磁盘重开，两层仍能编辑。[再次核对](../.build/rebuild-20261212/ui-reopened.json)的两个图层摘要与第一次相同。旧正式版 .65 也成功打开了这份新画稿。另一个副本同样通过[分块检查](../.build/rebuild-20261212/second-ui-pixels.json)。
- 安装前核验编译产物与源文件指纹、版本、资源和签名。安装工具在替换前备份并逐字节验证旧版，随后原子交换应用包。安装后核对签名、清单及可执行文件与待发布应用一致。正式版“关于 ArtFlex”显示版本 20261212.66、代码版本 2b076d84829d、运行位置 /Applications/ArtFlex.app。正式版再次打开上述画稿，显示已保存，图层 2 和背景仍在，原有笔刷库显示 19 项。[安装验证](../.build/rebuild-20261212/Ship/installed.json)
- 要恢复旧版应用，先保存并退出 ArtFlex，从仓库根目录运行 `python3 Platform/macOS/Distribution/release.py rollback .build/install-backups/20261212-202243-688515-ArtFlex.json`。请保留[回退记录](../.build/install-backups/20261212-202243-688515-ArtFlex.json)和同目录的 .app 备份。它们在清理 .build 时会一并删除。

## 回退与改动文件

修改前已建立两个本地标签。`backup/artflex-before-rebuild-20261212` 对应 `3ea7045`。`backup/artflex-workspace-20261212` 对应 `20587d7`，包含原本未提交的 HANDOFF.md。该文件保持原样，未混入任何提交。[完整 Git 离线包](../.build/rebuild-20261212/before.bundle)已通过校验，位于构建目录，清理构建目录会删除离线包，Git 标签仍保留。

| 提交 | 范围 |
| --- | --- |
| `6056476` | 图层索引、选择、可见性与回归测试 |
| `b79c7a7` | 保存、恢复、分块身份与损坏隔离 |
| `607982b` | 删除无调用入口的实现，整理检查器 |
| `23a1f3d` | 缩略图小范围读回、尺寸缓存、构建号和测试 |
| `2b076d8` | 统一归档校验，省去重复的元数据临时文件，覆盖失败时的 SQLite 参数释放 |

查看全部 43 个代码、测试与构建文件可运行 `git diff --name-status 3ea7045 2b076d8`。要回到旧代码且保留新提交，可在工作区无其他未保存改动时从旧标签创建独立分支。已提交的五组改动也可按从新到旧的顺序撤销。没有向远端推送。

<details>
<summary>全部改动文件，A 新增、M 修改、D 删除</summary>

```text
M	Core/Application/CanvasCompositeInputPlan.swift
M	Core/Application/LayerChangeJournal.swift
M	Core/Application/PersistenceController.swift
M	Core/Document/ArtDocument.swift
A	Core/Layer/LayerHierarchy.swift
M	Core/Layer/LayerSubsetImport.swift
M	Infrastructure/FileFormat/IncrementalRecoveryArchive.swift
M	Infrastructure/FileFormat/ProjectArchiveV2.swift
M	Infrastructure/FileFormat/ProjectTileDatabase.swift
A	Infrastructure/FileFormat/ProjectTileEncoder.swift
M	Infrastructure/FileFormat/TiledProjectArchive.swift
M	Platform/macOS/App/AppBootstrap.swift
M	Platform/macOS/App/WorkspaceViewModel.swift
M	Platform/macOS/Canvas/MetalCanvasHost.swift
M	Platform/macOS/Distribution/Info.plist
M	Platform/macOS/UI/BlockReferenceOverlay.swift
A	Platform/macOS/UI/BrushTipEditorViews.swift
M	Platform/macOS/UI/CanvasContainerView.swift
A	Platform/macOS/UI/ColorSectionView.swift
M	Platform/macOS/UI/CompoundBrushBuilderSheet.swift
M	Platform/macOS/UI/CompoundBrushEditorComponents.swift
M	Platform/macOS/UI/LayerSubsetImportSheet.swift
A	Platform/macOS/UI/LongPressDraggableCell.swift
A	Platform/macOS/UI/NavigatorPreviewContainer.swift
M	Platform/macOS/UI/QuickColorPickerHUD.swift
M	Platform/macOS/UI/RightInspectorView.swift
M	Rendering/Canvas/CanvasLayerPicker.swift
M	Rendering/Canvas/EyedropperSampler.swift
A	Rendering/Canvas/LayerThumbnailRenderer.swift
M	Rendering/Canvas/OptimizedSliders.swift
D	Rendering/Canvas/SmudgeEngine.swift
M	Rendering/Canvas/StageOneLayerSurfaceStore.swift
M	Tests/ArtFlexTests/CanvasLayerPickerTests.swift
A	Tests/ArtFlexTests/DocumentScaleBenchmarkTests.swift
M	Tests/ArtFlexTests/EyedropperSamplerTests.swift
M	Tests/ArtFlexTests/IncrementalRecoveryTests.swift
A	Tests/ArtFlexTests/LayerHierarchyTests.swift
M	Tests/ArtFlexTests/LayerMergeControllerTests.swift
A	Tests/ArtFlexTests/LayerThumbnailPerformanceTests.swift
M	Tests/ArtFlexTests/PersistenceOptimizationTests.swift
M	Tests/ArtFlexTests/ProjectArchiveV2Tests.swift
M	Tests/ArtFlexTests/StoredBranchTests.swift
M	Tests/ArtFlexTests/WorkspaceViewModelSafetyTests.swift
```

</details>

## 尚存风险

工作区视图模型仍统筹绘画事务、文件交互、自动恢复和方案切换。后续最有价值的拆分是让独立的文档会话管理保存、恢复和关闭时的版本核对，并让各编辑工具只提交已准备完成的修改。把长文件切成扩展本身不会减少这些共享状态。

多层级组透明度仍按原顺序逐级计算，避免浮点运算顺序改变合成结果。极深嵌套的整帧渲染不能按层级整理的加速比估算。文件打开时仍需为当前层准备完整像素缓冲。没有做真实断电、整盘写满、非 APFS 卷、外接数位笔或长时间持续绘制试验。上述检查不能证明所有边界条件均已覆盖。
