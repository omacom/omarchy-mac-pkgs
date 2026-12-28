//! Watches audio for the whole session, as `omarchy-audio-watchdog.service`.
//!
//! `omarchy-audio-watchdog --repair` does the rare restart, for this and for the
//! microphone mapper, so that both share one lock and budget.

mod watch;

use std::env;
use std::fs;
use std::io::{BufRead, BufReader, Read};
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use watch::{Process, System, TICK, Units, Watch};

const SERVICES: [&str; 3] = [
    "pipewire.service",
    "pipewire-pulse.service",
    "wireplumber.service",
];
const LIMIT: Duration = Duration::from_secs(10);
const PROBE_LIMIT: Duration = Duration::from_secs(5);
/// `SC_CLK_TCK`, which is 100 on every Linux that Macs run.
const TICKS: f64 = 100.0;

struct Computer {
    started: Instant,
    pulse: String,
    session: String,
}

/// Exit code and output, or none when the command hung or could not run at all.
fn run(command: &mut Command, limit: Duration) -> Option<(i32, String)> {
    let deadline = Instant::now() + limit;
    let mut child = command
        .env("LC_ALL", "C.UTF-8")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let mut stdout = child.stdout.take()?;
    let (sender, receiver) = mpsc::channel();
    thread::spawn(move || {
        let mut text = Vec::new();
        let _ = stdout.read_to_end(&mut text);
        let _ = sender.send(text);
    });
    let text = receiver.recv_timeout(limit).ok();
    loop {
        if let Some(status) = child.try_wait().ok()? {
            return Some((
                status.code().unwrap_or(-1),
                String::from_utf8_lossy(&text?).into_owned(),
            ));
        }
        if text.is_none() || Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return None;
        }
        thread::sleep(Duration::from_millis(2));
    }
}

fn output(command: &mut Command) -> Option<String> {
    run(command, LIMIT)
        .filter(|(code, _)| *code == 0)
        .map(|(_, text)| text)
}

/// Whether `loginctl` calls the session active, and not one that is closing.
fn is_active(state: &str) -> bool {
    state.split_whitespace().eq(["yes", "active"])
}

fn units(states: &str) -> Units {
    let states: Vec<&str> = states.split_whitespace().collect();
    if states == ["active"; SERVICES.len()] {
        Units::Active
    } else if states.contains(&"failed")
        && states
            .iter()
            .all(|state| ["active", "failed"].contains(state))
    {
        Units::Failed
    } else {
        Units::Other
    }
}

/// From a `/proc/PID/stat`, where the name can hold spaces and brackets.
fn process(id: u32, stat: &str) -> Option<Process> {
    let fields: Vec<&str> = stat.rsplit_once(')')?.1.split_whitespace().collect();
    let ticks = |index: usize| fields.get(index)?.parse::<u32>().ok().map(f64::from);
    Some(Process {
        id: (id, fields.get(19)?.parse().ok()?),
        cpu: (ticks(11)? + ticks(12)?) / TICKS,
    })
}

impl System for Computer {
    fn monotonic(&self) -> f64 {
        self.started.elapsed().as_secs_f64()
    }

    fn boottime(&self) -> f64 {
        let uptime = fs::read_to_string("/proc/uptime").unwrap_or_default();
        // Without it, as if there was no suspend.
        uptime
            .split(' ')
            .next()
            .and_then(|seconds| seconds.parse().ok())
            .unwrap_or_else(|| self.monotonic())
    }

    /// Only this login's own session counts: at logout the greeter owns the sound cards.
    fn session_active(&self) -> bool {
        let mut show = Command::new("loginctl");
        show.args([
            "show-session",
            &self.session,
            "-p",
            "Active",
            "-p",
            "State",
            "--value",
        ]);
        !self.session.is_empty() && output(&mut show).is_some_and(|state| is_active(&state))
    }

    /// Probing a stopped server would even socket-activate it.
    fn units(&self) -> Units {
        let answer = run(
            Command::new("systemctl")
                .args(["--user", "is-active"])
                .args(SERVICES),
            LIMIT,
        );
        units(&answer.unwrap_or_default().1)
    }

    fn wireplumber(&self) -> Option<Process> {
        let mut show = Command::new("systemctl");
        show.args([
            "--user",
            "show",
            "-p",
            "MainPID",
            "--value",
            "wireplumber.service",
        ]);
        let pid = output(&mut show)?
            .trim()
            .parse()
            .ok()
            .filter(|pid| *pid != 0)?;
        process(pid, &fs::read_to_string(format!("/proc/{pid}/stat")).ok()?)
    }

    /// pipewire-pulse answers only while `PipeWire` and `WirePlumber` both serve it.
    fn probe(&self) -> bool {
        let answer = run(
            Command::new("pactl")
                .arg("info")
                .env("PULSE_SERVER", &self.pulse),
            PROBE_LIMIT,
        );
        answer.is_some_and(|(code, _)| code == 0)
    }

    fn repair(&self, reason: &str, say: &mut dyn FnMut(&str)) -> i32 {
        let mut repair = Command::new("omarchy-audio-watchdog");
        repair
            .args(["--repair", "stack", "--reason", reason])
            .stdin(Stdio::null())
            .stderr(Stdio::piped());
        let mut child = match repair.spawn() {
            Ok(child) => child,
            Err(error) => {
                say(&format!(
                    "Not restarting audio: omarchy-audio-watchdog: {error}"
                ));
                return 1;
            }
        };
        if let Some(stderr) = child.stderr.take() {
            BufReader::new(stderr)
                .lines()
                .map_while(Result::ok)
                .for_each(|line| say(&line));
        }
        child
            .wait()
            .ok()
            .and_then(|status| status.code())
            .unwrap_or(1)
    }

    fn notify(&self, headline: &str, body: &str, click: &[&str]) {
        let mut send = Command::new("omarchy-notification-send");
        send.args(["-g", "\u{f057e}", "-u", "normal", headline, body]);
        if !click.is_empty() {
            send.arg("--exec").args(click);
        }
        send.stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0);
        if let Ok(mut child) = send.spawn() {
            thread::spawn(move || child.wait());
        }
    }

    fn log(&self, message: &str) {
        eprintln!("{message}");
    }
}

fn main() {
    let variable = |name| env::var(name).unwrap_or_default();
    if variable("OMARCHY_PATH").is_empty() {
        eprintln!("OMARCHY_PATH is not set; the Omarchy session environment is missing");
        return;
    }
    let mut watch = Watch::new(Computer {
        started: Instant::now(),
        pulse: format!("unix:{}/pulse/native", variable("XDG_RUNTIME_DIR")),
        session: variable("XDG_SESSION_ID"),
    });
    loop {
        watch.step();
        thread::sleep(Duration::from_secs_f64(TICK));
    }
}

#[cfg(test)]
mod tests;
