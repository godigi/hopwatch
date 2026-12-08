import Foundation
import SwiftUI

/// Turns a run of monitor samples into line segments, leaving the gaps as
/// gaps.
///
/// The monitor is not a continuous recorder and never claimed to be. It
/// pauses for system sleep, for display sleep, and for the whole duration of
/// every scan; it restarts when a cadence setting changes; and it dies and
/// backs off if the binary goes missing. A line drawn straight across any of
/// those asserts measurements that were never taken — the same lie the
/// Trends section's "no data" panel exists to refuse, and it is worse here
/// because a smooth line through a two-minute outage is *reassuring*.
///
/// Nothing in this file judges a value. It decides only whether two points
/// were close enough in time to be joined.
enum MonitorSeries {

    struct Point: Identifiable, Equatable {
        let date: Date
        let value: Double
        var id: Date { date }
    }

    /// A stretch of wall-clock with no samples in it.
    struct Gap: Identifiable, Equatable {
        let start: Date
        let end: Date
        var id: Date { start }
    }

    /// A stretch of continuous measurements without gaps.
    struct Segment: Identifiable, Equatable {
        let id: Date
        let points: [Point]

        init(points: [Point]) {
            self.id = points.first?.date ?? Date.distantPast
            self.points = points
        }
    }

    /// A probe that was executed on this tier but resulted in a timeout / dropped ping.
    struct Drop: Identifiable, Equatable {
        let date: Date
        var id: Date { date }
    }

    struct Result {
        /// One entry per unbroken stretch. Charts draw each as its own
        /// series so no line spans two of them.
        var segments: [[Point]] = []
        var gaps: [Gap] = []
        var drops: [Drop] = []

        var identifiedSegments: [Segment] {
            segments.compactMap { pts in
                pts.isEmpty ? nil : Segment(points: pts)
            }
        }

        var points: [Point] { segments.flatMap { $0 } }
        var isEmpty: Bool { segments.allSatisfy(\.isEmpty) }
        var latest: Point? { segments.last?.last }
    }

    /// Build one series.
    ///
    /// - Parameters:
    ///   - tier: which cadence tier measures this value — `"fast"`,
    ///     `"medium"` or `"slow"`. Samples where that tier was not due carry
    ///     the previous cycle's number verbatim, and plotting them would
    ///     turn one measurement into six.
    ///   - isDrop: optional predicate deciding if an unmeasured sample on this
    ///     tier represents a dropped probe.
    ///   - value: `nil` means not measured, never zero.
    static func build(_ samples: [MonitorSample], tier: String,
                      isDrop: ((MonitorSample) -> Bool)? = nil,
                      value: (MonitorSample) -> Double?) -> Result {
        var result = Result()
        var current: [Point] = []
        var previous: MonitorSample?
        var previousTime: Date?

        func closeSegment() {
            if !current.isEmpty { result.segments.append(current) }
            current = []
        }

        let orderedSamples = samples.sorted { $0.timestamp < $1.timestamp }

        for sample in orderedSamples {
            let now = sample.timestamp

            if let previous, let prevTime = previousTime {
                if previous.network.historyJoinID != sample.network.historyJoinID {
                    closeSegment()
                }
                // If the monitor CLI explicitly emitted a discontinuity via
                // gap_s (sleep/stall measured on the wall clock by lib/monitor.sh),
                // use that directly. Otherwise fall back to measuring wall clock
                // against the cadence tolerance (two cadences, accounting for probe
                // time on healthy samples).
                let hasGap: Bool
                if let gapS = sample.gapS {
                    hasGap = gapS > 0
                } else {
                    let cadence = Double(previous.status.cadenceS ?? 0)
                    hasGap = cadence > 0 && now.timeIntervalSince(prevTime) > cadence * 2
                }

                if hasGap {
                    result.gaps.append(Gap(start: prevTime, end: now))
                    closeSegment()
                }
            }
            previous = sample
            previousTime = now

            // A paused sample is the monitor saying so out loud: probing is
            // suspended and every number in it is carried over from before
            // the pause. docs/JSON-SCHEMA.md — do not plot it.
            if sample.status.paused {
                closeSegment()
                continue
            }

            // This tier was not due this cycle. Not a gap: nothing was
            // missed, this value simply is not measured every cycle, and
            // the point marks make its real density visible.
            guard sample.refreshed.contains(tier) else { continue }

            guard let measured = value(sample) else {
                // The tier ran and came back with nothing — a down link, a
                // ping that got no reply. Joining across it would draw a
                // round-trip time through an outage.
                closeSegment()
                if let isDrop, isDrop(sample) {
                    result.drops.append(Drop(date: now))
                }
                continue
            }

            current.append(Point(date: now, value: measured))
        }

        closeSegment()
        return result
    }

    /// The samples that can honestly be averaged together with the newest:
    /// same network identity, link up, not paused, and no older than
    /// `SampleFreshness.window` before it. Oldest first, as given.
    static func contemporaries(of samples: [MonitorSample]) -> [MonitorSample] {
        guard let newest = samples.last else { return [] }
        let window = SampleFreshness.window(cadenceS: newest.status.cadenceS)
        let network = newest.network.historyJoinID
        let floor = newest.timestamp.addingTimeInterval(-window)
        return samples.filter {
            $0.link.up && !$0.status.paused
                && $0.network.historyJoinID == network
                && $0.timestamp >= floor
        }
    }

    /// Computes moving RFC 3550 jitter across a sequence of samples:
    /// D(i-1, i) = |RTT_i - RTT_{i-1}|
    /// J_i = J_{i-1} + (|D| - J_{i-1}) / 16.0
    /// If samples already have measured probe burst jitter, prioritizes the latest sample's
    /// `liveJitterMs`, falling back to the inter-sample RFC 3550 moving estimate.
    ///
    /// Only samples that describe the link *now* are used: the same network
    /// as the newest sample, link up, not a paused (carried-over) sample,
    /// and within `SampleFreshness.window` of the newest. The rolling
    /// buffer this is handed holds an hour, across networks and link drops
    /// (`MonitorStream.recent`); averaging it said "jitter 3 ms" in a
    /// café with the Wi-Fi of the previous one still in the window.
    static func movingJitter(samples all: [MonitorSample]) -> Double? {
        let samples = contemporaries(of: all)
        if let latestJitter = samples.reversed().first(where: { $0.liveJitterMs != nil })?.liveJitterMs {
            return latestJitter
        }

        enum Leg { case internet, gateway }
        var prevRTT: Double? = nil
        var prevLeg: Leg? = nil
        var currentJitter: Double = 0.0
        var count = 0

        for s in samples {
            let rtt: Double
            let leg: Leg
            if let inet = s.internet.rttAvgMs {
                rtt = inet
                leg = .internet
            } else if let gw = s.gateway.rttAvgMs {
                rtt = gw
                leg = .gateway
            } else {
                continue
            }
            if let p = prevRTT, prevLeg == leg {
                let diff = abs(rtt - p)
                if count == 0 {
                    currentJitter = diff
                } else {
                    currentJitter += (diff - currentJitter) / 16.0
                }
                count += 1
            }
            prevRTT = rtt
            prevLeg = leg
        }
        return count > 0 ? currentJitter : nil
    }
}

/// Real-time connection stability rating evaluated from RTT, jitter, and packet loss.
struct ConnectionStability: Sendable, Equatable {
    enum Level: String, Sendable, CaseIterable {
        case optimal = "Optimal"
        case variable = "Variable"
        case unstable = "Unstable"
    }

    let level: Level
    let label: String
    let description: String
    let icon: String

    var tint: Color {
        switch level {
        case .optimal: return .green
        case .variable: return .yellow
        case .unstable: return .red
        }
    }

    /// There is no link, so there is nothing to rate. Not "Unknown /
    /// Waiting for latency measurements": nothing is on its way.
    static let noLink = ConnectionStability(
        level: .unstable,
        label: "No link",
        description: "No network connection",
        icon: "wifi.slash"
    )

    /// Rates the connection from RTT, jitter and packet loss with the CLI's
    /// own cutoffs (`SuitabilityEngine.Cutoff`, mirroring lib/thresholds.sh),
    /// never stricter: a rating that turns amber or red over numbers the CLI
    /// does not call a finding is a contradiction, not extra caution.
    /// - Unstable (red): packet loss at the CLI's critical cutoff (20%)
    /// - Variable (yellow): packet loss at the warn cutoff (10%) or jitter at
    ///   the jitter cutoff (30 ms)
    /// - Optimal (green): everything else. The CLI has no latency-only rule,
    ///   so a high RTT is not rated here; RTT only gates "measured at all".
    static func evaluate(rtt: Double?, jitter: Double?, loss: Double?) -> ConnectionStability {
        guard rtt != nil else {
            return ConnectionStability(
                level: .variable,
                label: "Unknown",
                description: "Waiting for latency measurements",
                icon: "questionmark.circle"
            )
        }

        let l = loss ?? 0.0
        let j = jitter ?? 0.0

        if l >= SuitabilityEngine.Cutoff.lossCritPct {
            return ConnectionStability(
                level: .unstable,
                label: "Unstable",
                description: "Expect dropouts, buffering, and call audio glitching",
                icon: "exclamationmark.triangle.fill"
            )
        } else if j >= SuitabilityEngine.Cutoff.jitterWarnMs || l >= SuitabilityEngine.Cutoff.lossWarnPct {
            let label: String
            let desc: String
            if l >= SuitabilityEngine.Cutoff.lossWarnPct {
                label = "Packet Loss"
                desc = "Packet loss (\(String(format: "%.1f%%", l))); may cause retransmissions and audio dropouts"
            } else {
                label = "High Jitter"
                desc = "Noticeable jitter variance (±\(Int(round(j)))ms); potential micro-stutter in competitive gaming or calls"
            }

            return ConnectionStability(
                level: .variable,
                label: label,
                description: desc,
                icon: "waveform.path.ecg"
            )
        } else {
            return ConnectionStability(
                level: .optimal,
                label: "Optimal",
                description: "Flawless for competitive gaming, live streaming, and 4K calls",
                icon: "checkmark.circle.fill"
            )
        }
    }
}
