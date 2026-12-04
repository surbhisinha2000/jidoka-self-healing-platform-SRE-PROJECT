from remediator import Guard, Remediator, create_app, to_mi


class Clock:
    now = 0.0

    def __call__(self):
        return self.now


class FakeActions:
    def __init__(self):
        self.calls = []

    def delete_pod(self, labels):
        self.calls.append(labels["pod"])
        return "deleted"


def alert(**extra):
    labels = {"alertname": "JidokaPodNotReady", "namespace": "jidoka", "pod": "app-1", "remediation": "delete_pod"}
    return {"status": "firing", "labels": {**labels, **extra}}


def setup():
    clock, notes, actions = Clock(), [], FakeActions()
    rem = Remediator(actions, Guard(cooldown=30, max_attempts=2, clock=clock), {"jidoka"}, notify=notes.append)
    return rem, clock, notes, actions


def test_fix_is_applied():
    rem, *_, actions = setup()
    assert rem.handle(alert())["result"] == "success"
    assert actions.calls == ["app-1"]


def test_cooldown_then_stop_the_line():
    rem, clock, notes, actions = setup()
    assert rem.handle(alert())["result"] == "success"
    clock.now = 10
    assert rem.handle(alert())["result"] == "cooldown"
    clock.now = 40
    assert rem.handle(alert())["result"] == "success"
    clock.now = 80
    assert rem.handle(alert())["result"] == "halted"
    clock.now = 120
    assert rem.handle(alert())["result"] == "halted"
    assert len(actions.calls) == 2 and len(notes) == 1


def test_other_namespaces_ignored():
    rem, *_, actions = setup()
    assert rem.handle(alert(namespace="kube-system"))["result"] == "skipped"
    assert actions.calls == []


def test_node_alert_escalates():
    rem, _, notes, _ = setup()
    result = rem.handle({"status": "firing", "labels": {"alertname": "JidokaNodeCordoned", "node": "n1",
                                                        "remediation": "escalate"}})
    assert result["result"] == "escalated" and notes


def test_webhook_and_release():
    rem, clock, *_ = setup()
    client = create_app(rem).test_client()
    for t in (0, 40, 80):
        clock.now = t
        client.post("/alerts", json={"alerts": [alert(), {"status": "resolved", "labels": {}}]})
    key = client.get("/status").get_json()["halted"][0]
    client.post(f"/release/{key}")
    assert client.get("/status").get_json()["halted"] == []


def test_to_mi():
    assert to_mi("128Mi") == 128 and to_mi("1Gi") == 1024
