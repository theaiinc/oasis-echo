"""macOS `say` voices (21 English + Vietnamese Linh) rendered to files only (never played aloud)."""
import os, sys, json, random, subprocess
sys.path.insert(0, os.path.dirname(__file__)); from jobs import *
meta = open(f"{OUT}/meta_say.jsonl", "a")
for v in SAY_EN + ["Linh"]:
    lang = "vi" if v == "Linh" else "en"
    key = "say_" + say_slug(v)
    for rel, text, kind, group, rate in voice_jobs(key, lang, (150, 185, 220), random.Random(key)):
        p = f"{OUT}/{rel}"
        if os.path.exists(p): continue
        os.makedirs(os.path.dirname(p), exist_ok=True)
        aiff = p[:-4] + ".aiff"
        subprocess.run(["say", "-v", v, "-r", str(rate), "-o", aiff, text], capture_output=True, check=True)
        subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-i", aiff, "-ar", "16000", "-ac", "1", p], check=True)
        os.remove(aiff)
        meta.write(json.dumps({"file": rel, "text": text, "kind": kind, "group": group, "lang": lang, "voice": key}, ensure_ascii=False) + "\n"); meta.flush()
    print("done", key, flush=True)
print("SAY DONE")
