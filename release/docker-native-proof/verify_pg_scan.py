"""Apply unchanged release severity policy to the exact native PostgreSQL archive."""
import hashlib
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts" / "ops"))
from release_security import summarize  # noqa: E402


def sha(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def main(private, proof, expected_id, revision):
    report = json.loads((private / "trivy-raw.json").read_text())
    db = private / "trivy-cache" / "db"
    summary = summarize(report)
    scope = [r for r in report["Results"] if r.get("Class") == "os-pkgs"]
    packages = [p for r in scope for p in r.get("Packages", [])]
    sbom = json.loads((private / "sbom.cdx.json").read_text())
    ok = (
        report["Metadata"].get("ImageID") == expected_id
        and len(scope) == 1
        and len(packages) == 45
        and len({p["Name"] for p in packages}) == 45
        and summary["os"]["Family"] == "alpine"
        and summary["os"]["Name"].startswith("3.25")
        and not summary["os"].get("EOSL")
        and sbom["bomFormat"] == "CycloneDX"
        and len(sbom["components"]) >= 45
        and summary["status"] == "PASS"
        and summary["counts"]["UNKNOWN"] == 0
    )
    result = {
        "status": "PASS" if ok else "FAIL",
        "source": revision,
        "expected_image_id": expected_id,
        "observed_image_id": report["Metadata"].get("ImageID"),
        "archive_sha256": sha(private / "candidate.tar"),
        "raw_report_sha256": sha(private / "trivy-raw.json"),
        "sbom_sha256": sha(private / "sbom.cdx.json"),
        "trivy_binary_sha256": sha(private / "trivy"),
        "trivy_db_sha256": sha(db / "trivy.db"),
        "trivy_db_metadata": json.loads((db / "metadata.json").read_text()),
        "policy": summary["policy"],
        "os": summary["os"],
        "os_packages": len(packages),
        "counts": summary["counts"],
        "ignorefile": "/dev/null",
        "ignore_unfixed": False,
    }
    (proof / "native-trivy-summary.json").write_text(json.dumps(result, indent=2) + "\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], sys.argv[4]))
