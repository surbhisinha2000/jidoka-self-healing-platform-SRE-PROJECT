"""Jidoka remediator: receives Alertmanager webhooks and auto-fixes known failures.

Jidoka = automation with a human touch. A fix is applied automatically, but if the
same target keeps failing, automation stops ("stop the line") and a human is called.
"""
import datetime
import json
import logging
import os
import time
import urllib.request
from collections import defaultdict

from flask import Flask, Response, jsonify, request
from prometheus_client import CONTENT_TYPE_LATEST, Counter, generate_latest

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("remediator")

REMEDIATIONS = Counter("jidoka_remediations_total", "Remediation outcomes", ["alertname", "action", "result"])


class Guard:
    """Cooldown between fixes, and stop the line after too many fixes in a window."""

    def __init__(self, cooldown=60, max_attempts=3, window=600, clock=time.monotonic):
        self.cooldown, self.max_attempts, self.window, self.clock = cooldown, max_attempts, window, clock
        self.history = defaultdict(list)
        self.halted = set()

    def check(self, key):
        if key in self.halted:
            return "halted"
        now = self.clock()
        recent = self.history[key] = [t for t in self.history[key] if now - t < self.window]
        if recent and now - recent[-1] < self.cooldown:
            return "cooldown"
        if len(recent) >= self.max_attempts:
            self.halted.add(key)
            return "halt"          # first time only -> escalate once
        recent.append(now)
        return "allow"


def to_mi(quantity):
    q = str(quantity)
    return int(q[:-2]) * 1024 if q.endswith("Gi") else int(q.rstrip("Mi"))


class K8sActions:
    def __init__(self, memory_cap_mi=512):
        from kubernetes import client, config
        try:
            config.load_incluster_config()
        except config.ConfigException:
            config.load_kube_config()
        self.core, self.apps, self.cap = client.CoreV1Api(), client.AppsV1Api(), memory_cap_mi

    def delete_pod(self, labels):
        self.core.delete_namespaced_pod(labels["pod"], labels["namespace"])
        return f"deleted pod {labels['pod']}"

    def rollout_restart(self, labels):
        stamp = datetime.datetime.now(datetime.timezone.utc).isoformat()
        patch = {"spec": {"template": {"metadata": {"annotations": {"jidoka/restartedAt": stamp}}}}}
        self.apps.patch_namespaced_deployment(labels["deployment"], labels["namespace"], patch)
        return f"restarted deployment {labels['deployment']}"

    def increase_memory(self, labels):
        dep = self.apps.read_namespaced_deployment(labels["deployment"], labels["namespace"])
        container = dep.spec.template.spec.containers[0]
        current = to_mi(container.resources.limits["memory"])
        new = min(int(current * 1.5), self.cap)
        if new <= current:
            raise RuntimeError(f"memory already at cap ({self.cap}Mi)")
        patch = {"spec": {"template": {"spec": {"containers": [
            {"name": container.name, "resources": {"limits": {"memory": f"{new}Mi"}}}]}}}}
        self.apps.patch_namespaced_deployment(labels["deployment"], labels["namespace"], patch)
        return f"memory {current}Mi -> {new}Mi"


def notify(text):
    log.warning("ESCALATION: %s", text)
    url = os.getenv("SLACK_WEBHOOK_URL")
    if url:
        data = json.dumps({"text": f":rotating_light: {text}"}).encode()
        req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"})
        urllib.request.urlopen(req, timeout=5)  # nosec B310 - operator-configured URL


class Remediator:
    def __init__(self, actions, guard, allowed_namespaces, notify=notify):
        self.actions, self.guard, self.allowed, self.notify = actions, guard, allowed_namespaces, notify

    def handle(self, alert):
        labels = alert.get("labels", {})
        name, action, ns = labels.get("alertname"), labels.get("remediation"), labels.get("namespace", "")
        key = f"{name}/{ns}/{labels.get('pod') or labels.get('deployment') or labels.get('node', '-')}"

        if not action or (ns and ns not in self.allowed):
            result, detail = "skipped", "no action or namespace not allowed"
        elif action == "escalate":
            self.notify(f"{key} needs a human")
            result, detail = "escalated", "node/capacity issue"
        else:
            decision = self.guard.check(key)
            if decision == "allow":
                try:
                    detail, result = getattr(self.actions, action)(labels), "success"
                except Exception as exc:
                    detail, result = str(exc), "failed"
                    self.notify(f"{key}: {action} failed ({exc})")
            elif decision == "halt":
                self.notify(f"{key}: still failing after {self.guard.max_attempts} fixes, line stopped")
                result, detail = "halted", "escalated"
            else:
                result, detail = decision, "skipped"

        REMEDIATIONS.labels(name, action, result).inc()
        log.info("%s action=%s result=%s %s", key, action, result, detail)
        return {"key": key, "action": action, "result": result, "detail": detail}


def create_app(remediator=None):
    app = Flask(__name__)
    if remediator is None:
        remediator = Remediator(
            K8sActions(int(os.getenv("MEMORY_CAP_MI", 512))),
            Guard(int(os.getenv("COOLDOWN_SECONDS", 60)), int(os.getenv("MAX_ATTEMPTS", 3))),
            set(os.getenv("ALLOWED_NAMESPACES", "jidoka").split(",")),
        )

    @app.post("/alerts")
    def alerts():
        firing = [a for a in (request.get_json(silent=True) or {}).get("alerts", []) if a.get("status") == "firing"]
        return jsonify([remediator.handle(a) for a in firing])

    @app.post("/release/<path:key>")
    def release(key):  # a human resumes automation for a halted target
        remediator.guard.halted.discard(key)
        remediator.guard.history.pop(key, None)
        return jsonify(released=key)

    @app.get("/status")
    def status():
        return jsonify(halted=sorted(remediator.guard.halted))

    @app.get("/metrics")
    def metrics():
        return Response(generate_latest(), mimetype=CONTENT_TYPE_LATEST)

    @app.get("/healthz")
    def healthz():
        return jsonify(status="ok")

    return app


if __name__ == "__main__":
    from waitress import serve
    serve(create_app(), host="0.0.0.0", port=8080)  # nosec B104
