"""The two-stage wake word's numbers for docs/WAKE_WORD_BENCHMARK.md, from `lab.stage2 bench`'s results.

The verifier's threshold is chosen on the validation sets only (pos-val-*, neg-val-*): the strictest one whose pooled
validation recall stays within `--max-drop` points of the first stage alone, at the app's balanced first-stage threshold.
Everything reported for the test sets uses that choice; nothing is tuned on them.

    uv run python -m lab.stage2_report --name verifier-r1 [--svg ../../docs/assets/wake-word-det.svg]
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RESULTS = ROOT / "runs" / "results"

BALANCED = 0.98          # the app's default sensitivity (Settings ▸ General ▸ Sensitivity, middle)
POSITIVE_VAL = ["pos-val-clean", "pos-val-far", "pos-val-music", "pos-val-quiet"]
NEGATIVE_VAL = ["neg-val-clean", "neg-val-loud", "neg-val-quiet", "self-val-clean", "self-val-loud"]
POSITIVE_TEST = ["pos-test-clean", "pos-test-quiet", "pos-test-loud", "pos-test-far", "pos-test-fast", "pos-test-slow",
                 "pos-test-whisper", "pos-test-noise", "pos-test-music", "pos-test-babble"]
POSITIVE_OOD = ["pos-ood-clean", "pos-ood-quiet", "pos-ood-far", "pos-ood-fast", "pos-ood-noise", "pos-ood-music"]
LOOKALIKES = ["neg-test+ood-clean", "neg-test+ood-quiet", "neg-test+ood-loud",
              "neg-extra-test+ood-clean", "neg-extra-test+ood-quiet", "neg-extra-test+ood-loud"]
SELF = ["self-test+ood-clean", "self-test+ood-loud"]
STREAMS = ["stream-speech-es", "stream-tv-es", "stream-speech-en", "stream-music", "stream-noise"]


def key(thr1: float, thr2: float | None) -> str:
    return f"{thr1}|{thr2}"


def pooled_recall(sets: dict, names: list[str], k: str) -> tuple[int, int]:
    hits = sum(sets[n][k]["hits"] for n in names if n in sets)
    clips = sum(sets[n][k]["clips"] for n in names if n in sets)
    return hits, clips


def events(sets: dict, names: list[str], k: str) -> tuple[int, float]:
    count = sum(sets[n][k]["events"] for n in names if n in sets)
    hours = sum(sets[n][k]["hours"] for n in names if n in sets)
    return count, hours


def choose(sets: dict, thr2s: list, max_drop: float) -> float | None:
    base_hits, clips = pooled_recall(sets, POSITIVE_VAL, key(BALANCED, None))
    best = None
    for thr2 in thr2s:
        if thr2 is None:
            continue
        hits, _ = pooled_recall(sets, POSITIVE_VAL, key(BALANCED, thr2))
        if 100 * (base_hits - hits) / clips <= max_drop:
            best = thr2 if best is None or thr2 > best else best
    return best


def det_svg(sets: dict, thr1s: list[float], thr2: float, path: Path) -> None:
    """Two DET panels (miss rate on the test positives against false activations per hour), one point per first-stage
    threshold, first stage alone and with the verifier: left, real speech/TV/music/noise (few events, so coarse); right,
    the look-alike words and sentences. Plain SVG (no plotting library)."""
    import math

    panel_w, h, left, bottom, top, right = 470, 400, 64, 62, 20, 16

    def curve(t2, negatives):
        points = []
        for t1 in thr1s:
            hits, clips = pooled_recall(sets, POSITIVE_TEST, key(t1, t2))
            count, hours = events(sets, negatives, key(t1, t2))
            points.append((t1, max(count, 0.5) / hours, 100 * (1 - hits / clips), count))
        return points

    curves = {name: (curve(None, names), curve(thr2, names)) for name, names in (("streams", STREAMS), ("lookalikes", LOOKALIKES))}
    y_hi = max(5.0, math.ceil(max(p[2] for one, two in curves.values() for p in one + two) / 5) * 5)
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {2 * panel_w} {h}" font-family="-apple-system, Helvetica, sans-serif" font-size="12">',
           f'<rect width="{2 * panel_w}" height="{h}" fill="white"/>']
    titles = {"streams": "15.1 h of real speech, TV, music and noise", "lookalikes": "9.6 h of look-alike words and sentences"}
    for panel, (name, (one, two)) in enumerate(curves.items()):
        x0 = panel * panel_w
        xs = [p[1] for p in one + two]
        x_lo, x_hi = 10 ** math.floor(math.log10(min(xs))), 10 ** math.ceil(math.log10(max(xs)))

        def X(v, x0=x0, x_lo=x_lo, x_hi=x_hi):
            return x0 + left + (math.log10(v) - math.log10(x_lo)) / (math.log10(x_hi) - math.log10(x_lo)) * (panel_w - left - right)

        def Y(v):
            return top + (1 - v / y_hi) * (h - top - bottom)

        decade = x_lo
        while decade <= x_hi * 1.001:
            for minor in range(1, 10):
                v = decade * minor
                if v > x_hi * 1.001:
                    break
                out.append(f'<line x1="{X(v):.1f}" y1="{top}" x2="{X(v):.1f}" y2="{h - bottom}" stroke="{"#d8d8d8" if minor == 1 else "#f0f0f0"}"/>')
            out.append(f'<text x="{X(decade):.1f}" y="{h - bottom + 16}" text-anchor="middle" fill="#555">{decade:g}</text>')
            decade *= 10
        for tick in range(0, int(y_hi) + 1, max(1, int(y_hi) // 5)):
            out.append(f'<line x1="{x0 + left}" y1="{Y(tick):.1f}" x2="{x0 + panel_w - right}" y2="{Y(tick):.1f}" stroke="#e5e5e5"/>')
            out.append(f'<text x="{x0 + left - 8}" y="{Y(tick) + 4:.1f}" text-anchor="end" fill="#555">{tick} %</text>')
        out.append(f'<text x="{x0 + (left + panel_w - right) / 2}" y="{h - 30}" text-anchor="middle" fill="#222">false activations per hour (log)</text>')
        out.append(f'<text x="{x0 + (left + panel_w - right) / 2}" y="{h - 12}" text-anchor="middle" fill="#666">{titles[name]}</text>')
        out.append(f'<text transform="translate({x0 + 16} {(top + h - bottom) / 2}) rotate(-90)" text-anchor="middle" fill="#222">missed "Jarvis" (test voices)</text>')
        for points, colour in ((one, "#8a8a8a"), (two, "#1f6feb")):
            out.append('<polyline fill="none" stroke="{}" stroke-width="2" points="{}"/>'.format(colour, " ".join(f"{X(p[1]):.1f},{Y(p[2]):.1f}" for p in points)))
            for p in points:
                out.append(f'<circle cx="{X(p[1]):.1f}" cy="{Y(p[2]):.1f}" r="3.5" fill="{colour}"><title>first stage ≥ {p[0]}: {p[3]} events, {p[2]:.2f} % missed</title></circle>')
    lx, ly = panel_w + left + 12, h - bottom - 58   # the empty lower-left corner of the right panel
    out.append(f'<rect x="{lx}" y="{ly}" width="222" height="44" fill="white" stroke="#ddd"/>')
    out.append(f'<line x1="{lx + 10}" y1="{ly + 14}" x2="{lx + 34}" y2="{ly + 14}" stroke="#8a8a8a" stroke-width="2"/><text x="{lx + 40}" y="{ly + 18}">first stage alone</text>')
    out.append(f'<line x1="{lx + 10}" y1="{ly + 32}" x2="{lx + 34}" y2="{ly + 32}" stroke="#1f6feb" stroke-width="2"/><text x="{lx + 40}" y="{ly + 36}">two stages (verifier ≥ {thr2})</text>')
    out.append("</svg>")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(out))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--name", default="verifier-r1")
    parser.add_argument("--max-drop", type=float, default=0.5, help="validation recall points the verifier may cost")
    parser.add_argument("--svg", type=Path)
    parser.add_argument("--thr2", type=float, help="report this verifier threshold instead of choosing one")
    args = parser.parse_args()
    data = json.loads((RESULTS / f"cascade-{args.name}.json").read_text())
    sets, thr1s, thr2s = data["sets"], data["thr1"], data["thr2"]
    thr2 = args.thr2 if args.thr2 is not None else choose(sets, thr2s, args.max_drop)
    print(f"verifier threshold chosen on validation: {thr2} (first stage at {BALANCED}, at most {args.max_drop} recall points lost)")

    def row(label, names, t1):
        for t2, tag in ((None, "stage 1"), (thr2, "2 stages")):
            k = key(t1, t2)
            if names[0].startswith("pos"):
                hits, clips = pooled_recall(sets, names, k)
                print(f"  {label:34s} {tag:8s} recall {100 * hits / clips:6.2f} % ({hits}/{clips})")
            else:
                count, hours = events(sets, names, k)
                clips = sum(sets[n][k]["clip_false_accepts"] for n in names if n in sets)
                print(f"  {label:34s} {tag:8s} {count:4d} events in {hours:6.2f} h = {count / hours:7.2f}/h ({clips} clips)")

    for t1 in (0.9995, BALANCED, 0.8):
        print(f"\nfirst stage ≥ {t1}")
        row("validation positives", POSITIVE_VAL, t1)
        row("validation negatives", NEGATIVE_VAL, t1)
        row("test positives (unseen voices)", POSITIVE_TEST, t1)
        row("ood positives (macOS say)", POSITIVE_OOD, t1)
        row("look-alike words and sentences", LOOKALIKES, t1)
        row("Friday's own voice", SELF, t1)
        for name in STREAMS:
            row(name, [name], t1)
        row("all real streams", STREAMS, t1)
    print("\nper test set at the balanced threshold:")
    for name in POSITIVE_TEST + POSITIVE_OOD + LOOKALIKES + SELF + STREAMS:
        a, b = sets[name][key(BALANCED, None)], sets[name][key(BALANCED, thr2)]
        if name.startswith("pos"):
            print(f"  {name:28s} {100 * a['recall']:6.2f} → {100 * b['recall']:6.2f} %   latency median {a['latency_ms']['median']:.0f} → {b['latency_ms']['median']:.0f} ms")
        else:
            print(f"  {name:28s} {a['events']:4d} → {b['events']:4d} events ({b['hours']:.2f} h)")
    if args.svg:
        det_svg(sets, thr1s, thr2, args.svg)
        print(f"→ {args.svg}")


if __name__ == "__main__":
    main()
