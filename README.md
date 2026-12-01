# Niconico Desktop Zig

Windows 10/11 x64 向けの非公式ニコニコデスクトップクライアントを Zig で開発しています。初版で実行できるのは、デコーダーと出力側が受け渡す映像・音声データの自己診断です。検索画面、アカウント連携、動画再生は開発中です。MyGo 版との照合項目と進捗は[機能表](docs/parity.md)にあります。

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

## 実装の範囲

通信、コンテナの読み取り、映像・音声の復号、再生制御、画面の処理を Zig で実装します。純 Zig のライブラリを組み込めます。ウィンドウ、描画先、音声デバイス、ファイルへのアクセスには OS の API を使います。媒体のデコードを OS や外部プログラムへ委譲する実装は対象外です。[統合仕様](docs/integration.md)

ソースと文書は、このリポジトリ向けに新規作成しました。初版の配布ライセンスは未指定です。
