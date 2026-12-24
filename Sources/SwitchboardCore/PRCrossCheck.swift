import Foundation

/// Checks the options of an Inbox item against what sbd knows of the PRs that they ask to merge. A reply can pass
/// on a claim, such as another session's "approved and ready to merge", that sbd's own data contradicts.
public enum PRCrossCheck {
  /// What sbd knows of one PR.
  public struct KnownPR: Equatable, Sendable, RepoNumbered {
    /// owner/name.
    public var repo: String
    public var number: Int
    /// What keeps the PR from merging, in plain words. Empty when sbd knows of nothing.
    public var blockers: [String]
    /// The name of the other session whose PR this is.
    public var owner: String?

    public init(repo: String, number: Int, blockers: [String], owner: String? = nil) {
      self.repo = repo
      self.number = number
      self.blockers = blockers
      self.owner = owner
    }

    public init(_ pr: PullRequest, owner: String? = nil) {
      self.init(repo: pr.repo, number: pr.number, blockers: pr.blockers, owner: owner)
    }

    public init(_ pr: PRSummary) { self.init(repo: pr.repo, number: pr.number, blockers: pr.blockers) }

    public init(_ entry: PRStack.Entry) {
      self.init(repo: entry.repo, number: entry.number, blockers: entry.blockers)
    }
  }

  /// The item sources whose options come from text that a session or the model wrote. sbd builds the others from
  /// its own facts.
  static let checked: Set<TriageSource> = [.summary, .fallback, .session]

  /// Asks to merge or enqueue. Past tenses are left out, because "#5 merged" reports and does not ask.
  static let mergeVerb = try! NSRegularExpression(
    pattern: #"\b(?:merge|merging|enqueue|enqueuing|enqueueing|queue|queuing|queueing|land|landing|ship|shipping)\b"#,
    options: [.caseInsensitive])
  static let negation = try! NSRegularExpression(
    pattern: #"\b(?:no|not|never|hold|wait|skip|cancel|don['’]?t|won['’]?t)\b"#, options: [.caseInsensitive])
  static let deferral = try! NSRegularExpression(
    pattern: #"\b(?:later|yet|can\s+wait)\b"#, options: [.caseInsensitive])
  /// A label that answers yes to its question, such as "Yes, go ahead with #5".
  static let affirmation = try! NSRegularExpression(
    pattern: #"^\s*(?:yes|yeah|yep|ok|okay|sure|go ahead|do it)\b"#, options: [.caseInsensitive])

  /// Adds a warning callout for each PR that an option, a decision, or the title asks to merge while sbd's facts
  /// show a blocker. Each such option, unless it says no before its merge verb, loses its recommendation, and an
  /// option of the item also gets a caution, so it is never the main option. An option that names no PR, or starts with
  /// yes, answers its question, so it takes the question's PRs. A merge action acts on `own`. A bare `#N` names a PR in `repo`.
  /// `lookup` gives what sbd knows of any other PR, or nil when it knows nothing. `list` is the stored copy of an
  /// open decision list, which the app shows in place of the item's decisions. sbd wrote the text of an option that
  /// a rule added, so the check skips that text and checks only the option's merge action.
  public static func apply(
    to item: inout TriageItem, list: inout DecisionList?, repo: String?, own: KnownPR?,
    lookup: (_ repo: String, _ number: Int) -> KnownPR?
  ) {
    guard checked.contains(item.source) else { return }
    var blocked: [KnownPR] = []
    func note(_ prs: [KnownPR]) {
      for pr in prs where !blocked.contains(where: { $0.same(repo: pr.repo, number: pr.number) }) { blocked.append(pr) }
    }
    /// The blocked PRs that `refs` name, when `text` asks to merge.
    func known(_ refs: [Wait.PullRequest], in text: String) -> [KnownPR] {
      guard !refs.isEmpty, mergeVerb.hasMatch(text) else { return [] }
      var prs: [KnownPR] = []
      for ref in refs {
        guard let target = ref.repository ?? repo, !prs.contains(where: { $0.same(repo: target, number: ref.number) })
        else { continue }
        let pr = own.flatMap { $0.same(repo: target, number: ref.number) ? $0 : nil } ?? lookup(target, ref.number)
        if let pr { prs.append(pr) }
      }
      return prs.filter { !$0.blockers.isEmpty }
    }
    /// The blocked PRs that an option asks to merge. All of them get a callout. The result is empty when the label
    /// says no.
    func acting(_ label: String, _ message: String?, question: String) -> [KnownPR] {
      let text = [label, message ?? ""].joined(separator: "\n")
      let named = refs(in: text)
      // A yes answers the question, so it takes the question's PRs and verb even when it repeats a PR.
      let answers = named.isEmpty || affirmation.hasMatch(label)
      let prs = answers ? known(refs(in: question) + named, in: question + "\n" + text) : known(named, in: text)
      note(prs)
      return declines(label) ? [] : prs
    }
    func check(_ decisions: inout [PendingDecision]) {
      for d in decisions.indices {
        let question = decisions[d].question
        note(known(refs(in: question), in: question))
        for o in decisions[d].options.indices
        where !acting(decisions[d].options[o].label, nil, question: question).isEmpty {
          decisions[d].options[o].recommended = false
        }
      }
    }
    note(known(refs(in: item.title), in: item.title))
    for i in item.options.indices {
      let option = item.options[i]
      var prs = option.byRule == true ? [] : acting(option.label, option.message, question: item.title)
      if option.action == .merge, let own, !own.blockers.isEmpty,
        !prs.contains(where: { $0.same(repo: own.repo, number: own.number) })
      {
        prs.append(own)
        note([own])
      }
      guard !prs.isEmpty else { continue }
      item.options[i].recommended = false
      item.options[i].caution = prs.map { title($0, repo: repo) }.joined(separator: "; ")
    }
    check(&item.decisions)
    if list != nil { check(&list!.decisions) }
    item.callouts += blocked.map { pr in
      var body = "GitHub showed this at Switchboard's last check. It can differ from what the reply says."
      if let owner = pr.owner { body += " It is \(owner)'s PR." }
      return Callout(kind: .warning, title: title(pr, repo: repo), body: body)
    }
  }

  /// Whether the label says no before it asks to merge, as in "No" or "Don't merge #5", or puts the merge off, as in
  /// "Merge #5 later". A no after the merge verb, as in "Merge #5, it has no conflicts", does not count.
  static func declines(_ label: String) -> Bool {
    if deferral.hasMatch(label) { return true }
    let range = NSRange(label.startIndex..., in: label)
    guard let no = negation.firstMatch(in: label, range: range) else { return false }
    guard let verb = mergeVerb.firstMatch(in: label, range: range) else { return true }
    return no.range.location < verb.range.location
  }

  /// "#144914: review required, conflicts with master", with owner/name when the PR is in another repo.
  static func title(_ pr: KnownPR, repo: String?) -> String {
    let same = repo.map { Dependencies.sameRepo($0, pr.repo) } ?? false
    let ref = Wait.PullRequest(repository: same ? nil : pr.repo, number: pr.number).text
    return "\(ref): \(pr.blockers.joined(separator: ", "))"
  }

  /// What keeps a PR from merging, in plain words. `status` already counts a change request that GitHub's review
  /// decision leaves out. `mergeStatus` is a merge request's `detailed_merge_status`, which names what GitLab blocks
  /// it on.
  static func blockers(
    status: PRStatus, mergeable: Mergeable?, base: String?, checks: String?, failedChecks: FailedChecks?,
    mergeStatus: String? = nil
  ) -> [String] {
    var out: [String]
    switch status {
    case .merged: return ["already merged"]
    case .closed: return ["closed"]
    case .draft: out = ["draft"]
    case .changesRequested: out = ["changes requested"]
    case .reviewRequired: out = ["review required"]
    case .approved, .notApproved: out = []
    }
    if mergeable == .conflicting { out.append("conflicts with \(base ?? "its base")") }
    if mergeable == .blocked { out.append("blocked on \(GitLab.blockReason(mergeStatus) ?? "GitLab")") }
    if ChecksRollup.failed(checks, failedChecks) { out.append("checks failed") }
    return out
  }

  static func refs(in text: String) -> [Wait.PullRequest] {
    Dependencies.prRef.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
      Range($0.range, in: text).flatMap { Wait.PullRequest(parsing: String(text[$0])) }
    }
  }
}

extension PullRequest {
  /// What keeps the PR from merging, in plain words, such as "review required" or "conflicts with master". Empty
  /// when sbd knows of nothing.
  public var blockers: [String] {
    PRCrossCheck.blockers(
      status: status, mergeable: mergeable, base: base, checks: ciChecks, failedChecks: failedChecks?.value,
      mergeStatus: mergeStatus)
  }
}

extension PRSummary {
  /// What keeps the PR from merging, as `PullRequest.blockers` gives it.
  public var blockers: [String] {
    PRCrossCheck.blockers(status: status, mergeable: mergeable, base: base, checks: checks, failedChecks: failedChecks)
  }
}

extension PRStack.Entry {
  /// What the stack walk knows keeps the PR from merging: its state and draft flag.
  public var blockers: [String] {
    switch state {
    case .merged: ["already merged"]
    case .closed: ["closed"]
    case .open: draft ? ["draft"] : []
    }
  }
}
