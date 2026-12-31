use image::{
    codecs::ico::{IcoEncoder, IcoFrame},
    ExtendedColorType,
};
use std::{env, fs, path::PathBuf};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // Use the same Lua runtime, prelude and resource limits as the AppKit frontend.
    let lua = PathBuf::from("../../Sources/CLua");
    println!("cargo:rerun-if-changed={}", lua.display());
    let mut library = cc::Build::new();
    library.include(lua.join("vendor")).include(lua.join("include"))
        .file(lua.join("FugueLua.c")).flag_if_supported("/utf-8");
    for entry in fs::read_dir(lua.join("vendor"))? {
        let file = entry?.path();
        if file.extension().is_some_and(|s| s == "c") {
            library.file(file);
        }
    }
    if env::var_os("CARGO_CFG_UNIX").is_some() {
        library.define("LUA_USE_POSIX", None);
    }
    library.compile("fugue_lua");

    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    // Bundle the same local reference as AppKit, including linked pages
    // and styles. A standalone Windows executable needs no source checkout.
    let help = PathBuf::from("../../Sources/Fugue/Help");
    println!("cargo:rerun-if-changed={}", help.display());
    let mut pages = Vec::new();
    for entry in fs::read_dir(&help)? {
        let path = entry?.path();
        if matches!(path.extension().and_then(|ext| ext.to_str()), Some("html" | "css")) {
            let name = path.file_name().unwrap().to_str().unwrap();
            pages.push(format!(
                "({name:?}, include_bytes!(concat!(env!(\"CARGO_MANIFEST_DIR\"), \"/../../Sources/Fugue/Help/\", {name:?})) as &[u8])"
            ));
        }
    }
    pages.sort();
    fs::write(out.join("help_pages.rs"), format!("&[{}]", pages.join(",\n")))?;
    let windows = env::var_os("CARGO_CFG_WINDOWS").is_some();
    // Unoptimized GPUI builders keep large intermediate elements on the
    // stack. An IME update can paint the Agents window during key dispatch,
    // exhausting the default 1 MiB. Raise the reserve, not the initial commit.
    if windows && env::var("OPT_LEVEL").as_deref() == Ok("0")
        && env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc")
    {
        println!("cargo:rustc-link-arg-bins=/STACK:4194304");
    }
    // Each target has its own Explorer icon and dynamic window artwork.
    for (bin, prefix, folder) in [
        ("fugue-gpui", "", "../../Resources/AppIconSource"),
        ("fugue-agents-gpui", "Agents", "../../Resources/FugueDeck/AppIconSource"),
    ] {
        for name in ["Bright", "Twilight"] {
            let path = format!("{folder}/{name}.png");
            println!("cargo:rerun-if-changed={path}");
            let source = image::open(path)?;
            let icon = source.thumbnail(256, 256);
            icon.save(out.join(format!("{prefix}{name}.png")))?;
            if prefix.is_empty() {
                let preview = source.thumbnail(120, 120);
                preview.save(out.join(format!("{name}-preview.png")))?;
                if name == "Bright" {
                    preview.grayscale().brighten(64).save(out.join("Tinted-preview.png"))?;
                }
            }
            if windows && name == "Bright" {
                let mut frames = Vec::new();
                for size in [16, 20, 24, 32, 40, 48, 64, 96, 128, 256] {
                    let rgba = icon.thumbnail(size, size).into_rgba8();
                    frames.push(IcoFrame::as_png(&rgba, size, size, ExtendedColorType::Rgba8)?);
                }
                let ico = format!("{bin}.ico");
                IcoEncoder::new(fs::File::create(out.join(&ico))?).encode_images(&frames)?;
                let rc = out.join(format!("{bin}.rc"));
                fs::write(&rc, format!("1 ICON \"{ico}\"\n"))?;
                embed_resource::compile_for(rc, [bin], embed_resource::NONE)
                    .manifest_required()
                    .expect("Windows icon resource");
            }
        }
    }
    for mode in ["light", "dark"] {
        let path = format!("assets/settings/InterfaceChoice-{mode}.png");
        println!("cargo:rerun-if-changed={path}");
        let source = image::open(path)?;
        // Crop to each tile before applying GPUI's rounded corners.
        for width in [108, 216] {
            let height = (source.width() as f32 * 59.5 / width as f32).round() as u32;
            source
                .crop_imm(0, (source.height() - height) / 2, source.width(), height)
                .save(out.join(format!("card-{mode}-{width}.png")))?;
        }
    }
    Ok(())
}
