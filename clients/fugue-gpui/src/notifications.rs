use fugue_protocol::Phase;
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    Working,
    Blocked,
    Error,
    Done,
}
impl Status {
    pub const ALL: [Self; 4] = [Self::Working, Self::Blocked, Self::Error, Self::Done];
    pub fn from_phase(phase: Phase) -> Option<Self> {
        Some(match phase {
            Phase::Working => Self::Working,
            Phase::Blocked => Self::Blocked,
            Phase::Error => Self::Error,
            Phase::Done => Self::Done,
            Phase::Idle => return None,
        })
    }
    pub fn name(self) -> &'static str {
        ["Working", "Blocked", "Error", "Done"][self as usize]
    }
    pub fn label(self) -> &'static str {
        [
            "Working Status",
            "Blocked Status",
            "Error Status",
            "Done Status",
        ][self as usize]
    }
    pub fn detail(self) -> &'static str {
        match self {
            Self::Working => "Shown when a program is busy or reports progress",
            Self::Blocked => "Shown when a program needs you to respond",
            Self::Error => "Shown when a program reports that something went wrong",
            Self::Done => "Shown when a program finishes a task",
        }
    }
    pub fn hint(self) -> &'static str {
        [
            "Search Working Status…",
            "Search Blocked Status…",
            "Search Error Status…",
            "Search Done Status…",
        ][self as usize]
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Tone {
    Attention,
    Warning,
    Error,
    Success,
    Ready,
    Loading,
    Tap,
}
impl Tone {
    pub const ALL: [Self; 7] = [
        Self::Attention,
        Self::Warning,
        Self::Error,
        Self::Success,
        Self::Ready,
        Self::Loading,
        Self::Tap,
    ];
    pub const LABELS: [&'static str; 7] = [
        "Attention", "Warning", "Error", "Success", "Ready", "Loading", "Tap",
    ];
    pub fn label(self) -> &'static str {
        Self::LABELS[self as usize]
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Channel {
    Tabs,
    Notifications,
    Badge,
    Sound,
}
impl Channel {
    pub const ALL: [Self; 4] = [Self::Tabs, Self::Notifications, Self::Badge, Self::Sound];
    pub fn label(self) -> &'static str {
        [
            "Show activity in tabs",
            "Show system notifications",
            "Badge Dock icon",
            "Play sound",
        ][self as usize]
    }
    pub fn short(self) -> &'static str {
        ["Tabs", "Notifications", "Dock Badge", "Sound"][self as usize]
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Policy {
    pub enabled: bool,
    pub channels: [bool; 4],
    pub tone: Tone,
}
impl Policy {
    pub fn sound_picker_visible(self) -> bool {
        self.enabled && self.channels[Channel::Sound as usize]
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Notifications {
    pub terminal_notifications: bool,
    pub include_idle_processes: bool,
    pub show_processes_in_activity: bool,
    pub position: u8,
    pub channels: [bool; 4],
    pub policies: [Policy; 4],
}
impl Default for Notifications {
    fn default() -> Self {
        let standard = Policy {
            enabled: true,
            channels: [true; 4],
            tone: Tone::Attention,
        };
        Self {
            terminal_notifications: true,
            include_idle_processes: true,
            show_processes_in_activity: true,
            position: 5,
            channels: [true; 4],
            policies: [
                Policy {
                    channels: [true, false, false, false],
                    tone: Tone::Loading,
                    ..standard
                },
                standard,
                Policy {
                    tone: Tone::Error,
                    ..standard
                },
                Policy {
                    tone: Tone::Success,
                    ..standard
                },
            ],
        }
    }
}
impl Notifications {
    pub fn policy(&self, status: Status) -> Policy {
        self.policies[status as usize]
    }
    pub fn enabled(&self, phase: Phase) -> bool {
        Status::from_phase(phase).is_some_and(|s| self.policy(s).enabled)
    }
    pub fn shows(&self, phase: Phase, channel: Channel) -> bool {
        self.channels[channel as usize]
            && Status::from_phase(phase).is_some_and(|s| {
                let p = self.policy(s);
                p.enabled && p.channels[channel as usize]
            })
    }
    pub fn toggle(&mut self, status: Option<Status>, channel: Option<Channel>) {
        let flag = match (status, channel) {
            (Some(s), None) => &mut self.policies[s as usize].enabled,
            (Some(s), Some(c)) => &mut self.policies[s as usize].channels[c as usize],
            (None, Some(c)) => &mut self.channels[c as usize],
            (None, None) => return,
        };
        *flag = !*flag;
    }
}

#[test]
fn status_channels_are_independent_and_persist() {
    let mut prefs = Notifications::default();
    assert!(!prefs.shows(Phase::Working, Channel::Sound));
    assert!(prefs.shows(Phase::Working, Channel::Tabs));
    prefs.toggle(Some(Status::Blocked), Some(Channel::Tabs));
    assert!(!prefs.shows(Phase::Blocked, Channel::Tabs));
    assert!(prefs.shows(Phase::Blocked, Channel::Badge));
    prefs.toggle(None, Some(Channel::Sound));
    assert!(!prefs.shows(Phase::Done, Channel::Sound));
    prefs.toggle(Some(Status::Done), None);
    assert!(!prefs.shows(Phase::Done, Channel::Badge));
    assert!(prefs.shows(Phase::Error, Channel::Tabs));
    assert_eq!(
        serde_json::from_str::<Notifications>(&serde_json::to_string(&prefs).unwrap()).unwrap(),
        prefs
    );
}

#[cfg(windows)]
fn audio(tone: Tone) -> Option<Vec<u8>> {
    use std::io::Read;
    // The Web Shell already packages all seven Mac sounds as AAC in MP4.
    let archive = include_bytes!("../../../shared/resources/WebTerminalAssets/fugue-sounds.bin.gz");
    let mut bytes = Vec::new();
    flate2::read::GzDecoder::new(&archive[..])
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.get(..4)? != b"FGSN" {
        return None;
    }
    let end = 8 + u32::from_le_bytes(bytes.get(4..8)?.try_into().ok()?) as usize;
    let header: std::collections::HashMap<String, [usize; 2]> =
        serde_json::from_slice(bytes.get(8..end)?).ok()?;
    let [offset, len] = header.get(&tone.label().to_lowercase()).copied()?;
    Some(bytes.get(end + offset..end + offset + len)?.to_vec())
}

#[cfg(windows)]
fn play_windows(tone: Tone) -> anyhow::Result<()> {
    use windows::{
        Media::{Core::MediaSource, Playback::MediaPlayer},
        Storage::Streams::{DataWriter, InMemoryRandomAccessStream},
    };
    thread_local! {static PLAYER: std::cell::RefCell<Option<MediaPlayer>> = const {std::cell::RefCell::new(None)};}
    let bytes = audio(tone).ok_or_else(|| anyhow::anyhow!("Missing activity sound"))?;
    let stream = InMemoryRandomAccessStream::new()?;
    let writer = DataWriter::new()?;
    writer.WriteBytes(&bytes)?;
    stream.WriteAsync(&writer.DetachBuffer()?)?.get()?;
    stream.Seek(0)?;
    let source = MediaSource::CreateFromStream(&stream, &"audio/mp4".into())?;
    let player = MediaPlayer::new()?;
    player.SetSource(&source)?;
    if let Some(old) = PLAYER.replace(Some(player.clone())) {
        let _ = old.Close();
    }
    player.Play()?;
    Ok(())
}

#[cfg(feature = "visual-tests")]
thread_local! {
    static PREVIEW: std::cell::Cell<Option<Tone>> = const { std::cell::Cell::new(None) };
}
#[cfg(feature = "visual-tests")]
pub fn take_preview() -> Option<Tone> {
    PREVIEW.take()
}

pub fn play(tone: Tone) {
    #[cfg(feature = "visual-tests")]
    PREVIEW.set(Some(tone));
    #[cfg(windows)]
    if !cfg!(feature = "visual-tests") {
        if let Err(e) = play_windows(tone) {
            tracing::warn!("Could not play activity sound: {e}");
        }
    }
}
#[cfg(windows)]
#[test]
fn bundled_sounds_have_mp4_headers() {
    for sound in Tone::ALL {
        assert_eq!(&audio(sound).unwrap()[4..8], b"ftyp");
    }
}
