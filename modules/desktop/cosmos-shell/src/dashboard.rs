//! Unified Material 3 Expressive Dashboard (`cosmos-shell station` / Mod+S / left-click clock, and
//! `cosmos-shell lab` / Mod+B / right-click clock):
//! - Centered top-anchored overlay with a segmented `System | Homelab` pill switcher in the header.
//! - System tab: live CPU (3-min Cairo area sparkline + per-core bars + temp/clock/load), Memory (sparkline +
//!   RAM/Swap), GPU (when AMD DRM sysfs exists), Power (on laptops), Network (dual Down/Up sparklines + IPv4
//!   addresses including NetBird mesh), and Storage (NVMe temp + `/` and `/boot`).
//! - Homelab tab: scrollable 2-column grid of lab host health cards from `COSMOS_LAB_CMD`, checked on open if
//!   >30s stale and every 60s while open (never while closed).

use std::cell::RefCell;
use std::fs;
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use chrono::{DateTime, Local};
use gtk4_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};
use relm4::gtk::cairo;
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, glib};
use relm4::{Component, ComponentParts, ComponentSender};

use crate::telemetry::{self, HISTORY_CAP, LabHost, LabReport, SystemSnapshot};

const LAB_STALE_SECS: u64 = 30;
const LAB_POLL_SECS: u64 = 60;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DashTab {
    System,
    Homelab,
}

#[derive(Debug)]
pub enum DashboardMsg {
    /// Opens directly to `tab`, switches if open on the other tab, or closes if already on `tab`.
    ToggleTab(DashTab),
    SelectTab(DashTab),
    SwitchTab,
    Close,
    SystemSample(Box<SystemSnapshot>),
    LabCheck,
    LabLoaded(Vec<LabHost>),
    LabPollTick,
    LabPickHost(String),
    LabStepPage(isize),
    ThemeChanged,
}

#[derive(Debug, Clone, Copy)]
struct ChartPalette {
    primary: (f64, f64, f64),
    tertiary: (f64, f64, f64),
    error: (f64, f64, f64),
    track: (f64, f64, f64),
    guide: (f64, f64, f64),
}

impl ChartPalette {
    fn load() -> Self {
        let mut pal = ChartPalette {
            primary: (0.816, 0.737, 1.0),
            tertiary: (0.937, 0.722, 0.784),
            error: (0.949, 0.722, 0.710),
            track: (0.212, 0.204, 0.231),
            guide: (0.576, 0.561, 0.600),
        };
        let path = glib::user_state_dir().join("theme/palette.json");
        let Ok(text) = fs::read_to_string(path) else {
            return pal;
        };
        let Ok(val) = serde_json::from_str::<serde_json::Value>(&text) else {
            return pal;
        };
        let role = |name: &str| {
            val["colors"][name]["dark"]["color"]
                .as_str()
                .and_then(parse_hex)
        };
        if let Some(c) = role("primary") {
            pal.primary = c;
        }
        if let Some(c) = role("tertiary") {
            pal.tertiary = c;
        }
        if let Some(c) = role("error") {
            pal.error = c;
        }
        if let Some(c) = role("surface_container_highest") {
            pal.track = c;
        }
        if let Some(c) = role("outline_variant") {
            pal.guide = c;
        }
        pal
    }
}

#[derive(Default)]
struct SharedChartState {
    cpu_hist: Vec<f64>,
    cores: Vec<f64>,
    mem_hist: Vec<f64>,
    gpu_hist: Vec<f64>,
    rx_hist: Vec<f64>,
    tx_hist: Vec<f64>,
    palette: Option<ChartPalette>,
}

pub struct Dashboard {
    open: bool,
    tab: DashTab,
    lab_cmd: Option<String>,
    active_flag: Arc<AtomicBool>,
    system: SystemSnapshot,
    row1_layout: (bool, bool),
    lab_hosts: Vec<LabHost>,
    /// Up to 2 hostnames currently displayed side-by-side on the Homelab tab.
    lab_selected: Vec<String>,
    lab_checking: bool,
    lab_checked_at: Option<Instant>,
    lab_checked_wall: Option<DateTime<Local>>,
    lab_timer: Option<glib::SourceId>,
    charts: Rc<RefCell<SharedChartState>>,
}

pub struct DashboardWidgets {
    card: gtk::Box,
    title: gtk::Label,
    subtitle: gtk::Label,
    lab_refresh_btn: gtk::Button,
    seg_box: gtk::Box,
    seg_sys: gtk::Button,
    seg_lab: gtk::Button,
    stack: gtk::Stack,
    // System tab widgets (updated in place on 2s ticks)
    sys_grid: gtk::Grid,
    cpu_pill: gtk::Label,
    cpu_spark: gtk::DrawingArea,
    core_bars: gtk::DrawingArea,
    cpu_temp: gtk::Label,
    cpu_clock: gtk::Label,
    cpu_load: gtk::Label,
    mem_pill: gtk::Label,
    mem_spark: gtk::DrawingArea,
    mem_bar: gtk::ProgressBar,
    mem_ram: gtk::Label,
    mem_swap: gtk::Label,
    gpu_card: gtk::Box,
    gpu_pill: gtk::Label,
    gpu_spark: gtk::DrawingArea,
    gpu_bar: gtk::ProgressBar,
    gpu_vram: gtk::Label,
    gpu_temp: gtk::Label,
    pwr_card: gtk::Box,
    pwr_pill: gtk::Label,
    pwr_bar: gtk::ProgressBar,
    pwr_state: gtk::Label,
    pwr_draw: gtk::Label,
    pwr_rem_key: gtk::Label,
    pwr_rem_val: gtk::Label,
    net_pill: gtk::Label,
    net_spark: gtk::DrawingArea,
    net_down: gtk::Label,
    net_up: gtk::Label,
    net_addrs: gtk::Box,
    dsk_pill: gtk::Label,
    dsk_list: gtk::Box,
    // Homelab tab widgets
    lab_bar: gtk::Box,
    lab_chips: gtk::Box,
    lab_page_label: gtk::Label,
    lab_empty: gtk::Label,
    lab_grid: gtk::Grid,
}

impl Component for Dashboard {
    type CommandOutput = ();
    type Input = DashboardMsg;
    type Output = ();
    type Init = ();
    type Root = gtk::Window;
    type Widgets = DashboardWidgets;

    fn init_root() -> Self::Root {
        gtk::Window::builder().css_classes(["cosmos-dash"]).build()
    }

    fn init(_: (), window: Self::Root, sender: ComponentSender<Self>) -> ComponentParts<Self> {
        window.init_layer_shell();
        window.set_namespace(Some("cosmos-dash"));
        window.set_layer(Layer::Overlay);
        for edge in [Edge::Top, Edge::Bottom, Edge::Left, Edge::Right] {
            window.set_anchor(edge, true);
        }
        window.set_exclusive_zone(-1);
        window.set_keyboard_mode(KeyboardMode::Exclusive);

        let lab_cmd = telemetry::lab_command_path();
        let active_flag = Arc::new(AtomicBool::new(false));
        telemetry::follow_system(active_flag.clone(), sender.input_sender().clone(), |snap| {
            DashboardMsg::SystemSample(Box::new(snap))
        });

        let charts = Rc::new(RefCell::new(SharedChartState {
            palette: Some(ChartPalette::load()),
            ..Default::default()
        }));

        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(14)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Start)
            .margin_top(58)
            .width_request(940)
            .css_classes(["dash-card"])
            .build();

        // ---- Header ----
        let header = gtk::Box::builder()
            .spacing(12)
            .valign(gtk::Align::Center)
            .build();
        let title_col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();
        let title = gtk::Label::builder()
            .label("Command Station")
            .xalign(0.0)
            .css_classes(["dash-title"])
            .build();
        let subtitle = gtk::Label::builder()
            .xalign(0.0)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["dash-sub"])
            .build();
        title_col.append(&title);
        title_col.append(&subtitle);

        let lab_refresh_btn = icon_btn("refresh", &["dash-icon-btn"]);
        lab_refresh_btn.set_tooltip_text(Some("Refresh homelab health (R)"));
        lab_refresh_btn.set_visible(false);
        let s = sender.clone();
        lab_refresh_btn.connect_clicked(move |_| s.input(DashboardMsg::LabCheck));

        // Segmented pill switcher: System | Homelab.
        let seg_box = gtk::Box::builder()
            .spacing(4)
            .valign(gtk::Align::Center)
            .css_classes(["dash-seg"])
            .visible(lab_cmd.is_some())
            .build();
        let seg_sys = seg_button("monitoring", "System");
        let s = sender.clone();
        seg_sys.connect_clicked(move |_| s.input(DashboardMsg::SelectTab(DashTab::System)));
        let seg_lab = seg_button("dns", "Homelab");
        let s = sender.clone();
        seg_lab.connect_clicked(move |_| s.input(DashboardMsg::SelectTab(DashTab::Homelab)));
        seg_box.append(&seg_sys);
        seg_box.append(&seg_lab);

        header.append(&title_col);
        header.append(&lab_refresh_btn);
        header.append(&seg_box);
        card.append(&header);

        // ---- Stack ----
        let stack = gtk::Stack::builder()
            .transition_type(gtk::StackTransitionType::Crossfade)
            .transition_duration(180)
            .vhomogeneous(false)
            .build();

        // ==== Tab 1: System ====
        let sys_grid = gtk::Grid::builder()
            .row_spacing(12)
            .column_spacing(12)
            .column_homogeneous(true)
            .build();

        // CPU card
        let (cpu_card, cpu_pill) = metric_card("memory", "CPU", "0%");
        let cpu_spark = make_sparkline(charts.clone(), SparkKind::Cpu, 54);
        let core_bars = make_core_bars(charts.clone(), 34);
        let cpu_stats = gtk::Box::builder().spacing(12).homogeneous(true).build();
        let (b_temp, cpu_temp) = stat_cell("Temp", "--");
        let (b_clk, cpu_clock) = stat_cell("Clock", "--");
        let (b_load, cpu_load) = stat_cell("Load", "--");
        cpu_stats.append(&b_temp);
        cpu_stats.append(&b_clk);
        cpu_stats.append(&b_load);
        cpu_card.append(&cpu_spark);
        cpu_card.append(&core_bars);
        cpu_card.append(&cpu_stats);

        // Memory card
        let (mem_card, mem_pill) = metric_card("memory_alt", "Memory", "0%");
        let mem_spark = make_sparkline(charts.clone(), SparkKind::Mem, 54);
        let mem_bar = gtk::ProgressBar::builder()
            .css_classes(["dash-bar"])
            .build();
        let mem_stats = gtk::Box::builder().spacing(12).homogeneous(true).build();
        let (b_ram, mem_ram) = stat_cell("RAM", "--");
        let (b_swap, mem_swap) = stat_cell("Swap", "None");
        mem_stats.append(&b_ram);
        mem_stats.append(&b_swap);
        mem_card.append(&mem_spark);
        mem_card.append(&mem_bar);
        mem_card.append(&mem_stats);

        // GPU card (hidden if no sysfs GPU telemetry)
        let (gpu_card, gpu_pill) = metric_card("developer_board", "GPU", "0%");
        gpu_card.set_visible(false);
        let gpu_spark = make_sparkline(charts.clone(), SparkKind::Gpu, 54);
        let gpu_bar = gtk::ProgressBar::builder()
            .css_classes(["dash-bar"])
            .build();
        let gpu_stats = gtk::Box::builder().spacing(12).homogeneous(true).build();
        let (b_vram, gpu_vram) = stat_cell("VRAM", "--");
        let (b_gtemp, gpu_temp) = stat_cell("Temp", "--");
        gpu_stats.append(&b_vram);
        gpu_stats.append(&b_gtemp);
        gpu_card.append(&gpu_spark);
        gpu_card.append(&gpu_bar);
        gpu_card.append(&gpu_stats);

        // Power card (hidden on desktops without a battery)
        let (pwr_card, pwr_pill) = metric_card("battery_charging_full", "Power", "--");
        pwr_card.set_visible(false);
        let pwr_bar = gtk::ProgressBar::builder()
            .css_classes(["dash-bar"])
            .build();
        let pwr_stats = gtk::Box::builder().spacing(12).homogeneous(true).build();
        let (b_pstate, pwr_state) = stat_cell("State", "--");
        let (b_pdraw, pwr_draw) = stat_cell("Draw", "--");
        let (b_prem, pwr_rem_key, pwr_rem_val) = stat_cell_with_key("Remaining", "--");
        pwr_stats.append(&b_pstate);
        pwr_stats.append(&b_pdraw);
        pwr_stats.append(&b_prem);
        pwr_card.append(&pwr_bar);
        pwr_card.append(&pwr_stats);

        // Network card
        let (net_card, net_pill) = metric_card("lan", "Network", "--");
        let net_spark = make_sparkline(charts.clone(), SparkKind::Net, 54);
        let net_stats = gtk::Box::builder().spacing(12).homogeneous(true).build();
        let (b_down, net_down) = stat_cell("Down", "0 B/s");
        let (b_up, net_up) = stat_cell("Up", "0 B/s");
        net_up.add_css_class("accent-tertiary");
        net_stats.append(&b_down);
        net_stats.append(&b_up);
        let net_addrs = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(4)
            .build();
        net_card.append(&net_spark);
        net_card.append(&net_stats);
        net_card.append(&net_addrs);

        // Storage card
        let (dsk_card, dsk_pill) = metric_card("hard_drive", "Storage", "");
        dsk_pill.set_visible(false);
        let dsk_list = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .build();
        dsk_card.append(&dsk_list);

        sys_grid.attach(&cpu_card, 0, 0, 1, 1);
        sys_grid.attach(&mem_card, 1, 0, 1, 1);
        sys_grid.attach(&gpu_card, 0, 1, 1, 1);
        sys_grid.attach(&pwr_card, 1, 1, 1, 1);
        sys_grid.attach(&net_card, 0, 2, 1, 1);
        sys_grid.attach(&dsk_card, 1, 2, 1, 1);

        let sys_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .max_content_height(660)
            .child(&sys_grid)
            .build();
        stack.add_named(&sys_scroll, Some("system"));

        // ==== Tab 2: Homelab ====
        let lab_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(12)
            .width_request(896)
            .build();

        // Host switcher strip (shown when >2 servers exist): clickable server pills with live health dots
        // on the left, plus ‹ / › pair-paging controls on the right so at most 2 hosts are shown at once.
        let lab_bar = gtk::Box::builder()
            .spacing(10)
            .valign(gtk::Align::Center)
            .visible(false)
            .css_classes(["lab-bar"])
            .build();
        let lab_chips = gtk::Box::builder()
            .spacing(6)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();
        let lab_pager = gtk::Box::builder()
            .spacing(4)
            .valign(gtk::Align::Center)
            .css_classes(["lab-pager"])
            .build();
        let prev_page = icon_btn("chevron_left", &["lab-page-btn"]);
        prev_page.set_tooltip_text(Some("Previous pair (←)"));
        let s = sender.clone();
        prev_page.connect_clicked(move |_| s.input(DashboardMsg::LabStepPage(-1)));
        let lab_page_label = gtk::Label::builder()
            .css_classes(["lab-page-label"])
            .build();
        let next_page = icon_btn("chevron_right", &["lab-page-btn"]);
        next_page.set_tooltip_text(Some("Next pair (→)"));
        let s = sender.clone();
        next_page.connect_clicked(move |_| s.input(DashboardMsg::LabStepPage(1)));
        lab_pager.append(&prev_page);
        lab_pager.append(&lab_page_label);
        lab_pager.append(&next_page);
        lab_bar.append(&lab_chips);
        lab_bar.append(&lab_pager);

        let lab_empty = gtk::Label::builder()
            .label("Checking homelab…")
            .halign(gtk::Align::Center)
            .margin_top(28)
            .margin_bottom(28)
            .css_classes(["dash-empty"])
            .build();
        let lab_grid = gtk::Grid::builder()
            .row_spacing(12)
            .column_spacing(12)
            .column_homogeneous(true)
            .visible(false)
            .build();
        lab_box.append(&lab_bar);
        lab_box.append(&lab_empty);
        lab_box.append(&lab_grid);

        let lab_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .max_content_height(660)
            .child(&lab_box)
            .build();
        stack.add_named(&lab_scroll, Some("homelab"));

        card.append(&stack);
        window.set_child(Some(&card));

        // Click outside closes without interfering with buttons inside the card.
        let s = sender.clone();
        crate::on_click_outside(&window, &card, move || s.input(DashboardMsg::Close));

        // Keyboard shortcuts while open: Esc closes, Tab/1/2 switches tabs, R refreshes Homelab.
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let s = sender.clone();
        let has_lab = lab_cmd.is_some();
        keys.connect_key_pressed(move |_, key, _, _| {
            match key {
                gdk::Key::Escape => s.input(DashboardMsg::Close),
                gdk::Key::r | gdk::Key::R if has_lab => s.input(DashboardMsg::LabCheck),
                gdk::Key::_1 => s.input(DashboardMsg::SelectTab(DashTab::System)),
                gdk::Key::_2 if has_lab => s.input(DashboardMsg::SelectTab(DashTab::Homelab)),
                gdk::Key::Tab if has_lab => s.input(DashboardMsg::SwitchTab),
                gdk::Key::Left if has_lab => s.input(DashboardMsg::LabStepPage(-1)),
                gdk::Key::Right if has_lab => s.input(DashboardMsg::LabStepPage(1)),
                _ => return glib::Propagation::Proceed,
            }
            glib::Propagation::Stop
        });
        window.add_controller(keys);

        let model = Dashboard {
            open: false,
            tab: DashTab::System,
            lab_cmd,
            active_flag,
            system: SystemSnapshot::default(),
            row1_layout: (true, true),
            lab_hosts: Vec::new(),
            lab_selected: Vec::new(),
            lab_checking: false,
            lab_checked_at: None,
            lab_checked_wall: None,
            lab_timer: None,
            charts,
        };
        let widgets = DashboardWidgets {
            card,
            title,
            subtitle,
            lab_refresh_btn,
            seg_box,
            seg_sys,
            seg_lab,
            stack,
            sys_grid,
            cpu_pill,
            cpu_spark,
            core_bars,
            cpu_temp,
            cpu_clock,
            cpu_load,
            mem_pill,
            mem_spark,
            mem_bar,
            mem_ram,
            mem_swap,
            gpu_card,
            gpu_pill,
            gpu_spark,
            gpu_bar,
            gpu_vram,
            gpu_temp,
            pwr_card,
            pwr_pill,
            pwr_bar,
            pwr_state,
            pwr_draw,
            pwr_rem_key,
            pwr_rem_val,
            net_pill,
            net_spark,
            net_down,
            net_up,
            net_addrs,
            dsk_pill,
            dsk_list,
            lab_bar,
            lab_chips,
            lab_page_label,
            lab_empty,
            lab_grid,
        };
        ComponentParts { model, widgets }
    }

    fn update_with_view(
        &mut self,
        w: &mut DashboardWidgets,
        msg: DashboardMsg,
        sender: ComponentSender<Self>,
        window: &Self::Root,
    ) {
        match msg {
            DashboardMsg::ToggleTab(tab) => {
                if tab == DashTab::Homelab && self.lab_cmd.is_none() {
                    return;
                }
                if self.open && self.tab == tab {
                    self.close(window, w);
                } else {
                    self.open = true;
                    self.tab = tab;
                    self.active_flag
                        .store(tab == DashTab::System, Ordering::Relaxed);
                    self.sync_window(window, w);
                    self.render_header(w);
                    self.render_system(w);
                    if tab == DashTab::Homelab {
                        self.maybe_check_lab(&sender, false);
                        self.render_lab(w, &sender);
                    }
                    self.sync_lab_timer(&sender);
                }
            }
            DashboardMsg::SelectTab(tab) => {
                self.switch_to(tab, w, &sender);
            }
            DashboardMsg::SwitchTab => {
                let next = match self.tab {
                    DashTab::System => DashTab::Homelab,
                    DashTab::Homelab => DashTab::System,
                };
                self.switch_to(next, w, &sender);
            }
            DashboardMsg::Close => self.close(window, w),
            DashboardMsg::SystemSample(snap) => {
                let snap = *snap;
                {
                    let mut c = self.charts.borrow_mut();
                    c.cpu_hist = snap.cpu_history.clone();
                    c.cores = snap.cores.clone();
                    c.mem_hist = snap.mem_history.clone();
                    c.gpu_hist = snap.gpu_history.clone();
                    c.rx_hist = snap.rx_history.clone();
                    c.tx_hist = snap.tx_history.clone();
                }
                self.system = snap;
                if self.open && self.tab == DashTab::System {
                    self.render_header(w);
                    self.render_system(w);
                }
            }
            DashboardMsg::LabCheck => {
                self.maybe_check_lab(&sender, true);
                if self.open && self.tab == DashTab::Homelab {
                    self.render_header(w);
                    self.render_lab(w, &sender);
                }
            }
            DashboardMsg::LabLoaded(hosts) => {
                self.lab_checking = false;
                self.lab_hosts = hosts;
                self.ensure_lab_selection();
                self.lab_checked_at = Some(Instant::now());
                self.lab_checked_wall = Some(Local::now());
                if self.open && self.tab == DashTab::Homelab {
                    self.render_header(w);
                    self.render_lab(w, &sender);
                }
            }
            DashboardMsg::LabPollTick => {
                if self.open && self.tab == DashTab::Homelab {
                    self.maybe_check_lab(&sender, true);
                    self.render_header(w);
                }
            }
            DashboardMsg::LabPickHost(name) => {
                if self.lab_hosts.len() <= 2 {
                    return;
                }
                if !self.lab_selected.contains(&name) {
                    if self.lab_selected.len() >= 2 {
                        self.lab_selected.remove(0);
                    }
                    self.lab_selected.push(name);
                    if self.open && self.tab == DashTab::Homelab {
                        self.render_lab(w, &sender);
                    }
                }
            }
            DashboardMsg::LabStepPage(delta) => {
                if !self.open || self.tab != DashTab::Homelab || self.lab_hosts.len() <= 2 {
                    return;
                }
                let n = self.lab_hosts.len();
                let pages = n.div_ceil(2);
                let cur_first = self
                    .lab_selected
                    .first()
                    .and_then(|name| self.lab_hosts.iter().position(|h| &h.host == name))
                    .unwrap_or(0);
                let cur_page = cur_first / 2;
                let next_page = (cur_page as isize + delta).rem_euclid(pages as isize) as usize;
                let start = next_page * 2;
                self.lab_selected = self
                    .lab_hosts
                    .iter()
                    .skip(start)
                    .take(2)
                    .map(|h| h.host.clone())
                    .collect();
                // If the final page has only 1 host (odd server count), pair it with the previous host.
                if self.lab_selected.len() == 1 && n >= 2 {
                    self.lab_selected
                        .insert(0, self.lab_hosts[n - 2].host.clone());
                }
                self.render_lab(w, &sender);
            }
            DashboardMsg::ThemeChanged => {
                self.charts.borrow_mut().palette = Some(ChartPalette::load());
                if self.open && self.tab == DashTab::System {
                    w.cpu_spark.queue_draw();
                    w.core_bars.queue_draw();
                    w.mem_spark.queue_draw();
                    w.gpu_spark.queue_draw();
                    w.net_spark.queue_draw();
                }
            }
        }
    }
}

impl Dashboard {
    fn switch_to(&mut self, tab: DashTab, w: &DashboardWidgets, sender: &ComponentSender<Self>) {
        if tab == DashTab::Homelab && self.lab_cmd.is_none() {
            return;
        }
        if self.tab != tab {
            self.tab = tab;
            self.active_flag
                .store(self.open && tab == DashTab::System, Ordering::Relaxed);
            self.render_header(w);
            if tab == DashTab::System {
                self.render_system(w);
            } else {
                self.maybe_check_lab(sender, false);
                self.render_lab(w, sender);
            }
            self.sync_lab_timer(sender);
        }
    }

    fn close(&mut self, window: &gtk::Window, w: &DashboardWidgets) {
        self.open = false;
        self.active_flag.store(false, Ordering::Relaxed);
        self.stop_lab_timer();
        self.sync_window(window, w);
    }

    fn sync_window(&self, window: &gtk::Window, w: &DashboardWidgets) {
        if window.is_visible() != self.open {
            window.set_visible(self.open);
            set_class(&w.card, "shown", self.open);
        }
    }

    fn sync_lab_timer(&mut self, sender: &ComponentSender<Self>) {
        let want = self.open && self.tab == DashTab::Homelab && self.lab_cmd.is_some();
        if want && self.lab_timer.is_none() {
            let tx = sender.input_sender().clone();
            self.lab_timer = Some(glib::timeout_add_local(
                Duration::from_secs(LAB_POLL_SECS),
                move || {
                    tx.emit(DashboardMsg::LabPollTick);
                    glib::ControlFlow::Continue
                },
            ));
        } else if !want {
            self.stop_lab_timer();
        }
    }

    fn stop_lab_timer(&mut self) {
        if let Some(id) = self.lab_timer.take() {
            id.remove();
        }
    }

    fn maybe_check_lab(&mut self, sender: &ComponentSender<Self>, force: bool) {
        let Some(cmd) = self.lab_cmd.clone() else {
            return;
        };
        if self.lab_checking {
            return;
        }
        let stale = self
            .lab_checked_at
            .is_none_or(|t| t.elapsed() >= Duration::from_secs(LAB_STALE_SECS));
        if !force && !stale {
            return;
        }
        self.lab_checking = true;
        let tx = sender.input_sender().clone();
        thread::spawn(move || {
            let hosts = telemetry::run_lab_check(&cmd);
            tx.emit(DashboardMsg::LabLoaded(hosts));
        });
    }

    fn render_header(&self, w: &DashboardWidgets) {
        w.seg_box.set_visible(self.lab_cmd.is_some());
        set_class(&w.seg_sys, "active", self.tab == DashTab::System);
        set_class(&w.seg_lab, "active", self.tab == DashTab::Homelab);
        w.stack.set_visible_child_name(match self.tab {
            DashTab::System => "system",
            DashTab::Homelab => "homelab",
        });
        w.lab_refresh_btn
            .set_visible(self.tab == DashTab::Homelab && self.lab_cmd.is_some());
        w.lab_refresh_btn.set_sensitive(!self.lab_checking);

        match self.tab {
            DashTab::System => {
                let host = if self.system.info.hostname.is_empty() {
                    "Command Station".to_owned()
                } else {
                    capitalize(&self.system.info.hostname)
                };
                w.title.set_label(&host);

                let mut parts = Vec::new();
                if self.system.uptime_secs > 0.0 {
                    parts.push(format!("Up {}", format_uptime(self.system.uptime_secs)));
                }
                if !self.system.info.nixos.is_empty() {
                    let short: String = self
                        .system
                        .info
                        .nixos
                        .split('.')
                        .take(2)
                        .collect::<Vec<_>>()
                        .join(".");
                    parts.push(format!("NixOS {short}"));
                }
                if !self.system.info.kernel.is_empty() {
                    parts.push(format!("Linux {}", self.system.info.kernel));
                }
                if !self.system.info.revision.is_empty() {
                    let rev = &self.system.info.revision;
                    let short = rev.get(..7).unwrap_or(rev);
                    let star = if rev.ends_with("-dirty") { "*" } else { "" };
                    parts.push(format!("rev {short}{star}"));
                }
                w.subtitle.set_label(&parts.join("  ·  "));
            }
            DashTab::Homelab => {
                w.title.set_label("Homelab");
                let total = self.lab_hosts.len();
                let ok = self
                    .lab_hosts
                    .iter()
                    .filter(|h| h.report.as_ref().is_some_and(|r| r.status == "ok"))
                    .count();
                let mut parts = Vec::new();
                if total > 0 {
                    if ok == total {
                        parts.push(format!("{ok}/{total} healthy"));
                    } else {
                        parts.push(format!("{ok}/{total} OK · {} need a look", total - ok));
                    }
                }
                if self.lab_checking {
                    parts.push("Checking…".into());
                } else if let Some(at) = self.lab_checked_wall {
                    parts.push(format!("Checked {}", at.format("%H:%M")));
                }
                w.subtitle.set_label(&parts.join("  ·  "));
            }
        }
    }

    fn render_system(&mut self, w: &DashboardWidgets) {
        let s = &self.system;

        // CPU
        let cpu_pct = (s.cpu * 100.0).round() as u32;
        w.cpu_pill.set_label(&format!("{cpu_pct}%"));
        set_tone(
            &w.cpu_pill,
            if s.cpu >= 0.85 {
                Tone::Error
            } else {
                Tone::Neutral
            },
        );
        w.cpu_spark.queue_draw();
        w.core_bars.queue_draw();
        w.cpu_temp.set_label(&format_temp(s.cpu_temp_c));
        set_heat(&w.cpu_temp, s.cpu_temp_c, 75.0, 90.0);
        w.cpu_clock.set_label(&if s.freq_ghz > 0.0 {
            format!("{:.2} GHz", s.freq_ghz)
        } else {
            "--".into()
        });
        w.cpu_load
            .set_label(if s.load.is_empty() { "--" } else { &s.load });

        // Memory
        let mem_frac = if s.mem_total > 0 {
            (s.mem_used as f64 / s.mem_total as f64).clamp(0.0, 1.0)
        } else {
            0.0
        };
        w.mem_pill
            .set_label(&format!("{}%", (mem_frac * 100.0).round() as u32));
        set_tone(
            &w.mem_pill,
            if mem_frac >= 0.90 {
                Tone::Error
            } else {
                Tone::Neutral
            },
        );
        w.mem_spark.queue_draw();
        w.mem_bar.set_fraction(mem_frac);
        set_bar_tone(&w.mem_bar, mem_frac, 0.80, 0.90);
        w.mem_ram.set_label(&format!(
            "{} / {}",
            format_iec(s.mem_used),
            format_iec(s.mem_total)
        ));
        if s.swap_total > 0 {
            let swap_frac = s.swap_used as f64 / s.swap_total as f64;
            w.mem_swap.set_label(&format!(
                "{} / {}",
                format_iec(s.swap_used),
                format_iec(s.swap_total)
            ));
            set_tone(
                &w.mem_swap,
                if swap_frac >= 0.5 {
                    Tone::Warn
                } else {
                    Tone::Neutral
                },
            );
        } else {
            w.mem_swap.set_label("None");
            set_tone(&w.mem_swap, Tone::Neutral);
        }

        // GPU
        if let Some(g) = &s.gpu {
            w.gpu_card.set_visible(true);
            w.gpu_pill
                .set_label(&format!("{}%", (g.busy * 100.0).round() as u32));
            w.gpu_spark.queue_draw();
            let vf = if g.vram_total > 0 {
                (g.vram_used as f64 / g.vram_total as f64).clamp(0.0, 1.0)
            } else {
                0.0
            };
            w.gpu_bar.set_fraction(vf);
            w.gpu_vram.set_label(&format!(
                "{} / {}",
                format_iec(g.vram_used),
                format_iec(g.vram_total)
            ));
            w.gpu_temp.set_label(&format_temp(g.temp_c));
            set_heat(&w.gpu_temp, g.temp_c, 80.0, 95.0);
        } else {
            w.gpu_card.set_visible(false);
        }

        // Power
        if let Some(b) = &s.battery {
            w.pwr_card.set_visible(true);
            w.pwr_pill.set_label(&format!("{}%", b.percent));
            let tone = if b.status == "Charging" || b.status == "Full" {
                Tone::Good
            } else if b.percent <= 10 {
                Tone::Error
            } else if b.percent <= 25 {
                Tone::Warn
            } else {
                Tone::Neutral
            };
            set_tone(&w.pwr_pill, tone);
            w.pwr_bar.set_fraction(b.percent as f64 / 100.0);
            set_class(
                &w.pwr_bar,
                "good",
                b.status == "Charging" || b.status == "Full",
            );
            set_class(
                &w.pwr_bar,
                "warn",
                b.status != "Charging" && b.percent <= 25 && b.percent > 10,
            );
            set_class(
                &w.pwr_bar,
                "critical",
                b.status != "Charging" && b.percent <= 10,
            );
            w.pwr_state.set_label(&b.status);
            w.pwr_draw.set_label(&format!("{:.1} W", b.watts));
            w.pwr_rem_key.set_label(if b.status == "Charging" {
                "To full"
            } else {
                "Remaining"
            });
            w.pwr_rem_val.set_label(&match b.hours_left {
                Some(h) => format_hours(h),
                None => "--".into(),
            });
        } else {
            w.pwr_card.set_visible(false);
        }

        let has_gpu = s.gpu.is_some();
        let has_pwr = s.battery.is_some();
        if self.row1_layout != (has_gpu, has_pwr) {
            self.row1_layout = (has_gpu, has_pwr);
            if w.gpu_card.parent().is_some() {
                w.sys_grid.remove(&w.gpu_card);
            }
            if w.pwr_card.parent().is_some() {
                w.sys_grid.remove(&w.pwr_card);
            }
            match (has_gpu, has_pwr) {
                (true, true) => {
                    w.sys_grid.attach(&w.gpu_card, 0, 1, 1, 1);
                    w.sys_grid.attach(&w.pwr_card, 1, 1, 1, 1);
                }
                (true, false) => {
                    w.sys_grid.attach(&w.gpu_card, 0, 1, 2, 1);
                }
                (false, true) => {
                    w.sys_grid.attach(&w.pwr_card, 0, 1, 2, 1);
                }
                (false, false) => {}
            }
        }

        // Network
        if s.net_device.is_empty() {
            w.net_pill.set_label("No route");
            set_tone(&w.net_pill, Tone::Error);
        } else {
            w.net_pill.set_label(&s.net_device);
            set_tone(&w.net_pill, Tone::Neutral);
        }
        w.net_spark.queue_draw();
        w.net_down.set_label(&format_rate(s.rx_rate));
        w.net_up.set_label(&format_rate(s.tx_rate));

        while let Some(c) = w.net_addrs.first_child() {
            w.net_addrs.remove(&c);
        }
        for (iface, ip) in &s.addresses {
            let row = gtk::Box::builder().spacing(8).build();
            let label = if iface.starts_with("nb-") || iface.starts_with("wt") {
                format!("Mesh ({iface})")
            } else {
                iface.clone()
            };
            row.append(
                &gtk::Label::builder()
                    .label(&label)
                    .xalign(0.0)
                    .hexpand(true)
                    .css_classes(["dash-kv-k"])
                    .build(),
            );
            row.append(
                &gtk::Label::builder()
                    .label(ip)
                    .css_classes(["dash-kv-v", "mono"])
                    .build(),
            );
            w.net_addrs.append(&row);
        }

        // Storage
        if let Some(t) = s.nvme_temp_c {
            w.dsk_pill.set_visible(true);
            w.dsk_pill.set_label(&format!("NVMe {:.0}°C", t));
            set_heat(&w.dsk_pill, Some(t), 60.0, 70.0);
        } else {
            w.dsk_pill.set_visible(false);
        }
        while let Some(c) = w.dsk_list.first_child() {
            w.dsk_list.remove(&c);
        }
        for d in &s.disks {
            let frac = if d.size > 0 {
                (d.used as f64 / d.size as f64).clamp(0.0, 1.0)
            } else {
                0.0
            };
            let item = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(4)
                .build();
            let top = gtk::Box::builder().spacing(8).build();
            top.append(
                &gtk::Label::builder()
                    .label(&d.mount)
                    .xalign(0.0)
                    .hexpand(true)
                    .css_classes(["dash-kv-k", "mono"])
                    .build(),
            );
            let val = gtk::Label::builder()
                .label(format!("{} / {}", format_iec(d.used), format_iec(d.size)))
                .css_classes(["dash-kv-v"])
                .build();
            set_tone(
                &val,
                if frac >= 0.95 {
                    Tone::Error
                } else if frac >= 0.85 {
                    Tone::Warn
                } else {
                    Tone::Neutral
                },
            );
            top.append(&val);
            let bar = gtk::ProgressBar::builder()
                .fraction(frac)
                .css_classes(["dash-bar"])
                .build();
            set_bar_tone(&bar, frac, 0.85, 0.95);
            item.append(&top);
            item.append(&bar);
            w.dsk_list.append(&item);
        }
    }

    fn ensure_lab_selection(&mut self) {
        self.lab_selected
            .retain(|name| self.lab_hosts.iter().any(|h| &h.host == name));
        for h in &self.lab_hosts {
            if self.lab_selected.len() >= 2 {
                break;
            }
            if !self.lab_selected.contains(&h.host) {
                self.lab_selected.push(h.host.clone());
            }
        }
    }

    fn render_lab(&self, w: &DashboardWidgets, sender: &ComponentSender<Self>) {
        while let Some(c) = w.lab_grid.first_child() {
            w.lab_grid.remove(&c);
        }
        while let Some(c) = w.lab_chips.first_child() {
            w.lab_chips.remove(&c);
        }
        if self.lab_hosts.is_empty() {
            w.lab_bar.set_visible(false);
            w.lab_empty.set_label(if self.lab_checking {
                "Asking the homelab…"
            } else {
                "No report yet · press R to check"
            });
            w.lab_empty.set_visible(true);
            w.lab_grid.set_visible(false);
            return;
        }
        w.lab_empty.set_visible(false);
        w.lab_grid.set_visible(true);

        let show_switcher = self.lab_hosts.len() > 2;
        w.lab_bar.set_visible(show_switcher);
        if show_switcher {
            for host in &self.lab_hosts {
                let selected = self.lab_selected.contains(&host.host);
                let btn = gtk::Button::builder()
                    .css_classes(["lab-host-chip"])
                    .focusable(false)
                    .build();
                if selected {
                    btn.add_css_class("active");
                }
                let inner = gtk::Box::builder()
                    .spacing(7)
                    .valign(gtk::Align::Center)
                    .build();
                let dot = gtk::Box::builder()
                    .width_request(8)
                    .height_request(8)
                    .valign(gtk::Align::Center)
                    .css_classes(["lab-dot"])
                    .build();
                let tone = match &host.report {
                    None => Tone::Error,
                    Some(r) if r.status == "ok" => Tone::Good,
                    Some(_) => Tone::Warn,
                };
                set_tone(&dot, tone);
                inner.append(&dot);
                inner.append(&gtk::Label::new(Some(&capitalize(&host.host))));
                btn.set_child(Some(&inner));
                let s = sender.clone();
                let name = host.host.clone();
                btn.connect_clicked(move |_| s.input(DashboardMsg::LabPickHost(name.clone())));
                w.lab_chips.append(&btn);
            }

            let pages = self.lab_hosts.len().div_ceil(2);
            let cur_page = self
                .lab_selected
                .first()
                .and_then(|name| self.lab_hosts.iter().position(|h| &h.host == name))
                .map(|i| i / 2 + 1)
                .unwrap_or(1);
            w.lab_page_label.set_label(&format!("{cur_page} / {pages}"));
        }

        // Render only the selected pair (at most 2 hosts side-by-side) in their natural host order.
        let visible_hosts: Vec<&LabHost> = if show_switcher {
            self.lab_hosts
                .iter()
                .filter(|h| self.lab_selected.contains(&h.host))
                .take(2)
                .collect()
        } else {
            self.lab_hosts.iter().collect()
        };

        let cols = if visible_hosts.len() > 1 { 2 } else { 1 };
        for (i, host) in visible_hosts.into_iter().enumerate() {
            let card = build_lab_host_card(host);
            let col = (i % cols) as i32;
            let row = (i / cols) as i32;
            w.lab_grid.attach(&card, col, row, 1, 1);
        }
    }
}

fn build_lab_host_card(entry: &LabHost) -> gtk::Box {
    let card = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(10)
        .valign(gtk::Align::Start)
        .css_classes(["dash-section", "lab-host-card"])
        .build();

    let (health_label, tone) = match &entry.report {
        None => ("Down", Tone::Error),
        Some(r) if r.status == "ok" => ("OK", Tone::Good),
        Some(_) => ("Attention", Tone::Warn),
    };

    let head = gtk::Box::builder()
        .spacing(8)
        .valign(gtk::Align::Center)
        .build();
    head.append(
        &gtk::Label::builder()
            .label(capitalize(&entry.host))
            .xalign(0.0)
            .hexpand(true)
            .css_classes(["lab-host-name"])
            .build(),
    );
    let badge = gtk::Label::builder()
        .label(health_label)
        .css_classes(["dash-pill"])
        .build();
    set_tone(&badge, tone);
    head.append(&badge);
    card.append(&head);

    let Some(r) = &entry.report else {
        let err = entry.error.as_deref().unwrap_or("No answer");
        card.append(
            &gtk::Label::builder()
                .label(ssh_reason(err))
                .xalign(0.0)
                .css_classes(["lab-down-reason"])
                .build(),
        );
        card.append(
            &gtk::Label::builder()
                .label(err)
                .xalign(0.0)
                .wrap(true)
                .css_classes(["dash-kv-k"])
                .build(),
        );
        return card;
    };

    append_lab_report(&card, r);
    card
}

fn append_lab_report(card: &gtk::Box, r: &LabReport) {
    // Uptime + Build summary
    let meta = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(3)
        .build();
    if let Some(days) = r.uptime_days {
        let up_text = if r.prev_boot_crashed {
            format!("Up {days:.1}d  ·  Previous boot crashed")
        } else {
            format!("Up {days:.1}d")
        };
        let lbl = gtk::Label::builder()
            .label(&up_text)
            .xalign(0.0)
            .css_classes(["dash-kv-v"])
            .build();
        if r.prev_boot_crashed {
            set_tone(&lbl, Tone::Warn);
        }
        meta.append(&lbl);
    }
    let mut build_parts = Vec::new();
    if !r.build_rev.is_empty() {
        build_parts.push(r.build_rev.get(..7).unwrap_or(&r.build_rev).to_owned());
    }
    if r.build_dirty {
        build_parts.push("dirty".into());
    }
    if !r.running_matches_latest {
        build_parts.push("not running latest".into());
    }
    if !r.build_at.is_empty() {
        build_parts.push(r.build_at.clone());
    }
    if !build_parts.is_empty() {
        let bl = gtk::Label::builder()
            .label(format!("Build {}", build_parts.join(" · ")))
            .xalign(0.0)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["dash-kv-k"])
            .build();
        if r.build_dirty || !r.running_matches_latest {
            set_tone(&bl, Tone::Warn);
        }
        meta.append(&bl);
    }
    card.append(&meta);

    // Quick readings strip (packed at natural widths, wrapping cleanly).
    let mut reading_items: Vec<(gtk::Widget, usize)> = Vec::new();
    let cpu_t = format_temp(r.cpu_temp_c);
    reading_items.push((
        reading_pill("CPU", &cpu_t, heat_tone(r.cpu_temp_c, 75.0, 90.0)).upcast(),
        4 + cpu_t.len() + 3,
    ));
    if let Some(l) = r.load_1m {
        let tone = r
            .load_ratio
            .map(|f| frac_tone(f, 0.85, 0.95))
            .unwrap_or(Tone::Neutral);
        let s = format!("{l:.2}");
        reading_items.push((reading_pill("Load", &s, tone).upcast(), 5 + s.len() + 3));
    }
    if let (Some(used), Some(total)) = (r.mem_used_gib, r.mem_total_gib) {
        let tone = r
            .mem_ratio
            .map(|f| frac_tone(f, 0.85, 0.95))
            .unwrap_or(Tone::Neutral);
        let s = format!("{}/{}", format_gib(used), format_gib(total));
        reading_items.push((reading_pill("Mem", &s, tone).upcast(), 4 + s.len() + 3));
    }
    if r.swap_used_gib > 0.05 {
        let s = format_gib(r.swap_used_gib);
        reading_items.push((
            reading_pill("Swap", &s, Tone::Warn).upcast(),
            5 + s.len() + 3,
        ));
    }
    if let Some(t) = r.nvme_temp_c {
        let s = format!("{t:.0}°C");
        reading_items.push((
            reading_pill("NVMe", &s, heat_tone(Some(t), 60.0, 70.0)).upcast(),
            5 + s.len() + 3,
        ));
    }
    card.append(&wrap_pills(reading_items, 46, 6, 8));

    // Disks
    if !r.disks.is_empty() {
        card.append(&section_heading("Disks"));
        for d in &r.disks {
            let row = gtk::Box::builder()
                .spacing(8)
                .valign(gtk::Align::Center)
                .build();
            row.append(
                &gtk::Label::builder()
                    .label(&d.mount)
                    .width_chars(8)
                    .xalign(0.0)
                    .ellipsize(gtk::pango::EllipsizeMode::Middle)
                    .css_classes(["dash-kv-k", "mono"])
                    .build(),
            );
            let bar = gtk::ProgressBar::builder()
                .fraction(d.used_fraction)
                .hexpand(true)
                .valign(gtk::Align::Center)
                .css_classes(["dash-bar"])
                .build();
            set_bar_tone(&bar, d.used_fraction, 0.85, 0.95);
            row.append(&bar);
            let sz = gtk::Label::builder()
                .label(format!(
                    "{}/{}",
                    format_gib(d.used_gib),
                    format_gib(d.total_gib)
                ))
                .css_classes(["dash-kv-v"])
                .build();
            set_tone(&sz, frac_tone(d.used_fraction, 0.85, 0.95));
            row.append(&sz);
            card.append(&row);
        }
    }

    // Services (packed naturally without FlowBox column stretching).
    if !r.services.is_empty() {
        let running = r.services.iter().filter(|s| s.running).count();
        card.append(&section_heading(&format!(
            "Services · {running}/{} running",
            r.services.len()
        )));
        let mut chips: Vec<(gtk::Widget, usize)> = Vec::with_capacity(r.services.len());
        for svc in &r.services {
            let label = if svc.trouble > 0 {
                format!("{} ▲{}", svc.name, svc.trouble)
            } else {
                svc.name.clone()
            };
            let len = label.chars().count() + 4;
            let chip = gtk::Label::builder()
                .label(&label)
                .css_classes(["lab-chip"])
                .build();
            let tone = if svc.failed {
                Tone::Error
            } else if !svc.running || svc.trouble > 0 {
                Tone::Warn
            } else {
                Tone::Good
            };
            set_tone(&chip, tone);
            chips.push((chip.upcast(), len));
        }
        card.append(&wrap_pills(chips, 48, 5, 5));
    }

    for unit in &r.failed_units {
        card.append(
            &gtk::Label::builder()
                .label(format!("✕ {unit} failed"))
                .xalign(0.0)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes(["lab-alert", "tone-error"])
                .build(),
        );
    }

    // Health & Drift
    if !r.nvme_health.is_empty() || r.has_btrfs || r.kernel_issues > 0 || r.has_drift {
        card.append(&section_heading("Health"));
        let mut health_items: Vec<(gtk::Widget, usize)> = Vec::new();
        for n in &r.nvme_health {
            let bad = n.critical_warning > 0 || n.media_errors > 0 || n.low_spare;
            let val = if n.critical_warning > 0 {
                "Critical".into()
            } else if n.media_errors > 0 {
                format!("{} media err", n.media_errors)
            } else {
                format!("{}% worn", n.percent_used)
            };
            let tone = if bad {
                Tone::Error
            } else if n.percent_used >= 80 {
                Tone::Warn
            } else {
                Tone::Neutral
            };
            let len = n.name.len() + val.len() + 4;
            health_items.push((reading_pill(&n.name, &val, tone).upcast(), len));
        }
        if r.has_btrfs {
            let (val, tone) = if r.btrfs_errors == 0 {
                ("Clean".into(), Tone::Good)
            } else {
                (format!("{} err", r.btrfs_errors), Tone::Error)
            };
            let len = 5 + val.len() + 4;
            health_items.push((reading_pill("Btrfs", &val, tone).upcast(), len));
        }
        if r.kernel_issues > 0 {
            let val = format!("{} issues", r.kernel_issues);
            let len = 6 + val.len() + 4;
            health_items.push((reading_pill("Kernel", &val, Tone::Warn).upcast(), len));
        }
        if r.has_drift {
            let (val, tone) = if r.drift_ports.is_empty() {
                ("None".into(), Tone::Good)
            } else {
                (r.drift_ports.len().to_string(), Tone::Warn)
            };
            let len = 5 + val.len() + 4;
            health_items.push((reading_pill("Drift", &val, tone).upcast(), len));
        }
        card.append(&wrap_pills(health_items, 46, 6, 8));

        for d in &r.drift_ports {
            card.append(
                &gtk::Label::builder()
                    .label(format!("◇ {d}"))
                    .xalign(0.0)
                    .ellipsize(gtk::pango::EllipsizeMode::End)
                    .css_classes(["lab-alert", "tone-warn"])
                    .build(),
            );
        }
    }

    // Warnings
    if !r.warnings.is_empty() {
        card.append(&section_heading(&format!(
            "Warnings · {}",
            r.warnings.len()
        )));
        for warn in &r.warnings {
            card.append(
                &gtk::Label::builder()
                    .label(format!("▲ {warn}"))
                    .xalign(0.0)
                    .wrap(true)
                    .css_classes(["lab-alert", "tone-warn"])
                    .build(),
            );
        }
    }
}

// ---- Cairo Charts --------------------------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum SparkKind {
    Cpu,
    Mem,
    Gpu,
    Net,
}

fn make_sparkline(
    state: Rc<RefCell<SharedChartState>>,
    kind: SparkKind,
    height: i32,
) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_height(height)
        .hexpand(true)
        .build();
    area.set_draw_func(move |_, cr, w, h| {
        let wf = w as f64;
        let hf = h as f64;
        if wf <= 4.0 || hf <= 4.0 {
            return;
        }
        let st = state.borrow();
        let pal = st.palette.unwrap_or_else(ChartPalette::load);

        // Rounded subtle track background.
        rounded_rect(cr, 0.0, 0.0, wf, hf, 10.0);
        cr.set_source_rgba(pal.track.0, pal.track.1, pal.track.2, 0.45);
        let _ = cr.fill();

        // Midpoint guide line.
        cr.set_source_rgba(pal.guide.0, pal.guide.1, pal.guide.2, 0.2);
        cr.set_line_width(1.0);
        cr.move_to(8.0, hf * 0.5);
        cr.line_to(wf - 8.0, hf * 0.5);
        let _ = cr.stroke();

        match kind {
            SparkKind::Cpu => draw_series(cr, &st.cpu_hist, wf, hf, pal.primary, false),
            SparkKind::Mem => draw_series(cr, &st.mem_hist, wf, hf, pal.primary, false),
            SparkKind::Gpu => draw_series(cr, &st.gpu_hist, wf, hf, pal.primary, false),
            SparkKind::Net => {
                let peak = st
                    .rx_hist
                    .iter()
                    .chain(st.tx_hist.iter())
                    .copied()
                    .fold(1024.0_f64, f64::max);
                let rx_norm: Vec<f64> = st
                    .rx_hist
                    .iter()
                    .map(|v| (v / peak).clamp(0.0, 1.0))
                    .collect();
                let tx_norm: Vec<f64> = st
                    .tx_hist
                    .iter()
                    .map(|v| (v / peak).clamp(0.0, 1.0))
                    .collect();
                draw_series(cr, &rx_norm, wf, hf, pal.primary, false);
                draw_series(cr, &tx_norm, wf, hf, pal.tertiary, true);
            }
        }
    });
    area
}

fn draw_series(
    cr: &cairo::Context,
    values: &[f64],
    wf: f64,
    hf: f64,
    color: (f64, f64, f64),
    light_fill: bool,
) {
    if values.is_empty() {
        return;
    }
    let pad_x = 6.0;
    let pad_y = 6.0;
    let inner_w = (wf - pad_x * 2.0).max(1.0);
    let inner_h = (hf - pad_y * 2.0).max(1.0);
    let cap = HISTORY_CAP.max(2) as f64;
    let step = inner_w / (cap - 1.0);
    let start_i = HISTORY_CAP.saturating_sub(values.len());

    let pt = |idx: usize, v: f64| -> (f64, f64) {
        let x = pad_x + (start_i + idx) as f64 * step;
        let y = pad_y + (1.0 - v.clamp(0.0, 1.0)) * inner_h;
        (x, y)
    };

    // Area fill under the curve.
    let (x0, y0) = pt(0, values[0]);
    let (x_last, y_last) = pt(values.len() - 1, values[values.len() - 1]);
    cr.new_path();
    cr.move_to(x0, hf - pad_y);
    cr.line_to(x0, y0);
    for (i, &v) in values.iter().enumerate().skip(1) {
        let (x, y) = pt(i, v);
        cr.line_to(x, y);
    }
    cr.line_to(x_last, hf - pad_y);
    cr.close_path();

    let grad = cairo::LinearGradient::new(0.0, pad_y, 0.0, hf - pad_y);
    let top_alpha = if light_fill { 0.16 } else { 0.30 };
    grad.add_color_stop_rgba(0.0, color.0, color.1, color.2, top_alpha);
    grad.add_color_stop_rgba(1.0, color.0, color.1, color.2, 0.02);
    let _ = cr.set_source(&grad);
    let _ = cr.fill();

    // Crisp stroke line.
    cr.new_path();
    cr.move_to(x0, y0);
    for (i, &v) in values.iter().enumerate().skip(1) {
        let (x, y) = pt(i, v);
        cr.line_to(x, y);
    }
    cr.set_source_rgba(color.0, color.1, color.2, 0.95);
    cr.set_line_width(2.0);
    cr.set_line_cap(cairo::LineCap::Round);
    cr.set_line_join(cairo::LineJoin::Round);
    let _ = cr.stroke();

    // Live endpoint dot.
    cr.arc(x_last, y_last, 2.8, 0.0, std::f64::consts::TAU);
    cr.set_source_rgb(color.0, color.1, color.2);
    let _ = cr.fill();
}

fn make_core_bars(state: Rc<RefCell<SharedChartState>>, height: i32) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_height(height)
        .hexpand(true)
        .build();
    area.set_draw_func(move |_, cr, w, h| {
        let wf = w as f64;
        let hf = h as f64;
        let st = state.borrow();
        let n = st.cores.len();
        if n == 0 || wf <= 4.0 || hf <= 4.0 {
            return;
        }
        let pal = st.palette.unwrap_or_else(ChartPalette::load);
        let gap = 4.0;
        let bar_w = ((wf - gap * (n as f64 - 1.0)) / n as f64).max(3.0);
        let rad = (bar_w / 2.0).min(4.0);

        for (i, &val) in st.cores.iter().enumerate() {
            let x = i as f64 * (bar_w + gap);
            // Background track
            rounded_rect(cr, x, 0.0, bar_w, hf, rad);
            cr.set_source_rgba(pal.track.0, pal.track.1, pal.track.2, 0.55);
            let _ = cr.fill();

            // Active fill
            let fill_h = (val.clamp(0.0, 1.0) * hf).max(3.0);
            let y = hf - fill_h;
            let color = if val >= 0.85 {
                pal.error
            } else if val >= 0.65 {
                pal.tertiary
            } else {
                pal.primary
            };
            rounded_rect(cr, x, y, bar_w, fill_h, rad);
            cr.set_source_rgba(color.0, color.1, color.2, 0.92);
            let _ = cr.fill();
        }
    });
    area
}

fn rounded_rect(cr: &cairo::Context, x: f64, y: f64, w: f64, h: f64, r: f64) {
    let r = r.min(w / 2.0).min(h / 2.0);
    let deg = std::f64::consts::PI / 180.0;
    cr.new_sub_path();
    cr.arc(x + w - r, y + r, r, -90.0 * deg, 0.0);
    cr.arc(x + w - r, y + h - r, r, 0.0, 90.0 * deg);
    cr.arc(x + r, y + h - r, r, 90.0 * deg, 180.0 * deg);
    cr.arc(x + r, y + r, r, 180.0 * deg, 270.0 * deg);
    cr.close_path();
}

// ---- Widget builders & formatters ----------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Tone {
    Neutral,
    Good,
    Warn,
    Error,
}

fn set_tone(widget: &impl IsA<gtk::Widget>, tone: Tone) {
    set_class(widget, "tone-good", matches!(tone, Tone::Good));
    set_class(widget, "tone-warn", matches!(tone, Tone::Warn));
    set_class(widget, "tone-error", matches!(tone, Tone::Error));
}

fn set_bar_tone(bar: &gtk::ProgressBar, frac: f64, warn: f64, crit: f64) {
    set_class(bar, "warn", frac >= warn && frac < crit);
    set_class(bar, "critical", frac >= crit);
}

fn heat_tone(temp: Option<f64>, warm: f64, hot: f64) -> Tone {
    match temp {
        Some(t) if t >= hot => Tone::Error,
        Some(t) if t >= warm => Tone::Warn,
        _ => Tone::Neutral,
    }
}

fn set_heat(widget: &impl IsA<gtk::Widget>, temp: Option<f64>, warm: f64, hot: f64) {
    set_tone(widget, heat_tone(temp, warm, hot));
}

fn frac_tone(frac: f64, warn: f64, crit: f64) -> Tone {
    if frac >= crit {
        Tone::Error
    } else if frac >= warn {
        Tone::Warn
    } else {
        Tone::Neutral
    }
}

fn metric_card(icon: &str, name: &str, pill_text: &str) -> (gtk::Box, gtk::Label) {
    let card = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(10)
        .css_classes(["dash-section"])
        .build();
    let head = gtk::Box::builder()
        .spacing(8)
        .valign(gtk::Align::Center)
        .build();
    let ico = sym(icon);
    ico.add_css_class("dash-sec-icon");
    head.append(&ico);
    head.append(
        &gtk::Label::builder()
            .label(name)
            .xalign(0.0)
            .hexpand(true)
            .css_classes(["dash-sec-title"])
            .build(),
    );
    let pill = gtk::Label::builder()
        .label(pill_text)
        .css_classes(["dash-pill"])
        .build();
    head.append(&pill);
    card.append(&head);
    (card, pill)
}

fn stat_cell(key: &str, val: &str) -> (gtk::Box, gtk::Label) {
    let (box_, _, val_lbl) = stat_cell_with_key(key, val);
    (box_, val_lbl)
}

fn stat_cell_with_key(key: &str, val: &str) -> (gtk::Box, gtk::Label, gtk::Label) {
    let col = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(1)
        .build();
    let k = gtk::Label::builder()
        .label(key)
        .xalign(0.0)
        .css_classes(["dash-kv-k"])
        .build();
    let v = gtk::Label::builder()
        .label(val)
        .xalign(0.0)
        .ellipsize(gtk::pango::EllipsizeMode::End)
        .css_classes(["dash-kv-v"])
        .build();
    col.append(&k);
    col.append(&v);
    (col, k, v)
}

/// Packs pills into horizontal rows at their natural widths without `GtkFlowBox`'s uniform-column stretching.
fn wrap_pills(
    items: Vec<(gtk::Widget, usize)>,
    max_units: usize,
    row_gap: i32,
    col_gap: i32,
) -> gtk::Box {
    let container = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(row_gap)
        .build();
    let mut row = gtk::Box::builder().spacing(col_gap).build();
    let mut used = 0usize;
    for (widget, width) in items {
        if used > 0 && used + width > max_units {
            container.append(&row);
            row = gtk::Box::builder().spacing(col_gap).build();
            used = 0;
        }
        row.append(&widget);
        used += width;
    }
    if used > 0 {
        container.append(&row);
    }
    container
}

fn reading_pill(key: &str, val: &str, tone: Tone) -> gtk::Box {
    let pill = gtk::Box::builder()
        .spacing(5)
        .valign(gtk::Align::Center)
        .css_classes(["lab-reading"])
        .build();
    pill.append(
        &gtk::Label::builder()
            .label(key)
            .css_classes(["dash-kv-k"])
            .build(),
    );
    let v = gtk::Label::builder()
        .label(val)
        .css_classes(["dash-kv-v"])
        .build();
    set_tone(&v, tone);
    pill.append(&v);
    pill
}

fn section_heading(text: &str) -> gtk::Label {
    gtk::Label::builder()
        .label(text)
        .xalign(0.0)
        .margin_top(2)
        .css_classes(["lab-subhead"])
        .build()
}

fn seg_button(icon: &str, label: &str) -> gtk::Button {
    let btn = gtk::Button::builder()
        .css_classes(["dash-seg-btn"])
        .focusable(false)
        .build();
    let inner = gtk::Box::builder()
        .spacing(6)
        .valign(gtk::Align::Center)
        .build();
    inner.append(&sym(icon));
    inner.append(&gtk::Label::new(Some(label)));
    btn.set_child(Some(&inner));
    btn
}

fn ssh_reason(error: &str) -> &'static str {
    let lower = error.to_ascii_lowercase();
    if lower.contains("permission denied") {
        "Access denied"
    } else if lower.contains("resolve") {
        "Not on the mesh"
    } else if lower.contains("timed out")
        || lower.contains("no route")
        || lower.contains("refused")
        || lower.contains("closed")
        || lower.contains("reset")
    {
        "Unreachable"
    } else {
        "No answer"
    }
}

fn capitalize(s: &str) -> String {
    let mut chars = s.chars();
    match chars.next() {
        Some(c) => format!("{}{}", c.to_uppercase(), chars.as_str()),
        None => String::new(),
    }
}

fn format_uptime(secs: f64) -> String {
    let total = secs.max(0.0) as u64;
    let d = total / 86400;
    let h = (total % 86400) / 3600;
    let m = (total % 3600) / 60;
    if d > 0 {
        format!("{d}d {h:02}h {m:02}m")
    } else {
        format!("{h:02}h {m:02}m")
    }
}

fn format_hours(hours: f64) -> String {
    let h = hours.floor() as u64;
    let m = ((hours - h as f64) * 60.0).round() as u64;
    format!("{h}h {m:02}m")
}

fn format_temp(c: Option<f64>) -> String {
    match c {
        Some(v) => format!("{v:.0}°C"),
        None => "--".into(),
    }
}

fn format_iec(bytes: u64) -> String {
    const UNITS: [&str; 5] = ["B", "KiB", "MiB", "GiB", "TiB"];
    let mut val = bytes as f64;
    let mut i = 0;
    while val >= 1024.0 && i < UNITS.len() - 1 {
        val /= 1024.0;
        i += 1;
    }
    if i == 0 {
        format!("{:.0} {}", val, UNITS[i])
    } else {
        format!("{val:.1} {}", UNITS[i])
    }
}

fn format_rate(bytes_per_sec: f64) -> String {
    format!("{}/s", format_iec(bytes_per_sec.max(0.0) as u64))
}

fn format_gib(gib: f64) -> String {
    if gib >= 1000.0 {
        format!("{:.1}T", gib / 1024.0)
    } else if gib >= 100.0 {
        format!("{:.0}G", gib)
    } else {
        format!("{gib:.1}G")
    }
}

fn parse_hex(hex: &str) -> Option<(f64, f64, f64)> {
    let h = hex.strip_prefix('#')?;
    if h.len() != 6 {
        return None;
    }
    let r = u8::from_str_radix(&h[0..2], 16).ok()? as f64 / 255.0;
    let g = u8::from_str_radix(&h[2..4], 16).ok()? as f64 / 255.0;
    let b = u8::from_str_radix(&h[4..6], 16).ok()? as f64 / 255.0;
    Some((r, g, b))
}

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

fn icon_btn(icon: &str, classes: &[&str]) -> gtk::Button {
    let btn = gtk::Button::builder()
        .css_classes(classes)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .focusable(false)
        .build();
    btn.set_child(Some(&sym(icon)));
    btn
}

fn set_class(widget: &impl IsA<gtk::Widget>, class: &str, on: bool) {
    if on {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}
