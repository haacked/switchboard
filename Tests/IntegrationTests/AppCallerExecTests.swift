import Foundation
import SwitchboardCore
import Testing

/// A client that connects to sbd's socket and then execs the app keeps its pid, and its pid then runs the
/// `Switchboard` beside sbd. sbd must still refuse it, because the audit token that the kernel recorded at connect
/// names the program that connected, not the app.
@Suite(.blocking(timeLimit: .seconds(120))) struct AppCallerExecTests {
  static let url = "https://example.com/rfcs/flag-evaluations"

  /// Connects, forks, and execs the app in the parent. The child keeps the connection and waits until the exec
  /// closes the pipe's write end, which is close-on-exec. So sbd reads the request only after the client's pid runs
  /// the app. The child then writes the parent's command, as ps shows it, and sbd's reply to `out`.
  static let helper = """
    import os, socket, subprocess, sys

    path, app, line, out = sys.argv[1:5]
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(path)
    parent = os.getpid()
    r, w = os.pipe()
    if os.fork() == 0:
        os.close(w)
        os.read(r, 1)
        command = subprocess.run(
            ["/bin/ps", "-o", "comm=", "-p", str(parent)], capture_output=True, text=True
        ).stdout.strip()
        s.sendall(line.encode() + b"\\n")
        reply = b""
        while not reply.endswith(b"\\n"):
            chunk = s.recv(65536)
            if not chunk:
                break
            reply += chunk
        with open(out + ".tmp", "w") as f:
            f.write(command + "\\n" + reply.decode())
        os.rename(out + ".tmp", out)
        os._exit(0)
    os.close(r)
    os.execv(app, [app])
    """

  @Test func aClientThatExecsTheAppAfterItConnectsCanNotApproveALink() throws {
    let app = "\(Instance.bin)/Switchboard"
    try #require(FileManager.default.isExecutableFile(atPath: app), "no app beside sbd at \(app)")
    let python = try #require(Instance.python)
    let sbd = try Instance()
    let g = try addGroup(sbd, "Flags")
    let added = try decode(
      GroupSummary.self, sbd.sb(["group", "link", "add", "--json", "Flags", Self.url, "--title", "RFC"]))
    let link = try #require(added.links?.first { $0.url == Self.url })
    let script = "\(sbd.home.path)/exec-approve.py"
    try Self.helper.write(toFile: script, atomically: true, encoding: .utf8)
    // A launch that sets SB_QUIT_FILE keeps its windows hidden, and the app quits once the file exists. The file
    // appears only after sbd answers, so the client's pid runs the app while sbd checks the request.
    let quit = "\(sbd.home.path)/quit"
    let out = "\(sbd.home.path)/exec-approve.out"
    let line = Instance.requestLine("group-link-approve", Instance.approveArgs(g.id, link))
    let p = Process()
    p.executableURL = URL(fileURLWithPath: python)
    p.arguments = [script, sbd.home.socket, app, line, out]
    p.environment = sbd.environment(["SB_QUIT_FILE": quit])
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice

    try p.run()
    defer {
      FileManager.default.createFile(atPath: quit, contents: nil)
      let deadline = Date().addingTimeInterval(10)
      while p.isRunning && Date() < deadline { usleep(100_000) }
      if p.isRunning { kill(p.processIdentifier, SIGKILL) }
      p.waitUntilExit()
    }

    let written = try sbd.waitFor(
      "the helper's reply", timeout: 30, fetch: { try String(contentsOfFile: out, encoding: .utf8) }
    ) { _ in true }
    let parts = written.split(separator: "\n", maxSplits: 1).map(String.init)
    try #require(parts.count == 2, "\(written)")
    #expect(parts[0] == app || parts[0].hasSuffix("/Switchboard"), "the client never ran the app: \(parts[0])")
    let reply = try #require(JSON.parse(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)), "\(parts[1])")
    // Every isApp refusal gives the same text. A client that exited would fail the ancestry walk, not the token check.
    #expect(p.isRunning, "the app quit before the test read sbd's answer")
    #expect(reply["ok"]?.bool == false, "\(reply)")
    #expect(reply["error"]?.string?.contains(Instance.appOnlyRefusal) == true, "\(reply)")
    #expect(try sbd.linkEntry(g.id, link.id)["approved"]?.bool != true)
  }
}
