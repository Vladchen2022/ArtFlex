import Foundation
import Testing
@testable import ArtFlex

struct WorkspaceModuleTests {
    @MainActor @Test func narrowSnapshotWindowLeavesRoomForTheGridAndCancelButton() {
        let threshold = ToolSidebarView.standardWidth + RightInspectorView.standardWidth + 900
        #expect(!WorkspaceInspectorLayout.docks(width: 960, simple: false))
        #expect(!WorkspaceInspectorLayout.docks(width: threshold - 1, simple: false))
        #expect(WorkspaceInspectorLayout.docks(width: threshold, simple: false))
        #expect(WorkspaceInspectorLayout.docks(width: 960, simple: true))
    }

    @Test func clearingCustomMaskIsAnUndoableEditEvenThoughTheDraftMaskIsNil() {
        let original = BrushTipDraftSnapshot(maskData: Data([255]), sourceSemantic: .customMask,
                                              assetID: nil, sourceInfo: nil)
        var draft = BrushTipDraft()
        let unchanged = !draft.apply(.replace(original), baseline: original)
        #expect(unchanged)
        let cleared = draft.apply(.replace(.procedural), baseline: original)
        #expect(cleared)
        #expect(draft.pending == .procedural)
        let undone = draft.apply(.undo, baseline: original)
        #expect(undone)
        #expect(draft.pending == nil && draft.canRedo)
        let redone = draft.apply(.redo, baseline: original)
        #expect(redone)
        #expect(draft.pending == .procedural && !draft.canRedo)
    }

    @Test func commitAndPreviewAgreeForBothDirectionsAndModifierCombinations() throws {
        typealias Geometry = SelectionGestureGeometry
        let start = CanvasPoint(x: 45, y: 40)
        for kind in [SelectionShapeKind.rectangle, .ellipse] {
            for end in [CanvasPoint(x: 12, y: 52), .init(x: 60, y: 20)] {
                for flags in [CanvasModifierState(), .init(shift: true), .init(control: true),
                              .init(shift: true, control: true)] {
                    let preview = try #require(Geometry.selectionPreviewShape(kind: kind, start: start,
                        currentPoint: end, existingPoints: nil, modifiers: flags, combineMode: .replace))
                    let input = Geometry.selectionInput(kind: kind, currentStart: start, end: end,
                        activeLassoRawPoints: [], inProgressShape: preview, modifiers: flags, combineMode: .replace)
                    #expect(input.preferredDisplayShape == preview)
                    if flags.shift { #expect(preview.bounds.size.x == preview.bounds.size.y) }
                    if flags.control {
                        #expect(preview.bounds.minX + preview.bounds.maxX == 2 * start.x)
                        #expect(preview.bounds.minY + preview.bounds.maxY == 2 * start.y)
                    }
                }
            }
        }
        #expect(Geometry.selectionCombineMode(for: .lasso, preferred: .add, modifiers: .init(option: true)) == .subtract)
        #expect(Geometry.selectionCombineMode(for: .lasso, preferred: .add, modifiers: .init(shift: true, option: true)) == .intersect)
    }

    @Test func batchedLassoRetainsExtremaAndMatchesSingleSamples() {
        let start = CanvasPoint(x: 0, y: 0)
        let inputs = [start, .init(x: 1, y: -2), .init(x: 6, y: 1), .init(x: 6, y: 1), .init(x: 7, y: 2)]
        var single = LassoSamples()
        var batch = LassoSamples()
        for point in inputs { single.append(CollectionOfOne(point), start: start, displayScale: 1) }
        batch.append(inputs, start: start, displayScale: 1)
        #expect(batch.raw == single.raw && batch.raw.count == 4)
        #expect(batch.bounds == CanvasRect.bounding(points: inputs))
        #expect(batch.preview(endingAt: inputs[4]) == [start, inputs[2], inputs[4]])
        #expect(single.preview(endingAt: inputs[4]) == batch.preview(endingAt: inputs[4]))
        batch.begin(at: inputs[2])
        #expect(batch.raw == [inputs[2]] && batch.bounds?.minY == 1)
    }

    @Test func invalidSnapshotDoesNotReadPastPixelStorage() {
        for width in [0, 1, Int.max] {
            let invalid = LayerTextureSnapshot(width: width, height: 1, bytesPerRow: 4, pixelData: Data([0]))
            #expect(SnapshotPreview.snapshotImage(from: invalid, maxDimension: 20) == nil)
        }
    }

    @MainActor @Test func lateSelectionCannotOverwriteANewerGeneratorResult() async throws {
        let jobs = WorkspaceRasterJobs()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        var values: [Int] = []
        jobs.submit(.selection) { _ in
            signal.yield()
            _ = gate.wait(timeout: .now() + 10)
            return 1
        } publish: { values.append($0) }
        let first = try #require(jobs.pending)
        for await _ in started { break }
        defer { gate.signal() }
        jobs.submit(.generator) { _ in 2 } publish: { values.append($0) }
        await jobs.pending?.value
        gate.signal()
        await first.value
        #expect(values == [2])
        #expect(jobs.pending == nil && jobs.kind == nil)
    }

    @MainActor @Test func cancellationAndFollowUpJobsPreserveOwnership() async {
        let jobs = WorkspaceRasterJobs()
        var values: [Int] = []
        jobs.submit(.selection) { _ in 1 } publish: { values.append($0) }
        let obsolete = jobs.pending
        jobs.cancel()
        await obsolete?.value
        #expect(values.isEmpty)
        jobs.submit(.refinement) { _ in 2 } publish: { value in
            values.append(value)
            jobs.submit(.selection) { _ in 3 } publish: { values.append($0) }
        }
        await jobs.pending?.value
        await jobs.pending?.value
        #expect(values == [2, 3])
        #expect(jobs.kind == nil)
    }

    @MainActor @Test func snapshotRemovalCancelsComparisonAndKeepsTheLimit() {
        var edits = 0
        let snapshots = WorkspaceSnapshots(onChange: {}, onContentChange: { edits += 1 })
        let pixels = LayerTextureSnapshot(width: 1, height: 1, bytesPerRow: 4, pixelData: Data(repeating: 0, count: 4))
        for _ in 0...WorkspaceSnapshots.limit { snapshots.append(pixels) }
        #expect(snapshots.saved.count == 6 && edits == 6)
        snapshots.releasePreviews()
        #expect(edits == 6)
        snapshots.restore(Array(snapshots.saved.prefix(1)))
        snapshots.capture(.compare, read: { pixels }) { _ in Issue.record("Cancelled comparison published") }
        #expect(snapshots.capture == .compare)
        snapshots.remove(snapshots.saved[0].id)
        #expect(snapshots.capture == nil && snapshots.comparison == nil)
        #expect(snapshots.saved.isEmpty)
    }

    @MainActor @Test func assigningAndRemovingSnapshotDoesNotLeaveDanglingSlots() throws {
        let snapshots = WorkspaceSnapshots(onChange: {}, onContentChange: {})
        let pixels = LayerTextureSnapshot(width: 1, height: 1, bytesPerRow: 4, pixelData: Data(repeating: 0, count: 4))
        snapshots.append(pixels)
        snapshots.append(pixels)
        let first = snapshots.saved[0].id
        snapshots.compare(with: snapshots.makeSnapshot(pixels))
        snapshots.assign(first, to: .topLeading)
        let comparison = try #require(snapshots.comparison)
        #expect(comparison.selectedSnapshotID == first)
        snapshots.remove(first)
        #expect(comparison.assignedSnapshotID(for: .topLeading) == nil)
        #expect(comparison.selectedSnapshotID == nil)
        snapshots.remove(snapshots.saved[0].id)
        #expect(snapshots.comparison == nil)
    }
}
