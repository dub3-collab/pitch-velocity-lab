// LogViews.swift
// The pitch log with radar comparison, and settings.

import SwiftUI

struct LogView: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    comparison
                }
                if !store.log.isEmpty {
                    Section("Session summary") {
                        ForEach(store.summary) { r in
                            HStack(spacing: 12) {
                                Text(r.pitcher).bold()
                                Text(r.type).foregroundStyle(.secondary)
                                Text("\(r.count)×")
                                Spacer()
                                Text(String(format: "top %.1f", r.top))
                                Text(String(format: "avg %.1f", r.avg))
                                if let i = r.ivb { Text(String(format: "%.0f in IVB", i)) }
                                if let e = r.ext { Text(String(format: "%.2f ft", e)) }
                                if let rn = r.run { Text(String(format: "%.0f in run", rn)) }
                            }
                            .font(.subheadline.monospacedDigit())
                        }
                    }
                }
                Section("Pitches") {
                    if store.log.isEmpty {
                        Text("No pitches yet.").foregroundStyle(.secondary)
                    }
                    ForEach(store.log.reversed()) { p in
                        PitchRow(p: binding(for: p), number: (store.log.firstIndex(where: { $0.id == p.id }) ?? 0) + 1)
                    }
                    .onDelete { idx in
                        let rev = Array(store.log.reversed()); let ids = idx.map { rev[$0].id }
                        store.log.removeAll { ids.contains($0.id) }
                    }
                }
            }
            .navigationTitle("Pitch log")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: store.csv, preview: SharePreview("Pitch log CSV")) {
                        Label("Export CSV", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
    }

    /// Binding by id, so deleting rows never reads a stale index.
    private func binding(for p: LoggedPitch) -> Binding<LoggedPitch> {
        Binding(
            get: { store.log.first(where: { $0.id == p.id }) ?? p },
            set: { nv in if let i = store.log.firstIndex(where: { $0.id == p.id }) { store.log[i] = nv } }
        )
    }

    private var comparison: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Type the Trackman or Rapsodo reading into each pitch. The averages show how far the app is off.")
                .font(.footnote).foregroundStyle(.secondary)
            HStack(spacing: 24) {
                stat("Velocity, app minus radar", store.veloDiff, "mph", 1)
                stat("Extension, app minus radar", store.extDiff, "ft", 2)
            }
            if let d = store.veloDiff, d.n >= 3 {
                let suggested = store.settings.correctionMph - d.mean
                Button(String(format: "Apply velocity correction of %+.1f mph", suggested)) {
                    store.settings.correctionMph = (suggested * 10).rounded() / 10
                }
                .buttonStyle(.borderedProminent)
                Text("Applies to new pitches only.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func stat(_ title: String, _ d: Store.Diff?, _ unit: String, _ digits: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(d.map { String(format: "%+.\(digits)f \(unit)", $0.mean) } ?? "–").font(.title2.bold().monospacedDigit())
            Text(d.map { String(format: "±%.\(digits)f spread, %d pitches", $0.spread, $0.n) } ?? "no radar numbers yet")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct PitchRow: View {
    @Binding var p: LoggedPitch
    let number: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("#\(number)").font(.headline)
                Text(p.pitcher.isEmpty ? "–" : p.pitcher)
                Picker("Type", selection: Binding(get: { p.type ?? "" }, set: { p.type = $0.isEmpty ? nil : $0 })) {
                    Text("Type").tag("")
                    ForEach(pitchTypes, id: \.self) { Text($0).tag($0) }
                }
                .pickerStyle(.menu)
                Spacer()
                Text(p.date, style: .time).foregroundStyle(.secondary).font(.caption)
            }
            HStack(spacing: 14) {
                Text(String(format: "%.1f mph", p.metrics.velo)).bold()
                Text(p.metrics.perceived.map { String(format: "%.1f perceived", $0) } ?? "")
                Text(p.metrics.extensionFt.map { String(format: "%.2f ft ext", $0) } ?? "")
                Text(p.metrics.ivb.map { String(format: "%.0f in IVB", $0) } ?? "")
                Text(p.metrics.run.map { String(format: "%.0f in %@ run", abs($0), $0 >= 0 ? "arm" : "glove") } ?? "")
            }
            .font(.subheadline.monospacedDigit())
            HStack {
                Text("Radar").font(.caption).foregroundStyle(.secondary)
                TextField("velo", value: $p.radarVelo, format: .number.precision(.fractionLength(0...1)))
                    .keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 80)
                TextField("ext ft", value: $p.radarExt, format: .number.precision(.fractionLength(0...2)))
                    .keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 80)
                if let r = p.radarVelo {
                    Text(String(format: "%+.1f", p.metrics.velo - r)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct SettingsView: View {
    @ObservedObject var store: Store
    @ObservedObject var camera: CameraController
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Camera") {
                    LabeledContent("Format", value: camera.formatText)
                    Toggle("Fast shutter (sharper ball, needs light)", isOn: $store.fastShutter)
                    VStack(alignment: .leading) {
                        Text(String(format: "Zoom %.1fx", camera.zoom))
                        Slider(value: Binding(get: { camera.zoom }, set: { camera.setZoom($0) }), in: 1...max(1.01, camera.maxZoom))
                        Text("Changing zoom clears the calibration.").font(.caption).foregroundStyle(.secondary)
                    }
                    .onChange(of: camera.zoom) { _, _ in
                        if store.calibration != nil { store.calibration = nil; camera.setCalibration(nil) }
                        if store.behindCalibration != nil { store.behindCalibration = nil; camera.setBehindCalibration(nil) }
                    }
                }
                Section("Setup") {
                    Toggle("Find the rubber and plate automatically", isOn: $store.autoFind)
                    Text("In Catch and Net/wall, mark the thrower and the target once and set the distance. The app then measures how far each throw went by itself, even after you back up, as long as the phone doesn't move.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Behind the mound") {
                    Text("Film from behind the mound, up high (8 ft or more) and a few feet to the side so the pitcher does not hide the plate. Behind the catcher works too. Mark both front corners of the rubber and both front corners of the plate. Run and ride use the average extension below.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Results") {
                    Toggle("Say the velocity out loud", isOn: $store.announce)
                    Stepper(String(format: "Average extension %.1f ft", store.settings.avgExtension),
                            value: $store.settings.avgExtension, in: 4...8, step: 0.1)
                    Stepper(String(format: "Drag: %.1f%% speed lost to the plate", store.settings.dragPct),
                            value: $store.settings.dragPct, in: 0...15, step: 0.5)
                    Stepper(String(format: "Velocity correction %+.1f mph", store.settings.correctionMph),
                            value: $store.settings.correctionMph, in: -10...10, step: 0.1)
                    Stepper(String(format: "Mound height %.1f in", store.settings.moundInches),
                            value: $store.settings.moundInches, in: 0...12, step: 0.5)
                    Text("Perceived velocity is the speed a pitch released at the average extension would need to reach the plate in the same time.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Button("Clear the pitch log", role: .destructive) { confirmClear = true }
                }
            }
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .confirmationDialog("Delete all \(store.log.count) pitches?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Delete all", role: .destructive) { store.log.removeAll() }
            }
        }
    }
}
