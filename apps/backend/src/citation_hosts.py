"""Lexical DNS host checks shared by citation configuration and URL sanitation."""

import re


def is_dns_hostname(host: str) -> bool:
    """Accept dotted ASCII DNS names, never IP literals or numeric/hex IP aliases."""
    labels = host.split(".")
    return (
        0 < len(host) <= 253
        and len(labels) >= 2
        and all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label) for label in labels)
        # Browsers interpret a numeric/hex final label as an IPv4 address candidate.
        and re.fullmatch(r"(?:[0-9]+|0x[0-9a-f]*)", labels[-1]) is None
    )
