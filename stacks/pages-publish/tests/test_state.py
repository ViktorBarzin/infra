"""Per-link saved state (2026-12-16, ADR-0042 amendment).

A Bundle published with ``state`` lets whoever holds one of its public links
keep up to 4096 bytes of text, read and written anonymously through
GET/PUT /_state/<token>. The pages shell calls those for the sandboxed page
(``pages:state``). Values live in the state dir, outside the viktor/pages
clone, so a republish keeps them and git never holds them.
"""

from __future__ import annotations

import os
import re
import subprocess

import pytest

from app import bundles, state
from tests.test_rich import AUTH_E, AUTH_V, api, bundle_files, f, site  # noqa: F401  (fixtures)


def publish(api, name="reader", *, with_state=True, public=True, who=AUTH_V, **extra):  # noqa: F811
    body = {"name": name, "files": bundle_files(), "public": public, **extra}
    if with_state:
        body["state"] = True
    r = api.post("/publish-bundle", headers=who, json=body)
    assert r.status_code == 200, r.text
    return r.json()


def token_of(result):
    return re.search(r"/p/([0-9a-f]{32})/", result["public_url"]).group(1)


def put(api, tok, data, **headers):  # noqa: F811
    body = data.encode("utf-8") if isinstance(data, str) else data
    return api.put(f"/_state/{tok}", content=body, headers={"Content-Type": "text/plain; charset=utf-8", **headers})


# ---- the round trip ---------------------------------------------------------


def test_nothing_saved_reads_null_then_a_write_reads_back(site, api):  # noqa: F811
    tok = token_of(publish(api))
    r = api.get(f"/_state/{tok}")
    assert r.status_code == 200, r.text
    assert r.json() == {"value": None}
    w = put(api, tok, "page 12 ü")
    assert w.status_code == 204, w.text
    assert api.get(f"/_state/{tok}").json() == {"value": "page 12 ü"}


def test_an_empty_string_is_a_value_not_null(site, api):  # noqa: F811
    tok = token_of(publish(api))
    assert put(api, tok, "").status_code == 204
    assert api.get(f"/_state/{tok}").json() == {"value": ""}


def test_answers_are_never_cached_and_carry_no_cors(site, api):  # noqa: F811
    tok = token_of(publish(api))
    for r in (api.get(f"/_state/{tok}"), put(api, tok, "x")):
        assert r.headers["cache-control"] == "no-store"
        assert "access-control-allow-origin" not in r.headers


def test_the_bundle_marker_records_state_on(site, api):  # noqa: F811
    res = publish(api)
    import json

    marker = json.loads((site.view() / res["path"] / ".pages-bundle.json").read_text())
    assert marker["state"] is True


def test_the_value_never_reaches_git(site, api):  # noqa: F811
    tok = token_of(publish(api))
    put(api, tok, "SAVED-VALUE-91f2")
    view = site.view()
    hits = subprocess.run(["git", "grep", "-l", "SAVED-VALUE-91f2"], cwd=view, capture_output=True, text=True)
    assert hits.stdout == ""
    assert open(os.path.join(site.state_dir, tok), encoding="utf-8").read() == "SAVED-VALUE-91f2"


# ---- on and off ----------------------------------------------------------------


def test_a_bundle_published_without_state_refuses_both_ops(site, api):  # noqa: F811
    tok = token_of(publish(api, with_state=False))
    assert api.get(f"/_state/{tok}").status_code == 404
    assert put(api, tok, "x").status_code == 404
    assert not os.path.exists(os.path.join(site.state_dir, tok))


def test_republish_with_state_keeps_the_value_and_without_it_turns_it_off(site, api):  # noqa: F811
    tok = token_of(publish(api))
    put(api, tok, "chapter 3")
    assert token_of(publish(api)) == tok
    assert api.get(f"/_state/{tok}").json() == {"value": "chapter 3"}
    publish(api, with_state=False)
    assert api.get(f"/_state/{tok}").status_code == 404
    assert put(api, tok, "y").status_code == 404
    publish(api)
    assert api.get(f"/_state/{tok}").json() == {"value": "chapter 3"}


def test_state_is_refused_for_a_single_page(site, api):  # noqa: F811
    r = api.post("/publish-bundle", headers=AUTH_V,
                 json={"name": "one.html", "files": [f("one.html", "<title>1</title>")], "state": True})
    assert r.status_code == 400
    assert "Bundle" in r.json()["detail"]


def test_a_single_pages_public_link_has_no_state(site, api):  # noqa: F811
    r = api.post("/publish-bundle", headers=AUTH_V,
                 json={"name": "one.html", "files": [f("one.html", "<title>1</title>")], "public": True})
    tok = token_of(r.json())
    assert api.get(f"/_state/{tok}").status_code == 404


def test_state_is_refused_with_a_bundle_token(site, api):  # noqa: F811
    r = api.post("/publish-bundle", headers={"Authorization": "Bearer tok-bundle"},
                 json={"files": [f("index.html", "hi")], "state": True})
    assert r.status_code == 400


def test_no_state_dir_means_no_state(site, api):  # noqa: F811
    tok = token_of(publish(api))
    site.state_dir = ""
    assert api.get(f"/_state/{tok}").status_code == 404
    assert put(api, tok, "x").status_code == 404


@pytest.mark.parametrize("tok", [
    "0" * 32, "A" * 32, "a" * 31, "a" * 33, "..%2f..%2fetc", ".links.json",
])
def test_unknown_or_malformed_tokens_are_404(site, api, tok):  # noqa: F811
    publish(api)
    assert api.get(f"/_state/{tok}").status_code == 404
    assert put(api, tok, "x").status_code == 404


def test_a_link_outside_the_repo_is_refused(site, api):  # noqa: F811
    tok = token_of(publish(api))
    link = os.path.join(site.repo_dir, "p", tok)
    os.unlink(link)
    outside = os.path.join(os.path.dirname(site.repo_dir), "outside")
    os.makedirs(outside)
    open(os.path.join(outside, ".pages-bundle.json"), "w").write('{"state": true}')
    os.symlink(outside, link)
    assert api.get(f"/_state/{tok}").status_code == 404


# ---- limits --------------------------------------------------------------------


def test_4096_bytes_pass_and_4097_are_refused(site, api):  # noqa: F811
    tok = token_of(publish(api))
    exact = "é" * (state.MAX_STATE_BYTES // 2)  # two bytes each
    assert put(api, tok, exact).status_code == 204
    over = put(api, tok, exact + "x")
    assert over.status_code == 413
    assert api.get(f"/_state/{tok}").json() == {"value": exact}
    assert state.MAX_STATE_BYTES == 4096


def test_a_declared_length_over_the_limit_is_refused_before_reading(site, api):  # noqa: F811
    tok = token_of(publish(api))
    r = api.put(f"/_state/{tok}", content=b"x", headers={"Content-Length": "5000"})
    assert r.status_code == 413


def test_a_body_that_is_not_utf8_is_refused(site, api):  # noqa: F811
    tok = token_of(publish(api))
    assert put(api, tok, b"\xff\xfe").status_code == 400
    assert api.get(f"/_state/{tok}").json() == {"value": None}


def test_writes_are_limited_per_link(site, api, monkeypatch):  # noqa: F811
    clock = [1000.0]
    monkeypatch.setattr(state, "now", lambda: clock[0])
    a = token_of(publish(api, "a"))
    b = token_of(publish(api, "b"))
    for i in range(state.WRITES_PER_MINUTE):
        assert put(api, a, str(i)).status_code == 204
    over = put(api, a, "late")
    assert over.status_code == 429
    assert over.headers["retry-after"]
    assert api.get(f"/_state/{a}").json() == {"value": str(state.WRITES_PER_MINUTE - 1)}
    assert put(api, b, "other link").status_code == 204  # each link has its own budget
    clock[0] += 61
    assert put(api, a, "next minute").status_code == 204
    assert state.WRITES_PER_MINUTE == 30


# ---- removal ---------------------------------------------------------------------


def saved(site, tok):  # noqa: F811
    return os.path.exists(os.path.join(site.state_dir, tok))


def test_unpublish_deletes_the_saved_value(site, api):  # noqa: F811
    res = publish(api)
    tok = token_of(res)
    put(api, tok, "x")
    assert api.post("/unpublish", headers=AUTH_V, json={"page": res["url"]}).status_code == 200
    assert not saved(site, tok)
    assert api.get(f"/_state/{tok}").status_code == 404


def test_unshare_deletes_the_saved_value(site, api):  # noqa: F811
    res = publish(api)
    tok = token_of(res)
    put(api, tok, "x")
    assert api.post("/unshare", headers=AUTH_V, json={"page": res["public_url"]}).json()["removed"] == 1
    assert not saved(site, tok)


def test_the_expiry_sweep_deletes_the_saved_value(site, api):  # noqa: F811
    res = publish(api, expires="1d")
    tok = token_of(res)
    put(api, tok, "x")
    bundles.expire(site, today="2026-11-14")
    assert not saved(site, tok)


# ---- the publisher's own view: POST /state -------------------------------------------


def test_the_publisher_reads_the_value_by_page_name_or_link(site, api):  # noqa: F811
    res = publish(api)
    tok = token_of(res)
    put(api, tok, "where I was")
    for page in ("reader", res["url"], res["public_url"]):
        r = api.post("/state", headers=AUTH_V, json={"page": page})
        assert r.status_code == 200, r.text
        assert r.json() == {
            "page": "wizard/2026-11-12-reader",
            "state": True,
            "links": [{"url": res["public_url"], "value": "where I was"}],
        }


def test_the_publisher_clears_the_value(site, api):  # noqa: F811
    res = publish(api)
    tok = token_of(res)
    put(api, tok, "x")
    r = api.post("/state", headers=AUTH_V, json={"page": "reader", "clear": True})
    assert r.status_code == 200, r.text
    assert r.json()["links"] == [{"url": res["public_url"], "value": None}]
    assert api.get(f"/_state/{tok}").json() == {"value": None}


def test_the_view_says_when_state_is_off_and_when_there_is_no_link(site, api):  # noqa: F811
    publish(api, "off", with_state=False)
    r = api.post("/state", headers=AUTH_V, json={"page": "off"})
    assert r.json()["state"] is False
    publish(api, "nolink", public=False)
    r = api.post("/state", headers=AUTH_V, json={"page": "nolink"})
    assert r.json() == {"page": "wizard/2026-11-12-nolink", "state": True, "links": []}


def test_another_user_cannot_read_or_clear_it(site, api):  # noqa: F811
    res = publish(api)
    tok = token_of(res)
    put(api, tok, "mine")
    for page in ("reader", res["url"], res["public_url"]):
        for clear in (False, True):
            r = api.post("/state", headers=AUTH_E, json={"page": page, "clear": clear})
            assert r.status_code == 404, (page, clear, r.text)
    assert api.post("/state", json={"page": "reader"}).status_code == 401
    assert api.get(f"/_state/{tok}").json() == {"value": "mine"}


def test_a_single_page_has_no_state_to_show(site, api):  # noqa: F811
    api.post("/publish-bundle", headers=AUTH_V,
             json={"name": "one.html", "files": [f("one.html", "<title>1</title>")]})
    assert api.post("/state", headers=AUTH_V, json={"page": "one.html"}).status_code == 400
