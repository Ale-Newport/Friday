"""Merges classifiers that read the same input into one ONNX graph whose output is the mean of their scores.

    uv run python -m lab.merge --out jarvis-ens-r3 jarvis-dnn-r3 jarvis-core-r3
"""

from __future__ import annotations

import argparse
import json

import onnx
from onnx import compose, helper

from .train import MODELS


def merge(names: list[str], out: str) -> None:
    graphs = []
    for i, name in enumerate(names):
        model = onnx.load(str(MODELS / f"{name}.onnx"))
        prefixed = compose.add_prefix(model, f"m{i}_")
        graphs.append(prefixed.graph)
    nodes, initializers, outputs = [], [], []
    for i, graph in enumerate(graphs):
        for node in graph.node:
            node.input[:] = ["x" if value == f"m{i}_x" else value for value in node.input]
            nodes.append(node)
        initializers += list(graph.initializer)
        outputs.append(graph.output[0].name)
    nodes.append(helper.make_node("Mean", outputs, ["score"]))
    first = onnx.load(str(MODELS / f"{names[0]}.onnx"))
    graph = helper.make_graph(nodes, out, [first.graph.input[0]], [first.graph.output[0]], initializers)
    model = helper.make_model(graph, opset_imports=first.opset_import, producer_name="friday-wakeword-lab")
    model.ir_version = first.ir_version
    onnx.checker.check_model(model)
    onnx.save(model, str(MODELS / f"{out}.onnx"))
    card = json.loads((MODELS / f"{names[0]}.json").read_text())
    card.update(arch="ensemble(" + "+".join(names) + ")", members=names,
                params=sum(json.loads((MODELS / f"{n}.json").read_text()).get("params", 0) for n in names))
    (MODELS / f"{out}.json").write_text(json.dumps(card, indent=1))
    print(f"merged {names} → {out}.onnx")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", required=True)
    parser.add_argument("names", nargs="+")
    args = parser.parse_args()
    merge(args.names, args.out)


if __name__ == "__main__":
    main()
