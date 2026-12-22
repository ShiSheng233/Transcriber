import ArgumentParser
import Foundation
import LLMTranslation

/// Where the LLM step sends requests. The key comes from the environment
/// (LLM_API_KEY, else the matching provider's OPENROUTER_API_KEY or
/// OPENAI_API_KEY) so it never ends up in shell history.
struct LLMEndpointOptions: ParsableArguments {
    @Option(help: "OpenAI-compatible API base URL (OpenRouter, OpenAI, DeepSeek, Ollama, LM Studio, …).")
    var llmBaseURL: String = LLMProvider.openRouter.baseURL!.absoluteString

    func makeClient() throws -> ChatCompletionsClient {
        guard let url = URL(string: llmBaseURL), LLMProvider.isValidBaseURL(url) else {
            throw ValidationError("--llm-base-url must be a URL such as http://localhost:11434/v1")
        }
        let apiKey = LLMProvider.apiKey(for: url, environment: ProcessInfo.processInfo.environment)
        return ChatCompletionsClient(baseURL: url, apiKey: apiKey)
    }
}
