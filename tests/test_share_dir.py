from pathlib import Path

import pytest

from share_dir import NotFound, Redirect, Serve, public_url, route

PREFIX = "/secret/"


@pytest.fixture
def root(tmp_path: Path) -> Path:
    shared = tmp_path / "shared"
    (shared / "sub").mkdir(parents=True)
    (shared / "index.html").write_text("home")
    (shared / "app.js").write_text("js")
    (shared / "sub" / "index.html").write_text("sub")
    (shared / ".env").write_text("SECRET=1")
    (tmp_path / "outside.txt").write_text("private")
    (shared / "escape.txt").symlink_to(tmp_path / "outside.txt")
    return shared


def test_redirects_the_bare_token_to_its_folder(root: Path):
    assert route("/secret", PREFIX, root) == Redirect(PREFIX)


def test_serves_index_html_at_the_root_and_in_a_subfolder(root: Path):
    assert route("/secret/", PREFIX, root) == Serve("index.html")
    assert route("/secret/sub/", PREFIX, root) == Serve("sub/index.html")


def test_serves_a_file_under_the_token(root: Path):
    assert route("/secret/app.js", PREFIX, root) == Serve("app.js")


@pytest.mark.parametrize("path", ["/", "/api/v1/models", "/app.js", "/secre/app.js", "/secretX/app.js"])
def test_refuses_anything_outside_the_token(root: Path, path: str):
    assert route(path, PREFIX, root) == NotFound()


@pytest.mark.parametrize("path", ["/secret/.env", "/secret/../outside.txt", "/secret/%2e%2e/outside.txt", "/secret/sub/../.env"])
def test_refuses_hidden_files_and_leaving_the_folder(root: Path, path: str):
    assert route(path, PREFIX, root) == NotFound()


def test_refuses_a_symlink_leading_outside_the_folder(root: Path):
    assert route("/secret/escape.txt", PREFIX, root) == NotFound()


def test_refuses_a_missing_file_and_a_folder_without_its_slash(root: Path):
    assert route("/secret/missing.js", PREFIX, root) == NotFound()
    assert route("/secret/sub", PREFIX, root) == NotFound()


def test_finds_the_public_url_in_cloudflared_s_banner():
    line = "2026-12-04T10:00:01Z INF |  https://alpha-beta-gamma.trycloudflare.com                  |\n"
    assert public_url(line) == "https://alpha-beta-gamma.trycloudflare.com"
    assert public_url("2026-12-04T10:00:00Z INF Requesting new quick Tunnel on trycloudflare.com...\n") is None
