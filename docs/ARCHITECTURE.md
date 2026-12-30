# Transcriber 架构设计

macOS 原生字幕生成工具。把 [Faster-Whisper-TransWithAI-ChickenRice](https://github.com/TransWithAI/Faster-Whisper-TransWithAI-ChickenRice) v1.10 的推理链路移植到 Apple Silicon。Whisper 使用 whisper.cpp（Metal 或 CPU）或 MLX，Qwen3-ASR 和 Cohere Transcribe 2 使用 MLX。ONNX Runtime 在 CPU 上运行 VAD。末端可用 OpenAI 兼容 API 润色或翻译。

## 1. 已确定的决策

| 项目 | 决定 |
| --- | --- |
| UI 框架 | AppKit（NSViewController / NSView），MVVM |
| 最低系统 | macOS 15 |
| 分发 | Developer ID 签名 + 公证，直接下载，Sparkle 更新，**不开沙盒** |
| 识别引擎 | Whisper 使用 whisper.cpp 或 MLX，共用 Swift 解码逻辑（见 §5.1）。Qwen3-ASR 和 Cohere Transcribe 2 使用 MLX Audio Swift。Qwen3-ASR 按 VAD 分组定时，Cohere 使用词级对齐，可关闭 VAD |
| VAD | TransWithAI ASMR VAD 原版 ONNX 模型，使用 ONNX Runtime 的 CPU 执行提供程序 |
| 链路 | 媒体解码、VAD、智能切块、语音拼接、时间戳映射、逐步 logits 处理、温度回退、分段、后处理全部在 Swift 中实现；后端只做张量计算 |
| 模型 | **App 不内置模型**。Makefile 将 ggml、MLX 权重和共享 ONNX 模型放在 `Models/`（已 gitignore），App 从用户指定的模型目录读取 |
| 目标硬件 | 高端 Mac 优先，**模型保持训练时的原精度：海南鸡 bf16、whisper-ja f16，默认不量化**；量化目标保留在 Makefile 中但不构建。whisper.cpp **默认关闭 flash attention**（见 §9 实测）。开发与性能基线机：**M5 Max / 64GB** |
| 移植策略 | 默认行为与原项目一致，可选改进项单独开关；用对拍集量化验证（见 §9） |
| LLM | OpenAI 兼容 API，支持润色海南鸡中文输出和翻译字幕 |
| 首版范围 | 批处理队列 + 进度 + 视频/音频与字幕对照预览 + 导出 |

> Xcode 工程已改为 AppKit、macOS 15、无沙盒（Phase 0 第 1 步）。

## 2. 代码清晰度约定（Code Clarity）

这些规则优先于个人习惯，Code Review 以此为准。

1. **名字说明意图和单位。** `SpeechSegment`、`startSample`、`durationSeconds`，不写 `seg`、`t`、`ms`。跨模块传递时间统一用 `AudioTime`（见 §4），不传裸 `Int` 毫秒或裸采样数。
2. **一个文件一个主类型，文件名 = 类型名。** 扩展按职责拆为 `Type+Purpose.swift`。
3. **没有魔法数字。** 原项目的每个参数都放进 `ChickenRiceDefaults`，注释写明出处（文件与行）。算法代码只读配置。
4. **算法写成纯函数。** VAD 分段、智能切块、时间轴修正、合并规则等不持有状态、不做 I/O，输入输出都是值类型，可直接单元测试。
5. **依赖从 `init` 注入。** 模块边界用协议；模块内部没有第二个实现时不为了抽象而抽象。
6. **分层单向依赖。** View → ViewModel → Service → Domain。下层不 import 上层；Domain 与 Service 不 import AppKit。
7. **并发规则显式。** ViewModel 是 `@MainActor`；重计算放在 actor 或 `nonisolated` 函数里；所有长任务支持 `Task` 取消并定期 `try Task.checkCancellation()`。
8. **错误类型化。** 每个模块定义自己的 `Error` enum；转成用户可读文字只在 ViewModel 做。
9. **注释解释“为什么”。** 尤其是为了与原项目一致而保留的怪异行为（例如 `max_initial_ts = 30`），必须注明原因。
10. **C 互操作集中封装。** 所有 `whisper_*` 调用、指针与回调只出现在 `WhisperCpp` 模块内部，对外只暴露 Swift 值类型。
11. **不强制解包、不用隐式全局状态。** 测试代码除外。

## 3. 分层总览

```
┌──────────────────────── App target (Transcriber) ────────────────────────┐
│ View        NSWindowController / NSViewController / NSView               │
│               只负责布局、把用户操作转发给 ViewModel、渲染 ViewModel 状态   │
│ ViewModel   @Observable @MainActor final class                           │
│               持有界面状态，暴露 intent 方法，调用 Service，不 import AppKit │
│ Composition AppEnvironment：创建并注入全部 Service                        │
└──────────────────────────────────────────────────────────────────────────┘
                 │ 只依赖协议
┌──────────────────────── TranscriberKit (Swift Package) ──────────────────┐
│ Service     Pipeline、Recognizer、VAD、ModelStore、JobQueue、LLM、Export  │
│ Domain      值类型：AudioTime、SpeechSpan、Subtitle、Job、各种 Settings     │
└──────────────────────────────────────────────────────────────────────────┘
```

### 3.1 MVVM 在 AppKit 中的落地

- **Model**：TranscriberKit 中的 Domain 值类型与 Service。
- **ViewModel**：`@Observable`（Observation 框架）。只暴露两类成员：
  - 只读状态：`private(set) var`
  - 用户意图：动词命名的方法，例如 `addFiles(_:)`、`startQueue()`、`cancel(jobID:)`
- **View**：通过一个小工具 `ObservationBinder` 订阅 ViewModel。它封装 `withObservationTracking`，状态变化时在主线程回调 `render()`。View 不直接修改 ViewModel 的状态。
- **导航**：由 `MainWindowController` 负责组装子 ViewController 并注入各自的 ViewModel，ViewModel 之间不互相持有。

```swift
// View 侧的标准形态
final class JobQueueViewController: NSViewController {
    private let viewModel: JobQueueViewModel
    private var binder: ObservationBinder?

    init(viewModel: JobQueueViewModel) { ... }

    override func viewDidLoad() {
        super.viewDidLoad()
        binder = ObservationBinder { [weak self] in self?.render() }
    }

    private func render() {
        tableView.reloadData()                     // 读 viewModel.rows
        startButton.isEnabled = viewModel.canStart
    }

    @objc private func startButtonClicked(_ sender: NSButton) {
        viewModel.startQueue()
    }
}
```

## 4. Domain（TranscriberCore）

只有值类型，全部 `Sendable`、`Equatable`，必要时 `Codable`。

| 类型 | 说明 |
| --- | --- |
| `AudioTime` | 以 16 kHz 采样数为内部单位，提供 `seconds`、`init(seconds:)`；避免毫秒/帧/采样混用 |
| `AudioBuffer` | 16 kHz 单声道 `[Float]` 加时长 |
| `SpeechSpan` | VAD 输出的语音区间（start/end: `AudioTime`） |
| `AudioChunk` | 智能切块结果：区间 + 在原音频中的偏移 |
| `SpeechTimeline` | 内层 VAD 拼接后的“紧凑时间 → 原始时间”映射（对应 faster-whisper `SpeechTimestampsMap`） |
| `TranscriptSegment` | 识别输出：区间、文本、avgLogProb、compressionRatio、noSpeechProb、temperature |
| `Subtitle` / `SubtitleTrack` | 最终字幕条目（带稳定 `id`，供 LLM 对齐）与整条轨道 |
| `TranscriptionTask` | `.translateToChinese`（海南鸡）或 `.transcribeJapanese` |
| `VADSettings`、`ChunkingSettings`、`DecodingSettings`、`MergeSettings` | 对应 `generation_config.json5` 的结构化配置 |
| `ChickenRiceDefaults` | 上述 Settings 的原项目默认值，逐项注明出处 |
| `Job` / `JobStatus` | 队列任务与状态机（见 §7）；`speechSpans` 存外层 VAD 的语音段（去掉 200 ms 留白），编辑器调时间吸附用 |
| `RecognitionConfidence` | 每行字幕的 avg_logprob、no_speech_prob、压缩比，以及 `isDoubtful`：最后一个温度仍没通过模型自己的回退检查（压缩比 > 阈值或 avg_logprob < 阈值），faster-whisper 照样保留了最好的那次。合并行取最不可信的值；手动改过文字的行清空。只用于标记和筛选，不改变流水线输出 |

## 5. Service 模块（TranscriberKit 内的 target）

每个模块对外只暴露一个入口协议和它需要的 Domain 类型。

| 模块 | 入口 | 职责 | 对应原项目 |
| --- | --- | --- | --- |
| `MediaDecoding` | `MediaDecoder`、`VideoFrameReader` | FFmpeg 解码并用 libswresample 转 16 kHz mono s16 → float（见 §5.5）；也可按块交出采样，给只做汇总的调用方。`VideoFrameReader` 只读容器（不解码画面，FFmpeg 只编了音频解码器）：第一个视频流（跳过封面图）每个包的 pts（没有则 dts）和关键帧标记，时间从文件 `start_time` 起算（播放器的零点），排序去重即帧时间，可变帧率无需特殊处理。用 FFmpeg 而不是 AVFoundation：Matroska 也能读，和音频同一个 demuxer；要读完整个文件（SSD 上一部电影几秒） | `decode_audio` |
| `AudioOverview` | `WaveformLoader`（actor）、`WaveformCache` | 编辑器的波形：每 10 ms 一个峰值与 RMS（vDSP 计算，每小时约 3 MB）。转写时用流水线已经解码好的音频顺手生成并写入磁盘缓存（`~/Library/Caches/<bundle>/Waveforms`，按规范路径、设备号、文件号、大小与修改时间索引，内存和磁盘共用同一版本，30 天未用删除），编辑器打开时先查内存、再查磁盘，都没有才边解码边汇总（不保留 PCM）；从响度找出比安静底噪高 12 dB 的声音段，供调时间吸附（是响度，不是语音模型）。`Spectrogram`：语谱图，每 20 ms 一列、32 ms Hann 窗 vDSP FFT，50 Hz–8 kHz 分成 128 个 mel 频带（与 Whisper 特征同一频率范围，低频的基频谐波和共振峰占大部分高度），每带一字节 dB（−100…0 dBFS，每小时约 23 MB）；只在第一次显示时计算（波形也缺时同一次解码一起算），可取消，写入同一磁盘缓存。`VideoFramesLoader`（actor）、`VideoFramesCache` 同样缓存视频帧时间与关键帧（`Caches/<bundle>/VideoFrames`，每小时 60 fps 约 2 MB），读取在 actor 外进行、随调用方取消；两个缓存共用 `MediaCacheFiles` 的命名与过期规则 | 新增 |
| `AudioFeatures` | `LogMelSpectrogram` | vDSP 实现 Whisper 前端：VAD 用的 HF `WhisperFeatureExtractor` 版本，以及识别用的 faster-whisper `FeatureExtractor` 版本（填充与归一化范围不同） | `WhisperFeatureExtractor`, `feature_extractor.py` |
| `SpeechDetection` | `VoiceActivityDetector` | ONNX Runtime 跑 ASMR VAD，`SpeechSegmenter` 实现带滞回的阈值分段 | `vad_manager.py` |
| `WhisperDecoding` | `WhisperBackend`（协议）、`WindowTranscriber` | 与后端无关的解码：prompt、no_speech、逐步 logits 处理、采样、温度回退、时间戳分段、seek 循环、分词器（见 §5.1–5.3） | CTranslate2 `whisper.cc` / `decoding.cc` + faster-whisper `transcribe.py` |
| `WhisperCpp` | 实现 `WhisperBackend` | whisper.cpp 低层 API：`set_mel` / `encode` / `decode`；多个 `whisper_state` 并行处理不同 chunk | — |
| `WhisperMLX` | 实现 `WhisperBackend` | mlx-swift 上的 Whisper 模型，原生 batch 维度：多个 chunk、best_of 的多条假设一次前向 | — |
| `TranscriptionPipeline` | `TranscriptionPipeline` | 编排：解码 → 外层 VAD → 智能切块 → 内层 VAD 拼接 → 识别 → 时间映射 → 后处理；用 `AsyncThrowingStream<PipelineEvent>` 报告进度 | `infer.py` |
| `SubtitlePostProcessing` | 纯函数集合 | `SegmentTimeline`、`SegmentMerger` | `enforce_segment_timeline`, `merge_segments` |
| `LLMTranslation` | `SubtitleRefiner` | 按场景并发润色、翻译，携带上下文和术语表，逐行预览，按 `id` 校验结果 | 新增 |
| `SubtitleExport` | `SubtitleRenderer` | SRT / VTT（修正为 `WEBVTT` 头）/ LRC / ASS / TXT | `SubWriter` |
| `ModelStore` | `ModelStore` | 模型目录管理、下载（断点续传、校验 SHA-256）、导入、删除 | `download_models.py` |
| `JobQueue` | `JobQueue`（actor） | 调度 Job，支持取消与重试，向外发布状态快照 | 批处理循环 |

### 5.1 识别：一份解码逻辑，两个后端

调研结论（faster-whisper v1.2.1、CTranslate2 v4.8.3、whisper.cpp v1.9.5 源码逐行对照）：whisper.cpp 的 `whisper_full` 即使调整全部参数，仍有 7 处行为无法与 faster-whisper 对齐（no_speech 的计算位置、带温度的时间戳概率规则、avg_logprob 的算法、224 步上限、接近音频末尾提前停止、分段与 seek 规则等）。因此**不用 `whisper_full`，在 Swift 里自己写解码循环**，后端只提供张量计算：

```swift
protocol WhisperBackend {
    var configuration: WhisperModelConfiguration { get }   // 层数、mel 数、词表、特殊 token
    /// 编码一批 30 s 窗口（每个 [melBands x 3000]）。
    func encode(_ windows: [LogMelFeatures]) async throws -> EncodedAudioBatch
    /// 每条序列追加若干 token，返回各序列最后一个位置的 logits；KV 缓存由后端管理，可回退到前缀。
    func decode(_ step: DecodeStep, audio: EncodedAudioBatch) async throws -> [[Float]]
}
```

```
WhisperDecoding/
├─ Tokenization/   WhisperTokenizer（HF tokenizer.json，字节级解码，特殊 token），NonSpeechTokens（faster-whisper 的抑制列表）
├─ Logits/         LogitsProcessor 协议；RepetitionPenalty、SuppressTokens、SuppressBlank、TimestampRules（CTranslate2 版本）
├─ Sampling/       GreedySampler、TemperatureSampler（全词表）
├─ DecodingTask    一个窗口：SOT 处的 no_speech、prompt、最多 224 步、best_of
├─ FallbackDecoder generate_with_fallback：温度序列、压缩比（zlib 格式）、avg_logprob、无语音判定
├─ SegmentSplitter _split_segments_by_timestamps
├─ WindowSeeker    seek 循环（30 s 窗口、末尾短窗口、无语音跳过）
└─ SpeechTimeline  内层 VAD 拼接后的时间映射（SpeechTimestampsMap）
```

**后端对比：**

| | whisper.cpp（`WhisperCpp`） | MLX（`WhisperMLX`） |
| --- | --- | --- |
| 模型格式 | ggml f16 | MLX safetensors f16（mlx-whisper `convert.py` 的 `hf_to_pt` 路径） |
| 并行方式 | 多个 `whisper_state` 共享权重，各自解码一个 chunk | batch 维度：N 个 chunk（以及 best_of 的 5 条假设）一次前向，权重读一次服务 N 条序列 |
| 解码阶段瓶颈 | 内存带宽，并发 state 只能部分缓解 | 内存带宽，batch 直接摊薄，理论上更适合高端 Mac |
| 成熟度 | 高 | Swift 侧需自己移植模型，或评估 mlx-audio-swift 的 `MLXAudioSTT` Whisper（需读源码确认能否加载本地微调模型、返回段级时间戳、支持 batch） |

### 5.2 以 CTranslate2 为准，以 mlx-whisper 为结构参考

mlx-whisper 是 OpenAI `whisper/decoding.py`、`transcribe.py` 的近乎逐行移植（约 3300 行 Python），`LogitFilter`（输入 logits 与已生成 token，输出修改后的 logits）的抽象很干净，Swift 的 `LogitsProcessor` 照它的结构写。但原项目跑的是 CTranslate2，**行为以 CTranslate2 为准**，与 OpenAI/mlx-whisper 的已知差异：

| 行为 | CTranslate2 / faster-whisper（目标） | OpenAI / mlx-whisper |
| --- | --- | --- |
| 重复惩罚 | 1.1，作用于本次生成的 token（含时间戳 token，不含 prompt），对原始 logits，每个 id 只惩罚一次 | 无 |
| 每步处理顺序 | 惩罚 → 抑制列表 → 首步抑制（220、EOT）→ 时间戳规则 → 屏蔽 → log_softmax → 采样 | 相同思路，无惩罚 |
| 时间戳概率规则 | 用未除以温度的 logits；首步、时间戳成对之后不检查 | 同样用原始 logits |
| `max_initial_timestamp=30` | 索引 1500，相当于不限制 | 同 |
| 抑制列表 | `non_speech_tokens` + transcribe/translate/sot/sot_prev/sot_lm/no_speech；语言 token 不抑制 | 同一来源 |
| no_speech_prob | SOT 位置的原始 logits softmax | 同 |
| 分数与 avg_logprob | 未除温度的 log 概率，含 EOT 求和；`avg = sum / (len + 1)`，len 不含 EOT | `sum / len`，选择假设时用长度惩罚 |
| best_of | 温度 > 0 时 5 条全词表采样，取归一化分数最高者 | 同思路 |
| 最大长度 | 224 步 | 224 |
| 回退失败时 | 在压缩比合格的结果中取 avg_logprob 最高者 | 取最后一次 |

**解码缓存。** 两个 Whisper 后端在同一窗口内复用提示词的 KV 前缀、首步 logits 和无语音概率，采样与温度回退只重写后缀。时间戳检查后若掩码未变，复用其 log-softmax。每次生成 token 和温度回退都检查取消。MLX 在写入解码器 KV 缓存时缩放 K，Q 仍在每步缩放，保持精确 softmax 和固定四槽形状。只拷贝本步实际请求的 logits 行。

### 5.3 两个后端的 Phase 0 风险

- **whisper.cpp：** 低层 `whisper_decode_with_state` 只用 seq 0；best_of 的 5 条假设需要回退 KV 缓存逐条跑。若开销太大，考虑多 state。
- **MLX：** mlx-whisper 的 `transcribe()` 主循环逐段串行；跨 chunk batch 要我们自己写（`WindowSeeker` 本来就要自己写）。M5 的 GPU Neural Accelerator 已被 MLX 支持，需实测。

### 5.4 推理设备与语音检测

设置 › General › Engine 可选 whisper.cpp（默认 Metal，也能选 CPU）或 MLX。CLI 使用 `transcribe --cpu` 或 `transcribe --backend mlx`。两种 whisper.cpp 模式共用 ggml 权重。Cohere Transcribe 2 的识别语言可在设置 › Models 单独选择，默认跟随 `model.json`，已入队任务保留入队时的语言。

启用 VAD 的模型共用 `vad/whisper-vad-asmr.onnx`，升级旧模型目录时运行 `make vad-model`。每个 30 秒窗口输入 80 × 3000 的 log-mel，输出 1500 个 logits，取 sigmoid 后每帧对应 20 ms。

### 5.5 媒体解码

**全部格式都用 FFmpeg**（不再优先 AVFoundation）：原项目通过 PyAV 用 FFmpeg 解码，用 libswresample 默认参数转成 16 kHz mono s16。用同一套库可以得到逐样本相同的结果（PCM 已验证完全一致；AAC 只有末尾填充的裁剪不同，FFmpeg 9 会裁掉，PyAV 自带的 FFmpeg 7.1 不裁）。FFmpeg 9.0.2 以 LGPL 配置自行构建（`make ffmpeg-xcframeworks`），只含 file 协议、常用 demuxer 和音频 decoder，动态 framework 随 App 分发；关于窗口附 LGPL 声明与源码获取方式。

音频解码选定第一条音轨后，把其余流标记为丢弃，让支持的 demuxer 跳过非目标包的读取或处理。重采样复用 s16 和 Float 缓冲，用 Accelerate 批量转换样本。

**时间戳空洞**（参照 WhisperJAV v1.9.4 实测）：有些文件的 AAC 包声称几秒时长、实际只有 64 ms 声音，原版把帧首尾相接，空洞之后的字幕全部提前（WhisperJAV 在一部 2 小时的片子上测到末尾偏 10 s，40 部里有 4 部）。默认按时间戳解码，等价于 FFmpeg 的 `aresample=async=1`：前后帧时间差超过 0.1 s（swresample 的 `min_hard_comp`）时补静音或裁掉重叠，小于它不动，所以没有空洞的文件逐样本不变（对拍 fixture 与 6 个 MOV/AAC 实测一致）。每处跳变写进活动日志。音轨晚于文件起点（画面）开始时，开头同样补静音（作用同 `first_pts=0`）：长度为音频流 `start_time` 减文件 `start_time`（播放器的零点），不设 0.1 s 阈值；不直接用首帧时间戳，因为编解码器延迟会让它偏后（WMA 偏 92 ms），只有首帧比流起点晚超过 0.1 s 时才按首帧算。开头静音与空洞补齐共用每次解码 5 分钟的静音上限（无单段 30 s 限制，分块送出），超过时解码报错。`--join-frames`（CLI）恢复原版行为。

## 6. 模型

### 6.1 由我们转换并托管的模型

| 产物 | 来源 | 转换方式 | 状态 |
| --- | --- | --- | --- |
| 海南鸡 v0.2 ggml **bf16** | `chickenrice0721/whisper-large-v2-translate-zh-v0.2-st`（HF safetensors，bf16） | `convert_whisper_to_ggml.py --weight-type bf16`（无损） | ✅ |
| whisper-ja-1.5B ggml f16 | `efwkjn/whisper-ja-1.5B`（f32/f16 混合，128 mel） | 同上，`--weight-type f16` | ✅ |
| 海南鸡 MLX bf16 / whisper-ja MLX f16 | 同上两个 HF 仓库 | mlx-whisper 的 `convert()`（经 `convert_whisper_to_mlx.py`，保留原精度） | ✅ |
| ASMR VAD ONNX | `TransWithAI/Whisper-Vad-EncDec-ASMR-onnx` | `make vad-model` 下载并校验原版模型 | ✅ |

- 用自己写的转换器而不是 whisper.cpp 的 `convert-h5-to-ggml.py`：后者依赖 PyTorch，处理不了 bf16 的 `.numpy()`，会把小张量先压到 f16 再转回 f32，而且遇到不与词嵌入绑定的 `proj_out` 会静默丢弃。我们的转换器只依赖 NumPy，并且对未绑定的 `proj_out` 报错（海南鸡单独存了 `proj_out`，已验证与词嵌入完全相同）。
- 都从 HF safetensors 版转换，不从 `-ct2` 版：CT2 是单向格式，权重相同。
- 默认不量化；`make whisper-models-q8_0` 保留但不构建。
- 每个模型旁附带自己的 `tokenizer.json`（Swift 解码器从中读取特殊 token 与词表）。

转换由 Makefile 驱动（`make whisper-models`、`make vad-model`），所有上游版本钉死到提交哈希。产物进 `Models/`（gitignore），下载与缓存在 `.build-tools/`（`make clean-tools` 一次清空）。

### 6.2 模型目录结构

```
<用户选择的目录>/
├─ chickenrice-v0.2/
│   ├─ model.json          模型配置（来自仓库 ModelConfigurations/）
│   ├─ ggml.bin            whisper.cpp 权重
│   ├─ tokenizer.json
│   ├─ mlx/                mlx-whisper 权重（可选）
│   └─ SHA256SUMS
├─ whisper-ja-1.5b/        同上
└─ vad/
    └─ whisper-vad-asmr.onnx
```

### 6.3 模型配置（model.json）

**App 里不写死任何模型。** 每个模型文件夹带一个 `model.json`，`ModelCatalog` 扫描模型目录列出所有模型；用户在设置里**选模型而不是选 task**——Whisper 的 task token（translate/transcribe）、语言、解码参数、VAD/分块/合并参数、LLM 步骤是润色还是翻译，都由配置决定。配置里没写的项取原 ChickenRice 管线的值（`ChickenRiceDefaults`）。格式见 `ModelConfigurations/README.md`。

新增模型 = 在 `ModelConfigurations/` 加一个 JSON + Makefile 加转换规则，不改 Swift 代码（除非它需要管线里还没有的能力）。模型在主窗口工具栏里选（作用于之后添加的文件），不在设置里。

### 6.4 无时间戳模型：anime-whisper（参照 WhisperJAV ChronosJAV）

`litagin/anime-whisper`（kotoba-whisper-v2.0 微调，2 层解码器，128 mel，float32 发布，我们转 f16）训练数据没有时间戳 token，所以照 WhisperJAV 的 ChronosJAV 管线（balanced 档）走另一条路，全部由 `model.json` 开启：

- **解码**：提示词末尾加 `<|notimestamps|>`，时间戳 token 全部屏蔽；贪心、无温度回退、不按 no_speech 跳过、repetition_penalty 1.0；可选 `no_repeat_ngram_size`（HF 语义，默认 0）。
- **切分（`vad_groups`）**：ASMR VAD（阈值 0.30、最长 4 s、两端各补 50 ms）的语音段，间隔 < 250 ms 的合并成组，组长不超过 2.5 s；每组单独解码（前面补 200 ms 静音），一组 = 一条字幕，时间直接用 VAD 的。不做合并。
- **清理**：删只有省略号的行、把重复 ≥3 次的 2–20 字片段压成一次（与 Python `re.sub` 一致），可选补句号。
- **分词器**：模型只带 slow tokenizer 文件，借用 kotoba-whisper-v2.0 的 `tokenizer.json`，Makefile 先校验 51866 个 token 的 id 完全一致。
- **许可**：模型 MIT，但训练数据集条款禁止商用基于它训练的模型——商业发行前要处理。

未照搬：WhisperJAV 的场景切分（只为限制内存与对齐器）、按 CPS 调整起点。非语言行过滤见 §6.5（可选，所有模型通用）。

Qwen3-ASR 也使用这条 VAD 分组路径。`make qwen-asr-models` 下载
`jaykwok/Qwen3-ASR-1.7B-JA-Anime-Galgame` 固定版本的 BF16 推理文件。
`files.qwen3_asr` 指向模型目录，App 和 CLI 通过 MLX Audio Swift 逐组转写。
每组文本按 VAD 分组的起止时间对齐，日文原文可接现有的 LLM 翻译步骤。
MLX Swift 0.33.1（内嵌 MLX 0.32.5）包含 [MLX #4622](https://github.com/ml-explore/mlx/pull/4622)，
修复标量索引的 `Gather` 将空形状或步幅元数据传给 Metal `setBytes` 时触发的 API Validation 断言。

`make cohere-transcribe-models` 下载 [Cohere Transcribe 2.0 BF16](https://huggingface.co/mlx-community/cohere-transcribe-2.0-bf16)。App 和 CLI 默认自动识别语言，使用 `clean` 模式。短语音自动检测语言容易出错，已知语种时可在 `model.json` 指定 `language`，例如 `ja` 或 `zh`。

Cohere 默认关闭 ASMR VAD，无需 ONNX 文件，直接处理完整音频。每窗最长 35 秒，在最后 5 秒内寻找低能量切点。在设置 › Models › Cohere Transcribe 2 勾选 **Use ASMR VAD**，或在 CLI 使用 `transcribe --vad`，可先检测语音并分组。新设置适用于新加入或切换到 Cohere 的任务。两种模式都用 CTC 和边界头对齐原文，按句末标点、停顿（默认 250 ms，相邻片段之间没有空格或标点时至少 500 ms）和时长（默认 6 秒）断句，用首尾词定时。对齐失败时保留原文，改用该组或该窗口的起止时间，并记录提示。

### 6.5 可选的字幕过滤（参照 WhisperJAV 的 sanitizer）

设置 › Output › Cleanup 与 Text and Timing 共十个开关，默认全关（= 原版输出），CLI 对应 `--drop-loops` `--drop-nonverbal` `--drop-hallucinations` `--drop-fillers` `--merge-repeats` `--drop-implausible-speed` `--normalize-text` `--shorten-stretched` `--repair-loops` `--fix-timing`。顺序：声音行 → 文本规范化、拉长音缩短、循环行修复 → 只有填充词的行 → 幻觉短语 → 合并重复行 → 时长异常行 → 时间修正：

| 开关 | 规则 | 出处 |
| --- | --- | --- |
| 丢弃重复循环 | 窗口结果在所有温度下压缩比仍超阈值时丢弃。faster-whisper 在全部失败时仍保留最好的那次（`below_cr_threshold_results or all_results`），重复循环就是这样进字幕的。WhisperJAV 另按 avg_logprob < −1 删行，未采用：在对拍样本上它删掉了海南鸡一句原版也输出的正确台词（翻译模型的 log 概率天然偏低） | CHANGELOG v1.9.2 |
| 丢弃声音行 | 只有 ♪、省略号、≤6 字的喘息类假名（あんっはふ…）或括号描述（[喘ぎ声]）的行。与原版不同：关键词只在括号描述或整行时生效（否则会删掉含“喘”的中文句子），另把 ♡♥ 当标点、加入常见中文语气词 | `segment_filters.py` |
| 丢弃幻觉短语 | Whisper 从训练数据里的视频结尾和字幕署名学来、在静音处编出的行。比较前做 NFKC、小写，去掉空格与标点。署名类（ご視聴ありがとうございました、チャンネル登録…、字幕制作…、字幕由…提供、请不吝点赞订阅…、明镜与点点栏目、Amara.org）整行由这些短语组成就删；客套类（ありがとうございました、お疲れ様でした、谢谢观看）常是真台词，只在有额外证据时删：前后各空 ≥ 2 s 且位于音频首尾 60 s 内，或者模型自己判断这个窗口 no_speech_prob > 0.5。avg_logprob 不作证据（原因同上） | `HallucinationPhraseFilter` |
| 文本规范化 | 半角片假名转全角、全角英数转半角、「・・・」「...」「。。。」→「…」、日中文旁的 `!?~` → `！？〜`、两个日中文字符之间的空格删掉。不做整体 NFKC（会把 ～ 变成 ~、… 变成 ...） | `JapaneseTextNormalizer` |
| 缩短拉长音 | 同一字符 ≥ 4 次留 2 次；ー、っ、〜 连续留 1 个；！？… ≥ 3 次留 2 次；2–6 字的片段 ≥ 3 次留 2 次（与 anime-whisper 配置里压成 1 次的旧规则不同，保留语气） | `StretchedSoundShortener` |
| 修复循环行 | 按行判断：≥ 12 字的行里，某个 1–10 字的单元连续重复覆盖一半以上，截到两份再接「…」；不同字符少于长度的 30% 时截到前 10 字。只改这一行，不再连整个窗口一起删 | `LineLoopRepair` |
| 删除只有填充词的行 | 整行都由 えーと、あの、うーん、まあ… 组成才删；「うん」「はい」不算 | `FillerLineFilter` |
| 合并重复行 | 连续 ≥3 条文本相同、间隔 < 600 ms 的合成一条 | `subtitle_sanitizer.py` |
| 丢弃时长异常行 | 先删没有任何字母数字的行，再删 > 30 字/秒、或 ≤4 字且 < 1 字/秒的行 | `subtitle_sanitizer.py` |

| 时间修正 | 不足 5/6 s 的行往后面的空隙里延长（不越过下一行开头）、超过 7 s 截到 7 s、与下一行间隔 < 300 ms 时收成两帧（83 ms），避免闪烁（Netflix 日文字幕规范） | `SubtitleTimingFixer` |

注意：“丢弃时长异常行”会删掉拉得很长的短回应（如 2.5 s 的「うん」）。

## 7. Job 状态机

```
queued → loadingModel → decodingAudio → detectingSpeech → transcribing(progress)
       → [refining(progress)] → exporting → completed
任意阶段 → failed(message) | cancelled
```

`JobStatus` 是 enum，ViewModel 把它映射为行标题、进度与按钮可用性。

**活动日志**：`JobQueue.logs()` 先重放历史再推送新条目（模型载入的引擎/权重/大小/耗时、音频时长、VAD 语音段、每个 chunk、合并、速度、LLM 批次、写出的文件、失败）。管线进度按顺序处理完才继续，日志不会乱序。App 侧边栏底部是状态栏（正在进行的步骤和进度、队列位置、日志按钮；空闲时只显示列表和横幅没有显示的最后一步警告或错误，否则留空），Window ▸ Activity（⌥⌘L）显示完整日志：顶部是正在进行的步骤和进度，下面按文件分组列出条目；工具栏可切换范围（All / Steps / Issues）、搜索、复制和清空。滚到底部时跟随新条目，向上翻看时停住，用 Latest 按钮回到最新。

**识别和翻译独立调度。** 默认一次识别一份媒体。Settings › General › Performance 中打开 **Transcribe two files at once** 后，两份使用同一个 Whisper 模型和同一引擎配置的文件可共用加载的模型。需要 Chunks at once 至少为 2、当前文件音频解码完成、下一个文件预读成功，且没有编辑器在等待重新转写。两个文件共享一个先进先出的分块额度，MLX 最多使用 4 个槽。不会在忙着处理两份文件时预读第三份。不同模型、单分块、预读失败或超过预算时保持逐文件处理。双文件需要额外的音频和 VAD 内存。编辑器重新转写与队列共用识别门，退出时取消任务并等待模型释放。

**语言模型。** 已就绪的字幕可以先于仍在转写的媒体进入空闲的翻译通道。整文件翻译一次一个文件，编辑器请求与批量任务共享 4 个请求额度。新入队和重试的文件绑定当次配置，未指定新配置的运行中追加不会沿用旧服务。单项翻译或重试不会启动先前暂停的其他文件。显式 Start 使用当前设置启动整个队列。打开过的字幕优先用未保存的编辑快照，编辑器已空时不发送磁盘内容。移除文件或退出会取消相应编辑请求。

**恢复和导出。** Stop 后，如果文件版本、模型与识别参数未变，已经识别完、还在等待或执行语言模型步骤的文件可复用内存中的原始字幕和语音段。显式重转写会使这份结果失效。导出前整体预留所有格式的路径，后台串行写入。已经交给写入线程的事务会完成或回滚，不能中途取消。

**读盘和预读。** 文件夹导入在后台按目录建一次索引。FFmpeg 提前解码下一份媒体，只保留一个等待槽。已知时长不超过 30 分钟时保留内存中的 Float 音频。更长或时长未知时用系统临时目录内的匿名文件保存 16 kHz 单声道 Int16，最多 8 小时且不超过可用空间的一半。取用时按原比例还原到完整的 Float 数组。输入文件版本不符、预读失败或超限时走普通解码。Stop 会取消预读。

对外置盘按挂载源安排大范围媒体扫描，可辨认的同一 disk 的不同分区共用一个名额。无法判定内部卷时也按此规则排队。重新识别选区优先于普通读取、预览分析和预读，并可中断低优先级预读。调用方取消后可先返回，工作线程退出才交还名额。该限制只覆盖本应用调度的 FFmpeg 读任务，不限制系统播放器。空间分析等到时间轴完成且稳定才运行。

关闭主窗口会保留任务和未保存的编辑。点击 Dock 图标或选择 Window › Show Main Window 可重新打开，退出应用时才会提示保存；有文件正在处理时退出还会再确认一次。关闭主窗口会暂停播放。活动窗口默认显示全部条目。

**检查器**（右侧面板，View › Toggle Inspector ⌥⌘I，`JobInspectorViewController`）：所选文件的详情和写出的文件（同一屏上别处已显示的不再重复：文件名、状态和进度见侧边栏，模型与工具栏相同时不列），主按钮是当前该做的下一步（Start / Cancel / Try Again / Save / Show in Finder，由 `JobInspectorContent` 从任务推出），下面是对所选行的重新识别、重翻和校对，发的是菜单的同一个 action。没选文件时显示整个队列。

**失败与重试**：预览上方的横幅（`JobIssueBanner`）显示失败原因或被跳过的 LLM 步骤。失败或取消的任务可用 Try Again 重跑（`JobQueueViewModel.retry`）；字幕已生成但写文件失败时改为 Save Again，不重复识别。移除有未保存编辑的文件会先询问。导出和重新转写（Transcribe Again）不覆盖磁盘上已有的字幕，也不占用其他任务预留的路径；遇到同名文件时，所有输出格式统一使用带编号的名字（如“名字 (2)”）。编辑器的 Save Subtitles 仍写回正在编辑的字幕文件；保存 WebVTT 时保留文件头、注释、样式、区域和保留下来的字幕条目的标识与设置。

**编辑器命令**：Retranscribe Selected Lines（⌥⌘R）重新识别选中行覆盖的时间段（前后各多解码 1 s 作上下文，保留中点落在该段内的新字幕并裁到段内），替换这些行；这个文件走过 LLM 且 LLM 开着时，新行再送去翻译。Retranslate Selected Lines（⇧⌘R）与 Proofread Selected Lines（⇧⌘P）见 §10 Phase 3。队列里右键 › Recognition Model 给等待中的文件换模型；已结束的文件变为 Transcribe Again With，换模型重新识别（有未保存的编辑时不可用）。

选段重新转写只保留所选音频和两侧上下文。较靠后的片段优先用 FFmpeg 按音频时间戳定位，从片段前 2 s 开始让解码器和重采样器进入稳定状态。定位失败、附近有时间戳断点或使用 `joinFrames` 时从头顺序解码，读到片段结束即可。

**编辑器（参照 Aegisub）**：编辑面板自上而下是操作栏、编辑框、网格；调时间模式下波形取代视频画面显示在上半区（播放器继续放声音，可以只看波形调时间）。操作栏默认收起，从窗口工具栏右上角的 Editing Tools 按钮（View › Show Editing Tools ⌥⌘E）打开，和播放器开关一样全局记住。操作栏的按钮与菜单项发同一个 action，由 `MainWindowController.isCommandEnabled` 统一判断可用；分组：行（插入、删除、拆分▾、合并▾、交换）、时间（设起点/终点到播放头、平移到播放头、连续▾、Shift Times…、Adjust Timing…）、播放（Play Line、播放▾）、选择（Select Lines…、查找替换、Check Consistency…）。查找替换（⌘F，`FindReplaceBar`）是编辑框与网格之间的一条栏，不用 sheet，找到的行始终可见、可直接编辑，右侧两个开关：调时间模式、原文列。焦点在网格上时（不论是否开调时间模式，只要有媒体）Space 播放/暂停，Q/E/D/W/S 同波形上的播放键，发的是菜单的同一个 action（`SubtitleEditorMenu.playbackKeyAction`）；网格关掉了按字母跳行（type select），↑↓ 仍是表格自己的换行，Return 编辑所选行的文字，Delete 删除所选行；编辑框和时间字段里照常打字。
- **识别置信度**：没通过 Whisper 自身检查的行在网格里行号标橙，悬停显示 avg log prob、no speech、压缩比；Select Lines 可按它筛选，再批量重新识别或重翻。
- **调时间模式**（View › Timing Mode ⌥⌘A，默认关，全局记住）：关着时不显示波形也不读取。开着时上半区显示波形而不是视频（即使播放器被隐藏也照样载入声音）：拖活动行两端调时间（⇧ 带动相接的邻行，⌥ 关吸附；吸附到 6 pt 内的邻行边、播放头、语音边界：转写过的文件用识别时存下的 VAD 语音段，字幕文件用波形响度），拖行中间平移所选行，松手才写入、一步撤销；拖动时网格与时间字段实时跟随。单击定位，点行号条选行；⌥/⌘ 滚动或捏合缩放（10–2000 pt/s），播放时整页翻。焦点在波形上时 Space 播放/暂停，Q/E/D/W 播放起点前/后、终点前/后 500 ms，S 播放选区（网格有焦点时同样可用），↑↓ 换行，←→ 移播放头 0.1 s（⇧ 1 s）。播放头用 display link 每帧刷新。读不出波形时显示原因（文件不在了，或读不出声音）和 Try Again 按钮，重新载入（`WaveformViewModel.retry()`；`WaveformLoader` 只缓存读成功的波形，所以会重新解码），比如外接硬盘重新接上之后。
- **语谱图**（View › Show Spectrogram ⌥⌘S，默认关，全局记住；参照 Aegisub 的频谱模式）：调时间模式里用语谱图代替波形峰值，行、选区、播放头、语音段照常画在上面；算好之前先显示峰值。配色是 magma（感知均匀），深色模式由暗到亮，浅色模式反过来由浅到深，最安静的部分渐隐成背景；显示范围 −100…−20 dB（Audacity 默认）。`SpectrogramRenderer` 两级缓存：每 512 列一张固定的 tile（任何缩放都复用），再按当前可见范围合成一张屏幕像素大小的图，只有播放头动时直接复用。
- **Adjust Timing**（⇧⌘I，`TimingPostProcessing`）：lead-in 200 / lead-out 300 ms（只延伸到邻行，不制造重叠）→ 吸附到语音边界（起点 100、终点 150 ms 内；转写过的文件直接可用，字幕文件需先开调时间模式分析响度）→ 间隔 < 300 ms 的相邻行延长前一行接上 → 吸附到关键帧（顺序同 Aegisub `DialogTimingProcessor::Process`，关键帧最后）：起点在关键帧前 200 / 后 150 ms 内移到关键帧，终点在“关键帧前一帧”前 200 / 后 250 ms 内移到该帧末尾（Aegisub `default_config.json` 的默认值，单位 ms；最后一帧也算关键帧），相接的两行跨过关键帧后仍相接。
- **视频帧**（`VideoFrames`，规则照 Aegisub `agi::vfr`）：行显示在起点及之后、终点之前的帧上；起点对应“起点及之后的第一帧”，终点不含。帧边界取两帧中点（`TimeAtFrame` START/END），落在 10 ms 网格上（没有网格点时退到 1 ms）：ASS/LRC 写厘秒、SRT/VTT 写毫秒且都截断，所以写出后仍落在同一帧。视频或波形显示时才在后台读帧（`VideoFramesViewModel`，同 Aegisub 只在开着视频时有关键帧）；读不到时 Adjust Timing 的关键帧选项变灰并注明原因（没打开视频、没有视频、正在读、读失败）。调时间模式下关键帧画成细紫线（关键帧与前一帧的中点），拖边时也吸附到它。
- **逐帧与关键帧跳转**（Subtitle › Playback，⌥⌘←/→ 逐帧，⇧⌥⌘←/→ 上一个/下一个关键帧）：按 `VideoFrames` 的真实帧时间走，可变帧率同样准确；暂停后定位。帧时间取最近的采样（恰好一半时向上）；播放头记为该时间，实际 seek 到其后不足半个采样处，避免落在前一帧。播放中的播放头向下取整。模式栏右侧显示当前帧号（从 0 起，同 Aegisub；关键帧另注）。
- **Align Times to Video Frames**（Subtitle › Timing）：把所选行（未选则全部）的起止移到帧边界、所在帧不变，一步撤销；再对齐一次不变。不在导出时自动对齐：导出在 `JobQueue` 里转写结束时进行，每个任务要多读一遍整个文件，而且写出的文件会和编辑器里的时间不一致。
- **Shift Times**（⌘I）：按时间或帧（fps 可选），提前/推后，选中行 / 全部 / 活动行之后，两端 / 只起点 / 只终点。
- **Select Lines**（⌘L）：CPS 超限、过短、过长、重叠、文本匹配（可正则）、空文本，可要求全部或任一条件，结果替换 / 加入 / 交集 / 减去当前选择；不进撤销栈。
- **Check Consistency**（⇧⌘C，操作栏选择组也有按钮，`TermVariants`）：列出全文里同一个名字或术语的不同写法及各自次数，每组选要保留的写法、勾选要统一的组，Unify 一次替换所有行，作为一个可撤销步骤。不查字典，只认能确定的差别：全角半角、大小写、平假名与片假名、小写假名、长音“～/〜”与“ー”、中点。文本先按文字种类切成段（片假名、平假名、汉字、拉丁字母数字、其他），只按整段匹配，名字不会在更长的词里被误认。候选是至少 3 个字的片假名或拉丁段、且出现两种以上写法；平假名段只作为这些候选的写法计数。术语表两侧的词不限长度，出现一种不同写法就列出，默认保留术语表的写法；其余默认保留最常见的写法（同样多时优先全角片假名或普通拉丁字母）。
- **拼写检查**（Subtitle › Check Spelling… ⌘;，`SubtitleEditorViewModel+Spelling`）：从活动行起绕全文一圈，逐个显示拼错的词（所在行、上下文、建议），Replace / Replace All（各一个可撤销步骤）、Ignore、Ignore All（到退出为止）、Add to Dictionary（写进用户的系统词典），网格与播放器跟到该行。编辑框边打边标（Check Spelling While Typing，默认开，全局记住；编辑框右键菜单里的同名项是同一个开关），标记也来自同一个检查器，与 Check Spelling 一致。检查走 `SpellChecking` 协议，ViewModel 不碰 AppKit；应用里是 `SystemSpellChecker`（`NSSpellChecker`，全应用一个 spell document，两处的忽略互通）。语言按任务推断（`SpellingLanguage`）：转写取模型语言，ChickenRice 为中文，走过 LLM 翻译的取 Settings › LLM 的目标语言（名称或代码都认），字幕文件未翻译时不知道。macOS 没有中文、日文词典，这时（以及语言未知时）按每个词自己的语言检查，只会标出中日文行里拼错的拉丁字母词；系统自带的边打边查会跳过中日文行里的拉丁词，所以编辑框的标记换成了这个检查器的结果。网格不标拼写问题：每次刷新都要对所有行查一遍，代价不值。
- **原文**（View › Show Original Text ⌥⌘O）：文件走过 LLM 时，按时间找回 LLM 之前的原文（时间相同的行，否则中点落在行内的原文行），网格的 Text 单元格里原文以灰色小字显示在现文上方（行高 40），编辑框的文本框上方也多一行只读原文。
- **网格刷新**：行数或原文行高变化时完整重载表格，包括切换到没有字幕的任务。同行数、同行高的内容修改只刷新有变化的行。重载后按 ViewModel 的选择恢复高亮，旧布局请求已不存在的行时返回空单元格。
- 其他：在播放头处拆分（⇧⌘D，文本在光标处或按时间比例切开）、合并保留首行文本（⇧⌘J）、交换两行文本、按开始时间排序；播放菜单 ⇧⌘↩ 播放选区、⌥⌘↩ 播放下一行、⌥⌘1/⌃⌘1 播放起点前/后、⌥⌘2/⌃⌘2 播放终点前/后。

**快捷键一览**（Settings › Shortcuts）：只读，不提供自定义。菜单部分每次打开该页时遍历 `NSApp.mainMenu` 现读（`MenuShortcutCollector`，每个菜单和子菜单一节，跳过分隔线、隐藏项和重复项），不另维护一张会漂移的表；不在菜单里的波形按键（Space、Q/E/D/W、S、↑↓、←→、拖动与滚动的修饰键）由 `WaveformView.keyboardShortcuts` 列出，紧挨处理这些键的代码；其中的播放键也是网格的键，由 `SubtitleEditorMenu.playbackKeyShortcuts` 列出（另成一节），和 `playbackKeyAction` 放在一起。`KeyCapFormatter` 把 keyEquivalent + 修饰键（原始位值，不依赖 AppKit）按 ⌃⌥⇧⌘ 顺序转成键帽符号，菜单按钮的 tooltip 也用它；`KeyCapView` 自绘键帽。顶部搜索框按命令名过滤（`ShortcutsViewModel`）。

**退出**：退出前取消当前任务并释放模型——ggml 的 Metal 设备在进程退出时断言所有缓冲已释放，否则直接 abort。

## 8. App target 结构

```
Transcriber/
├─ App/            AppDelegate, AppEnvironment（依赖组装）, main.swift
├─ Shared/         ObservationBinder, 通用 NSView 组件
├─ Features/
│   ├─ JobQueue/       JobQueueViewController, JobQueueViewModel, JobRowView
│   ├─ JobDetail/      JobDetailViewController, JobDetailViewModel（播放器 + 字幕列表同步高亮）, VideoFramesViewModel（视频帧与关键帧）
│   ├─ JobInspector/   JobInspectorViewController, JobInspectorContent（右侧检查器：详情与下一步操作）
│   ├─ Activity/       ActivityWindowController, ActivityViewModel（活动日志窗口与侧边栏状态栏）
│   ├─ SubtitleEditor/ 编辑面板：操作栏、编辑框、网格、菜单定义、Shift Times / Adjust Timing / Select Lines / 查找替换 / 拼写检查
│   ├─ Waveform/       WaveformView, WaveformViewModel（调时间模式的波形）, SpectrogramRenderer, SpectrogramColormap（语谱图）
│   ├─ Settings/       SettingsWindowController, SettingsViewModel（模式、语言、导出格式、VAD/解码高级参数）, ShortcutsViewModel（快捷键一览）
│   ├─ ModelLibrary/   ModelLibraryViewController, ModelLibraryViewModel（模型目录、下载进度、磁盘占用）
│   └─ LLMSettings/    LLMSettingsViewController, LLMSettingsViewModel（OpenRouter Key 存 Keychain、模型选择、术语表）
└─ Resources/
```

ViewModel 的单元测试放在 `TranscriberTests`，用假的 Service 实现驱动，不启动 UI。

## 9. 对拍集（Parity Suite）

不同推理引擎、不同精度的数值不同，识别文本不会逐字一致，所以分两层验证：

- **确定性部分逐项精确比对（单元测试，已在用）**。`make parity-fixtures` 从原项目生成期望输出。目前覆盖 mel（误差 < 1e-4）、VAD 分段（28 例，完全一致）、VAD 概率（误差 < 0.01）、智能切块（40 例，完全一致）、时间轴修正与合并（60 例，完全一致）、字幕写出（逐字节一致）、媒体解码（PCM 逐样本一致）。
- **识别结果用统计指标：** 与基准逐条匹配（按时间重叠 IoU），计算字符错误率（CER）、BLEU、起止时间平均偏移、漏条/多条数。`transcriber-cli parity` 一条命令出报告，指标退化视为回归。

两个基准：

- **基准 A（原版）：** `make baseline-a` 在本机用原 Python 项目（固定提交、官方 CT2 模型、CPU float32）跑 `ParityMedia/` 下的文件。`make ours` 跑我们的管线，`make parity-report` 输出对比。
- **基准 B（MLX 原型）：** mlx-whisper + 原项目的 VAD + 切块与合并代码 + RepetitionPenalty。用于确认换引擎后质量不掉，并在 Python 中先调通逻辑。

### 9.1 已有实测（64 s 日语 TTS 样本，M5 Max）

“噪声底”是原版自己在两种合法配置（float32 与 int8）之间的差异，低于它的差异不视为移植问题。

| 配置 | 任务 | CER | BLEU | 条数（原版/我们） | Δ起始 / Δ结束 | 速度 |
| --- | --- | --- | --- | --- | --- | --- |
| 原版 float32 对 原版 int8（噪声底） | translate | 7.4% | 91.9 | 10/11 | 4 / 355 ms | — |
| whisper.cpp f16 + flash attention | translate | 22.8% | 75.3 | 10/13 | 273 / 430 ms | 14.1× |
| whisper.cpp f16，无 flash | translate | 11.8% | 87.0 | 10/10 | 2 / 46 ms | 10.8× |
| whisper.cpp f32，无 flash | translate | 9.6% | 88.8 | 10/10 | 2 / 62 ms | 7.8× |
| **whisper.cpp bf16，无 flash（默认）** | translate | **8.1%** | **90.1** | **10/10** | **2 / 162 ms** | **10.3×** |
| **whisper.cpp f16，无 flash（默认）** | transcribe | **0.0%** | **100** | **6/6** | **0 / 0 ms** | **30.8×** |
| **MLX bf16** | translate | **6.6%** | **91.4** | **10/10** | **12 / 346 ms** | — |
| **MLX f16** | transcribe | **0.0%** | **100** | **6/6** | **0 / 0 ms** | — |

结论：Metal flash attention 用 f16 累加，改变了海南鸡的时间戳 token，导致分段不同，所以默认关闭；海南鸡用训练时的 bf16 最接近原版，f32 并不更好。whisper-ja 与原版完全一致，说明 VAD、切块、拼接、时间映射、解码规则、合并整条链路逻辑正确。

### 9.2 速度与并行（5.4 分钟样本，13 个 chunk，M5 Max / 64GB）

chunk 之间相互独立，并行处理不影响结果；温度回退的随机采样按 chunk 固定种子，结果在并发数和多次运行之间完全一致（原版的 CTranslate2 不固定种子，静音段的幻觉每次运行都可能不同）。

| 后端 | 并发 | translate | transcribe | 峰值内存 |
| --- | --- | --- | --- | --- |
| whisper.cpp | 1 | 27.4× | 33.0× | 3.9 GB |
| whisper.cpp | **4（默认）** | **42.8×** | **52.8×** | 5.0 GB |
| whisper.cpp | 8 | 32.8× | 51.4× | 6.6 GB |
| MLX | 1 | 19.4× | 36.2× | 3.4 GB |
| MLX | 4 | 23.0× | 40.6× | 3.4 GB |

上表的 MLX 数据早于跨块合批。whisper.cpp 保持 4 路默认值，Metal flash attention 仍然关闭，以免改变时间戳。

### 9.3 whisper-ja 合批与 KV 缓存复测

2026-12-30，M5 Max / 64 GB，macOS 27.3，Xcode 27.3，Release CLI，mlx-swift 0.33.1，whisper.cpp v1.9.5 Metal。两端均使用原始 f16。每个进程按短、长、短、长顺序处理文件，交换后端顺序复测一次。表格取各进程首次短样本预热之后的实时倍数中位数，时间包含解码、VAD、识别和后处理。进程峰值由 `/usr/bin/time -l` 的 peak memory footprint 取得。

| 后端，4 路分块 | 64.4 秒，3 块 | 322 秒，13 块 | 进程峰值 |
|---|---:|---:|---:|
| whisper.cpp | 33.0× | 39.2× | 6.44 GB |
| MLX | 39.3× | 47.6× | 6.92 GB |

两端在同一输入上写出的 SRT 逐字节一致。长样本只是现有语音合成夹具重复五遍，不能代替自然长片、低内存设备或外置硬盘的测试。这里测的是单文件内部合批，双文件另用队列测试检查重叠、独立输出、取消和共享并发上限。

同一台机器上的补充对照，每个组合连续处理 64.4 秒样本四次，首遍预热，后三次取中位数。

| 模型与分块数 | whisper.cpp Metal | MLX | 两个后端的 SRT |
|---|---:|---:|---|
| whisper-ja，1 路 | 24.2× | 23.7× | 一致 |
| anime-whisper，4 路 | 26.6× | 49.7× | 一致 |
| ChickenRice，4 路 | 16.0× | 9.5× | 均为 10 条，文字有差异 |

单路 whisper-ja 的进程峰值为 4.49 GB 和 6.08 GB。MLX 的解码帧固定使用四槽，降低分块并发数并不会按比例缩小 KV 缓存。各模型执行不同任务，表格仅用于同行比较。

单窗口对照（`transcriber-cli decode-window` 对 `capture_faster_whisper_windows.py`）：avg_logprob −0.5850 对 −0.5849，前 7 个 token（含 1.44 s 初始时间戳）完全相同。

## 10. 路线图

### Phase 0：去风险

1. ✅ 工程调整：AppKit 生命周期、macOS 15、arm64、无沙盒、Swift 6；本地 Swift Package `TranscriberKit` 与 `transcriber-cli`。
2. 自行构建 whisper.cpp v1.9.5（Metal 和 CPU）、FFmpeg 9.0.2。
3. 转换 ggml（海南鸡 bf16、whisper-ja f16）、MLX（同精度），下载 ASMR VAD ONNX，支持断点续传并校验 SHA-256。
4. ✅ 确定性模块逐项对原项目验证：`AudioFeatures`（两种前端）、`SpeechDetection`、`ChunkPlanner`、`SubtitlePostProcessing`、`SubtitleExport`、`MediaDecoding`。
5. ✅ 基准 A 工具链（`make baseline-a` / `ours` / `parity-report`）；**等待真实测试媒体**放入 `ParityMedia/`。
6. 基准 B：mlx-whisper Python 原型（模型已就绪并冒烟通过）。
7. ✅ `WhisperDecoding`：分词器、CTranslate2 逐步 logits 处理、采样、回退、分段、seek、VAD 时间映射；whisper.cpp 后端；`TranscriptionPipeline` 端到端可用（`transcriber-cli transcribe`）。
8. ✅ `WhisperMLX` 后端：mlx-audio-swift 的层都是 internal，无法接入我们的解码循环，因此自己移植 mlx-whisper 的 `whisper.py`（权重命名一致）。跨 chunk batch 解码已完成（`DecoderSlotBatch` + `BatchingCoordinator`：并发会话的单步解码在 2 ms 内凑齐后合成一次前向，固定 4 行以保证结果不随并发变化）。设置 › General › Engine 选 MLX 即启用。
9. ✅ 性能：whisper.cpp 4 路并行 chunk 为默认（§9.2）。MLX 合批与 KV 缓存后的 whisper-ja 实测见 §9.3。

### Phase 1：完整链路（CLI 可用）

✅ 已提前完成主体（Phase 0 第 7 步）。剩余：真实媒体对拍全量通过、chunk 并行、进度事件改为 `AsyncThrowingStream`。

### Phase 2：AppKit 应用

JobQueue、JobDetail 预览、Settings（含后端和 Cohere 语言选择）、ModelLibrary（下载与导入）、拖放、通知、Sparkle。

### Phase 2：AppKit 应用（主体完成）

✅ 文件队列（拖放、Open With、进度、取消/移除/在 Finder 中显示）、预览（播放器 + 字幕列表同步高亮、点击跳转；可隐藏播放器，此时不加载媒体）、设置（General / Output / Models / LLM，按 HIG：切换无淡入淡出、只动画高度、记住上次的面板、工具栏不放设置按钮）、状态栏与活动日志、工具栏选模型。待做：中文本地化、Sparkle、通知。

### Phase 3：LLM（主体完成）

✅ `LLMTranslation` 模块与接入：

- **模式由模型配置的 `llm_mode` 决定**：polish（海南鸡中文）→ 润色；translate（whisper-ja / anime-whisper 日文）→ 翻译到目标语言（默认简体中文），可选双语（译文在上、原文在下）。
- **双语字幕在导出时合成**：任务里的字幕只存译文，原文存在 `linesBeforeLanguageModel`（打开校对时是改正后的日文），`Job.writesOriginalLines` 记录这次翻译是否要双语。写文件（完成时和编辑后保存）时按时间找回每行原文（`SubtitleSources`），由 `SubtitleRenderer.render(_:as:originals:)` 按格式排版：SRT/VTT/TXT 是同一条里的第二行；ASS 用较小的灰色 `Original` 样式（`\N{\rOriginal}`）；LRC 用同一时间戳再写一行（歌词播放器会一起显示，原文里的换行变成空格）。没有原文或原文与译文相同的行不重复。这样编辑器不会把原文当成译文的一部分，改时间、拆分合并后原文也能跟上。polish 模式不出双语。CLI：`transcribe --llm-bilingual`、`translate --bilingual`。
- **OpenAI 兼容 API**。MacPaw/OpenAI 构建聊天请求，URLSession 处理 SSE、普通 JSON、模型列表、HTTP 状态码和 OpenRouter 参数。服务拒绝结构化输出时依次尝试 `json_schema`、`json_object` 和纯提示词，记住成功的模式。各服务的 key 分别存入 Keychain。
- **OpenRouter 专属**：`response_format` 严格 JSON Schema（`{lines: [{id, text}]}`）+ `provider.require_parameters`；模型列表实时拉取（只列支持 structured output 的模型，排除 `:batch`），不在代码里写死模型名；429/5xx 退避重试，401/402 给出明确提示。API key 存 Keychain。
- **逐行对齐**。每批 20 行，前后各带 8 行上下文。流式预览和最终解析共用思考标签过滤，未闭合的草稿不会进入字幕或新缓存。遇到空回复、SSE 或 JSON 损坏、缺行、空白或照抄带假名日文的未译行时，默认最多补救两次。已接受的行作为上下文，只重发待补的行。整批结束再更新进度，最终结果覆盖预览，仍缺的行保留原文。
- **上下文带已写好的结果**：同一场景里批次按顺序发，上下文行除了原文还带 `output`（这一遍里模型已经为它写的校对、润色或译文），后面的批次与前面保持一致。不同场景并行，彼此看不到对方的结果。
- **时间只读**：每行和每条上下文带 `start`/`end`（`分:秒.十分之一`），让模型看得出停顿、语速和位置（判断空白处编出来的话尤其需要）。回复格式里没有时间字段（严格模式下多写字段会被拒，宽松模式下被忽略），代码只替换每行的文本；模型若把时间写进文本开头而原文没有，会被去掉。所以 LLM 永远不会改动时间轴。
- **缓存键**：模型 + 系统提示 + 本批的行与上下文（文本和时间）。不含滚动摘要和上下文的 `output`——它们取决于前面批次的回复，放进键里重跑就永远命中不了。时间在键里：改过时间的行（以及把它当上下文的批次）会重新请求。
- **术语表**：每行 `源 = 译`，写进系统提示。
- **失败不丢结果**：LLM 步骤出错时仍写出机器字幕，任务标记完成并附警告。
- CLI：`transcriber-cli llm-models`、`transcribe --llm-model <id>`（key 读 `OPENROUTER_API_KEY`）。

- **场景与滚动摘要**（参照 WhisperJAV / PySubtrans）：相邻两行间隔达到 120 s 切成新场景，超过 5 批的场景也会切开。场景之间最多并行 4 个。翻译的场景数不足时继续拆分批次最多的场景，直到用满请求槽位或每个场景只剩一批。场景内的批次按顺序发送，后续批次带上 `scene_so_far` 和最近 5 条批次摘要，用于保持名字、关系和语气一致。
- **续跑**：完整回复按“模型 + 指令 + 本批行与上下文”（不含摘要）的 SHA-256 存进 `~/Library/Caches/dev.shisheng.Transcriber/LLMReplies`，保留 14 天；任务停止、部分失败或重跑时已完成的批次直接复用，活动日志会写复用了几批。
- **校对与去幻觉**（设置 › LLM › Correction，默认关，CLI `--llm-proofread` `--llm-remove-hallucinations`）：
  - Fix recognition mistakes：translate 模式的模型（日文输出）在**同一个翻译请求**里顺带校对：回复的每行除 `text`（译文）外多一个 `source`，即改掉听错的词（同音错字、破碎的词、前后不一致的名字）后的日文，保留原话的措辞、语气和语气词，译文按改正后的日文翻。改正后的日文替换任务的原文（`linesBeforeLanguageModel`），编辑器原文、双语字幕和之后的单句重翻都用它。原来单独一遍校对会让请求数和费用翻倍，翻译提示词本来就要求“按最可能说的内容翻译”，所以合并。polish 模式不校对。
  - Remove invented lines：LLM（翻译或润色）的回复里每行多一个 `drop`，标为 true 的行（视频结尾、频道推广、字幕署名、循环、与上下文无关的文本）从结果里删掉，活动日志逐条列出；拿不准时保留。不另花一遍。
  - 识别时没通过 Whisper 自身检查的行在请求里带 `"doubtful": true`，提示模型重点检查。只在为 true 时发送，其他请求与缓存键不变。
- **单句重翻**：字幕编辑器选中若干行 › Retranslate Selected Lines（⇧⌘R）。每行按时间找回 LLM 之前的原文（新加或改过时间的行用当前文本），前后行作为上下文，不复用缓存；结果作为一个可撤销步骤写回，没回答的行保持不变并提示。
- **单句校对**：字幕编辑器选中若干行 › Proofread Selected Lines（⇧⌘P），只改识别听错的词（同音错字、破碎的词、前后不一致的名字），不翻译、不润色，保留措辞、语气和语气词；术语表只给日文一侧，作为这些名字的正确写法。用 `SubtitleRefiner.Job.proofreadJapanese`（只服务这条命令；整份翻译仍在翻译请求里顺带校对），不复用缓存。`ProofreadingPlan` 决定改哪里：翻译过的文件把整份 `linesBeforeLanguageModel` 发去（上下文也是日文），按时间找到选中行的原文并改正，译文不动（要跟着改就再 Retranslate）；原文改动直接写进任务，不进编辑器撤销栈，写双语字幕时任务变为未保存；新加或改过时间的行没有原文，跳过并提示。没走过 LLM 的 translate 模式文件（行本身就是日文）直接改这些行，作为一个可撤销步骤。只对 translate 模式的转写任务开放，polish 模式（中文输出）和字幕文件不可用。

待做：用真实 API key 做端到端试跑与提示词调优；按 token 用量估算费用。

## 11. 待定事项

- 正式的模型分发渠道（现阶段只在本地 `Models/`）。
- 默认识别后端（whisper.cpp 或 MLX），由 Phase 0 第 9 步的实测决定。
