# ArtFlex 绘画内核与工程读写改造

2026 年 12 月 12 日。本轮基线为 `608b037`，应用代码以 `c58473d` 为准。保留原有普通模式、简易模式、工具布局、像素约定、文件扩展名和旧工程读取路径。无新增第三方依赖。

## 取舍与实施顺序

先解决画稿和撤销记录可能不一致的问题，随后拆分工具状态、减少打开大图时的中间数据，再验证实际绘制体验。开发中沿用已有的 Metal 队列、图层资源所有权、HistoryController、分块校验和工作区时序，避免再建一套文档或渲染系统。

1. `a08d072` 让普通画笔、橡皮和涂抹的强制提交与后台提交共享一道检查。先准备历史快照和候选像素，确认渲染成功且原图层仍有效，再写历史并发布。前一笔失败时保留输入，阻止切层、导出、替换文档等依赖操作。即使当前帧已消耗所有采样，笔仍可能没抬起。移除预览提交后多余的一次同步等待，最终发布仍验证 GPU 完成情况。
2. `b17ed58` 把变形、纹理填充、色彩、曲线与油漆桶各自的草稿和任务归给对应编辑会话。旧预览完成时不能冲掉新请求。画笔提交只更新涉及的缩略图、画布和依赖当前层的预览。全量测试发现整层调色未随绘画更新，单测单跑也能复现。补回色彩和曲线预览的依赖更新后通过。
3. `ab2f64a` 分块工程和增量恢复共用校验、解压和上传逻辑。每批解码像素最多 8 MiB，另有解码缓存、Metal 暂存和目标纹理。全黑蒙版分块按零处理。按实际非零字节识别原生 Metal 分块，保留边角和半精度极小值。多个批次可能先使用完整 GPU 纹理，再压缩为空间较小的稀疏纹理。图层、蒙版、设备和格式整体验证后才接管新文档。旧格式及需要完整 CPU 像素的调用者仍可走原有读取路径。
4. `3805ee6` 蒙版绘制使用独立的 R8 预览。抬笔检查各批 GPU 命令和资源归属，按实际笔触包围盒保存撤销数据。空笔触、整笔画在画布外、显存申请失败或原蒙版已被替换时，无额外历史记录。超长采样改用 Metal 缓冲区。代价是绘制期间需要一份完整的 R8 候选纹理，4096² 画布约 16 MiB。
5. `28641c0` 正常抬笔、窗口失焦、输入被临时禁止和画布外绘制共用同一套收尾逻辑。已接收的采样只结束一次，迟到的移动或抬笔不会再开一笔。切换笔刷预设或生成器也要先确认笔触可以安全结束。
6. `9c0b419` 和 `db86bba` 修正性能诊断窗口关闭时误关文档的问题。记录输入到提交的时间，区分事件排队、提交前等待与送显。诊断数据直接写入已有数组，减少开启记录时的额外复制。
7. `c58473d` 让窄窗口检查器、体块绘画参考、回正、校样、图案放置和打开或保存的进度控件共用画布工具条的点击边界检查。使用控件的实际布局尺寸，保留周围灰色区域的起笔功能。移除画布外监听器重复保存的拖动开关，让失焦与抬笔使用同一个捕获状态。禁止编辑时也不接收画布外的画笔输入。

技术依据包括 [Apple 的完成通知](https://developer.apple.com/documentation/metal/mtlcommandbuffer/addcompletedhandler%28_%3A%29)及[等待语义](https://developer.apple.com/documentation/metal/mtlcommandbuffer/waituntilcompleted%28%29)、[Krita 笔触队列的职责划分](https://github.com/KDE/krita/blob/master/libs/image/kis_strokes_queue.h)、[Metal 内联参数限制](https://developer.apple.com/documentation/metal/mtlcomputecommandencoder/setbytes%28_%3Alength%3Aindex%3A%29)、[AppKit 鼠标事件合并](https://developer.apple.com/documentation/appkit/nsevent/ismousecoalescingenabled)及[窗口失焦通知](https://developer.apple.com/documentation/appkit/nswindow/didresignkeynotification)。代码直接复用仓库已有机制和平台 API。

## 故障与回归

- 新增三组普通笔触测试在改造前产生 13 处失败，覆盖两帧之间切层、申请资源失败和历史写入失败。用已有 7 种笔刷路径分别对照 8 位和 16 位、完整和稀疏纹理，逐字节核对这些用例的预览与提交结果。
- 蒙版空笔触、切换编辑目标和分配失败用例在修复前共出现 6 处失败。新检查还覆盖 512 个采样点、非法坐标、跨包连续性、外部替换、区域历史大小以及撤销重做。
- 利用 [SQLite 的页数限制](https://www.sqlite.org/pragma.html#pragma_max_page_count)让临时写入实际返回 [SQLITE_FULL](https://www.sqlite.org/rescode.html#full)。原有提示误报工程损坏。修复后返回空间不足，原文件逐字节不变、可以重开、没有残留临时文件，解除限制后重试成功。这只模拟数据库写满。
- 通过当前保存路径生成 2051 × 2049 工程和恢复副本，对照完整读取，逐字节检查密集图层、右下角单点和黑色蒙版。另测跨批次的半精度散点、取消、坏数据和缺失纹理。曾有测试仍持有保存快照导致预留内存检查失败，缩短测试快照的生命周期后，读取前后均无残留预留。
- 原生 AppKit 失焦测试在修复前出现 6 处失败。改后确认输入队列清空、鼠标事件合并恢复、迟到的拖动被忽略且下一次落笔正常。
- 最终标准环境下 Swift Testing 共 140 个套件、1,279 项测试通过。首次全量运行时手工设置了测试根目录，引起默认目录检查失败，恢复默认隔离后复测通过。Python 发行流程 5 项测试通过。可选计时测试需另外开启，常规套件不包含长时间负载结论。

### 持续绘画

在 2048 × 2048、16 位画布上用真实 Metal 队列轮换画笔、橡皮、涂抹。每笔 16 个采样，每笔间隔约 160 毫秒。每 83 笔检查一次撤销、重做后的历史位置和采样像素。期间另有编译、测试和窗口验收，这些时间不用于版本速度排名。

|版本|总时长|已记录笔数|检查结果|
|---|---:|---:|---|
|`a08d072` 绘画提交改造|3,600.348 秒|19,871|通过。第 10 分钟至结束，分钟采样的进程物理内存为 600.05 至 607.64 MiB，结束时 603.49 MiB。|
|`28641c0` 加入分块打开、蒙版与失焦修复|600.241 秒|至少 2,977|通过。最后一次分钟采样在第 540 秒，结束前的余量未计入笔数。|
|`c58473d` 最终输入修复|120.121 秒|至少 329|通过。第 60 秒之后的尾段没有单独输出计数。|

[分钟采样数据](Measurements/PAINT_SOAK_20261212.tsv) 中 footprint、gpu、history 的单位为字节。中位与 P95 对应该段采样间隔内的处理时间，包含定期验证，扣除了笔与笔之间的等待。没有模拟数位板事件和屏幕呈现。未在最终打包版本上重跑完整一小时。内存采样只能排查明显增长，不能证明没有泄漏。

### 最终构建

应用代码 `c58473d` 的标准 Swift 测试耗时 35.081 秒，发行流程另用 Python 复测通过。隔离验收包为 Release，内部版本号沿用 `20261212.66`，可执行文件 UUID 为 `300E2EA1-B016-3E6C-87C1-532DDA598E59`。软件包校验、源码指纹检查和 `codesign --verify --deep --strict` 通过。本地使用临时签名，未做公证或对外发行。验收包的应用标识和数据目录独立，试画时如要保留文件，请显式保存工程。

第 3、4 个副本用于绘画与性能验收。第 5 个副本已删除提前重绘实验，第 6 个副本补上了验收时发现的窗口输入修复。构建仍有 ZIPFoundation 旧平台声明和体块投影缓存分支不可达两处既有警告，未在本次绘画链路改造中处理。

## 4K 对照结果

新旧版本各跑 16 轮。每种画布和位深各有 288 次连续操作，分块打开有 128 次重复读取，首次操作另列。除 GPU 分配量外，表中单位为毫秒。P95 表示约 95% 的操作能在该时间内完成。

|项目|旧版中位|新版中位|旧版 P95|新版 P95|
|---|---:|---:|---:|---:|
|16 位首次保存|361.441|361.181|398.668|407.918|
|16 位连续保存|65.948|65.267|75.845|72.213|
|16 位画笔采样处理|2.757|2.712|3.961|4.099|
|16 位抬笔提交|1.465|1.138|2.123|1.492|
|16 位撤销|0.959|0.953|1.531|1.459|
|16 位重做|0.896|0.885|1.500|1.500|
|8 位首次保存|315.880|319.651|354.545|368.309|
|8 位连续保存|59.546|58.972|66.248|67.362|
|8 位画笔采样处理|2.343|2.336|3.433|3.329|
|8 位抬笔提交|1.346|1.021|1.848|1.319|
|8 位撤销|0.818|0.817|1.236|1.294|
|8 位重做|0.755|0.726|1.091|1.117|
|16 位稀疏工程首次打开|74.942|26.703|84.408|28.326|
|16 位稀疏工程重复打开|64.082|24.688|67.314|26.838|
|16 位稀疏工程打开后 GPU 分配增量（MiB）|272.000|16.250|272.000|16.250|

4K 16 位稀疏工程重复打开的中位耗时下降 61.47%，返回时 GPU 已分配字节的增量由 272 MiB 减至 16.25 MiB。抬笔提交耗时下降 22.36%，对应约 0.33 毫秒。按每轮中位数比较，这两项在 16 轮中每轮都更快。抬笔提交时间只是整次绘画操作的一部分。

4K 16 位连续保存和撤销的中位数变化分别为 −1.03% 和 −0.57%。按轮看，仅有 9 轮保存更快，7 轮撤销更快。两项都按基本持平处理。两版的每一次 4K 连续保存都读取两个分块，8 位读取 2 MiB，16 位读取 4 MiB。4K 16 位画笔采样 P95 上升 3.49%。2K 16 位重做 P95 由 1.27 毫秒升至 1.48 毫秒，增加 16.65%，中位数反而下降了 2.58%。不宜用平均速度掩盖较慢的操作。

[完整对照表](Measurements/PAINT_CORE_20261212.tsv) 包含 2048² 和 4096²、8 位和 16 位的结果。对两组日志运行仓库的 `compare-workload.py --enforce`，四种画布组合各检查采样、提交、撤销、重做、连续保存和主线程保存准备，16 轮合计的 24 项 P95 均未超过旧版的 120%。这一阈值容许小幅变慢，不能据此断言每项都变快。

### 2K 保存出现慢样本

对最终代码的第一批八轮（I–P）测试，2K 8 位连续保存 P95 从 60.89 增至 87.32 毫秒，增加 43.42%。仓库的 24 项检查有一项失败。其中最慢一次保存共 262.53 毫秒，主线程准备 0.77 毫秒，分块读回 0.84 毫秒，包含读回的写入阶段 238.28 毫秒。相邻的 N、O 两轮是两个连续运行的新版进程。两轮共有八次保存超过 80 毫秒。

核对 `ProjectSaveCoordinator` 与 `PersistenceController.writeTiledCapture` 后，确认写入计时同时包含预览、文件协调、压缩和写入、版本备份和文件版本检查。此次没有改变正常写入时的同步策略，也没有减少校验。没有直接证据把延迟归咎于磁盘或某个子步骤。所有样本都只读取两个分块共 2 MiB，可以排除该用例退回读取整层。第一批的前三轮里 2K 8 位撤销 P95 也曾从 1.08 增至 1.31 毫秒，第一批八轮完整统计为 1.11 和 1.22 毫秒。

未改动代码，以相反的起始次序追加八轮（Q–X）。[分组数据](Measurements/PAINT_CORE_20261212_GROUPS.tsv) 和 [2K 8 位各次保存原始计时](Measurements/PAINT_SAVE_2048_8_20261212.tsv) 保留运行顺序与全部慢样本。两组均以每轮的第一次为首次保存，明细表列出余下的连续操作。

第二批 2K 8 位保存 P95 由 57.53 变为 58.14 毫秒，变化 1.07%。两个版本都没有超过 80 毫秒的保存，24 项 P95 检查通过。合计两批后该项 P95 由 59.76 升到 66.67 毫秒，增加 11.56%。P99 从 64.42 升至 116.78 毫秒。全部 288 次连续操作中，新版 8 次超过 80 毫秒，旧版 0 次。慢样本集中出现，不能当作 8 次相互独立的故障。追加试验没有消除第一批失败，也没有证实发生了稳定的代码回归。

若再次出现这一现象，优先在同一次保存中分段记录预览生成、文件协调等待、数据库提交、替换和版本备份。先根据计时复现，再定位具体步骤。不要用取消落盘同步或删去历史备份的办法缩短数字。

### 如何复测

测试机为 Apple M4 Max、128 GiB、macOS 27.3、Swift 6.4。分别从 `608b037` 和 `c58473d` 取出源码，给旧版补入同一个 `Tests/ArtFlexTests/PaintProjectOpenTests.swift`，其余应用源码与各自提交逐文件核对。两份测试均使用 Release 优化和相同的 DEBUG 测试入口。验收程序另用普通 Release 构建。长测、编译和日常工作负载比较分开统计。

每份源码首次运行第一条命令构建测试。随后每轮交替运行后两条命令，并交换新旧顺序。四种组合均为正方形画布，包含四个绘画图层和一个蒙版。画笔耗时是每笔八包、每包三个点、每包等待 GPU 完成的测试耗时。连续保存包含选区填充和局部绘画后的工程写入，按约 10 毫秒间隔检查保存回调，微小差距可能受此影响。每轮 19 次，首次单列，其余合并。中位数对偶数样本取中间两个值的平均，P95 取排好序的第 ⌈0.95 × 样本数⌉ 个。

```sh
swift test -c release -Xswiftc -DDEBUG --filter PaintProjectOpenTests
ARTFLEX_RUN_WORKLOAD_BENCHMARK=1 ARTFLEX_WORKLOAD_SAMPLES=19 ARTFLEX_FORCE_DENSE_SELECTION=0 \
  swift test -c release --skip-build --filter InteractiveWorkloadPerformanceTests
ARTFLEX_MEASURE_TILED_OPEN=1 swift test -c release --skip-build --filter PaintProjectOpenTests
```

分块打开单独测试。4096 × 4096、16 位、两层、一个蒙版。活动层在 (511, 511) 有一块跨越四个分块的 2 × 2 非零像素。每轮打开 9 次，首次单列，每次都核对资源数量和局部原始字节。计时从调用读档开始，到得到准备好的 Metal 资源为止，不含界面首帧。GPU 增量采用打开返回时与开始前的设备已分配字节差，不能用作进程内存峰值。此场景对大片空白的画稿有代表性，无法代表铺满纹理的插画。

普通测试与长测可分别执行。长测的时间单位为秒，默认测试只运行短轨迹。

```sh
swift test
python3 -m unittest discover -s Tests/Distribution
ARTFLEX_PAINT_SOAK_SECONDS=3600 swift test --filter PaintContinuityTests
```

计时还保留了 [检查器修复前的八轮对照](Measurements/PAINT_CORE_20261212_PRE_UI.tsv)，这个中间版本为 `db86bba`。其 4K 16 位采样 P95 从 3.40 增至 3.66 毫秒，2K 16 位重做 P95 从 1.16 增至 1.31 毫秒，首次保存 8 个样本中最慢一次从 341 增至 422 毫秒。两次对照均独立使用基线版本，不合并样本。输入修复仅涉及窗口和事件处理，交替计时没有真实窗口。两次结果的不同不可直接归因于这次修复。

## 界面验收与没有采用的实验

使用独立标识和数据目录的 Release 验收程序，正式版和用户画稿未参与操作。

- 打开已有的 2048 × 2048、8 位、两层工程副本，新建第三层，画山形、横线和放射线。撤销第四条横线，看到只剩三条，再重做恢复。新增蒙版，以黑笔划过四条横线，撤销、重做后保存，关闭再从最近工程打开。图层、蒙版以及四处缺口仍在。通过图层面板在第四层和第三层间切换。
- 实测发现性能诊断窗接收 ⌘W 时可能关掉画稿。修复后手动触发同一操作，诊断窗关闭，两个文档标签都保留。单击“返回画布”也能在保持记录的情况下继续作画。
- 在同一个候选程序、同一份三层画稿的两个副本上各新增第四层。窗口截图为 3360 × 1772，系统界面控制工具按相同的 30 对起止点拖动。两个副本与原验收稿均通过 SQLite 完整性检查和分块校验。两个副本的原三层与蒙版分块摘要都与母本相同。系统投递的移动事件数量会变化，两次拖画的新增像素不要求逐字节相同。

按 [MetalKit 的主动重绘接口](https://developer.apple.com/documentation/metalkit/mtkview/draw%28%29)测试过合并重绘请求并按屏幕刷新周期限速的方案。表内数值单位为毫秒。只有记录到输入时间且系统回报有效呈现时间的帧能进入第一行，几组数据不能直接相加。

|阶段|常规刷新 样本数 / 中位 / P95|提前重绘 样本数 / 中位 / P95|
|---|---|---|
|输入至呈现|15 / 58.07 / 69.55|18 / 58.33 / 90.58|
|输入排队|47 / 0.32 / 6.25|53 / 0.31 / 6.54|
|输入至提交|47 / 31.43 / 50.06|53 / 28.59 / 48.99|
|画面 CPU 编码|107 / 0.15 / 1.76|168 / 0.12 / 1.77|
|画面 GPU 执行|107 / 0.18 / 5.07|168 / 0.17 / 6.82|
|提交至呈现|46 / 22.00 / 39.13|84 / 29.21 / 44.32|

提前重绘产生了更多帧，用户能看到的延迟没有稳定改善。最终代码已删除实验，保留按需刷新和新增计时。两组呈现样本的 P95 都等于各自最大值，不能推断真实数位板的延迟，也未达到 60 Hz 下两帧约 33.3 毫秒的目标。有效计时从应用收到输入后入队开始，未计入硬件传输。还需使用数位板在相同窗口和刷新率下分别录制短点、长线、涂抹和连续抬笔，比较呈现回调完整度和慢帧。


### 窄窗口误触

第五个验收包在窄窗口中暴露了一个实际输入问题。通过辅助功能调用“检查器”按钮可以打开面板，按鼠标坐标点击却会被画布外起笔逻辑截获，产生一条空撤销记录和未保存标记。验收副本上的误操作已撤销，关闭窗口后文件与母本逐字节相同。

[AppKit 本地监听器](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/EventOverview/MonitoringEvents/MonitoringEvents.html) 可以在控件处理点击之前中断事件分发。[Krita 输入管理器](https://github.com/KDE/krita/blob/master/libs/ui/input/kis_input_manager.cpp) 在处理笔刷动作前处理弹窗。ArtFlex 原有的工作流工具条已经向本地监听器登记边界，但检查器等控件缺少该登记。本次沿用已有边界机制，保留按钮外边距供用户正常绘制。新回归测试在修复前分别复现漏掉按钮区域、禁止编辑时仍接收画布外起笔。改后 37 项输入、焦点和窗口测试通过。

在第 6 个 Release 包中重新打开相同副本。画笔状态下分别点图标、文字和中间位置，检查器正常开合。切到矩形选区后再次开合，不生成选区，画稿始终显示已保存。切回画笔，从右侧灰色区域拖入画布，横线从画布右边缘连续延伸到内部。执行撤销、重做、撤销，保存标记依次为已保存、有未保存内容、已保存。再打开诊断窗口按 ⌘W，画稿与未命名标签继续保留。退出验收程序后与原验收画稿逐字节比对一致。同类浮动控件共用修复，未逐一手测每个弹窗。

## 架构范围与回退

- 以 Git 统计，改动 57 个应用源文件，新增 1,046 行、删除 849 行，净增 197 行。另有 9 个测试文件，净增 633 行。工作区主文件从 932 行到 934 行，合计同名主文件与 54 个扩展从 20,843 行到 20,498 行。工具草稿、异步任务和笔触发布获得了独立的状态所有者。工作区仍负责调用和协调，未完全消除跨功能访问。图层主体仍可能需要整张 GPU 纹理，分批读取不代表显存恒定。
- 错误测试没有覆盖物理断电、拔盘、所有硬件与所有旧版工程。若工具预览与提交不同、撤销后像素不符、损坏工程影响现有文档，或对照基准稳定超出阈值，应阻止安装并保留失败工程副本。
- 开始前的 Git 标签为 `backup/before-paint-core-20261212`（608b037）。标签 `backup/before-paint-core-20261212-dirty`（480b047）另存当时未提交的 HANDOFF.md。该文件原样留在工作区。本地 `.build/paint-core-20261212/before.bundle` 已通过完整历史校验，清理构建目录会删除此备份包和验收程序，Git 标签仍在。
- 如需撤销本轮应用和测试改动，可在干净分支上核对 `git log --oneline 608b037..c58473d` 中的八次提交，执行 `git revert --no-commit 608b037..c58473d`，检查差异、复测并提交。本报告可以独立保留。
- 改动只提交在本地。未替换应用程序目录中的正式版，未推送至远端。

<details>
<summary>改动文件清单（57 个应用文件与 9 个测试文件）</summary>

```text
Core/Application/DocumentPreparationCoordinator.swift
Core/Application/PerformanceAuditStore.swift
Core/Application/PersistenceController.swift
Infrastructure/FileFormat/IncrementalRecoveryArchive.swift
Infrastructure/FileFormat/ProjectTileDatabase.swift
Infrastructure/FileFormat/TiledProjectArchive.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+AdjustmentRendering.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Branches.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+BrushPresets.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Clipboard.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Crop.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+DocumentReplacement.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+EditableLayers.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Export.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+FloodFill.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Generator.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+History.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Ideation.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+LayerEditing.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+LayerStructure.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Open.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Overlay.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Patterns.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Recording.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Save.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+SelectionEditing.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+SelectionInput.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+SelectionPixels.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+ShapeRendering.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+SimplePainting.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Snapshots.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Strokes.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Tabs.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+TextureFill.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Tools.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+Transform.swift
Platform/macOS/App/Workspace/Features/WorkspaceViewModel+TransformControls.swift
Platform/macOS/App/Workspace/WorkspaceBrushCommits.swift
Platform/macOS/App/Workspace/WorkspaceDocumentSession.swift
Platform/macOS/App/Workspace/WorkspaceToolSessions.swift
Platform/macOS/App/WorkspaceEditingSessions.swift
Platform/macOS/App/WorkspaceViewModel+ColorAdjustment.swift
Platform/macOS/App/WorkspaceViewModel+CurveAdjustment.swift
Platform/macOS/App/WorkspaceViewModel.swift
Platform/macOS/Canvas/MetalCanvasHost.swift
Platform/macOS/UI/BlockReferenceWorkflowControls.swift
Platform/macOS/UI/CanvasContainerView.swift
Platform/macOS/UI/CanvasWorkflowBar.swift
Platform/macOS/UI/MainWindowView.swift
Platform/macOS/UI/PerformanceDiagnosticsView.swift
Platform/macOS/UI/ProjectLoadingView.swift
Platform/macOS/UI/WorkspaceCommands.swift
Rendering/Canvas/LayerMaskStrokeRenderer.swift
Rendering/Canvas/MetalStrokeEngine.swift
Rendering/Canvas/ProjectOpenTextureStager.swift
Rendering/Canvas/StageOneLayerSurfaceStore.swift
Rendering/Metal/SparseLayerTexture.swift
Tests/ArtFlexTests/BrushPipelineOptimizationTests.swift
Tests/ArtFlexTests/EditingSessionOwnershipTests.swift
Tests/ArtFlexTests/LayerMaskStrokeRendererTests.swift
Tests/ArtFlexTests/PaintContinuityTests.swift
Tests/ArtFlexTests/PaintProjectOpenTests.swift
Tests/ArtFlexTests/PaintingConvenienceTests.swift
Tests/ArtFlexTests/PerformanceAuditFactTests.swift
Tests/ArtFlexTests/PersistenceOptimizationTests.swift
Tests/ArtFlexTests/WorkspaceViewModelPixelHistoryTests.swift
```

</details>
