import AppKit
import SwitchboardCore

#if DEBUG
  /// A scripted walk through a work item source's tab, run by `bin/test-gui items` with SB_ITEMS_TEST=<source id> and
  /// SB_SHELL_TEST, which makes the click anchors that it reads. In a window 1024 pt wide it opens the tab with the
  /// rail, picks another view in the list's view picker, fails that view's read, picks the first view
  /// again, types in the search field and empties it, shows the notice of a sign-in that waits, clicks Start on the
  /// item that SB_ITEMS_TEST_START names, and clicks Open Session. Each step logs what the window shows to standard
  /// error, and the app quits at the end. The steps that log rows log the rows that the window drew, from the top down.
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
      guard await WakeSelfTest.until(20, { ShellSelfTest.window != nil }) else { return log("no window") }
      log("width: \(ShellSelfTest.setWidth("1024"))")
      var press = "no tab"
      _ = await WakeSelfTest.until(20) {
        guard let tab = model.tabs.first(where: { $0.view == view }) else { return false }
        press = ShellSelfTest.click(anchor: "rail-tab-\(tab.title)", throughWindow: true, firstMouse: true)
        if press.hasPrefix("clicked at ") { press = "pressed" }
        return press == "pressed"
      }
      log("open tab: \(press)")
      guard await WakeSelfTest.until(10, { model.visibleView == view }) else { return log("the tab did not open") }
      let rows = { shownIDs(model, source) }
      guard await WakeSelfTest.until(20, { !rows().isEmpty && model.issuePreset != nil }) else { return log("no rows") }
      await drawn()
      log("tab: \(ShellSelfTest.anchors(prefix: "rail-tab-", container: Rail.tabsAnchor))")
      log("rows: \(rows().joined(separator: ","))")
      log("drawn: \(drawnRows())")
      log("panes: \(ShellSelfTest.anchors(prefix: "items-", container: nil))")
      snapshot("items-list")

      let views = model.itemSource(source)?.views ?? []
      let first = drawnRows()
      let notice = { ShellSelfTest.anchors(prefix: "items-notice", container: nil) }
      if let other = views.dropFirst().first {
        log("pick \(other.id): \(ShellSelfTest.pick(other.title))")
        _ = await WakeSelfTest.until(20) { model.itemList(of: source)?.view == other.id && drawnRows() != first }
        log("view \(other.id): \(drawnRows())")
        // Each poll puts sbd's list back, so this sets the failure again until the window draws the notice.
        let page = WorkItemsState.Page(source: source, view: other.id)
        _ = await WakeSelfTest.until(10) {
          model.work.lists[page] = nil
          model.work.readErrors[page] = "The self-test failed this read"
          return notice() != "none"
        }
        log("failed view: \(notice())")
        snapshot("items-failed-view")
        log("pick \(views[0].id): \(ShellSelfTest.pick(views[0].title))")
        _ = await WakeSelfTest.until(20) { drawnRows() == first }
        log("view \(views[0].id): \(drawnRows())")
      }
      let search = { ShellSelfTest.fill(placeholder: WorkItemsView.searchPrompt, with: $0, submit: false) }
      log("type: \(search(item))")
      _ = await WakeSelfTest.until(10) { drawnRows() != first }
      log("search: \(drawnRows())")
      log("type: \(search(" no item says this"))")
      _ = await WakeSelfTest.until(10) { drawnRows() == "none" }
      log("no match: \(drawnRows())")
      snapshot("items-no-match")
      log("type: \(search(""))")
      _ = await WakeSelfTest.until(10) { drawnRows() == first }
      log("cleared: \(drawnRows())")

      // Each poll puts sbd's state back, so this sets the state again until the window draws the notice.
      _ = await WakeSelfTest.until(10) {
        if let place = model.work.sources.firstIndex(where: { $0.id == source }) {
          model.work.sources[place].state = .needsSignIn
          model.work.sources[place].signIn = .init(signedIn: false, waiting: true)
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

      let opened = await WakeSelfTest.until(10) {
        click = ShellSelfTest.click(anchor: "item-open-session", throughWindow: true, firstMouse: true)
        return click.hasPrefix("clicked at ")
      }
      guard opened else { return log("Open Session: \(click)") }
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

    /// The rows that the window drew in the list from the top down, such as `item-row-A:in,item-row-B:in`, or `none`.
    /// On macOS 26 the anchor of a removed row stays in the window, so this leaves out each row that the list's own
    /// anchor doesn't name.
    private static func drawnRows() -> String {
      let listed = ShellSelfTest.anchorNames(prefix: WorkItemRows.anchor).flatMap {
        $0.split(separator: " ").dropFirst()
      }
      let rows = ShellSelfTest.anchors(prefix: "item-row-", container: "items-list", drawnOrder: true)
        .split(separator: ",")
        .filter { row in listed.contains { row.hasPrefix("item-row-\($0):") } }
      return rows.isEmpty ? "none" : rows.joined(separator: ",")
    }

    private static func snapshot(_ name: String) {
      if let folder = ShellSelfTest.folder { Snapshot.write(to: "\(folder)/\(name).png") }
    }

    /// Gives SwiftUI time to draw the model's last change.
    private static func drawn() async { try? await Task.sleep(for: .seconds(0.5)) }

    private static func log(_ text: String) { FileHandle.standardError.write(Data("itemstest: \(text)\n".utf8)) }
  }
#endif
