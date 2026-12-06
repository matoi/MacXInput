# Menu Bar App Bundle (`MacXInput.app`)

## Sub-features

- **リリースビルド & バンドル組み立て (`Scripts/build-app.sh`)**: `MacXInputApp` を `-c release` でビルドし、`.build/MacXInput.app/Contents/MacOS/MacXInputApp` および `Contents/Info.plist` を生成
- **`Info.plist` 整合性**: `CFBundleIdentifier == com.matoi.macxinput`, `CFBundleExecutable == MacXInputApp`, `LSUIElement == true`（Dock 非表示のメニューバー常駐アプリ）, `LSMinimumSystemVersion == 14.0`
- **アドホックコード署名**: `codesign --force --deep --sign -` 後の `codesign --verify --verbose=2` が通ること

## How to get to it (user POV)

ユーザーは `./Scripts/build-app.sh` で `.build/MacXInput.app` をビルドし、`open .build/MacXInput.app` で起動する。メニューバーアイコンから出力モード（Keyboard / CrossOver XInput）、全体・個別コントローラ有効化、キーマップ設定ファイルのリロードを操作する。

## Driving it with `verify-full.sh`

フル検証（明示時・リリース前のみ）で実行する:

```bash
.agents/skills/verify-macxinput/scripts/verify-full.sh
```

計測可能な合格条件:
- `./Scripts/build-app.sh`: 終了コード `0`
- `.build/MacXInput.app/Contents/MacOS/MacXInputApp` が実行可能ファイルとして存在
- `plutil -lint .build/MacXInput.app/Contents/Info.plist`: 終了コード `0`
- `Info.plist` の必須 4 キーが仕様値と一致
- `codesign --verify --verbose=2 .build/MacXInput.app`: 終了コード `0`

## Gotchas

- **サンドボックス環境での `Scripts/build-app.sh` 制約**: `Scripts/build-app.sh` 内部の `swift build -c release` は `--disable-sandbox` を付けずに実行するため、ネストされたサンドボックス環境内では SwiftPM の `sandbox-exec: sandbox_apply: Operation not permitted` で失敗する。フル検証は通常の macOS ターミナル（またはサンドボックス外）で実行する。
- **`verified-unreachable`（メニューバー UI・アクセシビリティ連携）**: `NSStatusItem` の表示・クリック・メニュー更新、および `~/.config/macxinput/keymap.json` の自動生成・ライブ再読み込みは macOS Aqua GUI セッションが必須のため自動駆動できない。手動確認時は `open .build/MacXInput.app` で起動し、メニューバーから `Output Mode` 切替・`Reload Keymap`・`Quit` が動作することを確認する。
