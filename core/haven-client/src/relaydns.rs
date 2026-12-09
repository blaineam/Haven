//! Connect-time guard for relay HTTP requests (not in a browser, where `fetch` owns the sockets).
//!
//! The URL predicate (`haven_p2p::relayurl`) judges the text of an address. A public-looking NAME
//! can still be pointed at a private or loopback address by whoever runs its DNS, so the engine's
//! HTTP client resolves names itself and drops every answer that `relayurl::dns_answer_ok` refuses:
//! loopback, link-local (cloud metadata), unspecified, multicast and reserved space always, private
//! and CGNAT space unless the name belongs to a relay the owner added. The connection is made to
//! the addresses this resolver returned, so there is no second lookup to swap.
//!
//! Redirects get the same rule: a relay may send the client to another public host or stay on its
//! own host, never to loopback, the LAN or a metadata address.
//!
//! Residual: an IP LITERAL in a URL never reaches a resolver; it is judged by the URL predicate
//! when it arrives from remote data, and is trusted only for relays the owner added.

use std::collections::HashSet;
use std::net::SocketAddr;
use std::sync::{Arc, RwLock};

use haven_p2p::relayurl;
use reqwest::dns::{Addrs, Name, Resolve, Resolving};

static OWNER_HOSTS: RwLock<Option<HashSet<String>>> = RwLock::new(None);

/// The hosts of relays the owner added (lower-case). Names listed here may resolve to a private or
/// tailnet address; every other name may not.
pub fn set_owner_hosts(hosts: HashSet<String>) {
    if let Ok(mut g) = OWNER_HOSTS.write() {
        *g = Some(hosts);
    }
}

fn owner_trusts(host: &str) -> bool {
    OWNER_HOSTS.read().ok().and_then(|g| g.as_ref().map(|s| s.contains(&host.to_ascii_lowercase()))).unwrap_or(false)
}

static PRIVATE_REFUSED: RwLock<Option<HashSet<String>>> = RwLock::new(None);

/// Hosts (lower-case) whose DNS answer was refused only because it was a private or tailnet address,
/// since this process started. Memory only; it lets the app tell "a relay name this device could not
/// use at home" apart from every other failure (see `RelayEntry::owner_trust_unsure`).
pub fn private_refused_hosts() -> HashSet<String> {
    PRIVATE_REFUSED.read().ok().and_then(|g| g.clone()).unwrap_or_default()
}

fn note_private_refusal(host: &str) {
    if let Ok(mut g) = PRIVATE_REFUSED.write() {
        let set = g.get_or_insert_with(HashSet::new);
        if set.len() < 256 {
            set.insert(host.to_ascii_lowercase());
        }
    }
}

/// Forget a recorded refusal (after the owner answered about that host).
pub fn clear_private_refusal(host: &str) {
    if let Ok(mut g) = PRIVATE_REFUSED.write() {
        if let Some(set) = g.as_mut() {
            set.remove(&host.to_ascii_lowercase());
        }
    }
}

/// The answers a connection to `host` may use.
pub fn filter_answers(host: &str, answers: Vec<SocketAddr>, owner_trusted: bool) -> Vec<SocketAddr> {
    if !owner_trusted && answers.iter().any(|a| relayurl::dns_answer_needs_owner(host, a.ip())) {
        note_private_refusal(host);
    }
    answers.into_iter().filter(|a| relayurl::dns_answer_ok(host, a.ip(), owner_trusted)).collect()
}

/// Resolve with the system resolver, then keep only the answers the rule allows.
#[derive(Default)]
pub struct GuardedResolver;

impl Resolve for GuardedResolver {
    fn resolve(&self, name: Name) -> Resolving {
        let host = name.as_str().to_string();
        Box::pin(async move {
            let found: Vec<SocketAddr> = tokio::net::lookup_host((host.as_str(), 0)).await?.collect();
            let ok = filter_answers(&host, found, owner_trusts(&host));
            if ok.is_empty() {
                return Err(format!("{host}: resolves only to addresses a relay may not use").into());
            }
            Ok(Box::new(ok.into_iter()) as Addrs)
        })
    }
}

pub fn resolver() -> Arc<GuardedResolver> {
    Arc::new(GuardedResolver)
}

/// May a redirect to `next` be followed from `prev`? Same host, or a public https/http host.
pub fn redirect_ok(prev: Option<&str>, next: &str) -> bool {
    let Some(n) = relayurl::parse_url(next) else { return false };
    if !matches!(n.scheme.as_str(), "http" | "https") || n.has_userinfo {
        return false;
    }
    if prev.and_then(relayurl::parse_url).is_some_and(|p| p.host == n.host) {
        return true;
    }
    relayurl::classify_host(&n.host) == relayurl::HostKind::Public
}

pub fn redirect_policy() -> reqwest::redirect::Policy {
    reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 5 {
            return attempt.stop();
        }
        let prev = attempt.previous().last().map(|u| u.as_str().to_string());
        if redirect_ok(prev.as_deref(), attempt.url().as_str()) {
            attempt.follow()
        } else {
            attempt.stop()
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sa(s: &str) -> SocketAddr {
        format!("{s}:0").parse().unwrap_or_else(|_| format!("[{s}]:0").parse().unwrap())
    }

    #[test]
    fn a_public_name_cannot_be_pointed_at_this_machine_or_the_lan() {
        let mixed = vec![sa("127.0.0.1"), sa("10.1.2.3"), sa("169.254.169.254"), sa("8.8.8.8"), sa("::1"), sa("fd00::5")];
        assert_eq!(filter_answers("relay.example.org", mixed.clone(), false), vec![sa("8.8.8.8")]);
        assert!(filter_answers("relay.example.org", vec![sa("127.0.0.1"), sa("192.168.0.1")], false).is_empty());
        // An owner-added name may reach the LAN or this machine, never a metadata address.
        assert_eq!(filter_answers("nas.example.org", mixed, true), vec![sa("127.0.0.1"), sa("10.1.2.3"), sa("8.8.8.8"), sa("::1"), sa("fd00::5")]);
    }

    #[test]
    fn a_mixed_answer_set_keeps_public_and_nat64_public_and_drops_the_rest() {
        let mixed = vec![sa("64:ff9b::808:808"), sa("64:ff9b::7f00:1"), sa("64:ff9b::c0a8:101"), sa("127.0.0.1"), sa("2606:4700:4700::1111")];
        assert_eq!(filter_answers("relay.example.org", mixed, false), vec![sa("64:ff9b::808:808"), sa("2606:4700:4700::1111")]);
        // Only embedded private / loopback addresses: nothing is left, so the name is refused.
        assert!(filter_answers("relay.example.org", vec![sa("64:ff9b::7f00:1"), sa("64:ff9b::a00:1")], false).is_empty());
    }

    #[test]
    fn owner_host_set_is_what_trusts_private_answers() {
        set_owner_hosts(["nas.example.org".to_string()].into_iter().collect());
        assert!(owner_trusts("NAS.example.org"));
        assert!(!owner_trusts("relay.example.org"));
    }

    #[tokio::test]
    async fn the_resolver_refuses_a_name_that_only_resolves_to_loopback() {
        // `localhost` is exempt by name; anything else resolving to loopback is not. The system
        // resolver answers 127.0.0.1 for this name in every environment the tests run in.
        let r = GuardedResolver;
        let ok = r.resolve("localhost".parse().unwrap()).await;
        assert!(ok.is_ok());
        let bad = r.resolve("localhost.localdomain".parse().unwrap()).await;
        // May be unresolvable on some hosts (also an error); it must never succeed.
        assert!(bad.is_err());
    }

    #[test]
    fn redirects_stay_on_the_host_or_go_public() {
        assert!(redirect_ok(Some("https://relay.example.org/a"), "https://relay.example.org/b"));
        assert!(redirect_ok(Some("http://relay.example.org/a"), "https://relay.example.org/a"));
        assert!(redirect_ok(Some("https://relay.example.org/a"), "https://cdn.example.net/a"));
        for bad in ["http://127.0.0.1/x", "https://169.254.169.254/", "http://192.168.1.1/", "http://localhost/", "https://u@relay.example.org/", "ftp://x.example.org/"] {
            assert!(!redirect_ok(Some("https://relay.example.org/a"), bad), "{bad}");
        }
        // An owner relay on the LAN may redirect within itself.
        assert!(redirect_ok(Some("http://192.168.1.5:8674/a"), "http://192.168.1.5:8674/b"));
        assert!(!redirect_ok(Some("http://192.168.1.5:8674/a"), "http://192.168.1.6:8674/b"));
    }
}
