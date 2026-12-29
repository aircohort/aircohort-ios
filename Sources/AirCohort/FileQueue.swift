import Foundation

/// One queued record with the identity it was captured under.
/// A batch names one installation and one external ID, so records batch by identity.
struct QueueItem: Codable, Sendable, Equatable {
  var record: [String: JSONValue]
  var installationId: String
  var externalId: String?
  /// Record `occurredAt` as Unix seconds; used for the 7-day expiry.
  var capturedAt: Double
  /// Serialized record size, the unit of the 8 KiB record limit, the 1 MiB queue cap, and the body budget.
  var bytes: Int

  enum CodingKeys: String, CodingKey { case record, installationId, externalId, capturedAt }

  init(record: [String: JSONValue], installationId: String, externalId: String?, capturedAt: Double) {
    self.record = record
    self.installationId = installationId
    self.externalId = externalId
    self.capturedAt = capturedAt
    bytes = JSON.data(record)?.count ?? 0
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      record: try container.decode([String: JSONValue].self, forKey: .record),
      installationId: try container.decode(String.self, forKey: .installationId),
      externalId: try container.decodeIfPresent(String.self, forKey: .externalId),
      capturedAt: try container.decode(Double.self, forKey: .capturedAt)
    )
  }

  var eventId: String? {
    if case let .string(value) = record["eventId"] { return value }
    return nil
  }

  var kind: String? {
    if case let .string(value) = record["kind"] { return value }
    return nil
  }
}

/// Append-only JSON-lines file in Application Support.
/// Enqueue appends one line. Removal rewrites the file atomically.
/// A torn last line from a crash is skipped on load.
final class FileQueue: @unchecked Sendable {
  let fileURL: URL
  private let fileManager = FileManager.default

  init(directory: URL) {
    fileURL = directory.appendingPathComponent("queue.jsonl")
  }

  func load() -> [QueueItem] {
    guard let data = try? Data(contentsOf: fileURL) else { return [] }
    var items: [QueueItem] = []
    for line in data.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
      if let item = JSON.decode(QueueItem.self, from: Data(line)) { items.append(item) }
    }
    return items
  }

  func append(_ items: [QueueItem]) {
    guard !items.isEmpty else { return }
    var data = Data()
    for item in items {
      guard let line = JSON.data(item) else { continue }
      data.append(line)
      data.append(UInt8(ascii: "\n"))
    }
    prepareDirectory()
    if let handle = try? FileHandle(forWritingTo: fileURL) {
      defer { try? handle.close() }
      do {
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        return
      } catch {}
    }
    // No file yet, or the handle failed: fall back to an atomic rewrite with the existing lines.
    var existing = (try? Data(contentsOf: fileURL)) ?? Data()
    if let last = existing.last, last != UInt8(ascii: "\n") { existing.append(UInt8(ascii: "\n")) }
    existing.append(data)
    write(existing)
  }

  /// Count of full-file rewrites; tests bound it to keep capture off the slow path.
  private(set) var rewriteCount = 0

  func replaceAll(_ items: [QueueItem]) {
    rewriteCount += 1
    if items.isEmpty { purge(); return }
    var data = Data()
    for item in items {
      guard let line = JSON.data(item) else { continue }
      data.append(line)
      data.append(UInt8(ascii: "\n"))
    }
    prepareDirectory()
    write(data)
  }

  func purge() {
    try? fileManager.removeItem(at: fileURL)
  }

  private func write(_ data: Data) {
    #if os(iOS) || os(tvOS) || os(watchOS)
      // Background flushes after the first unlock must still read and write the queue.
      try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    #else
      try? data.write(to: fileURL, options: .atomic)
    #endif
  }

  private func prepareDirectory() {
    var directory = fileURL.deletingLastPathComponent()
    guard !fileManager.fileExists(atPath: directory.path) else { return }
    try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    // The queue belongs to this device installation; a backup restore must not resend it elsewhere.
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? directory.setResourceValues(values)
  }
}
