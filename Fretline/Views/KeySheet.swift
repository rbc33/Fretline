import SwiftUI

/// Tonalidad de la canción y escala que usa cada instrumento.
struct KeySheet: View {
    let engine: TabEngine

    @Environment(\.dismiss) private var dismiss
    @State private var analysis: SongAnalysis?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if let analysis {
                    content(analysis)
                } else if let errorMessage {
                    ContentUnavailableView("Couldn’t analyze the tab", systemImage: "exclamationmark.triangle", description: Text(errorMessage))
                } else {
                    ProgressView("Analyzing…")
                }
            }
            .navigationTitle("Key & Scales")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .sheetSize(width: 560, height: 620)
        .task {
            do { analysis = try await engine.analyze() } catch { errorMessage = error.localizedDescription }
        }
    }

    @ViewBuilder
    private func content(_ a: SongAnalysis) -> some View {
        List {
            if let key = a.key {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(key.name.capitalizedFirst)
                            .font(.largeTitle.bold())
                        Text("Relative \(key.relative). \(confidenceText(key.confidence))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        NoteChips(notes: key.scaleNotes, root: key.tonic)
                            .padding(.top, 4)
                    }
                    .padding(.vertical, 4)
                    if key.confidence < 0.6, !key.alternatives.isEmpty {
                        Label("Could also be \(key.alternatives.joined(separator: " or ")).", systemImage: "questionmark.circle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if let written = a.written, written.lowercased() != key.name.lowercased() {
                        Label("The file’s key signature says \(written).", systemImage: "doc.text")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Song key")
                } footer: {
                    Text("Estimated from how long each note sounds across all tracks (drums excluded).")
                }

                if !a.usage.isEmpty {
                    Section("Notes used") { UsageBars(usage: a.usage, scale: Set(key.scaleNotes)) }
                }
            }

            Section("Scale per instrument") {
                ForEach(a.tracks) { track in
                    TrackScaleRow(track: track)
                }
            }
        }
    }

    private func confidenceText(_ c: Double) -> String {
        switch c {
        case 0.75...: return "High confidence."
        case 0.5..<0.75: return "Medium confidence."
        default: return "Low confidence: the song may change key or use many chromatic notes."
        }
    }
}

private struct TrackScaleRow: View {
    let track: SongAnalysis.Track

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(track.name).font(.headline)
                Spacer()
                if let coverage = track.coverage {
                    Text("\(Int((coverage * 100).rounded())) % in scale")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(coverage >= 0.9 ? Color.secondary : Color.orange)
                        .help("Share of this track’s playing time that falls on the scale notes")
                }
            }
            if track.percussion {
                Text("Percussion: no scale").font(.callout).foregroundStyle(.secondary)
            } else if let scale = track.scale, let notes = track.scaleNotes {
                Text(scale).font(.callout)
                NoteChips(notes: notes, root: track.root, used: Set(track.usedNotes ?? []))
                if let outside = track.outside, !outside.isEmpty {
                    Text("Also plays: \(outside.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("No notes").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Notas de una escala; la raíz resaltada y, si se indica, las que no toca la pista atenuadas.
private struct NoteChips: View {
    let notes: [String]
    var root: String?
    var used: Set<String>?

    var body: some View {
        HStack(spacing: 6) {
            ForEach(notes, id: \.self) { note in
                let isRoot = note == root
                let isUsed = used?.contains(note) ?? true
                Text(note)
                    .font(.callout.bold().monospaced())
                    .frame(minWidth: 30)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 4)
                    .background(isRoot ? Color.accentColor : Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(isRoot ? Color.white : Color.primary)
                    .opacity(isUsed ? 1 : 0.4)
                    .help(isRoot ? "Root" : (isUsed ? "In the scale" : "In the scale, not played by this track"))
            }
        }
    }
}

/// Cuánto suena cada una de las 12 notas en toda la canción.
private struct UsageBars: View {
    let usage: [SongAnalysis.NoteUsage]
    let scale: Set<String>

    var body: some View {
        let maxShare = max(usage.map(\.share).max() ?? 1, 0.001)
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(usage, id: \.self) { u in
                VStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(scale.contains(u.note) ? Color.accentColor : Color.secondary.opacity(0.4))
                        .frame(height: max(2, 70 * u.share / maxShare))
                    Text(u.note).font(.caption2.monospaced())
                }
                .frame(maxWidth: .infinity)
                .help("\(u.note): \(Int((u.share * 100).rounded())) % of the time")
            }
        }
        .frame(height: 92)
        .padding(.vertical, 4)
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
