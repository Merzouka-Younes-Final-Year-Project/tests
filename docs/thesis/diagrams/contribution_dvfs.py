"""DVFS experiment timeline (diagram for the DVFS validation experiment).

Renders the validation-mode DVFS flow: long-lived workloads controlled via
SIGSTOP/SIGCONT, a registration baseline, and the high -> idle -> low cycle
that is repeated DVFS_RUNS times per experiment. Designed to stay readable
when printed on paper.

Render with:
    python diagrams/contribution_dvfs.py
Requires the `graphviz` Python package and the Graphviz `dot` binary.
"""

import os

from graphviz import Digraph

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
OUTPUT_NAME = "contribution_dvfs"
OUTPUT_PATH = os.path.join(SCRIPT_DIR, OUTPUT_NAME)


def build() -> Digraph:
    g = Digraph("dvfs_timeline", format="png")
    g.attr(rankdir="LR", fontname="Helvetica", fontsize="11", nodesep="0.25", ranksep="0.35", dpi="200")
    g.attr(
        "node",
        shape="box",
        style="rounded,filled",
        fontname="Helvetica",
        fontsize="10",
        width="2.2",
        height="0.6",
    )
    g.attr("edge", color="#444444", arrowsize="0.6")

    g.node("init", "Scaphandre starts\\n(sample interval = SETTLE x 4)", fillcolor="#f5f5f5")
    g.node("spawn", "Long-lived workload on\\nDVFS_HIGH_CPU + DVFS_LOW_CPU", fillcolor="#f5f5f5")
    g.node("register", "Registration baseline:\\nboth run (SETTLE x 8)", fillcolor="#e1f5fe")

    with g.subgraph(name="cluster_loop") as loop:
        loop.attr(label="DVFS_RUNS loop", style="rounded", fontsize="10", color="#888888")
        loop.node(
            "high",
            "High phase\\nDVFS_HIGH_CPU at max freq (SETTLE)\\nDVFS_LOW_CPU stopped",
            fillcolor="#fff3e0",
        )
        loop.node("idle", "Idle\\nboth stopped (SETTLE)", fillcolor="#eeeeee")
        loop.node(
            "low",
            "Low phase\\nDVFS_LOW_CPU at half freq (SETTLE x 2)\\nDVFS_HIGH_CPU stopped",
            fillcolor="#e8f5e9",
        )
        loop.edge("high", "idle")
        loop.edge("idle", "low")
        loop.edge("low", "high", style="dashed", label=" next run ")

    g.node("kill", "Workloads killed\\nextract + plots", fillcolor="#f5f5f5")

    for a, b in [("init", "spawn"), ("spawn", "register"), ("register", "high"),
                 ("low", "kill")]:
        g.edge(a, b)

    return g


if __name__ == "__main__":
    g = build()
    g.render(OUTPUT_PATH, cleanup=True)
    print(f"Rendered {OUTPUT_PATH}.png ({OUTPUT_NAME}.png in {SCRIPT_DIR})")