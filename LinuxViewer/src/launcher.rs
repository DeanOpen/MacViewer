//! The Home window (ConnectionView.swift): a tab bar with one tab per open
//! viewer, "Connect to a computer", open sessions, recent computers and
//! "Share this computer". Drawn with gfx.rs in MacViewer's layout and colours.
//! OWNER: screen.
//!
//! Keyboard: Tab / Shift+Tab move focus, Enter connects (or presses the focused
//! button), Space presses buttons, Ctrl+V pastes, Esc declines an incoming
//! request. Hosting runs `linuxviewer host` as a child process and drives its
//! line protocol (ID/REQUEST/CONNECTED/ENDED/CHAT/FILE on stdout; y/v/n, x, c,
//! a/r on stdin).

use crate::client::ClientEvent;
use crate::gfx::{self, alpha, measure, mix, wrap, Color, Face, Icon, Painter, Rect, Theme};
pub use crate::gfx::group_id;
use crate::ui::UiEvent;
use std::io::{BufRead, BufReader, Write};
use std::num::NonZeroU32;
use std::path::PathBuf;
use std::process::{Child, ChildStdin, Command, Stdio};
use std::rc::Rc;
use winit::dpi::{LogicalSize, PhysicalPosition};
use winit::event::{ElementState, MouseButton, MouseScrollDelta, WindowEvent};
use winit::event_loop::{ActiveEventLoop, EventLoopProxy};
use winit::keyboard::{KeyCode, ModifiersState, PhysicalKey};
use winit::window::{CursorIcon, Window, WindowId};

type Surface = softbuffer::Surface<Rc<Window>, Rc<Window>>;

const MAX_RECENTS: usize = 8;
const HEADER: f32 = 44.0;
const SHARE_W: f32 = 330.0;
const TILE_MIN: f32 = 260.0;
const TILE_H: f32 = 66.0;

/// A line from the hosting child process.
pub enum HostLine {
    Out(String),
    Err(String),
    Exited,
}

pub enum LauncherAction {
    None,
    Connect { id: String, password: String },
    /// Bring the viewer window for this partner forward.
    Show(String),
    /// Disconnect this partner and close its window.
    Close(String),
    CloseAll,
    Quit,
}

/// One open viewer window, as the Home tab bar and tiles show it.
#[derive(Clone, Debug, PartialEq)]
pub struct SessionInfo {
    pub id: String,
    pub status: String,
    pub ping: Option<u32>,
    pub connected: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Hit {
    Id,
    Password,
    Remember,
    Connect,
    NewTab,
    Tab(usize),
    TabClose(usize),
    ShowSession(usize),
    CloseSession(usize),
    CloseAll,
    Recent(usize),
    RemoveRecent(usize),
    ClearRecents,
    Share,
    StopSharing,
    Approve(u8), // 0 control, 1 view only, 2 refuse
    EndViewer,
    ToggleControl,
    AcceptFile,
    RefuseFile,
    CopyId,
    CopyPassword,
    RevealPassword,
}

impl Hit {
    fn is_field(self) -> bool {
        matches!(self, Hit::Id | Hit::Password)
    }
}

struct Host {
    child: Child,
    stdin: ChildStdin,
    id: Option<String>,
    password: Option<String>,
    request: Option<String>,
    viewer: Option<String>,
    control: bool,
    file: Option<(String, String, String)>, // transfer id, size, name
}

pub struct Launcher {
    proxy: EventLoopProxy<UiEvent>,
    window: Option<Rc<Window>>,
    surface: Option<Surface>,
    id: String,
    password: String,
    focus: Hit,
    /// Focus moved with the keyboard: show the focus ring on buttons.
    keyboard_focus: bool,
    status: String,
    status_error: bool,
    recents: Vec<String>,
    /// Save the password in the keyring once a connection succeeds.
    remember: bool,
    /// Passwords to save once their session connects, by partner ID.
    pending: std::collections::HashMap<String, String>,
    /// A recent computer was clicked: connect as soon as its saved password arrives.
    connect_when_filled: Option<String>,
    host: Option<Host>,
    host_status: String,
    host_generation: u64,
    reveal_password: bool,
    copied: Option<Hit>,
    hits: Vec<(Hit, Rect)>,
    /// Pointer in logical pixels.
    pointer: Option<(f32, f32)>,
    hovered: Option<Hit>,
    modifiers: ModifiersState,
    clipboard: Option<arboard::Clipboard>,
    /// Viewer windows open now; each stays connected on its own.
    sessions: Vec<SessionInfo>,
    scroll: f32,
    content_h: f32,
}

fn recents_path() -> Option<PathBuf> {
    let base = std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")))?;
    Some(base.join("linuxviewer").join("recents"))
}

fn load_recents() -> Vec<String> {
    let Some(text) = recents_path().and_then(|p| std::fs::read_to_string(p).ok()) else { return vec![] };
    text.lines().map(str::trim).filter(|l| valid_id(l)).take(MAX_RECENTS).map(String::from).collect()
}

fn save_recents(recents: &[String]) {
    if let Some(p) = recents_path() {
        let _ = std::fs::create_dir_all(p.parent().unwrap());
        let text = if recents.is_empty() { String::new() } else { recents.join("\n") + "\n" };
        let _ = std::fs::write(&p, text);
    }
}

fn valid_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 20 && id.bytes().all(|b| b.is_ascii_digit())
}

/// Insert `id` at the front, without duplicates, keeping at most MAX_RECENTS.
fn remember(recents: &mut Vec<String>, id: &str) {
    recents.retain(|r| r != id);
    recents.insert(0, id.to_string());
    recents.truncate(MAX_RECENTS);
}

// Saved passwords live in the desktop keyring, one entry per partner ID. Keyring
// calls can block on D-Bus or an unlock prompt, so they run off the UI thread.
fn keyring_entry(id: &str) -> Option<keyring::Entry> {
    keyring::Entry::new("linuxviewer", id).ok()
}

#[derive(Clone, Copy)]
enum Style {
    Prominent(Color),
    Bordered,
    Destructive,
}

/// One frame of drawing: the painter plus hit regions. With `dry` set nothing
/// is drawn, which measures a section before its card background is painted.
struct Frame<'a, 'b> {
    p: &'a mut Painter<'b>,
    t: Theme,
    dry: bool,
    /// Record hits and hover (false for what lies under a modal dialog).
    live: bool,
    hits: Vec<(Hit, Rect)>,
    pointer: Option<(f32, f32)>,
    clip: Rect,
    focus: Hit,
    ring: bool,
}

impl Frame<'_, '_> {
    fn hover(&self, r: Rect) -> bool {
        self.live && !self.dry && self.pointer.is_some_and(|(x, y)| r.contains(x, y) && self.clip.contains(x, y))
    }

    fn hit(&mut self, h: Hit, r: Rect) {
        if self.live && !self.dry {
            let v = r.intersect(&self.clip);
            if v.w > 0.0 && v.h > 0.0 {
                self.hits.push((h, v));
            }
        }
    }

    fn focus_ring(&mut self, h: Hit, r: Rect, radius: f32) {
        if self.ring && self.live && self.focus == h && !self.dry {
            self.p.rrect_stroke(r.inset(-3.0), radius + 3.0, alpha(self.t.accent, 0.5), 3.0);
        }
    }

    fn rrect(&mut self, r: Rect, radius: f32, c: Color) {
        if !self.dry {
            self.p.rrect(r, radius, c);
        }
    }

    fn panel(&mut self, r: Rect, radius: f32, highlighted: bool) {
        if !self.dry {
            self.p.shadow(r, radius, self.t.shadow, if highlighted { 6.0 } else { 3.0 }, 1.0);
            let border = if highlighted { alpha(self.t.accent, 0.5) } else { self.t.border };
            self.p.card(r, radius, self.t.card, border);
        }
    }

    fn icon(&mut self, icon: Icon, cx: f32, cy: f32, size: f32, c: Color) {
        if !self.dry {
            self.p.icon(icon, cx, cy, size, c);
        }
    }

    fn circle(&mut self, cx: f32, cy: f32, r: f32, c: Color) {
        if !self.dry {
            self.p.circle(cx, cy, r, c);
        }
    }

    fn text(&mut self, r: Rect, text: &str, size: f32, face: Face, c: Color) -> f32 {
        if self.dry {
            return measure(text, size, face).min(r.w);
        }
        self.p.text_in(r, text, size, face, c)
    }

    /// Wrapped text from `y`; returns its height.
    fn para(&mut self, x: f32, y: f32, w: f32, text: &str, size: f32, c: Color) -> f32 {
        let lh = gfx::line_height(size);
        let lines = wrap(text, size, Face::Regular, w);
        for (i, line) in lines.iter().enumerate() {
            self.text(Rect::new(x, y + i as f32 * lh, w, lh), line, size, Face::Regular, c);
        }
        lines.len() as f32 * lh
    }

    fn button(&mut self, r: Rect, label: &str, icon: Option<Icon>, style: Style, h: Hit) {
        let hov = self.hover(r);
        let t = self.t;
        let (bg, fg) = match style {
            Style::Prominent(c) => (Some(if hov { mix(c, if t.dark { rgb_white() } else { 0xff00_0000 }, 0.1) } else { c }), 0xffff_ffff),
            Style::Bordered => (Some(if hov { alpha(t.quiet, 2.0) } else { t.quiet }), t.text),
            Style::Destructive => (Some(if hov { alpha(t.red, 0.16) } else { alpha(t.red, 0.1) }), t.red),
        };
        if let Some(bg) = bg {
            self.rrect(r, 8.0, bg);
        }
        let size = 13.0;
        let tw = measure(label, size, Face::Bold);
        let iw = if icon.is_some() { 20.0 } else { 0.0 };
        let mut x = r.cx() - (tw + iw) / 2.0;
        if let Some(i) = icon {
            self.icon(i, x + 7.0, r.cy(), 15.0, fg);
            x += iw;
        }
        self.text(Rect::new(x, r.y, tw + 1.0, r.h), label, size, Face::Bold, fg);
        self.focus_ring(h, r, 8.0);
        self.hit(h, r);
    }

    fn icon_button(&mut self, r: Rect, icon: Icon, c: Color, h: Hit) {
        if self.hover(r) {
            self.rrect(r, 6.0, self.t.hover);
        }
        self.icon(icon, r.cx(), r.cy(), 16.0, c);
        self.focus_ring(h, r, 6.0);
        self.hit(h, r);
    }

    #[allow(clippy::too_many_arguments)]
    fn field(&mut self, r: Rect, icon: Icon, value: &str, placeholder: &str, h: Hit, face: Face, size: f32) {
        let t = self.t;
        let focused = self.live && self.focus == h;
        self.rrect(r, 10.0, t.field);
        if !self.dry {
            if focused {
                self.p.rrect_stroke(r.inset(-3.0), 13.0, alpha(t.accent, 0.25), 3.0);
                self.p.rrect_stroke(r, 10.0, t.accent, 1.5);
            } else {
                self.p.rrect_stroke(r, 10.0, t.border, 1.0);
            }
        }
        self.icon(icon, r.x + 20.0, r.cy(), 16.0, t.secondary);
        let tx = r.x + 38.0;
        let avail = r.right() - 12.0 - tx;
        if value.is_empty() {
            self.text(Rect::new(tx, r.y, avail, r.h), placeholder, 14.0, Face::Regular, t.tertiary);
            if focused {
                self.rrect(Rect::new(tx, r.cy() - size * 0.65, 1.5, size * 1.3), 0.5, t.accent);
            }
        } else {
            // Long values show their end, where typing happens.
            let mut shown: String = value.to_string();
            while measure(&shown, size, face) > avail - 4.0 && !shown.is_empty() {
                shown.remove(0);
            }
            let w = self.text(Rect::new(tx, r.y, avail, r.h), &shown, size, face, t.text);
            if focused {
                self.rrect(Rect::new(tx + w + 1.0, r.cy() - size * 0.65, 1.5, size * 1.3), 0.5, t.accent);
            }
        }
        self.hit(h, r);
    }

    fn checkbox(&mut self, x: f32, y: f32, label: &str, on: bool, h: Hit) -> f32 {
        let t = self.t;
        let b = Rect::new(x, y + 2.0, 16.0, 16.0);
        if on {
            self.rrect(b, 4.0, t.accent);
            self.icon(Icon::Check, b.cx(), b.cy(), 13.0, 0xffff_ffff);
        } else {
            self.rrect(b, 4.0, t.card);
            if !self.dry {
                self.p.rrect_stroke(b, 4.0, t.tertiary, 1.0);
            }
        }
        let w = self.text(Rect::new(x + 24.0, y, 400.0, 20.0), label, 12.5, Face::Regular, t.text);
        let r = Rect::new(x - 2.0, y - 1.0, w + 30.0, 22.0);
        self.focus_ring(h, r, 5.0);
        self.hit(h, r);
        20.0
    }

    fn switch(&mut self, r: Rect, on: bool, h: Hit) {
        let t = self.t;
        self.rrect(r, r.h / 2.0, if on { t.accent } else { alpha(t.text, 0.16) });
        let k = r.h / 2.0 - 2.0;
        let cx = if on { r.right() - 2.0 - k } else { r.x + 2.0 + k };
        if !self.dry {
            self.p.shadow(Rect::new(cx - k, r.cy() - k, 2.0 * k, 2.0 * k), k, 0x2000_0000, 2.0, 0.5);
        }
        self.circle(cx, r.cy(), k, 0xffff_ffff);
        self.focus_ring(h, r, r.h / 2.0);
        self.hit(h, r);
    }

    /// Section title with a caption, and an optional link at the right.
    fn heading(&mut self, x: f32, y: f32, w: f32, title: &str, detail: &str, link: Option<(&str, Color, Hit)>) -> f32 {
        let t = self.t;
        self.text(Rect::new(x, y, w, 20.0), title, 14.0, Face::Bold, t.text);
        if let Some((label, c, h)) = link {
            let lw = measure(label, 12.0, Face::Regular) + 14.0;
            let r = Rect::new(x + w - lw, y, lw, 20.0);
            if self.hover(r) {
                self.rrect(r, 5.0, t.hover);
            }
            self.text(Rect::new(r.x + 7.0, r.y, lw - 14.0, r.h), label, 12.0, Face::Regular, c);
            self.focus_ring(h, r, 5.0);
            self.hit(h, r);
        }
        self.text(Rect::new(x, y + 20.0, w, 16.0), detail, 11.5, Face::Regular, t.secondary);
        38.0
    }

    /// The rounded tinted square with a computer and an optional status dot.
    fn computer_badge(&mut self, x: f32, y: f32, dot: Option<Color>) {
        let t = self.t;
        let r = Rect::new(x, y, 38.0, 38.0);
        self.rrect(r, 10.0, alpha(t.accent, 0.1));
        self.icon(Icon::Computer, r.cx(), r.cy(), 20.0, t.accent);
        if let Some(c) = dot {
            self.circle(r.right() - 3.0, r.bottom() - 3.0, 6.0, t.card);
            self.circle(r.right() - 3.0, r.bottom() - 3.0, 4.0, c);
        }
    }
}

const fn rgb_white() -> Color {
    0xffff_ffff
}

fn button_w(label: &str, icon: bool) -> f32 {
    measure(label, 13.0, Face::Bold) + 28.0 + if icon { 20.0 } else { 0.0 }
}

impl Launcher {
    pub fn new(proxy: EventLoopProxy<UiEvent>) -> Self {
        let recents = load_recents();
        Launcher {
            proxy, window: None, surface: None, id: recents.first().cloned().unwrap_or_default(), password: String::new(),
            focus: Hit::Id, keyboard_focus: false, status: String::new(), status_error: false, recents,
            remember: true, pending: std::collections::HashMap::new(), connect_when_filled: None, host: None,
            host_status: String::new(), host_generation: 0, reveal_password: false, copied: None, hits: Vec::new(),
            pointer: None, hovered: None, modifiers: ModifiersState::empty(), clipboard: None, sessions: Vec::new(),
            scroll: 0.0, content_h: 0.0,
        }
    }

    pub fn window_id(&self) -> Option<WindowId> {
        self.window.as_ref().map(|w| w.id())
    }

    pub fn open(&mut self, event_loop: &ActiveEventLoop) -> crate::wire::Result<()> {
        if self.window.is_some() {
            return Ok(());
        }
        let attrs = Window::default_attributes().with_title("LinuxViewer")
            .with_inner_size(LogicalSize::new(980.0, 640.0)).with_min_inner_size(LogicalSize::new(440.0, 480.0));
        let window = Rc::new(event_loop.create_window(attrs)?);
        let surface = softbuffer::Context::new(window.clone()).and_then(|c| Surface::new(&c, window.clone()))
            .map_err(|e| format!("Could not draw to the window: {e}"))?;
        if !self.id.is_empty() {
            self.focus = Hit::Password;
            self.load_saved_password();
        }
        self.window = Some(window);
        self.surface = Some(surface);
        self.redraw();
        Ok(())
    }

    fn redraw(&self) {
        if let Some(w) = &self.window {
            w.request_redraw();
        }
    }

    fn set_status(&mut self, text: impl Into<String>, error: bool) {
        self.status = text.into();
        self.status_error = error;
        self.redraw();
    }

    /// Viewer progress: save or forget the password once a session connects.
    pub fn client_progress(&mut self, partner_id: &str, event: &ClientEvent) {
        if let ClientEvent::Connected { .. } = event {
            if let Some((id, password)) = self.pending.remove_entry(partner_id) {
                let remember = self.remember;
                std::thread::spawn(move || {
                    let Some(entry) = keyring_entry(&id) else { return };
                    let result = if remember { entry.set_password(&password) } else { entry.delete_credential() };
                    match result {
                        Ok(()) | Err(keyring::Error::NoEntry) => {}
                        Err(e) => eprintln!("linuxviewer: keyring: {e}"),
                    }
                });
                if !self.status_error {
                    self.set_status("", false);
                }
            }
        }
    }

    /// Look up the keyring password for the current ID; it arrives as UiEvent::SavedPassword.
    fn load_saved_password(&self) {
        let (id, proxy) = (self.id.clone(), self.proxy.clone());
        std::thread::spawn(move || {
            let password = keyring_entry(&id).and_then(|e| e.get_password().ok());
            let _ = proxy.send_event(UiEvent::SavedPassword(id, password));
        });
    }

    pub fn saved_password(&mut self, id: String, password: Option<String>) -> LauncherAction {
        let connect = self.connect_when_filled.take_if(|c| *c == id).is_some();
        // Ignore a late answer if the user moved on or already typed a password.
        if self.id != id || !self.password.is_empty() {
            return LauncherAction::None;
        }
        match password {
            Some(p) => {
                self.password = p;
                self.remember = true;
                if connect {
                    return self.connect();
                }
                self.set_status("Saved password filled in.", false);
            }
            None if connect => self.set_status(format!("Enter the password for {}.", group_id(&id)), false),
            None => {}
        }
        LauncherAction::None
    }

    /// The viewer windows open now, for the tab bar and the Open sessions tiles.
    pub fn set_sessions(&mut self, sessions: Vec<SessionInfo>) {
        if sessions != self.sessions {
            self.sessions = sessions;
            self.redraw();
        }
    }

    pub fn session_ended(&mut self, partner_id: &str, reason: Option<String>) {
        self.pending.remove(partner_id);
        match reason {
            Some(r) => self.set_status(format!("{}: {r}", group_id(partner_id)), true),
            None => self.set_status("", false),
        }
        if let Some(w) = &self.window {
            w.focus_window();
        }
    }

    fn connect(&mut self) -> LauncherAction {
        let id: String = self.id.chars().filter(|c| !c.is_whitespace()).collect();
        if !valid_id(&id) {
            self.set_status("The partner ID must be digits.", true);
            self.focus = Hit::Id;
            return LauncherAction::None;
        }
        if self.sessions.iter().any(|s| s.id == id) {
            return LauncherAction::Show(id);
        }
        if self.password.is_empty() {
            self.set_status("Enter the partner's password.", true);
            self.focus = Hit::Password;
            return LauncherAction::None;
        }
        remember(&mut self.recents, &id);
        save_recents(&self.recents);
        self.pending.insert(id.clone(), self.password.clone());
        self.set_status("", false);
        LauncherAction::Connect { id, password: self.password.clone() }
    }

    // Hosting through a `linuxviewer host` child process.

    fn start_hosting(&mut self) {
        if self.host.is_some() {
            return;
        }
        let exe = match std::env::current_exe() {
            Ok(e) => e,
            Err(e) => return self.host_status = format!("Cannot start sharing: {e}"),
        };
        let child = Command::new(exe).arg("host").stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn();
        let mut child = match child {
            Ok(c) => c,
            Err(e) => {
                self.host_status = format!("Cannot start sharing: {e}");
                self.redraw();
                return;
            }
        };
        self.host_generation += 1;
        let generation = self.host_generation;
        let stdout = child.stdout.take().unwrap();
        let stderr = child.stderr.take().unwrap();
        let proxy = self.proxy.clone();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(|l| l.ok()) {
                let _ = proxy.send_event(UiEvent::Host(generation, HostLine::Out(line)));
            }
            let _ = proxy.send_event(UiEvent::Host(generation, HostLine::Exited));
        });
        let proxy = self.proxy.clone();
        std::thread::spawn(move || {
            for line in BufReader::new(stderr).lines().map_while(|l| l.ok()) {
                let _ = proxy.send_event(UiEvent::Host(generation, HostLine::Err(line)));
            }
        });
        let stdin = child.stdin.take().unwrap();
        self.host = Some(Host { child, stdin, id: None, password: None, request: None, viewer: None, control: true, file: None });
        self.host_status = String::new();
        self.reveal_password = false;
        self.redraw();
    }

    pub fn stop_hosting(&mut self) {
        if let Some(mut h) = self.host.take() {
            // SIGINT lets the host tell the viewer the session ended and
            // release held keys; SIGKILL only if it is still running after 2 s.
            let _ = Command::new("kill").arg("-INT").arg(h.child.id().to_string()).status();
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
            while std::time::Instant::now() < deadline && matches!(h.child.try_wait(), Ok(None)) {
                std::thread::sleep(std::time::Duration::from_millis(20));
            }
            if matches!(h.child.try_wait(), Ok(None)) {
                let _ = h.child.kill();
            }
            let _ = h.child.wait();
            self.host_generation += 1;
            self.host_status = String::new();
            self.redraw();
        }
    }

    fn host_say(&mut self, line: &str) {
        if let Some(h) = self.host.as_mut() {
            let _ = writeln!(h.stdin, "{line}");
            let _ = h.stdin.flush();
        }
    }

    pub fn host_line(&mut self, generation: u64, line: HostLine) {
        if generation != self.host_generation {
            return;
        }
        match line {
            HostLine::Exited => {
                if let Some(mut h) = self.host.take() {
                    let code = h.child.wait().ok().and_then(|s| s.code());
                    // Keep the child's last message when it failed (usually the reason).
                    if code == Some(0) || self.host_status.is_empty() {
                        self.host_status = String::new();
                    }
                }
            }
            HostLine::Err(text) => {
                let t = text.trim();
                if !t.is_empty() {
                    self.host_status = t.to_string();
                }
            }
            HostLine::Out(text) => {
                let Some(h) = self.host.as_mut() else { return };
                let mut words = text.splitn(2, ' ');
                let (tag, rest) = (words.next().unwrap_or(""), words.next().unwrap_or("").to_string());
                match tag {
                    "ID" => {
                        let f: Vec<&str> = rest.split(' ').collect();
                        if f.len() == 3 && f[1] == "PASSWORD" {
                            h.id = Some(f[0].to_string());
                            h.password = Some(f[2].to_string());
                            self.host_status = String::new();
                        }
                    }
                    "REQUEST" => {
                        let mut f = rest.splitn(2, ' ');
                        let (vid, name) = (f.next().unwrap_or(""), f.next().unwrap_or(""));
                        let who = if name.is_empty() { group_id(vid) } else { format!("{name} ({})", group_id(vid)) };
                        h.request = Some(who);
                        if let Some(w) = &self.window {
                            w.focus_window();
                            w.request_user_attention(Some(winit::window::UserAttentionType::Critical));
                        }
                    }
                    "CONNECTED" => {
                        h.viewer = h.request.take().or(Some(group_id(&rest)));
                        self.host_status = String::new();
                    }
                    "ENDED" => {
                        h.viewer = None;
                        h.request = None;
                        h.file = None;
                        self.host_status = if rest.is_empty() { "The session ended.".into() } else { rest };
                    }
                    "CHAT" => self.host_status = format!("Partner: {rest}"),
                    "FILE" => {
                        let f: Vec<&str> = rest.splitn(3, ' ').collect();
                        if f.len() == 3 {
                            h.file = Some((f[0].to_string(), f[1].to_string(), f[2].to_string()));
                        }
                    }
                    "FILE-DONE" => {
                        h.file = None;
                        self.host_status = "File received.".into();
                    }
                    _ => {}
                }
            }
        }
        self.redraw();
    }

    fn copy(&mut self, text: String, hit: Hit) {
        if self.clipboard.is_none() {
            self.clipboard = arboard::Clipboard::new().ok();
        }
        if self.clipboard.as_mut().is_some_and(|c| c.set_text(text).is_ok()) {
            self.copied = Some(hit);
        }
    }

    fn activate(&mut self, w: Hit) -> LauncherAction {
        match w {
            Hit::Id | Hit::Password | Hit::Connect => return self.connect(),
            Hit::NewTab => {
                self.id.clear();
                self.password.clear();
                self.focus = Hit::Id;
                self.scroll = 0.0;
                self.set_status("", false);
            }
            Hit::Tab(i) | Hit::ShowSession(i) => {
                if let Some(s) = self.sessions.get(i) {
                    return LauncherAction::Show(s.id.clone());
                }
            }
            Hit::TabClose(i) | Hit::CloseSession(i) => {
                if let Some(s) = self.sessions.get(i) {
                    return LauncherAction::Close(s.id.clone());
                }
            }
            Hit::CloseAll => return LauncherAction::CloseAll,
            Hit::Recent(i) => {
                let Some(id) = self.recents.get(i).cloned() else { return LauncherAction::None };
                if self.sessions.iter().any(|s| s.id == id) {
                    return LauncherAction::Show(id);
                }
                self.id = id.clone();
                self.password.clear();
                self.focus = Hit::Password;
                self.set_status("", false);
                self.connect_when_filled = Some(id);
                self.load_saved_password();
            }
            Hit::RemoveRecent(i) => {
                if i < self.recents.len() {
                    self.recents.remove(i);
                    save_recents(&self.recents);
                }
            }
            Hit::ClearRecents => {
                self.recents.clear();
                save_recents(&self.recents);
            }
            Hit::Remember => self.remember = !self.remember,
            Hit::Share => self.start_hosting(),
            Hit::StopSharing => self.stop_hosting(),
            Hit::Approve(n) => {
                self.host_say(["y", "v", "n"][n as usize]);
                if let Some(h) = self.host.as_mut() {
                    h.control = n == 0;
                    if n == 2 {
                        h.request = None;
                        self.host_status = "Refused.".into();
                    }
                }
            }
            Hit::EndViewer => self.host_say("x"),
            Hit::ToggleControl => {
                self.host_say("c");
                if let Some(h) = self.host.as_mut() {
                    h.control = !h.control;
                }
            }
            Hit::AcceptFile | Hit::RefuseFile => {
                if let Some((id, _, _)) = self.host.as_mut().and_then(|h| h.file.take()) {
                    self.host_say(&format!("{} {id}", if w == Hit::AcceptFile { "a" } else { "r" }));
                }
            }
            Hit::CopyId => {
                if let Some(id) = self.host.as_ref().and_then(|h| h.id.clone()) {
                    self.copy(id, w);
                }
            }
            Hit::CopyPassword => {
                if let Some(p) = self.host.as_ref().and_then(|h| h.password.clone()) {
                    self.copy(p, w);
                }
            }
            Hit::RevealPassword => self.reveal_password = !self.reveal_password,
        }
        self.redraw();
        LauncherAction::None
    }

    fn move_focus(&mut self, back: bool) {
        let order: Vec<Hit> = self.hits.iter().map(|(w, _)| *w).collect();
        if order.is_empty() {
            return;
        }
        let i = order.iter().position(|w| *w == self.focus).unwrap_or(0);
        let n = order.len();
        self.focus = order[if back { (i + n - 1) % n } else { (i + 1) % n }];
        self.keyboard_focus = true;
        self.redraw();
    }

    fn paste(&mut self) {
        if self.clipboard.is_none() {
            self.clipboard = arboard::Clipboard::new().ok();
        }
        let Some(text) = self.clipboard.as_mut().and_then(|c| c.get_text().ok()) else { return };
        self.type_text(&text);
    }

    fn type_text(&mut self, text: &str) {
        match self.focus {
            Hit::Id => self.id.extend(text.chars().filter(|c| c.is_ascii_digit()).take(20usize.saturating_sub(self.id.len()))),
            Hit::Password => self.password.extend(text.chars().filter(|c| !c.is_control())),
            _ => return,
        }
        self.redraw();
    }

    fn hit_at(&self, x: f32, y: f32) -> Option<Hit> {
        self.hits.iter().rev().find(|(_, r)| r.contains(x, y)).map(|(h, _)| *h)
    }

    fn update_hover(&mut self) {
        let hit = self.pointer.and_then(|(x, y)| self.hit_at(x, y));
        if self.copied.is_some() && self.copied != hit {
            self.copied = None;
            self.redraw();
        }
        if hit != self.hovered {
            self.hovered = hit;
            if let Some(w) = &self.window {
                w.set_cursor(match hit {
                    Some(h) if h.is_field() => CursorIcon::Text,
                    Some(_) => CursorIcon::Pointer,
                    None => CursorIcon::Default,
                });
            }
            self.redraw();
        }
    }

    pub fn window_event(&mut self, event: WindowEvent) -> LauncherAction {
        match event {
            WindowEvent::CloseRequested => {
                self.stop_hosting();
                return LauncherAction::Quit;
            }
            WindowEvent::RedrawRequested => self.draw(),
            WindowEvent::Resized(_) | WindowEvent::ScaleFactorChanged { .. } | WindowEvent::ThemeChanged(_) => self.redraw(),
            WindowEvent::ModifiersChanged(m) => self.modifiers = m.state(),
            WindowEvent::CursorMoved { position, .. } => {
                let s = self.window.as_ref().map(|w| w.scale_factor()).unwrap_or(1.0);
                self.pointer = Some(((position.x / s) as f32, (position.y / s) as f32));
                self.update_hover();
            }
            WindowEvent::CursorLeft { .. } => {
                self.pointer = None;
                self.update_hover();
            }
            WindowEvent::MouseWheel { delta, .. } => {
                let dy = match delta {
                    MouseScrollDelta::LineDelta(_, y) => y * 40.0,
                    MouseScrollDelta::PixelDelta(PhysicalPosition { y, .. }) => {
                        let s = self.window.as_ref().map(|w| w.scale_factor()).unwrap_or(1.0);
                        (y / s) as f32
                    }
                };
                self.scroll -= dy;
                self.redraw();
            }
            WindowEvent::MouseInput { state: ElementState::Pressed, button: MouseButton::Left, .. } => {
                let Some((x, y)) = self.pointer else { return LauncherAction::None };
                if let Some(w) = self.hit_at(x, y) {
                    self.keyboard_focus = false;
                    self.focus = w;
                    self.redraw();
                    if !w.is_field() {
                        return self.activate(w);
                    }
                }
            }
            WindowEvent::KeyboardInput { event, .. } if event.state == ElementState::Pressed => {
                let PhysicalKey::Code(code) = event.physical_key else { return LauncherAction::None };
                let ctrl = self.modifiers.control_key() || self.modifiers.super_key();
                let request = self.host.as_ref().is_some_and(|h| h.request.is_some());
                match code {
                    KeyCode::Escape if request => return self.activate(Hit::Approve(2)),
                    KeyCode::Tab => self.move_focus(self.modifiers.shift_key()),
                    KeyCode::Enter | KeyCode::NumpadEnter => {
                        if self.focus == Hit::Id && self.password.is_empty() {
                            self.focus = Hit::Password;
                            self.redraw();
                            return LauncherAction::None;
                        }
                        return self.activate(self.focus);
                    }
                    KeyCode::Space if !self.focus.is_field() => return self.activate(self.focus),
                    KeyCode::Backspace => {
                        let all = ctrl;
                        match self.focus {
                            Hit::Id if all => self.id.clear(),
                            Hit::Id => { self.id.pop(); }
                            Hit::Password if all => self.password.clear(),
                            Hit::Password => { self.password.pop(); }
                            _ => {}
                        }
                        self.redraw();
                    }
                    KeyCode::KeyV if ctrl => self.paste(),
                    KeyCode::ArrowDown | KeyCode::ArrowUp if !self.focus.is_field() => self.move_focus(code == KeyCode::ArrowUp),
                    _ if !ctrl => {
                        if let Some(t) = event.text.as_ref() {
                            let t = t.to_string();
                            self.type_text(&t);
                        }
                    }
                    _ => {}
                }
            }
            _ => {}
        }
        LauncherAction::None
    }

    // ------------------------------------------------------------ drawing

    fn draw(&mut self) {
        let Some(window) = self.window.clone() else { return };
        let Some(mut surface) = self.surface.take() else { return };
        self.paint(&window, &mut surface);
        self.surface = Some(surface);
    }

    fn paint(&mut self, window: &Window, surface: &mut Surface) {
        let size = window.inner_size();
        let (Some(nw), Some(nh)) = (NonZeroU32::new(size.width), NonZeroU32::new(size.height)) else { return };
        if surface.resize(nw, nh).is_err() {
            return;
        }
        let Ok(mut buf) = surface.buffer_mut() else { return };
        let theme = Theme::detect(window.theme());
        let mut p = Painter::new(&mut buf, size.width, size.height, window.scale_factor());
        p.clear(theme.page);
        let full = Rect::new(0.0, 0.0, p.w, p.h);
        let request = self.host.as_ref().and_then(|h| h.request.clone());
        let mut f = Frame {
            t: theme, dry: false, live: request.is_none(), hits: Vec::new(), pointer: self.pointer,
            clip: full, focus: self.focus, ring: self.keyboard_focus, p: &mut p,
        };

        // Scrolling content under the tab bar.
        let view_h = f.p.h - HEADER;
        self.scroll = self.scroll.min(self.content_h - view_h).max(0.0);
        f.clip = Rect::new(0.0, HEADER, f.p.w, view_h);
        f.p.clip(Some(f.clip));
        self.content_h = self.dashboard(&mut f, HEADER - self.scroll) + self.scroll;
        f.p.clip(None);
        f.clip = full;
        if self.content_h > view_h {
            let track = view_h - 8.0;
            let bar_h = (track * view_h / self.content_h).max(30.0);
            let bar_y = HEADER + 4.0 + (track - bar_h) * self.scroll / (self.content_h - view_h).max(1.0);
            f.rrect(Rect::new(f.p.w - 7.0, bar_y, 4.0, bar_h), 2.0, alpha(theme.text, 0.2));
        }
        self.tab_bar(&mut f);
        if let Some(who) = request {
            f.live = true;
            self.request_dialog(&mut f, &who);
        }
        let hits = std::mem::take(&mut f.hits);
        drop(f);
        drop(p);
        let _ = buf.present();
        // Focus must stay on something that exists.
        if !hits.iter().any(|(w, _)| *w == self.focus) {
            self.focus = hits.first().map(|h| h.0).unwrap_or(Hit::Id);
        }
        self.hits = hits;
    }

    /// Home plus one tab per open viewer window, and a + button.
    fn tab_bar(&self, f: &mut Frame) {
        let t = f.t;
        let w = f.p.w;
        f.rrect(Rect::new(0.0, 0.0, w, HEADER), 0.0, t.page);
        f.rrect(Rect::new(0.0, HEADER - 1.0, w, 1.0), 0.0, t.border);
        let mut x = 12.0;
        let y = 8.0;
        let h = HEADER - 16.0;
        // Home is the tab this window shows.
        let home_w = measure("Home", 12.0, Face::Bold) + 40.0;
        let home = Rect::new(x, y, home_w, h);
        f.rrect(home, 7.0, t.card);
        if !f.dry {
            f.p.rrect_stroke(home, 7.0, t.border, 1.0);
        }
        f.icon(Icon::Home, x + 17.0, home.cy(), 14.0, t.text);
        f.text(Rect::new(x + 28.0, y, home_w - 30.0, h), "Home", 12.0, Face::Bold, t.text);
        x += home_w + 4.0;

        // Right side: the hosting state.
        let mut right = w - 12.0;
        if let Some(viewer) = self.host.as_ref().and_then(|h| h.viewer.as_ref()) {
            let label = format!("Screen shared with {viewer}");
            let lw = measure(&label, 12.0, Face::Regular).min(260.0);
            right -= lw;
            f.text(Rect::new(right, y, lw, h), &label, 12.0, Face::Regular, t.orange);
            right -= 20.0;
            f.icon(Icon::Network, right + 8.0, y + h / 2.0, 14.0, t.orange);
            right -= 12.0;
        }

        let plus_w = 28.0;
        let n = self.sessions.len().max(1) as f32;
        let tab_w = ((right - x - plus_w - 8.0) / n - 4.0).clamp(90.0, 220.0);
        for (i, s) in self.sessions.iter().enumerate() {
            if x + tab_w > right - plus_w {
                break;
            }
            let r = Rect::new(x, y, tab_w, h);
            let hover = f.hover(r);
            if hover {
                f.rrect(r, 7.0, t.hover);
            }
            f.icon(Icon::Computer, x + 16.0, r.cy(), 13.0, t.secondary);
            let dot = if s.connected { t.green } else { t.orange };
            f.circle(x + 21.0, r.cy() + 4.0, 3.5, t.page);
            f.circle(x + 21.0, r.cy() + 4.0, 2.5, dot);
            f.text(Rect::new(x + 30.0, y, tab_w - 58.0, h), &group_id(&s.id), 12.0, Face::Regular, t.text);
            f.hit(Hit::Tab(i), r);
            let close = Rect::new(r.right() - 24.0, r.cy() - 9.0, 18.0, 18.0);
            if hover || f.focus == Hit::TabClose(i) {
                if f.hover(close) {
                    f.rrect(close, 5.0, alpha(t.text, 0.1));
                }
                f.icon(Icon::Close, close.cx(), close.cy(), 10.0, t.secondary);
                f.hit(Hit::TabClose(i), close);
            }
            x += tab_w + 4.0;
        }
        let plus = Rect::new(x, y, plus_w, h);
        f.icon_button(plus, Icon::Plus, t.secondary, Hit::NewTab);
    }

    fn dashboard(&self, f: &mut Frame, top: f32) -> f32 {
        let avail = f.p.w;
        let pad = if avail < 600.0 { 16.0 } else { 24.0 };
        let inner = (avail - 2.0 * pad).min(1180.0);
        let x0 = ((avail - inner) / 2.0).round();
        let two = inner >= 760.0;
        let lw = if two { inner - SHARE_W - 20.0 } else { inner };
        let y = top + pad;
        let left = self.left_column(f, x0, y, lw);
        let bottom = if two {
            left.max(self.share_card(f, x0 + lw + 20.0, y, SHARE_W))
        } else {
            self.share_card(f, x0, left + 26.0, inner)
        };
        bottom + pad - top
    }

    fn left_column(&self, f: &mut Frame, x: f32, y: f32, w: f32) -> f32 {
        let dry = f.dry;
        f.dry = true;
        let h = self.connect_panel(f, x, y, w);
        f.dry = dry;
        f.panel(Rect::new(x, y, w, h), 14.0, false);
        self.connect_panel(f, x, y, w);
        let mut y = y + h;
        if !self.sessions.is_empty() {
            y += 26.0;
            y += self.open_sessions(f, x, y, w);
        }
        if !self.recents.is_empty() {
            y += 26.0;
            y += self.recent_computers(f, x, y, w);
        }
        y
    }

    /// One wide row: ID, password and Connect, like a search bar.
    fn connect_panel(&self, f: &mut Frame, x: f32, y0: f32, w: f32) -> f32 {
        let t = f.t;
        let pad = if w < 480.0 { 16.0 } else { 22.0 };
        let (x, iw) = (x + pad, w - 2.0 * pad);
        let mut y = y0 + pad;
        f.text(Rect::new(x, y, iw, 30.0), "Connect to a computer", 22.0, Face::Bold, t.text);
        y += 32.0;
        y += f.para(x, y, iw, "Enter the ID and password shown in UltraViewer on the other computer.", 12.5, t.secondary);
        y += 14.0;
        let open = self.sessions.iter().any(|s| s.id == self.id);
        let label = if open { "Show" } else { "Connect" };
        let bw = button_w(label, false).max(96.0);
        let id_text = group_id(&self.id);
        let dots = "•".repeat(self.password.chars().count());
        if iw >= 520.0 {
            let pw = 230.0_f32.min((iw - bw - 20.0) * 0.45);
            let idw = iw - pw - bw - 20.0;
            f.field(Rect::new(x, y, idw, 42.0), Icon::Hash, &id_text, "Partner ID", Hit::Id, Face::Mono, 16.0);
            f.field(Rect::new(x + idw + 10.0, y, pw, 42.0), Icon::Key, &dots, "Password", Hit::Password, Face::Regular, 15.0);
            f.button(Rect::new(x + iw - bw, y, bw, 42.0), label, None, Style::Prominent(t.accent), Hit::Connect);
            y += 42.0;
        } else {
            f.field(Rect::new(x, y, iw, 42.0), Icon::Hash, &id_text, "Partner ID", Hit::Id, Face::Mono, 16.0);
            y += 52.0;
            f.field(Rect::new(x, y, iw, 42.0), Icon::Key, &dots, "Password", Hit::Password, Face::Regular, 15.0);
            y += 52.0;
            f.button(Rect::new(x, y, iw, 40.0), label, None, Style::Prominent(t.accent), Hit::Connect);
            y += 40.0;
        }
        y += 14.0;
        y += f.checkbox(x, y, "Remember password in the system keyring", self.remember, Hit::Remember);
        if !self.status.is_empty() {
            y += 10.0;
            if self.status_error {
                f.icon(Icon::Alert, x + 8.0, y + 9.0, 15.0, t.red);
                y += f.para(x + 22.0, y, iw - 22.0, &self.status, 12.5, t.red);
            } else {
                y += f.para(x, y, iw, &self.status, 12.5, t.secondary);
            }
        }
        y + pad - y0
    }

    fn grid(w: f32, n: usize) -> (usize, f32) {
        let cols = (((w + 12.0) / (TILE_MIN + 12.0)).floor() as usize).clamp(1, n.max(1));
        let tw = (w - 12.0 * (cols as f32 - 1.0)) / cols as f32;
        (cols, tw)
    }

    fn open_sessions(&self, f: &mut Frame, x: f32, y0: f32, w: f32) -> f32 {
        let t = f.t;
        let link = (self.sessions.len() > 1).then_some(("Disconnect all", t.red, Hit::CloseAll));
        let mut y = y0 + f.heading(x, y0, w, "Open sessions", "Every session stays connected in its own window.", link);
        let (cols, tw) = Self::grid(w, self.sessions.len());
        for (i, s) in self.sessions.iter().enumerate() {
            let r = Rect::new(x + (i % cols) as f32 * (tw + 12.0), y + (i / cols) as f32 * (TILE_H + 12.0), tw, TILE_H);
            f.panel(r, 12.0, false);
            let dot = if s.connected { t.green } else { t.orange };
            f.computer_badge(r.x + 14.0, r.y + 14.0, Some(dot));
            let tx = r.x + 64.0;
            let right_w = 104.0;
            let text_w = r.right() - right_w - tx;
            f.text(Rect::new(tx, r.y + 14.0, text_w, 20.0), &group_id(&s.id), 14.0, Face::Bold, t.text);
            let mut cx = tx;
            if let Some(ms) = s.ping {
                let c = gfx::ping_color(&t, ms);
                f.icon(Icon::Network, cx + 6.0, r.y + 42.0, 11.0, c);
                cx += 14.0 + f.text(Rect::new(cx + 14.0, r.y + 34.0, 80.0, 16.0), &format!("{ms} ms"), 11.5, Face::Regular, c);
                cx += 8.0;
            }
            let status = if s.connected { "Connected" } else { s.status.as_str() };
            f.text(Rect::new(cx, r.y + 34.0, (r.right() - right_w - cx).max(0.0), 16.0), status, 11.5, Face::Regular, t.secondary);
            let show = Rect::new(r.right() - 96.0, r.cy() - 13.0, 56.0, 26.0);
            f.button(show, "Show", None, Style::Bordered, Hit::ShowSession(i));
            f.icon_button(Rect::new(r.right() - 36.0, r.cy() - 13.0, 26.0, 26.0), Icon::Power, t.red, Hit::CloseSession(i));
        }
        let rows = self.sessions.len().div_ceil(cols) as f32;
        y += rows * TILE_H + (rows - 1.0) * 12.0;
        y - y0
    }

    fn recent_computers(&self, f: &mut Frame, x: f32, y0: f32, w: f32) -> f32 {
        let t = f.t;
        let mut y = y0 + f.heading(x, y0, w, "Recent computers", "Click to connect with the saved password.",
                                   Some(("Clear history", t.accent, Hit::ClearRecents)));
        let (cols, tw) = Self::grid(w, self.recents.len());
        for (i, id) in self.recents.iter().enumerate() {
            let r = Rect::new(x + (i % cols) as f32 * (tw + 12.0), y + (i / cols) as f32 * (TILE_H + 12.0), tw, TILE_H);
            let hover = f.hover(r);
            let open = self.sessions.iter().any(|s| s.id == *id);
            f.panel(r, 12.0, hover || f.ring && f.focus == Hit::Recent(i));
            f.hit(Hit::Recent(i), r);
            f.computer_badge(r.x + 14.0, r.y + 14.0, None);
            let tx = r.x + 64.0;
            let text_w = r.right() - 80.0 - tx;
            f.text(Rect::new(tx, r.y + 14.0, text_w, 20.0), &group_id(id), 14.0, Face::Mono, t.text);
            if open {
                f.circle(tx + 3.0, r.y + 42.0, 3.0, t.green);
                f.text(Rect::new(tx + 11.0, r.y + 34.0, text_w, 16.0), "Open", 11.5, Face::Regular, t.secondary);
            } else {
                f.text(Rect::new(tx, r.y + 34.0, text_w, 16.0), "Windows computer", 11.5, Face::Regular, t.secondary);
            }
            let (gx, gy) = (r.right() - 24.0, r.cy());
            let a = if hover || open { 1.0 } else { 0.35 };
            f.circle(gx, gy, 10.0, alpha(t.accent, a));
            f.icon(Icon::ChevronRight, gx + 0.5, gy, 13.0, alpha(0xffff_ffff, a.max(0.8)));
            if hover && !open {
                f.icon_button(Rect::new(gx - 40.0, gy - 12.0, 24.0, 24.0), Icon::Close, t.secondary, Hit::RemoveRecent(i));
            }
        }
        let rows = self.recents.len().div_ceil(cols) as f32;
        y += rows * TILE_H + (rows - 1.0) * 12.0;
        y - y0
    }

    fn share_card(&self, f: &mut Frame, x: f32, y: f32, w: f32) -> f32 {
        let dry = f.dry;
        f.dry = true;
        let h = self.share_content(f, x, y, w);
        f.dry = dry;
        f.panel(Rect::new(x, y, w, h), 14.0, false);
        self.share_content(f, x, y, w);
        y + h
    }

    fn share_content(&self, f: &mut Frame, x0: f32, y0: f32, w: f32) -> f32 {
        let t = f.t;
        let pad = 18.0;
        let (x, iw) = (x0 + pad, w - 2.0 * pad);
        let mut y = y0 + pad;
        // Heading: tinted symbol and title.
        let badge = Rect::new(x, y, 30.0, 30.0);
        f.rrect(badge, 8.0, alpha(t.teal, 0.14));
        f.icon(Icon::Computer, badge.cx(), badge.cy(), 17.0, t.teal);
        f.text(Rect::new(x + 42.0, y, iw - 42.0, 30.0), "Share this computer", 15.0, Face::Bold, t.text);
        y += 30.0 + 16.0;

        let host = self.host.as_ref();
        match host.and_then(|h| h.id.as_ref().zip(h.password.as_ref())) {
            Some((id, password)) => {
                f.text(Rect::new(x, y, iw, 18.0), "Your ID", 12.5, Face::Bold, t.text);
                y += 22.0;
                let copy_id = Rect::new(x + iw - 28.0, y + 1.0, 28.0, 28.0);
                f.text(Rect::new(x, y, iw - 34.0, 30.0), &group_id(id), 23.0, Face::Mono, t.text);
                let icon = if self.copied == Some(Hit::CopyId) { Icon::Check } else { Icon::Copy };
                f.icon_button(copy_id, icon, t.accent, Hit::CopyId);
                y += 30.0 + 12.0;
                f.text(Rect::new(x, y, iw, 18.0), "Password", 12.5, Face::Bold, t.text);
                y += 22.0;
                let shown = if self.reveal_password { password.clone() } else { "••••••••".into() };
                let copy_pw = Rect::new(x + iw - 28.0, y + 1.0, 28.0, 28.0);
                let reveal_label = if self.reveal_password { "Hide" } else { "Show" };
                let rw = measure(reveal_label, 12.5, Face::Regular) + 30.0;
                let reveal = Rect::new(copy_pw.x - rw - 4.0, y + 2.0, rw, 26.0);
                f.text(Rect::new(x, y, reveal.x - x - 6.0, 30.0), &shown, 17.0, Face::Mono, t.text);
                if f.hover(reveal) {
                    f.rrect(reveal, 6.0, t.hover);
                }
                f.icon(if self.reveal_password { Icon::EyeSlash } else { Icon::Eye }, reveal.x + 13.0, reveal.cy(), 15.0, t.accent);
                f.text(Rect::new(reveal.x + 24.0, reveal.y, rw - 26.0, reveal.h), reveal_label, 12.5, Face::Regular, t.accent);
                f.focus_ring(Hit::RevealPassword, reveal, 6.0);
                f.hit(Hit::RevealPassword, reveal);
                let icon = if self.copied == Some(Hit::CopyPassword) { Icon::Check } else { Icon::Copy };
                f.icon_button(copy_pw, icon, t.accent, Hit::CopyPassword);
                y += 30.0 + 14.0;
            }
            None => {
                let text = if host.is_some() { "Getting this computer's ID…" } else { "Start sharing to get this computer's UltraViewer ID." };
                y += f.para(x, y, iw, text, 12.5, t.secondary);
                y += 14.0;
            }
        }

        // Status: who is connected, or what sharing waits for.
        let (label, color, icon) = match host {
            Some(h) if h.viewer.is_some() => (format!("Sharing with {}", h.viewer.as_deref().unwrap_or("")), t.orange, Icon::Network),
            Some(h) if h.request.is_some() => ("Your approval is needed".to_string(), t.orange, Icon::Person),
            Some(h) if h.id.is_some() => ("Waiting for Windows".to_string(), t.secondary, Icon::Network),
            Some(_) => ("Starting…".to_string(), t.secondary, Icon::Network),
            None => ("Incoming access is off".to_string(), t.secondary, Icon::Network),
        };
        let block = Rect::new(x, y, iw, 0.0);
        let mut by = y + 12.0;
        let block_x = x + 12.0;
        let block_w = iw - 24.0;
        let measure_y = by;
        // Measure the block, then draw its tinted background and contents.
        let dry = f.dry;
        f.dry = true;
        by += self.status_block(f, block_x, by, block_w, &label, color, icon);
        f.dry = dry;
        let bh = by - measure_y + 24.0;
        f.rrect(Rect::new(block.x, block.y, block.w, bh), 10.0,
                if host.is_some_and(|h| h.viewer.is_some()) { alpha(t.orange, 0.08) } else { alpha(t.text, 0.035) });
        self.status_block(f, block_x, measure_y, block_w, &label, color, icon);
        y += bh + 14.0;

        if let Some((_, size, name)) = host.and_then(|h| h.file.as_ref()) {
            let size: u64 = size.parse().unwrap_or(0);
            y += f.para(x, y, iw, &format!("{name} ({} KB) is offered to you.", size.div_ceil(1024)), 12.5, t.text);
            y += 8.0;
            let bw = (iw - 8.0) / 2.0;
            f.button(Rect::new(x, y, bw, 32.0), "Save to Downloads", None, Style::Prominent(t.teal), Hit::AcceptFile);
            f.button(Rect::new(x + bw + 8.0, y, bw, 32.0), "Refuse", None, Style::Bordered, Hit::RefuseFile);
            y += 32.0 + 14.0;
        }

        // Actions.
        match host {
            Some(h) if h.viewer.is_some() => {
                let bw = (iw - 8.0) / 2.0;
                f.button(Rect::new(x, y, bw, 34.0), "End session", Some(Icon::Power), Style::Destructive, Hit::EndViewer);
                f.button(Rect::new(x + bw + 8.0, y, bw, 34.0), "Stop sharing", None, Style::Bordered, Hit::StopSharing);
            }
            Some(_) => f.button(Rect::new(x, y, iw, 34.0), "Pause incoming access", None, Style::Bordered, Hit::StopSharing),
            None => f.button(Rect::new(x, y, iw, 36.0), "Start sharing this computer", Some(Icon::Network),
                             Style::Prominent(t.teal), Hit::Share),
        }
        y += 36.0 + 10.0;
        y += f.para(x, y, iw, "Enter this ID and password on Windows. Screen sharing begins after your approval.", 11.5, t.secondary);
        y + pad - y0
    }

    #[allow(clippy::too_many_arguments)]
    fn status_block(&self, f: &mut Frame, x: f32, y0: f32, w: f32, label: &str, color: Color, icon: Icon) -> f32 {
        let t = f.t;
        let mut y = y0;
        f.icon(icon, x + 8.0, y + 10.0, 15.0, color);
        f.text(Rect::new(x + 22.0, y, w - 22.0, 20.0), label, 12.5, Face::Bold, color);
        y += 20.0;
        if !self.host_status.is_empty() {
            y += 4.0;
            y += f.para(x, y, w, &self.host_status, 11.5, t.secondary);
        }
        if let Some(h) = self.host.as_ref().filter(|h| h.viewer.is_some()) {
            y += 10.0;
            f.text(Rect::new(x, y, w - 50.0, 22.0), "Allow control of this computer", 12.5, Face::Regular, t.text);
            f.switch(Rect::new(x + w - 38.0, y + 2.0, 38.0, 22.0), h.control, Hit::ToggleControl);
            y += 24.0;
        }
        y - y0
    }

    /// The approval sheet for an incoming connection (IncomingMacConnectionView).
    fn request_dialog(&self, f: &mut Frame, who: &str) {
        let t = f.t;
        let (w, h) = (f.p.w, f.p.h);
        f.rrect(Rect::new(0.0, 0.0, w, h), 0.0, if t.dark { 0x8000_0000 } else { 0x4d00_0000 });
        let dw = (w - 32.0).min(480.0);
        let pad = 28.0;
        let iw = dw - 2.0 * pad;
        let body = "Allow viewing to share your screen. Allow control also gives access to your mouse and keyboard.";
        let first = format!("{who} wants to access this computer.");
        let lh = gfx::line_height(13.0);
        let lines = wrap(&first, 13.0, Face::Regular, iw).len() + wrap(body, 12.5, Face::Regular, iw).len();
        let dh = pad + 44.0 + 16.0 + 28.0 + 10.0 + lines as f32 * lh + 10.0 + 22.0 + 36.0 + pad;
        let r = Rect::new(((w - dw) / 2.0).round(), ((h - dh) / 2.0).round().max(8.0), dw, dh);
        if !f.dry {
            f.p.shadow(r, 14.0, 0x40_000000, 24.0, 8.0);
        }
        f.p.card(r, 14.0, t.card, t.border);
        let x = r.x + pad;
        let mut y = r.y + pad;
        f.circle(x + 22.0, y + 22.0, 22.0, alpha(t.teal, 0.14));
        f.icon(Icon::Person, x + 22.0, y + 22.0, 26.0, t.teal);
        y += 44.0 + 16.0;
        f.text(Rect::new(x, y, iw, 28.0), "Incoming connection", 20.0, Face::Bold, t.text);
        y += 38.0;
        y += f.para(x, y, iw, &first, 13.0, t.text);
        y += 4.0;
        f.para(x, y, iw, body, 12.5, t.secondary);
        let y = r.bottom() - pad - 36.0;
        let allow = button_w("Allow control", false);
        let view = button_w("Allow viewing", false);
        let decline = button_w("Decline", false);
        f.button(Rect::new(x, y, decline, 36.0), "Decline", None, Style::Bordered, Hit::Approve(2));
        f.button(Rect::new(r.right() - pad - allow - 8.0 - view, y, view, 36.0), "Allow viewing", None, Style::Bordered, Hit::Approve(1));
        f.button(Rect::new(r.right() - pad - allow, y, allow, 36.0), "Allow control", None, Style::Prominent(t.teal), Hit::Approve(0));
    }
}

impl Drop for Launcher {
    fn drop(&mut self) {
        self.stop_hosting();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids_group_like_ultraviewer() {
        assert_eq!(group_id("123456789"), "123 456 789");
        assert_eq!(group_id("1234567890"), "1 234 567 890");
        assert_eq!(group_id("12"), "12");
        assert_eq!(group_id(""), "");
    }

    #[test]
    fn recents_are_unique_newest_first_and_bounded() {
        let mut r = Vec::new();
        for i in 0..10 {
            remember(&mut r, &i.to_string());
        }
        remember(&mut r, "5");
        assert_eq!(r.len(), MAX_RECENTS);
        assert_eq!(r[..3], ["5", "9", "8"]);
        assert!(valid_id("123") && !valid_id("12a") && !valid_id(""));
    }

    #[test]
    fn tiles_fill_the_row() {
        assert_eq!(Launcher::grid(600.0, 5).0, 2);
        assert_eq!(Launcher::grid(600.0, 1).0, 1);
        let (cols, w) = Launcher::grid(272.0 * 3.0 - 12.0, 9);
        assert_eq!((cols, w), (3, 260.0));
    }
}
