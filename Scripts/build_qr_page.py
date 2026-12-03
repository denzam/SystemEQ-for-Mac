#!/usr/bin/env python3
"""Deterministically assemble the bundled SystemEQ QR page.

The app target contains only the generated resource. Source modules live under
Web/QRMacPage/. The build is offline and deterministic: no timestamps, no CDN,
no downloads. `--check` verifies the checked-in resource byte for byte.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PAGE_DIR = ROOT / "Web" / "QRMacPage"
OUTPUT = ROOT / "SystemEQ for Mac" / "Resources" / "QRMacPage.html"
BRIDGE = ROOT / "SystemEQ for Mac" / "Audio" / "QRWebKitBridge.swift"

MODULE_RE = re.compile(
    r"^(?P<indent>[ \t]*)import\s*\{(?P<names>[^}]*)\}\s*from\s*[\"'](?P<path>[^\"']+)[\"'];?[ \t]*$",
    re.MULTILINE,
)
EXPORT_DECL_RE = re.compile(
    r"^export\s+(?P<kind>async\s+function|function|class|const|let|var)\s+(?P<name>[A-Za-z_$][\w$]*)",
    re.MULTILINE,
)
EXPORT_LIST_RE = re.compile(r"^export\s*\{(?P<names>[^}]*)\}\s*;?[ \t]*$", re.MULTILINE)
REMAINING_IMPORT_RE = re.compile(r"^import\b", re.MULTILINE)
REMAINING_EXPORT_RE = re.compile(r"^export\b", re.MULTILINE)


class BuildError(RuntimeError):
    pass


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except OSError as error:
        raise BuildError(f"cannot read {path}: {error}") from error


def module_variable(name: str) -> str:
    return "__SYSTEMEQ_" + re.sub(r"[^A-Za-z0-9]", "_", name).upper() + "__"


def transform_module(path: Path, export_names: list[str], dependencies: dict[str, str]) -> tuple[str, list[str]]:
    source = read(path)
    resolved: set[str] = set()

    def replace_import(match: re.Match[str]) -> str:
        source_path = match.group("path")
        target = dependencies.get(source_path)
        if target is None:
            raise BuildError(f"{path}: unsupported import {source_path}")
        names = ", ".join(part.strip() for part in match.group("names").split(",") if part.strip())
        resolved.add(target)
        return f"{match.group('indent')}const {{{names}}} = {target};"

    source = MODULE_RE.sub(replace_import, source)
    if REMAINING_IMPORT_RE.search(source):
        raise BuildError(f"{path}: unresolved import")

    exported: list[str] = []

    def replace_export_decl(match: re.Match[str]) -> str:
        name = match.group("name")
        exported.append(name)
        return f"{match.group('kind')} {name}"

    source = EXPORT_DECL_RE.sub(replace_export_decl, source)

    def collect_export_list(match: re.Match[str]) -> str:
        for part in match.group("names").split(","):
            name = part.strip()
            if not name:
                continue
            alias = name.split(" as ")[-1].strip()
            exported.append(alias)
        return ""

    source = EXPORT_LIST_RE.sub(collect_export_list, source)
    if REMAINING_EXPORT_RE.search(source):
        raise BuildError(f"{path}: unresolved export")

    duplicates = sorted(set(exported) & set(export_names))
    if duplicates:
        raise BuildError(f"{path}: duplicate exports {duplicates}")
    export_names.extend(exported)
    variable = module_variable(path.stem)
    block = (
        f"const {variable} = (function () {{\n"
        f"\"use strict\";\n"
        f"{source.rstrip()}\n"
        f"return {{{', '.join(exported)}}};\n"
        f"}})();\n"
    )
    return block, sorted(resolved)


def transform_modules(module_specs: list[dict]) -> tuple[str, list[str]]:
    blocks: list[str] = []
    all_exports: list[str] = []
    for spec in module_specs:
        path = spec["path"]
        dependencies = {
            key: module_variable(value)
            for key, value in spec.get("dependencies", {}).items()
        }
        block, _ = transform_module(path, all_exports, dependencies)
        blocks.append(block)
    if len(set(all_exports)) != len(all_exports):
        raise BuildError("duplicate export name across modules")
    # Build one destructuring statement per module from its own export list.
    per_module: list[str] = []
    for spec in module_specs:
        path = Path(spec["path"])
        source = read(path)
        names: list[str] = []
        for match in EXPORT_DECL_RE.finditer(source):
            names.append(match.group("name"))
        for match in EXPORT_LIST_RE.finditer(source):
            for part in match.group("names").split(","):
                name = part.strip()
                if name:
                    names.append(name.split(" as ")[-1].strip())
        per_module.append(
            f"const {{{', '.join(sorted(names))}}} = {module_variable(path.stem)};"
        )
    return "\n".join(blocks + per_module), all_exports


def provenance_comment() -> str:
    data = json.loads(read(PAGE_DIR / "provenance.json"))
    sources = data.get("upstream", {})
    parts = [f"{name} {value}" for name, value in sorted(sources.items())]
    return (
        "SystemEQ Stage 4B2A local QR page. "
        "Built offline by Scripts/build_qr_page.py from Web/QRMacPage. "
        "Upstream verified sources: " + "; ".join(parts) + ". "
        "Do not edit this generated file."
    )


def csp_hash(content: str) -> str:
    digest = hashlib.sha256(content.encode("utf-8")).digest()
    return base64.b64encode(digest).decode("ascii")


def build_page() -> str:
    modules = [
        {
            "path": PAGE_DIR / "vendor" / "secure-pairing.mjs",
            "dependencies": {},
        },
        {
            "path": PAGE_DIR / "vendor" / "secure-link.mjs",
            "dependencies": {"../stage2/secure-pairing.mjs": "secure-pairing"},
        },
        {
            "path": PAGE_DIR / "vendor" / "measurement-transfer.mjs",
            "dependencies": {},
        },
    ]
    module_script, _ = transform_modules(modules)
    page_script = read(PAGE_DIR / "page.js")
    script = (
        "(function () {\n"
        "\"use strict\";\n"
        f"{module_script}\n"
        f"{page_script.rstrip()}\n"
        "})();\n"
    )
    style = read(PAGE_DIR / "page.css")
    if "</script" in script.lower():
        raise BuildError("page script contains a closing script tag")
    if "</style" in style.lower():
        raise BuildError("page style contains a closing style tag")
    script_content = "\n" + script.rstrip() + "\n"
    style_content = "\n" + style.rstrip() + "\n"
    template = read(PAGE_DIR / "page.template.html")
    for placeholder in ("{{SCRIPT_HASH}}", "{{STYLE_HASH}}", "{{SCRIPT}}", "{{STYLE}}", "{{PROVENANCE}}"):
        if template.count(placeholder) != 1:
            raise BuildError(f"template placeholder {placeholder} must occur exactly once")
    html = template.replace("{{SCRIPT_HASH}}", csp_hash(script_content))
    html = html.replace("{{STYLE_HASH}}", csp_hash(style_content))
    html = html.replace("{{PROVENANCE}}", provenance_comment())
    html = html.replace("{{SCRIPT}}", script_content)
    html = html.replace("{{STYLE}}", style_content)
    return html


def canonical_relay_origin(value: str) -> str:
    from urllib.parse import urlsplit

    try:
        parts = urlsplit(value)
        port = parts.port
    except ValueError as error:
        raise BuildError(f"invalid relay origin: {error}") from error
    if parts.scheme != "https" or not parts.hostname:
        raise BuildError("relay origin must be https with a host")
    if parts.username or parts.password or parts.query or parts.fragment:
        raise BuildError("relay origin must not contain credentials, query or fragment")
    if parts.path not in ("", "/"):
        raise BuildError("relay origin must not contain a path")
    suffix = f":{port}" if port and port != 443 else ""
    return f"https://{parts.hostname}{suffix}"


def build_phone_fixture(relay_origin: str) -> str:
    fixture_dir = ROOT / "Scripts" / "qr_fixture"
    modules = [
        {
            "path": fixture_dir / "secure-pairing.mjs",
            "dependencies": {},
        },
        {
            "path": fixture_dir / "secure-link.mjs",
            "dependencies": {"../stage2/secure-pairing.mjs": "secure-pairing"},
        },
        {
            "path": fixture_dir / "measurement-transfer.mjs",
            "dependencies": {},
        },
    ]
    module_script, _ = transform_modules(modules)
    phone_script = read(fixture_dir / "phone.js")
    script = (
        "(function () {\n"
        "\"use strict\";\n"
        f"{module_script}\n"
        f"{phone_script.rstrip()}\n"
        "})();\n"
    )
    if "</script" in script.lower():
        raise BuildError("phone fixture script contains a closing script tag")
    content = "\n" + script.rstrip() + "\n"
    template = read(fixture_dir / "phone.template.html")
    for placeholder in ("{{SCRIPT_HASH}}", "{{RELAY_ORIGIN}}", "{{SCRIPT}}"):
        if template.count(placeholder) != 1:
            raise BuildError(f"phone template placeholder {placeholder} must occur exactly once")
    html = template.replace("{{SCRIPT_HASH}}", csp_hash(content))
    html = html.replace("{{RELAY_ORIGIN}}", canonical_relay_origin(relay_origin))
    html = html.replace("{{SCRIPT}}", content)
    return html


def update_bridge_hash(digest: str) -> None:
    source = read(BRIDGE)
    pattern = re.compile(r'(static let expectedResourceSHA256 = ")[^"]*(")')
    replacement, count = pattern.subn(lambda match: match.group(1) + digest + match.group(2), source)
    if count != 1:
        raise BuildError("expectedResourceSHA256 line not found exactly once")
    BRIDGE.write_text(replacement, encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="verify the checked-in resource without writing")
    mode.add_argument("--phone-fixture", type=Path, help="write the fixture-only synthetic phone page")
    parser.add_argument("--update-bridge-hash", action="store_true", help="write the built SHA-256 into QRWebKitBridge.swift")
    parser.add_argument("--output", type=Path, default=OUTPUT)
    parser.add_argument("--relay-origin", help="exact https relay origin for the phone fixture CSP")
    args = parser.parse_args()
    if args.check and args.update_bridge_hash:
        parser.error("--check cannot be used with --update-bridge-hash")

    if args.phone_fixture is not None:
        if not args.relay_origin:
            print("build_qr_page: --phone-fixture requires --relay-origin", file=sys.stderr)
            return 1
        try:
            html = build_phone_fixture(args.relay_origin)
        except BuildError as error:
            print(f"build_qr_page: {error}", file=sys.stderr)
            return 1
        data = html.encode("utf-8")
        args.phone_fixture.parent.mkdir(parents=True, exist_ok=True)
        temporary = args.phone_fixture.with_suffix(args.phone_fixture.suffix + ".tmp")
        temporary.write_bytes(data)
        temporary.replace(args.phone_fixture)
        print(f"built {args.phone_fixture} {len(data)} bytes sha256={sha256_bytes(data)}")
        return 0

    try:
        html = build_page()
    except BuildError as error:
        print(f"build_qr_page: {error}", file=sys.stderr)
        return 1
    data = html.encode("utf-8")
    digest = sha256_bytes(data)
    if args.check:
        try:
            existing = args.output.read_bytes()
        except OSError as error:
            print(f"build_qr_page: cannot read {args.output}: {error}", file=sys.stderr)
            return 1
        if existing != data:
            print(
                f"build_qr_page: {args.output} is stale; expected {len(data)} bytes / {digest[:16]}…",
                file=sys.stderr,
            )
            return 1
        print(f"ok {args.output} {len(data)} bytes sha256={digest}")
        return 0
    args.output.parent.mkdir(parents=True, exist_ok=True)
    temporary = args.output.with_suffix(args.output.suffix + ".tmp")
    temporary.write_bytes(data)
    temporary.replace(args.output)
    if args.update_bridge_hash:
        update_bridge_hash(digest)
    print(f"built {args.output} {len(data)} bytes sha256={digest}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
