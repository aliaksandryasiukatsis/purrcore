import Darwin
import Foundation

public struct ExternalVolumeHolders: Equatable, Sendable {
    public let names: [String]
    public let hasUnresolvedOwners: Bool

    /// Look up every mounted volume on the selected device, never a parent volume after unplug.
    public static func inspect(_ disk: ExternalSSDHealthReport) -> Self? {
        func attached() -> Bool {
            guard let registry = ExternalRegistry.read(disk.deviceIdentifier) else { return false }
            return disk.id == "\(registry.id):\(disk.deviceIdentifier)"
        }
        let observedAt = Date()
        guard attached(), let volumes = refreshedVolumes(for: disk.deviceIdentifier, plist: ExternalDiskutil.plist),
            attached(), let holders = inspect(volumes: volumes, selfPID: getpid(),
            mounted: { $0.matchesMount() }, list: listPIDs,
            displayName: { ProcessIdentity.displayName(pid: $0, uid: getuid(), observedAt: observedAt) }),
            attached() else { return nil }
        return holders
    }

    static func refreshedVolumes(for disk: String, plist: ([String]) throws -> [String: Any]) -> [ExternalSSDVolume]? {
        guard let listing = try? plist(["list", "-plist", "external", "physical"]),
              ExternalSSDParsing.disks(listing).contains(disk) else { return nil }
        let apfs = try? plist(["apfs", "list", "-plist"])
        let inventory = SSDHealthReader.volumeInventory(for: disk, listing: listing, apfs: apfs, plist: plist)
        return inventory.mountsComplete ? inventory.volumes : nil
    }

    static func inspect(volumes: [ExternalSSDVolume], selfPID: pid_t,
                        mounted: (ExternalSSDVolume) -> Bool, list: (String) -> [pid_t]?,
                        displayName: (pid_t) -> String?) -> Self? {
        let mountedVolumes = volumes.filter { $0.mountPoint != nil }
        guard !mountedVolumes.isEmpty else { return nil }
        var owners = Set<pid_t>()
        for volume in mountedVolumes {
            guard let path = volume.mountPoint, path.hasPrefix("/"), path != "/",
                  !path.contains("\0"), !path.split(separator: "/").contains(".."),
                  mounted(volume), let pids = list(path), mounted(volume) else { return nil }
            owners.formUnion(pids.filter { $0 > 1 && $0 != selfPID })
        }
        let names = owners.compactMap(displayName)
        return Self(names: Set(names).sorted(), hasUnresolvedOwners: names.count != owners.count)
    }

    private static func listPIDs(_ mountPath: String) -> [pid_t]? {
        let flags = UInt32(PROC_LISTPIDSPATH_PATH_IS_VOLUME | PROC_LISTPIDSPATH_EXCLUDE_EVTONLY)
        return readPIDs { buffer, size in
            proc_listpidspath(UInt32(PROC_UID_ONLY), getuid(), mountPath, flags, buffer, size)
        }
    }

    static func readPIDs(_ read: (UnsafeMutableRawPointer?, Int32) -> Int32) -> [pid_t]? {
        let required = Int(read(nil, 0))
        let stride = MemoryLayout<pid_t>.stride
        let limit = 4 * 1024 * 1024 / stride
        guard required >= 0, required % stride == 0, required < limit * stride else { return nil }
        var capacity = min(limit, required / stride + 64)
        for _ in 0..<4 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let bytes = pids.withUnsafeMutableBytes { Int(read($0.baseAddress, Int32($0.count))) }
            guard bytes >= 0, bytes % stride == 0, bytes <= capacity * stride else { return nil }
            if bytes < capacity * stride { return Array(pids.prefix(bytes / stride)) }
            guard capacity < limit else { return nil }
            capacity = min(limit, capacity * 2)
        }
        return nil
    }
}
