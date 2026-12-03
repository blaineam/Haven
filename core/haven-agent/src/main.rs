//! `haven-agent`: link it once to your Haven account, make a token, run it. See `docs/HAVEN-AGENT.md`.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use haven_agent::auth::TokenStore;
use haven_agent::enginebox::{harden, paths, EnginePoster};
use haven_agent::http::{check_bind, Server};
use haven_agent::journal::Journal;
use haven_agent::service::Service;
use haven_client::engine::Engine;

const USAGE: &str = "haven-agent: a Haven device that posts to your circles for another program.

  haven-agent link <haven-enroll: code> [--name NAME]   link this computer to your Haven account (once)
  haven-agent token new                                 make the access token (shown once; replaces the old one)
  haven-agent run [--listen 127.0.0.1:8787] [--tls-cert FILE --tls-key FILE]
  haven-agent status

The data folder is HAVEN_AGENT_DATA, or the platform's application-data folder under HavenAgent.
It holds this device's key: keep it private and back it up like any key.";

fn data_dir() -> PathBuf {
    std::env::var("HAVEN_AGENT_DATA")
        .ok()
        .filter(|d| !d.trim().is_empty())
        .map(PathBuf::from)
        .or_else(|| dirs::data_dir().map(|d| d.join("HavenAgent")))
        .unwrap_or_else(|| PathBuf::from("HavenAgent"))
}

fn now() -> (u64, u64) {
    let d = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default();
    (d.as_secs(), d.as_millis() as u64)
}

fn flag(args: &[String], name: &str) -> Option<String> {
    args.iter().position(|a| a == name).and_then(|i| args.get(i + 1).cloned())
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let dir = data_dir();
    if std::fs::create_dir_all(&dir).is_err() {
        eprintln!("cannot create {}", dir.display());
        std::process::exit(1);
    }
    harden(&dir);
    // The engine finds its files through this variable (the same switch Haven's QA uses for a scratch
    // instance), so the agent never touches the data of a Haven app on the same computer.
    std::env::set_var("HAVEN_DESKTOP_DATA", &dir);
    // The name this device shows in Haven's device list: given when linking, remembered after.
    let name_file = dir.join("device-name.txt");
    if let Some(name) = flag(&args, "--name") {
        let _ = std::fs::write(&name_file, &name);
    }
    if let Ok(name) = std::fs::read_to_string(&name_file) {
        std::env::set_var("HAVEN_DEVICE_NAME", name.trim());
    }
    haven_agent::logging::init();
    let code = match args.first().map(String::as_str) {
        Some("token") if args.get(1).map(String::as_str) == Some("new") => token_new(&dir),
        Some("status") => status(&dir),
        Some("link") => match args.get(1) {
            Some(ticket) if !ticket.starts_with("--") => run_async(link(&dir, ticket.clone())),
            _ => usage(),
        },
        Some("run") => run_async(run(&dir, args)),
        _ => usage(),
    };
    std::process::exit(code);
}

fn usage() -> i32 {
    eprintln!("{USAGE}");
    2
}

fn run_async(f: impl std::future::Future<Output = Result<(), String>>) -> i32 {
    let rt = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("cannot start: {e}");
            return 1;
        }
    };
    haven_client::rt::set_runtime(rt.handle().clone());
    match rt.block_on(f) {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("haven-agent: {e}");
            1
        }
    }
}

fn token_new(dir: &std::path::Path) -> i32 {
    match TokenStore::new(dir).create(now().0) {
        Ok(t) => {
            // The only place the token is ever shown. It is stored as a hash.
            println!("{t}");
            eprintln!("This is your access token. It is shown once and cannot be shown again. Paste it into Shoutfetti now. Any earlier token no longer works.");
            0
        }
        Err(e) => {
            eprintln!("cannot make a token: {e}");
            1
        }
    }
}

fn status(dir: &std::path::Path) -> i32 {
    let p = paths(dir);
    let s = haven_client::roster::Seedless::load(&p);
    println!("data folder:  {}", dir.display());
    println!("linked:       {}", if s.linked { "yes" } else { "no (run: haven-agent link <code>)" });
    println!("token:        {}", if TokenStore::new(dir).exists() { "made" } else { "not made (run: haven-agent token new)" });
    0
}

async fn link(dir: &std::path::Path, ticket: String) -> Result<(), String> {
    let p = paths(dir);
    if haven_client::roster::Seedless::load(&p).linked {
        return Err("this agent is already linked. To link it to another account, use an empty HAVEN_AGENT_DATA folder.".into());
    }
    haven_client::engine::onboard_seedless(&ticket)?;
    harden(dir);
    let engine = Engine::new_seedless(p).map_err(|e| e.to_string())?;
    engine.start().await;
    eprintln!("Asked your Haven account to link this computer. On a device that holds your account, open Settings → Devices and approve it. Waiting up to 10 minutes.");
    for _ in 0..1200 {
        if engine.seedless_status().1 {
            engine.flush_state();
            harden(dir);
            eprintln!("Linked. Now make a token (haven-agent token new) and start the agent (haven-agent run).");
            return Ok(());
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    Err("the link was not approved in time. Make a fresh code and try again.".into())
}

async fn run(dir: &std::path::Path, args: Vec<String>) -> Result<(), String> {
    let p = paths(dir);
    if !haven_client::roster::Seedless::load(&p).linked {
        return Err("not linked yet: run `haven-agent link <code>` first".into());
    }
    let tokens = TokenStore::new(dir);
    if !tokens.exists() {
        return Err("no token yet: run `haven-agent token new` first".into());
    }
    let listen: SocketAddr = flag(&args, "--listen").unwrap_or_else(|| "127.0.0.1:8787".into()).parse().map_err(|_| "--listen needs an address like 127.0.0.1:8787")?;
    let tls = match (flag(&args, "--tls-cert"), flag(&args, "--tls-key")) {
        (Some(c), Some(k)) => Some(haven_agent::tls::acceptor(std::path::Path::new(&c), std::path::Path::new(&k)).map_err(|e| e.to_string())?),
        (None, None) => None,
        _ => return Err("--tls-cert and --tls-key go together".into()),
    };
    check_bind(listen, tls.is_some())?;

    let engine = Engine::new_seedless(p).map_err(|e| e.to_string())?;
    engine.start().await;
    let poster = Arc::new(EnginePoster::new(engine.clone(), dir));
    let journal = Arc::new(Journal::open(&dir.join("idempotency.jsonl"), Box::new(now)).map_err(|e| format!("cannot open the key journal: {e}"))?);
    let service = Service::new(poster, journal);
    let settled = service.recover();
    if settled > 0 {
        log::info!(target: "haven_agent", "settled {settled} post(s) a crash had left unrecorded");
    }
    let server = Server::new(service, tokens);
    let listener = tokio::net::TcpListener::bind(listen).await.map_err(|e| format!("cannot listen on {listen}: {e}"))?;
    log::info!(target: "haven_agent", "listening on {} ({})", listen, if tls.is_some() { "https" } else { "http, loopback only" });
    tokio::spawn(server.serve(listener, tls));
    wait_for_stop().await;
    engine.flush_state();
    log::info!(target: "haven_agent", "stopped");
    Ok(())
}

async fn wait_for_stop() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        if let (Ok(mut term), Ok(mut int)) = (signal(SignalKind::terminate()), signal(SignalKind::interrupt())) {
            tokio::select! { _ = term.recv() => {}, _ = int.recv() => {} }
            return;
        }
    }
    let _ = tokio::signal::ctrl_c().await;
}
