# dotfiles

Mac 用のポータブル開発環境を [chezmoi](https://www.chezmoi.io/) で管理する personal repository。

ねらいは「どこでも同じ設定にする」ことではなく、**個人 / 会社 / クライアント / sandbox / AI agent の環境が、Git identity・secret・install policy・AI agent 権限の面で混ざらないこと**を最優先にすること。便利さよりも、境界を壊さないことを優先する。

> personal project だが repository は public。会社名・クライアント名・内部 URL・secret は core に一切含めない方針で運用している(後述の「安全モデル」)。

## なぜ

複数の環境(個人 Mac・会社 Mac・クライアント案件・実験用・AI agent 用)を扱うと、こういう事故が起きやすい。

- 会社の commit に個人のメールアドレスが乗る(またはその逆)。
- 会社マシンで個人用の package を勝手に入れる、secret に触れる。
- credential 入りの remote URL を push してしまう。
- AI agent が触ってよい範囲が曖昧なまま広がる。

この repository は、これらを**設定の作りからして起きにくく**する。project の置き場所(`~/src/<context>/`)で自動的に切り替わるのは Git identity で、secret access・install・AI agent の権限は machine の profile で決まる(下の「ディレクトリ規約」と [docs/policy-model.md](docs/policy-model.md))。

## いま管理しているもの

personal project として段階的に作っている。現時点の実装状況は次のとおり。

| 領域 | 状態 |
| --- | --- |
| Git identity 分離(context 別、fail-closed、[docs/git-identity.md](docs/git-identity.md)) | 実装済み・実機適用済み |
| policy / capabilities / profile 検証(fail-closed、[docs/policy-model.md](docs/policy-model.md)) | 実装済み |
| environmentKind による capability と module の制約の強制 | 実装済み |
| supply-chain([git credential scan](docs/supply-chain-git.md) / [npm hardening](docs/supply-chain-npm.md) / [Corepack policy](docs/supply-chain-corepack.md)) | 実装済み・実機適用済み(#91) |
| mise runtime([docs/runtime.md](docs/runtime.md)) | 実装済み・実機適用済み |
| doctor / preflight(report-only の健康診断、[scripts/README.md](scripts/README.md)) | 実装済み |
| software catalog + install action(dry-run 既定、[scripts/README.md](scripts/README.md) の「install-packages.sh」) | 実装済み・運用中(#53) |
| private backup(age 暗号化・verify/restore、[docs/private-backup.md](docs/private-backup.md)) | 実装済み・運用中(#60) |
| agent-tools との report-only 連携([docs/ai-environment-boundary.md](docs/ai-environment-boundary.md)) | 実装済み(personal で opt-in 済み、#73) |
| zsh(shell-extra)+ starship の管理([docs/shell.md](docs/shell.md)) | 実装済み・実機適用済み(#96) |
| Claude Code settings(personal の public-safe な settings.json、[docs/claude-settings.md](docs/claude-settings.md)) | 実装済み・実機適用済み(personal のみ) |
| Codex CLI settings(user 層 `~/.codex/hooks.json` の hook 登録 + 承認 rules の read-only baseline `~/.codex/rules/default.rules` + agent-tools の review / worker 用 profile file `~/.codex/agent-tools-{review,worker}.config.toml`(#264)。`config.toml` は codex 所有なので管理しない、[docs/ai-policy.md](docs/ai-policy.md) の「権限方針の正本と管理点」) | 実装済み・実機適用済み(personal のみ、#139/#181/#264) |
| OpenCode settings(`~/.config/opencode/opencode.json` の permission の床・`autoupdate: false`・share 無効。auth / model は local、[docs/opencode-settings.md](docs/opencode-settings.md)) | 実装済み・実機適用済み(personal のみ、#234。plugin による hook parity は Phase 2 として agent-tools#295) |
| Git signing(SSH 署名 + 1Password、opt-in、[docs/git-identity.md](docs/git-identity.md) の「SSH 署名」) | 実装済み・実機適用済み(#85/#97) |
| VS Code settings の管理 | 管理しない(未使用のため見送り #16、dormant 配線も削除済み #145) |
| SSH(ssh-1password)の管理([docs/ssh.md](docs/ssh.md)) | 実装済み・実機適用済み(personal のみ、#17/#121) |
| GitHub injection 防御(secret floor / MCP deny / safe-gh 誘導 hook の登録、steering 層で enforcement 境界ではない。hook・reader の実体は agent-tools、[docs/policy-model.md](docs/policy-model.md) の「GitHub injection guard」) | 実装済み・実機適用済み(personal のみ、#119 Phase 2 と #137/#181。epic #119 と #131 は close 済み。OS egress firewall は #188 に切り出し、需要が無いので not planned で close、write-gate hook / 制限 context の launcher は未実装で追跡 issue なし) |
| Git hook gates 配線(commit 境界の public-safety / git-identity / AI trailer gate、実体は agent-tools、[docs/git-hook-gates.md](docs/git-hook-gates.md)) | 実装済み・実機適用済み(personal のみ、#196/#239) |
| 品質ループ hook 配線(PostToolUse fast-edit-check / Stop changed-scope-qa、実体は agent-tools・宣言は `checks.local.json`、[docs/policy-model.md](docs/policy-model.md) の「quality loop hooks」) | 実装済み・実機適用済み(personal のみ、#199) |
| herdr integration hook 配線(SessionStart → herdr-agent-state.sh、実体は `herdr integration install` が配置・版管理、[docs/policy-model.md](docs/policy-model.md) の「herdr integration」) | 実装済み・実機適用済み(personal のみ、#225) |
| Git global ignore(AI agent の local-only file `.agent-packets/` / `.agent-session-progress/` / `.claude/settings.local.json` を全 repo から除外、[docs/git-ignore.md](docs/git-ignore.md)) | 実装済み・実機適用済み(personal のみ、#248) |
| herdr config(UI の設定と OS 通知の配信先、[docs/herdr-config.md](docs/herdr-config.md)) | 実装済み・実機適用済み(personal のみ、#261) |
| agent-tools の残量の読み取り口の設定(`usage-reader.json`、[docs/agent-tools-usage-reader.md](docs/agent-tools-usage-reader.md)) | 実装済み・実機適用済み(personal のみ、#301) |
| local の OpenTelemetry backend の定義(grafana/otel-lgtm の compose file。image は版と digest で固定、port は 127.0.0.1 だけ、[docs/otel-backend.md](docs/otel-backend.md)) | 実装済み・実機適用済み(personal のみ、#514) |
| AI agent の telemetry の dashboard と、再収集のための生データの保管(Grafana の provisioning、Collector の file の出力、[docs/otel-backend.md](docs/otel-backend.md)) | 実装済み・実機適用済み(personal のみ、#517) |
| CI の self-hosted runner 用の Colima の profile `ci`(host の directory を共有せず、container から host の loopback に届く入口を塞ぎ、VM の DNS を起動のたびに今の IP に合わせ、VM の時計を合わせるものを 1 つにする、[docs/ci-runner-vm.md](docs/ci-runner-vm.md)) | 実装済み・実機適用済み(personal のみ、#656。VM の作成は人が行う。設定の変更は、VM を起動し直すまで効かない) |
| CI の self-hosted runner の login のときの自動起動(launchd の user agent が VM `ci` を起こし、守りと DNS を確かめてから runner を起動する、[docs/ci-runner-autostart.md](docs/ci-runner-autostart.md)) | 実装済み・実機適用済み(personal のみ、#656) |
| private backup の自動の取得(launchd の user agent が login と毎日起動し、前回の完全な自動の backup から 7 日を過ぎたら取る、[docs/private-backup.md](docs/private-backup.md)) | 実装済み・実機適用済み(personal のみ、#671。置き場の file は人が書く) |
| 別の Mac の開発サーバーを手元の同じ localhost のポートに SSH で転送する CLI `dev-tunnel`([docs/dev-tunnel.md](docs/dev-tunnel.md)) | 実装済み・実機適用済み(personal のみ、#706。設定の file は人が書く) |
| アプリから外れた Stream Deck を、ソフトからの再認識で戻す launchd の job([docs/streamdeck.md](docs/streamdeck.md)) | 実装済み・実機適用済み(personal のみ、#653。道具は人が組み立てる) |
| Codex の managed requirements(`~/.ssh` などの読み取りを止める、[docs/ai-environment-boundary.md](docs/ai-environment-boundary.md)) | 実装済み・実機適用済み(personal のみ、#641。file は人が sudo で置く) |
| GitHub の HTTPS の credential helper を gh にする設定([docs/git-identity.md](docs/git-identity.md)) | 実装済み(work のみ、#492) |

「実機適用済み」は、現時点でこの author の Mac 上で managed file が実際に稼働しているという意味(実機の状態は repo からは検証できないので、この列は運用記録。repo 側で機械検証されるのは managed template と render / test の整合まで)。VS Code は未使用のため管理しない(#16。dormant 配線も #145 で削除)。SSH の移行手順は [docs/ssh.md](docs/ssh.md)。

## 考え方

```text
profile + environmentKind + modules + capabilities + policy
```

- **profile**: 用途別プリセット(`personal` / `work`)。選びやすさのための入口で、権限そのものではない。
- **environmentKind**: `personal` / `work` / `client` / `sandbox` / `agent` の環境種別。許可される capability と、入れてよい module に制約をかける(下記)。profile があるのは `personal` と `work` だけで、ほかの 3 つは制約だけを先に決めてある。
- **modules**: 機能単位。`paths:` で管理対象 file を宣言し、`.chezmoiignore`(allowlist: 宣言した file とその祖先 directory だけを通し、宣言外の source はどの profile にも apply しない)の生成を駆動する。
- **capabilities**: 実際に許可する操作・副作用(install、secret access、npm hardening mode など)。module が `requires:` で capability を条件にしていれば、その値も満たしたときだけ有効になる。条件の無い module は、profile に列挙しただけで有効になる。
- **policy**: 何を許可・禁止するかの判断基準([docs/policy-model.md](docs/policy-model.md))。

### environmentKind は制約を強制する

environmentKind は飾りラベルではない。`validate-policy.sh` が、環境種別が禁止する capability と、その環境に入れない module の列挙を **hard fail** で検査する(違反した PR は CI で止まる)。`install-packages.sh` と `private-backup.sh` も、実行時に、capability の同じ表で違反した profile を拒否する(#357)。

例えば work の profile は、package と GUI app の install、secret access、network tunnel を許可できない。`npmHardeningMode=off` も選べない。環境種別ごとの表は [docs/policy-model.md](docs/policy-model.md) の「environmentKind の制約」にある。

## ディレクトリ規約

開発 project はここに置く。この階層を Git identity・secret access・install policy・AI agent policy の判定基準にする。ただし配置で自動的に切り替わるのは Git identity(下記の `includeIf "gitdir:..."`)だけで、secret access・install・AI agent の権限は machine の profile の capability で決まる([docs/policy-model.md](docs/policy-model.md))。directory ごとの AI の扱いは [docs/ai-policy.md](docs/ai-policy.md) の「Directory Policy」に従う運用上の基準である。

```text
~/src/personal/<repo>
~/src/work/<org>/<repo>
~/src/client/<client>/<repo>
~/src/sandbox/<repo>
~/src/agent/<repo>
```

例えば `~/src/work/...` 配下では work の Git identity が自動で選ばれ、`~/src/` の外では identity が解決されず commit が(意図的に)失敗する。例外は personal だけで、remote が `github.com/kosako/**` の repo は `~/src/` の外に clone しても personal identity が当たる(remote URL による二次判定)。

`~/src` の外で commit したい場合の解除方法(repo ごとに `user.name` / `user.email` を設定する)と、非標準配置で doctor / preflight の自動検査から外れる範囲は [docs/directory-convention.md](docs/directory-convention.md) の「許容された非標準配置」を、identity の解決規則(remote URL による二次判定を含む)は [docs/git-identity.md](docs/git-identity.md) を参照。

## Quickstart

### 前提

- [chezmoi](https://www.chezmoi.io/)(home file の apply)
- [mikefarah/yq](https://github.com/mikefarah/yq) v4(policy script が使用。自動の backup には 4.54.1 以降が要る)
- macOS

この repository は `~/dotfiles` に置く前提で運用している(下の手順の `--source ~/dotfiles` もこれに合わせている)。dotfiles 本体は「ディレクトリ規約」が判定対象にする開発 project ではなく home を管理する道具なので、置き場所は `~/dotfiles` を正本とする。

`~/src/<context>/` 規約に実体も揃えたい場合は、実体を `~/src/` 配下(例: `~/src/personal/dotfiles`)に置いて `~/dotfiles` から symlink を張る(下の手順をそのまま使える)か、`chezmoi --source <実パス>` で実体のパスを直接指定する。

### 導入

```sh
# 1. profile を選んで init(default は無いので明示する)
chezmoi init --source ~/dotfiles --promptString profile=personal

# 2. 置き換わる自分の file を見る
./scripts/preflight.sh personal
```

`~/.npmrc` が既にあるときは、`preflight` が挙げなくても、先に進む前に editor で開いて見る。registry の認証情報の行があると、
次の `chezmoi diff` がそのまま画面に出すため。行の移し方は [supply-chain-npm](docs/supply-chain-npm.md) にある。

```sh
# 何が適用されるかを全て確認する
chezmoi diff --source ~/dotfiles

# 3. 初回は target を絞って適用する(例: Git の最小セット)
#    .gitconfig は非 personal context で identity reset file を include する。reset が無いと
#    Git は欠損 include を黙って無視し、work 等で personal identity が流入する(#202 / #241)ので、
#    親 directory ごと必ず一緒に apply する(directory target を省くと chezmoi が stat error になる)。
#    chezmoi は target の外の祖先 dir を作らないので、新しい home では ~/.config を先に作る
#    (権限は後の全体 apply で managed の 0700 に揃う)
mkdir -p ~/.config
chezmoi apply --source ~/dotfiles --less-interactive ~/.gitconfig ~/.config/git-profile ~/.config/git-profile/identity-reset.gitconfig

# 4. 残りを適用する
chezmoi apply --source ~/dotfiles --less-interactive
```

`--less-interactive` を付けると、前からある file を 1 つずつ、置き換えてよいか聞く。付けないと、chezmoi がまだ書いたことの
ない path では、手で書いた file も聞かずに置き換える。一度書いた file が手元で変わったときは、付けなくても聞く。

前の Mac の暗号化バックアップがあるときは、下の identity file を手で書かずに復元できる。手順と、復元の後に要る `chezmoi apply` は [docs/private-backup.md](docs/private-backup.md) の「新マシン bootstrap 手順」にある。

Git identity の実値は repository に入れない。使う context の identity file を手で置く。

```sh
mkdir -p ~/.config/git
cat > ~/.config/git/personal.gitconfig <<'EOF'
[user]
	name = Your Name
	email = you@example.com
EOF
```

herdr(agent multiplexer)を使うマシンでは、herdr 側の installer で Claude Code / Codex の
integration hook を入れる(#225)。personal は hook の**登録**を dotfiles が持つので installer は
本体を置くだけ、work のように settings module を持たない profile では installer が登録と本体の
両方を持つ。どちらも叩くコマンドは同じ。personal では、Codex の installer が管理下の `~/.codex/hooks.json` も
並べ替えて書き直す。戻し方は [policy-model](docs/policy-model.md) の「Codex 固有」にある。

```sh
herdr integration install claude
herdr integration install codex   # 加えて Codex TUI の /hooks で一度 trust する
herdr integration status          # claude / codex とも current になれば完了
```

### 日常

普段はほとんど意識しない。`~/src/<context>/` 配下に project を置いて commit すれば、その context の identity が自動で使われる。状態を確認したいときは次を実行する(どちらも何も変更しない)。

```sh
./scripts/doctor.sh personal    # 導入後の健康診断
./scripts/preflight.sh personal # 新マシン適用前の危険検知
```

`doctor` は最後に **next actions**(具体的に叩くべきコマンドと理由の番号つき一覧)を出す。手順の無い警告が
残っていれば、一覧の後にその件数を出す。
一覧だけ見たいときは `--actions-only`(ファイルは書かない。残したければ redirect する)。

```sh
./scripts/doctor.sh personal --actions-only
```

### 更新を反映する

dotfiles を更新したら、pull してから diff を確認して apply する。`apply` の前に必ず `diff` を読む(何が変わるかを見てから反映する)。

```sh
git -C ~/dotfiles pull                     # dotfiles を最新化
chezmoi diff --source ~/dotfiles           # 何が変わるか確認(必ず読む)
chezmoi apply --source ~/dotfiles          # 反映(target を絞るなら末尾に path)
./scripts/doctor.sh personal               # 反映後の健康診断
```

managed file が手元で変わっていると、`apply` は上書きの前に答えを求める。端末の無い session(AI agent など)では答えられず、
そこで失敗して、残りの target は反映されない。そのときは、`chezmoi diff <file>` で差を読んだ file だけを
`chezmoi apply --force <file>` で反映してから、止まった `apply` を同じ target でもう一度実行する。絞っていた target を全体に
広げるときは、先に全体の差を読む。file を絞らない `--force`、directory を渡す `--force`、`-P` を付けた `--force` は、
読んでいない手元の変更も消すので使わない。

#### target を絞って反映する

先に読む差を、反映する範囲に合わせる。

- 親の directory がまだ無い target は、`apply` が失敗する。その target だけを、`chezmoi diff -P <path>` で読んでから、
  `chezmoi apply -P <path>` で反映する。`-P` は、既にある親の directory の権限も管理側の値に変えるので、親がそろっている
  target には付けない。
- directory を target にすると、`apply` は中の file まで書くが、`diff` は中の file を出さない。`chezmoi diff -r <directory>` で読む。

profile を変更するマシン(profile の改名・統合への追従や、別 profile への切り替え。例: 会社 Mac)では、**先に `git -C ~/dotfiles pull` してから** profile を更新する(古い profile 値のまま apply すると `require-profile` が fail-closed で止まる=設計どおり)。config に profile が既にあると `promptStringOnce` は既存値を返し `--promptString` を使わない(黙って切り替わらない)ため、`--prompt` を付けて既存値を上書きさせる。更新後の値を確かめてから diff / apply に進む。

```sh
git -C ~/dotfiles pull
chezmoi init --source ~/dotfiles --prompt --promptString profile=<profile>   # <profile> は personal / work
chezmoi execute-template --source ~/dotfiles '{{ .profile }}'                 # <profile> になっていることを確認
```

## 何が得られるか

- **Git identity が context を跨いで漏れない。** `user.useConfigOnly=true` と `includeIf` により、context 外では identity が解決されず commit が止まる(間違った identity で commit するより安全側に倒れる)。
- **credential 入りの remote URL を Git が拒否する**(`transfer.credentialsInUrl=die`)。加えて既存 remote の credential を doctor が scan する(URL の値は表示しない)。
- **work の profile では、install・secret access・network tunnel を許可できない**(environmentKind の制約。違反した設定は CI で止まり、install と backup の script も実行時に拒否する)。work の profile は、AI agent の権限の設定を配らない。
- **supply-chain hardening。** npm の `ignore-scripts` などの強制、Corepack の暗黙有効化なし、runtime の自動 install なし([docs/supply-chain-npm.md](docs/supply-chain-npm.md) ほか)。
- **fail-closed かつ report-only。** unknown profile・不正データ・依存欠如は黙って進まず止まる。`doctor` / `preflight` は状態を報告するだけで何も変更しない。

## 安全モデル

- secret・SSH 秘密鍵・実 credential は repository に含めない。正しい供給方式(op + direnv の実行時注入、平文を置かない)は規約として定義し、dotfiles 自体は fetch しない([docs/secrets.md](docs/secrets.md))。
- 会社名・クライアント名・社内 URL・private registry URL は core に入れない(public repository 前提)。
- unknown profile / module / capability は fail closed にする。
- `doctor` は副作用を持たない。`preflight` は導入前の危険検知に限定する。
- package install / GUI app install / macOS defaults / secret fetch / network tunnel / Git remote mutation / 既存 home 設定の上書きは、暗黙には実行しない。
- 別 repository(agent-tools)の status 取得と、残量の読み取り口の wrapper の `--help` / `--check` の実行は、別 repo のコード実行になるため `enableAgentToolsStatus` での明示 opt-in 時のみ行う([docs/ai-environment-boundary.md](docs/ai-environment-boundary.md))。

## repository の構成

- `scripts/` — policy 検証 / doctor / preflight / catalog install(`install-packages.sh`)/ private backup(`private-backup.sh`)/ テスト([scripts/README.md](scripts/README.md))。
- `.chezmoidata/` — profiles / modules / capabilities schema / software catalog(`packages.yaml`)/ backup 対象(`backup-paths.yaml`)/ 動作を確かめた CLI の版(`cli-checked-versions.yaml`)。
- `.chezmoitemplates/` / `.chezmoiignore` / `.chezmoi.toml.tmpl` — 共有 template partial、module 宣言から生成する allowlist、init 時の profile 設定。
- `docs/` — 方針と規約。
  - 横断の規約
    - [config-ownership.md](docs/config-ownership.md) — AI agent 関連を中心に、設定ごとの正本(dotfiles / agent-tools / 手書き・local)と変更フローを 1 枚で引く早見表。
    - [local-overrides.md](docs/local-overrides.md) — managed file と host 固有の `.local` 上書きの境界(領域ごとの local-wins / managed-wins / managed-only)。
    - [policy-model.md](docs/policy-model.md) — profile / environmentKind / modules / capabilities の定義と各 capability の仕様。
    - [directory-convention.md](docs/directory-convention.md) — `~/src/<context>/` の配置規約と非標準配置の扱い。
    - [secrets.md](docs/secrets.md) — secret の供給方式(op + direnv の実行時注入)。
    - [update-policy.md](docs/update-policy.md) — 自動 upgrade をしない方針と例外。
    - [github-workflow.md](docs/github-workflow.md) — Issue → PR → merge の運用と最低限の validation。
  - AI agent
    - [ai-environment-boundary.md](docs/ai-environment-boundary.md) — dotfiles と agent-tools の責務境界、sandbox / GitHub injection 防御の射程と限界。
    - [ai-policy.md](docs/ai-policy.md) — AI agent に何を無確認で許すかの権限方針と tool ごとの管理点。
    - [claude-settings.md](docs/claude-settings.md) — Claude Code の `settings.json` の管理規約。
    - [opencode-settings.md](docs/opencode-settings.md) — OpenCode の `opencode.json` の管理規約。
  - module ごと
    - [git-identity.md](docs/git-identity.md) — Git identity の分離と SSH 署名。
    - [git-ignore.md](docs/git-ignore.md) — AI agent の local-only file を除外する global gitignore。
    - [herdr-config.md](docs/herdr-config.md) — herdr の config(UI の設定と OS 通知の配信先)。
    - [streamdeck.md](docs/streamdeck.md) — Stream Deck のキーの配置と、入れ方・戻し方(プロファイルは暗号化バックアップが持つ)。外れた機器を自動で戻す道具(streamdeck-heal)。
    - [agent-tools-usage-reader.md](docs/agent-tools-usage-reader.md) — agent-tools の残量の読み取り口の設定(`usage-reader.json`)。
    - [otel-backend.md](docs/otel-backend.md) — local の OpenTelemetry backend(container runtime の初回の手順と compose file)。
    - [ci-runner-vm.md](docs/ci-runner-vm.md) — CI の self-hosted runner 用の Colima の profile `ci`(初回の手順、host の loopback を塞ぐ規則、VM の DNS と時計)。
    - [ci-runner-autostart.md](docs/ci-runner-autostart.md) — CI の runner の login のときの自動起動(launchd の値の実測と、入れる・止める手順)。
    - [git-hook-gates.md](docs/git-hook-gates.md) — commit 境界 gate の配線(実体は agent-tools)。
    - [ssh.md](docs/ssh.md) — `~/.ssh/config` と 1Password SSH agent。
    - [dev-tunnel.md](docs/dev-tunnel.md) は、別の Mac の開発サーバーを手元の同じ localhost のポートに SSH で転送する CLI。
    - [shell.md](docs/shell.md) — zsh と starship(shell-extra)。
    - [runtime.md](docs/runtime.md) — mise による runtime 管理。
    - [private-backup.md](docs/private-backup.md) — private な設定の age 暗号化 backup / restore と、自動の backup(#671)。
    - [supply-chain-git.md](docs/supply-chain-git.md) — Git 経由の credential 漏洩の予防と検出。
    - [supply-chain-npm.md](docs/supply-chain-npm.md) — npm hardening(`npmHardeningMode`)。
    - [supply-chain-corepack.md](docs/supply-chain-corepack.md) — Corepack と `packageManager` field の扱い(`corepackMode`)。
- `dot_*` / `private_dot_*` / `private_Library/` — chezmoi が管理する home file の source。
- `system/` — chezmoi が置かない file の source。人が手順に沿って `/etc` に置くか、組み立てる。

## 開発フロー

変更は Issue → branch → Pull Request → CI → merge で進める([docs/github-workflow.md](docs/github-workflow.md))。CI(`.github/workflows/validate.yml`)が policy 検証・各種テスト・shellcheck・chezmoi render を PR ごとに実行する。roadmap や作業ログは repository の外(Notion)で管理する。

## License

MIT
