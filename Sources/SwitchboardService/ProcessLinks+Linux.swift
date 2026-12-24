#if os(Linux)
  import SwitchboardCore

  extension Processes {
    /// Linux can't tell whether a process shows windows, so every process counts as an app, which sbd never stops.
    static func isApp(_ pid: Int) -> Bool { true }

    /// Nil, because sbd can't read which processes the terminals and sockets of a process on Linux connect it to.
    static func links(of row: ProcessRow) -> ProcessLinks? { nil }
  }
#endif
