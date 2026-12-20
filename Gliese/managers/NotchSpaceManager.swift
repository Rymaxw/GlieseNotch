import Foundation

class NotchSpaceManager {
    static let shared = NotchSpaceManager()
    let notchSpace: CGSSpace
    
    private init() {
        notchSpace = CGSSpace(level: Int32.max)
    }
}
