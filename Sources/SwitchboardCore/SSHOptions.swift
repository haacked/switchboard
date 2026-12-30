import Foundation

/// The `-o` values that sbd and the app pass to ssh.
public enum SSHOptions {
  /// The `-o` value that sets the control path. ssh splits the value into words as it splits a
  /// line of its config file, so a path with any character outside the plain set goes in
  /// double quotes.
  public static func controlPath(_ path: String) -> String {
    let plain = path.utf8.allSatisfy { ($0 < 128 && isalnum(Int32($0)) != 0) || "/._%-".utf8.contains($0) }
    if plain { return "ControlPath=\(path)" }
    let escaped = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    return "ControlPath=\"\(escaped)\""
  }
}

/// How a program on this Mac reaches a host: as a client of the ssh master of sbd's link to the host.
public struct SSHRoute: Codable, Hashable, Sendable {
  /// The ssh program on this Mac, as an absolute path.
  public var ssh: String
  public var destination: String
  /// The control socket of the link's master.
  public var controlPath: String
  /// Names the link's connection that the master belongs to, unique across runs of sbd. A new connection gives the
  /// terminals a new route, so the app attaches them again. The control path stays the same across connections.
  public var connection: String

  public init(ssh: String, destination: String, controlPath: String, connection: String) {
    self.ssh = ssh
    self.destination = destination
    self.controlPath = controlPath
    self.connection = connection
  }

  /// The ssh command that runs `remote` on the host through the master, with a terminal. `-e none` keeps a typed `~.`
  /// from closing the connection.
  public func command(_ remote: [String]) -> [String] {
    [ssh] + clientArguments(["-t", "-e", "none"], remote)
  }

  /// The arguments of an ssh that runs a `/bin/sh` on the host through the master, with its input and output on pipes.
  /// `ForwardAgent=yes` asks for sbd's agent again, because a host's ssh server may give it only to a session that
  /// asks, and a git command that contacts a remote can need it.
  public var shellArguments: [String] {
    clientArguments(["-T", "-o", "ForwardAgent=yes"], ["exec", "/bin/sh"])
  }

  /// The arguments of an ssh that runs `remote` on the host through the master.
  ///
  /// ssh falls back to a connection of its own when the master is gone. On a Coder host that connection would start
  /// a stopped box and keep it running, so the `ProxyCommand` makes the fallback fail at once. ssh reads the first
  /// value of an option, so this one wins over the user's ssh config. A mux client never runs the `ProxyCommand`.
  /// ssh joins the remote words with spaces for the host's shell, so each word is quoted.
  private func clientArguments(_ mode: [String], _ remote: [String]) -> [String] {
    mode + [
      "-o", "ControlMaster=no", "-o", SSHOptions.controlPath(controlPath), "-o", "ProxyCommand=/usr/bin/false",
      "-o", "BatchMode=yes", "--", destination,
    ] + remote.map(shellWord)
  }
}
