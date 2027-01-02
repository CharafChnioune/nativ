"""Build the exact original and candidate search implementations and compare every returned bit."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import statistics
import subprocess
import tempfile

from run import hardware

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
SOURCE = "Sources/Nativ/Features/Knowledge/Engine/KnowledgeSearchMath.swift"


def verify(reference, candidate):
    def signature(result):
        return [(r["rows"], r["dimensions"], r["limit"], r["ids"], r["scores"]) for r in result["runs"]]
    if not reference["runs"] or signature(reference) != signature(candidate):
        raise ValueError("Retrieval IDs, order, or score bits changed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--reference", default="ea85c83433758661416581e08327fe407f050c69")
    parser.add_argument("--repetitions", type=int, default=25)
    args = parser.parse_args()
    if args.repetitions < 1:
        parser.error("Use a positive number of repetitions")
    original = subprocess.check_output(["git","show",args.reference+":"+SOURCE],cwd=REPO)
    current = (REPO / SOURCE).read_bytes()
    report = dict(hardware=hardware(), reference=args.reference, candidate_sha256=hashlib.sha256(current).hexdigest(),
                  swift=subprocess.check_output(["swiftc","--version"],text=True).splitlines()[0],
                  workload="retrieval", scope="KnowledgeMatrix.top CPU wall time, synthetic vectors", runs=[])
    with tempfile.TemporaryDirectory() as d:
        folder = Path(d)
        shutil.copyfile(HERE / "retrieval.swift",folder / "main.swift")
        for name, source in [("before",original),("after",current)]:
            (folder/"KnowledgeSearchMath.swift").write_bytes(source)
            subprocess.run(["swiftc","-O","KnowledgeSearchMath.swift","main.swift","-o",name],check=True,cwd=folder)
        for version in ["before","after","after","before"]:
            result = json.loads(subprocess.check_output([folder/version,str(args.repetitions)],cwd=folder))
            if report["runs"]:
                verify(report["runs"][0], result)
            report["runs"].append(dict(version=version,**result))
    report["summary"] = []
    for i, case in enumerate(report["runs"][0]["runs"]):
        medians = {}
        for version in ("before","after"):
            medians[version] = statistics.median(
                value for trial in report["runs"] if trial["version"] == version
                for value in trial["runs"][i]["milliseconds"])
        report["summary"].append({k:case[k] for k in ("rows","dimensions","limit")} | medians)
        print(case["rows"],case["dimensions"],case["limit"],medians,round(medians["before"]/medians["after"],2))
    args.out.parent.mkdir(parents=True,exist_ok=True)
    args.out.write_text(json.dumps(report, separators=(",",":"))+"\n")


if __name__ == "__main__":
    main()
