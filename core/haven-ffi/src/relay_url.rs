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

/// May a relay's own interface document (or any other remote description of a relay) teach this
/// media URL? `owner_added` is true only for a relay the owner added themselves (typed, scanned,
/// hosted on their own device, or described by a frame signed by their own account): such a relay may
/// be reached at a LAN, tailnet or `.local` address. Any other relay is held to the public-https rule.
/// Loopback, link-local (metadata), multicast, reserved and malformed hosts are never accepted.
#[uniffi::export]
pub fn relay_interface_url_ok(url: String, owner_added: bool) -> bool {
    relayurl::interface_url_ok(&url, owner_added)
}

/// As [`relay_interface_url_ok`] for a DERP endpoint.
#[uniffi::export]
pub fn relay_interface_derp_ok(url: String, owner_added: bool) -> bool {
    relayurl::interface_derp_ok(&url, owner_added)
}

/// As [`relay_interface_url_ok`] for a `turn:` / `turns:` URL.
#[uniffi::export]
pub fn relay_interface_turn_ok(url: String, owner_added: bool) -> bool {
    relayurl::interface_turn_ok(&url, owner_added)
}

/// The one-time upgrade rule for a relay saved before relay entries recorded who added them: keep
/// owner trust only when a stored address could not have come from a circle announcement (it fails
/// the public-https rule, or it is a Tailscale `*.ts.net` name). Everything else becomes an announced
/// relay. See `haven_p2p::relayurl::legacy_entry_keeps_owner_trust`.
#[uniffi::export]
pub fn relay_legacy_entry_keeps_owner_trust(http_urls: Vec<String>, derp_url: String, turn_urls: Vec<String>) -> bool {
    relayurl::legacy_entry_keeps_owner_trust(&http_urls, &derp_url, &turn_urls)
}

/// For an entry that lost owner trust in that upgrade: is its provenance really unknown (it is addressed
/// by a public-looking DNS name)? The app then marks it "unsure" and, only if a connection is later
/// refused for a private answer ([`relay_dns_answer_needs_owner`]), asks the owner once. See
/// `haven_p2p::relayurl::legacy_entry_needs_owner_decision`.
#[uniffi::export]
pub fn relay_legacy_entry_needs_owner_decision(http_urls: Vec<String>, derp_url: String, turn_urls: Vec<String>) -> bool {
    relayurl::legacy_entry_needs_owner_decision(&http_urls, &derp_url, &turn_urls)
}

/// Is `ip` refused for an ordinary name only because it is a private or tailnet address (so a relay
/// the owner added would be allowed it)? The evidence that a name belongs on the owner's network.
#[uniffi::export]
pub fn relay_dns_answer_needs_owner(name: String, ip: String) -> bool {
    ip.trim_start_matches('[').trim_end_matches(']').parse::<std::net::IpAddr>().is_ok_and(|a| relayurl::dns_answer_needs_owner(&name, a))
}

/// The connect-time rule for a DNS NAME: may a connection made for `name` go to the resolved `ip`
/// (a textual IPv4 / IPv6 address)? Loopback, link-local, unspecified, multicast and reserved answers
/// are refused for every name; a private or CGNAT answer only for a name of a relay the owner added.
/// An address that does not parse is refused.
#[uniffi::export]
pub fn relay_dns_answer_ok(name: String, ip: String, owner_trusted: bool) -> bool {
    ip.trim_start_matches('[').trim_end_matches(']').parse::<std::net::IpAddr>().is_ok_and(|a| relayurl::dns_answer_ok(&name, a, owner_trusted))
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

    #[test]
    fn ffi_interface_and_dns_surface_is_the_shared_predicate() {
        assert!(!relay_interface_url_ok("http://127.0.0.1:9/x?".into(), false));
        assert!(!relay_interface_url_ok("http://127.0.0.1:9/x?".into(), true));
        assert!(!relay_interface_url_ok("https://192.168.1.5:8443".into(), false));
        assert!(relay_interface_url_ok("https://192.168.1.5:8443".into(), true));
        assert!(!relay_interface_derp_ok("https://10.0.0.1".into(), false));
        assert!(!relay_interface_turn_ok("turn:169.254.169.254".into(), true));
        assert!(!relay_interface_turn_ok("turn:192.168.1.5".into(), false));
        assert!(relay_interface_turn_ok("turn:turn.example.org:3478".into(), false));
        assert!(!relay_dns_answer_ok("relay.example.org".into(), "127.0.0.1".into(), false));
        assert!(!relay_dns_answer_ok("relay.example.org".into(), "10.0.0.5".into(), false));
        assert!(relay_dns_answer_ok("nas.example.org".into(), "10.0.0.5".into(), true));
        assert!(!relay_dns_answer_ok("nas.example.org".into(), "169.254.169.254".into(), true));
        assert!(relay_dns_answer_ok("relay.example.org".into(), "8.8.8.8".into(), false));
        assert!(!relay_dns_answer_ok("relay.example.org".into(), "not-an-ip".into(), false));
        // An IPv6-only network's DNS64 answer for a public IPv4 relay is fine; one hiding loopback is not.
        assert!(relay_dns_answer_ok("relay.example.org".into(), "64:ff9b::808:808".into(), false));
        assert!(!relay_dns_answer_ok("relay.example.org".into(), "64:ff9b::7f00:1".into(), false));
        // Tailscale names keep owner trust through the upgrade; a public name is flagged and asked about later.
        assert!(relay_legacy_entry_keeps_owner_trust(vec!["https://nas.tail1.ts.net:8443".into()], String::new(), vec![]));
        assert!(!relay_legacy_entry_keeps_owner_trust(vec!["https://nas.example.org".into()], String::new(), vec![]));
        assert!(relay_legacy_entry_needs_owner_decision(vec!["https://nas.example.org".into()], String::new(), vec![]));
        assert!(!relay_legacy_entry_needs_owner_decision(vec!["https://nas.tail1.ts.net".into()], String::new(), vec![]));
        assert!(relay_dns_answer_needs_owner("nas.example.org".into(), "192.168.1.9".into()));
        assert!(!relay_dns_answer_needs_owner("nas.example.org".into(), "127.0.0.1".into()));
        assert!(!relay_dns_answer_needs_owner("nas.example.org".into(), "garbage".into()));
    }
}
