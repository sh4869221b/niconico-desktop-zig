# 復号済み映像と音声の出力

`ui.output.Queues` は `playback_contract.VideoFrame` と `AudioBlock` をデコーダースレッドから表示スレッドへ渡します。映像は最大4枚、PCM は最大16ブロックです。表示側は部分書込み中の音声をさらに1ブロック保持できます。入力が符号化サンプルの段階ではこの入口を使えません。

## デコーダー側

- 各トラックに対して1つの生産スレッドを使い、映像はデコード後の表示順、音声は PTS 順に投入します。作業を開始した時点の世代番号を持たせます。
- `putVideo` と `putAudio` は構造体とスライスだけを転送します。`lease = .{ .owned = .{ .context = ptr, .on_release = recycle } }` を付けて、解放コールバックでデコーダーのバッファープールへ返します。プログラムの寿命中不変の素材には `.static_storage` が使えます。
- 成功時に所有権が移ります。エラーでは所有権が生産者側に残ります。`QueueFull` では同じパケットを保持して最終的に再投入します。他のトラックへの投入やキャンセルも進めてください。`StaleEpoch` はシークまたは動画切替前の結果なので解放します。
- コールバック終了時に寿命が切れる復号面や PCM は、投入前にプールへコピーするか、デコーダーから所有権を受け取ってください。表示側から返却されるまでは領域を書き換えられません。

## 表示・出力側

メインウィンドウの `model.Host.poll` を呼ぶスレッドに `output.VideoOutput`、`output.AudioOutput` と `wasapi.Sink` を置きます。`playback_contract` を UI モジュールの依存に追加し、WASAPI を使う Windows の実行ファイルには `ole32` もリンクします。

1. 動画を開く操作、シーク、画質・PCM 形式の変更では `output.restart(&queues, &video, &audio, &sink)` を呼びます。古い端末音声を停止し、保持中の画像と PCM を破棄します。返った世代を次の復号要求に付けます。
2. `video.present(allocator, &queues, media_time_ns)` を呼び、`video.frame` と `video.revision` を `Snapshot.player.frame` と `frame_revision` に渡します。期限までに複数の画像が届いたときは最後の画像を1回だけ BGRA に変換します。GDI がその画像を拡縮表示します。
3. `Host.on_presented(context, ticket, frame_revision)` は、表示可能なプレーヤーで最初の描画が成功した後、各フレーム更新につき1回呼ばれます。動画切替・シーク時にフラグを消し、新しい ticket とフレームの通知が来てから PCM を開始できます。
4. `audio.pump(&queues, &sink, .{ .paused = paused, .muted = muted, .volume = volume })` はモノラル / ステレオの符号付き16 bit PCM を共有 WASAPI エンドポイントへ書きます。各 PCM サンプルはデバイスバッファーに直接転送されます。空きが少なければ残りを次回へ持ち越します。音量はこのストリームに適用します。PTS の隙間は無音で埋め、重複サンプルは飛ばします。
5. `audio.positionNs(&sink)` は端末の共有オーディオエンジンが消費したサンプル数から計算したメディア時刻です。これを次の映像・弾幕の時刻に使えます。実スピーカーまでの追加遅延は端末に依存します。映像のみの素材ではホストが再生時刻を渡します。
6. 閉じる操作では直ちに `restart` でデバイスを止め、ワーカーを終了させます。生産スレッドを join した後に `queues.deinit()`、`audio.reset(&sink)`、`video.deinit(allocator)` を呼びます。同じキューを複数の表示スレッドから同時に操作しないでください。

WASAPI のエラーは呼び出し元へ返り、`sink.last_hresult` に元の HRESULT が残ります。端末の取り外し・音声サービスの停止を表示するか、再初期化するかはコントローラーが扱います。

## 合成画像と左右のテスト音

リポジトリのルートで次を実行します。Windows では対象の出力を既定の再生デバイスに指定します。テストは青から赤へ切り替わるプレーヤーを開き、左440 Hz・右880 Hz の2秒間の音を出し、終了時に画素数・転送フレーム数・再生時刻・解放したバッファー数を出力します。

```powershell
zig test -O ReleaseSafe --dep playback_contract -Mroot=src/ui/output_test.zig -Mplayback_contract=src/integration/media.zig
zig build-exe -target x86_64-windows-gnu -O ReleaseSafe -lole32 -luser32 -lgdi32 -lcomctl32 -limm32 --dep playback_contract -Mroot=src/ui/av_smoke.zig -Mplayback_contract=src/integration/media.zig -femit-bin=av-smoke.exe
.\av-smoke.exe
```

録音でも確認できます。検証専用のステレオ出力を用意し、その出力のループバック音声だけを 48 kHz、16-bit little-endian、ステレオ、ヘッダーなしで保存します。Wine と PulseAudio の場合、別ターミナルで `parec --device=nico_ui_test.monitor --format=s16le --rate=48000 --channels=2 > loopback.s16le` を開始し、アプリ終了後に録音を止めます。ここで `nico_ui_test.monitor` はテスト専用出力に対応するモニターです。

```sh
zig run src/ui/check_tone.zig -O ReleaseSafe -- loopback.s16le
```

検査は音の持続時間と、左右それぞれの中央1秒間で目的の周波数が信号電力の90%以上を占めることを確かめます。素材は Zig で生成した復号後のフレームと PCM です。HLS やコーデックの正しさはメディア側の試験が対象です。
