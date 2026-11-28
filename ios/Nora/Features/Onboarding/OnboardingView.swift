import SwiftUI

struct OnboardingView: View {
    enum Step: Int { case welcome, finish, connect, pair, key }

    @Environment(AppModel.self) private var model
    @State private var step: Step = .welcome
    @State private var keyText = ""
    @State private var working = false
    @State private var error: String?
    @State private var success = false
    @Namespace private var ns

    var body: some View {
        @Bindable var model = model
        ZStack(alignment: .top) {
            Atmosphere(mood: model.finish.accent, intensity: 0.5, height: 0.8)
                .animation(Motion.standard, value: model.finish)

            VStack(spacing: 0) {
                if step != .welcome {
                    HStack {
                        Button { back() } label: {
                            Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold))
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .accessibilityLabel("Back")
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                }

                Ring3DView(finish: model.finish, shape: model.shape, usSize: model.ringSize, interactive: true,
                           modelRevision: model.modelRevision)
                    .frame(height: step == .welcome ? 360 : 260)
                    .padding(.top, step == .welcome ? 40 : 0)

                Group {
                    switch step {
                    case .welcome: welcome
                    case .finish: finish($model.finish, $model.shape, $model.ringSize)
                    case .connect: connect
                    case .pair: pair
                    case .key: key
                    }
                }
                .padding(.horizontal, 24)
                .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 12)),
                                        removal: .opacity))
                Spacer(minLength: 0)
            }
        }
        .animation(Motion.standard, value: step)
        .sensoryFeedback(.success, trigger: success)
    }

    // MARK: Steps

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 28) {
            headline(dim: "Your ring,", bright: "live.")
            Text("Sleep, recovery and your heart, read straight from your ring. No account, no cloud — it all stays on this iPhone.")
                .font(NoraFont.body)
                .foregroundStyle(Palette.textSecondary)
            primary("Get started") { go(.finish) }
        }
    }

    private func finish(_ finish: Binding<RingFinish>, _ shape: Binding<RingModel>, _ size: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            headline(dim: "Which ring", bright: "is yours?")
            Text("Nora takes its colours from your ring's finish.")
                .font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
            FinishPicker(selection: finish)
            Picker("Model", selection: shape) {
                ForEach(RingModel.allCases) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            SizeStepper(size: size, range: shape.wrappedValue.sizes)
            primary("Continue") { go(.connect) }
        }
    }

    private var connect: some View {
        VStack(alignment: .leading, spacing: 16) {
            headline(dim: "Connect", bright: "your ring.")
            choice("sparkles", "Pair a ring", detail: "For a ring that's been factory-reset. Nora creates its own key.") {
                go(.pair)
            }
            choice("key", "I have a key", detail: "Use the 32-character auth key from an existing pairing.") {
                go(.key)
            }
            choice("play.circle", "Explore with demo data", detail: "See everything Nora does with a simulated month.") {
                model.completeOnboarding(mode: .demo)
            }
        }
    }

    private var pair: some View {
        VStack(alignment: .leading, spacing: 20) {
            headline(dim: "Wear it,", bright: "keep it close.")
            VStack(alignment: .leading, spacing: 10) {
                bullet("1", "Factory-reset the ring (it will no longer sync with any other app).")
                bullet("2", "Put it on your finger or on the charger, next to your iPhone.")
                bullet("3", "Tap Pair and allow Bluetooth.")
            }
            status
            primary(working ? "Pairing…" : "Pair", disabled: working) { Task { await runPair(key: nil) } }
        }
    }

    private var key: some View {
        VStack(alignment: .leading, spacing: 20) {
            headline(dim: "Enter", bright: "your key.")
            TextField("00112233 44556677 8899aabb ccddeeff", text: $keyText, axis: .vertical)
                .font(.system(size: 17, weight: .medium, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(16)
                .background(Palette.surface, in: .rect(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Palette.hairline))
            Text("Stored in the iOS Keychain on this device only.")
                .font(NoraFont.caption).foregroundStyle(Palette.textTertiary)
            status
            primary(working ? "Connecting…" : "Connect", disabled: working || Keychain.normalize(keyText) == nil) {
                Task { await runPair(key: Keychain.normalize(keyText)) }
            }
        }
    }

    @ViewBuilder private var status: some View {
        if let error {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(NoraFont.callout)
                .foregroundStyle(Palette.attention)
        }
    }

    // MARK: Actions

    private func runPair(key: String?) async {
        working = true
        error = nil
        defer { working = false }
        do {
            // Register through AccessorySetupKit first: it's what lets iOS bring the
            // ring link back even after Nora is swiped away.
            _ = try await model.accessories.register(knownPeripheral: RingService.peripheralID)
            _ = try await model.ring.pair(existingKey: key)
            success.toggle()
            model.completeOnboarding(mode: .ring)
            Task { await model.refresh() }
        } catch is CancellationError {
            // Picker dismissed — nothing to report.
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func go(_ s: Step) { error = nil; step = s }

    private func back() {
        switch step {
        case .finish: go(.welcome)
        case .connect: go(.finish)
        case .pair, .key: go(.connect)
        case .welcome: break
        }
    }

    // MARK: Pieces

    /// Two-tone headline: the quiet part, then the part that matters.
    private func headline(dim: String, bright: String) -> some View {
        Text("\(Text(dim + " ").foregroundStyle(Palette.textTertiary))\(Text(bright).foregroundStyle(Palette.textPrimary))")
            .font(.system(size: 40, weight: .semibold))
            .tracking(-1.2)
            .lineSpacing(-2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    private func primary(_ title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.extraLarge)
        .disabled(disabled)
        .padding(.top, 6)
    }

    private func choice(_ symbol: String, _ title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.tint)
                    .frame(width: 44, height: 44)
                    .background(Palette.surfaceRaised, in: .circle)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(NoraFont.body.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                    Text(detail).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.textTertiary)
            }
            .padding(14)
            .background(Palette.surface, in: .rect(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Palette.hairline))
        }
        .buttonStyle(.pressable)
    }

    private func bullet(_ n: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(n)
                .font(.system(size: 13, weight: .bold).monospacedDigit())
                .foregroundStyle(Palette.textSecondary)
                .frame(width: 22, height: 22)
                .background(Palette.surfaceRaised, in: .circle)
            Text(text).font(NoraFont.callout).foregroundStyle(Palette.textPrimary)
        }
    }
}
