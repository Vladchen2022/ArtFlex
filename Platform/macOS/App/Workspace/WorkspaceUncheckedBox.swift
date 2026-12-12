/// The caller is responsible for keeping the wrapped value alive and
/// synchronizing access between the Metal command queue and the reading task.
final class WorkspaceUncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
