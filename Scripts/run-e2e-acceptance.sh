#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 VPlayer contributors
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.
#
# VPlayer 真实播放源端到端（E2E）验收运行器。
# - 默认查找仓库内被 .gitignore 忽略的 .local/e2e-config.json 或 .local/playlist.m3u；
# - 缺失本地配置时干净跳过并退出 0；
# - 强制禁止 iCloud 路径、禁止未忽略配置入库、禁止 set -x、强制执行后置隐私泄漏扫描（检出即退出 78）。

set -euo pipefail

usage() {
  cat <<'EOF'
用法：Scripts/run-e2e-acceptance.sh [选项]

选项：
  --config <路径>         指定本机 E2E JSON 配置文件（优先级高于默认 .local/e2e-config.json）
  --playlist <路径或URL>  直接指定本地 .m3u/.m3u8 文件或 HTTP/HTTPS 地址（建议优先使用 JSON 配置文件，避免命令行留痕）
  --mode <模式>           执行模式：headless（默认，xcrun xctest 无锁屏直跑）或 xcodebuild（生成 .xcresult）
  --only-testing <用例>   仅运行指定测试类或方法（例如 E2E04_LiveStreamPlaybackMatrixTests，可重复）
  --verify-skip           强制验证缺失配置时的 XCTSkip 契约（设置 VPLAYER_E2E_FORCE_SKIP=1 并运行 XCTest）
  --output-dir <目录>     本次运行输出目录（默认 build/e2e/<时间戳>-<PID>，禁止指向 iCloud 目录）
  --derived-data <目录>   DerivedData 目录（默认 build/DerivedDataE2E，禁止指向 iCloud 目录）
  --archive               隐私扫描通过后，将脱敏中文报告（及 .xcresult）归档到
                          ~/Library/Application Support/VPlayer/DevelopmentArchive/YYYY-MM-DD-真实源E2E验收/
  --no-build              复用 --derived-data 中已构建的测试产物，跳过 build-for-testing
  --no-proxy              执行测试时清除 http_proxy/https_proxy/all_proxy 环境变量（可选；VPFFmpegDemuxer 已默认忽略进程 http_proxy）
  -h, --help              显示此帮助信息

环境变量：
  VPLAYER_E2E_CONFIG      默认配置文件路径覆盖
  VPLAYER_E2E_PLAYLIST    直接播放列表路径或 URL 覆盖
  VPLAYER_E2E_FORCE_SKIP  设为 1 时强制触发跳过契约

快速配置示例：
  mkdir -p .local
  cp Tests/Fixtures/E2E/e2e-config.example.json .local/e2e-config.json
  # 编辑 .local/e2e-config.json 填入本机真实播放源地址（该目录已被 .gitignore 忽略）
EOF
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$script_dir/.." && pwd -P)"
helper="$repo_root/Scripts/Support/e2e_report_helper.py"

config_arg=""
playlist_arg=""
mode="headless"
verify_skip=0
output_dir=""
derived_data=""
archive_report=0
no_build=0
no_proxy=0
only_testing=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)
      [[ $# -ge 2 ]] || { echo "参数 $1 需要路径值" >&2; exit 64; }
      config_arg="$2"
      shift 2
      ;;
    --playlist)
      [[ $# -ge 2 ]] || { echo "参数 $1 需要路径或 URL 值" >&2; exit 64; }
      playlist_arg="$2"
      shift 2
      ;;
    --mode)
      [[ $# -ge 2 ]] || { echo "参数 $1 需要模式值（headless 或 xcodebuild）" >&2; exit 64; }
      mode="$2"
      shift 2
      ;;
    --only-testing)
      [[ $# -ge 2 ]] || { echo "参数 $1 需要测试类或方法名" >&2; exit 64; }
      only_testing+=("$2")
      shift 2
      ;;
    --verify-skip)
      verify_skip=1
      shift
      ;;
    --output-dir)
      [[ $# -ge 2 ]] || { echo "参数 $1 需要目录路径" >&2; exit 64; }
      output_dir="$2"
      shift 2
      ;;
    --derived-data)
      [[ $# -ge 2 ]] || { echo "参数 $1 需要目录路径" >&2; exit 64; }
      derived_data="$2"
      shift 2
      ;;
    --archive)
      archive_report=1
      shift
      ;;
    --no-build)
      no_build=1
      shift
      ;;
    --no-proxy)
      no_proxy=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "未知参数：$1" >&2
      usage >&2
      exit 64
      ;;
  esac
done

case "$mode" in
  headless|xcodebuild) ;;
  *)
    echo "不支持的 --mode：${mode}（仅支持 headless 或 xcodebuild）" >&2
    exit 64
    ;;
esac

# 自测隔离钩子（仅在 VPLAYER_E2E_SELF_TEST=1 时允许覆盖二进制命令）
xcodebuild_bin="xcodebuild"
xctest_bin="xcrun"
if [[ "${VPLAYER_E2E_SELF_TEST:-0}" == "1" ]]; then
  xcodebuild_bin="${VPLAYER_E2E_TEST_XCODEBUILD:-xcodebuild}"
  xctest_bin="${VPLAYER_E2E_TEST_XCTEST:-xcrun}"
  repo_root="${VPLAYER_E2E_TEST_REPO_ROOT:-$repo_root}"
fi

derived_data="${derived_data:-$repo_root/build/DerivedDataE2E}"
run_id="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
run_dir="${output_dir:-$repo_root/build/e2e/$run_id}"
archive_base="${VPLAYER_E2E_ARCHIVE_ROOT:-$HOME/Library/Application Support/VPlayer/DevelopmentArchive}"

# 1. iCloud 路径守卫（严格遵守 AGENTS.md）
icloud_check_paths=("$repo_root" "$derived_data" "$run_dir")
if (( archive_report != 0 )); then
  icloud_check_paths+=("$archive_base")
fi
python3 "$helper" check-icloud "${icloud_check_paths[@]}"

# 2. 发现本机配置或播放列表，处理缺失跳过契约
resolved_config=""
resolved_playlist=""

if (( verify_skip == 0 )); then
  if [[ "${VPLAYER_E2E_FORCE_SKIP:-0}" == "1" ]]; then
    echo "[E2E SKIP] 已设置 VPLAYER_E2E_FORCE_SKIP=1，跳过真实播放源端到端测试。"
    exit 0
  fi

  if [[ -n "$config_arg" ]]; then
    resolved_config="$config_arg"
  elif [[ -n "$playlist_arg" ]]; then
    resolved_playlist="$playlist_arg"
  elif [[ -n "${VPLAYER_E2E_CONFIG:-}" ]]; then
    resolved_config="${VPLAYER_E2E_CONFIG}"
  elif [[ -n "${VPLAYER_E2E_PLAYLIST:-}" ]]; then
    resolved_playlist="${VPLAYER_E2E_PLAYLIST}"
  else
    for candidate in \
      "$repo_root/.local/e2e-config.json" \
      "$repo_root/.vplayer-e2e.local.json"; do
      if [[ -f "$candidate" ]]; then
        resolved_config="$candidate"
        break
      fi
    done
    if [[ -z "$resolved_config" ]]; then
      for candidate in \
        "$repo_root/.local/playlist.m3u" \
        "$repo_root/.local/playlist.m3u8"; do
        if [[ -f "$candidate" ]]; then
          resolved_playlist="$candidate"
          break
        fi
      done
      if [[ -z "$resolved_playlist" && -d "$repo_root/.local" ]]; then
        discovered_playlist="$(find "$repo_root/.local" -maxdepth 1 -type f \( -name '*.m3u' -o -name '*.m3u8' \) | LC_ALL=C sort | head -n 1)"
        if [[ -n "$discovered_playlist" ]]; then
          resolved_playlist="$discovered_playlist"
        fi
      fi
    fi
  fi

  if [[ -z "$resolved_config" && -z "$resolved_playlist" ]]; then
    echo "[E2E SKIP] 未找到本地 E2E 配置文件（.local/e2e-config.json）或本地播放列表（.local/playlist.m3u），跳过真实播放源端到端测试。"
    echo "提示：可参考 Tests/Fixtures/E2E/e2e-config.example.json 在 .local/e2e-config.json 中配置本机私有播放源。"
    exit 0
  fi

  # 若明确传入的路径不存在，同样遵守缺省跳过语义并退出 0
  if [[ -n "$resolved_config" && ! -f "$resolved_config" ]]; then
    echo "[E2E SKIP] 指定的本地 E2E 配置文件不存在，跳过真实播放源端到端测试。"
    exit 0
  fi
  if [[ -n "$resolved_playlist" && ! "$resolved_playlist" =~ ^https?:// && ! -f "$resolved_playlist" ]]; then
    echo "[E2E SKIP] 指定的本地播放列表文件不存在，跳过真实播放源端到端测试。"
    exit 0
  fi

  # 3. Git 忽略安全守卫：位于仓库内的私有配置或播放列表必须已被 .gitignore 忽略
  check_repo_ignored() {
    local target_file="$1"
    [[ -f "$target_file" ]] || return 0
    local abs_target abs_repo
    abs_target="$(cd "$(dirname "$target_file")" && pwd -P)/$(basename "$target_file")"
    abs_repo="$(cd "$repo_root" && pwd -P)"
    if [[ "$abs_target" == "$abs_repo"/* ]]; then
      if ! git -C "$repo_root" check-ignore -q -- "$abs_target"; then
        echo "[E2E 安全拦截] 仓库内的配置文件未被 .gitignore 忽略，拒绝运行以防误提交：$abs_target" >&2
        echo "请将本地配置移至 .local/e2e-config.json 或 .vplayer-e2e.local.json。" >&2
        exit 65
      fi
    fi
  }
  if [[ -n "$resolved_config" ]]; then
    check_repo_ignored "$resolved_config"
  fi
  if [[ -n "$resolved_playlist" && ! "$resolved_playlist" =~ ^https?:// ]]; then
    check_repo_ignored "$resolved_playlist"
  fi

  # 4. 配置格式与占位地址预检
  validate_args=()
  if [[ -n "$resolved_config" ]]; then
    validate_args=(--config "$resolved_config")
  else
    validate_args=(--playlist "$resolved_playlist")
  fi
  set +e
  validate_output="$(python3 "$helper" validate-config "${validate_args[@]}")"
  validate_status=$?
  set -e
  if [[ $validate_status -eq 10 ]]; then
    echo "[E2E SKIP] 本地 E2E 配置跳过：$validate_output"
    exit 0
  elif [[ $validate_status -ne 0 ]]; then
    exit "$validate_status"
  fi
fi

# 5. 前置依赖检查（不擅自运行 xcodegen 修改工程）
if [[ "${VPLAYER_E2E_SELF_TEST:-0}" != "1" ]]; then
  if [[ ! -f "$repo_root/Vendor/FFmpeg/Artifacts-macOS/FFmpeg.xcframework/Info.plist" ]]; then
    echo "[E2E 错误] 缺少 macOS FFmpeg.xcframework，请先运行 Scripts/build-ffmpeg.sh --platform macos" >&2
    exit 1
  fi
  if [[ ! -f "$repo_root/Sources/VPlayerPlayback/Resources/VPlayerPlayback-macos.metallib" ]]; then
    "$repo_root/Scripts/build-metal-libraries.sh" --platform macos
  fi
  if ! grep -q "VPlayerMacOSE2ETests" "$repo_root/VPlayer.xcodeproj/project.pbxproj"; then
    echo "[E2E 错误] VPlayer.xcodeproj 中未找到 VPlayerMacOSE2ETests 目标，请先运行 Scripts/bootstrap.sh --generate" >&2
    exit 1
  fi
fi

umask 077
mkdir -p "$run_dir"
build_log="$run_dir/build.log"
test_log="$run_dir/xctest.log"
jsonl_path="$run_dir/e2e-metrics.jsonl"
report_md="$run_dir/e2e-report.md"
result_bundle="$run_dir/VPlayerE2E.xcresult"
: > "$build_log"
: > "$test_log"
: > "$jsonl_path"

# 6. 构建测试产物
if (( no_build == 0 )); then
  echo "[E2E] 正在构建 VPlayerMacOSE2E（DerivedData: ${derived_data}）..."
  set +e
  "$xcodebuild_bin" build-for-testing \
    -project "$repo_root/VPlayer.xcodeproj" \
    -scheme VPlayerMacOSE2E \
    -configuration Debug \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$derived_data" \
    CODE_SIGN_IDENTITY=- >"$build_log" 2>&1
  build_status=$?
  set -e
  if [[ $build_status -ne 0 ]]; then
    echo "[E2E 错误] 构建 VPlayerMacOSE2E 失败（退出码 ${build_status}），日志末尾：" >&2
    tail -n 60 "$build_log" >&2
    exit "$build_status"
  fi
fi

# 7. 执行测试
products_dir="$derived_data/Build/Products/Debug"
test_bundle="$products_dir/VPlayerMacOSE2ETests.xctest"
test_status=0

if [[ "$mode" == "headless" ]]; then
  [[ -d "$test_bundle" || "${VPLAYER_E2E_SELF_TEST:-0}" == "1" ]] || {
    echo "[E2E 错误] 未找到测试包：$test_bundle" >&2
    exit 1
  }
  xctest_args=()
  if [[ ${#only_testing[@]} -gt 0 ]]; then
    normalized_selectors=()
    for sel in "${only_testing[@]}"; do
      if [[ "$sel" == VPlayerMacOSE2ETests/* ]]; then
        normalized_selectors+=("${sel#VPlayerMacOSE2ETests/}")
      else
        normalized_selectors+=("$sel")
      fi
    done
    joined="$(IFS=,; echo "${normalized_selectors[*]}")"
    xctest_args=(-XCTest "$joined")
  fi

  if (( no_proxy == 0 && verify_skip == 0 )) && [[ -n "${http_proxy:-}${HTTP_PROXY:-}" ]]; then
    echo "[E2E 提示] 检测到当前 Shell 导出了 http_proxy/HTTP_PROXY；VPFFmpegDemuxer 已显式禁用 FFmpeg http_proxy 直连源站，如需一并清理测试进程代理环境变量可附加 --no-proxy。" >&2
  fi

  env_cmd=(
    env
    -u VPLAYER_E2E_CONFIG
    -u VPLAYER_E2E_PLAYLIST
    -u VPLAYER_E2E_FORCE_SKIP
  )
  if (( no_proxy != 0 )); then
    env_cmd+=(
      -u http_proxy
      -u https_proxy
      -u HTTP_PROXY
      -u HTTPS_PROXY
      -u all_proxy
      -u ALL_PROXY
    )
  fi
  env_cmd+=(
    "DYLD_FRAMEWORK_PATH=$products_dir"
    "VPLAYER_E2E_REPORT_PATH=$jsonl_path"
  )
  if (( verify_skip != 0 )); then
    env_cmd+=("VPLAYER_E2E_FORCE_SKIP=1")
  elif [[ -n "$resolved_config" ]]; then
    env_cmd+=("VPLAYER_E2E_CONFIG=$resolved_config")
  elif [[ -n "$resolved_playlist" ]]; then
    env_cmd+=("VPLAYER_E2E_PLAYLIST=$resolved_playlist")
  fi

  echo "[E2E] 正在以无头模式执行 VPlayerMacOSE2ETests..."
  set +e
  if [[ "${VPLAYER_E2E_SELF_TEST:-0}" == "1" && "$xctest_bin" != "xcrun" ]]; then
    "${env_cmd[@]}" "$xctest_bin" ${xctest_args[@]+"${xctest_args[@]}"} "$test_bundle" >"$test_log" 2>&1
  else
    "${env_cmd[@]}" "$xctest_bin" xctest ${xctest_args[@]+"${xctest_args[@]}"} "$test_bundle" >"$test_log" 2>&1
  fi
  test_status=$?
  set -e
else
  xctestrun_src="$(find "$derived_data/Build/Products" -maxdepth 2 -name '*.xctestrun' -type f | head -n 1)"
  [[ -n "$xctestrun_src" ]] || {
    echo "[E2E 错误] 未在 $derived_data/Build/Products 中找到 .xctestrun 文件" >&2
    exit 1
  }
  # __TESTROOT__ 解析为 .xctestrun 所在目录，因此临时副本必须位于 Build/Products 同级目录，并在退出时删除
  xctestrun_copy="$(dirname "$xctestrun_src")/.VPlayerMacOSE2E-${run_id}.xctestrun"
  trap 'rm -f "${xctestrun_copy:-}"' EXIT
  cp "$xctestrun_src" "$xctestrun_copy"

  inject_env=(
    --env "VPLAYER_E2E_REPORT_PATH=$jsonl_path"
    --env "VPLAYER_E2E_CONFIG="
    --env "VPLAYER_E2E_PLAYLIST="
    --env "VPLAYER_E2E_FORCE_SKIP="
  )
  if (( verify_skip != 0 )); then
    inject_env+=(--env "VPLAYER_E2E_FORCE_SKIP=1")
  elif [[ -n "$resolved_config" ]]; then
    inject_env+=(--env "VPLAYER_E2E_CONFIG=$resolved_config")
  elif [[ -n "$resolved_playlist" ]]; then
    inject_env+=(--env "VPLAYER_E2E_PLAYLIST=$resolved_playlist")
  fi

  python3 "$helper" inject-xctestrun \
    --xctestrun "$xctestrun_copy" \
    --target-name VPlayerMacOSE2ETests \
    "${inject_env[@]}"

  selector_args=()
  for sel in ${only_testing[@]+"${only_testing[@]}"}; do
    if [[ "$sel" == VPlayerMacOSE2ETests/* ]]; then
      selector_args+=("-only-testing:$sel")
    else
      selector_args+=("-only-testing:VPlayerMacOSE2ETests/$sel")
    fi
  done

  if (( no_proxy == 0 && verify_skip == 0 )) && [[ -n "${http_proxy:-}${HTTP_PROXY:-}" ]]; then
    echo "[E2E 提示] 检测到当前 Shell 导出了 http_proxy/HTTP_PROXY；VPFFmpegDemuxer 已显式禁用 FFmpeg http_proxy 直连源站，如需一并清理测试进程代理环境变量可附加 --no-proxy。" >&2
  fi

  xcodebuild_run_prefix=()
  if (( no_proxy != 0 )); then
    xcodebuild_run_prefix=(
      env
      -u http_proxy
      -u https_proxy
      -u HTTP_PROXY
      -u HTTPS_PROXY
      -u all_proxy
      -u ALL_PROXY
    )
  fi

  echo "[E2E] 正在通过 xcodebuild 执行 VPlayerMacOSE2ETests..."
  set +e
  ${xcodebuild_run_prefix[@]+"${xcodebuild_run_prefix[@]}"} "$xcodebuild_bin" test-without-building \
    -xctestrun "$xctestrun_copy" \
    -destination 'platform=macOS,arch=arm64' \
    -resultBundlePath "$result_bundle" \
    -parallel-testing-enabled NO \
    ${selector_args[@]+"${selector_args[@]}"} >"$test_log" 2>&1
  test_status=$?
  set -e
  rm -f "$xctestrun_copy"
fi

# 8. 生成中文脱敏报告
render_args=(
  --jsonl "$jsonl_path"
  --log "$test_log"
  --output "$report_md"
  --mode "$mode"
  --exit-status "$test_status"
)
if (( verify_skip != 0 )); then
  render_args+=(--verify-skip)
fi
python3 "$helper" render "${render_args[@]}"

# 9. 强制后置隐私泄漏扫描（若检出任何私人源地址或主机名，立即退出 78 且不回放日志）
if (( verify_skip == 0 )); then
  scan_args=()
  if [[ -n "$resolved_config" ]]; then
    scan_args+=(--config "$resolved_config")
  fi
  if [[ -n "$resolved_playlist" ]]; then
    scan_args+=(--playlist "$resolved_playlist")
  fi
  scan_targets=("$test_log" "$build_log" "$jsonl_path" "$report_md")
  if [[ -e "$result_bundle" ]]; then
    scan_targets+=("$result_bundle")
  fi
  set +e
  python3 "$helper" scan-privacy "${scan_args[@]}" --targets "${scan_targets[@]}" >/dev/null
  privacy_status=$?
  set -e
  if [[ $privacy_status -ne 0 ]]; then
    echo "[E2E 隐私拦截] 检测到日志、报告或结果包中包含未脱敏的私人播放源信息，已中止输出与归档（退出码 78）。" >&2
    exit 78
  fi
fi

# 10. 回放安全日志，并按需归档到 DevelopmentArchive
cat "$test_log"

if (( verify_skip != 0 )); then
  if [[ $test_status -ne 0 ]]; then
    echo "[E2E 错误] --verify-skip 模式下测试未通过（退出码 ${test_status}）" >&2
    exit "$test_status"
  fi
  skipped_count="$(grep -c "Test Case '-\[.*\]' skipped" "$test_log" || true)"
  failed_count="$(grep -c "Test Case '-\[.*\]' failed" "$test_log" || true)"
  if [[ "$failed_count" -ne 0 || "$skipped_count" -eq 0 ]]; then
    echo "[E2E 错误] --verify-skip 预期全量 XCTSkip 且 0 失败，实测 skipped=$skipped_count failed=$failed_count" >&2
    exit 1
  fi
  echo "[E2E SKIP VERIFIED] XCTest 跳过契约验证通过：skipped=$skipped_count, failed=0。"
fi

if (( archive_report != 0 && verify_skip == 0 )); then
  date_stamp="$(date '+%Y-%m-%d')"
  archive_dir="$archive_base/${date_stamp}-真实源E2E验收/$run_id"
  mkdir -p "$archive_dir"
  cp "$report_md" "$archive_dir/e2e-report.md"
  cp "$jsonl_path" "$archive_dir/e2e-metrics.jsonl"
  cp "$test_log" "$archive_dir/xctest.log"
  if [[ -d "$result_bundle" ]]; then
    cp -R "$result_bundle" "$archive_dir/VPlayerE2E.xcresult"
  fi
  echo "[E2E] 脱敏验收报告已归档至：$archive_dir"
fi

echo "[E2E] 报告路径：$report_md"
exit "$test_status"
