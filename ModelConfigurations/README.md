# Model configurations

Each Whisper model has its own folder.

```
Models/
  <id>/
    model.json        this configuration
    tokenizer.json    Hugging Face tokenizer
    mlx/
      config.json        mlx-whisper network dimensions
      model.safetensors  converted MLX weights
    SHA256SUMS        tokenizer, dimensions and weights
  vad/
    whisper-vad-asmr.onnx  shared speech detector (ONNX Runtime, CPU)
```

`make mlx-models` converts the pinned Hugging Face checkpoints, installs the
tokenizers and copies each `<id>.json` here to `Models/<id>/model.json`.
Whisper uses MLX. ChickenRice runs in bfloat16, whisper-ja and anime-whisper
in float16. Older installations without the `mlx/` files need the converted
weights and dimensions. Changing the name of an existing weight file will
not convert it. The app lists each folder containing a `model.json`.

Qwen3-ASR and Cohere Transcribe 2 run on MLX automatically. Each uses a
directory containing `config.json`, `model.safetensors`, `tokenizer.json`
and `tokenizer_config.json`. Qwen uses each VAD group as one subtitle.
Run `make vad-model` to install the shared ONNX file for speech detection.

- `make qwen-asr-models` installs Qwen3-ASR 1.7B JA Anime Galgame with its
  original BF16 weights (about 4.08 GB). `files.qwen3_asr` points to its
  directory. `language` requests the language of the transcript and
  `decoding.max_new_tokens` sets the generation limit per group (default 128).
- `make cohere-transcribe-models` installs [Cohere Transcribe 2.0 BF16](https://huggingface.co/mlx-community/cohere-transcribe-2.0-bf16)
  (about 4.34 GB). `files.cohere_transcribe_2` points to `cohere-transcribe-2/`.
  By default, `language` is `auto` and detection runs for each group. For
  short clips, choose **Settings → Models → Cohere Transcribe 2 → Spoken language**.
  Changes apply to new jobs. Model Default follows `language` in `model.json`,
  which accepts `auto`, `ar`, `de`, `el`,
  `en`, `es`, `fr`, `it`, `ja`, `ko`, `nl`, `pl`, `pt`, `vi` or `zh`.
  `decoding.transcript_mode` defaults to `clean`. Set it to `verbatim` to
  retain fillers and repetitions. `decoding.max_new_tokens` defaults to 1024
  per window. Cohere uses word timestamps to split subtitles at sentence
  endings, pauses (`group_gap_ms`) and the duration limit (`group_max_ms`).
  The supplied model uses 250 ms and six seconds. Between adjacent pieces
  with no space or punctuation, a pause must be at least 500 ms to trigger
  a split. By default Cohere processes the full audio in windows of up to
  35 seconds without the ONNX file. Turn on **Use ASMR VAD** in the same
  settings pane or pass `transcribe --vad` to detect speech and group it
  before recognition. `--no-vad` explicitly selects the default behavior.
  If word alignment fails,
  the transcript keeps the group or window times.

All models require `id`, `name`, `language` and `llm_mode`. `llm_mode` is
`polish` to polish the transcript or `translate` to translate it into the
user's target language. For Whisper, `language` is the spoken language code
and `task` is the required `translate` or `transcribe` prompt token.
ChickenRice uses `ja` and `translate` for Japanese audio and directly outputs
Chinese. Qwen3-ASR and Cohere transcribe speech without a `task` token.
Optional keys include `summary`, `source`, `license`, `files` and the sections
below. Shared pipeline and Whisper decoding defaults come from `ChickenRiceDefaults`.
The ChickenRice v0.2 configuration overrides `decoding.log_prob_threshold` to
`-1.1`. The shared value stays at `-1.0`. This affects temperature retries,
low-confidence flags and the silence check. Run `make mlx-models` to copy
updated configurations into the local model folders.

```json
"files":    { "mlx": "mlx", "tokenizer": "tokenizer.json" },
"decoding": { "temperatures": [0.0, 0.2], "compression_ratio_threshold": 2.4,
              "log_prob_threshold": -1.0, "no_speech_threshold": 0.6, "best_of": 5,
              "repetition_penalty": 1.0, "suppress_blank": true,
              "max_initial_timestamp": 1.0, "max_new_tokens": null },
"vad":      { "model": "whisper-vad-asmr", "threshold": 0.5, "neg_threshold": 0.35,
              "min_speech_duration_ms": 250, "max_speech_duration_s": 30,
              "min_silence_duration_ms": 100, "speech_pad_ms": 30 },
"chunking": { "enabled": true, "target_chunk_duration_s": 30, "split_window_factor": 0.8 },
"merge":    { "enabled": true, "max_gap_ms": 500, "max_duration_ms": 2000 },
"segmentation": { "mode": "chunks" },
"cleanup":  { "drop_ellipsis_only": false, "collapse_repeats": false, "append_period": false }
```

Text-only models (trained without timestamp tokens, e.g. anime-whisper) set
`"decoding": { "timestamps": false }` and `"segmentation": { "mode": "vad_groups" }`:
neighbouring VAD spans closer than `group_gap_ms` are grouped up to
`group_max_ms`, each group is decoded alone after `leading_silence_ms` of
silence, and becomes one subtitle timed by the VAD. `no_repeat_ngram_size`
blocks repeated n-grams (0 = off). `"no_speech_threshold": 1.0` never treats a
piece as silence. See `anime-whisper.json`, which follows WhisperJAV's
ChronosJAV pipeline ("balanced" settings).

The values above illustrate the format. See `ChickenRiceDefaults.swift`
for the actual defaults.
