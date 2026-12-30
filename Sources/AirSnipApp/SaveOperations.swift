import AirSnipCore
import AppKit

/// Owns the immutable source independently of its originating window. A retry can
/// only be started after an actual failure; quit observers never issue a write.
@MainActor
final class SaveOperations {
    enum State { case choosing, inFlight, failed }

    private enum Route { case quick, saveAs }

    @MainActor
    private final class Job {
        let id = UUID()
        let permit: SaveCommitPermit
        let complete: (OutputService.SaveResult) -> Void
        var state: State
        var isReporting = false
        var start: ((Route) -> Void)?

        init(_ permit: SaveCommitPermit, route: Route, complete: @escaping (OutputService.SaveResult) -> Void) {
            self.permit = permit
            state = route == .quick ? .inFlight : .choosing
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
    var inFlightCount: Int { jobs.values.filter { $0.state == .inFlight }.count }
    var failedCount: Int { jobs.values.filter { $0.state == .failed }.count }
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
    func cancelQuit() {
        observer = nil
        quitting = false
    }

    func abandonAllForForceQuit() {
        observer = nil
        quitting = true
        let existing = Array(jobs.values)
        jobs.removeAll()
        for job in existing {
            job.start = nil
            job.permit.onInvalidate = nil
            job.permit.invalidate()
        }
        OutputService.cancelUnconfirmedPanels()
    }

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
        job.start?(.saveAs)
    }

    func abandon(_ id: UUID) {
        if let job = jobs[id], job.state == .failed {
            job.permit.invalidate()
        }
    }

    func save(
        image: CGImage,
        scale: Double,
        config: AirSnipConfig,
        forceDialog: Bool,
        permit: SaveCommitPermit = SaveCommitPermit(),
        deferred: Bool = false,
        choose: OutputService.ChooseSaveDestination? = nil,
        write: OutputService.ImageWriter? = nil,
        report: ((AirSnipConfig, Error) -> Void)? = nil,
        optimized: OutputService.OptimizationReply? = nil,
        completion: @escaping (OutputService.SaveResult) -> Void
    ) {
        guard !quitting, permit.isCurrent() else {
            completion(.cancelled)
            return
        }
        let choose = choose ?? chooseDestination
        let write = write ?? writeOriginal
        let report = report ?? reportFailure
        let initialRoute: Route = !forceDialog && !config.askBeforeSave ? .quick : .saveAs
        let job = Job(permit, route: initialRoute, complete: completion)
        jobs[job.id] = job

        func finishCancelled() {
            self.finish(.cancelled, for: job)
        }
        permit.onInvalidate = { [weak job] in
            guard let job, job.state != .inFlight else { return }
            finishCancelled()
        }

        func fail(_ error: Error) {
            // A failure notification may enter a modal loop. Publish the state first.
            job.state = .failed
            job.isReporting = true
            self.notifyQuit()
            if permit.isCurrent() { report(config, error) }
            job.isReporting = false
            self.finish(.failed, for: job)
        }

        let webPSizeError = ImageEncoder.webPDimensionError(width: image.width, height: image.height)
        let fallsBackToPNG = config.lastSaveFormat == .webp && webPSizeError != nil
        let quickFormat: ExportImageFormat = fallsBackToPNG ? .png : config.lastSaveFormat
        // Keep the lossless behavior of WebP even when the usual PNG settings would quantize colors.
        let quickSmartCompression = config.smartPngCompression && !fallsBackToPNG
        let basename = config.nameStyle.formatBaseName()

        func deliverOriginal(
            to target: SaveTarget,
            selection: OutputService.SavePanelSelection?,
            in directory: URL,
            route: Route
        ) {
            job.state = .inFlight
            let request = OutputService.ImageWriteRequest(
                image: image,
                target: target,
                format: selection?.format ?? quickFormat,
                scale: scale,
                smartPngCompression: selection?.smartPngCompression ?? quickSmartCompression,
                quality: selection?.quality ?? config.pngCompressionQuality,
                permit: permit
            )
            write(request, optimized) { result in
                guard self.jobs[job.id] === job else { return }
                guard permit.isCurrent() else {
                    finishCancelled()
                    return
                }
                switch result {
                case .success(let url):
                    let changes = selection.map {
                        self.preferenceChanges(for: $0, savedAt: url, initialDirectory: directory, config: config)
                    }
                    self.finish(.saved(.init(url: url, updatePreferences: changes)), for: job)
                case .failure(let error):
                    if route == .quick && !self.quitting {
                        job.start?(.saveAs)
                    } else {
                        fail(error)
                    }
                }
            }
        }

        func saveAs(in directory: URL) {
            guard !self.quitting else {
                finishCancelled()
                return
            }
            job.state = .choosing
            let choice = choose.map { $0(config) } ?? OutputService.chooseSaveDestination(
                config: config, directory: directory, previous: permit.previousChoice
            )
            guard let picked = choice, permit.isCurrent(), self.jobs[job.id] === job else {
                finishCancelled()
                return
            }
            permit.previousChoice = picked
            if picked.format == .webp, let webPSizeError {
                fail(webPSizeError)
                return
            }
            guard let target = picked.evidence, target.url == picked.url, picked.format.accepts(picked.url) else {
                fail(CocoaError(.fileWriteInvalidFileName))
                return
            }
            deliverOriginal(to: target, selection: picked, in: directory, route: .saveAs)
        }

        func begin(in directory: URL) {
            guard self.jobs[job.id] === job else { return }
            let quickURL = directory.appendingPathComponent(basename, isDirectory: false).appendingPathExtension(quickFormat.fileExtension)
            job.start = { [weak job] route in
                guard let job, self.jobs[job.id] === job, permit.isCurrent() else {
                    finishCancelled()
                    return
                }
                switch route {
                case .quick:
                    deliverOriginal(to: .quick(quickURL), selection: nil, in: directory, route: .quick)
                case .saveAs:
                    saveAs(in: directory)
                }
            }
            job.start?(initialRoute)
        }

        let start: @MainActor () -> Void = {
            if let custom = OutputService.customSaveDirectory(for: config) {
                begin(in: custom)
            } else {
                let resolve = self.resolveDefaultFolder
                DispatchQueue.global(qos: .userInitiated).async {
                    let directory = resolve(config)
                    RunLoop.onMainCommon { begin(in: directory) }
                }
            }
        }
        if deferred {
            RunLoop.onMainCommon(start)
        } else {
            start()
        }
    }

    private func finish(_ result: OutputService.SaveResult, for job: Job) {
        guard jobs[job.id] === job else { return }
        if case .failed = result {
            job.state = .failed
        } else {
            jobs.removeValue(forKey: job.id)
            job.start = nil
            job.permit.onInvalidate = nil
        }
        job.complete(result)
        notifyQuit()
    }

    private func preferenceChanges(
        for selection: OutputService.SavePanelSelection,
        savedAt url: URL,
        initialDirectory: URL,
        config: AirSnipConfig
    ) -> (inout AirSnipConfig) -> Void {
        { latest in
            if selection.format != config.lastSaveFormat {
                latest.lastSaveFormat = selection.format
            }
            if selection.smartPngCompression != config.smartPngCompression {
                latest.smartPngCompression = selection.smartPngCompression
            }
            if selection.quality != config.pngCompressionQuality {
                latest.pngCompressionQuality = selection.quality
            }
            let folder = url.deletingLastPathComponent().path
            if folder != initialDirectory.path {
                latest.lastSaveDirectory = folder
            }
        }
    }
}
