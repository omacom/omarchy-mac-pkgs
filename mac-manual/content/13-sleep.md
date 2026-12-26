---
title: Battery and sleep
description: What a closed lid costs on a Mac running Omarchy today, how to see it, and when to shut down instead.
---

Close the lid to suspend the Mac and open it to return to the desktop. In light sleep, the Mac can draw much more power than it does under macOS.

## What sleep costs today

In light sleep, also called suspend-to-idle (`s2idle`), the desktop stops and the CPUs idle, but much of the chip stays powered. On a 14" M1 Pro this can draw about 2 W with the lid closed, enough to drain a full battery in about a day.

Some Macs also offer deep sleep. Even with `deep` selected, the Mac can fall back to light sleep. See [Hardware support]({{page:hardware}}) for how to check what happened on your Mac.

## When to shut down

If your Mac uses light sleep and will be unplugged overnight or longer, shut it down. Omarchy does not hibernate the Mac when the battery runs low. Some Macs support a timed wake, but the wake alarm alone does not shut the Mac down. If the battery runs flat, you will need a charger to start it again.

## Seeing what sleep used

When the Mac suspends and resumes, `omarchy-mac` records the battery's stored energy and the time, and keeps one line per sleep in `/var/lib/omarchy-mac/sleep-cost.log`. The time comes from the clock that counts suspended time, checked against the wall clock. A Mac that runs out of battery before resuming leaves no record of that sleep. A sleep is not counted when a charger was connected, the battery was charging, a reading is missing or the two clocks disagree.

After a counted sleep of half an hour or more, the first unlock shows what it used:

> Suspend used 14.8 Wh over 7.5 h. Overnight suspend can substantially drain this Mac.

Sleeps since the last unlock add up, so a quick look at the lock screen in the morning does not hide the night. To stop the notice, run `systemctl --user mask --now omarchy-sleep-cost.service`. To stop the recording as well, add `NoExtract = usr/lib/systemd/system-sleep/omarchy-mac-sleep-cost` under `[options]` in `/etc/pacman.conf`, delete `/usr/lib/systemd/system-sleep/omarchy-mac-sleep-cost`, and the next updates leave it out.

## The power report

`omarchy power report` shows, in one place:

- The battery's charge and the draw now. Unplug the charger to measure the full draw. A weak charger can leave the battery supplying part of it.
- Whether the adapter and each USB-C port are supplying power.
- The kernel and the active power profile. On supported Omarchy runtimes the profile can set a CPU frequency floor even when the platform driver is a placeholder.
- Each CPU cluster's frequency range and current limit, and the CPU idle states.
- Whether the power management processor (PMP) driver is bound. The kernel carries it, but it is off unless the device tree enables it.
- The sleep states the kernel offers, and what the last sleep used.
- The processes that used the CPU over a 10-second sample (`--sample` changes it). This is activity, as a share of one core, not power: a process near the top costs battery, but the report cannot say how much.

Attach its output when you [report a problem]({{page:hardware}}#reporting-a-problem) with battery life.
