import SwitchboardCore

/// The terminals and the Unix sockets that a process holds open.
struct ProcessLinks: Equatable, Sendable {
  /// The devices of the terminals whose master end the process holds. The process that creates a terminal holds its
  /// master end, as a tmux server does for each pane and a terminal app does for each window.
  var created: Set<Int32> = []
  /// The devices of the terminals that the process has open. A tmux server has the terminal of each attached client
  /// open.
  var opened: Set<Int32> = []
  /// The kernel's ids of the process's Unix sockets.
  var sockets: Set<UInt64> = []
  /// The kernel's ids of the sockets that those are connected to, without the sockets of `Processes.systemSockets`.
  var peers: Set<UInt64> = []

  mutating func formUnion(_ other: ProcessLinks) {
    created.formUnion(other.created)
    opened.formUnion(other.opened)
    sockets.formUnion(other.sockets)
    peers.formUnion(other.peers)
  }
}
