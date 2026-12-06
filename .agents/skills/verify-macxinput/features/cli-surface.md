# CLI Surface (`macxinput`)

## Sub-features

- **ヘルプ・引数ルーティング**: `--help` / `-h` / `help` / 引数なし（終了コード `0`）、未知コマンド（`stderr` にエラー出力 + 終了コード `2`）
- **デフォルトキーマップ出力 (`dump-default-config`)**: 整形済み JSON を標準出力へ出力（`triggerThreshold`, `leftStickAsDpad`, `stickDeadzone`, `bindings` の必須キーを含む）
- **デバイス一覧 (`list`)**: IOKit を通じて接続中の XUSB デバイス（`0xFF/0x5D/0x01`）と排他占有状態を表示。未接続時は `"No X-Input (XUSB FF/5D/01) controllers detected."` を出力して終了コード `0`
- **セッション系コマンド (`monitor`, `keyboard`, `bridge`)**: 未接続時に `noDeviceFound` エラーを `stderr` へ出力して終了コード `1` で即時終了

## How to get to it (user POV)

ターミナルから `macxinput list` でコントローラを確認し、`macxinput monitor` で入力・遅延を監視、`macxinput keyboard [--config path.json]` または `macxinput bridge [--slot 0-3]` で実変換セッションを開始する。設定の雛形は `macxinput dump-default-config > ~/.config/macxinput/keymap.json` で生成する。

## Driving it with `.build/debug/macxinput`

`verify-smoke.sh` の `[2/4]` で自動駆動（単体実行する場合の例）:

```bash
.build/debug/macxinput --help
.build/debug/macxinput list
.build/debug/macxinput dump-default-config | python3 -m json.tool >/dev/null
```

計測可能な合格条件:
- `--help`: 終了コード `0`、`macxinput list` と `macxinput bridge` を出力に含む。
- `dump-default-config`: 終了コード `0`、妥当な JSON で `triggerThreshold > 0`、`leftStickAsDpad`（bool）、`stickDeadzone > 0`、主要 14 ボタンの `bindings` を含む。
- `list`: 終了コード `0`（クラッシュせず IOKit 探索を完了）。
- `__invalid_subcommand__`: 終了コード `2`。
- 未接続時 `monitor`: 終了コード `1`。

## Gotchas

- **`verified-unreachable`（実機接続時の `monitor` / `keyboard` / `bridge` ライブセッション）**: 物理 XUSB コントローラ未接続時は `list` が 0 台を返し、`monitor`/`keyboard`/`bridge` は意図通り終了コード `1` で終了する。実機がある場合は `macxinput list` で `[available]` を確認後、`macxinput monitor` を数秒起動し `Ctrl+C` で正常終了することを手動確認する。
- **`verified-unreachable`（`keyboard` モードの `CGEvent` 送出）**: `AXIsProcessTrusted()`（システム設定 > プライバシーとセキュリティ > アクセシビリティ）が未許可のターミナルでは警告が出てキー送出されない。手動確認時はターミナルにアクセシビリティ権限を付与したうえでテキストエディタ上でキー入力を確認する。
