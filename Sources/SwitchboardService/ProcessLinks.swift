import AppKit
import Darwin
import Foundation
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

extension Processes {
  /// The addresses, as the kernel reports them, of the macOS daemons that resolve names and take log messages. Many
  /// processes stay connected to them. sbd can't read these daemons, and they relay no terminal. Only root and the
  /// daemon group can write to /var/run, so no process of the user can take these addresses.
  static let systemSockets: Set<String> = ["/var/run/mDNSResponder", "/private//var/run/syslog"]

  /// Whether the process is registered with macOS as an app that can show windows. A new instance reads the app's
  /// current policy, so the result needs no run loop.
  static func isApp(_ pid: Int) -> Bool {
    guard let pid = pid_t(exactly: pid), let app = NSRunningApplication(processIdentifier: pid) else { return false }
    return app.activationPolicy != .prohibited
  }

  /// What the process of the row holds open, or nil when sbd can't read all of it, as for another user's process,
  /// or when the pid no longer names that process.
  static func links(of row: ProcessRow) -> ProcessLinks? {
    guard let pid = pid_t(exactly: row.pid), let fds = openFiles(of: pid) else { return nil }
    var links = ProcessLinks()
    for fd in fds {
      switch fd.proc_fdtype {
      case UInt32(PROX_FDTYPE_VNODE):
        switch fdInfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, vnode_fdinfowithpath()) {
        case .read(var info): guard addTerminal(&info.pvip, of: row, to: &links) else { return nil }
        case .gone: continue
        case .unreadable: return nil
        }
      case UInt32(PROX_FDTYPE_SOCKET):
        switch fdInfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, socket_fdinfo()) {
        case .read(let info):
          guard info.psi.soi_kind == Int32(SOCKINFO_UN) else { continue }
          links.sockets.insert(info.psi.soi_so)
          let unix = info.psi.soi_proto.pri_un
          // `pathString` needs a NUL byte, and a path that fills `sun_path` has none.
          let address = withUnsafeBytes(of: unix.unsi_caddr.ua_sun.sun_path) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
          }
          if unix.unsi_conn_so != 0, !systemSockets.contains(address) { links.peers.insert(unix.unsi_conn_so) }
        case .gone: continue
        case .unreadable: return nil
        }
      default: continue
      }
    }
    guard startTime(of: row.pid) == row.startTime else { return nil }
    return links
  }

  /// Adds the terminal that the open file is an end of, if it is one. It returns false when it can't tell: for
  /// a device without a path, and for a master end whose terminal has no device file.
  private static func addTerminal(_ file: inout vnode_info_path, of row: ProcessRow, to links: inout ProcessLinks)
    -> Bool
  {
    let stat = file.vip_vi.vi_stat
    guard stat.vst_mode & S_IFMT == S_IFCHR else { return true }
    let path = pathString(&file.vip_path)
    if path.isEmpty { return false }
    if path == "/dev/ptmx" {
      // The minor number of a master end is the number in its terminal's name.
      var terminal = Darwin.stat()
      guard lstat(String(format: "/dev/ttys%03d", stat.vst_rdev & 0xffffff), &terminal) == 0 else { return false }
      links.created.insert(terminal.st_rdev)
    } else if path == "/dev/tty", row.tty != ProcessRow.noTerminal {
      // /dev/tty names the process's controlling terminal, which its row holds.
      return true
    } else if path.hasPrefix("/dev/tty") || path.hasPrefix("/dev/cu.") || path == "/dev/console" {
      links.opened.insert(Int32(bitPattern: stat.vst_rdev))
    }
    return true
  }

  /// Every open file of the process, or nil when the kernel refuses the read or the list keeps outgrowing the
  /// buffer.
  static func openFiles(of pid: pid_t) -> [proc_fdinfo]? {
    let stride = MemoryLayout<proc_fdinfo>.stride
    errno = 0
    let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard size > 0 else { return nil }
    var capacity = Int(size) / stride + 16
    // A list that fills the buffer may lack the files that the process opened after the size call.
    for _ in 0..<5 {
      var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
      errno = 0
      let got = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(capacity * stride))) / stride
      if got == 0, errno != 0 { return nil }
      if got < capacity { return Array(fds.prefix(got)) }
      capacity *= 2
    }
    return nil
  }

  enum FDInfo<T> {
    case read(T)
    /// The process closed the file, or the terminal behind it went away.
    case gone
    case unreadable
  }

  static func fdInfo<T>(_ pid: pid_t, _ fd: Int32, _ flavor: Int32, _ empty: T) -> FDInfo<T> {
    var info = empty
    let size = Int32(MemoryLayout<T>.size)
    errno = 0
    let got = withUnsafeMutableBytes(of: &info) { proc_pidfdinfo(pid, fd, flavor, $0.baseAddress, size) }
    if got == size { return .read(info) }
    return errno == EBADF || errno == ENOENT ? .gone : .unreadable
  }
}
