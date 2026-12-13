import Darwin
import IOKit.pwr_mgt
import XCTest
@testable import PurrCoreCore

final class OnDemandInspectionTests: XCTestCase {
    private func volume(_ path: String?, _ id: String = "disk17s2") -> ExternalSSDVolume {
        .init(id: id, name: "Private volume", mountPoint: path, isWritable: true)
    }

    func testMountedVolumesMergeOwnersWithoutSelfDuplicatesOrFilenames() throws {
        let volumes = [volume("/Volumes/A"), volume(nil), volume("/Volumes/B", "disk17s3")]
        var checks = [String](), resolved = [Int32]()
        let owners = try XCTUnwrap(ExternalVolumeHolders.inspect(volumes: volumes, selfPID: 12,
            mounted: { _ in true }, list: { path in
                checks.append(path)
                return path == "/Volumes/A" ? [-1, 0, 1, 12, 20, 30, 30] : [20, 40, 50]
            }, displayName: { pid in
                resolved.append(pid)
                let humanizer = ProcessHumanizer()
                switch pid {
                case 20: return humanizer.describe(executableName: "Finder", path: "/System/Finder.app/Contents/MacOS/Finder").displayName
                case 30, 40: return humanizer.describe(executableName: "python3", path: "/Users/somebody/private/bin/python3").displayName
                default: return nil
                }
            }))
        XCTAssertEqual(checks, ["/Volumes/A", "/Volumes/B"])
        XCTAssertEqual(resolved.sorted(), [20, 30, 40, 50])
        XCTAssertEqual(owners.names, ["Finder", "Python"])
        XCTAssertTrue(owners.hasUnresolvedOwners)
    }

    func testVolumeBoundariesAndHotUnplugNeverReportFalseEmpty() {
        for invalid in [nil, "", "/", "../other", "/Volumes/../other", "/Volumes/USB\0extra"] {
            XCTAssertNil(ExternalVolumeHolders.inspect(volumes: [volume(invalid)], selfPID: 7,
                mounted: { _ in true }, list: { _ in XCTFail("invalid path queried"); return [] },
                displayName: { _ in nil }))
        }
        let disk = volume("/Volumes/A")
        XCTAssertFalse(volume("/tmp").matchesMount())
        XCTAssertFalse(volume("/").matchesMount())
        for failAt in 1...2 {
            var count = 0
            XCTAssertNil(ExternalVolumeHolders.inspect(volumes: [disk], selfPID: 7, mounted: { _ in
                count += 1
                return count != failAt
            }, list: { _ in [10] }, displayName: { _ in XCTFail("wrong volume"); return "Unexpected" }))
            XCTAssertEqual(count, failAt)
        }
        XCTAssertNil(ExternalVolumeHolders.inspect(volumes: [disk], selfPID: 7, mounted: { _ in true },
            list: { _ in nil }, displayName: { _ in nil }))
        XCTAssertEqual(ExternalVolumeHolders.inspect(volumes: [disk], selfPID: 7, mounted: { _ in true },
            list: { _ in [] }, displayName: { _ in nil }), .init(names: [], hasUnresolvedOwners: false))
    }

    func testHolderLookupRefreshesBothVolumesAndRejectsPartialDiscovery() throws {
        for apfs in [true, false] {
            let ids = ["disk19s1", "disk19s2"]
            let members = ids.map { ["DeviceIdentifier": $0] }
            let store = ["DeviceIdentifier": "disk17s1", "Content": "Apple_APFS"]
            let whole: [String: Any] = ["DeviceIdentifier": "disk17", "Partitions": apfs ? [store] : members]
            let pool: [String: Any] = ["PhysicalStores": [store], "Volumes": members]
            var omitSecond = true
            var failAPFS = false
            func probe(_ arguments: [String]) throws -> [String: Any] {
                switch arguments.first {
                case "list": return ["WholeDisks": ["disk17"], "AllDisksAndPartitions": [whole]]
                case "apfs":
                    if failAPFS { throw SSDHealthReaderError.diskutilTimeout }
                    return ["Containers": apfs ? [pool] : []]
                default:
                    let id = try XCTUnwrap(arguments.last)
                    if id == "disk17s1" { return ["DeviceIdentifier": id, "Content": "Apple_APFS", "MountPoint": ""] }
                    if id == ids[1] && omitSecond { throw SSDHealthReaderError.diskutilTimeout }
                    return ["DeviceIdentifier": id, "FilesystemType": apfs ? "apfs" : "exfat",
                            "MountPoint": id == ids[0] ? "/Volumes/A" : "/Volumes/B"]
                }
            }
            func lookup() -> ExternalVolumeHolders? {
                guard let fresh = ExternalVolumeHolders.refreshedVolumes(for: "disk17", plist: probe) else { return nil }
                return ExternalVolumeHolders.inspect(volumes: fresh, selfPID: 9, mounted: { _ in true },
                    list: { $0 == "/Volumes/B" ? [20] : [] }, displayName: { _ in "Finder" })
            }
            XCTAssertNil(lookup())
            omitSecond = false
            XCTAssertEqual(lookup()?.names, ["Finder"])
            if apfs {
                failAPFS = true
                XCTAssertNil(lookup())
            }
        }
    }

    func testHolderPIDBufferRetriesSaturationWithinLimits() {
        var capacities = [Int32]()
        let pids = ExternalVolumeHolders.readPIDs { buffer, size in
            guard let buffer else { return 4 }
            capacities.append(size)
            if capacities.count < 3 { return size }
            buffer.storeBytes(of: pid_t(42), as: pid_t.self)
            return 4
        }
        XCTAssertEqual(pids, [42])
        XCTAssertEqual(capacities, [260, 520, 1040])
        var fills = 0
        XCTAssertNil(ExternalVolumeHolders.readPIDs { buffer, size in
            guard buffer != nil else { return 0 }
            fills += 1
            return size
        })
        XCTAssertEqual(fills, 4)
        for bad in [-1, 1, 4 * 1024 * 1024] {
            XCTAssertNil(ExternalVolumeHolders.readPIDs { _, _ in Int32(bad) })
        }
        XCTAssertNil(ExternalVolumeHolders.readPIDs { ptr, _ in ptr == nil ? 4 : 3 })
    }

    func testUnnamedReferencesAreNotAnEmptyResult() throws {
        let owners = try XCTUnwrap(ExternalVolumeHolders.inspect(volumes: [volume("/Volumes/A")], selfPID: 7,
            mounted: { _ in true }, list: { _ in [10] }, displayName: { _ in nil }))
        XCTAssertTrue(owners.names.isEmpty)
        XCTAssertTrue(owners.hasUnresolvedOwners)
    }

    func testPIDOwnerResolutionRejectsOtherUIDAndLaterIncarnation() throws {
        let pid = getpid()
        let resolved = try XCTUnwrap(ProcessIdentity.displayName(pid: pid, uid: getuid(), observedAt: Date()))
        XCTAssertFalse(resolved.contains("/"))
        XCTAssertNil(ProcessIdentity.displayName(pid: pid, uid: getuid() &+ 1, observedAt: Date()))
        XCTAssertNil(ProcessIdentity.displayName(pid: pid, uid: nil, observedAt: .distantPast))
        XCTAssertNil(ProcessIdentity.displayName(pid: -1, uid: nil, observedAt: Date()))
    }

    func testSleepCategoriesAreIndependentAndIgnoreUnrelatedActivity() {
        let classify = PowerAssertionClassification.classify
        XCTAssertEqual(classify(["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"]), [.preventsDisplaySleep])
        XCTAssertEqual(classify(["PreventUserIdleSystemSleep", "NoIdleSleepAssertion"]), [.preventsSystemSleep])
        XCTAssertEqual(classify(["PreventSystemSleep"]), [.preventsSystemSleep])
        XCTAssertEqual(classify(["NetworkClientActive"]), [.preventsSystemSleep])
        XCTAssertEqual(classify(["UserIsActive", "BackgroundTask", "unknown"]), [])
    }

    func testSystemSleepRequestIsNotProofOfEffectiveBatteryPolicy() {
        // An AC-only request can remain enabled after unplugging. Report requests, not policy decisions.
        let requests: [NSNumber: [[String: Any]]] = [
            51: [["AssertLevel": 255, "AssertType": "PreventSystemSleep", "AppliesToLimitedPower": false]],
            52: [["AssertLevel": 255, "AssertType": "PreventUserIdleDisplaySleep"]]
        ]
        let owners = PowerAssertionsInspector.owners(requests) { _ in "App" }
        XCTAssertEqual(owners.map(\.kinds), [[.preventsSystemSleep], [.preventsDisplaySleep]])
    }

    func testAssertionOwnersUseOnlyEnabledTypesAndNotRawDetails() {
        func assertion(_ type: String, _ level: Int = 255) -> [String: Any] {
            [kIOPMAssertionTypeKey as String: type, kIOPMAssertionLevelKey as String: level,
             "AssertName": "/Users/alice/private.movie", "Details": "token=123"]
        }
        let processes: [NSNumber: [[String: Any]]] = [
            51: [assertion("PreventUserIdleSystemSleep"), assertion("PreventUserIdleSystemSleep"), assertion("PreventUserIdleDisplaySleep")],
            59: [assertion("PreventUserIdleDisplaySleep"), assertion("PreventUserIdleSystemSleep", 0)],
            66: [assertion("UserIsActive"), assertion("PreventSystemSleep", 0), [:], ["AssertType": "PreventSystemSleep"]],
            72: [assertion("PreventSystemSleep")],
            -1: [assertion("PreventSystemSleep")],
            NSNumber(value: Int64(Int32.max) + 99): [assertion("PreventSystemSleep")]
        ]
        var lookups = [Int32]()
        let owners = PowerAssertionsInspector.owners(processes) { pid in
            lookups.append(pid)
            return [51: "Terminal", 59: "Music"][pid]
        }
        XCTAssertEqual(lookups.sorted(), [51, 59, 72])
        XCTAssertEqual(owners.map(\.displayName), ["Music", "PID 72", "Terminal"])
        XCTAssertEqual(owners.map(\.kinds), [[.preventsDisplaySleep], [.preventsSystemSleep],
                                            [.preventsDisplaySleep, .preventsSystemSleep]])
        XCTAssertFalse(String(describing: owners).contains("private.movie"))
        XCTAssertEqual(PowerAssertionsInspector.owners([:]) { _ in nil }, [])
    }
}
