//! A video post reaches friends once they can play it (Apple `HeldPosts.swift`).
//!
//! Announcing at once told everyone about a video that could take any length of time to arrive, and
//! they gave up on it. Until every video in a post is on a relay somebody else can read, the post goes
//! to my own devices alone and the core keeps it out of every bundle a friend can get
//! (`set_held_events`). The author sees it at once, with how far the upload has come.

use serde::{Deserialize, Serialize};

use super::*;

/// One post waiting for its video. Kept in the prefs: it must survive the app closing.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct HeldPost {
    pub event_id: String,
    pub circle_id: String,
    /// The sealed event, exactly as authored (base64).
    pub env: String,
    pub body: String,
    pub media: Vec<String>,
    pub story: bool,
}

/// What the page shows under a post that is waiting.
#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct HeldStatus {
    pub id: String,
    /// 0…1 across the post's videos, or `None` while nothing can be measured yet.
    pub fraction: Option<f64>,
}

/// The videos of a post: what friends need before it is worth telling them.
pub(crate) fn videos_of(media: &[String]) -> Vec<String> {
    media.iter().filter(|r| crate::localmedia::is_video(r)).cloned().collect()
}

/// May friends be told now? A circle with no relay has nothing to wait for.
pub(crate) fn watchable(videos: &[String], circle_has_relay: bool, on_readable_relay: impl Fn(&str) -> bool) -> bool {
    !circle_has_relay || videos.iter().all(|r| on_readable_relay(r))
}

impl Engine {
    /// Is a video (or any other blob) somewhere another person can read it? My own relay counts only when it is the
    /// circle's one relay: writing to it is a local copy.
    pub(super) fn video_readable(&self, reference: &str, circle_id: &str) -> bool {
        let own = self.own_hosted_relay_hex();
        let own_is_the_relay = !own.is_empty() && self.circle_relay_hexes(circle_id) == [own.clone()];
        let suffix = format!("|{reference}");
        self.dyn_state
            .lock()
            .media_backed_up
            .iter()
            .any(|k| k.strip_suffix(&suffix).is_some_and(|dest| own_is_the_relay || dest != own))
    }

    fn friends_can_watch(&self, media: &[String], circle_id: &str) -> bool {
        let has_relay = !self.circle_relay_hexes(circle_id).is_empty();
        watchable(&videos_of(media), has_relay, |r| self.video_readable(r, circle_id))
    }

    /// Tell the core which posts no bundle may hand to a friend yet. Called on every change and at
    /// start, before anything can export.
    pub(crate) fn sync_held_events(&self) {
        let ids = self.prefs.lock().held_posts.iter().map(|h| h.event_id.clone()).collect();
        self.social.set_held_events(ids);
    }

    /// Send a new post or message: at once, or to my own devices now and everyone else when the
    /// video in it can be played.
    pub(super) fn announce_post(self: &Arc<Self>, circle_id: &str, env: &[u8], post_id: Option<String>, body: &str, media: &[String], story: bool) {
        let banner = Self::post_banner(&self.circle_name(circle_id), circle_id, body, media, story);
        let hold = !videos_of(media).is_empty() && !self.friends_can_watch(media, circle_id);
        let Some(id) = post_id.clone().filter(|p| hold && !p.is_empty()) else {
            self.after_author_with_media(circle_id, env, Some(banner), post_id, media);
            return;
        };
        {
            let mut p = self.prefs.lock();
            p.held_posts.retain(|h| h.event_id != id);
            p.held_posts.push(HeldPost {
                event_id: id,
                circle_id: circle_id.to_string(),
                env: base64::engine::general_purpose::STANDARD.encode(env),
                body: body.to_string(),
                media: media.to_vec(),
                story,
            });
            let _ = p.save(&self.paths);
        }
        self.sync_held_events();
        self.send_to_my_own_devices_only(circle_id, env);
    }

    pub(crate) fn post_banner(circle_name: &str, circle_id: &str, body: &str, media: &[String], story: bool) -> haven_p2p::pushbanner::BannerCopy {
        let refs: Vec<&str> = media.iter().map(|s| s.as_str()).collect();
        haven_p2p::pushbanner::for_post(circle_id, circle_name, body, &refs, story)
    }

    /// Take a post out of the wait. Returns it once, so it is announced once.
    fn take_held(&self, event_id: &str) -> Option<HeldPost> {
        let taken = {
            let mut p = self.prefs.lock();
            let i = p.held_posts.iter().position(|h| h.event_id == event_id)?;
            let h = p.held_posts.remove(i);
            let _ = p.save(&self.paths);
            h
        };
        self.sync_held_events();
        Some(taken)
    }

    /// A post I took back is never announced.
    pub(super) fn drop_held(&self, event_id: &str) {
        let _ = self.take_held(event_id);
    }

    /// Announce whatever friends can play now. Run when an upload lands and on the heartbeat.
    pub(crate) fn release_watchable_posts(self: &Arc<Self>) {
        let waiting = self.prefs.lock().held_posts.clone();
        for h in waiting {
            if !self.friends_can_watch(&h.media, &h.circle_id) {
                continue;
            }
            let Some(h) = self.take_held(&h.event_id) else { continue };
            let Ok(env) = base64::engine::general_purpose::STANDARD.decode(&h.env) else { continue };
            let banner = Self::post_banner(&self.circle_name(&h.circle_id), &h.circle_id, &h.body, &h.media, h.story);
            self.after_author_with_media(&h.circle_id, &env, Some(banner), Some(h.event_id), &h.media);
        }
    }

    /// Is this one of the blobs of a post friends have not been told about?
    pub(super) fn is_held_media(&self, reference: &str) -> bool {
        self.prefs.lock().held_posts.iter().any(|h| h.media.iter().any(|m| m.contains(reference)))
    }

    /// For the page: each waiting post and how far its videos have got.
    pub fn held_status(&self) -> Vec<HeldStatus> {
        let waiting = self.prefs.lock().held_posts.clone();
        waiting
            .into_iter()
            .map(|h| {
                let videos = videos_of(&h.media);
                let parts: Vec<Option<f64>> = videos
                    .iter()
                    .map(|r| if self.video_readable(r, &h.circle_id) { Some(1.0) } else { self.upload_fraction(r) })
                    .collect();
                let fraction = parts
                    .iter()
                    .any(|p| p.is_some())
                    .then(|| parts.iter().map(|p| p.unwrap_or(0.0)).sum::<f64>() / parts.len().max(1) as f64);
                HeldStatus { id: h.event_id, fraction }
            })
            .collect()
    }

    /// How far the furthest upload of a chunked blob has got.
    fn upload_fraction(&self, reference: &str) -> Option<f64> {
        let st = self.dyn_state.lock();
        let total = *st.upload_totals.get(reference)?;
        let suffix = format!("|{reference}");
        let done = st
            .media_upload_progress
            .iter()
            .filter(|(k, _)| k.ends_with(&suffix))
            .filter_map(|(_, v)| crate::mediaresume::PartRecord::decode(v).map(|r| r.done()))
            .max()
            .unwrap_or(0);
        (total > 0).then(|| (done as f64 / total as f64).min(1.0))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn friends_are_told_only_once_every_video_can_be_played() {
        let videos = videos_of(&["img_a".into(), "vid_b".into(), "poster:vid_b:img_c".into(), "v:old".into()]);
        assert_eq!(videos, vec!["vid_b".to_string(), "v:old".to_string()]);
        assert!(!watchable(&videos, true, |_| false));
        assert!(!watchable(&videos, true, |r| r == "vid_b"));
        assert!(watchable(&videos, true, |_| true));
        assert!(watchable(&videos, false, |_| false), "no relay: nothing to wait for");
        assert!(watchable(&[], true, |_| false));
    }
}
