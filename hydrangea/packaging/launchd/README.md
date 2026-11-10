# hydrangead under launchd

A Darwin host runs the daemon shell-only, as a service account, with the same control socket and
pairing as on Linux. There is no rung 2 on Darwin (the host-kernel engine is Linux-only), and the
daemon's `--check` says so. The plist sets `NumberOfFiles` to 65536 in both `SoftResourceLimits` and `HardResourceLimits`, because launchd's default soft limit of 256 is too few descriptors for the daemon.

**Status: written and parsed, not run on macOS.** D1 slice 7 was validated on Linux only. The
plist is well-formed XML and every path in it agrees with `config.json` here (a test pins both);
the load commands below are the standard ones and have not been exercised.

## Install

```sh
# the account: no login, no home directory of its own beyond the state directory
sudo dscl . -create /Groups/_hydrangead PrimaryGroupID 399
sudo dscl . -create /Groups/_hydrangead RealName "Hydrangea host daemon"
sudo dscl . -create /Users/_hydrangead UniqueID 399
sudo dscl . -create /Users/_hydrangead PrimaryGroupID 399
sudo dscl . -create /Users/_hydrangead UserShell /usr/bin/false
sudo dscl . -create /Users/_hydrangead NFSHomeDirectory /var/db/hydrangead
sudo dscl . -create /Users/_hydrangead RealName "Hydrangea host daemon"

sudo install -d -o _hydrangead -g _hydrangead -m 0700 /var/db/hydrangead /var/db/hydrangead/run
sudo install -d -m 0755 /usr/local/etc/hydrangead
sudo install -m 0644 config.json /usr/local/etc/hydrangead/config.json
sudo install -m 0755 hydrangead /usr/local/bin/hydrangead
sudo install -o root -g wheel -m 0644 xyz.blakeslee.hydrangea.hydrangead.plist \
    /Library/LaunchDaemons/xyz.blakeslee.hydrangea.hydrangead.plist

sudo launchctl bootstrap system /Library/LaunchDaemons/xyz.blakeslee.hydrangea.hydrangead.plist
```

`config.json` lets the `admin` group use the control socket, so an administrator can run
`hydrangead control status` and `hydrangead pair --open` without sudo. The state directory holds
the node's identity, paired devices and secrets (0600 files in a 0700 directory), not the login
keychain: a daemon account has none.

## Operate

```sh
hydrangead --check --config /usr/local/etc/hydrangead/config.json
hydrangead pair --config /usr/local/etc/hydrangead/config.json --open
sudo -u _hydrangead hydrangead login --config /usr/local/etc/hydrangead/config.json codex   # a provider subscription
sudo launchctl kickstart -k system/xyz.blakeslee.hydrangea.hydrangead   # restart
sudo launchctl bootout system /Library/LaunchDaemons/xyz.blakeslee.hydrangea.hydrangead.plist   # stop
```

## Agent mode: a per-user LaunchAgent (the default on a Mac with a user)

Node tenancy plan §3.11-§3.12 (wave T0, owner decision 7). In agent mode the daemon runs as you,
in your `gui/<uid>` domain, so a product running as you can reach its control socket without any
groups. It runs beside Nucleic without colliding with it:

| | Nucleic.app | `hydrangead` (agent mode) |
|---|---|---|
| state | `~/Library/Application Support/Nucleic` | `~/Library/Application Support/Hydrangea/hydrangead` |
| sockets | `<dataRoot>/run/*.sock` | `~/.hydrangea/run/` (short: Darwin's `sun_path` is 104 bytes) |
| LAN port | its channel port, 43760-43764 | 43770, strict (`node.lanPort`) |
| Bonjour name | the computer's name | `<host> (hydrangead)` (`node.serviceName`) |
| store claim | (app hook pending) | `<state>/node/hydrangea/owner.lock` |
| git | in-process gate of 6 | in-process gate of 6, plus the shared cap in `~/.hydrangea/run/git-slots` |

**Status: written, rendered and parsed, not run on macOS yet.** `agent/xyz.blakeslee.hydrangea.hydrangead.plist`
is the renderer's output for the home `__HOME__` (a test pins the two byte for byte). launchd does
not expand `~`, so the installed copy carries your home directory.

### Install

```sh
sudo install -m 0755 hydrangead /usr/local/bin/hydrangead
hydrangead install --user --print            # look at the plist first; changes nothing
hydrangead install --user                    # write it and load it
```

`install --user` creates the state directory and `~/.hydrangea/run` (both 0700) and
`~/Library/Logs`, writes `config.json` in the state directory only if there is none (agent-mode
directories, the LAN transport on port 43770, `git.hostCap` on), writes
`~/Library/LaunchAgents/xyz.blakeslee.hydrangea.hydrangead.plist` (0644), then runs
`launchctl bootout gui/$(id -u)/xyz.blakeslee.hydrangea.hydrangead` (ignored if nothing was loaded)
and `launchctl bootstrap gui/$(id -u) <plist>`. `--no-load` stops after writing; `--binary <path>`
names another executable (the default is the one you ran).

The same by hand:

```sh
state="$HOME/Library/Application Support/Hydrangea/hydrangead"
install -d -m 0700 "$state" "$HOME/.hydrangea/run"
mkdir -p "$HOME/Library/Logs" "$HOME/Library/LaunchAgents"
hydrangead install --user --print > "$HOME/Library/LaunchAgents/xyz.blakeslee.hydrangea.hydrangead.plist"
# or from the packaged copy:
# sed "s|__HOME__|$HOME|g" agent/xyz.blakeslee.hydrangea.hydrangead.plist > "$HOME/Library/LaunchAgents/xyz.blakeslee.hydrangea.hydrangead.plist"
# then write "$state/config.json" (`hydrangead install --user --no-load` writes the default one)
launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/xyz.blakeslee.hydrangea.hydrangead.plist"
```

### Operate

```sh
cfg="$HOME/Library/Application Support/Hydrangea/hydrangead/config.json"
hydrangead --check --config "$cfg"           # the "coexistence" block: mode, store claim, port, Bonjour, sockets, git
hydrangead control --config "$cfg" status
hydrangead pair --config "$cfg" --open
launchctl print gui/$(id -u)/xyz.blakeslee.hydrangea.hydrangead   # state, pid, last exit
launchctl kickstart -k gui/$(id -u)/xyz.blakeslee.hydrangea.hydrangead   # restart
tail -f "$HOME/Library/Logs/hydrangead.log"
hydrangead uninstall --user                  # bootout and remove the plist; the state is kept
```

The label is the LaunchDaemon's: load one mode or the other on a Mac, never both. A second
`hydrangead` (or any node) pointed at a store root that is already open fails at start with
`the Hydrangea store at … is already claimed by pid … (hydrangead …)`; a root last claimed under
another host ID is refused too (remove its `hydrangea/owner.json` only if the identity change is
intended).
