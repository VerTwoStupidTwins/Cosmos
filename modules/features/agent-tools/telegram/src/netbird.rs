//! Only the existing owner-checked callback path can pass a decision to the writer.
use super::*;
use std::io::Write;
use std::os::unix::net::UnixStream;

#[derive(Serialize, Deserialize)]
pub(super) struct Announcement {
    id: String,
    message: i64,
    text: String,
}

impl Announcement {
    fn matches(&self, query: &Value, id: &str, thread: Option<i64>) -> bool {
        let message = &query["message"];
        id == self.id
            && message["message_id"].as_i64() == Some(self.message)
            && thread.is_some()
            && message["message_thread_id"].as_i64() == thread
            && message["text"].as_str() == Some(self.text.as_str())
    }
}

#[derive(Deserialize)]
struct Update {
    id: String,
    text: String,
    status: String,
}

impl Bridge {
    async fn writer(&self, command: String) -> Result<Option<Update>> {
        let path = self
            .args
            .netbird_socket
            .clone()
            .context("NetBird approvals disabled")?;
        tokio::task::spawn_blocking(move || {
            let mut stream = UnixStream::connect(path)?;
            stream.set_read_timeout(Some(Duration::from_secs(3)))?;
            writeln!(stream, "{command}")?;
            Ok(serde_json::from_reader(stream)?)
        })
        .await?
    }

    pub(super) async fn netbird_press(&self, query: &Value, choice: &str, id: &str) -> Result<()> {
        let state = self.state.lock().await;
        if !matches!(choice, "nb-approve" | "nb-deny")
            || !state
                .netbird
                .as_ref()
                .is_some_and(|a| a.matches(query, id, state.approvals_topic))
        {
            bail!("Unrecognized NetBird approval message");
        }
        drop(state);
        let reply = self.writer(format!("{choice}:{id}")).await?;
        if !reply.is_some_and(|u| u.id == id && matches!(u.status.as_str(), "applying" | "denied"))
        {
            bail!("NetBird request no longer pending");
        }
        Ok(())
    }

    pub(super) async fn sync_netbird(&self, state: &mut State) -> Result<bool> {
        if self.args.netbird_socket.is_none() {
            return Ok(false);
        }
        let current = self.writer("poll".into()).await?;
        if let Some(previous) = &state.netbird {
            let outcome = match &current {
                Some(u) if u.id == previous.id => match u.status.as_str() {
                    "pending" | "applying" => return Ok(false),
                    result => result,
                },
                _ => "request closed, check live drift",
            };
            let edit = self
                .call(
                    "editMessageText",
                    json!({
                        "chat_id": self.chat.chat, "message_id": previous.message,
                        "text": format!("{}\n\nNetBird: {outcome}", previous.text),
                        "reply_markup": {"inline_keyboard": []},
                    }),
                )
                .await;
            // A deleted or already edited message must not block later approvals.
            if let Err(error) = edit {
                if current.as_ref().is_some_and(|u| u.id == previous.id) {
                    return Err(error);
                }
                eprintln!("Could not update the previous NetBird approval message");
            }
            state.netbird = None;
            return Ok(true);
        }
        let Some(u) = current.filter(|u| u.status == "pending") else {
            return Ok(false);
        };
        let thread = state.approvals_topic.context("No Approvals topic")?;
        let buttons = json!({"inline_keyboard": [[
            {"text":"Approve NetBird change","callback_data":format!("nb-approve:{}",u.id)},
            {"text":"Deny","callback_data":format!("nb-deny:{}",u.id)}
        ]]});
        let message = self.post(Some(thread), &u.text, Some(buttons)).await?;
        state.netbird = Some(Announcement {
            id: u.id,
            message,
            text: u.text,
        });
        Ok(true)
    }
}

#[test]
fn callback_is_bound_to_preview() {
    let sent = Announcement {
        id: "abc".into(),
        message: 9,
        text: "original".into(),
    };
    let mut query = json!({"message":{"message_id":9,"message_thread_id":3,"text":"original"}});
    assert!(sent.matches(&query, "abc", Some(3)));
    assert!(!sent.matches(&query, "old", Some(3)));
    assert!(!sent.matches(&query, "abc", Some(4)));
    query["message"]["text"] = json!("changed");
    assert!(!sent.matches(&query, "abc", Some(3)));
}
