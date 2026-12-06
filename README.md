# claude-call

Mac で動いている複数の Claude Code の対話セッションに、Apple Watch から電話のように音声でつなぐ。

## 概要

Watch はマイクとスピーカーと画面だけを担う。音声認識・音声合成・判断は、すべて Mac 上の常駐プログラム（以下「中継」）が行う。外部の音声 API は使わず、Swift の標準機能だけで書かれている（サードパーティのライブラリは無い）。

- Watch のアプリから一覧のセッションに発信し、話した内容を Claude に届け、応答を読み上げてもらう。
- 離席中に Claude の作業が終わる、または許可が必要になると、Watch が着信として鳴る。
- 許可が必要な操作には、Watch 画面の「許可」「拒否」ボタンで答える。
- iPhone は使わない。着信・応答・会話・終了が Watch だけで完結する。

## 仕組み

```
Apple Watch ── HTTPS / WebSocket ── Cloudflare Tunnel ── 中継（Mac、127.0.0.1）── Claude Code
                                                              ├ 音声認識（SpeechTranscriber、ja_JP）
                                                              ├ 音声合成（AVSpeechSynthesizer、ja-JP）
                                                              └ APNs へ VoIP プッシュ（着信）
```

`claude-call` は 1 つの実行ファイルで、次のサブコマンドを持つ。

| サブコマンド | 役割 |
| :-- | :-- |
| `setup` | 設定・鍵・LaunchAgent・Claude Code 用の設定を書き出す |
| `relay` | Mac 常駐の中継を起動する |
| `channel` | Claude Code に接続するチャネル（MCP stdio サーバー）を起動する |
| `hook` | Claude Code のフックとして出来事を中継へ伝える |

- Claude Code へは、チャネル（`--dangerously-load-development-channels`）とフック（Stop・UserPromptSubmit・PreToolUse）で接続する。稼働中の対話セッションに、任意のタイミングで発話を届け、許可依頼にも答えられる。
- チャネルとフックが中継と話す口は、Unix ソケットだけ。TCP は使わない。
- セッションは claude プロセスの PID で見分ける。
- 音声は、上り・下りとも 16,000 Hz・モノラル・16bit 整数・リトルエンディアンの PCM を、WebSocket のバイナリメッセージで送る。言語は日本語に固定している。
- Watch アプリは watchOS 26.0 以上、Mac 側は macOS 26.0 以上。

## 必要なもの

- macOS 26 の Mac
- watchOS 26 の Apple Watch（iPhone とペアリング済み）
- 有料の Apple Developer Program
- Cloudflare で DNS を管理しているドメイン（と `cloudflared`）
- Claude Code
- Xcode 26。Watch アプリを実機へ入れるには、Xcode の Settings > Components で watchOS プラットフォームを導入しておく。

## セットアップ

1. Mac 側をビルドする。

   ```sh
   swift build -c release
   ```

2. APNs の認証キーを作る。Apple Developer の Keys で APNs を有効にした鍵を作り、.p8 ファイル、Key ID、Team ID を控える。Watch アプリの bundle id も決めておく。

3. 設定を生成する。実行ファイルは**絶対パス**で実行する。設定の中の実行ファイルの場所が、このパスから決まるため。

   ```sh
   "$PWD/.build/release/claude-call" setup \
     --host <公開ホスト名> --team-id <Team ID> --key-id <Key ID> \
     --key-file <AuthKey.p8 のパス> --bundle-id <Watch アプリの bundle id>
   ```

   書き出すもの:

   - `~/.config/claude-call/`（ディレクトリは 0700）の `config.json`・`AuthKey.p8`・`watch.xcconfig`・`mcp.json`・`settings.json`（ファイルは 0600）
   - `~/Library/LaunchAgents/com.claude-call.relay.plist`
   - ログの置き場所 `~/Library/Logs/claude-call/`

   アクセス用のトークン（64 桁の 16 進数）は、ここで生成される。既存の設定があれば、何も書かずに中断する。鍵が P-256 の秘密鍵として読めない場合も中断する。ポート（初期値 8765）、離席とみなす無操作の秒数 `idleSeconds`（初期値 120）、APNs の環境 `apnsEnvironment`（初期値 `development`）は `config.json` を編集して変える。

4. Cloudflare Tunnel を用意する。

   ```sh
   cloudflared tunnel login
   cloudflared tunnel create claude-call
   cloudflared tunnel route dns claude-call <公開ホスト名>
   ```

   `~/.cloudflared/config.yml` に、転送規則を 1 つだけ書く。それ以外は 404 にする。

   ```yaml
   tunnel: claude-call
   credentials-file: ~/.cloudflared/<トンネルの ID>.json
   ingress:
     - hostname: <公開ホスト名>
       service: http://127.0.0.1:8765
     - service: http_status:404
   ```

   `credentials-file` には、`cloudflared tunnel create` が表示したファイルの絶対パスを書く。続けて、ログイン時に起動させる。

   ```sh
   sudo cloudflared service install
   ```

5. 中継を常駐させる。

   ```sh
   launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.claude-call.relay.plist
   ```

   ログは `~/Library/Logs/claude-call/relay.log`（ログの読み方は「ログの読み方」を参照）。設定を作り直したときは `launchctl bootout gui/$(id -u)/com.claude-call.relay` で止めてから、もう一度 bootstrap する。

6. Watch アプリを入れる。

   ```sh
   ln -s ~/.config/claude-call/watch.xcconfig Watch/Local.xcconfig
   open Watch/ClaudeCall.xcodeproj
   ```

   Xcode でスキーム `ClaudeCall` を選び、ペアリング済みの Watch へ Run する。接続先とトークンはビルド時に埋め込まれるので、設定を作り直したら Watch アプリもビルドし直す。一度起動し、マイクの許可と、画面の「着信: 登録済み」の表示を確かめる。

7. Claude Code を、通話の対象にしたい端末で次の alias から起動する。`~/.zshrc` などに書く。

   ```sh
   alias claude-call-code='claude \
     --mcp-config ~/.config/claude-call/mcp.json \
     --settings ~/.config/claude-call/settings.json \
     --dangerously-load-development-channels server:claude-call'
   ```

   起動時に確認ダイアログが出るので、許可する。過去の会話は、同じ alias に `--resume` を付けて開く。この alias で起動したセッションだけが Watch の一覧に出る。

## 使い方

- **発信**: Watch アプリの一覧からセッションを選ぶ。最初にプロジェクト名が読み上げられ、続けて保留中の応答（古い順）と許可依頼が読み上げられる。
- **会話**: 話し終えて約 1 秒の無音で、1 回分の発話として Claude へ送る。画面の字幕に、認識結果と応答文が出る。読み上げ中も、マイクは送り続けている。
- **割り込み**: 読み上げ中に話し始めると、読み上げがすぐ止まる。
- **許可**: 許可が必要な操作は、「許可の依頼です。…」と読み上げられ、画面に実際の入力が「実行される内容」として全文出て（スクロールで読める）、その下に説明（Claude が書いたもの）と「許可」「拒否」のボタンが出る。依頼が複数あるときは届いた順に 1 件ずつ出る。表示が切り替わってから 1 秒間はボタンが押せない。ボタンだけで答える。声の「はい」では答えない。
- **終了**: 通話を切っても、Claude の作業は続く。
- **着信**: 離席中に、短い作業の完了や許可依頼が届くと、Watch がプロジェクト名で鳴る。応答すると、保留中の内容が読み上げられる。

## 通話の振る舞い

| 状態 | 聞くもの・見るもの | 保留と着信 |
| :-- | :-- | :-- |
| 通話なし・PC の前 | 何も起きない | Stop の本文は捨てる。許可依頼は保留する（着信なし）。AskUserQuestion は通常どおり |
| 通話なし・離席中 | Watch が鳴る（相手名はプロジェクト名） | Stop の本文と許可依頼を保留し、着信の規則で鳴らす。AskUserQuestion は拒否され、Claude は文章で質問する |
| 呼び出し中（プッシュ送信後、通話前） | 着信画面 | 届いた項目は保留に加わる。応答すれば全部聞ける |
| 通話開始 | 最初にプロジェクト名、続けて保留中の応答（古い順）と許可依頼を読み上げる。許可依頼はボタンも出る。作業中なら「作業中です」と言い、待機音を流す | 読み上げた応答は保留から消える |
| 通話中・Claude 待機中 | 話す → 約 1 秒の無音で送信 → 待機音（3 秒おき）→ 応答を読み上げ。字幕に認識結果と応答文が出る | ― |
| 通話中・Claude 作業中 | 話した内容は送られ、「作業が終わったら伝えます」と告げて待機音が続く。今のターンの応答が先に読まれ、続いてキューの発話への応答が読まれる | ― |
| 通話中・許可依頼 | 「許可の依頼です。<ツール名>。<説明>」と読み上げ、画面に許可・拒否のボタンが出る。押すと答えを返し、ボタンが消え、待機音に戻る | 許可依頼はこのセッションの未決として残る |
| 通話中・別のセッションの出来事 | 「<プロジェクト名>から通知があります」と短く告げる（本文は読まない） | 離席中なら保留し、通知済みにする（通話後に鳴らさない）。一覧の件数で分かる |
| 読み上げ中・待機音中に話し始めた | すぐ止まる（読み上げ中と読み上げ待ちを捨てる） | ― |
| 通話を切る（ターンの途中も含む） | ― | 認識途中の発話は確定させて送る。Claude には何も伝えない。セッションと処理は続く。その後の Stop は「通話なし」の行に従う |
| PC を離れて間もなく（`idleSeconds` 未満で）通話し、切った後に応答が届く | Watch が鳴る | 通話の後に Mac を操作していないので離席とみなし、応答を保留して鳴らす。AskUserQuestion も拒否される |
| セッションが終わる | 中継が理由を添えて通話を閉じ、Watch は通話を終える | セッションの保留を捨てる |

規則:

- **離席**: 次のいずれかなら離席とする。5 秒おきに調べる。
  - 操作の無い時間が `idleSeconds` 以上
  - 画面がロックされている
  - Mac を最後に操作した時刻より後に、Watch の通話が始まっている
- **着信**: 離席中で、通話中でなく、前回の着信から 60 秒以上たっていて、未通知の項目があるとき、最も古い項目を持つセッションで 1 回鳴らす。1 つの項目につき着信は 1 回だけ。
- **保留の破棄**: PC の前に戻ったら、保留中の応答を捨てる。許可依頼は、答えが出る・そのセッションの次の Stop が届く・セッションが切れる、のいずれかまで保留する。
- **読み上げ文**: コードブロックは「（コードは省略）」、URL は「（URL）」に置き換え、見出し・箇条書き・強調・表の記号を除く。本文が空なら読み上げない。
- **スリープ**: 接続中のセッションが 1 つでもある間、中継が Mac のアイドルスリープを防ぐ。ディスプレイのスリープと画面ロックは妨げない。

## セキュリティ

中継はインターネットに公開された Claude Code の遠隔操作口になる。cloudflared は 127.0.0.1 から接続してくるため、ループバックからの接続も信頼しない。

- 127.0.0.1 だけで待ち受ける。
- 全要求（WebSocket への切り替えを含む）でトークンを一定時間比較で照合し、合わなければ本文なしの 401 を返し、状態を一切変えない。
- ヘッダーは 16 KB、本文は 64 KB を上限とする。10 秒以内に要求が届かない接続は切る。
- ログに、トークン・APNs 鍵・端末トークンの値と、応答の本文を出さない。発話は先頭 30 文字までに限る。
- チャネルとフックは、0700 のディレクトリに置いた Unix ソケット（0600）だけを使う。
- `~/.config/claude-call/` は 0700、中の秘密のファイルは 0600。中継は起動時に権限と必須の値を確かめ、外れていれば理由を表示して起動しない（自動では直さない）。
- 許可の答えは、通話中のセッションに保留中の request_id（形式 `[a-km-z]{5}`）に対するものだけをチャネルへ渡す。Watch の「許可」「拒否」ボタンの明示的なタップだけが答えになる。
- 接続先とトークンは Watch アプリの Info.plist に入る。Watch を紛失したときと入れ替えるときは、設定を作り直し（既存の `~/.config/claude-call/` を退避して `setup` をやり直す）、Watch アプリを入れ直す。
- `Watch/Local.xcconfig`、`*.p8`、`config.json`、`device.json` は git で管理しない。

## 実機での確認手順

次の手順は、実機でしか確認できない。**まだ実施していない（未検証）**。上から順に確かめ、失敗したら、その段で止める。特に 0 と 1 は、あとの前提になる。

0. Mac だけで確かめる。
   - alias で起動すると確認ダイアログが出て、`/mcp` で claude-call が接続済みになる。
   - トンネル経由の `curl -H "Authorization: Bearer <トークン>" https://<ホスト名>/sessions` に、そのセッションが 1 つだけ出る。
   - トークン無しでは 401 になる。
   - 許可が必要な操作を頼んでダイアログを出すと、`/sessions` のそのセッションの `pending` が 1 になる。許可の依頼は、チャネルとして登録されたセッションにしか届かないので、これで登録まで確かめられる。
1. Watch アプリを起動すると「着信: 登録済み」になる（PushKit のトークンが取れて登録された）。**watchOS で VoIP プッシュが使えず、ここで失敗した場合は、ここで止める。** 代わりの仕組みは用意していない。
2. 一覧から発信すると通話がつながり、プロジェクト名が聞こえる。話した内容が Claude に届き、応答が読み上げられる。
3. 読み上げ中に話し始めると、約 1 秒以内に読み上げが止まる。Claude 自身の声を自分の発話として拾わない（エコー除去が効いている）。
4. Claude の作業中は待機音が聞こえる。作業中に話すと「作業が終わったら伝えます」と言われ、ターンの後に答えが返る。
5. 通話を切っても Claude の作業は続き、端末に影響が無い。
6. 短い作業を頼んでから画面をロックすると、完了時に Watch がプロジェクト名で鳴る。応答すると結果が読み上げられる。PC の前で操作している間は鳴らない。
7. 許可が必要な操作を頼んで離席すると鳴る。応答すると許可依頼が読まれ、画面の「許可」で作業が進み、「拒否」で止まる。
8. 離席中に Claude が質問しようとすると、AskUserQuestion ではなく文章の質問として読み上げられる。声で答えられる。
9. iPhone を取り出さずに、着信・応答・会話・終了が Watch だけで完結する。

### ログの読み方

手順の成否は、出来事の記録で判定する。

- **中継**: `~/Library/Logs/claude-call/relay.log`（`tail -f` で追う）。1 出来事 1 行で、時刻（`yyyy-MM-dd HH:mm:ss.SSS`）に続けて内容が並ぶ。セッションの登録・解除、端末トークンの登録、着信の判断（鳴らす、または鳴らさない理由。在席中・通話中・前回の着信から 60 秒以内・未通知の項目なし。理由が変わったときだけ出る）と APNs の結果（HTTP ステータスと理由。端末が未登録のときは送信失敗の行にそう出る）、通話の開始・終了、確定した発話（先頭 30 文字）、割り込み、読み上げの開始、許可依頼の到着・回答・破棄、フックの判定、離席判定の切り替わり（離席・在席）が出る。
- **Watch**: `os.Logger` で記録する。Mac の Console.app で Watch を選び、検索欄で `subsystem:<バンドル ID>` を指定する（`category:push` `call` `socket` `audio` でさらに絞れる）。ターミナルでは `log stream --predicate 'subsystem == "<バンドル ID>"'` でも読める。PushKit の登録開始とトークン取得（無ければ失敗）、端末の登録、VoIP プッシュの受信と着信の報告、CallKit の各動作、WebSocket の接続・切断、音声エンジンの開始・停止が出る。

待ち時間の目標: 割り込みから再生停止まで約 1 秒以内、Stop の受信から読み上げ開始まで約 2 秒以内、話し終えてから送信まで約 1.5 秒以内。

## 制約

- Claude Code の Channels は research preview で、チャネルは `--dangerously-load-development-channels` で読み込む。起動のたびに確認ダイアログが出る。
- Claude のターンは、数秒から数分かかり、途中で中断できない。ターン中の発話はキューに入り、ターンの終わりに届く。
- 端末で Esc を押して中断したターンは Stop が来ないため、次のターンが終わるまで「作業中」の表示のままになる。
- AskUserQuestion は、通話中と離席中は拒否される。Claude は文章で質問し、声で答える。
- Mac のふたを閉じると眠る（外部ディスプレイ接続時を除く）。眠っている間は、作業も着信も止まる。
- エコー除去（マイクの VoiceProcessing）の効きは、実機で確かめるまで分からない。効かない場合は、Claude 自身の声を発話として拾い、割り込みが誤って起きる。
- 保留はメモリに置くので、中継を再起動すると消える。
- 日本語だけを扱う。

## 開発

```sh
swift build           # ビルド
swift test            # 全テスト
swift test list       # テストの一覧
```

テストは一時の `HOME` と偽の Watch・偽のチャネルを使い、実在の `~/.config/claude-call` には触れない。Watch アプリは Xcode でビルドする。コマンドラインでは、次のとおり確かめられる（`Watch/Local.xcconfig` が必要）。

```sh
xcodebuild -project Watch/ClaudeCall.xcodeproj -target ClaudeCall -sdk watchos \
  CODE_SIGNING_ALLOWED=NO build
```

### シミュレーターでの通し検証

```sh
scripts/simulator-e2e.sh
```

watchOS シミュレーターの Watch アプリと Mac 用の試験クライアントで、**常駐している本番の中継**を相手に通話を通しで確かめ、各段の PASS / FAIL を出す。1 つでも FAIL なら終了コード 1。

前提:

- 中継が LaunchAgent で動いていて、`Watch/Local.xcconfig` の接続先から `/sessions` に届く（トンネルを含む）。
- `Watch/Local.xcconfig` がある（「セットアップ」の 6）。
- watchOS 26 のシミュレーターが `claude-call-watch` の名前で作ってある（別の名前なら環境変数 `SIM_NAME`）。
- `claude` が使え、alias と同じ設定（`~/.config/claude-call/` の `mcp.json` と `settings.json`）がある。

段:

1. シミュレーターの起動、ビルド（`ClaudeCall` スキームの UI テストを含む）、インストール
2. テスト用の claude を、使い捨ての一時ディレクトリで alias と同じ引数で起動する（プロジェクト名は `cc-e2e-…`）
3. UI テスト（`Watch/UITests`）: 起動、登録済みの表示、テスト用セッションが一覧に出る、発信して通話画面になり中継のログに「通話開始」が出る（切ると「通話終了」も出る）
4. 音声なしで切断しても通話が終わる
5. 音声の往復: 合成した発話を送り、認識された発話・Claude の応答の字幕・応答の音声が戻る

終わると、起動した claude とアプリを止め、シミュレーターが停止していたなら停止に戻し、`~/.config/claude-call/device.json` を元に戻す（元が無ければ消す）。シミュレーターは偽の端末トークンを中継へ登録するため、実行中は `device.json` が上書きされる。実行中は実機への着信が届かない。

シミュレーターでは、VoIP 着信・マイク入力・エコー除去は確かめられない（CallKit の `didActivate` が来ず、入力の形式が 0 Hz になる）。これらは上の「実機での確認手順」で確かめる。マイクが使えないときは、アプリが画面とログ（カテゴリ `audio`）にそう出し、受話だけが続く。
