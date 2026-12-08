@testable import SwitchboardCore

typealias Chart = MermaidFlowchart

/// A left-to-right chart and a top-down chart that use every feature the parser reads.
enum MermaidFixtures {
  static let storage = """
    flowchart LR
      Editor[Cohort editor<br/>people list]:::y --> CH[(ClickHouse)]:::g
      Insights[Insights & queries]:::y --> CH
      Flags[Feature flags]:::y --> PG[(Postgres)]:::g
      classDef y fill:#f9bd2b,stroke:#f9bd2b,color:#000;
      classDef g fill:#e5e7eb,stroke:#c7ccd1,color:#000;
    """

  static let removal = """
    flowchart TD
      A[Click Remove]:::y --> B{ClickHouse delete}
      B -- refused, busy --> R[503: try again in a few seconds<br/>nothing changed]:::b
      B -- accepted --> C[Mark the person as removed,<br/>so the background sync doesn't copy them back]
      C --> D{Postgres delete}
      D -- succeeds --> OK[Removed everywhere]:::b
      D -- fails after retries --> BAD[Gone from ClickHouse,<br/>still in Postgres]:::r
      classDef y fill:#f9bd2b,stroke:#f9bd2b,color:#000;
      classDef b fill:#1d4aff,stroke:#1d4aff,color:#fff;
      classDef r fill:#f54e00,stroke:#f54e00,color:#fff;
    """
}
