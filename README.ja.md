[English](README.md) | **日本語**

# jind-ai-notifier

[jind-ai](https://github.com/takaaki-s/jind-ai)（`jin`）の通知プラグインです。
同時に、jind-ai のプラグイン機構の公式 example も兼ねています — マニフェスト 1
本、シェルスクリプト 1 本、ビルド不要です。

## できること

- **セッションごとに未対応の通知を最新 1 件だけ**保持します。同じセッションに新し
  い通知が来ると古いものを上書きし、履歴は溜め込みません。
- ストックする種別は **タスク完了**（done）と **許可要求**（permission）の 2 つだ
  けです。エラーは対象外です。
- セッションが **thinking**（誰かが対応中）に戻ると、そのエントリを自動的に消化し
  ます — 一覧の意味は常に「まだ人の対応を待っているセッション」です。
- キーバインドで **未対応セッションの一覧** を tmux ポップアップに表示します。選択
  するとそのセッションへ切り替わり、エントリが消化されます。一覧を眺めただけでは何
  も消えません。
- 各イベントでは **デスクトップ通知** も発行します。クリックするとそのセッションへ
  直接切り替わります。
- 各イベントで **通知音** も鳴らします。既定ではシステム標準の音を鳴らし、off に
  したり任意の音声ファイルを指定したりできます（[通知音](#通知音)を参照）。

## 必要要件

- **jin（jind-ai）** — マニフェストは `schema_version: 2` で、内部
  イベントリスナーをパレットから隠すために `actions[].listener` を利用
  します。加えて `jin pane popup --here`、`jin session focus`、
  `JIN_NOTIFY_KIND` / caller-tmux 環境変数に依存します。
- **bash 4+**
- **Linux**: クリックでの切り替えには、`notify-send` と **action 対応の** 通知
  デーモン（dunst / mako / GNOME Shell など）が必要です。

ストックファイルへの書き込みはどのプラットフォームでも直列化されます。追加で
インストールするものはありません（[状態 / ファイル](#状態--ファイル)を参照）。

任意:

- **fzf** — より快適な、絞り込み可能な一覧 UI になります。なければポップアップは番
  号入力にフォールバックします。
- **macOS**: `terminal-notifier` — クリックでの切り替えを有効にします（best-effort）。
  なくても通常の通知は表示されます。
- **音声プレイヤー** — 通知音の再生に使います。`PATH` 上で最初に見つかった
  `afplay` / `paplay` / `pw-play` / `ffplay` / `play`（sox）/ `aplay`（WAV のみ）
  を使用します。1 つも無ければログを 1 行出して無音のまま続行します。音声デバイス
  自体が無いヘッドレスなホストでは、`sound_command` で音を出せるマシンへ届けられま
  す — [通知音](#通知音)を参照。

## インストール

jin プラグインレジストリ経由（レジストリエントリの SHA でピン留めされます）:

```bash
jin plugin install jind-ai-notifier
```

または git URL 指定で直接:

```bash
jin plugin install github.com/takaaki-s/jind-ai-notifier
```

いずれの経路でも、jind-ai はプラグインをマニフェストの `name:` フィールドが示す
ディレクトリ — `jind-ai-notifier` — の下にインストールし、この名前がそのまま
`jin plugin run` に渡す動詞にもなります。以下のコマンドはすべて
`jind-ai-notifier` を使います（例: `jin plugin run jind-ai-notifier`）。

開発時は、ローカルの作業ディレクトリをシンボリックリンクで配置します:

```bash
jin plugin install --link .
```

## 使い方

このプラグインはマニフェストで 2 つの action を宣言しています:

| Action | 発火契機 | 動作 |
|--------|----------|------|
| `list` (default) | 手動 (`jin plugin run jind-ai-notifier` / パレット / キーバインド) | 未対応セッション一覧のポップアップを開く |
| `listen` | `status_changed` イベント（自動、`listener: true` でパレット非表示） | ストックファイルの更新とデスクトップ通知の発行 |

スクリプトには 3 つ目の動詞 `sound-test` もありますが、これは意図的に action
**ではありません** — マニフェストに載っていないので、パレットにも出ずポップアップも
開きません。シェルから手で実行します。[音は鳴っているのか？](#音は鳴っているのか)
を参照してください。

インストール後、プラグインが有効なら `listen` action が自動的にセッション
のステータス変化を購読し、デスクトップ通知は自動で出ます。ポップアップを
開くには `jin` の config にショートカットを宣言してください（`jin ui` が
自動で登録します）:

```yaml
# ~/.config/jind-ai/config.yaml
keybindings:
  plugins:
    jind-ai-notifier:
      actions:
        list:
          keys: ["M-n"]
```

`jin ui` を再起動して **Alt+N**（`M-n`）を押すとポップアップが開きます。
このバインドは外側 tmux の **root** バインディングとして登録されるため、
TUI・エージェントペインなど `jin ui` セッション内のどのペインにフォーカス
があっても発火します。

ポップアップの操作:

- **enter** — 選択したセッションへ切り替える（エントリを消化する）。
- **esc / q** — 何も変更せずに閉じる（fzf では `esc`、番号入力では `q`）。

fzf があれば一覧を絞り込み検索できます。なければ行番号を入力して enter を押します。

一覧の見方 — 1 行 = 1 セッション、新しい順:

- `✓ done`（緑） — タスク完了。行には最終アシスタントメッセージの断片も表示されます。
- `⏸ wait`（黄） — 許可待ち。

削除・kill 済みのセッションは、一覧を開いた時点で自動的に取り除かれます。デスクトッ
プ通知をクリックすると、ポップアップを開かずにそのセッションへ直接切り替わります。

## カスタマイズ

### 通知音

2 種別とも通知音を鳴らします。設定はこのプラグイン専用の config ファイルに書きます
— プラグインプロセスは許可リスト環境で動き、ユーザーのシェルの環境変数は一切渡らな
いため、環境変数は設定手段になりません:

```
~/.config/jind-ai-notifier/config
```

```ini
# on | off — 既定: on。以下すべての総合スイッチです。
sound = on

# 鳴らす音。既定は以下のうち最初に読めたもの:
#   /usr/share/sounds/freedesktop/stereo/{complete,message,bell}.oga
#   /System/Library/Sounds/Glass.aiff
# 先頭の ~/ は展開されます。
sound_file = ~/sounds/ding.oga

# 脱出口: 内蔵プレイヤーの代わりにこれを実行します（後述）。
# sound_command = ...
```

このファイルは任意です — 書かなければシステム標準の音が鳴ります。書式は `key =
value` の行で、`#` は行頭コメント専用（したがってパスやコマンド中の `#` は壊れませ
ん）、値をクォートで囲めば前後の空白を保持できます。未知のキーや不正な値はプラグイ
ンログに報告してスキップするだけで、dispatch を止めることはありません。

鳴らす音が無い（`sound_file` 未設定かつシステム標準音も見つからない）場合も、鳴らす
手段が無い（`PATH` に音声プレイヤーが無い）場合もエラーにはしません — ログを 1 行出
し、そのままデスクトップ通知へ進みます。

#### 音は鳴っているのか？

上に挙げた失敗はすべて意図的な「黙って何もしない」です。プレイヤーは detach される
ので終了ステータスすら捨てられ、唯一残る 1 行のログもユーザーではなくプラグインログ
へ向かいます。結果として、`sound_file` のタイプミスも、ミュートされたミキサーも、
完璧に正しい設定も見分けがつきません — どれも「何も聞こえない」からです。ならば直接
訊けばよい。シェルから:

```bash
~/.local/share/jind-ai/plugins/jind-ai-notifier/notifier.sh sound-test
```

設定が何に解決されたかを報告し、続けて **フォアグラウンドで** 再生します。
プレイヤーが非 0 で終了すればそう表示されます:

```
notifier: sound self-test

  config         ~/.config/jind-ai-notifier/config
  sound          on
  sound_file     ~/sounds/ding.oga (from config)
  player         paplay ~/sounds/ding.oga

playing in the foreground (a real dispatch detaches it)...

The player exited 0.
If you heard nothing, the config is fine and the fault is downstream —
mixer, output device, or volume.
```

実際の通知とまったく同じ経路を通るので、`sound_command` も実行されます — こちらは
同期実行で、出力も表示します。音の経路が明確に壊れている場合は非 0 で終了するため、
目視だけでなくスクリプトからも使えます。

`jin plugin run` の形式もパレットの項目もありません。`sound-test` はマニフェストの
`actions[]` に載っていないからです。診断とは、シェルを開いた状態で意図して一度だけ
手を伸ばすものです — ポップアップは開いた理由であるレポートごと閉じてしまいますし、
パレット項目はそのために全員の action 一覧を 1 行分恒久的に消費します。

その代わり、`JIN_TMUX_PANE_ID` を読む `sound_command`（[ターミナルベル](#カスタム
コマンドsound_command)のレシピがそうです）はここでは空を掴みます。あなたのシェルは
プラグインの dispatch ではないからです。それを試すときは自分で渡してください:

```bash
JIN_TMUX_PANE_ID=$(tmux -L jin display -p '#{pane_id}') \
  ~/.local/share/jind-ai/plugins/jind-ai-notifier/notifier.sh sound-test
```

過去の dispatch が何を言っていたかは、これまで通りプラグインログに残っています:

```bash
tail ~/.local/state/jind-ai/plugin-logs/jind-ai-notifier.log
```

#### カスタムコマンド（`sound_command`）

ローカルでファイルを再生する方式が成立するのは、`jin` が動いているマシンと自分が座っ
ているマシンが同じときだけです。ssh 越しではたいてい違います — スピーカーは接続の向
こう側にあり、そこへ到達する手段は人によって異なります（ncat のリスナー、ssh コール
バック、webhook、ターミナルベル）。そこで推測するのをやめ、`sound_command` で通知を
自前のシェルスニペットに引き渡せるようにしました。設定されている場合、内蔵のファイ
ル／プレイヤー経路は完全にスキップされます。

スニペットは `bash -c` で実行され、環境変数として通知内容が渡ります。加えてプラグイ
ン実行が元々持つ `JIN_*`（`JIN_SESSION_ID` / `JIN_TMUX_PANE_ID` / `JIN_BIN` など）も
そのまま使えます:

| 変数 | 値 |
|------|-----|
| `NOTIFIER_KIND` | `task-complete` または `permission` |
| `NOTIFIER_NAME` | セッションの説明 |
| `NOTIFIER_SUMMARY` | 最終アシスタントメッセージの断片（`permission` では空） |
| `NOTIFIER_SOUND_FILE` | 解決済みの `sound_file` / 既定音。無ければ空 |

**ターミナルベル** — セッションのペインに BEL を書き込むと、ssh の手元側の端末が鳴ら
します。jin ホスト側に音声スタックは一切不要です:

```ini
sound_command = t=$(tmux -L jin display -p -t "$JIN_TMUX_PANE_ID" '#{pane_tty}') && [ -n "$t" ] && printf '\a' > "$t"
```

（tmux 側が `visual-bell off` であること、端末エミュレータ側で audible bell が有効で
あることが条件です — 既定で無効な端末が多いので注意。）

`-n "$t"` のガードは飾りではありません。ペインが既に無い場合 — 完了直後に kill された
セッションなど — `tmux display -p` は何も出力せず exit 0 を返すため、ガード無しの形だ
と空のファイル名へリダイレクトし、プラグインログに
`bash: line 1: : No such file or directory` が残ります。

**スピーカーのあるマシンでリスナーを待ち受ける** — 手元側で起動しておき:

```bash
ncat -lk 7777 --sh-exec 'paplay ~/sounds/ding.oga'   # macOS なら afplay
```

jin ホスト側から叩きます:

```ini
sound_command = printf '%s\n' "$NOTIFIER_KIND" | ncat -w1 --send-only 192.168.1.10 7777
```

手元のマシンに外から到達できない場合（ノート PC、NAT 配下）は、接続時にポートを転送
して — `ssh -R 7777:localhost:7777 jin-host` — 送り先を `localhost 7777` にします。

**ssh コールバック** — リスナー不要ですが、逆方向にログインできる鍵が必要です:

```ini
sound_command = ssh -o BatchMode=yes desktop 'paplay ~/sounds/ding.oga'
```

注意点:

- `sound = off` はカスタムコマンドも止めます — 総合スイッチです。
- コマンドは detached で起動します。デスクトップ通知を遅らせることはなく、ハングし
  たスニペットは manifest のタイムアウト（90 秒）で実行ごと回収されます。
- stdout は捨て、stderr はプラグインログに残ります — 挙動がおかしいときはそこを見て
  ください。
- 自分の権限で実行されます。config ファイルは自分だけが書ける状態にしておくこと。

### ポップアップサイズ

このプラグインは `jind-ai-plugin.yaml` で `popup: { width: 70, height: 60 }` を宣言
しており、デフォルトでは端末の 70% × 60% を占めます。異なるサイズにしたい場合は
`jin` の config で `popups.plugins.jind-ai-notifier` に上書きを書いてください（各値は端末に
対する 1–100 のパーセント）:

```yaml
# ~/.config/jind-ai/config.yaml
popups:
  plugins:
    jind-ai-notifier:
      width: 80
      height: 50
```

ユーザ config が manifest のデフォルトよりも優先されます。解決チェーンの詳細は
jin の [Popup Sizes ガイド](https://github.com/takaaki-s/jind-ai/blob/main/docs/tui-guide.md#popup-sizes)
を参照。

## 状態 / ファイル

ストックの置き場所:

```
~/.local/state/jind-ai-notifier/stock.tsv
```

（パスは固定です: プラグインプロセスは `XDG_STATE_HOME` を剥がした許可リスト環境で
実行されます。）中身は 1 行 = 1 セッションの素の TSV です。すべて消したい場合は削除
するだけで構いません — 次のイベントで再生成されます:

```bash
rm ~/.local/state/jind-ai-notifier/stock.tsv
```

### ロック

セッションは互いに独立して終了するため、2 つの実行が同時にストックを更新すること
があります。`stock_upsert` は read-modify-write なので、直列化しなければ 2 件のうち
1 件が黙って消えます。そこで書き込み側はストックの隣にある排他ロックを取ります。
実装はマシンが対応している方の層が選ばれます:

| 層 | ロック | 使われる条件 |
|----|--------|--------------|
| `flock(1)` | `stock.lock` | コマンドが存在するとき — Linux 全般、および Homebrew の `flock` / `util-linux` を入れた macOS（keg-only のパスも探すので `PATH` に無くて構いません） |
| `mkdir(2)` | `stock.lock.d` | `flock` が無いとき — 素の macOS。`mkdir` はあらゆる POSIX ファイルシステムでアトミックであり、排他ロックに必要なのはそれだけです |

どちらも 5 秒で諦め、プラグインのタイムアウトを食い潰すより更新をスキップします。
追加インストールは不要で、正常系では何もログしません — 自分のポップアップにロック
の話を書き散らす notifier は、黙っている notifier より悪いからです。

`mkdir` ロックを保持したまま kill された実行はディレクトリを残します。次の実行が
「生きているプロセスが誰も名乗り出ていない」ことを検出し、まず 5 秒待ち切ってから
1 度だけ回収します — 単に遅いだけの保持者を壊すことはありません。手で消したい場合:

```bash
rm -rf ~/.local/state/jind-ai-notifier/stock.lock.d
```

## example として

このリポジトリは jind-ai のプラグイン機構のリファレンス example です。すべては
[`notifier.sh`](notifier.sh) に収まっています。自分のプラグインに取り入れる価値のあ
る作法をいくつか挙げます:

- **2 action、1 スクリプト — argv で dispatch。** ユーザー向け action と
  event listener を `actions[]` に並べ、同じスクリプトを別 argv 動詞で
  呼び出します。`main()` は `$1` に対する平坦な `case` になり、共通
  ヘルパー（ロック / ストック I/O / サニタイズ）を `notify.sh` /
  `list.sh` に分割せずに 1 ファイルに集約できます。動詞ごとの動作は
  「使い方」の表を参照。
- **ポップアップは `JIN_*` を継承しない。** tmux はポップアッププロセスを新規に起動
  するため、`mode_action` は必要な値をすべてコマンドラインで渡します: env 代入プレ
  フィックス（`env JIN_BIN=... JIN_SOCKET=...`）と、内側コマンド全体を **単一トーク
  ン** にまとめる `printf '%q '` です — `jin pane popup -- ...` は末尾引数を空白で再
  結合するため、そのままではパスが壊れます。
- **jin へは常に `"${JIN_BIN:-jin}"` で呼び戻す。** `PATH` 上の `jin` は、dispatch
  したデーモンより古い可能性があります（`JIN` はスクリプト冒頭で一度だけ解決します）。
- **あらゆる場所で fail-open。** 5 秒以内に取れなかったロック（`with_lock`）、存在し
  ない `notify-send`（`desktop_notify`）、死んだセッション — いずれも stderr にログ
  して 0 を返します。通知 1 件のためにセッションのステータスパイプラインを止める価値
  はありません。
- **ユーザー設定は自前の config ファイルで持つ。** プラグイン実行は許可リスト環境
  （`PATH`/`HOME`/`USER`/`SHELL`/`LANG`/`TERM`/`LC_*`）を継承するだけで、ユーザーの
  シェルの環境変数は一切渡りません。つまり環境変数は設定手段になりません —
  `~/.config/<plugin>/config` を自分で読み（`load_config`）、パースエラーはすべて
  fail-open にします。config のタイプミスでセッションのステータスパイプラインを止め
  てはいけません。`play_sound` が `XDG_RUNTIME_DIR` を再構築しているのも同じ許可リス
  トが理由です — これが無いと PulseAudio / PipeWire クライアントはソケットを見つけら
  れず、黙って無音になります。
- **状態はプラグインディレクトリの外に置く。** プラグインディレクトリではなく
  `~/.local/state/...` です: `jin plugin update` はディレクトリを丸ごと差し替えます
  し、そもそもプラグインの許可リスト環境は `XDG_STATE_HOME` を剥がします
  （`STATE_DIR` の上のコメントを参照）。
- **「静けさ」を見る手段を同梱する。ただし、すべてが action であるべきではない。**
  音の経路はすべて fail-open かつ detach で、それは dispatch としては正しいが
  ユーザーには何の役にも立ちません — パスのタイプミスもミュートされたミキサーも
  「何も起きない」という同じ顔で現れます。そこで `sound-test` を同梱しました。設定の
  優先順位は本番とまったく同じ経路を辿りつつ、解決結果を逐一報告し、プレイヤーを
  フォアグラウンドで実行します。置き場所に注目してください: `main()` はこの動詞を
  処理しますが、`actions[]` は宣言していません。`actions[]` は **パレットとの契約**
  であって、スクリプトにできることの目録ではありません — 年に一度手を伸ばすかどうか
  の診断は、全員の action 一覧に恒久的な 1 行を占める資格を持ちませんし、ポップアップ
  は開いた理由であるレポートごと閉じてしまいます。動詞をマニフェストから外すことは、
  漏れではなく、あなたに与えられた設計上の選択肢です。
- **ロックは移植可能に書く。さもないと Linux 専用のつもりが macOS ではデータ競合に
  なる。** `flock(1)` は util-linux 同梱なので素の macOS には単に存在しません。そこで
  ロックなしに続行するのは fail-open ではありません — `stock_upsert` は
  read-modify-write なので、2 セッションが同時に終わると 2 件のうち 1 件が落ちます。
  `with_lock` は代わりに `mkdir` ロックへフォールバックします。`mkdir(2)` はあらゆる
  POSIX ファイルシステムでアトミックです（[ロック](#ロック)を参照）。この教訓は一般化
  できます: 「見つからないがこのまま続行する」と stderr へ書く前に、その stderr を
  *誰か* が読んでいるのか、そして続行の代償が実際に何なのかを詰めることです。

## 開発

テストは bats-core と shellcheck を使います。テストフレームワークは必要時に vendoring
します（CI と開発者が clone するもので、コミットはしません）。

```bash
# lint
shellcheck notifier.sh test/stubs/jin

# テスト: bats-core を一度 clone してから実行
git clone --depth 1 https://github.com/bats-core/bats-core.git test/lib/bats-core
test/lib/bats-core/bin/bats test
```

テストは `JIN_BIN` をスタブ（`test/stubs/jin`）に向けるため、リスナー / 消化のフロー
全体をデーモンなしで実行できます — これ自体が `"${JIN_BIN:-jin}"` 契約の実演になって
います。CI（[`.github/workflows/ci.yml`](.github/workflows/ci.yml)）は ubuntu-latest
上でこの 2 ステップをそのまま実行します。

## ライセンス

MIT。[LICENSE](LICENSE) を参照してください。
