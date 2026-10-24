import Foundation
import Testing
import HydrangeaCore

@testable import NucleicCore

@Suite struct TranscriptRenderIndexTests {
  private func event(_ kind: AgentEvent.Kind, seq: UInt64 = 0) -> AgentEvent {
    AgentEvent(
      sessionID: SessionID(rawValue: "index-session"), seq: seq,
      at: Date(timeIntervalSince1970: 1_750_000_000), backend: .claudeCode,
      nativeType: "test", kind: kind)
  }

  private func fixture() -> (url: URL, header: SessionHeader) {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("nucleic-index-tests-\(UUID().uuidString)/transcript.jsonl")
    let header = SessionHeader(
      sessionID: SessionID(rawValue: "index-session"), backend: .claudeCode,
      worktree: "/tmp/wt", createdAt: Date(timeIntervalSince1970: 1_750_000_000))
    return (url, header)
  }

  @Test func writerMaintainsBoundedIndexAndHydratesCanonicalRanges() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    let command = String(repeating: "echo x ", count: 1_000)
    let call = try await writer.append(
      event(
        .toolCallCompleted(
          ToolCall(
            toolCallID: "tool-1", name: "Bash", input: ["command": .string(command)]))))
    let largeResult = String(repeating: "r", count: 200_000) + "UNINDEXED-TAIL-SENTINEL"
    let result = try await writer.append(
      event(
        .toolResult(
          ToolResult(
            toolCallID: "tool-1", content: .string(largeResult), isError: false))))
    let reply = try await writer.append(
      event(
        .assistantText(
          TextChunk(
            messageID: "reply", text: "Finished", isPartial: false))))
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: 3)
    #expect(validation.header.schemaVersion == TranscriptRenderIndex.currentSchemaVersion)
    #expect(validation.header.transcriptID == header.sessionID)
    let batch = try reader.readReverseBatch(maximumRecords: 10)
    #expect(batch.nextByteOffset == nil)
    #expect(batch.records.map(\.sequence) == [1, 2, 3])

    let callRecord = try #require(batch.records.first { $0.sequence == call.seq })
    #expect(callRecord.kind == "toolCallCompleted")
    #expect(callRecord.toolCallID == "tool-1")
    #expect(callRecord.toolName == "Bash")
    #expect(callRecord.displayLabel == "hash")
    #expect(
      (callRecord.displayDetail?.utf8.count ?? 0)
        <= TranscriptRenderIndex.maximumDisplayDetailBytes)
    #expect(callRecord.payloadShape.kind == .object)
    #expect(callRecord.payloadShape.topLevelCount == 1)

    let resultRecord = try #require(batch.records.first { $0.sequence == result.seq })
    #expect(resultRecord.lifecycle.resultPresent)
    #expect(!resultRecord.lifecycle.isError)
    #expect(resultRecord.payloadShape.kind == .string)
    #expect(
      (resultRecord.plainTextExcerpt?.utf8.count ?? 0)
        <= TranscriptRenderIndex.maximumPlainTextExcerptBytes)
    #expect(try reader.hydrate(resultRecord) == result)
    #expect(try reader.hydrate(try #require(batch.records.last)) == reply)

    let preview = try reader.previewEvents(for: batch.records, validation: validation)
    guard case .toolResult(let previewResult) = preview[1].kind else {
      Issue.record("expected a tool-result preview skeleton")
      return
    }
    #expect(
      previewResult.content.stringValue?.utf8.count
        == TranscriptRenderIndex.maximumPlainTextExcerptBytes)
    #expect(preview[2] == reply)

    let canonicalBytes = try Data(contentsOf: url).count
    let indexData = try Data(contentsOf: TranscriptRenderIndex.url(for: url))
    #expect(indexData.count < canonicalBytes / 10)
    #expect(!String(decoding: indexData, as: UTF8.self).contains("UNINDEXED-TAIL-SENTINEL"))
  }

  @Test func reversePagingUsesIndexCursorsAndPreservesOrder() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    for index in 1...23 {
      try await writer.append(
        event(
          .assistantText(
            TextChunk(
              messageID: "m\(index)", text: "event \(index)", isPartial: false))))
    }
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    _ = try reader.validate(expectedLastSequence: 23)
    var offset: Int?
    var reconstructed: [TranscriptRenderIndex.Record] = []
    var sizes: [Int] = []
    repeat {
      let page = try reader.readReverseBatch(
        beforeByteOffset: offset, maximumRecords: 5,
        maximumEncodedBytes: 1_000_000)
      sizes.append(page.records.count)
      reconstructed.insert(contentsOf: page.records, at: 0)
      offset = page.nextByteOffset
    } while offset != nil

    #expect(sizes == [5, 5, 5, 5, 3])
    #expect(reconstructed.map(\.sequence) == Array(1...23).map(UInt64.init))
  }

  @Test func emptyTranscriptIndexValidatesWithoutARecord() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: 0)
    #expect(validation.lastSequence == 0)
    #expect(try reader.readReverseBatch().records.isEmpty)
  }

  @Test func staleIndexIsRejectedWhenCanonicalSizeChanges() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    try await writer.append(
      event(
        .assistantText(
          TextChunk(
            messageID: "m", text: "hello", isPartial: false))))
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    _ = try reader.validate(expectedLastSequence: 1)
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(" \n".utf8))
    try handle.close()
    #expect(throws: TranscriptRenderIndex.IndexError.self) {
      _ = try reader.validate(expectedLastSequence: 1)
    }
  }

  @Test func unsupportedSchemaAndCorruptRangesFailClosed() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    try await writer.append(
      event(.assistantText(TextChunk(messageID: "m", text: "hello", isPartial: false))))
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let record = try #require(try reader.readReverseBatch().records.last)
    let indexURL = TranscriptRenderIndex.url(for: url)
    let original = String(decoding: try Data(contentsOf: indexURL), as: UTF8.self)
    let futureSchema = original.replacingOccurrences(
      of: "\"schemaVersion\":1", with: "\"schemaVersion\":999")
    try Data(futureSchema.utf8).write(to: indexURL, options: .atomic)
    #expect(throws: TranscriptRenderIndex.IndexError.unsupportedSchema(999)) {
      _ = try reader.validate(expectedLastSequence: 1)
    }

    let corruptRange = original.replacingOccurrences(
      of: "\"canonicalByteLength\":\(record.canonicalByteLength)",
      with: "\"canonicalByteLength\":-1")
    try Data(corruptRange.utf8).write(to: indexURL, options: .atomic)
    #expect(throws: TranscriptRenderIndex.IndexError.self) {
      _ = try reader.validate(expectedLastSequence: 1)
    }
  }

  @Test func absentIndexRebuildsFromAlreadyDecodedEvents() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    try await writer.append(
      event(
        .assistantText(
          TextChunk(
            messageID: "m", text: "hello", isPartial: false))))
    try await writer.close()
    let decoded = try TranscriptReader(url: url).read().events

    try TranscriptRenderIndex.invalidate(for: url)
    #expect(!FileManager.default.fileExists(atPath: TranscriptRenderIndex.url(for: url).path))
    try TranscriptRenderIndex.rebuild(transcriptURL: url, events: decoded)

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    #expect(try reader.validate(expectedLastSequence: 1).lastSequence == 1)
    let record = try #require(try reader.readReverseBatch().records.first)
    #expect(try reader.hydrate(record) == decoded[0])
  }

  @Test func reopenedWriterContinuesAValidatedIndex() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let firstWriter = try TranscriptWriter.appOwned(url: url, header: header)
    try await firstWriter.append(
      event(.assistantText(TextChunk(messageID: "m1", text: "one", isPartial: false))))
    try await firstWriter.close()

    let resumedWriter = try TranscriptWriter.appOwned(appendingTo: url, lastSeq: 1)
    try await resumedWriter.append(
      event(.assistantText(TextChunk(messageID: "m2", text: "two", isPartial: false))))
    try await resumedWriter.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    #expect(try reader.validate(expectedLastSequence: 2).lastSequence == 2)
    let records = try reader.readReverseBatch(maximumRecords: 10).records
    #expect(records.map(\.sequence) == [1, 2])
    #expect(
      try records.map { try reader.hydrate($0) }
        == TranscriptReader(url: url).read().events)
  }

  @Test func truncateRebuildsIndexForNewEpochAndOffsets() async throws {
    let (url, originalHeader) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: originalHeader)
    var appended: [AgentEvent] = []
    for index in 1...5 {
      appended.append(
        try await writer.append(
          event(
            .assistantText(
              TextChunk(
                messageID: "m\(index)", text: "event \(index)", isPartial: false)))))
    }
    var revertedHeader = originalHeader
    revertedHeader.revertEpoch = 1
    try await writer.truncate(to: Array(appended.prefix(3)), header: revertedHeader)
    try await writer.append(
      event(
        .assistantText(
          TextChunk(
            messageID: "replacement", text: "new", isPartial: false))))
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: 4)
    #expect(validation.header.revertEpoch == 1)
    let records = try reader.readReverseBatch(maximumRecords: 10).records
    #expect(records.map(\.sequence) == [1, 2, 3, 4])
    let canonical = try TranscriptReader(url: url).read().events
    #expect(try records.map { try reader.hydrate($0) } == canonical)
  }

  @Test func canonicalHeaderRewriteInvalidatesDerivedIndex() async throws {
    let (url, originalHeader) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: originalHeader)
    try await writer.append(
      event(
        .assistantText(
          TextChunk(
            messageID: "m", text: "hello", isPartial: false))))
    try await writer.close()
    #expect(FileManager.default.fileExists(atPath: TranscriptRenderIndex.url(for: url).path))

    let replacement = TranscriptHeaderRewriter.destinationHeader(
      from: originalHeader, worktree: "/new/worktree",
      nativeTranscriptPath: nil, backendSessionID: nil)
    try TranscriptHeaderRewriter.rewrite(at: url, to: replacement)

    #expect(!FileManager.default.fileExists(atPath: TranscriptRenderIndex.url(for: url).path))
    #expect(
      !FileManager.default.fileExists(
        atPath: TranscriptRenderIndex.settledHistoryURL(for: url).path))
    #expect(try TranscriptReader(url: url).read().events.count == 1)
  }

  @Test func settledHistoryCoalescesObsoleteDeltasAndReadsOnlyTheTail() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    try await writer.append(
      event(.userText(TextChunk(messageID: "user-1", text: "Go", isPartial: false))))
    for index in 0..<1_000 {
      try await writer.append(
        event(.assistantText(TextChunk(
          messageID: "answer-1", text: "\(index),", isPartial: true))))
    }
    let finalText = String(repeating: "The finalized answer. ", count: 4_000)
    try await writer.append(
      event(.assistantText(TextChunk(
        messageID: "answer-1", text: finalText, isPartial: false))))
    _ = try await writer.append(
      event(.runFinished(RunFinished(outcome: .completed))))
    try await writer.append(
      event(.userText(TextChunk(messageID: "user-2", text: "Again", isPartial: false))))
    try await writer.append(
      event(.assistantText(TextChunk(
        messageID: "answer-2", text: "Second answer", isPartial: false))))
    let finished = try await writer.append(
      event(.runFinished(RunFinished(outcome: .completed))))
    let tail = try await writer.append(
      event(.userText(TextChunk(messageID: "user-3", text: "One more", isPartial: false))))
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: tail.seq)
    let settled = try #require(try reader.readSettledHistory(validation: validation))
    #expect(settled.watermarkSequence == finished.seq)
    #expect(settled.events.count < 10)
    let answer = try #require(settled.events.first { event in
      if case .assistantText = event.kind { return true }
      return false
    })
    guard case .assistantText(let chunk) = answer.kind else {
      Issue.record("expected compact assistant text")
      return
    }
    #expect(chunk.text == finalText)
    #expect(!chunk.isPartial)

    let suffix = try reader.readForwardBatch(
      startingAtByteOffset: settled.renderIndexByteOffset,
      maximumRecords: 10, maximumEncodedBytes: 1_000_000)
    #expect(suffix.records.map(\.sequence) == [tail.seq])
    #expect(suffix.nextByteOffset == nil)

    let canonical = try TranscriptReader(url: url).read().events
    let reference = TranscriptProjection.items(canonical, worktreeRoot: nil)
    let projector = IncrementalTranscriptProjection()
    projector.setSettledPrefix(settled)
    let projected = projector.update(events: [tail], worktreeRoot: nil)
    #expect(projected.items == reference.items)
    #expect(projected.lockLines == reference.lockLines)
    let rootedSeeded = projector.update(events: [tail], worktreeRoot: "/tmp/wt")
    let rootedReference = TranscriptProjection.items(canonical, worktreeRoot: "/tmp/wt")
    #expect(rootedSeeded.items == rootedReference.items)
    #expect(rootedSeeded.lockLines == rootedReference.lockLines)
    projector.setSettledPrefix(nil)
    let canonicalFallback = projector.update(events: canonical, worktreeRoot: "/tmp/wt")
    #expect(canonicalFallback.items == rootedReference.items)
    #expect(canonicalFallback.lockLines == rootedReference.lockLines)
  }

  @Test func settledHistoryKeepsLargeToolBodiesOutOfTheCheckpoint() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    let inputSentinel = "UNSETTLED-INPUT-SENTINEL"
    let resultSentinel = "UNSETTLED-RESULT-SENTINEL"
    try await writer.append(event(.toolCallCompleted(ToolCall(
      toolCallID: "large-tool", name: "Write",
      input: ["file_path": .string("/tmp/large"),
              "content": .string(String(repeating: "i", count: 100_000) + inputSentinel)]))))
    try await writer.append(event(.toolResult(ToolResult(
      toolCallID: "large-tool",
      content: .string(String(repeating: "o", count: 200_000) + resultSentinel),
      isError: false))))
    let finished = try await writer.append(
      event(.runFinished(RunFinished(outcome: .completed))))
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: finished.seq)
    let settled = try #require(try reader.readSettledHistory(validation: validation))
    let encoded = try Data(contentsOf: TranscriptRenderIndex.settledHistoryURL(for: url))
    let canonicalSize = try Data(contentsOf: url).count
    let encodedText = String(decoding: encoded, as: UTF8.self)
    #expect(!encodedText.contains(inputSentinel))
    #expect(!encodedText.contains(resultSentinel))
    #expect(encoded.count < canonicalSize / 20)

    let items = TranscriptProjection.items(settled.events)
    let tool = try #require(items.first { item in
      if case .tool = item { return true }
      return false
    })
    guard case .tool(_, let call, let result, let isFinished, _) = tool else {
      Issue.record("expected compact tool")
      return
    }
    #expect(call.toolCallID == "large-tool")
    #expect(isFinished)
    #expect((result?.content.stringValue?.utf8.count ?? 0)
      <= TranscriptRenderIndex.maximumPlainTextExcerptBytes)

    let canonical = try TranscriptReader(url: url).read().events
    let hydrated = settled.hydratingToolPayloads(from: canonical)
    #expect(hydrated.canonicalToolPayloadsHydrated)
    let hydratedItems = TranscriptProjection.items(hydrated.events)
    #expect(hydratedItems == TranscriptProjection.items(canonical))
    guard case .tool(_, let hydratedCall, let hydratedResult, _, _) = hydratedItems[0] else {
      Issue.record("expected hydrated tool")
      return
    }
    #expect(hydratedCall.input["content"]?.stringValue?.hasSuffix(inputSentinel) == true)
    #expect(hydratedResult?.content.stringValue?.hasSuffix(resultSentinel) == true)
  }

  @Test func staleSettledCursorFailsClosedWithoutInvalidatingCanonicalHistory() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    try await writer.append(
      event(.assistantText(TextChunk(messageID: "m", text: "done", isPartial: false))))
    let finished = try await writer.append(
      event(.runFinished(RunFinished(outcome: .completed))))
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: finished.seq)
    let settled = try #require(try reader.readSettledHistory(validation: validation))
    let snapshotURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    let original = String(decoding: try Data(contentsOf: snapshotURL), as: UTF8.self)
    let stale = original.replacingOccurrences(
      of: "\"renderIndexByteEndOffset\":\(settled.renderIndexByteOffset)",
      with: "\"renderIndexByteEndOffset\":\(settled.renderIndexByteOffset - 1)")
    try Data(stale.utf8).write(to: snapshotURL, options: .atomic)

    #expect(throws: TranscriptRenderIndex.IndexError.self) {
      _ = try reader.readSettledHistory(validation: validation)
    }
    #expect(try TranscriptReader(url: url).read().events.last?.seq == finished.seq)
    #expect(try reader.validate(expectedLastSequence: finished.seq).lastSequence == finished.seq)
  }

  @Test func missingSettledHistoryRebuildsFromDecodedEvents() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    try await writer.append(
      event(.assistantText(TextChunk(messageID: "m", text: "done", isPartial: false))))
    let finished = try await writer.append(
      event(.runFinished(RunFinished(outcome: .completed))))
    try await writer.close()
    let events = try TranscriptReader(url: url).read().events

    try TranscriptRenderIndex.invalidateSettledHistory(for: url)
    try TranscriptRenderIndex.rebuildSettledHistory(transcriptURL: url, events: events)

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: finished.seq)
    let settled = try #require(try reader.readSettledHistory(validation: validation))
    #expect(settled.watermarkSequence == finished.seq)
    #expect(settled.events.contains { event in
      if case .assistantText(let chunk) = event.kind { return chunk.text == "done" }
      return false
    })
  }

  @Test func sequenceDiscontinuityDisablesOnlyTheSettledCheckpoint() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    try await writer.appendVerbatim(event(
      .assistantText(TextChunk(messageID: "m1", text: "one", isPartial: false)), seq: 1))
    try await writer.appendVerbatim(event(
      .assistantText(TextChunk(messageID: "m3", text: "three", isPartial: false)), seq: 3))
    let finished = try await writer.append(
      event(.runFinished(RunFinished(outcome: .completed))))
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: finished.seq)
    #expect(try reader.readSettledHistory(validation: validation) == nil)
    #expect(try TranscriptReader(url: url).read().events.map(\.seq) == [1, 3, 4])
    #expect(try reader.readReverseBatch(maximumRecords: 10).records.map(\.sequence) == [1, 3, 4])
  }

  /// Paths of this process's open descriptors that live under `directory`. Resolved by path (the
  /// per-test UUID directory) rather than counted, so parallel tests' descriptors cannot perturb it.
  private func openDescriptorFileNames(under directory: URL) -> [String] {
    let marker = directory.lastPathComponent
    var names: [String] = []
    #if canImport(Darwin)
    let listing = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []
    for entry in listing {
      guard let fd = Int32(entry) else { continue }
      var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
      guard fcntl(fd, F_GETPATH, &buffer) != -1 else { continue }
      let path = String(cString: buffer)
      if path.contains(marker) { names.append((path as NSString).lastPathComponent) }
    }
    #else
    let listing = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? []
    for entry in listing {
      guard
        let path = try? FileManager.default.destinationOfSymbolicLink(
          atPath: "/proc/self/fd/\(entry)")
      else { continue }
      if path.contains(marker) { names.append((path as NSString).lastPathComponent) }
    }
    #endif
    return names.sorted()
  }

  @Test func renderIndexDescriptorsAreReleasedAtTheDurabilityPoint() async throws {
    let (url, header) = fixture()
    let directory = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: directory) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    for index in 1...20 {
      try await writer.append(
        event(
          .assistantText(
            TextChunk(messageID: "m\(index)", text: "event \(index)", isPartial: false))))
    }
    try await writer.append(event(.runFinished(RunFinished(outcome: .completed))))
    try await writer.sync()

    // Only the canonical transcript stays open; neither derived sidecar pins a descriptor.
    #expect(openDescriptorFileNames(under: directory) == ["transcript.jsonl"])

    // The lazy reopen after the release keeps appending to the same files...
    try await writer.append(
      event(.assistantText(TextChunk(messageID: "after", text: "after sync", isPartial: false))))
    try await writer.sync()
    #expect(openDescriptorFileNames(under: directory) == ["transcript.jsonl"])
    try await writer.close()
    #expect(openDescriptorFileNames(under: directory).isEmpty)

    // ...and the sidecars it wrote across the released descriptors are intact.
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    #expect(try reader.validate(expectedLastSequence: 22).lastSequence == 22)
    #expect(FileManager.default.fileExists(atPath: TranscriptRenderIndex.url(for: url).path))
    #expect(
      FileManager.default.fileExists(atPath: TranscriptRenderIndex.settledHistoryURL(for: url).path))
  }

  @Test func invalidatedIndexIsNotResurrectedByALaterAppend() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    try await writer.append(
      event(.assistantText(TextChunk(messageID: "m1", text: "one", isPartial: false))))
    // Release the sidecar descriptors, then delete the sidecars out from under the writer.
    try await writer.sync()
    try TranscriptRenderIndex.invalidate(for: url)

    // Reopening without O_CREAT fails with ENOENT instead of recreating a headerless file; the
    // writer disables its derived index and keeps appending canonically.
    try await writer.append(
      event(.assistantText(TextChunk(messageID: "m2", text: "two", isPartial: false))))
    try await writer.append(event(.runFinished(RunFinished(outcome: .completed))))
    try await writer.sync()
    try await writer.close()

    #expect(!FileManager.default.fileExists(atPath: TranscriptRenderIndex.url(for: url).path))
    #expect(
      !FileManager.default.fileExists(atPath: TranscriptRenderIndex.settledHistoryURL(for: url).path))
    #expect(try TranscriptReader(url: url).read().events.map(\.seq) == [1, 2, 3])
  }

  @Test func settledHistoryAppendsAcrossReopenedDescriptors() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    let writer = try TranscriptWriter.appOwned(url: url, header: header)

    try await writer.append(
      event(.assistantText(TextChunk(messageID: "t1", text: "turn one", isPartial: false))))
    let firstFinish = try await writer.append(
      event(.runFinished(RunFinished(outcome: .completed))))
    try await writer.sync()
    let afterFirstTurn = try Data(contentsOf: settledURL)

    try await writer.append(
      event(.assistantText(TextChunk(messageID: "t2", text: "turn two", isPartial: false))))
    let secondFinish = try await writer.append(
      event(.runFinished(RunFinished(outcome: .completed))))
    try await writer.sync()
    try await writer.close()
    let afterSecondTurn = try Data(contentsOf: settledURL)

    // The second chunk was appended after the descriptor was released: the first chunk's bytes are
    // untouched and exactly one new line follows them.
    #expect(afterSecondTurn.starts(with: afterFirstTurn))
    let lineCount: (Data) -> Int = { $0.filter { $0 == 0x0A }.count }
    #expect(lineCount(afterFirstTurn) == 2)  // header + turn one
    #expect(lineCount(afterSecondTurn) == 3)  // header + turn one + turn two

    let events = try TranscriptReader(url: url).read().events
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let settled = try #require(try reader.readSettledHistory(coveredBy: events))
    #expect(settled.watermarkSequence == secondFinish.seq)
    #expect(secondFinish.seq > firstFinish.seq)
    let texts = settled.events.compactMap { event -> String? in
      if case .assistantText(let chunk) = event.kind { return chunk.text }
      return nil
    }
    #expect(texts.contains("turn one"))
    #expect(texts.contains("turn two"))
  }
}
