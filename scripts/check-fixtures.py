"""Require the parser's sample sets and a positive synthetic-data declaration."""
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / "iOS App/GhawaziTests/Fixtures"
BANKS = ("Alizz", "BankMuscat", "BankNizwa", "Dhofar", "Meethaq", "SoharInternational", "Thawani")
required = {f"{name}/format-samples.json" for name in BANKS}
required |= {f"{name}/samples.json" for name in BANKS if name != "Thawani"}
required |= {"_negative/samples.json", "_adversarial/samples.json", "BankNizwa/credit-samples.json",
             "BankMuscat/email-samples.json", "Meethaq/email-samples.json"}
found = {p.relative_to(ROOT).as_posix() for p in ROOT.rglob("*.json")}
if required - found:
    raise SystemExit(f"Missing test fixtures: {sorted(required - found)}")
count = 0
for name in sorted(found):
    data = json.loads((ROOT / name).read_text(encoding="utf-8"))
    if data.get("synthetic") is not True or name.endswith("/real-samples.json"):
        raise SystemExit(f"Only invented fixtures are allowed: {name}")
    rows = data.get("samples")
    if not isinstance(rows, list) or not rows:
        raise SystemExit(f"Empty or invalid fixture: {name}")
    count += len(rows)
print(f"{len(found)} fixture files declare synthetic data, {count} samples. Review provenance separately.")
