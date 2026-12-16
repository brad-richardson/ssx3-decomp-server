#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Check a GitHub build-provenance bundle's signed predicate fields.

Called by deploy.sh AFTER cosign has verified the bundle cryptographically:

    verify_provenance.py BUNDLE DIGEST TAG REPO_SLUG EXPECTED_COMMIT

Every check reads one exact structured field (no substring scans) and
fails with an explicit message. Prints the source commit on success.
The repository identity is the canonical URL GitHub puts in the
predicate (https://github.com/<owner>/<repo>), and the matching
resolved dependency must name that repository at the requested tag
with the expected commit digest.
"""

import base64
import json
import sys


def fail(msg):
    sys.exit(f"provenance check failed: {msg}")


def main():
    bundle_path, digest, tag, slug, expected_commit = sys.argv[1:6]
    if not expected_commit:
        fail("EXPECTED_COMMIT is mandatory")
    repo_url = f"https://github.com/{slug}"
    dep_uri = f"git+{repo_url}@refs/tags/{tag}"

    try:
        bundle = json.load(open(bundle_path))
        payload = json.loads(base64.b64decode(bundle["dsseEnvelope"]["payload"]))
    except Exception as e:
        fail(f"bundle unreadable: {e}")

    if payload.get("predicateType") != "https://slsa.dev/provenance/v1":
        fail(f"predicateType is {payload.get('predicateType')!r}, not SLSA v1")

    subjects = payload.get("subject")
    if not isinstance(subjects, list):
        fail("statement has no subject list")
    if not any(
        isinstance(s, dict)
        and s.get("name") == "ssx3-lobby"
        and isinstance(s.get("digest"), dict)
        and s["digest"].get("sha256") == digest
        for s in subjects
    ):
        fail("no subject names ssx3-lobby with the computed digest")

    predicate = payload.get("predicate")
    if not isinstance(predicate, dict):
        fail("statement has no predicate object")
    definition = predicate.get("buildDefinition")
    if not isinstance(definition, dict):
        fail("predicate has no buildDefinition")
    external = definition.get("externalParameters")
    if not isinstance(external, dict) or not isinstance(
        external.get("workflow"), dict
    ):
        fail("buildDefinition has no externalParameters.workflow")
    workflow = external["workflow"]
    if workflow.get("repository") != repo_url:
        fail(
            f"workflow.repository is {workflow.get('repository')!r}, "
            f"not the canonical {repo_url!r}"
        )
    if workflow.get("ref") != f"refs/tags/{tag}":
        fail(f"workflow.ref is {workflow.get('ref')!r}, not refs/tags/{tag}")
    if workflow.get("path") != ".github/workflows/deploy.yml":
        fail(f"workflow.path is {workflow.get('path')!r}")

    internal = definition.get("internalParameters")
    if not isinstance(internal, dict) or not isinstance(
        internal.get("github"), dict
    ):
        fail("buildDefinition has no internalParameters.github")
    if internal["github"].get("event_name") != "push":
        fail(f"event_name is {internal['github'].get('event_name')!r}, not push")

    deps = definition.get("resolvedDependencies")
    if not isinstance(deps, list) or not deps:
        fail("buildDefinition has no resolvedDependencies")
    matching = [
        d
        for d in deps
        if isinstance(d, dict)
        and d.get("uri") == dep_uri
        and isinstance(d.get("digest"), dict)
        and isinstance(d["digest"].get("gitCommit"), str)
    ]
    if len(matching) != 1:
        fail(
            f"expected exactly one resolved dependency {dep_uri!r} "
            f"with a gitCommit digest, found {len(matching)}"
        )
    commit = matching[0]["digest"]["gitCommit"]
    if commit != expected_commit:
        fail(f"source commit {commit} != expected {expected_commit}")
    print(commit)


if __name__ == "__main__":
    main()
