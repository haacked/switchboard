import SwitchboardCore

/// The requests behind `sb ext signin` and `sb ext signout`, and behind the buttons of an extension's tab.
extension Service {
  func extensionSignInRequest(_ op: String, _ args: JSON, sender: Sender) throws -> JSON {
    try requireExtensionSender(sender)
    let id = args["id"]?.string ?? ""
    switch op {
    case "extension-signin":
      let answered = try args["answer"].map { answer in
        do {
          return try JSONCoding.convert(answer, to: ApprovedSignIn.self)
        } catch {
          throw APIError("extension-signin needs the answer as its question gave it")
        }
      }
      return try JSON(
        encoding: extensions.beginSignIn(id, answered: answered, save: saveExtension) { [weak self] in
          self?.retryLinks(of: id)
        })
    case "extension-signin-wait":
      guard let attempt = args["attempt"]?.string else {
        throw APIError("extension-signin-wait needs the attempt that extension-signin answered")
      }
      return try JSON(encoding: extensions.waitForSignIn(id, attempt))
    case "extension-signin-cancel":
      return try JSON(encoding: extensions.cancelSignIn(id))
    case "extension-signout":
      return try JSON(encoding: extensions.signOut(id))
    default:
      throw APIError("unknown request \(op)")
    }
  }

  /// sbd can't tell the user's terminal from a process that left its session, so a change of an extension needs only
  /// that sbd doesn't find the sender in a session.
  func requireExtensionSender(_ sender: Sender) throws {
    switch sender {
    case .sbd, .app, .unverified: break
    case .session, .web: throw APIError(Self.extensionsRefusal)
    }
  }
}
