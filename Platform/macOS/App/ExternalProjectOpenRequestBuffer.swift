import Foundation

struct ExternalProjectOpenRequestBuffer {
    private(set) var urls: [URL] = []

    @discardableResult
    mutating func append(_ incoming: [URL]) -> Bool {
        var paths = Set(urls.map(\.path))
        var accepted = false
        for url in incoming where url.isFileURL {
            guard let project = FilePanelService.normalizedProjectOpenURL(url) else { continue }
            accepted = true
            if paths.insert(project.path).inserted {
                urls.append(project)
            }
        }
        return accepted
    }

    mutating func takeNext() -> URL? {
        urls.isEmpty ? nil : urls.removeFirst()
    }

    mutating func takeAll() -> [URL] {
        defer { urls.removeAll() }
        return urls
    }
}
