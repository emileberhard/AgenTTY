import Foundation

extension AgenTTYPairingSessionCompletionMetadata {
    var analyticsHostEnvironment: AgenTTYAnalyticsHostEnvironmentPayload? {
        platform.flatMap { AgenTTYAnalyticsHostPlatform(rawValue: $0.lowercased()) }.map {
            AgenTTYAnalyticsHostEnvironmentPayload(platform: $0, flags: hostEnvironmentFlags)
        }
    }
}

extension AgenTTYAnalyticsHostSetupFlowEvent {
    init(stage: AgenTTYAnalyticsHostSetupStage, flowID: String, draft: HostFormDraft, isEdit: Bool) {
        self.init(
            flow: AgenTTYAnalyticsHostSetupFlowInfoPayload(
                id: flowID,
                method: draft.setupMethod.analyticsMethod,
                stage: stage,
                isEdit: isEdit,
                usesTailscaleAddress: draft.isUsingSuggestedTailscaleAddress
            ),
            detectedUsername: AgenTTYAnalyticsDetectedUsernamePayload(
                username: draft.normalizedUsername.isEmpty ? nil : draft.normalizedUsername,
                source: draft.detectedUsernameSource,
                isSuspicious: draft.detectedUsernameSuspicious
            ),
            edits: draft.automaticHostEdited.map {
                AgenTTYAnalyticsHostSetupEditsPayload(
                    host: $0,
                    port: draft.automaticPortEdited,
                    username: draft.automaticUsernameEdited
                )
            },
            candidates: AgenTTYAnalyticsCandidateSummaryPayload(
                draft.pairingHostCandidates,
                selected: draft.selectedPairingCandidate
            ),
            hostEnvironment: draft.automaticHostEnvironment
        )
    }

    init(
        stage: AgenTTYAnalyticsHostSetupStage,
        flowID: String,
        completion: AgenTTYPairingSessionCompletionMetadata?,
        selectedCandidate: AgenTTYResolvedPairingHostCandidate?,
        usesTailscaleAddress: Bool
    ) {
        self.init(
            flow: AgenTTYAnalyticsHostSetupFlowInfoPayload(
                id: flowID,
                method: .automatic,
                stage: stage,
                isEdit: false,
                usesTailscaleAddress: usesTailscaleAddress
            ),
            detectedUsername: AgenTTYAnalyticsDetectedUsernamePayload(
                username: completion?.detectedUsername,
                source: completion?.detectedUsernameSource,
                isSuspicious: completion?.detectedUsernameSuspicious
            ),
            candidates: AgenTTYAnalyticsCandidateSummaryPayload(
                completion.map(AgenTTYPairingHostCandidateRanking.resolvedCandidates(from:)) ?? [],
                selected: selectedCandidate
            ),
            hostEnvironment: completion?.analyticsHostEnvironment
        )
    }

    func reportFailureToSentry(context: String) {
        var data: [String: String] = [
            "flow_id": flow.id ?? "none",
            "method": flow.method.rawValue,
            "stage": flow.stage.rawValue,
            "uses_tailscale_address": String(flow.usesTailscaleAddress),
            "error_category": error?.category.rawValue ?? "none",
            "host_platform": hostEnvironment?.platform.rawValue ?? "unknown",
            "selected_candidate_kind": candidates?.selected?.kind.rawValue ?? "none",
            "selected_candidate_source": candidates?.selected?.source.rawValue ?? "none",
            "selected_candidate_rank": candidates?.selected.map { String($0.rank) } ?? "none",
            "candidate_count": candidates?.count.map(String.init) ?? "none",
            "high_confidence_candidate_count": candidates?.highConfidenceCount.map(String.init) ?? "none",
            "all_low_confidence_candidates": candidates?.allLowConfidence.map(String.init) ?? "none",
        ]
        if let reachability {
            data["probe_attempt_count"] = String(reachability.attemptCount)
        }
        if let verification {
            data["verification_attempt_count"] = String(verification.attemptCount)
            data["verification_failure_stage"] = verification.failureStage?.rawValue ?? "none"
            data["verification_disconnect_category"] = verification.disconnectCategory?.rawValue ?? "none"
        }
        if let flags = hostEnvironment?.flags, !flags.isEmpty {
            data["host_environment_flags"] = flags.map(\.rawValue).joined(separator: ",")
        }

        AgenTTYSentryService.captureHandledError(
            message: error?.message ?? "Host setup failed.",
            context: context,
            data: data
        )
    }
}

extension AgenTTYAnalyticsVerificationPayload {
    init(attemptCount: Int, failure: AgenTTYSSHTerminationOutcome? = nil) {
        self.init(
            attemptCount: attemptCount,
            failureStage: failure?.failureStage?.analyticsValue,
            disconnectCategory: failure?.category.analyticsValue
        )
    }
}

private extension AgenTTYAnalyticsDetectedUsernamePayload {
    init?(username: String?, source: AgenTTYPairingDetectedUsernameSource?, isSuspicious: Bool?) {
        guard username != nil || source != nil || isSuspicious != nil else { return nil }
        self.init(value: username, source: source, suspicious: isSuspicious)
    }
}

private extension AgenTTYAnalyticsCandidateSummaryPayload {
    init?(
        _ candidates: [AgenTTYResolvedPairingHostCandidate],
        selected: AgenTTYResolvedPairingHostCandidate?
    ) {
        guard let selected = selected ?? candidates.first else { return nil }
        let index = candidates.firstIndex {
            $0.value.caseInsensitiveCompare(selected.value) == .orderedSame
        }
        let selectedPayload: AgenTTYAnalyticsSelectedCandidatePayload? = if let source = selected.source, let index {
            AgenTTYAnalyticsSelectedCandidatePayload(
                value: selected.value,
                kind: selected.kind,
                source: source,
                rank: index + 1
            )
        } else {
            nil
        }
        let highConfidenceCount = candidates.count {
            !AgenTTYPairingHostCandidateRanking.isLowConfidence(kind: $0.kind)
        }
        self.init(
            selected: selectedPayload,
            allValues: candidates.map(\.value),
            count: candidates.count,
            highConfidenceCount: highConfidenceCount,
            allLowConfidence: highConfidenceCount == 0
        )
    }
}
