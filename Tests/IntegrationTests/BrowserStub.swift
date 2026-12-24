import Foundation
import SwitchboardCore

/// A stub of /usr/bin/open for config.json's `argocd.open` and `extensions.open`. It logs the URL it gets, and it never
/// opens a browser. It fetches only plain http, which the fakes on 127.0.0.1 serve.
struct BrowserStub {
  enum Kind {
    /// Fetches the URL and follows the fake's redirect to the callback before it exits, as a browser that is already
    /// logged in to the IdP would.
    case loggingIn
    /// Does nothing, as a browser whose user never finishes the login.
    case idle
  }

  private static let fetch = [
    "-s", "-o", "/dev/null", "--noproxy", "*", "--proto", "=http", "-L", "--max-redirs", "2", "--max-time", "10",
  ]

  let path: String
  private let callsFile: String
  private let idleFile: String

  init(_ kind: Kind, in dir: String) throws {
    path = "\(dir)/open-stub"
    callsFile = "\(dir)/open-calls.log"
    idleFile = "\(dir)/open-idle"
    let script = """
      #!/bin/sh
      printf '%s\\n' "$1" >> \(shellQuote(callsFile))
      [ -e \(shellQuote(idleFile)) ] && exit 0
      /usr/bin/curl \(Self.fetch.map(shellQuote).joined(separator: " ")) "$1"

      """
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    try become(kind)
  }

  /// Changes what every later run does.
  func become(_ kind: Kind) throws {
    switch kind {
    case .idle: FileManager.default.createFile(atPath: idleFile, contents: nil)
    case .loggingIn:
      if FileManager.default.fileExists(atPath: idleFile) { try FileManager.default.removeItem(atPath: idleFile) }
    }
  }

  /// Finishes the login at the URL, as a user who comes back to an idle browser does. It answers whether the callback
  /// took the code.
  static func visit(_ url: String) throws -> Bool {
    let r = try runCommand("/usr/bin/curl", fetch + ["-w", "%{http_code}", url], timeout: 15)
    return r.status == 0 && r.stdout == "200"
  }

  /// The URL of each run, oldest first.
  var calls: [String] {
    ((try? String(contentsOfFile: callsFile, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
  }
}
