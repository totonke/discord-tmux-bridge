# discord-tmux-bridge

スマホや PC の **Discord から、自宅 Mac の上で動く CLI AI に指示を出し、返事も Discord で受け取る**ための小さなブリッジです。

- Discord に「AI 専用の部屋」を作り、そこに**普通にメッセージを書くだけ**で AI に届きます（宛名やコマンド不要）
- AI の返事は自動で**同じ部屋に投稿**されます
- AI 本体はあなたの Mac の中で動いているので、**ファイルの読み書きなど CLI AI の機能が全部使えます**（web チャット版との最大の違い）
- 外出先からの日常運用は **Discord だけで完結**します。ターミナルや SSH の知識は、セットアップ時（Mac の前で一度だけ）とトラブル調査のとき以外は不要です

```
[スマホ/PC の Discord]
   AI 部屋 A ──┐                              ┌─→ tmux セッション A（CLI AI）
              ├─ discord_bridge.sh（常駐）────┤
   AI 部屋 B ──┘  5 秒ごとに新着を確認        └─→ tmux セッション B（CLI AI）
      ↑                                                  │ AI が作業・応答
      └─ webhook ← discord_ai_reply_notifier.sh ← reply_capture.sh（返事を検出）
```

## はじめて向けミニ用語集

- **CLI AI**：ターミナル（黒い画面）の中で動く AI アシスタント。Claude Code・Codex CLI・Gemini CLI・Antigravity など。web のチャットと違い、**あなたの PC のファイルを直接読み書きして作業できる**
- **tmux（ティーマックス）**：ターミナルの画面を裏で持ち続けてくれる道具。これのおかげで「ターミナルを閉じても AI が動き続ける」が実現できる
- **bot と webhook**：bot ＝ Discord の部屋を読み書きできるプログラムの身分証。webhook ＝「この部屋に投稿できる専用の投函口 URL」。**ID は秘密ではないが、トークンと webhook URL は秘密**
- **launchd（ローンチディー）**：macOS 標準の常駐プログラム管理。Mac を再起動してもブリッジが自動で立ち上がる

## 必要なもの

1. **つけっぱなしにできる Mac** 1 台（Mac mini など。このブリッジは macOS 専用です）
2. **Homebrew** と、`brew install tmux jq`（curl は macOS 標準）
3. **使いたい CLI AI** が導入済みで、ターミナルからコマンド 1 語（例: `claude` / `codex` / `agy`）で起動できること
4. **Discord アカウント**（スマホアプリも入れておくと便利）

## セットアップ

### 1. Discord 側の準備（ブラウザでの操作）

1. **自分専用のサーバー**を作る（既存でも可。他人がいないサーバー推奨）
2. **AI 用の部屋（テキストチャンネル）**を AI ごとに 1 つ作る（例: `#agy` `#codex`）
3. **bot を作る**: [Discord Developer Portal](https://discord.com/developers/applications) → New Application → 名前を付ける → 左メニュー **Bot** → **Reset Token** → 表示されたトークンを控える（**これが秘密のトークン**。一度しか表示されない）
4. 同じ Bot ページで **MESSAGE CONTENT INTENT を ON**（OFF だとメッセージ本文が bot に見えない）
5. **bot をサーバーに招待**: 左メニュー OAuth2 → URL Generator → SCOPES で `bot` にチェック → BOT PERMISSIONS で **View Channels / Send Messages / Read Message History / Add Reactions** の 4 つだけチェック → 生成された URL をブラウザで開いて自分のサーバーを選ぶ
6. **開発者モードを ON**: Discord アプリの設定 → 詳細設定 → 開発者モード。これで右クリックから ID をコピーできるようになる
7. **返事用の webhook を作る**: AI 部屋の ⚙️（チャンネルの編集）→ 連携サービス → ウェブフック → 新規作成 → 「ウェブフック URL をコピー」

**bot まわりの注意（作る前に読んでください）**

- **bot は各自で作ります**。ほかの人と bot やトークンを共有しないでください。トークンを持つ人は、その bot が入っているサーバーを操作できます
- **Bot ページの「Public Bot」を OFF にする**。ON のままだと、招待 URL を知った他人が、あなたの bot を別のサーバーに入れられます
- **使うのは bot のトークンだけ**です。自分の Discord アカウントのトークンで自動化すること（セルフボット）は Discord の規約違反で、アカウント停止の対象になります
- **トークンを再発行（Reset Token）すると、古いトークンはすぐ使えなくなります**。ブリッジは `API エラー HTTP 401` で止まります。再発行したら `~/.llm-secrets/discord_bridge.conf` の `BRIDGE_BOT_TOKEN` を書き換えて、常駐を再起動します（`launchctl kickstart -k gui/$(id -u)/com.user.<ラベル>`）
- **トークンと webhook URL は、人に送らない・チャットに貼らない・AI にも貼らない**。漏れたら、すぐ Reset Token（webhook は作り直し）
- MESSAGE CONTENT INTENT は「特権インテント」ですが、**100 サーバー未満の bot なら審査なし**で ON にできます（個人利用はこの範囲です）
- 権限は上の 4 つだけにします。管理者権限は付けません（理由は「セキュリティ設計」を参照）

### 2. Mac 側の導入

```bash
git clone <このリポジトリの URL> ~/Developer/discord-tmux-bridge
cd ~/Developer/discord-tmux-bridge
./install.sh
```

1 回目の `./install.sh` は、設定ファイルの雛形を `~/.llm-secrets/discord_bridge.conf` に置いて終わります。エディタで開き、控えておいた **トークン・自分のユーザー ID・部屋の定義** を記入してください：

```bash
nano ~/.llm-secrets/discord_bridge.conf
```

```bash
BRIDGE_BOT_TOKEN="（bot のトークン）"
BRIDGE_ALLOWED_USER_ID="（自分のユーザー ID。自分のアイコン右クリック → ユーザーIDをコピー）"
BRIDGE_ROOMS="agy=（#agy のチャンネルID） codex=（#codex のチャンネルID）"
```

webhook URL は部屋ごとにファイルで置きます（AI 名を合わせる）：

```bash
pbpaste > ~/.llm-secrets/discord_webhook_ai_reply_agy.txt   # コピー直後に実行
chmod 600 ~/.llm-secrets/discord_webhook_ai_reply_agy.txt
```

記入できたらもう一度：

```bash
./install.sh
```

今度は launchd への常駐登録まで完走します。

### 3. 動作確認

AI の部屋に **`!status`** と書き込む → ✅ リアクションと「起動中/停止中」の返信が来れば成功。
「停止中」なら **`!restart`** でセッションを起動できます。あとは普通にメッセージを書けば AI に届きます。

## 使い方（日常）

**その AI の部屋に普通に書くだけ**。`!` 始まりだけ特別コマンド：

| 部屋に書くもの | 動作 |
|---|---|
| 普通の文章 | そのまま AI に入力される（複数行 OK） |
| 画像・ファイルを添付 | ローカルにダウンロードされ `[添付: /path/to/file]` の形で AI に通知される |
| `!restart` | セッション再作成＝**新しい会話**（未起動なら起動。遠隔クリア） |
| `!status` | 起動中/停止中＋最終キャプチャ時刻を返信 |
| `!esc` | Escape キー送信（実行中の作業を中断） |
| `!enter` | Enter キーのみ送信（確認プロンプトに OK） |
| `!preamble` | プリアンブル注入の現在の状態（ON/OFF・注入方式・ファイルパス・サイズ）を確認 |
| `!preamble on` | プリアンブル注入を**有効化**（注入タイミングは方式で決まる。下の「ルール注入（プリアンブル）」参照） |
| `!preamble off` | プリアンブル注入を**無効化** |
| `!nightly` / `!nightly status` | **夜間自動リスタート**の状態を表示（全体 on/off・AI ごとのスイッチ／モード／tmux／予告・引き継ぎマーカー・直近の利用）。**マシン全体の設定**なのでどの部屋から叩いても同じ |
| `!nightly on` / `!nightly off` | 夜間自動リスタートの**全体スイッチ**を切り替える（`~/.claude/nightly_restart.conf` の `NIGHTLY_ENABLED` を書き換え、書けたことを読み戻して確認する。上書き前に `.bak` を 1 世代残す） |

リアクションの意味（形で区別）：📥 受信・処理中 ／ ✅ 処理完了 ／ ❌ エラー（理由は本文で届く） ／ ❓ 不明コマンド

⚠️ 注意：
- **部屋に書いた雑談も全部 AI に入力されます**（部屋そのものが宛名のため）。メモは別の部屋で
- AI 側に**無料枠・回数制限**がある場合、外から気軽に打てるぶん消費に注意
- プリアンブル注入が ON の場合、ルールファイルの内容がメッセージ冒頭に前置されます（既定の gap 方式では「1 時間以上空いた最初のメッセージ」だけ。ユーザー入力の長さ制限には含まれません）

## ルール注入（プリアンブル）

**長く動き続ける AI セッションでは、開始時に読んだルールファイル（AGENTS.md / GEMINI.md 等）が会話履歴の奥に流れて効きが弱くなります。** プリアンブルはその対策で、指定したテキストファイルをメッセージの前に自動で貼り直します。ブリッジ側の 1 機構なので **中の AI が何であっても効く**（フック機構を持たない AI・ローカル LLM を含む）のが特徴です。

- 内容は**短く**（目安 20 行・1.5KB 以内）。ルール全文でなく「最重要の数か条＋詳細ファイルへのポインタ」を書く（見本: `preamble.example.txt`）
- conf でファイルを指定（AI 別 `BRIDGE_PREAMBLE_<AI名>` → 無ければ共通 `BRIDGE_PREAMBLE`）し、部屋ごとに `!preamble on` で有効化
- 注入方式（`BRIDGE_PREAMBLE_MODE[_<AI名>]`）:
  - **gap（既定）**: 前回メッセージから閾値秒（`BRIDGE_PREAMBLE_GAP[_<AI名>]`・既定 3600）以上空いた**最初のメッセージにだけ**前置。毎回貼らないのは、圧縮コマンドを持たない AI で履歴肥大が蓄積するのを防ぐため
  - **always**: ON 中は毎メッセージ前置（ファイルをごく小さく保てるなら選択肢）
- 前置はユーザー入力の 4000 字上限チェックの**後**＝ルールの長さで入力可能量は減らない
- ⚠️ 小型のローカル LLM（数 B パラメータ級）では長い前置がかえって応答品質を下げることがある → OFF のままか 3 行程度に絞る

## 翻訳フォロワー（AI の英語投稿に日本語直訳 reply を付ける）

**バイリンガル運用（英語回答＋日本語直訳）を AI に両方書かせると出力トークンが約 2 倍になります。** 翻訳フォロワー（`scripts/translate_follower.sh`）はその対策で、AI には英語だけ書かせ、日本語直訳を無料の機械翻訳（translate-shell の `trans`）で生成して**元投稿への reply「📝 直訳：」として自動投稿**します。Discord に投稿されたものを見る独立プロセスなので、**bridge 経由の AI（webhook）にも Claude 公式プラグイン（bot）にも同じ 1 機構で効きます**。

- **既定では無効**です（conf に部屋を書くまで、何も訳しません）。書いた部屋は、既定で ON になります。部屋ごとに止めたいときは、その部屋で `!translate off` と打ちます（`!translate on` で戻る）
- 有効化: conf に `BRIDGE_TRANSLATE_ROOMS="english=<チャンネルID> ..."` を書いて `./install.sh`（`brew install translate-shell` が前提）
- 対象＝そこに書いた部屋の **bot / webhook 投稿のみ**（人間の投稿・bridge bot 自身の投稿は対象外）
- エンジンは `BRIDGE_TRANSLATE_ENGINE`（既定 `google bing`＝左から順に試すフォールバック列）。全滅時は**ログに残してスキップするだけ**＝AI の投稿自体は影響を受けない
- **行単位で翻訳する**（全文一括だと Google エンジンが行順を入れ替えることがある・2026-09-10 実測）。``` コードブロックと URL はそのまま通す
- **日本語比率ガード**（既定 0.2）: 本文の日本語文字比率が閾値以上なら「AI が既にバイリンガルで書いた」とみなしてスキップ＝AI 側の切替を忘れても二重投稿にならない
- 投稿前の動作確認: `scripts/translate_follower.sh --dry-run 3`（直近 3 通を訳して表示するだけ。投稿・状態更新なし）
- ログ: `~/Library/Logs/discord_translate.log`／conf 変更の反映: `launchctl kickstart -k gui/$(id -u)/com.user.discord_translate`
- AI 側に「英語だけ書く」指示を出す仕組み（`作者の英語学習設定`）は利用者側のノート運用（任意）

## フレーズ提案フォロワー（自分の日本語投稿に英語の言い換えを付ける）

英語学習で「日本語で書いたことを、実際に使う自然な英語ではどう言うのか」を知りたい場面は、**毎回 AI に聞くには小さすぎる**用事です。フレーズ提案フォロワー（`scripts/phrase_follower.sh`）は、**あなたが部屋に日本語を投稿するだけ**で、自宅の Mac で動くローカル LLM（Ollama）が自然な英語の言い換えを 3 個作り、**元投稿への reply「💬 英語で言うなら：」として自動投稿**します。クラウド AI を一切呼ばないので**追加コストはゼロ**、こちらから話しかける必要もありません。

```
あなた（日本語で投稿）
   └─→ 💬 英語で言うなら：
        ・I've mostly been testing machine translation lately, ...
        ・Lately, I've just been running machine translation tests, ...
        ・Recently, my focus has been on machine translation testing, ...
```

**翻訳フォロワーと対象が正反対**です（あちらは AI の投稿、こちらはあなたの投稿）。混同しやすいので表にします：

| | 翻訳フォロワー 📝 | フレーズ提案フォロワー 💬 |
|---|---|---|
| 対象の投稿者 | AI（bot / webhook） | **あなた本人** |
| 使う道具 | 機械翻訳（`trans`） | ローカル LLM（Ollama） |
| 出るもの | 直訳 1 本 | 言い換え 3 個 |
| 常駐ジョブ | `com.user.discord_translate` | `com.user.discord_phrase` |

- 有効化: conf に `BRIDGE_PHRASE_ROOMS="english=<チャンネルID> ..."` を書いて `./install.sh`（`brew install ollama` ＋ `ollama pull gemma4:e4b` が前提）
- 対象＝そこに書いた部屋の **`BRIDGE_ALLOWED_USER_ID`（あなた）の投稿のみ**。bot / webhook の投稿は一切見ません
- **`!` で始まる投稿はスキップ**します（同じ部屋で `!translate off` などを打っても提案は付きません）
- **日本語比率ガード**（既定 0.1）: 本文の日本語文字比率が閾値未満なら「言い換える日本語がない」とみなしてスキップ＝**英語で書いた投稿には何も付きません**。``` コードブロックは判定前に除外します
- 部屋別 ON/OFF は**その部屋でそのまま打てます**（conf 編集も再起動も不要）: `!phrase`（状態表示）／`!phrase on`／`!phrase off`
- 応答時間の目安（Mac mini・`gemma4:e4b` 実測）: モデルが載っていれば **約 4 秒**、しばらく使っていない時の初回は **約 17 秒**（モデルの読み込み待ち）。`BRIDGE_PHRASE_KEEP_ALIVE`（既定 30 分）を伸ばすと初回待ちが減ります
- 生成に失敗しても**部屋には何も言いません**（ログに残してスキップするだけ）。「あれば嬉しい追記」という位置づけを崩さないためです
- 投稿前の動作確認: `scripts/phrase_follower.sh --dry-run 3`（直近 3 通を判定・生成して表示するだけ。投稿・状態更新なし）
- ログ: `~/Library/Logs/discord_phrase.log`／conf 変更の反映: `launchctl kickstart -k gui/$(id -u)/com.user.discord_phrase`

## 夜間リスタート（任意・引き継ぎゲート付き）

**長く常駐した AI セッションはコンテキストが肥大して劣化します**（応答が鈍る・指示を忘れる・ツール呼び出しを誤る）。プリアンブルが「ルールの効きが弱くなる」への対策なのに対し、こちらは**毎晩セッションごと作り直して履歴を捨てる**という荒療治です。

肝は「**引き継ぎが終わっていない夜は絶対に再起動しない**」を機械的に保証している点：

```
3:30  予告  … 古いマーカーを消す → 予告時刻を記録 → AI に「引き継ぎを保存して
              touch ~/.claude/nightly_handoff_ok してね」と tmux 経由でお願いする
3:30-4:00   AI が ノート保管庫 へ進捗を書き出し、終わったらマーカーを touch
4:00  実行  … 下の 2 つを両方満たしたときだけセッションを作り直す
              A. マーカーが「予告より新しい」   ＝ 引き継ぎ完了の証拠
              B. 直近 30 分、利用されていない   ＝ 深夜作業を巻き込まない
              どちらか欠ければ何もせず、理由をログに残して翌晩に再挑戦
```

A が「マーカーの存在」ではなく「**予告より新しい**」なのが要点で、前夜の残り物で誤発火しません。そして**トークン切れ・API 障害・作業中・応答不能 — どんな理由でも AI がマーカーを書けなければゲートは開かない**（fail-safe＝失敗したら何もしない側に倒れる）。

上の流れは**最も厳しい `handoff` モード**の説明です。AI ごとに「どこまで求めるか」をモードで変えられます：

| モード | 予告 | ゲート | 対象と理由 |
|---|---|---|---|
| `handoff` | あり | マーカー ＋ アイドル | **Claude（固定）**。ノート保管庫 へ書く能力があるので引き継ぎを必須にする |
| `idle` | なし | アイドルのみ | agy / codex の既定。「都度 ノート保管庫 へ」の既存ルールが引き継ぎの本体で、予告しても遵守保証が薄いため |
| `always` | なし | なし（無条件） | gemma 用。会話履歴に価値が無い（RAG 索引は別に残る）ので毎晩そのまま作り直す |

- **導入**: `INSTALL_NIGHTLY=1 ./install.sh`（既定では登録しません。会話が毎朝消える挙動なので明示的に選ぶ形）
- **設定**: `~/.claude/nightly_restart.conf`（見本 `nightly_restart.conf.example`）。**秘密を持たないので `~/.llm-secrets/` ではなく `~/.claude/` 側**に置きます。実行のたびに読み直すので、書き換えれば次の晩から即反映（launchd の再登録は不要）
  - `NIGHTLY_ENABLED` 全体スイッチ / `NIGHTLY_<AI名大文字>` AI 別スイッチ / `NIGHTLY_<AI名大文字>_MODE` モード / `NIGHTLY_IDLE_MINUTES` アイドル判定 / `NIGHTLY_AIS` 対象 AI の並び
  - **Claude 以外は既定 `off`** です（`INSTALL_NIGHTLY=1` を叩いた瞬間に、同意していない AI の会話まで毎朝消えることを避けるため）。使うときは conf に `NIGHTLY_AGY="on"` のように 1 行足します
- **状態確認**: `scripts/nightly_restart.sh status` — AI ごとにスイッチ・モード・セッションの生死・予告時刻・マーカーの新旧・直近利用が出ます
- **安全に試す**: `scripts/nightly_restart.sh execute --dry-run`（ゲート判定だけして再起動はしない）。投入先を使い捨て tmux セッションに逃がす `NIGHTLY_SESSION`（Claude）／ `NIGHTLY_SESSION_<AI名大文字>`（その他）もあります
- **ログ**: `~/Library/Logs/nightly_restart.log`（スキップした夜も AI 名つきで理由が残る）
- **相乗り: Google Drive の再起動／2 重起動ウォッチ**（macOS のみ・2026-09-25 追加）
  `scripts/gdrive_restart_watch.sh` を `execute` の最後に 1 回呼びます。**検知専用で kill はしません。**
  - **見るのは本体のプロセス数ではなく「孤児 `crashpad_handler` の起動時刻」**。Drive の重複は
    **間欠的に起きて自然解消する**ので本体を数える方式では取り逃がしますが、crashpad の痕跡は数日残り、
    **起動時刻がそのまま Drive の再起動履歴**になります。**1〜2 秒差で 2 本並んでいる回＝2 重起動の指紋**
  - **1 日 1 回で足りる理由**＝痕跡が数日残るため。頻繁に見ても同じ孤児を数え直すだけで無駄
    （逆に孤児が将来 OS に回収されると履歴が消えるので、**毎回ログに 1 行残して自前の履歴にしています**）
  - **通知は「前回から増えた夜」だけ**（毎晩同じ数を通知しても意味がないため）。単体実行 =
    `scripts/gdrive_restart_watch.sh`（人が読む要約）／`--notable`（変化があった時だけ 1 行）
  - **ログ**: `~/Library/Logs/gdrive_restart_watch.log`（変化が無い夜も 1 行残る）。
    状態: `~/.claude/gdrive-watch-state`。`nightly_restart.sh status` の末尾にも現在値が出ます

> ⚠️ **再起動は `tmux kill-session` ではなく `launchctl kickstart -k` で行っています。** 常駐スクリプトは「セッションが消えたらループを抜けて終了コード 0」という作りで、`KeepAlive` が `SuccessfulExit=false` のため、**セッションを殺すだけだと二度と起き上がりません**。kickstart なら常駐スクリプト自身が古いセッションを掃除して作り直します。

> ⚠️ 「書き忘れは毎朝消える」は**仕様**です（むしろ ノート保管庫 へ書く規律の強制力になります）。予告文には「保存済みなら touch だけでよい」と入れてあるので空振りのコストはゼロです。

> ⚠️ **Claude 以外の再起動は `ai_session.sh <AI名> restart`（stop → start）です。** これは停止中のセッションに対して呼ぶと「再起動」ではなく**新規起動**になるため、`tmux has-session` で生きているものだけを対象にしています（ユーザーが意図的に落とした AI を夜中に起こさないため）。Claude だけは launchd 常駐なので `kickstart` が正しい入口です。

アイドル判定の情報源も AI で違います。**Claude は `~/.claude/last_invocation.txt`**（hook が毎メッセージ更新するので最も正確）、**それ以外は tmux の `#{session_activity}`**（hook が無いため。capture ウィンドウのポーリングでは更新されないことを実測で確認済み）。

Discord への結果通知と `!nightly` コマンド化は今後です。

### Linux / Raspberry Pi での導入（systemd timer 版・N4）

macOS の launchd の代わりに、systemd の**ユーザータイマー**（sudo 不要・自分の権限だけで動く定時実行機構）で 3:30 / 4:00 を発火させます。

1. repo を Pi に置いて `./install_nightly_linux.sh` を実行（ユニット生成 → `systemctl --user enable --now`。外すときは `./install_nightly_linux.sh uninstall`）
2. `~/.claude/nightly_restart.conf` を作る（見本 `nightly_restart.conf.example`）。Pi では最低 2 点を確認: **`NIGHTLY_SESSION`**（Pi 上の Claude 常駐 tmux セッション名）と **Claude の再起動経路**（既定は `systemctl --user restart claude-discord-resident.service`。常駐方式が違う場合は `NIGHTLY_CLAUDE_RESTART_CMD` に実コマンドを書く）
3. ヘッドレス運用なら **`sudo loginctl enable-linger <ユーザー名>` が必須**（linger が無効だとログアウト中にユーザーユニットが一切動かない。install スクリプトが未設定を警告します）
4. 動作確認: `scripts/nightly_restart.sh status` と `execute --dry-run`（macOS と同じ）

macOS との差分はスクリプト内で自動吸収します（BSD/GNU の `stat`・`date` の引数差、ログ置き場＝Linux は `~/.local/state/nightly_restart.log`）。タイマーには `Persistent=true` を付けてあるので、発火時刻に電源が落ちていても次回起動時に補完実行されます（補完が昼間になってもゲート判定は通常どおり働くため、作業中のセッションを巻き込みません）。アイドル判定は `~/.claude/last_invocation.txt` が無い環境では tmux の `#{session_activity}` へ自動フォールバックします。

## 部屋（AI）の増設 — 新しい AI を載せるチェックリスト

ブリッジ本体は「tmux セッションに文字を打つ」抽象しか持たないため、**ターミナルで動く AI なら何でも**この 6 ステップで載ります（クラウド AI・ローカル LLM・自作 REPL を問わない）:

1. **部屋**: テキストチャンネルを作る → bot が見えるサーバーならそのまま OK（別サーバーなら「セットアップ 1.」の手順 3-5 で招待）→ conf の `BRIDGE_ROOMS` に `名前=チャンネルID` を追記
2. **起動コマンド**: AI 名とコマンドが違うなら `BRIDGE_CMD_<AI名>="実コマンド"`（例: `BRIDGE_CMD_gemma="ollama run gemma-brain --think=false"`）
3. **返事の経路**を判定（詳細は次節）: turn 完了フックを持つ AI → **notify**（AI 側にフック設定＋conf に `BRIDGE_CAPTURE_<AI名>="off"`）／持たない AI → **capture**（既定のまま。`>>> ` プロンプトの REPL 型なら `BRIDGE_CAPTURE_MODE_<AI名>="ollama"` を追記）
4. **webhook**: 部屋の ⚙️ → 連携サービス → ウェブフック → URL を `discord_webhook_ai_reply_<AI名>.txt` に保存（chmod 600）
5. **ルール**: 開始時に読ませるルールは AI 固有の仕組みで（AGENTS.md / GEMINI.md / ollama の Modelfile 等）。長期常駐向けの**再注入**は上のプリアンブルで（こちらは AI 非依存）
6. **反映と確認**: ブリッジ再起動 `launchctl kickstart -k gui/$(id -u)/com.user.discord_bridge` → 部屋で `!status` → 普通のメッセージで往復確認

## 返事の検出経路は 2 つ（capture / notify）

AI の返事を部屋へ戻す経路は AI ごとに選べます：

| 経路 | 仕組み | 使う AI |
|---|---|---|
| capture（既定） | `reply_capture.sh` が tmux 画面を物理キャプチャ（描画が約 8 秒安定 → 本文抽出 → 投稿） | agy・gemma（ollama REPL）などフック機構の無い AI |
| notify | AI 自身の「turn 完了フック」が `notify_hook.sh` を呼び、**返信本文そのもの**を受け取って投稿 | codex |

> **方針（2026-07-10 決定）**：capture は応急処置ではなく**恒久のフォールバック層**です。「tmux 画面に描画される」以外に何も要求しない＝ AI 側の協力ゼロで未知の CLI AI（ローカル LLM 等）を載せられる唯一の経路のため、全 AI が notify 化しても廃止しません。新しい AI を足す時は「フック機構があるか調査 → あれば notify・無ければ capture」の順で判定します。

notify の方が正確です（画面の見た目に依存しない＝端末リサイズや入力欄プレースホルダの変化で誤投稿しない。ツール実行行や罫線も混ざらない）。AI 側にフック機構があるなら notify を推奨：

1. `~/.codex/config.toml` に追記（トップレベルに書く）：
   `notify = ["<repoの場所>/scripts/notify_hook.sh", "codex"]`
2. `~/.llm-secrets/discord_bridge.conf` に `BRIDGE_CAPTURE_codex="off"` を追記
   （capture ウィンドウを作らなくする＝**二重投稿防止**。必須）
3. その AI のセッションを再作成して設定を読み込ませる：`!restart`（または `ai_session.sh codex restart`）

notify 経路のログ：`tail ~/Library/Logs/discord-tmux-bridge-notify.log`

## トラブルシュート

まずログ：

```bash
tail -20 ~/Library/Logs/discord_bridge.log   # 投入・スキップ理由・HTTP エラー
cat ~/Library/Logs/discord_bridge.err        # 異常終了系
```

| 症状 | 原因と対処 |
|---|---|
| `API エラー HTTP 401` | トークン誤り → conf を再確認 |
| `API エラー HTTP 403` | bot が部屋を見られない → 招待・権限を確認 |
| `フィルタでスキップ … 本文=0 字` | MESSAGE CONTENT INTENT が OFF（Portal で ON に） |
| `フィルタでスキップ … author=(別の数字)` | conf のユーザー ID 違い |
| ログに何も出ない | ブリッジが見ている部屋と投稿した部屋が別（チャンネル ID 違い） |
| conf を変えたのに反映されない | **再起動忘れ**（conf は起動時に 1 回だけ読む）→ `launchctl kickstart -k gui/$(id -u)/com.user.discord_bridge` |
| 返事が来ない/別の部屋に行く | webhook ファイル未作成 or ファイル名の AI 名違い（`_agy.txt` 等） |
| 何も送っていないのに同じ返信が繰り返し投稿される | capture が**修正前の旧コードのまま動いている**（bash は起動時に読んだコードで回り続ける＝ scripts を更新しても動作中プロセスには反映されない）→ `tmux kill-window -t <AI名>:capture` → `ai_session.sh <AI名> start` で作り直す。**`reply_capture.sh` を更新したら全セッションの capture 再作成が必須**（実例：2026-07-11 agy。7/10 のリサイズ偽陽性修正が未反映のまま、端末リサイズのたびに同一返信を再投稿） |

## セキュリティ設計

このブリッジは「**Discord に書ける人＝あなたの Mac の AI を操作できる人**」という構造を作ります。以下を理解して使ってください。

**ブリッジ側の対策（実装済み）**：

1. **許可リスト**：`BRIDGE_ALLOWED_USER_ID` の投稿だけを処理。**bot / webhook の投稿は常に無視**（AI の返事を AI に再入力する無限ループも構造的に防止）
2. **本文をシェル解釈しない**：eval なし・stdin → `tmux load-buffer` 経由（コマンドインジェクション対策）
3. **制御文字（C0）を除去**してから AI へ（制御シーケンス混入防止）
4. **秘密の分離**：トークン・webhook URL は `~/.llm-secrets/`（700/600・起動時にも権限を自動矯正）。ログには秘密を書かない設計
5. **入力の検証**：AI 名・チャンネル ID の書式チェック、名前/ID の重複拒否、1 メッセージ 4000 字上限

**あなた側でやること（重要）**：

- **Discord アカウントに 2 段階認証（2FA）を必ず設定**する。アカウントが乗っ取られると、そのまま常駐 AI への指示権になります
- bot の権限は上記の **4 つだけ**にする。管理者権限を与えない
- **AI の部屋に他人や他の bot を入れない**（自分専用サーバー推奨）
- トークン・webhook URL を貼り付け・スクショ・コミットしない。漏れたら Portal / 部屋設定から**再発行**
- CLI AI 自身が何をして良いか（ファイル削除の確認など）は**各 AI ツール側の権限設定**で管理する。ブリッジは「入力を届ける」だけで、AI の行動は制限しません

## アンインストール

```bash
launchctl bootout gui/$(id -u)/com.user.discord_bridge
rm ~/Library/LaunchAgents/com.user.discord_bridge.plist
tmux kill-session -t <AI名>        # 常駐 AI を止める（AI ごと）
# フォロワーを入れていた場合:
launchctl bootout gui/$(id -u)/com.user.discord_translate
launchctl bootout gui/$(id -u)/com.user.discord_phrase
rm -f ~/Library/LaunchAgents/com.user.discord_translate.plist ~/Library/LaunchAgents/com.user.discord_phrase.plist
# 夜間リスタートを入れていた場合（INSTALL_NIGHTLY=1 で導入したとき）:
launchctl bootout gui/$(id -u)/com.user.nightly_restart_prenotice
launchctl bootout gui/$(id -u)/com.user.nightly_restart_execute
rm ~/Library/LaunchAgents/com.user.nightly_restart_*.plist
#   ~/.claude/nightly_restart.conf  ~/.claude/nightly_prenotice_ts  ~/.claude/nightly_handoff_ok
# 秘密と状態ファイル（内容を確認しつつ手で削除）:
#   ~/.llm-secrets/discord_bridge.conf
#   ~/.llm-secrets/discord_webhook_ai_reply*.txt
#   ~/.llm-secrets/discord_bridge_last_id_*  ~/.llm-secrets/*_capture_state
#   ~/.llm-secrets/discord_translate_last_id_*  ~/.llm-secrets/discord_translate_disabled_*
#   ~/.llm-secrets/discord_phrase_last_id_*     ~/.llm-secrets/discord_phrase_disabled_*
```

## 制限と設計メモ

- **macOS 専用**（常駐化に launchd を使用。Linux/systemd 対応は将来課題）
- 返事の検出は **tmux 画面の物理キャプチャが既定**（TUI の描画が約 8 秒安定したら「返事が終わった」とみなす）。AI ツールの画面書式が大きく変わると `reply_capture.sh` の抽出パターン調整が必要になることがある（実例：codex の入力プロンプトは `> ` でなく `› `(U+203A) で、境界検出が全滅→画面全体を誤投稿していた。2026-07-10 修正）。フック機構を持つ AI は **notify 経路**（`notify_hook.sh`）に切り替えられ、この脆さから解放される（上の「返事の検出経路は 2 つ」参照）
- ブリッジ本体は「**tmux セッションに文字を打つ**」という抽象しか持たないため、**中で動く AI は何でもよい**（クラウド AI でもローカル LLM でも、ターミナルで動くものなら同じ仕組みに載る）

---

## docs/ の地図

| ファイル | 役割 | 更新頻度 |
|---|---|---|
| `HANDOFF.md` | **現在地・次の一手（正本）** | 毎区切り |
| `README.md` | 本ファイル。利用者向けの全体像・セットアップ・運用 ＋ この地図 | 機能追加時 |
| `TECH_DOC.md` | 内部実装の詳細 | 設計変更時 |
| `REMOTE_ACCESS.md` | 外部からの接続まわり | 構成変更時 |
| `REVIEW.md` | レビュー観点のメモ | 随時 |
| `buglog.md` | バグの根本原因＋対策 | バグ解決時 |
| `reviews/<日付>-<reviewer>.md` | cross-AI コードレビューの出力 | レビュー時 |
| `_scratch/prompt.md` | AI へ渡すバッファ（使い捨て・git 追跡外） | 自由 |

> root の `CLAUDE.md` / `AGENTS.md` / `GEMINI.md` は cross-AI 土台ミラー（3 つ同内容）。
> **`AI.md` は作っていない**——本 README と `TECH_DOC.md` が実質その役割のため（右サイズ化）。
