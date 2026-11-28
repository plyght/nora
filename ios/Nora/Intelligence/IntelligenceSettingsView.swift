import SwiftUI

/// Sign in with ChatGPT, the account, the model and speed, and sign out.
/// Thinking depth isn't a setting: Nora thinks a medium amount for the daily
/// summary and hard for chat, at the nearest level each model supports.
struct IntelligenceSettingsView: View {
    @Environment(Intelligence.self) private var intelligence

    var body: some View {
        List {
            accountSection

            if intelligence.status == .signedIn {
                modelSection
                speedSection
            }

            if let notice = intelligence.notice {
                Section {
                    Text(notice).font(NoraFont.callout).foregroundStyle(Palette.textPrimary)
                    if notice.contains("usage") {
                        Link(destination: ResponsesError.usageSettingsURL) {
                            SettingsRow(icon: "arrow.up.right.square", title: "Open ChatGPT usage") { SettingsChevron() }
                        }
                    }
                    Button { intelligence.dismissNotice() } label: {
                        SettingsRow(icon: "xmark.circle", title: "Dismiss")
                    }
                }
                .listRowBackground(Palette.surface)
            }

            Section {
            } footer: {
                Text("Nora sends OpenAI a short digest of the last two weeks (scores, sleep, vitals and activity), never ring serials, keys or locations. Nothing is stored for Nora on OpenAI's side, and usage counts toward your ChatGPT plan.")
            }
        }
        .settingsList()
        .navigationTitle("Nora Intelligence")
        .navigationBarTitleDisplayMode(.inline)
        .task { await intelligence.refreshModels() }
    }

    // MARK: Account

    @ViewBuilder
    private var accountSection: some View {
        switch intelligence.status {
        case .signedIn, .planUnavailable, .needsSignIn:
            Section {
                SettingsRow(icon: "person.crop.circle", title: "ChatGPT",
                            caption: accountCaption, value: intelligence.email)
                if intelligence.status != .signedIn {
                    ContinueWithChatGPTButton()
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                }
                Button { Task { await intelligence.signOut() } } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                            .font(.system(size: 16, weight: .medium))
                            .frame(width: 24)
                        Text("Sign out").font(NoraFont.body)
                        Spacer()
                    }
                    .foregroundStyle(Palette.attention)
                    .frame(minHeight: 32)
                    .contentShape(.rect)
                }
            } header: {
                Text("Account")
            } footer: {
                if let error = intelligence.signInError { Text(error) }
            }
            .listRowBackground(Palette.surface)
        case .signedOut, .signingIn:
            Section {
                VStack(alignment: .leading, spacing: 20) {
                    NoraHeadline(dim: "Ask Nora", bright: "anything.", size: 30)
                    Text("Nora writes your daily summaries and answers questions about your data, using your ChatGPT plan. No API key needed.")
                        .font(NoraFont.callout)
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ContinueWithChatGPTButton()
                    if let error = intelligence.signInError {
                        Text(error).font(NoraFont.caption).foregroundStyle(Palette.attention)
                    }
                }
                .padding(.vertical, 8)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: Layout.textInset, bottom: 0, trailing: Layout.textInset))
        }
    }

    private var accountCaption: String? {
        switch intelligence.status {
        case .needsSignIn: "Session ended. Sign in again."
        case .planUnavailable: "Plan usage isn't available for this account."
        default: nil
        }
    }

    // MARK: Model

    @ViewBuilder
    private var modelSection: some View {
        Section {
            if intelligence.models.isEmpty {
                SettingsRow(icon: "sparkle", title: intelligence.isLoadingModels ? "Finding models" : "No models found") {
                    if intelligence.isLoadingModels { ProgressView() }
                }
            } else {
                ForEach(intelligence.models) { m in
                    Button { intelligence.selectedModelSlug = m.slug } label: {
                        OptionRow(title: m.displayName, selected: m.slug == intelligence.selectedModel?.slug)
                    }
                }
            }
        } header: {
            Text("Model")
        } footer: {
            Text("The newest models your plan offers. New ones appear here on their own.")
        }
        .listRowBackground(Palette.surface)
    }


    // MARK: Speed

    @ViewBuilder
    private var speedSection: some View {
        let speeds = intelligence.availableSpeeds
        Section {
            ForEach(speeds) { speed in
                Button { intelligence.speed = speed } label: {
                    OptionRow(title: speed.title, caption: speeds.count > 1 ? speed.detail : nil,
                              selected: speeds.count == 1 || speed == intelligence.speed)
                }
            }
            if intelligence.checkingSpeed {
                SettingsRow(icon: "hourglass", title: "Checking this speed") { ProgressView() }
            }
        } header: {
            Text("Speed")
        } footer: {
            Text(speeds.count > 1
                 ? "For Ask Nora replies. Faster speeds use your ChatGPT allowance faster."
                 : "This model offers one speed.")
        }
        .listRowBackground(Palette.surface)
    }

}

/// A pick-one row: the title (and an optional caption) with a checkmark when chosen.
private struct OptionRow: View {
    let title: String
    var caption: String?
    let selected: Bool

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(NoraFont.body).foregroundStyle(Palette.textPrimary)
                if let caption {
                    Text(caption).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "checkmark")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Palette.textPrimary)
                .opacity(selected ? 1 : 0)
        }
        .frame(minHeight: 32)
        .contentShape(.rect)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
