package com.music.bitchord.data.innertube

import com.music.bitchord.data.model.SearchResult
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The words below are copied from YouTube Music's answers in each language. */
class PageWordsTest {

    @Test fun countsAndLengthsAreNotNames() {
        val missed = listOf(
            "2B plays", "122M plays", "137M views", "502M monthly audience", "490K views", "1 song",
            "3 minutes, 32 seconds", "82\u00A0Mio.\u00A0Wiedergaben", "1,1\u00A0Mrd.\u00A0Wiedergaben",
            "357.832 Aufrufe", "58\u00A0Mio. Aufrufe", "502\u00A0Mio.\u00A0Zuschauer/Monat", "1\u00A0Songs",
            "3 Minuten, 32 Sekunden", "939\u00A0M reproducciones", "14\u00A0M de visualizaciones",
            "357\u00A0K visualizaciones", "502\u00A0M usuarios mensuales", "181 suscriptores", "1 canción",
            "3 minutos y 32 segundos", "3 canciones", "82\u00A0M\u00A0lectures", "1,1\u00A0Md\u00A0lectures",
            "784\u00A0M de vues", "357\u00A0k\u00A0vues", "502\u00A0M\u00A0auditeurs/mois", "16\u00A0abonnés",
            "1\u00A0titre", "3 minutes et 32\u00A0secondes", "\u202B82M\u200F\u202C הפעלות",
            "\u202B1.1B\u200F\u202C הפעלות", "\u202B137M\u200F\u202C צפיות", "\u202B3.2K\u200F\u202C צפיות",
            "קהל של \u202B502M\u200F\u202C צופים בחודש", "\u200F\u202B16\u202C\u200F \u200Fמנויים\u200F",
            "3 דקות, 32 שניות", "2 שירים", "2\u00A0अ॰ बार चलाया गया", "26\u00A0क॰ बार चलाया गया",
            "85\u00A0क॰ व्यू", "हर महीने 50.2\u00A0क॰ दर्शक", "181 सदस्य", "19\u00A0लाख व्यू",
            "5\u00A0हज़ार व्यू", "1 गाना", "3 मिनट और 32 सेकंड", "939\u00A0jt pemutaran", "2\u00A0M pemutaran",
            "1,5\u00A0jt x ditonton", "502\u00A0jt audiens bulanan", "533\u00A0rb x ditonton", "1 lagu",
            "3 menit, 32 detik", "82\u00A0Mln riproduzioni", "2,9\u00A0Mln di visualizzazioni",
            "981K visualizzazioni", "502\u00A0Mln ascoltatori mensili", "4,5\u00A0Mld riproduzioni", "1 brano",
            "3 minuti e 32 secondi", "2 brani", "再生回数 20億 回", "再生回数 8237万 回", "3260回視聴", "5.1万回視聴",
            "月間視聴者数: 5.02億 人", "月間視聴者数: 8460万 人", "チャンネル登録者数 181人", "1 曲", "3 分 32 秒", "13억회 재생", "8625만회 재생",
            "조회수 35만회", "조회수 1.3억회", "조회수 2.9천회", "월간 시청자 5.02억명", "월간 시청자 8460만명", "구독자 5명", "1곡", "3분 32초",
            "1시간 41분", "82\u00A0میلیون بار پخش", "1.9\u00A0میلیارد بار پخش", "\u200F11\u00A0میلیون بازدید",
            "\u200F3.2\u00A0هزار بازدید", "\u202B502\u00A0میلیون مخاطب ماهانه", "16 مشترک", "\u202B1 ترانه",
            "3 دقیقه و 32 ثانیه", "82\u00A0mn uppspelningar", "1,1\u00A0md uppspelningar",
            "2,9\u00A0mn visningar", "3\u00A0260 visningar", "502\u00A0mn lyssnare per månad", "1 låt",
            "3 minuter, 32 sekunder", "82\u00A0mln\u00A0odtworzeń", "1,3\u00A0mld\u00A0odtworzeń",
            "2,9\u00A0mln wyświetleń", "3,2\u00A0tys. wyświetleń", "502\u00A0mln\u00A0odbiorców miesięcznie",
            "16\u00A0subskrybentów", "1\u00A0utwór", "3 minuty i 32 sekundy", "5 minut i 13 sekund",
            "Tocou 50\u00A0mi vezes", "2,9\u00A0mi de visualizações", "3,2\u00A0mil visualizações",
            "502\u00A0mi ouvintes mensais", "16 inscritos", "Tocou 4,5\u00A0bi vezes", "1 música",
            "3 minutos e 32 segundos", "3 músicas", "939\u00A0млн прослушиваний", "1,9\u00A0млрд прослушиваний",
            "1,5\u00A0млн просмотров", "357\u00A0тыс. просмотров", "502\u00A0млн слушателей в месяц", "1 трек",
            "2 минуты 59 секунд", "23\u00A0трека", "1 час 20 минут", "เล่น 939 ล้าน ครั้ง",
            "เล่น 1.9 พันล้าน ครั้ง", "การดู 118 ล้าน ครั้ง", "การดู 3.2 พัน ครั้ง",
            "มีผู้ชมรายเดือน 502 ล้าน คน", "การดู 5.3 แสน ครั้ง", "1 เพลง", "3 นาที และ 32 วินาที",
            "939\u00A0Mn dinlenme", "3,2\u00A0B görüntüleme", "5,3\u00A0Mn görüntüleme",
            "Aylık kitle: 502\u00A0Mn", "4,5\u00A0Mr dinlenme", "1 şarkı", "3 dakika 32 saniye",
            "939\u00A0Tr lượt phát", "1,1\u00A0T lượt phát", "1,5\u00A0T lượt xem", "618\u00A0Tr lượt xem",
            "502\u00A0Tr khán thính giả/tháng", "490\u00A0N lượt xem", "1 bài hát", "3 phút, 32 giây",
            "播放次数：2.6亿", "播放次数：1354万", "155万次观看", "1.7亿次观看", "每月听众：5.02亿", "每月听众：8460万", "5072次观看", "1 首歌曲",
            "3分钟32秒钟", "1小时41分钟", "播放次數：8237萬", "播放次數：11億", "觀看次數：1.3億次", "觀看次數：2488萬次", "觀看次數：2989次",
            "5.02億位每月觀眾", "5710萬位每月觀眾", "5位訂閱者", "播放次數：675", "22 首歌", "1 小時 41 分鐘", "49 分鐘", "82M 次播放",
            "2B 次播放", "收看次數：137M 次", "收看次數：2.9K 次", "每月 502M 位觀眾", "22 首歌曲", "5 分鐘 13 秒",
            "3,7\u00A0Mrd. Aufrufe", "14\u00A0Mio.Likes", "14\u00A0M Me gusta", "14\u00A0M\u00A0\"J'aime\"",
            "\u202B14M\u200F\u202C לייקים", "1.4\u00A0क॰ पसंद", "14\u00A0jt suka", "14\u00A0Mln Mi piace",
            "139 tracce", "高評価 1442万 件", "139 トラック", "좋아요 1442만개", "트랙 100개", "14\u00A0میلیون پسندیدن",
            "108 قطعه", "14\u00A0mn gilla-markeringar", "100 spår", "14\u00A0mln\u00A0polubień",
            "100\u00A0pozycji", "14\u00A0mi marcações \"Gostei\"", "100 itens",
            "Отметок \"Нравится\":\u00A014\u00A0млн", "7 часов 10 минут", "ชอบ 14 ล้าน คน", "100 แทร็ก",
            "7 ชั่วโมง และ 10 นาที", "14\u00A0Mn beğeni", "100 parça", "14\u00A0Tr lượt thích", "100 bản nhạc",
            "7 tiếng, 10 phút", "1442万 人赞", "139 首曲目", "1442萬 人表示喜歡", "50 集", "14M 個喜歡", "שיר אחד",
        ).filterNot(PageWords::isTally)
        assertTrue(missed.isEmpty(), "read as names: $missed")
    }

    @Test fun artistsWithNumbersAreNames() {
        val lost = listOf(
            "50 Cent", "21 Savage", "The 1975", "blink-182", "Maroon 5", "5 Seconds of Summer",
            "30 Seconds to Mars", "10cc", "10CM", "2Pac", "4 Non Blondes", "10,000 Maniacs", "25hours",
            "3 Doors Down", "U2", "UB40", "100 gecs", "1989 (Deluxe)", "Sum 41", "2AM", "9m88", "88rising",
            "3 Inches of Blood", "12 Stones", "7 Year Bitch", "四分衛", "24kGoldn", "1TYM", "2NE1", "10-FEET",
        ).filter { PageWords.isTally(it) || PageWords.kind(it) != null }
        assertTrue(lost.isEmpty(), "not read as names: $lost")
    }

    @Test fun kindsAreReadInEveryLanguage() {
        val words = mapOf(
            "song" to listOf("Song", "Titel", "Canción", "Titre", "שיר", "गाना", "Lagu", "Brano", "曲", "노래", "ترانه", "Låt", "Utwór", "Música", "Композиция", "เพลง", "Şarkı", "Bài hát", "歌曲"),
            "video" to listOf("Video", "Vídeo", "Vidéo", "סרטון", "वीडियो", "動画", "동영상", "ویدیو", "Film", "Видео", "วิดีโอ", "视频", "影片"),
            "album" to listOf("Album", "Álbum", "אלבום", "एल्\u200Dबम", "アルバム", "앨범", "آلبوم", "Альбом", "อัลบั้ม", "Albüm", "Đĩa nhạc", "专辑", "專輯"),
            "single" to listOf("Single", "סינגל", "सिंगल", "Singolo", "シングル", "싱글", "تک آهنگ", "Singel", "Singiel", "Сингл", "ซิงเกิล", "Đĩa đơn", "单曲", "單曲"),
            "artist" to listOf("Artist", "Künstler", "Artista", "Artiste", "אומן/ית", "कलाकार", "Artis", "アーティスト", "아티스트", "هنرمند", "Wykonawca", "Исполнитель", "ศิลปิน", "Sanatçı", "Nghệ sĩ", "音乐人", "藝人", "歌手"),
            "episode" to listOf("Episode", "Folge", "Episodio", "Épisode", "פרק", "एपिसोड", "Puntata", "エピソード", "에피소드", "قسمت", "Avsnitt", "Odcinek", "Episódio", "Выпуск", "ตอน", "Bölüm", "Tập podcast", "分集", "單集"),
        )
        words.forEach { (kind, spellings) -> spellings.forEach { assertEquals(kind, PageWords.kind(it), it) } }
        assertNull(PageWords.kind("Taylor Swift"))
    }

    @Test fun years() {
        assertTrue(listOf("2021", "2021年", "2021년").all(PageWords::isYear))
        assertFalse(PageWords.isYear("1989 (Deluxe)"))
    }

    @Test fun videoIsAWordNotAPartOfOne() {
        assertTrue(
            listOf("Music Videos", "Vidéos", "Vídeos", "Videolar", "Видео", "動画", "동영상", "סרטונים", "ویدیوها")
                .all(PageWords::mentionsVideo),
        )
        assertFalse(listOf("Videotape", "Видеоигры", "Film Scores", "Taylor Swift").any(PageWords::mentionsVideo))
    }

    /** Not every artist has a page to link to; then the text is all there is. */
    @Test fun rowsNameAnUnlinkedArtistInEveryLanguage() {
        listOf(
            listOf("de", "Titel", "Sven & Ich", "82\u00A0Mio.\u00A0Wiedergaben"),
            listOf("fr", "Titre", "50 Cent", "82\u00A0M\u00A0lectures"),
            listOf("ja", "曲", "ずっと真夜中でいいのに。", "37億回視聴"),
            listOf("ko", "노래", "10CM", "조회수 37억회"),
            listOf("he", "שיר", "עומר אדם", "\u202B82M\u200F\u202C הפעלות"),
            listOf("fa", "ترانه", "ابی", "\u200F11\u00A0میلیون بازدید"),
            listOf("pl", "Utwór", "Dawid Podsiadło", "82\u00A0mln\u00A0odtworzeń"),
            listOf("zh-TW", "歌曲", "五月天", "播放次數：11億"),
            listOf("th", "เพลง", "25hours", "เล่น 939 ล้าน ครั้ง"),
            listOf("en", "Song", "5 Seconds of Summer", "2B plays"),
        ).forEach { (language, kind, artist, plays) ->
            listOf("$kind • $artist • 3:32", "$artist • $plays • 3:32", "$kind • $plays • $artist").forEach { subtitle ->
                assertEquals(artist, creditOf(subtitle), "$language: $subtitle")
                assertEquals(artist, InnertubeParser.artistFromSubtitle(subtitle), "$language: $subtitle")
            }
            assertEquals("Unknown artist", creditOf("$kind • 3:32"), language)
        }
        // Also the Polish word for a video, but only where the kind is stated.
        assertEquals("Film", creditOf("Utwór • Film • 3:32"))
    }

    private fun creditOf(subtitle: String): String {
        fun text(value: String) =
            """{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"$value"}]}}}"""
        val page = Json.parseToJsonElement(
            """{"contents":[{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"abc"},""" +
                """"flexColumns":[${text("A title")},${text(subtitle)}]}}]}""",
        ).jsonObject
        return InnertubeParser.parseSearchPage(page, includeVideos = false)
            .filterIsInstance<SearchResult.Track>().single().song.artist
    }
}
