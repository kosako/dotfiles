# AI Environment Boundary

この文書は、`dotfiles` repository と、別 project として管理する AI skills / agents repository の責務境界を定義する。

## 基本方針

`dotfiles` は AI 実行環境の control plane として扱う。
AI skills / agents repository は AI が使う実体 asset の置き場として扱う。

```text
dotfiles
  policy / capabilities / directory convention / safety gates

AI skills / agents project
  skills / prompts / AGENTS.md templates / agent definitions / evals

secret store / local private config
  tokens / credentials / private endpoints / organization-specific values
```

AI agent の安全境界は `dotfiles` に置く。AI agent の振る舞いを作る素材は別 project に置く。
運用時に「どこを直すのが正本か」を 1 枚で引く早見表は [config-ownership](config-ownership.md)。

## dotfiles が持つもの

- AI agent の権限ポリシー。
- directory convention に基づく read / write / secret access policy。
- `enableAiPolicy` / `enableAiTools` などの capability。
- `doctor` / `preflight` による report-only check。
- AI tool を導入または有効化してよいかを決める gate。
- secret を含まない、profile-independent な policy document。
- 別 AI project を参照するための抽象的な設定項目。
- AI ハーネスの環境設定を **personal の public-safe な範囲だけ** chezmoi 管理する control plane: Claude Code の `~/.claude/settings.json`(model / permission / hooks 登録 / plugin / cost posture。[claude-settings](claude-settings.md))、Codex の `~/.codex/hooks.json`(hooks 登録)と `~/.codex/rules/default.rules`(承認 rules の read-only baseline。[ai-policy](ai-policy.md))、agent-tools の Codex review / worker 用 profile file `~/.codex/agent-tools-{review,worker}.config.toml`(どちらも reasoning effort・#264 / #299。[policy-model](policy-model.md))、agent-tools の残量の読み取り口の設定 `~/.config/agent-tools/usage-reader.json`(agent-tools の wrapper が起動する argv。中身は dotfiles・読むのは agent-tools・#301。[agent-tools-usage-reader](agent-tools-usage-reader.md))、OpenCode の `~/.config/opencode/opencode.json`(harness の床 = permission・autoupdate off・share disabled・instructions。[opencode-settings](opencode-settings.md))。これは「skill が使う tool-specific config template」(後述。agent-tools 側の責務)とは別物 ── ハーネスをどう振る舞わせるかは環境ポリシーであり dotfiles に属する。tool 自身が書く live ファイル(project の `.claude/settings.local.json`、Codex の `config.toml`)、認証ファイル、skill / instruction の配布物は管理しない。work / client の settings は各マシン手設定(#60 の暗号化バックアップは `allowSecretsAccess=false` の work / client では実行を拒否するため使えない。[claude-settings](claude-settings.md))。

`dotfiles` は、AI tools を暗黙に install しない。AI skills / agents project を暗黙に clone / pull / sync しない。

## dotfiles が持たないもの

- 実際の skill body。
- 再利用用の prompt collection。
- 他 project に配布する `AGENTS.md` template。
- agent definition。
- tool-specific workflow。
- eval dataset。
- provider account 固有の設定。
- MCP server の private endpoint。
- 会社・クライアント固有の policy detail。
- token、credential、private key、secret reference の実値。

この repository 自身の `AGENTS.md` は例外ではない。これは `dotfiles` repository を安全に編集するための作業者向けルールなので、この repo に置く。
一方で、他 repository へ展開する `AGENTS.md` template や agent 運用ルールは AI skills / agents project に置く。

## AI skills / agents project が持つもの

- Codex / Claude / other AI tool 向け skills。
- `AGENTS.md` template。
- agent definitions。
- prompt templates。
- reusable workflows。
- skill / agent の README。
- evals、fixtures、golden outputs。
- tool-specific non-secret config templates。
- AI tool ごとの install / setup note。

AI skills / agents project は、`dotfiles` の policy を前提に動く。policy を上書きしない。

## secret store / local private config が持つもの

- API token。
- OAuth credential。
- private key。
- private registry URL。
- organization / client internal URL。
- private MCP endpoint。
- production access detail。

これらは `dotfiles` にも AI skills / agents project にも置かない。

## 連携ルール

- `dotfiles` は AI skills / agents project の存在を report してよい。
- `dotfiles` は AI skills / agents project の path を表示してよい。
- `dotfiles` は AI skills / agents project を自動更新しない。
- `dotfiles` は AI skills / agents project の secret を読まない。
- `dotfiles` の `doctor` は `~/src/agent/agent-tools`(既定。非標準な checkout 先は `AGENT_TOOLS` env で override 可)の presence を report する(不在を warn にするのは `enableAgentToolsStatus=true` の profile だけ。agent-tools を配備しない work では中立表示。#258)。status(`scripts/status.sh --json`、report-only、`contract_version: 3`)の読み取りは別 repo のコード実行になるため、`enableAgentToolsStatus` capability での明示 opt-in 時のみ実行し、安全な summary(`conflict` / `stale` / `deployed_but_inactive` / 失敗 check 等は warning)を出す(Issue #7、v3 追従は #194)。同じ opt-in の下でだけ、配備済みの残量の読み取り口の wrapper(`personal-usage-reader`)の `--help` / `--check` も実行し、managed な設定 file が契約どおりかを判定させる(読み取り口そのものは起動しない。#303、[agent-tools-usage-reader](agent-tools-usage-reader.md))。clone / pull / sync は一切しない。
- AI skills / agents project は `dotfiles` の capability を前提条件として参照してよい。
- AI skills / agents project が install、network tunnel、secret access を必要とする場合は、`dotfiles` 側の capability と approval policy に従う。

連携は 2 層に分かれる。混同しない:

- **配布層**(AI skills / agents project → AI tool home): skill / instruction を `~/.claude` / `~/.codex` などへ配置するのは AI skills / agents project 側の責務(build / sync)。`dotfiles` はこの**配布物**(skill / instruction)を作らない。配布の正本は当該 project 側の docs。(例外: ハーネス設定 ── Claude の `~/.claude/settings.json`、Codex の `~/.codex/hooks.json` / `~/.codex/rules/default.rules`、OpenCode の `~/.config/opencode/opencode.json` ── は配布物ではなく**環境設定**なので、personal の public-safe な範囲だけ `dotfiles` が control plane として管理する。上の「dotfiles が持つもの」参照。)
- **監視層**(`dotfiles` → AI skills / agents project): `dotfiles` の `doctor` が presence と、opt-in 時に status の health と usage reader の設定の判定(wrapper の `--check`)を read-only で覗くだけ(上の箇条書き)。書き込み・clone・sync はしない。

監視層の status 読み取りは personal で on(`enableAgentToolsStatus: true`、#73)。work profile は既定 off のまま。doctor は status を `status.sh --root <checkout>` で pin して読む(#73 当時の status.sh は既定で cwd を検査し、未 pin だと doctor の cwd を誤検査して空 repo を偽報告した。agent-tools#305 以降は既定の root が script の属する repo になり cwd に依存しないが、検査対象を明示するため pin は続ける)。非標準 checkout の path は `AGENT_TOOLS`(override 機構は #71)を非追跡の `~/.zshrc.local` に置く(具体 path は tracked file に焼かない。[local-overrides](local-overrides.md))。

推奨する置き場所:

```text
~/src/agent/<repo>
```

ただし、単なる個人用 prompt library で agent 実行環境と切り離す場合は `~/src/personal/<repo>` でもよい。
work / client 固有の AI asset は `~/src/work/...` または `~/src/client/...` に置き、外部送信や共有の policy を優先する。

## 昇格・分離の判断基準

AI skills / agents project から `dotfiles` に昇格してよいもの:

- profile / capability の安全判定に必要なもの。
- AI project が存在しなくても必要な baseline policy。
- 会社・クライアント固有情報を含まないもの。
- secret を含まないもの。
- 変更頻度が低く、環境基盤として安定しているもの。

`dotfiles` から AI skills / agents project に分離すべきもの:

- prompt や skill の本文。
- tool-specific な使い方。
- agent の振る舞いを直接決める instruction。
- 変更頻度が高い実験的な設定。
- 個人・会社・クライアント文脈に依存するもの。
- それ単体で private context を推測できるもの。

## `enableAiPolicy` / `enableAiTools` の現状

AI agent の権限ポリシーは初期段階から定義し、AI tool 導入の capability(`enableAiTools`)は後続とした。
AI tool の binary(`codex` / `opencode`)は、他の CLI と同じく software catalog に載っており、`installPackages` の gate の下で `install-packages.sh` が明示 install する(Claude Code は catalog 外の native installer)。harness 設定は `claude-settings` / `codex-settings` / `opencode-settings` module が管理する。

現在の値(personal / work 共通):

```text
enableAiPolicy: true
enableAiTools: false
```

`enableAiPolicy=true` は policy document と report-only check(doctor の AI policy / agent-tools section)を有効にする。また `codex-settings` module が active な profile(personal)では、managed な Codex 承認 rules baseline `~/.codex/rules/default.rules` の render もこの capability で gate する(#139。template 自己 gate のため、false にすると空 render になり、apply 済みの file も次の `chezmoi apply` で削除される)。
`enableAiTools` は roadmap 上の placeholder(`implemented: false`)で、現在は何も駆動しない(true にすると doctor が未実装を warn し、work / client / agent では policy 違反)。AI tool を install するか、harness 設定を置くかはこの capability では決まらず、上記の catalog と module で決まる。AI asset の sync は AI skills / agents project の責務で、dotfiles は行わない。

## Codex の managed requirements(`codex-requirements` module、#641)

Codex の rules(prefix_rule)は token ごとの固定の値で比べ、path の wildcard を書けない。そのため rules だけでは、
Codex が shell で `~/.ssh` と `~/.aws` の下の file を読むことを止められない(#640、[ai-policy](ai-policy.md))。personal の
Mac では、Codex の管理者の層の設定 `/etc/codex/requirements.toml`(managed requirements、beta)の
`[permissions.filesystem] deny_read` で、この 2 つの directory を、Codex が sandbox の中で走らせる command から読めなくする。

同じ `deny_read` で、ほかのアプリのデータの置き場 `~/Library/Containers` と `~/Library/Group Containers` も読めなくする
(#686)。Codex の command がそこを読む理由は無い。home を歩く command(例: `rg --files ~`)がそこに入ると、macOS が
「ほかのアプリのデータ」へのアクセスの許可の画面を出していた(2026-11-28 と 12-02。どちらも Codex に同梱の `rg`)。

- 正本は repo の `system/codex/requirements.toml`。`/etc` は `$HOME` の外なので chezmoi は置かず、人が sudo で置く。

  ```sh
  sudo mkdir -p /etc/codex
  sudo install -m 0644 -o root -g wheel ~/dotfiles/system/codex/requirements.toml /etc/codex/requirements.toml
  ```

  外すときは `sudo rm /etc/codex/requirements.toml && sudo rmdir /etc/codex`。repo の file を変えたら、同じ install で
  置き直す。`!` を付けて agent の session から走らせた sudo は password を聞けないので、自分の端末で実行する。
- `mkdir -p` は既にある directory の持ち主と mode を直さない。doctor が「root の持ち物でない」「書ける」と言ったときは、
  次で直す(doctor の action と同じ)。

  ```sh
  sudo chown root:wheel /etc/codex /etc/codex/requirements.toml && sudo chmod 0755 /etc/codex && sudo chmod 0644 /etc/codex/requirements.toml
  ```

  path に file でないもの(link・directory など)があると doctor は「file でない」と言う。何があるかを確かめて消してから、
  上の install で置く。
- 効く範囲: この Mac のすべての Codex(CLI・ChatGPT の app の Codex・app-server)が、sandbox の中で走らせる command。
  利用者の `config.toml` や `--ignore-user-config` では弱められず、agent-tools の review と worker の起動にも効く。
  本人が使う Codex も、その path を読めなくなる。
- 効かない範囲: 承認して sandbox の外で走らせた command(escalation)、Codex 以外の agent(Claude と OpenCode は
  それぞれの deny。下の「GitHub injection 防御の射程と限界」と [ai-policy](ai-policy.md))、人のターミナル。
- 副作用: Codex の docs によれば、`deny_read` があると Codex は full-access を拒み、実行を read-only か workspace の
  sandbox に保つ。この Mac には full-access を使う設定や script は無かった(2026-11-30 に確かめた)。
- 書き方: directory そのものと、その下(`/**`)の両方を書く。permission profile で測ったとき、glob だけでは
  directory の一覧が残り、`:workspace` を継承した profile に path そのものだけを書いても読み取りが止まらなかった
  (Codex 0.171.0)。
- 実測(2026-11-30、Codex 0.171.0、試しの file を置いた後。deny_read は `~/.ssh` と `~/.aws` の 4 つの path):
  - review の形(`codex exec --ignore-user-config --ignore-rules -s read-only`): model に中身を見せない script の中で、
    `~/.ssh/config` の読み取りは失敗し、`~/.zshrc` は読めた。path を command に書くと、Codex は実行の前に拒んだ。
  - worker の形(同じ flag で `-s workspace-write`): `~/.ssh` の file と `~/.aws` の一覧は読めず、`~/.zshrc` は読め、
    作業の directory に書けた。
  - 普段の形(`~/.codex/config.toml` の `sandbox_mode = "workspace-write"`): `~/.ssh` の file は読めず、`~/.zshrc` は
    読め、作業の directory に書けた。
  - `codex sandbox` の subcommand は、同じ設定で作業の directory に書けなかった。`codex exec` は書けるので、file を
    置く前の同じ形は測っておらず、この file との関係は確かめていない。
- 実測(2026-12-06、Codex 0.171.0。#686 の 2 つの置き場を足す前と後):
  - 足す前の file のまま worker の形で走らせると、2 つの置き場は一覧できた。Codex に同梱の `rg` が
    `~/Library/Containers` の下を歩くと、macOS が「ほかのアプリのデータ」の許可の画面を出した(tccd の記録の
    `AUTHREQ_PROMPTING`、service は `kTCCServiceSystemPolicyAppData`)。
  - 足した後は、review・worker・普段の 3 つの形で同じ script を走らせた。model に path を見せない script の中で、
    2 つの置き場の一覧、`rg --files` での走査、下の app の directory の stat と file の読み取りは、どれも
    `Operation not permitted` で失敗した。名前に空白のある `~/Library/Group Containers` の下も同じだった。
    `~/.zshrc` の読み取りと `~/Library/Preferences` の一覧はできた。
  - 3 つの形とも、走らせている間の tccd の記録に、Codex と `rg` からの要求は 1 件も無く、許可の画面も出なかった。
    sandbox が読み取りを、tccd に問い合わせる前に止めている。
- これは sandbox(Seatbelt)での拒否で、command の文字列の steering ではない。それでも hard な隔離の全部ではなく
  (escalation、ほかの agent、sandbox の外の process)、上の「基本方針」の整理は変わらない。
- doctor の「Codex managed requirements」の節が、file と置き場の directory の種類・持ち主(root)・mode(group と
  other が書けない)と、repo の file との byte の一致を確かめる。中身は出さない。比べるのは、file と directory が
  link でない通常の file と directory のときだけ(link を辿らず、FIFO で止まらない)。無い・違うときは install の
  action、root の持ち物でない・書けるときは上の chown と chmod の action、file でないときは warn、比べられないときは
  未確認の warn。module の無い profile(work)では item。

## Claude Code sandbox の射程と限界(`enforceAiSandbox`)

`enforceAiSandbox` capability は、managed な `~/.claude/settings.json` に Claude Code の native
sandbox ブロック(`sandbox.enabled` / `failIfUnavailable` / `allowUnsandboxedCommands` /
`network.allowedDomains`)を出す。enforcement は Claude Code 自身が settings から内部適用する
(外側で包む別物 `@anthropic-ai/sandbox-runtime` ではない)。

射程を正確に把握する(過大評価しない):

- **対象は Bash tool の subprocess の fs + network のみ**。`Read` / `Edit` / `Write` /
  `WebFetch`、MCP server、hooks は **sandbox の外**(これらは `permissions` で律する)。
- network は **per-domain の hostname allowlist** で、**TLS 終端しない**(暗号化内容は検査せず、
  hostname だけで allow/deny する。domain fronting 等は素通りしうる)。既定 allowlist は
  public-safe な**空**。
- strict 化は **2 軸**で fallback を塞ぐ(`enforce` の名に合わせ、使えない環境で黙って
  素通りさせない):
  - `allowUnsandboxedCommands: false` — sandbox 内で個々のコマンドを unsandboxed へ
    fallback させない(既定 `true`)。
  - `failIfUnavailable: true` — sandbox 自体が初期化できない(依存不足・未対応 platform)
    ときに、既定の「warning して全コマンドを unsandboxed 実行」を止め、hard fail にする
    (既定 `false`)。これが無いと enforce を名乗っても unavailable 時に静かに無効化される。

OS 全体の強制(`@anthropic-ai/sandbox-runtime` / 自作 Seatbelt profile / devcontainer の
network firewall)は **別 tier** で、今の `dotfiles` には入れない(将来の opt-in)。gate・極性・
既定値の正本は [policy-model](policy-model.md) の「Claude Code sandbox」。出典:
code.claude.com/docs/en/sandboxing。Issue #50。

## GitHub injection 防御の射程と限界(`gateGitHubMcp` / `enableGitHubIsolatedReader`)

AI agent に GitHub の Issue / PR を読ませるときの **runtime / consumption-side prompt
injection** 防御(epic #119)。capability 正本は [policy-model](policy-model.md)。
**設計の正本は private 設計メモ**で、この repo は public-safe な実装面だけを扱う。

Phase 1 は **配管だけ**を land した(既定 false・render は byte-identical)。**Phase 2 で
personal の `gateGitHubMcp` を true** に反転し、github MCP deny を live 化した(render→diff→
実機 dry-run の検証ゲート済み。github MCP は現状未構成なので実質 no-op = defense-in-depth)。
**#137 で personal の `enableGitHubIsolatedReader` も true** に反転し、PreToolUse hook 登録を
live 化した。`enforceAiSandbox` は全 profile false 継続。有効化しても下記のとおり
**enforcement boundary ではない**:

- `gateGitHubMcp`: managed `~/.claude/settings.json` の `permissions.deny` に `mcp__github`
  を足し、GitHub MCP server を丸ごと deny する(`claude-settings` module が active な
  profile のみ実効。dangling は doctor が report)。
- `enableGitHubIsolatedReader`(#137 / #181): **PreToolUse hook 登録**(matcher `Bash`)を
  出し、raw な `gh` 読取(untrusted な GitHub content)を safe-gh 隔離 reader へ誘導する。
  **1 capability が 2 つの AI home 両方**に登録を出す — Claude は managed
  `~/.claude/settings.json` の `hooks` キー(#137、`claude-settings` module)、Codex は
  user 層の **別ファイル** `~/.codex/hooks.json`(#181、`codex-settings` module)。Codex で
  config.toml の `[hooks]` ではなく別ファイルにするのは、config.toml が codex 所有の live
  ファイル(`[hooks.state]` 等を codex が書く)で上書き衝突を避けるため。hook body
  (`personal-safe-gh-hook`)と safe-gh reader の実体は **agent-tools が両 home へ配布**し
  (登録=dotfiles・実体=agent-tools の 2 管轄合流点。path 安定は agent-tools#146 の契約。
  [config-ownership](config-ownership.md))、dotfiles は絶対 path を参照するだけで script
  body を配布しない。**steering / fail-open**: body 不在(exit 127)・非 2 の非ゼロ exit・
  不正 JSON・timeout はすべて tool call 続行(block は exit 2 のみ)なので、agent-tools 未
  sync の新規マシンでも登録は安全な no-op。**Codex はさらに inert stage**: 登録済みでも一度
  `/hooks` で trust するまで skip される(registration ≠ activation)。#181 当時(Codex
  0.142.2)は無警告だったが、現行の公式仕様では起動時に `/hooks` での確認を促す警告が出る
  (時点付きの仕様は agent-tools の `docs/runtime-injection-defense.md` が正本)。
  dangling(claude-settings / codex-settings 非 active、body 不在)は doctor が report。
  同じ partial(`agent-hooks-json`)は品質ループ(#199 `enableQualityLoopHooks`)と herdr
  integration(#225 `enableHerdrIntegration`)の登録も出すが、どちらも GitHub 防御の層ではない
  (正本は [policy-model](policy-model.md))。
- GitHub 由来の deny は **3 tier**(#119 Phase 2 task B。専用 capability は作らない):
  - **(1) never-legit secret floor は無条件**(常時 render)。SSH 秘密鍵読取(`~/.ssh`)・
    credential-store 読取(`~/.aws` / `~/.config/gh` の OAuth token / `~/.netrc` /
    `~/.codex/auth.json`(#136)/ `~/.local/share/opencode/auth.json`(#234))・全 env dump
    (`printenv` / `env`)・GitHub Actions secret
    (`gh secret` / `gh api *secrets*`)・gh token の表示(`gh auth token` / `--show-token`)・keychain の
    password の読み出し / dump / export(`security`、#315)・AWS の認証情報の表示(`aws configure
    export-credentials` / `aws sso get-role-credentials` / `cat *~/.aws/*`、#639)は誰も Claude に正規に頼まず、deny は Claude の
    tool call にしか効かない(人間のターミナル非影響)ので、`enforceAiSandbox` を待たず
    常時 deny する(personal で今日 live)。file 系は **Read 側 deny を主軸**とし、Bash
    matcher の path 列挙はしない(等価経路で迂回できる leaky steering。tier 全体が
    boundary でない点は下記)。
  - **(2)** `gateGitHubMcp`(上記の MCP deny)。
  - **(3) human-legit な write は `enforceAiSandbox` に相乗り**。main / master への直 push と
    `.env` 読取(`cat *.env*` / `Read(//**/.env*)`)を deny、release 操作と branch protection /
    rulesets 変更を ask にする。人間が正規に Claude に頼みうるので常時 ON にはせず、制限
    context(= 下記「制限 context の接続規約」。実体は未実装)に寄せる。なお main-push deny
    の matcher(`git push * main|master`)は **leaky steering**: ` main` 末尾の explicit 形しか
    拾わず bare `git push` / `git push origin HEAD` / refspec(`HEAD:main`)は抜ける(Claude Code
    の matcher セマンティクスを #119 で裏取り。`*` は空白跨ぎ・末尾 ` main` は word boundary 固定・
    複合コマンドは分割評価)。真の「main 直 push を止める」hard 層は server-side branch protection
    だけであり(Phase 3 [#131] で入った隔離 reader / safe-gh は steering なので hard 層にはならない)、
    matcher を enumeration で広げて塞ぐのは command-string ≠ enforcement のアンチパターンゆえ
    **しない**。

**boundary でない理由(過大評価しない)**:

- command-string matcher は **steering であって enforcement ではない**。`$()`・等価な
  read path・別経路の MCP で迂回しうる。
- context-gated な write(他人由来の untrusted が無い clean なときだけ comment / label /
  PR create / push を自律許可)を判定する **write-gate hook** は**無い**(意図的。
  Phase 2 から Phase 3 [#131] へ hand-off したが未実装で、#131 はこれを実装せずに close した。
  現在は追跡 issue なし。#137 で登録した read-steering hook とは別物で、あれは読取を
  safe-gh に寄せる nudge だけを担う)。
- egress は `enforceAiSandbox` の network allowlist = **hostname best-effort**(TLS 終端せず、
  DNS exfil は素通り。上の sandbox 節)。
- **dotfiles(control plane)自体には trifecta(untrusted 読取 × secret × egress)を構造的に断つ
  hard 層が無い**。trifecta を断つ hard 層は 2 つだけで、(a) credential 隔離(untrusted を
  読む session で管理下の `gh` / git の既定認証源を断つ token 隔離 session。Phase 3 [#131] で
  agent-tools が実装し、下記 acceptance を実機で充足。その隔離 session で起動したときだけ効く)と、
  (b) OS egress firewall の L3/L4 遮断(未実装・別 tier・将来 opt-in。#188)。Phase 3 で入った
  隔離 reader / safe-gh / provenance は **steering** であって hard 層ではない(強度ラベルの正本は
  agent-tools の `docs/runtime-injection-defense.md`)。
  `enableGitHubIsolatedReader` が配線する hook 登録(#137)も **steering であって hard 層
  ではない**(fail-open で黙って消えうる。hard 保証は hook に通さない ── fail-closed の床は
  `permissions.deny` の側)。

**subagent への適用(deny も settings の hook も subagent に効く)**: `permissions.deny` は main session
だけでなく **subagent にも適用される**(公式仕様: settings の deny rule は main conversation と subagent の
両方に効く)。よって `mcp__github` deny と secret 床は **subagent からも効く** ── injection で
subagent を spawn して回避する経路は塞がっている。settings.json の hook も、現行の公式仕様では subagent 内に
適用され、`PreToolUse` / `PostToolUse` は subagent の tool call でも発火する(agent-tools 側で 2026-09-05 に
仕様確認。配備先での実機 smoke とは区別する。以前の「親 session の hook は subagent 不発」
[anthropics/claude-code#21460] は現行の制約として扱わない)。ただし hook は subagent で発火しても
**steering(fail-open)** のままで、boundary ではない(subagent 固有の hook は agent frontmatter で別途
定義できるが、それは agent-tools 領分)。一方 `permissions.deny` は session 一律なので、「main は許可・
subagent だけ非付与」(例: untrusted な GitHub を読む subagent からだけ `WebFetch` を外す)は settings.json
では表現できない ── それは agent 定義(agent-tools 領分)/ 隔離 reader(Phase 3 [#131] で agent-tools が
実装)の役割になる。

**token 分離の実態(P0-B)**: 「untrusted を読む間 `GH_TOKEN` を env から外せば
private-token を hard に切れる」は **この環境では成り立たない**。実機の `gh` は `GH_TOKEN`
未設定でも **keyring 認証**(macOS keychain)で動くため、env を外しても認証は残る = 偽の安心。
真に切るには untrusted-read 用 shell で `GH_CONFIG_DIR` を隔離し、全認証源(keychain / OAuth /
git credential helper / MCP token / curl)を遮断する **session 隔離**が要る = hard 化は Phase 3 [#131]
に hand-off した(runtime / invocation そのものなので dotfiles(control plane)には置かない)。
agent-tools が credential 隔離 harness として実装し、acceptance「隔離 session で `gh` / git の認証済み
private access が失敗することを実機検証する」を充足済み(required = gh + git-https、git-ssh / curl は
opt-in。keychain 直読み・MCP token は env 隔離の射程外。#131 は 2026-07-10 close。正本は agent-tools の
`docs/credential-isolation-acceptance.md`)。dotfiles 側で `GH_CONFIG_DIR` 隔離 shell や
safe-gh wrapper は land しない(env-strip だけの半端な実体は inert = 偽の安心になる)。

**制限 context の接続規約(#119 Phase 2 で確定・実体(launcher)は未実装。#131 はこれを実装せずに
close。現在は追跡 issue なし)**: tier3 の
human-legit write gate を daily driver 全体に被せず「untrusted な GitHub を読む制限 context」に
だけ効かせる方法は、`permissions.deny` が **session 一律**(「main は許可・制限 context だけ deny」を
1 つの settings 内で表現できない)である以上、**別 session を立てる**ことに帰着する。その別 session の
実体(launcher / 隔離起動)は invocation = agent-tools 領分に置く想定で(未実装)、**dotfiles は launcher を
持たない**。接続規約: 制限 context は agent-tools が **`claude --settings <path>` で dotfiles の managed
template を基底に重ねて** 起動する。重ねる中身は **write-gate のみ**(secret floor + `mcp__github`
deny + tier3 の human-legit write deny)で、**`enforceAiSandbox` の egress sandbox ブロックは含めない**
── egress は別 tier(OS egress firewall。未実装・#188)。permission deny(Claude tool)・network egress
(Bash subprocess)・token 隔離(OS / session credential)は同じ file に書けても **同じ enforcement
layer ではない**ので束ねない。deny floor は managed template を single source とし、agent-tools 側で
再発明・drift させない。dotfiles はこの規約を **doc として持つだけ**で、制限 settings file 自体は
render しない(起動主体が dotfiles に無い render は dead-render になる)。

**trust 基点**は `is_self`(login + numeric id)のみ。collaborator / bot は既定 untrusted で、
評価順は is_self → is_bot → association(bot は association=NONE に化けうるため)。read /
write の既定方針は [ai-policy](ai-policy.md)。trust 基点の実値は非コミットの
`~/.config/dotfiles/github-trust.local`(置き場と backup / doctor は
[local-overrides](local-overrides.md))。出典: epic #119。

## 禁止事項

- `dotfiles` から AI skills / agents project を暗黙に clone / pull する。
- `dotfiles` から AI tool を暗黙に install する。
- `dotfiles` に skill body を混ぜる。
- `dotfiles` に provider credential を置く。
- `dotfiles` に work / client 固有の AI policy detail を置く。
- AI skills / agents project が `dotfiles` の capability gate を迂回する。
