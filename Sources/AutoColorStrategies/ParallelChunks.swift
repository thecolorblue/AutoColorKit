import Foundation

/// A raw pointer handed to `DispatchQueue.concurrentPerform` workers that write disjoint indices only.
/// Each worker owns exactly the slots of its chunk; the pointer outlives the synchronous `concurrentPerform` call.
package struct DisjointWritePointer<T>: @unchecked Sendable {
    package let base: UnsafeMutablePointer<T>
    package init(_ base: UnsafeMutablePointer<T>) { self.base = base }
}
