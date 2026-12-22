"""Application-owned business context and category interpretation for generation."""

import json
from pathlib import Path

from .category_service import get_categories

_CONTEXT = json.loads(Path(__file__).with_name("prompt_context.json").read_text("utf-8"))


def get_business_context() -> str:
    return _CONTEXT["business_context"]


def get_category_interpretation_rules() -> str:
    categories = get_categories()
    descriptions = _CONTEXT["category_descriptions"]
    if set(descriptions) != {category.id for category in categories}:
        raise ValueError("Prompt category descriptions must match the category catalog.")
    definitions = "\n".join(
        f"- {category.name}: {descriptions[category.id]}" for category in categories
    )
    rules = "\n".join(f"- {rule}" for rule in _CONTEXT["interpretation_rules"])
    return (
        "# カテゴリ定義（検索結果そのものではありません）\n"
        f"{definitions}\n\n# 用語・会社名・カテゴリの解釈ルール\n{rules}"
    )


def build_common_prompt() -> str:
    business_context = get_business_context()
    interpretation_rules = get_category_interpretation_rules()
    return f"# 業務・利用目的の前提\n{business_context}\n\n{interpretation_rules}"
