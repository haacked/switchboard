import Foundation

/// An issue as its repository and a number. `repo` is nil when the text
/// named only a number.
public struct IssueRef: Codable, Equatable, Hashable, Sendable {
  /// owner/name on GitHub, or a project's full path on GitLab.
  public var repo: String?
  public var number: Int
  /// The GitLab host of the issue, or nil for a GitHub issue.
  public var host: String?

  public init(repo: String? = nil, number: Int, host: String? = nil) {
    self.repo = repo
    self.number = number
    self.host = host
  }

  /// `init(parsing:)`, which throws an error that names the accepted forms.
  public static func parse(_ text: String) throws -> IssueRef {
    guard let ref = IssueRef(parsing: text) else {
      throw APIError("can't read \"\(text)\" as an issue. Use 123, #123, owner/name#123, or an issue URL.")
    }
    return ref
  }

  /// Reads `123`, `#123`, what `GitHubRef(parsing:)` reads, or a GitLab issue page from `GitLab.issue(_:)`.
  /// A GitHub `/pull/` URL or a GitLab merge request page is not an issue.
  public init?(parsing text: String) {
    let text = text.trimmingCharacters(in: .whitespaces)
    if let ref = GitHubRef(trimmed: text) {
      guard ref.form != .pullURL else { return nil }
      self.init(repo: ref.repo, number: ref.number)
      return
    }
    if let gl = GitLab.issue(text) {
      self.init(repo: gl.project, number: gl.number, host: gl.host)
      return
    }
    guard let number = Issues.number(text.hasPrefix("#") ? String(text.dropFirst()) : text) else { return nil }
    self.init(number: number)
  }
}

/// An issue that a session works on, as the summary shows it.
public struct SessionIssue: Codable, Equatable, Sendable {
  /// Where sbd found the issue.
  public enum Via: String, Codable, Sendable {
    /// `sb issue` set it.
    case set
    /// A closing keyword in the session's PR body names it.
    case body
    /// The branch name starts with its number.
    case branch

    public var title: String {
      switch self {
      case .set: "set with sb issue"
      case .body: "PR body"
      case .branch: "branch name"
      }
    }
  }

  /// owner/name, a GitLab project's path, or nil when sbd does not know the repo.
  public var repo: String?
  public var number: Int
  public var via: Via
  /// The issue's page. nil when `repo` is nil.
  public var url: String?
  /// The GitLab host of the issue, or nil for a GitHub issue.
  public var host: String?

  public init(repo: String?, number: Int, via: Via, url: String? = nil, host: String? = nil) {
    self.repo = repo
    self.number = number
    self.via = via
    self.url = url
    self.host = host
  }

  /// The issue's page, or nil unless `url` is https. The app opens this link.
  public var link: URL? { url.flatMap(URL.init(httpsOnly:)) }

  /// `#N` for an issue in `repo` or in an unknown repo, and `owner/name#N`
  /// for an issue in another repo. `prHost` is the GitLab host of the PR that `repo` comes from, or nil for
  /// GitHub. A GitLab issue beside a PR on another forge or host is in another repo, and its label starts with its
  /// host.
  public func label(from repo: String?, prHost: String? = nil) -> String {
    let sameForge = host.map(GitLab.hostKey) == prHost.map(GitLab.hostKey)
    guard let own = self.repo, !(sameForge && repo.map({ Dependencies.sameRepo(own, $0) }) == true) else {
      return "#\(number)"
    }
    return host.map { "\(GitLab.hostKey($0))/\(own)#\(number)" } ?? "\(own)#\(number)"
  }
}

extension IssueRef {
  /// The issue's label with its repo and its GitLab host, or `#N` without a repo.
  public var label: String { SessionIssue(repo: repo, number: number, via: .set, host: host).label(from: nil) }
}

public enum Issues {
  /// GitHub's closing keywords as whole words, an optional colon, whitespace,
  /// and one ref. GitHub links only the ref right after a keyword.
  static let closingRef = try! NSRegularExpression(
    pattern:
      #"(?<![\w])(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?):?\s+(https?://github\.com/[\w.-]+/[\w.-]+/issues/[0-9]+(?:[/?#][^\s]*)?|(?:[\w.-]+/[\w.-]+)?#[0-9]+)(?![\w])"#,
    options: [.caseInsensitive])
  /// An HTML comment, or one that runs to the end of the body.
  static let htmlComment = try! NSRegularExpression(pattern: #"<!--[\s\S]*?(?:-->|\z)"#)

  /// The issues that the body's closing keywords name, in order and without
  /// repeats. `#N` names an issue in `repo`. Text in HTML comments and fenced
  /// code blocks does not count, because PR templates put examples there.
  /// nil when the body names none.
  public static func closingRefs(inBody body: String, repo: String) -> [IssueRef]? {
    guard closingRef.hasMatch(body) else { return nil }
    let text = withoutCommentsOrCode(body)
    var refs: [IssueRef] = []
    var seen: Set<String> = []
    for match in closingRef.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
      guard let range = Range(match.range(at: 1), in: text), let found = IssueRef(parsing: String(text[range])) else {
        continue
      }
      let owner = found.repo ?? repo
      if seen.insert("\(owner.lowercased())#\(found.number)").inserted {
        refs.append(IssueRef(repo: owner, number: found.number))
      }
    }
    return refs.isEmpty ? nil : refs
  }

  /// The body without its HTML comments and fenced code blocks, which GitHub
  /// does not show as prose. A wrong guess must keep text rather than hide
  /// it, so only these hide text:
  /// - A fence that opens at the start of a line hides the lines up to its
  ///   close, or the rest of the body when it never closes. An indented fence
  ///   may belong to a list item, so its lines stay as text. Its closing line
  ///   still closes it. A comment that spans lines does not open inside it.
  ///   A backtick fence's info string can't contain a backtick, so a line
  ///   that starts with inline code opens no fence. Only a run of the same
  ///   character, at least as long as the opening run and with nothing after
  ///   it, closes a fence.
  /// - A `<!--` at the start of a line hides the text up to the next `-->`,
  ///   or the rest of the body when none follows. A fence marker inside it is
  ///   part of the comment.
  /// - Any other `<!--` hides text only up to a `-->` on the same line.
  ///   Without one it may sit in inline code, so it stays as text.
  ///
  /// A comment marker inside a fence is code. Each comment becomes a space.
  /// Text after a comment that spans lines joins the line that opened it.
  static func withoutCommentsOrCode(_ body: String) -> String {
    var fence: (char: Character, count: Int, hides: Bool)?
    var inComment = false
    var text = ""
    for line in body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      var rest = line
      if inComment {
        guard let end = rest.firstRange(of: "-->") else { continue }
        rest = rest[end.upperBound...]
        inComment = false
      } else {
        let trimmed = line.drop(while: { $0 == " " })
        let char = trimmed.first
        let run = trimmed.prefix { $0 == char }
        let after = trimmed.dropFirst(run.count)
        let marker = (char == "`" || char == "~") && run.count >= 3
        if let open = fence, marker, char == open.char, run.count >= open.count, after.allSatisfy(\.isWhitespace) {
          fence = nil
          continue
        }
        if fence == nil, marker, let char, !(char == "`" && after.contains("`")) {
          fence = (char, run.count, trimmed.startIndex == line.startIndex)
          continue
        }
        if fence?.hides == true { continue }
        text += "\n"
      }
      while let start = rest.firstRange(of: "<!--") {
        let end = rest[start.upperBound...].firstRange(of: "-->")
        guard end != nil || (start.lowerBound == line.startIndex && fence == nil) else { break }
        text += rest[..<start.lowerBound]
        text += " "
        guard let end else {
          inComment = true
          break
        }
        rest = rest[end.upperBound...]
      }
      if !inComment { text += rest }
    }
    return String(text.dropFirst())
  }

  /// The issue number at the start of the branch's last `/` part, as in
  /// `haacked/123-fix-cache`. The digits must be followed by `-` and a
  /// letter, which leaves out dates and versions. nil when the number is the
  /// session's own PR, because the branch then names the PR.
  public static func branchNumber(_ branch: String?, prNumber: Int?) -> Int? {
    guard let branch, let last = branch.split(separator: "/", omittingEmptySubsequences: false).last else {
      return nil
    }
    let digits = last.prefix { $0.isASCII && $0.isNumber }
    let rest = last.dropFirst(digits.count)
    guard rest.first == "-", let letter = rest.dropFirst().first, letter.isASCII, letter.isLetter,
      let n = number(String(digits)), n != prNumber
    else { return nil }
    return n
  }

  /// The issues that a work session shows. An issue set with `sb issue`
  /// replaces the others. Otherwise the PR body's closing refs show, or else
  /// the branch's number. nil when no source names one.
  public static func shown(set: IssueRef?, pr: PullRequest?, branch: String?) -> [SessionIssue]? {
    // A merge request's project path is not a GitHub repository, so it cannot build a GitHub issue URL.
    let repo = pr.flatMap { GitLab.isMR($0.id) ? nil : $0.repo }
    if let set {
      return [issue(repo: set.repo ?? (set.host == nil ? repo : nil), number: set.number, via: .set, host: set.host)]
    }
    if let refs = pr?.closesIssues, !refs.isEmpty {
      return refs.map { issue(repo: $0.repo, number: $0.number, via: .body, host: $0.host) }
    }
    if let n = branchNumber(branch, prNumber: pr?.number) { return [issue(repo: repo, number: n, via: .branch)] }
    return nil
  }

  /// The url comes from a checked repo and a number, never from body text,
  /// because any local process can record a `pr` event.
  static func issue(repo: String?, number: Int, via: SessionIssue.Via, host: String? = nil) -> SessionIssue {
    guard let repo, let url = url(repo: repo, number: number, host: host) else {
      return SessionIssue(repo: nil, number: number, via: via, host: host)
    }
    return SessionIssue(repo: repo, number: number, via: via, url: url, host: host)
  }

  /// The id of Issues among the work item sources.
  public static let sourceId = "issues"
  public static let sourceTitle = "Issues"
  /// The name of an SF Symbol.
  public static let sourceSymbol = "smallcircle.filled.circle"

  /// Start, Edit Prompt, and Follow-up open a GitHub checkout, so they refuse a GitLab issue with this message.
  public static let gitlabStartRefusal = "Switchboard can't start a session on a GitLab issue yet"

  /// The issue's page on GitHub, or on the GitLab `host`. nil when `repo` or `host` isn't valid for that forge.
  public static func url(repo: String, number: Int, host: String? = nil) -> String? {
    guard let host else { return validRepo(repo) ? "https://github.com/\(repo)/issues/\(number)" : nil }
    guard GitLab.validHost(host), GitLab.validPath(repo) else { return nil }
    return GitLab.issuePage(host: host, project: repo, number: number)
  }

  /// Whether `repo` is `owner/name` in the characters that GitHub allows.
  public static func validRepo(_ repo: String) -> Bool {
    repo.split(separator: "/", omittingEmptySubsequences: false).count == 2 && GitLab.validPath(repo)
  }

  /// An issue number: 1 to 9 ASCII digits, and not 0.
  static func number(_ text: String) -> Int? {
    guard (1...9).contains(text.count), text.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(text), n > 0
    else { return nil }
    return n
  }
}
