import Foundation
import SwitchboardCore

#if !os(Linux)
  import Security
#endif

/// Finds the program that a client's audit token names, and the app that sbd trusts.
protocol AppCodeLookup: Sendable {
  /// The app's executable. No environment variable or config key sets it.
  var appPath: String { get }
  /// The main executable of the process that `token` names, or nil when the token names no live process. A token
  /// that the kernel recorded before its process exited names no live process. On macOS, neither does one from before
  /// an exec.
  func codePath(of token: audit_token_t) -> String?
  /// Whether `token` still names a live process. A token stops naming its process when the process exits, even
  /// when the OS gives its pid to another process. On macOS it also stops when the process execs.
  func isLive(_ token: audit_token_t) -> Bool
}

/// The lookup that sbd uses. It expects the `Switchboard` executable in sbd's own folder, which is
/// `Contents/MacOS` in the app bundle and the build folder in a build.
struct SecAppCodeLookup: AppCodeLookup {
  let appPath: String

  init(appPath: String = siblingExecutable("Switchboard")) {
    self.appPath = appPath
  }

  #if os(Linux)
    // Weaker than macOS's check: a client that connects and then runs the app's program passes for the app. Only CI
    // runs sbd on Linux, so no user's sessions depend on this check.
    func isLive(_ token: audit_token_t) -> Bool {
      guard let row = Processes.row(of: token.pid) else { return false }
      return !row.isZombie && row.startTime == token.startTime
    }

    func codePath(of token: audit_token_t) -> String? {
      let path = ProcessTable.programPath(of: token.pid)
      // The check comes after the read, so the path can't be that of a later process with the pid.
      return isLive(token) ? path : nil
    }
  #else
    func isLive(_ token: audit_token_t) -> Bool {
      let audit = withUnsafeBytes(of: token) { Data($0) }
      var guest: SecCode?
      return SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: audit] as CFDictionary, [], &guest)
        == errSecSuccess && guest != nil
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
  #endif
}

extension Service {
  /// The group requests that store what the app approves, or that only the app may send. `route` passes them
  /// whether `sender` found the app.
  static let appWriteOps: Set<String> = [
    "group-add", "group-describe", "group-describe-approve", "group-link-add", "group-link-approve",
  ]

  /// Whether `token` names a live process whose executable resolves to the same file as `appCode.appPath` after
  /// symlinks resolve.
  func runsApp(_ token: audit_token_t) -> Bool {
    guard let code = appCode.codePath(of: token).flatMap(realPath), let app = realPath(appCode.appPath) else {
      return false
    }
    return code == app
  }
}
