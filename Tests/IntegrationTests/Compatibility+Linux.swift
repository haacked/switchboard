#if os(Linux)
  import SwitchboardCore

  // SwitchboardCore can't export this name, because it would be ambiguous with Foundation's Process here.
  typealias Process = LinuxProcess
#endif
