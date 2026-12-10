import AirSnipCore
import AppKit
import UniformTypeIdentifiers

extension ExportImageFormat {
    var contentType: UTType {
        switch self {
        case .jpeg: return .jpeg
        case .png: return .png
        case .webp: return .webP
        }
    }
    func accepts(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == fileExtension || (self == .jpeg && ext == "jpeg")
    }
}

/// The adapter configures the same controls and delegate for native and isolated panels.
@MainActor
protocol SavePanelSurface: AnyObject {
    var panelTitle: String { get set }
    var canCreateDirectories: Bool { get set }
    var isExtensionHidden: Bool { get set }
    var allowsOtherFileTypes: Bool { get set }
    var nameFieldStringValue: String { get set }
    var directoryURL: URL? { get set }
    var allowedContentTypes: [UTType] { get set }
    var delegate: (any NSOpenSavePanelDelegate)? { get set }
    var accessoryView: NSView? { get set }
    var url: URL? { get }
    func runModal() -> NSApplication.ModalResponse
    func cancel(_ sender: Any?)
}

extension NSSavePanel: SavePanelSurface {
    var panelTitle: String {
        get { title ?? "" }
        set { title = newValue }
    }
}

/// Checks the final Save As choice against the inspection result available at confirmation.
@MainActor
final class PanelEvidence: NSObject, NSOpenSavePanelDelegate {
    typealias Read = (URL, @escaping @MainActor (SaveTarget?) -> Void) -> Void
    private let read: Read
    private var generation = UUID()
    private var url: URL?
    var format: ExportImageFormat = .png
    private var ready: SaveTarget?
    private var directoryEvidence: SaveTarget?
    private var confirmed: SaveTarget?

    init(read: @escaping Read = { url, receive in
        DispatchQueue.global(qos: .userInitiated).async {
            let result = SaveTarget.inspect(url)
            RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { receive(result) } }
        }
    }) {
        self.read = read
    }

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
            if let result { self.directoryEvidence = result }
        }
    }
    func confirm(_ candidate: URL?, format: ExportImageFormat) {
        guard let candidate, format.accepts(candidate) else { confirmed = nil; return }
        let fileEvidence = url == candidate && self.format == format ? ready : nil
        // A quick rename can outrun the file probe. The same verified directory
        // allows creating the confirmed name, but never replacing an existing entry.
        confirmed = fileEvidence ?? directoryEvidence?.creatingNewFile(at: candidate)
    }
    func authorized(_ final: URL, format: ExportImageFormat) -> SaveTarget? {
        guard confirmed?.url == final, self.format == format, format.accepts(final) else { return nil }
        return confirmed
    }
    func candidate(directory: URL?, filename: String, format: ExportImageFormat) -> URL? {
        guard !filename.isEmpty, let directory else { return nil }
        let url = directory.appendingPathComponent(filename, isDirectory: false)
        return url.pathExtension.isEmpty ? url.appendingPathExtension(format.fileExtension) : url
    }
    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed ok: Bool) -> String? {
        if let panel = sender as? any SavePanelSurface {
            let next = candidate(directory: panel.directoryURL, filename: filename, format: format)
            if ok {
                confirm(next, format: format)
            } else {
                observe(next, format: format)
            }
        }
        return filename
    }
    func panel(_ sender: Any, didChangeToDirectoryURL directory: URL?) {
        guard let panel = sender as? any SavePanelSurface else { return }
        observe(candidate(directory: directory, filename: panel.nameFieldStringValue, format: format), format: format)
    }
}
