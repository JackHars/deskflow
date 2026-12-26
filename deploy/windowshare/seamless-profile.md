<!-- SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors -->
<!-- SPDX-License-Identifier: MIT -->

# Persistent Mac → Ubuntu window sharing

This launcher runs an ordinary experimental session with Ubuntu above the Mac.
Drag an eligible Mac application's normal titlebar through the Mac display's
top edge, then release on Ubuntu. The application continues running on the Mac;
its shared window appears on Ubuntu and its source moves to the holding display.
There is no disposable test window, automatic export or two-minute session limit.

The connected edge-drag implementation is present; complete physical acceptance
is still pending. The experimental package now includes pairing and Start/Stop
controls backed by this profile manager.
Known scrolling timestamp and held-key repeat issues remain. Interactive dragging
back to the Mac is the last development priority; normal Stop, cancellation and
failure restoration remain part of the session.

## Graphical controls

On the Mac, open `DeskflowSeamless-Core-Experimental.app` normally. Its default
launch opens the controls and exits the short-lived Core launcher without
starting capture. Explicit Core server/client/help commands retain their normal
behavior. On Ubuntu, open `bin/deskflow-seamless-controls` from the extracted
package in your normal Wayland desktop session.

1. Click **Create setup** on each computer. The default private folders are
   `~/DeskflowMac` and `~/DeskflowUbuntu`. You can type a different new folder
   location or use **Open saved setup** for an existing one.
2. Click **Save pairing file** and transfer that public file to the other
   computer. Choose the other computer's file, enter the Mac's network address,
   and click **Pair computers** on each endpoint. Choose the receiving monitor
   on Ubuntu. Enable copied-text sharing on both endpoints if wanted.
3. On the Mac, use **Mac permissions** to check Accessibility and Screen
   Recording. If access is missing, stop ordinary Deskflow and click **Request
   permissions**, approve the experimental app in System Settings, then click
   **Check Mac permissions**. Reopen the app if macOS asks you to. On Ubuntu,
   follow **Ubuntu desktop support** to install or enable support when needed.
   These actions never start sharing.
4. Stop ordinary Deskflow on both computers, then click **Start sharing** on
   the Mac and Ubuntu. Once the peers connect, drag a Mac titlebar upward.
5. Click **Stop sharing**, close the controls, or quit the app to request
   graceful shutdown. The controls wait for their owned session to finish.

For a newer or relocated package, open its controls and select your existing
saved setup. Click **Use this version** to retain your identities and pairing.
Sharing stays stopped. You can also edit the Mac address, receiving monitor or
copied-text option in **Show setup**, then click **Save changes**. Start remains
disabled while these fields have unsaved changes. Change the Mac address on
both computers when it changes; clipboard sharing still needs both endpoints.

After pairing, the setup fields collapse into **Show setup** and the normal
view shows the monitor arrangement and Start/Stop. **Open logs** opens the
profile's logs directory. `controls.log` keeps bounded helper output, including
startup refusals before Core logging begins; `session.log` contains the runtime
stages. Failures remain visible in the control window.

**Ready to start** means the saved profile validates and this computer's
permission or desktop-support check passes. **Session started** means
the owned runtime process has launched; it does not claim native delivery or
peer readiness. Opening, creating or pairing in these controls never starts
sharing. The GUI's inherited lifetime pipe is separate from input: closing it,
including on a controls-process crash, requests Stop; a closed pipe detected
before launch prevents starting Core. The backend owns shutdown and recovery
records. No ordinary connection is stopped automatically.

## Direct cable over USB-C or Ethernet

**Wi-Fi / saved network** remains the default. **USB-C / Ethernet** uses a
second, directly connected IP network for both Deskflow input and the shared
window. You can leave Wi-Fi connected for other traffic. You need a matching
experimental build on each computer. Update the existing setups with **Use
this version**. Keep the saved Mac address and pairing files.

### Choose a cable

- For USB-C at both ends, use a Thunderbolt cable between computers that
  support Thunderbolt networking. The Mac uses
  [Thunderbolt Bridge](https://support.apple.com/guide/mac-help/ip-thunderbolt-connect-mac-computers-mchld53dd2f5/mac).
  On Ubuntu check for a network interface such as `thunderbolt0` provided by
  [thunderbolt-net](https://docs.kernel.org/admin-guide/thunderbolt.html#networking).
- A USB-C Ethernet adapter on the Mac and an Ethernet cable to the Ubuntu
  machine's LAN port also work with this mode. A dedicated USB transfer
  bridge must expose an Ethernet network interface to both operating systems.
- Ordinary USB host ports cannot make a network just by connecting them
  with a USB-C data or charging cable. Check the controller and cable
  capabilities independently. USB-C describes the connector.

### Connect without changing the saved setup

1. Connect the cable. In the controls on both computers select **USB-C /
   Ethernet** and click **Find address**. It lists no remote hosts and sends
   no traffic. If there is one active wired address, the controls fill the
   local field. A /30 or /31 subnet also supplies a suggestion for the other
   end. Otherwise enter the other computer's address. Use the same Mac and
   Ubuntu addresses in the same order on both computers.
2. If the ports have no compatible IPv4 addresses, assign an unused subnet
   to just those ports in the operating systems' network settings. For
   example, use `192.168.77.1` on the Mac and `192.168.77.2` on Ubuntu, both
   with mask `255.255.255.252` (/30). Leave router, gateway and DNS blank.
   Avoid any range in use on Wi-Fi, a VPN or another adapter. Two existing
   IPv4 link-local addresses (`169.254.x.x`) on the cable also work when
   each OS selects the correct port. Deskflow never assigns addresses.
3. While ordinary Deskflow is still connected, click **Check cable** on
   both sides. Each result verifies the local address, active wired port,
   subnet and direct route. When available it shows the link rate reported
   by the local port. A port can report 1000 Mbit/s even if the application
   transfers less. This check does not contact the peer or measure throughput.
4. On the Mac, leave **Retina quality · up to 60 fps** enabled for the
   sharpest picture. Clear it to compare standard video over the same
   cable, or if the Mac cannot create a verified 2× display.
5. Stop ordinary Deskflow on both computers. Start sharing on the Mac
   and then on Ubuntu as usual. The two controls work without Wi-Fi or SSH.
   To return to Wi-Fi, stop sharing and select **Wi-Fi / saved network**
   on both computers before starting again.

The launcher rechecks the route just before starting Core and about every
two seconds while running. Loss of the chosen port or route requests a
normal stop and source recovery. There is no automatic Wi-Fi retry. A
switch may keep carrier active after the peer disconnects, so the normal
connection watchdogs still apply. Per-session files are private and
temporary. The same certificates, peer pins, ports, clipboard policy,
layout, monitor selection and recovery journal apply on both networks.

### Checking live video quality

For a comparison, share the same window at the same size and exercise
the same scrolling or animation for at least 15 seconds in each mode.
The Mac's `capture.encoder` diagnostic records the Retina frame size,
target bitrate and whether VideoToolbox selected hardware and low-latency
encoding. On Ubuntu, a wired viewer emits a `wired.video` diagnostic on
stderr every five seconds while it is receiving frames. With the GNOME
launcher, look in the desktop session's journal if it collects stderr.

| Field | Interpretation |
| --- | --- |
| `pixelWidth`, `pixelHeight` | Video pixels from the latest Qt paint. A 560×334-point window can retain its size while carrying 1120×668 pixels. |
| `tcpSmoothedRttMs` | Linux's smoothed round-trip estimate for the existing authenticated media socket, when available. |
| `receiveToQtPaintP95UpperMs` | Upper end of the bucket containing the 95th percentile of local frame receipt to completed Qt paint. |
| `received`, `painted`, `hardwareDecoded`, `overflows` | Cumulative counts for that viewer. A still window only sends changes and recovery frames. |

These records contain no window titles, pixels or input contents. The
round-trip estimate and local paint time cover different parts of the
pipeline. Adding them cannot determine input-to-display latency. Capture,
encoding and actual display refresh still need separate measurements.

### Command-line equivalent

Use the example addresses only if they are assigned to the cable ports.
Set `APP` and `PACKAGE` as in [Create the endpoints](#create-the-endpoints).
Run the checks first, while the ordinary connection is still available.

```sh
# Mac
python3 "$APP/Contents/Resources/seamless-profile.py" cable-ports --profile "$HOME/DeskflowMac"
python3 "$APP/Contents/Resources/seamless-profile.py" check-link \
  --profile "$HOME/DeskflowMac" --wired 192.168.77.1 192.168.77.2

# Ubuntu
"$PACKAGE/bin/deskflow-seamless-session" cable-ports --profile "$HOME/DeskflowUbuntu"
"$PACKAGE/bin/deskflow-seamless-session" check-link \
  --profile "$HOME/DeskflowUbuntu" --wired 192.168.77.1 192.168.77.2
```

After stopping ordinary Deskflow, use the same order of addresses to start.

```sh
# Mac
python3 "$APP/Contents/Resources/seamless-profile.py" run \
  --profile "$HOME/DeskflowMac" --wired 192.168.77.1 192.168.77.2

# Ubuntu
"$PACKAGE/bin/deskflow-seamless-session" run \
  --profile "$HOME/DeskflowUbuntu" --wired 192.168.77.1 192.168.77.2
```

Use `run --dry-run` with the same arguments to check the launch plan at
any time before starting. Add `--standard-video` to the wired Mac command
to use the standard 30 fps preset. Omit both cable options on each computer
for the saved connection.

## Requirements

- Python 3.9 or later and OpenSSL on both computers. The optional cable
  checks use macOS network tools and Ubuntu's `ip` command from `iproute2`.
- The separate experimental Mac **Core** bundle with the supported signing and
  exact-library policy, including its adjacent `deskflow-windowshare` executable.
  Grant the documented macOS capture and Accessibility permissions to that bundle.
- A matching Linux package and the supported native GNOME Wayland desktop.
  Install and enable the packaged `seamless-windows@deskflow.org` provider as
  described below, subject to its [compatibility contract](gnome-provider/README.md)
  and [Linux package requirements](package-linux.md). Ubuntu system Python needs
  `python3-gi`. Setup never creates a nested desktop or starts input sharing.
- The Mac's LAN address must be reachable from Ubuntu on TCP ports 24870 and
  24871 (or the same explicit replacements on both profiles).
- Stop the regular Deskflow connection on **both** computers before `run`.
  The launcher refuses a competing Core rather than stopping it for you.
  Profile creation, pairing and `run --dry-run` do not require that interruption.

Keep the package in a permanent location before creating a profile. Profiles pin
the executable paths and hashes; replacing a binary requires an explicit saved
setup update before it can start. Keep each profile
path short (for example `~/DeskflowMac` and `~/DeskflowUbuntu`) because private
Core IPC uses a length-limited Unix socket. Creation checks the resolved folder
and full socket pathname before generating identities. Opening an older setup
and requesting a dry-run also reject an overlong folder before reporting
readiness; choose a new shorter setup folder if instructed. These checks do not
move or delete an existing setup or its recovery records.

## Ubuntu provider setup

The Ubuntu controls check desktop support after opening a saved setup. They show
whether it is missing, disabled, out of date, still loaded from an older package,
or unsupported by the current compositor. **Start sharing** stays unavailable
until support is ready. The launcher repeats this read-only check immediately
before starting Core; a prior Ready result cannot bypass it.

1. Create or open the Ubuntu setup and choose **Check Ubuntu support**.
2. If offered, choose **Install support**. Stop Deskflow first. An existing
   provider must be disabled in GNOME Extensions before replacement. Installation
   stages and checks the seven runtime files and keeps the complete old directory
   in a `.deskflow-previous-*` sibling backup. A failed publication restores it.
3. Save your work, sign out and back in when requested. The controls never log
   you out or restart your desktop.
4. Choose **Check Ubuntu support**, then **Enable support** when offered.
   Enablement alone is not readiness: check again after GNOME has loaded it.
5. Start sharing explicitly on both computers when setup is ready.

Equivalent commands, after creating the Ubuntu profile, from its normal desktop:

```sh
"$PACKAGE/bin/deskflow-seamless-session" provider --profile "$HOME/DeskflowUbuntu"
"$PACKAGE/bin/deskflow-seamless-session" provider --profile "$HOME/DeskflowUbuntu" --operation install
"$PACKAGE/bin/deskflow-seamless-session" provider --profile "$HOME/DeskflowUbuntu" --operation enable
```

The default `provider` operation is read-only. Install and enable require the
profile and per-user session locks and refuse any running Core. They never
create a RemoteDesktop session, stop another connection or grant input authority.
Unknown or linked installations are not overwritten. Runtime file revisions are
captured once when GNOME loads the extension module; replacing files or toggling
the extension cannot turn an old loaded module into a current one. This detects
stale deployments on a trusted desktop; it is not executable-memory attestation.

To disable support later, stop window sharing first, then use GNOME Extensions
or `gnome-extensions disable seamless-windows@deskflow.org`. Do not restart Shell
or log out while shared source windows still need restoration.

## Create the endpoints

Use the actual absolute paths to your extracted packages. On the Mac:

```sh
APP="/absolute/path/DeskflowSeamless-Core-Experimental.app"
python3 "$APP/Contents/Resources/seamless-profile.py" init \
  --profile "$HOME/DeskflowMac" --role mac --name MacBook \
  --core "$APP/Contents/MacOS/deskflow-core" \
  --windowshare "$APP/Contents/MacOS/deskflow-windowshare"
```

On Ubuntu:

```sh
PACKAGE="/absolute/path/deskflow-seamless-linux-experimental"
"$PACKAGE/bin/deskflow-seamless-session" init \
  --profile "$HOME/DeskflowUbuntu" --role ubuntu --name JackUbuntu \
  --core "$PACKAGE/libexec/deskflow-seamless-experimental/deskflow-core" \
  --windowshare "$PACKAGE/libexec/deskflow-seamless-experimental/deskflow-windowshare"
```

Initialization generates two local TLS identities and a public `pairing.json`.
Only exchange that **public pairing file** over your trusted SSH connection.
Do not copy either profile directory or its private keys to the other computer.
Names must be different, start with a letter, and contain letters, numbers,
underscores or hyphens. Creation refuses an existing profile directory.

## Pair and inspect

Copy Ubuntu's public file to the Mac as `ubuntu-pairing.json`, and the Mac's
public file to Ubuntu as `mac-pairing.json`. Replace `192.168.1.101` below with
the Mac's current LAN address on **both** commands:

```sh
# Mac
python3 "$APP/Contents/Resources/seamless-profile.py" pair \
  --profile "$HOME/DeskflowMac" --peer /absolute/path/ubuntu-pairing.json \
  --mac-address 192.168.1.101

# Ubuntu
"$PACKAGE/bin/deskflow-seamless-session" pair \
  --profile "$HOME/DeskflowUbuntu" --peer /absolute/path/mac-pairing.json \
  --mac-address 192.168.1.101 --screen 0
```

`--screen` selects the Ubuntu monitor by the runtime's zero-based screen index.
Text clipboard sharing defaults off; add `--clipboard-text` on both pairing
commands to enable it. Core's separate generic clipboard forwarding stays off.

Pairing writes mutual Core and window-stream pins, the reciprocal top/bottom
screen links, and the private runtime configuration. It deliberately omits
`exportWindow`: a normal titlebar drag is the trigger. Pairing does not start
Core, capture, the holding display or the GNOME session.

Inspect each prepared launch without accessing its desktop:

```sh
# Mac
python3 "$APP/Contents/Resources/seamless-profile.py" run \
  --profile "$HOME/DeskflowMac" --dry-run
# Ubuntu
"$PACKAGE/bin/deskflow-seamless-session" run \
  --profile "$HOME/DeskflowUbuntu" --dry-run
```

This checks the saved identities, binaries and generated configuration. It does
not establish desktop permissions, peer availability or that input will work.

## Mac permission readiness

Opening a valid Mac setup runs read-only probes through its actual packaged
Core and window-sharing executables. Core checks its Accessibility trust; the
Host checks its own Accessibility and Screen Recording access and required
native window/holding-display support. No event tap, window capture, network
connection or native input session is created by these probes. Missing private
native capabilities cannot be fixed by granting permissions and are reported
separately.

The same check is available from the command line:

```sh
python3 "$APP/Contents/Resources/seamless-profile.py" permissions \
  --profile "$HOME/DeskflowMac" --operation status
```

Only the explicit **Request permissions** button or `--operation request`
invokes macOS permission prompts. That action requires ordinary Deskflow to be
stopped and retains the setup/session locks in each probe child. A completed
request never counts as readiness: check again after granting access. Rechecking
clears the controls' prior result immediately. The actual `run` command checks
permissions again before launching Core, independently of the controls' result.
`run --dry-run` remains desktop-free. Permission readiness does not establish
successful native capture or full application compatibility.

## Start, use and stop

After stopping regular Deskflow on both computers, run these commands in their
respective desktop terminals. On Ubuntu use a terminal in jack's actual Wayland
session, with its normal session bus. Start Mac first, then Ubuntu:

```sh
# Mac
python3 "$APP/Contents/Resources/seamless-profile.py" run --profile "$HOME/DeskflowMac"
# Ubuntu
"$PACKAGE/bin/deskflow-seamless-session" run --profile "$HOME/DeskflowUbuntu"
```

Once both runtimes connect, use a normal titlebar drag through the top edge.
The setup command's “starting” message is not a connection or transfer receipt.
Detailed runtime stages and failure reasons are written to `logs/session.log`
under each profile. Three rotated backups bound these logs to roughly 64 MiB.

Press **Control+C in the launching terminal** to stop that session. The launcher
requests graceful shutdown over the private socket after checking that the peer
is its own child. It drains logs during restoration; if shutdown fails it signals
only its own child, retains the restore journal and reports the failure.
Terminal hangup and termination requests use the same graceful shutdown path.
**Control+Option+Shift+Left** returns the cursor to the Mac; stopping the session
restores shared source windows. These are different operations.

Stop both experimental endpoints before restarting regular Deskflow. Nothing in
this launcher changes ordinary Deskflow settings or automatically resumes it.

## Changes, failures and recovery

`inspect --profile DIRECTORY` returns validated public setup information without
starting input. The GUI's pairing-file export uses that validated public identity,
not arbitrary replacement contents of the local `pairing.json` copy.
Inspection reports `packageReady: false` if the saved binaries changed or went
missing; it still validates identities and saved configuration. It never approves
replacement bytes. The GUI also supplies its current executable paths so a setup
bound to a different package requires the explicit update action.

`session.json` records the launch time, owned process, stop request, exit code,
shutdown method (including any signal fallback) and launcher error.
It is historical evidence, not proof a recorded PID is still
alive. Each profile has an exclusive session lock. A second run, pairing or
update operation is refused while that lock is held. A separate per-user lock also
prevents two different profiles from launching competing experimental sessions.

For a **new peer**, create a new profile and pair it. Package, address, monitor
and copied-text changes can retain the existing pairing. Stop and restore the
experimental session before updating; no ordinary connection needs to stop for
the update itself. For example, using the new package's launcher:

```sh
python3 "$APP/Contents/Resources/seamless-profile.py" update \
  --profile "$HOME/DeskflowMac" \
  --core "$APP/Contents/MacOS/deskflow-core" \
  --windowshare "$APP/Contents/MacOS/deskflow-windowshare"

"$PACKAGE/bin/deskflow-seamless-session" update \
  --profile "$HOME/DeskflowUbuntu" \
  --core "$PACKAGE/libexec/deskflow-seamless-experimental/deskflow-core" \
  --windowshare "$PACKAGE/libexec/deskflow-seamless-experimental/deskflow-windowshare"
```

Optional `--mac-address`, `--core-port`, `--window-port`, `--screen`, and
`--clipboard-text`/`--no-clipboard-text` update only those connection settings.
Unspecified values stay unchanged. Peer fingerprints, names and private keys
cannot be replaced by this operation. The old package may already be missing;
its saved identity and configuration must still validate before update.

The update prepares a complete private `configurations/<generation>` directory,
validates it, saves the previous descriptor in `profile.previous.json`, then
atomically selects the new version-2 `profile.json`. Launch uses only that
descriptor's generation. An interruption before selection leaves the old
descriptor selected; unused directories are retained for diagnosis. Existing
version-1 setups remain readable. Older launchers reject the version-2 schema
rather than silently running a stale configuration. Updates do not install or
enable the Ubuntu provider; update that component separately as described above.

Keep the old package, profile history and especially `restore.json` until any
outstanding restoration has completed. Do not erase a
restore journal to get past a failure. Native recovery remains responsible for
restoring sources after process failure; a launcher exit alone does not prove
that every source was restored.

Offline launcher checks (no desktop capture):

```sh
python3 deploy/windowshare/seamless-profile-tests.py
python3 deploy/windowshare/package-linux-tests.py
```
