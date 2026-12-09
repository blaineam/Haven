package com.blaineam.haven.core

/**
 * What frame 37 (`RELAY_INTERFACE`) tells my other devices about relays.
 *
 * Only a relay the OWNER added goes in, with an explicit `ownerAdded: true` in the signed body. A
 * receiver trusts a relay with private / tailnet addresses only on that flag, so a relay that a circle
 * announcement introduced here is never vouched for to my other devices (it used to be sent with the
 * rest, and the desktop receiver marked it owner-added). Mirrors core `relay_interface_bodies` and
 * Apple `RelayInterfaceFrame`.
 */
internal object RelayInterfaceFrame {
    const val OWNER_ADDED_KEY = "ownerAdded"

    /** The relays (node hex, sorted) this device may put in a frame 37 body. */
    fun sendable(entries: Map<String, HavenNet.RelayEntry>): List<String> =
        entries.toSortedMap().filter { (hex, e) ->
            hex.length == 64 && e.ownerAdded && !e.isS3 && e.active && e.httpUrls.isNotEmpty() && e.httpToken.isNotEmpty()
        }.keys.toList()
}
