# ゲストクライアントをネイティブ UI から使う

Windows で `NiconicoDesktopZig.exe` を起動するとゲスト画面が開きます。`--ui` でも起動できます。検索結果や公開一覧の行を選択すると詳細を表示し、動画を選んで「コメントを開く」を押すと別窓で公開コメントを読めます。ゲスト画面には映像・音声の再生が未対応である理由を表示します。[起動処理](../src/main.zig)

画面は `ui.run(model.Host)` を通してワーカーへ操作を渡します。ゲスト用のアダプターは検索・動画詳細・公開一覧とコメントだけを読みます。URL 入力はナビゲーション履歴に加える前に公開ルートへ変換し、取得先はゲストクライアントで組み立てます。プロキシが HTTPS 接続を拒否した場合は、その検索を終了します。動画コメントに必要なゲスト向け視聴情報はワーカーの一時領域で扱います。[ホスト](../src/guest_host.zig)・[ゲスト用の変換](../src/guest_view.zig)

`zig build guest-ui-smoke` は生成した応答を使い、Windows の実ウィンドウで外部リンクの拒否、検索、詳細、コメント、公式動画 URL からの移動を検証します。検索結果に戻るときはワーカーを一時停止し、一覧が空の読み込み状態を経てから32件を返します。18行目の選択と15行目からの表示が復元されること、同じ選択のまま先頭へスクロールして往復しても表示位置が保たれることを確認します。Linux では同じゲストホストと合成応答で読み込み中と完了後の状態を確認します。`zig build test` でこの試験とキャンセル・結果の寿命の試験を実行できます。[合成応答とホスト試験](../src/guest_host_test.zig)・[Windows の画面試験](../src/guest_ui_smoke.zig)

## 検索・一覧・詳細

| 画面の操作 | ワーカーで呼ぶ API | 結果の使い方 |
| --- | --- | --- |
| キーワードまたは完全一致タグで検索 | `nico.catalog.search(arena, client, .{ .term = term, .mode = .tag, .sort = .views, .page = 1 })`。キーワードは `.keyword` | `catalog.Page.items` を返った順に表示する。ページは1始まり。並び順と昇降順を保持し、`source == .snapshot` なら検索結果の出典を表示する |
| 投稿者の公開一覧を開く | `nico.catalog.list(arena, client, .{ .kind = kind, .id = user_id, .page = page })` | 投稿は `.user_videos`、公開マイリストは `.user_mylists`、シリーズは `.user_series`。マイリストやシリーズの行を開くときは `Listing.kind` に `.mylist` または `.series`、`Listing.id` に `Card.id` を指定し、タイトル・説明・収録動画を表示する |
| 動画の詳細を開く | `nico.details.load(arena, client, video_id)` | `details.Details.description` は表示用テキスト。`publisher` とそのリンク、件数、タグは取得できた項目を表示する。サムネイルを取得する場合は `client.thumbnail(arena, url)` を使う |

成功した空ページ、表示できない行、取得失敗を別々に扱います。`Page.raw_count` はサーバーの行数で、公開条件によって `items.len` がこれより少ない場合があります。`total`、`more`、`pagination_known` をページ操作に使います。`Card.kind == .unavailable` の行は元の位置に残し、動画を開く操作を無効にします。`masked` はサムネイルのマスク表示に反映します。タグの `null` は未取得、空スライスは取得済みで0件です。任意の `catalog.enrichTags(arena, io, client, &page)` はページを更新するため、描画と同時に同じ `Page` を変更しないようにします。[カタログ](../src/nico/catalog.zig)・[公開動画の詳細](../src/nico/details.zig)

ゲストの `Client.hasSession()` は常に `false` です。`SignInRequired` はログインが必要、`AccessDenied` は閲覧拒否、`NotFound` は見つからない状態として表示します。`RateLimited`、`TimedOut`、`NetworkFailure` は条件とページを保持して扱います。一覧全体のタイトル検索には、公開の投稿・マイリストで `catalog.filterCollection(result_arena, temporary, io, client, listing, term, .{})` を使えます。`temporary` には個別に解放できるアロケーターを渡し、`IncompleteCollection` は検索未完了として扱います。[クライアント](../src/nico/client.zig)・[応答とエラーの対応](../src/nico/common.zig)

## 動画を選んでからの呼び出し

1. サービス側で `nico.playback.watch(session_arena, client, video_id, unix_ms)` を一度呼び、`playback.Watch` を保持します。`unix_ms` は現在の Unix 時刻のミリ秒です。戻り値の `id` は正規の動画 ID で、入力が数字だけの場合は `request_id` と異なることがあります。
2. 同じ `watch` で `nico.playback.comments(comment_arena, client, watch)` を呼べます。結果は `[]const playback.Comment` で、位置は `position_ms` です。本文は一覧用に整形済みで、弾幕には `playback.formatComment(arena, comment.body, .overlay)` を使えます。0件、`CommentsUnavailable`、通信失敗を区別し、コメントだけの失敗で再生を止めないようにします。`author == null` は識別不能です。匿名投稿は `Author.video_id` の動画に限定し、NG 用の照合には `Author.eql` を使います。
3. `source = try nico.playback.open(session_arena, client, watch, prefs.quality)` で視聴許可を受け、`opened = try nico.session.prepare(session_arena, client, watch, source, prefs)` で HLS を読みます。`prefs` は `nico.session.Preferences` です。再生から先に始める場合は、この3段階を行う `nico.session.open(session_arena, client, video_id, unix_ms, prefs)` を呼び、コメントには `opened.watch` を再利用します。

`Watch`、`Source`、`Session`、`Reader` はサービス側に置きます。画面、履歴、共有、ログには動画 ID・タイトルなどの表示項目を選んで渡します。視聴許可キー、配信用 Cookie、コメント用キーとパラメーター、署名付き配信 URL は視聴要求の処理内に保ちます。[視聴とコメント](../src/nico/playback.zig)・[プレイリストの選択](../src/nico/session.zig)

## ワーカーとメモリーの寿命

- ホストは並行処理に対応する `std.Io` とスレッドセーフなアロケーターで `std.http.Client` を作り、必要なプロキシを初回通信前に設定します。`nico.Client.init(&http)` はその HTTP クライアントを借用します。すべての要求が終了するまで `http` のアドレス、I/O の実体、プロキシの設定用アリーナを保ちます。[初期化の実例](../src/nico/cli.zig)
- 検索や再生取得はワーカーで実行し、UI スレッドで完了結果を反映します。要求ごとに入力文字列の所有権とアリーナを持たせ、表示中は結果アリーナを保持するか、表示項目を画面所有の領域に複製します。構造体の値コピーだけでは内部の文字列や配列の寿命は延びません。並行するコメントと再生には別々の出力アリーナを使い、どちらも完了するまで共有の `Watch` を保持します。
- 検索画面と再生対象にはそれぞれ世代番号を持たせます。条件変更・戻る・動画や画質の切替・閉じる操作で世代を進め、完了通知の世代と対象 ID または検索条件を照合します。古い成功・失敗や `Canceled` を受け取ったら、その結果を解放します。`Future.cancel(io)` はワーカーの終了を待つため、ホストは UI スレッドの外でキャンセルを処理します。通信層もタイムアウト・キャンセル時に内部作業の終了を待ちます。入力、アリーナ、通知先はワーカーの終了と未処理通知の回収後に解放します。[通信処理](../src/nico/http.zig)

## コンテナへ渡す圧縮区間

`nico.decoder_input.Reader.init(client, opened, .primary)` をサービス側で作り、`.alternate_audio` は戻り値があれば別のリーダーで読みます。主トラックに音声が含まれることがあります。各リーダーの `next`、`seek`、`refresh` は直列化します。`session.prepare` は引数の `Watch` と `Source` を借用するため、それらの領域とセッションアリーナを最後のリーダー終了まで保持します。[リーダー](../src/nico/decoder_input.zig)・[イベントの型](../src/nico/encoded.zig)

- `reader.next(segment_arena, max_resource_bytes)` が返す `.segment` はコンテナへの入力です。`reset_decoder` が真なら旧状態を破棄し、`init_bytes` があれば先に、次に `bytes` を渡します。上限は各リソースに適用され、取得失敗時は同じ区間を再試行できます。非同期処理には区間アリーナを引き渡すかバイト列を複製します。区間の時刻はナノ秒で、各サンプルの表示時刻はコンテナ側で求めます。
- `.gap` は欠落した区間の長さだけ進めます。シークは両リーダーに同じ `seek(position_ns)` を渡し、次の `.seek` で旧出力を捨て、指定時刻より前の出力を表示しません。`.end` でそのトラックの残りの出力を処理します。
- ライブで `.waiting` が来たら目標区間長を目安に、別の新しいアリーナで `reader.refresh(new_arena)` を呼びます。`true` は追加区間が0件でも一覧の置き換えを表します。新しいアリーナを保持し、参照が尽きた前回更新分を解放します。`false` またはエラーなら旧一覧とカーソルは有効で、新しいアリーナは解放できます。`PlaylistChanged`、`MediaWindowExpired` ではセッションを開き直します。[ライブ更新の実装](../src/nico/session.zig)・[入力の結合試験](../src/nico/decoder_input_test.zig)

Cloud からの初回実通信ではプロキシが `CONNECT` に HTTP 403 を返し、ニコニコのサーバーからの応答は得られていません。ここでの画面とゲスト API の検証には合成応答を使います。上記の圧縮区間の受け渡しはデコーダーを接続する際の契約です。[実通信の観測記録](guest-smoke.md)・[機能照合表](parity.md)
