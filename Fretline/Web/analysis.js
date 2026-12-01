// Análisis armónico de la partitura: tonalidad de la canción y escala de cada instrumento.
//
// - Tonalidad: algoritmo de Krumhansl-Schmuckler (correlación del histograma de notas,
//   ponderado por duración, con los perfiles de tonalidad mayor y menor).
// - Escala por pista: la escala que cubre más «tiempo sonando» de sus notas con el menor
//   número de notas, prefiriendo como raíz la tónica de la canción.

const SHARPS = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];
const FLATS = ['C', 'Db', 'D', 'Eb', 'E', 'F', 'Gb', 'G', 'Ab', 'A', 'Bb', 'B'];

// Perfiles de Krumhansl-Kessler
const MAJOR_PROFILE = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88];
const MINOR_PROFILE = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17];

// Escalas candidatas (intervalos desde la raíz)
export const SCALES = [
  { id: 'major', name: 'Major (Ionian)', steps: [0, 2, 4, 5, 7, 9, 11] },
  { id: 'minor', name: 'Natural minor (Aeolian)', steps: [0, 2, 3, 5, 7, 8, 10] },
  { id: 'dorian', name: 'Dorian', steps: [0, 2, 3, 5, 7, 9, 10] },
  { id: 'mixolydian', name: 'Mixolydian', steps: [0, 2, 4, 5, 7, 9, 10] },
  { id: 'phrygian', name: 'Phrygian', steps: [0, 1, 3, 5, 7, 8, 10] },
  { id: 'lydian', name: 'Lydian', steps: [0, 2, 4, 6, 7, 9, 11] },
  { id: 'locrian', name: 'Locrian', steps: [0, 1, 3, 5, 6, 8, 10] },
  { id: 'harmonicMinor', name: 'Harmonic minor', steps: [0, 2, 3, 5, 7, 8, 11] },
  { id: 'melodicMinor', name: 'Melodic minor', steps: [0, 2, 3, 5, 7, 9, 11] },
  { id: 'phrygianDominant', name: 'Phrygian dominant', steps: [0, 1, 4, 5, 7, 8, 10] },
  { id: 'majorPentatonic', name: 'Major pentatonic', steps: [0, 2, 4, 7, 9] },
  { id: 'minorPentatonic', name: 'Minor pentatonic', steps: [0, 3, 5, 7, 10] },
  { id: 'blues', name: 'Blues', steps: [0, 3, 5, 6, 7, 10] },
  { id: 'majorBlues', name: 'Major blues', steps: [0, 2, 3, 4, 7, 9] },
];

// Tonalidades que se escriben con bemoles (tónica mayor o menor)
const FLAT_MAJOR = new Set([5, 10, 3, 8, 1, 6]);   // F Bb Eb Ab Db Gb
const FLAT_MINOR = new Set([2, 7, 0, 5, 10, 3]);   // D G C F Bb Eb

function correlation(a, b) {
  const n = a.length;
  const ma = a.reduce((s, x) => s + x, 0) / n;
  const mb = b.reduce((s, x) => s + x, 0) / n;
  let num = 0, da = 0, db = 0;
  for (let i = 0; i < n; i++) {
    num += (a[i] - ma) * (b[i] - mb);
    da += (a[i] - ma) ** 2;
    db += (b[i] - mb) ** 2;
  }
  return da && db ? num / Math.sqrt(da * db) : 0;
}

function rotate(profile, tonic) {
  // perfil[i] es el peso del grado i; lo colocamos sobre la clase de altura (tonic + i)
  const out = new Array(12);
  for (let i = 0; i < 12; i++) out[(tonic + i) % 12] = profile[i];
  return out;
}

/** Nombres de nota según la tonalidad (bemoles en F, Bb, Eb…; sostenidos en el resto) */
export function noteNames(tonic, mode) {
  const flat = mode === 'minor' ? FLAT_MINOR.has(tonic) : FLAT_MAJOR.has(tonic);
  return flat ? FLATS : SHARPS;
}

/** Tonalidad más probable de un histograma de 12 clases de altura */
export function detectKey(hist) {
  const total = hist.reduce((s, x) => s + x, 0);
  if (!total) return null;
  const ranked = [];
  for (let t = 0; t < 12; t++) {
    ranked.push({ tonic: t, mode: 'major', r: correlation(hist, rotate(MAJOR_PROFILE, t)) });
    ranked.push({ tonic: t, mode: 'minor', r: correlation(hist, rotate(MINOR_PROFILE, t)) });
  }
  ranked.sort((a, b) => b.r - a.r);
  const [best, second] = ranked;
  // Confianza: correlación absoluta y ventaja sobre la segunda (0…1)
  const confidence = Math.max(0, Math.min(1, best.r * 0.6 + (best.r - second.r) * 4));
  return { ...best, confidence, alternatives: ranked.slice(1, 3) };
}

/** Escala que mejor describe un histograma; `key` (tónica de la canción) desempata la raíz */
export function detectScale(hist, key) {
  const total = hist.reduce((s, x) => s + x, 0);
  if (!total) return null;
  const used = hist.filter((w) => w / total >= 0.01).length;
  let best = null;
  for (let root = 0; root < 12; root++) {
    for (const scale of SCALES) {
      const pcs = scale.steps.map((s) => (root + s) % 12);
      const inside = pcs.reduce((s, pc) => s + hist[pc], 0) / total;
      // Penaliza escalas con notas que la pista no toca (pentatónica antes que mayor si basta)
      const unused = pcs.filter((pc) => hist[pc] / total < 0.01).length;
      let score = inside - 0.012 * (pcs.length - 5) - 0.01 * unused;
      if (key) {
        if (root === key.tonic) score += 0.02;
        // Modo coherente con la canción (menor ↔ escalas menores)
        const minorish = ['minor', 'dorian', 'phrygian', 'harmonicMinor', 'melodicMinor', 'minorPentatonic', 'blues', 'locrian', 'phrygianDominant'].includes(scale.id);
        if (root === key.tonic && (key.mode === 'minor') === minorish) score += 0.01;
      }
      // La raíz suele ser una de las notas más tocadas
      score += 0.02 * (hist[root] / total);
      if (!best || score > best.score) best = { root, scale, pcs, inside, score };
    }
  }
  const outside = [];
  for (let pc = 0; pc < 12; pc++) {
    if (!best.pcs.includes(pc) && hist[pc] / total >= 0.03) outside.push(pc);
  }
  return { ...best, outside, used };
}

/** Recorre la partitura y suma la duración de cada clase de altura (por pista y total) */
export function histograms(score) {
  const song = new Array(12).fill(0);
  const tracks = [];
  for (const track of score.tracks) {
    const percussion = track.staves.some((s) => s.isPercussion);
    const hist = new Array(12).fill(0);
    let notes = 0;
    let lowest = null;
    if (!percussion) {
      for (const staff of track.staves) {
        for (const bar of staff.bars) {
          for (const voice of bar.voices) {
            for (const beat of voice.beats) {
              if (beat.isRest || !beat.notes?.length) continue;
              const dur = beat.playbackDuration || beat.displayDuration || 960;
              for (const note of beat.notes) {
                if (note.isDead || note.isTieDestination) continue;
                const value = note.realValue;
                if (typeof value !== 'number' || !isFinite(value)) continue;
                const pc = ((value % 12) + 12) % 12;
                // Notas fantasma o muy cortas cuentan menos
                const w = dur * (note.isGhost ? 0.5 : 1);
                hist[pc] += w;
                notes++;
                if (lowest == null || value < lowest) lowest = value;
              }
            }
          }
        }
      }
    }
    tracks.push({ track, percussion, hist, notes, lowest });
    if (!percussion) {
      // El bajo marca mucho la tonalidad: pesa un poco más
      const isBass = lowest != null && lowest < 40;
      for (let i = 0; i < 12; i++) song[i] += hist[i] * (isBass ? 1.5 : 1);
    }
  }
  return { song, tracks };
}

const KEY_SIGNATURE_MAJOR = { '-7': 11, '-6': 6, '-5': 1, '-4': 8, '-3': 3, '-2': 10, '-1': 5, 0: 0, 1: 7, 2: 2, 3: 9, 4: 4, 5: 11, 6: 6, 7: 1 };

/** Armadura escrita en el archivo (si la hay) */
function writtenKey(score) {
  const mb = score.masterBars?.[0];
  if (!mb || mb.keySignature == null) return null;
  const sig = Number(mb.keySignature);
  const minor = Number(mb.keySignatureType) === 1;
  let tonic = KEY_SIGNATURE_MAJOR[sig];
  if (tonic == null) return null;
  if (minor) tonic = (tonic + 9) % 12;
  return { tonic, mode: minor ? 'minor' : 'major', signature: sig };
}

function keyName(tonic, mode) {
  return `${noteNames(tonic, mode)[tonic]} ${mode}`;
}

/** Análisis completo, listo para mandar a Swift */
export function analyzeScore(score) {
  const { song, tracks } = histograms(score);
  const key = detectKey(song);
  const written = writtenKey(score);
  const names = key ? noteNames(key.tonic, key.mode) : SHARPS;
  const total = song.reduce((s, x) => s + x, 0);

  const result = {
    key: key && {
      tonic: names[key.tonic],
      mode: key.mode,
      name: keyName(key.tonic, key.mode),
      relative: key.mode === 'major'
        ? keyName((key.tonic + 9) % 12, 'minor')
        : keyName((key.tonic + 3) % 12, 'major'),
      confidence: Math.round(key.confidence * 100) / 100,
      alternatives: key.alternatives.map((a) => keyName(a.tonic, a.mode)),
      scaleNotes: (key.mode === 'major' ? SCALES[0] : SCALES[1]).steps.map((s) => names[(key.tonic + s) % 12]),
    },
    // Armadura del archivo: muchos GP la dejan en C aunque no lo sea, así que es solo informativa
    written: written && written.signature !== 0 ? keyName(written.tonic, written.mode) : null,
    usage: total ? song.map((w, pc) => ({ note: names[pc], share: Math.round((w / total) * 1000) / 1000 })) : [],
    tracks: tracks.map(({ track, percussion, hist, notes }) => {
      const base = { index: track.index, name: track.name || `Track ${track.index + 1}`, percussion, notes };
      if (percussion || !notes) return base;
      const sc = detectScale(hist, key);
      const tTotal = hist.reduce((s, x) => s + x, 0);
      return {
        ...base,
        scale: `${names[sc.root]} ${sc.scale.name}`,
        scaleId: sc.scale.id,
        root: names[sc.root],
        scaleNotes: sc.scale.steps.map((s) => names[(sc.root + s) % 12]),
        coverage: Math.round(sc.inside * 100) / 100,
        outside: sc.outside.map((pc) => names[pc]),
        usedNotes: hist.map((w, pc) => (w / tTotal >= 0.01 ? names[pc] : null)).filter(Boolean),
      };
    }),
  };
  return result;
}
