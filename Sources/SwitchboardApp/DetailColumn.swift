import SwitchboardCore

/// What the window shows beside its list, or for a view without a list, beside the rail.
enum DetailColumn {
  case multiSelection
  case followup(SessionSummary, Followup)
  case docket(SessionSummary, DocketSummary)
  case session(SessionSummary)
  case main(MainView)
}

extension BoardModel {
  var detailColumn: DetailColumn {
    if showsMultiSelectionPane { return .multiSelection }
    guard let s = selected else { return .main(mainView) }
    if let f = s.followup, f.started == nil { return .followup(s, f) }
    if let d = s.docket { return .docket(s, d) }
    return .session(s)
  }
}
