import SwiftUI

/// About you: birth year, sex, height and weight. Calories, VO2 max and walking
/// distance are worked out from these; nothing here leaves the iPhone.
struct ProfileView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Profile.birthYearKey) private var birthYear: Int?
    @AppStorage(Profile.sexKey) private var sex: String?
    @AppStorage(Profile.heightKey) private var heightCm: Double?
    @AppStorage(Profile.weightKey) private var weightKg: Double?
    @AppStorage(Preferences.distanceKey) private var distance = DistanceUnit.localDefault

    private var imperial: Bool { distance == .miles }
    private static let thisYear = Calendar.current.component(.year, from: .now)

    var body: some View {
        List {
            Section {
                Picker(selection: $birthYear) {
                    Text("Not set").tag(Int?.none)
                    ForEach((1930...(Self.thisYear - 13)).reversed(), id: \.self) { year in
                        Text(String(year)).tag(Int?.some(year))
                    }
                } label: {
                    SettingsRow(icon: "calendar", title: "Year of birth")
                }
                Picker(selection: $sex) {
                    Text("Not set").tag(String?.none)
                    ForEach(Profile.Sex.allCases) { Text($0.name).tag(String?.some($0.rawValue)) }
                } label: {
                    SettingsRow(icon: "person", title: "Sex")
                }
                Picker(selection: heightChoice) {
                    Text("Not set").tag(Int?.none)
                    ForEach(heightOptions, id: \.self) { Text(heightLabel($0)).tag(Int?.some($0)) }
                } label: {
                    SettingsRow(icon: "ruler", title: "Height")
                }
                Picker(selection: weightChoice) {
                    Text("Not set").tag(Int?.none)
                    ForEach(weightOptions, id: \.self) { Text(weightLabel($0)).tag(Int?.some($0)) }
                } label: {
                    SettingsRow(icon: "scalemass", title: "Weight")
                }
            } footer: {
                Text(Profile.isSet
                     ? "Calories, VO2 max and walking distance are worked out from these. They stay on this iPhone."
                     : "Until these are set, calories and VO2 max assume an average adult.")
            }
            .pickerStyle(.menu)
            .listRowBackground(Palette.surface)

            if HealthSteps.isAvailable {
                Section {
                    Toggle(isOn: healthSteps) {
                        SettingsRow(icon: "figure.walk", title: "Steps from Apple Health")
                    }
                    .tint(Palette.good)
                    if !Profile.isSet || birthYear == nil || sex == nil || heightCm == nil || weightKg == nil {
                        Button {
                            Task {
                                await HealthSteps.requestAccess()
                                if await HealthSteps.fillProfile() { model.preferencesChanged() }
                            }
                        } label: {
                            SettingsRow(icon: "heart.text.square", title: "Fill in from Apple Health")
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    Text("Your ring can't count steps. With this on, Nora uses your iPhone and Apple Watch step count for the hours you carried them, and the ring's estimate for the rest. Empty details above are filled in from Health.")
                }
                .listRowBackground(Palette.surface)
            }
        }
        .settingsList()
        .navigationTitle("About you")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: birthYear) { changed() }
        .onChange(of: sex) { changed() }
        .onChange(of: heightCm) { changed() }
        .onChange(of: weightKg) { changed() }
    }

    @AppStorage(HealthSteps.enabledKey) private var healthStepsOn = false

    private var healthSteps: Binding<Bool> {
        Binding(get: { healthStepsOn }, set: { on in
            if on {
                healthStepsOn = true
                Task {
                    await HealthSteps.requestAccess()
                    await HealthSteps.fillProfile()
                    await HealthSteps.export(force: true)
                    model.preferencesChanged()
                }
            } else {
                HealthSteps.disable()
                healthStepsOn = false
                model.preferencesChanged()
            }
        })
    }

    private func changed() {
        Profile.save()
        model.preferencesChanged()
    }

    // MARK: Height (whole cm, or whole inches stored as cm)

    private var heightOptions: [Int] { imperial ? Array(48...90) : Array(120...220) }

    private var heightChoice: Binding<Int?> {
        Binding(
            get: { heightCm.map { imperial ? Int(($0 / 2.54).rounded()) : Int($0.rounded()) } },
            set: { heightCm = $0.map { imperial ? Double($0) * 2.54 : Double($0) } })
    }

    private func heightLabel(_ v: Int) -> String {
        imperial ? "\(v / 12)′ \(v % 12)″" : "\(v) cm"
    }

    // MARK: Weight (whole kg, or whole lb stored as kg)

    private var weightOptions: [Int] { imperial ? Array(80...400) : Array(35...180) }

    private var weightChoice: Binding<Int?> {
        Binding(
            get: { weightKg.map { imperial ? Int(($0 / 0.45359237).rounded()) : Int($0.rounded()) } },
            set: { weightKg = $0.map { imperial ? Double($0) * 0.45359237 : Double($0) } })
    }

    private func weightLabel(_ v: Int) -> String { imperial ? "\(v) lb" : "\(v) kg" }
}
