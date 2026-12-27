import Foundation

/// Writes one dictionary entry of an `@Observable` object only when it differs.
/// A subscript write always notifies observers, even when the value is equal, so refresh
/// paths that re-read unchanged rows would otherwise re-render every view.
@MainActor
public func setIfChanged<Root: AnyObject, Value: Equatable>(
    _ root: Root,
    _ keyPath: ReferenceWritableKeyPath<Root, [UUID: Value]>,
    _ id: UUID,
    _ value: Value
) {
    if root[keyPath: keyPath][id] != value {
        root[keyPath: keyPath][id] = value
    }
}
