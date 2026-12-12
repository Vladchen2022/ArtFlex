import Foundation

/// A saved image changes document contents. Rendering a preview of it does not.
/// Only one capture can own the canvas at a time, while previews run independently.
@MainActor
final class WorkspaceSnapshots {
    enum Capture { case save, compare }
    static let limit = 6
    static let thumbnailDimension = 92

    private let onChange: () -> Void
    private let onContentChange: () -> Void
    private(set) var saved: [CanvasSavedSnapshot] = [] {
        willSet { onChange() }
        didSet { if oldValue.map(\.id) != saved.map(\.id) { onContentChange() } }
    }
    private(set) var comparison: SnapshotCompareSessionState? {
        willSet { onChange() }
    }
    private(set) var capture: Capture? {
        willSet { if newValue != capture { onChange() } }
    }

    private var captureTask: Task<Void, Never>?
    private enum Preview: Hashable { case saved(UUID), frozen }
    private var previews: [Preview: Task<Void, Never>] = [:]

    init(onChange: @escaping () -> Void, onContentChange: @escaping () -> Void) {
        self.onChange = onChange
        self.onContentChange = onContentChange
    }

    func restore(_ snapshots: [CanvasSavedSnapshot]) {
        cancelCapture()
        closeComparison()
        saved = Array(snapshots.prefix(Self.limit))
    }

    func capture(_ purpose: Capture, read: @escaping @Sendable () throws -> LayerTextureSnapshot,
                 completion: @escaping (Result<LayerTextureSnapshot, Error>) -> Void) {
        guard capture == nil, comparison == nil else { return }
        capture = purpose
        captureTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) { Result { try read() } }.value
            // A replacement capture may even have the same purpose as this one.
            guard let self, !Task.isCancelled else { return }
            self.captureTask = nil
            self.capture = nil
            completion(result)
        }
    }

    func cancelCapture() {
        captureTask?.cancel()
        captureTask = nil
        capture = nil
    }

    func makeSnapshot(_ pixels: LayerTextureSnapshot) -> CanvasSavedSnapshot {
        CanvasSavedSnapshot(displayName: "快照 \(saved.count + 1)", snapshot: pixels,
            thumbnailImage: SnapshotPreview.snapshotImage(from: pixels, maxDimension: Self.thumbnailDimension))
    }

    @discardableResult
    func append(_ pixels: LayerTextureSnapshot) -> Bool {
        guard capture == nil, comparison == nil, saved.count < Self.limit else { return false }
        saved.append(makeSnapshot(pixels))
        return true
    }

    func remove(_ id: UUID) {
        previews.removeValue(forKey: .saved(id))?.cancel()
        comparison?.removeSnapshot(id)
        saved.removeAll { $0.id == id }
        if saved.isEmpty {
            if capture == .compare { cancelCapture() }
            closeComparison()
        }
    }

    func compare(with frozen: CanvasSavedSnapshot) {
        guard capture == nil, comparison == nil, !saved.isEmpty else { return }
        comparison = SnapshotCompareSessionState(frozenCurrentSnapshot: frozen)
        preparePreview(for: frozen, target: .frozen)
    }

    func assign(_ id: UUID, to slot: SnapshotCompareSlot) {
        guard let comparison, let snapshot = saved.first(where: { $0.id == id }) else { return }
        comparison.assignSnapshot(id, to: slot)
        preparePreview(for: snapshot, target: .saved(id))
    }

    private func preparePreview(for snapshot: CanvasSavedSnapshot, target: Preview) {
        guard snapshot.previewImage == nil, previews[target] == nil else { return }
        let pixels = snapshot.snapshot
        previews[target] = Task.detached(priority: .utility) { [weak self] in
            let image = SnapshotPreview.snapshotImage(from: pixels, maxDimension: 960)
            await MainActor.run {
                // Cancellation removes the old handle synchronously. A late worker
                // must never remove the handle for a newly opened comparison.
                guard let self, !Task.isCancelled else { return }
                self.previews[target] = nil
                guard let image, let comparison = self.comparison else { return }
                switch target {
                case let .saved(id):
                    if let index = self.saved.firstIndex(where: { $0.id == id }) {
                        self.saved[index].previewImage = image
                    }
                case .frozen:
                    var frozen = comparison.frozenCurrentSnapshot
                    frozen.previewImage = image
                    comparison.updateFrozenCurrentSnapshot(frozen)
                }
            }
        }
    }

    func closeComparison() {
        cancelPreviews()
        comparison = nil
    }

    func releasePreviews() {
        cancelPreviews()
        guard comparison == nil else { return }
        var trimmed = saved
        for index in trimmed.indices { trimmed[index].previewImage = nil }
        saved = trimmed
    }

    private func cancelPreviews() {
        previews.values.forEach { $0.cancel() }
        previews.removeAll()
    }

    deinit {
        captureTask?.cancel()
        previews.values.forEach { $0.cancel() }
    }
}
