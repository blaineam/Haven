package com.blaineam.haven.core

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** Klipy link validation, API shape, response parsing and the docs/klipy-gifs.json contract. */
class KlipyLinkTest {
    private val ok = "https://static.klipy.com/ii/abc/def/hello_world-1.gif"

    private fun contract(): JSONObject {
        var d: File? = File(System.getProperty("user.dir")!!)
        while (d != null && !File(d, "docs/klipy-gifs.json").isFile) d = d.parentFile
        return JSONObject(File(d ?: error("cannot locate docs/klipy-gifs.json from ${System.getProperty("user.dir")}"), "docs/klipy-gifs.json").readText())
    }

    private fun strings(a: JSONArray) = (0 until a.length()).map { a.getString(it) }

    // ── valid ──

    @Test fun valid_links_parse() {
        assertEquals(KlipyLink.Link(ok, null, null), KlipyLink.parse(ok))
        for (h in listOf("static.klipy.com", "static1.klipy.com", "static2.klipy.com"))
            assertNotNull(KlipyLink.parse("https://$h/a/b.webp"))
        val l = KlipyLink.parse("$ok#w=498&h=280")!!
        assertEquals(ok, l.url); assertEquals(498, l.width); assertEquals(280, l.height)
        assertNotNull(KlipyLink.parse("$ok#w=1&h=4000"))
    }

    @Test fun surrounding_whitespace_is_ignored_but_the_url_is_the_whole_text() {
        assertNotNull(KlipyLink.parse("  $ok\n"))
    }

    @Test fun the_length_limit_is_512_inclusive() {
        val prefix = "https://static.klipy.com/"
        val ext = ".gif"
        val at512 = prefix + "a".repeat(512 - prefix.length - ext.length) + ext
        assertEquals(512, at512.length)
        assertNotNull(KlipyLink.parse(at512))
        assertNull(KlipyLink.parse(prefix + "a".repeat(513 - prefix.length - ext.length) + ext))
    }

    // ── invalid ──

    @Test fun other_hosts_are_not_cards() {
        for (u in listOf(
            "https://evil.com/a.gif", "https://klipy.com/a.gif", "https://media.klipy.com/a.gif",
            "https://static3.klipy.com/a.gif", "https://static.klipy.com.evil.com/a.gif",
            "https://evil.com/static.klipy.com/a.gif", "https://evil.com/?static.klipy.com/a.gif",
            "https://notstatic.klipy.com/a.gif", "https://sub.static.klipy.com/a.gif",
            "https://api.klipy.com/a.gif",
        )) assertNull(u, KlipyLink.parse(u))
    }

    @Test fun scheme_userinfo_port_and_case_tricks_are_rejected() {
        for (u in listOf(
            "http://static.klipy.com/a.gif", "HTTPS://static.klipy.com/a.gif", "//static.klipy.com/a.gif",
            "ftp://static.klipy.com/a.gif", "static.klipy.com/a.gif", "https:static.klipy.com/a.gif",
            "https://user@static.klipy.com/a.gif", "https://user:pw@static.klipy.com/a.gif",
            "https://static.klipy.com@evil.com/a.gif", "https://evil.com@static.klipy.com/a.gif",
            "https://static.klipy.com:443/a.gif", "https://static.klipy.com:8080/a.gif", "https://static.klipy.com:/a.gif",
            "https://STATIC.KLIPY.COM/a.gif", "https://Static.klipy.com/a.gif", "https://static.klipy.com./a.gif",
            "https:///static.klipy.com/a.gif", "https://static.klipy.com\\@evil.com/a.gif",
        )) assertNull(u, KlipyLink.parse(u))
    }

    @Test fun unicode_lookalikes_are_rejected() {
        for (u in listOf(
            "https://static.klіpy.com/a.gif",      // Cyrillic i
            "https://statіc.klipy.com/a.gif",
            "https://static.klipy.com/а.gif",      // Cyrillic a in the path
            "https://static.klipy.com/a.gіf",
            "https://static.klipy.com/a.gif​",      // zero width space
            "https://static。klipy.com/a.gif",       // ideographic full stop
            "https://static.klipy.com/ａ.gif",       // fullwidth a
            "https://static.klipy.com/K.gif",       // Kelvin sign
        )) assertNull(u, KlipyLink.parse(u))
    }

    @Test fun query_strings_extra_text_and_bad_paths_are_rejected() {
        for (u in listOf(
            "$ok?x=1", "https://static.klipy.com/a.gif?x=1#w=1&h=1", "check this $ok", "$ok thanks", "$ok\n$ok", "$ok $ok",
            "https://static.klipy.com", "https://static.klipy.com/", "https://static.klipy.com/a", "https://static.klipy.com/a.png",
            "https://static.klipy.com/a.GIF", "https://static.klipy.com/a.mp4", "https://static.klipy.com/a.gif.exe",
            "https://static.klipy.com/.gif", "https://static.klipy.com/a/.gif", "https://static.klipy.com/a.",
            "https://static.klipy.com/a b.gif", "https://static.klipy.com/a%20b.gif", "https://static.klipy.com/a;b.gif",
            "https://static.klipy.com/a:b.gif", "https://static.klipy.com/a@b.gif", "https://static.klipy.com/a\\b.gif",
            "https://static.klipy.com/a\tb.gif", "", "   ", "https://",
        )) assertNull(u.replace("\n", "\\n"), KlipyLink.parse(u))
    }

    @Test fun over_512_characters_is_rejected() {
        val long = "https://static.klipy.com/" + "a".repeat(600) + ".gif"
        assertNull(KlipyLink.parse(long))
        // The fragment counts toward the limit.
        val base = "https://static.klipy.com/" + "a".repeat(480) + ".gif"
        assertNotNull(KlipyLink.parse(base))
        assertNull(KlipyLink.parse("$base#w=100&h=100"))
    }

    @Test fun bad_fragments_are_rejected() {
        for (f in listOf(
            "", "w=10", "h=10&w=10", "w=10&h=", "w=&h=10", "w=0&h=10", "w=10&h=0", "w=4001&h=10", "w=10&h=4001", "w=-1&h=10",
            "w=1.5&h=10", "w=10&h=10&x=1", "w=10&h=10#x", "W=10&H=10", "w=10 &h=10", "w=00000010&h=10", "w=1e3&h=10",
            "w=١&h=10", "x=1", "w=10&h=10&", "/w=10&h=10",
        )) assertNull("#$f", KlipyLink.parse("$ok#$f"))
        assertNull(KlipyLink.parse("$ok#w=99999999999999999999&h=10"))
    }

    @Test fun isFetchable_accepts_only_a_bare_media_url() {
        assertTrue(KlipyLink.isFetchable(ok))
        assertFalse(KlipyLink.isFetchable("$ok#w=1&h=1"))
        assertFalse(KlipyLink.isFetchable(" $ok"))
        assertFalse(KlipyLink.isFetchable("https://evil.com/a.gif"))
    }

    @Test fun aspect_is_clamped() {
        assertEquals(16f / 9f, KlipyLink.Link(ok, null, null).aspect, 0.001f)
        assertEquals(2.5f, KlipyLink.Link(ok, 4000, 1).aspect, 0.001f)
        assertEquals(0.4f, KlipyLink.Link(ok, 1, 4000).aspect, 0.001f)
    }

    // ── API url ──

    @Test fun api_url_has_no_customer_id_locale_or_share_trigger() {
        val s = KlipyLink.apiUrl("KEY", "cat dance", 2)
        assertEquals("https://api.klipy.com/api/v1/KEY/gifs/search?q=cat+dance&page=2&per_page=24&content_filter=medium&format_filter=gif,webp", s)
        val t = KlipyLink.apiUrl("KEY", "  ", 0)
        assertEquals("https://api.klipy.com/api/v1/KEY/gifs/trending?page=1&per_page=24&content_filter=medium&format_filter=gif,webp", t)
        for (u in listOf(s, t)) for (bad in listOf("customer_id", "locale", "share")) assertFalse(u.contains(bad))
        assertTrue(KlipyLink.apiUrl("K", "a&b=c#d", 1).contains("q=a%26b%3Dc%23d&"))
    }

    // ── response parser ──

    private fun item(id: String, md: String? = "https://static.klipy.com/md.gif", mdw: Int = 498, mdh: Int = 280,
                     sm: String? = "https://static1.klipy.com/sm.gif", mdWebp: String? = null): String {
        fun node(url: String?, w: Int, h: Int) = if (url == null) "" else """{"url":"$url","width":$w,"height":$h,"size":1234}"""
        val md = md?.let { """"md":{"gif":${node(it, mdw, mdh)}${mdWebp?.let { w -> ""","webp":${node(w, mdw, mdh)}""" } ?: ""}},""" } ?: ""
        val smn = sm?.let { """"sm":{"gif":${node(it, 200, 112)}}""" } ?: """"xs":{}"""
        return """{"id":$id,"slug":"x","title":"t","file":{$md$smn}}"""
    }

    private fun page(items: List<String>, hasNext: Boolean = true) =
        """{"result":true,"data":{"data":[${items.joinToString(",")}],"current_page":1,"per_page":24,"has_next":$hasNext}}"""

    @Test fun parses_the_documented_shape_and_a_huge_integer_id_does_not_crash() {
        val p = KlipyLink.parsePage(page(listOf(item("1234567890123456789012345678901234567890"), item("42"))))!!
        assertEquals(2, p.items.size)
        assertTrue(p.hasNext); assertEquals(1, p.currentPage)
        assertEquals("best first", listOf("https://static.klipy.com/md.gif", "https://static1.klipy.com/sm.gif"), p.items[0].sources)
        assertEquals("https://static1.klipy.com/sm.gif", p.items[0].previewUrl)
        assertEquals(498, p.items[0].width)
        assertTrue(p.items[0].id.isNotEmpty())
    }

    @Test fun picks_md_gif_then_md_webp_then_sm_and_drops_off_allowlist_items() {
        val webpOnly = """{"id":1,"file":{"md":{"webp":{"url":"https://static.klipy.com/m.webp","width":10,"height":20}}}}"""
        val smOnly = """{"id":2,"file":{"sm":{"gif":{"url":"https://static2.klipy.com/s.gif","width":30,"height":40}}}}"""
        val evilMd = """{"id":3,"file":{"md":{"gif":{"url":"https://evil.com/a.gif","width":1,"height":1}},"sm":{"gif":{"url":"https://static.klipy.com/ok.gif","width":5,"height":6}}}}"""
        val allEvil = """{"id":4,"file":{"md":{"gif":{"url":"http://static.klipy.com/a.gif","width":1,"height":1}}}}"""
        val noFile = """{"id":5}"""
        val p = KlipyLink.parsePage(page(listOf(webpOnly, smOnly, evilMd, allEvil, noFile), hasNext = false))!!
        assertEquals(
            listOf("https://static.klipy.com/m.webp", "https://static2.klipy.com/s.gif", "https://static.klipy.com/ok.gif"),
            p.items.map { it.sources.single() },
        )
        assertFalse(p.hasNext)
        val both = KlipyLink.parsePage(page(listOf(item("9", mdWebp = "https://static.klipy.com/md.webp")))) !!
        assertEquals(listOf("https://static.klipy.com/md.gif", "https://static.klipy.com/md.webp", "https://static1.klipy.com/sm.gif"), both.items[0].sources)
    }

    // ── attaching a pick ──

    @Test fun a_pick_is_the_first_file_that_loads_and_fits_and_never_a_link() {
        val asked = ArrayList<String>()
        fun pick(vararg fits: String): Ingest {
            asked.clear()
            return KlipyLink.attach(listOf("big", "gone", "ok", "later"),
                load = { asked += it; if (it == "gone") null else it.toByteArray() },
                stage = { b -> String(b).let { if (it in fits) Ingest.Ok("img_$it", true, 1) else Ingest.Refused(Reject.TOO_BIG) } })
        }
        assertEquals("img_ok", (pick("ok", "later") as Ingest.Ok).ref)
        assertEquals("the next size only when one does not do, and nothing after it", listOf("big", "gone", "ok"), asked)
        assertEquals(Ingest.Refused(Reject.TOO_BIG), pick())
        assertEquals("nothing loads", Ingest.Refused(Reject.FAILED), KlipyLink.attach(listOf("a"), { null }, { error("not staged") }))
    }

    @Test fun malformed_or_failed_responses_give_null() {
        assertNull(KlipyLink.parsePage(""))
        assertNull(KlipyLink.parsePage("not json"))
        assertNull(KlipyLink.parsePage("""{"result":false,"data":{"data":[]}}"""))
        assertNull(KlipyLink.parsePage("""{"result":true}"""))
        assertNull(KlipyLink.parsePage("""{"result":true,"data":{"data":"x"}}"""))
        assertEquals(0, KlipyLink.parsePage(page(emptyList(), hasNext = false))!!.items.size)
    }

    // ── contract ──

    @Test fun constants_match_docs_klipy_gifs_json() {
        val c = contract()
        assertEquals(strings(c.getJSONArray("mediaHosts")), KlipyLink.MEDIA_HOSTS)
        assertEquals(strings(c.getJSONArray("mediaExtensions")), KlipyLink.MEDIA_EXTENSIONS)
        assertEquals(c.getInt("maxUrlLength"), KlipyLink.MAX_URL_LENGTH)
        val dim = c.getJSONArray("dimensionRange")
        assertEquals(dim.getInt(0), KlipyLink.MIN_DIMENSION); assertEquals(dim.getInt(1), KlipyLink.MAX_DIMENSION)
        val api = c.getJSONObject("api")
        assertEquals(api.getString("host"), KlipyLink.API_HOST)
        assertEquals(api.getString("search"), KlipyLink.SEARCH_PATH)
        assertEquals(api.getString("trending"), KlipyLink.TRENDING_PATH)
        assertEquals(api.getInt("perPage"), KlipyLink.PER_PAGE)
        assertEquals(api.getString("contentFilter"), KlipyLink.CONTENT_FILTER)
        assertEquals(api.getString("formatFilter"), KlipyLink.FORMAT_FILTER)
        assertEquals(api.getBoolean("sendCustomerId"), KlipyLink.SEND_CUSTOMER_ID)
        assertEquals(api.getBoolean("sendLocale"), KlipyLink.SEND_LOCALE)
        assertEquals(api.getBoolean("shareTrigger"), KlipyLink.SHARE_TRIGGER)
        assertEquals(api.getBoolean("cacheMedia"), KlipyLink.CACHE_MEDIA)
        val lit = c.getJSONObject("literalStrings")
        assertEquals(lit.getString("searchPlaceholder"), KlipyLink.SEARCH_PLACEHOLDER)
        assertEquals(lit.getString("poweredBy"), KlipyLink.POWERED_BY)
    }

    /** Folder name per locale in the contract. */
    private val folders = mapOf(
        "en" to "values", "de" to "values-de", "es" to "values-es", "fr" to "values-fr", "it" to "values-it",
        "ja" to "values-ja", "ko" to "values-ko", "pt-BR" to "values-b+pt+BR", "zh-Hans" to "values-zh-rCN",
    )
    private val keys = mapOf(
        "consentTitle" to "klipy_consent_title", "consentBody" to "klipy_consent_body", "consentAccept" to "klipy_consent_accept",
        "consentDecline" to "klipy_consent_decline", "cardLabel" to "klipy_card_label", "cardTap" to "klipy_card_tap",
        "loadFailed" to "klipy_load_failed", "pickerButton" to "klipy_picker_button", "settingsToggle" to "klipy_settings_toggle",
        "settingsFooter" to "klipy_settings_footer",
        "settingsWhere" to "klipy_settings_where",
    )

    private fun unescape(s: String) = s.replace("\\'", "'").replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">")

    @Test fun every_locale_string_matches_docs_klipy_gifs_json() {
        val c = contract().getJSONObject("strings")
        val res = listOf(File("src/main/res"), File("app/src/main/res")).first { it.isDirectory }
        for ((loc, folder) in folders) {
            val xml = File(res, "$folder/strings.xml").readText()
            for ((jsonKey, name) in keys) {
                val m = Regex("""<string name="$name">(.*?)</string>""").find(xml) ?: error("$folder is missing $name")
                assertEquals("$loc $name", c.getJSONObject(jsonKey).getString(loc), unescape(m.groupValues[1]))
            }
        }
    }

    @Test fun the_klipy_prefs_file_is_outside_the_backup_allowlist() {
        // Preferences live under shared_prefs/, and the allowlist only includes files/backup/ — keep it that way,
        // and keep lint-clean (an explicit exclude of a path that is not included is rejected).
        val res = listOf(File("src/main/res"), File("app/src/main/res")).first { it.isDirectory }
        val rules = File(res, "xml/data_extraction_rules.xml").readText()
        assertFalse(rules.contains("shared_prefs"))
        assertFalse(rules.contains("klipy"))
        assertFalse(rules.contains("<exclude"))
        assertEquals(setOf("backup/"), Regex("""<include domain="file" path="([^"]+)"""").findAll(rules).map { it.groupValues[1] }.toSet())
    }
}
