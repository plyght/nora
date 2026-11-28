import Charts
import NoraCore
import UIKit
import UniformTypeIdentifiers
import SwiftUI

struct RingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmForget = false
    @State private var showFind = false
    @State private var showRelay = false
    @State private var share: RingDataShare?
    @State private var dataBusy = false
    @State private var dataResult: String?
    @State private var importing = false
    @State private var hasCustomModel = Ring3DScene.customModelURL != nil
    @AppStorage("ring.keepModelMaterials") private var keepModelMaterials = false
    @AppStorage("nora.developerOptions") private var developerOptions = false
    @AppStorage("liveActivity.enabled") private var liveActivityOn = true

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    RingCard(device: model.snapshot?.device, finish: model.finish, shape: model.shape, usSize: model.ringSize, mode: model.mode,
                             modelRevision: model.modelRevision)
                        .padding(.horizontal, 16)

                    if model.mode == .ring {
                        RingBatteryCard(device: model.snapshot?.device)
                            .padding(.horizontal, 16)
                    }

                    syncSection

                    Button { showFind = true } label: {
                        Card(padding: 16) {
                            HStack(spacing: 14) {
                                Image(systemName: "location.viewfinder")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(Palette.textPrimary)
                                    .frame(width: 40, height: 40)
                                    .background(Palette.surfaceRaised, in: .circle)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Find My Ring").font(NoraFont.body.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                                    Text(model.locator.lastSeen.map { $0.connected ? "With you now" : "Last seen \(Format.relative($0.date))" } ?? "Last-seen location and nearby finder")
                                        .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Palette.textTertiary)
                            }
                        }
                    }
                    .buttonStyle(.pressable)
                    .padding(.horizontal, 16)
                    .sheet(isPresented: $showFind) { FindRingView() }
                    if model.mode == .ring {
                        backgroundSection
                    }
                    liveActivitySection

                    if model.mode == .ring {
                        Card(padding: 16) {
                            Toggle("Developer options", isOn: $developerOptions)
                        }
                        .padding(.horizontal, 16)
                    }
                    if model.mode == .ring && developerOptions {
                        Button { showRelay = true } label: {
                            Card(padding: 4) {
                                row("network", "Desktop relay", detail: RelayPublisher.shared.status)
                            }
                        }
                        .buttonStyle(.pressable)
                        .padding(.horizontal, 16)
                        .sheet(isPresented: $showRelay) { RelayPublisherView() }
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        SectionHeader(title: "Finish")
                        FinishPicker(selection: $model.finish)
                        Picker("Model", selection: $model.shape) {
                            ForEach(RingModel.allCases) { Text($0.name).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .disabled(hasCustomModel)
                        SizeStepper(size: $model.ringSize, range: model.shape.sizes)
                        customModelCard
                    }
                    .padding(.horizontal, 16)

                    VStack(alignment: .leading, spacing: 14) {
                        SectionHeader(title: "Software")
                        FirmwareCard(firmware: model.snapshot?.device.firmware)
                        AppUpdateCard(checker: model.updates)
                    }
                    .padding(.horizontal, 16)

                    VStack(alignment: .leading, spacing: 14) {
                        SectionHeader(title: "Data")
                        Card(padding: 4) {
                            VStack(spacing: 0) {
                                row("lock.shield", "Stored locally",
                                    detail: RelayPublisher.shared.configuration == nil
                                        ? "Desktop sharing is off." : "Shared with your private desktop relay.")
                                if model.mode == .ring {
                                    Divider().overlay(Palette.hairline).padding(.leading, 52)
                                    dataButton("square.and.arrow.up", "Export database", detail: "SQLite backup", action: .backup)
                                    Divider().overlay(Palette.hairline).padding(.leading, 52)
                                    dataButton("tablecells", "Export research data", detail: "Ring signals from the last 30 days", action: .research)
                                    Divider().overlay(Palette.hairline).padding(.leading, 52)
                                    dataButton("checkmark.shield", "Check database", detail: "Verify local history", action: .check)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)

                    Button(role: .destructive) { confirmForget = true } label: {
                        Text(model.mode == .demo ? "Leave demo" : "Forget this ring")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .padding(.horizontal, 16)
                    .confirmationDialog("Forget this ring?", isPresented: $confirmForget, titleVisibility: .visible) {
                        Button("Forget ring and erase data", role: .destructive) {
                            dismiss()
                            model.resetApp()
                        }
                    } message: {
                        Text("Removes the ring's key and all synced data from this iPhone. The ring itself is not reset.")
                    }

                    Text("Nora is independent and isn't affiliated with Oura.")
                        .font(NoraFont.caption)
                        .foregroundStyle(Palette.textTertiary)
                        .padding(.bottom, 24)
                }
                .padding(.top, 8)
            }
            .background(Palette.canvas)
            .navigationTitle("Ring")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .ringFinish(model.finish)
        .sheet(item: $share) { item in
            RingDataShareSheet(document: item.url)
                .onDisappear { try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent()) }
        }
        .alert("Ring data", isPresented: Binding(
            get: { dataResult != nil },
            set: { if !$0 { dataResult = nil } }
        )) {
            Button("OK", role: .cancel) { dataResult = nil }
        } message: {
            Text(dataResult ?? "")
        }
    }

    private func dataButton(_ icon: String, _ label: String, detail: String, action: RingDataAction) -> some View {
        Button {
            dataBusy = true
            let path = RingService.databaseURL.path
            Task {
                defer { dataBusy = false }
                do {
                    if let document = try await action.run(database: path) {
                        share = RingDataShare(url: document)
                    } else {
                        dataResult = "The history database passed its integrity check."
                    }
                } catch {
                    dataResult = error.localizedDescription
                }
            }
        } label: {
            row(icon, label, detail: detail)
        }
        .buttonStyle(.pressable)
        .disabled(dataBusy)
    }

    @ViewBuilder
    private var syncSection: some View {
        if model.mode == .ring {
            Card {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(syncTitle).font(NoraFont.body.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                        Text("Last synced \(Format.relative(model.connection.lastSync ?? RingService.lastSync))")
                            .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                    }
                    Spacer()
                    Button {
                        Task { await model.refresh() }
                    } label: {
                        if model.isRefreshing { ProgressView() } else { Text("Sync") }
                    }
                    .foregroundStyle(Palette.canvas)
                    .buttonStyle(.glassProminent)
                    .disabled(model.isRefreshing)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var customModelCard: some View {
        Card(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Custom 3D model").font(NoraFont.callout.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                        Text(hasCustomModel ? (Ring3DScene.customModelURL?.lastPathComponent ?? "") : "USDZ, SCN, DAE or OBJ — stays on this iPhone")
                            .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button(hasCustomModel ? "Replace" : "Import") { importing = true }
                        .buttonStyle(.glass)
                }
                if hasCustomModel {
                    Toggle("Keep the model's own materials", isOn: $keepModelMaterials)
                        .font(NoraFont.callout)
                        .onChange(of: keepModelMaterials) { _, _ in model.modelRevision += 1 }
                    Button("Remove custom model", role: .destructive) {
                        Ring3DScene.removeCustomModel()
                        hasCustomModel = false
                        model.modelRevision += 1
                    }
                    .font(NoraFont.callout)
                }
            }
        }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.usdz, .threeDContent, .sceneKitScene, .data]) { result in
            guard case .success(let url) = result else { return }
            do {
                try Ring3DScene.importCustomModel(from: url)
                hasCustomModel = true
                model.modelRevision += 1
            } catch {
                model.banner = error.localizedDescription
            }
        }
    }

    private var liveActivitySection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "Lock Screen")
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Live Activity", isOn: $liveActivityOn)
                        .font(NoraFont.callout.weight(.semibold))
                        .onChange(of: liveActivityOn) { _, on in model.live.liveActivity.enabled = on }
                    Text("Shows your live heart rate, HRV and stress on the Lock Screen and in the Dynamic Island.")
                        .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private var backgroundSection: some View {
        @Bindable var connection = model.connection
        return VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "When Nora is closed")
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    if !model.accessories.isRegistered {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "bolt.horizontal.circle").foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Stay connected even when swiped away")
                                    .font(NoraFont.callout.weight(.semibold))
                                Text("Register your ring with iOS once so it can bring Nora back whenever the ring is nearby.")
                                    .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                                Button("Register ring") {
                                    Task {
                                        _ = try? await model.accessories.register(knownPeripheral: RingService.peripheralID,
                                                                                   name: "Oura \(model.shape.name)")
                                        model.connection.stop()
                                        model.appBecameActive()
                                    }
                                }
                                .foregroundStyle(Palette.canvas)
                                .buttonStyle(.glassProminent)
                                .padding(.top, 4)
                            }
                        }
                        Divider().overlay(Palette.hairline)
                    }
                    Picker("Background", selection: $connection.backgroundMode) {
                        ForEach(RingConnection.BackgroundMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(connection.backgroundMode.detail)
                        .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                    Divider().overlay(Palette.hairline)
                    Toggle("Slow Live during likely sleep", isOn: $connection.sleepAwareLiveEnabled)
                        .font(NoraFont.callout.weight(.semibold))
                    Text("With Stay live, Nora checks in periodically during likely sleep when iOS allows background activity. Continuous readings resume when you open Nora or it detects you’re awake.")
                        .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private var syncTitle: String {
        if model.connection.isRunning { return model.connection.phase.label }
        if case .syncing(let stage) = model.ring.activity { return stage }
        return model.ring.lastError == nil ? "Up to date" : "Last sync failed"
    }

    private func row(_ symbol: String, _ title: String, detail: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(NoraFont.callout).foregroundStyle(Palette.textPrimary)
                Text(detail).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
            }
            Spacer()
        }
        .padding(14)
    }
}

/// The ring as a card: brushed metal surface in the ring's finish, the ring itself
/// turning on it, and its vitals in small type — like a card in Wallet.
struct RingCard: View {
    let device: DeviceStatus?
    let finish: RingFinish
    var shape: RingModel = .ring4
    var usSize = 9
    let mode: AppModel.Mode?
    var modelRevision = 0

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color(hex: 0x141518))
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 1)
                )

            Ring3DView(finish: finish, shape: shape, usSize: usSize, interactive: false, modelRevision: modelRevision)
                .frame(width: 230, height: 230)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .offset(x: 46, y: 8)

            VStack(alignment: .leading, spacing: 6) {
                Text(mode == .demo ? "DEMO" : "NORA")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(2.5)
                    .foregroundStyle(.white.opacity(0.6))
                Text(device?.name ?? "Your ring")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
                Text("\(shape.name) · \(finish.name) · Size \(usSize)").font(NoraFont.callout).foregroundStyle(.white.opacity(0.7))
                Spacer()
                HStack(spacing: 18) {
                    label("battery.75percent", device?.battery.map { "\($0)%" } ?? "–")
                    if let fw = device?.firmware { label("cpu", fw) }
                    if let serial = device?.serial { label("number", String(serial.suffix(6))) }
                }
            }
            .padding(22)
        }
        .frame(height: 210)
        .clipShape(.rect(cornerRadius: 28, style: .continuous))
        
        .environment(\.colorScheme, .dark)
    }

    private func label(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.system(size: 13, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.8))
    }
}

/// Horizontal finish swatches; selecting one re-themes the whole app live.
struct FinishPicker: View {
    @Binding var selection: RingFinish

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 12) {
                ForEach(RingFinish.allCases) { f in
                    Button {
                        withAnimation(Motion.standard) { selection = f }
                    } label: {
                        VStack(spacing: 8) {
                            Circle()
                                .fill(AngularGradient(colors: f.metal + [f.metal[0]], center: .center, angle: .degrees(-40)))
                                .frame(width: 52, height: 52)
                                .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                                .padding(4)
                                .overlay(Circle().strokeBorder(selection == f ? Color.primary.opacity(0.85) : .clear, lineWidth: 2))
                            Text(f.name)
                                .font(.system(size: 12, weight: selection == f ? .semibold : .regular))
                                .foregroundStyle(selection == f ? Palette.textPrimary : Palette.textSecondary)
                                .lineLimit(1)
                        }
                        .frame(width: 84)
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel(f.name)
                    .accessibilityAddTraits(selection == f ? .isSelected : [])
                }
            }
            .padding(.horizontal, 4)
        }
        .scrollIndicators(.hidden)
        .sensoryFeedback(.selection, trigger: selection)
    }
}

/// Ring size stepper with the real dimensions it implies.
struct SizeStepper: View {
    @Binding var size: Int
    let range: ClosedRange<Int>

    var body: some View {
        Stepper(value: $size, in: range) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Size \(size)").font(NoraFont.callout.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                Text(String(format: "%.1f mm inside", RingModel.innerDiameterMM(usSize: size)))
                    .font(NoraFont.caption.monospacedDigit()).foregroundStyle(Palette.textSecondary)
            }
        }
        .onChange(of: range) { _, r in size = size.clamped(to: r) }
    }
}

private struct RingBatteryCard: View {
    let device: DeviceStatus?

    private var recent: [TimedValue] {
        let cutoff = Date.now.addingTimeInterval(-7 * 86_400)
        return (device?.batteryHistory ?? []).filter { $0.date >= cutoff }
    }

    private var estimateText: String? {
        if let estimate = BatteryTrend.estimate(recent) {
            let duration = Duration.seconds(estimate.remaining).formatted(
                .units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2)
            )
            return estimate.charging ? "About \(duration) until full" : "About \(duration) left"
        }
        return nil
    }

    var body: some View {
        let points = recent
        Card(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Label("Battery", systemImage: "battery.75percent")
                        .font(NoraFont.body.weight(.semibold))
                    Spacer()
                    if let percent = device?.battery {
                        Text("\(percent)%").monospacedDigit()
                            .contentTransition(.numericText(value: Double(percent)))
                    }
                }
                if points.count > 1 {
                    RingBatteryChart(points: points)
                    HStack(spacing: 5) {
                        Image(systemName: "bolt.fill").foregroundStyle(.green)
                        Text("Battery level rising")
                    }
                    .font(NoraFont.caption)
                    .foregroundStyle(Palette.textSecondary)
                }
                if let estimateText {
                    Text(estimateText).font(NoraFont.body.weight(.medium))
                } else if let latest = device?.batteryHistory?.last,
                          Date.now.timeIntervalSince(latest.date) > 6 * 3_600 {
                    Text("Waiting for a fresh battery reading")
                        .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                } else if points.last?.value == 100 {
                    Text("Fully charged").font(NoraFont.body.weight(.medium))
                } else {
                    Text("Collecting readings for a time estimate")
                        .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
                if let latest = (device?.batteryHistory ?? []).last {
                    Text("Last reading \(latest.date.formatted(.relative(presentation: .named)))")
                        .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
            }
            .foregroundStyle(Palette.textPrimary)
            .animation(.easeOut(duration: 0.25), value: device?.battery)
        }
    }
}

private struct RingBatteryChart: View {
    let points: [TimedValue]

    private struct Segment: Identifiable {
        let id: Int
        let earlier: TimedValue
        let later: TimedValue
        var charging: Bool { BatteryTrend.chargingSegment(from: earlier, to: later) }
    }

    private var segments: [Segment] {
        zip(points, points.dropFirst()).enumerated().compactMap { index, pair in
            guard pair.1.date.timeIntervalSince(pair.0.date) <= 6 * 3_600 else { return nil }
            return Segment(id: index, earlier: pair.0, later: pair.1)
        }
    }

    var body: some View {
        Chart {
            ForEach(segments) { segment in
                mark(segment.earlier, in: segment)
                mark(segment.later, in: segment)
            }
            if let latest = points.last {
                PointMark(x: .value("Time", latest.date), y: .value("Battery percent", latest.value))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .chartYScale(domain: 0.0...100.0)
        .chartYAxis {
            AxisMarks(values: [0.0, 50.0, 100.0]) {
                AxisGridLine()
                AxisValueLabel()
            }
        }
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
        .frame(height: 112)
        .accessibilityLabel("Battery level over the last seven days")
    }

    private func mark(_ reading: TimedValue, in segment: Segment) -> some ChartContent {
        let width: CGFloat = segment.charging ? 3 : 2
        let color = segment.charging ? Color.green : Color.accentColor
        return LineMark(
            x: .value("Time", reading.date),
            y: .value("Battery percent", reading.value),
            series: .value("Interval", String(segment.id))
        )
        .foregroundStyle(color)
        .lineStyle(StrokeStyle(lineWidth: width, lineCap: .round))
    }
}

private struct RingDataShare: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct RingDataShareSheet: UIViewControllerRepresentable {
    let document: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [document], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private nonisolated enum RingDataAction: Sendable {
    case backup, research, check

    @concurrent
    nonisolated func run(database path: String) async throws -> URL? {
        guard FileManager.default.fileExists(atPath: path) else {
            throw RingDataError.noHistory
        }
        if case .check = self {
            guard try databaseIntegrity(dbPath: path) == "ok" else { throw RingDataError.integrity }
            return nil
        }
        let folder = URL.temporaryDirectory.appending(path: "Nora-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            switch self {
            case .backup:
                let destination = folder.appending(path: "Nora-Ring.sqlite")
                try exportDatabase(dbPath: path, outPath: destination.path)
                return destination
            case .research:
                let end = Date.now
                let start = end.addingTimeInterval(-30 * 86_400)
                let streams = ["rr_intervals", "rr_quality", "sleep_movement_30s", "motion_30s", "spo2_raw", "skin_temperature"]
                let file = try researchExport(
                    dbPath: path,
                    startUnix: start.timeIntervalSince1970,
                    endUnix: end.timeIntervalSince1970,
                    streams: streams,
                    tzOffsetHours: Double(TimeZone.current.secondsFromGMT()) / 3_600,
                    outDir: folder.path
                )
                return URL(fileURLWithPath: file)
            case .check:
                return nil
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}

private enum RingDataError: LocalizedError {
    case noHistory, integrity

    var errorDescription: String? {
        switch self {
        case .noHistory: "Sync your ring before using the history database."
        case .integrity: "The history database could not be verified."
        }
    }
}
