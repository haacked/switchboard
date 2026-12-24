import Testing

@testable import SwitchboardCore

@Suite struct AttachCommand {
  let terminals = Terminals(tmux: "tmux", socket: "/s", claude: "c", shell: "s")

  @Test func attachesToTheClaudePaneByExactName() {
    #expect(terminals.attachCommand(.claude) == ["tmux", "-S", "/s", "attach-session", "-t", "=c"])
  }

  @Test func attachesToTheShellPaneByExactName() {
    #expect(terminals.attachCommand(.shell) == ["tmux", "-S", "/s", "attach-session", "-t", "=s"])
  }

  @Test func attachesToAHostsPaneThroughTheLinksMasterWithQuotedRemoteWords() {
    let route = SSHRoute(ssh: "/usr/bin/ssh", destination: "coder.box", controlPath: "/sb/ssh/ab", connection: "c3")
    let remote = Terminals(
      tmux: "/usr/bin/tmux", socket: "/home/a b/.sb/tmux.sock", claude: "c", shell: "s", host: "box", route: route)

    #expect(
      remote.attachCommand(.shell) == [
        "/usr/bin/ssh", "-t", "-e", "none", "-o", "ControlMaster=no", "-o", "ControlPath=/sb/ssh/ab",
        "-o", "ProxyCommand=/usr/bin/false", "-o", "BatchMode=yes", "--", "coder.box",
        "env", "'SSH_AUTH_SOCK=/home/a b/.sb/agent.sock'", "'/usr/bin/tmux'", "-u", "-S", "'/home/a b/.sb/tmux.sock'",
        "attach-session", "-t", "'=s'",
      ])
  }

  /// An sbd from before `route` names the host and gives the host's tmux paths alone.
  @Test func terminalsOnAHostWithoutARouteCantAttachFromThisMac() throws {
    let old = Terminals(tmux: "/usr/bin/tmux", socket: "/home/a/.sb/tmux.sock", claude: "c", shell: "s", host: "box")
    var routed = old
    routed.route = SSHRoute(ssh: "/usr/bin/ssh", destination: "coder.box", controlPath: "/sb/ssh/ab", connection: "c3")

    #expect(try #require(old.routeProblem).contains("no ssh route to box"))
    #expect(routed.routeProblem == nil)
    #expect(terminals.routeProblem == nil)
  }

  @Test func aNewConnectionMakesTheTerminalsDiffer() {
    let route = SSHRoute(ssh: "/usr/bin/ssh", destination: "h", controlPath: "/p", connection: "c1")
    var next = route
    next.connection = "c2"

    #expect(
      Terminals(tmux: "t", socket: "/s", claude: "c", shell: "s", host: "h", route: route)
        != Terminals(tmux: "t", socket: "/s", claude: "c", shell: "s", host: "h", route: next))
  }
}
