import SwitchboardCore

extension UnconfirmedPastes {
  public var texts: [String] { pastes.map(\.text) }
}
