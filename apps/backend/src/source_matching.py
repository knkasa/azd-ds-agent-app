"""Shared Search document ID and response-field helpers."""

import re
from collections.abc import Mapping
from typing import Any


def field(value: object, name: str, default: Any = None) -> Any:
    return value.get(name, default) if isinstance(value, Mapping) else getattr(value, name, default)


def valid_chunk_id(value: object) -> bool:
    return isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,1024}", value) is not None
