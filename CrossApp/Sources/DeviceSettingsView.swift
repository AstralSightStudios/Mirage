import Foundation
import MirageKit
import SwiftCrossUI

/// Boot and debugging options of a device, applied at its next boot.
struct DeviceSettingsView: View {
    var model: AppModel
    let device: VirtualDevice
    @State var options = RuntimeOptions()
    @State var extra = ""
    @State var traces = ""
    @State var port = ""
    @Environment(\.dismiss) var dismiss

    var body: some View {
        let session = model.session(device.id)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("\(device.name) Settings")
                    .font(.title3)
                    .emphasized()
                Spacer()
            }
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    InspectorSection("Boot") {
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("NuttX shell on the console")
                                Footnote("Starts the firmware’s own sh builtin at boot through the gdbstub, like a debug probe. The firmware is not modified.")
                            }
                            Spacer(minLength: 12)
                            Toggle("", isOn: $options.shell)
                                .toggleStyle(.switch)
                        }
                        Divider()
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Bluetooth bridge")
                                Footnote("Serves the device’s radio as a standard HCI controller over TCP, for companion apps.")
                            }
                            Spacer(minLength: 12)
                            Toggle("", isOn: $options.bluetoothBridge)
                                .toggleStyle(.switch)
                        }
                        if options.bluetoothBridge {
                            Divider()
                            HStack(spacing: 12) {
                                Text("Port")
                                Spacer()
                                TextField("Automatic", text: $port)
                                    .frame(width: 150.0)
                            }
                        }
                    }

                    InspectorSection("Debugging") {
                        HStack(spacing: 12) {
                            Text("Log items (-d)")
                            Spacer()
                            TextField("e.g. guest_errors,unimp", text: $options.debugLog)
                                .frame(width: 260.0)
                        }
                        Divider()
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Trace events (-trace)")
                            Footnote("One event pattern per line (e.g. bes_btss_*)")
                            TextEditor(text: $traces)
                                .frame(height: 54.0)
                        }
                        Divider()
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Extra QEMU arguments")
                            Footnote("One argument per line")
                            TextEditor(text: $extra)
                                .frame(height: 68.0)
                        }
                        Footnote("Applied at the next boot. Logs go to the device’s Logs folder.")
                    }

                    if let cmd = session.commandLine {
                        InspectorSection("Last Command Line") {
                            HStack {
                                Footnote("QEMU invocation")
                                Spacer()
                                CopyButton(text: cmd, label: "Copy Command", iconOnly: true)
                            }
                            Text(cmd)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.gray)
                                .textSelectionEnabled()
                        }
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 12)
                .padding(.trailing, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    var d = device
                    var o = options
                    o.extraArguments = extra.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    o.traceEvents = traces.split(whereSeparator: { $0 == "\n" || $0 == "," })
                        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    o.bluetoothPort = Int(port) ?? 0
                    d.options = o
                    model.update(d)
                    dismiss()
                }
                .winUIAccentButton()
            }
            .padding(.top, 14)
        }
        .frame(width: 520.0, height: 590.0)
        .onAppear {
            options = device.options
            extra = device.options.extraArguments.joined(separator: "\n")
            traces = device.options.traceEvents.joined(separator: "\n")
            port = device.options.bluetoothPort > 0 ? String(device.options.bluetoothPort) : ""
        }
    }
}
