@testable import SwitchboardCore

/// A made-up extension and the marketplaces that offer it. Each test target adds what only its tests need.
public enum SampleExtension {
  public static let id = "acme.tickets"
  public static let repo = "acme/switchboard-extensions"
  public static let path = "tickets/switchboard-extension.json"
  public static let marketplace = try! MarketplaceRef("\(repo):marketplace.json")
  public static let otherMarketplace = try! MarketplaceRef("umbrella/switchboard-extensions:lists/marketplace.json")

  /// The manifest, with `changes` in place of its keys.
  public static func json(id: String = id, _ changes: [String: JSON] = [:]) -> JSON {
    let base: [String: JSON] = [
      "schema": 1, "id": .string(id), "name": "Tickets", "version": "1.0.0", "description": "Open tickets.",
      "server": ["transport": "http", "url": "https://tickets.example.com/mcp", "auth": "none"],
      "list": ["tool": "list_tickets", "rows": "$.tickets", "views": [["id": "open", "title": "Open"]]],
      "item": ["id": "$.key", "title": "$.name"],
    ]
    return .object(base.merging(changes) { $1 })
  }
}
