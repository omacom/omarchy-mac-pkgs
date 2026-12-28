//! When audio is restarted: the `Watch` of `bin/omarchy-audio-watchdog`, rule for rule.

pub const TICK: f64 = 10.0;
const PROBE_INTERVAL: f64 = 30.0;
const BUSY: f64 = 0.9;
const BUSY_FOR: f64 = 20.0;
const SETTLE: f64 = 30.0;
const RESUME_JUMP: f64 = 5.0;
const HEALTHY_PROBES: u32 = 2;
/// The `--repair` exit code once audio was restarted often enough.
pub const EXHAUSTED: i32 = 76;

/// The click runs from the shell, which the repair stops: a unit of its own.
pub const MANUAL: [&str; 8] = [
    "systemd-run",
    "--user",
    "--quiet",
    "--collect",
    "omarchy-audio-watchdog",
    "--repair",
    "stack",
    "--manual",
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Units {
    /// All run.
    Active,
    /// One gave up: a crash loop hit its start limit.
    Failed,
    /// Stopped, masked or (re)starting: the user's choice or systemd's job.
    Other,
}

/// A process: its ID, its start in ticks since boot, and its CPU seconds so far.
#[derive(Clone, Copy)]
pub struct Process {
    pub id: (u32, u64),
    pub cpu: f64,
}

/// What the watch sees and does.
pub trait System {
    /// Seconds, without the time in suspend.
    fn monotonic(&self) -> f64;
    /// Seconds, with the time in suspend.
    fn boottime(&self) -> f64;
    fn session_active(&self) -> bool;
    fn units(&self) -> Units;
    fn wireplumber(&self) -> Option<Process>;
    /// Whether the audio server answers.
    fn probe(&self) -> bool;
    /// The exit code of `--repair stack`, which says each line it prints.
    fn repair(&self, reason: &str, say: &mut dyn FnMut(&str)) -> i32;
    fn notify(&self, headline: &str, body: &str, click: &[&str]);
    fn log(&self, message: &str);
}

pub struct Watch<S> {
    pub system: S,
    offset: Option<f64>,
    settle_until: f64,
    failures: u32,
    healthy: u32,
    stuck: bool,
    next_probe: f64,
    busy: Option<f64>,
    /// `WirePlumber` at the last look, and when that was.
    sample: Option<(Process, f64)>,
    said: String,
}

/// A declined repair is retried every probe; say each reason once.
fn say(system: &impl System, said: &mut String, message: &str) {
    if message != said {
        system.log(message);
        message.clone_into(said);
    }
}

impl<S: System> Watch<S> {
    pub fn new(system: S) -> Self {
        Self {
            offset: None,
            settle_until: system.monotonic() + SETTLE,
            failures: 0,
            healthy: 0,
            stuck: false,
            next_probe: 0.0,
            busy: None,
            sample: None,
            said: String::new(),
            system,
        }
    }

    /// Forgets what it saw, and judges nothing for a while.
    fn settle(&mut self) {
        self.failures = 0;
        self.busy = None;
        self.sample = None;
        self.settle_until = self.system.monotonic() + SETTLE;
    }

    /// Only one of the two clocks runs in suspend: a jump between them is a resume,
    /// and whatever was seen before it is stale.
    fn resumed(&mut self) -> bool {
        let offset = self.system.boottime() - self.system.monotonic();
        self.offset
            .replace(offset)
            .is_some_and(|before| offset - before > RESUME_JUMP)
    }

    fn wireplumber_busy(&mut self, now: f64) -> bool {
        let process = self.system.wireplumber();
        let before = std::mem::replace(&mut self.sample, process.map(|process| (process, now)));
        if let (Some(process), Some((before, at))) = (process, before)
            && process.id == before.id
            && now > at
            && (process.cpu - before.cpu) / (now - at) >= BUSY
        {
            return now - *self.busy.get_or_insert(at) >= BUSY_FOR;
        }
        self.busy = None;
        false
    }

    /// One look, every `TICK` seconds.
    pub fn step(&mut self) {
        if self.resumed() {
            self.settle();
        }
        if !self.system.session_active() {
            say(
                &self.system,
                &mut self.said,
                "Waiting: the login session is not active",
            );
            return self.settle();
        }
        let units = self.system.units();
        if units == Units::Other {
            return self.settle();
        }
        let now = self.system.monotonic();
        if now < self.settle_until {
            self.wireplumber_busy(now);
            return;
        }
        if units == Units::Active {
            // A busy WirePlumber is only a reason to look sooner, never to restart: its
            // DSP threads legitimately use CPU.
            if now < self.next_probe && !self.wireplumber_busy(now) {
                return;
            }
            if self.system.probe() {
                self.failures = 0;
                self.busy = None;
                self.healthy += 1;
                self.stuck &= self.healthy < HEALTHY_PROBES;
                self.next_probe = now + PROBE_INTERVAL;
                return;
            }
        }
        self.healthy = 0;
        self.failures += 1;
        self.next_probe = now + TICK;
        // One slow answer is no hang. And once the budget is spent the user has been
        // told; only an answering server resets that.
        if self.failures < 2 || self.stuck {
            return;
        }
        let reason = match units {
            Units::Active => "the audio server stopped responding",
            _ => "an audio service keeps failing",
        };
        let (system, said) = (&self.system, &mut self.said);
        match system.repair(reason, &mut |line| say(system, said, line)) {
            0 => {
                self.system.notify(
                    "Audio restarted",
                    "Sound stopped responding and was restarted",
                    &[],
                );
                self.settle();
            }
            EXHAUSTED => {
                self.stuck = true;
                self.system
                    .notify("Audio is not responding", "Click to restart audio", &MANUAL);
            }
            _ => {}
        }
    }
}
