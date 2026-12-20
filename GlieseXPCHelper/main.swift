import Darwin
import Foundation

class ServiceDelegate: NSObject, NSXPCListenerDelegate {

    private static let expectedClientExecutable: URL? = {
        let xpcBundleURL = Bundle.main.bundleURL
        let appBundleURL = xpcBundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return Bundle(url: appBundleURL)?.executableURL?.standardizedFileURL.resolvingSymlinksInPath()
    }()

    private func isAuthorizedPeer(_ connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid(),
              connection.effectiveGroupIdentifier == getegid(),
              let expectedExecutable = Self.expectedClientExecutable else {
            return false
        }

        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(connection.processIdentifier, &pathBuffer, UInt32(pathBuffer.count))
        guard length > 0 else { return false }

        let clientPath = String(cString: pathBuffer)
        let clientExecutable = URL(fileURLWithPath: clientPath).standardizedFileURL.resolvingSymlinksInPath()
        return clientExecutable == expectedExecutable
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        guard isAuthorizedPeer(newConnection) else {
            newConnection.invalidate()
            return false
        }

        newConnection.exportedInterface = NSXPCInterface(with: (any BoringNotchXPCHelperProtocol).self)

        let exportedObject = BoringNotchXPCHelper()
        newConnection.exportedObject = exportedObject

        newConnection.resume()

        return true
    }
}

let delegate = ServiceDelegate()

let listener = NSXPCListener.service()
listener.delegate = delegate

listener.resume()
