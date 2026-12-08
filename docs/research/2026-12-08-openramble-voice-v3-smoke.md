# OpenRamble Voice v3 smoke check (2026-12-08)

Status: **smoke test, not a benchmark.** This is two synthetic clips on one
Apple Silicon Mac, used to decide whether the integration is worth reviewing —
not a MacParakeet corpus result and not a claim about average quality.

## Setup

- Machine: macOS 27.0.1, Apple Silicon, 18 GB.
- Default comparison: MacParakeet 5.1.0 stable CLI,
  `--parakeet-model v3 --speaker-detection off --no-history`.
- Candidate: this branch's CLI, `--parakeet-model openramble
  --speaker-detection off --no-history`.
- Candidate model: `openramble-voice-v3-Q8_0.gguf` (740,363,200 bytes,
  SHA-256 `943aac994d64e06f0af6da8203ca14bd62889ace9f63a8239d769a194b451b2f`),
  run through transcribe.cpp 0.6.0 on Metal.
- Clips: macOS `say` (Samantha / Milena), 16 kHz mono WAV. `bilingual.wav` is
  the English clip followed by the Russian clip; `en_noisy.wav` is the English
  clip mixed with pink noise at −15 dB.

## Results

| Clip | Parakeet v3 (FluidAudio) | OpenRamble v3 (GGUF) |
|---|---|---|
| `en.wav` (clean English) | correct | correct |
| `en_noisy.wav` | "…on the Mac." | "…on the map." (one word) |
| `bilingual.wav` | English half transliterated into Cyrillic: "Хелло, это квик тест в оппонен рамбл войс модел ранены локально"; Russian half correct | English half stays Latin: "Hello, this is a quick test of the Open Ramble voice model running locally on the Mac." Russian half correct except "Mace" left in Latin: "Привет, это быстрый тест модели распознавания речи, работающий локально на Mace." |

CLI wall time for the bilingual clip: Parakeet v3 ~1.4 s, already warm (model
on disk and in page cache); OpenRamble ~13.6 s on its first, cold run (mmap of
the 740 MB GGUF plus Metal pipeline compilation), and ~1.7 s on the warm
rerun. The two labels are not like-for-like: both numbers are CLI process
times that include their own startup, so this is not a latency benchmark.

## Why it matters

The candidate is a Parakeet TDT 0.6B fine-tune explicitly trained for noisy
rooms, background speakers, and bilingual speech. In the one clip where the
default's language auto-detection visibly failed (English→Cyrillic), the
candidate kept the English half in Latin script and produced Russian for the
Russian half; its one slip was leaving the loanword "Mace" untransliterated
inside the Cyrillic sentence. On the −15 dB noise clip the candidate
was worse by one word ("map" for "Mac") while the default got the line right,
and both were correct on clean English. That is one sample in each direction:
a reminder that the preview is not a default replacement.

The model card's own benchmark (42 suites) reports much larger gains on
background-speaker and pause-robustness suites; that is the vendor's result,
not reproduced here.

## What was not tested

- Real MacParakeet dictation, meeting, and file/media library flows.
- Long audio (the runtime loads the decoded PCM into memory).
- Speaker diarization / word-timestamp consumers beyond the CLI's word output.
- Languages outside English/Russian.
