import Foundation
import XCTest

final class PublishingWorkflowTests: XCTestCase {
    func testWorkflowParsesAndPublishesOneVerifiedArmArtifactFromLinux() throws {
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
        producers = jobs.select { |_, job| job["steps"].any? { |s| s["uses"].to_s.start_with?("actions/upload-artifact@") } }
        abort "expected one artifact producer" unless producers.length == 1 && Array(publish["needs"]).include?(producers.keys.first)
        upload = producers.values.first["steps"].find { |s| s["uses"].to_s.start_with?("actions/upload-artifact@") }
        download = publish["steps"].find { |s| s["uses"].to_s.start_with?("actions/download-artifact@") }
        abort "artifact name mismatch" unless download && upload["with"]["name"] == download["with"]["name"]
        abort "incomplete artifact" unless upload["with"]["path"].split.sort == %w[PurrCore-macos-arm64.zip latest-main.json]
        script = publish["steps"].map { |s| s["run"] }.join("\n")
        abort "no guard before publishing" unless script.index("sha256sum") < script.index("git tag") &&
          script.index("origin refs/heads/main") < script.index("git tag")
        """#, workflow.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
