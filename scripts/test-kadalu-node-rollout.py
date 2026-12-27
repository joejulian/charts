#!/usr/bin/env python3
"""Check opt-in maintenance permissions and operator configuration."""

from pathlib import Path
import subprocess

import yaml


ROOT = Path(__file__).resolve().parents[1]


def render(enabled):
    result = subprocess.run([
        "helm", "template", "example", str(ROOT / "charts/kadalu-operator"),
        "--namespace", "storage-example", "--set",
        "operator.automaticNodeRollout=" + str(enabled).lower(),
    ], check=True, capture_output=True, text=True)
    return [obj for obj in yaml.safe_load_all(result.stdout) if obj]


for enabled in (False, True):
    objects = render(enabled)
    deployment = next(obj for obj in objects if obj["kind"] == "Deployment")
    env = deployment["spec"]["template"]["spec"]["containers"][0]["env"]
    assert next(item["value"] for item in env if item["name"]
                == "KADALU_CSI_AUTOMATIC_NODE_ROLLOUT") == str(enabled).lower()
    role = next(obj for obj in objects if obj["kind"] == "ClusterRole"
                and obj["metadata"]["name"] == "kadalu-operator")
    assert any("pods/eviction" in rule["resources"] for rule in role["rules"]) == enabled
    assert any("nodes" in rule["resources"] and "update" in rule["verbs"]
               for rule in role["rules"]) == enabled
    database_rules = [rule for rule in role["rules"]
                      if "postgresql.cnpg.io" in rule["apiGroups"]]
    assert bool(database_rules) == enabled
    if enabled:
        assert database_rules == [{"apiGroups": ["postgresql.cnpg.io"],
                                   "resources": ["clusters"], "verbs": ["get"]}]
    assert not any("pods" in rule["resources"] and "delete" in rule["verbs"]
                   for rule in role["rules"])
    assert not any("secrets" in rule["resources"] for rule in role["rules"])
    namespace_role = next(obj for obj in objects if obj["kind"] == "Role"
                          and obj["metadata"]["name"] == "kadalu-operator")
    assert any("controllerrevisions" in rule["resources"]
               for rule in namespace_role["rules"]) == enabled
    assert not any(obj["kind"] in ("DaemonSet", "StatefulSet") for obj in objects)

print("CSI maintenance uses opt-in permissions and preserves operator ownership")
