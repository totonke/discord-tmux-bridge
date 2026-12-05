# discord-tmux-bridge

Discord の部屋にメッセージを書くだけで、自宅の Mac（またはLinux）で動いている **CLI AI**（Claude Code / Codex CLI / Gemini CLI / Antigravity など）に指示が届き、返事も同じ部屋に戻ってくる、シェルスクリプト製の小さなブリッジです。

- スマホの Discord から、自宅の AI にファイルの読み書きまで任せられます（Web のチャットとの最大の違い）
- AI ごとに部屋を分けて、**複数の AI を同時に常駐**させられます
- tmux の上で動くので、ターミナルを閉じても AI は動き続けます。外出先からの日常運用は Discord だけで完結します
- **シェルスクリプトのみ**です（ビルド不要・依存パッケージ管理なし）

```
[スマホ/PC の Discord]
   AI 部屋 A ──┐                              ┌─→ tmux セッション A（CLI AI）
              ├─ discord_bridge.sh（常駐）────┤
   AI 部屋 B ──┘  5 秒ごとに新着を確認        └─→ tmux セッション B（CLI AI）
      ↑                                                  │ AI が作業・応答
      └─ webhook ← discord_ai_reply_notifier.sh ← reply_capture.sh（返事を検出）
```

## 公式の Discord 連携との違い

Claude Code には Anthropic 公式の **Discord channels プラグイン**があります（`/plugin install discord@claude-plugins-official`、[公式ドキュメント](https://code.claude.com/docs/en/channels)）。Claude Code だけを Discord とつなぐなら、まず公式を試すのが一番簡単です。

**このブリッジは Discord 専用です**（Discord の API を直接使っていて、MCP は使っていません）。Discord 以外の連絡手段で Claude Code を使いたいときも、公式の channels が向いています。公式は MCP（AI が外部の道具とつながる共通の仕組み）で作られていて、Telegram・Discord・iMessage が使えます。自作の連携も作れます。ただし research preview（仕様が変わる可能性あり）で、claude.ai か Console の API キーでのログインが必要です（Bedrock などでは使えません）。最新の対応状況は公式ドキュメントで確認してください。

**作者の使い分け**：Claude Code は公式プラグイン（MCP）、Codex・Antigravity・Gemini CLI など**ほかの AI はこのブリッジ**で、同じ Discord の中で併用しています。**Claude Code だけを使う人は、まず公式プラグインで足ります**（このブリッジは必須ではありません）。

このブリッジが向いているのは、次のような場合です。

| やりたいこと | 公式プラグイン | このブリッジ |
|---|---|---|
| Claude Code を Discord から使う | ✅ | ✅ |
| Codex / Gemini CLI / Antigravity など**他の AI も**同じ仕組みで使う | ❌ | ✅ |
| 部屋ごとに別の AI を常駐させる | － | ✅ |
| 夜間の自動再起動（コンテキスト肥大対策）、ルール再注入（プリアンブル） | － | ✅ |
| AI の英語投稿の自動翻訳、自分の投稿への言い換え提案（任意） | － | ✅ |

## 必要なもの

1. つけっぱなしにできる Mac 1 台（macOS 向け。Linux / Raspberry Pi 用の systemd 版も同梱）
2. `brew install tmux jq`
3. 使いたい CLI AI が導入済みで、ターミナルから 1 語（`claude` / `codex` / `agy` など）で起動できること
4. Discord アカウントと、自分専用のサーバー

## クイックスタート

詳しい手順（Discord 側の準備を含む）は **[docs/README.md](docs/README.md)** にあります。流れだけ書くと：

1. Discord で bot を作り、AI ごとの部屋と webhook を用意する
2. `git clone` して `./install.sh` を 1 回実行 → `~/.llm-secrets/discord_bridge.conf` の雛形が作られる
3. conf にトークン・自分のユーザー ID・部屋の ID を記入し、もう一度 `./install.sh`
4. 部屋に `!status` と書いて ✅ が付けば成功

## 秘密の扱い（重要）

- **bot は自分で作ります**（作り方と注意は [docs/README.md](docs/README.md) の「セットアップ 1」）。ほかの人と bot やトークンを共有しません
- **bot のトークンと webhook URL は秘密**です。repo の中に置かず、`~/.llm-secrets/`（既定）に置きます。`discord_bridge.conf` の実物は git に入れません。入れるのは `discord_bridge.conf.example`（ひな型）だけです
- 動くのは **自分の Discord ユーザー ID（`BRIDGE_ALLOWED_USER_ID`）の投稿だけ**です。他の人の投稿には反応しません
- 部屋に書いた内容は**全部 AI に入力されます**。雑談やメモは別の部屋に書いてください

## この repo を読む AI（Claude など）へ

導入を手伝う AI は、この順に読んでください。

1. `CLAUDE.md`（`AGENTS.md` / `GEMINI.md` と同内容）— 約束事と「踏みやすい落とし穴」
2. `docs/README.md` — 利用者向けの全体説明・コマンド一覧
3. `docs/TECH_DOC.md` — 内部実装
4. `docs/buglog.md` — 過去に踏んだバグと対策

導入のチェックリスト：

- [ ] `bash --version` を確認する。**このスクリプト群は macOS 標準の bash 3.2 で動く前提**です（`mapfile`・連想配列・`${var,,}` は使わない）
- [ ] `tmux` と `jq` が入っていて、使う CLI AI がコマンド 1 語で起動できる
- [ ] ユーザーが Discord で bot を作成済み（**MESSAGE CONTENT INTENT を ON**）で、自分のサーバーに招待済み
- [ ] トークンと webhook URL は**ユーザー自身にファイルへ書いてもらう**（チャットに貼らせない・AI が読まない）
- [ ] `./install.sh` を実行 → 雛形が作られたら止まり、ユーザーに conf を記入してもらう → もう一度実行
- [ ] 常駐の再起動は `launchctl kickstart -k gui/$(id -u)/com.user.<ラベル>`。**`bootout` と `bootstrap` を続けて直接打たない**（`Bootstrap failed: 5` で常駐が消える。`install.sh` の `register_service()` を通す）
- [ ] 動作確認は部屋で `!status` → ✅ と返信が来ること。ログは `~/Library/Logs/discord_*.log`

## 使い方（日常）

部屋に普通に書くだけです。`!` 始まりだけが特別コマンドです。

| 書くもの | 動作 |
|---|---|
| 普通の文章 | そのまま AI に入力される |
| `!status` | 起動中/停止中の確認 |
| `!restart` | セッションを作り直す（新しい会話。遠隔クリア） |
| `!esc` / `!enter` | Escape / Enter キーを送る（作業の中断・確認への OK） |

全コマンドは [docs/README.md](docs/README.md) を見てください。

## 構成

| パス | 役割 |
|---|---|
| `scripts/discord_bridge.sh` | Discord → AI（5 秒ごとに新着を確認して tmux へ送る） |
| `scripts/reply_capture.sh` / `discord_ai_reply_notifier.sh` | AI の返事を検出して Discord へ投稿 |
| `scripts/ai_session.sh` | AI セッション（tmux）の起動・再起動 |
| `scripts/nightly_restart.sh` | 夜間の自動再起動（任意） |
| `scripts/translate_follower.sh` / `phrase_follower.sh` | 翻訳・言い換え提案（任意） |
| `launchd/` / `systemd/` | 常駐設定のひな型 |
| `*.example` | 設定ファイルのひな型 |

## 関連プロジェクト

同じ「Discord から CLI AI を動かす」系の OSS（動作・ライセンスは各自で確認してください）：

- [raylin01/DisCode](https://github.com/raylin01/DisCode)
- [siisee11/discode](https://www.pkgstats.com/pkg:@siisee11/discode)
- [chadingTV/claudecode-discord](https://github.com/chadingTV/claudecode-discord)
- [haileyok/cc-discord](https://awesome.ecosyste.ms/projects/github.com%2Fhaileyok%2Fcc-discord)
- [zebbern/claude-code-discord](https://github.com/zebbern/claude-code-discord)

## 注意

- ライセンスは [MIT](LICENSE) です。個人利用向けに作ったもので、無保証です。AI にファイル操作やコマンド実行を任せるため、**権限と許可ユーザーの設定は自己責任で慎重に**してください
- ドキュメントは日本語です
