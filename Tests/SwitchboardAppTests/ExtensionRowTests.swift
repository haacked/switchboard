import AppKit
import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

@Suite struct ExtensionRowTests {
  // MARK: An installed extension

  private static func row(
    _ state: SourceDescriptor.State, enabled: Bool = true, updateAvailable: Bool? = nil
  ) -> ExtensionRow {
    ExtensionRow(
      SampleExtension.info(
        from: SampleExtension.origin("a"), enabled: enabled, state: state, updateAvailable: updateAvailable))
  }

  /// Off comes first, because sbd reads nothing for it. What keeps an extension from working comes before an update.
  @Test(
    arguments: [
      (.ready, true, nil, "Ready"), (.ready, true, false, "Ready"), (.ready, true, true, "Update available"),
      (.needsSignIn, true, nil, "Needs sign-in"), (.needsSettings, true, nil, "Needs settings"),
      (.needsApproval, true, nil, "Needs approval"), (.needsApproval, true, true, "Needs approval"),
      (.ready, false, true, "Off"), (.needsApproval, false, nil, "Off"),
    ] as [(SourceDescriptor.State, Bool, Bool?, String)])
  func theRowSaysItsState(_ state: SourceDescriptor.State, _ enabled: Bool, _ update: Bool?, _ text: String) {
    #expect(Self.row(state, enabled: enabled, updateAvailable: update).stateText == text)
  }

  @Test func aFailedRowSaysWhy() {
    let text = Self.row(.failed("the manifest's SHA-256 differs")).stateText

    #expect(text.contains("Failed") && text.contains("the manifest's SHA-256 differs"))
  }

  @Test(
    arguments: [
      (.ready, nil, []), (.ready, true, ["Update"]), (.needsApproval, nil, ["Review…"]),
      (.needsApproval, true, ["Review…", "Update"]), (.failed("no file"), true, ["Update"]),
    ] as [(SourceDescriptor.State, Bool?, Set<String>)])
  func theRowOffersTheReviewAndTheUpdate(_ state: SourceDescriptor.State, _ update: Bool?, _ buttons: Set<String>) {
    #expect(Set(Self.row(state, updateAvailable: update).buttons.map(\.title)) == buttons)
  }

  @Test func theRowSaysWhyThereAreNoUpdates() throws {
    let ref = SampleExtension.marketplace
    let read = SampleExtension.listing([SampleExtension.entry()])
    let failed = MarketplaceListing(marketplace: ref, error: "gh: not found")
    let other = MarketplaceListing(marketplace: SampleExtension.otherMarketplace, error: "gh: not found")
    let skipped = MarketplaceListing(
      marketplace: ref,
      file: try MarketplaceFile(
        text: #"{"schema": 1, "name": "Acme", "extensions": [{"id": "\#(SampleExtension.id)", "runsCode": true}]}"#))
    let local = ExtensionRow(SampleExtension.info(from: nil))

    #expect(local.updateProblem(in: [read])?.contains("local file") == true)
    #expect(Self.row(.ready).updateProblem(in: []) == nil)
    #expect(Self.row(.ready).updateProblem(in: [read]) == nil)
    #expect(Self.row(.ready).updateProblem(in: [failed])?.contains("gh: not found") == true)
    #expect(Self.row(.ready).updateProblem(in: [skipped])?.contains("runs code") == true)
    #expect(Self.row(.ready).updateProblem(in: [other])?.contains("config.json") == true)
  }

  // MARK: The settings form

  /// An update can turn a secret into a plain setting. The typed key would then show, and Save would write it to
  /// config.json.
  @Test func aTypedKeyIsDroppedWhenItsSettingStopsBeingASecret() {
    let setting = { (secret: Bool) in
      ExtensionInfo.Setting(key: "token", label: "API key", secret: secret, optional: false, value: nil, isSet: false)
    }
    var form = ExtensionSettingsForm([setting(true)])
    form.setText("made-up-key", of: "token")

    form.load([setting(false)])

    #expect(form.text(of: "token") == "")
    #expect(form.values.isEmpty)
  }

  @Test func theCloseOfTheWindowDropsOnlyTypedKeys() {
    var form = ExtensionSettingsForm([
      .init(key: "token", label: "API key", secret: true, optional: false, value: nil, isSet: false),
      .init(key: "project", label: "Project", secret: false, optional: false, value: nil, isSet: false),
    ])
    form.setText("made-up-key", of: "token")
    form.setText("web", of: "project")

    form.dropTypedSecrets()

    #expect(form.text(of: "token") == "")
    #expect(form.values == ["project": "web"])
  }

  /// sbd reports `isSet` as false when it can't read the Keychain, so the pane must not take that as "no key".
  @Test func anUnreadableKeychainIsNotCalledAMissingKey() {
    let setting = { (isSet: Bool, isUnknown: Bool?) in
      ExtensionInfo.Setting(
        key: "token", label: "API key", secret: true, optional: false, value: nil, isSet: isSet, isUnknown: isUnknown)
    }
    let missing = ExtensionSettingsForm([setting(false, nil)])
    var form = ExtensionSettingsForm([setting(false, true)])

    #expect(missing.secretCaption("token").contains("No key is saved") && !missing.canClear("token"))
    #expect(form.secretCaption("token").contains("can't tell"), "\(form.secretCaption("token"))")
    #expect(!form.isSaved("token"))
    #expect(form.canClear("token"))

    form.clear("token")
    form.load([setting(false, true)])
    #expect(form.clears("token") && form.values == ["token": .null], "the pane reads again every 2 seconds")

    form.load([setting(true, nil)])
    #expect(form.clears("token"))

    form.load([setting(false, nil)])
    #expect(!form.clears("token") && form.values.isEmpty)
  }

  /// The field stays empty, so an edit of another setting never saves the default as the user's own value.
  @Test func aDefaultShowsAsThePromptOfAnEmptyField() {
    let setting = { (value: String?, isDefault: Bool?) in
      ExtensionInfo.Setting(
        key: "app", label: "App", secret: false, optional: false, value: value,
        isSet: value != nil && isDefault != true, isDefault: isDefault)
    }
    var form = ExtensionSettingsForm([setting("https://app.example.com", true)])

    #expect(form.text(of: "app") == "" && form.prompt("app") == "https://app.example.com")
    #expect(form.defaultCaption("app")?.contains("default") == true)
    form.setText(" ", of: "app")
    #expect(form.values.isEmpty)
    form.setText("https://b.example.com", of: "app")
    #expect(form.values == ["app": "https://b.example.com"] && form.defaultCaption("app") == nil)

    form.load([setting("https://b.example.com", nil)])
    #expect(form.text(of: "app") == "https://b.example.com" && form.defaultCaption("app") == nil)
    form.setText("", of: "app")
    #expect(form.values == ["app": .null], "sbd then uses the default again")
    #expect(ExtensionSettingsForm([setting(nil, nil)]).prompt("app") == "Required")
  }

  // MARK: A marketplace's entry

  /// The entry has version b. sbd refuses an install over a local file or over another marketplace's extension. GitHub
  /// ignores the case of a repository's name.
  @Test(
    arguments: [
      (nil, "Install", nil),
      (.some(.some(SampleExtension.origin("a"))), "Update", nil),
      (.some(.some(SampleExtension.origin("b"))), nil, "Installed"),
      (
        .some(
          .some(
            SampleExtension.origin(
              "a", marketplace: try! MarketplaceRef("Acme/Switchboard-Extensions:marketplace.json")))),
        "Update", nil
      ),
      (
        .some(.some(SampleExtension.origin("a", marketplace: SampleExtension.otherMarketplace))), nil,
        SampleExtension.otherMarketplace.text
      ),
      (.some(.none), nil, "a local file"),
    ] as [(ExtensionOrigin??, String?, String?)])
  func anEntryOffersAnInstallAnUpdateOrAReason(
    _ installed: ExtensionOrigin??, _ button: String?, _ reason: String?
  ) {
    let row = MarketplaceEntryRow(
      SampleExtension.entry(SampleExtension.origin("b")), from: SampleExtension.marketplace,
      installed: installed.map { SampleExtension.info(from: $0) })

    #expect(row.button?.title == button)
    if let reason {
      #expect(row.reason?.contains(reason) == true)
    } else {
      #expect(row.reason == nil)
    }
  }

  /// An install reads the marketplace again, so it can install a newer version than the one that the app listed.
  @Test(arguments: [(false, nil, "Installed"), (true, "Update", nil)] as [(Bool, String?, String?)])
  func whatSbdSaysOfAnUpdateWinsOverAnOldListing(_ hasUpdate: Bool, _ button: String?, _ reason: String?) {
    let row = MarketplaceEntryRow(
      SampleExtension.entry(SampleExtension.origin("b")), from: SampleExtension.marketplace,
      installed: SampleExtension.info(from: SampleExtension.origin("c"), updateAvailable: hasUpdate))

    #expect(row.button?.title == button)
    #expect(row.reason == reason)
  }
}

extension ExtensionRowTests {
  /// What the approval sheet shows. It is nested, so the filter `ExtensionRowTests` runs it.
  @Suite struct Sheet {
    private typealias Change = ExtensionPermissions.Change

    /// A manifest with an API key, a holder, and a link with its own takeover.
    private static let withKey = SampleExtension.manifest([
      "server": [
        "transport": "http", "url": "https://tickets.example.com/mcp", "auth": "apiKey",
        "apiKey": ["header": "X-Acme-Key", "setting": "token"],
      ],
      "settings": [["key": "token", "label": "API key", "type": "secret"]],
      "detail": [
        "tool": "get_ticket", "args": ["key": "{item.id}"], "body": "$.text", "holder": ["name": "$.owner"],
      ],
      "actions": [
        ["id": "close", "title": "Close", "confirm": "Close it?", "tool": "close_ticket", "args": ["key": "{item.id}"]]
      ],
      "start": ["prompt": "Fix {title}.\n\n{body}"],
      "link": [
        "start": [["tool": "take_ticket", "args": ["key": "{item.id}"]]],
        "startToken": "$.claim.id",
        "takeover": [["tool": "take_over_ticket", "args": ["key": "{item.id}"]]],
        "endMerged": [["tool": "finish_ticket", "args": ["key": "{item.id}"]]],
      ],
    ])

    /// A manifest with a sign-in in the browser, which its sessions get too. Its start also runs for a takeover.
    private static let withBrowser = SampleExtension.manifest([
      "server": [
        "transport": "http", "url": "https://bugs.example.com/mcp", "auth": "oauth",
        "oauth": ["clientId": "switchboard-desktop", "callbackPort": 8765],
      ],
      "sessionMcp": true,
      "link": ["start": [["tool": "take_ticket", "args": ["key": "{item.id}"]]]],
    ])

    private static func sheet(_ offer: ExtensionOffer) -> ExtensionReview {
      ExtensionReview(offer: offer, file: nil, surface: .popover)
    }

    private static func sheet(approving manifest: ExtensionManifest) throws -> ExtensionReview {
      try #require(
        ExtensionReview(approving: SampleExtension.info(manifest, state: .needsApproval), surface: .popover))
    }

    /// The rows that the extension would have, without the removed ones.
    private static func texts(_ sheet: ExtensionReview) -> [String] {
      sheet.rows.filter { $0.mark != .removed }.map(\.text)
    }

    private static func texts(_ sheet: ExtensionReview, _ mark: Change.Mark) -> [String] {
      sheet.rows.filter { $0.mark == mark }.map(\.text)
    }

    private static let partsWithKey = [
      "https://tickets.example.com/mcp",
      "an API key in the header X-Acme-Key",
      "list_tickets {}, when sbd lists open",
      #"get_ticket {"key":"{item.id}"}, when sbd shows an item"#,
      #"close_ticket {"key":"{item.id}"}, when you choose "Close" and confirm it"#,
      #"take_ticket {"key":"{item.id}"}, when a session starts on an item"#,
      #"take_over_ticket {"key":"{item.id}"}, when you take an item over from its holder"#,
      #"finish_ticket {"key":"{item.id}"}, when a session with a merged PR ends or releases the item"#,
      "the value at $.claim.id in the first answer when an item is started or taken over",
      "list.rows: $.tickets", "item.id: $.key",
      "detail.holder.name: $.owner",
      "Fix {title}.\n\n{body}",
    ]

    private static let partsWithBrowser = [
      "https://bugs.example.com/mcp",
      "in the browser, as the client switchboard-desktop, with the callback port 8765",
      "list_tickets {}, when sbd lists open",
      #"take_ticket {"key":"{item.id}"}, when a session starts on an item, or you take one over from its holder"#,
      "each session that you start from it on this Mac gets this server, with every tool that it has, and signs in "
        + "itself",
      "list.rows: $.tickets", "item.id: $.key",
    ]

    /// An offer and an installed extension that needs an approval show the same parts. The new set has nothing to
    /// compare with, so no row has a mark.
    @Test(arguments: [(withKey, partsWithKey), (withBrowser, partsWithBrowser)], [true, false])
    func eachPartOfTheApprovedSetHasARow(
      _ sample: (manifest: ExtensionManifest, parts: [String]), _ isOffer: Bool
    ) throws {
      let sheet =
        isOffer ? Self.sheet(SampleExtension.offer(sample.manifest)) : try Self.sheet(approving: sample.manifest)

      let shown = Self.texts(sheet)
      #expect(sample.parts.filter { !shown.contains($0) } == [])
      #expect(sheet.rows.allSatisfy { $0.mark == .same })
    }

    @Test func aSetWithoutWritesSaysSo() {
      let rows = Self.sheet(SampleExtension.offer()).rows

      #expect(rows.contains { $0.section == "tools that write" && $0.text == "none" })
    }

    // MARK: Changes

    @Test func anUpdateMarksWhatItAddsAndWhatItRemoves() {
      let old = (manifest: SampleExtension.manifest(), source: SampleExtension.origin("a"))
      let offer = SampleExtension.offer(SampleExtension.moved(), from: old.source, over: old)

      let sheet = Self.sheet(offer)

      #expect(Self.texts(sheet, .added) == ["https://bugs.example.com/mcp"])
      #expect(Self.texts(sheet, .removed) == ["https://tickets.example.com/mcp"])
    }

    /// The sheet scrolls, so a change below the first screen could be approved without being seen.
    @Test func theChangedSectionsComeFirstAndNoRowIsLost() throws {
      let old = (manifest: SampleExtension.manifest(), source: SampleExtension.origin("a"))
      let offer = SampleExtension.offer(SampleExtension.moved(), from: old.source, over: old)

      let sheet = Self.sheet(offer)

      let sections = sheet.sections
      let first = try #require(sections.first)
      #expect(Set(first.map(\.text)) == ["https://tickets.example.com/mcp", "https://bugs.example.com/mcp"])
      #expect(sections.dropFirst().joined().allSatisfy { $0.mark == .same })
      let texts = { (rows: [Change]) in rows.map { "\($0.section): \($0.text)" }.sorted() }
      #expect(texts(Array(sections.joined())) == texts(sheet.about + sheet.rows))
      #expect(sheet.changeText == "2 rows change. They come first.")
    }

    /// The user reads the list from its top, and what the extension says about itself could fill the first screen.
    @Test func thePermissionsComeBeforeTheNameAndTheOrigin() throws {
      let sheets = [
        Self.sheet(SampleExtension.offer(Self.withKey)), Self.sheet(SampleExtension.offer(from: nil)),
        try Self.sheet(approving: Self.withBrowser),
      ]
      for sheet in sheets {
        let titles = sheet.sections.map { $0[0].section }
        let about = ["name", "id", "version", "description", "publisher", "repository", "path", "commit", "comes from"]
        let first = try #require(titles.firstIndex { about.contains($0) })

        #expect(titles.first == "server")
        #expect(titles[first...].allSatisfy { about.contains($0) || $0 == "marketplace" }, "\(titles)")
      }
    }

    /// The permissions stay the same, so who made the update is what changed.
    @Test func aChangedPublisherComesBeforeThePermissions() throws {
      let old = (manifest: SampleExtension.manifest(), source: SampleExtension.origin("a"))
      let offer = SampleExtension.offer(from: SampleExtension.origin("a", publisher: "Umbrella"), over: old)

      let sheet = Self.sheet(offer)

      #expect(sheet.sections.first?.map(\.text) == ["Acme", "Umbrella"])
      #expect(sheet.sections.dropFirst().first?.first?.section == "server")
    }

    /// Without an approved set no permission has a mark, so a count of the marked rows would hide the new server.
    @Test func anUpdateOfAnUnapprovedVersionCountsNoChanges() {
      let old = (manifest: SampleExtension.manifest(), source: Optional(SampleExtension.origin("a")))

      let sheet = Self.sheet(
        SampleExtension.offer(SampleExtension.moved(), from: SampleExtension.origin("b"), over: old, approved: false))

      #expect(Self.texts(sheet, .added) == [String(repeating: "b", count: 40)])
      #expect(sheet.changeText == nil)
      #expect(sheet.note != nil)
    }

    @Test func aNewExtensionSaysNothingAboutChanges() {
      #expect(Self.sheet(SampleExtension.offer()).changeText == nil)
    }

    /// The sheet draws a long text in parts, because SwiftUI would draw it as one layer of that height.
    @Test(
      arguments: [
        "one line", "", "\n", "a\n\nb\n", (0..<2500).map { "line \($0)" }.joined(separator: "\n"),
        String(repeating: "\n", count: 30_000), String(repeating: "word ", count: 12_000),
        "a\n" + String(repeating: "b", count: 4001) + "\nc",
      ])
    func aLongTextIsDrawnWholeInParts(_ text: String) {
      let parts = Change(section: "first message", text: text).parts

      #expect(parts.joined().filter { $0 != "\n" } == text.filter { $0 != "\n" })
      #expect(
        parts.allSatisfy {
          $0.count <= 2100 && $0.split(separator: "\n", omittingEmptySubsequences: false).count <= 100
        })
      if text.split(separator: "\n").allSatisfy({ $0.count <= 2000 }) { #expect(parts.joined(separator: "\n") == text) }
    }

    @Test(arguments: [("", true), (" \n\t ", true), (" a", false), ("none", false)])
    func aBlankTextSaysSo(_ text: String, _ isBlank: Bool) {
      #expect(Change(section: "name", text: text).isBlank == isBlank)
    }

    @Test func aMarkIsAWordAndASymbolAndNotOnlyAColor() throws {
      let added = try #require(ExtensionReview.label(of: .added))
      let removed = try #require(ExtensionReview.label(of: .removed))

      #expect([added.word, removed.word] == ["Added", "Removed"])
      #expect(added.symbol != removed.symbol)
      for symbol in [added.symbol, removed.symbol] {
        #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "\(symbol)")
      }
      #expect(ExtensionReview.label(of: .same) == nil)
    }

    // MARK: Where it comes from

    @Test func aNewExtensionShowsWhereItComesFrom() {
      let source = SampleExtension.origin("a")

      let shown = Self.texts(Self.sheet(SampleExtension.offer(from: source)))

      for text in [source.publisher, source.pin.repo, source.pin.path, source.pin.commit] {
        #expect(shown.contains(text), "\(text)")
      }
      #expect(!shown.contains("Local file"))
    }

    @Test func aLocalFileSaysSo() throws {
      #expect(Self.texts(Self.sheet(SampleExtension.offer(from: nil))).contains("Local file"))
      #expect(Self.texts(try Self.sheet(approving: SampleExtension.manifest())).contains("Local file"))
    }

    /// The permissions are the same, so only these rows say what the user gives up.
    @Test func aLocalFileOverAMarketplacesExtensionShowsTheOldPublisherAndRepository() {
      let old = (manifest: SampleExtension.manifest(), source: SampleExtension.origin("a"))
      let offer = SampleExtension.offer(from: nil, over: old)

      let sheet = Self.sheet(offer)

      #expect(Self.texts(sheet, .added).contains("Local file"))
      let removed = Self.texts(sheet, .removed)
      #expect(removed.contains(old.source.publisher) && removed.contains(old.source.pin.repo))
    }
  }
}

extension ExtensionRowTests {
  /// The user can approve only after the end of the list was in view.
  @Suite struct EndOfTheList {
    private static func end(_ steps: [(top: CGFloat, shown: CGFloat, height: CGFloat)]) -> ListEnd {
      steps.reduce(into: ListEnd()) { end, step in
        end.update(visible: CGRect(x: 0, y: step.top, width: 500, height: step.shown), height: step.height)
      }
    }

    @Test(
      arguments: [
        // A list that fits, that just fits, and that is longer by less than a screen can show.
        ([(0, 340, 100)], true), ([(0, 340, 340)], true), ([(0, 340, 341)], true),
        ([(0, 340, 341.5)], false), ([(0, 340, 2000)], false),
        // Scrolled near the end, to it, past it, and back up.
        ([(0, 340, 2000), (1650, 340, 2000)], false), ([(0, 340, 2000), (1659.5, 340, 2000)], true),
        ([(1700, 340, 2000)], true), ([(1660, 340, 2000), (0, 340, 2000)], true),
        // Before the first layout, there is no list or no room to show it.
        ([(0, 340, 0)], false), ([(0, 0, 0)], false), ([(0, 0, 100)], false), ([(100, 0, 100)], false),
        ([(0, .infinity, 100)], false), ([(0, .nan, 100)], false), ([(0, 340, .nan)], false),
        // The list grows after its end was in view, and then shows its new end. A shorter one keeps its answer.
        ([(0, 340, 100), (0, 340, 2000)], false), ([(1660, 340, 2000), (1660, 340, 2015)], false),
        ([(0, 340, 100), (0, 340, 2000), (1660, 340, 2000)], true), ([(1660, 340, 2000), (0, 340, 1900)], true),
        // A refusal takes room from the list, whose end was in view.
        ([(1660, 340, 2000), (1660, 270, 2000)], true),
        // It grows by a little each time.
        ([(0, 340, 340), (0, 340, 340.8), (0, 340, 341.6), (0, 340, 342.4)], false),
      ] as [([(CGFloat, CGFloat, CGFloat)], Bool)])
    func isSeenOnceItWasInView(_ steps: [(CGFloat, CGFloat, CGFloat)], _ isSeen: Bool) {
      #expect(Self.end(steps.map { (top: $0.0, shown: $0.1, height: $0.2) }).isSeen == isSeen)
    }
  }
}

/// The list of the approval sheet in a window that is never shown.
@MainActor
private final class HostedList {
  private(set) var end = ListEnd()
  private let host = NSHostingView(rootView: AnyView(EmptyView()))
  private let window: NSWindow

  init(rows: [String]) {
    _ = NSApplication.shared
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 520, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    show(rows)
  }

  func show(_ rows: [String]) {
    host.rootView = AnyView(
      ExtensionReviewList(
        sections: rows.map { [ExtensionPermissions.Change(section: "row", text: $0)] },
        end: Binding(get: { self.end }, set: { self.end = $0 })
      ).frame(height: 372))
    host.layoutSubtreeIfNeeded()
  }

  var scroll: NSScrollView? { host.firstDescendant(NSScrollView.self) }
  var height: CGFloat { scroll?.documentView?.frame.height ?? 0 }
  var bottom: CGFloat { scroll?.documentVisibleRect.maxY ?? 0 }

  /// The height of the part that shows.
  var room: CGFloat { scroll?.documentVisibleRect.height ?? 0 }

  /// Waits until SwiftUI has measured the list and until a wrong answer had time to arrive.
  func settled() async {
    for _ in 0..<5 {
      host.layoutSubtreeIfNeeded()
      try? await Task.sleep(for: .milliseconds(20))
    }
  }

  func pressPageDown() {
    let key = String(UnicodeScalar(NSPageDownFunctionKey)!)
    guard let event = NSEvent.key(.keyDown, key, code: 121, flags: .function, in: window) else { return }
    window.sendEvent(event)
  }
}

extension ExtensionRowTests {
  @MainActor
  @Suite struct EndOfTheDrawnList {
    /// From a list that fits to one that doesn't, row by row, so one of them ends the first screen between two rows.
    @Test func onlyAListThatFitsIsSeenAtOnce() async throws {
      var answers: Set<Bool> = []
      for count in 1...14 {
        let list = HostedList(rows: (0..<count).map { "row \($0)" })
        await list.settled()
        let fits = list.height <= list.room + 1
        #expect(list.height > 0)
        #expect(list.end.isSeen == fits, "\(count) rows, \(list.height) pt")
        answers.insert(fits)
      }
      #expect(answers == [true, false])
    }

    /// Many rows, a row that looks empty, one that is higher than the list, and a first message with as many lines as an
    /// author likes.
    nonisolated private static let longLists = [
      ["a"] + Array(repeating: "b", count: 30), [String(repeating: "\n", count: 60)],
      [" ", String(repeating: "word ", count: 2000), " "], [(0..<2500).map { "line \($0)" }.joined(separator: "\n")],
    ]

    @Test(arguments: longLists.indices)
    func pageDownReachesTheEnd(_ index: Int) async {
      let list = HostedList(rows: Self.longLists[index])
      await list.settled()
      #expect(!list.end.isSeen)

      let pages = Int(list.height / (list.room - 50)) + 2
      for page in 0..<pages where !list.end.isSeen {
        let before = list.bottom
        #expect(before < list.height - 1, "the end was in view on page \(page) and is not seen")
        list.pressPageDown()
        let moved = list.bottom - before
        #expect(moved > 0 && moved < list.room, "page \(page) moved the list by \(moved) pt")
        if list.bottom >= list.height - 1 { await settle { list.end.isSeen } }
      }

      #expect(list.end.isSeen)
      #expect(list.bottom >= list.height - 1)
    }

    /// AppKit moves the window up for a sheet that opens below the screen, but not for one that grows later, and its
    /// buttons could then be off the screen.
    @Test(arguments: ["sbd says no", String(repeating: "sbd says no ", count: 100)])
    func aRefusalDoesNotMakeTheSheetHigher(_ error: String) {
      let height = { (error: String?) -> CGFloat in
        var review = ExtensionReview(offer: SampleExtension.offer(), file: nil, surface: .popover)
        review.error = error
        let sheet = ExtensionApprovalSheet(review: review).environmentObject(offlineModel())
        return NSHostingView(rootView: sheet).fittingSize.height
      }

      #expect(height(nil) > 400)
      #expect(height(error) == height(nil))
    }

    /// The note of an update over a version that was never approved. The buttons have to stay in a window 560 pt high.
    @Test(arguments: [nil, "sbd says no"])
    func aNoteDoesNotMakeTheSheetHigher(_ error: String?) {
      let old = (manifest: SampleExtension.manifest(), source: Optional(SampleExtension.origin("a")))
      let height = { (isUpdate: Bool) -> CGFloat in
        let offer = SampleExtension.offer(
          SampleExtension.moved(), from: SampleExtension.origin("b"), over: isUpdate ? old : nil, approved: false)
        var review = ExtensionReview(offer: offer, file: nil, surface: .popover)
        review.error = error
        #expect((review.note != nil) == isUpdate)
        let sheet = ExtensionApprovalSheet(review: review).environmentObject(offlineModel())
        return NSHostingView(rootView: sheet).fittingSize.height
      }

      let without = height(false)

      #expect(without > 400)
      #expect(height(true) <= without)
    }

    @Test func theCountOfChangesDoesNotMakeTheSheetHigher() {
      let old = (manifest: SampleExtension.manifest(), source: Optional(SampleExtension.origin("a")))
      let height = { (offer: ExtensionOffer) -> CGFloat in
        let review = ExtensionReview(offer: offer, file: nil, surface: .popover)
        #expect((review.changeText != nil) == (offer.replaces != nil))
        let sheet = ExtensionApprovalSheet(review: review).environmentObject(offlineModel())
        return NSHostingView(rootView: sheet).fittingSize.height
      }

      let without = height(SampleExtension.offer())
      let update = SampleExtension.offer(SampleExtension.moved(), from: SampleExtension.origin("b"), over: old)

      #expect(without > 400)
      #expect(height(update) <= without)
    }

    @Test func aListThatGrowsHasANewEnd() async {
      let list = HostedList(rows: ["a"])
      await settle { list.end.isSeen }
      #expect(list.end.isSeen)

      list.show(Self.longLists[0])
      await settle { !list.end.isSeen }
      #expect(!list.end.isSeen)
    }
  }
}

extension ExtensionRowTests {
  /// The question about the hosts of a sign-in, as the tab and the pane draw it.
  @MainActor
  @Suite struct DrawnSignInQuestion {
    /// 200 characters, with another one at `index`.
    nonisolated static func longHost(changedAt index: Int? = nil) -> String {
      var host = Array(String(repeating: "made-up-x.", count: 20))
      host[199] = "t"
      if let index { host[index] = "w" }
      return String(host)
    }

    /// Four long hosts. The host of the role at place `role` differs at `index`.
    static func longHosts(changing role: Int? = nil, at index: Int? = nil) -> SignInHosts {
      let hosts = (0..<4).map { longHost(changedAt: $0 == role ? index : nil) }
      return SignInHosts(issuer: hosts[0], page: hosts[1], token: hosts[2], registration: hosts[3])
    }

    private static func question(_ hosts: SignInHosts = .sample) -> SignInQuestion {
      SignInQuestion(id: UUID(), hosts: hosts)
    }

    @Test func eachHostIsShownWithItsPurpose() throws {
      let view = try HostedQuestion(Self.question())

      #expect(view.elements.missingParts(of: .sample, name: "Tickets") == [])
    }

    /// A character that the view cuts off changes no picture of it.
    @Test(arguments: [300, 1600] as [CGFloat]) func aLongHostIsDrawnWhole(_ height: CGFloat) async throws {
      let id = UUID()
      let view = try HostedQuestion(
        SignInQuestion(id: id, hosts: Self.longHosts()), size: CGSize(width: 400, height: height))
      try await view.waitUntilItCanContinue()
      func screens(_ hosts: SignInHosts) async throws -> [Data] {
        try view.show(SignInQuestion(id: id, hosts: hosts))
        return try await view.screens()
      }

      var drawn: Set<[Data]> = [try await screens(Self.longHosts())]
      for index in [1, 100, 198] {
        for role in 0..<4 {
          let changed = try await screens(Self.longHosts(changing: role, at: index))
          #expect(drawn.insert(changed).inserted, "role \(role) at \(index)")
        }
      }
      // The same text gives the same pictures, so each difference above comes from its host.
      let again = try await screens(Self.longHosts())
      #expect(!drawn.insert(again).inserted)
    }

    @Test func theButtonsStayInViewWhileLongHostsScroll() throws {
      let view = try HostedQuestion(Self.question(Self.longHosts()))
      let room = view.window.contentRect(forFrameRect: view.window.frame).insetBy(dx: -1, dy: -1)

      for title in ["Continue", "Cancel"] {
        let button = try #require(view.elements.button(title), "\(title)")
        let frame = try #require(button.frame)
        #expect(!frame.isEmpty)
        #expect(room.contains(frame), "\(title): \(frame) in \(room)")
      }
      let scroll = try #require(view.scroll)
      let text = try #require(scroll.documentView).frame.height
      #expect(text > scroll.documentVisibleRect.height)
    }

    @Test func shortTextLeavesNoGapAboveTheButtonsInATallTab() throws {
      let view = try HostedQuestion(Self.question(), size: CGSize(width: 900, height: 600))

      let button = try #require(view.elements.button("Continue"))
      let top = try #require(button.frame).maxY
      let texts = view.elements.filter { $0.role == "AXStaticText" }.compactMap(\.frame)
      let lowest = try #require(texts.map(\.minY).min())
      #expect((0..<30).contains(lowest - top), "\(lowest - top) pt")
    }

    /// A second click on Sign In can land on Continue.
    @Test func continueWaitsAndThenAnswersTheShownHosts() async throws {
      let start = ContinuousClock.now
      let view = try HostedQuestion(Self.question())

      #expect(!view.canContinue)
      view.press("Continue")
      #expect(view.answers == [])

      try await view.waitUntilItCanContinue()
      #expect(ContinuousClock.now - start >= .seconds(1))
      view.press("Continue")
      #expect(view.answers == [.sample])
      #expect(view.cancels == 0)
    }

    @Test func cancelWorksAtOnce() throws {
      let view = try HostedQuestion(Self.question())

      view.press("Cancel")

      #expect(view.cancels == 1)
      #expect(view.answers == [])
    }

    @Test(arguments: [SignInHosts.sample, .changed])
    func aNewQuestionMakesContinueWaitAgain(_ hosts: SignInHosts) async throws {
      let view = try HostedQuestion(Self.question())
      try await view.waitUntilItCanContinue()

      let start = ContinuousClock.now
      try view.show(Self.question(hosts))
      #expect(!view.canContinue)
      view.press("Continue")
      #expect(view.answers == [])

      try await view.waitUntilItCanContinue()
      #expect(ContinuousClock.now - start >= .seconds(1))
      view.press("Continue")
      #expect(view.answers.map(\.hosts) == [hosts])
    }

    /// Each poll can draw the view again.
    @Test func theSameQuestionDrawnAgainKeepsContinue() async throws {
      let question = Self.question()
      let view = try HostedQuestion(question)
      try await view.waitUntilItCanContinue()

      try view.show(question)

      #expect(view.canContinue)
    }

    @Test func returnDoesNotPressContinue() async throws {
      let pressed = Counter()
      let control = HostedView(Button("Go") { pressed.increment() }.keyboardShortcut(.defaultAction))
      try pressReturn(in: control.window)
      try #require(pressed.value == 1, "Return reaches no default button in a window that is never shown")
      let view = try HostedQuestion(Self.question())
      try await view.waitUntilItCanContinue()

      try pressReturn(in: view.window)
      await pause()

      #expect(view.answers == [])
    }
  }
}
