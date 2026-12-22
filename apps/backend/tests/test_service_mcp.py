"""FastMCP contracts and local stdio privacy regressions; no model or external network."""

import json
import logging
import sys
from pathlib import Path
from unittest.mock import Mock

import anyio
import pytest
from fastmcp import Client
from mcp import ClientSession
from mcp.client.stdio import StdioServerParameters, stdio_client
from pydantic import ValidationError

from src.errors import BackendError
from src.service_catalog import MAX_NUMBER, ServiceCatalog, ServiceSearchResult, get_demo_candidates
from src.service_mcp import build_server, main

PRIVATE_MARKER = "PRIVATE_MCP_PROMPT_ARGUMENT_DATA_73ac"
INVALID_CONDITIONS = (
    "検索条件が不正です。カテゴリ・地域・タグは説明またはlist_*の許可値を指定し、"
    "数値条件を確認してください。"
)
CATALOG_UNAVAILABLE = "サービス情報を取得できませんでした。しばらくしてから再試行してください。"
TOOL_UNAVAILABLE = "検索処理を完了できませんでした。しばらくしてから再試行してください。"


@pytest.fixture
def child_logging_state():
    # main() owns child logging; a direct test must not disable pytest/parent logging.
    root = logging.getLogger()
    handlers = root.handlers[:]
    disabled = root.manager.disable
    # force=True closes replaced handlers; detach pytest's handlers before main.
    root.handlers[:] = []
    try:
        yield
    finally:
        root.handlers[:] = handlers
        logging.disable(disabled)


@pytest.fixture
def catalog():
    instance = ServiceCatalog(get_demo_candidates())
    try:
        yield instance
    finally:
        instance.close()


@pytest.mark.anyio
async def test_four_tools_annotations_and_all_parameter_descriptions_use_live_values():
    item = get_demo_candidates()[0].model_copy(
        update={
            "categories": ["LIVE_CATEGORY_ＣＡＦＥ"],
            "regions": ["LIVE_REGION"],
            "tags": ["LIVE_TAG_1", "LIVE_TAG_2"],
        }
    )
    catalog = ServiceCatalog([item])
    try:
        async with Client(build_server(catalog.database_path)) as client:
            tools = {tool.name: tool for tool in await client.list_tools()}
            assert set(tools) == {"search_services", "list_categories", "list_regions", "list_tags"}
            for tool in tools.values():
                assert tool.annotations.read_only_hint is True
                assert tool.annotations.destructive_hint is False
                assert tool.annotations.idempotent_hint is True
                assert tool.annotations.open_world_hint is False
                assert "Use" in tool.description
            search = tools["search_services"]
            properties = search.input_schema["properties"]
            assert set(properties) == {
                "categories",
                "regions",
                "tags",
                "keyword",
                "min_price",
                "max_price",
                "max_points",
                "sort_by",
                "limit",
            }
            assert all(properties[name].get("description") for name in properties)
            for field, labels in (
                ("categories", ["LIVE_CATEGORY_ＣＡＦＥ"]),
                ("regions", ["LIVE_REGION"]),
                ("tags", ["LIVE_TAG_1", "LIVE_TAG_2"]),
            ):
                description = properties[field]["description"]
                assert json.dumps(labels, ensure_ascii=False) in description
                assert "NFKC+casefold" in description
                assert ("ALL" if field == "tags" else "OR") in description
                assert "AND" in description
                array_schema = next(
                    schema for schema in properties[field]["anyOf"] if schema["type"] == "array"
                )
                assert array_schema["items"]["maxLength"] == 4000
            assert "serviceName OR summary" in properties["keyword"]["description"]
            keyword_schema = next(
                schema for schema in properties["keyword"]["anyOf"] if schema["type"] == "string"
            )
            assert keyword_schema["maxLength"] == 4000
            for field in ("min_price", "max_price"):
                assert "benefitPrice" in properties[field]["description"]
                assert "JPY" in properties[field]["description"]
                assert "Inclusive" in properties[field]["description"]
            points = properties["max_points"]["description"]
            assert "requiredPoints" in points and "points needed to purchase" in points
            assert "NULL" in points and "0 means points-free" in points
            assert "consum" not in points.casefold() and "JPY" not in points
            sorting = properties["sort_by"]["description"]
            assert "usageCount (uses)" in sorting
            assert "reviewRating (0..5)" in sorting
            assert "serviceId" in sorting and "NULL" in sorting
            assert properties["limit"]["minimum"] == 1
            assert properties["limit"]["maximum"] == 20
            assert properties["limit"]["default"] == 20
            output = search.output_schema["properties"]
            assert {"rows", "total_count", "truncated"} <= set(output)
            assert output["rows"]["maxItems"] == 20
            assert output["total_count"]["maximum"] == MAX_NUMBER
            assert "benefitPrice is the price in JPY" in search.description
            assert "requiredPoints is the points required to purchase" in search.description
            assert "separate from the JPY price" in search.description
            assert "usageCount is the use count" in search.description
            assert "reviewRating is the review rating in the range 0..5" in search.description
            assert "consum" not in search.description.casefold()
            assert "conver" not in search.description.casefold()
    finally:
        catalog.close()


@pytest.mark.anyio
async def test_search_returns_direct_typed_structured_content(catalog):
    async with Client(build_server(catalog.database_path)) as client:
        result = await client.call_tool("search_services", {})
        structured = result.structured_content
        assert structured is not None
        assert set(structured) == {"rows", "total_count", "truncated"}
        parsed = ServiceSearchResult.model_validate(structured)
        assert parsed.total_count == 24
        assert len(parsed.rows) == 20 and parsed.truncated
        assert parsed.model_dump() == catalog.search().model_dump()
        assert isinstance(structured["rows"][0]["categories"], str)
        assert isinstance(json.loads(structured["rows"][0]["regions"]), list)
        assert isinstance(structured["rows"][0]["tags"], str)


@pytest.mark.anyio
async def test_inclusive_boundary_and_count_with_limit_one(catalog):
    async with Client(build_server(catalog.database_path)) as client:
        result = await client.call_tool(
            "search_services",
            {
                "keyword": "ビュッフェ",
                "max_price": 3000,
                "limit": 1,
            },
        )
        assert result.structured_content["rows"][0]["serviceId"] == "S009"
        assert result.structured_content["total_count"] == 1
        assert result.structured_content["truncated"] is False
        truncated = await client.call_tool("search_services", {"limit": 1})
        assert len(truncated.structured_content["rows"]) == 1
        assert truncated.structured_content["total_count"] == 24
        assert truncated.structured_content["truncated"] is True


@pytest.mark.anyio
async def test_label_fallback_tools_return_database_distinct_values(catalog):
    async with Client(build_server(catalog.database_path)) as client:
        for name, expected in (
            ("list_categories", catalog.list_categories()),
            ("list_regions", catalog.list_regions()),
            ("list_tags", catalog.list_tags()),
        ):
            result = await client.call_tool(name, {})
            assert result.data == expected


@pytest.mark.anyio
@pytest.mark.parametrize(
    "arguments",
    [
        {"limit": 0},
        {"limit": 21},
        {"limit": True},
        {"limit": 1.5},
        {"limit": "1"},
        {"min_price": True},
        {"max_price": True},
        {"max_points": True},
        {"max_price": -1},
        {"max_points": MAX_NUMBER + 1},
        {"categories": ["unknown-category"]},
        {"regions": ["unknown-region"]},
        {"tags": ["unknown-tag"]},
        {"min_price": 3001, "max_price": 3000},
        {"categories": ["x" * 4001]},
        {"regions": ["x" * 4001]},
        {"tags": ["x" * 4001]},
        {"keyword": "x" * 4001},
        {"keyword": True},
        {"sort_by": "usageCount; DROP TABLE services"},
    ],
)
async def test_invalid_tool_arguments_are_errors_not_empty_success(catalog, arguments):
    async with Client(build_server(catalog.database_path)) as client:
        result = await client.call_tool("search_services", arguments, raise_on_error=False)
        assert result.is_error
        assert result.structured_content is None
        assert [content.text for content in result.content] == [INVALID_CONDITIONS]
        assert catalog.search().total_count == 24


@pytest.mark.anyio
@pytest.mark.parametrize("field", ["categories", "regions", "tags", "max_price", "sort_by"])
async def test_private_invalid_arguments_are_not_echoed_or_logged(catalog, field, capsys, caplog):
    argument = [PRIVATE_MARKER] if field in {"categories", "regions", "tags"} else PRIVATE_MARKER
    with caplog.at_level(logging.WARNING):
        async with Client(build_server(catalog.database_path)) as client:
            result = await client.call_tool(
                "search_services", {field: argument}, raise_on_error=False
            )
            assert result.is_error and result.structured_content is None
            assert [content.text for content in result.content] == [INVALID_CONDITIONS]
            recovered = await client.call_tool("list_categories", {})
            assert recovered.data == catalog.list_categories()
            assert not (await client.call_tool("search_services", {})).is_error
    captured = capsys.readouterr()
    assert PRIVATE_MARKER not in captured.out + captured.err + caplog.text


@pytest.mark.anyio
@pytest.mark.parametrize(
    ("method", "tool"),
    [
        ("search", "search_services"),
        ("list_categories", "list_categories"),
        ("list_regions", "list_regions"),
        ("list_tags", "list_tags"),
    ],
)
@pytest.mark.parametrize("failure", ["value", "validation", "backend", "unexpected"])
async def test_all_catalog_tool_failures_are_fixed_safe_errors(
    catalog, monkeypatch, capsys, caplog, method, tool, failure
):
    server = build_server(catalog.database_path)
    if failure == "validation":
        error = ValidationError.from_exception_data(
            PRIVATE_MARKER,
            [{"type": "int_type", "loc": (PRIVATE_MARKER,), "input": PRIVATE_MARKER}],
        )
    else:
        error = {
            "value": ValueError(PRIVATE_MARKER),
            "backend": BackendError(503, PRIVATE_MARKER, PRIVATE_MARKER),
            "unexpected": RuntimeError(PRIVATE_MARKER),
        }[failure]
    expected = (
        INVALID_CONDITIONS
        if failure in {"value", "validation"}
        else CATALOG_UNAVAILABLE
        if failure == "backend"
        else TOOL_UNAVAILABLE
    )
    monkeypatch.setattr(ServiceCatalog, method, Mock(side_effect=error))
    with caplog.at_level(logging.WARNING):
        async with Client(server) as client:
            result = await client.call_tool(tool, {}, raise_on_error=False)
    assert result.is_error and result.structured_content is None
    assert [content.text for content in result.content] == [expected]
    captured = capsys.readouterr()
    assert PRIVATE_MARKER not in captured.out + captured.err + caplog.text


@pytest.mark.anyio
async def test_real_stdio_invalid_private_arguments_never_reach_child_stderr(
    catalog, tmp_path, capsys, caplog
):
    parameters = StdioServerParameters(
        command=sys.executable,
        args=["-m", "src.service_mcp", "--database", str(catalog.database_path)],
        cwd=str(Path(__file__).resolve().parents[1]),
        env={
            "PYTHONUTF8": "1",
            "PYTHONIOENCODING": "utf-8",
            # Even an operator's debug setting must not log prompt/tool contents.
            "FASTMCP_LOG_LEVEL": "DEBUG",
        },
    )
    with (tmp_path / "child-stderr.log").open("w+", encoding="utf-8") as child_stderr:
        with anyio.fail_after(30):
            async with (
                stdio_client(parameters, errlog=child_stderr) as (reader, writer),
                ClientSession(reader, writer, read_timeout_seconds=10) as client,
            ):
                await client.initialize()
                tools = {tool.name: tool for tool in (await client.list_tools()).tools}
                assert (
                    "Allowed values:"
                    in (
                        tools["search_services"].input_schema["properties"]["categories"][
                            "description"
                        ]
                    )
                )
                for arguments in (
                    {"categories": [PRIVATE_MARKER], "keyword": PRIVATE_MARKER},
                    {"regions": [PRIVATE_MARKER]},
                    {"tags": [PRIVATE_MARKER]},
                    {"max_price": PRIVATE_MARKER},
                    {"sort_by": PRIVATE_MARKER},
                ):
                    result = await client.call_tool("search_services", arguments)
                    assert result.is_error and result.structured_content is None
                    assert [content.text for content in result.content] == [INVALID_CONDITIONS]
                allowed = await client.call_tool("list_categories", {})
                assert not allowed.is_error
                recovered = await client.call_tool("search_services", {"limit": 1})
                assert not recovered.is_error
                assert recovered.structured_content["total_count"] == 24
        child_stderr.seek(0)
        stderr = child_stderr.read()
    assert PRIVATE_MARKER not in stderr
    assert stderr == ""
    captured = capsys.readouterr()
    assert PRIVATE_MARKER not in captured.out + captured.err + caplog.text


@pytest.mark.anyio
@pytest.mark.parametrize("failure", ["backend", "unexpected"])
async def test_real_stdio_catalog_failures_never_log_private_exception_details(
    catalog, tmp_path, capsys, caplog, failure
):
    # Fault injection stays in the test child: production runs the normal module.
    # Patch after build_server's schema discovery so every actual tool can fail.
    child_code = f"""
import logging
from src import service_mcp
from src.errors import BackendError
from src.service_catalog import ServiceCatalog

original_build = service_mcp.build_server

def fail(*args, **kwargs):
    try:
        raise RuntimeError({PRIVATE_MARKER!r})
    except RuntimeError:
        logging.getLogger('fastmcp').critical({PRIVATE_MARKER!r}, exc_info=True)
    if {failure!r} == 'backend':
        raise BackendError(503, {PRIVATE_MARKER!r}, {PRIVATE_MARKER!r})
    raise RuntimeError({PRIVATE_MARKER!r})

def build(path):
    server = original_build(path)
    for method in ('search', 'list_categories', 'list_regions', 'list_tags'):
        setattr(ServiceCatalog, method, fail)
    return server

service_mcp.build_server = build
service_mcp.main()
"""
    parameters = StdioServerParameters(
        command=sys.executable,
        args=["-c", child_code, "--database", str(catalog.database_path)],
        cwd=str(Path(__file__).resolve().parents[1]),
        env={
            "PYTHONUTF8": "1",
            "PYTHONIOENCODING": "utf-8",
            "FASTMCP_LOG_LEVEL": "DEBUG",
        },
    )
    expected = CATALOG_UNAVAILABLE if failure == "backend" else TOOL_UNAVAILABLE
    with (tmp_path / "child-stderr.log").open("w+", encoding="utf-8") as child_stderr:
        with anyio.fail_after(30):
            async with (
                stdio_client(parameters, errlog=child_stderr) as (reader, writer),
                ClientSession(reader, writer, read_timeout_seconds=10) as client,
            ):
                await client.initialize()
                for tool in ("search_services", "list_categories", "list_regions", "list_tags"):
                    arguments = {"keyword": PRIVATE_MARKER} if tool == "search_services" else {}
                    result = await client.call_tool(tool, arguments)
                    assert result.is_error and result.structured_content is None
                    assert [content.text for content in result.content] == [expected]
        child_stderr.seek(0)
        stderr = child_stderr.read()
    assert PRIVATE_MARKER not in stderr
    assert stderr == ""
    captured = capsys.readouterr()
    assert PRIVATE_MARKER not in captured.out + captured.err + caplog.text


@pytest.mark.anyio
async def test_mcp_never_reimports_csv_and_every_connection_is_read_only(catalog, monkeypatch):
    from src import service_catalog as catalog_module

    monkeypatch.setattr(
        catalog_module,
        "get_demo_candidates",
        Mock(side_effect=AssertionError("MCP must not reload the CSV")),
    )
    connect = catalog_module.sqlite3.connect
    calls = []

    def recording_connect(database, *args, **kwargs):
        calls.append((database, kwargs))
        return connect(database, *args, **kwargs)

    monkeypatch.setattr(catalog_module.sqlite3, "connect", recording_connect)
    before = catalog.database_path.read_bytes()
    async with Client(build_server(catalog.database_path)) as client:
        await client.call_tool("search_services", {"max_points": 0})
        await client.call_tool("list_tags", {})
    assert calls
    assert all(path.endswith("?mode=ro") and kwargs["uri"] for path, kwargs in calls)
    assert catalog.database_path.read_bytes() == before


def test_build_server_requires_absolute_existing_database(tmp_path):
    with pytest.raises(ValueError, match="absolute"):
        build_server("relative.db")
    missing = tmp_path / "missing.db"
    with pytest.raises(BackendError):
        build_server(missing)
    assert not missing.exists()


def test_stdio_entrypoint_disables_library_logging_without_printing(
    catalog, monkeypatch, capsys, child_logging_state
):
    server = Mock()
    build = Mock(return_value=server)
    monkeypatch.setattr("src.service_mcp.build_server", build)
    child_logger = logging.getLogger("fastmcp.test_private_child")
    handler = logging.StreamHandler(sys.stderr)
    monkeypatch.setattr(child_logger, "handlers", [handler])
    monkeypatch.setattr(child_logger, "propagate", False)
    child_logger.setLevel(logging.DEBUG)

    def run(**kwargs):
        assert logging.root.manager.disable == logging.CRITICAL
        assert len(logging.getLogger().handlers) == 1
        assert isinstance(logging.getLogger().handlers[0], logging.NullHandler)
        # A non-propagating FastMCP handler and a logger created after main starts
        # must both stay silent, including exception tracebacks at CRITICAL.
        for logger in (child_logger, logging.getLogger("mcp.new_private_child")):
            for level in (
                logging.DEBUG,
                logging.INFO,
                logging.WARNING,
                logging.ERROR,
                logging.CRITICAL,
            ):
                try:
                    raise RuntimeError(PRIVATE_MARKER)
                except RuntimeError:
                    logger.log(level, "%s", PRIVATE_MARKER, exc_info=True)

    server.run.side_effect = run
    main(["--database", str(catalog.database_path)])
    build.assert_called_once_with(catalog.database_path)
    server.run.assert_called_once_with(transport="stdio", show_banner=False, log_level=None)
    captured = capsys.readouterr()
    assert captured.out == captured.err == ""


@pytest.mark.parametrize("stage", ["build", "run"])
@pytest.mark.parametrize("failure", ["backend", "unexpected"])
def test_stdio_entrypoint_failures_emit_only_fixed_diagnostics(
    catalog, monkeypatch, capsys, child_logging_state, stage, failure
):
    error = (
        BackendError(503, PRIVATE_MARKER, PRIVATE_MARKER)
        if failure == "backend"
        else RuntimeError(PRIVATE_MARKER)
    )
    server = Mock()
    build = Mock(return_value=server)
    (build if stage == "build" else server.run).side_effect = error
    monkeypatch.setattr("src.service_mcp.build_server", build)
    with pytest.raises(SystemExit) as raised:
        main(["--database", str(catalog.database_path)])
    assert raised.value.code == 1
    captured = capsys.readouterr()
    assert captured.out == ""
    assert captured.err == (
        "service-catalog: startup or execution failed; verify the database and retry.\n"
    )
    assert PRIVATE_MARKER not in captured.err


@pytest.mark.parametrize(
    "arguments",
    [
        ["--database", f"relative-{PRIVATE_MARKER}.db"],
        [f"--{PRIVATE_MARKER}"],
        ["--database"],
    ],
)
def test_cli_rejects_invalid_arguments_without_starting_mcp_or_echoing_input(
    monkeypatch, capsys, child_logging_state, arguments
):
    build = Mock(side_effect=AssertionError("No server should start"))
    monkeypatch.setattr("src.service_mcp.build_server", build)
    with pytest.raises(SystemExit) as raised:
        main(arguments)
    assert raised.value.code == 2
    build.assert_not_called()
    captured = capsys.readouterr()
    assert not captured.out and "absolute path" in captured.err
    assert PRIVATE_MARKER not in captured.err
