//! An alert follows its content, never the other way round.
//!
//! The wake that makes a friend's phone sound used to leave the moment something was authored, while
//! the event itself was still on its way to the relay. A reaction, a comment or a message was
//! announced before the phone could fetch it, so opening the alert showed a post without it. Members
//! are now woken once the event is in the circle's mailbox and, for a post with photos or a voice note,
//! once there is something of each to look at. (A video holds the whole post: `heldposts.rs`.)
//!
//! The wait is bounded: after [`ALERT_HOLD`] the alert goes out anyway. The event may have reached them
//! by another path (live, nearby), and an alert that came a little early beats one that never comes.
//! Apple `AlertHold.swift` / Android `AlertHold.kt` parity.

use std::sync::Arc;
use std::time::Duration;

use super::*;

/// The longest an alert waits for its content.
pub(crate) const ALERT_HOLD: Duration = if cfg!(test) { Duration::from_secs(3) } else { Duration::from_secs(20) };
/// How often a waiting alert looks again for its media.
const MEDIA_LOOK: Duration = Duration::from_millis(250);

/// For each thing a post shows, the refs that would let someone see it: itself or any small companion
/// of it. Videos are left out (their post is held until they can be played), and so is anything that
/// carries no bytes, like a location.
pub(crate) fn first_looks(media: &[String]) -> Vec<Vec<String>> {
    let companions: Vec<(&str, &str)> = media
        .iter()
        .filter_map(|r| {
            Engine::parse_preview_marker(r)
                .or_else(|| Engine::parse_thumb_marker(r))
                .or_else(|| haven_p2p::mediavariants::parse_poster(r))
        })
        .collect();
    haven_p2p::mediavariants::display_refs(media)
        .into_iter()
        .filter(|r| !LocalMedia::is_synthetic(r) && !crate::localmedia::is_video(r))
        .filter(|r| !companions.iter().any(|(_, c)| *c == r.as_str()))
        .map(|r| {
            let mut any = vec![r.clone()];
            any.extend(companions.iter().filter(|(content, _)| *content == r.as_str()).map(|(_, c)| c.to_string()));
            any
        })
        .collect()
}

/// The item of a circle to alert about: the newest one from someone else. One that was taken back is
/// never it, and when the newest was announced and then taken back, neither is the older one behind it.
pub(crate) fn newest_news<'a>(feed: &'a [haven_ffi::FeedItemFfi], announced: impl Fn(&str) -> bool) -> Option<&'a haven_ffi::FeedItemFfi> {
    let inbound = || feed.iter().filter(|i| !i.is_me);
    let last = inbound().max_by_key(|i| i.created_at)?;
    if !last.unsent {
        return Some(last);
    }
    if announced(&last.id) {
        return None;
    }
    inbound().filter(|i| !i.unsent).max_by_key(|i| i.created_at)
}

impl Engine {
    /// Is there a mailbox this circle's events are uploaded to? With none there is nothing to wait for.
    /// The same set `upload_event` writes to.
    pub(super) fn has_mailbox(&self, circle_id: &str) -> bool {
        self.ensure_relay_scope(circle_id);
        let p = self.prefs.lock();
        p.s3.is_some()
            || !p.active_relays_for(circle_id).is_empty()
            || (!p.relays.contains_key(circle_id) && !p.fallback_relays_for(circle_id).is_empty())
    }

    /// Wait until friends can see what an alert is about, or until the hold is spent. `landed` is told
    /// when the event is in the mailbox.
    pub(super) async fn hold_alert(&self, circle_id: &str, landed: Arc<tokio::sync::Notify>, looks: Vec<Vec<String>>) {
        if !self.has_mailbox(circle_id) {
            return;
        }
        let ready = async {
            landed.notified().await;
            while !looks.iter().all(|any| any.iter().any(|r| self.video_readable(r, circle_id))) {
                crate::rt::sleep(MEDIA_LOOK).await;
            }
        };
        if crate::rt::timeout(ALERT_HOLD, ready).await.is_err() {
            log::info!("alert for {} went out before its content was confirmed on a relay", &circle_id.chars().take(16).collect::<String>());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_alert_waits_for_one_look_at_each_picture() {
        let media: Vec<String> = ["img_a", "thumb:img_a:img_t", "preview:img_a:img_p", "img_b", "geo:1,2", "vid_c", "poster:vid_c:img_s", "img_s"]
            .into_iter()
            .map(String::from)
            .collect();
        assert_eq!(first_looks(&media), vec![vec!["img_a".to_string(), "img_t".into(), "img_p".into()], vec!["img_b".to_string()]]);
        assert!(first_looks(&[]).is_empty(), "a reaction, a comment, a text: nothing but the event");
    }

    #[test]
    fn what_was_taken_back_is_never_the_news() {
        let item = |id: &str, created_at: u64, unsent: bool, is_me: bool| haven_ffi::FeedItemFfi {
            id: id.into(),
            author_short: "aaaaaaaa".into(),
            is_me,
            created_at,
            body: "x".into(),
            media: vec![],
            music: None,
            edited: false,
            unsent,
            story: false,
            mute_video: false,
            comments: vec![],
            reactions: vec![],
            poll: None,
        };
        let pick = |feed: &[haven_ffi::FeedItemFfi], told: &str| newest_news(feed, |id| id == told).map(|i| i.id.clone());
        assert_eq!(pick(&[item("a", 1, false, false), item("b", 2, false, false), item("me", 3, false, true)], "").as_deref(), Some("b"));
        let gone = [item("a", 1, false, false), item("b", 2, true, false)];
        assert_eq!(pick(&gone, "").as_deref(), Some("a"), "b came and went unseen: a is still news");
        assert_eq!(pick(&gone, "b"), None, "b was announced, then taken back: a is not news now");
        assert_eq!(pick(&gone[1..], ""), None);
    }
}
