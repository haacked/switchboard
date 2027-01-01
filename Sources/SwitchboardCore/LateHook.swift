import Foundation

extension Event {
  public static let raisedFromKey = "host_t"

  /// The kind under which sbd records a host's hook that belongs to an earlier turn than the newest prompt, with the
  /// hook's payload in `hook`. The reducer reads some fields, such as `permission_mode`, from an event of any kind, so
  /// the payload's fields are not at the top level.
  public static let lateHook = "late-hook"

  /// When claude ran the hook, on sbd's clock. `t` is later for an event of a host that arrived after later ones.
  public var ranAt: Int64 { data[Event.raisedFromKey]?.int.map(Int64.init) ?? t }
}
