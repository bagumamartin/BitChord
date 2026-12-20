//! Metadata reads and download tag writing via lofty (spec §4) — used by
//! LocalMusicView's scanner, the Now Playing artwork fallback, and downloads.

use std::borrow::Cow;

use lofty::config::WriteOptions;
use lofty::id3::v2::Id3v2Tag;
use lofty::mp4::{Atom, AtomData, AtomIdent, Ilst};
use lofty::ogg::tag::VorbisComments;
use lofty::picture::{MimeType, Picture, PictureType};
use lofty::prelude::*;
use lofty::probe::Probe;
use lofty::tag::{Tag, TagType};

use crate::TrackMetadata;

pub fn read_track_metadata(path: &str) -> Option<TrackMetadata> {
    read_track_metadata_impl(path, true)
}

pub fn read_track_metadata_summary(path: &str) -> Option<TrackMetadata> {
    read_track_metadata_impl(path, false)
}

fn read_track_metadata_impl(path: &str, include_artwork: bool) -> Option<TrackMetadata> {
    if std::path::Path::new(path).extension().and_then(|e| e.to_str())
        .is_some_and(|ext| ext.eq_ignore_ascii_case("dsf") || ext.eq_ignore_ascii_case("dff"))
    {
        let info = crate::decode::dsd::probe(path)?;
        let tag = info.metadata_range.and_then(|(offset, len)| {
            use std::io::{Cursor, Read, Seek, SeekFrom};
            if !(10..=16 * 1024 * 1024).contains(&len) { return None; }
            let mut file = std::fs::File::open(path).ok()?;
            file.seek(SeekFrom::Start(offset)).ok()?;
            let mut data = vec![0; len as usize];
            file.read_exact(&mut data).ok()?;
            if !data.starts_with(b"ID3") { return None; }
            // Read only the ID3 envelope. Duration comes from the DSD stream.
            let tags = Probe::with_file_type(Cursor::new(data), lofty::file::FileType::Mpeg)
                .options(lofty::config::ParseOptions::new().read_properties(false).read_cover_art(include_artwork))
                .read().ok()?;
            tags.first_tag().cloned()
        });
        return Some(track_metadata(tag.as_ref(), info.duration_seconds, include_artwork));
    }
    let tagged = Probe::open(path).ok()?.read().ok()?;
    let tag = tagged.primary_tag().or_else(|| tagged.first_tag());
    Some(track_metadata(tag, tagged.properties().duration().as_secs_f64(), include_artwork))
}

fn track_metadata(tag: Option<&Tag>, duration: f64, include_artwork: bool) -> TrackMetadata {
    let text = |f: fn(&Tag) -> Option<Cow<'_, str>>| -> String {
        tag.and_then(f).map(|s| s.into_owned()).unwrap_or_default()
    };

    let artwork = tag.filter(|_| include_artwork)
        .map(|t| {
            t.pictures()
                .first()
                .map(|picture| picture.data().to_vec())
                .unwrap_or_default()
        })
        .unwrap_or_default();

    // "3" and "3/12" both mean the third track; a non-numeric or absent tag
    // is the same as none.
    let track_number = parse_track_number(tag.and_then(|t| t.get_string(ItemKey::TrackNumber)));

    TrackMetadata {
        title: text(Tag::title),
        artist: text(Tag::artist),
        album: text(Tag::album),
        duration_seconds: duration,
        artwork,
        track_number,
    }
}

fn parse_track_number(value: Option<&str>) -> u32 {
    value
        .and_then(|value| value.split('/').next())
        .and_then(|value| value.trim().parse::<u32>().ok())
        .unwrap_or(0)
}

pub const WORD_LYRICS_FIELD: &str = "BITCHORD_LYRICS";
const WORD_LYRICS_MEAN: &str = "com.music.bitchord";

/// Write ID3/Vorbis/MP4 tags onto a downloaded file (spec §4).
pub fn write_track_tags(
    path: &str,
    title: &str,
    artist: &str,
    album: &str,
    artwork: &[u8],
) -> bool {
    write_track_tags_with_lyrics(path, title, artist, album, artwork, None, None)
}

/// Write the ordinary track fields and both lyric representations in one save.
///
/// `plain_lyrics` is the portable text/LRC form. `synced_lyrics` is the
/// enhanced A2 form with word timings, stored under `BITCHORD_LYRICS` so other
/// players never have to display its angle-bracket stamps. Empty or absent
/// values leave any existing lyric field untouched; a missing lyric lookup must
/// not erase metadata already present in a downloaded file.
pub fn write_track_tags_with_lyrics(
    path: &str,
    title: &str,
    artist: &str,
    album: &str,
    artwork: &[u8],
    plain_lyrics: Option<&str>,
    synced_lyrics: Option<&str>,
) -> bool {
    let mut tagged = match Probe::open(path).and_then(|p| p.read()) {
        Ok(t) => t,
        Err(e) => {
            log::warn!("tag write: open {path}: {e}");
            return false;
        }
    };
    let tag = if let Some(existing) = tagged.primary_tag_mut() {
        existing
    } else {
        let tag_type = tagged.primary_tag_type();
        tagged.insert_tag(Tag::new(tag_type));
        match tagged.primary_tag_mut() {
            Some(t) => t,
            None => return false,
        }
    };
    tag.set_title(title.to_string());
    tag.set_artist(artist.to_string());
    if !album.is_empty() {
        tag.set_album(album.to_string());
    }
    if !artwork.is_empty() {
        let mime = if artwork.len() >= 3 && artwork[0] == 0xFF && artwork[1] == 0xD8 {
            MimeType::Jpeg
        } else {
            MimeType::Png
        };
        let picture = Picture::unchecked(artwork.to_vec())
            .pic_type(PictureType::CoverFront)
            .mime_type(mime)
            .build();
        tag.remove_picture_type(PictureType::CoverFront);
        tag.push_picture(picture);
    }
    if let Some(lyrics) = non_empty(plain_lyrics) {
        // ID3v2 has no generic ItemKey::Lyrics mapping; USLT is its portable
        // lyrics frame and can carry LRC text just like the other containers.
        let key = if tag.tag_type() == TagType::Id3v2 {
            ItemKey::UnsyncLyrics
        } else {
            ItemKey::Lyrics
        };
        if !tag.insert_text(key, lyrics.to_owned()) {
            log::warn!(
                "tag write: {:?} has no portable lyrics field",
                tag.tag_type()
            );
        }
    }
    if let Some(lyrics) = non_empty(synced_lyrics) {
        if !write_synced_lyrics(tag, lyrics) {
            log::warn!(
                "tag write: {:?} has no BitChord lyrics field",
                tag.tag_type()
            );
        }
    }
    match tagged.save_to_path(path, WriteOptions::default()) {
        Ok(()) => true,
        Err(e) => {
            log::warn!("tag write: save {path}: {e}");
            false
        }
    }
}

fn non_empty(value: Option<&str>) -> Option<&str> {
    value.filter(|value| !value.trim().is_empty())
}

/// Add the app-specific word-timed field through the concrete tag format.
/// Converting back to `Tag` retains Lofty's format-specific companion items;
/// Lofty 0.26 is required for the VorbisComments preservation fix.
fn write_synced_lyrics(tag: &mut Tag, lyrics: &str) -> bool {
    let tag_type = tag.tag_type();
    let owned = std::mem::replace(tag, Tag::new(tag_type));
    match tag_type {
        TagType::Mp4Ilst => {
            let mut ilst = Ilst::from(owned);
            ilst.replace_atom(Atom::new(
                AtomIdent::Freeform {
                    mean: Cow::Borrowed(WORD_LYRICS_MEAN),
                    name: Cow::Borrowed(WORD_LYRICS_FIELD),
                },
                AtomData::UTF8(lyrics.to_owned()),
            ));
            *tag = Tag::from(ilst);
            true
        }
        TagType::VorbisComments => {
            let mut comments = VorbisComments::from(owned);
            comments.insert(WORD_LYRICS_FIELD.to_owned(), lyrics.to_owned());
            *tag = Tag::from(comments);
            true
        }
        TagType::Id3v2 => {
            let mut id3 = Id3v2Tag::from(owned);
            let _ = id3.insert_user_text(WORD_LYRICS_FIELD.to_owned(), lyrics.to_owned());
            *tag = Tag::from(id3);
            true
        }
        _ => {
            *tag = owned;
            false
        }
    }
}

/// Quick directory scan: returns paths of files with audio-ish extensions.
/// Deep format probing happens on load; this keeps folder scans instant.
pub fn looks_like_audio(path: &std::path::Path) -> bool {
    matches!(
        path.extension()
            .and_then(|e| e.to_str())
            .map(|e| e.to_ascii_lowercase())
            .as_deref(),
        Some(
            "mp3" | "dsf" | "dff"
                | "flac"
                | "m4a"
                | "mp4"
                | "aac"
                | "ogg"
                | "opus"
                | "wav"
                | "aiff"
                | "aif"
                | "wma"
                | "webm"
        )
    )
}

/// ReplayGain is a gain referenced to the ReplayGain calibration, not a LUFS
/// measurement. YouTube's relative loudness never enters this tag path.
#[derive(Default, Debug, Clone)]
pub struct ReplayGain {
    pub track_db: Option<f64>,
    pub album_db: Option<f64>,
    pub track_peak: Option<f64>,
    pub album_peak: Option<f64>,
}
pub fn read_replay_gain(path: &str) -> ReplayGain {
    let Some(tagged) = Probe::open(path).ok().and_then(|p| p.read().ok()) else {
        return ReplayGain::default();
    };
    let Some(tag) = tagged.primary_tag().or_else(|| tagged.first_tag()) else {
        return ReplayGain::default();
    };
    let value = |key| {
        tag.get_string(key)
            .and_then(|v| v.trim().trim_end_matches("dB").trim().parse::<f64>().ok())
            .filter(|v| v.is_finite())
    };
    ReplayGain {
        track_db: value(lofty::tag::ItemKey::ReplayGainTrackGain),
        album_db: value(lofty::tag::ItemKey::ReplayGainAlbumGain),
        track_peak: value(lofty::tag::ItemKey::ReplayGainTrackPeak),
        album_peak: value(lofty::tag::ItemKey::ReplayGainAlbumPeak),
    }
}
impl ReplayGain {
    pub fn gain_db(&self, mode: crate::LoudnessMode) -> Option<f64> {
        let (db, peak) = match mode {
            crate::LoudnessMode::Off => return None,
            crate::LoudnessMode::Track => (self.track_db, self.track_peak),
            crate::LoudnessMode::Album => (
                self.album_db.or(self.track_db),
                self.album_peak.or(self.track_peak),
            ),
        };
        let mut db = db?.clamp(-15.0, 15.0);
        if let Some(peak) = peak.filter(|p| *p > 0.0) {
            db = db.min(-0.5 - 20.0 * peak.log10());
        }
        Some(db)
    }
}

#[cfg(test)]
mod track_number_tests {
    use super::*;

    #[test]
    fn summary_preserves_metadata_without_returning_cover_bytes() {
        let source = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/seek-tone.m4a");
        let path = std::env::temp_dir().join(format!("bitchord-summary-{}.m4a", std::process::id()));
        std::fs::copy(source, &path).unwrap();
        let cover = [0xff, 0xd8, 0xff, 0xe0, 0x01, 0x02];
        assert!(write_track_tags(path.to_str().unwrap(), "Cover test", "Artist", "Album", &cover));
        let full = read_track_metadata(path.to_str().unwrap()).unwrap();
        let summary = read_track_metadata_summary(path.to_str().unwrap()).unwrap();
        assert_eq!(full.artwork, cover);
        assert!(summary.artwork.is_empty());
        assert_eq!(summary.title, full.title);
        assert_eq!(summary.artist, full.artist);
        assert_eq!(summary.album, full.album);
        assert_eq!(summary.duration_seconds, full.duration_seconds);
        assert_eq!(summary.track_number, full.track_number);
        std::fs::remove_file(path).unwrap();
    }

    /// The scanner's album order is the tag's track number, not the filename.
    #[test]
    fn a_tagged_track_number_reads_back() {
        let mut source = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        source.push("tests/fixtures/seek-tone.m4a");
        let dir = std::env::temp_dir().join("bitchord-track-number-test");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("numbered.m4a");
        std::fs::copy(&source, &path).unwrap();

        let mut tagged = Probe::open(&path).and_then(|p| p.read()).unwrap();
        if tagged.primary_tag().is_none() {
            let tag_type = tagged.primary_tag_type();
            tagged.insert_tag(Tag::new(tag_type));
        }
        tagged.primary_tag_mut().unwrap().insert_text(ItemKey::TrackNumber, "3".to_owned());
        tagged.save_to_path(&path, WriteOptions::default()).unwrap();
        let meta = read_track_metadata(path.to_str().unwrap()).unwrap();
        assert_eq!(meta.track_number, 3);
        std::fs::remove_file(&path).ok();
    }

    #[test]
    fn a_fraction_tag_reads_its_number_part() {
        assert_eq!(parse_track_number(Some("7/12")), 7);
        assert_eq!(parse_track_number(Some(" 7 / 12")), 7);
        assert_eq!(parse_track_number(Some("unknown")), 0);
    }

    #[test]
    fn an_untagged_file_reports_zero() {
        let mut source = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        source.push("tests/fixtures/seek-tone.m4a");
        let dir = std::env::temp_dir().join("bitchord-track-number-test");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("bare.m4a");
        std::fs::copy(&source, &path).unwrap();

        let meta = read_track_metadata(path.to_str().unwrap()).unwrap();
        assert_eq!(meta.track_number, 0);
        std::fs::remove_file(&path).ok();
    }
}

#[cfg(test)]
mod lyric_tag_tests {
    use super::*;

    fn fixture(name: &str) -> std::path::PathBuf {
        let source =
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/seek-tone.m4a");
        let path =
            std::env::temp_dir().join(format!("bitchord-lyrics-{name}-{}.m4a", std::process::id()));
        std::fs::copy(source, &path).unwrap();
        path
    }

    fn word_lyrics(tag: &Tag) -> Option<String> {
        let ilst = Ilst::from(tag.clone());
        let ident = AtomIdent::Freeform {
            mean: Cow::Borrowed(WORD_LYRICS_MEAN),
            name: Cow::Borrowed(WORD_LYRICS_FIELD),
        };
        let result = ilst.get(&ident)?.data().find_map(|data| match data {
            AtomData::UTF8(value) | AtomData::UTF16(value) => Some(value.clone()),
            _ => None,
        });
        result
    }

    #[test]
    fn portable_and_word_timed_lyrics_survive_later_tag_writes() {
        let path = fixture("roundtrip");
        let plain = "[00:01.00]First line";
        let enhanced = "[00:01.00]<00:01.00>First <00:01.50>line<00:02.00>";
        assert!(write_track_tags_with_lyrics(
            path.to_str().unwrap(),
            "Lyric test",
            "Artist",
            "Album",
            &[],
            Some(plain),
            Some(enhanced),
        ));

        let tagged = Probe::open(&path).and_then(|p| p.read()).unwrap();
        let tag = tagged.primary_tag().unwrap();
        assert_eq!(tag.get_string(ItemKey::Lyrics), Some(plain));
        assert_eq!(word_lyrics(tag).as_deref(), Some(enhanced));

        // The compatibility entry point supplies no lyric values. It must not
        // erase either field when it updates the ordinary metadata.
        assert!(write_track_tags(
            path.to_str().unwrap(),
            "Updated title",
            "Artist",
            "Album",
            &[],
        ));
        let tagged = Probe::open(&path).and_then(|p| p.read()).unwrap();
        let tag = tagged.primary_tag().unwrap();
        assert_eq!(tag.get_string(ItemKey::Lyrics), Some(plain));
        assert_eq!(word_lyrics(tag).as_deref(), Some(enhanced));
        std::fs::remove_file(path).ok();
    }
}

#[cfg(test)]
mod loudness_tests {
    use super::*;
    use crate::{LoudnessMeasurement, LoudnessMode};
    #[test]
    fn album_gain_falls_back_to_track_and_respects_peak() {
        let tags = ReplayGain {
            track_db: Some(6.0),
            track_peak: Some(0.5),
            ..Default::default()
        };
        assert_eq!(tags.gain_db(LoudnessMode::Off), None);
        let track = tags.gain_db(LoudnessMode::Track).unwrap();
        assert!((track - 5.520599913).abs() < 1e-6);
        assert_eq!(tags.gain_db(LoudnessMode::Album), Some(track));
        let album = ReplayGain {
            album_db: Some(-3.0),
            album_peak: Some(1.0),
            ..tags
        };
        assert_eq!(album.gain_db(LoudnessMode::Album), Some(-3.0));
    }
    #[test]
    fn measured_lufs_and_relative_loudness_have_distinct_gain_semantics() {
        let measurement = LoudnessMeasurement {
            track_lufs: -20.0,
            album_lufs: Some(-16.0),
            true_peak_dbtp: Some(-8.0),
        };
        assert_eq!(measurement.gain_db(LoudnessMode::Track), Some(6.0));
        assert_eq!(measurement.gain_db(LoudnessMode::Album), Some(2.0));
        assert_eq!(measurement.gain_db(LoudnessMode::Off), None);
        assert_eq!(
            crate::mixer::loudness_gain(Some(-20.0), true, false),
            (1.0, Some(0.0))
        );
    }
}
