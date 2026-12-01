# MyGo 版との機能照合

比較対象は、2026 年 12 月 1 日に照合した `sh4869221b/niconico-desktop-mygo` の `main`、コミット `3b34cc7898cf52312d41f5e693a264b96441db82` です。以下はこの時点の利用者操作と、その結果を Zig 版で確認する条件です。[基準コミット][baseline] · [基準版の操作説明][manual]

「未統合」は Zig 版の通常の操作入口で動作を確認する前の状態です。「型のみ」は部品の境界テストが通る段階です。完了とする行には、Zig 版のコミット、対象 OS、試した操作、結果を追記します。

| 機能 | 利用者から見た受け入れ条件 | 統合状況 |
| --- | --- | --- |
| 起動とナビゲーション | Windows 10/11 x64 で起動し、日本語のメイン画面を表示する。戻る・進むで画面、条件、位置が復元される。キーボードで検索欄、結果、保存項目を行き来できる。[画面遷移][routes] | ゲスト画面の起動、詳細への移動と戻る操作を合成応答で検証 |
| 検索と入力 | キーワード、完全一致タグ、動画 ID、公式 URL を入力できる。日本語 IME の候補確定では検索を開始せず、次の Enter で実行する。[入力テスト][ime] | ゲスト画面からキーワード・完全一致タグ・動画 ID・公式リンクに対応。日本語 IME は実機未確認 |
| 結果の一覧 | 並べ替えと昇降順、ページ指定・先頭への復帰、前後移動を確認する。投稿日時・該当指標・サムネイル・タグ・投稿者が正しい行に出る。並べ替え設定は再起動後も適用される。[検索テスト][search] | ゲスト画面に並び替え・ページ移動・表示不能行・マスク指定を接続。設定の永続化とサムネイル復号は未対応 |
| 検索経路と障害 | ログイン・ゲストを区別し、公式検索が利用できないときは対応する条件だけスナップショットに移れる。更新時点の違いを表示し、未対応条件を変えずに再試行できる。[検索テスト][search] | ゲストの異常応答を試験。実サービス未確認 |
| 投稿者・シリーズ・マイリスト | ユーザーとチャンネルの投稿、ユーザーのシリーズ、シリーズ内動画、公開／自分のマイリストを閲覧できる。複数ページのタイトル絞り込み、非公開、空、削除済み、通信失敗を区別する。[一覧テスト][collections] | ゲスト画面に公開一覧を接続。非公開リストは未対応 |
| 動画詳細 | 説明文、タグと投稿者を表示する。ニコニコのリンクは対応する一覧・詳細・再生を開き、外部 URL は明示操作でコピーできる。読み込み失敗の再試行で再生を止めない。[説明欄テスト][description] | ゲスト画面に公開メタデータ、投稿者・タグへの移動を接続。外部リンクのコピーは未対応 |
| ログイン | 公式認証、状態再確認、ログイン済みの検索、自分の非公開リスト、許可された再生が同じ利用者として動く。ログアウト後に前の利用者の結果を採用しない。[ログイン動作][login] | 未対応。公開クライアントへの認可引き渡しを確認できず |
| ローカル登録 | 検索条件、動画、ユーザー、リストを登録し、絞り込み、解除、元に戻す、再起動後の復元を行える。保存した検索の並べ替えを更新して別画面から開き直せる。[保存済み検索][saved] | 未統合 |
| 視聴履歴 | 最大 100 件、前回視聴時刻、先頭／続きからの再生、完了位置を確認する。記録停止、期間指定消去、削除取り消しを検証する。[再開][resume] · [プライバシー][privacy] | 未統合 |
| 設定と回復 | サイドバー、並べ替え、音量、ミュート、弾幕など設定を保持する。保存失敗・破損を表示し、再試行、バックアップ・復旧、複数起動時の更新保持を確認する。別のテスト用プロファイルを使う。[回復][recovery] · [同時更新][concurrency] | 未統合 |
| URL 共有 | 投稿一覧・マイリストの正規 URL、検索条件、確認できた再生位置をコピーする。認証情報や配信 URL を含めない。[共有テスト][sharing] | 未統合 |
| 再生ウィンドウ | メインを残し、別窓を再利用して動画・サムネイル・説明欄から再生する。再生中に投稿一覧・タグ検索に戻れる。主画面を閉じると再生が終了する。[基準版の操作説明][manual] | ゲスト画面から別窓で動画情報とコメントを表示。デコーダー接続と実再生は未確認 |
| 配信とデコード | 許可された HLS の初期化、セグメントと映像・音声トラックを処理する。圧縮サンプルから復号した実フレームおよび PCM を参照出力と照合し、Windows で映像と音を確認する。[MyGo の配信処理][hls] | ゲスト配信許可から主区間・代替音声の入力までを合成応答で試験。コーデックとの接続と実再生は未確認 |
| 再生制御 | 再生／一時停止、シーク、音量／ミュート、全画面、ショートカット、画質変更を確認する。最初の映像まで音を保留し、画質変更や再試行で対象動画・位置・一時停止状態が保たれる。[画質][quality] · [キー操作][keys] | 未統合 |
| コメントと弾幕 | 日本語の時刻・本文・色・大きさ・上下固定・移動・複数行を実映像に重ねる。リストの追従と手動停止、コメントからのシーク、表示設定、取得失敗時も再生を継続できることを確認する。[弾幕][danmaku] · [追従][follow] | 合成の公開コメントを別窓の一覧に表示。実映像との同期は未確認 |
| NG 管理 | マウスとキーボードで投稿者のコメントを非表示にし、一覧と弾幕の双方に反映する。解除、再起動、匿名 ID の動画スコープを検証する。[NG テスト][ng] | 未統合 |
| 公式画面とフォールバック | 基準版では公式 WebView と独自プレーヤーを選択でき、動画単位で公式側に引き継げる。設定、許可条件、再生位置、公式のコメント投稿を含む利用者操作を個別に照合する。外部ブラウザーへのリンクだけではこの行を完了としない。[モードの仕様][manual] · [引き継ぎ][handoff] | 未統合 |
| 配布と初回起動 | Windows x64 のビルド、ZIP、SHA-256、まっさらな端末での起動を確認する。MyGo の配布形態に対応するリリースと Scoop 導入はアプリ完成後に別途確認する。[基準版の配布検証][dist] | CI 定義あり |

## 完了の確認

1. 固定した基準版と Zig 版に、同じ検索条件、一覧、権利を確認した同じメディアを入力する。Windows 10 と 11 で通常の画面から各行の操作を記録する。
2. 匿名時、公式にログインした時、ネットワーク失敗時を分ける。非公開の認証情報、実ユーザーの履歴、署名付き配信 URL をフィクスチャやログに残さない。
3. 動画は対象形式・プロファイルを明記し、フレーム数・寸法・PTS・生の画素を照合する。音声はサンプル数・レート・チャンネルと参照 PCM の差を確認する。シーク、長時間再生、再読み込みも画面と音声出力を通して確認する。[統合と計測](integration.md)
4. 公式プレーヤーは MyGo が WebView2 に委ねている。[純 Zig の境界](integration.md)の中で同等にできた操作、サービス仕様に依存して残った操作、Windows 上の実測を区別して機能表を更新する。

[baseline]: https://github.com/sh4869221b/niconico-desktop-mygo/commit/3b34cc7898cf52312d41f5e693a264b96441db82
[manual]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/README.md
[routes]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/routes_test.go
[ime]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/ime_search_test.go
[search]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/search_sort_test.go
[collections]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/collection_filter_test.go
[description]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/description_destinations_test.go
[login]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/login_state_test.go
[saved]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/saved_search_sort_test.go
[resume]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/history_resume_test.go
[privacy]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/history_privacy_test.go
[recovery]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/storage_recovery_test.go
[concurrency]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/settings_concurrency_test.go
[sharing]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/share_urls_test.go
[hls]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/native_hls.go
[quality]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/native_quality_test.go
[keys]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/native_shortcuts_test.go
[danmaku]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/native_danmaku_test.go
[follow]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/native_follow_off_test.go
[ng]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/comment_ng_test.go
[handoff]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/native_handoff_test.go
[dist]: https://github.com/sh4869221b/niconico-desktop-mygo/blob/3b34cc7898cf52312d41f5e693a264b96441db82/docs/validation/issue-59.md
