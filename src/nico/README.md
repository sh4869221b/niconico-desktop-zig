# ニコニコのゲストクライアント

Zig 0.17.1 の標準ライブラリで HTTPS 通信、公開カタログ、視聴許可、コメントと HLS 配信を扱う。MyGo との比較にはコミット `3b34cc7898cf52312d41f5e693a264b96441db82` を使用した。[比較対象](https://github.com/sh4869221b/niconico-desktop-mygo/tree/3b34cc7898cf52312d41f5e693a264b96441db82)

## コマンド

リポジトリ直下で実行する。以下の `MYLIST_ID` と `VIDEO_ID` には公開マイリストと動画の ID を設定する。検索と一覧は先頭にページ情報、続く各行に項目を JSON で出力する。

```sh
zig build run -- nico --help
zig build run -- nico tag 音楽 --sort views
zig build run -- nico search 演奏 --page 2
zig build run -- nico list mylist "$MYLIST_ID"
zig build run -- nico details "$VIDEO_ID"
zig build run -- nico comments "$VIDEO_ID"
zig build run -- nico stream "$VIDEO_ID" auto
zig build run -- nico stream "$VIDEO_ID" auto --probe-input
```

`stream` はゲスト用の視聴許可を取得してプレイリストを読み、長さと映像・音声の区間数を出力する。末尾に `--probe-input` を付けると、主プレイリストと代替音声のそれぞれから最初の入力イベントを読む。メディア区間の場合は時刻とバイト数を表示し、欠落区間や配信待ち、終端ではその状態を表示する。この診断の対象はコンテナへの入力で、映像や音声は再生しない。`login` は「アプリ内ログインは未対応です。」を表示して終了コード 1 を返す。ニコニコがアプリに認可を引き渡す正式な方式は未確認で、非公開リストや会員限定再生は未対応。

| 機能 | ゲストでの動作 |
| --- | --- |
| 検索 | キーワード・完全一致タグ、9種類の並び順、ページ送り。公開検索の一時障害時は、指定条件に対応するスナップショット検索へ移る。権限拒否・レート制限では終了する |
| 一覧 | 公開の投稿動画、マイリスト、シリーズを取得。非公開やマスクを示す行を識別し、動画 ID と表示位置を維持する。一覧内のタイトル検索には Unicode の単純小文字変換を使う |
| 詳細 | 公開の getthumbinfo XML からタイトル、説明、長さ、投稿日時、件数、タグ、投稿元を読む。削除、アクセス拒否、ID 不一致を識別する。説明内の HTML はテキスト化し、数値参照、XML の定義済み参照、`&nbsp;`、`&copy;`、`&COPY;` を文字に戻す。他の名前付き参照は原文の表記で表示する |
| 映像・音声 | ゲスト向けの視聴応答で提示されたトラックを選択し、サービスが付与した視聴許可で HLS を開く。代替音声、初期化区間、バイト範囲、シーク、ライブ更新、identity の AES-128-CBC に対応する |
| コメント | 対象動画が提示したコメントサーバーへ問い合わせ、再生位置と本文、表示コマンドを返す。CLI に投稿者識別子は出力しない |

カタログと視聴情報の取得はゲストで行う。アクセス権キーは該当する視聴許可の POST、コメント用キーは動画が指定した許可済みコメントサーバーにだけ送信する。配信用 Cookie はアクセス権 API の応答から有効なスコープを確認し、`delivery.domand.nicovideo.jp` への HTTPS 取得時に限って使う。公開アセット用ホストのバイト範囲取得には Cookie を送らない。CLI 出力は許可値・配信 URL を含まない。

## デコーダーへ渡すデータ

`Client` は通信クライアントを借用する。呼び出し側が結果を所有し、各区間を消費した後にそのアリーナを解放できる。

```zig
const nico = @import("nico/root.zig");

var http: std.http.Client = .{ .allocator = gpa, .io = io };
defer http.deinit();
try http.initDefaultProxies(process_arena, environ_map);
const client = nico.Client.init(&http);
const opened = try nico.session.open(session_arena, client, video_id, unix_ms, .{});
var primary = nico.decoder_input.Reader.init(client, opened, .primary).?;
const event = try primary.next(segment_arena, 32 << 20);
```

`event.segment` の場合は初期化区間、次にメディア区間をコンテナへ渡す。上限はそれぞれのリソースに適用される。区間アリーナを解放する前に読み終えるか、非同期キューで使うバイト列をコピーする。`.alternate_audio` を指定して音声用の読み取り位置を独立させる。代替音声がない場合は `Reader.init` が `null` を返す。

シークには各トラックの `seek(position_ns)` を使う。次のイベントに表示開始位置が届き、その後は選んだ区間の先頭から初期化データとメディアを取得する。ライブで `.waiting` を受けたら目標区間長に合わせて `refresh(new_snapshot_arena)` を呼ぶ。更新成功時は新しい一覧を読み取る間そのアリーナを保持する。通信に失敗しても以前の読み取り位置から再試行できる。同じ区間番号で URI やバイト範囲が変わると `PlaylistChanged`、未取得の区間が一覧から消えて時刻をつなげられないと `MediaWindowExpired` を返す。この場合はセッションを開き直して新しい時刻を使う。[イベントと時刻の契約](../../docs/integration.md)

## 再現とデータ出典

```sh
zig fmt --check src/nico
zig test src/nico/root.zig
zig test src/nico/cli.zig -O ReleaseSafe
zig run src/nico/cli.zig -- --help
zig run src/nico/bench.zig -O ReleaseFast
```

結合試験は本番と同じゲスト用 `Client` にテスト用の通信先を接続する。公開検索、一覧、XML 詳細、視聴許可、HLS、初期化データとメディア区間、コメントを読み、送信先ごとのヘッダーと CLI の公開項目を確認する。動画情報、コメント、許可文字列、メディア区間はすべてこのモジュール用の合成データ。ベンチマークは合成の 1,000 区間のプレイリスト解析時間と AES-128-CBC の復号速度を測る。映像・音声のデコード性能と実サービスの稼働状況は別に測定する。

一覧検索の小文字変換表は Unicode Character Database 17.0.0 の `UnicodeData.txt` の Simple_Lowercase_Mapping 列から作成した。出典の SHA-256 は `2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c`。データの著作権表示と Unicode License v3 はソースと配布用のテキストに収録している。[UnicodeData.txt](https://www.unicode.org/Public/17.0.0/ucd/UnicodeData.txt) · [データの著作権表示](https://www.unicode.org/Public/17.0.0/ucd/ReadMe.txt) · [同梱ライセンス](UNICODE-LICENSE.txt)
