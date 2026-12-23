package com.music.bitchord.data.innertube

/**
 * Reads the few words on a YouTube Music page that carry meaning only as text:
 * "Song", "1.9M views", "2021年".
 *
 * Pages arrive in the listener's language, and YouTube states most things
 * structurally (page types, links, video types). These are for the rest. Every
 * word here was read off YouTube's own answers in that language.
 */
object PageWords {

    /** The languages below. Pages are asked for in English for any other. */
    private val LANGUAGES = setOf(
        "en", "de", "es", "fr", "he", "hi", "id", "it", "ja", "ko", "fa", "sv", "pl",
        "pt", "ru", "th", "tr", "vi", "zh-CN", "zh-TW", "zh-HK",
    )

    fun supports(hl: String): Boolean = hl in LANGUAGES

    private val KINDS: Map<String, String> = buildMap {
        fun kind(name: String, vararg words: String) = words.forEach { put(clean(it), name) }
        kind(
            "song", "song", "titel", "canción", "titre", "chanson", "שיר", "गाना", "lagu", "brano",
            "曲", "노래", "ترانه", "låt", "utwór", "música", "композиция", "трек", "เพลง", "şarkı",
            "bài hát", "歌曲",
        )
        kind(
            "video", "video", "vídeo", "vidéo", "סרטון", "वीडियो", "動画", "동영상", "ویدیو", "film",
            "видео", "วิดีโอ", "视频", "影片",
        )
        kind(
            "album", "album", "álbum", "אלבום", "एल्बम", "アルバム", "앨범", "آلبوم", "альбом",
            "อัลบั้ม", "albüm", "đĩa nhạc", "专辑", "專輯",
        )
        kind(
            "single", "single", "sencillo", "סינגל", "सिंगल", "singolo", "シングル", "싱글",
            "تک آهنگ", "تک‌آهنگ", "singel", "singiel", "сингл", "ซิงเกิล", "đĩa đơn", "单曲", "單曲",
        )
        kind("ep", "ep", "ईपी", "minialbum", "đĩa mở rộng", "迷你专辑", "迷你專輯")
        kind(
            "artist", "artist", "künstler", "artista", "artiste", "אומן/ית", "कलाकार", "artis",
            "アーティスト", "아티스트", "هنرمند", "wykonawca", "исполнитель", "ศิลปิน", "sanatçı",
            "nghệ sĩ", "音乐人", "藝人", "歌手",
        )
        kind(
            "playlist", "playlist", "chart", "lista de reproducción", "פלייליסט", "प्लेलिस्ट",
            "classifica", "プレイリスト", "재생목록", "فهرست پخش", "spellista", "playlista", "плейлист",
            "เพลย์ลิสต์", "ชาร์ต", "oynatma listesi", "liste", "danh sách phát", "播放列表", "播放清單",
            "排行榜",
        )
        kind("podcast", "podcast", "pódcast", "פודקאסט", "पॉडकास्ट", "ポッドキャスト", "팟캐스트", "پادکست", "podd", "подкаст", "พอดแคสต์", "播客")
        kind(
            "episode", "episode", "folge", "episodio", "épisode", "פרק", "एपिसोड", "puntata",
            "エピソード", "에피소드", "قسمت", "avsnitt", "odcinek", "episódio", "выпуск", "ตอน", "bölüm",
            "tập podcast", "分集", "單集",
        )
        kind(
            "profile", "profile", "profil", "perfil", "פרופיל", "प्रोफ़ाइल", "profilo", "プロフィール",
            "프로필", "نمایه", "профиль", "โปรไฟล์", "hồ sơ", "个人资料", "個人資料", "個人檔案",
        )
    }

    /**
     * What a subtitle segment says its row is, in English lower case ("song",
     * "album", …), or null when it is not one of those words.
     *
     * YouTube puts this word first, so callers should ask only about the first
     * segment: an artist may well be called "Film".
     */
    fun kind(segment: String): String? = KINDS[clean(segment)]

    fun isRelease(segment: String): Boolean = kind(segment).let { it == "album" || it == "single" || it == "ep" }

    /** "2021", "2021年" or "2021년". */
    fun isYear(segment: String): Boolean = YEAR.matches(clean(segment))

    /** A count or a length rather than a name: "1.9M views", "37億回視聴", "3 minutes, 32 seconds". */
    fun isTally(segment: String): Boolean {
        val text = clean(segment)
        if (text == "שיר אחד") return true
        if (text.none { it.isDigit() }) return false
        return COUNT.matches(text) || SHORT_COUNT.matches(text) || LABELLED_COUNT.matches(text) || LENGTH.matches(text)
    }

    /** Whether a title or subtitle is about videos. */
    fun mentionsVideo(text: String): Boolean = VIDEO.containsMatchIn(clean(text))

    /** Whether a header segment is a playlist's privacy rather than its author. */
    fun isPrivacy(segment: String): Boolean = clean(segment) in PRIVACY

    /**
     * Drops the invisible marks and odd spaces YouTube wraps numbers in, so
     * that Hebrew, Persian and Hindi text compares equal to what is typed here.
     */
    private fun clean(text: String): String = buildString(text.length) {
        text.forEach { c ->
            when (c) {
                '\u200B', '\u200C', '\u200D', '\u200E', '\u200F', '\uFEFF',
                in '\u202A'..'\u202E', in '\u2066'..'\u2069' -> Unit
                '\u00A0', '\u202F', '\u2009' -> append(' ')
                else -> append(c)
            }
        }
    }.trim().lowercase()

    private val YEAR = Regex("""\d{4}\s*[年년]?""")

    /** "1,9 mio. aufrufe", "3766 m de visualizaciones", "2 m x ditonton". */
    private val COUNT = Regex(
        """\d[\d.,\s]*(?:[\p{L}\p{M}]{1,10}[.॰]?\s*)?(?:(?:de|di|x)\s+)?["“«]?(?:""" + listOf(
            "plays?", "views?", "likes?", "songs?", "tracks?", "subscribers?", "episodes?", "monthly", "listeners?",
            "aufruf", "wiedergabe", "titel", "abonnent", "zuschauer", "folgen",
            "visualizaci", "reproducci", "suscriptor", "usuario", "canci", "pistas?", "me gusta", "episodi",
            "vues?", "lectures?", "abonné", "auditeur", "titres?", "j['’]aime", "épisode",
            "הפעלות", "צפיות", "מנויים", "שירים", "טראקים", "לייקים", "פרקים",
            "व्यू", "बार चलाया", "सदस्य", "गाना", "गाने", "ट्रैक", "पसंद", "दर्शक", "एपिसोड",
            "ditonton", "pemutaran", "lagu", "audiens", "suka",
            "visualizzazion", "riproduzion", "iscritt", "ascoltator", "bran[oi]", "tracc", "mi piace", "puntat",
            "回視聴", "回再生", "トラック", "エピソード",
            "회 재생",
            "بار پخش", "بازدید", "ترانه", "مشترک", "مخاطب", "قطعه", "پسندیدن", "قسمت",
            "uppspelning", "visning", "prenumerant", "lyssnare", "låt", "spår", "gilla", "avsnitt",
            "odtworze", "wyświetle", "subskryb", "odbiorc", "utw[oó]r", "pozycj", "polubie", "odcin",
            "visualiza", "inscrit", "ouvinte", "música", "itens", "item", "marcaç", "faixa", "episódio",
            "прослушив", "просмотр", "подписчик", "слушател", "трек", "композиц", "выпуск",
            "เพลง", "แทร็ก", "ตอน",
            "abone", "dinlenme", "görüntüleme", "şarkı", "parça", "beğeni", "bölüm",
            "lượt", "người đăng ký", "khán thính", "bài hát", "bản nhạc", "tập",
            "位?订阅者", "次观看", "次播放", "人赞", "位每月觀眾", "位訂閱者", "人表示喜歡", "個喜歡",
        ).joinToString("|") + """)[\p{L}\p{M}]*(?:[\s/"”»-].{0,24})?""",
    )

    /** Counts whose unit is one character, which must therefore end the text: "22곡", "50 集". */
    private val SHORT_COUNT = Regex("""\d[\d.,\s]*[万億亿萬천만억]?\s*(?:曲|件|人|곡|개|명|集|首(?:歌曲?|曲目)?)""")

    /** Counts that name the unit first: "조회수 37억회", "播放次數：1.5億", "tocou 2 mi vezes". */
    private val LABELLED_COUNT = Regex(
        """(?:""" + listOf(
            "קהל של", "tocou", "再生回数", "チャンネル登録者数", "月間視聴者数", "高評価", "구독자", "월간 시청자",
            "조회수", "좋아요", "트랙", "การดู", "เล่น", "ผู้ติดตาม", "มีผู้ชมรายเดือน", "ชอบ", "aylık kitle",
            "播放次数", "观看次数", "每月听众", "播放次數", "觀看次數", "收看次數", "每月", "हर महीने",
            "отметок \"нравится\"",
        ).joinToString("|") + """)[\s:：]*\d.{0,24}""",
    )

    /** Written apart from the number, unlike the ones below: "25hours" is a band. */
    private const val SPACED_TIME =
        """(?:hours?|minutes?|seconds?|min|sec|stunden?|minuten?|sekunden?|horas?|minutos?|segundos?|""" +
            """heures?|secondes?|שעות|שעה|דקות|דקה|שניות|घंटे|घंटा|मिनट|सेकंड|jam|menit|detik|ore|ora|""" +
            """minut[io]|second[io]|ساعت|دقیقه|ثانیه|timm(?:ar|e)|minuter|sekunder|""" +
            """godzin[ay]?|minut[ay]?|sekund[ay]?|час(?:а|ов)?|минут[аы]?|секунд[аы]?|""" +
            """saat|dakika|saniye|tiếng|giờ|phút|giây)"""
    private const val TIME =
        """(?:\s+$SPACED_TIME|\s*(?:時間|分|秒|시간|분|초|小时|分钟|秒钟|小時|分鐘|ชั่วโมง|นาที|วินาที))"""

    /** Must run to the end: "5 Seconds of Summer" is a band. */
    private val LENGTH = Regex("""\d+$TIME(?:[\s,]*(?:[\p{L}\p{M}]{1,3}\s+)?\d+$TIME)*""")

    private val VIDEO = Regex(
        """(?<![\p{L}\p{M}])(?:v[ií]d[eé]o(?:s|r|lar[ıi]?)?|teledysk\p{L}*|видео(?:клип\p{L}*)?)(?![\p{L}\p{M}])|""" +
            """동영상|뮤직비디오|動画|ミュージックビデオ|视频|視頻|影片|वीडियो|סרטונ|סרטון|ویدیو|วิดีโอ""",
    )

    private val PRIVACY = setOf(
        "private", "unlisted", "public", "privat", "nicht gelistet", "öffentlich", "privada", "no listada",
        "oculta", "pública", "privée", "non répertoriée", "publique", "פרטי", "לא רשום", "ציבורי", "निजी",
        "सबके लिए मौजूद नहीं", "सार्वजनिक", "pribadi", "tidak publik", "publik", "privata", "non in elenco",
        "pubblica", "非公開", "限定公開", "公開", "비공개", "일부 공개", "공개", "خصوصی", "فهرست‌نشده", "عمومی",
        "olistad", "offentlig", "prywatna", "niepubliczna", "publiczna", "não listada", "ограниченный доступ",
        "доступ по ссылке", "открытый доступ", "ส่วนตัว", "ไม่เป็นสาธารณะ", "สาธารณะ", "gizli", "liste dışı",
        "herkese açık", "riêng tư", "không công khai", "công khai", "私享", "不公开列出", "公开", "私人", "不公開",
    ).mapTo(HashSet()) { clean(it) }
}
