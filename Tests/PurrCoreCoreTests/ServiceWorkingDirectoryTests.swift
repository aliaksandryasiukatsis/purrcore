import Darwin
import XCTest
@testable import PurrCoreCore

final class ServiceWorkingDirectoryTests: XCTestCase {
    private func suffix(_ path: String, home: String = "/Users/alice") -> String? {
        ServiceWorkingDirectory.suffix(path, homeDirectory: home)
    }

    func testCheckoutLabelsExcludeHomeAndUseAtMostTwoComponents() {
        XCTAssertEqual(suffix("/Users/alice/work/first/api"), "first/api")
        XCTAssertEqual(suffix("/Users/alice/work/second/api/"), "second/api")
        XCTAssertEqual(suffix("/Users/bob/backend"), "backend")
        XCTAssertEqual(suffix("/System/Volumes/Data/Users/bob/backend"), "backend")
        XCTAssertEqual(suffix("/Volumes/ExternalDisk/checkouts/feature-42"), "checkouts/feature-42")
        XCTAssertEqual(suffix("/custom/team/alice/client", home: "/custom/team/alice"), "client")
        XCTAssertEqual(suffix("/private/tmp/code/module_2"), "code/module_2")
    }

    func testPrivateNamesTrashCredentialsHostnamesAndAmbiguousComponentsAreOmitted() {
        for path in ["/", "/Users", "/Users/Alice", "/Users/alice/", "/Users/bob", "/Users/bob/bob-project",
                     "/users/Bob/BOB", "/Users/alice/.Trash/work/web", "/Volumes/Work/.Trashes/501/api",
                     "/home/alice", "/net/server", "/var", "/tmp/../site", "relative/module", "/etc/.",
                     "/tmp/\0ab", "/tmp/bad\n", "/tmp/Alice-Work", "/tmp/localhost", "/tmp/api.example.org",
                     "/tmp/name@work", "/tmp/10.0.0.1", "/tmp/branch?key=secret", "/tmp/ghp_ABCxyz123",
                     "/tmp/SuperSecret", "/tmp/FooToken", "/tmp/auth:password", "/tmp/abcdef0123456789",
                     "/tmp/--config", "/tmp/sk-live-ABC", "/tmp/" + String(repeating: "A", count: 28)] {
            XCTAssertNil(suffix(path))
        }
        XCTAssertNil(suffix("/custom/alice", home: "/custom/alice"))
    }

    func testSensitiveAncestorsAndOpaqueCredentialsAreRejectedBeforeTruncation() {
        XCTAssertNil(suffix("/Users/alice/tokens/R7qDm2sP9zLk4wVx8bNt5Q/api"))
        XCTAssertNil(suffix("/Users/alice/vault/r7qdm2sp9zlk4wvx8bnt5q/api"))
        XCTAssertNil(suffix("/Users/alice/developer/r7qdm2sp9zlk4wvx8bnt5q/api"))
        XCTAssertNil(suffix("/Users/alice/developer/R7qDm2sP-9zLk4wVx8bNt5Q/api"))
        XCTAssertNil(suffix("/Users/alice/vault/client/api"))
        for segment in ["token", "Tokens", "secret", "secrets", "password", "passwd", "credentials",
                        "credential", ".ssh", ".gnupg", ".aws", "ghp_abcdefgh", "R7qDm2sP9zLk4wVx8bNt5Q"] {
            XCTAssertNil(suffix("/Users/alice/\(segment)/service/api"), segment)
        }
        XCTAssertNil(suffix("/Users/alice/developer/R7qDm2sP9zLk4wVx8bNt5Q/api"))
        XCTAssertEqual(suffix("/Users/alice/developer/service/api"), "service/api")
    }

    func testPhysicalAndLexicalHomesAreBothRemoved() {
        let resolved = "/Volumes/Work/People/PrivateProfile"
        for home in [resolved, "/Users/alice"] {
            XCTAssertNil(ServiceWorkingDirectory.suffix(home, homeDirectory: "/Users/alice", physicalHome: resolved))
            XCTAssertEqual(ServiceWorkingDirectory.suffix(home + "/site", homeDirectory: "/Users/alice",
                                                           physicalHome: resolved), "site")
            XCTAssertNil(ServiceWorkingDirectory.suffix(home + "/PrivateProfile-app", homeDirectory: "/Users/alice",
                                                         physicalHome: resolved))
        }
        for path in ["//server/work", "/net/server/apps/web", "/Users/ab/ab-dev", "/tmp/ghs_wouldleak"] {
            XCTAssertNil(suffix(path))
        }
    }

    func testStaleListenerIdentityCannotBeReusedByATunnel() {
        let process = ServiceProcess(pid: 31, executableName: "ssh", uid: getuid(), startTime: 1234567, cwdSuffix: "dev/web")
        for failAt in 1...2 {
            var calls = 0
            let result = NetworkServiceTunnels.inspectCandidate(process, reportedName: "ssh", matches: { _ in
                calls += 1
                return calls != failAt
            }, readArguments: { _ in
                XCTAssertEqual(failAt, 2)
                return ["ssh", "-L", "8000:localhost:8080"]
            })
            XCTAssertNil(result)
            XCTAssertEqual(calls, failAt)
        }
    }

    func testOnlySameUserAndSameBirthCanPublish() {
        let before = ProcessIdentity(pid: 34, uid: getuid(), seconds: 42, microseconds: 50)
        let foreign = ProcessIdentity(pid: 34, uid: getuid() &+ 1, seconds: 42, microseconds: 50)
        let reused = ProcessIdentity(pid: 34, uid: getuid(), seconds: 42, microseconds: 51)
        XCTAssertNil(ServiceWorkingDirectory.read(for: foreign, current: { _ in foreign },
                                                  readPath: { _ in XCTFail("foreign cwd read"); return nil }))
        for after in [foreign, reused, nil] {
            XCTAssertNil(ServiceWorkingDirectory.read(for: before, current: { _ in after },
                                                      readPath: { _ in XCTFail("stale PID read"); return nil }))
            var checks = 0
            XCTAssertNil(ServiceWorkingDirectory.read(for: before, current: { _ in
                checks += 1
                return checks == 1 ? before : after
            }, readPath: { _ in "/tmp/test" }))
            XCTAssertEqual(checks, 2)
        }
        XCTAssertEqual(ServiceWorkingDirectory.read(for: before, current: { _ in before },
                                                     readPath: { _ in "/Users/bob/service" }), "service")
        XCTAssertNil(ServiceWorkingDirectory.read(for: before, current: { _ in before }, readPath: { _ in nil }))
    }

    func testNativeCWDDoesNotComeFromArgvOrExecutable() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("checkout-main/backend")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let child = Process(), input = Pipe()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "read line", "token=must-not-be-reported"]
        child.currentDirectoryURL = directory
        child.standardInput = input
        try child.run()
        defer { try? input.fileHandleForWriting.close(); child.waitUntilExit() }
        let row = NetworkServicesInspector.process(pid: child.processIdentifier)
        XCTAssertEqual(row.uid, getuid())
        XCTAssertEqual(row.cwdSuffix, "checkout-main/backend")
        XCTAssertNotNil(row.startTime)
    }
}
