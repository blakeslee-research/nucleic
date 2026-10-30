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

/// Incident S1, D7 at the hydrate seam: `prepareSession` loads the history around every kind of
/// damage, the render index it rebuilds has one record per event, the writer's tail repair makes
/// that index validate, and the next launch rebuilds the settled history.
@Suite struct TranscriptToleranceHydrateTests {
  enum Anomaly: String, CaseIterable, Sendable {
    case unknownKind, corruptLine, gluedEvent, tornTail, finalLineWithoutNewline

    var damagesTheTail: Bool { self == .tornTail || self == .finalLineWithoutNewline }
  }

  private let sid = SessionID(rawValue: "index-session")

  private var header: SessionHeader {
    SessionHeader(
      sessionID: sid, backend: .claudeCode, worktree: "/tmp/wt",
      createdAt: Date(timeIntervalSince1970: 1_750_000_000))
  }

  private func event(_ seq: UInt64, _ kind: AgentEvent.Kind) -> AgentEvent {
    AgentEvent(
      sessionID: sid, seq: seq, at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
      backend: .claudeCode, nativeType: "test", kind: kind)
  }

  /// One complete turn: user prompt, reply, `runFinished`.
  private func turn(from seq: UInt64, _ label: String) -> [AgentEvent] {
    [
      event(seq, .userText(TextChunk(messageID: "u\(seq)", text: "ask \(label)", isPartial: false))),
      event(seq + 1, .assistantText(TextChunk(messageID: "a\(seq)", text: "turn \(label)", isPartial: false))),
      event(seq + 2, .runFinished(RunFinished(outcome: .completed))),
    ]
  }

  private func line(_ value: some Encodable) throws -> Data {
    try TranscriptRenderIndex.makeEncoder().encode(value)
  }

  private func lines(_ events: [AgentEvent]) throws -> Data {
    var out = Data()
    for event in events {
      out.append(try line(event))
      out.append(0x0A)
    }
    return out
  }

  /// Header and turn one (seq 1–3), the anomaly, then turn two. Returns the seqs a tolerant read
  /// must produce and the seq of the last `runFinished`.
  private func write(_ anomaly: Anomaly, to url: URL) throws -> (seqs: [UInt64], lastFinish: UInt64) {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var bytes = try line(header) + Data([0x0A]) + lines(turn(from: 1, "one"))
    switch anomaly {
    case .unknownKind:
      var future = try JSONSerialization.jsonObject(
        with: line(event(4, .note(NoteEvent(text: "x"))))) as! [String: Any]
      future["kind"] = ["type": "futureKind", "stepIndex": 0]
      bytes += try JSONSerialization.data(withJSONObject: future, options: [.sortedKeys])
      bytes += try Data([0x0A]) + lines(turn(from: 5, "two"))
      return try finish(bytes, url, Array(1...7), 7)
    case .corruptLine:
      bytes += try Data("\u{0}\u{0}not an event\n".utf8) + lines(turn(from: 4, "two"))
      return try finish(bytes, url, Array(1...6), 6)
    case .gluedEvent:
      let lost = try line(event(4, .assistantText(TextChunk(messageID: "lost", text: "lost", isPartial: true))))
      bytes += try Data(lost.prefix(lost.count / 2)) + lines(turn(from: 4, "two"))
      return try finish(bytes, url, Array(1...6), 6)
    case .tornTail:
      let next = try line(event(7, .userText(TextChunk(messageID: "u7", text: "ask three", isPartial: false))))
      bytes += try lines(turn(from: 4, "two")) + Data(next.prefix(next.count - 9))
      return try finish(bytes, url, Array(1...6), 6)
    case .finalLineWithoutNewline:
      bytes += try lines(turn(from: 4, "two"))
      bytes.removeLast()
      return try finish(bytes, url, Array(1...6), 6)
    }
  }

  private func finish(
    _ bytes: Data, _ url: URL, _ seqs: [UInt64], _ lastFinish: UInt64
  ) throws -> (seqs: [UInt64], lastFinish: UInt64) {
    try bytes.write(to: url)
    return (seqs, lastFinish)
  }

  private func prepare(_ url: URL) async throws -> AppStore.PreparedSession {
    let pool = AppStore.SessionPreparationPool(
      items: [.init(id: sid, path: url.path)], calendar: Calendar(identifier: .gregorian))
    for await prepared in await pool.start() {
      await pool.release(prepared.id)
      return prepared
    }
    throw CocoaError(.fileReadUnknown)
  }

  private func url() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("nucleic-tolerance-\(UUID().uuidString)/transcript.jsonl")
  }

  /// Every record hydrates to the event at its position in the tolerant read.
  private func expectIndexMatchesTheCanonicalRead(_ url: URL, lastSequence: UInt64) throws {
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    #expect(try reader.validate(expectedLastSequence: lastSequence).lastSequence == lastSequence)
    let records = try reader.readReverseBatch(maximumRecords: 1_000, maximumEncodedBytes: .max).records
    let canonical = try TranscriptReader(url: url).read().events
    #expect(records.count == canonical.count)
    #expect(try records.map { try reader.hydrate($0) } == canonical)
  }

  @Test(arguments: Anomaly.allCases)
  func prepareSessionLoadsTheHistoryAroundEachAnomalyAndTheIndexHolds(_ anomaly: Anomaly) async throws {
    let url = url()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let (seqs, lastFinish) = try write(anomaly, to: url)
    let last = try #require(seqs.last)

    // 1. Hydrate against the unrepaired file: full history, a fault naming the anomaly.
    let prepared = try await prepare(url)
    #expect(prepared.events.map(\.seq) == seqs)
    guard case .anomalies(let report) = prepared.storageFault else {
      Issue.record("\(anomaly): expected an anomalies fault, got \(String(describing: prepared.storageFault))")
      return
    }
    switch anomaly {
    case .unknownKind:
      #expect(report.unknownKindSeqs == [4])
      if case .raw = prepared.events[3].kind {} else { Issue.record("seq 4 should load as raw") }
    case .corruptLine: #expect(report.corruptRecords.count == 1)
    case .gluedEvent: #expect(report.recovered.map(\.seq) == [4])
    case .tornTail: #expect(report.tornTail?.decodable == false)
    case .finalLineWithoutNewline: #expect(report.tornTail?.decodable == true)
    }

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    if anomaly.damagesTheTail {
      // The rebuilt index describes the file as the writer will leave it, so it is stale until
      // the append boundary is repaired.
      #expect(throws: TranscriptRenderIndex.IndexError.self) {
        _ = try reader.validate(expectedLastSequence: last)
      }
    } else {
      try expectIndexMatchesTheCanonicalRead(url, lastSequence: last)
      let validation = try reader.validate(expectedLastSequence: last)
      #expect(try reader.readSettledHistory(validation: validation)?.watermarkSequence == lastFinish)
    }

    // 2. The writer opens: tail repair first, then the appender validates the repaired size.
    let writer = try TranscriptWriter.appOwned(
      appendingTo: url, lastSeq: last, initialHistory: prepared.events)
    #expect(try reader.validate(expectedLastSequence: last).lastSequence == last)
    let appended = try await writer.append(
      event(0, .userText(TextChunk(messageID: "after", text: "after reopen", isPartial: false))))
    try await writer.sync()
    try await writer.close()
    #expect(appended.seq == last + 1)
    try expectIndexMatchesTheCanonicalRead(url, lastSequence: last + 1)

    // 3. Next launch: same history plus the new event, and the settled history is back.
    let relaunched = try await prepare(url)
    #expect(relaunched.events.map(\.seq) == seqs + [last + 1])
    if anomaly.damagesTheTail {
      #expect(relaunched.storageFault == nil)
    } else {
      #expect(relaunched.storageFault != nil)
    }
    try expectIndexMatchesTheCanonicalRead(url, lastSequence: last + 1)
    let validation = try reader.validate(expectedLastSequence: last + 1)
    #expect(try reader.readSettledHistory(validation: validation)?.watermarkSequence == lastFinish)
  }

  @Test func anUndecodableHeaderIsAFaultNotAnEmptyHistory() async throws {
    let url = url()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let bytes = Data("{\"sessionID\":42}\n".utf8) + (try lines(turn(from: 1, "one")))
    try bytes.write(to: url)

    let prepared = try await prepare(url)
    #expect(prepared.events.isEmpty)
    guard case .headerCorrupt = prepared.storageFault else {
      Issue.record("expected headerCorrupt, got \(String(describing: prepared.storageFault))")
      return
    }
    #expect(try Data(contentsOf: url) == bytes)
    // Nothing to index: no sidecar is built over a file whose header does not decode.
    #expect(!FileManager.default.fileExists(atPath: TranscriptRenderIndex.url(for: url).path))
  }

  // MARK: - Through AppStore

  /// One persisted chat whose transcript bytes `transcriptBytes` builds from the chat's id,
  /// hydrated by an `AppStore` over a writable data root.
  @MainActor private func store(
    lastSeq: UInt64, transcriptBytes: (SessionID) throws -> Data
  ) async throws -> (root: URL, store: AppStore, id: SessionID, transcript: URL, bytes: Data) {
    TestProcessGuards.install()
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("nucleic-tolerance-store-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let project = Project(name: "Tolerance fixture", rootPath: root.path, defaultBranch: "main")
    let id = SessionID.generate()
    let transcript = root.appendingPathComponent("sessions/\(id.rawValue)/transcript.jsonl")
    try FileManager.default.createDirectory(
      at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
    let bytes = try transcriptBytes(id)
    try bytes.write(to: transcript)
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let path = root.appendingPathComponent("nucleic.sqlite").path
    do {
      let seed = try GRDBMetadataStore(path: path)
      try await seed.saveProject(project)
      try await seed.saveSession(Session(id: id, projectID: project.id,
        backend: .claudeCode, title: "Damaged chat", status: .awaitingInput,
        lastSeq: lastSeq, transcriptPath: transcript.path, createdAt: date, updatedAt: date))
    }
    let database = try GRDBMetadataStore(path: path)
    let store = AppStore(database: database, worktrees: GitWorktreeManager(),
      transcriptsDir: root.appendingPathComponent("sessions")) { _ in
      ScriptedBackend { _, _ in }
    }
    await store.loadProjects()
    await store.loadSessions(deferringStartupMaintenance: true)
    return (root, store, id, transcript, bytes)
  }

  private func sessionLines(_ id: SessionID, header: Bool = true) throws -> Data {
    var out = Data()
    if header {
      out += try line(SessionHeader(
        sessionID: id, backend: .claudeCode, worktree: "/tmp/wt",
        createdAt: Date(timeIntervalSince1970: 1_700_000_000))) + Data([0x0A])
    }
    for seq in UInt64(1)...3 {
      out += try line(AgentEvent(
        sessionID: id, seq: seq, at: Date(timeIntervalSince1970: 1_700_000_000),
        backend: .claudeCode, nativeType: nil,
        kind: .assistantText(TextChunk(messageID: "m\(seq)", text: "history \(seq)", isPartial: false))))
      out.append(0x0A)
    }
    return out
  }

  @Test @MainActor func aHeaderCorruptChatHydratesReadOnlyAndIsQuarantined() async throws {
    let f = try await store(lastSeq: 3) { id in
      Data("not a header\n".utf8) + (try sessionLines(id, header: false))
    }
    defer { try? FileManager.default.removeItem(at: f.root) }
    let bytes = f.bytes

    let history = await f.store.liveTranscript(f.id)
    #expect(history.isEmpty)
    #expect(f.store.hasControllerForTesting(f.id))
    #expect(f.store.storageQuarantinedSessions.contains(f.id))
    let record = SessionStorageQuarantineIndex.load(
      sessionsRoot: f.root.appendingPathComponent("sessions"))[f.id.rawValue]
    #expect(record?.reason.contains("headerCorrupt") == true)
    #expect(record?.lastSeq == 3)
    // No writer touched it: not a repair, not an append, not a sidecar.
    #expect(try Data(contentsOf: f.transcript) == bytes)
    #expect(!FileManager.default.fileExists(atPath: TranscriptRenderIndex.url(for: f.transcript).path))
  }

  @Test @MainActor func aTornTailIsRepairedAtHydrateAndTheHistoryKept() async throws {
    let torn = Data(#"{"at":"2023-11-14T22:13:20Z","backend":"claudeCode","kind":{"messag"#.utf8)
    // The row counted the torn event (seq 4), so numbering must continue after it.
    let f = try await store(lastSeq: 4) { id in try sessionLines(id) + torn }
    defer { try? FileManager.default.removeItem(at: f.root) }
    let complete = f.bytes.prefix(f.bytes.count - torn.count)

    let history = await f.store.liveTranscript(f.id)
    #expect(history.map(\.seq) == [1, 2, 3])
    #expect(f.store.hasControllerForTesting(f.id))
    #expect(!f.store.storageQuarantinedSessions.contains(f.id))
    // The writer truncated to the last complete line and kept the torn bytes beside it.
    #expect(try Data(contentsOf: f.transcript) == complete)
    let dir = f.transcript.deletingLastPathComponent()
    let saved = try FileManager.default.contentsOfDirectory(atPath: dir.path)
      .filter { $0.hasPrefix("transcript.torn-\(complete.count)-") }
    #expect(saved.count == 1)
    if let name = saved.first {
      #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == torn)
    }
    // The sidecar prepareSession rebuilt validates against the repaired size; the appender
    // expects the row's seq, so it re-derives on the next launch rather than mis-numbering.
    #expect(try TranscriptReader(url: f.transcript).readWithReport().report.isClean)
  }
}

/// The typed outcome of a running chat's settled-seed load (`Reader.loadSettledSeed`): each way a
/// chat can end up with `settled_events=0` has its own fixture, so a soak log names the cause.
/// `debugSuppressed` is produced by the view layer (advanced detail withholds the seed), not by
/// the reader, so it is only checked for its rendering here.
@Suite struct SettledSeedOutcomeTests {
  private func event(_ kind: AgentEvent.Kind) -> AgentEvent {
    AgentEvent(
      sessionID: SessionID(rawValue: "index-session"), seq: 0,
      at: Date(timeIntervalSince1970: 1_750_000_000), backend: .claudeCode,
      nativeType: "test", kind: kind)
  }

  private func fixture() -> (url: URL, header: SessionHeader) {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("nucleic-seed-outcome-\(UUID().uuidString)/transcript.jsonl")
    let header = SessionHeader(
      sessionID: SessionID(rawValue: "index-session"), backend: .claudeCode,
      worktree: "/tmp/wt", createdAt: Date(timeIntervalSince1970: 1_750_000_000))
    return (url, header)
  }

  /// Two finished turns, flushed with their sidecars; returns the canonical events.
  private func writeSettledTranscript(to url: URL, header: SessionHeader) async throws
    -> [AgentEvent]
  {
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    for label in ["one", "two"] {
      try await writer.append(
        event(.assistantText(TextChunk(messageID: label, text: "turn \(label)", isPartial: false))))
      try await writer.append(event(.runFinished(RunFinished(outcome: .completed))))
    }
    try await writer.sync()
    try await writer.close()
    return try TranscriptReader(url: url).read().events
  }

  private func liveEvent(after events: [AgentEvent]) -> AgentEvent {
    AgentEvent(
      sessionID: events[0].sessionID, seq: events.last!.seq + 1,
      at: Date(timeIntervalSince1970: 1_750_009_999), backend: .claudeCode, nativeType: "test",
      kind: .assistantText(TextChunk(messageID: "live", text: "…", isPartial: true)))
  }

  @Test func aValidSidecarIsUsed() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    let load = TranscriptRenderIndex.Reader(transcriptURL: url).loadSettledSeed(coveredBy: events)
    let history = try #require(load.history)
    #expect(history.watermarkSequence > 0)
    #expect(load.outcome == .used(settledEvents: history.events.count))
    #expect(history.events.count > 0)
  }

  @Test func noSidecarOrNoEventsIsMissing() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    #expect(reader.loadSettledSeed(coveredBy: []).outcome == .missing)

    // Only the settled stream gone: a valid index with no checkpoint to seed from.
    try TranscriptRenderIndex.invalidateSettledHistory(for: url)
    let noSettled = reader.loadSettledSeed(coveredBy: events)
    #expect(noSettled.outcome == .missing)
    #expect(noSettled.history == nil)

    try TranscriptRenderIndex.invalidate(for: url)
    #expect(reader.loadSettledSeed(coveredBy: events).outcome == .missing)
  }

  @Test func aCorruptSettledStreamIsInvalid() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    try Data("not a header\n".utf8).write(to: TranscriptRenderIndex.settledHistoryURL(for: url))
    let load = TranscriptRenderIndex.Reader(transcriptURL: url).loadSettledSeed(coveredBy: events)
    #expect(load.history == nil)
    guard case .invalid(let reason) = load.outcome else {
      Issue.record("expected invalid, got \(load.outcome)")
      return
    }
    #expect(reason.contains("corrupt"))
  }

  /// A running chat's writer appends to the canonical file ahead of its sidecar: the index then
  /// no longer ends where the file does. The covered prefix is intact (the file only grew), so it
  /// still seeds — partially, and the outcome says why. This was `invalid` before the
  /// covered-prefix rule, which is how a running chat ended up projecting from event 0.
  @Test func aCanonicalFileAheadOfItsIndexSeedsItsCoveredPrefix() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    let exact = try #require(
      TranscriptRenderIndex.Reader(transcriptURL: url).loadSettledSeed(coveredBy: events).history)
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("\n".utf8))
    try handle.close()
    let load = TranscriptRenderIndex.Reader(transcriptURL: url).loadSettledSeed(coveredBy: events)
    let history = try #require(load.history)
    #expect(history == exact)
    #expect(
      load.outcome
        == .used(
          settledEvents: history.events.count,
          partial: TranscriptRenderIndex.partialCanonicalGrewReason))
  }

  /// A file *shorter* than its index is a rewrite inside the covered range: never seeded.
  @Test func aCanonicalFileShorterThanItsIndexIsInvalidStale() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    let bytes = try Data(contentsOf: url)
    try bytes.prefix(bytes.count - 3).write(to: url)
    let load = TranscriptRenderIndex.Reader(transcriptURL: url).loadSettledSeed(coveredBy: events)
    #expect(load.history == nil)
    guard case .invalid(let reason) = load.outcome else {
      Issue.record("expected invalid, got \(load.outcome)")
      return
    }
    #expect(reason.contains("shorter than the render index"))
  }

  /// A revert stamps a bumped epoch into line 0. Even once the rewritten file has grown back past
  /// the old index (so size alone could not tell), the old sidecar is never trusted.
  @Test func aRevertedFileThatRegrewIsInvalidStale() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    let bytes = try Data(contentsOf: url)
    let firstLF = try #require(bytes.firstIndex(of: 0x0A))
    var reverted = header
    reverted.revertEpoch = 1
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    var rewritten = try encoder.encode(reverted)
    rewritten.append(bytes[firstLF...])
    rewritten.append(Data(repeating: 0x0A, count: 64))
    try rewritten.write(to: url)
    let load = TranscriptRenderIndex.Reader(transcriptURL: url).loadSettledSeed(coveredBy: events)
    #expect(load.history == nil)
    guard case .invalid(let reason) = load.outcome else {
      Issue.record("expected invalid, got \(load.outcome)")
      return
    }
    #expect(reason.contains("revert epoch changed"))
  }

  /// The settled stream's chunk lines (header excluded), as written.
  private func settledChunkLines(for url: URL) throws -> (header: Data, chunks: [Data]) {
    let data = try Data(contentsOf: TranscriptRenderIndex.settledHistoryURL(for: url))
    let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
    return (lines[0], Array(lines.dropFirst()))
  }

  private func writeSettledLines(_ lines: [Data], for url: URL, unterminatedTail: Data? = nil)
    throws
  {
    var data = Data()
    for line in lines {
      data.append(line)
      data.append(0x0A)
    }
    if let unterminatedTail { data.append(unterminatedTail) }
    try data.write(to: TranscriptRenderIndex.settledHistoryURL(for: url))
  }

  /// A second writer (the launch backfill rebuilding the stream under a live appender) leaves a
  /// chunk that does not continue the watermark. The continuous prefix before it still seeds.
  @Test func aDiscontinuousLaterChunkSeedsTheContinuousPrefix() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let exact = try #require(reader.loadSettledSeed(coveredBy: events).history)
    let (settledHeader, chunks) = try settledChunkLines(for: url)
    #expect(chunks.count == 2)
    // The first chunk again, after the second: its lower sequence (1) does not continue it.
    try writeSettledLines([settledHeader] + chunks + [chunks[0]], for: url)

    let load = reader.loadSettledSeed(coveredBy: events)
    let history = try #require(load.history)
    #expect(history == exact)
    #expect(
      load.outcome
        == .used(
          settledEvents: history.events.count,
          partial: TranscriptRenderIndex.partialChunkDiscontinuousReason))
    // The exact rule the appender and cold preview use still refuses such a stream.
    #expect(throws: TranscriptRenderIndex.IndexError.self) {
      _ = try reader.readSettledHistory(validation: try reader.validate())
    }

    // A stream whose very first chunk is discontinuous has no intact prefix at all.
    try writeSettledLines([settledHeader, chunks[1]], for: url)
    guard case .invalid(let reason) = reader.loadSettledSeed(coveredBy: events).outcome else {
      Issue.record("expected invalid")
      return
    }
    #expect(reason.contains(TranscriptRenderIndex.partialChunkDiscontinuousReason))
  }

  /// An unterminated final chunk line is one the writer is still appending: the read stops before
  /// it. The same bytes with their LF are a corrupt chunk, still `invalid`.
  @Test func aChunkStillBeingWrittenIsLeftForTheProjector() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let (settledHeader, chunks) = try settledChunkLines(for: url)
    let torn = chunks[1].prefix(chunks[1].count / 2)
    try writeSettledLines([settledHeader, chunks[0]], for: url, unterminatedTail: torn)

    let load = reader.loadSettledSeed(coveredBy: events)
    let history = try #require(load.history)
    #expect(history.watermarkSequence == 2)
    #expect(
      load.outcome
        == .used(
          settledEvents: history.events.count,
          partial: TranscriptRenderIndex.partialChunkInFlightReason))

    try writeSettledLines([settledHeader, chunks[0], torn], for: url)
    guard case .invalid(let reason) = reader.loadSettledSeed(coveredBy: events).outcome else {
      Issue.record("expected invalid")
      return
    }
    #expect(reason.contains("corrupt"))
  }

  /// The in-memory event at the watermark must be the indexed one: a history that diverges
  /// exactly at the seam cannot be split there.
  @Test func aWatermarkThatDiffersFromMemoryIsRejected() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let settled = try #require(reader.loadSettledSeed(coveredBy: events).history)
    let diverged = events.map { original -> AgentEvent in
      guard original.seq == settled.watermarkSequence else { return original }
      return AgentEvent(
        sessionID: original.sessionID, seq: original.seq, at: original.at,
        backend: original.backend, nativeType: original.nativeType,
        kind: .assistantText(TextChunk(messageID: "other", text: "x", isPartial: false)))
    }
    #expect(
      reader.loadSettledSeed(coveredBy: diverged).outcome
        == .rejected(reason: TranscriptRenderIndex.seedWatermarkMismatchReason))
  }

  @Test func aSidecarThatCannotSeedThisHistoryIsRejected() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let settled = try #require(reader.loadSettledSeed(coveredBy: events).history)

    // The sidecar is ahead of an in-memory history that stops inside its last chunk: the earlier
    // chunk still seeds it, partially …
    let behind = events.filter { $0.seq < settled.watermarkSequence }
    let partial = reader.loadSettledSeed(coveredBy: behind)
    let partialHistory = try #require(partial.history)
    #expect(partialHistory.watermarkSequence == 2)
    #expect(
      partial.outcome
        == .used(
          settledEvents: partialHistory.events.count,
          partial: TranscriptRenderIndex.partialChunkAheadOfMemoryReason))
    // … and one that stops inside the first chunk cannot be seeded at all.
    let beforeFirst = events.filter { $0.seq < 2 }
    #expect(
      reader.loadSettledSeed(coveredBy: beforeFirst).outcome
        == .rejected(reason: TranscriptRenderIndex.seedAheadOfMemoryReason))

    // Covered, but the checkpoint's own event is not in the in-memory history.
    let withoutWatermark = (events + [liveEvent(after: events)])
      .filter { $0.seq != settled.watermarkSequence }
    #expect(
      reader.loadSettledSeed(coveredBy: withoutWatermark).outcome
        == .rejected(reason: TranscriptRenderIndex.seedWatermarkMissingReason))
  }

  /// The emergency switch is read from the process environment, which a parallel test cannot be
  /// kept out of (a transcript written while it is off gets no settled sidecar), so the test turns
  /// it off through the task-local that `settledHistoryEnabled` reads first. Nothing else sees it.
  @Test func theRolloutSwitchIsReportedAsDisabled() {
    let load = TranscriptRenderIndex.$settledHistoryDisabledForTesting.withValue(true) {
      TranscriptRenderIndex.Reader(
        transcriptURL: URL(fileURLWithPath: "/nonexistent/transcript.jsonl"))
        .loadSettledSeed(coveredBy: [])
    }
    #expect(load.outcome == .flagDisabled)
    #expect(load.history == nil)
  }

  @Test func outcomesRenderForTheLog() {
    typealias Outcome = TranscriptRenderIndex.SettledSeedOutcome
    #expect(Outcome.used(settledEvents: 12).description == "used(settledEvents: 12)")
    #expect(
      Outcome.used(settledEvents: 12, partial: "z").description
        == "used(settledEvents: 12, partial: z)")
    #expect(Outcome.used(settledEvents: 12, partial: "z") != .used(settledEvents: 12))
    #expect(Outcome.missing.description == "missing")
    #expect(Outcome.invalid(reason: "stale: x").description == "invalid(stale: x)")
    #expect(Outcome.debugSuppressed.description == "debugSuppressed")
    #expect(Outcome.flagDisabled.description == "flagDisabled")
    #expect(Outcome.rejected(reason: "y").description == "rejected(y)")
  }

  // MARK: - A known-bad sidecar is neither re-read nor re-logged

  /// A running chat re-asks for its seed on every refresh. A persistent bad outcome says so once
  /// per chat; a changed outcome (and a return to a prior one) is news again.
  @Test func aPersistentBadOutcomeIsLoggedOncePerSession() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    let good = try Data(contentsOf: settledURL)
    let session = "seed-log-\(UUID().uuidString)"
    let other = "seed-log-other-\(UUID().uuidString)"

    try Data("not a header\n".utf8).write(to: settledURL)
    var logged: [Bool] = []
    for _ in 0..<6 {
      let load = reader.loadSettledSeed(coveredBy: events)
      guard case .invalid(let reason) = load.outcome else {
        Issue.record("expected invalid, got \(load.outcome)")
        return
      }
      #expect(reason.contains("corrupt"))
      logged.append(
        TranscriptRenderIndex.logSeedOutcome(load.outcome, session: session, source: "live"))
    }
    #expect(logged == [true, false, false, false, false, false])
    // The key is the chat: another chat with the same outcome is its own first line.
    #expect(
      TranscriptRenderIndex.logSeedOutcome(
        .invalid(reason: "corrupt: invalid settled-history header"), session: other,
        source: "live"))

    // A repaired sidecar is a different outcome …
    try good.write(to: settledURL)
    let repaired = reader.loadSettledSeed(coveredBy: events)
    #expect(repaired.history != nil)
    #expect(TranscriptRenderIndex.logSeedOutcome(repaired.outcome, session: session, source: "live"))
    #expect(!TranscriptRenderIndex.logSeedOutcome(repaired.outcome, session: session, source: "preview"))
    // … and damage after it is news again.
    try Data("not a header\n".utf8).write(to: settledURL)
    let again = reader.loadSettledSeed(coveredBy: events)
    #expect(TranscriptRenderIndex.logSeedOutcome(again.outcome, session: session, source: "live"))
  }

  /// The second ask is answered from memory — it does not read the files again — until one of
  /// them changes. (An empty history reads as `missing` on any fresh read, so getting `invalid`
  /// back for it can only be the remembered outcome.)
  @Test func aSidecarFoundInvalidIsAnsweredFromMemoryUntilItChanges() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    let good = try Data(contentsOf: settledURL)
    try Data("not a header\n".utf8).write(to: settledURL)

    let first = reader.loadSettledSeed(coveredBy: events)
    #expect(TranscriptRenderIndex.isDamagedSeed(first.outcome))
    #expect(reader.loadSettledSeed(coveredBy: []).outcome == first.outcome)

    try good.write(to: settledURL)
    #expect(reader.loadSettledSeed(coveredBy: []).outcome == .missing)
    #expect(reader.loadSettledSeed(coveredBy: events).history != nil)

    // Deleting the damaged file is a change too.
    try Data("not a header\n".utf8).write(to: settledURL)
    #expect(TranscriptRenderIndex.isDamagedSeed(reader.loadSettledSeed(coveredBy: events).outcome))
    try TranscriptRenderIndex.invalidateSettledHistory(for: url)
    #expect(reader.loadSettledSeed(coveredBy: events).outcome == .missing)
  }

  private func fileNumber(_ url: URL) throws -> UInt {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try #require((attributes[.systemFileNumber] as? NSNumber)?.uintValue)
  }

  /// Only damage is rebuilt at hydration. A sidecar that is merely partial (the canonical file
  /// ran ahead of the index snapshot; a later chunk is still being written), has nothing to seed
  /// from (missing), or is valid but not for this in-memory history (rejected) is left exactly as
  /// it is: the first three are a live writer's business, the last is a cache miss.
  @Test func aMerelyPartialMissingOrRejectedSidecarIsNotRebuilt() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    let indexURL = TranscriptRenderIndex.url(for: url)
    func untouched(_ events: [AgentEvent], expecting: (TranscriptRenderIndex.SettledSeedOutcome) -> Bool)
      throws
    {
      let settledBytes = try? Data(contentsOf: settledURL)
      let settledNumber = try? fileNumber(settledURL)
      let indexNumber = try fileNumber(indexURL)
      let preparation = TranscriptRenderIndex.prepareSidecarsForAppender(
        transcriptURL: url, events: events, session: "keep-\(UUID().uuidString)")
      #expect(!preparation.rebuilt)
      #expect(expecting(preparation.outcome), "unexpected \(preparation.outcome)")
      #expect((try? Data(contentsOf: settledURL)) == settledBytes)
      #expect((try? fileNumber(settledURL)) == settledNumber)
      #expect(try fileNumber(indexURL) == indexNumber)
    }

    // Rejected: an in-memory history that stops inside the first chunk.
    try untouched(events.filter { $0.seq < 2 }) {
      if case .rejected = $0 { true } else { false }
    }

    // Partial: the canonical file ran ahead of the index snapshot.
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("\n".utf8))
    try handle.close()
    try untouched(events) {
      if case .used(_, let partial?) = $0 { partial == TranscriptRenderIndex.partialCanonicalGrewReason } else { false }
    }

    // Partial: a trailing chunk the writer is still appending.
    let data = try Data(contentsOf: settledURL)
    try (data + Data("{\"lowerSequence\":".utf8)).write(to: settledURL)
    try untouched(events) {
      if case .used(_, let partial?) = $0 { partial.contains(TranscriptRenderIndex.partialChunkInFlightReason) } else { false }
    }

    // Missing: nothing to repair.
    try TranscriptRenderIndex.invalidateSettledHistory(for: url)
    try untouched(events) { $0 == .missing }
  }
}
