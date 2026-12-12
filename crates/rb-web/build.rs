//! Points `RB_WEB_DIST` at the built UI, or at an empty directory when there is none, so the crate
//! compiles without bun (the server then answers 503 "web UI not built"). In the repository the
//! UI is `web/dist`; a packaged crate (crates.io) can't reach that, so the release copies it into
//! the crate's own `dist/` before `cargo package` (Cargo.toml `include`), and that copy is used
//! when `web/dist` isn't there.

use std::path::PathBuf;

fn main() {
    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let candidates = [manifest.join("../../web/dist"), manifest.join("dist")];
    for dist in &candidates {
        // A directory: Cargo rescans it recursively, so rebuilding the UI re-embeds it.
        println!("cargo:rerun-if-changed={}", dist.display());
    }
    let dir = match candidates.iter().find(|d| d.join("index.html").is_file()) {
        Some(dist) => dist.canonicalize().expect("canonical web UI dir"),
        None => {
            let empty = PathBuf::from(std::env::var("OUT_DIR").expect("OUT_DIR")).join("empty-dist");
            std::fs::create_dir_all(&empty).expect("create empty dist");
            empty
        }
    };
    println!("cargo:rustc-env=RB_WEB_DIST={}", dir.display());
}
