import Foundation
import Testing
@testable import Nora

struct DemoDataTests {
    @Test func `same seed gives the same month`() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let a = DemoData.snapshot(now: now), b = DemoData.snapshot(now: now)
        #expect(a == b)
        #expect(a.days.count == 30)
    }

    @Test func `every demo day is scored and plausible`() throws {
        let snap = DemoData.snapshot(now: Date(timeIntervalSince1970: 1_790_000_000))
        for day in snap.days {
            let night = try #require(day.night)
            let totalSleep = try #require(night.totalSleep)
            #expect((5...10).contains(totalSleep / 3600))
            let r = try #require(day.readiness.value)
            #expect((35...100).contains(r))
            #expect(day.sleepScore.value != nil)
        }
    }
}

struct ScoringTests {
    @Test(arguments: [(4.5, 7.5, 0.0), (7.5, 7.5, 1.0), (6.0, 7.5, 0.5), (9.0, 7.5, 1.0)])
    func `ramp clamps and interpolates`(x: Double, to: Double, expected: Double) {
        #expect(abs(Scoring.ramp(x, from: 4.5, to: to) - expected) < 1e-9)
    }

    @Test func `descending ramps work`() {
        #expect(Scoring.ramp(0, from: 8, to: 0) == 1)
        #expect(Scoring.ramp(8, from: 8, to: 0) == 0)
    }
}

struct SummaryAdapterTests {
    @Test func `adapts a core summary`() throws {
        let json = """
        {
          "nights": [{
            "wake_ymd": "2026-11-20", "start_unix": 1795129200, "end_unix": 1795129530,
            "rhr": 52, "hrv_ms": 61, "breath_rate": 14.1,
            "stages_full": [4,4,2,2,1,1,1,2,3,3,4],
            "series_t": { "hr": [[1795129200, 60], [1795129500, 52]], "hrv": [[1795129200, 50]] },
            "sleep_score": { "score": 82 }
          }],
          "activity_daily": { "2026-11-20": { "steps": 8400, "active_kcal": 410, "total_kcal": 2200, "distance_m": 6400 } },
          "activity_profile": { "2026-11-20": [0.1, 0.2, 3.5] },
          "vitals": { "hrv": { "baseline": 58 }, "rhr": { "baseline": 54 } },
          "device": { "serial": "ABC123", "firmware": "2.1.3", "battery_pct": 64 }
        }
        """
        let snap = try SummaryAdapter.snapshot(summary: Data(json.utf8), hourlyHR: nil,
                                               device: DeviceStatus(name: "Ring"))
        let day = try #require(snap.days.first)
        let night = try #require(day.night)
        #expect(night.segments.first?.stage == .awake)
        #expect(night.segments.map(\.stage) == [.awake, .light, .deep, .light, .rem, .awake])
        #expect(night.coreScore == 82)
        #expect(day.sleepScore.value == 82)
        #expect(day.activity?.steps == 8400)
        #expect(snap.baselines.hrv == 58)
        #expect(snap.device.battery == 64)
    }

    @Test func `a night without stages is not reported as zero sleep`() throws {
        // A late sleep (05:48 → 12:55) where the ring sent no hypnogram: an unstaged
        // fragment and the real night share the wake day.
        let json = """
        {
          "nights": [
            { "wake_ymd": "2026-11-28", "start_unix": 1795844880, "end_unix": 1795870500,
              "metrics": { "asleep_min": 371 } },
            { "wake_ymd": "2026-11-28", "start_unix": 1795840000, "end_unix": 1795840900 }
          ]
        }
        """
        let snap = try SummaryAdapter.snapshot(summary: Data(json.utf8), hourlyHR: nil,
                                               device: DeviceStatus(name: "Ring"))
        let night = try #require(snap.days.first?.night)
        #expect(night.segments.isEmpty)
        #expect(night.hasSleepData)
        #expect(abs((night.totalSleep ?? 0) - 371 * 60) < 1)
        #expect((night.efficiency ?? 0) > 0.8)
    }

    @Test func `staged nights win over longer unstaged ones`() throws {
        let json = """
        {
          "nights": [
            { "wake_ymd": "2026-11-28", "start_unix": 1795840000, "end_unix": 1795870000 },
            { "wake_ymd": "2026-11-28", "start_unix": 1795850000, "end_unix": 1795860000,
              "staging_source": "signals", "stages_full": [2,2,1,1,3,3] }
          ]
        }
        """
        let snap = try SummaryAdapter.snapshot(summary: Data(json.utf8), hourlyHR: nil,
                                               device: DeviceStatus(name: "Ring"))
        let night = try #require(snap.days.first?.night)
        #expect(!night.segments.isEmpty)
        #expect(night.isEstimated)
    }

    @Test(arguments: ["null", "[0, 2, 0]"])
    func `unknown stages do not report zero sleep or lose pulse data`(stages: String) throws {
        let json = """
        {
          "nights": [{
            "wake_ymd": "2026-11-20", "start_unix": 1795129200, "end_unix": 1795156200,
            "staging_complete": false, "stages_full": \(stages),
            "heart_rate_source": "in_bed_pulse", "series_t": { "hr": [[1795129200, 60]] },
            "sleep_score": { "score": 92 }
          }]
        }
        """
        let snap = try SummaryAdapter.snapshot(summary: Data(json.utf8), hourlyHR: nil,
                                               device: DeviceStatus(name: "Ring"))
        let day = try #require(snap.days.first)
        let night = try #require(day.night)
        #expect(night.timeInBed == 27000)
        #expect(night.totalSleep == nil)
        #expect(night.efficiency == nil)
        #expect(night.latency == nil)
        #expect(day.sleepScore.value == nil)
        #expect(night.restingHR == nil)
        #expect(night.heartRateIsInBedPulse)
        #expect(night.heartRate.first?.value == 60)
    }

    @Test func `surfaces core errors`() {
        #expect(throws: SummaryAdapter.AdapterError.self) {
            try SummaryAdapter.snapshot(summary: Data(#"{"error":"no db"}"#.utf8), hourlyHR: nil,
                                        device: DeviceStatus(name: "Ring"))
        }
    }
}

struct LinkModePolicyTests {
    let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }

    @Test func `a fresh process (background relaunch) is passive, never live`() {
        let state = LinkModeState()
        #expect(state.mode(at: t0) == .passive)
        #expect(state.reducing(.interaction(at: t0)).mode(at: t0) == .passive)
        #expect(state.reducing(.stayConnected(false)).mode(at: t0) == .released)
    }

    @Test func `the active scene runs live; anything else ends it at once`() {
        let active = LinkModeState().reducing(.scene(.active, at: t0))
        #expect(active.mode(at: t0) == .live)
        #expect(active.reducing(.scene(.inactive, at: at(1))).mode(at: at(1)) == .passive)
        #expect(active.reducing(.scene(.background, at: at(1))).mode(at: at(1)) == .passive)
        let saving = active.reducing(.stayConnected(false))
        #expect(saving.mode(at: t0) == .live)
        #expect(saving.reducing(.scene(.background, at: at(1))).mode(at: at(1)) == .released)
    }

    @Test func `left open untouched drops to passive until the next touch`() {
        var state = LinkModeState().reducing(.scene(.active, at: t0))
        #expect(state.mode(at: at(29)) == .live)
        #expect(state.idleDeadline(at: at(29)) == at(30))
        #expect(state.mode(at: at(30)) == .passive)
        #expect(state.idleDeadline(at: at(30)) == nil)
        state.reduce(.interaction(at: at(31)))
        #expect(state.mode(at: at(31)) == .live)
        #expect(state.mode(at: at(60)) == .live)
        #expect(state.mode(at: at(61)) == .passive)
    }

    @Test func `touches only count while on screen`() {
        var state = LinkModeState().reducing(.scene(.active, at: t0)).reducing(.scene(.background, at: at(1)))
        state.reduce(.interaction(at: at(45)))
        #expect(state.mode(at: at(45)) == .passive)
        // Coming back to the screen is itself a touch, even after the idle timeout.
        state.reduce(.scene(.active, at: at(90)))
        #expect(state.mode(at: at(90)) == .live)
    }

    @Test func `live switched off stays passive on screen`() {
        let state = LinkModeState().reducing(.liveEnabled(false)).reducing(.scene(.active, at: t0))
        #expect(state.mode(at: t0) == .passive)
        #expect(state.reducing(.liveEnabled(true)).mode(at: t0) == .live)
    }
}

struct SentenceTests {
    private func day(slept: Double?, hrv: Double? = nil, readiness: Int? = nil, inBed: Double = 8 * 3600,
                     estimated: Bool = false) -> DayRecord {
        let start = Date(timeIntervalSince1970: 1_795_830_000)
        let segments = slept.map { [StageSegment(stage: .light, start: start, end: start.addingTimeInterval($0))] } ?? []
        let night = SleepNight(id: "2026-11-28", start: start, end: start.addingTimeInterval(inBed), segments: segments,
                               heartRate: [], hrv: [], restingHR: nil, averageHRV: hrv, temperatureDelta: nil,
                               respiratoryRate: nil, spo2: nil, coreScore: nil, stagingComplete: slept != nil,
                               stagingSource: estimated ? "signals" : nil)
        var d = DayRecord(id: "2026-11-28", date: start, night: night, activity: nil, heartRate: [], stress: [])
        if let readiness { d.readiness = Score(value: readiness, contributors: []) }
        return d
    }

    @Test func `today reads like a sentence with figures and icons`() {
        let noon = Date(timeIntervalSince1970: 1_795_867_200)
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        let s = Sentences.today(day(slept: 5.9 * 3600, hrv: 30, readiness: 62),
                                baselines: .population, now: noon, calendar: utc)
        #expect(s.hasPrefix("Good afternoon."))
        #expect(s.contains("{sleep} **5h 54m**"))
        #expect(s.contains("{hrv} **HRV"))
        #expect(s.split(separator: " ").count <= 24)
        // Without a personal baseline, no HRV comparison at all.
        #expect(!Sentences.today(day(slept: 5.9 * 3600, hrv: 30), baselines: nil).contains("HRV"))
    }

    @Test func `variants are stable within a day`() {
        let a = Sentences.pick(["one", "two", "three"], "2026-11-28", "sleep")
        #expect(a == Sentences.pick(["one", "two", "three"], "2026-11-28", "sleep"))
        let all = Set((1...20).map { Sentences.pick(["one", "two", "three"], "2026-11-\($0)", "sleep") })
        #expect(all.count > 1)
    }

    @Test func `sleep falls back to time in bed and marks estimates`() {
        #expect(Sentences.sleep(day(slept: nil).night!, day: day(slept: nil)).contains("in bed for {sleep} **8h 0m**"))
        let est = day(slept: 7 * 3600, estimated: true)
        #expect(Sentences.sleep(est.night!, day: est).contains("**about 7h 0m**"))
    }
}

@Suite struct SentenceAdviceTests {
    @Test func noPushWhenHRVIsDown() {
        let start = Date(timeIntervalSince1970: 1_795_830_000)
        let night = SleepNight(id: "2026-11-28", start: start, end: start.addingTimeInterval(8 * 3600),
                               segments: [StageSegment(stage: .light, start: start, end: start.addingTimeInterval(7 * 3600))],
                               heartRate: [], hrv: [], restingHR: nil, averageHRV: 30, temperatureDelta: nil,
                               respiratoryRate: nil, spo2: nil, coreScore: nil, stagingComplete: true, stagingSource: nil)
        var d = DayRecord(id: "2026-11-28", date: start, night: night, activity: nil, heartRate: [], stress: [])
        d.readiness = Score(value: 90, contributors: [])
        let text = Sentences.today(d, baselines: Baselines(restingHR: 55, hrv: 50, respiratoryRate: 14, sleepHours: 7.5))
        #expect(!text.contains("push"))
        #expect(!text.contains("primed"))
        #expect(!text.contains("Plenty in the tank"))
    }
}

@Suite(.serialized) struct PreferenceSyncTests {
    @Test func appliesTheIPhonesGoalsAndUnits() {
        let keys = [Preferences.energyKey, Preferences.temperatureKey, Preferences.distanceKey,
                    Preferences.calorieGoalKey, Preferences.stepGoalKey, Preferences.syncedKey,
                    Preferences.finishKey]
        defer { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }
        let summary: [String: Any] = ["nora_preferences": [
            "energy": "kilojoules", "temperature": "fahrenheit", "distance": "miles",
            "activeCalorieGoal": 650, "stepGoal": 9000, "finish": "roseGold", "bogus": "ignored"]]
        #expect(Preferences.apply(shared: summary))
        #expect(Preferences.energy == .kilojoules)
        #expect(Preferences.temperature == .fahrenheit)
        #expect(Preferences.distance == .miles)
        #expect(Preferences.activeCalorieGoal == 650)
        #expect(Preferences.stepGoal == 9000)
        #expect(Preferences.syncedFromPhone)
        #expect(Preferences.sharedFinish == "roseGold")
        #expect(!Preferences.apply(shared: summary), "same values: nothing changes")
        #expect(!Preferences.apply(shared: ["nora_preferences": ["energy": "furlongs", "stepGoal": -1,
                                                                 "finish": "../../etc"]]))
    }
}

@Suite struct VitalTests {
    @Test func insightReadsTheDemoWeek() throws {
        let snapshot = try #require(DemoData.snapshot())
        for vital in Vital.allCases {
            let text = vital.insight(days: Array(snapshot.days.suffix(30)), baselines: snapshot.baselines, personal: true)
            #expect(text.contains("**"), "\(vital): \(text)")
            #expect(!text.contains("nan"))
        }
    }

    @Test func noReadingsSaysSo() {
        let text = Vital.hrv.insight(days: [], baselines: .population, personal: false)
        #expect(text.hasPrefix("No readings yet"))
    }

    @Test func statsSpanTheReadings() throws {
        let snapshot = try #require(DemoData.snapshot())
        let stats = try #require(Vital.restingHR.stats(snapshot.days))
        #expect(stats.low <= stats.average && stats.average <= stats.high)
    }
}

struct TransportTests {
    @Test func `history bursts are recognised, control frames are not`() {
        #expect(RingLink.isHistoryPayload(Data([0x46, 0x02, 0x01, 0x02])))
        #expect(RingLink.isHistoryPayload(Data([0x2F, 0x02, 0x43, 0x00, 0x50, 0x00])))
        #expect(!RingLink.isHistoryPayload(Data([0x2F, 0x02, 0x42, 0x00])))   // batch summary
        #expect(!RingLink.isHistoryPayload(Data([0x46, 0x05, 0x01])))         // truncated
        #expect(!RingLink.isHistoryPayload(Data()))
    }

    @Test func `auth keys are normalised`() {
        #expect(Keychain.normalize("00112233 44556677 8899AABB CCDDEEFF") == "00112233445566778899aabbccddeeff")
        #expect(Keychain.normalize("abc") == nil)
    }
}

struct UpdateTests {
    @Test(arguments: [("0.2.0", "0.1.9", true), ("0.10.0", "0.9.3", true), ("1.0", "1.0.0", false),
                      ("0.1.0", "0.1.0", false), ("0.1.0", "0.2.0", false)])
    func `version comparison`(a: String, b: String, newer: Bool) {
        #expect(UpdateChecker.isNewer(a, than: b) == newer)
    }
}

struct RelayPairingTests {
    @Test func `pairing codes are normalised and formatted`() {
        #expect(PairingCode.normalize("abcd-2345") == "ABCD2345")
        #expect(PairingCode.normalize(" ABCD 2345 ") == "ABCD2345")
        #expect(PairingCode.normalize("ABCD-234O") == nil)   // O is not in the alphabet
        #expect(PairingCode.normalize("ABCD234") == nil)
        #expect(PairingCode.formatted("abcd2") == "ABCD-2")
        #expect(PairingCode.formatted("abcd23456789") == "ABCD-2345")
        #expect(PairingCode.formatted("ab") == "AB")
    }

    @Test func `proofs match the relay`() {
        // Vectors from desktop/relay/nora_relay.py `pair_proof` and `fingerprint`.
        let client = "0123456789abcdef0123456789abcdef", server = "fedcba9876543210fedcba9876543210"
        #expect(PairingCode.proof(code: "ABCD2345", side: "relay", host: "nora.tailnet-1234.ts.net",
                                  clientNonce: client, serverNonce: server)
            == "81f786cd7a6b9089e7728f720aa1c61791938e8cdbf990b030521d11cc521440")
        #expect(PairingCode.proof(code: "ABCD2345", side: "phone", host: "NORA.tailnet-1234.ts.net",
                                  clientNonce: client, serverNonce: server)
            == "07875d812d9be2842d432f41037b66419807a060778c566110a559be80e07274")
        #expect(PairingCode.fingerprint(token: String(repeating: "a", count: 43)) == "F00A-EC97")
        #expect(PairingCode.isNonce(PairingCode.nonce()))
        #expect(PairingCode.matches("ab", "ab"))
        #expect(!PairingCode.matches("ab", "ac"))
        #expect(!PairingCode.matches("ab", "abc"))
    }

    @Test func `pairing links are vetted like discovered relays`() {
        let endpoint = "endpoint=https%3A%2F%2Fnora.tailnet.ts.net%3A8443"
        let link = RelayPairingLink("nora-relay://pair?\(endpoint)&ipv4=100.90.1.2&code=ABCD2345")
        #expect(link?.endpoint == "https://nora.tailnet.ts.net:8443")
        #expect(link?.ipv4 == "100.90.1.2")
        #expect(link?.code == "ABCD2345")
        #expect(RelayPairingLink("nora-relay://pair?\(endpoint)&code=abcd-2345")?.ipv4 == nil)
        for bad in [
            "nora-relay://pair?endpoint=https%3A%2F%2Fevil.example.com%3A8443&code=ABCD2345",
            "nora-relay://pair?\(endpoint)&ipv4=192.168.1.2&code=ABCD2345",
            "nora-relay://pair?endpoint=https%3A%2F%2Fnora.tailnet.ts.net&code=ABCD2345",
            "nora-relay://pair?\(endpoint)&code=ABC",
            "nora-relay://pair?\(endpoint)&code=ABCD2345&code=ABCD2346",
            "https://pair?\(endpoint)&code=ABCD2345",
        ] {
            #expect(RelayPairingLink(bad) == nil)
        }
    }
}

