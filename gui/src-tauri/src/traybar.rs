//! Draws the countdown beside the menu bar icon (#388). Tauri's tray title
//! is plain text, so on macOS the status item's button gets an attributed
//! title instead: coloured text, or a rounded block drawn as a picture in the
//! text. The icon and the tooltip belong to wake.rs and are never touched
//! here, on any system. Elsewhere the title is plain text where the system
//! has one (Linux), and Windows has none: there the popover shows the queue.
//!
//! `HATTER_GUI_TRAY_SHOT=<directory>` writes a PNG of every step and quits,
//! with nothing on screen: `tools/gui-live-shot` uses it. See docs/gui.md.

use tauri::AppHandle;

use crate::queue::Bar;

/// The red block's phase: solid, the dim half of a pulse, or, with reduced
/// motion, solid with an outline and never a pulse.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    Solid,
    Dim,
    Outlined,
}

#[cfg(not(target_os = "macos"))]
pub fn show(app: &AppHandle, bar: &Bar, _: Phase) -> bool {
    app.tray_by_id("main").is_some_and(|t| t.set_title(Some(&bar.text)).is_ok())
}

#[cfg(not(target_os = "macos"))]
pub fn reduce_motion() -> bool {
    false
}

#[cfg(target_os = "macos")]
pub use mac::{anchor, reduce_motion, show, shots};

#[cfg(target_os = "macos")]
mod mac {
    use super::*;
    use crate::queue::{icon_on, Area, Look};
    use objc2::rc::Retained;
    use objc2::runtime::{AnyObject, Bool};
    use objc2::{AnyThread, MainThreadMarker, MainThreadOnly};
    use objc2_app_kit::*;
    use objc2_foundation::*;
    use std::path::Path;

    /// Whether macOS is asked to reduce motion.
    pub fn reduce_motion() -> bool {
        NSWorkspace::sharedWorkspace().accessibilityDisplayShouldReduceMotion()
    }

    /// Put `bar` beside the icon. False when there is no tray yet.
    pub fn show(app: &AppHandle, bar: &Bar, phase: Phase) -> bool {
        let Some(tray) = app.tray_by_id("main") else { return false };
        let bar = bar.clone();
        tray.with_inner_tray_icon(move |t| {
            let Some(mtm) = MainThreadMarker::new() else { return false };
            let Some(button) = t.ns_status_item().and_then(|i| i.button(mtm)) else { return false };
            button.setAttributedTitle(&title(&bar, phase));
            button.setAccessibilityLabel(Some(&NSString::from_str(&bar.label)));
            // tray-icon lays a view over the button to hear clicks, and fits
            // it only when it changes the button itself: a new width needs it
            // done here, or the countdown would not take a click.
            for v in button.subviews().iter() {
                if v.class().name().to_bytes() == b"TaoTrayTarget" {
                    v.setFrame(button.frame());
                }
            }
            true
        })
        .unwrap_or(false)
    }

    /// The icon and the screen it was clicked on, in points from the top left
    /// of the first screen. AppKit's own numbers: tray-icon gives pixels at
    /// one screen's scale, which name no one place when screens differ.
    pub fn anchor(app: &AppHandle) -> Option<(Area, Area)> {
        let icon = app
            .tray_by_id("main")?
            .with_inner_tray_icon(|t| {
                let mtm = MainThreadMarker::new()?;
                Some(t.ns_status_item()?.button(mtm)?.window()?.frame())
            })
            .ok()
            .flatten();
        let mtm = MainThreadMarker::new()?;
        let screens = NSScreen::screens(mtm);
        let top = screens.iter().next()?.frame().size.height;
        // AppKit counts up from the bottom of the first screen.
        let area = |r: NSRect| Area { x: r.origin.x, y: top - r.origin.y - r.size.height, w: r.size.width, h: r.size.height };
        let all: Vec<Area> = screens.iter().map(|s| area(s.frame())).collect();
        let m = NSEvent::mouseLocation();
        icon_on(icon.map(area), (m.x, top - m.y), &all)
    }

    fn rgb(hex: u32) -> Retained<NSColor> {
        let c = |s: u32| ((hex >> s) & 0xff) as f64 / 255.0;
        NSColor::colorWithSRGBRed_green_blue_alpha(c(16), c(8), c(0), 1.0)
    }

    /// The menu bar's text size, with digits of one width so the countdown
    /// does not jitter.
    fn font(bold: bool) -> Retained<NSFont> {
        let size = NSFont::menuBarFontOfSize(0.0).pointSize();
        let weight = unsafe { if bold { NSFontWeightSemibold } else { NSFontWeightRegular } };
        NSFont::monospacedDigitSystemFontOfSize_weight(size, weight)
    }

    fn styled(text: &str, font: &NSFont, color: Option<&NSColor>) -> Retained<NSAttributedString> {
        let mut keys: Vec<&NSString> = vec![unsafe { NSFontAttributeName }];
        let mut vals: Vec<&AnyObject> = vec![font.as_ref()];
        if let Some(c) = color {
            keys.push(unsafe { NSForegroundColorAttributeName });
            vals.push(c.as_ref());
        }
        let attrs = NSDictionary::from_slices(&keys, &vals);
        unsafe { NSAttributedString::initWithString_attributes(NSAttributedString::alloc(), &NSString::from_str(text), Some(&attrs)) }
    }

    fn title(bar: &Bar, phase: Phase) -> Retained<NSAttributedString> {
        if bar.text.is_empty() {
            return NSAttributedString::from_nsstring(&NSString::new());
        }
        match bar.look {
            // No colour: the button draws it to suit the bar, as the icon.
            Look::Plain => styled(&format!(" {}", bar.text), &font(false), None),
            Look::Amber => styled(&format!(" {}", bar.text), &font(true), Some(&NSColor::systemOrangeColor())),
            Look::AmberBlock => block(&bar.text, 0xF5B400, 0x1C1300, None),
            Look::RedBlock => match phase {
                Phase::Solid => block(&bar.text, 0xD92C2C, 0xFFFFFF, None),
                Phase::Dim => block(&bar.text, 0x7A1A1A, 0xFFFFFF, None),
                Phase::Outlined => block(&bar.text, 0xD92C2C, 0xFFFFFF, Some(0xFFFFFF)),
            },
        }
    }

    /// `text` on a rounded block, as a picture set in the title. Drawn when
    /// shown, so it is sharp on every screen.
    fn block(text: &str, fill: u32, ink: u32, outline: Option<u32>) -> Retained<NSAttributedString> {
        let words = styled(text, &font(true), Some(&rgb(ink)));
        let t = words.size();
        let size = NSSize::new(t.width.ceil() + 14.0, 18.0);
        let draw = block2::RcBlock::new(move |r: NSRect| -> Bool {
            rgb(fill).setFill();
            NSBezierPath::bezierPathWithRoundedRect_xRadius_yRadius(r, 5.0, 5.0).fill();
            if let Some(o) = outline {
                let inner = NSRect::new(NSPoint::new(r.origin.x + 1.75, r.origin.y + 1.75), NSSize::new(r.size.width - 3.5, r.size.height - 3.5));
                let p = NSBezierPath::bezierPathWithRoundedRect_xRadius_yRadius(inner, 3.5, 3.5);
                p.setLineWidth(1.5);
                rgb(o).setStroke();
                p.stroke();
            }
            words.drawAtPoint(NSPoint::new(r.origin.x + 7.0, r.origin.y + ((r.size.height - t.height) / 2.0).round()));
            Bool::YES
        });
        let img = NSImage::imageWithSize_flipped_drawingHandler(size, false, &draw);
        let a = NSTextAttachment::new();
        a.setImage(Some(&img));
        a.setBounds(NSRect::new(NSPoint::new(0.0, -5.0), size));
        let out = NSMutableAttributedString::from_nsstring(&NSString::from_str(" "));
        out.appendAttributedString(&NSAttributedString::attributedStringWithAttachment(&a));
        Retained::into_super(out)
    }

    /// Every step on a light and a dark strip, as `<name>-<light|dark>.png` in
    /// `dir`, drawn by the button AppKit would draw it with. Main thread only.
    pub fn shots(dir: &Path) -> Result<Vec<std::path::PathBuf>, String> {
        let mtm = MainThreadMarker::new().ok_or("not on the main thread")?;
        let mut out = Vec::new();
        for (name, bar, phase) in samples() {
            for dark in [false, true] {
                let theme = unsafe { if dark { NSAppearanceNameDarkAqua } else { NSAppearanceNameAqua } };
                let look = NSAppearance::appearanceNamed(theme).ok_or("no such appearance")?;
                let icon = NSImage::initWithData(NSImage::alloc(), &NSData::with_bytes(include_bytes!("../icons/tray.png")))
                    .ok_or("the tray icon would not load")?;
                icon.setSize(NSSize::new(22.0, 22.0));
                icon.setTemplate(true);
                let b = NSButton::initWithFrame(NSButton::alloc(mtm), NSRect::ZERO);
                b.setBordered(false);
                b.setImage(Some(&icon));
                b.setImagePosition(NSCellImagePosition::ImageLeft);
                b.setAttributedTitle(&title(&bar, phase));
                b.sizeToFit();
                let w = b.frame().size.width.ceil();
                b.setFrame(NSRect::new(NSPoint::new(8.0, 0.0), NSSize::new(w, 24.0)));
                let strip = NSBox::initWithFrame(NSBox::alloc(mtm), NSRect::new(NSPoint::ZERO, NSSize::new(w + 16.0, 24.0)));
                strip.setBoxType(NSBoxType::Custom);
                strip.setBorderWidth(0.0);
                strip.setTitlePosition(NSTitlePosition::NoTitle);
                strip.setContentViewMargins(NSSize::new(0.0, 0.0));
                strip.setFillColor(&rgb(if dark { 0x1E1E22 } else { 0xE8E8EC }));
                strip.setAppearance(Some(&look));
                strip.contentView().ok_or("no content view")?.addSubview(&b);
                let r = strip.bounds();
                let px = |v: f64| (v * 2.0) as isize;
                let rep = unsafe {
                    NSBitmapImageRep::initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel(
                        NSBitmapImageRep::alloc(), std::ptr::null_mut(), px(r.size.width), px(r.size.height), 8, 4, true, false,
                        NSDeviceRGBColorSpace, 0, 0)
                }
                .ok_or("no bitmap")?;
                rep.setSize(r.size);
                strip.cacheDisplayInRect_toBitmapImageRep(r, &rep);
                let png = unsafe { rep.representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new()) }
                    .ok_or("no PNG")?;
                let path = dir.join(format!("tray-{name}-{}.png", if dark { "dark" } else { "light" }));
                std::fs::write(&path, png.to_vec()).map_err(|e| format!("{}: {e}", path.display()))?;
                out.push(path);
            }
        }
        Ok(out)
    }

    /// One bar for each row of docs/gui.md's table.
    fn samples() -> Vec<(&'static str, Bar, Phase)> {
        use serde_json::json;
        let doc = |left: i64, slack: i64, step: &str| {
            json!({"stale": false, "queue": [{"session_id": "a", "tab": "guide", "left": left, "slack": slack, "step": step,
                   "loss": "context", "ctx": 231_000, "recache_tokens": 231_000}]})
        };
        let bar = crate::queue::bar;
        let now = bar(&doc(250, 70, "now"));
        vec![
            ("calm", bar(&doc(2580, 2400, "calm")), Phase::Solid),
            ("heads-up", bar(&doc(1500, 1320, "heads-up")), Phase::Solid),
            ("soon", bar(&doc(460, 280, "soon")), Phase::Solid),
            ("now", now.clone(), Phase::Solid),
            ("now-pulse", now.clone(), Phase::Dim),
            ("now-reduced-motion", now, Phase::Outlined),
            ("nothing-due", bar(&json!({"stale": false, "queue": [], "counts": {"warm": 3, "working": 2}})), Phase::Solid),
            ("last-visit", bar(&json!({"stale": false, "queue": [], "give_up": [{"tab": "guide", "left": 130, "slack": -50, "step": "now",
                "under_visit": true, "loss": "context"}]})), Phase::Solid),
            ("stale", bar(&json!({"stale": true})), Phase::Solid),
        ]
    }
}
