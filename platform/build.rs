use std::env;
use std::path::PathBuf;

fn main() {
    let build = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap()).join("build");
    for name in ["libapp.a", "libserver.a", "roc_platform_abi.rs"] {
        let path = build.join(name);
        println!("cargo:rerun-if-changed={}", path.display());
        assert!(path.is_file(), "Missing {name}; run `just build` first");
    }
    for (bin, archive) in [("birdcage", "libapp.a"), ("birdcage-server", "libserver.a")] {
        println!(
            "cargo:rustc-link-arg-bin={bin}={}",
            build.join(archive).display()
        );
    }
    // Roc's archive requires a non-PIE executable, not non-PIC dependencies.
    println!("cargo:rustc-link-arg=-no-pie");
}
