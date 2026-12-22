"""Step-by-step speed of Moshi (kyutai/moshiko-mlx-q4) on this Mac: every 80 ms frame = mimi encode + LM step + mimi decode."""
import json, sys, time
import numpy as np
import mlx.core as mx
import mlx.nn as nn
import rustymimi, sentencepiece, sphn
from huggingface_hub import hf_hub_download
from moshi_mlx import models, utils

repo = sys.argv[1] if len(sys.argv) > 1 else "kyutai/moshiko-mlx-q4"
bits = 4 if "q4" in repo else 8
infiles = sys.argv[2:]
cfg = models.config_v0_1()
model = models.Lm(cfg)
model.set_dtype(mx.bfloat16)
nn.quantize(model, bits=bits, group_size=32 if bits == 4 else 64)
t = time.time()
model.load_weights(hf_hub_download(repo, f"model.q{bits}.safetensors"), strict=True)
load_s = time.time() - t
tok = sentencepiece.SentencePieceProcessor(hf_hub_download(repo, "tokenizer_spm_32k_3.model"))
mimi = rustymimi.Tokenizer(hf_hub_download(repo, "tokenizer-e351c8d8-checkpoint125.safetensors"), num_codebooks=8)
t = time.time(); model.warmup(); warm_s = time.time() - t
print(json.dumps({"repo": repo, "load_s": round(load_s, 2), "warmup_s": round(warm_s, 2)}))
for path in infiles:
    pcm, _ = sphn.read(path, sample_rate=24000)
    pcm = pcm[0:1]
    steps = pcm.shape[-1] // 1920
    gen = models.LmGen(model=model, max_steps=steps + 5, text_sampler=utils.Sampler(top_k=25, temp=0.7),
                       audio_sampler=utils.Sampler(top_k=250, temp=0.8), check=False)
    times, text, out = [], [], []
    mx.metal.reset_peak_memory() if hasattr(mx, "metal") else None
    for i in range(steps):
        s = time.perf_counter()
        codes = mimi.encode_step(pcm[None, :, i * 1920:(i + 1) * 1920])
        codes = mx.array(codes).transpose(0, 2, 1)[:, :, :8]
        tt = gen.step(codes[0])[0].item()
        audio = gen.last_audio_tokens()
        if audio is not None:
            out.append(mimi.decode_step(np.array(audio[:, :, None]).astype(np.uint32)))
        times.append(time.perf_counter() - s)
        if tt not in (0, 3):
            text.append((round(i * 0.08, 2), tok.id_to_piece(tt).replace("▁", " ")))
    times = np.array(times[10:]) * 1000
    peak = mx.metal.get_peak_memory() / 1e9 if hasattr(mx, "metal") else None
    first_text = text[0][0] if text else None
    print(json.dumps({"file": path, "steps": steps, "step_ms_p50": round(float(np.percentile(times, 50)), 1),
        "p90": round(float(np.percentile(times, 90)), 1), "p99": round(float(np.percentile(times, 99)), 1), "max": round(float(times.max()), 1),
        "rtf": round(float(np.percentile(times, 50)) / 80, 3), "peak_gb": peak and round(peak, 2), "first_text_at_s": first_text,
        "text": "".join(p for _, p in text)}, ensure_ascii=False))
    if out:
        rustymimi.write_wav(path.replace(".wav", f".moshi-q{bits}.out.wav"), np.concatenate(out, axis=-1)[0, 0], sample_rate=24000)
