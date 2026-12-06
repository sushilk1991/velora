"""Offline benchmark/training checks, excluded from the shipped-runtime gate.

Run with: cd engine && uv run pytest -q ../scripts/benchmark_tests
"""
from pathlib import Path
import sys

ENGINE = Path(__file__).resolve().parents[2] / "engine"
for directory in (ENGINE, ENGINE / "scripts", ENGINE / "tests"):
    sys.path.insert(0, str(directory))
