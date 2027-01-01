import Foundation
import MirageKit
import SwiftCrossUI
// The backend module's App extension picks the backend.
#if os(Windows)
import WinAppSDK
import WinUIBackend
#else
import GtkBackend
#endif

@main
struct MirageCrossApp: App {
    @State var model = AppModel()
    @State var ui = HubUIState()

    var body: some Scene {
        WindowGroup("Mirage") {
            HubView(model: model, ui: ui)
                .toggleStyle(.switch)
                .mirageNativeWindow()
        }
        .defaultSize(width: 1280, height: 840)
        .commands {
            CommandMenu("File") {
                Button("New Device…") { model.newDevice() }
                Divider()
                Button("Import Firmware Package…") { ui.importFirmwareHandler?(false) }
                Button("Import Firmware Folder…") { ui.importFirmwareHandler?(true) }
                Divider()
                Button("Settings…") { ui.openWindowHandler?("settings") }
            }
            CommandMenu("Device") {
                Button("Boot or Shut Down") {
                    guard let id = model.selection else { return }
                    model.state(of: id).isActive ? model.shutdown(id) : model.boot(id)
                }
                Button("Restart") {
                    if let id = model.selection, model.state(of: id).isActive { model.restart(id) }
                }
                Button("Pause or Resume") {
                    guard let id = model.selection, model.state(of: id).isActive else { return }
                    let s = model.session(id)
                    Task { s.state == .paused ? await s.resume() : await s.pause() }
                }
                Divider()
                Button("Press Home / Crown") {
                    guard let id = model.selection else { return }
                    let s = model.session(id)
                    if s.state == .running { Task { await s.press("home") } }
                }
                Button("Press Side Button") {
                    guard let id = model.selection else { return }
                    let s = model.session(id)
                    if s.state == .running { Task { await s.press("pgdn") } }
                }
                Divider()
                Button("Battery…") { if model.selection != nil { ui.showBattery = true } }
                Button("Device Settings…") { if model.selection != nil { ui.showDeviceSettings = true } }
                Divider()
                Button("Toggle Console") { if model.selection != nil { ui.showConsole.toggle() } }
                Button("Show Files") { if model.selection != nil { ui.openWindowHandler?("files") } }
                Button("Toggle Inspector") { if model.selection != nil { ui.showInspector.toggle() } }
                Divider()
                Button("Zoom Compact") { ui.zoom = .compact }
                Button("Zoom to Fit") { ui.zoom = .fit }
                Button("Actual Size (1:1)") { ui.zoom = .scale(1.0) }
                Divider()
                Button("Erase All Content and Settings…") {
                    if let id = model.selection, !model.state(of: id).isActive { ui.confirmErase = true }
                }
            }
            CommandMenu("Window") {
                Button("Firmware Archives") { ui.openWindowHandler?("archives") }
                Button("Device Profiles") { ui.openWindowHandler?("profiles") }
                Divider()
                Button("Console") { ui.openWindowHandler?("console") }
                Button("Files") { ui.openWindowHandler?("files") }
                Button("Settings") { ui.openWindowHandler?("settings") }
            }
        }

        Window("Firmware Archives", id: "archives") {
            ArchiveWindow(model: model)
                .toggleStyle(.switch)
                .mirageNativeWindow()
        }
        .defaultSize(width: 980, height: 640)
        .defaultLaunchBehavior(.suppressed)

        Window("Device Profiles", id: "profiles") {
            ProfilesWindow(model: model)
                .toggleStyle(.switch)
                .mirageNativeWindow()
        }
        .defaultSize(width: 980, height: 700)
        .defaultLaunchBehavior(.suppressed)

        Window("Console", id: "console") {
            ConsoleWindow(model: model)
                .toggleStyle(.switch)
                .mirageNativeWindow()
        }
        .defaultSize(width: 900, height: 540)
        .defaultLaunchBehavior(.suppressed)

        Window("Files", id: "files") {
            FilesWindow(model: model)
                .toggleStyle(.switch)
                .mirageNativeWindow()
        }
        .defaultSize(width: 1040, height: 640)
        .defaultLaunchBehavior(.suppressed)

        Window("Settings", id: "settings") {
            SettingsView(model: model)
                .toggleStyle(.switch)
                .mirageNativeWindow()
        }
        .defaultSize(width: 640, height: 520)
        .defaultLaunchBehavior(.suppressed)
    }
}
