//! The Haven agent: a headless, always-on, seedless linked device of one Haven account that posts to its
//! circles when told to, over a small authenticated HTTP API. The contract is `docs/HAVEN-AGENT.md`.

pub mod auth;
pub mod enginebox;
pub mod http;
pub mod journal;
pub mod logging;
pub mod media;
pub mod multipart;
pub mod ratelimit;
pub mod service;
pub mod tls;

#[cfg(test)]
mod tests_http;

#[cfg(test)]
mod tests_engine;
