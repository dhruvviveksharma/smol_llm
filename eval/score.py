#!/usr/bin/env python3
"""Hand-grade bake-off results and compare models.

  score.py grade eval/results/<file>.jsonl   # interactive 0/1/2 grading
  score.py report eval/results/*.jsonl       # side-by-side table

Grading is by hand on purpose: the screenshots are private, so no external
judge model. Rubric: 0 = wrong or unhelpful, 1 = partly right, 2 = correct
and useful.
"""
from __future__ import annotations

import argparse
import json
import os
import statistics
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent


def read_rows(path: Path) -> list[dict]:
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def write_rows(path: Path, rows: list[dict]) -> None:
    tmp = path.with_suffix(".tmp")
    tmp.write_text("".join(json.dumps(r) + "\n" for r in rows))
    os.replace(tmp, path)  # atomic: quitting mid-grade never loses scores


def cmd_grade(args) -> None:
    rows = read_rows(args.file)
    todo = [r for r in rows if not r.get("error") and (args.regrade or r.get("score") is None)]
    if not todo:
        print("nothing to grade")
        return
    print("0 = wrong/unhelpful   1 = partly right   2 = correct and useful   s = skip   q = quit\n")
    for n, row in enumerate(todo, 1):
        print(f"--- {n}/{len(todo)}  {row['id']}  {' '.join(row.get('tags', []))}")
        if row.get("image"):
            print(f"image:     {row.get('image_path') or HERE / row['image']}")
        print(f"question:  {row['question']}")
        print(f"reference: {row.get('reference')}")
        print(f"answer:    {row.get('answer')}\n")
        while True:
            choice = input("score [0/1/2/s/q]: ").strip().lower()
            if choice in {"0", "1", "2"}:
                row["score"] = int(choice)
                write_rows(args.file, rows)
                break
            if choice == "s":
                break
            if choice == "q":
                write_rows(args.file, rows)
                return
    write_rows(args.file, rows)
    print("done")


def pct(rows: list[dict]):
    scored = [r["score"] for r in rows if r.get("score") is not None]
    return 100 * sum(scored) / (2 * len(scored)) if scored else None


def med(values: list):
    values = [v for v in values if v is not None]
    return statistics.median(values) if values else None


def fmt(value, spec: str) -> str:
    return "-" if value is None else format(value, spec)


def cmd_report(args) -> None:
    header = f"{'model':<28} {'n':>3} {'err':>3} {'scored':>6} {'qual%':>6} {'img%':>6} {'txt%':>6} {'1st-tok':>8} {'1st-ans':>8} {'tok/s p50':>9} {'mem MB':>7}"
    print(header)
    print("-" * len(header))
    for path in args.files:
        rows = read_rows(path)
        ok = [r for r in rows if not r.get("error")]
        img = [r for r in ok if r.get("image")]
        txt = [r for r in ok if not r.get("image")]
        mems = [r.get("mem_mb") for r in ok if r.get("mem_mb") is not None]
        label = (rows[0]["model"] if rows else path.stem)[:28]
        print(
            f"{label:<28} {len(rows):>3} {len(rows) - len(ok):>3} "
            f"{sum(r.get('score') is not None for r in ok):>6} "
            f"{fmt(pct(ok), '6.1f'):>6} {fmt(pct(img), '6.1f'):>6} {fmt(pct(txt), '6.1f'):>6} "
            f"{fmt(med([r.get('ttft_s') for r in ok]), '8.2f'):>8} "
            f"{fmt(med([r['ttft_answer_s'] if 'ttft_answer_s' in r else r.get('ttft_s') for r in ok]), '8.2f'):>8} "
            f"{fmt(med([r.get('decode_tps') for r in ok]), '9.1f'):>9} "
            f"{fmt(max(mems) if mems else None, '7.0f'):>7}"
        )
    print("\nmem is approximate (server-reported or RSS sample). Compare against the ~5 GB resident budget.")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    g = sub.add_parser("grade", help="grade a results file interactively")
    g.add_argument("file", type=Path)
    g.add_argument("--regrade", action="store_true", help="also revisit already-scored rows")
    g.set_defaults(fn=cmd_grade)
    r = sub.add_parser("report", help="compare results files")
    r.add_argument("files", type=Path, nargs="+")
    r.set_defaults(fn=cmd_report)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
