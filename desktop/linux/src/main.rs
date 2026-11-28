mod health;
mod ui;
mod visual;

use std::{env, path::PathBuf, process::ExitCode};

use nora_desktop::Desktop;
use ui::Nora;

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
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--data-dir") => {
                directory = Some(PathBuf::from(
                    args.next().ok_or("--data-dir requires a path")?,
                ))
            }
            Some("--check") => check = true,
            Some("-h" | "--help") => {
                println!("Usage: nora-linux [--data-dir <path>] [--check]");
                return Ok(());
            }
            _ => return Err(format!("unknown argument {}", arg.to_string_lossy()).into()),
        }
    }
    let desktop = match directory {
        Some(path) => Desktop::open(path)?,
        None => Desktop::localhost()?,
    };
    if check {
        let _ = desktop.snapshot();
        println!("Nora desktop storage opened");
        return Ok(());
    }

    let mut viewport = eframe::egui::ViewportBuilder::default()
        .with_inner_size([760.0, 720.0])
        .with_min_inner_size([470.0, 520.0])
        .with_app_id("com.plyght.nora");
    if let Ok(icon) = eframe::icon_data::from_png_bytes(include_bytes!(
        "../../../ios/Nora/Assets.xcassets/AppIcon.appiconset/icon-1024.png"
    )) {
        viewport = viewport.with_icon(icon);
    }
    let options = eframe::NativeOptions {
        viewport,
        ..Default::default()
    };
    eframe::run_native(
        "Nora",
        options,
        Box::new(move |context| Ok(Box::new(Nora::new(context, desktop)))),
    )?;
    Ok(())
}
