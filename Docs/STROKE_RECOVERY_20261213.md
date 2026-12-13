# ArtFlex 偶发丢笔排查与修复

2026-12-13。结论按证据分开记录。

## 结论与取舍

**已确认**　在正式版 `20261212.66` 对应源码上，自动恢复可以清掉一笔已经显示、尚未抬笔的笔迹。复现时没有调用撤销。已安装应用的构建清单、可执行文件 UUID 和源码指纹均与本次基线 `2b076d8` 匹配。

**无法确认**　用户报告的那一笔是否恰好撞上定时器。现场没有逐笔事件回放，四个恢复点之间的图层透明度比较也无法看见两个保存时刻之间短暂出现过的笔触。没有依据认定用户误按了撤销。

## 复现顺序与修复

1. 前一笔已抬笔，还保留在最近可调整的笔触里。第二笔按下并拖动，让 Metal 画完一帧，此时预览有像素，输入队列已空，第二笔仍未结束。
2. 让自动恢复到达最长等待期限。默认期限为 120 秒，测试直接触发同一处理函数，无需依靠手动计时。
3. 旧版只检查输入队列，误认当前可以提交。提交前一笔后，重置绘画状态，第二笔已经显示的部分随之丢失。之后再移动或抬笔，可能只留下末尾。
4. 补丁直接读取笔触是否仍在进行。只要未抬笔，自动恢复就走已有的延后重试流程。窗口失去焦点时，使用已有的收笔逻辑，避免一直等不到抬笔。没有关闭自动恢复，也没有改压感曲线。

另外，现场系统日志有 21 次进入画布时读取压感、5 次读取不适用的事件子类型引发的异常。按 Apple 的 [pressure](https://developer.apple.com/documentation/appkit/nsevent/pressure)、[subtype](https://developer.apple.com/documentation/appkit/nsevent/subtype) 和 [数位板事件说明](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/EventOverview/HandlingTabletEvents/HandlingTabletEvents.html)，并参考 [Krita 输入事件分派](https://github.com/KDE/krita/blob/master/libs/ui/input/kis_input_manager.cpp)，坐标查询和笔触采样已分开。原生数位笔和压力事件不再读取鼠标子类型。没有证据证明这些异常直接触发了本次丢笔。

## 改动范围

| 文件 | 变更 |
| --- | --- |
| `Rendering/Canvas/MetalStrokeEngine.swift`、`Platform/macOS/App/WorkspaceViewModel.swift` | 正式版补丁复用开发分支已有的未抬笔检查，保护自动恢复和手动保存 |
| `Platform/macOS/Canvas/MetalCanvasHost.swift` | 两个分支区分坐标和压力读取，补丁另移入开发分支已有的失焦收笔逻辑 |
| `Tests/ArtFlexTests/SavedSnapshotSessionTests.swift` | 两种位深下验证帧间保存、重新打开、前一笔、撤销与重做 |
| `Tests/ArtFlexTests/BrushInputDispatchTests.swift`、`PaintingConvenienceTests.swift` | 验证原生数位笔、悬停、鼠标及失焦处理 |
| `Platform/macOS/Distribution/Info.plist` | 单独标识正式版补丁 `20261213.67` |

## 验证

| 项目 | 结果 |
| --- | --- |
| 同一条帧间恢复回归测试 | 旧版 8 位、16 位均失败，补丁和开发分支均通过 |
| 2048 × 2048，22 像素笔刷，使用现场保存的工具参数和合成轨迹 | 旧版 8 位画布上，6 档已有可见预览的压力在强制定时保存后，笔迹中段均变为透明。未到期限时均保留 |
| 补丁版，8 档固定压力 × 两种位深 | 每档单独配对比较，触发和未触发的图层逐字节相同。重新打开恢复副本及重做后也与提交结果相同 |
| 补丁版，24 对变压曲线 | 在各帧完成后共触发 324 次到期检查，另在每条实验曲线的第一帧前触发一次。24 对整层像素均一致 |
| 默认 `swift test` | 正式版补丁 1,250 项通过，开发分支 1,282 项通过。两条分支测试数量本来就不同 |

复测入口为 `swift test --filter expiredRecoveryBetweenFramesPreservesLightStrokeUntilPenUp` 和 `swift test --filter BrushInputDispatchTests`。仓库内回归测试使用合成笔触，不需要用户工程。上述压力对照是本机额外实验，输入为程序模拟，并未使用实体数位笔复画。

**轻压的独立限制**　这支笔在模拟恒定压力 0.5% 和 1% 下，两种位深均未产生可见像素。在 2% 下测得的中段透明度约为 1/255。`StageOneBrushRenderer.swift` 的限幅画笔共用 8 位透明度蒙版，极淡的值可能被舍入到零。这些数字仅适用于本次笔刷与测试轨迹，不能当作设备的统一起笔阈值。该现象无法解释已经看得见的一笔随后消失。

## 交付与回退

正式版补丁分支为 `codex/stroke-recovery-20261213`，提交 `9e9a458`，基于 `2b076d8`。开发分支提交 `2320a20`。本次修改前的本地标签为 `backup/before-stroke-loss-20261213`，带原工作区未提交文档的另存标签为 `backup/before-stroke-loss-20261213-local`。本次已验证补丁包的构建清单、资源和签名，未替换正在运行的应用。
