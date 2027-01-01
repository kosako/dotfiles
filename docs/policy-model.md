# Policy Model

この repository の中心は `profile` ではなく `capabilities`。

## Concepts

```text
profile = ユーザーが選びやすい用途別プリセット
environmentKind = personal / work / client / sandbox / agent
modules = 機能単位。管理対象 path の宣言を持つ
capabilities = 実際に許可される操作・副作用
policy = 何を許可/禁止するかの判断基準
```

## Modules

modules は装飾ラベルではなく、管理対象 path を宣言する単位(2026-06-13 決定。それまでは情報ラベルだった)。

- module は `.chezmoidata/modules.yaml` の `paths:` で home 配下の管理対象 **file** を宣言する(home 相対のリテラル path・file 1 つにつき 1 行。glob・空白・末尾 `/`・空の path は `validate-policy.sh` が fail。module の名前も空にできない。#438)。
- ある path が chezmoi の管理対象になるのは、profile がその module を列挙し、かつ module の `requires:` にある capability 条件をすべて満たすときだけ。
- `.chezmoiignore` は **allowlist**(#207): 先頭の `**` で source の全 target を ignore し、活性 module の宣言 path だけを `!<path>` で戻す。宣言されていない source entry(repo 管理 file、`~/.claude/settings.local.json` のような managed file の隣の local file、commit 済み・untracked を問わず宣言し忘れた file)は、どの profile にも apply されない(fail closed)。
- 宣言 path の祖先 directory(`.config` など)は template が自動で `!` に展開する。これは **通過用**であって所有ではない: 祖先行は directory entry 自身だけを通し、その下の他の file は個別の宣言がなければ落ちる(directory を宣言しても subtree は入らない。exact のみ)。
- module は `environmentKinds:` に、入れてよい環境の種類を list で書く。すべての module で必須で、profile の `environmentKind` がこの中に無い module を列挙すると `validate-policy.sh` が fail にする。選び方と限界は、下の「module を入れてよい環境」にある(#837)。
- `paths:` を持たない module には、chezmoi が配る file が無い。情報ラベルか、file を人が置く module(`codex-requirements`)のどちらかで、chezmoi が配る file を持つ時点で `paths:` を宣言する。
- `requires:` は map で、省略・null・空の map は条件なし。それ以外の型は `validate-policy.sh` が fail にし、capability 名・値も schema と突き合わせて検証する。key と文字列の値に制御文字(改行など)があっても fail にする(条件は 1 行に 1 つで列挙するので、改行を含む値は 2 つの条件に分かれ、値そのものを比べる `.chezmoiignore` とずれるため。#428)。同じ理由で、key が空か空白を含むか、文字列の値の前後に空白があっても fail にする(各条件は最初の空白で key と値に分かれ、前後の空白は読み取りで落ちるため。#430)。条件の列挙失敗も fail とし、runtime の active 判定は不正な型・列挙失敗のどちらも非 active にする。複数 module による同一 path の宣言は fail。
- 宣言し忘れは `scripts/test-render.sh` が CI で止める: source の全 entry を `chezmoi target-path` で target に変換し、全 module の宣言 path ∪ その祖先に含まれなければ fail。chezmoi の未使用の source 種別(`run_` script、`symlink_` / `modify_` / `exact_` などの属性、`.chezmoiscripts` / `.chezmoiexternal*`)も `**` に黙って落ちないよう fail にする(使うときは契約を広げてから)。例外は path で名指しした source だけで、今は `dot_claude/modify_settings.json.tmpl`(`~/.claude/settings.json` の modify script。手元の key を apply で残す。#360)の 1 つ。ほかの `modify_` は従来どおり fail。
- #138(禁止 file の pattern を `.chezmoiignore` に先置きしない)とは別の層: allowlist は特定の禁止 file を列挙するのではなく「宣言した file だけを通す」一般契約で、個別の ignore 行を持たない([config-ownership](config-ownership.md))。

## データ読み取り

`.chezmoidata/*.yaml`(profiles / modules / capabilities.schema / packages / backup-paths / cli-checked-versions)の読み取りは shell script 側では mikefarah/yq v4 で行う(chezmoi template 側は Go template が読む)。yq が無い・別 variant の場合は `require_yq` が fail closed する。profile / module / capability 名は `strenv()` 経由で渡し、yq 式へ展開しない(injection 防止)。

module・capability・profile・package の entry に書ける key は決まっていて、知らない key は `validate-policy.sh` が fail にする(#837)。`requires:` を `require:` と書いた module が条件の無い module になり、`track_only:` を `trackonly:` と書いた package が導入の対象になるのを防ぐため。key は file に書いたとおりに見るので、entry そのものや key を alias で書いたものと、merge key(`<<`)も fail になる。同じ entry や同じ key を 2 回書いたものも fail にする(yq は最後のものだけを読む)。package は 1 行 1 件、`|` 区切りで読むので、値に `|` か制御文字がある entry と、値が list か map の entry も fail にする(list は `[a]` という名前の package として読まれるため。`!!null` の tag を付けた値は、中身を読めないので同じ扱い)。新しい key を足すときは、読む側と一緒に `validate-policy.sh` の `entry_takes_key`(package は `lib-policy.sh` の `catalog_packages`)に足す。見るのは entry の key だけで、file の直下の key と、`claudeLaunchBaseline` の中は見ない。profile の key は、検証する profile の分だけを見る。

boolean capability、module の boolean `requires:`、schema の `implemented:` は YAML の boolean 型を、引用符なしの小文字 `true` / `false` で指定する。`validate-policy.sh` は型と綴りを検査し、文字列 `"true"` / `"false"`、数値、null に加え、`True` / `FALSE` などの大文字を含む綴りも拒否する。直接の `chezmoi apply` / template 展開は共通 `require-profile` guard でデコード後の型を検査するため、文字列 `"false"` を truthy とみなして hook を有効化しない。install / secret access の runtime gate も YAML の小文字 boolean `true` だけを許可する。この gate は environmentKind の禁止の表も当て、表が禁じる capability は値の書き方(YAML の alias / merge key 経由を含む)によらず許可しない(#357。下記「environmentKind の制約」)。enum の値は従来どおり文字列で指定する。enum も `require-profile` が schema の値に含まれるかを検査し、未知の値・型違い・欠落なら直接の apply でも fail する(値をそのまま書く template があるため。#264)。

`packages`(`.chezmoidata/packages.yaml`)は software catalog。各 entry の `source`(brew_formula / brew_cask / npm_global / go_install / mas / manual)と canonical id を宣言する。`validate-policy.sh` が source の妥当性・go_install/mas の pkg 必須・name 重複を fail closed で検査する。

実機との drift は `doctor.sh` の `software catalog` section(`report_catalog_drift`)が **report-only**(常に exit 0、欠けている package manager は skip)で報告する。検出は 3 種:

- **未 install**(宣言済みだが入っていない)→ `warn`。
- **台帳外**(undeclared / sprawl: 入っているが catalog に無い)→ `warn`。brew は `brew leaves`(top-level のみ。依存は拾わない)、npm は `npm` / `corepack` を除外(runtime の領分、node/go/uv と同じ扱い。corepack は Node 24 までは node に同梱され、Node 25 以降は `npm i -g corepack` で別に入れる。#500)、go は toolchain 同梱の `go` / `gofmt` を除外(GOBIN を `$GOROOT/bin` に向ける mise 等では toolchain 本体が scan dir に同居するため。catalog で宣言・削除できる go_install package ではない)、mas は App Store の無関係アプリが大量に誤検知されるため undeclared は出さない(宣言済み mas entry の presence のみ確認)。
- **source ズレ**(宣言 source の inventory には無いが `command` が PATH 上に在る = 別 source で入っている疑い)→ `info`。manager 横断の名前照合(脆い)はやらず、PATH 上の存在という堅い信号だけを使う。

catalog から何も入れない profile(`installPackages` と `installGuiApps` がどちらも false。今は work)では、未 install と台帳外を 1 件ずつ警告せず、2 つの件数を 1 行の `info` にまとめる(#767)。その profile では、どちらも直す必要が無いため。

照合は source ごとの canonical id(`pkg`、無ければ `name`)で行う。 inventory の取得・解析に失敗した source は未 install / 台帳外と判定せず、`INCOMPLETE` を警告して検査を skip する。`track_only` を信用できない entry(上の key と値の検査に通らないもの、`track_only` が true / false でないもの)も、警告して判定しない。ただし、通常の doctor は先頭の `validate-policy.sh` がその catalog を拒否した時点で exit 1 になり、ここまで進まない。他の source は引き続き検査し、doctor は exit 0 を維持する。依存 tree の不整合による `npm ls` の nonzero も inventory 不明として扱い、任意の stderr は転載せず exit code と固定ヒントを表示するので、`npm ls -g --depth=0` を手動実行して診断する。

install は `install-packages.sh`(手動起動・`chezmoi apply` 非結合)が担う。catalog の未 install entry を、`installPackages`(brew_formula / npm_global / go_install)と `installGuiApps`(brew_cask / mas)で gate して install する。**dry-run 既定**(`--apply` で実行)、既 install は skip して**更新しない**(install と update の分離、[update-policy](update-policy.md))、track-only / manual は対象外、npm/go の manager 不在時は skip+warn。environmentKind 制約で work / client / agent は gate(installPackages/installGuiApps)が false 必須なので install されない(`environment_kind_forbidden_capabilities`)。data の誤りで禁じられた capability が true になった profile は、validate-policy を経ていなくても `install-packages.sh` が冒頭で拒否する(exit 1、manager を probe しない。#357)。catalog の `track_only` が true / false でない entry と、上の key と値の検査に通らない entry も、validate-policy を経ていなくても導入を計画せず、失敗として数える(validate-policy と同じ判定を共有する。#577)。明示した空の文字列と null も、この「true / false でない」に入る(false とみなすのは key が無いときだけ。#724)。sandbox は install 制約の対象外(secret のみ禁止)で、profile が install gate を true にすれば install されうる。

Go の install 済み判定は GOBIN(空の場合は GOPATH の先頭 entry 配下の `bin`)を調べる。そこに executable があれば PATH 外でも再 install しない。実行できる file (走らせる user が実行できる、通常の file) を指す symlink も導入済みとみなし、手で置いた版を `--apply` が置き換えない。指す先が無い symlink は導入済みに数えず、導入の条件を満たせば go install を呼ぶ。辿れない symlink (loop) や、find が通常の file と出したのに確かめられない path があれば、その inventory は「不明」になる。catalog は YAML の anchor・別名 (alias)・マージ (`<<`) を使わない。どこかに 1 つでもあれば、validate-policy と installer の両方ですべての entry を拒否する。yq の版や flag で entry 自身の key とマージの key のどちらが勝つかが変わり、`track_only` を信用できないため。マージの書き方ごとに塞ぐのでは漏れが続いたので、anchor と別名ごと使わない決まりにした。検出は保守的で、値や comment でも書き方によっては (`"<<"` という値、`<<:` を含む comment など) catalog を拒否する (catalog の値に、この文字列は要らない)。doctor は冒頭の policy の検証でこの catalog を拒否して exit 1 で止まるので、ふつうは drift の判定まで進まない。drift の関数 (`report_catalog_drift`) を単体で呼んだときも、警告を出して判定を飛ばす(#724)。逆に、PATH 上の別の場所(GOBIN だった toolchain の dir など)にある copy は導入済みとみなさない(#305。bin の dir が変わった後も、catalog が正しい場所に入れるため)。`go env` の probe は `GOTOOLCHAIN=local` / `GO111MODULE=off` / `GOWORK=off` で実行し、呼出元の `go.mod` / `go.work` による toolchain 自動取得を抑止する。query 失敗、空や不正な GOPATH は「不明」であり、`/bin` へ fallback しない。bin の dir の親を検索できず、dir が在るかを確かめられないときも「不明」で、空の inventory として扱わない(#576)。

installer は inventory の不明と正常な空リストを区別する。取得・解析失敗時は dry-run でも install を計画せず、`--apply` でもその entry を変更しない。失敗を報告して exit nonzero とし、成功した inventory に対する処理は継続する。

## Rules

- profile 名だけで副作用を許可しない。
- unknown profile / module / capability は fail closed。
- destructive な操作は work / client / agent でデフォルト無効(environmentKind の制約として `validate-policy.sh` が hard fail で強制し、副作用のある入口(install-packages / private-backup)も同じ判定で実行時に拒否する。下記参照)。
- secret access、network tunnel、AI tools は personal でも明示的に扱う。
- boolean で足りない capability は enum にする。
- `report` は検査のみ、`enforce` は実際の適用(例: `~/.npmrc` を chezmoi で管理)を意味する。`corepackMode=enable` は手動の `corepack enable` を前提にした検査で、dotfiles は適用しない([supply-chain-corepack](supply-chain-corepack.md))。

## environmentKind の制約

environmentKind は飾りラベルではなく、capability の不変条件を駆動する。`validate-policy.sh` が各 profile を検証するとき、environmentKind が禁止する boolean capability が `true` だと **hard fail**(report-only の warning ではない)する。「work 環境なのに `installPackages=true`」のような矛盾を CI で止めるための invariant(2026-06-14 決定)。

boolean の制約は静的な検証(`validate-policy.sh`)と、副作用のある入口(`install-packages.sh`、`private-backup.sh` の backup / verify / restore)での実行時の拒否の 2 層で当て、違反の判定は `lib-policy.sh` の `profile_environment_kind_violations` の 1 か所にまとめてある(#357)。入口は validate-policy を経ずに起動されうるため、その profile にどれか 1 つでも違反があれば、その入口が使う capability に限らず `[fail] machine profile '<profile>' sets <capability>=true, ..., which environmentKind <kind> forbids; refusing ...` で拒否して exit 1 する。environmentKind が欠落・未知の profile も、制約なしとは読まずに拒否する。表が禁じる capability の値を読めない(yq が失敗する)profile も、違反なしとは読まずに拒否し、validate-policy も fail にする。doctor / preflight は先に validate-policy を走らせて違反なら exit 1 で止まるので、表示は変わらない。

| environmentKind | false 必須の capability |
| --- | --- |
| work | installPackages, installGuiApps, allowSecretsAccess, allowNetworkTunnels, enableAiTools, enableClaudeTelemetry |
| client / agent | installPackages, installGuiApps, allowSecretsAccess, allowNetworkTunnels, enableAiTools, enableBridgeOneHook, enableClaudeTelemetry |
| sandbox | allowSecretsAccess |
| personal | (制約なし) |

enum capability には**禁止値**の制約を同じ仕組みで当てる(#45、2026-07-07 決定)。boolean の
「false 必須」と違い、enum は特定の 1 値だけを禁止し、残りの選択は profile に委ねる:

| environmentKind | 禁止値 |
| --- | --- |
| work / client / agent | `npmHardeningMode=off`(floor は report。off は install-script 防御の全停止で、制限環境でこれになるのは事故のみ) |
| personal / sandbox | (制約なし) |

- 表は `scripts/lib-policy.sh` の `environment_kind_forbidden_capabilities`(boolean)と
  `environment_kind_forbidden_enum_values`(enum 禁止値)が持つ。boolean の表を読む判定も同じ file にある:
  違反の一覧(`profile_environment_kind_violations`。validate-policy と実行時の拒否が使う)、
  capability ごとの許可(`profile_grants_capability`。表が禁じる capability は値によらず許可しない)、
  入口での拒否(`require_environment_kind_limits`)。
- `personal` は明示許可前提なので無制約。`client`・`sandbox`・`agent` は profile がまだ無いが、制約を先に決めてある(profile を追加した時点で効く)。
- **required 値の制約(「work は enforce 必須」)は作らない**(#45 裁定): 会社 Mac の work は
  会社 npm 設定との兼ね合いで report 稼働([supply-chain-npm](supply-chain-npm.md))であり、
  required にすると稼働中のマシンが hard fail する。`corepackMode` も制約対象外
  (off は「意図的非管理」の正当な選択で、security downgrade ではない。doctor が中立報告)。
- 将来 work 等で禁止 capability / 禁止値を正当に許したくなった場合は、warning で迂回せず、この表自体を見直す。

### module を入れてよい環境(`environmentKinds`、#837)

capability を持たない module は、profile に列挙しただけで有効になる。上の表では止まらないので、module の側に、入れてよい
環境の種類を `.chezmoidata/modules.yaml` の `environmentKinds:` で書く。値は次の順に決める。

1. personal と work の両方が使う土台の module は、5 種類すべて。
2. 「personal だけ」と決めた module は `[personal]`。理由は機能の docs に書く。
3. 上の表で決まる module は、その表に合わせる。`gui-apps` は `installGuiApps` を `true` にできる種類。
4. 残りの、選んで入れる module は `[personal, work]`。`client`・`sandbox`・`agent` は、その profile を作るときに module ごとに
   決めて足す。

`claude-settings` と `codex-settings` は、work に配るかを決めていないので、決めるまで 5 種類すべてにして絞らない。

- 種類を足すだけでは、どの profile の管理対象も変わらない。入れるには、profile の `modules:` への列挙も要る。
- **見るのは `validate-policy.sh` だけ**。CI・doctor・preflight はこれを通るが、直接の `chezmoi apply` と、`install-packages.sh`・
  `private-backup.sh` の実行時の拒否は、module の種類を見ない。

## Claude Code sandbox (`enforceAiSandbox`)

`enforceAiSandbox`(boolean)は、Claude Code の native sandbox を managed な
`~/.claude/settings.json` の `sandbox` ブロックとして出すかを gate する。射程は **Claude Code
の Bash tool の fs + network のみ**(OS 全体ではない。`enforce` はここでは「settings に
sandbox ブロックを出して Claude Code に内部適用させる」意)。射程と限界の正本は
[ai-environment-boundary](ai-environment-boundary.md)。

- **極性が逆**。`environment_kind_forbidden_capabilities` の capability(install / secret /
  network / AI tool 導入)は *権限を付与* するので制限環境で false 必須。sandbox は逆に
  *安全を強化* する(ON ほど agent が締まる)ので **forbidden 表に入れない**。制限環境
  (work / client / agent)でこそ true にしたい capability。
- 効くのは **`claude-settings` module が active な profile だけ**(今は personal)。module を
  持たない profile で true にしても settings には反映されない(dangling)。`doctor` が
  この dangling を report する(AGENTS.md の「新しい capability は、最低限 `doctor` が読む section を同梱して導入する」)。
- **既定は全 profile で false**(配線のみ・opt-in)。有効化は allowlist を詰め、push /
  install が壊れないか検証してから cap を反転する別ステップ。
- 将来 agent profile を足すときは「特定 kind で true 必須」(forbidden の逆の不変条件)の
  候補になるが、required 制約は今は作らない(#45 で enum の**禁止値**制約のみ導入し、
  required 方式は不採用とした。上記「environmentKind の制約」)。

## GitHub injection guard (`gateGitHubMcp` / `enableGitHubIsolatedReader`)

GitHub runtime prompt-injection 防御(epic #119)の capability 2 本。射程と限界の正本は
[ai-environment-boundary](ai-environment-boundary.md)。

- **極性は `enforceAiSandbox` と同じ**(安全強化型)。install / secret / network 系と違い
  権限を付与せず agent を締めるので、`environment_kind_forbidden_capabilities` には
  **入れない**(制限環境でこそ true にしたい)。
- `gateGitHubMcp`(boolean): managed `~/.claude/settings.json` の `permissions.deny` に
  `mcp__github` を出して GitHub MCP server を deny する。効くのは `claude-settings` module
  が active な profile だけ(今は personal)。dangling は doctor が report。
- `enableGitHubIsolatedReader`(boolean): **PreToolUse hook 登録**(matcher `Bash`)を出し、
  raw な `gh` 読取を safe-gh 隔離 reader へ誘導する(#137 / #181)。**1 capability が 2 つの
  AI home 両方**に登録を出す — Claude は managed `~/.claude/settings.json` の `hooks`
  (#137、`claude-settings` module)、Codex は user 層の別ファイル `~/.codex/hooks.json`
  (#181、`codex-settings` module。config.toml は codex 所有の live ファイルなので分離)。
  hook body(`personal-safe-gh-hook`)は agent-tools が両 home へ配布し、dotfiles は絶対
  path 参照のみ(登録=dotfiles・実体=agent-tools。path 安定は agent-tools#146 の契約)。
  **steering / fail-open で enforcement ではない**(body 不在・非 2 exit・不正 JSON は
  すべて tool call 続行)。Codex は加えて、登録済みでも一度 `/hooks` trust するまで skip
  される inert stage がある(registration ≠ activation。現行の Codex は起動時に `/hooks` での
  確認を促す警告を出す)。効くのは対応 module(`claude-settings` / `codex-settings`)が
  active な profile だけ。dangling(module 非 active / body 不在)は doctor が report。
- GitHub 由来の deny は専用 capability を作らず **3 tier**(#119 Phase 2 task B): never-legit な
  secret 読取(`~/.ssh` と credential-store の `~/.aws` / `~/.config/gh` / `~/.netrc` /
  `~/.codex/auth.json`(#136)/ `~/.local/share/opencode/auth.json`(#234)/ `printenv` /
  `env` / `gh secret` / `gh api *secrets*` / gh token の表示(`gh auth token` / `gh auth status --show-token` など)/
  keychain の password の読み出し・dump・export(`security`)(#315)/ AWS の認証情報の表示(`aws configure export-credentials` /
  `aws sso get-role-credentials` / `cat *~/.aws/*`)(#639))は **無条件 deny**(`enforceAiSandbox` を待たず常時。
  正確な一覧は [claude-settings](claude-settings.md))。file 系は **Read 側 deny を主軸**とし、
  Bash matcher の path 列挙はしない(等価経路で迂回できる leaky steering。#136)。main / master 直 push と `.env` 読取 deny + release /
  branch-protection ask は **`enforceAiSandbox` に相乗り**(human-legit ゆえ常時 ON にしない)。
- tier3 の main-push deny(`git push * main|master`)は **leaky steering**: ` main` 末尾の explicit
  形しか拾わず bare `git push` / `git push origin HEAD` / refspec(`HEAD:main`)は抜ける(Claude Code
  の matcher セマンティクスを #119 で裏取り)。真の「main 直 push を止める」hard 層は server-side
  branch protection だけ(#131 で入った隔離 reader / safe-gh は steering)。enumeration で
  matcher を広げて塞ぐのは command-string ≠ enforcement のアンチパターンゆえ **しない**。tier3 を
  `enforceAiSandbox` から切り出して常時 ON にする案も、この leak ゆえ「摩擦ゼロだが保護もゼロ」に
  なるため採らない。射程と限界・接続規約の正本は [ai-environment-boundary](ai-environment-boundary.md)。
- **状態**: `gateGitHubMcp` は **personal=true**(Phase 2 で github MCP deny を live 化。
  render→diff→実機 dry-run の検証ゲート済み)、work=false(`claude-settings` 非 active)。
  `enableGitHubIsolatedReader` も **personal=true**(#137 で Claude、#181 で Codex の
  PreToolUse hook 登録を live 化。両 home 同一 body)、work=false。github MCP は現状未構成
  なので deny は実質 no-op = 将来 MCP を足したとき先回りで deny する defense-in-depth。

## Claude MCP exposure (`gateUnusedClaudeMcp`)

Claude Code に接続されていても日常で使っていない MCP を露出から外す capability(#341)。

- `gateUnusedClaudeMcp`(boolean): managed `~/.claude/settings.json` の `permissions.deny` に次の 37 件を出す。
  - claude.ai の hosted connector 5 つを server 単位で: `mcp__claude_ai_Gmail` / `mcp__claude_ai_Google_Calendar` /
    `mcp__claude_ai_Google_Drive` / `mcp__claude_ai_Claude_Docs` / `mcp__claude_ai_Notion`。Notion は #530 で足した。
    Claude Code は Notion を plugin で使う。connector にログインすると同じ tool が別の名前
    (`mcp__claude_ai_Notion__…`)で出て、下の deny に当たらないため。
  - Notion plugin の書込 tool のうち、利用が無いかまれなもの(`mcp__plugin_Notion_notion__<tool>`)。名前 29 個と、
    動詞の glob 3 個(`notion-delete-*` / `notion-restore-*` / `notion-set-*`)で書く。毎日使う
    `notion-update-page` / `notion-create-pages` と読取系は出さない。正確な一覧は template と
    `scripts/test-claude-settings.sh` の exact pin。
  - Notion の tool は接続先の server の側で増える。glob の 3 つの動詞は増えても当たるが、それ以外の動詞の新しい tool は
    漏れる(#744 の時点で 18 個増えていた)。`create-*` と `update-*` は毎日使う 2 つに、`calendar-*-events` は読取の
    list に当たるので、glob にしない。`notion-complete-mcp-setup` は、設定の案内を終えた記録を残すだけなので出さない。
- 根拠は 2026-09-01〜10-08 の Claude Code の transcript の集計(4 つの connector は 0 回、Notion は update-page と
  fetch が大半)。まれに使う 3 つ(move-pages / duplicate-page / create-file-upload)は、ask が人に届くと確かめたら
  ask へ移す予定。
- **極性は `gateGitHubMcp` と同じ**(安全強化型)。権限を付与しないので `environment_kind_forbidden_capabilities`
  には**入れない**。
- 効くのは Claude Code だけ。claude.ai の web / mobile の chat は connector をそのまま使える(connector 自体を外すのは
  claude.ai 側の操作で、ここでは扱わない)。deny は steering で、enforcement boundary ではない。効くのは
  `claude-settings` module が active な profile だけ。dangling は doctor が report。
- **状態**: personal=true、work=false(会社の Mac の MCP の利用は測っていない)。

## quality loop hooks(`enableQualityLoopHooks`)

hook 活用計画 Phase 2(agent-tools#203)の品質ループ 2 本を **登録**する capability(#199)。
契約の正本は agent-tools の `docs/quality-loop-hooks.md`、hook body も agent-tools が両 home
へ配布する(登録=dotfiles・実体=agent-tools。`enableGitHubIsolatedReader` と同じ分界)。

- **極性は安全強化型**(true ほど agent が締まる: lint の steer と Stop の 1 回 block)。
  install / secret / network 権限を付与しないので `environment_kind_forbidden_capabilities`
  には**入れない**(`test-policy.sh` が全 kind で true を許容することを pin)。
- **1 capability が 2 つの AI home 両方**に登録を出す — Claude は managed
  `~/.claude/settings.json` の `hooks`、Codex は user 層 `~/.codex/hooks.json`。hooks object は
  `.chezmoitemplates/agent-hooks-json` で両 home 共有(`enableGitHubIsolatedReader` の
  PreToolUse・`enableHerdrIntegration` の SessionStart と同居。各 capability は自分の event だけを
  足し、hook capability が全部 false のとき、Claude は `hooks` キー自体を出さず、Codex は file ごと
  消える。全部の数は Claude が `enableToolCallRecordHook`(#353)・`enableJaReplyGuardHook`(#497)・
  `enableBridgeOneHook`(#508)・`enableInstructionUpdateNoticeHook`(#547)の Claude だけの 4 つを含む 7 つ、
  Codex はそれを除く 3 つ)。
  - `PostToolUse` / matcher `Edit|Write` → `personal-fast-edit-check`(steering。失敗要約を
    `additionalContext` で返すだけで block しない・自動 fix しない)。
  - `Stop`(matcher なし。Claude Code は非対応・Codex は無視)→ `personal-changed-scope-qa`
    (best-effort gate。宣言 repo の dirty scope に対して hook 自身が `qa_checks` を実行し、失敗した check があれば
    **新しい scope に 1 回だけ** exit 2 で block。`stop_hook_active` では block しない(新しい scope なら check は
    走らせ、失敗はユーザー向けの警告にする)。check command の不在・起動失敗は警告に留め、block しない。同一 scope は
    cache で再実行しないが、実行できなかった check だけは次の Stop で再試行する)。
  - timeout は両 hook とも未指定(両 harness とも既定 600s)。check の実行時間は、宣言した check は宣言側
    (checks.local.json)、既定の check は agent-tools の責務なので dotfiles で値を発明しない。
- **宣言は repo 単位 opt-in、既定の構文チェックは opt-out**: 宣言の正本はユーザー所有・非 tracked の
  `~/.config/agent-tools/checks.local.json`(repo 実 path をキーに `edit_checks` /
  `qa_checks` を宣言)。宣言した check は、宣言した repo でだけ動く。宣言が無い repo では、changed-scope-qa は
  **無言 no-op**。fast-edit-check は、git の repo の中で編集した file に一致する宣言が無ければ、file を実行しない
  既定の構文チェック(`.rb` と `.sh`)だけを走らせる(agent-tools#814。中身は agent-tools の
  `docs/quality-loop-hooks.md` の「既定の check」)。`.sh` は shebang が bash なら
  `/bin/bash -O extglob -n`、それ以外は `/bin/sh -n` で読む(agent-tools#821)。この repo の `scripts/*.sh` は、source 専用の library も含めて 1 行目を
  `#!/usr/bin/env bash` にそろえる(`scripts/README.md` の「実行環境の契約」。#663)。既定は、設定の top-level か repo の entry の
  `"default_edit_checks": false` で止まる。設定の file が在るのに読めないときは、既定を含めて check を走らせない。
  既定は block せず、file の中身を実行せず、repo の中の file で command が変わらないので、登録だけ先行
  しても安全(fail-open)。repo 内の宣言 file は読まない(第三者 repo が任意 command を
  宣言できてしまうため)。
- **honest-label**: enforcement boundary ではない(hook 無効化・`--no-verify` 相当の迂回・
  fail-open)。#199 配備時の実測(Claude Code 2.1.258 / codex-cli 0.145.0)。その後 hook body は
  agent-tools 側で更新されている(Codex `apply_patch` 対応は agent-tools#232、Stop 警告の分離は
  agent-tools#231。実機確認は agent-tools#239 / #237)。現行の契約と実機確認の記録は agent-tools の
  `docs/quality-loop-hooks.md` を正本とする:
  - Claude Code: PostToolUse の失敗要約は `additionalContext` で届く。Stop は失敗 scope で 1 回
    block(exit 2 + stderr がモデルに届く)。block しない警告(`stop_hook_active` の 2 回目、同一 scope の
    未解消の失敗、check を実行できないとき)は exit 0 + `systemMessage` の**ユーザー向け警告**で、モデルへの
    追加指示や継続要求は出さない(agent-tools#231。Stop の `additionalContext` は会話を継続させるので警告には
    使わない。#199 配備時は Stop の additional context で届けていた)。稼働中 session も settings.json の変更を
    file watcher で自動反映。
  - Codex: fast-edit-check は `apply_patch` の `tool_input.command` から対象 file を取る(agent-tools#232。
    #199 配備時の codex-cli 0.145.0 では body が `file_path` しか読まず無言 no-op だった)。agent-tools 側の
    Codex 0.153.4 native smoke で、check 失敗の要約が `additionalContext` でモデルに届くことを確認済み。
    Stop の **block 経路**は動く(理由がモデルに届き続行)。**非 block の警告**(exit 0 + `systemMessage`)は
    ユーザー向け警告で、`codex exec` の出力には現れず、TUI では `Hook` 通知として表示される
    (agent-tools#237 の実機確認。継続要求は出さず、block にもならない)。
  - Codex は登録後に一度 `/hooks` trust が要る(registration ≠ activation。hook 定義を変えると
    再 trust。未 trust の間は skip され、起動時に `/hooks` を促す警告が出る)。
- **doctor**: 両 home の登録 + body presence(contents-blind)、`checks.local.json` の presence
  (無い・regular file・それ以外・確かめられないの 4 通り。「無い」は ENOENT と確かめられたときだけ。directory や
  指す先の無い symlink と、親の directory を辿れないときは、hook が設定エラーとして既定を含めて何も走らせないので
  warn。**中身は読まない** — hook が実行する command を列挙する file なので)、best-effort の
  但し書きを report する。module 非 active / body 不在は dangling / fail-open として warn。
  capability=false でも live の settings.json / hooks.json に登録が残っていれば、file ごとに action にする
  (同一 home で personal → 他 profile に切り替えると module 非 active の managed file は
  prune されず hook が動き続けるため。git-hook-gates の lingering check と同型)。その profile が
  file を管理していれば(settings module が active)次の apply で消えると、管理していなければ手で消すと
  案内する。在るのに通常の file でない、または読めない file は、登録を確かめられないので warn にする。`~/.claude` / `~/.codex` を辿れず(検索の権限が無い、symlink の loop)、file が在るかを確かめられないときも同じく warn にする。不在と扱うのは、親に入れてそこに file が無いときと、親が無い・dir でないと確かめたときだけ(#439)。safe-gh の PreToolUse hook
  (`enableGitHubIsolatedReader`)も同じ検査で見る(#201)。
- **状態**: personal=true(#199 で両 home に登録)、work=false(agent-tools 未配備・
  claude-settings / codex-settings も非 active)。

## herdr integration(`enableHerdrIntegration`)

herdr 0.9.0 の agent integration(`herdr integration install claude|codex`)が両 AI home に
置く **SessionStart hook を登録**する capability(#225、agent-tools#252 からの hand-off)。
hook は herdr の pane 内で起動した agent の session id を herdr server に報告する(native
session restore 用。Claude の lifecycle state は引き続き画面検出)。

- **決定: 登録=dotfiles / 実体=herdr**。managed な `~/.claude/settings.json` /
  `~/.codex/hooks.json` は managed-wins なので、installer が live file に書いた登録は
  `chezmoi apply` で消える。逆に body(`~/.claude/hooks/herdr-agent-state.sh` /
  `~/.codex/herdr-agent-state.sh`)は herdr が `HERDR_INTEGRATION_VERSION` header で版管理し
  `herdr integration status` が current / outdated を判定するので、dotfiles は配布しない
  (agent-tools の hook と同じ分界。[config-ownership](config-ownership.md))。
- **installer と同一形で render する**: `bash '<abs path>' session`・`timeout: 10`・Claude は
  matcher `^(startup|resume|clear|compact|fork)$`・Codex は matcher なし。Claude は herdr 0.9.3(integration
  v10)から **entry 全体**を canonical と比べ(`src/integration/claude_settings.rs`)、旧形の matcher `*` の
  entry は置き換える(#274)ので、matcher まで herdr に合わせる。Codex は `type=command` と `command`
  文字列の一致で「登録済み」と判定する(`src/integration/config_edit.rs` の `ensure_command_hook`)。
  これにより `herdr integration install claude` は managed settings.json を **byte 不変**で
  通し(0.9.3 で実測)、`install codex` は hooks.json を同内容で整形し直すだけ(次の `chezmoi apply`
  が managed の整形に戻す)。apply → install でも install → apply でも最終状態は同じ。
- **極性**: 安全強化型ではないが権限も付与しない(install / secret / network 系ではない)
  ので `environment_kind_forbidden_capabilities` には**入れない**(`test-policy.sh` が pin)。
- **fail-open**: body は `HERDR_ENV` / `HERDR_SOCKET_PATH` / `HERDR_PANE_ID` が無ければ exit 0
  (herdr pane 外では無言 no-op)、body 不在は non-blocking な hook error。登録を先行させて
  よい。**enforcement boundary ではない**(session identity の報告のみ)。
- **Codex 固有**: `herdr integration install codex` は codex 所有の `~/.codex/config.toml` に
  `[features] hooks = true` を書く(dotfiles 管理外・doctor も読まない)。hook 定義が増える
  ので一度 `/hooks` で再 trust するまで skip される(registration ≠ activation)。
  また installer は、dotfiles が管理する `~/.codex/hooks.json` も書き直す(2026-11-30 に codex v8 → v10 で、同じ hook の
  key を並べ替え、末尾の改行を消した。#672)。`chezmoi diff ~/.codex/hooks.json` にずれが出るので、並べ替えだけなら
  `chezmoi apply ~/.codex/hooks.json` で管理側に戻す。hook の中身が変わっていたら戻さず、herdr の新しい登録の形を
  template に取り込むかを考える。doctor の入れ直しの action は、Codex のときだけこの 2 つの step も出す。Claude の
  installer は、管理下の `~/.claude/settings.json` を変えなかった。
- **work profile**: `claude-settings` / `codex-settings` が非 active なので dotfiles は登録を
  持てない → capability は false。work 機では `herdr integration install` が unmanaged な
  両 file に登録と body の両方を持つ(managed-wins の衝突が無いので installer 任せでよい)。
  doctor は capability=false でも `herdr integration status` の見え方を出す(current なら info、
  current 以外(not installed / outdated / needs repair)なら action として warn。下記「doctor」)。
- **doctor**: 両 home の登録 + body presence(contents-blind。登録は `bash '<path>' session`
  で起動するので実行ビットは見ず、読取可能な通常ファイルかで判定)+ `herdr integration
  status` の currency(current / outdated / needs repair。herdr は body header を読むだけで
  server 不要・書き込み無し。**5 秒の期限付きで実行し exit 0 のときだけ出力を採用** — herdr
  が PATH に無ければ「currency 未確認」の `info`、失敗、hang、知らない状態は `warn` にし(#767)、doctor を止めない。
  一時ファイルは使わず(mktemp 失敗で report-only 契約を破らない)、stdin は `/dev/null`
  (対話 prompt で待たない)、期限到達時は probe の process tree ごと回収し、doctor が
  INT / TERM で中断されても trap で回収する)を report-only で出す。この期限付き実行は
  doctor 共通の `bounded_probe` helper に置く(#231。`1Password` section は、以前は
  `op whoami` をこの helper で回していたが、今は `op` を実行しない、#662)。module 非
  active は dangling として warn。capability=false は宣言上の
  状態として報告し(live 登録は probe しない)、herdr 自身の見え方を home ごとに info で
  添える — settings module が active な home では「managed file なので installer が足した
  登録は次の apply で消える drift」、非 active な home では「unmanaged なので登録も body も
  installer 任せ」。後者(work 機)で herdr が PATH にあるのに not installed / outdated なら
  **action として warn し、末尾の next actions に `herdr integration install <agent>` を出す**
  (#227 — 新マシンで手動の installer 実行に気づける唯一の経路)。herdr が PATH にあるのに
  答えを読めなければ、どちらの home でも `warn` にし、herdr が PATH に無ければ、調べるものが無いことを 1 行で出す。capability=false で body が残っても害は無い
  (登録が無ければ呼ばれない。`herdr integration uninstall` が両方を消す)。
- **状態**: personal=true(#225)、work=false。

## tool call record hook(`enableToolCallRecordHook`、#353)

Claude Code の tool 呼び出しを 1 件 1 行の JSON で記録する agent-tools の hook body `personal-tool-call-record-hook`(agent-tools#454)を、managed `~/.claude/settings.json` に登録する capability。

- `enableToolCallRecordHook`(boolean): on のとき `SessionStart`(matcher なし)と `PreToolUse` / `PostToolUse` / `PostToolUseFailure` / `PermissionDenied` / `PermissionRequest`(matcher `*`。`PermissionRequest` は確認の回数を実測するため。#505、agent-tools#639)に同じ body を `async: true`、`timeout: 10` で登録する。`PreToolUse`・`PostToolUse`・`SessionStart` は既存の entry(safe-gh / fast-edit-check / herdr)の後ろに 2 つ目の entry として足し、既存の entry は変えない(herdr は entry 全体で照合するので、配列に entry が増えても managed と認識する)。off のときの出力が従来と JSON として同じことは `test-claude-settings.sh` が pin する(record の entry を消した on-render と正規化して比較)。byte 単位の同一は #355 の PR で変更前の render と diff を取って手で確認した(自動 test には無い)。
- body の契約は agent-tools の `docs/tool-call-record-hook.md` が正本: 判断しない・stdout 無し・exit 0 固定(fail-open)。引数は key だけで値は書かない(例外は `PermissionDenied` の `reason`)。出力先は `${XDG_STATE_HOME:-~/.local/state}/agent-tools/personal-tool-call-record-hook/claude-code.jsonl`。`async: true` にするのは、async の hook は block できず、記録の失敗や遅延が tool call に届かないため(Claude Code 2.1.295 の hooks docs、2026-10-09 に確認)。
- **強度ラベル**: 記録 / fail-open。主体は client の自己申告まで、JSONL は同じ OS user が書き換えられる。guardrail であって enforcement boundary ではない。
- **Claude だけ**。Codex の `hooks.json` には出さない(agent-tools#454 の scope 外。必要になったら別 Issue)。`.chezmoitemplates/agent-hooks-json` が `agentDir == ".claude"` のときだけ出す。
- **極性は `enableQualityLoopHooks` と同じ**(権限を付与しない)。`environment_kind_forbidden_capabilities` には**入れない**(`test-policy.sh` が pin)。
- **状態**: personal=true、work=false(会社の Mac での記録の扱いは別に決める)。body が未配備(agent-tools の `sync --apply` 前)でも hook の欠落は non-blocking なので、先に登録しても安全。body の有無と dangling は doctor が report。

## 日本語の答えの guard(`enableJaReplyGuardHook`、#497)

turn の最後の答えが英語に逸れたとき、1 回だけ止めて日本語で書き直させる agent-tools の Stop hook の body `personal-ja-reply-guard`(agent-tools#588)を、managed `~/.claude/settings.json` に登録する capability。

- `enableJaReplyGuardHook`(boolean): on のとき `Stop`(matcher なし)に body を `timeout: 10` で登録する。値は agent-tools の `docs/ja-reply-guard.md` の「登録 (dotfiles)」と同じ。`enableQualityLoopHooks` の `personal-changed-scope-qa` の entry の後ろに 2 つ目の entry として足し、既存の entry は変えない。off のときの出力が従来と JSON として同じことは `test-claude-settings.sh` が pin する。
- body の契約は agent-tools の `docs/ja-reply-guard.md` が正本。逸れていたら stderr に書き直しの依頼を書いて exit 2 で止める。`stop_hook_active` が true なら止めないので、changed-scope-qa と並べても止め直しの loop にならない。入力が読めない・例外・body が無いときは turn を通す(fail-open)。英語で答えてほしい session は env の `AGENT_TOOLS_JA_GUARD_DISABLE` を空でない値にして止める。
- **強度ラベル**: steering / fail-open。答えの言語の判定は body の heuristic で、enforcement boundary ではない。
- **Claude だけ**。agent-tools の manifest の target が claude-code だけなので、Codex の `hooks.json` には出さない。`.chezmoitemplates/agent-hooks-json` が `agentDir == ".claude"` のときだけ出す。
- **極性は `enableQualityLoopHooks` と同じ**(権限を付与しない)。`environment_kind_forbidden_capabilities` には**入れない**(`test-policy.sh` が pin)。
- **状態**: personal=true、work=false(work は claude-settings を管理しない)。body が未配備でも hook の欠落は non-blocking なので、先に登録しても安全。body の有無と dangling は doctor が report。

## Bridge One の hook(`enableBridgeOneHook`、#508)

Bridge One(個人用の Control Center。repo は kosako/BridgeOne)の hook を、managed `~/.claude/settings.json` に登録する capability。承認に答える PermissionRequest の hook と、記録用の 2 つ(#779)の 3 種類がある。hook の本体と配備は Bridge One の repo(`tools/hook-deploy/deploy.mjs`)が持ち、dotfiles は登録だけを行う。work では登録も dotfiles の外で行い、dotfiles は方針の表と docs と doctor の report だけを持つ(#512。下記)。off なのに登録が残っていれば、管理外の file でも doctor が警告する(#766)。

- `enableBridgeOneHook`(boolean): on のとき、`~/.local/share/bridge-one/hook/current/bin/` の起動用の script 3 つを次のとおり登録する。

  | event | matcher | script | async | timeout (秒) |
  | --- | --- | --- | --- | --- |
  | PermissionRequest | `*` | `permission-request` | なし | 600 |
  | SessionStart、UserPromptSubmit、PreToolUse、CwdChanged、InstructionsLoaded | なし | `touch` | true | 10 |
  | PostToolUse、PostToolUseFailure | `AskUserQuestion\|Bash` | `tool-end` | true | 10 |

- command の形は、Bridge One の配備の script が表示するものと同じ。`exec`、single quote で囲んだ path(`'` は `'\''`)、redirect の順に書く。redirect は、承認の hook が ` 2>/dev/null`、記録用が ` >/dev/null 2>&1`(async の stdout は次の turn に渡りうるため)。HOME に空白や quote があっても 1 語の path になり、起動の失敗の error も出ない。`exec` が無いと、macOS の `/bin/sh` が hook の親として残る。hook は親が消えたら自分で終わるので、残った shell のせいで Claude Code の異常終了に気づかず、最長 590 秒待ち続ける(#740)。
- どの entry も、その event の最後に足す。既存の entry は変えない。off のときの出力が従来と byte 単位で同じことは `test-claude-settings.sh` が pin する。承認の hook に `async` と `onFailure` は付けない(決定を返せるようにし、失敗したら承認を端末に戻すため)。
- **記録用の hook は何も決めない**(#779)。同じ Mac の host に、session が触れた場所(作業 directory と、tool の入力・prompt の `@`・読み込んだ指示から分かる path)と、終わった Bash と質問の入力を送る。prompt の本文、file の中身、tool の結果は送らない。起動から 3 秒の上限で自分で終わる。承認の要らない操作も host に届くようになる。今の host は cloud に何も送らず、終わりの通知は送らないと Bridge One が決めている。何をどこまで送るかの正本は Bridge One の `session-host/README.md` で、dotfiles は確かめない。
- **承認の hook は、ほかの hook と違い、決定 (allow / deny) を返しうる**。Bridge One の host が答えたときだけ返す。host が動いていない間・起動用の script が無いときは何も出力せず、承認は端末の dialog に戻る。Bridge One の設計は、決定を返す別の PermissionRequest hook と併存させない。dotfiles が出す PermissionRequest の hook で決定を返しうるのはこれだけで(記録 hook と Bridge One の記録用の hook は async で決定を返さない。`test-claude-settings.sh` が pin)、利用者が手で足した hook との併存は dotfiles の範囲の外。
- **強度ラベル**: 承認の経路の追加。enforcement boundary ではない(同じ uid の process は hook も host も書き換えられる。Bridge One の文書の前提)。work の「決定はその Mac の中からだけ」(下記)も Bridge One の session-host が守る制限で、dotfiles は強制も確認もしない。
- **Claude だけ**。Bridge One は Claude Code の hook にだけ繋ぐので、Codex の `hooks.json` には出さない。`.chezmoitemplates/agent-hooks-json` が `agentDir == ".claude"` のときだけ出す。
- **極性は権限付与型**。外の host が承認に答えられる経路を足すので、`environment_kind_forbidden_capabilities` の client / agent の行に入れる(個人の Bridge One が、client や無人の agent の環境の承認に答えないため)。personal と sandbox は true にできる。work は #512 で行から外した(次の項目)。どの kind で禁じるかは `test-policy.sh` が pin する。
- **work は、その Mac の中からだけ決定を受ける形に限って true にできる**(#512)。Bridge One は work の Mac の Claude Code の session も扱う方針に変えた(Bridge One 側の判断 D42)。ただし work の session の承認に答えるのは、その Mac の中の端末の dialog と、その Mac で動く Bridge One の端末の画面(TUI)だけにする。cloud からの決定は、その Mac の session-host と cloud の両方で拒む。work の Mac から外に出すのは、別名・状態・時刻などの最小限の情報だけにする。#508 が禁じた理由は「個人の Bridge One が仕事の環境の承認に答える」ことなので、答える場所が work の Mac の中に閉じるこの形とは両立する。この制限を守るのは Bridge One の側で、dotfiles の flag は local と cloud を区別しない。
- **work の登録は dotfiles の外で行う**。work は claude-settings の module を持たず、`~/.claude/settings.json` は管理の外にある。work で true にしても dotfiles は何も render しない。登録は、Bridge One の配備の script が表示する文字列を、その Mac の `~/.claude/settings.json` の PermissionRequest に手で足す。flag は意図の宣言にとどまる。doctor は、管理外の `~/.claude/settings.json` の PermissionRequest の command に起動用の script の path が何回現れるかと、1 つなら、配備の script が表示する entry と同じかだけを読む(中身は表示しない)。記録用の hook の登録は見ない。読めない file、厳密な JSON の object 1 つでない file (jq で読む。jq が無い・失敗するときも)、不在を確かめられない file は、未登録ではなく未確認と report する。あわせて起動用の script の有無と、決定の出どころは Bridge One の側の制限であることを report する。personal や sandbox で claude-settings が無いときは、今までどおり dangling と report する。
- **状態**: personal=true(#510。利用者が Bridge One の試験(K13)を始めた 2026-11-08 に on にした)、work=false。work は、Bridge One の K13 の 2 段目(cloud に繋がない、work の Mac の中だけの試験)で、利用者が true にして手で登録してよい。この試験の host は network に繋がないので、決定は Mac の中からしか来ない。試験の項目に登録が入るので、true にするのは試験の前になる。work の Mac の session-host を cloud に繋ぐ前に、cloud からの決定を拒むことを Bridge One の側で確かめる(dotfiles は確かめない)。起動用の script が未配備でも承認は端末に戻るので、先に登録しても安全。登録と起動用の script の有無と dangling は doctor が report。test は commit された値に依らないので、off に戻すときは profile の値とこの行を変える。

## 運用 instruction の更新の知らせ(`enableInstructionUpdateNoticeHook`、#547)

配備で運用 instruction を変えても、配備の前から続いている Claude Code の session は古い版のまま動く(agent-tools#688)。それを知らせる agent-tools の hook の body `personal-instruction-update-notice` を、managed `~/.claude/settings.json` に登録する capability。

- `enableInstructionUpdateNoticeHook`(boolean): on のとき、`SessionStart`(matcher なし)と `UserPromptSubmit` に body を `timeout: 10` で登録する。`async` は付けない。値は agent-tools の `docs/instruction-update-notice.md` の「登録 (dotfiles)」と同じ。`SessionStart` では herdr と記録 hook の entry の後ろに足し、既存の entry は変えない。`UserPromptSubmit` は `SessionStart` の直後に出す。どちらも、Bridge One の hook が on なら、その `touch` が後ろに続く。off のときの出力が従来と byte 単位で同じことは `test-claude-settings.sh` が pin する。
- body の契約は agent-tools の docs が正本。`SessionStart` では、配備済みの `~/.claude/agent-tools/CLAUDE.md` の節ごとの hash を session ごとに記録し、何も出さない。`UserPromptSubmit` では記録と今の file を比べ、違うときだけ、変わった節と file の場所を `additionalContext` と `systemMessage` で出す。exit は常に 0 で、network に触れず、外部の command も起動しない。記録は `${XDG_STATE_HOME:-~/.local/state}/agent-tools/personal-instruction-update-notice/` の下に置く(dotfiles は管理しない)。
- **強度ラベル**: steering。読み直しを促すだけで、読み直しを強制しない。enforcement boundary ではない。
- **Claude だけ**。Codex は global の `AGENTS.md` を request のたびに読み直すので対象外で、agent-tools の manifest の target も claude-code だけ。`.chezmoitemplates/agent-hooks-json` が `agentDir == ".claude"` のときだけ出す。
- **極性は `enableJaReplyGuardHook` と同じ**(権限を付与しない)。`environment_kind_forbidden_capabilities` には**入れない**(`test-policy.sh` が pin)。
- **状態**: personal=true、work=false(work は claude-settings を管理しない。会社の Mac への配備は #547 の範囲の外)。body が未配備でも hook の欠落は non-blocking なので、先に登録しても安全。body の有無と dangling は doctor が report。

## Claude Code の telemetry(`enableClaudeTelemetry`、#523)

Claude Code の OpenTelemetry(metric と event を OTLP/HTTP で送る)を、managed な `~/.claude/settings.json` の `env` で
有効にする capability。

- `enableClaudeTelemetry`(boolean): on のとき、送り先の file(`~/.config/dotfiles/claude-telemetry.local`。管理外・
  非コミット)があれば、`env` に telemetry の変数を出す。送り先は apply のときに template が読み、live の file にだけ書く。
  file が無ければ出さず、前の apply の `env` も消す(残ると送り続けるため)。形の正しくない file では render が失敗する。
  出す変数と file の形は [claude-settings](claude-settings.md) の「telemetry」。
- **極性は外へ data を送る側**。session の metadata(Bash の command、file の path、account の id など)を machine の外へ
  出しうるので、`environment_kind_forbidden_capabilities` の work と client / agent の行に入れる(work には配布しない。
  2026-11-11 に決定)。どの kind で禁じるかは `test-policy.sh` が pin する。
- **強度ラベル**: 送る範囲の宣言で、enforcement boundary ではない(同じ uid の process は settings.json も環境変数も
  変えられる)。
- **Claude だけ**。Codex の `[otel]` は、Codex が持つ `~/.codex/config.toml` に人が書く([otel-backend](otel-backend.md))。
- **状態**: personal=true、work=false。file が無い間は何も送らないので、先に on にしても安全。file の有無と dangling は
  doctor が report する。

## Codex review / worker profile file(`codexReviewEffort` / `codexWorkerEffort`、#264 / #299)

agent-tools の `personal-codex-review` と `personal-codex-worker` が使う Codex の reasoning effort を、
対話の既定(`~/.codex/config.toml`)と分けて軽くするための profile file を `codex-settings` module が配る
(agent-tools#339 の hand-off)。file 名は agent-tools の公開契約で、中身は dotfiles・読むのは agent-tools・
Codex は書き換えない(codex 所有の `config.toml` とは別 file)。

- `~/.codex/agent-tools-review.config.toml` / `~/.codex/agent-tools-worker.config.toml`: review も worker も
  `-p` を使わず `--ignore-user-config` で起動し、`config.toml` の top-level を base に、この file の top-level の
  `model` / `model_reasoning_effort` だけを key ごとに重ねて `-c` で渡す(review は agent-tools#358 からこの形)。
  **他の key は読まれない**(例: `service_tier` を書いても review にも worker にも効かない)。読み手(worker の
  preflight と同じ。TOML parser は持たない)が読むのは最初の table header より前だけで、そこから先の行は無視する
  (table の中に effort を書いても効かない)。その範囲の各行は空行・comment・`bare_key = <1 行で閉じる scalar か
  平坦な配列>` のどれかでなければならず、`model` / `model_reasoning_effort` は 1 行の basic string(値は
  `[A-Za-z0-9._-]+`)で 1 回だけ。外れると fail-closed にする(worker は preflight で止まり、review は BLOCKED)。
  dotfiles が配る file はさらに狭く、comment と `model_reasoning_effort = "<値>"` の 1 行だけにしている。
- 値は enum capability(`off` / `minimal` / `low` / `medium` / `high` / `xhigh`)。`off` なら file が空 render に
  なり、apply 済みの file も消える(テンプレート自己 gate)。現状は personal = review `xhigh` / worker `high`
  (#268)、work = `off`(codex-settings が非列挙。work で置くかどうかと値は plan / 課金の違いを見て別に決める)。
- **中身**: どちらも effort だけ。`model` は置かず、`config.toml` の top-level の値を使う。model の指定(単価の差が
  大きい)は、消費を見てから enum capability で足す。
- **service tier(#271 → #299 で廃止)**: #271 で review 用 file に `service_tier = "default"` を書いて review を
  Fast mode(Standard の 2.5 倍の credit)から外していた。agent-tools#358 で review も `--ignore-user-config` で
  起動して `service_tier` を再指定しなくなり、`config.toml` の Fast も届かなくなった(agent-tools の説明では
  Codex の既定の tier)ので、何も駆動しなくなった `codexReviewServiceTier` を #299 で外した。
- **doctor**: 2 つの file の presence のみ(中身は config 値なので出さない)。module 非 active の profile では
  手置き・他 profile の残置を中立に表示し、`off` 以外の値は dangling として warn。`CODEX_HOME` が
  `~/.codex` 以外を指すと agent-tools はそちらを読むので warn する。

## OpenCode settings(`opencode-settings` module、#234)

第 3 の AI harness。capability ではなく **module 列挙だけで gate**(claude-settings / codex-settings と
同型): managed な `~/.config/opencode/opencode.json` に permission の床(secret floor の read / bash
deny・bash は既定 ask で local の読み取りと git の操作だけ allow(#381)・外向きと昇格は ask)、`autoupdate: false`(update-policy)、`share: "disabled"`、
`instructions`(agent-tools 配布の運用ルール。OpenCode は `@` import を辿らない)を置く。provider /
model / auth / plugin / mcp は local(`OPENCODE_CONFIG` が指す file・`auth.json`)で managed には書かない。
skill は `~/.claude/skills` を OpenCode が直接読むので再配布しない。

- **boundary ではない**: OpenCode は設定を global → local → project の順に **merge・後勝ち**するので、
  project 側で床を allow に戻せる。managed `settings.json` と同じ「public-safe な既定」。
- **Claude 側の secret floor** に `Read(~/.local/share/opencode/auth.json)` を追加(Codex `auth.json` と
  同型・無条件 deny)。
- **doctor**: presence(`opencode` / managed 床)と `auth.json` の存在のみ(中身・provider 名は読まない)。
  module 非 active は「not managed」。乖離は managed drift section。
- **状態**: personal のみ列挙、work は非列挙。plugin による hook parity と相互レビュー契約への追加は
  OpenCode 導入 Phase 2(agent-tools#295)で、plugin は agent-tools が `plugins/personal-*.js` として配る。
  dotfiles の doctor は plugins dir の配置と二重読込を静的に確認し(#263)、`personal-agent-tools` の init を既存の OpenCode の
  log の目印で「確認できた / 未確認」と報告する(#311)。どちらも OpenCode は起動しない。詳細は [opencode-settings](opencode-settings.md)。

## Git global ignore(`git-ignore` module、#248)

AI agent の local-only file(agent packet `.agent-packets/`、session 状態 `.agent-session-progress/`、
Claude Code の `**/.claude/settings.local.json`)を
全 repo から除外する managed な global gitignore `~/.config/git/ignore`。git 既定の excludes 場所に置き、
managed `~/.gitconfig` は `core.excludesFile` を pin しない(明示値は host 自身の設定を黙って上書きする)。
git は global excludes を 1 file しか読まないので `.local` は無く、host 固有の除外は各 repo の
`.git/info/exclude`。

- **module 列挙だけで gate**(capability 無し)。personal のみ列挙、work は非列挙(packet を書く運用が
  無く、会社 Mac の既存 global ignore を diff 無しで置換しないため。採用は preflight で既存を見てから)。
- **doctor**: managed file の presence、git が実際に読む excludes path との一致、pattern 行の drift。
  **preflight**: `core.excludesFile` 設定の warn(値は出さない)。
- 実挙動(`.gitignore` の無い repo で `git status` に出ない)は `test-git-ignore.sh` が throwaway HOME で
  pin する。詳細は [git-ignore](git-ignore.md)。

## herdr config(`herdr-config` module、#261)

herdr の config `~/.config/herdr/config.toml`(UI の設定と組み込み通知の配信先 `[ui.toast] delivery`)を
managed にする。agent-tools の herdr 運用は worker の完了を OS の通知で知る前提で、この file を
dotfiles の管轄として扱う(herdr の既定の delivery は `off`)。同じ dir の `session.json`・log・socket は
herdr の実行時状態で管理しない。herdr は 1 file しか読まない(`HERDR_CONFIG_PATH` > `$XDG_CONFIG_HOME/herdr/config.toml` >
`~/.config/herdr/config.toml`)ので `.local` は無い。

- **module 列挙だけで gate**(capability 無し)。personal のみ列挙、work は非列挙(会社 Mac の既存 config を
  diff 無しで置換しないため。採用は preflight で既存を見てから)。
- **doctor**: managed file の presence、環境変数による読み先のずれ、`herdr config check`(期限付き。parse error の
  とき herdr は黙って全部既定値で動くため)。
- 設定値と apply の範囲(隣の file に触れない)は `test-herdr-config.sh` が pin する。詳細は
  [herdr-config](herdr-config.md)。

## agent-tools の残量の読み取り口(`agent-tools-usage-reader` module、#301)

agent-tools の割当と maintenance sweep が残量を読むための設定 `~/.config/agent-tools/usage-reader.json` を
managed にする(agent-tools#385 の hand-off)。agent-tools が配る固定の wrapper `personal-usage-reader` がこの
file の `argv` を shell を通さず起動する。file 名と key(`argv` / `timeout_sec` だけ)は agent-tools の公開契約で、
中身は dotfiles・読むのは agent-tools・agent-tools は作らず書き換えない(#264 の Codex profile file と同じ分担)。
中身は statusLine と同じ tacho の `status --json`(path は `{{ .chezmoi.homeDir }}/go/bin`)。

- **module 列挙だけで gate**(capability 無し)。personal のみ列挙、work は非列挙(会社機に tacho がまだ無い)。
  置かない machine では agent-tools は「読み取り口なし」で動く。
- strict な JSON で知らない key は不正なので、managed-by の見出しを置けない(managed-path orphans の対象外)。
- **doctor**(読み取り口は実行しない): `XDG_CONFIG_HOME` による読み先のずれ、presence、契約に合うか(規則は
  写さず、`enableAgentToolsStatus=true` の opt-in の下で agent-tools の wrapper の `--check` に判定させる。#303)。
- 中身と apply の範囲は `test-agent-tools-usage-reader.sh` が pin する。詳細は
  [agent-tools-usage-reader](agent-tools-usage-reader.md)。

## local の OpenTelemetry backend(`otel-backend` module、#514 / #517)

AI agent の telemetry を手元で受ける backend(grafana/otel-lgtm)の定義を managed にする: container の定義
`~/.config/otel-lgtm/compose.yaml`、受け取った生の log と metric を host に保管する Collector の設定
`otelcol/archive.yaml`、AI agent 用の Grafana の dashboard(`grafana/` の provider と JSON)。agent-tools#652 が、
skill の起動する Codex の送り先として loopback の受け口を前提にしており、その受け口の構築を dotfiles が持つ。
container runtime(Colima・docker の CLI・docker-compose)は software catalog で入れる。

- **module 列挙だけで gate**(capability 無し)。personal のみ列挙、work には配布しない(2026-11-11 に決定。work と
  共通にする capability は作らない)。
- **apply は file を置くだけ**。Colima の起動・常駐の登録(`brew services`)・container の起動は、人が明示して
  実行する(暗黙の install と常駐を避ける)。Colima の VM と設定・docker の context・container と volume・保管の
  file(`~/.local/share/otel-lgtm/archive/`)は管理しない。
- 定義が守る性質: image は版と digest の両方で固定、port は 3 つとも `127.0.0.1` だけ(Grafana は認証なしで応え、
  Colima は address を省いた公開を host の全 interface に転送する)、host の path は許可した bind だけ(compose の
  directory の下を読み取りだけで、保管の directory を書き込み可で。どれも `create_host_path: false`)、named
  volume の宣言は空、権限を広げる key を使わない、Prometheus が delta の metric を変換する。保管の設定は `*/archive`
  の pipeline を足し、image の `logs` と `traces` の pipeline の processors を、中身や path を落とす処理と `batch` に置き換える
  (#564・#571)。置き換えは image の pipeline の名前と processor に頼るので、image を更新するときに確かめる([otel-backend](otel-backend.md)
  の「image の更新」)。file は 1 年残す。`test-otel-backend.sh` が pin する。
- Colima の VM は、host の directory を 2 つだけ mount する(`~/.config/otel-lgtm` を読み取りだけ、
  `~/.local/share/otel-lgtm/archive` を書き込み可)。`$HOME` 全体は見せない。
- VM の DNS の port 53 を host に転送しない(#658)。managed な Lima の全体の override
  `~/.colima/_lima/_config/override.yaml` が 53 番を無視する。無いと Lima は VM の `127.0.0.1:53` を、特権 port のため host の
  全 interface で待ち受ける。override は Colima のすべての VM に効き、VM の次の起動から読まれる。`test-otel-backend.sh` が
  規則がこの 1 つだけであることを pin する。
- **保存期間は用途で決める**(#520、#528): dashboard が読む Loki と、生の log と metric を持つ保管の file は 1 年。dashboard が
  長い期間では読まない Prometheus と Tempo は 30 日。Pyroscope は自分の profile を送らない。backend は `*_EXTRA_ARGS` の
  指定で、保管の file は `max_days: 365` で。Loki は 1 回の問い合わせの上限も 1 年に広げる(#532)。`test-otel-backend.sh` が
  それぞれの指定を確かめる。
- **doctor**: compose file の presence。file があるときは、実行時の状態を読むだけで確かめる(何も起動しない):
  daemon に届くか、container が running か、image が定義の固定と同じか、公開した port がすべて `127.0.0.1` か、VM の
  host の share が設定(`ro`)と保管(`rw`)の 2 つだけか、Colima が login の常駐に登録されているか。保管の directory の
  有無・mode(0700)・大きさも見る。答えが取れないときは「未確認」と書き、ok にはしない。
- 初回の手順(2 つの directory だけを mount し、`~/.ssh/config` を書き換えさせない Colima の引数)、image の更新、
  残る risk は [otel-backend](otel-backend.md)。

## CI の runner 用の VM(`ci-runner-vm` module、#656)

agent-tools の `personal-ci-runner`(agent-tools#803)が private の repo の CI の job を動かす VM を、Colima の profile `ci`
(`~/.colima/ci/colima.yaml`)として managed にする。otel backend の default の VM とは別の VM にする。

- **module 列挙だけで gate**(capability 無し)。personal のみ列挙する。
- **apply は file を置くだけ**。VM の作成と起動は人が `colima start --profile ci --save-config=false` で行う(flag を付けない
  start は file を Colima の書式に書き直す)。VM の中身と Colima の状態は管理しない。自動起動は
  `ci-runner-autostart` module が持つ(下の「CI の runner の自動起動」)。
- file が守る性質: host の directory を共有しない(`mounts: null`。`[]` は `$HOME` を書き込み可で共有する)、docker の context を
  切り替えない、VM の port を host に転送しない、`~/.ssh/config` を書き換えない。provision の script が、起動のたびに専用の
  nftables の table で、container から host の gateway(lima が host の loopback につなぐ address)への転送と、IPv6 の転送を落とす。
  ほかの provision の script が、起動のたびに VM の DNS を今の IP に合わせ(#710)、VM の時計を合わせるものを `timesyncd` だけに
  する(#828)。
  Colima 0.10.3 が書く key をすべて書く(書かない key は既定になる)。`test-ci-runner-vm.sh` が pin する。
- **doctor**: file の presence。file があるときは、profile の状態と、動いている VM の host の共有と規則、名前を引けるか、時計を
  変えられるものを読むだけで確かめる(provision の script が失敗しても VM は起動するため)。答えが取れないときは「未確認」と書き、ok にはしない。
- 塞ぐのは host の gateway だけ。LAN の機器や host の全 interface の service には届きうる。初回の手順・実測・限界は
  [ci-runner-vm](ci-runner-vm.md)。

## CI の runner の自動起動(`ci-runner-autostart` module、#656 の後半)

login のときに、launchd の user agent(`~/Library/LaunchAgents/local.dotfiles.ci-runner.plist`)が managed の wrapper
(`~/.config/dotfiles/ci-runner-autostart`)を起動し、wrapper が VM `ci` を起こして守りと DNS を確かめてから、agent-tools の
`personal-ci-runner serve` に exec する。

- **module 列挙だけで gate**(capability 無し)。personal のみ列挙する。apply は 2 つの file を置くだけで `launchctl` を呼ばないが、
  `~/Library/LaunchAgents` の plist は次の login から launchd が読む。列挙が自動起動の導入にあたるので、入れる PR は人の承認を
  取ってから merge する(agent-tools#803 の「人の操作」)。
- wrapper は ci-runner-vm の file が無ければ起動しない(無い start は Colima の既定で `$HOME` を共有する VM を作る)。起動の後に
  doctor の「CI runner VM」と同じ 4 つの読み取りで、host の共有が無く、規則がかかり、VM の中から名前を引けることを確かめ、
  確かめられなければ `serve` を起こさない(provision の script が失敗しても start は成功で終わるため)。
- plist に home の path を書かない(launchd が渡す `HOME` で組む)。PATH は system の dir を Homebrew の前に置き、`GH_REPO`・
  `GH_HOST` を渡さない。`ExitTimeOut` と `AbandonProcessGroup` は試し用の job で測って決めた。`~/Library` の 0700 を保つため、
  source の directory は `private_` にする。
- **doctor**: 2 つの file、runner の本体と設定の presence(設定の中身は読まない)、`launchctl print` での job の状態。module の無い
  profile に plist が残っていれば action。値・手順・実測・限界は
  [ci-runner-autostart](ci-runner-autostart.md)。

## private-backup の自動の取得(`private-backup-auto` module、#671)

login のときと毎日 12:00 に、launchd の user agent(`~/Library/LaunchAgents/local.dotfiles.private-backup.plist`)が managed の
wrapper(`~/.config/dotfiles/private-backup-auto`)を起動し、wrapper が期限を見て `private-backup.sh backup` を走らせる。

- **module 列挙だけで gate**(capability 無し)。personal のみ列挙する。apply は 2 つの file を置くだけで `launchctl` を呼ばないが、
  plist は次の login から launchd が読む。backup を始める合図は、人が置き場の file(`~/.config/dotfiles/private-backup-auto.local`、
  非コミット)を書くことで、それまで wrapper は何もしない。止めるときは file を消す。
- 無人で走らせる script は、手元の `main` の commit から `git archive` で取り出したものだけ(作業中の branch・未 commit の変更は
  走らない)。`private-backup.sh` の runtime gate(`allowSecretsAccess`)はそのままかかる。
- 置き場は一覧せず、古い archive を消さない(削除の口を持たない)。完全と数えるのは、共通の marker がその run の archive を
  指し、`capture_incomplete` が false の run だけ。
- **doctor**: 2 つの file、置き場の file の有無と形(path は出さず、置き場に触れない)、wrapper の記録、`launchctl print` での
  job の状態。値・手順・限界は [private-backup](private-backup.md) の「自動の backup」。

## dormant capability の扱い(残す基準)

宣言だけで実装が無い capability を schema に置いてよいのは、次の**両方**を満たすときだけ
(2026-07-02 監査 + #145 で確定):

1. **owner のある生きた契約**: 実装先が issue で追跡されている接続契約
   (例: かつての `enableGitHubIsolatedReader` → #131 で追跡され #137 で配線済み)か、
   roadmap 上の placeholder(例: `enableAiTools`)であること。
2. **doctor 開示**: doctor がその「未実装 / 未配線」を warn として開示していること
   (AGENTS.md「宣言だけで何も駆動しない capability を作らない」の実体)。

**決定済み不使用・doctor 開示なし・owner なしの dormant は削除する**。schema に残すと
「宣言 = 何かが動く」という読みを裏切り、honest-labeling が信用できなくなる。削除しても
git 履歴から復元できる(削除済みの前例は #16 / #145 を参照)。

この基準は #151 で機械検査に接続した: schema の各 capability は `implemented: true|false`
を必須で持ち(欠落は validate が fail)、`implemented: false` は doctor.sh がその
capability 名に言及していることを validate が静的に検査する(source-text の proxy であって
挙動検査ではないが、「schema と profile に居るのに doctor が一度も触れない」型の穴は塞がる)。

### capability 追加チェックリスト

capability を 1 つ追加するときに触る場所(fail-closed の意図的コスト。validate が大半の
漏れを検出する):

1. `capabilities.schema.yaml` — `type` と `implemented` を宣言。
2. `profiles.yaml` — **全 profile** に値を記入(欠落は validate fail)。
3. 危険な権限なら `lib-policy.sh` の `environment_kind_forbidden_capabilities` と
   本 doc の表(2 箇所)+ `test-policy.sh` の cross-check に追加。
   安全強化型(true ほど締まる)は**入れない**(極性は sandbox 節参照)。
   その capability で副作用を許す実行時の gate は `profile_grants_capability` を使い、
   `profile_capability_is_true` を直接使わない(表に足すだけで実行時の gate にも効く。#357)。
4. 実装の配線 — 原則 requires 方式。off にしたとき既存 file を確実に消す必要があれば
   テンプレート自己 gate(下の「capability → 実装の gating 方式(規範)」)。
   `implemented: false` で land する場合は doctor に未実装/未配線の warn を出す section を追加
   (AGENTS.md 規約 + #151 検査)。
5. テスト — render 影響があれば `test-render.sh` の期待 managed set、settings 影響が
   あれば `test-claude-settings.sh` / `test-codex-settings.sh`(hook 登録なら両方)、極性は
   `test-policy.sh`(forbidden 表に入れない capability は「全 kind で true を許容」を pin し、
   最終行 anchor の `insert_once` も新 capability に更新)。doctor の判定は関数だけの test に、
   配線は `test-doctor.sh` に書く(`scripts/README.md` の「新しい判定の書き方」)。
6. docs — capability の意味と制約はこの file に、機能の挙動は機能の docs に書く
   (`AGENTS.md` の「説明を書く場所」)。

### module 追加チェックリスト

module を 1 つ追加するときに直す場所。先に、入れてよいかを下の「Core に入れてよいもの」で決める。

CI が止めるもの:

1. どの module の `paths:` にも宣言していない source の file(`scripts/test-render.sh`)。
2. profile ごとの実際の管理対象と、`scripts/test-render.sh` の期待 managed 一覧の違い。ただし、新しい file を `paths:` に
   宣言しても、profile への module の列挙と、期待一覧への file の追加を両方忘れると、違いが出ないので止まらない。
3. 足した test の file が、`.github/workflows/validate.yml`(job と bash32 の matrix)か、`docs/github-workflow.md` の
   validation の一覧に無いこと。
4. `environmentKinds` が無いことと、列挙した profile の種類がそこに無いこと(`validate-policy.sh`)。値の決め方は上の
   「module を入れてよい環境」。

CI が止めないもの(漏れたまま merge できるので、PR の前に 1 つずつ見る):

1. `.chezmoidata/profiles.yaml` の、使う profile の `modules:` への列挙。列挙しない限り、どの profile でも有効にならない。
2. 要る `requires:` の条件と、`description`(書き方は `AGENTS.md` の「説明を書く場所」)。`validate-policy.sh` は書いてある
   条件を検査するが、必要な条件が全部書かれているかは見ない。
3. 配る file の managed-by の見出し(`Managed by chezmoi`)。profile を切り替えた後に残った file を、doctor の managed-path
   orphans の節がこれで見つける。見出しを置けない形式なら、機能の節で別に見つけるか、見つけられないことを機能の docs に書く。
4. `scripts/doctor.sh` の節。file があるかに加えて、人の手順(組み立て、登録、設定の file)が済んだかを見る。行の意味と
   判定の書き方は `scripts/README.md` の「doctor と preflight の行の意味」。
5. `scripts/preflight.sh` の表。apply が置き換える file は、宣言した path を順に見るので、足さなくても警告される(#768)。
   `.local` への移し先のように、その file だけの案内があれば `replace_note` に足す。managed-by の見出しを置けない
   file なら、`scripts/lib-policy.sh` の `no_header_possible` に足す。
6. `.chezmoidata/backup-paths.yaml`。人が手で書く home の file を使うときに、載せるかを
   [config-ownership](config-ownership.md) の「管理に乗せてはいけないファイル」の決まりで決める。
7. 機能の docs、`README.md` の表と docs の一覧、[config-ownership](config-ownership.md) の表、`scripts/README.md` の節
   (`doctor` に足した節と、足した test)。この file に module ごとの節は作らない。
8. capability も足すなら、上の「capability 追加チェックリスト」。

実機に入れる手順は [github-workflow](github-workflow.md) の「新しい file 種別を managed にするときの標準手順」。

## capability → 実装の gating 方式(規範)

capability が実装を gate する方式は **原則 requires 方式**(module の `requires:` で
path ごと管理対象を gate。`runtime` / `git-signing` / `supply-chain-npm` が例)。
ただし `requires:` は `.chezmoiignore` で source を落とすだけで、apply 済みの target は
削除しない(capability を false にしても既存 file が残置される)。残置されると動き続ける
file(hook 登録・`core.hooksPath` など)は、module の `requires:` ではなく
**テンプレート自己 gate**(gate 条件を満たさなければ空 render → chezmoi が既存 target も削除)で gate する
(`codex-settings` の `hooks.json` / `default.rules`、`git-hook-gates` が例。#184)。
自己 gate で target を消せるのは module が active な profile の中だけで、profile 切替で
module 自体が非 active になった場合の残置は apply では消えない。動き続ける残置(hook 登録・git hook gates の
配線)と managed-by の見出しを持つ file は doctor が警告し、手で消す手順を出す。見出しを持てない file の
それ以外の残置(`~/.codex/rules/default.rules`・`~/.config/opencode/opencode.json`・settings.json の permission
など)は検出しない。残置を自動で片付ける仕組みは作らない(同じ home で profile を切り替える運用を想定しない
ため。#201)。
ファイル自体は常に管理し**中身だけ**を capability で分岐させたい場合は、テンプレート内
分岐を使ってよい(`claude-settings` / `ssh-1password` が例)。その場合は capability true
かつ module inactive の組み合わせを doctor が dangling として警告する section を必ず併設する。

`requires:` の意味論は **boolean / enum の等値のみ**に保つ(不変条件)。module 活性判定は
`.chezmoiignore` の Go template と `lib-policy.sh` の `module_active_for_profile` に
二重実装されており、意味論を拡張すると両方の同時修正が必要になるため。

## Capability Modes

```yaml
npmHardeningMode:
  off: 何もしない
  report: doctor で状態だけ確認する
  enforce: ~/.npmrc を chezmoi で管理する

corepackMode:
  off: 何もしない
  report: doctor で状態だけ確認する
  enable: 手動で corepack enable 済みの前提で、doctor が pnpm / yarn の shim を確認する(dotfiles は corepack enable を実行しない)

codexReviewEffort / codexWorkerEffort:
  off: profile file を配らない(apply 済みの file も消える。agent-tools は config.toml の既定を使う)
  minimal | low | medium | high | xhigh: その値の model_reasoning_effort を書く
```

## Initial Profiles

- `personal`: 個人Mac向け。副作用のある capability は明示的に許可する。
- `work`: 会社Mac向け開発構成。runtime / shell は許可し、install 系は無効(#146 で work-minimal / work-dev を統合)。

## Core に入れてよいもの

新しい module や script をこの repo に入れるかは、次の基準で決める(#755)。今ある module は、この基準を理由に動かさない。

まず、下の「Core に入れないもの」に当たらないこと。そのうえで、次のどれかに当たれば入れてよい。

- 環境を分ける仕組みと、その検査。Git identity、secret、install、supply-chain、AI agent の権限の設定と、doctor / preflight /
  validate。
- この Mac に置く設定と登録。shell、Git、editor、開発の道具の設定、launchd や hook の登録、人が `/etc` に置く設定の中身。
  道具の本体が別の repo や配布元にあるなら、ここに置くのは設定と登録と版の宣言だけにする。
- 設定を新しい Mac に入れる・戻す仕組み。software catalog からの install と、暗号化 backup。
- policy の文書、project の template、secret の参照の形式。
- 独立した小さい道具。次をすべて満たすものに限る。
  - 使うのは自分の Mac だけで、ほかの人や project に配らない。配るものは自分の repo に分け、catalog や installer から入れる。
    AI agent の共通の道具は agent-tools に置く。
  - 動かすのに、新しい常駐の app や runtime が要らない。組み立てた binary は repo に入れない。元の code を置くなら、人が
    組み立てる。
  - apply、shell の起動、doctor だけでは働き始めない。人が command を実行するか、設定の file や道具を用意したときに働く。
  - 専用の test と doctor の行がある。ほかの module から頼られず、module ごと外せる。

どれにも当たらないもの、当てはまるか迷うものは、入れる前に人が決める。置き場所を決めた理由は Issue に残す。

## Core に入れないもの

- 会社名
- クライアント名
- 社内ドメイン
- VPN名
- private registry URL
- 社内GitHub / GitLab URL
- 内部host名
- 実token
- SSH秘密鍵
- 実credential

設定値だけでなく、存在を示すメタデータも情報として扱う。
