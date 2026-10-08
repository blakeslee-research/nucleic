# Hydrangea: demo video script

**Runtime:** about 2:05 at 150 words per minute (≈320 words of voiceover)
**Format:** first-person founder voiceover over screen recordings, with an on-camera intro and close
**Filming:** two Macs (a MacBook as "Laptop" and a desktop as "Desk") and an iPhone

---

### 0:00–0:10 · Cold open

**VISUAL:** Black screen. A Nucleic transcript streams on the Laptop. The lid slams shut and the screen cuts to black.

**VO:**
> An AI agent can work for hours now. But it lives on one machine. Close the laptop, lose the battery, and the work goes with it, along with everything the agent knew.

### 0:10–0:20 · Founder

**VISUAL:** Andrew on camera, simple background. Lower third: *Andrew Blakeslee Moore · Founder, Blakeslee Research*

**VO (on camera):**
> I'm Andrew Blakeslee Moore, founder of Blakeslee Research. We built Hydrangea, a persistence and mesh layer that makes all of your machines act like one computer that never loses an agent's work.

### 0:20–0:50 · Persistence: one body of data

**VISUAL:** An animated diagram over a dimmed session.
1. A live session splits into four labeled streams: **working tree**, **staged index**, **unpushed history**, **agent memory**.
2. The streams cut into uneven chunks (content-defined boundaries), each gets a padlock, and each label turns into a hash.
3. Chunks fly to the Desk icon. The Desk shows ✓ verified while the content stays scrambled.
4. Cut to a real UI shot: the Hydrangea restore browser showing that session's snapshot timeline.

**VO:**
> Every twenty seconds, Hydrangea snapshots each live session. Not just commits: the uncommitted files, the staged index as its own tree, unpushed history, and the agent's own memory.
> All of it is cut into content-defined chunks, encrypted, and addressed by hash. Unchanged bytes never travel twice, and a machine holding a copy can verify it without being able to read it.
> Placement is deterministic. Every node works out where the copies go, so there's no coordinator.

*Optional on-screen caption:* `AES-256-GCM · FastCDC · rendezvous placement · verify-without-decrypt`

### 0:50–1:05 · The mesh: a private fabric

**VISUAL:** The real **Settings ▸ Hydrangea ▸ Diagnostics ▸ Network activity** flow map with *Animate* on. Packets move between Laptop, Desk and iPhone. Caption chips appear one after another: `LAN` · `Tailnet` · `Direct` · `Relay: ciphertext only`.

**VO:**
> Those copies move over a private, end-to-end encrypted mesh: the local network, Tailnet, a direct hole-punched path, or a relay that only ever sees ciphertext. No server holds anything readable, and no machine is the home machine.

### 1:05–1:40 · Live demo: Nucleic on Hydrangea

**VISUAL A (1:05):** The Nucleic window on the Laptop. Type a prompt and send. The agent hits a gated command, the iPhone shows the approval card, tap **Allow**, and it collapses on the Mac too.

**VO:**
> This is Nucleic, our frontend. I'll start an agent on my laptop and approve its command from my phone.

**VISUAL B (1:13):** Pull the Laptop's power cable and close the lid. Split screen with the Desk: the session appears there and keeps streaming. The iPhone shows it running on "Desk".

**VO:**
> Now I unplug and close the lid. Before it sleeps, the laptop evacuates: the session moves to my desktop and keeps going.

**VISUAL C (1:22):** A wide shot of a hand pulling the Desk's power cord mid-turn, and the Desk screen dies. Cut to the Laptop (lid open): the session reappears with a "Resuscitated" state. Show the diff view: the same uncommitted files, with the staged and unstaged split intact. The transcript continues with the agent referring back to its earlier work.

**VO:**
> Now the hard case. I pull the desktop's power cord mid-task, with no warning. The laptop notices and rebuilds the workspace from encrypted chunks: the same dirty files, the same staged changes. The agent picks up with its own memory. Seconds lost, not a day's work.

### 1:40–1:52 · The platform

**VISUAL:** A layer diagram. At the bottom, **Hydrangea** (durability · mesh · continuity · locks). On top, the **Nucleic** tile, then two ghosted tiles labeled *your agent app* and *your agent app*. A short code card: `let node = HydrangeaNode(...)`.

**VO:**
> Nucleic is one frontend. Hydrangea is an SDK, so any agent app can embed it and get durability, the mesh, and continuity built in.

### 1:52–2:05 · Proof and close

**VISUAL:** A fast-scrolling `git log` with a counter ticking up to **7,500+ commits**. Many entries are authored by "Nucleic". Cut back to Andrew on camera, then the Hydrangea wordmark.

**VO:**
> We built it with itself: more than seventy-five hundred commits since June, most of them written by agents running on Hydrangea. Several users are in the beta today.
> *(on camera)* Agents shouldn't live on one machine. They should live on all of them.

**END CARD:** Hydrangea · Blakeslee Research · URL

---

## Production notes

**Things to check before filming.** Evacuation and Resuscitation are treated as shipped in this script; these items still affect whether the demo will actually run:
- **Two-Mac transfer:** a live two-Mac session transfer has never been validated end to end. Evacuation (beat B) depends on it. Rehearse it on the two filming Macs first.
- **Resuscitation depends on unfinished work:**
  - It needs the per-session ownership check (ownership is still hard-coded to 1).
  - Its owner decision also depends on live project convergence across hosts, which is only at phase 1 today.
- **Expect lost seconds:** Resuscitation restores from the last snapshot, so the in-flight turn and up to about 20 seconds of edits are lost. The script says "seconds lost" on purpose. Don't promise that "nothing was lost."
- **Copy count:** with two Macs, the copy set is one peer, and the phone never holds copies. Don't show "2 copies" on screen.
- **Recording build:** record a Release build on real Macs. The network activity pane has never been checked visually, and a Debug build freezes on the Home screen inside the VM, so do a dry run of that shot.

**Numbers that hold as of 2026-10-05:**
- 7,572 commits since 2026-06-11, about 1,250 of them authored as "Nucleic".
- About 84K lines of Hydrangea SDK source and about 229K lines of tests.

Total line counts are left out of the voiceover because the app and the SDK keep twin copies of the same files, which would inflate any total. Re-run the commit count on the day you record.

**Where the visuals come from:**
- **Real UI:** the restore browser, the network activity flow map, the run-target picker, and iPhone approvals.
- **Motion graphics:** the chunking pipeline and the layer diagram.

**If you need to cut 15 seconds:** drop the optional caption at 0:50 and shorten the platform beat to: "Nucleic is one frontend; any agent app can embed Hydrangea."
