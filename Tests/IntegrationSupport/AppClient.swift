import Foundation
import SwitchboardCore
import TestHomes
import Testing

/// A new folder from the mkdtemp `template` that holds a copy of sbd and a link to sb. The copy of sbd is a real
/// file, because sbd resolves symlinks when it looks for its own folder. Fixtures/reap removes the folder after this
/// test process exits.
private func sbdFolder(_ template: String) throws -> String {
  let folder = try TestHome.makeFolder(template)
  try FileManager.default.copyItem(atPath: "\(Instance.bin)/sbd", toPath: "\(folder)/sbd")
  try FileManager.default.createSymbolicLink(atPath: "\(folder)/sb", withDestinationPath: "\(Instance.bin)/sb")
  return folder
}

/// A folder that holds a copy of sbd, a link to sb, and a `Switchboard` beside them. sbd trusts the `Switchboard`
/// in its own folder as the app, so a request that this `Switchboard` sends comes from the app as sbd sees it.
enum AppBeside {
  /// The C source of `Switchboard`. It takes a socket path and one request line, sends the line, and prints the one
  /// reply line that sbd sends back.
  static let source = """
    #include <stdio.h>
    #include <string.h>
    #include <sys/socket.h>
    #include <sys/un.h>
    #include <unistd.h>

    static int sendAll(int fd, const char *bytes, size_t count) {
      while (count > 0) {
        ssize_t n = write(fd, bytes, count);
        if (n <= 0) return -1;
        bytes += n;
        count -= (size_t)n;
      }
      return 0;
    }

    int main(int argc, char **argv) {
      if (argc != 3) {
        fprintf(stderr, "usage: Switchboard <socket> <request line>\\n");
        return 2;
      }
      int fd = socket(AF_UNIX, SOCK_STREAM, 0);
      struct sockaddr_un address;
      memset(&address, 0, sizeof(address));
      address.sun_family = AF_UNIX;
      strncpy(address.sun_path, argv[1], sizeof(address.sun_path) - 1);
      if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        perror("connect");
        return 1;
      }
      if (sendAll(fd, argv[2], strlen(argv[2])) != 0 || sendAll(fd, "\\n", 1) != 0) {
        perror("write");
        return 1;
      }
      char c;
      while (read(fd, &c, 1) == 1) {
        putchar(c);
        if (c == '\\n') break;
      }
      return 0;
    }
    """

  /// The folder, made once per test process.
  static let made: Result<String, any Error> = Result { try make() }

  static func folder() throws -> String { try made.get() }

  private static func make() throws -> String {
    let folder = try sbdFolder("/tmp/sb-app.XXXXXX")
    let source = "\(folder)/Switchboard.c"
    try Self.source.write(toFile: source, atomically: true, encoding: .utf8)
    #if os(Linux)
      let compiler = "/usr/bin/env"
    #else
      let compiler = "/usr/bin/xcrun"
    #endif
    let built = try runCommand(compiler, ["clang", "-o", "\(folder)/Switchboard", source], timeout: 120)
    guard built.status == 0 else { throw TestError(description: "clang failed: \(built.stderr)") }
    try signAdHoc("\(folder)/Switchboard")
    return folder
  }
}

/// A folder that holds a copy of sbd and links to sb under its own name and as `Switchboard`. sbd trusts the
/// `Switchboard` in its own folder as the app, so each `sb` that the test process runs outside every session counts
/// as the app, and sbd takes it as the user. The test process's `Client` reaches sbd through `sb test-proxy` for
/// the same reason.
enum SbAsApp {
  /// The folder, made once per test process.
  static let made: Result<String, any Error> = Result { try make() }

  static func folder() throws -> String { try made.get() }

  private static func make() throws -> String {
    let folder = try sbdFolder("/tmp/sb-sbapp.XXXXXX")
    try FileManager.default.createSymbolicLink(
      atPath: "\(folder)/Switchboard", withDestinationPath: "\(Instance.bin)/sb")
    return folder
  }

  /// Starts `sb test-proxy` on `socket` for the home's sbd and waits until it listens. The test process's own
  /// requests then reach sbd from sb, which this folder's sbd trusts as the app.
  static func startProxy(at socket: String, home: Home) throws -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "\(Instance.bin)/sb")
    p.arguments = ["test-proxy", socket]
    var env = ProcessInfo.processInfo.environment
    env["SB_HOME"] = home.path
    env["CLAUDECODE"] = nil
    env["SB_SESSION_ID"] = nil
    p.environment = env
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    let deadline = Date().addingTimeInterval(10)
    while !FileManager.default.fileExists(atPath: socket) {
      guard Date() < deadline, p.isRunning else { throw TestError(description: "sb test-proxy did not listen") }
      Thread.sleep(forTimeInterval: 0.01)
    }
    return p
  }
}

extension Instance {
  /// Part of the refusal that `isApp` gives a request that only the app may send. The implementation sets the
  /// exact words. A test needs them, because sbd refuses an unknown op too.
  static let appOnlyRefusal = "only from the Switchboard app"

  /// sbd's whole answer to a request that the app beside sbd sends: `ok`, and `result` or `error`. Only an instance
  /// made with `besideApp: true` runs the sbd that trusts this app.
  func appReply(_ op: String, _ args: [String: JSON] = [:]) throws -> JSON {
    let app = "\(sbdFolder)/Switchboard"
    let r = try runCommand(app, [home.socket, Instance.requestLine(op, args)], env: environment(), timeout: 30)
    try #require(r.status == 0, "\(app) failed: \(r.stderr)")
    return try #require(JSON.parse(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)), "\(r.stdout)")
  }

  /// The result of a request that the app sends. It throws sbd's error when sbd refuses the request.
  @discardableResult
  func appCall(_ op: String, _ args: [String: JSON] = [:]) throws -> JSON {
    let reply = try appReply(op, args)
    guard reply["ok"]?.bool == true else {
      throw TestError(description: reply["error"]?.string ?? "sbd failed: \(reply.text)")
    }
    return reply["result"] ?? .null
  }

  func appCall<T: Decodable>(_ op: String, _ args: [String: JSON] = [:], as type: T.Type) throws -> T {
    try JSONCoding.convert(try appCall(op, args), to: type)
  }

  /// Adds a project from the app, with the description that the user typed.
  @discardableResult
  func appAddGroup(_ name: String, description: String? = nil, sessions: [String] = []) throws -> GroupSummary {
    var args: [String: JSON] = ["name": .string(name), "sessions": .array(sessions.map(JSON.string)), "by": "you"]
    if let description { args["description"] = .string(description) }
    return try appCall("group-add", args, as: GroupSummary.self)
  }

  /// Saves the description from the app, as its description view does.
  @discardableResult
  func appDescribe(_ group: String, _ text: String) throws -> GroupSummary {
    try appCall(
      "group-describe", ["group": .string(group), "text": .string(text), "by": "you"], as: GroupSummary.self)
  }

  /// Approves the description from the app, as its Approve button does with the text that it shows.
  @discardableResult
  func appApproveDescription(_ group: String, _ shown: String) throws -> GroupSummary {
    try appCall("group-describe-approve", ["group": .string(group), "text": .string(shown)], as: GroupSummary.self)
  }

  /// Adds a link from the app's Links popover.
  @discardableResult
  func appAddLink(_ group: String, _ url: String, title: String? = nil) throws -> GroupSummary {
    var args: [String: JSON] = ["group": .string(group), "url": .string(url), "by": "you"]
    if let title { args["title"] = .string(title) }
    return try appCall("group-link-add", args, as: GroupSummary.self)
  }

  /// Removes a link from the app's Links popover.
  func appRemoveLink(_ group: String, _ link: String) throws {
    try appCall("group-link-rm", ["group": .string(group), "link": .string(link), "by": "you"])
  }

  /// The `group-link-approve` request that the app's Approve button sends for the link as the app shows it.
  static func approveArgs(_ group: String, _ link: ExternalLink) -> [String: JSON] {
    ["group": .string(group), "link": .string(link.id), "url": .string(link.url), "title": .string(link.title)]
  }

  /// Approves the link from the app, with the URL and title that the app shows.
  @discardableResult
  func appApproveLink(_ group: String, _ link: ExternalLink) throws -> GroupSummary {
    try appCall("group-link-approve", Self.approveArgs(group, link), as: GroupSummary.self)
  }

  /// The group's entry in `sb group ls --json`, or nil when the list does not have it.
  func groupEntry(_ id: String) throws -> JSON? {
    try #require(JSON.parse(try sb("group", "ls", "--json")))["groups"]?.array?.first { $0["id"]?.string == id }
  }

  /// The project's `descriptionApproved` in `sb project ls --json`, or nil when the key is missing.
  func descriptionApproved(_ group: String) throws -> Bool? {
    try #require(try groupEntry(group), "no project \(group)")["descriptionApproved"]?.bool
  }

  /// The link's raw entry in `sb project ls --json`, so a test reads `approved`, which `ExternalLink` may not decode.
  func linkEntry(_ group: String, _ id: String) throws -> JSON {
    let links = try #require(try groupEntry(group), "no project \(group)")["links"]?.array ?? []
    return try #require(links.first { $0["id"]?.string == id }, "no link \(id) in \(links)")
  }

  /// The message of the error that sbd gives a request from the app, or "no error".
  func appFailure(_ op: String, _ args: [String: JSON]) throws -> String {
    let reply = try appReply(op, args)
    return reply["ok"]?.bool == true ? "no error" : reply["error"]?.string ?? reply.text
  }
}
