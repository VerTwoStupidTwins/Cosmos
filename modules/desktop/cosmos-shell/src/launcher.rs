//! Material 3 Expressive application launcher (`cosmos-shell launcher` / Mod+Space):
//! - Fuzzy + frequency-ranked desktop app search via `gio::AppInfo` (reloaded on open so rebuilds appear live).
//! - Special modes: `=` calculator (Enter copies), `>` run shell command in kitty, `?` DuckDuckGo web search.
//! - Launches apps inside their own `systemd-run --user --scope` so they survive cosmos-shell restarts.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::PathBuf;

use gtk4_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, gio, glib};
use relm4::{Component, ComponentParts, ComponentSender};

const MAX_VISIBLE_ROWS: usize = 40;

#[derive(Debug, Clone)]
struct AppEntry {
    id: String,
    name: String,
    subtitle: String,
    keywords: String,
    icon: Option<gio::Icon>,
    exec_argv: Vec<String>,
    terminal: bool,
    working_dir: Option<String>,
}

#[derive(Debug, Clone)]
enum ResultRow {
    App(AppEntry),
    Calc {
        display: String,
        subtitle: String,
        value: Option<String>,
    },
    Run {
        cmd: String,
    },
    Web {
        query: String,
    },
}

#[derive(Debug)]
pub enum LauncherMsg {
    Toggle,
    Close,
    QueryChanged(String),
    Move(isize),
    Select(usize),
    Activate(usize),
    ActivateSelected,
}

pub struct Launcher {
    open: bool,
    apps: Vec<AppEntry>,
    usage: HashMap<String, u32>,
    usage_path: PathBuf,
    query: String,
    results: Vec<ResultRow>,
    selected: usize,
}

pub struct LauncherWidgets {
    card: gtk::Box,
    status: gtk::Label,
    search_icon: gtk::Label,
    entry: gtk::Entry,
    scroll: gtk::ScrolledWindow,
    list: gtk::Box,
    rows: Vec<gtk::Button>,
    empty: gtk::Label,
}

impl Component for Launcher {
    type CommandOutput = ();
    type Input = LauncherMsg;
    type Output = ();
    type Init = ();
    type Root = gtk::Window;
    type Widgets = LauncherWidgets;

    fn init_root() -> Self::Root {
        gtk::Window::builder()
            .css_classes(["cosmos-overlay", "cosmos-launcher"])
            .build()
    }

    fn init(_: (), window: Self::Root, sender: ComponentSender<Self>) -> ComponentParts<Self> {
        window.init_layer_shell();
        window.set_namespace(Some("cosmos-launcher"));
        window.set_layer(Layer::Overlay);
        for edge in [Edge::Top, Edge::Bottom, Edge::Left, Edge::Right] {
            window.set_anchor(edge, true);
        }
        window.set_exclusive_zone(-1);
        window.set_keyboard_mode(KeyboardMode::Exclusive);

        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(14)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Start)
            .margin_top(110)
            .width_request(620)
            .css_classes(["overlay-card"])
            .build();

        let header = gtk::Box::builder()
            .spacing(12)
            .valign(gtk::Align::Center)
            .build();
        let title = gtk::Label::builder()
            .label("Applications")
            .css_classes(["overlay-title"])
            .xalign(0.0)
            .hexpand(true)
            .build();
        let status = gtk::Label::builder()
            .css_classes(["overlay-pill"])
            .valign(gtk::Align::Center)
            .build();
        header.append(&title);
        header.append(&status);

        // Search pill
        let search_box = gtk::Box::builder()
            .spacing(10)
            .valign(gtk::Align::Center)
            .css_classes(["search-pill"])
            .build();
        let search_icon = sym("search");
        search_icon.add_css_class("search-icon");
        let entry = gtk::Entry::builder()
            .hexpand(true)
            .placeholder_text("Search apps  ·  = calc  ·  > run  ·  ? web")
            .css_classes(["search-entry"])
            .build();
        let s = sender.clone();
        entry.connect_changed(move |e| s.input(LauncherMsg::QueryChanged(e.text().to_string())));
        let s = sender.clone();
        entry.connect_activate(move |_| s.input(LauncherMsg::ActivateSelected));
        search_box.append(&search_icon);
        search_box.append(&entry);

        let list = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(4)
            .css_classes(["overlay-list"])
            .build();
        let scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .max_content_height(420)
            .child(&list)
            .build();

        let empty = gtk::Label::builder()
            .label("No matching applications")
            .halign(gtk::Align::Center)
            .margin_top(20)
            .margin_bottom(20)
            .css_classes(["overlay-empty"])
            .visible(false)
            .build();

        let hint = gtk::Label::builder()
            .label("↑↓ select  ·  ⏎ launch  ·  Esc close")
            .xalign(1.0)
            .css_classes(["overlay-hint"])
            .build();

        card.append(&header);
        card.append(&search_box);
        card.append(&scroll);
        card.append(&empty);
        card.append(&hint);
        window.set_child(Some(&card));

        // Click outside closes.
        let swallow = gtk::GestureClick::new();
        swallow.connect_pressed(|g, _, _, _| {
            g.set_state(gtk::EventSequenceState::Claimed);
        });
        card.add_controller(swallow);
        let outside = gtk::GestureClick::new();
        let s = sender.clone();
        outside.connect_released(move |_, _, _, _| s.input(LauncherMsg::Close));
        window.add_controller(outside);

        // Capture navigation keys ahead of the Entry.
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let s = sender.clone();
        keys.connect_key_pressed(move |_, key, _, mods| {
            let ctrl = mods.contains(gdk::ModifierType::CONTROL_MASK);
            let msg = match key {
                gdk::Key::Escape => LauncherMsg::Close,
                gdk::Key::Up | gdk::Key::ISO_Left_Tab => LauncherMsg::Move(-1),
                gdk::Key::Down | gdk::Key::Tab => LauncherMsg::Move(1),
                gdk::Key::Page_Up => LauncherMsg::Move(-8),
                gdk::Key::Page_Down => LauncherMsg::Move(8),
                gdk::Key::j | gdk::Key::n if ctrl => LauncherMsg::Move(1),
                gdk::Key::k | gdk::Key::p if ctrl => LauncherMsg::Move(-1),
                _ => return glib::Propagation::Proceed,
            };
            s.input(msg);
            glib::Propagation::Stop
        });
        window.add_controller(keys);

        let usage_path = glib::user_state_dir().join("cosmos-shell/launcher-usage.json");
        let usage = load_usage(&usage_path);

        let model = Launcher {
            open: false,
            apps: Vec::new(),
            usage,
            usage_path,
            query: String::new(),
            results: Vec::new(),
            selected: 0,
        };
        let widgets = LauncherWidgets {
            card,
            status,
            search_icon,
            entry,
            scroll,
            list,
            rows: Vec::new(),
            empty,
        };
        ComponentParts { model, widgets }
    }

    fn update_with_view(
        &mut self,
        w: &mut LauncherWidgets,
        msg: LauncherMsg,
        sender: ComponentSender<Self>,
        window: &Self::Root,
    ) {
        match msg {
            LauncherMsg::Toggle => {
                if self.open {
                    self.close(window, w);
                } else {
                    self.open = true;
                    self.apps = load_apps();
                    self.query.clear();
                    self.selected = 0;
                    w.entry.set_text("");
                    self.recompute_results();
                    self.sync_window(window, w);
                    self.rebuild_list(w, &sender);
                    w.entry.grab_focus();
                }
            }
            LauncherMsg::Close => self.close(window, w),
            LauncherMsg::QueryChanged(q) => {
                if !self.open {
                    return;
                }
                self.query = q;
                self.selected = 0;
                self.recompute_results();
                self.rebuild_list(w, &sender);
            }
            LauncherMsg::Move(delta) => {
                let n = self.results.len();
                if n == 0 {
                    return;
                }
                let next = (self.selected as isize + delta).rem_euclid(n as isize) as usize;
                self.selected = next;
                self.sync_selection(w);
            }
            LauncherMsg::Select(i) => {
                if i < self.results.len() && self.selected != i {
                    self.selected = i;
                    self.sync_selection(w);
                }
            }
            LauncherMsg::ActivateSelected => {
                if self.selected < self.results.len() {
                    let row = self.results[self.selected].clone();
                    self.launch_row(row);
                    self.close(window, w);
                }
            }
            LauncherMsg::Activate(i) => {
                if let Some(row) = self.results.get(i).cloned() {
                    self.launch_row(row);
                    self.close(window, w);
                }
            }
        }
    }
}

impl Launcher {
    fn close(&mut self, window: &gtk::Window, w: &LauncherWidgets) {
        self.open = false;
        self.sync_window(window, w);
    }

    fn sync_window(&self, window: &gtk::Window, w: &LauncherWidgets) {
        if window.is_visible() != self.open {
            window.set_visible(self.open);
            set_class(&w.card, "shown", self.open);
        }
    }

    fn recompute_results(&mut self) {
        let trimmed = self.query.trim();
        if let Some(expr) = trimmed.strip_prefix('=') {
            let expr = expr.trim();
            let val = eval_expr(expr).map(format_number);
            let (display, subtitle) = match &val {
                Some(v) => (format!("= {v}"), format!("Calculator · Enter copies {v}")),
                None => (
                    if expr.is_empty() {
                        "…".into()
                    } else {
                        expr.into()
                    },
                    "Calculator · + - * / % ^ ( ) sqrt sin cos tan ln pi e".into(),
                ),
            };
            self.results = vec![ResultRow::Calc {
                display,
                subtitle,
                value: val,
            }];
            return;
        }
        if let Some(cmd) = trimmed.strip_prefix('>') {
            let cmd = cmd.trim();
            self.results = if cmd.is_empty() {
                Vec::new()
            } else {
                vec![ResultRow::Run { cmd: cmd.into() }]
            };
            return;
        }
        if let Some(q) = trimmed.strip_prefix('?') {
            let q = q.trim();
            self.results = if q.is_empty() {
                Vec::new()
            } else {
                vec![ResultRow::Web { query: q.into() }]
            };
            return;
        }

        let q = trimmed.to_lowercase();
        let uses = |id: &str| self.usage.get(id).copied().unwrap_or(0).min(50) as i32;

        if q.is_empty() {
            let mut list = self.apps.clone();
            list.sort_by(|a, b| {
                uses(&b.id)
                    .cmp(&uses(&a.id))
                    .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            });
            self.results = list
                .into_iter()
                .take(MAX_VISIBLE_ROWS)
                .map(ResultRow::App)
                .collect();
            return;
        }

        let mut scored: Vec<(i32, &AppEntry)> = self
            .apps
            .iter()
            .filter_map(|app| score_app(app, &q).map(|s| (s + uses(&app.id) * 2, app)))
            .collect();
        scored.sort_by(|a, b| {
            b.0.cmp(&a.0)
                .then_with(|| a.1.name.to_lowercase().cmp(&b.1.name.to_lowercase()))
        });
        self.results = scored
            .into_iter()
            .take(MAX_VISIBLE_ROWS)
            .map(|(_, a)| ResultRow::App(a.clone()))
            .collect();
    }

    fn rebuild_list(&self, w: &mut LauncherWidgets, sender: &ComponentSender<Self>) {
        while let Some(child) = w.list.first_child() {
            w.list.remove(&child);
        }
        w.rows.clear();

        let trimmed = self.query.trim();
        let icon = if trimmed.starts_with('=') {
            "calculate"
        } else if trimmed.starts_with('>') {
            "terminal"
        } else if trimmed.starts_with('?') {
            "public"
        } else {
            "search"
        };
        w.search_icon.set_label(icon);

        w.status
            .set_label(&format!("{} / {}", self.results.len(), self.apps.len()));
        w.empty.set_visible(self.results.is_empty());
        w.scroll.set_visible(!self.results.is_empty());

        for (i, row) in self.results.iter().enumerate() {
            let btn = gtk::Button::builder()
                .css_classes(["overlay-row"])
                .focusable(false)
                .build();
            if i == self.selected {
                btn.add_css_class("selected");
            }
            let inner = gtk::Box::builder()
                .spacing(12)
                .valign(gtk::Align::Center)
                .build();

            match row {
                ResultRow::App(app) => {
                    inner.append(&app_icon_widget(app));
                    inner.append(&row_text(&app.name, &app.subtitle));
                }
                ResultRow::Calc {
                    display, subtitle, ..
                } => {
                    inner.append(&special_badge("calculate"));
                    inner.append(&row_text(display, subtitle));
                }
                ResultRow::Run { cmd } => {
                    inner.append(&special_badge("terminal"));
                    inner.append(&row_text(cmd, "Run command in kitty"));
                }
                ResultRow::Web { query } => {
                    inner.append(&special_badge("public"));
                    inner.append(&row_text(query, "Search the web · DuckDuckGo"));
                }
            }

            let num = gtk::Label::builder()
                .label(format!("{:02}", i + 1))
                .css_classes(["row-index"])
                .build();
            inner.append(&num);
            btn.set_child(Some(&inner));

            let s = sender.clone();
            btn.connect_clicked(move |_| s.input(LauncherMsg::Activate(i)));
            let hover = gtk::EventControllerMotion::new();
            let s = sender.clone();
            hover.connect_enter(move |_, _, _| s.input(LauncherMsg::Select(i)));
            btn.add_controller(hover);

            w.list.append(&btn);
            w.rows.push(btn);
        }

        w.scroll.vadjustment().set_value(0.0);
    }

    fn sync_selection(&self, w: &LauncherWidgets) {
        for (i, btn) in w.rows.iter().enumerate() {
            set_class(btn, "selected", i == self.selected);
        }
        if let Some(row) = w.rows.get(self.selected) {
            scroll_row_into_view(&w.scroll, row);
        }
    }

    fn launch_row(&mut self, row: ResultRow) {
        match row {
            ResultRow::App(app) => {
                if app.exec_argv.is_empty() {
                    return;
                }
                let mut cmd: Vec<String> = vec![
                    "systemd-run".into(),
                    "--user".into(),
                    "--scope".into(),
                    "--collect".into(),
                    "--quiet".into(),
                    "--slice=app.slice".into(),
                ];
                let dir = app
                    .working_dir
                    .unwrap_or_else(|| glib::home_dir().to_string_lossy().into_owned());
                cmd.push(format!("--working-directory={dir}"));
                cmd.push("--".into());
                if app.terminal {
                    cmd.extend(["kitty".into(), "--single-instance".into(), "-e".into()]);
                }
                cmd.extend(app.exec_argv);
                let refs: Vec<&str> = cmd.iter().map(String::as_str).collect();
                crate::spawn_detached(&refs);

                *self.usage.entry(app.id).or_insert(0) += 1;
                save_usage(&self.usage_path, &self.usage);
            }
            ResultRow::Calc { value: Some(v), .. } => {
                crate::spawn_detached(&["wl-copy", "--", &v]);
            }
            ResultRow::Calc { value: None, .. } => {}
            ResultRow::Run { cmd } => {
                let home = glib::home_dir().to_string_lossy().into_owned();
                let wd = format!("--working-directory={home}");
                crate::spawn_detached(&[
                    "systemd-run",
                    "--user",
                    "--scope",
                    "--collect",
                    "--quiet",
                    "--slice=app.slice",
                    &wd,
                    "--",
                    "kitty",
                    "--single-instance",
                    "--hold",
                    "sh",
                    "-c",
                    &cmd,
                ]);
            }
            ResultRow::Web { query } => {
                let url = format!("https://duckduckgo.com/?q={}", url_encode(&query));
                crate::spawn_detached(&[
                    "systemd-run",
                    "--user",
                    "--scope",
                    "--collect",
                    "--quiet",
                    "--slice=app.slice",
                    "--",
                    "xdg-open",
                    &url,
                ]);
            }
        }
    }
}

// ---- Desktop app discovery & ranking -------------------------------------------------------------------------

fn load_apps() -> Vec<AppEntry> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for info in gio::AppInfo::all() {
        if !info.should_show() {
            continue;
        }
        let id = info
            .id()
            .map(|s| s.to_string())
            .unwrap_or_else(|| info.name().to_string());
        if !seen.insert(id.clone()) {
            continue;
        }
        let name = info.name().to_string();
        let meta = read_desktop_meta(&id);
        let comment = info
            .description()
            .map(|s| s.to_string())
            .unwrap_or_default();
        let subtitle = if !meta.generic_name.is_empty() {
            meta.generic_name
        } else {
            comment
        };
        let exec_raw = meta
            .exec
            .or_else(|| info.commandline().map(|p| p.to_string_lossy().into_owned()))
            .unwrap_or_default();
        let exec_argv = parse_desktop_exec(&exec_raw);
        if exec_argv.is_empty() {
            continue;
        }
        out.push(AppEntry {
            id,
            name,
            subtitle,
            keywords: meta.keywords,
            icon: info.icon(),
            exec_argv,
            terminal: meta.terminal,
            working_dir: meta.working_dir,
        });
    }
    out
}

#[derive(Default)]
struct DesktopMeta {
    generic_name: String,
    keywords: String,
    terminal: bool,
    working_dir: Option<String>,
    exec: Option<String>,
}

/// Reads the `[Desktop Entry]` fields that `gio::AppInfo` does not expose directly without `gio-unix`.
fn read_desktop_meta(id: &str) -> DesktopMeta {
    let mut dirs = Vec::new();
    dirs.push(glib::user_data_dir());
    dirs.extend(glib::system_data_dirs());

    let mut path = None;
    for dir in dirs {
        let candidate = dir.join("applications").join(id);
        if candidate.is_file() {
            path = Some(candidate);
            break;
        }
    }
    let Some(path) = path else {
        return DesktopMeta::default();
    };
    let Ok(text) = fs::read_to_string(path) else {
        return DesktopMeta::default();
    };

    let mut meta = DesktopMeta::default();
    let mut in_entry = false;
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if trimmed.starts_with('[') {
            in_entry = trimmed == "[Desktop Entry]";
            continue;
        }
        if !in_entry {
            continue;
        }
        let Some((k, v)) = trimmed.split_once('=') else {
            continue;
        };
        match k.trim() {
            "GenericName" if meta.generic_name.is_empty() => meta.generic_name = v.trim().into(),
            "Keywords" if meta.keywords.is_empty() => {
                meta.keywords = v.replace(';', " ");
            }
            "Terminal" => meta.terminal = v.trim().eq_ignore_ascii_case("true"),
            "Path" => {
                let p = v.trim();
                if !p.is_empty() {
                    meta.working_dir = Some(p.into());
                }
            }
            "Exec" if meta.exec.is_none() => meta.exec = Some(v.trim().into()),
            _ => {}
        }
    }
    meta
}

/// Parses a freedesktop `Exec=` line, stripping `%u`/`%U`/`%f`/`%F`/`%i`/`%c`/`%k` field codes.
fn parse_desktop_exec(exec: &str) -> Vec<String> {
    let mut args = Vec::new();
    let mut cur = String::new();
    let mut in_single = false;
    let mut in_double = false;
    let mut chars = exec.chars().peekable();

    while let Some(c) = chars.next() {
        match c {
            '\'' if !in_double => in_single = !in_single,
            '"' if !in_single => in_double = !in_double,
            '\\' if !in_single => {
                if let Some(next) = chars.next() {
                    cur.push(next);
                }
            }
            c if c.is_whitespace() && !in_single && !in_double => {
                if !cur.is_empty() {
                    args.push(std::mem::take(&mut cur));
                }
            }
            other => cur.push(other),
        }
    }
    if !cur.is_empty() {
        args.push(cur);
    }

    args.into_iter()
        .filter_map(|arg| {
            if matches!(
                arg.as_str(),
                "%f" | "%F"
                    | "%u"
                    | "%U"
                    | "%d"
                    | "%D"
                    | "%n"
                    | "%N"
                    | "%i"
                    | "%c"
                    | "%k"
                    | "%v"
                    | "%m"
            ) {
                None
            } else {
                Some(arg.replace("%%", "%"))
            }
        })
        .collect()
}

fn score_app(app: &AppEntry, query: &str) -> Option<i32> {
    let name = app.name.to_lowercase();
    if name == query {
        return Some(1000);
    }
    if name.starts_with(query) {
        return Some(800 - name.len() as i32);
    }
    if name
        .split(|c: char| c.is_whitespace() || matches!(c, '-' | '_' | '.'))
        .any(|w| w.starts_with(query))
    {
        return Some(600);
    }
    if name.contains(query) {
        return Some(400);
    }
    if app.subtitle.to_lowercase().contains(query) {
        return Some(300);
    }
    if app.keywords.to_lowercase().contains(query) {
        return Some(250);
    }
    // Subsequence match ("ffx" -> "Firefox").
    let mut qi = query.chars().peekable();
    for c in name.chars() {
        if qi.peek() == Some(&c) {
            qi.next();
        }
    }
    if qi.peek().is_none() {
        Some(100 - (name.len() as i32 / 10))
    } else {
        None
    }
}

fn load_usage(path: &PathBuf) -> HashMap<String, u32> {
    let text = fs::read_to_string(path)
        .or_else(|_| {
            fs::read_to_string(glib::user_state_dir().join("quickshell/launcher-usage.json"))
        })
        .unwrap_or_default();
    serde_json::from_str(&text).unwrap_or_default()
}

fn save_usage(path: &PathBuf, usage: &HashMap<String, u32>) {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    if let Ok(json) = serde_json::to_string(usage) {
        let _ = fs::write(path, json);
    }
}

// ---- Safe expression calculator (`=` mode) -------------------------------------------------------------------

fn eval_expr(input: &str) -> Option<f64> {
    let tokens = tokenize(input)?;
    if tokens.is_empty() {
        return None;
    }
    let mut p = Parser {
        tokens: &tokens,
        pos: 0,
    };
    let val = p.parse_add()?;
    if p.pos != tokens.len() || !val.is_finite() {
        return None;
    }
    Some(val)
}

#[derive(Debug, Clone, PartialEq)]
enum Tok {
    Num(f64),
    Ident(String),
    Plus,
    Minus,
    Star,
    Slash,
    Percent,
    Caret,
    LParen,
    RParen,
    Comma,
}

fn tokenize(s: &str) -> Option<Vec<Tok>> {
    let mut out = Vec::new();
    let mut chars = s.chars().peekable();
    while let Some(&c) = chars.peek() {
        match c {
            c if c.is_whitespace() => {
                chars.next();
            }
            '0'..='9' | '.' => {
                let mut buf = String::new();
                while let Some(&d) = chars.peek() {
                    if d.is_ascii_digit() || d == '.' {
                        buf.push(d);
                        chars.next();
                    } else {
                        break;
                    }
                }
                out.push(Tok::Num(buf.parse().ok()?));
            }
            'a'..='z' | 'A'..='Z' | '_' => {
                let mut buf = String::new();
                while let Some(&d) = chars.peek() {
                    if d.is_ascii_alphanumeric() || d == '_' {
                        buf.push(d.to_ascii_lowercase());
                        chars.next();
                    } else {
                        break;
                    }
                }
                out.push(Tok::Ident(buf));
            }
            '+' => {
                chars.next();
                out.push(Tok::Plus);
            }
            '-' => {
                chars.next();
                out.push(Tok::Minus);
            }
            '*' => {
                chars.next();
                out.push(Tok::Star);
            }
            '/' => {
                chars.next();
                out.push(Tok::Slash);
            }
            '%' => {
                chars.next();
                out.push(Tok::Percent);
            }
            '^' => {
                chars.next();
                out.push(Tok::Caret);
            }
            '(' => {
                chars.next();
                out.push(Tok::LParen);
            }
            ')' => {
                chars.next();
                out.push(Tok::RParen);
            }
            ',' => {
                chars.next();
                out.push(Tok::Comma);
            }
            _ => return None,
        }
    }
    Some(out)
}

struct Parser<'a> {
    tokens: &'a [Tok],
    pos: usize,
}

impl Parser<'_> {
    fn peek(&self) -> Option<&Tok> {
        self.tokens.get(self.pos)
    }

    fn next(&mut self) -> Option<&Tok> {
        let t = self.tokens.get(self.pos)?;
        self.pos += 1;
        Some(t)
    }

    fn parse_add(&mut self) -> Option<f64> {
        let mut left = self.parse_mul()?;
        while let Some(t) = self.peek() {
            match t {
                Tok::Plus => {
                    self.next();
                    left += self.parse_mul()?;
                }
                Tok::Minus => {
                    self.next();
                    left -= self.parse_mul()?;
                }
                _ => break,
            }
        }
        Some(left)
    }

    fn parse_mul(&mut self) -> Option<f64> {
        let mut left = self.parse_pow()?;
        while let Some(t) = self.peek() {
            match t {
                Tok::Star => {
                    self.next();
                    left *= self.parse_pow()?;
                }
                Tok::Slash => {
                    self.next();
                    left /= self.parse_pow()?;
                }
                Tok::Percent => {
                    self.next();
                    left %= self.parse_pow()?;
                }
                _ => break,
            }
        }
        Some(left)
    }

    fn parse_pow(&mut self) -> Option<f64> {
        let base = self.parse_unary()?;
        if self.peek() == Some(&Tok::Caret) {
            self.next();
            let exp = self.parse_pow()?;
            Some(base.powf(exp))
        } else {
            Some(base)
        }
    }

    fn parse_unary(&mut self) -> Option<f64> {
        match self.peek() {
            Some(Tok::Plus) => {
                self.next();
                self.parse_unary()
            }
            Some(Tok::Minus) => {
                self.next();
                Some(-self.parse_unary()?)
            }
            _ => self.parse_primary(),
        }
    }

    fn parse_primary(&mut self) -> Option<f64> {
        match self.next()?.clone() {
            Tok::Num(n) => Some(n),
            Tok::LParen => {
                let v = self.parse_add()?;
                if self.next() != Some(&Tok::RParen) {
                    return None;
                }
                Some(v)
            }
            Tok::Ident(name) => {
                if self.peek() == Some(&Tok::LParen) {
                    self.next();
                    let mut args = Vec::new();
                    if self.peek() != Some(&Tok::RParen) {
                        args.push(self.parse_add()?);
                        while self.peek() == Some(&Tok::Comma) {
                            self.next();
                            args.push(self.parse_add()?);
                        }
                    }
                    if self.next() != Some(&Tok::RParen) {
                        return None;
                    }
                    eval_fn(&name, &args)
                } else {
                    match name.as_str() {
                        "pi" => Some(std::f64::consts::PI),
                        "e" => Some(std::f64::consts::E),
                        "tau" => Some(std::f64::consts::TAU),
                        _ => None,
                    }
                }
            }
            _ => None,
        }
    }
}

fn eval_fn(name: &str, args: &[f64]) -> Option<f64> {
    match (name, args) {
        ("sqrt", [x]) => Some(x.sqrt()),
        ("abs", [x]) => Some(x.abs()),
        ("sin", [x]) => Some(x.sin()),
        ("cos", [x]) => Some(x.cos()),
        ("tan", [x]) => Some(x.tan()),
        ("asin", [x]) => Some(x.asin()),
        ("acos", [x]) => Some(x.acos()),
        ("atan", [x]) => Some(x.atan()),
        ("ln" | "log", [x]) => Some(x.ln()),
        ("log10", [x]) => Some(x.log10()),
        ("log2", [x]) => Some(x.log2()),
        ("exp", [x]) => Some(x.exp()),
        ("floor", [x]) => Some(x.floor()),
        ("ceil", [x]) => Some(x.ceil()),
        ("round", [x]) => Some(x.round()),
        ("pow", [a, b]) => Some(a.powf(*b)),
        ("min", [a, b]) => Some(a.min(*b)),
        ("max", [a, b]) => Some(a.max(*b)),
        _ => None,
    }
}

fn format_number(v: f64) -> String {
    let v = if v == 0.0 { 0.0 } else { v };
    let rounded = format!("{v:.10}");
    if rounded.contains('.') {
        let trimmed = rounded.trim_end_matches('0').trim_end_matches('.');
        if trimmed == "-0" {
            "0".into()
        } else {
            trimmed.into()
        }
    } else {
        rounded
    }
}

fn url_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char);
            }
            b' ' => out.push('+'),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

// ---- Widget helpers ------------------------------------------------------------------------------------------

fn sym(name: &str) -> gtk::Label {
    gtk::Label::builder()
        .label(name)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .xalign(0.5)
        .yalign(0.5)
        .css_classes(["symbol"])
        .build()
}

fn special_badge(icon: &str) -> gtk::Box {
    let b = gtk::Box::builder()
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .css_classes(["row-icon-badge"])
        .build();
    let g = sym(icon);
    g.set_hexpand(true);
    g.set_vexpand(true);
    b.append(&g);
    b
}

fn app_icon_widget(app: &AppEntry) -> gtk::Widget {
    if let Some(icon) = &app.icon {
        let img = gtk::Image::builder()
            .gicon(icon)
            .pixel_size(30)
            .css_classes(["row-app-icon"])
            .build();
        return img.upcast();
    }
    let initial = app
        .name
        .chars()
        .next()
        .unwrap_or('?')
        .to_uppercase()
        .to_string();
    let badge = gtk::Box::builder()
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .css_classes(["row-icon-badge"])
        .build();
    let lbl = gtk::Label::builder()
        .label(&initial)
        .hexpand(true)
        .vexpand(true)
        .css_classes(["row-initial"])
        .build();
    badge.append(&lbl);
    badge.upcast()
}

fn row_text(title: &str, subtitle: &str) -> gtk::Box {
    let col = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(1)
        .valign(gtk::Align::Center)
        .hexpand(true)
        .build();
    col.append(
        &gtk::Label::builder()
            .label(title)
            .xalign(0.0)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["row-title"])
            .build(),
    );
    if !subtitle.is_empty() {
        col.append(
            &gtk::Label::builder()
                .label(subtitle)
                .xalign(0.0)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes(["row-sub"])
                .build(),
        );
    }
    col
}

fn scroll_row_into_view(scroll: &gtk::ScrolledWindow, row: &gtk::Button) {
    let adj = scroll.vadjustment();
    if let Some(pt) = row.compute_point(
        scroll.child().as_ref().unwrap_or(row.upcast_ref()),
        &gtk::graphene::Point::zero(),
    ) {
        let y = pt.y() as f64;
        let h = row.height() as f64;
        let top = adj.value();
        let page = adj.page_size();
        if y < top {
            adj.set_value(y);
        } else if y + h > top + page {
            adj.set_value((y + h - page).max(0.0));
        }
    }
}

fn set_class(widget: &impl IsA<gtk::Widget>, class: &str, on: bool) {
    if on {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn calc_basics() {
        assert_eq!(format_number(eval_expr("2 + 3 * 4").unwrap()), "14");
        assert_eq!(format_number(eval_expr("2^3^2").unwrap()), "512");
        assert_eq!(format_number(eval_expr("sqrt(81) + 1").unwrap()), "10");
        assert_eq!(format_number(eval_expr("(10 - 3) * -2").unwrap()), "-14");
        assert!(eval_expr("unknown(1)").is_none());
    }
}
