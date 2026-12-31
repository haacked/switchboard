import Foundation
import SwitchboardCore

/// This Mac's live cap as Settings ▸ General shows it.
enum LiveLimit: Equatable {
  case cap(Int)
  case unlimited

  init(_ status: LiveStatus) { self = status.cap.map(LiveLimit.cap) ?? .unlimited }

  /// The cap, or nil without one.
  var cap: Int? {
    if case .cap(let n) = self { return n }
    return nil
  }
}

/// A tab of the Settings window.
enum SettingsTab: String, CaseIterable {
  case general, terminal, issues, selfDriving, extensions, advanced
}

extension BoardModel {
  /// Reads this Mac's live cap and the auto mode, shell, Done removal, and Done worktree settings from sbd for Settings
  /// ▸ General. The reads change nothing, so they skip the refresh that `perform` runs after each request.
  func loadSettings() {
    let send = send
    worker.async {
      let live = try? send("live", [:])
      let autoMode = try? send("auto-mode", [:])
      let openShell = try? send("open-shell", [:])
      let autoRemove = try? send("auto-remove", [:])
      let doneWorktree = Result { try send("done-worktree", [:]) }
      Task { @MainActor in
        if self.pendingSettingWrites["live", default: 0] == 0 { live.map(self.applyLive) }
        if self.pendingSettingWrites["auto-mode", default: 0] == 0 { autoMode.map(self.applyAutoMode) }
        if self.pendingSettingWrites["open-shell", default: 0] == 0 { openShell.map(self.applyOpenShell) }
        if self.pendingSettingWrites["auto-remove", default: 0] == 0 { autoRemove.map(self.applyAutoRemove) }
        self.showDoneWorktrees(doneWorktree)
      }
    }
  }

  /// How often Settings ▸ General asks sbd for its sources while it shows. sbd pushes no change, so the row learns of
  /// a change only at the next read.
  static let prSourcesInterval: Duration = .seconds(5)

  /// Reads sbd's sources for the GitHub row. At most one read runs at a time. An sbd without the op, or with a report
  /// that this app can't decode, reads as older. Any other failure keeps the last answer.
  func loadPRSources() {
    guard !prSourcesLoading else { return }
    prSourcesLoading = true
    let send = send
    sourcesWork.async {
      let read: PRUpdatesRow.Read?
      do {
        let reply = try send("sources", [:])
        read = (try? JSONCoding.convert(reply, to: PRSources.self)).map { .report($0.rowFields) } ?? .olderSbd
      } catch {
        read = "\(error)".contains("unknown request sources") ? .olderSbd : nil
      }
      Task { @MainActor in
        self.prSourcesLoading = false
        if let read, self.prSources != read { self.prSources = read }
      }
    }
  }

  /// Sets this Mac's live cap.
  func setLiveCap(_ cap: Int) {
    guard liveLimit != .cap(cap) else { return }
    liveLimit = .cap(cap)
    changeSetting("live", ["cap": .number(Double(cap))], apply: applyLive)
  }

  /// Removes this Mac's live cap.
  func removeLiveCap() {
    guard liveLimit != .unlimited else { return }
    liveLimit = .unlimited
    changeSetting("live", ["unlimited": true], apply: applyLive)
  }

  /// Sets whether new sessions start in auto mode.
  func setAutoMode(_ on: Bool) {
    defaultAutoMode = on
    changeSetting("auto-mode", ["autoMode": .bool(on)], apply: applyAutoMode)
  }

  /// Sets whether new sessions open a shell.
  func setOpenShell(_ on: Bool) {
    openShellByDefault = on
    changeSetting("open-shell", ["openShell": .bool(on)], apply: applyOpenShell)
  }

  /// Reads the Done removal age and sbd's last sweep, which the Settings window shows while it is open. A sweep starts
  /// on a tick after a set, so the answer to the set carries the sweep before it.
  func loadAutoRemove() {
    let send = send
    worker.async {
      let reply = try? send("auto-remove", [:])
      Task { @MainActor in
        if self.pendingSettingWrites["auto-remove", default: 0] == 0 { reply.map(self.applyAutoRemove) }
      }
    }
  }

  /// Reads the Done worktree setting, which the user can fix in config.json while the Settings window is open.
  func loadDoneWorktrees() {
    let send = send
    worker.async {
      let read = Result { try send("done-worktree", [:]) }
      Task { @MainActor in self.showDoneWorktrees(read) }
    }
  }

  private func showDoneWorktrees(_ read: Result<JSON, any Error>) {
    guard pendingSettingWrites["done-worktree", default: 0] == 0 else { return }
    switch read {
    case .success(let reply): applyDoneWorktrees(reply)
    case .failure(let error): setDoneWorktrees(nil, error: "\(error)")
    }
  }

  /// Sets how many days a session stays Done before sbd removes it. 0 turns the removal off.
  func setAutoRemoveDays(_ days: Int) {
    autoRemove?.days = days
    changeSetting("auto-remove", ["days": .number(Double(days))], apply: applyAutoRemove)
  }

  /// Whether sbd removes the worktree of a session that is marked Done, in a repository that config.json doesn't name.
  /// It is false until sbd answers, and while sbd keeps every worktree because it can't read the setting.
  var removesDoneWorktrees: Bool { doneWorktrees.map { $0.remove && $0.problem == nil } ?? false }

  /// Sets whether sbd removes the worktree of a session that is marked Done.
  func setRemoveDoneWorktrees(_ on: Bool) {
    doneWorktrees?.remove = on
    changeSetting("done-worktree", ["remove": .bool(on)], apply: applyDoneWorktrees)
  }

  /// Makes new sessions run under the account. Unlike the toolbar's account menu, it never offers to move
  /// sessions, because that dialog belongs to the main window and would open behind Settings.
  func setDefaultAccount(_ folder: String) {
    changeSetting("account-use", ["account": .string(folder)]) { _ in }
  }

  /// Shows the Settings window at `tab`.
  func openSettings(_ tab: SettingsTab) {
    settingsTab = tab
    showSettings?()
  }

  /// Shows Settings ▸ Extensions at the extension.
  func openExtensionSettings(_ id: String) {
    showingExtensions = false
    extensionInSettings = id
    openSettings(.extensions)
  }

  /// Sends a Settings ▸ General change. A refusal shows in Settings instead of the main window's banner, and the
  /// controls go back to sbd's settings.
  private func changeSetting(_ op: String, _ args: [String: JSON], apply: @escaping (JSON) -> Void) {
    pendingSettingWrites[op, default: 0] += 1
    perform(
      op, args,
      then: { reply in
        self.settingsError = nil
        if self.finishSettingWrite(op) { apply(reply) }
      },
      failed: { error in
        self.settingsError = "\(error)"
        if self.finishSettingWrite(op) { self.loadSettings() }
      })
  }

  /// Counts the answer to a write of `op`, and gives whether it answers the newest one.
  private func finishSettingWrite(_ op: String) -> Bool {
    pendingSettingWrites[op, default: 1] -= 1
    return pendingSettingWrites[op] == 0
  }

  private func applyLive(_ reply: JSON) {
    if let status = try? JSONCoding.convert(reply, to: LiveStatus.self) { liveLimit = LiveLimit(status) }
  }

  private func applyAutoMode(_ reply: JSON) {
    if let on = reply["autoMode"]?.bool { defaultAutoMode = on }
  }

  private func applyOpenShell(_ reply: JSON) {
    if let on = reply["openShell"]?.bool { openShellByDefault = on }
  }

  private func applyAutoRemove(_ reply: JSON) {
    if let status = try? JSONCoding.convert(reply, to: AutoRemoveStatus.self) { autoRemove = status }
  }

  /// Unlike the other settings, a failed read drops the last value, because sbd then keeps every worktree.
  private func applyDoneWorktrees(_ reply: JSON) {
    setDoneWorktrees(try? JSONCoding.convert(reply, to: DoneWorktreeStatus.self), error: nil)
  }

  /// Settings reads the setting every few seconds, and each assignment redraws every view that observes the model.
  private func setDoneWorktrees(_ status: DoneWorktreeStatus?, error: String?) {
    if doneWorktrees != status { doneWorktrees = status }
    if doneWorktreesError != error { doneWorktreesError = error }
  }
}
