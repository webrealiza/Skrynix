

import AppKit
import Foundation

// El modelo que coincide con tu archivo JSON de GitHub
struct AppVersion: Codable {
    let version: String
    let fecha: String
    let urlDescarga: String
    let novedades: [String]
    
    enum CodingKeys: String, CodingKey {
        case version
        case fecha
        case urlDescarga = "url_descarga"
        case novedades
    }
}

class UpdaterManager {
    static let shared = UpdaterManager()
    
    func verificarActualizaciones() {
        guard let url = URL(string: "https://skrynix.weblocalstudio.es/novedades.json") else {
            print("❌ Error: La URL del JSON no es válida.")
            return
        }
        
        print("📡 Iniciando comprobación de actualización...")
        
        URLSession.shared.dataTask(with: url) { data, response, error in
            if let error = error {
                print("❌ Error de red/conexión: \(error.localizedDescription)")
                return
            }
            
            guard let data = data else {
                print("❌ Error: No se recibieron datos del servidor.")
                return
            }
            
            do {
                let historial = try JSONDecoder().decode([AppVersion].self, from: data)
                print("✅ JSON decodificado con éxito. Versiones encontradas: \(historial.count)")
                
                if let ultimaVersionRemota = historial.first {
                    print("🌐 Última versión en el servidor: \(ultimaVersionRemota.version)")
                    
                    if let versionActual = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                        print("💻 Versión actual de tu app ejecutándose en el Mac: \(versionActual)")
                        
                        let hayNueva = versionActual.compare(ultimaVersionRemota.version, options: .numeric) == .orderedAscending
                        print("📊 ¿Es la remota mayor que la actual?: \(hayNueva ? "SÍ" : "NO")")
                        
                        if hayNueva {
                            DispatchQueue.main.async {
                                print("🎉 Lanzando la alerta visual...")
                                self.mostrarAlerta(nuevaVersion: ultimaVersionRemota)
                            }
                        } else {
                            print("ℹ️ No se muestra alerta porque el usuario ya tiene la última versión o una superior.")
                        }
                    } else {
                        print("❌ Error: No se pudo leer el campo 'Version' (CFBundleShortVersionString) de tu proyecto de Xcode.")
                    }
                }
            } catch {
                print("❌ Error de decodificación de datos (JSON Mismatch): \(error)")
            }
        }.resume()
    }

    
    private func mostrarAlerta(nuevaVersion: AppVersion) {
        let alert = NSAlert()
        alert.messageText = "🚀 Nueva actualización disponible (v\(nuevaVersion.version))"
        alert.informativeText = "Novedades:\n" + nuevaVersion.novedades.map { "- \($0)" }.joined(separator: "\n")
        alert.addButton(withTitle: "Descargar e Instalar")
        alert.addButton(withTitle: "Más tarde")
        alert.alertStyle = .informational
        
        if alert.runModal() == .alertFirstButtonReturn {
            // 🌟 AQUÍ ESTÁ EL TRUCO:
            // En lugar de una URL fija, lee directamente la 'urlDescarga' que tú hayas escrito en el JSON para esa versión específica.
            guard let urlDescarga = URL(string: nuevaVersion.urlDescarga) else { return }
            
            URLSession.shared.downloadTask(with: urlDescarga) { location, _, _ in
                guard let location = location else { return }
                
                let carpetaTemporal = FileManager.default.temporaryDirectory
                let archivoDestino = carpetaTemporal.appendingPathComponent("Skrynix_Instalador.dmg")
                
                try? FileManager.default.removeItem(at: archivoDestino)
                try? FileManager.default.moveItem(at: location, to: archivoDestino)
                
                // Abre el instalador correspondiente (ej. el V1.0.2.dmg, V1.0.3.dmg, etc.)
                NSWorkspace.shared.open(archivoDestino)
                
                DispatchQueue.main.async {
                    NSApp.terminate(nil)
                }
            }.resume()
        }
    }

}
