#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = [
#   "rich>=13.0.0",
# ]
# ///
"""Report the sizes of the sakura-dev-tools stages and final images."""

from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
from dataclasses import dataclass

from rich.console import Console
from rich.table import Table


IMAGE_PREFIX = "sakura-dev-tools:"
LAYER_PATTERN = re.compile(
    r"^(?P<number>\d{2})(?P<suffix>[^-]*)-(?P<label>[^:]+)$"
)


@dataclass(frozen=True)
class ImageSize:
    name: str
    size: int

    @property
    def stage_number(self) -> int:
        match = LAYER_PATTERN.fullmatch(self.name)
        assert match is not None
        return int(match.group("number"))

    @property
    def is_builder(self) -> bool:
        return self.name.endswith("-builder")


def main() -> int:
    images = find_images()
    layered = find_latest("latest-all")
    latest = find_latest()
    if not images and layered is None and latest is None:
        Console().print("[yellow]No sakura-dev-tools images found.[/yellow]")
        return 0

    table = Table(title="Sakura Dev Tools Image Sizes")
    table.add_column("Image", style="cyan")
    table.add_column("Added Size", justify="right", style="green")
    table.add_column("Image Size", justify="right")
    table.add_column("Included", justify="center")

    previous_any_size = 0
    previous_non_builder_size = 0
    for group in image_groups(images):
        for image in group:
            parent_size = (
                previous_any_size if image.is_builder else previous_non_builder_size
            )
            included = "no" if image.is_builder else "yes"
            table.add_row(
                f"{IMAGE_PREFIX}{image.name}",
                format_size(image.size - parent_size),
                format_size(image.size),
                included,
            )

        previous_any_size = max(image.size for image in group)
        non_builder_sizes = [image.size for image in group if not image.is_builder]
        if non_builder_sizes:
            previous_non_builder_size = max(non_builder_sizes)

    if layered is not None:
        table.add_row(
            f"{IMAGE_PREFIX}latest-all",
            format_size(layered - previous_non_builder_size),
            format_size(layered),
            "layered",
        )

    table.add_section()
    if latest is not None:
        table.add_row(
            f"{IMAGE_PREFIX}latest",
            "",
            format_size(latest),
            "squashed",
        )
    Console().print(table)
    return 0


def find_images() -> list[ImageSize]:
    tools = Path(__file__).resolve().parent.parent / "tools"
    stages = {path.name.removeprefix("Containerfile.") for path in tools.glob("Containerfile.*")}
    images: list[ImageSize] = []
    for reference in podman_references():
        if not reference.startswith(IMAGE_PREFIX):
            continue
        name = reference.removeprefix(IMAGE_PREFIX)
        if name not in stages or LAYER_PATTERN.fullmatch(name) is None:
            continue
        images.append(ImageSize(name=name, size=inspect_size(reference)))
    return sorted(images, key=lambda image: (image.stage_number, image.name))


def image_groups(images: list[ImageSize]) -> list[list[ImageSize]]:
    groups: list[list[ImageSize]] = []
    for image in images:
        if not groups or groups[-1][0].stage_number != image.stage_number:
            groups.append([])
        groups[-1].append(image)
    return groups


def find_latest(name: str = "latest") -> int | None:
    reference = f"{IMAGE_PREFIX}{name}"
    return inspect_size(reference) if reference in podman_references() else None


def podman_references() -> list[str]:
    result = subprocess.run(
        ["podman", "image", "ls", "--format", "json"],
        check=True,
        capture_output=True,
        text=True,
    )
    references: list[str] = []
    for record in json.loads(result.stdout):
        for name in record.get("Names", []):
            references.append(name.rsplit("/", 1)[-1])
    return references


def inspect_size(reference: str) -> int:
    result = subprocess.run(
        ["podman", "image", "inspect", "--format", "json", reference],
        check=True,
        capture_output=True,
        text=True,
    )
    return int(json.loads(result.stdout)[0]["Size"])


def format_size(size: int) -> str:
    units = ("B", "KiB", "MiB", "GiB", "TiB")
    value = float(size)
    for unit in units:
        if abs(value) < 1024 or unit == units[-1]:
            return f"{value:.1f} {unit}"
        value /= 1024
    raise AssertionError("unreachable")


if __name__ == "__main__":
    raise SystemExit(main())
