"""Loopback-only synthetic PDF preview harness. Never imported by the production app."""

import argparse
import json
import sys
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

LOCATION = "https://examplestorage.blob.core.windows.net/documents/synthetic-guide.pdf"


def synthetic_pdf() -> bytes:
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [4 0 R 6 0 R 8 0 R] /Count 3 >>",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    for index, heading in enumerate(["Overview", "Time away", "Learning and growth"], 1):
        stream = (
            "q 0.10 0.34 0.24 rg 0 690 612 102 re f Q\n"
            "BT /F1 25 Tf 1 1 1 rg 42 744 Td (Synthetic employee guide) Tj ET\n"
            f"BT /F1 22 Tf 0.10 0.22 0.16 rg 42 636 Td ({index}. {heading}) Tj ET\n"
            "BT /F1 11 Tf 0.3 0.35 0.32 rg 42 606 Td "
            "(LOCAL SYNTHETIC FIXTURE - NOT COMPANY POLICY) Tj ET\n"
            "BT /F1 15 Tf 0.15 0.22 0.18 rg 42 550 Td (Preview validation document) Tj ET\n"
            "BT /F1 12 Tf 0.3 0.35 0.32 rg 42 521 Td "
            "(Page navigation, zoom and private delivery can be checked here.) Tj ET\n"
            "q 0.23 0.54 0.40 rg 42 430 340 34 re f Q\n"
            "q 0.86 0.71 0.29 rg 42 380 230 34 re f Q\n"
            "q 0.60 0.34 0.39 rg 42 330 140 34 re f Q\n"
            f"BT /F1 11 Tf 0.3 0.35 0.32 rg 42 48 Td (Synthetic page {index} of 3) Tj ET\n"
        ).encode("ascii")
        objects.append(
            (
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
                f"/Resources << /Font << /F1 3 0 R >> >> /Contents {len(objects) + 2} 0 R >>"
            ).encode()
        )
        objects.append(f"<< /Length {len(stream)} >>\nstream\n".encode() + stream + b"endstream")
    data = bytearray(b"%PDF-1.7\n")
    offsets = [0]
    for index, content in enumerate(objects, 1):
        offsets.append(len(data))
        data.extend(f"{index} 0 obj\n".encode() + content + b"\nendobj\n")
    xref = len(data)
    data.extend(f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode())
    for offset in offsets[1:]:
        data.extend(f"{offset:010d} 00000 n \n".encode())
    data.extend(
        f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode()
    )
    return bytes(data)


class DemoSearch:
    def __init__(self, settings):
        pass

    def search(self, query):
        return [
            {
                **self.get_document(key),
                "title": "Synthetic employee guide",
                "content": "Synthetic preview fixture, not company policy.",
                "category": "ガバナンス",
                "@search.rerankerScore": score,
            }
            for key, score in [("demo-page-2", 4), ("demo-page-1", 3), ("demo-outside", 2)]
        ]

    def get_document(self, key, **kwargs):
        pages = {"demo-page-2": 2, "demo-page-1": 1, "demo-outside": 99}
        if key not in pages:
            return None
        return {"chunk_id": key, "url": LOCATION, "page_number": pages[key]}

    def close(self):
        pass


class DemoBlob:
    def __init__(self, settings):
        self._bytes = synthetic_pdf()

    def metadata(self, name, **kwargs):
        from src.pdf_documents import BlobMetadata

        return BlobMetadata(len(self._bytes), '"synthetic-version-1"', "application/pdf")

    def read(self, name, offset, length, etag, **kwargs):
        yield self._bytes[offset : offset + length]

    def close(self):
        pass


class DemoFoundry:
    def __init__(self):
        self.responses = self

    async def create(self, **kwargs):
        answer = (
            "Synthetic preview check: the first citation opens indexed page 2. "
            "The second identifies page 1 of the same PDF. "
            "The third demonstrates stale, out-of-bounds page metadata. "
            "This is not company policy."
        )
        return {
            "status": "completed",
            "output_text": json.dumps({"sections": [{"text": answer, "source_ids": [0, 1, 2]}]}),
        }


def create_demo_app():
    from src.main import create_app
    from src.pdf_documents import DocumentService
    from src.settings import Settings

    settings = Settings(
        SEARCH_QUERY_MODE="hybrid",
        CHAT_MODEL_DEPLOYMENT_NAME="synthetic-model",
        PDF_PREVIEW_ENABLED=True,
        AZURE_AI_PROJECT_ENDPOINT="https://synthetic.test/api/projects/local-only",
        AZURE_LANGUAGE_ENDPOINT="https://synthetic.cognitiveservices.azure.com",
        AZURE_SEARCH_ENDPOINT="https://unit-search.search.windows.net",
        AZURE_SEARCH_INDEX_NAME="pdf-rag",
        AZURE_STORAGE_ACCOUNT_NAME="examplestorage",
        AZURE_STORAGE_CONTAINER_NAME="documents",
        AZURE_CLIENT_ID="",
        CITATION_ALLOWED_HOSTS="",
        AZURE_AI_PROJECTS_CONSOLE_LOGGING="false",
        AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING="false",
        PDF_MAX_BYTES=25 * 1024 * 1024,
        PDF_TRANSFER_TIMEOUT_SECONDS=30,
        PDF_MAX_CONCURRENCY=2,
    )

    async def client_factory(config):
        async def search(query, *, timeout):
            return DemoSearch(config).search(query)

        async def close():
            pass

        return SimpleNamespace(
            openai=DemoFoundry(),
            search=SimpleNamespace(search=search),
            pii=SimpleNamespace(check=AsyncMock(return_value=None)),
            close=close,
        )

    return create_app(
        settings=settings,
        client_factory=client_factory,
        document_factory=lambda config: DocumentService(
            config, search_factory=DemoSearch, blob_factory=DemoBlob
        ),
    )


if __name__ == "__main__":
    import uvicorn

    parser = argparse.ArgumentParser(description="Loopback-only synthetic PDF preview")
    parser.add_argument("--port", type=int, default=8011)
    arguments = parser.parse_args()
    uvicorn.run(create_demo_app(), host="127.0.0.1", port=arguments.port, access_log=False)
