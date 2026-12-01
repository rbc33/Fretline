import Foundation

/// Resultado del análisis armónico (lo calcula Web/analysis.js)
struct SongAnalysis: Decodable {
    struct Key: Decodable {
        let tonic: String
        let mode: String
        let name: String
        let relative: String
        let confidence: Double
        let alternatives: [String]
        let scaleNotes: [String]
    }

    struct NoteUsage: Decodable, Hashable {
        let note: String
        let share: Double
    }

    struct Track: Decodable, Identifiable {
        let index: Int
        let name: String
        let percussion: Bool
        let notes: Int
        let scale: String?
        let root: String?
        let scaleNotes: [String]?
        let coverage: Double?
        let outside: [String]?
        let usedNotes: [String]?

        var id: Int { index }
    }

    let key: Key?
    /// Armadura escrita en el archivo (si no es C)
    let written: String?
    let usage: [NoteUsage]
    let tracks: [Track]
}
