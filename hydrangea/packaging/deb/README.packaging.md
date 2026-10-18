# hydrangead package notes

`hydrangead` is the Hydrangea host daemon. This package installs:

| Path | What |
|---|---|
| `/usr/bin/hydrangead` | the daemon and its clients (`hydrangead control`, `hydrangead pair`) |
| `/usr/lib/systemd/system/hydrangead.service` | the unit: user `hydrangead`, state `/var/lib/hydrangead`, sockets in `/run/hydrangead` |
| `/etc/hydrangead/config.json` | the configuration (a conffile; LAN transport on, `hydrangead` group may use the control socket) |
| `/usr/share/doc/hydrangead/examples/rung2.conf` | the systemd drop-in for rung 2 (uid 0, `Delegate=yes`); not installed |
| `/usr/share/doc/hydrangead/examples/config.rung2.json` | the configuration for rung 2 |

The postinst creates the `hydrangead` account and `/var/lib/hydrangead` (0700), then enables and
(re)starts the unit when systemd is running.

## First use

```sh
hydrangead --check                    # which rung, and why not a better one
hydrangead control status             # needs the hydrangead group (or root)
hydrangead pair --open                # prints a pairing code, waits for a device, asks y/N
hydrangead pair --code <code>         # on the other host: join the first host's mesh
```

Add an operator to the control group with `usermod -aG hydrangead <user>`.

## Rung 2

Rung 2 (the hydrangeaOS host-kernel gate, containers under `crun`) is a different identity: uid 0
with `CAP_MAC_ADMIN`, in the service cgroup that the kernel's `hydrangeaos_gate.writer=` boot
parameter names (`/system.slice/hydrangead.service`). Install
`examples/rung2.conf` as `/etc/systemd/system/hydrangead.service.d/rung2.conf`, set
`workspaces.writerCgroup` as in `examples/config.rung2.json`, and restart. `hydrangead --check` as
root names each missing piece. `Recommends` carries the run-time tools: `crun` (rung 2),
`cloud-hypervisor`, `virtiofsd` and `util-linux` (the L2 microVM rung).

## Removing

`apt remove hydrangead` keeps `/var/lib/hydrangead` (the node's identity and paired devices);
`apt purge hydrangead` deletes it, the configuration and the account.
