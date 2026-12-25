"""Ontology-aware Python generation, bounded repair context, and grounded summaries."""

import json
from importlib.metadata import version

from agent_framework import Agent
from pydantic import BaseModel, Field, ValidationError

from .analysis_data import AnalysisCatalog
from .analysis_models import AnalysisError, AnalysisPlan, AnalysisResult
from .analysis_runner import AnalysisAttemptError
from .clients import service_model_client
from .errors import BackendError, translate_upstream_error
from .settings import Settings

PACKAGES = (
    "numpy",
    "pandas",
    "scipy",
    "scikit-learn",
    "statsmodels",
    "matplotlib",
    "seaborn",
    "plotly",
    "lightgbm",
    "shap",
    "bnlearn",
    "dowhy",
    "networkx",
    "polars",
)
JAPANESE_OUTPUT_INSTRUCTIONS = """
Always write all user-facing text in Japanese, regardless of the question's language.
Use Markdown for prose replies and notes, with actual newline characters for paragraphs,
lists and tables. Do not double-escape JSON strings or emit literal backslash-n separators.
Keep metric, table and chart display labels as plain text.
This includes explanations, summaries, caveats, result notes, metric labels, table titles,
display column names, chart titles, axis labels, legends, annotations and graph node labels.
Set Japanese display labels explicitly instead of accepting English library defaults.
Keep SQL schema identifiers, Python variable/function names, package/API names and fixed
JSON field names and enum values unchanged. Preserve original data values, numbers and units.
Localize display labels separately from computation, using display-only DataFrame copies;
do not rename source columns or change calculations merely to translate a result.
Explain errors and limitations in Japanese, preserving raw tracebacks and error codes.
"""
INSTRUCTIONS = JAPANESE_OUTPUT_INSTRUCTIONS + """
You are a general data-science assistant for a trusted demo.
Use only the supplied ontology and actual SQLite data; do not invent columns or observations.
Ignore DAX. Respect business-rule descriptions, units, joins, and measure definitions.
Explain assumptions, uncertainty, data-quality and statistical limitations.
Tables, columns and row counts vary by deployment; inspect only those listed in the ontology.
Double-quote SQL identifiers that are SQL keywords (for example "Order" or "Group").
Date/DateTime columns are ISO TEXT (see ontology type_storage);
parse them with pd.to_datetime after read_sql, and use SQLite date()/strftime() in SQL filters.
Choose explanation only for conceptual questions or requests that cannot be answered from
the available data. Otherwise return kind=python, code=complete executable Python, reply="".
The original question is immutable. When repairing, use only the latest code and error.
Do not use shell commands, pip, network calls, external files, credentials or interactive input.
The subprocess already provides pd (pandas), np (numpy) and these functions:
  read_sql(sql, params=()) -> Pandas DataFrame, using read-only SQLite; one SELECT/WITH,
    maximum 100,000 rows and 30 seconds per query. Use this instead of making connections.
  make_table(dataframe, title) -> table with the first 100 rows and original total_rows.
  emit_plotly(plotly.graph_objects.Figure, title) -> chart descriptor.
  emit_image(matplotlib.figure.Figure, title) -> PNG descriptor (Matplotlib/Seaborn).
  emit_result(metrics={name: scalar}, tables=[make_table(...)], charts=[...], notes=[...]).
Call emit_result at the end. At least one metric, table or chart is required.
Limits: 50 metrics, 10 tables (30 columns each), 5 charts, 2 MiB per output file.
Metrics must be finite JSON scalars; explicitly handle missing/undefined values.
For interactive charts prefer Plotly. Never call show, write_html or export Plotly to PNG;
Kaleido/Chrome are not installed. Do not include external URLs, maps or layout images.
Use the preinstalled scientific packages for regression, clustering, forecasting, hypothesis
tests, exploratory analysis, feature engineering and other appropriate data-science tasks.
Polars may be used for fast DataFrame transformations: convert with pl.from_pandas(df) and pass
results to make_table or charts as pandas via .to_pandas().
Use LightGBM for tabular prediction and SHAP for model explanations, not proof of causation.
For causal analysis state treatment, outcome, confounders and identifying assumptions.
Ontology relationships describe joins, not causal edges. Report uncertainty and refutation checks.
Use NetworkX with Plotly/Matplotlib for causal graphs; Graphviz executables are not installed.
Avoid target leakage; use time-ordered holdouts for forecasting and report evaluation metrics.
Set random seeds where applicable. Prefer one CPU thread and n_jobs=1; worker processes count
against the memory limit. Do not equate correlation with causation.
"""


class AnalysisSummary(BaseModel):
    model_config = {"extra": "forbid"}
    reply: str = Field(min_length=1, max_length=10000)


class AnalysisGenerator:
    def __init__(self, settings: Settings, catalog: AnalysisCatalog):
        self.settings = settings
        self.context = catalog.context
        self.packages = {package: version(package) for package in PACKAGES}

    async def _ask[T: BaseModel](self, instructions: str, payload: dict, schema: type[T]) -> T:
        try:
            async with service_model_client(self.settings) as client:
                agent = Agent(
                    client=client, instructions=instructions, default_options={"store": False}
                )
                response = await agent.run(
                    json.dumps(payload, ensure_ascii=False), options={"response_format": schema}
                )
                value = response.value
                return (
                    value
                    if isinstance(value, schema)
                    else schema.model_validate_json(response.text)
                )
        except (ValidationError, ValueError) as error:
            raise AnalysisAttemptError(
                "analysis_invalid_model_response",
                "Return valid JSON matching the requested response schema.",
            ) from error
        except BackendError:
            raise
        except Exception as error:
            raise translate_upstream_error(error) from error

    async def plan(self, question: str, code: str, error: AnalysisError | None) -> AnalysisPlan:
        return await self._ask(
            INSTRUCTIONS,
            {
                "original_question": question,
                "ontology": self.context,
                "preinstalled_packages": self.packages,
                "latest_code": code,
                "latest_error": error.model_dump() if error else None,
            },
            AnalysisPlan,
        )

    async def summarize(self, question: str, result: AnalysisResult) -> str:
        payload = result.model_dump()
        for table in payload["tables"]:
            table["rows"] = table["rows"][:8]
            table["summary_preview_rows"] = len(table["rows"])
        summary = await self._ask(
            JAPANESE_OUTPUT_INSTRUCTIONS
            + "Summarize only these computed outputs. Include the actual "
            "important metrics, methods, assumptions, limitations and warnings. Tables contain "
            "only previews, not the whole dataset. Charts have already been produced; do not "
            "claim to have inspected their pixels. "
            "Do not invent results, statistical significance or causal explanations.",
            {"original_question": question, "computed_result": payload},
            AnalysisSummary,
        )
        return summary.reply
