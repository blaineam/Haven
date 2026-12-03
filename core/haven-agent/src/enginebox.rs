//! The real Haven behind the agent: a seedless `haven-client` Engine with a data directory of its own.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use haven_client::engine::Engine;
use haven_client::store::Paths;

use crate::service::{Attach, Circle, PostError, Poster};

pub struct EnginePoster {
    pub engine: Arc<Engine>,
    tmp: PathBuf,
}

/// Make the data directory private (0700) and its secrets files 0600. The device key lives in
/// `device-roster.json` and the granted account material in `seedless.json`, as on every Haven desktop.
pub fn harden(dir: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
        if let Ok(rd) = std::fs::read_dir(dir) {
            for e in rd.flatten() {
                let p = e.path();
                if p.is_file() {
                    let _ = std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o600));
                }
            }
        }
    }
    #[cfg(not(unix))]
    let _ = dir;
}

pub fn paths(dir: &Path) -> Paths {
    Paths { base: dir.to_path_buf(), root: dir.to_path_buf() }
}

impl EnginePoster {
    pub fn new(engine: Arc<Engine>, dir: &Path) -> Self {
        let tmp = dir.join("tmp");
        let _ = std::fs::remove_dir_all(&tmp); // anything left by a crash
        let _ = std::fs::create_dir_all(&tmp);
        harden(&tmp);
        Self { engine, tmp }
    }

    fn short(hex: &str) -> String {
        hex.chars().take(8).collect()
    }
}

impl Poster for EnginePoster {
    fn ready(&self) -> bool {
        let (seedless, linked, _) = self.engine.seedless_status();
        seedless && linked && self.engine.started()
    }

    fn circles(&self) -> Vec<Circle> {
        self.engine
            .feed_circles()
            .into_iter()
            .filter(|c| !c.id.starts_with("dm:") && !c.id.starts_with("gdm:"))
            .map(|c| Circle { id: c.id, name: c.name, members: c.member_count })
            .collect()
    }

    fn author(&self, circle: &str, text: &str, attach: Option<&Attach>, ts: u64) -> Result<String, PostError> {
        if !self.circles().iter().any(|c| c.id == circle) {
            return Err(PostError::NoCircle);
        }
        let mut media = Vec::new();
        if let Some(a) = attach {
            let reference = if a.kind.is_video() {
                // A video is sealed file to file, so it is never held twice in memory.
                let path = self.tmp.join(format!("up-{ts}.mp4"));
                std::fs::write(&path, &a.bytes).map_err(|e| PostError::Failed(e.to_string()))?;
                let r = self.engine.add_local_media_file(circle, &path.to_string_lossy(), true);
                let _ = std::fs::remove_file(&path);
                r.ok_or_else(|| PostError::Failed("could not seal the video".into()))?
            } else {
                self.engine.add_local_media(circle, &a.bytes, false)
            };
            media.push(reference.clone());
            if !a.kind.is_video() {
                if let Some(preview) = self.engine.mint_preview(circle, &a.bytes) {
                    media.push(format!("preview:{reference}:{preview}"));
                }
            }
        }
        self.engine.post_with_ts(circle, text.to_string(), media, ts).map_err(|e| {
            let low = e.to_lowercase();
            if low.contains("not a member") || low.contains("not in") || low.contains("unauthor") {
                PostError::NotMember
            } else {
                PostError::Failed(e)
            }
        })
    }

    fn find(&self, circle: &str, ts: u64) -> Option<String> {
        self.engine.authored_post_id(circle, ts)
    }

    fn flush(&self) {
        self.engine.flush_state();
    }

    fn device_name(&self) -> String {
        haven_client::roster::DeviceRoster::device_name()
    }

    fn account(&self) -> String {
        Self::short(&self.engine.node_id_hex())
    }
}
