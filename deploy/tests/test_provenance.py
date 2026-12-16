#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Fixtures for deploy/entry/verify_provenance.py (round-3 R3-1):
the real GitHub predicate carries the canonical repository URL and
the matching dependency URI; the bare slug must be rejected.

    python3 deploy/tests/test_provenance.py
"""

import base64
import json
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
VERIFIER = os.path.join(HERE, "..", "entry", "verify_provenance.py")
DIGEST = "a" * 64
TAG = "v1.2.3"
SLUG = "brad-richardson/ssx3-decomp-server"
COMMIT = "0123456789abcdef0123456789abcdef01234567"


def bundle(repository, uri, commit=COMMIT):
    statement = {
        "predicateType": "https://slsa.dev/provenance/v1",
        "subject": [{"name": "ssx3-lobby", "digest": {"sha256": DIGEST}}],
        "predicate": {
            "buildDefinition": {
                "externalParameters": {
                    "workflow": {
                        "repository": repository,
                        "ref": f"refs/tags/{TAG}",
                        "path": ".github/workflows/deploy.yml",
                    }
                },
                "internalParameters": {"github": {"event_name": "push"}},
                "resolvedDependencies": [
                    {"uri": uri, "digest": {"gitCommit": commit}}
                ],
            },
            "runDetails": {},
        },
    }
    payload = base64.b64encode(json.dumps(statement).encode()).decode()
    return {"dsseEnvelope": {"payload": payload}}


class ProvenanceTest(unittest.TestCase):
    def run_verifier(self, data, commit=COMMIT):
        with tempfile.NamedTemporaryFile(
            "w", suffix=".json", delete=False
        ) as f:
            json.dump(data, f)
            path = f.name
        proc = subprocess.run(
            [sys.executable, VERIFIER, path, DIGEST, TAG, SLUG, commit],
            capture_output=True, text=True,
        )
        os.unlink(path)
        return proc

    def test_canonical_url_and_uri_pass(self):
        proc = self.run_verifier(
            bundle(
                f"https://github.com/{SLUG}",
                f"git+https://github.com/{SLUG}@refs/tags/{TAG}",
            )
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout.strip(), COMMIT)

    def test_bare_slug_rejected(self):
        proc = self.run_verifier(
            bundle(SLUG, f"git+https://github.com/{SLUG}@refs/tags/{TAG}")
        )
        self.assertEqual(proc.returncode, 1)
        self.assertIn("canonical", proc.stderr + proc.stdout)

    def test_wrong_dependency_uri_rejected(self):
        proc = self.run_verifier(
            bundle(
                f"https://github.com/{SLUG}",
                f"git+https://github.com/{SLUG}@refs/heads/main",
            )
        )
        self.assertEqual(proc.returncode, 1)

    def test_wrong_commit_rejected(self):
        proc = self.run_verifier(
            bundle(
                f"https://github.com/{SLUG}",
                f"git+https://github.com/{SLUG}@refs/tags/{TAG}",
            ),
            commit="f" * 40,
        )
        self.assertEqual(proc.returncode, 1)
        self.assertIn("expected", proc.stderr + proc.stdout)

    def test_missing_expected_commit_rejected(self):
        proc = self.run_verifier(
            bundle(
                f"https://github.com/{SLUG}",
                f"git+https://github.com/{SLUG}@refs/tags/{TAG}",
            ),
            commit="",
        )
        self.assertEqual(proc.returncode, 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
