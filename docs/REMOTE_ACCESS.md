# リモートから tmux セッションに接続する手順

Termux（Android）や Prompt 3（iOS）から Mac mini の tmux セッション（agy / codex / gemma 等）に接続する手順です。
**`<MAC_USER>` などの `<…>` は自分の値に置き換えてから使います**（Mac で `tailscale status`・`whoami` を打つと分かる）。

---

## 前提条件

| 項目 | 状態 |
|------|------|
| Mac mini ホスト名 | `<MAC_HOST>` |
| Mac mini Tailscale IP | `<MAC_IP>` |
| Mac mini ユーザー名 | `<MAC_USER>` |
| Tailscale | Mac mini・接続元デバイスの両方にインストール済み |
| mosh（Mac mini 側） | `/opt/homebrew/bin/mosh`（インストール済み） |

### 接続元デバイス一覧（Tailscale 登録済み）

| デバイス | OS | Tailscale IP |
|----------|----|--------------|
| iPad Air 5th | iOS | `<IPAD_IP>` |
| iPhone 13 Pro | iOS | `<IPHONE_IP>` |
| Pixel 8a | Android | `<PIXEL_IP>` |
| Chromebook ASUS | Android | `<CHROMEBOOK_IP>` |

---

## Step 1. 接続元アプリの準備

### Termux（Android）

```bash
# Termux を開いて初回のみ実行
pkg update && pkg install openssh mosh
```

### Prompt 3（iOS）

- App Store から「Prompt 3」をインストール
- mosh は Prompt 3 に内蔵されているので追加インストール不要

---

## Step 2. Mac mini に接続

### 方法 A: mosh（推奨 — 回線が不安定でも切れにくい）

```bash
mosh <MAC_USER>@<MAC_IP>
```

> **補足**: Tailscale の MagicDNS が有効なら IP の代わりにホスト名も使えます：
> ```bash
> mosh <MAC_USER>@<MAC_HOST>
> ```

### 方法 B: SSH（mosh が使えない場合）

```bash
ssh <MAC_USER>@<MAC_IP>
```

---

## Step 3. tmux セッションに接続

Mac mini にログインしたら、以下のコマンドで各 AI セッションに接続できます。

### セッション一覧を確認

```bash
tmux list-sessions
```

出力例：
```
agy: 2 windows (created Tue Jul  7 23:38:21 2026) (attached)
codex: 1 windows (created Fri Jul 10 20:06:20 2026) (attached)
gemma: 2 windows (created Sat Jul 11 15:29:08 2026)
```

### 各セッションに接続（ショートカット）

`.zshrc` にエイリアスが登録済みです。**2 文字で接続できます：**

| エイリアス | 接続先 | 説明 |
|------------|--------|------|
| `ag` | agy | Antigravity（Gemini CLI） |
| `cx` | codex | Codex CLI |
| `gm` | gemma | ローカル LLM（Ollama） |
| `cc` | claude-discord | Claude Code |

```bash
# 例: gemma に接続（セッションが無ければ自動作成 → attach）
gm

# 例: agy に接続
ag

# 例: codex に接続
cx

# 例: claude に接続
cc
```

> **補足**: エイリアスはセッションが無い場合に自動で `ai_session.sh` を呼んで作成してから attach します。
> 既に別のターミナルから attach されている場合は `tmux attach -d -t gemma` で横取りできます。

---

## Step 4. tmux 基本操作（チートシート）

tmux 内での操作は `Ctrl+b` を押してからキーを押します（プレフィックスキー）。

| 操作 | キー | 説明 |
|------|------|------|
| セッションから離脱（detach） | `Ctrl+b` → `d` | セッションは裏で動き続ける |
| ウィンドウ切替（次） | `Ctrl+b` → `n` | 次のウィンドウへ |
| ウィンドウ切替（前） | `Ctrl+b` → `p` | 前のウィンドウへ |
| ウィンドウ一覧 | `Ctrl+b` → `w` | 一覧から選択 |
| スクロールモード | `Ctrl+b` → `[` | 上下キーでスクロール、`q` で戻る |
| セッション一覧 | `Ctrl+b` → `s` | セッション間の切替 |

### 離脱（重要！）

**セッションから出るときは必ず `Ctrl+b` → `d` で detach してください。**
`exit` を打つとセッション自体が終了してしまいます。

---

## よくある操作（コピペ集）

### 接続 → gemma で会話 → 離脱（一連の流れ）

```bash
# 1. Mac mini に接続
mosh <MAC_USER>@<MAC_IP>

# 2. gemma セッションに接続
tmux attach -t gemma

# 3. gemma と会話（普通にテキストを打って Enter）

# 4. 離脱（Ctrl+b → d）
```

### gemma セッションが無い場合（再作成）

Discord の gemma チャンネルで以下を送信：
```
!restart
```
または Mac mini のターミナルで直接：
```bash
~/Developer/discord-tmux-bridge/scripts/ai_session.sh gemma restart
```

### 全セッションの状態を一目で確認

```bash
tmux list-sessions -F '#{session_name}: #{session_windows} windows, #{?session_attached,attached,detached}'
```

---

## トラブルシューティング

### 「connection refused」と出る
- Tailscale が接続元デバイスで起動しているか確認
- Mac mini 側で SSH が有効か確認：`システム設定 → 一般 → 共有 → リモートログイン` が ON

### mosh で接続できない
- Mac mini 側で mosh が入っているか確認：`which mosh`
- ファイアウォールが mosh のポート（UDP 60000-61000）をブロックしていないか確認
- Tailscale 経由なら通常ファイアウォールは問題にならない

### tmux attach で「no session」と出る
- `tmux list-sessions` でセッション名を確認
- Discord で `!restart` を送信してセッションを再作成

### 画面が文字化けする
- Termux：`export LANG=ja_JP.UTF-8` を `~/.bashrc` に追加
- Prompt 3：設定 → Encoding → UTF-8 を選択

---

*最終更新: 2026-07-11*
