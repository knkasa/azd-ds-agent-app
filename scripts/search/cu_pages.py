"""Physical-page CU ingestion; source PDFs and application citations remain unchanged."""

import hashlib
import json
import re
import struct
import sys
import time
import zlib
from base64 import b64encode
from datetime import UTC, datetime, timedelta
from io import BytesIO
from pathlib import Path
from urllib.parse import urlsplit


def split_pdf(pdf: bytes):
    from pypdf import PdfReader, PdfWriter

    reader = PdfReader(BytesIO(pdf), strict=True)
    if reader.is_encrypted or not reader.pages:
        raise ValueError("An unencrypted PDF with physical pages is required")
    for number, page in enumerate(reader.pages, start=1):
        writer = PdfWriter()
        writer.add_page(page)
        output = BytesIO()
        writer.write(output)
        yield number, output.getvalue()


def page_markdown(sections: list[dict]) -> str:
    if not sections:
        raise ValueError("Missing CU page; physical pages are never skipped")
    for section in sections:
        if (
            section.get("page_number") != 1
            or section.get("page_number_end") != 1
            or type(section.get("ordinal")) is not int
            or not isinstance(section.get("content"), str)
            or not section["content"].strip()
        ):
            raise ValueError("CU sections must belong to one nonempty physical PDF page")
    ordered = sorted(sections, key=lambda section: section["ordinal"])
    if [section["ordinal"] for section in ordered] != list(range(len(ordered))):
        raise ValueError("CU section ordinals are duplicated, missing or invalid")
    return "".join(section["content"] for section in ordered)


def page_record(*, sections: list[dict], url: str, title: str, category: str, page: int) -> dict:
    if type(page) is not int or page < 1:
        raise ValueError("Original physical page number must be a positive integer")
    if not all(isinstance(value, str) and value.strip() for value in (url, title, category)):
        raise ValueError("Original document URL, title and category are required")
    parent = hashlib.sha256(url.encode("utf-8")).hexdigest()
    return {
        "chunk_id": f"{parent}-page-{page}",
        "parent_id": parent,
        "content": page_markdown(sections),
        "title": title,
        "url": url,
        "category": category,
        "page_number": page,
        "page_number_end": page,
    }


def assemble_pages(manifest: dict[str, dict], chunks: list[dict]) -> list[dict]:
    grouped = {url: [] for url in manifest}
    ids = set()
    for chunk in chunks:
        if chunk.get("url") not in grouped or not chunk.get("chunk_id"):
            raise ValueError("Unexpected CU input or missing chunk key")
        if chunk["chunk_id"] in ids:
            raise ValueError("Repeated CU chunk key; incomplete scan cannot be accepted")
        ids.add(chunk["chunk_id"])
        grouped[chunk["url"]].append(chunk)
    records = [page_record(sections=grouped[url], **source) for url, source in manifest.items()]
    if not records or len({record["chunk_id"] for record in records}) != len(records):
        raise ValueError("Expected physical pages must be nonempty and unique")
    return records


class IngestionError(RuntimeError):
    pass


def error_codes(error):
    """Only emit allowlisted service codes, never messages, URLs or document keys."""
    known = {
        "DeploymentIdNotFound",
        "DefaultsNotSet",
        "InvalidRequest",
        "Forbidden",
        "Unauthorized",
        "AuthorizationPermissionMismatch",
        "ModelNotSupported",
        "ContentFiltered",
    }
    text = json.dumps(error, ensure_ascii=True)
    return sorted(code for code in known if re.search(rf"\b{code}\b", text))


class CUReadiness:
    """Keyless, read-only configuration checks plus one explicitly opted-in probe."""

    def __init__(self, config, credential):
        import requests

        self.config = config
        self.credential = credential
        self.endpoint = config["FoundryEndpoint"].rstrip("/")
        parsed = urlsplit(self.endpoint)
        if (
            parsed.scheme != "https"
            or not re.fullmatch(
                r"[a-z0-9-]+\.(services\.ai|cognitiveservices)\.azure\.com", parsed.netloc
            )
            or parsed.path
            or parsed.query
            or parsed.fragment
        ):
            raise IngestionError("Untrusted Content Understanding endpoint")
        self.account = config["FoundryResourceId"]
        if (
            not re.fullmatch(
                r"/subscriptions/[0-9a-f-]{36}/resourceGroups/[^/?#]+/providers/"
                r"Microsoft.CognitiveServices/accounts/[a-z0-9-]+",
                self.account,
            )
            or self.account.split("/")[2] != config["SubscriptionId"]
        ):
            raise IngestionError("Untrusted Foundry resource scope")
        for key in ("DescriptionDeployment", "DescriptionModel", "DescriptionModelVersion"):
            if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", config[key]):
                raise IngestionError("Invalid description model configuration")
        self.session = requests.Session()
        self.session.trust_env = False

    def request(self, path, *, arm=False, body=None):
        if arm:
            stage = "ARM deployment GET" if "/deployments/" in path else "ARM account GET"
        elif path == "/contentunderstanding/defaults" and body is None:
            stage = "defaults GET"
        elif body is not None:
            stage = "synthetic analyze POST"
        elif path.startswith("/contentunderstanding/analyzerResults/"):
            stage = "synthetic result GET"
        else:
            stage = "supported analyzer GET"
        scope = (
            "https://management.azure.com/.default"
            if arm
            else "https://cognitiveservices.azure.com/.default"
        )
        token = self.credential.get_token(scope).token
        endpoint = "https://management.azure.com" if arm else self.endpoint
        response = self.session.request(
            "POST" if body is not None else "GET",
            endpoint + path,
            params={"api-version": "2026-07-01" if arm else "2025-11-01"},
            headers={"Authorization": "Bearer " + token},
            json=body,
            timeout=self.config["RequestTimeoutSeconds"],
            allow_redirects=False,
        )
        if not 200 <= response.status_code < 300:
            codes = []
            if (
                not arm
                and body is None
                and path == "/contentunderstanding/defaults"
                and response.status_code == 400
                and 0 < len(response.content) <= 16384
            ):
                # Fresh resources return 400 InvalidRequest/DefaultsNotSet rather
                # than 200 {}. This exact GET-only response is absent state, not
                # a deployment failure. Never install defaults or replay analysis.
                try:
                    payload = response.json()
                except ValueError:
                    payload = None
                error = payload.get("error") if isinstance(payload, dict) else None
                inner = error.get("innererror") if isinstance(error, dict) else None
                if (
                    isinstance(error, dict)
                    and error.get("code") == "InvalidRequest"
                    and not error.get("details")
                    and isinstance(inner, dict)
                    and inner.get("code") == "DefaultsNotSet"
                    and not inner.get("innererror")
                    and not inner.get("details")
                ):
                    print(
                        "CU defaults GET: DefaultsNotSet; using the configured request-level "
                        "model mapping without installing defaults.",
                        flush=True,
                    )
                    return {"modelDeployments": {}}
                if isinstance(error, dict):
                    codes = error_codes(error)
            suffix = "; codes=" + ",".join(codes) if codes else ""
            raise IngestionError(
                f"CU readiness {stage} failed (HTTP {response.status_code})"
                + suffix
                + "; body suppressed"
            )
        return response.json()

    def check(self, *, probe=False):
        try:
            account = self.request(self.account, arm=True).get("properties", {})
            expected_subdomain = urlsplit(self.endpoint).hostname.split(".")[0]
            if account.get("customSubDomainName") != expected_subdomain:
                raise IngestionError("Foundry scope and CU endpoint do not match")
            deployment = self.request(
                self.account + "/deployments/" + self.config["DescriptionDeployment"], arm=True
            ).get("properties", {})
            model = deployment.get("model", {})
            if (
                account.get("provisioningState") != "Succeeded"
                or deployment.get("provisioningState") != "Succeeded"
                or model.get("format") != "OpenAI"
                or model.get("name") != self.config["DescriptionModel"]
                or model.get("version") != self.config["DescriptionModelVersion"]
            ):
                raise IngestionError(
                    "Configured CU model deployment is not ready or does not match"
                )
            defaults = self.request("/contentunderstanding/defaults").get("modelDeployments", {})
            # Search can supply a request-level mapping on a fresh account. No
            # defaults are installed here; conflicting saved mappings fail closed.
            mapped = defaults.get(self.config["DescriptionModel"])
            if mapped is not None and mapped != self.config["DescriptionDeployment"]:
                raise IngestionError(
                    "Saved CU model mapping conflicts with the configured deployment"
                )
            analyzer = self.request("/contentunderstanding/analyzers/prebuilt-imageSearch")
            if self.config["DescriptionModel"] not in analyzer.get("supportedModels", {}).get(
                "completion", []
            ):
                raise IngestionError(
                    "CU does not list the configured description model as supported"
                )
            if probe:
                self.probe()
            print(
                "CU configuration readiness passed; model/defaults/roles were not changed.",
                flush=True,
            )
        finally:
            self.session.close()

    def probe(self):
        # A tiny synthetic three-bar chart: no source PDFs or external URLs.
        def chunk(kind, data):
            return (
                struct.pack("!I", len(data))
                + kind
                + data
                + struct.pack("!I", zlib.crc32(kind + data) & 0xFFFFFFFF)
            )

        pixels = bytearray()
        for y in range(120):
            pixels.append(0)
            for x in range(160):
                bar = any(
                    left <= x < left + 25 and top <= y < 110
                    for left, top in ((20, 75), (65, 50), (110, 25))
                )
                pixels.extend((30, 90, 200) if bar else (255, 255, 255))
        image = (
            b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack("!IIBBBBB", 160, 120, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(pixels))
            + chunk(b"IEND", b"")
        )
        deadline = time.monotonic() + 120
        result = self.request(
            "/contentunderstanding/analyzers/prebuilt-imageSearch:analyze",
            body={
                "inputs": [{"data": b64encode(image).decode("ascii"), "mimeType": "image/png"}],
                "modelDeployments": {
                    self.config["DescriptionModel"]: self.config["DescriptionDeployment"],
                    "prebuilt-analyzer-completion-mini": self.config["DescriptionDeployment"],
                },
            },
        )
        operation = result.get("id")
        if not isinstance(operation, str) or not re.fullmatch(r"[a-fA-F0-9-]{36}", operation):
            raise IngestionError("CU probe did not return a valid operation identifier; no replay")
        while True:
            result = self.request("/contentunderstanding/analyzerResults/" + operation)
            if result.get("status") == "Succeeded":
                content = result.get("result", {})
                if content.get("warnings") or not any(
                    row.get("fields", {}).get("Summary", {}).get("valueString")
                    for row in content.get("contents", [])
                ):
                    raise IngestionError("CU probe returned warnings or no generated summary")
                print(
                    "Approved synthetic CU probe passed; no source PDFs were analyzed.", flush=True
                )
                return
            if result.get("status") not in ("Running", "NotStarted"):
                raise IngestionError(
                    "CU probe failed; codes="
                    + ",".join(error_codes(result.get("error")))
                    + "; no replay"
                )
            if time.monotonic() >= deadline:
                raise IngestionError("CU probe timed out; no second analysis request was submitted")
            time.sleep(2)


def upload_derived_blob(blob, data, *, content_settings, provisioned):
    """Only replay a definitive authorization refusal after a scoped role grant.

    Reading container properties does not prove Blob Data Contributor write
    permissions have propagated. Never retry ambiguous transport failures,
    authentication failures or conditional-create conflicts, and never overwrite.
    """
    from azure.core.exceptions import HttpResponseError

    attempts = 6 if provisioned else 1
    for attempt in range(attempts):
        try:
            # Blob 12.31 StorageRetryPolicy.configure_retries consumes these
            # per-request options; keep SDK Bearer challenge authentication.
            blob.upload_blob(
                data,
                overwrite=False,
                content_settings=content_settings,
                retry_total=0,
                retry_connect=0,
                retry_read=0,
                retry_status=0,
            )
            return
        except HttpResponseError as error:
            code = getattr(error, "error_code", None)
            code = getattr(code, "value", code)
            if error.status_code != 403 or code != "AuthorizationPermissionMismatch":
                raise
            if not provisioned:
                raise
            if attempt == attempts - 1:
                raise IngestionError(
                    "Derived-page write permission is not effective after six attempts; "
                    "verify the container-scoped Blob Data Contributor grant and propagation"
                ) from None
            print(
                "Waiting for derived-container write permission propagation "
                f"({attempt + 1}/{attempts}); no Search analysis has been retried.",
                flush=True,
            )
            time.sleep(min(2 ** (attempt + 1), 30))


class SearchAPI:
    def __init__(self, endpoint, credential, timeout=60):
        import requests

        parsed = urlsplit(endpoint)
        if (
            parsed.scheme != "https"
            or not re.fullmatch(r"[a-z0-9-]+\.search\.windows\.net", parsed.netloc)
            or parsed.path not in ("", "/")
            or parsed.query
            or parsed.fragment
        ):
            raise IngestionError("Untrusted Search endpoint")
        self.endpoint = endpoint.rstrip("/")
        self.credential = credential
        self.timeout = timeout
        self.session = requests.Session()

    def request(self, method, path, body=None, accepted=()):
        token = self.credential.get_token("https://search.azure.com/.default").token
        headers = {"Authorization": "Bearer " + token}
        if method == "PUT":
            headers["If-None-Match"] = "*"
        response = self.session.request(
            method,
            self.endpoint + "/" + path,
            params={"api-version": "2026-05-01-preview"},
            json=body,
            headers=headers,
            timeout=self.timeout,
            allow_redirects=False,
        )
        if response.status_code in accepted:
            return None
        if not 200 <= response.status_code < 300:
            raise IngestionError(
                f"Search request failed (HTTP {response.status_code}); body suppressed"
            )
        return response.json() if response.content else None


def scan_index(api, index):
    rows = []
    expected = None
    while True:
        result = api.request(
            "POST",
            f"indexes('{index}')/docs/search.post.search",
            {
                "search": "*",
                "count": True,
                "top": 1000,
                "skip": len(rows),
            },
        )
        count = result.get("@odata.count")
        if type(count) is not int or not 0 <= count <= 100000:
            raise IngestionError("Search scan requires an exact bounded count")
        if expected is None:
            expected = count
        if count != expected:
            raise IngestionError("Search count changed during scan")
        batch = result.get("value", [])
        rows.extend(batch)
        if len(rows) > expected or (not batch and len(rows) < expected):
            raise IngestionError("Search scan is incomplete or inconsistent")
        if len(rows) == expected:
            if len({row.get("chunk_id") for row in rows}) != len(rows):
                raise IngestionError("Search scan contains duplicate chunk keys")
            return rows


def indexer_results(status):
    results = []
    for result in filter(None, [status.get("lastResult")] + status.get("executionHistory", [])):
        try:
            start = datetime.fromisoformat(result["startTime"].replace("Z", "+00:00"))
            if start.tzinfo is None:
                raise ValueError
        except (KeyError, TypeError, ValueError, AttributeError):
            raise IngestionError("Indexer execution has no valid UTC start timestamp") from None
        results.append((start, result))
    return sorted(results, key=lambda item: item[0], reverse=True)


def wait_indexer(api, name, pages, timeout, *, not_before, previous_start=None):
    """Require a fresh clean terminal execution; page coverage is checked separately."""
    deadline = time.monotonic() + timeout
    observed = set()
    while True:
        status = api.request("GET", f"indexers('{name}')/search.status")
        executions = indexer_results(status)
        for start, result in executions:
            if previous_start is not None and start <= previous_start:
                continue
            if start < not_before:
                if start < not_before - timedelta(seconds=5):
                    continue
                if result.get("status") == "inProgress":
                    observed.add(start)
                elif start not in observed:
                    continue
            if result.get("status") == "inProgress":
                observed.add(start)
                break
            if (
                result.get("status") != "success"
                or result.get("itemsFailed", 0)
                or result.get("errors")
                or result.get("warnings")
                or type(result.get("itemsProcessed")) is not int
                or result["itemsProcessed"] < 0
            ):
                raise IngestionError(
                    "Fresh indexer execution failed or reported warnings; codes="
                    + ",".join(error_codes(result.get("errors", [])))
                    + "; inspect Search history; no reset or replay"
                )
            fresh_failed = any(
                (other_start >= not_before or other_start in observed)
                and (previous_start is None or other_start > previous_start)
                and (
                    other.get("status") not in ("success", "inProgress")
                    or other.get("itemsFailed")
                    or other.get("errors")
                    or other.get("warnings")
                )
                for other_start, other in executions
            )
            if fresh_failed and result["itemsProcessed"] != pages:
                raise IngestionError(
                    "Split executions include failed or warned inputs; "
                    "incremental success does not prove their recovery"
                )
            return {
                "startTime": result["startTime"],
                "itemsProcessed": result["itemsProcessed"],
                "expectedPages": pages,
            }
        if time.monotonic() >= deadline:
            raise IngestionError("Indexer timed out without a fresh clean completion")
        time.sleep(10)


def run_indexer(api, definition, pages, timeout, *, create):
    name = definition["name"]
    baseline = api.request("GET", f"indexers('{name}')/search.status", accepted=(404,))
    prior = indexer_results(baseline) if baseline else []
    if baseline:
        state = baseline.get("currentState", {}) or {}
        if (
            any(result.get("status") == "reset" for _, result in prior)
            or state.get("mode", "indexingAllDocs") != "indexingAllDocs"
            or any(
                state.get(key)
                for key in (
                    "resetDocumentKeys",
                    "resetDatasourceDocumentIds",
                    "resetDocsInitialTrackingState",
                    "resetDocsFinalTrackingState",
                    "resyncInitialTrackingState",
                    "resyncFinalTrackingState",
                )
            )
        ):
            raise IngestionError(
                "Resume refuses reset/resync state; incremental execution is not proven"
            )
    if prior and prior[0][1].get("status") == "inProgress":
        raise IngestionError("Indexer is already executing; wait and explicitly resume later")
    previous = prior[0][0] if prior else None
    trigger = datetime.now(UTC)
    if create:
        # enabled PUT starts the initial execution; do not race it with POST run.
        api.request("PUT", f"indexers('{name}')", definition)
    else:
        api.request("POST", f"indexers('{name}')/search.run")
    completion = wait_indexer(
        api, name, pages, timeout, not_before=trigger, previous_start=previous
    )
    unresolved = False
    for _, result in prior:
        if (
            result.get("status") != "success"
            or result.get("itemsFailed")
            or result.get("errors")
            or result.get("warnings")
        ):
            unresolved = True
            break
        if result.get("itemsProcessed") == pages:
            break
    if unresolved and completion["itemsProcessed"] != pages:
        raise IngestionError(
            "Incremental success cannot prove recovery of every previously failed or warned input; "
            "a clean full-coverage execution or manual recovery review is required; "
            "no reset performed"
        )
    return completion


def assert_definition(actual, expected):
    """Compare configured values, tolerating only service-added default fields."""
    if isinstance(expected, dict):
        if not isinstance(actual, dict):
            raise IngestionError("Existing CU pipeline definition differs from the requested plan")
        harmless_defaults = {
            "@odata.etag": None,
            "description": None,
            "key": False,
            "searchable": False,
            "filterable": False,
            "sortable": False,
            "facetable": False,
            "retrievable": True,
            "stored": True,
            "synonymMaps": [],
            "fields": [],
            "indexAnalyzer": None,
            "searchAnalyzer": None,
            "analyzer": None,
            "normalizer": None,
            "dimensions": None,
            "vectorSearchProfile": None,
            "vectorEncoding": None,
            "similarity": None,
            "scoringProfiles": [],
            "defaultScoringProfile": None,
            "suggesters": [],
            "corsOptions": None,
            "analyzers": [],
            "tokenizers": [],
            "tokenFilters": [],
            "charFilters": [],
            "encryptionKey": None,
            "vectorSearch": None,
            "semantic": None,
            "knowledgeStore": None,
            "cache": None,
            "identity": None,
            "dataChangeDetectionPolicy": None,
            "dataDeletionDetectionPolicy": None,
            "outputFieldMappings": [],
            "indexerPermissionOptions": [],
            "subType": None,
            "parsingMode": "default",
            "parameters": None,
            "authIdentity": None,
            "apiKey": None,
            "outputFormat": None,
        }
        for key in actual.keys() - expected.keys():
            if key == "@odata.etag":
                continue
            if key not in harmless_defaults or actual[key] != harmless_defaults[key]:
                raise IngestionError(
                    "Existing CU pipeline has unconfigured behavior; resume refused"
                )
        for key, value in expected.items():
            assert_definition(actual.get(key), value)
    elif isinstance(expected, list):
        if not isinstance(actual, list) or len(actual) != len(expected):
            raise IngestionError("Existing CU pipeline collection differs from the requested plan")
        # Index GET can reorder fields; mappings/skills keep their configured order.
        if expected and all(isinstance(item, dict) and "name" in item for item in expected):
            actual = sorted(actual, key=lambda item: item.get("name", ""))
            expected = sorted(expected, key=lambda item: item["name"])
        for left, right in zip(actual, expected, strict=True):
            assert_definition(left, right)
    elif actual != expected or (type(actual) is bool) != (type(expected) is bool):
        raise IngestionError("Existing CU pipeline value differs from the requested plan")


def verify_derived_pages(container, binaries):
    expected = {blob.blob_name for blob, _ in binaries}
    listed = list(container.list_blobs())
    if len(listed) != len(expected) or {blob.name for blob in listed} != expected:
        raise IngestionError(
            "Resume requires exactly the prepared page PDFs and no assembled blobs"
        )
    snapshots = []
    for blob, binary in binaries:
        before = blob.get_blob_properties()
        if (
            hashlib.sha256(blob.download_blob().readall()).digest()
            != hashlib.sha256(binary).digest()
        ):
            raise IngestionError(
                "Existing derived PDF bytes differ; resume stopped without overwrite"
            )
        if blob.get_blob_properties().etag != before.etag:
            raise IngestionError("Derived PDF changed during resume validation")
        snapshots.append((blob, before.etag))
    return snapshots


def verify_records(api, index, records):
    expected = {record["chunk_id"]: record for record in records}
    for attempt in range(6):
        actual = scan_index(api, index)
        if len(actual) == len(expected):
            if {row["chunk_id"] for row in actual} != expected.keys():
                raise IngestionError("Final page IDs do not match the source PDF manifest")
            for row in actual:
                for key, value in expected[row["chunk_id"]].items():
                    if key != "content_vector" and row.get(key) != value:
                        raise IngestionError("Final page content or citation metadata changed")
            return
        if attempt < 5:
            time.sleep(min(2**attempt, 10))
    raise IngestionError("Final index is missing physical pages")


def assert_completed_execution(api, name, completion):
    status = api.request("GET", f"indexers('{name}')/search.status")
    state = status.get("currentState", {}) or {}
    results = indexer_results(status)
    if (
        not results
        or state.get("mode", "indexingAllDocs") != "indexingAllDocs"
        or any(
            state.get(key)
            for key in (
                "resetDocumentKeys",
                "resetDatasourceDocumentIds",
                "resetDocsInitialTrackingState",
                "resetDocsFinalTrackingState",
                "resyncInitialTrackingState",
                "resyncFinalTrackingState",
            )
        )
        or results[0][1].get("startTime") != completion["startTime"]
        or results[0][1].get("status") != "success"
        or results[0][1].get("itemsFailed")
        or results[0][1].get("errors")
        or results[0][1].get("warnings")
    ):
        raise IngestionError(
            "Accepted indexer execution changed during verification; publication stopped"
        )


def run_ingestion(config, *, preflight_only=False):
    from azure.core.exceptions import HttpResponseError, ResourceNotFoundError
    from azure.identity import AzureCliCredential
    from azure.storage.blob import BlobServiceClient, ContentSettings

    plan = config["Plan"]
    resume = config.get("ResumePageIngestion", False)
    credential = AzureCliCredential(subscription=config["SubscriptionId"])
    api = SearchAPI(config["SearchEndpoint"], credential, config["RequestTimeoutSeconds"])
    storage = BlobServiceClient(config["StorageEndpoint"], credential=credential)
    work_definitions = [
        ("indexes", plan["WorkIndex"]),
        ("datasources", plan["DataSource"]),
        ("skillsets", plan["Skillset"]),
        ("indexers", plan["Indexer"]),
    ]
    final_definitions = [
        ("indexes", plan["Index"]),
        ("datasources", plan["EmbeddingDataSource"]),
        ("skillsets", plan["EmbeddingSkillset"]),
        ("indexers", plan["EmbeddingIndexer"]),
    ]
    if resume and not config.get("ProvisionPageContainer"):
        raise IngestionError("Resume requires an explicitly owned private page container")
    for kind, definition in work_definitions + final_definitions:
        actual = api.request("GET", f"{kind}('{definition['name']}')", accepted=(404,))
        if resume and (kind, definition) in work_definitions:
            if actual is None:
                raise IngestionError("Resume requires the complete existing CU work pipeline")
            assert_definition(actual, definition)
            if kind == "datasources" and any(
                actual.get(key)
                for key in ("identity", "dataChangeDetectionPolicy", "dataDeletionDetectionPolicy")
            ):
                raise IngestionError("Resume refuses unconfigured data source identity or policies")
            if kind == "indexers" and any(
                actual.get(key) for key in ("cache", "outputFieldMappings", "schedule", "disabled")
            ):
                raise IngestionError("Resume refuses unconfigured indexer execution options")
        elif actual is not None:
            raise IngestionError(
                "Existing Search resources are never overwritten; "
                "resume supports only the CU work stage"
            )
    CUReadiness(config, credential).check(probe=False)
    container = storage.get_container_client(plan["ContainerName"])
    provisioned = config.get("ProvisionPageContainer", False)
    if not (provisioned and preflight_only):
        for attempt in range(6):
            try:
                properties = container.get_container_properties()
            except ResourceNotFoundError:
                if provisioned:
                    raise IngestionError(
                        "Explicitly provisioned page container is missing"
                    ) from None
                break
            except HttpResponseError as error:
                if not provisioned or error.status_code != 403 or attempt == 5:
                    raise
                time.sleep(min(2 ** (attempt + 1), 30))
                continue
            if (
                not provisioned
                or properties.metadata.get("rag_page_index") != plan["IndexName"]
                or properties.public_access is not None
            ):
                raise IngestionError("Derived container is not the private provisioned container")
            break

    manifest, binaries, originals = {}, [], []
    for source in config["Sources"]:
        pdf = Path(source["Path"]).read_bytes()
        digest = hashlib.sha256(pdf).hexdigest()
        blob = storage.get_blob_client(config["SourceContainer"], source["Key"])
        before = blob.get_blob_properties()
        if hashlib.sha256(blob.download_blob().readall()).hexdigest() != digest:
            raise IngestionError(
                "Local PDF does not match the original stored PDF; no upload performed"
            )
        if blob.get_blob_properties().etag != before.etag:
            raise IngestionError("Source PDF changed during preparation")
        originals.append((blob, before.etag))
        for number, binary in split_pdf(pdf):
            name = (
                "pages/"
                + hashlib.sha256(blob.url.encode("utf-8")).hexdigest()
                + f"/{number:06d}.pdf"
            )
            page_blob = container.get_blob_client(name)
            manifest[page_blob.url] = {
                "url": blob.url,
                "title": Path(source["Key"]).name,
                "category": source["Category"],
                "page": number,
            }
            binaries.append((page_blob, binary))
    if not manifest or len(manifest) != len(binaries):
        raise IngestionError("No unique physical pages were prepared")
    print(
        f"PDF preflight passed: {len(originals)} documents, {len(manifest)} physical pages.",
        flush=True,
    )
    derived = []
    if resume:
        derived = verify_derived_pages(container, binaries)
    if preflight_only:
        return
    if config.get("ProbeCUReadiness", False):
        CUReadiness(config, credential).check(probe=True)
    if not resume:
        if not provisioned:
            container.create_container(public_access=None)
        for page_blob, binary in binaries:
            upload_derived_blob(
                page_blob,
                binary,
                content_settings=ContentSettings(content_type="application/pdf"),
                provisioned=provisioned,
            )
        for kind, definition in work_definitions[:-1]:
            api.request("PUT", f"{kind}('{definition['name']}')", definition)
    cu_execution = run_indexer(
        api, plan["Indexer"], len(manifest), config["TimeoutSeconds"], create=not resume
    )
    records = assemble_pages(manifest, scan_index(api, plan["WorkIndexName"]))
    assert_completed_execution(api, plan["Indexer"]["name"], cu_execution)
    print(f"CU page assembly passed: {len(records)} complete physical pages.", flush=True)

    for blob, etag in originals + derived:
        if blob.get_blob_properties().etag != etag:
            raise IngestionError("Original PDF changed during ingestion; publication stopped")
    api.request("PUT", f"indexes('{plan['IndexName']}')", plan["Index"])
    for record in records:
        upload_derived_blob(
            container.get_blob_client("assembled/" + record["chunk_id"] + ".json"),
            json.dumps(record, ensure_ascii=False).encode("utf-8"),
            content_settings=ContentSettings(content_type="application/json"),
            provisioned=provisioned,
        )
    for kind, definition in final_definitions[1:-1]:
        api.request("PUT", f"{kind}('{definition['name']}')", definition)
    embedding_execution = run_indexer(
        api, plan["EmbeddingIndexer"], len(records), config["TimeoutSeconds"], create=True
    )
    verify_records(api, plan["IndexName"], records)
    assert_completed_execution(api, plan["Indexer"]["name"], cu_execution)
    assert_completed_execution(api, plan["EmbeddingIndexer"]["name"], embedding_execution)
    for blob, etag in originals + derived:
        if blob.get_blob_properties().etag != etag:
            raise IngestionError("Original PDF changed before final verification completed")
    report = {
        "index": plan["IndexName"],
        "work_index": plan["WorkIndexName"],
        "page_container": plan["ContainerName"],
        "documents": len(originals),
        "pages": len(records),
        "cross_page_records": 0,
        "duplicate_document_pages": 0,
        "search_endpoint": config["SearchEndpoint"],
        "storage_endpoint": config["StorageEndpoint"],
        "subscription_id": config["SubscriptionId"],
        "cu_execution": cu_execution,
        "embedding_execution": embedding_execution,
        "html_table_pages": sum("<table" in row["content"] for row in records),
        "long_image_alt_pages": sum(
            bool(re.search(r"!\[[^\]]{40,}\]\(", row["content"])) for row in records
        ),
        "page_hashes": [
            {
                "chunk_id": row["chunk_id"],
                "url": row["url"],
                "page": row["page_number"],
                "parent_id": row["parent_id"],
                "title": row["title"],
                "category": row["category"],
                "sha256": hashlib.sha256(row["content"].encode("utf-8")).hexdigest(),
            }
            for row in records
        ],
    }
    destination = Path(config["ReportPath"])
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"PHYSICAL_PAGES_VERIFIED: {len(originals)} documents, {len(records)} pages; no cutover.")


if __name__ == "__main__":
    try:
        import truststore

        truststore.inject_into_ssl()
        run_ingestion(
            json.loads(sys.stdin.buffer.read().decode("utf-8-sig")),
            preflight_only="--preflight" in sys.argv,
        )
    except Exception as error:
        detail = str(error) if isinstance(error, IngestionError) else type(error).__name__
        status = getattr(error, "status_code", None)
        code = getattr(error, "error_code", None)
        code = getattr(code, "value", code)
        if type(status) is int:
            detail += f" (HTTP {status})"
        if isinstance(code, str) and re.fullmatch(r"[A-Za-z][A-Za-z0-9]{0,63}", code):
            detail += " " + code
        print(
            f"Physical-page ingestion stopped: {detail}. No automatic reset or cleanup.",
            file=sys.stderr,
        )
        sys.exit(1)
