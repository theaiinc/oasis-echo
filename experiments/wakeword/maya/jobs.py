"""Shared job lists for the TTS generators. Every clip is tts/<kind>/<voicekey>_<idx>.wav, kind in pos|look|speech;
meta_<engine>.jsonl maps each file to its text, group and language."""
import random
from texts import *

OUT = "/Volumes/Data/dev/wakeword-maya/tts"
KOKORO = ["af_alloy", "af_aoede", "af_bella", "af_heart", "af_jessica", "af_kore", "af_nicole", "af_nova", "af_river",
          "af_sarah", "af_sky", "am_adam", "am_echo", "am_eric", "am_fenrir", "am_liam", "am_michael", "am_onyx",
          "am_puck", "am_santa", "bf_alice", "bf_emma", "bf_isabella", "bf_lily", "bm_daniel", "bm_fable",
          "bm_george", "bm_lewis"]
SAY_EN = ["Aman", "Daniel", "Eddy (English (UK))", "Eddy (English (US))", "Flo (English (UK))", "Flo (English (US))",
          "Fred", "Grandma (English (US))", "Grandpa (English (UK))", "Karen", "Kathy", "Moira", "Ralph",
          "Reed (English (US))", "Rishi", "Rocko (English (UK))", "Samantha", "Sandy (English (US))",
          "Shelley (English (UK))", "Tara", "Tessa"]


def say_slug(v):
    return v.split(" ")[0] + ("UK" if "UK" in v else "")


def voice_jobs(key, lang, speeds, rng):
    """[(rel, text, kind, group, speed)] for one voice. lang en|vi picks the phrase lists."""
    pos = EN_POS if lang == "en" else VI_POS
    look = EN_LOOKALIKE if lang == "en" else VI_LOOKALIKE + EN_LOOKALIKE[:8]
    speech = (rng.sample(EN_SPEECH, 14) if lang == "en" else rng.sample(VI_SPEECH, 16) + rng.sample(EN_SPEECH, 4))
    out = []
    i = 0
    for g, ts in pos.items():
        for t in ts:
            for s in speeds:
                out.append((f"pos/{key}_{i:03d}.wav", t, "pos", g, s)); i += 1
    for i, t in enumerate(look):
        out.append((f"look/{key}_{i:03d}.wav", t, "look", "look", rng.choice(speeds)))
    for i, t in enumerate(speech):
        out.append((f"speech/{key}_{i:03d}.wav", t, "speech", "speech", rng.choice(speeds)))
    return out
