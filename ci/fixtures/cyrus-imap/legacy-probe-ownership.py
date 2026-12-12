#!/usr/bin/env python3
"""Reproduce and repair historical probe ownership in the isolated CI release."""

import json
import subprocess
import sys

namespace, phase = sys.argv[1:]
assert namespace.startswith("ci-")
assert phase in ("seed", "repair")
argv = ["kubectl", "-n", namespace]
live = json.loads(subprocess.check_output([
    *argv, "get", "deployment", "cyrus-imap", "--show-managed-fields", "-o", "json",
]))
fields = live["metadata"]["managedFields"]
patch = [{"op": "test", "path": "/metadata/resourceVersion",
          "value": live["metadata"]["resourceVersion"]}]
if phase == "seed":
    indices = [i for i, entry in enumerate(fields)
               if entry["manager"] == "helm" and entry["operation"] == "Update"]
    assert len(indices) == 1
    legacy = dict(fields[indices[0]], manager="before-first-apply")
    key = 'k:{"name":"cyrus-imap"}'
    old = legacy["fieldsV1"]["f:spec"]["f:template"]["f:spec"]["f:containers"][key]
    handlers = {probe: {"f:tcpSocket": old[probe]["f:tcpSocket"]}
                for probe in ("f:livenessProbe", "f:readinessProbe")}
    legacy["fieldsV1"] = {"f:spec": {"f:template": {"f:spec": {
        "f:containers": {key: handlers}}}}}
    patch.append({"op": "replace", "path": f"/metadata/managedFields/{indices[0]}",
                  "value": legacy})
else:
    key = 'k:{"name":"cyrus-imap"}'

    def container_fields(entry):
        return entry["fieldsV1"]["f:spec"]["f:template"]["f:spec"]["f:containers"][key]

    owner = next(entry for entry in fields
                 if entry["manager"] == "helm" and entry["operation"] == "Apply")
    for i, entry in enumerate(fields):
        if entry["manager"] != "before-first-apply":
            continue
        for probe in ("f:livenessProbe", "f:readinessProbe"):
            assert "f:port" in container_fields(owner)[probe]["f:tcpSocket"]
            assert "f:port" in container_fields(entry)[probe]["f:tcpSocket"]
            path = (f"/metadata/managedFields/{i}/fieldsV1/f:spec/f:template/"
                    f"f:spec/f:containers/{key}/{probe}/f:tcpSocket")
            patch.append({"op": "remove", "path": path})
    assert len(patch) == 3

result = json.loads(subprocess.check_output([
    *argv, "patch", "deployment", "cyrus-imap", "--type=json", "-p", json.dumps(patch),
    "--show-managed-fields", "-o", "json",
]))
assert result["spec"] == live["spec"]
print(f"Legacy probe ownership {phase}: Deployment specification remains unchanged")
