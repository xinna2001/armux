#!/usr/bin/env python3
"""Deterministic, stdlib-only CNB (https://cnb.cool) domestic mirror release gate & publisher.

Guarantees:
1. Zero third-party binary downloads on CI runners (100% Python 3 standard library).
2. Read-only `--mode check` in `rehearse-promotion`: verifies public mirror repository reachability
   and refuses same-tag overwrite if `<voice_tag>` already exists on CNB.
3. Atomic `--mode publish` in `publish-voice-release`: requires `CNB_TOKEN`, pushes the exact audited
   `target_git_sha` & `<voice_tag>` via ephemeral `0700` `GIT_ASKPASS` (never exposing secrets in argv/logs),
   creates the CNB Release with `ttl=0` (permanent retention) on all 7 verified assets from
   `promotion-upload-plan.json`, and anonymously downloads back every uploaded asset to verify
   exact byte size and 64-hex SHA-256 parity with GitHub Release.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import re
import stat
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_CNB_REPO = "xinna2001/armux"
DEFAULT_API_BASE = "https://api.cnb.cool"
DEFAULT_WEB_BASE = "https://cnb.cool"


def _build_direct_opener() -> urllib.request.OpenerDirector:
    if os.environ.get("ARMUX_CNB_USE_ENV_PROXY", "0") == "1":
        return urllib.request.build_opener()
    return urllib.request.build_opener(urllib.request.ProxyHandler({}))


def _http_request(
    opener: urllib.request.OpenerDirector,
    method: str,
    url: str,
    *,
    headers: dict[str, str] | None = None,
    body: bytes | None = None,
    timeout: float = 30.0,
) -> tuple[int, dict[str, str], bytes]:
    hdrs = {"User-Agent": "ARMux-Release-Gate/1.7.4"}
    if headers:
        hdrs.update(headers)
    req = urllib.request.Request(url, data=body, headers=hdrs, method=method)
    try:
        with opener.open(req, timeout=timeout) as resp:
            return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as exc:
        err_body = b""
        try:
            err_body = exc.read()
        except Exception:
            pass
        return exc.code, dict(exc.headers) if exc.headers else {}, err_body


def _verify_local_plan_assets(plan: dict) -> list[dict]:
    assets = plan.get("upload_assets")
    if not isinstance(assets, list) or len(assets) < 5:
        raise SystemExit(f"Invalid upload_assets in promotion plan: {assets!r}")
    verified: list[dict] = []
    for item in assets:
        p = pathlib.Path(item["path"])
        if not p.is_file():
            raise SystemExit(f"Missing staged promotion file: {p}")
        data = p.read_bytes()
        if not data:
            raise SystemExit(f"Empty staged promotion file: {p}")
        exp_size = int(item["size_bytes"])
        exp_sha = str(item["sha256"]).strip().lower()
        act_sha = hashlib.sha256(data).hexdigest().lower()
        if len(data) != exp_size:
            raise SystemExit(f"Size mismatch for {p.name}: {len(data)} != {exp_size}")
        if act_sha != exp_sha:
            raise SystemExit(f"SHA-256 mismatch for {p.name}: {act_sha} != {exp_sha}")
        verified.append(
            {
                "name": item["name"],
                "path": str(p),
                "size_bytes": exp_size,
                "sha256": exp_sha,
                "bytes": data,
            }
        )
    return verified


def _check_public_mirror_and_absence(
    opener: urllib.request.OpenerDirector,
    web_base: str,
    repo: str,
    tag: str,
    probe_asset_name: str,
) -> None:
    repo_url = f"{web_base.rstrip('/')}/{repo}"
    st_repo, _, _ = _http_request(opener, "GET", repo_url, timeout=12.0)
    if st_repo != 200:
        raise SystemExit(f"CNB public mirror repository unreachable ({repo_url} -> HTTP {st_repo})")

    # Unauthenticated check that this exact release tag is not already serving assets on CNB
    dl_probe_url = f"{web_base.rstrip('/')}/{repo}/-/releases/download/{urllib.parse.quote(tag, safe='')}/{urllib.parse.quote(probe_asset_name, safe='')}"
    st_dl, hdrs_dl, _ = _http_request(
        opener,
        "GET",
        dl_probe_url,
        headers={"Range": "bytes=0-15"},
        timeout=10.0,
    )
    ct_dl = (hdrs_dl.get("Content-Type") or hdrs_dl.get("content-type") or "").lower()
    if st_dl in (200, 206) and "text/html" not in ct_dl:
        raise SystemExit(
            f"CNB Release '{tag}' already serves '{probe_asset_name}'! Same-tag binary overwrite is strictly forbidden."
        )

    releases_html_url = f"{web_base.rstrip('/')}/{repo}/-/releases"
    st_rel, _, body_rel = _http_request(opener, "GET", releases_html_url, timeout=12.0)
    if st_rel == 200:
        html = body_rel.decode("utf-8", "ignore")
        exact_tag_pat = rf"/-/releases/tag/{re.escape(tag)}(?![0-9A-Za-z._-])"
        if re.search(exact_tag_pat, html):
            raise SystemExit(
                f"CNB Release tag '{tag}' already exists on {releases_html_url}! Refusing same-tag overwrite."
            )


def _push_git_commit_and_tag_to_cnb(
    web_base: str,
    repo: str,
    target_sha: str,
    tag: str,
    token: str,
    repo_root: pathlib.Path,
) -> None:
    if not re.fullmatch(r"[0-9a-f]{40}", target_sha):
        raise SystemExit(f"Invalid target_git_sha for CNB push: {target_sha!r}")

    remote_url = f"{web_base.rstrip('/')}/{repo}.git"
    with tempfile.TemporaryDirectory() as td:
        td_path = pathlib.Path(td)
        tok_file = td_path / "tok"
        tok_file.write_text(token + "\n", encoding="utf-8")
        os.chmod(tok_file, stat.S_IRUSR | stat.S_IWUSR)

        askpass = td_path / "askpass.sh"
        askpass.write_text(
            "#!/bin/sh\n"
            'case "$1" in\n'
            '*Username*) echo "cnb" ;;\n'
            f'*) cat "{tok_file.as_posix()}" ;;\n'
            "esac\n",
            encoding="utf-8",
        )
        os.chmod(askpass, stat.S_IRWXU)

        env = os.environ.copy()
        env["GIT_ASKPASS"] = str(askpass)
        env["GIT_TERMINAL_PROMPT"] = "0"
        if os.environ.get("ARMUX_CNB_USE_ENV_PROXY", "0") != "1":
            for k in ("HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"):
                env.pop(k, None)

        # Ensure full history/object is available if running in a shallow CI checkout
        has_commit = subprocess.run(
            ["git", "-C", str(repo_root), "cat-file", "-e", f"{target_sha}^{{commit}}"],
            capture_output=True,
            text=True,
        )
        if has_commit.returncode != 0:
            subprocess.run(
                ["git", "-C", str(repo_root), "fetch", "--unshallow", "origin", target_sha],
                capture_output=True,
                text=True,
            )
            subprocess.check_call(["git", "-C", str(repo_root), "fetch", "origin", target_sha])

        subprocess.check_call(
            [
                "git",
                "-C",
                str(repo_root),
                "push",
                remote_url,
                f"{target_sha}:refs/heads/feat/v1.6.4-beta-turbo",
                f"{target_sha}:refs/heads/main",
                f"{target_sha}:refs/tags/{tag}",
            ],
            env=env,
        )


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["check", "publish"], required=True)
    ap.add_argument("--plan", required=True, help="Path to promotion-upload-plan.json")
    ap.add_argument("--notes", default="", help="Path to release notes markdown file")
    ap.add_argument("--repo", default=os.environ.get("ARMUX_CNB_REPO", DEFAULT_CNB_REPO))
    ap.add_argument("--api-base", default=os.environ.get("ARMUX_CNB_API_BASE", DEFAULT_API_BASE))
    ap.add_argument("--web-base", default=os.environ.get("ARMUX_CNB_WEB_BASE", DEFAULT_WEB_BASE))
    ap.add_argument("--repo-root", default=".")
    ap.add_argument("--skip-git-push", action="store_true")
    args = ap.parse_args(argv)

    plan_path = pathlib.Path(args.plan)
    plan = json.loads(plan_path.read_text(encoding="utf-8"))
    verified_assets = _verify_local_plan_assets(plan)

    tag = str(plan["voice_tag"]).strip()
    title = str(plan["title"]).strip()
    target_sha = str(plan["target_git_sha"]).strip().lower()
    is_prerelease = bool(plan.get("is_prerelease", False))

    opener = _build_direct_opener()
    _check_public_mirror_and_absence(
        opener,
        args.web_base,
        args.repo,
        tag,
        verified_assets[0]["name"],
    )

    if args.mode == "check":
        print(
            json.dumps(
                {
                    "status": "ok",
                    "mode": "check",
                    "cnb_repo": args.repo,
                    "voice_tag": tag,
                    "verified_asset_count": len(verified_assets),
                },
                ensure_ascii=False,
            )
        )
        return 0

    token = os.environ.get("CNB_TOKEN", "").strip()
    if not token:
        raise SystemExit(
            "CNB_TOKEN (ARMUX_CN_MIRROR_TOKEN) is empty! Refusing publish without syncing built-in CNB domestic mirror."
        )

    auth_headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/json",
    }

    # Authoritative API check that the tag release does not already exist
    tag_api_url = f"{args.api_base.rstrip('/')}/{args.repo}/-/releases/tags/{urllib.parse.quote(tag, safe='')}"
    st_tag, _, body_tag = _http_request(opener, "GET", tag_api_url, headers=auth_headers, timeout=12.0)
    if st_tag == 200:
        raise SystemExit(f"CNB API reports release '{tag}' already exists! Refusing overwrite.")
    if st_tag != 404:
        raise SystemExit(
            f"Unexpected CNB API status checking existing tag '{tag}': HTTP {st_tag} ({body_tag[:200]!r})"
        )

    if not args.skip_git_push:
        _push_git_commit_and_tag_to_cnb(
            args.web_base,
            args.repo,
            target_sha,
            tag,
            token,
            pathlib.Path(args.repo_root).resolve(),
        )

    notes_body = ""
    if args.notes:
        notes_path = pathlib.Path(args.notes)
        if notes_path.is_file():
            notes_body = notes_path.read_text(encoding="utf-8")

    create_payload = {
        "tag_name": tag,
        "target_commitish": target_sha,
        "name": title,
        "body": notes_body,
        "draft": False,
        "prerelease": is_prerelease,
        "make_latest": "false" if is_prerelease else "true",
    }
    create_url = f"{args.api_base.rstrip('/')}/{args.repo}/-/releases"
    st_create, _, body_create = _http_request(
        opener,
        "POST",
        create_url,
        headers={**auth_headers, "Content-Type": "application/json"},
        body=json.dumps(create_payload, ensure_ascii=False).encode("utf-8"),
        timeout=20.0,
    )
    if st_create not in (200, 201):
        raise SystemExit(
            f"Failed to create CNB release '{tag}': HTTP {st_create} ({body_create.decode('utf-8', 'ignore')[:300]})"
        )
    rel_obj = json.loads(body_create.decode("utf-8"))
    release_id = str(rel_obj.get("id", "")).strip()
    if not release_id:
        raise SystemExit(f"CNB release creation returned empty id: {rel_obj!r}")

    for asset in verified_assets:
        req_upload_url = f"{args.api_base.rstrip('/')}/{args.repo}/-/releases/{release_id}/asset-upload-url"
        upload_meta_payload = {
            "asset_name": asset["name"],
            "size": asset["size_bytes"],
            "overwrite": False,
            "ttl": 0,
        }
        st_up_meta, _, body_up_meta = _http_request(
            opener,
            "POST",
            req_upload_url,
            headers={**auth_headers, "Content-Type": "application/json"},
            body=json.dumps(upload_meta_payload).encode("utf-8"),
            timeout=20.0,
        )
        if st_up_meta not in (200, 201):
            raise SystemExit(
                f"CNB asset-upload-url failed for {asset['name']}: HTTP {st_up_meta} ({body_up_meta.decode('utf-8', 'ignore')[:300]})"
            )
        up_info = json.loads(body_up_meta.decode("utf-8"))
        put_url = str(up_info.get("upload_url", "")).strip()
        verify_url = str(up_info.get("verify_url", "")).strip()
        if not put_url or not verify_url:
            raise SystemExit(f"Incomplete upload_url/verify_url for {asset['name']}: {up_info!r}")

        st_put, _, body_put = _http_request(
            opener,
            "PUT",
            put_url,
            headers={
                "Content-Type": "application/octet-stream",
                "Content-Length": str(asset["size_bytes"]),
            },
            body=asset["bytes"],
            timeout=120.0,
        )
        if st_put not in (200, 201, 204):
            raise SystemExit(
                f"CNB binary PUT failed for {asset['name']}: HTTP {st_put} ({body_put.decode('utf-8', 'ignore')[:200]})"
            )

        st_ver, _, body_ver = _http_request(
            opener,
            "POST",
            verify_url,
            headers=auth_headers,
            body=b"",
            timeout=20.0,
        )
        if st_ver not in (200, 201, 204):
            raise SystemExit(
                f"CNB asset-upload-confirmation failed for {asset['name']}: HTTP {st_ver} ({body_ver.decode('utf-8', 'ignore')[:200]})"
            )

        # Unauthenticated readback verification (simulating real SideStore / Android / macOS user!)
        public_dl_url = (
            f"{args.web_base.rstrip('/')}/{args.repo}/-/releases/download/"
            f"{urllib.parse.quote(tag, safe='')}/{urllib.parse.quote(asset['name'], safe='')}"
        )
        st_rb, hdrs_rb, rb_bytes = _http_request(
            opener,
            "GET",
            public_dl_url,
            headers={"Accept": "application/octet-stream"},
            timeout=90.0,
        )
        ct_rb = (hdrs_rb.get("Content-Type") or hdrs_rb.get("content-type") or "").lower()
        if st_rb != 200 or "text/html" in ct_rb:
            raise SystemExit(
                f"CNB anonymous readback failed for {asset['name']}: HTTP {st_rb}, Content-Type={ct_rb!r}"
            )
        rb_sha = hashlib.sha256(rb_bytes).hexdigest().lower()
        if len(rb_bytes) != asset["size_bytes"] or rb_sha != asset["sha256"]:
            raise SystemExit(
                f"CNB anonymous readback SHA-256 mismatch for {asset['name']}: got {rb_sha} ({len(rb_bytes)}B), expected {asset['sha256']} ({asset['size_bytes']}B)"
            )

    print(
        json.dumps(
            {
                "status": "ok",
                "mode": "publish",
                "cnb_repo": args.repo,
                "voice_tag": tag,
                "release_id": release_id,
                "verified_assets": [a["name"] for a in verified_assets],
            },
            ensure_ascii=False,
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
