# ArtFlex 产品链路重整

## 设计决策

ArtFlex 的绘画工具、面板分布、笔刷库和工程工作流已在实际使用中验证。本轮以这些行为为验收条件，重整承载它们的图层合成、恢复存储、文档会话和发布安装。关键结果由处理它的模块统一提交，界面只在完成后更新。

继续使用仓库已有的图层暂存、Metal 合成、工程校验和文件身份检查。合成模块用 Metal 的命令状态判定像素是否能交给导出。恢复和安装使用 macOS 文件系统的原子交换。PNG 先让 ImageIO 写完整，再发布目标文件。 [Metal 图层混合](https://developer.apple.com/documentation/metal/mtlrenderpipelinecolorattachmentdescriptor) · [ImageIO 输出完成条件](https://developer.apple.com/documentation/imageio/cgimagedestinationfinalize(_:)) · [Foundation 文件系统属性](https://developer.apple.com/documentation/foundation/urlresourcekey)

## 已落地的改造

| 场景 | 用户现在能看到的变化 | 实现上的变化 |
| --- | --- | --- |
| 半透明组内向下合并 | 普通叠加的颜色和重叠处保持一致，合并图层仍在组里。撤销可以恢复分层。 | 先用现行组规则合成真实像素，再记录已经烘入的组透明度。画布内、裁切外、原生工程和选择性图层导入共用这套规则。 |
| 组属性 | 点组选中后可以直接调组透明度。一次拖动对应一步撤销。 | 复用现有图层参数面板和历史记录，图层组与当前可绘画图层分别管理。 |
| 自动恢复 | 写新副本时，上一份可用画稿仍在。恢复窗口能显示扫描进度，找到较早的完整副本时会提示。 | 先登记交接，原子交换当前副本，再归档前一份，最后淘汰超额历史。生产启动路径按同一文件系统路径识别暂存目录。重新启动时可检查未完成的归档并保护旧包。 |
| 画布与导出 | 缺少原本启用的蒙版时保留上一帧，导出拒绝输出可能泄露被遮挡内容的图。全部图层隐藏时，可导出完整尺寸的透明画布。 | 合成计划解析可见性、剪贴和纹理依赖。Metal 工作区外合成独立提交，文件导出工作线程等待 GPU 成功。PNG 在同目录完整写入后再替换。 |
| 新建和打开 | 大小无效时直接说明原因。Finder 批量打开会继续处理后续文件，重复路径或硬链接复用同一标签页。 | 先验证预算再申请内存。主线程按顺序处理打开请求，保留文件身份、取消、加载失败和后续请求的状态。 |
| 关闭和升级 | 主窗口关闭与 Cmd+Q 使用相同保存确认。关闭的工程可以立即重开，软件升级时旧包立即可回退。 | 关闭统一走 AppKit 终止流程，并明确释放关闭标签页的文件登记。安装先验签、复制和核验回退副本，然后原子交换两个完整应用包。 |

## 兼容与明确的取舍

- 普通组在合并时应用原有组透明度。合并已固定的重叠效果可以随组透明度降低而变淡。单张合并图层无法在提高组透明度后重算原来两张图层的覆盖关系。需要继续独立调节时可撤销合并。
- 如果半透明组内两层的结果还依赖外部底图、夹层或外部剪贴引用，软件提示先整理关系或使用合并可见图层。失败前不写像素和历史。
- 已有工程继续可读。带有新组透明度信息的平面或打包工程使用更高的读取版本，旧程序会明确拒绝而不会显示错误颜色。分层 ORA 无法表达这份信息，仍可导出合并图像。
- 恢复保留旧的 `Autosave.artflex` 入口并读取旧编号副本。新归档恢复列表由新版管理。故障注入覆盖读写中断的文件状态，物理断电和各类外接磁盘未纳入实机测试。

## 关键代码

- [合并的输入与提交规则](../Core/Layer/LayerMergeDownPlan.swift) · [图层模型](../Core/Document/ArtDocument.swift)
- [恢复版本发布](../Core/Application/RecoveryGenerationStore.swift) · [恢复目录](../Core/Application/RecoveryCatalog.swift)
- [图层输入解析](../Core/Application/CanvasCompositeInputPlan.swift) · [Metal 合成与完成检查](../Rendering/Canvas/CanvasCompositeRenderer.swift) · [PNG 写入](../Infrastructure/FileFormat/PNGExporter.swift)
- [文档会话](../Platform/macOS/App/DocumentSessionController.swift) · [外部文件打开](../Platform/macOS/App/ExternalProjectOpenRequestBuffer.swift) · [安装和回退](../Platform/macOS/Distribution/release.py)

## 验证与回退

- 全量回归基线为 1,171 项，改造版为 1,195 项。安装事务另有 4 项测试，覆盖交换失败、校验失败、恢复失败和备份校验。
- 大画布负载在 2K 和 4K 各测 8 位和 16 位浮点。每个组合绘画、选区填充、撤销、重做、保存共跑六次，并重开核对图层数量和位深。4K 16 位本次撤销中位数 1.39 毫秒，保存 720 毫秒。这组数字用于确认这一版能完成真实操作，未作为提速对照。
- Git 回退点为 `backup/artflex-before-product-polish-20261210`。安装器在替换前保留并校验旧包，生成可直接传给 `release.py rollback` 的记录。源码回退和已生成画稿的读取兼容是两项独立检查。
