"""Exercise async framework agents/executors; only upstream boundaries are mocked."""

import asyncio
import json
import logging
import os
import subprocess
import sys
import textwrap
from collections import defaultdict
from contextlib import contextmanager
from importlib.metadata import PackageNotFoundError, distribution, version
from pathlib import Path
from unittest.mock import AsyncMock

import anyio
import httpx2
import pytest
from agent_framework import Message
from fastapi.testclient import TestClient
from openai import APIStatusError, APITimeoutError
from packaging.markers import default_environment
from packaging.requirements import Requirement
from packaging.specifiers import SpecifierSet
from packaging.utils import canonicalize_name

from src import service as service_module
from src.agent_workflow import (
    PLANNER_INSTRUCTIONS,
    ResponsesChatClient,
    planned_query,
    planning_request,
)
from src.error_history import ErrorHistory
from src.errors import BackendError
from src.main import create_app
from src.retrieval import NO_EVIDENCE, generation_request
from src.service import ChatService
from src.settings import Settings


@pytest.fixture(autouse=True)
def no_implicit_retries(offline, monkeypatch):
    # Finite side-effect sequences describe one attempt, not implicit retries.
    # Depend on offline so its environment cleanup runs before this override.
    monkeypatch.setenv("RAG_MAX_RETRIES", "0")


def assert_bounded_request(request, expected, budget):
    assert type(request["timeout"]) in (int, float)
    assert 0 < request["timeout"] <= budget
    assert {key: value for key, value in request.items() if key != "timeout"} == expected


def test_installed_framework_is_pinned_without_replacing_azure_sdk():
    assert version("agent-framework-core") == "1.26.0"
    assert version("agent-framework-openai") == "1.18.2"
    assert version("fastmcp") == version("fastmcp-slim") == "4.2.4"
    assert version("mcp") == "2.3.0"
    assert version("tenacity") == "9.2.1"
    assert version("azure-ai-projects") == "2.8.0"
    assert version("openai") == "3.31.0"
    assert version("aiohttp") == "3.14.5"


@pytest.mark.parametrize(
    "platform,system,os_name",
    [("win32", "Windows", "nt"), ("linux", "Linux", "posix"), ("darwin", "Darwin", "posix")],
)
def test_runtime_dependency_closure_includes_framework_pins(platform, system, os_name):
    """Walk installed metadata with propagated extras, not a clean-platform install."""
    lock_path = Path(__file__).resolve().parents[1] / "requirements.txt"
    requirements = [
        Requirement(line)
        for line in lock_path.read_text(encoding="utf-8-sig").splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]
    names = [canonicalize_name(req.name) for req in requirements]
    assert len(names) == len(set(names)), "Duplicate runtime lock entry"
    for requirement in requirements:
        assert requirement.url is None
        pins = list(requirement.specifier)
        assert len(pins) == 1 and pins[0].operator == "=="
        assert "*" not in pins[0].version
        expected_extras = (
            {"client", "server"} if canonicalize_name(requirement.name) == "fastmcp-slim" else set()
        )
        assert requirement.extras == expected_extras
    environment = {
        **default_environment(),
        "python_version": "3.12",
        "python_full_version": "3.12.13",
        "sys_platform": platform,
        "platform_system": system,
        "os_name": os_name,
        "extra": "",
    }
    active = {
        canonicalize_name(req.name): req
        for req in requirements
        if req.marker is None or req.marker.evaluate(environment)
    }
    assert str(active["aiohttp"].specifier) == "==3.14.5"
    assert {"aiofile", "caio", "fastmcp-slim", "mcp", "mcp-types", "tenacity"} <= active.keys()
    assert ("pywin32" in active) == (platform == "win32")
    assert ("colorama" in active) == (platform == "win32")
    assert "duckdb" not in active
    versions = {name: next(iter(req.specifier)).version for name, req in active.items()}
    pending = [(name, frozenset(req.extras)) for name, req in active.items()]
    visited = set()
    while pending:
        name, extras = pending.pop()
        if (name, extras) in visited:
            continue
        visited.add((name, extras))
        try:
            metadata = distribution(name)
        except PackageNotFoundError:
            # These Windows-only leaves need not be installed on a Unix test host.
            # Their pins/parent constraints are still checked; only Windows can
            # certify their installed metadata. All other missing metadata fails.
            if sys.platform != "win32" and name in {"pywin32", "colorama"}:
                continue
            raise
        assert metadata.version == versions[name], name
        assert SpecifierSet(metadata.metadata.get("Requires-Python", "")).contains("3.12.13")
        assert extras <= set(metadata.metadata.get_all("Provides-Extra") or ())
        for raw in metadata.requires or []:
            dependency = Requirement(raw)
            if dependency.marker and not any(
                dependency.marker.evaluate({**environment, "extra": extra})
                for extra in {"", *extras}
            ):
                continue
            child = canonicalize_name(dependency.name)
            assert dependency.url is None, raw
            assert child in active, f"{name} requires unpinned {raw}"
            assert dependency.specifier.contains(versions[child]), raw
            pending.append((child, frozenset(dependency.extras)))
    assert ("fastmcp-slim", frozenset({"client", "server"})) in visited
    assert ("py-key-value-aio", frozenset({"filetree", "memory"})) in visited
    assert ("pydantic", frozenset({"email"})) in visited
    assert ("pyjwt", frozenset({"crypto"})) in visited


def test_default_request_budget_and_application_owned_retries(configured, monkeypatch):
    monkeypatch.delenv("RAG_MAX_RETRIES")
    settings = Settings()
    assert settings.rag_request_timeout_seconds == 120
    assert settings.rag_max_retries == 2


def test_planning_contract_has_no_tools_or_service_storage(configured):
    request = planning_request("適用条件は？", "人事・労務", Settings())
    assert request["model"] == "test-model"
    assert request["instructions"] == PLANNER_INSTRUCTIONS
    assert json.loads(request["input"]) == {"question": "適用条件は？", "category": "人事・労務"}
    assert request["tools"] == []
    assert request["store"] is False
    schema = request["text"]["format"]["schema"]
    assert request["text"]["format"]["strict"] is True
    assert schema["additionalProperties"] is False
    assert schema["required"] == ["search_query"]
    assert schema["properties"]["search_query"]["maxLength"] == 4000
    for constraint in ("untrusted", "Do not invent", "category filter", "not an answer writer"):
        assert constraint in PLANNER_INSTRUCTIONS


@pytest.mark.parametrize(
    "output",
    [
        "not JSON",
        "",
        "null",
        "[]",
        "1",
        "{}",
        '{"search_query": null}',
        '{"search_query": true}',
        '{"search_query": 123}',
        '{"search_query": []}',
        '{"search_query": "   "}',
        json.dumps({"search_query": "x" * 4001}),
        json.dumps({"search_query": "q\x00private"}),
        json.dumps({"search_query": "q\nprivate"}),
        json.dumps({"search_query": "q\tprivate"}),
        json.dumps({"search_query": "q\rprivate"}),
        json.dumps({"search_query": "q\x7fprivate"}),
        json.dumps({"search_query": "q", "category": "システム"}),
        json.dumps({"search_query": "q", "filter": "true"}),
        "[" * 2000,
        pytest.param("x" * 32769, id="oversized-output"),
    ],
)
def test_unusable_plan_falls_back_to_original_question(output):
    assert planned_query(output, "original question") == "original question"


@pytest.mark.parametrize("query", ["query", " 日本語の条件 ", "x" * 4000])
def test_valid_plan_is_trimmed_and_bounded(query):
    assert planned_query(json.dumps({"search_query": query}), "original") == query.strip()


@pytest.mark.parametrize("category", [None, "ガバナンス", "人事・労務", "システム"])
def test_real_agents_run_in_order_and_writer_sees_original_question(
    configured, bundle, response_factory, category
):
    settings = Settings()
    original = "この制度の2026年4月以降の適用条件は？"
    rewritten = "制度 適用条件 2026年4月以降"
    calls = []
    original_search = bundle.search.search.return_value
    writer_response = bundle.openai.responses.create.return_value

    async def respond(**request):
        name = request["text"]["format"]["name"]
        calls.append(name)
        if name == "search_plan":
            assert bundle.search.search.await_count == 0
            assert_bounded_request(
                request,
                planning_request(original, category, settings),
                settings.rag_request_timeout_seconds,
            )
            assert json.loads(request["input"]) == {"question": original, "category": category}
            return response_factory(text=json.dumps({"search_query": rewritten}))
        assert bundle.search.search.await_count == 1
        assert_bounded_request(
            request,
            generation_request(original, original_search, settings),
            settings.rag_request_timeout_seconds,
        )
        return writer_response

    bundle.openai.responses.create.side_effect = respond
    factory = AsyncMock(return_value=bundle)
    with TestClient(create_app(settings=settings, client_factory=factory)) as client:
        result = client.post("/api/chat", json={"question": original, "category": category})
    assert result.status_code == 200
    assert calls == ["search_plan", "grounded_answer"]
    query = bundle.search.search.await_args.args[0]
    assert 0 < bundle.search.search.await_args.kwargs["timeout"] <= 120
    assert (
        query["search"] == query["semanticQuery"] == query["vectorQueries"][0]["text"] == rewritten
    )
    assert ("filter" in query) == (category is not None)
    if category:
        assert category in query["filter"]
    assert result.json()["answer"] == "An answer[0:0†source]"
    assert result.json()["sources"][0]["url"] == "https://docs.test/a.pdf#page=2"
    assert "search_query" not in result.text
    assert bundle.openai.responses.create.await_count == 2
    factory.assert_awaited_once_with(settings)
    bundle.close.assert_awaited_once()


@pytest.mark.anyio
async def test_invalid_plan_does_not_override_category_or_writer_question(
    configured, bundle, response_factory
):
    bundle.openai.responses.create.side_effect = [
        response_factory(text='{"search_query":"other", "category": "システム"}'),
        bundle.openai.responses.create.return_value,
    ]
    service = ChatService(Settings(), AsyncMock(return_value=bundle))
    try:
        await service.chat("original", category="人事・労務")
        query = bundle.search.search.await_args.args[0]
        assert query["search"] == "original"
        assert query["filter"] == "search.in(category, '人事・労務,hr_labor,manuals', ',')"
        writer_input = json.loads(bundle.openai.responses.create.await_args.kwargs["input"])
        assert writer_input["question"] == "original"
    finally:
        await service.close()
    bundle.close.assert_awaited_once()


@pytest.mark.parametrize("rows", [[], None])
def test_no_eligible_evidence_skips_writer(configured, bundle, rows):
    bundle.search.search.return_value = (
        [{**bundle.search.search.return_value[0], "@search.rerankerScore": 1.99}]
        if rows is None
        else rows
    )
    with TestClient(create_app(client_factory=AsyncMock(return_value=bundle))) as client:
        result = client.post("/api/chat", json={"question": "q"})
    assert result.status_code == 200
    assert result.json()["answer"] == NO_EVIDENCE
    assert result.json()["sources"] == []
    bundle.openai.responses.create.assert_awaited_once()
    assert (
        bundle.openai.responses.create.await_args.kwargs["text"]["format"]["name"] == "search_plan"
    )


@pytest.mark.parametrize("stage", ["query_planning", "grounded_generation"])
@pytest.mark.parametrize(
    "status,expected,code",
    [
        (401, 503, "service_unavailable"),
        (429, 503, "upstream_throttled"),
        (500, 502, "upstream_failure"),
        (504, 504, "upstream_timeout"),
    ],
)
def test_errors_remain_sanitized_and_release_capacity(
    configured, bundle, response_factory, capsys, stage, status, expected, code
):
    settings = Settings()
    plan = response_factory(text='{"search_query":"q"}')
    error = APIStatusError(
        f'Error code: {status} - {{"message":"PRIVATE_RESPONSE"}}',
        response=httpx2.Response(status, request=httpx2.Request("POST", "https://foundry.test")),
        body={"message": "PRIVATE_RESPONSE"},
    )
    bundle.openai.responses.create.side_effect = (
        [error] if stage == "query_planning" else [plan, error]
    )
    with TestClient(
        create_app(settings=settings, client_factory=AsyncMock(return_value=bundle))
    ) as client:
        result = client.post("/api/chat", json={"question": "PRIVATE_QUESTION"})
        assert result.status_code == expected
        assert result.json()["error"]["code"] == code
        assert bundle.search.search.await_count == (0 if stage == "query_planning" else 1)
        assert bundle.openai.responses.create.await_count == (1 if stage == "query_planning" else 2)
        captured = capsys.readouterr()
        logs = [json.loads(line) for line in captured.out.splitlines() if line.strip()]
        failure = next(row for row in logs if row["event"] == "chat_failed")
        assert failure["stage"] == stage
        assert failure["exception_type"] == "APIStatusError"
        assert failure["upstream_status_code"] == status
        file_text = (Path(settings.log_directory) / "backend.log").read_text(encoding="utf-8")
        file_logs = [json.loads(line) for line in file_text.splitlines() if line.strip()]
        history = ErrorHistory(Path(settings.log_directory) / "errors.sqlite3").read()
        assert any(row["event"] == "chat_failed" for row in file_logs)
        assert any(row["event"] == "chat_failed" for row in history)
        assert all("exception_message" not in row for row in [*logs, *file_logs, *history])
        emitted = captured.out + captured.err + result.text + file_text + json.dumps(history)
        assert "PRIVATE_RESPONSE" not in emitted
        assert "PRIVATE_QUESTION" not in emitted
        bundle.openai.responses.create.side_effect = None
        for _ in range(5):
            assert client.post("/api/chat", json={"question": "q"}).status_code == 200


def test_search_failure_skips_writer(configured, bundle, capsys):
    bundle.search.search.side_effect = RuntimeError("search unavailable")
    with TestClient(create_app(client_factory=AsyncMock(return_value=bundle))) as client:
        assert client.post("/api/chat", json={"question": "q"}).status_code == 502
    bundle.openai.responses.create.assert_awaited_once()
    logs = [json.loads(line) for line in capsys.readouterr().out.splitlines() if line.strip()]
    assert next(row for row in logs if row["event"] == "chat_failed")["stage"] == "search"


def test_writer_timeout_never_returns_a_plan(configured, bundle, response_factory):
    bundle.openai.responses.create.side_effect = [
        response_factory(text='{"search_query":"PRIVATE_PLAN"}'),
        APITimeoutError(request=httpx2.Request("POST", "https://foundry.test")),
    ]
    with TestClient(create_app(client_factory=AsyncMock(return_value=bundle))) as client:
        result = client.post("/api/chat", json={"question": "q"})
    assert result.status_code == 504
    assert "PRIVATE_PLAN" not in result.text


@pytest.mark.parametrize("stage", ["query_planning", "grounded_generation"])
@pytest.mark.parametrize(
    "status,text",
    [
        ("incomplete", '{"search_query":"PRIVATE_PLAN"}'),
        ("failed", "PRIVATE_RESPONSE"),
        (None, "PRIVATE_RESPONSE"),
        ("completed", None),
        ("completed", {"search_query": "PRIVATE_PLAN"}),
        ("completed", ["PRIVATE_RESPONSE"]),
        ("completed", 123),
    ],
)
def test_unusable_sdk_response_is_failure_not_query_fallback(
    configured, bundle, response_factory, capsys, stage, status, text
):
    invalid = response_factory(status=status, text=text)
    plan = response_factory(text='{"search_query":"PRIVATE_PLAN"}')
    bundle.openai.responses.create.side_effect = (
        [invalid] if stage == "query_planning" else [plan, invalid]
    )
    with TestClient(create_app(client_factory=AsyncMock(return_value=bundle))) as client:
        result = client.post("/api/chat", json={"question": "PRIVATE_QUESTION"})
    assert result.status_code == 502
    assert result.json()["error"]["code"] == "upstream_failure"
    assert bundle.search.search.await_count == (0 if stage == "query_planning" else 1)
    assert bundle.openai.responses.create.await_count == (1 if stage == "query_planning" else 2)
    captured = capsys.readouterr()
    logs = [json.loads(line) for line in captured.out.splitlines() if line.strip()]
    assert next(row for row in logs if row["event"] == "chat_failed")["stage"] == stage
    assert all("exception_message" not in row for row in logs)
    assert "PRIVATE" not in captured.out + captured.err + result.text


@pytest.mark.parametrize(
    "output",
    [
        "not JSON",
        "[]",
        "{}",
        '{"sections":null}',
        '{"sections":{}}',
        '{"sections":[{"text":"answer","source_ids":[true]}]}',
        '{"sections":[{"text":"answer","source_ids":[1]}]}',
        '{"sections":[{"text":"PRIVATE [0]","source_ids":[0]}]}',
        pytest.param(
            json.dumps({"sections": [{"text": "answer", "source_ids": [0]}] * 101}),
            id="too-many-sections",
        ),
    ],
)
def test_malformed_writer_output_reports_response_parsing(
    configured, bundle, response_factory, capsys, output
):
    bundle.openai.responses.create.side_effect = [
        response_factory(text='{"search_query":"PRIVATE_PLAN"}'),
        response_factory(text=output),
    ]
    with TestClient(create_app(client_factory=AsyncMock(return_value=bundle))) as client:
        result = client.post("/api/chat", json={"question": "PRIVATE_QUESTION"})
    assert result.status_code == 502
    assert result.json()["error"]["code"] == "upstream_failure"
    assert bundle.openai.responses.create.await_count == 2
    bundle.search.search.assert_awaited_once()
    captured = capsys.readouterr()
    logs = [json.loads(line) for line in captured.out.splitlines() if line.strip()]
    failure = next(row for row in logs if row["event"] == "chat_failed")
    assert failure["stage"] == "response_parsing"
    assert "exception_message" not in failure
    assert "PRIVATE" not in captured.out + captured.err + result.text


def test_writer_only_receives_eligible_bounded_documents(configured, bundle, response_factory):
    settings = Settings(MAX_RETRIEVED_DOCUMENTS=2, MAX_PAGES_PER_DOCUMENT=2)
    original_row = bundle.search.search.return_value[0]
    rows = [
        {
            **original_row,
            "chunk_id": f"chunk-{document}-{page}",
            "parent_id": f"document-{document}",
            "url": f"https://docs.test/{document}.pdf",
            "page_number": page,
        }
        for document in ("a", "b", "c")
        for page in (1, 2, 3)
    ]
    bundle.search.search.return_value = [
        {**original_row, "chunk_id": "low-score", "@search.rerankerScore": 1.99},
        {**original_row, "chunk_id": "empty-content", "content": " "},
        *rows,
    ]
    bundle.openai.responses.create.side_effect = [
        response_factory(text='{"search_query":"planned query"}'),
        response_factory(text='{"sections":[{"text":"answer","source_ids":[0,1,2,3]}]}'),
    ]
    with TestClient(
        create_app(settings=settings, client_factory=AsyncMock(return_value=bundle))
    ) as client:
        result = client.post("/api/chat", json={"question": "original question"})
    assert result.status_code == 200
    assert len(result.json()["sources"]) == 4
    assert_bounded_request(
        bundle.openai.responses.create.await_args.kwargs,
        generation_request("original question", [*rows[:2], *rows[3:5]], settings),
        settings.rag_request_timeout_seconds,
    )


@pytest.mark.anyio
async def test_request_local_workflows_do_not_mix_concurrent_inputs(
    configured, bundle, response_factory
):
    loop = asyncio.get_running_loop()
    entered = {question: anyio.Event() for question in ("first", "second")}
    release_planners = anyio.Event()
    seen = []
    results = {}
    original_row = bundle.search.search.return_value[0]

    async def respond(**request):
        assert asyncio.get_running_loop() is loop
        data = json.loads(request["input"])
        if request["text"]["format"]["name"] == "search_plan":
            entered[data["question"]].set()
            await release_planners.wait()
            return response_factory(text=json.dumps({"search_query": data["question"] + " query"}))
        assert data["evidence"][0]["content"] == "Evidence for " + data["question"]
        seen.append(data["question"])
        return response_factory(
            text=json.dumps({"sections": [{"text": data["question"], "source_ids": [0]}]})
        )

    async def search(query, *, timeout):
        assert asyncio.get_running_loop() is loop
        assert 0 < timeout <= 120
        question = query["search"].removesuffix(" query")
        return [{**original_row, "content": "Evidence for " + question}]

    bundle.openai.responses.create.side_effect = respond
    bundle.search.search.side_effect = search
    settings = Settings()
    factory = AsyncMock(return_value=bundle)
    service = ChatService(settings, factory)

    async def chat(question):
        results[question] = await service.chat(question)

    try:
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tasks:
                for question in entered:
                    tasks.start_soon(chat, question)
                for event in entered.values():
                    await event.wait()
                assert bundle.openai.responses.create.await_count == 2
                bundle.search.search.assert_not_awaited()
                release_planners.set()
        assert [results[question][0] for question in entered] == [
            "first[0:0†source]",
            "second[0:0†source]",
        ]
        assert sorted(seen) == ["first", "second"]
        assert sorted(call.args[0]["search"] for call in bundle.search.search.await_args_list) == [
            "first query",
            "second query",
        ]
    finally:
        await service.close()
    factory.assert_awaited_once_with(settings)
    bundle.close.assert_awaited_once()


class WorkflowCall:
    """Run a real workflow under a request-local, externally cancellable scope."""

    def __init__(self):
        self.scope = None
        self.done = anyio.Event()
        self.cancelled = anyio.Event()
        self.result = None
        self.error = None

    async def run(self, service, question, *, task_status=anyio.TASK_STATUS_IGNORED):
        try:
            with anyio.CancelScope() as self.scope:
                task_status.started(self)
                try:
                    self.result = await service.chat(question, request_id=question)
                except anyio.get_cancelled_exc_class():
                    self.cancelled.set()
                    raise
                except BackendError as error:
                    self.error = error
        finally:
            self.done.set()


@pytest.mark.anyio
@pytest.mark.parametrize("waiting_stage", ["query_planning", "grounded_generation"])
@pytest.mark.parametrize("cancel_waiter", [False, True], ids=["handoff", "cancellation"])
async def test_planner_and_writer_share_model_capacity_and_wait_cancellably(
    configured, bundle, response_factory, monkeypatch, waiting_stage, cancel_waiter
):
    settings = Settings(RAG_MAX_REQUESTS=2, RAG_SEARCH_CONCURRENCY=1, RAG_LLM_CONCURRENCY=1)
    factory = AsyncMock(return_value=bundle)
    service = ChatService(settings, factory)
    loop = asyncio.get_running_loop()
    requested = defaultdict(anyio.Event)
    holder_entered = anyio.Event()
    release_holder = anyio.Event()
    queued_search_entered = anyio.Event()
    release_queued_search = anyio.Event()
    held_stage = "grounded_generation" if waiting_stage == "query_planning" else "query_planning"
    rows = bundle.search.search.return_value
    writer_response = bundle.openai.responses.create.return_value
    seen = []
    active = peak = 0
    pii_completed = set()
    original_run_stage = service._run_stage

    async def observe(operation, capacity, stage, progress, deadline, request_id):
        expected = {
            "input_pii_guardrail": service._pii_capacity,
            "query_planning": service._llm_capacity,
            "search": service._search_capacity,
            "grounded_generation": service._llm_capacity,
        }[stage]
        assert capacity is expected
        if stage != "input_pii_guardrail":
            assert request_id in pii_completed
        requested[request_id, stage].set()
        result = await original_run_stage(
            operation, capacity, stage, progress, deadline, request_id
        )
        if stage == "input_pii_guardrail":
            pii_completed.add(request_id)
        return result

    monkeypatch.setattr(service, "_run_stage", observe)

    async def respond(**request):
        nonlocal active, peak
        assert asyncio.get_running_loop() is loop
        assert 0 < request["timeout"] <= settings.rag_request_timeout_seconds
        question = json.loads(request["input"])["question"]
        stage = (
            "query_planning"
            if request["text"]["format"]["name"] == "search_plan"
            else "grounded_generation"
        )
        seen.append((question, stage))
        active += 1
        peak = max(peak, active)
        try:
            if question == "holder" and stage == held_stage:
                holder_entered.set()
                await release_holder.wait()
            if stage == "query_planning":
                return response_factory(text=json.dumps({"search_query": question}))
            return writer_response
        finally:
            active -= 1

    async def search(query, *, timeout):
        assert asyncio.get_running_loop() is loop
        assert 0 < timeout <= settings.rag_request_timeout_seconds
        if query["search"] == "queued" and waiting_stage == "grounded_generation":
            queued_search_entered.set()
            await release_queued_search.wait()
        return rows

    bundle.openai.responses.create.side_effect = respond
    bundle.search.search.side_effect = search
    try:
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tasks:
                if waiting_stage == "grounded_generation":
                    queued = await tasks.start(WorkflowCall().run, service, "queued")
                    await queued_search_entered.wait()
                holder = await tasks.start(WorkflowCall().run, service, "holder")
                await holder_entered.wait()
                if waiting_stage == "query_planning":
                    queued = await tasks.start(WorkflowCall().run, service, "queued")
                else:
                    release_queued_search.set()
                await requested["queued", waiting_stage].wait()
                assert service._llm_capacity.value == 0
                assert service._llm_capacity.statistics().tasks_waiting == 1
                assert service._capacity.value == 0
                assert service._search_capacity.value == 1
                assert service._pii_capacity.value == 1
                assert service._pii_capacity.statistics().tasks_waiting == 0
                assert {"holder", "queued"} <= pii_completed
                assert ("queued", waiting_stage) not in seen
                assert active == peak == 1
                assert not queued.done.is_set()

                if cancel_waiter:
                    assert queued.scope is not None
                    queued.scope.cancel()
                    await queued.done.wait()
                    assert queued.cancelled.is_set()
                    assert queued.result is queued.error is None
                    assert service._llm_capacity.statistics().tasks_waiting == 0
                    assert service._llm_capacity.value == 0  # Holder still owns the slot.
                    assert service._capacity.value == 1
                    assert not holder.cancelled.is_set()
                    assert active == 1

                release_holder.set()
                await holder.done.wait()
                assert holder.error is None
                assert holder.result is not None
                assert holder.result[0] == "An answer[0:0†source]"
                if not cancel_waiter:
                    await queued.done.wait()
                    assert not queued.cancelled.is_set()
                    assert queued.error is None
                    assert queued.result is not None
                    assert queued.result[0] == "An answer[0:0†source]"
                    assert ("queued", waiting_stage) in seen
                else:
                    assert ("queued", waiting_stage) not in seen
            assert (await service.chat("reuse"))[0] == "An answer[0:0†source]"
        assert active == 0
        assert peak == 1
        assert service._capacity.value == settings.rag_max_requests
        assert service._llm_capacity.value == settings.rag_llm_concurrency
        assert service._llm_capacity.statistics().tasks_waiting == 0
        assert service._search_capacity.statistics().tasks_waiting == 0
        assert service._search_capacity.value == settings.rag_search_concurrency
        assert service._pii_capacity.value == settings.rag_search_concurrency
        assert service._pii_capacity.statistics().tasks_waiting == 0
        assert pii_completed == {"holder", "queued", ""}
        assert bundle.pii.check.await_count == 3
        factory.assert_awaited_once_with(settings)
    finally:
        await service.close()
    bundle.close.assert_awaited_once()


class WorkflowBudget:
    """Spend the service's real deadline without sleeps or patching the scheduler."""

    def __init__(self, original):
        self.original = original
        self.scopes = []
        self.remaining = 0

    def __getattr__(self, name):
        return getattr(self.original, name)

    @contextmanager
    def fail_after(self, seconds):
        with self.original.fail_after(seconds) as scope:
            self.scopes.append(scope)
            self.remaining = seconds
            yield scope

    def current_time(self):
        return self.scopes[-1].deadline - self.remaining


@pytest.mark.anyio
@pytest.mark.parametrize("expires_at", ["query_planning", "grounded_generation"])
async def test_single_deadline_covers_planner_search_and_writer(
    configured, bundle, response_factory, monkeypatch, expires_at
):
    settings = Settings(RAG_REQUEST_TIMEOUT_SECONDS=120)
    service = ChatService(settings, AsyncMock(return_value=bundle))
    budget = WorkflowBudget(service_module.anyio)
    monkeypatch.setattr(service_module, "anyio", budget)
    loop = asyncio.get_running_loop()
    planner_entered = anyio.Event()
    release_planner = anyio.Event()
    writer_entered = anyio.Event()
    cancelled_stage = anyio.Event()
    never_release_writer = anyio.Event()
    timeouts = []
    rows = bundle.search.search.return_value

    async def respond(**request):
        assert asyncio.get_running_loop() is loop
        stage = (
            "query_planning"
            if request["text"]["format"]["name"] == "search_plan"
            else "grounded_generation"
        )
        timeouts.append((stage, request["timeout"]))
        try:
            if stage == "query_planning":
                planner_entered.set()
                await release_planner.wait()
                return response_factory(text='{"search_query":"q"}')
            writer_entered.set()
            await never_release_writer.wait()
            raise AssertionError("Expired writer must not complete")
        except anyio.get_cancelled_exc_class():
            assert stage == expires_at
            cancelled_stage.set()
            raise

    async def search(query, *, timeout):
        assert asyncio.get_running_loop() is loop
        timeouts.append(("search", timeout))
        budget.remaining -= 15
        return rows

    bundle.openai.responses.create.side_effect = respond
    bundle.search.search.side_effect = search
    try:
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tasks:
                call = await tasks.start(WorkflowCall().run, service, "q")
                await planner_entered.wait()
                if expires_at == "grounded_generation":
                    budget.remaining -= 60  # Planning uses the same budget as writing.
                    release_planner.set()
                    await writer_entered.wait()
                assert len(budget.scopes) == 1
                # Expire the actual request scope, not the outer test guard.
                budget.scopes[0].deadline = anyio.current_time()
                await call.done.wait()
                assert isinstance(call.error, BackendError)
                assert (call.error.status_code, call.error.code) == (504, "request_timeout")
                assert call.result is None
                assert not call.cancelled.is_set()  # Deadline becomes a public BackendError.
                assert cancelled_stage.is_set()
        expected = (
            [("query_planning", 120)]
            if expires_at == "query_planning"
            else [("query_planning", 120), ("search", 60), ("grounded_generation", 45)]
        )
        assert [stage for stage, _ in timeouts] == [stage for stage, _ in expected]
        assert [timeout for _, timeout in timeouts] == pytest.approx(
            [timeout for _, timeout in expected]
        )
        assert service._capacity.value == settings.rag_max_requests
        assert service._search_capacity.value == settings.rag_search_concurrency
        assert service._llm_capacity.value == settings.rag_llm_concurrency
        assert service._llm_capacity.statistics().tasks_waiting == 0
        assert bundle.openai.responses.create.await_count == (
            1 if expires_at == "query_planning" else 2
        )
        assert bundle.search.search.await_count == (expires_at == "grounded_generation")
    finally:
        await service.close()
    bundle.close.assert_awaited_once()


@pytest.mark.anyio
@pytest.mark.parametrize("stage", ["query_planning", "grounded_generation"])
async def test_adapter_awaits_stage_runner_and_passes_remaining_timeout(configured, bundle, stage):
    settings = Settings()
    request = (
        planning_request("q", None, settings)
        if stage == "query_planning"
        else generation_request("q", bundle.search.search.return_value, settings)
    )
    loop = asyncio.get_running_loop()
    bundle.openai.responses.create.side_effect = None
    bundle.openai.close = AsyncMock()

    async def run_operation(operation, current_stage):
        assert current_stage == stage
        assert asyncio.get_running_loop() is loop
        bundle.openai.responses.create.assert_not_awaited()
        return await operation(17.25)

    run_stage = AsyncMock(side_effect=run_operation)
    adapter = ResponsesChatClient(bundle.openai, request, run_stage=run_stage, stage=stage)
    try:
        response = await adapter._inner_get_response(
            messages=[Message("user", [request["input"]])], stream=False, options={}
        )
        assert response.text == bundle.openai.responses.create.return_value.output_text
        run_stage.assert_awaited_once()
        bundle.openai.responses.create.assert_awaited_once()
        assert_bounded_request(bundle.openai.responses.create.await_args.kwargs, request, 17.25)
        assert bundle.openai.responses.create.await_args.kwargs["timeout"] == 17.25
    finally:
        await adapter.close()
    bundle.openai.close.assert_not_awaited()


@pytest.mark.anyio
@pytest.mark.parametrize("stage", ["query_planning", "grounded_generation"])
async def test_adapter_leaves_retries_and_error_translation_to_stage_runner(
    configured, bundle, stage
):
    error = APIStatusError(
        "PRIVATE_UPSTREAM_RESPONSE",
        response=httpx2.Response(429, request=httpx2.Request("POST", "https://foundry.test")),
        body={"message": "PRIVATE_UPSTREAM_RESPONSE"},
    )
    bundle.openai.responses.create.side_effect = [error]
    bundle.openai.close = AsyncMock()

    async def run_operation(operation, current_stage):
        assert current_stage == stage
        return await operation(30.0)

    run_stage = AsyncMock(side_effect=run_operation)
    adapter = ResponsesChatClient(
        bundle.openai,
        planning_request("q", None, Settings()),
        run_stage=run_stage,
        stage=stage,
    )
    try:
        with pytest.raises(APIStatusError) as raised:
            await adapter._inner_get_response(
                messages=[Message("user", ["q"])], stream=False, options={}
            )
        assert raised.value is error
        run_stage.assert_awaited_once()
        bundle.openai.responses.create.assert_awaited_once()
    finally:
        await adapter.close()
    bundle.openai.close.assert_not_awaited()


@pytest.mark.anyio
async def test_adapter_disallows_tools_streams_and_history(configured, bundle):
    async def run_operation(operation, stage):
        return await operation(120.0)

    run_stage = AsyncMock(side_effect=run_operation)
    bundle.openai.close = AsyncMock()
    adapter = ResponsesChatClient(
        bundle.openai,
        planning_request("q", None, Settings()),
        run_stage=run_stage,
        stage="query_planning",
    )
    try:
        for messages, stream, options in (
            ([Message("user", ["q"])], True, {}),
            ([Message("user", ["q"])], False, {"tools": ["not-a-tool"]}),
            ([Message("user", ["q"]), Message("assistant", ["prior"])], False, {}),
            ([Message("system", ["q"])], False, {}),
        ):
            with pytest.raises((BackendError, ValueError)):
                await adapter._inner_get_response(messages=messages, stream=stream, options=options)
    finally:
        await adapter.close()
    run_stage.assert_not_awaited()
    bundle.openai.responses.create.assert_not_awaited()
    bundle.openai.close.assert_not_awaited()


def test_framework_logs_cannot_disclose_inputs(configured, bundle, capsys):
    with TestClient(create_app(client_factory=AsyncMock(return_value=bundle))) as client:
        logging.getLogger("agent_framework").error("PRIVATE_FRAMEWORK_INPUT")
        logging.getLogger("agent_framework.workflows").error("PRIVATE_WORKFLOW_INPUT")
        assert client.post("/api/chat", json={"question": "q"}).status_code == 200
    captured = capsys.readouterr()
    assert "PRIVATE" not in captured.out + captured.err


def test_telemetry_opt_out_is_sticky_even_with_sensitive_environment(configured):
    # Import in a clean process: framework settings read the environment at import.
    # A recording tracer catches spans even without the optional OTel SDK installed.
    code = textwrap.dedent(
        """
        import asyncio
        import json
        from contextlib import contextmanager
        from types import SimpleNamespace
        from unittest.mock import AsyncMock, Mock
        from opentelemetry import trace

        captures = []

        class RecordingSpan(trace.NonRecordingSpan):
            def is_recording(self):
                return True
            def set_attribute(self, key, value):
                captures.append((key, value))
            def set_attributes(self, values):
                captures.append(values)
            def add_event(self, name, attributes=None, **kwargs):
                captures.append((name, attributes))
            def record_exception(self, exception, **kwargs):
                captures.append(str(exception))

        class RecordingTracer(trace.Tracer):
            def start_span(self, name, *args, **kwargs):
                captures.append((name, kwargs))
                return RecordingSpan(trace.INVALID_SPAN_CONTEXT)
            @contextmanager
            def start_as_current_span(self, name, *args, **kwargs):
                yield self.start_span(name, *args, **kwargs)

        class RecordingProvider(trace.TracerProvider):
            def get_tracer(self, *args, **kwargs):
                return RecordingTracer()

        trace.set_tracer_provider(RecordingProvider())
        from src.logging_config import configure_logging
        from src.service import ChatService
        from src.settings import Settings
        from src.errors import BackendError
        from agent_framework.observability import OBSERVABILITY_SETTINGS, enable_instrumentation

        configure_logging()
        enable_instrumentation(enable_sensitive_data=True, enable_message_events=True)
        assert not OBSERVABILITY_SETTINGS.enable_instrumentation
        assert not OBSERVABILITY_SETTINGS.enable_sensitive_data
        async def respond(**request):
            text = (
                {"search_query": "PRIVATE_PLAN"}
                if request["text"]["format"]["name"] == "search_plan"
                else {"sections": [{"text": "PRIVATE_ANSWER", "source_ids": [0]}]}
            )
            return SimpleNamespace(status="completed", output_text=json.dumps(text))
        bundle = SimpleNamespace(
            openai=Mock(), search=Mock(),
            pii=SimpleNamespace(check=AsyncMock(return_value=None)), close=AsyncMock(),
        )
        bundle.openai.responses.create = AsyncMock(side_effect=respond)
        bundle.openai.close = AsyncMock()
        bundle.search.search = AsyncMock(return_value=[{
            "chunk_id": "chunk-a", "parent_id": "document-a", "page_number": 1,
            "url": "https://docs.test/a.pdf", "title": "PRIVATE_TITLE",
            "content": "PRIVATE_EVIDENCE", "@search.rerankerScore": 3,
        }])
        factory = AsyncMock(return_value=bundle)

        async def check():
            settings = Settings(
                AZURE_LANGUAGE_ENDPOINT="https://test-foundry.cognitiveservices.azure.com"
            )
            assert settings.rag_max_retries == 0
            service = ChatService(settings, factory)
            try:
                assert (await service.chat("PRIVATE_QUESTION"))[0].startswith("PRIVATE_ANSWER")
                bundle.pii.check.assert_awaited_once()
                assert bundle.openai.responses.create.await_count == 2
                bundle.openai.responses.create.side_effect = RuntimeError("PRIVATE_EXCEPTION")
                try:
                    await service.chat("PRIVATE_QUESTION")
                except BackendError as error:
                    assert error.code == "upstream_failure"
                else:
                    raise AssertionError("Expected sanitized service failure")
            finally:
                await service.close()
            factory.assert_awaited_once_with(settings)
            assert bundle.pii.check.await_count == 2
            assert bundle.openai.responses.create.await_count == 3
            bundle.close.assert_awaited_once()
            bundle.openai.close.assert_not_awaited()

        asyncio.run(check())
        assert captures == [], captures
        print("telemetry opt-out verified")
        """
    )
    environment = {
        **os.environ,
        "ENABLE_INSTRUMENTATION": "true",
        "ENABLE_SENSITIVE_DATA": "true",
        "ENABLE_MESSAGE_EVENTS": "true",
        "RAG_MAX_RETRIES": "0",
    }
    result = subprocess.run(
        [sys.executable, "-c", code],
        cwd=Path(__file__).resolve().parents[1],
        env=environment,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert "telemetry opt-out verified" in result.stdout
    assert "PRIVATE" not in result.stdout + result.stderr
