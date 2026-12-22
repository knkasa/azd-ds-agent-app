import json
from pathlib import Path

from .errors import BackendError
from .schemas import Category

_CATEGORIES = tuple(
    Category.model_validate(item)
    for item in json.loads(Path(__file__).with_name("category_catalog.json").read_text("utf-8"))
)
_CATEGORY_IDS = frozenset(category.id for category in _CATEGORIES)
_LEGACY_IDS = {
    "\u30ac\u30d0\u30ca\u30f3\u30b9": ("governance", "common"),
    "\u4eba\u4e8b\u30fb\u52b4\u52d9": ("hr_labor", "manuals"),
    "\u30b7\u30b9\u30c6\u30e0": ("systems", "faq"),
}


def get_categories() -> list[Category]:
    return list(_CATEGORIES)


def get_category_name(category_id: object) -> str | None:
    return next(
        (
            category.name
            for category in _CATEGORIES
            if category_id in (category.id, *_LEGACY_IDS.get(category.id, ()))
        ),
        None,
    )


def get_category_search_ids(category_id: str) -> list[str]:
    validate_category(category_id)
    return [category_id, *_LEGACY_IDS.get(category_id, ())]


def validate_category(category: str | None) -> None:
    if category is not None and category not in _CATEGORY_IDS:
        raise BackendError(400, "unknown_category", "Unknown category.")
