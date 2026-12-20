import Foundation
import Testing
@testable import GlieseCore

@Suite("AtomicFloat32 lock-free storage")
struct AtomicFloat32Tests {
    @Test("loads initial value and stores updated float bit patterns")
    func loadAndStore() {
        let box = AtomicFloat32(0.25)
        #expect(box.load() == 0.25)
        box.store(0.0)
        #expect(box.load() == 0.0)
        box.store(0.875)
        #expect(box.load() == 0.875)
    }

    @Test("supports concurrent readers and writers without trapping")
    func concurrentAccess() async {
        let box = AtomicFloat32(0.0)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for i in 0..<2000 {
                    box.store(Float(i) / 2000.0)
                }
            }
            group.addTask {
                for _ in 0..<2000 {
                    let v = box.load()
                    #expect(v >= 0.0 && v <= 1.0)
                }
            }
        }
    }
}
