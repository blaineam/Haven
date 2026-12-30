//! FFI surface for offline friend invites (`docs/OFFLINE-FRIEND-INVITES.md`) — the platform-facing
//! half of `haven-p2p/src/friend_invite.rs`. Same shape as `enroll.rs`: thin records + pure
//! functions; single-use tracking, TTL choice, and the relay I/O are caller policy.

use haven_p2p::friend_invite::{
    blob_expires, invite_drop_wire, invite_grant_wire, new_slot, open_answer, open_invite_blob, owner_drop_wire,
    FriendTicket, DEFAULT_TTL_SECS, MAX_INVITE_PAYLOAD,
};
use haven_p2p::identity::HavenId;

use crate::HavenSocial;
use crate::HavenError;

fn arr32(v: &[u8], what: &str) -> Result<[u8; 32], HavenError> {
    v.try_into().map_err(|_| HavenError::Invalid { msg: format!("{what} must be 32 bytes") })
}
fn arr16(v: &[u8], what: &str) -> Result<[u8; 16], HavenError> {
    v.try_into().map_err(|_| HavenError::Invalid { msg: format!("{what} must be 16 bytes") })
}
fn bundle(b: &[u8]) -> Result<HavenId, HavenError> {
    HavenId::from_bytes(b).map_err(|e| HavenError::Invalid { msg: format!("bad bundle: {e}") })
}

/// The decoded friend-invite ticket. Carries the one-time `secret` — treat like an authorization
/// credential: whoever holds it can accept the invite and read both handshake blobs (the link is
/// the capability, exactly the trust the pre-ticket invite link already carried).
#[derive(uniffi::Record)]
pub struct FriendTicketFfi {
    /// The inviter's 32-byte routable account id.
    pub account_id: Vec<u8>,
    /// 16-byte tamper hash of the inviter's FULL hybrid bundle.
    pub verification: Vec<u8>,
    /// One-time invite secret (32 bytes, CSPRNG). Token id, MAC and sealing keys derive from it.
    pub secret: Vec<u8>,
    /// Unix seconds the ticket was minted.
    pub issued_at: u64,
    /// The inviter's bootstrap relays — where the acceptance drop is written and the grant polled.
    pub relays: Vec<String>,
    /// The inviter's device transport ids (live-path fallback dial targets).
    pub device_hints: Vec<Vec<u8>>,
}

impl FriendTicketFfi {
    fn to_core(&self) -> Result<FriendTicket, HavenError> {
        Ok(FriendTicket {
            account_id: arr32(&self.account_id, "account id")?,
            verification: arr16(&self.verification, "verification")?,
            secret: arr32(&self.secret, "secret")?,
            issued_at: self.issued_at,
            relays: self.relays.clone(),
            device_hints: self
                .device_hints
                .iter()
                .map(|h| arr32(h, "device hint"))
                .collect::<Result<Vec<_>, _>>()?,
        })
    }
    fn from_core(t: &FriendTicket) -> Self {
        Self {
            account_id: t.account_id.to_vec(),
            verification: t.verification.to_vec(),
            secret: t.secret.to_vec(),
            issued_at: t.issued_at,
            relays: t.relays.clone(),
            device_hints: t.device_hints.iter().map(|h| h.to_vec()).collect(),
        }
    }
}

/// The 30-day default ticket lifetime (device-linking uses 10 minutes; a friend invite waits for
/// someone ELSE to get around to it).
#[uniffi::export]
pub fn friend_invite_default_ttl_secs() -> u64 {
    DEFAULT_TTL_SECS
}

/// INVITER: mint a ticket for `account_bundle` with a fresh CSPRNG secret.
#[uniffi::export]
pub fn friend_invite_issue(
    account_bundle: Vec<u8>,
    issued_at: u64,
    relays: Vec<String>,
    device_hints: Vec<Vec<u8>>,
) -> Result<FriendTicketFfi, HavenError> {
    let account = bundle(&account_bundle)?;
    let hints = device_hints
        .iter()
        .map(|h| arr32(h, "device hint"))
        .collect::<Result<Vec<_>, _>>()?;
    Ok(FriendTicketFfi::from_core(&FriendTicket::issue(&account, issued_at, relays, hints)))
}

/// `haven-friend:<base64url>` — the standalone text form. Platforms may instead embed the same
/// payload in the share link's `?t=` query (next to the `?d=` hints), which legacy parsers ignore.
#[uniffi::export]
pub fn friend_ticket_encode(ticket: FriendTicketFfi) -> Result<String, HavenError> {
    Ok(ticket.to_core()?.encode_text())
}

/// Inverse of [`friend_ticket_encode`].
#[uniffi::export]
pub fn friend_ticket_parse(text: String) -> Result<FriendTicketFfi, HavenError> {
    let t = FriendTicket::parse_text(&text)
        .map_err(|e| HavenError::Invalid { msg: format!("bad friend ticket: {e}") })?;
    Ok(FriendTicketFfi::from_core(&t))
}

/// Expiry arithmetic, identical on every platform. Earlier-than-issued `now` is NOT expired.
#[uniffi::export]
pub fn friend_ticket_is_expired(
    ticket: FriendTicketFfi,
    now: u64,
    ttl_secs: u64,
) -> Result<bool, HavenError> {
    Ok(ticket.to_core()?.is_expired(now, ttl_secs))
}

/// Does a fetched full bundle match what the ticket promised (id + 16-byte verification)?
/// The MITM/tamper check to run on the grant's bundle before trusting it.
#[uniffi::export]
pub fn friend_ticket_matches(ticket: FriendTicketFfi, account_bundle: Vec<u8>) -> Result<bool, HavenError> {
    Ok(ticket.to_core()?.matches(&bundle(&account_bundle)?))
}

/// The relay key the ACCEPTOR writes (and the inviter polls): `haven/invite/<acct>/<token>`.
#[uniffi::export]
pub fn friend_invite_drop_key(ticket: FriendTicketFfi) -> Result<String, HavenError> {
    Ok(ticket.to_core()?.drop_key())
}

/// The relay key the INVITER writes on approval (and the acceptor polls): `…/grant`.
#[uniffi::export]
pub fn friend_invite_grant_key(ticket: FriendTicketFfi) -> Result<String, HavenError> {
    Ok(ticket.to_core()?.grant_key())
}

/// ACCEPTOR: seal the acceptance payload (contact bundle + relays + roster wire, as the platform
/// assembles it) into the drop blob for [`friend_invite_drop_key`].
#[uniffi::export]
pub fn friend_invite_build_drop(
    ticket: FriendTicketFfi,
    expires: u64,
    payload: Vec<u8>,
) -> Result<Vec<u8>, HavenError> {
    Ok(invite_drop_wire(&ticket.to_core()?, expires, &payload))
}

/// INVITER: open + verify an acceptance drop fetched from [`friend_invite_drop_key`].
#[uniffi::export]
pub fn friend_invite_open_drop(
    ticket: FriendTicketFfi,
    blob: Vec<u8>,
    now: u64,
) -> Result<Vec<u8>, HavenError> {
    open_invite_blob(&ticket.to_core()?, false, &blob, now)
        .map_err(|e| HavenError::Invalid { msg: format!("invite drop refused: {e}") })
}

/// The expiry to stamp on a drop or grant written at `now` (30 days from the write, whatever the age
/// of the link it answers).
#[uniffi::export]
pub fn friend_invite_blob_expires(now: u64) -> u64 {
    blob_expires(now)
}

/// Largest hello a drop or grant may carry. A longer one (a detailed profile photo) is refused by
/// every relay: send the hello without the photo instead.
#[uniffi::export]
pub fn friend_invite_max_payload() -> u32 {
    MAX_INVITE_PAYLOAD as u32
}

/// ACCEPTOR: a fresh 32-byte slot for one acceptance — keep it, a re-send must reuse it.
#[uniffi::export]
pub fn friend_invite_new_slot() -> Vec<u8> {
    new_slot().to_vec()
}

/// The per-friend ticket for `slot`. Feed it to [`friend_invite_drop_key`],
/// [`friend_invite_grant_key`], [`friend_invite_build_grant`] and [`friend_invite_open_grant`]; an
/// empty slot returns the link's own ticket (the shared key older apps use).
#[uniffi::export]
pub fn friend_invite_slot_ticket(ticket: FriendTicketFfi, slot: Vec<u8>) -> Result<FriendTicketFfi, HavenError> {
    if slot.is_empty() {
        return Ok(ticket);
    }
    Ok(FriendTicketFfi::from_core(&ticket.to_core()?.for_slot(&arr32(&slot, "slot")?)))
}

/// ACCEPTOR: seal the acceptance for its own slot, for the link's owner alone. `ticket` is the link's
/// ticket, not the slot's.
#[uniffi::export]
pub fn friend_invite_build_slot_drop(
    ticket: FriendTicketFfi,
    slot: Vec<u8>,
    expires: u64,
    payload: Vec<u8>,
) -> Result<Vec<u8>, HavenError> {
    owner_drop_wire(&ticket.to_core()?, &arr32(&slot, "slot")?, expires, &payload)
        .map_err(|e| HavenError::Invalid { msg: format!("bad friend ticket: {e}") })
}

/// One request found under my invite prefix, matched to the link it answers.
#[derive(uniffi::Record)]
pub struct FriendInviteAnswerFfi {
    /// Index into the tickets given to `HavenSocial.friendInviteOpenAnswer`.
    pub ticket_index: u32,
    /// The friend's 32-byte slot; empty = the key a link's older-version friends share.
    pub slot: Vec<u8>,
    /// Their hello body; empty when the slot was cleared (answered and collected, or taken back).
    pub payload: Vec<u8>,
}

#[uniffi::export]
impl HavenSocial {
    /// INVITER: which of my links (`haven-friend:` ticket texts) does the blob stored at `key` answer?
    /// Opened with this device's key and, where it holds it, the account's. `None` for one that
    /// answers none of them, is not addressed to me, or is expired or altered. A ticket text that
    /// does not parse matches nothing.
    pub fn friend_invite_open_answer(
        &self,
        tickets: Vec<String>,
        key: String,
        blob: Vec<u8>,
        now: u64,
    ) -> Option<FriendInviteAnswerFfi> {
        let mine = crate::commit_openers(&self.state.lock().unwrap());
        let mine: Vec<&haven_p2p::identity::Identity> = mine.iter().map(|i| &**i).collect();
        let (idx, links): (Vec<u32>, Vec<FriendTicket>) = tickets
            .iter()
            .enumerate()
            .filter_map(|(i, t)| Some((i as u32, FriendTicket::parse_text(t).ok()?)))
            .unzip();
        let a = open_answer(&links, &mine, &key, &blob, now)?;
        Some(FriendInviteAnswerFfi {
            ticket_index: idx[a.link],
            slot: a.slot.map(|s| s.to_vec()).unwrap_or_default(),
            payload: a.payload,
        })
    }
}

/// INVITER: seal the approval grant (full bundle + relay announces + circle grant) into the blob
/// for [`friend_invite_grant_key`].
#[uniffi::export]
pub fn friend_invite_build_grant(
    ticket: FriendTicketFfi,
    expires: u64,
    payload: Vec<u8>,
) -> Result<Vec<u8>, HavenError> {
    Ok(invite_grant_wire(&ticket.to_core()?, expires, &payload))
}

/// ACCEPTOR: open + verify a grant fetched from [`friend_invite_grant_key`].
#[uniffi::export]
pub fn friend_invite_open_grant(
    ticket: FriendTicketFfi,
    blob: Vec<u8>,
    now: u64,
) -> Result<Vec<u8>, HavenError> {
    open_invite_blob(&ticket.to_core()?, true, &blob, now)
        .map_err(|e| HavenError::Invalid { msg: format!("invite grant refused: {e}") })
}

/// The 64-hex account node id inside a full public bundle — the join key between an opened
/// invite drop's hello and the approval prompt it surfaces.
#[uniffi::export]
pub fn bundle_node_hex(bundle_bytes: Vec<u8>) -> Result<String, HavenError> {
    let id = bundle(&bundle_bytes)?;
    Ok(id.node_id_bytes().iter().map(|b| format!("{b:02x}")).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The whole exchange through the surface the apps call.
    #[test]
    fn the_app_surface_carries_a_request_and_its_answer_through_a_slot() {
        let me = crate::HavenSocial::new([5u8; 32].to_vec()).unwrap();
        let mint = || friend_invite_issue(me.my_bundle(), 1_000, vec!["ab".repeat(32)], vec![]).unwrap();
        let link = friend_ticket_encode(mint()).unwrap();
        let other = friend_ticket_encode(mint()).unwrap();
        let ticket = || friend_ticket_parse(link.clone()).unwrap();
        let slot = friend_invite_new_slot();
        assert_eq!(slot.len(), 32);
        let mine = || friend_invite_slot_ticket(ticket(), slot.clone()).unwrap();
        let key = friend_invite_drop_key(mine()).unwrap();
        let exp = friend_invite_blob_expires(2_000);
        let drop = friend_invite_build_slot_drop(ticket(), slot.clone(), exp, b"hello".to_vec()).unwrap();
        // A ticket text that no longer parses keeps the other indexes right.
        let links = vec!["junk".to_string(), other, link.clone()];
        let a = me.friend_invite_open_answer(links.clone(), key.clone(), drop.clone(), 2_000).unwrap();
        assert_eq!((a.ticket_index, a.slot, a.payload), (2, slot.clone(), b"hello".to_vec()));
        assert!(me.friend_invite_open_answer(links[..2].to_vec(), key.clone(), drop, 2_000).is_none());
        let grant = friend_invite_build_grant(mine(), exp, b"yes".to_vec()).unwrap();
        assert_eq!(friend_invite_open_grant(mine(), grant.clone(), 2_000).unwrap(), b"yes");
        assert!(friend_invite_open_grant(ticket(), grant, 2_000).is_err());
        // An empty slot is the link's own ticket (what older apps use); a wrong length is refused.
        let shared = friend_invite_slot_ticket(ticket(), vec![]).unwrap();
        assert_eq!(friend_invite_drop_key(shared).unwrap(), friend_invite_drop_key(ticket()).unwrap());
        assert!(friend_invite_slot_ticket(ticket(), vec![1, 2]).is_err());
        assert!(friend_invite_build_slot_drop(ticket(), vec![1], exp, vec![]).is_err());
    }

    /// The card a request falls back to when the photo is too big for the lane, and the one thing it
    /// must not do: replace the card my linked devices adopt from me.
    #[test]
    fn a_photoless_card_verifies_and_is_not_the_one_my_devices_adopt() {
        let me = crate::HavenSocial::new([94u8; 32].to_vec()).unwrap();
        let full = me.my_signed_profile("Mum".into(), "bio".into(), "".into(), "A".repeat(16_000), "🌻".into());
        assert!(full.len() > friend_invite_max_payload() as usize);
        let small = me.my_photoless_profile("Mum".into(), "bio".into(), "".into(), "🌻".into());
        let card = me.verify_profile_card(me.my_bundle(), small.clone()).unwrap();
        assert_eq!((card.name.as_str(), card.avatar.as_str(), card.emoji.as_str()), ("Mum", "", "🌻"));
        assert!(me.my_bundle().len() + small.len() < 9_000);
        assert_eq!(me.state.lock().unwrap().cached_profile, Some(full));
    }
}
