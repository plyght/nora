mod app;
mod components;
mod health;
mod pages;
mod sentences;
mod theme;

use std::{borrow::Cow, env, path::PathBuf, process::ExitCode};

use gpui::{AssetSource, SharedString};
use nora_desktop::{Desktop, mcp};

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("Nora: {error}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = env::args_os().skip(1);
    let mut directory = None;
    let mut check = false;
    let mut serve_mcp = false;
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--data-dir") => {
                directory = Some(PathBuf::from(
                    args.next().ok_or("--data-dir requires a path")?,
                ))
            }
            Some("--check") => check = true,
            Some("--mcp") => serve_mcp = true,
            Some("-h" | "--help") => {
                println!("Usage: nora-linux [--data-dir <path>] [--check | --mcp]");
                return Ok(());
            }
            _ => return Err(format!("unknown argument {}", arg.to_string_lossy()).into()),
        }
    }
    let directory = std::path::absolute(match directory {
        Some(path) => path,
        None => Desktop::data_directory()?,
    })?;
    if serve_mcp {
        if check {
            return Err("--mcp and --check are mutually exclusive".into());
        }
        mcp::serve(&directory)?;
        return Ok(());
    }
    let desktop = Desktop::open(&directory)?;
    if check {
        let _ = desktop.snapshot();
        println!("Nora desktop storage opened");
        return Ok(());
    }

    let failure = std::rc::Rc::new(std::cell::RefCell::new(None));
    let failed = failure.clone();
    gpui_platform::application()
        .with_assets(Assets)
        .run(move |cx| {
            if let Err(error) = app::open(cx, desktop, directory) {
                *failed.borrow_mut() = Some(error.to_string());
                cx.quit();
            }
        });
    match failure.take() {
        Some(error) => Err(error.into()),
        None => Ok(()),
    }
}

/// Icons compiled into the binary.
struct Assets;

impl AssetSource for Assets {
    fn load(&self, path: &str) -> gpui::Result<Option<Cow<'static, [u8]>>> {
        macro_rules! icons {
            ($($name:literal),* $(,)?) => {
                match path {
                    $(concat!("icons/", $name, ".svg") => Some(include_bytes!(concat!("../assets/icons/", $name, ".svg")).as_slice()),)*
                    _ => None,
                }
            };
        }
        let bytes = icons!(
            "sun",
            "moon",
            "footprints",
            "chart-spline",
            "heart",
            "heart-filled",
            "settings",
            "chevron-left",
            "chevron-right",
            "chevron-down",
            "info",
            "smartphone",
            "bluetooth",
            "sparkles",
        );
        Ok(bytes.map(Cow::Borrowed))
    }

    fn list(&self, _path: &str) -> gpui::Result<Vec<SharedString>> {
        Ok(Vec::new())
    }
}
