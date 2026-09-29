import Foundation
import Testing

@testable import HydrangeaProtocol

/// Golden vectors for additive projection shapes that cannot have a second value in the
/// one-file-per-discriminator ABI corpus.
@Suite struct ProtocolProjectionVectorTests {
    private struct Golden {
        let json: String
        let cbor: String
    }

    private static let sid = SessionID(rawValue: "worker-1")
    private static let parentSID = SessionID(rawValue: "supervisor-1")
    private static let rootSID = SessionID(rawValue: "root-1")
    private static let dependencySID = SessionID(rawValue: "dependency-1")
    private static let date = Date(timeIntervalSinceReferenceDate: 1_234.5)
    private static let created = Date(timeIntervalSinceReferenceDate: 1_000.25)

    private static let body: JSONValue = [
        "zeta": ["unknown": [1, true, nil]],
        "alpha": ["requestID": "request-1", "nested": ["b": 2, "a": 1]],
    ]

    private static let queuedSummary = SessionSummary(
        sessionID: sid, projectID: "project-1", projectName: "Project", backend: .claudeCode,
        status: .queued, title: "Queued worker", branch: "nucleic/worker", lastSeq: 0,
        diffStat: nil, updatedAt: date,
        workerParentSessionID: parentSID, workerRootSessionID: rootSID,
        dependencyParentSessionID: dependencySID,
        worktreePath: "/owner/project/.worktrees/worker-1", createdAt: created,
        parentRef: "refs/heads/main", appFacets: ["com.example.session": body])

    private static let project = WireProject(
        id: ProjectID(rawValue: "project-1"), name: "Project", defaultBranch: "main",
        sessionCount: 1, activeCount: 1, rootPath: "/owner/project",
        appFacets: ["com.example.project": body])

    private static let approval = ApprovalRequest(
        id: ApprovalID(rawValue: "approval-1"), sessionID: sid, toolCallID: "tool-1",
        toolName: "Bash", input: ["command": "git status"], title: "Run command",
        risk: .execute, createdAt: created)

    private static let treeSnapshot = SessionSnapshot(
        summary: SessionSummary(
            sessionID: parentSID, projectID: "project-1", projectName: "Project",
            backend: .claudeCode, status: .awaitingInput, title: "Supervisor",
            branch: "nucleic/supervisor", lastSeq: 3, diffStat: nil, updatedAt: date),
        recentEvents: [], pendingApprovals: [], cursor: 3,
        treePendingApprovals: [approval])

    private static let helloWithProjectionCapabilities = Hello(
        protocolVersion: 1, deviceID: "device-1", deviceLabel: "Client",
        clientCaps: WireClientCapabilities(
            mesh: 1, canHost: true, canMirrorHydrangea: true,
            canServeTreeApprovals: true, canRouteAppMessages: true,
            canServeUnifiedProjection: true))

    private static let viewOpenWithResume = ClientMsg.viewOpen(LiveViewOpen(
        viewID: "view-1", namespace: "com.example.screen", sessionID: sid,
        params: ["tier": 2, "codecs": ["h264", "jpeg"]],
        resume: LiveViewResume(epoch: "enc-7", afterSeq: 41), window: 6, paused: true))

    private static let viewFramesEveryMode = HostMsg.viewFrames(LiveViewFrameBatch(frames: [
        LiveViewFrame(
            viewID: "view-1", seq: 42, epoch: "enc-8", mode: .replace, body: ["w": 800, "h": 500],
            blob: Data([0x00, 0x00, 0x00, 0x01, 0x65])),
        LiveViewFrame(
            viewID: "view-1", seq: 43, epoch: "enc-8", mode: .append,
            blob: Data([0x00, 0x00, 0x00, 0x01, 0x41])),
        LiveViewFrame(
            viewID: "view-2", seq: 7, epoch: "rows", mode: .event,
            body: ["inputRejected": 3, "reason": "forbidden"]),
    ]))

    private static let helloReceivingLiveViews = Hello(
        protocolVersion: 1, deviceID: "device-1", deviceLabel: "Client",
        clientCaps: WireClientCapabilities(mesh: 1, canReceiveLiveViews: true))

    // Filled with exact, reviewed codec output. The JSON pins lexicographic key order and each
    // CBOR hex string pins deterministic encoded-key map order.
    private static let goldens: [String: [Int: Golden]] = [
        "interrupt-reason": [
            1: Golden(
                json: #"{"reason":"operator requested stop","sessionID":"worker-1","t":"interrupt"}"#,
                cbor: "a3617469696e7465727275707466726561736f6e776f70657261746f72207265717565737465642073746f706973657373696f6e494468776f726b65722d31"),
            2: Golden(
                json: #"{"reason":"operator requested stop","sessionID":"worker-1","t":"interrupt"}"#,
                cbor: "a3617469696e7465727275707466726561736f6e776f70657261746f72207265717565737465642073746f706973657373696f6e494468776f726b65722d31"),
        ],
        "queued-summary": [
            1: Golden(
                json: #"{"appFacets":{"com.example.session":{"alpha":{"nested":{"a":1,"b":2},"requestID":"request-1"},"zeta":{"unknown":[1,true,null]}}},"archived":false,"auto":false,"autoShip":false,"backend":"claudeCode","branch":"nucleic/worker","createdAt":1000.25,"dependencyParentSessionID":"dependency-1","favorite":false,"lastSeq":0,"parentRef":"refs/heads/main","pendingApprovalCount":0,"projectID":"project-1","projectName":"Project","queuedMessages":[],"sessionID":"worker-1","status":"queued","title":"Queued worker","updatedAt":1234.5,"workerParentSessionID":"supervisor-1","workerRootSessionID":"root-1","worktreePath":"/owner/project/.worktrees/worker-1"}"#,
                cbor: "b6646175746ff4657469746c656d51756575656420776f726b6572666272616e63686e6e75636c6569632f776f726b65726673746174757366717565756564676261636b656e646a636c61756465436f6465676c61737453657100686172636869766564f4686175746f53686970f4686661766f72697465f469617070466163657473a173636f6d2e6578616d706c652e73657373696f6ea2647a657461a167756e6b6e6f776e8301f5f665616c706861a2666e6573746564a26161016162026972657175657374494469726571756573742d3169637265617465644174fb408f42000000000069706172656e745265666f726566732f68656164732f6d61696e6970726f6a65637449446970726f6a6563742d316973657373696f6e494468776f726b65722d3169757064617465644174fb40934a00000000006b70726f6a6563744e616d656750726f6a6563746c776f726b747265655061746878222f6f776e65722f70726f6a6563742f2e776f726b74726565732f776f726b65722d316e7175657565644d657373616765738073776f726b6572526f6f7453657373696f6e494466726f6f742d317470656e64696e67417070726f76616c436f756e740075776f726b6572506172656e7453657373696f6e49446c73757065727669736f722d317819646570656e64656e6379506172656e7453657373696f6e49446c646570656e64656e63792d31"),
            2: Golden(
                json: #"{"appFacets":{"com.example.session":{"alpha":{"nested":{"a":1,"b":2},"requestID":"request-1"},"zeta":{"unknown":[1,true,null]}}},"archived":false,"auto":false,"autoShip":false,"backend":"claudeCode","branch":"nucleic/worker","createdAt":1000.25,"dependencyParentSessionID":"dependency-1","favorite":false,"lastSeq":0,"parentRef":"refs/heads/main","pendingApprovalCount":0,"projectID":"project-1","projectName":"Project","queuedMessages":[],"sessionID":"worker-1","status":"queued","title":"Queued worker","updatedAt":1234.5,"workerParentSessionID":"supervisor-1","workerRootSessionID":"root-1","worktreePath":"/owner/project/.worktrees/worker-1"}"#,
                cbor: "b6646175746ff4657469746c656d51756575656420776f726b6572666272616e63686e6e75636c6569632f776f726b65726673746174757366717565756564676261636b656e646a636c61756465436f6465676c61737453657100686172636869766564f4686175746f53686970f4686661766f72697465f469617070466163657473a173636f6d2e6578616d706c652e73657373696f6ea2647a657461a167756e6b6e6f776e8301f5f665616c706861a2666e6573746564a26161016162026972657175657374494469726571756573742d3169637265617465644174fb408f42000000000069706172656e745265666f726566732f68656164732f6d61696e6970726f6a65637449446970726f6a6563742d316973657373696f6e494468776f726b65722d3169757064617465644174fb40934a00000000006b70726f6a6563744e616d656750726f6a6563746c776f726b747265655061746878222f6f776e65722f70726f6a6563742f2e776f726b74726565732f776f726b65722d316e7175657565644d657373616765738073776f726b6572526f6f7453657373696f6e494466726f6f742d317470656e64696e67417070726f76616c436f756e740075776f726b6572506172656e7453657373696f6e49446c73757065727669736f722d317819646570656e64656e6379506172656e7453657373696f6e49446c646570656e64656e63792d31"),
        ],
        "project-facets": [
            1: Golden(
                json: #"{"activeCount":1,"appFacets":{"com.example.project":{"alpha":{"nested":{"a":1,"b":2},"requestID":"request-1"},"zeta":{"unknown":[1,true,null]}}},"branches":[],"defaultBranch":"main","id":"project-1","isNucleicControlled":false,"name":"Project","nvrsionActive":false,"rootPath":"/owner/project","sandboxed":false,"sessionCount":1}"#,
                cbor: "ab6269646970726f6a6563742d31646e616d656750726f6a656374686272616e636865738068726f6f74506174686e2f6f776e65722f70726f6a65637469617070466163657473a173636f6d2e6578616d706c652e70726f6a656374a2647a657461a167756e6b6e6f776e8301f5f665616c706861a2666e6573746564a26161016162026972657175657374494469726571756573742d316973616e64626f786564f46b616374697665436f756e74016c73657373696f6e436f756e74016d64656661756c744272616e6368646d61696e6d6e767273696f6e416374697665f47369734e75636c656963436f6e74726f6c6c6564f4"),
            2: Golden(
                json: #"{"activeCount":1,"appFacets":{"com.example.project":{"alpha":{"nested":{"a":1,"b":2},"requestID":"request-1"},"zeta":{"unknown":[1,true,null]}}},"branches":[],"defaultBranch":"main","id":"project-1","isNucleicControlled":false,"name":"Project","nvrsionActive":false,"rootPath":"/owner/project","sandboxed":false,"sessionCount":1}"#,
                cbor: "ab6269646970726f6a6563742d31646e616d656750726f6a656374686272616e636865738068726f6f74506174686e2f6f776e65722f70726f6a65637469617070466163657473a173636f6d2e6578616d706c652e70726f6a656374a2647a657461a167756e6b6e6f776e8301f5f665616c706861a2666e6573746564a26161016162026972657175657374494469726571756573742d316973616e64626f786564f46b616374697665436f756e74016c73657373696f6e436f756e74016d64656661756c744272616e6368646d61696e6d6e767273696f6e416374697665f47369734e75636c656963436f6e74726f6c6c6564f4"),
        ],
        "tree-approvals": [
            1: Golden(
                json: #"{"cursor":3,"pendingApprovals":[],"recentEvents":[],"summary":{"archived":false,"auto":false,"autoShip":false,"backend":"claudeCode","branch":"nucleic/supervisor","favorite":false,"lastSeq":3,"pendingApprovalCount":0,"projectID":"project-1","projectName":"Project","queuedMessages":[],"sessionID":"supervisor-1","status":"awaitingInput","title":"Supervisor","updatedAt":1234.5},"treePendingApprovals":[{"createdAt":1000.25,"id":"approval-1","input":{"command":"git status"},"risk":"execute","sessionID":"worker-1","title":"Run command","toolCallID":"tool-1","toolName":"Bash"}]}"#,
                cbor: "a566637572736f72036773756d6d617279af646175746ff4657469746c656a53757065727669736f72666272616e6368726e75636c6569632f73757065727669736f72667374617475736d6177616974696e67496e707574676261636b656e646a636c61756465436f6465676c61737453657103686172636869766564f4686175746f53686970f4686661766f72697465f46970726f6a65637449446970726f6a6563742d316973657373696f6e49446c73757065727669736f722d3169757064617465644174fb40934a00000000006b70726f6a6563744e616d656750726f6a6563746e7175657565644d65737361676573807470656e64696e67417070726f76616c436f756e74006c726563656e744576656e7473807070656e64696e67417070726f76616c7380747472656550656e64696e67417070726f76616c7381a86269646a617070726f76616c2d31647269736b676578656375746565696e707574a167636f6d6d616e646a67697420737461747573657469746c656b52756e20636f6d6d616e6468746f6f6c4e616d65644261736869637265617465644174fb408f4200000000006973657373696f6e494468776f726b65722d316a746f6f6c43616c6c494466746f6f6c2d31"),
            2: Golden(
                json: #"{"cursor":3,"pendingApprovals":[],"recentEvents":[],"summary":{"archived":false,"auto":false,"autoShip":false,"backend":"claudeCode","branch":"nucleic/supervisor","favorite":false,"lastSeq":3,"pendingApprovalCount":0,"projectID":"project-1","projectName":"Project","queuedMessages":[],"sessionID":"supervisor-1","status":"awaitingInput","title":"Supervisor","updatedAt":1234.5},"treePendingApprovals":[{"createdAt":1000.25,"id":"approval-1","input":{"command":"git status"},"risk":"execute","sessionID":"worker-1","title":"Run command","toolCallID":"tool-1","toolName":"Bash"}]}"#,
                cbor: "a566637572736f72036773756d6d617279af646175746ff4657469746c656a53757065727669736f72666272616e6368726e75636c6569632f73757065727669736f72667374617475736d6177616974696e67496e707574676261636b656e646a636c61756465436f6465676c61737453657103686172636869766564f4686175746f53686970f4686661766f72697465f46970726f6a65637449446970726f6a6563742d316973657373696f6e49446c73757065727669736f722d3169757064617465644174fb40934a00000000006b70726f6a6563744e616d656750726f6a6563746e7175657565644d65737361676573807470656e64696e67417070726f76616c436f756e74006c726563656e744576656e7473807070656e64696e67417070726f76616c7380747472656550656e64696e67417070726f76616c7381a86269646a617070726f76616c2d31647269736b676578656375746565696e707574a167636f6d6d616e646a67697420737461747573657469746c656b52756e20636f6d6d616e6468746f6f6c4e616d65644261736869637265617465644174fb408f4200000000006973657373696f6e494468776f726b65722d316a746f6f6c43616c6c494466746f6f6c2d31"),
        ],
        "app-request": [
            1: Golden(
                json: #"{"body":{"alpha":{"nested":{"a":1,"b":2},"requestID":"request-1"},"zeta":{"unknown":[1,true,null]}},"namespace":"com.example.command","t":"appRequest"}"#,
                cbor: "a361746a6170705265717565737464626f6479a2647a657461a167756e6b6e6f776e8301f5f665616c706861a2666e6573746564a26161016162026972657175657374494469726571756573742d31696e616d65737061636573636f6d2e6578616d706c652e636f6d6d616e64"),
            2: Golden(
                json: #"{"body":{"alpha":{"nested":{"a":1,"b":2},"requestID":"request-1"},"zeta":{"unknown":[1,true,null]}},"namespace":"com.example.command","t":"appRequest"}"#,
                cbor: "a361746a6170705265717565737464626f6479a2647a657461a167756e6b6e6f776e8301f5f665616c706861a2666e6573746564a26161016162026972657175657374494469726571756573742d31696e616d65737061636573636f6d2e6578616d706c652e636f6d6d616e64"),
        ],
        "app-event": [
            1: Golden(
                json: #"{"body":{"alpha":{"nested":{"a":1,"b":2},"requestID":"request-1"},"zeta":{"unknown":[1,true,null]}},"namespace":"com.example.command","t":"appEvent"}"#,
                cbor: "a36174686170704576656e7464626f6479a2647a657461a167756e6b6e6f776e8301f5f665616c706861a2666e6573746564a26161016162026972657175657374494469726571756573742d31696e616d65737061636573636f6d2e6578616d706c652e636f6d6d616e64"),
            2: Golden(
                json: #"{"body":{"alpha":{"nested":{"a":1,"b":2},"requestID":"request-1"},"zeta":{"unknown":[1,true,null]}},"namespace":"com.example.command","t":"appEvent"}"#,
                cbor: "a36174686170704576656e7464626f6479a2647a657461a167756e6b6e6f776e8301f5f665616c706861a2666e6573746564a26161016162026972657175657374494469726571756573742d31696e616d65737061636573636f6d2e6578616d706c652e636f6d6d616e64"),
        ],
        "hello-client-capabilities": [
            1: Golden(
                json: #"{"clientCaps":{"alwaysOn":false,"canCast":false,"canDirectConnect":false,"canHost":true,"canMirrorCarbon":true,"canOpenSealedV2":false,"canProvideIntelligence":false,"canRestoreHydrangeaRetainedRootsV1":false,"canRouteAppMessages":true,"canRunAgents":false,"canServeTreeApprovals":true,"canServeUnifiedProjection":true,"canSyncRoster":false,"maxDecodableWireDialect":2,"mesh":1},"deviceID":"device-1","deviceLabel":"Client","protocolVersion":1,"scopeClaim":"approve"}"#,
                cbor: "a5686465766963654944686465766963652d316a636c69656e7443617073af646d657368016763616e43617374f46763616e486f7374f568616c776179734f6ef46c63616e52756e4167656e7473f46d63616e53796e63526f73746572f46f63616e4d6972726f72436172626f6ef56f63616e4f70656e5365616c65645632f47063616e446972656374436f6e6e656374f47363616e526f7574654170704d65737361676573f57563616e536572766554726565417070726f76616c73f57663616e50726f76696465496e74656c6c6967656e6365f4776d61784465636f6461626c65576972654469616c65637402781963616e5365727665556e696669656450726f6a656374696f6ef5782263616e526573746f726548796472616e67656152657461696e6564526f6f74735631f46a73636f7065436c61696d67617070726f76656b6465766963654c6162656c66436c69656e746f70726f746f636f6c56657273696f6e01"),
            2: Golden(
                json: #"{"clientCaps":{"alwaysOn":false,"canCast":false,"canDirectConnect":false,"canHost":true,"canMirrorCarbon":true,"canMirrorHydrangea":true,"canOpenSealedV2":false,"canProvideIntelligence":false,"canRestoreHydrangeaRetainedRootsV1":false,"canRouteAppMessages":true,"canRunAgents":false,"canServeTreeApprovals":true,"canServeUnifiedProjection":true,"canSyncRoster":false,"maxDecodableWireDialect":2,"mesh":1},"deviceID":"device-1","deviceLabel":"Client","protocolVersion":1,"scopeClaim":"approve"}"#,
                cbor: "a5686465766963654944686465766963652d316a636c69656e7443617073b0646d657368016763616e43617374f46763616e486f7374f568616c776179734f6ef46c63616e52756e4167656e7473f46d63616e53796e63526f73746572f46f63616e4d6972726f72436172626f6ef56f63616e4f70656e5365616c65645632f47063616e446972656374436f6e6e656374f47263616e4d6972726f7248796472616e676561f57363616e526f7574654170704d65737361676573f57563616e536572766554726565417070726f76616c73f57663616e50726f76696465496e74656c6c6967656e6365f4776d61784465636f6461626c65576972654469616c65637402781963616e5365727665556e696669656450726f6a656374696f6ef5782263616e526573746f726548796472616e67656152657461696e6564526f6f74735631f46a73636f7065436c61696d67617070726f76656b6465766963654c6162656c66436c69656e746f70726f746f636f6c56657273696f6e01"),
        ],
        "view-open-resume": [
            1: Golden(
                json: #"{"t":"viewOpen","view":{"namespace":"com.example.screen","params":{"codecs":["h264","jpeg"],"tier":2},"paused":true,"resume":{"afterSeq":41,"epoch":"enc-7"},"sessionID":"worker-1","viewID":"view-1","window":6}}"#,
                cbor: "a2617468766965774f70656e6476696577a766706172616d73a264746965720266636f64656373826468323634646a70656766706175736564f566726573756d65a26565706f636865656e632d3768616674657253657118296676696577494466766965772d316677696e646f7706696e616d65737061636572636f6d2e6578616d706c652e73637265656e6973657373696f6e494468776f726b65722d31"),
            2: Golden(
                json: #"{"t":"viewOpen","view":{"namespace":"com.example.screen","params":{"codecs":["h264","jpeg"],"tier":2},"paused":true,"resume":{"afterSeq":41,"epoch":"enc-7"},"sessionID":"worker-1","viewID":"view-1","window":6}}"#,
                cbor: "a2617468766965774f70656e6476696577a766706172616d73a264746965720266636f64656373826468323634646a70656766706175736564f566726573756d65a26565706f636865656e632d3768616674657253657118296676696577494466766965772d316677696e646f7706696e616d65737061636572636f6d2e6578616d706c652e73637265656e6973657373696f6e494468776f726b65722d31"),
        ],
        "view-frames-modes": [
            1: Golden(
                json: #"{"t":"viewFrames","view":{"frames":[{"blob":"AAAAAWU=","body":{"h":500,"w":800},"epoch":"enc-8","mode":"replace","seq":42,"viewID":"view-1"},{"blob":"AAAAAUE=","body":null,"epoch":"enc-8","mode":"append","seq":43,"viewID":"view-1"},{"body":{"inputRejected":3,"reason":"forbidden"},"epoch":"rows","mode":"event","seq":7,"viewID":"view-2"}]}}"#,
                cbor: "a261746a766965774672616d65736476696577a1666672616d657383a663736571182a64626c6f6245000000016564626f6479a261681901f46177190320646d6f6465677265706c6163656565706f636865656e632d386676696577494466766965772d31a663736571182b64626c6f6245000000014164626f6479f6646d6f646566617070656e646565706f636865656e632d386676696577494466766965772d31a5637365710764626f6479a266726561736f6e69666f7262696464656e6d696e70757452656a656374656403646d6f6465656576656e746565706f636864726f77736676696577494466766965772d32"),
            2: Golden(
                json: #"{"t":"viewFrames","view":{"frames":[{"blob":"AAAAAWU=","body":{"h":500,"w":800},"epoch":"enc-8","mode":"replace","seq":42,"viewID":"view-1"},{"blob":"AAAAAUE=","body":null,"epoch":"enc-8","mode":"append","seq":43,"viewID":"view-1"},{"body":{"inputRejected":3,"reason":"forbidden"},"epoch":"rows","mode":"event","seq":7,"viewID":"view-2"}]}}"#,
                cbor: "a261746a766965774672616d65736476696577a1666672616d657383a663736571182a64626c6f6245000000016564626f6479a261681901f46177190320646d6f6465677265706c6163656565706f636865656e632d386676696577494466766965772d31a663736571182b64626c6f6245000000014164626f6479f6646d6f646566617070656e646565706f636865656e632d386676696577494466766965772d31a5637365710764626f6479a266726561736f6e69666f7262696464656e6d696e70757452656a656374656403646d6f6465656576656e746565706f636864726f77736676696577494466766965772d32"),
        ],
        "hello-live-views": [
            1: Golden(
                json: #"{"clientCaps":{"alwaysOn":false,"canCast":false,"canDirectConnect":false,"canHost":false,"canMirrorCarbon":false,"canOpenSealedV2":false,"canProvideIntelligence":false,"canReceiveLiveViews":true,"canRestoreHydrangeaRetainedRootsV1":false,"canRouteAppMessages":false,"canRunAgents":false,"canServeTreeApprovals":false,"canServeUnifiedProjection":false,"canSyncRoster":false,"maxDecodableWireDialect":2,"mesh":1},"deviceID":"device-1","deviceLabel":"Client","protocolVersion":1,"scopeClaim":"approve"}"#,
                cbor: "a5686465766963654944686465766963652d316a636c69656e7443617073b0646d657368016763616e43617374f46763616e486f7374f468616c776179734f6ef46c63616e52756e4167656e7473f46d63616e53796e63526f73746572f46f63616e4d6972726f72436172626f6ef46f63616e4f70656e5365616c65645632f47063616e446972656374436f6e6e656374f47363616e526563656976654c6976655669657773f57363616e526f7574654170704d65737361676573f47563616e536572766554726565417070726f76616c73f47663616e50726f76696465496e74656c6c6967656e6365f4776d61784465636f6461626c65576972654469616c65637402781963616e5365727665556e696669656450726f6a656374696f6ef4782263616e526573746f726548796472616e67656152657461696e6564526f6f74735631f46a73636f7065436c61696d67617070726f76656b6465766963654c6162656c66436c69656e746f70726f746f636f6c56657273696f6e01"),
            2: Golden(
                json: #"{"clientCaps":{"alwaysOn":false,"canCast":false,"canDirectConnect":false,"canHost":false,"canMirrorCarbon":false,"canMirrorHydrangea":false,"canOpenSealedV2":false,"canProvideIntelligence":false,"canReceiveLiveViews":true,"canRestoreHydrangeaRetainedRootsV1":false,"canRouteAppMessages":false,"canRunAgents":false,"canServeTreeApprovals":false,"canServeUnifiedProjection":false,"canSyncRoster":false,"maxDecodableWireDialect":2,"mesh":1},"deviceID":"device-1","deviceLabel":"Client","protocolVersion":1,"scopeClaim":"approve"}"#,
                cbor: "a5686465766963654944686465766963652d316a636c69656e7443617073b1646d657368016763616e43617374f46763616e486f7374f468616c776179734f6ef46c63616e52756e4167656e7473f46d63616e53796e63526f73746572f46f63616e4d6972726f72436172626f6ef46f63616e4f70656e5365616c65645632f47063616e446972656374436f6e6e656374f47263616e4d6972726f7248796472616e676561f47363616e526563656976654c6976655669657773f57363616e526f7574654170704d65737361676573f47563616e536572766554726565417070726f76616c73f47663616e50726f76696465496e74656c6c6967656e6365f4776d61784465636f6461626c65576972654469616c65637402781963616e5365727665556e696669656450726f6a656374696f6ef4782263616e526573746f726548796472616e67656152657461696e6564526f6f74735631f46a73636f7065436c61696d67617070726f76656b6465766963654c6162656c66436c69656e746f70726f746f636f6c56657273696f6e01"),
        ],
    ]

    @Test(arguments: HydrangeaWireDialect.allCases)
    func reasonBearingInterrupt(wireDialect: HydrangeaWireDialect) throws {
        try Self.assertGolden(
            ClientMsg.interrupt(Self.sid, reason: "operator requested stop"),
            named: "interrupt-reason", wireDialect: wireDialect)
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func queuedSummaryAndSessionFacets(wireDialect: HydrangeaWireDialect) throws {
        #expect(!Self.queuedSummary.status.isTerminal)
        #expect(Self.queuedSummary.status.hasTurnInFlight)
        #expect(!Self.queuedSummary.isTurnDone)
        #expect(!Self.queuedSummary.isQuiescent)
        try Self.assertGolden(
            Self.queuedSummary, named: "queued-summary", wireDialect: wireDialect)
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func projectRootAndFacets(wireDialect: HydrangeaWireDialect) throws {
        try Self.assertGolden(Self.project, named: "project-facets", wireDialect: wireDialect)
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func treePendingApprovals(wireDialect: HydrangeaWireDialect) throws {
        try Self.assertGolden(
            Self.treeSnapshot, named: "tree-approvals", wireDialect: wireDialect)
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func appRequestBody(wireDialect: HydrangeaWireDialect) throws {
        try Self.assertGolden(
            ClientMsg.appRequest(namespace: "com.example.command", body: Self.body),
            named: "app-request", wireDialect: wireDialect)
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func appEventBody(wireDialect: HydrangeaWireDialect) throws {
        try Self.assertGolden(
            HostMsg.appEvent(namespace: "com.example.command", body: Self.body),
            named: "app-event", wireDialect: wireDialect)
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func v1HelloWithClientCapabilities(wireDialect: HydrangeaWireDialect) throws {
        try Self.assertGolden(
            Self.helloWithProjectionCapabilities,
            named: "hello-client-capabilities", wireDialect: wireDialect)
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func liveViewOpenWithResumeAndPausedPrefetch(wireDialect: HydrangeaWireDialect) throws {
        try Self.assertGolden(
            Self.viewOpenWithResume, named: "view-open-resume", wireDialect: wireDialect)
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func liveViewFramesInEveryModeWithAndWithoutBlob(wireDialect: HydrangeaWireDialect) throws {
        try Self.assertGolden(
            Self.viewFramesEveryMode, named: "view-frames-modes", wireDialect: wireDialect)
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func helloReceivingLiveViews(wireDialect: HydrangeaWireDialect) throws {
        try Self.assertGolden(
            Self.helloReceivingLiveViews, named: "hello-live-views", wireDialect: wireDialect)
    }

    /// The raw strings are wire contract; an unknown one decodes to the safe reading.
    @Test func liveViewEnumSpellingsAndUnknownFallbacks() throws {
        #expect(LiveViewCloseReason.allCases.map(\.rawValue) == [
            "complete", "unsupported", "forbidden", "notFound", "ownerGone", "tooManyViews",
            "budget", "replaced", "error",
        ])
        #expect(LiveViewFrameMode.allCases.map(\.rawValue) == ["replace", "append", "event"])
        let closed = try ProtocolJSON.decode(
            LiveViewClosed.self, from: Data(#"{"reason":"sunspots","viewID":"v"}"#.utf8))
        #expect(closed.reason == .error)
        let frame = try ProtocolJSON.decode(
            LiveViewFrame.self,
            from: Data(#"{"body":null,"epoch":"e","mode":"hologram","seq":1,"viewID":"v"}"#.utf8))
        #expect(frame.mode == .replace)
    }

    private static func assertGolden<T: Codable & Equatable & Sendable>(
        _ value: T, named name: String, wireDialect: HydrangeaWireDialect,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let json = try ProtocolJSON.encode(value, wireDialect: wireDialect)
        let cbor = try CBOREncoder(wireDialect: wireDialect).encode(value)

        #expect(
            try ProtocolJSON.encode(value, wireDialect: wireDialect) == json,
            "JSON encoding must be deterministic", sourceLocation: sourceLocation)
        #expect(
            try CBOREncoder(wireDialect: wireDialect).encode(value) == cbor,
            "CBOR encoding must be deterministic", sourceLocation: sourceLocation)
        #expect(try ProtocolJSON.decode(T.self, from: json) == value, sourceLocation: sourceLocation)
        #expect(try CBORDecoder().decode(T.self, from: cbor) == value, sourceLocation: sourceLocation)

        if ProcessInfo.processInfo.environment["NUCLEIC_PRINT_PROJECTION_GOLDENS"] == "1" {
            print("PROJECTION-GOLDEN \(name) v\(wireDialect.rawValue) JSON \(String(decoding: json, as: UTF8.self))")
            print("PROJECTION-GOLDEN \(name) v\(wireDialect.rawValue) CBOR \(cbor.hexString)")
            return
        }

        let expected = try #require(
            goldens[name]?[wireDialect.rawValue],
            "Missing golden for \(name) v\(wireDialect.rawValue)",
            sourceLocation: sourceLocation)
        #expect(String(decoding: json, as: UTF8.self) == expected.json, sourceLocation: sourceLocation)
        #expect(cbor.hexString == expected.cbor, sourceLocation: sourceLocation)
    }
}

private extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
