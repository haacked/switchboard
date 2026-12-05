import Foundation
import SwitchboardCore

/// The listeners on `$SB_HOME/hosts/<folder>/sbd.sock`, one for each remote site. A host's listener runs from the
/// time sbd starts, so a forward always has a near end. The site registry holds each listener, and removing a
/// site stops its listener.
public enum HostServer {
  /// macOS holds a socket path in 104 bytes with its NUL.
  static let maxPathBytes = 103
  /// A hook payload can hold a tool's whole output. No request of a host is longer than this.
  static let maxLineBytes = 64 * 1024 * 1024

  /// Starts a listener for each site. A site whose socket can't listen gets the reason as its setup error,
  /// because its hooks could not reach sbd.
  public static func start(service: Service) {
    for (key, site) in service.sites.all.sorted(by: { $0.key.folder < $1.key.folder }) {
      serve(service: service, key: key, site: site)
    }
  }

  /// Starts the listener of one site. A socket that can't listen becomes the site's setup error.
  static func serve(service: Service, key: SiteKey, site: RemoteSite) {
    do {
      try listen(service: service, key: key).run()
    } catch {
      logLine("host \(key.folder): \(error)")
      site.listenerProblem = "\(error)"
    }
  }

  /// The path of the site's socket in the home. It throws for a path that a socket address can't hold.
  static func socketPath(for key: SiteKey, in home: Home) throws -> String {
    let path = home.hostSocket(key)
    guard path.utf8.count <= maxPathBytes else {
      throw APIError(
        "the socket for \(key.folder), \(path), is \(path.utf8.count) bytes long, and a socket path holds at most "
          + "\(maxPathBytes). Move Switchboard's folder to a shorter path")
    }
    return path
  }

  /// Creates the site's folders for this user only, listens on its socket, and makes the listener the site's in
  /// the registry. It stops the site's listener before, because the new one takes over its path. The caller
  /// runs the returned listener.
  static func listen(service: Service, key: SiteKey) throws -> Server {
    let path = try socketPath(for: key, in: service.home)
    guard service.sites.site(key) != nil else { throw APIError("sbd has no site \(key.folder) to listen for") }
    service.sites.stopListener(key)
    var folders = [service.home.hostsFolder]
    for part in key.folder.split(separator: "/") { folders.append("\(folders[folders.count - 1])/\(part)") }
    for dir in folders {
      if mkdir(dir, 0o700) != 0, errno != EEXIST { throw APIError("can't create \(dir): \(UnixSocket.errnoText())") }
      var info = stat()
      // The socket is the only thing that names a request's site, so its folder must be a real folder of
      // this user that no one else can enter.
      guard lstat(dir, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
        throw APIError("\(dir) must be a folder of this user and not a link")
      }
      guard chmod(dir, 0o700) == 0 else { throw APIError("can't set the mode of \(dir): \(UnixSocket.errnoText())") }
    }
    let server = try Server(service: service, path: path, origin: .remote(key), maxLineBytes: maxLineBytes)
    try service.sites.setListener(server, for: key)
    return server
  }
}
