"""Drop VieNeu positives that PhoWhisper says are not the phrase (the TTS sometimes rambles or swallows words).
Rejected files move to tts/rejected/; run before build_maya.py."""
import glob, sys, os, json, re, numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from room_aug import load_wav
from faster_whisper import WhisperModel
p = glob.glob(os.path.expanduser("~/.cache/huggingface/hub/models--diepho--PhoWhisper-small-ct2/snapshots/*/"))[0]
m = WhisperModel(p, device="cpu", compute_type="int8", cpu_threads=3)
ROOT = "/Volumes/Data/dev/wakeword-maya/tts"; z = np.zeros(16000, np.float32)
rej, keep = {}, 0
for f in sorted(glob.glob(f"{ROOT}/pos/vi_*.wav")):
    a = load_wav(f)
    segs, _ = m.transcribe(np.concatenate([z, a, z]), language="vi", beam_size=5, condition_on_previous_text=False, without_timestamps=True)
    t = " ".join(s.text for s in segs).lower().strip()
    words = re.findall(r"\w+", t)
    ok = 1 <= len(words) <= 6 and len(a) / 16000 < 2.5 and re.search(r"m(a|ai|ay|ây|ia|ya)", t) is not None
    if not ok:
        rej[os.path.basename(f)] = t
        os.makedirs(f"{ROOT}/rejected", exist_ok=True); os.rename(f, f"{ROOT}/rejected/{os.path.basename(f)}")
    else:
        keep += 1
json.dump(rej, open(f"{ROOT}/rejected.json", "w"), ensure_ascii=False, indent=1)
print("kept", keep, "rejected", len(rej))
