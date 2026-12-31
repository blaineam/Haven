//! Offline friend invites — async first contact over the relay mailbox
//! (`docs/OFFLINE-FRIEND-INVITES.md`).
//!
//! Today the friend handshake needs both parties online at once, twice: the acceptor's hello is
//! a live iroh dial (the mailbox leg writes only to the ACCEPTOR's own relays, which the inviter
//! never polls — and writing to the inviter's relay is refused at `blob_forbidden`'s membership
//! gate), and the approval reply has the same shape in reverse. This module is the core of the
//! fix: the invite becomes a ticket ([`FriendTicket`], the [`crate::enroll::EnrollTicket`]
//! pattern) carrying a one-time secret and the inviter's bootstrap relays, and both handshake
//! halves become sealed blobs parked under an unguessable, token-derived relay key that each
//! side polls at its leisure:
//!
//!   `haven/invite/<inviter-acct-hex>/<token-id-hex>`         ← acceptance drop (B writes)
//!   `haven/invite/<inviter-acct-hex>/<token-id-hex>.grant`   ← approval grant (A writes)
//!
//! The grant is a SIBLING of the drop, never a child: the relay stores keys as files, and a
//! `<token>/grant` child would need the drop's own path to be a directory — the store refuses
//! with `ERR write` (field-caught by the invite_offline e2e).
//!
//! Authorization model: the PUT path itself is the capability — `token_id` is a keyed hash of
//! the ticket secret, so only a link holder can name a valid key. The relay verifies only
//! STRUCTURE ([`verify_invite_blob_structure`]: magic, version, path consistency, expiry, size)
//! and stays blind; the MAC and the AES-GCM seal are keyed from the ticket secret and verified
//! by the parties ([`open_invite_blob`]). Domain-separated keys mean a drop can never replay as
//! a grant. Everything here is pure (no clock, no I/O; the only RNG is the explicit CSPRNG in
//! [`FriendTicket::issue`]) so it is deterministic and testable on every platform.
//!
//! ## Slots: one link, many friends
//!
//! The two keys above are ONE pair per link, so a second friend's drop replaced the first one's and
//! the first approval ended the link for everybody else. Each acceptance therefore gets a SLOT: 32
//! random bytes the acceptor picks ([`new_slot`]), from which a per-friend ticket is derived
//! ([`FriendTicket::for_slot`]) with its own secret, drop key, grant key, MAC and seals. To a relay it
//! is one more invite blob of exactly the same shape: no relay has to change.
//!
//! ## Requests are sealed to the link's owner
//!
//! A link may be published. So the request itself, slot included, is sealed to the OWNER's own keys
//! and not to the link: the account id the link names, and the device ids in its hints (a linked
//! device without the account key can then open what answers a link it made). The keys are the
//! X25519 forms of those Ed25519 ids — all a link has room for; the inviter's hybrid bundle is not
//! known yet — mixed with the link's secret. The link alone opens nothing, finds no key, and, the
//! slot being sealed, cannot read or write the answer either. See [`owner_drop_wire`].
//!
//! Two older shapes are still READ: a drop at the link's own key, and a slot drop sealed with the
//! link's secret. Neither is written any more.

use rand_core::OsRng;
use rand_core::RngCore;

use x25519_dalek::{PublicKey as XPublicKey, StaticSecret as XStaticSecret};

use crate::crypto;
use crate::identity::{node_agree, HavenId, Identity};
use crate::{CoreError, Result};

/// Text-form scheme for a standalone ticket (platforms may instead embed the same base64url
/// payload in the share link's `?t=` query, next to the `?d=` device hints — old parsers
/// ignore unknown query params, so legacy links keep working).
const SCHEME: &str = "haven-friend:";

const TICKET_VERSION: u8 = 1;
const BLOB_VERSION: u8 = 1;

/// First bytes of every invite blob, so the relay can cheaply refuse foreign writes to the lane.
pub const BLOB_MAGIC: &[u8; 4] = b"HVI1";

/// Blob kinds. The kind byte is bound into the MAC and selects the sealing key, so the two
/// directions can never be confused for one another.
const KIND_DROP: u8 = 0;
const KIND_GRANT: u8 = 1;

/// Domain-separation strings. `token_id` deliberately uses its own domain: knowing a token id
/// (it is in the relay path) must reveal nothing about the MAC or sealing keys.
const ID_DOMAIN: &[u8] = b"haven-invite-id-v1";
const MAC_DOMAIN: &[u8] = b"haven-invite-mac-v1";
const SEAL_DROP_DOMAIN: &[u8] = b"haven-invite-seal-drop-v1";
const SEAL_GRANT_DOMAIN: &[u8] = b"haven-invite-seal-grant-v1";

/// Derives the per-friend secret from the link secret and the acceptor's slot.
const SLOT_DOMAIN: &[u8] = b"haven-invite-slot-v1";

/// First bytes of the sealed field of a drop addressed to the link's owner.
const OWNER_MAGIC: &[u8; 4] = b"HVO1";
const OWNER_DOMAIN: &[u8] = b"haven-invite-owner-v1";
/// A sealed 32-byte key: nonce, key, tag.
const WRAP_LEN: usize = 12 + 32 + 16;
/// The account and up to this many of its devices.
const MAX_OWNER_DEVICES: usize = 4;

const MAC_LEN: usize = 32;
const SLOT_LEN: usize = 32;

/// Default ticket lifetime: 30 days. Device-linking tickets live 10 minutes because both ends
/// are the same person mid-task; a friend invite waits for someone ELSE to get around to it.
pub const DEFAULT_TTL_SECS: u64 = 30 * 24 * 3600;

/// Relay-side size cap for one invite blob (drop or grant). A contact bundle + roster + relay
/// list is ~4-5 KB sealed; 16 KB leaves headroom without opening a storage funnel.
pub const MAX_INVITE_BLOB: usize = 16 * 1024;

/// Largest payload that still fits [`MAX_INVITE_BLOB`] in either blob shape, with room to spare. A
/// hello carries the sender's profile photo, and a detailed one took it past the cap: every relay
/// refused the request, for good, with nothing on screen to say so. Past this, the apps send the
/// hello without the photo — it arrives with the first ordinary hello once the two are friends.
pub const MAX_INVITE_PAYLOAD: usize = MAX_INVITE_BLOB - 640;

// ── Ticket ───────────────────────────────────────────────────────────────────────────────────

/// The decoded invite ticket. Treat like an authorization credential: whoever holds it can
/// accept the invite AND read both handshake blobs — the link is the capability, exactly the
/// trust the pre-ticket invite link already carried.
#[derive(Clone)]
pub struct FriendTicket {
    /// The inviter's 32-byte routable account id (`HavenLink.id`).
    pub account_id: [u8; 32],
    /// 16-byte tamper hash of the inviter's FULL hybrid bundle ([`HavenId::verification`]).
    /// The bundle rides the grant and is checked against this — the `HavenLink::matches` shape.
    pub verification: [u8; 16],
    /// One-time invite secret (CSPRNG). Everything else — token id, MAC keys, sealing keys —
    /// derives from this.
    pub secret: [u8; 32],
    /// Unix seconds the ticket was minted (caller-supplied clock).
    pub issued_at: u64,
    /// The inviter's bootstrap relays — the field the friend link was missing; without it the
    /// acceptor has nowhere durable to write. Same precedent as `haven-link:` transfer codes
    /// and `EnrollTicket.relays`.
    pub relays: Vec<String>,
    /// The inviter's device transport ids (the `?d=` hints, so a ticket is self-contained for
    /// the live-path fallback too).
    pub device_hints: Vec<[u8; 32]>,
}

impl FriendTicket {
    /// Mint a ticket with a fresh CSPRNG secret. Tests construct the struct directly.
    pub fn issue(
        account: &HavenId,
        issued_at: u64,
        relays: Vec<String>,
        device_hints: Vec<[u8; 32]>,
    ) -> Self {
        let mut secret = [0u8; 32];
        OsRng.fill_bytes(&mut secret);
        Self {
            account_id: account.node_id_bytes(),
            verification: account.verification(),
            secret,
            issued_at,
            relays,
            device_hints,
        }
    }

    /// Has more than `ttl_secs` elapsed since `issued_at`? Single-use tracking is caller
    /// policy; this only makes the arithmetic identical everywhere. Earlier-than-issued `now`
    /// (clock skew) is NOT expired.
    pub fn is_expired(&self, now: u64, ttl_secs: u64) -> bool {
        now.saturating_sub(self.issued_at) > ttl_secs
    }

    /// The token id naming this invite's relay keys. Keyed hash so the PATH reveals nothing
    /// about the secret, and unguessable so the path itself is the write capability.
    pub fn token_id(&self) -> [u8; 32] {
        derive32(&self.secret, ID_DOMAIN)
    }

    /// Relay key for the acceptance drop.
    pub fn drop_key(&self) -> String {
        format!("haven/invite/{}/{}", hex32(&self.account_id), hex32(&self.token_id()))
    }

    /// Relay key for the approval grant — a SIBLING of the drop key (see the module doc).
    pub fn grant_key(&self) -> String {
        format!("{}.grant", self.drop_key())
    }

    /// The per-friend ticket for `slot`: same inviter, same relays, its own secret — so every key,
    /// MAC and seal derived from it is that friend's alone.
    pub fn for_slot(&self, slot: &[u8; 32]) -> FriendTicket {
        let mut h = blake3::Hasher::new_keyed(&self.secret);
        h.update(SLOT_DOMAIN);
        h.update(slot);
        FriendTicket { secret: *h.finalize().as_bytes(), ..self.clone() }
    }

    /// Does the full bundle (fetched via the grant) match what this ticket promised?
    pub fn matches(&self, fetched: &HavenId) -> bool {
        fetched.node_id_bytes() == self.account_id && fetched.verification() == self.verification
    }

    /// Binary form: `ver(1)=1 ‖ account_id(32) ‖ verification(16) ‖ secret(32) ‖
    /// issued_at(8 LE) ‖ n_relays(4 LE) ‖ lp(relay)*n ‖ n_hints(4 LE) ‖ hint(32)*n`.
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut v = Vec::with_capacity(1 + 32 + 16 + 32 + 8 + 8);
        v.push(TICKET_VERSION);
        v.extend_from_slice(&self.account_id);
        v.extend_from_slice(&self.verification);
        v.extend_from_slice(&self.secret);
        v.extend_from_slice(&self.issued_at.to_le_bytes());
        v.extend_from_slice(&(self.relays.len() as u32).to_le_bytes());
        for r in &self.relays {
            lp(&mut v, r.as_bytes());
        }
        v.extend_from_slice(&(self.device_hints.len() as u32).to_le_bytes());
        for h in &self.device_hints {
            v.extend_from_slice(h);
        }
        v
    }

    /// Inverse of [`Self::to_bytes`]. Strict: trailing bytes are a parse error.
    pub fn from_bytes(b: &[u8]) -> Result<Self> {
        let mut r = Reader::new(b, WIRE);
        if r.u8()? != TICKET_VERSION {
            return Err(CoreError::Encoding("friend ticket: unsupported version"));
        }
        let account_id = r.array32()?;
        let verification: [u8; 16] = r.take(16)?.try_into().unwrap();
        let secret = r.array32()?;
        let issued_at = r.u64()?;
        let n = r.u32()? as usize;
        let mut relays = Vec::with_capacity(n.min(64));
        for _ in 0..n {
            relays.push(r.str_lp()?);
        }
        let nh = r.u32()? as usize;
        let mut device_hints = Vec::with_capacity(nh.min(16));
        for _ in 0..nh {
            device_hints.push(r.array32()?);
        }
        if !r.rest().is_empty() {
            return Err(CoreError::Encoding("friend ticket: trailing bytes"));
        }
        Ok(Self { account_id, verification, secret, issued_at, relays, device_hints })
    }

    /// `haven-friend:<base64url-nopad(binary)>` — standalone text form.
    pub fn encode_text(&self) -> String {
        format!("{}{}", SCHEME, data_encoding::BASE64URL_NOPAD.encode(&self.to_bytes()))
    }

    /// Inverse of [`Self::encode_text`].
    pub fn parse_text(s: &str) -> Result<Self> {
        let payload = s
            .trim()
            .strip_prefix(SCHEME)
            .ok_or(CoreError::BadLink("not a haven-friend: ticket"))?;
        let bytes = data_encoding::BASE64URL_NOPAD
            .decode(payload.as_bytes())
            .map_err(|_| CoreError::BadLink("friend ticket is not valid base64url"))?;
        Self::from_bytes(&bytes)
    }
}

// ── Blobs (drop + grant) ─────────────────────────────────────────────────────────────────────

fn derive32(secret: &[u8; 32], domain: &[u8]) -> [u8; 32] {
    let mut h = blake3::Hasher::new_keyed(secret);
    h.update(domain);
    *h.finalize().as_bytes()
}

fn seal_domain(kind: u8) -> &'static [u8] {
    if kind == KIND_DROP {
        SEAL_DROP_DOMAIN
    } else {
        SEAL_GRANT_DOMAIN
    }
}

fn blob_mac(secret: &[u8; 32], kind: u8, account: &[u8; 32], token: &[u8; 32], expires: u64, sealed: &[u8]) -> blake3::Hash {
    let mac_key = derive32(secret, MAC_DOMAIN);
    let mut h = blake3::Hasher::new_keyed(&mac_key);
    h.update(&[kind]);
    h.update(account);
    h.update(token);
    h.update(&expires.to_le_bytes());
    h.update(sealed);
    h.finalize()
}

/// Build one invite blob:
/// `magic(4)="HVI1" ‖ ver(1)=1 ‖ kind(1) ‖ account_id(32) ‖ token_id(32) ‖ expires(8 LE) ‖
/// lp(sealed) ‖ mac(32)` where `sealed = AES-256-GCM(derive(secret, kind-domain), payload)`
/// and the MAC is keyed by `derive(secret, mac-domain)` over everything between them.
fn blob_wire(ticket_secret: &[u8; 32], kind: u8, account: &[u8; 32], expires: u64, payload: &[u8]) -> Vec<u8> {
    let seal_key = derive32(ticket_secret, seal_domain(kind));
    wire_from_sealed(ticket_secret, kind, account, expires, &crypto::seal(&seal_key, payload))
}

fn wire_from_sealed(ticket_secret: &[u8; 32], kind: u8, account: &[u8; 32], expires: u64, sealed: &[u8]) -> Vec<u8> {
    let token = derive32(ticket_secret, ID_DOMAIN);
    let mut v = Vec::with_capacity(4 + 1 + 1 + 32 + 32 + 8 + 4 + sealed.len() + MAC_LEN);
    v.extend_from_slice(BLOB_MAGIC);
    v.push(BLOB_VERSION);
    v.push(kind);
    v.extend_from_slice(account);
    v.extend_from_slice(&token);
    v.extend_from_slice(&expires.to_le_bytes());
    lp(&mut v, sealed);
    v.extend_from_slice(blob_mac(ticket_secret, kind, account, &token, expires, sealed).as_bytes());
    v
}

/// The acceptor's sealed acceptance (their contact bundle + relays + roster wire, as the
/// platform assembles it) for the ticket's drop key.
pub fn invite_drop_wire(ticket: &FriendTicket, expires: u64, payload: &[u8]) -> Vec<u8> {
    blob_wire(&ticket.secret, KIND_DROP, &ticket.account_id, expires, payload)
}

/// The inviter's sealed approval grant (their full bundle + relay announces + circle grant)
/// for the ticket's grant key.
pub fn invite_grant_wire(ticket: &FriendTicket, expires: u64, payload: &[u8]) -> Vec<u8> {
    blob_wire(&ticket.secret, KIND_GRANT, &ticket.account_id, expires, payload)
}

/// A fresh random slot for one acceptance. The acceptor keeps it: re-sending the same request must
/// land on the same key.
pub fn new_slot() -> [u8; 32] {
    let mut s = [0u8; 32];
    OsRng.fill_bytes(&mut s);
    s
}

/// How long a drop or grant written `now` stays valid: the default lifetime counted from the moment
/// it is WRITTEN. It used to be counted from the day the link was made, with the WRITER's own
/// lifetime setting — so a request answering a link older than 30 days was born expired and every
/// relay refused it, although the inviter had set the link to live for a year. Whether a link is
/// still good is the inviter's call ([`FriendTicket::is_expired`]), not the blob's.
pub fn blob_expires(now: u64) -> u64 {
    now.saturating_add(DEFAULT_TTL_SECS)
}

/// The key that opens one copy of a request's content key: the owner's agreement and the link's
/// secret are both needed.
fn owner_key(link_secret: &[u8; 32], ephemeral: &[u8; 32], recipient: &[u8; 32], agreed: &[u8; 32]) -> [u8; 32] {
    let mut h = blake3::Hasher::new_keyed(link_secret);
    h.update(OWNER_DOMAIN);
    h.update(ephemeral);
    h.update(recipient);
    h.update(agreed);
    *h.finalize().as_bytes()
}

/// The acceptance drop, stored at `ticket.for_slot(slot).drop_key()`, that only the link's owner can
/// open. An ordinary drop of the per-friend ticket whose sealed field is
/// `"HVO1" ‖ ephemeral(32) ‖ n(1) ‖ AEAD(content key)*n ‖ AEAD(slot(32) ‖ payload)`, one copy of the
/// content key for the account and for each device the link names.
pub fn owner_drop_wire(ticket: &FriendTicket, slot: &[u8; 32], expires: u64, payload: &[u8]) -> Result<Vec<u8>> {
    let mut eph = [0u8; 32];
    OsRng.fill_bytes(&mut eph);
    let eph = XStaticSecret::from(eph);
    let eph_pub = XPublicKey::from(&eph).to_bytes();
    let content_key = new_slot(); // 32 fresh random bytes
    let copy = |to: &[u8; 32]| {
        let k = owner_key(&ticket.secret, &eph_pub, to, &node_agree(to, &eph)?);
        Some(crypto::seal(&k, &content_key))
    };
    let mut copies = vec![copy(&ticket.account_id).ok_or(CoreError::Crypto("friend ticket: unusable account id"))?];
    copies.extend(ticket.device_hints.iter().filter(|d| **d != ticket.account_id).take(MAX_OWNER_DEVICES).filter_map(copy));

    let mut body = Vec::with_capacity(SLOT_LEN + payload.len());
    body.extend_from_slice(slot);
    body.extend_from_slice(payload);
    let mut sealed = OWNER_MAGIC.to_vec();
    sealed.extend_from_slice(&eph_pub);
    sealed.push(copies.len() as u8);
    sealed.extend(copies.into_iter().flatten());
    sealed.extend_from_slice(&crypto::seal(&content_key, &body));
    let t = ticket.for_slot(slot);
    Ok(wire_from_sealed(&t.secret, KIND_DROP, &t.account_id, expires, &sealed))
}

/// Inviter: open a drop made by [`owner_drop_wire`] for `ticket` with any of my identities.
pub fn open_owner_drop(ticket: &FriendTicket, mine: &[&Identity], b: &[u8], now: u64) -> Result<([u8; 32], Vec<u8>)> {
    const NOT_MINE: CoreError = CoreError::Crypto("invite blob: not addressed to me");
    let h = parse_header(b)?;
    let mut r = Reader::new(h.sealed, WIRE);
    if r.take(4)? != OWNER_MAGIC {
        return Err(NOT_MINE);
    }
    let eph = r.array32()?;
    let n = r.u8()? as usize;
    if n > 1 + MAX_OWNER_DEVICES {
        return Err(NOT_MINE);
    }
    let copies = r.take(n * WRAP_LEN)?;
    let content_key: [u8; 32] = mine
        .iter()
        .find_map(|id| {
            let k = owner_key(&ticket.secret, &eph, &id.public().node_id_bytes(), &id.node_agreement(&eph)?);
            copies.chunks_exact(WRAP_LEN).find_map(|c| crypto::open(&k, c).ok())
        })
        .and_then(|k| k.try_into().ok())
        .ok_or(NOT_MINE)?;
    let mut body = crypto::open(&content_key, r.rest())?;
    if body.len() < SLOT_LEN {
        return Err(CoreError::Encoding("invite blob: no slot"));
    }
    let payload = body.split_off(SLOT_LEN);
    let slot: [u8; 32] = body.try_into().unwrap();
    // Everything around the sealed part: the right slot's key, the MAC only its owner can make, the expiry.
    open_header(&ticket.for_slot(&slot), false, &h, now)?;
    Ok((slot, payload))
}

/// AS WRITTEN BY 2.4.4 TEST BUILDS — kept to read theirs, and for tests of that. The drop for one
/// friend's slot, stored at `ticket.for_slot(slot).drop_key()`:
/// an ordinary drop of the per-friend ticket whose sealed field is `slot(32) ‖ AEAD`.
pub fn slot_drop_wire(ticket: &FriendTicket, slot: &[u8; 32], expires: u64, payload: &[u8]) -> Vec<u8> {
    let t = ticket.for_slot(slot);
    let mut sealed = slot.to_vec();
    sealed.extend_from_slice(&crypto::seal(&derive32(&t.secret, SEAL_DROP_DOMAIN), payload));
    wire_from_sealed(&t.secret, KIND_DROP, &t.account_id, expires, &sealed)
}

/// Inviter: open a blob found under its own prefix as a slot drop for `ticket`. Errors when it
/// belongs to another link, is a grant, is expired, or was altered.
pub fn open_slot_drop(ticket: &FriendTicket, b: &[u8], now: u64) -> Result<([u8; 32], Vec<u8>)> {
    let h = parse_header(b)?;
    let slot: [u8; 32] = h
        .sealed
        .get(..SLOT_LEN)
        .and_then(|s| s.try_into().ok())
        .ok_or(CoreError::Encoding("invite blob: no slot"))?;
    let t = ticket.for_slot(&slot);
    let sealed = open_header(&t, false, &h, now)?;
    Ok((slot, crypto::open(&derive32(&t.secret, SEAL_DROP_DOMAIN), &sealed[SLOT_LEN..])?))
}

/// One request found under the inviter's prefix, matched to the link it answers.
pub struct Answer {
    /// Index into the links given to [`open_answer`].
    pub link: usize,
    /// The friend's slot; `None` = the key a link's older-version friends share.
    pub slot: Option<[u8; 32]>,
    /// Their hello. Empty when the slot was cleared (answered and collected, or taken back).
    pub payload: Vec<u8>,
}

/// Inviter: which of my links does the blob stored at `key` answer, and what does it say? `None`
/// for a blob that answers none of them, sits at a key it does not belong to, is expired or altered.
/// `mine`: my account's identity, this device's, or both — whichever this device holds.
pub fn open_answer(links: &[FriendTicket], mine: &[&Identity], key: &str, blob: &[u8], now: u64) -> Option<Answer> {
    links.iter().enumerate().find_map(|(link, t)| {
        if t.drop_key() == key {
            return open_invite_blob(t, false, blob, now).ok().map(|payload| Answer { link, slot: None, payload });
        }
        let (slot, payload) = open_owner_drop(t, mine, blob, now).or_else(|_| open_slot_drop(t, blob, now)).ok()?;
        (t.for_slot(&slot).drop_key() == key).then_some(Answer { link, slot: Some(slot), payload })
    })
}

/// Parsed-but-unopened header fields (no secret required).
struct BlobHeader<'a> {
    kind: u8,
    account: [u8; 32],
    token: [u8; 32],
    expires: u64,
    sealed: &'a [u8],
    mac: &'a [u8],
}

fn parse_header(b: &[u8]) -> Result<BlobHeader<'_>> {
    let mut r = Reader::new(b, WIRE);
    if r.take(4)? != BLOB_MAGIC {
        return Err(CoreError::Encoding("invite blob: bad magic"));
    }
    if r.u8()? != BLOB_VERSION {
        return Err(CoreError::Encoding("invite blob: unsupported version"));
    }
    let kind = r.u8()?;
    if kind != KIND_DROP && kind != KIND_GRANT {
        return Err(CoreError::Encoding("invite blob: unknown kind"));
    }
    let account = r.array32()?;
    let token = r.array32()?;
    let expires = r.u64()?;
    let sealed = r.bytes_lp()?;
    let mac = r.take(MAC_LEN)?;
    if !r.rest().is_empty() {
        return Err(CoreError::Encoding("invite blob: trailing bytes"));
    }
    Ok(BlobHeader { kind, account, token, expires, sealed, mac })
}

/// RELAY-side structural check — everything a blind store can verify without the secret:
/// magic + version + known kind, the embedded account/token match the key path, not expired,
/// and within the size cap. The path being unguessable is the write authorization; this check
/// only keeps the lane from becoming generic storage.
pub fn verify_invite_blob_structure(
    b: &[u8],
    path_account: &[u8; 32],
    path_token: &[u8; 32],
    expect_grant: bool,
    now: u64,
) -> bool {
    if b.len() > MAX_INVITE_BLOB {
        return false;
    }
    match parse_header(b) {
        Ok(h) => {
            h.account == *path_account
                && h.token == *path_token
                && (h.kind == KIND_GRANT) == expect_grant
                && h.expires > now
        }
        Err(_) => false,
    }
}

/// Party-side open: full structural parse, token check against the ticket, constant-time MAC
/// verify, expiry, then AEAD open. `expect_grant` pins the direction — an acceptor polling for
/// the grant can never be fed its own drop back.
pub fn open_invite_blob(ticket: &FriendTicket, expect_grant: bool, b: &[u8], now: u64) -> Result<Vec<u8>> {
    let h = parse_header(b)?;
    let sealed = open_header(ticket, expect_grant, &h, now)?;
    crypto::open(&derive32(&ticket.secret, seal_domain(h.kind)), sealed)
}

/// Every check of [`open_invite_blob`] short of the AEAD; returns the authenticated sealed field.
fn open_header<'a>(ticket: &FriendTicket, expect_grant: bool, h: &BlobHeader<'a>, now: u64) -> Result<&'a [u8]> {
    if (h.kind == KIND_GRANT) != expect_grant {
        return Err(CoreError::Crypto("invite blob: wrong direction"));
    }
    if h.account != ticket.account_id {
        return Err(CoreError::Crypto("invite blob: wrong account"));
    }
    if h.token != ticket.token_id() {
        return Err(CoreError::Crypto("invite blob: wrong token"));
    }
    if h.expires <= now {
        return Err(CoreError::Crypto("invite blob: expired"));
    }
    let expect = blob_mac(&ticket.secret, h.kind, &h.account, &h.token, h.expires, h.sealed);
    // blake3::Hash == [u8; 32] is constant-time — no byte-by-byte oracle.
    let mac: [u8; 32] = h.mac.try_into().unwrap();
    if expect != blake3::Hash::from(mac) {
        return Err(CoreError::Crypto("invite blob: MAC mismatch"));
    }
    Ok(h.sealed)
}

/// Lowercase hex for 32-byte ids — the relay key form used across the mailbox.
fn hex32(b: &[u8; 32]) -> String {
    let mut s = String::with_capacity(64);
    for x in b {
        use std::fmt::Write;
        let _ = write!(s, "{x:02x}");
    }
    s
}

// ── Wire helpers (mirrored from enroll.rs, whose Reader is private) ─────────────────────────

// The wire cursor now lives in `crate::wire` — this module carried one of five
// byte-identical private copies, which is why the cursor-overflow guard had to be
// written five times. Only the error strings were ever module-specific, so those stay
// here as a tag and the cursor itself does not.
use crate::wire::{lp, Reader, WireTag};

const WIRE: WireTag = WireTag::new(
    "invite wire: unexpected end of input",
    "invite wire: length overflow",
    "invite wire: invalid utf-8",
);

#[cfg(test)]
mod tests {
    use super::*;
    use crate::identity::Identity;

    fn ticket() -> FriendTicket {
        let id = Identity::from_seed(&[7u8; 32]);
        FriendTicket {
            account_id: id.public().node_id_bytes(),
            verification: id.public().verification(),
            secret: [42u8; 32],
            issued_at: 1_000,
            relays: vec!["a".repeat(64), "b".repeat(64)],
            device_hints: vec![[9u8; 32]],
        }
    }

    #[test]
    fn ticket_roundtrips_binary_and_text() {
        let t = ticket();
        let back = FriendTicket::from_bytes(&t.to_bytes()).unwrap();
        assert_eq!(back.account_id, t.account_id);
        assert_eq!(back.verification, t.verification);
        assert_eq!(back.secret, t.secret);
        assert_eq!(back.issued_at, t.issued_at);
        assert_eq!(back.relays, t.relays);
        assert_eq!(back.device_hints, t.device_hints);
        let back2 = FriendTicket::parse_text(&t.encode_text()).unwrap();
        assert_eq!(back2.secret, t.secret);
    }

    #[test]
    fn ticket_rejects_trailing_bytes_and_wrong_scheme() {
        let t = ticket();
        let mut b = t.to_bytes();
        b.push(0);
        assert!(FriendTicket::from_bytes(&b).is_err());
        assert!(FriendTicket::parse_text("haven-enroll:AAAA").is_err());
    }

    #[test]
    fn expiry_arithmetic() {
        let t = ticket();
        assert!(!t.is_expired(1_000 + DEFAULT_TTL_SECS, DEFAULT_TTL_SECS));
        assert!(t.is_expired(1_001 + DEFAULT_TTL_SECS, DEFAULT_TTL_SECS));
        assert!(!t.is_expired(0, DEFAULT_TTL_SECS)); // skew: earlier than issued ≠ expired
    }

    #[test]
    fn drop_and_grant_roundtrip_and_stay_separate() {
        let t = ticket();
        let drop = invite_drop_wire(&t, 5_000, b"acceptance payload");
        let grant = invite_grant_wire(&t, 5_000, b"grant payload");
        assert_eq!(open_invite_blob(&t, false, &drop, 4_999).unwrap(), b"acceptance payload");
        assert_eq!(open_invite_blob(&t, true, &grant, 4_999).unwrap(), b"grant payload");
        // Direction confusion is rejected both ways.
        assert!(open_invite_blob(&t, true, &drop, 4_999).is_err());
        assert!(open_invite_blob(&t, false, &grant, 4_999).is_err());
    }

    #[test]
    fn tampered_mac_or_body_is_rejected() {
        let t = ticket();
        let mut b = invite_drop_wire(&t, 5_000, b"payload");
        let n = b.len();
        b[n - 1] ^= 1; // MAC tail
        assert!(open_invite_blob(&t, false, &b, 100).is_err());
        let mut b2 = invite_drop_wire(&t, 5_000, b"payload");
        b2[80] ^= 1; // inside the sealed region / header
        assert!(open_invite_blob(&t, false, &b2, 100).is_err());
    }

    #[test]
    fn wrong_secret_cannot_open() {
        let t = ticket();
        let b = invite_drop_wire(&t, 5_000, b"payload");
        let mut other = ticket();
        other.secret = [43u8; 32];
        assert!(open_invite_blob(&other, false, &b, 100).is_err());
    }

    #[test]
    fn expired_blob_is_rejected_by_both_sides() {
        let t = ticket();
        let b = invite_drop_wire(&t, 5_000, b"payload");
        assert!(open_invite_blob(&t, false, &b, 5_000).is_err());
        let tok = t.token_id();
        assert!(!verify_invite_blob_structure(&b, &t.account_id, &tok, false, 5_000));
    }

    #[test]
    fn relay_structural_check_needs_no_secret() {
        let t = ticket();
        let tok = t.token_id();
        let drop = invite_drop_wire(&t, 5_000, b"payload");
        assert!(verify_invite_blob_structure(&drop, &t.account_id, &tok, false, 100));
        // Wrong path token, wrong account, wrong direction, garbage: all refused.
        assert!(!verify_invite_blob_structure(&drop, &t.account_id, &[0u8; 32], false, 100));
        assert!(!verify_invite_blob_structure(&drop, &[0u8; 32], &tok, false, 100));
        assert!(!verify_invite_blob_structure(&drop, &t.account_id, &tok, true, 100));
        assert!(!verify_invite_blob_structure(b"HVI1garbage", &t.account_id, &tok, false, 100));
        let grant = invite_grant_wire(&t, 5_000, b"payload");
        assert!(verify_invite_blob_structure(&grant, &t.account_id, &tok, true, 100));
    }

    #[test]
    fn two_friends_on_one_link_get_their_own_slot_and_cannot_reach_each_others() {
        let t = ticket();
        let (s1, s2) = (new_slot(), new_slot());
        assert_ne!(s1, s2);
        let (t1, t2) = (t.for_slot(&s1), t.for_slot(&s2));
        // Distinct keys, and none of them the link's own (shared) one.
        assert_ne!(t1.drop_key(), t2.drop_key());
        assert_ne!(t1.drop_key(), t.drop_key());
        assert!(t1.drop_key().starts_with(&t.drop_key()[..13 + 64 + 1]), "still under the inviter's prefix");
        assert_eq!(t.for_slot(&s1).drop_key(), t1.drop_key(), "a re-send lands on the same key");
        // The inviter opens both with nothing but the link it made.
        let d1 = slot_drop_wire(&t, &s1, 5_000, b"one");
        let d2 = slot_drop_wire(&t, &s2, 5_000, b"two");
        assert_eq!(open_slot_drop(&t, &d1, 100).unwrap(), (s1, b"one".to_vec()));
        assert_eq!(open_slot_drop(&t, &d2, 100).unwrap(), (s2, b"two".to_vec()));
        // Each grant opens for its own friend and for nobody else holding the link.
        let g1 = invite_grant_wire(&t1, 5_000, b"yes");
        assert_eq!(open_invite_blob(&t1, true, &g1, 100).unwrap(), b"yes");
        assert!(open_invite_blob(&t2, true, &g1, 100).is_err());
        assert!(open_invite_blob(&t, true, &g1, 100).is_err());
    }

    #[test]
    fn slot_drops_pass_the_unchanged_relay_check() {
        let t = ticket();
        let slot = new_slot();
        let st = t.for_slot(&slot);
        let d = slot_drop_wire(&t, &slot, 5_000, &[7u8; 6_000]);
        assert!(verify_invite_blob_structure(&d, &st.account_id, &st.token_id(), false, 100));
        assert!(!verify_invite_blob_structure(&d, &t.account_id, &t.token_id(), false, 100), "not at the shared key");
        assert!(!d.windows(32).any(|w| w == t.secret || w == st.secret), "no secret rides in the clear");
    }

    #[test]
    fn the_largest_payload_fits_every_blob_and_the_relays_cap() {
        let t = ticket();
        let slot = new_slot();
        let st = t.for_slot(&slot);
        let body = vec![9u8; MAX_INVITE_PAYLOAD];
        let mut many = t.clone();
        many.device_hints = (1..=6u8).map(|i| Identity::from_seed(&[i; 32]).public().node_id_bytes()).collect();
        let widest = owner_drop_wire(&many, &slot, 5_000, &body).unwrap();
        assert!(verify_invite_blob_structure(&widest, &st.account_id, &st.token_id(), false, 100));
        assert!(verify_invite_blob_structure(&slot_drop_wire(&t, &slot, 5_000, &body), &st.account_id, &st.token_id(), false, 100));
        assert!(verify_invite_blob_structure(&invite_grant_wire(&st, 5_000, &body), &st.account_id, &st.token_id(), true, 100));
        let over = vec![9u8; MAX_INVITE_BLOB];
        assert!(!verify_invite_blob_structure(&slot_drop_wire(&t, &slot, 5_000, &over), &st.account_id, &st.token_id(), false, 100));
    }

    #[test]
    fn slot_drops_refuse_forgery_replay_elsewhere_and_expiry() {
        let t = ticket();
        let slot = new_slot();
        let d = slot_drop_wire(&t, &slot, 5_000, b"hello");
        assert!(open_slot_drop(&t, &d, 5_000).is_err(), "expired");
        let mut other = ticket();
        other.secret = [43u8; 32];
        assert!(open_slot_drop(&other, &d, 100).is_err(), "another link's request");
        // Any altered byte is refused: header, slot, body, MAC — and so is a later expiry.
        for i in 0..d.len() {
            let mut b = d.clone();
            b[i] ^= 1;
            assert!(open_slot_drop(&t, &b, 100).is_err(), "byte {i}");
        }
        assert!(open_slot_drop(&t, &d[..d.len() - 1], 100).is_err());
        assert!(open_slot_drop(&t, b"HVI1", 100).is_err());
        // The two drop shapes and the grant never open as one another.
        assert!(open_slot_drop(&t, &invite_drop_wire(&t, 5_000, &[1u8; 64]), 100).is_err());
        assert!(open_slot_drop(&t, &invite_grant_wire(&t.for_slot(&slot), 5_000, &[1u8; 64]), 100).is_err());
        assert!(open_invite_blob(&t, false, &d, 100).is_err());
        assert!(open_slot_drop(&t, &invite_drop_wire(&t, 5_000, b""), 100).is_err(), "shorter than a slot");
    }

    #[test]
    fn an_answer_is_matched_to_its_link_and_its_key() {
        let mut second = ticket();
        second.secret = [77u8; 32];
        let links = [ticket(), second];
        let slot = new_slot();
        let (key, d) = (links[1].for_slot(&slot).drop_key(), slot_drop_wire(&links[1], &slot, 5_000, b"hi"));
        let a = open_answer(&links, &[], &key, &d, 100).unwrap();
        assert_eq!((a.link, a.slot, a.payload), (1, Some(slot), b"hi".to_vec()));
        let old = invite_drop_wire(&links[0], 5_000, b"old app");
        let a = open_answer(&links, &[], &links[0].drop_key(), &old, 100).unwrap();
        assert_eq!((a.link, a.slot, a.payload), (0, None, b"old app".to_vec()));
        // A copy moved to another key is not a second request; an unknown link's is none at all.
        assert!(open_answer(&links, &[], &links[1].for_slot(&new_slot()).drop_key(), &d, 100).is_none());
        assert!(open_answer(&links, &[], &links[1].drop_key(), &d, 100).is_none());
        assert!(open_answer(&links[..1], &[], &key, &d, 100).is_none());
        assert!(open_answer(&links, &[], &key, &d, 5_000).is_none());
        assert!(open_answer(&[], &[], &key, &d, 100).is_none());
    }

    #[test]
    fn a_request_answering_an_old_link_is_not_born_expired() {
        let t = ticket();
        let now = t.issued_at + 200 * 24 * 3600; // a link set to live for a year, used after 200 days
        let d = slot_drop_wire(&t, &new_slot(), blob_expires(now), b"hi");
        assert!(open_slot_drop(&t, &d, now + 29 * 24 * 3600).is_ok());
        assert!(open_slot_drop(&t, &d, now + 31 * 24 * 3600).is_err());
        assert_eq!(blob_expires(u64::MAX), u64::MAX);
    }

    fn me() -> Identity {
        Identity::from_seed(&[7u8; 32])
    }

    #[test]
    fn a_request_opens_for_the_links_owner_and_for_nobody_else_holding_the_link() {
        let (t, slot) = (ticket(), new_slot());
        let d = owner_drop_wire(&t, &slot, 5_000, b"Mum, 41, likes boats").unwrap();
        let key = t.for_slot(&slot).drop_key();
        let a = open_answer(&[t.clone()], &[&me()], &key, &d, 100).unwrap();
        assert_eq!((a.slot, a.payload), (Some(slot), b"Mum, 41, likes boats".to_vec()));
        // Everything the link gives: its secret, and so every key derived from it alone.
        let other = Identity::from_seed(&[8u8; 32]);
        assert!(open_answer(&[t.clone()], &[], &key, &d, 100).is_none());
        assert!(open_answer(&[t.clone()], &[&other], &key, &d, 100).is_none());
        assert!(open_slot_drop(&t, &d, 100).is_err() && open_invite_blob(&t, false, &d, 100).is_err());
        // Nor does the blob give away the slot, which would open the answer.
        assert!(!d.windows(32).any(|w| w == slot));
        // The owner's keys without the link's secret: another link of mine, or a blob from nowhere.
        let mut t2 = t.clone();
        t2.secret = [43u8; 32];
        assert!(open_owner_drop(&t2, &[&me()], &d, 100).is_err());
        // Two requests never look alike, even the same one twice.
        assert_ne!(d, owner_drop_wire(&t, &slot, 5_000, b"Mum, 41, likes boats").unwrap());
    }

    #[test]
    fn a_linked_device_that_made_the_link_opens_the_request_with_its_own_key() {
        let phone = Identity::from_seed(&[21u8; 32]);
        let mut t = ticket();
        t.device_hints = vec![[0u8; 32], t.account_id, phone.public().node_id_bytes()]; // one is no key at all
        let slot = new_slot();
        let d = owner_drop_wire(&t, &slot, 5_000, b"hi").unwrap();
        assert_eq!(open_owner_drop(&t, &[&phone], &d, 100).unwrap(), (slot, b"hi".to_vec()));
        assert_eq!(open_owner_drop(&t, &[&phone, &me()], &d, 100).unwrap().1, b"hi");
    }

    #[test]
    fn an_owner_sealed_request_refuses_every_changed_byte_and_wrong_place() {
        let (t, slot) = (ticket(), new_slot());
        let d = owner_drop_wire(&t, &slot, 5_000, b"hi").unwrap();
        for i in 0..d.len() {
            let mut bad = d.clone();
            bad[i] ^= 1;
            assert!(open_owner_drop(&t, &[&me()], &bad, 100).is_err(), "byte {i}");
        }
        for n in 0..d.len() {
            assert!(open_owner_drop(&t, &[&me()], &d[..n], 100).is_err());
        }
        assert!(open_owner_drop(&t, &[&me()], &d, 5_000).is_err(), "expired");
        assert!(open_answer(&[t.clone()], &[&me()], &t.for_slot(&new_slot()).drop_key(), &d, 100).is_none());
        // An ephemeral key that makes the agreement predictable is refused, not used.
        assert!(me().node_agreement(&[0u8; 32]).is_none());
        let mut weak = [0u8; 32];
        weak[0] = 1;
        assert!(owner_drop_wire(&FriendTicket { account_id: weak, ..t }, &slot, 5_000, b"").is_err());
    }

    #[test]
    fn keys_are_stable_and_path_shaped() {
        let t = ticket();
        let dk = t.drop_key();
        assert!(dk.starts_with("haven/invite/"));
        assert_eq!(dk.split('/').count(), 4);
        assert_eq!(t.grant_key(), format!("{dk}.grant"));
        // Token id reveals nothing secret-shaped and is stable.
        assert_eq!(t.token_id(), ticket().token_id());
        assert_ne!(t.token_id(), t.secret);
    }
}
