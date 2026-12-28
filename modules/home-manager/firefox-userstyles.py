"""Generate Stylus and Dark Reader extension storage from catppuccin/userstyles.

Usage: firefox-userstyles.py <userstyles source> <config.json> <output directory>

Writes stylus.json (every userstyle, pinned and preconfigured) and
darkreader.json (Dark Reader disabled wherever a userstyle applies).
"""

import json
import re
import sys
from pathlib import Path

LIB_IMPORT = re.compile(r'@import "https://userstyles\.catppuccin\.com/lib/([^"]+)";')
VAR = re.compile(r'^@var\s+(\w+)\s+(\S+)\s+"([^"]*)"\s+(.+)$')
STRING = r'"(?:[^"\\]|\\.)*"|\'(?:[^\'\\]|\\.)*\''
# A document rule's header runs up to the first "{" outside a string.
DOCUMENT = re.compile(rf"@-moz-document\s+((?:{STRING}|[^{{\"'])*)\{{")
MATCHER = re.compile(rf"\b(domain|url-prefix|url|regexp)\(\s*({STRING})\s*\)")


def inline_libs(code, src):
    """Replace remote library imports with the pinned copies (recursively)."""
    return LIB_IMPORT.sub(
        lambda m: inline_libs((src / "lib" / m[1]).read_text(), src), code
    )


def parse_var(line):
    """Parse a UserCSS @var line into the structure Stylus stores."""
    match = VAR.match(line)
    if not match:
        raise ValueError(f"cannot parse: {line}")
    kind, name, label, raw = match.groups()
    var = {"type": kind, "label": label, "name": name, "value": None, "options": None}
    if kind == "select":
        var["options"] = []
        for option in json.loads(raw):
            value, _, text = option.partition(":")
            if text.endswith("*"):
                text = text[:-1]
                var["default"] = value
            var["options"].append({"name": value, "label": text, "value": value})
        var.setdefault("default", var["options"][0]["name"])
    elif kind == "range":
        items = json.loads(raw.replace("'", '"'))
        numbers = [i for i in items if not isinstance(i, str)]
        var["units"] = next((i for i in items if isinstance(i, str)), None)
        var.update(zip(("default", "min", "max", "step"), numbers))
    elif kind == "checkbox":
        var["default"] = raw.strip()
    elif kind == "text":
        var["default"] = raw.strip().strip('"')
    else:
        raise ValueError(f"unsupported @var type: {line}")
    return var


def parse_style(path, src, values):
    code = path.read_text()
    header = code[: code.index("==/UserStyle==")]
    meta = dict(re.findall(r"^@(?!var\b)(\w+)[ \t]+(.+?)[ \t]*$", header, re.M))
    # Versions follow the pin, so leave out what Stylus' own updater needs.
    meta.pop("updateURL", None)
    meta["vars"] = {}
    for line in re.findall(r"^@var\b.*$", header, re.M):
        var = parse_var(line.strip())
        var["value"] = values.get(var["name"])
        meta["vars"][var["name"]] = var
    return {
        "enabled": True,
        "name": meta["name"],
        "description": meta.get("description", ""),
        "author": meta.get("author", ""),
        "sourceCode": inline_libs(code, src),
        "usercssData": meta,
    }


def site_patterns(path):
    """Translate @-moz-document rules into Dark Reader /regexp/ entries."""
    for rule in DOCUMENT.findall(path.read_text()):
        for kind, quoted in MATCHER.findall(rule):
            value = re.sub(r"\\(.)", r"\1", quoted[1:-1])
            if re.match(r"(\^?)(chrome|moz)-extension:", value):
                continue
            escaped = re.sub(r"([.*+?^${}()|\[\]\\])", r"\\\1", value)
            if kind == "domain":
                yield rf"/^https?://([^/]+\.)?{escaped}(:\d+)?(/|$)/"
            elif kind == "url-prefix":
                yield f"/^{escaped}/"
            elif kind == "url":
                yield f"/^{escaped}$/"
            else:  # regexp() must match the whole URL
                yield f"/^(?:{value})$/"


def main():
    src, out = Path(sys.argv[1]), Path(sys.argv[3])
    config = json.loads(Path(sys.argv[2]).read_text())
    paths = sorted(src.glob("styles/*/catppuccin.user.less"))
    if not paths:
        raise SystemExit(f"no userstyles found in {src}")

    stylus = {"dbInChromeStorage": True}
    sites = set(config["extraSites"])
    for number, path in enumerate(paths, 1):
        stylus[f"style-{number}"] = {
            "id": number,
            **parse_style(path, src, config["vars"]),
        }
        if path.parent.name not in config["overlayStyles"]:
            sites.update(site_patterns(path))

    out.mkdir(parents=True)
    (out / "stylus.json").write_text(json.dumps(stylus))
    (out / "darkreader.json").write_text(
        json.dumps({**config["darkreader"], "disabledFor": sorted(sites)})
    )


if __name__ == "__main__":
    main()
