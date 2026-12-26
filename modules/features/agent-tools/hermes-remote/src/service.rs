// Only these local media applications have readiness probes we can check after a change.
use super::*;

pub fn manage(action: &str, unit: &str) -> Result<Response> {
    operate(
        std::fs::read_to_string("/proc/sys/kernel/hostname")?.trim(),
        action,
        unit,
        |args, who, seconds| {
            execute(
                &args.iter().map(|s| s.to_string()).collect::<Vec<_>>(),
                who,
                Duration::from_secs(seconds),
            )
        },
        || std::thread::sleep(Duration::from_secs(1)),
    )
}

fn operate(
    host: &str,
    action: &str,
    unit: &str,
    mut run: impl FnMut(&[&str], As, u64) -> Result<Ran>,
    mut wait: impl FnMut(),
) -> Result<Response> {
    if host != "nisaba" || !matches!(action, "start" | "stop" | "restart") {
        bail!("unsupported service request")
    }
    let url = match unit {
        "jellyfin.service" => "http://127.0.0.1:8096/health",
        "sonarr.service" => "http://127.0.0.1:8989/ping",
        "seerr.service" => "http://127.0.0.1:5055/api/v1/status",
        _ => bail!("unsupported service"),
    };
    let show = [
        "systemctl",
        "show",
        "-p",
        "Id,LoadState,ActiveState,SubState",
        "--",
        unit,
    ];
    let state = |r: Ran| -> Result<String> {
        let fields: std::collections::HashMap<_, _> =
            r.text.lines().filter_map(|l| l.split_once('=')).collect();
        if r.exit != Some(0)
            || r.cut
            || fields.get("Id") != Some(&unit)
            || fields.get("LoadState") != Some(&"loaded")
        {
            bail!("unit unavailable")
        }
        Ok(format!(
            "{}/{}",
            fields.get("ActiveState").context("missing state")?,
            fields.get("SubState").context("missing substate")?
        ))
    };
    let before = state(run(&show, As::Run, 3)?)?;
    let succeeded = run(&["systemctl", action, "--", unit], As::Root, 30)?.exit == Some(0);
    let mut verified = false;
    let mut after = String::new();
    let deadline = Instant::now() + Duration::from_secs(20);
    for attempt in 0..16 {
        if attempt > 0 {
            wait()
        }
        after = state(run(&show, As::Run, 3)?)?;
        if !succeeded {
            break;
        }
        verified = if action == "stop" {
            after == "inactive/dead"
        } else {
            after == "active/running"
                && run(
                    &[
                        "curl",
                        "-q",
                        "-s",
                        "--max-time",
                        "2",
                        "-o",
                        "/dev/null",
                        "-w",
                        "%{http_code}",
                        url,
                    ],
                    As::Run,
                    3,
                )
                .is_ok_and(|r| r.exit == Some(0) && r.text.trim() == "200")
        };
        if verified || Instant::now() >= deadline {
            break;
        }
    }
    Ok(finish(serde_json::json!({"before":before,"after":after,"action_succeeded":succeeded,"verified":verified}).to_string(),Some(0),false))
}

#[test]
fn only_one_mutation_even_when_unhealthy() {
    for (host, action, unit) in [
        ("lugh", "restart", "sonarr.service"),
        ("nisaba", "stop", "sshd.service"),
        ("nisaba", "enable", "sonarr.service"),
    ] {
        assert!(operate(host, action, unit, |_, _, _| panic!(), || {}).is_err());
    }
    for code in ["503", "200"] {
        let mut changes = 0;
        let r = operate(
            "nisaba",
            "restart",
            "sonarr.service",
            |args, who, _| {
                let text = match args {
                    ["systemctl", "show", ..] => {
                        "Id=sonarr.service\nLoadState=loaded\nActiveState=active\nSubState=running"
                    }
                    ["systemctl", "restart", "--", "sonarr.service"] if who == As::Root => {
                        changes += 1;
                        ""
                    }
                    ["curl", ..] => code,
                    _ => panic!(),
                };
                Ok(Ran {
                    exit: Some(0),
                    text: text.into(),
                    cut: false,
                })
            },
            || {},
        )
        .unwrap();
        assert_eq!(changes, 1);
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&r.output).unwrap()["verified"],
            code == "200"
        );
    }
}
