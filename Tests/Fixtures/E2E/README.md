# VPlayer 真实播放源端到端（E2E）验收测试指南

本目录提供端到端验收测试的配置模板。所有真实播放源配置与本地播放列表文件**严禁提交到 Git**，必须保存在被 `.gitignore` 忽略的本地路径中（例如 `.local/`）。

## 1. 快速开始（配置本地播放源）

支持以下两种本机配置方式（按优先级依次发现）：

### 方式 A：使用本地 JSON 配置文件（推荐）

复制模板到仓库根目录下被 Git 忽略的 `.local/e2e-config.json`：

```bash
mkdir -p .local
cp Tests/Fixtures/E2E/e2e-config.example.json .local/e2e-config.json
```

将 `.local/e2e-config.json` 中的 `playlistURL` 替换为您本机的真实 HTTP/HTTPS M3U 播放列表地址（或者将 `playlistURL` 设为 `null`，通过 `playlistFile` 指向本地 `.m3u`/`.m3u8` 文件路径）。

- 若 `epgURL` 保持 `null` 且 `usePlaylistHeaderEPG` 为 `true`，测试框架会自动从真实 M3U 首行 `#EXTM3U` 中提取 `x-tvg-url` 或 `url-tvg` 作为 EPG 地址；若播放列表未携带内嵌 EPG，则 EPG 套件会自动 `XCTSkip`。
- 也可通过环境变量 `VPLAYER_E2E_CONFIG=/绝对路径/e2e-config.json` 指定仓库外的非 iCloud 配置文件。

### 方式 B：直接放入本地 M3U 文件

若无需自定义超时或抽样参数，可直接将任意 `.m3u` 或 `.m3u8` 播放列表放入 `.local/` 目录（例如 `.local/playlist.m3u`，或通过环境变量 `VPLAYER_E2E_PLAYLIST` / 参数 `--playlist` 指定本地文件路径）。

## 2. 运行方式

```bash
# 默认无头模式（支持锁屏与终端直接运行，执行真实解码、Metal YADIF 与音频渲染）
./Scripts/run-e2e-acceptance.sh

# 若当前终端导出了 http_proxy/https_proxy 环境变量，可清除代理以直连验证 HTTPS HLS 流
./Scripts/run-e2e-acceptance.sh --no-proxy

# 指定本地配置文件路径
./Scripts/run-e2e-acceptance.sh --config /path/to/e2e-config.json

# 生成 .xcresult 结果包并归档脱敏中文报告到 DevelopmentArchive
./Scripts/run-e2e-acceptance.sh --mode xcodebuild --archive

# 仅运行指定套件
./Scripts/run-e2e-acceptance.sh --only-testing E2E04_LiveStreamPlaybackMatrixTests

# 验证缺失配置时的 XCTSkip 行为（即使本机已配置 .local/e2e-config.json 也可安全运行）
./Scripts/run-e2e-acceptance.sh --verify-skip
```

## 3. 缺省跳过语义

当本机既不存在 `.local/e2e-config.json`（及 `.local/*.m3u` / `.local/*.m3u8`）也未指定 `VPLAYER_E2E_CONFIG` / `VPLAYER_E2E_PLAYLIST`，或显式设置 `VPLAYER_E2E_FORCE_SKIP=1` 时：

- `./Scripts/run-e2e-acceptance.sh` 输出清晰的中文跳过说明并以退出码 `0` 结束；
- `VPlayerMacOSE2ETests` 中的全部 XCTest 用例均调用 `XCTSkip` 跳过，失败数为 `0`。

## 4. 隐私与路径安全守卫

1. **禁止入库**：`.gitignore` 已显式忽略 `/.local/`、`/.vplayer-e2e.local.json`、`*.local.m3u`、`*.local.m3u8`；运行脚本在执行前会通过 `git check-ignore` 二次确认仓库内的配置文件已被忽略。
2. **禁止写入 iCloud 目录**：脚本会拒绝将构建目录、临时输出目录或归档目录指向 iCloud 同步路径（如 `~/Library/Mobile Documents` 或开启同步的“桌面”“文稿”）。
3. **全程脱敏与后置扫描**：脚本禁止 `set -x` 且不在命令行中传递明文播放源 URL；所有日志与验收报告均仅记录匿名分类标签与统计指标。执行结束后会自动运行隐私泄漏扫描，若在日志、报告或 `.xcresult` 中检出私人地址或主机名，立即以退出码 `78` 中止且不回放日志。
4. **零污染本机资料库**：全部 E2E 用例均使用内存容器或系统临时目录内的独立 SQLite、独立 `UserDefaults` 与独立台标缓存目录，测试结束后自动清理，不触碰生产应用数据。
