import AirSnipCore
import Foundation

struct OCRVolume: Equatable, Sendable {
    let available: Int64?
    let important: Int64?

    // A hint only. Purgeable space can make the two estimates disagree.
    var isLow: Bool {
        [available, important].compactMap { $0 }.contains { $0 >= 0 && $0 < 1_024 * 1_024 * 1_024 }
    }

    func advice(writeFailed: Bool) -> OCRStorageAdvice? {
        if writeFailed { return .full }
        return isLow ? .low : nil
    }

    static func current() async -> Self {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        let values = try? root?.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        return Self(available: values?.volumeAvailableCapacity.map(Int64.init), important: values?.volumeAvailableCapacityForImportantUsage)
    }

    static func writeFailed(_ error: Error) -> Bool {
        OCRIssue.history(of: error).contains { issue in
            issue.causes.contains {
                ($0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOSPC))
                    || ($0.domain == NSCocoaErrorDomain && $0.code == NSFileWriteOutOfSpaceError)
            }
        }
    }
}

enum OCRStorageAdvice {
    case low, full

    func message(in language: AppLanguage) -> String {
        switch self {
        case .low:
            return L10n.tr("存储空间偏低，可能影响系统识别模型加载。请释放空间后重试。",
                           "Storage is low and may affect text recognition. Free up space and retry.", in: language)
        case .full:
            return L10n.tr("存储空间不足。请释放空间后重试。", "Not enough storage. Free up space and retry.", in: language)
        }
    }

    static func openSettings(in language: AppLanguage, open: (URL) -> Bool) -> String? {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage"), open(url) { return nil }
        return L10n.tr("系统设置 → 通用 → 存储空间", "System Settings → General → Storage", in: language)
    }
}
