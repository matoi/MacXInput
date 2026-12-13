# CrossOver / Wine XInput Bridge DLL & Installer

## Sub-features

- **PE64 DLL クロスコンパイル (`Scripts/build-wine-dll.sh`)**: `WindowsBridge/xinput_bridge.c` + `WindowsBridge/xinput1_4.def` を MinGW-w64 でコンパイルし、`.build/wine-dll/` に `xinput1_4.dll`, `xinput1_3.dll`, `xinput9_1_0.dll` を生成
- **PE エクスポートテーブル整合性**: 9 つの XInput API（`XInputEnable`, `XInputGetState`, `XInputSetState`, `XInputGetCapabilities`, `XInputGetDSoundAudioDeviceGuids`, `XInputGetBatteryInformation`, `XInputGetKeystroke`, `XInputGetAudioDeviceIds`, および Ordinal 100 の `XInputGetStateEx`）が欠落なくエクスポートされること
- **ボトル管理スクリプト (`Scripts/install-wine-dll.sh`)**:
  - `list --bottles-dir <dir>`: `drive_c/windows/system32` を持つボトルを列挙
  - `install (<bottle> | --all) --bottles-dir <dir>`: 既存 DLL は `.macxinput.bak` へ退避、元々無かった DLL は `.macxinput.absent` マーカーを作成し、3 DLL を配置。`user.reg` の `[Software\\Wine\\DllOverrides]` に 3 エントリを `"native,builtin"` で追加（既存エントリ例 `"d3d11"` を保持）。`--all` 指定時はディレクトリ内の全ボトルへ一括導入（0 件またはディレクトリ不在時は exit `1`）
  - `uninstall (<bottle> | --all) --bottles-dir <dir>`: `.macxinput.bak` から元 DLL を復元、`.macxinput.absent` の DLL とマーカーを削除、`user.reg` から xinput エントリのみ除去（他エントリを保持）。`--all` 指定時は導入済みボトルのみ安全に解除し未導入ボトルは変更しない（導入済み 0 件なら exit `0`）
  - `status [<bottle>] --bottles-dir <dir>`: 導入済みボトルの DLL ハッシュ・フォールバック・`user.reg` を検査（正常 exit `0` / 異常 exit `1` / 引数不正 exit `2`）

## How to get to it (user POV)

ユーザーは `./Scripts/build-wine-dll.sh` で DLL をビルドし、`./Scripts/install-wine-dll.sh list` で CrossOver ボトルを確認、`./Scripts/install-wine-dll.sh install <BottleName>` で導入する。戻す際は `./Scripts/install-wine-dll.sh uninstall <BottleName>` を実行する。

## Driving it with `build-wine-dll.sh` + `objdump` + `Tests/`

`verify-smoke.sh` の `[3/5]`〜`[5/5]` で自動駆動される。単体テストはそれぞれ独立した機械的ゲートとして直接実行できる:
- `cc -std=c11 -Wall -Wextra -Werror -I. Tests/WindowsBridgeTests/test_xinput_bridge.c -o /tmp/test_xinput_bridge && /tmp/test_xinput_bridge && rm -f /tmp/test_xinput_bridge`
- `/bin/bash Tests/ScriptTests/test_install_wine_dll.sh`

計測可能な合格条件:
- `./Scripts/build-wine-dll.sh`: 終了コード `0`、3 つの `.dll` ファイルが生成され、バイト同一であること。
- `x86_64-w64-mingw32-objdump -p .build/wine-dll/xinput1_4.dll`: 9 シンボルすべてが存在し、`XInputGetStateEx` が Ordinal `100` であること。
- `Tests/WindowsBridgeTests/test_xinput_bridge.c` および `Tests/ScriptTests/test_install_wine_dll.sh`: 終了コード `0`（全アサーション合格、実ボトルへの書き込みゼロ）。

## Gotchas

- **前提ツール**: `x86_64-w64-mingw32-gcc` と `x86_64-w64-mingw32-objdump` が必要（未導入時は `brew install mingw-w64`）。
- **実ボトルへの誤操作防止**: 自動検証では必ず `--bottles-dir` に `/tmp` の一時ディレクトリを渡し、実 CrossOver ボトル（`~/Library/Application Support/CrossOver/Bottles` 等）へ絶対に書き込まない。
- **`verified-unreachable`（CrossOver / Wine 実行時読み込み）**: Windows 64-bit ゲームが `Z:\tmp\macxinput.shm` を `xinput1_4.dll` 経由で読み取る実動作は CrossOver ランタイムと Windows 実行ファイルが必須のため自動駆動できない。手動確認時は `MacXInput.app` で CrossOver XInput モードを有効化し、ボトル内の対応ゲームまたは XInput テスターでボタン・アナログ軸の反応を確認する。
