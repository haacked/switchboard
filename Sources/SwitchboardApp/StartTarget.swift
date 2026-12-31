import SwiftUI
import SwitchboardCore

/// Where the session of a report or an item starts.
enum StartTarget: Equatable {
  /// This Mac, in a worktree of the checkout in `folder`. Without a folder, sbd finds the repository's checkout.
  case mac(folder: String?)
  /// The devbox of the host with this name, in the checkout that the host's `repos` name.
  case devbox(host: String)

  var isDevbox: Bool {
    if case .devbox = self { true } else { false }
  }

  /// The arguments of a start request that name the target.
  var args: [String: JSON] {
    switch self {
    case .mac(let folder): folder.map { ["path": .string($0)] } ?? [:]
    case .devbox(let host): ["host": .string(host)]
    }
  }
}

/// A devbox that a Start menu offers.
struct StartDevbox: Equatable {
  let host: String
  let title: String
  /// Why the session can't start there, or nil when it can.
  let refusal: String?

  /// One choice for each hogli host that its sessions share. A perSession host makes the devbox during the start, so
  /// sbd can't check it before it claims the item. `noun` is what the source calls an item, such as `report`.
  /// `refusal` is why no devbox can take a session of the source, or nil.
  static func choices(
    repository: String?, noun: String, refusal: String? = nil, hosts: [HostStatus]
  ) -> [StartDevbox] {
    let shared = NewSessionView.Form.usable(hosts).filter {
      $0.kind == HostKind.hogli.rawValue && $0.layout == HostLayout.shared.rawValue
    }
    return shared.sorted { $0.name < $1.name }.map { host in
      StartDevbox(
        host: host.name, title: shared.count == 1 ? "Start on Devbox" : "Start on \(host.name)",
        refusal: refusal ?? Self.refusal(repository, noun, on: host))
    }
  }

  private static func refusal(_ repository: String?, _ noun: String, on host: HostStatus) -> String? {
    guard let repository else { return "The \(noun) names no repository." }
    guard host.repos?.keys.contains(where: { Dependencies.sameRepo($0, repository) }) != true else { return nil }
    return "\(host.name) has no checkout of \(repository). Add it to its repos in config.json."
  }
}

/// The devboxes in a Start menu. A devbox that can't take the session is disabled, with the reason under it.
struct StartDevboxItems: View {
  let devboxes: [StartDevbox]
  let start: (StartTarget) -> Void

  var body: some View {
    ForEach(devboxes, id: \.host) { devbox in
      Button(devbox.title) { start(.devbox(host: devbox.host)) }
        .disabled(devbox.refusal != nil)
      if let refusal = devbox.refusal { Text(refusal) }
    }
  }
}
