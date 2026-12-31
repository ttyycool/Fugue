#!/usr/bin/env python3
"""Compare a completed controlled native PNG capture with the bundled reference colors.

Offline only; requires Pillow. Input is the owned four-state capture report, with
24 H glyphs per row in two right-hand Python panes. It never launches an app.
"""

import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path

from PIL import Image


ROOT = Path(__file__).resolve().parent.parent
ELIGIBILITY = ("active", "key", "windowActive", "visible", "occlusionVisible")


def rgb(value):
    return tuple(int(value[index:index + 2], 16) for index in (1, 3, 5))


def hex_color(value):
    return "#%02x%02x%02x" % tuple(value)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=Path)
    parser.add_argument("--kind", choices=("docked", "floating"), default="docked")
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    if args.output.exists():
        parser.error("output already exists; choose a new evidence path")
    capture = json.loads(args.capture.read_text())
    fixture = "reference-floating-render-colors.json" if args.kind == "floating" else "reference-controlled-render-colors.json"
    reference_path = ROOT / "apps/macos/Tests/FugueTests/Fixtures" / fixture
    reference = json.loads(reference_path.read_text())
    chrome = json.loads((ROOT / "scripts/data/reference-native-chrome-colors.json").read_text())["themes"]
    expected_format = "fugue-reference-floating-render-colors-v1" if args.kind == "floating" else "fugue-reference-controlled-render-colors-v1"
    assert reference["format"] == expected_format
    assert capture["passed"] and capture["exitCode"] == 0
    assert capture["socketRemovedByApp"] and not capture["remainingOwnedChildren"]
    assert capture["observations"] and all(o.get("eligible") for o in capture["observations"])
    report = {"passed": True, "kind": args.kind, "capture": str(args.capture.resolve()),
              "referenceSHA256": hashlib.sha256(reference_path.read_bytes()).hexdigest(),
              "activeTextTolerance": 0, "inactiveTextTolerance": 1, "surfaceTolerance": 0,
              "cases": {}}
    for name, expected in reference["cases"].items():
        record = capture["recordings"][name]
        mode, style = name.split("-")
        for state in (record["before"], record["after"]):
            assert all(state.get(k) for k in ELIGIBILITY), "foreground lost: " + name
            assert state["colorScheme"] == mode and state["paneStyle"] == style
        state = record["after"]
        panes = sorted(state["panes"], key=lambda p: (p["actual"]["x"], p["actual"]["y"]))
        assert len(panes) == 3 and sum(p["focused"] for p in panes[1:]) == 1
        assert all(p.get("floating", False) == (args.kind == "floating") for p in panes[1:])
        assert all(p["mounted"] and p["presentationEligible"] for p in panes)
        theme = chrome["merino-dark" if mode == "dark" else "lavender-postcard"]
        case = {"image": record["path"], "checks": [], "passed": True}

        def check(label, observed, target, tolerance):
            delta = max(abs(a - b) for a, b in zip(observed, rgb(target)))
            passed = delta <= tolerance
            case["checks"].append({"label": label, "observed": hex_color(observed),
                                   "expected": target, "maxChannelDelta": delta, "passed": passed})
            case["passed"] &= passed

        with Image.open(record["path"]) as source:
            image = source.convert("RGB")
            scale = state["backingScale"]
            assert image.size == (state["content"]["width"] * scale, state["content"]["height"] * scale)
            for pane in panes[1:]:
                role = "active" if pane["focused"] else "inactive"
                rect, cell = pane["actual"], pane["firstCell"]
                for index, row in enumerate(expected["rows"]):
                    x = (rect["x"] + cell["x"]) * scale
                    y = (rect["y"] + cell["y"] + index * cell["height"]) * scale
                    box = tuple(round(v) for v in (x, y, x + 24 * cell["width"] * scale, y + cell["height"] * scale))
                    assert 0 <= box[0] < box[2] <= image.width and 0 <= box[1] < box[3] <= image.height
                    crop = image.crop(box)
                    pixels = crop.get_flattened_data() if hasattr(crop, "get_flattened_data") else crop.getdata()
                    colors = Counter(pixels)
                    colors.pop(colors.most_common(1)[0][0])  # Dominant default background.
                    foreground, count = colors.most_common(1)[0]
                    assert count >= 24, "missing repeated glyph interiors: " + name
                    check(f"{role}.row{index}", foreground, row[role], 0 if pane["focused"] else 1)
                x = round((rect["x"] + rect["width"] - 50) * scale)
                surface = theme["terminalBackground"] if pane["focused"] else expected["inactiveSurface"]
                header = theme["paneHeader"] if pane["focused"] else expected["inactiveHeaderSurface"]
                check(role + ".surface", image.getpixel((x, round((rect["y"] + rect["height"] - 15) * scale))), surface, 0)
                header_x = round((rect["x"] + rect["width"] / 2) * scale)
                check(role + ".header", image.getpixel((header_x, round((rect["y"] - 10) * scale))), header, 0)
        report["cases"][name] = case
        report["passed"] &= case["passed"]
    with args.output.open("x") as output:
        json.dump(report, output, indent=2)
        output.write("\n")
    print(json.dumps({"passed": report["passed"], "cases": len(report["cases"]), "output": str(args.output)}))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
