#!/usr/bin/env python3
"""Compose Druid's common runtime string from the catalog's and the lines kx adds.

    python3 runtime-values.py <catalog-values.yaml> <values-local.yaml> >runtime.json

The chart takes its common runtime properties as one string value, `runtime`,
and helm replaces a string value rather than merging it. So values-local.yaml
carries only the lines kx adds to it, and this writes the values file install.sh
layers after both: the catalog's string with kx's lines after it. A property kx
sets again overrides the catalog's, because a properties file keeps the last
value it reads for a key.

Only that string is composed. The router's, broker's and historical's runtime
strings in values-local.yaml replace the catalog's on purpose, with laptop-sized
sets that leave production's tuning out, and appending can override a property
but never remove one.

A catalog that no longer sets `runtime` is refused while kx adds lines to it.
Layered anyway, kx's lines alone would replace the production config without a
word.

The output is JSON, which helm reads as YAML.
"""

import json
import sys

import yaml

# Where kx's lines start in the composed string, for whoever reads the
# properties a pod mounts.
MARKER = "# ---- kx: stack/data/druid/values-local.yaml ----"


def compose(catalog: dict, local: dict) -> dict:
    """The values that set the composed runtime string, to layer over both files."""
    lines = local.get("runtime")
    if not isinstance(lines, str):
        return {}
    base = catalog.get("runtime")
    if not isinstance(base, str):
        raise SystemExit("druid: values-local.yaml adds lines to runtime, which the catalog's "
                         "values do not set, so the string deployed would be kx's lines alone.")
    catalog_lines = base.rstrip("\n")
    kx_lines = lines.strip("\n")
    return {"runtime": f"{catalog_lines}\n\n{MARKER}\n{kx_lines}"}


def load(path: str) -> dict:
    """A values file as a mapping, or a refusal that names what is wrong with it."""
    try:
        with open(path) as f:
            values = yaml.safe_load(f)
    except OSError as e:
        raise SystemExit(f"druid: cannot read {path} ({e.strerror}).") from None
    except yaml.YAMLError as e:
        raise SystemExit(f"druid: {path} does not parse as YAML ({e}).") from None
    if not isinstance(values, dict):
        raise SystemExit(f"druid: {path} is not a mapping of values.")
    return values


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print(f"usage: {argv[0]} <catalog-values.yaml> <values-local.yaml>", file=sys.stderr)
        return 2
    print(json.dumps(compose(load(argv[1]), load(argv[2]))))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
