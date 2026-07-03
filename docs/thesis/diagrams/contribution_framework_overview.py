"""Framework overview diagram (main figure for the validation chapter).

Renders the 5-step validation flow (isolation & noise reduction ->
baseline power recording -> workload generation -> power data collection ->
comparison & metric computation), structured after Bellal et al.'s Fig. 2
and adapted to our setup.

Render with:
    python diagrams/contribution_framework_overview.py
Requires the `graphviz` Python package and the Graphviz `dot` binary.
"""

import os

from graphviz import Digraph

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
OUTPUT_NAME = "contribution_framework_overview"
OUTPUT_PATH = os.path.join(SCRIPT_DIR, OUTPUT_NAME)


def build() -> Digraph:
    g = Digraph("validation_framework", format="png")
    g.attr(rankdir="LR", fontname="Helvetica", fontsize="11", nodesep="0.4", ranksep="0.6", dpi="200")
    g.attr(
        "node",
        shape="box",
        style="rounded,filled",
        fontname="Helvetica",
        fontsize="11",
        width="1.9",
        height="0.7",
    )
    g.attr("edge", color="#444444", arrowsize="0.7")

    steps = [
        ("isolation", "1. Isolation &\\nNoise Reduction", "#e1f5fe"),
        ("baseline", "2. Baseline\\nPower Recording", "#fff3e0"),
        ("workload", "3. Workload\\nGeneration", "#e8f5e9"),
        ("collection", "4. Power Data\\nCollection", "#f3e5f5"),
        ("comparison", "5. Comparison &\\nMetric Computation", "#fce4ec"),
    ]
    for name, label, fill in steps:
        g.node(name, label=label, fillcolor=fill)

    for i in range(len(steps) - 1):
        g.edge(steps[i][0], steps[i + 1][0])

    return g


if __name__ == "__main__":
    g = build()
    g.render(OUTPUT_PATH, cleanup=True)
    print(f"Rendered {OUTPUT_PATH}.png ({OUTPUT_NAME}.png in {SCRIPT_DIR})")