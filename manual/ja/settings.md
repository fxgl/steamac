# 設定

[English](../settings.md) · [Русский](../ru/settings.md) · [简体中文](../zh/settings.md) · **日本語**

← [マニュアル](README.md)

## 設定ウィンドウ

**FX Steam Launcher → Settings…** (Cmd+,。ゲストがキーボードを使っているときも動作します)。ほとんどのフィールドには
“applies now” (すぐに反映) または “applies on next start” (次回の VM
起動時に反映) のラベルが付いています。後者のグループで何かを変更すると、下部に **Restart VM to apply** が表示されます:
ゲストは電源ボタン経由で通常どおりシャットダウンし、スーパーバイザーが新しい値で VM を再び起動します
(**Restart VM** メニュー項目からも実行できます)。コマンドラインのフラグは保存された値より優先されますが、
その起動に限ります: フィールドには “overridden by command line
(--cpus 6)” と表示されます。

| タブ | すぐに反映 | 次回起動時 |
|---|---|---|
| General | 起動/シャットダウンのオーバーレイ、GPU アイドル時の “Still working…” インジケーター、“When FX Steam Launcher is in the background”: **Mute sound** (デフォルトでオン: `krun_snd_control_set_volume(…, mute)` で約 150 ms かけて徐々にフェードアウトし、ウィンドウに戻ると音量が戻ります) と **Pause the game** (デフォルトでオフ: ゲストエージェントはフォーカス中のゲームだけを凍結します — `systemctl --user freeze app-steam-app<appid>-*.scope`、cgroup v2。Steam、ダウンロード、アップデートは動作し続けます。オンラインゲームは切断されることがあります)。エージェントが凍結を確認している間 (`game-frozen`/`game-thawed`)、ウィンドウは暗くなり、“Game paused · Click to resume” カードとタイトルの “— paused” が表示されます。ウィンドウをクリックするとゲームが再開し、そのクリックはゲストに渡されません。クラッシュレポート (`--no-crash-reports`、[クラッシュレポート](privacy-and-updates.md#クラッシュレポート-sentry)を参照)、**Check for updates at startup** (デフォルトでオン、[アップデートの確認](privacy-and-updates.md#アップデートの確認)を参照)、フレーム統計のログ (`--perf-stats`)、**Use the Mac's keyboard layouts in Desktop Mode** (デフォルトでオン、[デスクトップモード](desktop-mode.md#デスクトップモード)を参照) | 起動時のフルスクリーン、**Use the Mac's time zone and clock format** (デフォルトでオン。[ビルドと実行](building.md#ビルドと実行)を参照) |
| Display | ゲストがウィンドウサイズに追従、ウィンドウ右上の Apple の Metal Performance HUD (Ctrl+Cmd+P、View → Show Metal Performance HUD)、**MetalFX super resolution** (デフォルトでオフ): ウィンドウのピクセル数がゲストより多いとき (Retina 画面、拡大縮小された、またはフルスクリーンのウィンドウでは 2 倍)、リニア / ニアレストの拡大の代わりに、Apple の MetalFX 空間アップスケーラーでゲストの画像をウィンドウのピクセルサイズに拡大します。ランチャー内でゲストのフレームに対して実行されるため、すべてのゲームと Steam の UI で動作します | 物理サイズの取得元 (ディスプレイから自動 / DPI / mm — `--dpi`、`--display-mm`)、リフレッシュレート (`--refresh`)、ウィンドウサイズ (`--display`): 1280 × 800 (Steam Deck) から 3840 × 2560 までの標準的な 16:10、16:9、21:9、3:2 の解像度 (ディスプレイに収まらないものには “larger than this screen” と表示され、ウィンドウは従来どおり縮小されます)、“Fit to screen” (ディスプレイに合う最大サイズ、起動のたびに再計算)、または “Custom…” (W × H のフィールド)。**Retina resolution** (任意、デフォルトでオフ): ゲストのディスプレイは、同じ EDID の物理サイズのまま画面のピクセル密度 (ウィンドウのポイント × 画面のバッキングスケール。起動時に取得し、どの辺も 8192 px を超えないようにスケールを下げます) になります。そのため SteamOS は UI を同じサイズまで拡大し、文字がくっきり表示されます。ただしゲームは 4 倍のピクセルを描画し、各フレームのコピーも 4 倍の大きさになります。代わりにおすすめの設定: Retina resolution をオフ + MetalFX super resolution (Retina 画面では 2 倍のアップスケール) |
| Mouse | ゲーム内での自動キャプチャ、ゲームの一覧 (`appmanifest_<appid>.acf` からの名前、Default/Auto/Off、削除) | **SteamOS cursor size** (SteamOS のカーソルサイズ): Small (24 × 24 px)、Medium (48 × 48 px)、Default、Large、Extra large。後ろの 3 つはゲストの解像度に応じて拡大縮小されます。Small または Medium が利用できない場合、SteamOS は Default を使います。 |
| Controller | 仮想パッドを操作する物理コントローラー (GameController) (最初に接続されたもの、または選択したもの)、SteamOS にパッドを渡すかどうかと何として見せるか (`--no-gamepad`、`--pad`、[コントローラー](controllers.md#コントローラー)を参照)、DualSense をそのままパススルーするかどうか、追加のコントローラーをプレイヤー 2–4 にするかどうか、A/B と X/Y の入れ替え、スティックのデッドゾーン、ライブ入力テスト | — |
| Sound | 出力デバイス (System default は macOS に追従、または特定の CoreAudio デバイス)、音量/ミュート、Low/Normal/Safe のバッファ — `krun_snd_control_set_*` 経由 (`dlsym` で検索します。これらの機能がないビルドではフィールドが無効になり、説明が表示されます) | サウンド (`--no-sound`) |
| Games | **Share game statistics** (同意するまでオフ、[ゲーム統計](privacy-and-updates.md#ゲーム統計)を参照)、既知のゲームとセッションが記録されたゲーム: ゲームごとのプロファイル (グラフィックス、Vulkan ドライバー、起動オプション。後述)、セッション、プレイ時間、前回のセッションの FPS / 1% low / ゲームのメモリ / Vulkan ドライバー、任意の評価 (Runs well / Playable with issues / Starts, but unplayable / Does not start)、ゲームごとの **Share** スイッチ | プロファイルによっては Steam または VM の再起動が必要です (後述) |
| Shaders | KosmicKrisp のコンパイル進捗表示、キャッシュのサイズと使用量。**Clear** はそのゲームが最後に使用したシェーダーを、**Clear Shader Cache…** はすべての項目を削除します。失敗した場合は、他のランチャーの書き込みが終わってから再試行してください。 | **Compile shaders without stopping the game** |
| Advanced | — | vCPU (`--cpus`)、RAM (`--mem`)、SSH の有効/無効 + ポート (`--ssh-port`、`--no-ssh`) と生成されたパスワード、ネットワーク (`--no-net`)、ディスクイメージ (`--disk`)、Create New Disk…、Steam クライアント (`--steam-client`、[Steam クライアント](using.md#steam-クライアント)を参照)、Vulkan ドライバー (`--vulkan-driver`、[Vulkan ドライバー](vulkan-drivers.md#vulkan-ドライバー)を参照)、Allow DXMT (D3D11 on the Mac's Metal)、実験的機能 (`--wmtr-lib`、`--no-wmtr`、[Vulkan ドライバー](vulkan-drivers.md#vulkan-ドライバー)を参照)、共有フォルダー + SteamOS 内のマウントポイント + Steam ライブラリとしての使用 (`--share`、`--share-mount`、`--no-share`、`--share-library`、`--no-share-library`、[共有フォルダー](clipboard-and-shared-folder.md#共有フォルダー)を参照) |

**Display → Use the area behind the notch in full screen** (デフォルトでオフ) の変更は、次に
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

**VM の RAM とグラフィックスは Mac のメモリを共有します。** VM の RAM を自動にした場合は物理 RAM の半分
(4–16 GiB) です。ランチャーは起動のたびに、macOS、他のアプリ、ドライバーのオーバーヘッド用に、少なくとも 3 GiB またはホスト RAM の 4 分の 1 を
確保します。残りが GPU の予算 (256 MiB–16 GiB、
256 MiB 単位で切り捨て) です。16 GiB の Mac では、VM 8 GiB + GPU 4 GiB + 予備 4 GiB になります。
VM をカスタムで 9 GiB にすると、グラフィックスには 3 GiB が残ります。Settings → Advanced には両方の割り当てが表示され、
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

**Mac 自体のディスクがいっぱいになると、SteamOS で書き込みエラーが発生し**、セーブデータやダウンロードが失われることが
あります。SteamOS があるディスクの空きが 5 GB を下回るとランチャーがカードを表示し、1 GB を下回ると再び表示します。
macOS が自動的に解放できる領域は空きとして数えます。

**ゲーム用の空き容量を増やす:** Mac の空き容量が自動的に SteamOS 内の空き容量になるわけではありません。
home の容量はディスク作成時に固定されます。**Settings → Advanced → Grow Disk…** で、
ディスクを作り直したりゲームを削除したりせずに容量を増やせます (拡大のみ、最大 4096 GiB)。実行中のディスクでは、
**Grow and Restart** が SteamOS を通常どおりシャットダウンし、VM の停止中にディスクの排他ロックを取得して、
イメージを拡大してから再び起動します。SteamOS は使用前に、最後の home パーティションを
`systemd-repart` で拡大し、続いてその ext4 ファイルシステムを `x-systemd.growfs` で拡大します。他のランチャーも
停止しておく必要があります。サスペンド中の VM もディスクを保持しています。APFS / Mac OS 拡張では、追加した領域は
SteamOS が書き込んだ分だけ消費されます。exFAT は追加した容量全体をすぐに割り当てるため、拡大の前に
空き容量をチェックします。SteamOS を停止した状態でターミナルから:
`work/out/steamac-vm --grow-disk /path/to/steamos.img --home-gib 128`。

**home の容量を減らす:** **Settings → Advanced → Shrink Disk…** で、データが収まる範囲で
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
**Settings → Advanced → Reclaim Disk Space…** (SteamOS の実行中) は、ゲストに `/home` (マウントされていれば `/var` も) の `fstrim`
を依頼します。virtio-blk の DISCARD が Mac のイメージに穴を開けます。容量は
変わりません — 割り当てサイズが減るのは**イメージが APFS 上にある場合だけ**です。HFS+ と exFAT では
この方法で容量を取り戻せません。ランチャーは開始前にボリュームをチェックします。APFS のクローンやスナップショットが
解放されたブロックを保持することがあるため、Mac の空き容量が同じだけ増えるとは限りません。
Shrink Disk は home の容量を減らします。Reclaim Disk Space は容量を変えず、イメージ内の未使用領域を解放します。

テスト用: `STEAMAC_DEFAULTS_DOMAIN=<domain>` は設定のドメインを置き換えます。`--selftest-settings
--selftest-out DIR` は VM なしでウィンドウを開き、各タブの PNG を書き出します。`--control-fifo` には
`settings TAB`、`settings-dump PNG`、`set KEY VALUE` (ウィンドウからの操作と同じ)、`restart` があります。

### GPTK

**Settings → Advanced → Allow GPTK** は既定で無効の実験的機能です。SteamOS から Mac のユーザー権限で
動作するプロセスに描画コマンドを送るため、信頼できる VM だけで有効にしてください。

1. Mac に Rosetta、SteamOS に **Proton 11.0 (ARM64)** をインストールします。
   [Apple Game Porting Toolkit](https://developer.apple.com/games/game-porting-toolkit/) の `D3DMetal.framework`
   を Mac に保存します。アプリに含まれるのはアダプターだけで、Apple のフレームワークは含まれません。
2. **Allow GPTK** をオンにし、フレームワークを選択して VM を再起動します。移動後は **Choose Framework…** で選び直します。
3. GPTK は別の Proton プレフィックスを使うので、ローカルのセーブデータをバックアップします。Steam で D3D11 または
   D3D12 ゲームの **プロパティ → 互換性** から **SteamMac D3DMetal** を指定します。他のゲームの設定は変わりません。
   D3D10 には標準の Proton を使ってください。

戻すには Steam の指定を解除します。GPTK をオフにして VM を再起動すると、選択を残しても標準の Proton と元の
プレフィックスが使われます。フレームワークが見つからない場合や起動時の準備に失敗した場合も同様です。
`--gptk /path/to/D3DMetal.framework` と `--no-gptk` は今回の起動だけに適用されます。

### ゲームごとのプロファイル

**Settings → Games** は、マウスの自動キャプチャとは別に、Steam の app id ごとにプロファイルを保存します:
**Graphics** — Default (= Vulkan) / Vulkan / DXMT、**Vulkan driver** — Default (グローバルのドライバー) /
KosmicKrisp / MoltenVK (利用可能なドライバーだけが表示されます)、**Launch options** — `%command%` の前に置かれる、
スペース区切りの `NAME=value` の語で、任意のシェルコマンドではありません。文字列全体は
256 文字までです。名前はプレフィックス `VKD3D_`、`DXVK_`、`PROTON_`、`WINE_`、`MESA_`、
`RADV_`、`VK_`、`DXMT_`、`MTL_`、`STEAMAC_` のいずれかに、0 文字以上の `[A-Z0-9_]` が続く形式です。
値は `[A-Za-z0-9_.,:;+-]*` に一致する必要があります (空も可)。代入は名前順に並べ替えられ、名前が重複した場合は
最後のものが優先されます。無効な入力はエラーとともに表示されたままになり、保存も送信もされません。空のフィールドは
プロファイルが何も上書きしないことを意味します (強制された値のように見えた `VKD3D_CONFIG=dxr` の例は、
フィールドに表示されなくなりました。STEAMAC-8X)。Metal Performance HUD に表示されるのは Mac の drawable のサイズで、
ゲームのレンダリング解像度とは異なる場合があります。

**Settings → Games** を開くだけでは、推奨プロファイルは取得されません。
**Get Recommendation** または **Retry** を押すと、**Share game statistics** の設定にかかわらず、
ゲームの Steam App ID と、この Mac の RAM 容量、GPU コア数、パフォーマンスコア数が統計サービスに送信されます。
サービスはこれらを **My Mac** の上限として使い、この Mac 以下の性能の Mac のプロファイルを探します。構成は
`(runs well + 0.5 × playable with issues) / all ratings` で順位付けされ、次に起動の成功率が高く、
早期終了が少ないものが優先されます。少なくとも 2 つの異なるインストールが必要です (詳細は[ゲーム統計](privacy-and-updates.md#ゲーム統計)を参照)。
該当するプロファイルは **Recommended: … — Apply** と表示され、**Apply** を押したときだけ適用されます。

DXMT には **Settings → Advanced → Allow DXMT (D3D11 on the Mac's Metal)** と、その許可を付けた
VM の起動が必要です。オフの間、DXMT のプロファイルは無効として表示され、既存のセキュリティ警告とともに
**Allow DXMT…** が表示されます。Vulkan のみで起動した VM では、DXMT の互換ツールを選択できません。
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

Steam の起動時、プロファイルの起動用の語は `steam-title-defaults` の組み込みエントリーを上書きします。プロファイルに
`env` がない場合、Dragon's Dogma 2 は Venus の機能に依存するデフォルトを維持します。所有権は変わりません:
後から Steam でユーザーが編集したものが優先されます。steamac が管理する語を置き換えたり削除したりしても
古い代入が積み重なることはなく、削除すると以前の起動オプションに戻ります。
