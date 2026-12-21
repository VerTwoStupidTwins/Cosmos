//! niri's workspaces and windows, from its event stream on a thread of its own. Each change sends the bar a fresh
//! `NiriView`; if niri's socket goes away the thread tries again every two seconds.

use std::thread;
use std::time::Duration;

use niri_ipc::socket::Socket;
use niri_ipc::state::{EventStreamState, EventStreamStatePart};
use niri_ipc::{Action, Event, Request, WorkspaceReferenceArg};
use relm4::Sender;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NiriEvent {
    View(NiriView),
    Screenshot(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ws {
    pub id: u64,
    pub idx: u8,
    pub label: String,
    pub output: Option<String>,
    pub active: bool,
    pub focused: bool,
    pub urgent: bool,
    pub occupied: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct NiriView {
    /// Every workspace, by output and then index.
    pub workspaces: Vec<Ws>,
    /// The focused window's title, or empty.
    pub title: String,
}

impl NiriView {
    /// The workspaces on `output`; all of them if it's unknown or has none (niri names outputs as GDK does).
    pub fn workspaces_on(&self, output: Option<&str>) -> Vec<&Ws> {
        let on: Vec<&Ws> = self
            .workspaces
            .iter()
            .filter(|w| w.output.as_deref() == output)
            .collect();
        if on.is_empty() {
            self.workspaces.iter().collect()
        } else {
            on
        }
    }

    fn from_state(state: &EventStreamState) -> Self {
        let windows = &state.windows.windows;
        let mut workspaces: Vec<Ws> = state
            .workspaces
            .workspaces
            .values()
            .map(|w| Ws {
                id: w.id,
                idx: w.idx,
                label: w.name.clone().unwrap_or_else(|| w.idx.to_string()),
                output: w.output.clone(),
                active: w.is_active,
                focused: w.is_focused,
                urgent: w.is_urgent,
                occupied: windows.values().any(|win| win.workspace_id == Some(w.id)),
            })
            .collect();
        workspaces.sort_by(|a, b| (&a.output, a.idx).cmp(&(&b.output, b.idx)));
        let title = windows
            .values()
            .find(|w| w.is_focused)
            .and_then(|w| w.title.clone())
            .unwrap_or_default();
        NiriView { workspaces, title }
    }
}

pub fn follow<M: Send + 'static>(tx: Sender<M>, wrap: fn(NiriEvent) -> M) {
    thread::spawn(move || {
        loop {
            if let Err(e) = stream(&tx, wrap) {
                eprintln!("niri event stream: {e}");
            }
            thread::sleep(Duration::from_secs(2));
        }
    });
}

fn stream<M>(tx: &Sender<M>, wrap: fn(NiriEvent) -> M) -> std::io::Result<()> {
    let mut socket = Socket::connect()?;
    socket
        .send(Request::EventStream)?
        .map_err(std::io::Error::other)?;
    let mut next = socket.read_events();
    let mut state = EventStreamState::default();
    let mut last: Option<NiriView> = None;
    loop {
        let ev = next()?;
        if let Event::ScreenshotCaptured { path: Some(path) } = &ev {
            tx.emit(wrap(NiriEvent::Screenshot(path.clone())));
        }
        state.apply(ev);
        let view = NiriView::from_state(&state);
        if last.as_ref() != Some(&view) {
            tx.emit(wrap(NiriEvent::View(view.clone())));
            last = Some(view);
        }
    }
}

/// Focuses a workspace, on a connection of its own (the event stream's takes no requests) and off the UI thread.
pub fn focus_workspace(id: u64) {
    thread::spawn(move || {
        let result = Socket::connect().and_then(|mut s| {
            s.send(Request::Action(Action::FocusWorkspace {
                reference: WorkspaceReferenceArg::Id(id),
            }))
        });
        if let Err(e) = result {
            eprintln!("couldn't focus workspace {id}: {e}");
        }
    });
}

/// Steps up or down one workspace on the active output, off the UI thread.
pub fn focus_workspace_delta(up: bool) {
    thread::spawn(move || {
        let action = if up {
            Action::FocusWorkspaceUp {}
        } else {
            Action::FocusWorkspaceDown {}
        };
        let result = Socket::connect().and_then(|mut s| s.send(Request::Action(action)));
        if let Err(e) = result {
            eprintln!("couldn't step workspace: {e}");
        }
    });
}
