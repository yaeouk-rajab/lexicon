from fastapi.testclient import TestClient

from lexicon.main import app
from tests.support.auth import bearer_headers_for

client = TestClient(app)


def _upload(corpus_id: str, headers: dict[str, str], content: bytes):
    return client.post(
        f"/api/v1/corpora/{corpus_id}/documents",
        files={"file": ("note.md", content, "text/markdown")},
        headers=headers,
    )


def test_a_short_document_is_indexed_and_an_empty_one_is_refused(db) -> None:
    headers = bearer_headers_for(client, "short-upload-user")
    created = client.post("/api/v1/corpora", json={"name": "short-docs"}, headers=headers)
    corpus_id = str(created.json()["id"])
    documents = f"/api/v1/corpora/{corpus_id}/documents"

    assert _upload(corpus_id, headers, b"# Limits\n\nOne request per second.").status_code == 201
    assert client.get(documents, headers=headers).json()[0]["chunk_count"] == 1

    refused = _upload(corpus_id, headers, b"# Limits\n")
    assert refused.status_code == 422
    assert refused.json()["error"]["code"] == "empty_document"
    kept = client.get(documents, headers=headers).json()[0]
    assert (kept["version"], kept["chunk_count"]) == (1, 1)
