import Foundation
import XCTest
@testable import PurrCoreCore

final class NetworkServiceTunnelTests: XCTestCase {
    private let process = ServiceProcess(pid: 987, reportedName: "agent")
    private func ssh(_ args: [String]) -> ServiceTunnel? {
        NetworkServiceTunnels.detect(executable: "ssh", arguments: ["ssh"] + args, process: process)
    }

    func testReadsOnlyArgcArgumentsAndPreservesBoundaries() {
        let args = ["ssh", "-i", "/private my key", "", "-R8080:[::1]:3000"]
        var count = Int32(args.count)
        var bytes = Data(bytes: &count, count: 4)
        bytes.append(contentsOf: "/usr/bin/ssh\0\0\0".utf8)
        bytes.append(contentsOf: (args.joined(separator: "\0") + "\0TOKEN=environment secret\0").utf8)
        XCTAssertEqual(NetworkServiceTunnels.decodeArguments(bytes), args)
        XCTAssertTrue(NetworkServiceTunnels.decodeArguments(Data(bytes.prefix(15))).isEmpty)
    }

    func testRepeatedSSHOptionsIPv6AndPrivacy() throws {
        let model = try XCTUnwrap(ssh(["-fNT", "-i", "/Users/secret person/secret key", "-o", "ProxyCommand=hide",
                                       "-R8080:[::1]:3000", "-R", "[::]:8040:192.168.3.4:5432",
                                       "-R", "9080:private.internal:9010", "-L", "127.0.0.1:18123:db.internal:22",
                                       "-ND1080", "alice@remote.internal", "echo", "-R1:localhost:4444"]))
        XCTAssertEqual(model.routes.map(\.kind), [.sshRemote, .sshRemote, .sshRemote, .sshLocal, .sshDynamic])
        XCTAssertEqual(model.routes.compactMap(\.target).map(\.address), ["[::1]:3000", "192.168.3.4:5432"])
        XCTAssertEqual(model.routes.compactMap(\.frontendPort), [18123, 1080])
        let description = String(reflecting: model)
        for privateText in ["secret", "hide", "internal", "alice", "4444", "9080", "9010"] {
            XCTAssertFalse(description.contains(privateText))
        }
    }

    func testSSHStopsAtRemoteCommandOrDelimiterAndDoesNotInterpretOptionValues() {
        XCTAssertNil(ssh(["--", "-R", "80:127.0.0.1:8000"]))
        XCTAssertNil(ssh(["private@host", "echo", "-D1080"]))
        XCTAssertNil(ssh(["-o", "-D1080", "-i-R8080:127.0.0.1:9000", "host"]))
        XCTAssertNil(ssh(["-R", "99:[::1:3000", "-L", "99999:foo:443", "-D0"]))
        XCTAssertEqual(ssh(["-L1000:db:321", "--", "-D2020"])?.routes.count, 1)
        XCTAssertNil(ssh(["host", "echo -R 9000:localhost:9001"]))
        let afterDestination = ssh(["user@private.invalid", "-D1080", "printf", "-D9999"])
        XCTAssertEqual(afterDestination?.routes.compactMap(\.frontendPort), [1080])
    }

    func testCloudflareIngressSelectsOnlyDirectServicesAndNeverRetainsSecrets() throws {
        let yaml = """
        credentials-file: "/Users/forbidden/user-token.json"
        ingress:
          - hostname: secret.private.example
            originRequest:
              service: http://127.0.0.1:9911
            service: "http://127.0.0.1:4178"
          - service: 'https://alice:badpassword@[::1]:443/private-path?api-key=bad#fragment'
          - service: http://private.internal:9876
          - service: http_status:404
        unrelated:
          - service: http://127.0.0.1:6444
        """
        let model = try XCTUnwrap(NetworkServiceTunnels.detect(executable: "cloudflared",
            arguments: ["cloudflared", "--config", "/private/config.yml", "tunnel", "run"],
            process: process, readConfig: { path in XCTAssertEqual(path, "/private/config.yml"); return yaml }))
        XCTAssertEqual(model.routes.compactMap(\.target).map(\.address), ["127.0.0.1:4178", "[::1]:443"])
        XCTAssertEqual(model.routes.compactMap(\.browserURL).map(\.absoluteString), ["http://127.0.0.1:4178"])
        let description = String(reflecting: model)
        for secret in ["secret", "user-token", "alice", "badpassword", "private", "api-key", "fragment", "9911", "6444"] {
            XCTAssertFalse(description.contains(secret))
        }
    }

    func testCloudflareCatchAllAndUnsupportedInputs() {
        XCTAssertEqual(NetworkServiceTunnels.ingress("ingress:\n- service: https://localhost/").first?.target?.port, 443)
        for value in ["file:///etc/hidden", "!include creds", "*anchor", "tcp://10.1.1.1:22",
                      "http://[::1]:99999", "http://8.8.8.8:53", "http://localhost:0", "http://localhost:",
                      "http://[fe80::1%25private]:8080"] {
            XCTAssertTrue(NetworkServiceTunnels.ingress("ingress:\n- service: \(value)").isEmpty, value)
        }
        XCTAssertTrue(NetworkServiceTunnels.ingress("log:\n  ingress:\n    - service: http://127.0.0.1:80").isEmpty)
    }

    func testRemoteManagedTokenAlwaysWinsAndDoesNotReadFile() throws {
        for args in [["--config", "config.yml", "--token", "top.secret"], ["--token-file=private", "--config=x.yml"], []] {
            let model = try XCTUnwrap(NetworkServiceTunnels.detect(executable: "cloudflared",
                arguments: ["cloudflared"] + args, process: process,
                readConfig: { _ in XCTFail("No local config read for remote-managed agent"); return nil }))
            XCTAssertEqual(model.agentName, "cloudflared")
            XCTAssertFalse(model.hasLocalConfig)
            XCTAssertTrue(model.routes.isEmpty)
            XCTAssertFalse(String(reflecting: model).contains("secret"))
        }
        let unavailable = try XCTUnwrap(NetworkServiceTunnels.detect(executable: "cloudflared",
            arguments: ["cloudflared", "--config=no.yml"], process: process, readConfig: { _ in nil }))
        XCTAssertFalse(unavailable.hasLocalConfig)
        let local = try XCTUnwrap(NetworkServiceTunnels.detect(executable: "cloudflared",
            arguments: ["cloudflared", "--config=yes.yml"], process: process,
            readConfig: { _ in "ingress:\n  - service: tcp://private.internal:22" }))
        XCTAssertTrue(local.hasLocalConfig)
        XCTAssertTrue(local.routes.isEmpty)
        XCTAssertFalse(String(reflecting: local).contains("private.internal"))
    }

    func testPassiveAgentsAndNodeEvidence() {
        for name in ["ngrok", "bore", "frpc", "autossh", "wireguard-go", "zerotier-one", "tor", "caddy",
                     "nginx", "haproxy", "socat", "mitmproxy", "localtunnel", "lt"] {
            let model = NetworkServiceTunnels.detect(executable: name, arguments: [name, "--token", "hidden"], process: process)
            XCTAssertNotNil(model, name)
            XCTAssertEqual(model?.routes.count, 0)
            XCTAssertFalse(String(reflecting: model).contains("hidden"))
        }
        for args in [["node"], ["node", "/usr/bin/other", "lt"], ["node", "-e", "lt"], ["node", "app-localtunnel.js"]] {
            XCTAssertNil(NetworkServiceTunnels.detect(executable: "node", arguments: args, process: process))
        }
        for script in ["/var/hidden/node_modules/localtunnel/bin/lt.js", "/var/hidden/.bin/lt"] {
            XCTAssertEqual(NetworkServiceTunnels.detect(executable: "node", arguments: ["node", script],
                                                       process: process)?.agentName, "localtunnel")
        }
    }

    func testRelativeConfigUsesAgentsWorkingDirectoryAndNeverGuessesWhenMissing() throws {
        var process = NetworkServicesInspector.process(pid: getpid())
        let own = try XCTUnwrap(NetworkServiceTunnels.configPath("./config.yml", in: process))
        XCTAssertTrue(own.hasPrefix("/"))
        XCTAssertTrue(own.hasSuffix("/config.yml"))
        XCTAssertFalse(own.contains("/./"))
        XCTAssertNil(NetworkServiceTunnels.configPath("config.yml", in: ServiceProcess()))
        XCTAssertNil(NetworkServiceTunnels.configPath("config.yml", in: ServiceProcess(pid: getpid())))
        process.startTime = (process.startTime ?? 0) + 1
        XCTAssertNil(NetworkServiceTunnels.configPath("config.yml", in: process))
    }

    func testConfigReadIsBoundedAndRefusesSymlinksTraversalAndNonYAML() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = temp.appendingPathComponent("config")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let config = root.appendingPathComponent("local.yml")
        let contents = "ingress:\n- service: http://localhost:8888"
        try Data(contents.utf8).write(to: config)
        func read(_ path: String) -> String? { NetworkServiceTunnels.readConfig(path, allowedRoots: [root.path]) }
        XCTAssertEqual(read(config.path), contents)
        XCTAssertNil(read(root.path + "/../config/local.yml"))
        let outside = temp.appendingPathComponent("secret.yaml")
        try Data("secret".utf8).write(to: outside)
        XCTAssertNil(read(outside.path))
        let link = root.appendingPathComponent("link.yml")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertNil(read(link.path))
        let directoryLink = root.appendingPathComponent("linkdir")
        try fm.createSymbolicLink(at: directoryLink, withDestinationURL: temp)
        XCTAssertNil(read(directoryLink.path + "/secret.yaml"))
        XCTAssertNil(NetworkServiceTunnels.readConfig(directoryLink.path + "/secret.yaml", allowedRoots: [directoryLink.path]))
        let symlinkAncestor = directoryLink.path + "/config"
        XCTAssertNil(NetworkServiceTunnels.readConfig(symlinkAncestor + "/local.yml", allowedRoots: [symlinkAncestor]))
        let fifo = root.appendingPathComponent("pipe.yaml")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertNil(read(fifo.path))
        XCTAssertNil(read(root.path + "/credentials.json"))
        try Data().write(to: config)
        XCTAssertEqual(read(config.path), "") // readable empty config is not remote-managed
        try Data(repeating: 65, count: 256 * 1024 + 1).write(to: config)
        XCTAssertNil(read(config.path))
    }
}
