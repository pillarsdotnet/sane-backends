# sane-backends

Work on the `sane-backends` file-descriptor leaks, and a local build for the
fleet until Ubuntu ships a release that carries the upstream fix.

## Issue 788 is already fixed upstream

[Issue 788](https://gitlab.com/sane-project/backends/-/issues/788) — descriptors
leaking across `sane_init()`/`sane_exit()` cycles — was fixed on master by
[`5419332a`](https://gitlab.com/sane-project/backends/-/commit/5419332a404d3cf65ded7a6c0e7b63e5c7d60aec)
, "backend: release USB resources on sane_exit", **on 2026-12-14**. It is in no
release tag, so Ubuntu's `1.4.0-1ubuntu2` does not have it.

The diagnosis here was reached independently and matches: `sane_exit()` in the
`dll` backend calls each backend's exit function and then `dlclose()`s the
library, so a backend that calls `sanei_usb_init()` without a matching
`sanei_usb_exit()` has its static `sanei_usb_ctx` destroyed by the unload with
`libusb_exit()` never having run. The `eventfd` and `timerfd` that
`libusb_init()` created then stay open with nothing pointing at them.
`sanei_usb` is compiled into each backend separately, which is why the leak
scales with the number of enabled backends.

In `1.4.0`, **41 source files call `sanei_usb_init()` with no
`sanei_usb_exit()`** anywhere in their backend — against a measured +41
`eventfd` and +41 `timerfd` per cycle. Upstream's fix touches **exactly 41
files**. That correspondence is what confirms the diagnosis rather than merely
fitting it.

## Measured

`leak-repro.c` loops `sane_init()`, `sane_get_devices()`, `sane_exit()` and
counts the process's descriptors by kind. No scanner and no `sane_open()` are
needed — enumeration alone leaks.

    gcc -O1 -o leak-repro leak-repro.c -lsane
    SANE_CONFIG_DIR=/path/to/conf ./leak-repro 10 [dump]

Ten cycles:

| build | backends | eventfd+timerfd | camera residual | total |
|---|---|---|---|---|
| Ubuntu `1.4.0-1ubuntu2` | 92 | 82/cycle | 4/cycle | 86.2 |
| the same, plus the superseded patch below | 92 | 0 | 4/cycle | 4.0 |
| **upstream master, pristine** | 82 | **0** | 4/cycle | 4.0 |
| upstream master, pristine | 78 | 0 | 0 | **0.0** |

## What is still broken on master

The residual is a **separate, still-unfixed** bug, and it is four backends,
each leaking exactly 1 descriptor per cycle measured independently:

| backend | what it strands |
|---|---|
| `dc210`, `dc240`, `dc25` | one `/dev/ttyS0` per cycle |
| `gphoto2` | one `gphoto2.conf` per cycle |

**`dc210.c` has an empty `sane_exit(void) { }`** while `sane_init()` reaches
`init_dc210()`, which opens the serial port (`dc210.c:337`). Nothing ever
closes it. `dc240` and `dc25` have the same shape.

**`gphoto2.c` returns from inside its config-reading loop.** `sanei_config_open`
at line 682 is matched by `fclose` at 847 on the normal path only; five
`return SANE_STATUS_INVAL` statements in between skip it. Line 761 is the one
that fires here, because the shipped config defaults to
`port=serial:/dev/ttyd1`, which exists on no current machine:

    init_gphoto2: error: serial:/dev/ttyd1 is not a valid gphoto2 port.

Unlike the sibling paths at 727, 733 and 744, that one frees nothing, so it
leaks the `gp_port_info_list` as well as `fp`.

### Fixed, and measured on master

`debian/patches/fix-camera-backend-fd-leaks.patch` is the fix, developed and
tested against master at `0716533a`. With the same 82 backends enabled: **0
descriptors over 20 cycles**, against 4 a cycle before, and each of the four
backends measured individually at 0.

**Closing the fd in `sane_exit()` alone does not work**, which is the part
worth knowing. `dll.c` calls a backend's exit function only `if (be->inited)`,
and these backends fail `sane_init()` precisely when no camera is attached — so
their `sane_exit()` is never reached, the descriptor is stranded, and the
following `dlclose()` orphans it. The failure paths inside the init functions
have to close it themselves. `sane_exit()` is fixed too, for the case where
`sane_init()` succeeds and the client only enumerates.

The fd holders are initialised to `-1`, reset to `-1` after every close, and
each close is guarded on `>= 0`. Without that, a zero-initialised holder would
make `sane_exit()` close descriptor 0 — the caller's **stdin** — when
`sane_init()` failed before `open()`, and dc25's `sane_close()` could
double-close.

Not yet submitted upstream.

## The superseded patch

`debian/patches/superseded/fix-788-release-libusb-on-unload.patch` fixed 788
centrally instead, with a library destructor in `sanei/sanei_usb.c` that runs
at `dlclose` and calls the existing `sanei_usb_exit()`. It works — it took
`1.4.0` from 86.2 to 4.0 a cycle, verified by `FINI_ARRAYSZ` growing from 8 to
16 bytes in each backend — and it is kept only as a record.

It is not the fix to carry. Upstream chose the per-backend route two days
before this was written, and a local build should match upstream rather than
diverge from it on a bug upstream has already closed.

## What it means for AirSane

`airsaned` reloads on hotplug, so this leak was what kept killing it — seven
core dumps on one host between 2026-11-29 and 2026-12-10, five with the
`EMFILE` signature. It carries an opt-in `--persistent-sane-init`
([PR 155](https://github.com/SimulPiscator/AirSane/pull/155)) that sidesteps
the leak by not cycling SANE at all.

With the leak fixed in `sane-backends`, that option is no longer needed for
this purpose. Measured in `airsaned`'s real reload path, 10 reloads, option
**off**: 17.2 a reload on stock `1.4.0`, 0.8 with the leak fixed, and 0.0 with
the four camera backends also out.

That matters beyond tidiness. The option carries a real risk, because AirSane
issue 149 is a Canon DR-2010C that bands and discolours every scan after the
first unless `sane_exit()` runs between scans. Fixing the leak properly lets
the estate leave the option off and keep upstream's behaviour.
