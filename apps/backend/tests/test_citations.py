import pytest

from src.citations import sanitize_citation_url

ALLOWED_HOSTS = frozenset({"docs.test", "private.blob.core.windows.net"})


@pytest.mark.parametrize(
    "url,expected",
    [
        (
            "https://docs.test/file.pdf?sig=SECRET&sv=123#page=4",
            "https://docs.test/file.pdf#page=4",
        ),
        ("https://docs.test/file?page=3&token=SECRET#other", "https://docs.test/file?page=3"),
        ("https://docs.test/file#page=2&token=SECRET", "https://docs.test/file"),
        ("https://docs.test/file?Page=3#page=7", "https://docs.test/file#page=7"),
        ("https://docs.test/file?page=secret", "https://docs.test/file"),
        ("https://docs.test/file.pdf", "https://docs.test/file.pdf"),
        ("http://docs.test/file", None),
        ("javascript:alert(1)", None),
        ("file:///private/file.pdf", None),
        ("//docs.test/path", None),
        ("https://user:password@docs.test/file", None),
        ("https://", None),
        ("https://docs.test:bad/file", None),
        ("https://[bad/file", None),
        ("https://docs.test/\nfile", None),
        ("https://docs.test\\@evil.test/file", None),
        ("https://docs.test/file path", None),
        (None, None),
        (4, None),
    ],
)
def test_url_policy(url, expected):
    assert sanitize_citation_url(url, ALLOWED_HOSTS) == expected


@pytest.mark.parametrize(
    "host",
    [
        "untrusted.test",
        "sub.docs.test",
        "docs.test.evil.test",
        "docs-test.test",
        "docs.test.",
        "%64ocs.test",
        "d\u043ecs.test",
        "private.blob.core.windows.net.evil.test",
        "other.blob.core.windows.net",
        "127.0.0.1",
        "10.0.0.1",
        "169.254.169.254",
        "[::1]",
        "[fd00::1]",
    ],
)
def test_only_exact_allowed_dns_hosts_are_retained(host):
    assert sanitize_citation_url(f"https://{host}/private.pdf?sig=SECRET", ALLOWED_HOSTS) is None


@pytest.mark.parametrize(
    "host",
    [
        "127.0.0.1",
        "10.0.0.1",
        "127.1",
        "0x7f.0.0.1",
        "0x7f.0x1",
        "127.0.0.0x",
        "::1",
        "localhost",
    ],
)
def test_non_dns_hosts_are_rejected_even_if_directly_allowlisted(host):
    authority = f"[{host}]" if ":" in host else host
    assert sanitize_citation_url(f"https://{authority}/private.pdf", frozenset({host})) is None


def test_url_policy_defaults_to_no_allowed_hosts():
    assert sanitize_citation_url("https://docs.test/file.pdf?sig=SECRET#page=2") is None
    assert sanitize_citation_url("https://docs.test/file.pdf", frozenset()) is None


def test_dns_host_comparison_is_case_insensitive():
    assert sanitize_citation_url("https://DOCS.TEST/file.pdf?sig=SECRET", ALLOWED_HOSTS) == (
        "https://DOCS.TEST/file.pdf"
    )


def test_unicode_authority_is_not_normalized_into_allowed_ascii_hostname():
    assert sanitize_citation_url("https://\u212a.test/file.pdf", frozenset({"k.test"})) is None


@pytest.mark.parametrize(
    "status,identifiers,reason",
    [
        ("confirmed", [], "explicit_reference"),
        ("confirmed", ["a", "b"], "explicit_reference"),
        ("confirmed", ["a"], "url_candidates_only"),
        ("ambiguous", [], "url_candidates_only"),
        ("ambiguous", ["a", "a"], "url_candidates_only"),
        ("ambiguous", ["a"], "invalid_tool_output"),
        ("unavailable", ["a"], "unmatched_reference"),
        ("unavailable", [], "explicit_reference"),
    ],
)
def test_document_match_contract_rejects_inconsistent_states(status, identifiers, reason):
    from pydantic import ValidationError

    from src.schemas import DocumentMatch

    with pytest.raises(ValidationError):
        DocumentMatch(status=status, document_ids=identifiers, reason=reason)
