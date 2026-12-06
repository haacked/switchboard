import Foundation
import Security
import SwitchboardCore

/// Finds the program that a client's audit token names, and the app that sbd trusts.
protocol AppCodeLookup: Sendable {
  /// The app's executable. No environment variable or config key sets it.
  var appPath: String { get }
  /// The main executable of the process that `token` names, or nil when the token names no live process. A token
  /// that the kernel recorded before its process exited or exec'd names no live process.
  func codePath(of token: audit_token_t) -> String?
}

/// The lookup that sbd uses. It expects the `Switchboard` executable in sbd's own folder, which is
/// `Contents/MacOS` in the app bundle and the build folder in a build.
struct SecAppCodeLookup: AppCodeLookup {
  let appPath: String

  init(appPath: String = siblingExecutable("Switchboard")) {
    self.appPath = appPath
  }

  func codePath(of token: audit_token_t) -> String? {
    let audit = withUnsafeBytes(of: token) { Data($0) }
    var guest: SecCode?
    var staticCode: SecStaticCode?
    var info: CFDictionary?
    guard
      SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: audit] as CFDictionary, [], &guest)
        == errSecSuccess,
      let guest, SecCodeCopyStaticCode(guest, [], &staticCode) == errSecSuccess, let staticCode,
      SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess
    else { return nil }
    // `SecCodeCopyPath` names the bundle of an app. The main executable is the file inside it.
    return ((info as NSDictionary?)?[kSecCodeInfoMainExecutable] as? URL)?.path
  }
}

extension Service {
  /// The group requests that store what the app approves, or that only the app may send. `route` asks `isApp` about
  /// each one.
  static let appWriteOps: Set<String> = [
    "group-add", "group-describe", "group-describe-approve", "group-link-add", "group-link-approve",
  ]

  /// Whether the request comes from the Switchboard app beside sbd. It is true only when the request comes from
  /// this Mac's socket, sbd read the client's pid and audit token at connect, the token still names a live process
  /// whose executable resolves to the same file as `appCode.appPath` after symlinks resolve, and the client runs
  /// outside every session as `isOutsideSessions` decides. A client that connects and then execs the app fails,
  /// because the token from its connect names the program that connected. It runs off the state queue, because it
  /// takes a snapshot.
  func isApp(origin: RequestOrigin, caller: Caller) -> Bool {
    guard origin == .mac, case .client(let pid?, let token?) = caller,
      let code = appCode.codePath(of: token).flatMap(realPath), let app = realPath(appCode.appPath), code == app
    else { return false }
    return isOutsideSessions(pid: pid)
  }
}
