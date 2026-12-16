import SwiftUI
import AppKit
import AVFoundation
import Combine
import CoreGraphics

/// Permisos que Skrynix necesita de macOS.
enum Permission: CaseIterable, Identifiable {
    case screen, microphone, keyboard

    var id: Self { self }

    var title: String {
        switch self {
        case .screen: return "Grabación de pantalla y audio"
        case .microphone: return "Micrófono"
        case .keyboard: return "Monitorización de entrada"
        }
    }

    var reason: String {
        switch self {
        case .screen: return "Imprescindible para grabar."
        case .microphone: return "Para grabar tu voz."
        case .keyboard: return "Para el atajo de teclado desde otras apps."
        }
    }

    var icon: String {
        switch self {
        case .screen: return "rectangle.inset.filled.badge.record"
        case .microphone: return "mic.fill"
        case .keyboard: return "keyboard"
        }
    }

    private var settingsPane: String {
        switch self {
        case .screen: return "Privacy_ScreenCapture"
        case .microphone: return "Privacy_Microphone"
        case .keyboard: return "Privacy_ListenEvent"
        }
    }

    var isGranted: Bool {
        switch self {
        case .screen: return CGPreflightScreenCaptureAccess()
        case .microphone: return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .keyboard: return CGPreflightListenEventAccess()
        }
    }

    func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(settingsPane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

@MainActor
final class PermissionsModel: ObservableObject {
    static let shared = PermissionsModel()

    @Published private(set) var missing: [Permission] = []
    @Published var isPresented = false
    /// Permisos ya pedidos: la segunda vez se abre directamente Ajustes.
    @Published private(set) var requested: Set<Permission> = []

    private init() {
        refresh()
        isPresented = !missing.isEmpty
    }

    func refresh() {
        let now = Permission.allCases.filter { !$0.isGranted }
        if now != missing { missing = now }
        if now.isEmpty { isPresented = false }
        if !now.contains(.keyboard) { RecordingManager.shared.startGlobalShortcut() }
    }

    func request(_ permission: Permission) {
        let firstTime = !requested.contains(permission)
        requested.insert(permission)

        switch permission {
        case .microphone where AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                Task { @MainActor in self.refresh() }
            }
        case .screen where firstTime:
            _ = CGRequestScreenCaptureAccess()
        case .keyboard where firstTime:
            _ = CGRequestListenEventAccess()
        default:
            permission.openSettings()
        }
        refresh()
    }

    /// macOS solo aplica algunos permisos al volver a abrir la app.
    func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            guard error == nil else { return }
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }
}

struct PermissionsView: View {
    @ObservedObject var model: PermissionsModel
    private let refreshTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "lock.shield")
                .font(.system(size: 40))
                .foregroundColor(.accentColor)
            Text("Faltan permisos")
                .font(.system(size: 22, weight: .bold, design: .rounded))
            Text("Da a Skrynix los permisos que faltan. En Ajustes del Sistema, activa el interruptor junto a Skrynix.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 10) {
                ForEach(Permission.allCases) { permission in
                    row(permission)
                }
            }

            Spacer()

            Text("Si ya lo has activado y sigue pendiente, reinicia la app.")
                .font(.caption)
                .foregroundColor(.secondary)
            HStack {
                Button("Ahora no") { model.isPresented = false }
                Spacer()
                Button("Reiniciar Skrynix") { model.relaunch() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(25)
        .onReceive(refreshTimer) { _ in model.refresh() }
    }

    private func row(_ permission: Permission) -> some View {
        let granted = !model.missing.contains(permission)
        return HStack(spacing: 10) {
            Image(systemName: permission.icon).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title).font(.subheadline.bold())
                Text(permission.reason).font(.caption).foregroundColor(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .accessibilityLabel("Concedido")
            } else {
                Button(model.requested.contains(permission) ? "Abrir Ajustes" : "Permitir") {
                    model.request(permission)
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .cornerRadius(12)
    }
}
