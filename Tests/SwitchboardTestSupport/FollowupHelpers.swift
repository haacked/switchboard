@testable import SwitchboardCore

public func followup(_ f: Followup, done: Bool = false) -> Session {
  var s = Session(id: "s1", name: "a follow-up", cwd: "", claudeSessionId: "uuid", created: 0)
  s.followup = f
  s.done = done
  return s
}
