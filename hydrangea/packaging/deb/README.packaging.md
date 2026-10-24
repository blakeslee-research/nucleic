# hydrangead package notes

`hydrangead` is the Hydrangea host daemon. This package installs:

| Path | What |
|---|---|
| `/usr/bin/hydrangead` | the daemon and its clients (`hydrangead control`, `hydrangead pair`, `hydrangead login`) |
| `/usr/lib/systemd/system/hydrangead.service` | the unit: user `hydrangead`, state `/var/lib/hydrangead`, sockets in `/run/hydrangead` |
| `/etc/hydrangead/config.json` | the configuration (a conffile; LAN transport on, `hydrangead` group may use the control socket) |
| `/usr/share/doc/hydrangead/examples/rung2.conf` | the systemd drop-in for rung 2 (uid 0, `Delegate=yes`); not installed |
| `/usr/share/doc/hydrangead/examples/config.rung2.json` | the configuration for rung 2 |

The postinst creates the `hydrangead` account and `/var/lib/hydrangead` (0700), then enables and
(re)starts the unit when systemd is running.
The unit sets `LimitNOFILE=65536`, because systemd's default of 1024 is too few descriptors for a daemon with many open transcripts, sockets and SQLite files.

## First use

```sh
hydrangead --check                    # which rung, and why not a better one
hydrangead control status             # needs the hydrangead group (or root)
hydrangead pair --open                # prints a pairing code, waits for a device, asks y/N
hydrangead pair --code <code>         # on the other host: join the first host's mesh
```

Add an operator to the control group with `usermod -aG hydrangead <user>`.

## Provider keys and sessions

The service account has no home, so an agent CLI's own login does not exist for it. Give a provider
key to the daemon instead: a file `credential.<kind>` (one line, the key) in
`/var/lib/hydrangead/node/hydrangea/secrets/` (a 0700 directory, files 0600, owned by `hydrangead`).
The kinds are `anthropic-api-key`, `openai-api-key` and `xai-api-key`; the daemon puts the key in
the provider's own variable (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `XAI_API_KEY`) for every agent
process it starts, whether on the host or in a session container, on a first turn or a resumed one.

## Subscription logins (Claude, Codex, Grok)

A provider subscription (not an API key) is signed in with `hydrangead login`, as the service
account, because the login is stored with the daemon's secrets:

```sh
sudo -u hydrangead hydrangead login            # lists the providers and the state of each login
sudo -u hydrangead hydrangead login codex      # prints an address; paste back what the browser ends with
hydrangead --check                             # the "credentials" section: signed in, or NEEDS LOGIN
```

The host needs no browser and no listener. `login` prints the provider's consent address; open it
on any machine, sign in, and paste into the prompt what you get: the code the provider's page shows
(Claude) or the whole address the browser was sent to (Codex, Grok; that address will not load,
copy it from the address bar). The result is the provider's own credential file, kept as
`credential.claude-oauth`, `credential.codex-auth` or `credential.grok-auth` beside the keys
(0600), with a `.status` file the daemon keeps next to it. A running daemon needs no restart.

The daemon refreshes each login through its provider's plugin: before a run when the login is
older than `credentials.refreshAfterSeconds` (default 3600), and every
`credentials.refreshCheckSeconds` (default 600) with no run asking. A refresh the provider rejects
(the refresh token was revoked, or rotated by a login somewhere else) marks the kind **NEEDS LOGIN**:
the daemon stops handing it to runs, `hydrangead --check` and `hydrangead control status` say so,
and `hydrangead login <provider>` is the cure. A refresh that fails for another reason (network,
a 5xx) keeps the login in use and is tried again after a minute.

A stored API key for the same provider outranks its subscription login, as in the provider's CLI.
Claude's access token reaches every run in `CLAUDE_CODE_OAUTH_TOKEN`, host or container. Codex and
Grok read their login from a home directory, so a host run is pointed at one the daemon keeps
(`CODEX_HOME`, `GROK_HOME`, under `.../secrets/home/<kind>/`, which also holds that CLI's
session files); a run in a session container gets no Codex or Grok login yet. The login commands
here use no control-socket verb: the secret does not cross the socket.

Sessions survive a restart (`systemctl restart hydrangead`, a crash, a reboot). Their table and each
session's complete event transcript live in `/var/lib/hydrangead/node/hydrangea/sessions/`
(`<id>.session.json`, `<id>.events.jsonl`); after the restart `hydrangead control sessions` lists them
`resumable`, `hydrangead control events <session>` reads any cursor, from 0 on, from the same
cursors, and the next `hydrangead control input <session> <text>` resumes the provider's session.
`sessions.eventBacklog` bounds only the in-memory window of recent events, not the transcript on
disk. A turn that was running when the daemon stopped, and inputs queued behind it, are not
carried over. `hydrangead control stop <session>` ends a session for good; its transcript stays
readable until the daemon drops the oldest finished sessions (it keeps 64), which deletes it. The
transcript grows with the session (an event is a few hundred bytes to some kilobytes of text), so
`/var/lib/hydrangead` needs room for active and finished sessions; a record cut short by a crash is
dropped on the next start, with a line in the journal.

## Rung 2

Rung 2 (the hydrangeaOS host-kernel gate, containers under `crun`) is a different identity: uid 0
with `CAP_MAC_ADMIN`, in the service cgroup that the kernel's `hydrangeaos_gate.writer=` boot
parameter names (`/system.slice/hydrangead.service`). Install
`examples/rung2.conf` as `/etc/systemd/system/hydrangead.service.d/rung2.conf`, set
`workspaces.writerCgroup` as in `examples/config.rung2.json`, and restart. `hydrangead --check` as
root names each missing piece. On rung 2 each session's agent runs in the session's own container
(image `workspaces.image`, the session's working directory mounted at its own path, the tool
endpoint's socket relayed in from `/run/hydrangead/ws/`), so the agent CLI must be in that image;
stopping the session removes the container. `Recommends` carries the run-time tools: `crun` (rung 2),
`cloud-hypervisor`, `virtiofsd` and `util-linux` (the L2 microVM rung).

## Removing

`apt remove hydrangead` keeps `/var/lib/hydrangead` (the node's identity and paired devices);
`apt purge hydrangead` deletes it, the configuration and the account.
