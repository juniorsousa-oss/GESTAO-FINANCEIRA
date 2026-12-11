from axora_v2 import family_service


def test_cost_split_flag_checks_only_visible_movements(monkeypatch):
    calls = []
    def fake_rows(name, workspace, **kwargs):
        calls.append((name, workspace, kwargs))
        return [{"movement_id": 11}, {"movement_id": 11}, {"movement_id": 12},
                {"movement_id": 101}, {"movement_id": 101}]
    monkeypatch.setattr(family_service, "all_rows", fake_rows)
    original = [{"id": 11}, {"id": 12}, {"id": 13, "allocation_value": 15}]
    actual = family_service.with_cost_split_flags({"workspace_id": "owner"}, original)
    assert actual == [{"id": 11, "has_cost_split": True},
                      {"id": 12, "has_cost_split": False},
                      {"id": 13, "allocation_value": 15, "has_cost_split": False}]
    assert original[0] == {"id": 11}
    assert calls == [("finance_family_cost_allocations", "owner", {
        "fields": "id,movement_id", "order": "id.asc",
        "filters": {"movement_id": "in.(11,12,13)", "amount": "gt.0"}})]
