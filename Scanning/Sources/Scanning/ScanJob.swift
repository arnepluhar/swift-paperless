//
//  ScanJob.swift
//  Scanning
//

import Foundation
import SwiftESCL
import os

/// What a scan needs from a scanner. Exists so the page loop in ``ScanJob`` can
/// be tested without hardware.
protocol ScanDevice {
  /// Creates the job and returns its ID.
  func startJob(_ request: ScanRequest) async throws -> String

  /// Fetches the next page. Throws `ScannerRepresentationError.notFound` when
  /// there are none left and `.serviceUnavailable` when it is not ready yet.
  func nextDocument(
    of jobID: String, progress: @escaping @Sendable (Double) -> Void
  ) async throws -> Data

  /// Whether the feeder stopped because of a fault such as a paper jam.
  func hasFeederFault() async throws -> Bool

  func deleteJob(_ jobID: String) async throws
}

/// Runs one scan job from creation to the last page.
///
/// Used in place of SwiftESCL's `performScan`, which as of 4.1.1:
/// - never releases the scanner on cancellation: the cancelled `URLSession` call
///   throws straight past its cleanup, which would send a `GET` rather than the
///   `DELETE` eSCL asks for anyway;
/// - compares a 503 retry counter it never increments, so it can loop forever;
/// - throws away every page if the status request after the last one fails;
/// - reports a feeder that jammed midway as a complete scan.
struct ScanJob<Device: ScanDevice> {
  /// Makes a fresh device. A factory rather than an instance because devices are
  /// not `Sendable`, and creating and deleting the job each need their own task.
  let makeDevice: @Sendable () throws -> Device

  var busyRetryDelay: Duration = .seconds(1)

  /// How many 503s in a row to sit through. Scanners send them between pages and
  /// while warming up. There is deliberately no limit on the scan as a whole: a
  /// full feeder at 600 dpi legitimately takes minutes.
  var maxBusyRetries = 60

  @concurrent
  func run(
    _ request: ScanRequest, progress: @escaping @Sendable (Double) -> Void
  ) async throws -> [Data] {
    try Task.checkCancellation()

    // In its own task so that cancelling does not interrupt it: the scanner may
    // have accepted the job already, and without the ID it cannot be released.
    let makeDevice = makeDevice
    let jobID = try await Task { try await makeDevice().startJob(request) }.value

    do {
      return try await collectPages(of: jobID, request: request, progress: progress)
    } catch {
      release(jobID)
      throw error
    }
  }

  @concurrent
  private func collectPages(
    of jobID: String, request: ScanRequest, progress: @escaping @Sendable (Double) -> Void
  ) async throws -> [Data] {
    let device = try makeDevice()
    var pages: [Data] = []
    var busyRetries = 0

    fetching: while true {
      try Task.checkCancellation()

      do {
        pages.append(try await device.nextDocument(of: jobID, progress: progress))
        busyRetries = 0
      } catch ScannerRepresentationError.notFound {
        break fetching
      } catch ScannerRepresentationError.serviceUnavailable {
        guard busyRetries < maxBusyRetries else { throw ScanError.timedOut }
        busyRetries += 1
        try await Task.sleep(for: busyRetryDelay)
      }
    }

    // Only a fault the scanner positively reports counts. Failing to read the
    // status is no reason to discard pages we already have.
    if request.source != .flatbed, (try? await device.hasFeederFault()) == true {
      throw ScanError.feederFault
    }

    guard !pages.isEmpty else { throw ScanError.noPages }
    return pages
  }

  /// Tells the scanner to drop the job. Not awaited, and in its own task because
  /// the current one is usually cancelled by now.
  private func release(_ jobID: String) {
    let makeDevice = makeDevice
    Task {
      do {
        try await makeDevice().deleteJob(jobID)
      } catch {
        Logger.scanning.warning("Could not release scan job: \(String(describing: error))")
      }
    }
  }
}

/// ``ScanDevice`` backed by SwiftESCL.
struct ESCLDevice: ScanDevice {
  let scanner: EsclScanner

  func startJob(_ request: ScanRequest) async throws -> String {
    // Re-read capabilities so the colour mode lands on a value this scanner
    // named itself rather than the canonical one. A capability document we
    // cannot parse is not a reason to refuse to scan.
    var capabilities: EsclScannerCapabilities?
    do {
      capabilities = try await scanner.getCapabilities()
    } catch {
      Logger.scanning.warning(
        "Could not read capabilities before scanning: \(String(describing: error))")
    }

    let settings = request.esclSettings(
      version: scanner.esclVersion ?? capabilities?.version ?? "2.0",
      supportedModes: capabilities?.sourceCapabilities[request.source.esclSource]?.colorModes ?? []
    )
    return try await scanner.startJob(settings)
  }

  func nextDocument(
    of jobID: String, progress: @escaping @Sendable (Double) -> Void
  ) async throws -> Data {
    // `Progress` is not `Sendable`; only the fraction leaves the closure.
    try await scanner.getNextDocument(for: jobID) { report, _ in
      progress(report.fractionCompleted)
    }
  }

  func hasFeederFault() async throws -> Bool {
    try await scanner.getStatus().adfState?.isFault ?? false
  }

  func deleteJob(_ jobID: String) async throws {
    // Not `cancelJob`, which sends a `GET`.
    try await scanner.sendRequestAndIgnoreResponse(method: "DELETE", endPoint: .scanJob(jobID))
  }
}

extension AdfState {
  var isFault: Bool {
    switch self {
    case .processing, .empty, .loaded: false
    case .jam, .mispick, .hatchOpen, .pageTooShort, .pageTooLong, .multipickDetected,
      .inputTrayFailed, .inputTrayOverloaded:
      true
    }
  }
}
