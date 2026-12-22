import json
import logging
import sys

import pytest

from src.logging_config import JsonFormatter, _exception_message


@pytest.mark.parametrize(
    "message,secret",
    [
        ("Authorization: Bearer sensitive-value", "sensitive-value"),
        ("Bearer opaque-value", "opaque-value"),
        ("access_token=opaque-value", "opaque-value"),
        ("api-key: 'private value with spaces'", "private value with spaces"),
        ("AccountKey=private-value;EndpointSuffix=core.windows.net", "private-value"),
        ("Failed https://user:password@example.test/?sig=private-value", "private-value"),
        (
            'Error code: 403 - {"error":{"message":"private document text"}}',
            "private document text",
        ),
        ("response body: private document text", "private document text"),
        ("eyJhbGciOiJub25lIn0.eyJzZWNyZXQiOiJ4In0.signature", "eyJzZWNyZXQiOiJ4In0"),
        ("-----BEGIN PRIVATE KEY-----\nprivate-value\n-----END PRIVATE KEY-----", "private-value"),
    ],
)
def test_exception_message_redacts_sensitive_values(message, secret):
    assert secret not in _exception_message(RuntimeError(message), "a question")


def test_exception_message_masks_prompt_and_secret_environment(monkeypatch):
    monkeypatch.setenv("TEST_API_KEY", "first-secret")
    monkeypatch.setenv("TEST_TOKEN", "other-secret")
    question = 'question with "quotes" and spaces'
    message = f"{question} {json.dumps(question)[1:-1]} first-secret other-secret"
    safe = _exception_message(RuntimeError(message), question)
    assert question not in safe
    assert json.dumps(question)[1:-1] not in safe
    assert "first-secret" not in safe
    assert "other-secret" not in safe


def test_exception_message_is_bounded_and_single_line():
    safe = _exception_message(RuntimeError("permission denied\n" + "x" * 2000), "question")
    assert safe.startswith("permission denied ")
    assert len(safe) == 1024
    assert "\n" not in safe


@pytest.mark.parametrize(
    "question,message",
    [
        ("token", "access_token=opaque-value"),
        ("Bearer", "Bearer opaque-value"),
        ("Internal merger roadmap [draft]", "Internal merger roadmap [draft]"),
    ],
)
def test_sensitive_text_is_checked_before_partial_redaction(question, message):
    assert _exception_message(RuntimeError(message), question) == (
        "Exception message omitted (contains sensitive input)."
    )


def test_formatter_does_not_emit_traceback_request_or_body():
    try:
        raise RuntimeError("secret traceback sentinel")
    except RuntimeError:
        exception_info = sys.exc_info()
    record = logging.LogRecord(
        "test", logging.ERROR, "", 0, "secret raw message", (), exception_info
    )
    record.exc_text = "secret cached traceback"
    record.event = "chat_failed"
    record.request_id = "test-request"
    record.exception_type = "ClientAuthenticationError"
    record.exception_message = "authentication unavailable"
    record.request_body = "secret request body"
    record.response_body = "secret response body"
    line = JsonFormatter().format(record)
    assert "secret" not in line
    assert json.loads(line)["exception_type"] == "ClientAuthenticationError"
