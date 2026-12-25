"""Write the Shakespeare text as parquet files, so the pipeline can read it like a dataset."""

from pathlib import Path

import pyarrow as pa
import pyarrow.parquet as pq

import data

OUT = Path(__file__).parent / "data" / "shakespeare" / "parquet"


def passages(text, size=4000):
    """Join paragraphs into passages of about `size` characters, one document each."""
    current = ""
    for paragraph in text.split("\n\n"):
        current += paragraph + "\n\n"
        if len(current) >= size:
            yield current
            current = ""
    if current.strip():
        yield current


def main(files=20):
    docs = list(passages(data.DEFAULT_TEXT.read_text(encoding="utf-8")))
    OUT.mkdir(parents=True, exist_ok=True)
    for i in range(files):
        pq.write_table(pa.table({"text": docs[i::files]}), OUT / f"part-{i:02d}.parquet")
    print(f"{len(docs)} passages in {files} files under {OUT}")


if __name__ == "__main__":
    main()
