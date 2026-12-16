import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import VideoToolbox

// --- RESOLUCIONES DISPONIBLES ---
nonisolated enum VideoResolution: String, CaseIterable, Identifiable, Sendable {
    case native, p2160, p1440, p1080, p720

    var id: String { rawValue }

    var title: String {
        switch self {
        case .native: return "Nativa (pantalla)"
        case .p2160: return "4K (2160p)"
        case .p1440: return "1440p"
        case .p1080: return "1080p"
        case .p720: return "720p"
        }
    }

    private var maxShortSide: Int? {
        switch self {
        case .native: return nil
        case .p2160: return 2160
        case .p1440: return 1440
        case .p1080: return 1080
        case .p720: return 720
        }
    }

    /// Tamaño final del vídeo: mantiene la proporción, nunca amplía y siempre son números pares.
    func size(forWidth width: Int, height: Int) -> (width: Int, height: Int) {
        var scale = 1.0
        if let side = maxShortSide { scale = min(scale, Double(side) / Double(min(width, height))) }
        // Límite del codificador HEVC por hardware
        scale = min(scale, 8192.0 / Double(width), 4320.0 / Double(height))
        let w = Int((Double(width) * scale).rounded())
        let h = Int((Double(height) * scale).rounded())
        return (w - w % 2, h - h % 2)
    }

    static func bitRate(width: Int, height: Int) -> Int {
        min(max(Int(Double(width * height * 60) * 0.08), 5_000_000), 60_000_000)
    }
}

// --- MOTOR DE GRABACIÓN ---
// Todo se escribe en una única cola serie, fuera del hilo principal: así la interfaz
// nunca frena la grabación y los buffers llegan al archivo en orden.
nonisolated final class RecorderEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {

    struct Settings: Sendable {
        var folder: URL
        var fallbackFolder: URL
        var baseName: String
        var width: Int
        var height: Int
        var systemAudio: Bool
        var microphone: Bool
    }

    enum Kind { case video, systemAudio, microphone }

    let queue = DispatchQueue(label: "com.skrynix.recorder", qos: .userInitiated)

    /// El sistema ha cortado la captura (no lo ha pedido la app).
    var onStreamStopped: (@Sendable (SCStream, Error) -> Void)?
    /// Ya no se puede seguir escribiendo en disco.
    var onFailure: (@Sendable (String) -> Void)?

    private let settings: Settings
    private let clock: @Sendable () -> CMTime
    private let maxParts = 5

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemInput: AVAssetWriterInput?
    private var micInput: AVAssetWriterInput?
    private var sessionStarted = false

    private var files: [URL] = []
    private var partNumber = 0

    private var paused = false
    private var pauseStart = CMTime.zero
    private var pausedTotal = CMTime.zero
    private var finished = false

    private var lastVideoTime = CMTime.invalid
    private var lastSystemTime = CMTime.invalid
    private var lastMicTime = CMTime.invalid
    private var lastFrame: CVImageBuffer?
    private var heartbeat: DispatchSourceTimer?

    init(settings: Settings, clock: @escaping @Sendable () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) }) {
        self.settings = settings
        self.clock = clock
        super.init()
    }

    func start() throws {
        try queue.sync {
            try openWriter()
            // Si la pantalla está quieta no llegan frames: repetimos el último cada segundo
            // para que el vídeo no se quede parado respecto al audio.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.repeatLastFrame(olderThan: 1.0) }
            timer.resume()
            heartbeat = timer
        }
    }

    func setPaused(_ value: Bool) {
        queue.sync {
            guard value != paused else { return }
            if value {
                pauseStart = clock()
            } else {
                pausedTotal = CMTimeAdd(pausedTotal, CMTimeSubtract(clock(), pauseStart))
            }
            paused = value
        }
    }

    /// Cierra el archivo y devuelve todos los vídeos generados.
    func finish() async -> (files: [URL], error: String?) {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard !finished else { return continuation.resume(returning: (files, nil)) }
                heartbeat?.cancel()
                heartbeat = nil
                repeatLastFrame(olderThan: 0.05, lag: 0)
                finished = true
                lastFrame = nil

                guard let writer else { return continuation.resume(returning: (files, nil)) }
                guard sessionStarted, writer.status == .writing else {
                    let message = writer.error?.localizedDescription
                    if !sessionStarted {
                        // Parte sin ningún frame: no dejamos un archivo vacío
                        writer.cancelWriting()
                        try? FileManager.default.removeItem(at: writer.outputURL)
                        files.removeAll { $0 == writer.outputURL }
                    }
                    self.writer = nil
                    return continuation.resume(returning: (files, message))
                }
                // Corta el vídeo justo donde se ha pulsado "Detener"
                let stopTime = CMTimeSubtract(paused ? pauseStart : clock(), pausedTotal)
                writer.endSession(atSourceTime: max(stopTime, CMTimeAdd(lastVideoTime, CMTime(value: 1, timescale: 60))))
                videoInput?.markAsFinished()
                systemInput?.markAsFinished()
                micInput?.markAsFinished()
                writer.finishWriting { [self] in
                    queue.async { [self] in
                        let message = self.writer?.error?.localizedDescription
                        self.writer = nil
                        continuation.resume(returning: (files, message))
                    }
                }
            }
        }
    }

    // --- ENTRADA DE DATOS ---
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen: ingest(sampleBuffer, kind: .video)
        case .audio: ingest(sampleBuffer, kind: .systemAudio)
        case .microphone: ingest(sampleBuffer, kind: .microphone)
        @unknown default: break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamStopped?(stream, error)
    }

    /// Debe llamarse siempre desde `queue`.
    func ingest(_ sampleBuffer: CMSampleBuffer, kind: Kind) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !finished, !paused, CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }

        // ScreenCaptureKit envía también avisos sin imagen ("sin cambios", "en blanco"...).
        // Escribirlos rompe el archivo, así que solo aceptamos frames completos.
        if kind == .video {
            guard Self.isCompleteFrame(sampleBuffer), CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        }

        guard let buffer = shifted(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(buffer)

        switch kind {
        case .video:
            guard !lastVideoTime.isValid || time > lastVideoTime else { return }
            lastFrame = CMSampleBufferGetImageBuffer(buffer)
            if writer == nil {
                do { try openWriter() } catch { return fail(error.localizedDescription) }
            }
            if !sessionStarted, let writer {
                writer.startSession(atSourceTime: time)
                sessionStarted = true
            }
            if append(buffer, to: videoInput) { lastVideoTime = time }
        case .systemAudio:
            guard sessionStarted, !lastSystemTime.isValid || time > lastSystemTime else { return }
            if append(buffer, to: systemInput) { lastSystemTime = time }
        case .microphone:
            guard sessionStarted, !lastMicTime.isValid || time > lastMicTime else { return }
            if append(buffer, to: micInput) { lastMicTime = time }
        }
    }

    // --- INTERNOS ---
    private static func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }

    private func append(_ buffer: CMSampleBuffer, to input: AVAssetWriterInput?) -> Bool {
        guard let writer, let input else { return false }
        if writer.status == .writing {
            guard input.isReadyForMoreMediaData else { return false }
            if input.append(buffer) { return true }
        }
        guard writer.status == .failed else { return false }

        // El archivo actual ha fallado. Lo ya escrito se conserva (está fragmentado)
        // y seguimos grabando en una parte nueva con el siguiente frame.
        let message = writer.error?.localizedDescription ?? "Error desconocido al escribir"
        print("❌ Fallo del archivo de vídeo: \(message)")
        self.writer = nil
        sessionStarted = false
        if partNumber >= maxParts { fail(message) }
        return false
    }

    private func fail(_ message: String) {
        guard !finished else { return }
        finished = true
        heartbeat?.cancel()
        heartbeat = nil
        onFailure?(message)
    }

    private func repeatLastFrame(olderThan age: Double, lag: Double = 0.5) {
        guard !finished, sessionStarted, let lastFrame, lastVideoTime.isValid else { return }
        let now = paused ? pauseStart : clock()
        let current = CMTimeSubtract(now, pausedTotal)
        guard CMTimeGetSeconds(CMTimeSubtract(current, lastVideoTime)) > age, !paused || age < 1 else { return }
        let time = CMTimeSubtract(current, CMTime(seconds: lag, preferredTimescale: 600))
        guard time > lastVideoTime else { return }

        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: lastFrame, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var buffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: lastFrame, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &buffer)
        if let buffer, append(buffer, to: videoInput) { lastVideoTime = time }
    }

    /// Resta el tiempo en pausa. El audio trae muchas muestras por buffer, por eso
    /// se desplaza la tabla de tiempos completa sin tocar la duración de cada una.
    private func shifted(_ buffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard pausedTotal > .zero else { return buffer }
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        guard count > 0 else { return nil }
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        for index in timing.indices {
            timing[index].presentationTimeStamp = CMTimeSubtract(timing[index].presentationTimeStamp, pausedTotal)
            if timing[index].decodeTimeStamp.isValid {
                timing[index].decodeTimeStamp = CMTimeSubtract(timing[index].decodeTimeStamp, pausedTotal)
            }
        }
        var copy: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: buffer, sampleTimingEntryCount: count,
                                              sampleTimingArray: &timing, sampleBufferOut: &copy)
        return copy
    }

    private func openWriter() throws {
        partNumber += 1
        let suffix = partNumber > 1 ? "_parte\(partNumber)" : ""
        let name = "\(settings.baseName)\(suffix).mov"
        do {
            try makeWriter(at: settings.folder.appendingPathComponent(name))
        } catch {
            // Si la carpeta elegida no deja escribir, grabamos en la carpeta propia de la app
            print("⚠️ No se puede escribir en la carpeta elegida: \(error.localizedDescription)")
            try FileManager.default.createDirectory(at: settings.fallbackFolder, withIntermediateDirectories: true)
            try makeWriter(at: settings.fallbackFolder.appendingPathComponent(name))
        }
    }

    private func makeWriter(at url: URL) throws {
        let newWriter = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Guarda el índice cada 10 s: si la app o el Mac se cierran de golpe, el vídeo se puede abrir
        newWriter.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)

        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: settings.width,
            AVVideoHeightKey: settings.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: VideoResolution.bitRate(width: settings.width, height: settings.height),
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel,
                AVVideoExpectedSourceFrameRateKey: 60,
                AVVideoMaxKeyFrameIntervalKey: 120
            ]
        ])
        func audio(channels: Int, bitRate: Int) -> AVAssetWriterInput {
            AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: bitRate
            ])
        }
        let system = settings.systemAudio ? audio(channels: 2, bitRate: 192_000) : nil
        let mic = settings.microphone ? audio(channels: 1, bitRate: 96_000) : nil

        for input in [video, system, mic].compactMap({ $0 }) {
            input.expectsMediaDataInRealTime = true
            guard newWriter.canAdd(input) else { throw Self.error("Formato de grabación no admitido") }
            newWriter.add(input)
        }
        guard newWriter.startWriting() else {
            throw newWriter.error ?? Self.error("No se pudo crear el archivo")
        }

        writer = newWriter
        videoInput = video
        systemInput = system
        micInput = mic
        sessionStarted = false
        lastVideoTime = .invalid
        lastSystemTime = .invalid
        lastMicTime = .invalid
        files.append(url)
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "Skrynix", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
