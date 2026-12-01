import AirSnipCore
import AppKit
import UniformTypeIdentifiers

extension ExportImageFormat {
    var contentType: UTType {
        switch self { case .jpeg: return .jpeg; case .png: return .png; case .webp: return .webP }
    }
    func accepts(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == fileExtension || (self == .jpeg && ext == "jpeg")
    }
}

@MainActor
final class PanelEvidence: NSObject, NSOpenSavePanelDelegate {
    typealias Read = (URL, @escaping @MainActor (SaveTarget?) -> Void) -> Void
    private let read: Read
    private var generation = UUID()
    private var url: URL?
    var format: ExportImageFormat = .png
    private var ready: SaveTarget?
    private var confirmed: SaveTarget?

    init(read: @escaping Read = { url, receive in
        DispatchQueue.global(qos: .userInitiated).async {
            let result = SaveTarget.inspect(url)
            RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { receive(result) } }
        }
    }) { self.read = read }

    func observe(_ candidate: URL?, format: ExportImageFormat) {
        guard url != candidate || self.format != format else { return }
        let token = UUID()
        generation = token
        url = candidate
        self.format = format
        ready = nil
        confirmed = nil
        guard let candidate, format.accepts(candidate) else { return }
        read(candidate) { [weak self] result in
            guard let self, self.generation == token else { return }
            self.ready = result
        }
    }
    func confirm(_ candidate: URL?, format: ExportImageFormat) {
        confirmed = url == candidate && self.format == format ? ready : nil
    }
    func authorized(_ final: URL, format: ExportImageFormat) -> SaveTarget? {
        guard confirmed?.url == final, self.format == format, format.accepts(final) else { return nil }
        return confirmed
    }
    func candidate(directory: URL?, filename: String, format: ExportImageFormat) -> URL? {
        guard !filename.isEmpty, let directory else { return nil }
        let url = directory.appendingPathComponent(filename)
        return url.pathExtension.isEmpty ? url.appendingPathExtension(format.fileExtension) : url
    }
    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed ok: Bool) -> String? {
        if ok, let panel = sender as? NSSavePanel { confirm(candidate(directory: panel.directoryURL, filename: filename, format: format), format: format) }
        return filename
    }
    func panel(_ sender: Any, didChangeToDirectoryURL directory: URL?) {
        guard let panel = sender as? NSSavePanel else { return }
        observe(candidate(directory: directory, filename: panel.nameFieldStringValue, format: format), format: format)
    }
}
