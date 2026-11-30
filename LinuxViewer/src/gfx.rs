//! A small software painter shared by the launcher and the viewer chrome
//! (Palette.swift, ConnectionView.swift). Shapes are antialiased signed
//! distance fields; text uses the system's sans and mono fonts through
//! ab_glyph (found with fontconfig), falling back to the font8x8 bitmap font
//! when no font file can be read. Callers work in logical pixels; the painter
//! scales to the window's physical pixels. OWNER: screen.

use ab_glyph::{point, Font, FontVec, GlyphId, PxScale, ScaleFont};
use font8x8::UnicodeFonts;
use std::cell::RefCell;
use std::collections::HashMap;
use std::sync::OnceLock;

/// 0xAARRGGBB. The window buffer itself stores 0x00RRGGBB.
pub type Color = u32;

pub const fn rgb(v: u32) -> Color {
    0xff00_0000 | v
}

/// `c` with its alpha multiplied by `a` (0..1).
pub fn alpha(c: Color, a: f32) -> Color {
    let base = (c >> 24) as f32 / 255.0;
    (((base * a).clamp(0.0, 1.0) * 255.0).round() as u32) << 24 | (c & 0x00ff_ffff)
}

/// Opaque mix of `a` toward `b` by `t` (0..1).
pub fn mix(a: Color, b: Color, t: f32) -> Color {
    let ch = |sh: u32| {
        let (x, y) = (((a >> sh) & 0xff) as f32, ((b >> sh) & 0xff) as f32);
        ((x + (y - x) * t).round() as u32).min(255) << sh
    };
    (a & 0xff00_0000) | ch(16) | ch(8) | ch(0)
}

/// Light and dark colours matching MacViewer's Palette and system colours.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Theme {
    pub dark: bool,
    pub page: Color,
    pub card: Color,
    pub field: Color,
    pub border: Color,
    pub text: Color,
    pub secondary: Color,
    pub tertiary: Color,
    pub accent: Color,
    pub teal: Color,
    pub green: Color,
    pub orange: Color,
    pub red: Color,
    /// Faint fill for button groups and secondary buttons.
    pub quiet: Color,
    pub hover: Color,
    pub shadow: Color,
}

impl Theme {
    pub fn new(dark: bool) -> Self {
        if dark {
            Theme {
                dark, page: rgb(0x1c1c1e), card: rgb(0x2c2c2e), field: rgb(0x232325), border: rgb(0x3a3a3d),
                text: rgb(0xf2f2f7), secondary: rgb(0x98989f), tertiary: rgb(0x636366), accent: rgb(0x0a84ff),
                teal: rgb(0x40c8e0), green: rgb(0x30d158), orange: rgb(0xff9f0a), red: rgb(0xff453a),
                quiet: 0x14ff_ffff, hover: 0x0fff_ffff, shadow: 0x33_000000,
            }
        } else {
            Theme {
                dark, page: rgb(0xf6f6f8), card: rgb(0xffffff), field: rgb(0xf6f6f8), border: rgb(0xe4e4e8),
                text: rgb(0x1d1d1f), secondary: rgb(0x6e6e73), tertiary: rgb(0xaeaeb2), accent: rgb(0x007aff),
                teal: rgb(0x30b0c7), green: rgb(0x34c759), orange: rgb(0xff9500), red: rgb(0xff3b30),
                quiet: 0x0d00_0000, hover: 0x0a00_0000, shadow: 0x0c00_0000,
            }
        }
    }

    /// The desktop's colour scheme: winit's answer, else GTK_THEME / the
    /// freedesktop portal setting via `gsettings`, else light.
    pub fn detect(window_theme: Option<winit::window::Theme>) -> Self {
        if let Some(t) = window_theme {
            return Self::new(t == winit::window::Theme::Dark);
        }
        static DARK: OnceLock<bool> = OnceLock::new();
        Self::new(*DARK.get_or_init(|| {
            if let Ok(v) = std::env::var("LINUXVIEWER_THEME") {
                return v.eq_ignore_ascii_case("dark");
            }
            if std::env::var("GTK_THEME").is_ok_and(|t| t.to_ascii_lowercase().contains("dark")) {
                return true;
            }
            let read = |args: &[&str]| std::process::Command::new("gsettings").args(args).output().ok()
                .map(|o| String::from_utf8_lossy(&o.stdout).to_ascii_lowercase()).unwrap_or_default();
            read(&["get", "org.gnome.desktop.interface", "color-scheme"]).contains("dark")
                || read(&["get", "org.gnome.desktop.interface", "gtk-theme"]).contains("dark")
        }))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct Rect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

impl Rect {
    pub const fn new(x: f32, y: f32, w: f32, h: f32) -> Self {
        Rect { x, y, w, h }
    }
    pub fn right(&self) -> f32 {
        self.x + self.w
    }
    pub fn bottom(&self) -> f32 {
        self.y + self.h
    }
    pub fn cx(&self) -> f32 {
        self.x + self.w / 2.0
    }
    pub fn cy(&self) -> f32 {
        self.y + self.h / 2.0
    }
    pub fn inset(&self, d: f32) -> Rect {
        Rect::new(self.x + d, self.y + d, (self.w - 2.0 * d).max(0.0), (self.h - 2.0 * d).max(0.0))
    }
    pub fn contains(&self, x: f32, y: f32) -> bool {
        x >= self.x && y >= self.y && x < self.right() && y < self.bottom()
    }
    pub fn intersect(&self, o: &Rect) -> Rect {
        let (x, y) = (self.x.max(o.x), self.y.max(o.y));
        Rect::new(x, y, (self.right().min(o.right()) - x).max(0.0), (self.bottom().min(o.bottom()) - y).max(0.0))
    }
}

// ---------------------------------------------------------------- fonts

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Face {
    Regular,
    Bold,
    Mono,
}

struct Fonts {
    regular: Option<FontVec>,
    bold: Option<FontVec>,
    mono: Option<FontVec>,
}

impl Fonts {
    fn get(&self, face: Face) -> Option<&FontVec> {
        let regular = self.regular.as_ref();
        match face {
            Face::Regular => regular,
            Face::Bold => self.bold.as_ref().or(regular),
            Face::Mono => self.mono.as_ref().or(regular),
        }
    }
}

fn load_font(path: &str, index: u32) -> Option<FontVec> {
    let data = std::fs::read(path).ok()?;
    FontVec::try_from_vec_and_index(data, index).ok()
}

/// fontconfig's file for `pattern`, e.g. "sans-serif:bold".
fn fc_match(pattern: &str) -> Option<FontVec> {
    let out = std::process::Command::new("fc-match").args(["-f", "%{file}\n%{index}", pattern]).output().ok()?;
    let text = String::from_utf8_lossy(&out.stdout);
    let mut lines = text.lines();
    let path = lines.next()?.trim();
    let index = lines.next().and_then(|i| i.trim().parse().ok()).unwrap_or(0);
    if path.is_empty() {
        return None;
    }
    load_font(path, index)
}

fn first_font(candidates: &[(&str, u32)]) -> Option<FontVec> {
    candidates.iter().find_map(|(p, i)| load_font(p, *i))
}

fn fonts() -> &'static Fonts {
    static FONTS: OnceLock<Fonts> = OnceLock::new();
    FONTS.get_or_init(|| {
        let env = |name: &str| std::env::var(name).ok().and_then(|p| load_font(&p, 0));
        // Common files when fontconfig is missing; the macOS ones only help development.
        let regular = env("LINUXVIEWER_FONT").or_else(|| first_font(&[
            ("/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf", 0),
            ("/usr/share/fonts/noto/NotoSans-Regular.ttf", 0),
            ("/usr/share/fonts/google-noto/NotoSans-Regular.ttf", 0),
            ("/usr/share/fonts/truetype/ubuntu/Ubuntu-R.ttf", 0),
            ("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 0),
            ("/usr/share/fonts/TTF/DejaVuSans.ttf", 0),
            ("/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf", 0),
            ("/usr/share/fonts/dejavu/DejaVuSans.ttf", 0),
            ("/System/Library/Fonts/Supplemental/Arial.ttf", 0),
        ])).or_else(|| fc_match("sans-serif"));
        let bold = env("LINUXVIEWER_FONT_BOLD").or_else(|| first_font(&[
            ("/usr/share/fonts/truetype/noto/NotoSans-SemiBold.ttf", 0),
            ("/usr/share/fonts/noto/NotoSans-SemiBold.ttf", 0),
            ("/usr/share/fonts/truetype/noto/NotoSans-Bold.ttf", 0),
            ("/usr/share/fonts/noto/NotoSans-Bold.ttf", 0),
            ("/usr/share/fonts/google-noto/NotoSans-Bold.ttf", 0),
            ("/usr/share/fonts/truetype/ubuntu/Ubuntu-M.ttf", 0),
            ("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", 0),
            ("/usr/share/fonts/TTF/DejaVuSans-Bold.ttf", 0),
            ("/usr/share/fonts/dejavu-sans-fonts/DejaVuSans-Bold.ttf", 0),
            ("/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf", 0),
            ("/System/Library/Fonts/Supplemental/Arial Bold.ttf", 0),
        ])).or_else(|| fc_match("sans-serif:bold"));
        let mono = env("LINUXVIEWER_FONT_MONO").or_else(|| first_font(&[
            ("/usr/share/fonts/truetype/noto/NotoSansMono-Medium.ttf", 0),
            ("/usr/share/fonts/truetype/noto/NotoSansMono-Regular.ttf", 0),
            ("/usr/share/fonts/noto/NotoSansMono-Regular.ttf", 0),
            ("/usr/share/fonts/truetype/ubuntu/UbuntuMono-R.ttf", 0),
            ("/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf", 0),
            ("/usr/share/fonts/TTF/DejaVuSansMono.ttf", 0),
            ("/usr/share/fonts/dejavu-sans-mono-fonts/DejaVuSansMono.ttf", 0),
            ("/usr/share/fonts/dejavu/DejaVuSansMono.ttf", 0),
            ("/System/Library/Fonts/Menlo.ttc", 0),
        ])).or_else(|| fc_match("monospace"));
        Fonts { regular, bold, mono }
    })
}

/// A rasterised glyph: offset from the pen position (on the baseline) and coverage.
struct GlyphBitmap {
    dx: i32,
    dy: i32,
    w: usize,
    h: usize,
    coverage: Vec<u8>,
}

type GlyphKey = (Face, u16, u32, u8);

thread_local! {
    static GLYPHS: RefCell<HashMap<GlyphKey, Option<GlyphBitmap>>> = RefCell::new(HashMap::new());
}

/// Typeface metrics at a size (physical pixels).
fn ascent(font: &FontVec, px: f32) -> f32 {
    font.as_scaled(PxScale::from(px)).ascent()
}

/// Replace punctuation font8x8 lacks with ASCII look-alikes.
fn ascii(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match c {
            '…' => out.push_str("..."),
            '’' | '‘' => out.push('\''),
            '“' | '”' => out.push('"'),
            '—' | '–' => out.push('-'),
            '×' => out.push('x'),
            '•' | '·' => out.push('*'),
            '→' => out.push_str("->"),
            c => out.push(c),
        }
    }
    out
}

fn bitmap_glyph(c: char) -> [u8; 8] {
    font8x8::BASIC_FONTS.get(c).or_else(|| font8x8::LATIN_FONTS.get(c))
        .unwrap_or_else(|| font8x8::BASIC_FONTS.get('?').unwrap())
}

/// Width of `text` in logical pixels at `size` logical pixels.
pub fn measure(text: &str, size: f32, face: Face) -> f32 {
    let Some(font) = fonts().get(face) else {
        let k = (size / 10.0).round().max(1.0);
        return ascii(text).chars().count() as f32 * 8.0 * k;
    };
    let scaled = font.as_scaled(PxScale::from(size));
    let mut w = 0.0;
    let mut prev: Option<GlyphId> = None;
    for c in text.chars() {
        let id = glyph_id(font, c);
        if let Some(p) = prev {
            w += scaled.kern(p, id);
        }
        w += scaled.h_advance(id);
        prev = Some(id);
    }
    w
}

fn glyph_id(font: &FontVec, c: char) -> GlyphId {
    let id = font.glyph_id(c);
    if id.0 == 0 && !c.is_whitespace() {
        let substitute = match c {
            '…' => '.',
            '•' | '·' => '*',
            '→' => '>',
            _ => '?',
        };
        return font.glyph_id(substitute);
    }
    id
}

/// `text` shortened with "…" to fit `max_w`.
pub fn ellipsize(text: &str, size: f32, face: Face, max_w: f32) -> String {
    if measure(text, size, face) <= max_w {
        return text.to_string();
    }
    let chars: Vec<char> = text.chars().collect();
    let (mut lo, mut hi) = (0usize, chars.len());
    while lo < hi {
        let mid = (lo + hi).div_ceil(2);
        let candidate: String = chars[..mid].iter().collect::<String>() + "…";
        if measure(&candidate, size, face) <= max_w {
            lo = mid;
        } else {
            hi = mid - 1;
        }
    }
    chars[..lo].iter().collect::<String>().trim_end().to_string() + "…"
}

/// Break `text` into lines no wider than `max_w`, at spaces where possible.
pub fn wrap(text: &str, size: f32, face: Face, max_w: f32) -> Vec<String> {
    let mut lines = Vec::new();
    for paragraph in text.split('\n') {
        let mut line = String::new();
        for word in paragraph.split(' ') {
            let candidate = if line.is_empty() { word.to_string() } else { format!("{line} {word}") };
            if line.is_empty() || measure(&candidate, size, face) <= max_w {
                line = candidate;
            } else {
                lines.push(std::mem::take(&mut line));
                line = word.to_string();
            }
            // A single word wider than the line is cut with an ellipsis.
            if measure(&line, size, face) > max_w {
                line = ellipsize(&line, size, face, max_w);
            }
        }
        lines.push(line);
    }
    lines
}

// ---------------------------------------------------------------- icons

/// Line icons drawn on a 24-unit grid, in the spirit of SF Symbols.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Icon {
    Home,
    Computer,
    Plus,
    Close,
    Power,
    Eye,
    EyeSlash,
    Copy,
    Key,
    Hash,
    Speaker,
    SpeakerOff,
    Clipboard,
    Chat,
    Fit,
    Actual,
    ChevronUp,
    ChevronDown,
    ChevronRight,
    Check,
    Person,
    Mouse,
    Alert,
    Network,
    Refresh,
}

enum Prim {
    Seg(f32, f32, f32, f32),
    Ring(f32, f32, f32),
    /// Circle arc from angle a0 to a1 (degrees, clockwise from +x with y down).
    Arc(f32, f32, f32, f32, f32),
    Disc(f32, f32, f32),
    /// Rounded box outline (x, y, w, h, radius).
    Box(f32, f32, f32, f32, f32),
}

fn icon_prims(icon: Icon) -> Vec<Prim> {
    use Prim::*;
    match icon {
        Icon::Home => vec![Seg(3.0, 11.5, 12.0, 3.5), Seg(12.0, 3.5, 21.0, 11.5), Seg(6.0, 9.5, 6.0, 20.0),
                           Seg(18.0, 9.5, 18.0, 20.0), Seg(6.0, 20.0, 18.0, 20.0), Seg(10.0, 20.0, 10.0, 14.5),
                           Seg(10.0, 14.5, 14.0, 14.5), Seg(14.0, 14.5, 14.0, 20.0)],
        Icon::Computer => vec![Box(2.5, 4.0, 19.0, 12.5, 2.0), Seg(12.0, 16.5, 12.0, 20.0), Seg(7.5, 20.0, 16.5, 20.0)],
        Icon::Plus => vec![Seg(12.0, 5.0, 12.0, 19.0), Seg(5.0, 12.0, 19.0, 12.0)],
        Icon::Close => vec![Seg(6.5, 6.5, 17.5, 17.5), Seg(17.5, 6.5, 6.5, 17.5)],
        Icon::Power => vec![Arc(12.0, 13.0, 7.5, -50.0, 230.0), Seg(12.0, 3.0, 12.0, 11.0)],
        Icon::Eye => vec![Arc(12.0, 21.0, 12.0, -138.0, -42.0), Arc(12.0, 3.0, 12.0, 42.0, 138.0), Disc(12.0, 12.0, 3.2)],
        Icon::EyeSlash => vec![Arc(12.0, 21.0, 12.0, -138.0, -42.0), Arc(12.0, 3.0, 12.0, 42.0, 138.0),
                               Disc(12.0, 12.0, 3.2), Seg(4.5, 4.5, 19.5, 19.5)],
        Icon::Copy => vec![Box(8.5, 8.5, 12.0, 12.0, 2.5), Seg(4.5, 15.0, 4.5, 6.5), Arc(6.5, 6.5, 2.0, 180.0, 270.0),
                           Seg(6.5, 4.5, 15.0, 4.5)],
        Icon::Key => vec![Ring(7.5, 12.0, 4.0), Seg(11.5, 12.0, 21.0, 12.0), Seg(17.5, 12.0, 17.5, 15.5),
                          Seg(21.0, 12.0, 21.0, 15.0)],
        Icon::Hash => vec![Seg(9.5, 4.0, 7.5, 20.0), Seg(16.5, 4.0, 14.5, 20.0), Seg(4.5, 9.0, 20.0, 9.0),
                           Seg(4.0, 15.0, 19.5, 15.0)],
        Icon::Speaker => {
            let mut v = speaker();
            v.push(Arc(13.0, 12.0, 4.0, -50.0, 50.0));
            v.push(Arc(13.0, 12.0, 7.5, -50.0, 50.0));
            v
        }
        Icon::SpeakerOff => {
            let mut v = speaker();
            v.push(Seg(16.5, 9.0, 21.5, 15.0));
            v.push(Seg(21.5, 9.0, 16.5, 15.0));
            v
        }
        Icon::Clipboard => vec![Box(5.0, 5.0, 14.0, 16.5, 2.5), Box(9.0, 3.0, 6.0, 4.0, 1.5), Seg(8.5, 12.0, 15.5, 12.0),
                                Seg(8.5, 16.0, 13.5, 16.0)],
        Icon::Chat => vec![Box(3.0, 4.0, 18.0, 13.0, 4.0), Seg(8.0, 17.0, 6.5, 21.0), Seg(6.5, 21.0, 12.0, 17.0)],
        Icon::Fit => vec![Seg(4.0, 4.0, 10.0, 10.0), Seg(4.0, 4.0, 9.5, 4.0), Seg(4.0, 4.0, 4.0, 9.5),
                          Seg(20.0, 20.0, 14.0, 14.0), Seg(20.0, 20.0, 14.5, 20.0), Seg(20.0, 20.0, 20.0, 14.5),
                          Seg(20.0, 4.0, 14.0, 10.0), Seg(20.0, 4.0, 14.5, 4.0), Seg(20.0, 4.0, 20.0, 9.5),
                          Seg(4.0, 20.0, 10.0, 14.0), Seg(4.0, 20.0, 9.5, 20.0), Seg(4.0, 20.0, 4.0, 14.5)],
        Icon::Actual => vec![Ring(10.0, 10.0, 6.5), Seg(14.8, 14.8, 20.5, 20.5), Seg(10.0, 7.0, 10.0, 13.0)],
        Icon::ChevronUp => vec![Seg(6.0, 15.0, 12.0, 9.0), Seg(12.0, 9.0, 18.0, 15.0)],
        Icon::ChevronDown => vec![Seg(6.0, 9.0, 12.0, 15.0), Seg(12.0, 15.0, 18.0, 9.0)],
        Icon::ChevronRight => vec![Seg(9.5, 6.0, 15.5, 12.0), Seg(15.5, 12.0, 9.5, 18.0)],
        Icon::Check => vec![Seg(5.0, 12.5, 10.0, 17.5), Seg(10.0, 17.5, 19.0, 7.0)],
        Icon::Person => vec![Ring(12.0, 8.0, 4.0), Arc(12.0, 21.5, 8.0, 180.0, 360.0)],
        Icon::Mouse => vec![Box(6.5, 3.0, 11.0, 18.0, 5.5), Seg(12.0, 6.5, 12.0, 10.0)],
        Icon::Alert => vec![Ring(12.0, 12.0, 9.0), Seg(12.0, 7.0, 12.0, 13.0), Disc(12.0, 16.5, 1.3)],
        Icon::Network => vec![Disc(12.0, 13.0, 2.0), Arc(12.0, 13.0, 5.5, -135.0, -45.0), Arc(12.0, 13.0, 9.5, -135.0, -45.0),
                              Arc(12.0, 13.0, 5.5, 45.0, 135.0), Arc(12.0, 13.0, 9.5, 45.0, 135.0)],
        Icon::Refresh => vec![Arc(12.0, 12.0, 7.5, -60.0, 240.0), Seg(15.75, 5.5, 16.0, 1.5), Seg(15.75, 5.5, 19.5, 6.8)],
    }
}

fn speaker() -> Vec<Prim> {
    use Prim::*;
    vec![Seg(3.5, 9.5, 3.5, 14.5), Seg(3.5, 9.5, 7.5, 9.5), Seg(3.5, 14.5, 7.5, 14.5), Seg(7.5, 9.5, 12.5, 5.0),
         Seg(12.5, 5.0, 12.5, 19.0), Seg(7.5, 14.5, 12.5, 19.0)]
}

fn seg_dist(px: f32, py: f32, x0: f32, y0: f32, x1: f32, y1: f32) -> f32 {
    let (dx, dy) = (x1 - x0, y1 - y0);
    let len2 = dx * dx + dy * dy;
    let t = if len2 > 0.0 { (((px - x0) * dx + (py - y0) * dy) / len2).clamp(0.0, 1.0) } else { 0.0 };
    ((px - x0 - t * dx).powi(2) + (py - y0 - t * dy).powi(2)).sqrt()
}

/// Signed distance to a rounded box centred at the origin with half size (hx, hy).
fn rbox_sdf(px: f32, py: f32, hx: f32, hy: f32, r: f32) -> f32 {
    let qx = px.abs() - (hx - r);
    let qy = py.abs() - (hy - r);
    if qx <= 0.0 && qy <= 0.0 {
        return qx.max(qy) - r;
    }
    (qx.max(0.0).powi(2) + qy.max(0.0).powi(2)).sqrt() + qx.max(qy).min(0.0) - r
}

fn prim_sdf(p: &Prim, x: f32, y: f32, hw: f32) -> f32 {
    match *p {
        Prim::Seg(x0, y0, x1, y1) => seg_dist(x, y, x0, y0, x1, y1) - hw,
        Prim::Ring(cx, cy, r) => (((x - cx).powi(2) + (y - cy).powi(2)).sqrt() - r).abs() - hw,
        Prim::Disc(cx, cy, r) => ((x - cx).powi(2) + (y - cy).powi(2)).sqrt() - r,
        Prim::Arc(cx, cy, r, a0, a1) => {
            let mut a = (y - cy).atan2(x - cx).to_degrees();
            while a < a0 {
                a += 360.0;
            }
            while a > a0 + 360.0 {
                a -= 360.0;
            }
            if a <= a1 {
                (((x - cx).powi(2) + (y - cy).powi(2)).sqrt() - r).abs() - hw
            } else {
                let end = |deg: f32| (cx + r * deg.to_radians().cos(), cy + r * deg.to_radians().sin());
                let (e0, e1) = (end(a0), end(a1));
                let d0 = ((x - e0.0).powi(2) + (y - e0.1).powi(2)).sqrt();
                let d1 = ((x - e1.0).powi(2) + (y - e1.1).powi(2)).sqrt();
                d0.min(d1) - hw
            }
        }
        Prim::Box(bx, by, bw, bh, r) => {
            rbox_sdf(x - (bx + bw / 2.0), y - (by + bh / 2.0), bw / 2.0, bh / 2.0, r).abs() - hw
        }
    }
}

// ---------------------------------------------------------------- painter

pub struct Painter<'a> {
    buf: &'a mut [u32],
    /// Physical buffer size.
    pw: i32,
    ph: i32,
    /// Physical pixels per logical pixel.
    pub s: f32,
    /// Logical size.
    pub w: f32,
    pub h: f32,
    /// Physical clip rectangle (x0, y0, x1, y1).
    clip: (i32, i32, i32, i32),
}

#[inline]
fn blend(dst: u32, c: Color, cov: f32) -> u32 {
    let a = (c >> 24) as f32 / 255.0 * cov;
    if a >= 0.999 {
        return c & 0x00ff_ffff;
    }
    if a <= 0.001 {
        return dst;
    }
    let mix = |sh: u32| {
        let s = ((c >> sh) & 0xff) as f32;
        let d = ((dst >> sh) & 0xff) as f32;
        ((s * a + d * (1.0 - a)).round() as u32).min(255) << sh
    };
    mix(16) | mix(8) | mix(0)
}

impl<'a> Painter<'a> {
    pub fn new(buf: &'a mut [u32], pw: u32, ph: u32, s: f64) -> Self {
        let s = (s as f32).max(0.5);
        let (pw, ph) = (pw as i32, ph as i32);
        Painter { buf, pw, ph, s, w: pw as f32 / s, h: ph as f32 / s, clip: (0, 0, pw, ph) }
    }

    /// Limit drawing to `r` (logical); None removes the limit.
    pub fn clip(&mut self, r: Option<Rect>) {
        self.clip = match r {
            None => (0, 0, self.pw, self.ph),
            Some(r) => (
                ((r.x * self.s).floor() as i32).max(0),
                ((r.y * self.s).floor() as i32).max(0),
                ((r.right() * self.s).ceil() as i32).min(self.pw),
                ((r.bottom() * self.s).ceil() as i32).min(self.ph),
            ),
        };
    }

    #[inline]
    fn px(&mut self, x: i32, y: i32, c: Color, cov: f32) {
        let (x0, y0, x1, y1) = self.clip;
        if x < x0 || y < y0 || x >= x1 || y >= y1 || cov <= 0.0 {
            return;
        }
        let i = (y * self.pw + x) as usize;
        self.buf[i] = blend(self.buf[i], c, cov.min(1.0));
    }

    /// Physical pixel bounds of a logical rect grown by `grow` physical pixels, clipped.
    fn bounds(&self, r: Rect, grow: f32) -> (i32, i32, i32, i32) {
        let (x0, y0, x1, y1) = self.clip;
        (
            ((r.x * self.s - grow).floor() as i32).max(x0),
            ((r.y * self.s - grow).floor() as i32).max(y0),
            ((r.right() * self.s + grow).ceil() as i32).min(x1),
            ((r.bottom() * self.s + grow).ceil() as i32).min(y1),
        )
    }

    pub fn clear(&mut self, c: Color) {
        self.buf.fill(c & 0x00ff_ffff);
    }

    /// Axis-aligned fill snapped to physical pixels.
    pub fn fill(&mut self, r: Rect, c: Color) {
        let (x0, y0, x1, y1) = self.clip;
        let px0 = ((r.x * self.s).round() as i32).max(x0);
        let py0 = ((r.y * self.s).round() as i32).max(y0);
        let px1 = ((r.right() * self.s).round() as i32).min(x1);
        let py1 = ((r.bottom() * self.s).round() as i32).min(y1);
        if px0 >= px1 || py0 >= py1 {
            return;
        }
        let opaque = c >> 24 == 0xff;
        for y in py0..py1 {
            let row = (y * self.pw) as usize;
            let line = &mut self.buf[row + px0 as usize..row + px1 as usize];
            if opaque {
                line.fill(c & 0x00ff_ffff);
            } else {
                line.iter_mut().for_each(|p| *p = blend(*p, c, 1.0));
            }
        }
    }

    /// Antialiased rounded rectangle.
    pub fn rrect(&mut self, r: Rect, radius: f32, c: Color) {
        self.rrect_sdf(r, radius, c, None);
    }

    /// Antialiased rounded rectangle outline `width` logical pixels wide, inside `r`.
    pub fn rrect_stroke(&mut self, r: Rect, radius: f32, c: Color, width: f32) {
        self.rrect_sdf(r, radius, c, Some(width));
    }

    /// Filled card with a 1 px border.
    pub fn card(&mut self, r: Rect, radius: f32, fill: Color, border: Color) {
        self.rrect(r, radius, fill);
        self.rrect_stroke(r, radius, border, 1.0);
    }

    /// Soft drop shadow under a rounded rectangle.
    pub fn shadow(&mut self, r: Rect, radius: f32, c: Color, blur: f32, dy: f32) {
        let s = self.s;
        let base = Rect::new(r.x, r.y + dy, r.w, r.h);
        let (x0, y0, x1, y1) = self.bounds(base, blur * s + 1.0);
        let (cx, cy) = (base.cx() * s, base.cy() * s);
        let (hx, hy, rad) = (base.w * s / 2.0, base.h * s / 2.0, (radius * s).min(base.w * s / 2.0).min(base.h * s / 2.0));
        let b = (blur * s).max(1.0);
        for y in y0..y1 {
            for x in x0..x1 {
                let d = rbox_sdf(x as f32 + 0.5 - cx, y as f32 + 0.5 - cy, hx, hy, rad);
                if d > 0.0 {
                    let t = (1.0 - d / b).clamp(0.0, 1.0);
                    self.px(x, y, c, t * t);
                }
            }
        }
    }

    fn rrect_sdf(&mut self, r: Rect, radius: f32, c: Color, stroke: Option<f32>) {
        let s = self.s;
        let (x0, y0, x1, y1) = self.bounds(r, 1.0);
        let (cx, cy) = (r.cx() * s, r.cy() * s);
        let (hx, hy) = (r.w * s / 2.0, r.h * s / 2.0);
        let rad = (radius * s).min(hx).min(hy).max(0.0);
        let sw = stroke.map(|w| (w * s).max(1.0));
        let opaque = c >> 24 == 0xff;
        for y in y0..y1 {
            let py = y as f32 + 0.5 - cy;
            for x in x0..x1 {
                let d = rbox_sdf(x as f32 + 0.5 - cx, py, hx, hy, rad);
                let cov = match sw {
                    None => (0.5 - d).clamp(0.0, 1.0),
                    Some(w) => (0.5 - d).clamp(0.0, 1.0) - (0.5 - (d + w)).clamp(0.0, 1.0),
                };
                if cov >= 1.0 && opaque && stroke.is_none() {
                    let (cx0, cy0, cx1, cy1) = self.clip;
                    if x >= cx0 && y >= cy0 && x < cx1 && y < cy1 {
                        self.buf[(y * self.pw + x) as usize] = c & 0x00ff_ffff;
                    }
                } else {
                    self.px(x, y, c, cov);
                }
            }
        }
    }

    pub fn circle(&mut self, cx: f32, cy: f32, r: f32, c: Color) {
        self.rrect(Rect::new(cx - r, cy - r, 2.0 * r, 2.0 * r), r, c);
    }

    /// A line icon of `size` logical pixels centred on (cx, cy).
    pub fn icon(&mut self, icon: Icon, cx: f32, cy: f32, size: f32, c: Color) {
        let s = self.s;
        let unit = size * s / 24.0;
        let hw = (1.7 * unit).max(0.65) / 2.0 / unit; // half stroke in icon units
        let prims = icon_prims(icon);
        let r = Rect::new(cx - size / 2.0, cy - size / 2.0, size, size);
        let (x0, y0, x1, y1) = self.bounds(r, 1.0);
        let (ox, oy) = (r.x * s, r.y * s);
        for y in y0..y1 {
            for x in x0..x1 {
                let ux = (x as f32 + 0.5 - ox) / unit;
                let uy = (y as f32 + 0.5 - oy) / unit;
                let d = prims.iter().map(|p| prim_sdf(p, ux, uy, hw)).fold(f32::MAX, f32::min);
                self.px(x, y, c, (0.5 - d * unit).clamp(0.0, 1.0));
            }
        }
    }

    /// Draw `text` with its baseline at `baseline`; returns its logical width.
    pub fn text(&mut self, x: f32, baseline: f32, text: &str, size: f32, face: Face, c: Color) -> f32 {
        let s = self.s;
        let px_size = size * s;
        let Some(font) = fonts().get(face) else {
            return self.bitmap_text(x, baseline, text, size, c);
        };
        let scaled = font.as_scaled(PxScale::from(px_size));
        let by = (baseline * s).round() as i32;
        let mut pen = x * s;
        let mut prev: Option<GlyphId> = None;
        for ch in text.chars() {
            let id = glyph_id(font, ch);
            if let Some(p) = prev {
                pen += scaled.kern(p, id);
            }
            let ix = pen.floor();
            let sub = ((pen - ix) * 4.0).floor() as u8;
            let key = (face, id.0, (px_size * 8.0).round() as u32, sub);
            GLYPHS.with(|cache| {
                let mut cache = cache.borrow_mut();
                if cache.len() > 6000 {
                    cache.clear();
                }
                let g = cache.entry(key).or_insert_with(|| {
                    let glyph = id.with_scale_and_position(PxScale::from(px_size), point(sub as f32 / 4.0, 0.0));
                    font.outline_glyph(glyph).map(|o| {
                        let b = o.px_bounds();
                        let (w, h) = (b.width().ceil() as usize, b.height().ceil() as usize);
                        let mut coverage = vec![0u8; w * h];
                        o.draw(|gx, gy, v| {
                            let i = gy as usize * w + gx as usize;
                            if i < coverage.len() {
                                coverage[i] = (v.clamp(0.0, 1.0) * 255.0) as u8;
                            }
                        });
                        GlyphBitmap { dx: b.min.x.floor() as i32, dy: b.min.y.floor() as i32, w, h, coverage }
                    })
                });
                if let Some(g) = g {
                    let (gx, gy) = (ix as i32 + g.dx, by + g.dy);
                    for row in 0..g.h {
                        for col in 0..g.w {
                            let v = g.coverage[row * g.w + col];
                            if v > 0 {
                                self.px(gx + col as i32, gy + row as i32, c, v as f32 / 255.0);
                            }
                        }
                    }
                }
            });
            pen += scaled.h_advance(id);
            prev = Some(id);
        }
        pen / s - x
    }

    fn bitmap_text(&mut self, x: f32, baseline: f32, text: &str, size: f32, c: Color) -> f32 {
        let k = (size / 10.0).round().max(1.0);
        let top = baseline - 7.0 * k;
        let mut cx = x;
        for ch in ascii(text).chars() {
            for (row, bits) in bitmap_glyph(ch).iter().enumerate() {
                for col in 0..8 {
                    if bits & (1 << col) != 0 {
                        self.fill(Rect::new(cx + col as f32 * k, top + row as f32 * k, k, k), c);
                    }
                }
            }
            cx += 8.0 * k;
        }
        cx - x
    }

    /// Text vertically centred in `r`, starting at its left edge.
    pub fn text_in(&mut self, r: Rect, text: &str, size: f32, face: Face, c: Color) -> f32 {
        let text = ellipsize(text, size, face, r.w);
        self.text(r.x, baseline_for(r.cy(), size, face), &text, size, face, c)
    }

    /// Text centred horizontally and vertically in `r`.
    pub fn text_centered(&mut self, r: Rect, text: &str, size: f32, face: Face, c: Color) {
        let text = ellipsize(text, size, face, r.w);
        let w = measure(&text, size, face);
        self.text(r.cx() - w / 2.0, baseline_for(r.cy(), size, face), &text, size, face, c);
    }
}

/// The baseline that centres capital letters on `cy`.
pub fn baseline_for(cy: f32, size: f32, face: Face) -> f32 {
    match fonts().get(face) {
        // Cap height is about 0.71 em in common sans fonts.
        Some(_) => cy + size * 0.355,
        None => {
            let k = (size / 10.0).round().max(1.0);
            cy + 3.5 * k
        }
    }
}

/// Line height for wrapped text.
pub fn line_height(size: f32) -> f32 {
    (size * 1.35).round()
}

#[allow(dead_code)]
fn font_ascent(face: Face, size: f32) -> f32 {
    fonts().get(face).map(|f| ascent(f, size)).unwrap_or(size)
}

/// "123456789" → "123 456 789", as UltraViewer shows IDs.
pub fn group_id(id: &str) -> String {
    let mut out = String::new();
    for (i, c) in id.chars().enumerate() {
        if i > 0 && (id.len() - i) % 3 == 0 {
            out.push(' ');
        }
        out.push(c);
    }
    out
}

/// Colour for a round-trip time, as PingBadge.
pub fn ping_color(theme: &Theme, ms: u32) -> Color {
    match ms {
        0..80 => theme.green,
        80..200 => theme.orange,
        _ => theme.red,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shapes_cover_their_area_and_stay_in_bounds() {
        let mut buf = vec![0u32; 40 * 20];
        let mut p = Painter::new(&mut buf, 40, 20, 1.0);
        p.rrect(Rect::new(-5.0, -5.0, 100.0, 100.0), 4.0, rgb(0x123456));
        assert!(buf.iter().all(|px| *px == 0x123456));
        let mut buf = vec![0u32; 40 * 20];
        let mut p = Painter::new(&mut buf, 40, 20, 2.0);
        p.rrect(Rect::new(2.0, 2.0, 10.0, 5.0), 2.0, rgb(0xffffff));
        p.icon(Icon::Power, 15.0, 5.0, 12.0, rgb(0xff0000));
        p.text(0.0, 9.0, "Hi", 8.0, Face::Regular, rgb(0x00ff00));
        // Centre of the box is filled; far corner untouched.
        assert_eq!(buf[(9 * 40 + 14) as usize], 0xffffff);
        assert_eq!(buf[0], 0);
    }

    #[test]
    fn blending_mixes_channels() {
        assert_eq!(blend(0x000000, rgb(0xffffff), 1.0), 0xffffff);
        assert_eq!(blend(0x000000, alpha(rgb(0xffffff), 0.5), 1.0), 0x808080);
        assert_eq!(blend(0x102030, 0x00ff_ffff, 1.0), 0x102030);
    }

    #[test]
    fn text_helpers_fit_and_wrap() {
        let long = "The quick brown fox jumps over the lazy dog";
        let w = measure("The quick", 13.0, Face::Regular);
        assert!(w > 0.0);
        let cut = ellipsize(long, 13.0, Face::Regular, w);
        assert!(cut.ends_with('…') && measure(&cut, 13.0, Face::Regular) <= w + 0.01);
        let lines = wrap(long, 13.0, Face::Regular, w * 1.5);
        assert!(lines.len() > 2 && lines.iter().all(|l| measure(l, 13.0, Face::Regular) <= w * 1.5 + 0.01));
        assert_eq!(group_id("123456789"), "123 456 789");
        assert_eq!(group_id("1234567890"), "1 234 567 890");
    }
}
