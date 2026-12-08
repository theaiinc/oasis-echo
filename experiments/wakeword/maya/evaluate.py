"""Held-out evaluation of a Maya head, scored the way the bridge scores R1 wake windows (patience, 2 s refractory).

usage: evaluate.py model.onnx   (env PATIENCE=2, THRS=0.3,0.4,...)
Writes out/<model>_eval_p<PATIENCE>.json: recall per variant and condition, false wakes per hour per source,
look-alike acceptance rates.
"""
import sys, os, json, collections
import numpy as np, onnxruntime as ort
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "arion"))
from train import windows, count_fa, FRAME_S
ROOT = "/Volumes/Data/dev/wakeword-maya"; FE = f"{ROOT}/feats"
ARION = "/Volumes/Data/dev/wakeword-arion"; AFE = f"{ARION}/feats"
model = sys.argv[1]; PAT = int(os.environ.get("PATIENCE", "2"))
THR = [float(t) for t in os.environ.get("THRS", "0.1,0.2,0.3,0.4,0.5,0.6,0.7,0.8,0.9").split(",")]
so = ort.SessionOptions(); so.intra_op_num_threads = 4
sess = ort.InferenceSession(model, so)


def raw(W):
    return np.concatenate([sess.run(None, {"input": np.ascontiguousarray(W[i:i + 8192], dtype=np.float32)})[0][:, 0]
                           for i in range(0, len(W), 8192)])


def pat(S):  # min over the last PAT frames, as the bridge worker does
    for k in range(1, PAT):
        S = np.minimum(S, np.concatenate([np.zeros(S.shape[:-1] + (k,), S.dtype), S[..., :-k]], -1))
    return S


def clip_max(E):
    W = np.lib.stride_tricks.sliding_window_view(E.astype(np.float32), 16, axis=1).transpose(0, 1, 3, 2)
    return pat(raw(W.reshape(-1, 16, 96)).reshape(W.shape[0], W.shape[1])).max(1)


res = {"model": os.path.basename(model), "patience": PAT, "thresholds": THR, "recall": {}, "fa_per_hour": {}, "hours": {}, "lookalike": {}}
meta = json.load(open(f"{FE}/evpos_meta.json"))
groups = [m["group"] for m in meta for _ in range(2)]
langs = [m["lang"] for m in meta for _ in range(2)]
for cond in ["quiet", "tv10", "tv5", "tv0"]:
    s = clip_max(np.load(f"{FE}/evpos_{cond}.npy"))
    by = collections.defaultdict(list)
    for g, l, v in zip(groups, langs, s):
        by[g].append(v); by[f"{l} voices"].append(v); by["ALL"].append(v)
    res["recall"][cond] = {g: {"n": len(v), **{str(t): round(float(np.mean(np.array(v) >= t)), 4) for t in THR}} for g, v in by.items()}

streams = {
    "room_noise_test": f"{FE}/evstream_room_test.npy",
    "tv_test (music + Vietnamese speech through a TV speaker)": f"{FE}/evstream_tv_test.npy",
    "fleurs_vi_clean": f"{AFE}/evstream_fleurs_test_clean.npy",
    "fleurs_vi_noisy": f"{AFE}/evstream_fleurs_test_car.npy",
    "youtube_vi_clean": f"{AFE}/evstream_yt_test_clean.npy",
    "youtube_vi_noisy": f"{AFE}/evstream_yt_test_car.npy",
    "music_gtzan": f"{AFE}/evstream_music_test.npy",
    "musan_noise": f"{AFE}/evstream_musan_test.npy",
    "oww_validation_set_en": f"{ARION}/data/validation_set_features.npy",
    "STRESS tts_lookalikes_dense": f"{FE}/evstream_tts_neg_test.npy",
}
tot = collections.Counter(); H = 0
for nm, f in streams.items():
    s = pat(raw(windows(np.load(f).astype(np.float32)))); h = len(s) * FRAME_S / 3600
    res["hours"][nm] = round(h, 2)
    res["fa_per_hour"][nm] = {str(t): round(count_fa(s, t) / h, 3) for t in THR}
    if not nm.startswith("STRESS"):
        H += h
        for t in THR: tot[t] += count_fa(s, t)
res["hours"]["natural_total"] = round(H, 2)
res["fa_per_hour"]["natural_total"] = {str(t): round(tot[t] / H, 3) for t in THR}
res["fa_events"] = {str(t): tot[t] for t in THR}

# Steve's own held-out recordings through the R1 (real voice, real mic), and held-out real R1 windows
if os.path.exists(f"{FE}/evreal_pos.npy"):
    rm = json.load(open(f"{FE}/evreal_pos_meta.json"))
    s = clip_max(np.load(f"{FE}/evreal_pos.npy"))
    by = collections.defaultdict(list)
    for m, v in zip(rm, s): by[m["group"]].append(v); by["ALL"].append(v)
    res["recall"]["steve_r1"] = {g: {"n": len(v), **{str(t): round(float(np.mean(np.array(v) >= t)), 4) for t in THR}} for g, v in by.items()}
    res["steve_r1_scores"] = {m["file"]: round(float(v), 3) for m, v in zip(rm, s)}
    s = clip_max(np.load(f"{FE}/evreal_neg.npy"))
    res["real_r1_negative_windows"] = {"n": len(s), **{str(t): int((s >= t).sum()) for t in THR}}
lm = json.load(open(f"{FE}/evlook_meta.json"))
s = clip_max(np.load(f"{FE}/evlook.npy"))
by = collections.defaultdict(list)
for m, v in zip(lm, s): by[f'{m["lang"]}: {m["text"]}'].append(v)
res["lookalike"] = {k: {"n": len(v), **{str(t): round(float(np.mean(np.array(v) >= t)), 3) for t in THR}} for k, v in sorted(by.items())}
out = f"{ROOT}/out/{os.path.basename(model)[:-5]}_eval_p{PAT}.json"
json.dump(res, open(out, "w"), indent=1, ensure_ascii=False)
print("wrote", out)
for t in THR:
    real = f" steve {res['recall']['steve_r1']['ALL'][str(t)]:.3f} real-neg-hits {res['real_r1_negative_windows'][str(t)]}" if "steve_r1" in res["recall"] else ""
    print(f"thr {t}:{real} recall quiet {res['recall']['quiet']['ALL'][str(t)]:.3f} tv5 {res['recall']['tv5']['ALL'][str(t)]:.3f}  FA/h {res['fa_per_hour']['natural_total'][str(t)]}")
