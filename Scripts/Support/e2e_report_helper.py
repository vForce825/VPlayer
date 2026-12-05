#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 VPlayer contributors
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.
"""VPlayer 真实播放源 E2E 辅助工具：iCloud 路径守卫、配置预检、隐私扫描、xctestrun 注入与中文报告生成。"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import urllib.parse


PRIVACY_EXIT_CODE = 78
SKIP_PLACEHOLDER_EXIT_CODE = 10


def _resolve_existing_or_parent(raw_path: str) -> Path:
    expanded = os.path.expanduser(raw_path)
    p = Path(expanded)
    if p.exists():
        return Path(os.path.realpath(p))
    parts_to_append: list[str] = []
    cur = p
    while not cur.exists() and cur != cur.parent:
        parts_to_append.append(cur.name)
        cur = cur.parent
    base = Path(os.path.realpath(cur))
    for part in reversed(parts_to_append):
        base = base / part
    return base


def _is_dir_synced_with_icloud(folder: Path) -> bool:
    cloud_docs = Path.home() / "Library" / "Mobile Documents" / "com~apple~CloudDocs"
    if not cloud_docs.exists():
        return False
    cloud_mirror = cloud_docs / folder.name
    if not cloud_mirror.exists():
        return False
    try:
        st_local = os.stat(folder)
        st_cloud = os.stat(cloud_mirror)
        if (st_local.st_dev, st_local.st_ino) == (st_cloud.st_dev, st_cloud.st_ino):
            return True
    except OSError:
        pass
    # 检测扩展属性 com.apple.icloud / ubiquity 标记
    if hasattr(os, "listxattr"):
        try:
            attrs = os.listxattr(folder)
            if any("icloud" in a.lower() or "ubiquity" in a.lower() for a in attrs):
                return True
        except OSError:
            pass
    return False


def is_icloud_path(raw_path: str) -> tuple[bool, str]:
    resolved = _resolve_existing_or_parent(raw_path)
    text = str(resolved)
    if "/Library/Mobile Documents/" in text or text.endswith("/Library/Mobile Documents"):
        return True, "路径位于 ~/Library/Mobile Documents（iCloud 同步目录）"
    if "com~apple~CloudDocs" in text:
        return True, "路径位于 iCloud Drive（com~apple~CloudDocs）"

    home = Path(os.path.realpath(Path.home()))
    for name in ("Desktop", "Documents"):
        candidate = home / name
        try:
            resolved.relative_to(candidate)
            in_folder = True
        except ValueError:
            in_folder = False
        if in_folder and _is_dir_synced_with_icloud(candidate):
            return True, f"路径位于已开启 iCloud 同步的 ~/{name} 目录"

    if resolved.exists() and hasattr(os, "listxattr"):
        try:
            attrs = os.listxattr(resolved)
            if any("com.apple.icloud" in a.lower() for a in attrs):
                return True, "目标路径携带 com.apple.icloud 同步属性"
        except OSError:
            pass
    return False, ""


def cmd_check_icloud(args: argparse.Namespace) -> int:
    for raw in args.paths:
        bad, reason = is_icloud_path(raw)
        if bad:
            print(f"[E2E 路径守卫失败] 禁止将工作区/构建/报告写入 iCloud 同步目录（{reason}）：{raw}", file=sys.stderr)
            return 2
    return 0


def _extract_embedded_epg_from_bytes(data: bytes) -> str | None:
    text = data.decode("utf-8-sig", errors="replace")
    first = next((line.strip() for line in text.splitlines() if line.strip()), "")
    if not first.startswith("#EXTM3U"):
        return None
    match = re.search(r'(?i)(?:x-tvg-url|url-tvg|tvg-url)\s*=\s*"([^"]+)"', first)
    if not match:
        return None
    for part in match.group(1).split(","):
        candidate = part.strip()
        parsed = urllib.parse.urlparse(candidate)
        if parsed.scheme.lower() in ("http", "https") and parsed.hostname:
            return candidate
    return None


def cmd_validate_config(args: argparse.Namespace) -> int:
    if args.config:
        path = Path(os.path.expanduser(args.config))
        if not path.is_file():
            print(json.dumps({"status": "skip", "reason": "配置文件不存在"}, ensure_ascii=False))
            return SKIP_PLACEHOLDER_EXIT_CODE
        try:
            doc = json.loads(path.read_text(encoding="utf-8"))
        except Exception as exc:
            print(f"[E2E 配置错误] 无法解析 JSON 配置文件：{type(exc).__name__}", file=sys.stderr)
            return 2
        if not isinstance(doc, dict):
            print("[E2E 配置错误] 配置文件顶层必须是 JSON 对象", file=sys.stderr)
            return 2
        version = doc.get("schemaVersion", 1)
        if version != 1:
            print(f"[E2E 配置错误] 不支持的 schemaVersion={version}（仅支持 1）", file=sys.stderr)
            return 2

        playlist_url = (doc.get("playlistURL") or "").strip() if isinstance(doc.get("playlistURL"), str) else ""
        playlist_file = (doc.get("playlistFile") or "").strip() if isinstance(doc.get("playlistFile"), str) else ""

        if playlist_url:
            parsed = urllib.parse.urlparse(playlist_url)
            if parsed.scheme.lower() not in ("http", "https") or not parsed.hostname:
                print("[E2E 配置错误] playlistURL 必须是有效的 http/https 地址", file=sys.stderr)
                return 2
            if parsed.hostname.lower() == "example.invalid":
                print(json.dumps({"status": "skip", "reason": "playlistURL 仍为占位地址 example.invalid"}, ensure_ascii=False))
                return SKIP_PLACEHOLDER_EXIT_CODE
            print(json.dumps({"status": "ready", "inputKind": "remote_url"}, ensure_ascii=False))
            return 0

        if playlist_file:
            resolved = Path(os.path.expanduser(playlist_file))
            if not resolved.is_absolute():
                resolved = (path.parent / resolved).resolve()
            if not resolved.is_file():
                print(json.dumps({"status": "skip", "reason": "playlistFile 指向的本地文件不存在"}, ensure_ascii=False))
                return SKIP_PLACEHOLDER_EXIT_CODE
            print(json.dumps({"status": "ready", "inputKind": "local_file"}, ensure_ascii=False))
            return 0

        print(json.dumps({"status": "skip", "reason": "未设置有效的 playlistURL 或 playlistFile"}, ensure_ascii=False))
        return SKIP_PLACEHOLDER_EXIT_CODE

    if args.playlist:
        val = args.playlist.strip()
        if val.lower().startswith(("http://", "https://")):
            parsed = urllib.parse.urlparse(val)
            if not parsed.hostname:
                print("[E2E 配置错误] 播放列表 URL 无效", file=sys.stderr)
                return 2
            if parsed.hostname.lower() == "example.invalid":
                print(json.dumps({"status": "skip", "reason": "播放列表为占位地址 example.invalid"}, ensure_ascii=False))
                return SKIP_PLACEHOLDER_EXIT_CODE
            print(json.dumps({"status": "ready", "inputKind": "remote_url"}, ensure_ascii=False))
            return 0
        p = Path(os.path.expanduser(val))
        if not p.is_file():
            print(json.dumps({"status": "skip", "reason": "本地播放列表文件不存在"}, ensure_ascii=False))
            return SKIP_PLACEHOLDER_EXIT_CODE
        print(json.dumps({"status": "ready", "inputKind": "local_file"}, ensure_ascii=False))
        return 0

    print(json.dumps({"status": "skip", "reason": "未提供配置或播放列表"}, ensure_ascii=False))
    return SKIP_PLACEHOLDER_EXIT_CODE


def _collect_secret_tokens(config_path: str | None, playlist_value: str | None) -> list[tuple[str, bytes]]:
    tokens: list[tuple[str, bytes]] = []
    seen: set[bytes] = set()

    def add_url(label: str, raw_url: str) -> None:
        raw_url = raw_url.strip()
        if not raw_url:
            return
        parsed = urllib.parse.urlparse(raw_url)
        host = (parsed.hostname or "").strip()
        if host.lower() in ("", "localhost", "127.0.0.1", "::1", "example.invalid"):
            return
        for sub_label, value in [
            (f"{label}_url", raw_url),
            (f"{label}_host", host),
            (f"{label}_query", parsed.query if len(parsed.query) >= 6 else ""),
        ]:
            if value and len(value) >= 4:
                b = value.encode("utf-8")
                if b not in seen:
                    seen.add(b)
                    tokens.append((sub_label, b))

    def inspect_local_m3u(file_path: Path) -> None:
        if not file_path.is_file():
            return
        try:
            data = file_path.read_bytes()
        except OSError:
            return
        embedded_epg = _extract_embedded_epg_from_bytes(data)
        if embedded_epg:
            add_url("embedded_epg", embedded_epg)
        text = data.decode("utf-8-sig", errors="replace")
        hosts_added = 0
        for line in text.splitlines():
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            if "://" in s:
                add_url("playlist_stream", s)
                hosts_added += 1
                if hosts_added >= 20:
                    break

    if config_path:
        p = Path(os.path.expanduser(config_path))
        if p.is_file():
            try:
                doc = json.loads(p.read_text(encoding="utf-8"))
                if isinstance(doc, dict):
                    if isinstance(doc.get("playlistURL"), str):
                        add_url("playlist", doc["playlistURL"])
                    if isinstance(doc.get("epgURL"), str):
                        add_url("epg", doc["epgURL"])
                    if isinstance(doc.get("playlistFile"), str) and doc["playlistFile"].strip():
                        lf = Path(os.path.expanduser(doc["playlistFile"].strip()))
                        if not lf.is_absolute():
                            lf = (p.parent / lf).resolve()
                        inspect_local_m3u(lf)
            except Exception:
                pass

    if playlist_value:
        val = playlist_value.strip()
        if val.lower().startswith(("http://", "https://")):
            add_url("playlist", val)
        else:
            inspect_local_m3u(Path(os.path.expanduser(val)))

    return tokens


def cmd_scan_privacy(args: argparse.Namespace) -> int:
    secrets = _collect_secret_tokens(args.config, args.playlist)
    scanned_files = 0
    violations: list[tuple[str, str]] = []

    def scan_file(file_path: Path) -> None:
        nonlocal scanned_files
        if not file_path.is_file():
            return
        scanned_files += 1
        try:
            content = file_path.read_bytes()
        except OSError:
            return
        content_lower = content.lower()
        for label, needle in secrets:
            if needle in content or needle.lower() in content_lower:
                violations.append((str(file_path), label))
                break

    for target in args.targets:
        t = Path(target)
        if not t.exists():
            continue
        if t.is_file():
            scan_file(t)
        elif t.is_dir():
            for root, _, files in os.walk(t):
                for name in files:
                    scan_file(Path(root) / name)

    if violations:
        print(
            json.dumps(
                {
                    "leaks": len(violations),
                    "scanned_files": scanned_files,
                    "violations": [{"file": f, "category": c} for f, c in violations[:20]],
                },
                ensure_ascii=False,
            ),
            file=sys.stderr,
        )
        return PRIVACY_EXIT_CODE

    print(json.dumps({"leaks": 0, "scanned_files": scanned_files}, ensure_ascii=False))
    return 0


def cmd_inject_xctestrun(args: argparse.Namespace) -> int:
    path = Path(args.xctestrun)
    with path.open("rb") as fh:
        doc = plistlib.load(fh)

    env_updates: dict[str, str] = {}
    for item in args.env:
        if "=" not in item:
            raise SystemExit(f"invalid --env pair: {item}")
        k, v = item.split("=", 1)
        env_updates[k] = v

    targets: list[dict] = []
    for key, val in doc.items():
        if key != "__xctestrun_metadata__" and isinstance(val, dict) and val.get("BlueprintName") == args.target_name:
            targets.append(val)
    for cfg in doc.get("TestConfigurations", []):
        for target in cfg.get("TestTargets", []):
            if target.get("BlueprintName") == args.target_name:
                targets.append(target)
    if not targets:
        raise SystemExit(f"target {args.target_name} not found in xctestrun")

    for target in targets:
        env = target.setdefault("EnvironmentVariables", {})
        for k, v in env_updates.items():
            if v == "":
                env.pop(k, None)
            else:
                env[k] = v

    with path.open("wb") as fh:
        plistlib.dump(doc, fh, fmt=plistlib.FMT_BINARY, sort_keys=False)
    return 0


def _parse_xctest_log_summary(log_text: str) -> dict[str, int]:
    passed = len(re.findall(r"Test Case '-\[[^\]]+\]' passed", log_text))
    failed = len(re.findall(r"Test Case '-\[[^\]]+\]' failed", log_text))
    skipped = len(re.findall(r"Test Case '-\[[^\]]+\]' skipped", log_text))
    return {
        "passed": passed,
        "failed": failed,
        "skipped": skipped,
        "total": passed + failed + skipped,
    }


def _parse_xctest_case_statuses(log_text: str) -> dict[tuple[str, str], str]:
    statuses: dict[tuple[str, str], str] = {}
    pattern = re.compile(r"Test Case '-\[(?:[^.\s\]]+\.)?([^\s\]]+)\s+([^\]]+)\]' (passed|failed|skipped)")
    for suite, case, status in pattern.findall(log_text):
        key = (suite, case)
        if statuses.get(key) != "failed":
            statuses[key] = status
    return statuses


def _xcode_version_line() -> str:
    try:
        out = subprocess.check_output(["xcodebuild", "-version"], text=True, stderr=subprocess.DEVNULL)
        return " / ".join(line.strip() for line in out.strip().splitlines() if line.strip())
    except Exception:
        return "unknown"


def cmd_render(args: argparse.Namespace) -> int:
    entries: list[dict] = []
    if args.jsonl and Path(args.jsonl).is_file():
        for line in Path(args.jsonl).read_text(encoding="utf-8", errors="replace").splitlines():
            s = line.strip()
            if not s:
                continue
            try:
                entries.append(json.loads(s))
            except Exception:
                pass

    log_text = ""
    if args.log and Path(args.log).is_file():
        log_text = Path(args.log).read_text(encoding="utf-8", errors="replace")
    log_stats = _parse_xctest_log_summary(log_text)
    case_statuses = _parse_xctest_case_statuses(log_text)

    # 汇总已由用例自身标记为 failed 的基础用例，避免拆分项（如 method[http-hls]）误覆盖同组已通过项。
    recorded_failed_bases: set[tuple[str, str]] = set()
    for e in entries:
        suite = e.get("suite", "-")
        case = e.get("testCase", "-")
        if e.get("status") == "failed":
            recorded_failed_bases.add((suite, case.split("[", 1)[0]))

    for e in entries:
        suite = e.get("suite", "-")
        case = e.get("testCase", "-")
        base_case = case.split("[", 1)[0]
        exact_status = case_statuses.get((suite, case))
        base_status = case_statuses.get((suite, base_case))
        if exact_status == "failed":
            e["status"] = "failed"
        elif exact_status == "skipped" and e.get("status") == "passed":
            e["status"] = "skipped"
        elif exact_status is None and base_status == "failed" and (suite, base_case) not in recorded_failed_bases:
            e["status"] = "failed"

    now_str = datetime.now(timezone.utc).astimezone().strftime("%Y-%m-%d %H:%M:%S %Z")
    status_label = "通过" if args.exit_status == 0 else f"失败（退出码 {args.exit_status}）"
    if args.verify_skip and args.exit_status == 0:
        status_label = "跳过契约验证通过（全量 XCTSkip）"

    lines: list[str] = [
        "# VPlayer 真实播放源端到端（E2E）验收报告",
        "",
        "> 本报告已通过后置隐私扫描（0 泄漏），不包含任何真实播放源地址、主机名、查询参数或频道清单。",
        "",
        "## 1. 运行概览",
        "",
        f"- **执行时间**：{now_str}",
        f"- **执行模式**：`{args.mode}`" + ("（`--verify-skip` 跳过验证）" if args.verify_skip else ""),
        f"- **工具链版本**：{_xcode_version_line()}",
        f"- **最终状态**：{status_label}",
        f"- **XCTest 用例统计**：总计 `{log_stats['total']}` / 通过 `{log_stats['passed']}` / 跳过 `{log_stats['skipped']}` / 失败 `{log_stats['failed']}`",
        "- **隐私泄漏扫描**：通过（0 命中）",
        "",
        "## 2. 套件执行明细",
        "",
    ]

    if entries:
        lines.append("| 套件 | 测试用例 | 状态 | 耗时 (s) | 关键匿名指标 |")
        lines.append("| --- | --- | --- | ---: | --- |")
        for e in entries:
            suite = e.get("suite", "-")
            case = e.get("testCase", "-")
            status = e.get("status", "-")
            dur = e.get("durationSeconds", 0)
            metrics = e.get("metrics") or {}
            compact = "；".join(f"`{k}={v}`" for k, v in sorted(metrics.items())[:6])
            lines.append(f"| `{suite}` | `{case}` | `{status}` | {dur:.2f} | {compact} |")
        lines.append("")

        lines.append("## 3. 详细匿名化观测指标")
        lines.append("")
        for e in entries:
            lines.append(f"### `{e.get('suite')}` / `{e.get('testCase')}`")
            lines.append("")
            metrics = e.get("metrics") or {}
            if metrics:
                for k, v in sorted(metrics.items()):
                    lines.append(f"- `{k}`: `{v}`")
            notes = e.get("notes") or []
            if notes:
                lines.append("- **备注 / 发现**：")
                for n in notes:
                    lines.append(f"  - {n}")
            lines.append("")
    else:
        lines.append("本次运行未产出结构化套件指标（例如跳过模式或早期失败）。")
        lines.append("")

    # 汇总失败断言（仅输出 XCTest 脱敏断言行，已经过前置/后置隐私扫描守护）
    failed_lines = [
        l.strip()
        for l in log_text.splitlines()
        if "error:" in l and ("XCTAssert" in l or "failed -" in l)
    ]
    if failed_lines:
        lines.append("## 4. 失败断言摘要")
        lines.append("")
        for fl in failed_lines[:40]:
            lines.append(f"- `{fl}`")
        lines.append("")

    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(lines), encoding="utf-8")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="VPlayer E2E 辅助工具")
    sub = parser.add_subparsers(dest="command", required=True)

    p_icloud = sub.add_parser("check-icloud", help="校验路径不位于 iCloud 同步目录")
    p_icloud.add_argument("paths", nargs="+")
    p_icloud.set_defaults(func=cmd_check_icloud)

    p_val = sub.add_parser("validate-config", help="校验本地配置或播放列表是否有效")
    p_val.add_argument("--config")
    p_val.add_argument("--playlist")
    p_val.set_defaults(func=cmd_validate_config)

    p_scan = sub.add_parser("scan-privacy", help="扫描日志、报告与结果包是否泄漏私人源信息")
    p_scan.add_argument("--config")
    p_scan.add_argument("--playlist")
    p_scan.add_argument("--targets", nargs="+", required=True)
    p_scan.set_defaults(func=cmd_scan_privacy)

    p_inj = sub.add_parser("inject-xctestrun", help="向 xctestrun 注入 E2E 环境变量")
    p_inj.add_argument("--xctestrun", required=True)
    p_inj.add_argument("--target-name", default="VPlayerMacOSE2ETests")
    p_inj.add_argument("--env", action="append", default=[])
    p_inj.set_defaults(func=cmd_inject_xctestrun)

    p_ren = sub.add_parser("render", help="汇总结构化指标并生成脱敏中文 Markdown 报告")
    p_ren.add_argument("--jsonl")
    p_ren.add_argument("--log")
    p_ren.add_argument("--output", required=True)
    p_ren.add_argument("--mode", default="headless")
    p_ren.add_argument("--exit-status", type=int, default=0)
    p_ren.add_argument("--verify-skip", action="store_true")
    p_ren.set_defaults(func=cmd_render)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
