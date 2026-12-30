#!/usr/bin/env python3
"""Makes the web fonts for emails from the ones in github.com/google/fonts.

  python3 -m venv /tmp/fonts && /tmp/fonts/bin/pip install fonttools brotli
  /tmp/fonts/bin/python lib/email_fonts/build.py

A file is Latin letters only and one weight, about 20 KB. To add a family, add it
to FAMILIES here and to WEB_FONTS in
app/javascript/email_blocks/brand.js, then run this.

Files are only ever added. Emails that were sent point at them, so a file in
published.txt never changes and never goes away. A test checks that.
"""
import hashlib
import io
import json
import re
import sys
import urllib.parse
import urllib.request
from pathlib import Path
from fontTools import subset
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer

# Of the google/fonts repository, so that running this again makes the same files.
COMMIT = "d50d12f162efc7bde4ce60f64b03949c56c9f317"


def variable(file, italic=None, regular=400, bold=700):
    found = {"400": (file, regular), "700": (file, bold)}
    return {**found, "400i": (italic, regular), "700i": (italic, bold)} if italic else found


def fixed(name, italic=False, bold=True):
    kinds = {"400": "Regular", "700": "Bold", "400i": "Italic", "700i": "BoldItalic"}
    return {kind: (f"{name}-{word}.ttf", None) for kind, word in kinds.items() if (bold or "7" not in kind) and (italic or "i" not in kind)}


# Name: folder, and the source file and weight of each kind. "400i" is the italic.
FAMILIES = {
    "Fraunces": ("fraunces", variable("Fraunces[SOFT,WONK,opsz,wght].ttf", "Fraunces-Italic[SOFT,WONK,opsz,wght].ttf")),
    "Literata": ("literata", variable("Literata[opsz,wght].ttf", "Literata-Italic[opsz,wght].ttf")),
    "Zilla Slab": ("zillaslab", fixed("ZillaSlab", italic=True)),
    "Gloock": ("gloock", fixed("Gloock", bold=False)),
    "Young Serif": ("youngserif", fixed("YoungSerif", bold=False)),
    "Instrument Sans": ("instrumentsans", variable("InstrumentSans[wdth,wght].ttf", "InstrumentSans-Italic[wdth,wght].ttf")),
    "Nunito": ("nunito", variable("Nunito[wght].ttf", "Nunito-Italic[wght].ttf")),
    "Bricolage Grotesque": ("bricolagegrotesque", variable("BricolageGrotesque[opsz,wdth,wght].ttf")),
    # Narrow letters need more weight: at 700 it is too thin for a poster.
    "Big Shoulders Display": ("bigshouldersdisplay", variable("BigShouldersDisplay[wght].ttf", regular=600, bold=860)),
    "Gabarito": ("gabarito", variable("Gabarito[wght].ttf", bold=800)),
    "Courier Prime": ("courierprime", fixed("CourierPrime", italic=True)),
}
# Drawn for text, the others for headings.
TEXT = ["Literata", "Instrument Sans", "Nunito", "Courier Prime"]
# Latin with the accents of Western and Central Europe, and punctuation.
LETTERS = [*range(0x20, 0x7F), *range(0xA0, 0x180), 0x218, 0x219, 0x21A, 0x21B, 0x1E9E, *range(0x2010, 0x2016), *range(0x2018, 0x201F), 0x2020, 0x2021, 0x2022, 0x2026, 0x2030, 0x2032, 0x2033, 0x2039, 0x203A, 0x2044, 0x20AC, 0x2122, 0x2190, 0x2191, 0x2192, 0x2193, 0x2212, 0x00D7]

# A family without one of these is no use to many people.
NEEDED = "àâäãåæçéèêëíìîïñóòôöõøœúùûüýÿßąćęłńśźżčďěňřšťůžőűğışșțāēīūģķļņđÀÉÖØŁŠŽİŐ€“”‘’«»–—…"

HERE = Path(__file__).parent
SCRIPT = HERE.parent.parent / "app/javascript/email_blocks/font_files.js"


def fetch(folder, name):
    url = f"https://raw.githubusercontent.com/google/fonts/{COMMIT}/ofl/{folder}/{urllib.parse.quote(name)}"
    return urllib.request.urlopen(url, timeout=60).read()


def shorten(data, weight, size):
    font = TTFont(io.BytesIO(data), recalcTimestamp=False)
    if missing := [letter for letter in NEEDED if ord(letter) not in font.getBestCmap()]:
        sys.exit(f"{font['name'].getDebugName(1)} has no {' '.join(missing)}")
    if "fvar" in font:
        # Every axis at its usual place, except the weight. "opsz" is the
        # size its letters are drawn for.
        places = {axis.axisTag: axis.defaultValue for axis in font["fvar"].axes}
        for axis in font["fvar"].axes:
            if axis.axisTag == "opsz":
                places["opsz"] = min(max(size, axis.minValue), axis.maxValue)
        font = instancer.instantiateVariableFont(font, {**places, "wght": weight})
    options = subset.Options(flavor="woff2", layout_features=["kern", "liga", "mark", "mkmk", "ccmp", "locl", "calt"], hinting=False, name_IDs=[0, 1, 2, 3, 4, 6, 13, 14], notdef_outline=True)
    cutter = subset.Subsetter(options)
    cutter.populate(unicodes=LETTERS)
    cutter.subset(font)
    font.flavor = "woff2"
    out = io.BytesIO()
    font.save(out)
    return out.getvalue()


def main():
    published = HERE / "published.txt"
    lines = published.read_text().splitlines() if published.exists() else []
    now = {}
    for name, (folder, files) in FAMILIES.items():
        slug = re.sub(r"[^a-z0-9]+", "-", name.lower())
        licence = fetch(folder, "OFL.txt")
        # A shortened copy may not use a reserved name.
        if b"reserved font name" in licence.split(b"-----")[0].lower():
            sys.exit(f"{name} has a reserved name")
        (HERE / "licences" / f"{slug}.txt").write_bytes(licence)
        for kind, (source, weight) in files.items():
            data = shorten(fetch(folder, source), weight, 18 if name in TEXT else 36)
            digest = hashlib.sha256(data).hexdigest()
            file = f"{slug}-{kind}-{digest[:12]}.woff2"
            (HERE / "files" / file).write_bytes(data)
            if f"{file} {digest}" not in lines:
                lines.append(f"{file} {digest}")
            now.setdefault(name, {})[kind] = file
            print(f"{file} {len(data) // 1024} KB")
    published.write_text("\n".join(lines) + "\n")
    rows = ",\n".join(f"  {json.dumps(name)}: {{" + ", ".join(f"{json.dumps(w)}: {json.dumps(f)}" for w, f in files.items()) + "}" for name, files in now.items())
    SCRIPT.write_text(f"// Made by lib/email_fonts/build.py. The files are in lib/email_fonts/files.\nexport const FONT_FILES = {{\n{rows}\n}}\n")


main()
