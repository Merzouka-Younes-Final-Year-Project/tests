"""Contention experiment timeline (diagram for the Contention & C-states experiment).

Renders the four observation windows of the contention experiment: workload
running alone at min freq, the target starting (contention), the target stopping
(C-states re-enabled for the target), and the recovery/kill phase. Kept short
to stay readable on paper.

Render with:
    python diagrams/contribution_contention.py
Requires the `graphviz` Python package and the Graphviz `dot` binary.
"""

import os

from graphviz import Digraph

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
OUTPUT_NAME = "contribution_contention"
OUTPUT_PATH = os.path.join(SCRIPT_DIR, OUTPUT_NAME)


def build() -> Digraph:
    g = Digraph("contention_timeline", format="png")
    g.attr(rankdir="LR", fontname="Helvetica", fontsize="11", nodesep="0.3", ranksep="0.45", dpi="200")
    g.attr(
        "node",
        shape="box",
        style="rounded,filled",
        fontname="Helvetica",
        fontsize="10",
        width="2.4",
        height="0.6",
    )
    g.attr("edge", color="#444444", arrowsize="0.6")

    g.node("w1", "start\\nworkload alone at min freq\\n(contention: none)", fillcolor="#e1f5fe")
    g.node(
        "w2",
        "start_target\\ntarget bursts at full freq\\n(contention: both run)",
        fillcolor="#fff3e0",
    )
    g.node(
        "w3",
        "stopped_target\\ntarget killed, C-states enabled\\n(contention: workload alone)",
        fillcolor="#f3e5f5",
    )
    g.node(
        "w4",
        "stopped_workload\\nworkload killed\\n(all idle)",
        fillcolor="#e8f5e9",
    )

    g.edge("w1", "w2")
    g.edge("w2", "w3")
    g.edge("w3", "w4")

    return g


if __name__ == "__main__":
    g = build()
    g.render(OUTPUT_PATH, cleanup=True)
    print(f"Rendered {OUTPUT_PATH}.png ({OUTPUT_NAME}.png in {SCRIPT_DIR})")