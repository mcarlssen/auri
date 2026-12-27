#!/usr/bin/env python3
"""Build Auri's bundled model files from the BirdNET+ V3.0.1 release.

    pip install coremltools numpy
    python3 scripts/convert-birdnet-model.py <empty work directory>

Writes to Auri/Resources/BirdNet:
  audio-model.mlpackage  the FP16 Core ML model with 8-bit weights, because the
                         original is over GitHub's 100 MB file limit
  geo-model.mlpackage    which species occur at a place in a week of the year
  labels/en_us.txt       one line per audio model output, tab separated:
                         Scientific_Common <TAB> geo model index <TAB> V2.4 label
"""
import csv
import hashlib
import shutil
import subprocess
import sys
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path

RECORD = "https://zenodo.org/api/records/24362980/files/"
FILES = {
    "BirdNET+_V3.0_Global_12K_FP16.mlpackage.zip": "e2cc0ee961da3f52aee2428c5326f110",
    "BirdNET+_V3.0_Global_12K_Labels.csv": "bb25847af8a581e1382081382f01e762",
    "BirdNET+_Geomodel_V3.0.5_Global_14K.zip": "d30b7f51ad301889ab193a384c72f1a1",
    "BirdNET+_Taxonomy_v0.5-Nov2026.zip": "0310312e852326e17e45e5b2dcf64655",
    "MODEL_LICENSE.txt": "77b299ba50d3119cd28c5a2b6fc0ff4b",
    "ACCEPTABLE_USE.txt": "92f52349d7a08f74167f096702bac26a",
}
ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "Auri/Resources/BirdNet"
# The last commit that bundled BirdNET V2.4. Auri hashes a species' V2.4 label
# into the id that history, muted species and best recordings are stored under.
V24_LABELS = "9be6078:Auri/Resources/BirdNet/labels/en_us.txt"
SPECIAL = {"Homo sapiens": "Human vocal_Human vocal", "Canis familiaris": "Dog_Dog"}
# Heard next to a microphone all day; not wildlife, so never reported.
NOT_WILDLIFE = {"Anthropogenic", "Geophony", "Music"}


def fetch(work):
    for name, md5 in FILES.items():
        path = work / name
        if not path.exists():
            print("Downloading", name)
            urllib.request.urlretrieve(RECORD + urllib.parse.quote(name) + "/content", path)
        assert hashlib.md5(path.read_bytes()).hexdigest() == md5, f"checksum mismatch: {name}"
        if name.endswith(".zip"):
            zipfile.ZipFile(path).extractall(work)
    geo = next(work.glob("BirdNET+_Geomodel*/"))
    zipfile.ZipFile(next(geo.glob("*FP16.mlpackage.zip"))).extractall(work)
    return geo


def rows(path):
    with open(path, encoding="utf-8-sig") as file:
        return list(csv.DictReader(file))


def american(name):
    for uk, us in [("Grey", "Gray"), ("grey", "gray"), ("coloured", "colored"), ("Coloured", "Colored")]:
        name = name.replace(uk, us)
    return name


def labels(work, geo):
    audio = rows(work / "BirdNET+_V3.0_Global_12K_Labels.csv")
    geo_index = {r["birdnet_id"]: r["ix"] for r in rows(next(geo.glob("*Labels.csv")))}
    aliases = {r["birdnet_id"]: r["scientific_name_aliases"] for r in rows(next(work.glob("BirdNET+_Taxonomy*.csv")))}
    text = subprocess.run(["git", "-C", ROOT, "show", V24_LABELS], check=True, capture_output=True, text=True).stdout
    old = {line.split("_", 1)[0]: line for line in text.splitlines() if line.strip()}
    match = {}
    # Strongest evidence first; each old label goes to one species only.
    for candidates in (
        lambda r: [r["scientific_name"]],
        lambda r: [s.strip() for s in aliases.get(r["birdnet_id"], "").replace("|", ";").split(";")],
        lambda r: [s for s, line in old.items() if line.split("_", 1)[1].lower() == r["common_name"].lower()],
    ):
        for row in audio:
            if row["ix"] in match:
                continue
            for name in candidates(row):
                if name in old:
                    match[row["ix"]] = old.pop(name)
                    break
    lines = []
    for row in audio:
        science, previous = row["scientific_name"], match.get(row["ix"], "")
        previous = SPECIAL.get(science, previous)
        common = previous.split("_", 1)[1] if previous else american(row["common_name"])
        place = geo_index.get(row["birdnet_id"], "")
        if row["taxon_group"] in NOT_WILDLIFE or science == "Homo sapiens":
            place = "ignore"
        line = f"{science}_{common}"
        lines.append("\t".join([line, place, "" if previous == line else previous]).rstrip("\t"))
    print(f"{len(lines)} labels, {len(match)} matched to V2.4; V2.4 labels left over: {sorted(old.values())}")
    (OUT / "labels/en_us.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")


def models(work):
    import coremltools as ct
    import coremltools.optimize.coreml as cto

    model = ct.models.MLModel(str(work / "BirdNET+_V3.0_Global_12K_FP16.mlpackage"), skip_model_load=True)
    config = cto.OptimizationConfig(
        global_config=cto.OpLinearQuantizerConfig(mode="linear_symmetric", granularity="per_channel")
    )
    target = OUT / "audio-model.mlpackage"
    shutil.rmtree(target, ignore_errors=True)
    cto.linear_quantize_weights(model, config).save(str(target))
    target = OUT / "geo-model.mlpackage"
    shutil.rmtree(target, ignore_errors=True)
    shutil.copytree(next(work.glob("BirdNET+_Geomodel*FP16.mlpackage")), target)


if __name__ == "__main__":
    work = Path(sys.argv[1]).resolve()
    work.mkdir(parents=True, exist_ok=True)
    geo = fetch(work)
    labels(work, geo)
    models(work)
    for name in ("MODEL_LICENSE.txt", "ACCEPTABLE_USE.txt"):
        shutil.copy(work / name, OUT / name)
