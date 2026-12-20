import Foundation
import AppKit
import UniformTypeIdentifiers

enum TempFileType {
    case data(Data, suggestedName: String?)
    case text(String)
    case url(URL)
}

class TemporaryFileStorageService {
    static let shared = TemporaryFileStorageService()

    private func sanitizedFilename(_ raw: String?, fallback: String) -> String {
        guard let raw, !raw.isEmpty else { return fallback }
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        var name = URL(fileURLWithPath: normalized).lastPathComponent
        name = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(String.init).joined()
        name = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "." || name == ".." {
            return fallback
        }
        return name
    }

    private func isStrictlyInside(_ candidate: URL, parent: URL) -> Bool {
        let resolvedParent = parent.standardizedFileURL.resolvingSymlinksInPath().path
        let resolvedCandidate = candidate.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = resolvedParent.hasSuffix("/") ? resolvedParent : resolvedParent + "/"
        return resolvedCandidate.hasPrefix(prefix)
    }

    func createTempFile(for type: TempFileType) async -> URL? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = self.createTempFile(for: type)
                continuation.resume(returning: result)
            }
        }
    }

    func removeTemporaryFileIfNeeded(at url: URL) {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.resolvingSymlinksInPath()
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()

        guard isStrictlyInside(resolvedURL, parent: tempDirectory) else {
            return
        }

        let folderURL = resolvedURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()

        do {
            try FileManager.default.removeItem(at: resolvedURL)

            if isStrictlyInside(folderURL, parent: tempDirectory) {
                let contents = try FileManager.default.contentsOfDirectory(atPath: folderURL.path)
                if contents.isEmpty {
                    try FileManager.default.removeItem(at: folderURL)
                }
            }
        } catch {
            print("Error: \(error.localizedDescription)")
        }
    }

    private func createTempFile(for type: TempFileType) -> URL? {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
        let uuid = UUID().uuidString

        switch type {
        case .data(let data, let suggestedName):
            let filename = sanitizedFilename(suggestedName, fallback: "\(uuid).dat")
            let dirURL = tempDir.appendingPathComponent(uuid, isDirectory: true)
            let fileURL = dirURL.appendingPathComponent(filename)

            do {
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                guard isStrictlyInside(fileURL, parent: dirURL) else {
                    try? FileManager.default.removeItem(at: dirURL)
                    return nil
                }
                try data.write(to: fileURL, options: .atomic)
                return fileURL
            } catch {
                try? FileManager.default.removeItem(at: dirURL)
                print("Error: \(error)")
                return nil
            }

        case .text(let string):
            let filename = "\(uuid).txt"
            let dirURL = tempDir.appendingPathComponent(uuid, isDirectory: true)
            let fileURL = dirURL.appendingPathComponent(filename)

            guard let data = string.data(using: .utf8) else {
                print("❌ Failed to convert text to data")
                return nil
            }

            do {
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                try data.write(to: fileURL, options: .atomic)
                return fileURL
            } catch {
                try? FileManager.default.removeItem(at: dirURL)
                print("Error: \(error)")
                return nil
            }

        case .url(let url):
            let host = sanitizedFilename(url.host, fallback: uuid)
            let filename = host.hasSuffix(".webloc") ? host : "\(host).webloc"
            let dirURL = tempDir.appendingPathComponent(uuid, isDirectory: true)
            let fileURL = dirURL.appendingPathComponent(filename)

            guard let data = createWeblocData(for: url) else {
                print("❌ Failed to create webloc data")
                return nil
            }

            do {
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                guard isStrictlyInside(fileURL, parent: dirURL) else {
                    try? FileManager.default.removeItem(at: dirURL)
                    return nil
                }
                try data.write(to: fileURL, options: .atomic)
                return fileURL
            } catch {
                try? FileManager.default.removeItem(at: dirURL)
                print("Error: \(error)")
                return nil
            }
        }
    }

    func createZip(from urls: [URL], suggestedName: String? = nil) async -> URL? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = self.createZipSync(from: urls, suggestedName: suggestedName)
                continuation.resume(returning: result)
            }
        }
    }

    private func createZipSync(from urls: [URL], suggestedName: String? = nil) -> URL? {
        guard !urls.isEmpty else { return nil }
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
        let uuid = UUID().uuidString
        let archiveDir = tempDir.appendingPathComponent("zip_\(uuid)", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        } catch {
            print("❌ Failed to create zip archive directory: \(error)")
            return nil
        }

        func runZip(arguments: [String], currentDirectory: URL) -> Bool {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            proc.arguments = arguments
            proc.currentDirectoryURL = currentDirectory
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                return proc.terminationStatus == 0
            } catch {
                print("❌ Failed to run zip: \(error)")
                return false
            }
        }

        if urls.count == 1, let src = urls.first {
            let isDir = (try? src.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let baseName = src.lastPathComponent
            let safeArchiveStem = sanitizedFilename(baseName, fallback: "Archive")
            let archiveName = safeArchiveStem.hasSuffix(".zip") ? safeArchiveStem : "\(safeArchiveStem).zip"
            let archiveURL = archiveDir.appendingPathComponent(archiveName)
            guard isStrictlyInside(archiveURL, parent: archiveDir) else {
                try? FileManager.default.removeItem(at: archiveDir)
                return nil
            }
            let parent = src.deletingLastPathComponent()
            let args = isDir
                ? ["-r", "-q", "-nw", archiveURL.path, "--", baseName]
                : ["-j", "-q", "-nw", archiveURL.path, "--", baseName]
            if runZip(arguments: args, currentDirectory: parent) {
                return archiveURL
            }
            try? FileManager.default.removeItem(at: archiveDir)
            return nil
        }

        let stagingDir = tempDir.appendingPathComponent("zip_stage_\(uuid)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            try? FileManager.default.removeItem(at: archiveDir)
            print("❌ Failed to create zip staging directory: \(error)")
            return nil
        }
        defer {
            try? FileManager.default.removeItem(at: stagingDir)
        }

        var copiedAny = false
        for src in urls {
            let safeName = sanitizedFilename(src.lastPathComponent, fallback: UUID().uuidString)
            var dest = stagingDir.appendingPathComponent(safeName)
            if FileManager.default.fileExists(atPath: dest.path) {
                dest = stagingDir.appendingPathComponent("\(UUID().uuidString)_\(safeName)")
            }
            guard isStrictlyInside(dest, parent: stagingDir) else { continue }
            do {
                try FileManager.default.copyItem(at: src, to: dest)
                copiedAny = true
            } catch {
                print("⚠️ Failed to copy \(src.path) to staging dir: \(error)")
            }
        }

        guard copiedAny else {
            try? FileManager.default.removeItem(at: archiveDir)
            return nil
        }

        var archiveName = sanitizedFilename(suggestedName, fallback: "Archive.zip")
        if !archiveName.lowercased().hasSuffix(".zip") {
            archiveName += ".zip"
        }
        let archiveURL = archiveDir.appendingPathComponent(archiveName)
        guard isStrictlyInside(archiveURL, parent: archiveDir) else {
            try? FileManager.default.removeItem(at: archiveDir)
            return nil
        }
        let args = ["-r", "-q", "-nw", archiveURL.path, "--", "."]
        if runZip(arguments: args, currentDirectory: stagingDir) {
            return archiveURL
        }
        try? FileManager.default.removeItem(at: archiveDir)
        return nil
    }

    private func createWeblocData(for url: URL) -> Data? {
        let plist: [String: String] = ["URL": url.absoluteString]
        return try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }
}
