import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public actor SessionScanner {
  private static let timestampPrefix = Data("{\"timestamp\":\"".utf8)
  private static let newline = Data([0x0A])

  private struct FileCursor: Sendable {
    var offset: UInt64 = 0
    var remainder = Data()
    var parserState = TokenParserState()
    var lastModified = Date.distantPast
  }

  private struct SessionFile: Sendable {
    let url: URL
    let size: UInt64
    let modifiedAt: Date
  }

  public let codexHome: URL
  public let sessionsRoot: URL

  private let fileManager: FileManager
  private let calendar: Calendar
  private let activeFileHorizon: TimeInterval
  private let readChunkSize = 1_048_576
  private let markerOverlapSize = 4_096
  private var cursors: [URL: FileCursor] = [:]
  private var seenDeduplicationKeys: [String: Date] = [:]
  private var events: [UsageEvent] = []
  private var malformedRelevantLines = 0
  private var cachedFiles: [URL: SessionFile] = [:]
  private var knownDirMtimes: [String: Date] = [:]
  private var eventWatcher: DirectoryEventWatcher?
  private var lastFullScanAt: Date = .distantPast
  private let safetyRescanInterval: TimeInterval = 60.0
  private let activeStatWindow: TimeInterval = 5 * 60
  private let useFSEvents: Bool

  public init(
    codexHome: URL = SessionScanner.defaultCodexHome(),
    calendar: Calendar = .current,
    activeFileHorizon: TimeInterval = 65 * 60,
    fileManager: FileManager = .default,
    useFSEvents: Bool = true
  ) {
    self.codexHome = codexHome
    sessionsRoot = codexHome.appendingPathComponent("sessions", isDirectory: true)
    self.calendar = calendar
    self.activeFileHorizon = activeFileHorizon
    self.fileManager = fileManager
    self.useFSEvents = useFSEvents
  }

  public static func defaultCodexHome(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> URL {
    if let configured = environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
      !configured.isEmpty
    {
      return URL(
        fileURLWithPath: NSString(string: configured).expandingTildeInPath, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      ".codex", isDirectory: true)
  }

  public func refresh(now: Date = Date()) -> UsageSnapshot {
    refreshResult(now: now).snapshot
  }

  func refreshResult(now: Date = Date()) -> SourceScanResult {
    var isDirectory: ObjCBool = false
    guard fileManager.fileExists(atPath: sessionsRoot.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      return SourceScanResult(
        events: [],
        activeSessions: 0,
        malformedRelevantLines: malformedRelevantLines,
        status: .sessionsDirectoryMissing,
        snapshot: .empty(at: now, status: .sessionsDirectoryMissing)
      )
    }

    do {
      let retentionStart = now.addingTimeInterval(-65 * 60)
      let files = try discoverSessionFilesFast(now: now)
      for file in files {
        try readAppendedContent(from: file, retentionStart: retentionStart)
      }

      events.removeAll { $0.timestamp < retentionStart }
      seenDeduplicationKeys = seenDeduplicationKeys.filter { $0.value >= retentionStart }
      let activeStart = now.addingTimeInterval(-2 * 60)
      let activeSessions = Set(cachedFiles.values.filter { $0.modifiedAt >= activeStart }.map(\.url)).count

      let snapshot = UsageMetricsCalculator.snapshot(
        events: events,
        now: now,
        activeSessions: activeSessions,
        malformedRelevantLines: malformedRelevantLines
      )
      return SourceScanResult(
        events: events,
        activeSessions: activeSessions,
        malformedRelevantLines: malformedRelevantLines,
        status: .ready,
        snapshot: snapshot
      )
    } catch {
      let snapshot = UsageSnapshot(
        generatedAt: now,
        oneMinute: .empty(windowSeconds: 60),
        fiveMinutes: .empty(windowSeconds: 300),
        thirtyMinutes: .empty(windowSeconds: 1_800),
        oneHour: .empty(windowSeconds: 3_600),
        activeSessions: 0,
        malformedRelevantLines: malformedRelevantLines,
        status: .readFailed
      )
      return SourceScanResult(
        events: [],
        activeSessions: 0,
        malformedRelevantLines: malformedRelevantLines,
        status: .readFailed,
        snapshot: snapshot
      )
    }
  }

  private func posixStat(_ path: String) -> (size: UInt64, modifiedAt: Date)? {
    #if os(macOS)
    var st = Darwin.stat()
    #else
    var st = Glibc.stat()
    #endif
    guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
    #if os(macOS)
    let secs = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
    #else
    let secs = TimeInterval(st.st_mtim.tv_sec) + TimeInterval(st.st_mtim.tv_nsec) / 1_000_000_000.0
    #endif
    return (UInt64(max(st.st_size, 0)), Date(timeIntervalSince1970: secs))
  }

  private func directoryMtime(_ path: String) -> Date? {
    #if os(macOS)
    var st = Darwin.stat()
    #else
    var st = Glibc.stat()
    #endif
    guard stat(path, &st) == 0 else { return nil }
    #if os(macOS)
    let secs = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
    #else
    let secs = TimeInterval(st.st_mtim.tv_sec) + TimeInterval(st.st_mtim.tv_nsec) / 1_000_000_000.0
    #endif
    return Date(timeIntervalSince1970: secs)
  }

  private func snapshotDirectoryMtimes(for files: [SessionFile]) -> [String: Date] {
    var map: [String: Date] = [:]
    var dirs: Set<String> = [sessionsRoot.standardizedFileURL.path]
    for f in files {
      var cur = f.url.deletingLastPathComponent().standardizedFileURL
      while cur.path.hasPrefix(sessionsRoot.standardizedFileURL.path) {
        dirs.insert(cur.path)
        if cur.path == sessionsRoot.standardizedFileURL.path { break }
        cur = cur.deletingLastPathComponent()
      }
    }
    for dir in dirs {
      if let mt = directoryMtime(dir) {
        map[dir] = mt
      }
    }
    return map
  }

  private func discoverSessionFilesFast(now: Date) throws -> [SessionFile] {
    guard useFSEvents else {
      let full = try discoverSessionFiles(now: now)
      cachedFiles = Dictionary(uniqueKeysWithValues: full.map { ($0.url, $0) })
      return full
    }
    if eventWatcher == nil {
      let watcher = DirectoryEventWatcher(roots: [sessionsRoot])
      watcher.start()
      eventWatcher = watcher
    }
    let drain = eventWatcher!.drain()
    let needsSafetySweep = now.timeIntervalSince(lastFullScanAt) >= safetyRescanInterval
    var dirChanged = false
    // On small trees (<=16 dirs), verify directory mtimes synchronously for 0ms test visibility;
    // on large trees (>16 dirs), trust FSEventStream + 60s safety sweep for O(1) idle ticks.
    if !knownDirMtimes.isEmpty && knownDirMtimes.count <= 16 && !drain.needsFullRescan && !needsSafetySweep {
      for (dir, prevMtime) in knownDirMtimes {
        if directoryMtime(dir) != prevMtime {
          dirChanged = true
          break
        }
      }
    }
    if knownDirMtimes.isEmpty || !drain.healthy || drain.needsFullRescan || needsSafetySweep || dirChanged {
      let full = try discoverSessionFiles(now: now)
      cachedFiles = Dictionary(uniqueKeysWithValues: full.map { ($0.url, $0) })
      knownDirMtimes = snapshotDirectoryMtimes(for: full)
      lastFullScanAt = now
      return full
    }

    // Hybrid steady-state fast path: stat only FSEvents dirty paths + recently active files (O(active)).
    let cutoff = now.addingTimeInterval(-activeFileHorizon)
    let activeStatCutoff = now.addingTimeInterval(-activeStatWindow)
    var candidatePaths: Set<URL> = []
    for rawPath in drain.dirtyPaths where rawPath.hasSuffix(".jsonl") {
      candidatePaths.insert(URL(fileURLWithPath: rawPath).standardizedFileURL)
    }
    for (url, sf) in cachedFiles {
      if sf.modifiedAt < cutoff && cursors[url] == nil {
        cachedFiles.removeValue(forKey: url)
        continue
      }
      if sf.modifiedAt >= activeStatCutoff {
        candidatePaths.insert(url)
      }
    }
    if candidatePaths.isEmpty {
      return []
    }
    var changed: [SessionFile] = []
    for url in candidatePaths {
      guard let info = posixStat(url.path) else {
        cachedFiles.removeValue(forKey: url)
        continue
      }
      if let prev = cachedFiles[url], prev.size == info.size, prev.modifiedAt == info.modifiedAt {
        continue
      }
      let sf = SessionFile(url: url, size: info.size, modifiedAt: info.modifiedAt)
      cachedFiles[url] = sf
      changed.append(sf)
    }
    return changed.sorted { $0.url.path < $1.url.path }
  }

  private func discoverSessionFiles(now: Date) throws -> [SessionFile] {
    let cutoff = now.addingTimeInterval(-activeFileHorizon)
    var files: [SessionFile] = []
    let resourceKeys: Set<URLResourceKey> = [
      .contentModificationDateKey, .fileSizeKey, .isRegularFileKey,
    ]
    guard
      let enumerator = fileManager.enumerator(
        at: sessionsRoot,
        includingPropertiesForKeys: Array(resourceKeys),
        options: [.skipsHiddenFiles, .skipsPackageDescendants]
      )
    else {
      return files
    }

    for case let url as URL in enumerator where url.pathExtension == "jsonl" {
      let values = try url.resourceValues(forKeys: resourceKeys)
      guard values.isRegularFile == true else { continue }
      let modifiedAt = values.contentModificationDate ?? .distantPast
      guard modifiedAt >= cutoff || cursors[url] != nil else { continue }
      files.append(
        SessionFile(
          url: url,
          size: UInt64(max(values.fileSize ?? 0, 0)),
          modifiedAt: modifiedAt
        )
      )
    }

    return files.sorted { $0.url.path < $1.url.path }
  }

  private func readAppendedContent(from file: SessionFile, retentionStart: Date) throws {
    var cursor = cursors[file.url] ?? FileCursor()
    if file.size < cursor.offset {
      cursor = FileCursor()
    }

    guard file.size > cursor.offset else {
      cursor.lastModified = file.modifiedAt
      cursors[file.url] = cursor
      return
    }

    let handle = try FileHandle(forReadingFrom: file.url)
    defer { try? handle.close() }
    try handle.seek(toOffset: cursor.offset)
    let fallbackSessionID = file.url.deletingPathExtension().lastPathComponent
    let minimumTimestamp = retentionStart.addingTimeInterval(-2).formatted(.iso8601)

    while true {
      let appended = try autoreleasepool {
        try handle.read(upToCount: readChunkSize)
      }
      guard let appended, !appended.isEmpty else { break }

      autoreleasepool {
        var combined = cursor.remainder
        combined.append(appended)
        let split = splitRelevantCompleteLines(combined, minimumTimestamp: minimumTimestamp)
        cursor.remainder = split.remainder

        let batch = TokenEventParser.parse(
          lines: split.lines,
          state: &cursor.parserState,
          fallbackSessionID: fallbackSessionID
        )
        malformedRelevantLines += batch.malformedRelevantLines

        for event in batch.events where event.timestamp >= retentionStart {
          if seenDeduplicationKeys[event.deduplicationKey] == nil {
            seenDeduplicationKeys[event.deduplicationKey] = event.timestamp
            events.append(event)
          }
        }
      }
    }

    cursor.offset = file.size
    cursor.lastModified = file.modifiedAt
    cursors[file.url] = cursor
  }

  private func splitRelevantCompleteLines(
    _ data: Data,
    minimumTimestamp: String
  ) -> (lines: [Data], remainder: Data) {
    guard let finalNewline = data.lastIndex(of: 0x0A) else {
      return ([], retainedIncompleteLine(data))
    }

    let completeEnd = data.index(after: finalNewline)
    let completeRange = data.startIndex..<completeEnd
    var lineStarts: Set<Data.Index> = []

    for marker in TokenEventParser.relevantMarkers {
      var searchStart = completeRange.lowerBound
      while searchStart < completeRange.upperBound,
        let match = data.range(
          of: marker,
          options: [],
          in: searchStart..<completeRange.upperBound
        )
      {
        let lineStart =
          data.range(
            of: Self.newline,
            options: .backwards,
            in: data.startIndex..<match.lowerBound
          )?.upperBound ?? data.startIndex
        lineStarts.insert(lineStart)
        searchStart = match.upperBound
      }
    }

    let lines = lineStarts.sorted().compactMap { start -> Data? in
      guard
        let end = data.range(
          of: Self.newline,
          options: [],
          in: start..<completeEnd
        )?.lowerBound, start < end
      else {
        return nil
      }
      let line = Data(data[start..<end])
      return eventMayBeRecent(line, minimumTimestamp: minimumTimestamp) ? line : nil
    }
    let remainder =
      completeEnd < data.endIndex
      ? retainedIncompleteLine(data[completeEnd...])
      : Data()
    return (lines, remainder)
  }

  private func retainedIncompleteLine(_ data: Data) -> Data {
    if TokenEventParser.relevantMarkers.contains(where: { data.range(of: $0) != nil }) {
      return data
    }
    guard data.count > markerOverlapSize else { return data }
    return Data(data.suffix(markerOverlapSize))
  }

  private func eventMayBeRecent(_ line: Data, minimumTimestamp: String) -> Bool {
    guard line.starts(with: Self.timestampPrefix) else { return true }
    let start = line.index(line.startIndex, offsetBy: Self.timestampPrefix.count)
    guard let end = line[start...].firstIndex(of: 0x22) else { return true }
    let timestamp = String(decoding: line[start..<end], as: UTF8.self)
    return timestamp >= minimumTimestamp
  }
}
