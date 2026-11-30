//! winit + softbuffer viewer window (RemoteSessionView.swift, RemoteSessionToolbar.swift).
//! OWNER: screen. A toolbar on top holds the session tools; keys handled
//! locally (everything else, Esc included, is forwarded): F6 zoom, F7
//! clipboard, F8 chat, F9 monitor, F10 help, F11 sound, F12 or Ctrl+Alt+C
//! Control. Dropping a file on the window sends it; received files go to
//! ~/Downloads.

use crate::audio::{self, AudioMessage, G722Decoder, Player};
use crate::chat::{self, ChatEvent};
use crate::client::{self, ClientEvent, ClientSession, ConnectOptions};
use crate::cursor::{CursorImage, CursorState};
use crate::files;
use crate::gfx::{self, alpha, group_id, rgb, Color, Face, Icon, Painter, Rect, Theme};
use crate::input::{self, Encoder};
use crate::launcher::{HostLine, Launcher, LauncherAction, SessionInfo};
use crate::profile::Profile;
use crate::wire::Result;
use std::collections::HashMap;
use std::num::NonZeroU32;
use std::path::PathBuf;
use std::rc::Rc;
use std::time::{Duration, Instant};
use winit::application::ApplicationHandler;
use winit::dpi::{LogicalSize, PhysicalPosition};
use winit::event::{ElementState, Ime, MouseButton, MouseScrollDelta, WindowEvent};
use winit::event_loop::{ActiveEventLoop, ControlFlow, EventLoop, EventLoopProxy};
use winit::keyboard::{KeyCode, ModifiersState, PhysicalKey};
use winit::window::{CustomCursor, CursorIcon, Window, WindowId};

type Surface = softbuffer::Surface<Rc<Window>, Rc<Window>>;

const HELP: &str = "F12 Control · F11 Sound · F9 Monitor · F8 Chat · F7 Clipboard · F6 Zoom · drop files to send";
const NOTICE_TIME: Duration = Duration::from_secs(6);

/// Remote canvas rectangle shown in the window: all monitors or one.
#[derive(Clone, Copy, Debug, PartialEq)]
struct View {
    x: usize,
    y: usize,
    w: usize,
    h: usize,
}

/// The canvas rectangle of `monitor` (left, top, right, bottom in virtual
/// desktop coordinates), or None when it does not fit the canvas
/// (RemoteMonitor.region).
fn monitor_view(m: [i32; 4], origin: (i32, i32), cw: usize, ch: usize) -> Option<View> {
    let (x, y) = (m[0] as i64 - origin.0 as i64, m[1] as i64 - origin.1 as i64);
    let (w, h) = (m[2] as i64 - m[0] as i64, m[3] as i64 - m[1] as i64);
    if x < 0 || y < 0 || w <= 0 || h <= 0 || x + w > cw as i64 || y + h > ch as i64 {
        return None;
    }
    Some(View { x: x as usize, y: y as usize, w: w as usize, h: h as usize })
}

/// Placement of a view (remote canvas rectangle) inside the window at `scale`
/// window pixels per remote pixel. When the scaled view is larger than the
/// window, `focus` (0..1 per axis) chooses which part is shown.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Layout {
    ww: u32,
    wh: u32,
    /// Window position of the first drawn pixel.
    ox: f64,
    oy: f64,
    scale: f64,
    /// Canvas position shown at (ox, oy).
    x0: f64,
    y0: f64,
    /// Drawn size in window pixels.
    dw: usize,
    dh: usize,
    view: View,
}

impl Layout {
    fn fit(ww: u32, wh: u32, view: View) -> Option<Self> {
        if view.w == 0 || view.h == 0 {
            return None;
        }
        let scale = (ww as f64 / view.w as f64).min(wh as f64 / view.h as f64);
        Self::new(ww, wh, view, scale, (0.5, 0.5))
    }

    fn new(ww: u32, wh: u32, view: View, scale: f64, focus: (f64, f64)) -> Option<Self> {
        if ww == 0 || wh == 0 || view.w == 0 || view.h == 0 || !(scale > 0.0) {
            return None;
        }
        // One axis: (window offset, first canvas pixel, drawn length).
        let axis = |win: u32, start: usize, len: usize, f: f64| {
            let visible = win as f64 / scale;
            if visible >= len as f64 - 1e-9 {
                let drawn = ((len as f64 * scale).round() as usize).min(win as usize);
                (((win as f64 - len as f64 * scale) / 2.0).floor().max(0.0), start as f64, drawn)
            } else {
                (0.0, start as f64 + f.clamp(0.0, 1.0) * (len as f64 - visible), win as usize)
            }
        };
        let (ox, x0, dw) = axis(ww, view.x, view.w, focus.0);
        let (oy, y0, dh) = axis(wh, view.y, view.h, focus.1);
        Some(Layout { ww, wh, ox, oy, scale, x0, y0, dw, dh, view })
    }

    /// Window pixel → canvas pixel, clamped to the view.
    fn to_canvas(&self, x: f64, y: f64) -> (i32, i32) {
        let v = self.view;
        let cx = (self.x0 + (x - self.ox) / self.scale).floor().clamp(v.x as f64, (v.x + v.w) as f64 - 1.0);
        let cy = (self.y0 + (y - self.oy) / self.scale).floor().clamp(v.y as f64, (v.y + v.h) as f64 - 1.0);
        (cx as i32, cy as i32)
    }

    /// Canvas position → window position.
    fn to_window(&self, cx: f64, cy: f64) -> (f64, f64) {
        (self.ox + (cx - self.x0) * self.scale, self.oy + (cy - self.y0) * self.scale)
    }

    /// Source range [a, b) on one axis for destination pixel `d`.
    fn span(start: f64, d: usize, scale: f64, lo: usize, hi: usize) -> (usize, usize) {
        let a = ((start + d as f64 / scale).floor() as usize).clamp(lo, hi - 1);
        let b = ((start + (d + 1) as f64 / scale).floor() as usize).clamp(a + 1, hi);
        (a, b)
    }

    /// Draw the canvas (`src`, `rw` pixels wide) into a window buffer `ww`
    /// pixels wide. Downscaling averages every covered source pixel (box
    /// filter) so text stays legible; upscaling picks the nearest pixel.
    fn render(&self, src: &[u32], rw: usize, buf: &mut [u32], ww: usize) {
        let v = self.view;
        let (ox, oy) = (self.ox as usize, self.oy as usize);
        if self.scale >= 1.0 {
            let xmap: Vec<usize> = (0..self.dw).map(|x| Self::span(self.x0, x, self.scale, v.x, v.x + v.w).0).collect();
            for y in 0..self.dh {
                let sy = Self::span(self.y0, y, self.scale, v.y, v.y + v.h).0;
                let srow = &src[sy * rw..(sy + 1) * rw];
                let d = (y + oy) * ww + ox;
                for (out, sx) in buf[d..d + self.dw].iter_mut().zip(&xmap) {
                    *out = srow[*sx];
                }
            }
            return;
        }
        let xr: Vec<(usize, usize)> = (0..self.dw).map(|x| Self::span(self.x0, x, self.scale, v.x, v.x + v.w)).collect();
        let mut acc = vec![[0u32; 3]; self.dw];
        for y in 0..self.dh {
            let (ya, yb) = Self::span(self.y0, y, self.scale, v.y, v.y + v.h);
            acc.iter_mut().for_each(|a| *a = [0; 3]);
            for sy in ya..yb {
                let srow = &src[sy * rw..(sy + 1) * rw];
                for (a, &(xa, xb)) in acc.iter_mut().zip(&xr) {
                    for &p in &srow[xa..xb] {
                        a[0] += (p >> 16) & 0xff;
                        a[1] += (p >> 8) & 0xff;
                        a[2] += p & 0xff;
                    }
                }
            }
            let rows = (yb - ya) as u32;
            let d = (y + oy) * ww + ox;
            for ((out, a), &(xa, xb)) in buf[d..d + self.dw].iter_mut().zip(&acc).zip(&xr) {
                let n = rows * (xb - xa) as u32;
                let h = n / 2;
                *out = ((a[0] + h) / n) << 16 | ((a[1] + h) / n) << 8 | (a[2] + h) / n;
            }
        }
    }
}

/// Height of the session toolbar (RemoteSessionToolbar), logical pixels.
const TOOLBAR: f32 = 40.0;

/// Clickable parts of the viewer chrome.
#[derive(Clone, Copy, Debug, PartialEq)]
enum VHit {
    Monitor,
    Zoom,
    Sound,
    Clipboard,
    Chat,
    Control,
    Disconnect,
    HideToolbar,
    ShowToolbar,
    ChatClose,
    ChatInput,
    ChatSend,
    Cancel,
}

/// The chat panel (SessionToolsView): a draft and whether it has the keyboard.
struct Chat {
    draft: String,
    focused: bool,
}

/// One frame of viewer chrome: the painter, theme and recorded hit regions.
struct Chrome<'a, 'b> {
    p: &'a mut Painter<'b>,
    t: Theme,
    hits: Vec<(VHit, Rect)>,
    pointer: Option<(f32, f32)>,
}

impl Chrome<'_, '_> {
    fn hover(&self, r: Rect) -> bool {
        self.pointer.is_some_and(|(x, y)| r.contains(x, y))
    }

    fn icon_button(&mut self, r: Rect, icon: Icon, c: Color, h: VHit) {
        if self.hover(r) {
            self.p.rrect(r, 6.0, self.t.hover);
        }
        self.p.icon(icon, r.cx(), r.cy(), 15.0, c);
        self.hits.push((h, r));
    }
}

struct App {
    session: Option<ClientSession>,
    /// Connection parameters until the window exists (Login reports its monitor size).
    pending: Option<(Profile, String)>,
    base: ConnectOptions,
    /// Turn clipboard sharing on at the first init (`--clipboard`).
    clipboard_at_start: bool,
    proxy: Option<EventLoopProxy<UiEvent>>,
    generation: u64,
    /// Session over (window closed or partner gone); the Shell drops this viewer.
    done: bool,
    clipboard: Option<arboard::Clipboard>,
    clipboard_sharing: bool,
    last_clipboard: Option<String>,
    download_dir: PathBuf,
    transfers: HashMap<String, String>,
    partner_id: String,
    state: String,
    /// Latest round trip to the partner, in milliseconds.
    ping: Option<u32>,
    close_reason: Option<String>,
    window: Option<Rc<Window>>,
    surface: Option<Surface>,
    /// User's Control toggle; input is forwarded when on and the peer allows it.
    control: bool,
    view_only: bool,
    encoder: Option<Encoder>,
    origin: (i32, i32),
    monitors: Vec<[i32; 4]>,
    /// 0 = all monitors, otherwise 1-based index into `monitors`.
    monitor: usize,
    layout: Option<Layout>,
    /// None = fit the window; Some(s) = s window pixels per remote pixel (F6).
    zoom: Option<f64>,
    /// Which part of a zoomed view is shown; follows the pointer.
    pan_focus: (f64, f64),
    pointer: Option<PhysicalPosition<f64>>,
    modifiers: ModifiersState,
    cursor: CursorState,
    native_cursors: HashMap<i32, CustomCursor>,
    /// Remote cursor handle or local icon now shown on the window.
    shown_cursor: (Option<i32>, CursorIcon),
    audio_decoder: G722Decoder,
    player: Option<Player>,
    sound: bool,
    chat: Option<Chat>,
    /// (sent by me, text), oldest first.
    chat_log: Vec<(bool, String)>,
    unread: usize,
    partner_typing: bool,
    notice: Option<(String, Instant)>,
    toolbar_visible: bool,
    /// Physical rows taken by the toolbar in the last frame.
    top_px: u32,
    /// Chrome hit regions from the last frame, logical pixels.
    hits: Vec<(VHit, Rect)>,
    chat_rect: Option<Rect>,
    hovered: Option<VHit>,
    /// The pointer is over the toolbar, chat panel or another control.
    over_chrome: bool,
    /// Remote mouse buttons pressed through this window (bit per button).
    buttons_down: u8,
}

impl App {
    fn forwarding(&self) -> bool {
        self.control && !self.view_only && self.encoder.is_some() && !self.chat.as_ref().is_some_and(|c| c.focused)
    }

    fn send(&self, payloads: Vec<Vec<u8>>) {
        for p in payloads {
            self.send_one(p);
        }
    }

    fn send_one(&self, payload: Vec<u8>) {
        if let Some(s) = &self.session {
            s.send_input(payload);
        }
    }

    fn command(&self, payload: Vec<u8>, format_flag: bool) {
        if let Some(s) = &self.session {
            s.send_command(payload, format_flag);
        }
    }

    fn close_session(&self) {
        if let Some(s) = &self.session {
            s.close();
        }
    }

    fn set_clipboard_sharing(&mut self, on: bool) {
        let Some(session) = &self.session else { return };
        if on && self.clipboard.is_none() {
            match arboard::Clipboard::new() {
                Ok(c) => self.clipboard = Some(c),
                Err(e) => {
                    self.notify(format!("Clipboard unavailable: {e}"));
                    return;
                }
            }
        }
        session.set_clipboard_sharing(on);
        self.clipboard_sharing = on;
        if on {
            self.push_clipboard();
        }
        self.notify(if on { "Clipboard sharing on" } else { "Clipboard sharing off" });
    }

    /// Send this computer's clipboard text when it changed (on focus and F7).
    fn push_clipboard(&mut self) {
        if !self.clipboard_sharing {
            return;
        }
        let (Some(c), Some(s)) = (self.clipboard.as_mut(), &self.session) else { return };
        if let Ok(text) = c.get_text() {
            if !text.is_empty() && self.last_clipboard.as_deref() != Some(text.as_str()) && s.send_clipboard(&text).is_ok() {
                self.last_clipboard = Some(text);
            }
        }
    }

    fn file_event(&mut self, event: files::Event) {
        let name = |s: &Self, id: &str| s.transfers.get(id).cloned().unwrap_or_else(|| "file".into());
        let text = match event {
            files::Event::Offer(o) => {
                let t = format!("Receiving {} ({} KB)", o.file_name, o.size.div_ceil(1024));
                self.transfers.insert(o.transfer_id, o.file_name);
                t
            }
            files::Event::Progress(id, bytes) => format!("{}: {} KB", name(self, &id), bytes / 1024),
            files::Event::Completed(id) => {
                let n = name(self, &id);
                self.transfers.remove(&id);
                format!("{n} saved to {}", self.download_dir.display())
            }
            files::Event::Canceled(id) => format!("{}: canceled", name(self, &id)),
            files::Event::Failed(id, reason) => format!("{}: failed: {reason}", name(self, &id)),
        };
        // console.rs reports transfers on stderr; a toast shows them here.
        self.notify(text);
    }

    fn release_all(&mut self) {
        self.buttons_down = 0;
        if let Some(e) = self.encoder.as_mut() {
            let out = e.release_all();
            self.send(out);
        }
    }

    fn notify(&mut self, text: impl Into<String>) {
        self.notice = Some((text.into(), Instant::now()));
        self.redraw();
    }

    fn update_title(&self) {
        let Some(w) = &self.window else { return };
        let mut title = format!("{} — LinuxViewer", group_id(&self.partner_id));
        if self.encoder.is_none() {
            title = format!("{} ({})", title, self.state);
        }
        w.set_title(&title);
        w.request_redraw();
    }

    fn set_control(&mut self, on: bool) {
        if !on {
            self.release_all();
        }
        self.control = on;
        self.update_native_cursor(None);
        self.redraw();
    }

    fn redraw(&self) {
        if let Some(w) = &self.window {
            w.request_redraw();
        }
    }

    fn scale(&self) -> f64 {
        self.window.as_ref().map(|w| w.scale_factor()).unwrap_or(1.0)
    }

    /// Logical pointer position.
    fn ui_pointer(&self) -> Option<(f32, f32)> {
        let s = self.scale();
        self.pointer.map(|p| ((p.x / s) as f32, (p.y / s) as f32))
    }

    fn hit_at(&self, p: Option<(f32, f32)>) -> Option<VHit> {
        let (x, y) = p?;
        self.hits.iter().rev().find(|(_, r)| r.contains(x, y)).map(|(h, _)| *h)
    }

    fn toolbar_h(&self) -> f32 {
        if self.toolbar_visible { TOOLBAR } else { 0.0 }
    }

    fn in_chrome(&self, p: Option<(f32, f32)>) -> bool {
        let Some((x, y)) = p else { return false };
        self.layout.is_none() || y < self.toolbar_h() || self.chat_rect.is_some_and(|r| r.contains(x, y))
            || self.hit_at(p).is_some()
    }

    fn remote_pointer(&self) -> Option<(i32, i32)> {
        let (layout, p) = (self.layout?, self.pointer?);
        let (x, y) = layout.to_canvas(p.x, p.y);
        Some((x + self.origin.0, y + self.origin.1))
    }

    fn set_sound(&mut self, on: bool) {
        if on {
            match Player::new() {
                Ok(p) => self.player = Some(p),
                Err(e) => {
                    self.notify(format!("Sound unavailable: {e}"));
                    return;
                }
            }
        } else {
            self.player = None;
        }
        self.sound = on;
        self.command(audio::sound_request(on), true);
        self.notify(if on { "Computer sound on" } else { "Computer sound off" });
    }

    fn play(&mut self, message: AudioMessage) {
        // Decode even while muted so the G.722 predictor stays in step.
        let samples = match message {
            AudioMessage::Encoded(bytes) => match self.audio_decoder.decode(&bytes) {
                Ok(s) => s,
                Err(_) => return,
            },
            AudioMessage::Silence(bytes) => vec![0; bytes / 2],
        };
        if let (true, Some(p)) = (self.sound, &self.player) {
            p.play(&samples);
        }
    }

    /// F6: fit → 100% (one remote pixel per screen pixel) → 200% → fit.
    fn cycle_zoom(&mut self) {
        self.zoom = match self.zoom {
            None => Some(1.0),
            Some(z) if z < 2.0 => Some(2.0),
            Some(_) => None,
        };
        self.redraw();
    }

    fn cycle_monitor(&mut self) {
        if self.monitors.len() < 2 {
            self.notify("The remote computer has one monitor.");
            return;
        }
        self.monitor = (self.monitor + 1) % (self.monitors.len() + 1);
        self.notify(match self.monitor {
            0 => "All monitors".to_string(),
            n => format!("Monitor {n} of {}", self.monitors.len()),
        });
    }

    fn typing(&self, on: bool) {
        let t = chat::viewer_to_host_typing(on);
        self.command(t.payload, t.format_flag);
    }

    /// Open the chat panel with the keyboard in its message field.
    fn focus_chat(&mut self) {
        self.release_all();
        let draft = self.chat.take().map(|c| c.draft).unwrap_or_default();
        self.chat = Some(Chat { draft, focused: true });
        self.unread = 0;
        self.typing(true);
        self.update_native_cursor(None);
        self.redraw();
    }

    /// Give the keyboard back to the remote computer, keeping the panel open.
    fn blur_chat(&mut self) {
        if let Some(c) = self.chat.as_mut().filter(|c| c.focused) {
            c.focused = false;
            self.typing(false);
            self.redraw();
        }
    }

    fn close_chat(&mut self) {
        self.blur_chat();
        self.chat = None;
        self.update_native_cursor(None);
        self.redraw();
    }

    fn send_chat(&mut self) {
        let Some(c) = self.chat.as_mut() else { return };
        let text = std::mem::take(&mut c.draft);
        if text.trim().is_empty() {
            return;
        }
        match chat::viewer_to_host(&text) {
            Ok(m) => {
                self.command(m.payload, m.format_flag);
                println!("You: {text}");
                self.chat_log.push((true, text));
            }
            Err(e) => self.notify(format!("Chat not sent: {e}")),
        }
        self.redraw();
    }

    /// Keys while the chat field has the keyboard. Returns true when consumed;
    /// the local F-key shortcuts other than F8 still work.
    fn chat_key(&mut self, code: KeyCode, pressed: bool, text: Option<&str>) -> bool {
        if !self.chat.as_ref().is_some_and(|c| c.focused) {
            return false;
        }
        if matches!(code, KeyCode::F6 | KeyCode::F7 | KeyCode::F9 | KeyCode::F10 | KeyCode::F11 | KeyCode::F12) {
            return false;
        }
        if !pressed {
            return true;
        }
        match code {
            KeyCode::Escape | KeyCode::F8 => self.close_chat(),
            KeyCode::Enter | KeyCode::NumpadEnter => self.send_chat(),
            KeyCode::Backspace => {
                if let Some(c) = self.chat.as_mut() {
                    if self.modifiers.control_key() {
                        c.draft.clear();
                    } else {
                        c.draft.pop();
                    }
                }
            }
            KeyCode::KeyV if self.modifiers.control_key() => {
                if self.clipboard.is_none() {
                    self.clipboard = arboard::Clipboard::new().ok();
                }
                let pasted = self.clipboard.as_mut().and_then(|c| c.get_text().ok()).unwrap_or_default();
                if let Some(c) = self.chat.as_mut() {
                    c.draft.push_str(&pasted.replace(['\r', '\n'], " "));
                }
            }
            _ if self.modifiers.control_key() => {}
            _ => {
                if let (Some(t), Some(c)) = (text.filter(|t| t.chars().all(|c| !c.is_control())), self.chat.as_mut()) {
                    c.draft.push_str(t);
                }
            }
        }
        self.redraw();
        true
    }

    fn toggle_control(&mut self, event_loop: &ActiveEventLoop) {
        let on = !self.control;
        self.set_control(on);
        self.update_native_cursor(Some(event_loop));
    }

    fn activate(&mut self, hit: VHit, event_loop: &ActiveEventLoop) {
        match hit {
            VHit::Monitor => self.cycle_monitor(),
            VHit::Zoom => self.cycle_zoom(),
            VHit::Sound => {
                let on = !self.sound;
                self.set_sound(on);
            }
            VHit::Clipboard => {
                let on = !self.clipboard_sharing;
                self.set_clipboard_sharing(on);
            }
            VHit::Chat => {
                if self.chat.is_some() { self.close_chat() } else { self.focus_chat() }
            }
            VHit::Control => self.toggle_control(event_loop),
            VHit::Disconnect | VHit::Cancel => {
                self.release_all();
                self.close_session();
                self.done = true;
            }
            VHit::HideToolbar => {
                self.toolbar_visible = false;
                self.notify("Click the tab at the top of the window to show the toolbar again.");
            }
            VHit::ShowToolbar => self.toolbar_visible = true,
            VHit::ChatClose => self.close_chat(),
            VHit::ChatInput => self.focus_chat(),
            VHit::ChatSend => self.send_chat(),
        }
        self.update_native_cursor(Some(event_loop));
        self.redraw();
    }

    /// The remote shape becomes the local pointer while Control is on and
    /// the pointer is over the remote screen; controls get a hand.
    fn update_native_cursor(&mut self, event_loop: Option<&ActiveEventLoop>) {
        let Some(window) = self.window.clone() else { return };
        let want = if self.forwarding() && !self.over_chrome { self.cursor.selected() } else { None };
        if let (Some(h), Some(el), Some(img)) = (want, event_loop, self.cursor.image()) {
            if !self.native_cursors.contains_key(&h) {
                if let Ok(src) = CustomCursor::from_rgba(rgba(img), img.width as u16, img.height as u16,
                                                         img.hot_x as u16, img.hot_y as u16) {
                    self.native_cursors.insert(h, el.create_custom_cursor(src));
                }
            }
        }
        let show = want.filter(|h| self.native_cursors.contains_key(h) && self.cursor.image().is_some());
        let icon = match self.hovered {
            Some(VHit::ChatInput) => CursorIcon::Text,
            Some(_) => CursorIcon::Pointer,
            None => CursorIcon::Default,
        };
        if (show, icon) == self.shown_cursor {
            return;
        }
        match show {
            Some(h) => window.set_cursor(self.native_cursors[&h].clone()),
            None => window.set_cursor(icon),
        }
        self.shown_cursor = (show, icon);
    }

    /// Place `view` below the toolbar in a `w`×`h` physical window.
    fn place(&self, w: u32, h: u32, view: View) -> Option<Layout> {
        let top = self.top_px.min(h);
        let mut l = match self.zoom {
            None => Layout::fit(w, h - top, view),
            Some(z) => Layout::new(w, h - top, view, z, self.pan_focus),
        }?;
        l.oy += top as f64;
        Some(l)
    }

    fn draw(&mut self) {
        let Some(window) = self.window.clone() else { return };
        let Some(mut surface) = self.surface.take() else { return };
        self.paint(&window, &mut surface);
        self.surface = Some(surface);
    }

    fn paint(&mut self, window: &Window, surface: &mut Surface) {
        let forwarding = self.forwarding();
        let size = window.inner_size();
        let (Some(w), Some(h)) = (NonZeroU32::new(size.width), NonZeroU32::new(size.height)) else { return };
        if surface.resize(w, h).is_err() {
            return;
        }
        let Ok(mut buf) = surface.buffer_mut() else { return };
        let theme = Theme::detect(window.theme());
        let scale = window.scale_factor();
        self.top_px = (self.toolbar_h() as f64 * scale).round() as u32;
        buf.fill(if theme.dark { 0x0016_1618 } else { 0x0023_2325 });
        let (ww, wh) = (size.width as usize, size.height as usize);
        self.layout = None;
        let mut misfit = false;
        if let Some(shared) = self.session.as_ref().map(|s| s.screen.clone()) {
            let screen = shared.lock().unwrap();
            if let Some(r) = screen.as_ref().filter(|_| self.encoder.is_some()) {
                let (rw, rh) = (r.width() as usize, r.height() as usize);
                let full = View { x: 0, y: 0, w: rw, h: rh };
                let view = match self.monitor {
                    0 => full,
                    n => self.monitors.get(n - 1).and_then(|m| monitor_view(*m, self.origin, rw, rh)).unwrap_or_else(|| {
                        misfit = true;
                        full
                    }),
                };
                if let Some(l) = self.place(size.width, size.height, view) {
                    self.layout = Some(l);
                    l.render(r.pixels(), rw, &mut buf, ww);
                    // Overlay the remote pointer while not controlling (the local
                    // pointer stands in for it otherwise).
                    if !forwarding {
                        if let Some((px, py)) = self.cursor.position {
                            let img = self.cursor.image().cloned().unwrap_or_else(crate::cursor::default_arrow);
                            let (x, y) = l.to_window((px - self.origin.0) as f64, (py - self.origin.1) as f64);
                            let (x, y) = (x - img.hot_x as f64, y - img.hot_y as f64);
                            blend(&mut buf, ww, wh, &img, x as i64, y as i64);
                        }
                    }
                }
            }
        }
        let mut p = Painter::new(&mut buf, size.width, size.height, scale);
        let mut c = Chrome { t: theme, hits: Vec::new(), pointer: self.ui_pointer(), p: &mut p };
        self.chrome(&mut c);
        let hits = std::mem::take(&mut c.hits);
        drop(c);
        drop(p);
        let _ = buf.present();
        self.hits = hits;
        if misfit && self.notice.is_none() {
            let n = self.monitor;
            self.notify(format!("Monitor {n} does not fit the received desktop image, so all monitors are shown."));
        }
    }

    fn chrome(&mut self, c: &mut Chrome) {
        let t = c.t;
        let (w, h) = (c.p.w, c.p.h);
        let top = self.toolbar_h();
        let area = Rect::new(0.0, top, w, (h - top).max(0.0));
        if self.layout.is_none() {
            self.connecting_card(c, area);
        }
        self.chat_rect = None;
        if self.chat.is_some() {
            self.chat_panel(c, area);
        }
        if let Some((text, _)) = &self.notice {
            let right = self.chat_rect.map(|r| r.x - 12.0).unwrap_or(w);
            let max_w = (right - 32.0).min(620.0);
            let tw = gfx::measure(text, 12.5, Face::Regular).min(max_w - 32.0);
            let r = Rect::new((right / 2.0 - (tw + 32.0) / 2.0).round(), area.bottom() - 52.0, tw + 32.0, 34.0);
            c.p.shadow(r, 17.0, 0x30_000000, 8.0, 2.0);
            c.p.rrect(r, 17.0, if t.dark { 0xf03a_3a3c } else { 0xeb1d_1d1f });
            c.p.text_centered(Rect::new(r.x + 16.0, r.y, r.w - 32.0, r.h), text, 12.5, Face::Regular, 0xffff_ffff);
        }
        if self.toolbar_visible {
            self.toolbar(c);
        } else {
            let r = Rect::new((w / 2.0 - 26.0).round(), -8.0, 52.0, 24.0);
            let hover = c.hover(r);
            c.p.shadow(r, 8.0, 0x30_000000, 4.0, 1.0);
            c.p.rrect(r, 8.0, if hover { t.card } else { alpha(t.card, 0.85) });
            c.p.icon(Icon::ChevronDown, r.cx(), 8.0, 14.0, t.secondary);
            c.hits.push((VHit::ShowToolbar, r));
        }
        // Tooltip for the hovered toolbar control.
        if let Some((hit, r)) = c.pointer.and_then(|(x, y)| c.hits.iter().rev().find(|(_, r)| r.contains(x, y)).copied()) {
            if let Some(tip) = self.tooltip(hit) {
                let tw = gfx::measure(&tip, 11.5, Face::Regular) + 20.0;
                let x = (r.cx() - tw / 2.0).clamp(6.0, (w - tw - 6.0).max(6.0));
                let tr = Rect::new(x, r.bottom() + 8.0, tw, 24.0);
                c.p.shadow(tr, 6.0, 0x30_000000, 6.0, 1.0);
                c.p.card(tr, 6.0, t.card, t.border);
                c.p.text_centered(tr, &tip, 11.5, Face::Regular, t.text);
            }
        }
    }

    fn tooltip(&self, hit: VHit) -> Option<String> {
        Some(match hit {
            VHit::Monitor => "Show another monitor (F9)".into(),
            VHit::Zoom => if self.zoom.is_none() { "Fit to window — click for actual size (F6)".into() } else { "Zoom (F6)".into() },
            VHit::Sound => if self.sound { "Computer sound is on (F11)".into() } else { "Play the computer's sound here (F11)".into() },
            VHit::Clipboard => if self.clipboard_sharing { "Clipboard is shared (F7)".into() } else { "Share the clipboard (F7)".into() },
            VHit::Chat => "Chat (F8)".into(),
            VHit::Control => if self.view_only {
                "The other computer allows viewing only".into()
            } else if self.control {
                "Click to stop sending your keyboard and mouse (F12)".into()
            } else {
                "Click to control the other computer (F12)".into()
            },
            VHit::Disconnect => "End the connection to this computer".into(),
            VHit::HideToolbar => "Hide the toolbar".into(),
            VHit::ShowToolbar => "Show the toolbar".into(),
            _ => return None,
        })
    }

    /// RemoteSessionToolbar: who and how fast at the left, grouped tools,
    /// then Control and Disconnect at the right.
    fn toolbar(&self, c: &mut Chrome) {
        let t = c.t;
        let w = c.p.w;
        c.p.fill(Rect::new(0.0, 0.0, w, TOOLBAR), t.page);
        c.p.fill(Rect::new(0.0, TOOLBAR - 1.0, w, 1.0), t.border);
        let y = 8.0;
        let bh = 24.0;
        let connected = self.encoder.is_some();

        // Right side, from the edge inwards.
        let mut rx = w - 8.0;
        c.icon_button(Rect::new(rx - 26.0, y, 26.0, bh), Icon::ChevronUp, t.secondary, VHit::HideToolbar);
        rx -= 32.0;
        let dw = gfx::measure("Disconnect", 12.0, Face::Bold) + 36.0;
        let r = Rect::new(rx - dw, y, dw, bh);
        c.p.rrect(r, 6.0, alpha(t.red, if c.hover(r) { 0.18 } else { 0.1 }));
        c.p.icon(Icon::Power, r.x + 14.0, r.cy(), 13.0, t.red);
        c.p.text_in(Rect::new(r.x + 26.0, r.y, dw - 28.0, bh), "Disconnect", 12.0, Face::Bold, t.red);
        c.hits.push((VHit::Disconnect, r));
        rx -= dw + 9.0;
        c.p.fill(Rect::new(rx, 11.0, 1.0, 18.0), t.border);
        rx -= 9.0;
        let controlling = self.control && !self.view_only && connected;
        let label = if controlling { "Controlling" } else { "View only" };
        let cw = gfx::measure(label, 12.0, Face::Bold) + 36.0;
        let r = Rect::new(rx - cw, y, cw, bh);
        let enabled = connected && !self.view_only;
        let hover = enabled && c.hover(r);
        let (bg, fg) = if controlling {
            (if hover { gfx::mix(t.accent, 0xff00_0000, 0.1) } else { t.accent }, 0xffff_ffff)
        } else {
            (if hover { alpha(t.quiet, 2.0) } else { alpha(t.quiet, 1.4) }, if enabled { t.text } else { t.secondary })
        };
        c.p.rrect(r, 6.0, bg);
        c.p.icon(if controlling { Icon::Mouse } else { Icon::Eye }, r.x + 14.0, r.cy(), 14.0, fg);
        c.p.text_in(Rect::new(r.x + 26.0, r.y, cw - 28.0, bh), label, 12.0, Face::Bold, fg);
        c.hits.push((VHit::Control, r));
        rx -= cw + 10.0;

        // Tool groups.
        let zoom_label = match self.zoom {
            None => "Fit".to_string(),
            Some(z) => format!("{:.0}%", z * 100.0),
        };
        let monitor_label = match self.monitor {
            0 => "All".to_string(),
            n => format!("{n}/{}", self.monitors.len()),
        };
        // (hit, icon, label, active)
        let mut groups: Vec<Vec<(VHit, Icon, Option<String>, bool)>> = Vec::new();
        if self.monitors.len() > 1 {
            groups.push(vec![(VHit::Monitor, Icon::Computer, Some(monitor_label), false)]);
        }
        groups.push(vec![
            (VHit::Zoom, if self.zoom.is_none() { Icon::Fit } else { Icon::Actual }, Some(zoom_label), false),
            (VHit::Sound, if self.sound { Icon::Speaker } else { Icon::SpeakerOff }, None, self.sound),
        ]);
        groups.push(vec![
            (VHit::Clipboard, Icon::Clipboard, None, self.clipboard_sharing),
            (VHit::Chat, Icon::Chat, None, self.chat.is_some()),
        ]);
        let item_w = |label: &Option<String>| 28.0 + label.as_ref().map(|l| gfx::measure(l, 11.5, Face::Regular) + 2.0).unwrap_or(0.0);
        let groups_w: f32 = groups.iter().map(|g| g.iter().map(|i| item_w(&i.2)).sum::<f32>() + 6.0 + 8.0).sum();

        // Left: computer, status dot, name and ping.
        let mut x = 12.0;
        c.p.icon(Icon::Computer, x + 9.0, TOOLBAR / 2.0, 17.0, t.secondary);
        c.p.circle(x + 16.0, TOOLBAR / 2.0 + 5.0, 4.5, t.page);
        c.p.circle(x + 16.0, TOOLBAR / 2.0 + 5.0, 3.0, if connected { t.green } else { t.orange });
        x += 28.0;
        let name = group_id(&self.partner_id);
        let ping = self.ping.map(|ms| format!("{ms} ms"));
        let ping_w = ping.as_ref().map(|p| gfx::measure(p, 11.5, Face::Regular) + 18.0).unwrap_or(0.0);
        let room = rx - x - groups_w - 12.0;
        if room > 50.0 {
            let nw = gfx::measure(&name, 12.5, Face::Bold).min(room - ping_w - 8.0).max(0.0);
            if nw > 30.0 {
                c.p.text_in(Rect::new(x, 0.0, nw, TOOLBAR), &name, 12.5, Face::Bold, t.text);
                x += nw + 10.0;
            }
            if let (Some(p), Some(ms)) = (ping, self.ping) {
                if x + ping_w < rx - groups_w {
                    let pc = gfx::ping_color(&t, ms);
                    c.p.icon(Icon::Network, x + 6.0, TOOLBAR / 2.0, 12.0, pc);
                    c.p.text_in(Rect::new(x + 15.0, 0.0, ping_w - 15.0, TOOLBAR), &p, 11.5, Face::Regular, pc);
                    x += ping_w;
                }
            }
        }
        x += 6.0;
        for g in groups {
            let gw: f32 = g.iter().map(|i| item_w(&i.2)).sum::<f32>() + 6.0;
            if x + gw > rx {
                break;
            }
            c.p.rrect(Rect::new(x, 6.0, gw, 28.0), 8.0, t.quiet);
            let mut ix = x + 3.0;
            for (hit, icon, label, active) in g {
                let iw = item_w(&label);
                let r = Rect::new(ix, y, iw, bh);
                let fg = if !connected { t.tertiary } else if active { t.accent } else { t.text };
                if active {
                    c.p.rrect(r, 6.0, alpha(t.accent, 0.14));
                } else if connected && c.hover(r) {
                    c.p.rrect(r, 6.0, alpha(t.text, 0.08));
                }
                c.p.icon(icon, ix + 14.0, r.cy(), 15.0, fg);
                if let Some(l) = &label {
                    c.p.text_in(Rect::new(ix + 25.0, r.y, iw - 25.0, bh), l, 11.5, Face::Regular, fg);
                }
                if hit == VHit::Chat && self.unread > 0 {
                    c.p.circle(r.right() - 6.0, r.y + 5.0, 4.0, t.red);
                }
                if connected {
                    c.hits.push((hit, r));
                }
                ix += iw;
            }
            x += gw + 8.0;
        }
    }

    /// Shown until the first screen arrives (SessionProgressView).
    fn connecting_card(&self, c: &mut Chrome, area: Rect) {
        let t = c.t;
        c.p.fill(area, t.page);
        let w = (area.w - 32.0).min(380.0);
        let lines = gfx::wrap(&self.state, 12.5, Face::Regular, w - 48.0);
        let lh = gfx::line_height(12.5);
        let h = 24.0 + 44.0 + 14.0 + 24.0 + lines.len() as f32 * lh + 18.0 + 32.0 + 24.0;
        let r = Rect::new((area.cx() - w / 2.0).round(), (area.cy() - h / 2.0).round().max(area.y + 8.0), w, h);
        c.p.shadow(r, 14.0, t.shadow, 4.0, 1.0);
        c.p.card(r, 14.0, t.card, t.border);
        let mut y = r.y + 24.0;
        let badge = Rect::new(r.cx() - 22.0, y, 44.0, 44.0);
        c.p.rrect(badge, 12.0, alpha(t.accent, 0.1));
        c.p.icon(Icon::Computer, badge.cx(), badge.cy(), 24.0, t.accent);
        y += 44.0 + 14.0;
        c.p.text_centered(Rect::new(r.x + 24.0, y, w - 48.0, 24.0), &format!("Connecting to {}", group_id(&self.partner_id)),
                          15.0, Face::Bold, t.text);
        y += 24.0;
        for line in &lines {
            c.p.text_centered(Rect::new(r.x + 24.0, y, w - 48.0, lh), line, 12.5, Face::Regular, t.secondary);
            y += lh;
        }
        y += 18.0;
        let bw = gfx::measure("Cancel", 13.0, Face::Bold) + 32.0;
        let b = Rect::new(r.cx() - bw / 2.0, y, bw, 32.0);
        c.p.rrect(b, 8.0, if c.hover(b) { alpha(t.quiet, 2.0) } else { t.quiet });
        c.p.text_centered(b, "Cancel", 13.0, Face::Bold, t.text);
        c.hits.push((VHit::Cancel, b));
    }

    fn chat_panel(&mut self, c: &mut Chrome, area: Rect) {
        let t = c.t;
        let Some(chat) = self.chat.as_ref() else { return };
        let pw = (area.w - 24.0).clamp(220.0, 330.0);
        let ph = (area.h - 24.0).clamp(180.0, 460.0);
        let r = Rect::new(area.right() - 12.0 - pw, area.bottom() - 12.0 - ph, pw, ph);
        self.chat_rect = Some(r);
        c.p.shadow(r, 14.0, 0x30_000000, 14.0, 4.0);
        c.p.card(r, 14.0, t.card, t.border);
        c.p.icon(Icon::Chat, r.x + 24.0, r.y + 24.0, 16.0, t.accent);
        c.p.text_in(Rect::new(r.x + 40.0, r.y + 12.0, pw - 80.0, 24.0), &format!("Chat with {}", group_id(&self.partner_id)),
                    13.5, Face::Bold, t.text);
        c.icon_button(Rect::new(r.right() - 36.0, r.y + 11.0, 26.0, 26.0), Icon::Close, t.secondary, VHit::ChatClose);
        c.p.fill(Rect::new(r.x, r.y + 48.0, pw, 1.0), t.border);

        // Message field and send button.
        let input = Rect::new(r.x + 12.0, r.bottom() - 48.0, pw - 24.0 - 42.0, 36.0);
        c.p.rrect(input, 10.0, t.field);
        if chat.focused {
            c.p.rrect_stroke(input, 10.0, t.accent, 1.5);
        } else {
            c.p.rrect_stroke(input, 10.0, t.border, 1.0);
        }
        let tx = input.x + 12.0;
        let avail = input.w - 24.0;
        if chat.draft.is_empty() {
            let hint = if chat.focused { "Message" } else { "Click to type a message" };
            c.p.text_in(Rect::new(tx, input.y, avail, input.h), hint, 12.5, Face::Regular, t.tertiary);
            if chat.focused {
                c.p.rrect(Rect::new(tx, input.cy() - 8.0, 1.5, 16.0), 0.5, t.accent);
            }
        } else {
            let mut shown = chat.draft.clone();
            while gfx::measure(&shown, 12.5, Face::Regular) > avail - 4.0 && !shown.is_empty() {
                shown.remove(0);
            }
            let tw = c.p.text_in(Rect::new(tx, input.y, avail, input.h), &shown, 12.5, Face::Regular, t.text);
            if chat.focused {
                c.p.rrect(Rect::new(tx + tw + 1.0, input.cy() - 8.0, 1.5, 16.0), 0.5, t.accent);
            }
        }
        c.hits.push((VHit::ChatInput, input));
        let send = Rect::new(input.right() + 8.0, input.y + 1.0, 34.0, 34.0);
        let can_send = !chat.draft.trim().is_empty();
        let send_c = if can_send { t.accent } else { alpha(t.accent, 0.4) };
        c.p.circle(send.cx(), send.cy(), 16.0, if can_send && c.hover(send) { gfx::mix(send_c, 0xff00_0000, 0.1) } else { send_c });
        c.p.icon(Icon::ChevronUp, send.cx(), send.cy(), 16.0, 0xffff_ffff);
        c.hits.push((VHit::ChatSend, send));

        // Messages, newest at the bottom.
        let mut bottom = input.y - 10.0;
        if self.partner_typing {
            c.p.text_in(Rect::new(r.x + 16.0, bottom - 18.0, pw - 32.0, 18.0), "Partner is typing…", 11.5, Face::Regular, t.secondary);
            bottom -= 22.0;
        }
        let top = r.y + 56.0;
        let lh = gfx::line_height(12.5);
        let max_bubble = pw * 0.78;
        c.p.clip(Some(Rect::new(r.x, top, pw, (bottom - top).max(0.0))));
        if self.chat_log.is_empty() {
            for (i, line) in gfx::wrap("Messages you send appear on the other computer.", 12.0, Face::Regular, pw - 48.0).iter().enumerate() {
                c.p.text_centered(Rect::new(r.x + 24.0, top + 40.0 + i as f32 * lh, pw - 48.0, lh), line, 12.0, Face::Regular, t.secondary);
            }
        }
        let mut y = bottom;
        for (mine, text) in self.chat_log.iter().rev() {
            if y < top {
                break;
            }
            let lines = gfx::wrap(text, 12.5, Face::Regular, max_bubble - 24.0);
            let bw = lines.iter().map(|l| gfx::measure(l, 12.5, Face::Regular)).fold(0.0, f32::max) + 24.0;
            let bh = lines.len() as f32 * lh + 14.0;
            y -= bh;
            let x = if *mine { r.right() - 14.0 - bw } else { r.x + 14.0 };
            let (bg, fg) = if *mine {
                (t.accent, 0xffff_ffff)
            } else {
                (if t.dark { rgb(0x3a3a3c) } else { rgb(0xe9e9eb) }, t.text)
            };
            c.p.rrect(Rect::new(x, y, bw, bh), 14.0, bg);
            for (i, line) in lines.iter().enumerate() {
                c.p.text_in(Rect::new(x + 12.0, y + 7.0 + i as f32 * lh, bw - 20.0, lh), line, 12.5, Face::Regular, fg);
            }
            y -= 6.0;
        }
        c.p.clip(None);
    }
}

fn rgba(img: &CursorImage) -> Vec<u8> {
    img.pixels.iter().flat_map(|p| [(p >> 16) as u8, (p >> 8) as u8, *p as u8, (p >> 24) as u8]).collect()
}

fn blend(buf: &mut [u32], ww: usize, wh: usize, img: &CursorImage, x0: i64, y0: i64) {
    for y in 0..img.height {
        let dy = y0 + y as i64;
        if dy < 0 || dy >= wh as i64 {
            continue;
        }
        for x in 0..img.width {
            let dx = x0 + x as i64;
            let p = img.pixels[y * img.width + x];
            let a = p >> 24;
            if dx < 0 || dx >= ww as i64 || a == 0 {
                continue;
            }
            let d = &mut buf[dy as usize * ww + dx as usize];
            let mix = |s: u32, t: u32| (s * a + t * (255 - a)) / 255;
            let ch = |v: u32, sh: u32| (v >> sh) & 0xff;
            *d = mix(ch(p, 16), ch(*d, 16)) << 16 | mix(ch(p, 8), ch(*d, 8)) << 8 | mix(ch(p, 0), ch(*d, 0));
        }
    }
}

/// The viewer window. The Shell drives it and drops it once `done` is set.
impl App {
    fn open(&mut self, event_loop: &ActiveEventLoop) {
        if self.window.is_some() {
            return;
        }
        let attrs = Window::default_attributes()
            .with_title(format!("{} — LinuxViewer", group_id(&self.partner_id)))
            .with_inner_size(LogicalSize::new(1100.0, 720.0))
            .with_min_inner_size(LogicalSize::new(560.0, 360.0));
        let window = match event_loop.create_window(attrs) {
            Ok(w) => Rc::new(w),
            Err(e) => {
                self.close_reason = Some(format!("Could not open a window: {e}"));
                self.close_session();
                self.done = true;
                return;
            }
        };
        let surface = softbuffer::Context::new(window.clone()).and_then(|c| Surface::new(&c, window.clone()));
        match surface {
            Ok(s) => self.surface = Some(s),
            Err(e) => {
                self.close_reason = Some(format!("Could not draw to the window: {e}"));
                self.close_session();
                self.done = true;
                return;
            }
        }
        window.set_ime_allowed(false);
        let local_screen = window.current_monitor().or_else(|| event_loop.primary_monitor())
            .map(|m| (m.size().width, m.size().height));
        self.window = Some(window);
        self.update_title();
        // Wayland maps a window only once it has presented a buffer.
        self.redraw();
        let Some((profile, password)) = self.pending.take() else { return };
        let proxy = self.proxy.take().expect("proxy");
        let generation = self.generation;
        // console.rs reads stdin chat and reports transfers; the clipboard is
        // synced here (F7), never by both.
        let options = ConnectOptions {
            local_screen, download_dir: Some(self.download_dir.clone()), console: true, clipboard: false,
            chat_on_stdout: false, ..std::mem::take(&mut self.base)
        };
        match client::connect_with(&profile, &self.partner_id, &password, options, Box::new(move |e| {
            let _ = proxy.send_event(UiEvent::Client(generation, e));
        })) {
            Ok(s) => self.session = Some(s),
            Err(e) => {
                self.close_reason = Some(e.to_string());
                self.done = true;
            }
        }
    }

    fn client_event(&mut self, event_loop: &ActiveEventLoop, event: ClientEvent) {
        match event {
            ClientEvent::Status(s) => {
                self.state = s;
                self.update_title();
            }
            ClientEvent::Connected { width, height } => {
                let first = self.encoder.is_none();
                self.state = format!("Connected, {width}×{height}");
                let version = self.session.as_ref().map(|s| s.partner_version()).unwrap_or_default();
                if first {
                    self.encoder = Some(Encoder::new(input::supports_binary_keyboard(&version)));
                }
                let shared = self.session.as_ref().map(|s| s.screen.clone());
                if let Some(r) = shared.as_ref().and_then(|s| s.lock().ok()).as_deref().and_then(|s| s.as_ref()) {
                    self.origin = r.init().origin();
                    let monitors = r.init().monitors();
                    // A re-init without monitor metadata keeps the previous list.
                    if !monitors.is_empty() {
                        self.monitors = monitors;
                    }
                }
                if self.monitor > self.monitors.len() {
                    self.monitor = 0;
                }
                // ConnectionModel: ask for cursor positions after every init.
                self.command(b"28|||1".to_vec(), false);
                if self.sound {
                    self.command(audio::sound_request(true), true);
                }
                if first && self.clipboard_at_start {
                    self.set_clipboard_sharing(true);
                }
                if first {
                    if let Some(w) = &self.window {
                        if let Some(m) = w.current_monitor() {
                            let ms = m.size();
                            let bar = (TOOLBAR as f64 * w.scale_factor()).round();
                            let s = (ms.width as f64 * 0.9 / width as f64).min((ms.height as f64 * 0.9 - bar) / height as f64).min(1.0);
                            let _ = w.request_inner_size(winit::dpi::PhysicalSize::new(
                                (width as f64 * s) as u32, (height as f64 * s + bar) as u32));
                        }
                    }
                    self.notify("Connected. Drop files on this window to send them. F10 lists shortcuts.");
                }
                self.update_title();
                self.update_native_cursor(Some(event_loop));
            }
            ClientEvent::FrameReady => self.redraw(),
            ClientEvent::Cursor(c) => {
                let moved = matches!(c, crate::cursor::Cursor::Position { .. });
                if let Some(request) = self.cursor.apply(c) {
                    self.send_one(request);
                }
                self.update_native_cursor(Some(event_loop));
                if moved && !self.forwarding() {
                    self.redraw();
                }
            }
            ClientEvent::ViewOnly(v) => {
                if v {
                    self.release_all();
                }
                self.view_only = v;
                if v {
                    self.notify("The other computer allows viewing only.");
                }
                self.update_native_cursor(Some(event_loop));
                self.redraw();
            }
            ClientEvent::Audio(m) => self.play(m),
            ClientEvent::Clipboard(text) => {
                if self.clipboard_sharing {
                    if let Some(c) = self.clipboard.as_mut() {
                        if c.set_text(text.clone()).is_ok() {
                            self.last_clipboard = Some(text);
                        }
                    }
                }
            }
            ClientEvent::File(e) => self.file_event(e),
            ClientEvent::Chat(ChatEvent::Message(text)) => {
                println!("Partner: {text}");
                self.partner_typing = false;
                self.chat_log.push((false, text.clone()));
                if self.chat.is_none() {
                    self.unread += 1;
                    self.notify(format!("Partner: {text}"));
                } else {
                    self.redraw();
                }
            }
            ClientEvent::Chat(ChatEvent::Typing(typing)) => {
                self.partner_typing = typing;
                self.redraw();
            }
            ClientEvent::Latency(ms) => {
                self.ping = Some(ms);
                self.redraw();
            }
            ClientEvent::Closed(reason) => {
                self.close_reason = Some(reason);
                self.done = true;
            }
            #[allow(unreachable_patterns)]
            _ => {}
        }
    }

    fn about_to_wait(&mut self, event_loop: &ActiveEventLoop) {
        match self.notice {
            Some((_, at)) if at.elapsed() >= NOTICE_TIME => {
                self.notice = None;
                self.redraw();
                event_loop.set_control_flow(ControlFlow::Wait);
            }
            Some((_, at)) => event_loop.set_control_flow(ControlFlow::WaitUntil(at + NOTICE_TIME)),
            None => event_loop.set_control_flow(ControlFlow::Wait),
        }
    }

    fn window_event(&mut self, event_loop: &ActiveEventLoop, event: WindowEvent) {
        match event {
            WindowEvent::CloseRequested => {
                self.release_all();
                self.close_session();
                self.done = true;
            }
            WindowEvent::RedrawRequested => self.draw(),
            // The surface is resized to the physical inner size on every draw.
            WindowEvent::Resized(_) | WindowEvent::ScaleFactorChanged { .. } | WindowEvent::ThemeChanged(_) => self.redraw(),
            WindowEvent::Focused(false) => self.release_all(),
            WindowEvent::Focused(true) => self.push_clipboard(),
            WindowEvent::DroppedFile(path) => {
                let Some(s) = &self.session else { return };
                match s.send_file(&path) {
                    Ok(o) => {
                        self.transfers.insert(o.transfer_id.clone(), o.file_name.clone());
                        self.notify(format!("Offering {}", o.file_name));
                    }
                    Err(e) => self.notify(format!("Could not send {}: {e}", path.display())),
                }
            }
            WindowEvent::ModifiersChanged(m) => {
                self.modifiers = m.state();
                let st = self.modifiers;
                let flags = [(st.shift_key(), input::SHIFT), (st.control_key(), input::CONTROL),
                             (st.alt_key(), input::ALT), (st.super_key(), input::SUPER)]
                    .iter().filter(|f| f.0).fold(0, |a, f| a | f.1);
                if self.forwarding() {
                    let enc = self.encoder.as_mut().unwrap();
                    let caps = enc.modifiers_state() & input::CAPS_LOCK;
                    let out = enc.modifiers(flags | caps);
                    self.send(out);
                }
            }
            WindowEvent::CursorMoved { position, .. } => {
                self.pointer = Some(position);
                let p = self.ui_pointer();
                let hovered = self.hit_at(p);
                self.over_chrome = self.in_chrome(p);
                if hovered != self.hovered {
                    self.hovered = hovered;
                    self.redraw();
                }
                self.update_native_cursor(Some(event_loop));
                // A zoomed view pans with the pointer: its position across the
                // window selects the same fraction of the remote screen.
                if let (Some(z), Some(l), false) = (self.zoom, self.layout, self.over_chrome) {
                    let top = self.top_px as f64;
                    let focus = (position.x / l.ww as f64, ((position.y - top) / l.wh as f64).clamp(0.0, 1.0));
                    if focus != self.pan_focus {
                        self.pan_focus = focus;
                        self.layout = Layout::new(l.ww, l.wh, l.view, z, focus).map(|mut n| {
                            n.oy += top;
                            n
                        });
                        self.redraw();
                    }
                }
                if self.forwarding() && (!self.over_chrome || self.buttons_down != 0) {
                    if let Some((x, y)) = self.remote_pointer() {
                        let out = self.encoder.as_mut().unwrap().pointer_moved(x, y);
                        self.send(out);
                    }
                }
            }
            WindowEvent::CursorLeft { .. } => {
                self.pointer = None;
                if self.hovered.take().is_some() {
                    self.redraw();
                }
            }
            WindowEvent::MouseInput { state, button, .. } => {
                let pressed = state == ElementState::Pressed;
                if pressed && button == MouseButton::Left {
                    if let Some(hit) = self.hit_at(self.ui_pointer()) {
                        self.activate(hit, event_loop);
                        return;
                    }
                }
                let b = match button {
                    MouseButton::Left => 0,
                    MouseButton::Right => 1,
                    MouseButton::Middle => 2,
                    _ => return,
                };
                let bit = 1u8 << b;
                if pressed {
                    if self.over_chrome {
                        return;
                    }
                    // Clicking the remote screen gives it the keyboard back.
                    self.blur_chat();
                    self.update_native_cursor(Some(event_loop));
                    if !self.forwarding() {
                        return;
                    }
                    self.buttons_down |= bit;
                } else {
                    // Release what was pressed remotely, wherever the pointer is now.
                    if self.buttons_down & bit == 0 || self.encoder.is_none() {
                        return;
                    }
                    self.buttons_down &= !bit;
                }
                let pos = self.remote_pointer();
                let out = self.encoder.as_mut().unwrap().pointer_button(b, pressed, pos);
                self.send(out);
            }
            WindowEvent::MouseWheel { delta, .. } => {
                if !self.forwarding() || self.over_chrome {
                    return;
                }
                let lines = match delta {
                    MouseScrollDelta::LineDelta(_, y) => y as f64,
                    MouseScrollDelta::PixelDelta(p) => p.y / 40.0,
                };
                let out = self.encoder.as_mut().unwrap().scroll(lines);
                self.send(out);
            }
            WindowEvent::KeyboardInput { event, is_synthetic, .. } => {
                if is_synthetic {
                    return;
                }
                let PhysicalKey::Code(code) = event.physical_key else { return };
                let pressed = event.state == ElementState::Pressed;
                let text = event.text.as_ref().map(|t| t.as_str());
                if self.chat_key(code, pressed, text) {
                    return;
                }
                let ctrl_alt_c = code == KeyCode::KeyC && self.modifiers.control_key() && self.modifiers.alt_key();
                let local = matches!(code, KeyCode::F6 | KeyCode::F7 | KeyCode::F8 | KeyCode::F9 | KeyCode::F10 | KeyCode::F11 | KeyCode::F12) || ctrl_alt_c;
                if local {
                    if !pressed || event.repeat || self.encoder.is_none() && code != KeyCode::F10 {
                        return;
                    }
                    match code {
                        KeyCode::F8 => self.activate(VHit::Chat, event_loop),
                        KeyCode::F7 => self.activate(VHit::Clipboard, event_loop),
                        KeyCode::F6 => self.cycle_zoom(),
                        KeyCode::F9 => self.cycle_monitor(),
                        KeyCode::F10 => self.notify(HELP),
                        KeyCode::F11 => self.activate(VHit::Sound, event_loop),
                        _ => {
                            if ctrl_alt_c {
                                // Ctrl/Alt went down remotely; let them go first.
                                self.release_all();
                            }
                            self.toggle_control(event_loop);
                        }
                    }
                    return;
                }
                if !self.forwarding() {
                    return;
                }
                let enc = self.encoder.as_mut().unwrap();
                if code == KeyCode::CapsLock && pressed && !event.repeat {
                    let m = enc.modifiers_state() ^ input::CAPS_LOCK;
                    enc.modifiers(m);
                }
                let out = enc.key(code.into(), pressed, text);
                self.send(out);
            }
            WindowEvent::Ime(Ime::Commit(text)) => {
                if self.forwarding() {
                    let out = self.encoder.as_mut().unwrap().text(&text);
                    self.send(out);
                }
            }
            _ => {}
        }
    }
}

pub fn run(profile: Profile, partner_id: &str, password: &str) -> Result<()> {
    run_with(profile, partner_id, password, ConnectOptions::default())
}

/// `base.download_dir` (default ~/Downloads) receives files; `base.clipboard`
/// starts with clipboard sharing on. The monitor size fills `local_screen`.
pub fn run_with(profile: Profile, partner_id: &str, password: &str, base: ConnectOptions) -> Result<()> {
    let event_loop = EventLoop::<UiEvent>::with_user_event().build()?;
    let proxy = event_loop.create_proxy();
    let viewer = new_viewer(profile, partner_id, password, base, Some(proxy.clone()), 1);
    let mut shell = Shell { proxy, viewers: vec![viewer], launcher: None, result: None, generation: 1 };
    event_loop.run_app(&mut shell)?;
    match shell.result {
        Some(reason) => Err(reason.into()),
        None => Ok(()),
    }
}

/// The connect window (MacViewer's main window): partner ID, password,
/// recents, and "Share this screen". Connecting opens a viewer window.
pub fn run_gui() -> Result<()> {
    let event_loop = EventLoop::<UiEvent>::with_user_event().build()?;
    let proxy = event_loop.create_proxy();
    let launcher = Launcher::new(proxy.clone());
    let mut shell = Shell { proxy, viewers: Vec::new(), launcher: Some(launcher), result: None, generation: 0 };
    event_loop.run_app(&mut shell)?;
    Ok(())
}

fn new_viewer(profile: Profile, partner_id: &str, password: &str, base: ConnectOptions,
              proxy: Option<EventLoopProxy<UiEvent>>, generation: u64) -> App {
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."));
    let downloads = home.join("Downloads");
    App {
        session: None, pending: Some((profile, password.to_string())), proxy, generation, done: false,
        clipboard: None, clipboard_sharing: false, last_clipboard: None, transfers: HashMap::new(),
        download_dir: base.download_dir.clone().unwrap_or(if downloads.is_dir() { downloads } else { home }),
        // Clipboard sharing starts on, as in MacViewer.
        clipboard_at_start: true, base,
        partner_id: partner_id.to_string(), state: "Connecting…".into(), ping: None, close_reason: None,
        window: None, surface: None, control: true, view_only: false, encoder: None, origin: (0, 0),
        monitors: Vec::new(), monitor: 0, layout: None, zoom: None, pan_focus: (0.5, 0.5), pointer: None,
        modifiers: ModifiersState::empty(), cursor: CursorState::default(), native_cursors: HashMap::new(),
        shown_cursor: (None, CursorIcon::Default), audio_decoder: G722Decoder::new(), player: None, sound: false,
        chat: None, chat_log: Vec::new(), unread: 0, partner_typing: false, notice: None, toolbar_visible: true,
        top_px: 0, hits: Vec::new(), chat_rect: None, hovered: None, over_chrome: false, buttons_down: 0,
    }
}

/// Events from background threads, tagged with the session they belong to so
/// a finished session's late events never reach the next one.
pub enum UiEvent {
    Client(u64, ClientEvent),
    Host(u64, HostLine),
    /// The keyring password for a partner ID (None when nothing is saved),
    /// looked up off the UI thread.
    SavedPassword(String, Option<String>),
}

/// Owns the event loop's windows: the optional launcher and one viewer window
/// per connected computer. Every viewer stays connected on its own.
struct Shell {
    proxy: EventLoopProxy<UiEvent>,
    viewers: Vec<App>,
    launcher: Option<Launcher>,
    /// Error to return from `run_with` (CLI mode).
    result: Option<String>,
    generation: u64,
}

impl Shell {
    fn reap(&mut self, event_loop: &ActiveEventLoop) {
        let mut index = 0;
        while index < self.viewers.len() {
            if !self.viewers[index].done {
                index += 1;
                continue;
            }
            let mut viewer = self.viewers.remove(index);
            viewer.close_session();
            let reason = viewer.close_reason.take();
            let id = viewer.partner_id.clone();
            drop(viewer);
            self.sync_launcher();
            match self.launcher.as_mut() {
                Some(l) => l.session_ended(&id, reason),
                None => {
                    if self.viewers.is_empty() {
                        self.result = reason;
                        event_loop.exit();
                    }
                }
            }
        }
    }

    /// Tell the Home window which viewers are open and how they are doing.
    fn sync_launcher(&mut self) {
        let Some(l) = self.launcher.as_mut() else { return };
        l.set_sessions(self.viewers.iter().map(|v| SessionInfo {
            id: v.partner_id.clone(), status: v.state.clone(), ping: v.ping, connected: v.encoder.is_some(),
        }).collect());
    }

    fn show_viewer(&self, id: &str) {
        if let Some(w) = self.viewers.iter().find(|v| v.partner_id == id).and_then(|v| v.window.as_ref()) {
            w.set_minimized(false);
            w.focus_window();
        }
    }

    fn handle_action(&mut self, event_loop: &ActiveEventLoop, action: LauncherAction) {
        match action {
            LauncherAction::None => {}
            LauncherAction::Show(id) => self.show_viewer(&id),
            LauncherAction::Close(id) => {
                for v in self.viewers.iter_mut().filter(|v| v.partner_id == id) {
                    v.release_all();
                    v.close_session();
                    v.done = true;
                }
                self.reap(event_loop);
            }
            LauncherAction::CloseAll => {
                for v in &mut self.viewers {
                    v.release_all();
                    v.close_session();
                    v.done = true;
                }
                self.reap(event_loop);
            }
            LauncherAction::Quit => {
                for v in &mut self.viewers {
                    v.release_all();
                    v.close_session();
                }
                event_loop.exit();
            }
            LauncherAction::Connect { id, password } => {
                // The same computer twice shows its window instead.
                if self.viewers.iter().any(|v| v.partner_id == id) {
                    self.show_viewer(&id);
                    return;
                }
                let profile = match Profile::load_or_create() {
                    Ok(p) => p,
                    Err(e) => {
                        if let Some(l) = self.launcher.as_mut() {
                            l.session_ended(&id, Some(e.to_string()));
                        }
                        return;
                    }
                };
                self.generation += 1;
                let mut viewer = new_viewer(profile, &id, &password, ConnectOptions::default(), Some(self.proxy.clone()), self.generation);
                viewer.open(event_loop);
                self.viewers.push(viewer);
                self.sync_launcher();
                self.reap(event_loop);
            }
        }
    }
}

impl ApplicationHandler<UiEvent> for Shell {
    fn resumed(&mut self, event_loop: &ActiveEventLoop) {
        if let Some(l) = self.launcher.as_mut() {
            if let Err(e) = l.open(event_loop) {
                eprintln!("linuxviewer: {e}");
                event_loop.exit();
                return;
            }
        }
        for v in &mut self.viewers {
            if v.window.is_none() {
                v.open(event_loop);
            }
        }
        self.reap(event_loop);
    }

    fn user_event(&mut self, event_loop: &ActiveEventLoop, event: UiEvent) {
        match event {
            UiEvent::Client(generation, event) => {
                let Some(v) = self.viewers.iter_mut().find(|v| v.generation == generation) else { return };
                if let Some(l) = self.launcher.as_mut() {
                    l.client_progress(&v.partner_id, &event);
                }
                v.client_event(event_loop, event);
            }
            UiEvent::Host(generation, line) => {
                if let Some(l) = self.launcher.as_mut() {
                    l.host_line(generation, line);
                }
            }
            UiEvent::SavedPassword(id, password) => {
                if let Some(l) = self.launcher.as_mut() {
                    let action = l.saved_password(id, password);
                    self.handle_action(event_loop, action);
                }
            }
        }
        self.sync_launcher();
        self.reap(event_loop);
    }

    fn about_to_wait(&mut self, event_loop: &ActiveEventLoop) {
        event_loop.set_control_flow(ControlFlow::Wait);
        // A viewer with a pending notice timeout goes last so its wake-up wins.
        let mut order: Vec<usize> = (0..self.viewers.len()).collect();
        order.sort_by_key(|&i| self.viewers[i].notice.is_some());
        for i in order {
            self.viewers[i].about_to_wait(event_loop);
        }
    }

    fn window_event(&mut self, event_loop: &ActiveEventLoop, id: WindowId, event: WindowEvent) {
        if let Some(v) = self.viewers.iter_mut().find(|v| v.window.as_ref().is_some_and(|w| w.id() == id)) {
            v.window_event(event_loop, event);
            self.sync_launcher();
            self.reap(event_loop);
            return;
        }
        if let Some(l) = self.launcher.as_mut().filter(|l| l.window_id() == Some(id)) {
            let action = l.window_event(event);
            self.handle_action(event_loop, action);
        }
    }

    fn exiting(&mut self, _event_loop: &ActiveEventLoop) {
        if let Some(l) = self.launcher.as_mut() {
            l.stop_hosting();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn layout_maps_window_to_canvas() {
        let l = Layout::fit(1000, 1000, View { x: 0, y: 0, w: 2000, h: 1000 }).unwrap();
        assert_eq!((l.ox, l.oy, l.scale, l.dw, l.dh), (0.0, 250.0, 0.5, 1000, 500));
        assert_eq!(l.to_canvas(500.0, 500.0), (1000, 500));
        assert_eq!(l.to_canvas(-5.0, 0.0), (0, 0));
        assert_eq!(l.to_canvas(5000.0, 5000.0), (1999, 999));
        assert_eq!(l.to_window(1000.0, 500.0), (500.0, 500.0));
        assert!(Layout::fit(0, 10, View { x: 0, y: 0, w: 10, h: 10 }).is_none());
        // A cropped monitor maps back into the full canvas.
        let l = Layout::fit(100, 100, View { x: 1920, y: 0, w: 100, h: 100 }).unwrap();
        assert_eq!(l.to_canvas(10.0, 20.0), (1930, 20));
    }

    #[test]
    fn zoomed_layout_pans_with_focus() {
        let view = View { x: 0, y: 0, w: 3840, h: 2160 };
        let left = Layout::new(1600, 1000, view, 1.0, (0.0, 0.0)).unwrap();
        assert_eq!((left.ox, left.x0, left.dw, left.dh), (0.0, 0.0, 1600, 1000));
        assert_eq!(left.to_canvas(10.0, 20.0), (10, 20));
        let right = Layout::new(1600, 1000, view, 1.0, (1.0, 1.0)).unwrap();
        assert_eq!((right.x0, right.y0), (2240.0, 1160.0));
        assert_eq!(right.to_canvas(1599.0, 999.0), (3839, 2159));
        // A small view at 200% is centered, not panned.
        let small = Layout::new(1600, 1000, View { x: 0, y: 0, w: 400, h: 300 }, 2.0, (1.0, 1.0)).unwrap();
        assert_eq!((small.ox, small.oy, small.dw, small.dh, small.x0), (400.0, 200.0, 800, 600, 0.0));
        assert_eq!(small.to_canvas(401.0, 201.0), (0, 0));
        assert_eq!(small.to_canvas(1199.0, 799.0), (399, 299));
    }

    #[test]
    fn downscale_averages_and_upscale_is_nearest() {
        // 4x2 canvas: a black/white column pattern averages to grey at 50%.
        let src = [0, 0xffffff, 0, 0xffffff, 0, 0xffffff, 0, 0xffffff];
        let view = View { x: 0, y: 0, w: 4, h: 2 };
        let l = Layout::fit(2, 1, view).unwrap();
        let mut buf = vec![7u32; 2];
        l.render(&src, 4, &mut buf, 2);
        assert_eq!(buf, [0x808080, 0x808080]);
        // Separate channels average independently.
        let src = [0xff0000, 0x0000ff];
        let l = Layout::fit(1, 1, View { x: 0, y: 0, w: 2, h: 1 }).unwrap();
        let mut buf = vec![0u32; 1];
        l.render(&src, 2, &mut buf, 1);
        assert_eq!(buf, [0x800080]);
        // 200%: each pixel becomes a 2x2 block, centred in a larger window.
        let src = [1, 2];
        let l = Layout::new(6, 2, View { x: 0, y: 0, w: 2, h: 1 }, 2.0, (0.5, 0.5)).unwrap();
        let mut buf = vec![0u32; 12];
        l.render(&src, 2, &mut buf, 6);
        assert_eq!(buf, [0, 1, 1, 2, 2, 0, 0, 1, 1, 2, 2, 0]);
        // A cropped view reads only its own columns.
        let src = [9, 9, 5, 6];
        let l = Layout::new(2, 1, View { x: 2, y: 0, w: 2, h: 1 }, 1.0, (0.5, 0.5)).unwrap();
        let mut buf = vec![0u32; 2];
        l.render(&src, 4, &mut buf, 2);
        assert_eq!(buf, [5, 6]);
    }

    /// Draws the viewer chrome offscreen in each state. With
    /// LINUXVIEWER_SNAPSHOT=dir set, saves PNGs there to look at.
    #[test]
    fn viewer_chrome_draws_every_state() {
        let mut app = new_viewer(Profile::default(), "123456789", "", ConnectOptions::default(), None, 1);
        app.state = "Asking UltraViewer where 123 456 789 is…".into();
        let (w, h) = (1100u32 * 2, 700u32 * 2);
        let snapshot = |app: &mut App, dark: bool, name: &str| {
            let mut buf = vec![0x0030_3a48u32; (w * h) as usize];
            let mut p = Painter::new(&mut buf, w, h, 2.0);
            let mut c = Chrome { t: Theme::new(dark), hits: Vec::new(), pointer: Some((300.0, 20.0)), p: &mut p };
            app.chrome(&mut c);
            let hits = c.hits;
            if let Ok(dir) = std::env::var("LINUXVIEWER_SNAPSHOT") {
                let file = std::fs::File::create(format!("{dir}/{name}.png")).unwrap();
                let mut enc = png::Encoder::new(std::io::BufWriter::new(file), w, h);
                enc.set_color(png::ColorType::Rgb);
                let data: Vec<u8> = buf.iter().flat_map(|p| [(p >> 16) as u8, (p >> 8) as u8, *p as u8]).collect();
                enc.write_header().unwrap().write_image_data(&data).unwrap();
            }
            hits
        };
        let hits = snapshot(&mut app, false, "connecting");
        assert!(hits.iter().any(|(h, _)| *h == VHit::Cancel));
        app.encoder = Some(Encoder::new(true));
        app.layout = Layout::fit(w, h, View { x: 0, y: 0, w: 1920, h: 1080 });
        app.ping = Some(42);
        app.monitors = vec![[0, 0, 1920, 1080], [1920, 0, 3840, 1080]];
        app.sound = true;
        app.clipboard_sharing = true;
        app.unread = 1;
        app.notice = Some(("Clipboard sharing on".into(), Instant::now()));
        let hits = snapshot(&mut app, false, "toolbar-light");
        for want in [VHit::Monitor, VHit::Zoom, VHit::Sound, VHit::Clipboard, VHit::Chat, VHit::Control, VHit::Disconnect] {
            assert!(hits.iter().any(|(h, _)| *h == want), "{want:?}");
        }
        app.chat = Some(Chat { draft: "Thanks, all good".into(), focused: true });
        app.chat_log = vec![(false, "Hi, can you see my screen? The printer dialog is open now.".into()), (true, "Yes, I see it.".into())];
        app.partner_typing = true;
        let hits = snapshot(&mut app, true, "chat-dark");
        assert!(hits.iter().any(|(h, _)| *h == VHit::ChatSend) && app.chat_rect.is_some());
        app.toolbar_visible = false;
        let hits = snapshot(&mut app, true, "hidden-toolbar");
        assert!(hits.iter().any(|(h, _)| *h == VHit::ShowToolbar));
    }

    #[test]
    fn monitor_views_follow_the_origin() {
        let origin = (-1920, 0);
        assert_eq!(monitor_view([-1920, 0, 0, 1080], origin, 4480, 1440), Some(View { x: 0, y: 0, w: 1920, h: 1080 }));
        assert_eq!(monitor_view([0, 0, 2560, 1440], origin, 4480, 1440), Some(View { x: 1920, y: 0, w: 2560, h: 1440 }));
        assert_eq!(monitor_view([0, 0, 2560, 1441], origin, 4480, 1440), None);
        assert_eq!(monitor_view([-3000, 0, 0, 10], origin, 4480, 1440), None);
    }
}
