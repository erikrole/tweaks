import Foundation

/// Finder proxies menu items across processes, dropping `representedObject`. A menu
/// item carries only an integer tag; this keeps what that tag meant when the menu was
/// built, so a later menu (with another selection) cannot change an earlier action.
/// Bounded: the oldest entries are forgotten first.
public struct MenuRequestTags<Value> {
    public static var firstTag: Int { 1000 }
    public let capacity: Int
    private var values: [Int: Value] = [:]
    private var order: [Int] = []
    private var nextTag = MenuRequestTags.firstTag

    public init(capacity: Int = 64) {
        self.capacity = max(1, capacity)
    }

    init(capacity: Int, startingAt tag: Int) {
        self.init(capacity: capacity)
        nextTag = tag
    }

    public var count: Int { values.count }

    /// Stores a snapshot and returns the tag to put on the menu item.
    public mutating func remember(_ value: Value) -> Int {
        if nextTag == Int.max {
            nextTag = Self.firstTag
            values.removeAll()
            order.removeAll()
        }
        let tag = nextTag
        nextTag += 1
        values[tag] = value
        order.append(tag)
        while order.count > capacity { values.removeValue(forKey: order.removeFirst()) }
        return tag
    }

    public func value(for tag: Int) -> Value? { values[tag] }
}
