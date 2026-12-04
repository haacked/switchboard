import Foundation
import SwitchboardCore

/// sbd's cache of PostHog self-driving inbox reports. One list read runs at a time, on `queue`. A run of a report
/// runs on the caller's thread, so a refresh never waits for it. `lock` guards every field, so any thread may read
/// the cache. The cache lives only in memory.
final class SelfDrivingPoller: @unchecked Sendable {
  let queue = DispatchQueue(label: "sbd.selfdriving")
  private let lock = NSLock()
  private var settings: SelfDrivingSettings
  private var reports: [InboxReport] = []
  private var polledAt: Int64?
  private var reading = false
  private var error: SelfDrivingError?
  /// Counts the settings changes that change which reports the list holds. A read that started under an earlier
  /// count drops its result.
  private var generation = 0
  /// The lowercased ids of the reports that an action is in flight on. A report takes one action at a time.
  private var actionSlots: Set<String> = []
  private var timer: DispatchSourceTimer?

  init(settings: SelfDrivingSettings) {
    self.settings = settings
  }

  /// Reads the list now, and again every `pollSeconds`, while the view is shown.
  func start() {
    let seconds = lock.withLock { settings.pollSeconds }
    guard seconds > 0 else { return }
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now(), repeating: seconds)
    t.setEventHandler { [self] in read() }
    t.resume()
    timer = t
  }

  /// Replaces the settings that `selfdriving-settings` saved. A change to anything but `tags` and `pollSeconds` can
  /// change which reports the list holds, so it drops the last read's reports, time, and error. The app filters by
  /// `tags`, and only the timer reads `pollSeconds`.
  func update(_ settings: SelfDrivingSettings) {
    lock.withLock {
      var old = self.settings
      old.tags = settings.tags
      old.pollSeconds = settings.pollSeconds
      self.settings = settings
      guard old != settings else { return }
      reports = []
      polledAt = nil
      error = nil
      generation += 1
    }
  }

  var currentSettings: SelfDrivingSettings { lock.withLock { settings } }

  func list() -> SelfDrivingList {
    lock.withLock {
      SelfDrivingList(settings: settings, reports: reports, polledAt: polledAt, reading: reading, error: error)
    }
  }

  /// Reads the list when the last good read is older than `age` ms at the time of the request, after a read that
  /// runs now ends. A read that ends while the request waits counts, so the request reuses it. The caller must not be
  /// on `queue` or the service's state queue.
  func refresh(olderThan age: Int64) -> SelfDrivingList {
    let asked = nowMs()
    queue.sync {
      if GitHub.elapsed(since: lock.withLock({ polledAt }), age, now: asked) { read() }
    }
    return list()
  }

  /// Starts a read without waiting for it.
  func refreshLater() {
    queue.async { [self] in read() }
  }

  /// The report's detail, read from PostHog.
  func report(id: String) throws -> InboxReportDetail {
    try Self.requireReportId(id)
    let s = try shownSettings()
    return try Self.detail(try Self.client(s), id: id, s)
  }

  /// Starts PostHog's cloud agent on the report. It refuses a second run of the report while one is in flight, and
  /// a report that a fresh read-only retrieve doesn't show as `unclaimed`. A failed run is never retried.
  func run(id: String) throws -> SelfDrivingRun {
    try withActionSlot(id) { s in try run(id: id, s) }
  }

  private func run(id: String, _ s: SelfDrivingSettings) throws -> SelfDrivingRun {
    let client = try Self.client(s)
    let state = try Self.detail(client, id: id, s).workState
    guard state == "unclaimed" else {
      throw SelfDrivingError(
        code: .other, message: "PostHog says the report is \(state ?? "in no known state"), so sbd didn't start a run")
    }
    let run: SelfDrivingRun
    do {
      run = try client.run(id: id)
    } catch let error as SelfDrivingError {
      logLine("self-driving: the run of report \(id) failed (\(error.code.rawValue)): \(error.message)")
      throw error
    }
    logLine("self-driving: started a run of report \(id)")
    refreshLater()
    return run
  }

  /// Runs `body` with the settings while the report holds its action slot. It refuses an id that isn't a report id,
  /// settings that hide the view, and a report that another action holds, so a run and a start of one report never
  /// overlap.
  func withActionSlot<T>(_ id: String, _ body: (SelfDrivingSettings) throws -> T) throws -> T {
    try Self.requireReportId(id)
    let s = try shownSettings()
    let slot = id.lowercased()
    guard lock.withLock({ actionSlots.insert(slot).inserted }) else {
      throw APIError("a run or a start of this report is already in flight")
    }
    defer { lock.withLock { _ = actionSlots.remove(slot) } }
    return try body(s)
  }

  /// Whether a run or a start of the report is in flight.
  func holdsActionSlot(_ id: String) -> Bool { lock.withLock { actionSlots.contains(id.lowercased()) } }

  private func shownSettings() throws -> SelfDrivingSettings {
    let s = currentSettings
    guard s.shown else {
      throw APIError(SelfDriving.offHint)
    }
    return s
  }

  /// Reads the list on `queue`. A failed read keeps the last reports and sets `error`. A read that ends after
  /// `update` changed which reports the list holds leaves the cache as it is.
  private func read() {
    let (s, started) = lock.withLock { (settings, generation) }
    guard s.shown else { return }
    lock.withLock { reading = true }
    do {
      let client = try Self.client(s)
      let fresh = try InboxReport.list(
        from: try client.list(reviewers: s.reviewers), appURL: s.appURL, projectId: s.projectId)
      lock.withLock {
        reading = false
        guard generation == started else { return }
        reports = SelfDriving.sorted(fresh)
        polledAt = nowMs()
        error = nil
      }
    } catch {
      let failure = SelfDrivingError(wrapping: error)
      lock.withLock {
        reading = false
        if generation == started { self.error = failure }
      }
      logLine("self-driving: the list read failed (\(failure.code.rawValue)): \(failure.message)")
    }
  }

  static func detail(_ client: PostHogClient, id: String, _ s: SelfDrivingSettings) throws -> InboxReportDetail {
    try InboxReportDetail.parse(try client.report(id: id), appURL: s.appURL, projectId: s.projectId)
  }

  private static func requireReportId(_ id: String) throws {
    guard SelfDriving.isReportId(id) else { throw APIError("a report id is 1 to 64 hex digits and hyphens") }
  }

  /// A client for the settings' endpoint, with the key that it reads from the login Keychain now.
  static func client(_ s: SelfDrivingSettings) throws -> PostHogClient {
    try client(url: s.url, projectId: s.projectId, key: PostHogKey.read(security: s.security))
  }

  /// A client for the endpoint and project with the key.
  static func client(url: String, projectId: Int, key: String) throws -> PostHogClient {
    PostHogClient(url: try httpURL(url, setting: "url"), projectId: projectId, key: key)
  }

  /// A REST client for the PostHog app at `appURL` with the key.
  static func restClient(appURL: String, key: String) throws -> PostHogRESTClient {
    PostHogRESTClient(appURL: try httpURL(appURL, setting: "appURL"), key: key)
  }

  /// The setting's URL, which must be http or https with a host, because sbd sends the key there.
  static func httpURL(_ text: String, setting: String) throws -> URL {
    guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil
    else {
      throw SelfDrivingError(code: .other, message: "selfDriving.\(setting) \(text) is not an http or https URL")
    }
    return url
  }
}
