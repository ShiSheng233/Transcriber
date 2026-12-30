import Foundation
import LLMTranslation
import TranscriptionPipeline

/// Bound actual requests across all refiners without serializing their
/// previews or merging the caches and credentials of different providers.
struct QueuedChatClient: StructuredChatCompleting {
    let base: any StructuredChatCompleting
    let slots: PipelineSlots

    var cacheEndpoint: URL? { base.cacheEndpoint }

    func completeJSON(
        model: String, messages: [ChatMessage], schemaName: String,
        schema: [String: any Sendable], temperature: Double, onDelta: (String?) -> Void
    ) async throws -> Data {
        try await slots.run {
            try await base.completeJSON(
                model: model, messages: messages, schemaName: schemaName,
                schema: schema, temperature: temperature, onDelta: onDelta
            )
        }
    }
}
