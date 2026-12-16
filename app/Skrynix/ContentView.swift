import SwiftUI
import AppKit
import Combine

struct ContentView: View {
    @ObservedObject private var recorder = RecordingManager.shared
    @ObservedObject private var permissions = PermissionsModel.shared
    @Environment(\.openWindow) private var openWindow
    
    let delays = [0: "Sin espera", 3: "3 Segundos", 5: "5 Segundos", 10: "10 Segundos"]
    
    /// Tamaño real del vídeo y peso aproximado con la resolución elegida.
    private var videoDetail: String {
        guard let screen = NSScreen.main else { return "" }
        let size = recorder.resolution.size(
            forWidth: Int(screen.frame.width * screen.backingScaleFactor),
            height: Int(screen.frame.height * screen.backingScaleFactor))
        let gigabytesPerHour = Double(VideoResolution.bitRate(width: size.width, height: size.height)) * 3600 / 8 / 1_000_000_000
        return "\(size.width) × \(size.height) · hasta \(Int(gigabytesPerHour.rounded(.up))) GB por hora"
    }
    
    var body: some View {
        ZStack {
            VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
                .ignoresSafeArea()
            
            if permissions.isPresented {
                PermissionsView(model: permissions)
            } else {
            VStack(spacing: 20) {
                HeaderView(isRecording: recorder.isRecording || recorder.showsCountdown)
                
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 16) {
                        
                        SettingsCard(title: "Calidad de Vídeo", icon: "rectangle.on.rectangle") {
                            HStack {
                                Text("Resolución:")
                                Spacer()
                                Picker("", selection: $recorder.resolution) {
                                    ForEach(VideoResolution.allCases) { option in
                                        Text(option.title).tag(option)
                                    }
                                }
                                .pickerStyle(.menu)
                                .frame(width: 170)
                            }
                            Text(videoDetail)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        
                        SettingsCard(title: "Temporizador de Inicio", icon: "timer") {
                            HStack {
                                Text("Retrasar grabación:")
                                Spacer()
                                Picker("", selection: $recorder.countdownDelay) {
                                    ForEach([0, 3, 5, 10], id: \.self) { sec in
                                        Text(delays[sec] ?? "").tag(sec)
                                    }
                                }
                                .pickerStyle(.menu)
                                .frame(width: 140)
                            }
                        }
                        
                        SettingsCard(title: "Configuración de Audio", icon: "speaker.wave.2.fill") {
                            ToggleRow(title: "Sonido del Sistema", isOn: $recorder.recordSystemAudio, icon: "hifispeaker.fill")
                            ToggleRow(title: "Micrófono (Tu voz)", isOn: $recorder.recordMicrophone, icon: "mic.fill")
                        }
                        
                        SettingsCard(title: "Destino de Grabación", icon: "folder.fill") {
                            HStack {
                                Text(recorder.saveFolder.lastPathComponent)
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Button("Cambiar...") { selectFolder() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        
                        SettingsCard(title: "Acceso Rápido", icon: "keyboard") {
                            HStack {
                                Text("Comando:")
                                Spacer()
                                Button(action: { recorder.isCapturingShortcut.toggle() }) {
                                    Text(recorder.isCapturingShortcut ? "Pulsa combinación..." : recorder.shortcut.label)
                                        .font(.system(.body, design: .monospaced))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(recorder.isCapturingShortcut ? Color.orange.opacity(0.3) : Color.gray.opacity(0.2))
                                        .cornerRadius(4)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 2)
                    // Los ajustes no se pueden cambiar a mitad de una grabación
                    .disabled(recorder.isBusy)
                }
                
                ActionButton(
                    recorder: recorder,
                    onAction: { recorder.toggleRecording() }
                )
            }
            .padding(25)
            }
        }
        .frame(width: 420, height: 640)
        .onAppear {
            recorder.openMainWindow = { openWindow(id: "main") }
            permissions.refresh()
        }
    }
    
    func selectFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            recorder.saveFolder = url
        }
    }
}

// --- VISTAS AUXILIARES ---
struct HeaderView: View {
    var isRecording: Bool
    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text("Skrynix")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                Text("Studio Edition")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            ZStack {
                Circle()
                    .stroke(isRecording ? Color.red : Color.gray, lineWidth: 2)
                    .frame(width: 40, height: 40)
                Circle()
                    .fill(isRecording ? Color.red : Color.gray.opacity(0.5))
                    .frame(width: 22, height: 22)
            }
        }
    }
}

struct SettingsCard<Content: View>: View {
    let title: String; let icon: String; let content: Content
    init(title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title; self.icon = icon; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: icon).foregroundColor(.accentColor)
                Text(title).font(.subheadline.bold())
            }
            content
        }.padding().background(Color.white.opacity(0.05)).cornerRadius(12)
         .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.1), lineWidth: 1))
    }
}

struct ToggleRow: View {
    let title: String; @Binding var isOn: Bool; let icon: String
    var body: some View {
        HStack {
            Image(systemName: icon).frame(width: 20)
            Text(title); Spacer()
            Toggle("", isOn: $isOn).toggleStyle(.switch)
        }
    }
}

struct ActionButton: View {
    @ObservedObject var recorder: RecordingManager
    var onAction: () -> Void
    
    var body: some View {
        Button(action: onAction) {
            HStack {
                if recorder.isSaving {
                    Image(systemName: "square.and.arrow.down")
                    Text("Guardando vídeo...")
                } else if recorder.showsCountdown || recorder.isStarting {
                    Image(systemName: "hourglass")
                    Text("Preparando escena...")
                } else {
                    Image(systemName: recorder.isRecording ? "stop.fill" : "video.fill")
                    Text(recorder.isRecording ? "Detener Grabación" : "Empezar a Grabar")
                }
            }
            .font(.headline)
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(recorder.showsCountdown ? Color.orange : (recorder.isRecording ? Color.red : Color.blue))
            .cornerRadius(12)
        }.buttonStyle(.plain)
    }
}

struct VisualEffectView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
