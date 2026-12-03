# Hey Maya wake word (Phicomm R1)

`hey_maya.onnx` (858,840 B) is an openWakeWord head for "Hey Maya", "Hi Maya", "Hello Maya" and "Maya Maya". It runs on the stock `melspectrogram.onnx` and `embedding_model.onnx`, with input `[batch, 16, 96]` and output `[batch, 1]`. The R1 bridge (phicomm `oasis-echo/packages/r1-bridge`) scores each 3 s sound window the R1 sends.

**Operating point: threshold 0.5, patience 2** (2 consecutive 80 ms frames at or above 0.5).

## Results

`hey_maya_eval.json` holds every number, at thresholds 0.1 to 0.9.

### The owner's voice through the R1

13 held-out recordings: the owner speaking to the R1 in his room, never used in training.

| | n | recall at 0.5 |
|---|---|---|
| Hey Maya | 7 | 71 % |
| Hi Maya | 2 | 100 % |
| Hello Maya | 2 | 100 % |
| Maya Maya | 2 | 50 % |
| **all** | **13** | **77 %** |

- Two of the three misses were labelled from loudness alone: speech-to-text heard "you" and "Um...". They may not contain the phrase.
- The earlier synthetic-only model scored 0 of 13.
- Live check on 2026-12-03: 4 wakes, scoring 0.60 to 1.00.
- On 72 held-out real R1 windows (room noise and the owner's English meeting speech), 1 window woke it at 0.5. It was a loud, isolated window that may itself have been a "Hey Maya" attempt.

### Synthetic held-out voices

Synthetic held-out voices (14 voices: Kokoro, macOS `say`, VieNeu), 976 clips, in a far-field living room at threshold 0.5:

| condition | Hey | Hi | Hello | Maya Maya | all |
|---|---|---|---|---|---|
| quiet room | 68 % | 71 % | 81 % | 80 % | 74 % |
| TV 10 dB | 32 % | 38 % | 44 % | 52 % | 40 % |
| TV 5 dB | 22 % | 22 % | 25 % | 35 % | 25 % |
| TV 0 dB | 7 % | 9 % | 8 % | 16 % | 9 % |

The macOS Daniel voice and the Vietnamese-spelled macOS Linh voice are almost never detected. The other voices score 80 to 99 % in a quiet room.

### False wakes per hour

34.9 h of held-out audio, patience 2:

| threshold | 0.3 | 0.4 | **0.5** | 0.6 | 0.7 |
|---|---|---|---|---|---|
| FA / h | 1.15 | 0.98 | **0.75** | 0.69 | 0.52 |

At 0.5, false wakes per hour break down by source as follows:

| source | FA / h |
|---|---|
| English openWakeWord validation set | 1.8 |
| music | 0.5 |
| room noise | 0.5 |
| TV | 0.33 |
| Vietnamese FLEURS / YouTube, noisy | about 0.3 |
| Vietnamese FLEURS / YouTube, clean | 0 to 0.4 |

The counts are small: 26 events at 0.5.

### Look-alikes

Look-alikes: the share of held-out-voice clips, alone, that wake it at 0.5.

- **Never:** "Hey mama", "Hello mama" (Vietnamese voice), "Hey ma", "Hey mayor", "Maya" alone, "Hey Mia", "Hey man", "Mama mia", "Hey Alexa/Siri", "Okay Google", "Mai à", "Mai mốt", "Hây ma ma".
- **Sometimes:** "Hey, my eye" 25 %, "My oh my" 25 %, "Hay vậy à" 25 %, "Mày à" 8 %, "Hello mama" (English voice) 6 %.

## How it was trained

The scripts are in `../maya/`; `RUN.md` gives the order. The recipe follows the Arion heads (`README_arion_wakeword.md`).

**Positives:**
- TTS:
  - Kokoro: 28 English voices.
  - macOS `say`: 21 English voices plus Linh.
  - VieNeu: 25 Vietnamese voices reading English and Vietnamese spellings, screened with PhoWhisper.
  - Augmented for a far-field room: RT60 0.15–0.8 s, phrase RMS 0.002–0.06, room tone, fan and 50 Hz hum, a TV playing music or speech, MUSAN noise.
- Half of each batch: 24 owner recordings through the R1, each augmented 240×.

**Negatives:**
- TTS look-alikes and everyday English/Vietnamese home speech.
- Real R1 windows: room noise and the owner's own meeting speech.
- Indoor noise and TV streams.
- From the Arion set: Vietnamese speech (FLEURS, VLSP, YouTube ASR, about 47 h), music, MUSAN, and openWakeWord's ACAV100M (YouTube) features.

**What changed after the first live test.** The owner's real "Hey Maya" through the R1 is transcribed as "Hey, Mia.", "Hey, may I?", "Hey mayor", "Hey, man.". The first model was trained to reject exactly those, so it never woke for him. They are now excluded from the negatives.

**Model:** Head(128), 40k steps. AdamW, negative weight ramped to 30×, hard-negative mining.

## Limits

- **One speaker.** Real recall is measured on one person's 13 clips. Other household members' voices are untested.
- **TV.** A TV talking at nearly the owner's loudness cuts recall sharply.
- **Low-frequency rumble.** Some windows from 2026-12-02, recorded with strong rumble (over half the energy below 300 Hz), scored 0. It is unclear whether they contained the phrase.
- **More data.** Recording more owner clips from more spots and noise conditions is the best way to improve the model.
