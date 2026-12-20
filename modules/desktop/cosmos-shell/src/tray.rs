//! System tray host (`org.kde.StatusNotifierWatcher` + `StatusNotifierItem` + `com.canonical.dbusmenu`) built
//! directly on `gio` and GTK4. Mounts tray buttons into the bar's `.tray` container and hides it when empty.

use std::cell::RefCell;
use std::collections::HashMap;
use std::path::Path;
use std::rc::Rc;

use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, gio, glib};

const WATCHER_NAME: &str = "org.kde.StatusNotifierWatcher";
const WATCHER_PATH: &str = "/StatusNotifierWatcher";

const WATCHER_XML: &str = r#"
<node>
  <interface name="org.kde.StatusNotifierWatcher">
    <method name="RegisterStatusNotifierItem">
      <arg type="s" name="service" direction="in"/>
    </method>
    <method name="RegisterStatusNotifierHost">
      <arg type="s" name="service" direction="in"/>
    </method>
    <signal name="StatusNotifierItemRegistered">
      <arg type="s" name="service"/>
    </signal>
    <signal name="StatusNotifierItemUnregistered">
      <arg type="s" name="service"/>
    </signal>
    <signal name="StatusNotifierHostRegistered"/>
    <property name="RegisteredStatusNotifierItems" type="as" access="read"/>
    <property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
    <property name="ProtocolVersion" type="i" access="read"/>
  </interface>
</node>
"#;

struct TrayItem {
    service: String,
    path: String,
    button: gtk::Button,
    image: gtk::Image,
    item_is_menu: bool,
    menu_path: Option<String>,
    active: bool,
}

struct TrayHost {
    container: gtk::Box,
    bus: gio::DBusConnection,
    items: HashMap<String, Rc<RefCell<TrayItem>>>,
}

impl TrayHost {
    fn sync_visibility(&self) {
        let any_visible = self.items.values().any(|it| it.borrow().active);
        self.container.set_visible(any_visible);
    }

    fn registered_keys(&self) -> Vec<String> {
        let mut keys: Vec<String> = self.items.keys().cloned().collect();
        keys.sort();
        keys
    }
}

type RegisterCb = Rc<dyn Fn(String, String)>;
type StrCb = Rc<dyn Fn(String)>;

thread_local! {
    static TRAY_REGISTER: RefCell<Option<RegisterCb>> = const { RefCell::new(None) };
    static TRAY_OWNER_GONE: RefCell<Option<StrCb>> = const { RefCell::new(None) };
    static TRAY_ITEM_REFRESH: RefCell<Option<StrCb>> = const { RefCell::new(None) };
    static TRAY_KEYS: RefCell<Vec<String>> = const { RefCell::new(Vec::new()) };
}

/// Starts the StatusNotifierWatcher on the session bus and mounts tray icon buttons into `container`.
pub fn mount(container: &gtk::Box) {
    let container = container.clone();
    container.set_visible(false);

    glib::spawn_future_local(async move {
        let bus = match gio::bus_get_future(gio::BusType::Session).await {
            Ok(b) => b,
            Err(e) => {
                eprintln!("tray session bus: {e}");
                return;
            }
        };

        let host = Rc::new(RefCell::new(TrayHost {
            container,
            bus: bus.clone(),
            items: HashMap::new(),
        }));

        let refresh_item: Rc<dyn Fn(String)> = {
            let host = host.clone();
            Rc::new(move |key: String| {
                let item_opt = host.borrow().items.get(&key).cloned();
                let bus = host.borrow().bus.clone();
                let host = host.clone();
                if let Some(item) = item_opt {
                    glib::spawn_future_local(async move {
                        fetch_item_props(&bus, &item).await;
                        host.borrow().sync_visibility();
                    });
                }
            })
        };
        TRAY_ITEM_REFRESH.with(|slot| *slot.borrow_mut() = Some(refresh_item.clone()));

        let register_item: Rc<dyn Fn(String, String)> = {
            let host = host.clone();
            Rc::new(move |service: String, path: String| {
                let key = format!("{service}{path}");
                {
                    let h = host.borrow();
                    if h.items.contains_key(&key) {
                        return;
                    }
                }
                let button = gtk::Button::builder()
                    .css_classes(["tray-item"])
                    .valign(gtk::Align::Center)
                    .build();
                let image = gtk::Image::builder().pixel_size(16).build();
                button.set_child(Some(&image));

                let item = Rc::new(RefCell::new(TrayItem {
                    service: service.clone(),
                    path: path.clone(),
                    button: button.clone(),
                    image,
                    item_is_menu: false,
                    menu_path: None,
                    active: true,
                }));

                // Left click: Activate (or open D-Bus menu for menu-only items).
                let bus_l = host.borrow().bus.clone();
                let item_l = item.clone();
                button.connect_clicked(move |btn| {
                    let (svc, p, is_menu, menu) = {
                        let it = item_l.borrow();
                        (
                            it.service.clone(),
                            it.path.clone(),
                            it.item_is_menu,
                            it.menu_path.clone(),
                        )
                    };
                    if is_menu && let Some(m) = menu {
                        open_dbus_menu(btn, bus_l.clone(), svc, m);
                    } else {
                        call_item_activate(bus_l.clone(), svc, p, "Activate");
                    }
                });

                // Middle click: SecondaryActivate.
                let mid = gtk::GestureClick::builder().button(2).build();
                let bus_m = host.borrow().bus.clone();
                let item_m = item.clone();
                mid.connect_pressed(move |_, _, _, _| {
                    let (svc, p) = {
                        let it = item_m.borrow();
                        (it.service.clone(), it.path.clone())
                    };
                    call_item_activate(bus_m.clone(), svc, p, "SecondaryActivate");
                });
                button.add_controller(mid);

                // Right click: D-Bus menu popover.
                let right = gtk::GestureClick::builder().button(3).build();
                let bus_r = host.borrow().bus.clone();
                let item_r = item.clone();
                let btn_r = button.clone();
                right.connect_pressed(move |_, _, _, _| {
                    let (svc, menu) = {
                        let it = item_r.borrow();
                        (it.service.clone(), it.menu_path.clone())
                    };
                    if let Some(m) = menu {
                        open_dbus_menu(&btn_r, bus_r.clone(), svc, m);
                    }
                });
                button.add_controller(right);

                {
                    let mut h = host.borrow_mut();
                    h.container.append(&button);
                    h.items.insert(key.clone(), item.clone());
                    TRAY_KEYS.with(|k| *k.borrow_mut() = h.registered_keys());
                    let _ = h.bus.emit_signal(
                        None,
                        WATCHER_PATH,
                        WATCHER_NAME,
                        "StatusNotifierItemRegistered",
                        Some(&(key.as_str(),).to_variant()),
                    );
                    h.sync_visibility();
                }

                // Subscribe to item update signals and load initial properties.
                let bus_sig = host.borrow().bus.clone();
                let key_sig = key.clone();
                let sub = bus_sig.subscribe_to_signal(
                    Some(&service),
                    Some("org.kde.StatusNotifierItem"),
                    None,
                    Some(&path),
                    None,
                    gio::DBusSignalFlags::NONE,
                    move |signal| {
                        if matches!(
                            signal.signal_name,
                            "NewIcon"
                                | "NewAttentionIcon"
                                | "NewToolTip"
                                | "NewTitle"
                                | "NewStatus"
                        ) {
                            let k = key_sig.clone();
                            glib::idle_add_once(move || {
                                TRAY_ITEM_REFRESH.with(|slot| {
                                    if let Some(f) = slot.borrow().as_ref() {
                                        f(k);
                                    }
                                });
                            });
                        }
                    },
                );
                std::mem::forget(sub);

                let host_init = host.clone();
                let bus_init = host.borrow().bus.clone();
                glib::spawn_future_local(async move {
                    fetch_item_props(&bus_init, &item).await;
                    host_init.borrow().sync_visibility();
                });
            })
        };
        TRAY_REGISTER.with(|slot| *slot.borrow_mut() = Some(register_item));

        let owner_gone: Rc<dyn Fn(String)> = {
            let host = host.clone();
            Rc::new(move |owner: String| {
                let mut h = host.borrow_mut();
                let stale: Vec<String> = h
                    .items
                    .iter()
                    .filter(|(_, it)| it.borrow().service == owner)
                    .map(|(k, _)| k.clone())
                    .collect();
                if stale.is_empty() {
                    return;
                }
                for key in stale {
                    if let Some(item) = h.items.remove(&key) {
                        h.container.remove(&item.borrow().button);
                        let _ = h.bus.emit_signal(
                            None,
                            WATCHER_PATH,
                            WATCHER_NAME,
                            "StatusNotifierItemUnregistered",
                            Some(&(key.as_str(),).to_variant()),
                        );
                    }
                }
                TRAY_KEYS.with(|k| *k.borrow_mut() = h.registered_keys());
                h.sync_visibility();
            })
        };
        TRAY_OWNER_GONE.with(|slot| *slot.borrow_mut() = Some(owner_gone));

        // Remove items when their bus owner disappears.
        let sub_owner = bus.subscribe_to_signal(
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
                let new_owner = signal
                    .parameters
                    .child_value(2)
                    .get::<String>()
                    .unwrap_or_default();
                if new_owner.is_empty() {
                    glib::idle_add_once(move || {
                        TRAY_OWNER_GONE.with(|slot| {
                            if let Some(f) = slot.borrow().as_ref() {
                                f(name);
                            }
                        });
                    });
                }
            },
        );
        std::mem::forget(sub_owner);

        // Register `/StatusNotifierWatcher` object and claim `org.kde.StatusNotifierWatcher`.
        let Ok(node) = gio::DBusNodeInfo::for_xml(WATCHER_XML) else {
            return;
        };
        let Some(iface) = node.lookup_interface(WATCHER_NAME) else {
            return;
        };
        let reg = bus
            .register_object(WATCHER_PATH, &iface)
            .method_call(
                |_conn, sender, _path, _iface, method, params, invocation| match method {
                    "RegisterStatusNotifierItem" => {
                        let arg = params.child_value(0).get::<String>().unwrap_or_default();
                        let (svc, obj_path) = if arg.starts_with('/') {
                            (sender.unwrap_or_default().to_string(), arg)
                        } else if !arg.is_empty() {
                            (arg, "/StatusNotifierItem".to_string())
                        } else {
                            (
                                sender.unwrap_or_default().to_string(),
                                "/StatusNotifierItem".to_string(),
                            )
                        };
                        if !svc.is_empty() {
                            glib::idle_add_once(move || {
                                TRAY_REGISTER.with(|slot| {
                                    if let Some(f) = slot.borrow().as_ref() {
                                        f(svc, obj_path);
                                    }
                                });
                            });
                        }
                        invocation.return_value(None);
                    }
                    "RegisterStatusNotifierHost" => {
                        invocation.return_value(None);
                    }
                    _ => invocation.return_error(
                        gio::DBusError::UnknownMethod,
                        &format!("unknown method {method}"),
                    ),
                },
            )
            .property(|_conn, _sender, _path, _iface, prop| match prop {
                "RegisteredStatusNotifierItems" => {
                    let keys = TRAY_KEYS.with(|k| k.borrow().clone());
                    keys.to_variant()
                }
                "IsStatusNotifierHostRegistered" => true.to_variant(),
                "ProtocolVersion" => 0i32.to_variant(),
                _ => "".to_variant(),
            })
            .build();
        if let Err(e) = reg {
            eprintln!("couldn't register StatusNotifierWatcher: {e}");
        }

        let _name_id = gio::bus_own_name_on_connection(
            &bus,
            WATCHER_NAME,
            gio::BusNameOwnerFlags::NONE,
            |conn, _| {
                let _ = conn.emit_signal(
                    None,
                    WATCHER_PATH,
                    WATCHER_NAME,
                    "StatusNotifierHostRegistered",
                    None,
                );
            },
            |_, _| {},
        );
        std::mem::forget(bus);
    });
}

async fn fetch_item_props(bus: &gio::DBusConnection, item: &Rc<RefCell<TrayItem>>) {
    let (service, path) = {
        let it = item.borrow();
        (it.service.clone(), it.path.clone())
    };
    let Ok(reply) = bus
        .call_future(
            Some(&service),
            &path,
            "org.freedesktop.DBus.Properties",
            "GetAll",
            Some(&("org.kde.StatusNotifierItem",).to_variant()),
            Some(glib::VariantTy::new("(a{sv})").unwrap()),
            gio::DBusCallFlags::NONE,
            2000,
        )
        .await
    else {
        return;
    };

    let mut props: HashMap<String, glib::Variant> = HashMap::new();
    for entry in reply.child_value(0).iter() {
        if entry.n_children() < 2 {
            continue;
        }
        if let Some(k) = entry.child_value(0).str() {
            let v = entry.child_value(1);
            props.insert(k.to_owned(), v.as_variant().unwrap_or(v));
        }
    }

    let mut it = item.borrow_mut();
    let status = props
        .get("Status")
        .and_then(|v| v.str())
        .unwrap_or("Active");
    it.active = status != "Passive";
    it.button.set_visible(it.active);

    it.item_is_menu = props
        .get("ItemIsMenu")
        .and_then(|v| v.get::<bool>())
        .unwrap_or(false);
    it.menu_path = props
        .get("Menu")
        .and_then(|v| v.str())
        .filter(|s| !s.is_empty() && *s != "/")
        .map(str::to_owned);

    // Tooltip: prefer ToolTip title/description, falling back to Title or Id.
    let tip = extract_tooltip(props.get("ToolTip"))
        .or_else(|| {
            props
                .get("Title")
                .and_then(|v| v.str())
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
        })
        .or_else(|| {
            props
                .get("Id")
                .and_then(|v| v.str())
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
        });
    it.button.set_tooltip_text(tip.as_deref());

    // Icon: file path, custom theme path, system icon theme, or ARGB32 IconPixmap.
    let icon_name = props
        .get("IconName")
        .and_then(|v| v.str())
        .unwrap_or("")
        .trim();
    let theme_path = props
        .get("IconThemePath")
        .and_then(|v| v.str())
        .unwrap_or("")
        .trim();

    if !icon_name.is_empty() && Path::new(icon_name).is_file() {
        it.image.set_from_file(Some(icon_name));
    } else if !icon_name.is_empty()
        && let Some(file) = find_in_theme_path(theme_path, icon_name)
    {
        it.image.set_from_file(Some(&file));
    } else if !icon_name.is_empty() && display_has_icon(icon_name) {
        it.image.set_icon_name(Some(icon_name));
    } else if let Some(tex) = props.get("IconPixmap").and_then(pixmap_to_texture) {
        it.image.set_paintable(Some(&tex));
    } else if !icon_name.is_empty() {
        it.image.set_icon_name(Some(icon_name));
    } else {
        it.image
            .set_icon_name(Some("application-x-executable-symbolic"));
    }
}

fn display_has_icon(name: &str) -> bool {
    gdk::Display::default()
        .map(|d| gtk::IconTheme::for_display(&d).has_icon(name))
        .unwrap_or(false)
}

fn find_in_theme_path(theme_path: &str, name: &str) -> Option<std::path::PathBuf> {
    if theme_path.is_empty() {
        return None;
    }
    let base = Path::new(theme_path);
    for ext in ["svg", "png"] {
        let p = base.join(format!("{name}.{ext}"));
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

/// Converts SNI `a(iiay)` (ARGB32 network byte order) to a GTK4 MemoryTexture.
fn pixmap_to_texture(val: &glib::Variant) -> Option<gdk::MemoryTexture> {
    let mut best: Option<(i32, i32, Vec<u8>)> = None;
    for entry in val.iter() {
        if entry.n_children() < 3 {
            continue;
        }
        let w = entry.child_value(0).get::<i32>().unwrap_or(0);
        let h = entry.child_value(1).get::<i32>().unwrap_or(0);
        if w <= 0 || h <= 0 {
            continue;
        }
        let Some(data) = entry.child_value(2).get::<Vec<u8>>() else {
            continue;
        };
        if data.len() != (w as usize) * (h as usize) * 4 {
            continue;
        }
        let take = match &best {
            None => true,
            Some((bw, _, _)) => (w - 24).abs() < (bw - 24).abs(),
        };
        if take {
            best = Some((w, h, data));
        }
    }
    let (w, h, argb) = best?;
    let mut rgba = Vec::with_capacity(argb.len());
    for px in argb.as_chunks::<4>().0 {
        rgba.extend_from_slice(&[px[1], px[2], px[3], px[0]]);
    }
    let bytes = glib::Bytes::from_owned(rgba);
    Some(gdk::MemoryTexture::new(
        w,
        h,
        gdk::MemoryFormat::R8g8b8a8,
        &bytes,
        (w as usize) * 4,
    ))
}

fn extract_tooltip(val: Option<&glib::Variant>) -> Option<String> {
    let v = val?;
    if v.n_children() < 4 {
        return None;
    }
    let title = v.child_value(2).get::<String>().unwrap_or_default();
    let desc = v.child_value(3).get::<String>().unwrap_or_default();
    let title = title.trim();
    let desc = desc.trim();
    match (title.is_empty(), desc.is_empty()) {
        (true, true) => None,
        (false, true) => Some(title.to_owned()),
        (true, false) => Some(desc.to_owned()),
        (false, false) => Some(format!("{title} — {desc}")),
    }
}

fn call_item_activate(
    bus: gio::DBusConnection,
    service: String,
    path: String,
    method: &'static str,
) {
    glib::spawn_future_local(async move {
        let _ = bus
            .call_future(
                Some(&service),
                &path,
                "org.kde.StatusNotifierItem",
                method,
                Some(&(0i32, 0i32).to_variant()),
                None,
                gio::DBusCallFlags::NONE,
                2000,
            )
            .await;
    });
}

// ---- com.canonical.dbusmenu popover --------------------------------------------------------------------------

fn open_dbus_menu(
    anchor: &gtk::Button,
    bus: gio::DBusConnection,
    service: String,
    menu_path: String,
) {
    let anchor = anchor.clone();
    glib::spawn_future_local(async move {
        // Notify the app before querying layout so dynamic menus (1Password, Discord) populate first.
        let _ = bus
            .call_future(
                Some(&service),
                &menu_path,
                "com.canonical.dbusmenu",
                "AboutToShow",
                Some(&(0i32,).to_variant()),
                None,
                gio::DBusCallFlags::NONE,
                1000,
            )
            .await;

        let empty: Vec<&str> = Vec::new();
        let Ok(reply) = bus
            .call_future(
                Some(&service),
                &menu_path,
                "com.canonical.dbusmenu",
                "GetLayout",
                Some(&(0i32, -1i32, empty).to_variant()),
                None,
                gio::DBusCallFlags::NONE,
                2000,
            )
            .await
        else {
            return;
        };

        if reply.n_children() < 2 {
            return;
        }
        let root = reply.child_value(1);
        let list = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .css_classes(["tray-menu-list"])
            .build();

        let popover = gtk::Popover::builder()
            .has_arrow(false)
            .autohide(true)
            .css_classes(["tray-menu"])
            .child(&list)
            .build();
        popover.set_parent(&anchor);
        popover.connect_closed(|p| p.unparent());

        populate_menu(&list, &root, &popover, &bus, &service, &menu_path, 0);
        if list.first_child().is_some() {
            popover.popup();
        } else {
            popover.unparent();
        }
    });
}

fn populate_menu(
    list: &gtk::Box,
    node: &glib::Variant,
    popover: &gtk::Popover,
    bus: &gio::DBusConnection,
    service: &str,
    menu_path: &str,
    depth: i32,
) {
    if node.n_children() < 3 {
        return;
    }
    let children = node.child_value(2);
    for child in children.iter() {
        let item = child.as_variant().unwrap_or(child);
        if item.n_children() < 3 {
            continue;
        }
        let id = item.child_value(0).get::<i32>().unwrap_or(0);
        let props_var = item.child_value(1);

        let mut visible = true;
        let mut enabled = true;
        let mut is_sep = false;
        let mut label = String::new();
        let mut toggle_state: Option<i32> = None;

        for entry in props_var.iter() {
            if entry.n_children() < 2 {
                continue;
            }
            let k = entry.child_value(0);
            let v = entry.child_value(1);
            let inner = v.as_variant().unwrap_or(v);
            match k.str() {
                Some("visible") => visible = inner.get::<bool>().unwrap_or(true),
                Some("enabled") => enabled = inner.get::<bool>().unwrap_or(true),
                Some("type") => is_sep = inner.str() == Some("separator"),
                Some("label") => {
                    if let Some(s) = inner.str() {
                        label = strip_mnemonic(s);
                    }
                }
                Some("toggle-state") => toggle_state = inner.get::<i32>(),
                _ => {}
            }
        }

        if !visible {
            continue;
        }
        if is_sep {
            let sep = gtk::Separator::builder()
                .orientation(gtk::Orientation::Horizontal)
                .css_classes(["tray-sep"])
                .build();
            list.append(&sep);
            continue;
        }
        if label.is_empty() {
            continue;
        }

        let display_label = match toggle_state {
            Some(1) => format!("✓ {label}"),
            _ => label,
        };
        let row = gtk::Label::builder()
            .label(&display_label)
            .xalign(0.0)
            .margin_start(depth * 12)
            .build();
        let btn = gtk::Button::builder()
            .child(&row)
            .sensitive(enabled)
            .css_classes(["tray-menu-row"])
            .build();

        let pop = popover.clone();
        let bus_c = bus.clone();
        let svc = service.to_owned();
        let mpath = menu_path.to_owned();
        btn.connect_clicked(move |_| {
            pop.popdown();
            let bus_c = bus_c.clone();
            let svc = svc.clone();
            let mpath = mpath.clone();
            glib::spawn_future_local(async move {
                let empty = "".to_variant();
                let _ = bus_c
                    .call_future(
                        Some(&svc),
                        &mpath,
                        "com.canonical.dbusmenu",
                        "Event",
                        Some(&(id, "clicked", empty, 0u32).to_variant()),
                        None,
                        gio::DBusCallFlags::NONE,
                        2000,
                    )
                    .await;
            });
        });
        list.append(&btn);

        // Render submenu children indented underneath if present.
        if item.child_value(2).n_children() > 0 && depth < 2 {
            populate_menu(list, &item, popover, bus, service, menu_path, depth + 1);
        }
    }
}

/// Strips GTK/Qt `_` mnemonics (`_Quit` -> `Quit`, `__` -> `_`).
fn strip_mnemonic(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '_' {
            if chars.peek() == Some(&'_') {
                out.push('_');
                chars.next();
            }
        } else {
            out.push(c);
        }
    }
    out
}
