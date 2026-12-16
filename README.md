# sane-backends

A local build of Ubuntu's `sane-backends` carrying one patch: a fix for
[`sane-backends` issue 788](https://gitlab.com/sane-project/backends/-/issues/788),
the file-descriptor leak across `sane_init()`/`sane_exit()` cycles.

## What leaks, and why

`sane_exit()` in the `dll` backend calls every loaded backend's own exit
function and then `dlclose()`s the library. Of the 45 backends that call
`sanei_usb_init()`, only **4 ever call `sanei_usb_exit()`**. For the other 41
the unload destroys the static `sanei_usb_ctx` without `libusb_exit()` having
run, so the `eventfd` and the `timerfd` that `libusb_init()` created stay open
for the life of the process with nothing left pointing at them.

A client that loops `sane_init()`/`sane_exit()` — a server that re-enumerates
on every hotplug event, for instance — therefore strands two descriptors per
USB-capable backend per cycle, until `socket()` returns `EMFILE`.

`sanei_usb` is compiled into each backend separately, so each has its own
context and its own copy of the counter. That is what makes the leak scale with
the number of enabled backends rather than being a single one-off.

## The fix

A library destructor in `sanei/sanei_usb.c`, which runs at `dlclose` — exactly
the moment the state would otherwise be orphaned. It forces the use count to 1
and calls the existing `sanei_usb_exit()`, so cleanup runs once however
unbalanced a backend's own calls were, and a backend that already called
`sanei_usb_exit()` is left alone.

One change rather than 41, and it covers any backend added later.

## Measured

`leak-repro.c` is the harness: it loops `sane_init()`, `sane_get_devices()`,
`sane_exit()` and counts the process's descriptors by kind. No scanner and no
`sane_open()` are needed — enumeration alone leaks.

    gcc -O1 -o leak-repro leak-repro.c -lsane
    SANE_CONFIG_DIR=/path/to/conf ./leak-repro 10

Ten cycles, 92 backends enabled:

| | per cycle | eventfd after 10 | timerfd after 10 |
|---|---|---|---|
| stock `1.4.0-1ubuntu2` | 86.2 | 411 | 410 |
| patched | 4.0 | **0** | **0** |
| patched, 4 camera backends removed | **0.0** | 0 | 0 |

The 41 `eventfd` and 41 `timerfd` a cycle are exactly the 41 backends that
never call `sanei_usb_exit()`.

## The residual is a different bug

The 4.0 a cycle that survives the patch is **not** issue 788. It is `dc210`,
`dc240`, `dc25` and `gphoto2` — obsolete camera backends — opening serial
ports while enumerating and not closing them: over 40 reloads `/dev/ttyS0` went
from 3 descriptors to 39 and `gphoto2.conf` from 1 to 13. They are the only
backends on this system whose libraries even mention a serial device. Remove
exactly those four and the leak is zero.

## What it means for AirSane

`airsaned` reloads on hotplug, so it was the thing this leak was killing —
seven core dumps on one host between 2026-11-29 and 2026-12-10, five with the
`EMFILE` signature. It carries an opt-in `--persistent-sane-init`
([PR 155](https://github.com/SimulPiscator/AirSane/pull/155)) that avoids the
leak by not cycling SANE at all.

With this patch installed, that option is no longer needed to avoid the leak.
Measured in `airsaned`'s real reload path, 10 reloads, option **off**:

| | per reload |
|---|---|
| stock libsane | 17.2 |
| patched | 0.8 |
| patched, camera backends removed | **0.0** |

That matters beyond tidiness: the option carries a real risk, because AirSane
issue 149 is a Canon DR-2010C that bands and discolours every scan after the
first unless `sane_exit()` runs between scans. Fixing the leak in
`sane-backends` means the estate can leave the option off and keep upstream's
behaviour.
