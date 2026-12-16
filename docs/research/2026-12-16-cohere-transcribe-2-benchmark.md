# Cohere Transcribe 2.0 and 2.0 Nano

Date: 2026-12-16, Asia/Kolkata.

Independent check of the two Cohere Transcribe 2.0 checkpoints that FluidAudio 0.18.7 adds, run through `macparakeet-cli` and the repo ASR harness.
It compares them with Cohere Transcribe 03-2026 (the checkpoint MacParakeet already offers) and with Parakeet Unified (the most accurate English Parakeet build).
It also records the regression checks for the FluidAudio 0.17.7 to 0.18.7 upgrade that the new checkpoints require.
It does not replace the committed macOS 15 tables in [`benchmarks/asr/README.md`](../../benchmarks/asr/README.md).

## Verdict

Cohere Transcribe 2.0 is the most accurate engine MacParakeet has measured.
On full LibriSpeech it beats Parakeet Unified on the same Mac by 0.32 points on clean speech and 0.80 points on noisy speech, and both gaps are statistically significant.
It ties 03-2026 on LibriSpeech and beats it on every FLEURS language tested, English included, by 1.4 to 5.3 points.
Unlike 03-2026 it emits word timestamps, so meetings and files keep speaker labels.
Its cost is memory and download size: about 4.3 GB on disk and a 16 GB memory floor, the same floor as 03-2026.

Cohere Transcribe 2.0 Nano is a quarter of the size and ties Parakeet Unified on English.
It beats 03-2026 on Korean and Chinese, ties it on English FLEURS and Japanese, and trails it on noisy LibriSpeech by 0.63 points.
It is the first Cohere checkpoint small enough for an 8 GB Mac, which is why it becomes the default Cohere checkpoint below 16 GB.

The FluidAudio upgrade leaves Parakeet and 03-2026 output unchanged within noise, and it leaves speaker detection unchanged once `exclusiveSegments` is pinned (ADR-010, 2026-12-16 amendment).

## Method

| Item | Value |
|------|-------|
| CLI | `macparakeet-cli`, release build of branch `cohere-transcribe-2` on `origin/main` `0c63fca5` |
| Flags | `--engine cohere --cohere-model 2.0`, `2.0-nano` or `03-2026` with `--language en` (or the FLEURS language); `--engine parakeet --parakeet-model unified`; `--speaker-detection off`, `--no-history` |
| Compute policy | GPU. The CLI reads the app's shared `cohereComputePolicy` preference, which is set to GPU on this Mac; new installs default to the Neural Engine |
| Model state | `MACPARAKEET_DEBUG_APP_STATE_DIR` pointed at an isolated folder, so no real preference or model cache was written |
| Telemetry | `MACPARAKEET_TELEMETRY=0` |
| Machine | Apple M5 Max, 36 GB, macOS 26.6 (25G72) |
| English | LibriSpeech `test-clean` (2,620) and `test-other` (2,939), full sets |
| Multilingual | FLEURS via `FluidInference/fleurs-full`, first 150 sorted clips each for `en_us`, `ko_kr`, `ja_jp` and `cmn_hans_cn` |
| Scorer | `score.py` and `score_multi.py`: Whisper `EnglishTextNormalizer` for English, CER for Korean, Japanese and Chinese |
| Uncertainty | Paired bootstrap with `paired_delta.py`, 2,000 resamples, seed 1234 |

The 03-2026 LibriSpeech baseline is the committed full-set run from the Apple M4 Pro, because rerunning it here adds nothing the paired comparison needs: on the first 200 `test-clean` files, 03-2026 on 0.17.7 and 0.18.7 on this Mac gave 199 identical transcripts.
The Parakeet Unified baseline was rerun on this Mac, on both SDK versions, because Parakeet is the comparison that decides whether 2.0 is worth recommending.
All FLEURS runs, including 03-2026, are from this Mac.
The accuracy runs shared the machine with other jobs, so their batch RTFx is not a speed figure; see the speed section instead.

## English

| Engine | test-clean WER | test-other WER | Macro | p90 clean / other | Fail rate clean / other |
|--------|----------------|----------------|-------|-------------------|-------------------------|
| Cohere 2.0 | 1.39% [1.26, 1.52] | 2.55% [2.38, 2.73] | 1.97% | 5.7 / 10.5 | 1.5% / 3.4% |
| Cohere 2.0 Nano | 1.65% [1.50, 1.80] | 3.29% [3.07, 3.51] | 2.47% | 6.9 / 12.5 | 1.8% / 4.8% |
| Cohere 03-2026 (committed, M4 Pro) | 1.49% [1.28, 1.73] | 2.65% [2.40, 2.92] | 2.07% | 5.1 / 10.0 | 1.8% / 3.1% |
| Parakeet Unified (this Mac, 0.18.7) | 1.71% [1.56, 1.86] | 3.35% [3.14, 3.58] | 2.53% | 7.1 / 12.5 | 1.9% / 3.9% |
| Parakeet Unified (committed, M4 Pro) | 1.64% [1.50, 1.80] | 3.13% [2.92, 3.34] | 2.38% | 6.7 / 12.5 | 2.1% / 3.8% |

Fail rate is the share of utterances above 20% WER.

| Comparison | Subset | Δ WER | 95% CI | Verdict |
|------------|--------|-------|--------|---------|
| 2.0 minus Unified (this Mac) | test-clean | −0.32 pt | [−0.43, −0.23] | 2.0 better |
| 2.0 minus Unified (this Mac) | test-other | −0.80 pt | [−0.97, −0.65] | 2.0 better |
| Nano minus Unified (this Mac) | test-clean | −0.06 pt | [−0.18, +0.04] | tie |
| Nano minus Unified (this Mac) | test-other | −0.06 pt | [−0.23, +0.11] | tie |
| 2.0 minus 03-2026 | test-clean | −0.11 pt | [−0.32, +0.08] | tie |
| 2.0 minus 03-2026 | test-other | −0.10 pt | [−0.35, +0.10] | tie |
| Nano minus 03-2026 | test-clean | +0.16 pt | [−0.06, +0.35] | tie |
| Nano minus 03-2026 | test-other | +0.63 pt | [+0.38, +0.86] | 03-2026 better |
| 2.0 minus Nano | test-clean | −0.26 pt | [−0.34, −0.19] | 2.0 better |
| 2.0 minus Nano | test-other | −0.74 pt | [−0.86, −0.61] | 2.0 better |

Parakeet Unified on this Mac scores slightly worse than the committed M4 Pro run (2.53% against 2.38% macro).
The same-machine Unified run is the fair baseline for the 2.0 comparison, and against the committed run 2.0 still wins by a wider margin.
Against the committed Unified run, Nano loses on `test-other` by 0.16 points (CI [+0.02, +0.32]), so "Nano ties Unified" holds on this Mac but is borderline across machines.

## FLEURS

| Language | Metric | 2.0 | Nano | 03-2026 | WhisperKit (committed) |
|----------|--------|-----|------|---------|------------------------|
| English | WER | 3.25 [2.54, 4.10] | 3.80 [3.02, 4.64] | 4.69 [3.71, 5.69] | 5.71 |
| Korean | CER | 4.17 [2.80, 5.73] | 4.90 [3.48, 6.53] | 7.68 [5.67, 9.96] | 6.37 |
| Japanese | CER | 3.24 [2.34, 4.23] | 5.10 [4.07, 6.15] | 4.92 [3.82, 6.12] | 13.42 |
| Chinese | CER | 7.65 [5.48, 10.17] | 9.44 [7.15, 12.04] | 12.98 [10.17, 15.80] | 11.56 |

| Language | 2.0 minus 03-2026 | Nano minus 03-2026 | 2.0 minus Nano |
|----------|-------------------|--------------------|----------------|
| English | −1.44 [−2.35, −0.45], 2.0 better | −0.89 [−1.85, +0.03], tie | −0.54 [−1.15, +0.09], tie |
| Korean | −3.51 [−5.12, −2.19], 2.0 better | −2.79 [−4.41, −1.47], Nano better | −0.72 [−1.07, −0.42], 2.0 better |
| Japanese | −1.69 [−2.56, −0.89], 2.0 better | +0.17 [−0.92, +1.16], tie | −1.86 [−2.62, −1.10], 2.0 better |
| Chinese | −5.33 [−7.26, −3.48], 2.0 better | −3.54 [−5.49, −1.70], Nano better | −1.79 [−2.64, −0.93], 2.0 better |

These are 150-clip slices, so they rank engines but do not measure absolute accuracy for each language.
Every 03-2026 score on this Mac falls inside the committed M4 Pro confidence interval for the same language (English 4.69 against 4.69, Korean 7.68 against 7.15, Japanese 4.92 against 5.56, Chinese 12.98 against 12.49), which supports reading the two machines' tables side by side.

## Speed and memory

Speed comes from `speed_bench.py` through `macparakeet-cli` on the GPU compute policy, 24 LibriSpeech `test-clean` files, one engine at a time.
Another process held about two CPU cores throughout, so these speeds rank the engines against each other but are lower than an idle Mac gives: Parakeet Unified ran at 55x here against 93x in the committed idle M4 Pro run.

| Engine | Cold start | Steady RTFx | Peak RSS |
|--------|------------|-------------|----------|
| Cohere 2.0 Nano | 2.2 s | 62x | 967 MB |
| Cohere 2.0 | 3.1 s | 42x | 7.6 GB |
| Cohere 03-2026 | 68.5 s | 23x | 8.8 GB |
| Parakeet Unified | 0.5 s | 55x | 92 MB |

Cold start is a fresh process with the models already compiled.
On the GPU policy 03-2026 pays its graph specialization on every launch, which is the 68.5 seconds; the 2.0 checkpoints do not.
The first run of this table found a flaw in `speed_bench.py`: it differenced the batch run against the cold single-file run, so a Core ML cache left by the cold run was credited to inference speed (2.0 showed 162x).
The harness now repeats the single-file run and differences against that warm run, and the table above uses the fixed method.

Peak RSS counts memory-mapped weight files that the system can drop, so it overstates memory pressure for the f16 2.0 weights.
FluidAudio's own 0.18.7 CLI reports the process's peak memory footprint as well, which leaves those pages out.
These rows are three transcriptions of one 120-second English clip in one process, on each compute policy.

| Checkpoint | Neural Engine footprint | Neural Engine RSS | GPU footprint | GPU RSS |
|------------|-------------------------|-------------------|---------------|---------|
| 2.0 Nano | 0.48 GB | 0.45 GB | 1.18 GB | 0.99 GB |
| 2.0 | 0.67 GB | 7.98 GB | 4.84 GB | 8.11 GB |
| 03-2026 | 0.66 GB | 9.69 GB | 13.08 GB | 8.57 GB |

Neither figure is the whole system cost on the Neural Engine, because the memory the Neural Engine service holds for the compiled model is not charged to the process.
The memory floors follow the worst case, the GPU policy plus the weights.
2.0 Nano peaks at 1.2 GB on the GPU policy and 0.5 GB on the Neural Engine, with about 0.5 GB of weights, so an 8 GB floor leaves room for macOS and the app.
2.0 needs about 4.8 GB of footprint plus about 4 GB of mapped weights on the GPU policy, which does not fit beside macOS on an 8 GB Mac, so it keeps the 16 GB floor of 03-2026.
03-2026 on the GPU policy reaches 13 GB of footprint, close to its existing 16 GB floor; that predates this change and is noted here only because the same run measured it.

Neural Engine speed is not reported.
Release builds of FluidAudio log per-call timings only to the unified log, and differencing two processes on the Neural Engine shows the same warm-cache skew as the bench flaw above.

## Upgrade regression checks

FluidAudio 0.18.7 is required for the 2.0 checkpoints, so the upgrade itself was checked against 0.17.7 with the same binaries built from `origin/main` `0c63fca5`.

- Parakeet Unified, full LibriSpeech: 1.72% and 3.34% on 0.17.7 against 1.71% and 3.35% on 0.18.7, a tie on both subsets. 513 of 2,620 `test-clean` transcripts differ in text, almost all in final punctuation.
- Cohere 03-2026: a fresh 0.18.7 download fetches only the encoder, the `v2` cache-external decoder and the vocabulary, as 0.17.7 did. On the first 200 `test-clean` files, 199 transcripts are identical; the other drops one comma and the final period.
- Speaker detection: the 16 AMI mixed-headset test meetings and the seven-file VoxConverse slice give unchanged Nemotron results and unchanged or slightly better Community-1 results, with `exclusiveSegments` pinned. The tables are in ADR-010's 2026-12-16 amendment.
- Custom vocabulary: the rescue floors that 0.18.7 turns on by default (#1152) sit below MacParakeet's own `VocabularyRescorer` similarity threshold, and the custom-vocabulary tests pass.

## Product checks

The SwiftPM-built app ran unbundled, with `MACPARAKEET_DEBUG_APP_STATE_DIR` pointed at an isolated folder and a backup of its preference domain restored afterwards.

- Settings shows a Cohere Model card with the three checkpoints, their sizes and per-checkpoint Download and delete controls.
- Downloading Nano from the card fetched only the Nano repo and marked it downloaded.
- Choosing a checkpoint while another engine is active saves the choice without loading anything.
- Switching to Cohere loads the chosen checkpoint, and switching from Nano to 2.0 while Cohere is active reloads the runtime with the 2.0 encoder, the eight-layer decoder and the timestamp heads.
- The active checkpoint has no delete control; deleting the inactive Nano removed its folder and returned the row to Download.
- A 30.7-second clip joined from two LibriSpeech readers (A, then B, then A) transcribed with 2.0 on the Neural Engine produced 79 words, two speakers and three speaker turns starting at 0:00, 0:09 and 0:27, against true starts of 0.0, 8.5 and 27.7 seconds.

## Caveats

- Word confidence is 0.0 for every 2.0 word, because FluidAudio 0.18.7 does not report token confidence for these checkpoints. MacParakeet stores the 0.0 rather than inventing a value.
- No Apple M2 or M3 Mac was tested. FluidAudio documents a separate Nemotron diarization encoder for those chips (#1141, #1170), which this change does not touch.
- The CLI accuracy runs used the GPU compute policy, while new installs use the Neural Engine. FluidAudio reports matching transcripts between the two for these exports, and the GUI check above ran on the Neural Engine.
- Only one Mac was used for the 2.0 checkpoints. The cross-machine comparisons above agree with the same-machine ones, but they are not a substitute for a second machine.

## Reproduce

```bash
E=/path/to/eval   # isolated state, binaries and results
export MACPARAKEET_DEBUG_APP_STATE_DIR=$E/state MACPARAKEET_TELEMETRY=0
swift build -c release --product macparakeet-cli
macparakeet-cli models download cohere-transcribe-2-nano
macparakeet-cli models download cohere-transcribe-2
python benchmarks/asr/run_macparakeet.py --engine cohere-2 --cli .build/release/macparakeet-cli \
    --dataset-dir ~/asr-bench/LibriSpeech/test-clean --dataset-name test-clean \
    --records $E/results/cohere-2__test-clean.jsonl
python benchmarks/asr/run_macparakeet_fleurs.py --engine cohere-2 --cli .build/release/macparakeet-cli \
    --fleurs-dir ~/asr-bench/fleurs --lang ko_kr --records $E/results/fleurs/cohere-2__ko_kr.jsonl
python benchmarks/asr/score.py --ci 2000 $E/results/*.jsonl
python benchmarks/asr/score_multi.py --ci 2000 $E/results/fleurs/*.jsonl
python benchmarks/asr/paired_delta.py $E/results/cohere-2__test-clean.jsonl \
    $E/results/parakeet-unified__test-clean.jsonl
python benchmarks/asr/speed_bench.py --engine cohere-2 --cli .build/release/macparakeet-cli \
    --dataset-dir ~/asr-bench/LibriSpeech/test-clean --n 24 --out $E/speed.jsonl
```
