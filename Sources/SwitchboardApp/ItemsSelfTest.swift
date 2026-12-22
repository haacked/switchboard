import AppKit
import SwitchboardCore

#if DEBUG
  /// A scripted walk through a work item source's tab, run by `bin/test-gui items` with SB_ITEMS_TEST=<source id> and
  /// SB_SHELL_TEST, which makes the click anchors that it reads. In a window 1024 pt wide it opens the tab, switches
  /// the view, searches, shows a notice, clicks Start on the item that SB_ITEMS_TEST_START names, and opens its
  /// session. Each step logs what the window shows to standard error, and the app quits at the end.
  @MainActor
  enum ItemsSelfTest {
    static func start(_ model: BoardModel) {
      let env = ProcessInfo.processInfo.environment
      guard let source = env["SB_ITEMS_TEST"], let item = env["SB_ITEMS_TEST_START"] else { return }
      Task { @MainActor in
        await run(model, source, item)
        _ = ShellSelfTest.setWidth("restore")
        log("done")
        NSApp.terminate(nil)
      }
    }

    private static func run(_ model: BoardModel, _ source: String, _ item: String) async {
      let view = MainView.source(source)
      guard await WakeSelfTest.until(60, { model.shownMainViews.contains(view) }) else { return log("no tab") }
      model.show(view)
      guard await WakeSelfTest.until(20, { ShellSelfTest.window != nil }) else { return log("no window") }
      log("width: \(ShellSelfTest.setWidth("1024"))")
      let rows = { shownIDs(model, source) }
      guard await WakeSelfTest.until(20, { !rows().isEmpty && model.issuePreset != nil }) else { return log("no rows") }
      await drawn()
      log("tab: \(ShellSelfTest.toolbarSegments())")
      log("rows: \(rows().joined(separator: ","))")
      log("panes: \(ShellSelfTest.anchors(prefix: "items-", container: nil))")
      snapshot("items-list")

      let views = model.itemSource(source)?.views.map(\.id) ?? []
      let first = rows()
      if let other = views.dropFirst().first {
        model.showItems(other, of: source)
        _ = await WakeSelfTest.until(20) { model.itemList(of: source) != nil }
        log("view \(other): \(rows().joined(separator: ","))")
        model.showItems(views[0], of: source)
        _ = await WakeSelfTest.until(20) { rows() == first }
      }
      model.work.queries[source] = item
      log("search: \(rows().joined(separator: ","))")
      model.work.queries[source] = "no item says this"
      await drawn()
      log("no match: \(rows().count) rows")
      snapshot("items-no-match")
      model.work.queries[source] = nil

      // Each poll puts sbd's state back, so this sets the state again until the window draws the notice.
      let notice = { ShellSelfTest.anchors(prefix: "items-notice", container: nil) }
      _ = await WakeSelfTest.until(10) {
        if let place = model.work.sources.firstIndex(where: { $0.id == source }) {
          model.work.sources[place].state = .needsSignIn
        }
        return notice() != "none"
      }
      log("notice: \(notice())")
      snapshot("items-notice")
      _ = await WakeSelfTest.until(20) { model.itemSource(source)?.state == .ready }

      model.work.focus[source] = item
      _ = await WakeSelfTest.until(20) {
        model.currentItem(of: source).map { model.itemState($0).detail != nil } ?? false
      }
      await drawn()
      log("start: \(ShellSelfTest.anchors(prefix: "item-start", container: "items-detail"))")
      snapshot("items-detail")
      let session = { model.currentItem(of: source).flatMap { model.itemSession($0) } }
      let state = { model.currentItem(of: source).map { model.itemState($0) } }
      var click = ""
      let clicked = await WakeSelfTest.until(10) {
        click = ShellSelfTest.click(anchor: "item-start", throughWindow: true, firstMouse: true)
        return click.hasPrefix("clicked at ")
      }
      guard clicked else { return log("Start: \(click)") }
      guard await WakeSelfTest.until(60, { session() != nil || state()?.startError != nil }), let id = session() else {
        return log("no session: \(state()?.startError ?? "no answer")")
      }
      log("started: \(id)")
      let open = { ShellSelfTest.anchors(prefix: "item-open-session", container: "items-detail") }
      _ = await WakeSelfTest.until(10) { open() != "none" }
      log("open: \(open())")
      snapshot("items-started")

      if let row = model.currentItem(of: source) { model.openItemSession(row) }
      let badge = { ShellSelfTest.anchors(prefix: "session-item", container: "session-header") }
      _ = await WakeSelfTest.until(30) { model.selection == id && badge() != "none" }
      await drawn()
      log("badge: \(badge())")
      log("header: \(ShellSelfTest.frame(of: "session-header"))")
      snapshot("items-session")
    }

    private static func shownIDs(_ model: BoardModel, _ source: String) -> [String] {
      model.shownItems(of: source).map(\.id)
    }

    private static func snapshot(_ name: String) {
      if let folder = ShellSelfTest.folder { Snapshot.write(to: "\(folder)/\(name).png") }
    }

    /// Gives SwiftUI time to draw the model's last change.
    private static func drawn() async { try? await Task.sleep(for: .seconds(0.5)) }

    private static func log(_ text: String) { FileHandle.standardError.write(Data("itemstest: \(text)\n".utf8)) }
  }
#endif
