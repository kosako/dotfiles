# Config Ownership(設定管理の責務分担)

AI エージェント関連の設定は、管理系統が 2 つ(dotfiles = chezmoi、agent-tools =
build / sync)あり、さらにどちらにも属さない unmanaged なファイル(ユーザー手書き・
ローカル)が存在する。「どこを直すのが正本か」が構造化されていないと、hooks 登録の
ようにどちらの管轄でもなく宙に浮く事象が起きる(#137)。この doc は運用時に 1 枚で
引ける早見表とする。境界の詳細定義は
[ai-environment-boundary](ai-environment-boundary.md)。Issue #138。

## 責務分担表

| 資産 | 正本 | 配布 | 変更フロー |
| --- | --- | --- | --- |
| ハーネス環境設定 `~/.claude/settings.json`(model の既定 / permissions(#538 の local の allow は local の file から)/ hooks **登録** / telemetry の `env`(#523。送り先は local の file)/ plugin / statusLine / tui 等の global preference。`/model` の選択・`modelSettings`・`autoMode` などの手元の key は apply で残す。#360) | dotfiles(`dot_claude/modify_settings.json.tmpl`。modify script) | `chezmoi apply` | dotfiles の Issue + PR |
| Claude Code の新しい session の **model と effort の基準** `~/.config/dotfiles/claude-launch-baseline`(zsh の `claude` 関数が起動のたびに読む 2 行。#539) | dotfiles(`.chezmoidata/profiles.yaml` の `claudeLaunchBaseline`。file は `claude-settings` module が render する。[claude-settings](claude-settings.md)) | `chezmoi apply`(personal のみ。基準を持たない profile では置かない) | dotfiles の Issue + PR(file を直接書き換えても、次の apply で戻る) |
| Codex user 層 hooks **登録** `~/.codex/hooks.json`(safe-gh 誘導の PreToolUse hook・#181、品質ループの PostToolUse / Stop hook・#199、herdr integration の SessionStart hook・#225) | dotfiles(`dot_codex/hooks.json.tmpl`、hooks object は `.chezmoitemplates/agent-hooks-json` で Claude と共有) | `chezmoi apply`(+ Codex で一度 `/hooks` trust。hook 定義を変えるたびに再 trust) | dotfiles の Issue + PR |
| Codex 承認 rules の **baseline** `~/.codex/rules/default.rules`(コマンド allowlist の read-only baseline・#139、作業を捨てる git の prompt と hook の skip の forbidden・#304。gate は `enableAiPolicy` による template 自己 gate) | dotfiles(`dot_codex/rules/default.rules.tmpl`、[ai-policy](ai-policy.md)) | `chezmoi apply`(承認で堆積した grant は drift として見え、apply で baseline に戻る) | dotfiles の Issue + PR。live で足した grant は次の apply で消える |
| Codex の **managed requirements** `/etc/codex/requirements.toml`(`~/.ssh`・`~/.aws` とほかのアプリのデータの置き場の `deny_read`。#641・#686) | dotfiles(中身。repo の `system/codex/requirements.toml`、`codex-requirements` module) | 人が sudo で install(`/etc` は `$HOME` の外なので chezmoi は置かない。[ai-environment-boundary](ai-environment-boundary.md)) | dotfiles の Issue + PR。変えたら同じ手順で置き直す |
| Stream Deck を戻す **launchd の user agent と wrapper** `~/Library/LaunchAgents/local.dotfiles.streamdeck-heal.plist`・`~/.config/dotfiles/streamdeck-heal`(#653) | dotfiles(`streamdeck-heal` module) | `chezmoi apply`(launchctl は呼ばない。道具を組み立てるまで wrapper は何もしない。[streamdeck](streamdeck.md)) | dotfiles の Issue + PR |
| Stream Deck を戻す **道具** `~/.local/libexec/dotfiles/streamdeck-reenum`(と元のコードの sha256 の記録。#653) | dotfiles(元のコード。repo の `system/streamdeck-heal/reenum.c`、`streamdeck-heal` module) | 人が `scripts/streamdeck-heal-build.sh` で組み立てる(chezmoi apply は組み立てない。[streamdeck](streamdeck.md)) | dotfiles の Issue + PR。元のコードを変えたら組み立て直す |
| 開発用ポートを転送する **コマンド** `~/.local/bin/dev-tunnel`(#706) | dotfiles(`dot_local/bin/executable_dev-tunnel.tmpl`、`dev-tunnel` module) | `chezmoi apply`(personal だけ。接続はしない。[dev-tunnel](dev-tunnel.md)) | dotfiles の Issue + PR |
| dev-tunnel の **設定** `~/.config/dotfiles/dev-tunnel.local`(接続先の SSH の alias と固定のポート) | ユーザー手書き | なし(unmanaged・非 tracked。Mac ごと) | 手動のみ(doctor は有無だけを見る。暗号化バックアップ(`backup-paths.yaml`)に載せる) |
| Codex の review / worker 用 **profile file** `~/.codex/agent-tools-review.config.toml`・`~/.codex/agent-tools-worker.config.toml`(agent-tools の personal-codex-review / personal-codex-worker が在るときだけ読む reasoning effort。読まれるのは top-level の model / effort だけ = agent-tools#358。#264 / #299 / agent-tools#339。file 名は agent-tools の公開契約) | dotfiles(`dot_codex/agent-tools-{review,worker}.config.toml.tmpl`、値は `codexReviewEffort` / `codexWorkerEffort`。読むのは agent-tools で、agent-tools は作らず書き換えない。Codex も書き換えない) | `chezmoi apply`(personal のみ。off の profile では配らない) | dotfiles の Issue + PR。file を置かない machine では user config の既定のまま(手で置いてもよい) |
| 品質ループ hook の check **宣言** `~/.config/agent-tools/checks.local.json`(repo 実 path → `edit_checks` / `qa_checks`。#199 / agent-tools#203) | ユーザー手書き | なし(unmanaged・非 tracked) | 手動のみ(agent は read-only。doctor も presence しか見ない。暗号化バックアップに載せる・#544) |
| agent-tools の手元の**設定** `~/.config/agent-tools/` の `public-safety-patterns.local`(public-safety の gate の pattern)・`maintenance-sweep.json`(maintenance sweep の閾値)・`repo-baseline.json`(repo の設定の検査から外す repo)(#544) | ユーザー手書き | なし(unmanaged・非 tracked。読むのは agent-tools) | 手動のみ(dotfiles は中身を読まず、暗号化バックアップ(`backup-paths.yaml`)に載せるだけ。[local-overrides](local-overrides.md)) |
| agent-tools の local の指示の**断片** `~/.config/agent-tools/instructions.local.md`(公開の repo に置けない手元だけの指示。agent-tools#689 / #545) | ユーザー手書き | agent-tools の sync が、Claude Code と Codex の instruction の末尾に足す | 手動のみ(agent は書かない。dotfiles は中身を読まず、暗号化バックアップ(`backup-paths.yaml`)に載せるだけ。状態は agent-tools の doctor が出す) |
| git hook gates の**配線**(`~/.config/git-hook-gates/` の shim + `core.hooksPath` include・#196。gate/dispatcher **実体**は agent-tools) | dotfiles(`private_dot_config/git-hook-gates/`、[git-hook-gates](git-hook-gates.md)) | `chezmoi apply` | dotfiles の Issue + PR |
| Git identity の **reset**(`~/.config/git-profile/identity-reset.gitconfig`。非 personal context の include 直前で identity を空にする・値なし・#202) | dotfiles(`private_dot_config/git-profile/`、[git-identity](git-identity.md)) | `chezmoi apply` | dotfiles の Issue + PR |
| AI agent local-only file の **global gitignore** `~/.config/git/ignore`(`.agent-packets/` packet、`.agent-session-progress/` session 状態と `**/.claude/settings.local.json`。git 既定の excludes 場所・`core.excludesFile` は pin しない・#248) | dotfiles(`private_dot_config/git/ignore`、[git-ignore](git-ignore.md)) | `chezmoi apply`(personal のみ列挙) | dotfiles の Issue + PR。host 固有の除外は各 repo の `.git/info/exclude`(git は global excludes を 1 file しか読まないので `.local` は無い) |
| OpenCode harness の**床** `~/.config/opencode/opencode.json`(permission の secret floor / 外向き ask、autoupdate off、share disabled、instructions・#234) | dotfiles(`private_dot_config/opencode/opencode.json.tmpl`、[opencode-settings](opencode-settings.md)) | `chezmoi apply` | dotfiles の Issue + PR |
| OpenCode の plugin: agent-tools の `~/.config/opencode/plugins/personal-*.js`(safe-gh 誘導・品質ループ。置くこと自体が登録)と herdr の `plugins/herdr-agent-state.js` | agent-tools(`personal-*.js`。sync が配置・更新・撤去)/ herdr(`herdr-agent-state.js`。installer が置く) | agent-tools の sync / `herdr integration install opencode` | 各 repo / herdr 側。dotfiles は触らない。doctor の分担: agent-tools は自分の file と marker 行、dotfiles は plugins dir の配置と二重読込(静的。#263)と、`personal-agent-tools` の init の目印を既存の OpenCode の log から読む確認(#311)。どちらも OpenCode は起動しない |
| OpenCode の local 設定(provider / model / plugin / mcp / TUI。`OPENCODE_CONFIG` が指す file)と auth(`~/.local/share/opencode/auth.json`) | ローカル(git / chezmoi 管理外) | なし(`opencode.local.json` は暗号化バックアップが運ぶ。auth は 1Password が SoR、backup 対象外) | 直接編集 / `/connect` |
| skill・指示文・hook スクリプト**実体**(`~/.claude/skills/`、`~/.claude/agent-tools/`、`~/.codex` への配布物) | agent-tools | agent-tools の build / sync | agent-tools の Issue + PR |
| herdr integration hook **実体**(`~/.claude/hooks/herdr-agent-state.sh`、`~/.codex/herdr-agent-state.sh`。#225) | herdr(`herdr integration install claude\|codex` が配置し、`HERDR_INTEGRATION_VERSION` header で版管理) | herdr の installer(登録は dotfiles が installer と同一形で render。work 機のように settings module が無い profile では installer が登録も持つ) | 手で編集しない(再 install で上書きされる)。herdr 更新後に `herdr integration status` が outdated を出したら再 install |
| herdr の config `~/.config/herdr/config.toml`(組み込み通知 `[ui.toast]` の delivery、表示の設定等。agent-tools の herdr 運用は通知の配信を前提にする・#261) | dotfiles(`private_dot_config/herdr/config.toml`、[herdr-config](herdr-config.md))。同じ dir の `session.json`・log・socket は herdr の実行時状態で管理しない | `chezmoi apply`(personal のみ列挙)。動いている server には `herdr server reload-config` | dotfiles の Issue + PR。herdr は 1 file しか読まないので `.local` は無い(host 固有の設定は managed file に入れる) |
| agent-tools の残量の読み取り口の設定 `~/.config/agent-tools/usage-reader.json`(agent-tools の wrapper `personal-usage-reader` が起動する `argv` と `timeout_sec`。file 名と key は agent-tools の公開契約・agent-tools#385 / #301) | dotfiles(`private_dot_config/agent-tools/usage-reader.json.tmpl`、[agent-tools-usage-reader](agent-tools-usage-reader.md)。読むのは agent-tools で、agent-tools は作らず書き換えない) | `chezmoi apply`(personal のみ列挙。置かない machine では読み取り口なし) | dotfiles の Issue + PR。wrapper は 1 file しか読まず知らない key も不正なので `.local` は無い |
| local の OpenTelemetry backend の定義 `~/.config/otel-lgtm/compose.yaml`(grafana/otel-lgtm の image の版と digest、127.0.0.1 だけに公開する port、named volume。#514) | dotfiles(`private_dot_config/otel-lgtm/compose.yaml`、[otel-backend](otel-backend.md))。Colima の VM と設定(`~/.colima/`)・docker の context(`~/.docker/config.json`)・常駐の登録・container と volume は各 tool の状態で管理しない | `chezmoi apply`(personal のみ列挙)。apply は file を置くだけで、container への反映は人が `docker-compose -f <file> up -d` を実行する | dotfiles の Issue + PR(image の更新は版と digest と test の pin を同じ PR で) |
| local の OpenTelemetry backend の Collector の保管の設定と Grafana の dashboard(`~/.config/otel-lgtm/otelcol/archive.yaml`・`~/.config/otel-lgtm/grafana/`。#517) | dotfiles(`private_dot_config/otel-lgtm/`、[otel-backend](otel-backend.md))。保管の file(`~/.local/share/otel-lgtm/archive/`)は Collector が書く data で管理しない | `chezmoi apply`(personal のみ列挙)。保管の設定と provider は container を作り直すと読まれ、dashboard の JSON は Grafana が読み直す | dotfiles の Issue + PR(dashboard は Grafana の UI では保存できない) |
| Lima の全体の override `~/.colima/_lima/_config/override.yaml`(VM の DNS の port 53 を host に転送しない規則。#658) | dotfiles(`dot_colima/_lima/_config/override.yaml`、[otel-backend](otel-backend.md))。Lima はこの 1 file を Colima のすべての VM に重ねる。`_lima/` のほかの file は Colima と Lima が持つ | chezmoi apply(VM の次の起動から効く) | dotfiles の Issue + PR。規則を変えたら使い捨ての profile で確かめ、VM を起動し直す |
| CI の runner 用の Colima の profile `ci` の設定 `~/.colima/ci/colima.yaml`(VM の大きさ、host の directory を共有しない `mounts: null`、docker の context を切り替えない、port を host に転送しない、host の loopback に届く入口を塞ぐ provision の script、VM の DNS を今の IP に合わせる script、VM の時計を合わせるものを 1 つにする script。#656、#710、#828) | dotfiles(`dot_colima/ci/colima.yaml`、[ci-runner-vm](ci-runner-vm.md))。`~/.colima` のほかの file(default の profile、`_lima/` の状態)と VM の中身は Colima が持つ(管理しない) | chezmoi apply(VM の作成と起動は人が `colima start --profile ci --save-config=false`) | dotfiles の Issue + PR。値を変えたら使い捨ての profile で確かめ、VM を起動し直す |
| CI の runner の自動起動の launchd の user agent `~/Library/LaunchAgents/local.dotfiles.ci-runner.plist` と wrapper `~/.config/dotfiles/ci-runner-autostart`(VM `ci` を起こし、守りと DNS を確かめてから agent-tools の `personal-ci-runner serve` に exec する。#656) | dotfiles(`private_Library/private_LaunchAgents/`、`private_dot_config/dotfiles/`、[ci-runner-autostart](ci-runner-autostart.md))。runner の本体は agent-tools、runner の設定 `~/.config/agent-tools/ci-runner.json` は人、log は管理しない | chezmoi apply(launchd が次の login から読む。今すぐは人が `launchctl bootstrap`) | dotfiles の Issue + PR。launchd の値は試し用の job で測ってから変え、plist を変えたら bootout して bootstrap し直す |
| private-backup の自動の取得の launchd の user agent `~/Library/LaunchAgents/local.dotfiles.private-backup.plist` と wrapper `~/.config/dotfiles/private-backup-auto`(login のときと毎日起動し、前回の完全な自動の backup から 7 日を過ぎたら、手元の main の `private-backup.sh` で取る。#671) | dotfiles(`private_Library/private_LaunchAgents/`、`private_dot_config/dotfiles/`、[private-backup](private-backup.md))。置き場の file `~/.config/dotfiles/private-backup-auto.local` は人、wrapper の記録 `~/.local/state/dotfiles/private-backup-auto.json` と log は wrapper が書き、管理しない | chezmoi apply(launchd が次の login から読む。今すぐは人が `launchctl bootstrap`)。backup を始めるのは人が置き場の file を書いたとき | dotfiles の Issue + PR。plist を変えたら bootout して bootstrap し直す |
| 個人の参照先入りファイル(`~/.claude/CLAUDE.md`、各 repo の `.agent-context.local.md`) | ユーザー手書き | なし(unmanaged。`~/.claude/CLAUDE.md` は暗号化バックアップが運ぶ) | 手動のみ(agent は read-only) |
| マシン固有・動的値(各 project の `.claude/settings.local.json`(Claude が動的許可を書く。user 級 `~/.claude/settings.local.json` は読まれない、#245)、`~/.zshrc.local`、`~/.ssh/config.local` 等の `.local` 系、`~/.config/git/personal.gitconfig`) | ローカル(git / chezmoi 管理外) | なし(一部は暗号化バックアップ #60 が運ぶ) | 直接編集 |
| repo 固有の作業ルール(各 repo の `AGENTS.md`) | 各 repo | — | 各 repo の PR |

補足:

- **hooks は 2 管轄の合流点**(#137 / #181 / #199 / #225): hooks **登録**は dotfiles、スクリプト
  **実体**の配備と path の安定は agent-tools(herdr integration の hook は herdr の installer。
  Codex 側は installer が codex 所有の `config.toml` に `[features] hooks = true` も書く —
  dotfiles 管理外)。どちらか一方だけでは活性化しない。
  品質ループ hook(#199)が宣言した check を走らせるには、さらに **3 つ目の層**としてユーザー所有の
  check 宣言(`checks.local.json`)が要る。宣言の無い repo では、登録・配備済みでも changed-scope-qa は
  無言 no-op で、fast-edit-check は既定の構文チェック(`.rb` と `.sh`。agent-tools#814)だけを走らせる。
  片方を変えるときはもう片方の Issue を確認する。登録先はハーネスごとに異なる:
  Claude は `~/.claude/settings.json` の `hooks` キー、Codex は **別ファイル**
  `~/.codex/hooks.json`(user 層)。Codex の `config.toml` は codex 自身が
  `[hooks.state]` 等を書き込む live ファイルなので **dotfiles は触らない**(登録は
  別ファイルへ分離。backup-paths で運ぶ codex 所有物)。Codex はさらに、登録済みでも
  一度 `/hooks` で trust するまで不活性という段がある(#181。当時は無警告だったが、現行の公式仕様では起動時に
  `/hooks` での確認を促す警告が出る — agent-tools の `docs/runtime-injection-defense.md`)。
- `~/.claude/CLAUDE.md`(ユーザー手書き)から参照される `~/.claude/agent-tools/CLAUDE.md`
  は表の「skill・指示文・hook スクリプト**実体**」行(agent-tools)の配布物。本体と参照先で正本が異なる。
- `settings.json` / `settings.local.json` の 2 層境界の正本は
  [claude-settings](claude-settings.md)。`.local` 系の勝ち方(local-wins /
  managed-wins)は [local-overrides](local-overrides.md)。

## どこを直すか(判定)

1. ハーネスの振る舞い(model の既定 / permission / hooks 登録 / sandbox / plugin /
   statusLine 等の global preference)を変えたい →
   dotfiles の template を変更して PR。live の `~/.claude/settings.json` を直接編集
   しない(managed-wins。`chezmoi apply` で戻る)。新しい session の model と effort は、
   `.chezmoidata/profiles.yaml` の `claudeLaunchBaseline` を変えて PR(#539)。`/model` で変えても、次に
   zsh から `claude` で始めた session は基準に戻る。apply で残る live の `model`(#360)が効くのは、起動のときに model を
   明示せず、関数も基準の `--model` を足さないとき(足さない条件は [shell](shell.md#claude-の新しい-session-の基準539))。
2. skill / 指示文 / hook スクリプトの中身を変えたい → agent-tools(herdr hook の body は herdr の
   release。手で編集しない — `herdr integration install` で上書きされる)。
3. 参照先・個人 context を変えたい → ユーザー手書きファイル(agent は書き換えず、
   必要なら更新をサジェストするに留める)。
4. マシン固有・一時的な調整をしたい → `.local` 系に直接書く。
5. この repo での作業ルールを変えたい → `AGENTS.md`(PR)。

## 管理に乗せてはいけないファイル

ここでの「管理」は chezmoi 管理(= public repo に source を置く)を指す。以下は
将来 module を広げるときも管理対象にしない:

- **認証・トークン類**: 各エージェントの credential / auth ファイル
  (例: `~/.codex/auth.json`。secret の SoR は 1Password、#78)、keychain / keyring が
  持つ値、ライセンストークン。
- **履歴・セッションデータ**: `~/.claude/` 配下の history / projects / sessions /
  shell-snapshots / cache 等、`~/.codex/` の sessions / log。機微(実行コマンド・
  local path・貼られた secret)を含みうるうえ、tool が所有して常時書き換えるため
  managed にすると恒常 drift になる(#93 と同じ構造)。
- **外部ナレッジツールの参照先を含む個人ファイル**: `~/.claude/CLAUDE.md`、
  `.agent-context.local.md`、agent memory。参照先を tracked file に入れない
  public-safety 規約([secrets](secrets.md)、AGENTS.md)による。

暗号化バックアップ(#60、[private-backup](private-backup.md))は別レイヤ: 上記の
うち「新マシンで再現したい、public repo に置けない private / local 設定」は
`.chezmoidata/backup-paths.yaml` で運べる(例: `.codex/config.toml`。アーカイブは
secret を含みうる前提で age 暗号化する)。ただし credential そのものは backup にも
入れない(SoR は 1Password。`auth.json` を意図的に除外している経緯は #78)。

人が手で書き、ほかに copy の無い home の file を新しく使い始める PR は、同じ PR で `backup-paths.yaml` に足す。
載せないなら、理由をその file の docs に書く(#751。載せ忘れても、doctor の表示は「完全」のままで気付けない)。

## `.chezmoiignore` への先置きはしない(検討結果)

禁止ファイルの pattern を `.chezmoiignore` に先置きする案(#138)は**採用しない**:

- 本当の被害は「credential・参照先が public repo の履歴に入る」ことで、それは
  **commit 時**に発生する。`.chezmoiignore` が守れるのは apply 層(home への伝播)
  だけで、被害の起きる層を守らない。
- 防波堤は本 doc の明文リスト + PR での public-safety レビュー(人間の責務。
  [claude-settings](claude-settings.md) の規約と同じ)が担う。
- 実際に managed path に隣接して混入しやすい `~/.claude/settings.local.json` は、
  `.chezmoiignore` が allowlist(#207: 宣言した file 以外は通さない)になったことで
  個別の ignore 行なしに管理外が保たれる。禁止 file の網羅列挙は実効の薄い宣言を
  増やすだけで、「決定済み不使用の dormant 配線は残さない」基準(#145、
  [policy-model](policy-model.md))とも整合しない。allowlist はこの決定と矛盾しない:
  特定の禁止 file を列挙する層ではなく、「module が宣言した file だけを apply する」
  一般契約であり、守る対象も apply 層のまま(commit 層の防波堤は上記のとおり)。

関連: [ai-environment-boundary](ai-environment-boundary.md)(dotfiles / agent-tools の
境界定義)、[claude-settings](claude-settings.md)(settings.json の 2 層)、
[local-overrides](local-overrides.md)(`.local` の規約)、
[private-backup](private-backup.md)(暗号化バックアップ)、
[secrets](secrets.md)(secret の供給方式)。Issue #138。
