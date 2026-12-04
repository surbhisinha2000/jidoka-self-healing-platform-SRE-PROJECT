"""Demo service with health checks, Prometheus metrics and chaos endpoints."""
import os
import random
import socket
import threading
import time

from flask import Flask, Response, abort, g, jsonify, request
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

app = Flask(__name__)
CHAOS = os.getenv("CHAOS_ENABLED", "false") == "true"

REQUESTS = Counter("http_requests_total", "HTTP requests", ["path", "status"])
LATENCY = Histogram("http_request_duration_seconds", "Request latency", ["path"])

state = {"ready": True, "error_rate": 0.0}
leaked = []


@app.before_request
def start_timer():
    g.start = time.perf_counter()


@app.after_request
def record(resp):
    if request.path not in ("/metrics", "/health", "/ready"):
        REQUESTS.labels(request.path, resp.status_code).inc()
        LATENCY.labels(request.path).observe(time.perf_counter() - g.start)
    return resp


@app.get("/")
def index():
    if random.random() < state["error_rate"]:  # nosec B311
        return jsonify(error="injected failure"), 500
    return jsonify(service="jidoka-app", version=os.getenv("APP_VERSION", "dev"), pod=socket.gethostname())


@app.get("/health")
def health():
    return jsonify(status="ok")


@app.get("/ready")
def ready():
    return (jsonify(status="ready"), 200) if state["ready"] else (jsonify(status="not ready"), 503)


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), mimetype=CONTENT_TYPE_LATEST)


# ---- chaos endpoints (used by chaos/chaos.sh) ----
def leak_memory(mb):
    for _ in range(mb // 10):
        leaked.append(b"x" * 10 * 1024 * 1024)
        time.sleep(0.1)


@app.post("/chaos/<fault>")
def chaos(fault):
    if not CHAOS:
        abort(403)
    if fault == "crash":
        threading.Timer(0.2, os._exit, args=(1,)).start()
    elif fault == "leak":  # grow memory past the container limit -> OOMKilled
        threading.Thread(target=leak_memory, args=(int(request.args.get("mb", 250)),), daemon=True).start()
    elif fault == "unready":
        state["ready"] = False
    elif fault == "errors":
        state["error_rate"] = float(request.args.get("rate", 0.6))
    elif fault == "reset":
        state.update(ready=True, error_rate=0.0)
        leaked.clear()
    else:
        abort(404)
    return jsonify(fault=fault), 202


if __name__ == "__main__":
    from waitress import serve
    serve(app, host="0.0.0.0", port=8000)  # nosec B104
