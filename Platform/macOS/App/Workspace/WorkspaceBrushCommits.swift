import Foundation
@preconcurrency import Metal

/// The renderer owns packet order. This document-scoped adapter owns the
/// handoff from preview to history and publication, including forced writes.
@MainActor
final class WorkspaceBrushCommits {
    private let engine: MetalStrokeEngine
    private let history: HistoryController
    private let queue: MTLCommandQueue
    private let published: (Set<LayerID>) -> Void
    private var changedLayers: Set<LayerID> = []

    init(engine: MetalStrokeEngine, history: HistoryController, queue: MTLCommandQueue,
         ready: @escaping @MainActor () -> Void, published: @escaping (Set<LayerID>) -> Void) {
        self.engine = engine
        self.history = history
        self.queue = queue
        self.published = published
        engine.onInteractiveCommitReady = { Task { @MainActor in ready() } }
        engine.prepareInteractiveCheckpoint = { [weak self] job in
            guard let self else { throw CancellationError() }
            return try self.prepare(job, notify: self.engine.onInteractiveCommitReady)
        }
        engine.prepareForcedCheckpoint = { [weak self] job in
            guard let self else { throw CancellationError() }
            return try self.prepare(job, notify: nil)
        }
    }

    /// The layer is still the original while these region copies run. The engine
    /// accepts the resulting checkpoint only after validating the staged edit.
    private func prepare(_ job: BrushCommitJob, notify: (@Sendable () -> Void)?) throws -> BrushCommitCheckpointPreparation {
        let ticket: DeferredHistorySnapshots?
        if let bounds = job.renderedPixelBounds, !bounds.isEmpty {
            ticket = try history.enqueueSnapshots(for: job.layerID, region: .init(
                originX: bounds.originX, originY: bounds.originY, width: bounds.width, height: bounds.height))
            if let notify { ticket?.notifyWhenReady(notify) }
        } else {
            ticket = nil
        }
        return .init(isReady: { ticket?.isReady ?? true }, commit: { [weak self] in
            guard let self else { throw CancellationError() }
            try self.checkpoint(job, snapshots: ticket?.read() ?? [])
        })
    }

    private func checkpoint(_ job: BrushCommitJob, snapshots: [LayerHistorySnapshot] = []) throws {
        let operation: String
        switch job.packets.last?.tool {
        case .brush: operation = "brush.commit"
        case .eraser: operation = "eraser.commit"
        case .smudge: operation = "smudge.commit"
        default: throw CanvasResourceError(message: "无法识别笔触类型，未覆盖原图层")
        }
        try history.captureCheckpoint(captureMode: .inPlaceChangedLayers([job.layerID]),
            providedLayerSnapshots: snapshots,
            auditContext: .init(operationKind: operation, candidateChangedLayerIDs: [job.layerID],
                                candidateChangedLayerIDsKnown: true,
                                comparisonWorkspace: history.latestUndoWorkspaceForAudit))
        changedLayers.insert(job.layerID)
    }

    func publishReady(hadLiveWork: Bool, keepAdjustable: Bool) throws -> Bool {
        guard engine.hasPendingBrushCommitJobs else { return false }
        let started = DispatchTime.now().uptimeNanoseconds
        defer { record("WorkspaceViewModel.opportunisticallyDrainBrushCommits", since: started) }
        let result = try engine.opportunisticDrainPendingBrushCommitJobs(
            hadLiveBrushWorkThisFrame: hadLiveWork, maxJobs: 1, maxCpuMs: 0.75,
            retainedRecentBrushCommitJobs: keepAdjustable ? engine.recentAdjustableBrushCommitLimit : 0
        ) { try checkpoint($0) }
        guard result.drainedJobs > 0 else { return false }
        notifyChanges()
        return true
    }

    func finish(reason: String) throws -> Bool {
        guard !engine.hasOpenStroke else {
            throw CanvasResourceError(message: "请先抬笔，再继续操作")
        }
        let hasInput = engine.hasPendingBrushWork
        let started = DispatchTime.now().uptimeNanoseconds
        defer {
            // Earlier jobs may have completed even when the next one failed.
            if (hasInput || !changedLayers.isEmpty) && PerformanceAuditStore.shared.isRecordingEnabled {
                record("Brush.finish." + reason, since: started)
            }
            notifyChanges()
        }
        if hasInput {
            guard let command = queue.makeCommandBuffer() else {
                throw CanvasResourceError(message: "无法处理待提交笔触，已保留输入")
            }
            _ = engine.flushPendingStrokePackets(into: command)
            // Preview and authoritative replay share one serial Metal queue.
            // Commit replays the packets, never sampling the preview target.
            command.commit()
        }
        guard !engine.hasPendingBrushWork else { throw CanvasResourceError(message: "仍有待处理的笔触输入") }
        if engine.hasPendingBrushCommitJobs {
            try engine.drainPendingBrushCommitJobs { try checkpoint($0) }
        }
        guard !engine.hasPendingBrushCommitJobs else { throw CanvasResourceError(message: "笔触尚未提交，请重试") }
        engine.resetBrushPipelineState()
        return hasInput || !changedLayers.isEmpty
    }

    private func notifyChanges() {
        guard !changedLayers.isEmpty else { return }
        let layers = changedLayers
        changedLayers = []
        published(layers)
    }

    private func record(_ key: String, since start: UInt64) {
        let audit = PerformanceAuditStore.shared
        if audit.isRecordingEnabled {
            audit.recordDuration(key, ms: Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
    }
}
