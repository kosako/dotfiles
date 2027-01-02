# scripts

この directory の script は、dotfiles を host に適用する前後の policy 検証と、catalog に
宣言された運用アクション(手動起動のみ)を担当する。検証系(validate / preflight / doctor /
test-*)は read-only で、host を変更しない。host に書き込むのは明示的に起動した
`install-packages.sh --apply`(catalog 宣言の package install。dry-run 既定)と
`private-backup.sh`(`backup` は確認後に `--out` のアーカイブと state marker を書く。
`restore` は dry-run 既定で `--apply` のときだけ復元する)と `streamdeck-heal-build.sh`(引数なしでは
`~/.local/libexec/dotfiles` に Stream Deck の再認識の道具と元のコードの記録を置く。`--check` は置く前に終わる。#653)だけで、いずれも
`chezmoi apply` には結合しない(private-backup-auto module の launchd の job も `private-backup.sh backup` を起動する。#671)。macOS defaults、secret fetch、
Git remote mutation は行わない。

`test-*.sh` の節は、1 つの test につき 3 行までにする。書くのは、何を守る test か、要る tool と環境変数、part の分け方だけ。
case の中身、そうする理由、test では分からないことは、その test の comment に書く。ここへは書き写さない(#736)。
awk・sed・tar・pgrep・shasum のような OS の基本の tool は、要る tool に挙げない。

## 終了コード方針

```text
report-only warning: exit 0
policy violation: exit 1
script/runtime failure: exit 1
CLI usage error: exit 2
```

`[warn]` は現状報告または注意喚起であり、それだけでは失敗扱いにしない(`doctor` と `preflight` の行の意味は、次の節)。
unknown profile / module / capability や capability enum の不正値は policy violation として fail closed する。
`doctor.sh` / `preflight.sh` は冒頭の policy validation が失敗した場合のみ exit 1 で、それ以外は warning があっても常に exit 0(report-only)。`doctor.sh` の未知 option(`--actions-only` 以外の `-` 始まり)と 2 つ目の profile(`--actions-only` の位置によらない)、`preflight.sh` の `-` 始まりの引数・2 つ目の引数だけは usage error として exit 2 で report を走らせない(#227 / #309。validate-policy の `-h` / `--all` などに素通しすると、その文字列を profile 名にした report が誤った clean で終わるため)。

## doctor と preflight の行の意味

新しい行と、変える行は、次の意味で出す(#755)。

| 行 | 意味 |
| --- | --- |
| `[ok]` | この Mac の対象を今の実行で見て、期待どおりだった |
| `[warn]` | 期待と違った。または、見るはずのものを確かめられなかった |
| `[info]` | 判定していない。対象外、opt-in していない、宣言の値、参考の値 |

- 読めない、期限内に答えない、答えの形が分からないときは `[ok]` にしない。`[warn]` にして、確かめられなかったと書く。
- command の答えは、成功したときだけ使う。失敗したときは、途中まで出た文字を答えとせず、「未設定」や「0 件」とも読まない。「無い」を表す終了コードが決まっている command(`git config --get` と `grep` の 1)だけは、それを「無い」とし、そのとき出た文字は使わない。ただし `git config --get` は、読めない file でも 1 で終わるので、先に全部読めることを確かめる(#767)。
- 成功しても、答えの形をしていなければ使わない。版は `version_shaped`、件数は数字かで見る。git だけは、版を答えたら、ほかの問い合わせの終了コードと出力を信じる。
- 「分からない」になりうる値を読む行は、どれも「分からない」ときの出し方を持つ。`[ok]` は、問題が無いと分かったときだけ出す。認証情報がありうる file を見せる・置き換える・消す手順は、貼って動く command にせず、先に中身を見るよう文章で書く(#767)。
- 「無い」と書く行には、どこを見たかを書く。権限が無くて見えないことと、無いことを区別する。`lib-policy.sh` の `absence_confirmed`(path そのもの)か `path_state`(link の先まで。通常の file、directory、別の種類、無い、分からない、の 5 つ)で判定する。
- capability の値のように宣言だけを見た行は、宣言を見たと書く。実物が宣言どおりだとは書かない。
- この決まりより前からある行には、合わないものが残っている。その節を変えるときに直す。

### 新しい判定の書き方

`doctor` に判定を足すときは、値を集める部分と、値から状態を決める部分を分ける(#565)。

- 状態を決める部分は、集めた値を引数で受け、状態を stdout に返す関数にする。`lib-policy.sh` に置く。
  例は `cli_checked_version_state`、`codex_requirements_state`、`lima_dns_forward_state`。
- 状態ごとの case は、固定の入力でこの関数だけを呼ぶ test に書く(`test-doctor-states.sh`)。`doctor` 全体を
  起動しないので、数秒で終わる。
- `test-doctor.sh` には、集めた値が関数に届き、行が出ることを見る配線の case を、節ごとに 1 つ以上置く。
- file の有無だけを見る行は、関数に分けなくてよい。
- 前からある判定は、その節を変えるときに移す。まとめて移すことはしない。

## 実行環境の契約(bash 3.2)

`scripts/*.sh` は macOS 標準の `/bin/bash`(3.2)でも動くことを契約にする(#333 F06)。新しい machine では Homebrew の
bash が入る前に preflight が走り、最小の PATH で起動された agent も `#!/usr/bin/env bash` を `/bin/bash` に解決するため。

- bash 4 以降の機能(連想配列、`mapfile` / `readarray`、`${v,,}` / `${v^^}`、`declare -n`、`|&`、`&>>`、`;;&`、負の配列添字、
  `wait -n`、`$EPOCHSECONDS` など)を使わない。
- 3.2 の挙動に合わせる: `set -u` の下で空の配列を `"${a[@]}"` と展開すると unbound variable で落ちる、`read -t` は timeout
  でも 1 を返す、`${v//pat/rep}` の置換の文字列は backslash と引用符を残す、`$!` が未設定だと `set -u` の下ではどう書いても
  error になる。
- macOS の userland(BSD の `mktemp` / `sed` / `stat` / `date`)で動かす。GNU だけの option を使わない。BSD の `mktemp` は
  template が無いと `TMPDIR` を見ないので、template を付ける(#372)。
- `test-*.sh` は、後始末を `trap … EXIT` でなく `on_suite_exit` に渡し、最後の行を `exit` でなく `suite_end` にする
  (`test-lib.sh`)。EXIT trap のある script が `set -u` で止まると、3.2 は exit 0 で終わる。途中で止まった test を、成功に
  数えないため(#791)。`test-shell-syntax.sh` が、どの test も、最初に `test-lib.sh` を読み、`suite_end` で終わることを見る。
- 1 行目は `#!/usr/bin/env bash` にする。source して使うだけの library(`lib-policy.sh`・`test-lib.sh`)も同じ。
  agent-tools の品質ループの hook は、編集した `.sh` を shebang だけで見分け、bash なら `/bin/bash -O extglob -n`、それ以外は
  `/bin/sh -n` で読む(agent-tools#821)。sh は process substitution を読めないので、shebang の無い script は編集のたびに
  構文エラーと誤って知らされる(#663)。`test-shell-syntax.sh` が `scripts/*.sh` の 1 行目を確かめる。

CI の `bash32` job(macOS の runner)が、`/bin/bash` を PATH の先頭に置いて validate job の test と render job の test
(render group。macOS 用の chezmoi と codex を固定して入れる。#382)を回す。手元で同じことを
するには `docs/github-workflow.md` の「最低限の validation」に従う。CI の各 job は suite を `ci-run-suites.sh` で並べて回す(#694)。

## validate-policy.sh

`.chezmoidata/profiles.yaml`、`.chezmoidata/modules.yaml`、`.chezmoidata/capabilities.schema.yaml` の整合性を検証する。

```sh
./scripts/validate-policy.sh personal
./scripts/validate-policy.sh --all
./scripts/validate-policy.sh --list-profiles
```

検証内容:

- profile・module・capability の名前(`.chezmoidata` の各 map の key)が、制御文字を含まない空でない文字列であること
  (名前は 1 行に 1 つで列挙するので、改行を含む key は 2 つの名前として検証されてしまう。読み取りの失敗も fail、#428。
  空の key は空行として読み飛ばされ、空の名前の module は `paths:` と `requires:` の検査を受けないまま `.chezmoiignore` で
  有効になっていた。#438)。
  `--list-profiles` も profile の名前を検査してから一覧を出す。
- profile が存在すること。
- `environmentKind` が許可された値であること。
- profile の `modules:` が module 名の list であること(省略・null は module なし。文字列・bool・数値・map・
  文字列でない要素・制御文字(改行など)を含む要素・空の要素は fail。型の読み取りと列挙の失敗も fail、
  #412・#422・#438)。profile が参照する module が定義済みであること。
- profile の `capabilities:` が、capability 名(制御文字を含まない空でない文字列)を key に持つ map で、文字列の値も制御文字を
  含まないこと(値は command substitution で読むので末尾の改行が落ち、`"enforce\n"` が `enforce` として通っていた。#428)。
- すべての module が `environmentKinds:` に、許可された種類(`personal` / `work` / `client` / `sandbox` / `agent`)を 1 つ以上、
  list で書いていること。profile が列挙する module が、その profile の `environmentKind` を許していること(#837)。
- module・capability・profile・package の entry に、決めた以外の key と、同じ key の重複が無いこと。entry や key の alias と merge key も fail
  (理由と、key を足すときの手順は [policy-model](../docs/policy-model.md) の「データ読み取り」。#837)。
- profile が参照する capability が定義済みであること。
- すべての定義済み capability が profile に存在すること。
- boolean capability が `true` または `false` であること。
- enum capability が schema の `values` に含まれること。
- capability の `type` が boolean / enum のどちらかであること(それ以外は値の検査を飛ばさず fail)。
- environmentKind cross-check: kind が禁止する boolean capability が `true`(#43)、または
  enum capability が禁止値(work / client / agent の `npmHardeningMode=off`、#45)だと
  hard fail すること。boolean の行は、実行時の拒否(install-packages / private-backup)と共有する
  `lib-policy.sh` の `profile_environment_kind_violations` で判定する(#357)。
- module の `paths:` が path の list であること(`modules:` と同じ型の検査、#412。空の path は `.chezmoiignore` に
  `!` だけの行を出し、chezmoi が止まる。#438)。各 path が home 相対の
  リテラル path であること(先頭 `/`・`..` を含む path・glob / pattern 文字・空白・
  先頭 `~` / `./`・末尾 `/` は fail。`.chezmoiignore` allowlist の `!<path>` 行になるため、#207)。
  同一 path を複数 module が宣言していないこと。
- module の `requires:` は map であること。省略・null・空の map は条件なしとし、それ以外の型は fail。
  各 capability が定義済みで、値が schema の型に適合すること。条件の列挙に失敗した場合も fail。
  key と文字列の値は制御文字を含まないこと(条件は 1 行に 1 つで列挙するので、改行を含む値は 2 つの条件として
  検証され、値そのものを比べる `.chezmoiignore` とずれる。#428)。key は空でなく空白を含まず、文字列の値は前後に
  空白を持たないこと(各行は最初の空白で key と値に分かれ、前後の空白は読み取りで落ちるので、
  `"npmHardeningMode enforce": ""`・`"": "npmHardeningMode enforce"`・`"enforce "` が `npmHardeningMode=enforce` として、
  `"": ""` が条件なしとして通り、`.chezmoiignore` では有効にならない。値の途中の空白はそのまま読める。#430。空の key は
  名前の検査(#438)が先に fail にする)。
- `requires:` に条件があるのに `paths:` がない module は fail(条件が何も駆動しないため)。
- package catalog(`.chezmoidata/packages.yaml`)の name/source が有効であること。
- backup path catalog(`.chezmoidata/backup-paths.yaml`)の path が home 相対・glob なし・
  重複なしであること。entry の構造(map・非空 string の `path`・`type` / `category` は `|` と制御文字を
  含まない string)は共有 parser `backup_paths_in` が file 全体を先に検査し、不正なら
  `backup-paths entry invalid` で fail する(#246。local 補足の backup 時読み取りも同じ検査)。
- capability registry(#151): 全 capability が `implemented: true|false` を持ち、
  `implemented: false` は doctor.sh が言及していること(source-text の静的 proxy)。
  `values:` は省略・null か、制御文字を含まない空でない文字列の list であること(map は値を、改行を含む値は 2 つの値を
  許可値として列挙していた。#428。空の値は profile にも `requires:` にも書けない。#438)。

policy の読み取り(#695): 以前は entry ごとに yq の process を 1 つ起動していた。validate-policy の 1 回で約 370 個、doctor の
1 回で約 540 個になり、macOS では 1 つに 10〜15 ms かかる。今は `lib-policy.sh` の batch の式が、modules・capabilities・
1 つの profile をそれぞれ 1 つの process で読む。loader はその出力を shell の変数(memo)に持ち、一時 file は作らない。
reader(`module_paths`・`module_requires`・`capability_type`・`capability_allowed_values`・`capability_implemented`・
`profile_modules`・`profile_capabilities`・`capability_value`)と、validate-policy の型の検査に使う `*_shape` と `*_is_bool` の
helper は、memo にある entry には yq と同じ byte を返す。memo に無い entry は、今までと同じ式の yq で 1 つずつ読む。

memo に入るのは、呼び出し側の型の検査をすべて通り、値を 1 行で表せる entry(fast)だけ。alias・merge key・独自の tag・
制御文字などを含む entry、`!!str` の tag を付けた sequence や map の値(yq の tag は文字列だが、表示はそのままで `tostring`
は空になる)、ほかの key にも当たる requires の key を持つ module(yq は変数で引く key の `*` と `?` を glob として読む)、
document の root に merge key のある file の entry(yq は root から読むたびに stderr に warning を出す)は slow で、今までどおり
1 つずつ読む。失敗する entry の経路と診断、yq の warning は変わらない。出力が全体として読めないとき(yq の失敗、`END` の欠けと
後の行、名前の順のずれ、知らない行、欄の数が違う行など)は memo を持たない。memo は、読んだ file と profile にだけ答える。boolean の型の検査は、通る判定だけを memo から返し、通らない判定は yq で読み直す(`yq -e` が stderr に出す行を
変えないため)。実行時の gate(`profile_capability_bool` など)は memo を読まない。doctor と preflight は、policy の gate を
通った直後に `policy_memo_preload` で modules と対象の profile を読み込む。commit された data での yq の起動の数には、
`test-policy.sh`・`test-preflight.sh`・`test-doctor.sh` が上限を持つ。

batch の式には yq 4.54.1 以降が要る(式の `if` / `elif` / `else` / `end` がこの版で入った)。それより古い v4 では batch が
すべて失敗して memo は空のままになり、すべての entry を今までどおり 1 つずつ読む。結果は同じで、速くならないだけ。CI は
4.54.1 に pin している。memo と yq の数を確かめる test の case は、古い yq では CI で fail し、手元では版を書いた `[info]` の
行を出して skip する(test-lib.sh の `yq_batch_ready`)。

## preflight.sh

導入前の危険検知を行う。副作用は持たない。既存 file や command 不足の warning は report-only で、exit 0 のままにする。
設定の値と file の中身は表示しない。確認する内容は出力順に次のとおり。

- system: arch、macOS version、Xcode Command Line Tools。
- apply が置き換える file: 有効な module が宣言した path を、`.chezmoidata/modules.yaml` から順に見る(#768)。既にあり、この repo の
  managed-by の見出しが先頭の 5 行に無い file と、symlink を 1 件ずつ warn にし、`.local` への移し先などの案内を添える。git hook の
  file は、名前を並べた 1 行にまとめる。見出しを置けない file(strict な JSON など 6 つ)は、中身によらず、この repo が置いたものかを
  見分けられないと書く。有効でない
  module の path にある file は、触らないものとして 1 行に並べる。まだ無い file は出さない(`chezmoi diff` で見る)。有無が分からない path、
  使うかどうかを読めない module、path の一覧を読めないときは warn にし、ok は出さない。`~/.npmrc` は、diff が認証情報の行を見せるので、diff でなく file を自分で開くよう書く(#767)。
- `~/.config` の権限: 0700 でなければ、apply が変えることを warn にする。
- 既存の Git config: `~/.config/git/config` と context 別の identity file の有無、global の identity の設定の有無、`core.excludesFile` が
  managed な global gitignore を読ませない状態か([git-ignore](../docs/git-ignore.md))。
- git hook gates: `enableGitHookGates=true` の profile で、apply が commit gate を武装するか、武装した後に今の user が動かせるか、
  `core.hooksPath` が別の場所を指していないか([git-hook-gates](../docs/git-hook-gates.md))。
- 必要 command: catalog に宣言された tool と、catalog 外の前提(git / brew / node / npm / corepack)だけ(#259)。corepack の扱いは
  [supply-chain-corepack](../docs/supply-chain-corepack.md)。
- Homebrew、dotfiles root の存在と書き込み可否、標準 project root。

```sh
./scripts/preflight.sh personal
```

policy validation が失敗した場合は exit 1。

## doctor.sh

導入後または現状環境の健康診断を行う。section は出力順に次のとおり(最後に next actions の一覧。下記)。
section の説明には、何を見るかを 1〜2 行で書く。細かい条件と理由は機能の docs に置く。前からある長い説明は、その section を
変えるときに短くする(#755)。

report の行は端末に安全な形で出す(#335)。`lib-policy.sh` の report の helper(`ok` / `info` / `section` / `item` / `warn` /
`fail`)と next actions の一覧が、行全体を共通の `display_safe` に通すので、どこで組み立てた行でも、他の tool や repo の
出力・他人が付けた名前・この checkout の path に含まれる terminal の escape 列や bidi の制御で、表示を崩したり偽装したり
できない。`display_safe` は正しい UTF-8 の文字をそのまま残し、制御文字(C0・DEL・C1)、bidi の override / isolate
(U+202A〜U+202E・U+2066〜U+2069)、UTF-8 として不正な byte を `?` にする(byte 単位で locale に依らない。printable ASCII
だけの行はそのまま通り、ほかの行も printable ASCII の並びはまとめて写す。#695)。外部由来の値を読む箇所(agent-tools の `status.sh`・usage reader の理由・herdr の状態・git /
chezmoi / corepack / npm の版・npm の設定値・`go env`、repo の dir と git remote、OpenCode の plugin と
Codex の rules の file 名、backup の marker の欄、Codex の project の key、catalog drift が manager から読む名前と
`npm root -g`)でも明示的に通し、目印にしている(冪等なので二重でも結果は同じ)。文字列の中身(指示文など)は text の
まま出る(読む側は data として扱う)。外部の command の stderr はこの helper を通らないので、doctor が直接呼ぶ command
では捨てる。他の tool の出力を awk / cut / grep で切り出すときも C locale で走らせ、stderr を捨てる(UTF-8 locale では
不正な byte を入力ごと引用した診断を出すため)。next actions の手順に出す path は `shell_quote_safe`(C locale の `printf %q`)で引用する。ASCII だけの引用に
なり、貼り付ければ元の path に戻る(UTF-8 locale の bash 3.2 の `%q` は一部の byte を生のまま残すため)。期限付きの probe
(`bounded_probe`)の終了状態の行は呼び出しごとの nonce を持ち、probe した command が自分で出した行が終了状態として
読まれることはない。

launchd の job を見る 3 つの節(private-backup auto、CI runner autostart、Stream Deck heal)は、`launchctl print` の答えを
`lib-policy.sh` の `launchd_job_answer` で同じように読む(#765)。job を始めも止めもしない。

- exit 113(知らない service)は、読み込まれていないという item。次の login で launchd が読むが、`launchctl disable` した job は
  読まれない。無効かどうかは調べず、文で添える。
- 読み込まれていれば、状態と、最後の run の終わり方(終了コード、signal、まだ終わっていない)を読む。signal で終わった run には
  終了コードの行が無い。どちらの行も無ければ、終わり方は未確認の warn にする。
- 答えない、ほかの失敗、状態の行が無いときは、未確認の warn。`launchctl` が無ければ item。
- 読み込まれている定義を、置いた plist と比べる(program と引数、`PATH`、間隔、時刻)。launchd は読み込んだときの定義で動き
  続けるので、plist を変えて apply しただけでは効かない。違えば、違う項目の名前と、bootout と bootstrap の action を出す。
  どちらかに読み切れない形があれば(別の job のもの、型の違う値、改行やタブを含む値、2 つ以上の時刻、同じ名前の key や行の重複、知らない名前か形の行、途中で切れた答え)、同じとも違うとも
  言わず、未確認の warn にする。`RunAtLoad`、`KeepAlive`、時間の上限は比べない(`launchctl` の出す形が plist と違うため)。
  wrapper の中身を変えたこともここでは分からない。
- 状態と終わり方の意味は job で違うので、ok と warn の分け方はそれぞれの節が決める。動き続ける CI runner は、動いていなければ
  warn。ときどき動く残りの 2 つは、最後の run が失敗か signal なら warn。
  自動の backup だけは、wrapper が失敗を記録して返す終了コード 1 を、記録に失敗があるときに限って item にする。
- 2 つの file のどちらかが無いか、wrapper が実行できないときは、`chezmoi apply` の action を出し、job は問い合わせない。
- module の無い profile に plist が残っていれば、bootout と `rm -i` の action を出す。managed-path orphans の節は、
  `Library/LaunchAgents/` の下の file を item にとどめる(bootout より前に削除を案内しないため。PR #731)。

section ごとの内容は次のとおり。

- doctor profile / policy / modules / capabilities: 対象 profile を表示し、policy validation を実行する(失敗時は exit 1)。続けて environmentKind、profile の module、capability の値を列挙する。
- chezmoi: chezmoi の version と、この `doctor` を動かしている checkout の場所(item)。apply の元は、下の「managed drift」で見る。
  - 先に、渡された profile が、この Mac の chezmoi の設定にある profile と同じかを見る(#764)。違うか、読めなければ、その理由と手順を出し、この section で report を終える。後の section はどれも、home の file を渡された profile で判定するので、この Mac が使っている file を残り物と呼んでしまう。設定に profile が無いときだけ、比べずに続ける。
- Git: `user.useConfigOnly` / `transfer.credentialsInUrl` に加えて、次の 3 つを見る。
  git の設定を全部は読めないとき(`lib-policy.sh` の `git_config_state`)は、action を 1 つ出し、設定に依る項目を、この節でも git hook gates の節でも未確認とする(#767)。構文の誤りや、読めない system の設定・include 先があると、git はどの問い合わせにも失敗する。`~/.gitconfig` か `~/.config/git/config` の権限が無いときは、git は何も言わずに読み飛ばして成功するので、doctor がその file を名指しする。`GIT_CONFIG_GLOBAL`・`XDG_CONFIG_HOME`・`GIT_CONFIG_SYSTEM` が相対 path のときも、読む file が git を動かす場所で変わるので、未確認にする。動かない git(Command Line Tools の無い macOS など)は、その旨の warn だけを出す。
  設定の file の場所に pipe などがあると、git はどの問い合わせでもそこで待ち続ける。`~/.gitconfig`・`~/.config/git/config`・`GIT_CONFIG_GLOBAL` の file が pipe・socket・device なら、git に聞かずにその file を名指しする(`/dev/null` は「file が無い」の指定なので除く)。system の設定と include 先は前もって分からないので、git への問い合わせを 10 秒で終わらせ、答えが無かったと出す(#787)。期限は `/usr/bin/perl` で付ける。無ければ git にも npm にも聞かず、未確認にする。
  どの問い合わせも `/` から行い、`GIT_DIR` や `GIT_CONFIG` を外す。identity file などの 1 つの file と、remote を見る repo への問い合わせでは、global と system の設定と、`GIT_` で始まる変数もすべて外す。答えは `--null` で受け取り、値の中や末尾の改行を保つ。このため、doctor を起動した場所や git hook の環境変数で、結果は変わらない(#787)。
  - Git signing: `enableGitSigning` の SSH 署名 mechanism が managed か、capability true で module inactive の dangling か。managed のときは、配備した `~/.config/git/signing.gitconfig` の `gpg.ssh.program`(書かれたままの値で読む。`~` で始まる値は、git 2.51 より前の git が展開せずに走らせるので、確かめずに warn)が実行できる file かも見る(#621。1Password の app は software catalog が入れないため。signer は実行しない)。実行できる file なら path を出して ok、無ければ署名を求める commit / tag が失敗する旨の warn、実行の bit が無い file や dir も warn、入れない dir の下は不在とせず未確認の warn。key が無いか絶対 path でなければ未確認の warn、file が無ければ `chezmoi apply` の action。context の local file や repo の設定が別の signer を指していても辿らない。
  - GitHub の HTTPS の credential helper(#492): `enableGhCredentialHelper` が true で `gh-credential-helper` module が active なら、managed な `~/.config/git/gh-credential.gitconfig` が在り、git と同じく system と global の entry(`--includes` 付き。macOS の Command Line Tools の gitconfig も含め、repo の設定は読まない)を設定の順に辿って helper の list を作り(空の値で空にする)、最初に聞かれる helper がその file の helper か、その gh が今も実行できるか(値は出さない。消えていれば `chezmoi apply` の action。path・user・wildcard を含む github.com の section が helper を持てば、確かめられないとして warn。後ろの reset で無効になる section は数えない。値の無い `helper` は、照合できない section にあっても git が error で止まるので warn。protocol を明示した URL は https だけを数え、protocol を省いた `github.com` は https と同じに、host を省いた `https://` は一般の section と同じに数える。host を省いて path だけを持つ URL は確かめられない側に入れ、443 以外の port の URL は数えない。repo の外から見た machine 全体の設定の近似で、context の local file(includeIf gitdir)は辿らないことを item の 1 行で示す)。file が無いときは、doctor の PATH に gh があれば action(`chezmoi apply`)、無いか引用の要る path なら warn(system の helper のまま)。capability true で module inactive なら dangling の warn。false のときに file が残っていれば action(module が active なら `chezmoi apply`、別の profile の残りなら手で消す)。managed な `~/.gitconfig` は無条件で include するので、git がそれを読むところでは、書かれた helper が効く(読んでいるかは見ない)。directory や行き先の無い link なら、見て消す action を出す。helper が効くかは未確認とする。
  - global gitignore: `git-ignore` module が active な profile で、managed `~/.config/git/ignore` の有無、git が実際に読む excludes の path との一致、必須の 3 つの pattern 行(`.agent-packets/`、`.agent-session-progress/`、`**/.claude/settings.local.json`)を見る。
    `core.excludesFile` は、`~/.gitconfig`・`~/.config/git/config`・system の設定から、git と同じく repo の外で解決した値を使う。`git config --global` は `~/.gitconfig` があると 2 つ目を読まないため、使わない(#767)。
    明示的に空なら「global excludes を読まない」、値を読めなければ未確認で、どちらも ok にしない。別の file を指すときも、値は出さない。未設定なら XDG の既定の path と比べる(末尾の `/` は落とし、`-ef` でも同じ file と判定する。#309)。相対 path の値は、repo ごとに別の file を指すので、managed な file とは見なさない(`core.hooksPath` も同じ)。
    pattern は行の完全一致で見る。`git check-ignore` は repository を要し、doctor は何も作らないため(#248)。
- git hook gates(report-only): `enableGitHookGates` が true で module が active なら、modules.yaml が宣言する shim(`~/.config/git-hook-gates/hooks/` の 23 本。#361)がすべて実行可能に置かれているか(欠けた stage は 1 つの action にまとめ、そろっていれば 1 行の ok)、global `core.hooksPath` が managed shim directory を指すか(別の値なら値は出さずに warn)、agent-tools deploy 4 本(dispatcher + gate 3 本)が揃っているかを report する。揃っているかは武装の template と同じ条件(通常の file で持ち主の実行 bit を持つ。`lib-policy.sh` の `git_hook_gate_script_armable`)で見る。揃っていても今の user が読めて実行できない script があれば(interpreter が本体を読むので `-r` も要る)、配線済みなら commit が止まる warn、配線前なら apply が武装して commit が止まる warn にする(#719)。このときは、持ち主と mode を直す action(`ls -l` と `ls -lL`)を、next actions の中で、ほかの action が案内する `chezmoi apply` より前に出す。stat が mode を読めないときは、武装するかを確かめられないと出し、DISARMS や「武装しない」とは出さない。そのときも、今の user が動かせない script があれば、直す action を同じ場所に出す。逆に、持ち主の実行 bit が無くても 4 本とも今の user が読めて実行できるなら、commit が止まるとは出さない。配線済みなら次の apply で武装が外れる warn、配線前なら apply が武装しない warn にする。4 本が武装の条件を満たさないときは、どの場合も、agent-tools を配備し直す action も同じ場所に出す(#763)。置かれた shim は、中身が `#!/bin/sh`・comment・dispatcher を exec する行 1 つだけの形かも見る(#615、#646)。形の違う shim は、hook を入れる tool による上書きか、手での書き換えとみなす。stage を挙げた 1 つの action で、`chezmoi apply` で戻す手順と、tool の hook を repo の `.git/hooks` に入れ直す案内を出す。中身は出さない。読めない shim と、入れない directory の中の shim は、上書きや欠けと断定せずに warn にする。commit の stage の shim が、読めないものを除いて 1 本も managed でなければ、commit が gate に届くかも未確認とし、deploy の行で決めつけない(#767)。上書きか読めない shim があれば、そろった ok は出さない。配線済み(`core.hooksPath` が managed shim directory を指し、commit のたびに走る pre-commit・prepare-commit-msg・commit-msg の shim のどれかが managed のまま。ほかの shim の欠けや上書きには左右されない)なのに deploy が欠けていれば commit が fail-closed で止まる旨を warn し、`core.hooksPath` が未設定なら action。capability true で module inactive なら dangling として warn。capability=false で宣言されたどれかの shim / hooksPath が残っていれば action(lingering)。git-hook-gates module が active な profile では apply で除去する手順、module が非 active な profile(profile 切替後の残置。#201)では apply が触れないので、残っている file を `rm -i` で消す手順と、`core.hooksPath` が managed shim directory を指さなくなったかの確認(まだ指すなら表示された設定元の行を消す)を出す(managed file が無く `core.hooksPath` だけが残るときは設定元を探す手順。#258)。repo-local `core.hooksPath` で外れ、`--no-verify` は prepare-commit-msg の identity の検査を除いて gate を飛ばし、`git am` と apply backend の rebase ではどの gate も走らない best-effort である旨も表示する(#196 / #239 / #431。詳細は `docs/git-hook-gates.md`)。
- Git identity contexts: `git-profile` module が active な profile では、managed な identity reset `~/.config/git-profile/identity-reset.gitconfig` の presence を見る — 中身は見ない。無ければ、context file の無い非 personal repo で personal pattern に一致する remote が personal identity を継承して commit 拒否にならないので、その file を反映する手順を action にする(#241)。通常の file でないときと有無が分からないときは、未確認にする([git-identity](../docs/git-identity.md) の「検査」)。各 context の identity file が存在するか、意図的に未設定かも見る。存在する file は `user.name` / `user.email` の有無だけを見て partial を action 化し、値の無い key(`=` なし。git が identity 全体を拒否する)は別の action、通常の file でないもの(directory など)も別の action、git が parse できない file は warn。ただし、global か system の設定の誤りで読めないだけなら、未確認の情報の行にする。どれも値は出さない。partial は managed な identity reset が塞げない唯一の状態なので doctor が主な検出手段になる(#202)。
- Git remote URLs: credential らしき userinfo の有無。url と pushurl を見る。URL の値は表示しない。git が無い、動かない、global か system の設定に誤りがある、のどれかなら、どの repo も見ずに warn を 1 つ出す。root を開けない(root 自身や親 dir の permission denied、symlink loop など。存在しないと確かめられた root だけ skip する)、repo の探索(find。root 自身が symlink なら link 先を辿る)や remote 設定の読み取り(`git config`)に失敗した root / repo は名指しで INCOMPLETE として warn し、clean の ok は出さない。`scanned repositories` は読めた repo だけを数える(#359)。
- npm hardening / Corepack: 検査内容は下記の docs に従う。
- software catalog(report-only): catalog 宣言 vs 実機の brew/npm/go/mas。declared-missing / undeclared-sprawl / source-mismatch を report-only で表示。catalog から何も入れない profile では、前の 2 つを件数の 1 行にまとめる([policy-model](../docs/policy-model.md)、#767)。brew の一覧には 60 秒の期限があり、答えが無ければ INCOMPLETE。npm への問い合わせも同じにする。npm は `~/.gitconfig` を自分で読み、それが pipe なら待ち続けるため(#787)。宣言に要る manager がどれも PATH に無ければ、照らし合わせていないと出す(#767)。
- runtime and shell: mise(`enableRuntimeManagement`)・direnv(`enableDirenv`)・zsh・starship の有無。mise を管理する profile では `go install` の行き先(`go env GOBIN`、空なら GOPATH の先頭の `bin`)が `~/go/bin` かを確かめ、違えば action(mise config の apply と、古い GOBIN を持たない新しい shell。installer は同じ行き先で導入済みを判定するので、usage reader の installer の案内より前に出る。#305)、PATH に `~/go/bin` が無ければ info。
- 1Password: `allowSecretsAccess=true` のとき `op` が PATH にあるか。`op` は実行せず、sign-in は確かめない(確かめていないことを ok の行に書く)。`op` の command は 1Password のアプリのデータに触れるので、agent が doctor を走らせるたびに macOS の許可の画面が出ていた(#662)。
- SSH (1Password agent): `enable1PasswordSSH` の managed `~/.ssh/config` が active か dangling か。
- private-backup(report-only): public baseline の各 target の存在と、marker からのバックアップ有無・最終日時と、捕捉が完全かどうか(`capture: complete`。#242 以前の marker は `unknown`)を表示する。`capture_incomplete=true` なら warn とし、読めない entry を直してから再 backup する手順を next actions に出す(#242)。backup 未実行は allowSecretsAccess=true の profile でのみ warn — false の profile は backup 実行自体を拒否する設計なので中立表示(#174)。local 補足は **存在のみ**で中身・件数は出さない。アーカイブや captured file の中身は読まない。
- private-backup auto(report-only): `private-backup-auto` module の plist と wrapper、置き場の file の有無と形、wrapper の記録、job の状態を見る(#671)。置き場の path は出さず、置き場にも触れない。warn になる条件は [private-backup](../docs/private-backup.md) の「doctor」。
- managed-path orphans: managed-by header があるのに現 profile で管理対象でない file。profile 切替の残骸検出。読めない file、有無が分からない file、読めない module の一覧があれば warn にし、ok は出さない。`~/.npmrc` を消す手順は、下の「npmrc」のとおり文章で出す(#767)。宣言済み **file** path のみ検査し、その祖先の directory(allowlist が親として通すだけ、#207)の下には再帰しない — セッションログ等の header 引用を偽 orphan にしない(#174)。launchd の plist は item にとどめる(理由は冒頭の共通の説明)。
- managed drift(report-only): 先に、`chezmoi apply` が書き込む元の directory と、そこの branch と commit を出す(#764)。main でなければ、main に戻る action を、ほかの action の apply より前に置く。読めなければ warn にする(判定は `lib-policy.sh` の `apply_source_state`)。未 commit の変更は数えない。数えるために git が filter などの program を起動し得るためで、home に効く差は、続く drift の行に出る。`chezmoi status` の乖離を report-only で warn。apply で消える commit gate の file は 1 行にまとめ、配備の action を指す(#763)。`chezmoi status` が失敗したとき、別の chezmoi が state の lock を持っていれば、設定の誤りとは言わず、その chezmoi に答えるか止める action を出す(#764。確認待ちの apply は lock を持ち続ける)。`chezmoi` への問い合わせには 30 秒の期限があり、答えなければ、lock とも設定の誤りとも言わずに確かめていないと書き、`chezmoi status` を手で試す action を 1 つ出す(#771。その後は `chezmoi` に聞かない。profile を聞いた時点で答えなければ、報告はそこで終わる)。終わらせた `chezmoi` が `TMPDIR` に書いた modify script は、そこに残る。どちらでもなく、chezmoi の config が無ければ未初期化の item、あれば config / template の error(apply も壊れている)として `chezmoi status` を示す action(#309)。config の有無が分からなければ、そう書いて同じ action を出す(#767)。config があり `TMPDIR`(空なら `/tmp`)が書ける dir でないときは、chezmoi が modify script をそこに書いてから走らせるので、`TMPDIR`(か `scriptTempDir`)も原因に挙げる action にする(#446。dir の mode を見るだけで何も書かない)。`~/.npmrc` の diff は認証情報の行を見せるので、下の「npmrc」のとおり文章で案内する(#763・#767)。
- AI policy: `enableAiPolicy` / `enableAiTools` の現状。codex-settings が active な profile では Codex 権限面も監視 — managed rules baseline の presence と、**外向き/昇格 probe(push・PR/issue/comment 作成・release・sudo・auth login・clone・curl 等)と、認証情報の表示・secret の読み出しの probe(gh token の表示・env の一覧・keychain の password・1Password の CLI。#334。AWS の認証情報の表示 2 本、#639)の固定リストを `codex execpolicy check` で live rules に評価**し auto-allow を warn。probe には Codex が読む rules dir の `*.rules` をすべて渡し(Codex は `default.rules` だけでなく通常 file の `*.rules` を全部読む。symlink と `default.rules.bak.<日付>` は読まない)、baseline 以外の rules file は管理外として名前だけ warn する(#316。見るのは user layer だけで、trusted な project の `.codex/rules/` は対象外)(行 grep は blanket prefix・複数行 rule・decision 省略の既定 allow を見逃し、rule 行 echo は任意文字列由来の secret を漏らしうるため不採用 — doctor は rules file を読まず path を codex に渡すだけ・echo するのは自前の probe 文字列のみ。codex CLI 不在時は skip を明示)、`config.toml` の `[projects]` trust は yq の TOML parser で読み、`trust_level = "trusted"` の project の **key(path)だけ**を取り出す(設定値は出さない・yq の error も捨てる、#148 と同じキー名限定規律)。trusted な home root と実在しない path の残骸を warn(#139)。正当な書き方は TOML の意味どおりに数え、TOML として読めない・projects が文字列や配列・trusted な key が空か制御文字を含む、のときは INCOMPLETE(0 件とは言わない、#292 / #309)。claude-settings が active な profile では Claude の project 級の allow の堆積も監視する(#334): 承認の「次から聞かない」で project の `.claude/settings.local.json` に溜まる allow rule(と `.claude/settings.json` の allow)を、標準の project root(`~/src/{personal,work,client,sandbox,agent}`)直下の repo と、work と client では配置の規約どおり org(client)の 1 段下に置いた repo(`~/src/work/<org>/<repo>`・`~/src/client/<client>/<repo>`。#445)と、HOME の下にあるときのこの repo について読み(work と client の直下の dir は、規約の外に置いた repo として読み、org として 1 段下も一覧する。その dir 自身の `.claude` と `.git` は repo として読まない。同じ dir は 1 回だけ。`.` で始まる名前の repo も含む。検索・一覧できない root と、一覧できない work と client の直下の dir は空ではなく読めない扱い)、外向きの probe(Codex と同じ 30 本の見本。install・ssh や `git push origin` のような長い形は含まない。#766。secret の読み出しは floor の deny / ask が allow に勝つので含めない)に Claude Code(2.1.293)の分類どおりに当てる。rule は JSON の文字列ごとに読む(NUL 区切り。改行を含む rule も 1 つの rule のまま)。読むのは 1 回(`yq eval-all`)で、JSON の文書がちょうど 1 つで、同じ object の中で key が重ならないこと(yq は最初の、`JSON.parse` は最後の値を採るため)を求め、評価が最後まで成功したときだけ yq が出す終端の印が無ければ読めなかった扱いにする。中身は先に `\(` `\)` `\\` を戻し、末尾が `:*` で前が空でなく行末の文字(改行・CR・U+2028・U+2029)を含まなければ旧式の prefix(引数なしにも一致、空白の連続は 1 つ、prefix の中の `*` は展開されないのでその rule は一致しない)、`*` を含めば wildcard(前後を JavaScript の `trim()` と同じ文字の集合で locale に依らず落とし(NBSP・BOM などを含む)、rule と command の両方で空白と tab の連続を 1 つの空白に読む。`*` は空白を含む任意の文字列、`\*` は文字の `*`、`/**/` は 0 個以上の dir、唯一の wildcard が末尾の ` *` なら引数なしにも一致)、それ以外は書かれたとおりの完全一致。`Bash` / `Bash()` / `Bash(*)` は全部に一致し、閉じ括弧が escape された rule は Claude Code と同じく無効として飛ばす。live の `~/.claude/settings.json` と、その project 自身の 2 つの file の deny / ask が止める probe は除き(どの file にあっても deny / ask は allow に勝つ)、残りを file ごとに action(先頭 5 本の名前と残りの件数。rule は token を含みうるので出さない)。JSON として読めない file(permissions が object でない、list が配列でないものを含む)と、確かめた不在でないもの(`.claude` が権限などで開けない、設定の path が通常の file でない。cd の errno で見分ける)は item で、1 つでもあれば ok にしない(読めた file に問題が無くても「clean ではない」と item で言う)。live の floor が読めないときも item。clone の中の clone のような深い checkout は見ない(読むのは root の直下までで、work と client では直下の dir の 1 段下まで。そのため規約の外に work と client の直下に置いた repo では、その中の 1 段下の dir も repo として読む)。
- Claude launch baseline(report-only、#539 / #625): profile の基準 (`model` と `effort`) と、`~/.config/dotfiles/claude-launch-baseline` が基準と一致するか、live settings の `model` / `effortLevel` との違いだけを報告する。他の key や live の値は表示しない。基準の無い profile では file の有無だけを見る ([shell](../docs/shell.md))。
- CLI checked versions(report-only、#566): `claude` と `codex` の版を、`.chezmoidata/cli-checked-versions.yaml` に記録した確かめた版と並べる。版の違いは不具合ではないので、item だけを出す (判定は `lib-policy.sh` の `cli_checked_version_state`。test は `test-cli-checked-versions.sh`)。
- agent launch guard(report-only、#491): `shell-extra` module が active な profile で、deploy された `~/.zshrc` に guard の block が 1 組あるかを見る(無い、marker が 1 組でない、end が begin より前のときは `chezmoi apply ~/.zshrc` の action。順序を見ないと、抽出が file の末尾まで続き、`~/.zshrc` の残りを実行してしまう。`~/.zshrc` が無ければ item)。在れば block の `_agent_launch_allowed` を `zsh -f` で動かし(startup file は読まない。`bounded_probe`)、HOME と在る `~/Downloads`・`~/Desktop` を断るかを確かめる。どれかを通すと warn、root の file に使える root が無ければ warn、probe が失敗するか形の違う答えなら「確かめられない」の warn(判定の status が 0 と 1 以外のときも)。guard の 3 つの関数か、guard を呼ぶ 3 つの wrapper のどれかが無ければ、block が無いときと同じ `chezmoi apply ~/.zshrc` の action。root の file は doctor 自身では読まず、出すのは root の出どころと数だけ(root の path は出さない)。対話の zsh だけに効き、`command claude` と script の `codex exec` は通らないことを item で示す。
- OpenCode(report-only): `opencode` の presence、`opencode-settings` module が active な profile では managed な permission 床 `~/.config/opencode/opencode.json` の presence — 無ければ apply 手順の action、非 active なら not managed。credential store `~/.local/share/opencode/auth.json` は**存在のみ**で中身も provider 名も読まない(#234)。agent-tools の plugin(`plugins/personal-*.js`)は静的に、global の plugins dir にあるかと、`personal-agent-tools` の init(OpenCode の既存の log の目印の行で「確認できた / 未確認(理由つき)」。いちばん新しい目印の build_id が配置中の marker と一致するときだけ確認できた。過去の起動の証拠で、直近の起動の成功ではない。log の行は出さない。#311)と、二重読込(`.ts` / `.mjs` の併置・単数形 `plugin/` dir・OpenCode が読む設定 — managed の床と `OPENCODE_CONFIG` の指す file — の `plugin` 欄に同じ名前。読まれていない `opencode.local.json` だけなら注記)を報告する — OpenCode は起動しない(`opencode debug config` でさえ DB に書き込むため)、設定ファイルは `plugin` 欄だけを読み表示しない。`opencode.local.json` があるのに `OPENCODE_CONFIG` が未設定 / 別 file を指す場合も報告する(未設定のときは `~/.zshrc.local` に `OPENCODE_CONFIG` という文字列があるかだけを見て、あれば非対話 shell 由来として中立表示。中身は表示しない。#263)。この section の末尾に enforceAiSandbox(sandbox ブロックと human-legit write gate の live state)の行も出る。
- hook の節に共通(#766): agent-tools や Bridge One が配備する body は、読んで実行できる通常の file でなければ warn にする。
  capability が off のときは、live の `~/.claude/settings.json` に登録が残っていないかを見る。safe-gh と quality loop は `~/.codex/hooks.json` も見る。
  shell の書き方は読み解かない。template が書く形なら、残っているとする。下の「知っている形」の hook で、command が絶対 path そのままか一重引用符で囲んだもの(前は `exec ` だけ、後ろは ` 2>/dev/null` か ` >/dev/null 2>&1` だけ)のこと。
  `hooks` の下に、ほかの形で body の file 名があれば(引数付き、二重引用符、変数、`cd` の後、`sh -c` の中、コメント、別の項目など)、動くかは判定せず、開いて見る手順を action に出す。
  残っていないとするのは、body の file 名がどこにも無く、`hooks` の下が知っている形だけのとき。知っている形とは、項目が `matcher` と `hooks` だけの group と、`type`(`command`)・`command`・`timeout`・`async`・`statusMessage` だけの hook のこと。`args` や `env` など、ほかの項目が 1 つでもあれば、残っていないとは言わない。
  command も、path の文字、空白、それを囲む引用符だけのものに限る。末尾の ` 2>/dev/null` と ` >/dev/null 2>&1` は可で、引用符の中の引用符は不可。
  そのような command では、`my-` で始まる、`-local`・`.bak`・`~` で終わるなど、名前の続くものと、その名前の directory(`…/tool-end/x`)は別の file とする。閉じる引用符の後に名前が続くもの(`'…/tool-end'.bak`)は、区別せずに残っているほうへ入れ、開いて見る手順を出す。ただし `env -S<名前>` のように option に付けて書いたものは、その body とみなす。
  body の file 名が `-` を含まない普通の語なら(Bridge One の `touch`)、body の最初の directory 名(`bridge-one`)も `hooks` の下のどこかにあるときだけ、その body とみなす。順序や、同じ文字列かどうかは問わない(#779)。
  ほかの文字(`*`、`$`、`&&` など)やほかの項目は、実行時に名前を組み立てられる。そこに file 名が見つからないときは、ok の代わりに「判定していない」の item を出す。
  対象から除くのは、許可の rule と、知っている形の `statusMessage`・`matcher`・`type`(何も実行しない)。
  次の 3 つは、`hooks` の中を見ても分からない。別の名前の script や link を通して動く body、`hooks` の外(環境変数、PATH、作業 directory、別の file)から決まる名前、ほかの言語の 1 行の script が引用符なしで組み立てる名前。
  残るのは、apply 前の flip、profile の切替、手で書いた登録。file ごとに action にし、`--actions-only` にも出す。中身は出さない。
  その profile が file を管理していれば `chezmoi apply` を、管理していなければ hook の項目を手で消す手順を出す(#200 / #201)。手で書いた設定と見分けられないので、file ごと消す手順は出さない。
  JSON でない file では、本文に path があれば、JSON に直して doctor をやり直す action を出す。
  ほかの確かめられない場合は warn にする。jq が動かない、通常の file でない(FIFO なら読むと止まる)、読めない、親の dir を辿れず有無が分からない、の 4 つ。どちらでも not active の ok は出さない(#439)。
- Claude MCP exposure(report-only): `gateUnusedClaudeMcp` の deny(claude.ai の Gmail / Google Calendar / Google Drive / Claude Docs / Notion の connector と、template に列挙した Notion の書込 tool)の wired 状態。live の file も、server の側で増えた tool も見ない(#341・#744)。
- tool call record hook(report-only): `enableToolCallRecordHook` の登録(SessionStart と PreToolUse / PostToolUse / PostToolUseFailure / PermissionDenied / PermissionRequest に `personal-tool-call-record-hook`)の wired 状態。配備された body があるかも見る(#353)。
- 日本語の答えの guard(report-only): `enableJaReplyGuardHook` の登録(Stop に `personal-ja-reply-guard`)の wired 状態と、配備された body の有無(#497)。
- Bridge One の hook(report-only): `enableBridgeOneHook` の登録(PermissionRequest の承認の hook と、記録用の `touch`・`tool-end`)の wired 状態と、配備された起動用の script の有無を、承認と記録用の 2 行に分けて出す。無くても承認は端末に戻り、記録が届かないだけなので fail にしない。決定を返す hook を手で足さない旨の注記も出す(#508)。work(claude-settings を持たない)で on のときは dangling とせず、管理外の `~/.claude/settings.json` の PermissionRequest の command に起動用の script の path が何回現れるかと、1 つならその entry を読み(0 は未登録の warn。1 で、matcher から timeout まで Bridge One の配備の script が表示する entry と同じなら ok、`exec` だけが無い前の形なら書き直す warn(#740)、ほかの形なら動くか未確認の warn。path は、引用符の要らない文字だけなら裸でもよく、redirect は無くてもよい。2 以上は 1 つにする warn。読めない・厳密な JSON の object 1 つでない (jq で読む。jq が無い・失敗するときも)・不在を確かめられない (親の dir に入れない) ときは未確認の warn)、起動用の script の有無と、決定は Mac の中からだけという制限は Bridge One の側が守る旨を出す(#512)。
- 運用 instruction の更新の知らせ(report-only): `enableInstructionUpdateNoticeHook` の登録(SessionStart と UserPromptSubmit に `personal-instruction-update-notice`)の wired 状態と、配備された body の有無。見るのは配備した運用 instruction だけという注記も出す(#547)。
- Claude Code telemetry(report-only、#556): `enableClaudeTelemetry=true` では送り先の local file の有無を報告する。
  false では、管理外も含めて live の `~/.claude/settings.json` に `"CLAUDE_CODE_ENABLE_TELEMETRY"` が残っているかを
  固定文字列で探す。JSON の解釈や値の判定はせず、値は表示しない。残っていれば action にし、`--actions-only` にも出す。
  `claude-settings` module が active なら `chezmoi apply` を案内する。
  inactive なら、telemetry の 6 つの env を手で消し、ほかの設定を残す手順を出す([claude-settings](../docs/claude-settings.md) の telemetry の表)。
  通常の file でない、読めない、親の directory を辿れず存在を確かめられない場合は warn にする。
  残置や未確認があれば `not active` の ok は出さない。
- Claude Code local allow(report-only、#538): `~/.config/dotfiles/claude-permissions-allow.local` の有無と、規則の行の数だけを報告する (規則は表示しない)。通常の file でない・読めないときと、親の directory に入れず有無を確かめられないときは warn。`claude-settings` が inactive な profile では、managed の設定が読まないことを出す。file があれば、使われていないことも item で出す。
- GitHub injection guard(report-only): secret floor は managed settings.json の常時 deny 宣言として報告(live の状態は managed drift を参照)、`gateGitHubMcp` の MCP deny の wired 状態、`enableGitHubIsolatedReader` の PreToolUse hook 登録の wired 状態と hook body の presence — body は agent-tools 配布なので存在のみを contents-blind で見る(#137)。
- quality loop hooks(report-only): `enableQualityLoopHooks` の PostToolUse / Stop hook 登録を両 home で wired 状態と body presence で report し、check 宣言 `~/.config/agent-tools/checks.local.json` は **presence のみ**を見る — hook が実行する command を列挙する file なので中身は読まない(#199)。off のときに残った登録は、PostToolUse と Stop の 2 本のどちらかで見つける。
- herdr integration(report-only): `enableHerdrIntegration` の SessionStart hook 登録を両 home で wired 状態と herdr 配置 body の presence で report し、herdr が PATH にあれば `herdr integration status` の currency(current / outdated / needs repair)も出す — body header を読むだけで server 不要。5 秒の期限付きで実行し、exit 0 で、状態が知っている語のときだけ採用する。採用できなければ「未確認」とし、herdr が PATH に無ければ item、失敗と hang なら warn にする。どの場合も doctor を止めない(一時ファイル不使用・stdin `/dev/null`・期限到達と中断時は probe の process tree ごと回収。各 process を止めてから子を辿る `kill_tree`(`lib-policy.sh`)で、辿っている間に増える子も残さない、#423。doctor 共通の `bounded_probe` helper、#231)。capability=false は宣言上の状態として報告し、herdr 自身の見え方を module の active / inactive に応じた所有者説明つきで添える(#225)。OpenCode が入っていれば、herdr から見た OpenCode integration の状態も中立に表示する(plugin は herdr の installer が置き、dotfiles に登録の役割は無い。#263)。
- Claude Code settings in effect(report-only、#766): hook の節の ok を無効にする設定を 2 つ見る。
  対象は、`claude-settings` が active な profile と、`enableBridgeOneHook` を on にした work。ほかの profile では、見ないことを item で出す。
  live の `~/.claude/settings.json` に `disableAllHooks` があれば、すべての hook が止まるので action にする。
  false と null は無いものとして扱い、strict な JSON として読めなければ warn。中身は出さない。
  この節は、残った登録を消す手順を出す節より後に置く。key を先に消すと、off にしたはずの hook が動き出すため。
  doctor を実行した shell の `CLAUDE_CONFIG_DIR` が別の directory を指していれば warn([local-overrides](../docs/local-overrides.md))。project の許可の検査も、その session では判定していないことを item で出す。
- herdr config(report-only): `herdr-config` module が active な profile で managed `~/.config/herdr/config.toml` の presence(無ければ反映する action)、doctor を実行した環境の `HERDR_CONFIG_PATH` / `XDG_CONFIG_HOME` が別の file を指していないか(herdr は設定されていれば空でも採用する。同じ綴りか、両方あれば `-ef` で同じ file と判定。presence とは独立に warn し、欠損時の action は読み先がずれていれば「既定値で動く」と断定しない。ずれていれば検証もしない)、herdr が PATH にあれば `herdr config check` の結果(`bounded_probe` の期限付き。exit 0 なら ok、それ以外は action — parse error のとき herdr は黙って全部既定値で動くため。答えが無ければ「未確認」の warn、herdr が無ければ item、#767)。herdr の出力は表示しない。module 非 active は not managed(#261)。
- otel backend(report-only): `otel-backend` module が active な profile で managed `~/.config/otel-lgtm/compose.yaml` の presence(無ければ反映する action で、ほかは見ない)。file があれば、実行時の状態を読むだけで確かめる(`docker ps`・`docker inspect`(image と port、環境変数の 2 回)・`colima ssh -- mount`・`colima ssh -- df` を `bounded_probe` の期限付きで実行): docker が PATH に無い → 未確認の item / daemon に届かない → 保管の directory の `mkdir -p` → `chmod 700` → 2 つの mount の `colima start --mount <設定> --mount <保管>:w --ssh-config=false` の action で、ほかは見ない / container が無い・running でない → `docker-compose -f <file> up -d` の action(image と port は見ず、mount と常駐の登録は見る)/ image が定義の固定と違う → action / 定義の `environment` の変数が container の環境変数に同じ値で無い → 名前だけを並べた action(`OTELCOL_EXTRA_ARGS` なら保管が読めない形になりうることも書く。答えが取れない・定義が 1 行の文字列の map でない → 未確認。#527)/ `127.0.0.1` 以外に公開した port がある → action、公開が 0 → warn(port の JSON は、Bridge One の確認と同じ方法で strict な 1 つの object と読めたときだけ使う)/ VM の host の share が設定(ro)と保管(rw)の 2 つだけ → ok、ほかの share・設定が rw・保管が ro・2 つのどちらかが無い → それを全部並べた 1 つの action(`colima stop` と上の 3 つの手順)、形の読めない share の行 → 未確認 / VM の docker の disk の使用率 → 85% 未満なら ok、85% から warn、95% から action (内訳を見る手順とタグの無い image を消す手順。doctor は消さない。#748) / Colima の login の常駐の登録 → どちらでも item / Lima の override の効き目(#676。definition が無くても見る): Colima の VM の instance(`~/.colima/_lima/colima*`)が無い → item で何も実行しない、directory を一覧できない・directory でない → 未確認の warn で何も実行しない、ある → `lsof -nP -Fpcn -iTCP -sTCP:LISTEN` で host の TCP の待ち受けを全部読み(`bounded_probe`。lsof は「無い」と「失敗」をどちらも exit 1 で返すので、port で絞らない)、`limactl` が 53 番で待ち受けていれば action(instance の `ha.pid` で VM を名指しし、起動し直す手順を添える。default の VM は brew services の登録があれば `brew services stop colima` → `colima stop` → `brew services start colima`、無ければ `colima stop` → `colima start`。`colima-ci` は、CI の runner の自動起動の plist があれば `launchctl bootout` → `colima stop --profile ci` → `launchctl bootstrap`(wrapper が VM を起こす。走っている job は切れるので、runner が空いているときに)、無ければ `--profile ci` と `--save-config=false`。名指しできなければ `colima list`。override の file が無ければ先に `chezmoi apply`)、待ち受けていなければ ok、exit 0 でない・何も一覧しない・読めない行・一覧の形(process ごとに pid、空でない command 1 つ、descriptor と name の組 1 つ以上)から外れた記録がある → 未確認。判定は `lib-policy.sh` の `lima_instance_presence`・`lima_dns_forward_state`・`report_lima_dns_forward` / 保管の directory が無い → `mkdir -p` と `chmod 700` の action、0700 でない → `chmod 700` の action、一覧できない → 未確認、file が無い → item、ある → 数・大きさ・最後に書いた時刻の item(中身は読まない。`du` が失敗したら大きさは未確認。数えるのは `*.jsonl.zst`(回した `*.jsonl-*.zst` も)と、#527 より前の `*.jsonl`・`*.jsonl.gz`。#527 より前の file と、#831 より前の trace の file(zstd)は、数を分けて出す。zstd の file は先頭の 4 byte だけを読み、zstd の frame の magic で始まらない file → 名前を並べた action(`stop` → `mkdir -p <保管>/unreadable` → file ごとの `mv` → `up -d`。#529)、4 byte に満たない file は判定しない、読めない file → 未確認)。`docker-compose up` を手順に持つ action は section の最後に出す(mount と権限の手順が先に並ぶ)。答えが取れない・読めないときは「未確認」で、ok にしない。非 active profile では「not managed」の ok で、何も実行しない(#514 / #517)。
- CI runner VM(report-only): `ci-runner-vm` module が active な profile で managed `~/.colima/ci/colima.yaml` の presence(無ければ反映する action で、ほかは見ない)。file があれば、`colima list --json` で profile `ci` の状態を読み、未作成・停止は item、ほかの状態は warn。動いている VM では、`colima ssh --profile ci --` で mount の一覧(virtiofs・9p・sshfs の行が 1 つでもあれば、stop → apply → `--save-config=false` の start の action。apply には自動起動の wrapper も含める。自動起動の job が登録されていれば、bootout → stop → apply → bootstrap にする。plist があって `launchctl print` が 113 なら、人が止めた job なので起こさない。ほかの答えなら、`launchctl print` で状態を見る step だけを出す。root の file system の行が無ければ未確認)、default route(ちょうど 1 つでなければ未確認)、`sudo -n nft list table inet dotfiles_ci_guard`(file の script が書く table と行ごとに同じで、落とす address が今の gateway でなければ同じ action)、VM の中から名前を引けるか(`github.com` を引ければ ok、VM の dnsmasq だけが答える `colima.internal` しか引けなければ warn、どちらも引けなければ同じ action。#710)、`systemctl show` で時計を変えられるもの(Lima の `lima-guestagent` に `cap_sys_time` があるか、`timesyncd` が動いていなければ同じ action。#828)を読む。値は出さず、読めないときは未確認で ok にしない(#656)。
- CI runner autostart(report-only): `ci-runner-autostart` module の plist と wrapper、runner の本体と設定の有無(中身は読まない)、job の状態を見る(#656)。条件は [ci-runner-autostart](../docs/ci-runner-autostart.md) の「doctor」の表。
- Codex managed requirements(report-only): `codex-requirements` module が active な profile で、人が sudo で置く `/etc/codex/requirements.toml` と置き場の directory の種類・持ち主(root)・mode(group と other が書けない)と、repo の `system/codex/requirements.toml` との byte の一致(中身は出さない)。比べるのは link でない通常の file と directory のときだけで、`cmp` の終了の値 1 だけを「違う」、2 は未確認にする。無い・違うときは install の action(path は引用して出す)、root の持ち物でない・書けるときは chown と chmod の action、file でないときは warn、確かめられないときは未確認の warn。module の無い profile では、file があれば「Codex は読み続ける」の item(#641)。
- Stream Deck heal(report-only、#653): `streamdeck-heal` module が active な profile で、人が `streamdeck-heal-build.sh` で組み立てた
  `~/.local/libexec/dotfiles/streamdeck-reenum` と、その隣の元のコードの sha256 の記録を見る(道具は走らせない)。無い → 組み立ての手順を
  添えた item(組み立ては人の明示の手順なので、warn にしない)、記録が repo の `system/streamdeck-heal/reenum.c` の sha256 と一致する
  通常の実行 file → ok、違う → 組み立て直す action、link・directory・実行の bit の無い file・記録が無い・読めない・sha256 の形でない
  → 組み立て直す action、repo の元のコードを読めない・道具の有無を確かめられない → 未確認。非 active profile では「not managed」の
  item。判定は `lib-policy.sh` の `streamdeck_heal_tool_state` と `report_streamdeck_heal_tool`。続けて、managed な plist と wrapper の
  有無、job の状態(読み方は冒頭の共通の説明)、wrapper の止めの
  file(あれば、記録を見てから消す `rm` の action。止めの file がある間に読んだ失敗の行は読み飛ばされ、消した時点でまだ読んでいない失敗の行には、
  記録の直近 30 分の試みが 3 回未満のときだけかかり、3 回以上ならまた止まることも書く)と記録(全部の行がこの job の形なら、最後の行を epoch を
  外して item。種類ごとの形から外れた行が 1 つでもあれば、wrapper は何もしないので、退避する `mv` の action。形の正しい記録をこの user が書けない
  → 同じく wrapper は何もしないので action を出し、手順は記録の行を残す。この user の file なら `chmod u+w`、ほかの user の file なら、同じ
  directory に `mktemp` で作った file にコピーし、成功したときだけ `mv -f` で置き換える(`streamdeck_heal_history_copy_step`)。書けるかと持ち主は
  `test -w`・`test -O` で見るだけ。最後の記録が `stop-failed`(通知の失敗の行を除く)で
  止めの file が無い → 止まっていない旨の warn。読めない記録 → 未確認。#715)を見る(`report_streamdeck_heal_history`)。module の無い profile に plist が残っていれば bootout と `rm -i` の action(#720)。
- Codex review / worker profiles(report-only): `codexReviewEffort` / `codexWorkerEffort` が配る
  `~/.codex/agent-tools-{review,worker}.config.toml` の **presence のみ**(中身は config 値なので出さない)。
  codex-settings が active な profile では、値があるのに file が無い / `off` なのに file が残る(agent-tools は読み続ける)を
  apply 手順つきの action にし、非 active な profile では手置き・他 profile の残置を中立に表示して `off` 以外の値を
  dangling として warn する。`CODEX_HOME` が `~/.codex` 以外を指すと agent-tools はそちらを読むので warn(#264)。
- agent-tools usage reader(report-only): `agent-tools-usage-reader` module が active な profile で managed
  `~/.config/agent-tools/usage-reader.json` を確認する(読み取り口は実行しない。読み取り口は cache を書くことがあるため)。
  doctor を実行した環境の絶対 path の `XDG_CONFIG_HOME` が別の場所を指せば warn(相対・空は wrapper と同じく無視)、
  無ければ反映する action、指す先の無い symlink なら無いときと同じ扱いの action
  (wrapper は exit 3 = 読み取り口なしにする)、regular file でなければ action。regular file なら、契約に合うかは
  wrapper が判定する(#303): `enableAgentToolsStatus=true` の opt-in の下でだけ、配備済みの
  `~/.claude/agent-tools/scripts/personal-usage-reader` の `--help` の 1 行目に `[--check]` があることを確かめてから
  `--check` を `XDG_CONFIG_HOME` を外して(= managed file に対して)`bounded_probe` で呼ぶ。exit 0 → ok、
  exit 2 → wrapper の理由の 1 行(`display_safe` を通す)を添えた action(手順は `chezmoi apply` と、理由が実行ファイルなら
  tacho の導入 `install-packages.sh`。読み先がずれていれば「ずれを直すまで効かない」と書く)、exit 3(有無の確認の
  後に消えた)→ 無いときと同じ手順の action、それ以外の exit・期限切れ → 未確認の warn。opt-in なし → 未確認の item、wrapper の未配備・`--check` 非対応の旧版 → 未確認で
  agent-tools の sync を示す action、`--help` が失敗する(起動できない wrapper もありうる)→ 未確認の warn。設定の値は表示しない。非 active な profile では手置きの file を中立に表示する(#301)。
- agent-tools(report-only): `~/src/agent/agent-tools`(既定。`AGENT_TOOLS` env で override 可)の presence を表示し(不在は `enableAgentToolsStatus=true` の profile だけ warn。false の profile — agent-tools を配備しない work — では想定どおりの状態として中立表示。#258)、`enableAgentToolsStatus=true` の opt-in 時のみ status contract(`scripts/status.sh --root <checkout> --json`。root は常に明示的に pin する — #73 当時の status.sh は `--root` 省略時に cwd を検査して空 repo を偽報告した。agent-tools#305 以降の既定は script 自身の repo)を実行して安全な summary を出す。sync targets は tool ごとと state ごとの件数を出す。conflict / stale / deployed_but_inactive がどの tool の行かも出し(#263)、契約に無い state は warn にする。まだ配備されていない `missing` は、名前を 5 つまで出す。register の未承認と未対応がどちらも 0 件なら、`setup.sh` を示す action にし、1 件でもあれば、配備しない entry が混ざりうるので item にする。その件数を読めないときと、`sync_targets` の一覧が無いときは warn にする。check `prompt_injection_static` の `human_review` は、承認済みの指摘でも消えない。catalog があり、未承認・古い生成物・古い target がどれも 0 件のときだけ item にし、それ以外は warn にする(#761)。件数は最後の register の時点のもので、その後に追加された source を含まない。clone / pull / sync はせず、catalog から外れた配置物(`orphans`)も表示の対象外とする。
- network tunnels: `allowNetworkTunnels` の宣言の値と tunnel tool の存在(PATH の 4 つのコマンドと、`/Applications` と `~/Applications` の Tailscale の app。#767)。`dev-tunnel` module が active な profile では、次も出す(#706)。
  コマンド `~/.local/bin/dev-tunnel` が無ければ `chezmoi apply` の action。設定 `~/.config/dotfiles/dev-tunnel.local` が無ければ
  未設定の item で、通常の file でないか symlink なら warn。中身は dev-tunnel が見る。制御ソケットがあれば、その item。ssh は起動しない。
- project roots: project root の状態。
- npmrc: `npmHardeningMode=enforce` の profile で、`~/.npmrc` の managed-by header の有無と、認証情報の行(`_auth`・`_authToken`・`_password`。コメントの中も数え、値は出さない)を報告する(#148)。
  - 認証情報の行は、一覧の直前に 1 回だけ数える。`doctor` が動いている間にも中身は変わるので、ほかの section は、その行の有無に依ることを何も言わない(#767)。
  - 認証情報の行があれば、失効させて消す手順を出す。読めなければ、読めるようにして `doctor` をやり直す手順を出す。どちらも、next actions では commit gate の修復の次に置く。`chezmoi apply` が、失効に要る行を消すため(#763)。
  - この file を見せる・置き換える・消す手順(`chezmoi diff`・`chezmoi apply`・削除)は、貼って動く command にしない。editor で認証情報の行を探し、失効させてから進むよう文章で書く。command に検査を付けても、貼った shell の alias や option で動きが変わるため。対象を絞らない `chezmoi apply` を示すほかの手順は、この決まりの外にあり、上の順番で補う。

副作用は持たない。呼び先の tool が自分の cache に書くことは、これに含めない(brew は API の data が 7 日より古いと取得し直す。#767)。設定不足や未導入 command の warning は report-only として exit 0 のままにする。
remote URL scan の方針は [docs/supply-chain-git.md](../docs/supply-chain-git.md)、npm hardening の検査は [docs/supply-chain-npm.md](../docs/supply-chain-npm.md)、Corepack の検査は [docs/supply-chain-corepack.md](../docs/supply-chain-corepack.md) に従う。
`npmHardeningMode=enforce` の profile では、期待する npm config 値と現在値の不一致を `[warn]` で報告する(apply 前は不一致が正常)。

```sh
./scripts/doctor.sh personal
./scripts/doctor.sh personal --actions-only   # 末尾の next actions 一覧だけ
```

policy validation が失敗した場合は exit 1。`--actions-only` 以外の `-` 始まりの引数は usage error で exit 2(validator に渡さない)。

**next actions**(#227): 具体的な command / 手順を言える warning は `action`(`lib-policy.sh`)経由で
報告され、inline の `[warn]` 行はそのままに、末尾の `== next actions (N) ==` に理由と手順が番号つきで
まとまる(global gitignore の欠損 / pattern drift、git hook gates の hooksPath 未設定 / 上書きされた shim / lingering、safe-gh と品質ループの hook 登録の残置(#201)、
identity reset の欠損、identity file の不在 / partial / 値の無い key、private-backup の不完全な捕捉、
managed-path orphan、managed drift、Codex projects trust の stale / home 全体、OpenCode の permission 床の
欠損、herdr integration の body 不在 / outdated / work 機での未導入、herdr config の欠損 / `herdr config check` の不合格、残量の読み取り口の設定の欠損 / `--check` の不合格 / wrapper の未配備・旧版、agent-tools の dirty / stale)。
判断が要る warning(catalog 外 package 等)は warn のまま。一覧に手順の無い warning が残っていれば、その件数を
最後の行に出し、`next actions: none` とは言わない(#763。`--actions-only` でも同じ)。手順をほかの action が持つ
warning は `warn_listed` で出し、件数に入れない。apply の前に済ませる手順は `action_first` で先頭に置く。
一覧の直前に読んで決める手順は、`action_slot` で場所を取り、`action_in_slot` で最後に入れる。
`$(...)` や pipe の中で出した warning は数えられないので、そこでは warn せず、呼び出し元で warn する。
`--actions-only` は `[fail]` と summary 以外を mute するだけで、doctor はファイルを書かない(report-only)。
手順行も key-name-only / secret を出さない規律の対象。

## ci-run-suites.sh

CI の job の中で test suite を並べて回す(#694)。

```sh
./scripts/ci-run-suites.sh --jobs 4 test-policy.sh test-doctor.sh@1 test-doctor.sh@2 test-preflight.sh
```

- 引数は `scripts/` の test の file 名。`@N` を付けると part N だけを回す(`test-doctor.sh@N` は `TEST_DOCTOR_PART=N`、
  `test-policy.sh@N` は `TEST_POLICY_PART=N`)。part を付けない suite は両方の変数を消して回すので、呼び出し元の値で
  1 つの part に縮まない。
- 同時に走るのは `--jobs` の数まで(既定は 1)。与えた順に始めるので、長い suite を先に並べる。
- 各 suite は自分の process group の job で走る(`set -m`。SIGINT を無視しない)。stdin は `/dev/null`、出力は suite ごとの
  log に入る。終わった suite から、log を GitHub Actions の group(題に結果と秒数)で出す。log の中の workflow command は効かない。
- 1 つが落ちても残りは走る。最後に suite ごとの結果と秒数を出し、落ちた suite の名前を並べる。signal で終わった suite も
  落ちた扱い。5 分ごとに、走っている suite と経過秒数を 1 行出す。
- INT / TERM / HUP を受けると、走っている suite の process group に TERM を送り、4 秒待って残りを止める(kill_tree、group への
  KILL、TERM の前に数えた子孫への KILL)。suite を止めるまでは何も書かない(出力を読む側が止まっていても、書き込みで待たずに
  suite を止めるため)。書き込み(1 行の printf と log の cat)はすべて background の子で行って待つので、signal の時点で書いていた
  子は止められる(子の pid は控えた後でだけ止め、`$!` を推し量らない)。途中で切れた log は、group を閉じてから丸ごと出し直す。
  suite を起動している途中の signal では、それ以上 suite を起動しない(#700)。止める間に kill_tree が出す警告は溜めておき、止めた後に
  出す。止める間は stderr を捨て、bash が出す suite の終わりの報告(`Killed: 9`)で待たない。stderr が閉じていれば、そのまま止める(#701)。
  止めた書き込みの子について bash が出す報告も捨てる(#814)。log の group を閉じる行を signal が
  省いたときは、止めた後に閉じ直す(#702)。閉じた後に signal が来たときは、閉じる行が 2 回出る。
  最後の suite が終わった後やまとめを書いている間の signal でも、同じ signal で終わる。CI の step は `exec` で起動するので、
  cancel の SIGINT がここに届く。
- 終了コードは、0 が全部 pass、1 が落ちた suite がある、2 が使い方の誤り(何も走らせない。空の一覧、`SUITE@N` の形でない語、
  実行できない file、part の無い suite への `@N`、重複、丸ごとと part の混在)、128+N が signal N で止めた。
- bash 3.2 には `wait -n` が無いので、0.5 秒ごとに `kill -0` で終わりを調べ、終わった suite の終了コードを `wait` で取る。

## test-preflight.sh

`preflight.sh` が home に何も書かず、最初の apply で置き換わる既存の file を、設定の値を出さずに警告することを守る。
有効な module が宣言したすべての path に file を置き、personal と work でどれも名指しされることを見る(#768)。
exit 0 以外で終わるのは、policy の検証の失敗と引数の誤りだけであることも守る。
yq と git が要る。yq が 4.54.1 より古いと、起動回数の検査を手元では skip し、CI(`CI=true`)では fail にする。

## test-lib.sh

`test-*.sh` が共有する helper と fixture。source 専用で、`lib-policy.sh` の後に読み込む。使い方は各関数の comment にある。
道具が無くて走らせられない case は、`ci_gate` が、手元では skip、CI(`CI=true`)では fail と判定する。

## test-shell-syntax.sh

CI の構文検査が、途中の file の構文エラーも見逃さないことを守る。yq と zsh が要る。
CI の job、bash32 の matrix、`docs/github-workflow.md`、`scripts/test-*.sh` の間で、suite の一覧と part がずれないことも守る。
CI が報告する check の名前と必須の check の一致、`scripts/*.sh` の shebang も見る。

## test-ci-run-suites.sh

`ci-run-suites.sh` が suite を並べて走らせ、落ちた suite を名前で報告し、中断されても suite の process を残さないことを守る。
test 用に作った suite で回す。python3 が無いと、それを使う case を手元では skip し、CI(`CI=true`)では fail にする。

## test-zshrc-compinit.sh

`~/.zshrc` の補完の cache が、古いときだけ作り直され、新しい間は速い経路で読まれることを守る。
fixture の HOME で回し、実 home の `~/.zcompdump` には触れない。zsh が要る。

## test-zshrc-order.sh

`~/.zshenv`・`~/.zprofile`・`~/.zshrc` の読込順と PATH の順序を守る。native の `claude` と local の設定が優先される順序も見る。
fixture の HOME と fake の mise・brew で回し、実環境には触れない。zsh が要る。

## test-zshrc-interactive.sh

`~/.zshrc` の対話用の設定を守る。`ls` と `cat` は標準入力か標準出力が端末でなければ元の command になり、`cd` の一覧は subshell では出ない。行末の `# 注記` は引数にならず、`ERR_RETURN` を有効にした shell で読み直しても、agent の起動ガードまで読まれる。
疑似端末の本物の zsh と、fake の eza・bat で回す。zsh と python3 が要る。

## test-herdr-pane-name.sh

`~/.zshrc` が Herdr のペインに directory の名前を付けるとき、ほかで付けた名前を上書きせず、prompt を待たせないことを守る。
fake の herdr で回し、実の server には触れない。zsh・jq・python3 が要る。

## test-ai-clip.sh

`~/.zshrc` の Ctrl-O の helper が、コマンドの終了 status を変えず、中断されても出力の一時 file を残さないことを守る。
fake の pbcopy で回し、実の clipboard には触れない。zsh・perl・`script(1)` が要る。

## test-policy.sh

`validate-policy.sh` が、壊れた policy data と読み取りの失敗を fail にすることと、`lib-policy.sh`・`test-lib.sh` の共有の関数を守る。
yq が要る。yq が 4.54.1 より古いと、まとめ読みの memo と起動回数の検査を手元では skip し、CI(`CI=true`)では fail にする。
`TEST_POLICY_PART=1` か `2` でその part だけを回す。空か未設定なら全部を回し、ほかの値は exit 2 で止まる。

## test-gitconfig.sh

`dot_gitconfig` の identity の境界を守る。personal の identity と署名は他の context に漏れず、credential 入りの URL は拒否される。
git が要る。無いと、静的な検査の後に fail で終わる。

## test-npmrc.sh

npm の hardening の設定が `npmHardeningMode=enforce` のときだけ配られ、`doctor.sh` の期待値とずれないことを守る。
yq が要る。chezmoi があれば、実際に render した `~/.npmrc` も検査する(このときは git も要る)。

## test-doctor.sh

fixture の HOME と、PATH の先頭に置いた fake で `doctor.sh` を走らせ、各節の表示と、報告だけで何も変えないことを守る。
yq・git・jq・zsh・node が要る。perl が無いと、dev-tunnel の制御 socket の検査だけを、CI でも skip する。
yq が古いか、`C.UTF-8` も `en_US.UTF-8` も無いと、それを使う case を手元では skip し、CI(`CI=true`)では fail にする。`TEST_DOCTOR_PART=N` で part N だけを回す(空なら全部)。

## install-packages.sh

software catalog(`.chezmoidata/packages.yaml`)の **未 install entry を install** する(#53 第2段)。
手動起動のみ・`chezmoi apply` 非結合。**dry-run 既定**で、`--apply` を付けたときだけ実 install する。
実 profile を chezmoi config から fail-closed に解決し、source を `installPackages`(brew_formula /
npm_global / go_install)/ `installGuiApps`(brew_cask / mas)で gate する(work / client / agent は
これらが false なので何も install しない。environmentKind が禁じる capability を true にした profile は、
validate-policy を経ずに起動されても冒頭で拒否し、manager を probe せずに exit 1。#357)。既 install は skip して**更新しない**(install と update の
分離、[docs/update-policy.md](../docs/update-policy.md))。track-only / manual は対象外。npm / go の
manager が PATH に無ければ skip + warn(runtime は mise の領分)。

```sh
./scripts/install-packages.sh           # dry-run: 何が install されるか表示
./scripts/install-packages.sh --apply   # 未 install entry を実際に install
```

## test-install-packages.sh

`install-packages.sh` が、許可された profile でだけ install し、profile や許可を確かめられなければ断ることを守る。
fake の manager で回し、実際の install はしない。yq が要る。最後に `test-inventory.sh` も実行する。

## test-inventory.sh

installer が導入済みの package を入れ直さず、導入状況や catalog の指定を正しく読めないときは install しないことを守る。
doctor が catalog との差分を報告するとき、読めない source を「差分なし」と扱わないことも守る。
fake の manager で回す。yq が要る。`test-install-packages.sh` から呼ばれ、単独でも実行できる。

## streamdeck-heal-build.sh

`streamdeck-heal` module(#653)の道具を、repo の `system/streamdeck-heal/reenum.c` から `~/.local/libexec/dotfiles/streamdeck-reenum` に
組み立てる。人が明示して走らせる手順で、chezmoi apply は組み立てない([streamdeck](../docs/streamdeck.md))。macOS だけ。
Command Line Tools の clang を `xcrun clang` で呼び(SDK の header を渡すため)、`-Wall -Wextra -Werror` と IOKit・CoreFoundation で
組み立てる。一時 directory で組み立ててから、置き場の directory の中で 1 回の rename で入れ替え、隣に元のコードの sha256 の記録
(`streamdeck-reenum.source-sha256`)を同じく置く。`~/.local` から置き場までの各段は link でない directory のときだけ使い(無い段は
1 段ずつ作る)、道具や記録の置き場に directory か link があれば、何も置かずに止まる。入れ替えの前に古い記録を消してから道具、
記録の順に置き、途中で失敗したら `.new` を消す(途中で止まると記録が無く、doctor は組み立て直しを出す。PR #690 の Codex の review)。

```sh
./scripts/streamdeck-heal-build.sh          # 組み立てて置く
./scripts/streamdeck-heal-build.sh --check  # 組み立てるだけで、何も置かない
```

## private-backup.sh

private な設定(`.local` 上書き + curated アプリ設定)を **age identity 鍵**で単一アーカイブに
退避し(`backup`)、アーカイブを検証し(`verify`)、検証済みのものだけを復元する(`restore`。
既定 dry-run、`--apply` で実行)。verify / restore は手動起動のみ。backup は手動と、private-backup-auto module の
launchd の job(#671、`docs/private-backup.md` の「自動の backup」)から起動する。どれも `chezmoi apply` 非結合。冒頭で runtime secrets gate
(`require_secrets_access`)を通り、`allowSecretsAccess != true` の profile では実行拒否。
environmentKind が禁じる capability を true にした profile も、その違反として拒否する(#357)。

```sh
./scripts/private-backup.sh backup --out PATH [--recipient AGE1... | --recipients-file PATH] \
                            [--local-supplement PATH] [--yes]
./scripts/private-backup.sh verify --in PATH (--identity PATH | --identity-command CMD)
./scripts/private-backup.sh restore --in PATH (--identity PATH | --identity-command CMD) \
                            [--apply] [--skip-existing] [--target-home DIR]
```

- **backup**: baseline(`.chezmoidata/backup-paths.yaml`)+ local 補足を解決(既定の場所に無い補足は補足なし。
  `--local-supplement` の path に無ければ exit 2、在るかを確かめられなければ exit 1 で、どちらも何も書かない。#421)→ 0700 temp に
  staging(補足リスト自体も canonical path `.config/dotfiles/backup-paths.local` の payload として
  先に stage、#208)→ machine-neutral manifest(時刻 / tool version / 各 file の type・mode・sha256。
  絶対 home path・host 名は入れない)生成 → **self-check**(staging を tar に固めて 0700 temp に展開し、
  verify / restore と同じ検査を当てる。不合格なら `--out` も `.partial` も書かず marker も更新せず exit 非 0、#224・#751)
  → 確認 → 検査に通った tar を age で暗号化 → `--out` へ書き出し(`--out` は file の
  path。既存の directory(directory への symlink を含む)は書き込みの前に拒否し、mv の後にも regular file であることを
  確かめる、#298。marker と同じ file も staging の前に拒否する、#717)→
  marker(`~/.local/state/dotfiles/private-backup.json`、最終成功時刻 / archive basename / 件数 /
  `capture_incomplete` のみ。#242)更新。捕捉 0 件(補足リストだけも含む)は空アーカイブを書かず fail。
- **verify**: `--identity` / `--identity-command`(op seam)で 0700 temp に**復号**し、
  **展開前に全 tar member を検査**(一覧で非正規と分かる member = symlink/hardlink/special を拒否、
  絶対パス・`..`・制御文字・台帳外 member 名を拒否)してから展開。recipient は公開鍵なので
  悪性アーカイブも復号可能 → 展開で HOME 外へ逃げないよう member 検査を前段に置く。展開の直後にも
  0700 temp の中の実体を確かめ、展開後に残る通常の file と dir 以外と、link 数が 2 以上の file を拒否する(一覧の
  表示に依らない 2 回目の種別の検査で、保証するのは最後の tree の状態。bsdtar は通常の file の mode を持つ hardlink の
  header を `-` と一覧する。#335)。展開後は
  manifest と突き合わせ(checksum・mode・余剰ファイル・home-relative・symlink 拒否)。
  HOME には一切書かない read-only。復号物・展開物の temp は終了時に削除を試み、消しきれなければ temp の path を
  出して手での削除を求める(restore の temp も同じ。#335)。
  `--identity-command` はユーザー指定の shell コマンド列(`op read op://...` 想定)で、
  quoting のため shell 実行する。アーカイブ由来ではなく呼び出し側が管理するため注入面ではない。
- **restore**: verify を通った後のみ復元(整合 NG なら拒否)。**既定 dry-run**(何も書かない)、
  `--apply` で実行。既存ファイルは上書き前に **timestamp 退避 dir**(復元先 home 配下の
  `.local/state/dotfiles/restore-backup-<UTC ts>.<ランダム>/`。既定は `~` 配下、`--target-home` 指定時はその dir 配下)
  へ move。`--skip-existing` で既存は触らない。復元先と退避先に新しく作る親 directory は 0700(既存の directory の
  mode は変えない、#295)。**symlink 化した親 dir 経由の
  書き込みを拒否**して HOME 外 escape を防ぐ。`--target-home` で復元先を差し替え可(既定 `$HOME`)。
- recipient / identity が解決できなければ fail-closed。仕様は `docs/private-backup.md`。

`age` と mikefarah/yq v4 が必要。

## test-private-backup.sh

`private-backup.sh` の backup / verify / restore の往復と、壊れた archive・中断・許可の無い profile で平文や既存の file を損なわないことを守る。
yq・age・age-keygen・python3・perl が要る。age・age-keygen・python3 のどれかが無いと、手元では skip(python3 は使う case だけ)し、CI(`CI=true`)では fail にする。

## test-secrets-gate.sh

private-backup の実行時の gate が、`allowSecretsAccess=true` で environmentKind も許す profile だけを通すことを守る。
yq が要る。chezmoi が実際の profile を返す環境では、その profile の宣言と gate の判定が合うことも見る。

## test-render.sh

全 profile を使い捨ての home に apply し、`chezmoi managed` の一覧が期待値と一致し、その外に何も書かれないことを守る。一覧が変わる変更では期待値も直す。
宣言の無い source が配備されないこと、profile や capability の値が誤っていれば apply が止まることも守る。
chezmoi・yq・jq・git が要る。

## test-claude-settings.sh

配備する `~/.claude/settings.json` の権限の rule、hook の登録、telemetry と手元の allow の取り込みを、意図した内容に固定する。
既にある file に適用しても、template が管理しない key を失わず、壊れた file では上書きせずに止まることも守る。
chezmoi・yq・jq・git が要る。

## test-codex-settings.sh

`~/.codex` に配備する hook の登録、承認の rules、review と worker の profile file の内容と、capability を切ると消えることを守る。
rules の判定は `codex execpolicy check` でも見る。codex が無いと、この検査を手元では skip し、CI(`CI=true`)では fail にする。
chezmoi・yq・jq・git が要る。

## test-opencode-settings.sh

配備する `~/.config/opencode/opencode.json` の権限の rule を順序ごと固定し、判定が `docs/ai-policy.md` の方針と合うことを守る。
doctor が使う probe がすべて判定の対象に入っていることも見る。chezmoi・yq・jq が要る。

## test-git-signing.sh

`enableGitSigning` が on のときだけ署名の設定が配備され、鍵を含まず、Git が意図した署名の program を読むことを守る。
chezmoi・yq・git が要る。

## test-git-ignore.sh

全 repo 共通の ignore file が、agent の手元だけの file を Git から隠し、通常の file は隠さないことを守る。
chezmoi・yq・git が要る。実 home と実際の Git の設定には触れない。

## test-herdr-config.sh

herdr の設定 file が personal にだけ、決めた値と権限で配備され、herdr が実行時に作る file に触れないことを守る。
chezmoi・yq が要る。

## test-codex-requirements.sh

`system/codex/requirements.toml` の内容と、`/etc/codex` に置いた file を doctor が見分ける判定と報告を守る。
yq が要る。実際の `/etc` は読まない。

## test-cli-checked-versions.sh

doctor が `claude` と `codex` の版を、確認済みとして記録した版と比べる判定を守る。実の CLI は起動しない。yq が要る。
記録した codex の版が、CI で使う版と同じであることも守る。

## test-doctor-states.sh

`doctor` の節が使う状態の判定を、固定の入力で守る。見るのは、agent-tools、git の設定、apply の元、npm、hook の登録、launchd の job などの判定。`doctor` は起動しない。git の設定と apply の元の case は、使い捨ての home で本物の git を呼ぶ。
新しい判定の関数の case は、専用の file が要らなければここに足す。

## test-lima-dns-forward.sh

doctor が、DNS の port を host へ転送し続けている Colima の VM を見逃さず、起動し直す手順を正しく案内することを守る。
固定の入力だけを使い、追加の tool は要らない。

## test-streamdeck-heal.sh

Stream Deck を戻す道具の組み立て、launchd から動く wrapper、doctor の判定と報告を守る。実 home にも機器にも触れない。
yq が要る。python3 と perl が無ければ、それを使う検査だけを skip する。
本物の compiler での検査は macOS だけで行う。clang が無いと、手元では skip し、CI(`CI=true`)では fail にする。

## test-otel-backend.sh

手元の OpenTelemetry の backend が、外へ port を開かず、host の path を広く渡さず、記録から tool の中身を落とすことを守る。
Collector の保管の設定と、Grafana の dashboard の内容も固定する。
chezmoi・yq・jq が要る。container は動かさない。

## test-ci-runner-vm.sh

CI の job を走らせる Colima の VM の設定が、host の directory や port を共有せず、host への通信を塞ぐことを守る。
起動のたびに VM の DNS を直す script と、時計を合わせるものを 1 つにする script も、fake の command で動かす。
chezmoi・yq が要る。Colima とは通信しない。

## test-ci-runner-autostart.sh

CI の runner を login 時に起こす launchd の plist と wrapper を守る。
wrapper は、VM の守りと DNS を確かめられないと runner を起こさず、途中で止めても process を残さない。
chezmoi・yq・python3・perl が要る。plutil があれば plist の構文も見る。launchd にも Colima にも触れない。

## test-private-backup-auto.sh

自動 backup の plist(launchd)と wrapper が personal だけに入り、期限が来たときだけ、手元の main の script で取ることを守る。
不完全な backup を完全と記録しないことも守る。実 home と launchd には触れない。plutil があれば plist の構文も見る。
chezmoi・yq・python3・git が要る。age か age-keygen が無いと、本物の archive を作る case を手元では skip し、CI(`CI=true`)では fail にする。

## test-dev-tunnel.sh

別の Mac の開発 server を手元へ転送する `dev-tunnel` が、決めた port だけを localhost に転送し、自分の接続だけを閉じることを守る。
本物の ssh は使わず、test 用の ssh で動かす。chezmoi・yq・git・python3・perl が要る。

## test-agent-tools-usage-reader.sh

agent-tools が読む使用量の設定 file が、決められた key と値だけを持つ JSON として、personal にだけ配備されることを守る。
chezmoi・yq・jq が要る。

## test-git-hook-gates.sh

commit の gate が、agent-tools の配備が揃ったときだけ有効になり、配備か capability が無くなれば外れることを守る。
有効な間は、gate の失敗が実際の commit を止めることも、使い捨ての home で見る。chezmoi・yq・jq・git が要る。

## test-ssh.sh

managed の `~/.ssh/config` に machine 固有の host や鍵が入らず、1Password の agent が github.com だけに効くことを守る。
chezmoi・yq・git が要る。ssh が無ければ、`ssh -G` で実際の解決を見る case を skip する。

## test-agent-launch-guard.sh

`~/.zshrc` の `claude`・`codex`・`opencode` の関数が、起動してよい directory の外では起動を断ることを守る。
起動するときに引数と終了 status をそのまま渡すことと、`claude` に足す起動 flag と環境変数も守る。
stub で回し、実の CLI は起動しない。zsh が要る。

## test-gclone.sh

`gclone` が clone 先を規則どおりに決め、決められない owner や `~/src` の外、既存の directory では中断することを守る。
clone 先の解決だけを試し、clone はしない。zsh が要る。

## test-starship.sh

prompt の git identity の表示が Git の判断と一致し、`starship.toml` に identity の値が入らないことを守る。starship は起動しない。
git が要る。tomllib のある python3 が無いと、TOML の検査を手元では skip し、CI(`CI=true`)では fail にする。

## lib-policy.sh

他 script から source される共通 helper。
data file path、profile/module/capability 取得、出力 helper、command availability check、Git remote credential 検出(`git_remotes_with_credentials`。remote 名のみを出力し、URL 値は出力しない)、repo の外から見た git の設定(`git_config_state`: 全部読めたか、`git_path_setting`: path の key を unset / empty / path / other / error で返す。other は改行を含む値で、managed な path ではない。`git_config_outside_repo` と `git_config_in_file`: 答えを `git_config_rc` と `git_config_records` に入れる。doctor と preflight が共有、#767・#787)、program を期限で終わらせる `with_deadline`(#787)、global excludes の既定の場所(`git_default_excludes_file`。#248)を提供する。ほかに、BSD/GNU をまたぐ octal mode 取得(`file_mode`)、doctor / preflight が共有する policy ゲート(`run_policy_validation`)と標準 project roots 報告(`report_standard_project_roots`)、catalog source → package manager の対応表(`manager_present`。installer と catalog drift 報告の単一 source)を持つ。environmentKind の禁止の表を読む判定(違反の一覧 `profile_environment_kind_violations`、capability ごとの許可 `profile_grants_capability`、副作用のある入口での拒否 `require_environment_kind_limits`)もここにあり、validate-policy・install-packages・private-backup が共有する(#357)。

policy data(`.chezmoidata/*.yaml`)の読み取りは mikefarah/yq v4 で行う。`require_yq` が yq の存在と variant・版を検査し、満たさなければ fail closed する。yq を直接使う script と test の多くは、先に `require_yq` を呼ぶ(呼ぶ位置はそれぞれの code を見る)。`doctor.sh` / `preflight.sh` は、内部で先に実行する `validate-policy.sh` がこの検査をする。例外として catalog drift 報告(`report_catalog_drift`)は、yq を満たさないとき fail closed せず warn を出して skip する。profile / module / capability 名は `strenv()` 経由で渡し、yq 式へ展開しない。
