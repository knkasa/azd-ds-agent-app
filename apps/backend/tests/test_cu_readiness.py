"""Offline CU configuration/probe contracts; never contact Azure or sleep for real."""

import copy
import runpy
import struct
import zlib
from base64 import b64decode
from collections import Counter
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import pytest
import requests

ROOT = Path(__file__).resolve().parents[3]
CU = runpy.run_path(str(ROOT / "scripts/search/cu_pages.py"))
ARM = "https://management.azure.com"
ARM_SCOPE = ARM + "/.default"
CU_SCOPE = "https://cognitiveservices.azure.com/.default"
SUBSCRIPTION = "01234567-89ab-4cde-8123-456789abcdef"
RESOURCE_GROUP = "rg-cu-readiness"
ACCOUNT = (
    f"/subscriptions/{SUBSCRIPTION}/resourceGroups/{RESOURCE_GROUP}"
    "/providers/Microsoft.CognitiveServices/accounts/cu-readiness"
)
OPERATION = "89abcdef-0123-4567-89ab-cdef01234567"
PRIVATE = "PRIVATE_SENTINEL"
UNTRUSTED_URL = f"https://untrusted.example/{PRIVATE}?token={PRIVATE}"
DEFAULTS = "/contentunderstanding/defaults"
ANALYZER = "/contentunderstanding/analyzers/prebuilt-imageSearch"
ANALYZE = ANALYZER + ":analyze"
RESULT = "/contentunderstanding/analyzerResults/" + OPERATION
KNOWN_CODES = {
    "DeploymentIdNotFound",
    "DefaultsNotSet",
    "InvalidRequest",
    "Forbidden",
    "Unauthorized",
    "AuthorizationPermissionMismatch",
    "ModelNotSupported",
    "ContentFiltered",
}


@pytest.fixture
def readiness_config():
    endpoint = "https://cu-readiness.services.ai.azure.com"
    return {
        "SubscriptionId": SUBSCRIPTION,
        "ResourceGroupName": RESOURCE_GROUP,
        "FoundryResourceId": ACCOUNT,
        "FoundryEndpoint": endpoint,
        "DescriptionDeployment": "description-deployment",
        "DescriptionModel": "gpt-4.1-mini",
        "DescriptionModelVersion": "2025-04-14",
        "RequestTimeoutSeconds": 17,
        "Plan": {
            "Skillset": {
                "cognitiveServices": {
                    "@odata.type": "#Microsoft.Azure.Search.AIServicesByIdentity",
                    "subdomainUrl": endpoint,
                    "identity": None,
                }
            }
        },
    }


@pytest.fixture
def harness(monkeypatch, readiness_config):
    """Mock the requests/credential boundary, not CUReadiness's own request method."""
    state = SimpleNamespace(
        config=readiness_config,
        calls=[],
        routes={},
        payloads=[],
        sessions=[],
        closed=[],
        now=10_000.0,
        credential=SimpleNamespace(
            get_token=Mock(return_value=SimpleNamespace(token=PRIVATE + "-offline-token"))
        ),
    )

    def reply(method, url, payload, *, status=200, headers=None):
        body = copy.deepcopy(payload)
        state.payloads.append((body, copy.deepcopy(body)))
        response = Mock()
        response.status_code = status
        response.headers = headers or {}
        response.json.return_value = body
        state.routes.setdefault((method, url), []).append(response)
        return response

    def request(session, method, url, **options):
        state.calls.append((method, url, copy.deepcopy(options)))
        assert session.trust_env is False
        assert (method, url) in state.routes, "Unexpected HTTP request; network is forbidden"
        assert state.routes[method, url], "Unexpected retry/poll; network is forbidden"
        scope = ARM_SCOPE if url.startswith(ARM + "/") else CU_SCOPE
        assert state.credential.get_token.call_args.args == (scope,)
        assert options == {
            "params": {"api-version": "2026-07-01" if scope == ARM_SCOPE else "2025-11-01"},
            "headers": {"Authorization": "Bearer " + PRIVATE + "-offline-token"},
            "json": options["json"],
            "timeout": state.config["RequestTimeoutSeconds"],
            "allow_redirects": False,
        }
        if method == "GET":
            assert options["json"] is None
        response = state.routes[method, url].pop(0)
        if isinstance(response, Exception):
            raise response
        return response

    def sleep(seconds):
        state.now += seconds

    def check(*, probe=False):
        original = copy.deepcopy(state.config)
        try:
            readiness = CU["CUReadiness"](state.config, state.credential)
            state.sessions.append(readiness.session)
            readiness.check(probe=probe)
        finally:
            assert state.config == original, "Readiness must not mutate the supplied plan/config"

    state.reply = reply
    state.check = check
    state.sleep = Mock(side_effect=sleep)
    state.monotonic = Mock(side_effect=lambda: state.now)
    monkeypatch.setattr(requests.Session, "request", request)
    monkeypatch.setattr(requests.Session, "close", lambda session: state.closed.append(session))
    monkeypatch.setattr(CU["time"], "sleep", state.sleep)
    monkeypatch.setattr(CU["time"], "monotonic", state.monotonic)
    yield state
    assert state.closed == state.sessions, (
        "Every constructed readiness check must close its session"
    )
    assert all(body == original for body, original in state.payloads)


def configuration_responses(harness, *, defaults=None, analyzer=None):
    config = harness.config
    endpoint = config["FoundryEndpoint"].rstrip("/")
    account = harness.reply(
        "GET",
        ARM + ACCOUNT,
        {
            "id": ACCOUNT,
            "properties": {
                "customSubDomainName": "cu-readiness",
                "endpoint": endpoint + "/",
                "provisioningState": "Succeeded",
            },
        },
    )
    deployment = harness.reply(
        "GET",
        ARM + ACCOUNT + "/deployments/" + config["DescriptionDeployment"],
        {
            "properties": {
                "provisioningState": "Succeeded",
                "model": {
                    "format": "OpenAI",
                    "name": config["DescriptionModel"],
                    "version": config["DescriptionModelVersion"],
                },
            }
        },
    )
    saved = harness.reply("GET", endpoint + DEFAULTS, {} if defaults is None else defaults)
    supported = harness.reply(
        "GET",
        endpoint + ANALYZER,
        {"supportedModels": {"completion": [config["DescriptionModel"]]}}
        if analyzer is None
        else analyzer,
    )
    return account, deployment, saved, supported


def successful_result():
    return {
        "status": "Succeeded",
        "result": {
            "warnings": [],
            "contents": [{"fields": {"Summary": {"valueString": PRIVATE + " summary"}}}],
        },
    }


def probe_responses(harness, results, *, submission=None):
    endpoint = harness.config["FoundryEndpoint"].rstrip("/")
    harness.reply(
        "POST",
        endpoint + ANALYZE,
        {"id": OPERATION, "operationLocation": UNTRUSTED_URL} if submission is None else submission,
        status=202,
        headers={"Operation-Location": UNTRUSTED_URL, "Location": UNTRUSTED_URL},
    )
    for result in results:
        harness.reply("GET", endpoint + RESULT, result)


def assert_read_only(harness):
    assert all(method == "GET" and options["json"] is None for method, _, options in harness.calls)
    harness.sleep.assert_not_called()


def assert_one_probe(harness):
    posts = [call for call in harness.calls if call[0] == "POST"]
    assert len(posts) == 1
    assert posts[0][1] == harness.config["FoundryEndpoint"].rstrip("/") + ANALYZE
    assert all(method in {"GET", "POST"} for method, _, _ in harness.calls)
    return posts[0][2]["json"]


def assert_sanitized(caught, capsys):
    output = capsys.readouterr()
    diagnostic = str(caught.value) + output.out + output.err
    assert PRIVATE not in diagnostic
    assert "https://" not in diagnostic
    return diagnostic


def assert_synthetic_png(encoded):
    """Validate the PNG container, checksums and decompressed RGB scanlines with stdlib."""
    binary = b64decode(encoded, validate=True)
    assert binary[:8] == b"\x89PNG\r\n\x1a\n"
    offset, chunks = 8, []
    while offset < len(binary):
        length = struct.unpack_from("!I", binary, offset)[0]
        kind = binary[offset + 4 : offset + 8]
        end = offset + 8 + length
        assert end + 4 <= len(binary)
        data = binary[offset + 8 : end]
        checksum = struct.unpack_from("!I", binary, end)[0]
        assert checksum == zlib.crc32(kind + data) & 0xFFFFFFFF
        chunks.append((kind, data))
        offset = end + 4
    assert offset == len(binary)
    assert [kind for kind, _ in chunks] == [b"IHDR", b"IDAT", b"IEND"]
    assert struct.unpack("!IIBBBBB", chunks[0][1]) == (160, 120, 8, 2, 0, 0, 0)
    assert chunks[-1][1] == b""
    decompressor = zlib.decompressobj()
    pixels = decompressor.decompress(chunks[1][1]) + decompressor.flush()
    assert decompressor.eof and not decompressor.unused_data
    stride = 1 + 160 * 3
    assert len(pixels) == 120 * stride
    assert all(pixels[y * stride] == 0 for y in range(120))
    colors = Counter(
        pixels[y * stride + 1 + x * 3 : y * stride + 1 + (x + 1) * 3]
        for y in range(120)
        for x in range(160)
    )
    assert colors == {b"\x1e\x5a\xc8": 4500, b"\xff\xff\xff": 14700}
    for x, y, color in [
        (20, 74, b"\xff\xff\xff"),
        (20, 75, b"\x1e\x5a\xc8"),
        (65, 50, b"\x1e\x5a\xc8"),
        (110, 25, b"\x1e\x5a\xc8"),
        (44, 109, b"\x1e\x5a\xc8"),
        (45, 109, b"\xff\xff\xff"),
        (110, 110, b"\xff\xff\xff"),
    ]:
        start = y * stride + 1 + x * 3
        assert pixels[start : start + 3] == color


@pytest.mark.parametrize("domain", ["services.ai.azure.com", "cognitiveservices.azure.com"])
@pytest.mark.parametrize("model", ["gpt-4.1-mini", "gpt-5-mini"])
def test_readonly_requires_arm_account_deployment_and_configured_supported_model(
    harness, capsys, domain, model
):
    endpoint = f"https://cu-readiness.{domain}"
    harness.config["FoundryEndpoint"] = endpoint + "/"
    harness.config["Plan"]["Skillset"]["cognitiveServices"]["subdomainUrl"] = endpoint
    harness.config["DescriptionModel"] = model
    configuration_responses(harness)
    harness.check(probe=False)
    assert [(method, url) for method, url, _ in harness.calls] == [
        ("GET", ARM + ACCOUNT),
        ("GET", ARM + ACCOUNT + "/deployments/description-deployment"),
        ("GET", endpoint + DEFAULTS),
        ("GET", endpoint + ANALYZER),
    ]
    assert [call.args for call in harness.credential.get_token.call_args_list] == [
        (ARM_SCOPE,),
        (ARM_SCOPE,),
        (CU_SCOPE,),
        (CU_SCOPE,),
    ]
    assert_read_only(harness)
    harness.monotonic.assert_not_called()
    output = capsys.readouterr()
    assert "readiness passed" in output.out
    assert "synthetic CU probe passed" not in output.out
    assert PRIVATE not in output.out + output.err


@pytest.mark.parametrize("mapping", ["missing", "empty", "unrelated", "matching"])
def test_missing_or_matching_defaults_are_permissible_without_installing_mappings(harness, mapping):
    defaults = {
        "missing": {},
        "empty": {"modelDeployments": {}},
        "unrelated": {"modelDeployments": {"another-model": PRIVATE}},
        "matching": {
            "modelDeployments": {
                harness.config["DescriptionModel"]: harness.config["DescriptionDeployment"]
            }
        },
    }[mapping]
    configuration_responses(harness, defaults=defaults)
    harness.check()
    assert len(harness.calls) == 4
    assert_read_only(harness)


def defaults_not_set_payload():
    # Observed on a freshly provisioned account: GET defaults is not HTTP 200 {}.
    return {
        "error": {
            "code": "InvalidRequest",
            "message": "Invalid request. " + PRIVATE,
            "innererror": {"code": "DefaultsNotSet"},
        }
    }


def set_error_response(response, payload, *, status=400):
    import json

    response.status_code = status
    response.json.return_value = payload
    response.content = json.dumps(payload).encode("utf-8")


def test_fresh_account_explicit_defaults_not_set_is_empty_mapping(harness, capsys):
    responses = configuration_responses(harness)
    set_error_response(responses[2], defaults_not_set_payload())
    harness.check(probe=False)
    assert len(harness.calls) == 4
    assert_read_only(harness)
    assert "DefaultsNotSet" in capsys.readouterr().out


def test_defaults_not_set_still_checks_model_before_opted_in_probe(harness):
    responses = configuration_responses(harness)
    set_error_response(responses[2], defaults_not_set_payload())
    probe_responses(harness, [successful_result()])
    harness.check(probe=True)
    assert_one_probe(harness)
    assert len(harness.calls) == 6


@pytest.mark.parametrize("stage", [0, 1, 3], ids=["account", "deployment", "analyzer"])
def test_defaults_not_set_exception_never_applies_to_other_requests(harness, capsys, stage):
    responses = configuration_responses(harness)
    set_error_response(responses[stage], defaults_not_set_payload())
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    assert_sanitized(caught, capsys)
    assert len(harness.calls) == stage + 1
    responses[stage].json.assert_not_called()
    assert_read_only(harness)


@pytest.mark.parametrize(
    "payload",
    [
        {},
        {"error": {"code": "DefaultsNotSet"}},
        {"error": {"code": "InvalidRequest"}},
        {"error": {"code": "Forbidden", "innererror": {"code": "DefaultsNotSet"}}},
        {"error": {"code": "InvalidRequest", "innererror": {"code": "DeploymentIdNotFound"}}},
        {"error": {"code": "InvalidRequest", "message": "DefaultsNotSet " + PRIVATE}},
        {"error": {"code": "InvalidRequest", "innererror": {"code": "defaultsnotset"}}},
        {
            "error": {
                "code": "InvalidRequest",
                "innererror": {"code": "DefaultsNotSet"},
                "details": [{"code": "Forbidden"}],
            }
        },
        {
            "error": {
                "code": "InvalidRequest",
                "innererror": {"code": "DefaultsNotSet", "innererror": {"code": "Forbidden"}},
            }
        },
        {"error": ["InvalidRequest", "DefaultsNotSet"]},
        [],
        None,
    ],
)
def test_other_defaults_400_errors_never_become_empty_defaults(harness, capsys, payload):
    responses = configuration_responses(harness)
    set_error_response(responses[2], payload)
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    diagnostic = assert_sanitized(caught, capsys)
    assert "defaults GET" in diagnostic
    assert "HTTP 400" in diagnostic
    assert len(harness.calls) == 3
    assert_read_only(harness)


@pytest.mark.parametrize("status", [302, 401, 403, 404, 429, 500])
def test_defaults_not_set_payload_requires_http_400(harness, capsys, status):
    responses = configuration_responses(harness)
    set_error_response(responses[2], defaults_not_set_payload(), status=status)
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    assert f"HTTP {status}" in assert_sanitized(caught, capsys)
    responses[2].json.assert_not_called()
    assert len(harness.calls) == 3
    assert_read_only(harness)


@pytest.mark.parametrize("fault", ["malformed-json", "oversized", "empty"])
def test_missing_defaults_error_body_must_be_valid_and_bounded(harness, capsys, fault):
    responses = configuration_responses(harness)
    set_error_response(responses[2], defaults_not_set_payload())
    if fault == "malformed-json":
        responses[2].json.side_effect = ValueError(PRIVATE)
    elif fault == "oversized":
        responses[2].content = b"x" * (16384 + 1)
    else:
        responses[2].content = b""
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    assert "defaults GET" in assert_sanitized(caught, capsys)
    assert len(harness.calls) == 3
    if fault != "malformed-json":
        responses[2].json.assert_not_called()
    assert_read_only(harness)


@pytest.mark.parametrize("stage", ["post", "poll"])
def test_defaults_not_set_is_never_an_analysis_success(harness, capsys, stage):
    configuration_responses(harness)
    probe_responses(harness, [successful_result()])
    path = ANALYZE if stage == "post" else RESULT
    response = harness.routes[
        ("POST" if stage == "post" else "GET", harness.config["FoundryEndpoint"] + path)
    ][0]
    set_error_response(response, defaults_not_set_payload())
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    diagnostic = assert_sanitized(caught, capsys)
    assert "HTTP 400" in diagnostic
    assert_one_probe(harness)
    response.json.assert_not_called()
    assert len(harness.calls) == (5 if stage == "post" else 6)


def test_conflicting_defaults_fail_closed_without_mutation_or_probe(harness, capsys):
    configuration_responses(
        harness, defaults={"modelDeployments": {harness.config["DescriptionModel"]: PRIVATE}}
    )
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    assert "mapping conflicts" in assert_sanitized(caught, capsys)
    assert len(harness.calls) == 3
    assert_read_only(harness)


@pytest.mark.parametrize("subdomain", [None, "other-" + PRIVATE])
def test_arm_account_must_match_cu_endpoint_before_deployment_or_probe(harness, capsys, subdomain):
    account, *_ = configuration_responses(harness)
    account.json.return_value["properties"]["customSubDomainName"] = subdomain
    harness.payloads[0] = (account.json.return_value, copy.deepcopy(account.json.return_value))
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    assert "do not match" in assert_sanitized(caught, capsys)
    assert len(harness.calls) == 1
    assert_read_only(harness)


@pytest.mark.parametrize(
    "target,path,value",
    [
        (0, ("provisioningState",), "Failed"),
        (0, ("provisioningState",), None),
        (1, ("provisioningState",), "Creating"),
        (1, ("provisioningState",), None),
        (1, ("model", "format"), "NotOpenAI"),
        (1, ("model", "format"), None),
        (1, ("model", "name"), PRIVATE),
        (1, ("model", "name"), None),
        (1, ("model", "version"), "1900-01-01"),
        (1, ("model", "version"), None),
    ],
)
def test_arm_readiness_and_exact_model_format_name_version_are_mandatory(
    harness, capsys, target, path, value
):
    responses = configuration_responses(harness)
    body = responses[target].json.return_value
    properties = body["properties"]
    for key in path[:-1]:
        properties = properties[key]
    properties[path[-1]] = value
    harness.payloads[target] = (body, copy.deepcopy(body))
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    assert "not ready or does not match" in assert_sanitized(caught, capsys)
    assert len(harness.calls) == 2
    assert_read_only(harness)


@pytest.mark.parametrize(
    "analyzer",
    [
        {},
        {"supportedModels": {}},
        {"supportedModels": {"completion": []}},
        {"supportedModels": {"completion": [PRIVATE]}},
        {"supportedModels": {"embedding": ["gpt-4.1-mini"]}},
    ],
)
def test_configured_model_must_be_listed_for_completion_before_probe(harness, capsys, analyzer):
    configuration_responses(harness, analyzer=analyzer)
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    assert "supported" in assert_sanitized(caught, capsys)
    assert len(harness.calls) == 4
    assert_read_only(harness)


@pytest.mark.parametrize(
    "endpoint",
    [
        "http://cu-readiness.services.ai.azure.com",
        "https://cu-readiness.services.ai.azure.com.untrusted.example",
        "https://user@cu-readiness.services.ai.azure.com",
        "https://cu-readiness.services.ai.azure.com:443",
        "https://cu-readiness.services.ai.azure.com/path",
        "https://cu-readiness.services.ai.azure.com?token=" + PRIVATE,
        "https://cu-readiness.services.ai.azure.com#" + PRIVATE,
    ],
)
def test_untrusted_endpoints_are_rejected_before_token_or_http(harness, capsys, endpoint):
    harness.config["FoundryEndpoint"] = endpoint
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check()
    assert_sanitized(caught, capsys)
    harness.credential.get_token.assert_not_called()
    assert not harness.calls


@pytest.mark.parametrize(
    "scope",
    [
        ACCOUNT.replace(SUBSCRIPTION, "fedcba98-7654-4321-abcd-0123456789ab"),
        ACCOUNT.replace(SUBSCRIPTION, "not-a-guid"),
        ACCOUNT.replace("Microsoft.CognitiveServices", "Microsoft.Storage"),
        ACCOUNT.replace("/accounts/", "/deployments/"),
        ACCOUNT + "/deployments/" + PRIVATE,
        ACCOUNT + "?token=" + PRIVATE,
        ARM + ACCOUNT,
    ],
)
def test_untrusted_arm_scope_or_subscription_mismatch_never_requests_a_token(
    harness, capsys, scope
):
    harness.config["FoundryResourceId"] = scope
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check()
    assert_sanitized(caught, capsys)
    harness.credential.get_token.assert_not_called()
    assert not harness.calls


@pytest.mark.parametrize(
    "key", ["DescriptionDeployment", "DescriptionModel", "DescriptionModelVersion"]
)
@pytest.mark.parametrize("value", ["", "../" + PRIVATE, "version\n", "a" * 129])
def test_invalid_model_configuration_fails_before_token_or_http(harness, capsys, key, value):
    harness.config[key] = value
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check()
    assert_sanitized(caught, capsys)
    harness.credential.get_token.assert_not_called()
    assert not harness.calls


@pytest.mark.parametrize("stage", range(4), ids=["account", "deployment", "defaults", "analyzer"])
@pytest.mark.parametrize("status", [302, 403, 404, 500])
def test_configuration_http_errors_are_mandatory_sanitized_and_not_retried(
    harness, capsys, stage, status
):
    response = configuration_responses(harness)[stage]
    response.status_code = status
    response.headers = {"Location": UNTRUSTED_URL}
    response.json.return_value = {"error": {"code": "Forbidden", "message": PRIVATE}}
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    assert f"HTTP {status}" in assert_sanitized(caught, capsys)
    response.json.assert_not_called()
    assert len(harness.calls) == stage + 1
    assert_read_only(harness)


def test_opted_in_probe_posts_one_base64_png_with_explicit_model_and_prebuilt_alias(
    harness, capsys
):
    configuration_responses(harness)
    probe_responses(harness, [{"status": "NotStarted"}, {"status": "Running"}, successful_result()])
    harness.check(probe=True)
    body = assert_one_probe(harness)
    assert set(body) == {"inputs", "modelDeployments"}
    assert body["modelDeployments"] == {
        harness.config["DescriptionModel"]: harness.config["DescriptionDeployment"],
        "prebuilt-analyzer-completion-mini": harness.config["DescriptionDeployment"],
    }
    assert len(body["inputs"]) == 1
    assert set(body["inputs"][0]) == {"data", "mimeType"}
    assert body["inputs"][0]["mimeType"] == "image/png"
    assert_synthetic_png(body["inputs"][0]["data"])
    assert [(method, url) for method, url, _ in harness.calls[5:]] == [
        ("GET", harness.config["FoundryEndpoint"] + RESULT)
    ] * 3
    assert [call.args for call in harness.sleep.call_args_list] == [(2,), (2,)]
    output = capsys.readouterr()
    assert "synthetic CU probe passed" in output.out
    assert "readiness passed" in output.out
    assert PRIVATE not in output.out + output.err


@pytest.mark.parametrize(
    "submission",
    [
        {"operationLocation": UNTRUSTED_URL},
        {"id": None},
        {"id": 123},
        {"id": {"url": UNTRUSTED_URL}},
        {"id": UNTRUSTED_URL},
        {"id": OPERATION + "/" + PRIVATE},
        {"id": OPERATION + "?token=" + PRIVATE},
        {"id": OPERATION + "\n"},
        {"id": "g" * 36},
        {"id": OPERATION[:-1]},
    ],
)
def test_invalid_operation_id_never_follows_service_urls_or_replays_analysis(
    harness, capsys, submission
):
    configuration_responses(harness)
    probe_responses(harness, [], submission=submission)
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    assert "operation identifier" in assert_sanitized(caught, capsys)
    assert_one_probe(harness)
    assert len(harness.calls) == 5
    harness.sleep.assert_not_called()


@pytest.mark.parametrize("status", ["Running", "NotStarted"])
def test_pending_probe_has_bounded_polls_and_a_monotonic_deadline_without_real_sleep(
    harness, status
):
    configuration_responses(harness)
    probe_responses(harness, [{"status": status}] * 61)
    with pytest.raises(CU["IngestionError"], match="timed out"):
        harness.check(probe=True)
    assert_one_probe(harness)
    assert len(harness.calls[5:]) == 61
    assert all(url == harness.config["FoundryEndpoint"] + RESULT for _, url, _ in harness.calls[5:])
    assert [call.args for call in harness.sleep.call_args_list] == [(2,)] * 60
    assert harness.now == 10_120.0
    assert harness.monotonic.call_count == 62


@pytest.mark.parametrize("status", ["Failed", "Canceled", "Unknown", "succeeded", None])
def test_terminal_probe_failures_emit_only_allowlisted_codes_and_never_replay(
    harness, capsys, status
):
    configuration_responses(harness)
    probe_responses(
        harness,
        [
            {
                "status": status,
                "error": {
                    "code": "DeploymentIdNotFound",
                    "message": PRIVATE,
                    "target": UNTRUSTED_URL,
                    "innererror": {"code": "ModelNotSupported", "message": PRIVATE},
                    "details": [{"code": PRIVATE}, {"code": "DeploymentIdNotFound"}],
                },
            }
        ],
    )
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    diagnostic = assert_sanitized(caught, capsys)
    assert "codes=DeploymentIdNotFound,ModelNotSupported; no replay" in diagnostic
    assert_one_probe(harness)
    assert len(harness.calls) == 6
    harness.sleep.assert_not_called()


@pytest.mark.parametrize(
    "result",
    [
        {
            "warnings": [{"code": PRIVATE, "message": PRIVATE}],
            "contents": [{"fields": {"Summary": {"valueString": "Otherwise successful"}}}],
        },
        {},
        {"contents": []},
        {"contents": [{}]},
        {"contents": [{"fields": {}}]},
        {"contents": [{"fields": {"Summary": {}}}]},
        {"contents": [{"fields": {"Summary": {"valueString": ""}}}]},
        {"contents": [{"fields": {"Summary": {"valueString": None}}}]},
    ],
    ids=[
        "warnings",
        "missing-result-fields",
        "empty-contents",
        "missing-fields",
        "no-summary",
        "no-summary-value",
        "empty-summary",
        "null-summary",
    ],
)
def test_success_with_warnings_or_without_generated_summary_fails_closed(harness, capsys, result):
    configuration_responses(harness)
    probe_responses(harness, [{"status": "Succeeded", "result": result}])
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    assert "warnings or no generated summary" in assert_sanitized(caught, capsys)
    assert_one_probe(harness)
    assert len(harness.calls) == 6
    harness.sleep.assert_not_called()


@pytest.mark.parametrize("stage", ["post", "poll"])
def test_probe_http_failures_suppress_private_bodies_and_do_not_replay(harness, capsys, stage):
    configuration_responses(harness)
    probe_responses(harness, [successful_result()])
    key = (
        ("POST", harness.config["FoundryEndpoint"] + ANALYZE)
        if stage == "post"
        else ("GET", harness.config["FoundryEndpoint"] + RESULT)
    )
    response = harness.routes[key][0]
    response.status_code = 403
    response.json.return_value = {"error": {"code": "Forbidden", "message": PRIVATE}}
    with pytest.raises(CU["IngestionError"]) as caught:
        harness.check(probe=True)
    assert "HTTP 403" in assert_sanitized(caught, capsys)
    response.json.assert_not_called()
    assert_one_probe(harness)
    assert len(harness.calls) == (5 if stage == "post" else 6)
    harness.sleep.assert_not_called()


@pytest.mark.parametrize("stage", ["credential", "request", "json"])
def test_session_closes_even_when_auth_transport_or_json_raises(harness, stage):
    account, *_ = configuration_responses(harness)
    error = RuntimeError("Offline injected failure")
    if stage == "credential":
        harness.credential.get_token.side_effect = error
    elif stage == "request":
        harness.routes["GET", ARM + ACCOUNT] = [error]
    else:
        account.json.side_effect = error
    with pytest.raises(RuntimeError) as caught:
        harness.check(probe=True)
    assert caught.value is error
    assert len(harness.calls) == (0 if stage == "credential" else 1)
    assert_read_only(harness)


@pytest.mark.parametrize("code", sorted(KNOWN_CODES))
def test_error_codes_allowlist_recognizes_nested_codes_without_disclosing_private_details(code):
    error = {
        "code": PRIVATE,
        "message": PRIVATE,
        "target": UNTRUSTED_URL,
        "innererror": {"code": code},
        "details": [{"code": code, "message": PRIVATE}],
    }
    original = copy.deepcopy(error)
    assert CU["error_codes"](error) == [code]
    assert error == original


def test_error_codes_are_sorted_deduplicated_and_sanitized():
    error = {
        "code": PRIVATE,
        "message": PRIVATE,
        "details": [{"code": code} for code in sorted(KNOWN_CODES, reverse=True)] * 2,
        "target": UNTRUSTED_URL,
    }
    codes = CU["error_codes"](error)
    assert codes == sorted(KNOWN_CODES)
    assert PRIVATE not in ",".join(codes)


@pytest.mark.parametrize(
    "error",
    [
        None,
        {},
        {"code": PRIVATE, "message": PRIVATE, "target": UNTRUSTED_URL},
        {"code": "xForbidden"},
        {"code": "ForbiddenSuffix"},
        {"code": "ModelNotSupportedSuffix"},
        {"code": "DeploymentIdNotFound_Extra"},
    ],
)
def test_unknown_codes_and_allowlist_substrings_are_not_disclosed(error):
    assert CU["error_codes"](error) == []
