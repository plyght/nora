import SwiftUI

/// Sign in with ChatGPT, the account, the model and speed, and sign out.
/// Thinking depth isn't a setting: Nora thinks a medium amount for the daily
/// summary and hard for chat, at the nearest level each model supports.
struct IntelligenceSettingsView: View {
    @Environment(Intelligence.self) private var intelligence

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "sparkle")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                    Text("Nora writes your daily summary and answers questions about your data using your ChatGPT plan. No API key needed.")
                        .font(NoraFont.callout)
                        .foregroundStyle(Palette.textSecondary)
                }
                .padding(.vertical, 4)
            }

            accountSection

            if intelligence.status == .signedIn {
                modelSection
                speedSection
            }

            if let notice = intelligence.notice {
                Section {
                    Text(notice).font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                    if notice.contains("usage") {
                        Link("Open ChatGPT usage", destination: ResponsesError.usageSettingsURL)
                    }
                    Button("Dismiss") { intelligence.dismissNotice() }
                }
            }

            Section {
            } footer: {
                Text("When Nora writes or answers, it sends OpenAI a short digest of your scores, sleep, vitals and activity for the last two weeks, never ring serials, keys or locations. Nothing is stored on OpenAI's side for Nora (store is off). Usage counts toward your ChatGPT plan.")
            }
        }
        .navigationTitle("Nora Intelligence")
        .navigationBarTitleDisplayMode(.inline)
        .task { await intelligence.refreshModels() }
    }

    // MARK: Account

    @ViewBuilder
    private var accountSection: some View {
        Section("ChatGPT") {
            switch intelligence.status {
            case .signedIn, .planUnavailable:
                LabeledContent("Account", value: intelligence.email ?? "Signed in")
                if intelligence.status == .planUnavailable {
                    Text("Plan usage isn't available for this account. Nora needs ChatGPT Plus or Pro with plan usage allowed.")
                        .font(NoraFont.callout)
                        .foregroundStyle(Palette.textSecondary)
                    ContinueWithChatGPTButton()
                }
                Button("Sign out", role: .destructive) { Task { await intelligence.signOut() } }
            case .needsSignIn:
                Text("Your ChatGPT session ended.")
                    .font(NoraFont.callout)
                    .foregroundStyle(Palette.textSecondary)
                ContinueWithChatGPTButton()
                Button("Sign out", role: .destructive) { Task { await intelligence.signOut() } }
            case .signedOut, .signingIn:
                ContinueWithChatGPTButton()
            }
            if let error = intelligence.signInError {
                Text(error).font(NoraFont.caption).foregroundStyle(Palette.attention)
            }
        }
    }

    // MARK: Model

    @ViewBuilder
    private var modelSection: some View {
        Section {
            if intelligence.models.isEmpty {
                HStack {
                    Text(intelligence.isLoadingModels ? "Finding models" : "No models found")
                        .foregroundStyle(Palette.textSecondary)
                    Spacer()
                    if intelligence.isLoadingModels { ProgressView() }
                }
            } else {
                Picker("Model", selection: modelBinding) {
                    ForEach(intelligence.models) { m in
                        Text(m.displayName).tag(Optional(m.slug))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        } header: {
            Text("Model")
        } footer: {
            Text("The newest models your plan offers. New ones appear here on their own.")
        }
    }

    private var modelBinding: Binding<String?> {
        Binding(get: { intelligence.selectedModel?.slug },
                set: { intelligence.selectedModelSlug = $0 })
    }

    // MARK: Speed

    @ViewBuilder
    private var speedSection: some View {
        let speeds = intelligence.availableSpeeds
        Section {
            if speeds.count > 1 {
                Picker("Speed", selection: speedBinding(speeds)) {
                    ForEach(speeds) { s in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.title)
                            Text(s.detail).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                        }
                        .tag(s)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                if intelligence.checkingSpeed {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking this speed").font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                    }
                }
            } else {
                LabeledContent("Speed", value: "Standard")
            }
        } header: {
            Text("Speed")
        } footer: {
            Text(speeds.count > 1
                 ? "Applies to Ask Nora replies. Faster speeds use your ChatGPT allowance faster."
                 : "This model offers one speed.")
        }
    }

    private func speedBinding(_ speeds: [SpeedChoice]) -> Binding<SpeedChoice> {
        Binding(get: { speeds.contains(intelligence.speed) ? intelligence.speed : .standard },
                set: { intelligence.speed = $0 })
    }
}
