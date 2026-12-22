"""Sanitize citation metadata without dereferencing any URL."""

import re
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

from .citation_hosts import is_dns_hostname


def sanitize_citation_url(value: object, allowed_hosts: frozenset[str] = frozenset()) -> str | None:
    """Exact allowlisted HTTPS DNS hosts only; strip tokens, retaining numeric page hints."""
    if not isinstance(value, str) or any(c.isspace() or c == "\\" for c in value):
        return None
    if any(ord(c) < 32 or ord(c) == 127 for c in value):
        return None
    try:
        parsed = urlsplit(value)
        if (
            parsed.scheme != "https"
            or not parsed.netloc.isascii()
            or not parsed.hostname
            or parsed.hostname not in allowed_hosts
            or not is_dns_hostname(parsed.hostname)
            or parsed.username is not None
            or parsed.password is not None
        ):
            return None
        _ = parsed.port
        pages = [
            (key, page)
            for key, page in parse_qsl(parsed.query, max_num_fields=100)
            if key == "page" and re.fullmatch(r"[1-9][0-9]{0,5}", page)
        ]
        fragment = parsed.fragment if re.fullmatch(r"page=[1-9][0-9]{0,5}", parsed.fragment) else ""
        return urlunsplit(
            (parsed.scheme, parsed.netloc, parsed.path, urlencode(pages[:1]), fragment)
        )
    except (ValueError, UnicodeError):
        return None
