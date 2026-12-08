#!/usr/bin/env python3
"""Build the fixed read-only Mac identity catalogs for MRA 1.0.5.

The runtime never reads Excel. This offline tool validates the fixed inputs,
normalizes each maintenance-workbook row, and writes deterministic JSON into
the Swift package resources.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple


ROOT = Path(__file__).resolve().parents[1]
DEFAULT_WORKBOOK = ROOT / "data/inputs/Mac_2010-2026_型号维修对照.xlsx"
DEFAULT_HARDWARE = (
    ROOT / "App/Sources/DeviceCapturePrototype/fixed-model-catalog.json"
)
DEFAULT_OUTPUT_DIR = ROOT / "App/Sources/DeviceCapturePrototype"

EXPECTED_WORKBOOK_SHA256 = (
    "4c8b3c87c5b9238444e0b638169edb3daf89a31b6ab654eeb5684a63c774e16b"
)
EXPECTED_UPSTREAM_COMMIT = "3301fe7d834a485b368cd7edf20f7535d6d598b4"
EXPECTED_RECORDS = 166
EXPECTED_IDENTIFIERS = 144
EXPECTED_A_NUMBERS = 92
EXPECTED_HARDWARE_RECORDS = 82

NS_MAIN = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
NS_REL = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}"
NS_PKG_REL = "{http://schemas.openxmlformats.org/package/2006/relationships}"
CELL_REF = re.compile(r"^([A-Z]+)(\d+)$")
A_NUMBER = re.compile(r"A\d{4}")
SIZE_INCH = re.compile(r"(\d+(?:\.\d+)?)\s*(?:-|\s)?inch|(\d+(?:\.\d+)?)\s*英寸", re.I)
PLACEHOLDER = re.compile(r"待核实|待录入|待确认")


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def column_index(ref: str) -> int:
    match = CELL_REF.match(ref)
    if not match:
        raise ValueError(f"invalid cell reference: {ref}")
    value = 0
    for letter in match.group(1):
        value = value * 26 + (ord(letter) - ord("A") + 1)
    return value - 1


def clean_text(value: Any) -> str:
    if value is None:
        return ""
    return str(value).replace("\r\n", "\n").strip()


def optional_text(raw: Any) -> Optional[str]:
    text = clean_text(raw)
    if not text or PLACEHOLDER.search(text):
        return None
    return text


def read_shared_strings(archive: zipfile.ZipFile) -> List[str]:
    name = "xl/sharedStrings.xml"
    if name not in archive.namelist():
        return []
    root = ET.fromstring(archive.read(name))
    strings: List[str] = []
    for item in root.findall(f"{NS_MAIN}si"):
        strings.append("".join(node.text or "" for node in item.iter(f"{NS_MAIN}t")))
    return strings


def workbook_sheet_path(archive: zipfile.ZipFile, sheet_name: str) -> str:
    workbook = ET.fromstring(archive.read("xl/workbook.xml"))
    rels = ET.fromstring(archive.read("xl/_rels/workbook.xml.rels"))
    relation_targets = {
        rel.attrib["Id"]: rel.attrib["Target"]
        for rel in rels.findall(f"{NS_PKG_REL}Relationship")
    }
    for sheet in workbook.findall(f".//{NS_MAIN}sheet"):
        if sheet.attrib.get("name") != sheet_name:
            continue
        rel_id = sheet.attrib.get(f"{NS_REL}id")
        target = relation_targets.get(rel_id or "")
        if not target:
            break
        return target.lstrip("/")
    raise ValueError(f"worksheet not found: {sheet_name}")


def cell_value(cell: ET.Element, shared_strings: Sequence[str]) -> Any:
    kind = cell.attrib.get("t", "")
    if kind == "inlineStr":
        return "".join(node.text or "" for node in cell.iter(f"{NS_MAIN}t"))
    raw = cell.find(f"{NS_MAIN}v")
    if raw is None or raw.text is None:
        return ""
    value = raw.text
    if kind == "s":
        return shared_strings[int(value)]
    if kind == "b":
        return value == "1"
    if kind in ("str", "e"):
        return value
    try:
        number = float(value)
    except ValueError:
        return value
    return int(number) if number.is_integer() else number


def read_worksheet(path: Path, sheet_name: str) -> Dict[int, Dict[int, Any]]:
    with zipfile.ZipFile(path) as archive:
        shared = read_shared_strings(archive)
        sheet_path = workbook_sheet_path(archive, sheet_name)
        root = ET.fromstring(archive.read(sheet_path))
    rows: Dict[int, Dict[int, Any]] = {}
    for row in root.findall(f".//{NS_MAIN}row"):
        row_number = int(row.attrib["r"])
        values: Dict[int, Any] = {}
        for cell in row.findall(f"{NS_MAIN}c"):
            ref = cell.attrib.get("r", "")
            values[column_index(ref)] = cell_value(cell, shared)
        rows[row_number] = values
    return rows


def normalized_architecture(raw: str, model_identifier: str) -> Tuple[str, Optional[str]]:
    text = clean_text(raw)
    source_override_raw: Optional[str] = None
    if model_identifier == "Mac14,8" and text.casefold() == "intel":
        source_override_raw = text
        return "apple_silicon", source_override_raw
    if text == "Apple Silicon":
        return "apple_silicon", source_override_raw
    if text == "Intel":
        return "intel", source_override_raw
    return "unknown", source_override_raw


def category_for(family: str, product_line: str) -> str:
    notebook_families = {"MacBook", "MacBook Air", "MacBook Pro", "MacBook Neo"}
    desktop_families = {"iMac", "iMac Pro", "Mac mini", "Mac Pro", "Mac Studio"}
    if family in notebook_families or product_line in {"MBP", "MBA", "MB"}:
        return "notebook"
    if family in desktop_families:
        return "desktop"
    return "unknown"


def size_label(raw: str, category: str) -> Optional[str]:
    match = SIZE_INCH.search(raw)
    if match:
        value = match.group(1) or match.group(2)
        return f"{value} 英寸"
    if category == "desktop":
        return None
    return None


def row_value(row: Dict[int, Any], index: int) -> Any:
    return row.get(index, "")


def build_model_catalog(workbook_path: Path) -> Dict[str, Any]:
    rows = read_worksheet(workbook_path, "Mac型号对照")
    expected_headers = {
        0: "对照表编号",
        6: "法规型号（A）",
        7: "机型标识符",
        15: "架构",
        44: "核实状态",
    }
    for index, expected in expected_headers.items():
        actual = clean_text(row_value(rows.get(6, {}), index))
        if actual != expected:
            raise ValueError(
                f"header mismatch at column {index}: expected {expected!r}, got {actual!r}"
            )

    records: List[Dict[str, Any]] = []
    for row_number in range(7, 173):
        row = rows.get(row_number, {})
        record_id = clean_text(row_value(row, 0))
        model_identifier = clean_text(row_value(row, 7))
        if not record_id or not model_identifier:
            raise ValueError(f"row {row_number} lacks record or model identifier")
        year_value = row_value(row, 2)
        if not isinstance(year_value, int):
            raise ValueError(f"row {row_number} has non-integer year: {year_value!r}")
        family = clean_text(row_value(row, 3))
        product_line = clean_text(row_value(row, 1))
        category = category_for(family, product_line)
        if category == "unknown":
            raise ValueError(f"row {row_number} has unknown family: {family!r}")
        architecture_raw = clean_text(row_value(row, 15))
        architecture, override = normalized_architecture(
            architecture_raw, model_identifier
        )
        a_numbers_raw = clean_text(row_value(row, 6))
        a_numbers = sorted(set(A_NUMBER.findall(a_numbers_raw)))
        if not a_numbers:
            raise ValueError(f"row {row_number} has no A number")
        size_raw = clean_text(row_value(row, 11))
        raw_fields = {
            "a_numbers_raw": a_numbers_raw,
            "chip_raw": clean_text(row_value(row, 9)),
            "cpu_gpu_raw": clean_text(row_value(row, 10)),
            "size_source_raw": size_raw,
            "original_macos_raw": clean_text(row_value(row, 12)),
            "max_macos_raw": clean_text(row_value(row, 13)),
            "recommended_os_raw": clean_text(row_value(row, 14)),
            "notes_raw": clean_text(row_value(row, 45)),
            "fast_identity_label_raw": clean_text(row_value(row, 46)),
        }
        uncertainties = [
            name
            for name, value in raw_fields.items()
            if PLACEHOLDER.search(value)
        ]
        if override is not None:
            uncertainties.append("architecture_source_override")
        verification_raw = clean_text(row_value(row, 44))
        verification = (
            "verified" if verification_raw.startswith("已核实") else "limited"
        )
        series_raw = clean_text(row_value(row, 4))
        series = series_raw.split("/", 1)[0].strip() or family
        records.append(
            {
                "record_id": record_id,
                "model_identifier": model_identifier,
                "marketing_name": clean_text(row_value(row, 5)),
                "a_numbers": a_numbers,
                "a_numbers_raw": a_numbers_raw,
                "a_numbers_state": (
                    "pending" if PLACEHOLDER.search(a_numbers_raw) else "value"
                ),
                "year": year_value,
                "product_line": product_line,
                "family": family,
                "category": category,
                "series": series,
                "size_label": size_label(size_raw, category),
                "size_state": (
                    "pending"
                    if PLACEHOLDER.search(size_raw)
                    else ("not_applicable" if category == "desktop" else "value")
                ),
                "size_source_raw": size_raw,
                "chip": optional_text(row_value(row, 9)),
                "chip_state": (
                    "pending"
                    if PLACEHOLDER.search(clean_text(row_value(row, 9)))
                    else ("value" if optional_text(row_value(row, 9)) else "not_in_catalog")
                ),
                "chip_raw": raw_fields["chip_raw"],
                "cpu_gpu_raw": raw_fields["cpu_gpu_raw"],
                "original_macos_raw": raw_fields["original_macos_raw"],
                "max_macos_raw": raw_fields["max_macos_raw"],
                "recommended_os_raw": raw_fields["recommended_os_raw"],
                "architecture": architecture,
                "architecture_state": (
                    "source_corrected" if override else (
                        "value" if architecture != "unknown" else "not_in_catalog"
                    )
                ),
                "architecture_raw": architecture_raw,
                "architecture_source_override_raw": override,
                "emc": clean_text(row_value(row, 8)),
                "verification": verification,
                "verification_raw": verification_raw,
                "notes_raw": raw_fields["notes_raw"],
                "fast_identity_label_raw": raw_fields["fast_identity_label_raw"],
                "source_ids": ["MRA-WORKBOOK"],
                "uncertainties": uncertainties,
            }
        )

    records.sort(key=lambda item: item["record_id"])
    identifiers = {item["model_identifier"] for item in records}
    a_numbers = {
        number for item in records for number in item["a_numbers"]
    }
    return {
        "schema_version": 2,
        "catalog_as_of": "2026-11-12",
        "source_sha256": {
            "repair_workbook": sha256(workbook_path),
        },
        "record_count": len(records),
        "model_identifier_count": len(identifiers),
        "a_number_count": len(a_numbers),
        "records": records,
    }


def build_hardware_catalog(
    hardware_path: Path,
    model_catalog: Dict[str, Any],
) -> Dict[str, Any]:
    source = json.loads(hardware_path.read_text(encoding="utf-8"))
    if source.get("schema_version") != 1:
        raise ValueError("fixed hardware source schema must be 1")
    if source.get("upstream_commit") != EXPECTED_UPSTREAM_COMMIT:
        raise ValueError("fixed libirecovery commit mismatch")
    records: List[Dict[str, Any]] = []
    for entry in source.get("entries", []):
        product_type = clean_text(entry.get("product_type"))
        model_identifier = clean_text(entry.get("model_identifier"))
        if not product_type or not model_identifier:
            raise ValueError("hardware entry lacks ProductType or model identifier")
        classification = clean_text(entry.get("classification"))
        records.append(
            {
                "hardware_profile_id": "HW-" + re.sub(
                    r"[^A-Za-z0-9]+", "-", product_type
                ).strip("-"),
                "product_type": product_type,
                "bridge_product_type": (
                    product_type if classification.casefold() == "t2" else None
                ),
                "hardware_code": clean_text(entry.get("hardware_code")),
                "cpid": entry.get("cpid"),
                "bdid": entry.get("bdid"),
                "classification": classification,
                "model_identifier": model_identifier,
                "source": clean_text(entry.get("source")),
                "verification": "public_catalog",
            }
        )
    records.sort(key=lambda item: item["hardware_profile_id"])
    return {
        "schema_version": 1,
        "upstream": "libirecovery",
        "upstream_commit": EXPECTED_UPSTREAM_COMMIT,
        "source_sha256": {
            "fixed_hardware_catalog": sha256(hardware_path),
            "repair_workbook": model_catalog["source_sha256"]["repair_workbook"],
        },
        "record_count": len(records),
        "records": records,
    }


def validate_models(model_catalog: Dict[str, Any]) -> None:
    if model_catalog["source_sha256"]["repair_workbook"] != EXPECTED_WORKBOOK_SHA256:
        raise ValueError("repair workbook SHA-256 mismatch")
    if model_catalog["record_count"] != EXPECTED_RECORDS:
        raise ValueError("record count mismatch")
    if model_catalog["model_identifier_count"] != EXPECTED_IDENTIFIERS:
        raise ValueError("model identifier count mismatch")
    if model_catalog["a_number_count"] != EXPECTED_A_NUMBERS:
        raise ValueError("A number count mismatch")
    records = model_catalog["records"]
    record_ids = [item["record_id"] for item in records]
    if set(record_ids) != {f"MAC-{index:04d}" for index in range(1, 167)}:
        raise ValueError("record IDs are not the expected stable set")
    if set(item["category"] for item in records) != {"notebook", "desktop"}:
        raise ValueError("unexpected category")

    a2141 = [
        item for item in records if "A2141" in item["a_numbers"]
    ]
    if {item["model_identifier"] for item in a2141} != {
        "MacBookPro16,1",
        "MacBookPro16,4",
    } or {item["year"] for item in a2141} != {2019}:
        raise ValueError("A2141 relation mismatch")

    mac18_2 = [
        item for item in records if item["model_identifier"] == "Mac18,2"
    ]
    if len(mac18_2) != 2 or any(
        set(item["a_numbers"]) != {"A3589", "A3590"} for item in mac18_2
    ):
        raise ValueError("Mac18,2 A-number relation mismatch")

    mac14_8 = [
        item for item in records if item["model_identifier"] == "Mac14,8"
    ]
    if len(mac14_8) != 2 or any(
        item["architecture"] != "apple_silicon" for item in mac14_8
    ):
        raise ValueError("Mac14,8 normalized architecture mismatch")
    if any(
        item["architecture_source_override_raw"] != "Intel"
        for item in mac14_8
    ):
        raise ValueError("Mac14,8 raw override was not preserved")


def validate_hardware(
    hardware_catalog: Dict[str, Any],
    model_catalog: Dict[str, Any],
) -> None:
    records = hardware_catalog["records"]
    if len(records) != EXPECTED_HARDWARE_RECORDS:
        raise ValueError("fixed hardware record count mismatch")
    model_ids = {
        item["model_identifier"] for item in model_catalog["records"]
    }
    missing = {
        item["model_identifier"]
        for item in records
        if item["model_identifier"] not in model_ids
        and item["model_identifier"] != "ADP3,2"
    }
    if missing:
        raise ValueError(f"hardware model identifiers absent from workbook: {sorted(missing)}")
    for field, selector in {
        "product_type": lambda item: item["product_type"].casefold(),
        "hardware_code": lambda item: item["hardware_code"].casefold(),
        "cpid_bdid": lambda item: (item["cpid"], item["bdid"]),
        "hardware_profile_id": lambda item: item["hardware_profile_id"],
    }.items():
        duplicates = [
            key
            for key, count in Counter(selector(item) for item in records).items()
            if count > 1
        ]
        if duplicates:
            raise ValueError(f"duplicate hardware {field}: {duplicates}")


def json_bytes(value: Any) -> bytes:
    return (
        json.dumps(
            value,
            ensure_ascii=False,
            indent=2,
            sort_keys=True,
        )
        + "\n"
    ).encode("utf-8")


def write_atomic(path: Path, payload: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        stream.write(payload)
    temporary.replace(path)


def build_all(
    workbook_path: Path,
    hardware_path: Path,
) -> Tuple[Dict[str, Any], Dict[str, Any], bytes, bytes]:
    model_catalog = build_model_catalog(workbook_path)
    validate_models(model_catalog)
    hardware_catalog = build_hardware_catalog(hardware_path, model_catalog)
    validate_hardware(hardware_catalog, model_catalog)
    return (
        model_catalog,
        hardware_catalog,
        json_bytes(model_catalog),
        json_bytes(hardware_catalog),
    )


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--workbook", type=Path, default=DEFAULT_WORKBOOK)
    parser.add_argument("--hardware", type=Path, default=DEFAULT_HARDWARE)
    parser.add_argument("--output-dir", type=Path, default=DEFAULT_OUTPUT_DIR)
    parser.add_argument(
        "--check",
        action="store_true",
        help="Generate in memory and compare with existing output without writing",
    )
    args = parser.parse_args(argv)

    model, hardware, model_payload, hardware_payload = build_all(
        args.workbook, args.hardware
    )
    model_path = args.output_dir / "mac-model-catalog.v2.json"
    hardware_output = args.output_dir / "mac-hardware-identity.v1.json"
    if args.check:
        failures = []
        for path, payload in (
            (model_path, model_payload),
            (hardware_output, hardware_payload),
        ):
            if not path.is_file() or path.read_bytes() != payload:
                failures.append(str(path))
        if failures:
            print("identity catalog output is stale:", file=sys.stderr)
            for path in failures:
                print(path, file=sys.stderr)
            return 1
    else:
        write_atomic(model_path, model_payload)
        write_atomic(hardware_output, hardware_payload)

    print(
        "records={records} identifiers={identifiers} a_numbers={a_numbers} "
        "hardware={hardware}".format(
            records=model["record_count"],
            identifiers=model["model_identifier_count"],
            a_numbers=model["a_number_count"],
            hardware=hardware["record_count"],
        )
    )
    print(f"model_catalog_sha256={hashlib.sha256(model_payload).hexdigest()}")
    print(f"hardware_catalog_sha256={hashlib.sha256(hardware_payload).hexdigest()}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
