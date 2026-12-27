"""Run native inference engines sequentially and verify greedy equivalence.
JSON Lines on stdout, median summary on stderr.
"""
import argparse
import json
from pathlib import Path
import statistics
import subprocess
import sys


def parse_backend(spec):
    # Accept NAME EXE or NAME EXE::DRAFT_GGUF
    name, raw = spec
    if "::" in raw:
        exe, draft = raw.split("::", 1)
        return name, exe, draft
    return name, raw, None


def run(args):
    entries = [parse_backend(b) for b in args.backend]
    names_all = [n for n, _, _ in entries]
    if len(set(names_all)) != len(names_all) or len(entries) < 2:
        raise ValueError("provide at least two distinct --backend NAME EXE[::DRAFT] pairs")
    binaries = {n: (exe, draft) for n, exe, draft in entries}
    for path in [args.model, *[exe for _, exe, _ in entries], *[d for _, _, d in entries if d]]:
        if not Path(path).is_file():
            raise FileNotFoundError(path)
    for prompt in args.prompts:
        for workload in args.workloads:
            results = {name: [] for name in binaries}
            fingerprints = {}
            for trial in range(args.repeat):
                # Rotate which engine gets the coldest cache and the warmest CPU.
                names = list(binaries)
                offset = trial % len(names)
                for name in names[offset:] + names[:offset]:
                    exe, draft = binaries[name]
                    command = [str(Path(exe).resolve()), args.model, str(args.context),
                               str(prompt), str(args.steps), str(args.threads), workload]
                    if draft:
                        command += ["--draft", str(Path(draft).resolve()), "--draft-max", str(args.draft_max)]
                    p = subprocess.run(command, capture_output=True)
                    if p.returncode:
                        raise RuntimeError(f"{name} exited with {p.returncode}\n" +
                                           p.stderr[-2500:].decode(errors="replace"))
                    row = json.loads(p.stdout)
                    if (row["trace_rows"] or row["prompt"] != prompt or row["steps"] != args.steps
                            or row["context"] != args.context or row["workload"] != workload
                            or row["threads"] != args.threads):
                        raise ValueError(f"inconsistent benchmark configuration for {name}")
                    fingerprints.setdefault(name, set()).add(row["fingerprint"])
                    results[name].append(row["decode_tps"])
                    print(json.dumps(dict(row, backend=name, trial=trial + 1)), flush=True)
            for name, rates in results.items():
                print(f"{workload} {prompt} {name} median {statistics.median(rates):.3f} tok/s",
                      file=sys.stderr, flush=True)
            all_fps = set().union(*fingerprints.values())
            if len(all_fps) != 1:
                raise ValueError(f"greedy output differed across engines: {fingerprints}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model")
    parser.add_argument("--backend", nargs=2, action="append", required=True, metavar=("NAME", "EXE[::DRAFT]"))
    parser.add_argument("--context", type=int, default=98304)
    parser.add_argument("--prompts", type=int, nargs="+", default=[128])
    parser.add_argument("--workloads", nargs="+", choices=["code", "text", "agent"], default=["code", "text", "agent"])
    parser.add_argument("--steps", type=int, default=96)
    parser.add_argument("--repeat", type=int, choices=range(1, 21), default=3)
    parser.add_argument("--threads", type=int, default=8)
    parser.add_argument("--draft-max", type=int, default=15)
    run(parser.parse_args())
