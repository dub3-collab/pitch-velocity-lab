// Store.swift
// Settings, calibration and the pitch log, kept on the phone.

import Foundation
import Combine

struct LoggedPitch: Codable, Identifiable, Equatable {
    var id = UUID()
    var date = Date()
    var pitcher: String
    var metrics: PitchMetrics
    var radarVelo: Double?
    var radarExt: Double?
    /// Pitch type tag such as FB, SL, CH. Optional so older saved logs still load.
    var type: String?
    /// "R" or "L" (behind-the-mound pitches)
    var throwsHand: String? = nil
}

let pitchTypes = ["FB", "2S", "CT", "SL", "SW", "CB", "CH", "SPL", "KN", "Throw"]

final class Store: ObservableObject {
    @Published var settings: PitchSettings { didSet { save(settings, key: "settings") } }
    @Published var calibration: Calibration? { didSet { save(calibration, key: "calibration") } }
    @Published var pitcher: String { didSet { UserDefaults.standard.set(pitcher, forKey: "pitcher") } }
    /// Pitch type applied to the next pitches ("" = untagged).
    @Published var pitchType: String { didSet { UserDefaults.standard.set(pitchType, forKey: "pitchType") } }
    @Published var announce: Bool { didSet { UserDefaults.standard.set(announce, forKey: "announce") } }
    @Published var fastShutter: Bool { didSet { UserDefaults.standard.set(fastShutter, forKey: "fastShutter") } }
    @Published var log: [LoggedPitch] = [] { didSet { saveLog() } }
    /// "radar" (hand-held, any angle), "bullpen", "catch", "net" or "behind"
    @Published var setup: String { didSet { UserDefaults.standard.set(setup, forKey: "setup") } }
    /// Throwing distance in feet for catch play and nets (bullpen is always 60 ft 6 in).
    @Published var distance: Double { didSet { UserDefaults.standard.set(distance, forKey: "distance") } }
    @Published var autoFind: Bool { didSet { UserDefaults.standard.set(autoFind, forKey: "autoFind") } }
    /// Four points for the behind-the-mound view (both rubber corners, both plate corners).
    @Published var behindCalibration: BehindCalibration? { didSet { save(behindCalibration, key: "behindCalibration") } }
    /// "R" or "L": which way is arm side for run.
    @Published var throwsHand: String { didSet { UserDefaults.standard.set(throwsHand, forKey: "throwsHand") } }

    var isBullpen: Bool { setup == "bullpen" }
    var isBehind: Bool { setup == "behind" }
    var isRadar: Bool { setup == "radar" }
    var setupName: String { ["radar": "Radar", "bullpen": "Bullpen", "catch": "Catch play", "net": "Net or wall", "behind": "Behind the mound"][setup] ?? "Bullpen" }

    init() {
        let d = UserDefaults.standard
        settings = Store.load(PitchSettings.self, key: "settings") ?? PitchSettings()
        calibration = Store.load(Calibration.self, key: "calibration")
        pitcher = d.string(forKey: "pitcher") ?? ""
        pitchType = d.string(forKey: "pitchType") ?? ""
        announce = d.object(forKey: "announce") as? Bool ?? true
        fastShutter = d.object(forKey: "fastShutter") as? Bool ?? true
        setup = d.string(forKey: "setup") ?? "radar"
        distance = d.object(forKey: "distance") as? Double ?? 60
        autoFind = d.object(forKey: "autoFind") as? Bool ?? true
        behindCalibration = Store.load(BehindCalibration.self, key: "behindCalibration")
        throwsHand = d.string(forKey: "throwsHand") ?? "R"
        if let data = try? Data(contentsOf: Store.logURL),
           let l = try? JSONDecoder().decode([LoggedPitch].self, from: data) {
            log = l
        }
    }

    private static var logURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("pitch-log.json")
    }

    private func saveLog() {
        if let data = try? JSONEncoder().encode(log) { try? data.write(to: Store.logURL, options: .atomic) }
    }

    private func save<T: Encodable>(_ v: T?, key: String) {
        if let v = v, let data = try? JSONEncoder().encode(v) {
            UserDefaults.standard.set(data, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private static func load<T: Decodable>(_ t: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(t, from: data)
    }

    // MARK: radar comparison

    struct Diff { var mean: Double; var spread: Double; var n: Int }

    private func diff(_ values: [Double]) -> Diff? {
        guard !values.isEmpty else { return nil }
        let m = values.reduce(0, +) / Double(values.count)
        let sd = values.count > 1 ? sqrt(values.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(values.count - 1)) : 0
        return Diff(mean: m, spread: sd, n: values.count)
    }

    var veloDiff: Diff? { diff(log.compactMap { p in p.radarVelo.map { p.metrics.velo - $0 } }) }
    var extDiff: Diff? {
        diff(log.compactMap { p in
            guard let r = p.radarExt, let e = p.metrics.extensionFt else { return nil }
            return e - r
        })
    }

    struct SummaryRow: Identifiable {
        var id: String { pitcher + "|" + type }
        let pitcher: String, type: String, count: Int, top: Double, avg: Double, ivb: Double?, ext: Double?, run: Double?
    }

    /// Per pitcher and pitch type: count, top and average velocity, average IVB and extension.
    var summary: [SummaryRow] {
        var groups: [String: [LoggedPitch]] = [:]
        var order: [String] = []
        for p in log {
            let k = p.pitcher + "|" + (p.type ?? "")
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(p)
        }
        func avg(_ xs: [Double]) -> Double? { xs.isEmpty ? nil : xs.reduce(0, +) / Double(xs.count) }
        return order.map { k in
            let ps = groups[k]!
            let v = ps.map { $0.metrics.velo }
            return SummaryRow(pitcher: ps[0].pitcher.isEmpty ? "–" : ps[0].pitcher, type: ps[0].type ?? "–", count: ps.count,
                              top: v.max() ?? 0, avg: avg(v) ?? 0,
                              ivb: avg(ps.compactMap { $0.metrics.ivb }), ext: avg(ps.compactMap { $0.metrics.extensionFt }), run: avg(ps.compactMap { $0.metrics.run }))
        }
    }

    var csv: String {
        let f = ISO8601DateFormatter()
        func n(_ v: Double?, _ d: Int = 2) -> String { v.map { String(format: "%.\(d)f", $0) } ?? "" }
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        var rows = ["pitch,time,pitcher,velo_mph,perceived_mph,extension_ft,release_height_ft,plate_velo_mph,time_to_plate_ms,flight_time_ms,points,radar_velo,radar_ext,correction_mph,setup,throw_distance_ft,ivb_in,vaa_deg,pitch_type,run_in_arm_side,release_side_ft,plate_side_in,plate_height_ft,throws"]
        for (i, p) in log.enumerated() {
            let m = p.metrics
            rows.append([String(i + 1), f.string(from: p.date), q(p.pitcher), n(m.velo), n(m.perceived), n(m.extensionFt),
                         n(m.releaseHeightFt), n(m.plateVelo), n(m.timeToPlate * 1000, 0), n(m.flightTime.map { $0 * 1000 }, 0),
                         String(m.points), n(p.radarVelo, 1), n(p.radarExt), n(settings.correctionMph, 1), m.bullpen ? "bullpen" : "throw", n(m.throwDistance, 1), n(m.ivb, 1), n(m.vaa, 1), q(p.type ?? ""), n(m.run, 1), n(m.releaseSide), n(m.plateSide.map { $0 * 12 }, 1), n(m.plateHeight), p.throwsHand ?? ""].joined(separator: ","))
        }
        return rows.joined(separator: "\n")
    }
}
