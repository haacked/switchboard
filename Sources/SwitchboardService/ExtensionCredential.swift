import Foundation
import SwitchboardCore
import os

/// What sbd signs in to an extension's MCP server with.
protocol ExtensionCredential: Sendable {
  /// What keeps the source from calling its server, or nil. It reads no Keychain, because the app asks for it every
  /// few seconds.
  var blocked: SourceDescriptor.State? { get }
  /// Whether the last read of the Keychain found the credential.
  var isSet: Bool { get }
  /// Whether no read of the Keychain has worked, so it can hold the credential although `isSet` is false.
  var isUnknown: Bool { get }
  /// How far the browser sign-in is, or nil for a credential that needs no browser.
  var signIn: SignInProgress? { get }
  /// Reads the credential from the Keychain unless an earlier read found it.
  func load()
  /// The header that signs in a request, and the secret in its value. It throws without a credential.
  func header() throws -> (name: String, value: String, secret: String)
  /// Takes note that the server refused the secret. It answers whether the caller may try again with a new `header`.
  /// `afterRetry` says that the refused request was such a second try.
  func rejected(_ secret: String, afterRetry: Bool) throws -> Bool
}

/// An API key that the user entered.
final class APIKeyCredential: ExtensionCredential {
  private enum KeyState {
    case unread, missing
    case found(String)
    case failed(String)
  }

  private let apiKey: ExtensionManifest.Server.APIKey
  /// Reads the API key. nil means that the Keychain has none.
  private let readKey: @Sendable () throws -> String?
  private let key = OSAllocatedUnfairLock(initialState: KeyState.unread)

  init(_ apiKey: ExtensionManifest.Server.APIKey, readKey: @escaping @Sendable () throws -> String?) {
    self.apiKey = apiKey
    self.readKey = readKey
  }

  private var found: String? { if case .found(let key) = key.withLock({ $0 }) { key } else { nil } }

  var isSet: Bool { found != nil }

  var isUnknown: Bool {
    switch key.withLock({ $0 }) {
    case .unread, .failed: true
    case .missing, .found: false
    }
  }

  var signIn: SignInProgress? { nil }

  var blocked: SourceDescriptor.State? {
    switch key.withLock({ $0 }) {
    case .missing: .needsSettings
    case .failed(let why): .failed(why)
    case .unread, .found: nil
    }
  }

  func load() {
    guard !isSet else { return }
    let read: KeyState
    do {
      read = try readKey().map(KeyState.found) ?? .missing
    } catch {
      read = .failed("\(error)")
    }
    key.withLock { $0 = read }
  }

  func header() throws -> (name: String, value: String, secret: String) {
    guard let key = found else { throw APIError("sbd has no value for the setting \(apiKey.setting)") }
    return (apiKey.header, apiKey.prefix + key, key)
  }

  func rejected(_ secret: String, afterRetry: Bool) -> Bool { false }
}
