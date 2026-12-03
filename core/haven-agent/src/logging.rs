//! The agent's log. It writes a few fixed lines about what the process is doing and NEVER the content of a
//! request: no post text, media, key, token, header or request body. The engine's own `log` output is
//! dropped (it is written for a person looking at their own app, and may name circles or people); set
//! `HAVEN_AGENT_ENGINE_LOG=1` to see it while debugging on your own machine.

use std::io::Write;

pub struct AgentLog {
    pub engine: bool,
}

impl log::Log for AgentLog {
    fn enabled(&self, m: &log::Metadata) -> bool {
        m.target().starts_with("haven_agent") || (self.engine && m.target().starts_with("haven"))
    }
    fn log(&self, r: &log::Record) {
        if self.enabled(r.metadata()) {
            let _ = writeln!(std::io::stderr(), "haven-agent {} {}", r.level(), r.args());
        }
    }
    fn flush(&self) {}
}

pub fn init() {
    let engine = std::env::var("HAVEN_AGENT_ENGINE_LOG").is_ok_and(|v| v == "1");
    let logger: &'static AgentLog = Box::leak(Box::new(AgentLog { engine }));
    let _ = log::set_logger(logger);
    log::set_max_level(log::LevelFilter::Info);
}
