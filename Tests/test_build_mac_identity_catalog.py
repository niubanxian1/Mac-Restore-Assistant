from __future__ import annotations

import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from tools import build_mac_identity_catalog as builder


class BuildMacIdentityCatalogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.model, cls.hardware, cls.model_bytes, cls.hardware_bytes = builder.build_all(
            builder.DEFAULT_WORKBOOK,
            builder.DEFAULT_HARDWARE,
        )

    def test_fixed_counts_and_hashes(self) -> None:
        self.assertEqual(self.model["record_count"], 166)
        self.assertEqual(self.model["model_identifier_count"], 144)
        self.assertEqual(self.model["a_number_count"], 92)
        self.assertEqual(self.hardware["record_count"], 82)
        self.assertEqual(
            self.model["source_sha256"]["repair_workbook"],
            builder.EXPECTED_WORKBOOK_SHA256,
        )
        self.assertEqual(
            self.hardware["upstream_commit"],
            builder.EXPECTED_UPSTREAM_COMMIT,
        )

    def test_a2141_preserves_both_identifiers_and_common_year(self) -> None:
        records = [
            record
            for record in self.model["records"]
            if "A2141" in record["a_numbers"]
        ]
        self.assertEqual(
            {record["model_identifier"] for record in records},
            {"MacBookPro16,1", "MacBookPro16,4"},
        )
        self.assertEqual({record["year"] for record in records}, {2019})

    def test_mac18_2_preserves_ambiguous_a_numbers(self) -> None:
        records = [
            record
            for record in self.model["records"]
            if record["model_identifier"] == "Mac18,2"
        ]
        self.assertEqual(len(records), 2)
        for record in records:
            self.assertEqual(record["a_numbers"], ["A3589", "A3590"])
            self.assertEqual(record["a_numbers_state"], "pending")
            self.assertIn("a_numbers_raw", record["uncertainties"])

    def test_mac14_8_architecture_is_normalized_with_raw_value(self) -> None:
        records = [
            record
            for record in self.model["records"]
            if record["model_identifier"] == "Mac14,8"
        ]
        self.assertEqual(len(records), 2)
        for record in records:
            self.assertEqual(record["architecture"], "apple_silicon")
            self.assertEqual(record["architecture_raw"], "Intel")
            self.assertEqual(record["architecture_source_override_raw"], "Intel")
            self.assertEqual(record["architecture_state"], "source_corrected")

    def test_hardware_keys_are_unique(self) -> None:
        records = self.hardware["records"]
        for selector in (
            lambda item: item["product_type"],
            lambda item: item["hardware_code"],
            lambda item: (item["cpid"], item["bdid"]),
            lambda item: item["hardware_profile_id"],
        ):
            values = [selector(item) for item in records]
            self.assertEqual(len(values), len(set(values)))

    def test_output_is_deterministic_and_check_mode_detects_drift(self) -> None:
        (
            _,
            _,
            model_again,
            hardware_again,
        ) = builder.build_all(
            builder.DEFAULT_WORKBOOK,
            builder.DEFAULT_HARDWARE,
        )
        self.assertEqual(self.model_bytes, model_again)
        self.assertEqual(self.hardware_bytes, hardware_again)
        with tempfile.TemporaryDirectory() as output:
            output_dir = Path(output)
            model_path = output_dir / "mac-model-catalog.v2.json"
            hardware_path = output_dir / "mac-hardware-identity.v1.json"
            model_path.write_bytes(self.model_bytes)
            hardware_path.write_bytes(self.hardware_bytes)
            args = [
                "--output-dir",
                output,
                "--check",
            ]
            self.assertEqual(builder.main(args), 0)
            model_path.write_text("{}", encoding="utf-8")
            self.assertEqual(builder.main(args), 1)

    def test_generated_schema_contains_no_implicit_identity_state(self) -> None:
        serialized = json.loads(self.model_bytes)
        self.assertEqual(serialized["schema_version"], 2)
        for record in serialized["records"]:
            self.assertIn(
                record["architecture"],
                {"apple_silicon", "intel", "unknown"},
            )
            self.assertIn(record["verification"], {"verified", "limited"})
            self.assertNotIn("identity_state", record)


if __name__ == "__main__":
    unittest.main()
