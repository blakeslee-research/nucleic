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
