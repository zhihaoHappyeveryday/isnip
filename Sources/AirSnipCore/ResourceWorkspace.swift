import Darwin
import Foundation
import ImageIO

/// Each operation registers just its own directory, including those on removable volumes.
/// A locked marker distinguishes a live owner from debris, independently of PID reuse.
package final class ResourceWorkspace: @unchecked Sendable {
    struct Registration: Codable {
        let root: URL
        let prefix: String
        let id: UUID
        let device: Int32
        let inode: UInt64
        var directory: URL { root.appendingPathComponent(prefix + id.uuidString, isDirectory: true) }
    }
    private static var defaultRegistry: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("io.zzusec.airsnip/temporary-owners", isDirectory: true)
    }
    package let url: URL
    private let identity: Registration
    private let marker: Int32
    private let record: URL

    package convenience init(root: URL, prefix: String) throws {
        try self.init(root: root, prefix: prefix, registry: Self.defaultRegistry)
    }

    init(root: URL, prefix: String, registry: URL) throws {
        guard !prefix.isEmpty, !prefix.contains("/") else { throw CocoaError(.fileWriteInvalidFileName) }
        let fm = FileManager.default, id = UUID()
        let root = root.resolvingSymlinksInPath()
        let dir = root.appendingPathComponent(prefix + id.uuidString)
        try fm.createDirectory(at: registry, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let lock = dir.appendingPathComponent(".isnip-owner")
        let fd = open(lock.path, O_RDWR | O_CLOEXEC | O_EXCL | O_CREAT | O_NOFOLLOW, 0o600)
        do {
            var st = stat()
            guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0, lstat(dir.path, &st) == 0 else { throw CocoaError(.fileWriteUnknown) }
            let registration = Registration(root: root, prefix: prefix, id: id, device: st.st_dev, inode: st.st_ino)
            record = registry.appendingPathComponent(id.uuidString + ".json")
            try JSONEncoder().encode(registration).write(to: record, options: .atomic)
            self.identity = registration
            self.url = dir
            self.marker = fd
        } catch {
            if fd >= 0 { close(fd) }
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    deinit {
        var st = stat()
        if lstat(url.path, &st) == 0, st.st_dev == identity.device, st.st_ino == identity.inode,
           (try? FileManager.default.removeItem(at: url)) != nil {
            try? FileManager.default.removeItem(at: record)
        }
        close(marker)
    }

    package static func cleanOrphans() { cleanOrphans(in: defaultRegistry) }
    static func cleanOrphans(in registry: URL) {
        let fm = FileManager.default
        for record in (try? fm.contentsOfDirectory(at: registry, includingPropertiesForKeys: nil)) ?? [] {
            guard let data = try? Data(contentsOf: record), let entry = try? JSONDecoder().decode(Registration.self, from: data),
                  record.lastPathComponent == entry.id.uuidString + ".json", !entry.prefix.contains("/"), entry.root.isFileURL else { continue }
            let dir = entry.directory
            var st = stat()
            guard lstat(dir.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == geteuid(),
                  st.st_dev == entry.device, st.st_ino == entry.inode else { continue }
            let fd = open(dir.appendingPathComponent(".isnip-owner").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { continue }
            if (try? fm.removeItem(at: dir)) != nil { try? fm.removeItem(at: record) }
        }
    }
}

package enum PixelCost {
    package static let budget = 256 * 1024 * 1024

    package static func decodedEstimate(_ source: CGImageSource) -> Int? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let depth = props[kCGImagePropertyDepth] as? Int ?? 8
        guard width > 0, depth > 0, depth <= 64, width <= Int.max / 32 else { return Int.max }
        return bytes(width: width, height: height, stride: width * 4 * ((depth + 7) / 8)) ?? Int.max
    }

    package static func bytes(width: Int, height: Int, stride: Int) -> Int? {
        guard width > 0, height > 0, stride >= 0, width <= Int.max / 4 else { return nil }
        let (bytes, overflow) = max(stride, width * 4).multipliedReportingOverflow(by: height)
        return overflow ? nil : bytes
    }
}
