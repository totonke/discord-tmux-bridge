# AGENTS.md — discord-tmux-bridge

> **cross-AI 土台ミラー**：`CLAUDE.md` / `AGENTS.md` / `GEMINI.md` の 3 ファイルは**同一内容**です
> （Claude Code は `CLAUDE.md`、Codex・aider 等は `AGENTS.md`、Gemini CLI・Antigravity は `GEMINI.md` を読む）。
> **どれかを更新したら 3 つ揃えること。**

## プロジェクト概要

Discord から自宅 Mac の上で動く **CLI AI（Claude Code / Codex CLI / Gemini CLI / Antigravity）に指示を出し、
返事も Discord で受け取る**ための bash 製ブリッジ。tmux セッションに送り込む方式で、launchd 常駐。
Linux / Raspberry Pi 向けの systemd 版もある。**シェルスクリプトのみ**（ビルド・依存パッケージ管理なし）。

## セッション開始時に読む

1. **`docs/HANDOFF.md`** — 現在地・次の一手（正本）。**まずここ**
2. `docs/README.md` — 何ができるか・用語集・全体構成図（利用者向け）
3. `docs/TECH_DOC.md` — 内部実装の詳細
4. 直近のレビュー＝`docs/reviews/`（cross-AI レビュー運用が回っている）

## この repo 固有の約束事（知らないと踏むもの）

- **bash 3.2 で動くこと**。macOS 標準 bash が 3.2 のため。`${var,,}`・連想配列・`mapfile` は**使えない**。
  CI は無いので `bash -n` ＋ **実 bash 3.2 での手動実行**が唯一の防波堤
- **秘密を repo に置かない**。設定と状態は `$BRIDGE_SECRETS_DIR`（既定 `~/.llm-secrets/`）配下。
  `discord_bridge.conf` が実物の正本で、repo 側にあるのは `discord_bridge.conf.example`（ひな型）だけ
- **ログは `~/Library/Logs/discord_*.log` と `.err`**（launchd の `StandardOutPath` / `StandardErrorPath`）。
  ⚠️ **状態フラグは秘密ディレクトリ配下にあり AI からは読めない**ので、**ログが唯一の可視化手段**。
  静かに失敗する・静かにスキップする分岐には**必ず `log` を置く**（2026-09-18 の教訓）
- **常駐の再起動は `launchctl kickstart -k gui/$(id -u)/com.user.<ラベル>`**。
  plist は `launchd/*.plist.template` が正本で、`install.sh` が値を埋めて配置する。
  ⚠️ **`bootout` → `bootstrap` を直接並べないこと**。`bootout` は非同期で、直後の `bootstrap` は
  `Bootstrap failed: 5` で落ちる＝**サービスが消えたまま**になる。`install.sh` では `register_service()`
  （消えるまで待つ→再試行→`launchctl print` で裏取り）を通す。2026-09-24 に実際に踏んだ（`docs/buglog.md`）
- **成否の表示は、実行したコマンドの戻り値でなく「結果として在るべきものが在るか」で判定する**。
  `install.sh` が失敗を無視して `✅ 常駐を開始しました` を出し、止まったサービスを隠した実例がある
- **マルチバイト事故の既知 2 パターン**（どちらも実際に踏んだ。詳細は `docs/buglog.md`）
  - `bare $var` にマルチバイト文字を密着させない（bash 3.2 + UTF-8 で unbound variable 事故）
  - 人間が打つコマンドの判定は**全角スペース（U+3000）と全角 `！`（U+FF01）を正規化**してから（`normalize_command()`）。
    3 本（`discord_bridge.sh` / `translate_follower.sh` / `phrase_follower.sh`）すべて対応済み。
    **コマンド判定を足すときは必ず `normalize_command()` を通すこと**
- バグの根本原因と対策は `docs/buglog.md` に記録（症状 → 根本原因 → 対策）
- cross-AI レビューは `docs/reviews/<日付>-<reviewer>.md` に出力する

## 主要スクリプト（`scripts/`）

| ファイル | 役割 |
|---|---|
| `discord_bridge.sh` | 本体。`BRIDGE_ROOMS` の部屋を 5 秒ごとに見て、投稿を tmux セッションへ送る |
| `reply_capture.sh` | tmux 画面から AI の返答を物理キャプチャする |
| `discord_ai_reply_notifier.sh` | キャプチャした返答を webhook で Discord へ投稿する |
| `ai_session.sh` | AI ごとの tmux セッション起動（`BRIDGE_CMD_<AI名>` / `BRIDGE_CWD_<AI名>` / `BRIDGE_CAPTURE_<AI名>`） |
| `translate_follower.sh` | 翻訳フォロワー。対象部屋の**AI 投稿（bot / webhook 由来）**に機械翻訳の reply を付ける |
| `phrase_follower.sh` | フレーズ提案フォロワー。対象部屋の**本人の投稿**にローカル LLM（Ollama）で英語の言い換え（どの言語でも英語に・英語なら自然な英語に）＋中国語を付ける |
| `nightly_restart.sh` | 常駐セッションの夜間自動リスタート（Linux 版は `install_nightly_linux.sh` / `systemd/`） |
| `notify_hook.sh` | ネイティブ notify フック経路（codex 等） |

## Discord ライブコマンド一覧（2026-09-29 追加）

`BRIDGE_ROOMS`（＋翻訳/フレーズは各 `BRIDGE_TRANSLATE_ROOMS` / `BRIDGE_PHRASE_ROOMS`）に登録された部屋で、
許可ユーザー（`BRIDGE_ALLOWED_USER_ID`）が打てるコマンド。**Claude・agy・codex・gemma、どのAIが今この
repoで作業していても同じ一覧を見られるように**、CLAUDE.md/AGENTS.md/GEMINI.mdの3ファイルに同一内容を置く
（変更時は3つ揃えること）。

### discord_bridge.sh 本体が処理（部屋の種類を問わず共通）

| コマンド | 効果 |
|---|---|
| `!restart` | セッションを作り直す（`nightly_restart.sh manual-restart`経由＝起動後ヘルスチェック込み・claudeは引き継ぎ猶予つき、詳細は下記） |
| `!status` | 起動中/停止中 ＋ 最終キャプチャ時刻を表示 |
| `!esc` | セッションへ生のEscapeキーを送る（ダイアログのキャンセル等） |
| `!enter` | セッションへ生のEnterキーを送る（**選択メニューで既にカーソルが乗ってる項目を確定させたい時はこれ**。テキスト貼り付けでは効かないことがある） |
| `!preamble` / `!preamble on` / `!preamble off` | 再読込み用プリアンブル前置の状態表示・切替 |
| `!nightly` / `!nightly status` | 夜間自動リスタートの状態表示（マシン全体に効く・部屋単位ではない） |
| `!nightly on` / `!nightly off` | 夜間自動リスタートの有効/無効切替（マシン全体） |

### 各フォロワーが独立して処理（対象部屋のみ）

| コマンド | 効果 | 処理元 |
|---|---|---|
| `!translate` / `!translate on` / `!translate off` | 翻訳フォロワーの状態表示・切替（フラグ無し＝ON既定） | `translate_follower.sh` |
| `!phrase` / `!phrase on` / `!phrase off` | フレーズ提案フォロワーの状態表示・切替（フラグ無し＝ON既定） | `phrase_follower.sh` |
| `!phrase en on` / `!phrase en off` | その部屋で英語の投稿に「もっと自然な英語」を付ける・止める（**フラグ無し＝ON既定**・全部屋。#english では AI の添削と二重になるが、機械と AI の差を見るため本人の希望で並べている。2026-11-19 追加） | `phrase_follower.sh` |
| `!phrase zh on` / `!phrase zh off` | 提案の下に中国語（台湾の繁体字＋ピンイン＋注音）を付ける・止める（**フラグ無し＝ON既定**・2026-11-19 追加） | `phrase_follower.sh` |
| `!phrase pinyin on/off` / `!phrase zhuyin on/off` | 中国語の下のピンイン行・注音行をそれぞれ出す・出さない（**フラグ無し＝ON既定**・両方 off で漢字だけ・2026-11-19 追加） | `phrase_follower.sh` |
| `!phrase count <1〜5>` / `!phrase zh count <1〜3>` | その部屋の英語の提案の数（既定 3＝`BRIDGE_PHRASE_COUNT`）・中国語の文の数（既定 1）を変える（状態ファイル `discord_phrase_en_count_<部屋名>` / `discord_phrase_zh_count_<部屋名>` に数字 1 つ・範囲外や壊れた値は既定に戻る・2026-11-19 追加） | `phrase_follower.sh` |

### `!restart` の中身（2026-09-29 変更）

`nightly_restart.sh manual-restart <ai名>` を呼ぶ。nightlyの自動実行（`execute`）と違ってアイドル判定は
しない（打った本人が意図した操作なので遠慮しない）。handoffモードのAI（claude）には予告を送って引き継ぎ
マーカーを最大180秒待つが、**待ち切れなくても最終的には再起動する**（「不調を直したい」目的を優先）。
idleモードのAI（agy等）は`ai_session.sh`の起動後ヘルスチェック込みで即再起動＝既知の許可ダイアログ
（"Persist to settings.json"を含む選択肢）が出たら自動で「3」を選んで進める。バックグラウンドで待つため
最大約3分かかることがある。詳細＝`docs/buglog.md`「agy の夜間/手動 restart が...」。

## 翻訳フォロワーだけの注意点

- 対象は **bot / webhook 由来の投稿のみ**。**人間の投稿は訳さない**（検証時にここで何度も誤解が起きている）
- 部屋別 ON/OFF は conf 編集も再起動も不要＝`!translate` / `!translate on` / `!translate off`
  （許可ユーザー `BRIDGE_ALLOWED_USER_ID` 限定・**フラグ無し＝ON** の既定）

## フレーズ提案フォロワーだけの注意点

翻訳フォロワーと**見た目は似ているが対象が正反対**。混同すると検証が丸ごと空振りする。

- 対象は **本人（`BRIDGE_ALLOWED_USER_ID`）の投稿のみ**。**bot / webhook 由来は一切見ない**
  （＝翻訳フォロワーの reply も自分の reply も構造的に対象外＝無限ループしない）。
  `BRIDGE_ALLOWED_USER_ID` 未設定なら**起動自体を止める**（誰を対象にするか決まらないため fail closed）
- **`!` で始まる投稿は丸ごとスキップする**。対象部屋は翻訳フォロワーの対象でもあり得るので、
  そこで打った `!translate off` に英語の言い換え提案が付く事故を防ぐため
- **推論はメッセージ全文で 1 回**。翻訳フォロワーの行単位ループを写さないこと
  （LLM に 1 行ずつ投げると推論回数が行数ぶん増え、提案も行ごとにバラバラになる）
- **Ollama は CLI (`ollama run`) でなく HTTP API (`/api/generate`) で呼ぶ**。launchd 配下に TTY が無く、
  `curl -m` でタイムアウトが効き、`keep_alive` でモデルを載せたままにできる
- ⚠️ **`"think": false` は必須**。`gemma4:e4b` は思考モードを持ち、無効化しないと内部の思考で
  トークンを使い切って候補が途中で切れる（`docs/buglog.md` の 2026-09-24 参照）
- ⚠️ **persona を焼き込んだ派生モデル（`gemma-brain`）は使わない**。SYSTEM と TEMPLATE が
  上書きされていて出力形式の指示が通りにくい。なお両者は**同じ重みファイルを共有する派生**なので、
  併用してもメモリ上のモデルは 1 つ（実測 3.3 GB）＝載せ替えは起きない
- 部屋別 ON/OFF は conf 編集も再起動も不要＝`!phrase` / `!phrase on` / `!phrase off`
  （**フラグ無し＝ON** の既定。翻訳フォロワーと同じ流儀）
- 英語→英語（既定 ON・`!phrase en off` の部屋は止まる）：日本語比率が閾値未満で、ラテン文字比率 `BRIDGE_PHRASE_EN_MIN_LATIN_RATIO`（0.6）以上かつ `BRIDGE_PHRASE_EN_MIN_WORDS`（3）語以上の投稿を、文法・綴り・冠詞を直した自然な英語に言い換える（見出し「💬 もっと自然な英語なら：」）。中国語は下の項目
- 中国語（既定 ON・`!phrase zh off` の部屋は止まる）：日本語→英語・英語→英語の提案の下に「🀄 中国語なら：」で繁体字の文 1 つ＋ピンイン＋注音を付ける（中国語で書いた投稿は対象外）。**読みは LLM に作らせず `scripts/zh_reading.py`（pypinyin）で機械的に付ける**＝繁体字→簡体字に直してから読みを取る（pypinyin の熟語辞書が簡体字のため。直さないと 銀行→yín xíng になる）・軽声の ˙ は台湾式に前置き。venv は `BRIDGE_PHRASE_ZH_PYTHON`（既定 `~/.local/share/discord-tmux-bridge/zh-venv`・作り方は conf.example）。無ければ文だけ出してログに理由
- **判定は `classify_text()`**（2026-11-19 ユーザーの要望）：英語（ラテン文字 ≥0.6 かつ 3 語以上）→ もっと自然な英語／短い英語・文字なし → 何もしない／**それ以外はどの言語でも英語に**（日本語・漢字だけ・中国語・韓国語）。中国語らしい投稿（漢字あり・かな/ハングル無し）には中国語の欄を付けない。`BRIDGE_PHRASE_MIN_JA_RATIO` は使わなくなった
- 状態ファイルは `discord_phrase_last_id_<部屋名>` / `discord_phrase_disabled_<部屋名>` / `discord_phrase_en_disabled_<部屋名>` / `discord_phrase_zh_disabled_<部屋名>` / `discord_phrase_pinyin_disabled_<部屋名>` / `discord_phrase_zhuyin_disabled_<部屋名>`。
  **翻訳フォロワーの `discord_translate_*` と共用しないこと**（last_id の床が混ざって取りこぼす）
- ⚠️ **`--dry-run` の対象判定は本人判定**。翻訳フォロワーの `dry_run_channel()` を写すと
  「AI の投稿でない＝対象外」と表示して終わり、**見たい投稿が 1 通も検証されないのに緑に見える**
- Ollama 本体は `brew services`（`sh.brew.ollama`。2026-11-14 の ollama 0.40 で `homebrew.mxcl.ollama` から改名）でログイン時に起動する構成。
  ここが止まっていると、フォロワーは 10 秒ごとに HTTP 000 をログに吐き続ける
