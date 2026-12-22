# PersonaPlexBench

Measures NVIDIA PersonaPlex on this Mac through soniqo/speech-swift (Swift/MLX), pinned to the revision that was
reviewed and measured. It reads WAV files and writes WAV files; it never plays audio or opens a microphone.

* `offline`: the whole question in, a reply out (`respond`); prints generation time per step.
* `realtime`: the question written into the model's ring buffer 80 ms at a time at wall-clock pace (`respondRealtime`),
  as a microphone would; one JSON line per clip with step-time percentiles, lag behind real time, memory, and a
  `.times.json` file with every frame's time.

Results, conditions and how to build and run it: [docs/PERSONAPLEX_EVALUATION.md](../../../docs/PERSONAPLEX_EVALUATION.md).
`sliding-window.patch` is the bounded-context experiment described there (applies to the speech-swift checkout).
Not part of Friday.app; the weights (CC-BY-NC-4.0) are downloaded by whoever runs it.
