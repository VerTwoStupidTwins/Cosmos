//! Contextual bar activity watchers (each pill stays hidden until active):
//! - Media: MPRIS2 players on the session D-Bus.
//! - Drives: removable USB drives via UDisks2's ObjectManager on the system D-Bus.
//! - Privacy: active mic, camera, and screen-capture links via PipeWire (`pw-mon` + `pw-dump`).

use std::cell::RefCell;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::io::{BufRead, BufReader};
use std::process::{Command, Stdio};
use std::rc::Rc;
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::Duration;

use relm4::Sender;
use relm4::gtk::prelude::*;
use relm4::gtk::{gio, glib};

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Activity {
    pub players: Vec<Media>,
    pub drives: Drives,
    pub privacy: Privacy,
}

impl Activity {
    pub fn apply(&mut self, update: ActivityUpdate) {
        match update {
            ActivityUpdate::Media(players) => self.players = players,
            ActivityUpdate::Drives(d) => self.drives = d,
            ActivityUpdate::Privacy(p) => self.privacy = p,
        }
    }

    /// Returns the player the bar, panel, and media keys should follow: the explicitly picked player
    /// while it is still active, otherwise the first playing player, otherwise the first paused player.
    pub fn active_media(&self, picked: Option<&str>) -> Option<&Media> {
        if let Some(bus) = picked
            && let Some(p) = self.players.iter().find(|p| p.bus_name == bus)
        {
            return Some(p);
        }
        self.players
            .iter()
            .find(|p| p.playing)
            .or_else(|| self.players.first())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActivityUpdate {
    Media(Vec<Media>),
    Drives(Drives),
    Privacy(Privacy),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LoopStatus {
    None,
    Playlist,
    Track,
}

impl LoopStatus {
    pub fn as_mpris(self) -> &'static str {
        match self {
            LoopStatus::None => "None",
            LoopStatus::Playlist => "Playlist",
            LoopStatus::Track => "Track",
        }
    }

    pub fn next(self) -> Self {
        match self {
            LoopStatus::None => LoopStatus::Playlist,
            LoopStatus::Playlist => LoopStatus::Track,
            LoopStatus::Track => LoopStatus::None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Media {
    pub bus_name: String,
    pub identity: String,
    pub can_raise: bool,
    pub playing: bool,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub art_url: Option<String>,
    pub track_id: Option<String>,
    pub length_us: i64,
    pub can_go_next: bool,
    pub can_go_previous: bool,
    pub can_play: bool,
    pub can_pause: bool,
    pub can_seek: bool,
    pub shuffle: Option<bool>,
    pub loop_status: Option<LoopStatus>,
}

impl Media {
    pub fn summary(&self) -> String {
        if self.artist.is_empty() {
            self.title.clone()
        } else {
            format!("{} · {}", self.title, self.artist)
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Drives {
    pub total: usize,
    pub mounted: usize,
    pub names: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Privacy {
    pub mic: Vec<String>,
    pub camera: Vec<String>,
    pub screen: Vec<String>,
}

type OwnerCallback = Rc<dyn Fn(String, bool)>;

thread_local! {
    static MEDIA_REFRESH: RefCell<Option<Rc<dyn Fn()>>> = const { RefCell::new(None) };
    static MEDIA_OWNER_EVENT: RefCell<Option<OwnerCallback>> = const { RefCell::new(None) };
}

pub fn follow<M: Send + 'static>(tx: Sender<M>, wrap: fn(ActivityUpdate) -> M) {
    watch_media(tx.clone(), wrap);
    watch_drives(tx.clone(), wrap);
    watch_privacy(tx, wrap);
}

// ---- Media (MPRIS2 over session D-Bus) -----------------------------------------------------------------------

const MPRIS_PREFIX: &str = "org.mpris.MediaPlayer2.";
const PLAYERCTLD: &str = "org.mpris.MediaPlayer2.playerctld";

struct MprisProxies {
    player: gio::DBusProxy,
    root: Option<gio::DBusProxy>,
}

fn watch_media<M: Send + 'static>(tx: Sender<M>, wrap: fn(ActivityUpdate) -> M) {
    glib::spawn_future_local(async move {
        let bus = match gio::bus_get_future(gio::BusType::Session).await {
            Ok(b) => b,
            Err(e) => {
                eprintln!("MPRIS session bus: {e}");
                return;
            }
        };

        let players: Rc<RefCell<HashMap<String, MprisProxies>>> =
            Rc::new(RefCell::new(HashMap::new()));
        let last: Rc<RefCell<Option<Vec<Media>>>> = Rc::new(RefCell::new(None));

        let recompute: Rc<dyn Fn()> = {
            let players = players.clone();
            let last = last.clone();
            Rc::new(move || {
                let now = collect_media(&players.borrow());
                if *last.borrow() != Some(now.clone()) {
                    *last.borrow_mut() = Some(now.clone());
                    tx.emit(wrap(ActivityUpdate::Media(now)));
                }
            })
        };
        MEDIA_REFRESH.with(|slot| *slot.borrow_mut() = Some(recompute.clone()));

        let add_player: Rc<dyn Fn(String)> = {
            let players = players.clone();
            let recompute = recompute.clone();
            Rc::new(move |name: String| {
                let players = players.clone();
                let recompute = recompute.clone();
                glib::spawn_future_local(async move {
                    let Ok(player) = gio::DBusProxy::for_bus_future(
                        gio::BusType::Session,
                        gio::DBusProxyFlags::NONE,
                        None,
                        &name,
                        "/org/mpris/MediaPlayer2",
                        "org.mpris.MediaPlayer2.Player",
                    )
                    .await
                    else {
                        return;
                    };
                    let root = gio::DBusProxy::for_bus_future(
                        gio::BusType::Session,
                        gio::DBusProxyFlags::NONE,
                        None,
                        &name,
                        "/org/mpris/MediaPlayer2",
                        "org.mpris.MediaPlayer2",
                    )
                    .await
                    .ok();
                    player.connect_g_properties_changed(|_, _, _| {
                        glib::idle_add_once(|| {
                            MEDIA_REFRESH.with(|slot| {
                                if let Some(f) = slot.borrow().as_ref() {
                                    f();
                                }
                            });
                        });
                    });
                    players
                        .borrow_mut()
                        .insert(name, MprisProxies { player, root });
                    recompute();
                });
            })
        };

        let on_owner: Rc<dyn Fn(String, bool)> = {
            let players = players.clone();
            let add_player = add_player.clone();
            let recompute = recompute.clone();
            Rc::new(move |name: String, present: bool| {
                if present {
                    if !players.borrow().contains_key(&name) {
                        add_player(name);
                    }
                } else if players.borrow_mut().remove(&name).is_some() {
                    recompute();
                }
            })
        };
        MEDIA_OWNER_EVENT.with(|slot| *slot.borrow_mut() = Some(on_owner));

        // Listen for MPRIS players starting and stopping.
        let sub_id = bus.subscribe_to_signal(
            Some("org.freedesktop.DBus"),
            Some("org.freedesktop.DBus"),
            Some("NameOwnerChanged"),
            Some("/org/freedesktop/DBus"),
            None,
            gio::DBusSignalFlags::NONE,
            |signal| {
                let name = signal
                    .parameters
                    .child_value(0)
                    .get::<String>()
                    .unwrap_or_default();
                if !name.starts_with(MPRIS_PREFIX) {
                    return;
                }
                let new_owner = signal
                    .parameters
                    .child_value(2)
                    .get::<String>()
                    .unwrap_or_default();
                let present = !new_owner.is_empty();
                glib::idle_add_once(move || {
                    MEDIA_OWNER_EVENT.with(|slot| {
                        if let Some(f) = slot.borrow().as_ref() {
                            f(name, present);
                        }
                    });
                });
            },
        );
        std::mem::forget(sub_id);

        // Discover players already running when the bar starts.
        if let Ok(reply) = bus
            .call_future(
                Some("org.freedesktop.DBus"),
                "/org/freedesktop/DBus",
                "org.freedesktop.DBus",
                "ListNames",
                None,
                Some(glib::VariantTy::new("(as)").unwrap()),
                gio::DBusCallFlags::NONE,
                2000,
            )
            .await
        {
            for item in reply.child_value(0).iter() {
                if let Some(name) = item.str()
                    && name.starts_with(MPRIS_PREFIX)
                {
                    add_player(name.to_owned());
                }
            }
        }
        std::mem::forget(bus);
    });
}

fn collect_media(players: &HashMap<String, MprisProxies>) -> Vec<Media> {
    let has_direct = players.keys().any(|k| k != PLAYERCTLD);
    let mut names: Vec<&String> = players
        .keys()
        .filter(|k| !has_direct || k.as_str() != PLAYERCTLD)
        .collect();
    names.sort();

    let mut out = Vec::new();
    for name in names {
        let entry = &players[name];
        let proxy = &entry.player;
        let status = proxy
            .cached_property("PlaybackStatus")
            .and_then(|v| v.get::<String>())
            .unwrap_or_default();
        let playing = match status.as_str() {
            "Playing" => true,
            "Paused" => false,
            _ => continue,
        };
        let meta = read_metadata(proxy, name);
        let fallback_id = friendly_bus_identity(name);
        let identity = entry
            .root
            .as_ref()
            .and_then(|r| r.cached_property("Identity"))
            .and_then(|v| v.get::<String>())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(fallback_id);
        let can_raise = entry
            .root
            .as_ref()
            .and_then(|r| r.cached_property("CanRaise"))
            .and_then(|v| v.get::<bool>())
            .unwrap_or(false);

        let prop_bool = |key: &str, default: bool| {
            proxy
                .cached_property(key)
                .and_then(|v| v.get::<bool>())
                .unwrap_or(default)
        };
        let shuffle = proxy
            .cached_property("Shuffle")
            .and_then(|v| v.get::<bool>());
        let loop_status = proxy
            .cached_property("LoopStatus")
            .and_then(|v| v.get::<String>())
            .and_then(|s| match s.as_str() {
                "None" => Some(LoopStatus::None),
                "Playlist" => Some(LoopStatus::Playlist),
                "Track" => Some(LoopStatus::Track),
                _ => None,
            });

        out.push(Media {
            bus_name: name.clone(),
            identity,
            can_raise,
            playing,
            title: meta.title,
            artist: meta.artist,
            album: meta.album,
            art_url: meta.art_url,
            track_id: meta.track_id,
            length_us: meta.length_us,
            can_go_next: prop_bool("CanGoNext", true),
            can_go_previous: prop_bool("CanGoPrevious", true),
            can_play: prop_bool("CanPlay", true),
            can_pause: prop_bool("CanPause", true),
            can_seek: prop_bool("CanSeek", false),
            shuffle,
            loop_status,
        });
    }
    out
}

fn friendly_bus_identity(bus_name: &str) -> String {
    let raw = bus_name
        .strip_prefix(MPRIS_PREFIX)
        .unwrap_or(bus_name)
        .split('.')
        .next()
        .unwrap_or("Media");
    let mut chars = raw.chars();
    match chars.next() {
        Some(c) => format!("{}{}", c.to_uppercase(), chars.as_str()),
        None => "Media".into(),
    }
}

struct TrackMeta {
    title: String,
    artist: String,
    album: String,
    art_url: Option<String>,
    track_id: Option<String>,
    length_us: i64,
}

fn read_metadata(proxy: &gio::DBusProxy, bus_name: &str) -> TrackMeta {
    let mut title = String::new();
    let mut artist = String::new();
    let mut album = String::new();
    let mut art_url = None;
    let mut track_id = None;
    let mut length_us = 0i64;
    if let Some(meta) = proxy.cached_property("Metadata") {
        for entry in meta.iter() {
            if entry.n_children() < 2 {
                continue;
            }
            let key = entry.child_value(0);
            let val = entry.child_value(1);
            let inner = val.as_variant().unwrap_or(val);
            match key.str() {
                Some("xesam:title") => {
                    if let Some(s) = inner.str() {
                        title = s.trim().to_owned();
                    }
                }
                Some("xesam:artist") => {
                    let artists: Vec<String> = inner
                        .iter()
                        .filter_map(|c| c.str().map(str::to_owned))
                        .filter(|s| !s.is_empty())
                        .collect();
                    if !artists.is_empty() {
                        artist = artists.join(", ");
                    }
                }
                Some("xesam:album") => {
                    if let Some(s) = inner.str() {
                        album = s.trim().to_owned();
                    }
                }
                Some("mpris:artUrl") => {
                    if let Some(s) = inner.str()
                        && !s.trim().is_empty()
                    {
                        art_url = Some(s.trim().to_owned());
                    }
                }
                Some("mpris:trackid") => {
                    if let Some(s) = inner.str()
                        && !s.is_empty()
                    {
                        track_id = Some(s.to_owned());
                    }
                }
                Some("mpris:length") => {
                    length_us = inner
                        .get::<i64>()
                        .or_else(|| inner.get::<u64>().map(|u| u as i64))
                        .or_else(|| inner.get::<i32>().map(i64::from))
                        .unwrap_or(0)
                        .max(0);
                }
                _ => {}
            }
        }
    }
    if title.is_empty() {
        title = friendly_bus_identity(bus_name);
    }
    TrackMeta {
        title,
        artist,
        album,
        art_url,
        track_id,
        length_us,
    }
}

pub fn media_call(bus_name: &str, method: &'static str) {
    let dest = bus_name.to_owned();
    glib::spawn_future_local(async move {
        let Ok(bus) = gio::bus_get_future(gio::BusType::Session).await else {
            return;
        };
        let _ = bus
            .call_future(
                Some(&dest),
                "/org/mpris/MediaPlayer2",
                "org.mpris.MediaPlayer2.Player",
                method,
                None,
                None,
                gio::DBusCallFlags::NONE,
                2000,
            )
            .await;
    });
}

pub fn media_raise(bus_name: &str) {
    let dest = bus_name.to_owned();
    glib::spawn_future_local(async move {
        let Ok(bus) = gio::bus_get_future(gio::BusType::Session).await else {
            return;
        };
        let _ = bus
            .call_future(
                Some(&dest),
                "/org/mpris/MediaPlayer2",
                "org.mpris.MediaPlayer2",
                "Raise",
                None,
                None,
                gio::DBusCallFlags::NONE,
                2000,
            )
            .await;
    });
}

pub fn media_set_position(bus_name: &str, track_id: Option<&str>, target_us: i64, current_us: i64) {
    let dest = bus_name.to_owned();
    let tid = track_id.map(str::to_owned);
    glib::spawn_future_local(async move {
        let Ok(bus) = gio::bus_get_future(gio::BusType::Session).await else {
            return;
        };
        if let Some(path) = tid.and_then(|t| glib::variant::ObjectPath::try_from(t.as_str()).ok()) {
            let params = (path, target_us).to_variant();
            if bus
                .call_future(
                    Some(&dest),
                    "/org/mpris/MediaPlayer2",
                    "org.mpris.MediaPlayer2.Player",
                    "SetPosition",
                    Some(&params),
                    None,
                    gio::DBusCallFlags::NONE,
                    2000,
                )
                .await
                .is_ok()
            {
                return;
            }
        }
        let delta = target_us - current_us;
        let params = (delta,).to_variant();
        let _ = bus
            .call_future(
                Some(&dest),
                "/org/mpris/MediaPlayer2",
                "org.mpris.MediaPlayer2.Player",
                "Seek",
                Some(&params),
                None,
                gio::DBusCallFlags::NONE,
                2000,
            )
            .await;
    });
}

pub fn media_seek(bus_name: &str, offset_us: i64) {
    let dest = bus_name.to_owned();
    glib::spawn_future_local(async move {
        let Ok(bus) = gio::bus_get_future(gio::BusType::Session).await else {
            return;
        };
        let params = (offset_us,).to_variant();
        let _ = bus
            .call_future(
                Some(&dest),
                "/org/mpris/MediaPlayer2",
                "org.mpris.MediaPlayer2.Player",
                "Seek",
                Some(&params),
                None,
                gio::DBusCallFlags::NONE,
                2000,
            )
            .await;
    });
}

pub fn media_set_shuffle(bus_name: &str, shuffle: bool) {
    media_set_prop(bus_name, "Shuffle", shuffle.to_variant());
}

pub fn media_set_loop(bus_name: &str, status: LoopStatus) {
    media_set_prop(bus_name, "LoopStatus", status.as_mpris().to_variant());
}

fn media_set_prop(bus_name: &str, prop: &'static str, value: glib::Variant) {
    let dest = bus_name.to_owned();
    glib::spawn_future_local(async move {
        let Ok(bus) = gio::bus_get_future(gio::BusType::Session).await else {
            return;
        };
        let params = ("org.mpris.MediaPlayer2.Player", prop, value).to_variant();
        let _ = bus
            .call_future(
                Some(&dest),
                "/org/mpris/MediaPlayer2",
                "org.freedesktop.DBus.Properties",
                "Set",
                Some(&params),
                None,
                gio::DBusCallFlags::NONE,
                2000,
            )
            .await;
    });
}

/// Reads the live `Position` (in microseconds) over session D-Bus without polling when closed.
pub fn media_read_position(bus_name: &str, on_pos: impl FnOnce(String, i64) + 'static) {
    let dest = bus_name.to_owned();
    glib::spawn_future_local(async move {
        let Ok(bus) = gio::bus_get_future(gio::BusType::Session).await else {
            return;
        };
        let params = ("org.mpris.MediaPlayer2.Player", "Position").to_variant();
        let Ok(reply) = bus
            .call_future(
                Some(&dest),
                "/org/mpris/MediaPlayer2",
                "org.freedesktop.DBus.Properties",
                "Get",
                Some(&params),
                Some(glib::VariantTy::new("(v)").unwrap()),
                gio::DBusCallFlags::NONE,
                1500,
            )
            .await
        else {
            return;
        };
        let val = reply.child_value(0);
        let inner = val.as_variant().unwrap_or(val);
        if let Some(pos) = inner
            .get::<i64>()
            .or_else(|| inner.get::<u64>().map(|u| u as i64))
        {
            on_pos(dest, pos.max(0));
        }
    });
}

// ---- Removable drives (UDisks2 over system D-Bus) ------------------------------------------------------------

fn watch_drives<M: Send + 'static>(tx: Sender<M>, wrap: fn(ActivityUpdate) -> M) {
    glib::spawn_future_local(async move {
        let manager = match gio::DBusObjectManagerClient::new_for_bus_future(
            gio::BusType::System,
            gio::DBusObjectManagerClientFlags::NONE,
            "org.freedesktop.UDisks2",
            "/org/freedesktop/UDisks2",
        )
        .await
        {
            Ok(m) => m,
            Err(e) => {
                eprintln!("UDisks2 D-Bus object manager: {e}");
                return;
            }
        };

        let last = Arc::new(Mutex::new(None));
        let emit: Arc<dyn Fn(&gio::DBusObjectManagerClient) + Send + Sync> = Arc::new({
            let last = last.clone();
            move |m: &gio::DBusObjectManagerClient| {
                let now = read_drives(m);
                let mut guard = last.lock().unwrap();
                if *guard != Some(now.clone()) {
                    *guard = Some(now.clone());
                    drop(guard);
                    tx.emit(wrap(ActivityUpdate::Drives(now)));
                }
            }
        });

        emit(&manager);
        let e = emit.clone();
        manager.connect_object_added(move |m, _| {
            if let Some(m) = m.downcast_ref::<gio::DBusObjectManagerClient>() {
                e(m);
            }
        });
        let e = emit.clone();
        manager.connect_object_removed(move |m, _| {
            if let Some(m) = m.downcast_ref::<gio::DBusObjectManagerClient>() {
                e(m);
            }
        });
        let e = emit.clone();
        manager.connect_interface_added(move |m, _, _| {
            if let Some(m) = m.downcast_ref::<gio::DBusObjectManagerClient>() {
                e(m);
            }
        });
        let e = emit.clone();
        manager.connect_interface_removed(move |m, _, _| {
            if let Some(m) = m.downcast_ref::<gio::DBusObjectManagerClient>() {
                e(m);
            }
        });
        let e = emit.clone();
        manager.connect_interface_proxy_properties_changed(move |m, _, _, _, _| e(m));
        let e = emit.clone();
        manager.connect_notify_local(Some("name-owner"), move |m, _| e(m));
        std::mem::forget(manager);
    });
}

fn read_drives(manager: &gio::DBusObjectManagerClient) -> Drives {
    if manager.name_owner().is_none() {
        return Drives::default();
    }

    let objects = manager.objects();
    let mut removable: HashMap<String, String> = HashMap::new();
    for obj in &objects {
        let Some(iface) =
            gio::prelude::DBusObjectExt::interface(obj, "org.freedesktop.UDisks2.Drive")
        else {
            continue;
        };
        let Ok(proxy) = iface.downcast::<gio::DBusProxy>() else {
            continue;
        };
        let is_removable = proxy
            .cached_property("Removable")
            .and_then(|v| v.get::<bool>())
            .unwrap_or(false)
            || proxy
                .cached_property("MediaRemovable")
                .and_then(|v| v.get::<bool>())
                .unwrap_or(false)
            || proxy
                .cached_property("ConnectionBus")
                .and_then(|v| v.get::<String>())
                .is_some_and(|b| b == "usb" || b == "sdio");
        if !is_removable {
            continue;
        }
        let vendor = proxy
            .cached_property("Vendor")
            .and_then(|v| v.get::<String>())
            .unwrap_or_default();
        let model = proxy
            .cached_property("Model")
            .and_then(|v| v.get::<String>())
            .unwrap_or_default();
        let label = format!("{} {}", vendor.trim(), model.trim())
            .trim()
            .to_owned();
        let name = if label.is_empty() {
            "USB Drive".into()
        } else {
            label
        };
        removable.insert(
            gio::prelude::DBusObjectExt::object_path(obj).to_string(),
            name,
        );
    }

    if removable.is_empty() {
        return Drives::default();
    }

    let mut mounted_drives: HashSet<String> = HashSet::new();
    for obj in &objects {
        let Some(block_iface) =
            gio::prelude::DBusObjectExt::interface(obj, "org.freedesktop.UDisks2.Block")
        else {
            continue;
        };
        let Some(fs_iface) =
            gio::prelude::DBusObjectExt::interface(obj, "org.freedesktop.UDisks2.Filesystem")
        else {
            continue;
        };
        let (Ok(block), Ok(fs)) = (
            block_iface.downcast::<gio::DBusProxy>(),
            fs_iface.downcast::<gio::DBusProxy>(),
        ) else {
            continue;
        };
        let drive_path = block
            .cached_property("Drive")
            .and_then(|v| v.str().map(str::to_owned))
            .unwrap_or_default();
        if !removable.contains_key(&drive_path) {
            continue;
        }
        let has_mounts = fs
            .cached_property("MountPoints")
            .is_some_and(|v| v.n_children() > 0);
        if has_mounts {
            mounted_drives.insert(drive_path.clone());
            if let Some(lbl) = block
                .cached_property("IdLabel")
                .and_then(|v| v.get::<String>())
                .filter(|s| !s.trim().is_empty())
            {
                removable.insert(drive_path, lbl);
            }
        }
    }

    let mut names: Vec<String> = removable.into_values().collect();
    names.sort();
    Drives {
        total: names.len(),
        mounted: mounted_drives.len(),
        names,
    }
}

// ---- Privacy (PipeWire active mic / camera / screen capture via pw-mon + pw-dump) ----------------------------

fn watch_privacy<M: Send + 'static>(tx: Sender<M>, wrap: fn(ActivityUpdate) -> M) {
    let (poke_tx, poke_rx) = mpsc::channel::<()>();

    // Debounced worker: coalesces bursts of pw-mon lines into a single pw-dump call.
    thread::spawn(move || {
        let mut last = None;
        let mut scan = || {
            let now = read_privacy();
            if last.as_ref() != Some(&now) {
                last = Some(now.clone());
                tx.emit(wrap(ActivityUpdate::Privacy(now)));
            }
        };
        scan();
        while poke_rx.recv().is_ok() {
            // Drain any rapid burst over 300ms before dumping the PipeWire graph.
            while poke_rx.recv_timeout(Duration::from_millis(300)).is_ok() {}
            scan();
        }
    });

    // Event listener: sleeps silently in pw-mon until PipeWire links are added, changed, or removed.
    // Tracking link IDs avoids a feedback loop: pw-dump itself creates and removes a Client object,
    // never a Link, so its own exit won't re-trigger another scan.
    thread::spawn(move || {
        #[derive(Clone, Copy, PartialEq, Eq)]
        enum Block {
            None,
            Upsert,
            Removed,
        }

        loop {
            match Command::new("pw-mon")
                .arg("-N")
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
            {
                Ok(mut child) => {
                    let mut link_ids: HashSet<u64> = HashSet::new();
                    let mut block = Block::None;
                    let mut pending_id: Option<u64> = None;

                    if let Some(out) = child.stdout.take() {
                        for line in BufReader::new(out).lines().map_while(Result::ok) {
                            match line.as_str() {
                                "added:" | "changed:" => {
                                    block = Block::Upsert;
                                    pending_id = None;
                                }
                                "removed:" => {
                                    block = Block::Removed;
                                    pending_id = None;
                                }
                                _ => {
                                    let trimmed = line.trim();
                                    if let Some(id_str) = trimmed.strip_prefix("id: ")
                                        && let Ok(id) = id_str.parse::<u64>()
                                    {
                                        match block {
                                            Block::Removed => {
                                                if link_ids.remove(&id) {
                                                    let _ = poke_tx.send(());
                                                }
                                            }
                                            Block::Upsert => pending_id = Some(id),
                                            Block::None => {}
                                        }
                                    } else if let Some(ty) = trimmed.strip_prefix("type: ")
                                        && block == Block::Upsert
                                        && ty.starts_with("PipeWire:Interface:Link")
                                    {
                                        if let Some(id) = pending_id {
                                            link_ids.insert(id);
                                        }
                                        let _ = poke_tx.send(());
                                    }
                                }
                            }
                        }
                    }
                    let _ = child.wait();
                }
                Err(_) => return,
            }
            thread::sleep(Duration::from_secs(2));
        }
    });
}

fn read_privacy() -> Privacy {
    let Ok(out) = Command::new("pw-dump").output() else {
        return Privacy::default();
    };
    if !out.status.success() {
        return Privacy::default();
    }
    let Ok(items) = serde_json::from_slice::<Vec<serde_json::Value>>(&out.stdout) else {
        return Privacy::default();
    };

    #[derive(Clone, Copy)]
    enum SourceKind {
        Mic,
        Camera,
        Screen,
    }

    let mut sources: HashMap<u64, SourceKind> = HashMap::new();
    let mut targets: HashMap<u64, String> = HashMap::new();

    for item in &items {
        if item["type"].as_str() != Some("PipeWire:Interface:Node") {
            continue;
        }
        let Some(id) = item["id"].as_u64() else {
            continue;
        };
        let props = &item["info"]["props"];
        let media_class = props["media.class"].as_str().unwrap_or("");
        let node_name = props["node.name"].as_str().unwrap_or("");

        match media_class {
            "Audio/Source" | "Audio/Source/Virtual" => {
                sources.insert(id, SourceKind::Mic);
            }
            "Video/Source" => {
                let kind = if node_name.starts_with("v4l2_") || node_name.starts_with("libcamera_")
                {
                    SourceKind::Camera
                } else {
                    SourceKind::Screen
                };
                sources.insert(id, kind);
            }
            _ => {
                let app = props["application.name"]
                    .as_str()
                    .or_else(|| props["node.description"].as_str())
                    .or_else(|| props["node.nick"].as_str())
                    .or_else(|| props["node.name"].as_str())
                    .unwrap_or("")
                    .trim();
                if !app.is_empty() {
                    targets.insert(id, app.to_owned());
                }
            }
        }
    }

    let mut mic = BTreeSet::new();
    let mut camera = BTreeSet::new();
    let mut screen = BTreeSet::new();

    for item in &items {
        if item["type"].as_str() != Some("PipeWire:Interface:Link") {
            continue;
        }
        let state = item["info"]["state"].as_str().unwrap_or("");
        if state != "active" && state != "paused" {
            continue;
        }
        let Some(src_id) = item["info"]["output-node-id"].as_u64() else {
            continue;
        };
        let Some(dst_id) = item["info"]["input-node-id"].as_u64() else {
            continue;
        };
        let Some(&kind) = sources.get(&src_id) else {
            continue;
        };
        let Some(app) = targets.get(&dst_id) else {
            continue;
        };
        match kind {
            SourceKind::Mic => {
                mic.insert(app.clone());
            }
            SourceKind::Camera => {
                camera.insert(app.clone());
            }
            SourceKind::Screen => {
                screen.insert(app.clone());
            }
        }
    }

    Privacy {
        mic: mic.into_iter().collect(),
        camera: camera.into_iter().collect(),
        screen: screen.into_iter().collect(),
    }
}
