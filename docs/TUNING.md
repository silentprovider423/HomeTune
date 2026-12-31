# Tuning (optional)

By default HomeTune plays every file untouched (440 Hz, bit-exact). In *Settings → Tuning* you can choose another tuning: at 432 Hz every track is pitched down by 1200·log2(432/440) ≈ **−31.77 cents** (A4 = 432 Hz instead of 440 Hz) on the device. Recordings that aren't tuned to 440 Hz are evened out, see *Tune Every Song Exactly*. *528 Hz* means the conventional A4 = 444 Hz tuning (C5 = 528 Hz, +15.67 cents) – not A4 = 528 Hz. The choice only appears in *Settings → Tuning*; the player and album pages show the file format, like Apple's Lossless badge.

Switching works instantly, also in the middle of a song, without a click.

## Tune Every Song Exactly

Many recordings aren't tuned to A4 = 440 Hz: old tapes, orchestras at 443 Hz, sped-up masters. Shifting those by a fixed −31.77 cents misses 432 Hz by the same amount. With *Tune Every Song Exactly* (on by default, only active with 432 or 528 Hz) HomeTune measures each song on the device and adjusts the shift.

- Two 25-second sections are measured separately: find the tones in the spectrum (32768-point FFT, 110–2000 Hz), take each tone's distance to the nearest semitone, pick the most frequent value.
- The value only counts if both sections agree within 4 cents and it clearly stands out. Otherwise (speech, percussion, quarter-tone music, songs that change their tuning) the song is treated as 440 Hz, as before.
- Differences up to 30 cents are evened out directly. Beyond that the shorter way to the 432 Hz grid is taken – a semitone further is the same tuning.
- The result is stored per song. A finished file is measured before it starts; if it is still loading, the running song glides to its tuning (2 cents per second). During a crossfade or AutoMix the tuning moves over within the rest of the transition. Songs of a gapless album keep one tuning when they differ by less than 4 cents.
- At 440 Hz (original) and with exclusive output nothing is measured or changed.

Measured with a private library: of 394 readable songs 296 gave a clear result; 33 % of those were more than 3 cents off, 16 % more than 10, 7 % more than 20. Fourteen songs that were 7 to 49 cents off ended up within 0.1 to 3.6 cents of the 432 Hz grid (median 0.8). Generated music at A = 443 Hz comes out at 431.98 Hz (`Tests/TuningMeterTests.swift`).

## Natural or Keep Tempo

| | Natural (default) | Keep Tempo |
|---|---|---|
| Method | resampling only, like a tape running slower | time-stretching + resampling |
| Pitch | × 432/440 | × 432/440 |
| Tempo | 1.82 % slower (4:00 lasts 4:04.4) | unchanged |
| Artifacts | none, the sound is never taken apart | voices can sound slightly artificial |

Position, duration and lyrics stay in the song's own time. Measurements of *Natural* through the app's audio chain (48 kHz, `Tests/NaturalTuningTests.swift`):

| Tuning | Input | Output | Signal-to-noise |
|---|---|---|---|
| 432 Hz | 440 Hz | 432.0000 Hz | 141 dB |
| 432 Hz | 1000 Hz | 981.8182 Hz | 134 dB |
| 432 Hz | 10 kHz | 9818.182 Hz | 96 dB |
| 432 Hz | 18 kHz | 17672.73 Hz | 86 dB |
| 528 Hz (A4 = 444) | 440 Hz | 444.0000 Hz | 141 dB |
| 432 Hz | 2.000 s tone burst | 2.037 s (expected 2.037 s) | – |

Six real recordings, measured by comparing their spectra before and after: −31.76 to −31.77 cents, A4 = 432.00 Hz.

## How good is Keep Tempo?

The test suite renders sine tones through exactly the same audio chain as the app and measures them with an FFT (simulator, 48 kHz). For comparison the same measurement with Apple's `AVAudioUnitTimePitch` (overlap 32), which HomeTune 1.0 used:

| Tuning | Input | Output | Expected | Signal-to-noise (1.0 → 1.1) |
|---|---|---|---|---|
| 432 Hz | 440 Hz | 431.99 Hz | 432.00 Hz | 75.8 → 65.3 dB |
| 432 Hz | 110 Hz | 108.01 Hz | 108.00 Hz | 69.1 → 59.0 dB |
| 432 Hz | 1000 Hz | 981.82 Hz | 981.82 Hz | 70.4 → 60.6 dB |
| 432 Hz | C-E-G chord | exact | – | 54.0 → 58.0 dB |
| 528 Hz (A4 = 444) | 440 Hz | 444.01 Hz | 444.00 Hz | 70.9 → 74.4 dB |
| 528 Hz (A4 = 444) | C-E-G chord | exact | – | 63.8 → 66.0 dB |
| 440 Hz | noise + tones | bit-exact | bit-exact | – |
| all | 2.000 s tone burst | 2.005 s | 2.000 s (tempo unchanged) | – |

Switching 432 → 528 → 440 → 432 in the middle of a tone keeps the level within 0.61–1.07× without gaps, and the largest sample step stays at the level of the input (no click). CPU load in the simulator (Mac, one core): 1.2 % for the pitch shifter, 0.03 % at 440 Hz, 1.6 % for TimePitch. The chain uses signalsmith-stretch only for time-stretching and does the pitch change by resampling, because its built-in semitone mode shifted pure low tones by only ~12 instead of 32 cents (100 Hz → 99.3 Hz instead of 98.2 Hz) in our tests.
