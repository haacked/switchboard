import Foundation
import SwitchboardCore

extension Service {
  /// config.json's `doneWorktrees`, or nil when sbd can't read or decode the file, or when a key in it repeats.
  /// A missing file gives the defaults only when this sbd never saw the file, because a program that saves the file
  /// can remove it for a moment. Any queue may call this.
  ///
  /// The default removes worktrees, so the defaults must never stand for a file that sbd couldn't read. `readConfig`
  /// returns them for such a file, and `currentConfig` caches them until the file's modification date changes, which
  /// a change of its permissions doesn't do. So this reads the file on each call.
  func doneWorktreeSettings() -> DoneWorktreeSettings? {
    let data: Data
    do {
      data = try Data(contentsOf: URL(fileURLWithPath: home.config))
    } catch {
      let exists = configExists()
      if !exists, !configSeen.withLock({ $0 }) { return DoneWorktreeSettings() }
      logLine("can't read the doneWorktrees setting: \(exists ? "\(error)" : configGone)")
      return nil
    }
    configSeen.withLock { $0 = true }
    do {
      var settings = try JSONCoding.decoder.decode(Config.self, from: data).doneWorktrees
      let text = String(decoding: data, as: UTF8.self)
      guard let json = JSON.parse(text), json.holdsEveryKey(of: text) else {
        logLine(
          "can't use \(home.config) for the doneWorktrees setting: it repeats a key, so one of the values is lost")
        return nil
      }
      settings.skipMisspelledSections(of: json)
      return settings
    } catch {
      logLine("can't decode \(home.config) for the doneWorktrees setting: \(error)")
      return nil
    }
  }

  /// The `done-worktree` request. With `remove`, it saves `doneWorktrees.remove` in config.json and keeps the
  /// overrides. The answer is the setting that config.json holds then.
  func doneWorktreeRequest(_ args: JSON) throws -> JSON {
    func read() throws -> DoneWorktreeSettings {
      guard let settings = doneWorktreeSettings() else {
        throw APIError(
          "sbd can't read \(home.config), so it keeps every session's worktree. \(home.log) says why. Fix the file, then try again"
        )
      }
      return settings
    }
    var settings = try read()
    if let value = args["remove"] {
      guard let remove = value.bool else { throw APIError("done-worktree's remove is true or false") }
      try saveSetting(section: "doneWorktrees", "remove", .bool(remove))
      settings = try read()
      logLine("doneWorktrees.remove is \(remove)")
    }
    return try JSON(encoding: DoneWorktreeStatus(settings))
  }
}
