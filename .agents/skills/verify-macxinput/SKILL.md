---
name: verify-macxinput
description: >-
  MacXInput の実物検証（Core/SharedMemory 単体テスト、CLI 実物駆動、Windows XInput DLL ビルド・エクスポート検査、隔離 CrossOver ボトル導入/解除 E2E、およびリリース用 App バンドル検証）を実行し証拠を保存する。
  Use before declaring any MacXInput change done.
---

# Verify MacXInput

MacXInput のローカル実物検証スキル。機能ごとの詳細・境界値・外部境界（`verified-unreachable`）は [features/README.md](features/README.md) を参照。

## Launch

依存パッケージなし（Apple 標準フレームワークのみ）。初回・差分ビルドとテスト用バイナリの準備は次の 1 コマンドで完了する。

```bash
CLANG_MODULE_CACHE_PATH=/tmp/macxinput-clang-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/tmp/macxinput-swift-cache \
swift build --disable-sandbox --product macxinput
```

準備完了条件:
- `.build/debug/macxinput` が存在し実行可能であること。
- Windows DLL 検証を行う場合は `x86_64-w64-mingw32-gcc` が PATH 上に存在すること（`brew install mingw-w64`）。

## Doctor

変更や検証の前に、ツールチェーン・リポジトリ構成・既存成果物の健全性を読み取り専用で確認する。

```bash
.agents/skills/verify-macxinput/scripts/doctor.sh
```

確認内容（すべて読み取り専用、終了コード `0` で正常）:
- `swift` と `python3` の存在とバージョン
- `Package.swift`, `Scripts/build-wine-dll.sh`, `Scripts/install-wine-dll.sh`, `Scripts/build-app.sh` の存在
- `x86_64-w64-mingw32-gcc` / `x86_64-w64-mingw32-objdump` の有無（DLL 検証に必要）
- 既存の `.build/debug/macxinput` と `.build/wine-dll/xinput1_4.dll` の状態

## Drive

### 1. 軽量スモーク（毎回 `verify` で実行・所要 ~5〜10 秒）

```bash
.agents/skills/verify-macxinput/scripts/verify-smoke.sh
```

以下を順に実行し、1 つでも失敗すれば非ゼロ終了する:
1. `swift test --disable-sandbox`（`Tests/MacXInputCoreTests/` の全テスト）
2. `.build/debug/macxinput` の実物駆動（`--help`, `dump-default-config` の JSON スキーマ検証, `list`, 未知サブコマンドの終了コード `2`, 未接続時 `monitor` の終了コード `1`）
3. `./Scripts/build-wine-dll.sh` のビルドおよび `x86_64-w64-mingw32-objdump -p` による 9 シンボル（Ordinal 100 `XInputGetStateEx` 含む）と 3 DLL 出力の検証
4. `Tests/WindowsBridgeTests/test_xinput_bridge.c` のホスト C コンパイル（`-std=c11 -Wall -Wextra -Werror`）と実行（ABI レイアウト・スロットルーティング・ハートビート境界値）
5. `/bin/bash Tests/ScriptTests/test_install_wine_dll.sh` の実行（`/tmp` 隔離ボトルに対する `list`/`install`/`status`/`uninstall` および `--all` 一括・非破壊 E2E）

### 2. フル検証（明示時・リリース前のみ）

```bash
.agents/skills/verify-macxinput/scripts/verify-full.sh
```

軽量スモークに加えて `./Scripts/build-app.sh` で `.build/MacXInput.app` をビルドし、`Info.plist`（`CFBundleIdentifier`, `LSUIElement=true`, `LSMinimumSystemVersion=14.0`）と `codesign --verify --verbose=2` を検証する。

## Evidence

各スクリプトは実行ごとに `.build/verify-evidence/<YYYYMMDD-HHMMSS>-<mode>/` を作成し、以下を保存する（`.build/` は `.gitignore` 済みのため Git を汚さない）:
- `summary.txt`: 各チェック項目の合否・終了コード・実行時刻
- `swift-test.log`: `swift test` の全出力
- `cli.log` / `default-config.json`: CLI 各サブコマンドの出力とダンプ JSON
- `wine-dll.log` / `dll-exports.txt`: DLL ビルドログと PE エクスポート表
- `windows-bridge-tests.log`: `Tests/WindowsBridgeTests/test_xinput_bridge.c` の実行ログ
- `install-wine-dll-tests.log`: `Tests/ScriptTests/test_install_wine_dll.sh` の実行ログ
- `app-bundle.log`（フル検証時のみ）: `build-app.sh`, `Info.plist` 検査, `codesign --verify` ログ

完了報告には `summary.txt` のパス・実行コマンド・抜粋・終了コードを必ず添付する。

## Cleanup

検証で作成した一時ディレクトリ（`/tmp/macxinput-verify-*`）と一時テスト用共有メモリ（`/tmp/macxinput-test-*.shm`）だけを削除する。**`.build/verify-evidence/` 配下の証拠ファイルは絶対に削除しない。**

```bash
.agents/skills/verify-macxinput/scripts/cleanup.sh
```

## Helpers

| スクリプト | 用途 |
| :--- | :--- |
| `.agents/skills/verify-macxinput/scripts/doctor.sh` | 環境・ツールチェーン・構成の読み取り専用チェック |
| `.agents/skills/verify-macxinput/scripts/verify-smoke.sh` | 軽量スモーク検証（毎回 `verify` で実行） |
| `.agents/skills/verify-macxinput/scripts/verify-full.sh` | フル検証（軽量スモーク + `MacXInput.app` バンドル・署名検証） |
| `.agents/skills/verify-macxinput/scripts/cleanup.sh` | 検証用一時ファイルのみの削除（証拠は保持） |
