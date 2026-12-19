#!/usr/bin/env python3
"""Validate native XCTest coverage, including Agent Studio and MLX orchestration."""
import argparse
import json
import subprocess

REQUIRED = {"ComputerChatToolTests", "ComputerChatVoiceTests", "ComputerSpeechTests", "ComputerActionsTests",
            "LFM3BackendTests", "TranslationContentGuardTests", "TranslationModelStoreTests", "TranslationRuntimeTests", "AudioSessionCoordinatorTests",
            "TranslationAudioTests", "LiveTranslationIntegrationTests", "SoftwareUpdaterTests",
            "TranslationOmniCatalogTests",
            "TranslationResourceAssessmentTests", "TranslationHostOperationGateTests",
            "TranslationDownloadReservationsTests",
            "GenerationPersistenceTests", "GenerationAudioCoordinationTests", "MusicPresentationStateTests",
            "GenerationArtifactTests", "ChatGenerationToolTests", "GenerationClientTests",
            "GenerationAttachmentTests", "VideoPresentationStateTests", "GenerationComputeLeaseTests",
            "VideoInputPreviewTests", "GenerationPlaybackTests",
            # Automatic speaker names (fork): fusion, naming around the upstream voice matcher, readers.
            "MeetingContextTests", "MeetingSpeakerFusionTests", "MeetingSpeakerNamingTests",
            "MeetingProviderParserTests", "MeetingEvidenceBuilderTests", "MeetingLocatorTests",
            "MeetingOCRDetectorTests", "MeetingNameInferenceTests",
            # Knowledge (fork): search in the user's own files from chats, libraries and Artifacts.
            "KnowledgeChunkerTests", "KnowledgeSearchMathTests", "KnowledgeStoreTests", "KnowledgeEngineTests",
            "ChatKnowledgeTests", "KnowledgeLibraryTests",
            "StudioBudgetTests", "StudioManagerTests", "StudioCalendarTests", "StudioCanvasTests", "StudioCrewTests", "StudioLibraryTests",
            "StudioMontageTests", "StudioNativeTests", "StudioRunnerTests", "StudioScheduleTests",
            "StudioTemplateEvidenceTests", "StudioWorkflowTests", "StudioJournalTests",
            "StudioEventTests", "StudioFileTests", "StudioToolCatalogTests",
            "PublicSourceToolTests", "PublicSourcesTests", "StudioDossierTests", "StudioTemplateTests",
            "StudioLearningTests", "StudioReceiptTests", "StudioDownloadTests", "StudioDiscoveryTests"}
# Omni-only Translate (2026-12-06): voice per speaker, the Hugging Face model list, no cut-off speech, no rehashing.
REQUIRED_CASES = {("LiveTranslationIntegrationTests", "testOlderCascadePreferencesBecomeOmniAndKeepTheRest"),
                  ("TranslationOmniCatalogTests", "testOnlyLFM3OmniBuildsWithASpeechCodecAreOffered"),
                  ("TranslationOmniCatalogTests", "testManifestHoldsEachPrecisionFolderWithTheHubDigestsAndNoScripts"),
                  ("TranslationModelStoreTests", "testVerifiedStampSkipsHashingUntilTheFileChanges"),
                  ("TranslationAudioTests", "testPlaybackQueueHoldsALongAnswerButNotAnEndlessOne"),
                  ("LFM3BackendTests", "testSpeakerVoiceReachesTheInstructionsAndTheSpeechRequest"),
                  ("StudioCrewTests", "testRealCrewKickoffWithLocalCallbackAndLongMultilineText"),
                  ("StudioJournalTests", "testInterruptedMigrationIsRepeatableAndPreservesOpenActions")}
# Real model inference is a separate explicit qualification job. Its absence must
# be reported, and it cannot stand in for the deterministic runtime lifecycle tests.
OPTIONAL_QUALIFICATION = {("TranslationRuntimeTests", "testExplicitLocalRuntimeIntegration")}


def verify(summary, tree, unrun=None):
    if summary.get("totalTestCount", 0) <= 0 or summary.get("failedTests") != 0:
        raise ValueError("Native tests did not execute successfully")
    found = set()
    executed_cases = set()

    def visit(node, suite=None):
        if node.get("nodeType") == "Test Suite":
            suite = node.get("name", "").split(".")[-1]
        if node.get("nodeType") == "Test Case":
            name = node.get("name", "").removesuffix("()")
            if node.get("result") == "Skipped" and (suite, name) in OPTIONAL_QUALIFICATION:
                if unrun is not None:
                    unrun.append(suite + "." + name)
                return
            if suite in REQUIRED:
                if node.get("result") != "Passed":
                    raise ValueError("Required test was skipped or did not pass: " + node.get("name", ""))
                found.add(suite)
                executed_cases.add((suite, name))
        for child in node.get("children", []):
            visit(child, suite)

    for node in tree.get("testNodes", []):
        visit(node)
    if REQUIRED - found:
        raise ValueError("Missing executed test classes: " + ", ".join(sorted(REQUIRED - found)))
    if REQUIRED_CASES - executed_cases:
        raise ValueError("Missing executed deterministic tests: " + ", ".join(
            suite + "." + name for suite, name in sorted(REQUIRED_CASES - executed_cases)))
    return sorted(found)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("result_bundle")
    args = parser.parse_args()
    def read(kind):
        return json.loads(subprocess.check_output(["xcrun", "xcresulttool", "get", "test-results", kind,
                                                  "--path", args.result_bundle], text=True))
    unrun = []
    print("Executed required classes: " + ", ".join(verify(read("summary"), read("tests"), unrun)))
    if unrun:
        print("Unrun optional model qualification (not a passing measurement): " + ", ".join(unrun))
