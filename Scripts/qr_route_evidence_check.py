#!/usr/bin/env python3
"""Evaluate the narrow SDP + mDNS route-evidence alternative.

This is an offline planning check, not a production verifier. It accepts only
distinct host endpoints on one approved Mac interface/subnet and rejects every
ambiguous, hidden, peer-reflexive, substituted, stale or same-host case.
"""

from __future__ import annotations

import ipaddress
import json
import sys
import time
from pathlib import Path


def _prefix(netmask: str) -> int:
    return ipaddress.IPv4Network(f"0.0.0.0/{netmask}").prefixlen


def _candidate(candidates: list[dict], foundation: str, port: int) -> dict | None:
    matches = [
        candidate for candidate in candidates
        if candidate.get("foundation") == foundation
        and int(candidate.get("port", -1)) == port
        and candidate.get("type") == "host"
        and candidate.get("protocol") == "udp"
    ]
    return matches[0] if len(matches) == 1 else None


def _address(candidate: dict, resolver: dict[str, list[str]]) -> str | None:
    value = candidate.get("address")
    if not isinstance(value, str) or not value:
        return None
    if value.endswith(".local"):
        resolved = resolver.get(value, [])
        if len(resolved) != 1:
            return None
        value = resolved[0]
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        return None
    if address.is_loopback or address.is_unspecified or address.is_link_local:
        return None
    return str(address)


def evaluate(evidence: dict, now_ms: int | None = None) -> dict:
    now_ms = int(time.time() * 1000) if now_ms is None else now_ms
    observed = evidence.get("observedAt")
    expires = evidence.get("expiresAt")
    if not isinstance(observed, int) or not isinstance(expires, int):
        return {"decision": "denied", "reason": "missing-timestamp"}
    if observed > now_ms or now_ms > expires:
        return {"decision": "denied", "reason": "stale-or-future-evidence"}
    if expires - observed > 5000:
        return {"decision": "denied", "reason": "evidence-window-too-long"}

    mac = evidence.get("mac") or {}
    phone = evidence.get("phone") or {}
    if mac.get("selectedDirect") is not True or phone.get("selectedDirect") is not True:
        return {"decision": "denied", "reason": "pair-not-direct"}
    for endpoint in (mac, phone):
        if endpoint.get("localType") != "host" or endpoint.get("remoteType") != "host":
            return {"decision": "denied", "reason": "peer-reflexive-or-non-host"}
        if endpoint.get("protocol") != "udp":
            return {"decision": "denied", "reason": "not-udp"}
        if endpoint.get("relayCandidates") != 0:
            return {"decision": "denied", "reason": "relay-candidate"}

    mac_local = _candidate(mac.get("localSdpCandidates", []), mac.get("localFoundation"), mac.get("localPort"))
    mac_remote = _candidate(mac.get("remoteSdpCandidates", []), mac.get("remoteFoundation"), mac.get("remotePort"))
    phone_local = _candidate(phone.get("localSdpCandidates", []), phone.get("localFoundation"), phone.get("localPort"))
    phone_remote = _candidate(phone.get("remoteSdpCandidates", []), phone.get("remoteFoundation"), phone.get("remotePort"))
    if not all((mac_local, mac_remote, phone_local, phone_remote)):
        return {"decision": "denied", "reason": "ambiguous-or-missing-sdp-candidate"}
    if mac.get("localPort") != phone.get("remotePort") or mac.get("remotePort") != phone.get("localPort"):
        return {"decision": "denied", "reason": "port-path-mismatch"}
    if mac.get("localFoundation") != phone.get("remoteFoundation") or mac.get("remoteFoundation") != phone.get("localFoundation"):
        return {"decision": "denied", "reason": "foundation-path-mismatch"}

    resolver = evidence.get("resolver") or {}
    mac_local_address = _address(mac_local, resolver)
    mac_remote_address = _address(mac_remote, resolver)
    phone_local_address = _address(phone_local, resolver)
    phone_remote_address = _address(phone_remote, resolver)
    if not all((mac_local_address, mac_remote_address, phone_local_address, phone_remote_address)):
        return {"decision": "denied", "reason": "unresolved-or-hidden-address"}
    if mac_local_address == mac_remote_address:
        return {"decision": "denied", "reason": "same-endpoint-address"}
    if mac_local_address != phone_remote_address or mac_remote_address != phone_local_address:
        return {"decision": "denied", "reason": "substituted-address"}

    interface_name = evidence.get("approvedInterface")
    subnet_value = evidence.get("approvedSubnet")
    interfaces = evidence.get("macInterfaces") or []
    interface = next((item for item in interfaces if item.get("name") == interface_name), None)
    if interface is None:
        return {"decision": "denied", "reason": "approved-interface-missing"}
    if interface.get("address") != mac_local_address:
        return {"decision": "denied", "reason": "mac-address-not-on-interface"}
    try:
        subnet = ipaddress.ip_network(f"{interface['address']}/{_prefix(interface['netmask'])}", strict=False)
        approved = ipaddress.ip_network(subnet_value, strict=False)
    except (KeyError, ValueError):
        return {"decision": "denied", "reason": "invalid-interface-subnet"}
    if subnet != approved:
        return {"decision": "denied", "reason": "interface-subnet-not-approved"}
    if ipaddress.ip_address(phone_remote_address) not in subnet:
        return {"decision": "denied", "reason": "phone-remote-off-link"}
    if ipaddress.ip_address(phone_local_address) not in subnet:
        return {"decision": "denied", "reason": "phone-local-off-link"}
    if ipaddress.ip_address(phone_local_address) == ipaddress.ip_address(mac_local_address):
        return {"decision": "denied", "reason": "same-endpoint-address"}
    return {
        "decision": "allowed",
        "reason": "distinct-host-pair-on-approved-interface",
        "interface": interface_name,
        "subnet": str(subnet),
        "mac": mac_local_address,
        "phone": phone_local_address,
    }


def base_evidence(now_ms: int, mac_address: str = "192.168.1.10", phone_address: str = "192.168.1.20") -> dict:
    def candidate(foundation: str, port: int, address: str) -> dict:
        return {"foundation": foundation, "port": port, "type": "host", "protocol": "udp", "address": address}

    return {
        "observedAt": now_ms,
        "expiresAt": now_ms + 2000,
        "approvedInterface": "en0",
        "approvedSubnet": "192.168.1.0/24",
        "resolver": {},
        "macInterfaces": [{"name": "en0", "address": mac_address, "netmask": "255.255.255.0"}],
        "mac": {
            "selectedDirect": True,
            "localType": "host",
            "remoteType": "host",
            "protocol": "udp",
            "relayCandidates": 0,
            "localPort": 1000,
            "remotePort": 2000,
            "localFoundation": "a",
            "remoteFoundation": "b",
            "localSdpCandidates": [candidate("a", 1000, mac_address)],
            "remoteSdpCandidates": [candidate("b", 2000, phone_address)],
        },
        "phone": {
            "selectedDirect": True,
            "localType": "host",
            "remoteType": "host",
            "protocol": "udp",
            "relayCandidates": 0,
            "localPort": 2000,
            "remotePort": 1000,
            "localFoundation": "b",
            "remoteFoundation": "a",
            "localSdpCandidates": [candidate("b", 2000, phone_address)],
            "remoteSdpCandidates": [candidate("a", 1000, mac_address)],
        },
    }


def check_synthetic() -> list[dict]:
    now = 1_700_000_000_000
    results: list[dict] = []

    def run(name: str, evidence: dict, expected: str) -> None:
        result = evaluate(evidence, now + 100)
        assert result["decision"] == expected, (name, result)
        results.append({"case": name, **result})

    good = base_evidence(now)
    run("distinct-hosts-same-subnet", good, "allowed")

    same = base_evidence(now, "192.168.1.10", "192.168.1.10")
    run("same-endpoint-address", same, "denied")

    peer_reflexive = base_evidence(now)
    peer_reflexive["phone"]["remoteType"] = "prflx"
    run("peer-reflexive", peer_reflexive, "denied")

    ambiguous = base_evidence(now)
    ambiguous["mac"]["localSdpCandidates"].append({
        "foundation": "a", "port": 1000, "type": "host", "protocol": "udp", "address": "192.168.1.11"
    })
    run("ambiguous-duplicate-candidate", ambiguous, "denied")

    unresolved = base_evidence(now)
    unresolved["mac"]["localSdpCandidates"] = [{
        "foundation": "a", "port": 1000, "type": "host", "protocol": "udp", "address": "missing.local"
    }]
    run("unresolved-local", unresolved, "denied")

    off_link = base_evidence(now, "192.168.1.10", "192.168.2.20")
    run("phone-off-link", off_link, "denied")

    stale = base_evidence(now - 10_000)
    run("stale-evidence", stale, "denied")

    changed = base_evidence(now)
    changed["phone"]["remotePort"] = 1001
    run("path-port-change", changed, "denied")

    substituted = base_evidence(now)
    substituted["phone"]["remoteSdpCandidates"][0]["address"] = "192.168.1.99"
    run("substituted-address", substituted, "denied")

    hidden = base_evidence(now)
    hidden["mac"]["localSdpCandidates"] = []
    run("hidden-candidate", hidden, "denied")
    return results


def main() -> int:
    checks = check_synthetic()
    for check in checks:
        print(f"{check['decision'].upper()} {check['case']}: {check['reason']}")
    actual = Path("LocalArtifacts/Stage5B/route-evidence.json")
    chrome = Path("LocalArtifacts/Stage5B/chrome-route.json")
    actual_results: list[dict] = []
    if actual.exists():
        evidence = json.loads(actual.read_text())
        shape = {
            "observedAt": int(time.time() * 1000) - 1000,
            "expiresAt": int(time.time() * 1000) + 1000,
            "approvedInterface": "en0",
            "approvedSubnet": "192.168.1.0/24",
            "resolver": evidence["mdnsResolutions"],
            "macInterfaces": evidence["macInterfaces"],
            "mac": {
                "selectedDirect": True,
                "localType": evidence["mac"]["localSdpCandidates"][0]["type"],
                "remoteType": evidence["mac"]["remoteSdpCandidates"][0]["type"],
                "protocol": evidence["mac"]["localSdpCandidates"][0]["protocol"],
                "relayCandidates": 0,
                "localPort": evidence["pair"]["macPorts"][0],
                "remotePort": evidence["pair"]["macPorts"][1],
                "localFoundation": evidence["pair"]["macFoundations"][0],
                "remoteFoundation": evidence["pair"]["macFoundations"][1],
                "localSdpCandidates": evidence["mac"]["localSdpCandidates"],
                "remoteSdpCandidates": evidence["mac"]["remoteSdpCandidates"],
            },
            "phone": {
                "selectedDirect": True,
                "localType": evidence["phone"]["localSdpCandidates"][0]["type"],
                "remoteType": evidence["phone"]["remoteSdpCandidates"][0]["type"],
                "protocol": evidence["phone"]["localSdpCandidates"][0]["protocol"],
                "relayCandidates": 0,
                "localPort": evidence["pair"]["phonePorts"][0],
                "remotePort": evidence["pair"]["phonePorts"][1],
                "localFoundation": evidence["pair"]["phoneFoundations"][0],
                "remoteFoundation": evidence["pair"]["phoneFoundations"][1],
                "localSdpCandidates": evidence["phone"]["localSdpCandidates"],
                "remoteSdpCandidates": evidence["phone"]["remoteSdpCandidates"],
            },
        }
        actual_results.append({"source": str(actual), **evaluate(shape)})
    if chrome.exists():
        data = json.loads(chrome.read_text())
        pc1 = data["pc1"]
        pc2 = data["pc2"]
        shape = {
            "observedAt": int(time.time() * 1000) - 1000,
            "expiresAt": int(time.time() * 1000) + 1000,
            "approvedInterface": "en0",
            "approvedSubnet": "192.168.1.0/24",
            "resolver": data.get("mdnsResolutions", {}),
            "macInterfaces": [{"name": "en0", "address": "192.168.1.177", "netmask": "255.255.255.0"}],
            "mac": {
                "selectedDirect": True,
                "localType": pc1["local"]["type"],
                "remoteType": pc1["remote"]["type"],
                "protocol": "udp",
                "relayCandidates": 0,
                "localPort": pc1["local"]["port"],
                "remotePort": pc1["remote"]["port"],
                "localFoundation": pc1["local"]["foundation"],
                "remoteFoundation": pc1["remote"]["foundation"],
                "localSdpCandidates": pc1["localSdpCandidates"],
                "remoteSdpCandidates": pc1["remoteSdpCandidates"],
            },
            "phone": {
                "selectedDirect": True,
                "localType": pc2["local"]["type"],
                "remoteType": pc2["remote"]["type"],
                "protocol": "udp",
                "relayCandidates": 0,
                "localPort": pc2["local"]["port"],
                "remotePort": pc2["remote"]["port"],
                "localFoundation": pc2["local"]["foundation"],
                "remoteFoundation": pc2["remote"]["foundation"],
                "localSdpCandidates": pc2["localSdpCandidates"],
                "remoteSdpCandidates": pc2["remoteSdpCandidates"],
            },
        }
        actual_results.append({"source": str(chrome), **evaluate(shape)})
    for result in actual_results:
        print(f"{result['decision'].upper()} {result['source']}: {result['reason']}")
    output = {"synthetic": checks, "actual": actual_results}
    Path("LocalArtifacts/Stage5B/route-evaluation.json").write_text(
        json.dumps(output, indent=2, sort_keys=True) + "\n"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
