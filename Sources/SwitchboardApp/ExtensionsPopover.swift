import SwiftUI
import SwitchboardCore

/// How the app lists one installed extension.
struct ExtensionRow {
  enum Button: Equatable {
    case review, update

    var title: String {
      switch self {
      case .review: "Review…"
      case .update: "Update"
      }
    }
  }

  let info: ExtensionInfo

  init(_ info: ExtensionInfo) { self.info = info }

  var stateText: String {
    guard info.enabled else { return "Off" }
    switch info.state {
    case .needsApproval: return "Needs approval"
    case .needsSettings: return "Needs settings"
    case .needsSignIn: return "Needs sign-in"
    case .failed(let why): return "Failed: \(why)"
    case .ready: return info.updateAvailable == true ? "Update available" : "Ready"
    }
  }

  var buttons: [Button] {
    (info.state == .needsApproval ? [.review] : []) + (info.updateAvailable == true ? [.update] : [])
  }

  /// Whether sbd begins a sign-in in the browser for the extension now.
  var canSignIn: Bool { info.signIn != nil && info.enabled && info.approved && info.state != .needsApproval }

  /// What the user can do about the sign-in in the browser. sbd begins none for an extension that is off or not
  /// approved, and it cancels and signs out in every state.
  var signInButtons: [WorkItemsNotice.Action] {
    guard let signIn = info.signIn else { return [] }
    if signIn.waiting { return canSignIn ? [.openAgain, .cancel] : [.cancel] }
    if signIn.signedIn { return [.signOut] }
    return canSignIn ? [.signIn] : []
  }

  /// Why the extension gets no updates now, or nil. `listings` is what sbd last read of the marketplaces. It is empty
  /// before the first read, because sbd always lists the built-in marketplace.
  func updateProblem(in listings: [MarketplaceListing]) -> String? {
    guard let source = info.source else { return "It gets no updates, because it comes from a local file." }
    guard !listings.isEmpty else { return nil }
    guard let listing = listings.first(where: { $0.marketplace == source.marketplace }) else {
      return "It gets no updates, because config.json no longer names its marketplace."
    }
    return listing.problem(of: info.id).map { "Switchboard can't look for an update: \($0)" }
  }
}

extension BoardModel {
  func press(_ button: ExtensionRow.Button, of info: ExtensionInfo, in surface: ExtensionSurface) {
    switch button {
    case .review: reviewExtension(info.id, in: surface)
    case .update: if let source = info.source { getExtension(info.id, from: source.marketplace, in: surface) }
    }
  }

  func canMoveExtension(_ id: String, by offset: Int) -> Bool {
    let ids = extensions.installed.map(\.id)
    return ids.firstIndex(of: id).map { ids.indices.contains($0 + offset) } ?? false
  }
}

/// The extension's symbol, its name, and its state.
struct ExtensionLabel: View {
  @EnvironmentObject var model: BoardModel
  let row: ExtensionRow

  var body: some View {
    let info = row.info
    HStack(spacing: Spacing.small) {
      // sbd lists the symbol only with the source of an extension that is on.
      Image(systemName: model.itemSource(info.id)?.symbol ?? MainView.source(info.id).symbol)
        .frame(width: 18).foregroundStyle(info.enabled ? Ink.primary : Ink.secondary).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        Text(verbatim: info.name).lineLimit(1)
        Text(verbatim: row.stateText).secondaryCaption().lineLimit(1).help(Text(verbatim: row.stateText))
      }
    }
    .help(Text(verbatim: "\(info.name) (\(info.id))"))
  }
}

struct ExtensionSwitch: View {
  @EnvironmentObject var model: BoardModel
  let info: ExtensionInfo
  let surface: ExtensionSurface

  var body: some View {
    Toggle(isOn: Binding(get: { info.enabled }, set: { model.enableExtension(info.id, $0, in: surface) })) {
      Text(verbatim: info.name)
    }
    .toggleStyle(.switch).labelsHidden()
  }
}

/// How the app lists one entry of a marketplace.
struct MarketplaceEntryRow {
  enum Button: Equatable {
    case install, update

    var title: String {
      switch self {
      case .install: "Install"
      case .update: "Update"
      }
    }
  }

  let entry: MarketplaceEntry
  /// nil when there is nothing to install.
  let button: Button?
  /// Why there is no button.
  let reason: String?

  /// sbd refuses an install over a local file and over another marketplace's extension, so the entry offers none.
  init(_ entry: MarketplaceEntry, from marketplace: MarketplaceRef, installed: ExtensionInfo?) {
    self.entry = entry
    guard let installed else {
      (button, reason) = (.install, nil)
      return
    }
    guard let source = installed.source else {
      (button, reason) = (nil, "Installed from a local file")
      return
    }
    guard source.marketplace == marketplace else {
      (button, reason) = (nil, "Installed from \(source.marketplace.text)")
      return
    }
    // An install reads the marketplace again, so sbd can know a newer entry than this one.
    let hasUpdate = installed.updateAvailable ?? (source.pin != entry.source)
    (button, reason) = hasUpdate ? (.update, nil) : (nil, "Installed")
  }
}

/// The + after the rail's tabs. An orange dot says that a request failed while the popover was closed.
struct AddExtensionButton: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    let hasProblem = model.extensions.hasUnseenProblem
    Button {
      model.showingExtensions.toggle()
    } label: {
      RailLabel(title: "Add", symbol: "plus")
        .overlay(alignment: .topTrailing) {
          if hasProblem { RailWarningDot().padding(.trailing, 10) }
        }
    }
    .accessibilityLabel("Add Extension")
    .help(hasProblem ? "Extensions: something went wrong. Click to see it" : "Add, order, and update extensions")
    .accessibilityValue(hasProblem ? "Something went wrong" : "")
    .actionAnchor(.addExtension)
    .popover(isPresented: $model.showingExtensions, arrowEdge: .trailing) { ExtensionsPopover().popoverSurface() }
  }
}

private struct ExtensionsPopover: View {
  @EnvironmentObject var model: BoardModel
  @State private var isBrowsing = false

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.small) {
      if isBrowsing { MarketplacePage { isBrowsing = false } } else { installedPage }
    }
    .padding(Spacing.medium)
    .frame(width: 360)
    .clickAnchor("ext-popover")
    .task { await model.followExtensions(in: .popover) }
  }

  @ViewBuilder private var installedPage: some View {
    let installed = model.extensions.installed
    Text("Extensions").font(TypeScale.heading.font)
    ExtensionProblems(surface: .popover)
    if installed.isEmpty {
      Text("No extensions are installed. Each one adds a tab with the items of a tracker.")
        .secondaryText().fixedSize(horizontal: false, vertical: true)
    } else {
      List {
        ForEach(installed, id: \.id) { info in
          InstalledExtensionView(row: ExtensionRow(info))
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        }
        .onMove { model.moveExtensions(from: $0, to: $1, in: .popover) }
      }
      .listStyle(.plain)
      .scrollContentBackground(.hidden)
      .frame(height: min(CGFloat(installed.count) * 45, 315))
    }
    Divider().surfaceLine()
    HStack {
      Button("Browse Extensions…") { isBrowsing = true }.clickAnchor("ext-browse")
      Spacer()
      Button("Add from File…") { model.addExtensionFromFile() }.clickAnchor("ext-file")
    }
  }
}

/// What went wrong with the requests of `surface`, and with the last read of the installed extensions.
struct ExtensionProblems: View {
  @EnvironmentObject var model: BoardModel
  let surface: ExtensionSurface

  var body: some View {
    Group {
      if let error = model.extensions.errors[surface] {
        HStack(alignment: .top) {
          warning(error)
          Spacer(minLength: 0)
          CardIconButton(systemImage: "xmark", label: "Dismiss", help: "Dismiss") {
            model.extensions.problems.removeAll { $0.surface == surface }
          }
        }
        .clickAnchor("ext-problem-\(surface)")
        // The error can be older than this view.
        .onChange(of: error, initial: true) { AccessibilityNotification.Announcement(error).post() }
      }
      if let error = model.extensions.readError { warning(error) }
    }
  }

  private func warning(_ text: String) -> some View {
    Label {
      Text(verbatim: text).lineLimit(8).textSelection(.enabled).help(Text(verbatim: text))
        .fixedSize(horizontal: false, vertical: true)
    } icon: {
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ProblemTone.warning.text)
    }
    .captionFont()
  }
}

private struct InstalledExtensionView: View {
  @EnvironmentObject var model: BoardModel
  let row: ExtensionRow

  private var info: ExtensionInfo { row.info }

  var body: some View {
    HStack(spacing: Spacing.small) {
      ExtensionLabel(row: row)
      Spacer(minLength: 0)
      if model.extensions.working.contains(info.id) {
        ProgressView().controlSize(.small)
      } else {
        ForEach(row.buttons, id: \.self) { button in
          Button(button.title) { model.press(button, of: info, in: .popover) }
            .controlSize(.small)
            .accessibilityLabel(Text(verbatim: "\(button.title) \(info.name)"))
            .clickAnchor("ext-\(button)-\(info.id)")
        }
      }
      CardIconButton(systemImage: "gearshape", label: "Settings of \(info.name)", help: "Sign-in, settings, and Remove")
      {
        model.openExtensionSettings(info.id)
      }
      .clickAnchor("ext-gear-\(info.id)")
      ExtensionSwitch(info: info, surface: .popover).controlSize(.mini).clickAnchor("ext-switch-\(info.id)")
    }
    .frame(height: 36)
    .contentShape(Rectangle())
    .clickAnchor("ext-row-\(info.id)")
    .contextMenu {
      Button("Move Up") { move(-1) }.disabled(!model.canMoveExtension(info.id, by: -1))
      Button("Move Down") { move(1) }.disabled(!model.canMoveExtension(info.id, by: 1))
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(Text(verbatim: info.name))
    .accessibilityAction(named: "Move Up") { move(-1) }
    .accessibilityAction(named: "Move Down") { move(1) }
  }

  private func move(_ offset: Int) { model.moveExtension(info.id, by: offset, in: .popover) }
}

/// What the marketplaces offer.
private struct MarketplacePage: View {
  @EnvironmentObject var model: BoardModel
  let back: () -> Void

  var body: some View {
    let state = model.extensions
    let installed = state.installed
    HStack {
      CardIconButton(systemImage: "chevron.left", label: "Back", help: "Installed extensions", action: back)
        .clickAnchor("ext-back")
      Text("Browse Extensions").font(TypeScale.heading.font)
      Spacer()
      if state.isBrowsing { ProgressView().controlSize(.small) }
    }
    ExtensionProblems(surface: .popover)
    ScrollView {
      VStack(alignment: .leading, spacing: Spacing.medium) {
        ForEach(state.listings, id: \.marketplace) { listing in
          VStack(alignment: .leading, spacing: Spacing.small) {
            // The marketplace gives itself its name, so its place on GitHub comes first.
            Text(verbatim: listing.marketplace.text).captionFont(.bold).lineLimit(2)
              .help(Text(verbatim: listing.name ?? listing.marketplace.text))
            if let error = listing.error { note(error) }
            ForEach(listing.entries, id: \.id) { entry in
              MarketplaceEntryView(
                row: MarketplaceEntryRow(
                  entry, from: listing.marketplace, installed: installed.first { $0.id == entry.id }),
                marketplace: listing.marketplace)
            }
            ForEach(Array(listing.problems.enumerated()), id: \.offset) { note("Skipped \($0.element.text)") }
            if listing.error == nil, listing.entries.isEmpty, listing.problems.isEmpty { note("No extensions") }
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(height: 320)
  }

  private func note(_ text: String) -> some View {
    Text(verbatim: text).secondaryCaption().textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
  }
}

private struct MarketplaceEntryView: View {
  @EnvironmentObject var model: BoardModel
  let row: MarketplaceEntryRow
  let marketplace: MarketplaceRef

  var body: some View {
    let entry = row.entry
    HStack(alignment: .top, spacing: Spacing.small) {
      VStack(alignment: .leading, spacing: 1) {
        Text(verbatim: entry.name).lineLimit(1).help(Text(verbatim: entry.name))
        Text(verbatim: "\(entry.id), by \(entry.publisher)").secondaryCaption().lineLimit(2)
        Text(verbatim: entry.description).captionFont().lineLimit(3).help(Text(verbatim: entry.description))
      }
      Spacer(minLength: 0)
      if model.extensions.working.contains(entry.id) {
        ProgressView().controlSize(.small)
      } else if let button = row.button {
        Button(button.title) { model.getExtension(entry.id, from: marketplace, in: .popover) }
          .controlSize(.small)
          .accessibilityLabel(Text(verbatim: "\(button.title) \(entry.name)"))
          .clickAnchor("ext-get-\(entry.id)@\(marketplace.text)")
      } else if let reason = row.reason {
        Text(verbatim: reason).secondaryCaption().multilineTextAlignment(.trailing).frame(maxWidth: 120)
      }
    }
    .clickAnchor("ext-entry-\(entry.id)@\(marketplace.text)")
  }
}
