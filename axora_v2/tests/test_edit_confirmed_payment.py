from fastapi.testclient import TestClient
from test_provision_payment_reversal import _setup, WORKSPACE
from axora_v2 import db
from axora_v2.main import app

PAYLOAD = {
    "occurrence_id": 9, "description": " Registro corrigido ",
    "category": "Educação", "movement_date": "2026-12-11", "value": "98.40",
    "expected": {"description": "Registro", "category": "Educação",
                 "movement_date": "2026-12-10", "value": 91.05},
}
HEADERS = {"X-CSRF-Token": "test-csrf"}
PATH = "/api/family/movements/23/confirmed"


def test_edit_is_scoped_and_runs_one_atomic_rpc(monkeypatch):
    _setup(monkeypatch)
    monkeypatch.setenv("SUPABASE_DB_SCHEMA", "axora_beta")
    calls = []
    monkeypatch.setattr(db, "call", lambda method, route, **kwargs:
                       calls.append((method, route, kwargs)) or {"ok": True})
    with TestClient(app) as client:
        assert client.patch(PATH, json=PAYLOAD).status_code == 403
        assert client.patch(PATH, headers=HEADERS, json=PAYLOAD).status_code == 200
    method, route, kwargs = calls.pop()
    assert (method, route) == ("POST", "rpc/axora_family_edit_paid_record")
    assert kwargs["data"] == {
        "p_workspace_id": WORKSPACE, "p_actor_id": 12,
        "p_movement_id": 23, "p_occurrence_id": 9,
        "p_expected": {**PAYLOAD["expected"], "value": "91.05"},
        "p_description": "Registro corrigido", "p_category": "Educação",
        "p_date": "2026-12-11", "p_amount": "98.40",
    }
    assert not calls


def test_invalid_cross_scope_fields_and_wrong_role_are_rejected(monkeypatch):
    _setup(monkeypatch)
    monkeypatch.setenv("SUPABASE_DB_SCHEMA", "axora_beta")
    calls = []
    monkeypatch.setattr(db, "call", lambda *a, **kw: calls.append(a))
    with TestClient(app) as client:
        for body in ({**PAYLOAD, "workspace_id": "foreign"},
                     {**PAYLOAD, "value": "1.001"},
                     {**PAYLOAD, "occurrence_id": True},
                     {**PAYLOAD, "expected": {}},
                     {**PAYLOAD, "movement_date": "2026-02-30"}):
            assert client.patch(PATH, json=body, headers=HEADERS).status_code == 422
        _setup(monkeypatch, role="conjuge")
        assert client.patch(PATH, json=PAYLOAD, headers=HEADERS).status_code == 403
        _setup(monkeypatch)
        monkeypatch.setenv("SUPABASE_DB_SCHEMA", "public")
        assert client.patch(PATH, json=PAYLOAD, headers=HEADERS).status_code == 404
    assert not calls
