#!/usr/bin/env python3
"""
Generate requirements_user.txt for an armv7 Home Assistant image.

Usage:
    python3 gen-requirements.py <integrations-file> <core-source-dir> [--output <file>]

Where <integrations-file> contains one integration domain per line (or
space-separated on one line), and <core-source-dir> is the root of the
home-assistant/core checkout.

Output: a flat requirements list suitable for `pip wheel -r requirements_user.txt`
        constrained by homeassistant/package_constraints.txt.
"""

import argparse
import json
import re
import sys
from pathlib import Path


# Integrations that should always be included regardless of user list.
ALWAYS_INCLUDE = {
    # Core infrastructure
    "backup",
    "default_config",
    "frontend",
    "onboarding",
    "recorder",
    "homeassistant",
    "hassio",
    "persistent_notification",
    "history",
    "logbook",
    "system_log",
    "config",
    "person",
    "zone",
    "sun",
    "script",
    "scene",
    "automation",
    "tag",
    "input_boolean",
    "input_datetime",
    "input_number",
    "input_select",
    "input_text",
    "template",
    "group",
    "counter",
    "timer",
    "trace",
    "webhook",
    "cloud",
    "mobile_app",
    "api",
    "lovelace",
    "system_health",
    "http",
    "network",
    "repairs",
    "bluetooth",
    "usb",
    "energy",
    "map",
    "media_source",
    "stream",
    "camera",
    "tts",
    "media_player",
    "cast",
    "stt",
}


def read_manifest(components_dir: Path, domain: str) -> dict | None:
    """Read a component's manifest.json, return None if not found."""
    manifest_path = components_dir / domain / "manifest.json"
    if not manifest_path.exists():
        return None
    with open(manifest_path) as f:
        return json.load(f)


def collect_domains(
    seed_domains: set[str], components_dir: Path
) -> dict[str, dict]:
    """
    Walk the integration dependency graph from seed_domains.
    Returns {domain: manifest} for every reachable domain.
    """
    visited: dict[str, dict] = {}
    queue = list(seed_domains)
    missing: list[str] = []

    while queue:
        domain = queue.pop()
        if domain in visited:
            continue
        manifest = read_manifest(components_dir, domain)
        if manifest is None:
            missing.append(domain)
            continue
        visited[domain] = manifest
        # Follow dependencies (hard + soft) to ensure all sub-deps are satisfied
        for dep in manifest.get("dependencies", []):
            if dep not in visited:
                queue.append(dep)
        for dep in manifest.get("after_dependencies", []):
            if dep not in visited:
                queue.append(dep)

    if missing:
        print(f"[warn] {len(missing)} domains not found in components dir: {missing}", file=sys.stderr)

    return visited


def collect_requirements(
    domains: dict[str, dict],
    constraints: dict[str, str],
) -> dict[str, str]:
    """
    Collect all Python requirement specifiers from the given manifests.
    Apply constraints where available.
    Returns {package_name_lower: specifier}.
    """
    requirements: dict[str, str] = {}

    for domain, manifest in domains.items():
        for req in manifest.get("requirements", []):
            # Extract package name (before ==, >=, etc.)
            name_match = re.match(r'^([A-Za-z0-9_.-]+)', req)
            if not name_match:
                continue
            raw_name = name_match.group(1)
            key = raw_name.lower().replace("-", "_")

            # Use pinned constraint if available, else keep manifest specifier
            if key in constraints:
                pinned = f"{raw_name}=={constraints[key]}"
                requirements[key] = pinned
            elif key not in requirements:
                requirements[key] = req
            # If already present, keep the existing one (first wins; constraints
            # are already applied above)

    return requirements


def parse_constraints(constraints_file: Path) -> dict[str, str]:
    """
    Parse package_constraints.txt → {normalised_name: version}.
    Lines look like: aiohttp==3.14.1
    """
    constraints: dict[str, str] = {}
    if not constraints_file.exists():
        return constraints
    with open(constraints_file) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            m = re.match(r'^([A-Za-z0-9_.-]+)==(.+)$', line)
            if m:
                key = m.group(1).lower().replace("-", "_")
                constraints[key] = m.group(2)
    return constraints


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("integrations_file", help="File listing integration domains")
    parser.add_argument("core_source_dir", help="Path to home-assistant/core checkout")
    parser.add_argument("--output", default="-", help="Output file (default: stdout)")
    parser.add_argument("--custom-requirements", action="append", default=[],
                        help="Extra requirement lines to append (from custom_components)")
    args = parser.parse_args()

    core = Path(args.core_source_dir)
    components_dir = core / "homeassistant" / "components"
    constraints_file = core / "homeassistant" / "package_constraints.txt"

    if not components_dir.is_dir():
        sys.exit(f"ERROR: components dir not found at {components_dir}")

    # Read user's integration list
    integrations_path = Path(args.integrations_file)
    if not integrations_path.exists():
        sys.exit(f"ERROR: integrations file not found: {integrations_path}")

    user_domains: set[str] = set()
    with open(integrations_path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            # Support space-separated or one-per-line
            user_domains.update(line.split())

    seed_domains = user_domains | ALWAYS_INCLUDE
    print(f"[info] Seed domains: {len(seed_domains)} ({len(user_domains)} user + {len(ALWAYS_INCLUDE)} always-include)", file=sys.stderr)

    constraints = parse_constraints(constraints_file)
    print(f"[info] Loaded {len(constraints)} constraints from package_constraints.txt", file=sys.stderr)

    domains = collect_domains(seed_domains, components_dir)
    print(f"[info] Resolved {len(domains)} total domains (after dependency walk)", file=sys.stderr)

    requirements = collect_requirements(domains, constraints)

    # Add any extra requirements from custom components
    for req in args.custom_requirements:
        req = req.strip()
        if req:
            name_match = re.match(r'^([A-Za-z0-9_.-]+)', req)
            if name_match:
                key = name_match.group(1).lower().replace("-", "_")
                requirements[key] = req

    print(f"[info] Total requirements: {len(requirements)}", file=sys.stderr)

    # Write output
    lines = [
        "# Generated by gen-requirements.py for Home Assistant 2026.7.0 armv7 build",
        f"# Domains: {len(domains)}, Requirements: {len(requirements)}",
        "",
    ]
    lines += sorted(requirements.values(), key=str.lower)
    output_text = "\n".join(lines) + "\n"

    if args.output == "-":
        print(output_text, end="")
    else:
        Path(args.output).write_text(output_text)
        print(f"[info] Written to {args.output}", file=sys.stderr)


if __name__ == "__main__":
    main()
