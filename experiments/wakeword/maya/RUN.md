# Hey Maya wake word: how to rebuild

Run everything with `/Volumes/Data/dev/wakeword-arion/venv/bin/python` (VieNeu: `/Volumes/Data/dev/vieneu/venv/bin/python`, cwd `/Volumes/Data/dev/vieneu`). Data lives in `/Volumes/Data/dev/wakeword-maya`; the long negatives come from `/Volumes/Data/dev/wakeword-arion`.

1. Generate the TTS clips. Run all three at once:
   - `python kokoro_jobs.py && node gen_en.mjs tts/kokoro_jobs.json` (run from `~/echo-hosted`)
   - `python gen_say.py`
   - `gen_vi.py` (VieNeu)
2. `python filter_vi.py`: PhoWhisper screens the VieNeu positives.
3. `python build_maya.py train` and `python build_maya.py eval`
4. Real R1 recordings:
   - Copy the bridge's `R1_WAKE_CAPTURE_DIR` windows to `real/all/`.
   - Label them in `real/labels.json`: `pos` entries have file, group and train/test split; `neg` entries are windows from before the session.
   - Run `python build_real.py`.
5. `THREADS=5 python train.py --hidden 128 --real 0.5 --tag hey_maya2_h128`
6. `python evaluate.py out/hey_maya2_h128.onnx` (patience 2)
