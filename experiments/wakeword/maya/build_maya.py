"""openWakeWord features for "Hey Maya" (+ "Hi Maya", "Hello Maya", "Maya Maya") on the Phicomm R1.

usage: build_maya.py train|eval      (Arion venv: /Volumes/Data/dev/wakeword-arion/venv/bin/python)

feats/pos_{train,val}.npy (+ _groups)  end-aligned 16x96 windows of room-augmented positives
feats/neg_tts_train.npy                every 16x96 window of augmented look-alike / everyday-speech TTS
feats/stream_room_train.npy            (F,96) indoor noise + TV (music, Vietnamese speech) stream
feats/evpos_<cond>.npy + evpos_meta.json   held-out-voice positives, 4 s clips, cond quiet|tv10|tv5|tv0
feats/evlook.npy + evlook_meta.json        held-out-voice look-alikes, alone, quiet room and 10 dB TV
feats/evstream_{room,tv,tts_neg}_test.npy  held-out negative streams
Long Vietnamese/English/music negatives are reused from the Arion feature set (/Volumes/Data/dev/wakeword-arion/feats).
"""
import os, sys, glob, json, unicodedata
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from room_aug import *
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "arion"))
from build_features import embed_clips, embed_long  # stock melspectrogram/embedding models

ROOT = "/Volumes/Data/dev/wakeword-maya"
TTS, OUT = f"{ROOT}/tts", f"{ROOT}/feats"
os.makedirs(OUT, exist_ok=True)
NFC = lambda s: unicodedata.normalize("NFC", s)
# Same held-out voices as the Arion heads, so no test voice is ever trained on.
TEST_VOICES = {NFC(v) for v in [
    "vi_Mỹ_Duyên", "vi_Đức_Trí", "vi_Ngọc_Trân", "vi_Quốc_Tuấn", "vi_Đoan_Trang", "say_Linh",
    "en_af_bella", "en_am_michael", "en_bf_emma", "en_bm_george", "say_Samantha", "say_Daniel", "say_Karen", "say_Rishi"]}
CLIP = 3 * SR
POS_AUGS = {"en": 12, "vi": 24}


def load_meta():
    rows = []
    for f in sorted(glob.glob(f"{TTS}/meta_*.jsonl")):
        for line in open(f):
            r = json.loads(line)
            if os.path.exists(f"{TTS}/{r['file']}"):
                r["voice"] = NFC(r["voice"]); r["test"] = r["voice"] in TEST_VOICES; rows.append(r)
    return rows


def place(utt, bg, end_pos, rng, snr, rms):
    """Wake phrase ending at end_pos over a background at `snr` dB, scaled so the phrase has RMS `rms`."""
    if len(utt) > end_pos:
        utt = utt[-end_pos:]
    y = np.zeros(len(bg), np.float32); y[end_pos - len(utt):end_pos] = utt
    ps = np.mean(utt ** 2) + 1e-12
    noise = bg * np.sqrt(ps / ((np.mean(bg ** 2) + 1e-12) * 10 ** (snr / 10)))
    x = (y + noise) * (rms / np.sqrt(ps))  # the phrase itself lands at RMS `rms`
    return (np.clip(x, -1, 1) * 32767).astype(np.int16)


def embed_chunked(clips_iter, last16=False, chunk=2000):
    out, buf = [], []
    for c in clips_iter:
        buf.append(c)
        if len(buf) == chunk:
            E = embed_clips(buf); out.append(E[:, -16:] if last16 else E); buf = []
            print("  embedded", sum(len(o) for o in out), flush=True)
    if buf:
        E = embed_clips(buf); out.append(E[:, -16:] if last16 else E)
    return np.concatenate(out)


def build_pos(rows, bgs, rng):
    items = [r for r in rows if r["kind"] == "pos" and not r["test"]]
    srcs = sorted({r["file"] for r in items})
    val_f = set(rng.choice(srcs, size=len(srcs) // 10, replace=False))
    order, groups = [], []

    def clips():
        for r in items:
            u = trim(load_wav(f"{TTS}/{r['file']}"))
            for _ in range(POS_AUGS[r["lang"]]):
                a = augment_room(u, rng)
                end = CLIP - int(rng.uniform(0.0, 0.35) * SR)
                snr = rng.uniform(25, 40) if rng.random() < 0.15 else rng.uniform(-3, 25)
                order.append(r["file"] in val_f); groups.append(r["group"])
                yield place(a, bgs.sample(CLIP), end, rng, snr, speech_rms(rng))
    E = embed_chunked(clips(), last16=True)
    val = np.array(order); g = np.array(groups)
    np.save(f"{OUT}/pos_train.npy", E[~val]); np.save(f"{OUT}/pos_val.npy", E[val])
    np.save(f"{OUT}/pos_train_groups.npy", g[~val]); np.save(f"{OUT}/pos_val_groups.npy", g[val])
    print("pos train", (~val).sum(), "val", val.sum(), flush=True)


def build_neg(rows, bgs, rng):
    from texts import NOT_NEGATIVE
    items = [r for r in rows if r["kind"] in ("look", "speech") and not r["test"] and r["text"] not in NOT_NEGATIVE]

    def clips():
        for r in items:
            u = trim(load_wav(f"{TTS}/{r['file']}"))
            for _ in range(6 if r["kind"] == "look" else 2):
                a = augment_room(u, rng, far_p=0.7)
                end = CLIP - int(rng.uniform(0.0, 0.6) * SR)
                snr = rng.uniform(25, 40) if rng.random() < 0.15 else rng.uniform(-3, 25)
                yield place(a, bgs.sample(CLIP), end, rng, snr, float(np.exp(rng.uniform(np.log(0.002), np.log(0.1)))))
    E = embed_chunked(clips())
    W = np.lib.stride_tricks.sliding_window_view(E, 16, axis=1).transpose(0, 1, 3, 2).reshape(-1, 16, 96)
    np.save(f"{OUT}/neg_tts_train.npy", W)
    print("neg tts windows", len(W), flush=True)


def noise_stream(bgs, hours, rng, tv_only=False):
    parts, tot = [], 0
    while tot < hours * 3600 * SR:
        n = int(rng.uniform(10, 40) * SR)
        x = bgs.tv(n) + rng.uniform(0.02, 0.3) * room_tone(n, rng) if tv_only else bgs.sample(n)
        parts.append(to_int16_rms(x, float(np.exp(rng.uniform(np.log(0.001), np.log(0.08)))))); tot += n
    return np.concatenate(parts)


def tts_speech_stream(arrs, bgs, rng):
    """Dense held-out-voice TTS (look-alikes + everyday speech) in a room, 0.2-1.5 s gaps, 5-30 dB SNR."""
    parts = []
    for a in arrs:
        x = augment_room(a, rng, far_p=0.7)
        n = len(x) + int(rng.uniform(0.2, 1.5) * SR)
        y = np.zeros(n, np.float32); y[:len(x)] = x
        bg = bgs.sample(n)
        z = y + bg * np.sqrt((np.mean(x ** 2) + 1e-12) / ((np.mean(bg ** 2) + 1e-12) * 10 ** (rng.uniform(5, 30) / 10)))
        parts.append(to_int16_rms(z, float(np.exp(rng.uniform(np.log(0.002), np.log(0.05))))))
    return np.concatenate(parts)


def save_stream(name, x16):
    if os.path.exists(f"{OUT}/{name}.npy"): return
    e = embed_long(x16); np.save(f"{OUT}/{name}.npy", e)
    print(name, f"{len(x16)/SR/3600:.2f} h", e.shape, flush=True)


CONDS = {"quiet": None, "tv10": 10, "tv5": 5, "tv0": 0}


def build_eval(rows, bgs, rng):
    pos = [r for r in rows if r["kind"] == "pos" and r["test"]]
    json.dump([{k: r[k] for k in ("file", "text", "group", "lang", "voice")} for r in pos],
              open(f"{OUT}/evpos_meta.json", "w"), ensure_ascii=False)
    for cname, snr in CONDS.items():
        if os.path.exists(f"{OUT}/evpos_{cname}.npy"): continue
        clips = []
        for r in pos:
            u = trim(load_wav(f"{TTS}/{r['file']}"))
            for rep in range(2):
                a = augment_room(u, rng)
                n = 4 * SR
                if snr is None:  # quiet room: room tone only, 20-35 dB below the phrase
                    bg, s = room_tone(n, rng), rng.uniform(20, 35)
                else:
                    bg, s = bgs.tv(n) + 0.1 * room_tone(n, rng), snr
                clips.append(place(a, bg, 3 * SR, rng, s, float(np.exp(rng.uniform(np.log(0.003), np.log(0.03))))))
        np.save(f"{OUT}/evpos_{cname}.npy", embed_clips(clips)); print("evpos", cname, len(clips), flush=True)
    look = [r for r in rows if r["kind"] == "look" and r["test"]]
    lm, clips = [], []
    for r in look:
        u = trim(load_wav(f"{TTS}/{r['file']}"))
        for snr in (None, 10):
            a = augment_room(u, rng)
            bg = room_tone(4 * SR, rng) if snr is None else bgs.tv(4 * SR)
            clips.append(place(a, bg, 3 * SR, rng, 30 if snr is None else snr, float(np.exp(rng.uniform(np.log(0.003), np.log(0.03))))))
            lm.append({"text": r["text"], "lang": r["lang"], "voice": r["voice"]})
    np.save(f"{OUT}/evlook.npy", embed_clips(clips)); json.dump(lm, open(f"{OUT}/evlook_meta.json", "w"), ensure_ascii=False)
    print("evlook", len(clips), flush=True)
    from texts import NOT_NEGATIVE
    neg = [trim(load_wav(f"{TTS}/{r['file']}")) for r in rows
           if r["kind"] in ("look", "speech") and r["test"] and r["text"] not in NOT_NEGATIVE]
    rng.shuffle(neg)
    save_stream("evstream_tts_neg_test", tts_speech_stream(neg * 3, bgs, rng))
    save_stream("evstream_room_test", noise_stream(bgs, 2.0, rng))
    save_stream("evstream_tv_test", noise_stream(bgs, 3.0, rng, tv_only=True))


if __name__ == "__main__":
    stage = sys.argv[1]
    rows = load_meta()
    print("clips", len(rows), "test", sum(r["test"] for r in rows), flush=True)
    if stage == "train":
        rng = np.random.default_rng(2611)
        speech = [trim(load_wav(f"{TTS}/{r['file']}")) for r in rows if r["kind"] == "speech" and not r["test"] and r["lang"] == "en"][:400]
        bgs = RoomBackgrounds("train", rng, tts_speech=[np.concatenate(speech[i:i + 20]) for i in range(0, len(speech), 20)])
        if not os.path.exists(f"{OUT}/pos_val.npy"): build_pos(rows, bgs, rng)
        if not os.path.exists(f"{OUT}/neg_tts_train.npy"): build_neg(rows, bgs, rng)
        save_stream("stream_room_train", noise_stream(bgs, 2.0, rng))
        save_stream("stream_tv_train", noise_stream(bgs, 2.0, rng, tv_only=True))
    else:
        rng = np.random.default_rng(4242)
        speech = [trim(load_wav(f"{TTS}/{r['file']}")) for r in rows if r["kind"] == "speech" and r["test"] and r["lang"] == "en"]
        bgs = RoomBackgrounds("test", rng, tts_speech=[np.concatenate(speech[i:i + 20]) for i in range(0, len(speech), 20)])
        build_eval(rows, bgs, rng)
    print(stage, "done", flush=True)
