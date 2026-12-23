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
  /// including the object's other keys. It refuses to replace a value of `section` that isn't an object.
  func saveSetting(section: String, _ key: String, _ value: JSON) throws {
    try updateSection(section, saving: key) { $0[key] = value }
  }

  /// Lets `change` edit one top-level object of config.json. `what` names the change in the error for a value of
  /// `section` that isn't an object.
  func updateSection(_ section: String, saving what: String, _ change: (inout [String: JSON]) throws -> Void) throws {
    try updateSettings { settings in
      var object: [String: JSON] = [:]
      if let existing = settings[section] {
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
  /// file that it can't read as a JSON object.
  func updateSettings(_ change: (inout [String: JSON]) throws -> Void) throws {
    var settings: [String: JSON] = [:]
    if FileManager.default.fileExists(atPath: home.config) {
      let text = try String(contentsOfFile: home.config, encoding: .utf8)
      guard let object = JSON.parse(text)?.object else {
        throw APIError("\(home.config) isn't a JSON object, so sbd can't save settings there")
      }
      settings = object
    }
    try change(&settings)
    try (JSON.object(settings).prettyText + "\n").write(toFile: home.config, atomically: true, encoding: .utf8)
  }
}
