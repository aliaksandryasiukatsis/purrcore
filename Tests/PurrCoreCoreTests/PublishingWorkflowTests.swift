import Foundation
import XCTest

final class PublishingWorkflowTests: XCTestCase {
    func testWorkflowParsesAndPublishesBothVerifiedArtifactsFromLinux() throws {
        let workflow = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".github/workflows/ci.yml")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ruby")
        process.arguments = ["-ryaml", "-e", #"""
        jobs = YAML.safe_load(File.read(ARGV.first)).fetch("jobs")
        jobs.values.flat_map { |j| j.fetch("steps") }.each do |step|
          next unless step["run"]
          abort "invalid shell syntax" unless system("/bin/bash", "-n", "-c", step["run"])
        end
        publish = jobs.fetch("publish-latest")
        abort "extra macOS runner" unless publish["runs-on"] == "ubuntu-latest"
        abort "missing main guard" unless publish["if"].include?("workflow_dispatch") && publish["if"].include?("refs/heads/main")
        { "build" => ["x86_64", "latest-main-x86_64.json"], "build-macos-26" => ["arm64", "latest-main.json"] }.each do |job, (arch, manifest)|
          abort "missing producer" unless publish["needs"].include?(job)
          upload = jobs.fetch(job)["steps"].find { |s| s["uses"].to_s.start_with?("actions/upload-artifact@") }
          abort "missing upload" unless upload && upload["with"]["name"] == "rolling-#{arch}"
          abort "missing download" unless publish["steps"].any? { |s|
            s["uses"].to_s.start_with?("actions/download-artifact@") && s["with"]["name"] == "rolling-#{arch}"
          }
          abort "incomplete artifact" unless upload["with"]["path"].split.sort == ["PurrCore-macos-#{arch}.zip", manifest]
        end
        script = publish["steps"].map { |s| s["run"] }.join("\n")
        abort "no guard before publishing" unless script.index("sha256sum") < script.index("git tag") &&
          script.index("origin refs/heads/main") < script.index("git tag")
        """#, workflow.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
