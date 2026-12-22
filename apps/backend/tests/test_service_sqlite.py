"""Offline SQLite contracts; fixtures never write to the application's default DB."""

import csv
import json
import sqlite3
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path

import pytest
from pydantic import ValidationError

from src import service_catalog as catalog_module
from src.errors import BackendError
from src.service_catalog import (
    MAX_NUMBER,
    ServiceCatalog,
    ServiceRow,
    ServiceSearchFilters,
    ServiceSearchResult,
    get_demo_candidates,
)

COLUMNS = (
    "serviceId",
    "serviceName",
    "categories",
    "regions",
    "benefitPrice",
    "requiredPoints",
    "tags",
    "summary",
    "detailUrl",
    "usageCount",
    "reviewRating",
)
COLUMN_TYPES = (
    "TEXT",
    "TEXT",
    "TEXT",
    "TEXT",
    "INTEGER",
    "INTEGER",
    "TEXT",
    "TEXT",
    "TEXT",
    "INTEGER",
    "REAL",
)


def csv_row(**changes):
    return {
        "serviceId": "A",
        "serviceName": "デモ Café ＡＢＣ",
        "categories": '["グルメ"]',
        "regions": '["東京都"]',
        "benefitPrice": "1000",
        "requiredPoints": "0",
        "tags": '["屋内", "家族向け"]',
        "summary": '説明, "引用"\n改行あり',
        "detailUrl": "/demo/services/A",
        "usageCount": "100",
        "reviewRating": "4.2",
        **changes,
    }


def write_csv(path, rows, *, encoding="utf-8"):
    with path.open("w", encoding=encoding, newline="") as output:
        writer = csv.DictWriter(output, fieldnames=COLUMNS)
        writer.writeheader()
        writer.writerows(rows)


@pytest.fixture
def files(monkeypatch, tmp_path):
    source = tmp_path / "services.csv"
    database = tmp_path / "検索 #100%" / "services.db"
    monkeypatch.setenv("SERVICE_SEARCH_DATA_PATH", str(source))
    monkeypatch.setenv("SERVICE_SEARCH_DB_PATH", str(database))
    return source, database


@pytest.fixture
def sample_catalog(monkeypatch, tmp_path):
    monkeypatch.setenv("SERVICE_SEARCH_DB_PATH", str(tmp_path / "sample.db"))
    catalog = ServiceCatalog.from_csv()
    try:
        yield catalog
    finally:
        catalog.close()


@pytest.fixture
def filtered_catalog(files):
    source, _ = files
    write_csv(
        source,
        [
            csv_row(
                serviceId="A",
                categories='["グルメ", "買物"]',
                regions='["東京都", "神奈川県"]',
                benefitPrice="0",
                requiredPoints="0",
                summary="100%_match literal \\path",
                usageCount="30",
                reviewRating="3",
            ),
            csv_row(
                serviceId="B",
                categories='["レジャー"]',
                regions='["大阪府"]',
                tags='["屋外"]',
                benefitPrice="1000",
                requiredPoints="100",
                usageCount="60",
                reviewRating="4.8",
            ),
            csv_row(
                serviceId="C",
                tags='["屋外", "家族向け"]',
                benefitPrice="3000",
                requiredPoints="",
                usageCount="90",
                reviewRating="4.8",
            ),
            csv_row(
                serviceId="D",
                categories="[]",
                regions="[]",
                tags="[]",
                benefitPrice="",
                requiredPoints="0",
                usageCount="0",
                reviewRating="",
            ),
            csv_row(
                serviceId="E",
                categories=json.dumps(["O'Reilly %_"]),
                regions='["京都府"]',
                tags=json.dumps(["x') OR TRUE --"]),
                benefitPrice="3001",
                requiredPoints="101",
                usageCount="60",
                reviewRating="4",
            ),
        ],
    )
    catalog = ServiceCatalog.from_csv()
    try:
        yield catalog
    finally:
        catalog.close()


def ids(result):
    return [row.serviceId for row in result.rows]


@pytest.mark.parametrize("encoding", ["utf-8", "utf-8-sig"])
def test_exact_schema_json_text_and_original_display(files, encoding):
    source, database = files
    original = csv_row(categories='[ "グルメ", "Ｃａｆｅ́" ]', requiredPoints="")
    write_csv(source, [original], encoding=encoding)
    catalog = ServiceCatalog.from_csv()
    try:
        assert catalog.database_path == database.resolve()
        with closing(sqlite3.connect(database)) as connection:
            columns = connection.execute("PRAGMA table_info(services)").fetchall()
            assert [(column[1], column[2]) for column in columns] == list(
                zip(COLUMNS, COLUMN_TYPES, strict=True)
            )
            assert connection.execute(
                "SELECT typeof(categories), typeof(regions), typeof(tags), "
                "typeof(benefitPrice), typeof(usageCount), typeof(reviewRating) FROM services"
            ).fetchone() == ("text", "text", "text", "integer", "integer", "real")
            assert connection.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
        row = catalog.search().rows[0]
        assert isinstance(row, ServiceRow)
        assert set(row.model_dump()) == set(COLUMNS)
        for column in ("serviceId", "serviceName", "categories", "regions", "tags", "summary"):
            assert getattr(row, column) == original[column]
        assert row.requiredPoints is None
        assert catalog.search_services(ServiceSearchFilters())[0].categories == [
            "グルメ",
            "Ｃａｆｅ́",
        ]
    finally:
        catalog.close()
    assert database.is_file()


def test_sample_has_24_rows_and_inclusive_s009_price_boundary(sample_catalog):
    assert len(sample_catalog.search_services(ServiceSearchFilters())) == 24
    result = sample_catalog.search()
    assert result.total_count == 24
    assert len(result.rows) == 20
    assert result.truncated is True
    bounded = sample_catalog.search(min_price=3000, max_price=3000)
    assert "S009" in ids(bounded)
    assert all(row.benefitPrice == 3000 for row in bounded.rows)
    assert bounded.total_count == 2
    assert bounded.truncated is False


def test_restart_replaces_snapshot_but_database_open_never_reloads_csv(files, monkeypatch):
    source, database = files
    write_csv(source, [csv_row()])
    catalog = ServiceCatalog.from_csv()
    write_csv(source, [csv_row(serviceId="RESTART", serviceName="新しいサービス")])
    assert ids(catalog.search()) == ["A"]
    catalog.close()
    reopened = ServiceCatalog.from_database(database, readonly=True)
    try:
        assert ids(reopened.search()) == ["A"]
    finally:
        reopened.close()
    restarted = ServiceCatalog.from_csv()
    try:
        assert ids(restarted.search()) == ["RESTART"]
    finally:
        restarted.close()
    source.unlink()
    with pytest.raises(BackendError):
        ServiceCatalog.from_csv()
    monkeypatch.setattr(
        catalog_module,
        "get_demo_candidates",
        lambda: pytest.fail("Opening a database must never invoke the CSV provider"),
    )
    reopened = ServiceCatalog.from_database(database)
    try:
        assert ids(reopened.search()) == ["RESTART"]
    finally:
        reopened.close()


def test_default_db_location_is_absolute_and_independent_of_cwd(files, monkeypatch, tmp_path):
    source, _ = files
    write_csv(source, [csv_row()])
    expected = Path(catalog_module.__file__).resolve().parent.parent / "data" / "services.db"
    assert expected == catalog_module._DEFAULT_DB_PATH
    isolated_default = tmp_path / "default" / "services.db"
    monkeypatch.setattr(catalog_module, "_DEFAULT_DB_PATH", isolated_default)
    monkeypatch.delenv("SERVICE_SEARCH_DB_PATH")
    monkeypatch.chdir(tmp_path)
    catalog = ServiceCatalog.from_csv()
    try:
        assert catalog.database_path == isolated_default
    finally:
        catalog.close()


def test_constructor_is_isolated_and_close_removes_only_owned_temp_db(monkeypatch, tmp_path):
    persistent = tmp_path / "do-not-touch.db"
    persistent.write_bytes(b"not a catalog")
    monkeypatch.setenv("SERVICE_SEARCH_DB_PATH", str(persistent))
    items = get_demo_candidates()
    first, second = ServiceCatalog(items), ServiceCatalog(items)
    first_path, second_path = first.database_path, second.database_path
    try:
        assert first_path != second_path
        assert first_path.is_file() and second_path.is_file()
        first.close()
        first.close()
        assert not first_path.exists()
        assert second.search().total_count == 24
        with pytest.raises(BackendError):
            first.require_ready()
    finally:
        first.close()
        second.close()
    assert not second_path.exists()
    assert persistent.read_bytes() == b"not a catalog"


@pytest.mark.parametrize("readonly", [True, False])
def test_open_existing_missing_db_never_creates_it(tmp_path, readonly):
    path = tmp_path / "missing.db"
    with pytest.raises(BackendError):
        ServiceCatalog.from_database(path, readonly=readonly)
    assert not path.exists()


def test_open_database_requires_exact_schema(tmp_path):
    path = tmp_path / "wrong.db"
    with closing(sqlite3.connect(path)) as connection:
        connection.execute("CREATE TABLE services (id TEXT)")
    with pytest.raises(BackendError):
        ServiceCatalog.from_database(path)


def test_readonly_connection_actually_rejects_writes(sample_catalog):
    catalog = ServiceCatalog.from_database(sample_catalog.database_path, readonly=True)
    try:
        with (
            catalog._connection() as connection,
            pytest.raises(sqlite3.OperationalError, match="readonly"),
        ):
            connection.execute("DELETE FROM services")
        assert catalog.search().total_count == 24
    finally:
        catalog.close()


@pytest.mark.parametrize(
    "changes",
    [
        {"serviceId": ""},
        {"serviceId": "   "},
        {"categories": "{}"},
        {"categories": "null"},
        {"regions": "[1]"},
        {"tags": '[true, "屋内"]'},
        {"tags": "broken"},
        {"benefitPrice": "-1"},
        {"requiredPoints": "1.5"},
        {"benefitPrice": "1e3"},
        {"requiredPoints": str(MAX_NUMBER + 1)},
        {"usageCount": ""},
        {"usageCount": "-1"},
        {"usageCount": str(MAX_NUMBER + 1)},
        {"reviewRating": "NaN"},
        {"reviewRating": "Infinity"},
        {"reviewRating": "-Infinity"},
        {"reviewRating": "5.01"},
        {"reviewRating": "-0.1"},
    ],
)
def test_invalid_import_retains_previous_snapshot_without_partial_rows(files, changes):
    source, database = files
    write_csv(source, [csv_row(serviceId="ORIGINAL")])
    original = ServiceCatalog.from_csv()
    original.close()
    write_csv(source, [csv_row(serviceId="NEW"), csv_row(**{"serviceId": "INVALID", **changes})])
    with pytest.raises(BackendError, match="Service data is unavailable"):
        ServiceCatalog.from_csv()
    reopened = ServiceCatalog.from_database(database)
    try:
        assert ids(reopened.search()) == ["ORIGINAL"]
    finally:
        reopened.close()


def test_duplicate_ids_reject_import_and_constructor(files):
    source, _ = files
    write_csv(source, [csv_row(), csv_row()])
    with pytest.raises(ValueError, match="duplicate"):
        get_demo_candidates()
    with pytest.raises(BackendError):
        ServiceCatalog.from_csv()
    write_csv(source, [csv_row()])
    item = get_demo_candidates()[0]
    with pytest.raises(ValueError, match="duplicate"):
        ServiceCatalog([item, item])


def test_database_insert_failure_rolls_back_ddl_and_all_rows(files, monkeypatch):
    source, database = files
    write_csv(source, [csv_row(serviceId="ORIGINAL")])
    original = ServiceCatalog.from_csv()
    original.close()
    write_csv(source, [csv_row(serviceId="NEW"), csv_row(serviceId="FAIL", serviceName="FAIL")])
    monkeypatch.setattr(
        catalog_module,
        "_CREATE_TABLE",
        catalog_module._CREATE_TABLE.replace(
            "serviceName TEXT NOT NULL,", "serviceName TEXT NOT NULL CHECK (serviceName != 'FAIL'),"
        ),
    )
    with pytest.raises(BackendError):
        ServiceCatalog.from_csv()
    reopened = ServiceCatalog.from_database(database)
    try:
        assert ids(reopened.search()) == ["ORIGINAL"]
    finally:
        reopened.close()


def test_header_only_csv_replaces_previous_data_with_empty_success(files):
    source, _ = files
    write_csv(source, [])
    catalog = ServiceCatalog.from_csv()
    try:
        assert catalog.search().model_dump() == {
            "rows": [],
            "total_count": 0,
            "truncated": False,
        }
        assert catalog.list_categories() == catalog.list_regions() == catalog.list_tags() == []
    finally:
        catalog.close()


def test_nfkc_casefold_normalizes_both_stored_json_labels_and_query(files):
    source, _ = files
    write_csv(
        source,
        [
            csv_row(
                categories='["ＣＡＦＥ", "Straße"]',
                regions='["ＴＯＫＹＯ"]',
                tags='["ＦＡＭＩＬＹ", "屋内"]',
            )
        ],
    )
    catalog = ServiceCatalog.from_csv()
    try:
        result = catalog.search(
            categories=["cafe", "STRASSE"],
            regions=["tokyo"],
            tags=["family", "屋内"],
            keyword="café abc",
        )
        assert ids(result) == ["A"]
        assert result.rows[0].serviceName == "デモ Café ＡＢＣ"
        assert catalog.list_categories() == ["Straße", "ＣＡＦＥ"]
        assert ids(catalog.search(categories=["ｃａｆｅ"])) == ["A"]
    finally:
        catalog.close()


@pytest.mark.parametrize(
    ("conditions", "expected"),
    [
        ({"categories": ["グルメ", "レジャー"]}, ["A", "B", "C"]),
        ({"regions": ["神奈川県", "大阪府"]}, ["A", "B"]),
        ({"tags": ["屋内", "家族向け"]}, ["A"]),
        ({"tags": ["屋内", "屋外"]}, []),
        ({"categories": ["グルメ"], "regions": ["大阪府"]}, []),
        (
            {
                "categories": ["グルメ", "レジャー"],
                "regions": ["東京都", "大阪府"],
                "tags": ["屋外", "家族向け"],
            },
            ["C"],
        ),
        ({"categories": [], "regions": [], "tags": []}, ["A", "B", "C", "E", "D"]),
        ({"max_price": 3000}, ["A", "B", "C"]),
        ({"min_price": 3000, "max_price": 3000}, ["C"]),
        ({"max_points": 0}, ["A", "D"]),
        ({"max_points": 100}, ["A", "B", "D"]),
        ({"categories": ["O'Reilly %_"], "tags": ["x') OR TRUE --"]}, ["E"]),
    ],
)
def test_new_search_boolean_logic_and_boundaries(filtered_catalog, conditions, expected):
    result = filtered_catalog.search(**conditions)
    assert ids(result) == expected
    assert result.total_count == len(expected)
    assert result.truncated is False


@pytest.mark.parametrize("field", ["categories", "regions", "tags"])
def test_unknown_labels_raise_clear_errors_instead_of_ignoring_them(filtered_catalog, field):
    with pytest.raises(ValueError, match=f"Unknown {field}.*Allowed values"):
        filtered_catalog.search(**{field: ["not-in-catalog"]})


@pytest.mark.parametrize(
    ("keyword", "expected"),
    [
        ("100%_", ["A"]),
        ("%", ["A"]),
        ("_", ["A"]),
        ("\\path", ["A"]),
        ("'; DROP TABLE services; --", []),
        ("%' OR 1=1 --", []),
        ("京都府", []),
        ("O'Reilly", []),
        ("屋外", []),
    ],
)
def test_keyword_is_literal_and_only_searches_name_or_summary(filtered_catalog, keyword, expected):
    assert ids(filtered_catalog.search(keyword=keyword)) == expected
    assert filtered_catalog.search().total_count == 5


def test_points_null_is_not_zero_and_max_points_excludes_unknown(sample_catalog):
    unknown = sample_catalog.search(keyword="語学").rows[0]
    free = sample_catalog.search(keyword="科学館").rows[0]
    assert unknown.serviceId == "S017" and unknown.requiredPoints is None
    assert free.serviceId == "S001" and free.requiredPoints == 0
    assert sample_catalog.search(keyword="語学", max_points=MAX_NUMBER).total_count == 0
    assert sample_catalog.search(keyword="科学館", max_points=0).total_count == 1


@pytest.mark.parametrize(
    ("sort_by", "expected"),
    [
        ("price_asc", ["A", "B", "C", "E", "D"]),
        ("price_desc", ["E", "C", "B", "A", "D"]),
        ("rating_desc", ["B", "C", "E", "A", "D"]),
        ("popularity_desc", ["C", "B", "E", "A", "D"]),
    ],
)
def test_four_orders_use_service_id_ties_and_null_last(filtered_catalog, sort_by, expected):
    assert ids(filtered_catalog.search(sort_by=sort_by)) == expected


@pytest.mark.parametrize(
    "sort_by",
    [
        "price_asc",
        "price_desc",
        "rating_desc",
        "popularity_desc",
    ],
)
def test_tie_break_is_service_id_not_csv_order(files, sort_by):
    source, _ = files
    write_csv(source, [csv_row(serviceId="B"), csv_row(serviceId="A")])
    catalog = ServiceCatalog.from_csv()
    try:
        assert ids(catalog.search(sort_by=sort_by)) == ["A", "B"]
        assert [item.id for item in catalog.search_services(ServiceSearchFilters())] == ["B", "A"]
    finally:
        catalog.close()


def test_count_precedes_limit_and_truncated_reflects_filtered_count(sample_catalog):
    result = sample_catalog.search(limit=1)
    assert len(result.rows) == 1 and result.total_count == 24 and result.truncated
    assert sample_catalog.search(limit=20).total_count == 24
    exact = sample_catalog.search(keyword="科学館", limit=1)
    assert len(exact.rows) == exact.total_count == 1 and not exact.truncated
    empty = sample_catalog.search(keyword="nonexistent", limit=1)
    assert empty.rows == [] and empty.total_count == 0 and not empty.truncated


@pytest.mark.parametrize(
    "conditions",
    [
        {"limit": 0},
        {"limit": -1},
        {"limit": 21},
        {"limit": True},
        {"limit": 1.5},
        {"limit": "1"},
        {"min_price": True},
        {"max_price": True},
        {"max_price": -1},
        {"max_points": True},
        {"min_price": 2, "max_price": 1},
        {"max_points": MAX_NUMBER + 1},
        {"categories": [1]},
        {"categories": ["x" * 4001]},
        {"regions": ["x" * 4001]},
        {"tags": ["x" * 4001]},
        {"keyword": "x" * 4001},
        {"keyword": True},
        {"sort_by": "price_asc; DROP TABLE services"},
    ],
)
def test_invalid_search_parameters_are_rejected(filtered_catalog, conditions):
    with pytest.raises(ValidationError):
        filtered_catalog.search(**conditions)


def test_legacy_api_retains_source_order_all_rows_or_tags_and_label_keywords(filtered_catalog):
    assert [item.id for item in filtered_catalog.search_services(ServiceSearchFilters())] == [
        "A",
        "B",
        "C",
        "D",
        "E",
    ]
    filters = ServiceSearchFilters(tags=["屋内", "屋外"], keywords=["東京都"])
    assert [item.id for item in filtered_catalog.search_services(filters)] == ["A", "C"]
    assert filtered_catalog.search_services(ServiceSearchFilters(categories=["unknown"])) == []


def test_per_query_connections_support_worker_threads(filtered_catalog):
    def search(index):
        return ids(filtered_catalog.search(max_price=0 if index % 2 else 1000))

    with ThreadPoolExecutor(max_workers=4) as executor:
        results = list(executor.map(search, range(40)))
    assert results == [["A", "B"] if index % 2 == 0 else ["A"] for index in range(40)]


@pytest.mark.parametrize("field", ["categories", "regions", "tags"])
@pytest.mark.parametrize("value", ["broken", "{}", "null", "[1]", "[true]", '[["x"]]'])
def test_service_row_rejects_non_string_json_arrays(filtered_catalog, field, value):
    row = filtered_catalog.search(limit=1).rows[0].model_dump()
    with pytest.raises(ValidationError):
        ServiceRow.model_validate({**row, field: value})


@pytest.mark.parametrize("service_id", ["", " ", "\t\n", "\u3000"])
def test_service_row_rejects_empty_or_whitespace_ids(filtered_catalog, service_id):
    row = filtered_catalog.search(limit=1).rows[0].model_dump()
    with pytest.raises(ValidationError):
        ServiceRow.model_validate({**row, "serviceId": service_id})


def test_service_row_validation_preserves_original_id_and_json_text(filtered_catalog):
    row = filtered_catalog.search(limit=1).rows[0].model_dump()
    original = {
        **row,
        "serviceId": " A ",
        "categories": '[ "ＣＡＦＥ", "Straße" ]',
        "regions": '[ "ＴＯＫＹＯ" ]',
        "tags": '[ "ＦＡＭＩＬＹ", "屋内" ]',
    }
    assert ServiceRow.model_validate(original).model_dump() == original


@pytest.mark.parametrize("field", ["benefitPrice", "requiredPoints", "usageCount", "reviewRating"])
def test_service_row_rejects_boolean_numbers(filtered_catalog, field):
    row = filtered_catalog.search(limit=1).rows[0].model_dump()
    with pytest.raises(ValidationError):
        ServiceRow.model_validate({**row, field: True})


@pytest.mark.parametrize(
    ("row_count", "total_count", "truncated"),
    [
        (21, 21, False),
        (1, 0, False),
        (1, 0, True),
        (1, 1, True),
        (1, 2, False),
        (0, 0, True),
        (0, 1, False),
        (0, -1, False),
        (0, MAX_NUMBER + 1, True),
        (1, True, False),
        (1, 1.0, False),
        (1, "1", False),
        (1, 1, 0),
    ],
)
def test_service_result_rejects_unsafe_counts_and_inconsistent_truncation(
    filtered_catalog, row_count, total_count, truncated
):
    row = filtered_catalog.search(limit=1).rows[0].model_dump()
    with pytest.raises(ValidationError):
        ServiceSearchResult.model_validate(
            {"rows": [row] * row_count, "total_count": total_count, "truncated": truncated}
        )


@pytest.mark.parametrize(
    ("row_count", "total_count", "truncated"),
    [(0, 0, False), (1, 1, False), (20, 20, False), (20, MAX_NUMBER, True)],
)
def test_service_result_accepts_safe_consistent_boundaries(
    filtered_catalog, row_count, total_count, truncated
):
    row = filtered_catalog.search(limit=1).rows[0]
    result = ServiceSearchResult(
        rows=[row] * row_count, total_count=total_count, truncated=truncated
    )
    assert len(result.rows) == row_count
    assert result.total_count == total_count
    assert result.truncated is truncated


def test_query_accepts_4000_characters_without_changing_imported_labels(files):
    source, _ = files
    label = "Ａ" * 4000
    write_csv(source, [csv_row(categories=json.dumps([label]), summary=label)])
    catalog = ServiceCatalog.from_csv()
    try:
        assert ids(catalog.search(categories=["a" * 4000], keyword="a" * 4000)) == ["A"]
        assert catalog.list_categories() == [label]
    finally:
        catalog.close()
