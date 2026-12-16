import Foundation
import ScreenCaptureKit
import AVFoundation
import Combine
import SwiftUI
import AppKit
import CoreMedia
import CoreGraphics

/// Atajo de teclado global (por defecto ⌥R).
struct Shortcut {
    var keyCode: UInt16
    var modifiers: NSEvent.ModifierFlags
    var label: String

    static let relevant: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    func matches(_ event: NSEvent) -> Bool {
        event.keyCode == keyCode && event.modifierFlags.intersection(Self.relevant) == modifiers
    }
}

@MainActor
class RecordingManager: NSObject, ObservableObject {

    /// Una sola instancia para toda la app: cerrar la ventana no detiene la grabación.
    static let shared = RecordingManager()

    @Published var isRecording = false
    @Published var isPaused = false
    @Published var isStarting = false
    @Published var isSaving = false
    @Published var recordingTime: String = "00:00"
    @Published var countdownText: String = ""
    @Published var showsCountdown = false

    // Configuración compartida con el panel y el menú superior
    @Published var countdownDelay = 3 { didSet { updateMenuBarMenu() } }
    @Published var recordSystemAudio = true
    @Published var recordMicrophone = false
    @Published var saveFolder: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
    @Published var resolution: VideoResolution = VideoResolution(rawValue: UserDefaults.standard.string(forKey: "resolution") ?? "") ?? .p1440 {
        didSet { UserDefaults.standard.set(resolution.rawValue, forKey: "resolution") }
    }
    @Published var shortcut = Shortcut(keyCode: 15, modifiers: .option, label: "⌥R")
    @Published var isCapturingShortcut = false

    var openMainWindow: (() -> Void)?

    var isBusy: Bool { isRecording || isStarting || isSaving || showsCountdown }

    private var engine: RecorderEngine?
    private var stream: SCStream?
    private var activity: NSObjectProtocol?
    private var accessedFolder: URL?
    private var videoSize = (width: 0, height: 0)

    private var countdownTimer: Timer?
    private var timer: Timer?
    private var startedAt: TimeInterval = 0
    private var pausedAt: TimeInterval = 0
    private var pausedSeconds: TimeInterval = 0

    private var overlayWindow: NSPanel? // NSPanel para soporte FullScreen
    private var statusItem: NSStatusItem?
    private var shortcutTap: CFMachPort?
    private var timeMenuItem: NSMenuItem?

    private let minimumFreeBytes: Int64 = 2_000_000_000

    private override init() {
        super.init()
        setupMenuBar()
        setupShortcutListeners()
    }

    // --- MENU DESPLEGABLE SUPERIOR ---
    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateMenuBarIcon()
    }

    func updateMenuBarMenu() {
        let menu = NSMenu()
        timeMenuItem = nil

        func add(_ title: String, _ action: Selector?, key: String = "") {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            menu.addItem(item)
        }

        if isRecording {
            let time = NSMenuItem(title: "Grabación en curso: \(recordingTime)", action: nil, keyEquivalent: "")
            menu.addItem(time)
            timeMenuItem = time
            menu.addItem(NSMenuItem.separator())
            add(isPaused ? "Reanudar Grabación" : "Pausar Grabación", #selector(menuTogglePause))
            add("Detener Grabación", #selector(menuStopRecording), key: "q")
        } else if showsCountdown {
            add("Iniciando en: \(countdownText)...", nil)
        } else if isStarting || isSaving {
            add(isSaving ? "Guardando vídeo..." : "Preparando...", nil)
        } else {
            add("Skrynix Quick Record", nil)
            menu.addItem(NSMenuItem.separator())

            let timerMenu = NSMenu()
            for (seconds, title) in [(0, "Sin espera"), (3, "3 Segundos"), (5, "5 Segundos"), (10, "10 Segundos")] {
                let item = NSMenuItem(title: title, action: #selector(menuSelectDelay(_:)), keyEquivalent: "")
                item.target = self
                item.tag = seconds
                item.state = (countdownDelay == seconds) ? .on : .off
                timerMenu.addItem(item)
            }
            let timerSubmenu = NSMenuItem(title: "Temporizador", action: nil, keyEquivalent: "")
            timerSubmenu.submenu = timerMenu
            menu.addItem(timerSubmenu)

            menu.addItem(NSMenuItem.separator())
            add("Empezar a Grabar", #selector(menuStartRecording), key: "r")
            menu.addItem(NSMenuItem.separator())
            add("Mostrar Panel Principal", #selector(menuShowApp), key: "o")
            add("Salir de Skrynix", #selector(menuQuitApp), key: "x")
        }

        statusItem?.menu = menu
    }

    @objc private func menuSelectDelay(_ sender: NSMenuItem) { countdownDelay = sender.tag }
    @objc private func menuStartRecording() { toggleRecording() }
    @objc private func menuTogglePause() { togglePause() }
    @objc private func menuStopRecording() { Task { await stopRecording() } }
    @objc private func menuShowApp() {
        openMainWindow?()
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc private func menuQuitApp() { NSApp.terminate(nil) }

    private func updateMenuBarIcon() {
        if let button = statusItem?.button {
            let symbol = isPaused ? "pause.circle.fill" : (isRecording ? "record.circle.fill" : "video.badge.waveform")
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Skrynix")
        }
        updateMenuBarMenu()
    }

    // --- ATAJO DE TECLADO ---
    private func setupShortcutListeners() {
        // Con la app en primer plano
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handleLocalKey(event) ?? false }
            return handled ? nil : event
        }
    }

    /// Con otra app en primer plano. Necesita el permiso de Monitorización de entrada.
    func startGlobalShortcut() {
        guard shortcutTap == nil, CGPreflightListenEventAccess() else { return }
        let callback: CGEventTapCallBack = { _, type, event, info in
            if let info {
                let manager = Unmanaged<RecordingManager>.fromOpaque(info).takeUnretainedValue()
                MainActor.assumeIsolated { manager.handleGlobal(type: type, event: event) }
            }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                          eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
                                          callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        shortcutTap = tap
    }

    private func handleGlobal(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let shortcutTap { CGEvent.tapEnable(tap: shortcutTap, enable: true) }
            return
        }
        // Con Skrynix delante ya responde el monitor local: así no se dispara dos veces
        guard type == .keyDown, !NSApp.isActive, let key = NSEvent(cgEvent: event),
              !key.isARepeat, shortcut.matches(key) else { return }
        toggleRecording()
    }

    private func handleLocalKey(_ event: NSEvent) -> Bool {
        if isCapturingShortcut {
            captureShortcut(from: event)
            return true
        }
        guard shortcut.matches(event) else { return false }
        if !event.isARepeat { toggleRecording() }
        return true
    }

    private func captureShortcut(from event: NSEvent) {
        if event.keyCode == 53 { // Escape cancela
            isCapturingShortcut = false
            return
        }
        let modifiers = event.modifierFlags.intersection(Shortcut.relevant)
        let key = event.charactersIgnoringModifiers?.uppercased() ?? ""
        // Sin modificador, una tecla normal pararía la grabación al escribir
        guard !modifiers.isEmpty, !key.isEmpty else { return NSSound.beep() }

        var label = ""
        if modifiers.contains(.control) { label += "⌃" }
        if modifiers.contains(.option) { label += "⌥" }
        if modifiers.contains(.shift) { label += "⇧" }
        if modifiers.contains(.command) { label += "⌘" }
        shortcut = Shortcut(keyCode: event.keyCode, modifiers: modifiers, label: label + key)
        isCapturingShortcut = false
    }

    // --- INICIO CON TEMPORIZADOR ---
    func toggleRecording() {
        if isRecording {
            Task { await stopRecording() }
        } else if !isBusy {
            guard Permission.screen.isGranted else {
                PermissionsModel.shared.refresh()
                PermissionsModel.shared.isPresented = true
                openMainWindow?()
                NSApp.activate(ignoringOtherApps: true)
                return
            }
            startWithCountdown()
        }
    }

    private func startWithCountdown() {
        showOverlay()
        guard countdownDelay > 0 else {
            isStarting = true
            updateMenuBarMenu()
            Task { await startRecording() }
            return
        }

        var remaining = countdownDelay
        showsCountdown = true
        countdownText = "\(remaining)"
        updateMenuBarMenu()

        countdownTimer = makeTimer(every: 1.0) { [weak self] in
            guard let self, self.showsCountdown else { return }
            remaining -= 1
            if remaining > 0 {
                self.countdownText = "\(remaining)"
                self.updateMenuBarMenu()
            } else {
                self.countdownTimer?.invalidate()
                self.isStarting = true
                self.showsCountdown = false
                self.countdownText = ""
                self.updateMenuBarMenu()
                Task { await self.startRecording() }
            }
        }
    }

    /// Temporizador que sigue funcionando con un menú abierto.
    private func makeTimer(every interval: TimeInterval, _ block: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { block() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    // --- GRABACIÓN ---
    private func startRecording() async {
        do {
            if recordMicrophone, !(await AVCaptureDevice.requestAccess(for: .audio)) {
                throw NSError(domain: "Skrynix", code: 2, userInfo: [NSLocalizedDescriptionKey:
                    "Skrynix no tiene permiso para usar el micrófono. Actívalo en Ajustes del Sistema › Privacidad y seguridad › Micrófono."])
            }

            let (filter, nativeWidth, nativeHeight) = try await captureTarget()
            let size = resolution.size(forWidth: nativeWidth, height: nativeHeight)
            videoSize = size

            if saveFolder.startAccessingSecurityScopedResource() { accessedFolder = saveFolder }
            guard freeBytes(at: saveFolder) > minimumFreeBytes else {
                throw NSError(domain: "Skrynix", code: 3, userInfo: [NSLocalizedDescriptionKey:
                    "Queda muy poco espacio en disco. Libera al menos 2 GB para grabar."])
            }

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"

            let engine = RecorderEngine(settings: .init(
                folder: saveFolder,
                fallbackFolder: URL.applicationSupportDirectory.appendingPathComponent("Grabaciones", isDirectory: true),
                baseName: "Skrynix_\(formatter.string(from: Date()))",
                width: size.width,
                height: size.height,
                systemAudio: recordSystemAudio,
                microphone: recordMicrophone
            ))
            engine.onStreamStopped = { [weak self] stream, error in
                Task { @MainActor in await self?.streamStopped(stream, error: error) }
            }
            engine.onFailure = { [weak self] message in
                Task { @MainActor in await self?.stopRecording(notice: "La grabación se ha detenido: \(message)") }
            }
            try engine.start()
            self.engine = engine

            stream = try await openStream(filter: filter, engine: engine)

            // Evita que el Mac apague la pantalla o ralentice la app a mitad de una grabación larga
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleDisplaySleepDisabled],
                reason: "Grabación de pantalla en curso")

            startedAt = ProcessInfo.processInfo.systemUptime
            pausedSeconds = 0
            recordingTime = "00:00"
            isRecording = true
            isPaused = false
            isStarting = false
            updateMenuBarIcon()
            timer = makeTimer(every: 1.0) { [weak self] in self?.tick() }

        } catch {
            print("❌ Error en Skrynix: \(error.localizedDescription)")
            if let engine {
                for url in await engine.finish().files { try? FileManager.default.removeItem(at: url) }
            }
            cleanUp()
            showAlert("No se pudo empezar a grabar", error.localizedDescription)
        }
    }

    private func captureTarget() async throws -> (SCContentFilter, Int, Int) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw NSError(domain: "Skrynix", code: 4, userInfo: [NSLocalizedDescriptionKey: "No se encuentra ninguna pantalla."])
        }
        // La pastilla flotante no debe salir en el vídeo
        let overlayID = overlayWindow.map { CGWindowID($0.windowNumber) }
        let excluded = content.windows.filter { $0.windowID == overlayID }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let scale = CGFloat(filter.pointPixelScale)
        return (filter, Int(filter.contentRect.width * scale), Int(filter.contentRect.height * scale))
    }

    private func openStream(filter: SCContentFilter, engine: RecorderEngine) async throws -> SCStream {
        let config = SCStreamConfiguration()
        // Mismo tamaño que el archivo, también al reconectar en otra pantalla
        config.width = videoSize.width
        config.height = videoSize.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.queueDepth = 8
        config.showsCursor = true
        config.capturesAudio = recordSystemAudio
        config.sampleRate = 48000
        config.channelCount = 2
        config.captureMicrophone = recordMicrophone

        let stream = SCStream(filter: filter, configuration: config, delegate: engine)
        try stream.addStreamOutput(engine, type: .screen, sampleHandlerQueue: engine.queue)
        if recordSystemAudio { try stream.addStreamOutput(engine, type: .audio, sampleHandlerQueue: engine.queue) }
        if recordMicrophone { try stream.addStreamOutput(engine, type: .microphone, sampleHandlerQueue: engine.queue) }
        try await stream.startCapture()
        return stream
    }

    /// Si el sistema corta la captura (bloqueo, cambio de monitor, reposo...), se reconecta sola.
    private func streamStopped(_ stopped: SCStream, error: Error) async {
        guard isRecording, stopped === stream, let engine else { return }
        stream = nil
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain && nsError.code == SCStreamError.Code.userStopped.rawValue {
            // La has detenido tú desde el indicador de macOS
            return await stopRecording()
        }

        print("⚠️ Captura interrumpida: \(error.localizedDescription). Reconectando...")
        for _ in 0..<200 { // unos 10 minutos
            try? await Task.sleep(for: .seconds(3))
            guard isRecording, self.engine === engine else { return }
            guard let target = try? await captureTarget(),
                  let newStream = try? await openStream(filter: target.0, engine: engine) else { continue }
            guard isRecording, self.engine === engine else {
                try? await newStream.stopCapture()
                return
            }
            stream = newStream
            return
        }
        await stopRecording(notice: "La captura de pantalla se interrumpió y no se pudo recuperar: \(error.localizedDescription)")
    }

    private func tick() {
        guard isRecording else { return }
        if freeBytes(at: saveFolder) < minimumFreeBytes {
            Task { await stopRecording(notice: "La grabación se ha detenido porque casi no queda espacio en disco.") }
            return
        }
        guard !isPaused else { return }
        let total = Int(ProcessInfo.processInfo.systemUptime - startedAt - pausedSeconds)
        recordingTime = total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%02d:%02d", total / 60, total % 60)
        timeMenuItem?.title = "Grabación en curso: \(recordingTime)"
    }

    private func freeBytes(at folder: URL) -> Int64 {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        if let available = values?.volumeAvailableCapacity { return Int64(available) }
        return .max // Si el disco no informa, no bloqueamos la grabación
    }

    func togglePause() {
        guard isRecording, let engine else { return }
        isPaused.toggle()
        engine.setPaused(isPaused)
        let now = ProcessInfo.processInfo.systemUptime
        if isPaused { pausedAt = now } else { pausedSeconds += now - pausedAt }
        updateMenuBarIcon()
    }

    func stopRecording(notice: String? = nil) async {
        guard isRecording, let engine else { return }
        isRecording = false
        isPaused = false
        isSaving = true
        timer?.invalidate()
        hideOverlay()
        updateMenuBarIcon()

        try? await stream?.stopCapture() // Puede fallar si ya estaba cortada: guardamos igualmente
        stream = nil

        let result = await engine.finish()
        let files = result.files.map(moveToSaveFolder)
        cleanUp()

        if let problem = notice ?? result.error.map({ "Hubo un problema al escribir el vídeo: \($0)" }) {
            let names = files.map(\.path).joined(separator: "\n")
            showAlert("Grabación detenida", "\(problem)\n\nLo grabado está en:\n\(names)")
        }
    }

    /// Solo hace falta si se tuvo que grabar en la carpeta de reserva de la app.
    private func moveToSaveFolder(_ url: URL) -> URL {
        let destination = saveFolder.appendingPathComponent(url.lastPathComponent)
        guard url.standardizedFileURL != destination.standardizedFileURL else { return url }
        do {
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        } catch {
            print("❌ Error al mover el archivo de vídeo: \(error.localizedDescription)")
            showAlert("El vídeo no se pudo mover a tu carpeta", "Se ha quedado en:\n\(url.path)")
            return url
        }
    }

    private func cleanUp() {
        timer?.invalidate()
        countdownTimer?.invalidate()
        engine = nil
        stream = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        accessedFolder?.stopAccessingSecurityScopedResource()
        accessedFolder = nil
        isRecording = false
        isPaused = false
        isStarting = false
        isSaving = false
        showsCountdown = false
        hideOverlay()
        updateMenuBarIcon()
    }

    private func showAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // --- PASTILLA FLOTANTE ---
    private func showOverlay() {
        if overlayWindow != nil { return }

        let overlayView = NSHostingView(rootView: FloatingIndicatorView(recorder: self))
        overlayView.frame = NSRect(x: 0, y: 0, width: 220, height: 45)

        let window = NSPanel(
            contentRect: NSRect(x: 40, y: 40, width: 220, height: 45),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)

        // Por encima del Dock y de las barras de apps a pantalla completa
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelKey.statusWindow.rawValue))
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.contentView = overlayView

        if let screen = NSScreen.main {
            window.setFrameOrigin(NSPoint(x: screen.frame.maxX - 260, y: screen.frame.maxY - 75))
        }

        overlayWindow = window
        window.orderFrontRegardless()
    }

    private func hideOverlay() {
        overlayWindow?.orderOut(nil)
        overlayWindow = nil
    }
}

// --- PASTILLA FLOTANTE INTERACTIVA ---
struct FloatingIndicatorView: View {
    @ObservedObject var recorder: RecordingManager
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 12) {
            if recorder.showsCountdown {
                HStack(spacing: 6) {
                    Image(systemName: "hourglass.badge.plus")
                        .foregroundColor(.orange)
                    Text("Inicio en: \(recorder.countdownText)")
                        .font(.system(.body, design: .rounded))
                        .fontWeight(.bold)
                        .foregroundColor(.orange)
                }
            } else {
                HStack(spacing: 6) {
                    Circle()
                        .fill(recorder.isPaused ? Color.yellow : Color.red)
                        .frame(width: 8, height: 8)
                        .opacity(pulse ? 0.4 : 1.0)
                        .onAppear {
                            withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                                pulse.toggle()
                            }
                        }

                    Text(recorder.recordingTime)
                        .font(.system(.body, design: .monospaced))
                        .fontWeight(.bold)
                        .foregroundColor(.white)
                }

                Spacer()
                Divider().background(Color.white.opacity(0.3)).frame(height: 16)

                Button(action: { recorder.togglePause() }) {
                    Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
                        .foregroundColor(recorder.isPaused ? .green : .yellow)
                        .font(.system(size: 13, weight: .bold))
                }
                .buttonStyle(.plain)

                Button(action: { Task { await recorder.stopRecording() } }) {
                    Image(systemName: "stop.fill")
                        .foregroundColor(.red)
                        .font(.system(size: 13, weight: .bold))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(width: 200, height: 38)
        .background(Color.black.opacity(0.85))
        .cornerRadius(20)
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.white.opacity(0.2), lineWidth: 1))
    }
}
