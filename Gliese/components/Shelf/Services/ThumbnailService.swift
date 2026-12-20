import Foundation
import AppKit
import GlieseCore
import QuickLookThumbnailing
import UniformTypeIdentifiers

actor ThumbnailService {
    static let shared = ThumbnailService()

    private struct CacheKey: Hashable {
        let path: String
        let width: CGFloat
        let height: CGFloat

        init(url: URL, size: CGSize) {
            self.path = url.standardizedFileURL.path
            self.width = size.width
            self.height = size.height
        }
    }

    private var cache: [(key: CacheKey, image: NSImage)] = []
    private var pendingRequests: [CacheKey: Task<NSImage?, Never>] = [:]
    private let thumbnailGenerator = QLThumbnailGenerator.shared

    private init() {}

    func thumbnail(for url: URL, size: CGSize) async -> NSImage? {
        let cacheKey = CacheKey(url: url, size: size)

        if let index = cache.firstIndex(where: { $0.key == cacheKey }) {
            let entry = cache.remove(at: index)
            cache.append(entry)
            return entry.image
        }

        if let pending = pendingRequests[cacheKey] {
            return await pending.value
        }

        let task = Task<NSImage?, Never> {
            await generateQuickLookThumbnail(for: url, size: size)
        }

        pendingRequests[cacheKey] = task
        let thumbnail = await task.value

        if pendingRequests[cacheKey] == task {
            pendingRequests.removeValue(forKey: cacheKey)
            if let thumbnail {
                store(thumbnail, forKey: cacheKey)
            }
        }

        return thumbnail
    }

    func clearCache() {
        cache.removeAll()
        for task in pendingRequests.values {
            task.cancel()
        }
        pendingRequests.removeAll()
    }

    func clearCache(for url: URL) {
        let targetPath = url.standardizedFileURL.path
        cache.removeAll { $0.key.path == targetPath }
        let pendingKeys = pendingRequests.keys.filter { $0.path == targetPath }
        for key in pendingKeys {
            pendingRequests.removeValue(forKey: key)?.cancel()
        }
    }

    private func store(_ image: NSImage, forKey key: CacheKey) {
        cache.removeAll { $0.key == key }
        cache.append((key: key, image: image))
        if cache.count > ShelfPolicy.defaultMaxItems {
            cache.removeFirst(cache.count - ShelfPolicy.defaultMaxItems)
        }
    }

    private func generateQuickLookThumbnail(for url: URL, size: CGSize) async -> NSImage? {
        let scale = await MainActor.run { NSScreen.main?.backingScaleFactor ?? 2.0 }

        return await url.accessSecurityScopedResource { scopedURL in
            NSLog("%@", "🔐 ThumbnailService: obtaining security scope for \(scopedURL.path)")
            let request = QLThumbnailGenerator.Request(
                fileAt: scopedURL,
                size: size,
                scale: scale,
                representationTypes: .all
            )
            request.iconMode = true

            return await withCheckedContinuation { (continuation: CheckedContinuation<NSImage?, Never>) in
                thumbnailGenerator.generateBestRepresentation(for: request) { representation, error in
                    if let rep = representation {
                        NSLog("%@", "🔍 ThumbnailService: generated thumbnail for \(scopedURL.path)")
                        continuation.resume(returning: rep.nsImage)
                    } else {
                        if let err = error {
                            NSLog("%@", "⚠️ ThumbnailService: thumbnail error for \(scopedURL.path): \(err.localizedDescription)")
                        }
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
    }
}

extension QLThumbnailRepresentation {
    var nsImage: NSImage {
        return NSImage(cgImage: self.cgImage, size: self.cgImage.size)
    }
}

extension CGImage {
    var size: NSSize {
        return NSSize(width: self.width, height: self.height)
    }
}
