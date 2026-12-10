import Foundation
@preconcurrency import Metal

/// A scan belongs to a surface revision and to the request that started it. A cancelled
/// scan cannot publish over a later scan of the same key.
@MainActor
final class LayerInteractionBoundsCache {
    struct Key: Equatable {
        let surfaceID: LayerSurfaceID
        let canvasContentRevision: UInt64
    }

    private var answer: (Key, LayerContentBoundsResult)?
    private var pending: (id: UUID, key: Key, task: Task<LayerContentBoundsResult?, Never>)?

    func result(for key: Key) -> LayerContentBoundsResult? {
        answer?.0 == key ? answer?.1 : nil
    }

    func cancel() {
        pending?.task.cancel()
        pending = nil
    }

    func reset() { cancel(); answer = nil }

    func resolve(_ key: Key, scan: () throws -> LayerContentBoundsResult) -> LayerContentBoundsResult? {
        if let known = result(for: key) { return known }
        guard let value = try? scan() else { return nil }
        cancel()
        answer = (key, value)
        return value
    }

    func schedule(_ key: Key, scan: @escaping @Sendable () throws -> LayerContentBoundsResult,
                  isCurrent: @escaping @MainActor () -> Bool, completed: @escaping @MainActor (LayerContentBoundsResult) -> Void) {
        guard result(for: key) == nil, pending?.key != key else { return }
        cancel()
        let id = UUID()
        let task = Task.detached(priority: .utility) { Task.isCancelled ? nil : try? scan() }
        pending = (id, key, task)
        Task { [weak self] in
            let result = await task.value
            guard let self, self.pending?.id == id else { return }
            self.pending = nil
            guard let result, isCurrent() else { return }
            self.answer = (key, result)
            completed(result)
        }
    }
}

extension LayerContentBoundsResult {
    var rect: CanvasRect? {
        if case .bounds(let rect) = self { return rect }
        return nil
    }
}
