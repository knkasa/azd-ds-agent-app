"""Service-search-only deployment entry point; legacy routes remain in src.main."""

from .main import create_app

app = create_app(analysis_only=True)
