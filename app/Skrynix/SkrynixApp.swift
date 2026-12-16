//
//  SkrynixApp.swift
//  Skrynix
//
//  Created by Oliver Muñoz Dimas on 04/07/2026.
//

import SwiftUI
import AppKit

@main
struct SkrynixApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Skrynix", id: "main") {
            ContentView()
        }
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        RecordingManager.shared.requestAccessibilityPermission()
        UpdaterManager.shared.verificarActualizaciones()
    }

    // Cerrar la ventana no debe cortar una grabación
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // Al salir mientras se graba, primero se guarda el vídeo
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let recorder = RecordingManager.shared
        guard recorder.isRecording || recorder.isSaving else { return .terminateNow }
        Task {
            await recorder.stopRecording()
            while recorder.isSaving { try? await Task.sleep(for: .milliseconds(100)) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
