import asyncio
import importlib.util
import json
import shutil
import sqlite3
import sys
import time
from contextlib import asynccontextmanager, closing
from pathlib import Path
from time import monotonic
from types import SimpleNamespace
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient

from src.analysis_agent import AnalysisGenerator, AnalysisSummary
from src.analysis_data import REPOSITORY, AnalysisCatalog, validate
from src.analysis_jobs import MAX_OUTSTANDING_JOBS, MAX_RUNNING_JOBS, AnalysisJobs
from src.analysis_models import AnalysisError, AnalysisPlan, AnalysisResult, AnalysisTable
from src.analysis_runner import AnalysisAttemptError, PythonRunner, validate_result
from src.errors import BackendError
from src.main import create_app
from src.settings import Settings


def test_analysis_module_imports_from_shallow_container_layout(monkeypatch):
    import src.analysis_data as analysis_data

    source = Path(analysis_data.__file__)
    container_source = Path(source.anchor) / "app" / "src" / source.name
    original_resolve = Path.resolve

    def resolve(path, *args, **kwargs):
        if path == source:
            return container_source
        return original_resolve(path, *args, **kwargs)

    spec = importlib.util.spec_from_file_location("src._container_analysis_data", source)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    monkeypatch.setitem(sys.modules, spec.name, module)
    monkeypatch.setattr(Path, "resolve", resolve)
    spec.loader.exec_module(module)


SALES_CODE = '''
import plotly.graph_objects as go
import matplotlib.pyplot as plt
import seaborn as sns
import statsmodels.api as sm
from scipy.stats import ttest_1samp
from sklearn.linear_model import LinearRegression
from sklearn.metrics import mean_squared_error
monthly = read_sql("""
SELECT substr(Date,1,7) AS Month, SUM(TotalRevenue) AS Revenue
FROM fact_sales GROUP BY Month ORDER BY Month
""")
sales = read_sql("""
SELECT s.Quantity*p.Price AS Feature, s.TotalRevenue AS Revenue
FROM fact_sales s JOIN dim_products p ON s.ProductID=p.ProductID
""")
model = LinearRegression().fit(sales[['Feature']], sales['Revenue'])
mse = mean_squared_error(sales['Revenue'],model.predict(sales[['Feature']]))
figure = go.Figure(go.Scatter(x=monthly['Month'],y=monthly['Revenue']))
chart = emit_plotly(figure,'Monthly sales')
figure, ax = plt.subplots()
sns.lineplot(data=monthly,x='Month',y='Revenue',ax=ax)
image = emit_image(figure,'Sales image')
rsquared = sm.OLS(sales['Revenue'],sm.add_constant(sales[['Feature']])).fit().rsquared
pvalue = ttest_1samp(sales['Revenue'],0).pvalue
emit_result(metrics={'revenue':float(monthly['Revenue'].sum()),'mse':float(mse),
'rsquared':float(rsquared),'pvalue':float(pvalue)},
tables=[make_table(monthly,'Monthly sales')],charts=[chart,image],
notes=['Synthetic data. This diagnostic model uses a derived feature, not a forecast.'])
'''

TREE_CODE = '''
from lightgbm import LGBMRegressor
import shap
sales = read_sql("""
SELECT s.Quantity,p.Price,s.TotalRevenue AS Revenue
FROM fact_sales s JOIN dim_products p ON s.ProductID=p.ProductID
ORDER BY s.SaleID LIMIT 300
""")
features = sales[['Quantity','Price']]
model = LGBMRegressor(n_estimators=12,num_leaves=7,n_jobs=1,verbosity=-1,
                      random_state=42).fit(features,sales['Revenue'])
sample = features.iloc[:8]
explanation = shap.TreeExplainer(model)(sample)
predictions = model.predict(sample)
reconstructed = explanation.base_values + explanation.values.sum(axis=1)
importance = pd.DataFrame({'Feature':features.columns,
                          'MeanAbsoluteSHAP':np.abs(explanation.values).mean(axis=0)})
emit_result(metrics={'additivity_error':float(np.max(np.abs(reconstructed-predictions))),
                     'explained_rows':len(sample),'prediction_mean':float(predictions.mean())},
            tables=[make_table(importance,'Prediction explanations')],
            notes=['Synthetic diagnostic model. SHAP does not establish causation.'])
'''

POLARS_CODE = '''
import polars as pl
sales = pl.from_pandas(read_sql("""
SELECT p.Category,s.TotalRevenue AS Revenue
FROM fact_sales s JOIN dim_products p ON s.ProductID=p.ProductID
"""))
by_category = (sales.group_by('Category').agg(pl.col('Revenue').sum().alias('売上'))
               .sort('Category').rename({'Category':'カテゴリ'}))
emit_result(metrics={'revenue':float(by_category['売上'].sum())},
            tables=[make_table(by_category.to_pandas(),'カテゴリ別売上')])
'''

CAUSAL_DATA_CODE = '''
rng = np.random.default_rng(42)
confounder = rng.normal(size=200)
treatment = confounder + rng.normal(size=200)
outcome = 2*treatment + confounder + rng.normal(scale=0.02,size=200)
'''

DOWHY_CODE = CAUSAL_DATA_CODE + '''
from dowhy import CausalModel
import networkx as nx
data = pd.DataFrame({'C':confounder,'T':treatment,'Y':outcome})
graph = nx.DiGraph([('C','T'),('C','Y'),('T','Y')])
model = CausalModel(data=data,treatment='T',outcome='Y',graph=graph)
identified = model.identify_effect(proceed_when_unidentifiable=False)
estimate = model.estimate_effect(identified,method_name='backdoor.linear_regression')
refutation = model.refute_estimate(identified,estimate,
                                  method_name='placebo_treatment_refuter',
                                  num_simulations=5,n_jobs=1,random_state=42)
emit_result(metrics={'causal_effect':float(estimate.value),
                     'placebo_effect':float(refutation.new_effect)},
            notes=['Known synthetic causal process with an observed confounder.'])
'''

BNLEARN_CODE = '''
import bnlearn as bn
data = pd.DataFrame({'T':[0,0,1,1]*50,'Y':[0,0,1,1]*50})
model = bn.make_DAG([('T','Y')])
model = bn.parameter_learning.fit(model,data,methodtype='bayes',n_jobs=1)
query = bn.inference.fit(model,variables=['Y'],evidence={'T':1})
emit_result(metrics={'probability':float(query.values[1]),
                     'probability_sum':float(np.sum(query.values))},
            tables=[make_table(pd.DataFrame({'Y':[0,1],'Probability':query.values}),
                               'Conditional probabilities')],
            notes=['Known Bayesian network; conditioning alone is not a causal intervention.'])
'''


@pytest.fixture
def catalog(tmp_path):
    return AnalysisCatalog(database_path=str(tmp_path / "sales.db"))


def configuration(tmp_path, **overrides):
    return Settings(
        ANALYSIS_DB_PATH=str(tmp_path / "sales.db"),
        ANALYSIS_WORK_DIR=str(tmp_path / "jobs"),
        AZURE_AI_PROJECT_ENDPOINT="https://example.services.ai.azure.com/api/projects/demo",
        CHAT_MODEL_DEPLOYMENT_NAME="chat",
        **overrides,
    )


class Generator:
    def __init__(self, *args):
        self.calls = []

    async def plan(self, question, code, error):
        self.calls.append((question, code, error))
        return AnalysisPlan(
            kind="python",
            code="emit_result(metrics={'bad': undefined_name})"
            if len(self.calls) == 1
            else SALES_CODE,
        )

    async def summarize(self, question, result):
        return f"Computed synthetic revenue: {result.metrics['revenue']} JPY."


@pytest.mark.anyio
async def test_japanese_instructions_reach_plans_repairs_and_summary(
    catalog, tmp_path, monkeypatch
):
    import src.analysis_agent as analysis_agent

    calls = []

    @asynccontextmanager
    async def client(settings):
        yield object()

    class CapturingAgent:
        def __init__(self, *, client, instructions, default_options):
            self.instructions = instructions

        async def run(self, message, *, options):
            calls.append((self.instructions, json.loads(message)))
            value = (
                AnalysisPlan(kind="explanation", reply="合成データの分析です。")
                if options["response_format"] is AnalysisPlan
                else AnalysisSummary(reply="計算済みの結果を要約します。")
            )
            return SimpleNamespace(value=value)

    monkeypatch.setattr(analysis_agent, "service_model_client", client)
    monkeypatch.setattr(analysis_agent, "Agent", CapturingAgent)
    generator = AnalysisGenerator(configuration(tmp_path), catalog)
    question = "Explain the sales results in English."
    error = AnalysisError(code="analysis_execution_failed", message="ValueError: invalid value")
    await generator.plan(question, "", None)
    await generator.plan(question, "raise ValueError('invalid value')", error)
    result = AnalysisResult(
        metrics={"売上（円）": 42},
        tables=[
            AnalysisTable(
                title="商品別売上", columns=["商品名"], rows=[["Example product"]], total_rows=1
            )
        ],
        notes=["合成データです。"],
    )
    await generator.summarize(question, result)
    assert len(calls) == 3
    for instructions, payload in calls:
        assert "Always write all user-facing text in Japanese" in instructions
        assert "regardless of the question's language" in instructions
        assert "actual newline characters" in instructions
        assert "Do not double-escape JSON strings" in instructions
        for label in (
            "result notes", "metric labels", "table titles", "display column names",
            "chart titles", "axis labels", "legends", "graph node labels",
        ):
            assert label in instructions
        assert payload["original_question"] == question
    assert calls[1][1]["latest_error"] == error.model_dump()
    assert calls[2][1]["computed_result"]["metrics"] == {"売上（円）": 42}
    assert calls[2][1]["computed_result"]["tables"][0]["rows"] == [["Example product"]]


def test_catalog_preserves_types_and_reloads_changed_csv(tmp_path, catalog):
    catalog.require_ready()
    assert [(table["name"], table["row_count"]) for table in catalog.context["tables"]] == [
        ("dim_dates", 730),
        ("dim_products", 24),
        ("fact_sales", 5000),
    ]
    with closing(sqlite3.connect(catalog.database_path)) as connection:
        assert connection.execute(
            "SELECT Month,typeof(Month) FROM dim_dates LIMIT 1"
        ).fetchone() == ("01", "text")
        assert (
            connection.execute("SELECT SUM(TotalRevenue) FROM fact_sales").fetchone()[0]
            == 281271950
        )
    source = tmp_path / "input"
    shutil.copytree(REPOSITORY / "sample-data", source)
    products = source / "dim_products.csv"
    products.write_text(
        products.read_text(encoding="utf-8").replace("家電", "New category"), encoding="utf-8"
    )
    changed = AnalysisCatalog(str(source), str(catalog.database_path))
    assert changed.data_version != catalog.data_version
    with closing(sqlite3.connect(changed.database_path)) as connection:
        assert (
            connection.execute(
                "SELECT COUNT(*) FROM dim_products WHERE Category='New category'"
            ).fetchone()[0]
            > 0
        )


def test_catalog_rejects_broken_foreign_key(tmp_path):
    source = tmp_path / "input"
    shutil.copytree(REPOSITORY / "sample-data", source)
    sales = source / "fact_sales.csv"
    rows = sales.read_text(encoding="utf-8").splitlines()
    row = rows[1].split(",")
    row[2] = "999999"
    rows[1] = ",".join(row)
    sales.write_text("\n".join(rows) + "\n", encoding="utf-8")
    with pytest.raises(BackendError) as caught:
        AnalysisCatalog(str(source), str(tmp_path / "invalid.db"))
    assert caught.value.code == "analysis_data_unavailable"
    assert isinstance(caught.value.__cause__, sqlite3.IntegrityError)
    assert "fact_sales" in str(caught.value.__cause__)
    assert "dim_products" in str(caught.value.__cause__)


def column(name, kind, *constraints):
    return {"name": name, "type": kind, "constraints": list(constraints)}


def write_dataset(directory, entities, files):
    directory.mkdir()
    (directory / "ontology.json").write_text(json.dumps({"entities": entities}), encoding="utf-8")
    for name, text in files.items():
        (directory / name).write_text(text, encoding="utf-8")
    return directory


GENERIC_ENTITIES = [
    {
        "name": "customers",
        "properties": [
            column("CustomerID", "Integer", "PRIMARY_KEY"),
            column("JoinedAt", "DateTime", "NOT_NULL"),
        ],
    },
    {
        "name": "orders",
        "source": "order_export",
        "properties": [
            column("OrderID", "Integer", "PRIMARY_KEY"),
            column("CustomerID", "Integer", "FOREIGN_KEY:customers.CustomerID"),
            column("OrderedAt", "DateTime"),
        ],
    },
    {
        "name": "order_lines",
        "properties": [
            column("OrderID", "Integer", "PRIMARY_KEY", "FOREIGN_KEY:orders.OrderID"),
            column("LineNo", "Integer", "PRIMARY_KEY", "RANGE:1-99"),
            column("Amount", "Decimal", "MIN:-10.5"),
        ],
    },
]
GENERIC_FILES = {
    "customers.csv": "JoinedAt,CustomerID\n2025-01-02 03:04,1\n2025-01-02T03:04:05.5,2\n",
    "order_export.csv": "OrderID,CustomerID,OrderedAt\n10,1,2025-02-01T00:00:00\n11,2,\n",
    "order_lines.csv": "OrderID,LineNo,Amount\n10,1,1.25\n10,2,-10.5\n11,1,3e2\n",
    "unrelated.csv": "not,in,ontology\n1,2,3\n",
}


def test_catalog_loads_any_number_of_tables_with_datetime(tmp_path):
    source = write_dataset(tmp_path / "generic", GENERIC_ENTITIES, GENERIC_FILES)
    catalog = AnalysisCatalog(str(source), str(tmp_path / "generic.db"))
    assert catalog.table_names == ("customers", "orders", "order_lines")
    assert [table["row_count"] for table in catalog.context["tables"]] == [2, 2, 3]
    assert catalog.context["tables"][2]["primary_key"] == ["OrderID", "LineNo"]
    assert "DateTime" in catalog.context["type_storage"]
    assert "synthetic" not in json.dumps(catalog.context)
    with closing(sqlite3.connect(catalog.database_path)) as connection:
        assert connection.execute(
            "SELECT JoinedAt FROM customers ORDER BY CustomerID"
        ).fetchall() == [("2025-01-02T03:04:00",), ("2025-01-02T03:04:05.500000",)]
        assert connection.execute("SELECT OrderedAt FROM orders WHERE OrderID=11").fetchone() == (
            None,
        )
        assert connection.execute("SELECT SUM(Amount) FROM order_lines").fetchone()[0] == 290.75
    single = write_dataset(
        tmp_path / "single", GENERIC_ENTITIES[:1], {"customers.csv": GENERIC_FILES["customers.csv"]}
    )
    assert AnalysisCatalog(str(single), str(tmp_path / "single.db")).table_names == ("customers",)


@pytest.mark.parametrize(
    ("change", "message"),
    [
        ({"customers.csv": "CustomerID,JoinedAt\n1,2025-01-02T03:04:05+09:00\n"}, "naive ISO"),
        ({"customers.csv": "CustomerID,JoinedAt\n1,2025-01-02T03:04:05Z\n"}, "line 2"),
        ({"customers.csv": "CustomerID,JoinedAt\n1,2025-01-02\n"}, "JoinedAt must be"),
        ({"customers.csv": "CustomerID,JoinedAt\n1,\n"}, "missing required value"),
        ({"customers.csv": "CustomerID,Joined\n1,2025-01-02T03:04\n"}, "missing=['JoinedAt']"),
        ({"order_lines.csv": "OrderID,LineNo,Amount\n10,1,-11\n"}, "CHECK constraint"),
        ({"order_lines.csv": "OrderID,LineNo,Amount\n10,1,1\n10,1,2\n"}, "UNIQUE constraint"),
        ({"order_export.csv": None}, "order_export.csv for table orders was not found"),
    ],
)
def test_catalog_rejects_invalid_generic_data(tmp_path, change, message):
    files = {name: text for name, text in {**GENERIC_FILES, **change}.items() if text is not None}
    source = write_dataset(tmp_path / "invalid", GENERIC_ENTITIES, files)
    with pytest.raises(BackendError) as caught:
        AnalysisCatalog(str(source), str(tmp_path / "invalid.db"))
    assert caught.value.code == "analysis_data_unavailable"
    assert message in str(caught.value.__cause__)


@pytest.mark.parametrize(
    ("properties", "message"),
    [
        ([column("ID", "Boolean")], "Unsupported type 'Boolean'"),
        ([column("ID", "Integer"), column("id", "String")], "Duplicate column name"),
        ([column("ID", "String", "MIN:0")], "MIN needs an Integer or Decimal column"),
        ([column("ID", "Integer", "FOREIGN_KEY:missing.ID")], "not defined in the ontology"),
        ([column("Bad-Name", "String")], "Invalid column name"),
    ],
)
def test_catalog_rejects_invalid_ontology(tmp_path, properties, message):
    source = write_dataset(
        tmp_path / "schema", [{"name": "items", "properties": properties}], {"items.csv": "ID\n"}
    )
    with pytest.raises(BackendError) as caught:
        AnalysisCatalog(str(source), str(tmp_path / "schema.db"))
    assert message in str(caught.value.__cause__)


def test_catalog_rejects_foreign_key_to_non_key_and_mismatched_type(tmp_path):
    entities = json.loads(json.dumps(GENERIC_ENTITIES))
    entities[1]["properties"][1]["constraints"] = ["FOREIGN_KEY:customers.JoinedAt"]
    source = write_dataset(tmp_path / "non-key", entities, GENERIC_FILES)
    with pytest.raises(BackendError) as caught:
        AnalysisCatalog(str(source), str(tmp_path / "non-key.db"))
    assert "only PRIMARY_KEY column or marked unique" in str(caught.value.__cause__)
    entities[0]["properties"][1]["unique"] = True
    source = write_dataset(tmp_path / "mismatch", entities, GENERIC_FILES)
    with pytest.raises(BackendError) as caught:
        AnalysisCatalog(str(source), str(tmp_path / "mismatch.db"))
    assert "must have the same type" in str(caught.value.__cause__)


def test_catalog_rejects_non_utf8_csv(tmp_path):
    source = write_dataset(tmp_path / "encoding", GENERIC_ENTITIES, GENERIC_FILES)
    text = "CustomerID,JoinedAt\n1,2025-01-02 03:04\n# 日本\n"
    (source / "customers.csv").write_bytes(text.encode("cp932"))
    with pytest.raises(BackendError) as caught:
        AnalysisCatalog(str(source), str(tmp_path / "encoding.db"))
    assert "customers.csv is not valid UTF-8" in str(caught.value.__cause__)


def test_validate_reports_summary_and_reason(tmp_path, capsys):
    source = write_dataset(tmp_path / "valid", GENERIC_ENTITIES, GENERIC_FILES)
    assert validate(str(source)) == 0
    assert "order_lines: 3 rows, 3 columns" in capsys.readouterr().out
    (source / "customers.csv").write_text("CustomerID,JoinedAt\n1,bad\n", encoding="utf-8")
    assert validate(str(source)) == 1
    error = capsys.readouterr().err
    assert "customers.csv line 2: column JoinedAt must be a naive ISO datetime" in error


@pytest.mark.anyio
async def test_real_python_sql_scikit_learn_and_plotly(catalog, tmp_path):
    workspace = tmp_path / "attempt"
    result = await PythonRunner(catalog, 640).run(SALES_CODE, workspace, monotonic() + 90)
    assert result.metrics["revenue"] == 281271950
    assert result.metrics["mse"] < 1e-10
    assert result.metrics["rsquared"] > 0.9999
    assert 0 <= result.metrics["pvalue"] <= 1
    assert result.tables[0].total_rows == 24
    assert result.tables[0].rows[0][0] == "2025-01"
    assert result.charts[0].kind == "plotly"
    assert result.charts[1].kind == "image"
    trace = json.loads((workspace / result.charts[0].filename).read_text())["data"][0]
    assert trace["type"] == "scatter"
    assert isinstance(trace["y"], list)
    assert len(trace["y"]) == 24


@pytest.mark.anyio
async def test_python_lightgbm_and_shap_predictions(catalog, tmp_path):
    result = await PythonRunner(catalog, 640).run(
        TREE_CODE, tmp_path / "attempt", monotonic() + 90
    )
    assert result.metrics["additivity_error"] < 1e-6
    assert result.metrics["explained_rows"] == 8
    assert result.metrics["prediction_mean"] > 0
    assert result.tables[0].total_rows == 2
    assert sum(row[1] for row in result.tables[0].rows) > 0


@pytest.mark.anyio
async def test_python_polars_with_pandas_interop(catalog, tmp_path):
    result = await PythonRunner(catalog, 640).run(
        POLARS_CODE, tmp_path / "attempt", monotonic() + 90
    )
    assert result.metrics["revenue"] == 281271950
    assert result.tables[0].columns == ["カテゴリ", "売上"]
    assert sorted(row[0] for row in result.tables[0].rows) == ["家電", "衣料", "食品"]


@pytest.mark.anyio
async def test_python_dowhy_recovers_known_effect(catalog, tmp_path):
    result = await PythonRunner(catalog, 640).run(
        DOWHY_CODE, tmp_path / "attempt", monotonic() + 90
    )
    assert result.metrics["causal_effect"] == pytest.approx(2, abs=0.1)
    assert abs(result.metrics["placebo_effect"]) < 0.5


@pytest.mark.anyio
async def test_python_bnlearn_inference(catalog, tmp_path):
    result = await PythonRunner(catalog, 640).run(
        BNLEARN_CODE, tmp_path / "attempt", monotonic() + 90
    )
    assert 0.5 < result.metrics["probability"] <= 1
    assert result.metrics["probability_sum"] == pytest.approx(1)
    assert result.tables[0].total_rows == 2


@pytest.mark.anyio
@pytest.mark.parametrize(
    "code,expected",
    [
        ("read_sql('DELETE FROM fact_sales')", "analysis_execution_failed"),
        ("print('no structured output')", "analysis_invalid_result"),
        ("emit_result(metrics={'bad':float('nan')})", "analysis_execution_failed"),
        ("import missing_analysis_package", "analysis_missing_library"),
        ("import subprocess", "analysis_import_not_allowed"),
    ],
)
async def test_execution_errors_are_explicit(catalog, tmp_path, code, expected):
    with pytest.raises(AnalysisAttemptError) as caught:
        await PythonRunner(catalog, 640).run(code, tmp_path / "attempt", monotonic() + 30)
    assert caught.value.detail.code == expected
    with closing(sqlite3.connect(catalog.database_path)) as connection:
        assert connection.execute("SELECT COUNT(*) FROM fact_sales").fetchone()[0] == 5000


def test_result_rejects_artifact_traversal(tmp_path):
    (tmp_path / "result.json").write_text(
        json.dumps(
            {
                "charts": [{"title": "bad", "kind": "image", "filename": "../chart-1.png"}],
            }
        )
    )
    with pytest.raises(AnalysisAttemptError) as caught:
        validate_result(tmp_path)
    assert caught.value.detail.code == "analysis_invalid_result"


@pytest.mark.parametrize(
    ("trace", "allowed"),
    [
        ({"type": "heatmap", "z": [[1.0, 0.5], [0.5, 1.0]]}, True),
        ({"type": "histogram2d", "x": [1, 2], "y": [3, 4]}, True),
        ({"type": "densitymap", "lat": [35.0], "lon": [139.0]}, False),
        ({"type": "choropleth", "locations": ["JPN"], "z": [1]}, False),
        ({"type": "scattergeo", "lat": [35.0], "lon": [139.0]}, False),
    ],
)
def test_result_allows_heatmaps_but_rejects_external_map_traces(tmp_path, trace, allowed):
    (tmp_path / "chart-1.plotly.json").write_text(json.dumps({"data": [trace], "layout": {}}))
    (tmp_path / "result.json").write_text(
        json.dumps(
            {"charts": [{"title": "chart", "kind": "plotly", "filename": "chart-1.plotly.json"}]}
        )
    )
    if allowed:
        assert validate_result(tmp_path).charts[0].filename == "chart-1.plotly.json"
    else:
        with pytest.raises(AnalysisAttemptError, match="external map resources"):
            validate_result(tmp_path)

@pytest.mark.anyio
async def test_jobs_repair_using_immutable_question_and_retain_private_artifacts(catalog, tmp_path):
    generator = Generator()
    jobs = AnalysisJobs(configuration(tmp_path), catalog, generator)
    owner = str(uuid4())
    job = jobs.start("Analyze the sales trend", owner)
    await jobs.tasks[job.id]
    completed = jobs.get(job.id, owner)
    assert completed.status == "completed"
    assert completed.attempt == 2
    assert completed.result.metrics["revenue"] == 281271950
    assert [question for question, _, _ in generator.calls] == [job.question, job.question]
    assert generator.calls[1][1] == "emit_result(metrics={'bad': undefined_name})"
    assert "NameError" in generator.calls[1][2].message
    assert not (jobs.root / job.id / "work").exists()
    chart = completed.result.charts[0]
    assert jobs.artifact(job.id, owner, chart.filename)[0].is_file()
    with pytest.raises(BackendError) as caught:
        jobs.artifact(job.id, str(uuid4()), chart.filename)
    assert caught.value.status_code == 404
    reloaded = AnalysisJobs(configuration(tmp_path), catalog, generator)
    assert reloaded.get(job.id, owner).reply == completed.reply


@pytest.mark.anyio
async def test_ten_attempt_limit_and_repeated_error_stop(catalog, tmp_path, monkeypatch):
    for repeated in (False, True):
        jobs = AnalysisJobs(configuration(tmp_path), catalog, Generator())
        count = 0

        async def fail(code, workspace, deadline, repeated=repeated):
            nonlocal count
            count += 1
            raise AnalysisAttemptError("bad_code", "same error" if repeated else f"error {count}")

        monkeypatch.setattr(jobs.runner, "run", fail)
        owner = str(uuid4())
        job = jobs.start("Analyze", owner)
        await jobs.tasks[job.id]
        failed = jobs.get(job.id, owner)
        assert failed.status == "failed"
        assert count == (3 if repeated else 10)
        assert failed.attempt == count


@pytest.mark.anyio
async def test_deadline_includes_generation_and_queueing(catalog, tmp_path):
    class Slow(Generator):
        async def plan(self, question, code, error):
            self.calls.append(question)
            await asyncio.sleep(1)
            return AnalysisPlan(kind="python", code=SALES_CODE)

    generator = Slow()
    jobs = AnalysisJobs(configuration(tmp_path, ANALYSIS_TIMEOUT_SECONDS=0.15), catalog, generator)
    owner = str(uuid4())
    started = monotonic()
    names = [f"job-{index}" for index in range(MAX_RUNNING_JOBS + 1)]
    submitted = [jobs.start(name, owner) for name in names]
    await asyncio.sleep(0.05)
    # Four jobs generate in parallel while the fifth is still queued.
    assert sorted(generator.calls) == names[:MAX_RUNNING_JOBS]
    await asyncio.gather(*list(jobs.tasks.values()))
    assert monotonic() - started < 0.4
    assert {jobs.get(job.id, owner).status for job in submitted} == {"timed_out"}


@pytest.mark.anyio
async def test_outstanding_job_limit_returns_busy(catalog, tmp_path):
    class Blocked(Generator):
        async def plan(self, question, code, error):
            await asyncio.Event().wait()

    jobs = AnalysisJobs(configuration(tmp_path), catalog, Blocked())
    owner = str(uuid4())
    for index in range(MAX_OUTSTANDING_JOBS):
        jobs.start(f"job-{index}", owner)
    with pytest.raises(BackendError) as caught:
        jobs.start("one too many", owner)
    assert (caught.value.status_code, caught.value.code) == (429, "analysis_busy")
    await jobs.close()


@pytest.mark.anyio
async def test_cancel_before_job_starts(catalog, tmp_path):
    jobs = AnalysisJobs(configuration(tmp_path), catalog, Generator())
    owner = str(uuid4())
    job = jobs.start("Cancel me", owner)
    cancelled = await jobs.cancel(job.id, owner)
    assert cancelled.status == "cancelled"
    assert not jobs.generator.calls


PARALLEL_CODE = """
from sklearn.utils.parallel import Parallel, delayed
calls = []
def mark(value):
    calls.append(value)
    return value
Parallel(n_jobs=4)(delayed(mark)(value) for value in range(8))
emit_result(metrics={"in_process_calls": len(calls)})
"""


@pytest.mark.anyio
async def test_joblib_runs_in_process_so_memory_limit_covers_all_work(catalog, tmp_path):
    result = await PythonRunner(catalog, 640).run(
        PARALLEL_CODE, tmp_path / "attempt", monotonic() + 60
    )
    assert result.metrics["in_process_calls"] == 8


@pytest.mark.anyio
async def test_python_deadline_kills_subprocess(catalog, tmp_path):
    started = monotonic()
    with pytest.raises(TimeoutError):
        await PythonRunner(catalog, 640).run(
            "while True: pass", tmp_path / "attempt", started + 0.2
        )
    assert monotonic() - started < 1


def test_analysis_api_owns_jobs_and_artifacts_without_search(tmp_path):
    app = create_app(
        settings=configuration(tmp_path), analysis_only=True, analysis_generator_factory=Generator
    )
    headers = {"X-Analysis-Session": str(uuid4())}
    with TestClient(app) as client:
        assert client.get("/health").status_code == 200
        assert client.get("/ready").status_code == 200
        assert client.post("/api/analysis/jobs", json={"question": "Analyze"}).status_code == 422
        assert (
            client.post("/api/analysis/jobs", headers=headers, json={"question": " "}).status_code
            == 422
        )
        response = client.post(
            "/api/analysis/jobs", headers=headers, json={"question": "Analyze sales"}
        )
        assert response.status_code == 202
        assert response.headers["Cache-Control"] == "no-store"
        assert response.headers["X-Request-ID"]
        path = "/api/analysis/jobs/" + response.json()["id"]
        assert client.get(path, headers={"X-Analysis-Session": str(uuid4())}).status_code == 404
        deadline = monotonic() + 20
        while monotonic() < deadline:
            job = client.get(path, headers=headers).json()
            if job["status"] in ("completed", "failed", "timed_out"):
                break
            time.sleep(0.05)
        assert job["status"] == "completed", job
        assert job["result"]["metrics"]["revenue"] == 281271950
        artifact = path + "/artifacts/" + job["result"]["charts"][0]["filename"]
        assert client.get(artifact, headers=headers).json()["data"][0]["type"] == "scatter"
        assert client.get(artifact, headers={"X-Analysis-Session": str(uuid4())}).status_code == 404
        assert client.get(path + "/artifacts/services.csv", headers=headers).status_code == 404
        assert client.post(path + "/cancel", headers=headers).json()["status"] == "completed"
        assert client.get("/api/service-search").status_code == 404
