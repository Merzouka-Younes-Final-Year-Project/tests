import json
import argparse
from pathlib import Path



def main():
    p = argparse.ArgumentParser()
    p.add_argument("--input", help="JSON file with array of measurements")
    p.add_argument("--start", default="data/start", help="File containing enabled timestamp")
    p.add_argument("--output", default=None, help="Output image path")
    args = p.parse_args()

    input_path = Path(args.input)
    if not input_path.exists():
        raise SystemExit(f"Input file not found: {input_path}")

    start = 0
    with open(args.start, "r") as s:
        start = int(s.readline())

    with input_path.open() as inp:
        data = json.load(inp)
        for record in data:
            record["timestamp"] = int(record["timestamp"] - start) // 2

    output = args.output
    if output is None:
        output = "out.json"

    with open(output, "w") as out:
        out.write(json.dumps(data, indent=2))

if __name__ == "__main__":
    main()
