import AudioOverview
import JobQueue
import LLMTranslation

/// Creates the services once and hands them to view models.
final class AppEnvironment {
    let settingsStore = SettingsStore()
    #if DEBUG
    /// Snapshot runs never read or write the user's stored keys.
    let apiKeyStore: any APIKeyStoring = DebugSnapshotRenderer.isRequested ? DebugAPIKeyStore() : APIKeyStore()
    #else
    let apiKeyStore: any APIKeyStoring = APIKeyStore()
    #endif
    let spellChecker = SystemSpellChecker()
    /// Finished LLM batches are kept two weeks, so a stopped or failed run
    /// started again does not pay for them twice.
    /// Waveforms made while transcribing, so timing mode opens at once.
    let waveformCache = WaveformCache(directory: WaveformCache.standardDirectory)
    private(set) lazy var jobQueue = JobQueue(
        llmReplyCache: LLMReplyCache(directory: LLMReplyCache.standardDirectory),
        waveformCache: waveformCache
    )
    private(set) lazy var waveformLoader = WaveformLoader(diskCache: waveformCache)
    /// Video frames and keyframes, read once per file.
    private(set) lazy var videoFramesLoader = VideoFramesLoader(diskCache: VideoFramesCache(directory: VideoFramesCache.standardDirectory))
    private(set) lazy var modelLibrary = ModelLibrary(settingsStore: settingsStore)
    let modelDownloader = URLSessionModelDownloader()
    private(set) lazy var activityViewModel = ActivityViewModel(queue: jobQueue)
}
