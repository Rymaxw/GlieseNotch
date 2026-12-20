import Foundation
import AppKit
import GlieseCore

@MainActor
final class ShelfStateViewModel: ObservableObject {
    static let shared = ShelfStateViewModel()

    @Published private(set) var items: [ShelfItem] = [] {
        didSet { ShelfPersistenceService.shared.save(items) }
    }

    @Published var isLoading: Bool = false

    var isEmpty: Bool { items.isEmpty }

    private var deferredBookmarkUpdates: [ShelfItem.ID: Data] = [:]
    private var deferredBookmarkUpdateTask: Task<Void, Never>?

    private init() {
        items = ShelfPersistenceService.shared.load()
    }


    func add(_ newItems: [ShelfItem]) {
        guard !newItems.isEmpty else { return }
        var merged = items
        var seen: Set<String> = Set(merged.map { $0.identityKey })
        for it in newItems {
            let key = it.identityKey
            if merged.count < ShelfPolicy.defaultMaxItems && !seen.contains(key) {
                merged.append(it)
                seen.insert(key)
            } else if it.isTemporary {
                it.cleanupStoredData()
            }
        }
        items = merged
    }

    func clearAll() {
        for item in items {
            item.cleanupStoredData()
        }
        items.removeAll()
        Task { await ThumbnailService.shared.clearCache() }
    }

    func remove(_ item: ShelfItem) {
        let removedURL = item.cleanupStoredData()
        items.removeAll { $0.id == item.id }
        if let removedURL, removedURL.isFileURL {
            Task { await ThumbnailService.shared.clearCache(for: removedURL) }
        }
    }

    func updateBookmark(for item: ShelfItem, bookmark: Data) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        if case .file = items[idx].kind {
            items[idx].kind = .file(bookmark: bookmark)
        }
    }

    private func scheduleDeferredBookmarkUpdate(for item: ShelfItem, bookmark: Data) {
        deferredBookmarkUpdates[item.id] = bookmark
        
        deferredBookmarkUpdateTask?.cancel()
        deferredBookmarkUpdateTask = Task { @MainActor [weak self] in
            await Task.yield()
            
            guard !Task.isCancelled, let self = self else { return }
            
            for (itemID, bookmarkData) in self.deferredBookmarkUpdates {
                if let idx = self.items.firstIndex(where: { $0.id == itemID }),
                   case .file = self.items[idx].kind {
                    self.items[idx].kind = .file(bookmark: bookmarkData)
                }
            }
            
            self.deferredBookmarkUpdates.removeAll()
        }
    }


    func load(_ providers: [NSItemProvider]) {
        guard !providers.isEmpty else { return }
        isLoading = true
        Task { [weak self] in
            let dropped = await ShelfDropService.items(from: providers)
            await MainActor.run {
                self?.add(dropped)
                self?.isLoading = false
            }
        }
    }

    func cleanupInvalidItems() {
        let snapshot: [(id: ShelfItem.ID, data: Data)] = items.compactMap { item in
            if case .file(let data) = item.kind {
                return (item.id, data)
            }
            return nil
        }
        guard !snapshot.isEmpty else { return }

        Task { [weak self] in
            guard let self else { return }
            var invalidIDs: Set<ShelfItem.ID> = []
            for entry in snapshot {
                let bookmark = Bookmark(data: entry.data)
                if !(await bookmark.validate()) {
                    invalidIDs.insert(entry.id)
                }
            }
            guard !invalidIDs.isEmpty else { return }

            var removedURLs: [URL] = []
            var isNowEmpty = false
            await MainActor.run {
                var remaining: [ShelfItem] = []
                for item in self.items {
                    if invalidIDs.contains(item.id) {
                        if let url = item.cleanupStoredData(), url.isFileURL {
                            removedURLs.append(url)
                        }
                    } else {
                        remaining.append(item)
                    }
                }
                self.items = remaining
                isNowEmpty = remaining.isEmpty
            }
            if isNowEmpty {
                await ThumbnailService.shared.clearCache()
            } else {
                for url in removedURLs {
                    await ThumbnailService.shared.clearCache(for: url)
                }
            }
        }
    }


    func resolveFileURL(for item: ShelfItem) -> URL? {
        resolveBookmark(for: item) { scheduleDeferredBookmarkUpdate(for: item, bookmark: $0) }
    }

    func resolveAndUpdateBookmark(for item: ShelfItem) -> URL? {
        resolveBookmark(for: item) { updateBookmark(for: item, bookmark: $0) }
    }

    private func resolveBookmark(for item: ShelfItem, onRefresh: (Data) -> Void) -> URL? {
        guard case .file(let bookmarkData) = item.kind else { return nil }
        let result = Bookmark(data: bookmarkData).resolve()
        if let refreshed = result.refreshedData, refreshed != bookmarkData {
            NSLog("%@", "Bookmark for \(item) stale; refreshing")
            onRefresh(refreshed)
        }
        return result.url
    }

    func resolveFileURLs(for items: [ShelfItem]) -> [URL] {
        var urls: [URL] = []
        for it in items {
            if let u = resolveFileURL(for: it) { urls.append(u) }
        }
        return urls
    }
}
