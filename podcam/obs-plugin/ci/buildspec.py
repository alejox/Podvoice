"""Adapta buildspec.json de la plantilla de OBS al plugin de Podcam. Uso: buildspec.py buildspec.json VERSION"""
import json
import sys

path, version = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as f:
    spec = json.load(f)
spec["name"] = "podcam-obs"
spec["displayName"] = "Podcam"
spec["version"] = version
spec["author"] = "Podvoice"
spec["website"] = "https://github.com/alejox/Podvoice"
spec["email"] = "noreply@example.com"
spec["platformConfig"]["macos"]["bundleId"] = "com.podvoice.podcam.obs"
with open(path, "w", encoding="utf-8") as f:
    json.dump(spec, f, indent=4)
print("buildspec:", spec["name"], spec["version"], "OBS", spec["dependencies"]["obs-studio"]["version"])
