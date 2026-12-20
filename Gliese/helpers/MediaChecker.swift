import Foundation

final class MediaChecker: Sendable {

    enum MediaCheckerError: Error {
        case missingResources
        case processExecutionFailed
        case timeout
    }

    func checkDeprecationStatus() async throws -> Bool {
        guard let scriptURL = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl"),
              let nowPlayingTestClientPath = Bundle.main.url(forResource: "MediaRemoteAdapterTestClient", withExtension: nil)?.path,
              let frameworkPath = Bundle.main.privateFrameworksPath?.appending("/MediaRemoteAdapter.framework")
        else {
            throw MediaCheckerError.missingResources
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [scriptURL.path, frameworkPath, nowPlayingTestClientPath, "test"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
            let lock = NSLock()
            var finished = false

            func finish(_ result: Result<Bool, Error>) {
                lock.lock()
                guard !finished else {
                    lock.unlock()
                    return
                }
                finished = true
                lock.unlock()
                continuation.resume(with: result)
            }

            let timeoutItem = DispatchWorkItem {
                if process.isRunning {
                    process.terminate()
                    let pid = process.processIdentifier
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                        if process.isRunning && pid > 0 {
                            kill(pid, SIGKILL)
                        }
                    }
                }
                finish(.failure(MediaCheckerError.timeout))
            }

            process.terminationHandler = { proc in
                timeoutItem.cancel()
                finish(.success(proc.terminationStatus == 1))
            }

            do {
                try process.run()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10.0, execute: timeoutItem)
            } catch {
                timeoutItem.cancel()
                process.terminationHandler = nil
                finish(.failure(MediaCheckerError.processExecutionFailed))
            }
        }
    }
}
