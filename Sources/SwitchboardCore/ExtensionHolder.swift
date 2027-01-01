import Foundation

extension ExtensionManifest.Detail {
  /// The places in the detail tool's answer that say who holds the item.
  struct Holder: Equatable, Sendable {
    /// The holder's id in the answer, and the setting that holds the user's own.
    struct You: Equatable, Sendable {
      let value: TextValue
      let setting: ExtensionManifest.Setting
    }

    let name: TextValue
    let since: TextValue?
    /// Without it, any name that the answer holds is a holder.
    let when: ExtensionManifest.Condition?
    /// The place of the claim's id. A claim counts as a holder without a name too.
    let claim: JSONPath?
    let you: You?
    /// All of them hold for a claim that sbd made. Empty when the manifest doesn't say.
    let ours: [ExtensionManifest.Condition]

    init(
      _ r: inout ManifestReader, _ known: ExtensionManifest.Known, _ settings: [ExtensionManifest.Setting]
    ) throws {
      let condition = ExtensionManifest.condition
      claim = try r.optionalPath("claim")
      let ours = try r.optionalList("ours", max: 10)?.map { try ManifestReader.read($0.value, at: $0.place, condition) }
      if ours != nil, claim == nil { throw APIError("\(r.name("ours")) needs \(r.name("claim"))") }
      name = try r.textValue("name", known: known.forText)
      since = try r.optionalTextValue("since", known: known.forText)
      when = try r.object("when", condition)
      you = try r.object("you") { r in
        let value = try r.textValue("value", known: known.forText)
        let equals = try r.text("equals")
        try ManifestTemplate.check(equals, known: known.settings, at: r.name("equals"))
        guard let setting = settings.first(where: { equals == "{setting.\($0.key)}" }) else {
          throw APIError("\(r.name("equals")) isn't the placeholder of one setting, such as {setting.me}")
        }
        return .init(value: value, setting: setting)
      }
      self.ours = ours ?? []
    }

    /// What the approval of a link covers, by the place in the manifest. The hash of the approval covers the keys.
    var approved: [String: String] {
      var read = ["detail.holder.name": name.text]
      read["detail.holder.since"] = since?.text
      read["detail.holder.when.path"] = when?.path.text
      read["detail.holder.when.equals"] = when?.equals
      read["detail.holder.claim"] = claim?.text
      read["detail.holder.you.value"] = you?.value.text
      read["detail.holder.you.equals"] = you.map { "{setting.\($0.setting.key)}" }
      for (i, condition) in ours.enumerated() {
        read["detail.holder.ours[\(i)].path"] = condition.path.text
        read["detail.holder.ours[\(i)].equals"] = condition.equals
      }
      return read
    }
  }
}

/// The holder's places in one answer of the server.
struct HolderReading {
  let places: ExtensionManifest.Detail.Holder
  let answer: JSON
  /// The values of the placeholders of a text value.
  let values: [String: String]

  var holder: WorkItemHolder? { places.when?.holds(in: answer) == false ? nil : holding }

  /// `holder` whatever `holder.when` says.
  var holding: WorkItemHolder? {
    let name = places.name.text(in: answer, values)?.nilIfEmpty
    let claim = claimId
    // The answer has a claim there, so the item isn't free.
    let isUnreadable = claim == nil && hasClaim
    guard name != nil || claim != nil || isUnreadable || meetsOurs else { return nil }
    let isYou = places.you.flatMap(isYou)
    return WorkItemHolder(
      name: name ?? WorkItemHolder.unnamed, since: places.since?.text(in: answer, values), isYou: isYou == true,
      claimId: claim, youNeeds: isYou == nil ? places.you?.setting.label : nil,
      claimIsUnusable: isUnreadable ? true : nil)
  }

  /// nil when the setting or the answer has no id. A template isn't an id that the answer gave.
  private func isYou(_ you: ExtensionManifest.Detail.Holder.You) -> Bool? {
    guard let mine = values["setting.\(you.setting.key)"], let theirs = you.value.find(in: answer, values),
      !theirs.isTemplate, !theirs.text.isEmpty
    else { return nil }
    return theirs.text.lowercased() == mine.lowercased()
  }

  /// The claim's id as the answer has it. `WorkItems.cleaned` drops one that isn't a valid id.
  var claimId: String? { places.claim?.text(in: answer)?.nilIfEmpty }

  /// Whether the answer has something at the claim's path, also when it can't be an id.
  var hasClaim: Bool {
    let value = places.claim?.value(in: answer) ?? .null
    return value != .null && value != ""
  }

  var meetsOurs: Bool { !places.ours.isEmpty && places.ours.allSatisfy { $0.holds(in: answer) } }
}

extension ExtensionManifest {
  /// Whether the manifest says how sbd knows its own claim of an item.
  public var knowsOwnClaim: Bool { detail?.holder.map { $0.claim != nil && !$0.ours.isEmpty } ?? false }

  /// Whether the manifest says how sbd knows the user's claims.
  public var knowsYou: Bool { detail?.holder?.you != nil }

  /// nil for a manifest without a holder. `values` has the values of the placeholders of a text value.
  func holderReading(of answer: JSON, _ values: [String: String]) -> HolderReading? {
    detail?.holder.map { HolderReading(places: $0, answer: answer, values: values) }
  }

  /// Who holds the item in the answer of the detail tool or of a start, or nil when the answer doesn't say. Anything at
  /// the claim's path holds the item, whatever `holder.when` says, because sbd drops its record of a claim when the item
  /// is free. So the item counts as free only in an answer that names it and holds nothing unreadable at the places that
  /// decide. It is also nil for a manifest that doesn't say how sbd knows its own claim. `values` fills in the templates.
  public func claim(on id: String, in answer: JSON, values: [String: String]) -> ItemClaim? {
    guard let reading = holderReading(of: answer, values), let claim = reading.places.claim, knowsOwnClaim,
      !namesAnother(than: id, in: answer), !claim.isHidden(in: answer)
    else { return nil }
    let places = reading.places
    let isOurs: Bool? =
      if places.ours.contains(where: { !$0.path.isUnreadable(in: answer) && !$0.holds(in: answer) }) {
        false
      } else if reading.meetsOurs {
        true
      } else {
        // A holder without a claim, such as a plain name, holds none of sbd's.
        reading.hasClaim ? nil : false
      }
    guard let holder = reading.hasClaim ? reading.holding : reading.holder else {
      let paths = places.ours.map(\.path) + [claim] + (places.when.map { [$0.path] } ?? [])
      guard item.id.text(in: answer) != nil, !places.name.isUnreadable(in: answer, values),
        !paths.contains(where: { $0.isUnreadable(in: answer) })
      else { return nil }
      return .free
    }
    return .held(.init(holder: holder, isOurs: isOurs))
  }

  /// How the item reads in the detail tool's answer: its holder's name and `since`, its status, and with
  /// `holder.claim` the claim's id, as text. Two equal marks mean that nobody changed them. It is nil when the answer
  /// names another item, when it holds neither a holder nor a status, when it holds a holder without a name and without
  /// a claim's id, and when one of the values that the mark reads isn't text, a number, or a boolean. It is also nil
  /// for a holder whose name comes from a template, because two holders would then read alike. A status from a template
  /// doesn't count as one that the answer holds. `values` fills in the templates.
  public func mark(id: String, answer: JSON, values: [String: String]) -> String? {
    let reading = holderReading(of: answer, values)
    let places = reading?.places
    let read = [places?.name, places?.since, item.status].compactMap { $0 }
    var paths = [places?.when?.path, places?.claim, item.id].compactMap { $0 }
    let holder = reading?.holder
    // These conditions decide that no one holds the item only when the answer has neither a name nor a claim's id.
    if holder == nil { paths += places?.ours.map(\.path) ?? [] }
    guard !namesAnother(than: id, in: answer), !paths.contains(where: { $0.isUnreadable(in: answer) }),
      !read.contains(where: { $0.isUnreadable(in: answer, values) })
    else { return nil }
    let claim = reading?.claimId
    let status = item.status?.find(in: answer, values)
    if holder != nil {
      let name = places?.name.find(in: answer, values)
      guard name?.isTemplate != true, claim != nil || name?.text.isEmpty == false else { return nil }
    } else {
      guard let status, !status.isTemplate, !status.text.isEmpty else { return nil }
    }
    var parts = [holder?.name, holder?.since, status?.text]
    if places?.claim != nil { parts.append(claim) }
    return JSON.array(parts.map { $0.map(JSON.string) ?? .null }).text
  }
}
