# Plan: Cohere Transcribe 2.0 and 2.0 Nano as selectable Cohere models

> Status: **IMPLEMENTED, PR pending** (2026-12-16).
> Issue: to be filed. Branch: `cohere-transcribe-2`.
> Results: [`docs/research/2026-12-16-cohere-transcribe-2-benchmark.md`](../../docs/research/2026-12-16-cohere-transcribe-2-benchmark.md).

## 1. Context

Cohere released Transcribe 2.0 (about 2B parameters) and Transcribe 2.0 Nano (450M) on 2026-12-07, both Apache 2.0, 14 languages.
FluidAudio added both in v0.18.6 and their word timestamps in v0.18.7.
Before this change MacParakeet pinned FluidAudio 0.17.7 and ran Cohere Transcribe 03-2026 only.

What 2.0 adds over 03-2026, as FluidAudio 0.18.7 exposes it:

| | 03-2026 (today) | 2.0 Nano | 2.0 |
| --- | --- | --- | --- |
| FluidAudio model | `.transcribeMarch2026` | `.transcribe2Nano` | `.transcribe2` |
| Repo and precision | `cohere-transcribe-03-2026-coreml/q8` | `cohere-transcribe-2.0-nano-coreml/q8` | `cohere-transcribe-2.0-coreml/f16` (INT8 destroys its output) |
| Word timestamps | no | yes (alignment head) | yes (alignment head) |
| Language detection | no | yes | yes |
| Clean or verbatim mode | no | yes | yes |
| Decoder cache | 108 slots (`.v2`, our pin) | 256 slots (`.v4`) | 256 slots (`.v4`) |

## 2. Scope of this change

1. Upgrade FluidAudio from 0.17.7 to 0.18.7.
2. Add a persisted `CohereModelVariant` (03-2026, 2.0 Nano, 2.0), modelled on `ParakeetModelVariant` and `NemotronModelVariant`.
3. Route the variant through `CohereTranscribeEngine`: per-variant cache folder, download, delete and load.
4. On the 2.0 variants, use FluidAudio's `transcribeLong` (256-slot cache, its own window stitching) and return its word timings as `STTResult.words`.
5. Make the capability registry variant-aware for Cohere: word timestamps on for 2.0, meeting live preview still off for every Cohere variant.
6. Settings: a "Cohere Model" picker next to the existing Cohere controls. CLI: model ids, `config` key, `transcribe` routing.
7. Tests, docs (STT README, `spec/06-stt-engine.md`, CLI CHANGELOG, ADR-001 amendment, ADR-010 amendment for the upgrade).

Out of scope for this change: automatic language detection in the UI, a clean or verbatim setting, changing the default Cohere variant on Macs with 16 GB or more (it stays 03-2026). Below 16 GB, where 03-2026 was never allowed, the default is 2.0 Nano.

## 3. Must-not-change invariants

- Users who have 03-2026 today keep it, with the same decoder (`.v2`), chunking and output, and no new download.
- Cohere stays batch-only: no live dictation preview, no meeting live preview chunks.
- Cohere still loads only an explicitly downloaded cache, never downloads from transcription or warm-up.
- Compute policy (`.ane` default) and the memory gate keep working for every variant.
- Parakeet, Nemotron, Whisper and diarization output do not regress from the FluidAudio upgrade; where 0.18.x changed a default MacParakeet relies on, pin the old behaviour or record the measured change.

## 4. FluidAudio 0.17.7 to 0.18.7: changes that touch MacParakeet

- Build: three new `AsrModelVersion` cases (`phonon25`, `bark3`, `bark3Clean`) need `AppPaths` folder mappings. Fixed.
- Offline diarizer (Community-1): `exclusiveSegments` now defaults to false (#1081). `DiarizationService.highAccuracyConfig` starts from `.default`, so this flips unless pinned.
- Vocabulary boosting: rescue similarity floors on by default (#1152), punctuation handling (#1088, #1153).
- Parakeet long-form: dropped opening speech recovery (#1056), seam-gap repair (#1061), pause punctuation (#1111), resampler setting (#1134).
- Nemotron streaming: M2 and M3 get a new `encoder_v2` bundle, fetched once (about 565 MB) by FluidAudio's download paths (#1141, #1170).
- Downloads: interrupted downloads resume (#1090); incomplete compiled bundles re-download (#1150).

## 5. Verification

- Focused tests per touched area while iterating; full `swift test` once at the end.
- Real end-to-end: `macparakeet-cli` downloads each 2.0 variant, transcribes real speech, returns text and word timings; 03-2026 output unchanged before and after the upgrade on the same files.
- ASR regression: the `benchmarks/asr` manifest, Parakeet v3 and Cohere 03-2026, FluidAudio 0.17.7 against 0.18.7.
- Diarization: the matched comparison ADR-010 asks for before any FluidAudio upgrade.
- Memory: peak footprint of each 2.0 variant, to set its memory floor.
