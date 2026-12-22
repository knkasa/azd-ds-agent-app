import copy
import json
import runpy
from datetime import UTC, datetime, timedelta
from io import BytesIO
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import pytest
from azure.core.credentials import AccessToken
from azure.core.exceptions import HttpResponseError, ServiceRequestError, ServiceResponseError
from azure.core.pipeline.transport import HttpResponse, HttpTransport
from azure.storage.blob import BlobServiceClient, ContentSettings
from pypdf import PdfReader, PdfWriter
from pypdf.errors import PdfReadError
from pypdf.generic import DecodedStreamObject, NameObject

ROOT = Path(__file__).resolve().parents[3]
CU = runpy.run_path(str(ROOT / "scripts/search/cu_pages.py"))


@pytest.fixture
def sections():
    return [
        {
            "chunk_id": "first",
            "ordinal": 0,
            "page_number": 1,
            "page_number_end": 1,
            "content": '# Source\n\n<table><tr><td rowspan="2">20%</td></tr></table>\n\n'
            "![The diagram routes review to a person.](figures/0)",
        }
    ]


def record(sections, **overrides):
    arguments = dict(
        sections=sections,
        url="https://source.blob.core.windows.net/pdfs/original.pdf",
        title="original.pdf",
        category="manuals",
        page=7,
    )
    return CU["page_record"](**(arguments | overrides))


def test_original_citation_and_full_markdown_are_preserved(sections):
    original = copy.deepcopy(sections)
    result = record(sections)
    assert result["page_number"] == result["page_number_end"] == 7
    assert result["title"] == "original.pdf"
    assert result["url"].endswith("/original.pdf")
    assert result["category"] == "manuals"
    assert result["content"] == sections[0]["content"]
    assert sections == original


def test_sections_rejoin_in_cu_order_without_inserting_or_losing_characters(sections):
    text = sections[0]["content"]
    sections.append(sections[0] | {"chunk_id": "second", "ordinal": 1, "content": text[30:]})
    sections[0]["content"] = text[:30]
    assert record(list(reversed(sections)))["content"] == text


def test_stable_page_keys_and_separate_document_identity(sections):
    first = record(sections)
    assert first == record(sections)
    other_page = record(sections, page=8)
    assert first["parent_id"] == other_page["parent_id"]
    assert first["chunk_id"] != other_page["chunk_id"]
    other_document = record(sections, url="https://source.blob.core.windows.net/other/original.pdf")
    assert first["parent_id"] != other_document["parent_id"]


@pytest.mark.parametrize("page", [0, -1, True, 1.5, "1"])
def test_invalid_original_page_is_rejected(sections, page):
    with pytest.raises(ValueError):
        record(sections, page=page)


@pytest.mark.parametrize("fault", ["range", "empty", "ordinal", "duplicate", "gap", "missing"])
def test_ambiguous_or_incomplete_cu_results_are_rejected(sections, fault):
    if fault == "range":
        sections[0]["page_number_end"] = 2
    elif fault == "empty":
        sections[0]["content"] = " "
    elif fault == "ordinal":
        sections[0]["ordinal"] = True
    elif fault == "duplicate":
        sections.append(copy.deepcopy(sections[0]))
    elif fault == "gap":
        sections[0]["ordinal"] = 1
    else:
        sections.clear()
    with pytest.raises(ValueError):
        record(sections)


def test_manifest_requires_exact_page_coverage_and_no_unknown_inputs(sections):
    source = dict(url="https://original.test/a.pdf", title="a.pdf", category="manuals", page=1)
    manifest = {
        "https://work.test/page1.pdf": source,
        "https://work.test/page2.pdf": source | {"page": 2},
    }
    chunks = [
        sections[0] | {"url": url, "chunk_id": str(number)} for number, url in enumerate(manifest)
    ]
    result = CU["assemble_pages"](manifest, chunks)
    assert [row["page_number"] for row in result] == [1, 2]
    with pytest.raises(ValueError):
        CU["assemble_pages"](manifest, chunks[:1])
    with pytest.raises(ValueError):
        CU["assemble_pages"](manifest, chunks + [chunks[0]])
    with pytest.raises(ValueError):
        CU["assemble_pages"](manifest, [chunks[0] | {"url": "https://unknown.test/a.pdf"}])
    with pytest.raises(ValueError):
        CU["assemble_pages"]({url: source for url in manifest}, chunks)


def pdf_bytes(*, encrypted=False):
    writer = PdfWriter()
    for number in range(2):
        page = writer.add_blank_page(width=200 + number, height=300 + number)
        stream = DecodedStreamObject()
        stream.set_data(f"BT /F1 12 Tf (physical-{number + 1}) Tj ET".encode())
        page[NameObject("/Contents")] = stream
        if number:
            page.rotate(90)
    if encrypted:
        writer.encrypt("not-a-real-password")
    buffer = BytesIO()
    writer.write(buffer)
    return buffer.getvalue()


def test_pdf_split_preserves_physical_order_geometry_rotation_and_content_streams():
    original = PdfReader(BytesIO(pdf_bytes()))
    pages = list(CU["split_pdf"](pdf_bytes()))
    assert [number for number, _ in pages] == [1, 2]
    for number, binary in pages:
        reader = PdfReader(BytesIO(binary))
        assert len(reader.pages) == 1
        page = reader.pages[0]
        source = original.pages[number - 1]
        assert page.mediabox == source.mediabox
        assert page.rotation == source.rotation
        assert page.get_contents().get_data() == source.get_contents().get_data()


@pytest.mark.parametrize("binary", [b"not a PDF", pdf_bytes(encrypted=True)])
def test_invalid_and_encrypted_pdfs_fail_before_upload(binary):
    with pytest.raises((PdfReadError, ValueError)):
        list(CU["split_pdf"](binary))


@pytest.mark.parametrize(
    "endpoint",
    [
        "http://test.search.windows.net",
        "https://test.search.windows.net.evil.test",
        "https://test.search.windows.net/?token=private",
        "https://user@test.search.windows.net",
    ],
)
def test_search_credentials_are_never_sent_to_untrusted_endpoints(endpoint):
    with pytest.raises(CU["IngestionError"]):
        CU["SearchAPI"](endpoint, None)


def test_search_scan_paginates_and_rejects_count_drift_and_duplicate_keys():
    class API:
        drift = False
        duplicate = False

        def request(self, method, path, body):
            start = body["skip"]
            rows = [{"chunk_id": str(number)} for number in range(start, min(start + 1000, 1001))]
            if start and self.duplicate:
                rows[0]["chunk_id"] = "0"
            return {"@odata.count": 1002 if start and self.drift else 1001, "value": rows}

    api = API()
    assert len(CU["scan_index"](api, "work")) == 1001
    api.drift = True
    with pytest.raises(CU["IngestionError"]):
        CU["scan_index"](api, "work")
    api.drift, api.duplicate = False, True
    with pytest.raises(CU["IngestionError"]):
        CU["scan_index"](api, "work")


@pytest.mark.parametrize("fault", ["failed", "warnings", "errors", "itemsFailed"])
def test_indexer_partial_results_never_allow_publication(fault):
    start = datetime.now(UTC)
    result = {"status": "success", "itemsProcessed": 2, "startTime": start.isoformat()}
    if fault == "failed":
        result["status"] = "transientFailure"
    else:
        result[fault] = [{"message": "private"}] if fault in ("warnings", "errors") else 1

    class API:
        def request(self, *args):
            return {"lastResult": result}

    with pytest.raises(CU["IngestionError"]):
        CU["wait_indexer"](API(), "work", 2, 0, not_before=start)


def test_readback_verifies_every_page_content_and_original_citation(sections):
    expected = record(sections)

    class API:
        rows = [expected | {"@search.score": 1}]

        def request(self, *args):
            return {"@odata.count": len(self.rows), "value": self.rows}

    api = API()
    CU["verify_records"](api, "final", [expected])
    api.rows = [expected | {"page_number": 1}]
    with pytest.raises(CU["IngestionError"]):
        CU["verify_records"](api, "final", [expected])


def execution(start, *, status="success", processed=1, **fields):
    return {
        "startTime": start.isoformat(),
        "status": status,
        "itemsProcessed": processed,
        "itemsFailed": 0,
        "errors": [],
        "warnings": [],
    } | fields


@pytest.mark.parametrize("old_status", ["success", "transientFailure"])
def test_fresh_incremental_completion_ignores_stale_history(old_status):
    start = datetime.now(UTC)
    old = execution(start - timedelta(hours=1), status=old_status, processed=139)
    fresh = execution(start + timedelta(seconds=1), processed=69)
    api = SimpleNamespace(request=lambda *args: {"lastResult": fresh, "executionHistory": [old]})
    result = CU["wait_indexer"](api, "work", 139, 0, not_before=start)
    assert result["itemsProcessed"] == 69


@pytest.mark.parametrize("status", ["success", "transientFailure", "reset", "inProgress"])
def test_stale_execution_never_proves_current_completion(status):
    start = datetime.now(UTC)
    old = execution(start - timedelta(hours=1), status=status, processed=139)
    api = SimpleNamespace(request=lambda *args: {"lastResult": old})
    with pytest.raises(CU["IngestionError"], match="fresh clean"):
        CU["wait_indexer"](api, "work", 139, 0, not_before=start)


def test_clock_skew_requires_observed_new_inprogress_before_terminal(monkeypatch):
    start = datetime.now(UTC)
    skewed = start - timedelta(seconds=2)
    snapshots = iter(
        [
            {"lastResult": execution(skewed, status="inProgress")},
            {"lastResult": execution(skewed)},
        ]
    )
    monkeypatch.setattr(CU["time"], "sleep", Mock())
    result = CU["wait_indexer"](
        SimpleNamespace(request=lambda *args: next(snapshots)),
        "work",
        139,
        100,
        not_before=start,
        previous_start=start - timedelta(hours=1),
    )
    assert result["itemsProcessed"] == 1
    with pytest.raises(CU["IngestionError"], match="fresh clean"):
        CU["wait_indexer"](
            SimpleNamespace(request=lambda *args: {"lastResult": execution(skewed)}),
            "work",
            139,
            0,
            not_before=start,
        )


def test_new_inprogress_does_not_accept_older_clean_terminal(monkeypatch):
    start = datetime.now(UTC)
    snapshots = iter(
        [
            {
                "lastResult": execution(start + timedelta(seconds=2), status="inProgress"),
                "executionHistory": [execution(start + timedelta(seconds=1), processed=139)],
            },
            {
                "lastResult": execution(
                    start + timedelta(seconds=2), warnings=[{"message": "PRIVATE"}]
                )
            },
        ]
    )
    monkeypatch.setattr(CU["time"], "sleep", Mock())
    with pytest.raises(CU["IngestionError"], match="warnings"):
        CU["wait_indexer"](
            SimpleNamespace(request=lambda *args: next(snapshots)),
            "work",
            139,
            100,
            not_before=start,
        )


def test_split_fresh_failure_cannot_be_cleared_by_unrelated_success():
    start = datetime.now(UTC)
    bad = execution(start, status="transientFailure", errors=[{"code": "DeploymentIdNotFound"}])
    good = execution(start + timedelta(seconds=1), processed=69)
    api = SimpleNamespace(request=lambda *args: {"lastResult": good, "executionHistory": [bad]})
    with pytest.raises(CU["IngestionError"], match="Split executions"):
        CU["wait_indexer"](api, "work", 139, 0, not_before=start)


def test_observed_clock_skew_failure_is_not_hidden_by_partial_success(monkeypatch):
    start = datetime.now(UTC)
    skewed = start - timedelta(seconds=2)
    snapshots = iter(
        [
            {"lastResult": execution(skewed, status="inProgress")},
            {
                "lastResult": execution(start + timedelta(seconds=1)),
                "executionHistory": [
                    execution(
                        skewed, status="transientFailure", errors=[{"code": "InvalidRequest"}]
                    )
                ],
            },
        ]
    )
    monkeypatch.setattr(CU["time"], "sleep", Mock())
    with pytest.raises(CU["IngestionError"], match="Split executions"):
        CU["wait_indexer"](
            SimpleNamespace(request=lambda *args: next(snapshots)),
            "work",
            139,
            100,
            not_before=start,
        )


@pytest.mark.parametrize("fault", ["new-run", "warning", "reset"])
def test_verification_requires_same_clean_execution(fault):
    start = datetime.now(UTC)
    completion = {"startTime": start.isoformat()}
    run = execution(start)
    snapshot = {"lastResult": run}
    if fault == "new-run":
        run["startTime"] = (start + timedelta(seconds=1)).isoformat()
    elif fault == "warning":
        run["warnings"] = [{"message": "PRIVATE"}]
    else:
        snapshot["currentState"] = {"mode": "indexingResetDocs"}
    with pytest.raises(CU["IngestionError"], match="changed during verification"):
        CU["assert_completed_execution"](
            SimpleNamespace(request=lambda *args: snapshot),
            "work",
            completion,
        )


def test_search_creates_resources_conditionally_and_never_redirects_credentials():
    captured = {}

    class Session:
        def request(self, *args, **kwargs):
            captured.update(kwargs)
            return SimpleNamespace(status_code=201, content=b"{}", json=lambda: {})

    credential = SimpleNamespace(get_token=lambda scope: SimpleNamespace(token="private-sentinel"))
    api = CU["SearchAPI"]("https://test.search.windows.net", credential, timeout=17)
    api.session = Session()
    api.request("PUT", "indexes('new')", {"name": "new"})
    assert captured["headers"]["If-None-Match"] == "*"
    assert captured["allow_redirects"] is False
    assert captured["timeout"] == 17


def storage_permission_error(status=403, code="AuthorizationPermissionMismatch"):
    from azure.core.exceptions import HttpResponseError

    error = HttpResponseError("PRIVATE_SENTINEL")
    error.status_code = status
    error.error_code = code
    return error


@pytest.mark.parametrize("failures", [0, 1, 5])
def test_new_container_blob_write_waits_for_scoped_permission(monkeypatch, failures):
    upload = Mock(side_effect=[storage_permission_error() for _ in range(failures)] + [None])
    blob = SimpleNamespace(upload_blob=upload)
    sleep = Mock()
    monkeypatch.setattr(CU["time"], "sleep", sleep)
    settings = object()
    CU["upload_derived_blob"](blob, b"synthetic-page", content_settings=settings, provisioned=True)
    assert upload.call_count == failures + 1
    for call in upload.call_args_list:
        assert call.args == (b"synthetic-page",)
        assert call.kwargs == {
            "overwrite": False,
            "content_settings": settings,
            "retry_total": 0,
            "retry_connect": 0,
            "retry_read": 0,
            "retry_status": 0,
        }
    assert [call.args[0] for call in sleep.call_args_list] == [2, 4, 8, 16, 30][:failures]


def test_new_container_blob_write_stops_after_six_denials(monkeypatch, capsys):
    error = storage_permission_error()
    upload = Mock(side_effect=error)
    sleep = Mock()
    monkeypatch.setattr(CU["time"], "sleep", sleep)
    with pytest.raises(CU["IngestionError"]) as caught:
        CU["upload_derived_blob"](
            SimpleNamespace(upload_blob=upload),
            b"synthetic-page",
            content_settings=object(),
            provisioned=True,
        )
    assert upload.call_count == 6
    assert [call.args[0] for call in sleep.call_args_list] == [2, 4, 8, 16, 30]
    assert "permission" in str(caught.value).lower()
    assert "PRIVATE_SENTINEL" not in str(caught.value) + capsys.readouterr().out


@pytest.mark.parametrize(
    "status,code,provisioned",
    [
        (403, "AuthorizationPermissionMismatch", False),
        (403, "AuthenticationFailed", True),
        (403, "AuthorizationFailure", True),
        (401, "AuthenticationFailed", True),
        (409, "BlobAlreadyExists", True),
        (412, "ConditionNotMet", True),
        (413, "RequestBodyTooLarge", True),
        (500, "InternalError", True),
    ],
)
def test_blob_write_never_retries_unapproved_or_ambiguous_failures(
    monkeypatch, status, code, provisioned
):
    error = storage_permission_error(status, code)
    upload, sleep = Mock(side_effect=error), Mock()
    monkeypatch.setattr(CU["time"], "sleep", sleep)
    with pytest.raises(type(error)) as caught:
        CU["upload_derived_blob"](
            SimpleNamespace(upload_blob=upload),
            b"synthetic-page",
            content_settings=object(),
            provisioned=provisioned,
        )
    assert caught.value is error
    upload.assert_called_once()
    sleep.assert_not_called()


class RecordingBlobResponse(HttpResponse):
    def __init__(self, request, status, code, *, challenge):
        super().__init__(request, None)
        self.status_code = status
        self.reason = "Synthetic offline response"
        self.headers = {"Content-Type": "application/xml", "ETag": '"offline-etag"'}
        self.content_type = "application/xml"
        self._body = b""
        if code:
            self.headers["x-ms-error-code"] = code
            self._body = (
                f"<Error><Code>{code}</Code><Message>PRIVATE_SENTINEL</Message></Error>"
            ).encode()
        if challenge and status == 401:
            self.headers["WWW-Authenticate"] = (
                'Bearer authorization_uri="https://login.microsoftonline.com/'
                'offline-tenant/oauth2/authorize", '
                'resource_id="https://storage.azure.com"'
            )

    def body(self):
        return self._body


class RecordingBlobTransport(HttpTransport):
    """Exercise the installed SDK pipeline without replacing its retry/auth policies."""

    def __init__(self):
        self.outcomes = [(201, "")]
        self.requests = []
        self.sleeps = []
        self.challenge = False

    def open(self):
        pass

    def close(self):
        pass

    def __enter__(self):
        self.open()
        return self

    def __exit__(self, *args):
        self.close()

    def sleep(self, duration):
        self.sleeps.append(duration)

    def send(self, request, **kwargs):
        # Snapshot headers: the normal Bearer challenge updates the same request.
        self.requests.append(
            {
                "method": request.method,
                "url": request.url,
                "headers": {name.lower(): value for name, value in request.headers.items()},
                "body": request.body,
                "options": dict(kwargs),
            }
        )
        outcome = self.outcomes[min(len(self.requests) - 1, len(self.outcomes) - 1)]
        if isinstance(outcome, Exception):
            raise outcome
        status, code = outcome
        return RecordingBlobResponse(request, status, code, challenge=self.challenge)


@pytest.fixture
def sdk_blob(monkeypatch):
    class Credential:
        def __init__(self):
            self.calls = []

        def get_token(self, *scopes, **kwargs):
            self.calls.append((scopes, kwargs))
            return AccessToken(f"offline-token-{len(self.calls)}", 4102444800)

    credential, transport = Credential(), RecordingBlobTransport()
    with BlobServiceClient(
        "https://offline.blob.core.windows.net", credential=credential, transport=transport
    ) as storage:
        blob = storage.get_blob_client("derived", "pages/000001.pdf")
        # SDK child-client TransportWrapper forwards send, but not sleep. Record
        # its delays too, without replacing the real retry or Bearer policies.
        monkeypatch.setattr(blob._pipeline._transport, "sleep", transport.sleep)
        yield SimpleNamespace(
            blob=blob,
            transport=transport,
            credential=credential,
        )


@pytest.mark.parametrize("failure", ["500", "connect", "read"])
def test_sdk_transport_control_observes_default_failure_retries(sdk_blob, failure):
    outcome = {
        "500": (500, "InternalError"),
        "connect": ServiceRequestError("synthetic connection failure"),
        "read": ServiceResponseError("synthetic response failure"),
    }[failure]
    sdk_blob.transport.outcomes = [outcome]
    with pytest.raises(HttpResponseError if failure == "500" else type(outcome)):
        sdk_blob.blob.upload_blob(b"synthetic-page", overwrite=False)
    assert len(sdk_blob.transport.requests) == 4
    assert len(sdk_blob.transport.sleeps) == 3


@pytest.mark.parametrize("provisioned", [False, True])
@pytest.mark.parametrize(
    "outcome",
    [
        (403, "AuthorizationPermissionMismatch"),
        (403, "AuthenticationFailed"),
        (403, "AuthorizationFailure"),
        (401, "AuthenticationFailed"),
        (409, "BlobAlreadyExists"),
        (412, "ConditionNotMet"),
        (413, "RequestBodyTooLarge"),
        (429, "ServerBusy"),
        (500, "InternalError"),
        ServiceRequestError("synthetic connection failure"),
        ServiceResponseError("synthetic response failure"),
    ],
)
def test_helper_bounds_actual_sdk_failure_requests(monkeypatch, sdk_blob, provisioned, outcome):
    transport = sdk_blob.transport
    transport.outcomes = [outcome]
    sleep = Mock()
    monkeypatch.setattr(CU["time"], "sleep", sleep)
    scoped_denial = provisioned and outcome == (403, "AuthorizationPermissionMismatch")
    expected_error = CU["IngestionError"] if scoped_denial else HttpResponseError
    if isinstance(outcome, Exception):
        expected_error = type(outcome)
    with pytest.raises(expected_error) as caught:
        CU["upload_derived_blob"](
            sdk_blob.blob,
            b"synthetic-page",
            content_settings=ContentSettings(content_type="application/pdf"),
            provisioned=provisioned,
        )
    assert len(transport.requests) == (6 if scoped_denial else 1)
    assert not transport.sleeps
    assert [call.args[0] for call in sleep.call_args_list] == (
        [2, 4, 8, 16, 30] if scoped_denial else []
    )
    if isinstance(outcome, Exception):
        assert caught.value is outcome
    elif not scoped_denial:
        assert caught.value.status_code == outcome[0]
    else:
        assert "PRIVATE_SENTINEL" not in str(caught.value)
    for request in transport.requests:
        assert request["method"] == "PUT"
        assert request["url"] == sdk_blob.blob.url
        assert request["body"] == b"synthetic-page"
        assert request["headers"]["if-none-match"] == "*"
        assert request["headers"]["x-ms-blob-content-type"] == "application/pdf"
        assert request["headers"]["authorization"] == "Bearer offline-token-1"
        # The real StorageRetryPolicy consumes these; they must not leak to transport.
        assert (
            not {"retry_total", "retry_connect", "retry_read", "retry_status"}
            & request["options"].keys()
        )


@pytest.mark.parametrize("failures", [0, 1, 5])
def test_helper_sdk_scoped_denials_then_success(monkeypatch, sdk_blob, failures):
    sdk_blob.transport.outcomes = [(403, "AuthorizationPermissionMismatch")] * failures + [
        (201, "")
    ]
    sleep = Mock()
    monkeypatch.setattr(CU["time"], "sleep", sleep)
    CU["upload_derived_blob"](
        sdk_blob.blob,
        b"synthetic-page",
        content_settings=ContentSettings(content_type="application/pdf"),
        provisioned=True,
    )
    assert len(sdk_blob.transport.requests) == failures + 1
    assert not sdk_blob.transport.sleeps
    assert [call.args[0] for call in sleep.call_args_list] == [2, 4, 8, 16, 30][:failures]
    # Upload-local options do not change the client defaults or replace its credential.
    assert sdk_blob.blob._config.retry_policy.total_retries == 3
    assert len(sdk_blob.credential.calls) == 1


@pytest.mark.parametrize(
    "outcome",
    [
        (201, ""),
        (401, "AuthenticationFailed"),
        (403, "AuthorizationPermissionMismatch"),
        (500, "InternalError"),
        ServiceRequestError("synthetic connection failure"),
        ServiceResponseError("synthetic response failure"),
    ],
)
def test_helper_preserves_sdk_bearer_challenge_without_failure_replay(
    monkeypatch, sdk_blob, outcome
):
    transport = sdk_blob.transport
    transport.challenge = True
    transport.outcomes = [(401, "AuthenticationFailed"), outcome]
    sleep = Mock()
    monkeypatch.setattr(CU["time"], "sleep", sleep)

    def upload():
        CU["upload_derived_blob"](
            sdk_blob.blob,
            b"synthetic-page",
            content_settings=ContentSettings(content_type="application/pdf"),
            provisioned=False,
        )

    if outcome == (201, ""):
        upload()
    else:
        with pytest.raises(type(outcome) if isinstance(outcome, Exception) else HttpResponseError):
            upload()
    assert len(transport.requests) == 2
    assert not transport.sleeps
    sleep.assert_not_called()
    assert [call[0] for call in sdk_blob.credential.calls] == [
        ("https://storage.azure.com/.default",),
        ("https://storage.azure.com/.default",),
    ]
    assert sdk_blob.credential.calls[1][1]["tenant_id"] == "offline-tenant"
    assert [request["headers"]["authorization"] for request in transport.requests] == [
        "Bearer offline-token-1",
        "Bearer offline-token-2",
    ]
    assert all(request["headers"]["if-none-match"] == "*" for request in transport.requests)


@pytest.mark.parametrize(
    "fault",
    [
        None,
        "exists",
        "source",
        "warnings",
        "embedding",
        "preflight",
        "provisioned",
        "unowned",
        "provisioned-write-403",
        "provisioned-write-denied",
    ],
)
def test_complete_ingestion_and_fail_closed_publication(monkeypatch, tmp_path, fault):
    import azure.identity
    import azure.storage.blob
    from azure.core.exceptions import ResourceNotFoundError

    binary = pdf_bytes()
    source_path = tmp_path / "source.pdf"
    source_path.write_bytes(binary)
    uploads, writes, final, assembled = [], [], [], []
    write_attempts, search_mutations, search_posts = [], [], []
    run_starts = {}
    sleep = Mock()
    monkeypatch.setattr(CU["time"], "sleep", sleep)

    class Blob:
        def __init__(self, url):
            self.url = url

        def get_blob_properties(self):
            return SimpleNamespace(etag="unchanged")

        def download_blob(self):
            return SimpleNamespace(readall=lambda: b"different" if fault == "source" else binary)

        def upload_blob(self, data, **kwargs):
            assert kwargs["overwrite"] is False
            assert all(
                kwargs[name] == 0
                for name in ("retry_total", "retry_connect", "retry_read", "retry_status")
            )
            write_attempts.append(self.url)
            if fault == "provisioned-write-denied" or (
                fault == "provisioned-write-403" and len(write_attempts) == 1
            ):
                raise storage_permission_error()
            if kwargs["content_settings"].content_type == "application/pdf":
                assert len(PdfReader(BytesIO(data)).pages) == 1
                uploads.append(self.url)
            else:
                row = json.loads(data)
                assert type(row["page_number"]) is int
                assert row["page_number"] == row["page_number_end"]
                assembled.append(row)

    class Container:
        def get_container_properties(self):
            if fault in (
                "provisioned",
                "unowned",
                "provisioned-write-403",
                "provisioned-write-denied",
            ):
                return SimpleNamespace(
                    metadata={"rag_page_index": "other" if fault == "unowned" else "new-pages"},
                    public_access=None,
                )
            raise ResourceNotFoundError("missing")

        def create_container(self, **kwargs):
            assert kwargs["public_access"] is None
            writes.append("container")

        def get_blob_client(self, name):
            return Blob("https://source.blob.core.windows.net/derived/" + name)

    class Storage:
        def get_container_client(self, name):
            return Container()

        def get_blob_client(self, container, key):
            assert container == "original"
            return Blob("https://source.blob.core.windows.net/original/source.pdf")

    class API:
        def request(self, method, path, body=None, accepted=()):
            if method in ("PUT", "PATCH", "DELETE"):
                search_mutations.append((method, path))
            if method == "POST":
                search_posts.append(path)
            if method == "GET" and path.endswith("/search.status"):
                if not any(f"('{name}')" in path for name in writes):
                    return None
                return {
                    "lastResult": {
                        "startTime": run_starts[path.split("'")[1]],
                        "status": "transientFailure"
                        if fault == "embedding" and "embed-indexer" in path
                        else "success",
                        "itemsProcessed": len(uploads),
                        "warnings": [{"code": "partial"}] if fault == "warnings" else [],
                    }
                }
            if method == "GET":
                return {"name": "existing"} if fault == "exists" else None
            if method == "PUT":
                writes.append(body["name"])
                run_starts[body["name"]] = (datetime.now(UTC) + timedelta(seconds=1)).isoformat()
                if body["name"] == "embed-indexer" and fault != "embedding":
                    final.extend(assembled)
                return {}
            if path.endswith("/docs/search.post.search"):
                if "work" in path:
                    rows = [
                        {
                            "chunk_id": str(number),
                            "url": url,
                            "ordinal": 0,
                            "page_number": 1,
                            "page_number_end": 1,
                            "content": "full page " + str(number),
                        }
                        for number, url in enumerate(uploads)
                    ]
                else:
                    rows = final
                return {"@odata.count": len(rows), "value": rows}
            assert path.endswith("/search.run")
            return None

    monkeypatch.setattr(azure.identity, "AzureCliCredential", lambda **kwargs: object())
    monkeypatch.setattr(azure.storage.blob, "BlobServiceClient", lambda *args, **kwargs: Storage())
    monkeypatch.setitem(CU["run_ingestion"].__globals__, "SearchAPI", lambda *args: API())
    monkeypatch.setitem(
        CU["run_ingestion"].__globals__,
        "CUReadiness",
        lambda *args: SimpleNamespace(check=lambda **kwargs: None),
    )
    config = {
        "Plan": {
            "IndexName": "new-pages",
            "Index": {"name": "new-pages"},
            "WorkIndexName": "work",
            "WorkIndex": {"name": "work"},
            "ContainerName": "derived",
            "DataSource": {"name": "source"},
            "Skillset": {"name": "skills"},
            "Indexer": {"name": "indexer"},
            "EmbeddingDataSource": {"name": "json-source"},
            "EmbeddingSkillset": {"name": "embedding-skills"},
            "EmbeddingIndexer": {"name": "embed-indexer"},
        },
        "SubscriptionId": "test",
        "SearchEndpoint": "unused",
        "StorageEndpoint": "unused",
        "SourceContainer": "original",
        "Sources": [{"Path": str(source_path), "Key": "source.pdf", "Category": "manuals"}],
        "TimeoutSeconds": 0,
        "RequestTimeoutSeconds": 5,
        "ReportPath": str(tmp_path / "report.json"),
    }
    if fault in ("provisioned", "unowned", "provisioned-write-403", "provisioned-write-denied"):
        config["ProvisionPageContainer"] = True
    if fault == "preflight":
        config["ProvisionPageContainer"] = True
        CU["run_ingestion"](config, preflight_only=True)
        assert not uploads and not writes and not final
    elif fault and fault not in ("provisioned", "provisioned-write-403"):
        with pytest.raises(RuntimeError):
            CU["run_ingestion"](config)
        assert ("new-pages" in writes) == (fault == "embedding")
        assert not final
        assert not (tmp_path / "report.json").exists()
        if fault in ("exists", "source", "unowned"):
            assert not uploads and not writes
        if fault == "provisioned-write-denied":
            assert not uploads and not writes and not assembled
            assert not search_mutations and not search_posts
            assert len(write_attempts) == 6
            assert len(set(write_attempts)) == 1
            assert [call.args[0] for call in sleep.call_args_list] == [2, 4, 8, 16, 30]
    else:
        CU["run_ingestion"](config)
        assert [row["page_number"] for row in final] == [1, 2]
        assert all(row["url"].endswith("/original/source.pdf") for row in final)
        assert (tmp_path / "report.json").exists()
        assert len(search_mutations) == 8
        assert len(search_posts) == 2
        assert not [path for path in search_posts if path.endswith("/search.run")]
        if fault == "provisioned-write-403":
            assert write_attempts[0] == write_attempts[1]
            sleep.assert_called_once_with(2)
