#if DEBUG
  import Foundation
  import SwitchboardCore

  /// `sb test-proxy <socket>` listens on `<socket>` and forwards each connection to sbd's socket, so sbd sees this
  /// sb as the client. IntegrationTests runs it beside a sbd that trusts sb as the app, so the test process's
  /// requests come from the app. A release build has no such command. It exits when its parent exits.
  func testProxy(_ path: String) -> Never {
    // A client that closed before sbd answered must not end the proxy when the reply's write fails.
    signal(SIGPIPE, SIG_IGN)
    let listener: Int32
    do { listener = try UnixSocket.listen(path: path) } catch { die("\(error)") }
    let parent = getppid()
    Thread.detachNewThread {
      while getppid() == parent { Thread.sleep(forTimeInterval: 1) }
      exit(0)
    }
    let upstream = client.home.socket
    while true {
      let fd = accept(listener, nil, nil)
      guard fd >= 0 else { continue }
      Thread.detachNewThread { forward(fd, to: upstream) }
    }
  }

  /// Copies bytes both ways until each side ends its writes. A side that ends sends the other side its end of file,
  /// so sbd sees a cancelled call's connection close.
  private func forward(_ down: Int32, to path: String) {
    guard let up = try? UnixSocket.connect(path: path, timeout: 86_400) else {
      close(down)
      return
    }
    let done = DispatchGroup()
    for (from, to) in [(down, up), (up, down)] {
      done.enter()
      Thread.detachNewThread {
        pump(from, to)
        shutdown(to, SHUT_WR)
        done.leave()
      }
    }
    done.wait()
    close(down)
    close(up)
  }

  private func pump(_ from: Int32, _ to: Int32) {
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
      let count = read(from, &buffer, buffer.count)
      guard count > 0 else { return }
      var sent = 0
      while sent < count {
        let n = buffer[sent..<count].withUnsafeBytes { write(to, $0.baseAddress, $0.count) }
        guard n > 0 else { return }
        sent += n
      }
    }
  }
#endif
