import Foundation
import GlieseAtomics

public final class AtomicFloat32: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<gliese_atomic_u32>

    public init(_ initial: Float) {
        let ptr = UnsafeMutablePointer<gliese_atomic_u32>.allocate(capacity: 1)
        gliese_atomic_u32_init(ptr, initial.bitPattern)
        self.storage = ptr
    }

    deinit {
        storage.deallocate()
    }

    public func load() -> Float {
        Float(bitPattern: gliese_atomic_u32_load_relaxed(storage))
    }

    public func store(_ newValue: Float) {
        gliese_atomic_u32_store_relaxed(storage, newValue.bitPattern)
    }
}
