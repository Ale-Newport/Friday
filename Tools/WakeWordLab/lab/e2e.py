"""End-to-end voice latency of the running app, measured from audio with known word timings.

    uv run python -m lab.e2e prepare                          # clips in data/e2e/clips (word timings from the synthesiser)
    uv run python -m lab.e2e configure baseline|optimised     # writes Friday's settings (the app must be quit)
    uv run python -m lab.e2e run --label optimised [--repeat 3]
    uv run python -m lab.e2e report                           # docs/VOICE_LATENCY.md tables
    uv run python -m lab.e2e restore                          # puts the user's own settings back

Each clip is played into the app's microphone pipeline (`fridayctl --voice`, which starts the audio one second after
the `injected_at` instant it reports). The app reports the wall-clock instant of each stage (activation, listening,
end-of-utterance decision, transcript, response, first audio handed to the output, end of speaking), so:

    wake word end → activation             = activated_at − (injected_at + 1 + wake_end)
    activation → listening                 = listening_at − activated_at
    end of request → endpoint decision     = endpoint_at − (injected_at + 1 + command_end)
    endpoint → transcript                  = transcript_at − endpoint_at
    end of request → first audio           = first_audio_at − (injected_at + 1 + command_end)
    first audio → end of speaking          = speech_done_at − first_audio_at

"First audio" is when the first samples are handed to the output; the device adds its own latency (≈ 10–20 ms on the
built-in speakers, ≈ 150–250 ms on Bluetooth headphones), which no software can see.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import plistlib
import subprocess
import time
from pathlib import Path

import numpy as np
import soundfile as sf

from . import audio, synth

E2E = synth.ROOT / "data" / "e2e"
CTL = synth.REPO / "build" / "DerivedData" / "Build" / "Products" / "Debug" / "Friday.app" / "Contents" / "Helpers" / "fridayctl"
DOMAIN = "com.alejandro.friday"

# (name, wake voice, wake text, command voice, command text, gap)
CLIPS = [
    ("hora", "en-US-GuyNeural", "Jarvis,", "es-ES-ElviraNeural", "¿Qué hora es?", 0.15),
    ("calc", "en-US-GuyNeural", "Jarvis,", "es-ES-ElviraNeural", "¿Cuánto es diecisiete por veinticuatro?", 0.15),
    ("abre", "en-US-GuyNeural", "Jarvis,", "es-ES-ElviraNeural", "Abre Calculadora.", 0.15),
    ("cierra", "en-US-GuyNeural", "Jarvis,", "es-ES-ElviraNeural", "Cierra Calculadora.", 0.15),
    ("time", "en-US-GuyNeural", "Jarvis,", "en-US-JennyNeural", "What time is it?", 0.15),
    ("dia", "en-US-GuyNeural", "Hey Jarvis,", "es-ES-ElviraNeural", "¿Qué día es hoy?", 0.5),
    ("capital", "en-US-GuyNeural", "Jarvis,", "es-ES-ElviraNeural", "¿Cuál es la capital de Australia?", 0.15),
]
# The same requests with the name said the Spanish way, in the same breath (only the Spanish-aware engine is expected to hear these).
SPANISH_CLIPS = [
    ("es-hora", "es-ES-ElviraNeural", "Jarvis, ¿qué hora es?"),
    ("es-abre", "es-ES-ElviraNeural", "Jarvis, abre Calculadora."),
    ("es-cierra", "es-ES-ElviraNeural", "Jarvis, cierra Calculadora."),
    ("es-yarvis", "es-MX-JorgeNeural", "Yarvis, ¿qué día es hoy?"),
]


async def _speak(text: str, voice: str) -> synth.Synthesis:
    return await synth.edge_synthesize(text, voice)


def cmd_prepare(_: argparse.Namespace) -> None:
    (E2E / "clips").mkdir(parents=True, exist_ok=True)
    meta = {}
    for name, wv, wt, cv, ct, gap in CLIPS:
        wake = audio.trim_silence(asyncio.run(_speak(wt, wv)).samples)[0]
        command = audio.trim_silence(asyncio.run(_speak(ct, cv)).samples)[0]
        wake = audio.to_peak(wake, -6)
        command = audio.to_peak(command, -6)
        x = np.concatenate([wake, np.zeros(int(gap * audio.RATE), np.float32), command, np.zeros(int(0.1 * audio.RATE), np.float32)])
        wake_end = audio.speech_end(wake)
        command_end = (wake.size + int(gap * audio.RATE)) / audio.RATE + audio.speech_end(command)
        sf.write(str(E2E / "clips" / f"{name}.wav"), x, audio.RATE, subtype="PCM_16")
        meta[name] = {"wake_end": round(wake_end, 3), "command_end": round(command_end, 3), "text": f"{wt} {ct}"}
    for name, voice, text in SPANISH_CLIPS:
        s = asyncio.run(_speak(text, voice))
        x, cut = audio.trim_silence(s.samples)
        x = audio.to_peak(x, -6)
        shift = cut / audio.RATE
        meta[name] = {"wake_end": round(s.wake_end - shift, 3), "command_end": round(audio.speech_end(x), 3), "text": text}
        sf.write(str(E2E / "clips" / f"{name}.wav"), np.concatenate([x, np.zeros(int(0.1 * audio.RATE), np.float32)]), audio.RATE, subtype="PCM_16")
    (E2E / "clips.json").write_text(json.dumps(meta, indent=1, ensure_ascii=False))
    print(f"{len(meta)} clips")


def _read_defaults() -> dict:
    out = subprocess.run(["defaults", "export", DOMAIN, "-"], capture_output=True, check=True).stdout
    return plistlib.loads(out)


def _write_voice(settings: dict) -> None:
    data = json.dumps(settings, ensure_ascii=False).encode()
    subprocess.run(["defaults", "write", DOMAIN, "friday.voice.v1", "-data", data.hex()], check=True)


def cmd_configure(args: argparse.Namespace) -> None:
    backup = E2E / "friday-defaults-backup.plist"
    if not backup.exists():
        raise SystemExit("back up the settings first (defaults export com.alejandro.friday data/e2e/friday-defaults-backup.plist)")
    voice = json.loads(plistlib.loads(backup.read_bytes())["friday.voice.v1"].decode())
    voice["conversationMode"] = False          # each clip is one request (both configurations alike)
    if args.config == "baseline":
        # What Friday did before this work: sherpa-onnx at the user's sensitivity, every activation transcribed
        # to verify it, the full end-of-sentence silence, the online voice only after the whole phrase.
        voice.update(verifyWakeWord=True, verifyOnlyUncertain=False, adaptiveEndpointing=False, streamOnlineVoice=False, wakeWordDuringSpeech=False)
        engine = "sherpa-onnx"
    else:
        voice.update(verifyWakeWord=True, verifyOnlyUncertain=True, adaptiveEndpointing=True, streamOnlineVoice=True, wakeWordDuringSpeech=True)
        engine = "neural-jarvis"
    _write_voice(voice)
    subprocess.run(["defaults", "write", DOMAIN, "wakeWord.engineID", engine], check=True)
    print(f"configured {args.config}: engine {engine}")


def cmd_restore(_: argparse.Namespace) -> None:
    backup = E2E / "friday-defaults-backup.plist"
    original = plistlib.loads(backup.read_bytes())
    _write_voice(json.loads(original["friday.voice.v1"].decode()))
    for key in ("wakeWord.engineID", "wakeWord.sensitivity"):
        if key in original:
            value = original[key]
            kind = "-float" if isinstance(value, float) else "-string"
            subprocess.run(["defaults", "write", DOMAIN, key, kind, str(value)], check=True)
    print("restored the user's settings")


def cmd_run(args: argparse.Namespace) -> None:
    meta = json.loads((E2E / "clips.json").read_text())
    out = E2E / f"run-{args.label}.jsonl"
    names = [n for n in meta if (not args.only or n in args.only.split(","))]
    with out.open("a") as handle:
        for repeat in range(args.repeat):
            for name in names:
                path = E2E / "clips" / f"{name}.wav"
                started = time.time()
                result = subprocess.run([str(CTL), "--voice", str(path), "--json"], capture_output=True, text=True, timeout=200)
                try:
                    response = json.loads(result.stdout)
                except json.JSONDecodeError:
                    response = {"raw": result.stdout[-500:], "stderr": result.stderr[-500:]}
                row = {"label": args.label, "clip": name, "repeat": repeat, "meta": meta[name], "response": response, "wall": round(time.time() - started, 2)}
                handle.write(json.dumps(row, ensure_ascii=False) + "\n")
                handle.flush()
                summary = intervals(row)
                print(f"  {args.label} {name} #{repeat}: " + ", ".join(f"{k} {v}" for k, v in summary.items()), flush=True)
                time.sleep(args.pause)


def intervals(row: dict) -> dict:
    data = (row["response"].get("data") or {}) if isinstance(row["response"], dict) else {}
    lat = data.get("latency") or {}
    injected = data.get("injected_at")
    out = {"detected": bool(data.get("wake_word_detected")), "heard": data.get("heard")}
    if injected is None:
        return out
    base = injected + float(data.get("leading_silence", 1.0))
    wake_end = base + row["meta"]["wake_end"]
    command_end = base + row["meta"]["command_end"]

    def ms(a, b):
        return None if a is None or b is None else int(round((a - b) * 1000))

    out.update({
        "wake_to_activation_ms": ms(lat.get("activatedAt"), wake_end),
        "activation_to_listening_ms": ms(lat.get("listeningAt"), lat.get("activatedAt")),
        "verification_ms": lat.get("wakeVerificationMs"),
        "end_to_endpoint_ms": ms(lat.get("endpointAt"), command_end),
        "endpoint_to_transcript_ms": ms(lat.get("transcriptAt"), lat.get("endpointAt")),
        "end_to_response_ms": ms(lat.get("responseAt"), command_end),
        "end_to_first_audio_ms": ms(lat.get("firstAudioAt"), command_end),
        "first_audio_to_done_ms": ms(lat.get("speechDoneAt"), lat.get("firstAudioAt")),
        "quick_endpoint": lat.get("quickEndpoint"), "path": lat.get("path"),
    })
    return out


def cmd_report(_: argparse.Namespace) -> None:
    rows = []
    for path in sorted(E2E.glob("run-*.jsonl")):
        rows += [json.loads(line) for line in path.open() if line.strip()]
    keys = ["wake_to_activation_ms", "activation_to_listening_ms", "end_to_endpoint_ms", "endpoint_to_transcript_ms", "end_to_response_ms", "end_to_first_audio_ms", "first_audio_to_done_ms"]
    by_label: dict[str, list] = {}
    for row in rows:
        by_label.setdefault(row["label"], []).append(intervals(row))
    report = {}
    for label, items in by_label.items():
        report[label] = {"runs": len(items), "detected": sum(i["detected"] for i in items)}
        for key in keys:
            values = [i[key] for i in items if i.get(key) is not None]
            if values:
                report[label][key] = {"median": float(np.median(values)), "p95": float(np.percentile(values, 95)), "max": int(max(values)), "n": len(values)}
    (E2E / "report.json").write_text(json.dumps(report, indent=1))
    print(json.dumps(report, indent=1))


def main() -> None:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("prepare")
    c = sub.add_parser("configure")
    c.add_argument("config", choices=["baseline", "optimised"])
    r = sub.add_parser("run")
    r.add_argument("--label", required=True)
    r.add_argument("--repeat", type=int, default=3)
    r.add_argument("--only", default="")
    r.add_argument("--pause", type=float, default=2.5)
    sub.add_parser("report")
    sub.add_parser("restore")
    args = parser.parse_args()
    {"prepare": cmd_prepare, "configure": cmd_configure, "run": cmd_run, "report": cmd_report, "restore": cmd_restore}[args.command](args)


if __name__ == "__main__":
    main()
