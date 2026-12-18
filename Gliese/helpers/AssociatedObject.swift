import Foundation
import ObjectiveC


public struct AssociatedObject<Value: AnyObject> {
    private final class KeyOwner: Sendable {}

    private let keyOwner = KeyOwner()
    private let policy: objc_AssociationPolicy

    public init(_ policy: objc_AssociationPolicy = .OBJC_ASSOCIATION_RETAIN_NONATOMIC) {
        self.policy = policy
    }

    private var key: UnsafeRawPointer {
        UnsafeRawPointer(Unmanaged.passUnretained(keyOwner).toOpaque())
    }

    public subscript<Owner: AnyObject>(_ owner: Owner) -> Value? {
        get { objc_getAssociatedObject(owner, key) as? Value }
        nonmutating set { objc_setAssociatedObject(owner, key, newValue, policy) }
    }
}

extension AssociatedObject: @unchecked Sendable where Value: Sendable {}
