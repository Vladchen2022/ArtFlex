import Foundation
import Testing
@testable import ArtFlex

struct WorkspaceModuleTests {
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
}
