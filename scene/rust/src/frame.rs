//! Per-display cadence. Advance the phase on display ticks, never replay a backlog.
#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_tick_due(now: f64, interval: f64, tick: f64, next: *mut f64) -> bool {
    let Some(next) = (unsafe { next.as_mut() }) else {
        return false;
    };
    if !now.is_finite()
        || !interval.is_finite()
        || interval <= 0.0
        || !tick.is_finite()
        || tick <= 0.0
    {
        return false;
    }
    // Use the nearest display tick. A fixed tolerance drops a whole frame when ProMotion changes cadence.
    if now < *next - tick.min(interval) * 0.5 {
        return false;
    }
    if *next == 0.0 || now - *next >= interval * 0.5 {
        *next = now;
    }
    *next += interval;
    true
}

#[repr(C)]
#[derive(Debug, PartialEq)]
struct DisplayClock {
    rate: i64,
    share_input: bool,
    timed_present: bool,
}

#[unsafe(no_mangle)]
extern "C" fn lumen_display_clock(fps: u16, hz: i64, input: f64, scripted: bool) -> DisplayClock {
    if fps == 0 || hz < 1 {
        return DisplayClock {
            rate: 0,
            share_input: false,
            timed_present: false,
        };
    }
    // A fractional limit needs every refresh to alternate adjacent tick counts.
    let limit = i64::from(fps).min(hz);
    let mut rate = if hz % limit == 0 { limit } else { hz };
    let standard = input == 1.0 / 60.0;
    // Keep 60 Hz button edges even when the scene draws at 15, 20 or 30 FPS.
    if standard && scripted && hz % 60 == 0 && 60 % rate == 0 {
        rate = 60;
    }
    DisplayClock {
        rate,
        share_input: standard && (!scripted || rate % 60 == 0),
        // Early presentation causes short/long pairs. Slower links can add a refresh of input lag.
        timed_present: hz == 120 && matches!(fps, 60 | 120),
    }
}

#[test]
fn fractional_rates_do_not_accumulate_drift() {
    for (screen, fps) in [
        (60, 20),
        (120, 45),
        (120, 60),
        (120, 90),
        (120, 120),
        (75, 60),
    ] {
        let mut next = 0.0;
        let dt = 1.0 / f64::from(fps);
        let mut due = |t| unsafe { lumen_tick_due(t, dt, 1.0 / f64::from(screen), &mut next) };
        let frames = (0..screen * 10)
            .filter(|&i| due(1.0 + f64::from(i) / f64::from(screen)))
            .count();
        assert_eq!(frames, fps as usize * 10);
        assert!(due(30.0));
        assert!(!due(30.0 + dt / 4.0));
        assert!(!due(f64::NAN));
    }
}

#[test]
fn variable_refresh_and_fractional_frames_stay_even() {
    let mut next = 0.0;
    let mut due = |now, fps: f64, tick| unsafe { lumen_tick_due(now, 1.0 / fps, tick, &mut next) };
    for t in [1.0, 1.05, 1.095833, 1.145833, 1.20, 2.0] {
        assert!(due(t, 20.0, 0.05));
        assert!(!due(t, 20.0, 0.05));
    }
    assert!(!due(2.05, 20.0, f64::NAN));
    let frame = 1.0 / 120.0;
    let ticks: Vec<_> = (0..=16)
        .filter(|i| due(3.0 + f64::from(*i) * frame, 45.0, frame))
        .collect();
    assert_eq!(ticks, [0, 3, 5, 8, 11, 13, 16]);
}

#[test]
fn scripted_input_keeps_its_rate_without_a_second_timer_when_possible() {
    let clock = |fps, hz| lumen_display_clock(fps, hz, 1.0 / 60.0, true);
    for fps in [15, 20, 30, 60] {
        assert_eq!(
            clock(fps, 120),
            DisplayClock {
                rate: 60,
                share_input: true,
                timed_present: fps == 60
            }
        );
    }
    for fps in [45, 90, 120] {
        assert_eq!(
            clock(fps, 120),
            DisplayClock {
                rate: 120,
                share_input: true,
                timed_present: fps == 120
            }
        );
    }
    assert_eq!(
        clock(24, 120),
        DisplayClock {
            rate: 24,
            share_input: false,
            timed_present: false
        }
    );
    assert_eq!(
        clock(45, 60),
        DisplayClock {
            rate: 60,
            share_input: true,
            timed_present: false
        }
    );
    assert_eq!(clock(120, 60).rate, 60);
    assert!(!clock(60, 60).timed_present);
    assert!(lumen_display_clock(60, 120, 1.0 / 60.0, false).timed_present);
    assert!(!clock(30, 75).share_input);
    assert!(!clock(0, 120).share_input);
    assert!(!lumen_display_clock(60, 120, 1.0 / 90.0, true).share_input);
    let shader = lumen_display_clock(20, 120, 1.0 / 60.0, false);
    assert_eq!(
        shader,
        DisplayClock {
            rate: 20,
            share_input: true,
            timed_present: false
        }
    );
}
