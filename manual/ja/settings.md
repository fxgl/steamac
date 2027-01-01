# 設定

[English](../settings.md) · [Русский](../ru/settings.md) · [简体中文](../zh/settings.md) · **日本語**

← [マニュアル](README.md)

## 設定ウィンドウ

**FX Steam Launcher → Settings…** (Cmd+,。SteamOS がキーボード入力を受け取っているときも使えます)。
左側からセクションを選ぶか、設定を検索して結果を選ぶと該当のセクションが開きます。ゲーム名や
Steam App ID を探すときは、**My Games** 内の検索欄を使ってください。

ほとんどの変更はすぐに反映されます。次回の VM 起動時に反映される変更があると、下部の共通バーに
**Restart VM to apply** が表示されます。SteamOS は正常にシャットダウンし、新しい設定で起動します。
適用条件や重要な警告は該当する設定に表示されます。コマンドラインのフラグはその起動に限って優先され、
該当項目には “overridden by command line (--cpus 6)” のように表示されます。

| サイドバー | 設定 |
|---|---|
| **My Games** | 最近のゲーム、評価、エンジン、統計共有、[ゲームごとのプロファイル](#ゲームごとのプロファイル)。 |
| **For All Games → Display and Graphics** | **Display**、**3D**、**Shaders**。 |
| **For All Games → Controls** | **Mouse** と **Controller**。 |
| **For All Games → Sound** | 出力デバイス、音量、ミュート、音声バッファー、SteamOS の音声の有効・無効。 |
| **System → SteamOS** | ディスクイメージ、共有フォルダー、CPU とメモリ、Steam クライアント、設定のリセット。 |
| **System → Network and Streaming** | ネットワーク、LAN Remote Play、Moonlight、SSH。 |
| **System → Launcher** | ウィンドウを閉じたときの動作、バックグラウンド時の動作、アップデート、Mac との連携、クリップボード、インジケーター。 |
| **Help and Diagnostics** (最下部) | 問題報告、クラッシュレポート、ログ、Metal Performance HUD。 |

サイドバーの矢印で画面・グラフィックスと操作の各ページを表示できます。グレーの GPTK を選ぶと、エンジンを変更せずに、利用できない理由と設定が表示されます。

## Display and Graphics

### Display

**Open in full screen**は次回の VM 起動時に反映されます。

すぐに反映: ゲストがウィンドウサイズに追従、**MetalFX super resolution** (デフォルトでオフ): ウィンドウのピクセル数がゲストより多いとき (Retina 画面、拡大縮小された、またはフルスクリーンのウィンドウでは 2 倍)、リニア / ニアレストの拡大の代わりに、Apple の MetalFX 空間アップスケーラーでゲストの画像をウィンドウのピクセルサイズに拡大します。ランチャー内でゲストのフレームに対して実行されるため、すべてのゲームと Steam の UI で動作します。

次回の VM 起動時に反映: 物理サイズの取得元 (ディスプレイから自動 / DPI / mm — `--dpi`、`--display-mm`)、リフレッシュレート (`--refresh`)、ウィンドウサイズ (`--display`): 1280 × 800 (Steam Deck) から 3840 × 2560 までの標準的な 16:10、16:9、21:9、3:2 の解像度 (ディスプレイに収まらないものには “larger than this screen” と表示され、ウィンドウは縮小されます)、“Fit to screen” (ディスプレイに合う最大サイズ、起動のたびに再計算)、または “Custom…” (W × H のフィールド)。**Retina resolution** (任意、デフォルトでオフ): ゲストのディスプレイは、同じ EDID の物理サイズのまま画面のピクセル密度 (ウィンドウのポイント × 画面のバッキングスケール。起動時に取得し、どの辺も 8192 px を超えないようにスケールを下げます) になります。そのため SteamOS は UI を同じサイズまで拡大し、文字がくっきり表示されます。ただしゲームは 4 倍のピクセルを描画し、各フレームのコピーも 4 倍の大きさになります。代わりにおすすめの設定: Retina resolution をオフ + MetalFX super resolution (Retina 画面では 2 倍のアップスケール)。

** Use the area behind the notch in full screen** (デフォルトでオフ) の変更は、次に
フルスクリーンにしたときに反映されます。ノッチのある MacBook の内蔵ディスプレイではウィンドウが画面全体に
広がり、映像の一部がノッチに隠れます。VM ウィンドウにフォーカスがある間は、映像がメニューバーを覆います。
Ctrl+Cmd+F でフルスクリーンを終了できます。Split View と外部ディスプレイには影響しません。

**Retina resolution** をオンにすると、フルスクリーンのゲストで 5K や 6K のディスプレイの
ネイティブ解像度をそのまま使えます。標準の Retina スケーリングでは、たとえば Studio Display は
5120 × 2880、Pro Display XDR は 6016 × 3384 になり、従来の長辺 4094 px の制限はなくなります。
すでにこの設定をオンにしていた場合は、GPU の負荷が増えることがあります。

Gamescope はリフレッシュレートにかかわらず [4096 × 2160 だけをブロックする](https://github.com/ValveSoftware/gamescope/blob/a962a4dc136369708657605f87057ba3f9991fda/src/Backends/DRMBackend.cpp#L1008-L1026)ため、
この解像度を指定すると SteamOS のゲームモードでは代わりに 4095 × 2159 が使われます。

**可変リフレッシュレート。** VM のディスプレイは VRR 対応を報告するため、SteamOS のクイックアクセスメニュー →
Performance に **Enable VRR** が表示されます。オンにすると、gamescope は仮想リフレッシュではなくゲームがフレームを
出した時点で合成します (ただしここで設定したリフレッシュレートが上限)。Mac のディスプレイの最高レート (たとえば
120 Hz) に設定すれば、それより低いフレームレートのゲームはゲームごとの設定なしで自身のフレームタイミングを
保ちます。VRR なしでは、120 Hz の仮想ディスプレイ上の 60 FPS のゲームは次の仮想リフレッシュまで 0–8 ms 待つため、
フレームは 8.3、16.7、25 ms のいずれかの間隔で VM から出ます。Adaptive-Sync ディスプレイでのネイティブ
フルスクリーンでは macOS も各フレームを届いた時点で表示します。ウィンドウではディスプレイの固定リフレッシュで表示されます。

#### MetalFX

**Display → Frame generation** は既定でオフです。ゲームごとに **Default**、**On**、**Off** を選べます。変更はすぐに反映され、DXMT や GPTK の許可設定や Steam の互換性設定には影響しません。

macOS 26 以降の対応 GPU では、MetalFX がフォーカスのあるゲーム（DXMT では HDR も可）の 2 フレームの間に 1 フレームを生成します。MoltenVK、KosmicKrisp、GPTK では SteamOS の画面、DXMT では専用のゲームレイヤーを使います。Steam、デスクトップ、VR、Moonlight のキャプチャ中は無効です。100 Hz 以上の画面では、生成フレームを表示できるようにゲームをリフレッシュレートの半分に制限します（120 Hz で 60 fps）。それより遅い画面では制限せず、ゲーム自体が半分以下（60 Hz で 30 fps）のときだけ生成します。8 fps 以上も必要です。

ゲーム中は、設定の下の行に生成が機能しているか、機能していない場合はその理由が表示されます。

入力遅延が約半フレーム分増え、GPU 負荷が上がります。深度とモーションベクトルを使わないため、激しい動きや UI に乱れが出ることがあります。Metal HUD は生成フレームを含みますが、ゲーム統計には含まれません。

### 3D

ここで既定の 3D エンジンを選びます。変更は Steam 起動時に反映されます。

[Vulkan ドライバー](vulkan-drivers.md) (`--vulkan-driver`) と、DXMT (`--wmtr-lib`、`--no-wmtr`) および GPTK (`--gptk`、`--no-gptk`) の許可設定は VM 起動時に反映されます。

#### GPTK

**Settings → Display and Graphics → 3D → GPTK → Allow GPTK** は既定で無効の実験的機能です。SteamOS から Mac のユーザー権限で
動作するプロセスに描画コマンドを送るため、信頼できる VM だけで有効にしてください。

1. Mac に Rosetta、SteamOS に **Proton 11.0 (ARM64)** をインストールします。
   [Apple Game Porting Toolkit](https://developer.apple.com/games/game-porting-toolkit/) の `D3DMetal.framework`
   を Mac に保存します。アプリに含まれるのはアダプターだけで、Apple のフレームワークは含まれません。
2. **Allow GPTK** をオンにし、フレームワークを選択して VM を再起動します。移動後は **Choose Framework…** で選び直します。
3. GPTK は別の Proton プレフィックスを使うので、ローカルのセーブデータをバックアップします。D3D11/12 ゲームには **Settings → My Games** で **GPTK** を選びます。D3D10 には標準の Proton を使ってください。

戻すには Vulkan を選び、Steam の手動指定を解除します。GPTK をオフにして VM を再起動すると、選択を残しても標準の Proton と元の
プレフィックスが使われます。フレームワークが見つからない場合や起動時の準備に失敗した場合も同様です。
`--gptk /path/to/D3DMetal.framework` と `--no-gptk` は今回の起動だけに適用されます。

#### Compatibility

**Settings → Display and Graphics → 3D → Compatibility** は、Metal に一部しかない機能をゲームに報告します。実際には動作するのに、これらがないと起動を拒否するゲームがあります。既定でオンで、すべてのゲームに適用され、VM の起動時に反映されます。

| 設定 | 効果 | 制限 |
|---|---|---|
| **Report Shader Model 6.6** | DirectX 12 のゲームが 6.0 ではなく Shader Model 6.6 を使えます | M2 以降、KosmicKrisp。符号なしの min/max 以外の 64 ビットアトミックを必要とするシェーダーは省かれます |
| **Report Feature Level 12_1** | DirectX 12 のゲームに 12_0 ではなく 12_1 と報告します | KosmicKrisp、macOS 26.4 以降。コンサバティブラスタライゼーションは通常のものに置き換えられます |
| **Report a discrete GPU** | Vulkan のゲームが、Metal にない画像を必要とすることがある統合 GPU 用の経路を選ばなくなります (Red Dead Redemption 2) | 両方のドライバー。ゲームがより高い画質設定を選ぶことがあります |

ゲームがクラッシュしたり、物体やエフェクトが表示されなかったりする場合は、1 つずつオフにしてください。1 つのゲームだけで変更するには、Steam の起動オプションに `VKD3D_SHADER_MODEL=6_0 %command%`、`VKD3D_FEATURE_LEVEL=12_0 %command%`、`STEAMAC_DISCRETE_GPU=0 %command%` を追加します。DXMT と GPTK では使われません。

### Shaders

KosmicKrisp のコンパイル進捗表示、キャッシュのサイズと使用量。**Clear** はそのゲームが最後に使用したシェーダーを、**Clear Shader Cache…** はすべての項目を削除します。失敗した場合は、他のランチャーの書き込みが終わってから再試行してください。

**Compile shaders ahead of time** は、ゲームが動いていない間に、インストール済みゲームのシェーダーをバックグラウンドでコンパイルします。オフにすると CPU とバッテリーを節約でき、シェーダーはゲームが初めて必要としたときにコンパイルされます。変更は 30 秒以内に反映されます。シェーダーを削除すると、事前コンパイルは最初からやり直されます。

**Compile shaders without stopping the game** は次回の VM 起動時に反映されます。

## Controls

### Mouse

ゲーム内での自動キャプチャ（ゲーム別の指定は **My Games**）。

次回の VM 起動時に反映: **SteamOS cursor size** (SteamOS のカーソルサイズ): Small (24 × 24 px)、Medium (48 × 48 px)、Default、Large、Extra large。後ろの 3 つはゲストの解像度に応じて拡大縮小されます。Small または Medium が利用できない場合、SteamOS は Default を使います。

### Controller

**Mac → SteamOS** でプレイヤーの下にあるメニューからコントローラーを選択します。使用中のプレイヤーを選択すると 2 台が入れ替わります。割り当ては切断または VM の再起動まで有効です。**Restore automatic assignment** で自動割り当てに戻ります。Moonlight と HID パススルーの枠は予約されています。 プレイヤーの SteamOS メニューから、接続中のコントローラーの種類を変更できます。パススルーのチェックボックスは実機の DualSense のみで表示されます。直接渡すにはプレイヤー 1 に割り当てます。

すぐに反映: 仮想パッドを操作する物理コントローラー (GameController) (最初に接続されたもの、または選択したもの)、SteamOS にパッドを渡すかどうかと何として見せるか (`--no-gamepad`、`--pad`、[コントローラー](controllers.md#コントローラー)を参照)、DualSense をそのままパススルーするかどうか、追加のコントローラーをプレイヤー 2–4 にするかどうか、A/B と X/Y の入れ替え、スティックのデッドゾーン、ライブ入力テスト。

## Sound

すぐに反映: 出力デバイス (System default は macOS に追従、または特定の CoreAudio デバイス)、音量/ミュート、Low/Normal/Safe のバッファ — `krun_snd_control_set_*` 経由 (`dlsym` で検索します。これらの機能がないビルドではフィールドが無効になり、説明が表示されます)。

**SteamOS audio device** の変更 (`--no-sound` で無効化) は、次回の VM 起動時に反映されます。

## SteamOS

ここでディスクイメージ (`--disk`) の選択や新規作成、次回起動時の [Steam クライアント](using.md#steam-クライアント)
(`--steam-client`) の変更ができます。[共有フォルダー](clipboard-and-shared-folder.md#共有フォルダー)は Steam ライブラリとしても使えます。
**CPU and memory** では vCPU 数 (`--cpus`) や VM のメモリ (`--mem`) を変更でき、グラフィックスと macOS のメモリ割り当ても確認できます。
**Reset All Settings…** はランチャーの設定をデフォルトに戻します。ディスクイメージは削除されません。

**VM の RAM とグラフィックスは Mac のメモリを共有します。** VM の RAM を自動にした場合は物理 RAM の半分
(4–16 GiB) です。ランチャーは起動のたびに、macOS、他のアプリ、ドライバーのオーバーヘッド用に、少なくとも 3 GiB またはホスト RAM の 4 分の 1 を
確保します。残りが GPU の予算 (256 MiB–16 GiB、
256 MiB 単位で切り捨て) です。16 GiB の Mac では、VM 8 GiB + GPU 4 GiB + 予備 4 GiB になります。
VM をカスタムで 9 GiB にすると、グラフィックスには 3 GiB が残ります。Settings → SteamOS には両方の割り当てが表示され、
カスタムの VM メモリでグラフィックスに残る量が 2 GiB 未満になる場合や合計を超える場合は警告が出ます。
KosmicKrisp と MoltenVK はどちらも、この予算を Venus の device-local ヒープと、
有効な場合は `VK_EXT_memory_budget` を通じて通知します。そのため zink の GL メモリクエリと DXVK/vkd3d には、
Mac のユニファイド RAM 全体ではなく、同じ小さなヒープが見えます (STEAMAC-S)。
`steamac.gpu_mib=` は Steam の VRAM 報告レイヤーも更新します。これはゲームのテクスチャ予算の目安になります。
ゲームがこれを超えることもあります。SteamOS のすべてのプログラムの合計が、macOS がグラフィックス用に推奨するメモリの 4 分の 3
(予算のほうが大きい場合は予算) に達すると、それ以降の割り当ては `VK_ERROR_OUT_OF_DEVICE_MEMORY` で失敗します。
エラーを受け取るのは要求したゲームだけで、Steam を含む全プログラムのグラフィックスが失われることはありません。
4 GiB 以上になると、`launcher.log` にプログラム名と合計が記録されます。その場合はテクスチャ設定または VM の RAM を下げてください。
使い捨ての VM でのチェックでは、`--cmdline '… steamac.gpu_mib=3072'` でホストとゲストの両方の報告を
上書きできます。`host/virglrenderer/test/memory_budget.c` はヒープ/予算を照会し、通知されたヒープまで実際の GPU
バッファを埋めます (予算の拡張機能を公開するには `VN_DEBUG=mem_budget` を付けて実行します。
Venus はデフォルトでこれを無効にしています)。割り当てテストを開発者のディスクで実行しないでください。

**SteamOS 自体のメモリが不足すると、ゲームを終了します。** Steam と画面が約 10 秒間メモリ待ちで止まり、圧縮スワップの
90% 以上が使用済みの場合、SteamOS は数分間止まる代わりに、最も大きいゲームを終了します。Steam は動作を続けます。
ゲームのメモリが足りなくても SteamOS が応答していれば、ゲームは終了しません。デスクトップモードでゲームがない場合は、
Steam と Plasma を除く最も大きいプログラムを終了します。`launcher.log` には
`steamac: SteamOS stands still for lack of memory` で始まる行が残ります。
この形でゲームが終了する場合は、VM の RAM を増やしてください。

Mac のメモリが不足すると、インストール済みゲームのシェーダーのバックグラウンド事前コンパイルを一時停止し、
KosmicKrisp が同時にコンパイルするシェーダーの数を制限します。メモリに余裕ができると自動的に元に戻ります。
`--no-memory-reclaim` を指定した場合も同様です。

ランチャーの更新後は、インストール済みゲームのシェーダーをバックグラウンドで再コンパイルします。最近プレイした
ゲームから順に処理します。完了前にゲームを起動した場合は、読み込み中にそのゲームのシェーダーをコンパイルします。
Metal の使用を検出すると、Vulkan シェーダーのバックグラウンド事前コンパイルを一時停止します。
DXMT または GPTK の選択だけでは、アイドル時の準備に影響しません。
ゲーム自体のシェーダーコンパイルは続行できます。

**Mac 自体のディスクがいっぱいになると、SteamOS で書き込みエラーが発生し**、セーブデータやダウンロードが失われることが
あります。SteamOS があるディスクの空きが 5 GB を下回るとランチャーがカードを表示し、1 GB を下回ると再び表示します (SteamOS の起動中も)。
macOS が自動的に解放できる領域は空きとして数えます。

**ゲーム用の空き容量を増やす:** Mac の空き容量が自動的に SteamOS 内の空き容量になるわけではありません。
home の容量はディスク作成時に固定されます。**Settings → SteamOS → Grow Disk…** で、
ディスクを作り直したりゲームを削除したりせずに容量を増やせます (拡大のみ、最大 4096 GiB)。この容量が
不足して Steam を起動できない場合は、ランチャーがその旨を表示し、同じダイアログを案内します。実行中のディスクでは、
**Grow and Restart** が SteamOS を通常どおりシャットダウンし、VM の停止中にディスクの排他ロックを取得して、
イメージを拡大してから再び起動します。SteamOS は使用前に、最後の home パーティションを
`systemd-repart` で拡大し、続いてその ext4 ファイルシステムを `x-systemd.growfs` で拡大します。他のランチャーも
停止しておく必要があります。サスペンド中の VM もディスクを保持しています。APFS / Mac OS 拡張では、追加した領域は
SteamOS が書き込んだ分だけ消費されます。exFAT は追加した容量全体をすぐに割り当てるため、拡大の前に
空き容量をチェックします。SteamOS を停止した状態でターミナルから:
`work/out/steamac-vm --grow-disk /path/to/steamos.img --home-gib 128`。

**home の容量を減らす:** **Settings → SteamOS → Shrink Disk…** で、データが収まる範囲で
home を縮小できます。必要に応じて、専用の一時起動でアンマウントした home を `e2fsck` で検査し、
`resize2fs` で縮小します。VM が停止した後で、ランチャーが GPT を更新してイメージを切り詰めます。
ファイルシステムが正常で、すでに目標サイズに収まっている場合は、一時起動は不要です。一時起動中は
終了、再起動、更新はできません。復旧用の記録にはセクター 40–108 を使うため、最初のパーティションは
セクター 109 以降に配置されている必要があります。
中断後は次回の起動時に復旧を試みますが、復旧できるとは限らないため、作業前にバックアップしてください。
縮小に失敗しても home を安全にマウントできる場合は、元のパーティションテーブルのまま起動します。
修復が必要な場合は復旧用の記録を残し、SteamOS を起動しません。
ファイルシステムが正常で、すでに目標サイズに収まっている場合は、SteamOS を停止した状態でターミナルから:
`work/out/steamac-vm --shrink-disk /path/to/steamos.img --home-gib 192`。

**Mac の容量を取り戻す:** ゲームをアンインストールした後 (または大きく拡大した後)、スパースな
`steamos.img` は、SteamOS がそのブロックをもう必要としていなくても、ディスク上で大きいままのことがあります。
**Settings → SteamOS → Reclaim Disk Space…** (SteamOS の実行中) は、ゲストに `/home` (マウントされていれば `/var` も) の `fstrim`
を依頼します。virtio-blk の DISCARD が Mac のイメージに穴を開けます。容量は
変わりません — 割り当てサイズが減るのは**イメージが APFS 上にある場合だけ**です。HFS+ と exFAT では
この方法で容量を取り戻せません。ランチャーは開始前にボリュームをチェックします。APFS のクローンやスナップショットが
解放されたブロックを保持することがあるため、Mac の空き容量が同じだけ増えるとは限りません。
Shrink Disk は home の容量を減らします。Reclaim Disk Space は容量を変えず、イメージ内の未使用領域を解放します。

テスト用: `STEAMAC_DEFAULTS_DOMAIN=<domain>` は設定のドメインを置き換えます。`--selftest-settings
--selftest-out DIR` は VM なしでウィンドウを開き、各設定ページの PNG を書き出します。`--control-fifo` には
`settings TAB`、`settings-dump PNG`、`set KEY VALUE` (ウィンドウからの操作と同じ)、`restart` があります。

## Network and Streaming

**Network** (`--no-net` で無効化) は SSH を含む SteamOS のネットワークを設定します。**LAN Remote Play** とともに
VM 起動時に反映されます。**Enable Moonlight streaming** は、ウィンドウ表示の VM が動作中ならすぐに反映されます。
ペアリング、ローカルネットワークへのアクセス、ポート、安全のための注意点は[ストリーミング](streaming.md)を参照してください。

**Enable SSH** をオンにするとポートとログイン情報が表示されます。設定は次回の VM 起動時に反映されます (`--ssh-port`、`--no-ssh`)。
次回起動するディスクについて、利用可能ならユーザー名、生成されたパスワード、接続コマンドが表示されます。パスワードの表示、コピー、
再生成ができ、新しいパスワードは次回の起動時に適用されます。SSH がオフの場合は、Mac のポートは開かず、SteamOS の SSH サーバーも無効です。

## Launcher

**When closing the window** で、ウィンドウを閉じたときに SteamOS をシャットダウンするか
[サスペンドする](suspend-and-sleep.md)かを選べます。バックグラウンド時の **Mute sound** (既定ではオン) は、
音を短時間でフェードアウトし、ウィンドウに戻ると音量を復元します。**Pause the game** (既定ではオフ) は
フォーカス中のゲームだけを一時停止します。Steam、ダウンロード、アップデートは動作し続けますが、オンラインゲームは
切断される場合があります。ウィンドウをクリックするとゲームが再開します。そのクリックは SteamOS に渡されません。

ここでは起動・シャットダウンのオーバーレイ、GPU がアイドルのときのインジケーター、
[起動時のアップデート確認](privacy-and-updates.md#アップデートの確認)、[クリップボード共有](clipboard-and-shared-folder.md)、
Mac との連携も設定できます。[デスクトップモード](desktop-mode.md#デスクトップモード)のキーボード配列はすぐに同期され、
Mac のタイムゾーンと時刻形式は次回の VM 起動時に反映されます。

## Help and Diagnostics

[クラッシュレポート](privacy-and-updates.md#クラッシュレポート-sentry)がオフでも、**Report a Problem…** から
[問題を報告](report-a-problem.md)できます。ログのパスもここに表示されます。**Log frame-pacing statistics**
(`--perf-stats`) は HUD を使わずにゲストのディスプレイのタイミングを記録します。ゲームの FPS は記録しません。

**Metal Performance HUD** (Ctrl+Cmd+P または **View → Show Metal Performance HUD** でも切り替え可) は、
VM ウィンドウの右上に FPS、フレーム間隔、GPU 時間、メモリを表示します。HUD に表示される Mac の drawable サイズは、
ゲームの描画解像度と異なる場合があります。有効化には確認が必要で、次回の VM 起動時に反映されます。オフにするとすぐに
非表示になりますが、ライブラリをアンロードするには再起動が必要です。Apple の HUD は、非表示の状態でも
MoltenVK と KosmicKrisp の両方で VM をクラッシュさせたことがあります。macOS のクラッシュレポートで障害が起きた
スレッドに HUD がある場合、次回の起動から無効になります。クラッシュレポートには要求された HUD の状態と実際の状態、
ライブラリが注入されたかどうか、ドライバーが含まれます。

## ゲームごとのプロファイル

**Settings → My Games** の最近のゲーム一覧で、名前または Steam App ID を検索します。最近プレイしたゲームが先に表示されます。ゲーム名をクリックするとカードが開きます。表でもエンジンの選択と任意の評価ができます。ゲームのカードには、セッションの情報 (記録されていれば前回の FPS と
1% low)、エンジンと推奨設定、評価と共有、マウスキャプチャ (Default/Auto/Off)、シェーダーキャッシュがまとまっています。
**Advanced** を開くと **Launch options** が表示されます。リセットすると保存した名前と設定が
消去され、セッション、評価、共有設定、シェーダーは残ります。キャッシュは個別に消去できます。

ゲーム名の横のアイコンを Dock のアプリの間、デスクトップ、または Finder のフォルダにドラッグすると、ショートカットが作成されます。
Dock でクリックするか Finder でダブルクリックすると、FX Steam Launcher は必要に応じて SteamOS を起動または再開し、現在の設定で Steam からゲームを起動します。
Steam のキャッシュに画像がない場合、アイコンにはゲーム名の頭文字が表示されます。

**Launch options** は `%command%` の前に置かれる、
スペース区切りの `NAME=value` の語で、任意のシェルコマンドではありません。文字列全体は
256 文字までです。名前はプレフィックス `VKD3D_`、`DXVK_`、`PROTON_`、`WINE_`、`MESA_`、
`RADV_`、`VK_`、`DXMT_`、`MTL_`、`STEAMAC_` のいずれかに、0 文字以上の `[A-Z0-9_]` が続く形式です。
値は `[A-Za-z0-9_.,:;+-]*` に一致する必要があります (空も可)。代入は名前順に並べ替えられ、名前が重複した場合は
最後のものが優先されます。無効な入力はエラーとともに表示されたままになり、保存も送信もされません。空のフィールドは
プロファイルが何も上書きしないことを意味します。

**My Games** の **Statistics sharing** を展開すると **Share game statistics** が表示されます。同意するまでこの設定はオフです。[ゲーム統計](privacy-and-updates.md#ゲーム統計)を参照してください。 起動時に **Share game statistics** とゲームの **Share** が両方オンの場合だけ、Steam App ID と手動取得と同じ Mac の情報を使って推奨設定を取得します。
**Auto** の場合、表のボタンの下に選択されたエンジンが表示されます。星にカーソルを合わせると評価の意味が表示されます。選択した星を再度クリックすると評価が解除されます。自動選択はゲーム終了後に保存されるため、実行中のゲームには影響しません。

**My FPS** は、計測値のある保存済みセッションから、生成フレームを除いたゲームの平均 FPS をエンジンごとに表示します。統計の共有がオフでも使えます。ダッシュは計測値がないことを示します。

ゲームの詳細の **Player statistics** では、同じチップを搭載した Mac とすべての Mac を比較できます。平均 FPS と 1% low は計測値があるセッションの平均です。起動成功率はゲーム画面が表示された割合です。評価は 4 段階で、括弧内は投票数です。

指標を選ぶと、同じチップとすべての Mac についてエンジンを比較できます。ダッシュはデータなしを表します。**Auto** がオンのときは、現在使用可能なエンジンに印が付きます。手動で選ぶにはエンジン名かラジオボタンを押します。

**Settings → My Games** を開くだけでは、推奨プロファイルは取得されません。
**Get Recommendation** または **Retry** を押すと、ゲームの Steam App ID と、この Mac の RAM 容量、GPU コア数、パフォーマンスコア数が統計サービスに送信されます。このゲームまたは全ゲームの共有がオフなら、送信前に確認を求められます。
サービスはこれらを **My Mac** の上限として使い、この Mac 以下の性能の Mac のプロファイルを探します。構成は
`(runs well + 0.5 × playable with issues) / all ratings` で順位付けされ、次に起動の成功率が高く、
早期終了が少ないものが優先されます。少なくとも 2 つの異なるインストールが必要です (詳細は[ゲーム統計](privacy-and-updates.md#ゲーム統計)を参照)。
推奨設定に起動オプションが含まれる場合は、**Review launch options** で **Advanced** を開き、適用せずに内容を確認できます。取得済みの推奨設定は更新できます。

**Auto** は手動指定がなければ保存された推奨エンジンと Vulkan ドライバーを使います。推奨がなければ Vulkan を使います。エンジン横の **Apply** はグラフィックスのみを変更します。起動オプションを置き換えるには **Advanced** で起動オプション横の **Apply** を押します。

ゲームのカードでエンジンの横にある歯車を押すか、**Settings → Display and Graphics → 3D** で設定できます。DXMT と GPTK は VM 全体への明示的な許可と VM の再起動が必要です。Steam の手動指定が優先されます。起動時には実際のエンジンと、Vulkan の場合はドライバーが表示されます。
Vulkan ドライバーはプロセスごとではなく、**VM の起動ごと**に選択されます。別のプロファイルドライバーを持つゲームが
起動したりフォーカスを得たりすると、ランチャーはそのドライバーで VM を再起動し、Steam の準備ができたら
ゲームを再起動することを提案します。この 1 回限りの上書きは、グローバルのドライバー設定を変更しません。

プロファイルは双方向の `fx.progress` ポートで送られます (1 メッセージにつき 1 行)。ホスト → ゲスト:
`profiles <base64 of UTF-8 JSON>` は、起動後の最初のエージェントの heartbeat/ready 時と
変更後に、全体を置き換えます。`launch <appid>` はセッションユーザーとして `steam steam://rungameid/<appid>` を起動します。
`restart-steam` は、ユーザーが同意した場合にのみ `steam.service` を再起動します。プロファイルのペイロードは
`{"v":1,"games":{"570":{"gfx":"dxmt","env":"PROTON_LOG=1"}}}` です。デフォルト/空のフィールドは省略され、
`driver` はホスト側にとどまります。ゲストはこれを
`~/.config/steamac/game-profiles.json` にアトミックに保存します。グラフィックス/タイトルの準備の前に、`steam-profiles-wait`
の ExecStartPre がこの起動の同期を最大 5 秒待ち、その後、利用可能な最新の
セットのスナップショットを取ります (タイムアウト時は保存済みのファイルを使います)。ゲスト → ホスト: `profiles-ok <sha256 of JSON> applied|pending`。
`pending` は、Steam が別の適用済みセットで実行中であることを意味し、ランチャーは **Restart Steam**
または **Later** を提案します。`game-proton` に続く `game-gfx <appid> dxmt|vulkan|gptk` は実際の経路を示します。
起動時の許可ではなく、実行中のゲームの D3DMetal プレフィックスで GPTK を、
Proton の `.steamac-dxmt` マーカーで DXMT を判別します。
未知の動詞は引き続き無視されるため、新旧のホスト/ゲストの組み合わせでも動作します。

Steam の起動時、`steam-title-defaults` はプロファイルの語をゲームの起動オプションの前に付け加えます。
後から Steam でユーザーが編集したものが優先されます。steamac が管理する語を置き換えたり削除したりしても
古い代入が積み重なることはなく、削除すると以前の起動オプションに戻ります。

[DOOM Eternal](vulkan-drivers.md) など、一部のゲームには既定の起動オプションがあります。Steam で自分の起動オプションを
設定していない場合にだけ使われます。無効にするには、Steam でそのゲームの起動オプションを空にしてください。
