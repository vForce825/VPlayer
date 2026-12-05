#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 VPlayer contributors
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.
"""VPlayer E2E 运行器与隐私/跳过/iCloud 守卫自测。"""

from __future__ import annotations

import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest


REPO_ROOT = Path(__file__).resolve().parents[2]
RUNNER = REPO_ROOT / "Scripts" / "run-e2e-acceptance.sh"
HELPER = REPO_ROOT / "Scripts" / "Support" / "e2e_report_helper.py"


class E2ERunnerContractTests(unittest.TestCase):
    def _make_fake_repo(self, tmp: Path) -> Path:
        repo = tmp / "fake-repo"
        repo.mkdir(parents=True)
        subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
        (repo / ".gitignore").write_text("/.local/\n/.vplayer-e2e.local.json\n*.local.m3u\nbuild/\n", encoding="utf-8")
        return repo

    def _make_executable(self, path: Path, body: str) -> Path:
        path.write_text(body, encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
        return path

    def test_missing_config_skips_cleanly_with_exit_zero(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo = self._make_fake_repo(tmp)
            out = tmp / "out"
            env = os.environ.copy()
            env.pop("VPLAYER_E2E_CONFIG", None)
            env.pop("VPLAYER_E2E_PLAYLIST", None)
            env.pop("VPLAYER_E2E_FORCE_SKIP", None)
            env["VPLAYER_E2E_SELF_TEST"] = "1"
            env["VPLAYER_E2E_TEST_REPO_ROOT"] = str(repo)

            proc = subprocess.run(
                [str(RUNNER), "--output-dir", str(out), "--derived-data", str(tmp / "dd")],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("[E2E SKIP]", proc.stdout)

    def test_explicit_nonexistent_config_skips_with_exit_zero(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            proc = subprocess.run(
                [
                    str(RUNNER),
                    "--config",
                    str(tmp / "does-not-exist.json"),
                    "--output-dir",
                    str(tmp / "out"),
                    "--derived-data",
                    str(tmp / "dd"),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("[E2E SKIP]", proc.stdout)

    def test_placeholder_example_invalid_config_skips_with_exit_zero(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo = self._make_fake_repo(tmp)
            local_dir = repo / ".local"
            local_dir.mkdir()
            cfg = local_dir / "e2e-config.json"
            cfg.write_text(
                json.dumps({"schemaVersion": 1, "playlistURL": "https://example.invalid/playlist.m3u"}),
                encoding="utf-8",
            )
            env = os.environ.copy()
            env["VPLAYER_E2E_SELF_TEST"] = "1"
            env["VPLAYER_E2E_TEST_REPO_ROOT"] = str(repo)
            proc = subprocess.run(
                [str(RUNNER), "--output-dir", str(tmp / "out"), "--derived-data", str(tmp / "dd")],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("[E2E SKIP]", proc.stdout)

    def test_unignored_config_inside_repo_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo = self._make_fake_repo(tmp)
            leaked_cfg = repo / "tracked-e2e.json"
            leaked_cfg.write_text(
                json.dumps({"schemaVersion": 1, "playlistURL": "https://private-unit-test.invalid/live.m3u"}),
                encoding="utf-8",
            )
            env = os.environ.copy()
            env["VPLAYER_E2E_SELF_TEST"] = "1"
            env["VPLAYER_E2E_TEST_REPO_ROOT"] = str(repo)
            proc = subprocess.run(
                [
                    str(RUNNER),
                    "--config",
                    str(leaked_cfg),
                    "--output-dir",
                    str(tmp / "out"),
                    "--derived-data",
                    str(tmp / "dd"),
                ],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(proc.returncode, 65, proc.stdout + proc.stderr)
            self.assertIn(".gitignore", proc.stderr)

    def test_icloud_output_path_is_rejected(self) -> None:
        fake_icloud = str(Path.home() / "Library" / "Mobile Documents" / "com~apple~CloudDocs" / "vplayer-e2e")
        proc = subprocess.run(
            ["python3", str(HELPER), "check-icloud", fake_icloud],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("iCloud", proc.stderr)

    def test_privacy_scan_blocks_secret_leak_with_exit_78(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo = self._make_fake_repo(tmp)
            (repo / ".local").mkdir()
            cfg = repo / ".local" / "e2e-config.json"
            secret_host = "secret-private-host-9981.test"
            cfg.write_text(
                json.dumps({"schemaVersion": 1, "playlistURL": f"https://{secret_host}/private.m3u"}),
                encoding="utf-8",
            )
            fake_xcode = self._make_executable(tmp / "fake-xcodebuild", "#!/usr/bin/env bash\nexit 0\n")
            fake_xctest = self._make_executable(
                tmp / "fake-xctest",
                f"#!/usr/bin/env bash\necho \"ACCIDENTAL LEAK: https://{secret_host}/private.m3u\"\nexit 0\n",
            )
            env = os.environ.copy()
            env["VPLAYER_E2E_SELF_TEST"] = "1"
            env["VPLAYER_E2E_TEST_REPO_ROOT"] = str(repo)
            env["VPLAYER_E2E_TEST_XCODEBUILD"] = str(fake_xcode)
            env["VPLAYER_E2E_TEST_XCTEST"] = str(fake_xctest)

            proc = subprocess.run(
                [str(RUNNER), "--output-dir", str(tmp / "out"), "--derived-data", str(tmp / "dd")],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(proc.returncode, 78, proc.stdout + proc.stderr)
            self.assertNotIn(secret_host, proc.stdout)
            self.assertNotIn(secret_host, proc.stderr)

    def test_verify_skip_mode_validates_xctest_skips(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo = self._make_fake_repo(tmp)
            fake_xcode = self._make_executable(tmp / "fake-xcodebuild", "#!/usr/bin/env bash\nexit 0\n")
            fake_xctest = self._make_executable(
                tmp / "fake-xctest",
                "#!/usr/bin/env bash\n"
                "[[ \"${VPLAYER_E2E_FORCE_SKIP:-}\" == \"1\" ]] || exit 9\n"
                "[[ -z \"${VPLAYER_E2E_CONFIG:-}\" ]] || exit 10\n"
                "echo \"Test Case '-[VPlayerMacOSE2ETests.E2E01 testOne]' skipped (0.001 seconds).\"\n"
                "exit 0\n",
            )
            env = os.environ.copy()
            env["VPLAYER_E2E_SELF_TEST"] = "1"
            env["VPLAYER_E2E_TEST_REPO_ROOT"] = str(repo)
            env["VPLAYER_E2E_TEST_XCODEBUILD"] = str(fake_xcode)
            env["VPLAYER_E2E_TEST_XCTEST"] = str(fake_xctest)

            proc = subprocess.run(
                [str(RUNNER), "--verify-skip", "--output-dir", str(tmp / "out"), "--derived-data", str(tmp / "dd")],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn("[E2E SKIP VERIFIED]", proc.stdout)
            self.assertTrue((tmp / "out" / "e2e-report.md").is_file())

    def test_no_proxy_strips_shell_proxy_environment_variables(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo = self._make_fake_repo(tmp)
            (repo / ".local").mkdir()
            cfg = repo / ".local" / "e2e-config.json"
            cfg.write_text(
                json.dumps({"schemaVersion": 1, "playlistURL": "https://unit-proxy-check.test/live.m3u"}),
                encoding="utf-8",
            )
            fake_xcode = self._make_executable(tmp / "fake-xcodebuild", "#!/usr/bin/env bash\nexit 0\n")
            fake_xctest = self._make_executable(
                tmp / "fake-xctest",
                "#!/usr/bin/env bash\n"
                "[[ -z \"${http_proxy:-}\" && -z \"${https_proxy:-}\" && -z \"${HTTP_PROXY:-}\" && -z \"${all_proxy:-}\" ]] || exit 11\n"
                "echo \"Test Case '-[VPlayerMacOSE2ETests.E2E01 testOne]' passed (0.001 seconds).\"\n"
                "exit 0\n",
            )
            env = os.environ.copy()
            env["http_proxy"] = "http://127.0.0.1:18080"
            env["https_proxy"] = "http://127.0.0.1:18080"
            env["HTTP_PROXY"] = "http://127.0.0.1:18080"
            env["all_proxy"] = "socks5://127.0.0.1:18081"
            env["VPLAYER_E2E_SELF_TEST"] = "1"
            env["VPLAYER_E2E_TEST_REPO_ROOT"] = str(repo)
            env["VPLAYER_E2E_TEST_XCODEBUILD"] = str(fake_xcode)
            env["VPLAYER_E2E_TEST_XCTEST"] = str(fake_xctest)

            proc = subprocess.run(
                [str(RUNNER), "--no-proxy", "--output-dir", str(tmp / "out"), "--derived-data", str(tmp / "dd")],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

    def test_render_reconciles_failed_xctest_status_over_stale_jsonl_passed(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            jsonl = tmp / "e2e-metrics.jsonl"
            log = tmp / "xctest.log"
            out = tmp / "e2e-report.md"
            jsonl.write_text(
                "\n".join([
                    json.dumps({
                        "suite": "E2E05_PauseResumeAndChannelSwitchingTests",
                        "testCase": "testLivePauseResumeCrossFormatSwitchAndRapidZapping",
                        "status": "passed",
                        "durationSeconds": 30.0,
                        "metrics": {"channel_b": "uhd-4k-ts#1"},
                    }),
                    json.dumps({
                        "suite": "E2E04_LiveStreamPlaybackMatrixTests",
                        "testCase": "testHTTPAndHTTPSHLSLivePlayback[https-hls]",
                        "status": "passed",
                        "durationSeconds": 6.5,
                        "metrics": {"channel_tag": "https-hls#1"},
                    }),
                    json.dumps({
                        "suite": "E2E04_LiveStreamPlaybackMatrixTests",
                        "testCase": "testHTTPAndHTTPSHLSLivePlayback[http-hls]",
                        "status": "failed",
                        "durationSeconds": 7.0,
                        "metrics": {"channel_tag": "http-hls#2"},
                    }),
                ]) + "\n",
                encoding="utf-8",
            )
            log.write_text(
                "Test Case '-[VPlayerMacOSE2ETests.E2E05_PauseResumeAndChannelSwitchingTests testLivePauseResumeCrossFormatSwitchAndRapidZapping]' failed (30.006 seconds).\n"
                "Test Case '-[VPlayerMacOSE2ETests.E2E04_LiveStreamPlaybackMatrixTests testHTTPAndHTTPSHLSLivePlayback]' failed (13.500 seconds).\n",
                encoding="utf-8",
            )
            proc = subprocess.run(
                [
                    "python3",
                    str(HELPER),
                    "render",
                    "--jsonl",
                    str(jsonl),
                    "--log",
                    str(log),
                    "--output",
                    str(out),
                    "--mode",
                    "headless",
                    "--exit-status",
                    "1",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            report = out.read_text(encoding="utf-8")
            self.assertIn(
                "| `E2E05_PauseResumeAndChannelSwitchingTests` | `testLivePauseResumeCrossFormatSwitchAndRapidZapping` | `failed` |",
                report,
            )
            self.assertIn(
                "| `E2E04_LiveStreamPlaybackMatrixTests` | `testHTTPAndHTTPSHLSLivePlayback[https-hls]` | `passed` |",
                report,
            )
            self.assertIn(
                "| `E2E04_LiveStreamPlaybackMatrixTests` | `testHTTPAndHTTPSHLSLivePlayback[http-hls]` | `failed` |",
                report,
            )


if __name__ == "__main__":
    unittest.main()
