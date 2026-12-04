#!/usr/bin/env python3
"""Смысловая проверка отрендеренных манифестов: check.py <каталог manifests>.

Не заменяет kubeconform (схемы API), а ловит то, что схемы пропускают:
селекторы, ссылки томов на ConfigMap/Secret/PVC, digest образов, строковые env.
"""
import re
import sys
from pathlib import Path

import yaml

R = Path(sys.argv[1] if len(sys.argv) > 1 else "out/manifests")
docs = []
for f in ("hindsight-base.yaml", "hindsight-secrets.yaml", "hindsight.yaml"):
    docs += [d for d in yaml.safe_load_all((R / f).read_text()) if d]

errs = []
by = {(d["kind"], d["metadata"]["name"]): d for d in docs}
pods = {}
for d in docs:
    assert set(d) >= {"apiVersion", "kind", "metadata"}, d
    name = d["metadata"]["name"]
    if not re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", name):
        errs.append(f"bad name {name}")
    if d["kind"] not in ("Namespace", "PriorityClass", "StorageClass") and d["metadata"].get("namespace") != "hindsight":
        errs.append(f"{d['kind']}/{name}: namespace {d['metadata'].get('namespace')}")
    if d["kind"] == "Secret":
        for k, v in d.get("stringData", {}).items():
            if not isinstance(v, str):
                errs.append(f"secret {name}.{k} not str")
    if d["kind"] in ("Deployment", "StatefulSet"):
        spec = d["spec"]
        sel = spec["selector"]["matchLabels"]
        tl = spec["template"]["metadata"]["labels"]
        if any(tl.get(k) != v for k, v in sel.items()):
            errs.append(f"{name}: selector does not match template")
        pods[name] = tl
        ps = spec["template"]["spec"]
        vols = {v["name"] for v in ps.get("volumes", [])} | {
            t["metadata"]["name"] for t in spec.get("volumeClaimTemplates", [])}
        for c in ps.get("initContainers", []) + ps["containers"]:
            if "@sha256:" not in c["image"]:
                errs.append(f"{name}/{c['name']}: image not pinned")
            for e in c.get("env", []):
                if "value" in e and not isinstance(e["value"], str):
                    errs.append(f"{name}/{c['name']}: env {e['name']}={e['value']!r} not str")
            names = [e["name"] for e in c.get("env", [])]
            if len(names) != len(set(names)):
                errs.append(f"{name}/{c['name']}: duplicate env")
            for p in c.get("ports", []):
                for k in ("containerPort", "hostPort"):
                    if k in p and not isinstance(p[k], int):
                        errs.append(f"{name}: {k} not int")
            for m in c.get("volumeMounts", []):
                if m["name"] not in vols:
                    errs.append(f"{name}/{c['name']}: mount {m['name']} has no volume")
            for k in ("startupProbe", "livenessProbe", "readinessProbe"):
                pr = c.get(k)
                if pr and "httpGet" in pr and not isinstance(pr["httpGet"]["port"], (int, str)):
                    errs.append(f"{name}: probe port")
            r = c.get("resources", {})
            if not r.get("requests") or not r.get("limits"):
                errs.append(f"{name}/{c['name']}: no resources")
            sc = c.get("securityContext", {})
            if sc.get("allowPrivilegeEscalation") is not False:
                errs.append(f"{name}/{c['name']}: allowPrivilegeEscalation")
        print(name, "containers:", [c["name"] for c in ps["containers"]], "volumes:", sorted(vols),
              "grace:", ps.get("terminationGracePeriodSeconds"), "prio:", ps.get("priorityClassName"),
              "links:", ps.get("enableServiceLinks"))
for d in docs:
    if d["kind"] == "Service":
        sel = d["spec"]["selector"]
        if not any(all(l.get(k) == v for k, v in sel.items()) for l in pods.values()):
            errs.append(f"svc {d['metadata']['name']} selects nothing")
    if d["kind"] == "NetworkPolicy":
        sel = d["spec"]["podSelector"]["matchLabels"]
        if not any(all(l.get(k) == v for k, v in sel.items()) for l in pods.values()):
            errs.append(f"netpol {d['metadata']['name']} selects nothing")
        for rule in d["spec"].get("ingress", []):
            for fr in rule.get("from", []):
                if "podSelector" in fr:
                    s = fr["podSelector"]["matchLabels"]
                    if not any(all(l.get(k) == v for k, v in s.items()) for l in pods.values()):
                        errs.append(f"netpol {d['metadata']['name']} from selects nothing")
                if "ipBlock" in fr and not re.fullmatch(r"\d+\.\d+\.\d+\.\d+/\d+", fr["ipBlock"]["cidr"]):
                    errs.append(f"netpol cidr {fr['ipBlock']['cidr']}")
names = {(d["kind"], d["metadata"]["name"]) for d in docs}
for d in docs:
    if d["kind"] not in ("Deployment", "StatefulSet"):
        continue
    for vol in d["spec"]["template"]["spec"].get("volumes", []):
        ref = (("ConfigMap", vol["configMap"]["name"]) if "configMap" in vol
               else ("Secret", vol["secret"]["secretName"]) if "secret" in vol
               else ("PersistentVolumeClaim", vol["persistentVolumeClaim"]["claimName"])
               if "persistentVolumeClaim" in vol else None)
        if ref and ref not in names:
            errs.append(f"{d['metadata']['name']}: volume {vol['name']} → нет {ref[0]}/{ref[1]}")
    for c in d["spec"]["template"]["spec"]["containers"]:
        for src in c.get("envFrom", []):
            if ("Secret", src["secretRef"]["name"]) not in names:
                errs.append(f"{d['metadata']['name']}: envFrom → нет Secret/{src['secretRef']['name']}")
print("\n".join(errs) or "manifests ok")
sys.exit(1 if errs else 0)
