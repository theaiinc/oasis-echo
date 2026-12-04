"""Write the Kokoro job list for gen_en.mjs and its meta file."""
import os, sys, json, random
sys.path.insert(0, os.path.dirname(__file__)); from jobs import *
jobs = []
meta = open(f"{OUT}/meta_kokoro.jsonl", "w")
for v in KOKORO:
    key = "en_" + v
    for rel, text, kind, group, sp in voice_jobs(key, "en", (0.85, 1.0, 1.15), random.Random(key)):
        jobs.append([rel, text, v, sp])
        meta.write(json.dumps({"file": rel, "text": text, "kind": kind, "group": group, "lang": "en", "voice": key}, ensure_ascii=False) + "\n")
json.dump(jobs, open(f"{OUT}/kokoro_jobs.json", "w"), ensure_ascii=False)
print(len(jobs), "kokoro jobs")
