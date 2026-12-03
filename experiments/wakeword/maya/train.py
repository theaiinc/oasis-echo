"""Train the "Hey Maya" head (16x96 openWakeWord embeddings -> score) and export ONNX.
Same model and recipe as the Arion heads (../arion/train.py), on the Maya features plus the Arion long negatives.

usage: train.py [--hidden 64] [--steps 40000] [--tag hey_maya_h64]
"""
import os, sys, glob, argparse, time
import numpy as np
import torch, torch.nn as nn
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "arion"))
from train import Head, score, count_fa, windows, FRAME_S

ROOT = "/Volumes/Data/dev/wakeword-maya"; FE = f"{ROOT}/feats"
ARION = "/Volumes/Data/dev/wakeword-arion"; AFE = f"{ARION}/feats"
torch.set_num_threads(int(os.environ.get("THREADS", "6")))


def acav():
    mm = np.memmap(f"{ARION}/data/acav_part.npy", dtype=np.float16, mode="r", offset=128)
    n = len(mm) // (16 * 96)
    return mm[: n * 16 * 96].reshape(n, 16, 96)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--hidden", type=int, default=64); ap.add_argument("--steps", type=int, default=40000)
    ap.add_argument("--tag", default=""); ap.add_argument("--max_neg_w", type=float, default=30.0)
    ap.add_argument("--drop", type=float, default=0.3); ap.add_argument("--noise", type=float, default=0.1)
    ap.add_argument("--wd", type=float, default=1e-2); ap.add_argument("--fa_target", type=float, default=0.3)
    ap.add_argument("--real", type=float, default=0.0, help="share of positives from Steve's real R1 recordings (0-1)")
    ap.add_argument("--negtts", default="neg_tts_train")
    a = ap.parse_args()
    tag = a.tag or f"hey_maya_h{a.hidden}"
    rng = np.random.default_rng(0); torch.manual_seed(0)

    P = np.load(f"{FE}/pos_train.npy").astype(np.float32)
    Pv = np.load(f"{FE}/pos_val.npy").astype(np.float32)
    NT = np.load(f"{FE}/{a.negtts}.npy", mmap_mode="r")
    PR = np.load(f"{FE}/pos_real_train.npy").astype(np.float32) if a.real > 0 else None
    NR = np.load(f"{FE}/neg_real_train.npy").astype(np.float32) if a.real > 0 else None
    n_real = int(round(192 * a.real))
    streams, val_streams = {}, {}
    for nm, path in [("room", f"{FE}/stream_room_train.npy"), ("tv", f"{FE}/stream_tv_train.npy"),
                     ("fleurs", f"{AFE}/stream_fleurs_train.npy"), ("music", f"{AFE}/stream_music_train.npy"),
                     ("musan", f"{AFE}/stream_musan_train.npy")]:
        s = np.load(path); cut = int(len(s) * 0.85)
        streams[nm] = windows(s[:cut]); val_streams[nm] = s[cut:]
    vi = [np.load(f) for f in sorted(glob.glob(f"{AFE}/stream_yt_*.npy")) + sorted(glob.glob(f"{AFE}/stream_vlsp_*.npy"))]
    streams["vi_speech"] = windows(np.concatenate(vi))
    val_streams["fleurs_val"] = np.load(f"{AFE}/valstream_fleurs_val.npy")
    val_streams["vlsp_val"] = np.load(f"{AFE}/valstream_vlsp_00004.npy")
    A = acav(); nA = len(A); a_val = np.arange(nA - 60000, nA); a_tr = nA - 60000
    print(f"pos {len(P)} posval {len(Pv)} negtts {len(NT)} acav {nA}", {k: len(v) for k, v in streams.items()}, flush=True)

    model = Head(a.hidden, a.drop)
    opt = torch.optim.AdamW(model.parameters(), lr=1e-3, weight_decay=a.wd)
    sched = torch.optim.lr_scheduler.OneCycleLR(opt, max_lr=1e-3, total_steps=a.steps, pct_start=0.1)
    bce = nn.BCELoss(reduction="none")
    hard = np.zeros((0, 16, 96), np.float32)
    s_names = list(streams)
    K = {"vi_speech": 192, "fleurs": 64, "room": 64, "tv": 96}

    def batch():
        xs = [P[rng.integers(len(P), size=192 - n_real)]]
        if n_real:
            xs.append(PR[rng.integers(len(PR), size=n_real)])
        xs.append(np.asarray(NT[np.sort(rng.integers(len(NT), size=192))], np.float32))
        for nm in s_names:
            w = streams[nm]
            xs.append(np.asarray(w[rng.integers(len(w), size=K.get(nm, 32))], np.float32))
        xs.append(np.asarray(A[np.sort(rng.integers(a_tr, size=320))], np.float32))  # YouTube audio: TV / video
        if NR is not None:
            xs.append(NR[rng.integers(len(NR), size=96)])  # real R1 room and meeting audio
        if len(hard):
            xs.append(hard[rng.integers(len(hard), size=128)])
        X = np.concatenate(xs)
        y = np.zeros(len(X), np.float32); y[:192] = 1
        if a.noise:
            X = X + np.random.default_rng(rng.integers(1 << 30)).normal(0, a.noise, X.shape).astype(np.float32) * X.std()
        return torch.from_numpy(X), torch.from_numpy(y)

    def mine():
        cands = [np.asarray(NT[np.sort(rng.choice(len(NT), size=min(80000, len(NT)), replace=False))], np.float32),
                 np.asarray(A[np.sort(rng.choice(a_tr, size=150000, replace=False))], np.float32)]
        for nm in s_names:
            w = streams[nm]; k = 150000 if nm == "vi_speech" else 40000
            cands.append(np.asarray(w[np.sort(rng.choice(len(w), size=min(k, len(w)), replace=False))], np.float32))
        if NR is not None:
            cands.append(NR)
        C = np.concatenate(cands); s = score(model, C); top = np.argsort(-s)[:8000]
        return C[top], float(s[top[-1]])

    def validate():
        ps = score(model, Pv)
        vs = {nm: score(model, windows(s)) for nm, s in val_streams.items()}
        av = score(model, np.asarray(A[a_val], np.float32))
        hours = sum(len(v) for v in vs.values()) * FRAME_S / 3600 + len(a_val) * FRAME_S / 3600
        res = {}
        for thr in (0.1, 0.2, 0.3, 0.5, 0.7, 0.9):
            fa = sum(count_fa(v, thr, patience=2) for v in vs.values()) + count_fa(av, thr, patience=2)
            res[thr] = (round(float((ps >= thr).mean()), 4), round(fa / hours, 3))
        return res, hours

    t0 = time.time(); best = None
    for step in range(1, a.steps + 1):
        X, y = batch()
        p = model(X)[:, 0].clamp(1e-6, 1 - 1e-6)
        wneg = 1 + (a.max_neg_w - 1) * min(1.0, step / (0.6 * a.steps))
        w = torch.where(y > 0, torch.ones_like(y), torch.full_like(y, wneg))
        loss = (bce(p, y) * w).sum() / w.sum()
        opt.zero_grad(); loss.backward(); opt.step(); sched.step()
        if step % 3000 == 0 and step >= 6000:
            hard, hthr = mine(); print(f"  mined {len(hard)} hard negatives (min score {hthr:.3f})", flush=True)
        if step % 2500 == 0 or step == a.steps:
            res, hours = validate()
            ok = [(r, thr) for thr, (r, fa) in res.items() if fa <= a.fa_target]
            m = max(ok) if ok else (0, None)
            print(f"step {step} loss {loss.item():.4f} wneg {wneg:.1f} t={time.time()-t0:.0f}s val({hours:.1f}h) {res} sel={m}", flush=True)
            if step >= a.steps * 0.5 and (best is None or m[0] >= best[0]):
                best = (m[0], step); torch.save(model.state_dict(), f"{ROOT}/ckpt_{tag}.pt")
    print("best", best)
    model.load_state_dict(torch.load(f"{ROOT}/ckpt_{tag}.pt")); model.eval()
    onnx_path = f"{ROOT}/out/{tag}.onnx"
    torch.onnx.export(model, torch.zeros(1, 16, 96), onnx_path, input_names=["input"], output_names=["output"],
                      dynamic_axes={"input": {0: "batch"}, "output": {0: "batch"}}, opset_version=13, dynamo=False)
    print("exported", onnx_path, os.path.getsize(onnx_path))


if __name__ == "__main__":
    main()
