import Foundation
import SwitchboardCore

extension Service {
  /// A request that turns one top-level setting on or off. With `key`, it saves the setting in config.json, sets
  /// `field` for the sessions created after it, and logs `on` or `off`. The answer is the setting.
  func onOffRequest(
    _ args: JSON, _ key: String, _ field: ReferenceWritableKeyPath<Service, Bool>, refusal: String, on: String,
    off: String
  ) throws -> JSON {
    if let value = args[key] {
      guard let isOn = value.bool else { throw APIError(refusal) }
      try saveSetting(key, .bool(isOn))
      self[keyPath: field] = isOn
      logLine(isOn ? on : off)
    }
    return .object([key: .bool(self[keyPath: field])])
  }

  /// A request that sets the model of config.json's `section`. With `model`, it saves the model there, passes it to
  /// `apply`, and logs it as `who`'s model. The answer is the model that `current` reads after the save.
  func modelRequest(
    _ args: JSON, _ section: String, example: String, who: String, current: () -> String,
    apply: (String) -> Void = { _ in }
  ) throws -> JSON {
    if let value = args["model"] {
      guard let model = value.string else { throw APIError("the model is a name, such as \(example)") }
      if let problem = Manager.modelProblem(model) { throw APIError(problem) }
      try saveSetting(section: section, "model", .string(model))
      apply(model)
      logLine("\(who)'s model is \(model)")
    }
    return .object(["model": .string(current())])
  }

  /// Writes one top-level setting into config.json and keeps every other setting there. It refuses to rewrite a
  /// file that it can't read as a JSON object.
  func saveSetting(_ key: String, _ value: JSON) throws {
    try updateSettings { $0[key] = value }
  }

  /// Writes one setting into a top-level object of config.json, such as `manager`, and keeps every other setting,
  /// including the object's other keys. It refuses to replace a value of `section` that is neither an object nor
  /// null.
  func saveSetting(section: String, _ key: String, _ value: JSON) throws {
    try updateSection(section, saving: key) { $0[key] = value }
  }

  /// Lets `change` edit one top-level object of config.json. A null value counts as missing, as it does when sbd
  /// decodes the file. `what` names the change in the error for any other value that isn't an object.
  func updateSection(_ section: String, saving what: String, _ change: (inout [String: JSON]) throws -> Void) throws {
    try updateSettings { settings in
      var object: [String: JSON] = [:]
      if let existing = settings[section], existing != .null {
        guard let existing = existing.object else {
          throw APIError("config.json's \(section) isn't a JSON object, so sbd can't save \(what) there")
        }
        object = existing
      }
      try change(&object)
      settings[section] = .object(object)
    }
  }

  /// Reads config.json's top-level settings, lets `change` edit them, and writes them back. It refuses to rewrite a
  /// file whose settings the write would lose: one that it can't read as a JSON object, one that repeats a key, one
  /// that is missing although this sbd saw it, and one that changed while `change` ran.
  func updateSettings(_ change: (inout [String: JSON]) throws -> Void) throws {
    let before = try settingsData()
    var settings: [String: JSON] = [:]
    if let before {
      guard let text = String(data: before, encoding: .utf8), let json = JSON.parse(text), let object = json.object
      else {
        throw APIError("\(home.config) isn't a JSON object, so sbd can't save settings there")
      }
      guard json.holdsEveryKey(of: text) else {
        throw APIError(
          "\(home.config) has the same key twice in one object, so a save would lose one of the two values. Remove one of them, then try again"
        )
      }
      settings = object
    }
    try change(&settings)
    guard try settingsData() == before else {
      throw APIError("\(home.config) changed while sbd saved a setting there, so sbd left it alone. Try again")
    }
    // A symlinked config.json stays a symlink, because the write replaces its target.
    try (JSON.object(settings).prettyText + "\n")
      .write(toFile: try mac.realPath(home.config) ?? home.config, atomically: true, encoding: .utf8)
    configSeen.withLock { $0 = true }
  }

  /// What config.json holds, or nil when it is missing and this sbd never saw it.
  private func settingsData() throws -> Data? {
    guard configExists() else {
      guard !configSeen.withLock({ $0 }) else { throw APIError(configGone) }
      return nil
    }
    if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: home.config),
      try mac.realPath(home.config) == nil
    {
      throw APIError(
        "\(home.config) links to \(target), which sbd can't find, so it can't save settings there. Put that file back, or replace the link with a file, then try again"
      )
    }
    return try Data(contentsOf: URL(fileURLWithPath: home.config))
  }

  /// Whether something is at config.json's path, which includes a symlink whose target is missing. It records in
  /// `configSeen` that this sbd found it. A failed look that doesn't prove the file missing counts as true.
  func configExists() -> Bool {
    var status = stat()
    guard lstat(home.config, &status) == 0 else { return errno != ENOENT }
    configSeen.withLock { $0 = true }
    return true
  }

  /// The error for a config.json that is missing although this sbd saw it.
  var configGone: String {
    "\(home.config) is missing, and it was there earlier. Put it back, or restart sbd to use the defaults"
  }
}
