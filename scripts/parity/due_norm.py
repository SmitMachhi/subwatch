"""Normalize new Zig -due -json alerts output to legacy Node today/tomorrow shape."""

REQUIRED_ROOT_KEYS = {"date", "remind", "alerts"}
REQUIRED_ALERT_KEYS = {"id", "name", "price", "currency", "date", "daysUntil", "account"}


def normalize_zig_due(jz: dict, target_date: str) -> dict:
    if not isinstance(jz, dict):
        raise ValueError("expected JSON object")
    if set(jz.keys()) != REQUIRED_ROOT_KEYS:
        raise ValueError(f"unexpected keys: {sorted(jz.keys())}")
    if jz["date"] != target_date:
        raise ValueError(f"date mismatch: expected {target_date}, got {jz['date']!r}")
    if jz["remind"] != [0, 1]:
        raise ValueError(f"unexpected default remind: {jz['remind']!r}")
    alerts = jz["alerts"]
    if not isinstance(alerts, list):
        raise ValueError("alerts must be a list")

    today = []
    tomorrow = []
    for item in alerts:
        if not isinstance(item, dict):
            raise ValueError("alert item must be an object")
        if set(item.keys()) != REQUIRED_ALERT_KEYS:
            raise ValueError(f"unexpected alert keys: {sorted(item.keys())}")
        days = item["daysUntil"]
        if isinstance(days, bool) or days not in (0, 1):
            raise ValueError(f"unexpected daysUntil: {days!r}")
        if not isinstance(item["currency"], str) or not item["currency"]:
            raise ValueError(f"invalid currency: {item['currency']!r}")
        legacy_item = {k: v for k, v in item.items() if k not in ("daysUntil", "currency")}
        if days == 0:
            today.append(legacy_item)
        else:
            tomorrow.append(legacy_item)

    return {"today": today, "tomorrow": tomorrow}
