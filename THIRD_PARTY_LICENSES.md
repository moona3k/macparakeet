# Third-Party Software Attributions

This project bundles or downloads third-party software components. The following attributions summarize the relevant source, license, and usage information for those components.

The Markdown dependency graph below has verbatim copyright, license, and NOTICE
material in [`MarkdownDependencies.txt`](Sources/MacParakeet/Resources/Legal/MarkdownDependencies.txt),
also copied to `Contents/Resources/Legal/MarkdownDependencies.txt` in dev and
distribution bundles. It includes Highlight.js and Latin Modern Math resource
notices (GUST Font License and LPPL 1.3c), not just library names/links.
The font notice also identifies the complete, unmodified Latin Modern Math 1.959
distribution, since iosMath ships only a subset of that upstream package.
Equatable and swift-syntax are build/macro support; including their licenses
does not claim their compiler executables are redistributed in the app.

## FFmpeg

- Version: 8.0.1
- License: GPL-2.0-or-later
- Build/source: Static builds from `ffmpeg.martin-riedl.de`
- Official source: <https://ffmpeg.org/>
- Notes: Compiled with `--enable-gpl` and includes `libx264` and `libx265`
- Used for: Audio/video format conversion

## yt-dlp

- License: The Unlicense (public domain)
- Download source: <https://github.com/yt-dlp/yt-dlp>
- Used for: YouTube audio extraction

## Node.js

- Version: 24.13.1 (the official Node.js distribution; build-time override supported)
- License: Node.js license and the notices distributed with the official runtime
- Source: <https://nodejs.org/>
- Used for: yt-dlp JavaScript extractors and the private Ask agent helper
- Notice location: the complete upstream `LICENSE` is copied beside the bundled
  runtime in app and standalone CLI distributions; see `docs/distribution.md`.

## Ask agent helper and bundled npm packages

Ask packages a private, app-supplied helper bundle built from the pinned
`Sources/AskAgentHelper/package-lock.json`. It uses Pi agent core and Pi AI
0.87.1; it does not bundle or run the Pi coding-agent CLI. Build output includes
`AskAgentHelper/Legal/dependencies.json` (generated from the esbuild metafile)
and the license/notice files found for each package under
`AskAgentHelper/Legal/Dependencies/`. Keep that generated per-package manifest
and all listed notices with both app and CLI bundles; this summary is not a
replacement for those package notices.

The current helper bundle includes these nine npm packages:

| Package | Version | License |
| --- | --- | --- |
| `@earendil-works/chord` | 0.87.1 | MIT |
| `@earendil-works/pi-agent-core` | 0.87.1 | MIT |
| `@earendil-works/pi-ai` | 0.87.1 | MIT |
| `@earendil-works/pi-telemetry` | 0.87.1 | MIT |
| `diff` | As recorded in generated manifest | BSD-3-Clause |
| `ignore` | As recorded in generated manifest | MIT |
| `partial-json` | As recorded in generated manifest | MIT |
| `typebox` | As recorded in generated manifest | MIT |
| `yaml` | As recorded in generated manifest | ISC |

Pi's four package license files are from the pinned published source tree's
MIT license. Build-time packaging records each package's resolved version,
declared license, and included license filenames in the generated manifest.

## LocalVQE

- License: Apache License 2.0
- Source: <https://github.com/localai-org/LocalVQE>
- Model source: <https://huggingface.co/LocalAI-io/LocalVQE>
- Used for: Optional bundled meeting echo suppression runtime and GGUF model

## ggml

- License: MIT License
- Source: <https://github.com/ggml-org/ggml>
- Used for: LocalVQE runtime backend linked into the meeting echo suppression runtime

## Swift Package Dependencies

### GRDB.swift

- License: MIT License
- Source: <https://github.com/groue/GRDB.swift>

### FluidAudio

- License: Apache License 2.0
- Source: <https://github.com/FluidInference/FluidAudio>
- Used for: Local speech recognition and speaker diarization

### NVIDIA Nemotron 3 Diarization

- License: OpenMDW License Agreement, version 1.1
- Model source: <https://huggingface.co/nvidia/Nemotron-3-Diarization>
- CoreML conversion: <https://huggingface.co/FluidInference/nemotron-3-diarization-coreml>, by Fluid Inference
- Used for: Local speaker activity detection, up to eight speakers per analyzed source
- Model files download separately. Attribution and the license text are included in [`NemotronDiarization.txt`](Sources/MacParakeet/Resources/Legal/NemotronDiarization.txt), copied into app bundles under `Contents/Resources/Legal/`.

### transcribe.cpp

- License: MIT License
- Source: <https://github.com/handy-computer/transcribe.cpp>
- Consumed as: pinned prebuilt `TranscribeCpp.xcframework` SwiftPM binary target (v0.6.0)
- Used for: Optional OpenRamble Voice v3 GGUF speech recognition engine (Metal on Apple silicon)
- Note: the xcframework embeds ggml and its third-party notices (`LICENSE`, `LICENSE.ggml`, `LICENSE.miniz`, `LICENSE.silero_vad`), which ship inside the framework bundle.

### WhisperKit

- License: MIT License
- Source: <https://github.com/argmaxinc/argmax-oss-swift>
- Used for: Optional multilingual speech recognition engine

### swift-transformers

- License: Apache License 2.0
- Source: <https://github.com/huggingface/swift-transformers>
- Used for: WhisperKit model/tokenizer support. In `MACPARAKEET_ENABLE_MLX_LOCAL_LLM` builds, MacParakeet also uses the `Tokenizers` product for local-directory tokenizer loading.
- Local MLX pin: `Package.swift` allows `1.1.6..<1.2.0`; the current lockfile resolves `1.1.9`.

### mlx-swift-lm

- Version: 3.31.4
- License: MIT License
- Source: <https://github.com/ml-explore/mlx-swift-lm>
- Build scope: Only present in `MACPARAKEET_ENABLE_MLX_LOCAL_LLM` builds
- Used for: Developer-gated in-process Local MLX model loading and generation (`MLXLLM`, `MLXLMCommon`, `MLXHuggingFace`)

### mlx-swift

- Version: 0.31.4
- License: MIT License
- Source: <https://github.com/ml-explore/mlx-swift>
- Build scope: Only present in `MACPARAKEET_ENABLE_MLX_LOCAL_LLM` builds
- Used for: MLX tensor/runtime support for the developer-gated in-process Local MLX path; directly pinned so `mlx-swift-lm` resolves the Swift-5.9-compatible MLX version

### swift-jinja

- License: Apache License 2.0
- Source: <https://github.com/huggingface/swift-jinja>
- Used for: Transitive dependency of swift-transformers

### swift-collections

- License: Apache License 2.0
- Source: <https://github.com/apple/swift-collections>
- Used for: Transitive dependency of swift-transformers

### swift-crypto

- License: Apache License 2.0
- Source: <https://github.com/apple/swift-crypto>
- Used for: Transitive dependency of swift-transformers

### swift-asn1

- License: Apache License 2.0
- Source: <https://github.com/apple/swift-asn1>
- Used for: Transitive dependency of swift-crypto

### yyjson

- License: MIT License
- Source: <https://github.com/ibireme/yyjson>
- Used for: Transitive dependency of swift-transformers

### swift-argument-parser

- License: Apache License 2.0
- Source: <https://github.com/apple/swift-argument-parser>

### Sparkle

- License: MIT License
- Source: <https://github.com/sparkle-project/Sparkle>

### SwiftStreamingMarkdown

- Version: 0.7.0 compatibility fork, pinned at `1f10d5286985349b63145e1193f4f6ad5f7fdfe1`
- License: MIT License
- Source: <https://github.com/microsoft/SwiftStreamingMarkdown>
- Compatibility source: <https://github.com/alfred-sa/SwiftStreamingMarkdown>
- Used for: Rich Markdown rendering in Prompt Results, Chat, and live Ask

### swift-markdown

- Version: 0.7.3
- License: Apache License 2.0 with Runtime Library Exception
- Source: <https://github.com/swiftlang/swift-markdown>
- Used for: Markdown parsing through SwiftStreamingMarkdown

### HighlightSwift

- Revision: `99c431b38a1444a5fd6a4978307fbbefe3a7af53`
- License: MIT License
- Source: <https://github.com/appstefan/highlightswift>
- Used for: Fenced-code syntax highlighting through SwiftStreamingMarkdown

### iosMath

- Revision: `ba9ab7729b151329c54fd895a7c1859981d9484c`
- License: MIT License
- Source: <https://github.com/junyan72/iosMath>
- Used for: Transitive math-rendering support in SwiftStreamingMarkdown

### Equatable

- Version: 1.4.1
- License: Apache License 2.0
- Source: <https://github.com/ordo-one/equatable>
- Used for: Transitive SwiftStreamingMarkdown support

### SwiftUI-Shimmer

- Version: 1.5.1
- License: MIT License
- Source: <https://github.com/markiv/SwiftUI-Shimmer>
- Used for: Transitive SwiftStreamingMarkdown support

### swift-cmark

- Version: 0.8.0
- License: BSD 2-Clause, plus the component notices reproduced in upstream `COPYING`
- Source: <https://github.com/swiftlang/swift-cmark>
- Used for: Transitive CommonMark/GFM parsing through swift-markdown

### swift-syntax

- Version: 603.0.2
- License: Apache License 2.0 with Runtime Library Exception
- Source: <https://github.com/swiftlang/swift-syntax>
- Used for: Equatable macro build support, not runtime Markdown parsing

## Parakeet TDT Model

- License: CC-BY-4.0
- Provider: NVIDIA
- Download source: Hugging Face
- Bundling status: Not bundled in the app; downloaded at runtime

## Whisper Models

- License: MIT License
- Provider: OpenAI Whisper model family, distributed through WhisperKit model downloads
- Bundling status: Not bundled in the app; downloaded at runtime when the user installs a Whisper model

## Qwen3 4B Instruct DDWQ Local MLX Model

- License: Apache License 2.0
- Provider/source: `mlx-community/Qwen3-4B-Instruct-2507-DDWQ` on Hugging Face
- Base model: `Qwen/Qwen3-4B-Instruct-2507`
- Pinned revision: `88033de44951ebedb96e0adb68cc037443aab93a`
- Bundling status: Not bundled in the app; downloaded from Hugging Face at setup time by the developer-gated Local MLX setup flow, verified against MacParakeet's SHA-256 manifest, and run locally afterward
- Used for: Default model for the developer-gated in-process Local MLX provider

## Orukeet optional model weights

Orukeet is an optional download from [oruk/orukeet](https://huggingface.co/oruk/orukeet), an Oruk adaptation of NVIDIA Parakeet v3. The model weights are licensed under [Creative Commons Attribution-ShareAlike 4.0](https://huggingface.co/oruk/orukeet/blob/main/LICENSE). They are not bundled with this application.

## OpenRamble Voice v3 optional model weights

OpenRamble Voice v3 is an optional GGUF download from
[mikwiseman/openramble-voice-v3-gguf](https://huggingface.co/mikwiseman/openramble-voice-v3-gguf),
a Parakeet TDT 0.6B fine-tune by WaiWai, LLC, based on
[moondream/parakeet-ultra](https://huggingface.co/moondream/parakeet-ultra) and
ultimately [nvidia/parakeet-tdt-0.6b-v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3).
The weights are licensed under
[Creative Commons Attribution 4.0](https://creativecommons.org/licenses/by/4.0/).
They are not bundled with this application; MacParakeet downloads the pinned
`Q8_0` file from Hugging Face, verifies its SHA-256, and runs it locally.
