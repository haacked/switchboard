import Foundation
import SwitchboardCore

/// Reads a file whose path the user gave.
enum BoundedFile {
  /// The bytes of a regular file that holds 1 to `maxBytes` bytes. `failure` makes the error from text such as "names
  /// an empty file". `O_NONBLOCK` keeps a FIFO from blocking the open.
  static func contents(of path: String, maxBytes: Int, failure: (String) -> APIError) throws -> Data {
    // `open` reads the path only up to a NUL, so it would open another file.
    guard !path.utf8.contains(0) else { throw failure("names a path with a NUL character") }
    let fd = open(path, O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { throw failure("names a file that sbd can't open: \(UnixSocket.errnoText())") }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw failure("doesn't name a file") }
    // The file can grow after a check of its size, so the read itself is limited.
    let data: Data?
    do {
      data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: maxBytes + 1)
    } catch {
      throw failure("names a file that sbd can't read")
    }
    guard let data, !data.isEmpty else { throw failure("names an empty file") }
    guard data.count <= maxBytes else {
      let limit = maxBytes < 1024 * 1024 ? "\(maxBytes / 1024) KB" : "\(maxBytes / 1024 / 1024) MB"
      throw failure("names a file over \(limit)")
    }
    return data
  }
}
