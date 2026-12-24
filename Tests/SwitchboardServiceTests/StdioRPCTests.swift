import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// What `StdioRPC.run` stops when its timeout passes or its body fails. The program is a shell that starts a child
/// in its own process group, as a wrapper script starts the server it wraps.
@Suite struct StdioRPCStopTests {
  enum Trigger: String, Sendable {
    /// The program never answers.
    case timeout
    /// The program answers the request with an error, so the body throws.
    case failure
  }

  enum IgnoresSIGTERM: String, CaseIterable, Sendable {
    case nothing, both
    /// The program exits at SIGTERM and its child goes on.
    case child
  }

  @Test(.timeLimit(.minutes(1)), arguments: [Trigger.timeout, .failure], IgnoresSIGTERM.allCases)
  func stoppingTheProgramEndsAChildInItsGroup(trigger: Trigger, ignoring: IgnoresSIGTERM) throws {
    let folder = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let pidFile = "\(folder)/child.pid"
    let trap = "trap '' TERM; "
    let reply = trigger == .failure ? #"echo '{"id":1,"error":{"message":"no"}}'; "# : ""
    // The child writes its pid after its trap is set, and the program answers only after that.
    let child = #"(\#(ignoring == .child ? trap : "")exec /bin/sh -c 'echo $$ > "$PID_FILE"; exec sleep 60') & "#
    let script =
      #"\#(ignoring == .both ? trap : "")\#(child)until [ -s "$PID_FILE" ]; do sleep 0.05; done; \#(reply)wait"#

    #expect(throws: StdioRPC.Failure.self) {
      try StdioRPC.run(
        executable: "/bin/sh", args: ["-c", script], env: ["PID_FILE": pidFile, "PATH": "/usr/bin:/bin"],
        timeout: trigger == .timeout ? 3 : 30, name: "stub"
      ) { rpc in try rpc.request("read", [:]) }
    }

    let text = try String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    let pid = try #require(Int(text))
    defer { kill(pid_t(pid), SIGKILL) }
    #expect(Processes.waitForExit([pid], seconds: 5).isEmpty, "the child \(pid) still runs")
  }
}
