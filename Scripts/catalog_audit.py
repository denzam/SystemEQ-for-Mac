#!/usr/bin/env python3
"""Read-only audit and semantic diff for the bundled EQ catalog database.

The audit is intentionally independent of the database generator: it reads the
base and head SQLite files, verifies the schema/data contract used by the app
and builder, and prints a bounded semantic report. Structural failures and
unreadable databases exit non-zero; allowed catalog changes exit zero.
"""

from __future__ import annotations

import argparse
import collections
import contextlib
import ctypes
import dataclasses
import datetime
import math
import os
import re
import sqlite3
import stat
import sys
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Sequence, Set, Tuple

INT32_MAX = 2_147_483_647
ALLOWED_FILTER_TYPES = frozenset({"PK", "LS", "HS", "LSC", "HSC"})
EXPECTED_METADATA_KEYS = frozenset({"version", "build_date", "source", "schema_version"})
ALLOWED_FTS_SHADOWS = frozenset(
    {"headphones_fts_data", "headphones_fts_idx", "headphones_fts_docsize", "headphones_fts_config"}
)
SWIFT_WHITESPACE = (
    "\u0009\u000a\u000b\u000c\u000d\u0020\u0085\u00a0\u1680"
    + "".join(chr(code) for code in range(0x2000, 0x200C))
    + "\u2028\u2029\u202f\u205f\u3000"
)
EXPECTED_FTS_SHADOW_COLUMNS = {
    "headphones_fts_data": [("id", "INTEGER", 0, None, 1, 0), ("block", "BLOB", 0, None, 0, 0)],
    "headphones_fts_idx": [
        ("segid", "", 1, None, 1, 0),
        ("term", "", 1, None, 2, 0),
        ("pgno", "", 0, None, 0, 0),
    ],
    "headphones_fts_docsize": [("id", "INTEGER", 0, None, 1, 0), ("sz", "BLOB", 0, None, 0, 0)],
    "headphones_fts_config": [("k", "", 1, None, 1, 0), ("v", "", 0, None, 0, 0)],
}
_FTS_SHADOW_SQL = {
    "headphones_fts_data": "CREATE TABLE 'headphones_fts_data'(id INTEGER PRIMARY KEY, block BLOB)",
    "headphones_fts_idx": (
        "CREATE TABLE 'headphones_fts_idx'(segid, term, pgno, PRIMARY KEY(segid, term)) WITHOUT ROWID"
    ),
    "headphones_fts_docsize": "CREATE TABLE 'headphones_fts_docsize'(id INTEGER PRIMARY KEY, sz BLOB)",
    "headphones_fts_config": "CREATE TABLE 'headphones_fts_config'(k PRIMARY KEY, v) WITHOUT ROWID",
}
DATE_RE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}\Z")


ASCII_WHITESPACE = " \t\r\n\f\v"


def normalize_sql(sql: str) -> str:
    text = sql.strip(ASCII_WHITESPACE)
    if text.endswith(";"):
        text = text[:-1].rstrip(ASCII_WHITESPACE)
    text = re.sub(r"[ \t\r\n\f\v]+", " ", text).lower()
    return re.sub(r"[ \t\r\n\f\v]*([(),])[ \t\r\n\f\v]*", r"\1", text)


EXPECTED_FTS_SHADOW_DDL = {name: normalize_sql(sql) for name, sql in _FTS_SHADOW_SQL.items()}

_SYSTEM_TABLE_SQL = {
    "sqlite_sequence": "CREATE TABLE sqlite_sequence(name,seq)",
    "sqlite_stat1": "CREATE TABLE sqlite_stat1(tbl,idx,stat)",
    "sqlite_stat2": "CREATE TABLE sqlite_stat2(tbl,idx,sampleno,sample)",
    "sqlite_stat3": "CREATE TABLE sqlite_stat3(tbl,idx,neq,nlt,ndlt,sample)",
    "sqlite_stat4": "CREATE TABLE sqlite_stat4(tbl,idx,neq,nlt,ndlt,sample)",
}
EXPECTED_SYSTEM_TABLE_DDL = {
    name: normalize_sql(sql) for name, sql in _SYSTEM_TABLE_SQL.items()
}
EXPECTED_SYSTEM_TABLE_COLUMNS = {
    "sqlite_sequence": ("name", "seq"),
    "sqlite_stat1": ("tbl", "idx", "stat"),
    "sqlite_stat2": ("tbl", "idx", "sampleno", "sample"),
    "sqlite_stat3": ("tbl", "idx", "neq", "nlt", "ndlt", "sample"),
    "sqlite_stat4": ("tbl", "idx", "neq", "nlt", "ndlt", "sample"),
}


def swift_trim(value: str) -> str:
    """Approximate Swift CharacterSet.whitespacesAndNewlines (includes NBSP)."""
    return value.strip(SWIFT_WHITESPACE)


_TABLE_SQL = {
    "headphones": """
CREATE TABLE headphones (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    brand TEXT NOT NULL,
    model TEXT NOT NULL,
    type TEXT NOT NULL,
    source TEXT NOT NULL,
    measurement_rig TEXT,
    UNIQUE(brand, model, source)
)""",
    "presets": """
CREATE TABLE presets (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    headphone_id INTEGER NOT NULL,
    source TEXT NOT NULL,
    author TEXT NOT NULL,
    target_curve TEXT NOT NULL,
    measurement_rig TEXT DEFAULT '',
    preamp_gain REAL NOT NULL,
    is_hand_crafted INTEGER DEFAULT 0,
    is_recommended INTEGER DEFAULT 0,
    date_created TEXT,
    FOREIGN KEY (headphone_id) REFERENCES headphones(id)
)""",
    "fixed_band_10": """
CREATE TABLE fixed_band_10 (
    preset_id INTEGER NOT NULL,
    band_index INTEGER NOT NULL,
    frequency REAL NOT NULL,
    gain REAL NOT NULL,
    PRIMARY KEY (preset_id, band_index),
    FOREIGN KEY (preset_id) REFERENCES presets(id)
)""",
    "graphic_eq_31": """
CREATE TABLE graphic_eq_31 (
    preset_id INTEGER NOT NULL,
    band_index INTEGER NOT NULL,
    frequency REAL NOT NULL,
    gain REAL NOT NULL,
    PRIMARY KEY (preset_id, band_index),
    FOREIGN KEY (preset_id) REFERENCES presets(id)
)""",
    "parametric_bands": """
CREATE TABLE parametric_bands (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    preset_id INTEGER NOT NULL,
    band_index INTEGER NOT NULL,
    filter_type TEXT NOT NULL,
    frequency REAL NOT NULL,
    gain REAL NOT NULL,
    q_factor REAL NOT NULL,
    FOREIGN KEY (preset_id) REFERENCES presets(id)
)""",
    "metadata": """
CREATE TABLE metadata (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
)""",
    "headphones_fts": """
CREATE VIRTUAL TABLE headphones_fts USING fts5(
    brand, model, type, source, content=headphones, content_rowid=id
)""",
}
EXPECTED_TABLE_DDL = {name: normalize_sql(sql) for name, sql in _TABLE_SQL.items()}

_INDEX_SQL = {
    "idx_headphones_brand": "CREATE INDEX idx_headphones_brand ON headphones(brand)",
    "idx_headphones_model": "CREATE INDEX idx_headphones_model ON headphones(model)",
    "idx_presets_headphone": "CREATE INDEX idx_presets_headphone ON presets(headphone_id)",
    "idx_presets_recommended": "CREATE INDEX idx_presets_recommended ON presets(is_recommended)",
}
EXPECTED_INDEX_DDL = {name: normalize_sql(sql) for name, sql in _INDEX_SQL.items()}
EXPECTED_AUTOINDEXES = frozenset(
    {
        "sqlite_autoindex_headphones_1",
        "sqlite_autoindex_fixed_band_10_1",
        "sqlite_autoindex_graphic_eq_31_1",
        "sqlite_autoindex_metadata_1",
    }
)


class AuditErrorLog:
    def __init__(self, limit: int = 200) -> None:
        self.limit = limit
        self.messages: List[str] = []
        self.total = 0

    def add(self, message: str) -> None:
        self.total += 1
        if len(self.messages) < self.limit:
            self.messages.append(message)

    def __bool__(self) -> bool:
        return self.total > 0

    def lines(self) -> List[str]:
        result = list(self.messages)
        if self.total > len(self.messages):
            result.append(f"... and {self.total - len(self.messages)} more issue(s)")
        return result


@dataclasses.dataclass
class CatalogSnapshot:
    metadata: Dict[str, str]
    headphones: Dict[Tuple[str, str, str], Tuple[str, str]]
    presets: Dict[Tuple[Tuple[str, str, str], str, str], "collections.Counter[tuple]"]


@dataclasses.dataclass
class DatabaseAudit:
    path: str
    log: AuditErrorLog
    metadata: Dict[str, str]
    snapshot: Optional[CatalogSnapshot]
    read_identity: Optional[Tuple[int, int]] = None
    read_state: Optional[Tuple[int, int, int, int, int]] = None


def _storage_ok(storage: str, allowed: Iterable[str]) -> bool:
    return storage in set(allowed)


def _float32(value: float) -> float:
    try:
        return ctypes.c_float(value).value
    except (OverflowError, ValueError):
        return math.inf if value > 0 else -math.inf


def _check_text(
    value: object,
    storage: str,
    label: str,
    log: AuditErrorLog,
    *,
    required_nonempty: bool = False,
    allow_null: bool = False,
) -> Optional[str]:
    if storage == "null":
        if not allow_null:
            log.add(f"data: {label}: NULL is not allowed")
        return None
    if storage != "text":
        log.add(f"data: {label}: SQLite type {storage}, expected text")
        return None
    if not isinstance(value, str):
        log.add(f"data: {label}: value is not text")
        return None
    if "\x00" in value:
        log.add(f"data: {label}: contains NUL")
    if required_nonempty and swift_trim(value) == "":
        log.add(f"data: {label}: empty/blank text")
    return value


def _check_integer(
    value: object,
    storage: str,
    label: str,
    log: AuditErrorLog,
    *,
    minimum: Optional[int] = None,
    maximum: Optional[int] = None,
) -> Optional[int]:
    if storage != "integer":
        log.add(f"data: {label}: SQLite type {storage}, expected integer")
        return None
    if not isinstance(value, int):
        log.add(f"data: {label}: value is not an integer")
        return None
    if minimum is not None and value < minimum:
        log.add(f"data: {label}: {value} is below {minimum}")
        return value
    if maximum is not None and value > maximum:
        log.add(f"data: {label}: {value} is above {maximum}")
        return value
    return value


def _check_number(
    value: object,
    storage: str,
    label: str,
    log: AuditErrorLog,
) -> Optional[float]:
    if storage not in ("real", "integer"):
        log.add(f"data: {label}: SQLite type {storage}, expected numeric")
        return None
    if not isinstance(value, (int, float)):
        log.add(f"data: {label}: value is not numeric")
        return None
    number = float(value)
    if not math.isfinite(number):
        log.add(f"data: {label}: non-finite numeric value")
        return None
    return number


def _check_float32_lossless(
    value: float,
    label: str,
    log: AuditErrorLog,
    *,
    require_positive: bool = False,
    preserve_nonzero: bool = False,
) -> Optional[float]:
    converted = _float32(value)
    if not math.isfinite(converted):
        log.add(f"data: {label}: Float32 overflow for {value!r}")
        return None
    if require_positive and converted <= 0:
        log.add(f"data: {label}: Float32 value is not positive for {value!r}")
        return None
    if preserve_nonzero and value != 0.0 and converted == 0.0:
        log.add(f"data: {label}: Float32 underflow to zero for {value!r}")
        return None
    return converted


def _validate_schema(conn: sqlite3.Connection, log: AuditErrorLog) -> bool:
    before = log.total
    rows = conn.execute("SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name").fetchall()
    tables: Dict[str, str] = {}
    indexes: Dict[str, Optional[str]] = {}
    triggers: List[str] = []
    views: List[str] = []
    for kind, name, table_name, sql in rows:
        if kind == "table":
            tables[str(name)] = str(sql or "")
        elif kind == "index":
            indexes[str(name)] = sql
        elif kind == "trigger":
            triggers.append(str(name))
        elif kind == "view":
            views.append(str(name))
    for name, expected in EXPECTED_TABLE_DDL.items():
        if name not in tables:
            log.add(f"schema: missing table {name}")
        elif normalize_sql(tables[name]) != expected:
            log.add(f"schema: table {name} does not match the database contract")
    for name in sorted(tables):
        if name in EXPECTED_TABLE_DDL or name in ALLOWED_FTS_SHADOWS:
            continue
        if name in EXPECTED_SYSTEM_TABLE_DDL:
            if normalize_sql(tables[name]) != EXPECTED_SYSTEM_TABLE_DDL[name]:
                log.add(f"schema: system table {name} does not match the SQLite contract")
            try:
                system_info = conn.execute(f"PRAGMA table_xinfo({name})").fetchall()
            except sqlite3.Error as exc:
                log.add(f"schema: cannot inspect system table {name}: {exc}")
                continue
            actual_columns = [str(row[1]).casefold() for row in system_info]
            if actual_columns != list(EXPECTED_SYSTEM_TABLE_COLUMNS[name]):
                log.add(f"schema: system table {name} columns do not match the SQLite contract")
            continue
        log.add(f"schema: unexpected table {name}")
    if "sqlite_sequence" not in tables:
        log.add("schema: missing system table sqlite_sequence")
    if "headphones_fts" in tables:
        for shadow in sorted(ALLOWED_FTS_SHADOWS):
            if shadow not in tables:
                log.add(f"schema: missing FTS shadow table {shadow}")
                continue
            try:
                info = conn.execute(f"PRAGMA table_xinfo({shadow})").fetchall()
            except sqlite3.Error as exc:
                log.add(f"schema: cannot inspect FTS shadow table {shadow}: {exc}")
                continue
            actual_columns = [
                (row[1], row[2], row[3], row[4], row[5], row[6]) for row in info
            ]
            if actual_columns != EXPECTED_FTS_SHADOW_COLUMNS[shadow]:
                log.add(f"schema: FTS shadow table {shadow} does not match the database contract")
            if normalize_sql(tables[shadow]) != EXPECTED_FTS_SHADOW_DDL[shadow]:
                log.add(f"schema: FTS shadow table {shadow} DDL does not match the database contract")
            try:
                fk_info = conn.execute(f"PRAGMA foreign_key_list({shadow})").fetchall()
            except sqlite3.Error as exc:
                log.add(f"schema: cannot inspect FTS shadow foreign keys {shadow}: {exc}")
                continue
            if fk_info:
                log.add(f"schema: unexpected foreign key on FTS shadow table {shadow}")
    for name, expected in EXPECTED_INDEX_DDL.items():
        if name not in indexes:
            log.add(f"schema: missing index {name}")
        elif normalize_sql(str(indexes[name] or "")) != expected:
            log.add(f"schema: index {name} does not match the database contract")
    for name in sorted(indexes):
        if name in EXPECTED_INDEX_DDL or name in EXPECTED_AUTOINDEXES:
            continue
        log.add(f"schema: unexpected index {name}")
    for name in sorted(EXPECTED_AUTOINDEXES):
        if name not in indexes:
            log.add(f"schema: missing expected autoindex {name}")
    for name in triggers:
        log.add(f"schema: unexpected trigger {name}")
    for name in views:
        log.add(f"schema: unexpected view {name}")
    return log.total == before


def _validate_metadata(conn: sqlite3.Connection, log: AuditErrorLog) -> Dict[str, str]:
    result: Dict[str, str] = {}
    rows = conn.execute("SELECT key, value, typeof(key), typeof(value) FROM metadata ORDER BY key").fetchall()
    if len(rows) != len(EXPECTED_METADATA_KEYS):
        log.add(f"metadata: expected {len(EXPECTED_METADATA_KEYS)} rows, found {len(rows)}")
    for key, value, key_type, value_type in rows:
        k = _check_text(key, str(key_type), "metadata.key", log)
        v = _check_text(value, str(value_type), f"metadata[{key!r}].value", log)
        if k is not None:
            if k in result:
                log.add(f"metadata: duplicate key {k!r}")
            result[k] = v if v is not None else ""
    missing = sorted(EXPECTED_METADATA_KEYS - set(result))
    extra = sorted(set(result) - EXPECTED_METADATA_KEYS)
    if missing:
        log.add(f"metadata: missing keys {missing}")
    if extra:
        log.add(f"metadata: unexpected keys {extra}")
    for key in ("source", "schema_version"):
        expected = "AutoEQ" if key == "source" else "1"
        if key in result and result[key] != expected:
            log.add(f"metadata: {key} must be exactly {expected!r}, got {result[key]!r}")
    dates: Dict[str, str] = {}
    for key in ("version", "build_date"):
        if key not in result:
            continue
        raw = result[key]
        if not DATE_RE.fullmatch(raw):
            log.add(f"metadata: {key} must be an exact YYYY-MM-DD string without whitespace, got {raw!r}")
            continue
        try:
            datetime.date.fromisoformat(raw)
        except ValueError:
            log.add(f"metadata: {key} is not a valid calendar date: {raw!r}")
            continue
        dates[key] = raw
    if "version" in dates and "build_date" in dates and dates["version"] != dates["build_date"]:
        log.add(f"metadata: version {dates['version']!r} != build_date {dates['build_date']!r}")
    return result


def _validate_catalog_data(conn: sqlite3.Connection, log: AuditErrorLog) -> CatalogSnapshot:
    # Headphones
    headphones_by_id: Dict[int, Tuple[Tuple[str, str, str], str, str]] = {}
    headphones_snapshot: Dict[Tuple[str, str, str], Tuple[str, str]] = {}
    for row in conn.execute(
        "SELECT id, typeof(id), brand, typeof(brand), model, typeof(model), type, typeof(type), "
        "source, typeof(source), measurement_rig, typeof(measurement_rig) FROM headphones ORDER BY id"
    ):
        hid, hid_type, brand, brand_t, model, model_t, type_v, type_t, source, source_t, rig, rig_t = row
        hid_ok = _check_integer(hid, str(hid_type), "headphones.id", log, minimum=1, maximum=INT32_MAX)
        brand_v = _check_text(brand, str(brand_t), "headphones.brand", log, required_nonempty=True)
        model_v = _check_text(model, str(model_t), "headphones.model", log, required_nonempty=True)
        type_ok = _check_text(type_v, str(type_t), "headphones.type", log, required_nonempty=True)
        source_v = _check_text(source, str(source_t), "headphones.source", log, required_nonempty=True)
        rig_v = _check_text(rig, str(rig_t), "headphones.measurement_rig", log, required_nonempty=True)
        if brand_v is None or model_v is None or source_v is None:
            continue
        key = (brand_v, model_v, source_v)
        if key in headphones_snapshot:
            log.add(f"data: duplicate headphone natural key {key!r}")
        elif type_ok is not None and rig_v is not None and hid_ok is not None:
            headphones_by_id[hid_ok] = (key, type_ok, rig_v)
            headphones_snapshot[key] = (type_ok, rig_v)

    # Presets
    preset_info: Dict[int, Dict[str, object]] = {}
    preset_count = 0
    for row in conn.execute(
        "SELECT id, typeof(id), headphone_id, typeof(headphone_id), source, typeof(source), "
        "author, typeof(author), target_curve, typeof(target_curve), measurement_rig, "
        "typeof(measurement_rig), preamp_gain, typeof(preamp_gain), is_hand_crafted, "
        "typeof(is_hand_crafted), is_recommended, typeof(is_recommended), date_created, "
        "typeof(date_created) FROM presets ORDER BY id"
    ):
        (
            pid, pid_t, hid, hid_t, source, source_t, author, author_t, target, target_t,
            rig, rig_t, preamp, preamp_t, hand, hand_t, rec, rec_t, created, created_t,
        ) = row
        preset_count += 1
        pid_ok = _check_integer(pid, str(pid_t), "presets.id", log, minimum=1, maximum=INT32_MAX)
        hid_ok = _check_integer(hid, str(hid_t), "presets.headphone_id", log, minimum=1, maximum=INT32_MAX)
        source_v = _check_text(source, str(source_t), "presets.source", log, required_nonempty=True)
        author_v = _check_text(author, str(author_t), "presets.author", log, required_nonempty=True)
        target_v = _check_text(
            target,
            str(target_t),
            "presets.target_curve",
            log,
            required_nonempty=source_v == "community",
        )
        rig_v = _check_text(rig, str(rig_t), "presets.measurement_rig", log, required_nonempty=True)
        created_v = _check_text(
            created, str(created_t), "presets.date_created", log, required_nonempty=True
        )
        preamp_v = _check_number(preamp, str(preamp_t), "presets.preamp_gain", log)
        if preamp_v is not None:
            _check_float32_lossless(
                preamp_v, "presets.preamp_gain", log, preserve_nonzero=True
            )
            if abs(preamp_v) > 40:
                log.add(f"data: presets.id={pid}: preamp_gain {preamp_v!r} outside |x| <= 40")
            if source_v == "community" and not (-20 <= preamp_v <= 0):
                log.add(f"data: presets.id={pid}: community preamp_gain {preamp_v!r} outside [-20, 0]")
        hand_v = _check_integer(hand, str(hand_t), "presets.is_hand_crafted", log, minimum=0, maximum=1)
        rec_v = _check_integer(rec, str(rec_t), "presets.is_recommended", log, minimum=0, maximum=1)
        if hid_ok is not None and hid_ok not in headphones_by_id:
            log.add(f"data: presets.id={pid}: unknown headphone_id {hid_ok}")
        if pid_ok is not None and source_v is not None and author_v is not None and rig_v is not None:
            head_key = headphones_by_id.get(hid_ok, (("", "", ""), "", ""))[0] if hid_ok is not None else ("", "", "")
            preset_info[pid_ok] = {
                "headphone_id": hid_ok,
                "headphone_key": head_key,
                "source": source_v,
                "author": author_v,
                "target_curve": target_v if target_v is not None else "",
                "measurement_rig": rig_v,
                "preamp": preamp_v if preamp_v is not None else float("nan"),
                "hand": hand_v if hand_v is not None else -1,
                "rec": rec_v if rec_v is not None else -1,
                "date_created": created_v,
            }
    if preset_count == 0:
        log.add("data: presets table is empty")

    # Fixed 10-band and graphic 31-band data
    def load_bands(table: str, limit_index: int) -> Dict[int, Dict[int, Tuple[float, float]]]:
        result: Dict[int, Dict[int, Tuple[float, float]]] = {}
        for row in conn.execute(
            f"SELECT preset_id, typeof(preset_id), band_index, typeof(band_index), frequency, "
            f"typeof(frequency), gain, typeof(gain) FROM {table} ORDER BY preset_id, band_index"
        ):
            preset_id, preset_t, band_index, band_t, frequency, freq_t, gain, gain_t = row
            pid = _check_integer(preset_id, str(preset_t), f"{table}.preset_id", log, minimum=1, maximum=INT32_MAX)
            idx = _check_integer(band_index, str(band_t), f"{table}.band_index", log)
            freq = _check_number(frequency, str(freq_t), f"{table}.frequency", log)
            gain_v = _check_number(gain, str(gain_t), f"{table}.gain", log)
            if freq is not None and freq <= 0:
                log.add(f"data: {table} preset_id={preset_id}: frequency must be > 0")
            if gain_v is not None:
                _check_float32_lossless(gain_v, f"{table}.gain", log, preserve_nonzero=True)
            if pid is None:
                continue
            if pid not in preset_info:
                log.add(f"data: {table}: preset_id {pid} does not reference a preset")
            if idx is None or freq is None or gain_v is None:
                continue
            if idx < 0 or idx > limit_index:
                log.add(f"data: {table}: band_index {idx} outside 0...{limit_index}")
            bucket = result.setdefault(pid, {})
            if idx in bucket:
                log.add(f"data: {table}: duplicate (preset_id={pid}, band_index={idx})")
            else:
                bucket[idx] = (freq, gain_v)
        return result

    fixed_map = load_bands("fixed_band_10", 9)
    graphic_map = load_bands("graphic_eq_31", 30)

    param_map: Dict[int, Dict[int, Tuple[str, float, float, float]]] = {}
    for row in conn.execute(
        "SELECT id, typeof(id), preset_id, typeof(preset_id), band_index, typeof(band_index), "
        "filter_type, typeof(filter_type), frequency, typeof(frequency), gain, typeof(gain), "
        "q_factor, typeof(q_factor) FROM parametric_bands ORDER BY preset_id, band_index, id"
    ):
        row_id, id_t, preset_id, preset_t, band_index, band_t, filter_type, filter_t, frequency, freq_t, gain, gain_t, q_factor, q_t = row
        _check_integer(row_id, str(id_t), "parametric_bands.id", log)
        pid = _check_integer(preset_id, str(preset_t), "parametric_bands.preset_id", log, minimum=1, maximum=INT32_MAX)
        idx = _check_integer(band_index, str(band_t), "parametric_bands.band_index", log)
        filter_v = _check_text(filter_type, str(filter_t), "parametric_bands.filter_type", log, required_nonempty=True)
        freq = _check_number(frequency, str(freq_t), "parametric_bands.frequency", log)
        gain_v = _check_number(gain, str(gain_t), "parametric_bands.gain", log)
        q_v = _check_number(q_factor, str(q_t), "parametric_bands.q_factor", log)
        if filter_v is not None and filter_v not in ALLOWED_FILTER_TYPES:
            log.add(f"data: parametric_bands.filter_type {filter_v!r} is not allowed")
        if freq is not None:
            if freq <= 0:
                log.add("data: parametric_bands.frequency must be > 0")
            elif not (20 <= freq <= 20000):
                log.add(f"data: parametric_bands.frequency {freq!r} outside 20...20000")
        if gain_v is not None:
            _check_float32_lossless(gain_v, "parametric_bands.gain", log, preserve_nonzero=True)
            if abs(gain_v) > 30:
                log.add(f"data: parametric_bands.gain {gain_v!r} outside |gain| <= 30")
        if q_v is not None:
            _check_float32_lossless(q_v, "parametric_bands.q_factor", log, require_positive=True)
            if q_v <= 0 or not (0.1 <= q_v <= 20):
                log.add(f"data: parametric_bands.q_factor {q_v!r} outside 0.1...20")
        if pid is None:
            continue
        if pid not in preset_info:
            log.add(f"data: parametric_bands: preset_id {pid} does not reference a preset")
        if idx is None or filter_v is None or freq is None or gain_v is None or q_v is None:
            continue
        if idx < 0:
            log.add(f"data: parametric_bands: negative band_index {idx}")
        bucket = param_map.setdefault(pid, {})
        if idx in bucket:
            log.add(f"data: parametric_bands: duplicate (preset_id={pid}, band_index={idx})")
        else:
            bucket[idx] = (filter_v, freq, gain_v, q_v)

    for pid, info in preset_info.items():
        fmap = fixed_map.get(pid, {})
        gmap = graphic_map.get(pid, {})
        pmap = param_map.get(pid, {})
        fc, gc, pc = len(fmap), len(gmap), len(pmap)
        if fc not in (0, 10):
            log.add(f"data: presets.id={pid}: fixed_band_10 count {fc} not in (0, 10)")
        if gc not in (0, 31):
            log.add(f"data: presets.id={pid}: graphic_eq_31 count {gc} not in (0, 31)")
        if info["source"] != "community" and fc == 0 and gc == 0:
            log.add(f"data: presets.id={pid}: non-community preset has neither fixed nor graphic bands")
        if pc < 1 or pc > 256:
            log.add(f"data: presets.id={pid}: parametric_bands count {pc} outside 1...256")
        if info["source"] == "community" and pc == 0:
            log.add(f"data: presets.id={pid}: community preset has no parametric bands")
        for table_name, band_map, limit in (
            ("fixed_band_10", fmap, 9),
            ("graphic_eq_31", gmap, 30),
            ("parametric_bands", pmap, 256),
        ):
            indices = sorted(band_map)
            expected = list(range(len(indices)))
            if indices != expected:
                log.add(
                    f"data: presets.id={pid}: {table_name} band_index values are not contiguous from 0"
                )
            if indices and (indices[0] < 0 or indices[-1] > limit):
                log.add(f"data: presets.id={pid}: {table_name} band_index outside valid range")

    # Build a hashable snapshot only after validation succeeded.
    if log:
        return CatalogSnapshot({}, {}, {})
    groups: Dict[Tuple[Tuple[str, str, str], str, str], "collections.Counter[tuple]"] = {}
    for pid, info in preset_info.items():
        fmap = fixed_map.get(pid, {})
        gmap = graphic_map.get(pid, {})
        pmap = param_map.get(pid, {})
        payload = (
            info["target_curve"],
            info["measurement_rig"],
            info["preamp"],
            info["hand"],
            info["rec"],
            tuple(sorted((idx, values[0], values[1]) for idx, values in fmap.items())),
            tuple(sorted((idx, values[0], values[1]) for idx, values in gmap.items())),
            tuple(
                sorted((idx, values[0], values[1], values[2], values[3]) for idx, values in pmap.items())
            ),
        )
        group = (info["headphone_key"], str(info["source"]), str(info["author"]))
        groups.setdefault(group, collections.Counter())[payload] += 1
    return CatalogSnapshot(
        metadata={},
        headphones=headphones_snapshot,
        presets=groups,
    )


def _validate_all_text_nul(conn: sqlite3.Connection, log: AuditErrorLog) -> None:
    try:
        tables = conn.execute(
            "SELECT name, sql FROM sqlite_master WHERE type='table' ORDER BY name"
        ).fetchall()
    except sqlite3.Error as exc:
        log.add(f"data: cannot enumerate tables for NUL scan: {exc}")
        return
    for table_name, table_sql in tables:
        if str(table_sql or "").lstrip().upper().startswith("CREATE VIRTUAL TABLE"):
            continue
        quoted_table = '"' + str(table_name).replace('"', '""') + '"'
        try:
            columns = [row[1] for row in conn.execute(f"PRAGMA table_xinfo({quoted_table})")]
        except sqlite3.Error as exc:
            log.add(f"data: cannot inspect table {table_name}: {exc}")
            continue
        for column in columns:
            quoted_column = '"' + str(column).replace('"', '""') + '"'
            try:
                rows = conn.execute(
                    f"SELECT {quoted_column} FROM {quoted_table} "
                    f"WHERE typeof({quoted_column})='text'"
                ).fetchall()
            except sqlite3.Error as exc:
                log.add(f"data: cannot inspect text {table_name}.{column}: {exc}")
                continue
            for (value,) in rows:
                if isinstance(value, str) and "\x00" in value:
                    log.add(f"data: {table_name}.{column}: contains NUL")
                    break


def _check_fts(conn: sqlite3.Connection, log: AuditErrorLog) -> None:
    """Check the external-content FTS index on an in-memory copy (no disk writes)."""
    memory = sqlite3.connect(":memory:")
    try:
        conn.backup(memory)
        memory.execute(
            "INSERT INTO headphones_fts(headphones_fts, rank) VALUES('integrity-check', 1)"
        )
        headphones_count = memory.execute("SELECT count(*) FROM headphones").fetchone()[0]
        fts_count = memory.execute("SELECT count(*) FROM headphones_fts").fetchone()[0]
        if headphones_count != fts_count:
            log.add(
                f"fts5: row count mismatch: headphones={headphones_count}, headphones_fts={fts_count}"
            )
        matched = False
        memory.execute("CREATE VIRTUAL TABLE fts_vocab USING fts5vocab('headphones_fts', 'row')")
        terms = memory.execute(
            "SELECT term FROM fts_vocab WHERE doc > 0 ORDER BY doc DESC, term LIMIT 20"
        ).fetchall()
        for (term,) in terms:
            try:
                count = memory.execute(
                    "SELECT count(*) FROM headphones_fts WHERE headphones_fts MATCH ?",
                    (f'"{str(term).replace(chr(34), chr(34) * 2)}"',),
                ).fetchone()[0]
            except sqlite3.Error as exc:
                log.add(f"fts5: MATCH query failed: {exc}")
                return
            if count > 0:
                matched = True
                break
        if not matched:
            log.add("fts5: MATCH query returned no rows for indexed terms")
    except sqlite3.Error as exc:
        log.add(f"fts5: integrity/search check failed: {exc}")
    finally:
        memory.close()


def _reject_active_sidecars(path: Path, log: AuditErrorLog) -> bool:
    for suffix in ("-wal", "-journal"):
        sidecar = Path(str(path) + suffix)
        try:
            info = os.lstat(sidecar)
        except FileNotFoundError:
            continue
        except OSError as exc:
            log.add(f"database: cannot inspect SQLite sidecar {sidecar}: {exc}")
            return False
        if stat.S_ISLNK(info.st_mode):
            log.add(f"database: SQLite {suffix} sidecar is a symlink; refusing to audit")
            return False
        if not stat.S_ISREG(info.st_mode):
            log.add(f"database: SQLite {suffix} sidecar is not a regular file; refusing to audit")
            return False
        if info.st_size > 0:
            log.add(
                f"database: active SQLite {suffix} sidecar present; refusing to audit uncheckpointed state"
            )
            return False
    return True


def audit_database(path: str, limit: int = 200) -> DatabaseAudit:
    p = Path(path)
    log = AuditErrorLog(limit=limit)
    metadata: Dict[str, str] = {}
    try:
        resolved = p.resolve()
    except OSError as exc:
        log.add(f"database: cannot resolve {path}: {exc}")
        return DatabaseAudit(path, log, metadata, None)
    open_flags = (
        os.O_RDONLY
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_NONBLOCK", 0)
    )
    try:
        input_fd = os.open(str(resolved), open_flags)
    except OSError as exc:
        log.add(f"database: file not found or not a regular file: {path}: {exc}")
        return DatabaseAudit(path, log, metadata, None)
    read_identity: Optional[Tuple[int, int]] = None
    try:
        try:
            stat_result = os.fstat(input_fd)
        except OSError as exc:
            log.add(f"database: cannot stat {path}: {exc}")
            return DatabaseAudit(path, log, metadata, None)
        read_identity = (stat_result.st_dev, stat_result.st_ino)
        if not stat.S_ISREG(stat_result.st_mode):
            log.add(f"database: file not found or not a regular file: {path}")
            return DatabaseAudit(path, log, metadata, None, read_identity)
        if stat_result.st_nlink > 1:
            log.add(
                f"database: hard-linked input ({stat_result.st_nlink} links) is not supported; refusing read-only audit"
            )
            return DatabaseAudit(path, log, metadata, None, read_identity)
        if not _reject_active_sidecars(resolved, log):
            return DatabaseAudit(path, log, metadata, None, read_identity)
        if sys.platform == "darwin":
            fd_prefix = "/dev/fd"
        else:
            fd_prefix = "/proc/self/fd"
        if not os.path.exists(f"{fd_prefix}/{input_fd}"):
            fd_prefix = "/dev/fd"
        try:
            uri = f"file:{fd_prefix}/{input_fd}?mode=ro&immutable=1"
            with contextlib.closing(sqlite3.connect(uri, uri=True)) as conn:
                conn.execute("PRAGMA query_only = ON")
                try:
                    integrity = [tuple(row) for row in conn.execute("PRAGMA integrity_check").fetchall()]
                    if integrity != [("ok",)]:
                        log.add(f"integrity_check failed: {integrity[:5]!r}")
                except sqlite3.Error as exc:
                    log.add(f"integrity_check error: {exc}")
                    return DatabaseAudit(path, log, metadata, None, read_identity)
                try:
                    fk = conn.execute("PRAGMA foreign_key_check").fetchall()
                    if fk:
                        log.add(f"foreign_key_check failed: {fk[:5]!r}")
                except sqlite3.Error as exc:
                    log.add(f"foreign_key_check error: {exc}")
                    return DatabaseAudit(path, log, metadata, None, read_identity)
                schema_ok = False
                try:
                    schema_ok = _validate_schema(conn, log)
                except sqlite3.Error as exc:
                    log.add(f"schema inspection failed: {exc}")
                if not schema_ok:
                    return DatabaseAudit(path, log, metadata, None, read_identity)
                try:
                    metadata = _validate_metadata(conn, log)
                except sqlite3.Error as exc:
                    log.add(f"metadata inspection failed: {exc}")
                    return DatabaseAudit(path, log, metadata, None, read_identity)
                snapshot = _validate_catalog_data(conn, log)
                _validate_all_text_nul(conn, log)
                _check_fts(conn, log)
                if log:
                    return DatabaseAudit(path, log, metadata, None, read_identity)
                if not _reject_active_sidecars(resolved, log):
                    return DatabaseAudit(path, log, metadata, None, read_identity)
                try:
                    final_stat = os.fstat(input_fd)
                    path_stat = os.stat(str(resolved))
                    original_path_stat = os.stat(str(p))
                except OSError as exc:
                    log.add(f"database: cannot re-stat {path} after reading: {exc}")
                    return DatabaseAudit(path, log, metadata, None, read_identity)
                if (original_path_stat.st_dev, original_path_stat.st_ino) != read_identity:
                    log.add(
                        f"database: input path changed during read-only audit: {path}"
                    )
                    return DatabaseAudit(path, log, metadata, None, read_identity)
                if (
                    final_stat.st_dev != stat_result.st_dev
                    or final_stat.st_ino != stat_result.st_ino
                    or final_stat.st_size != stat_result.st_size
                    or final_stat.st_mtime_ns != stat_result.st_mtime_ns
                ):
                    log.add(f"database: file changed during read-only audit: {path}")
                    return DatabaseAudit(path, log, metadata, None, read_identity)
                if (path_stat.st_dev, path_stat.st_ino) != read_identity:
                    log.add(f"database: path changed during read-only audit: {path}")
                    return DatabaseAudit(path, log, metadata, None, read_identity)
                snapshot.metadata = dict(metadata)
                return DatabaseAudit(
                    path,
                    log,
                    metadata,
                    snapshot,
                    read_identity,
                    (
                        final_stat.st_dev,
                        final_stat.st_ino,
                        final_stat.st_size,
                        final_stat.st_mtime_ns,
                        final_stat.st_ctime_ns,
                    ),
                )
        except (OSError, sqlite3.Error, ValueError) as exc:
            log.add(f"database read failed: {exc}")
            return DatabaseAudit(path, log, metadata, None, read_identity)
    finally:
        os.close(input_fd)

@dataclasses.dataclass
class DiffSection:
    limit: int
    count: int = 0
    examples: List[str] = dataclasses.field(default_factory=list)

    def bump(self, count: int = 1, example: Optional[str] = None) -> None:
        self.count += count
        if example is not None and len(self.examples) < self.limit:
            self.examples.append(example)


@dataclasses.dataclass
class SemanticDiff:
    sections: Dict[str, DiffSection]
    metadata_base: Dict[str, str]
    metadata_head: Dict[str, str]

    def counts(self) -> Dict[str, int]:
        return {name: section.count for name, section in self.sections.items()}


def _value_repr(value: object) -> str:
    return repr(value)


def _model_key_repr(key: Tuple[str, str, str]) -> str:
    return f"brand={key[0]!r} model={key[1]!r} source={key[2]!r}"


def _payload_summary(payload: tuple) -> str:
    target, rig, preamp, hand, rec, fixed, graphic, param = payload
    return (
        f"target_curve={target!r} rig={rig!r} preamp={preamp!r} "
        f"hand={hand} rec={rec} fixed={len(fixed)} graphic={len(graphic)} parametric={len(param)}"
    )


def _filters_diff(
    old: Tuple[tuple, ...], new: Tuple[tuple, ...]
) -> List[Tuple[int, Optional[tuple], Optional[tuple]]]:
    old_map = {entry[0]: entry[1:] for entry in old}
    new_map = {entry[0]: entry[1:] for entry in new}
    changes: List[Tuple[int, Optional[tuple], Optional[tuple]]] = []
    for index in sorted(set(old_map) | set(new_map)):
        before = old_map.get(index)
        after = new_map.get(index)
        if before != after:
            changes.append((index, before, after))
    return changes


def diff_snapshots(base: CatalogSnapshot, head: CatalogSnapshot, max_examples: int = 10) -> SemanticDiff:
    names = [
        "models_added",
        "models_removed",
        "model_type_changed",
        "model_rig_changed",
        "presets_added",
        "presets_removed",
        "presets_changed",
        "target_curve_changed",
        "preamp_changed",
        "preset_rig_changed",
        "flags_changed",
        "hand_crafted_changed",
        "recommended_changed",
        "filters_changed",
        "fixed_band_10_changed_bands",
        "graphic_eq_31_changed_bands",
        "parametric_bands_changed_bands",
        "ambiguous_groups",
    ]
    sections = {name: DiffSection(max_examples) for name in names}
    base_keys = set(base.headphones)
    head_keys = set(head.headphones)
    for key in sorted(head_keys - base_keys):
        type_v, rig_v = head.headphones[key]
        sections["models_added"].bump(1, f"{_model_key_repr(key)} type={type_v!r} rig={rig_v!r}")
    for key in sorted(base_keys - head_keys):
        type_v, rig_v = base.headphones[key]
        sections["models_removed"].bump(1, f"{_model_key_repr(key)} type={type_v!r} rig={rig_v!r}")
    for key in sorted(base_keys & head_keys):
        base_type, base_rig = base.headphones[key]
        head_type, head_rig = head.headphones[key]
        if base_type != head_type:
            sections["model_type_changed"].bump(
                1, f"{_model_key_repr(key)}: {base_type!r} -> {head_type!r}"
            )
        if base_rig != head_rig:
            sections["model_rig_changed"].bump(
                1, f"{_model_key_repr(key)}: {base_rig!r} -> {head_rig!r}"
            )
    all_groups = sorted(
        set(base.presets) | set(head.presets),
        key=lambda group: (group[0], group[1], group[2]),
    )
    filter_sections = {
        "fixed_band_10": sections["fixed_band_10_changed_bands"],
        "graphic_eq_31": sections["graphic_eq_31_changed_bands"],
        "parametric_bands": sections["parametric_bands_changed_bands"],
    }
    for group in all_groups:
        base_counter = base.presets.get(group, collections.Counter())
        head_counter = head.presets.get(group, collections.Counter())
        common = base_counter & head_counter
        removed = base_counter - common
        added = head_counter - common
        if not removed and not added:
            continue
        label = (
            f"model({_model_key_repr(group[0])}) preset_source={group[1]!r} author={group[2]!r}"
        )
        if removed and added:
            if sum(removed.values()) == 1 and sum(added.values()) == 1:
                old_payload = next(iter(removed))
                new_payload = next(iter(added))
                sections["presets_changed"].bump(
                    1,
                    f"{label}: {_payload_summary(old_payload)} -> {_payload_summary(new_payload)}",
                )
                fields_changed = False
                if old_payload[0] != new_payload[0]:
                    fields_changed = True
                    sections["target_curve_changed"].bump(
                        1,
                        f"{label}: {_value_repr(old_payload[0])} -> {_value_repr(new_payload[0])}",
                    )
                if old_payload[1] != new_payload[1]:
                    fields_changed = True
                    sections["preset_rig_changed"].bump(
                        1,
                        f"{label}: {_value_repr(old_payload[1])} -> {_value_repr(new_payload[1])}",
                    )
                if old_payload[2] != new_payload[2]:
                    fields_changed = True
                    sections["preamp_changed"].bump(
                        1,
                        f"{label}: {_value_repr(old_payload[2])} -> {_value_repr(new_payload[2])}",
                    )
                if (old_payload[3], old_payload[4]) != (new_payload[3], new_payload[4]):
                    fields_changed = True
                    sections["flags_changed"].bump(
                        1,
                        f"{label}: hand={old_payload[3]!r} rec={old_payload[4]!r} -> "
                        f"hand={new_payload[3]!r} rec={new_payload[4]!r}",
                    )
                if old_payload[3] != new_payload[3]:
                    sections["hand_crafted_changed"].bump(
                        1, f"{label}: {old_payload[3]!r} -> {new_payload[3]!r}"
                    )
                if old_payload[4] != new_payload[4]:
                    sections["recommended_changed"].bump(
                        1, f"{label}: {old_payload[4]!r} -> {new_payload[4]!r}"
                    )
                any_filter_changed = False
                for table_name, old_bands, new_bands, index in (
                    ("fixed_band_10", old_payload[5], new_payload[5], 5),
                    ("graphic_eq_31", old_payload[6], new_payload[6], 6),
                    ("parametric_bands", old_payload[7], new_payload[7], 7),
                ):
                    changes = _filters_diff(old_bands, new_bands)
                    if changes:
                        any_filter_changed = True
                        filter_sections[table_name].bump(
                            len(changes),
                            f"{label} {table_name} band {changes[0][0]}: "
                            f"{changes[0][1]!r} -> {changes[0][2]!r}",
                        )
                if any_filter_changed:
                    fields_changed = True
                    sections["filters_changed"].bump(1, label)
                # A paired preset is changed if any semantic field differs.
                if not fields_changed:
                    sections["presets_changed"].count -= 1
            else:
                sections["ambiguous_groups"].bump(
                    1, f"{label}: removed={sum(removed.values())} added={sum(added.values())}"
                )
                for payload, count in sorted(removed.items(), key=lambda item: repr(item[0])):
                    sections["presets_removed"].bump(
                        count, f"{label}: {_payload_summary(payload)} (count={count})"
                    )
                for payload, count in sorted(added.items(), key=lambda item: repr(item[0])):
                    sections["presets_added"].bump(
                        count, f"{label}: {_payload_summary(payload)} (count={count})"
                    )
        elif removed:
            for payload, count in sorted(removed.items(), key=lambda item: repr(item[0])):
                sections["presets_removed"].bump(
                    count, f"{label}: {_payload_summary(payload)} (count={count})"
                )
        else:
            for payload, count in sorted(added.items(), key=lambda item: repr(item[0])):
                sections["presets_added"].bump(
                    count, f"{label}: {_payload_summary(payload)} (count={count})"
                )
    return SemanticDiff(sections=sections, metadata_base=base.metadata, metadata_head=head.metadata)


def _metadata_line(label: str, path: str, metadata: Dict[str, str]) -> str:
    if metadata:
        details = ", ".join(f"{key}={metadata.get(key, '?')!r}" for key in sorted(metadata))
    else:
        details = "unavailable"
    return f"- {label}: `{path}` ({details})"


_SECTION_LABELS = [
    ("models_added", "Models added"),
    ("models_removed", "Models removed"),
    ("model_type_changed", "Model type changed"),
    ("model_rig_changed", "Model measurement rig changed"),
    ("presets_added", "Presets added"),
    ("presets_removed", "Presets removed"),
    ("presets_changed", "Presets changed"),
    ("target_curve_changed", "Target curve changed"),
    ("preamp_changed", "Preamp changed"),
    ("preset_rig_changed", "Preset measurement rig changed"),
    ("flags_changed", "Flags changed"),
    ("hand_crafted_changed", "Hand-crafted flag changed"),
    ("recommended_changed", "Recommended flag changed"),
    ("filters_changed", "Presets with filter changes"),
    ("fixed_band_10_changed_bands", "fixed_band_10 changed bands"),
    ("graphic_eq_31_changed_bands", "graphic_eq_31 changed bands"),
    ("parametric_bands_changed_bands", "parametric_bands changed bands"),
    ("ambiguous_groups", "Ambiguous preset groups"),
]


def render_diff_section(title: str, diff: SemanticDiff) -> List[str]:
    lines = [f"## {title}", ""]
    counts = diff.counts()
    if not any(counts.values()):
        lines.append("No semantic changes.")
        lines.append("")
        return lines
    lines.extend(["| Category | Count |", "|---|---:|"])
    for key, label in _SECTION_LABELS:
        lines.append(f"| {label} | {counts[key]} |")
    lines.append("")
    for key, label in _SECTION_LABELS:
        section = diff.sections[key]
        if not section.count:
            continue
        lines.append(f"### {label} ({section.count})")
        for example in section.examples:
            lines.append(f"- {example}")
        if section.count > len(section.examples):
            lines.append(f"- ... and {section.count - len(section.examples)} more")
        lines.append("")
    return lines


def render_report(
    paths: Dict[str, str],
    audits: Dict[str, DatabaseAudit],
    diff: Optional[SemanticDiff],
    gate_diff: Optional[SemanticDiff],
) -> Tuple[str, bool]:
    lines = ["# EQ catalog database audit", ""]
    lines.append(_metadata_line("Diff base", paths["diff_base"], audits[paths["diff_base"]].metadata))
    lines.append(_metadata_line("Head", paths["head"], audits[paths["head"]].metadata))
    lines.append(_metadata_line("Gate base", paths["gate_base"], audits[paths["gate_base"]].metadata))
    lines.append(_metadata_line("Gate merged", paths["gate_merged"], audits[paths["gate_merged"]].metadata))
    lines.append("")
    failed_paths: List[str] = []
    for key in ("diff_base", "head", "gate_base", "gate_merged"):
        path = paths[key]
        if audits[path].log and path not in failed_paths:
            failed_paths.append(path)
    if failed_paths:
        lines.extend(["## Structural checks", "", "FAIL", ""])
        for path in failed_paths:
            lines.append(f"### `{path}`")
            for message in audits[path].log.lines():
                lines.append(f"- {message}")
            lines.append("")
        lines.append("Semantic diff was not computed because structural checks failed.")
        lines.append("")
        return "\n".join(lines), False
    lines.extend(["## Structural checks", "", "PASS: all databases satisfy the catalog contract.", ""])
    assert diff is not None and gate_diff is not None
    lines.extend(render_diff_section("Semantic diff (merge-base -> head)", diff))
    lines.extend(render_diff_section("Gate diff (target tip -> merged result)", gate_diff))
    return "\n".join(lines), True


def _protected_report_paths(input_paths: Iterable[str]) -> List[Tuple[str, bool]]:
    protected: Dict[str, bool] = {}
    for path in input_paths:
        candidates = [Path(path)]
        resolved = Path(path).resolve()
        if resolved != candidates[0]:
            candidates.append(resolved)
        for candidate in candidates:
            text = str(candidate)
            values = ((text, True), (text + "-wal", False), (text + "-journal", False), (text + "-shm", False))
            for value, required in values:
                protected[value] = protected.get(value, False) or required
    return list(protected.items())


def _restore_report_content(
    descriptor: int, old_payload: bytes, old_size: int
) -> None:
    libc = ctypes.CDLL(None, use_errno=True)
    if old_payload:
        function = getattr(libc, "pwrite", None)
        if function is None:
            raise OSError("raw pwrite is unavailable on this system")
        function.argtypes = [
            ctypes.c_int,
            ctypes.c_void_p,
            ctypes.c_size_t,
            ctypes.c_longlong,
        ]
        function.restype = ctypes.c_ssize_t
        buffer = ctypes.create_string_buffer(old_payload, len(old_payload))
        offset = 0
        while offset < len(old_payload):
            ctypes.set_errno(0)
            written = function(
                descriptor,
                ctypes.c_void_p(ctypes.addressof(buffer) + offset),
                len(old_payload) - offset,
                offset,
            )
            if written < 0:
                error_number = ctypes.get_errno() or 1
                raise OSError(error_number, os.strerror(error_number))
            if written == 0:
                raise OSError("short write while restoring report content")
            offset += written
    truncate_function = getattr(libc, "ftruncate", None)
    if truncate_function is None:
        raise OSError("raw ftruncate is unavailable on this system")
    truncate_function.argtypes = [ctypes.c_int, ctypes.c_longlong]
    truncate_function.restype = ctypes.c_int
    ctypes.set_errno(0)
    if truncate_function(descriptor, old_size) != 0:
        error_number = ctypes.get_errno() or 1
        raise OSError(error_number, os.strerror(error_number))


def _verify_audited_database_states(
    paths: Dict[str, str], audits: Dict[str, DatabaseAudit]
) -> None:
    for path in set(paths.values()):
        audit = audits.get(path)
        if audit is None or audit.snapshot is None:
            continue
        if audit.read_identity is None or audit.read_state is None:
            raise OSError(f"audited database state is unavailable: {path}")
        try:
            info = os.stat(path)
        except OSError as exc:
            raise OSError(f"audited database cannot be revalidated: {path}: {exc}")
        current_state = (
            info.st_dev,
            info.st_ino,
            info.st_size,
            info.st_mtime_ns,
            info.st_ctime_ns,
        )
        if (
            current_state != audit.read_state
            or (info.st_dev, info.st_ino) != audit.read_identity
        ):
            raise OSError(f"audited database changed after audit: {path}")
        if info.st_nlink != 1:
            raise OSError(f"audited database became hard-linked after audit: {path}")
        candidates = [Path(path)]
        try:
            resolved_candidate = Path(path).resolve()
            if resolved_candidate != candidates[0]:
                candidates.append(resolved_candidate)
        except OSError:
            pass
        for candidate in candidates:
            sidecar_log = AuditErrorLog(limit=5)
            if not _reject_active_sidecars(candidate, sidecar_log):
                raise OSError(
                    f"audited database sidecar changed after audit: {path}: "
                    + "; ".join(sidecar_log.lines())
                )


def _assert_audited_inputs_unchanged(
    paths: Dict[str, str], audits: Dict[str, DatabaseAudit]
) -> Set[Tuple[int, int]]:
    identities: Set[Tuple[int, int]] = set()
    for path in set(paths.values()):
        audit = audits.get(path)
        if audit is None or audit.read_identity is None:
            continue
        try:
            info = os.stat(path)
        except OSError as exc:
            raise OSError(f"audited input path cannot be revalidated: {path}: {exc}")
        current_identity = (info.st_dev, info.st_ino)
        if current_identity != audit.read_identity:
            raise OSError(f"audited input file changed after audit: {path}")
        identities.add(audit.read_identity)
    return identities


def _assert_report_not_protected(
    report_path: Path,
    parent_fd: int,
    report_name: str,
    input_paths: Iterable[str],
    expected_identity: Optional[Tuple[int, int]],
    audited_identities: Optional[Set[Tuple[int, int]]] = None,
) -> None:
    try:
        entry: Optional[os.stat_result] = os.stat(
            report_name, dir_fd=parent_fd, follow_symlinks=False
        )
    except FileNotFoundError:
        entry = None
    except OSError as exc:
        raise OSError(f"report target cannot be revalidated: {exc}")
    if entry is not None:
        if stat.S_ISLNK(entry.st_mode) or not stat.S_ISREG(entry.st_mode):
            raise OSError("report target changed before publication")
        if entry.st_nlink != 1:
            raise OSError("report target became hard-linked before publication")
        if expected_identity is None or (
            entry.st_dev,
            entry.st_ino,
        ) != expected_identity:
            raise OSError("report target changed before publication")
    elif expected_identity is not None:
        raise OSError("report target disappeared before publication")
    report_real = os.path.realpath(str(report_path))
    protected = _protected_report_paths(input_paths)
    for input_path, required in protected:
        input_real = os.path.realpath(str(input_path))
        if report_real == input_real:
            raise OSError(
                "--report must not point to an input database, WAL, journal, or shared-memory path"
            )
        try:
            info = os.stat(input_path)
        except FileNotFoundError as exc:
            if required:
                raise OSError(
                    f"required input database disappeared before report publication: "
                    f"{input_path}: {exc}"
                )
            continue
        except OSError as exc:
            raise OSError(
                f"cannot revalidate protected report path {input_path}: {exc}"
            )
        if entry is not None and (info.st_dev, info.st_ino) == (
            entry.st_dev,
            entry.st_ino,
        ):
            raise OSError(
                "--report target became an input database/sidecar path before publication"
            )
    if entry is not None and audited_identities and (
        entry.st_dev,
        entry.st_ino,
    ) in audited_identities:
        raise OSError(
            "--report target matches a database that was actually audited"
        )


def _assert_report_parent_binding(parent_path: Path, parent_fd: int) -> None:
    try:
        fd_info = os.fstat(parent_fd)
        path_info = os.lstat(str(parent_path))
    except OSError as exc:
        raise OSError(f"report parent directory cannot be revalidated: {exc}")
    if (
        not stat.S_ISDIR(fd_info.st_mode)
        or not stat.S_ISDIR(path_info.st_mode)
        or stat.S_ISLNK(path_info.st_mode)
        or (path_info.st_dev, path_info.st_ino) != (fd_info.st_dev, fd_info.st_ino)
    ):
        raise OSError("report parent directory changed before or after publication")


def _write_report(
    parent_fd: int,
    report_name: str,
    report_text: str,
    existing_identity: Optional[Tuple[int, int]] = None,
) -> None:
    payload = report_text.encode("utf-8")
    if existing_identity is None:
        flags = (
            os.O_WRONLY
            | os.O_CREAT
            | os.O_EXCL
            | getattr(os, "O_NOFOLLOW", 0)
        )
        descriptor = os.open(report_name, flags, 0o644, dir_fd=parent_fd)
        try:
            info = os.fstat(descriptor)
            identity = (info.st_dev, info.st_ino)
            if info.st_nlink != 1:
                raise OSError("created report target is hard-linked")
            view = memoryview(payload)
            while view:
                written = os.write(descriptor, view)
                if written <= 0:
                    raise OSError("short write while writing report")
                view = view[written:]
            try:
                published = os.stat(
                    report_name, dir_fd=parent_fd, follow_symlinks=False
                )
            except OSError as exc:
                raise OSError(f"published report cannot be verified: {exc}")
            if (
                not stat.S_ISREG(published.st_mode)
                or published.st_nlink != 1
                or (published.st_dev, published.st_ino) != identity
            ):
                raise OSError("published report does not match the created file")
        finally:
            os.close(descriptor)
        return
    try:
        current = os.stat(report_name, dir_fd=parent_fd, follow_symlinks=False)
    except OSError as exc:
        raise OSError(f"report target cannot be revalidated: {exc}")
    if (
        not stat.S_ISREG(current.st_mode)
        or current.st_nlink != 1
        or (current.st_dev, current.st_ino) != existing_identity
    ):
        raise OSError("report target changed before overwrite")
    nonblocking = getattr(os, "O_NONBLOCK", 0)
    descriptor = os.open(
        report_name,
        os.O_RDWR | getattr(os, "O_NOFOLLOW", 0) | nonblocking,
        dir_fd=parent_fd,
    )
    try:
        info = os.fstat(descriptor)
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_nlink != 1
            or (info.st_dev, info.st_ino) != existing_identity
        ):
            raise OSError("report target changed before overwrite")
        old_size = info.st_size
        os.lseek(descriptor, 0, os.SEEK_SET)
        old_chunks: List[bytes] = []
        remaining = old_size
        while remaining > 0:
            chunk = os.read(descriptor, min(65536, remaining))
            if not chunk:
                raise OSError("report target changed while reading previous content")
            old_chunks.append(chunk)
            remaining -= len(chunk)
        old_payload = b"".join(old_chunks)
        try:
            os.lseek(descriptor, 0, os.SEEK_SET)
            view = memoryview(payload)
            while view:
                written = os.write(descriptor, view)
                if written <= 0:
                    raise OSError("short write while updating report")
                view = view[written:]
            os.ftruncate(descriptor, len(payload))
            try:
                after = os.stat(
                    report_name, dir_fd=parent_fd, follow_symlinks=False
                )
            except OSError as exc:
                raise OSError(f"report target disappeared while updating: {exc}")
            if (
                not stat.S_ISREG(after.st_mode)
                or after.st_nlink != 1
                or (after.st_dev, after.st_ino) != existing_identity
            ):
                raise OSError("report target changed while updating")
        except BaseException as update_error:
            try:
                _restore_report_content(descriptor, old_payload, old_size)
            except OSError as restore_error:
                raise OSError(
                    f"report update failed ({update_error}) and restoration failed "
                    f"({restore_error})"
                ) from update_error
            raise
    finally:
        os.close(descriptor)


def _open_report_target(
    report: str, input_paths: Iterable[str]
) -> Tuple[int, str, Optional[Tuple[int, int]]]:
    report_path = Path(report)
    if str(report_path).casefold().endswith(("-wal", "-journal", "-shm")):
        raise ValueError("--report must not use an SQLite sidecar path suffix")
    if report_path.is_symlink():
        raise ValueError("--report must not be a symlink")
    parent_path = report_path.parent if str(report_path.parent) else Path(".")
    if parent_path.is_symlink():
        raise ValueError("--report parent directory must not be a symlink")
    report_name = report_path.name
    if not report_name or report_name in (".", "..") or "/" in report_name:
        raise ValueError("--report must name a regular output file")
    directory_flags = (
        os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
    )
    try:
        parent_fd = os.open(str(parent_path), directory_flags)
    except OSError as exc:
        raise ValueError(f"--report parent directory cannot be opened safely: {exc}")
    try:
        try:
            entry = os.stat(report_name, dir_fd=parent_fd, follow_symlinks=False)
        except FileNotFoundError:
            entry = None
        if entry is not None:
            if stat.S_ISLNK(entry.st_mode):
                raise ValueError("--report must not be a symlink")
            if not stat.S_ISREG(entry.st_mode):
                raise ValueError("--report target must be a regular file")
        report_real = os.path.realpath(str(report_path))
        protected = _protected_report_paths(input_paths)
        protected_inodes: Set[Tuple[int, int]] = set()
        for input_path, required in protected:
            input_real = os.path.realpath(str(input_path))
            if report_real == input_real:
                raise ValueError(
                    "--report must not point to an input database, WAL, journal, or shared-memory path"
                )
            try:
                info = os.stat(input_path)
            except FileNotFoundError as exc:
                if required:
                    raise ValueError(
                        f"--report protection required input database is missing or cannot be verified: "
                        f"{input_path}: {exc}"
                    )
                continue
            except OSError as exc:
                raise ValueError(
                    f"--report protection cannot verify database/sidecar path "
                    f"{input_path}: {exc}"
                )
            protected_inodes.add((info.st_dev, info.st_ino))
        existing_identity: Optional[Tuple[int, int]] = None
        if entry is not None:
            if entry.st_nlink > 1 or (entry.st_dev, entry.st_ino) in protected_inodes:
                raise ValueError(
                    "--report must not point to a hard-linked or aliased database/sidecar file"
                )
            existing_identity = (entry.st_dev, entry.st_ino)
        return parent_fd, report_name, existing_identity
    except BaseException:
        os.close(parent_fd)
        raise


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--diff-base", required=True, help="Database blob at merge-base(head, target)")
    parser.add_argument("--head", required=True, help="Database blob at PR head SHA")
    parser.add_argument("--gate-base", required=True, help="Database blob at target branch tip")
    parser.add_argument("--gate-merged", required=True, help="Database blob at merge result of head into target tip")
    parser.add_argument("--report", help="Write Markdown report to this path")
    parser.add_argument(
        "--check",
        action="store_true",
        help="Read-only verification mode: print the report to stdout and write no files",
    )
    parser.add_argument("--max-examples", type=int, default=10, help="Maximum examples per report category")
    args = parser.parse_args(argv)
    if args.check and args.report:
        parser.error("--check cannot be combined with --report")
    if args.max_examples < 0:
        parser.error("--max-examples must be non-negative")
    paths = {
        "diff_base": str(Path(args.diff_base)),
        "head": str(Path(args.head)),
        "gate_base": str(Path(args.gate_base)),
        "gate_merged": str(Path(args.gate_merged)),
    }
    report_fd: Optional[int] = None
    report_name: Optional[str] = None
    report_identity: Optional[Tuple[int, int]] = None
    report_parent_path: Optional[Path] = None
    try:
        if args.report is not None:
            report_arg_path = Path(args.report)
            report_parent_path = (
                report_arg_path.parent
                if str(report_arg_path.parent)
                else Path(".")
            )
            try:
                report_fd, report_name, report_identity = _open_report_target(
                    args.report, paths.values()
                )
            except (OSError, ValueError) as exc:
                parser.error(str(exc))
        unique_paths: List[str] = []
        for path in paths.values():
            if path not in unique_paths:
                unique_paths.append(path)
        audits: Dict[str, DatabaseAudit] = {}
        for path in unique_paths:
            audits[path] = audit_database(path, limit=200)
        try:
            _assert_audited_inputs_unchanged(paths, audits)
            _verify_audited_database_states(paths, audits)
        except OSError as exc:
            print(f"catalog-audit: {exc}", file=sys.stderr)
            return 1
        if any(audit.log for audit in audits.values()):
            report, ok = render_report(paths, audits, None, None)
            print(report)
            if not args.check and report_fd is not None and report_name is not None:
                try:
                    assert report_parent_path is not None
                    _assert_report_parent_binding(report_parent_path, report_fd)
                    audited_identities = _assert_audited_inputs_unchanged(paths, audits)
                    _assert_report_not_protected(
                        report_parent_path / report_name,
                        report_fd,
                        report_name,
                        paths.values(),
                        report_identity,
                        audited_identities,
                    )
                    _write_report(
                        report_fd, report_name, report + "\n", report_identity
                    )
                    _assert_report_parent_binding(report_parent_path, report_fd)
                except OSError as exc:
                    print(f"catalog-audit: cannot write report: {exc}", file=sys.stderr)
                    return 2
            return 0 if ok else 1
        diff = diff_snapshots(
            audits[paths["diff_base"]].snapshot,
            audits[paths["head"]].snapshot,
            max_examples=args.max_examples,
        )
        gate_diff = diff_snapshots(
            audits[paths["gate_base"]].snapshot,
            audits[paths["gate_merged"]].snapshot,
            max_examples=args.max_examples,
        )
        report, ok = render_report(paths, audits, diff, gate_diff)
        try:
            _assert_audited_inputs_unchanged(paths, audits)
            _verify_audited_database_states(paths, audits)
        except OSError as exc:
            print(f"catalog-audit: {exc}", file=sys.stderr)
            return 1
        print(report)
        if not args.check and report_fd is not None and report_name is not None:
            try:
                assert report_parent_path is not None
                _assert_report_parent_binding(report_parent_path, report_fd)
                audited_identities = _assert_audited_inputs_unchanged(paths, audits)
                _verify_audited_database_states(paths, audits)
                _assert_report_not_protected(
                    report_parent_path / report_name,
                    report_fd,
                    report_name,
                    paths.values(),
                    report_identity,
                    audited_identities,
                )
                _write_report(report_fd, report_name, report + "\n", report_identity)
                _assert_report_parent_binding(report_parent_path, report_fd)
            except OSError as exc:
                print(f"catalog-audit: cannot write report: {exc}", file=sys.stderr)
                return 2
        return 0 if ok else 1
    finally:
        if report_fd is not None:
            os.close(report_fd)


if __name__ == "__main__":
    raise SystemExit(main())
