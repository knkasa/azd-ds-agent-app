"""Offline integration contracts for explicitly resuming only the existing CU work stage."""

import hashlib
import json
import runpy
from copy import deepcopy
from datetime import UTC, datetime, timedelta
from io import BytesIO
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock
from urllib.parse import quote

import azure.identity
import azure.storage.blob
import pytest
from azure.core.exceptions import ResourceNotFoundError
from pypdf import PdfReader, PdfWriter
from pypdf.generic import DecodedStreamObject, NameObject

ROOT = Path(__file__).resolve().parents[3]
CU = runpy.run_path(str(ROOT / "scripts/search/cu_pages.py"))
SUBSCRIPTION = "01234567-89ab-4cde-8123-456789abcdef"
WORK_KEYS = ("WorkIndex", "DataSource", "Skillset", "Indexer")
FINAL_KEYS = ("Index", "EmbeddingDataSource", "EmbeddingSkillset", "EmbeddingIndexer")
KINDS = ("indexes", "datasources", "skillsets", "indexers")
PRIVATE = "PRIVATE_RESUME_SENTINEL"


def pdf_bytes():
    writer = PdfWriter()
    for number in (1, 2):
        page = writer.add_blank_page(width=200 + number, height=300 + number)
        stream = DecodedStreamObject()
        stream.set_data(f"BT /F1 12 Tf (physical-{number}) Tj ET".encode("ascii"))
        page[NameObject("/Contents")] = stream
        if number == 2:
            page.rotate(90)
    output = BytesIO()
    writer.write(output)
    return output.getvalue()


def resource_path(kind, definition):
    return f"{kind}('{definition['name']}')"


def page_plan(config):
    """Mirror the physical-page payload shape, including keyless billing and prefixes."""
    index, work = "resume-pages", "resume-pages-page-work"
    storage_id = config["StorageResourceId"]
    container = "cu-pages-" + hashlib.sha256(f"{storage_id}/{index}".encode()).hexdigest()[:24]
    fields = [
        {
            "name": "chunk_id",
            "type": "Edm.String",
            "key": True,
            "searchable": True,
            "retrievable": True,
            "analyzer": "keyword",
        },
        {"name": "parent_id", "type": "Edm.String", "filterable": True, "retrievable": True},
        {"name": "content", "type": "Edm.String", "searchable": True, "retrievable": True},
        {"name": "title", "type": "Edm.String", "searchable": True, "retrievable": True},
        {"name": "url", "type": "Edm.String", "filterable": True, "retrievable": True},
        {"name": "page_number", "type": "Edm.Int32", "filterable": True, "retrievable": True},
        {"name": "page_number_end", "type": "Edm.Int32", "filterable": True, "retrievable": True},
        {"name": "category", "type": "Edm.String", "filterable": True, "retrievable": True},
        {
            "name": "content_vector",
            "type": "Collection(Edm.Single)",
            "searchable": True,
            "retrievable": False,
            "dimensions": 1536,
            "vectorSearchProfile": "vector-profile",
        },
    ]
    source_name, skills_name = f"{work}-pdf-source", f"{work}-content-skills"
    embedding_source = f"{index}-page-json-source"
    embedding_skills = f"{index}-page-embedding-skills"
    context = "/document/text_sections/*"
    source = {
        "name": source_name,
        "type": "azureblob",
        "credentials": {"connectionString": f"ResourceId={storage_id};"},
        "container": {"name": container, "query": "pages/"},
        "dataDeletionDetectionPolicy": None,
    }
    embedding = {
        "@odata.type": "#Microsoft.Skills.Text.AzureOpenAIEmbeddingSkill",
        "name": "chunk-embedding",
        "context": "/document",
        "resourceUri": config["FoundryEndpoint"],
        "deploymentId": "embedding-deployment",
        "modelName": "text-embedding-3-small",
        "dimensions": 1536,
        "inputs": [{"name": "text", "source": "/document/content"}],
        "outputs": [{"name": "embedding", "targetName": "page_vector"}],
    }
    vectorizer = {key: embedding[key] for key in ("resourceUri", "deploymentId", "modelName")}
    return {
        "IndexName": index,
        "WorkIndexName": work,
        "ContainerName": container,
        "Index": {
            "name": index,
            "fields": fields,
            "vectorSearch": {
                "algorithms": [{"name": "hnsw-algorithm", "kind": "hnsw"}],
                "profiles": [
                    {
                        "name": "vector-profile",
                        "algorithm": "hnsw-algorithm",
                        "vectorizer": "embedding-vectorizer",
                    }
                ],
                "vectorizers": [
                    {
                        "name": "embedding-vectorizer",
                        "kind": "azureOpenAI",
                        "azureOpenAIParameters": vectorizer,
                    }
                ],
            },
            "semantic": {
                "defaultConfiguration": "default-semantic",
                "configurations": [
                    {
                        "name": "default-semantic",
                        "prioritizedFields": {
                            "titleField": {"fieldName": "title"},
                            "prioritizedContentFields": [{"fieldName": "content"}],
                        },
                    }
                ],
            },
        },
        "WorkIndex": {
            "name": work,
            "fields": [
                deepcopy(field)
                for field in fields
                if field["name"]
                not in {
                    "title",
                    "category",
                    "content_vector",
                }
            ]
            + [{"name": "ordinal", "type": "Edm.Int32", "retrievable": True}],
        },
        "DataSource": source,
        "Skillset": {
            "name": skills_name,
            "cognitiveServices": {
                "@odata.type": "#Microsoft.Azure.Search.AIServicesByIdentity",
                "subdomainUrl": config["FoundryEndpoint"],
                "identity": None,
            },
            "skills": [
                {
                    "@odata.type": "#Microsoft.Skills.Util.ContentUnderstandingSkill",
                    "name": "pdf-content",
                    "context": "/document",
                    "modelName": config["DescriptionModel"],
                    "modelDeployment": config["DescriptionDeployment"],
                    "extractionOptions": ["locationMetadata"],
                    "chunkingProperties": {
                        "method": "fixedSize",
                        "unit": "characters",
                        "maximumLength": 50000,
                        "overlapLength": 0,
                    },
                    "inputs": [{"name": "file_data", "source": "/document/file_data"}],
                    "outputs": [{"name": "text_sections", "targetName": "text_sections"}],
                }
            ],
            "indexProjections": {
                "selectors": [
                    {
                        "targetIndexName": work,
                        "parentKeyFieldName": "parent_id",
                        "sourceContext": context,
                        "mappings": [
                            {"name": "content", "source": f"{context}/content"},
                            {"name": "url", "source": "/document/metadata_storage_path"},
                            {
                                "name": "page_number",
                                "source": f"{context}/locationMetadata/pageNumberFrom",
                            },
                            {
                                "name": "page_number_end",
                                "source": f"{context}/locationMetadata/pageNumberTo",
                            },
                            {
                                "name": "ordinal",
                                "source": f"{context}/locationMetadata/ordinalPosition",
                            },
                        ],
                    }
                ],
                "parameters": {"projectionMode": "skipIndexingParentDocuments"},
            },
        },
        "Indexer": {
            "name": f"{work}-pdf-indexer",
            "dataSourceName": source_name,
            "targetIndexName": work,
            "skillsetName": skills_name,
            "disabled": False,
            "schedule": None,
            "fieldMappings": [],
            "parameters": {
                "maxFailedItems": 0,
                "maxFailedItemsPerBatch": 0,
                "configuration": {
                    "allowSkillsetToReadFileData": True,
                    "dataToExtract": "allMetadata",
                    "indexedFileNameExtensions": ".pdf",
                    "failOnUnsupportedContentType": True,
                    "failOnUnprocessableDocument": True,
                },
            },
        },
        "EmbeddingDataSource": deepcopy(source)
        | {
            "name": embedding_source,
            "container": {"name": container, "query": "assembled/"},
        },
        "EmbeddingSkillset": {"name": embedding_skills, "skills": [embedding]},
        "EmbeddingIndexer": {
            "name": f"{index}-page-json-indexer",
            "dataSourceName": embedding_source,
            "targetIndexName": index,
            "skillsetName": embedding_skills,
            "disabled": False,
            "schedule": None,
            "fieldMappings": [
                {"sourceFieldName": field["name"], "targetFieldName": field["name"]}
                for field in fields
                if field["name"] != "content_vector"
            ],
            "outputFieldMappings": [
                {
                    "sourceFieldName": "/document/page_vector",
                    "targetFieldName": "content_vector",
                }
            ],
            "parameters": {
                "maxFailedItems": 0,
                "maxFailedItemsPerBatch": 0,
                "configuration": {
                    "parsingMode": "json",
                    "indexedFileNameExtensions": ".json",
                    "failOnUnsupportedContentType": True,
                    "failOnUnprocessableDocument": True,
                },
            },
        },
    }


def service_definition(definition):
    actual = deepcopy(definition)
    actual.update({"@odata.etag": '"service-definition-etag"', "description": None})
    for field in actual.get("fields", []):
        for key in ("key", "searchable", "filterable", "sortable", "facetable"):
            field.setdefault(key, False)
        field.setdefault("synonymMaps", [])
    if "fields" in actual:
        actual["fields"].reverse()
    if actual.get("type") == "azureblob":
        actual.update({"identity": None, "dataChangeDetectionPolicy": None})
    if "targetIndexName" in actual:
        actual.update({"cache": None, "outputFieldMappings": []})
        actual["parameters"]["configuration"].setdefault("parsingMode", "default")
    return actual


class MemoryBlob:
    def __init__(self, state, container, name):
        self.state, self.container, self.blob_name = state, container, name
        self.key = (container, name)
        self.url = state.config["StorageEndpoint"] + f"/{container}/" + quote(name, safe="/")

    def get_blob_properties(self):
        entry = self.state.blobs[self.key]
        self.state.events.append(("properties", self.key, entry["etag"]))
        return SimpleNamespace(etag=entry["etag"], size=len(entry["data"]))

    def download_blob(self):
        def readall():
            binary = self.state.blobs[self.key]["data"]
            self.state.events.append(("download", self.key, hashlib.sha256(binary).hexdigest()))
            if self.key in self.state.change_on_download:
                self.state.blobs[self.key]["etag"] = '"changed-during-download"'
            return binary

        return SimpleNamespace(readall=readall)

    def upload_blob(self, data, **options):
        self.state.uploads.append((self.key, bytes(data), options))
        self.state.events.append(("upload", self.key))
        assert self.blob_name.startswith("assembled/"), "Resume must never upload derived PDFs"
        assert options["content_settings"].content_type == "application/json"
        assert options["overwrite"] is False
        assert all(
            options[key] == 0
            for key in (
                "retry_total",
                "retry_connect",
                "retry_read",
                "retry_status",
            )
        )
        assert self.key not in self.state.blobs, "Existing blobs must never be overwritten"
        self.state.blobs[self.key] = {"data": bytes(data), "etag": '"assembled-etag"'}


class MemoryContainer:
    def __init__(self, state, name):
        self.state, self.name = state, name

    def get_container_properties(self):
        self.state.events.append(("container-properties", self.name))
        if self.state.container_missing:
            raise ResourceNotFoundError("Synthetic missing private container")
        return deepcopy(self.state.container_properties)

    def list_blobs(self, **options):
        assert not options, "Resume must inspect the entire container, not only the pages prefix"
        if self.state.container_missing:
            raise ResourceNotFoundError("Synthetic missing private container")
        names = sorted(name for container, name in self.state.blobs if container == self.name)
        self.state.events.append(("list", tuple(names)))
        return [SimpleNamespace(name=name) for name in names]

    def get_blob_client(self, name):
        return MemoryBlob(self.state, self.name, name)

    def create_container(self, **options):
        self.state.container_creates.append(options)
        raise AssertionError("Resume must never create a container")


class MemoryStorage:
    def __init__(self, state):
        self.state = state

    def get_container_client(self, name):
        assert name == self.state.plan["ContainerName"]
        return MemoryContainer(self.state, name)

    def get_blob_client(self, container, name):
        assert (container, name) == self.state.source_key
        return MemoryBlob(self.state, container, name)


class MemorySearch:
    def __init__(self, state):
        self.state = state

    def complete(self, name, processed):
        start = datetime.now(UTC) + timedelta(seconds=1)
        result = {
            "startTime": start.isoformat(),
            "endTime": (start + timedelta(seconds=1)).isoformat(),
            "status": "success",
            "itemsProcessed": processed,
            "itemsFailed": 0,
            "errors": [],
            "warnings": [],
        }
        if name == self.state.plan["Indexer"]["name"]:
            result.update(deepcopy(self.state.fresh_work_overrides))
        prior = self.state.statuses.get(name)
        history = [result] + ([prior["lastResult"]] if prior else [])
        self.state.statuses[name] = {
            "status": "running",
            "lastResult": result,
            "executionHistory": history,
        }
        self.state.fresh_results[name] = deepcopy(result)

    def request(self, method, path, body=None, accepted=()):
        state = self.state
        state.calls.append((method, path, deepcopy(body), accepted))
        state.events.append(("search", method, path))
        if method == "GET" and path.endswith("/search.status"):
            name = path.split("'")[1]
            result = deepcopy(state.statuses.get(name))
        elif method == "GET":
            assert accepted == (404,)
            result = deepcopy(state.definitions.get(path))
        elif method == "POST" and path.endswith("/docs/search.post.search"):
            assert body == {"search": "*", "count": True, "top": 1000, "skip": body["skip"]}
            index = path.split("'")[1]
            stage = "work" if index == state.plan["WorkIndexName"] else "final"
            assert index in (state.plan["WorkIndexName"], state.plan["IndexName"])
            rows = state.work_rows if stage == "work" else state.final_rows
            start = body["skip"]
            batch = deepcopy(rows[start : start + 2])
            state.scanned[stage].extend(deepcopy(batch))
            result = {"@odata.count": len(rows), "value": batch}
            if start + len(batch) == len(rows):
                for key in state.change_after_scan[stage]:
                    state.blobs[key]["etag"] = f'"changed-after-{stage}-scan"'
        elif method == "POST" and path.endswith("/search.run"):
            assert_pdf_checks(state)
            state.runs.append(path)
            assert path == resource_path("indexers", state.plan["Indexer"]) + "/search.run"
            assert len(state.runs) == 1, "Resume must not reset or replay analysis"
            self.complete(state.plan["Indexer"]["name"], 2)
            return None
        elif method == "PUT":
            state.mutations.append((method, path, deepcopy(body)))
            assert path in state.final_paths, "Resume must not rewrite existing CU work definitions"
            assert path not in state.definitions, "Final definitions must be created only once"
            assert body == state.expected_definitions[path]
            state.definitions[path] = deepcopy(body)
            if path == state.final_paths[-1]:
                assert body["disabled"] is False
                state.final_rows = [
                    json.loads(entry["data"])
                    | {
                        "@search.score": 1.0,
                        "content_vector": [0.25] * 1536,
                    }
                    for (container, name), entry in state.blobs.items()
                    if container == state.plan["ContainerName"] and name.startswith("assembled/")
                ]
                state.final_rows.reverse()
                if state.final_change:
                    state.final_rows[0].update(state.final_change)
                self.complete(body["name"], len(state.final_rows))
            return {}
        else:
            raise AssertionError(f"Unexpected offline Search operation: {method} {path}")
        if result is not None:
            state.responses.append((result, deepcopy(result)))
        return result


def assert_pdf_checks(state):
    downloads = [event for event in state.events if event[0] == "download"]
    assert len(downloads) == len(state.expected_pdf_bytes)
    assert {event[1]: event[2] for event in downloads} == {
        key: hashlib.sha256(binary).hexdigest() for key, binary in state.expected_pdf_bytes.items()
    }
    assert [event[1] for event in state.events if event[0] == "list"] == [
        tuple(sorted(key[1] for key in state.derived_keys))
    ]
    for key in state.expected_pdf_bytes:
        events = [
            event
            for event in state.events
            if event[0] in ("properties", "download") and event[1] == key
        ]
        assert [event[0] for event in events[:3]] == ["properties", "download", "properties"]
        etags = [event[2] for event in events if event[0] == "properties"]
        assert len(etags) >= 2
        assert len(set(etags)) == 1


@pytest.fixture
def resume(monkeypatch, tmp_path):
    config = {
        "SubscriptionId": SUBSCRIPTION,
        "StorageResourceId": f"/subscriptions/{SUBSCRIPTION}/resourceGroups/rg-resume"
        "/providers/Microsoft.Storage/storageAccounts/offlineresume",
        "FoundryResourceId": f"/subscriptions/{SUBSCRIPTION}/resourceGroups/rg-resume"
        "/providers/Microsoft.CognitiveServices/accounts/offline-resume",
        "FoundryEndpoint": "https://offline-resume.services.ai.azure.com",
        "DescriptionModel": "gpt-4.1-mini",
        "DescriptionDeployment": "description-deployment",
        "DescriptionModelVersion": "2025-04-14",
        "SearchEndpoint": "https://offline-resume.search.windows.net",
        "StorageEndpoint": "https://offlineresume.blob.core.windows.net",
        "SourceContainer": "original",
        "ResumePageIngestion": True,
        "ProvisionPageContainer": True,
        "ProbeCUReadiness": False,
        "RequestTimeoutSeconds": 17,
        "TimeoutSeconds": 0,
        "ReportPath": str(tmp_path / "report" / "resume.json"),
    }
    source_path = tmp_path / "source-日本語.pdf"
    binary = pdf_bytes()
    source_path.write_bytes(binary)
    config["Sources"] = [
        {
            "Path": str(source_path),
            "Key": "manuals/guide.pdf",
            "Category": "manuals",
        }
    ]
    config["Plan"] = plan = page_plan(config)
    work_paths = [
        resource_path(kind, plan[key]) for kind, key in zip(KINDS, WORK_KEYS, strict=True)
    ]
    final_paths = [
        resource_path(kind, plan[key]) for kind, key in zip(KINDS, FINAL_KEYS, strict=True)
    ]
    baseline_start = datetime.now(UTC) - timedelta(hours=1)
    baseline = {
        "startTime": baseline_start.isoformat(),
        "status": "transientFailure",
        "itemsProcessed": 1,
        "itemsFailed": 1,
        "warnings": [],
        "errors": [{"code": "DeploymentIdNotFound", "message": PRIVATE}],
    }
    state = SimpleNamespace(
        config=config,
        plan=plan,
        events=[],
        calls=[],
        mutations=[],
        runs=[],
        uploads=[],
        container_creates=[],
        responses=[],
        readiness=[],
        final_rows=[],
        final_change={},
        scanned={"work": [], "final": []},
        blobs={},
        work_rows=[],
        expected_records=[],
        expected_pdf_bytes={},
        derived_keys=[],
        change_on_download=set(),
        change_after_scan={"work": [], "final": []},
        fresh_work_overrides={},
        fresh_results={},
        work_paths=work_paths,
        final_paths=final_paths,
        baseline_start=baseline_start,
        definitions={
            path: service_definition(plan[key])
            for path, key in zip(work_paths, WORK_KEYS, strict=True)
        },
        expected_definitions={
            path: deepcopy(plan[key])
            for path, key in zip(
                work_paths + final_paths,
                WORK_KEYS + FINAL_KEYS,
                strict=True,
            )
        },
        statuses={
            plan["Indexer"]["name"]: {
                "status": "running",
                "lastResult": baseline,
                "executionHistory": [deepcopy(baseline)],
            }
        },
        container_missing=False,
        container_properties=SimpleNamespace(
            metadata={"rag_page_index": plan["IndexName"]},
            public_access=None,
            etag='"owned-container-etag"',
        ),
        source_key=(config["SourceContainer"], config["Sources"][0]["Key"]),
    )
    storage = MemoryStorage(state)
    source = storage.get_blob_client(*state.source_key)
    state.blobs[state.source_key] = {"data": binary, "etag": '"original-etag"'}
    state.expected_pdf_bytes[state.source_key] = binary
    parent = hashlib.sha256(source.url.encode()).hexdigest()
    for number, split in CU["split_pdf"](binary):
        name = f"pages/{parent}/{number:06d}.pdf"
        page_blob = MemoryBlob(state, plan["ContainerName"], name)
        state.derived_keys.append(page_blob.key)
        state.blobs[page_blob.key] = {"data": split, "etag": f'"derived-{number}-etag"'}
        state.expected_pdf_bytes[page_blob.key] = split
        content = (
            f"# Physical page {number}\n\n完整なページ。\n<table><tr><td>{number}</td></tr></table>"
        )
        state.expected_records.append(
            {
                "chunk_id": f"{parent}-page-{number}",
                "parent_id": parent,
                "content": content,
                "title": "guide.pdf",
                "url": source.url,
                "category": "manuals",
                "page_number": number,
                "page_number_end": number,
            }
        )
        for ordinal, fragment in enumerate((content[:25], content[25:])):
            state.work_rows.append(
                {
                    "chunk_id": f"work-page-{number}-fragment-{ordinal}",
                    "parent_id": name,
                    "url": page_blob.url,
                    "ordinal": ordinal,
                    "page_number": 1,
                    "page_number_end": 1,
                    "content": fragment,
                    "@search.score": 1.0,
                }
            )
    state.work_rows.reverse()
    state.credential = Mock(name="offline-cli-credential")
    state.credential.get_token.side_effect = AssertionError("No Azure token requests are allowed")
    cli = Mock(return_value=state.credential)
    blob_client = Mock(return_value=storage)
    search = Mock(return_value=MemorySearch(state))

    def readiness_factory(actual_config, credential):
        assert actual_config is config and credential is state.credential

        def check(*, probe=False):
            state.readiness.append(probe)
            state.events.append(("readiness", probe))
            if probe:
                assert_pdf_checks(state)
                assert not state.runs and not state.mutations and not state.uploads

        return SimpleNamespace(check=Mock(side_effect=check))

    readiness = Mock(side_effect=readiness_factory)
    globals_ = CU["run_ingestion"].__globals__
    for name, replacement in (
        ("AzureCliCredential", cli),
        ("BlobServiceClient", blob_client),
        ("SearchAPI", search),
        ("CUReadiness", readiness),
    ):
        monkeypatch.setitem(globals_, name, replacement)
    # run_ingestion imports the SDK factories locally, so patch their exports too.
    monkeypatch.setattr(azure.identity, "AzureCliCredential", cli)
    monkeypatch.setattr(azure.storage.blob, "BlobServiceClient", blob_client)
    monkeypatch.setattr(CU["time"], "sleep", Mock(side_effect=AssertionError("Unexpected sleep")))

    def run(*, preflight_only=False):
        before = deepcopy(config)
        try:
            CU["run_ingestion"](config, preflight_only=preflight_only)
        finally:
            assert config == before, "Resume must not mutate the supplied plan"

    state.run = run
    yield state
    cli.assert_called_once_with(subscription=SUBSCRIPTION)
    blob_client.assert_called_once_with(config["StorageEndpoint"], credential=state.credential)
    search.assert_called_once_with(config["SearchEndpoint"], state.credential, 17)
    state.credential.get_token.assert_not_called()
    assert all(actual == snapshot for actual, snapshot in state.responses)
    assert not state.container_creates
    assert all(key[1].startswith("assembled/") for key, _, _ in state.uploads)


def assert_no_mutation(state):
    assert not state.mutations and not state.runs and not state.uploads
    assert not state.container_creates and not state.final_rows
    assert True not in state.readiness
    assert not Path(state.config["ReportPath"]).exists()
    assert all(method == "GET" for method, _, _, _ in state.calls)


def assert_work_run_only(state):
    assert state.runs == [resource_path("indexers", state.plan["Indexer"]) + "/search.run"]
    assert not state.mutations and not state.uploads and not state.final_rows
    assert not Path(state.config["ReportPath"]).exists()


@pytest.mark.parametrize("probe", [False, True])
def test_resume_reuses_exact_pdfs_and_work_pipeline_then_publishes_verified_pages(resume, probe):
    resume.config["ProbeCUReadiness"] = probe
    before = deepcopy(resume.blobs)
    resume.run()
    assert_pdf_checks(resume)
    assert resume.readiness == ([False, True] if probe else [False])
    assert resume.runs == [resource_path("indexers", resume.plan["Indexer"]) + "/search.run"]
    assert [path for _, path, _ in resume.mutations] == resume.final_paths
    assert [(method, path) for method, path, _, _ in resume.calls[:8]] == [
        ("GET", path) for path in resume.work_paths + resume.final_paths
    ]
    for key, entry in before.items():
        assert resume.blobs[key] == entry
        assert len([event for event in resume.events if event[:2] == ("properties", key)]) == 4
    for key in resume.derived_keys:
        page = PdfReader(BytesIO(resume.blobs[key]["data"])).pages
        assert len(page) == 1 and b"physical-" in page[0].get_contents().get_data()
    assert resume.scanned["work"] == resume.work_rows
    assert [
        body["skip"]
        for method, path, body, _ in resume.calls
        if method == "POST"
        and path == resource_path("indexes", resume.plan["WorkIndex"]) + "/docs/search.post.search"
    ] == [0, 2]
    assembled = [json.loads(binary) for _, binary, _ in resume.uploads]
    assert assembled == resume.expected_records
    assert [key[1] for key, _, _ in resume.uploads] == [
        f"assembled/{row['chunk_id']}.json" for row in resume.expected_records
    ]
    assert sorted(resume.scanned["final"], key=lambda row: row["page_number"]) == [
        row | {"@search.score": 1.0, "content_vector": [0.25] * 1536}
        for row in resume.expected_records
    ]
    embedding_path = resource_path("indexers", resume.plan["EmbeddingIndexer"])
    assert [
        (method, path)
        for method, path, _, _ in resume.calls
        if path in (embedding_path, embedding_path + "/search.run")
    ] == [
        ("GET", embedding_path),
        ("PUT", embedding_path),
    ]
    report = json.loads(Path(resume.config["ReportPath"]).read_text(encoding="utf-8"))
    assert {
        key: report[key]
        for key in (
            "index",
            "work_index",
            "page_container",
            "documents",
            "pages",
            "cross_page_records",
            "duplicate_document_pages",
            "html_table_pages",
        )
    } == {
        "index": resume.plan["IndexName"],
        "work_index": resume.plan["WorkIndexName"],
        "page_container": resume.plan["ContainerName"],
        "documents": 1,
        "pages": 2,
        "cross_page_records": 0,
        "duplicate_document_pages": 0,
        "html_table_pages": 2,
    }
    for key, name, processed in (
        ("cu_execution", resume.plan["Indexer"]["name"], 2),
        ("embedding_execution", resume.plan["EmbeddingIndexer"]["name"], 2),
    ):
        assert report[key] == {
            "startTime": resume.fresh_results[name]["startTime"],
            "itemsProcessed": processed,
            "expectedPages": 2,
        }
        assert datetime.fromisoformat(report[key]["startTime"]) > resume.baseline_start
    assert report["page_hashes"] == [
        {
            "chunk_id": row["chunk_id"],
            "url": row["url"],
            "page": row["page_number"],
            "parent_id": row["parent_id"],
            "title": row["title"],
            "category": row["category"],
            "sha256": hashlib.sha256(row["content"].encode("utf-8")).hexdigest(),
        }
        for row in resume.expected_records
    ]
    assert PRIVATE not in json.dumps(report)


def test_resume_preflight_validates_derived_pdfs_without_writes_or_paid_probe(resume):
    resume.config["ProbeCUReadiness"] = True
    before = deepcopy(resume.blobs)
    resume.run(preflight_only=True)
    assert_pdf_checks(resume)
    assert_no_mutation(resume)
    assert resume.readiness == [False]
    assert resume.blobs == before
    assert not resume.scanned["work"] and not resume.scanned["final"]


@pytest.mark.parametrize("mode", ["indexingResetDocs", "indexingResync", "reset"])
def test_resume_refuses_pending_reset_state(resume, mode):
    state = resume.statuses[resume.plan["Indexer"]["name"]]
    if mode == "reset":
        state["lastResult"]["status"] = "reset"
    else:
        state["currentState"] = {"mode": mode, "resetDocumentKeys": ["private"]}
    with pytest.raises(CU["IngestionError"], match="reset/resync"):
        resume.run()
    assert not resume.runs and not resume.mutations and not resume.uploads


@pytest.mark.parametrize("behavior", ["knowledgeStore", "executionEnvironment"])
def test_resume_rejects_unrequested_behavior_before_probe(resume, behavior):
    if behavior == "knowledgeStore":
        resume.definitions[resume.work_paths[2]][behavior] = {"storageConnectionString": "private"}
    else:
        resume.definitions[resume.work_paths[3]]["parameters"]["configuration"][behavior] = (
            "private"
        )
    resume.config["ProbeCUReadiness"] = True
    with pytest.raises(CU["IngestionError"], match="unconfigured behavior"):
        resume.run()
    assert not resume.runs and not resume.mutations and not resume.readiness


def test_clean_incremental_resume_allowed_only_without_unresolved_history(resume):
    baseline = resume.statuses[resume.plan["Indexer"]["name"]]
    for run in [baseline["lastResult"], *baseline["executionHistory"]]:
        run.update(status="success", itemsFailed=0, errors=[], warnings=[], itemsProcessed=2)
    resume.fresh_work_overrides = {"itemsProcessed": 1}
    resume.run()
    report = json.loads(Path(resume.config["ReportPath"]).read_text(encoding="utf-8"))
    assert report["cu_execution"]["itemsProcessed"] == 1


def test_historical_warning_then_unrelated_success_does_not_clear_gate(resume):
    baseline = resume.statuses[resume.plan["Indexer"]["name"]]
    good = deepcopy(baseline["lastResult"])
    good.update(
        startTime=(resume.baseline_start + timedelta(seconds=2)).isoformat(),
        status="success",
        itemsFailed=0,
        errors=[],
        warnings=[],
        itemsProcessed=1,
    )
    baseline["lastResult"] = good
    baseline["executionHistory"].insert(0, good)
    resume.fresh_work_overrides = {"itemsProcessed": 0}
    with pytest.raises(CU["IngestionError"], match="previously failed"):
        resume.run()
    assert len(resume.runs) == 1 and not resume.mutations and not resume.uploads


@pytest.mark.parametrize(
    "fault",
    [
        "work-field",
        "source-resource",
        "source-prefix",
        "billing",
        "model",
        "indexer-settings",
    ],
)
def test_resume_definition_mismatch_never_mutates_or_probes(resume, fault):
    index, source, skills, indexer = [resume.definitions[path] for path in resume.work_paths]
    if fault == "work-field":
        index["fields"][0]["type"] = "Edm.String"
    elif fault == "source-resource":
        source["credentials"]["connectionString"] = "ResourceId=/different/storage;"
    elif fault == "source-prefix":
        source["container"]["query"] = "assembled/"
    elif fault == "billing":
        skills["cognitiveServices"]["subdomainUrl"] = "https://other.services.ai.azure.com"
    elif fault == "model":
        skills["skills"][0]["modelDeployment"] = "other-deployment"
    else:
        indexer["parameters"]["configuration"]["allowSkillsetToReadFileData"] = False
    resume.config["ProbeCUReadiness"] = True
    with pytest.raises(CU["IngestionError"], match="differs"):
        resume.run()
    assert_no_mutation(resume)
    assert not resume.readiness


@pytest.mark.parametrize("key", WORK_KEYS)
def test_resume_requires_every_existing_work_definition(resume, key):
    del resume.definitions[resource_path(KINDS[WORK_KEYS.index(key)], resume.plan[key])]
    with pytest.raises(CU["IngestionError"], match="complete existing CU work pipeline"):
        resume.run()
    assert_no_mutation(resume)


@pytest.mark.parametrize("key", FINAL_KEYS)
def test_resume_refuses_any_partially_created_final_pipeline(resume, key):
    path = resource_path(KINDS[FINAL_KEYS.index(key)], resume.plan[key])
    resume.definitions[path] = {"name": resume.plan[key]["name"], "fields": []}
    with pytest.raises(CU["IngestionError"], match="only the CU work stage"):
        resume.run()
    assert_no_mutation(resume)


@pytest.mark.parametrize(
    "credentials",
    [
        {},
        {"connectionString": None},
        {"connectionString": "***"},
    ],
)
def test_resume_masked_datasource_credentials_fail_closed(resume, credentials):
    resume.definitions[resume.work_paths[1]]["credentials"] = deepcopy(credentials)
    with pytest.raises(CU["IngestionError"], match="differs"):
        resume.run()
    assert_no_mutation(resume)


def test_existing_work_pipeline_requires_explicit_resume_opt_in(resume):
    del resume.config["ResumePageIngestion"]
    with pytest.raises(CU["IngestionError"], match="never overwritten"):
        resume.run()
    assert_no_mutation(resume)


def test_resume_requires_explicit_owned_container_option(resume):
    resume.config["ProvisionPageContainer"] = False
    with pytest.raises(CU["IngestionError"], match="explicitly owned private"):
        resume.run()
    assert_no_mutation(resume)
    assert not resume.calls


@pytest.mark.parametrize(
    "fault,preflight_only",
    [
        ("missing-container", False),
        ("unowned", False),
        ("public", False),
        ("source-hash", False),
        ("derived-hash", False),
        ("derived-etag", False),
        ("extra", False),
        ("missing", False),
        ("assembled", False),
        ("missing-container", True),
        ("derived-hash", True),
        ("extra", True),
        ("missing", True),
    ],
)
def test_resume_pdf_and_container_validation_fails_before_any_mutation(
    resume,
    fault,
    preflight_only,
):
    if fault == "missing-container":
        resume.container_missing = True
    elif fault == "unowned":
        resume.container_properties.metadata["rag_page_index"] = "different-index"
    elif fault == "public":
        resume.container_properties.public_access = "blob"
    elif fault in ("source-hash", "derived-hash"):
        key = resume.source_key if fault == "source-hash" else resume.derived_keys[-1]
        resume.blobs[key]["data"] += b"\n% changed PDF bytes"
    elif fault == "derived-etag":
        resume.change_on_download.add(resume.derived_keys[-1])
    elif fault == "missing":
        del resume.blobs[resume.derived_keys[-1]]
    else:
        name = "assembled/stale.json" if fault == "assembled" else "pages/extra/000003.pdf"
        resume.blobs[(resume.plan["ContainerName"], name)] = {
            "data": b"unexpected",
            "etag": '"unexpected-etag"',
        }
    resume.config["ProbeCUReadiness"] = True
    errors = (
        (CU["IngestionError"], ResourceNotFoundError)
        if fault == "missing-container"
        else (CU["IngestionError"],)
    )
    with pytest.raises(errors):
        resume.run(preflight_only=preflight_only)
    assert_no_mutation(resume)


def test_resume_already_running_work_indexer_is_not_replayed(resume):
    status = resume.statuses[resume.plan["Indexer"]["name"]]
    status["lastResult"]["status"] = "inProgress"
    with pytest.raises(CU["IngestionError"], match="already executing"):
        resume.run()
    assert_pdf_checks(resume)
    assert_no_mutation(resume)


@pytest.mark.parametrize("fault", ["zero-items", "fresh-warnings", "fresh-cu-errors"])
def test_resume_fresh_execution_must_clear_previous_cu_failure_before_publication(
    resume,
    capsys,
    fault,
):
    if fault == "zero-items":
        resume.fresh_work_overrides = {"itemsProcessed": 0}
    elif fault == "fresh-warnings":
        resume.fresh_work_overrides = {"warnings": [{"message": PRIVATE}]}
    else:
        resume.fresh_work_overrides = {
            "status": "transientFailure",
            "itemsFailed": 1,
            "errors": [{"code": "DeploymentIdNotFound", "message": PRIVATE}],
        }
    with pytest.raises(CU["IngestionError"]) as caught:
        resume.run()
    assert_work_run_only(resume)
    assert not resume.scanned["work"]
    assert_pdf_checks(resume)
    output = capsys.readouterr()
    assert PRIVATE not in str(caught.value) + output.out + output.err
    if fault == "zero-items":
        assert "previously failed" in str(caught.value)
    elif fault == "fresh-cu-errors":
        assert "DeploymentIdNotFound" in str(caught.value)


@pytest.mark.parametrize("fault", ["missing-page", "fragment-gap"])
def test_resume_incomplete_work_manifest_never_creates_final_resources(resume, fault):
    if fault == "missing-page":
        resume.work_rows = [row for row in resume.work_rows if "page-2-" not in row["chunk_id"]]
    else:
        resume.work_rows = [
            row for row in resume.work_rows if row["chunk_id"] != "work-page-2-fragment-0"
        ]
    with pytest.raises(ValueError, match="Missing CU page|ordinals"):
        resume.run()
    assert_work_run_only(resume)
    assert resume.scanned["work"] == resume.work_rows


@pytest.mark.parametrize("stage", ["work", "final"])
@pytest.mark.parametrize("kind", ["original", "derived"])
def test_resume_rechecks_pdf_etags_before_publication_and_after_final_readback(resume, stage, kind):
    key = resume.source_key if kind == "original" else resume.derived_keys[-1]
    resume.change_after_scan[stage].append(key)
    with pytest.raises(CU["IngestionError"], match="changed"):
        resume.run()
    assert not Path(resume.config["ReportPath"]).exists()
    if stage == "work":
        assert_work_run_only(resume)
    else:
        assert [path for _, path, _ in resume.mutations] == resume.final_paths
        assert len(resume.uploads) == 2
        assert len(resume.scanned["final"]) == 2
    assert len(resume.runs) == 1


@pytest.mark.parametrize(
    "change",
    [
        {"content": "changed content"},
        {"url": "https://changed.example/guide.pdf"},
        {"chunk_id": "unexpected-page-id"},
    ],
)
def test_resume_changed_final_records_never_emit_a_verified_report(resume, change):
    resume.final_change = change
    with pytest.raises(CU["IngestionError"], match="changed|IDs do not match"):
        resume.run()
    assert [path for _, path, _ in resume.mutations] == resume.final_paths
    assert len(resume.uploads) == 2 and len(resume.runs) == 1
    assert not Path(resume.config["ReportPath"]).exists()
