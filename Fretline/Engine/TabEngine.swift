import Foundation
import WebKit
import Observation

struct TrackInfo: Identifiable, Hashable {
    let index: Int
    let name: String
    let isPercussion: Bool
    var id: Int { index }
}

struct SyncProgress: Equatable {
    var count: Int
    var total: Int
}

/// Estado del editor que publica la capa web (cursor, nota, duración, técnicas, deshacer…)
struct EditorState: Equatable {
    var enabled = false
    var editable = false
    var bar = 0
    var beat = 0
    var beatCount = 0
    var barCount = 0
    /// Numeración de guitarrista: 1 = la cuerda más aguda
    var string = 0
    var stringCount = 0
    var fret: Int?
    var duration = 4
    var dotted = false
    var triplet = false
    var isRest = true
    var techniques: [String: Bool]?
    var dirty = false
    var canUndo = false
    var canRedo = false

    init() {}

    init(dict d: [String: Any]) {
        let int: (String) -> Int = { (d[$0] as? NSNumber)?.intValue ?? 0 }
        let bool: (String) -> Bool = { d[$0] as? Bool ?? false }
        enabled = bool("enabled"); editable = bool("editable")
        bar = int("bar"); beat = int("beat"); beatCount = int("beatCount"); barCount = int("barCount")
        string = int("string"); stringCount = int("stringCount")
        fret = (d["fret"] as? NSNumber)?.intValue
        duration = int("duration"); dotted = bool("dotted"); triplet = bool("triplet"); isRest = bool("isRest")
        techniques = d["techniques"] as? [String: Bool]
        dirty = bool("dirty"); canUndo = bool("canUndo"); canRedo = bool("canRedo")
    }
}

enum EditorError: LocalizedError {
    case failed(String)
    var errorDescription: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

struct SongsterrConversion {
    let gpData: Data
    let title: String
    let artist: String
    let videoId: String?
    let syncPoints: [SyncPoint]
}

/// Envuelve el WKWebView con alphaTab. Swift manda comandos (`window.fretline.*`)
/// y recibe eventos (`webkit.messageHandlers.fretline`).
@MainActor
@Observable
final class TabEngine: NSObject, WKScriptMessageHandler {
    let webView: WKWebView

    private(set) var isReady = false
    private(set) var isPlayerReady = false
    private(set) var isPlaying = false
    private(set) var title = ""
    private(set) var artist = ""
    private(set) var tracks: [TrackInfo] = []
    private(set) var barCount = 0
    private(set) var currentTime: Double = 0   // ms
    private(set) var endTime: Double = 0       // ms
    private(set) var currentBar = 0
    private(set) var hasSelection = false
    /// Compases seleccionados para el bucle (índices 0-based, inclusivos)
    private(set) var barSelection: ClosedRange<Int>?
    /// Se ha tocado el primer compás y se espera el segundo
    private(set) var waitingForBarEnd = false
    private(set) var syncPoints: [SyncPoint] = []
    private(set) var syncProgress: SyncProgress?
    /// WebKit no deja arrancar el audio del sintetizador hasta que se toque la partitura
    private(set) var audioBlocked = false
    /// Latencia de salida que informa el sistema (ms), usada en modo automático
    private(set) var autoLatencyMs = 0
    var lastError: String?

    // Medio externo (YouTube): alphaTab pide, nosotros reenviamos
    @ObservationIgnored var onExternalPlay: (() -> Void)?
    @ObservationIgnored var onExternalPause: (() -> Void)?
    @ObservationIgnored var onExternalSeek: ((Double) -> Void)?
    @ObservationIgnored var onExternalRate: ((Double) -> Void)?
    @ObservationIgnored var onScoreLoaded: ((_ title: String, _ artist: String) -> Void)?
    @ObservationIgnored var onSyncPointsChanged: (([SyncPoint]) -> Void)?
    @ObservationIgnored var onEdited: ((StringEdit) -> Void)?
    /// Aviso breve (no es un error), p. ej. notas que no se pudieron mover
    var notice: String?
    /// Barra espaciadora pulsada con el foco dentro de la partitura (Mac)
    @ObservationIgnored var onSpace: (() -> Void)?

    @ObservationIgnored private var currentMode: PlaybackMode = .synth
    @ObservationIgnored private var pending: [(String, [Any])] = []
    @ObservationIgnored private var conversions: [String: CheckedContinuation<SongsterrConversion, Error>] = [:]
    @ObservationIgnored private var exports: [String: CheckedContinuation<(Data, [SyncPoint]), Error>] = [:]
    @ObservationIgnored private var creations: [String: CheckedContinuation<Data, Error>] = [:]

    /// Estado del editor que publica la capa web
    private(set) var editorState = EditorState()

    override init() {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(LocalSchemeHandler(), forURLScheme: LocalSchemeHandler.scheme)
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        config.mediaTypesRequiringUserActionForPlayback = []
        let controller = WKUserContentController()
        config.userContentController = controller

        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: config)
        super.init()

        controller.add(WeakScriptMessageHandler(self), name: "fretline")
        webView.isInspectable = true // Safari > Desarrollo > iPad para depurar
        #if os(iOS)
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = false
        #endif
        webView.load(URLRequest(url: LocalSchemeHandler.appURL("index.html")))
    }

    // MARK: - Comandos

    func loadSong(url: URL, syncPoints: [SyncPoint], edits: [StringEdit] = [], mode: PlaybackMode) {
        self.syncPoints = syncPoints
        currentMode = mode
        isPlayerReady = false
        invoke("loadSong", [["url": url.absoluteString,
                             "syncPoints": syncPoints.map(\.dict),
                             "edits": edits.map(\.dict),
                             "mode": mode.rawValue]])
    }

    /// Mueve los compases seleccionados a la cuerda vecina (+1 hacia el agudo, −1 hacia el grave)
    func moveSelectionToString(_ delta: Int) { invoke("moveSelectionToString", [delta]) }
    /// Deshacer: recarga la canción aplicando solo estas ediciones
    func reloadWithEdits(_ edits: [StringEdit]) { invoke("reloadWithEdits", [edits.map(\.dict)]) }

    func setMode(_ mode: PlaybackMode) {
        guard mode != currentMode else { return }
        currentMode = mode
        isPlayerReady = false
        isPlaying = false
        audioBlocked = false
        invoke("setMode", [mode.rawValue])
    }

    // La sesión de audio la gestiona WebKit; tocarla en cada play puede interrumpir el sintetizador
    func playPause() { invoke("playPause") }
    func play() { invoke("play") }
    func pause() { invoke("pause") }
    func stop() { invoke("stop") }
    func setSpeed(_ value: Double) { invoke("setSpeed", [value]) }
    func setLooping(_ on: Bool) { invoke("setLooping", [on]) }
    func clearSelection() { invoke("clearSelection"); hasSelection = false }
    func setBarSelectMode(_ on: Bool) { invoke("setBarSelectMode", [on]); if !on { waitingForBarEnd = false } }
    func selectBars(_ range: ClosedRange<Int>) { invoke("selectBars", [range.lowerBound, range.upperBound]) }
    func adjustBarSelection(start delta: Int) { invoke("adjustBarSelection", ["start", delta]) }
    func adjustBarSelection(end delta: Int) { invoke("adjustBarSelection", ["end", delta]) }
    func shiftBarSelection(_ delta: Int) { invoke("shiftBarSelection", [delta]) }
    func setMetronome(_ on: Bool) { invoke("setMetronome", [on]) }
    func setCountIn(_ on: Bool) { invoke("setCountIn", [on]) }
    func showTracks(_ indices: [Int]) { invoke("showTracks", [indices]) }
    func setMute(_ index: Int, _ on: Bool) { invoke("setMute", [index, on]) }
    func setSolo(_ index: Int, _ on: Bool) { invoke("setSolo", [index, on]) }
    func setLayout(horizontal: Bool) { invoke("setLayout", [horizontal ? "horizontal" : "page"]) }
    func setScale(_ scale: Double) { invoke("setScale", [scale]) }

    // YouTube -> alphaTab
    func externalTime(_ ms: Double) { invoke("externalTime", [ms], queueIfNotReady: false) }
    func externalDuration(_ ms: Double) { invoke("externalDuration", [ms]) }
    func externalState(playing: Bool) { invoke("externalState", [playing]) }
    /// Pre-roll de YouTube: el cursor espera quieto hasta `ms` (tiempo del vídeo)
    func holdExternal(untilMs ms: Double) { invoke("holdExternal", [ms]) }
    /// Retraso del cursor para igualar lo que tarda el sonido en oírse. Negativo = automático.
    func setLatency(ms: Int) { invoke("setLatency", [ms < 0 ? NSNull() as Any : ms as Any]) }

    // Sincronización
    func markNextBar(atMs ms: Double) { invoke("markNextBar", [ms]) }
    func quickSync(atMs ms: Double) { invoke("quickSync", [ms]) }
    func undoLastMark() { invoke("undoLastMark") }
    func clearSync() { invoke("clearSync"); syncProgress = nil }
    func nudgeSync(_ deltaMs: Double) { invoke("nudgeSync", [deltaMs]) }

    func convertSongsterr(meta: [String: Any], parts: [Any], videos: [[String: Any]]) async throws -> SongsterrConversion {
        let requestId = UUID().uuidString
        let payload: [String: Any] = ["requestId": requestId, "meta": meta, "parts": parts, "videos": videos]
        return try await withCheckedThrowingContinuation { continuation in
            conversions[requestId] = continuation
            invoke("convertSongsterr", [payload])
        }
    }

    private func invoke(_ fn: String, _ args: [Any] = [], queueIfNotReady: Bool = true) {
        guard isReady else {
            if queueIfNotReady { pending.append((fn, args)) }
            return
        }
        // `fn` puede ser una ruta, p. ej. "editor.typeDigit" → window.fretline.editor.typeDigit(...)
        webView.callAsyncJavaScript("const p = fn.split('.'); let t = window.fretline; for (const k of p.slice(0, -1)) t = t[k]; t[p[p.length - 1]](...args); return null;",
                                    arguments: ["fn": fn, "args": args],
                                    in: nil, in: .page) { [weak self] result in
            if case .failure(let error) = result {
                self?.lastError = "JS \(fn): \(Self.jsMessage(error))"
            }
        }
    }

    // MARK: - Editor

    /// Llama a window.fretline.editor.<fn>(...)
    func editor(_ fn: String, _ args: [Any] = []) { invoke("editor.\(fn)", args) }

    /// Exporta la partitura editada a Guitar Pro 7 (con los sync points desplazados por compases nuevos/borrados)
    func exportEdited() async throws -> (Data, [SyncPoint]) {
        let requestId = UUID().uuidString
        return try await withCheckedThrowingContinuation { continuation in
            exports[requestId] = continuation
            editor("export", [requestId])
        }
    }

    /// Crea una tab vacía y devuelve sus bytes en Guitar Pro 7
    func createScore(_ options: [String: Any]) async throws -> Data {
        let requestId = UUID().uuidString
        var payload = options
        payload["requestId"] = requestId
        return try await withCheckedThrowingContinuation { continuation in
            creations[requestId] = continuation
            editor("createScore", [payload])
        }
    }

    // MARK: - Análisis

    /// Tonalidad de la canción y escala de cada instrumento (se calcula en JS sobre la partitura cargada)
    func analyze() async throws -> SongAnalysis {
        guard isReady else { throw EditorError.failed("The tab is still loading.") }
        let value: Any?
        do {
            value = try await webView.callAsyncJavaScript(
                "if (!window.fretline.analyzeJSON) return null; return window.fretline.analyzeJSON();",
                arguments: [:], in: nil, contentWorld: .page)
        } catch {
            throw EditorError.failed(Self.jsMessage(error))
        }
        guard let json = value as? String else {
            throw EditorError.failed("The app’s web files are out of date. Do a clean build (./clean.sh, then build again).")
        }
        do {
            return try JSONDecoder().decode(SongAnalysis.self, from: Data(json.utf8))
        } catch {
            throw EditorError.failed("Couldn’t read the analysis: \(error.localizedDescription)")
        }
    }

    /// Mensaje real de una excepción de JavaScript (WebKit solo dice «A JavaScript exception occurred»)
    static func jsMessage(_ error: Error) -> String {
        let info = (error as NSError).userInfo
        if let message = info["WKJavaScriptExceptionMessage"] as? String {
            if let line = info["WKJavaScriptExceptionLineNumber"] { return "\(message) (line \(line))" }
            return message
        }
        return error.localizedDescription
    }

    // MARK: - Eventos desde JS

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        let num: (String) -> Double? = { (body[$0] as? NSNumber)?.doubleValue }

        switch type {
        case "ready":
            isReady = true
            let queued = pending
            pending.removeAll()
            queued.forEach { invoke($0.0, $0.1) }

        case "scoreLoaded":
            title = body["title"] as? String ?? ""
            artist = body["artist"] as? String ?? ""
            barCount = Int(num("barCount") ?? 0)
            tracks = (body["tracks"] as? [[String: Any]] ?? []).compactMap { t in
                guard let i = (t["index"] as? NSNumber)?.intValue else { return nil }
                return TrackInfo(index: i, name: t["name"] as? String ?? "Track \(i + 1)",
                                 isPercussion: t["isPercussion"] as? Bool ?? false)
            }
            onScoreLoaded?(title, artist)

        case "playerReady":
            isPlayerReady = true

        case "playerState":
            isPlaying = body["playing"] as? Bool ?? false

        case "key":
            if body["key"] as? String == "space" { onSpace?() }

        case "audioBlocked":
            audioBlocked = true

        case "edited":
            if let op = (body["op"] as? [String: Any]).flatMap(StringEdit.init(dict:)) { onEdited?(op) }
            let moved = Int(num("moved") ?? 0)
            let skipped = Int(num("skipped") ?? 0)
            if skipped > 0 {
                let bars = (body["skippedBars"] as? [NSNumber] ?? []).map { "\($0.intValue)" }
                let where_ = bars.isEmpty ? "" : (bars.count == 1 ? " (bar \(bars[0]))" : " (bars \(bars.joined(separator: ", ")))")
                notice = "Moved \(moved) notes. \(skipped) didn’t fit on the new string and stayed where they were\(where_)."
            }

        case "editFailed":
            lastError = body["message"] as? String

        case "notice":
            notice = body["message"] as? String

        case "latency":
            autoLatencyMs = Int(num("autoMs") ?? 0)

        case "audioUnblocked":
            audioBlocked = false

        case "position":
            currentTime = num("currentTime") ?? 0
            endTime = num("endTime") ?? 0

        case "bar":
            currentBar = Int(num("barIndex") ?? 0)

        case "selection":
            hasSelection = body["hasSelection"] as? Bool ?? false

        case "barSelection":
            if let s = (body["start"] as? NSNumber)?.intValue, let e = (body["end"] as? NSNumber)?.intValue {
                barSelection = s...max(s, e)
                hasSelection = true
            } else {
                barSelection = nil
                hasSelection = false
            }
            waitingForBarEnd = body["waitingForEnd"] as? Bool ?? false

        case "syncPoints":
            let points = (body["points"] as? [[String: Any]] ?? []).compactMap(SyncPoint.init(dict:))
            syncPoints = points
            if let total = syncProgress?.total { syncProgress = SyncProgress(count: points.count, total: total) }
            onSyncPointsChanged?(points)

        case "syncMarked":
            syncProgress = SyncProgress(count: Int(num("count") ?? 0), total: Int(num("total") ?? 0))

        case "syncMarkDone":
            let total = Int(num("total") ?? 0)
            syncProgress = SyncProgress(count: total, total: total)

        case "externalPlay": onExternalPlay?()
        case "externalPause": onExternalPause?()
        case "externalSeek": if let ms = num("ms") { onExternalSeek?(ms) }
        case "externalRate": if let rate = num("rate") { onExternalRate?(rate) }

        case "editorState":
            editorState = EditorState(dict: body)

        case "editorExported":
            guard let id = body["requestId"] as? String, let continuation = exports.removeValue(forKey: id) else { return }
            if let b64 = body["gpBase64"] as? String, let data = Data(base64Encoded: b64) {
                let points = (body["syncPoints"] as? [[String: Any]] ?? []).compactMap(SyncPoint.init(dict:))
                continuation.resume(returning: (data, points))
            } else {
                continuation.resume(throwing: EditorError.failed(body["error"] as? String ?? "Couldn’t export the tab."))
            }

        case "newTabCreated":
            guard let id = body["requestId"] as? String, let continuation = creations.removeValue(forKey: id) else { return }
            if let b64 = body["gpBase64"] as? String, let data = Data(base64Encoded: b64) {
                continuation.resume(returning: data)
            } else {
                continuation.resume(throwing: EditorError.failed(body["error"] as? String ?? "Couldn’t create the tab."))
            }

        case "songsterrConverted":
            guard let id = body["requestId"] as? String, let continuation = conversions.removeValue(forKey: id) else { return }
            if let error = body["error"] as? String {
                continuation.resume(throwing: SongsterrError.conversion(error))
            } else if let b64 = body["gpBase64"] as? String, let data = Data(base64Encoded: b64) {
                let points = (body["syncPoints"] as? [[String: Any]] ?? []).compactMap(SyncPoint.init(dict:))
                continuation.resume(returning: SongsterrConversion(gpData: data,
                                                                   title: body["title"] as? String ?? "",
                                                                   artist: body["artist"] as? String ?? "",
                                                                   videoId: body["videoId"] as? String,
                                                                   syncPoints: points))
            } else {
                continuation.resume(throwing: SongsterrError.conversion("Empty response"))
            }

        case "error":
            lastError = body["message"] as? String

        default:
            break
        }
    }
}
