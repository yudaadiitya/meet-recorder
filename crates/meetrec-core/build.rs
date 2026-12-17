fn main() {
    println!("cargo:rerun-if-changed=src/audio/macos_tap.m");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }

    cc::Build::new()
        .file("src/audio/macos_tap.m")
        .flag("-fobjc-arc")
        .compile("meetrec_macos_tap");

    println!("cargo:rustc-link-lib=framework=CoreAudio");
    println!("cargo:rustc-link-lib=framework=AudioToolbox");
    println!("cargo:rustc-link-lib=framework=Foundation");
}
