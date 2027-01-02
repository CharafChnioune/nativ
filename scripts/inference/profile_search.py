#!/usr/bin/env python3
"""Aggregate Instruments Time Profiler samples for just the launched KnowledgeMatrix benchmark."""
import argparse
from collections import Counter
import json
from pathlib import Path
import xml.etree.ElementTree as ET


def samples(xml, binary):
    tree = ET.parse(xml)
    nodes = {e.get("id"):e for e in tree.iter() if e.get("id")}

    def resolve(node):
        return nodes[node.get("ref")] if "ref" in node.attrib else node

    leaves = Counter()
    total = 0
    for trace in tree.iter("row"):
        if trace.find("tagged-backtrace") is None:
            continue
        stack = [resolve(frame) for frame in resolve(trace.find("tagged-backtrace"))]
        if not stack or not any("KnowledgeMatrix.top" in frame.get("name","") for frame in stack):
            continue
        total += 1
        leaf = stack[0].find("binary")
        name = resolve(leaf).get("name") if leaf is not None else "unknown"
        leaves["benchmark" if name == binary else name] += 1
    if not total:
        raise ValueError("No symbolicated KnowledgeMatrix.top samples in this recording")
    return dict(inclusive_samples=total, leaf_binary_samples=dict(leaves.most_common()))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference",type=Path)
    parser.add_argument("candidate",type=Path)
    args = parser.parse_args()
    print(json.dumps(dict(tool="Instruments Time Profiler", scope="Stacks containing KnowledgeMatrix.top",
                          reference=samples(args.reference,"referenceRanking"),
                          candidate=samples(args.candidate,"ranking")),indent=2))
