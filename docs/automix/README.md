# Automix vocal detection

Lily reads decoded intros and endings locally. The app uses Swift, AudioToolbox, Accelerate and Core ML. Both vocal models use CPU-only inference. Beat This! supplies beats independently. On devices with Music Understanding, the foreground reader can also supply singing, instruments and phrases. The background reader can reuse cached results and timed lyrics.

## Installation

In **Settings → Playback**, enable Automix and choose **Automix models → Download**. A fresh install downloads 41.12 MB. For an existing Beat This! installation, **Update** downloads only the two missing vocal models (20.36 MB). **Remove** deletes the downloaded models together. Without the download, Lily can still use onsets, timed lyrics and available foreground analysis.

All files come from [models-v1](https://github.com/Visxoz/Lily-ios/releases/tag/models-v1). Each model has three named files. Existing Lily versions continue to request only the original Beat This! filenames. When changing a model, publish new versioned filenames and keep the previous assets available.

## Checkpoints

| Download | Upstream checkpoint | Source SHA-256 |
| --- | --- | --- |
| LilyEvents | [EfficientSED v0.0.1, fmn10_strong.pt](https://github.com/theMoro/EfficientSED/releases/tag/v0.0.1) | `92a5c1dc5aa21620e262420c4cc657d2f699bdfa20a748de506c354a2fe2770a` |
| LilyVocals | [Open-Unmix HQ, vocals-b62c91ce.pth](https://zenodo.org/records/3370489) | `b62c91cedbc7a066f1778ead5b5cecb377aa3a46a31af1cce7c5c8769339d083` |

The [EfficientSED repository licence](https://github.com/theMoro/EfficientSED/blob/v0.0.1/LICENSE) is MIT. The checkpoint release does not provide a separate weight-specific licence statement. The Open-Unmix HQ record lists MIT for the weights. The [EfficientSED](LilyEvents-LICENSE.txt) and [Open-Unmix](LilyVocals-LICENSE.txt) notices accompany the release.

Conversion happened offline using coremltools 8.3. The source checkpoints were loaded as weights only and checked for finite tensors. The packages contain standard Core ML operations and FP16 weights with Float32 inputs and outputs. The [installer](../../Packages/YTMKit/Sources/YTMCore/Networking/AutomixModels.swift) checks the byte count and SHA-256 of each file before compilation. It installs each complete model atomically and excludes it from backups. After cancellation or a failure it keeps any completed models. No model weights ship in the IPA.

## Signal path

- EfficientSED uses the [FMN10 architecture](https://github.com/theMoro/EfficientSED/tree/e3449bfd1f4922b81d82410ed842653f462bfca8) with ten-second 16 kHz mono blocks. Its input has 128 log-mel bands at 100 frames per second. The head keeps eight strong labels at indices 77, 85, 156, 237, 292, 327, 373 and 444 for child singing, choir, female singing, male singing, rapping, singing, synthetic singing and yodelling. The output is the sigmoid of the largest of those logits at 25 Hz.
- Open-Unmix HQ uses up to 30 seconds at 44.1 kHz, a 4,096-sample Hann window and a 1,024-sample hop. It retains the original bidirectional LSTM and folds batch normalisation into the linear layers. Only output bins 18 through 372 in each channel are needed. The reader measures the square root of the vocal-to-mix energy ratio in this band, using a mask clipped to 0–1 and an energy floor. It never reconstructs a vocal stem.
- Lily takes a median across roughly 800 ms at each tenth of a second. It asks for a second opinion when the peak smoothed event score is at least 0.03 and below 0.45. With both scores, their product must reach 0.03. Otherwise the event threshold is 0.2 for clear windows or 0.15 for uncertain windows. The planner gets a tenth of a second of protection on each side.
- Low Power Mode and serious thermal pressure skip refinement. Critical thermal pressure stops new beat and vocal predictions. When refinement is unavailable, Lily keeps uncertain positive detections as provisional and leaves weaker results unknown. Both can be checked on a later play. Disabling Automix cancels pending work. A synchronous Core ML prediction can finish before cancellation takes effect.

## Model lifetime

- Music Understanding takes mono audio. If the phone locks during a scan, the CPU reuses that mix and can feed its spectrum to both Open-Unmix inputs. Scans that start on the CPU retain stereo when refinement is available. Foreground upgrades use mono. A CPU refinement of provisional cues can use stereo.
- On memory pressure, each model releases its weights and scratch buffers on its serial queue after any current prediction. Otherwise the idle timers target one minute for Open-Unmix HQ and five minutes for EfficientSED and Beat This!. Ending playback can release them sooner.
- A background launch defers Beat This! warm-up until the app becomes active. Failed loads wait at least 30 seconds between attempts and stop after three consecutive failures for that model configuration.

## Validation

Run `LILY_TEST_MODEL_DOWNLOADS=1 swift test --filter AutomixDownloadTests` from `Packages/YTMKit` on macOS to exercise a fresh install, a beat-only upgrade and CPU inference. This uses a temporary directory and downloads about 61.5 MB. The regular test suite runs offline.

The 30-second windows came from both ends of 90 [Electrobyte](https://doi.org/10.5281/zenodo.6757945) tracks and 93 [Jamendo](https://doi.org/10.1109/ICASSP.2008.4518002) tracks. Electrobyte is by Raymundo Romero Arenas, Alfonso Gómez Espinosa and Benjamín Valdés Aguirre, shared under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). The Jamendo vocal annotations are by Mathieu Ramona, Gaël Richard and Bertrand David and include spoken voice.

Scoring sampled labels at the centre of each tenth of a second. Three windows had fewer than 29 seconds of usable labels and were excluded. Threshold selection used the 118 usable Electrobyte training windows. The remaining 60 Electrobyte validation and test windows had already been used to compare candidate models. The separate 185 Jamendo windows checked the chosen settings on other music.

| Window set | Windows | Refined | Pooled vocal F1 | Recall | Precision |
| --- | ---: | ---: | ---: | ---: | ---: |
| Electrobyte validation and test | 60 | 20 | 86.65% | 90.43% | 83.17% |
| Jamendo | 185 | 43 | 87.34% | 84.35% | 90.54% |
| Combined outside tuning | 245 | 63 | 87.14% | 85.96% | 88.36% |

On the combined set, EfficientSED alone at 0.15 scored 85.93% F1. The selective reader missed every vocal in 11 of 194 vocal windows, compared with 21 for EfficientSED alone. It marked at least a second of vocals in 6 of 51 instrumental windows, compared with 3 for EfficientSED alone. On Electrobyte alone, the previous Lily singing detector scored 81.0% F1 and the single EfficientSED model scored 87.07%. The selective reader favours recovering quiet vocals.

A native release-optimised Swift harness ran the reader on Apple silicon with CPU-only Core ML. Timing covers analysis of decoded audio including resampling, spectra and cues. It excludes file decoding, Beat This!, Apple analysis, lyrics and blend playback. These tests measure vocal timing. They cannot establish listening quality, locked iPhone compatibility or battery life.

The reader took a median of 36.1 ms per 30-second window, with 95% finishing within 73.6 ms on that machine. In the original benchmark, 24 windows rechecked with the same weights compiled by Xcode produced identical vocal marks. Against the full-precision offline implementations of the adapted heads, the largest absolute score differences were 0.0149 or less for EfficientSED and 0.0082 or less for Open-Unmix HQ across four music windows.

A separate process decoded only one stereo window into bounded buffers and repeated the same scan 150 times. The macOS peak memory footprint was 29.8 MB on the first-pass path and 88.2 MB on the two-pass path, including the harness and audio. The respective decode-only baselines were 15.5 MB and 14.5 MB. The app may also hold a second window, the beat model and active playback buffers.
