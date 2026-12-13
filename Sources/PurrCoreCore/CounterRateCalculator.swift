import Foundation

public struct CounterRateCalculator: Sendable {
    private var previousDownload: UInt64?
    private var previousUpload: UInt64?
    private var previousTimestamp: TimeInterval?

    public init() {}

    public mutating func update(
        downloadTotal: UInt64,
        uploadTotal: UInt64,
        timestamp: TimeInterval
    ) -> ThroughputSnapshot {
        update(totals: (downloadTotal, uploadTotal), timestamp: timestamp) ?? .zero
    }

    /// A failed read is not a measurement of zero. The next success primes a new interval.
    mutating func update(totals: (read: UInt64, write: UInt64)?, timestamp: TimeInterval) -> ThroughputSnapshot? {
        guard let (downloadTotal, uploadTotal) = totals, timestamp.isFinite else {
            self = Self()
            return nil
        }
        defer {
            previousDownload = downloadTotal
            previousUpload = uploadTotal
            previousTimestamp = timestamp
        }

        guard
            let previousDownload,
            let previousUpload,
            let previousTimestamp,
            timestamp > previousTimestamp,
            downloadTotal >= previousDownload,
            uploadTotal >= previousUpload
        else {
            return nil
        }

        let duration = timestamp - previousTimestamp
        return ThroughputSnapshot(
            downloadBytesPerSecond: Double(downloadTotal - previousDownload) / duration,
            uploadBytesPerSecond: Double(uploadTotal - previousUpload) / duration
        )
    }
}
