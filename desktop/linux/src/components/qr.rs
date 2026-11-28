//! A QR code drawn as quads: dark modules on a white tile (scanners need the
//! contrast in both appearances).

use gpui::{Bounds, Div, ParentElement, Styled, canvas, div, fill, point, px, rgb, size};
use qrcode::{Color, EcLevel, QrCode};

/// Quiet zone around the symbol, in modules (the spec asks for 4; 2 is enough on a
/// plain tile and keeps the code larger).
const QUIET: usize = 2;

pub fn qr_code(payload: &str, side: f32) -> Option<Div> {
    let code = QrCode::with_error_correction_level(payload.as_bytes(), EcLevel::M).ok()?;
    let width = code.width();
    let dark: Vec<bool> = code
        .to_colors()
        .into_iter()
        .map(|color| color == Color::Dark)
        .collect();
    let symbol = canvas(
        move |_, _, _| (),
        move |bounds: Bounds<gpui::Pixels>, _, window, _| {
            let modules = (width + QUIET * 2) as f32;
            // Whole device pixels per module keep the edges crisp.
            let unit = (f32::from(bounds.size.width) / modules).floor().max(1.0);
            let offset = (f32::from(bounds.size.width) - unit * modules) / 2.0;
            let origin = point(
                bounds.left() + px(offset + unit * QUIET as f32),
                bounds.top() + px(offset + unit * QUIET as f32),
            );
            for (index, is_dark) in dark.iter().enumerate() {
                if !is_dark {
                    continue;
                }
                let (x, y) = ((index % width) as f32, (index / width) as f32);
                window.paint_quad(fill(
                    Bounds::new(
                        point(origin.x + px(x * unit), origin.y + px(y * unit)),
                        size(px(unit), px(unit)),
                    ),
                    rgb(0x111111),
                ));
            }
        },
    )
    .size(px(side));
    Some(
        div()
            .flex_none()
            .size(px(side))
            .rounded(px(12.0))
            .bg(rgb(0xFFFFFF))
            .child(symbol),
    )
}
