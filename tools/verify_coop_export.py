"""Verify Fruit Market matched supervised-data exports (strict 8-key Example + metadata sidecar)."""

import csv
import hashlib
import json
import sys
from collections import defaultdict
from pathlib import Path

STRICT_EXAMPLE_KEYS = {
    "episode_id",
    "seed",
    "decision_id",
    "prompt",
    "completion",
    "game",
    "action_schema_revision",
    "inference_mode",
}


def load_roster(roster_path: Path):
    roster = {}
    with roster_path.open() as f:
        for row in csv.DictReader(f):
            roster[row["apple_seats_zero_indexed"]] = (
                row["split"],
                row["assignment_sha256"],
            )
    roster_sha = hashlib.sha256(roster_path.read_bytes()).hexdigest()
    return roster, roster_sha


def load_arm(arm_dir: Path, roster: dict, roster_sha: str, require_clean_git: bool = True):
    manifest = json.loads((arm_dir / "manifest.json").read_text())
    split_meta = json.loads((arm_dir / "split_metadata.json").read_text())
    assert manifest["roster_sha256"] == roster_sha
    assert manifest["split_disjoint_verified"] is True
    assert manifest["base_engine_revision"] == split_meta["base_engine_revision"]
    assert manifest["exporter_revision"] == split_meta["exporter_revision"]
    assert manifest["exporter_file_sha256"] == split_meta["exporter_file_sha256"]
    if require_clean_git:
        assert manifest["exporter_dirty"] is False, "exporter git worktree was dirty"
        assert split_meta["exporter_dirty"] is False

    # Verify files SHA-256
    for fname, expected_sha in manifest["files"].items():
        p = arm_dir / fname
        assert p.is_file(), f"missing {p}"
        got = hashlib.sha256(p.read_bytes()).hexdigest()
        assert got == expected_sha, f"sha mismatch for {p}"

    assert not (arm_dir / "heldout.jsonl").exists(), "heldout.jsonl must not exist in trainer dir"
    assert manifest["heldout_examples"] == 0
    assert len(split_meta["heldout_assignments"]) == 0

    meta_rows = [
        json.loads(line)
        for line in (arm_dir / "metadata.jsonl").read_text().splitlines()
        if line.strip()
    ]
    meta_by_key = {(m["episode_id"], m["decision_id"]): m for m in meta_rows}
    assert len(meta_by_key) == len(meta_rows), "duplicate (episode_id, decision_id) in metadata.jsonl"

    rows_by_split = {}
    families_by_split = {}
    all_rows = []
    for split, fname in (("train", "train.jsonl"), ("development", "validation.jsonl")):
        p = arm_dir / fname
        lines = [line for line in p.read_text().splitlines() if line.strip()]
        rows = [json.loads(line) for line in lines]
        assert len(rows) == manifest[f"{split}_examples"]
        rows_by_split[split] = rows
        fams = set()
        for r in rows:
            assert set(r.keys()) == STRICT_EXAMPLE_KEYS, f"unexpected keys: {set(r.keys())}"
            assert r["game"] == "fruit-market"
            assert r["action_schema_revision"] == "fruit-market-order-v1"
            assert r["inference_mode"] == "bare-json"
            m = meta_by_key[(r["episode_id"], r["decision_id"])]
            assert m["split"] == split
            fam_key = m["family"]["apple_seats_zero_indexed"]
            exp_split, exp_sha = roster[fam_key]
            assert exp_split == split
            assert m["family"]["assignment_sha256"] == exp_sha
            assert m["family"]["roster_sha256"] == roster_sha
            assert split_meta["episode_families"][r["episode_id"]] == exp_sha
            fams.add(fam_key)
            for msg in r["prompt"]:
                got = hashlib.sha256(msg["content"].encode()).hexdigest()
                assert got == m["prompt_template"][msg["role"] + "_sha256"].lower()
            action = json.loads(r["completion"][0]["content"])
            assert action["job"] in ("harvest", "market", "trek", "rest")
            assert action["eat"] in ("crave", "any", "none")
            assert action["say"] == "" and action["notes"] == ""
            assert "offer" in action
            if manifest["teacher_arm"] == "homesteader_offer_off":
                assert action["offer"] is None
                assert m["turn_state"]["offer_posted"] is False
            assert m["realized_outcome"]["reason"] == "complete"
            all_rows.append((r, m))
        families_by_split[split] = fams
        assert sorted(fams) == manifest["families_by_split"][split]

    assert families_by_split["train"].isdisjoint(families_by_split["development"])
    return manifest, split_meta, all_rows


def summarize_arm(manifest, all_rows):
    by_partner = defaultdict(list)
    for run in manifest["runs"]:
        by_partner[run["partner_policy"]].append(run)
    unique_prompts = len({json.dumps(r["prompt"], sort_keys=True) for r, _ in all_rows})
    unique_pairs = len(
        {
            (json.dumps(r["prompt"], sort_keys=True), r["completion"][0]["content"])
            for r, _ in all_rows
        }
    )
    partner_summary = {}
    for partner, runs in sorted(by_partner.items()):
        n = len(runs)
        partner_summary[partner] = {
            "episodes": n,
            "decisions": sum(r["decisions"] for r in runs),
            "offer_posted_turns": sum(r["offer_posted_turns"] for r in runs),
            "offer_funded_turns": sum(r["offer_funded_turns"] for r in runs),
            "visible_quote_rounds": sum(r["visible_quote_rounds"] for r in runs),
            "noncanonical_offer_turns": sum(r["noncanonical_offer_turns"] for r in runs),
            "focal_partner_trades": sum(r["focal_partner_trades"] for r in runs),
            "mean_focal_score": round(sum(r["focal_mean_score"] for r in runs) / n, 3),
            "mean_partner_score": round(sum(r["partner_mean_score"] for r in runs) / n, 3),
            "mean_joint_score": round(sum(r["joint_score_sum"] for r in runs) / n, 3),
        }
    return {
        "teacher_arm": manifest["teacher_arm"],
        "teacher_class": manifest["teacher_class"],
        "offer_funding_mode": manifest["offer_funding_mode"],
        "base_engine_revision": manifest["base_engine_revision"],
        "exporter_revision": manifest["exporter_revision"],
        "exporter_dirty": manifest["exporter_dirty"],
        "exporter_file_sha256": manifest["exporter_file_sha256"],
        "roster_sha256": manifest["roster_sha256"],
        "total_rows": len(all_rows),
        "unique_prompts": unique_prompts,
        "unique_prompt_completion_pairs": unique_pairs,
        "split_counts": {
            "train": manifest["train_examples"],
            "validation": manifest["validation_examples"],
            "heldout": manifest["heldout_examples"],
        },
        "unique_families": manifest["unique_families"],
        "files_sha256": manifest["files"],
        "by_partner": partner_summary,
    }


def main():
    roster_path = Path(sys.argv[1])
    arm_dirs = [Path(p) for p in sys.argv[2:]]
    roster, roster_sha = load_roster(roster_path)

    loaded = {}
    for d in arm_dirs:
        m, sm, rows = load_arm(d, roster, roster_sha, require_clean_git=True)
        loaded[d.name] = (m, sm, rows)

    # Check exact round-0 prompt and non-offer parity across all arms
    ref_name = arm_dirs[0].name
    ref_r0 = {
        (m["seed"], m["partner_policy"], m["seat"]): (r, m)
        for r, m in loaded[ref_name][2]
        if m["turn_state"]["round"] == 0
    }
    for name, (_, _, rows) in loaded.items():
        cur_r0 = {
            (m["seed"], m["partner_policy"], m["seat"]): (r, m)
            for r, m in rows
            if m["turn_state"]["round"] == 0
        }
        assert set(cur_r0) == set(ref_r0), f"round-0 key mismatch between {ref_name} and {name}"
        for k in ref_r0:
            assert cur_r0[k][0]["prompt"] == ref_r0[k][0]["prompt"]
            a_ref = json.loads(ref_r0[k][0]["completion"][0]["content"])
            a_cur = json.loads(cur_r0[k][0]["completion"][0]["content"])
            for field in ("job", "eat", "say", "notes", "fruit", "stall"):
                assert a_cur.get(field) == a_ref.get(field)

    report = {
        "verified": True,
        "strict_8key_example_verified": True,
        "round0_parity_checked_per_arm": len(ref_r0),
        "arms": {name: summarize_arm(m, rows) for name, (m, _, rows) in loaded.items()},
    }
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
