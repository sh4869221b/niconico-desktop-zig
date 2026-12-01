# Windows UI

Windows 10/11 x64 用のブラウザー画面と再利用型の別ウィンドウプレーヤーです。ビルドには Zig 0.17.1 を使います。表示・入力は Win32、トラックバーは Common Controls、文字と復号済みの映像の表示は GDI を使います。

## アプリからの起動

Windows の起動処理で `try ui.run(host)` を呼びます。`ui` のルートは `src/ui/root.zig` です。モジュールに `user32`、`gdi32`、`comctl32`、`imm32` をリンクしてください。メインウィンドウを閉じると `run` が戻ります。

- `model.Host.dispatch` はキーワード・タグ検索、動画 ID、公式 URL、一覧のページや並べ替え、登録、履歴、ログイン、プレーヤー操作をアプリのコントローラーへ渡します。文字列はコールバック内でコピーし、通信やデコードはワーカーに渡します。URL の許可先判定はサービス側の責務です。ページ番号は 1 始まりです。
- `Host.poll` は新しい `model.Snapshot` を UI スレッドへ返します。返したスライスは、途中で `dispatch` が呼ばれても、次の `poll` までは有効かつ読み取り専用とします。ページ結果と開いた動画には各リクエストの `ticket` を付けます。カタログ・動画のメタデータを変更するたびに `revision` を、新しいフレームを渡すたびに `frame_revision` を更新します。
- 結果・登録・履歴・シリーズ・関連タグ・投稿者リンクは `Page.items` の `Card.target` に設定します。ゲストの一覧で `kind == .unavailable` の行は同じ位置に残し、`target = null` を渡します。取得した `masked` フラグを `Card.masked` に渡すとサムネイル欄に「非表示」と表示します。動画詳細では `Page.summary` と正規の `Page.video_id` を設定します。保存と認証、設定や NG のディスク永続化はコントローラーが扱います。起動時の設定は `Host.initial_preferences` に渡します。
- `Player.position_ms` はメディアの確定再生時刻です。プレーヤーはこの時刻の弾幕を描きます。時刻・状態・音量は操作を受けたコントローラーが更新します。音声出力もコントローラー側に接続します。フレームを `null` にすると準備状態や再生エラーの `status` を表示します。
- エラー画面の「再試行」は同じ動画を新しいチケットで開きます。`open_player.resume_from` がある場合は、そこにある確定再生位置と一時停止状態を復元します。`poll`、`dispatch`、`on_presented` は UI スレッドで順に呼ばれ、コールバック中に届いたウィンドウ操作はそのコールバックが戻ってからホストに届きます。
- `pixels.Buffer.convert` は `playback_contract.VideoFrame` の独立した各平面とストライドを検査し、8 bit YUV 4:2:0 を表示用 BGRA に変換します。入力の色特性に合わせて BT.601 / BT.709 と limited / full を指定します。出力はバッファーが所有するため、表示中に再利用するときはスナップショットの寿命に合わせてダブルバッファー等を使います。
- コメントの `position_ms` は先頭からのミリ秒です。`Author.video` を空にしたアカウント ID は動画をまたいで一致します。匿名 ID には動画 ID を設定します。NG リストを更新したら `Player.blocked` と `revision` を更新すると一覧と弾幕が同時に変わります。

デコーダースレッドからの有界キュー、最初の描画通知、WASAPI の PCM 出力と左右の音の検証手順は[映像・音声出力](OUTPUT.md)にあります。

## 操作

検索欄の Enter でキーワード検索、タグ検索ボタンで完全一致タグ検索を依頼します。タイトルをダブルクリックまたは選択して Enter で詳細を開き、動画のサムネイルまたは「再生」でプレーヤーを開きます。Alt+← / → で戻る・進む、F5 で再取得、Ctrl+L で入力欄、F6 で入力欄と結果一覧の間を移動できます。

映像クリックまたは Space で再生・一時停止、M でミュート、F11 と Esc で全画面を切り替えます。シークバーの ← / → は 5 秒、Page Up / Down は 30 秒、Home / End は両端に移動します。キーを連続して押すと入力した回数だけ移動します。

コメント一覧をホイール・縦スクロールバー・キーで手動スクロールすると追従が停止します。タイトルや再生状況が変わっても、選択したコメントと先頭の表示行を維持します。行をダブルクリックまたは選択して Enter でその時刻へ移動します。右クリックで NG、NG 管理で選択して Enter で解除できます。

## 再現

リポジトリのルートで実行します。最初の 2 行は Linux 上でも実行できます。最後の実行は Windows x64 上で行います。スモークテストは検証用データを渡した同じ起動口を動かし、実際のウィンドウの画素、入力、プレーヤーの再利用を確認します。

```powershell
zig test src/ui/root.zig -O ReleaseSafe
zig test -O ReleaseSafe --dep playback_contract '-Mroot=src/ui/pixels_test.zig' '-Mplayback_contract=src/integration/media.zig'
zig test -O ReleaseSafe src/ui/window_regression_test.zig -luser32 -lgdi32 -lcomctl32 -limm32
zig build-exe -target x86_64-windows-gnu -O ReleaseSafe -luser32 -lgdi32 -lcomctl32 -limm32 --dep playback_contract '-Mroot=src/ui/smoke.zig' '-Mplayback_contract=src/integration/media.zig' '-femit-bin=ui-smoke.exe'
.\ui-smoke.exe
```

`window_regression_test.zig` は Windows 上で実際の検索結果リストとプレーヤーを開きます。履歴の選択行とスクロール位置、ホストのコールバック中に届く操作、別々に届く連続キー入力、手動閲覧中のコメント一覧の更新、NG 管理、シーク失敗後の表示を検証します。描画がきっかけでプレーヤーを閉じた場合は、ブラウザーのタイマー間隔も確認します。
