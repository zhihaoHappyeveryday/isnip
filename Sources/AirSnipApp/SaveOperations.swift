import AirSnipCore
import AppKit

/// Owns the immutable source independently of its originating window. A retry can
/// only be started after an actual failure; quit observers never issue a write.
@MainActor
final class SaveOperations {
    enum State { case choosing, inFlight, failed }
    @MainActor private final class Job {
        let id = UUID()
        let permit: SaveCommitPermit
        var state: State
        var isReporting = false
        var start: ((Bool) -> Void)?
        var complete: (OutputService.SaveResult) -> Void
        init(_ permit: SaveCommitPermit, quick: Bool, complete: @escaping (OutputService.SaveResult) -> Void) {
            self.permit = permit
            state = quick ? .inFlight : .choosing
            self.complete = complete
        }
    }
    var resolveDefaultFolder: @Sendable (AirSnipConfig) -> URL = { OutputService.defaultSaveDirectoryURL(for: $0) }
    var chooseDestination: OutputService.ChooseSaveDestination?
    var writeOriginal: OutputService.ImageWriter = OutputService.writeEncodedImage(using: .shared)
    var reportFailure = OutputService.showSaveFailure

    private var jobs: [UUID: Job] = [:]
    private var observer: ((Bool) -> Void)?
    private(set) var quitting = false
    var activeCount: Int { jobs.values.filter { $0.state != .failed }.count }
    var busy: Bool { jobs.values.contains { $0.state != .failed } }
    var blocksNewEditor: Bool { jobs.values.contains { $0.state != .failed && $0.permit.isCurrent() } }
    func state(of permit: SaveCommitPermit?) -> State? { jobs.values.first { $0.permit === permit }?.state }
    func failedIDs(excluding permit: SaveCommitPermit?) -> [UUID] {
        jobs.values.filter { $0.state == .failed && $0.permit !== permit }.map(\.id)
    }
    var failedIDs: [UUID] { failedIDs(excluding: nil) }

    func beginQuit(_ notify: @escaping (Bool) -> Void) {
        quitting = true
        for job in Array(jobs.values) where job.state == .choosing { job.permit.invalidate() }
        OutputService.cancelUnconfirmedPanels()
        observer = notify
        notifyQuit()
    }
    func cancelQuit() { observer = nil; quitting = false }
    private func notifyQuit() {
        guard let observer else { return }
        let failed = jobs.values.contains { $0.state == .failed }
        guard failed || !busy else { return }
        self.observer = nil
        observer(!failed)
    }

    func resumeIfPending(_ permit: SaveCommitPermit?) -> Bool {
        guard let job = jobs.values.first(where: { $0.permit === permit }) else { return false }
        if job.state == .failed { retry(job.id) }
        return true
    }

    func retry(_ id: UUID) {
        guard !quitting, let job = jobs[id], job.state == .failed, !job.isReporting else { return }
        job.state = .choosing
        job.start?(false)
    }
    func abandon(_ id: UUID) { if let job = jobs[id], job.state == .failed { job.permit.invalidate() } }

    func save(image: CGImage, scale: Double, config: AirSnipConfig, forceDialog: Bool,
              permit: SaveCommitPermit = SaveCommitPermit(), deferred: Bool = false,
              choose: OutputService.ChooseSaveDestination? = nil, write: OutputService.ImageWriter? = nil,
              report: ((AirSnipConfig, Error) -> Void)? = nil, optimized: OutputService.OptimizationReply? = nil,
              completion: @escaping (OutputService.SaveResult) -> Void) {
        guard !quitting, permit.isCurrent() else { completion(.cancelled); return }
        let choose = choose ?? chooseDestination, write = write ?? writeOriginal, report = report ?? reportFailure
        let quick = !forceDialog && !config.askBeforeSave
        let job = Job(permit, quick: quick, complete: completion)
        jobs[job.id] = job
        func finish(_ result: OutputService.SaveResult) {
            guard self.jobs[job.id] === job else { return }
            if case .failed = result { job.state = .failed }
            else { self.jobs.removeValue(forKey: job.id); job.start = nil; permit.onInvalidate = nil }
            job.complete(result)
            self.notifyQuit()
        }
        permit.onInvalidate = { [weak job] in
            guard let job, job.state != .inFlight else { return }
            finish(.cancelled)
        }
        func failed(_ error: Error) {
            // A failure notification may enter a modal loop. Publish the state first.
            job.state = .failed
            job.isReporting = true
            self.notifyQuit()
            if permit.isCurrent() { report(config, error) }
            job.isReporting = false
            finish(.failed)
        }
        let webPSizeError = ImageEncoder.webPDimensionError(width: image.width, height: image.height)
        let fallsBackToPNG = config.lastSaveFormat == .webp && webPSizeError != nil
        let quickFormat: ExportImageFormat = fallsBackToPNG ? .png : config.lastSaveFormat
        // Keep the lossless behavior of WebP even when the usual PNG settings would quantize colors.
        let quickSmartCompression = config.smartPngCompression && !fallsBackToPNG
        let basename = config.nameStyle.formatBaseName()
        func begin(in directory: URL) {
            guard self.jobs[job.id] === job else { return }
            let quickURL = directory.appendingPathComponent(basename, isDirectory: false).appendingPathExtension(quickFormat.fileExtension)
            job.start = { [weak job] useQuick in
                guard let job, self.jobs[job.id] === job, permit.isCurrent() else { finish(.cancelled); return }
                let selection: OutputService.SavePanelSelection?
                let target: SaveTarget
                if useQuick {
                    selection = nil
                    target = .quick(quickURL)
                } else {
                    guard !self.quitting else { finish(.cancelled); return }
                    job.state = .choosing
                    let choice = choose.map { $0(config) } ?? OutputService.chooseSaveDestination(config: config, directory: directory, previous: permit.previousChoice)
                    guard let picked = choice, permit.isCurrent(), self.jobs[job.id] === job else { finish(.cancelled); return }
                    permit.previousChoice = picked
                    if picked.format == .webp, let webPSizeError { failed(webPSizeError); return }
                    guard let evidence = picked.evidence, evidence.url == picked.url, picked.format.accepts(picked.url) else {
                        failed(CocoaError(.fileWriteInvalidFileName)); return
                    }
                    selection = picked
                    target = evidence
                }
                job.state = .inFlight
                write(image, target, selection?.format ?? quickFormat, scale, selection?.smartPngCompression ?? quickSmartCompression,
                      selection?.quality ?? config.pngCompressionQuality, permit, optimized) { result in
                    guard self.jobs[job.id] === job else { return }
                    guard permit.isCurrent() else { finish(.cancelled); return }
                    switch result {
                    case .success(let url):
                        let changes: ((inout AirSnipConfig) -> Void)? = selection.map { selected in
                            { latest in
                                if selected.format != config.lastSaveFormat { latest.lastSaveFormat = selected.format }
                                if selected.smartPngCompression != config.smartPngCompression { latest.smartPngCompression = selected.smartPngCompression }
                                if selected.quality != config.pngCompressionQuality { latest.pngCompressionQuality = selected.quality }
                                let folder = url.deletingLastPathComponent().path
                                if folder != directory.path { latest.lastSaveDirectory = folder }
                            }
                        }
                        finish(.saved(.init(url: url, updatePreferences: changes)))
                    case .failure(let error):
                        if useQuick && !self.quitting { job.start?(false) } else { failed(error) }
                    }
                }
            }
            job.start?(quick)
        }
        let start: @MainActor () -> Void = {
            if let custom = OutputService.customSaveDirectory(for: config) {
                begin(in: custom)
            } else {
                let resolve = self.resolveDefaultFolder
                DispatchQueue.global(qos: .userInitiated).async {
                    let directory = resolve(config)
                    RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { begin(in: directory) } }
                }
            }
        }
        if deferred { RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated(start) } }
        else { start() }
    }
}
