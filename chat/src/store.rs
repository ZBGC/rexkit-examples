//! Chats on disk. Each has a directory with two files: `chat.json`, and `live.json` while the
//! agent is answering. Only the answering process writes either of them while `live.json` exists.

// `pub` alone fails another lint, `unreachable_pub`.
#![allow(clippy::redundant_pub_crate)]

use rexkit_block::process::home_dir;
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use std::{
    env, fs, io,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

/// An answering process updates `live.json` at least this often, in milliseconds.
pub(crate) const HEARTBEAT: u64 = 2000;

pub(crate) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |time| {
            u64::try_from(time.as_millis()).unwrap_or(u64::MAX)
        })
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum Agent {
    #[default]
    Claude,
    Antigravity,
}

impl Agent {
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Claude => "Claude",
            Self::Antigravity => "Antigravity",
        }
    }

    pub(crate) const fn next(self) -> Self {
        match self {
            Self::Claude => Self::Antigravity,
            Self::Antigravity => Self::Claude,
        }
    }
}

/// What the agent may do. It can't ask for permission from a chat, so there is no mode that would.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum Access {
    #[default]
    Read,
    Edit,
}

impl Access {
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Read => "Read only",
            Self::Edit => "Can edit files",
        }
    }

    pub(crate) const fn next(self) -> Self {
        match self {
            Self::Read => Self::Edit,
            Self::Edit => Self::Read,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Message {
    pub(crate) user: bool,
    pub(crate) text: String,
    /// How long the agent took.
    #[serde(default)]
    pub(crate) seconds: u64,
    #[serde(default)]
    pub(crate) failed: bool,
}

/// A model that an agent can use.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Model {
    /// What the agent's `--model` takes.
    pub(crate) id: String,
    pub(crate) name: String,
}

/// The last choices, which new chats start with.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct Choices {
    pub(crate) agent: Agent,
    claude: Option<Model>,
    antigravity: Option<Model>,
}

impl Choices {
    fn path() -> PathBuf {
        root().join("choices.json")
    }

    pub(crate) fn load() -> Self {
        read(&Self::path()).unwrap_or_default()
    }

    pub(crate) fn save(&self) -> io::Result<()> {
        write(&Self::path(), self)
    }

    /// The model last chosen for an agent, or `None` for its own default.
    pub(crate) const fn model(&mut self, agent: Agent) -> &mut Option<Model> {
        match agent {
            Agent::Claude => &mut self.claude,
            Agent::Antigravity => &mut self.antigravity,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Chat {
    pub(crate) agent: Agent,
    #[serde(default)]
    pub(crate) model: Option<Model>,
    pub(crate) access: Access,
    /// Where the agent runs.
    pub(crate) dir: PathBuf,
    /// The agent's own ID for the conversation, once it has one.
    pub(crate) session: Option<String>,
    pub(crate) messages: Vec<Message>,
}

impl Chat {
    pub(crate) fn title(&self) -> &str {
        let first = self.messages.first().map_or("New chat", |m| m.text.trim());
        first.lines().next().unwrap_or("New chat")
    }
}

/// An answer in progress.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Live {
    pub(crate) text: String,
    /// What the agent is doing, such as `Read main.rs`.
    pub(crate) activity: String,
    pub(crate) started: u64,
    pub(crate) updated: u64,
}

impl Live {
    /// Whether the answering process died without cleaning up.
    pub(crate) fn stalled(&self) -> bool {
        now_ms() > self.updated + 10 * HEARTBEAT
    }
}

/// Where all chats are kept.
pub(crate) fn root() -> PathBuf {
    let var = |name| {
        env::var_os(name)
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
    };
    var("REXKIT_CHAT_DIR").unwrap_or_else(|| {
        let base = if cfg!(windows) {
            var("LOCALAPPDATA")
        } else {
            var("XDG_DATA_HOME").or_else(|| home_dir().map(|home| home.join(".local/share")))
        };
        base.unwrap_or_else(env::temp_dir).join("rexkit-chat")
    })
}

pub(crate) fn read<T: DeserializeOwned>(path: &Path) -> Option<T> {
    serde_json::from_slice(&fs::read(path).ok()?).ok()
}

/// Replaces a file in one step, so that a reader never sees half of it.
pub(crate) fn write(path: &Path, value: &impl Serialize) -> io::Result<()> {
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    let partial = path.with_extension("new");
    fs::write(&partial, serde_json::to_vec(value)?)?;
    fs::rename(partial, path)
}

/// The files of one chat.
#[derive(Debug, Clone)]
pub(crate) struct Files(pub PathBuf);

impl Files {
    pub(crate) fn of(id: &str) -> Self {
        Self(root().join(id))
    }

    pub(crate) fn chat(&self) -> PathBuf {
        self.0.join("chat.json")
    }

    pub(crate) fn live(&self) -> PathBuf {
        self.0.join("live.json")
    }

    /// Its existence asks the answering process to stop.
    pub(crate) fn stop(&self) -> PathBuf {
        self.0.join("stop")
    }
}

/// The IDs of every chat, newest first. IDs are the time a chat was made.
pub(crate) fn ids() -> Vec<String> {
    let mut ids: Vec<String> = fs::read_dir(root())
        .into_iter()
        .flatten()
        .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
        .filter(|id| id.bytes().all(|b| b.is_ascii_digit()))
        .collect();
    ids.sort_unstable_by(|a, b| b.cmp(a));
    ids
}
