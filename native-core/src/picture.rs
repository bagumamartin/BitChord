//! Which stretches of a song a music video really carries, and where.
//!
//! [`crate::align`] asks whether two recordings share their harmony. For a
//! picture that question is wrong both ways: a cover of the same song, a live
//! take or its instrumental share it, while the song's own video fails it when
//! it ends early or stops for a scene. This asks whether the *same recording*
//! is heard. The onsets of eight seconds of a song, 10 ms apart, are as good
//! as a fingerprint: the same recording repeats them almost exactly, through
//! another master, a lossy upload or a bleeped word; another performance, or
//! the same track with another voice on it, never does.
//!
//! Measured on real uploads, correlation per window: a song in its own video
//! 0.83 to 1.00; its instrumental, karaoke, television and live versions 0.3
//! to 0.9 and uneven; covers and other songs under 0.7, mostly near zero.

use crate::align::{decode_mono, onsets, ONSET_SECONDS};

/// Windows of eight seconds, one every four.
const WINDOW: usize = 800;
const HOP: usize = 400;
/// The same recording is heard in this window.
const SAME: f64 = 0.80;
/// Below this the video carries something else here: a scene, credits, another
/// song. Between the two it carries the same music performed or mixed
/// differently, which speaks against the video as a whole.
const ELSEWHERE: f64 = 0.40;
/// Share of the windows with this music in them that must be this recording.
const EXACT_SHARE: f64 = 0.75;
/// The same for a video the catalogue itself pairs with the song, which may
/// carry another mix of it: one official video reaches 0.68. A
/// television performance over the record reached 0.62 without any pairing.
const PAIRED_EXACT_SHARE: f64 = 0.65;
/// Share of the song that must be heard in the video.
const COVERED_SHARE: f64 = 0.5;
/// A stretch the video lacks is played through when shorter than this.
const BRIDGE_SECONDS: f64 = 12.0;
/// Offsets closer than this belong to one stretch.
const STEADY: i64 = 4;
/// Peaks kept per window; a loop repeats itself and offers several.
const PEAKS: usize = 10;

/// Song time `t` in `[song_start, song_end)` is video time `t + offset`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Stretch {
    pub song_start: f64,
    pub song_end: f64,
    pub offset: f64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct PictureMap {
    /// In song order; a hole between two is a passage the video lacks.
    pub stretches: Vec<Stretch>,
    /// Of the windows where the video has this music, the share that is this
    /// very recording.
    pub exact: f64,
    /// Of the whole song, the share that recording was heard in.
    pub covered: f64,
    /// The median correlation of the windows heard.
    pub correlation: f64,
}

impl PictureMap {
    pub fn is_confident(&self) -> bool {
        self.clears(EXACT_SHARE)
    }

    /// Good enough for a video known from elsewhere to be this song's.
    pub fn is_confident_if_paired(&self) -> bool {
        self.clears(PAIRED_EXACT_SHARE)
    }

    fn clears(&self, exact: f64) -> bool {
        let seconds = self.stretches.last().map_or(0.0, |s| s.song_end);
        let cuts = self.stretches.windows(2)
            .filter(|pair| (pair[1].offset - pair[0].offset).abs() > 0.3)
            .count();
        !self.stretches.is_empty()
            && self.exact >= exact
            && self.covered >= COVERED_SHARE
            && cuts as f64 <= 1.0 + seconds / 30.0
    }
}

/// None when the song is nowhere in the video; an error when one of the files
/// cannot be read, which says nothing about the pair.
pub fn map_files(song: &str, video: &str) -> Result<Option<PictureMap>, String> {
    let read = |path: &str| decode_mono(path).map(|signal| onsets(&signal))
        .ok_or_else(|| "undecodable".to_string());
    // When running urgently in the foreground (not background-paced), decode
    // and extract onsets for both recordings concurrently on 2 threads to
    // roughly halve cold video-alignment startup latency (~800 ms -> ~420 ms).
    if !crate::analyzer::models::is_paced() {
        let (a, b) = std::thread::scope(|s| {
            let song_handle = s.spawn(|| read(song));
            let video_res = read(video);
            let song_res = song_handle
                .join()
                .unwrap_or_else(|_| Err("undecodable".to_string()));
            (song_res, video_res)
        });
        return Ok(map(&a?, &b?));
    }
    Ok(map(&read(song)?, &read(video)?))
}

#[derive(Clone, Copy)]
struct Peak {
    lag: i64,
    score: f64,
}

struct Heard {
    start: usize,
    lag: i64,
    score: f64,
}

pub fn map(song: &[f32], video: &[f32]) -> Option<PictureMap> {
    if song.len() < WINDOW || video.len() < WINDOW {
        return None;
    }
    let mut starts: Vec<usize> = (0..=song.len() - WINDOW).step_by(HOP).collect();
    // Silence has no onsets to compare.
    let spread: Vec<f64> = starts.iter().map(|&s| deviation(&song[s..s + WINDOW])).collect();
    let mut ordered = spread.clone();
    ordered.sort_by(f64::total_cmp);
    let floor = ordered[ordered.len() / 2] * 0.15;
    let mut index = 0;
    starts.retain(|_| {
        index += 1;
        spread[index - 1] > floor.max(1e-6)
    });
    if starts.is_empty() {
        return None;
    }

    let song_half = halved(song);
    let video_half = halved(video);
    let peaks: Vec<Vec<Peak>> = starts.iter().map(|&start| {
        crate::pace::tick();
        peaks_of(&song_half[start / 2..(start + WINDOW) / 2], &video_half, start / 2)
            .into_iter()
            .map(|coarse| {
                (coarse * 2 - 2..=coarse * 2 + 2)
                    .map(|lag| Peak { lag, score: correlation(song, video, start, WINDOW, lag) })
                    .max_by(|a, b| a.score.total_cmp(&b.score))
                    .unwrap()
            })
            .collect()
    }).collect();

    let chain = best_chain(&starts, &peaks);
    if chain.is_empty() {
        return None;
    }
    // Windows the chain passed over are judged where it says they should be.
    let heard: Vec<Heard> = starts.iter().enumerate().map(|(w, &start)| {
        if let Some(&(_, k)) = chain.iter().find(|(at, _)| *at == w) {
            return Heard { start, lag: peaks[w][k].lag, score: peaks[w][k].score };
        }
        let before = chain.iter().rev().find(|(at, _)| *at < w).map(|&(at, k)| peaks[at][k].lag);
        let after = chain.iter().find(|(at, _)| *at > w).map(|&(at, k)| peaks[at][k].lag);
        [before, after].into_iter().flatten()
            .flat_map(|lag| lag - 6..=lag + 6)
            .map(|lag| Heard { start, lag, score: correlation(song, video, start, WINDOW, lag) })
            .max_by(|a, b| a.score.total_cmp(&b.score))
            .unwrap()
    }).collect();

    let same: Vec<&Heard> = heard.iter().filter(|h| h.score >= SAME).collect();
    if same.is_empty() {
        return None;
    }
    let unlike = unlike(&heard);
    let mut scores: Vec<f64> = same.iter().map(|h| h.score).collect();
    scores.sort_by(f64::total_cmp);

    Some(PictureMap {
        exact: same.len() as f64 / (same.len() + unlike) as f64,
        covered: same.len() as f64 / heard.len() as f64,
        correlation: scores[scores.len() / 2],
        stretches: stretches(&same, song, video),
    })
}

/// Windows where the video has this music, but not this recording of it.
///
/// A window on a cut holds two places of the video and fits neither, and one on
/// a passage the video left out finds only the bars that resemble it. Neither
/// says anything about the performance, so neither is held against the video.
fn unlike(heard: &[Heard]) -> usize {
    let mut count = 0;
    let mut at = 0;
    while at < heard.len() {
        if heard[at].score >= SAME {
            at += 1;
            continue;
        }
        let first = at;
        while at < heard.len() && heard[at].score < SAME { at += 1; }
        let run = &heard[first..at];
        let between = run.iter().filter(|h| h.score >= ELSEWHERE).count();
        let excused = match (first.checked_sub(1).map(|i| &heard[i]), heard.get(at)) {
            (Some(before), Some(after)) if (before.lag - after.lag).abs() > STEADY => {
                let left_out = (before.lag - after.lag).max(0) as usize;
                (left_out + WINDOW).div_ceil(HOP)
            }
            // The edge of a scene, or of the video's end.
            _ => run.iter().any(|h| h.score < ELSEWHERE) as usize,
        };
        count += between.saturating_sub(excused);
    }
    count
}

/// The run of windows that together are heard best in one pass of the video.
/// Staying at an offset is free, so a loop that fits in several places keeps
/// the one the rest of the song agrees on.
fn best_chain(starts: &[usize], peaks: &[Vec<Peak>]) -> Vec<(usize, usize)> {
    const WORTH: f64 = 0.45;
    const CUT: f64 = 0.9;
    let mut total: Vec<Vec<f64>> = Vec::with_capacity(peaks.len());
    let mut from: Vec<Vec<Option<(usize, usize)>>> = Vec::with_capacity(peaks.len());
    for w in 0..peaks.len() {
        let mut totals = Vec::with_capacity(peaks[w].len());
        let mut sources = Vec::with_capacity(peaks[w].len());
        for peak in &peaks[w] {
            let mut best = (0.0, None);
            for (v, row) in total.iter().enumerate() {
                let steps = ((starts[w] - starts[v]) / HOP).max(1) as i64;
                for (k, &so_far) in row.iter().enumerate() {
                    let moved = peak.lag - peaks[v][k].lag;
                    let cost = if moved.abs() <= (2 * steps).min(12) {
                        0.0
                    } else if starts[w] as i64 + moved < starts[v] as i64 {
                        // The video would have to run backwards.
                        continue;
                    } else {
                        CUT
                    };
                    if so_far - cost > best.0 {
                        best = (so_far - cost, Some((v, k)));
                    }
                }
            }
            totals.push(best.0 + peak.score - WORTH);
            sources.push(best.1);
        }
        total.push(totals);
        from.push(sources);
    }
    let mut at = total.iter().enumerate()
        .flat_map(|(w, row)| row.iter().enumerate().map(move |(k, &t)| (t, w, k)))
        .max_by(|a, b| a.0.total_cmp(&b.0))
        .filter(|best| best.0 > 0.0)
        .map(|(_, w, k)| (w, k));
    let mut chain = Vec::new();
    while let Some((w, k)) = at {
        chain.push((w, k));
        at = from[w][k];
    }
    chain.reverse();
    chain
}

/// Joins the windows heard into stretches of one offset, finds the cuts
/// between them and leaves out the passages the video lacks.
fn stretches(same: &[&Heard], song: &[f32], video: &[f32]) -> Vec<Stretch> {
    struct Run { start: i64, end: i64, lags: Vec<i64> }
    impl Run {
        fn lag(&self) -> i64 {
            let mut sorted = self.lags.clone();
            sorted.sort_unstable();
            sorted[sorted.len() / 2]
        }
    }
    let gap = (BRIDGE_SECONDS / ONSET_SECONDS) as i64;
    let mut runs: Vec<Run> = Vec::new();
    for window in same {
        let (start, end) = (window.start as i64, (window.start + WINDOW) as i64);
        match runs.last_mut() {
            Some(run) if (window.lag - run.lag()).abs() <= STEADY && start - run.end < gap => {
                run.end = end;
                run.lags.push(window.lag);
            }
            _ => runs.push(Run { start, end, lags: vec![window.lag] }),
        }
    }
    // Follow each run out to where it stops being the recording.
    let mut edges: Vec<(i64, i64, i64)> = runs.iter()
        .map(|run| (reach(song, video, run.start, run.lag(), -1), reach(song, video, run.end, run.lag(), 1), run.lag()))
        .collect();
    for i in 1..edges.len() {
        let (before, after) = (edges[i - 1], edges[i]);
        if after.0 - before.1 < gap {
            let from = runs[i - 1].end.min(runs[i].start) - HOP as i64;
            let to = runs[i - 1].end.max(runs[i].start) + HOP as i64;
            let cut = cut_between(song, video, from.max(0), to.min(song.len() as i64), before.2, after.2);
            edges[i - 1].1 = cut;
            edges[i].0 = cut;
        }
    }
    let length = song.len() as i64;
    if edges[0].0 < gap { edges[0].0 = 0; }
    let last = edges.len() - 1;
    if length - edges[last].1 < gap { edges[last].1 = length; }
    edges.into_iter().filter(|(start, end, _)| end > start).map(|(start, end, lag)| Stretch {
        song_start: start as f64 * ONSET_SECONDS,
        song_end: end as f64 * ONSET_SECONDS,
        offset: lag as f64 * ONSET_SECONDS,
    }).collect()
}

/// Two seconds at a time, half a second apart, while they still match.
fn reach(song: &[f32], video: &[f32], edge: i64, lag: i64, way: i64) -> i64 {
    let mut at = edge;
    loop {
        let start = if way > 0 { at - 150 } else { at - 50 };
        if start < 0 || start as usize + 200 > song.len()
            || correlation(song, video, start as usize, 200, lag) < 0.6 {
            return at;
        }
        at += way * 50;
    }
}

/// The instant between `from` and `to` that leaves the most of the song's
/// onsets on their own side.
fn cut_between(song: &[f32], video: &[f32], from: i64, to: i64, before: i64, after: i64) -> i64 {
    let miss = |i: i64, lag: i64| -> f64 {
        let j = i + lag;
        if j < 0 || j as usize >= video.len() { return song[i as usize].abs() as f64; }
        (song[i as usize] - video[j as usize]).abs() as f64
    };
    let mut total: f64 = (from..to).map(|i| miss(i, after)).sum();
    let mut best = (total, from);
    for i in from..to {
        total += miss(i, before) - miss(i, after);
        if total < best.0 { best = (total, i + 1); }
    }
    best.1
}

fn halved(signal: &[f32]) -> Vec<f32> {
    signal.chunks_exact(2).map(|pair| (pair[0] + pair[1]) * 0.5).collect()
}

fn deviation(values: &[f32]) -> f64 {
    let n = values.len() as f64;
    let mean = values.iter().map(|&v| v as f64).sum::<f64>() / n;
    (values.iter().map(|&v| (v as f64 - mean).powi(2)).sum::<f64>() / n).sqrt()
}

/// Pearson correlation of the window at `start` with the video `lag` later.
/// Zero where the video does not reach.
fn correlation(song: &[f32], video: &[f32], start: usize, length: usize, lag: i64) -> f64 {
    let there = start as i64 + lag;
    if there < 0 || there as usize + length > video.len() || start + length > song.len() {
        return 0.0;
    }
    let (a, b) = (&song[start..start + length], &video[there as usize..there as usize + length]);
    let n = length as f64;
    let (mut sa, mut sb, mut saa, mut sbb, mut sab) = (0f64, 0f64, 0f64, 0f64, 0f64);
    for (&x, &y) in a.iter().zip(b) {
        let (x, y) = (x as f64, y as f64);
        sa += x;
        sb += y;
        saa += x * x;
        sbb += y * y;
        sab += x * y;
    }
    let scale = ((saa - sa * sa / n) * (sbb - sb * sb / n)).sqrt();
    if scale < 1e-9 { 0.0 } else { (sab - sa * sb / n) / scale }
}

/// The lags (in half-rate frames) at which `window`, taken from `start`, fits
/// the whole video best.
fn peaks_of(window: &[f32], video: &[f32], start: usize) -> Vec<i64> {
    let n = window.len();
    if video.len() < n { return Vec::new(); }
    let mean = window.iter().sum::<f32>() / n as f32;
    let centred: Vec<f32> = window.iter().map(|v| v - mean).collect();
    let own = centred.iter().map(|v| (v * v) as f64).sum::<f64>().sqrt();
    if own < 1e-9 { return Vec::new(); }
    let (mut sum, mut squares) = (0f64, 0f64);
    for &v in &video[..n] {
        sum += v as f64;
        squares += (v as f64).powi(2);
    }
    let mut scores = Vec::with_capacity(video.len() - n + 1);
    for at in 0..=video.len() - n {
        if at > 0 {
            let (gone, new) = (video[at - 1] as f64, video[at + n - 1] as f64);
            sum += new - gone;
            squares += new * new - gone * gone;
        }
        let spread = (squares - sum * sum / n as f64).max(0.0).sqrt();
        scores.push(if spread < 1e-6 { 0.0 } else { dot(&centred, &video[at..at + n]) as f64 / (own * spread) });
    }
    let mut tops: Vec<usize> = (0..scores.len())
        .filter(|&i| scores[i] > 0.3
            && (i == 0 || scores[i] >= scores[i - 1])
            && (i + 1 == scores.len() || scores[i] > scores[i + 1]))
        .collect();
    tops.sort_by(|&a, &b| scores[b].total_cmp(&scores[a]));
    tops.truncate(PEAKS);
    tops.into_iter().map(|at| at as i64 - start as i64).collect()
}

/// Eight lanes, so the compiler may use the vector unit: float addition is not
/// reordered for a plain sum.
fn dot(a: &[f32], b: &[f32]) -> f32 {
    let mut lanes = [0f32; 8];
    let (mut left, mut right) = (a.chunks_exact(8), b.chunks_exact(8));
    for (x, y) in (&mut left).zip(&mut right) {
        for lane in 0..8 { lanes[lane] += x[lane] * y[lane]; }
    }
    lanes.iter().sum::<f32>()
        + left.remainder().iter().zip(right.remainder()).map(|(x, y)| x * y).sum::<f32>()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Onsets as a recording has them: a hit now and then, each its own size.
    fn recording(seconds: usize, seed: u64) -> Vec<f32> {
        let mut state = seed.wrapping_mul(0x9E3779B97F4A7C15) | 1;
        let mut next = move || {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            (state >> 40) as f32 / (1u64 << 24) as f32
        };
        let mut level = 0.0;
        (0..seconds * 100).map(|_| {
            level *= 0.7;
            if next() < 0.06 { level += 1.0 + 3.0 * next(); }
            level + 0.1 * next()
        }).collect()
    }

    /// The same music with another voice on it.
    fn sung_over(music: &[f32], seed: u64, loudness: f32) -> Vec<f32> {
        music.iter().zip(recording(music.len() / 100 + 1, seed)).map(|(m, v)| m + v * loudness).collect()
    }

    /// The video's time for a song time, both in hundreds of frames.
    fn at(map: &PictureMap, song: f64) -> Option<f64> {
        let unit = 100.0 * ONSET_SECONDS;
        let song = song * unit;
        map.stretches.iter().find(|s| song >= s.song_start && song < s.song_end).map(|s| (song + s.offset) / unit)
    }

    /// "Ayo": the song starts 47 s in and stops for a 71 s scene.
    #[test]
    fn a_scene_in_the_middle_is_stepped_over() {
        let song = recording(225, 1);
        let mut video = recording(47, 2);
        video.extend_from_slice(&song[..15_680]);
        video.extend(recording(71, 3));
        video.extend_from_slice(&song[15_680..]);
        let found = map(&song, &video).unwrap();
        assert!(found.is_confident(), "{found:?}");
        assert_eq!(found.stretches.len(), 2, "{found:?}");
        assert!((found.stretches[0].song_end - 15_680.0 * ONSET_SECONDS).abs() < 0.3, "{found:?}");
        assert!((at(&found, 10.0).unwrap() - 57.0).abs() < 0.03);
        assert!((at(&found, 200.0).unwrap() - 318.0).abs() < 0.03);
    }

    /// "Live Your Life": the video leaves passages out, and ends on a scene.
    #[test]
    fn passages_left_out_are_not_held_against_the_video() {
        let song = recording(240, 4);
        let mut video = song[..6_000].to_vec();
        video.extend_from_slice(&song[7_200..16_000]);
        video.extend(recording(60, 5));
        let found = map(&song, &video).unwrap();
        assert!(found.is_confident(), "{found:?}");
        assert!((at(&found, 100.0).unwrap() - 88.0).abs() < 0.03, "{found:?}");
        assert!((found.stretches.last().unwrap().song_end - 160.0).abs() < 2.0, "{found:?}");
        assert_eq!(at(&found, 200.0), None, "the end is another scene: {found:?}");
    }

    #[test]
    fn a_short_difference_at_either_end_is_played_through() {
        let song = recording(180, 6);
        let mut video = recording(5, 7);
        video.extend_from_slice(&song[500..17_200]);
        video.extend(recording(20, 8));
        let found = map(&song, &video).unwrap();
        assert!(found.is_confident(), "{found:?}");
        assert_eq!(found.stretches.len(), 1, "{found:?}");
        assert_eq!((found.stretches[0].song_start, found.stretches[0].song_end), (0.0, 18_000.0 * ONSET_SECONDS));
    }

    /// Another master or a lossy upload changes the levels, not the moments.
    #[test]
    fn another_master_is_the_same_recording() {
        let song = recording(180, 9);
        let noise = recording(181, 10);
        let video: Vec<f32> = song.iter().zip(&noise).map(|(s, n)| s.powf(0.8) + 0.12 * n).collect();
        assert!(map(&song, &video).unwrap().is_confident());
    }

    /// Live takes over the record, karaoke and instrumentals share the music
    /// bar for bar, and are refused all the same.
    #[test]
    fn the_same_music_with_another_voice_is_refused() {
        let music = recording(200, 11);
        let song = sung_over(&music, 12, 1.0);
        for (video, name) in [(music.clone(), "instrumental"), (sung_over(&music, 13, 1.0), "live")] {
            let found = map(&song, &video);
            assert!(found.as_ref().map_or(true, |m| !m.is_confident()), "{name}: {found:?}");
        }
    }

    #[test]
    fn other_songs_and_short_quotes_are_refused() {
        let song = recording(200, 14);
        assert!(map(&song, &recording(220, 15)).map_or(true, |m| !m.is_confident()));
        let mut video = recording(100, 16);
        video.extend_from_slice(&song[4_000..9_000]);
        video.extend(recording(100, 17));
        assert!(map(&song, &video).map_or(true, |m| !m.is_confident()), "50 s of 200 are not the song");
        assert!(map(&song, &vec![0.0; 20_000]).map_or(true, |m| !m.is_confident()));
        assert!(map(&vec![0.0; 20_000], &song).map_or(true, |m| !m.is_confident()));
    }
}
