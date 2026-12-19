#!/usr/bin/env python3
import contextlib
import datetime
import errno
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import textwrap
import threading
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "Scripts/catalog_audit.py"
GIT_HELPER = ROOT / "Scripts/catalog_audit_git.py"

HEADPHONES_SQL = """
CREATE TABLE headphones (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    brand TEXT NOT NULL,
    model TEXT NOT NULL,
    type TEXT NOT NULL,
    source TEXT NOT NULL,
    measurement_rig TEXT,
    UNIQUE(brand, model, source)
)"""

PRESETS_SQL = """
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
)"""

FIXED_SQL = """
CREATE TABLE fixed_band_10 (
    preset_id INTEGER NOT NULL,
    band_index INTEGER NOT NULL,
    frequency REAL NOT NULL,
    gain REAL NOT NULL,
    PRIMARY KEY (preset_id, band_index),
    FOREIGN KEY (preset_id) REFERENCES presets(id)
)"""

GRAPHIC_SQL = """
CREATE TABLE graphic_eq_31 (
    preset_id INTEGER NOT NULL,
    band_index INTEGER NOT NULL,
    frequency REAL NOT NULL,
    gain REAL NOT NULL,
    PRIMARY KEY (preset_id, band_index),
    FOREIGN KEY (preset_id) REFERENCES presets(id)
)"""

PARAMETRIC_SQL = """
CREATE TABLE parametric_bands (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    preset_id INTEGER NOT NULL,
    band_index INTEGER NOT NULL,
    filter_type TEXT NOT NULL,
    frequency REAL NOT NULL,
    gain REAL NOT NULL,
    q_factor REAL NOT NULL,
    FOREIGN KEY (preset_id) REFERENCES presets(id)
)"""

PARAMETRIC_COMPOSITE_SQL = """
CREATE TABLE parametric_bands (
    id INTEGER,
    preset_id INTEGER NOT NULL,
    band_index INTEGER NOT NULL,
    filter_type TEXT NOT NULL,
    frequency REAL NOT NULL,
    gain REAL NOT NULL,
    q_factor REAL NOT NULL,
    PRIMARY KEY (preset_id, band_index),
    FOREIGN KEY (preset_id) REFERENCES presets(id)
)"""

METADATA_SQL = """
CREATE TABLE metadata (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
)"""

FTS_SQL = """
CREATE VIRTUAL TABLE headphones_fts USING fts5(
    brand, model, type, source, content=headphones, content_rowid=id
)"""

INDEX_SQL = """
CREATE INDEX idx_headphones_brand ON headphones(brand);
CREATE INDEX idx_headphones_model ON headphones(model);
CREATE INDEX idx_presets_headphone ON presets(headphone_id);
CREATE INDEX idx_presets_recommended ON presets(is_recommended);
"""

FIXED_FREQUENCIES = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
GRAPHIC_FREQUENCIES = [
    20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630,
    800, 1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000,
    12500, 16000, 20000,
]


def default_params(offset=0.0, count=10):
    types = ["PK", "LSC", "HSC", "LS", "HS"]
    result = []
    for index in range(count):
        result.append((
            types[index % len(types)],
            100.0 * (index + 1),
            0.5 * (index - 4) + offset,
            0.7 + (index % 5) * 0.2,
        ))
    return result


class CatalogAuditTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._class_temp = tempfile.TemporaryDirectory(prefix="catalog-audit-tests-")
        cls.class_dir = Path(cls._class_temp.name)
        cls._base_db = cls.class_dir / "base.db"
        cls._create_valid_db(cls._base_db)

    @classmethod
    def tearDownClass(cls):
        cls._class_temp.cleanup()

    @classmethod
    def _create_valid_db(cls, path, *, schema_sql=None, params=None, encoding=None):
        if path.exists():
            path.unlink()
        db = sqlite3.connect(path)
        try:
            if encoding is not None:
                db.execute(f"PRAGMA encoding='{encoding}'")
            schema = ";\n".join([
                HEADPHONES_SQL,
                PRESETS_SQL,
                FIXED_SQL,
                GRAPHIC_SQL,
                schema_sql if schema_sql is not None else PARAMETRIC_SQL,
                METADATA_SQL,
                INDEX_SQL,
                FTS_SQL,
            ]) + ";"
            db.executescript(schema)
            db.executemany(
                "INSERT INTO metadata(key, value) VALUES (?, ?)",
                [
                    ("version", "2026-01-01"),
                    ("build_date", "2026-01-01"),
                    ("source", "AutoEQ"),
                    ("schema_version", "1"),
                ],
            )
            db.executemany(
                "INSERT INTO headphones(id, brand, model, type, source, measurement_rig) "
                "VALUES (?, ?, ?, ?, ?, ?)",
                [
                    (1, "Acme", "One", "over-ear", "oratory1990", "GRAS 43AG"),
                    (2, "Beta", "Two", "in-ear", "crinacle", "711"),
                    (3, "Author", "Comm", "over-ear", "Commi", "BK 5128"),
                ],
            )
            db.execute(
                "INSERT INTO headphones_fts(rowid, brand, model, type, source) "
                "SELECT id, brand, model, type, source FROM headphones"
            )
            db.executemany(
                "INSERT INTO presets(id, headphone_id, source, author, target_curve, "
                "measurement_rig, preamp_gain, is_hand_crafted, is_recommended, date_created) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                [
                    (1, 1, "oratory1990", "oratory1990", "", "GRAS 43AG", -6.0, 1, 1, "2026-01-01"),
                    (2, 1, "oratory1990", "oratory1990", "", "GRAS 43AG", -5.0, 1, 0, "2026-01-01"),
                    (3, 2, "crinacle", "crinacle", "", "711", -4.0, 0, 0, "2026-01-01"),
                    (4, 3, "community", "Commi", "Community target", "BK 5128", -3.5, 1, 0, "2026-01-01"),
                ],
            )
            for preset_id, gain in ((1, 0.5), (2, 0.25), (3, 0.75)):
                db.executemany(
                    "INSERT INTO fixed_band_10(preset_id, band_index, frequency, gain) VALUES (?, ?, ?, ?)",
                    [(preset_id, index, freq, gain) for index, freq in enumerate(FIXED_FREQUENCIES)],
                )
                db.executemany(
                    "INSERT INTO graphic_eq_31(preset_id, band_index, frequency, gain) VALUES (?, ?, ?, ?)",
                    [(preset_id, index, freq, -gain) for index, freq in enumerate(GRAPHIC_FREQUENCIES)],
                )
            band_id = 1
            for preset_id, params_for_preset in (
                (1, default_params(0.0)),
                (2, default_params(0.1)),
                (3, default_params(0.0, 2)),
                (4, default_params(0.0, 2)),
            ):
                if params is not None and preset_id in params:
                    params_for_preset = params[preset_id]
                for index, (filter_type, frequency, gain, q_factor) in enumerate(params_for_preset):
                    db.execute(
                        "INSERT INTO parametric_bands(id, preset_id, band_index, filter_type, "
                        "frequency, gain, q_factor) VALUES (?, ?, ?, ?, ?, ?, ?)",
                        (band_id, preset_id, index, filter_type, frequency, gain, q_factor),
                    )
                    band_id += 1
            db.commit()
        finally:
            db.close()
        return path

    def setUp(self):
        self._temp = tempfile.TemporaryDirectory(dir=self.class_dir)
        self.addCleanup(self._temp.cleanup)
        self.work = Path(self._temp.name)
        self.base = self.copy_db(self._base_db, "base.db")

    def copy_db(self, source, name):
        destination = self.work / name
        shutil.copyfile(source, destination)
        return destination

    @staticmethod
    def mutate(path, sql, params=None):
        db = sqlite3.connect(path)
        try:
            if params is None:
                db.executescript(sql)
            else:
                db.execute(sql, params)
            db.commit()
        finally:
            db.close()

    @staticmethod
    def rebuild_fts(path):
        db = sqlite3.connect(path)
        try:
            db.execute("INSERT INTO headphones_fts(headphones_fts) VALUES('rebuild')")
            db.commit()
        finally:
            db.close()

    @staticmethod
    def state(path):
        return hashlib.sha256(path.read_bytes()).hexdigest(), path.stat().st_mtime_ns

    def run_cli(self, diff_base, head, gate_base, gate_merged, *extra, check=False, env=None):
        command = [
            sys.executable,
            str(SCRIPT),
            "--diff-base", str(diff_base),
            "--head", str(head),
            "--gate-base", str(gate_base),
            "--gate-merged", str(gate_merged),
            *extra,
        ]
        if check:
            command.append("--check")
        run_env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
        if env:
            run_env.update(env)
        return subprocess.run(command, cwd=self.work, capture_output=True, text=True, timeout=60, env=run_env)

    def assert_rejected(self, sql=None, params=None, *, head_mutator=None, contains=None, setup=None):
        head = self.copy_db(self.base, "mutated-head.db")
        if setup is not None:
            setup(head)
        if sql is not None:
            self.mutate(head, sql, params)
        if head_mutator is not None:
            head_mutator(head)
        before = self.state(self.base)
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.state(self.base), before)
        if contains is not None:
            self.assertIn(contains, result.stdout)
        return result

    # --- Structural and data contract -------------------------------------
    def test_valid_identical_database_passes_and_check_is_read_only(self):
        before = {name: self.state(self.base) for name in ("base",)}
        result = self.run_cli(self.base, self.base, self.base, self.base, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Structural checks", result.stdout)
        self.assertIn("No semantic changes.", result.stdout)
        self.assertIn("PASS: all databases satisfy the catalog contract.", result.stdout)
        self.assertEqual(self.state(self.base), before["base"])

    def test_import_boundaries_and_256_bands_pass(self):
        head = self.copy_db(self.base, "boundaries.db")
        boundary_bands = []
        for index in range(256):
            boundary_bands.append((
                "PK" if index % 2 == 0 else "LSC",
                20.0 if index % 2 == 0 else 20000.0,
                30.0 if index % 3 == 0 else -30.0,
                0.1 if index % 2 == 0 else 20.0,
            ))
        self.mutate(head, "DELETE FROM parametric_bands WHERE preset_id IN (3, 4)")
        self.mutate(head, "UPDATE presets SET preamp_gain = -40 WHERE id = 3")
        self.mutate(head, "UPDATE presets SET preamp_gain = -20 WHERE id = 4")
        db = sqlite3.connect(head)
        try:
            next_id = 1000
            for preset_id in (3, 4):
                for index, (filter_type, frequency, gain, q_factor) in enumerate(boundary_bands):
                    db.execute(
                        "INSERT INTO parametric_bands(id, preset_id, band_index, filter_type, "
                        "frequency, gain, q_factor) VALUES (?, ?, ?, ?, ?, ?, ?)",
                        (next_id, preset_id, index, filter_type, frequency, gain, q_factor),
                    )
                    next_id += 1
            db.commit()
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_schema_regressions_rejected(self):
        cases = {
            "missing presets measurement_rig": ("ALTER TABLE presets DROP COLUMN measurement_rig", None, "schema:"),
            "missing headphones measurement_rig": ("ALTER TABLE headphones DROP COLUMN measurement_rig", None, "schema:"),
            "unexpected trigger": ("CREATE TRIGGER unexpected AFTER INSERT ON headphones BEGIN SELECT 1; END", None, "unexpected trigger"),
            "changed index": (
                "DROP INDEX idx_headphones_brand; CREATE INDEX idx_headphones_brand ON headphones(model);",
                None, "schema: index",
            ),
            "unexpected index": ("CREATE INDEX idx_extra ON headphones(type)", None, "unexpected index"),
            "missing FTS table": ("DROP TABLE headphones_fts", None, "schema:"),
            "extra FTS shadow column": ("ALTER TABLE headphones_fts_config ADD COLUMN extra TEXT", None, "FTS shadow table headphones_fts_config"),
            "generated FTS shadow column": (
                "ALTER TABLE headphones_fts_config ADD COLUMN generated_extra TEXT "
                "GENERATED ALWAYS AS (k) VIRTUAL",
                None,
                "FTS shadow table headphones_fts_config",
            ),
        }
        for label, (sql, params, contains) in cases.items():
            with self.subTest(label=label):
                self.assert_rejected(sql, params, contains=contains)

    def test_parametric_composite_primary_key_is_rejected(self):
        head = self.work / "composite.db"
        self._create_valid_db(head, schema_sql=PARAMETRIC_COMPOSITE_SQL)
        result = self.run_cli(head, head, head, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("parametric_bands", result.stdout)

    def test_metadata_regressions_rejected(self):
        cases = [
            ("missing key", "DELETE FROM metadata WHERE key='build_date'", None),
            ("extra key", "INSERT INTO metadata(key, value) VALUES ('extra', 'x')", None),
            ("wrong source", "UPDATE metadata SET value='Other' WHERE key='source'", None),
            ("padded schema version", "UPDATE metadata SET value=' 1 ' WHERE key='schema_version'", None),
            ("padded version space", "UPDATE metadata SET value=? WHERE key='version'", (" 2026-01-01",)),
            ("padded build date NBSP", "UPDATE metadata SET value=? WHERE key='build_date'", ("2026-01-01\u00a0",)),
            ("mismatched dates", "UPDATE metadata SET value='2026-01-02' WHERE key='version'", None),
            ("invalid calendar date", "UPDATE metadata SET value='2026-02-30' WHERE key='version'", None),
            ("NUL in metadata", "UPDATE metadata SET value=? WHERE key='source'", ("AutoEQ\x00",)),
        ]
        for label, sql, params in cases:
            with self.subTest(label=label):
                self.assert_rejected(sql, params, contains="metadata:")

    def test_text_rig_nul_and_empty_field_regressions_rejected(self):
        cases = [
            ("preset rig NULL", "UPDATE presets SET measurement_rig=NULL WHERE id=1", None, "presets.measurement_rig"),
            ("preset rig blank", "UPDATE presets SET measurement_rig=? WHERE id=1", (" \t\n",), "presets.measurement_rig"),
            ("preset rig NBSP", "UPDATE presets SET measurement_rig=? WHERE id=1", ("\u00a0",), "presets.measurement_rig"),
            ("preset rig zero width space", "UPDATE presets SET measurement_rig=? WHERE id=1", ("\u200b",), "presets.measurement_rig"),
            ("preset rig NUL", "UPDATE presets SET measurement_rig=? WHERE id=1", ("GRAS\x00",), "presets.measurement_rig"),
            ("date_created NULL", "UPDATE presets SET date_created=NULL WHERE id=1", None, "date_created"),
            ("date_created blob", "UPDATE presets SET date_created=X'31' WHERE id=1", None, "date_created"),
            ("date_created NUL", "UPDATE presets SET date_created=? WHERE id=1", ("2026\x0001-01",), "contains NUL"),
            ("headphone rig NULL", "UPDATE headphones SET measurement_rig=NULL WHERE id=1", None, "headphones.measurement_rig"),
            ("headphone rig NBSP", "UPDATE headphones SET measurement_rig=? WHERE id=1", ("\u00a0",), "headphones.measurement_rig"),
            ("headphone rig zero width space", "UPDATE headphones SET measurement_rig=? WHERE id=1", ("\u200b",), "headphones.measurement_rig"),
            ("NUL in brand", "UPDATE headphones SET brand=? WHERE id=1", ("Ac\x00me",), "contains NUL"),
            ("NUL in author", "UPDATE presets SET author=? WHERE id=1", ("author\x00",), "contains NUL"),
            ("NUL in target curve", "UPDATE presets SET target_curve=? WHERE id=4", ("target\x00",), "contains NUL"),
            ("NUL in filter type", "UPDATE parametric_bands SET filter_type=? WHERE preset_id=1 AND band_index=0", ("PK\x00",), "contains NUL"),
            ("NUL in FTS config", "INSERT INTO headphones_fts_config(k, v) VALUES (?, '1')", ("foo\x00bar",), "contains NUL"),
            ("empty brand", "UPDATE headphones SET brand='' WHERE id=1", None, "empty/blank"),
            ("empty author", "UPDATE presets SET author='' WHERE id=1", None, "empty/blank"),
            ("empty community target", "UPDATE presets SET target_curve='' WHERE id=4", None, "empty/blank"),
        ]
        for label, sql, params, contains in cases:
            with self.subTest(label=label):
                self.assert_rejected(sql, params, contains=contains)

    def test_band_and_import_contract_regressions_rejected(self):
        self.assert_rejected(
            "DELETE FROM parametric_bands WHERE preset_id=1",
            contains="parametric_bands count",
        )
        self.assert_rejected(
            "DELETE FROM fixed_band_10 WHERE preset_id=1; "
            "DELETE FROM graphic_eq_31 WHERE preset_id=1;",
            contains="neither fixed nor graphic",
        )
        self.assert_rejected(
            "DELETE FROM fixed_band_10 WHERE preset_id=1 AND band_index=9",
            contains="fixed_band_10 count",
        )
        self.assert_rejected(
            "DELETE FROM graphic_eq_31 WHERE preset_id=1 AND band_index=30",
            contains="graphic_eq_31 count",
        )
        self.assert_rejected(
            "UPDATE parametric_bands SET frequency=20001 WHERE preset_id=1 AND band_index=0",
            contains="frequency",
        )
        self.assert_rejected(
            "UPDATE parametric_bands SET frequency=19 WHERE preset_id=1 AND band_index=0",
            contains="frequency",
        )
        self.assert_rejected(
            "UPDATE parametric_bands SET gain=31 WHERE preset_id=1 AND band_index=0",
            contains="gain",
        )
        self.assert_rejected(
            "UPDATE parametric_bands SET q_factor=21 WHERE preset_id=1 AND band_index=0",
            contains="q_factor",
        )
        self.assert_rejected(
            "UPDATE parametric_bands SET q_factor=0.09 WHERE preset_id=1 AND band_index=0",
            contains="q_factor",
        )
        self.assert_rejected(
            "UPDATE presets SET preamp_gain=41 WHERE id=1",
            contains="preamp_gain",
        )
        self.assert_rejected(
            "UPDATE presets SET preamp_gain=-41 WHERE id=1",
            contains="preamp_gain",
        )
        self.assert_rejected(
            "UPDATE presets SET preamp_gain=1 WHERE id=4",
            contains="community preamp_gain",
        )
        self.assert_rejected(
            "UPDATE presets SET preamp_gain=-21 WHERE id=4",
            contains="community preamp_gain",
        )
        self.assert_rejected(
            "UPDATE parametric_bands SET filter_type='XX' WHERE preset_id=1 AND band_index=0",
            contains="filter_type",
        )
        self.assert_rejected(
            "UPDATE presets SET is_hand_crafted=2 WHERE id=1",
            contains="is_hand_crafted",
        )
        self.assert_rejected(
            "UPDATE presets SET is_recommended='bad' WHERE id=1",
            contains="is_recommended",
        )
        self.assert_rejected(
            "DELETE FROM fixed_band_10 WHERE preset_id=1 AND band_index=0; "
            "INSERT INTO fixed_band_10(preset_id, band_index, frequency, gain) VALUES (1, 10, 20000, 1)",
            contains="contiguous",
        )
        self.assert_rejected(
            "INSERT INTO parametric_bands(id, preset_id, band_index, filter_type, frequency, gain, q_factor) "
            "VALUES (900, 3, 0, 'PK', 1000, 1, 1)",
            contains="duplicate",
        )
        self.assert_rejected(
            "INSERT INTO parametric_bands(id, preset_id, band_index, filter_type, frequency, gain, q_factor) "
            "VALUES (900, 4, 1, 'PK', 1000, 1, 1)",
            contains="duplicate",
        )

    def test_many_parametric_bands_rejected(self):
        def add_bands(path, preset_id):
            db = sqlite3.connect(path)
            try:
                db.execute("DELETE FROM parametric_bands WHERE preset_id=?", (preset_id,))
                for index in range(257):
                    db.execute(
                        "INSERT INTO parametric_bands(id, preset_id, band_index, filter_type, "
                        "frequency, gain, q_factor) VALUES (?, ?, ?, 'PK', 1000, 1, 1)",
                        (1000 + index, preset_id, index),
                    )
                db.commit()
            finally:
                db.close()

        head = self.copy_db(self.base, "257-noncommunity.db")
        add_bands(head, 3)
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("outside 1...256", result.stdout)

        head = self.copy_db(self.base, "257-community.db")
        add_bands(head, 4)
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("outside 1...256", result.stdout)

    def test_sqlite_types_and_float32_regressions_rejected(self):
        cases = [
            ("numeric as text", "UPDATE fixed_band_10 SET gain='not-a-number' WHERE preset_id=1 AND band_index=0", "SQLite type"),
            ("numeric as blob", "UPDATE fixed_band_10 SET gain=X'00' WHERE preset_id=1 AND band_index=0", "SQLite type"),
            ("flag as text", "UPDATE presets SET is_hand_crafted='bad' WHERE id=1", "SQLite type"),
            ("band index as text", "UPDATE parametric_bands SET band_index='bad' WHERE preset_id=3 AND band_index=0", "SQLite type"),
            ("fixed gain Float32 overflow", "UPDATE fixed_band_10 SET gain=1e100 WHERE preset_id=1 AND band_index=0", "Float32"),
            ("fixed gain Float32 underflow", "UPDATE fixed_band_10 SET gain=1e-100 WHERE preset_id=1 AND band_index=0", "Float32"),
            ("parametric Q Float32 underflow", "UPDATE parametric_bands SET q_factor=1e-100 WHERE preset_id=1 AND band_index=0", "Float32"),
            ("preamp Float32 overflow", "UPDATE presets SET preamp_gain=1e100 WHERE id=1", "Float32"),
        ]
        for label, sql, contains in cases:
            with self.subTest(label=label):
                self.assert_rejected(sql, contains=contains)

    def test_client_id_range_and_parametric_id_policy(self):
        def renumber(src, dst, new_id):
            head = self.copy_db(src, dst)
            db = sqlite3.connect(head)
            try:
                db.execute("PRAGMA foreign_keys=OFF")
                db.execute("UPDATE headphones SET id=? WHERE id=1", (new_id,))
                db.execute("UPDATE presets SET headphone_id=? WHERE headphone_id=1", (new_id,))
                db.execute("UPDATE presets SET id=? WHERE id=1", (new_id,))
                for table in ("fixed_band_10", "graphic_eq_31", "parametric_bands"):
                    db.execute(f"UPDATE {table} SET preset_id=? WHERE preset_id=1", (new_id,))
                db.execute("INSERT INTO headphones_fts(headphones_fts) VALUES('rebuild')")
                db.commit()
            finally:
                db.close()
            return head

        bad_4294967297 = renumber(self.base, "id-4294967297.db", 4294967297)
        result = self.run_cli(self.base, bad_4294967297, self.base, bad_4294967297, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("above", result.stdout)
        bad_2147483648 = renumber(self.base, "id-2147483648.db", 2147483648)
        result = self.run_cli(self.base, bad_2147483648, self.base, bad_2147483648, check=True)
        self.assertNotEqual(result.returncode, 0)
        bad_zero = renumber(self.base, "id-zero.db", 0)
        result = self.run_cli(self.base, bad_zero, self.base, bad_zero, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("below 1", result.stdout)
        bad_min = renumber(self.base, "id-min.db", -2147483648)
        result = self.run_cli(self.base, bad_min, self.base, bad_min, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("below 1", result.stdout)
        bad_below_min = renumber(self.base, "id-min-1.db", -2147483649)
        result = self.run_cli(self.base, bad_below_min, self.base, bad_below_min, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("below 1", result.stdout)
        good_max = renumber(self.base, "id-2147483647.db", 2147483647)
        result = self.run_cli(self.base, good_max, self.base, good_max, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        policy = self.copy_db(self.base, "parametric-id-large.db")
        self.mutate(policy, "UPDATE parametric_bands SET id=4294967297 WHERE id=1")
        result = self.run_cli(self.base, policy, self.base, policy, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_integer_primary_key_refuses_bad_values(self):
        path = self.copy_db(self.base, "rowid.db")
        db = sqlite3.connect(path)
        try:
            with self.assertRaises(sqlite3.IntegrityError):
                db.execute("UPDATE headphones SET id='abc' WHERE id=1")
            with self.assertRaises(sqlite3.IntegrityError):
                db.execute("UPDATE headphones SET id=1.5 WHERE id=1")
            db.execute("UPDATE headphones SET id='99' WHERE id=1")
            db.execute("UPDATE presets SET headphone_id=99 WHERE headphone_id=1")
            db.commit()
            self.assertEqual(db.execute("SELECT id, typeof(id) FROM headphones WHERE id=99").fetchone(), (99, "integer"))
        finally:
            db.close()

    def test_corrupt_and_unreadable_databases_rejected(self):
        head = self.work / "corrupt.db"
        head.write_bytes(b"not a sqlite database")
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("database", result.stdout.lower())

    def test_fts_corruption_or_missing_rejected(self):
        head = self.copy_db(self.base, "fts-broken.db")
        self.mutate(head, "DROP TABLE headphones_fts")
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)

        head = self.copy_db(self.base, "fts-content.db")
        self.mutate(head, "UPDATE headphones SET brand='Changed' WHERE id=1")
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fts5", result.stdout)

        head = self.copy_db(self.base, "fts-delete-all.db")
        self.mutate(head, "INSERT INTO headphones_fts(headphones_fts) VALUES('delete-all')")
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fts5", result.stdout)

    # --- Semantic diff ------------------------------------------------------
    def test_semantic_field_changes_are_reported(self):
        head = self.copy_db(self.base, "changed.db")
        self.mutate(
            head,
            "UPDATE presets SET target_curve='New target', measurement_rig='New rig', "
            "preamp_gain=-5.5, is_hand_crafted=0, is_recommended=0 WHERE id=1; "
            "UPDATE parametric_bands SET gain=-1.5, frequency=1500 WHERE preset_id=1 AND band_index=0; "
            "UPDATE fixed_band_10 SET gain=2.25 WHERE preset_id=1 AND band_index=0;",
        )
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        text = result.stdout
        for expected in (
            "### Target curve changed (1)",
            "### Preamp changed (1)",
            "### Preset measurement rig changed (1)",
            "### Flags changed (1)",
            "### Hand-crafted flag changed (1)",
            "### Recommended flag changed (1)",
            "### Presets with filter changes (1)",
            "### fixed_band_10 changed bands (1)",
            "### parametric_bands changed bands (1)",
            "New target",
            "New rig",
            "-5.5",
            "1500",
            "-1.5",
            "2.25",
        ):
            self.assertIn(expected, text)

    def test_model_add_remove_type_and_rig_changes_are_reported(self):
        head = self.copy_db(self.base, "model-changes.db")
        db = sqlite3.connect(head)
        try:
            db.execute("DELETE FROM parametric_bands WHERE preset_id=4")
            db.execute("DELETE FROM presets WHERE id=4")
            db.execute("DELETE FROM headphones WHERE id=3")
            db.execute("UPDATE headphones SET type='over-ear-new', measurement_rig='New model rig' WHERE id=2")
            db.execute(
                "INSERT INTO headphones(id, brand, model, type, source, measurement_rig) "
                "VALUES (4, 'Gamma', 'Four', 'over-ear', 'new', 'New rig')"
            )
            db.execute(
                "INSERT INTO presets(id, headphone_id, source, author, target_curve, measurement_rig, "
                "preamp_gain, is_hand_crafted, is_recommended, date_created) "
                "VALUES (5, 4, 'community', 'new', 'New target', 'New rig', -2, 0, 0, '2026-01-01')"
            )
            db.execute(
                "INSERT INTO parametric_bands(id, preset_id, band_index, filter_type, frequency, gain, q_factor) "
                "VALUES (9900, 5, 0, 'PK', 1000, 0, 1)"
            )
            db.execute("INSERT INTO headphones_fts(headphones_fts) VALUES('rebuild')")
            db.commit()
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        text = result.stdout
        for expected in (
            "### Models added (1)",
            "### Models removed (1)",
            "### Model type changed (1)",
            "### Model measurement rig changed (1)",
            "Gamma",
            "Author",
            "over-ear-new",
            "New model rig",
        ):
            self.assertIn(expected, text)

    def test_multiplicity_unambiguous_and_ambiguous_changes(self):
        # P1/P2 form one (model, source, author) group with two distinct payloads.
        # Changing only P1 leaves one exact match (P2) and one unambiguous pair.
        head = self.copy_db(self.base, "unambiguous.db")
        self.mutate(head, "UPDATE presets SET preamp_gain=-6.5 WHERE id=1")
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("| Presets changed | 1 |", result.stdout)
        self.assertIn("| Preamp changed | 1 |", result.stdout)
        self.assertIn("| Ambiguous preset groups | 0 |", result.stdout)

        head = self.copy_db(self.base, "ambiguous.db")
        self.mutate(head, "UPDATE presets SET preamp_gain=-6.5 WHERE id=1; UPDATE presets SET preamp_gain=-5.5 WHERE id=2")
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        text = result.stdout
        self.assertIn("| Ambiguous preset groups | 1 |", text)
        self.assertIn("| Presets changed | 0 |", text)
        self.assertIn("| Presets added | 2 |", text)
        self.assertIn("| Presets removed | 2 |", text)
        self.assertIn("| Preamp changed | 0 |", text)

    def test_exact_duplicate_preset_is_added_not_ambiguous(self):
        head = self.copy_db(self.base, "duplicate.db")
        db = sqlite3.connect(head)
        try:
            db.execute(
                "INSERT INTO presets(id, headphone_id, source, author, target_curve, measurement_rig, "
                "preamp_gain, is_hand_crafted, is_recommended, date_created) "
                "VALUES (95, 2, 'crinacle', 'crinacle', '', '711', -4.0, 0, 0, '2026-01-01')"
            )
            for index, freq in enumerate(FIXED_FREQUENCIES):
                db.execute(
                    "INSERT INTO fixed_band_10(preset_id, band_index, frequency, gain) VALUES (95, ?, ?, 0.75)",
                    (index, freq),
                )
            for index, freq in enumerate(GRAPHIC_FREQUENCIES):
                db.execute(
                    "INSERT INTO graphic_eq_31(preset_id, band_index, frequency, gain) VALUES (95, ?, ?, -0.75)",
                    (index, freq),
                )
            for index, (filter_type, freq, gain, q) in enumerate(default_params(0.0, 2)):
                db.execute(
                    "INSERT INTO parametric_bands(id, preset_id, band_index, filter_type, frequency, gain, q_factor) "
                    "VALUES (?, 95, ?, ?, ?, ?, ?)",
                    (9500 + index, index, filter_type, freq, gain, q),
                )
            db.commit()
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        text = result.stdout
        self.assertIn("| Presets added | 1 |", text)
        self.assertIn("| Ambiguous preset groups | 0 |", text)

    def test_id_and_date_only_changes_have_no_semantic_diff(self):
        head = self.copy_db(self.base, "ids-and-dates.db")
        db = sqlite3.connect(head)
        try:
            db.execute("PRAGMA foreign_keys=OFF")
            db.execute("UPDATE presets SET date_created='2030-05-05' WHERE id=1")
            db.execute("UPDATE headphones SET id=103 WHERE id=3")
            db.execute("UPDATE presets SET headphone_id=103 WHERE id=4")
            db.execute("UPDATE presets SET id=105 WHERE id=4")
            db.execute("UPDATE parametric_bands SET preset_id=105 WHERE preset_id=4")
            db.execute("INSERT INTO headphones_fts(headphones_fts) VALUES('rebuild')")
            db.commit()
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("No semantic changes.", result.stdout)

    def test_diff_and_gate_sections_are_independent(self):
        head = self.copy_db(self.base, "diff-head.db")
        self.mutate(head, "UPDATE presets SET preamp_gain=-6.5 WHERE id=1")
        merged = self.copy_db(self.base, "gate-merged.db")
        self.mutate(merged, "UPDATE presets SET target_curve='Gate target' WHERE id=1")
        result = self.run_cli(self.base, head, self.base, merged, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        text = result.stdout
        diff_start = text.index("## Semantic diff (merge-base -> head)")
        gate_start = text.index("## Gate diff (target tip -> merged result)")
        self.assertLess(diff_start, gate_start)
        diff_section = text[diff_start:gate_start]
        gate_section = text[gate_start:]
        self.assertIn("| Preamp changed | 1 |", diff_section)
        self.assertNotIn("| Target curve changed | 1 |", diff_section)
        self.assertIn("| Target curve changed | 1 |", gate_section)
        self.assertNotIn("| Preamp changed | 1 |", gate_section)

    def test_git_helper_pins_output_directory_during_merge_tree(self):
        repo = self.work / "pinned-git-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        git("checkout", "-b", "feature")
        (repo / db_rel).write_bytes(b"feature-db")
        git("commit", "-am", "feature")
        feature_sha = git("rev-parse", "HEAD")
        git("checkout", "main")

        spec = importlib.util.spec_from_file_location("catalog_audit_git_under_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        output_dir = self.work / "pinned-output"
        moved_dir = self.work / "pinned-output-moved"
        original_merge = module._merge_tree

        def swap_merge(repo_arg, target, head):
            output_dir.rename(moved_dir)
            output_dir.symlink_to(repo, target_is_directory=True)
            return original_merge(repo_arg, target, head)

        module._merge_tree = swap_merge
        with self.assertRaises(module.GitAuditError):
            module.prepare_snapshots(
                repo, feature_sha, feature_sha, output_dir, str(db_rel)
            )
        self.assertTrue(output_dir.is_symlink())
        self.assertEqual(git("status", "--porcelain"), "")
        for name in ("diff-base.db", "head.db", "gate-base.db", "gate-merged.db"):
            self.assertFalse((repo / name).exists(), name)
            self.assertFalse((moved_dir / name).exists(), name)

    def test_git_helper_rejects_case_alias_and_repo_subdirectories_before_mkdir(self):
        repo = self.work / "MixedCaseRepo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        sha = git("rev-parse", "HEAD")

        alias = repo.parent / "mixedcaserepo"
        try:
            alias_matches = alias.exists() and os.path.samefile(alias, repo)
        except OSError:
            alias_matches = False
        targets = [repo / "new-snapshots"]
        if alias_matches:
            targets.extend((alias, alias / "new-snapshots"))
        spec = importlib.util.spec_from_file_location("catalog_audit_git_alias_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        for target in targets:
            with self.subTest(target=str(target)):
                with self.assertRaises(module.GitAuditError):
                    module.prepare_snapshots(repo, sha, sha, target, str(db_rel))
                self.assertFalse((repo / "new-snapshots").exists())
        self.assertEqual(git("status", "--porcelain"), "")

    def test_git_helper_rejects_ancestor_move_into_repo_during_merge_tree(self):
        repo = self.work / "ancestor-git-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        git("checkout", "-b", "feature")
        (repo / db_rel).write_bytes(b"feature-db")
        git("commit", "-am", "feature")
        feature_sha = git("rev-parse", "HEAD")
        git("checkout", "main")

        spec = importlib.util.spec_from_file_location("catalog_audit_git_ancestor_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        parent = self.work / "moved-snapshot-parent"
        output_dir = parent / "pinned-output"
        output_dir.mkdir(parents=True)
        moved_parent = repo / "moved"
        original_merge = module._merge_tree

        def move_merge(repo_arg, target, head):
            parent.rename(moved_parent)
            parent.symlink_to(moved_parent, target_is_directory=True)
            return original_merge(repo_arg, target, head)

        module._merge_tree = move_merge
        with self.assertRaises(module.GitAuditError):
            module.prepare_snapshots(repo, feature_sha, feature_sha, output_dir, str(db_rel))
        self.assertEqual(git("status", "--porcelain", "--untracked-files=all"), "")
        moved_output = moved_parent / "pinned-output"
        self.assertTrue(moved_output.is_dir())
        for name in ("diff-base.db", "head.db", "gate-base.db", "gate-merged.db"):
            self.assertFalse((moved_output / name).exists(), name)

    def test_git_helper_rejects_nonempty_wal_and_journal_in_git_trees(self):
        repo = self.work / "sidecar-git-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        base_sha = git("rev-parse", "HEAD")

        git("checkout", "-b", "wal")
        wal_path = repo / (str(db_rel) + "-wal")
        wal_path.write_bytes(b"W" * 64)
        git("add", "-A")
        git("commit", "-m", "add-wal")
        wal_sha = git("rev-parse", "HEAD")
        wal_path.unlink()
        git("add", "-A")
        git("commit", "-m", "remove-wal")
        feature_clean_sha = git("rev-parse", "HEAD")

        git("checkout", "-b", "target-clean", wal_sha)
        wal_path.unlink()
        (repo / db_rel).write_bytes(b"target-db")
        git("add", "-A")
        git("commit", "-m", "target-clean")
        target_clean_sha = git("rev-parse", "HEAD")

        git("checkout", "-b", "journal", base_sha)
        journal_path = repo / (str(db_rel) + "-journal")
        journal_path.write_bytes(b"J" * 32)
        git("add", "-A")
        git("commit", "-m", "add-journal")
        journal_sha = git("rev-parse", "HEAD")
        git("checkout", "-b", "upper-wal", base_sha)
        upper_wal_path = repo / (str(db_rel) + "-WAL")
        upper_wal_path.write_bytes(b"U" * 16)
        git("add", "-A")
        git("commit", "-m", "add-upper-wal")
        upper_wal_sha = git("rev-parse", "HEAD")
        git("checkout", "main")

        spec = importlib.util.spec_from_file_location("catalog_audit_git_sidecar_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        cases = (
            ("merge-base-wal", "merge-base", feature_clean_sha, target_clean_sha, "-wal"),
            ("head-wal", "head", wal_sha, base_sha, "-wal"),
            ("target-journal", "target", base_sha, journal_sha, "-journal"),
            ("target-upper-wal", "target", base_sha, upper_wal_sha, "-wal"),
        )
        for case_name, label, head_sha, target_sha, suffix in cases:
            with self.subTest(case=case_name):
                output_dir = self.work / f"sidecar-output-{label}"
                with self.assertRaises(module.GitAuditError) as ctx:
                    module.prepare_snapshots(
                        repo, head_sha, target_sha, output_dir, str(db_rel)
                    )
                message = str(ctx.exception)
                self.assertIn(label, message)
                self.assertIn(suffix, message)
                self.assertIn("sidecar", message)
                if output_dir.exists():
                    self.assertEqual(list(output_dir.iterdir()), [])
        merged_tree = module._merge_tree(repo, journal_sha, wal_sha)
        with self.assertRaises(module.GitAuditError) as ctx:
            module._reject_git_sidecars(repo, merged_tree, str(db_rel), "merged")
        self.assertIn("merged", str(ctx.exception))
        self.assertIn("sidecar", str(ctx.exception))

    def test_git_helper_staging_moved_into_repo_before_write_is_rejected(self):
        repo = self.work / "staging-move-git-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        git("checkout", "-b", "feature")
        (repo / db_rel).write_bytes(b"feature-db" * 2048)
        git("commit", "-am", "feature")
        feature_sha = git("rev-parse", "HEAD")
        git("checkout", "main")
        spec = importlib.util.spec_from_file_location("catalog_audit_git_staging_move_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        output_dir = self.work / "staging-move-output"
        original_staging = module._open_snapshot_staging_directory
        moved = {"path": None, "done": False}
        original_write = os.write
        write_calls = {"count": 0}

        def capture_and_move(output_fd, repo_identity):
            base_fd, name, staging_fd = original_staging(output_fd, repo_identity)
            if not moved["done"]:
                repo_fd = os.open(
                    str(repo),
                    os.O_RDONLY | getattr(os, "O_DIRECTORY", 0),
                )
                try:
                    os.rename(
                        name,
                        "moved-staging",
                        src_dir_fd=base_fd,
                        dst_dir_fd=repo_fd,
                    )
                finally:
                    os.close(repo_fd)
                moved["path"] = repo / "moved-staging"
                moved["done"] = True
            return base_fd, name, staging_fd

        def fail_second_write(descriptor, data):
            write_calls["count"] += 1
            if write_calls["count"] == 2:
                raise OSError(errno.ENOSPC, "simulated no space left")
            return original_write(descriptor, data)

        with mock.patch.object(
            module, "_open_snapshot_staging_directory", side_effect=capture_and_move
        ), mock.patch.object(module.os, "write", side_effect=fail_second_write):
            with self.assertRaises(module.GitAuditError):
                module.prepare_snapshots(
                    repo, feature_sha, feature_sha, output_dir, str(db_rel)
                )
        self.assertTrue(moved["done"])
        self.assertEqual(write_calls["count"], 0)
        moved_path = moved["path"]
        self.assertTrue(moved_path.is_dir())
        self.assertEqual(list(moved_path.iterdir()), [])
        if output_dir.exists():
            self.assertEqual(list(output_dir.iterdir()), [])
        self.assertEqual(git("status", "--porcelain", "--untracked-files=all"), "")

    def test_git_helper_quarantine_outside_repo_on_publish_enospc(self):
        repo = self.work / "quarantine-enospc-git-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        git("checkout", "-b", "feature")
        (repo / db_rel).write_bytes(b"feature-db" * 2048)
        git("commit", "-am", "feature")
        feature_sha = git("rev-parse", "HEAD")
        git("checkout", "main")
        spec = importlib.util.spec_from_file_location("catalog_audit_git_quarantine_enospc_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        fake_tmp = repo / "fake-tempdir"
        fake_tmp.mkdir()
        output_dir = self.work / "quarantine-enospc-output"
        original_rename = module._rename_no_replace
        calls = {"count": 0}

        def fail_second_rename(src_fd, src_name, dst_fd, dst_name):
            calls["count"] += 1
            if calls["count"] == 2:
                raise OSError(errno.ENOSPC, "simulated rename ENOSPC")
            return original_rename(src_fd, src_name, dst_fd, dst_name)

        with mock.patch.object(module.tempfile, "tempdir", str(fake_tmp)):
            with mock.patch.object(
                module, "_rename_no_replace", side_effect=fail_second_rename
            ):
                with self.assertRaises(OSError):
                    module.prepare_snapshots(
                        repo, feature_sha, feature_sha, output_dir, str(db_rel)
                    )
        self.assertGreaterEqual(calls["count"], 2)
        self.assertEqual(list(fake_tmp.iterdir()), [])
        if output_dir.exists():
            self.assertEqual(list(output_dir.iterdir()), [])
        self.assertEqual(git("status", "--porcelain", "--untracked-files=all"), "")

    def test_git_helper_short_write_then_staging_move_stops_next_write(self):
        repo = self.work / "short-write-move-git-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        git("checkout", "-b", "feature")
        (repo / db_rel).write_bytes(b"feature-db" * 4096)
        git("commit", "-am", "feature")
        feature_sha = git("rev-parse", "HEAD")
        git("checkout", "main")
        spec = importlib.util.spec_from_file_location("catalog_audit_git_short_write_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        output_dir = self.work / "short-write-move-output"
        original_staging = module._open_snapshot_staging_directory
        holder = {}

        def capture_staging(output_fd, repo_identity):
            result = original_staging(output_fd, repo_identity)
            holder["base_fd"], holder["name"], holder["staging_fd"] = result
            return result

        original_write = os.write
        writes = {"count": 0}

        def short_write_then_move(descriptor, data):
            writes["count"] += 1
            if writes["count"] == 1:
                result = original_write(descriptor, bytes(data[:1]))
                repo_fd = os.open(
                    str(repo),
                    os.O_RDONLY | getattr(os, "O_DIRECTORY", 0),
                )
                try:
                    os.rename(
                        holder["name"],
                        "moved-short-staging",
                        src_dir_fd=holder["base_fd"],
                        dst_dir_fd=repo_fd,
                    )
                finally:
                    os.close(repo_fd)
                return result
            raise AssertionError("second os.write must not run after staging move")

        with mock.patch.object(
            module, "_open_snapshot_staging_directory", side_effect=capture_staging
        ), mock.patch.object(module.os, "write", side_effect=short_write_then_move):
            with self.assertRaises(module.GitAuditError):
                module.prepare_snapshots(
                    repo, feature_sha, feature_sha, output_dir, str(db_rel)
                )
        self.assertEqual(writes["count"], 1)
        moved = repo / "moved-short-staging"
        self.assertTrue(moved.is_dir())
        total_size = sum(
            path.stat().st_size for path in moved.rglob("*") if path.is_file()
        )
        self.assertEqual(total_size, 1)
        self.assertFalse((repo / "head.db").exists())
        if output_dir.exists():
            self.assertEqual(list(output_dir.iterdir()), [])

    def test_git_helper_staging_outside_repo_and_rmdir_failure_reported(self):
        repo = self.work / "staging-enospc-git-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        git("checkout", "-b", "feature")
        (repo / db_rel).write_bytes(b"feature-db" * 2048)
        git("commit", "-am", "feature")
        feature_sha = git("rev-parse", "HEAD")
        git("checkout", "main")
        spec = importlib.util.spec_from_file_location("catalog_audit_git_staging_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        fake_tmp = repo / "tmpdir-inside-repo"
        fake_tmp.mkdir()
        output_dir = self.work / "staging-enospc-output"
        original_write = os.write
        calls = {"count": 0}

        def fail_second_write(descriptor, data):
            calls["count"] += 1
            if calls["count"] == 2:
                raise OSError(errno.ENOSPC, "simulated no space left")
            return original_write(descriptor, data)

        with mock.patch.object(module.tempfile, "gettempdir", return_value=str(fake_tmp)):
            with mock.patch.object(module.os, "write", side_effect=fail_second_write):
                with self.assertRaises(OSError):
                    module.prepare_snapshots(
                        repo, feature_sha, feature_sha, output_dir, str(db_rel)
                    )
        self.assertEqual(calls["count"], 2)
        self.assertEqual(list(fake_tmp.iterdir()), [])
        if output_dir.exists():
            self.assertEqual(list(output_dir.iterdir()), [])
        self.assertEqual(git("status", "--porcelain", "--untracked-files=all"), "")

        output_dir = self.work / "staging-rmdir-output"
        with mock.patch.object(
            module.os,
            "rmdir",
            side_effect=OSError(errno.EIO, "simulated rmdir EIO"),
        ):
            with self.assertRaises(module.GitAuditError) as ctx:
                module.prepare_snapshots(
                    repo, feature_sha, feature_sha, output_dir, str(db_rel)
                )
        self.assertIn("cannot remove snapshot staging directory", str(ctx.exception))
        if output_dir.exists():
            self.assertEqual(list(output_dir.iterdir()), [])
        self.assertEqual(git("status", "--porcelain", "--untracked-files=all"), "")

    def test_git_helper_writes_snapshots_privately_before_publication(self):
        repo = self.work / "private-snapshot-git-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        git("checkout", "-b", "feature")
        (repo / db_rel).write_bytes(b"feature-db" * 4096)
        git("commit", "-am", "feature")
        feature_sha = git("rev-parse", "HEAD")
        git("checkout", "main")
        spec = importlib.util.spec_from_file_location("catalog_audit_git_private_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        output_dir = self.work / "private-snapshot-output"
        original_write = os.write
        observed = {"checked": False, "head_absent": False}

        def inspect_private_write(descriptor, data):
            if not observed["checked"]:
                observed["head_absent"] = not (output_dir / "head.db").exists()
                observed["checked"] = True
            return original_write(descriptor, data)

        with mock.patch.object(module.os, "write", side_effect=inspect_private_write):
            summary = module.prepare_snapshots(
                repo, feature_sha, feature_sha, output_dir, str(db_rel)
            )
        self.assertTrue(observed["checked"])
        self.assertTrue(observed["head_absent"])
        self.assertFalse((repo / "head.db").exists())
        self.assertEqual(git("status", "--porcelain", "--untracked-files=all"), "")
        for name in ("diff-base.db", "head.db", "gate-base.db", "gate-merged.db"):
            path = output_dir / name
            self.assertTrue(path.is_file(), name)
            self.assertEqual(path.stat().st_nlink, 1)
            self.assertEqual(path.read_bytes(), b"feature-db" * 4096)
        self.assertEqual(summary["head_sha"], feature_sha)

    def test_git_helper_rejects_sidecar_directories_and_malformed_tree_listings(self):
        repo = self.work / "sidecar-dir-git-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        base_sha = git("rev-parse", "HEAD")
        commits = {}
        for suffix in ("-wal", "-journal"):
            branch = f"dir{suffix}"
            git("checkout", "-b", branch, base_sha)
            nested = repo / (str(db_rel) + suffix) / "file"
            nested.parent.mkdir(parents=True)
            nested.write_bytes(b"nested")
            git("add", "-A")
            git("commit", "-m", branch)
            commits[suffix] = git("rev-parse", "HEAD")
        git("checkout", "main")

        spec = importlib.util.spec_from_file_location("catalog_audit_git_dir_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        for suffix, head_sha in commits.items():
            with self.subTest(suffix=suffix):
                output_dir = self.work / f"sidecar-dir-out{suffix}"
                with self.assertRaises(module.GitAuditError) as ctx:
                    module.prepare_snapshots(repo, head_sha, base_sha, output_dir, str(db_rel))
                self.assertIn("sidecar", str(ctx.exception))
                self.assertIn("non-regular", str(ctx.exception))
                if output_dir.exists():
                    self.assertEqual(list(output_dir.iterdir()), [])

        original_git = module._git
        blob_sha = "a" * 40
        malformed_outputs = (
            b"",
            b"bad\x00",
            b"100644 blob " + blob_sha.encode("ascii") + b"\tother.db\x00",
        )
        for index, bad_stdout in enumerate(malformed_outputs):
            with self.subTest(malformed=index):

                def fake_git(repo_arg, *args, text=True, stdout=bad_stdout):
                    if args and args[0] == "ls-tree":
                        return subprocess.CompletedProcess(
                            ["git", "ls-tree"], 0, stdout=stdout, stderr=b""
                        )
                    return original_git(repo_arg, *args, text=text)

                with mock.patch.object(module, "_git", side_effect=fake_git):
                    with self.assertRaises(module.GitAuditError):
                        module._reject_git_sidecars(
                            repo, base_sha, str(db_rel), "merge-base"
                        )

    def test_git_helper_rejects_git_sidecars_with_case_variant_dir_and_subdir_repo(self):
        repo = self.work / "case-dir-sidecar-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        base_sha = git("rev-parse", "HEAD")

        git("checkout", "-b", "subdir-sidecar", base_sha)
        exact_sidecar = repo / (str(db_rel) + "-wal")
        exact_sidecar.write_bytes(b"S" * 48)
        git("add", "-A")
        git("commit", "-m", "add-exact-sidecar")
        subdir_sidecar_sha = git("rev-parse", "HEAD")
        git("checkout", "main")

        case_path = "SystemEQ for Mac/resources/EQDatabase.db-wal"
        blob_sha = subprocess.run(
            ["git", "-C", str(repo), "hash-object", "-w", "--stdin"],
            input=b"C" * 48,
            check=True,
            capture_output=True,
        ).stdout.decode("ascii").strip()
        case_index = self.work / "case-dir.index"
        env = dict(os.environ, GIT_INDEX_FILE=str(case_index))
        subprocess.run(
            ["git", "-C", str(repo), "read-tree", base_sha],
            env=env,
            check=True,
            capture_output=True,
        )
        subprocess.run(
            [
                "git", "-C", str(repo), "update-index", "--add", "--cacheinfo",
                "100644", blob_sha, case_path,
            ],
            env=env,
            check=True,
            capture_output=True,
        )
        case_tree = subprocess.run(
            ["git", "-C", str(repo), "write-tree"],
            env=env,
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        case_dir_sha = subprocess.run(
            ["git", "-C", str(repo), "commit-tree", case_tree, "-p", base_sha, "-m", "case-dir"],
            env=env,
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        case_index.unlink()

        spec = importlib.util.spec_from_file_location("catalog_audit_git_case_dir_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        case_out = self.work / "case-dir-sidecar-out"
        with self.assertRaises(module.GitAuditError) as ctx:
            module.prepare_snapshots(repo, case_dir_sha, base_sha, case_out, str(db_rel))
        self.assertIn("head", str(ctx.exception))
        self.assertIn("sidecar", str(ctx.exception))
        if case_out.exists():
            self.assertEqual(list(case_out.iterdir()), [])

        subdir_out = self.work / "subdir-sidecar-out"
        with self.assertRaises(module.GitAuditError) as ctx:
            module.prepare_snapshots(
                repo / "SystemEQ for Mac", subdir_sidecar_sha, base_sha, subdir_out, str(db_rel)
            )
        self.assertIn("head", str(ctx.exception))
        self.assertIn("sidecar", str(ctx.exception))
        if subdir_out.exists():
            self.assertEqual(list(subdir_out.iterdir()), [])

    def test_git_helper_rejects_noncanonical_db_paths_before_creating_output(self):
        repo = self.work / "noncanonical-git-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        base_sha = git("rev-parse", "HEAD")
        git("checkout", "-b", "sidecar", base_sha)
        (repo / (str(db_rel) + "-wal")).write_bytes(b"W" * 48)
        git("add", "-A")
        git("commit", "-m", "add-wal")
        sidecar_sha = git("rev-parse", "HEAD")
        git("checkout", "main")

        spec = importlib.util.spec_from_file_location("catalog_audit_git_noncanonical_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        bad_paths = (
            "./SystemEQ for Mac/Resources/EQDatabase.db",
            "../SystemEQ for Mac/Resources/EQDatabase.db",
            "SystemEQ for Mac/Resources/./EQDatabase.db",
            "SystemEQ for Mac/Resources/../Resources/EQDatabase.db",
        )
        for index, bad_path in enumerate(bad_paths):
            with self.subTest(db_path=bad_path):
                output_dir = self.work / f"noncanonical-out-{index}"
                with self.assertRaises(module.GitAuditError) as ctx:
                    module.prepare_snapshots(
                        repo / "SystemEQ for Mac", sidecar_sha, base_sha, output_dir, bad_path
                    )
                self.assertIn("canonical", str(ctx.exception))
                self.assertFalse(output_dir.exists())

    def test_git_helper_quarantine_rollback_does_not_overwrite_appearing_database(self):
        repo = self.work / "quarantine-rollback-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        git("checkout", "-b", "feature")
        (repo / db_rel).write_bytes(b"feature-db")
        git("commit", "-am", "feature")
        feature_sha = git("rev-parse", "HEAD")
        git("checkout", "main")
        spec = importlib.util.spec_from_file_location("catalog_audit_git_rollback_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        output_dir = self.work / "quarantine-rollback-output"
        source_db = self.copy_db(self.base, "quarantine-rollback-db.db")
        source_bytes = source_db.read_bytes()
        original_stat = os.stat
        state = {"phase": "idle", "armed": False}

        def fail_verification(*args, **kwargs):
            state["armed"] = True
            raise module.GitAuditError("forced verification failure")

        def custom_stat(path, *args, **kwargs):
            if os.fspath(path) == "head.db" and kwargs.get("dir_fd") is not None:
                try:
                    info = original_stat(path, *args, **kwargs)
                except FileNotFoundError:
                    if state["armed"] and state["phase"] == "head_replaced":
                        os.rename(source_db, output_dir / "head.db")
                        state["phase"] = "db_placed"
                    raise
                if state["armed"] and state["phase"] == "idle":
                    foreign_tmp = output_dir / "foreign.tmp"
                    foreign_tmp.write_bytes(b"tiny!")
                    os.replace(foreign_tmp, output_dir / "head.db")
                    state["phase"] = "head_replaced"
                return info
            return original_stat(path, *args, **kwargs)

        module._verify_snapshot_paths = fail_verification
        with mock.patch.object(module.os, "stat", side_effect=custom_stat):
            with self.assertRaises(module.GitAuditError):
                module.prepare_snapshots(
                    repo, feature_sha, feature_sha, output_dir, str(db_rel)
                )
        self.assertEqual(state["phase"], "db_placed")
        self.assertTrue((output_dir / "head.db").is_file())
        self.assertEqual((output_dir / "head.db").read_bytes(), source_bytes)

    def test_git_helper_failure_quarantine_never_deletes_replaced_database(self):
        repo = self.work / "quarantine-git-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        git("checkout", "-b", "feature")
        (repo / db_rel).write_bytes(b"feature-db")
        git("commit", "-am", "feature")
        feature_sha = git("rev-parse", "HEAD")
        git("checkout", "main")
        spec = importlib.util.spec_from_file_location("catalog_audit_git_quarantine_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        output_dir = self.work / "quarantine-output"
        source_db = self.copy_db(self.base, "quarantine-source.db")
        source_bytes = source_db.read_bytes()
        original_stat = os.stat
        moved = {"done": False}

        def fail_verification(*args, **kwargs):
            raise module.GitAuditError("forced verification failure")

        def move_db_on_cleanup_stat(path, *args, **kwargs):
            info = original_stat(path, *args, **kwargs)
            if (
                not moved["done"]
                and os.fspath(path) == "head.db"
                and kwargs.get("dir_fd") is not None
            ):
                os.replace(source_db, output_dir / "head.db")
                moved["done"] = True
            return info

        module._verify_snapshot_paths = fail_verification
        with mock.patch.object(module.os, "stat", side_effect=move_db_on_cleanup_stat):
            with self.assertRaises(module.GitAuditError):
                module.prepare_snapshots(
                    repo, feature_sha, feature_sha, output_dir, str(db_rel)
                )
        self.assertTrue(moved["done"])
        self.assertTrue((output_dir / "head.db").is_file())
        self.assertEqual((output_dir / "head.db").read_bytes(), source_bytes)

    def test_git_helper_rechecks_ancestors_before_each_snapshot_write(self):
        repo = self.work / "per-write-git-repo"
        repo.mkdir()
        git = lambda *args: subprocess.run(
            ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        git("checkout", "-b", "feature")
        (repo / db_rel).write_bytes(b"feature-db")
        git("commit", "-am", "feature")
        feature_sha = git("rev-parse", "HEAD")
        git("checkout", "main")

        spec = importlib.util.spec_from_file_location("catalog_audit_git_per_write_test", GIT_HELPER)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        parent = self.work / "per-write-parent"
        output_dir = parent / "pinned-output"
        output_dir.mkdir(parents=True)
        moved_parent = repo / "moved-while-writing"
        original_assert = module._assert_output_binding
        moved = {"done": False}

        def move_between_writes(out_dir, directory_fd, repo_identity):
            snapshots = [entry for entry in output_dir.iterdir() if entry.is_file()]
            if not moved["done"] and len(snapshots) == 1:
                parent.rename(moved_parent)
                parent.symlink_to(moved_parent, target_is_directory=True)
                moved["done"] = True
            return original_assert(out_dir, directory_fd, repo_identity)

        module._assert_output_binding = move_between_writes
        original_unlink = module.os.unlink
        unlink_calls = {"count": 0}

        def forbidden_unlink(path, *args, **kwargs):
            unlink_calls["count"] += 1
            return original_unlink(path, *args, **kwargs)

        with mock.patch.object(module.os, "unlink", side_effect=forbidden_unlink):
            with self.assertRaises(module.GitAuditError):
                module.prepare_snapshots(repo, feature_sha, feature_sha, output_dir, str(db_rel))
        self.assertEqual(unlink_calls["count"], 0)
        self.assertTrue(moved["done"])
        moved_output = moved_parent / "pinned-output"
        self.assertTrue(moved_output.is_dir())
        self.assertEqual(list(moved_output.iterdir()), [])
        self.assertEqual(git("status", "--porcelain", "--untracked-files=all"), "")

    def test_git_helper_resolves_diff_and_merge_gate_exactly(self):
        repo = self.work / "git-repo"
        repo.mkdir()
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")

        def git(*args):
            return subprocess.run(
                ["git", "-C", str(repo), *args],
                check=True,
                capture_output=True,
                text=True,
            ).stdout.strip()

        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        (repo / db_rel).parent.mkdir(parents=True)
        (repo / db_rel).write_bytes(b"base-db")
        git("add", ".")
        git("commit", "-m", "base")
        base_sha = git("rev-parse", "HEAD")
        git("checkout", "-b", "feature")
        (repo / db_rel).write_bytes(b"feature-db")
        git("commit", "-am", "feature")
        feature_sha = git("rev-parse", "HEAD")
        git("checkout", "main")
        (repo / "README.md").write_text("target advanced")
        git("add", "README.md")
        git("commit", "-m", "target advance")
        target_sha = git("rev-parse", "HEAD")
        output = self.work / "helper-output"
        result = subprocess.run(
            [
                sys.executable,
                str(GIT_HELPER),
                "--repo", str(repo),
                "--head", feature_sha,
                "--target", target_sha,
                "--output-dir", str(output),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((output / "diff-base.db").read_bytes(), b"base-db")
        self.assertEqual((output / "head.db").read_bytes(), b"feature-db")
        self.assertEqual((output / "gate-base.db").read_bytes(), b"base-db")
        self.assertEqual((output / "gate-merged.db").read_bytes(), b"feature-db")

        protected = repo / "protected.txt"
        protected.write_bytes(b"PROTECTED")
        unsafe_output = self.work / "helper-unsafe"
        unsafe_output.mkdir()
        (unsafe_output / "head.db").symlink_to(protected)
        unsafe = subprocess.run(
            [
                sys.executable,
                str(GIT_HELPER),
                "--repo", str(repo),
                "--head", feature_sha,
                "--target", target_sha,
                "--output-dir", str(unsafe_output),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertNotEqual(unsafe.returncode, 0)
        self.assertEqual(protected.read_bytes(), b"PROTECTED")
        self.assertFalse((unsafe_output / "diff-base.db").exists())
        inside = subprocess.run(
            [
                sys.executable,
                str(GIT_HELPER),
                "--repo", str(repo),
                "--head", feature_sha,
                "--target", target_sha,
                "--output-dir", str(repo / "out"),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertNotEqual(inside.returncode, 0)
        self.assertFalse((repo / "out").exists())
        subdir = repo / "sub"
        subdir.mkdir()
        nested = subprocess.run(
            [
                sys.executable,
                str(GIT_HELPER),
                "--repo", str(subdir),
                "--head", feature_sha,
                "--target", target_sha,
                "--output-dir", str(repo / "nested-out"),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertNotEqual(nested.returncode, 0)
        self.assertFalse((repo / "nested-out").exists())

        spaced_repo = self.work / "repo-with-trailing-space "
        spaced_repo.mkdir()

        def git_in(cwd, *args):
            return subprocess.run(
                ["git", "-C", str(cwd), *args],
                check=True,
                capture_output=True,
                text=True,
            ).stdout.strip()

        git_in(spaced_repo, "init", "-b", "main")
        git_in(spaced_repo, "config", "user.name", "Fixture")
        git_in(spaced_repo, "config", "user.email", "fixture@example.invalid")
        (spaced_repo / db_rel).parent.mkdir(parents=True)
        (spaced_repo / db_rel).write_bytes(b"spaced-db")
        git_in(spaced_repo, "add", ".")
        git_in(spaced_repo, "commit", "-m", "spaced")
        spaced_sha = git_in(spaced_repo, "rev-parse", "HEAD")
        spaced_out = spaced_repo / "out"
        spaced = subprocess.run(
            [
                sys.executable,
                str(GIT_HELPER),
                "--repo", str(spaced_repo),
                "--head", spaced_sha,
                "--target", spaced_sha,
                "--output-dir", str(spaced_out),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertNotEqual(spaced.returncode, 0)
        self.assertFalse(spaced_out.exists())

        newline_repo = self.work / "repo-trailing-newline\n"
        newline_repo.mkdir()
        git_in(newline_repo, "init", "-b", "main")
        git_in(newline_repo, "config", "user.name", "Fixture")
        git_in(newline_repo, "config", "user.email", "fixture@example.invalid")
        (newline_repo / db_rel).parent.mkdir(parents=True)
        (newline_repo / db_rel).write_bytes(b"newline-db")
        git_in(newline_repo, "add", ".")
        git_in(newline_repo, "commit", "-m", "newline")
        newline_sha = git_in(newline_repo, "rev-parse", "HEAD")
        newline_out = newline_repo / "out"
        newline = subprocess.run(
            [
                sys.executable,
                str(GIT_HELPER),
                "--repo", str(newline_repo),
                "--head", newline_sha,
                "--target", newline_sha,
                "--output-dir", str(newline_out),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertNotEqual(newline.returncode, 0)
        self.assertFalse(newline_out.exists())

        cr_repo = self.work / "repo-trailing-cr\r"
        cr_repo.mkdir()
        git_in(cr_repo, "init", "-b", "main")
        git_in(cr_repo, "config", "user.name", "Fixture")
        git_in(cr_repo, "config", "user.email", "fixture@example.invalid")
        (cr_repo / db_rel).parent.mkdir(parents=True)
        (cr_repo / db_rel).write_bytes(b"cr-db")
        git_in(cr_repo, "add", ".")
        git_in(cr_repo, "commit", "-m", "cr")
        cr_sha = git_in(cr_repo, "rev-parse", "HEAD")
        cr_out = cr_repo / "out"
        cr = subprocess.run(
            [
                sys.executable,
                str(GIT_HELPER),
                "--repo", str(cr_repo),
                "--head", cr_sha,
                "--target", cr_sha,
                "--output-dir", str(cr_out),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertNotEqual(cr.returncode, 0)
        self.assertFalse(cr_out.exists())

        git("checkout", "-b", "conflict", base_sha)
        (repo / db_rel).write_bytes(b"conflict-feature")
        git("commit", "-am", "conflict feature")
        conflict_feature = git("rev-parse", "HEAD")
        git("checkout", "main")
        (repo / db_rel).write_bytes(b"conflict-target")
        git("commit", "-am", "conflict target")
        conflict_target = git("rev-parse", "HEAD")
        bad_output = self.work / "helper-conflict"
        bad = subprocess.run(
            [
                sys.executable,
                str(GIT_HELPER),
                "--repo", str(repo),
                "--head", conflict_feature,
                "--target", conflict_target,
                "--output-dir", str(bad_output),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("conflict", (bad.stdout + bad.stderr).lower())
        self.assertFalse((bad_output / "gate-merged.db").exists())

        missing = subprocess.run(
            [
                sys.executable,
                str(GIT_HELPER),
                "--repo", str(repo),
                "--head", "0" * 40,
                "--target", target_sha,
                "--output-dir", str(self.work / "helper-missing"),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertNotEqual(missing.returncode, 0)

    def test_workflows_gate_catalog_updates_before_pr(self):
        update = (ROOT / ".github/workflows/update-eq-database.yml").read_text()
        positions = [
            update.index("Verify update branch is main"),
            update.index("Save base catalog database"),
            update.index("Build EQ Database"),
            update.index("Audit catalog database"),
            update.index("Create Pull Request"),
            update.index("Verify PR catalog and publish audit check"),
        ]
        self.assertEqual(positions, sorted(positions))
        self.assertIn("checks: write", update)
        self.assertIn("base: main", update)
        self.assertIn('refs/heads/main', update)
        self.assertIn("git rev-parse --abbrev-ref HEAD", update)
        self.assertIn("body-path: ${{ runner.temp }}/catalog-audit/pr-body.md", update)
        self.assertIn("--diff-base \"$BASE\"", update)
        self.assertIn("--gate-base \"$BASE\"", update)
        self.assertIn("AUDITED_DB_SHA", update)
        self.assertIn("Scripts/catalog_audit_git.py", update)
        self.assertIn("PR_HEAD_DB_SHA", update)
        self.assertIn("--diff-base \"$VERIFY/snapshots/diff-base.db\"", update)
        self.assertIn("--gate-base \"$VERIFY/snapshots/gate-base.db\"", update)
        self.assertIn('"name": "Catalog Database Audit"', update)
        pr_workflow = (ROOT / ".github/workflows/catalog-audit.yml").read_text()
        self.assertIn("name: Catalog Database Audit", pr_workflow)
        self.assertNotIn("paths:", pr_workflow)
        self.assertIn("EVENT_HEAD_SHA", pr_workflow)
        self.assertIn("FETCHED_HEAD_SHA", pr_workflow)
        self.assertIn("Scripts/catalog_audit_git.py", pr_workflow)
        self.assertIn("git merge-tree", (ROOT / "Scripts/catalog_audit_git.py").read_text())
        self.assertIn("--diff-base \"$WORK/snapshots/diff-base.db\"", pr_workflow)
        self.assertIn("--gate-base \"$WORK/snapshots/gate-base.db\"", pr_workflow)
        code_quality = (ROOT / ".github/workflows/code-quality.yml").read_text()
        self.assertIn("python3 Scripts/test_catalog_audit.py -v", code_quality)

    def test_update_workflow_audit_step_blocks_invalid_and_writes_body(self):
        workflow = (ROOT / ".github/workflows/update-eq-database.yml").read_text()
        match = re.search(
            r"(?ms)^      - name: Audit catalog database\n.*?^        run: \|\n(.*?)(?=^      - name:|\Z)",
            workflow,
        )
        self.assertIsNotNone(match)
        command = textwrap.dedent(match.group(1))
        workspace = self.work / "workflow-repo"
        db = workspace / "SystemEQ for Mac/Resources/EQDatabase.db"
        db.parent.mkdir(parents=True)
        shutil.copyfile(self.base, db)
        (workspace / "Scripts").mkdir()
        shutil.copyfile(SCRIPT, workspace / "Scripts/catalog_audit.py")
        runner_temp = self.work / "runner-temp"
        (runner_temp / "catalog-audit").mkdir(parents=True)
        shutil.copyfile(self.base, runner_temp / "catalog-audit/base.db")
        summary = self.work / "step-summary.md"
        github_env = self.work / "github-env"
        env = dict(
            os.environ,
            PATH=os.environ.get("PATH", "/usr/bin:/bin"),
            PYTHONDONTWRITEBYTECODE="1",
            RUNNER_TEMP=str(runner_temp),
            GITHUB_STEP_SUMMARY=str(summary),
            GITHUB_ENV=str(github_env),
            DB_SIZE="123",
            DB_DATE="2026-01-01",
            AUTO_EQ_REVISION="a" * 40,
        )
        env.pop("GITHUB_ENV_OLD", None)
        result = subprocess.run(
            ["/bin/bash", "-euo", "pipefail", "-c", command],
            cwd=workspace,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        body = runner_temp / "catalog-audit/pr-body.md"
        self.assertTrue(body.is_file())
        self.assertIn("### Catalog audit", body.read_text())
        self.assertIn("AUDITED_DB_SHA=" + hashlib.sha256(self.base.read_bytes()).hexdigest(), github_env.read_text())
        self.assertIn("Structural checks", summary.read_text())

        invalid = self.copy_db(self.base, "workflow-invalid.db")
        self.mutate(invalid, "UPDATE presets SET measurement_rig='' WHERE id=1")
        shutil.copyfile(invalid, db)
        body.unlink()
        summary.write_text("")
        github_env.write_text("")
        failed = subprocess.run(
            ["/bin/bash", "-euo", "pipefail", "-c", command],
            cwd=workspace,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertNotEqual(failed.returncode, 0)
        self.assertFalse(body.exists())
        self.assertNotIn("AUDITED_DB_SHA=", github_env.read_text())
        self.assertIn("FAIL", summary.read_text())

    def test_update_workflow_post_pr_step_checks_blob_merge_and_response(self):
        workflow = (ROOT / ".github/workflows/update-eq-database.yml").read_text()
        match = re.search(
            r"(?ms)^      - name: Verify PR catalog and publish audit check\n.*?^        run: \|\n(.*?)(?=^      - name:|\Z)",
            workflow,
        )
        self.assertIsNotNone(match)
        command = textwrap.dedent(match.group(1)).replace(
            "${{ github.repository }}", "owner/project"
        )
        origin = self.work / "origin.git"
        repo = self.work / "post-pr-repo"
        git = lambda cwd, *args: subprocess.run(
            ["git", "-C", str(cwd), *args], check=True, capture_output=True, text=True
        ).stdout.strip()
        subprocess.run(
            ["git", "init", "--bare", str(origin)], check=True, capture_output=True
        )
        repo.mkdir()
        git(repo, "init", "-b", "main")
        git(repo, "config", "user.name", "Fixture")
        git(repo, "config", "user.email", "fixture@example.invalid")
        git(repo, "remote", "add", "origin", str(origin))
        db_rel = Path("SystemEQ for Mac/Resources/EQDatabase.db")
        (repo / db_rel).parent.mkdir(parents=True)
        shutil.copyfile(self.base, repo / db_rel)
        (repo / "Scripts").mkdir()
        for name in ("catalog_audit.py", "catalog_audit_git.py"):
            shutil.copyfile(ROOT / "Scripts" / name, repo / "Scripts" / name)
        git(repo, "add", ".")
        git(repo, "commit", "-m", "base")
        git(repo, "push", "origin", "main")
        main_sha = git(repo, "rev-parse", "HEAD")
        git(repo, "checkout", "-b", "feature")
        feature_db = self.copy_db(self.base, "post-pr-feature.db")
        self.mutate(feature_db, "UPDATE presets SET preamp_gain=-6.5 WHERE id=1")
        shutil.copyfile(feature_db, repo / db_rel)
        git(repo, "commit", "-am", "catalog update")
        feature_sha = git(repo, "rev-parse", "HEAD")
        git(repo, "push", "origin", f"{feature_sha}:refs/pull/7/head")
        audited_hash = hashlib.sha256(feature_db.read_bytes()).hexdigest()

        bin_dir = self.work / "fake-bin"
        bin_dir.mkdir()
        fake_gh = bin_dir / "gh"
        fake_gh.write_text(
            "#!" + sys.executable + "\n"
            "import json, os, sys\n"
            "from pathlib import Path\n"
            "args = sys.argv[1:]\n"
            "log = Path(os.environ['FAKE_GH_LOG'])\n"
            "with log.open('a', encoding='utf-8') as stream:\n"
            "    stream.write(json.dumps(args) + '\\n')\n"
            "if args[:1] == ['api'] and any('/pulls/' in a for a in args):\n"
            "    print(os.environ['FAKE_GH_HEAD_SHA'])\n"
            "    sys.exit(int(os.environ.get('FAKE_GH_HEAD_EXIT', '0')))\n"
            "if args[:1] == ['api'] and '--method' in args and 'POST' in args:\n"
            "    payload = json.loads(Path(args[args.index('--input') + 1]).read_text())\n"
            "    response = os.environ.get('FAKE_GH_POST_RESPONSE')\n"
            "    if response is None:\n"
            "        response = json.dumps({'id': 123, 'name': payload['name'], "
            "'head_sha': payload['head_sha'], 'status': 'completed', 'conclusion': payload['conclusion']})\n"
            "    sys.stdout.write(response)\n"
            "    sys.exit(0)\n"
            "print('unexpected gh args: ' + repr(args), file=sys.stderr)\n"
            "sys.exit(2)\n"
        )
        fake_gh.chmod(0o755)

        def run_post_step(name, *, audited, post_response=None, extra_env=None):
            runner_temp = self.work / f"runner-{name}"
            runner_temp.mkdir()
            log = self.work / f"gh-{name}.log"
            summary = self.work / f"summary-{name}.md"
            env = dict(
                os.environ,
                PATH=f"{bin_dir}:{os.environ.get('PATH', '')}",
                PYTHONDONTWRITEBYTECODE="1",
                GH_TOKEN="fake",
                PR_NUMBER="7",
                RUNNER_TEMP=str(runner_temp),
                GITHUB_STEP_SUMMARY=str(summary),
                FAKE_GH_LOG=str(log),
                FAKE_GH_HEAD_SHA=feature_sha,
                FAKE_GH_HEAD_EXIT="0",
                AUDITED_DB_SHA=audited,
            )
            env.pop("FAKE_GH_POST_RESPONSE", None)
            if post_response is not None:
                env["FAKE_GH_POST_RESPONSE"] = post_response
            if extra_env:
                env.update(extra_env)
            result = subprocess.run(
                ["/bin/bash", "-euo", "pipefail", "-c", command],
                cwd=repo,
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
            )
            calls = [
                json.loads(line) for line in log.read_text().splitlines() if line.strip()
            ] if log.exists() else []
            return result, calls, summary

        ok, calls, summary = run_post_step("ok", audited=audited_hash)
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
        self.assertEqual(len(calls), 2)
        self.assertTrue(any("POST" in call for call in calls), calls)
        self.assertIn("Post-PR catalog verification", summary.read_text())
        self.assertIn("PASS: all databases satisfy the catalog contract.", summary.read_text())

        wrong_hash, calls, _ = run_post_step("wrong-hash", audited="0" * 64)
        self.assertNotEqual(wrong_hash.returncode, 0)
        self.assertFalse(any("POST" in call for call in calls), calls)

        empty_response, calls, _ = run_post_step(
            "empty-response", audited=audited_hash, post_response=""
        )
        self.assertNotEqual(empty_response.returncode, 0)
        self.assertTrue(any("POST" in call for call in calls), calls)

        bool_id = json.dumps({
            "id": True,
            "name": "Catalog Database Audit",
            "head_sha": feature_sha,
            "status": "completed",
            "conclusion": "success",
        })
        bool_response, calls, _ = run_post_step(
            "bool-id", audited=audited_hash, post_response=bool_id
        )
        self.assertNotEqual(bool_response.returncode, 0)
        self.assertTrue(any("POST" in call for call in calls), calls)

        get_failed, calls, _ = run_post_step(
            "get-failed", audited=audited_hash, extra_env={"FAKE_GH_HEAD_EXIT": "1"}
        )
        self.assertNotEqual(get_failed.returncode, 0)
        self.assertFalse(any("POST" in call for call in calls), calls)

        # Ensure the fixture's main branch was not silently modified by the step.
        self.assertEqual(git(repo, "rev-parse", "main"), main_sha)

    # --- CLI / purity -------------------------------------------------------
    def test_report_path_aliasing_input_is_rejected_without_writes(self):
        before = {name: self.state(path) for name, path in (("base", self.base),)}
        link = self.work / "report-link.md"
        link.symlink_to(self.base)
        hard = self.work / "report-hard.md"
        os.link(self.base, hard)
        for target in (self.base, link, hard):
            with self.subTest(target=target.name):
                result = self.run_cli(self.base, self.base, self.base, self.base, "--report", str(target))
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertEqual(self.state(self.base), before["base"])
                self.assertEqual(link.read_bytes()[:6], b"SQLite")
        for suffix in ("-wal", "-shm", "-journal"):
            sidecar = Path(str(self.base) + suffix)
            sidecar.write_bytes(b"sidecar-marker")
            sidecar_link = self.work / f"report-link{suffix}"
            sidecar_link.symlink_to(sidecar)
            for target in (sidecar, sidecar_link):
                with self.subTest(sidecar=suffix, target=target.name):
                    result = self.run_cli(
                        self.base, self.base, self.base, self.base, "--report", str(target)
                    )
                    self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                    self.assertEqual(sidecar.read_bytes(), b"sidecar-marker")
            sidecar.unlink()
            sidecar_link.unlink()
        for suffix in ("-WAL", "-SHM", "-JOURNAL"):
            absent_sidecar = Path(str(self.base) + suffix)
            result = self.run_cli(
                self.base, self.base, self.base, self.base,
                "--report", str(absent_sidecar),
            )
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertFalse(absent_sidecar.exists())
        real_dir = self.work / "real-report-dir"
        real_dir.mkdir()
        linked_dir = self.work / "report-dir-link"
        linked_dir.symlink_to(real_dir, target_is_directory=True)
        parent_result = self.run_cli(
            self.base, self.base, self.base, self.base,
            "--report", str(linked_dir / "report.md"),
        )
        self.assertEqual(parent_result.returncode, 2, parent_result.stdout + parent_result.stderr)
        self.assertFalse((real_dir / "report.md").exists())

    def test_report_protection_stat_errors_fail_closed_without_db_modification(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_report_eio_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        original_stat = os.stat
        protected_path = str(self.base)

        def fail_stat(path, *args, **kwargs):
            if not kwargs.get("dir_fd") and os.fspath(path) == protected_path:
                raise OSError(5, "simulated I/O error")
            return original_stat(path, *args, **kwargs)

        before = self.state(self.base)
        report_path = self.work / "failclosed-report.md"
        with mock.patch.object(module.os, "stat", side_effect=fail_stat):
            with contextlib.redirect_stderr(io.StringIO()) as stderr:
                with self.assertRaises(SystemExit) as ctx:
                    module.main(
                        [
                            "--diff-base", str(self.base),
                            "--head", str(self.base),
                            "--gate-base", str(self.base),
                            "--gate-merged", str(self.base),
                            "--report", str(report_path),
                        ]
                    )
        self.assertEqual(ctx.exception.code, 2)
        self.assertIn("cannot verify", stderr.getvalue())
        self.assertFalse(report_path.exists())
        self.assertEqual(self.state(self.base), before)
        self.assertTrue(self.base.read_bytes().startswith(b"SQLite format 3\x00"))

        alias = self.base.with_name(self.base.name.upper())
        try:
            alias_exists = alias != self.base and alias.exists() and os.path.samefile(alias, self.base)
        except OSError:
            alias_exists = False
        if alias_exists:
            before_alias = self.state(self.base)
            with mock.patch.object(module.os, "stat", side_effect=fail_stat):
                with contextlib.redirect_stderr(io.StringIO()) as stderr:
                    with self.assertRaises(SystemExit) as ctx:
                        module.main(
                            [
                                "--diff-base", str(self.base),
                                "--head", str(self.base),
                                "--gate-base", str(self.base),
                                "--gate-merged", str(self.base),
                                "--report", str(alias),
                            ]
                        )
            self.assertEqual(ctx.exception.code, 2)
            self.assertIn("cannot verify", stderr.getvalue())
            self.assertEqual(self.state(self.base), before_alias)
            self.assertTrue(self.base.read_bytes().startswith(b"SQLite format 3\x00"))

    def test_existing_report_preserved_on_write_failure(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_report_preserve_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        report_path = self.work / "existing-report.md"
        report_path.write_text("previous report\n", encoding="utf-8")
        before_stat = os.stat(report_path)
        before_state = self.state(self.base)

        original_write = os.write
        write_calls = {"count": 0}

        def fail_after_partial_write(descriptor, data):
            write_calls["count"] += 1
            if write_calls["count"] == 1:
                return original_write(descriptor, bytes(data[:3]))
            raise OSError(errno.EIO, "persistent simulated write failure")

        with mock.patch.object(module.os, "write", side_effect=fail_after_partial_write):
            with contextlib.redirect_stderr(io.StringIO()) as stderr:
                status = module.main(
                    [
                        "--diff-base", str(self.base),
                        "--head", str(self.base),
                        "--gate-base", str(self.base),
                        "--gate-merged", str(self.base),
                        "--report", str(report_path),
                    ]
                )
        self.assertGreaterEqual(write_calls["count"], 2)
        self.assertEqual(status, 2)
        self.assertIn("cannot write report", stderr.getvalue())
        self.assertEqual(report_path.read_text(encoding="utf-8"), "previous report\n")
        after_stat = os.stat(report_path)
        self.assertEqual(
            (after_stat.st_dev, after_stat.st_ino),
            (before_stat.st_dev, before_stat.st_ino),
        )
        self.assertEqual(self.state(self.base), before_state)
        self.assertFalse(
            any(path.name.startswith(f".{report_path.name}.") for path in self.work.iterdir())
        )

    def test_existing_report_swapped_to_fifo_fails_without_blocking(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_report_fifo_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        report_path = self.work / "fifo-report.md"
        report_path.write_text("previous report\n", encoding="utf-8")
        parent_fd, name, identity = module._open_report_target(
            str(report_path), [str(self.base)]
        )
        report_path.unlink()
        os.mkfifo(report_path)
        outcome = {}

        def attempt_write():
            try:
                module._write_report(parent_fd, name, "# report\n", identity)
                outcome["result"] = "unexpected success"
            except BaseException as exc:
                outcome["error"] = exc

        worker = threading.Thread(target=attempt_write, daemon=True)
        try:
            worker.start()
            worker.join(2.0)
            self.assertFalse(worker.is_alive(), "report write blocked on FIFO")
            self.assertIsInstance(outcome.get("error"), OSError)
            self.assertTrue(report_path.exists())
            self.assertTrue(stat.S_ISFIFO(os.lstat(report_path).st_mode))
            self.assertFalse(
                any(path.name.startswith(f".{report_path.name}.") for path in self.work.iterdir())
            )
        finally:
            os.close(parent_fd)
            if report_path.exists():
                report_path.unlink()

    def test_existing_report_preserves_mode_and_database_survives_replace_race(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_report_race_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        report_path = self.work / "existing-mode-report.md"
        report_path.write_text("old report\n", encoding="utf-8")
        os.chmod(report_path, 0o600)
        updated = self.run_cli(
            self.base, self.base, self.base, self.base, "--report", str(report_path)
        )
        self.assertEqual(updated.returncode, 0, updated.stdout + updated.stderr)
        self.assertEqual(stat.S_IMODE(os.stat(report_path).st_mode), 0o600)
        self.assertIn("# EQ catalog database audit", report_path.read_text(encoding="utf-8"))

        input_db = self.copy_db(self.base, "replace-race-input.db")
        before = self.state(input_db)
        race_report = self.work / "replace-race-report.md"
        race_report.write_text("old race report\n", encoding="utf-8")
        original_replace = os.replace
        moved = {"count": 0}

        def attack_replace(src, dst, **kwargs):
            moved["count"] += 1
            os.rename(input_db, race_report)
            return original_replace(src, dst, **kwargs)

        with mock.patch.object(module.os, "replace", side_effect=attack_replace):
            status = module.main(
                [
                    "--diff-base", str(input_db),
                    "--head", str(input_db),
                    "--gate-base", str(input_db),
                    "--gate-merged", str(input_db),
                    "--report", str(race_report),
                ]
            )
        self.assertEqual(status, 0)
        self.assertEqual(moved["count"], 0)
        self.assertEqual(self.state(input_db), before)
        self.assertTrue(input_db.read_bytes().startswith(b"SQLite format 3\x00"))
        self.assertIn("# EQ catalog database audit", race_report.read_text(encoding="utf-8"))

    def test_existing_report_preserved_when_ftruncate_fails_persistently(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_report_truncate_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        report_path = self.work / "truncate-report.md"
        old_bytes = b"previous report with a long enough payload\n"
        report_path.write_bytes(old_bytes)
        before_stat = os.stat(report_path)

        with mock.patch.object(
            module.os,
            "ftruncate",
            side_effect=OSError(errno.EIO, "persistent simulated ftruncate failure"),
        ):
            with contextlib.redirect_stderr(io.StringIO()) as stderr:
                status = module.main(
                    [
                        "--diff-base", str(self.base),
                        "--head", str(self.base),
                        "--gate-base", str(self.base),
                        "--gate-merged", str(self.base),
                        "--report", str(report_path),
                    ]
                )
        self.assertEqual(status, 2)
        self.assertIn("cannot write report", stderr.getvalue())
        self.assertEqual(report_path.read_bytes(), old_bytes)
        after_stat = os.stat(report_path)
        self.assertEqual(
            (after_stat.st_dev, after_stat.st_ino),
            (before_stat.st_dev, before_stat.st_ino),
        )

        report_path.write_bytes(old_bytes)
        parent_fd, name, identity = module._open_report_target(
            str(report_path), [str(self.base)]
        )
        try:
            with mock.patch.object(
                module.os,
                "ftruncate",
                side_effect=OSError(errno.EIO, "simulated ftruncate failure"),
            ), mock.patch.object(
                module,
                "_restore_report_content",
                side_effect=OSError(errno.EIO, "simulated restoration failure"),
            ):
                with self.assertRaises(OSError) as ctx:
                    module._write_report(parent_fd, name, "SHORT\n", identity)
            self.assertIn("report update failed", str(ctx.exception))
            self.assertIn("restoration failed", str(ctx.exception))
            self.assertIn("simulated restoration failure", str(ctx.exception))
        finally:
            os.close(parent_fd)

    def test_existing_report_races_do_not_delete_moved_database_or_lose_old_content(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_report_race2_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        input_db = self.copy_db(self.base, "existing-move-input.db")
        before = input_db.read_bytes()
        report_path = self.work / "existing-move-report.md"
        report_path.write_text("old report\n", encoding="utf-8")
        parent_fd, name, identity = module._open_report_target(
            str(report_path), [str(input_db)]
        )
        original_write = os.write
        moved = {"done": False}

        def move_db_before_write(descriptor, data):
            if not moved["done"]:
                os.replace(input_db, report_path)
                moved["done"] = True
            return original_write(descriptor, data)

        try:
            with mock.patch.object(module.os, "write", side_effect=move_db_before_write):
                with self.assertRaises(OSError):
                    module._write_report(parent_fd, name, "# report\n", identity)
        finally:
            os.close(parent_fd)
        self.assertTrue(moved["done"])
        self.assertTrue(report_path.is_file())
        self.assertEqual(report_path.read_bytes(), before)
        self.assertFalse(
            any(
                path.name.startswith(".catalog-audit-staging-")
                for path in self.work.iterdir()
            )
        )

        old_db = self.copy_db(self.base, "existing-content-input.db")
        old_db_state = self.state(old_db)
        report_path = self.work / "existing-content-report.md"
        report_path.write_text("previous report\n", encoding="utf-8")
        parent_fd, name, identity = module._open_report_target(
            str(report_path), [str(old_db)]
        )
        original_write = os.write
        calls = {"count": 0}

        def fail_partial_write(descriptor, data):
            calls["count"] += 1
            if calls["count"] == 1:
                return original_write(descriptor, bytes(data[:3]))
            raise OSError(errno.EIO, "persistent simulated write failure")

        try:
            with mock.patch.object(module.os, "write", side_effect=fail_partial_write):
                with self.assertRaises(OSError):
                    module._write_report(parent_fd, name, "NEW TEXT report\n", identity)
        finally:
            os.close(parent_fd)
        self.assertGreaterEqual(calls["count"], 2)
        self.assertEqual(report_path.read_text(encoding="utf-8"), "previous report\n")
        self.assertEqual(self.state(old_db), old_db_state)

    def test_new_report_publishes_exclusively_without_deleting_moved_database(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_report_race_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        input_db = self.copy_db(self.base, "move-to-report-input.db")
        before = input_db.read_bytes()
        report_path = self.work / "move-to-report.md"
        parent_fd, name, identity = module._open_report_target(
            str(report_path), [str(input_db)]
        )
        original_write = os.write
        moved = {"done": False}

        def move_db_before_write(descriptor, data):
            if not moved["done"]:
                os.replace(input_db, report_path)
                moved["done"] = True
            return original_write(descriptor, data)

        try:
            with mock.patch.object(module.os, "write", side_effect=move_db_before_write):
                with self.assertRaises(OSError):
                    module._write_report(parent_fd, name, "# report\n", identity)
        finally:
            os.close(parent_fd)
        self.assertTrue(moved["done"])
        self.assertTrue(report_path.is_file())
        self.assertEqual(report_path.read_bytes(), before)
        self.assertFalse(
            any(path.name.startswith(".catalog-audit-staging-") for path in self.work.iterdir())
        )

    def test_new_report_symlink_appearing_after_validation_is_rejected(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_report_symlink_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        input_db = self.copy_db(self.base, "appearing-symlink-input.db")
        before = self.state(input_db)
        report_path = self.work / "appearing-symlink-report.md"
        parent_fd, name, identity = module._open_report_target(
            str(report_path), [str(input_db)]
        )
        report_path.symlink_to(input_db)
        try:
            with self.assertRaises(FileExistsError):
                module._write_report(parent_fd, name, "# report\n", identity)
        finally:
            os.close(parent_fd)
        self.assertTrue(report_path.is_symlink())
        self.assertEqual(self.state(input_db), before)
        self.assertTrue(input_db.read_bytes().startswith(b"SQLite format 3\x00"))

    def test_new_report_hardlinked_during_write_is_rejected(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_report_nlink_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        input_db = self.copy_db(self.base, "nlink-input.db")
        before = self.state(input_db)
        report_path = self.work / "nlink-report.md"
        extra_link = self.work / "nlink-extra.md"
        parent_fd, name, identity = module._open_report_target(
            str(report_path), [str(input_db)]
        )
        original_write = os.write
        linked = {"done": False}

        def link_during_write(descriptor, data):
            if not linked["done"]:
                os.link(report_path, extra_link)
                linked["done"] = True
            return original_write(descriptor, data)

        try:
            with mock.patch.object(module.os, "write", side_effect=link_during_write):
                with self.assertRaises(OSError):
                    module._write_report(parent_fd, name, "# report\n", identity)
        finally:
            os.close(parent_fd)
        self.assertTrue(linked["done"])
        self.assertEqual(os.stat(report_path).st_nlink, 2)
        self.assertTrue(os.path.samefile(report_path, extra_link))
        self.assertEqual(self.state(input_db), before)
        self.assertTrue(input_db.read_bytes().startswith(b"SQLite format 3\x00"))

    def test_input_symlink_retarget_during_fts_check_fails_all_modes(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_fts_retarget_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        valid = self.copy_db(self.base, "fts-retarget-valid.db")
        bad = self.copy_db(self.base, "fts-retarget-bad.db")
        self.mutate(bad, "UPDATE metadata SET value='BAD' WHERE key='source'")
        input_link = self.work / "fts-retarget-link.db"
        input_link.symlink_to(valid)
        original_check = module._check_fts
        swapped = {"done": False}

        def retarget_during_fts(conn, log):
            result = original_check(conn, log)
            if not swapped["done"]:
                input_link.unlink()
                input_link.symlink_to(bad)
                swapped["done"] = True
            return result

        with mock.patch.object(module, "_check_fts", side_effect=retarget_during_fts):
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(
                io.StringIO()
            ) as stderr:
                status = module.main(
                    [
                        "--diff-base", str(input_link),
                        "--head", str(input_link),
                        "--gate-base", str(input_link),
                        "--gate-merged", str(input_link),
                        "--check",
                    ]
                )
        self.assertEqual(status, 1)
        self.assertTrue(swapped["done"])
        self.assertIn("changed after audit", stderr.getvalue())

    def test_audited_databases_rechecked_before_any_pass(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_state_recheck_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        for attack in ("modify", "wal", "hardlink"):
            with self.subTest(attack=attack):
                first = self.copy_db(self.base, f"state-first-{attack}.db")
                second = self.copy_db(self.base, f"state-second-{attack}.db")
                calls = {"count": 0}
                original_check = module._check_fts

                def attack_during_second_check(conn, log, attack=attack, first=first, calls=calls):
                    result = original_check(conn, log)
                    calls["count"] += 1
                    if calls["count"] == 2:
                        if attack == "modify":
                            db = sqlite3.connect(first)
                            try:
                                db.execute(
                                    "UPDATE metadata SET value='BAD' WHERE key='source'"
                                )
                                db.commit()
                            finally:
                                db.close()
                        elif attack == "wal":
                            Path(str(first) + "-wal").write_bytes(b"W" * 64)
                        else:
                            os.link(first, self.work / f"state-extra-{attack}.db")
                    return result

                with mock.patch.object(
                    module, "_check_fts", side_effect=attack_during_second_check
                ):
                    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(
                        io.StringIO()
                    ) as stderr:
                        status = module.main(
                            [
                                "--diff-base", str(first),
                                "--head", str(second),
                                "--gate-base", str(first),
                                "--gate-merged", str(second),
                                "--check",
                            ]
                        )
                self.assertEqual(calls["count"], 2)
                self.assertNotEqual(status, 0)
                self.assertIn("after audit", stderr.getvalue())

    def test_fifo_database_input_fails_without_blocking(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_fifo_input_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        fifo = self.work / "input-fifo.db"
        os.mkfifo(fifo)
        outcome = {}

        def run_audit():
            try:
                outcome["result"] = module.audit_database(str(fifo))
            except BaseException as exc:
                outcome["error"] = exc

        worker = threading.Thread(target=run_audit, daemon=True)
        worker.start()
        worker.join(2.0)
        self.assertFalse(worker.is_alive(), "audit_database blocked on FIFO input")
        self.assertNotIn("error", outcome)
        result = outcome["result"]
        self.assertIsNone(result.snapshot)
        self.assertTrue(result.log)

    def test_audit_reads_pinned_fd_when_path_is_swapped_during_connect(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_fd_pin_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        bad = self.copy_db(self.base, "pinned-bad.db")
        self.mutate(bad, "UPDATE metadata SET value='BAD' WHERE key='source'")
        good = self.copy_db(self.base, "pinned-good.db")
        original_connect = module.sqlite3.connect
        swapped = {"done": False}

        def swap_paths_during_connect(*args, **kwargs):
            if not swapped["done"] and args and "file:" in str(args[0]):
                swapped["done"] = True
                bad_backup = self.work / "pinned-bad-backup.db"
                os.replace(bad, bad_backup)
                os.replace(good, bad)
                try:
                    return original_connect(*args, **kwargs)
                finally:
                    os.replace(bad, good)
                    os.replace(bad_backup, bad)
            return original_connect(*args, **kwargs)

        with mock.patch.object(
            module.sqlite3, "connect", side_effect=swap_paths_during_connect
        ):
            result = module.audit_database(str(bad))
        self.assertTrue(swapped["done"])
        self.assertIsNone(result.snapshot)
        self.assertTrue(result.log)
        self.assertEqual(result.read_identity, (os.stat(bad).st_dev, os.stat(bad).st_ino))

    def test_failed_audit_read_identity_protects_report_after_symlink_restore(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_failed_identity_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        real_input = self.copy_db(self.base, "failed-identity-real.db")
        input_link = self.work / "failed-identity-link.db"
        input_link.symlink_to(real_input)
        report_path = self.work / "failed-identity-report.db"
        self.mutate(report_path, "SELECT 1") if report_path.exists() else None
        shutil.copyfile(self.base, report_path)
        db = sqlite3.connect(report_path)
        try:
            db.execute("UPDATE metadata SET value='BAD' WHERE key='source'")
            db.commit()
        finally:
            db.close()
        report_bytes = report_path.read_bytes()
        original_audit = module.audit_database
        swapped = {"done": False}

        def retarget_only_during_audit(path, limit=200):
            if not swapped["done"]:
                swapped["done"] = True
                input_link.unlink()
                input_link.symlink_to(report_path)
                try:
                    return original_audit(path, limit)
                finally:
                    input_link.unlink()
                    input_link.symlink_to(real_input)
            return original_audit(path, limit)

        with mock.patch.object(module, "audit_database", side_effect=retarget_only_during_audit):
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(
                io.StringIO()
            ) as stderr:
                status = module.main(
                    [
                        "--diff-base", str(input_link),
                        "--head", str(input_link),
                        "--gate-base", str(input_link),
                        "--gate-merged", str(input_link),
                        "--report", str(report_path),
                    ]
                )
        self.assertEqual(status, 1)
        self.assertTrue(swapped["done"])
        self.assertIn("changed after audit", stderr.getvalue())
        self.assertEqual(report_path.read_bytes(), report_bytes)

    def test_report_protection_revalidated_before_publication_against_retargeted_input(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_report_retarget_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        real_input = self.copy_db(self.base, "retarget-real-input.db")
        input_link = self.work / "retarget-input-link.db"
        input_link.symlink_to(real_input)
        report_path = self.work / "retarget-existing-report.db"
        shutil.copyfile(self.base, report_path)
        report_bytes = report_path.read_bytes()
        real_input_state = self.state(real_input)
        original_audit = module.audit_database
        attacked = {"done": False}

        def retarget_at_audit(path, limit=200):
            if not attacked["done"]:
                input_link.unlink()
                input_link.symlink_to(report_path)
                attacked["done"] = True
            return original_audit(path, limit)

        with mock.patch.object(module, "audit_database", side_effect=retarget_at_audit):
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(
                io.StringIO()
            ) as stderr:
                status = module.main(
                    [
                        "--diff-base", str(input_link),
                        "--head", str(input_link),
                        "--gate-base", str(input_link),
                        "--gate-merged", str(input_link),
                        "--report", str(report_path),
                    ]
                )
        self.assertEqual(status, 2)
        self.assertTrue(attacked["done"])
        self.assertIn("must not point to an input database", stderr.getvalue())
        self.assertEqual(report_path.read_bytes(), report_bytes)
        self.assertTrue(report_path.read_bytes().startswith(b"SQLite format 3\x00"))
        self.assertEqual(self.state(real_input), real_input_state)

    def test_wal_created_before_connect_is_detected_after_reading(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_wal_race_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        db = self.copy_db(self.base, "wal-before-connect.db")
        holders: List[sqlite3.Connection] = []
        original_connect = sqlite3.connect
        injected = {"done": False}

        def connect_with_wal(*args, **kwargs):
            if not injected["done"]:
                writer = original_connect(str(db))
                writer.execute("PRAGMA journal_mode=WAL")
                writer.execute("UPDATE metadata SET value='BAD' WHERE key='source'")
                writer.commit()
                holders.append(writer)
                injected["done"] = True
            return original_connect(*args, **kwargs)

        try:
            with mock.patch.object(module.sqlite3, "connect", side_effect=connect_with_wal):
                with contextlib.redirect_stdout(io.StringIO()) as stdout:
                    with contextlib.redirect_stderr(io.StringIO()):
                        status = module.main(
                            [
                                "--diff-base", str(db),
                                "--head", str(db),
                                "--gate-base", str(db),
                                "--gate-merged", str(db),
                                "--check",
                            ]
                        )
            self.assertTrue(injected["done"])
            self.assertEqual(status, 1)
            self.assertIn("active SQLite -wal sidecar", stdout.getvalue())
        finally:
            for writer in holders:
                writer.close()

    def test_report_parent_directory_binding_is_checked_before_and_after_write(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_parent_binding_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        input_db = self.copy_db(self.base, "parent-binding-input.db")
        before = self.state(input_db)

        out_dir = self.work / "report-parent-before"
        out_dir.mkdir()
        moved_dir = self.work / "report-parent-before-moved"
        original_audit = module.audit_database
        moved = {"done": False}

        def move_after_audit(path, limit=200):
            result = original_audit(path, limit)
            if not moved["done"]:
                out_dir.rename(moved_dir)
                out_dir.mkdir()
                moved["done"] = True
            return result

        with mock.patch.object(module, "audit_database", side_effect=move_after_audit):
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(
                io.StringIO()
            ) as stderr:
                status = module.main(
                    [
                        "--diff-base", str(input_db),
                        "--head", str(input_db),
                        "--gate-base", str(input_db),
                        "--gate-merged", str(input_db),
                        "--report", str(out_dir / "report.md"),
                    ]
                )
        self.assertEqual(status, 2)
        self.assertTrue(moved["done"])
        self.assertIn("report parent directory changed", stderr.getvalue())
        self.assertFalse((out_dir / "report.md").exists())
        self.assertFalse((moved_dir / "report.md").exists())
        self.assertEqual(self.state(input_db), before)

        out_dir = self.work / "report-parent-after"
        out_dir.mkdir()
        moved_dir = self.work / "report-parent-after-moved"
        original_write = module._write_report
        moved_after = {"done": False}

        def write_then_move(*args, **kwargs):
            result = original_write(*args, **kwargs)
            if not moved_after["done"]:
                out_dir.rename(moved_dir)
                out_dir.mkdir()
                moved_after["done"] = True
            return result

        with mock.patch.object(module, "_write_report", side_effect=write_then_move):
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(
                io.StringIO()
            ) as stderr:
                status = module.main(
                    [
                        "--diff-base", str(input_db),
                        "--head", str(input_db),
                        "--gate-base", str(input_db),
                        "--gate-merged", str(input_db),
                        "--report", str(out_dir / "report.md"),
                    ]
                )
        self.assertEqual(status, 2)
        self.assertTrue(moved_after["done"])
        self.assertIn("report parent directory changed", stderr.getvalue())
        self.assertFalse((out_dir / "report.md").exists())
        self.assertTrue((moved_dir / "report.md").is_file())
        self.assertEqual(self.state(input_db), before)

    def test_sqlite_missing_system_sequence_table_rejected(self):
        head = self.copy_db(self.base, "missing-sqlite-sequence.db")
        original_ddl = {}
        db = sqlite3.connect(head)
        try:
            db.execute("PRAGMA writable_schema=ON")
            for name in ("headphones", "presets", "parametric_bands"):
                sql = db.execute(
                    "SELECT sql FROM sqlite_master WHERE type='table' AND name=?", (name,)
                ).fetchone()[0]
                self.assertIn("AUTOINCREMENT", sql)
                original_ddl[name] = sql
                db.execute(
                    "UPDATE sqlite_master SET sql=? WHERE name=?",
                    (sql.replace("AUTOINCREMENT", ""), name),
                )
            db.execute("DELETE FROM sqlite_master WHERE name='sqlite_sequence'")
            db.execute("PRAGMA schema_version=999")
            db.commit()
        finally:
            db.close()
        db = sqlite3.connect(head)
        try:
            db.execute("VACUUM")
        finally:
            db.close()
        db = sqlite3.connect(head)
        try:
            db.execute("PRAGMA writable_schema=ON")
            for name, sql in original_ddl.items():
                db.execute(
                    "UPDATE sqlite_master SET sql=? WHERE name=?", (sql, name)
                )
            db.execute("PRAGMA schema_version=1000")
            db.commit()
        finally:
            db.close()
        db = sqlite3.connect(head)
        try:
            self.assertEqual(
                db.execute(
                    "SELECT count(*) FROM sqlite_master WHERE name='sqlite_sequence'"
                ).fetchone()[0],
                0,
            )
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchone()[0], "ok")
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing system table sqlite_sequence", result.stdout)

    def test_sqlite_system_table_schema_regressions_rejected(self):
        head = self.copy_db(self.base, "system-schema-regression.db")
        db = sqlite3.connect(head)
        try:
            db.execute("PRAGMA writable_schema=ON")
            sql = db.execute(
                "SELECT sql FROM sqlite_master WHERE name='sqlite_sequence'"
            ).fetchone()[0]
            self.assertTrue(str(sql).rstrip().endswith(")"))
            tampered = str(sql).rstrip()[:-1] + ",unexpected TEXT)"
            db.execute(
                "UPDATE sqlite_master SET sql=? WHERE name='sqlite_sequence'",
                (tampered,),
            )
            db.execute("PRAGMA schema_version=999")
            db.commit()
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sqlite_sequence", result.stdout)
        self.assertIn("system table", result.stdout)

    def test_report_protection_missing_required_input_fails_closed(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_report_enoent_input_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        original_stat = os.stat
        protected_path = str(self.base)
        before = self.state(self.base)
        alias = self.base.with_name(self.base.name.upper())
        try:
            alias_exists = alias != self.base and alias.exists() and os.path.samefile(alias, self.base)
        except OSError:
            alias_exists = False
        report_path = alias if alias_exists else self.work / "enoent-input-report.md"
        calls = {"count": 0}

        def transient_enoent(path, *args, **kwargs):
            if not kwargs.get("dir_fd") and os.fspath(path) == protected_path and calls["count"] == 0:
                calls["count"] += 1
                raise FileNotFoundError(errno.ENOENT, "simulated missing input", path)
            return original_stat(path, *args, **kwargs)

        with mock.patch.object(module.os, "stat", side_effect=transient_enoent):
            with contextlib.redirect_stderr(io.StringIO()) as stderr:
                with self.assertRaises(SystemExit) as ctx:
                    module.main(
                        [
                            "--diff-base", str(self.base),
                            "--head", str(self.base),
                            "--gate-base", str(self.base),
                            "--gate-merged", str(self.base),
                            "--report", str(report_path),
                        ]
                    )
        self.assertEqual(calls["count"], 1)
        self.assertEqual(ctx.exception.code, 2)
        self.assertIn("required input database", stderr.getvalue())
        self.assertEqual(self.state(self.base), before)
        self.assertTrue(self.base.read_bytes().startswith(b"SQLite format 3\x00"))
        if alias_exists:
            self.assertTrue(os.path.samefile(alias, self.base))
        else:
            self.assertFalse(report_path.exists())

    def test_report_new_target_does_not_overwrite_target_appearing_after_enoent(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_report_enoent_target_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        original_stat = os.stat
        input_db = self.copy_db(self.base, "entry-race-input.db")
        input_before = self.state(input_db)
        alias = input_db.with_name(input_db.name.upper())
        try:
            alias_exists = alias != input_db and alias.exists() and os.path.samefile(alias, input_db)
        except OSError:
            alias_exists = False
        if alias_exists:
            target = alias
        else:
            target = self.work / "existing-report.md"
            target.write_text("existing report\n", encoding="utf-8")
        report_name = target.name
        target_stat_before = original_stat(target)
        calls = {"count": 0}

        def transient_enoent(path, *args, **kwargs):
            if (
                kwargs.get("dir_fd") is not None
                and os.fspath(path) == report_name
                and calls["count"] == 0
            ):
                calls["count"] += 1
                raise FileNotFoundError(errno.ENOENT, "simulated missing report", path)
            return original_stat(path, *args, **kwargs)

        with mock.patch.object(module.os, "stat", side_effect=transient_enoent):
            with contextlib.redirect_stderr(io.StringIO()) as stderr:
                status = module.main(
                    [
                        "--diff-base", str(input_db),
                        "--head", str(input_db),
                        "--gate-base", str(input_db),
                        "--gate-merged", str(input_db),
                        "--report", str(target),
                    ]
                )
        self.assertEqual(calls["count"], 1)
        self.assertEqual(status, 2)
        self.assertIn("cannot write report", stderr.getvalue())
        self.assertEqual(self.state(input_db), input_before)
        self.assertTrue(input_db.read_bytes().startswith(b"SQLite format 3\x00"))
        target_stat_after = original_stat(target)
        self.assertEqual(
            (target_stat_after.st_dev, target_stat_after.st_ino),
            (target_stat_before.st_dev, target_stat_before.st_ino),
        )
        if alias_exists:
            self.assertTrue(os.path.samefile(target, input_db))
        else:
            self.assertEqual(target.read_text(encoding="utf-8"), "existing report\n")

    def test_write_report_refuses_appearing_targets_and_uses_pinned_dir(self):
        spec = importlib.util.spec_from_file_location("catalog_audit_under_test", SCRIPT)
        self.assertIsNotNone(spec)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)

        protected = self.copy_db(self.base, "race-protected.db")
        before = self.state(protected)
        report_path = self.work / "race-summary.md"
        fd, name, identity = module._open_report_target(str(report_path), [str(protected)])
        try:
            os.link(protected, report_path)
            with self.assertRaises(FileExistsError):
                module._write_report(fd, name, "# report\n", identity)
        finally:
            os.close(fd)
        self.assertEqual(self.state(protected), before)
        self.assertTrue(protected.read_bytes().startswith(b"SQLite format 3\x00"))
        self.assertTrue(os.path.samefile(report_path, protected))
        self.assertFalse(
            any(path.name.startswith(f".{name}.") for path in self.work.iterdir())
        )

        input_dir = self.work / "input-dir"
        input_dir.mkdir()
        input_db = input_dir / "base.db"
        shutil.copyfile(self.base, input_db)
        input_before = self.state(input_db)
        output_dir = self.work / "output-dir"
        output_dir.mkdir()
        target = output_dir / "base.db"
        fd, name, identity = module._open_report_target(str(target), [str(input_db)])
        moved_dir = self.work / "moved-output-dir"
        try:
            output_dir.rename(moved_dir)
            output_dir.symlink_to(input_dir, target_is_directory=True)
            module._write_report(fd, name, "# report\n", identity)
        finally:
            os.close(fd)
        self.assertEqual(self.state(input_db), input_before)
        self.assertTrue(input_db.read_bytes().startswith(b"SQLite format 3\x00"))
        self.assertEqual((moved_dir / "base.db").read_text(), "# report\n")
        self.assertTrue(target.read_bytes().startswith(b"SQLite format 3\x00"))

    def test_check_has_no_wal_or_temp_side_effects(self):
        wal_db = self.copy_db(self.base, "wal-mode.db")
        db = sqlite3.connect(wal_db)
        try:
            db.execute("PRAGMA journal_mode=WAL")
            db.commit()
        finally:
            db.close()
        self.assertFalse(Path(str(wal_db) + "-wal").exists())
        self.assertFalse(Path(str(wal_db) + "-shm").exists())
        temp_dir = self.work / "tmp-empty"
        temp_dir.mkdir()
        before_hash = self.state(wal_db)
        before_files = sorted(p.name for p in self.work.iterdir())
        result = self.run_cli(
            wal_db, wal_db, wal_db, wal_db, check=True, env={"TMPDIR": str(temp_dir)}
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.state(wal_db), before_hash)
        self.assertEqual(sorted(p.name for p in self.work.iterdir()), before_files)
        self.assertEqual(list(temp_dir.iterdir()), [])

    def test_cyclic_wal_symlink_and_uninspectable_sidecars_fail_closed(self):
        loop_db = self.copy_db(self.base, "loop-wal.db")
        wal_path = Path(str(loop_db) + "-wal")
        os.symlink(str(wal_path), str(wal_path))
        before = self.state(loop_db)
        result = self.run_cli(loop_db, loop_db, loop_db, loop_db, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sidecar", result.stdout)
        self.assertIn("symlink", result.stdout)
        self.assertEqual(self.state(loop_db), before)

        real_sidecar = self.work / "sidecar-target.wal"
        real_sidecar.write_bytes(b"W" * 64)
        linked_db = self.copy_db(self.base, "linked-wal.db")
        os.symlink(real_sidecar, Path(str(linked_db) + "-wal"))
        before = self.state(linked_db)
        linked_result = self.run_cli(linked_db, linked_db, linked_db, linked_db, check=True)
        self.assertNotEqual(linked_result.returncode, 0)
        self.assertIn("sidecar", linked_result.stdout)
        self.assertEqual(self.state(linked_db), before)
        self.assertEqual(real_sidecar.read_bytes(), b"W" * 64)

    def test_active_wal_sidecar_fails_closed_without_writes(self):
        wal_db = self.copy_db(self.base, "active-wal.db")
        writer = sqlite3.connect(wal_db)
        try:
            writer.execute("PRAGMA journal_mode=WAL")
            writer.execute("CREATE TABLE audit_writer(value TEXT)")
            writer.execute("INSERT INTO audit_writer VALUES ('pending')")
            writer.commit()
            self.assertTrue(Path(str(wal_db) + "-wal").is_file())
            before_files = sorted(p.name for p in self.work.iterdir())
            before_hashes = {
                name: self.state(self.work / name)
                for name in before_files
                if (self.work / name).is_file()
            }
            result = self.run_cli(self.base, wal_db, self.base, wal_db, check=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("sidecar", result.stdout)
            self.assertEqual(sorted(p.name for p in self.work.iterdir()), before_files)
            for name, value in before_hashes.items():
                self.assertEqual(self.state(self.work / name), value)

            symlink = self.work / "active-wal-link.db"
            symlink.symlink_to(wal_db)
            linked = self.run_cli(self.base, symlink, self.base, symlink, check=True)
            self.assertNotEqual(linked.returncode, 0)
            self.assertIn("sidecar", linked.stdout)
            alias = self.work / "active-wal-hardlink.db"
            os.link(wal_db, alias)
            self.assertEqual(sorted(p.name for p in self.work.iterdir()), sorted([*before_files, symlink.name, alias.name]))
            aliased = self.run_cli(self.base, alias, self.base, alias, check=True)
            self.assertNotEqual(aliased.returncode, 0)
            self.assertNotIn("PASS: all databases satisfy", aliased.stdout)
            self.assertFalse(Path(str(alias) + "-wal").exists())
            report_target = Path(str(wal_db) + "-wal")
            before_wal = self.state(report_target)
            report_attempt = self.run_cli(
                self.base, wal_db, self.base, wal_db, "--report", str(report_target)
            )
            self.assertNotEqual(report_attempt.returncode, 0)
            self.assertEqual(self.state(report_target), before_wal)

            summary_link = self.work / "summary.md"
            summary_link.symlink_to(report_target)
            marker_before = self.state(report_target)
            aliased_report = self.run_cli(
                self.base, alias, self.base, alias, "--report", str(summary_link)
            )
            self.assertEqual(aliased_report.returncode, 2, aliased_report.stdout + aliased_report.stderr)
            self.assertEqual(self.state(report_target), marker_before)
        finally:
            writer.close()

    def test_single_character_fts_tokens_still_verify_search(self):
        head = self.copy_db(self.base, "single-char-fts.db")
        db = sqlite3.connect(head)
        try:
            for headphone_id, source in ((1, "D"), (2, "E"), (3, "F")):
                db.execute(
                    "UPDATE headphones SET brand='A', model='B', type='C', source=? WHERE id=?",
                    (source, headphone_id),
                )
            db.execute("INSERT INTO headphones_fts(headphones_fts) VALUES('rebuild')")
            db.commit()
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_nul_in_shadow_blob_cast_and_sqlite_sequence_rejected(self):
        head = self.copy_db(self.base, "nul-shadow-data.db")
        db = sqlite3.connect(head)
        try:
            row = db.execute("SELECT id FROM headphones_fts_data ORDER BY id LIMIT 1").fetchone()
            self.assertIsNotNone(row)
            db.execute(
                "UPDATE headphones_fts_data SET block=? WHERE id=?",
                ("A\x00B", row[0]),
            )
            db.commit()
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("headphones_fts_data.block", result.stdout)
        self.assertIn("contains NUL", result.stdout)

        head = self.copy_db(self.base, "nul-sqlite-sequence.db")
        db = sqlite3.connect(head)
        try:
            db.execute("UPDATE sqlite_sequence SET name=?", ("bad\x00name",))
            db.commit()
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sqlite_sequence.name", result.stdout)
        self.assertIn("contains NUL", result.stdout)

    def test_valid_utf16le_database_passes(self):
        utf16_db = self.work / "utf16le.db"
        self._create_valid_db(utf16_db, encoding="UTF-16le")
        db = sqlite3.connect(utf16_db)
        try:
            encoding = db.execute("PRAGMA encoding").fetchone()[0]
            self.assertEqual(encoding, "UTF-16le")
        finally:
            db.close()
        result = self.run_cli(utf16_db, utf16_db, utf16_db, utf16_db, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_combining_mark_fts_tokens_rebuild_passes(self):
        head = self.copy_db(self.base, "combining-fts.db")
        self.mutate(head, "UPDATE headphones SET brand=? WHERE id IN (1, 2, 3)", ("A\u0301B",))
        self.rebuild_fts(head)
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        db = sqlite3.connect(head)
        try:
            count = db.execute(
                "SELECT count(*) FROM headphones_fts WHERE headphones_fts MATCH ?",
                ('"AB"',),
            ).fetchone()[0]
            self.assertGreater(count, 0)
        finally:
            db.close()

    def test_fts_shadow_column_default_is_rejected(self):
        head = self.copy_db(self.base, "shadow-default.db")
        db = sqlite3.connect(head)
        try:
            db.execute("PRAGMA writable_schema=ON")
            sql = db.execute(
                "SELECT sql FROM sqlite_master WHERE name='headphones_fts_config'"
            ).fetchone()[0]
            self.assertIn("v)", sql)
            db.execute(
                "UPDATE sqlite_master SET sql=? WHERE name='headphones_fts_config'",
                (sql.replace("v)", "v DEFAULT 123)"),),
            )
            db.execute("PRAGMA schema_version=999")
            db.commit()
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("headphones_fts_config", result.stdout)

    def test_fts_shadow_foreign_key_is_rejected(self):
        head = self.copy_db(self.base, "shadow-fk.db")
        db = sqlite3.connect(head)
        try:
            db.execute("PRAGMA writable_schema=ON")
            sql = db.execute(
                "SELECT sql FROM sqlite_master WHERE name='headphones_fts_config'"
            ).fetchone()[0]
            self.assertIn("k PRIMARY KEY", sql)
            db.execute(
                "UPDATE sqlite_master SET sql=? WHERE name='headphones_fts_config'",
                (sql.replace("k PRIMARY KEY", "k PRIMARY KEY REFERENCES metadata(key)"),),
            )
            db.execute("PRAGMA schema_version=999")
            db.commit()
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("headphones_fts_config", result.stdout)

    def test_fts_shadow_collation_and_nbsp_schema_are_rejected(self):
        head = self.copy_db(self.base, "shadow-nocase.db")
        db = sqlite3.connect(head)
        try:
            db.execute("PRAGMA writable_schema=ON")
            sql = db.execute(
                "SELECT sql FROM sqlite_master WHERE name='headphones_fts_config'"
            ).fetchone()[0]
            db.execute(
                "UPDATE sqlite_master SET sql=? WHERE name='headphones_fts_config'",
                (sql.replace("k PRIMARY KEY", "k PRIMARY KEY COLLATE NOCASE"),),
            )
            db.execute("PRAGMA schema_version=999")
            db.commit()
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("headphones_fts_config", result.stdout)

        head = self.copy_db(self.base, "nbsp-schema.db")
        db = sqlite3.connect(head)
        try:
            db.execute("PRAGMA writable_schema=ON")
            sql = db.execute("SELECT sql FROM sqlite_master WHERE name='presets'").fetchone()[0]
            self.assertIn("author TEXT NOT NULL", sql)
            db.execute(
                "UPDATE sqlite_master SET sql=? WHERE name='presets'",
                (sql.replace("author TEXT NOT NULL", "author\u00a0TEXT\u00a0NOT\u00a0NULL"),),
            )
            db.execute("PRAGMA schema_version=999")
            db.commit()
        finally:
            db.close()
        result = self.run_cli(self.base, head, self.base, head, check=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("schema: table presets", result.stdout)

    def test_report_purity_and_argument_errors(self):
        paths = [self.base] + [self.copy_db(self.base, f"purity-{i}.db") for i in range(3)]
        before = [self.state(path) for path in paths]
        result = self.run_cli(paths[0], paths[1], paths[2], paths[3], "--report", str(self.work / "report.md"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.work / "report.md").is_file())
        self.assertEqual([self.state(path) for path in paths], before)
        error = self.run_cli(self.base, self.base, self.base, self.base, "--check", "--report", str(self.work / "nope.md"))
        self.assertNotEqual(error.returncode, 0)
        self.assertFalse((self.work / "nope.md").exists())
        report = self.work / "failed-report.md"
        bad = self.work / "bad.db"
        bad.write_bytes(b"bad")
        failed = self.run_cli(self.base, bad, self.base, bad, "--report", str(report))
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("FAIL", report.read_text())


if __name__ == "__main__":
    unittest.main()
