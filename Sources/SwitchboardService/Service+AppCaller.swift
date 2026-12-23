import Foundation
import SwitchboardCore

#if canImport(Security)
  import Security
#endif

/// Finds the program that a client's audit token names, and the app that sbd trusts.
protocol AppCodeLookup: Sendable {
  /// The app's executable. No environment variable or config key sets it.
  var appPath: String { get }
  /// The main executable of the process that `token` names, or nil when the token names no live process. A token
  /// that the kernel recorded before its process exited or exec'd names no live process.
  func codePath(of token: audit_token_t) -> String?
  /// Whether `token` still names a live process. A token stops naming its process when the process exits or execs,
  /// even when the OS gives its pid to another process.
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
    // Linux names no process by an audit token, so no client is the app or a session.
    func isLive(_ token: audit_token_t) -> Bool { false }
    func codePath(of token: audit_token_t) -> String? { nil }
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
