//! One predicate for the relay addresses a circle ANNOUNCEMENT may teach this device.
//!
//! A relay announce (frame 19) is sealed to the circle, so any member can send one, naming any URL.
//! Each device then makes signed requests to that URL, so an announced address must be a public
//! internet host: never this machine, never the local network, never a metadata or transition
//! address. Every client (core/web/desktop through the engine, Apple and Android through the FFI)
//! calls these functions, so they cannot disagree.
//!
//! This is a check for REMOTE data only. A relay the owner typed in, scanned, or pinned themselves
//! is not judged here: a family NAS on `10.x` / `192.168.x` over https with a valid certificate, or a
//! Tailscale `100.x` address, keeps working. An announce naming such an address (private, unique-local
//! or CGNAT) is ignored, unless the device already holds that very URL for that very relay
//! ([`announced_relay_url_ok_given`]); other devices reach such a relay over the iroh path.
//!
//! The host is parsed the way a URL parser does, not matched by prefix: IPv4 in every numeric form
//! (`2130706433`, `0x7f.1`, `0177.0.0.1`, `127.1`), IPv6 including IPv4-mapped / compatible, 6to4,
//! NAT64 and Teredo, unique-local, link-local, loopback and unspecified, RFC 1918, CGNAT
//! (`100.64.0.0/10`), link-local `169.254/16` (cloud metadata), multicast and reserved ranges,
//! `localhost` and `*.local` / `*.internal` / `*.lan` style names, single-label names, trailing-dot
//! hosts, and `user@host` tricks. Anything that does not parse cleanly is refused.
//! Port policy: 443, or 1024-65535 (a relay is never behind a well-known service port such as 22/25).

use std::net::Ipv6Addr;

/// What a host turned out to be.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HostKind {
    /// A routable public IP literal, or a dotted public-looking DNS name.
    Public,
    Loopback,
    Unspecified,
    LinkLocal,
    /// RFC 1918, IPv6 unique-local / site-local.
    Private,
    /// `100.64.0.0/10` (carrier-grade NAT; Tailscale lives here).
    Cgnat,
    Multicast,
    /// Documentation, benchmarking, broadcast, reserved, IPv6 transition forms (mapped, 6to4, NAT64, Teredo...).
    Reserved,
    /// `localhost`, `*.local`, `*.internal`, `*.lan`, `*.home.arpa`, single-label names.
    LocalName,
    /// Did not parse as a host.
    Invalid,
}

/// A URL split into the parts the policy looks at.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedUrl {
    pub scheme: String,
    /// Lower-case, IPv6 without brackets, one trailing dot removed.
    pub host: String,
    pub port: Option<u16>,
    pub has_userinfo: bool,
}

fn ipv4_kind(a: [u8; 4]) -> HostKind {
    let [a0, a1, a2, _] = a;
    match (a0, a1, a2) {
        (0, ..) => HostKind::Unspecified,
        (127, ..) => HostKind::Loopback,
        (10, ..) => HostKind::Private,
        (172, 16..=31, _) | (192, 168, _) => HostKind::Private,
        (100, 64..=127, _) => HostKind::Cgnat,
        (169, 254, _) => HostKind::LinkLocal,
        (224..=239, ..) => HostKind::Multicast,
        (240..=255, ..) => HostKind::Reserved,
        (192, 0, 0) | (192, 0, 2) | (192, 88, 99) | (198, 51, 100) | (203, 0, 113) => HostKind::Reserved,
        (198, 18..=19, _) => HostKind::Reserved,
        _ => HostKind::Public,
    }
}

fn ipv6_kind(a: Ipv6Addr) -> HostKind {
    let s = a.segments();
    if a == Ipv6Addr::UNSPECIFIED {
        return HostKind::Unspecified;
    }
    if a == Ipv6Addr::LOCALHOST {
        return HostKind::Loopback;
    }
    if s[0] & 0xffc0 == 0xfe80 {
        return HostKind::LinkLocal;
    }
    if s[0] & 0xfe00 == 0xfc00 || s[0] & 0xffc0 == 0xfec0 {
        return HostKind::Private;
    }
    if s[0] & 0xff00 == 0xff00 {
        return HostKind::Multicast;
    }
    // Only global unicast 2000::/3 is considered, minus the ranges that embed or are not routable.
    if s[0] & 0xe000 != 0x2000 {
        return HostKind::Reserved; // includes ::ffff:a.b.c.d (mapped), ::a.b.c.d (compatible), 64:ff9b::/96 (NAT64)
    }
    let reserved = s[0] == 0x2002 // 6to4
        || (s[0] == 0x2001 && (s[1] == 0 || s[1] == 0x0db8 || (s[1] & 0xfff0) == 0x0010 || (s[1] & 0xfff0) == 0x0020)) // Teredo, documentation, ORCHID
        || (s[0] == 0x3fff && s[1] & 0xf000 == 0); // documentation (RFC 9637)
    if reserved { HostKind::Reserved } else { HostKind::Public }
}

fn parse_v4_number(s: &str) -> Option<u64> {
    if s.is_empty() {
        return None;
    }
    let (digits, radix) = if let Some(h) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        (h, 16)
    } else if s.len() > 1 && s.starts_with('0') {
        (&s[1..], 8)
    } else {
        (s, 10)
    };
    if digits.is_empty() {
        return Some(0);
    }
    u64::from_str_radix(digits, radix).ok()
}

/// A URL parser's IPv4 rule: when the last label is numeric (decimal, `0x` hex or leading-zero
/// octal) the whole host is an IPv4 address in one to four parts, or it is invalid. `Ok(None)`:
/// not an IPv4 form (a name); `Err`: looks numeric but is not a valid address.
fn parse_ipv4_loose(host: &str) -> Result<Option<[u8; 4]>, ()> {
    let parts: Vec<&str> = host.split('.').collect();
    let last = *parts.last().unwrap_or(&"");
    let numeric = !last.is_empty()
        && (last.bytes().all(|b| b.is_ascii_digit())
            || ((last.starts_with("0x") || last.starts_with("0X")) && last[2..].bytes().all(|b| b.is_ascii_hexdigit())));
    if !numeric {
        return Ok(None);
    }
    if parts.len() > 4 {
        return Err(());
    }
    let mut nums = Vec::with_capacity(parts.len());
    for p in &parts {
        nums.push(parse_v4_number(p).ok_or(())?);
    }
    let n = nums.len();
    if nums[..n - 1].iter().any(|&x| x > 255) {
        return Err(());
    }
    if nums[n - 1] >= 256u64.pow((5 - n) as u32) {
        return Err(());
    }
    let mut v = nums[n - 1];
    for (i, x) in nums[..n - 1].iter().enumerate() {
        v += x * 256u64.pow((3 - i) as u32);
    }
    Ok(Some((v as u32).to_be_bytes()))
}

fn valid_dns_name(h: &str) -> bool {
    h.len() <= 253
        && h.split('.').all(|l| {
            !l.is_empty()
                && l.len() <= 63
                && !l.starts_with('-')
                && !l.ends_with('-')
                && l.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_')
        })
}

const LOCAL_SUFFIXES: &[&str] = &["localhost", "local", "internal", "lan", "localdomain", "home.arpa", "intranet", "corp", "home"];

/// Classify a host as it appears in a URL (IPv6 with or without brackets).
pub fn classify_host(host: &str) -> HostKind {
    let h = host.trim_start_matches('[').trim_end_matches(']').to_ascii_lowercase();
    if h.is_empty() || !h.is_ascii() || h.bytes().any(|b| b <= b' ' || b == 0x7f || matches!(b, b'%' | b'\\' | b'@' | b'/' | b'?' | b'#')) {
        return HostKind::Invalid;
    }
    if h.contains(':') {
        return match h.parse::<Ipv6Addr>() {
            Ok(a) => ipv6_kind(a),
            Err(_) => HostKind::Invalid,
        };
    }
    // One trailing dot is the same host; more is malformed.
    let h = h.strip_suffix('.').unwrap_or(&h);
    if h.is_empty() || h.ends_with('.') {
        return HostKind::Invalid;
    }
    match parse_ipv4_loose(h) {
        Err(()) => return HostKind::Invalid,
        Ok(Some(a)) => return ipv4_kind(a),
        Ok(None) => {}
    }
    if !valid_dns_name(h) {
        return HostKind::Invalid;
    }
    if !h.contains('.') || LOCAL_SUFFIXES.iter().any(|s| h == *s || h.ends_with(&format!(".{s}"))) {
        return HostKind::LocalName;
    }
    HostKind::Public
}

/// The same host the way a connection would see it (alias for [`classify_host`] on a URL's host).
pub fn host_kind(host: &str) -> HostKind {
    classify_host(host)
}

/// Loopback, link-local, unspecified, or not a valid host at all: never an address an announce may teach.
pub fn host_is_loopback_or_linklocal(host: &str) -> bool {
    let h = host.trim_start_matches('[').trim_end_matches(']').to_ascii_lowercase();
    let h = h.strip_suffix('.').unwrap_or(&h);
    h == "localhost"
        || h.ends_with(".localhost")
        || matches!(classify_host(h), HostKind::Loopback | HostKind::LinkLocal | HostKind::Unspecified | HostKind::Invalid)
}

/// Split `scheme://[userinfo@]host[:port][/path]`. `None` for anything not cleanly in that shape
/// (surrounding whitespace, control characters, backslashes, a missing authority).
pub fn parse_url(url: &str) -> Option<ParsedUrl> {
    if url.is_empty() || url.len() > 2048 || url.trim() != url || url.bytes().any(|b| b <= b' ' || b == 0x7f || b == b'\\') || !url.is_ascii() {
        return None;
    }
    let (scheme, rest) = url.split_once("://")?;
    if scheme.is_empty() || !scheme.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.')) {
        return None;
    }
    let auth = rest.split(['/', '?', '#']).next().unwrap_or("");
    let (has_userinfo, hostport) = match auth.rsplit_once('@') {
        Some((_, hp)) => (true, hp),
        None => (false, auth),
    };
    let (host, port) = split_host_port(hostport)?;
    Some(ParsedUrl { scheme: scheme.to_ascii_lowercase(), host, port, has_userinfo })
}

fn split_host_port(hp: &str) -> Option<(String, Option<u16>)> {
    let (host, port) = if let Some(v6) = hp.strip_prefix('[') {
        let (h, rest) = v6.split_once(']')?;
        match rest {
            "" => (h, None),
            r => (h, Some(r.strip_prefix(':')?)),
        }
    } else {
        match hp.split_once(':') {
            Some((h, p)) if !p.contains(':') => (h, Some(p)),
            Some(_) => return None, // a bare IPv6 literal is not valid in a URL
            None => (hp, None),
        }
    };
    let port = match port {
        None => None,
        Some(p) if !p.is_empty() && p.len() <= 5 && p.bytes().all(|b| b.is_ascii_digit()) => Some(p.parse::<u16>().ok().filter(|&n| n != 0)?),
        Some(_) => return None,
    };
    if host.is_empty() {
        return None;
    }
    let host = host.to_ascii_lowercase();
    let host = if host.contains(':') { host } else { host.strip_suffix('.').unwrap_or(&host).to_string() };
    Some((host, port))
}

/// 443, or an unprivileged port. No well-known service ports (22, 25, 3306...) as probe targets.
pub fn announced_port_ok(port: Option<u16>) -> bool {
    port.is_none_or(|p| p == 443 || p >= 1024)
}

/// An https endpoint an announce may teach: public host, no credentials in the URL, sane port.
pub fn announced_relay_url_ok(url: &str) -> bool {
    announced_relay_url_ok_given(url, &[])
}

/// As [`announced_relay_url_ok`], but a private / unique-local / CGNAT https address is also kept
/// when `already_held` (the URLs this device already stores for that same relay) contains exactly
/// this URL: the owner already uses that relay there, so the announce changes nothing. Loopback,
/// link-local (metadata), multicast, reserved and unparsable hosts are never kept.
pub fn announced_relay_url_ok_given(url: &str, already_held: &[String]) -> bool {
    let Some(p) = parse_url(url) else { return false };
    if p.scheme != "https" || p.has_userinfo || !announced_port_ok(p.port) {
        return false;
    }
    match classify_host(&p.host) {
        HostKind::Public => true,
        HostKind::Private | HostKind::Cgnat => {
            let norm = |u: &str| u.trim_end_matches('/').to_ascii_lowercase();
            already_held.iter().any(|h| norm(h) == norm(url))
        }
        _ => false,
    }
}

/// A DERP endpoint an announce may teach: the same rule as a relay URL.
pub fn announced_derp_url_ok(url: &str) -> bool {
    announced_relay_url_ok(url)
}

/// A TURN URL (`turn:host:port?...` / `turns:`) an announce may teach: public host, sane port.
pub fn announced_turn_url_ok(url: &str) -> bool {
    let t = url.trim();
    let Some((scheme, rest)) = t.split_once(':') else { return false };
    if !matches!(scheme.to_ascii_lowercase().as_str(), "turn" | "turns") || rest.starts_with("//") {
        return false;
    }
    let rest = rest.split('?').next().unwrap_or("");
    // Reuse the URL splitter on a synthetic authority.
    let Some(p) = parse_url(&format!("turn://{rest}")) else { return false };
    !p.has_userinfo && announced_port_ok(p.port) && classify_host(&p.host) == HostKind::Public
}

/// Where an address came from decides how it is judged. A relay the OWNER added (typed, scanned,
/// pinned, hosted on their own device, or described by a frame signed by their own account) may be
/// reached at a LAN, Tailscale or `.local` address. A relay that only a circle ANNOUNCEMENT
/// introduced is never trusted that far, and neither is what such a relay says about itself.
fn owner_host_ok(p: &ParsedUrl) -> bool {
    if p.has_userinfo {
        return false;
    }
    let h = p.host.as_str();
    if h == "localhost" || h.ends_with(".localhost") {
        return false;
    }
    matches!(classify_host(h), HostKind::Public | HostKind::Private | HostKind::Cgnat | HostKind::LocalName)
}

/// An owner-added relay's own interface may name http or https at any public, private, CGNAT or
/// local-name host. Loopback, link-local (metadata), multicast, reserved and malformed hosts are
/// never taken from a document, whoever added the relay.
pub fn owner_interface_url_ok(url: &str) -> bool {
    let Some(p) = parse_url(url) else { return false };
    matches!(p.scheme.as_str(), "http" | "https") && owner_host_ok(&p)
}

/// As [`owner_interface_url_ok`] for a `turn:` / `turns:` URL.
pub fn owner_turn_url_ok(url: &str) -> bool {
    let t = url.trim();
    let Some((scheme, rest)) = t.split_once(':') else { return false };
    if !matches!(scheme.to_ascii_lowercase().as_str(), "turn" | "turns") || rest.starts_with("//") {
        return false;
    }
    let rest = rest.split('?').next().unwrap_or("");
    parse_url(&format!("turn://{rest}")).is_some_and(|p| owner_host_ok(&p))
}

/// Every address a relay's self-published interface document (or any other remote description of a
/// relay) may teach. `owner_added` is true only for a relay the owner added themselves.
pub fn interface_url_ok(url: &str, owner_added: bool) -> bool {
    if owner_added { owner_interface_url_ok(url) } else { announced_relay_url_ok(url) }
}

/// The host (lower-case) of a stored relay address of any kind (http, https, `turn:`, `turns:`).
pub fn stored_host(url: &str) -> Option<String> {
    let t = url.trim();
    if let Some((scheme, rest)) = t.split_once(':') {
        if matches!(scheme.to_ascii_lowercase().as_str(), "turn" | "turns") && !rest.starts_with("//") {
            return parse_url(&format!("turn://{}", rest.split('?').next().unwrap_or(""))).map(|p| p.host);
        }
    }
    parse_url(t).map(|p| p.host)
}

/// A Tailscale MagicDNS name (`host.tailnet.ts.net`). It looks public but only ever resolves to a
/// tailnet address, so a relay the owner typed with one is the owner's.
pub fn is_tailnet_name(host: &str) -> bool {
    let h = host.trim_end_matches('.').to_ascii_lowercase();
    h.len() > ".ts.net".len() && h.ends_with(".ts.net")
}

/// The one-time upgrade rule for a relay saved BEFORE a relay entry recorded who added it. Nothing
/// older records how an entry arrived, so the rule can only look at what is stored. Such an entry
/// keeps owner trust when something it stores could NOT have been taught by an announcement: an
/// address that fails the public-https rule (a LAN or tailnet address, plain http, a bare name, a
/// `.local`-style name) can only have been typed, scanned or hosted by the owner, and so can a
/// Tailscale MagicDNS name (`*.ts.net`), which only ever resolves inside a tailnet. An entry whose
/// every address is a public-looking https DNS name is the one case that cannot be told apart: it may
/// have been announced, or typed with a name that resolves privately at home (split-horizon DNS). It
/// becomes an announced relay (see [`legacy_entry_needs_owner_decision`] for what the apps do when that
/// turns out to matter). An entry with no address keeps no trust.
pub fn legacy_entry_keeps_owner_trust(http_urls: &[String], derp_url: &str, turn_urls: &[String]) -> bool {
    http_urls.iter().any(|u| !announced_relay_url_ok(u) || stored_host(u).is_some_and(|h| is_tailnet_name(&h)))
        || (!derp_url.trim().is_empty() && (!announced_derp_url_ok(derp_url) || stored_host(derp_url).is_some_and(|h| is_tailnet_name(&h))))
        || turn_urls.iter().any(|u| !announced_turn_url_ok(u) || stored_host(u).is_some_and(|h| is_tailnet_name(&h)))
}

/// An entry the upgrade rule turned into an announced relay, but whose provenance is really unknown:
/// it is addressed by a public-looking DNS NAME (an IP address that passes the public rule cannot be a
/// private-network relay, and a name is the only way split-horizon DNS reaches a home network). The
/// apps mark such an entry "unsure" and, only if a connection to it is later refused because the name
/// resolved to a private or tailnet address ([`dns_answer_needs_owner`]), ask the owner once whether
/// to keep using it on their home network.
pub fn legacy_entry_needs_owner_decision(http_urls: &[String], derp_url: &str, turn_urls: &[String]) -> bool {
    if legacy_entry_keeps_owner_trust(http_urls, derp_url, turn_urls) {
        return false;
    }
    http_urls
        .iter()
        .map(String::as_str)
        .chain(std::iter::once(derp_url).filter(|u| !u.trim().is_empty()))
        .chain(turn_urls.iter().map(String::as_str))
        .filter_map(stored_host)
        .any(|h| classify_host(&h) == HostKind::Public && !h.contains(':') && !matches!(parse_ipv4_loose(h.trim_end_matches('.')), Ok(Some(_))))
}

/// DERP endpoint from an interface document.
pub fn interface_derp_ok(url: &str, owner_added: bool) -> bool {
    interface_url_ok(url, owner_added)
}

/// TURN URL from an interface document.
pub fn interface_turn_ok(url: &str, owner_added: bool) -> bool {
    if owner_added { owner_turn_url_ok(url) } else { announced_turn_url_ok(url) }
}

/// What a DNS answer is, looking through a NAT64 address to the IPv4 address inside it.
fn answer_kind(ip: std::net::IpAddr) -> HostKind {
    match nat64_embedded_v4(ip) {
        Some(v4) => ipv4_kind(v4),
        None => classify_ip(ip),
    }
}

/// The IPv4 address inside a NAT64 (`64:ff9b::/96`, RFC 6052) answer, if `ip` is one.
fn nat64_embedded_v4(ip: std::net::IpAddr) -> Option<[u8; 4]> {
    let std::net::IpAddr::V6(a) = ip else { return None };
    let s = a.segments();
    (s[0] == 0x0064 && s[1] == 0xff9b && s[2..6].iter().all(|x| *x == 0)).then(|| {
        let o = a.octets();
        [o[12], o[13], o[14], o[15]]
    })
}

/// What a resolved IP address is.
pub fn classify_ip(ip: std::net::IpAddr) -> HostKind {
    match ip {
        std::net::IpAddr::V4(a) => ipv4_kind(a.octets()),
        std::net::IpAddr::V6(a) => match a.to_ipv4_mapped() {
            Some(v4) => ipv4_kind(v4.octets()),
            None => ipv6_kind(a),
        },
    }
}

/// The connect-time rule for a DNS NAME: may a connection to `name` go to `ip`? A name that
/// resolves to loopback, link-local (cloud metadata), unspecified, multicast or reserved space is
/// refused, so a public-looking name cannot be pointed at this machine. A private or CGNAT answer
/// is allowed only for a name the owner added (a NAS behind split-horizon DNS). The literal name
/// `localhost` keeps resolving to loopback because an announce can never teach it (see
/// [`announced_relay_url_ok`]); it is how a developer reaches a relay on the same machine.
///
/// An answer in the NAT64 range `64:ff9b::/96` (an IPv6-only network whose DNS64 synthesised it for
/// an IPv4-only host) is judged by the IPv4 address embedded in its last 32 bits: a public one is
/// fine, anything else is refused exactly as the plain IPv4 address would be. Other transition
/// ranges stay refused.
pub fn dns_answer_ok(name: &str, ip: std::net::IpAddr, owner_trusted: bool) -> bool {
    match answer_kind(ip) {
        HostKind::Public => true,
        HostKind::Private | HostKind::Cgnat => owner_trusted,
        HostKind::Loopback => owner_trusted || name.eq_ignore_ascii_case("localhost"),
        _ => false,
    }
}

/// True when `ip` is refused for an ordinary name only because it is a private or tailnet address, and
/// would be accepted for a relay the owner added: the signal that an entry which lost owner trust in the
/// upgrade may be a home-network relay (see [`legacy_entry_needs_owner_decision`]).
pub fn dns_answer_needs_owner(name: &str, ip: std::net::IpAddr) -> bool {
    let _ = name;
    matches!(answer_kind(ip), HostKind::Private | HostKind::Cgnat)
}

#[cfg(test)]
mod tests {

    #[test]
    fn legacy_entry_trust_follows_the_public_predicate() {
        let v = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        // Only public https addresses: an announcement could have taught them, so no owner trust.
        assert!(!legacy_entry_keeps_owner_trust(&v(&["https://relay.example.org:8443"]), "https://derp.example.org", &v(&["turn:turn.example.org:3478"])));
        assert!(!legacy_entry_keeps_owner_trust(&[], "", &[]));
        // A LAN, tailnet, plain-http or bare-name address could only have been typed or hosted.
        assert!(legacy_entry_keeps_owner_trust(&v(&["http://192.168.1.5:8674"]), "", &[]));
        assert!(legacy_entry_keeps_owner_trust(&v(&["https://nas.local:8443"]), "", &[]));
        assert!(legacy_entry_keeps_owner_trust(&v(&["https://100.100.1.2:8443"]), "", &[]));
        assert!(legacy_entry_keeps_owner_trust(&v(&["https://relay.example.org:8443", "http://10.0.0.2:8674"]), "", &[]));
        assert!(legacy_entry_keeps_owner_trust(&[], "http://192.168.1.5:3340", &[]));
        assert!(legacy_entry_keeps_owner_trust(&[], "", &v(&["turn:192.168.1.5:3478"])));
        // A Tailscale MagicDNS name looks public but only resolves inside a tailnet: typed by the owner.
        assert!(legacy_entry_keeps_owner_trust(&v(&["https://host.tailnet-name.ts.net:8443"]), "", &[]));
        assert!(legacy_entry_keeps_owner_trust(&v(&["https://Host.Tail1234.TS.NET."]), "", &[]));
        assert!(legacy_entry_keeps_owner_trust(&[], "https://host.tail1234.ts.net", &[]));
        assert!(legacy_entry_keeps_owner_trust(&[], "", &v(&["turn:host.tail1234.ts.net:3478"])));
        // Only the exact suffix: a look-alike is an ordinary public name.
        assert!(!legacy_entry_keeps_owner_trust(&v(&["https://ts.net"]), "", &[]));
        assert!(!legacy_entry_keeps_owner_trust(&v(&["https://host.ts.net.example.org"]), "", &[]));
        assert!(!legacy_entry_keeps_owner_trust(&v(&["https://nots.net.example.org", "https://hostts.net"]), "", &[]));
    }

    #[test]
    fn a_legacy_public_name_is_flagged_for_a_decision_only_when_it_could_be_split_horizon() {
        let v = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert!(legacy_entry_needs_owner_decision(&v(&["https://nas.example.com"]), "", &[]));
        assert!(legacy_entry_needs_owner_decision(&[], "https://derp.example.com", &[]));
        // Trust kept, so nothing to decide; no address; or only a public IP literal.
        assert!(!legacy_entry_needs_owner_decision(&v(&["https://host.tail1.ts.net"]), "", &[]));
        assert!(!legacy_entry_needs_owner_decision(&v(&["http://192.168.1.5:8674"]), "", &[]));
        assert!(!legacy_entry_needs_owner_decision(&[], "", &[]));
        assert!(!legacy_entry_needs_owner_decision(&v(&["https://93.184.216.34"]), "", &[]));
        // Only a private or tailnet answer is the signal; loopback, metadata and public answers are not.
        let ip = |s: &str| s.parse::<std::net::IpAddr>().unwrap();
        for yes in ["192.168.1.9", "10.0.0.2", "100.100.1.2", "fd00::5", "64:ff9b::c0a8:101"] {
            assert!(dns_answer_needs_owner("nas.example.com", ip(yes)), "{yes}");
        }
        for no in ["8.8.8.8", "127.0.0.1", "169.254.169.254", "::1", "224.0.0.1"] {
            assert!(!dns_answer_needs_owner("nas.example.com", ip(no)), "{no}");
        }
    }
    use super::*;

    #[test]
    fn host_table() {
        use HostKind::*;
        let cases: &[(&str, HostKind)] = &[
            // public
            ("relay.example.org", Public), ("relay.example.org.", Public), ("RELAY.Example.ORG", Public),
            ("8.8.8.8", Public), ("1.1.1.1", Public), ("2606:4700:4700::1111", Public), ("[2606:4700:4700::1111]", Public),
            ("100.63.255.255", Public), ("100.128.0.1", Public), ("172.15.0.1", Public), ("172.32.0.1", Public), ("192.169.0.1", Public),
            // loopback, every numeric form
            ("127.0.0.1", Loopback), ("127.1", Loopback), ("127.0.1", Loopback), ("2130706433", Loopback), ("0x7f000001", Loopback),
            ("0x7f.0.0.1", Loopback), ("0177.0.0.1", Loopback), ("017700000001", Loopback), ("127.0.0.1.", Loopback), ("127.255.255.254", Loopback),
            ("::1", Loopback), ("0:0:0:0:0:0:0:1", Loopback), ("[::1]", Loopback), ("0000::0001", Loopback),
            ("0.0.0.0", Unspecified), ("0", Unspecified), ("::", Unspecified), ("0.1.2.3", Unspecified),
            // link-local / metadata
            ("169.254.169.254", LinkLocal), ("169.254.0.1", LinkLocal), ("2852039166", LinkLocal), ("0xa9fea9fe", LinkLocal),
            ("fe80::1", LinkLocal), ("fe90::1", LinkLocal), ("fea0::1", LinkLocal), ("febf::1", LinkLocal),
            // private
            ("10.0.0.1", Private), ("10.1", Private), ("172.16.0.1", Private), ("172.31.255.255", Private), ("192.168.1.1", Private),
            ("3232235777", Private), ("0xc0a80101", Private), ("0300.0250.01.01", Private),
            ("fc00::1", Private), ("fd12:3456::1", Private), ("fec0::1", Private),
            // CGNAT / Tailscale / Alibaba metadata
            ("100.64.0.1", Cgnat), ("100.100.100.200", Cgnat), ("100.127.255.255", Cgnat), ("1684300000", Cgnat),
            // multicast / reserved / transition
            ("224.0.0.1", Multicast), ("239.255.255.250", Multicast), ("ff02::1", Multicast),
            ("255.255.255.255", Reserved), ("240.0.0.1", Reserved), ("192.0.2.1", Reserved), ("198.18.0.1", Reserved), ("203.0.113.5", Reserved),
            ("::ffff:127.0.0.1", Reserved), ("::ffff:7f00:1", Reserved), ("::ffff:8.8.8.8", Reserved), ("::127.0.0.1", Reserved),
            ("2002:7f00:1::1", Reserved), ("64:ff9b::7f00:1", Reserved), ("64:ff9b::808:808", Reserved), ("2001:0:4136:e378::1", Reserved), ("2001:db8::1", Reserved),
            // names
            ("localhost", LocalName), ("LOCALHOST.", LocalName), ("foo.localhost", LocalName), ("printer.local", LocalName), ("printer.local.", LocalName),
            ("db.internal", LocalName), ("nas.lan", LocalName), ("router.home.arpa", LocalName), ("nas", LocalName), ("metadata.google.internal", LocalName),
            // invalid
            ("", Invalid), (".", Invalid), ("a..b", Invalid), ("example.org..", Invalid), ("1.2.3.4.5", Invalid), ("256.1.1.1", Invalid), ("1.2.3.256", Invalid),
            ("4294967296", Invalid), ("0xzz", LocalName), ("fe80::1%eth0", Invalid), ("exa mple.org", Invalid), ("exämple.org", Invalid), ("a_b@c.org", Invalid),
            ("-bad.example.org", Invalid), ("12:34", Invalid),
        ];
        for (h, want) in cases {
            assert_eq!(classify_host(h), *want, "classify_host({h:?})");
        }
    }

    #[test]
    fn url_parsing_tricks() {
        let p = |u: &str| parse_url(u);
        assert_eq!(p("https://relay.example.org:8443/x?y#z").unwrap().port, Some(8443));
        assert_eq!(p("HTTPS://relay.example.org").unwrap().scheme, "https");
        assert_eq!(p("https://relay.example.org./").unwrap().host, "relay.example.org");
        assert_eq!(p("https://[::1]:8443/").unwrap().host, "::1");
        // userinfo: the host is what follows the LAST @
        let u = p("https://relay.example.org@127.0.0.1/").unwrap();
        assert!(u.has_userinfo);
        assert_eq!(u.host, "127.0.0.1");
        assert!(p("https://127.0.0.1@relay.example.org/").unwrap().has_userinfo);
        // malformed
        for bad in ["", "https://", "https:///x", "relay.example.org", "https://a b/", " https://a.example.org", "https://a.example.org ", "https://a.example.org\\@127.0.0.1",
                    "https://[::1", "https://[::1]x", "https://a.example.org:", "https://a.example.org:0", "https://a.example.org:99999", "https://a.example.org:8x",
                    "https://::1/", "https://ex\u{e4}mple.org/"] {
            assert!(p(bad).is_none(), "parse_url({bad:?})");
        }
    }

    #[test]
    fn announced_urls_table() {
        for ok in ["https://relay.example.org", "https://relay.example.org:8443", "https://relay.example.org:443/x", "https://relay.example.org./",
                   "https://8.8.8.8:8674", "https://[2606:4700:4700::1111]:8443/", "HTTPS://Relay.Example.org"] {
            assert!(announced_relay_url_ok(ok), "{ok}");
        }
        for bad in [
            "http://relay.example.org", "ftp://relay.example.org", "https://", "//relay.example.org",
            "https://localhost", "https://localhost.:8443", "https://app.localhost", "https://127.0.0.1", "https://127.1:8443", "https://2130706433", "https://0x7f.1",
            "https://[::1]", "https://[0:0:0:0:0:0:0:1]:8443", "https://[::ffff:127.0.0.1]", "https://[::ffff:7f00:1]", "https://[::]", "https://0.0.0.0",
            "https://169.254.169.254/latest", "https://[fe80::1]", "https://[fe90::1]", "https://[fd00::1]", "https://[fc00::1]:8443",
            "https://10.0.0.5:8443", "https://192.168.1.1:8443", "https://172.16.0.9", "https://100.64.0.2:8443", "https://100.100.100.200",
            "https://224.0.0.1", "https://printer.local", "https://db.internal:8443", "https://nas.lan", "https://nas", "https://[64:ff9b::7f00:1]", "https://[2002:c0a8:101::1]",
            "https://relay.example.org@127.0.0.1", "https://user:pw@relay.example.org", "https://relay.example.org%2f@127.0.0.1",
            "https://relay.example.org:22", "https://relay.example.org:25", "https://relay.example.org:80", "https://relay.example.org:0",
            "https://relay.example.org\\@127.0.0.1", "https://exa mple.org", "https://1.2.3.4.5",
        ] {
            assert!(!announced_relay_url_ok(bad), "{bad}");
        }
    }

    /// Announce vs owner-held: a private or CGNAT address from an announcement is ignored unless this
    /// device already holds that very URL for that relay (the owner's own NAS / Tailscale relay).
    #[test]
    fn announced_private_literal_needs_an_existing_owner_relay() {
        let nas = "https://192.168.1.50:8443".to_string();
        let ts = "https://100.101.102.103:8443/".to_string();
        assert!(!announced_relay_url_ok_given(&nas, &[]));
        assert!(announced_relay_url_ok_given(&nas, std::slice::from_ref(&nas)));
        assert!(announced_relay_url_ok_given("https://192.168.1.50:8443/", std::slice::from_ref(&nas)));
        assert!(!announced_relay_url_ok_given("https://192.168.1.51:8443", std::slice::from_ref(&nas)), "a different address is not what the owner holds");
        assert!(announced_relay_url_ok_given(&ts, std::slice::from_ref(&ts)));
        assert!(!announced_relay_url_ok_given(&ts, &[]));
        // Never kept, even when held: loopback, metadata, multicast, userinfo, plain http.
        for never in ["https://127.0.0.1:8443", "https://169.254.169.254", "https://224.0.0.1:8443", "https://u@192.168.1.50:8443", "http://192.168.1.50:8443"] {
            assert!(!announced_relay_url_ok_given(never, &[never.to_string()]), "{never}");
        }
    }

    #[test]
    fn derp_and_turn() {
        assert!(announced_derp_url_ok("https://derp.example.org"));
        assert!(!announced_derp_url_ok("https://10.0.0.1"));
        assert!(announced_turn_url_ok("turn:turn.example.org:3478?transport=udp"));
        assert!(announced_turn_url_ok("turns:turn.example.org:5349"));
        assert!(announced_turn_url_ok("turn:turn.example.org"));
        assert!(announced_turn_url_ok("turn:[2606:4700:4700::1111]:3478"));
        for bad in ["turn:127.0.0.1:3478", "turn:192.168.1.1:3478", "turn:100.64.0.1", "turn:localhost", "turn:[::ffff:127.0.0.1]:3478", "turn://turn.example.org",
                    "stun:turn.example.org", "turn:user@turn.example.org", "turn:turn.example.org:22", "turn:169.254.169.254", ""] {
            assert!(!announced_turn_url_ok(bad), "{bad}");
        }
    }

    #[test]
    fn loopback_or_linklocal_predicate_covers_odd_forms() {
        for h in ["localhost", "x.localhost", "127.0.0.1", "127.1", "2130706433", "::1", "0:0:0:0:0:0:0:1", "169.254.1.1", "fe80::1", "fe90::1", "0.0.0.0", "::", ""] {
            assert!(host_is_loopback_or_linklocal(h), "{h:?}");
        }
        for h in ["relay.example.org", "8.8.8.8", "192.168.1.5", "10.0.0.1", "100.64.0.1"] {
            assert!(!host_is_loopback_or_linklocal(h), "{h:?}");
        }
    }

    #[test]
    fn interface_document_urls_by_provenance() {
        // An announced relay's document: the public https predicate only.
        for bad in ["http://127.0.0.1:8080/x?", "http://169.254.169.254/latest", "https://127.0.0.1", "https://[::1]:8443", "http://relay.example.org",
                    "https://192.168.1.5:8443", "https://10.0.0.1", "https://100.64.0.1", "https://printer.local", "https://relay.example.org@127.0.0.1"] {
            assert!(!interface_url_ok(bad, false), "announced: {bad}");
            assert!(!interface_derp_ok(bad, false), "announced derp: {bad}");
        }
        assert!(interface_url_ok("https://relay.example.org:8443", false));
        for bad in ["turn:127.0.0.1:3478", "turn:169.254.169.254", "turn:192.168.1.5:3478", "turns:localhost", "turn:[::1]"] {
            assert!(!interface_turn_ok(bad, false), "announced turn: {bad}");
        }
        assert!(interface_turn_ok("turn:turn.example.org:3478", false));
        // An owner-added relay may describe itself at LAN / tailnet / local names, never at loopback or metadata.
        for ok in ["http://192.168.1.5:8674", "https://192.168.1.50:8443", "http://100.101.102.103:8674", "http://nas.local:8674", "https://relay.example.org"] {
            assert!(interface_url_ok(ok, true), "owner: {ok}");
        }
        for bad in ["http://127.0.0.1:8674", "https://localhost", "http://app.localhost", "http://169.254.169.254/", "https://[::1]", "http://0.0.0.0", "http://224.0.0.1",
                    "http://u@192.168.1.5", "ftp://nas.local", "http://[::ffff:127.0.0.1]"] {
            assert!(!interface_url_ok(bad, true), "owner: {bad}");
        }
        assert!(interface_turn_ok("turn:192.168.1.5:3478", true));
        for bad in ["turn:127.0.0.1", "turn:169.254.169.254:3478", "turn:localhost:3478", "stun:192.168.1.5"] {
            assert!(!interface_turn_ok(bad, true), "owner turn: {bad}");
        }
    }

    #[test]
    fn nat64_answers_follow_the_embedded_ipv4_address() {
        use std::net::IpAddr;
        let ip = |s: &str| s.parse::<IpAddr>().unwrap();
        // 8.8.8.8 and 93.184.216.34 inside 64:ff9b::/96: a DNS64 answer for an IPv4-only relay name.
        assert!(dns_answer_ok("relay.example.org", ip("64:ff9b::808:808"), false));
        assert!(dns_answer_ok("relay.example.org", ip("64:ff9b::5db8:d822"), false));
        // The same range hiding loopback, the LAN, CGNAT, metadata, multicast or "this network".
        for bad in ["64:ff9b::7f00:1", "64:ff9b::a00:1", "64:ff9b::c0a8:101", "64:ff9b::6440:1", "64:ff9b::a9fe:a9fe", "64:ff9b::e000:1", "64:ff9b::1"] {
            assert!(!dns_answer_ok("relay.example.org", ip(bad), false), "{bad}");
        }
        // An owner-added name may use a private embedded address, never a metadata one.
        assert!(dns_answer_ok("nas.example.org", ip("64:ff9b::c0a8:101"), true));
        assert!(!dns_answer_ok("nas.example.org", ip("64:ff9b::a9fe:a9fe"), true));
        // Other transition ranges stay refused, and the range is exactly /96.
        for bad in ["64:ff9b:1::808:808", "2002:808:808::1", "64:ff9a::808:808"] {
            assert!(!dns_answer_ok("relay.example.org", ip(bad), false), "{bad}");
        }
    }

    #[test]
    fn dns_answers_are_checked_at_connect_time() {
        use std::net::IpAddr;
        let ip = |s: &str| s.parse::<IpAddr>().unwrap();
        // A public-looking name must not lead to this machine, the LAN, or a metadata address.
        for bad in ["127.0.0.1", "::1", "169.254.169.254", "0.0.0.0", "224.0.0.1", "10.0.0.5", "192.168.1.9", "100.100.100.200", "fd00::1", "fe80::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "64:ff9b::7f00:1"] {
            assert!(!dns_answer_ok("relay.example.org", ip(bad), false), "{bad}");
        }
        assert!(dns_answer_ok("relay.example.org", ip("8.8.8.8"), false));
        assert!(dns_answer_ok("relay.example.org", ip("2606:4700:4700::1111"), false));
        // An owner-added name may resolve to the LAN or tailnet, never to metadata, multicast or reserved space.
        assert!(dns_answer_ok("nas.example.org", ip("192.168.1.9"), true));
        assert!(dns_answer_ok("nas.example.org", ip("100.64.1.1"), true));
        assert!(!dns_answer_ok("nas.example.org", ip("169.254.169.254"), true));
        assert!(!dns_answer_ok("nas.example.org", ip("224.0.0.1"), true));
        assert!(dns_answer_ok("localhost", ip("127.0.0.1"), false));
        assert!(!dns_answer_ok("relay.example.org", ip("127.0.0.1"), false));
    }
}
