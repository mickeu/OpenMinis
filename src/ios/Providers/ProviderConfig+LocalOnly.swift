import Foundation

extension ProviderConfig {
    /// Returns the configuration safe to export without device-local providers.
    func withoutLocalOnly(_ rules: LocalOnlyProviders.Rules = LocalOnlyProviders.rules) -> ProviderConfig {
        guard !rules.isEmpty else { return self }
        var config = self
        let droppedEntries = Set(config.modelEntries.filter { !rules.keepsEntry(instanceID: $0.providerInstanceId) }
            .flatMap { [$0.id, $0.uuid] })
        func keepsEntry(_ id: String) -> Bool { !droppedEntries.contains(id) && rules.keepsEntry(compositeID: id) }
        func keeps(_ source: SessionModelSource) -> Bool {
            switch source {
            case .directEntry(let entryID, let composite): return keepsEntry(entryID) && composite.map(keepsEntry) != false
            case .group(let groupID, let resolved): return rules.keepsGroup(groupID) && keepsEntry(resolved)
            }
        }
        config.instances.removeAll { !rules.keepsInstance($0.id) }
        config.modelEntries.removeAll { !rules.keepsEntry(instanceID: $0.providerInstanceId) }
        config.modelGroups.removeAll { !rules.keepsGroup($0.id) }
        config.defaultPrimaryGroupId = rules.groupReference(config.defaultPrimaryGroupId)
        config.defaultSubGroupId = rules.groupReference(config.defaultSubGroupId)
        config.voiceInputGroupId = rules.groupReference(config.voiceInputGroupId)
        config.voiceOutputGroupId = rules.groupReference(config.voiceOutputGroupId)
        config.visionGroupId = rules.groupReference(config.visionGroupId)
        config.agentLoopGroupIds.removeAll { !rules.keepsGroup($0) }
        config.agentLoopModelEntryIds.removeAll { !keepsEntry($0) }
        config.sessionBindings = config.sessionBindings.filter { _, binding in
            keeps(binding.primarySource) && binding.subModelSource.map(keeps) != false
        }
        return config
    }
}
