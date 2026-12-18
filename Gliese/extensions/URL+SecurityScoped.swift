import Foundation
import AppKit

extension URL {
    func accessSecurityScopedResource<Value>(accessor: (URL) throws -> Value) rethrows -> Value {
        let didStartAccessing = startAccessingSecurityScopedResource()
        defer { 
            if didStartAccessing { 
                stopAccessingSecurityScopedResource() 
            }
        }
        return try accessor(self)
    }
    
    func accessSecurityScopedResource<Value>(accessor: (URL) async throws -> Value) async rethrows -> Value {
        let didStartAccessing = startAccessingSecurityScopedResource()
        defer { 
            if didStartAccessing { 
                stopAccessingSecurityScopedResource() 
            }
        }
        return try await accessor(self)
    }
}

extension [URL] {
    func accessSecurityScopedResources<Value>(accessor: ([URL]) async throws -> Value) async rethrows -> Value {
        let didStart = self.map { $0.startAccessingSecurityScopedResource() }
        
        defer {
            for (url, started) in zip(self, didStart) where started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        
        return try await accessor(self)
    }
}

