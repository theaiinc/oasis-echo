"""Features from real R1 recordings (2026-12-01): Steve's wake phrases and R1 room/meeting audio.

real/labels.json (made by hand from the capture session) lists positives with group and train/test split, and
negatives (windows the R1 sent before the session, split by time). Outputs in feats/:
  pos_real_train.npy (+_groups)   end-aligned 16x96 windows of augmented training recordings
  neg_real_train.npy              every 16x96 window of augmented training negatives
  evreal_pos.npy + evreal_pos_meta.json   held-out recordings as-is, each padded like the bridge pads it
  evreal_neg.npy                  held-out negative windows, padded the same way
"""
import os, sys, json
import numpy as np
from scipy import signal
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from room_aug import *
from build_maya import embed_clips, ROOT, OUT, CLIP

R = f"{ROOT}/real"
L = json.load(open(f"{R}/labels.json"))
rng = np.random.default_rng(1201)


def load(f):
    a, sr = __import__("soundfile").read(f"{R}/all/{f}", dtype="float32")
    return a


def speech_span(a):
    """(start, end) samples of the loudest stretch: frames above 35 % of the way from the noise floor to the peak."""
    fr = a[: len(a) // 320 * 320].reshape(-1, 320); r = np.sqrt((fr ** 2).mean(1))
    lo, hi = np.percentile(r, 10), r.max()
    on = np.flatnonzero(r > lo + 0.35 * (hi - lo))
    return on[0] * 320, (on[-1] + 1) * 320


def bridge_pad(a16):
    return np.concatenate([np.zeros(SR, np.int16), a16, np.zeros(SR, np.int16)])


def augment_real(a, noise_pool, bgs):
    """The recording (already R1 room + mic), varied: speed 0.94-1.06, gain, extra R1 ambience or TV, end jitter."""
    if rng.random() < 0.7:
        f = rng.uniform(0.94, 1.06); a = signal.resample(a, int(len(a) / f)).astype(np.float32)
    s, e = speech_span(a)
    utt = a[max(0, s - int(0.15 * SR)): min(len(a), e + int(0.1 * SR))]
    end = CLIP - int(rng.uniform(0.0, 0.35) * SR)
    bg = noise_pool[rng.integers(len(noise_pool))]
    bg = np.resize(bg, CLIP) * rng.uniform(0.5, 1.5)
    if rng.random() < 0.3:  # a TV on as well
        tv = bgs.tv(CLIP); bg = bg + tv * (np.std(utt) / (np.std(tv) + 1e-9)) * 10 ** (-rng.uniform(3, 20) / 20)
    y = bg.copy(); y[max(0, end - len(utt)):end] += utt[-end:]
    y *= np.exp(rng.uniform(np.log(0.5), np.log(2.5)))
    return (np.clip(y, -1, 1) * 32767).astype(np.int16)


if __name__ == "__main__":
    bgs = RoomBackgrounds("train", rng)
    tr_neg = [load(n["file"]) for n in L["neg"] if n["split"] == "train"]
    # quiet ambient windows are the R1's own room noise: use them as backgrounds
    noise_pool = [a for a in tr_neg if np.sqrt(np.mean(a ** 2)) < 0.004]
    print("noise pool", len(noise_pool), flush=True)
    pos = [p for p in L["pos"] if p["split"] == "train"]
    clips, groups = [], []
    for p in pos:
        a = load(p["file"])
        for _ in range(240):
            clips.append(augment_real(a, noise_pool, bgs)); groups.append(p["group"])
    E = embed_clips(clips)[:, -16:]
    np.save(f"{OUT}/pos_real_train.npy", E); np.save(f"{OUT}/pos_real_train_groups.npy", np.array(groups))
    print("pos_real", E.shape, flush=True)
    nclips = []
    for a in tr_neg:
        for _ in range(8):
            g = np.exp(rng.uniform(np.log(0.5), np.log(2.5)))
            nclips.append(bridge_pad((np.clip(a * g, -1, 1) * 32767).astype(np.int16)))
    E = embed_clips(nclips)
    W = np.lib.stride_tricks.sliding_window_view(E, 16, axis=1).transpose(0, 1, 3, 2).reshape(-1, 16, 96)
    np.save(f"{OUT}/neg_real_train.npy", W); print("neg_real windows", len(W), flush=True)
    te = [p for p in L["pos"] if p["split"] == "test"]
    np.save(f"{OUT}/evreal_pos.npy", embed_clips([bridge_pad((load(p["file"]) * 32767).astype(np.int16)) for p in te]))
    json.dump(te, open(f"{OUT}/evreal_pos_meta.json", "w"), ensure_ascii=False)
    tn = [n for n in L["neg"] if n["split"] == "test"]
    np.save(f"{OUT}/evreal_neg.npy", embed_clips([bridge_pad((load(n["file"]) * 32767).astype(np.int16)) for n in tn]))
    print("eval real", len(te), "pos", len(tn), "neg", flush=True)
