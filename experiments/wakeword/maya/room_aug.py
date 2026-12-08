"""Indoor augmentation for the Phicomm R1: a far-field mic in a living room, quiet owner (RMS ~0.004-0.007),
fans, air conditioning, mains hum and a TV in the background. Builds on the Arion helpers (audio_aug.py)."""
import os, sys
import numpy as np
from scipy import signal

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "arion"))
from audio_aug import (SR, load_wav, trim, split_of, _colored, _band, _slow, Pool, parquet_audio, musan_noise,
                       mic_eq, speed, mix)

ARION = "/Volumes/Data/dev/wakeword-arion"


def room_rir(rng, far=True):
    """Living-room impulse response: RT60 0.15-0.8 s, early reflections, far-field direct-to-reverberant ratio."""
    rt60 = rng.uniform(0.15, 0.8)
    L = int(SR * min(rt60 * 1.1, 0.9))
    t = np.arange(L) / SR
    tail = rng.standard_normal(L) * np.exp(-6.9 * t / rt60)
    tail = _band(tail.astype(np.float32), 80, 7500)
    onset = int(rng.uniform(0.002, 0.012) * SR)  # reverberant field builds up after the direct sound
    tail[:onset] *= np.linspace(0, 1, onset) if onset else 1
    d = np.zeros(L, np.float32); d[0] = 1
    for _ in range(rng.integers(3, 9)):  # floor, ceiling, walls, table
        k = rng.integers(int(0.0015 * SR), int(0.025 * SR)); d[k] += rng.uniform(-0.6, 0.6)
    drr_db = rng.uniform(-4, 8) if far else rng.uniform(6, 15)
    e_d = (d ** 2).sum(); e_t = (tail ** 2).sum() + 1e-12
    h = d + tail * np.sqrt(e_d / (e_t * 10 ** (drr_db / 10)))
    return (h / np.sqrt((h ** 2).sum())).astype(np.float32)


def reverb(x, rng, far=True):
    return signal.fftconvolve(x, room_rir(rng, far))[: len(x) + int(0.1 * SR)].astype(np.float32)


def tv_eq(x, rng):
    """Small TV / laptop speaker: no bass, a presence bump."""
    return _band(x, rng.uniform(150, 350), rng.uniform(5000, 7500), order=2)


def room_tone(n, rng):
    x = 0.6 * _colored(n, rng, rng.uniform(0.8, 1.6))
    if rng.random() < 0.4:  # fan / air conditioner
        fan = _band(_colored(n, rng, rng.uniform(0.3, 1.0)), rng.uniform(80, 200), rng.uniform(2000, 6000))
        x = x + rng.uniform(0.5, 2.0) * fan * _slow(n, rng, 0.2, 0.1)
    if rng.random() < 0.3:  # mains hum (50 Hz in Vietnam) from a fridge or adapter
        t = np.arange(n) / SR
        x = x + rng.uniform(0.1, 0.6) * sum(np.sin(2 * np.pi * 50 * k * t + rng.uniform(0, 6)) / k for k in (1, 2, 3, 4))
    return (x / (np.std(x) + 1e-9)).astype(np.float32)


class RoomBackgrounds:
    """Background for a clip: room tone, plus sometimes a TV (music or speech) or a MUSAN household-type noise."""

    def __init__(self, split, rng, tts_speech=None):
        self.rng = rng
        self.musan = Pool(musan_noise(split))
        gt = "validation" if split == "train" else "test"
        self.music = Pool(list(parquet_audio(f"{ARION}/data/gtzan_{gt}-00000-of-00001.parquet")))
        fl = "train" if split == "train" else "test"
        self.babble = Pool(list(parquet_audio(f"{ARION}/data/fleurs_vi_{fl}.parquet", limit=300)))
        self.tts_speech = Pool(tts_speech) if tts_speech else None

    def tv(self, n):
        rng = self.rng
        r = rng.random()
        if r < 0.45:
            src = self.music.crop(n, rng)
        elif r < 0.8 or self.tts_speech is None:
            src = self.babble.crop(n, rng)
        else:
            src = self.tts_speech.crop(n, rng)
        return reverb(tv_eq(src, rng), rng)[:n]

    def sample(self, n):
        rng = self.rng
        x = room_tone(n, rng)
        r = rng.random()
        if r < 0.4:
            pass
        elif r < 0.75:
            x = rng.uniform(0.05, 0.5) * x + self.tv(n)
        else:
            x = rng.uniform(0.2, 1.0) * x + reverb(self.musan.crop(n, rng), rng)[:n]
        return (x / (np.std(x) + 1e-9)).astype(np.float32)


def augment_room(x, rng, far_p=0.85):
    """Speech as the R1 hears it: speed jitter, room reverb (mostly far field), mic EQ."""
    x = speed(x, rng, 0.88, 1.15)
    x = reverb(x, rng, far=rng.random() < far_p)
    if rng.random() < 0.7:
        x = mic_eq(x, rng)
    return x


def to_int16_rms(x, rms):
    """Scale to a target RMS (of full scale) and quantise like the R1's 16-bit PCM."""
    x = x * (rms / (np.sqrt(np.mean(x ** 2)) + 1e-12))
    return (np.clip(x, -1, 1) * 32767).astype(np.int16)


def speech_rms(rng):
    """Level of the wake phrase itself: the owner is quiet on the far-field array (~0.004-0.007), sometimes louder."""
    return float(np.exp(rng.uniform(np.log(0.002), np.log(0.06))))
