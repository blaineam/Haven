package com.blaineam.haven.core

/** Pure helpers for the open-source notices screen (Apple twin: LicenseNotices.swift). */
object LicenseNotices {
    const val ASSET = "THIRD_PARTY_NOTICES.md"

    /** Cuts [text] into pieces of at most [lines] lines so a lazy list lays out only what is on screen.
     *  Joining the pieces with "\n" gives back the original text exactly. */
    fun chunk(text: String, lines: Int): List<String> {
        require(lines > 0)
        return text.split('\n').chunked(lines).map { it.joinToString("\n") }
    }
}
