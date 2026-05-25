import AppKit
import Foundation
@preconcurrency import LinkPresentation

@MainActor
final class LinkMetadataLoader {
    static let shared = LinkMetadataLoader()
    private var cache: [URL: LPLinkMetadata] = [:]
    private var inflight: [URL: Task<LPLinkMetadata?, Never>] = [:]

    func metadata(for url: URL) async -> LPLinkMetadata? {
        if let cached = cache[url] { return cached }
        if let task = inflight[url] { return await task.value }
        let task = Task<LPLinkMetadata?, Never> {
            let provider = LPMetadataProvider()
            provider.timeout = 8
            do {
                let metadata = try await provider.startFetchingMetadata(for: url)
                return metadata
            } catch {
                return nil
            }
        }
        inflight[url] = task
        let value = await task.value
        inflight[url] = nil
        if let value { cache[url] = value }
        return value
    }
}
