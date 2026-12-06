# MacXInput Feature Map

MacXInput の主要ユーザー機能（上位 4 機能）と、検証区分・外部境界（`verified-unreachable`）の一覧。

| 機能 | 区分 | ドキュメント | 主な検証ハーネス |
| :--- | :--- | :--- | :--- |
| XUSB パース・キーマップ変換・共有メモリブリッジ | 軽量スモーク | [xusb-core-and-shm.md](xusb-core-and-shm.md) | `swift test --disable-sandbox` |
| CLI ツール（`macxinput`） | 軽量スモーク | [cli-surface.md](cli-surface.md) | `.build/debug/macxinput` |
| CrossOver / Wine XInput DLL & ボトル導入 | 軽量スモーク | [wine-xinput-bridge.md](wine-xinput-bridge.md) | `build-wine-dll.sh` + `objdump` + 隔離ボトル `install-wine-dll.sh` |
| メニューバーアプリバンドル（`MacXInput.app`） | フル検証 | [menubar-app-bundle.md](menubar-app-bundle.md) | `build-app.sh` + `plutil` + `codesign --verify` |

## 検証区分の運用

- **軽量スモーク**（毎回 `verify` で実行）: `.agents/skills/verify-macxinput/scripts/verify-smoke.sh`
- **フル検証**（明示時・リリース前のみ）: `.agents/skills/verify-macxinput/scripts/verify-full.sh`
- **`verified-unreachable`**（各機能の `Gotchas` に手動確認手順を記録）: 実機 USB X-Input コントローラ、macOS アクセシビリティ権限による `CGEvent` 送出、Aqua GUI セッションでのメニューバー操作、CrossOver/Wine 実ランタイムでのゲーム読み込み。
