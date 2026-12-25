//
//  ScanError.swift
//  Scanning
//

import Foundation

/// What can go wrong between picking a scanner and holding its pages.
///
/// SwiftESCL's `ScannerRepresentationError` is a transport-level enum; this is
/// the subset a user can act on, so the UI has something to say beyond "an
/// error occurred".
public enum ScanError: Error, Equatable, Sendable {
  /// The scanner did not answer. Usually asleep, off the network, or the
  /// discovered address went stale.
  case unreachable
  /// The scanner answered, but it is busy with someone else's job.
  case busy
  /// The job completed without handing back a single page. The usual cause is
  /// an empty feeder.
  case noPages
  /// The scanner produced data we could not turn into a PDF.
  case malformedDocument
  /// The scanner stopped answering, or kept saying it was not ready.
  case timedOut
  /// The feeder stopped on a fault such as a paper jam, so pages are missing.
  case feederFault
  /// The scanner rejected the job or failed midway through it.
  case scannerReported(String)
}
