//
//  ScanJobTest.swift
//  Scanning
//

import Foundation
import SwiftESCL
import Testing

@testable import Scanning

/// The scanner's side of a job, shared by every ``FakeDevice`` made for it.
private actor FakeScanner {
  enum Reply {
    case page(String)
    case busy
    case fail(any Error & Sendable)
    /// Never answers; throws when cancelled, like `URLSession` does.
    case hang
  }

  private var replies: [Reply]
  private let feederFault: Result<Bool, URLError>
  private let startDelay: Duration
  private(set) var started = false
  private(set) var fetches = 0
  private(set) var deleted: [String] = []

  init(
    _ replies: [Reply], feederFault: Result<Bool, URLError> = .success(false),
    startDelay: Duration = .zero
  ) {
    self.replies = replies
    self.feederFault = feederFault
    self.startDelay = startDelay
  }

  func start() async throws -> String {
    started = true
    try await Task.sleep(for: startDelay)
    return "job-1"
  }

  func next() async throws -> Data {
    fetches += 1
    guard !replies.isEmpty else { throw ScannerRepresentationError.notFound }
    switch replies.removeFirst() {
    case .page(let content): return Data(content.utf8)
    case .busy: throw ScannerRepresentationError.serviceUnavailable
    case .fail(let error): throw error
    case .hang:
      do { try await Task.sleep(for: .seconds(60)) } catch { throw URLError(.cancelled) }
      return Data()
    }
  }

  func fault() throws -> Bool { try feederFault.get() }

  func delete(_ jobID: String) throws {
    try Task.checkCancellation()
    deleted.append(jobID)
  }
}

private struct FakeDevice: ScanDevice {
  let scanner: FakeScanner

  func startJob(_ request: ScanRequest) async throws -> String { try await scanner.start() }
  func nextDocument(
    of jobID: String, progress: @escaping @Sendable (Double) -> Void
  ) async throws -> Data {
    progress(1)
    return try await scanner.next()
  }
  func hasFeederFault() async throws -> Bool { try await scanner.fault() }
  func deleteJob(_ jobID: String) async throws { try await scanner.delete(jobID) }
}

private func scan(
  _ scanner: FakeScanner, source: ScanSource = .feeder, maxBusyRetries: Int = 3
) async throws -> [String] {
  var job = ScanJob { FakeDevice(scanner: scanner) }
  job.busyRetryDelay = .zero
  job.maxBusyRetries = maxBusyRetries
  let request = ScanRequest(source: source, colorMode: .color, resolution: 300, preferPDF: true)
  return try await job.run(request) { _ in }.map { String(decoding: $0, as: UTF8.self) }
}

/// Polls, because the job is released in a task nobody waits for.
private func eventually(_ condition: () async -> Bool) async throws -> Bool {
  for _ in 0..<500 {
    if await condition() { return true }
    try await Task.sleep(for: .milliseconds(10))
  }
  return false
}

@Suite
struct ScanJobTest {
  @Test func collectsPagesInOrderUntilThereAreNoneLeft() async throws {
    let scanner = FakeScanner([.page("1"), .page("2"), .page("3")])
    #expect(try await scan(scanner) == ["1", "2", "3"])
    #expect(await scanner.deleted.isEmpty)
  }

  @Test func busyRetriesCountPerPageNotPerScan() async throws {
    let scanner = FakeScanner([
      .busy, .busy, .busy, .page("1"), .busy, .busy, .busy, .page("2"),
    ])
    #expect(try await scan(scanner) == ["1", "2"])
  }

  @Test func givesUpOnAScannerThatStaysBusyAndReleasesIt() async throws {
    let scanner = FakeScanner(Array(repeating: .busy, count: 50))
    await #expect(throws: ScanError.timedOut) { try await scan(scanner) }
    #expect(await scanner.fetches == 4)
    #expect(try await eventually { await scanner.deleted == ["job-1"] })
  }

  @Test func reportsAnEmptyFeeder() async throws {
    await #expect(throws: ScanError.noPages) { try await scan(FakeScanner([])) }
  }

  @Test func refusesAnIncompleteScanAfterAFeederFault() async throws {
    let scanner = FakeScanner([.page("1")], feederFault: .success(true))
    await #expect(throws: ScanError.feederFault) { try await scan(scanner) }
  }

  @Test func ignoresTheFeederWhenScanningFromTheFlatbed() async throws {
    let scanner = FakeScanner([.page("1")], feederFault: .success(true))
    #expect(try await scan(scanner, source: .flatbed) == ["1"])
  }

  @Test func keepsThePagesWhenTheFinalStatusIsUnavailable() async throws {
    let scanner = FakeScanner([.page("1")], feederFault: .failure(URLError(.timedOut)))
    #expect(try await scan(scanner) == ["1"])
  }

  @Test func releasesTheScannerWhenAPageFails() async throws {
    let scanner = FakeScanner([.page("1"), .fail(URLError(.networkConnectionLost))])
    await #expect(throws: URLError.self) { try await scan(scanner) }
    #expect(try await eventually { await scanner.deleted == ["job-1"] })
  }

  @Test func releasesTheScannerWhenCancelledMidPage() async throws {
    let scanner = FakeScanner([.page("1"), .hang])
    let task = Task { try await scan(scanner) }
    #expect(try await eventually { await scanner.fetches == 2 })
    task.cancel()

    await #expect(throws: (any Error).self) { try await task.value }
    #expect(try await eventually { await scanner.deleted == ["job-1"] })
  }

  /// The scanner may have accepted the job by the time the user cancels.
  @Test func releasesTheScannerWhenCancelledWhileTheJobIsCreated() async throws {
    let scanner = FakeScanner([.page("1")], startDelay: .milliseconds(200))
    let task = Task { try await scan(scanner) }
    #expect(try await eventually { await scanner.started })
    task.cancel()

    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try await eventually { await scanner.deleted == ["job-1"] })
    #expect(await scanner.fetches == 0)
  }

  @Test func treatsACancelledRequestAsCancellation() {
    #expect(ScannerClient.mapped(URLError(.cancelled)) is CancellationError)
    #expect(ScannerClient.mapped(URLError(.timedOut)) as? ScanError == .timedOut)
    #expect(ScannerClient.mapped(URLError(.cannotConnectToHost)) as? ScanError == .unreachable)
  }

  @Test func onlyFaultsCountAsFaults() {
    #expect(AdfState.jam.isFault)
    #expect(AdfState.multipickDetected.isFault)
    // The normal state after the last page.
    #expect(!AdfState.empty.isFault)
    #expect(!AdfState.loaded.isFault)
  }
}
