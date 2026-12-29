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
        println!("cargo:rustc-link-arg-bin=fugue-gpui=/STACK:4194304");
    }
    for name in ["Bright", "Twilight"] {
        let path = format!("../../Resources/AppIconSource/{name}.png");
        println!("cargo:rerun-if-changed={path}");
        let source = image::open(path)?;
        let icon = source.thumbnail(256, 256);
        icon.save(out.join(format!("{name}.png")))?;
        let preview = source.thumbnail(120, 120);
        preview.save(out.join(format!("{name}-preview.png")))?;
        if name == "Bright" {
            preview
                .grayscale()
                .brighten(64)
                .save(out.join("Tinted-preview.png"))?;
            // File Explorer uses the default artwork. Runtime windows follow
            // system appearance or the user's fixed icon selection.
            if windows {
                let mut frames = Vec::new();
                for size in [16, 20, 24, 32, 40, 48, 64, 96, 128, 256] {
                    let rgba = icon.thumbnail(size, size).into_rgba8();
                    frames.push(IcoFrame::as_png(
                        &rgba,
                        size,
                        size,
                        ExtendedColorType::Rgba8,
                    )?);
                }
                IcoEncoder::new(fs::File::create(out.join("Fugue.ico"))?).encode_images(&frames)?;
                let rc = out.join("fugue-icon.rc");
                fs::write(&rc, "1 ICON \"Fugue.ico\"\n")?;
                embed_resource::compile(rc, embed_resource::NONE)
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
