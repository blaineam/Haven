//! The relay-address predicate every client shares (see `haven_p2p::relayurl`).
//!
//! Apple and Android call these instead of keeping their own host checks, so an announced relay
//! address is judged identically on every platform. They apply to addresses learned from circle
//! ANNOUNCEMENTS (remote data) only; a relay the owner typed in or scanned is not judged here.

use haven_p2p::relayurl;

/// May a circle announcement teach this https relay or media URL? Public https hosts only.
/// `already_held` is every URL this device already stores for that same relay: a private or
/// CGNAT address is kept only when it is exactly one of those (the owner already uses it).
#[uniffi::export]
pub fn relay_announce_url_ok(url: String, already_held: Vec<String>) -> bool {
    relayurl::announced_relay_url_ok_given(&url, &already_held)
}

/// May a circle announcement teach this DERP endpoint?
#[uniffi::export]
pub fn relay_announce_derp_ok(url: String) -> bool {
    relayurl::announced_derp_url_ok(&url)
}

/// May a circle announcement teach this `turn:` / `turns:` URL?
#[uniffi::export]
pub fn relay_announce_turn_ok(url: String) -> bool {
    relayurl::announced_turn_url_ok(&url)
}

/// Loopback, link-local, unspecified or unparsable host (any spelling): never a relay target for
/// anything another member said.
#[uniffi::export]
pub fn relay_host_is_loopback_or_link_local(host: String) -> bool {
    relayurl::host_is_loopback_or_linklocal(&host)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffi_surface_is_the_shared_predicate() {
        assert!(relay_announce_url_ok("https://relay.example.org:8443".into(), vec![]));
        assert!(!relay_announce_url_ok("https://[::ffff:127.0.0.1]".into(), vec![]));
        assert!(!relay_announce_url_ok("https://192.168.1.5:8443".into(), vec![]));
        assert!(relay_announce_url_ok("https://192.168.1.5:8443".into(), vec!["https://192.168.1.5:8443".into()]));
        assert!(!relay_announce_derp_ok("https://100.64.0.1".into()));
        assert!(!relay_announce_turn_ok("turn:127.1:3478".into()));
        assert!(relay_host_is_loopback_or_link_local("2130706433".into()));
    }
}
