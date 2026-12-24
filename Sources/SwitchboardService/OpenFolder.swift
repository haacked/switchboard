import Foundation
import SwitchboardCore

#if os(Linux)
  import CLinux
#endif

/// An open folder on this Mac, and moves between two of them. Each step below it opens one name and follows no
/// symlink. So a folder on the way that a program swaps for a symlink can't take a move out of the folder.
final class OpenFolder {
  /// For error messages. The folder can have moved since.
  let path: String
  private let descriptor: Int32

  private static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

  /// Opens the folder at `path`. It throws when a symlink or anything else is there.
  convenience init(_ path: String) throws {
    try self.init(open(path, Self.flags), path)
  }

  private init(_ descriptor: Int32, _ path: String) throws {
    guard descriptor >= 0 else { throw APIError("sbd can't open the folder \(path): \(UnixSocket.errnoText(errno)).") }
    self.descriptor = descriptor
    self.path = path
  }

  deinit { close(descriptor) }

  // Each name below is a C string, because a name on Linux can hold bytes that are no text.
  func folder(_ name: UnsafePointer<CChar>) throws -> OpenFolder {
    try OpenFolder(openat(descriptor, name, Self.flags), "\(path)/\(String(cString: name))")
  }

  /// The folder `name`, which this makes when it is missing. Only the user can open it, also when it was there.
  func privateFolder(_ name: String) throws -> OpenFolder {
    if mkdirat(descriptor, name, 0o700) != 0, errno != EEXIST {
      throw APIError("sbd can't make the folder \(path)/\(name): \(UnixSocket.errnoText(errno)).")
    }
    let made = try folder(name)
    guard fchmod(made.descriptor, 0o700) == 0 else {
      throw APIError("sbd can't make \(made.path) private: \(UnixSocket.errnoText(errno)).")
    }
    // A folder can inherit a list, and the mode doesn't limit who may open the folder then.
    _ = try made.access()
    return made
  }

  // MARK: Who may open the folder

  /// Whether the folder has an access control list, which can let in users that the mode keeps out, and the reverse.
  func hasAccessList() throws -> Bool { try Self.hasAccessList(descriptor, path) }

  private static func hasAccessList(_ descriptor: Int32, _ path: String) throws -> Bool {
    #if os(Linux)
      let found = linux_has_acl(descriptor)
      if found >= 0 { return found == 1 }
    #else
      if let list = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) {
        acl_free(UnsafeMutableRawPointer(list))
        return true
      }
      // ENOTSUP comes from a volume that keeps no lists.
      if errno == ENOENT || errno == ENOTSUP { return false }
    #endif
    throw APIError("sbd can't read who may open \(path): \(UnixSocket.errnoText(errno)).")
  }

  /// Throws when the folder has an access control list, because `FolderAccess` doesn't hold one.
  func access() throws -> FolderAccess { try Self.access(descriptor, path) }

  /// `access` of the file or folder at `path`. It throws when a symlink is there.
  static func access(at path: String) throws -> FolderAccess {
    let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { throw APIError("sbd can't open \(path): \(UnixSocket.errnoText(errno)).") }
    defer { close(descriptor) }
    return try access(descriptor, path)
  }

  private static func access(_ descriptor: Int32, _ path: String) throws -> FolderAccess {
    guard try !hasAccessList(descriptor, path) else {
      throw APIError("\(path) has an access control list, which sbd can't bring back. Remove the list.")
    }
    return try modeAndGroup(descriptor, path)
  }

  private static func modeAndGroup(_ descriptor: Int32, _ path: String) throws -> FolderAccess {
    var status = stat()
    guard fstat(descriptor, &status) == 0 else {
      throw APIError("sbd can't read \(path): \(UnixSocket.errnoText(errno)).")
    }
    return FolderAccess(mode: Int(status.st_mode) & 0o7777, group: Int(status.st_gid))
  }

  /// The umask of this process, which git gets from it. It is read from a file that this makes in the folder and
  /// deletes. `umask(2)` can only read it by changing it, and a program that starts at that moment keeps the change.
  func umask() throws -> Int {
    let name = ".umask-\(UUID().uuidString)"
    let file = openat(descriptor, name, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o777)
    guard file >= 0 else { throw APIError("sbd can't make a file in \(path): \(UnixSocket.errnoText(errno)).") }
    defer {
      close(file)
      unlinkat(descriptor, name, 0)
    }
    return try 0o777 & ~Self.modeAndGroup(file, "\(path)/\(name)").mode
  }

  private func setMode(_ mode: Int) throws {
    guard fchmod(descriptor, mode_t(mode)) == 0 else {
      throw APIError("sbd can't change who may open \(path): \(UnixSocket.errnoText(errno)).")
    }
  }

  /// Takes the permissions of the group and of others that a folder with `access` didn't give them. It adds none. It
  /// throws when the folder has an access control list.
  func narrow(to access: FolderAccess) throws {
    let own = try self.access()
    let mode = own.mode & (0o7700 | access.openBits(forGroup: own.group))
    if mode != own.mode { try setMode(mode) }
  }

  /// `narrow` of this folder, whose path is empty, and of each folder below it that `access` lists by its path. It
  /// skips a folder that isn't there.
  func narrowFolders(to access: [String: FolderAccess]) throws {
    // A folder comes after the ones above it.
    for (path, wanted) in access.sorted(by: { $0.key < $1.key }) { try folderIfThere(path)?.narrow(to: wanted) }
  }

  /// The folder at `path` below this one, or nil when something else or nothing is there.
  private func folderIfThere(_ path: String) throws -> OpenFolder? {
    var folder = self
    for part in Self.parts(path) {
      guard let status = try folder.status(part), status.st_mode & S_IFMT == S_IFDIR else { return nil }
      folder = try folder.folder(part)
    }
    return folder
  }

  /// Gives each folder below this one, which `privateFolder` made, the group and the permissions of the group and of
  /// others that `access` lists by its path. It skips a folder that isn't there. This folder must be private.
  func openMadeFolders(_ access: [String: FolderAccess]) throws {
    for (path, wanted) in access where !path.isEmpty {
      guard let made = try folderIfThere(path) else { continue }
      // The kernel lets a user give a folder only to a group that the user is in.
      _ = fchown(made.descriptor, uid_t.max, gid_t(wanted.group))
      try made.setMode(0o700 | wanted.openBits(forGroup: Self.modeAndGroup(made.descriptor, made.path).group))
    }
  }

  /// The status of the entry itself, or nil when nothing has the name.
  func status(_ name: UnsafePointer<CChar>) throws -> stat? {
    var status = stat()
    if fstatat(descriptor, name, &status, AT_SYMLINK_NOFOLLOW) == 0 { return status }
    guard errno == ENOENT else {
      throw APIError("sbd can't read \(path)/\(String(cString: name)): \(UnixSocket.errnoText(errno)).")
    }
    return nil
  }

  /// A name of `names` for a message. Bytes that are no text become replacement characters.
  static func text(_ name: [CChar]) -> String {
    String(decoding: name.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
  }

  /// The names in the folder as C strings, sorted by their bytes.
  func names() throws -> [[CChar]] {
    let copy = openat(descriptor, ".", Self.flags)
    guard copy >= 0, let listing = fdopendir(copy) else {
      let failure = errno
      if copy >= 0 { close(copy) }
      throw APIError("sbd can't list \(path): \(UnixSocket.errnoText(failure)).")
    }
    defer { closedir(listing) }
    var names: [[CChar]] = []
    while true {
      errno = 0
      guard let entry = readdir(listing) else {
        guard errno == 0 else { throw APIError("sbd can't list \(path): \(UnixSocket.errnoText(errno)).") }
        return names.sorted { a, b in
          a.lexicographicallyPrecedes(b) { UInt8(bitPattern: $0) < UInt8(bitPattern: $1) }
        }
      }
      let name = withUnsafePointer(to: &entry.pointee.d_name) {
        $0.withMemoryRebound(to: CChar.self, capacity: 1) {
          Array(UnsafeBufferPointer(start: $0, count: strlen($0) + 1))
        }
      }
      if ![".", ".."].contains(Self.text(name)) { names.append(name) }
    }
  }

  /// Whether the folder is the one at `path` now.
  func isAt(_ path: String) -> Bool {
    var own = stat()
    guard fstat(descriptor, &own) == 0, let there = linkStatus(path) else { return false }
    return own.st_dev == there.st_dev && own.st_ino == there.st_ino
  }

  /// Deletes the folder `name` when it is empty.
  func removeEmptyFolder(_ name: UnsafePointer<CChar>) { unlinkat(descriptor, name, AT_REMOVEDIR) }

  /// Renames the entry `name` into `target`, and refuses when something has the name there. Returns 0, or the errno of
  /// the failure.
  func move(_ name: UnsafePointer<CChar>, to target: OpenFolder) -> Int32 {
    rename(at: descriptor, name, at: target.descriptor, to: name)
  }

  /// The names in a path.
  static func parts(_ path: String) -> [String] {
    // Swift joins a slash with a combining mark that follows it, and the kernel doesn't.
    path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
  }

  /// Moves the entry at `path`, relative to this folder, to the same path in `target`. It makes the missing folders
  /// on the way private. It throws, and moves nothing, when a folder on the way is a symlink, and when something is at
  /// the path in `target`.
  func move(path: String, toPrivate target: OpenFolder) throws {
    let parts = Self.parts(path)
    guard let name = parts.last, !parts.contains(".."), !parts.contains(".") else {
      throw APIError("\(path) is no path in \(self.path).")
    }
    var (source, saved) = (self, target)
    for part in parts.dropLast() {
      source = try source.folder(part)
      saved = try saved.privateFolder(part)
    }
    let failure = source.move(name, to: saved)
    guard failure == 0 else {
      throw APIError("sbd couldn't move \(source.path)/\(name) to \(saved.path): \(UnixSocket.errnoText(failure)).")
    }
  }
}

/// Moves saved entries back to their places. It replaces nothing: an entry whose place is taken stays saved.
struct MoveBack {
  /// Relative to the folder that they went to.
  private(set) var moved: [String] = []
  /// The entries whose places are taken, relative to the saved folder.
  private(set) var stayed: [String] = []
  /// Runs after each move.
  let afterMove: () -> Void

  /// Moves every entry of `saved` into `folder`. When both have a folder of one name, it moves what is inside that one,
  /// and then deletes the saved folder if it is empty. Before anything goes into a folder of `folder`, that one loses
  /// each permission of the group and of others that the saved folder doesn't have. `access` stands for the access of
  /// `saved` itself. A folder with an access control list on either side stays saved, because its files could become
  /// readable to more users. It throws at the first entry that it can't move for another reason than a taken place, and
  /// a later call continues. sbd may open few files at once, so only the folders of one level are open.
  mutating func run(from saved: OpenFolder, to folder: OpenFolder, access: FolderAccess? = nil) throws {
    var parts: [[CChar]] = []
    func openLevel() throws -> (source: OpenFolder, target: OpenFolder) {
      let source = try parts.reduce(saved) { try $0.folder($1) }
      let target = try parts.reduce(folder) { try $0.folder($1) }
      try target.narrow(to: (parts.isEmpty ? access : nil) ?? source.access())
      return (source, target)
    }
    var level = try openLevel()
    // The names that each open level still has to handle, last one first.
    var waiting = [Array(try level.source.names().reversed())]
    while let depth = waiting.indices.last {
      guard let name = waiting[depth].popLast() else {
        waiting.removeLast()
        guard let finished = parts.popLast() else { return }
        level = try openLevel()
        level.source.removeEmptyFolder(finished)
        continue
      }
      let text = OpenFolder.text(name)
      let path = (parts.map(OpenFolder.text) + [text]).joined(separator: "/")
      guard let source = try level.source.status(name) else {
        throw APIError("\(level.source.path)/\(text) went away.")
      }
      if let target = try level.target.status(name) {
        guard Self.isFolder(source), Self.isFolder(target), try !level.source.folder(name).hasAccessList(),
          try !level.target.folder(name).hasAccessList()
        else {
          stayed.append(path)
          continue
        }
        parts.append(name)
        level = try openLevel()
        waiting.append(try level.source.names().reversed())
        continue
      }
      let failure = level.source.move(name, to: level.target)
      switch failure {
      case 0:
        moved.append(path)
        afterMove()
      case EEXIST: stayed.append(path)
      default:
        throw APIError(
          "sbd couldn't move \(level.source.path)/\(text) to \(level.target.path)/\(text): \(UnixSocket.errnoText(failure))."
        )
      }
    }
  }

  private static func isFolder(_ status: stat) -> Bool { status.st_mode & S_IFMT == S_IFDIR }
}
