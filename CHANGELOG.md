# Changelog

## v1.3.3

### Fixed
- **CRITICAL: adopt now bind-mounts YOUR config dir verbatim.** Previously the
  app imported values into its own generated `frigate-config/` and mounted that —
  silently swapping the Frigate instance: fresh `frigate.db` (new admin password,
  lost auth), lost branding, and divergence of anything the wizard doesn't model
  (`database.path`, go2rtc extras, `model_cache`). In ADOPT mode the user's dir is
  mounted at `/config` as-is and the app NEVER writes to it; the generated dir is
  only used for from-scratch setups. Reset-admin-password in adopt mode does a
  minimal in-place toggle and restores the file byte-for-byte afterwards.
- **CRITICAL: container spec reuse now actually applies on existing installs.**
  `container inspect` adoption only ran in the first-launch import flow — an app
  already "configured" by an earlier version kept launching 4 CPU / 4096 MB with no
  `/db` mount. Start All now adopts the existing container's spec (mounts, CPUs,
  memory, ports, storage, and its `/config` source → adopt mode) once, before the
  container is ever recreated.
- **Detector no longer blind-launches into a busy port** (also shipped in the
  re-cut v1.3.2): checks the endpoint first, names the owning process, and explains
  how to hand the port over instead of crash-looping "Address already in use".

## v1.3.2

### Fixed
- **Detector no longer blind-launches into a busy port.** When something else owns
  the ZMQ endpoint (typically the manual setup's `com.frigate.detector`), the child
  bound-and-died three times ("Address already in use") before backoff paused it.
  The app now checks the port first, names the owning process (from `lsof`), and
  explains that coexisting is fine — plus the exact `launchctl` commands to disable
  the manual detector if you want this app to own it. Menubar shows
  "port busy (<process>)".
- **NAT showed ✕ on working manual setups.** The dashboard only checked for this
  app's own `com.frigateane.nat.plist`; a manual install's NAT (e.g.
  `com.frigate.nat` + its pf anchor) now also counts as configured.
- **Idle CPU spin (~85% of a core).** The detector pipe's `readabilityHandler` was
  never cleared at EOF, so after the child exited GCD's fd monitor
  (`com.apple.NSFileHandle.fd_monitoring`) re-fired it forever — 328 CPU-minutes in
  6.4 idle hours. The handler now clears itself on EOF and is also dropped in the
  process termination handler.

### Added
- **Persistent logging** at `~/Library/Logs/FrigateANE/app.log` (5 MB rotation, one
  previous file kept): app launch/version, the exact `container run` command, all
  orchestrator output, stack-status changes (only on change, not every 5s probe), and
  engine start/stop/crash-loop events. Both post-incident debug sessions were harder
  than needed without this.
- **About panel** (menubar → About Frigate ANE…) — version/build, credits, log-file
  location, GitHub + changelog links.
- **Uninstaller** (menubar → Uninstall…) — symmetric teardown: stops the detector,
  re-enables any manual launch agents disabled during takeover (undo manifest),
  removes the login item, and moves the app to the Trash. Optional checkboxes:
  remove the Frigate container, the NAT daemon (admin prompt), app settings +
  keychain secrets, and — off by default — the recordings storage.
- **Adopt picks up the existing storage path.** Importing a manual setup now reuses
  its recordings location: the running container's `/media/frigate` mount source
  (via `container inspect`), or the gist's `storage` dir next to `config` as a
  fallback — instead of defaulting to the app-support recordings folder. A storage
  path you chose yourself is never overridden.

### Verified
- **The app's own container-launch path was exercised end-to-end on a clean machine**
  (in v1.3.1 field testing a manual watchdog had always started the container first):
  `/dev/shm` correctly remounted to the computed size (`df` confirms), `--cpus`/`-m`
  honored (`container list` shows 5 / 5120 MB), and with `database.path: /db/frigate.db`
  plus a `/db` mount, Frigate creates its DB on the host bind mount — nothing ephemeral.

## v1.3.1

Fixes from a live takeover of a production 9-camera manual setup, where v1.3.0
recreated the container with app defaults and took the NVR down while reporting
"healthy". If you use "adopt existing setup", update.

### Fixed
- **CRITICAL: `/dev/shm` was 64M** — Apple `container` silently ignores
  `--tmpfs /dev/shm:size=…`, so every camera's ffmpeg died ("Unable to read frames")
  with zero video/recording. The container now launches with
  `--mount type=tmpfs,target=/dev/shm,size=<N>m` **and** remounts `/dev/shm` to the
  computed size inside the container after start. Size is auto-computed from camera
  count/resolution (≥128 MB per camera, ≥256 MB total) and can be overridden in
  **Setup → Advanced**.
- **CRITICAL: adopted `database.path` was ignored** — configs storing the events DB
  outside `/config` (e.g. `/db/frigate.db`) got a fresh DB on the container's
  ephemeral disk; all events were lost on the next recreate. Import now reads
  `database:`, the generated config preserves it, and **Start refuses to run** if no
  mount covers the database directory.
- **Adopt now reuses the running container's spec** — `container inspect` copies its
  bind mounts, CPUs, memory, and published ports verbatim instead of replacing a
  6 CPU / 6 GB container with 4 CPU / 4 GB defaults. CPUs/memory are editable in
  **Setup → Advanced**.
- **Conflict cleanup is now an explicit allowlist** — v1.3.0 swept up *unrelated*
  `com.frigate.*` launch agents (GenAI bridges, sync jobs…). Only
  `com.frigate.detector` and `com.frigate.watch` are pre-checked; everything else is
  shown in a checkbox list, default **off**. Every agent disabled is recorded in an
  undo manifest.
- **Health check looks past nginx** — a 200 from the UI only proves nginx is alive;
  the dashboard showed green while all cameras were down for ~40 minutes. The app now
  polls Frigate's internal `/api/stats` (via `container exec`, no credentials needed)
  and shows `cams N/M`, flagging **DEGRADED** when all cameras report 0 fps.
- **App quit reaps the child detector** and releases `:5555` before exiting (no
  orphan fighting a manual detector for the port).

### Added
- **Restore Manual Setup** (dashboard button + menubar item) — re-enables every launch
  agent the takeover disabled (from the undo manifest) and stops the app's detector,
  so quitting the app never strands the system without a supervisor.
- **Post-start script** (Setup → Advanced) — container recreates wipe in-container
  customizations (custom branding, patched web UI). An optional user script now runs
  after every (re)start once Frigate is healthy, to re-apply them.
- **The exact `container run` command is logged** on every start, and the takeover
  dialog now says plainly that the container will be **recreated** (recording pause,
  in-container changes lost) instead of just "manage the stack".

## v1.3.0

### Added
- **Adopt an existing (manual) setup.** Already did the gist-style manual install? On first
  launch the app now offers to **import your existing `~/frigate/config/config.yaml`** — it
  pulls in your cameras (main/sub RTSP streams, tracked objects, FPS, size, order), MQTT, and
  model settings, so you don't re-enter anything. There's also an **"Import existing config…"**
  button in the Cameras tab for any Frigate `config.yaml`.
- **Conflict cleanup.** If the old manual launch agents (`com.frigate.detector`, `…watch`, etc.)
  are still running, the app offers to disable them so it can manage the detector/stack itself.

## v1.2.2

### Fixed
- **Admin password never appeared** ([#1](https://github.com/naniguggilapu/frigateane/issues/1)).
  Frigate prints the admin password box 10-25s *after* the container reports "running", so the
  single log grep ran too early and missed it. **Reset Admin Password** now polls the logs for
  up to ~50s. Clearer messages too: *Show* explains the password is only printed once per
  container; *Reset* points you to `container logs frigate | grep -i password` if it still can't read it.

## v1.2.1

### Fixed
- **Detector crash-loop** — if `tcp://…:5555` was already in use (e.g. a stale detector),
  the engine restarted forever and spammed the log. It now backs off after a few immediate
  failures and tells you the port is busy; "Start/Stop Detector" retries.
- **Overlapping status probes** — the dashboard timer could launch a new stack probe
  (multiple `container`/`curl` calls) before the previous finished. Probes are now guarded
  so only one runs at a time, the interval is 5s, and probing pauses while the window is hidden.

## v1.2.0

### Added
- **Backup / Restore config** — export your settings to a JSON file and restore them later (dashboard).
- **Auto-detect container IP** — "Open Frigate UI" and the health check now use the Frigate
  container's own IP (falling back to `localhost`), so the UI opens even on Macs where Apple
  `container` doesn't publish to localhost.
- **Model-type picker** — choose the Frigate `model_type` (yolo-generic / yolonas / yolov9 /
  rfdetr / dfine) alongside the model file and input size.
- **Scrypted detection** — detect a Scrypted server (host + default ports) and open it to copy
  each camera's **rebroadcast RTSP URL** (no camera credentials needed).

## v1.1.2

### Fixed
- **Duplicate camera keys crashed Frigate.** Adding two cameras with the same id
  produced two `camera:` keys in `config.yaml`, which Frigate rejects
  (`ruamel.yaml DuplicateKeyError`) — the container stayed "running" but the web server
  (NGINX) exited, so the UI showed *connection failed*. The generator now guarantees
  **unique camera keys** (duplicates get `_2`, `_3`, …), new cameras get a unique default
  id, and cameras with no stream URL are skipped. (Diagnosed from a real failing config.)

## v1.1.1

Verified end-to-end on a live camera, including the Frigate web UI loading.

### Added
- **Admin password management.** Frigate auto-generates an `admin` password on first
  start (shown only once, in its logs). The dashboard now surfaces it with
  **Show Admin Password**, and **Reset Admin Password** regenerates it (flips
  `reset_admin_password`, restarts Frigate, captures the new password, clears the flag).

### Fixed
- **Setup wizard "Add Camera"** now actually shows the camera row — the camera list's
  scroll view collapsed to zero height (missing bottom constraint), so rows were added
  but invisible; the list is also flipped so rows stack top-down. (Verified by driving
  the live UI.)
- Clarified that the Frigate web UI is served over **HTTPS** on `:8971` (self-signed);
  the app's status/Open-UI use `https://`.

## v1.1.0

Validated end-to-end on a live camera (Frigate in Apple `container` → ANE detector →
real-time inference), and hardened from what that testing exposed.

### Fixed
- **Setup wizard — Add Camera**: clicking *Add camera* now actually shows the camera
  row. The camera list's scroll view collapsed to zero height (missing bottom
  constraint), so rows were added but invisible; the list is also flipped so rows stack
  top-down. (Verified by driving the live UI.)
- **Model cache**: the model is now **copied** into the Frigate config dir instead of
  symlinked. The config dir is bind-mounted into the container, so a symlink pointed
  outside it and was broken in-container — Frigate couldn't load the model and detection
  silently failed. (Caught by end-to-end testing.)
- **Container kernel auto-config**: fresh `container` installs error with
  *"default kernel not configured for architecture arm64."* The app now installs the
  recommended kernel (`container system kernel set --recommended`) on runtime install,
  and auto-installs + retries if a start hits that error.
- **Health check**: Frigate's UI on `:8971` is HTTPS (self-signed); the old `http://`
  probe returned `400` and mislabeled Frigate as not healthy. Now uses `https` everywhere
  (status check, "Open Frigate UI", start log).
- `onnxruntime` pinned to `1.26.0` (1.27.x has a CoreML regression on this model).

### Added
- **Camera UX**: display name / alias (emitted as Frigate `friendly_name`), separate
  **RTSP user + password** fields (URL-encoded and injected into the stream URLs), camera
  **UI order**, and wider stream-link inputs.
- **Portable bundled Python** (python-build-standalone) — the engine runs on any
  Apple-Silicon Mac with no Homebrew/system Python.
- **Container-runtime auto-detect + guided install** (checks macOS 26, installs Apple
  `container` from the signed `.pkg`).
- **Connection tests** — MQTT CONNECT, per-camera RTSP reachability, ANE detector self-test.
- **Launch-at-login + auto-start** Frigate/detector on launch.
- **Dashboard live stats** — inferences/sec sparkline, auto-refreshing stack status,
  menubar throughput; plus Reveal/Copy config actions.
- **One-click container NAT networking** install + start-up health checks.
- Richer start logs (camera count, config + storage paths, UI URL).
- Notarization pipeline (`scripts/notarize.sh` + entitlements) for signed distribution.

### Credits
Built on [`frigate-nvr/apple-silicon-detector`](https://github.com/frigate-nvr/apple-silicon-detector)
(the ANE detector) and harb70's Apple-Container how-to. See [CREDITS.md](CREDITS.md).

## v0.1.0
Initial native macOS app: setup wizard, config generator, ANE detector engine,
container orchestrator.
