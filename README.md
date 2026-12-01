# Niconico Desktop Zig

Windows 10/11 x64 向けの非公式ニコニコデスクトップクライアントを Zig で開発しています。このブランチでは、ゲストの検索・公開一覧・動画詳細・コメントをネイティブ画面から開けます。プレーヤーにはコメントと再生未対応の理由を表示します。映像・音声のデコーダー接続は開発中です。[MyGo 版との機能照合](docs/parity.md)

## ビルドと自己診断

Zig 安定版 **0.17.1** を PATH に追加し、リポジトリのルートで実行します。追加のパッケージは不要です。[Zig 公式配布](https://ziglang.org/download/)

```powershell
zig version
zig build test
zig build -Doptimize=ReleaseSafe
.\zig-out\bin\NiconicoDesktopZig.exe --self-test
```

最後のコマンドは小さな合成映像フレーム、PCM 音声、異なる時間軸の表示時刻を照合し、成功すると `Media interface self-test passed.` と出力します。オプションは `--help`、開発版の番号は `--version` で確認できます。

Linux でも `zig build run -- --self-test` と `zig build test` を実行できます。Windows 用にクロスビルドするコマンドは `zig build -Dtarget=x86_64-windows -Doptimize=ReleaseSafe` です。GitHub Actions の Windows ジョブは x64 の実行ファイルを実際に起動した後、ZIP と SHA-256 を成果物に格納します。

Windows では `NiconicoDesktopZig.exe` を起動するとブラウザー画面が開きます。検索欄にキーワード・完全一致タグ・動画 ID・対応する公式 URL を入力できます。公開一覧は投稿者や動画詳細のリンクからも開けます。`zig build guest-ui-smoke` は合成応答を使い、Windows では実際の画面で検索からコメントまでを確認します。[ゲスト画面の仕組みと検証](docs/guest-ui.md)

## 公開データを調べる

```powershell
.\zig-out\bin\NiconicoDesktopZig.exe nico --help
.\zig-out\bin\NiconicoDesktopZig.exe nico tag 音楽 --sort views
.\zig-out\bin\NiconicoDesktopZig.exe nico details sm9
.\zig-out\bin\NiconicoDesktopZig.exe nico stream sm9 auto --probe-input
```

検索、投稿動画・シリーズ・公開マイリストの一覧、動画情報、コメント、配信情報をゲストで取得する入口です。`nico stream` はセグメント数や継続時間を表示します。`--probe-input` では各トラックの最初の入力イベントを表示し、メディア区間の場合はサイズと時刻も表示します。サービスから受け取った再生用の一時情報は、その視聴要求の処理内で扱います。統合試験では合成応答から取得結果を確認しました。Cloud からの公開タグ検索はプロキシが HTTPS 接続を拒否したため、実サービスの応答と実動画の再生は未確認です。[コマンドと検証範囲](src/nico/README.md)

開発用の `zig build guest-smoke -- --fixture` は、検索から HLS ルートプレイリストまでの 5 機能を合成応答で確認します。実サービスに接続するには `--live` を明示します。[ゲスト経路の検証手順と実測結果](docs/guest-smoke.md) · [UI からの呼び出し方](docs/guest-ui.md)

アカウント連携と非公開マイリストは未対応です。このアプリ向けのクライアント登録、権限、外部ブラウザーから認可結果を受け取る方法を公式の公開資料で確認できていません。[ドワンゴの開発者向け情報](https://dwango.github.io/niconico/)

## 実装の範囲

通信、コンテナの読み取り、映像・音声の復号、再生制御、画面の処理を Zig で実装します。純 Zig のライブラリを組み込めます。ウィンドウ、描画先、音声デバイス、ファイルへのアクセスには OS の API を使います。媒体のデコードを OS や外部プログラムへ委譲する実装は対象外です。[統合仕様](docs/integration.md)

プロジェクト独自のコードと文書の配布ライセンスは未指定です。タイトルの絞り込みに Unicode 17.0.0 の小文字変換データを使います。Windows ZIP に同梱する通知はこちらです。[Unicode License v3](src/nico/UNICODE-LICENSE.txt)
