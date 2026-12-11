//! Issuer / dev helper for Haven Plus licenses. NOT shipped in the app.
//!
//!   cargo run --example plus_mint -- gen
//!       prints a new Ed25519 seed (hex) and its public key (base64url). Put the PUBLIC key in
//!       `license::PUBLIC_KEYS_B64`; keep the seed in a secret store, never in the repo.
//!   HAVEN_PLUS_SEED=<hex> cargo run --example plus_mint -- sign <id> <lifetime|yearly|monthly|gift> [days] [holder]
//!   cargo run --example plus_mint -- verify <token> <public-key-b64url>
use ed25519_dalek::SigningKey;
use haven_desktop_lib::license::{encode_public_key, parse_public_key, sign, verify_with, Claims, Kind, PRODUCT};

fn now() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn main() {
    let a: Vec<String> = std::env::args().skip(1).collect();
    match a.first().map(String::as_str) {
        Some("gen") => {
            use std::io::Read;
            let mut seed = [0u8; 32];
            std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut seed)).expect("needs /dev/urandom (run on a Mac or Linux)");
            let sk = SigningKey::from_bytes(&seed);
            println!("seed(hex, SECRET): {}", seed.iter().map(|b| format!("{b:02x}")).collect::<String>());
            println!("public key:        {}", encode_public_key(&sk.verifying_key()));
        }
        Some("sign") if a.len() >= 3 => {
            let hex = std::env::var("HAVEN_PLUS_SEED").expect("set HAVEN_PLUS_SEED");
            let bytes: Vec<u8> = (0..hex.len() / 2).map(|i| u8::from_str_radix(&hex[2 * i..2 * i + 2], 16).expect("hex")).collect();
            let sk = SigningKey::from_bytes(&bytes.try_into().expect("32-byte seed"));
            let kind = match a[2].as_str() {
                "lifetime" => Kind::Lifetime,
                "yearly" => Kind::Yearly,
                "monthly" => Kind::Monthly,
                "gift" => Kind::Gift,
                _ => panic!("kind must be lifetime|yearly|monthly|gift"),
            };
            let iat = now();
            let exp = a.get(3).and_then(|d| d.parse::<i64>().ok()).map(|d| iat + d * 86_400);
            let holder = a.get(4).cloned();
            let c = Claims { v: 1, id: a[1].clone(), product: PRODUCT.into(), kind, iat, exp, holder };
            println!("{}", sign(&sk, c).expect("sign"));
        }
        Some("verify") if a.len() == 3 => {
            let k = parse_public_key(&a[2]).expect("bad public key");
            match verify_with(&a[1], &[k], now()) {
                Ok(c) => println!("OK {c:?}"),
                Err(e) => println!("REFUSED: {e}"),
            }
        }
        _ => eprintln!("usage: plus_mint gen | sign <id> <kind> [days] [holder] | verify <token> <pubkey>"),
    }
}
