//! Fits known lyrics to a song, letter by letter.
//!
//! The host runs an acoustic model that says, for every 20 ms of the song, how
//! much it sounds like each letter. Nothing here recognises words: the words
//! are given, and the one question is where along the song their letters fall.
//! That is why it works in any language the model knows letters for, over
//! music, and on singing no speech recogniser can transcribe.
//!
//! The fit is the best single path through the whole song that says every
//! letter in order, with silence allowed anywhere. It runs twice:
//!
//! 1. Freely. This finds how far the lyric's own line times are from this
//!    recording: providers time one edition, and the one playing often starts
//!    half a second earlier or later.
//! 2. Guided, each line kept near its own time after that correction, so a
//!    repeated chorus cannot be taken for the next one. Line times that do not
//!    belong to this recording are recognised by how badly they fit, and the
//!    free path stands.

/// How much less likely silence is made. The model was trained on speech and
/// calls most singing over a band silence; it still ranks the letters well.
const SILENCE_PENALTY: f32 = 4.0;
/// How far from its line's own time a word may be sung.
const SLACK_MS: i64 = 1_200;
/// A line with nothing timed after it.
const LAST_LINE_MS: i64 = 15_000;
/// Line starts this close to one shared offset agree with it.
const AGREE_MS: i64 = 250;
/// The largest difference between two editions that is looked for.
const MAX_OFFSET_MS: i64 = 12_000;
/// The share of lines that must agree before line times are followed.
const MIN_SUPPORT: f32 = 0.2;
/// With this many lines agreeing on one offset the lyric is this song's.
const CLEAR_SUPPORT: f32 = 0.5;
/// How much worse, per letter, the guided path may fit and still be believed.
const GUIDE_COST: f32 = 0.45;
/// Past this many steps the free path costs more memory than a phone should
/// give it: about 60 MB.
const MAX_CELLS: usize = 240_000_000;
const OUTSIDE: f32 = -60.0;
const NEVER: f32 = -1e9;
/// A word is over this long after its last letter when nothing follows it.
const TAIL_MS: i64 = 260;
/// A pause at least this long separates a word from the next.
const PAUSE_MS: i64 = 700;

/// The model's output for one song. Column 0 is silence, column 1 the gap
/// between words, the rest the letters the lyric uses.
pub struct Emissions {
    pub values: Vec<f32>,
    pub columns: usize,
    pub frame_ms: f64,
}

pub struct Lyric {
    /// Column of each letter, words one after another.
    pub letters: Vec<u32>,
    /// The word each letter belongs to.
    pub letter_words: Vec<u32>,
    /// The line each word belongs to.
    pub word_lines: Vec<u32>,
    /// When each line starts by its provider, or a negative number.
    pub line_starts_ms: Vec<i64>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct WordTime {
    pub start_ms: i64,
    pub end_ms: i64,
    /// Log likelihood of the word's letters where they were placed; zero is
    /// certain. NaN for a word with no letter the model knows.
    pub confidence: f32,
}

pub struct Fit {
    pub words: Vec<WordTime>,
    /// How much later this recording runs than the provider's line times.
    pub offset_ms: i64,
    /// The share of line times that agree on that offset.
    pub support: f32,
    /// Whether the line times were followed.
    pub guided: bool,
    /// Log likelihood per letter of the path taken.
    pub score: f32,
    /// How much better the words are heard than the same lyric with every line
    /// spelled backwards. Near zero, they are not the words being sung. None
    /// when the line times already show that they are, or nobody sings.
    pub gain: Option<f32>,
}

#[derive(Clone, Copy)]
struct Step {
    /// None for the gap after a word.
    word: Option<u32>,
    line: u32,
    column: u32,
}

pub fn fit(emissions: &Emissions, lyric: &Lyric) -> Option<Fit> {
    let columns = emissions.columns;
    if columns < 3 || lyric.letters.is_empty() || emissions.values.len() < columns { return None }
    if lyric.letters.len() != lyric.letter_words.len() { return None }
    let frames = emissions.values.len() / columns;
    let scores = normalised(&emissions.values, columns, frames);

    let mut steps: Vec<Step> = Vec::with_capacity(lyric.letters.len() * 5 / 4);
    for (index, (&column, &word)) in lyric.letters.iter().zip(&lyric.letter_words).enumerate() {
        let line = *lyric.word_lines.get(word as usize)?;
        if column as usize >= columns || line as usize >= lyric.line_starts_ms.len() { return None }
        steps.push(Step { word: Some(word), line, column });
        if lyric.letter_words.get(index + 1) != Some(&word) {
            steps.push(Step { word: None, line, column: 1 });
        }
    }
    // Every letter needs a frame of its own.
    if frames < lyric.letters.len() { return None }

    let letters = lyric.letters.len() as f32;
    let frame_ms = emissions.frame_ms;
    let free = (frames.saturating_mul(2 * steps.len() + 1) <= MAX_CELLS)
        .then(|| best_path(&scores, columns, frames, &steps, None))
        .flatten();
    let (offset_ms, support) = free.as_ref()
        .map_or((0, 0.0), |path| shared_offset(path, &steps, lyric, frame_ms));

    let timed = lyric.line_starts_ms.iter().filter(|&&t| t >= 0).count();
    let mut chosen: Option<(Path, bool)> = None;
    if timed * 2 > lyric.line_starts_ms.len() && (free.is_none() || support >= MIN_SUPPORT) {
        let windows = windows(&lyric.line_starts_ms, offset_ms, frame_ms, frames);
        if let Some(path) = best_path(&scores, columns, frames, &steps, Some(&windows)) {
            let believed = free.as_ref()
                .map_or(true, |f| (f.score - path.score) / letters <= GUIDE_COST);
            if believed { chosen = Some((path, true)) }
        }
    }
    let gain = match (&chosen, &free) {
        (Some(_), _) if support >= CLEAR_SUPPORT => None,
        // Hardly any singing to compare with, as in a karaoke version.
        _ if letters_heard(&scores, columns) * 4 < lyric.letters.len() => None,
        (_, Some(path)) => {
            let backwards = backwards(&steps);
            best_path(&scores, columns, frames, &backwards, None)
                .map(|other| heard(path, &steps) - heard(&other, &backwards))
        }
        _ => None,
    };
    let (path, guided) = match chosen { Some(found) => found, None => (free?, false) };
    Some(Fit {
        words: word_times(&path, &steps, lyric.word_lines.len(), &lyric.word_lines, frame_ms),
        offset_ms,
        support,
        guided,
        score: path.score / letters,
        gain,
    })
}

/// How many letters stand out by themselves, whatever the lyric says.
fn letters_heard(scores: &[f32], columns: usize) -> usize {
    let mut before = 0;
    scores.chunks_exact(columns).filter(|row| {
        let top = (0..columns).max_by(|&a, &b| row[a].total_cmp(&row[b])).unwrap_or(0);
        let new = top != std::mem::replace(&mut before, top);
        new && top >= 2
    }).count()
}

/// The same letters with each line spelled from its end: as many sounds, as
/// common and as close together, and nothing anyone sings.
fn backwards(steps: &[Step]) -> Vec<Step> {
    let mut out: Vec<Step> = Vec::with_capacity(steps.len());
    for line in steps.chunk_by(|a, b| a.line == b.line) {
        // The gap that ends a line stays at its end.
        let (last, rest) = match line.split_last() {
            Some((gap, rest)) if gap.word.is_none() => (Some(*gap), rest),
            _ => (None, line),
        };
        out.extend(rest.iter().rev().copied());
        out.extend(last);
    }
    out
}

/// How well the letters of a path were heard, every word counting the same.
fn heard(path: &Path, steps: &[Step]) -> f32 {
    let (mut total, mut words) = (0.0, 0);
    for word in steps.iter().zip(&path.spans).filter(|(s, _)| s.word.is_some()).collect::<Vec<_>>()
        .chunk_by(|a, b| a.0.word == b.0.word)
    {
        let values: Vec<f32> = word.iter().filter_map(|(_, span)| span.map(|s| s.2)).collect();
        if values.is_empty() { continue }
        total += values.iter().sum::<f32>() / values.len() as f32;
        words += 1;
    }
    total / words.max(1) as f32
}

/// Log probabilities over the columns given, silence held down.
fn normalised(values: &[f32], columns: usize, frames: usize) -> Vec<f32> {
    let mut out = values[..frames * columns].to_vec();
    for row in out.chunks_exact_mut(columns) {
        row[0] -= SILENCE_PENALTY;
        let top = row.iter().copied().fold(f32::NEG_INFINITY, f32::max);
        let total: f32 = row.iter().map(|v| (v - top).exp()).sum();
        let whole = top + total.ln();
        for value in row.iter_mut() { *value -= whole }
    }
    out
}

struct Path {
    /// First frame, last frame and summed score of every step, `None` for a
    /// step passed over (only word gaps can be).
    spans: Vec<Option<(u32, u32, f32)>>,
    score: f32,
}

/// Best path through the steps with silence between any two, as states
/// `silence, step, silence, step, …, silence`. `windows` holds each line's
/// first and one-past-last frame.
///
/// With windows only the states that can be reached at a frame are worked on,
/// which turns a whole song into a narrow band.
fn best_path(scores: &[f32], columns: usize, frames: usize, steps: &[Step], windows: Option<&[(usize, usize)]>) -> Option<Path> {
    let states = 2 * steps.len() + 1;
    // Bound backtracking storage on both free and guided paths so long tracks
    // with very large lyric documents never spike memory and trigger iOS Jetsam.
    if frames.saturating_mul(states) > MAX_CELLS {
        return None;
    }
    let mut before = vec![NEVER; states];
    let mut now = vec![NEVER; states];
    // Two bits a state: stay, from the one before, from the letter before,
    // or over a word gap.
    let stride = states.div_ceil(4);
    let mut back = vec![0u8; stride * frames];

    // The steps whose line is open at a frame.
    let mut low = 0usize;
    let mut high = 0usize;
    let mut previous = (0usize, 0usize);
    for frame in 0..frames {
        if let Some(windows) = windows {
            // Lines open and close in order; the lowest open one and the
            // highest are enough.
            while low < steps.len() && windows[steps[low].line as usize].1 <= frame { low += 1 }
            while high < steps.len() && windows[steps[high].line as usize].0 <= frame { high += 1 }
        } else {
            low = 0;
            high = steps.len();
        }
        // The silences either side of the open steps stay reachable.
        let from = 2 * low.min(high);
        let to = 2 * high;
        let row = &scores[frame * columns..(frame + 1) * columns];
        if frame == 0 {
            now[0] = row[0];
            if to >= 1 { now[1] = row[steps[0].column as usize] }
            std::mem::swap(&mut before, &mut now);
            now[..].fill(NEVER);
            previous = (0, to.max(1).min(states - 1));
            continue;
        }
        let trace = &mut back[stride * frame..stride * (frame + 1)];
        for state in from..=to {
            let mut best = before[state];
            let mut kind = 0u8;
            if state >= 1 && before[state - 1] > best { best = before[state - 1]; kind = 1 }
            let emission = if state % 2 == 1 {
                let at = state / 2;
                if state >= 3 {
                    // Straight from the letter before, unless it is the same
                    // letter twice: then a silence must part them.
                    if steps[at].column != steps[at - 1].column && before[state - 2] > best {
                        best = before[state - 2];
                        kind = 2;
                    }
                    // Words sung without a gap between them.
                    if state >= 5 && steps[at - 1].word.is_none() && before[state - 4] > best {
                        best = before[state - 4];
                        kind = 3;
                    }
                }
                row[steps[at].column as usize]
            } else {
                row[0]
            };
            let outside = state % 2 == 1 && windows.is_some_and(|w| {
                let (a, b) = w[steps[state / 2].line as usize];
                frame < a || frame >= b
            });
            now[state] = if best <= NEVER / 2.0 { NEVER } else { best + if outside { OUTSIDE } else { emission } };
            trace[state / 4] |= kind << (2 * (state % 4));
        }
        // What this frame did not touch is out of reach from here on.
        for state in previous.0..=previous.1 { before[state] = NEVER }
        std::mem::swap(&mut before, &mut now);
        previous = (from, to.min(states - 1));
    }

    let mut state = if before[states - 1] > before[states - 2] { states - 1 } else { states - 2 };
    let score = before[state];
    if score <= NEVER / 2.0 { return None }
    let mut spans = vec![None; steps.len()];
    for frame in (0..frames).rev() {
        if state % 2 == 1 {
            let at = state / 2;
            let value = scores[frame * columns + steps[at].column as usize];
            // The best frame of a held letter says how well it was heard.
            let span = spans[at].get_or_insert((frame as u32, frame as u32, value));
            span.0 = frame as u32;
            span.2 = span.2.max(value);
        }
        if frame == 0 { break }
        let kind = (back[stride * frame + state / 4] >> (2 * (state % 4))) & 3;
        state -= [0, 1, 2, 4][kind as usize];
    }
    Some(Path { spans, score })
}

/// The difference most line starts share, and how many share it.
fn shared_offset(path: &Path, steps: &[Step], lyric: &Lyric, frame_ms: f64) -> (i64, f32) {
    let mut seen = vec![false; lyric.line_starts_ms.len()];
    let mut differences: Vec<i64> = Vec::new();
    let mut lines = 0;
    for (step, span) in steps.iter().zip(&path.spans) {
        let line = step.line as usize;
        if seen[line] || step.word.is_none() { continue }
        seen[line] = true;
        let given = lyric.line_starts_ms[line];
        if given < 0 { continue }
        lines += 1;
        if let Some(span) = span {
            let difference = (span.0 as f64 * frame_ms) as i64 - given;
            if difference.abs() <= MAX_OFFSET_MS { differences.push(difference) }
        }
    }
    if differences.is_empty() { return (0, 0.0) }
    differences.sort_unstable();
    // The densest stretch of differences, then its middle.
    let (mut best, mut start) = ((0, 0), 0);
    for end in 0..differences.len() {
        while differences[end] - differences[start] > 2 * AGREE_MS { start += 1 }
        // Ties go to the smaller correction.
        let count = end + 1 - start;
        let held = best.1 - best.0;
        if count > held || (count == held && differences[(start + end) / 2].abs() < differences[(best.0 + best.1) / 2].abs()) {
            best = (start, end + 1);
        }
    }
    (differences[(best.0 + best.1 - 1) / 2], (best.1 - best.0) as f32 / lines as f32)
}

/// Where each line may be sung, in frames, never going backwards.
fn windows(starts: &[i64], offset: i64, frame_ms: f64, frames: usize) -> Vec<(usize, usize)> {
    let count = starts.len();
    let to_frame = |ms: i64| ((ms.max(0) as f64 / frame_ms) as usize).min(frames);
    let mut out = vec![(0, frames); count];
    let mut opened = 0;
    for line in 0..count {
        if starts[line] >= 0 { opened = opened.max(to_frame(starts[line] + offset - SLACK_MS)) }
        out[line].0 = opened;
    }
    let mut closes = frames;
    for line in (0..count).rev() {
        let next = starts[line + 1..].iter().copied().find(|&t| t >= 0);
        if starts[line] >= 0 {
            // Two lines may share a start (a second voice); each still needs room.
            let end = match next {
                Some(next) => next.max(starts[line]),
                None => starts[line] + LAST_LINE_MS,
            };
            closes = closes.min(to_frame(end + offset + SLACK_MS));
        } else if let Some(next) = next {
            closes = closes.min(to_frame(next + offset + SLACK_MS));
        }
        out[line].1 = closes;
    }
    // The last line may run to the end of the song.
    if let Some(last) = out.last_mut() { last.1 = frames }
    out
}

fn word_times(path: &Path, steps: &[Step], count: usize, lines: &[u32], frame_ms: f64) -> Vec<WordTime> {
    let ms = |frame: u32| (frame as f64 * frame_ms) as i64;
    let mut spans: Vec<Option<(u32, u32, f32, u32)>> = vec![None; count];
    for (step, span) in steps.iter().zip(&path.spans) {
        let (Some(word), Some(span)) = (step.word, span) else { continue };
        let held = spans[word as usize].get_or_insert((span.0, span.1, 0.0, 0));
        held.1 = span.1;
        held.2 += span.2;
        held.3 += 1;
    }
    let mut out: Vec<WordTime> = spans.iter().map(|span| match span {
        Some((from, to, sum, letters)) => WordTime {
            start_ms: ms(*from), end_ms: ms(*to + 1), confidence: sum / (*letters).max(1) as f32,
        },
        None => WordTime { start_ms: -1, end_ms: -1, confidence: f32::NAN },
    }).collect();

    // The model marks a letter where it begins, so a held note's end is not in
    // it. A word lasts until the next one unless a pause comes between.
    let mut next: Option<(i64, u32)> = None;
    for index in (0..count).rev() {
        if out[index].start_ms < 0 { continue }
        let spoken = out[index].end_ms;
        let end = match next {
            Some((start, line)) if line == lines[index] && start - spoken <= PAUSE_MS => start,
            Some((start, _)) => (spoken + TAIL_MS).min(start),
            None => spoken + TAIL_MS,
        };
        out[index].end_ms = end.max(out[index].start_ms + 40);
        next = Some((out[index].start_ms, lines[index]));
    }
    // A word with no letters the model knows (a number, a symbol) takes what
    // its neighbours on the line leave.
    let mut index = 0;
    while index < count {
        if out[index].start_ms >= 0 { index += 1; continue }
        let first = index;
        while index < count && out[index].start_ms < 0 && lines[index] == lines[first] { index += 1 }
        let before = first.checked_sub(1).filter(|&w| lines[w] == lines[first]).map(|w| out[w]);
        let after = out.get(index).filter(|w| w.start_ms >= 0 && lines[index] == lines[first]).copied();
        let room = (index - first) as i64;
        let (from, until) = match (before, after) {
            (Some(b), Some(a)) => {
                // It shares the word before it, whose end ran up to the next.
                let from = b.start_ms + (a.start_ms - b.start_ms) / (room + 1);
                out[first - 1].end_ms = out[first - 1].end_ms.min(from.max(b.start_ms + 40));
                (from, a.start_ms)
            }
            (Some(b), None) => (b.end_ms, b.end_ms + 300 * room),
            (None, Some(a)) => ((a.start_ms - 300 * room).max(0), a.start_ms),
            (None, None) => continue,
        };
        for (step, word) in (first..index).enumerate() {
            out[word].start_ms = from + (until - from) * step as i64 / room;
            out[word].end_ms = (from + (until - from) * (step as i64 + 1) / room).max(out[word].start_ms + 1);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A song that "says" each word at the given frame, one letter every 5
    /// frames, over a model that mostly hears silence.
    fn song(frames: usize, columns: usize, said: &[(usize, &[u32])]) -> Emissions {
        let mut values = vec![-9.0f32; frames * columns];
        for row in values.chunks_exact_mut(columns) { row[0] = 3.0 }
        for (at, letters) in said {
            for (index, &letter) in letters.iter().enumerate() {
                values[(at + index * 5) * columns + letter as usize] = 1.0;
            }
        }
        Emissions { values, columns, frame_ms: 20.0 }
    }

    fn lyric(lines: &[&[&[u32]]], starts: &[i64]) -> Lyric {
        let mut out = Lyric { letters: vec![], letter_words: vec![], word_lines: vec![], line_starts_ms: starts.to_vec() };
        for (line, words) in lines.iter().enumerate() {
            for word in *words {
                for &letter in *word {
                    out.letters.push(letter);
                    out.letter_words.push(out.word_lines.len() as u32);
                }
                out.word_lines.push(line as u32);
            }
        }
        out
    }

    const A: &[u32] = &[2, 3, 4];
    const B: &[u32] = &[5, 6, 7];

    #[test]
    fn a_lyric_that_is_not_sung_is_no_better_than_its_letters_backwards() {
        let song = song(600, 8, &[(100, A), (150, B), (300, A), (400, B)]);
        let right = fit(&song, &lyric(&[&[A, B], &[A, B]], &[-1, -1])).unwrap();
        assert!(right.gain.unwrap() > 1.0, "{:?}", right.gain);
        let wrong = fit(&song, &lyric(&[&[&[4, 2, 7], &[3, 6]], &[&[6, 2, 5], &[3, 7]]], &[-1, -1])).unwrap();
        assert!(wrong.gain.unwrap() < right.gain.unwrap() / 2.0, "{:?} {:?}", wrong.gain, right.gain);
    }

    #[test]
    fn words_land_where_they_are_said() {
        let song = song(600, 8, &[(100, A), (150, B), (400, B)]);
        let fit = fit(&song, &lyric(&[&[A, B], &[B]], &[-1, -1])).unwrap();
        assert_eq!(fit.words.iter().map(|w| w.start_ms).collect::<Vec<_>>(), [2_000, 3_000, 8_000]);
        assert!(!fit.guided);
        assert!(fit.words[0].confidence > -1.0);
    }

    #[test]
    fn a_shifted_edition_is_measured_and_followed() {
        let said: Vec<(usize, &[u32])> = (0..8).map(|i| (100 + i * 150, if i % 2 == 0 { A } else { B })).collect();
        let song = song(1_500, 8, &said);
        let starts: Vec<i64> = said.iter().map(|(at, _)| *at as i64 * 20 - 640).collect();
        let lines: Vec<&[&[u32]]> = said.iter().map(|(_, w)| if *w == A { &[A][..] } else { &[B][..] }).collect();
        let fit = fit(&song, &lyric(&lines, &starts)).unwrap();
        assert!(fit.guided);
        assert_eq!(fit.offset_ms, 640);
        assert_eq!(fit.support, 1.0);
        assert!(fit.words.iter().zip(&said).all(|(w, (at, _))| w.start_ms == *at as i64 * 20));
    }

    /// The same words come round again; only the line times say which is which.
    #[test]
    fn a_missed_chorus_does_not_take_the_next_one() {
        // The third time round, the first line is drowned out.
        let song = song(2_000, 8, &[(100, A), (300, B), (900, B), (1_100, A), (1_300, B)]);
        let starts = [2_000, 6_000, 14_000, 18_000, 22_000, 26_000];
        let fit = fit(&song, &lyric(&[&[A], &[B], &[A], &[B], &[A], &[B]], &starts)).unwrap();
        assert!(fit.guided);
        assert_eq!(fit.words[3].start_ms, 18_000);
        assert_eq!(fit.words[4].start_ms, 22_000);
        assert!((12_800..18_000).contains(&fit.words[2].start_ms));
        assert!(fit.words[2].confidence < fit.words[3].confidence - 3.0);
    }

    #[test]
    fn line_times_of_another_song_are_not_followed() {
        let said: Vec<(usize, &[u32])> = (0..8).map(|i| (100 + i * 150, if i % 2 == 0 { A } else { B })).collect();
        let song = song(1_500, 8, &said);
        let starts = [1_000, 1_900, 9_000, 9_500, 17_000, 17_300, 25_100, 29_000];
        let lines: Vec<&[&[u32]]> = said.iter().map(|(_, w)| if *w == A { &[A][..] } else { &[B][..] }).collect();
        let fit = fit(&song, &lyric(&lines, &starts)).unwrap();
        assert!(!fit.guided);
        assert!(fit.words.iter().zip(&said).all(|(w, (at, _))| w.start_ms == *at as i64 * 20));
    }

    #[test]
    fn a_repeated_letter_is_said_twice() {
        let twice: &[u32] = &[2, 2];
        let song = song(200, 8, &[(50, twice)]);
        let fit = fit(&song, &lyric(&[&[twice]], &[-1])).unwrap();
        assert_eq!(fit.words[0].start_ms, 1_000);
        assert!(fit.words[0].end_ms >= 1_120);
    }

    #[test]
    fn an_unknown_word_sits_between_its_neighbours() {
        let song = song(400, 8, &[(100, A), (200, B)]);
        let fit = fit(&song, &lyric(&[&[A, &[], B]], &[-1])).unwrap();
        assert!(fit.words[1].confidence.is_nan());
        assert!(fit.words[0].start_ms < fit.words[1].start_ms && fit.words[1].start_ms < fit.words[2].start_ms);
        assert!(fit.words[0].end_ms <= fit.words[1].start_ms);
    }

    #[test]
    fn nothing_to_say_is_no_fit() {
        let song = song(10, 8, &[]);
        assert!(fit(&song, &lyric(&[&[&[]]], &[-1])).is_none());
        assert!(fit(&song, &lyric(&[&[A, B, A, B]], &[-1])).is_none());
    }
}
