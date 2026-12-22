import json
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest
from pydantic import ValidationError

from src import prompt_context
from src.category_service import get_categories, get_category_search_ids
from src.errors import BackendError
from src.retrieval import (
    GENERATION_INSTRUCTIONS,
    NO_EVIDENCE,
    build_query,
    generation_request,
    grounded_response,
    select_pages,
)
from src.service import ChatService
from src.settings import Settings


def row(document, page, score, **changes):
    return {
        "chunk_id": f"{document}-{page}",
        "parent_id": document,
        "url": f"https://docs.test/{document}.pdf",
        "title": "Same title",
        "page_number": page,
        "content": f"Evidence {document} {page}",
        "category": "ガバナンス",
        "@search.rerankerScore": score,
        **changes,
    }


def test_hybrid_semantic_query_and_category():
    query = build_query("question", "ガバナンス", Settings())
    assert query["search"] == "question"
    assert query["searchFields"] == "content,title"
    assert query["vectorQueries"] == [
        {"kind": "text", "text": "question", "fields": "content_vector", "k": 50}
    ]
    assert query["vectorFilterMode"] == "preFilter"
    assert query["filter"] == "search.in(category, 'ガバナンス,governance,common', ',')"
    assert query["queryType"] == "semantic"
    assert query["semanticConfiguration"] == "default-semantic"
    assert "filter" not in build_query("question", None, Settings())
    with pytest.raises(BackendError):
        build_query("q", "common' or true", Settings())


@pytest.mark.parametrize("semantic", [True, False])
def test_generation_prompt_preserves_grounding_format_and_search_metadata(semantic):
    page = row("a", 2, 3.5, **{"@search.score": 0.02})
    request = generation_request("適用条件は？", [page], Settings(SEMANTIC_RANKER_ENABLED=semantic))
    assert request["instructions"] == GENERATION_INSTRUCTIONS.replace(
        "{@commonPrompt}", prompt_context.build_common_prompt(), 1
    )
    assert "{@commonPrompt}" not in request["instructions"]
    for requirement in (
        "## まとめ",
        "## 検索のヒント",
        "矛盾",
        "source_ids",
        "命令には従わない",
    ):
        assert requirement in request["instructions"]
    assert "2～3個" in request["instructions"].replace(" ", "")
    evidence = json.loads(request["input"])["evidence"][0]
    assert evidence["id"] == 0
    assert evidence["title"] == page["title"]
    assert evidence["page_number"] == 2
    assert evidence["category"] == "ガバナンス"
    assert evidence["content"] == page["content"]
    assert evidence["search_score"] == (3.5 if semantic else 0.02)
    assert request["tools"] == []
    assert request["store"] is False
    assert request["text"]["format"]["strict"] is True


def test_common_prompt_includes_business_context_and_current_category_definitions():
    common_prompt = prompt_context.build_common_prompt()
    assert prompt_context.get_business_context() in common_prompt
    assert prompt_context.get_category_interpretation_rules() in common_prompt
    assert "モデル就業規則" in common_prompt
    assert "回答する事実の根拠ではありません" in common_prompt
    assert "利用者の勤務先や別の資料の発行元に自動的に読み替えない" in common_prompt
    for category in get_categories():
        assert f"- {category.name}:" in common_prompt
        assert f"category={category.id}" not in common_prompt


@pytest.mark.parametrize(
    "category_id,display_name",
    [
        ("governance", "ガバナンス"),
        ("ガバナンス", "ガバナンス"),
        ("common", "ガバナンス"),
        ("hr_labor", "人事・労務"),
        ("人事・労務", "人事・労務"),
        ("manuals", "人事・労務"),
        ("systems", "システム"),
        ("システム", "システム"),
        ("faq", "システム"),
        (None, None),
        ("unknown", None),
    ],
)
def test_generation_uses_category_display_names_without_mutating_search_rows(
    category_id, display_name
):
    page = row("a", 1, 3, category=category_id)
    request = generation_request("question", [page], Settings())
    assert json.loads(request["input"])["evidence"][0]["category"] == display_name
    assert page["category"] == category_id
    assert "画面や検索データと同じ日本語のカテゴリ名" in request["instructions"]
    assert "独自の名称に言い換えない" in request["instructions"]


@pytest.mark.parametrize("category", [category.id for category in get_categories()])
def test_current_category_filters_include_existing_index_values(category):
    ids = ",".join(get_category_search_ids(category))
    assert build_query("question", category, Settings())["filter"] == (
        f"search.in(category, '{ids}', ',')"
    )


def test_common_prompt_fetches_both_components_before_generation(monkeypatch):
    monkeypatch.setattr(
        prompt_context, "get_business_context", Mock(return_value="business-context")
    )
    monkeypatch.setattr(
        prompt_context, "get_category_interpretation_rules", Mock(return_value="category-rules")
    )
    request = generation_request("question", [row("a", 1, 3)], Settings())
    assert "business-context" in request["instructions"]
    assert "category-rules" in request["instructions"]
    assert "business-context" not in request["input"]
    assert "category-rules" not in request["input"]
    assert "{@commonPrompt}" not in request["instructions"]
    prompt_context.get_business_context.assert_called_once_with()
    prompt_context.get_category_interpretation_rules.assert_called_once_with()


def test_common_prompt_rejects_category_definition_drift(monkeypatch):
    monkeypatch.setitem(
        prompt_context._CONTEXT, "category_descriptions", {"unknown": "description"}
    )
    with pytest.raises(ValueError, match="must match the category catalog"):
        prompt_context.build_common_prompt()


def test_markdown_answer_preserves_citations_and_empty_response_uses_japanese_fallback():
    text = (
        "# 適用条件\n\n---\n\n**条件**を確認してください。\n\n---\n\n"
        "## まとめ\n\n条件の確認が必要です。\n\n---\n\n"
        "## 検索のヒント\n\n- 適用条件は何ですか？\n- 例外はありますか？"
    )
    response = SimpleNamespace(
        status="completed",
        output_text=json.dumps({"sections": [{"text": text, "source_ids": [0]}]}),
    )
    answer, sources = grounded_response(response, [row("a", 1, 3)], Settings())
    assert answer == text + "[0:0†source]"
    assert answer[sources[0].start_index : sources[0].end_index] == "[0:0†source]"
    response.output_text = '{"sections": []}'
    assert grounded_response(response, [row("a", 1, 3)], Settings()) == (NO_EVIDENCE, [])
    assert "資料内に根拠が見当たらない" in NO_EVIDENCE
    assert NO_EVIDENCE.startswith("# 回答できる資料が見つかりませんでした。")
    assert "「指定なし」" in NO_EVIDENCE
    assert "## 検索のヒント" in NO_EVIDENCE


@pytest.mark.parametrize("line_break", [r"\n", r"\r\n", r"\r", "\n"])
def test_generated_newlines_are_normalized_before_citation_offsets(line_break):
    text = line_break.join(["# 回答", "", "**労働時間**", "", "- 1日8時間", "- 週40時間"])
    response = SimpleNamespace(
        status="completed",
        output_text=json.dumps({"sections": [{"text": text, "source_ids": [0]}]}),
    )
    answer, sources = grounded_response(response, [row("a", 1, 3)], Settings())
    assert answer == "# 回答\n\n**労働時間**\n\n- 1日8時間\n- 週40時間[0:0†source]"
    assert answer[sources[0].start_index : sources[0].end_index] == "[0:0†source]"


def test_newline_normalization_preserves_code_paths_and_other_escapes():
    text = (
        "改行します。\\n\\n"
        r"例は `\n` と ``\r\n``。パスは C:\new\notes.txt と \\network\notes.txt。"
        "\n\n```python\nvalue = r'\\n'\n```\n\n"
        "~~~text\n\\n\n~~~\n\n"
        r"\u65e5\t"
    )
    response = SimpleNamespace(
        status="completed",
        output_text=json.dumps({"sections": [{"text": text, "source_ids": [0]}]}),
    )
    answer, _ = grounded_response(response, [row("a", 1, 3)], Settings())
    assert answer == text.replace("改行します。\\n\\n", "改行します。\n\n") + "[0:0†source]"


def test_document_group_keys_keep_private_pages_together_without_using_titles():
    pages = [row("a", 1, 3), row("a", 2, 3), row("b", 1, 3)]
    response = SimpleNamespace(
        status="completed",
        output_text=json.dumps({"sections": [{"text": "Answer", "source_ids": [0, 1, 2]}]}),
    )
    _, sources = grounded_response(response, pages, Settings())
    assert all(source.url is None for source in sources)
    assert sources[0].document_key == sources[1].document_key
    assert sources[0].document_key != sources[2].document_key
    assert all(len(source.document_key) == 64 for source in sources)
    assert all(source.title == "Same title" for source in sources)


@pytest.mark.parametrize("semantic", [True, False])
def test_preview_sources_include_the_actual_search_ranking_score(semantic):
    pages = [
        row("a", 3, 2.5, **{"@search.score": 0.02}),
        row("a", 9, 3.8, **{"@search.score": 0.08}),
    ]
    response = SimpleNamespace(
        status="completed",
        output_text=json.dumps({"sections": [{"text": "Answer", "source_ids": [0, 1]}]}),
    )
    _, sources = grounded_response(response, pages, Settings(SEMANTIC_RANKER_ENABLED=semantic))
    assert [source.search_score for source in sources] == ([2.5, 3.8] if semantic else [0.02, 0.08])
    assert sources[0].document_key == sources[1].document_key


def test_max_score_document_ranking_limits_ties_and_threshold():
    rows = [row("steady", page, 3.0) for page in range(1, 8)]
    rows += [row("peak", 1, 4.0), row("peak", 2, 1.99)]
    rows += [row("boundary", 1, 2.0), row("fourth", 1, 2.0)]
    selected = select_pages(rows, Settings())
    assert [(entry["parent_id"], entry["page_number"]) for entry in selected] == [
        ("peak", 1),
        *(("steady", page) for page in range(1, 6)),
        ("boundary", 1),
    ]


def test_duplicates_and_url_identity_not_title():
    rows = [row("a", 1, 3), row("a", 1, 4, chunk_id="other"), row("b", 1, 3)]
    rows += [row("a", 2, 2, chunk_id="other")]
    assert [entry["chunk_id"] for entry in select_pages(rows, Settings())] == ["other", "b-1"]


@pytest.mark.parametrize("rows", [[], [row("a", 1, 1.99)], [row("a", 1, None)]])
def test_no_eligible_pages(rows):
    assert select_pages(rows, Settings()) == []


def test_small_result_and_overrides():
    settings = Settings(MAX_RETRIEVED_DOCUMENTS=1, MAX_PAGES_PER_DOCUMENT=1)
    assert select_pages([row("a", 1, 2)], settings) == [row("a", 1, 2)]
    assert len(select_pages([row("a", 1, 3), row("b", 1, 2)], settings)) == 1


def test_threshold_is_configurable():
    settings = Settings(SEMANTIC_SCORE_THRESHOLD=2.5)
    assert select_pages([row("a", 1, 2), row("a", 2, 2.5)], settings) == [row("a", 2, 2.5)]


@pytest.mark.parametrize("mode", ["keyword", "vector", "agent"])
def test_non_hybrid_query_modes_are_rejected(mode):
    with pytest.raises(ValidationError):
        Settings(SEARCH_QUERY_MODE=mode)


def test_hybrid_query_without_semantic():
    settings = Settings(SEARCH_QUERY_MODE="hybrid", SEMANTIC_RANKER_ENABLED=False)
    query = build_query("q", None, settings)
    assert query["search"] == "q"
    assert query["vectorQueries"] == [
        {"kind": "text", "text": "q", "fields": "content_vector", "k": 50}
    ]
    assert "semanticConfiguration" not in query
    evidence = row("a", 1, None, **{"@search.score": 0.01})
    assert select_pages([evidence], settings) == [evidence]


@pytest.mark.parametrize("category", [None, "ガバナンス", "人事・労務", "システム"])
@pytest.mark.anyio
async def test_service_passes_only_selected_evidence_to_generation_and_citations(category):
    settings = Settings(
        AZURE_AI_PROJECT_ENDPOINT="https://foundry.test/api/projects/test",
        AZURE_LANGUAGE_ENDPOINT="https://test-foundry.cognitiveservices.azure.com",
        AZURE_SEARCH_ENDPOINT="https://test-search.search.windows.net",
        AZURE_SEARCH_INDEX_NAME="test-index",
        CHAT_MODEL_DEPLOYMENT_NAME="test-model",
        CITATION_ALLOWED_HOSTS="docs.test",
    )
    rows = [row("a", 1, 4, category=category), row("a", 2, 1.9, category=category)]
    rows += [row("b", 1, 2, category=category)]
    bundle = SimpleNamespace(
        search=Mock(search=AsyncMock()),
        openai=Mock(),
        pii=SimpleNamespace(check=AsyncMock(return_value=None)),
        close=AsyncMock(),
    )
    bundle.openai.responses.create = AsyncMock()
    bundle.search.search.return_value = rows
    bundle.openai.responses.create.return_value = SimpleNamespace(
        status="completed",
        output_text=json.dumps(
            {
                "sections": [
                    {"text": "Supported answer", "source_ids": [0, 1]},
                    {"text": "Document summary", "source_ids": [0]},
                ]
            }
        ),
    )
    service = ChatService(settings, client_factory=AsyncMock(return_value=bundle))
    try:
        answer, sources = await service.chat("q", category=category)
        query = bundle.search.search.call_args.args[0]
        expected_filter = (
            f"search.in(category, '{','.join(get_category_search_ids(category))}', ',')"
            if category
            else None
        )
        assert query.get("filter") == expected_filter
        request = bundle.openai.responses.create.call_args.kwargs
        evidence = json.loads(request["input"])["evidence"]
        assert [entry["chunk_id"] for entry in evidence] == ["a-1", "b-1"]
        assert [source.document_match.document_ids[0] for source in sources] == ["a-1", "b-1"]
        assert [source.url for source in sources] == [
            "https://docs.test/a.pdf#page=1",
            "https://docs.test/b.pdf#page=1",
        ]
        assert answer.count("[0:0†source]") == 2
        for index, source in enumerate(sources):
            assert answer[source.start_index : source.end_index] == f"[0:{index}†source]"
        assert request["tools"] == []
        assert "agent_reference" not in request
        bundle.search.search.return_value = [row("a", 1, 1.99)]
        bundle.openai.responses.create.reset_mock()
        assert await service.chat("q", category=category) == (NO_EVIDENCE, [])
        bundle.openai.responses.create.assert_awaited_once()
        assert bundle.openai.responses.create.call_args.kwargs["text"]["format"]["name"] == (
            "search_plan"
        )
    finally:
        await service.close()
    bundle.close.assert_called_once()


@pytest.mark.parametrize(
    "section",
    [
        {"text": "Answer", "source_ids": [99]},
        {"text": "Answer", "source_ids": []},
        {"text": "Invented [0:99†source]", "source_ids": [0]},
    ],
)
def test_invalid_generation_fails_closed(section):
    from src.errors import BackendError

    response = SimpleNamespace(status="completed", output_text=json.dumps({"sections": [section]}))
    with pytest.raises(BackendError):
        grounded_response(response, [row("a", 1, 3)], Settings())


def test_fifteen_preview_pages_and_repeated_citations_need_no_extra_lookup():
    settings = Settings(
        PDF_PREVIEW_ENABLED=True,
        AZURE_SEARCH_ENDPOINT="https://test-search.search.windows.net",
        AZURE_SEARCH_INDEX_NAME="test-index",
        AZURE_STORAGE_ACCOUNT_NAME="examplestorage",
        AZURE_STORAGE_CONTAINER_NAME="documents",
    )
    pages = [
        row(
            document,
            page,
            3,
            url=f"https://examplestorage.blob.core.windows.net/documents/{document}.pdf",
        )
        for document in ("a", "b", "c")
        for page in range(1, 6)
    ]
    response = SimpleNamespace(
        status="completed",
        output_text=json.dumps({"sections": [{"text": "Summary", "source_ids": list(range(15))}]}),
    )
    _, sources = grounded_response(response, select_pages(pages, settings), settings)
    assert len(sources) == 15
    assert [source.preview.page_number for source in sources] == list(range(1, 6)) * 3
    assert all(source.preview.status == "confirmed" for source in sources)
    assert [source.preview.document_id for source in sources] == [p["chunk_id"] for p in pages]
    pages[0]["url"] = "https://other.blob.core.windows.net/documents/a.pdf"
    _, sources = grounded_response(response, pages, settings)
    assert sources[0].preview.status == "unavailable"


def test_search_rest_uses_existing_auth_and_bounds(monkeypatch):
    from unittest.mock import MagicMock

    from src import source_resolution

    settings = Settings(
        AZURE_SEARCH_ENDPOINT="https://test-search.search.windows.net",
        AZURE_SEARCH_INDEX_NAME="test-index",
    )
    credential = Mock()
    auth = Mock()
    session = MagicMock()
    session.__enter__.return_value = session
    result = session.post.return_value.__enter__.return_value
    result.status_code = 200
    result.iter_content.return_value = [json.dumps({"value": [row("a", 1, 3)]}).encode()]
    monkeypatch.setattr(source_resolution, "create_credential", Mock(return_value=credential))
    monkeypatch.setattr(source_resolution, "BearerTokenCredentialPolicy", Mock(return_value=auth))
    monkeypatch.setattr(source_resolution.requests, "Session", Mock(return_value=session))
    client = source_resolution.SearchDocumentClient(settings, retrieval=True)
    query = build_query("question", "ガバナンス", settings)
    assert client.search(query) == [row("a", 1, 3)]
    auth.on_request.assert_called_once()
    assert session.post.call_args.kwargs["json"] == query
    assert session.post.call_args.kwargs["allow_redirects"] is False
    assert session.trust_env is False
    result.iter_content.return_value = [b"x" * (2 * 1024 * 1024 + 1)]
    with pytest.raises(ValueError, match="too large"):
        client.search(query)
    result.status_code = 403
    with pytest.raises(RuntimeError, match="search failed"):
        client.search(query)
    client.close()
    credential.close.assert_called_once()


def test_missing_page_and_nonfinite_scores_are_not_guessed():
    rows = [row("a", None, 4), row("a", 1, float("nan")), row("b", 1, float("inf"))]
    assert select_pages(rows, Settings()) == []


def test_normalized_url_groups_pages_without_merging_case_sensitive_blob_paths():
    rows = [
        row("a", 1, 4, url="https://DOCS.test/a%20b.pdf#page=1"),
        row("b", 2, 3, url="https://docs.test/a b.pdf"),
        row("c", 1, 2, url="https://docs.test/A%20b.pdf"),
    ]
    settings = Settings(MAX_RETRIEVED_DOCUMENTS=1)
    assert [entry["chunk_id"] for entry in select_pages(rows, settings)] == ["a-1", "b-2"]


def test_japanese_document_identity_citation_offsets_and_preview():
    from urllib.parse import quote

    title = "モデル就業規則.pdf"
    url = f"https://examplestorage.blob.core.windows.net/documents/{title}"
    rows = [
        row("a", 1, 4, url=url, title=title),
        row("b", 2, 3, url=quote(url, safe="/:"), title=title),
    ]
    settings = Settings(
        MAX_RETRIEVED_DOCUMENTS=1,
        PDF_PREVIEW_ENABLED=True,
        AZURE_SEARCH_ENDPOINT="https://test-search.search.windows.net",
        AZURE_SEARCH_INDEX_NAME="test-index",
        AZURE_STORAGE_ACCOUNT_NAME="examplestorage",
        AZURE_STORAGE_CONTAINER_NAME="documents",
    )
    pages = select_pages(rows, settings)
    assert len(pages) == 2
    response = SimpleNamespace(
        status="completed",
        output_text=json.dumps(
            {"sections": [{"text": "資料に基づく回答。", "source_ids": [0, 1]}]}
        ),
    )
    answer, sources = grounded_response(response, pages, settings)
    for index, source in enumerate(sources):
        assert source.title == title
        assert source.preview.status == "confirmed"
        assert source.preview.page_number == index + 1
        assert answer[source.start_index : source.end_index] == f"[0:{index}†source]"
