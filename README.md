# sane-backends

Builds `libsane` for the fleet from a pinned upstream commit, because the
descriptor leaks that killed `airsaned` on the scanner host are fixed on upstream
master and in no release Ubuntu ships.

The pin is in `.forgejo/upstream.conf`: a full
40-character SHA, never a branch or a tag, verified by
[`debian/orig-source.sh`](debian/orig-source.sh) before it packs a tarball.
The tarball is reproducible **across machines**, which took one correction to
be true: `git` records only the executable bit, so a checkout's modes come
from the caller's umask, and an archive built under 002 differed from the CI
container's 022 in every member while listing identical files. `--mode=go-w`
normalises both to git's canonical 644 and 755. Two runs on one machine had
agreed before that, which proved only that the archive does not depend on
when it was built. The
packaging is Ubuntu's `sane-backends 1.4.0-1ubuntu2` with six patches dropped
that no longer apply to master. A push to `main` builds and uploads four
`.deb` files - `libsane1`, `libsane-common`, `libsane-dev`, `sane-utils` - to
the forge's Debian registry, and refuses to publish any build that still
leaks.

**Retiring this needs two steps, and the second is the one that is easy to
forget.** Once Ubuntu ships a sane-backends release carrying `5419332a`,
delete this repository *and delete the four published packages from the
registry*. Deleting the repository alone leaves every host on our build
indefinitely.

The reason is `/etc/apt/preferences.d/forgejo`, managed by `roles/sources`,
which pins the estate's registry to **priority 990** against the archive's
500. That pin is deliberate and its rationale is written down there:
*preferring is not the same as out-versioning.* A higher version in the
archive does not win against a higher-priority repository, so the archive's
fixed release would sit there unused while hosts kept a frozen snapshot of
master. The version assertions in
`.forgejo/registry-upload` keeps the ordering
honest for anywhere the pin is absent; they do not retire the package here.

## Two leaks, one of them ours

[Issue 788](https://gitlab.com/sane-project/backends/-/issues/788) - about 86
descriptors a cycle, one `eventfd` and one `timerfd` for each of the 41
backends that called `sanei_usb_init()` with no matching `sanei_usb_exit()` -
was fixed upstream by
[`5419332a`](https://gitlab.com/sane-project/backends/-/commit/5419332a404d3cf65ded7a6c0e7b63e5c7d60aec)
on 2026-12-14. That commit touches 41 files and does not apply to 1.4.0, which
is why this package builds master rather than backporting.

What remained after it was four camera backends - `dc210`, `dc240`, `dc25` and
`gphoto2` - holding a tty or a `FILE*`, at one descriptor each.
[Merge request 1138](https://gitlab.com/sane-project/backends/-/merge_requests/1138)
fixes those, and the pinned commit is upstream master plus that one commit.
Once it merges, repoint `UPSTREAM_REPO` and `UPSTREAM_COMMIT` at the merge
commit; nothing else here changes.

The `dll` backend calls a backend's `sane_exit()` only `if (be->inited)`, and
these four fail `sane_init()` precisely when no camera is attached, so fixing
`sane_exit()` alone does not work - the failure paths inside each
`init_*()` have to close the descriptor themselves. That is the part worth
remembering.

## The check that gates a publish

[`debian/tests/run-fd-leak-check`](debian/tests/run-fd-leak-check) installs the
built packages, compiles
[`debian/tests/fd-leak.c`](debian/tests/fd-leak.c) against the installed
library, runs 12 `sane_init()`/`sane_exit()` cycles and fails the build if the
descriptor count grew at all.

It runs against the **installed** library, not the build tree, because the
`dll` backend finds its backends and its `dll.conf` through compiled-in
absolute paths: pointed at an uninstalled tree it loads no backends, leaks
nothing and passes. The script therefore refuses to run unless `dll.conf`
enables at least 20 backends and at least 20 backend objects are present, so a
green result cannot mean "nothing was tested".

Growth is measured from the end of the first cycle, not from process start, so
a one-time allocation during the first `sane_init()` does not fail a build. A
per-cycle leak still shows between cycle 1 and cycle 12.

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

## Where this lives

The repository of record is on the fleet's own Forgejo instance. A filtered
copy is mirrored to [GitHub](https://github.com/pillarsdotnet/sane-backends)
on every push that changes something outside `.forgejo`. A push that touches
only `.forgejo` does not mirror, because the mirror job ignores those paths -
the filtered copy would be identical, so there would be nothing to send.

**The mirror has no `.forgejo` directory.** The mirror job removes it from
history, so the build pin, the workflows and `registry-upload` are visible
only on the Forgejo side. That is why this file names those paths rather than
linking to them: a link would resolve on one side and 404 on the other.
