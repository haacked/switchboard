import AppKit
import UniformTypeIdentifiers

/// Image file promises on a drag pasteboard, such as the one that the screenshot thumbnail offers.
@MainActor
enum FilePromises {
  /// The drag types of a view that takes files, image promises, and text.
  static let draggedTypes: [NSPasteboard.PasteboardType] =
    [.fileURL, .string] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

  /// AppKit's call that writes a promise's files into the folder and runs the reader once for each file, on the
  /// queue. AppKit allows it only during `performDragOperation` and the calls around it.
  typealias ReceiveFiles =
    (NSFilePromiseReceiver, URL, OperationQueue, @escaping @Sendable (URL, (any Error)?) -> Void) -> Void

  /// The `ReceiveFiles` that a view uses outside the tests.
  nonisolated static func receivePromisedFiles(
    _ promise: NSFilePromiseReceiver, into folder: URL, queue: OperationQueue,
    reader: @escaping @Sendable (URL, (any Error)?) -> Void
  ) {
    promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue, reader: reader)
  }

  /// The drag's promises, when every file that they promise is an image. A drag that also promises another kind
  /// of file, such as a screen recording, gets an empty list.
  static func imagePromises(_ pasteboard: NSPasteboard) -> [NSFilePromiseReceiver] {
    let promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
    let images = promises.allSatisfy { promise in
      !promise.fileTypes.isEmpty && promise.fileTypes.allSatisfy { UTType($0)?.conforms(to: .image) == true }
    }
    return images ? promises : []
  }

  /// Creates a folder in `parent` with a new UUID as its name. Then it receives the promises into the folder and
  /// calls `done` on the main queue with the folder, the files, and one entry for each failed reader. The files are in
  /// the order of the promises. It deletes the partial file that a failed reader leaves in the folder. A failed
  /// reader's entry is that file's name, or nil when the file is outside the folder or another reader received it.
  /// Returns false, and receives nothing, when it can't create the folder.
  static func receive(
    _ promises: [NSFilePromiseReceiver], intoNewFolderIn parent: URL, attributes: [FileAttributeKey: Any]? = nil,
    receiveFiles: ReceiveFiles,
    then done: @escaping @MainActor (_ folder: URL, _ files: [URL], _ failed: [String?]) -> Void
  ) -> Bool {
    let folder = parent.appendingPathComponent(UUID().uuidString)
    guard
      (try? FileManager.default.createDirectory(
        at: folder, withIntermediateDirectories: true, attributes: attributes)) != nil
    else { return false }
    receive(promises, into: folder, receiveFiles: receiveFiles) { done(folder, $0, $1) }
    return true
  }

  /// Receives the promised files into the folder and calls `done` on the main queue with the URLs of the files
  /// that arrived and what `removePartial` returns for each failed reader. The URLs are in the order of the promises.
  /// Each promise writes one file per promised type.
  private static func receive(
    _ promises: [NSFilePromiseReceiver], into folder: URL, receiveFiles: ReceiveFiles,
    then done: @escaping @MainActor (_ files: [URL], _ failed: [String?]) -> Void
  ) {
    let received = Received(expected: promises.map(\.fileTypes.count))
    let group = DispatchGroup()
    let queue = OperationQueue()
    for (index, promise) in promises.enumerated() {
      for _ in promise.fileTypes { group.enter() }
      receiveFiles(promise, folder, queue) { url, error in
        if received.add(url, failed: error != nil, at: index) { group.leave() }
      }
    }
    group.notify(queue: .main) {
      let (files, failedURLs) = received.result
      MainActor.assumeIsolated { done(files, failedURLs.map { removePartial($0, in: folder, keeping: files) }) }
    }
  }

  /// Deletes the file that a failed reader got and returns the file's name. A source can write part of a file before
  /// it fails. AppKit says to ignore the URL that a failed reader gets. Every promise writes into the same folder.
  /// The URL can therefore name another promise's file. It deletes nothing and returns nil when the file's parent is
  /// not the folder or the file is one of `files`. It compares files by device and inode. Two paths to one file
  /// therefore count as one file.
  private static func removePartial(_ url: URL, in folder: URL, keeping files: [URL]) -> String? {
    guard let folderID = FileID(folder), FileID(url.deletingLastPathComponent()) == folderID else { return nil }
    if let id = FileID(url) {
      guard !files.contains(where: { FileID($0) == id }) else { return nil }
      try? FileManager.default.removeItem(at: url)
    }
    return url.lastPathComponent
  }

  /// The device and inode of the file at a URL, without following a symbolic link.
  private struct FileID: Equatable {
    let device: Int
    let inode: Int

    init?(_ url: URL) {
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
        let device = attributes[.systemNumber] as? Int, let inode = attributes[.systemFileNumber] as? Int
      else { return nil }
      self.device = device
      self.inode = inode
    }
  }

  /// What each promise's reader got. The readers add to it from the operation queue's threads.
  private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private let expected: [Int]
    private var files: [[(url: URL, failed: Bool)]]

    init(expected: [Int]) {
      self.expected = expected
      files = Array(repeating: [], count: expected.count)
    }

    /// Adds the file and returns true, or returns false for a reader call beyond the count that the promise named.
    func add(_ url: URL, failed: Bool, at index: Int) -> Bool {
      lock.withLock {
        guard files[index].count < expected[index] else { return false }
        files[index].append((url, failed))
        return true
      }
    }

    /// The files that arrived and the URLs that the failed readers got, each in the order of the promises.
    var result: (files: [URL], failed: [URL]) {
      lock.withLock {
        let all = files.flatMap { $0 }
        return (all.filter { !$0.failed }.map(\.url), all.filter(\.failed).map(\.url))
      }
    }
  }
}
