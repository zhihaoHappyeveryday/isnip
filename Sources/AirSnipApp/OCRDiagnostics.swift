import AirSnipCore
import CoreML
import Foundation
import OSLog
import Vision

/// The only error representation allowed in worker metadata, logs and clipboard diagnostics.
struct OCRDiagnosticIssue: Codable, Sendable {
    enum Stage: String, Codable {
        case execution, deviceQuery, noStages, unsupportedCPU, assignment, languageQuery, missingLanguage
    }

    enum ComputeStage: String, Codable {
        case main, postProcessing, other

        init(_ value: String) {
            switch VNComputeStage(rawValue: value) {
            case .main: self = .main
            case .postProcessing: self = .postProcessing
            default: self = .other
            }
        }
    }

    struct Cause: Codable, Sendable {
        enum Domain: String, Codable {
            case wrapper = "iSnip.OCR"
            case CR, VN, ML, POSIX, Cocoa, other
        }

        let domain: Domain
        let code: Int?

        init(_ cause: OCRIssue.Cause) {
            switch cause.domain {
            case "iSnip.OCR": domain = .wrapper
            case "TextRecognition.CRImageReaderError": domain = .CR
            case VNErrorDomain: domain = .VN
            case MLModelErrorDomain: domain = .ML
            case NSPOSIXErrorDomain: domain = .POSIX
            case NSCocoaErrorDomain: domain = .Cocoa
            default: domain = .other
            }
            code = domain == .other ? nil : cause.code
        }

        var label: String {
            guard domain != .other, let code else { return domain.rawValue }
            return "\(domain.rawValue)/\(code)"
        }
    }

    let tier: OCRIssue.Tier
    let stage: Stage
    private var compute: ComputeStage?
    let causes: [Cause]

    init(_ issue: OCRIssue) {
        tier = issue.tier
        switch issue.stage {
        case .execution: stage = .execution
        case .deviceQuery: stage = .deviceQuery
        case .noStages: stage = .noStages
        case .unsupportedCPU(let value):
            stage = .unsupportedCPU
            compute = ComputeStage(value)
        case .assignment(let value):
            stage = .assignment
            compute = ComputeStage(value)
        case .languageQuery: stage = .languageQuery
        case .missingLanguage: stage = .missingLanguage
        }
        causes = issue.causes.prefix(6).map(Cause.init)
    }

    var label: String {
        let device = compute.map { "." + $0.rawValue } ?? ""
        return "\(tier.rawValue).\(stage.rawValue)\(device):" + causes.map(\.label).joined(separator: ">")
    }
}

struct OCRWorkerReport: Sendable {
    enum Frame: String { case notStarted, missing, invalid, mismatch, failure, complete }
    enum Exit: String { case notStarted, zero, nonzero, signal }
    var pid: pid_t?
    var frame = Frame.notStarted
    var exit = Exit.notStarted
    var sendMS: UInt64?
    var childMS: UInt64?
    var exitMS: UInt64?
    var issues: [OCRDiagnosticIssue] = []
}

@MainActor
final class OCRDiagnostics {
    enum Route: String { case main, candidate, direct, cooldown }
    enum Action: String { case main, rescue, direct, cooldown, stopped, cancelled }
    enum Scan: String { case skipped, pending, hit, empty, failed }
    enum Probe: String { case skipped, passed, missing, inconclusive, failed }

    private static let logger = Logger(subsystem: "io.zzusec.airsnip", category: "OCR")
    private static let system: String = {
        let info = Bundle.main.infoDictionary
        func version(_ key: String, pattern: String) -> String {
            guard let value = info?[key] as? String, value.utf8.count < 48,
                  value.range(of: pattern, options: .regularExpression) != nil else { return "unknown" }
            return value
        }
        let release = version("CFBundleShortVersionString", pattern: #"^\d+\.\d+\.\d+(-beta-\d+)?$"#)
        let build = version("CFBundleVersion", pattern: #"^\d+$"#)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var bytes = [CChar](repeating: 0, count: 64)
        var size = bytes.count
        let kernel = sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 ? String(cString: bytes) : "unknown"
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return "iSnip=\(release)/\(build) macOS=\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)/\(kernel) arch=\(arch) pid=\(getpid())"
    }()

    nonisolated init() {}

    var route = Route.main
    var action = Action.main
    var scan = Scan.skipped
    var probe = Probe.skipped
    var mainIssues: [OCRDiagnosticIssue] = []
    var probeIssues: [OCRDiagnosticIssue] = []
    var volume: OCRVolume?
    var reason: OCRWorkerError?
    var failures = 0
    var worker = OCRWorkerReport()
    var mainMS: UInt64?
    var probeMS: UInt64?
    var workerMS: UInt64?
    private(set) var summary: String?

    static func record(_ message: String) {
        logger.info("\(message, privacy: .public)")
    }

    nonisolated static func elapsed(_ start: UInt64) -> UInt64 {
        (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    func record(_ failure: OCRRecovery.Failure) {
        reason = failure.reason
        failures = failure.count
        volume = failure.volume
    }

    func finish(log: (String) -> Void) {
        guard action != .main || !mainIssues.isEmpty || probe != .skipped || scan != .skipped else { return }
        let capacity: String
        if let volume {
            capacity = volume.isLow ? "low" : volume.available == nil && volume.important == nil ? "unknown" : "normal"
        } else {
            capacity = "unchecked"
        }
        func ms(_ time: UInt64?) -> String { time.map(String.init) ?? "skipped" }
        func issues(_ values: [OCRDiagnosticIssue]) -> String { values.map(\.label).joined(separator: ",") }
        let message = [
            Self.system, "workerPID=\(worker.pid.map(String.init) ?? "notStarted")",
            "route=\(route.rawValue) action=\(action.rawValue) failures=\(failures) capacity=\(capacity)",
            "main=\(issues(mainIssues)) probe=\(probe.rawValue):\(issues(probeIssues)) scan=\(scan.rawValue)",
            "protocol=\(OCRWire.version) frame=\(worker.frame.rawValue) exit=\(worker.exit.rawValue)",
            "worker=\(issues(worker.issues)) reason=\(reason?.rawValue ?? "none")",
            "ms main=\(ms(mainMS)) probe=\(ms(probeMS)) worker=\(ms(workerMS)) send=\(ms(worker.sendMS)) child=\(ms(worker.childMS)) exit=\(ms(worker.exitMS))"
        ].joined(separator: " ")
        summary = message
        log(message)
    }
}
