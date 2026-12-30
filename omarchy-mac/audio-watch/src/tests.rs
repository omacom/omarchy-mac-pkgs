use std::cell::{Cell, RefCell};

use super::*;
use crate::watch::{EXHAUSTED, MANUAL};

/// The audio stack, logind and the clocks as the watch sees them.
struct Fake {
    monotonic: f64,
    boottime: f64,
    active: bool,
    units: Units,
    healthy: Cell<bool>,
    wireplumber: Option<(u32, u64)>,
    cpu: f64,
    load: f64,
    /// What a repair answers, and whether audio is well after it.
    repair: (i32, bool),
    probes: Cell<u32>,
    repairs: RefCell<Vec<String>>,
    notices: RefCell<Vec<(String, usize)>>,
    said: RefCell<Vec<String>>,
}

impl System for Fake {
    fn monotonic(&self) -> f64 {
        self.monotonic
    }

    fn boottime(&self) -> f64 {
        self.boottime
    }

    fn session_active(&self) -> bool {
        self.active
    }

    fn units(&self) -> Units {
        self.units
    }

    fn wireplumber(&self) -> Option<Process> {
        self.wireplumber.map(|id| Process { id, cpu: self.cpu })
    }

    fn probe(&self) -> bool {
        self.probes.set(self.probes.get() + 1);
        self.healthy.get()
    }

    fn repair(&self, reason: &str, say: &mut dyn FnMut(&str)) -> i32 {
        self.repairs.borrow_mut().push(reason.into());
        say("a line from the repair");
        self.healthy.set(self.healthy.get() || self.repair.1);
        self.repair.0
    }

    fn notify(&self, headline: &str, _: &str, click: &[&str]) {
        self.notices
            .borrow_mut()
            .push((headline.into(), click.len()));
    }

    fn log(&self, message: &str) {
        self.said.borrow_mut().push(message.into());
    }
}

/// A login a minute ago, and all is well.
fn watch() -> Watch<Fake> {
    let mut watch = Watch::new(Fake {
        monotonic: 1000.0,
        boottime: 5000.0,
        active: true,
        units: Units::Active,
        healthy: Cell::new(true),
        wireplumber: Some((50, 10)),
        cpu: 0.0,
        load: 0.0,
        repair: (0, true),
        probes: Cell::default(),
        repairs: RefCell::default(),
        notices: RefCell::default(),
        said: RefCell::default(),
    });
    run_for(&mut watch, 60);
    watch
}

fn run_for(watch: &mut Watch<Fake>, seconds: u32) {
    for _ in 0..seconds / 10 {
        watch.step();
        watch.system.monotonic += TICK;
        watch.system.boottime += TICK;
        watch.system.cpu += watch.system.load * TICK;
    }
}

fn repairs(watch: &Watch<Fake>) -> usize {
    watch.system.repairs.borrow().len()
}

#[test]
fn a_healthy_stack_is_probed_twice_a_minute_and_left_alone() {
    let mut watch = watch();
    assert_eq!(
        watch.system.probes.get(),
        1,
        "the first half minute judges nothing"
    );
    run_for(&mut watch, 300);
    assert_eq!((watch.system.probes.get(), repairs(&watch)), (11, 0));
}

#[test]
fn a_hung_server_is_restarted_once_that_is_certain() {
    let mut watch = watch();
    watch.system.healthy.set(false);
    run_for(&mut watch, 30);
    assert_eq!(
        *watch.system.repairs.borrow(),
        ["the audio server stopped responding"]
    );
    assert_eq!(
        *watch.system.notices.borrow(),
        [("Audio restarted".into(), 0)]
    );
    watch.system.healthy.set(false);
    run_for(&mut watch, 20);
    assert_eq!(repairs(&watch), 1, "it settles before it is judged again");
}

#[test]
fn one_slow_answer_restarts_nothing() {
    let mut watch = watch();
    watch.system.healthy.set(false);
    while watch.system.probes.get() < 2 {
        run_for(&mut watch, 10);
    }
    watch.system.healthy.set(true);
    run_for(&mut watch, 120);
    assert_eq!(repairs(&watch), 0);
}

#[test]
fn a_repair_that_has_to_wait_is_tried_again_and_says_why_once() {
    let mut watch = watch();
    watch.system.healthy.set(false);
    watch.system.repair = (75, false);
    run_for(&mut watch, 300);
    assert!(repairs(&watch) > 20);
    assert_eq!(*watch.system.said.borrow(), ["a line from the repair"]);
    assert!(watch.system.notices.borrow().is_empty());
}

#[test]
fn a_spent_budget_is_told_once_until_audio_answers_again() {
    let mut watch = watch();
    watch.system.healthy.set(false);
    watch.system.repair = (EXHAUSTED, false);
    run_for(&mut watch, 600);
    assert_eq!(repairs(&watch), 1);
    assert_eq!(
        *watch.system.notices.borrow(),
        [("Audio is not responding".into(), MANUAL.len())]
    );
    watch.system.healthy.set(true);
    run_for(&mut watch, 120);
    watch.system.healthy.set(false);
    run_for(&mut watch, 60);
    assert_eq!(repairs(&watch), 2);
}

#[test]
fn nothing_is_judged_after_a_logout() {
    let mut watch = watch();
    watch.system.healthy.set(false);
    watch.system.active = false;
    run_for(&mut watch, 300);
    assert_eq!((watch.system.probes.get(), repairs(&watch)), (1, 0));
    assert_eq!(
        *watch.system.said.borrow(),
        ["Waiting: the login session is not active"]
    );
}

#[test]
fn stopped_audio_is_left_alone_and_a_failed_unit_is_not() {
    let mut watch = watch();
    watch.system.units = Units::Other;
    watch.system.healthy.set(false);
    run_for(&mut watch, 300);
    assert_eq!((watch.system.probes.get(), repairs(&watch)), (1, 0));
    watch.system.units = Units::Failed;
    run_for(&mut watch, 60);
    assert_eq!(
        watch.system.repairs.borrow()[0],
        "an audio service keeps failing"
    );
}

#[test]
fn a_suspend_forgets_old_failures() {
    let mut watch = watch();
    watch.system.healthy.set(false);
    while watch.system.probes.get() < 2 {
        run_for(&mut watch, 10);
    }
    watch.system.boottime += 8.0 * 3600.0;
    run_for(&mut watch, 30);
    assert_eq!(repairs(&watch), 0, "a resumed session settles first");
}

#[test]
fn a_busy_wireplumber_only_brings_the_next_probe_forward() {
    let mut watch = watch();
    let until_next = |watch: &mut Watch<Fake>| {
        let before = (watch.system.probes.get(), watch.system.monotonic);
        while watch.system.probes.get() == before.0 {
            run_for(watch, 10);
        }
        watch.system.monotonic - before.1
    };
    until_next(&mut watch);
    assert!((until_next(&mut watch) - 30.0).abs() < 0.1);
    watch.system.load = 1.0;
    // The load shows only once this one is due anyway. The next one comes early.
    assert!((until_next(&mut watch) - 30.0).abs() < 0.1);
    assert!(until_next(&mut watch) < 25.0);
    assert_eq!(repairs(&watch), 0);
    watch.system.wireplumber = Some((50, 99));
    assert!(
        (until_next(&mut watch) - 30.0).abs() < 0.1,
        "a replaced one starts a new sample"
    );
}

#[test]
fn states_are_read_from_systemd_and_logind() {
    for (states, want) in [
        ("active\nactive\nactive\n", Units::Active),
        ("active\nfailed\nactive\n", Units::Failed),
        ("active\ninactive\nactive\n", Units::Other),
        ("failed\nactivating\nactive\n", Units::Other),
        ("active\nactive\n", Units::Other),
        ("", Units::Other),
    ] {
        assert_eq!(units(states), want, "{states}");
    }
    assert!(is_active("yes\nactive\n"));
    assert!(!is_active("no\nclosing\n") && !is_active("yes\nclosing\n") && !is_active(""));
}

#[test]
fn a_process_is_read_from_its_stat() {
    let stat = "50 (wire) plumber) S 1 50 50 0 -1 4194560 9 0 0 0 250 50 0 0 20 0 8 0 1234 99 0";
    let found = process(50, stat).unwrap();
    assert_eq!(found.id, (50, 1234));
    assert!((found.cpu - 3.0).abs() < 1e-9);
    assert!(process(50, "50 (wireplumber) S 1").is_none() && process(50, "").is_none());
    let own = fs::read_to_string("/proc/self/stat").unwrap();
    assert!(process(std::process::id(), &own).is_some_and(|own| own.id.1 > 0));
}

#[test]
fn a_command_that_hangs_is_no_answer() {
    let limit = Duration::from_millis(200);
    assert_eq!(
        run(
            Command::new("sh").args(["-c", "echo $LC_ALL; exit 3"]),
            LIMIT
        ),
        Some((3, "C.UTF-8\n".into()))
    );
    assert_eq!(run(Command::new("sleep").arg("30"), limit), None);
    assert_eq!(
        run(
            Command::new("sh").args(["-c", "exec >&-; exec sleep 30"]),
            limit
        ),
        None
    );
    assert_eq!(run(&mut Command::new("/nonexistent"), limit), None);
}
