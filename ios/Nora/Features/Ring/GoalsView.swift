import SwiftUI

/// Daily goals and the units figures are shown in. Goals are stored in canonical
/// units (kcal, steps); the energy goal is edited in whichever unit is chosen.
struct GoalsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Preferences.calorieGoalKey) private var calorieGoal = Preferences.defaultCalorieGoal
    @AppStorage(Preferences.stepGoalKey) private var stepGoal = Preferences.defaultStepGoal
    @AppStorage(Preferences.energyKey) private var energy = EnergyUnit.localDefault
    @AppStorage(Preferences.temperatureKey) private var temperature = TemperatureUnit.localDefault
    @AppStorage(Preferences.distanceKey) private var distance = DistanceUnit.localDefault

    var body: some View {
        List {
            Section {
                Stepper(value: energyGoal, in: energy.value(fromKcal: 100)...energy.value(fromKcal: 2000),
                        step: energy == .kilojoules ? 200 : 50) {
                    SettingsRow(icon: "flame", title: "Active \(energy.phrase)",
                                value: Format.energy(calorieGoal, unit: energy))
                }
                Stepper(value: $stepGoal, in: 1000...30000, step: 500) {
                    SettingsRow(icon: "figure.walk", title: "Steps", value: stepGoal.formatted())
                }
            } header: {
                Text("Daily goals")
            } footer: {
                Text("Your activity score and the Activity ring measure progress toward the active goal.")
            }
            .listRowBackground(Palette.surface)

            Section("Units") {
                unitPicker("Energy", icon: "bolt", selection: $energy) { "\($0.name) (\($0.symbol))" }
                unitPicker("Temperature", icon: "thermometer.medium", selection: $temperature) { $0.name }
                unitPicker("Distance", icon: "ruler", selection: $distance) { $0.name }
            }
            .listRowBackground(Palette.surface)
        }
        .settingsList()
        .navigationTitle("Goals and units")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: calorieGoal) { model.preferencesChanged() }
        .onChange(of: stepGoal) { model.preferencesChanged() }
        .onChange(of: energy) { model.preferencesChanged() }
        .onChange(of: temperature) { model.preferencesChanged() }
        .onChange(of: distance) { model.preferencesChanged() }
    }

    /// The calorie goal in the chosen unit, stored as kcal.
    private var energyGoal: Binding<Double> {
        Binding(get: { energy.value(fromKcal: calorieGoal).rounded() },
                set: { calorieGoal = energy.kcal(from: $0) })
    }

    private func unitPicker<U: CaseIterable & Identifiable & Hashable>(
        _ title: String, icon: String, selection: Binding<U>, name: @escaping (U) -> String
    ) -> some View where U.AllCases: RandomAccessCollection {
        Picker(selection: selection) {
            ForEach(U.allCases) { Text(name($0)).tag($0) }
        } label: {
            SettingsRow(icon: icon, title: title)
        }
        .pickerStyle(.menu)
    }
}
