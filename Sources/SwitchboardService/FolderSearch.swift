import Foundation
import SwitchboardCore

/// What a walk of a folder found that `git status` of the folder doesn't show. The paths are relative to the folder.
struct FolderSearch {
  /// Each entry named `.git`, in any letter case, whatever it is. git skips every one of them.
  var gitEntries: [String] = []
  /// Each folder that git takes for a bare repository, because it holds `HEAD`, `objects`, and `refs`.
  var bareRepositories: [String] = []
  /// Each folder where a tool other than git keeps a repository, and each file that marks a checkout of Fossil, outside
  /// `.git` folders.
  var otherRepositories: [String] = []
  /// Each socket, pipe, and device outside `.git` folders. git lists none of them.
  var specialFiles: [String] = []
  /// The first folder that can't be listed or file that can't be read, and why.
  var unreadable: (path: String, problem: String)?

  private static let bareNames = ["HEAD", "objects", "refs"]

  private static let otherNames = [".hg", ".svn", ".jj", ".sl", ".bzr", "_darcs", ".pijul"]
  private static let otherFiles = [".fslckout", "_FOSSIL_"]

  private struct Folder {
    var path: [CChar]
    var insideGit: Bool
  }

  /// Walks `root` without following symlinks, and stops at the first entry that it can't read. It skips a path that
  /// goes away during the walk. In a `.git` folder it looks only for entries that it can't read. `besides` is one
  /// path that it leaves out. A `root` that is missing, and a walk that takes longer than `limit` seconds, throw.
  init(_ root: String, besides: String? = nil, limit: TimeInterval = 300) throws {
    let deadline = Date().addingTimeInterval(limit)
    let base = root.utf8CString.dropLast()
    let slash = CChar(UInt8(ascii: "/"))
    let skipped = besides.map { Array(base) + [slash] + Array($0.utf8CString) }
    func relative(_ path: [CChar]) -> String {
      String(decoding: path.dropLast().dropFirst(base.count + 1).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
    var status = stat()
    guard lstat(root, &status) == 0 else {
      throw APIError("sbd can't search \(root): \(UnixSocket.errnoText(errno)).")
    }
    guard isFolder(status) else {
      if status.st_mode & S_IFMT == S_IFREG, access(root, R_OK) != 0 { unreadable = ("", UnixSocket.errnoText(errno)) }
      return
    }
    var folders = [Folder(path: Array(base) + [0], insideGit: false)]
    while let folder = folders.popLast() {
      guard Date() < deadline else { throw APIError("the search of \(root) took longer than \(Int(limit)) s.") }
      errno = 0
      guard let listing = opendir(folder.path) else {
        if errno == ENOENT, folder.path.count > base.count + 1 { continue }
        unreadable = (relative(folder.path), UnixSocket.errnoText(errno))
        return
      }
      defer { closedir(listing) }
      var bareParts: Set<String> = []
      while true {
        errno = 0
        guard let entry = readdir(listing) else {
          if errno == 0 { break }
          unreadable = (relative(folder.path), UnixSocket.errnoText(errno))
          return
        }
        let name = entryName(entry)
        let path = folder.path.dropLast() + [slash] + name
        if Self.isDots(name) || path == skipped { continue }
        var insideGit = folder.insideGit
        if !insideGit {
          if strcasecmp(name, ".git") == 0 {
            gitEntries.append(relative(path))
            insideGit = true
          } else if let part = Self.bareNames.first(where: { strcasecmp(name, $0) == 0 }) {
            bareParts.insert(part)
          }
        }
        var type = Int32(entry.pointee.d_type)
        if type == Int32(DT_UNKNOWN) {
          var status = stat()
          guard lstat(path, &status) == 0 else {
            if errno == ENOENT { continue }
            unreadable = (relative(path), UnixSocket.errnoText(errno))
            return
          }
          switch status.st_mode & S_IFMT {
          case S_IFDIR: type = Int32(DT_DIR)
          case S_IFREG: type = Int32(DT_REG)
          case S_IFLNK: type = Int32(DT_LNK)
          default: break
          }
        }
        let others = type == Int32(DT_DIR) ? Self.otherNames : type == Int32(DT_REG) ? Self.otherFiles : []
        if !insideGit, others.contains(where: { strcasecmp(name, $0) == 0 }) {
          otherRepositories.append(relative(path))
        }
        if type == Int32(DT_DIR) {
          folders.append(Folder(path: path, insideGit: insideGit))
        } else if type == Int32(DT_REG), access(path, R_OK) != 0, errno != ENOENT {
          unreadable = (relative(path), UnixSocket.errnoText(errno))
          return
        } else if type != Int32(DT_REG), type != Int32(DT_LNK), !insideGit {
          specialFiles.append(relative(path))
        }
      }
      if bareParts.count == Self.bareNames.count { bareRepositories.append(relative(folder.path)) }
    }
  }

  private static func isDots(_ name: [CChar]) -> Bool {
    let dot = CChar(UInt8(ascii: "."))
    return name == [dot, 0] || name == [dot, dot, 0]
  }
}

/// The name of an entry that `readdir` returned, as a C string.
func entryName(_ entry: UnsafeMutablePointer<dirent>) -> [CChar] {
  withUnsafePointer(to: &entry.pointee.d_name) {
    $0.withMemoryRebound(to: CChar.self, capacity: 1) {
      Array(UnsafeBufferPointer(start: $0, count: strlen($0) + 1))
    }
  }
}

/// Whether `path` is `root` or a path below it. It resolves no symlink. On macOS, git lists the composed form of a name,
/// `readdir` gives the form on the disk, and a volume finds the file by either one. Swift joins a slash with a combining
/// mark that follows it, so `hasPrefix` misses a name that starts with one.
func isPath(_ path: String, atOrBelow root: String) -> Bool {
  let (path, root) = (Array(IgnoredPath.asGitLists(path).utf8), Array(IgnoredPath.asGitLists(root).utf8))
  let slash = UInt8(ascii: "/")
  guard path.starts(with: root) else { return false }
  return path.count == root.count || root.last == slash || path[root.count] == slash
}
