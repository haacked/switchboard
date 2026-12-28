import Foundation
import SwitchboardCore

extension Service.Entry {
  /// Whether claude can still hold a pasted message that it has not submitted, and that a stop would drop.
  func pasteUnconfirmed(now: Int64) -> Bool {
    unconfirmedPastes.contains { now - $0.since < Service.inFlightMs }
  }

  /// Removes the oldest paste that claude submitted as `prompt`, and the ones before it, because claude submits
  /// messages in order. A prompt that no paste typed removes none. A paste types its text unchanged, so a prompt with
  /// `/plan ` or white space before that text is another prompt, and so is one that shows another count of images.
  mutating func confirmPaste(prompt: String) {
    guard
      let index = unconfirmedPastes.firstIndex(where: {
        InboxRequest.isPrompt(prompt, ofPaste: $0.text, images: $0.images)
      })
    else { return }
    unconfirmedPastes.removeSubrange(...index)
  }

  /// Adds a paste that sbd starts to type. While no turn runs, claude holds no older message for longer than
  /// `inFlightMs`, so this drops each paste whose time ended.
  mutating func addUnconfirmedPaste(_ text: String, images: Int, sent: Int64, now: Int64) {
    if !facts.turnRunning { unconfirmedPastes.removeAll { now - $0.since >= Service.inFlightMs } }
    unconfirmedPastes.append(Service.UnconfirmedPaste(sent: sent, text: text, images: images, since: now))
  }

  mutating func restartUnconfirmedPaste(sent: Int64, now: Int64) {
    guard let index = unconfirmedPastes.firstIndex(where: { $0.sent == sent }) else { return }
    unconfirmedPastes[index].since = now
  }

  mutating func restartUnconfirmedPastes(now: Int64) {
    for index in unconfirmedPastes.indices { unconfirmedPastes[index].since = now }
  }
}
