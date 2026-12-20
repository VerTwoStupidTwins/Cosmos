//! Battery notifications from UPower, in place of poweralertd: one notification when the charger goes in or out
//! ("Plugged in · 79% · full in 1 h 20 min"), and warnings at 15, 10 and 5 % on battery, each once per discharge.
//! They all share one notification slot, so a new one replaces the last (plugging in clears a low warning).
//! It follows UPower's DisplayDevice, the battery as a whole; without one (a desktop) it just waits.

use std::collections::HashMap;
use std::pin::Pin;
use std::time::Duration;

use futures_util::StreamExt;
use zbus::zvariant::Value;
use zbus::{Connection, proxy};

#[proxy(
    interface = "org.freedesktop.UPower",
    default_service = "org.freedesktop.UPower",
    default_path = "/org/freedesktop/UPower"
)]
trait UPower {
    #[zbus(property)]
    fn on_battery(&self) -> zbus::Result<bool>;
}

#[proxy(
    interface = "org.freedesktop.UPower.Device",
    default_service = "org.freedesktop.UPower",
    default_path = "/org/freedesktop/UPower/devices/DisplayDevice"
)]
trait Device {
    #[zbus(property)]
    fn is_present(&self) -> zbus::Result<bool>;
    #[zbus(property)]
    fn percentage(&self) -> zbus::Result<f64>;
    #[zbus(property)]
    fn icon_name(&self) -> zbus::Result<String>;
    #[zbus(property)]
    fn time_to_empty(&self) -> zbus::Result<i64>;
    #[zbus(property)]
    fn time_to_full(&self) -> zbus::Result<i64>;
}

#[proxy(
    interface = "org.freedesktop.Notifications",
    default_service = "org.freedesktop.Notifications",
    default_path = "/org/freedesktop/Notifications"
)]
trait Notifications {
    #[allow(clippy::too_many_arguments)]
    fn notify(
        &self,
        app_name: &str,
        replaces_id: u32,
        app_icon: &str,
        summary: &str,
        body: &str,
        actions: &[&str],
        hints: HashMap<&str, Value<'_>>,
        expire_timeout: i32,
    ) -> zbus::Result<u32>;
}

/// Warning levels, highest first: (percent, summary, body ending, critical).
const LEVELS: [(u8, &str, &str, bool); 3] = [
    (15, "Battery low", "plug in soon", false),
    (10, "Battery very low", "plug in now", true),
    (
        5,
        "Battery almost empty",
        "the laptop will sleep soon",
        true,
    ),
];

struct Power<'a> {
    device: DeviceProxy<'a>,
    notifications: NotificationsProxy<'a>,
    /// The notification every message replaces; 0 until the first.
    slot: u32,
    /// The lowest level warned about in this discharge; 101 when none.
    warned: u8,
}

/// How long to let UPower's state, times, and USB-C PD handshakes settle before announcing a charger change.
const SETTLE: Duration = Duration::from_millis(1500);

impl Power<'_> {
    async fn percent(&self) -> Option<u8> {
        self.device
            .percentage()
            .await
            .ok()
            .map(|p| p.round().clamp(0.0, 100.0) as u8)
    }

    async fn send(&mut self, summary: &str, body: &str, critical: bool) {
        let icon = self.device.icon_name().await.unwrap_or_default();
        let mut hints = HashMap::new();
        hints.insert("urgency", Value::U8(if critical { 2 } else { 1 }));
        // Critical stays until dismissed; the rest go after a few seconds.
        let timeout = if critical { 0 } else { 6000 };
        match self
            .notifications
            .notify(
                "Power",
                self.slot,
                &icon,
                summary,
                body,
                &[],
                hints,
                timeout,
            )
            .await
        {
            Ok(id) => self.slot = id,
            // swaync restarting, say: this one is lost, the next will get through.
            Err(e) => eprintln!("couldn't send \"{summary}\": {e}"),
        }
    }

    async fn plugged(&mut self, on_battery: bool) {
        if on_battery {
            // If we unplugged already at a low-battery threshold, send the warning directly instead of flashing
            // "On battery" and immediately overwriting it in the same notification slot.
            if self.check_level().await {
                return;
            }
            let Some(percent) = self.percent().await else {
                return;
            };
            let left = self.device.time_to_empty().await.unwrap_or(0);
            let body = match duration(left) {
                Some(d) => format!("{percent}% · about {d} left"),
                None => format!("{percent}%"),
            };
            self.send("On battery", &body, false).await;
        } else {
            self.warned = 101;
            let Some(percent) = self.percent().await else {
                return;
            };
            let full = self.device.time_to_full().await.unwrap_or(0);
            let body = match duration(full) {
                Some(d) => format!("{percent}% · full in {d}"),
                None => format!("{percent}%"),
            };
            self.send("Plugged in", &body, false).await;
        }
    }

    /// Warns once for the lowest level the battery has reached since it last charged.
    async fn check_level(&mut self) -> bool {
        let Some(percent) = self.percent().await else {
            return false;
        };
        // The lowest level reached: LEVELS runs highest first, so search from the end.
        let reached = LEVELS
            .iter()
            .rev()
            .find(|(at, ..)| percent <= *at && *at < self.warned);
        if let Some(&(at, summary, ending, critical)) = reached {
            self.warned = at;
            self.send(summary, &format!("{percent}% left · {ending}"), critical)
                .await;
            return true;
        }
        false
    }
}

/// "1 h 20 min", "45 min"; None when UPower doesn't know yet (0).
fn duration(seconds: i64) -> Option<String> {
    if seconds <= 0 {
        return None;
    }
    let minutes = (seconds + 30) / 60;
    Some(match (minutes / 60, minutes % 60) {
        (0, m) => format!("{m} min"),
        (h, 0) => format!("{h} h"),
        (h, m) => format!("{h} h {m} min"),
    })
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> zbus::Result<()> {
    let system = Connection::system().await?;
    let session = Connection::session().await?;
    let upower = UPowerProxy::new(&system).await?;
    let device = DeviceProxy::new(&system).await?;

    if !device.is_present().await.unwrap_or(false) {
        // No battery: nothing to say, but stay up so the service doesn't look failed.
        std::future::pending::<()>().await;
    }

    let mut power = Power {
        device,
        notifications: NotificationsProxy::new(&session).await?,
        slot: 0,
        warned: 101,
    };

    let mut on_battery = upower.on_battery().await?;
    let mut reported = on_battery;
    let mut pending: Option<Pin<Box<tokio::time::Sleep>>> = None;
    let mut charger = upower.receive_on_battery_changed().await;
    let mut level = power.device.receive_percentage_changed().await;
    // The streams may start with the current values; the loop ignores those (the charger value matches, and a level
    // is only warned about once).
    if on_battery {
        power.check_level().await;
    }

    loop {
        tokio::select! {
            Some(change) = charger.next() => {
                let now = change.get().await?;
                if now != on_battery {
                    on_battery = now;
                    pending = Some(Box::pin(tokio::time::sleep(SETTLE)));
                }
            }
            () = async {
                match pending.as_mut() {
                    Some(sleep) => sleep.await,
                    None => std::future::pending().await,
                }
            } => {
                pending = None;
                if let Ok(now) = upower.on_battery().await {
                    on_battery = now;
                }
                if on_battery != reported {
                    reported = on_battery;
                    power.plugged(on_battery).await;
                }
            }
            Some(_) = level.next() => {
                if on_battery {
                    power.check_level().await;
                }
            }
            // UPower went away; systemd starts this again.
            else => return Err(zbus::Error::Failure("UPower's signals ended".into())),
        }
    }
}
