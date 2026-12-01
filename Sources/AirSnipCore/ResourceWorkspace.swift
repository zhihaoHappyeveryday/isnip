import Darwin
import Foundation
import ImageIO

/// Each operation registers just its own directory, including those on removable volumes.
/// Ordinary work uses a locked marker. A modal operation can instead register its process birth identity.
package final class ResourceWorkspace: @unchecked Sendable {
    package enum Ownership { case lockedMarker, processLifetime }

    package struct ProcessOwner: Codable, Equatable {
        let pid: pid_t
        let seconds: UInt64
        let microseconds: UInt64

        package static func identify(_ pid: pid_t) -> Self? {
            guard pid > 0 else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            return Self(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
        }

        package var isGone: Bool {
            if let current = Self.identify(pid) { return current != self }
            // Inaccessible is not the same as dead.
            return pid > 0 && kill(pid, 0) == -1 && errno == ESRCH
        }
    }

    struct Registration: Codable {
        let root: URL
        let prefix: String
        let id: UUID
        let device: Int32
        let inode: UInt64
        var processOwner: ProcessOwner? = nil
        var volumeUUID: String?
        var relativeDirectory: String?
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

    package convenience init(root: URL, prefix: String, ownership: Ownership = .lockedMarker) throws {
        try self.init(root: root, prefix: prefix, registry: Self.defaultRegistry, ownership: ownership)
    }

    init(root: URL, prefix: String, registry: URL, ownership: Ownership = .lockedMarker) throws {
        guard !prefix.isEmpty, !prefix.contains("/") else { throw CocoaError(.fileWriteInvalidFileName) }
        let fm = FileManager.default, id = UUID()
        let root = root.resolvingSymlinksInPath()
        let dir = root.appendingPathComponent(prefix + id.uuidString)
        try fm.createDirectory(at: registry, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var fd: Int32 = -1
        do {
            var st = stat()
            guard lstat(dir.path, &st) == 0 else { throw CocoaError(.fileWriteUnknown) }
            var registration = Registration(root: root, prefix: prefix, id: id, device: st.st_dev, inode: st.st_ino)
            if let volume = Self.volume(at: dir) {
                registration.volumeUUID = volume.id
                let parts = dir.standardizedFileURL.pathComponents
                let base = volume.root.standardizedFileURL.pathComponents
                if parts.starts(with: base) {
                    registration.relativeDirectory = parts.dropFirst(base.count).joined(separator: "/")
                }
            }
            switch ownership {
            case .lockedMarker:
                fd = open(dir.appendingPathComponent(".isnip-owner").path, O_RDWR | O_CLOEXEC | O_EXCL | O_CREAT | O_NOFOLLOW, 0o600)
                guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteUnknown) }
            case .processLifetime:
                guard let owner = ProcessOwner.identify(getpid()) else { throw CocoaError(.fileWriteUnknown) }
                registration.processOwner = owner
            }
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

    private static func volume(at url: URL) -> (id: String, root: URL)? {
        guard let resource = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey]),
              let id = resource.volumeUUIDString, let root = resource.volume else { return nil }
        return (id, root)
    }

    deinit {
        var st = stat()
        if lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == geteuid(), st.st_ino == identity.inode,
           identity.volumeUUID.map({ Self.volume(at: url)?.id == $0 }) ?? (st.st_dev == identity.device),
           (try? FileManager.default.removeItem(at: url)) != nil {
            try? FileManager.default.removeItem(at: record)
        }
        if marker >= 0 { close(marker) }
    }

    package static func cleanOrphans() { cleanOrphans(in: defaultRegistry) }
    static func cleanOrphans(in registry: URL, volume: (URL) -> (id: String, root: URL)? = volume(at:),
                             mounts: () -> [URL] = { FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? [] }) {
        let fm = FileManager.default
        for record in (try? fm.contentsOfDirectory(at: registry, includingPropertiesForKeys: nil)) ?? [] {
            guard let data = try? Data(contentsOf: record), let entry = try? JSONDecoder().decode(Registration.self, from: data),
                  record.lastPathComponent == entry.id.uuidString + ".json", !entry.prefix.contains("/"), entry.root.isFileURL else { continue }
            var dir = entry.directory
            if let uuid = entry.volumeUUID, volume(dir)?.id != uuid {
                guard let relative = entry.relativeDirectory, !relative.hasPrefix("/"),
                      !relative.split(separator: "/").contains(".."),
                      let mount = mounts().first(where: { volume($0)?.id == uuid }) else { continue }
                dir = mount.appendingPathComponent(relative)
                guard dir.lastPathComponent == entry.directory.lastPathComponent, volume(dir)?.id == uuid else { continue }
            }
            var st = stat()
            guard lstat(dir.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == geteuid(),
                  st.st_ino == entry.inode, entry.volumeUUID != nil || st.st_dev == entry.device else { continue }
            var marker: Int32 = -1
            defer { if marker >= 0 { close(marker) } }
            if let owner = entry.processOwner {
                guard owner.isGone else { continue }
            } else {
                marker = open(dir.appendingPathComponent(".isnip-owner").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
                guard marker >= 0, flock(marker, LOCK_EX | LOCK_NB) == 0 else { continue }
            }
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
