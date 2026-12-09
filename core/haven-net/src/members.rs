//! Who may use the relay's DERP fabric and call hairpin: circle members and their devices.
//!
//! The relay already knows the member and device ids of the circles it serves (that is how it
//! gates the mailbox). The same set answers "may this node id use the packet relay?" — nothing new
//! is stored, and nothing is logged: a refused connection is simply closed.
//!
//! Two transports prove the node id differently:
//! * DERP (iroh-relay): the handshake itself proves the client holds the node key, so the id is
//!   authenticated before the check runs.
//! * Call hairpin (WebSocket): the join carries an Ed25519 signature by the node key over the
//!   session, both ids and a timestamp ([`crate::ws_hairpin::join_signature`]).
//!
//! The check is a process-wide hook set by the hosted relay ([`set_global`]); a DERP or hairpin
//! started before any relay is hosted refuses everyone until it is. An operator who runs a fully
//! public fabric on purpose can switch the check off with [`set_open`] (`--derp-open`).

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

/// Answers "is this lowercase-hex node id a member or device this relay serves?".
pub type MemberCheck = Arc<dyn Fn(&str) -> bool + Send + Sync>;

static GLOBAL: Mutex<Option<MemberCheck>> = Mutex::new(None);
static OPEN: AtomicBool = AtomicBool::new(false);

/// Install (or clear) the process-wide membership check. The hosted relay does this when it starts.
pub fn set_global(check: Option<MemberCheck>) {
    *GLOBAL.lock().unwrap_or_else(|p| p.into_inner()) = check;
}

/// Operator opt-out: let any node id use DERP and the hairpin. Off by default.
pub fn set_open(open: bool) {
    OPEN.store(open, Ordering::Release);
}

pub fn is_open() -> bool {
    OPEN.load(Ordering::Acquire)
}

/// Where a server gets its answer.
#[derive(Clone, Default)]
pub enum Gate {
    /// The process-wide check (default); refuses everyone while none is installed.
    #[default]
    Global,
    /// A fixed check (tests, embedders).
    Fixed(MemberCheck),
    /// No check at all.
    Open,
}

impl Gate {
    pub fn allows(&self, node_hex: &str) -> bool {
        match self {
            Gate::Open => true,
            Gate::Fixed(c) => c(node_hex),
            Gate::Global => {
                if is_open() {
                    return true;
                }
                let check = GLOBAL.lock().unwrap_or_else(|p| p.into_inner()).clone();
                check.is_some_and(|c| c(node_hex))
            }
        }
    }
}

impl std::fmt::Debug for Gate {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Gate::Global => "Gate::Global",
            Gate::Fixed(_) => "Gate::Fixed",
            Gate::Open => "Gate::Open",
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fixed_and_open_gates() {
        let g = Gate::Fixed(Arc::new(|p| p == "aa"));
        assert!(g.allows("aa"));
        assert!(!g.allows("bb"));
        assert!(Gate::Open.allows("anyone"));
    }
}
