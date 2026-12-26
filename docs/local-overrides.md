# Local Overrides

managed な設定 file と、host 固有の local 上書きの境界規約。
zsh(#96 で実装・適用済み)と SSH(#17 で実装・適用済み)はこの規約に従って実装した。
VS Code は未使用のため管理しない(#16。将来採用する場合の手順は下記)。

## 共通原則

- local override file は chezmoi の管理対象にしない。repo にも commit しない。
- secret、会社・クライアント固有の値、host 固有の調整は local override file 側にのみ置く。
- managed file は local override file が存在しなくても壊れないように書く。
- doctor は local override file の存在を report-only で表示してよい。中身は読まないことを原則とし、
  例外は検査に要る次の項目だけにする(ほかの `~/.zprofile.local`・`~/.ssh/config.local`・
  `~/.config/dotfiles/*.local`・`~/.config/agent-tools/checks.local.json` などは存在だけを見る)。
  例外でも、出すのは判定と file の path、照合に使った名前(doctor が持つ key や probe、配置中の plugin)、数(rule の行や
  登録の数、root の数)だけで、読んだ値は表示しない(唯一、下の Git identity の項にある `core.excludesFile` の path は表示する)。
  中身を読む検査を足すときは、この一覧も直す。
  - `~/.claude/settings.json` は、`enableClaudeTelemetry=false` のとき、telemetry の残置を調べる。
    profile が file を管理していなくても、`"CLAUDE_CODE_ENABLE_TELEMETRY"` を固定文字列で探す(#556)。
    JSON の解釈や値の判定はせず、値は表示しない。通常の file でない、読めない、存在を確かめられない場合は warn にする。
  - `~/.claude/settings.json` は、Claude Code の起動の基準(`claudeLaunchBaseline`)の data を持つ profile のとき、live の
    `model` と `effortLevel` の 2 つだけを選んで基準と比べる。ほかの key と値は表示しない(#539。[claude-settings](claude-settings.md))。
  - 管理外の `~/.claude/settings.json`(work)は、`enableBridgeOneHook=true` で `claude-settings` module が非 active な work の
    profile のとき、厳密な JSON の object として読み、PermissionRequest の command に Bridge One の起動用の script の path が
    何回現れるかと、1 つなら、Bridge One の配備の script が表示する entry と同じかだけを見る。中身は表示しない(#512・#740。[policy-model](policy-model.md) の Bridge One の節)。
  - local の allow の file(`~/.config/dotfiles/claude-permissions-allow.local`)は、`claude-settings` module が active な
    profile のとき、rule の行(空行と `#` の行を除く)の数だけを数える。rule は表示しない(#538。下の「Claude Code の local の allow」)。
  - OpenCode の local 設定(`OPENCODE_CONFIG` が指す file と `~/.config/opencode/opencode.local.json`。
    `opencode-settings` module が非 active な profile では managed でない `~/.config/opencode/opencode.json` も)は、
    agent-tools の plugin(`~/.config/opencode/plugins/personal-*.js`)が配置されているときだけ JSON として
    parse し、`plugin` 欄に配置中の plugin と同じ名前があるか(二重読込)を照合する。ほかの欄は使わない
    (#263。[opencode-settings](opencode-settings.md) の「検査」)。
  - `~/.zshrc.local` は、`opencode.local.json` があるのに doctor を実行した shell で `OPENCODE_CONFIG` が
    未設定のときだけ、`OPENCODE_CONFIG` という文字列があるかを `grep -q` で見る(export の行かは見ない。
    #263。[opencode-settings](opencode-settings.md) の「検査」)。
  - 各 project の `.claude/settings.local.json` は、`enableAiPolicy=true` で `claude-settings` module が
    active な profile のとき、標準の project root の下の repo(HOME の下にあればこの repo も)にあるものを読み、
    permission の allow / deny / ask が外向きの probe を承認なしに通すかを評価する(#334。読む repo の範囲は
    [claude-settings](claude-settings.md) の「project 側の allow の堆積」)。
  - agent の起動 root の file(`~/.config/dotfiles/agent-launch-roots.local`)は、`shell-extra` module が active で、
    deploy された `~/.zshrc` に guard があるとき、その guard の関数(doctor が `zsh -f` で実行する)が読む。出すのは
    root の出どころ(既定か file か、使える root が無いか)と数、HOME と download の directory を断るかの判定だけで、
    root の path は出さない(#491。[shell](shell.md) の「agent の起動場所」)。
  - git hook gates の shim(`~/.config/git-hook-gates/hooks/<stage>`。managed)は、`enableGitHookGates=true` で
    `git-hook-gates` module が active な profile のとき、通常の file で実行できるものだけを読む。dispatcher を exec する
    行があるかを、固定文字列の行の一致で見る。出すのは、上書きされたとみなした stage と読めなかった stage の名前と、
    shim の path だけで、中身は表示しない(#615。[git-hook-gates](git-hook-gates.md) の「hook を入れる tool との衝突」)。
  - Git identity の local file(`~/.config/git/<context>.gitconfig`)は、在るときに git が parse できるかと、
    `user.name` / `user.email` に値があるかだけを見る(#202。[git-identity](git-identity.md) の「検査」)。
    ただし doctor を repo の中で実行すると、global の `core.hooksPath` と(`git-ignore` module が active な
    profile では)`core.excludesFile` を引く照会(`git config --global --includes`)で、git は `~/.gitconfig` の
    includeIf のうち `gitdir` の条件がその repo の git directory の path に合うものを辿り、その identity file
    (そこから include される file も)も読む。linked worktree では起動した場所でなく主 repo の `.git` の場所で
    決まる([git-identity](git-identity.md) の「非 personal context の identity reset」)。git はこの path を
    symlink を解いた形と解く前の形の両方で照合し、どちらかが合えば読むので、symlink から入った checkout では
    同じ repo でも起動した path で読む file が変わりうる(実体が `~/src` の外にある repo に `~/src/work/` の下の
    symlink から入り、work tree の top で起動すると work の identity file を読み、実体の path からでは読まない)。
    remote URL による二次判定(`hasconfig`)は、`--global` の照会では repo の remote が見えないので当たらない。
    GitHub の `credential.helper` の照会(`gh-credential-helper` module が active で managed な file が在るとき)は
    repo の外(`/`)から行うので、identity file は読まない。
    `core.hooksPath` と `credential.helper` の値は出さないが、managed な `~/.config/git/ignore` が在り、`core.excludesFile` が
    それと別の file を指すときは、git が読む file としてその path を表示する
    ([git-ignore](git-ignore.md) の「doctor / preflight」)。
- 命名は managed file に `.local` を付ける(`~/.zshrc.local`、`~/.zprofile.local`、`~/.ssh/config.local`)。
  対応する managed file を持たない local 値(trust list・clone context など)は
  `~/.config/dotfiles/<name>.local` に置く(下記)。
- local override file は git/chezmoi 管理外だが、再セットアップに備えた **暗号化バックアップ**の
  対象にできる(`docs/private-backup.md`、issue #60)。

## zsh: local-wins(末尾 source)

managed な `~/.zshrc` はほぼ末尾(widget を包む plugin の zsh-autosuggestions /
zsh-syntax-highlighting の直前)で local file を source する。`~/.zprofile` も末尾で
`~/.zprofile.local` を同じ形で source する。

```sh
[ -r "$HOME/.zshrc.local" ] && source "$HOME/.zshrc.local"
```

zsh は後に評価された設定が勝つため、末尾 source は **local-wins** になる。
shell 設定は利便性の調整が主目的で、host 側の事情(会社の PATH、ツールの hook)が
managed 側の既定値を上書きできる必要があるため、これを意図とする。

## SSH: managed-wins(末尾 Include)

managed な `~/.ssh/config` は末尾に local file を Include する。ただし `Host`/`Match`
ブロックの直後に置くとその section に閉じ込められるため、`Match all` で global に戻してから
Include する。

```text
Host github.com
    IdentityAgent ".../2BUA8C4S2C.com.1password/t/agent.sock"
Match all
Include config.local
```

ssh_config は **first-match-wins** のため、末尾 Include は managed 設定が優先される
**managed-wins** になる。SSH は安全境界(どの host にどの鍵・agent を使うか)であり、
local file が managed の安全設定を上書きできてはならないため、zsh とは逆の勝ち方を意図とする。
`Match all` が無いと Include が直前の Host ブロックに閉じ込められ、local の host が
github.com 接続時しか読まれない(#121)。

local 側は managed が定義していない Host を追加する用途に限る。実装・移行手順は
[ssh](ssh.md)(`ssh-1password` module、`enable1PasswordSSH` gate)。

## VS Code

VS Code は現在この環境で**未使用**(editor は別物)。よって #16 は「VS Code settings を
管理しない」で決着した。当初は capability / `vscode` module / doctor section を dormant で
残したが、**#145 で配線ごと削除**(「決定済み不使用の dormant 宣言は残さない」基準。
基準は [policy-model](policy-model.md) の「dormant capability の扱い(残す基準)」に明文化済み)。

将来 VS Code を採用するときは、git 履歴(#16 / #145)から配線を復元しつつ、
(1) `capabilities.schema.yaml` に `enableVsCodeSettings` を `type: boolean` と `implemented`
付きで再宣言(全 profile への記入と `implemented` の有無が validate で強制される)、
(2) settings template を足し、(3) `.chezmoidata/modules.yaml` に
`vscode` module を `paths` + `requires: { enableVsCodeSettings: true }` 付きで再宣言
(`runtime` / `git-signing` module と同じ形)、(4) doctor section を追加する
(AGENTS.md の「新しい capability は、最低限 `doctor` が読む section を同梱して導入する」規約)。
`.chezmoiignore` の module loop は module の `paths` / `requires` で管理対象を gate するため、
(3) を欠くと template を足しても ignore されたままになる。extensions の自動 install はしない。
テストと docs を含む全手順は [policy-model](policy-model.md) の「capability 追加チェックリスト」に従う。

採用時の設計メモ: VS Code の settings は JSON 単一 file のため source / Include に相当する
仕組みがなく、managed file に一本化するか機械 merge を導入するかをその時点で決める。

## Claude Code settings: managed-wins(user 設定)

managed な `~/.claude/settings.json` は、dotfiles が書く key(plugin / sandbox / hooks 等)に
ついて **managed-wins**(source が正)。ただし `model` は、live に在れば `/model` の選択をそのまま残し、
template の値は file に無いときの既定にだけ使う(`modelSettings` / `autoMode` と同じく手元の key。#360、
[claude-settings](claude-settings.md) の「apply の仕組み」)。Claude が動的に足す permission や、`/sandbox` による
per-project の sandbox 調整は **project の `.claude/settings.local.json`**(chezmoi 管理外。
`.chezmoiignore` は allowlist で宣言外を通さない、#207)に書かれるため、managed な user
設定とは衝突しない。`env` は #523 から managed で(telemetry 用。object 全体を template の値にし、telemetry を出さない
ときは消す)、live の `env` に手で足した変数は apply で消える。host 固有の環境変数は下の表の経路に置く。

host 固有・機密の settings(env / permissions / model 等を、この machine の全 project に効かせたいもの)の
置き場所は、Claude Code が**実際に読む経路**から選ぶ(#245)。user 級の `~/.claude/settings.local.json` は
Claude Code の設定 scope に**存在せず自動では読まれない**(公式の scope は managed → `--settings` →
project local `.claude/settings.local.json` → project `.claude/settings.json` → user `~/.claude/settings.json`。
`settings.local.json` は project scope のみ)。かつてここで案内していたが、置いても効かない。

| 効かせたい範囲 | 経路 | 備考 |
| --- | --- | --- |
| project ごと | その repo の `.claude/settings.local.json` | Claude 自身も動的許可をここに書く(git 除外は自動)。chezmoi 管理外 |
| この machine の全 project(永続) | `CLAUDE_CONFIG_DIR` で config dir ごと別 path に切り替える | `settings.json` / session / plugin も丸ごと別 dir になる。**managed な `~/.claude/settings.json` は読まれなくなる**ので、secret floor の deny や hooks 登録も効かない(上書きではなく置き換え。使うなら別 dir 側に同等の設定を自分で置く)。`~/.zshrc.local` で export する |
| 1 session だけ | `claude --settings <file または JSON>` | managed より弱く project 設定より強い。永続しない |
| 個別の値 | 環境変数(`ANTHROPIC_MODEL` 等) | key ごとに対応が異なる(公式の env-vars 一覧を参照) |

managed template には private 値を入れず、`chezmoi apply` はこれらの経路に触れない(いずれも管理対象外の path)。
`enforceAiSandbox` で出す sandbox ブロックの射程は [ai-environment-boundary](ai-environment-boundary.md)、
Issue #50。

## GitHub trust list(#119)

GitHub injection 防御(epic #119)の trust 基点の local 値は、managed file に焼かず
**`~/.config/dotfiles/github-trust.local`**(chezmoi 管理外・非コミット)に置く。trust の
基点は `is_self`(自分の login + numeric id)で、collaborator / bot は既定 untrusted(方針は
[ai-policy](ai-policy.md))。egress allowlist の local 値も同じ `~/.config/dotfiles/*.local`
規約に従う(OS egress firewall は未実装。具体ファイル名は、実装するときに決める)。

- 共通原則どおり managed 側は trust list が無くても壊れないように書く(fail closed で
  「自分以外は untrusted」に倒す)。
- **`backup-paths.yaml`(category `ai-tools`)に載せ**、再セットアップに備えた **暗号化
  バックアップ**の対象にする(`docs/private-backup.md`、issue #60)。識別子(login / id)は
  public repo に入れないため、暗号化アーカイブが運ぶ。
- doctor は **存在のみ** contents-blind に report する(private-backup section が
  `baseline present/absent: .config/dotfiles/github-trust.local` として表示し、中身=login /
  id は読まない。injection-guard section にも置き場ポインタを出す)。

## clone context mapping(#177)

`gclone`([directory-convention](directory-convention.md))の owner → context 対応の
local 値は、managed file に焼かず **`~/.config/dotfiles/clone-contexts.local`**
(chezmoi 管理外・非コミット)に置く。会社 org 名を public repo に入れないための seam。

- 行形式: `<owner> <context-path>`(例: `<会社org> work/<会社org>`)。`#` 行はコメント。
- repo を名指しする `<owner>/<repo> <context-path>` 行も書ける(例: `kosako/agent-tools agent`、
  #260)。managed の `github.com/kosako` → `personal` より先に評価されるので、kosako の
  agent project を `~/src/agent` に振れる。解決順の全体は
  [directory-convention](directory-convention.md) の「clone(gclone)」。
- 共通原則どおり managed 側はこの file が無くても壊れない(未マッチは対話確認 or
  fail-closed 中断に倒れる)。
- **`backup-paths.yaml`(category `git`)に載せ**、暗号化バックアップ(#60)の対象にする。

## agent の起動 root(#491)

managed な `~/.zshrc` が `claude` / `codex` / `opencode` の起動を許す root(既定は `~/src` と `~/dotfiles`)を、machine
ごとに変える local 値は **`~/.config/dotfiles/agent-launch-roots.local`**(chezmoi 管理外・非コミット)に置く。会社機で
project の置き場が違うときの seam で、その path を public repo に入れない。

- 行形式: 1 行に root を 1 つ。絶対 path か `~/` で始まる path(`~` だけなら HOME)。`#` 行と空行は飛ばし、それ以外の
  行(相対 path、`~user` など)は root にしない。
- file があると既定を**置き換える**(追記ではない)。既定の root も使うなら、その行も書く。
- 使える root が 1 つも無い file(空の file、通常の file でない、読めない)では、guard はどこでも起動を断る
  (fail-closed)。途中の directory を検索できず、file の有無を確かめられないときも同じ。途中の symlink が directory
  に届かないとき(壊れている、検索できない directory を指す)も、確かめられない扱いにする。file が無いと確かめられた
  ときだけ、既定の root を使う。
- **`backup-paths.yaml`(category `ai-tools`)に載せ**、暗号化バックアップ(#60)の対象にする。
- 振る舞いと限界は [shell](shell.md) の「agent の起動場所」。

## Claude Code の telemetry の送り先(#523)

managed な `~/.claude/settings.json` が telemetry を送る先(OTLP/HTTP の base endpoint)は、managed file に焼かず
**`~/.config/dotfiles/claude-telemetry.local`**(chezmoi 管理外・非コミット)に置く。今は手元の otel backend だが、
将来は自分の server へ移すので、送り先を public repo に入れない。

- 行形式: 1 行に endpoint を 1 つ。`#` 行と空行は飛ばす。形と制限は [claude-settings](claude-settings.md) の
  「telemetry」。
- ほかの local file と違い、**apply のときに template が中身を読み**、live の `settings.json` に書く(Claude Code は
  user 級の local の settings を読まないため。上の「Claude Code settings」)。doctor は存在だけを見る。
- 共通原則どおり managed 側はこの file が無くても壊れない(`env` を出さず、何も送らない)。形の正しくない file では
  apply が止まる。
- **`backup-paths.yaml`(category `ai-tools`)に載せ**、暗号化バックアップ(#60)の対象にする。

## Claude Code の local の allow(#538)

managed な `~/.claude/settings.json` の `permissions.allow` に足す rule は、managed file に焼かず
**`~/.config/dotfiles/claude-permissions-allow.local`**(chezmoi 管理外・非コミット)に置く。公開の repo に書きたくない
host への `WebFetch` を、この machine の全 project で確認なしにするため。

- 行形式: 1 行に `WebFetch(domain:<host>)` を 1 つ。`#` 行と空行は飛ばす。形と制限と、形を絞る理由は
  [claude-settings](claude-settings.md) の「local の allow」。
- telemetry の送り先と同じく、**apply のときに template が中身を読み**、live の `settings.json` に書く。doctor は存在と
  rule の行の数だけを見る。
- 共通原則どおり managed 側はこの file が無くても壊れない(allow は managed の rule だけ)。形の正しくない file では
  apply が止まる。
- **`backup-paths.yaml`(category `ai-tools`)に載せ**、暗号化バックアップ(#60)の対象にする。

## agent-tools の local の指示の断片(#545)

公開の repo に置けない手元だけの指示(使い方の決まりなど)は、agent-tools の口(agent-tools#689)を使い、
**`~/.config/agent-tools/instructions.local.md`**(chezmoi 管理外・非コミット)に人が書く。agent-tools の sync が、
Claude Code と Codex の instruction の末尾にその節を足す。

- 置き場所・形の検査・配り方は agent-tools の契約で、正本は agent-tools の `docs/instruction-artifact-kind.md` の
  「local の断片」。dotfiles は中身を読まず、template にも doctor にも足さない(状態は agent-tools の doctor が出す)。
- 中身は agent も書かない(agent が自分への指示を自分で足せないようにするため。agent-tools の規約)。
- **`backup-paths.yaml`(category `ai-tools`)に載せ**、暗号化バックアップ(#60)の対象にする。一覧は home の下の固定の
  path なので、`XDG_CONFIG_HOME` を `~/.config` 以外にした machine では対象から外れる。

## agent-tools の local の設定 file(#544)

agent-tools は、公開の repo に置けない手元の設定を、断片と同じ `~/.config/agent-tools/` の下の file から読む。どれも
人が手で書く唯一の写しで、chezmoi の管理にも commit にもしない。

| file | 用途 | 正本(agent-tools) |
| --- | --- | --- |
| `public-safety-patterns.local` | 公開の前の public-safety の gate が使う、手元だけの検出の pattern | `docs/git-hook-gates.md` |
| `checks.local.json` | 品質ループの hook が走らせる check の宣言(repo の実 path ごと) | `docs/quality-loop-hooks.md` |
| `maintenance-sweep.json` | maintenance sweep の規模と、始める・止める閾値 | skill `personal-maintenance-sweep` の `BUDGET.md` |
| `repo-baseline.json` | repo の設定の検査から外す repo の一覧 | `docs/repo-baseline.md` |
| `ci-runner.json` | この Mac で CI を走らせてよい repo の一覧(人が認めた記録を兼ねる) | `docs/ci-runner.md` |

- 形と読み方は agent-tools の契約。dotfiles は中身を読まない(`checks.local.json` の存在だけは doctor が見る。上の
  共通原則)。
- **`backup-paths.yaml`(category `ai-tools`)に載せ**、暗号化バックアップ(#60)の対象にする。無い file は backup が
  飛ばす。`XDG_CONFIG_HOME` の限界は、上の断片と同じ。
- 同じ dir の `usage-reader.json` は dotfiles が managed で配る file なので、backup には載せない(下の「agent-tools の
  残量の読み取り口」)。

## agent-tools の checkout path(#73)

`dotfiles` の `doctor` は agent-tools の presence を既定 path `~/src/agent/agent-tools`
(directory convention)で探す。実体が directory convention 以外の場所に checkout されて
いるときは `AGENT_TOOLS` env で override する(override 機構は #71)。具体 path は managed
file に焼かず、非追跡の `~/.zshrc.local` に置く(zsh は末尾 source = local-wins。local path を
tracked file に入れない public-safety 規約に従う):

```sh
export AGENT_TOOLS="$HOME/path/to/agent-tools"
```

- doctor は status 読み取り時に `status.sh --root "$AGENT_TOOLS"` と root を pin する。
  #73 当時の status.sh は既定で **cwd** を検査し、pin しないと doctor を起動した cwd を誤検査して
  空の repo を偽報告した。agent-tools#305 以降の既定は script の属する repo(cwd 非依存)だが、
  検査対象を明示するため pin は続ける。
- 監視層自体を動かすかどうかの opt-in は `enableAgentToolsStatus`(profile capability、tracked)
  で、AGENT_TOOLS(checkout path の解決)とは別レイヤ。capability が off なら presence までで
  status は読まない。
- 共通原則どおり managed 側は AGENT_TOOLS 未設定でも壊れない(既定 path に fallback する。不在は
  `enableAgentToolsStatus=true` の profile だけ report-only の warn、それ以外の profile では想定どおりの状態として
  中立表示。#258)。

## Git global ignore: managed-only(local 無し、#248)

managed な `~/.config/git/ignore`(`git-ignore` module。AI agent の local-only file `.agent-packets/`、
`.agent-session-progress/` と `**/.claude/settings.local.json` を全 repo から除外)には **local override file が無い**。git は global
excludes を **1 file しか読まない**(`core.excludesFile`、未設定なら XDG 既定の `~/.config/git/ignore`)ので、
zsh の末尾 source や SSH の末尾 Include に当たる合成の仕組みが git 側に存在しないため。

- host 固有の除外 pattern は **各 repo の `.git/info/exclude`** に置く(git / chezmoi 管理外)。
- managed 側は `core.excludesFile` を pin しない(明示値は host 自身の設定を黙って上書きする)。host が
  `core.excludesFile` を持つ環境では managed file が読まれないだけで壊れず、doctor がその状態を warn
  する。
- 共通原則どおり doctor / preflight は file の**存在と pattern 行**しか見ない(値を持つ file ではない)。
  詳細は [git-ignore](git-ignore.md)。

## herdr config: managed-only(local 無し、#261)

managed な `~/.config/herdr/config.toml`(`herdr-config` module)にも **local override file が無い**。herdr は
config を **1 file しか読まず**(`HERDR_CONFIG_PATH` > `$XDG_CONFIG_HOME/herdr/config.toml` >
`~/.config/herdr/config.toml`)、include や合成の仕組みを持たないため。

- host 固有の設定は managed file に入れるか、持たない。`HERDR_CONFIG_PATH` で別 file を読ませると managed
  file は丸ごと読まれなくなる(doctor が warn する)。
- doctor / preflight は file の**存在**と `herdr config check` の結果しか見ない(中身は表示しない)。
  詳細は [herdr-config](herdr-config.md)。

## agent-tools の残量の読み取り口: managed-only(local 無し、#301)

managed な `~/.config/agent-tools/usage-reader.json`(`agent-tools-usage-reader` module)にも **local override
file が無い**。agent-tools の wrapper `personal-usage-reader` は `${XDG_CONFIG_HOME:-$HOME/.config}/agent-tools/`
の **1 file しか読まず**(`XDG_CONFIG_HOME` は絶対 path のときだけ)、知らない key も受け付けないため。

- machine ごとの差は template の `{{ .chezmoi.homeDir }}` で吸収する。読み取り口そのものを変えたいときは
  managed file(template)を直す。
- doctor は file の有無と、opt-in の下で wrapper の `--check` が契約どおりと判定するか(#303)だけを見て、読み取り口は
  実行しない(値も表示しない)。
  preflight は存在だけを見る。詳細は [agent-tools-usage-reader](agent-tools-usage-reader.md)。

## Git の credential helper: managed(capability、local 無し、#492)

`~/.gitconfig` には machine ごとの local file を include する口を作らない。GitHub の HTTPS の credential helper を gh に
する設定は、capability(`enableGhCredentialHelper`)で gate した managed な file に置く([git-identity](git-identity.md)
の「GitHub の HTTPS の credential helper」)。credential helper は token の出どころを決める設定なので、SSH と同じく
managed の設定が勝つ側に置く。context に固有の git の設定は、その context の local file
(`~/.config/git/<context>.gitconfig`)か、repo の `.git/config` に置く。

## 決定記録

- 2026-06-13: 本規約を確定(中間レビュー 2026-06-12 の提案に基づく)。zsh = 末尾 source で
  local-wins、SSH = 末尾 Include で managed-wins。
- 2026-11-01: agent の起動 root の local file は、既定の root を置き換える形にする(#491)。既定に足す形にすると、
  会社機で `~/src` を root から外せないため。
- 2026-10-31: `~/.gitconfig` に local の include の口を作らず、GitHub の credential helper は capability で
  gate した managed な file に置く(#492。local の include の案は採らない)。
