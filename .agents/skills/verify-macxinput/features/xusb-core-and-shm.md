# XUSB Core Parser, KeyMap & SharedMemoryBridge

## Sub-features

- **XUSB 20 バイト入力レポート解析 (`XUSBParser`)**
  - 同値分割: 正常な 20 バイト入力レポート（ニュートラル / 全ボタン・トリガ・スティック複合）、20 バイト超の末尾パディング付きレポート
  - 異常系・境界値: 0 バイト / 19 バイト（長さ不足）、非入力レポート（LED ステータス `0x01/0x03`）、不正長バイト（`0x00/0x13`）、トリガ `0`/`1`/`255`、スティック `Int16.min` (`-32768`) / `Int16.max` (`32767`)
- **キーボードプロファイル・デジタル変換 (`KeyboardProfile` / `DigitalState`)**
  - 同値分割: `fightingDefault` のコンパイル、16 進生キーコード（`0x24`）および文字名（`W`）の解決、レガシー JSON（スティック項目欠落時）のデフォルト補完
  - 異常系・境界値: 未定義コントロール名・未定義キー名の拒否、トリガ閾値境界（`31` 未発火 / `32` 発火）、左スティック→D-pad デッドゾーン境界（`±16383` 未発火 / `±16384`・`Int16.min` 発火 / `leftStickAsDpad=false` 無効化）
- **4 プレイヤー Seqlock 共有メモリ (`SharedMemoryBridge`)**
  - 同値分割: 独立スロット `0`〜`3` の書き込み・読み出し・`packetNumber` インクリメント・切断時のニュートラルリセット
  - 異常系・境界値: 範囲外スロット（`-1`, `4`）の安全な無視

## How to get to it (user POV)

ユーザーは `macxinput` CLI または `MacXInput.app` を通じて USB X-Input コントローラの入力をキーボードイベントまたは `/tmp/macxinput.shm`（CrossOver 共有メモリ）へ低遅延変換する。`~/.config/macxinput/keymap.json` でキー割り当て・トリガ閾値・左スティックデッドゾーンを調整する。

## Driving it with Swift Testing

```bash
CLANG_MODULE_CACHE_PATH=/tmp/macxinput-clang-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/tmp/macxinput-swift-cache \
swift test --disable-sandbox
```

計測可能な合格条件:
- 終了コード `0`
- 3 スイート（`XUSBParser Equivalence & Boundary Tests`, `KeyboardProfile & DigitalState Tests`, `SharedMemoryBridge Seqlock & Boundary Tests`）の全テスト（13 件以上）が `passed` となること。
- 共有メモリテストは `/tmp/macxinput-test-<uuid>.shm` を使い、テスト終了時に `unlink` されること（本番 `/tmp/macxinput.shm` に影響しない）。

## Gotchas

- **サンドボックス環境での SwiftPM キャッシュ**: 既定の `/var/folders/.../C/clang/ModuleCache` へ書き込めないサンドボックスでは `CLANG_MODULE_CACHE_PATH` と `SWIFTPM_MODULECACHE_OVERRIDE` を `/tmp/...` に向け、`--disable-sandbox` を付与する必要がある。
- **Swift 6.4 CommandLineTools での `TestingMacros` プラグイン**: 差分テストビルド時に `plugin for module 'TestingMacros' not found` が発生する場合がある。`verify-smoke.sh` では `$(xcode-select -p)/usr/lib/swift/host/plugins/testing` が存在する場合に `-Xswiftc -plugin-path` を自動付与して回避している。
- **`verified-unreachable`（実機 USB トランスポート）**: `XUSBTransport` / `XUSBReader` の実 DMA Interrupt IN 受信・Player 1 LED 初期化・ホットプラグ着脱は物理 USB X-Input デバイス（`0xFF/0x5D/0x01`）が必須のため自動駆動できない。手動確認時は実機を接続し `.build/debug/macxinput monitor` でボタン押下・遅延表示を確認する。
