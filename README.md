# omada-controller-flake

A NixOS flake that runs the [TP-Link Omada SDN Controller][omada] as a native
systemd service — the official vendor build, not a third-party Docker image.
Omada is TP-Link's controller for their Omada access points, switches, and
gateways: you use it to adopt and configure those devices, monitor the network,
and run guest/captive-portal networks from one place.

**x86_64-linux only.** TP-Link publishes the controller solely as an x86_64
Linux build (there is no official aarch64 release), so this flake packages that
binary and targets `x86_64-linux` exclusively.

---

# Using the flake

## Setup

```nix
{
  inputs.omada.url = "github:dump247/omada-controller-flake";

  outputs = { nixpkgs, omada, ... }: {
    nixosConfigurations.router = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        omada.nixosModules.default
        {
          nixpkgs.config.allowUnfree = true;   # see "Unfree" below
          services.omada-controller.enable = true;
        }
      ];
    };
  };
}
```

The web UI is then on `https://<host>:8043` (first launch runs a setup wizard).

## What it runs, and what that means for you

- **The Omada SDN Controller** — the official vendor build, fetched from
  `static.tp-link.com` and run natively (no container). The versions it can
  install are listed in [`pkgs/sources/`](pkgs/sources) — see [Choosing a
  version](#choosing-a-version).
- **OpenJDK 21 for 6.4 and later, OpenJDK 17 before** — the Java version
  TP-Link documents for each release. The package selects it by release.
- **MongoDB 8** (`mongodb-ce`) — the controller launches and manages its own
  `mongod`; there is no separate MongoDB service to configure.

**Unfree.** The vendor build (`omada-controller`) and MongoDB 8 (`mongodb-ce`)
are unfree. Either set `nixpkgs.config.allowUnfree = true`, or allow just these
two:

```nix
nixpkgs.config.allowUnfreePredicate =
  pkg: builtins.elem (lib.getName pkg) [ "omada-controller" "mongodb-ce" ];
```

**MongoDB 8 needs AVX.** Its prebuilt binaries require an AVX-capable CPU. On
older hardware, swap to the source-built Mongo 7. The overlay is what puts
`omada-controller` in `pkgs`, so add both lines:

```nix
nixpkgs.overlays = [ omada.overlays.default ];
services.omada-controller.package =
  pkgs.omada-controller.override { mongodbPackage = pkgs.mongodb-7_0; };
```

Setting `package` bypasses [`version`](#choosing-a-version); to hold a version
too, override the matching attribute (`pkgs.omada-controller_6_2.override`).

**MongoDB moves on its own.** `mongodb-ce` follows MongoDB's releases, so a
`nix flake update` alone can change the engine under an existing database.
TP-Link documents MongoDB 4.0-8.0 for 6.4 (3.0-8.0 before), so the module won't
evaluate with MongoDB 9 or newer or below the release's minimum, and won't start
a `mongod` that would skip a release or step back over a database a later one
wrote — see [Downgrades](#downgrades).

**The default MongoDB is newer than TP-Link documents.** `mongodb-ce` is an 8.x
minor past 8.0 (8.2 at this flake's pinned nixpkgs), and the module accepts any
8.x. nixpkgs has no 8.0 package to default to, and a database an 8.x minor has
run can't step back to 8.0 in place, so capping at 8.0 would strand existing
hosts. The VM tests run on the default engine. To stay inside the documented
range, install with `mongodb-7_0` as in the AVX note above; a database 8.x has
already run can't move to it.

## Choosing a version

By default you get the newest version this flake packages. To hold to a
narrower version, set `version` to a **dotted prefix** — how many components
you give is how narrowly you hold:

```nix
services.omada-controller.version = "6.2";   # newest 6.2.x
```

```
null        the newest version, whatever it is
"6"         newest 6.x
"6.2"       newest 6.2.x
"6.2.14"    newest 6.2.14.x
"6.2.14.11" exactly this version
```

A prefix reaches only versions this flake packages, and it follows TP-Link's
releases going forward rather than reaching back: a version matches once it has
been packaged here.

The same releases are also flake outputs (`omada.packages.x86_64-linux.omada-controller_6_2`)
and overlay attributes (`pkgs.omada-controller_6_2`), for building one outside
the module.

## Options

| Option | Default | Purpose |
| --- | --- | --- |
| `enable` | `false` | Run the controller. |
| `stateDir` | `/var/lib/omada-controller` | Where all mutable state lives; the one directory to back up. The option is read-only — the path can't be moved, only mounted over. |
| `user` / `group` | `omada` | Service account that owns the state. |
| `version` | `null` (newest packaged) | Dotted prefix of the version to hold to — see [Choosing a version](#choosing-a-version). |
| `package` | newest release matching `version` | Build something else, e.g. `.override` to change the MongoDB engine. |

## Ports & firewall

The flake does **not** touch your firewall; open what you need yourself
(`networking.firewall`). These are TP-Link's [port list for Controller
5.0.15+][ports], plus the firmware download ports each release uses:

| Port | Proto | Purpose |
| --- | --- | --- |
| 8088 | TCP | Management HTTP |
| 8043 | TCP | Management HTTPS (web UI), and firmware download for APs and gateways before 6.4 |
| 8044 | TCP | Firmware download: Easy Managed switches on 6.3, all devices from 6.4 |
| 8843 | TCP | Guest portal HTTPS |
| 29811 | TCP | Manager v1, before 6.4[^v1] |
| 29812 | TCP | Adopt v1, before 6.4[^v1] |
| 29813 | TCP | Upgrade v1, before 6.4[^v1] |
| 29814 | TCP | Manager v2 |
| 29815 | TCP | Transfer v2 |
| 29816 | TCP | RTTY (remote access) |
| 29817 | TCP | Device monitor |
| 27001 | UDP | App (Omada app) discovery |
| 29810 | UDP | Device discovery |
| 19810 | UDP | OLT discovery, only if you run TP-Link GPON OLTs[^olt] |

[^olt]: 19810 is the factory discovery port on Omada OLTs, used when the
    controller adopts one on the same L2 segment. An OLT adopted across layer 3
    via an inform URL uses 29810 instead unless the URL sets `dPort`. If you
    have no OLTs, skip this port.

[^v1]: 6.4 no longer listens on 29811-29813. It uses only the v2 device
    ports, so these three don't need to be open for it.

These are the **defaults**; the management/portal ports can be changed in the UI
(Settings → Controller); if you do, adjust your firewall to match.

### Reverse proxy (admin UI)

If you front the admin UI with a reverse proxy, give it a **dedicated subdomain
served at the root path** (`https://omada.example.com/`). A **subpath does not
work** (`https://example.com/omada/`): the UI has no base-path/context setting,
uses absolute asset paths, and injects a per-instance controller ID into its
URLs, so assets, redirects, and WebSockets all escape the prefix.

Proxy to the controller's **HTTPS port (8043)**, not the HTTP port: 8088
redirects to HTTPS unconditionally, even when `X-Forwarded-Proto` is `https`,
so proxying to it just loops. The controller's own
cert is self-signed, so have the proxy skip backend cert verification.

Route only the admin UI through the proxy; adopted APs/switches should reach
the controller directly at its LAN address.

## Logs

Logs go to `/var/log/omada-controller`, outside the backup target. The module
does not rotate or prune anything in it. The directory holds three kinds of
file:

- **`server.log`** — the controller's own log. The controller rolls it at 20 MB
  and deletes the oldest archives past 500 MB.
- **`startup.log`** — the controller's console output. Nothing rotates it, and
  it grows on every start. To cap it, rotate it with `services.logrotate` and
  `copytruncate`. The running controller keeps the file open, so it has to be
  truncated in place.
- **`java_heapdump.hprof`** — written on an out-of-memory error, usually about
  the size of the heap. The JVM does not overwrite it, so there is at most one.
  A later out-of-memory error writes no dump until you delete it.

## Backups

Everything the controller persists lives under `stateDir`
(`/var/lib/omada-controller`). **Back up that one directory. No exclude list is
needed;** the bulk of what's regenerable — the jars, the logs, the servlet work
dir — is kept out of it automatically. To put it on its own btrfs
subvolume or ZFS dataset for cheap snapshots, mount that at
`/var/lib/omada-controller` — the path itself is fixed.

It isn't *purely* state — several megabytes of vendor assets and device icons
ride along inside `data/`. They can't be split out, and next to the database
they're far too small to be worth an exclude rule; [How the controller is wired
up](#how-the-controller-is-wired-up) has the details.

**The upgrade you most want a backup before is a controller version bump**:
Omada migrates its database in place on first boot, so there is no going back to
the old version without one — which is why the service refuses to start an older
release over newer state at all (see [Downgrades](#downgrades)).

There are three ways to capture it. Any one of them is enough; only the first
requires stopping the service.

### Copy the files (stop the service first)

⚠️ **A file-by-file copy — `rsync`, `restic`, `cp`, `tar` — must run with the
service stopped.** The embedded MongoDB writes its data files continuously, and
per the [MongoDB manual][mdb], *"since copying multiple files is not an atomic
operation, you must stop all writes to the `mongod` before copying the files."*
Copying a live `stateDir` can capture a torn database that won't restore.

So: `systemctl stop omada-controller` → copy `stateDir` → `systemctl start …`.
The controller is down for the length of the copy. A restic example:

```nix
{ config, pkgs, ... }:
{
  services.restic.backups.omada = {
    # Reference the option rather than hardcoding the path.
    paths = [ config.services.omada-controller.stateDir ];
    repository = "s3:s3.amazonaws.com/my-bucket/omada";
    passwordFile = "/run/secrets/omada-restic-password";
    timerConfig.OnCalendar = "daily";
    # Quiesce MongoDB for a clean file-level copy.
    backupPrepareCommand = "${pkgs.systemd}/bin/systemctl stop omada-controller";
    backupCleanupCommand = "${pkgs.systemd}/bin/systemctl start omada-controller";
  };
}
```

### Snapshot the filesystem (no stop needed)

An atomic btrfs/ZFS/LVM snapshot of `stateDir` is safe on a running controller:
the snapshot *is* the atomic operation the warning above asks for. MongoDB
supports this when [journaling is enabled and the journal is on the same volume
as the data][snap], both true here.

It has to be a real snapshot, not a file copy dressed up as one — and back up
the snapshot afterwards, not the live directory.

### Let Omada back itself up (no stop needed)

Enable Auto Backup in the UI (Settings → Maintenance). The controller writes its
own consistent `.cfg` exports under `stateDir`, so there's no external copy to
get wrong, and importing one is a first-class Omada restore. Each `.cfg` is
complete once written, so it survives even a live file copy of `stateDir`.

This pairs well with either option above: it gives you a restore path that
doesn't depend on the surrounding `stateDir` copy being sound.

### Restoring

The two kinds of backup restore differently:

- **A `stateDir` copy or snapshot** — stop the service, put `stateDir/` back as
  it was, start it again. The controller comes up as it was at backup time.
- **An Auto Backup `.cfg`** — don't restore `stateDir`. Start the controller
  with an empty one, and at the setup wizard choose to restore from a backup
  file and upload the `.cfg`. The only thing you need out of your backup is that
  one file, from `stateDir/data/autobackup/`.

### Downgrades

There is no downgrade. Omada migrates its database in place on first start and
the older release can't read the result; the MongoDB engine underneath behaves
the same way. So the service refuses to start a release older than the one that
last ran, rather than let a rollback hand a migrated database to something that
can't read it. Nothing in `stateDir` is touched when it refuses.

To go back, restore a `stateDir` backup or an Omada `.cfg` export taken on the
older release. If you know the state predates the newer release — an upgrade
interrupted before it migrated anything — delete `stateDir/.omada-version` to
lift the refusal.

---

# Developing the flake

Everything below is about how the flake is built. You don't need it to *use* the
flake.

## How the controller is wired up

Omada ships as a relocatable Java app, normally launched by a bundled
`control.sh` wrapping `jsvc` (Apache Commons Daemon). The package drops the
vendor's `bin/` entirely and a systemd unit runs nixpkgs' `jsvc` directly in the
foreground instead. Nothing reaches the system `PATH`: the package installs
everything under `$out/share/omada-controller` and ships **nothing** in
`$out/bin`. The controller starts its own `mongod` (found under
`OMADA_HOME/bin` or on `PATH`); there is no separate mongod service.

From 6.4, `control.sh` also starts `bin/log_clean.sh`, and the package does not
run it. `log_clean.sh` truncates `startup.log` past 10 MB. It deletes heap dumps
and the `server.log` archives only when the disk is under 10% free and the log
directory is over 1 GB. [Logs](#logs) describes the retention that remains.
`server.log` rolls by the vendor's `log4j2.properties`. `jsvc` opens
`startup.log` in append mode, which is why `copytruncate` is safe on it.

The subtle part is where `OMADA_HOME` lives, and it drives the backup design:

- **`OMADA_HOME` is the package directory in the store.** The controller derives
  it from the canonical location of its JARs, so the JARs stay in the store and
  out of every backup.
- **Its writable directories are symlinks out of the store.** `data` and
  `properties` point into `stateDir`, so the database and config land straight in
  the backup target. `logs` and `work` point at `/var/log` and `/var/cache`. The
  link targets are built into the package, which is why `stateDir` is read-only.
- **`data/html`, `data/static` and `data/cluster` are the exception**, and they
  can't be lifted out. They're vendor assets — report images, device icons,
  cluster config templates — that `ExecStartPre` re-copies from the package each
  start so they track the installed release. Moving them elsewhere would mean
  replacing the single `data/` symlink with per-subdirectory ones, and then
  anything new the controller decides to write under `data/` would fail.

  `html` and `cluster` are deleted before the re-copy, so a downgrade can't
  leave a newer release's files behind. **`static` is overwritten in place
  instead**: the controller downloads device icons for models the release ships
  no art for into `data/static/theme/img/`, and its sync only asks TP-Link for
  templates newer than the version recorded in MongoDB. MongoDB outlives the
  re-copy, so a deleted icon is never re-fetched — it would be gone until the
  next release happened to bump the template version. The integration test
  covers this. Hand-edits to the `data/cluster` templates *are* reverted each
  start; the module runs a single node and doesn't wire up HSB or distributed
  clustering.

```
/var/lib/omada-controller/            <- stateDir: the backup target
├── data/db/                          <- MongoDB database (the important state)
├── data/keystore/  data/autobackup/  <- TLS keystore, Omada's own .cfg exports
├── data/html/ static/ cluster/       <- vendor assets + downloaded device icons
├── data/check-mongo/  .omada-version <- what last ran here; the downgrade guards
└── properties/                       <- seeded once, then rewritten from the database

$out/share/omada-controller/           <- OMADA_HOME: read-only, NOT backed up
├── lib/                              <- the JARs
├── bin/mongod                        <- symlink the controller expects
├── defaults/                         <- vendor data/ and properties/, seeds stateDir
├── data       -> /var/lib/omada-controller/data          <- writes into the backup
├── properties -> /var/lib/omada-controller/properties
├── logs       -> /var/log/omada-controller
└── work       -> /var/cache/omada-controller/work
```

## Adding an Omada version

Each version the flake can install is one `pkgs/sources/<version>.json` holding
its version, URL, and hash. Add one with:

```sh
just update-omada <tarball-url>
```

It derives the version from the filename, downloads the tarball to compute its
hash, and writes the JSON, leaving the existing files alone. The tarball URL is
a date-stamped path you can't guess: take it from the [TP-Link download
page][omada], or from the ["New Version Available" issues][tracker] on
mbentley/docker-omada-controller, which quote the direct URL and, unlike the
download page, still reach older releases.

Adding the file is the whole job:
[`pkgs/omada-versions.nix`](pkgs/omada-versions.nix) derives the version-prefix
attributes from whatever the directory holds. Deleting a file retires that
version — any prefix attribute it was the newest match for falls back to the
next one down, or disappears if it was the only match.

The exception is a release that changes what the vendor runs it with. Diff its
`readme.txt` (Java and MongoDB versions), `bin/control.sh` (`JAVA_OPTS`) and
`properties/omada.properties` (device and firmware download ports) against the
previous release's. The JDK and the options that differ between
releases are chosen by version in
[`pkgs/omada-controller.nix`](pkgs/omada-controller.nix).

A release's `omada.properties` can list device ports the controller no longer
binds. 6.4's still lists the v1 ports 29811-29813. Take the ports the
controller announces in `server.log` at startup as the ones it uses.

The flake sees only files that git tracks. Run `git add` on a new file before
`just test` or `nix flake check`. Until then, both test the previous newest
release and still pass.

`nix flake check` boots two VMs: the newest version on an empty state dir, and
an upgrade from the release before it — booted on the older one, switched to the
newest, then checked that the guards refuse to go back. (The second only exists
once `pkgs/sources/` holds two releases.) Every other packaged version is built
by `nix build .#omada-controller_<version>` but not booted, so a consumer
holding a prefix that lands on one is running something CI no longer exercises.

## Tooling

All recipes go through [`scripts/nix.sh`](scripts/nix.sh), so the flake can be
developed from a host without Nix installed: it uses a native `nix` when present
and otherwise runs nix inside podman. Useful recipes:

```sh
just doctor        # show which backend (native nix / podman) is in use
just check         # nix flake check: evaluate the flake and build every check
just test          # run every VM test: one release, and the upgrade between two
just vm            # boot the example VM; UI forwarded to https://localhost:8043
just build-omada   # build just the package (nix build .#omada-controller)
just update-omada  # add an Omada release to pkgs/sources/
```

## Why not nixpkgs?

nixpkgs packages the controller as `omada-software-controller`, with a
`services.omada` module. This flake differs from it in these ways:

| | This flake | nixpkgs |
| --- | --- | --- |
| Versions | Every release in `pkgs/sources/`, held by prefix | One |
| Launcher | None, and nothing in `$out/bin` | `omada` and `tpeap` in `$out/bin` |
| Backup target | `stateDir` excludes logs and the work directory | `dataDir` includes them |
| MongoDB version jump | Refuses to start | Answers yes to `control.sh`'s prompt and starts |
| Controller downgrade | Refuses to start | No check |
| Sandboxing | systemd hardening options | None |
| Firewall | Left to you | `openFirewallDevicePorts` and `openFirewallWebPorts` |

---

# License

The flake itself — the Nix expressions, NixOS module, and tests in this repo —
is [MIT licensed](LICENSE).

That covers only the packaging. **The Omada SDN Controller it downloads is
proprietary TP-Link software**, redistributed by nobody here: the package fetches
the vendor tarball straight from `static.tp-link.com` at build time, and your use
of it is governed by TP-Link's own license terms (`EULA.txt` in the tarball), not
by the MIT license above. That is why the package is marked
`lib.licenses.unfree` and needs `allowUnfree` (see [Unfree](#what-it-runs-and-what-that-means-for-you)).
MongoDB 8 (`mongodb-ce`, SSPL) is likewise unfree and separately licensed.

[omada]: https://support.omadanetworks.com/us/product/omada-software-controller/
[ports]: https://support.omadanetworks.com/us/document/13090/
[tracker]: https://github.com/mbentley/docker-omada-controller/issues?q=is%3Aissue+%22New+Version+Available%22
[mdb]: https://www.mongodb.com/docs/manual/core/backups/
[snap]: https://www.mongodb.com/docs/manual/tutorial/backup-with-filesystem-snapshots/
