import Foundation
import Testing
@testable import HopwatchGUI

@Suite struct SuitabilityEngineTests {

    @Test func filteredLossWithoutBandwidthIsNotEvidenceForHDStreaming() {
        var sample = MonitorSample()
        sample.gateway.lossPct = 100
        sample.internet.lossPct = 100
        sample.status.rules = ["TCP-1", "ICMP-1"]
        sample.dns.ok = true
        sample.tcp.anyOk = true
        let inputs = SuitabilityEngine.Inputs(monitorSample: sample)
        #expect(SuitabilityEngine.evaluateStreaming(inputs).verdict == .unknown)
        #expect(SuitabilityEngine.evaluateBrowsing(inputs).verdict == .good)
    }

    @Test func filteredPingEvaluatesCallsAndGamingAsHealthyOverTCP() {
        var sample = MonitorSample()
        sample.gateway.lossPct = 100
        sample.internet.lossPct = 100
        sample.status.rules = ["TCP-1", "ICMP-1"]
        sample.dns.ok = true
        sample.tcp.anyOk = true
        sample.tcp.targets = [
            .init(host: "1.1.1.1", port: 443, ok: true, elapsedMs: 42.0)
        ]
        let inputs = SuitabilityEngine.Inputs(monitorSample: sample)

        let calls = SuitabilityEngine.evaluateCalls(inputs)
        #expect(calls.verdict == .good)
        #expect(calls.status == "Clear audio")
        #expect(calls.metric.contains("42ms TCP"))

        let gaming = SuitabilityEngine.evaluateGaming(inputs)
        #expect(gaming.verdict == .unknown)
        #expect(gaming.status == "Unmeasured")
        #expect(gaming.metric == "No ICMP")
    }

    @Test func streamingWorksFineWithBadPingAndHighBandwidth() {
        // High ping (350ms) and bufferbloat, but 100 Mbps download speed and 0% loss
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 350.0, rttJitterMs: 40.0)

        let speed = RunSnapshot.Speedtest(downMbps: 120.0, upMbps: 25.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            isLinkUp: true,
            currentJitter: 40.0,
            effectiveLoss: 0.0
        )

        let streaming = SuitabilityEngine.evaluateStreaming(inputs)
        #expect(streaming.verdict == .good)
        #expect(streaming.status == "4K ready")
        #expect(streaming.metric == "120 Mbps ↓")

        // Gaming is judged on loss and jitter, as the CLI does: it has no
        // latency-only rule, so 350 ms alone is not a finding. The 40 ms
        // jitter here is what makes the tile degraded.
        let gaming = SuitabilityEngine.evaluateGaming(inputs)
        #expect(gaming.verdict == .degraded)
        #expect(gaming.status == "Lag spikes")
    }

    @Test func streamingDegradesOnLowBandwidthOrExtremeLoss() {
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 20.0, rttAvgMs: 15.0, rttJitterMs: 2.0)

        let lowSpeed = RunSnapshot.Speedtest(downMbps: 2.0, upMbps: 1.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: lowSpeed,
            isLinkUp: true,
            effectiveLoss: 20.0
        )

        let streaming = SuitabilityEngine.evaluateStreaming(inputs)
        #expect(streaming.verdict == .broken)
        #expect(streaming.status == "Buffering")
    }

    @Test func callsDependOnPacketLossAndJitterNotPing() {
        // Ping is 120ms (e.g. transatlantic), but 0% loss and 3ms jitter
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 120.0, rttJitterMs: 3.0)

        let inputsGood = SuitabilityEngine.Inputs(
            monitorSample: sample,
            isLinkUp: true,
            currentJitter: 3.0,
            effectiveLoss: 0.0
        )

        let callsGood = SuitabilityEngine.evaluateCalls(inputsGood)
        #expect(callsGood.verdict == .good)
        #expect(callsGood.status == "Clear audio")

        // Loss below the CLI's warn cutoff (10%) is not a finding
        let inputsMinor = SuitabilityEngine.Inputs(
            monitorSample: sample,
            isLinkUp: true,
            currentJitter: 3.0,
            effectiveLoss: 5.0
        )
        #expect(SuitabilityEngine.evaluateCalls(inputsMinor).verdict == .good)

        // At the warn cutoff (10%) audio cutouts are likely
        let inputsLoss = SuitabilityEngine.Inputs(
            monitorSample: sample,
            isLinkUp: true,
            currentJitter: 3.0,
            effectiveLoss: 10.0
        )

        let callsLoss = SuitabilityEngine.evaluateCalls(inputsLoss)
        #expect(callsLoss.verdict == .degraded)
        #expect(callsLoss.status == "May cut out")

        // 12% is still the CLI's warn band (L2), not broken; broken starts at 20%
        let inputsTwelve = SuitabilityEngine.Inputs(
            monitorSample: sample,
            isLinkUp: true,
            currentJitter: 3.0,
            effectiveLoss: 12.0
        )
        #expect(SuitabilityEngine.evaluateCalls(inputsTwelve).verdict == .degraded)

        // Severe packet loss, the CLI's critical cutoff
        let inputsSevere = SuitabilityEngine.Inputs(
            monitorSample: sample,
            isLinkUp: true,
            currentJitter: 3.0,
            effectiveLoss: 20.0
        )

        let callsSevere = SuitabilityEngine.evaluateCalls(inputsSevere)
        #expect(callsSevere.verdict == .broken)
        #expect(callsSevere.status == "Frequent cutouts")
    }

    @Test func callsDifferentiateJitterStutterLatencyDelayAndBandwidth() {
        // High jitter (30ms jitter, 0% loss) -> Audio stutter
        var sampleJitter = MonitorSample()
        sampleJitter.internet = .init(lossPct: 0.0, rttAvgMs: 30.0, rttJitterMs: 30.0)

        let inputsJitter = SuitabilityEngine.Inputs(
            monitorSample: sampleJitter,
            isLinkUp: true,
            currentJitter: 30.0,
            effectiveLoss: 0.0
        )
        let callsJitter = SuitabilityEngine.evaluateCalls(inputsJitter)
        #expect(callsJitter.verdict == .degraded)
        #expect(callsJitter.status == "Audio stutter")

        // Jitter alone never breaks a call: the CLI has no broken-by-jitter rule
        let inputsSevereJitter = SuitabilityEngine.Inputs(
            monitorSample: sampleJitter,
            isLinkUp: true,
            currentJitter: 55.0,
            effectiveLoss: 0.0
        )
        let callsSevereJitter = SuitabilityEngine.evaluateCalls(inputsSevereJitter)
        #expect(callsSevereJitter.verdict == .degraded)
        #expect(callsSevereJitter.status == "Audio stutter")

        // Just under the CLI's jitter cutoff (30 ms) is fine
        let inputsUnderJitter = SuitabilityEngine.Inputs(
            monitorSample: sampleJitter,
            isLinkUp: true,
            currentJitter: 29.0,
            effectiveLoss: 0.0
        )
        #expect(SuitabilityEngine.evaluateCalls(inputsUnderJitter).verdict == .good)

        // Latency alone is not a finding: the CLI has no latency-only rule,
        // so a 420 ms path with clean loss and jitter is not "Heavy delay".
        var sampleDelay = MonitorSample()
        sampleDelay.internet = .init(lossPct: 0.0, rttAvgMs: 420.0, rttJitterMs: 3.0)

        let inputsDelay = SuitabilityEngine.Inputs(
            monitorSample: sampleDelay,
            isLinkUp: true,
            currentJitter: 3.0,
            effectiveLoss: 0.0
        )
        let callsDelay = SuitabilityEngine.evaluateCalls(inputsDelay)
        #expect(callsDelay.verdict == .good)
        #expect(callsDelay.status == "Clear audio")

        // Low upload bandwidth (0.7 Mbps) -> Video limited
        var sampleClean = MonitorSample()
        sampleClean.internet = .init(lossPct: 0.0, rttAvgMs: 20.0, rttJitterMs: 2.0)
        let speedChoked = RunSnapshot.Speedtest(downMbps: 20.0, upMbps: 0.7)

        let inputsChoked = SuitabilityEngine.Inputs(
            monitorSample: sampleClean,
            speedTest: speedChoked,
            isLinkUp: true,
            currentJitter: 2.0,
            effectiveLoss: 0.0
        )
        let callsChoked = SuitabilityEngine.evaluateCalls(inputsChoked)
        #expect(callsChoked.verdict == .degraded)
        #expect(callsChoked.status == "Video limited")
        #expect(callsChoked.metric == "0.7 Mbps ↑")

        // Fast upload bandwidth (15 Mbps) -> HD video ready
        let speedFast = RunSnapshot.Speedtest(downMbps: 150.0, upMbps: 15.0)
        let inputsHD = SuitabilityEngine.Inputs(
            monitorSample: sampleClean,
            speedTest: speedFast,
            isLinkUp: true,
            currentJitter: 2.0,
            effectiveLoss: 0.0
        )
        let callsHD = SuitabilityEngine.evaluateCalls(inputsHD)
        #expect(callsHD.verdict == .good)
        #expect(callsHD.status == "HD video ready")
    }

    @Test func gamingPrioritizesPingAndJitter() {
        var sampleFast = MonitorSample()
        sampleFast.internet = .init(lossPct: 0.0, rttAvgMs: 18.0, rttJitterMs: 2.0)

        let inputsFast = SuitabilityEngine.Inputs(
            monitorSample: sampleFast,
            isLinkUp: true,
            currentJitter: 2.0,
            effectiveLoss: 0.0
        )

        let gamingFast = SuitabilityEngine.evaluateGaming(inputsFast)
        #expect(gamingFast.verdict == .good)
        #expect(gamingFast.status == "Responsive")
        #expect(gamingFast.metric == "18 ms · 2ms jit")

        // Smooth tier: 50ms latency, 4ms jitter
        var sampleSmooth = MonitorSample()
        sampleSmooth.internet = .init(lossPct: 0.0, rttAvgMs: 50.0, rttJitterMs: 4.0)

        let inputsSmooth = SuitabilityEngine.Inputs(
            monitorSample: sampleSmooth,
            isLinkUp: true,
            currentJitter: 4.0,
            effectiveLoss: 0.0
        )

        let gamingSmooth = SuitabilityEngine.evaluateGaming(inputsSmooth)
        #expect(gamingSmooth.verdict == .good)
        #expect(gamingSmooth.status == "Smooth")
        #expect(gamingSmooth.metric == "50 ms · 4ms jit")

        // 95 ms and even 150 ms with clean loss and jitter are not a finding:
        // the CLI has no latency-only rule, so the tile must not be amber or
        // red over a report that lists nothing.
        for ms in [95.0, 150.0] {
            var sampleLag = MonitorSample()
            sampleLag.internet = .init(lossPct: 0.0, rttAvgMs: ms, rttJitterMs: 4.0)
            let inputsLag = SuitabilityEngine.Inputs(
                monitorSample: sampleLag,
                isLinkUp: true,
                currentJitter: 4.0,
                effectiveLoss: 0.0
            )
            let gamingLag = SuitabilityEngine.evaluateGaming(inputsLag)
            #expect(gamingLag.verdict == .good)
            #expect(gamingLag.status == "Smooth")
            #expect(gamingLag.metric == String(format: "%.0f ms · 4ms jit", ms))
        }

        // Packet loss degrades to rubberbanding at the CLI's warn cutoff and
        // surfaces loss in the metric; 5% is not a finding.
        var sampleMinor = MonitorSample()
        sampleMinor.internet = .init(lossPct: 5.0, rttAvgMs: 25.0, rttJitterMs: 2.0)
        let inputsMinor = SuitabilityEngine.Inputs(
            monitorSample: sampleMinor,
            isLinkUp: true,
            currentJitter: 2.0,
            effectiveLoss: 5.0
        )
        #expect(SuitabilityEngine.evaluateGaming(inputsMinor).verdict == .good)

        var sampleLoss = MonitorSample()
        sampleLoss.internet = .init(lossPct: 10.0, rttAvgMs: 25.0, rttJitterMs: 2.0)

        let inputsLoss = SuitabilityEngine.Inputs(
            monitorSample: sampleLoss,
            isLinkUp: true,
            currentJitter: 2.0,
            effectiveLoss: 10.0
        )

        let gamingLoss = SuitabilityEngine.evaluateGaming(inputsLoss)
        #expect(gamingLoss.verdict == .degraded)
        #expect(gamingLoss.status == "May rubberband")
        #expect(gamingLoss.metric == "25 ms · 10% loss")

        // Jitter spikes at the CLI's jitter cutoff
        var sampleJitter = MonitorSample()
        sampleJitter.internet = .init(lossPct: 0.0, rttAvgMs: 30.0, rttJitterMs: 35.0)

        let inputsJitter = SuitabilityEngine.Inputs(
            monitorSample: sampleJitter,
            isLinkUp: true,
            currentJitter: 35.0,
            effectiveLoss: 0.0
        )

        let gamingJitter = SuitabilityEngine.evaluateGaming(inputsJitter)
        #expect(gamingJitter.verdict == .degraded)
        #expect(gamingJitter.status == "Lag spikes")
        #expect(gamingJitter.metric == "30 ms · 35ms jit")
    }

    @Test func vpnIgnoresDoubleNatAndDetectsMTUClamping() {
        let inputsClean = SuitabilityEngine.Inputs(
            isLinkUp: true,
            isDoubleNat: false,
            mtu: 1500,
            vpnActive: false
        )
        let vpnClean = SuitabilityEngine.evaluateVPN(inputsClean)
        #expect(vpnClean.verdict == .good)
        #expect(vpnClean.status == "Compatible")

        let inputsDoubleNat = SuitabilityEngine.Inputs(
            isLinkUp: true,
            isDoubleNat: true,
            mtu: 1500,
            vpnActive: false
        )
        let vpnDoubleNat = SuitabilityEngine.evaluateVPN(inputsDoubleNat)
        #expect(vpnDoubleNat.verdict == .good)
        #expect(vpnDoubleNat.status == "Compatible")

        let inputsClamped = SuitabilityEngine.Inputs(
            isLinkUp: true,
            isDoubleNat: false,
            mtu: 1350,
            vpnActive: false
        )
        let vpnClamped = SuitabilityEngine.evaluateVPN(inputsClamped)
        #expect(vpnClamped.verdict == .degraded)
        #expect(vpnClamped.status == "MTU clamped")

        // The CLI's M1 fires below 1400 bytes, so 1390 is clamped too
        let vpnSlightlyClamped = SuitabilityEngine.evaluateVPN(.init(isLinkUp: true, isDoubleNat: false, mtu: 1390, vpnActive: false))
        #expect(vpnSlightlyClamped.verdict == .degraded)
        #expect(SuitabilityEngine.evaluateVPN(.init(isLinkUp: true, isDoubleNat: false, mtu: 1400, vpnActive: false)).verdict == .good)
    }

    @Test func offlineLinkFailsAllActivities() {
        let inputsOffline = SuitabilityEngine.Inputs(
            isLinkUp: false
        )
        let all = SuitabilityEngine.evaluateAll(inputsOffline)
        #expect(all.count == 5)
        for item in all {
            #expect(item.verdict == .broken)
            #expect(item.status == "Offline")
        }
    }

    @Test func synthesizeDegradedExperienceWithCallsAndGamingDegraded() {
        var sample = MonitorSample()
        sample.gateway = .init(lossPct: 4.0, rttAvgMs: 29.0, rttJitterMs: 50.0)
        sample.internet = .init(lossPct: 4.0, rttAvgMs: 101.0, rttJitterMs: 56.0)

        let speed = RunSnapshot.Speedtest(downMbps: 539.0, upMbps: 307.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            isLinkUp: true,
            currentJitter: 56.0,
            effectiveLoss: 4.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 56.0,
            effectiveLoss: 4.0
        )

        // 4% loss and 56 ms jitter: jitter is over the CLI's cutoff, loss is not,
        // and nothing is at the critical cutoff, so this is a warning.
        #expect(degraded != nil)
        #expect(degraded?.headline == "Calls & gaming may lag")
        #expect(degraded?.isCritical == false)
        #expect(degraded?.affectedActivities == ["Calls", "Gaming"])
        #expect(degraded?.subtitle.contains("4% packet loss") == true)
        #expect(degraded?.subtitle.contains("56ms jitter") == true)
        #expect(degraded?.subtitle.contains("to router") == true)
        #expect(degraded?.subtitle.contains("4K streaming is fine") == true)
    }

    @Test func synthesizeDegradedExperienceDecouplesInternetLossAndWifiJitter() {
        var sample = MonitorSample()
        sample.link = .init(up: true, type: "wifi")
        sample.gateway = .init(lossPct: 0.0, rttAvgMs: 49.0, rttJitterMs: 77.0)
        sample.internet = .init(lossPct: 10.0, rttAvgMs: 108.0, rttJitterMs: 77.0)

        let speed = RunSnapshot.Speedtest(downMbps: 263.0, upMbps: 42.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            isLinkUp: true,
            currentJitter: 77.0,
            effectiveLoss: 10.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 77.0,
            effectiveLoss: 10.0
        )

        #expect(degraded != nil)
        #expect(degraded?.headline == "Calls & gaming may lag")
        #expect(degraded?.subtitle.contains("10% internet packet loss") == true)
        #expect(degraded?.subtitle.contains("77ms Wi-Fi jitter") == true)
        #expect(degraded?.subtitle.contains("to router") == false)
    }

    @Test func synthesizeDegradedExperienceHighPingAloneIsNotAFinding() {
        var sample = MonitorSample()
        sample.gateway = .init(lossPct: 0.0, rttAvgMs: 2.0, rttJitterMs: 1.0)
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 220.0, rttJitterMs: 4.0)

        let speed = RunSnapshot.Speedtest(downMbps: 150.0, upMbps: 50.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            isLinkUp: true,
            currentJitter: 4.0,
            effectiveLoss: 0.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 4.0,
            effectiveLoss: 0.0
        )

        // 220 ms with clean loss and jitter: the CLI has no latency-only rule
        #expect(degraded == nil)
    }

    @Test func synthesizeDegradedExperienceHealthyWhenZeroLossAndLowPing() {
        var sample = MonitorSample()
        sample.gateway = .init(lossPct: 0.0, rttAvgMs: 2.0, rttJitterMs: 1.0)
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 15.0, rttJitterMs: 2.0)

        let speed = RunSnapshot.Speedtest(downMbps: 200.0, upMbps: 50.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            isLinkUp: true,
            currentJitter: 2.0,
            effectiveLoss: 0.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 2.0,
            effectiveLoss: 0.0
        )

        #expect(degraded == nil)
    }

    @Test func synthesizeDegradedExperienceRubberbandingForGaming() {
        var sample = MonitorSample()
        sample.dns = .init(ok: true, elapsedMs: 8)
        sample.tcp = .init(anyOk: true)
        sample.gateway = .init(lossPct: 0.0, rttAvgMs: 2.0, rttJitterMs: 1.0)
        sample.internet = .init(lossPct: 12.0, rttAvgMs: 24.0, rttJitterMs: 2.0)

        let speed = RunSnapshot.Speedtest(downMbps: 150.0, upMbps: 50.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            isLinkUp: true,
            currentJitter: 2.0,
            effectiveLoss: 12.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 2.0,
            effectiveLoss: 12.0
        )

        // 12% is the CLI's L2 band: calls and gaming are both degraded, not broken.
        #expect(degraded != nil)
        #expect(degraded?.headline == "Calls & gaming may lag")
        #expect(degraded?.isCritical == false)
        #expect(degraded?.subtitle.contains("12% packet loss") == true)
    }

    @Test func synthesizeDegradedExperienceLagSpikesForGaming() {
        var sample = MonitorSample()
        sample.dns = .init(ok: true, elapsedMs: 8)
        sample.tcp = .init(anyOk: true)
        sample.gateway = .init(lossPct: 0.0, rttAvgMs: 2.0, rttJitterMs: 1.0)
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 30.0, rttJitterMs: 35.0)

        let speed = RunSnapshot.Speedtest(downMbps: 150.0, upMbps: 50.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            isLinkUp: true,
            currentJitter: 35.0,
            effectiveLoss: 0.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 35.0,
            effectiveLoss: 0.0
        )

        // 35 ms is over the CLI's jitter cutoff for calls and gaming alike.
        #expect(degraded != nil)
        #expect(degraded?.headline == "Calls & gaming may lag")
        #expect(degraded?.subtitle.contains("35ms jitter") == true)
        #expect(degraded?.subtitle.contains("4K streaming is fine") == true)
    }

    @Test func synthesizeDegradedExperienceVideoFreezeForCalls() {
        var sample = MonitorSample()
        sample.dns = .init(ok: true, elapsedMs: 8)
        sample.tcp = .init(anyOk: true)
        sample.gateway = .init(lossPct: 0.0, rttAvgMs: 2.0, rttJitterMs: 1.0)
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 20.0, rttJitterMs: 2.0)

        // Upload choked at 0.7 Mbps while download is fine (30 Mbps)
        let speed = RunSnapshot.Speedtest(downMbps: 30.0, upMbps: 0.7)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            isLinkUp: true,
            currentJitter: 2.0,
            effectiveLoss: 0.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 2.0,
            effectiveLoss: 0.0
        )

        #expect(degraded != nil)
        #expect(degraded?.headline == "Video may freeze on calls")
        #expect(degraded?.subtitle.contains("0.7 Mbps ↑") == true)
        #expect(degraded?.subtitle.contains("Browsing & streaming fine") == true)
    }

    @Test func synthesizeDegradedExperienceModerateLossTriggersWarningNotCritical() {
        // 12% Wi-Fi loss with 5ms jitter: should trigger warning ("Calls & gaming may lag", not critical "Unstable")
        var sample = MonitorSample()
        sample.link = .init(up: true, type: "wifi")
        sample.gateway = .init(lossPct: 12.0, rttAvgMs: 13.0, rttJitterMs: 5.0)
        sample.internet = .init(lossPct: 10.0, rttAvgMs: 22.0, rttJitterMs: 5.0)

        let speed = RunSnapshot.Speedtest(downMbps: 300.0, upMbps: 80.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            isLinkUp: true,
            currentJitter: 5.0,
            effectiveLoss: 12.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 5.0,
            effectiveLoss: 12.0
        )

        #expect(degraded != nil)
        #expect(degraded?.headline == "Calls & gaming may lag")
        #expect(degraded?.isCritical == false)
        #expect(degraded?.subtitle.contains("12% packet loss") == true)
        #expect(degraded?.subtitle.contains("on Wi-Fi") == true)
    }

    @Test func browsingDifferentiatesDnsFailureHttpBlockingLossAndLatency() {
        // 1. One failed lookup, or one failed connect, is a single probe and not
        //    this tile's to judge: it neither breaks the tile nor claims a cause.
        var sampleDNSFail = MonitorSample()
        sampleDNSFail.dns = .init(ok: false, resolver: "1.1.1.1", elapsedMs: 2100)
        let inputsDNS = SuitabilityEngine.Inputs(monitorSample: sampleDNSFail, isLinkUp: true)
        let browsingDNS = SuitabilityEngine.evaluateBrowsing(inputsDNS)
        #expect(browsingDNS.verdict != .broken)
        #expect(browsingDNS.status != "DNS failing")
        #expect(browsingDNS.status != "Slow lookups")

        var sampleTCPFail = MonitorSample()
        sampleTCPFail.tcp = .init(anyOk: false, targets: [])
        let inputsTCP = SuitabilityEngine.Inputs(monitorSample: sampleTCPFail, isLinkUp: true)
        let browsingTCP = SuitabilityEngine.evaluateBrowsing(inputsTCP)
        #expect(browsingTCP.verdict != .broken)
        #expect(browsingTCP.status != "Web blocked")
        #expect(browsingTCP.metric == "Rechecking")

        // 2. A confirmed CONN-1 from the CLI shows the CLI's own title.
        let catalogJSON = #"{"schema":6,"rules":[{"id":"CONN-1","title":"Some new connections are failing","severity":"warn","blurb":"New connections from this Mac are being refused or dropped. Pings are clean.","impacts":{"browsing":"degraded"}}]}"#
        let catalog = try? JSONDecoder().decode(RulesCatalog.self, from: Data(catalogJSON.utf8))
        let inputsConn = SuitabilityEngine.Inputs(
            monitorSample: sampleDNSFail, catalog: catalog, firedRules: ["CONN-1"], isLinkUp: true, effectiveLoss: 0)
        let browsingConn = SuitabilityEngine.evaluateBrowsing(inputsConn)
        #expect(browsingConn.verdict == .degraded)
        #expect(browsingConn.status == "Some new connections are failing")
        #expect(browsingConn.metric == "0% loss")
        #expect(browsingConn.ruleID == "CONN-1")

        // 3. Loss at the CLI's critical cutoff (20%) -> Pages stall
        var sampleLoss = MonitorSample()
        sampleLoss.internet = .init(lossPct: 20.0, rttAvgMs: 20.0, rttJitterMs: 2.0)
        let inputsLoss = SuitabilityEngine.Inputs(monitorSample: sampleLoss, isLinkUp: true, effectiveLoss: 20.0)
        let browsingLoss = SuitabilityEngine.evaluateBrowsing(inputsLoss)
        #expect(browsingLoss.verdict == .broken)
        #expect(browsingLoss.status == "Pages stall")
        #expect(browsingLoss.metric == "20% loss")

        // 4. Slow DNS lookups (310ms) -> Slow lookups
        var sampleSlowDNS = MonitorSample()
        sampleSlowDNS.dns = .init(ok: true, resolver: "8.8.8.8", elapsedMs: 310.0)
        let inputsSlowDNS = SuitabilityEngine.Inputs(monitorSample: sampleSlowDNS, isLinkUp: true)
        let browsingSlowDNS = SuitabilityEngine.evaluateBrowsing(inputsSlowDNS)
        #expect(browsingSlowDNS.verdict == .degraded)
        #expect(browsingSlowDNS.status == "Slow lookups")
        #expect(browsingSlowDNS.metric == "310ms DNS")

        // 5. Moderate packet loss (12%, the CLI's L2 band) -> Sluggish
        var sampleModLoss = MonitorSample()
        sampleModLoss.internet = .init(lossPct: 12.0, rttAvgMs: 20.0, rttJitterMs: 2.0)
        let inputsModLoss = SuitabilityEngine.Inputs(monitorSample: sampleModLoss, isLinkUp: true, effectiveLoss: 12.0)
        let browsingModLoss = SuitabilityEngine.evaluateBrowsing(inputsModLoss)
        #expect(browsingModLoss.verdict == .degraded)
        #expect(browsingModLoss.status == "Sluggish")
        #expect(browsingModLoss.metric == "12% loss")

        // 6. Fast DNS (<60ms) -> Fast
        var sampleFast = MonitorSample()
        sampleFast.dns = .init(ok: true, resolver: "1.1.1.1", elapsedMs: 18.0)
        sampleFast.tcp = .init(anyOk: true)
        sampleFast.internet = .init(lossPct: 0.0, rttAvgMs: 15.0, rttJitterMs: 1.0)
        let inputsFast = SuitabilityEngine.Inputs(monitorSample: sampleFast, isLinkUp: true, effectiveLoss: 0.0)
        let browsingFast = SuitabilityEngine.evaluateBrowsing(inputsFast)
        #expect(browsingFast.verdict == .good)
        #expect(browsingFast.status == "Fast")
        #expect(browsingFast.metric == "18ms DNS")
    }

    @Test func streamingDifferentiatesBandwidthAndPacketLoss() {
        // High bandwidth (100 Mbps) but elevated packet loss (10%) -> SD only with loss in metric
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 10.0, rttAvgMs: 20.0, rttJitterMs: 2.0)
        let speed = RunSnapshot.Speedtest(downMbps: 100.0, upMbps: 20.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            isLinkUp: true,
            effectiveLoss: 10.0
        )

        let streaming = SuitabilityEngine.evaluateStreaming(inputs)
        #expect(streaming.verdict == .degraded)
        #expect(streaming.status == "SD only")
        #expect(streaming.metric == "10% loss")
    }

    @Test func synthesizeDegradedExperienceSlowDnsForBrowsing() {
        var sample = MonitorSample()
        sample.dns = .init(ok: true, resolver: "8.8.8.8", elapsedMs: 350.0)
        sample.gateway = .init(lossPct: 0.0, rttAvgMs: 2.0, rttJitterMs: 1.0)
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 20.0, rttJitterMs: 2.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            isLinkUp: true,
            effectiveLoss: 0.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            effectiveLoss: 0.0
        )

        #expect(degraded != nil)
        #expect(degraded?.headline == "Slow DNS delaying page loads")
        #expect(degraded?.subtitle.contains("350ms DNS") == true)
        #expect(degraded?.subtitle.contains("Video streaming fine") == true)
    }

    @Test func synthesizeDegradedExperiencePacketLossForStreaming() {
        var sample = MonitorSample()
        sample.gateway = .init(lossPct: 0.0, rttAvgMs: 2.0, rttJitterMs: 1.0)
        sample.internet = .init(lossPct: 22.0, rttAvgMs: 20.0, rttJitterMs: 2.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            isLinkUp: true,
            effectiveLoss: 22.0
        )

        _ = SuitabilityEngine.evaluateAll(inputs)
        // With 22% loss, Calls and Gaming will also degrade if present.
        // Test streaming in isolation to verify its headline synthesizer:
        let streamingItem = SuitabilityEngine.evaluateStreaming(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: [streamingItem],
            monitorSample: sample,
            effectiveLoss: 22.0
        )

        #expect(degraded != nil)
        #expect(degraded?.headline == "Severe packet loss buffering video")
        #expect(degraded?.subtitle.contains("22% loss") == true)
    }

    @Test func isolatedRouterLossWithCleanInternetDoesNotDegradeCallsOrGaming() {
        // Router drops 6% of pings due to control-plane rate limiting, but internet loss is 0%
        var sample = MonitorSample()
        sample.link = .init(up: true, type: "wifi")
        sample.gateway = .init(lossPct: 6.0, rttAvgMs: 2.5, rttJitterMs: 1.5)
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 18.0, rttJitterMs: 2.0)

        // Effective loss should reflect downstream reality (0.0%), not isolated router ping loss
        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            isLinkUp: true,
            currentJitter: 2.0,
            effectiveLoss: 0.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let calls = items.first(where: { $0.id == "calls" })
        let gaming = items.first(where: { $0.id == "gaming" })

        #expect(calls?.verdict == .good)
        #expect(calls?.status == "Clear audio" || calls?.status == "HD video ready")
        #expect(gaming?.verdict == .good)
        #expect(gaming?.status == "Responsive" || gaming?.status == "Smooth")

        // No degraded experience banner should be synthesized
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 2.0,
            effectiveLoss: 0.0
        )
        #expect(degraded == nil)
    }

    @Test func doubleNatDoesNotDegradeGamingSuitability() {
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 25.0, rttJitterMs: 3.0)

        // When Double NAT is present (isDoubleNat: true, or fired NAT-1/NAT-1b rule),
        // gaming should remain Smooth/Responsive, not degraded or "Lag likely".
        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            firedRules: ["NAT-1", "NAT-1b"],
            isLinkUp: true,
            isDoubleNat: true,
            currentJitter: 3.0,
            effectiveLoss: 0.0
        )

        let gaming = SuitabilityEngine.evaluateGaming(inputs)
        #expect(gaming.verdict == .good)
        #expect(gaming.status == "Responsive" || gaming.status == "Smooth")

        let vpn = SuitabilityEngine.evaluateVPN(inputs)
        #expect(vpn.verdict == .good)
    }

    @Test func d5DnsFallbackDoesNotDegradeCallsOrStreaming() {
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 20.0, rttJitterMs: 2.0)
        let speed = RunSnapshot.Speedtest(downMbps: 200.0, upMbps: 50.0)

        // When D5 (silent DNS fallback delay) fires, it should only affect Browsing.
        // Active Calls and Video Streaming must remain Good.
        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            firedRules: ["D5"],
            isLinkUp: true,
            currentJitter: 2.0,
            effectiveLoss: 0.0
        )

        let calls = SuitabilityEngine.evaluateCalls(inputs)
        let streaming = SuitabilityEngine.evaluateStreaming(inputs)

        #expect(calls.verdict == .good)
        #expect(streaming.verdict == .good)
    }

    @Test func awdlChannelHoppingDegradesGamingOnlyNotCalls() throws {
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 15.0, rttJitterMs: 3.0)
        let speed = RunSnapshot.Speedtest(downMbps: 200.0, upMbps: 50.0)

        let catalogJSON = """
        {"schema": 5, "rules": [
          {"id": "AWDL-1", "title": "Apple Wireless Direct Link latency spikes",
           "impacts": {"gaming": "degraded"},
           "fix": "Turn off AirDrop", "fix_target": "you"}
        ]}
        """.data(using: .utf8)!
        let catalog = try JSONDecoder().decode(RulesCatalog.self, from: catalogJSON)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            catalog: catalog,
            firedRules: ["AWDL-1"],
            isLinkUp: true,
            currentJitter: 3.0,
            effectiveLoss: 0.0
        )

        let calls = SuitabilityEngine.evaluateCalls(inputs)
        let gaming = SuitabilityEngine.evaluateGaming(inputs)

        #expect(calls.verdict == .good)
        #expect(gaming.verdict == .degraded)
    }

    @Test func privateRelayDoesNotDegradeCallsOrGaming() throws {
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 20.0, rttJitterMs: 2.0)
        let speed = RunSnapshot.Speedtest(downMbps: 200.0, upMbps: 50.0)

        // PR-1 represents iCloud Private Relay, which only affects Safari and Mail.
        // It has no impacts key, so it must not degrade Calls, Gaming, or VPN.
        let catalogJSON = """
        {"schema": 5, "rules": [
          {"id": "PR-1", "title": "iCloud Private Relay active",
           "fix": "Nothing to fix", "fix_target": "nobody"}
        ]}
        """.data(using: .utf8)!
        let catalog = try JSONDecoder().decode(RulesCatalog.self, from: catalogJSON)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            catalog: catalog,
            firedRules: ["PR-1"],
            isLinkUp: true,
            currentJitter: 2.0,
            effectiveLoss: 0.0
        )

        let calls = SuitabilityEngine.evaluateCalls(inputs)
        let gaming = SuitabilityEngine.evaluateGaming(inputs)
        let vpn = SuitabilityEngine.evaluateVPN(inputs)

        #expect(calls.verdict == .good)
        #expect(gaming.verdict == .good)
        #expect(vpn.verdict == .good)
        #expect(vpn.status == "Compatible")
    }

    @Test func subOnePercentLossDisplaysDecimalInMetricsAndSubtitle() {
        var sample = MonitorSample()
        sample.link = .init(up: true, type: "wifi")
        sample.gateway = .init(lossPct: 0.0, rttAvgMs: 12.0, rttJitterMs: 2.0)
        sample.internet = .init(lossPct: 0.3, rttAvgMs: 85.0, rttJitterMs: 6.0)

        // Sub-1% loss is below every cutoff, so a finding has to come from a
        // rule: AWDL-1 degrades gaming only, which is the one-activity case.
        let catalog = try? JSONDecoder().decode(
            RulesCatalog.self,
            from: Data(#"{"schema":5,"rules":[{"id":"AWDL-1","impacts":{"gaming":"degraded"}}]}"#.utf8))
        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            catalog: catalog,
            firedRules: ["AWDL-1"],
            isLinkUp: true,
            currentJitter: 6.0,
            effectiveLoss: 0.3
        )

        let calls = SuitabilityEngine.evaluateCalls(inputs)
        #expect(calls.metric.contains("0.3% loss"))

        let gaming = SuitabilityEngine.evaluateGaming(inputs)
        #expect(gaming.metric.contains("0.3% loss"))

        let streaming = SuitabilityEngine.evaluateStreaming(inputs)
        #expect(streaming.metric.contains("0.3% loss"))

        let items = SuitabilityEngine.evaluateAll(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 6.0,
            effectiveLoss: 0.3
        )

        #expect(degraded != nil)
        #expect(degraded?.subtitle.contains("0.3% loss") == true)

        // When multiple activities are degraded, packet loss label appears in dual subtitle
        let dualInputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            isLinkUp: true,
            currentJitter: 36.0,
            effectiveLoss: 0.3
        )
        let dualItems = SuitabilityEngine.evaluateAll(dualInputs)
        let degradedDual = SuitabilityEngine.synthesizeDegradedExperience(
            items: dualItems,
            monitorSample: sample,
            currentJitter: 36.0,
            effectiveLoss: 0.3
        )
        #expect(degradedDual != nil)
        #expect(degradedDual?.subtitle.contains("0.3% packet loss") == true || degradedDual?.subtitle.contains("0.3% internet packet loss") == true)
    }

    @Test func suitabilityItemConsequenceAndDegradedExplanation() {
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 25.0, rttJitterMs: 36.0)
        // A slow (but answered) lookup is what degrades browsing here
        sample.dns = .init(ok: true, resolver: "8.8.8.8", elapsedMs: 300.0)
        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            isLinkUp: true,
            currentJitter: 36.0,
            effectiveLoss: 0.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let calls = items.first { $0.id == "calls" }!
        let gaming = items.first { $0.id == "gaming" }!
        let streaming = items.first { $0.id == "streaming" }!
        let browsing = items.first { $0.id == "browsing" }!

        #expect(calls.verdict == .degraded)
        #expect(!calls.consequence.isEmpty)
        #expect(calls.consequence.contains("distortion"))

        #expect(gaming.verdict == .degraded)
        #expect(!gaming.consequence.isEmpty)
        #expect(gaming.consequence.contains("lag"))

        #expect(streaming.verdict == .good)
        #expect(!streaming.consequence.isEmpty)

        #expect(browsing.verdict == .degraded)
        #expect(!browsing.consequence.isEmpty)
        #expect(browsing.consequence.contains("delay"))
    }

    @Test func settlingAndArrivalCheckSuppressWildOpinions() {
        var noisySample = MonitorSample()
        // Noisy transient spike during Wi-Fi association/DHCP: 113ms ping, 67ms jitter
        noisySample.internet = .init(lossPct: 0.0, rttAvgMs: 113.0, rttJitterMs: 67.0)
        noisySample.status = .init(severity: "ok", measurement: "measured")

        // 1. While settling, items return .unknown awaiting and degraded experience is nil
        let settlingInputs = SuitabilityEngine.Inputs(
            monitorSample: noisySample,
            isLinkUp: true,
            currentJitter: 67.0,
            effectiveLoss: 0.0,
            isSettling: true
        )
        let settlingItems = SuitabilityEngine.evaluateAll(settlingInputs)
        #expect(settlingItems.allSatisfy { $0.verdict == .unknown })
        #expect(settlingItems.first { $0.id == "calls" }?.status == "Settling…")
        #expect(settlingItems.first { $0.id == "gaming" }?.status == "Settling…")

        let degradedWhileSettling = SuitabilityEngine.synthesizeDegradedExperience(
            items: settlingItems,
            monitorSample: noisySample,
            currentJitter: 67.0,
            effectiveLoss: 0.0
        )
        #expect(degradedWhileSettling == nil)

        // 2. While arrival check is running WITHOUT a live sample yet, items return
        //    .unknown checking and degraded experience is nil.
        let unmeasuredArrivalInputs = SuitabilityEngine.Inputs(
            monitorSample: nil,
            isLinkUp: true,
            currentJitter: nil,
            effectiveLoss: nil,
            isArrivalCheck: true
        )
        let unmeasuredArrivalItems = SuitabilityEngine.evaluateAll(unmeasuredArrivalInputs)
        #expect(unmeasuredArrivalItems.allSatisfy { $0.verdict == .unknown })
        #expect(unmeasuredArrivalItems.first { $0.id == "calls" }?.status == "Checking…")
        #expect(unmeasuredArrivalItems.first { $0.id == "gaming" }?.status == "Checking…")

        let degradedWhileUnmeasuredArrival = SuitabilityEngine.synthesizeDegradedExperience(
            items: unmeasuredArrivalItems,
            monitorSample: nil,
            currentJitter: nil,
            effectiveLoss: nil
        )
        #expect(degradedWhileUnmeasuredArrival == nil)

        // 2b. Once settling finishes and a real settled live sample exists during
        //     the arrival check, suitability evaluates from those live readings
        //     rather than wiping the experience grid back to "Checking…".
        var settledSample = MonitorSample()
        settledSample.internet = .init(lossPct: 0.0, rttAvgMs: 18.0, rttJitterMs: 2.0)
        settledSample.dns = .init(ok: true, resolver: "1.1.1.1", elapsedMs: 12.0)
        settledSample.tcp = .init(anyOk: true, targets: [])
        settledSample.status = .init(severity: "ok", measurement: "measured")

        let measuredArrivalInputs = SuitabilityEngine.Inputs(
            monitorSample: settledSample,
            isLinkUp: true,
            currentJitter: 2.0,
            effectiveLoss: 0.0,
            isSettling: false,
            isArrivalCheck: true
        )
        let measuredArrivalItems = SuitabilityEngine.evaluateAll(measuredArrivalInputs)
        #expect(measuredArrivalItems.first { $0.id == "calls" }?.verdict == .good)
        #expect(measuredArrivalItems.first { $0.id == "gaming" }?.verdict == .good)
        #expect(measuredArrivalItems.first { $0.id == "browsing" }?.verdict == .good)

        // 3. Settling and arrival items match the standard tile order and labels
        #expect(settlingItems.map(\.id) == ["calls", "streaming", "gaming", "vpn", "browsing"])
        #expect(settlingItems.first { $0.id == "vpn" }?.title == "VPN / Remote")
        #expect(settlingItems.first { $0.id == "vpn" }?.icon == "shield")
        #expect(settlingItems.first { $0.id == "browsing" }?.icon == "globe")
    }

    @Test func unmeasuredJitterDoesNotFabricateTwoMilliseconds() {
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 12.0, rttAvgMs: 18.0, rttJitterMs: nil)
        let inputs = SuitabilityEngine.Inputs(monitorSample: sample, isLinkUp: true, currentJitter: nil, effectiveLoss: 12.0)
        let calls = SuitabilityEngine.evaluateCalls(inputs)
        #expect(calls.verdict == .degraded)
        #expect(calls.metric == "12% loss")
    }

    @Test func lossBelowTheCLICutoffsIsNotAFindingForCallsOrGaming() {
        // 5% loss, 20 ms: the CLI fires nothing, so no tile may be amber.
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 5.0, rttAvgMs: 20.0, rttJitterMs: 2.0)
        let inputs = SuitabilityEngine.Inputs(monitorSample: sample, isLinkUp: true, currentJitter: 2.0, effectiveLoss: 5.0)
        #expect(SuitabilityEngine.evaluateCalls(inputs).verdict == .good)
        #expect(SuitabilityEngine.evaluateGaming(inputs).verdict == .good)

        // 12% is the CLI's warn band: degraded, never broken.
        let twelve = SuitabilityEngine.Inputs(monitorSample: sample, isLinkUp: true, currentJitter: 2.0, effectiveLoss: 12.0)
        #expect(SuitabilityEngine.evaluateCalls(twelve).verdict == .degraded)
        #expect(SuitabilityEngine.evaluateStreaming(twelve).verdict != .broken)

        // 150 ms with clean loss and jitter: no latency-only rule.
        var slow = MonitorSample()
        slow.internet = .init(lossPct: 0.0, rttAvgMs: 150.0, rttJitterMs: 2.0)
        let slowInputs = SuitabilityEngine.Inputs(monitorSample: slow, isLinkUp: true, currentJitter: 2.0, effectiveLoss: 0.0)
        #expect(SuitabilityEngine.evaluateGaming(slowInputs).verdict == .good)
    }

    @Test func routerLossIsNotRewrittenAwayWhileAGatewayRuleFires() {
        // G3 is confirmed router loss with a clean internet leg. The headline
        // must be built from the measured 15%, not from a rewritten 0%.
        var sample = MonitorSample()
        sample.link = .init(up: true, type: "wifi")
        sample.gateway = .init(lossPct: 15.0, rttAvgMs: 3.0, rttJitterMs: 2.0)
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 20.0, rttJitterMs: 2.0)
        sample.status.rules = ["G3"]
        let catalog = try? JSONDecoder().decode(
            RulesCatalog.self,
            from: Data(#"{"schema":5,"rules":[{"id":"G3","impacts":{"calls":"degraded","gaming":"degraded"}}]}"#.utf8))
        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample, catalog: catalog, firedRules: ["G3"],
            isLinkUp: true, currentJitter: 2.0, effectiveLoss: 0.0)
        let items = SuitabilityEngine.evaluateAll(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items, monitorSample: sample, currentJitter: 2.0, effectiveLoss: 0.0)
        #expect(degraded?.subtitle.contains("15% Wi-Fi packet loss") == true)
    }

    @Test func savedCLIRowsAreUsedWhenNothingLiveIsJudging() throws {
        let json = #"""
        [{"activity": "calls", "label": "Video & voice calls", "verdict": "degraded", "because": ["L2"]},
         {"activity": "streaming", "label": "Streaming", "verdict": "good", "because": []},
         {"activity": "gaming", "label": "Gaming", "verdict": "broken", "because": ["P2"]},
         {"activity": "vpn", "label": "VPN", "verdict": "unmeasured", "because": [], "unmeasured_reason": "Skipped by --quick"}]
        """#
        let rows = try JSONDecoder().decode([RunSnapshot.SuitabilityRow].self, from: Data(json.utf8))
        let inputs = SuitabilityEngine.Inputs(savedSuitability: rows)
        let items = SuitabilityEngine.evaluateAll(inputs)

        let calls = try #require(items.first { $0.id == "calls" })
        #expect(calls.verdict == .degraded)
        #expect(calls.metric == "From last check")
        #expect(items.first { $0.id == "gaming" }?.verdict == .broken)
        #expect(items.first { $0.id == "streaming" }?.verdict == .good)
        let vpn = try #require(items.first { $0.id == "vpn" })
        #expect(vpn.verdict == .unmeasured)
        #expect(vpn.metric == "Skipped by --quick")
        // The run carried no browsing row, so the Swift fallback applies.
        #expect(items.first { $0.id == "browsing" }?.verdict == .unknown)

        // A live sample outranks a stale run: the saved rows are ignored.
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 15.0, rttJitterMs: 2.0)
        let live = SuitabilityEngine.Inputs(monitorSample: sample, savedSuitability: rows, isLinkUp: true, currentJitter: 2.0, effectiveLoss: 0.0)
        #expect(SuitabilityEngine.evaluateAll(live).first { $0.id == "calls" }?.verdict == .good)
    }

    @Test func defaultConsequenceReflectsGlitchRiskWithoutDropouts() {
        let consequence = SuitabilityEngine.Item.defaultConsequence(id: "calls", verdict: .degraded, status: "Glitch risk")
        #expect(consequence == "Occasional audio glitches")
    }

    @Test func gamingUnmeasuredPlaceholderMatchesSiblingAwaitingChips() {
        let inputs = SuitabilityEngine.Inputs(monitorSample: nil, isLinkUp: true, currentJitter: nil, effectiveLoss: nil)
        let items = SuitabilityEngine.evaluateAll(inputs)
        let gaming = items.first { $0.id == "gaming" }
        let streaming = items.first { $0.id == "streaming" }

        #expect(gaming?.status == "Checking…")
        #expect(gaming?.status == streaming?.status)
        #expect(gaming?.metric == "Not measured")
        #expect(gaming?.metric == streaming?.metric)
        #expect(gaming?.verdict == .unknown)
        #expect(SuitabilityEngine.Item.defaultConsequence(id: "gaming", verdict: .unknown, status: "Checking…") == "Assessing game latency")
    }

    @Test func offlineSuitabilityUsesNoInternetConsequenceRatherThanBufferingOrRubberbanding() {
        let items = SuitabilityEngine.evaluateAll(.init(isLinkUp: false))
        for item in items {
            #expect(item.status == "Offline")
            #expect(item.consequence == "No internet connection")
        }
    }

    @Test func pausedItemsUsePausedConsequenceInsteadOfAssessing() {
        let inputs = SuitabilityEngine.Inputs(monitorSample: nil, isLinkUp: true, isPaused: true)
        let items = SuitabilityEngine.evaluateAll(inputs)
        #expect(items.count == 5)
        #expect(items.allSatisfy { $0.status == "Paused" && $0.consequence == "Resume monitoring to check" })
    }

    @Test func browsingW4RuleConsequenceIsCompact() throws {
        let catalogJSON = #"{"schema":6,"rules":[{"id":"W4","title":"Wi-Fi transmit rate collapsed","severity":"warn","blurb":"Your Wi-Fi signal reads strong but the negotiated transmit rate has collapsed due to interference or multipath obstacles, severely limiting throughput.","impacts":{"browsing":"degraded"}}]}"#
        let catalog = try JSONDecoder().decode(RulesCatalog.self, from: Data(catalogJSON.utf8))
        var sample = MonitorSample()
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 34.0, rttJitterMs: 5.0)
        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            catalog: catalog,
            firedRules: ["W4"],
            isLinkUp: true,
            effectiveLoss: 0.0
        )
        let browsing = SuitabilityEngine.evaluateBrowsing(inputs)
        #expect(browsing.status == "Wi-Fi transmit rate collapsed")
        #expect(browsing.consequence.count <= 54)
        #expect(!browsing.consequence.hasSuffix("..."))
    }

    @Test func synthesizeDegradedExperienceDoesNotClaim4KWhenStreamingIsHDReady() {
        var sample = MonitorSample()
        sample.dns = .init(ok: true, elapsedMs: 12)
        sample.tcp = .init(anyOk: true)
        sample.gateway = .init(lossPct: 0.0, rttAvgMs: 5.0, rttJitterMs: 2.0)
        sample.internet = .init(lossPct: 4.0, rttAvgMs: 85.0, rttJitterMs: 54.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: nil,
            isLinkUp: true,
            currentJitter: 54.0,
            effectiveLoss: 4.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        #expect(items.first { $0.id == "streaming" }?.status == "HD ready")

        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 54.0,
            effectiveLoss: 4.0
        )
        #expect(degraded != nil)
        #expect(degraded?.subtitle.contains("4K streaming is fine") == false)
        #expect(degraded?.subtitle.contains("streaming is fine") == true)
    }

    @Test func synthesizeDegradedExperienceDecouplesMinorGatewayLossFromUpstreamLoss() {
        var sample = MonitorSample()
        sample.link = .init(up: true, type: "wifi")
        sample.dns = .init(ok: true, elapsedMs: 15)
        sample.tcp = .init(anyOk: true)
        sample.gateway = .init(lossPct: 1.0, rttAvgMs: 21.0, rttJitterMs: 32.0)
        sample.internet = .init(lossPct: 4.0, rttAvgMs: 85.0, rttJitterMs: 54.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: nil,
            isLinkUp: true,
            currentJitter: 54.0,
            effectiveLoss: 4.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 54.0,
            effectiveLoss: 4.0
        )
        #expect(degraded != nil)
        #expect(degraded?.subtitle.contains("4% internet packet loss") == true)
        #expect(degraded?.subtitle.contains("Wi-Fi jitter") == true)
        #expect(degraded?.subtitle.contains("jitter on Wi-Fi") == false)
    }

    @Test func informationalRulesDoNotDegradeActivitiesEvenIfCatalogCarriesImpacts() throws {
        let catalogJSON = #"""
        {"schema": 6, "rules": [
          {"id": "VPN-1", "severity": "info", "title": "VPN carrying your traffic"},
          {"id": "VPN-2", "severity": "info", "title": "A VPN is carrying part of your traffic"},
          {"id": "WAN-1b", "severity": "info", "title": "CGNAT IP rotation"},
          {"id": "FW-1", "severity": "info", "title": "Network filtering software is in the path", "impacts": {"calls": "degraded", "gaming": "degraded", "vpn": "degraded"}},
          {"id": "DH-2", "severity": "info", "title": "DHCP DNS overridden", "impacts": {"vpn": "degraded", "browsing": "degraded"}},
          {"id": "PX-1", "severity": "info", "title": "Traffic is configured to go through a proxy", "impacts": {"calls": "degraded", "gaming": "degraded", "vpn": "degraded"}},
          {"id": "W3", "severity": "info", "title": "Associated with distant access point", "impacts": {"calls": "degraded", "streaming": "degraded", "gaming": "degraded", "vpn": "degraded"}},
          {"id": "W6", "severity": "info", "title": "Connected to slow 2.4 GHz band", "impacts": {"calls": "degraded", "browsing": "degraded", "streaming": "degraded"}}
        ]}
        """#.data(using: .utf8)!
        let catalog = try JSONDecoder().decode(RulesCatalog.self, from: catalogJSON)

        var sample = MonitorSample()
        sample.link = .init(up: true, type: "wifi")
        sample.gateway = .init(lossPct: 0.0, rttAvgMs: 4.0, rttJitterMs: 1.0)
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 38.0, rttJitterMs: 1.0)
        sample.dns = .init(ok: true, resolver: "100.100.100.100", elapsedMs: 15.0)
        sample.tcp = .init(anyOk: true)
        sample.vpn = .init(active: true, type: "managed", name: "Tailscale")

        let speed = RunSnapshot.Speedtest(downMbps: 43.0, upMbps: 64.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            speedTest: speed,
            catalog: catalog,
            firedRules: ["VPN-1", "VPN-2", "FW-1", "DH-2", "PX-1", "W3", "W6", "WAN-1b"],
            isLinkUp: true,
            vpnActive: true,
            vpnName: "Tailscale",
            currentJitter: 1.0,
            effectiveLoss: 0.0
        )

        let items = SuitabilityEngine.evaluateAll(inputs)
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })

        #expect(byID["calls"]?.verdict == .good)
        #expect(byID["calls"]?.status == "HD video ready")
        #expect(byID["gaming"]?.verdict == .good)
        #expect(byID["gaming"]?.status == "Smooth")
        #expect(byID["streaming"]?.verdict == .good)
        #expect(byID["streaming"]?.status == "4K ready")
        #expect(byID["browsing"]?.verdict == .good)
        #expect(byID["browsing"]?.status == "Fast")
        #expect(byID["vpn"]?.verdict == .good)

        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 1.0,
            effectiveLoss: 0.0
        )
        #expect(degraded == nil)
    }

    @Test func captivePortalShowsSignInRequiredInsteadOfPacketLoss() {
        var sample = MonitorSample()
        sample.link = .init(up: true, type: "wifi")
        sample.gateway = .init(lossPct: 0.0, rttAvgMs: 6.0, rttJitterMs: 1.0)
        sample.internet = .init(lossPct: 100.0, rttAvgMs: nil, rttJitterMs: nil)
        sample.publicInfo.captivePortal = true
        sample.status.rules = ["CP-1"]

        let items = SuitabilityEngine.evaluateAll(
            .init(monitorSample: sample, firedRules: ["CP-1"], isLinkUp: true, effectiveLoss: 100.0)
        )
        #expect(items.count == 5)
        #expect(items.allSatisfy { $0.status == "Sign-in required" && $0.metric == "Captive portal" && $0.verdict == .broken })
    }

    @Test func w4RuleUsesSlowWiFiMetricOnVPNAndStreamingInsteadOfMisleadingPlaceholders() throws {
        let catalogJSON = #"""
        {"schema":6,"rules":[
          {"id":"W4","title":"Wi-Fi transmit rate collapsed","severity":"warn","impacts":{"streaming":"degraded","vpn":"degraded","browsing":"degraded"}}
        ]}
        """#.data(using: .utf8)!
        let catalog = try JSONDecoder().decode(RulesCatalog.self, from: catalogJSON)

        var sample = MonitorSample()
        sample.link = .init(up: true, type: "wifi")
        sample.internet = .init(lossPct: 0.0, rttAvgMs: 30.0, rttJitterMs: 4.0)

        let inputs = SuitabilityEngine.Inputs(
            monitorSample: sample,
            catalog: catalog,
            firedRules: ["W4"],
            isLinkUp: true,
            currentJitter: 4.0,
            effectiveLoss: 0.0
        )

        let vpn = SuitabilityEngine.evaluateVPN(inputs)
        #expect(vpn.verdict == .degraded)
        #expect(vpn.metric == "Slow Wi-Fi")

        let streaming = SuitabilityEngine.evaluateStreaming(inputs)
        #expect(streaming.verdict == .degraded)
        #expect(streaming.metric == "Slow Wi-Fi")
    }

    @Test func monitoredRuleFallbackCoversLiveRulesAndExcludesScanOnlyRules() {
        #expect(HopwatchCoordinator.isMonitoredRule("W4", catalog: nil))
        #expect(HopwatchCoordinator.isMonitoredRule("L1", catalog: nil))
        #expect(HopwatchCoordinator.isMonitoredRule("L2", catalog: nil))
        #expect(HopwatchCoordinator.isMonitoredRule("D7", catalog: nil))
        #expect(HopwatchCoordinator.isMonitoredRule("TCP-1", catalog: nil))
        #expect(HopwatchCoordinator.isMonitoredRule("ICMP-1", catalog: nil))
        #expect(!HopwatchCoordinator.isMonitoredRule("PX-1", catalog: nil))
        #expect(!HopwatchCoordinator.isMonitoredRule("PR-1", catalog: nil))
        #expect(!HopwatchCoordinator.isMonitoredRule("B1", catalog: nil))
    }
}


