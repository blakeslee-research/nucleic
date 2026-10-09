#!/usr/bin/env python3
"""Check normalized convergence between Hydrangea and its monorepo copies."""

from __future__ import annotations

import argparse
import difflib
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable


# This is intentionally an allowlist, not a runtime-discovered mapping. Adding a moved file
# requires a reviewed manifest change; otherwise the checker reports it as unmapped drift.
PROTOCOL_FILES = (
    "ActivityScale.swift",
    "ActivityShading.swift",
    "AgentEvent.swift",
    "Approval.swift",
    "AskUserQuestion.swift",
    "CBOR/CBORDecoder.swift",
    "CBOR/CBOREncoder.swift",
    "CBOR/CBORValue.swift",
    "CBOR/WireFraming.swift",
    "CodexUsage.swift",
    "CoreIdentifiers.swift",
    "Drills/HydrangeaDrillConditionOverlay.swift",
    "Drills/HydrangeaDrillScenario.swift",
    "Drills/HydrangeaDrillScenarioCodec.swift",
    "ExitPlanMode.swift",
    "GrokUsage.swift",
    "Intelligence/IntelligenceSliderMath.swift",
    "Intelligence/PromptPurpose.swift",
    "JSONValue.swift",
    "JSONValueDecoder.swift",
    "LockDigest.swift",
    "Noise/NoiseHandshake.swift",
    "Noise/NoisePrimitives.swift",
    "Noise/SecureChannel.swift",
    "PlanReview.swift",
    "QueuedMessage.swift",
    "QuotaDuration.swift",
    "StreakState.swift",
    "SubscriptionPlan.swift",
    "Sync/AgentLoginMessages.swift",
    "Sync/CastLedger.swift",
    "Sync/CastMessages.swift",
    "Sync/CredentialFreshness.swift",
    "Sync/Dashboard.swift",
    "Sync/Direct/DirectCandidates.swift",
    "Sync/Direct/DirectSocketShim.swift",
    "Sync/Direct/DirectUpgrade.swift",
    "Sync/Direct/MultipathFrameChannel.swift",
    "Sync/Direct/PunchEngine.swift",
    "Sync/Direct/RUDPFrameChannel.swift",
    "Sync/Direct/StunClient.swift",
    "Sync/Direct/UDPSocket.swift",
    "Sync/FrameChannel.swift",
    "Sync/Handshake.swift",
    "Sync/HydrangeaMessages.swift",
    "Sync/HydrangeaRendezvous.swift",
    "Sync/IntelligenceCatalog.swift",
    "Sync/IntelligenceDelegation.swift",
    "Sync/LiveActivity.swift",
    "Sync/LiveViewMessages.swift",
    "Sync/LiveViewClient.swift",
    "Sync/MeshCastChannels.swift",
    "Sync/MeshDispatch.swift",
    "Sync/MessageEnvelope.swift",
    "Sync/ModelCatalog.swift",
    "Sync/ModelOutput.swift",
    "Sync/NIOClientFrameChannel.swift",
    "Sync/PeerTypes.swift",
    "Sync/ProtocolJSON.swift",
    "Sync/RelayEnrollment.swift",
    "Sync/RelayEnvelope.swift",
    "Sync/RelayTransport.swift",
    "Sync/ReleaseChannel.swift",
    "Sync/RunnerMessages.swift",
    "Sync/SealedCredential.swift",
    "Sync/SessionOwnership.swift",
    "Sync/StatusProjections.swift",
    "Sync/SyncClient.swift",
    "Sync/SyncTransportHint.swift",
    "Sync/SyncedSettings.swift",
    "Sync/ToolSummarySync.swift",
    "Sync/TranscriptSyncMessages.swift",
    "Sync/TransferMessages.swift",
    "Sync/WireMessages.swift",
    "Sync/WireDialect.swift",
    "Telemetry/Heartbeat.swift",
    "TokenCount.swift",
    "WindowsEnvironment.swift",
)

TAILNET_FILES = (
    "FDFrameChannel.swift",
    "TailnetListener.swift",
    "TailnetNode.swift",
    "TailnetSupport.swift",
)

PROTOCOL_TEST_FILES = (
    "ActivityScaleTests.swift",
    "ActivityShadingTests.swift",
    "AgentLoginMessageTests.swift",
    "CBORTests.swift",
    "CastWireTests.swift",
    "CodexUsageTests.swift",
    "ComposerTypingTests.swift",
    "CoreTypesTests.swift",
    "DirectUpgradeLoopbackTests.swift",
    "GrokUsageTests.swift",
    "HeartbeatTests.swift",
    "HydrangeaRendezvousTests.swift",
    "HydrangeaWireTests.swift",
    "IntelligenceCatalogTests.swift",
    "LiveActivitySnapshotTests.swift",
    "LockDigestTests.swift",
    "MeshDispatchScorerTests.swift",
    "ModelOutputTests.swift",
    "MultipathChannelTests.swift",
    "NoiseTests.swift",
    "PairingPayloadTransportTests.swift",
    "PeerTypesTests.swift",
    "ProtocolABIFixtureTests.swift",
    "ProtocolJSONTests.swift",
    "ProtocolProjectionVectorTests.swift",
    "PunchEngineTests.swift",
    "RUDPTests.swift",
    "RelayEnrollmentTests.swift",
    "RelayEnvelopeTests.swift",
    "RelayTransportTests.swift",
    "RunnerMessagesTests.swift",
    "SessionOwnershipTests.swift",
    "StreakStateTests.swift",
    "StunTests.swift",
    "TranscriptSyncWireTests.swift",
    "WireMessageTests.swift",
)

CORE_FILES = (
    "HydrangeaCadence.swift",
    "HydrangeaCrypto.swift",
    "HydrangeaEvictionPlanner.swift",
    "HydrangeaHoldingLedger.swift",
    "HydrangeaKeyCustody.swift",
    "HydrangeaProjectKeyBundleStore.swift",
    "HydrangeaLockFence.swift",
    "HydrangeaLockLedger.swift",
    "HydrangeaLockManager.swift",
    "HydrangeaManifest.swift",
    "HydrangeaPayload.swift",
    "HydrangeaPlacement.swift",
    "HydrangeaProjectMaterialization.swift",
    "HydrangeaProjectMutationFence.swift",
    "HydrangeaRestore.swift",
    "HydrangeaService.swift",
    "HydrangeaShardStore.swift",
    "HydrangeaSnapshotter.swift",
    "HydrangeaStoragePolicy.swift",
    "HydrangeaSyncCoordinator.swift",
)

CORE_TEST_FILES = (
    "HydrangeaCadenceTests.swift",
    "HydrangeaChunkerTests.swift",
    "HydrangeaCryptoTests.swift",
    "HydrangeaDurabilityEscrowTests.swift",
    "HydrangeaEvictionPlannerTests.swift",
    "HydrangeaExpectations.swift",
    "HydrangeaHoldingLedgerTests.swift",
    "HydrangeaKeyCustodyTests.swift",
    "HydrangeaLockFenceTests.swift",
    "HydrangeaLockLedgerTests.swift",
    "HydrangeaManifestTests.swift",
    "HydrangeaPlacementTests.swift",
    "HydrangeaProjectKeyBundleStoreTests.swift",
    "HydrangeaProjectMaterializationTests.swift",
    "HydrangeaServiceRestoreTests.swift",
    "HydrangeaServiceTests.swift",
    "HydrangeaShardStoreEvictionTests.swift",
    "HydrangeaShardStoreTests.swift",
    "HydrangeaSnapshotRestoreTests.swift",
    "HydrangeaStorageBudgetTests.swift",
    "HydrangeaStorageModeLoopbackSupport.swift",
    "HydrangeaStorageModeLoopbackTests.swift",
    "HydrangeaStoragePolicyTests.swift",
    "HydrangeaStoreSnapshotTests.swift",
    "HydrangeaSyncCoordinatorAdmissionTests.swift",
    "HydrangeaSyncCoordinatorTests.swift",
)

CONTINUITY_FILES = (
    "CastPersistence.swift",
    "FileMeshDispatchStore.swift",
    "HydrangeaImportMarkerStore.swift",
    "HydrangeaSessionMirror.swift",
    "MeshDebugLog.swift",
    "MeshDiagnostics.swift",
    "MeshDispatchImporter.swift",
    "MeshDispatchQueue.swift",
    "MeshGraph.swift",
    "MeshMessaging.swift",
)

CONTINUITY_TEST_FILES = (
    "ContinuityDTOCodingTests.swift",
    "MeshDispatchDualWriteTests.swift",
    "MeshDispatchImporterTests.swift",
    "MeshDispatchStoreTests.swift",
    "MeshDispatchUpgradeRoundTripTests.swift",
    "MeshDiagnosticsLogTests.swift",
    "MeshGraphBuildTests.swift",
)

MESH_FILES = (
    "ConnectionHandler.swift",
    "CredentialTombstoneStore.swift",
    "FilePairedDeviceStore.swift",
    "HostIdentityStore.swift",
    "HydrangeaRendezvousRuntime.swift",
    "LANAddress.swift",
    "LANBrowser.swift",
    "LANTransport.swift",
    "LiveViewMux.swift",
    "MeshIntelligence.swift",
    "MeshPathMonitor.swift",
    "MeshRosterMerge.swift",
    "PairedDeviceStore.swift",
    "PeerClient.swift",
    "PeerConnectionCandidatePlanner.swift",
    "PeerDialer.swift",
    "PeerDiscovery.swift",
    "PushRelayClient.swift",
    "RelayAccess.swift",
    "RelayListener.swift",
    "SyncHost.swift",
    "SyncHostBridge.swift",
    "SyncTransport.swift",
    "TailnetTransport.swift",
    "WideAreaDiscovery.swift",
)

MESH_TEST_FILES = (
    "CastSyncTests.swift",
    "CompositeSyncListenerTests.swift",
    "DirectStartChatSyncTests.swift",
    "FilePairedDeviceStoreTests.swift",
    "HydrangeaRendezvousRuntimeTests.swift",
    "HydrangeaWireLoopbackTests.swift",
    "LANAddressTests.swift",
    "LiveViewSyncTests.swift",
    "MeshDispatchSyncTests.swift",
    "MeshIntelligenceQueueTests.swift",
    "MeshRosterMergeTests.swift",
    "PeerClientTests.swift",
    "PeerDiscoveryTests.swift",
    "RelayListenerTests.swift",
    "SyncHostLivenessTests.swift",
    "SyncHostReconnectNudgeTests.swift",
    "SyncHostTests.swift",
    "SyncTestSupport.swift",
    "SyncTransportSettingTests.swift",
)

NODE_FILES = (
    "Client/HydrangeaClientLease.swift",
    "Client/HydrangeaClientCorrelation.swift",
    "Client/HydrangeaClientHandlers.swift",
    "Client/HydrangeaClientLifecycle.swift",
    "Client/HydrangeaClientMembership.swift",
    "Client/HydrangeaClientRuntime.swift",
    "Client/HydrangeaMirrorPolicy.swift",
    "Durability/HydrangeaDurabilityRuntime.swift",
    "Durability/HydrangeaReplicationProducer.swift",
    "Dispatch/HydrangeaNodeDispatch.swift",
    "Dispatch/HydrangeaNodePresence.swift",
    "Dispatch/HydrangeaNodeRebalance.swift",
    "Drills/HydrangeaDrillClock.swift",
    "Drills/HydrangeaDrillController.swift",
    "Drills/HydrangeaDrillOptions.swift",
    "Drills/HydrangeaDrillReport.swift",
    "Drills/HydrangeaSimulatedConditionSource.swift",
    "HydrangeaCredentialDelegate.swift",
    "HydrangeaDispatchDelegate.swift",
    "HydrangeaDurabilityDataSource.swift",
    "HydrangeaHostDelegate.swift",
    "HydrangeaAppMessageDelegate.swift",
    "HydrangeaLiveViewDelegate.swift",
    "HydrangeaNode.swift",
    "HydrangeaNodeClient.swift",
    "HydrangeaNodeConfiguration.swift",
    "HydrangeaNodeDiagnostics.swift",
    "HydrangeaNodePairing.swift",
    "Lock/HydrangeaLockAuthority.swift",
    "Lock/HydrangeaLockAuthorityWire.swift",
    "Lock/HydrangeaLockContext.swift",
    "Persistence/FileHydrangeaDocumentStore.swift",
    "Persistence/HydrangeaLegacyPersistencePort.swift",
    "Persistence/HydrangeaNodeSettings.swift",
    "Persistence/HydrangeaPersistenceCoordinator.swift",
    "Persistence/HydrangeaPersistenceModels.swift",
    "Persistence/HydrangeaStartupGates.swift",
    "Persistence/HydrangeaStoreLocation.swift",
    "Resuscitation/HydrangeaRelayPresenceProbe.swift",
    "Resuscitation/HydrangeaResuscitationLedger.swift",
    "Resuscitation/HydrangeaSessionFence.swift",
    "Resuscitation/HydrangeaSessionResuscitator.swift",
    "Resuscitation/HydrangeaSessionOwnershipPersistence.swift",
    "Server/HydrangeaMirrorServing.swift",
    "Server/HydrangeaNodeTransferMirrorSource.swift",
    "Server/HydrangeaServerBridgeAdapter.swift",
    "Server/HydrangeaServerLifecycle.swift",
    "Server/HydrangeaTransportManager.swift",
)

NODE_TEST_FILES = (
    "HydrangeaDispatchSeamTests.swift",
    "HydrangeaDurabilityEscrowSeamTests.swift",
    "HydrangeaDurabilityPolicyTests.swift",
    "HydrangeaIdentitySecretImportTests.swift",
    "HydrangeaPairedDeviceImportTests.swift",
    "HydrangeaPersistenceDocumentStoreTests.swift",
    "HydrangeaPersistenceDualWriteTests.swift",
    "HydrangeaPersistenceUpgradeRoundTripTests.swift",
    "HydrangeaPersistenceGateSupport.swift",
    "HydrangeaPersistenceGateEnvelopeV1Tests.swift",
    "HydrangeaPersistenceGateRealMediaRoundTripTests.swift",
    "HydrangeaPersistenceGateSourceFailureTests.swift",
    "HydrangeaPersistenceStartupGateTests.swift",
    "HydrangeaSessionAttributionTests.swift",
    "HydrangeaSessionFenceTests.swift",
    "HydrangeaResuscitationLedgerTests.swift",
    "HydrangeaRelayPresenceProbeTests.swift",
    "HydrangeaSessionResuscitatorTests.swift",
    "HydrangeaSettingsDTOCodingTests.swift",
    "HydrangeaStoreLocationTests.swift",
    "HydrangeaNodeClientRaceTests.swift",
    "HydrangeaNodeCorrelationRaceTests.swift",
    "HydrangeaNodeDTOCodingTests.swift",
    "HydrangeaNodeEvictionPassTests.swift",
    "HydrangeaNodeLockAuthorityRaceTests.swift",
    "HydrangeaNodeLockAuthorityTests.swift",
    "HydrangeaNodeOutboundPairingRaceTests.swift",
    "HydrangeaNodeHostScopeTests.swift",
    "HydrangeaNodePairingTests.swift",
    "HydrangeaNodePairingViabilityTests.swift",
    "HydrangeaNodeProfileTests.swift",
    "HydrangeaRebalanceTests.swift",
    "HydrangeaRendezvousRevocationTests.swift",
    "HydrangeaNodeReplicationProducerRaceTests.swift",
    "HydrangeaNodeRebuildTests.swift",
    "HydrangeaNodeServerTests.swift",
    "HydrangeaNodeStorageAdvertisementTests.swift",
    "HydrangeaManualReclamationPortTests.swift",
    "HydrangeaNodeTestSupport.swift",
    "Fixtures/Persistence/phase6-import-markers.json",
    "Fixtures/Persistence/phase7-import-markers.json",
    "Drills/HydrangeaDrillControllerTests.swift",
    "Drills/HydrangeaDrillFailoverPolicies.swift",
    "Drills/HydrangeaDrillNodeRunner.swift",
    "Drills/HydrangeaDrillScenarioCodecTests.swift",
    "Drills/HydrangeaDrillScenarioLibraryTests.swift",
    "Drills/Scenarios/asleep-in-bag.json",
    "Drills/Scenarios/battery-lies.json",
    "Drills/Scenarios/lan-blip-false-positive.json",
    "Drills/Scenarios/observer-partition.json",
    "Drills/Scenarios/sub-second-path-takeover.json",
    "Drills/Scenarios/sudden-death.json",
    "Drills/Scenarios/Codec/every-kind.json",
)

TRANSFER_FILES = (
    "HydrangeaTransferClaimAuthority.swift",
    "HydrangeaTransferDTOs.swift",
    "HydrangeaTransferEngine.swift",
    "HydrangeaTransferPayloadDelegate.swift",
    "HydrangeaTransferPersistence.swift",
    "SessionCopy.swift",
    "SessionTransferCoordinator.swift",
    "SessionTransferImporter.swift",
    "SessionTransferLock.swift",
    "TransferChannel.swift",
    "TransferClassifier.swift",
    "TransferRepository.swift",
)

TRANSFER_TEST_FILES = (
    "HydrangeaTransferClaimRaceTests.swift",
    "HydrangeaTransferDTOCodingTests.swift",
    "SessionTransferTests.swift",
    "TransferRepositoryTests.swift",
)

MIRROR_FILES = (
    "TranscriptMirrorStore.swift",
    "TranscriptSyncCoordinator.swift",
)

MIRROR_TEST_FILES = ("TranscriptMirrorTests.swift",)

PROJECTION_FILES = (
    "IncrementalTranscriptProjection.swift",
    "ToolPresentation.swift",
    "TranscriptDisplayRows.swift",
    "TranscriptProjection.swift",
    "TranscriptProjectionABI.swift",
)

PROJECTION_TEST_FILES = (
    "IncrementalProjectionEquivalenceTests.swift",
    "ToolPresentationTests.swift",
    "TranscriptDisplayRowsTests.swift",
)

PROJECTION_STORE_FILES = (
    "HydrangeaProjectionDerivation.swift",
    "HydrangeaProjectionStore.swift",
    "HydrangeaProjectionTypes.swift",
    "HydrangeaSessionContentStore.swift",
)

PROJECTION_STORE_TEST_FILES = (
    "HydrangeaProjectionStoreFixtures.swift",
    "HydrangeaProjectionStoreTests.swift",
    "HydrangeaProjectionTreeTests.swift",
    "HydrangeaSessionContentStoreTests.swift",
)

PROTOCOL_RENAMES = (("HydrangeaProtocol", "NucleicProtocol"),)
CORE_TEST_RENAMES = PROTOCOL_RENAMES + (("HydrangeaCore", "NucleicCore"),)
MESH_RENAMES = PROTOCOL_RENAMES + (
    ("HydrangeaTailnet", "NucleicTailnet"),
    ("HydrangeaMesh", "NucleicCore"),
)
NODE_RENAMES = PROTOCOL_RENAMES + (
    ("HydrangeaTailnet", "NucleicTailnet"),
    ("HydrangeaMesh", "NucleicCore"),
    ("HydrangeaCore", "NucleicCore"),
    ("HydrangeaContinuity", "NucleicCore"),
)
TRANSFER_RENAMES = PROTOCOL_RENAMES + (
    ("HydrangeaCore", "NucleicCore"),
    ("HydrangeaTransfer", "NucleicCore"),
)
MIRROR_RENAMES = PROTOCOL_RENAMES + (
    ("HydrangeaCore", "NucleicCore"),
    ("HydrangeaMirror", "NucleicCore"),
)
PROJECTION_RENAMES = PROTOCOL_RENAMES + (
    ("HydrangeaRemoteProjection", "NucleicRemoteProjection"),
)
# The projection store keeps its Hydrangea name on both sides — the monorepo links the very same
# target — so the protocol import is the only rename either tree needs.
PROJECTION_STORE_RENAMES = PROTOCOL_RENAMES


@dataclass(frozen=True)
class TreeMapping:
    label: str
    hydrangea_root: str
    monorepo_root: str
    files: tuple[str, ...]
    hydrangea_ignored: tuple[str, ...] = ()
    monorepo_ignored: tuple[str, ...] = ()
    hydrangea_scan_excluded_subtrees: tuple[str, ...] = ()
    monorepo_scan_excluded_subtrees: tuple[str, ...] = ()
    module_renames: tuple[tuple[str, str], ...] = ()
    scan_monorepo_root: bool = True


TREE_MAPPINGS = (
    TreeMapping(
        "protocol sources",
        "hydrangea/Sources/HydrangeaProtocol",
        "Sources/NucleicProtocol",
        PROTOCOL_FILES,
        monorepo_ignored=(
            # App-domain pull-request types. They live in NucleicProtocol only because the iOS
            # remote links that module and renders its own cards — the same reason `ExitPlanMode`
            # and `PlanReview` do. Nothing in them is mesh code, so they do not move to Hydrangea.
            "PullRequestHandoff.swift",
            "PullRequestReview.swift",
        ),
    ),
    TreeMapping(
        "tailnet sources",
        "hydrangea/Sources/HydrangeaTailnet",
        "Sources/NucleicTailnet",
        TAILNET_FILES,
        module_renames=PROTOCOL_RENAMES,
    ),
    TreeMapping(
        "protocol tests",
        "hydrangea/Tests/HydrangeaProtocolTests",
        "Tests/NucleicProtocolTests",
        PROTOCOL_TEST_FILES,
        # Suites for the two app-domain sources ignored by the protocol source mapping above.
        monorepo_ignored=(
            "PullRequestHandoffTests.swift",
            "PullRequestReviewTests.swift",
        ),
        module_renames=PROTOCOL_RENAMES,
    ),
    TreeMapping(
        "core sources",
        "hydrangea/Sources/HydrangeaCore",
        "Sources/NucleicCore/Hydrangea",
        CORE_FILES,
        hydrangea_ignored=(
            # Four relocated helpers are compared by EXPLICIT_FILE_MAPPINGS below.
            "Support/FilePermissions.swift",
            "Support/PortableLogging.swift",
            "Support/SecretFile.swift",
            "Support/WindowsFileIO.swift",
            # The promoted transcript codec keeps its app-wide NucleicCore locations rather than
            # moving under Sources/NucleicCore/Hydrangea; also compared by EXPLICIT_FILE_MAPPINGS.
            "Transcript/SessionHeader.swift",
            "Transcript/TranscriptWriter.swift",
            "Transcript/TranscriptReader.swift",
            "Support/SerialQueueExecutor.swift",
            # The shared per-worktree Git state probe sits beside the monorepo's other Git
            # helpers rather than under Sources/NucleicCore/Hydrangea; compared by
            # EXPLICIT_FILE_MAPPINGS below.
            "Support/HydrangeaGitWorktreeStateProbe.swift",
            # Deliberately divergent extraction shims.
            "Support/ConflictDetector.swift",
            "Support/GitRunner.swift",
            "Support/TransferGit.swift",
        ),
        module_renames=PROTOCOL_RENAMES,
    ),
    TreeMapping(
        "core tests",
        "hydrangea/Tests/HydrangeaCoreTests",
        "Tests/NucleicHydrangeaTests",
        CORE_TEST_FILES,
        # Node is independently and exhaustively scanned by the narrower Node test root below.
        monorepo_scan_excluded_subtrees=("Node",),
        # Relocated timeout test compared by EXPLICIT_FILE_MAPPINGS below.
        hydrangea_ignored=("GitRunnerTimeoutTests.swift",),
        # Relocated package mesh test compared by EXPLICIT_FILE_MAPPINGS below.
        monorepo_ignored=("SecretStoreTests.swift",),
        module_renames=CORE_TEST_RENAMES,
    ),
    TreeMapping(
        "continuity sources",
        "hydrangea/Sources/HydrangeaContinuity",
        "Sources/NucleicCore/Cast",
        CONTINUITY_FILES,
        hydrangea_ignored=("WireSessionSummary.swift",),
        module_renames=PROTOCOL_RENAMES,
    ),
    TreeMapping(
        "continuity tests",
        "hydrangea/Tests/HydrangeaContinuityTests",
        "Tests/NucleicCoreTests",
        CONTINUITY_TEST_FILES,
        module_renames=CORE_TEST_RENAMES,
        scan_monorepo_root=False,
    ),
    TreeMapping(
        "mesh sources",
        "hydrangea/Sources/HydrangeaMesh",
        "Sources/NucleicCore/Sync",
        MESH_FILES,
        hydrangea_ignored=(
            # Seven relocated helpers are compared by EXPLICIT_FILE_MAPPINGS below.
            "Support/FilePermissions.swift",
            "Support/KeychainOwnedAccess.swift",
            "Support/LinuxSecretStore.swift",
            "Support/PortableLogging.swift",
            "Support/SecretFile.swift",
            "Support/SecretStore.swift",
            "NotificationDoNotDisturb.swift",
            # Deliberately divergent extraction shims.
            "Support/NucleicPaths.swift",
            "Support/NucleicProtocolNamespace.swift",
            "Support/SyncHostBridgeTypes.swift",
        ),
        monorepo_ignored=(
            # These Sync files deliberately remain app-side in Phase 1.
            "CredentialProvider.swift",
            "RemoteIntelligence.swift",
            "RunnerCredentialVault.swift",
            "RunnerPoolClient.swift",
            # The Mac-to-Mac provider-login lineage clock. A `UserDefaults`-backed store whose only
            # consumers are `CredentialProvider` (above) and the app's `AppStore` credential-sync
            # extension, so it stays app-side alongside them; no twinned Sync file uses it.
            "CredentialLineage.swift",
            # App/MDM persistence facade over the shared `DiscoveryDomainConfiguration` that
            # lives in the twinned `WideAreaDiscovery.swift`. It reads `UserDefaults`, which the
            # standalone package deliberately does not depend on, so only the monorepo has it.
            "DiscoveryDomainSetting.swift",
        ),
        module_renames=MESH_RENAMES,
    ),
    TreeMapping(
        "mesh tests",
        "hydrangea/Tests/HydrangeaMeshTests",
        "Tests/NucleicCoreTests",
        MESH_TEST_FILES,
        hydrangea_ignored=("SecretStoreTests.swift",),
        module_renames=MESH_RENAMES,
        # NucleicCoreTests contains many unrelated app tests. The explicit file tuple is the
        # complete monorepo-side scope; Hydrangea is still scanned for unmapped additions.
        scan_monorepo_root=False,
    ),
    TreeMapping(
        "transfer sources",
        "hydrangea/Sources/HydrangeaTransfer",
        "Sources/NucleicCore/Transfer",
        TRANSFER_FILES,
        monorepo_ignored=("TransferGit.swift",),
        module_renames=TRANSFER_RENAMES,
    ),
    TreeMapping(
        "transfer tests",
        "hydrangea/Tests/HydrangeaTransferTests",
        "Tests/NucleicCoreTests",
        TRANSFER_TEST_FILES,
        module_renames=TRANSFER_RENAMES,
        scan_monorepo_root=False,
    ),
    TreeMapping(
        "mirror sources",
        "hydrangea/Sources/HydrangeaMirror",
        "Sources/NucleicCore/Mirror",
        MIRROR_FILES,
        module_renames=MIRROR_RENAMES,
    ),
    TreeMapping(
        "mirror tests",
        "hydrangea/Tests/HydrangeaMirrorTests",
        "Tests/NucleicCoreTests",
        MIRROR_TEST_FILES,
        module_renames=MIRROR_RENAMES,
        # NucleicCoreTests contains many unrelated app tests. The explicit file tuple is the
        # complete monorepo-side scope; Hydrangea is still scanned for unmapped additions.
        scan_monorepo_root=False,
    ),
    TreeMapping(
        "node sources",
        "hydrangea/Sources/HydrangeaNode",
        "Sources/NucleicCore/Node",
        NODE_FILES,
        module_renames=NODE_RENAMES,
    ),
    TreeMapping(
        "node tests",
        "hydrangea/Tests/HydrangeaNodeTests",
        "Tests/NucleicHydrangeaTests/Node",
        NODE_TEST_FILES,
        hydrangea_ignored=(
            # Deliberately divergent end-to-end ceremony suite. Both trees carry a
            # `MacToMacPairingEndToEndTests`, but they drive different top halves: the monorepo
            # copy (Tests/NucleicCoreTests) enters through `AppStore.answerPendingMacPairing`
            # because that call is the regression boundary behind the macOS Join button, while
            # standalone Hydrangea has no AppStore/UI projection and answers the correlated node
            # DTO directly. The shared lower half is already gated by the twinned
            # `HydrangeaNodePairingTests`/`HydrangeaNodePairingViabilityTests`.
            "MacToMacPairingEndToEndTests.swift",
            # The SILGen-workaround helper is one file in the monorepo's single test target and one
            # per package test target; compared by EXPLICIT_FILE_MAPPINGS below.
            "HydrangeaExpectations.swift",
        ),
        module_renames=NODE_RENAMES,
    ),
    TreeMapping(
        "projection sources",
        "hydrangea/Sources/HydrangeaRemoteProjection",
        "ios/NucleicRemote/NucleicRemote/Views/Transcript",
        PROJECTION_FILES,
        # The only mapping whose monorepo root is an app-UI directory rather than a target
        # root: the folder is the iOS app's transcript view directory, and only these five
        # pure-model sources form the SPM target. This ignore list must stay identical to the
        # `exclude:` list on the root Package.swift `projectionTarget` — a new sibling card
        # fails both this gate and SwiftPM's unhandled-files check until it is classified.
        monorepo_ignored=(
            "AskUserQuestionResultCard.swift",
            "ExitPlanModeCard.swift",
            "GitCommitCard.swift",
            "HostCommandSummary.swift",
            "HostExecCard.swift",
            "MarkdownText.swift",
            "PullRequestHandoffCard.swift",
            "PullRequestReviewCard.swift",
            "SandboxToolDisplay.swift",
            "ToolGroupRow.swift",
        ),
        module_renames=PROJECTION_RENAMES,
    ),
    TreeMapping(
        "projection tests",
        "hydrangea/Tests/HydrangeaRemoteProjectionTests",
        "Tests/NucleicRemoteProjectionTests",
        PROJECTION_TEST_FILES,
        module_renames=PROJECTION_RENAMES,
    ),
    TreeMapping(
        "projection store sources",
        "hydrangea/Sources/HydrangeaProjectionStore",
        "Sources/HydrangeaProjectionStore",
        PROJECTION_STORE_FILES,
        module_renames=PROJECTION_STORE_RENAMES,
    ),
    TreeMapping(
        "projection store tests",
        "hydrangea/Tests/HydrangeaProjectionStoreTests",
        "Tests/HydrangeaProjectionStoreTests",
        PROJECTION_STORE_TEST_FILES,
        module_renames=PROJECTION_STORE_RENAMES,
    ),
)

# These helpers are byte-for-byte shared, but their locations do not have a common tree root.
EXPLICIT_FILE_MAPPINGS = (
    (
        "core test",
        "hydrangea/Tests/HydrangeaCoreTests/GitRunnerTimeoutTests.swift",
        "Tests/NucleicCoreTests/GitRunnerTimeoutTests.swift",
        CORE_TEST_RENAMES,
    ),
    (
        "node test helper",
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaExpectations.swift",
        "Tests/NucleicHydrangeaTests/HydrangeaExpectations.swift",
        NODE_RENAMES,
    ),
    (
        "core helper",
        "hydrangea/Sources/HydrangeaCore/Support/SecretFile.swift",
        "Sources/NucleicCore/SecretFile.swift",
        PROTOCOL_RENAMES,
    ),
    (
        "core helper",
        "hydrangea/Sources/HydrangeaCore/Support/PortableLogging.swift",
        "Sources/NucleicCore/PortableLogging.swift",
        PROTOCOL_RENAMES,
    ),
    (
        "core helper",
        "hydrangea/Sources/HydrangeaCore/Support/WindowsFileIO.swift",
        "Sources/NucleicCore/Windows/WindowsFileIO.swift",
        PROTOCOL_RENAMES,
    ),
    (
        "core helper",
        "hydrangea/Sources/HydrangeaCore/Support/FilePermissions.swift",
        "Sources/NucleicCore/Windows/FilePermissions.swift",
        PROTOCOL_RENAMES,
    ),
    (
        "core helper",
        "hydrangea/Sources/HydrangeaCore/Support/HydrangeaGitWorktreeStateProbe.swift",
        "Sources/NucleicCore/Git/HydrangeaGitWorktreeStateProbe.swift",
        PROTOCOL_RENAMES,
    ),
    (
        "core codec",
        "hydrangea/Sources/HydrangeaCore/Transcript/SessionHeader.swift",
        "Sources/NucleicCore/Transcript/SessionHeader.swift",
        PROTOCOL_RENAMES,
    ),
    (
        "core codec",
        "hydrangea/Sources/HydrangeaCore/Transcript/TranscriptWriter.swift",
        "Sources/NucleicCore/Transcript/TranscriptWriter.swift",
        PROTOCOL_RENAMES,
    ),
    (
        "core codec",
        "hydrangea/Sources/HydrangeaCore/Transcript/TranscriptReader.swift",
        "Sources/NucleicCore/Transcript/TranscriptReader.swift",
        PROTOCOL_RENAMES,
    ),
    (
        "core helper",
        "hydrangea/Sources/HydrangeaCore/Support/SerialQueueExecutor.swift",
        "Sources/NucleicCore/SerialQueueExecutor.swift",
        PROTOCOL_RENAMES,
    ),
    (
        "mesh source",
        "hydrangea/Sources/HydrangeaMesh/NotificationDoNotDisturb.swift",
        "Sources/NucleicCore/NotificationDoNotDisturb.swift",
        MESH_RENAMES,
    ),
    (
        "mesh helper",
        "hydrangea/Sources/HydrangeaMesh/Support/SecretStore.swift",
        "Sources/NucleicCore/SecretStore.swift",
        MESH_RENAMES,
    ),
    (
        "mesh helper",
        "hydrangea/Sources/HydrangeaMesh/Support/KeychainOwnedAccess.swift",
        "Sources/NucleicCore/KeychainOwnedAccess.swift",
        MESH_RENAMES,
    ),
    (
        "mesh helper",
        "hydrangea/Sources/HydrangeaMesh/Support/LinuxSecretStore.swift",
        "Sources/NucleicCore/LinuxSecretStore.swift",
        MESH_RENAMES,
    ),
    (
        "mesh test",
        "hydrangea/Tests/HydrangeaMeshTests/SecretStoreTests.swift",
        "Tests/NucleicHydrangeaTests/SecretStoreTests.swift",
        MESH_RENAMES,
    ),
    (
        "mesh helper",
        "hydrangea/Sources/HydrangeaMesh/Support/PortableLogging.swift",
        "Sources/NucleicCore/PortableLogging.swift",
        MESH_RENAMES,
    ),
    (
        "mesh helper",
        "hydrangea/Sources/HydrangeaMesh/Support/SecretFile.swift",
        "Sources/NucleicCore/SecretFile.swift",
        MESH_RENAMES,
    ),
    (
        "mesh helper",
        "hydrangea/Sources/HydrangeaMesh/Support/FilePermissions.swift",
        "Sources/NucleicCore/Windows/FilePermissions.swift",
        MESH_RENAMES,
    ),
)

# Auditable exclusions outside or within the covered roots. The scoped ignored entries above
# make directory-addition detection exact; this list documents why divergent Hydrangea files
# and non-source package material are outside the convergence gate.
DELIBERATE_EXCLUSIONS = (
    "hydrangea/Sources/HydrangeaCore/Support/GitRunner.swift",
    "hydrangea/Sources/HydrangeaCore/Support/ConflictDetector.swift",
    "hydrangea/Sources/HydrangeaCore/Support/TransferGit.swift (TransferGitProbe shim; transfer mapping ignores the monorepo origin because non-transfer callers still require it)",
    "hydrangea/Sources/HydrangeaContinuity/WireSessionSummary.swift",
    "hydrangea/Sources/HydrangeaMesh/Support/NucleicPaths.swift (minimal data-root extraction shim)",
    "hydrangea/Sources/HydrangeaMesh/Support/NucleicProtocolNamespace.swift (old-module namespace alias for SyncHostBridge)",
    "hydrangea/Sources/HydrangeaMesh/Support/SyncHostBridgeTypes.swift (two app-fused bridge types extracted with provenance)",
    "hydrangea/Tests/HydrangeaNodeTests/MacToMacPairingEndToEndTests.swift (node-DTO entry point; the monorepo twin enters through AppStore.answerPendingMacPairing instead)",
    "hydrangea/Package.swift",
    "hydrangea/README.md",
    "hydrangea/docs/**",
)

# The ABI test must follow the renamed directory layout to find its source under test. These are
# exact, byte-pinned differences rather than general normalization rules: if either expected line
# changes, the pair drifts. All other bytes in the file remain comparable.
PINNED_FILE_DIFFERENCES = {
    **{
        (
            f"hydrangea/Tests/HydrangeaContinuityTests/{filename}",
            f"Tests/NucleicCoreTests/{filename}",
        ): (
            (
                "import Foundation\nimport Testing\nimport HydrangeaProtocol\n\n"
                "@testable import HydrangeaContinuity\n",
                "import Foundation\nimport Testing\nimport NucleicProtocol\n\n"
                "@testable import NucleicCore\n",
                "package protocol and continuity test imports collapse inside NucleicCore",
            ),
        )
        for filename in CONTINUITY_TEST_FILES
    },
    **{
        (
            f"hydrangea/Tests/HydrangeaNodeTests/{filename}",
            f"Tests/NucleicHydrangeaTests/Node/{filename}",
        ): (
            (
                "import Foundation\nimport Testing\n\n@testable import HydrangeaNode\n",
                "import Foundation\nimport Testing\n\n@testable import NucleicCore\n",
                "package node test import collapses inside NucleicCore",
            ),
        )
        for filename in (
            "HydrangeaPersistenceDocumentStoreTests.swift",
            "HydrangeaPersistenceStartupGateTests.swift",
            "HydrangeaSettingsDTOCodingTests.swift",
            "HydrangeaStoreLocationTests.swift",
        )
    },
    (
        "hydrangea/Tests/HydrangeaMeshTests/SecretStoreTests.swift",
        "Tests/NucleicHydrangeaTests/SecretStoreTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\n\n@testable import HydrangeaMesh\n",
            "import Foundation\nimport Testing\n\n@testable import NucleicCore\n",
            "package mesh test import collapses inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaMeshTests/PeerClientTests.swift",
        "Tests/NucleicCoreTests/PeerClientTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\nimport HydrangeaProtocol\n"
            "import HydrangeaCore\n\n@testable import HydrangeaMesh\n",
            "import Foundation\nimport Testing\nimport NucleicProtocol\n\n"
            "@testable import NucleicCore\n",
            "package protocol, core, and mesh test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaMesh/PeerClient.swift",
        "Sources/NucleicCore/Sync/PeerClient.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaProtocol\nimport HydrangeaTransfer\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package transfer import collapses inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaMesh/SyncHostBridge.swift",
        "Sources/NucleicCore/Sync/SyncHostBridge.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaCore\n",
            "import NucleicProtocol\n",
            "promoted transcript codec import collapses inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaMirror/TranscriptMirrorStore.swift",
        "Sources/NucleicCore/Mirror/TranscriptMirrorStore.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaCore\nimport HydrangeaProtocol\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package codec import collapses inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaMirror/TranscriptSyncCoordinator.swift",
        "Sources/NucleicCore/Mirror/TranscriptSyncCoordinator.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaCore\nimport HydrangeaProtocol\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package codec import collapses inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaMirrorTests/TranscriptMirrorTests.swift",
        "Tests/NucleicCoreTests/TranscriptMirrorTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\nimport HydrangeaCore\nimport HydrangeaProtocol\n\n@testable import HydrangeaMirror\n",
            "import Foundation\nimport Testing\nimport NucleicProtocol\n\n@testable import NucleicCore\n",
            "package codec import collapses inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Durability/HydrangeaDurabilityRuntime.swift",
        "Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\nimport HydrangeaCore\n",
            "import NucleicProtocol\n",
            "package protocol, mesh, and core imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Durability/HydrangeaReplicationProducer.swift",
        "Sources/NucleicCore/Node/Durability/HydrangeaReplicationProducer.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\nimport HydrangeaCore\nimport HydrangeaTransfer\n",
            "import NucleicProtocol\n",
            "package protocol, mesh, and core imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/HydrangeaDispatchDelegate.swift",
        "Sources/NucleicCore/Node/HydrangeaDispatchDelegate.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaContinuity\n",
            "import NucleicProtocol\n",
            "package protocol and continuity imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodeDispatch.swift",
        "Sources/NucleicCore/Node/Dispatch/HydrangeaNodeDispatch.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaProtocol\nimport HydrangeaContinuity\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package protocol and continuity imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodePresence.swift",
        "Sources/NucleicCore/Node/Dispatch/HydrangeaNodePresence.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaProtocol\nimport HydrangeaMesh\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package protocol and mesh imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/HydrangeaLiveViewDelegate.swift",
        "Sources/NucleicCore/Node/HydrangeaLiveViewDelegate.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaProtocol\nimport HydrangeaMesh\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package protocol and mesh imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodeRebalance.swift",
        "Sources/NucleicCore/Node/Dispatch/HydrangeaNodeRebalance.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaProtocol\nimport HydrangeaTransfer\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package protocol and transfer imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/HydrangeaDurabilityDataSource.swift",
        "Sources/NucleicCore/Node/HydrangeaDurabilityDataSource.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaCore\n",
            "import Foundation\n",
            "package core import collapses inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/HydrangeaNodeDiagnostics.swift",
        "Sources/NucleicCore/Node/HydrangeaNodeDiagnostics.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaCore\nimport HydrangeaContinuity\n",
            "import Foundation\n",
            "package core and continuity imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientLease.swift",
        "Sources/NucleicCore/Node/Client/HydrangeaClientLease.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\nimport HydrangeaTransfer\n",
            "import NucleicProtocol\n",
            "package protocol and mesh imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientHandlers.swift",
        "Sources/NucleicCore/Node/Client/HydrangeaClientHandlers.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\n",
            "import NucleicProtocol\n",
            "package protocol and mesh imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientLifecycle.swift",
        "Sources/NucleicCore/Node/Client/HydrangeaClientLifecycle.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaCore\nimport HydrangeaMesh\nimport HydrangeaTransfer\n",
            "import NucleicProtocol\n",
            "package protocol and mesh imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientMembership.swift",
        "Sources/NucleicCore/Node/Client/HydrangeaClientMembership.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\n",
            "import NucleicProtocol\n",
            "package protocol and mesh imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientRuntime.swift",
        "Sources/NucleicCore/Node/Client/HydrangeaClientRuntime.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\nimport HydrangeaTransfer\nimport HydrangeaMirror\n",
            "import NucleicProtocol\n",
            "package protocol, mesh, and mirror imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift",
        "Sources/NucleicCore/Node/HydrangeaNode.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaProtocol\nimport HydrangeaTransfer\nimport HydrangeaMirror\nimport HydrangeaCore\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package transfer, mirror and core imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift",
        "Sources/NucleicCore/Node/HydrangeaNodeConfiguration.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaProtocol\nimport HydrangeaTransfer\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package transfer import collapses inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaTransfer/HydrangeaTransferEngine.swift",
        "Sources/NucleicCore/Transfer/HydrangeaTransferEngine.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaProtocol\nimport HydrangeaCore\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package core import collapses inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaTransfer/TransferRepository.swift",
        "Sources/NucleicCore/Transfer/TransferRepository.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaProtocol\nimport HydrangeaCore\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package core import collapses inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaTransferTests/HydrangeaTransferClaimRaceTests.swift",
        "Tests/NucleicCoreTests/HydrangeaTransferClaimRaceTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\nimport HydrangeaProtocol\nimport HydrangeaCore\n\n@testable import HydrangeaTransfer\n",
            "import Foundation\nimport Testing\nimport NucleicProtocol\n\n@testable import NucleicCore\n",
            "monorepo transfer tests collapse protocol, core, and transfer modules",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaTransferTests/HydrangeaTransferDTOCodingTests.swift",
        "Tests/NucleicCoreTests/HydrangeaTransferDTOCodingTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\nimport HydrangeaProtocol\nimport HydrangeaCore\n\n@testable import HydrangeaTransfer\n",
            "import Foundation\nimport Testing\nimport NucleicProtocol\n\n@testable import NucleicCore\n",
            "monorepo transfer tests collapse protocol, core, and transfer modules",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaTransferTests/SessionTransferTests.swift",
        "Tests/NucleicCoreTests/SessionTransferTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\nimport HydrangeaProtocol\nimport HydrangeaCore\n\n@testable import HydrangeaTransfer\n",
            "import Foundation\nimport Testing\nimport NucleicProtocol\n\n@testable import NucleicCore\n",
            "monorepo transfer tests collapse protocol, core, and transfer modules",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaTransferTests/TransferRepositoryTests.swift",
        "Tests/NucleicCoreTests/TransferRepositoryTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\nimport HydrangeaProtocol\nimport HydrangeaCore\n\n@testable import HydrangeaTransfer\n",
            "import Foundation\nimport Testing\nimport NucleicProtocol\n\n@testable import NucleicCore\n",
            "monorepo transfer tests collapse protocol, core, and transfer modules",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaProtocolTests/ProtocolABIFixtureTests.swift",
        "Tests/NucleicProtocolTests/ProtocolABIFixtureTests.swift",
    ): (
        (
            "        .deletingLastPathComponent() // HydrangeaProtocolTests\n",
            "        .deletingLastPathComponent() // NucleicProtocolTests\n",
            "test-target name in comment",
        ),
        (
            '            "Sources/HydrangeaProtocol/Sync/MessageEnvelope.swift")\n',
            '            "Sources/NucleicProtocol/Sync/MessageEnvelope.swift")\n',
            "renamed source path literal used by the fixture test",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaMeshTests/SyncTestSupport.swift",
        "Tests/NucleicCoreTests/SyncTestSupport.swift",
    ): (
        (
            "@testable import HydrangeaMesh\n@testable import HydrangeaCore\n",
            "@testable import NucleicCore\n",
            "one monorepo test module split across mesh and core targets",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaMeshTests/HydrangeaWireLoopbackTests.swift",
        "Tests/NucleicCoreTests/HydrangeaWireLoopbackTests.swift",
    ): (
        (
            "@testable import HydrangeaMesh\n@testable import HydrangeaCore\n",
            "@testable import NucleicCore\n",
            "one monorepo test module split across mesh and core targets",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/HydrangeaHostDelegate.swift",
        "Sources/NucleicCore/Node/HydrangeaHostDelegate.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaCore\nimport HydrangeaMesh\n",
            "import NucleicProtocol\n",
            "package protocol, core, and mesh imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/HydrangeaNodeClient.swift",
        "Sources/NucleicCore/Node/HydrangeaNodeClient.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaContinuity\n",
            "import NucleicProtocol\n",
            "package protocol and continuity imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/HydrangeaNodePairing.swift",
        "Sources/NucleicCore/Node/HydrangeaNodePairing.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\n",
            "import NucleicProtocol\n",
            "package protocol and mesh imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Server/HydrangeaServerBridgeAdapter.swift",
        "Sources/NucleicCore/Node/Server/HydrangeaServerBridgeAdapter.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaCore\nimport HydrangeaMesh\nimport HydrangeaTransfer\n",
            "import NucleicProtocol\n",
            "package protocol, core, and mesh imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Server/HydrangeaServerLifecycle.swift",
        "Sources/NucleicCore/Node/Server/HydrangeaServerLifecycle.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\nimport HydrangeaCore\nimport HydrangeaTransfer\nimport HydrangeaMirror\n",
            "import NucleicProtocol\n",
            "package protocol, mesh, core, and mirror imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Client/HydrangeaMirrorPolicy.swift",
        "Sources/NucleicCore/Node/Client/HydrangeaMirrorPolicy.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMirror\n",
            "import NucleicProtocol\n",
            "package protocol and mirror imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Server/HydrangeaMirrorServing.swift",
        "Sources/NucleicCore/Node/Server/HydrangeaMirrorServing.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaCore\nimport HydrangeaMirror\n",
            "import NucleicProtocol\n",
            "package protocol, core, and mirror imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Server/HydrangeaNodeTransferMirrorSource.swift",
        "Sources/NucleicCore/Node/Server/HydrangeaNodeTransferMirrorSource.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaTransfer\nimport HydrangeaMirror\n",
            "import NucleicProtocol\n",
            "package protocol, transfer, and mirror imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Lock/HydrangeaLockAuthority.swift",
        "Sources/NucleicCore/Node/Lock/HydrangeaLockAuthority.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaCore\nimport HydrangeaProtocol\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package core and protocol imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Lock/HydrangeaLockAuthorityWire.swift",
        "Sources/NucleicCore/Node/Lock/HydrangeaLockAuthorityWire.swift",
    ): (
        (
            "import Foundation\nimport HydrangeaCore\nimport HydrangeaProtocol\n",
            "import Foundation\nimport NucleicProtocol\n",
            "package core and protocol imports collapse to protocol inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Server/HydrangeaTransportManager.swift",
        "Sources/NucleicCore/Node/Server/HydrangeaTransportManager.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaTailnet\nimport HydrangeaMesh\n",
            "import NucleicProtocol\nimport NucleicTailnet\n",
            "package protocol, tailnet, and mesh imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeClientRaceTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodeClientRaceTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n@testable import NucleicCore\n",
            "package protocol, mesh, and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeCorrelationRaceTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodeCorrelationRaceTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n@testable import NucleicCore\n",
            "package protocol, mesh, and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeDTOCodingTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodeDTOCodingTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaCore\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n@testable import NucleicCore\n",
            "package protocol, core, and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeLockAuthorityRaceTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodeLockAuthorityRaceTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\nimport HydrangeaCore\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n@testable import NucleicCore\n",
            "package protocol, mesh, core, and node test imports collapse inside NucleicCore",
        ),
    ),
    **{
        (
            f"hydrangea/Tests/HydrangeaNodeTests/{filename}",
            f"Tests/NucleicHydrangeaTests/Node/{filename}",
        ): (
            (
                "import HydrangeaProtocol\n\n@testable import HydrangeaNode\n",
                "import NucleicProtocol\n\n@testable import NucleicCore\n",
                "package node test import collapses inside NucleicCore",
            ),
        )
        for filename in (
            "HydrangeaSessionFenceTests.swift",
            "HydrangeaRelayPresenceProbeTests.swift",
        )
    },
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaResuscitationLedgerTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaResuscitationLedgerTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaContinuity\n\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n\n@testable import NucleicCore\n",
            "package protocol, continuity, and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Resuscitation/HydrangeaSessionResuscitator.swift",
        "Sources/NucleicCore/Node/Resuscitation/HydrangeaSessionResuscitator.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaCore\nimport HydrangeaTransfer\n",
            "import NucleicProtocol\n",
            "package core (restore outcome) and transfer (destination ports) imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaSessionResuscitatorTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaSessionResuscitatorTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaContinuity\nimport HydrangeaTransfer\n"
            "@testable import HydrangeaCore\n\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n\n@testable import NucleicCore\n",
            "package protocol, continuity, transfer, core and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Sources/HydrangeaNode/Resuscitation/HydrangeaResuscitationLedger.swift",
        "Sources/NucleicCore/Node/Resuscitation/HydrangeaResuscitationLedger.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaContinuity\n",
            "import NucleicProtocol\n",
            "package continuity import (WireSessionSummary) collapses inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeLockAuthorityTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodeLockAuthorityTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\nimport HydrangeaCore\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n@testable import NucleicCore\n",
            "package protocol, mesh, core, and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeOutboundPairingRaceTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodeOutboundPairingRaceTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n@testable import NucleicCore\n",
            "package protocol, mesh, and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeHostScopeTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodeHostScopeTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n@testable import NucleicCore\n",
            "package protocol, mesh, and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodePairingTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodePairingTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n@testable import NucleicCore\n",
            "package protocol, mesh, and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodePairingViabilityTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodePairingViabilityTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\nimport HydrangeaProtocol\n"
            "@testable import HydrangeaMesh\n@testable import HydrangeaNode\n",
            "import Foundation\nimport Testing\nimport NucleicProtocol\n"
            "@testable import NucleicCore\n",
            "package protocol, mesh, and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaRendezvousRevocationTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaRendezvousRevocationTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\nimport HydrangeaProtocol\n"
            "import HydrangeaMesh\n",
            "import Foundation\nimport Testing\nimport NucleicProtocol\n",
            "package protocol and mesh imports collapse inside NucleicCore",
        ),
        (
            "@testable import HydrangeaNode\n",
            "@testable import NucleicCore\n",
            "package node test import collapses inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeProfileTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodeProfileTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaContinuity\n\n"
            "@testable import HydrangeaNode\n",
            "import NucleicProtocol\n\n@testable import NucleicCore\n",
            "package protocol, continuity, and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaDispatchSeamTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaDispatchSeamTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\nimport HydrangeaProtocol\n"
            "import HydrangeaMesh\nimport HydrangeaContinuity\n\n"
            "@testable import HydrangeaNode\n",
            "import Foundation\nimport Testing\nimport NucleicProtocol\n\n"
            "@testable import NucleicCore\n",
            "package protocol, mesh, continuity, and node test imports collapse inside NucleicCore",
        ),
    ),
    **{
        (
            f"hydrangea/Tests/HydrangeaNodeTests/{filename}",
            f"Tests/NucleicHydrangeaTests/Node/{filename}",
        ): (
            (
                "import Foundation\nimport Testing\nimport HydrangeaProtocol\n"
                "import HydrangeaMesh\nimport HydrangeaContinuity\n\n"
                "@testable import HydrangeaNode\n",
                "import Foundation\nimport Testing\nimport NucleicProtocol\n\n"
                "@testable import NucleicCore\n",
                "package protocol, mesh, continuity, and node test imports collapse inside "
                "NucleicCore",
            ),
        )
        for filename in (
            "HydrangeaIdentitySecretImportTests.swift",
            "HydrangeaPairedDeviceImportTests.swift",
            "HydrangeaPersistenceDualWriteTests.swift",
        )
    },
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaSessionAttributionTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaSessionAttributionTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\nimport HydrangeaProtocol\n"
            "import HydrangeaMesh\nimport HydrangeaContinuity\nimport HydrangeaTransfer\n\n"
            "@testable import HydrangeaNode\n",
            "import Foundation\nimport Testing\nimport NucleicProtocol\n\n"
            "@testable import NucleicCore\n",
            "package protocol, mesh, continuity, transfer, and node test imports collapse "
            "inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeReplicationProducerRaceTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodeReplicationProducerRaceTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\nimport HydrangeaCore\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n@testable import NucleicCore\n",
            "package protocol, mesh, core, and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaRebalanceTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaRebalanceTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\nimport HydrangeaProtocol\n"
            "import HydrangeaMesh\nimport HydrangeaTransfer\nimport HydrangeaContinuity\n\n"
            "@testable import HydrangeaNode\n",
            "import Foundation\nimport Testing\n\n@testable import NucleicCore\n",
            "package protocol, mesh, transfer, continuity, and node test imports collapse "
            "inside NucleicCore",
        ),
        (
            "throw HydrangeaTransfer.SessionTransferError.committedButUnconfirmed",
            "throw SessionTransferError.committedButUnconfirmed",
            "package test disambiguates transfer and mesh legacy error names",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeServerTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodeServerTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\nimport HydrangeaCore\n"
            "import HydrangeaTransfer\nimport HydrangeaMirror\n"
            "@testable import HydrangeaNode\n",
            "import NucleicProtocol\n@testable import NucleicCore\n",
            "package protocol, mesh, core, transfer, mirror, and node test imports collapse "
            "inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaPersistenceUpgradeRoundTripTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaPersistenceUpgradeRoundTripTests.swift",
    ): (
        (
            "import Foundation\nimport Testing\nimport HydrangeaProtocol\nimport HydrangeaMesh\nimport HydrangeaContinuity\n\n@testable import HydrangeaNode\n",
            "import Foundation\nimport Testing\nimport NucleicProtocol\n\n@testable import NucleicCore\n",
            "package protocol, mesh, continuity, and node test imports collapse inside NucleicCore",
        ),
    ),
    **{
        (
            f"hydrangea/Tests/HydrangeaNodeTests/{filename}",
            f"Tests/NucleicHydrangeaTests/Node/{filename}",
        ): (
            (
                "import Foundation\nimport Testing\nimport HydrangeaProtocol\nimport HydrangeaContinuity\n\n@testable import HydrangeaMesh\n@testable import HydrangeaNode\n",
                "import Foundation\nimport Testing\nimport NucleicProtocol\n\n@testable import NucleicCore\n",
                "package protocol, continuity, mesh, and node test imports collapse inside NucleicCore",
            ),
        )
        for filename in (
            "HydrangeaPersistenceGateSupport.swift",
            "HydrangeaPersistenceGateEnvelopeV1Tests.swift",
            "HydrangeaPersistenceGateRealMediaRoundTripTests.swift",
            "HydrangeaPersistenceGateSourceFailureTests.swift",
        )
    },
    **{
        (
            f"hydrangea/Tests/HydrangeaNodeTests/{filename}",
            f"Tests/NucleicHydrangeaTests/Node/{filename}",
        ): (
            (
                "import HydrangeaProtocol\nimport HydrangeaCore\n@testable import HydrangeaNode\n",
                "import NucleicProtocol\n@testable import NucleicCore\n",
                "package protocol, core, and node test imports collapse inside NucleicCore",
            ),
        )
        for filename in (
            "HydrangeaDurabilityEscrowSeamTests.swift",
            "HydrangeaDurabilityPolicyTests.swift",
            "HydrangeaNodeEvictionPassTests.swift",
        )
    },
    **{
        (
            f"hydrangea/Tests/HydrangeaNodeTests/{filename}",
            f"Tests/NucleicHydrangeaTests/Node/{filename}",
        ): (
            (
                "import HydrangeaProtocol\nimport HydrangeaMesh\nimport HydrangeaCore\n@testable import HydrangeaNode\n",
                "import NucleicProtocol\n@testable import NucleicCore\n",
                "package protocol, mesh, core, and node test imports collapse inside NucleicCore",
            ),
        )
        for filename in (
            "HydrangeaNodeRebuildTests.swift",
            "HydrangeaNodeStorageAdvertisementTests.swift",
        )
    },
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaManualReclamationPortTests.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaManualReclamationPortTests.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaCore\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n@testable import NucleicCore\n",
            "package protocol, core, and node test imports collapse inside NucleicCore",
        ),
    ),
    (
        "hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift",
        "Tests/NucleicHydrangeaTests/Node/HydrangeaNodeTestSupport.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaMesh\nimport HydrangeaCore\nimport HydrangeaTransfer\nimport HydrangeaContinuity\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n@testable import NucleicCore\n",
            "package protocol, mesh, core, and node test imports collapse inside NucleicCore",
        ),
    ),
    **{
        (
            f"hydrangea/Tests/HydrangeaNodeTests/Drills/{filename}",
            f"Tests/NucleicHydrangeaTests/Node/Drills/{filename}",
        ): (
            (
                "import HydrangeaProtocol\n\n@testable import HydrangeaNode\n",
                "import NucleicProtocol\n\n@testable import NucleicCore\n",
                "package node test import collapses inside NucleicCore",
            ),
        )
        for filename in (
            "HydrangeaDrillControllerTests.swift",
            "HydrangeaDrillScenarioLibraryTests.swift",
        )
    },
    (
        "hydrangea/Tests/HydrangeaNodeTests/Drills/HydrangeaDrillNodeRunner.swift",
        "Tests/NucleicHydrangeaTests/Node/Drills/HydrangeaDrillNodeRunner.swift",
    ): (
        (
            "import HydrangeaProtocol\nimport HydrangeaContinuity\n\n@testable import HydrangeaNode\n",
            "import NucleicProtocol\n\n@testable import NucleicCore\n",
            "package protocol, continuity, and node test imports collapse inside NucleicCore",
        ),
    ),
}

EXPECTED_GROUP_COUNTS = {
    "protocol sources": 78,
    "tailnet sources": 4,
    "protocol tests": 36,
    "core sources": 20,
    "core tests": 26,
    "continuity sources": 10,
    "continuity tests": 7,
    "mesh sources": 25,
    "mesh tests": 19,
    "mirror sources": 2,
    "mirror tests": 1,
    "node sources": 48,
    "node tests": 53,
    "transfer sources": 12,
    "transfer tests": 4,
    "projection sources": 5,
    "projection tests": 3,
    "projection store sources": 4,
    "projection store tests": 4,
}


def normalize_code_chunk(chunk: str, module_renames: dict[str, str]) -> str:
    if not module_renames:
        return chunk
    module_pattern = "|".join(map(re.escape, module_renames))
    import_re = re.compile(
        r"(?m)(^|(?<=\n))([ \t]*(?:(?:@testable|@_exported|@_implementationOnly)[ \t]+)?"
        r"import[ \t]+(?:(?:typealias|struct|class|enum|protocol|let|var|func)[ \t]+)?)"
        rf"({module_pattern})\b"
    )
    qualified_re = re.compile(rf"\b({module_pattern})\b(?=[ \t]*\.)")
    chunk = import_re.sub(
        lambda match: match.group(1)
        + match.group(2)
        + module_renames[match.group(3)],
        chunk,
    )
    return qualified_re.sub(
        lambda match: module_renames[match.group(1)], chunk
    )


def normalize_hydrangea_source(
    source: str, module_rename_pairs: tuple[tuple[str, str], ...]
) -> str:
    """Normalize module references while leaving comments and string literals untouched."""
    module_renames = dict(module_rename_pairs)
    output: list[str] = []
    code_start = 0
    index = 0
    block_comment_depth = 0

    def flush_code(end: int) -> None:
        nonlocal code_start
        output.append(normalize_code_chunk(source[code_start:end], module_renames))

    while index < len(source):
        if block_comment_depth:
            if source.startswith("/*", index):
                block_comment_depth += 1
                output.append("/*")
                index += 2
            elif source.startswith("*/", index):
                block_comment_depth -= 1
                output.append("*/")
                index += 2
                if not block_comment_depth:
                    code_start = index
            else:
                output.append(source[index])
                index += 1
            continue

        if source.startswith("//", index):
            flush_code(index)
            newline = source.find("\n", index)
            if newline == -1:
                output.append(source[index:])
                return "".join(output)
            output.append(source[index : newline + 1])
            index = newline + 1
            code_start = index
            continue

        if source.startswith("/*", index):
            flush_code(index)
            output.append("/*")
            index += 2
            block_comment_depth = 1
            continue

        # Swift strings may be ordinary, multiline, or raw (#"..."#, ##"""..."""##).
        hashes = 0
        while index + hashes < len(source) and source[index + hashes] == "#":
            hashes += 1
        quote_at = index + hashes
        if quote_at < len(source) and source[quote_at] == '"':
            flush_code(index)
            triple = source.startswith('"""', quote_at)
            opener_length = hashes + (3 if triple else 1)
            terminator = ('"""' if triple else '"') + ("#" * hashes)
            cursor = index + opener_length
            while cursor < len(source):
                if hashes == 0 and source[cursor] == "\\":
                    cursor = min(cursor + 2, len(source))
                    continue
                if source.startswith(terminator, cursor):
                    cursor += len(terminator)
                    break
                cursor += 1
            output.append(source[index:cursor])
            index = cursor
            code_start = index
            continue

        index += 1

    if not block_comment_depth:
        flush_code(len(source))
    return "".join(output)


def apply_pinned_differences(
    hydrangea_text: str,
    monorepo_text: str,
    hydrangea_path: str,
    monorepo_path: str,
) -> tuple[str, str, tuple[str, ...]]:
    """Mask exact structural differences, refusing to mask an unexpected line."""
    pinned = PINNED_FILE_DIFFERENCES.get((hydrangea_path, monorepo_path), ())
    errors: list[str] = []
    for index, (hydrangea_line, monorepo_line, reason) in enumerate(pinned, start=1):
        hydrangea_count = hydrangea_text.count(hydrangea_line)
        monorepo_count = monorepo_text.count(monorepo_line)
        if hydrangea_count != 1 or monorepo_count != 1:
            errors.append(
                f"pinned difference {index} ({reason}) did not match exactly once "
                f"(Hydrangea={hydrangea_count}, monorepo={monorepo_count})"
            )
            continue
        sentinel = f"/* hydrangea-convergence pinned difference {index}: {reason} */\n"
        hydrangea_text = hydrangea_text.replace(hydrangea_line, sentinel, 1)
        monorepo_text = monorepo_text.replace(monorepo_line, sentinel, 1)
    return hydrangea_text, monorepo_text, tuple(errors)


def files_under(root: Path) -> set[str]:
    if not root.is_dir():
        return set()
    return {
        path.relative_to(root).as_posix()
        for path in root.rglob("*")
        if path.is_file()
    }


def unified_diff(
    hydrangea_text: str,
    monorepo_text: str,
    hydrangea_path: str,
    monorepo_path: str,
) -> str:
    return "".join(
        difflib.unified_diff(
            monorepo_text.splitlines(keepends=True),
            hydrangea_text.splitlines(keepends=True),
            fromfile=monorepo_path,
            tofile=f"{hydrangea_path} (normalized)",
        )
    )


def validate_manifest() -> None:
    errors: list[str] = []
    for group in TREE_MAPPINGS:
        expected = EXPECTED_GROUP_COUNTS[group.label]
        if len(group.files) != expected:
            errors.append(
                f"{group.label}: manifest has {len(group.files)} files, expected {expected}"
            )
        if len(set(group.files)) != len(group.files):
            errors.append(f"{group.label}: duplicate relative file in manifest")
    if errors:
        raise ValueError("invalid convergence manifest:\n  " + "\n  ".join(errors))


def all_mappings() -> Iterable[
    tuple[str, str, str, tuple[tuple[str, str], ...]]
]:
    for group in TREE_MAPPINGS:
        for relative in group.files:
            yield (
                group.label,
                f"{group.hydrangea_root}/{relative}",
                f"{group.monorepo_root}/{relative}",
                group.module_renames,
            )
    yield from EXPLICIT_FILE_MAPPINGS


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Check §8.2 normalized convergence of shared Hydrangea source/test files."
    )
    parser.add_argument(
        "--root",
        type=Path,
        help="repository root (normally detected from this script's location)",
    )
    args = parser.parse_args()
    repo_root = (args.root or Path(__file__).resolve().parents[2]).resolve()

    try:
        validate_manifest()
    except ValueError as error:
        print(f"DRIFT manifest: {error}")
        return 2

    passed = 0
    drifted = 0
    missing = 0
    unmapped = 0

    for label, hydrangea_relative, monorepo_relative, module_renames in all_mappings():
        hydrangea_path = repo_root / hydrangea_relative
        monorepo_path = repo_root / monorepo_relative
        absent = [
            relative
            for relative, path in (
                (hydrangea_relative, hydrangea_path),
                (monorepo_relative, monorepo_path),
            )
            if not path.is_file()
        ]
        if absent:
            drifted += 1
            missing += 1
            print(
                f"DRIFT [{label}] {hydrangea_relative} <-> {monorepo_relative} "
                f"(missing: {', '.join(absent)})"
            )
            hydrangea_text = (
                normalize_hydrangea_source(
                    hydrangea_path.read_text(encoding="utf-8"), module_renames
                )
                if hydrangea_path.is_file()
                else ""
            )
            monorepo_text = (
                monorepo_path.read_text(encoding="utf-8")
                if monorepo_path.is_file()
                else ""
            )
            print(
                unified_diff(
                    hydrangea_text,
                    monorepo_text,
                    hydrangea_relative,
                    monorepo_relative,
                ),
                end="",
            )
            continue

        hydrangea_text, monorepo_text, pinned_errors = apply_pinned_differences(
            hydrangea_path.read_text(encoding="utf-8"),
            monorepo_path.read_text(encoding="utf-8"),
            hydrangea_relative,
            monorepo_relative,
        )
        normalized_hydrangea_text = normalize_hydrangea_source(
            hydrangea_text, module_renames
        )
        if normalized_hydrangea_text == monorepo_text and not pinned_errors:
            passed += 1
            pinned_note = (
                f" ({len(PINNED_FILE_DIFFERENCES.get((hydrangea_relative, monorepo_relative), ()))} "
                "pinned differences)"
                if (hydrangea_relative, monorepo_relative) in PINNED_FILE_DIFFERENCES
                else ""
            )
            print(
                f"PASS  [{label}] {hydrangea_relative} <-> {monorepo_relative}"
                f"{pinned_note}"
            )
        else:
            drifted += 1
            print(f"DRIFT [{label}] {hydrangea_relative} <-> {monorepo_relative}")
            for error in pinned_errors:
                print(f"  {error}")
            print(
                unified_diff(
                    normalized_hydrangea_text,
                    monorepo_text,
                    hydrangea_relative,
                    monorepo_relative,
                ),
                end="",
            )

    # Detect additions and unexpected files in either covered tree. This uses the explicit
    # allowlists above, never the other tree's runtime contents, so even a file added to both
    # copies fails until the manifest is deliberately extended.
    for group in TREE_MAPPINGS:
        expected = set(group.files)
        for side, root_relative, ignored, scan_excluded_subtrees in (
            (
                "Hydrangea",
                group.hydrangea_root,
                set(group.hydrangea_ignored),
                group.hydrangea_scan_excluded_subtrees,
            ),
            (
                "monorepo",
                group.monorepo_root,
                set(group.monorepo_ignored),
                group.monorepo_scan_excluded_subtrees,
            ),
        ):
            if side == "monorepo" and not group.scan_monorepo_root:
                continue
            root = repo_root / root_relative
            if not root.is_dir():
                # Mapped files already reported the missing tree; avoid duplicate noise.
                continue
            scanned = files_under(root)
            for subtree in scan_excluded_subtrees:
                prefix = subtree.rstrip("/") + "/"
                scanned = {
                    relative
                    for relative in scanned
                    if relative != subtree and not relative.startswith(prefix)
                }
            unexpected = scanned - expected - ignored
            for relative in sorted(unexpected):
                drifted += 1
                unmapped += 1
                actual_relative = f"{root_relative}/{relative}"
                other_root = (
                    group.monorepo_root if side == "Hydrangea" else group.hydrangea_root
                )
                expected_other = f"{other_root}/{relative}"
                print(
                    f"DRIFT [{group.label}] {actual_relative} "
                    f"(unmapped {side} file; expected counterpart {expected_other})"
                )
                actual_text = (repo_root / actual_relative).read_text(encoding="utf-8")
                if side == "Hydrangea":
                    print(
                        unified_diff(
                            normalize_hydrangea_source(
                                actual_text, group.module_renames
                            ),
                            "",
                            actual_relative,
                            expected_other,
                        ),
                        end="",
                    )
                else:
                    print(
                        unified_diff("", actual_text, expected_other, actual_relative),
                        end="",
                    )

    total = passed + drifted
    print(
        "SUMMARY "
        f"{passed} PASS, {drifted} DRIFT, {total} checked "
        f"({missing} missing, {unmapped} unmapped); "
        f"{len(DELIBERATE_EXCLUSIONS)} documented exclusions"
    )
    return 1 if drifted else 0


if __name__ == "__main__":
    sys.exit(main())
