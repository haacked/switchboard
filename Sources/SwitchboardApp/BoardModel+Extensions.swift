import AppKit
import SwiftUI
import SwitchboardCore
import UniformTypeIdentifiers

/// The two places where the user installs and changes extensions. Each shows the errors of its own requests, and its
/// window shows its approval sheets.
enum ExtensionSurface {
  /// The + button's popover, on the main window.
  case popover
  case settings
}

/// The question that comes before a removal, as the extension was when the user asked.
struct ExtensionRemoval: Equatable {
  let id: String
  let title: String
  let message: String

  /// `source` is nil while sbd lists no source for the extension, such as when it is off. The count of its waiting items
  /// isn't known then.
  init(_ info: ExtensionInfo, source: SourceDescriptor?) {
    id = info.id
    let waiting = source == nil ? "Some items may still wait to be updated" : source?.links?.waitingText
    title = "Remove \u{201C}\(info.name)\u{201D}?"
    message = [
      "This removes \(info.id) from this Mac with its tab, its settings, its API key or sign-in, and its saved items.",
      // sbd can get or lose a link while the question is open, and a stored link can be of another kind than the
      // manifest makes now. Each sentence therefore holds for any links.
      "Sessions that work on its items stay. If sbd holds guarded claims on its items, it first releases them, and it removes nothing while it can't release one. The other items stay as they are in the tracker, also the ones that a session took.",
      waiting.map { "\($0) in the tracker. The removal drops these updates, except the ones of guarded claims." },
    ].compactMap { $0 }.joined(separator: "\n\n")
  }
}

struct ExtensionsState {
  /// What a problem is about. A new request about the same thing removes the old problem, and the others stay.
  enum Subject: Equatable {
    case browse, file, order
    case ext(String)
  }

  struct Problem {
    var surface: ExtensionSurface
    var subject: Subject
    var text: String
    /// Whether it came while the + popover was closed, and the user hasn't opened the popover since.
    var isUnseen = false
  }

  /// A change that sbd hasn't answered yet. `request` tells it from a newer one.
  struct Pending<Value> {
    var request: Int
    var value: Value
  }

  /// The installed extensions as sbd last listed them.
  var listed: [ExtensionInfo] = []
  /// Why the last read of the installed extensions failed.
  var readError: String?
  /// The order after the user's last move.
  var order: Pending<[String]>?
  /// The user's last switch of each extension, by id.
  var switches: [String: Pending<Bool>] = [:]
  var listings: [MarketplaceListing] = []
  var isBrowsing = false
  /// The ids of the extensions with a preview or a change on its way, such as an install, an approval, a save of the
  /// settings, a sign-out, or a removal. A switch and a move have their own state.
  var working: Set<String> = []
  /// What the approval sheet shows.
  var review: ExtensionReview?
  /// The reviews whose sheets open after this one closes, the oldest first.
  var waitingReviews: [ExtensionReview] = []
  var problems: [Problem] = []
  /// The removal that Settings asks about.
  var removal: ExtensionRemoval?

  /// The installed extensions in the order of their tabs, with the user's changes that sbd hasn't answered yet.
  var installed: [ExtensionInfo] {
    let infos = listed.map { info in
      var info = info
      if let isOn = switches[info.id] { info.enabled = isOn.value }
      return info
    }
    return order.map { Self.sorted(infos, by: $0.value) } ?? infos
  }

  /// The extensions that `order` doesn't name come last and keep their order.
  static func sorted(_ infos: [ExtensionInfo], by order: [String]) -> [ExtensionInfo] {
    infos.enumerated()
      .map { (place: order.firstIndex(of: $0.element.id) ?? .max, offset: $0.offset, info: $0.element) }
      .sorted { ($0.place, $0.offset) < ($1.place, $1.offset) }
      .map(\.info)
  }

  /// What each surface says went wrong, one problem per line.
  var errors: [ExtensionSurface: String] {
    Dictionary(problems.map { ($0.surface, $0.text) }, uniquingKeysWith: { "\($0)\n\($1)" })
  }

  var hasUnseenProblem: Bool { problems.contains(where: \.isUnseen) }

  mutating func markProblemsSeen() {
    for i in problems.indices where problems[i].isUnseen { problems[i].isUnseen = false }
  }

  mutating func removeProblem(_ subject: Subject, in surface: ExtensionSurface) {
    problems.removeAll { $0.surface == surface && $0.subject == subject }
  }
}

struct ExtensionRequests {
  var reads = 0
  /// The newest read whose answer the app took, or the last one that began before a change. The app drops the answers
  /// to it and to older ones.
  var lastRead = 0
  var browses = 0
  var lastBrowse = 0
  var changes = 0
  /// How often the Settings window closed.
  var settingsCloses = 0
}

extension BoardModel {
  // MARK: Reading

  /// Reads the installed extensions. `then` runs once the app has taken an answer to this read. When the app has to drop
  /// the answer, it reads again, because its list can be older than this call.
  func loadExtensions(then: (() -> Void)? = nil, failed: ((Error) -> Void)? = nil) {
    extensionRequests.reads += 1
    let read = extensionRequests.reads
    let again = { if let then { self.loadExtensions(then: then, failed: failed) } }
    let askedAt = nowMs()
    request(
      "extensions", [:], as: [ExtensionInfo].self,
      then: { infos in
        guard read > self.extensionRequests.lastRead else { return again() }
        self.extensionRequests.lastRead = read
        let infos = infos.map { info in
          var info = info
          info.signIn = self.signIn(info.signIn, of: info.id, readAt: askedAt)
          return info
        }
        if self.extensions.listed != infos { self.extensions.listed = infos }
        if self.extensions.readError != nil { self.extensions.readError = nil }
        then?()
      },
      failed: { error in
        guard read > self.extensionRequests.lastRead else { return again() }
        self.extensionRequests.lastRead = read
        if self.extensions.readError != "\(error)" { self.extensions.readError = "\(error)" }
        failed?(error)
      })
  }

  /// Reads the marketplaces unless sbd read them in the last 10 minutes, and then the installed extensions, because
  /// sbd knows only then which ones have an update.
  func browseExtensions(in surface: ExtensionSurface) {
    extensions.removeProblem(.browse, in: surface)
    extensions.isBrowsing = true
    extensionRequests.browses += 1
    let browse = extensionRequests.browses
    let isDone = { if browse == self.extensionRequests.browses { self.extensions.isBrowsing = false } }
    request(
      "extension-browse", ["olderThan": 600_000], as: [MarketplaceListing].self,
      then: { listings in
        isDone()
        guard browse > self.extensionRequests.lastBrowse else { return }
        self.extensionRequests.lastBrowse = browse
        self.extensions.listings = listings
        self.loadExtensions()
      },
      failed: { error in
        isDone()
        self.fail(.browse, error, in: surface)
      })
  }

  /// What a window with the extensions does while it shows: it reads the marketplaces once and the installed extensions
  /// every 2 seconds.
  func followExtensions(in surface: ExtensionSurface) async {
    browseExtensions(in: surface)
    while !Task.isCancelled {
      loadExtensions()
      try? await Task.sleep(for: .seconds(2))
    }
  }

  // MARK: Install and update

  /// Asks sbd for the marketplace's version. It installs an update that needs no review, and opens the approval sheet
  /// for anything else.
  func getExtension(_ id: String, from marketplace: MarketplaceRef, in surface: ExtensionSurface) {
    guard extensions.working.insert(id).inserted else { return }
    extensions.removeProblem(.ext(id), in: surface)
    preview(["id": .string(id), "marketplace": .string(marketplace.text)], file: nil, about: .ext(id), in: surface)
  }

  /// Opens the approval sheet for a manifest file that the user picks. The app sends the bytes that it read here to the
  /// preview and to the install, and never the path. `chooseFile` returns nil when the user cancels.
  func addExtensionFromFile(chooseFile: @MainActor () -> String? = chooseManifest) {
    showingExtensions = false
    guard let path = chooseFile() else { return }
    extensions.removeProblem(.file, in: .popover)
    extensionWork.async {
      let file = Result {
        try BoundedFile.contents(of: path, maxBytes: ExtensionManifest.maxBytes) { APIError("the path \(path) \($0)") }
      }
      Task { @MainActor in
        switch file {
        case .success(let data):
          self.preview(["file": .string(data.base64EncodedString())], file: data, about: .file, in: .popover)
        case .failure(let error): self.fail(.file, error, in: .popover)
        }
      }
    }
  }

  private func preview(
    _ args: [String: JSON], file: Data?, about subject: ExtensionsState.Subject, in surface: ExtensionSurface
  ) {
    let closes = extensionRequests.settingsCloses
    let isDone = { if case .ext(let id) = subject { self.extensions.working.remove(id) } }
    request(
      "extension-preview", args, as: ExtensionOffer.self,
      then: { offer in
        isDone()
        guard offer.needsReview else { return self.install(offer, file: file, in: surface, review: nil) }
        // The user closed the window that asked. It can be open again.
        guard surface == .popover || closes == self.extensionRequests.settingsCloses else { return }
        self.present(ExtensionReview(offer: offer, file: file, surface: surface))
      },
      failed: { error in
        isDone()
        self.fail(subject, error, in: surface)
      })
  }

  /// `review` is the sheet whose Approve asked for this, or nil for an update that needs no review.
  private func install(
    _ offer: ExtensionOffer, file: Data?, in surface: ExtensionSurface, review: ExtensionReview.ID?
  ) {
    var args: [String: JSON] = [
      "sha256": .string(offer.sha256),
      // The hash of what the app decoded. When a newer sbd's set has a part that this app can't show, sbd refuses.
      "permissions": .string(offer.permissions.hash),
    ]
    if let file {
      args["file"] = .string(file.base64EncodedString())
    } else {
      args["id"] = .string(offer.id)
      args["source"] = try? JSON(encoding: offer.source)
    }
    change("extension-install", args, of: offer.id, on: extensionWork, in: surface, review: review)
  }

  // MARK: The approval sheet

  private static let noPermissions = "sbd lists no permissions for it"

  /// Opens the approval sheet for an installed extension that needs an approval.
  func reviewExtension(_ id: String, in surface: ExtensionSurface) {
    extensions.removeProblem(.ext(id), in: surface)
    guard let info = extensions.installed.first(where: { $0.id == id }),
      let review = ExtensionReview(approving: info, surface: surface)
    else { return fail(.ext(id), APIError(Self.noPermissions), in: surface) }
    present(review)
  }

  /// Opens the approval sheet of an extension from its tab. The app reads the installed extensions first, because its
  /// list is empty or old while neither the popover nor Settings shows it. Without a sheet to open, the main window
  /// says why, because the user clicked there.
  func reviewExtensionOfTab(_ id: String) {
    let action = UserAction("review-extension", ["id": .string(id)])
    loadExtensions(
      then: {
        guard self.extensions.installed.contains(where: { $0.id == id && $0.permissions != nil }) else {
          self.showError("\(id): \(Self.noPermissions)", from: action)
          return
        }
        self.clearError(from: action)
        self.reviewExtension(id, in: .popover)
      },
      failed: { self.showError("\(id): \($0)", from: action) })
  }

  /// Drops the reviews that Settings asked for, because no window can show their sheets now.
  func closeSettingsReviews() {
    extensionRequests.settingsCloses += 1
    extensions.removal = nil
    for review in extensions.waitingReviews where review.surface == .settings {
      extensions.removeProblem(.ext(review.extensionID), in: .settings)
    }
    extensions.waitingReviews.removeAll { $0.surface == .settings }
    if let review = extensions.review, review.surface == .settings { close(review.id) }
  }

  /// Opens the sheet, or keeps the review until the sheet that shows now is closed. An open sheet never changes what it
  /// shows, because the user can be about to click Approve.
  private func present(_ review: ExtensionReview) {
    let open = [extensions.review].compactMap { $0 } + extensions.waitingReviews
    guard let first = open.first else { return show(review) }
    if let other = open.first(where: { $0.extensionID == review.extensionID }) {
      guard other.surface == review.surface, other.content == review.content else {
        return fail(
          .ext(review.extensionID), APIError("another version of it already waits for your answer. Answer that first"),
          in: review.surface)
      }
    } else {
      extensions.waitingReviews.append(review)
    }
    if first.surface != review.surface {
      fail(
        .ext(review.extensionID),
        APIError("its approval opens once you have answered the one for \(first.extensionID) in the other window"),
        in: review.surface)
    }
  }

  private func show(_ review: ExtensionReview) {
    extensions.removeProblem(.ext(review.extensionID), in: review.surface)
    if review.surface == .popover { showingExtensions = false }
    extensions.review = review
  }

  /// Approves exactly what `review` holds, which is what the sheet drew. It does nothing for a sheet that is closing,
  /// so a second click can't approve the next one.
  func approveExtension(_ review: ExtensionReview) {
    guard extensions.review?.id == review.id, extensions.review?.isSending == false else { return }
    extensions.review?.isSending = true
    extensions.review?.error = nil
    if let offer = review.offer {
      install(offer, file: review.file, in: review.surface, review: review.id)
    } else {
      change(
        "extension-approve", ["id": .string(review.extensionID), "permissions": .string(review.permissions.hash)],
        of: review.extensionID, on: extensionChanges, in: review.surface, review: review.id)
    }
  }

  /// Closes the sheet. An install that is on its way goes on, and a refusal then shows in the sheet's surface.
  func cancelExtensionReview(_ review: ExtensionReview) { close(review.id) }

  private func close(_ review: ExtensionReview.ID?) {
    guard let review, extensions.review?.id == review else { return }
    extensions.review = nil
    guard !extensions.waitingReviews.isEmpty else { return }
    Task { @MainActor in
      // The next sheet opens once this one is off the screen.
      try? await Task.sleep(for: .milliseconds(500))
      guard self.extensions.review == nil, !self.extensions.waitingReviews.isEmpty else { return }
      self.show(self.extensions.waitingReviews.removeFirst())
    }
  }

  // MARK: The installed extensions

  func enableExtension(_ id: String, _ enabled: Bool, in surface: ExtensionSurface) {
    change(
      \.switches[id], to: enabled, "extension-enable", ["id": .string(id), "enabled": .bool(enabled)], about: .ext(id),
      in: surface
    ) {
      if let i = $0.firstIndex(where: { $0.id == id }) { $0[i].enabled = enabled }
    }
  }

  /// Moves the extension's tab `offset` places to the right, or to the left for a negative one.
  func moveExtension(_ id: String, by offset: Int, in surface: ExtensionSurface) {
    guard let from = extensions.installed.firstIndex(where: { $0.id == id }) else { return }
    let place = from + offset
    guard extensions.installed.indices.contains(place) else { return }
    // `moveExtensions` counts the places before the row leaves its own.
    moveExtensions(from: [from], to: offset > 0 ? place + 1 : place, in: surface)
  }

  /// Moves the rows as a drag in a list does.
  func moveExtensions(from offsets: IndexSet, to offset: Int, in surface: ExtensionSurface) {
    let old = extensions.installed.map(\.id)
    var ids = old
    ids.move(fromOffsets: offsets, toOffset: offset)
    guard ids != old else { return }
    let order = ids
    change(
      \.order, to: order, "extension-order", ["order": .array(order.map(JSON.string))], about: .order, in: surface
    ) {
      $0 = ExtensionsState.sorted($0, by: order)
    }
  }

  func askToRemoveExtension(_ id: String) {
    guard let info = extensions.installed.first(where: { $0.id == id }) else { return }
    extensions.removal = ExtensionRemoval(info, source: itemSource(id))
  }

  func removeExtension(_ removal: ExtensionRemoval) {
    extensions.removal = nil
    change("extension-rm", ["id": .string(removal.id)], of: removal.id, on: extensionChanges, in: .settings)
  }

  /// Signs the extension out. No poll says that a source needs a sign-in while it needs an approval or a setting, so
  /// sbd's yes forgets the items here. It also drops the error of the app's last sign-in request, because the next
  /// poll lists the source as the app already shows it, which ends no error.
  func signOutExtension(_ id: String) {
    change("extension-signout", ["id": .string(id)], of: id, on: extensionChanges, in: .settings) {
      self.work.signedOutAt[id] = nowMs()
      self.work.signIns[id]?.problem = nil
      self.forgetItems(of: id)
    }
  }

  /// Saves the settings that `values` names. A null clears one. Only the request holds the values, and a refusal shows
  /// without the secret ones.
  func saveExtensionSettings(_ id: String, _ values: [String: JSON]) {
    guard !values.isEmpty else { return }
    let plain = Set(
      extensions.listed.first { $0.id == id }?.settings.filter { !$0.secret }.map(\.key) ?? [])
    change(
      "extension-settings", ["id": .string(id), "values": .object(values)], of: id, on: extensionChanges, in: .settings,
      hiding: values.filter { !plain.contains($0.key) }.compactMap(\.value.string))
  }

  /// The error without the secrets. sbd takes no key under 8 characters, so a shorter text isn't one, and without it
  /// the error could lose parts of its own words.
  private static func hiding(_ secrets: [String], in error: Error) -> Error {
    let secrets = secrets.filter { $0.utf8.count >= 8 }
    guard !secrets.isEmpty else { return error }
    return APIError(secrets.reduce("\(error)") { $0.replacingOccurrences(of: $1, with: "[your key]") })
  }

  // MARK: Requests

  /// Changes one extension. A refusal shows in the sheet `review` while it is open, and otherwise in the surface,
  /// without the texts of `secrets`. `done` runs after sbd's yes.
  private func change(
    _ op: String, _ args: [String: JSON], of id: String, on queue: DispatchQueue, in surface: ExtensionSurface,
    review: ExtensionReview.ID? = nil, hiding secrets: [String] = [], then done: (() -> Void)? = nil
  ) {
    if review == nil { extensions.removeProblem(.ext(id), in: surface) }
    extensions.working.insert(id)
    perform(
      op, args, on: queue,
      then: { _ in
        self.close(review)
        done?()
      },
      failed: { error in
        let error = Self.hiding(secrets, in: error)
        if let review, self.extensions.review?.id == review {
          self.extensions.review?.isSending = false
          self.extensions.review?.error = "\(error)"
        } else {
          self.fail(.ext(id), error, in: surface)
        }
      },
      finally: {
        self.extensions.working.remove(id)
        self.readAfterChange()
      })
  }

  /// Shows `value` at `place` until sbd answers, or until a newer change of the same place. `apply` makes the change in
  /// the list that sbd last sent.
  private func change<Value>(
    _ place: WritableKeyPath<ExtensionsState, ExtensionsState.Pending<Value>?>, to value: Value, _ op: String,
    _ args: [String: JSON], about subject: ExtensionsState.Subject, in surface: ExtensionSurface,
    apply: @escaping (inout [ExtensionInfo]) -> Void
  ) {
    extensions.removeProblem(subject, in: surface)
    extensionRequests.changes += 1
    let request = extensionRequests.changes
    extensions[keyPath: place] = .init(request: request, value: value)
    perform(
      op, args, on: extensionChanges, then: { _ in apply(&self.extensions.listed) },
      failed: { self.fail(subject, $0, in: surface) },
      finally: {
        if self.extensions[keyPath: place]?.request == request { self.extensions[keyPath: place] = nil }
        self.readAfterChange()
      })
  }

  /// Reads the extensions again, and drops the answers to the reads that began before the change.
  private func readAfterChange() {
    extensionRequests.lastRead = extensionRequests.reads
    loadExtensions()
  }

  private func fail(_ subject: ExtensionsState.Subject, _ error: Error, in surface: ExtensionSurface) {
    let text = if case .ext(let id) = subject { "\(id): \(error)" } else { "\(error)" }
    extensions.removeProblem(subject, in: surface)
    let isUnseen = surface == .popover && !showingExtensions
    extensions.problems.append(.init(surface: surface, subject: subject, text: text, isUnseen: isUnseen))
    // The file panel closed the popover, so nothing else would show the user that the file isn't installed. Without a
    // + button, the problem stays unseen until the button is back with its dot.
    if subject == .file, surface == .popover, showsAddExtension, extensions.review == nil { showingExtensions = true }
  }

  /// Sends a request that changes nothing, and decodes its answer.
  private func request<Answer: Decodable>(
    _ op: String, _ args: [String: JSON], as type: Answer.Type, then: @escaping (Answer) -> Void,
    failed: @escaping (Error) -> Void
  ) {
    perform(
      op, args, on: extensionWork,
      then: { reply in
        guard let answer = try? JSONCoding.convert(reply, to: type) else {
          return failed(APIError("the app can't read sbd's answer to \(op)"))
        }
        then(answer)
      }, failed: failed, refreshes: false)
  }
}

/// Asks for a manifest file, or returns nil when the user cancels.
@MainActor
func chooseManifest() -> String? {
  let panel = NSOpenPanel()
  panel.allowedContentTypes = [.json]
  panel.message = "Choose the manifest of an extension"
  return panel.runModal() == .OK ? panel.url?.path : nil
}
