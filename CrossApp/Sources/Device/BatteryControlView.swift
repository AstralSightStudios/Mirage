import Foundation
import MirageKit
import SwiftCrossUI

/// The emulated battery: charge level and charger connection, using native
/// WinUI Slider, ToggleButtons, ToggleSwitch, and Buttons.
struct BatteryControlView: View {
    var model: AppModel
    let device: VirtualDevice
    @State var level: Double = Double(BatteryState.defaultLevel)
    @State var charging = false
    @State var applying = false
    @Environment(\.dismiss) var dismiss

    var body: some View {
        let session = model.session(device.id)
        let profile = model.profile(device.profileID)
        let intLevel = max(0, min(100, Int(level.rounded())))
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Battery — \(device.name)").font(.headline)
                        Footnote(session.state.isActive ? "Applies immediately to the running device" : "Saved and applied at the next boot")
                    }
                    Spacer()
                    Text("\(intLevel)%\(charging ? " · Charging" : "")")
                        .font(.title3)
                        .emphasized()
                }

                InspectorSection("Charge Level") {
                    HStack(spacing: 10) {
                        Footnote("0%")
                        Slider(value: $level, in: 0.0...100.0)
                            .frame(maxWidth: .infinity)
                        Footnote("100%")
                    }
                    HStack(spacing: 6) {
                        ForEach([5, 20, 50, 80, 100], id: \.self) { preset in
                            Toggle("\(preset)%", isOn: Binding(
                                get: { intLevel == preset },
                                set: { active in
                                    if active {
                                        level = Double(preset)
                                        apply(level: preset, charging: charging)
                                    }
                                }
                            ))
                            .toggleStyle(.button)
                        }
                        Spacer()
                        Button("Apply") {
                            apply(level: intLevel, charging: charging)
                        }
                        .winUIAccentButton()
                        .disabled(applying)
                    }
                }

                InspectorSection("Power Source") {
                    Toggle("Charger connected", isOn: Binding(
                        get: { charging },
                        set: { next in
                            charging = next
                            apply(level: intLevel, charging: next)
                        }
                    ))
                    Footnote(note(profile))
                }
            }
            .padding(16)

            Divider()
            HStack {
                if applying { Footnote("Applying…") }
                Spacer()
                Button("Done") { dismiss() }
            }
            .padding(12)
        }
        .frame(width: 440.0, height: 340.0)
        .onAppear { load(session) }
        .onChange(of: session.battery) { load(session) }
    }

    private func load(_ session: DeviceSession) {
        let b = session.battery ?? device.options.battery ?? BatteryState()
        level = Double(b.level)
        charging = b.charging
    }

    private func apply(level: Int, charging: Bool) {
        let state = BatteryState(level: max(0, min(100, level)), charging: charging)
        let session = model.session(device.id)
        applying = true
        Task {
            defer { applying = false }
            do {
                try await session.setBattery(state)
                model.reload()
            } catch {
                model.report(error, "Couldn’t set the battery")
            }
        }
    }

    private func note(_ profile: DeviceProfile?) -> String {
        if profile?.chip == "best1700" {
            return "This watch reads charge from a fuel gauge chip. Its charger chip isn’t emulated yet, so it always reports a charger connected."
        }
        return "The firmware estimates charge from battery voltage and moves the shown percentage gradually (~1%/min), as on real hardware. Charger plug state updates right away."
    }
}
