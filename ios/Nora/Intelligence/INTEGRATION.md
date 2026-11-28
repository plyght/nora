# Nora Intelligence: integration

Nora Intelligence uses the user's ChatGPT plan through OpenAI's official
"Sign in with ChatGPT – ChatGPT plan usage" flow. The user doesn't need an API key.
It writes the Today summary sentence and powers "Ask Nora".

The wiring is already in place:
- `AppModel.intelligence` (`let intelligence = Intelligence()`).
- `.environment(model.intelligence)` in `NoraApp`.

Sheets inherit the environment, so the views below work anywhere under `RootView`.
Each view presents its own sheet, so a screen only needs to place it.

## 1. Today: the summary sentence

`ios/Nora/Features/Today/TodayView.swift`. Replace the bare `Digest` inside `body`:

```swift
Digest(day: day, baselines: snapshot.baselines)
    .padding(.horizontal, 20)
```

with:

```swift
IntelligentSummary(day: day, snapshot: snapshot) {
    Digest(day: day, baselines: snapshot.baselines)
}
.padding(.horizontal, 20)
```

How it behaves:
- **The template stays as the instant fallback.** The existing `Digest` shows until the model's text is ready, and whenever the user is signed out, offline, out of usage, or hasn't picked a model.
- **Generation.** The model writes the summary from the real data in the snapshot, using medium reasoning, standard speed and low verbosity.
- **Caching.** Summaries are cached per day in UserDefaults for 21 days.
- **Refresh.** The summary regenerates when the day's data fingerprint changes or the part of the day changes (the greeting moves from morning to afternoon to evening). Refreshes are debounced by 8 seconds, and automatic refreshes run at most once every 30 minutes per day. A past day is written once.
- **Transition.** The model's text blurs in over the fallback. A small "Ask Nora" caption sits under the sentence and reads "Updating" while a new summary is generated. The caption always reserves its space, so the sentence never moves.
- **Tap.** Tapping the summary opens Ask Nora for that day.
- **Styling.** It uses the same 26 pt serif, tracking and line spacing as `Digest`. It also uses tabular digits and keeps the last word from sitting alone on a line.

## 2. Asking from each screen (superseded: see IntelligenceViews — tab summaries + long-press on cards)

```swift
AskNoraButton(topic: .sleep)      // SleepView: e.g. under the hypnogram / stages card
AskNoraButton(topic: .readiness)  // TodayView: e.g. under the "Readiness contributors" card
AskNoraButton(topic: .activity)   // ActivityView: e.g. below the workouts / goal card
AskNoraButton(topic: .heart)      // LiveView or the Vitals section: below the heart tiles
AskNoraButton(topic: .general)    // anywhere: "Ask Nora"
```

- It is a quiet capsule with a sparkle icon: `Palette.surface` with a hairline border, at least 44 pt tall.
- It sizes to fit. Wrap it in `HStack { AskNoraButton(topic: .sleep); Spacer() }` to left-align it inside a card stack.
- It opens `ChatView(topic:)`. The topic supplies suggestion chips ("How did I sleep?" …) and a focus line in the system prompt.

## 3. Settings row

`ios/Nora/Features/Ring/RingView.swift`. The row needs a `List` inside a `NavigationStack`, which RingView already has. Add a section, e.g. before `aboutSection`:

```swift
Section("Intelligence") {
    IntelligenceSettingsRow()
}
```

The row pushes `IntelligenceSettingsView`, which has:
- **Account.** "Continue with ChatGPT", following OpenAI's branding guidance. Once signed in, it shows the email from the ID token and a Sign out button.
- **Model picker.** It shows the newest 4 listed models from `GET /v1/models`, in server order, so new models appear without an app update.
- **Speed.** Standard, Fast or Ultra fast. Only the speeds the selected model supports are shown.
- **Usage notices** and a privacy footer.

Thinking depth is not a setting. The summary uses `medium` and chat uses `high`, each mapped to the nearest level the model supports.

## 4. Optional: chat from anywhere

```swift
@State private var showChat = false
...
.sheet(isPresented: $showChat) { ChatView(topic: .general) }
```

## Files

| File | What |
|---|---|
| `ChatGPTOAuth.swift` | Pure. Constants, PKCE, authorize URL, callback validation, token requests, credentials, and the loopback HTTP helpers. |
| `IDToken.swift` | JWT parsing and claim checks (pure). RS256 JWKS verification through Security.framework. |
| `LoopbackCallbackServer.swift` | `NWListener` on the loopback interface that catches `/auth/callback`. |
| `ChatGPTAuth.swift` | `ChatGPTSession` actor (serialized, rotating refresh) and `ChatGPTSignInFlow` (ASWebAuthenticationSession plus listener). |
| `IntelligenceKeychain.swift` | Credentials, issued client id, host id and login hint (AfterFirstUnlockThisDeviceOnly). |
| `ResponsesProtocol.swift` | Pure. SSE line buffer and parser, Responses events, plan errors with friendly copy, the request body. |
| `ResponsesClient.swift` | Streaming `POST /v1/responses` (off the main actor) and `GET /v1/models`. |
| `ModelCatalog.swift` | Pure. Model parsing and filtering, nearest effort, speed tiers. |
| `HealthContext.swift` | Pure. The privacy-minded text digest of the snapshot, ask topics and the summary fingerprint. |
| `NoraPrompt.swift` | Pure. Nora's voice, the summary and chat prompts, and summary clean-up. |
| `MarkdownBlocks.swift` / `NoraMarkdown.swift` | Block parser (pure) and the one markdown renderer view. It can be swapped for Textual later. |
| `Intelligence.swift` | `@Observable` coordinator: status, models and speed, the request runner with retries, daily summaries and chat sessions. |
| `ChatView.swift` | Ask Nora UI: messages, thinking row, actions, Liquid Glass composer and sign-in prompt. |
| `IntelligenceViews.swift` | `IntelligentSummary`, `AskNoraButton` and `IntelligenceSettingsRow`. |
| `IntelligenceSettingsView.swift` | The settings screen. |

## Verify on device

- **Loopback callback.** Sign in and confirm that the ASWebAuthenticationSession sheet's redirect to `http://127.0.0.1:1455/auth/callback` reaches the `NWListener`. The listener is bound with `requiredInterfaceType = .loopback` and `acceptLocalOnly`. Then confirm that the sheet closes by itself. If iOS suspends the listener while the sheet is up, fall back to a `WKWebView` sheet that intercepts the 127.0.0.1 navigation. Port 1455 is tried first, then any free port; only the port may vary.
- **Re-sign-in.** Sign out and sign in again. The saved `oaiapp_…` client id should be reused, with no consent screen and no `agent_name_hint`.
- **Models.** Check what `GET /v1/models` actually returns on this route. It decides whether `supported_reasoning_levels` and `service_tiers` appear (Fast/Ultra fast are listed or probed).
- **Speed probe.** Choose Fast on a model whose tiers aren't listed. One tiny "OK" request is sent. If the server rejects the tier, the option disappears and speed returns to Standard.
- **Usage limit.** A usage-limit failure (`subscription_sharing_usage_limit_exceeded`) should show the friendly message and a "Open ChatGPT usage" link.
