"""VieNeu-TTS voices reading the wake phrases with a Vietnamese accent.
Run with /Volumes/Data/dev/vieneu/venv/bin/python, cwd /Volumes/Data/dev/vieneu."""
import os, sys, json, random, numpy as np, soundfile as sf
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); from jobs import *
from vieneu import Vieneu
tts = Vieneu(mode="v3turbo", onnx_dir="models/turbo/onnx_int8", precision="int8", backbone_repo="models/turbo")
meta = open(f"{OUT}/meta_vi.jsonl", "a")
for voice in [v[1] for v in tts.list_preset_voices()]:
    key = "vi_" + voice.replace(" ", "_")
    for rel, text, kind, group, temp in voice_jobs(key, "vi", (0.7, 1.0), random.Random(key)):
        p = f"{OUT}/{rel}"
        if os.path.exists(p): continue
        os.makedirs(os.path.dirname(p), exist_ok=True)
        try:
            a = np.asarray(tts.infer(text, voice=voice, temperature=temp, apply_watermark=False)).squeeze()
        except Exception as e:
            print("ERR", voice, text, e, flush=True); continue
        sf.write(p, a, tts.sample_rate)
        meta.write(json.dumps({"file": rel, "text": text, "kind": kind, "group": group, "lang": "vi", "voice": key}, ensure_ascii=False) + "\n"); meta.flush()
    print("done voice", key, flush=True)
print("VI DONE")
