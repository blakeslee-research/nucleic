# Nucleic — Local/Peer UI Parity Audit

Status: Phase-0 tracking baseline, 2026-09-03. Architecture: approved; implementation statuses
below are not claims that the code has been migrated.

This curates the six read-only reports in [`docs/parity-audit/raw/`](parity-audit/raw/) into the
shipping checklist for HYDRANGEA_SDK_DESIGN §10. The reports were captured against `ade56ce61`;
source anchors below were rechecked against this worktree at `907cb26a7a`. A row is one logical
site under report 03's counting rules. Where its table compressed sites, this ledger splits only
the entries needed to reproduce its published totals: 35 SessionDetail + 21 Root + 55 other app +
51 AppStore = **162**.

Classification is the report's behavior class: **DRIFT**, **IMPLICIT DRIFT**, **CAPABILITY**,
**OWNERSHIP**, or **PRODUCT**. Genericity is where the data/verb belongs: **GENERIC** Hydrangea
projection vocabulary, **AGENT-GENERIC** agent-host behavior, or **NUCLEIC** product schema. Status
is **OPEN** (must migrate), **KEEP** (correct behavior, re-home behind projection/router),
**ALLOWLIST** (intentional PRODUCT branch), or **EXCEPTION** (explicit physical-owner limitation).
Phase numbers refer to HYDRANGEA_SDK_DESIGN §10.14.

## 1. The 162-site checklist

### 1.1 `Sources/NucleicApp/SessionDetailView.swift` — 35

| ID | file:line | branch/read | Local behavior | Peer behavior today | Class | Bucket | Fix | Status |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| SD01 | `Sources/NucleicApp/SessionDetailView.swift:218` | `openHostID ?? "local"` | local task key | owner-id task key | OWNERSHIP | GENERIC | P3–4 | KEEP |
| SD02 | `:268` | local `project(...).nvrsionActive` | real mode | nil → false | IMPLICIT DRIFT | NUCLEIC | P2/P4 | OPEN |
| SD03 | `Sources/NucleicApp/SessionDetailView.swift:520` | `openHostID == nil` | refresh worker tokens | skipped | DRIFT | AGENT-GENERIC | P2/P4 | CLOSED — unconditional projection-tree refresh |
| SD04 | `:642` | local project lookup | Build/Run toolbar | absent | IMPLICIT DRIFT | NUCLEIC | P2–4 | OPEN |
| SD05 | `:650` | local nvrsion flag | git-menu section | never renders | IMPLICIT DRIFT | NUCLEIC | P2–4 | OPEN |
| SD06 | `:654` | local-only running pool | busy gate correct | falsely enabled | IMPLICIT DRIFT | AGENT-GENERIC | P2/P4 | OPEN |
| SD07 | `:669`, `:1760` | target from local project | correct merge labels | fall back to main | DRIFT | GENERIC | P1/P4 | OPEN |
| SD08 | `:684` | session worktree path | Terminal opens | silent nil | IMPLICIT DRIFT | GENERIC | P4 | EXCEPTION |
| SD09 | `:675–731` | sheet needs local project | PR sheet works | enabled item, empty sheet | IMPLICIT DRIFT | NUCLEIC | P2–4 | OPEN |
| SD10 | `:685` | session worktree path | Finder opens | silent nil | IMPLICIT DRIFT | GENERIC | P4 | EXCEPTION |
| SD11 | `:691` | copy worktree path | copies path | copies nothing | IMPLICIT DRIFT | GENERIC | P4 | EXCEPTION |
| SD12 | `:696` | local lock method | releases + notes | no-op but claims success | DRIFT | AGENT-GENERIC | P1/P3–4 | OPEN |
| SD13 | `:713` | controller-backed diagnostic | report generated | explicit failed event | DRIFT | NUCLEIC | P2–4 | EXCEPTION — owner-only artifact (§10.11) |
| SD14 | `:719` | controller-backed export | export works | explicit failed event | DRIFT | NUCLEIC | P2–4 | EXCEPTION — owner-only artifact (§10.11) |
| SD15 | `:724` | owner-routed discard | local delete | remote delete verb | OWNERSHIP | AGENT-GENERIC | P3–4 | KEEP |
| SD16 | `:844–845` | origin-aware project summary | control/Orchestra gate | same | OWNERSHIP | NUCLEIC | P2/P4 | KEEP |
| SD17 | `:1513` | local project record | real control/destination | false/main fallback | IMPLICIT DRIFT | NUCLEIC | P1–2/P4 | OPEN |
| SD18 | `:1665` | local project/PR state | PR chip | absent | IMPLICIT DRIFT | NUCLEIC | P2–4 | OPEN |
| SD19 | `Sources/NucleicApp/SessionDetailView.swift:1702` | `openHostID == nil` | worker-token rollup | nil | DRIFT | GENERIC | P1–2/P4 | CLOSED — projected worker-tree rollup |
| SD20 | `:1767` | local branch loader | branch menu | empty | IMPLICIT DRIFT | GENERIC | P1/P4 | OPEN |
| SD21 | `:1867`, `:5802` | local project root | paths relativize/linkify | degraded | IMPLICIT DRIFT | GENERIC | P1/P4 | OPEN |
| SD22 | `:2972` | remote forces `onSkip=nil` | Skip available | hidden | DRIFT | AGENT-GENERIC | P1/P3–4 | OPEN |
| SD23 | `:3001` | local-host lock card | contention shown | hidden | DRIFT | AGENT-GENERIC | P2–4 | OPEN |
| SD24 | `:3011` | projected stall note | card shown | same | OWNERSHIP | AGENT-GENERIC | P2/P4 | KEEP |
| SD25 | `:3018` | `canResolveProcessStall` | answerable | buttons iff bit | CAPABILITY | AGENT-GENERIC | P4 | KEEP |
| SD26 | `:3025` | projected host label | no owner label | names owner | CAPABILITY | GENERIC | P4 | KEEP |
| SD27 | `:3033` | local-only context-switch offer | card shown | suppressed | DRIFT | NUCLEIC | P2–4 | OPEN |
| SD28 | `:3045` | local-only autoship PR offer | card shown | suppressed | DRIFT | NUCLEIC | P2–4 | OPEN |
| SD29 | `:3056` | local-only project-misroute | banner shown | suppressed | DRIFT | NUCLEIC | P2–4 | OPEN |
| SD30 | `Sources/NucleicApp/SessionDetailView.swift:3115` | local-only working workers | composer bar | absent | DRIFT | NUCLEIC | P1–2/P4 | CLOSED — projected current-wave progress |
| SD31 | `Sources/NucleicApp/SessionDetailView.swift:3134` | local-only worker lock refresh | refreshes | skipped | DRIFT | AGENT-GENERIC | P2–4 | CLOSED — projected worker enumeration |
| SD32 | `:3700` | local-only Interject | button | hidden | DRIFT | AGENT-GENERIC | P1/P3–4 | OPEN |
| SD33 | `:3886` | owner-local auto reconcile | owner reconciles | viewer abstains | OWNERSHIP | NUCLEIC | P3–4 | KEEP |
| SD34 | `:3947` | local-only monitoring stop | Stop watching | hidden | DRIFT | AGENT-GENERIC | P1/P3–4 | OPEN |
| SD35 | `:4334`, `:4350` | local project guard | promote trunk/session | silent return | IMPLICIT DRIFT | NUCLEIC | P2–4 | OPEN |

### 1.2 `Sources/NucleicApp/RootView.swift` — 21

| ID | file:line | branch/read | Local behavior | Peer behavior today | Class | Bucket | Fix | Status |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| R01 | `Sources/NucleicApp/RootView.swift:256–265` | `ProjectSummary.isRemote` | `ProjectView` | `RemoteProjectView` | PRODUCT | NUCLEIC | P4 | ALLOWLIST |
| R02 | `:373` | local `openSessionHasWorkers` | auto-opens Workers | never fires | IMPLICIT DRIFT | GENERIC | P1–2/P4 | OPEN |
| R03 | `:593` | local `deadlockedSessions` | deadlock badge | blind | IMPLICIT DRIFT | AGENT-GENERIC | P2–4 | OPEN |
| R04 | `:701` | origin-aware session pool | local rows | peer rows | OWNERSHIP | GENERIC | P2/P4 | KEEP |
| R05 | `:875`, `:887` | controller `liveSnapshot` | PiP/window opens | nil | IMPLICIT DRIFT | NUCLEIC | P2/P4 | OPEN |
| R06 | `:959` | remote project hides local menu | project settings | absent | DRIFT | NUCLEIC | P2–4 | OPEN |
| R07 | `:999–1004` | `project.isRemote` | no marker | globe/mesh copy | PRODUCT | NUCLEIC | P4 | ALLOWLIST |
| R08 | `:1063` | local running pool | busy gate | falsely idle | IMPLICIT DRIFT | AGENT-GENERIC | P2/P4 | OPEN |
| R09 | `:1359–1365` | moved tombstone | n/a | “Moved to” | PRODUCT | GENERIC | P4 | ALLOWLIST |
| R10 | `:1371` | summary host id | no owner label | host name | PRODUCT | GENERIC | P4 | ALLOWLIST |
| R11 | `:1381` | host-qualified selection | correct | correct | OWNERSHIP | GENERIC | P2/P4 | KEEP |
| R12 | `:1382` | local wait set | lock-wait chip | absent | IMPLICIT DRIFT | AGENT-GENERIC | P2–4 | OPEN |
| R13 | `:1384` | origin-aware Orchestra activity | correct | correct | OWNERSHIP | NUCLEIC | P2/P4 | KEEP |
| R14 | `:1395` | tombstone suppresses badges | normal badges | none | PRODUCT | GENERIC | P4 | ALLOWLIST |
| R15 | `Sources/NucleicApp/RootView.swift:1441` | `summary.hostID == nil` | autoship alarm/ack | suppressed | DRIFT | NUCLEIC | P2–4 | CLOSED — destination-addressed product command |
| R16 | `:1415` | `summary.hostID == nil` | awaiting-input affordance | suppressed | DRIFT | AGENT-GENERIC | P2–4 | OPEN |
| R17 | `:1439` | transfer destinations | move menu | peer targets | PRODUCT | AGENT-GENERIC | P4 | ALLOWLIST |
| R18 | `:1542` | moved destination | normal row | tombstone | PRODUCT | GENERIC | P4 | ALLOWLIST |
| R19 | `:1711` | remote host name | no location subtitle | “On X” | PRODUCT | GENERIC | P4 | ALLOWLIST |
| R20 | `:1724` | folded host label | none | host chip | PRODUCT | GENERIC | P4 | ALLOWLIST |
| R21 | `:1733`, `:1739`, `:1748`, `:1764`, `:1787` | tombstone badge policy | badges | suppressed | PRODUCT | NUCLEIC | P4 | ALLOWLIST |

### 1.3 Other `Sources/NucleicApp` — 55

| ID | file:line | branch/read | Local behavior | Peer behavior today | Class | Bucket | Fix | Status |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| A01 | `Sources/NucleicApp/ControlPanelView.swift:104` | filters `holder.hostID == nil` | holders counted | peer holders dropped | DRIFT | AGENT-GENERIC | P2–4 | OPEN |
| A02 | `ControlPanelView.swift:194`, `:453`, `:508` | local deadlock set | section/count | absent | IMPLICIT DRIFT | AGENT-GENERIC | P2–4 | OPEN |
| A03 | `ControlPanelView.swift:635`, `:643` | host-qualified opener | opens local | opens owner | OWNERSHIP | GENERIC | P3–4 | KEEP |
| A04 | `ControlPanelView.swift:645` | waiter host label | plain row | host-tagged | OWNERSHIP | GENERIC | P2/P4 | KEEP |
| A05 | `ControlPanelView.swift:999` | release only for nil host | Release | unavailable | DRIFT | AGENT-GENERIC | P1/P3–4 | OPEN |
| A06 | `Sources/NucleicApp/Panels/WorkersPanel.swift:30` | local worker summaries | worker rows | empty panel | IMPLICIT DRIFT | GENERIC | P1–2/P4 | OPEN |
| A07 | `WorkersPanel.swift:61`, `:202`, `:390` | local queued set | queued badges | empty | IMPLICIT DRIFT | AGENT-GENERIC | P1–2/P4 | OPEN |
| A08 | `WorkersPanel.swift:95` | host-qualified selection | correct | correct | OWNERSHIP | GENERIC | P2/P4 | KEEP |
| A09 | `WorkersPanel.swift:429` | controller lock notes | timeline | empty | IMPLICIT DRIFT | AGENT-GENERIC | P2–4 | OPEN |
| A10 | `Sources/NucleicApp/Panels/PaneledChatView.swift:87` | local project root | root available | nil | IMPLICIT DRIFT | GENERIC | P1/P4 | OPEN |
| A11 | `PaneledChatView.swift:100`, `:102` | transcript + approvals | plan detection | same | OWNERSHIP | AGENT-GENERIC | P2/P4 | KEEP |
| A12 | `PaneledChatView.swift:134–135` | local worker anchor/list | count | zero | IMPLICIT DRIFT | GENERIC | P1–2/P4 | OPEN |
| A13 | `Sources/NucleicApp/Panels/PlanPanel.swift:27`, `:34` | transcript + approvals | plan panel | same | OWNERSHIP | AGENT-GENERIC | P2/P4 | KEEP |
| A14 | `Sources/NucleicApp/TranscriptRow.swift:597` | local project root | path linkification | nil | IMPLICIT DRIFT | GENERIC | P1/P4 | OPEN |
| A15 | `TranscriptRow.swift:3350` | local queued set | queued worker row | empty | IMPLICIT DRIFT | AGENT-GENERIC | P1–2/P4 | OPEN |
| A16 | `Sources/NucleicApp/VersionPanelView.swift:303` | local project | full project row | skipped | IMPLICIT DRIFT | NUCLEIC | P2–4 | OPEN |
| A17 | `VersionPanelView.swift:717` | local project | full project row | skipped | IMPLICIT DRIFT | NUCLEIC | P2–4 | OPEN |
| A18 | `VersionPanelView.swift:383` | `!project.isRemote` | nvrsion action | disabled | DRIFT | NUCLEIC | P2–4 | OPEN |
| A19 | `VersionPanelView.swift:480` | local project/trunk | true state | false | DRIFT | NUCLEIC | P2–4 | OPEN |
| A20 | `VersionPanelView.swift:514` | `project.isRemote` | trunk panel | placeholder | DRIFT | NUCLEIC | P2–4 | OPEN |
| A21 | `VersionPanelView.swift:696` | `!summary.isRemote` | row included | excluded | DRIFT | NUCLEIC | P2–4 | OPEN |
| A22 | `Sources/NucleicApp/NewChatComposer.swift:368` | `isRemoteProject` | local glyph | globe | PRODUCT | NUCLEIC | P4 | ALLOWLIST |
| A23 | `NewChatComposer.swift:386` | `isRemoteProject` | “Here” help | owner name | PRODUCT | NUCLEIC | P4 | ALLOWLIST |
| A24 | `NewChatComposer.swift:418–420` | `project.isRemote` | plain project | globe item | PRODUCT | NUCLEIC | P4 | ALLOWLIST |
| A25 | `NewChatComposer.swift:439–440` | `isRemoteProject` | plain selected project | globe | PRODUCT | NUCLEIC | P4 | ALLOWLIST |
| A26 | `NewChatComposer.swift:697–698` | remote host label | “Here” | “On <Mac>” | PRODUCT | NUCLEIC | P4 | ALLOWLIST |
| A27 | `NewChatComposer.swift:654` | local `currentProject` fallback | correct | may select wrong local project | IMPLICIT DRIFT | GENERIC | P2/P4 | OPEN |
| A28 | `NewChatComposer.swift:665–667` | requires non-remote Project | branch/ship data | nil | DRIFT | GENERIC | P1–2/P4 | OPEN |
| A29 | `NewChatComposer.swift:675–677` | dispatch-offer capability | destination offered | offered iff owner can ack | CAPABILITY | AGENT-GENERIC | P3–4 | KEEP |
| A30 | `NewChatComposer.swift:683–685` | projected dispatch outlook | local scorer | owner scorer/capability | CAPABILITY | AGENT-GENERIC | P3–4 | KEEP |
| A31 | `NewChatComposer.swift:1651` | `isRemoteProject` | local start | `startChatDirect` route | CAPABILITY | AGENT-GENERIC | P3–4 | KEEP |
| A32 | `Sources/NucleicApp/ProjectView.swift:266` | origin-aware session pool | local rows | peer rows | OWNERSHIP | GENERIC | P2/P4 | KEEP |
| A33 | `ProjectView.swift:256–260` | remote-project policy | settings/build/digests/todos | all absent | DRIFT | NUCLEIC | P2–4 | OPEN |
| A34 | `ProjectView.swift:322`, `:341`, `:369` | project host label | no location | “Lives on X” | PRODUCT | NUCLEIC | P4 | ALLOWLIST |
| A35 | `Sources/NucleicApp/NewChatPreparingView.swift:56` | local project nvrsion | true mode | false | IMPLICIT DRIFT | NUCLEIC | P2–4 | OPEN |
| A36 | `Sources/NucleicApp/TodoView.swift:19–20`, `:83–84`, `:543–544`, `:612`, `:622` | local projects array | picker populated | peer projects absent | IMPLICIT DRIFT | NUCLEIC | P2/P4 | OPEN |
| A37 | `TodoView.swift:53`, `:117`, `:458` | local project lookup | project name | “No project” | IMPLICIT DRIFT | NUCLEIC | P2/P4 | OPEN |
| A38 | `Sources/NucleicApp/GitHubPullRequestCard.swift:25` | local root-path match | project resolves | unresolved | IMPLICIT DRIFT | NUCLEIC | P1–2/P4 | OPEN |
| A39 | `Sources/NucleicApp/PullRequestDetailView.swift:1343`, `:1568` | local root-path match | resolves | fails | IMPLICIT DRIFT | NUCLEIC | P1–2/P4 | OPEN |
| A40 | `Sources/NucleicApp/Panels/PullRequestPanel.swift:19` | local project | PR panel | empty | IMPLICIT DRIFT | NUCLEIC | P2–4 | OPEN |
| A41 | `Sources/NucleicApp/NucleicApp.swift:512`, `:518` | local current project/KG | correct target | wrong project | IMPLICIT DRIFT | NUCLEIC | P2/P4 | OPEN |
| A42 | `Sources/NucleicApp/ObsidianSettingsTab.swift:88`, `:91` | local current project | vault config | wrong/nil | IMPLICIT DRIFT | NUCLEIC | P4 | EXCEPTION |
| A43 | `Sources/NucleicApp/Sheets.swift:458`, `:463` | local running/trunk action | gated promote | enabled/no-op | IMPLICIT DRIFT | NUCLEIC | P2–4 | OPEN |
| A44 | `Sources/NucleicApp/Panels/EphemeralChatWindowView.swift:60` | controller live snapshot | window opens | returns | IMPLICIT DRIFT | NUCLEIC | P2/P4 | OPEN |
| A45 | `Sources/NucleicApp/Panels/KnowledgeGraphViewerWindow.swift:30` | local KG availability | opens | returns | IMPLICIT DRIFT | NUCLEIC | P2–4 | OPEN |
| A46 | `Sources/NucleicApp/RemoteAccessView.swift:52–53`, `:528–529` | peer/inbound presence | n/a | presence dot | PRODUCT | GENERIC | P4 | ALLOWLIST |
| A47 | `RemoteAccessView.swift:515–527` | paired Macs/owner kind | n/a | Mac roster | PRODUCT | GENERIC | P4 | ALLOWLIST |
| A48 | `RemoteAccessView.swift:654` | local project name | name | blank | IMPLICIT DRIFT | GENERIC | P2/P4 | OPEN |
| A49 | `RemoteAccessView.swift:672`, `:684` | transfer APIs | n/a | move UI | PRODUCT | AGENT-GENERIC | P4 | ALLOWLIST |
| A50 | `Sources/NucleicApp/ActivityFeedView.swift:132–133`, `:147–148` | transfer direction | n/a | moved/arrived event | PRODUCT | AGENT-GENERIC | P4 | ALLOWLIST |
| A51 | `Sources/NucleicApp/SystemsPanelView.swift:13–18` | inbound ∪ mesh peers | local system | unified device list | PRODUCT | GENERIC | P4 | ALLOWLIST |
| A52 | `Sources/NucleicApp/Panels/HydrangeaMeshViewerWindow.swift:177`, `:205` | mesh peers | local node counts | peer counts | PRODUCT | GENERIC | P4 | ALLOWLIST |
| A53 | `HydrangeaMeshViewerWindow.swift:288` | mesh graph | local graph | peer graph | PRODUCT | GENERIC | P4 | ALLOWLIST |
| A54 | `Sources/NucleicApp/Panels/HydrangeaStoreViewerWindow.swift:128` | mesh peers | local store context | peer diagnostics | PRODUCT | GENERIC | P4 | ALLOWLIST |
| A55 | `HydrangeaStoreViewerWindow.swift:418` | mirrored project name | local name | mirror name | PRODUCT | GENERIC | P4 | ALLOWLIST |

### 1.4 `Sources/NucleicCore/AppStore.swift` UI-facing surface — 51

| ID | file:line | branch/read | Local behavior | Peer behavior today | Class | Bucket | Fix | Status |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| C01 | `Sources/NucleicCore/AppStore.swift:824`, `:16139–16159` | remote row synthesizer | persisted session | path nil; timestamps approximated | DRIFT | GENERIC | P1–3 | OPEN |
| C02 | `:829`, `:831` | `openHostID == nil` | context/misroute offers | forced nil | DRIFT | NUCLEIC | P2–3 | OPEN |
| C03 | `:2196` | local → peer dashboard resolver | project summary | project summary | OWNERSHIP | GENERIC | P2–3 | KEEP |
| C04 | `:2289` | local lock waits | populated | empty | IMPLICIT DRIFT | AGENT-GENERIC | P2–3 | OPEN |
| C05 | `:2293` | local deadlocks | populated | empty | IMPLICIT DRIFT | AGENT-GENERIC | P2–3 | OPEN |
| C06 | `:6094–6101` | local project dictionary | project | nil | DRIFT | GENERIC | P2–3 | OPEN |
| C07 | `:6116–6118` | origin-aware project summary | Orchestra gate | same | OWNERSHIP | NUCLEIC | P2–3 | KEEP |
| C08 | `:6121–6124` | local current project fallback | correct | may pick unrelated local | DRIFT | GENERIC | P2–3 | OPEN |
| C09 | `:6349–6350` | controller snapshot | snapshot | nil | IMPLICIT DRIFT | NUCLEIC | P2–3 | OPEN |
| C10 | `:6435` | local Project argument | branches | unreachable | IMPLICIT DRIFT | GENERIC | P1–3 | OPEN |
| C11 | `:7406–7446` | local-open offer derivation | suggestions | nil | DRIFT | NUCLEIC | P2–3 | OPEN |
| C12 | `:9905` | local controller/locks | release | no-op | DRIFT | AGENT-GENERIC | P1/P3 | OPEN |
| C13 | `:10706`, `:10752` | origin-aware pool | local rows | peer rows | OWNERSHIP | GENERIC | P2–3 | KEEP |
| C14 | `:10917` | local summaries | running state | false | IMPLICIT DRIFT | AGENT-GENERIC | P2–3 | OPEN |
| C15 | `:10955` | peer session summaries | n/a | wire rows built | OWNERSHIP | GENERIC | P1–3 | KEEP |
| C16 | `:11065` | local summaries lineage | workers | empty | IMPLICIT DRIFT | GENERIC | P1–2 | OPEN |
| C17 | `:11084` | local worker pool | token rollup | nil | IMPLICIT DRIFT | GENERIC | P1–2 | OPEN |
| C18 | `:11167` | controller notes | lock events | empty | IMPLICIT DRIFT | AGENT-GENERIC | P2–3 | OPEN |
| C19 | `:11180` | local lineage | supervisor anchor | self | IMPLICIT DRIFT | GENERIC | P1–2 | OPEN |
| C20 | `:11188–11190` | local worker pool | has workers | false | IMPLICIT DRIFT | GENERIC | P1–2 | OPEN |
| C21 | `:11201–11206` | owner memory | activities | empty | IMPLICIT DRIFT | AGENT-GENERIC | P2–3 | OPEN |
| C22 | `:11574` | owner coordinator set | queued ids | empty | IMPLICIT DRIFT | AGENT-GENERIC | P1–3 | OPEN |
| C23 | `:12891–12906` | `openHostID` / request session id | controller answer | remote answer | OWNERSHIP | AGENT-GENERIC | P1–3 | KEEP |
| C24 | `:12919–12927` | `openHostID` | text + attachments | text only; attachments dropped | OWNERSHIP | GENERIC | P3 | OPEN |
| C25 | `:13019–13025` | controller | cancel queued item | no remote arm | DRIFT | AGENT-GENERIC | P3 | OPEN |
| C26 | `:13033–13058` | controller | revert | no remote arm | DRIFT | AGENT-GENERIC | P1/P3 | OPEN |
| C27 | `:13082–13087` | controller | refresh diff | no-op | DRIFT | AGENT-GENERIC | P2–3 | OPEN |
| C28 | `:13089–13097` | `openHostID` | controller interrupt | owner interrupt | OWNERSHIP | AGENT-GENERIC | P3 | KEEP |
| C29 | `:13102–13108` | `openHostID == nil` | interject queue | refused | DRIFT | AGENT-GENERIC | P1/P3 | OPEN |
| C30 | `:13115–13120` | `openHostID == nil` | skip call | refused | DRIFT | AGENT-GENERIC | P1/P3 | OPEN |
| C31 | `:13131–13145` | stall capability | local resolve | owner resolve iff bit | CAPABILITY | AGENT-GENERIC | P3 | KEEP |
| C32 | `:13157–13167` | `openHostID == nil` | stop watches | refused | DRIFT | AGENT-GENERIC | P1/P3 | OPEN |
| C33 | `:13170–13173` | owner helper | local rename | remote rename | OWNERSHIP | GENERIC | P3 | KEEP |
| C34 | `:13179–13182` | effort + project summary | Orchestra detection | same | OWNERSHIP | NUCLEIC | P2–3 | KEEP |
| C35 | `:13190–13229` | owner helper | model/effort/Orchestra mutations | wire mutations | OWNERSHIP | NUCLEIC | P2–3 | KEEP |
| C36 | `:13239–13267` | owner helper | auto/autoship/ship/archive | wire mutations | OWNERSHIP | NUCLEIC | P2–3 | KEEP |
| C37 | `:13231–13235` | owner-only routing note | note | absent | PRODUCT | NUCLEIC | P2–3 | ALLOWLIST |
| C38 | `:13277–13288` | `sendToOpenSessionOwner` | caller falls through local | remote send + refresh/error | OWNERSHIP | AGENT-GENERIC | P3 | KEEP |
| C39 | `:13302–13328`, `:13341–13347` | summary host id | local favorite/archive/rename/delete | peer verb | OWNERSHIP | AGENT-GENERIC | P3 | KEEP |
| C40 | `:13331–13338` | `summary.hostID == nil` | ack autoship alarm | refused | DRIFT | NUCLEIC | P2–3 | OPEN |
| C41 | `:13373–13422` | `canStartChatDirect` | local start | direct/legacy owner start | CAPABILITY | AGENT-GENERIC | P3 | KEEP |
| C42 | `:13862–13867` | controller | transcript note | nil/no-op | DRIFT | NUCLEIC | P2–3 | OPEN |
| C43 | `:13869–13883` | controller | integrate | nil/no-op | DRIFT | AGENT-GENERIC | P1/P3 | OPEN |
| C44 | `:13885–13895` | controller | export | explicit failed event | DRIFT | NUCLEIC | P2–3 | EXCEPTION — owner-only artifact (§10.11) |
| C45 | `:13901–13932` | controller | diagnostic | explicit failed event | DRIFT | NUCLEIC | P2–3 | EXCEPTION — owner-only artifact (§10.11) |
| C46 | `:14106` | `openHostID` | local delete | owner delete | OWNERSHIP | AGENT-GENERIC | P3 | KEEP |
| C47 | `:19415–19496` | advertised capability set | typed local support | peer gates | CAPABILITY | AGENT-GENERIC | P1/P3 | KEEP |
| C48 | `:20059–20091` | peer presence | n/a | transfer targets | PRODUCT | AGENT-GENERIC | P3 | ALLOWLIST |
| C49 | `:21435–21465` | dispatch capability/outlook | local candidates | owner candidate iff ack | CAPABILITY | AGENT-GENERIC | P3 | KEEP |
| C50 | `:21749` | mesh dispatch | n/a | run on mesh | PRODUCT | AGENT-GENERIC | P3 | ALLOWLIST |
| C51 | `:4347–4374` | local record + resolved project | controller | always nil | DRIFT | GENERIC | P2–3 | OPEN |

### 1.5 Totals and exit rule

| Classification | Sites | Required disposition |
| --- | ---: | --- |
| DRIFT | 44 | zero OPEN after Phase 4 |
| IMPLICIT DRIFT | 53 | zero OPEN after Phase 4 |
| CAPABILITY | 9 | remain capability-derived, with no origin predicate |
| OWNERSHIP | 28 | retain semantics behind host-qualified projection/router |
| PRODUCT | 28 | remain only where listed in §2 |
| **Total** | **162** | **97 drift sites migrate** |

The Phase-4 gate counts table rows and classifications mechanically. A row cannot be closed by
hiding its peer surface. Closure requires equal projected data/intent behavior, an advertised
capability state, an approved PRODUCT allowlist entry, or one of the physical-owner disabled states
in §3.

## 2. PRODUCT allowlist — 28 sites

These are behavior that intentionally describes topology, transfer, diagnostics, or owner policy.
They are not permission to keep a local/remote data fork. The `Sources/NucleicApp` conditional lint
may allow only the named source expression (or its projection-derived replacement), with the row id
and reason in the allowlist manifest.

| ID | Allowed distinction | Reason |
| --- | --- | --- |
| R01 | Local vs peer project destination view | Navigation may choose a topology-specific overview after both receive the same project projection. |
| R07 | Peer-project globe/copy | Location provenance is intentional product information. |
| R09 | “Moved to <Mac>” tombstone copy | Transfer history must name the destination. |
| R10 | Peer host name on a session row | Ownership provenance is user-visible by design. |
| R14 | Suppress live badges on tombstones | A moved-away record is history, not an actionable live session. |
| R17 | Transfer-destination menu | Moving between devices is inherently topology-aware. |
| R18 | Tombstone row style | A tombstone and live session have different product meaning. |
| R19 | “On <Mac>” subtitle | Explicit owner location prevents acting on the wrong machine. |
| R20 | Folded-host chip | A folded copy still needs provenance. |
| R21 | Tombstone auto/Orchestra/autoship badge suppression | Historical rows must not advertise live product state. |
| A22 | Composer destination glyph | Globe vs local-machine glyph truthfully identifies the selected owner. |
| A23 | Composer destination help text | “Here” vs owner name explains where an un-dispatched chat starts. |
| A24 | Project-picker globe | The picker intentionally exposes project location. |
| A25 | Selected-project globe | The compact selection retains that same provenance. |
| A26 | “Here” vs “On <Mac>” destination label | The run target is physical product information. |
| A34 | Project “Lives on <Mac>” copy | A remote-only project must identify its owner. |
| A46 | Remote-access presence dot | Device presence is the purpose of the screen. |
| A47 | Paired-Mac roster | The screen manages physical mesh members. |
| A49 | Session-transfer UI | Transfer is explicitly between different owners. |
| A50 | Transferred-in/out feed event | Direction and counterpart are intentional history. |
| A51 | Systems unified device list | This diagnostic surface enumerates local and peer systems. |
| A52 | Mesh peer counts | Mesh diagnostics intentionally report peers. |
| A53 | Mesh graph | Topology is the diagnostic payload. |
| A54 | Store viewer peer context | Durability diagnostics distinguish holders. |
| A55 | Mirrored-only project label | The store viewer must explain the source of held data. |
| C37 | Owner-authored routing note | This is Nucleic transparency metadata; it moves through the product command/facet schema rather than generic Hydrangea. |
| C48 | Transfer destination derivation | Candidate owners are a product transfer concern. |
| C50 | Mesh dispatch operation | “Run on Hydrangea” is a deliberate placement product feature. |

An allowlisted location label does not allow a view to fetch different session/project content.
For example, A22–A26 may render owner provenance, but composer capability/data comes from the same
project projection and owner router.

## 3. Physically owner-local exceptions

These are the approved parity exceptions. Filesystem actions remain visible in the same menu
position, disabled for a peer-owned path, and explain “Available on <owning Mac>.” Export and
diagnostic report are also owner-only until artifact retrieval exists; a routed attempt terminates
with the explicit failed event at `Sources/NucleicCore/NucleicAppCommandDispatcher.swift:254–261`,
never a silent no-op.

| Action | Current site | Required projected behavior |
| --- | --- | --- |
| Open worktree in Terminal | `Sources/NucleicApp/SessionDetailView.swift:684` (SD08) | Enabled only on the filesystem owner; peer state names the owner. |
| Open worktree in Finder | `Sources/NucleicApp/SessionDetailView.swift:685` (SD10) | Same; never opens a coincident path on the viewer. |
| Copy worktree path | `Sources/NucleicApp/SessionDetailView.swift:691` (SD11) | Disabled for peers because the path is not usable on this Mac; owner path may still be shown in diagnostic text. |
| Configure/open the Obsidian vault | `Sources/NucleicApp/ObsidianSettingsTab.swift:88–91` (A42) | Disabled and names the Mac that owns the vault/configuration. |
| Export session | `Sources/NucleicApp/SessionDetailView.swift:719` / AppStore C44 | Owner writes the file; a peer receives a terminal failed event explaining that no artifact-fetch path exists. |
| Diagnostic report | `Sources/NucleicApp/SessionDetailView.swift:713` / AppStore C45 | Owner writes the bundle; a peer receives the same explicit terminal limitation. |

Path **rendering** is not exempt. SD07–SD08, SD17, SD20–SD21, A10, A14, A28, A38–A39 and A48 must
receive `parentRef`, `worktreePath` or `WireProject.rootPath` from the projection so labels,
relative links and project identity are correct. Only asking the viewer OS to act on an owner path
is physically local.

## 4. Genericity buckets

- **GENERIC**: host-qualified identity, project/session rows, parent/root lineage, owner paths,
  creation time/ref, list/upsert/reconnect semantics, opaque facet carriage and generic tree/pools.
- **AGENT-GENERIC**: queued/running/monitoring liveness, approvals, locks/deadlocks, interrupt,
  skip, revert, stop-watch, release, integrate, dispatch/transfer and other agent-host capabilities.
- **NUCLEIC**: Orchestra interpretation/grouping, autoship/nvrsion, Intelligence routing purpose,
  Build/Run, knowledge graph, product cards, notes, export/diagnostic and location copy/style.

The bucket is about schema ownership, not whether a site is correct. An OWNERSHIP or PRODUCT row
can still consume generic host identity, and a NUCLEIC row may use the generic opaque carrier.
Report 05's line-grep totals (40 GENERIC, 34 AGENT-GENERIC, 21 NUCLEIC, 14 intentional) measured a
different physical-line population; they must not be compared numerically with this 162-logical-
site ledger. The per-row bucket above is the migration authority.

## 5. Wire and projection addition ledger

“Already exists” means reuse the current typed surface; it must not be reintroduced under a new
name. Source anchors are current for this worktree.

| Item | Bucket | State | Carrier/capability | Current evidence / action |
| --- | --- | --- | --- | --- |
| Worker spawn parent | GENERIC | NEW | `SessionSummary.workerParentSessionID: SessionID?` | Current summary has no lineage (`Sources/NucleicProtocol/Sync/WireMessages.swift:691–776`); app hard-nils it at `Sources/NucleicCore/AppStore.swift:427`. Carries `Session.spawnedBySessionID`, not `parentSessionID`. |
| Worker spawn root | GENERIC | NEW | `workerRootSessionID: SessionID?` | App hard-nils root at `AppStore.swift:428`; root self-identifies under §10.2. Carries `rootSpawnedBySessionID`. |
| Dependency (worktree/lock) parent | GENERIC | NEW | `dependencyParentSessionID: SessionID?` | A third, separate field: `Session.parentSessionID` is worktree/lock ancestry and is explicitly distinct from spawn ancestry (`Sources/NucleicCore/Session.swift:70–87`); a directly spawned worker commonly has a nil worktree parent (`AppStore.swift:11379–11395`). Feeds the dependency/lock views only and is never merged into the Workers tree. |
| Owner worktree path | GENERIC | NEW | `worktreePath: String?` | Remote session synthesizer sets nil at `AppStore.swift:16139–16143`. |
| True creation time | GENERIC | NEW | `createdAt: Date?` | Wire initializer substitutes `updatedAt` at `AppStore.swift:421`; optional field preserves old bytes. |
| Parent ref | GENERIC | NEW | `parentRef: String?` | Completes stack-aware destination derivation without product `shipBaseBranch`. |
| Queued liveness | AGENT-GENERIC | NEW | `SessionStatus.queued`; unified client-cap down-conversion | Status enum currently has no queued case (`Sources/NucleicProtocol/CoreIdentifiers.swift:256–303`); owner set is local at `AppStore.swift:11574`. |
| Project owner root | GENERIC | NEW | `WireProject.rootPath: String?` | `WireProject` currently ends its generic menu data at `branches` (`Sources/NucleicProtocol/Sync/Dashboard.swift:69–127`). |
| Opaque product facts | GENERIC carrier | NEW | `appFacets: [String: JSONValue]?` on session/project/peer | Reuses lenient `JSONValue` (`Sources/NucleicProtocol/JSONValue.swift:6`); Nucleic schema stays Layer 2. |
| Opaque product request/event | GENERIC carrier | NEW | `appRequest` / `appEvent`; `canRouteAppMessages` | Hydrangea forwards namespace/body unopened to `HydrangeaAppMessageDelegate`. |
| Unified projection readiness (generic half) | GENERIC | NEW | `canServeUnifiedProjection` in Hello/Welcome | Host bit hard-blocks; client bit protects strict `.queued` decode. Enforced by a connection-local outbound mapper on `sessionList`/`snapshot.summary`/`sessionUpdated` — today one shared broadcast (`AppStore.swift:15501`) is forwarded unchanged (`Sources/NucleicCore/Sync/ConnectionHandler.swift:1082`, `:1261`). |
| Unified projection readiness (product half) | NUCLEIC | NEW | `com.nucleic.projection` in `MeshPeer.appFacets` = `{version, sessionFacet, projectFacet}` | The generic bit alone would admit rows whose product fields are unknown after dual emit — a partial modern row. Both halves also gate `transferDestinations()` (`AppStore.swift:20055–20061`) and `meshDispatchPossible(for:)` (`:21442–21455`). Kept out of `WireCapabilities` so the product name stays out of `hydrangea/Sources`. |
| Open-session content store | GENERIC | NEW | `HydrangeaSessionContentStore` (Layer 1) | Row store holds no transcript/readiness/tool summaries/revert epoch (`AppStore.swift:898–909`), and the remote stream reduces those separately (`:16032–16045`). Second schema-blind store + `foldContent`, so a mesh-wide `sessionList` does no transcript work. |
| Composer card state | NUCLEIC | NEW | `contextSwitchOffer`, `projectMisroute`, `autoshipPRSuggestion` in the session facet | Today all three are computed only when `openHostID == nil` (`AppStore.swift:829–831`, `:940–943`, `:7433–7445`); publishing the command without the card leaves a peer an action with no trigger. |
| Artifact retrieval handle | NUCLEIC | NEW | `NucleicAppArtifact.artifactID` + authenticated single-use fetch | Export currently returns contents the viewer writes via `NSSavePanel` (`Sources/NucleicApp/SessionDetailView.swift:4393`); a name/kind pair supplies neither bytes nor a handle. If the fetch is not built, export/diagnostic report becomes an explicit owner-only exception. |
| Descendant approval snapshot/live | AGENT-GENERIC | NEW | `treePendingApprovals`; `canServeTreeApprovals` | Existing snapshot carries own requests only (`WireMessages.swift:905–928`); current live filter is exact-session (`Sources/NucleicCore/Sync/PeerClient.swift:1536–1539`). |
| Skip active tool call | AGENT-GENERIC | NEW | `skipToolCall(sessionID, toolCallID)`; `canSkipToolCall` | Owner implementation exists at `Sources/NucleicCore/SessionController.swift:2560–2565`. |
| Revert transcript | AGENT-GENERIC | NEW verb | `revert(sessionID, toSeq)`; `canRevertSession` | Owner method exists at `SessionController.swift:2326–2344`. |
| Stop monitors | AGENT-GENERIC | NEW verb | `stopBackgroundWatches(sessionID)`; independent bit | Owner method exists at `SessionController.swift:2573–2584`. |
| Release session locks | AGENT-GENERIC | NEW verb | `releaseLocks(sessionID)`; `canReleaseLocks` | Existing UI method is local-only (`AppStore.swift:9905`). Viewer never supplies paths. |
| Interrupt reason | AGENT-GENERIC | ADDITIVE FIELD | `interrupt(sessionID, reason: String?)` | Existing verb is `ClientMsg.interrupt(SessionID)` (`Sources/NucleicProtocol/Sync/MessageEnvelope.swift:14`); nil preserves bytes. |
| Integrate | AGENT-GENERIC | **ALREADY EXISTS** | `ClientMsg.integrate(SessionID, IntegrationMode)` | `Sources/NucleicProtocol/Sync/MessageEnvelope.swift:47`. |
| Remote input attachments | GENERIC | **ALREADY EXISTS** | `AgentInput.Part.attachment(WireAttachment)` | `Sources/NucleicProtocol/CoreIdentifiers.swift:176–179`; current peer-Mac send path still drops them at `AppStore.swift:12919–12927`. |
| Project default branch / branches | GENERIC | **ALREADY EXISTS** | `WireProject.defaultBranch`, `branches` | `Sources/NucleicProtocol/Sync/Dashboard.swift:69–127`. |
| Legacy project product flags | NUCLEIC | **ALREADY EXISTS; MIGRATE** | `isNucleicControlled`, `nvrsionActive` → project facet | Current fields at `Dashboard.swift:75–84`; dual-emit one cycle. Non-optional and always encoded, so the properties, coding keys and v1 golden fixtures are retained permanently — Phase 7 stops authoring and reading them, it does not delete them. |
| Legacy session product fields | NUCLEIC | **ALREADY EXISTS; MIGRATE** | `autoShip`, `routedLevel`, `routedPurpose` → session facet | Current fields at `WireMessages.swift:740–756`; dual-emit one cycle. Same permanent-ABI retention as the project flags (`fixtures/protocol-abi/README.md:9`). |
| Existing Hydrangea product verbs | NUCLEIC | **ALREADY EXISTS; MIGRATE** | `setSessionAutoShip`, `setSessionShipBranch` → `com.nucleic.command` | Live in generic source today (`hydrangea/Sources/HydrangeaProtocol/Sync/MessageEnvelope.swift:60–61`, `hydrangea/Sources/HydrangeaMesh/SyncHostBridge.swift:92–94`), so the purity gate cannot go green without moving them behind the app namespace. |
| Revert invalidation | AGENT-GENERIC | **ALREADY EXISTS** | `revertEpoch` + `HostMsg.transcriptReverted` | `WireMessages.swift:702–707`; `MessageEnvelope.swift:341`. |
| Mesh lock-holder attribution | AGENT-GENERIC | **ALREADY EXISTS** | mesh-wide lock-ledger fold | Current fold produces host-qualified participants at `Sources/NucleicCore/AppStore.swift:10451–10487`; reuse for waits/deadlocks. |
| Own-session pending approvals | AGENT-GENERIC | **ALREADY EXISTS** | `SessionSnapshot.pendingApprovals` | `WireMessages.swift:905–928`; retained for compatibility beside tree field. |
| Worker task label | GENERIC | **ALREADY EXISTS** | `SessionSummary.title` | No new wire field; Nucleic already uses the title as display label. |

## 6. Resolved evidence conflicts and audit maintenance

1. **Approval counts versus bodies.** Report 05 is right that status/count/rollup data derives from
   session rows. Report 02 is right that a supervisor subscription needs descendant approval
   requests. The resolution is `treePendingApprovals` as generic source data; Layer 2 derives
   `presentedApprovals`. No owner-computed presented model goes on the wire.
2. **“Unified sidebar” versus 97 drift sites.** `MESH_TRANSFER.md` described a shared row/list seam,
   which exists (`AppStore.swift:10706–10805`). It did not imply shared project/controller-backed
   detail state. The hard-nilled lineage at `AppStore.swift:427–430`, exact approval filter at
   `PeerClient.swift:1536–1539`, and local worker pool at `AppStore.swift:11065` establish the
   remaining drift. The doc now calls that phase partial.
3. **iOS cases inert.** `HYDRANGEA_SHARDING.md` D13 remains true for shard/key/restore/lock-authority
   cases. Projection list/update/facet/tree-approval/app-event cases are active renderer input and
   are explicitly removed from the inert convention.
4. **Raw line drift.** Do not edit the six raw reports. When source moves, update this curated
   ledger's anchor and retain the row id/classification history. If behavior changes before its
   planned phase, mark the row KEEP/closed with the proving test; do not delete it and disturb the
   162-site denominator.

### 6.1 Phase-3 evidence — legacy mesh tests now advertise readiness

Phase 3 made a peer contribute sidebar rows, transfer destinations and dispatch candidacy only once
it is READY under HYDRANGEA_SDK_DESIGN §10.7 — `WireCapabilities.canServeUnifiedProjection` plus a
`com.nucleic.projection` facet, with unknown treated as not ready. The legacy mesh fixtures injected
a bare `PeerClient.PeerPresence`, which now reads as not-ready, so they were updated to mint READY
presences (`MeshReadinessFixture` in `Tests/NucleicCoreTests/Support.swift`) and to apply the roster
through the same two-step fold the live path uses (suite-local `applyMeshPeersForTesting` helpers).
This is a fixture change, not a relaxation; the one changed expectation in
`remoteSessionOffersThisMacAndTheOwnersOtherPeers` records §10.7's fail-closed rule for a
second-hand peer whose readiness this viewer has not positively observed.

Tests updated: `MeshUnifiedSidebarTests.sameProjectOnTwoOriginsSharesOneSection`,
`.recentsUnionTheMeshAndPreferLocalTwins`, `.openSessionRoutesRemoteAndLocalRecordsWin`,
`.remoteSessionOffersThisMacAndTheOwnersOtherPeers`;
`AppStoreMeshDispatchOfferTests.aLiveAcknowledgingPeerHoldingTheRepoAlsoLandsNow`,
`.aFreeHostThatDoesNotHoldTheRepoLandsAsACloner`, `.aHolderIsNamedAheadOfACloner`.

## 7. Phase 4 pickup

- R16 — route **Mark Done** from peer-owned awaiting-input rows.
- SD34 — route **Stop Watching**.
- SD22 and SD32 — route **Skip** and **Interject**.
- SD27–SD29 — render context-switch, autoship-PR, and project-misroute composer cards from the
  projection and send their actions through product router commands.
- Replace the remaining UI reads of `store.project`, `sessionsWaitingForAccess`, and
  `isAnySessionRunning` with host-qualified projection data.

The source reports remain the evidence appendix:

- `raw/01-remote-session-list-to-sidebar.md` — remote lineage/sidebar root cause;
- `raw/02-workers-panel-and-composer-popups.md` — Workers/composer/approval paths;
- `raw/03-host-vs-remote-conditional-inventory.md` — 162-site baseline and counts;
- `raw/04-architecture-docs-and-ios-client.md` — doc/iOS surface review;
- `raw/05-genericity-classification.md` — genericity and “already exists” review; and
- `raw/06-wire-and-sdk-extension-points.md` — codecs, fixtures, twins and module seams.
