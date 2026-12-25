//
//  ScannerClient.swift
//  Scanning
//

import Foundation
import SwiftESCL
import UniformTypeIdentifiers
import os

/// Talks to one scanner.
///
/// Every entry point builds its own `EsclScanner`, uses it, and drops it before
/// returning. That is not incidental: `EsclScanner` is a non-`Sendable` class
/// whose scanning methods are `nonisolated async`, so under Swift 6 an instance
/// that lives anywhere — a stored property, an actor, `ScannerBrowser.discovered`
/// — cannot be passed to them at all (`sending 'scanner' risks causing data
/// races`). Created and consumed inside a single function body, it stays in a
/// disconnected region and the calls are legal. Everything that crosses the
/// boundary is a value.
public enum ScannerClient {
  private static func make(_ ref: ScannerRef) throws -> EsclScanner {
    try EsclScanner(
      id: ref.id,
      hostname: ref.hostname,
      port: ref.port,
      location: ref.location,
      model: ref.model,
      root: ref.root,
      esclVersion: ref.esclVersion,
      usePlainText: ref.usePlainText
    )
  }

  /// Asks the scanner what it can do.
  ///
  /// A capability document that parses to nothing comes back as
  /// ``ScannerCapabilities/isEmpty`` rather than an error; the caller decides
  /// whether to substitute ``ScannerCapabilities/fallback``.
  @concurrent
  public static func capabilities(of ref: ScannerRef) async throws -> ScannerCapabilities {
    do {
      let scanner = try make(ref)
      let raw = try await scanner.getCapabilities()
      return ScannerCapabilities(raw, esclVersionFallback: ref.esclVersion)
    } catch {
      throw mapped(error)
    }
  }

  /// Runs one scan start to finish and hands back one payload per document the
  /// scanner produced. Cancelling the calling task releases the scanner.
  ///
  /// - Parameter progress: yields the current fraction as the pages come down.
  ///   The continuation is finished before returning, whether or not the scan
  ///   succeeded.
  @concurrent
  public static func scan(
    _ ref: ScannerRef,
    _ request: ScanRequest,
    progress: AsyncStream<Double>.Continuation? = nil
  ) async throws -> [Data] {
    defer { progress?.finish() }

    do {
      let job = ScanJob { ESCLDevice(scanner: try make(ref)) }
      // Yielding into the stream keeps the updates ordered, which a
      // `Task { @MainActor in ... }` per callback would not.
      let pages = try await job.run(request) { progress?.yield($0) }
      Logger.scanning.info("Scan returned \(pages.count) document(s)")
      return pages
    } catch {
      throw mapped(error)
    }
  }

  static func mapped(_ error: any Error) -> any Error {
    if let error = error as? ScanError { return error }

    switch error {
    case ScannerRepresentationError.serviceUnavailable:
      return ScanError.busy
    case ScannerRepresentationError.notFound, ScannerRepresentationError.invalidUrl:
      return ScanError.unreachable
    case ScannerRepresentationError.invalidResponse:
      return ScanError.malformedDocument
    case ScannerRepresentationError.unexpectedStatus(let code, _):
      return ScanError.scannerReported("HTTP \(code)")
    case ScannerRepresentationError.unexpectedScanJobState(let state):
      return ScanError.scannerReported(state.rawValue)
    case ScanJobError.cancelled:
      return CancellationError()
    case ScanJobError.scannerNotReady, ScanJobError.deviceUnavailable:
      return ScanError.busy
    case ScanJobError.conflictingArguments:
      return ScanError.scannerReported("conflicting scan settings")
    case ScanJobError.noJobIdReceived:
      return ScanError.malformedDocument
    case is CancellationError:
      return error
    // What `URLSession` throws when the surrounding task is cancelled.
    case let error as URLError where error.code == .cancelled:
      return CancellationError()
    case let error as URLError where error.code == .timedOut:
      return ScanError.timedOut
    case is URLError:
      return ScanError.unreachable
    default:
      Logger.scanning.error("Unmapped scanner error: \(String(describing: error))")
      return error
    }
  }
}
