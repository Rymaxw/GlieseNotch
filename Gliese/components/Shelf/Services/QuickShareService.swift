import AppKit
import Foundation
import UniformTypeIdentifiers

struct QuickShareProvider: Identifiable, Hashable, Sendable {
    var id: String
    var imageData: Data?
    var supportsRawText: Bool
}

class QuickShareService: ObservableObject {
    static let shared = QuickShareService()
    
    @Published var availableProviders: [QuickShareProvider] = []
    @Published var isPickerOpen = false
    private var cachedServices: [String: NSSharingService] = [:]
   
    init() {
        Task {
            await discoverAvailableProviders()
        }
    }
    
    @MainActor
    func discoverAvailableProviders() async {
        let finder = ShareServiceFinder()

        // Use simple test items without creating actual temp files
        // This avoids issues with the Share Sheet retaining references to deleted files
        let testItems: [Any] = [
            URL(string:"http://example.com") ?? URL(fileURLWithPath: "/"),
            "Test Text" as NSString
        ]

        let services = await finder.findApplicableServices(for: testItems)

        var providers: [QuickShareProvider] = []

        for svc in services {
            let title = svc.title
            let image = svc.image
            let size = NSSize(width: 24, height: 24)
            let raster = NSImage(size: size, flipped: false) { rect in
                image.draw(in: rect)
                return true
            }
            let imgData = raster.tiffRepresentation
            let supportsRawText = svc.canPerform(withItems: ["Test Text"])
            let provider = QuickShareProvider(id: title, imageData: imgData, supportsRawText: supportsRawText)
            if !providers.contains(provider) {
                providers.append(provider)
                cachedServices[title] = svc
            }
        }
        
        if let idx = providers.firstIndex(where: { $0.id == "AirDrop" }) {
            let ad = providers.remove(at: idx)
            providers.insert(ad, at: 0)
        }

        if !providers.contains(where: { $0.id == "System Share Menu" }) {
            providers.append(QuickShareProvider(id: "System Share Menu", imageData: nil, supportsRawText: true))
        }

        self.availableProviders = providers

    }
    
    @MainActor
    func showFilePicker(for provider: QuickShareProvider, from view: NSView?) async {
        guard !isPickerOpen else {
            print("⚠️ QuickShareService: File picker already open")
            return
        }

        isPickerOpen = true
        SharingStateManager.shared.beginInteraction()

        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.title = "Select Files for \(provider.id)"
        panel.message = "Choose files to share via \(provider.id)"

        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            defer {
                self?.isPickerOpen = false
                SharingStateManager.shared.endInteraction()
            }

            if response == .OK && !panel.urls.isEmpty {
                Task {
                    await self?.shareFilesOrText(panel.urls, using: provider, from: view)
                }
            }
        }

        let response = panel.runModal()
        completion(response)
    }
    
    @MainActor
    func shareFilesOrText(_ items: [Any], using provider: QuickShareProvider, from view: NSView?, cleanupTempURLs: [URL] = []) async {
        let fileURLs = items.compactMap { $0 as? URL }.filter { $0.isFileURL }
        let directService = cachedServices[provider.id].flatMap { $0.canPerform(withItems: items) ? $0 : nil }
        if directService == nil && view == nil {
            for tempURL in cleanupTempURLs {
                TemporaryFileStorageService.shared.removeTemporaryFileIfNeeded(at: tempURL)
            }
            return
        }

        let accessingURLs = fileURLs.filter { $0.startAccessingSecurityScopedResource() }
        let delegate = SharingStateManager.shared.makeDelegate {
            for url in accessingURLs {
                url.stopAccessingSecurityScopedResource()
            }
            for tempURL in cleanupTempURLs {
                TemporaryFileStorageService.shared.removeTemporaryFileIfNeeded(at: tempURL)
            }
        }

        if let svc = directService {
            delegate.markServiceBegan()
            svc.delegate = delegate
            svc.perform(withItems: items)
        } else if let view {
            let picker = NSSharingServicePicker(items: items)
            picker.delegate = delegate
            delegate.markPickerBegan()
            picker.show(relativeTo: .zero, of: view, preferredEdge: .minY)
        }
    }
    
    func shareDroppedFiles(_ providers: [NSItemProvider], using shareProvider: QuickShareProvider, from view: NSView?) async {
        var itemsToShare: [Any] = []
        var tempURLsToCleanup: [URL] = []

        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
               let fileURL = await provider.extractFileURL() {
                let resolvedURL = await resolveShelfItemBookmark(for: fileURL) ?? fileURL
                itemsToShare.append(resolvedURL)
            } else if let webURL = await provider.extractURL() {
                if webURL.isFileURL {
                    let resolvedURL = await resolveShelfItemBookmark(for: webURL) ?? webURL
                    itemsToShare.append(resolvedURL)
                } else {
                    itemsToShare.append(webURL)
                }
            } else if let text = await provider.extractText() {
                if shareProvider.supportsRawText {
                    itemsToShare.append(text)
                } else if let tempTextURL = await TemporaryFileStorageService.shared.createTempFile(for: .text(text)) {
                    itemsToShare.append(tempTextURL)
                    tempURLsToCleanup.append(tempTextURL)
                } else {
                    itemsToShare.append(text)
                }
            } else if let itemFileURL = await provider.extractItem() {
                let resolvedURL = await resolveShelfItemBookmark(for: itemFileURL) ?? itemFileURL
                itemsToShare.append(resolvedURL)
            }
        }

        guard !itemsToShare.isEmpty else { return }
        await shareFilesOrText(itemsToShare, using: shareProvider, from: view, cleanupTempURLs: tempURLsToCleanup)
    }

    private func resolveShelfItemBookmark(for fileURL: URL) async -> URL? {
        let items = await ShelfStateViewModel.shared.items

        for itm in items {
            if let resolved = await ShelfStateViewModel.shared.resolveAndUpdateBookmark(for: itm) {
                if resolved.standardizedFileURL.path == fileURL.standardizedFileURL.path {
                    return resolved
                }
            }
        }
        print("❌ Failed to resolve bookmark for shelf item")
        return nil
    }
}

extension QuickShareProvider {
    static var defaultProvider: QuickShareProvider {
        let svc = QuickShareService.shared

        if let airdrop = svc.availableProviders.first(where: { $0.id == "AirDrop" }) {
            return airdrop
        }
        return svc.availableProviders.first ?? QuickShareProvider(id: "System Share Menu", imageData: nil, supportsRawText: true)
    }
}
