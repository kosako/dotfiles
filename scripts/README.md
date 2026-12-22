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

## 終了コード方針

```text
report-only warning: exit 0
policy violation: exit 1
script/runtime failure: exit 1
CLI usage error: exit 2
```

`[warn]` は現状報告または注意喚起であり、それだけでは失敗扱いにしない。
unknown profile / module / capability や capability enum の不正値は policy violation として fail closed する。
`doctor.sh` / `preflight.sh` は冒頭の policy validation が失敗した場合のみ exit 1 で、それ以外は warning があっても常に exit 0(report-only)。`doctor.sh` の未知 option(`--actions-only` 以外の `-` 始まり)と 2 つ目の profile(`--actions-only` の位置によらない)、`preflight.sh` の `-` 始まりの引数・2 つ目の引数だけは usage error として exit 2 で report を走らせない(#227 / #309。validate-policy の `-h` / `--all` などに素通しすると、その文字列を profile 名にした report が誤った clean で終わるため)。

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
通った直後に `policy_memo_preload` で modules と対象の profile を読み込む。commit された data では、yq の数は validate-policy
の personal で 16、work で 22、`--all` で 28、doctor の 1 回で 33、preflight の 1 回で 20 になる。

batch の式には yq 4.54.1 以降が要る(式の `if` / `elif` / `else` / `end` がこの版で入った)。それより古い v4 では batch が
すべて失敗して memo は空のままになり、すべての entry を今までどおり 1 つずつ読む。結果は同じで、速くならないだけ。CI は
4.54.1 に pin している。memo と yq の数を確かめる test の case は、古い yq では CI で fail し、手元では版を書いた `[info]` の
行を出して skip する(test-lib.sh の `yq_batch_ready`)。

## preflight.sh

導入前の危険検知を行う。確認する内容は次のとおり: system(arch・macOS version・Xcode Command Line Tools)、既存 home file(`~/.gitconfig` / `~/.npmrc`)、shell config の apply impact(`shell-extra` module が active な profile で `~/.zshenv` / `~/.zshrc` / `~/.zprofile` / `~/.config/starship.toml` が既にあれば apply が置換する warn と退避先の案内)、ssh config の apply impact(`ssh-1password` module が active な profile で `~/.ssh/config` が既にあれば apply が置換する warn。`~/.ssh/config.local` は存在のみで中身は読まない)、`~/.config` の権限(0700 でなければ apply が 0700 に変える warn)、既存 Git config(`~/.config/git/config`、context 別 identity file の有無、global identity の設定有無。値は表示しない)、global gitignore(`git-ignore` module が active な profile で `~/.config/git/ignore` が既にあれば apply が置換する warn — git は global excludes を 1 file しか読まないので host 固有 pattern は `.git/info/exclude` へ。`core.excludesFile` が global / system に設定済みなら managed file が読まれない warn、明示的に空なら「global excludes を読まない」warn。値は表示しない、#248)、herdr config の apply impact(`herdr-config` module が active な profile で `~/.config/herdr/config.toml` が既にあれば apply が置換する warn — herdr は config を 1 file しか読まず `.local` が無いので、host 固有の設定は managed file に入れる。中身は読まない、#261)、Lima override の apply impact(`otel-backend` module が active な profile で `~/.colima/_lima/_config/override.yaml` が既にあれば apply が置換する warn — Lima は override を 1 file だけ Colima のすべての VM に重ねる。中身は読まない、#658)、CI runner VM の apply impact(`ci-runner-vm` module が active な profile で `~/.colima/ci/colima.yaml` が既にあれば apply が置換する warn — Colima は profile ごとに 1 file しか読まない。中身は読まない、#656)、CI runner autostart の apply impact(`ci-runner-autostart` module が active な profile で `~/Library/LaunchAgents/local.dotfiles.ci-runner.plist` か `~/.config/dotfiles/ci-runner-autostart` が既にあれば apply が置換する warn — launchd は次の login から plist を読む。中身は読まない、#656)、private-backup auto の apply impact(`private-backup-auto` module が active な profile で `~/Library/LaunchAgents/local.dotfiles.private-backup.plist` か `~/.config/dotfiles/private-backup-auto` が既にあれば apply が置換する warn。launchd は次の login から plist を読み、置き場の file を人が書くまで backup は取らない。中身は読まない、#671)、Stream Deck heal の apply impact(`streamdeck-heal` module が active な profile で、plist か wrapper が既にあれば apply が置換する warn。中身は読まない、#720)、dev-tunnel の apply impact(`dev-tunnel` module が active な profile で `~/.local/bin/dev-tunnel` が既にあれば置換の warn。中身は読まず、実行もしない、#720)、agent-tools の残量の読み取り口の apply impact(`agent-tools-usage-reader` module が active な profile で `~/.config/agent-tools/usage-reader.json` が既にあれば apply が置換する warn — wrapper は 1 file しか読まず `.local` が無いので diff してから。中身は読まない、#301)、git hook gates の apply impact(`enableGitHookGates=true` の profile で agent-tools deploy の 4 script が揃っているか — 欠けていれば apply は commit gate を武装しない warn — と、global `core.hooksPath` が managed 以外に設定済みかどうか。値は表示しない。揃っているかは、武装の template と同じく、通常の file で持ち主の実行 bit を持つかで見る。stat が mode を読めなければ、武装するかは確かめられないと出し、その script を今の user が動かせなければ、apply の前に直すよう案内する。今の user が読めて実行できない script があれば、apply が武装して commit が止まる warn にする。#719)、必要 command(catalog に宣言された tool と、catalog 外の前提 git / brew / node / npm / corepack だけ。#259。corepack を同梱しない node(Node 25 以降)では、corepack が無くても install の案内つきの ok。`corepackMode=enable` では warn のまま。#500)、Homebrew、dotfiles root の存在と書き込み可否、標準 project root。
副作用は持たない。既存 file や command 不足の warning は report-only として exit 0 のままにする。

```sh
./scripts/preflight.sh personal
```

policy validation が失敗した場合は exit 1。

## doctor.sh

導入後または現状環境の健康診断を行う。section は出力順に次のとおり(最後に next actions の一覧。下記)。

report の行は端末に安全な形で出す(#335)。`lib-policy.sh` の report の helper(`ok` / `info` / `section` / `item` / `warn` /
`fail`)と next actions の一覧が、行全体を共通の `display_safe` に通すので、どこで組み立てた行でも、他の tool や repo の
出力・他人が付けた名前・この checkout の path に含まれる terminal の escape 列や bidi の制御で、表示を崩したり偽装したり
できない。`display_safe` は正しい UTF-8 の文字をそのまま残し、制御文字(C0・DEL・C1)、bidi の override / isolate
(U+202A〜U+202E・U+2066〜U+2069)、UTF-8 として不正な byte を `?` にする(byte 単位で locale に依らない。printable ASCII
だけの行はそのまま通り、ほかの行も printable ASCII の並びはまとめて写す。#695)。外部由来の値を読む箇所(agent-tools の `status.sh`・usage reader の理由・herdr の状態・git /
chezmoi / corepack / npm の版・npm の設定値・`go env`・`core.excludesFile`、repo の dir と git remote、OpenCode の plugin と
Codex の rules の file 名、backup の marker の欄、Codex の project の key、catalog drift が manager から読む名前と
`npm root -g`)でも明示的に通し、目印にしている(冪等なので二重でも結果は同じ)。文字列の中身(指示文など)は text の
まま出る(読む側は data として扱う)。外部の command の stderr はこの helper を通らないので、doctor が直接呼ぶ command
では捨てる。他の tool の出力を awk / cut / grep で切り出すときも C locale で走らせ、stderr を捨てる(UTF-8 locale では
不正な byte を入力ごと引用した診断を出すため)。next actions の手順に出す path は `shell_quote_safe`(C locale の `printf %q`)で引用する。ASCII だけの引用に
なり、貼り付ければ元の path に戻る(UTF-8 locale の bash 3.2 の `%q` は一部の byte を生のまま残すため)。期限付きの probe
(`bounded_probe`)の終了状態の行は呼び出しごとの nonce を持ち、probe した command が自分で出した行が終了状態として
読まれることはない。

- doctor profile / policy / modules / capabilities: 対象 profile を表示し、policy validation を実行する(失敗時は exit 1)。続けて environmentKind、profile の module、capability の値を列挙する。
- chezmoi: chezmoi の version と source directory。
- Git: `user.useConfigOnly` / `transfer.credentialsInUrl` に加えて、次の 3 つを見る。
  - Git signing: `enableGitSigning` の SSH 署名 mechanism が managed か、capability true で module inactive の dangling か。managed のときは、配備した `~/.config/git/signing.gitconfig` の `gpg.ssh.program`(書かれたままの値で読む。`~` で始まる値は、git 2.51 より前の git が展開せずに走らせるので、確かめずに warn)が実行できる file かも見る(#621。1Password の app は software catalog が入れないため。signer は実行しない)。実行できる file なら path を出して ok、無ければ署名を求める commit / tag が失敗する旨の warn、実行の bit が無い file や dir も warn、入れない dir の下は不在とせず未確認の warn。key が無いか絶対 path でなければ未確認の warn、file が無ければ `chezmoi apply` の action。context の local file や repo の設定が別の signer を指していても辿らない。
  - GitHub の HTTPS の credential helper(#492): `enableGhCredentialHelper` が true で `gh-credential-helper` module が active なら、managed な `~/.config/git/gh-credential.gitconfig` が在り、git と同じく system と global の entry(`--includes` 付き。macOS の Command Line Tools の gitconfig も含め、repo の設定は読まない)を設定の順に辿って helper の list を作り(空の値で空にする)、最初に聞かれる helper がその file の helper か、その gh が今も実行できるか(値は出さない。消えていれば `chezmoi apply` の action。path・user・wildcard を含む github.com の section が helper を持てば、確かめられないとして warn。後ろの reset で無効になる section は数えない。値の無い `helper` は、照合できない section にあっても git が error で止まるので warn。protocol を明示した URL は https だけを数え、protocol を省いた `github.com` は https と同じに、host を省いた `https://` は一般の section と同じに数える。host を省いて path だけを持つ URL は確かめられない側に入れ、443 以外の port の URL は数えない。repo の外から見た machine 全体の設定の近似で、context の local file(includeIf gitdir)は辿らないことを item の 1 行で示す)。file が無いときは、doctor の PATH に gh があれば action(`chezmoi apply`)、無いか引用の要る path なら warn(system の helper のまま)。capability true で module inactive なら dangling の warn。false のときに file が残っていれば、無条件の include が gh を効かせ続けるので action(module が active なら `chezmoi apply`、別の profile の残りなら手で消す)。
  - global gitignore: `git-ignore` module が active な profile で managed `~/.config/git/ignore` の presence、git が実際に読む excludes path との一致 — `core.excludesFile` は global が system に勝ち、`GIT_CONFIG_NOSYSTEM` なら system を飛ばす。明示的に空なら「global excludes を読まない」、config が読めなければ「不明」で、どちらも ok にしない。無ければ XDG 既定(末尾の `/` はすべて落とし、`-ef` でも同じ file と判定する、#309)— と、`.agent-packets/`、`.agent-session-progress/` と `**/.claude/settings.local.json` の pattern 行の drift。行の exact 一致で見る — `git check-ignore` は repository を要し doctor は何も作らない(#248)。
- git hook gates(report-only): `enableGitHookGates` が true で module が active なら、modules.yaml が宣言する shim(`~/.config/git-hook-gates/hooks/` の 23 本。#361)がすべて実行可能に置かれているか(欠けたものを 1 本ずつ warn し、そろっていれば 1 行の ok)、global `core.hooksPath`(`--includes` 付きで読む)が managed shim directory を指すか(別の値なら値は出さずに warn)、agent-tools deploy 4 本(dispatcher + gate 3 本)が揃っているかを report する。揃っているかは武装の template と同じ条件(通常の file で持ち主の実行 bit を持つ。`lib-policy.sh` の `git_hook_gate_script_armable`)で見る。揃っていても今の user が読めて実行できない script があれば(interpreter が本体を読むので `-r` も要る)、配線済みなら commit が止まる warn、配線前なら apply が武装して commit が止まる warn にする(#719)。このときは、持ち主と mode を直す action(`ls -l` と `ls -lL`)を、next actions の先頭に出す。ほかの action が案内する `chezmoi apply` より先に並べるため。stat が mode を読めないときは、武装するかを確かめられないと出し、DISARMS や「武装しない」とは出さない。そのときも、今の user が動かせない script があれば、直す action を先頭に出す。逆に、持ち主の実行 bit が無くても 4 本とも今の user が読めて実行できるなら、commit が止まるとは出さない。配線済みなら次の apply で武装が外れる warn、配線前なら apply が武装しない warn にする。置かれた shim は、中身が `#!/bin/sh`・comment・dispatcher を exec する行 1 つだけの形かも見る(#615、#646)。形の違う shim は、hook を入れる tool による上書きか、手での書き換えとみなす。stage を挙げた 1 つの action で、`chezmoi apply` で戻す手順と、tool の hook を repo の `.git/hooks` に入れ直す案内を出す。中身は出さない。読めない shim は、上書きと断定せずに warn にする。上書きか読めない shim があれば、そろった ok は出さない。配線済み(`core.hooksPath` が managed shim directory を指し、commit のたびに走る pre-commit・prepare-commit-msg・commit-msg の shim のどれかが managed のまま。ほかの shim の欠けや上書きには左右されない)なのに deploy が欠けていれば commit が fail-closed で止まる旨を warn し、`core.hooksPath` が未設定なら action。capability true で module inactive なら dangling として warn。capability=false で宣言されたどれかの shim / hooksPath が残っていれば action(lingering)。git-hook-gates module が active な profile では apply で除去する手順、module が非 active な profile(profile 切替後の残置。#201)では apply が触れないので、残っている file を `rm -i` で消す手順と、`core.hooksPath` が managed shim directory を指さなくなったかの確認(まだ指すなら表示された設定元の行を消す)を出す(managed file が無く `core.hooksPath` だけが残るときは設定元を探す手順。#258)。repo-local `core.hooksPath` で外れ、`--no-verify` は prepare-commit-msg の identity の検査を除いて gate を飛ばし、`git am` と apply backend の rebase ではどの gate も走らない best-effort である旨も表示する(#196 / #239 / #431。詳細は `docs/git-hook-gates.md`)。
- Git identity contexts: `git-profile` module が active な profile では、managed な identity reset `~/.config/git-profile/identity-reset.gitconfig` の presence を見る — 中身は見ない。無ければ、context file の無い非 personal repo で personal pattern に一致する remote が personal identity を継承して commit 拒否にならないので、`mkdir -p ~/.config` → `chezmoi apply`(dir と file)を action にする(#241)。各 context の identity file が存在するか、意図的に未設定かも見る。存在する file は `user.name` / `user.email` の有無だけを見て partial を action 化し、値の無い key(`=` なし。git が identity 全体を拒否する)は別の action、git が parse できない file は warn — 値は出さない。partial は managed な identity reset が塞げない唯一の状態なので doctor が主な検出手段になる(#202)。
- Git remote URLs: credential らしき userinfo の有無。url と pushurl を見る。URL の値は表示しない。root を開けない(root 自身や親 dir の permission denied、symlink loop など。存在しないと確かめられた root だけ skip する)、repo の探索(find。root 自身が symlink なら link 先を辿る)や remote 設定の読み取り(`git config`)に失敗した root / repo は名指しで INCOMPLETE として warn し、clean の ok は出さない。`scanned repositories` は読めた repo だけを数える(#359)。
- npm hardening / Corepack: 検査内容は下記の docs に従う。
- software catalog(report-only): catalog 宣言 vs 実機の brew/npm/go/mas。declared-missing / undeclared-sprawl / source-mismatch を report-only で表示。
- runtime and shell: mise(`enableRuntimeManagement`)・direnv(`enableDirenv`)・zsh・starship の有無。mise を管理する profile では `go install` の行き先(`go env GOBIN`、空なら GOPATH の先頭の `bin`)が `~/go/bin` かを確かめ、違えば action(mise config の apply と、古い GOBIN を持たない新しい shell。installer は同じ行き先で導入済みを判定するので、usage reader の installer の案内より前に出る。#305)、PATH に `~/go/bin` が無ければ info。
- 1Password: `allowSecretsAccess=true` のとき `op` が PATH にあるか。`op` は実行せず、sign-in は確かめない(確かめていないことを ok の行に書く)。`op` の command は 1Password のアプリのデータに触れるので、agent が doctor を走らせるたびに macOS の許可の画面が出ていた(#662)。
- SSH (1Password agent): `enable1PasswordSSH` の managed `~/.ssh/config` が active か dangling か。
- private-backup(report-only): public baseline の各 target の存在と、marker からのバックアップ有無・最終日時と、捕捉が完全かどうか(`capture: complete`。#242 以前の marker は `unknown`)を表示する。`capture_incomplete=true` なら warn とし、読めない entry を直してから再 backup する手順を next actions に出す(#242)。backup 未実行は allowSecretsAccess=true の profile でのみ warn — false の profile は backup 実行自体を拒否する設計なので中立表示(#174)。local 補足は **存在のみ**で中身・件数は出さない。アーカイブや captured file の中身は読まない。
- private-backup auto(report-only): `private-backup-auto` module が active な profile で、managed の plist `~/Library/LaunchAgents/local.dotfiles.private-backup.plist` と wrapper `~/.config/dotfiles/private-backup-auto` の presence(無い・wrapper が実行できなければ `chezmoi apply` の action で、job は問い合わせない)、置き場の file `~/.config/dotfiles/private-backup-auto.local` の有無と形(無ければ「未設定」の item。1 行の絶対 path でなければ warn。path は出さず、置き場には触れない)、wrapper の記録 `~/.local/state/dotfiles/private-backup-auto.json`(前回の run の結果、前回の完全な自動の backup からの日数、job が数え始めの日時から数えた archive の数。失敗・不完全・不明・途中(`started`)の run、置き場の file がある間の 14 日を超えた古さ、完全な backup がまだ無いこと、読めない記録は warn。値は wrapper と同じ規則で、全 field の JSON の型と形と、値どうしの一致(日時と epoch、結果ごとの exit・archive・pending の組み合わせ)を確かめ、制御文字のある field と symlink の記録は読めない記録として扱い、合わない記録は 1 行の warn にして、値を結果としては出さない)、2 つの file があれば `launchctl print gui/<uid>/local.dotfiles.private-backup` で job の状態(読み込まれていれば ok。run の合間の not running が正常。exit 113 は次の login で読む item)。module の無い profile に plist が残っていれば bootout と rm の action(#671)。
- managed-path orphans: managed-by header があるのに現 profile で管理対象でない file。profile 切替の残骸検出。宣言済み **file** path のみ検査し、その祖先の directory(allowlist が親として通すだけ、#207)の下には再帰しない — セッションログ等の header 引用を偽 orphan にしない(#174)。launchd の 3 module の plist は、それぞれの節が bootout と `rm -i` の action を出すので、ここでは action にせず item にする。削除の手順が 2 回出て、bootout より前に並ぶのを避けるため(PR #731 の Codex の review)。
- managed drift(report-only): `chezmoi status` の乖離を report-only で warn。`chezmoi status` が失敗したとき、chezmoi の config が無ければ未初期化の item、あれば config / template の error(apply も壊れている)として `chezmoi status` を示す action(#309)。config があり `TMPDIR`(空なら `/tmp`)が書ける dir でないときは、chezmoi が modify script をそこに書いてから走らせるので、`TMPDIR`(か `scriptTempDir`)も原因に挙げる action にする(#446。dir の mode を見るだけで何も書かない)。enforce profile では `~/.npmrc` の `_authToken` 行の有無をキー名のみで scan — 値は読まない・出さない — と managed-by header の有無も報告(#148)。
- AI policy: `enableAiPolicy` / `enableAiTools` の現状。codex-settings が active な profile では Codex 権限面も監視 — managed rules baseline の presence と、**外向き/昇格 probe(push・PR/issue/comment 作成・release・sudo・auth login・clone・curl 等)と、認証情報の表示・secret の読み出しの probe(gh token の表示・env の一覧・keychain の password・1Password の CLI。#334。AWS の認証情報の表示 2 本、#639)の固定リストを `codex execpolicy check` で live rules に評価**し auto-allow を warn。probe には Codex が読む rules dir の `*.rules` をすべて渡し(Codex は `default.rules` だけでなく通常 file の `*.rules` を全部読む。symlink と `default.rules.bak.<日付>` は読まない)、baseline 以外の rules file は管理外として名前だけ warn する(#316。見るのは user layer だけで、trusted な project の `.codex/rules/` は対象外)(行 grep は blanket prefix・複数行 rule・decision 省略の既定 allow を見逃し、rule 行 echo は任意文字列由来の secret を漏らしうるため不採用 — doctor は rules file を読まず path を codex に渡すだけ・echo するのは自前の probe 文字列のみ。codex CLI 不在時は skip を明示)、`config.toml` の `[projects]` trust は yq の TOML parser で読み、`trust_level = "trusted"` の project の **key(path)だけ**を取り出す(設定値は出さない・yq の error も捨てる、#148 と同じキー名限定規律)。trusted な home root と実在しない path の残骸を warn(#139)。正当な書き方は TOML の意味どおりに数え、TOML として読めない・projects が文字列や配列・trusted な key が空か制御文字を含む、のときは INCOMPLETE(0 件とは言わない、#292 / #309)。claude-settings が active な profile では Claude の project 級の allow の堆積も監視する(#334): 承認の「次から聞かない」で project の `.claude/settings.local.json` に溜まる allow rule(と `.claude/settings.json` の allow)を、標準の project root(`~/src/{personal,work,client,sandbox,agent}`)直下の repo と、work と client では配置の規約どおり org(client)の 1 段下に置いた repo(`~/src/work/<org>/<repo>`・`~/src/client/<client>/<repo>`。#445)と、HOME の下にあるときのこの repo について読み(work と client の直下の dir は、規約の外に置いた repo として読み、org として 1 段下も一覧する。その dir 自身の `.claude` と `.git` は repo として読まない。同じ dir は 1 回だけ。`.` で始まる名前の repo も含む。検索・一覧できない root と、一覧できない work と client の直下の dir は空ではなく読めない扱い)、外向きの probe(Codex と同じ 30 本。secret の読み出しは floor の deny / ask が allow に勝つので含めない)に Claude Code(2.1.293)の分類どおりに当てる。rule は JSON の文字列ごとに読む(NUL 区切り。改行を含む rule も 1 つの rule のまま)。読むのは 1 回(`yq eval-all`)で、JSON の文書がちょうど 1 つで、同じ object の中で key が重ならないこと(yq は最初の、`JSON.parse` は最後の値を採るため)を求め、評価が最後まで成功したときだけ yq が出す終端の印が無ければ読めなかった扱いにする。中身は先に `\(` `\)` `\\` を戻し、末尾が `:*` で前が空でなく行末の文字(改行・CR・U+2028・U+2029)を含まなければ旧式の prefix(引数なしにも一致、空白の連続は 1 つ、prefix の中の `*` は展開されないのでその rule は一致しない)、`*` を含めば wildcard(前後を JavaScript の `trim()` と同じ文字の集合で locale に依らず落とし(NBSP・BOM などを含む)、rule と command の両方で空白と tab の連続を 1 つの空白に読む。`*` は空白を含む任意の文字列、`\*` は文字の `*`、`/**/` は 0 個以上の dir、唯一の wildcard が末尾の ` *` なら引数なしにも一致)、それ以外は書かれたとおりの完全一致。`Bash` / `Bash()` / `Bash(*)` は全部に一致し、閉じ括弧が escape された rule は Claude Code と同じく無効として飛ばす。live の `~/.claude/settings.json` と、その project 自身の 2 つの file の deny / ask が止める probe は除き(どの file にあっても deny / ask は allow に勝つ)、残りを file ごとに action(先頭 5 本の名前と残りの件数。rule は token を含みうるので出さない)。JSON として読めない file(permissions が object でない、list が配列でないものを含む)と、確かめた不在でないもの(`.claude` が権限などで開けない、設定の path が通常の file でない。cd の errno で見分ける)は item で、1 つでもあれば ok にしない(読めた file に問題が無くても「clean ではない」と item で言う)。live の floor が読めないときも item。clone の中の clone のような深い checkout は見ない(読むのは root の直下までで、work と client では直下の dir の 1 段下まで。そのため規約の外に work と client の直下に置いた repo では、その中の 1 段下の dir も repo として読む)。
- Claude launch baseline(report-only、#539 / #625): profile の基準 (`model` と `effort`) と、`~/.config/dotfiles/claude-launch-baseline` が基準と一致するか、live settings の `model` / `effortLevel` との違いだけを報告する。他の key や live の値は表示しない。基準の無い profile では file の有無だけを見る (下の「Claude launch baseline」の test の説明)。
- CLI checked versions(report-only、#566): `claude` と `codex` の版を、`.chezmoidata/cli-checked-versions.yaml` に記録した確かめた版と並べる。版の違いは不具合ではないので、item だけを出す (判定は `lib-policy.sh` の `cli_checked_version_state`。test は `test-cli-checked-versions.sh`)。
- agent launch guard(report-only、#491): `shell-extra` module が active な profile で、deploy された `~/.zshrc` に guard の block が 1 組あるかを見る(無い、marker が 1 組でない、end が begin より前のときは `chezmoi apply ~/.zshrc` の action。順序を見ないと、抽出が file の末尾まで続き、`~/.zshrc` の残りを実行してしまう。`~/.zshrc` が無ければ item)。在れば block の `_agent_launch_allowed` を `zsh -f` で動かし(startup file は読まない。`bounded_probe`)、HOME と在る `~/Downloads`・`~/Desktop` を断るかを確かめる。どれかを通すと warn、root の file に使える root が無ければ warn、probe が失敗するか形の違う答えなら「確かめられない」の warn(判定の status が 0 と 1 以外のときも)。guard の 3 つの関数か、guard を呼ぶ 3 つの wrapper のどれかが無ければ、block が無いときと同じ `chezmoi apply ~/.zshrc` の action。root の file は doctor 自身では読まず、出すのは root の出どころと数だけ(root の path は出さない)。対話の zsh だけに効き、`command claude` と script の `codex exec` は通らないことを item で示す。
- OpenCode(report-only): `opencode` の presence、`opencode-settings` module が active な profile では managed な permission 床 `~/.config/opencode/opencode.json` の presence — 無ければ apply 手順の action、非 active なら not managed。credential store `~/.local/share/opencode/auth.json` は**存在のみ**で中身も provider 名も読まない(#234)。agent-tools の plugin(`plugins/personal-*.js`)は静的に、global の plugins dir にあるかと、`personal-agent-tools` の init(OpenCode の既存の log の目印の行で「確認できた / 未確認(理由つき)」。いちばん新しい目印の build_id が配置中の marker と一致するときだけ確認できた。過去の起動の証拠で、直近の起動の成功ではない。log の行は出さない。#311)と、二重読込(`.ts` / `.mjs` の併置・単数形 `plugin/` dir・OpenCode が読む設定 — managed の床と `OPENCODE_CONFIG` の指す file — の `plugin` 欄に同じ名前。読まれていない `opencode.local.json` だけなら注記)を報告する — OpenCode は起動しない(`opencode debug config` でさえ DB に書き込むため)、設定ファイルは `plugin` 欄だけを読み表示しない。`opencode.local.json` があるのに `OPENCODE_CONFIG` が未設定 / 別 file を指す場合も報告する(未設定のときは `~/.zshrc.local` に `OPENCODE_CONFIG` という文字列があるかだけを見て、あれば非対話 shell 由来として中立表示。中身は表示しない。#263)。この section の末尾に enforceAiSandbox(sandbox ブロックと human-legit write gate の live state)の行も出る。
- Claude MCP exposure(report-only): `gateUnusedClaudeMcp` の deny(claude.ai の Gmail / Google Calendar / Google Drive / Claude Docs / Notion の connector と、利用の無いかまれな Notion の書込 tool)の wired 状態。live の file は読まない(#341)。
- tool call record hook(report-only): `enableToolCallRecordHook` の登録(SessionStart と PreToolUse / PostToolUse / PostToolUseFailure / PermissionDenied / PermissionRequest に `personal-tool-call-record-hook`)の wired 状態。live の file は読まない(#353)。
- 日本語の答えの guard(report-only): `enableJaReplyGuardHook` の登録(Stop に `personal-ja-reply-guard`)の wired 状態と、配備された body の有無。live の file は読まない(#497)。
- Bridge One の hook(report-only): `enableBridgeOneHook` の登録(PermissionRequest に Bridge One の起動用の script)の wired 状態と、配備された起動用の script が実行できる file かどうか。無ければ warn(承認は端末に戻るので fail にしない)。決定を返す hook を手で足さない旨の注記も出す。managed な live の file は読まない(#508)。work(claude-settings を持たない)で on のときは dangling とせず、管理外の `~/.claude/settings.json` の PermissionRequest の command に起動用の script の path が何回現れるかだけを読み(0 は未登録の warn、1 は ok、2 以上は 1 つにする warn、読めない・厳密な JSON の object 1 つでない (jq で読む。jq が無い・失敗するときも)・不在を確かめられない (親の dir に入れない) ときは未確認の warn)、起動用の script の有無と、決定は Mac の中からだけという制限は Bridge One の側が守る旨を出す(#512)。
- 運用 instruction の更新の知らせ(report-only): `enableInstructionUpdateNoticeHook` の登録(SessionStart と UserPromptSubmit に `personal-instruction-update-notice`)の wired 状態と、配備された body が実行できる file かどうか。見るのは配備した運用 instruction だけという注記も出す。live の file は読まない(#547)。
- Claude Code telemetry(report-only、#556): `enableClaudeTelemetry=true` では送り先の local file の有無を報告する。
  false では、管理外も含めて live の `~/.claude/settings.json` に `"CLAUDE_CODE_ENABLE_TELEMETRY"` が残っているかを
  固定文字列で探す。JSON の解釈や値の判定はせず、値は表示しない。残っていれば action にし、`--actions-only` にも出す。
  `claude-settings` module が active なら `chezmoi apply` を案内する。
  inactive なら、telemetry の 6 つの env を手で消し、ほかの設定を残す手順を出す([claude-settings](../docs/claude-settings.md) の telemetry の表)。
  通常の file でない、読めない、親の directory を辿れず存在を確かめられない場合は warn にする。
  残置や未確認があれば `not active` の ok は出さない。
- Claude Code local allow(report-only、#538): `~/.config/dotfiles/claude-permissions-allow.local` の有無と、規則の行の数だけを報告する (規則は表示しない)。通常の file でない・読めないときと、親の directory に入れず有無を確かめられないときは warn。`claude-settings` が inactive な profile では、managed の設定が読まないことを出す。file があれば、使われていないことも item で出す。
- GitHub injection guard(report-only): secret floor は managed settings.json の常時 deny 宣言として報告(live の状態は managed drift を参照)、`gateGitHubMcp` の MCP deny の wired 状態、`enableGitHubIsolatedReader` の PreToolUse hook 登録の wired 状態と hook body の presence — body は agent-tools 配布なので存在のみを contents-blind で見る(#137)。`enableGitHubIsolatedReader=false` でも live の `~/.claude/settings.json` / `~/.codex/hooks.json` に登録が残っていれば、file ごとに action にする(下の quality loop hooks と同じ検査。#201)。
- quality loop hooks(report-only): `enableQualityLoopHooks` の PostToolUse / Stop hook 登録を両 home で wired 状態と body presence で report し、check 宣言 `~/.config/agent-tools/checks.local.json` は **presence のみ**を見る — hook が実行する command を列挙する file なので中身は読まない(#199)。capability=false でも live の `~/.claude/settings.json` / `~/.codex/hooks.json` に登録が残っていれば(apply 前の flip、または profile 切替の残置)、file ごとに action にする(`--actions-only` にも出る)。body の path (品質ループは PostToolUse と Stop の 2 本のどちらか) を固定文字列で探すだけで、中身は出さない。その profile が file を管理していれば(settings module が active)`chezmoi apply` を、管理していなければ hook の項目か file を手で消す手順(file を消したら herdr の登録を入れ直す)を出す。在るのに通常の file でない(FIFO なら読むと止まる)、または読めない file は、登録を確かめられないので warn にし、not-wired の ok は出さない(#200 / #201)。親の dir を辿れず在るかを確かめられない file も同じ(不在とするのは、親に入れてそこに file が無いときと、親が無い・dir でないと cd の errno で確かめたときだけ。#439)。
- herdr integration(report-only): `enableHerdrIntegration` の SessionStart hook 登録を両 home で wired 状態と herdr 配置 body の presence で report し、herdr が PATH にあれば `herdr integration status` の currency(current / outdated / needs repair)も出す — body header を読むだけで server 不要。5 秒の期限付きで実行し exit 0 のときだけ採用、不在・失敗・hang は「未確認」と明示して doctor を止めない(一時ファイル不使用・stdin `/dev/null`・期限到達と中断時は probe の process tree ごと回収。各 process を止めてから子を辿る `kill_tree`(`lib-policy.sh`)で、辿っている間に増える子も残さない、#423。doctor 共通の `bounded_probe` helper、#231)。capability=false は宣言上の状態として報告し、herdr 自身の見え方を module の active / inactive に応じた所有者説明つきで添える(#225)。OpenCode が入っていれば、herdr から見た OpenCode integration の状態も中立に表示する(plugin は herdr の installer が置き、dotfiles に登録の役割は無い。#263)。
- herdr config(report-only): `herdr-config` module が active な profile で managed `~/.config/herdr/config.toml` の presence(無ければ `mkdir -p ~/.config` → `chezmoi apply` の action)、doctor を実行した環境の `HERDR_CONFIG_PATH` / `XDG_CONFIG_HOME` が別の file を指していないか(herdr は設定されていれば空でも採用する。同じ綴りか、両方あれば `-ef` で同じ file と判定。presence とは独立に warn し、欠損時の action は読み先がずれていれば「既定値で動く」と断定しない。ずれていれば検証もしない)、herdr が PATH にあれば `herdr config check` の結果(`bounded_probe` の期限付き。exit 0 なら ok、それ以外は action — parse error のとき herdr は黙って全部既定値で動くため。答えが無ければ「未確認」)。herdr の出力は表示しない。module 非 active は not managed(#261)。
- otel backend(report-only): `otel-backend` module が active な profile で managed `~/.config/otel-lgtm/compose.yaml` の presence(無ければ `mkdir -p ~/.config` → `chezmoi apply` の action で、ほかは見ない)。file があれば、実行時の状態を読むだけで確かめる(`docker ps`・`docker inspect`(image と port、環境変数の 2 回)・`colima ssh -- mount` を `bounded_probe` の期限付きで実行): docker が PATH に無い → 未確認の item / daemon に届かない → 保管の directory の `mkdir -p` → `chmod 700` → 2 つの mount の `colima start --mount <設定> --mount <保管>:w --ssh-config=false` の action で、ほかは見ない / container が無い・running でない → `docker-compose -f <file> up -d` の action(image と port は見ず、mount と常駐の登録は見る)/ image が定義の固定と違う → action / 定義の `environment` の変数が container の環境変数に同じ値で無い → 名前だけを並べた action(`OTELCOL_EXTRA_ARGS` なら保管が読めない形になりうることも書く。答えが取れない・定義が 1 行の文字列の map でない → 未確認。#527)/ `127.0.0.1` 以外に公開した port がある → action、公開が 0 → warn(port の JSON は、Bridge One の確認と同じ方法で strict な 1 つの object と読めたときだけ使う)/ VM の host の share が設定(ro)と保管(rw)の 2 つだけ → ok、ほかの share・設定が rw・保管が ro・2 つのどちらかが無い → それを全部並べた 1 つの action(`colima stop` と上の 3 つの手順)、形の読めない share の行 → 未確認 / Colima の login の常駐の登録 → どちらでも item / Lima の override の効き目(#676。definition が無くても見る): Colima の VM の instance(`~/.colima/_lima/colima*`)が無い → item で何も実行しない、directory を一覧できない・directory でない → 未確認の warn で何も実行しない、ある → `lsof -nP -Fpcn -iTCP -sTCP:LISTEN` で host の TCP の待ち受けを全部読み(`bounded_probe`。lsof は「無い」と「失敗」をどちらも exit 1 で返すので、port で絞らない)、`limactl` が 53 番で待ち受けていれば action(instance の `ha.pid` で VM を名指しし、起動し直す手順を添える。default の VM は brew services の登録があれば `brew services stop colima` → `colima stop` → `brew services start colima`、無ければ `colima stop` → `colima start`。`colima-ci` は、CI の runner の自動起動の plist があれば `launchctl bootout` → `colima stop --profile ci` → `launchctl bootstrap`(wrapper が VM を起こす。走っている job は切れるので、runner が空いているときに)、無ければ `--profile ci` と `--save-config=false`。名指しできなければ `colima list`。override の file が無ければ先に `chezmoi apply`)、待ち受けていなければ ok、exit 0 でない・何も一覧しない・読めない行・一覧の形(process ごとに pid、空でない command 1 つ、descriptor と name の組 1 つ以上)から外れた記録がある → 未確認。判定は `lib-policy.sh` の `lima_instance_presence`・`lima_dns_forward_state`・`report_lima_dns_forward` / 保管の directory が無い → `mkdir -p` と `chmod 700` の action、0700 でない → `chmod 700` の action、一覧できない → 未確認、file が無い → item、ある → 数・大きさ・最後に書いた時刻の item(中身は読まない。`du` が失敗したら大きさは未確認。数えるのは `*.jsonl.zst`(回した `*.jsonl-*.zst` も)と、#527 より前の `*.jsonl`・`*.jsonl.gz` で、前の 2 つは数を分けて出す。zstd の file は先頭の 4 byte だけを読み、zstd の frame の magic で始まらない file → 名前を並べた action(`stop` → `mkdir -p <保管>/unreadable` → file ごとの `mv` → `up -d`。#529)、4 byte に満たない file は判定しない、読めない file → 未確認)。`docker-compose up` を手順に持つ action は section の最後に出す(mount と権限の手順が先に並ぶ)。答えが取れない・読めないときは「未確認」で、ok にしない。非 active profile では「not managed」の ok で、何も実行しない(#514 / #517)。
- CI runner VM(report-only): `ci-runner-vm` module が active な profile で managed `~/.colima/ci/colima.yaml` の presence(無ければ `mkdir -p ~/.colima` → `chezmoi apply` の action で、ほかは見ない)。file があれば、`colima list --json` で profile `ci` の状態を読み、未作成・停止は item、ほかの状態は warn。動いている VM では、`colima ssh --profile ci --` で mount の一覧(virtiofs・9p・sshfs の行が 1 つでもあれば、stop → apply → `--save-config=false` の start の action。apply には自動起動の wrapper も含める。自動起動の job が登録されていれば、bootout → stop → apply → bootstrap にする。plist があって `launchctl print` が 113 なら、人が止めた job なので起こさない。ほかの答えなら、`launchctl print` で状態を見る step だけを出す。root の file system の行が無ければ未確認)、default route(ちょうど 1 つでなければ未確認)、`sudo -n nft list table inet dotfiles_ci_guard`(file の script が書く table と行ごとに同じで、落とす address が今の gateway でなければ同じ action)、VM の中から名前を引けるか(`github.com` を引ければ ok、VM の dnsmasq だけが答える `colima.internal` しか引けなければ warn、どちらも引けなければ同じ action。#710)を読む。値は出さず、読めないときは未確認で ok にしない(#656)。
- CI runner autostart(report-only): `ci-runner-autostart` module が active な profile で、managed の plist `~/Library/LaunchAgents/local.dotfiles.ci-runner.plist` と wrapper `~/.config/dotfiles/ci-runner-autostart` の presence(無い・wrapper が実行できなければ `chezmoi apply` の action で、job は問い合わせない)、ci-runner-vm module が無ければ warn、runner の本体(`~/.claude/agent-tools/scripts/personal-ci-runner`)が無ければ warn、runner の設定 `~/.config/agent-tools/ci-runner.json` の presence(無ければ item、regular file でない・dir を辿れなければ warn。中身は読まない)。2 つの file があれば `launchctl print gui/<uid>/local.dotfiles.ci-runner` で job の状態を読み、running は ok、exit 113 は item(次の login で読む。今すぐなら bootstrap)、loaded で running でなければ warn(最後の exit code と log の場所)、ほかの失敗・答えない・state の行が無ければ未確認。module の無い profile に plist が残っていれば bootout と `rm -i` の action(#656)。
- Codex managed requirements(report-only): `codex-requirements` module が active な profile で、人が sudo で置く `/etc/codex/requirements.toml` と置き場の directory の種類・持ち主(root)・mode(group と other が書けない)と、repo の `system/codex/requirements.toml` との byte の一致(中身は出さない)。比べるのは link でない通常の file と directory のときだけで、`cmp` の終了の値 1 だけを「違う」、2 は未確認にする。無い・違うときは install の action(path は引用して出す)、root の持ち物でない・書けるときは chown と chmod の action、file でないときは warn、確かめられないときは未確認の warn。module の無い profile では、file があれば「Codex は読み続ける」の item(#641)。
- Stream Deck heal(report-only、#653): `streamdeck-heal` module が active な profile で、人が `streamdeck-heal-build.sh` で組み立てた
  `~/.local/libexec/dotfiles/streamdeck-reenum` と、その隣の元のコードの sha256 の記録を見る(道具は走らせない)。無い → 組み立ての手順を
  添えた item(組み立ては人の明示の手順なので、warn にしない)、記録が repo の `system/streamdeck-heal/reenum.c` の sha256 と一致する
  通常の実行 file → ok、違う → 組み立て直す action、link・directory・実行の bit の無い file・記録が無い・読めない・sha256 の形でない
  → 組み立て直す action、repo の元のコードを読めない・道具の有無を確かめられない → 未確認。非 active profile では「not managed」の
  item。判定は `lib-policy.sh` の `streamdeck_heal_tool_state` と `report_streamdeck_heal_tool`。続けて、managed な plist と wrapper の
  有無(無ければ `chezmoi apply` の action)、job の読み込み(`launchctl print` を `bounded_probe` で。読み込まれていれば状態と最後の
  exit の値の ok、0 以外の exit → warn、state の行が無い → 未確認、113 → 次の login で読む旨と bootstrap の手順の item、それ以外 → 未確認)、wrapper の止めの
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
  無ければ `mkdir -p ~/.config` → `chezmoi apply` の action、指す先の無い symlink なら無いときと同じ扱いの action
  (wrapper は exit 3 = 読み取り口なしにする)、regular file でなければ action。regular file なら、契約に合うかは
  wrapper が判定する(#303): `enableAgentToolsStatus=true` の opt-in の下でだけ、配備済みの
  `~/.claude/agent-tools/scripts/personal-usage-reader` の `--help` の 1 行目に `[--check]` があることを確かめてから
  `--check` を `XDG_CONFIG_HOME` を外して(= managed file に対して)`bounded_probe` で呼ぶ。exit 0 → ok、
  exit 2 → wrapper の理由の 1 行(`display_safe` を通す)を添えた action(手順は `chezmoi apply` と、理由が実行ファイルなら
  tacho の導入 `install-packages.sh`。読み先がずれていれば「ずれを直すまで効かない」と書く)、exit 3(有無の確認の
  後に消えた)→ 無いときと同じ手順の action、それ以外の exit・期限切れ → 未確認の warn。opt-in なし → 未確認の item、wrapper の未配備・`--check` 非対応の旧版 → 未確認で
  agent-tools の sync を示す action、`--help` が失敗する(起動できない wrapper もありうる)→ 未確認の warn。設定の値は表示しない。非 active な profile では手置きの file を中立に表示する(#301)。
- agent-tools(report-only): `~/src/agent/agent-tools`(既定。`AGENT_TOOLS` env で override 可)の presence を表示し(不在は `enableAgentToolsStatus=true` の profile だけ warn。false の profile — agent-tools を配備しない work — では想定どおりの状態として中立表示。#258)、`enableAgentToolsStatus=true` の opt-in 時のみ status contract(`scripts/status.sh --root <checkout> --json`。root は常に明示的に pin する — #73 当時の status.sh は `--root` 省略時に cwd を検査して空 repo を偽報告した。agent-tools#305 以降の既定は script 自身の repo)を実行して安全な summary を出す。sync targets は tool ごとの件数(claude-code / codex / opencode)と、conflict / stale / deployed_but_inactive がどの tool の行かも出す(#263)。clone / pull / sync はしない。
- network tunnels: `allowNetworkTunnels` と tunnel tool の存在。`dev-tunnel` module が active な profile では、次も出す(#706)。
  コマンド `~/.local/bin/dev-tunnel` が無ければ `chezmoi apply` の action。設定 `~/.config/dotfiles/dev-tunnel.local` が無ければ
  未設定の item で、通常の file でないか symlink なら warn。中身は dev-tunnel が見る。制御ソケットがあれば、その item。ssh は起動しない。
- project roots: project root の状態。

副作用は持たない。設定不足や未導入 command の warning は report-only として exit 0 のままにする。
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
判断が要る warning(catalog 外 package 等)は warn のまま。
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
  出す。止める間は stderr を捨て、bash が出す suite の終わりの報告(`Killed: 9`)で待たない。stderr が閉じていれば、そのまま止める(#701)。log の group を閉じる行を signal が
  省いたときは、止めた後に閉じ直す(#702)。閉じた後に signal が来たときは、閉じる行が 2 回出る。
  最後の suite が終わった後やまとめを書いている間の signal でも、同じ signal で終わる。CI の step は `exec` で起動するので、
  cancel の SIGINT がここに届く。
- 終了コードは、0 が全部 pass、1 が落ちた suite がある、2 が使い方の誤り(何も走らせない。空の一覧、`SUITE@N` の形でない語、
  実行できない file、part の無い suite への `@N`、重複、丸ごとと part の混在)、128+N が signal N で止めた。
- bash 3.2 には `wait -n` が無いので、0.5 秒ごとに `kill -0` で終わりを調べ、終わった suite の終了コードを `wait` で取る。

## test-preflight.sh

`preflight.sh` の report-only 契約と apply-impact 警告を fixture HOME で検証する(#150)。
空 home の exit 0(`~/.config` も無いときは apply が 0700 で作るという item を出す)/ 空 home に対する run(report・引数の拒否・policy validation の失敗)が
その home に何も書かないこと(report-only)/ shell-extra・ssh-1password の replace 警告と override pointer /
非管理 profile の left-as-is / `~/.config` 権限分岐 / config.local の中身非表示 /
`-` 始まりの引数(`-h` / `--all` / `--list-profiles` など)と 2 つ目の引数を exit 2 で拒否し report を走らせない(#309)/
git-ignore の apply impact(既存 `~/.config/git/ignore` の置換 warn と `.git/info/exclude` への pointer、
`core.excludesFile` が別の file を指す・明示的な空値のときの warn、managed path または同じ file の別名なら ok
(設定値は出さない)、work の left-as-is、不在時の ok。
`env -i` で hermetic に回す、#248)/
herdr config の apply impact(既存 `~/.config/herdr/config.toml` の置換 warn、work の left-as-is、不在時の ok、#261)/
agent-tools の残量の読み取り口の apply impact(既存 `~/.config/agent-tools/usage-reader.json` の置換 warn、work の left-as-is、不在時の ok、#301)/
launchd の 3 module の plist と wrapper、dev-tunnel のコマンドの apply impact(既存の file と行き先の無い symlink は置換の warn。
work は left-as-is、不在時は ok、#720)/
policy validation 失敗時のみ非 0 / commands 節が確認する tool がすべて catalog(name / pkg / bin)か
catalog 外の前提(git / brew / node / npm / corepack)であること(catalog から外れた tool が毎回 warn しない、#259)/
corepack が PATH に無いとき、Node 26 の node なら install の案内つきの ok で warn を出さず、Node 24 と版を読めない node なら
not found の warn、`corepackMode=enable` なら Node 26 でも install と `corepack enable` の案内つきの warn(fake の node と、
node と corepack を除いた hermetic な PATH、#500)/
Homebrew の節が、`brew --prefix` の出した prefix を ok で出し、失敗や空の出力は warn にして ok を出さないこと(fake の brew と同じ hermetic な PATH、#703。fake の brew は呼び出しの引数を記録し、記録の全体が `--prefix` の 1 行だけであることも見る、#722)/
git hook gates の deploy 4 本の readiness(完全な deploy は script ごとと武装と hooksPath が ok。hooksPath は `~/.gitconfig` に直接書いた形と、
apply が配線する形(`~/.gitconfig` の `[include]` が読む `hooks.gitconfig` に書く。読むには `--includes` が要る、#196)の両方で確かめる。identity gate が欠けた旧 deploy は
その script と「武装しない」の warn、script の path が directory でも不完全とする、#307 / #392。0100 の gate(読めない)と、別の user の
file に link した gate は、「apply は武装し、commit が止まる」の warn になる。0100 の case は root では skip する。link 先は持ち主の実行 bit を持ち、今の user は実行できない
file で、host に無ければ skip する、#719。fake の stat が失敗するか mode を出さないときは、武装するかを確かめられないと出す。0100 と重なると、
実行できないことも出し、apply の前に直すよう案内する)/ global の identity・hooksPath・excludesFile、usage-reader.json、herdr config の
値を出さないこと(それぞれの warn は出し、canary は出ない、#307)/ 空 home の personal の run の yq の数が 24 以下であること
(#695。preflight の参照は、policy の gate の後に読み込む memo から答える。#695 の時点で 20、memo が無いと 43。前に置いた yq が
数え、empty home の外に置く。古い yq では CI で fail し、手元では skip する)、をカバーする。

## test-lib.sh

test-*.sh が共有する fixture helper(source 専用、lib-policy.sh の後に source する)。
`set_capability_all` / `remove_module_all` が fixture の profiles.yaml を yq で構造的に
編集し、対象が存在しなければ fail する(行形式一致の awk 直書きが無言で no-op 化して
テストが vacuous pass する事故の再発防止。#149)。ほかに render/fixture 構築の共有形:
`render_profile_into` / `render_personal_into`(throwaway home への profile の apply。後者は personal 固定の形。root は呼び出し側が mktemp +
cleanup 登録する caller-creates-root 契約 — `$(...)` 内で mktemp する形は cleanup trap から
漏れる、#150。呼び出し側が先に置いた ROOT/home の file はそのまま残し、作り直さない。chezmoi の home directory は
`HOME` に従うので、別の home で render するときは `HOME=... render_profile_into ...` と呼ぶ)、`make_flipped_source` / `flip_personal_capability`(source copy + personal
限定 capability flip。boolean 専用。personal が宣言していない capability は fail する、#332)、`copy_repo_fixture`(scripts + .chezmoidata の最小
repo copy)、`strict_json_object`(file がちょうど 1 つの JSON の object であることを jq で確かめる。yq の JSON の reader は
object の先頭・末尾の comma、member の間の comma の抜け、複数の document、空の file を受け付けるので、JSON の妥当性の
検査はこちらで行い、中身は yq で読む、#478)。
`RENDER_TEST_HOME`(`/dotfiles-render-test-home`)は、home の path を期待値に含む render の固定の home。test-render.sh の
通常の home の command の比較と、test-claude-settings.sh / test-codex-settings.sh の byte の比較(期待値の file はこの home で
render したもの)が、この 1 つの変数を参照する(#616)。

CI で飛ばしてはいけない case の gate(#484): `ci_gate PROBE...` は、PROBE(1 つの command と引数)が通れば `run`、
通らなければ CI(`CI=true`)では `fail`、それ以外では `skip` を出す。CI での skip は case が走らなかったことなので、
導入の step が消えたり PATH が壊れたりしても green にしない(#330)。PROBE の出力は捨て、stdin は `/dev/null` にする。
1 つの gate には 1 つの道具を渡す(`command -v a b` はどちらかがあれば通る)。`fail` を case の失敗にし、`skip` を報告する
のは呼び出し側(test-codex-settings.sh の codex は item、test-private-backup.sh と test-starship.sh の python3 は warn)。
gate 自体は test-policy.sh が 1 回だけ確かめる。

batch の読み取りの case の helper(#695): `yq_batch_ready` は、PATH の yq が 4.54.1 以降か(lib-policy.sh の batch の式が要る版)を
版の数で比べて答える。memo や yq の数を確かめる case は `gate="$(ci_gate yq_batch_ready)"` で gate し、skip と fail の行に
`yq_version_text`(yq の版の文字列、`display_safe` 済み)を書く。比較は test-policy.sh が確かめる。`write_count_yq DIR` は、
今 PATH にある yq を実行する `DIR/yq` を作る。`YQ_CALLS` があればその file に呼び出しごとに 1 byte を足し、`YQ_BATCH_OFF=1` なら
batch の読み取り(引数に `POLICY_BATCH` を含む呼び出し)を失敗させる。DIR を PATH の先頭に置いた run だけが数えられる
(test-policy.sh・test-preflight.sh・test-doctor.sh)。

case の行と stub の helper(#485。5 つの suite の写しをまとめた): `pass MESSAGE...` / `miss MESSAGE...` は、case ごとに
`[ok] test passed: ...` / `[fail] test failed: ...` を出し、`miss` は読み込む側の suite の `status` を 1 にする。全部の case を
報告してから集めた status で終わる suite(test-gclone・test-install-packages・test-preflight・test-private-backup・
test-secrets-gate)が使い、最初の失敗で止まる suite(test-policy など)は使わない。`write_fake_chezmoi DIR PAYLOAD RC` は、
何を聞かれても PAYLOAD(`chezmoi data` の答え)と改行を出して RC で終わる `DIR/chezmoi` を作る。PAYLOAD は single quote で
引用して書くので、quote を含んでも壊れない。`write_call_recorders DIR LOG RC NAME...` は、NAME ごとに、`NAME 引数` を LOG に
足して RC で終わる `DIR/NAME` を作る。LOG は先に作らないので、「呼ばれなかった」は LOG が無いことで確かめられる。どちらも RC は
数字だけを受け付ける。subcommand ごとに答える stub(doctor の chezmoi や manager)は、それぞれの suite に残す。4 つとも
test-policy.sh が確かめる。

report の照合の helper(#483): `expect_report OUTPUT EXPECT... [! ABSENT...]` は、手元にある出力を照合する。各 EXPECT が
exact な行として(先頭が `~` なら部分一致で)あり、`!` のあとの文字列がどこにも無いことを確かめる(2 つ目からの `!` は区切り
だけ)。外れたときは出力と、外れた期待ごとの 1 行(`expected line:` / `expected text:` / `unexpected:`)を stderr に出し、1 を
返す。command の実行と ok / fail の報告は呼び出し側が持つ(test-doctor.sh の `doctor_expect`・`hg_expect`・`cx_expect`・`op_expect`)。

process の後始末の helper(#413): `kill_tree`(PID と子孫を KILL。各 process を SIGSTOP で止め、ps で止まったことを確かめてから子を
列挙するので、辿っている間に新しい子を作れない。確かめられなければ warn して続ける。doctor の期限付き probe の後始末と共有するので
`lib-policy.sh` に置く、#423。停止の待ちと warn は test-doctor.sh の KT が確かめる、#440)、`stop_child_trees`(この shell が起動して回収していない
process を子孫ごと KILL して回収する。suite の cleanup が、登録した PID ではなく全部の子を止めるので、中断の signal が届かない
background の case(`set -m` の job や、INT を無視する非対話 shell の background job)の登録漏れが起きない)。
`check_suite_interrupt` / `suite_interrupt_inner` は、suite を `SUITE_INTERRUPT_CUE` 付きで起動し直し、trap を張った直後に
background の case と同じ形の process の木を 2 つ起動させてから TERM を送る。1 つは `set -m` の job、もう 1 つは素の background job で、
最初の子が終わると新しい子を起動する wrapper(辿っている間に増える木)。run の PATH の先頭の `pgrep` の shim が、wrapper の子を決まった
順で返し、2 つ目の子の列挙の前に「wrapper が止まった」か「新しい子が記録された」まで待つので、止めずに辿る cleanup は timing に依らず
新しい子を残す。`sleep` はすべて check ごとに一意の時間で起動し、記録されなかった process も `pgrep -f` で見つける。木の前に、内側の
run の fixture に、中身のある権限の無い dir を置く(権限を外す case の途中で中断されたときの形。後始末が先に mode を戻さないと
`rm -rf` では消えない。#440)。中の file が見えないこと(mode が効くこと)を確かめてから cue に記録し、root では mode が効かないので
その部分は skip する。異なる 5 つの process が TERM の前に生きていて、suite が TERM で終わり、権限の無い dir が記録され(root を除く)、
check の process がどれも残らず、fixture が消えることを確かめる。check の一時 dir と内側の run の fixture(TMPDIR)は呼び出し側の
fixture の下に作るので、呼び出し側の suite が check の途中で中断されても残らない(test-private-backup.sh / test-doctor.sh の冒頭で使う)。

Git の fixture の helper(#389。2 つの suite の写しを #482 でまとめた): `fixture_git_env HOME GLOBAL_CONFIG [NAME=VALUE...] -- CMD...` は、呼び出し側の環境を PATH の
ほかは引き継がずに(`env -i`)CMD を走らせる。HOME は fixture の home、XDG_CONFIG_HOME はその `.config`、`LC_ALL=C`、system の config は切り、
global の config は GLOBAL_CONFIG にして、`--` の前の NAME=VALUE を足す(pair でない語や CMD が無いときは fail する)。suite を
hook が走らせると GIT_DIR などが export されていて、fixture の git が親の repo を指すため。`check_git_env_isolation RUN_GIT DIR` は、
suite の run_git がその環境を落とすことの自己検査。無関係な repo の GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE / GIT_CONFIG_* を
export した下で、init / add / commit / checkout / config が fixture の repo に入り、無関係な repo の HEAD・refs・index・config が
byte 単位で変わらないことを確かめる。check は渡した wrapper だけを守るので、test-gitconfig.sh と test-git-hook-gates.sh が
それぞれ自分の run_git で呼ぶ。

CI runner VM の答えの fixture: `ci_vm_nft_measured`・`ci_vm_mount_healthy`・`ci_vm_route_healthy`・`ci_vm_dns_healthy` は、守られて
名前を引ける VM の答えで、doctor の test(CV)と wrapper の test(test-ci-runner-autostart.sh)が共有する。`ci_vm_dns_script` は DNS を
検査する command の本文で、2 つの test が、呼ばれた command がこれと同じことを確かめる(#710)。
`ci_vm_case LABEL VERDICT MOUNT ROUTE NFT [DNS]` が足す表(`ci_vm_case_labels` ほか 5 つの配列)は、片方だけが通すと危ない答えと、その判定(`pass` か `refuse`)を並べる。
2 つの test が同じ表で自分の側の判定を確かめるので、wrapper と doctor の判定がそろう(#721)。

持ち主の違う file の helper: `other_owner_exec_file` は、別の user の持ち物で、持ち主の実行 bit があるのに今の user が実行できない
file を 1 つ探して出す。探すのは system の binary で、macOS では `/usr/sbin/cupsd` が見つかる。test は file の持ち主を変えられないので、git hook gate の
武装の判定と `-x` が分かれる case に使う(#719)。中身は読まず、実行もしない。無ければ 1 を返し、呼び出し側は skip する。

## test-shell-syntax.sh

CI の bash / zsh syntax check をそのまま取り出し、各入力ファイルへ構文エラーを
順番に挿入して非 0 になることを検証する。先頭ファイルだけの検査や、後続ファイルの
成功で途中の失敗が隠れる退行を防ぐ(#211)。
bash32 job の bash 3.2 の syntax check(`bash syntax check (bash 3.2)`)も同じ形で取り出して検証し、job 名や step 名が変わったら「missing CI syntax step」で fail closed する。
CI の suite の配線も確かめる。一覧は、validate job の tests step の `SUITES`(`ci-run-suites.sh` に渡す)、render job の step が
直接呼ぶ suite(コメントアウトした呼び出しと、`if:` の付いた step の呼び出しは数えない。#722)、bash32 job の matrix の `suites` から読む。`SUITES` と `suites` の語は `SUITE` か `SUITE@PART` で、それ以外の語
(`#` で始まる語を含む)は fail にする。part を持つ suite(`test-NAME.sh` に `NAME_parts=N` の行がある。test-doctor と test-policy)は、
validate job・render job・bash32 の render 以外の group の和・render group のそれぞれで、丸ごと 1 回か part 1〜N を 1 回ずつ走ること
(bash32 の render 以外の group では part で走ること)、part の無い suite は 1 回だけ走ること(#694)。part を suite に読み替えたうえで、
validate job と bash32 の render 以外の group、render job と bash32 の render group、両 job の和と `docs/github-workflow.md` の
「最低限の validation」の最初の一覧、両 job の和と `scripts/test-*.sh`(source 専用の `test-lib.sh` と、`test-install-packages.sh`
から呼ばれる `test-inventory.sh` を除く)が、それぞれ同じ集合であること(job ごとに比べるので、両 job で走る `test-npmrc.sh` を
片方から落としても検出する。どれかの一覧が空なら fail)。validate job と bash32 job が `ci-run-suites.sh` を呼ぶ step を 1 つだけ持ち、
その step に `if:` が無く、呼び出しが `exec ./scripts/ci-run-suites.sh` で `$SUITES` だけを渡すこと(bash32 では `SUITES` と `PARALLEL` が
matrix の `suites` と `parallel`、`--jobs "$PARALLEL"`。cancel の SIGINT は step の最初の process にしか届かないので、`exec` が要る)、
bash32 の各 group が `suites` と 1 以上の `parallel` を持つこと。CI が報告する check の名前(`validate`・`render`・`bash32 (<group>)`)が
`.github/repo-baseline.json` の `required_checks` と同じ集合であること(job や group の名前を変えると、報告されない必須の check が残るため)。`test-install-packages.sh` が `test-inventory.sh`
を呼んでいること、bash32 job の step が `if: matrix.group == '<group>'` で名指す group がすべて matrix にあること(bash 3.2 の
syntax check と validate-policy は others group でだけ走るので、group の名前が変わると黙ってどこでも走らなくなる。名指す step が
1 つも無ければ fail)。読み取りの関数は、コメントにした呼び出し、suite でない語、part の欠け・重複・丸ごととの混在を fixture で確かめる。

## test-ci-run-suites.sh

`ci-run-suites.sh` を、fixture の `scripts/` に置いた偽の suite で確かめる。

- 全部 pass で exit 0、log が suite ごとの group に丸ごと入ること。
- 落ちた suite と signal で終わった suite が名前付きで fail になり、残りも走って exit 1 になること。
- `--jobs 2` で 2 つが同時に走り、3 つ目はどちらかが終わるまで始まらないこと。
- `@N` が自分の part の変数だけを置き、丸ごとの suite では呼び出し元の値があっても両方の変数が消えること。
- log の中の workflow command が効かず、末尾に改行の無い log でも group が閉じること。
- suite が SIGINT を既定のまま、自分の process group で走ること(python3 が要る。CI では無ければ fail)。
- 使い方の誤りが exit 2 で、何も走らせないこと。
- INT と TERM で、走っている suite の木を残さず止めること(TERM を無視する suite と子、別の process group に移した子も)。
  走っていない suite を「not run」と出し、runner が同じ signal で終わること。
- 出力を読む側が止まっている(FIFO を開いたまま読まない)間の INT でも、suite を先に止めること。読み始めると runner が signal で
  終わり、途中で切れた log の group と workflow command の印が閉じ、その log が丸ごと出し直され、書き込みや log の表示の process
  が残らないこと。走っている suite が無いとき(最後の suite の log の表示中)の INT でも、signal で終わること。
- 起動した suite の行が、読まれない出力で待っている間の INT で、残りの suite を起動せずに「not run」と出すこと(出力の FIFO を
  改行だけの書き手で先に満たし、満ちたのを python3 の非ブロッキングの書き込みで確かめる。python3 が要り、CI では無ければ fail、#700)。
- log を出した後、その group を閉じる前の signal でも、group が閉じて workflow command が戻ること(cat の後に print_log が呼ぶ
  fake の `tail` が INT を送る、#702)。
- 出力が読まれない間に kill_tree が警告を出しても、次の suite も先に止め、警告は止めた後に出すこと(1 つ目の suite の process だけで
  失敗する fake の `ps` と、TERM を無視する 2 つの suite。INT の前に出力の pipe が満ちたのを python3 で確かめる。bash の `Killed: 9` の報告でも待たない、#701)。
- stderr を閉じて起動した runner への INT でも、先に TERM を送って suite の trap を走らせ、走っていない suite を stdout に「not run」と
  出し、signal で終わること(止める間に stderr を退避できなくても、そこで終わらない、#701)。

## test-zshrc-compinit.sh

`dot_zshrc` の compinit の block(`autoload -Uz compinit` から fzf-tab の節の前まで)を managed file から
抽出し、fixture の HOME を持つ隔離 zsh(`zsh -f`)で日次キャッシュの選び分けを検証する(#329)。実 home の
`~/.zcompdump` には触れない。dump が無いとき・24h より古いときは遅い経路(`compinit -u`)を通り、その後の
dump が 24h 以内の扱いになること(compinit は補完 file の数と zsh の版が変わらない限り既存の dump を書き直さない
ので、mtime を進めないと以後のすべての shell が遅い経路を通り続ける)、24h 以内の dump は速い経路
(`compinit -C`)で手を付けないことを確かめる。CI の `zsh -n` は構文しか見ないので、この種の退行を検出できない。

## test-zshrc-order.sh

`dot_zshenv` と `dot_zshrc` を丸ごと、fixture の HOME・fake の mise・fixture の HOMEBREW_PREFIX(stub の brew bin と
plugin)を持つ隔離 zsh(`zsh -f`、`env -i`)で対話 login shell の起動順(`~/.zshenv` → `brew shellenv` → `~/.zshrc`)
どおりに source し、PATH の順序と読込順を固定する(#333)。実 HOME・実 mise・実 brew・実 `~/.zshrc.local` には触れない。
判定は最終 PATH の文字列ではなく「どの `claude` が勝つか」(`whence -p claude` の解決先)と order log で行う。`~/.zshrc` は
`claude` を関数として定義するので、zsh の `command -v claude` は関数の名前を返す。PATH の上の実体を引くために `whence -p` を使う。

- 非対話(`~/.zshenv` のみ): `~/.local/bin` が mise の shims より前(shims が PATH に届いていることを先に確かめ、
  shims 不在での空振りを防ぐ)。
- 非対話(`~/.zshenv` のみ): `E2E_TELEMETRY_DISABLED=1` が export され、子 process の `env` に出ること(#698)。
  driver は `env -i` で起動するので、値は継承ではなく `~/.zshenv` から来る。
- 対話: `brew shellenv` の前置で `~/.local/bin` が埋もれる対照を確かめたうえで、`~/.zshrc` が `mise activate` の後・
  `~/.zshrc.local` の前に `~/.local/bin` を再前置すること(fake mise の前置が PATH に届いていることを先に確かめる)。
- `~/.zshrc.local` が足した PATH entry はそれでも勝つこと。
- 読込順が mise activate → `~/.zshrc.local` → zsh-autosuggestions → zsh-syntax-highlighting(最後)であること。
- `~/.zshrc.local` が managed の keybinding(Ctrl-O)より後に読まれ、local の付け替えが source 完了後も残ること
  (local が読まれた時点で managed の Ctrl-O が bind 済みであることを先に確かめ、空振りを防ぐ。PATH の検査と
  order log だけでは、source を PATH 再前置の直後へ動かす退行を捕まえられない)。

fake の mise は「activate が PATH の先頭に dir を足す」形だけを模す(precmd の hook で installs の bin を足す側は対象外)。
`dot_zprofile` は `/opt/homebrew` の絶対 path を見るので、上の driver は source せず `brew shellenv` の PATH 前置だけを模す。
`dot_zprofile` 自体は別の driver で、`/opt/homebrew` を fixture の相対 path に置き換えた copy を source して確かめる(#384):
fake の brew の shellenv を読んだ後に `~/.zprofile.local` を読み、local が変数でも PATH でも勝つこと。`~/.zprofile.local` を
置かない対照では brew の値が残ること(local が値を変えていることと、brew の行に届いていることを確かめる)。
`~/.zprofile.local` のある HOME では、`dot_zprofile` が前置し直す `~/.local/bin` と mise の shims にも同名の probe を置き、
local の dir の方に解決すること(#413。前置し直しの行を `~/.zprofile.local` の後へ動かすと fail する)。

## test-herdr-pane-name.sh

`dot_zshrc` の Herdr のペインの名前付けの block (`# --- herdr-pane-name begin ---` から `end` まで) を managed file から
抽出し、fixture の HOME・TMPDIR と fake の `herdr` を持つ隔離 zsh (`zsh -f -i`、`env -i`) で振る舞いを検証する (#657)。
fake の herdr は 1 つの workspace のペインを JSON の file に持ち、`pane list --workspace` と `pane get` に答え、
`pane rename` を当て、呼び出しを記録する。最初の `pane list` (と、別の印で最初の `pane get`) を解放の印まで止める gate と、
次の `pane get` の前にペインの名前を付け替える印 (hook の一覧と rename の間に誰かが名前を付けたことにする) を持つ。
実の herdr の server には触れない。`zsh -f -i FILE` は対話の shell で chpwd の hook は走るが prompt を
出さず precmd が走らないので、最初の prompt の hook は case が自分で呼び、本物の prompt は pseudo-terminal の case が見る。

- 最初の prompt で directory の名前、cd のたびに付け直し、home は `~`。最初の prompt の hook は 1 回で外れ、何も出力しない。
- 同じ workspace の別のペインが持つ名前は `-2`、`-3` で避ける (proj と proj-2 があれば proj-3)。
- この shell が付けたのではない名前 (cd の間に付け直した名前・消した名前・最初の prompt の前に起動の道具が付けた名前) は残り、
  名前付けが止まり、次の cd で chpwd の hook が外れる。
- Herdr のペインの外・jq か herdr が PATH に無いとき (何も登録しない)・`DOTFILES_HERDR_PANE_NAME=0`・非対話の shell では、
  herdr を呼ばない。
- directory の名前の制御文字は名前に入らない (`?` に置き換える)。
- 1 つ目の run が `pane list` で止まっている間の cd: case は止まったのを見てから cd し、0.5 秒後と 2.5 秒後 (前の形の lock の
  待ちの 2 秒より長い) に解放する。付く名前は新しい directory の名前だけで、古い名前は一度も付かない (rename は 1 回)。
- hook の一覧と rename の間に名前が付け替えられる: rename しない、名前付けが止まる (rename の直前の読み直し)。
- 1 つ目の run が `pane get` (rename の直前) で止まっている間の cd: 付くのは新しい名前だけで (古い名前は一度も付かない)、
  その後の cd でも名前付けが続く。2 つの run が同時に働くと、cd の run の rename を、止まっていた run が他人の名前と読んで止まる。
- `pane get` が何も出さない (exit 1 と exit 0): 名前を空と読まず、rename しない。名前付けは止めない (次の cd で試し直す)。
- pseudo-terminal の上の本物の対話 zsh (`zsh -d -i`、block を rc に)、最初の `pane list` を gate で止める: driver は最初の
  prompt を見てから解放するので、herdr を待つ hook では prompt が出ない。job の通知 (`[1] <pid>`) を出さず、解放の後に
  ペインに名前が付く。
- 変異の確かめ (#657): lock を外す・1 つの依頼で抜ける・rename の直前の読み直しを外す・`pane get` を pipe の形に戻す (空の答えを
  空の名前と読む)・rename の直前の依頼の確かめを外す・他人の名前の判定を外す・background にしない・対話の判定を外す・番号付けを
  外す・制御文字の置き換えを外す、の 10 個で、どれも対応する case が落ちる。

## test-ai-clip.sh

`dot_zshrc` の Ctrl-O helper(`_ai_clip_strip_ansi` / `_ai_clip_copy` / `_ai_clip_run`)を
managed file から抽出し、fixture の TMPDIR と fake `pbcopy` を持つ隔離 zsh(`zsh -f`、`env -i`)で
振る舞いを検証する(#243)。実 clipboard・実 home・network には触れない。

- 平文出力の一時 file(`ai-clip.*`)が、正常終了・非 0 終了・**SIGINT による中断**のいずれでも残らないこと
  (`always` block。末尾の `rm` だけでは Ctrl-C で残っていた)。中断は 2 経路で検証する: shell 自身への
  `kill -INT $$`(対話 zsh `-i`。非対話 zsh は SIGINT で即死し always に到達しないため)と、pseudo-terminal
  (`script(1)`、BSD / util-linux 両対応)経由で外部コマンド(`sleep`)実行中に送る**本物の Ctrl-C**。どちらも
  到達 marker で「中断前まで実行・中断後は未実行」を確認し、旧実装(末尾 `rm`)が file を残すことを対照として
  assert する(空振り防止)。
- コマンド自身の exit status が返り、clipboard 失敗(`pbcopy` 不在・OSC 52 未 opt-in)は stderr の警告のみで
  status を変えないこと。どちらも status 1 と 1 以外(3 / 5)で確かめ、失敗を全部 1 にする wrapper を通さない。
- コマンドは現在の shell で実行され `cd` / `export` が残ること。
- コピー内容が「`$ コマンド`」+ 出力 +「`[exit status: N]`」であること。
- コマンドが wrapper の内部の変数名に代入しても壊れないこと(#280): 正常終了と非 0 の終了では、既存の file が無事で
  一時 file が消え、表示 / copy / status が正しく、代入が current shell に残ること。SIGINT と pty の Ctrl-C による
  中断では、既存の file が無事で一時 file が消えること。
- `mktemp` が失敗したら status 1 で、コマンドを実行も copy もしないこと(#280)。
- Ctrl-O の widget(`_ai_clip_accept_line`)を抜き出し、zle と `print -s` を stub にした隔離 zsh で、空白で始まらない行は
  そのまま履歴に保存され、BUFFER が空白で始まる wrapper の呼び出しになり、それを eval すると元の行が 1 つの引数として
  展開されずに渡ること(行の中の command substitution は実行されない)、空白で始まる行は保存されないこと、空の行は
  accept するだけであること(#307)。
- pbcopy が無く `AI_CLIPBOARD_OSC52=1` のとき、copy が OSC 52(`ESC ] 52 ; c ; <base64> BEL`)として端末に届くこと
  (`script(1)` の typescript で確かめる、#307)。

## test-policy.sh

外部 test framework を使わずに policy validation の fail-closed 挙動を検証する。
一時 directory に data files と scripts をコピーし、fixture を壊して `validate-policy.sh` が失敗することを確認する。

```sh
./scripts/test-policy.sh
TEST_POLICY_PART=2 ./scripts/test-policy.sh   # part 2 だけ(共通の setup と、その part の case)
```

case は、続いた範囲ごとに 2 つの part(part 1: 最初から module requires の空白の case(#430)まで、part 2: 空の名前の
case(#438)から最後まで)に分かれる(#694)。CI の bash32 job は others group で 2 つを並べて回し、Linux の validate job は
丸ごと回す。`TEST_POLICY_PART` が空か未設定なら全部の part を回し、1〜2 以外の値は case を 1 つも走らせずに exit 2 で止まる。
最後の行まで届かずに終わった run は fail にする(bash 3.2 は、EXIT の trap のある script が `set -u` で止まると exit 0 で
終わるため)。

検証内容:

- `validate-policy.sh --all` が全 profile を検証すること。
- `validate-policy.sh --all` が一時 file を作らないこと(#329。後始末の途中に 2 つ目の signal が届くと、trap の後始末が
  終わらずに file が残りうるため。#358): 呼ばれると marker を残して失敗する `mktemp` を PATH の先頭に置き、空の directory を `TMPDIR` にしても
  通り、marker も `TMPDIR` の中身も残らないこと。
- enum capability の許可値を正しく受け入れること。
- unknown profile / module / capability(module の `requires:` 内も)、重複 capability / module、enum の不正値、
  environmentKind の欠落 / 未知の値、schema が宣言する capability の欠落を拒否すること。
- boolean capability・`requires:` 内の boolean 条件値・`implemented:` は YAML boolean の小文字 `true` / `false` だけを受け入れ、
  文字列 / 数値 / null / 大文字綴りを拒否すること(#206)。
- `requires:` 自体の boolean / 文字列 / 数値 / 配列は exit 1 で拒否し、module 名と map が必要な旨を表示すること。
  省略・null・空の map は条件なしとして許容。不正な型や列挙失敗時には runtime の active 判定も失敗すること(#391)。
- 同一 path を複数 module が宣言したら fail、`requires:` に条件を持つ module は `paths:` 必須。
- module の `paths:` の各 path(#207): 先頭 `/` の絶対 path と `..` を含む path は、home 相対でないとして拒否すること。
  どちらも 1 回の実行で、文言と module の検査の fail を pin する。pattern 文字・空白・先頭 `~`・末尾 `/` は、リテラルで
  ないとして拒否すること。
- capability の `type:` が boolean / enum のどちらでもない(schema の typo)と、module の `requires:` の検査と profile の
  検査の両方で fail すること。`requires:` に使われる capability で、1 回の実行で両方を pin する。
- profile の `modules:` と module の `paths:` の型(#412): 文字列・bool・数値・map と、文字列でない要素を含む list を
  拒否すること(`requires:` の無い module の `paths:` でも)。型の読み取りと、型が正しいあとの列挙のどちらに失敗しても、空の list と扱わずに fail すること
  (失敗させる読み取りは 1 case に 1 つ)。
- 要素の中の制御文字(#422): 列挙は要素ごとに 1 行を出すので、改行を含む 1 要素が 2 つの名前に分かれ、どちらも検証を通って
  いた(`.chezmoiignore` は要素そのものを `has` で比べるので、どちらも有効にならない)。正しい 2 要素を改行で 1 要素に
  つないだ modules と paths、tab を含む module 名、C1 の制御文字(U+009B)を含む path を拒否し、非 ASCII の名前は型の検査を
  通すこと(制御文字は Unicode の Cc。ASCII の `[[:cntrl:]]` は C1 を通していた)。
- 名前・条件・許可値の中の制御文字(#428): 正しい名前や値を改行でつないだ module の `requires:` の値と key、enum の
  `values:`、module・capability・profile の名前(`--list-profiles` も)を拒否し、C1 を含む `requires:` の値、tab を含む
  `values:` の要素と profile の capability 名、末尾に改行や C1 を持つ profile の capability の値、map の `values:`、
  list の `capabilities:` を拒否すること。非 ASCII の key と
  値は通し、文字列でない key は拒否すること。各読み取りの失敗も fail にすること。
- `requires:` の空白(#430): 値の前後の空白、key の前後の空白、空白を含む key に空の値の組み合わせ
  (`"npmHardeningMode enforce": ""`)を拒否し、値の途中の空白・文字列でない値・無い map は空白の検査を通すこと。
  読み取りの失敗も fail にすること。空の key は次の項目。
- 空の名前・要素・key(#438): 空行として読み飛ばされ、どれも通っていた。`paths: ["**"]` の空の名前の module を profile に
  足した fixture(名前が `zz` の対照は path の検査で fail)、空の path(単独と、正しい path との組み合わせ)、profile の
  `modules:` の空の要素、空の profile 名(`--list-profiles` も)、空の capability 名、profile の `capabilities:` の空の key、
  enum の `values:` の空の値、`requires:` の空の key(`"": "npmHardeningMode enforce"` と `"": ""`)を拒否すること。
  `yaml_read_safe_entries` は単独でも空の key を拒否すること。
- software catalog(#53): unknown source / go_install の pkg 欠落 / name 重複 / track_only 不正(空と null を含む) / anchor・別名・マージ / 空 catalog を拒否(#724)。
- backup-paths(#60 / #246): 絶対 path / `..` / glob / unknown type / 重複 / 空 entry / 空 catalog に加え、
  共有 parser の構造検査として category の `|`・path 内の改行・非 string の type・list の代わりの scalar
  (`backup_paths: false`)を拒否。
- environmentKind 制約: work / client / agent で権限付与型 capability(#508 の `enableBridgeOneHook` は client / agent だけ。#512)の true、sandbox の
  allowSecretsAccess、`npmHardeningMode=off` を hard fail。`npmHardeningMode=off` は、禁止の boolean がすべて false の
  work の profile を各 kind に付け替えて enum の行だけの違反にし、exit code まで pin する。personal を各 kind に付け替えた
  fixture でも、boolean の行と同時に enum の行が報告されること。権限を与えない capability と値(安全強化型の
  `enforceAiSandbox` / GitHub guard 2 本 / `gateUnusedClaudeMcp`、agent の hook を足すだけの `enableQualityLoopHooks` /
  `enableHerdrIntegration` / `enableToolCallRecordHook` / `enableJaReplyGuardHook` / `enableInstructionUpdateNoticeHook` の true、`npmHardeningMode=enforce`、`codexReviewEffort` /
  `codexWorkerEffort` の `xhigh`)は、fixture の定義済み profile(personal / work)で許容されること(forbidden 表に
  入っていないことの、その 2 つの kind での pin。case ごとに別の fixture の `--all` で確かめる。ほかの kind の forbidden
  表への追加は、この case では見ない)。`enableBridgeOneHook` の true は personal と sandbox と、commit された work の profile で許容され、work の違反に出ないこと(#512)。forbidden-enum 表の不正行(schema に無い値・`=` の無い行)は fail closed。
  空の値の行(`npmHardeningMode=`)も fail closed(memo の一覧を here-string で返すと、末尾の空行が空の値を許すため。#695)。
- batch の読み取り(#695): 読み取りの失敗を注入する case(`fail_fixture_yq_on` と requires の列挙の stub)は batch の yq も
  失敗させ、1 つずつ読む経路で今までの文言を確かめる。memo の検査は、fixture の lib を読み込んだ別の bash で走らせる
  (bash32 job では parser を 3.2 で回す)。batch の出力を変えると memo を持たず、先に読み込んだ memo も残さないこと。
  変え方は、yq の失敗、途中までの出力、`END` の欠けと後の行(どの record の行でも、子の行 `P` / `V` / `L` でも)、
  頼んでいない名前、名前の変更・入れ替え・欠け(最初の record でも、最後の record とその子の行でも)、知らない種類の行、
  空の行、fast / slow でない種類、true / false でない判定と implemented、前に record の無い子の行、`R slow`、`R` の欠けと
  重複、`S` / `N` / `Q` の欠け、状態 `x` に判定のある値、最後の欄の欠けた record と欄の 1 つ多い record(`M` / `P` / `E` /
  `C` / 値の `V` / profile の `V` / `L` / `A`)。commit された data では、すべての module・capability・値が memo に入ること。
  memo の答えが 1 つずつの読み取りと、stdout・stderr・終了 code まで一致すること(1 つずつ読む側は memo の名前を空にし、
  profile の memo も外すので、file と profile の検査に頼らない)。personal の memo を持ったまま work を読んでも work の値を
  返し、personal と work で値の違う capability があること。別の modules・capabilities・profiles の file を指すと、memo は
  それぞれ答えず、元の file に戻すとまた答えること。memo の行に改行が無くても `module_requires_is_bool` が戻ること
  (loader はそういう行を持たないが、行を最後まで読めない walk が止まらないことの pin。10 秒で打ち切る)。
- `validate-policy.sh` の personal / work / `--all` が、batch ありと、batch をすべて失敗させたときとで、stdout・stderr・
  終了 code まで一致すること。前に置いた yq が呼び出しを数え、batch ありの数が上限(20 / 26 / 32。#695 の時点で
  16 / 22 / 28)以下で、1 つずつ読むときより少ないこと(yq の更新などで、1 つずつ読む経路に黙って戻ったら気付ける)。
  memo の検査と数の上限は、batch が動く yq(4.54.1 以降)でだけ確かめる。古い yq では CI で fail し、手元では版を書いた
  `[info]` の行を出して skip する(`ci_gate yq_batch_ready`)。`yq_batch_ready` は、版を数として比べて 4.54.1 以降だけを
  通すこと。
- batch が 1 つずつ読む側に任せる data(#695): 次の fixture で、batch ありと batch をすべて失敗させたときとで、stdout・
  stderr(yq の warning の時刻は伏せる)・終了 code が一致し、期待する終了 code と診断の行(1 回だけ)を出すこと
  (`expect_batch_same`)。`!!str` の tag を付けた sequence と map の profile の値(診断は 1 つずつ読んだ値で出る)、schema が
  その文字列を挙げる `!!str` の sequence(受け入れる)、glob として読まれる requires の key(`npm*`。診断は 1 回)、module・
  capability・profile の entry の中の merge key が持ち込む空の path・前後に空白のある requires の値・空の許可値・知らない
  module(どれも拒否する。merge key は `yq -i` で書けないので text で足す)、3 つの file の root の merge key(yq の
  warning の数まで一致し、warning が出ていること)。part 1 と part 2 に分けて置く。
- capability registry(#151): `implemented:` 欠落は fail、`implemented: false` は doctor.sh がその名前に
  言及していなければ fail(undisclosed dormant)。
- 単一 dash の option は usage error、非 mikefarah yq / v4 未満は fail closed、空の profiles / schema は fail closed。
  yq の version の文字列は他の tool の出力なので、端末の escape を `?` にして表示し、fake の yq のどの case でも生の ESC を
  出さないこと(#335)。
- software catalog drift(`report_catalog_drift`): fake の brew / npm / go(と yq・coreutils)だけを置いた PATH で、
  drift なし・catalog 外の brew leaf / go binary・未 install の宣言・source 不一致(info)・Go toolchain 自身の
  binary を sprawl にしないこと・manager 不在時の skip を検証し、いずれも exit 0(report-only)であること。
- report の書き込みと signal(#378): 満杯の pipe への書き込みが塞がっている最中に子が終わっても(bash 3.2 の SIGCHLD は
  SA_RESTART なしで、builtin の printf が EINTR で失敗し set -e で止まっていた)、`item` / `warn` の 3000 行(stdio の
  buffer より長い行を含む)が 1 回ずつ順に届き、script が最後まで走ること。どの段も時計ではなく合図で進める。素の builtin
  で書く対照が bash 3.2 では途中で止まることも確かめる(再現しない fixture で空振りしないため。bash 4+ では報告だけ)。
  fd が閉じていれば `report_write` は失敗のままであること。
- bash 3.2 だけで(bash 4+ では skip): 書き込みが塞がっている最中に script へ送った TERM で trap が 3 秒以内に走り、
  `report_write_stop` が書き手を残さず、書きかけの行が届かず、その後に書き進めないこと。trap の `report_write_stop` の
  最中に 2 回目の signal(pgrep の shim から HUP)が来ても書き手が終わること。signal で終わるのは期待どおりなので、
  bash 3.2 が pipeline を回収するときに出す `Terminated: 15` / `Hangup: 1` は表示しない。
- `node_without_corepack`(#500): PATH の node の `--version` が 1 語の `vMAJOR[.残り]` で major が 25 以上のときだけ、
  major を出して成功すること(先頭の 0 は 8 進にしない)。Node 24、`v` の無い版、2 行目や 2 語目のある出力、空の出力、
  失敗する node、PATH に無い node は、何も出さずに失敗すること。
- doctor / preflight / validate-policy / install-packages / private-backup の EXIT trap(doctor と private-backup は
  INT / TERM の trap も)が `report_write_stop` を呼ぶこと(静的検査)。

## test-gitconfig.sh

`dot_gitconfig` の Git identity 安全境界を検証する。

```sh
./scripts/test-gitconfig.sh
```

検証内容:

- source に `user.useConfigOnly = true` と `transfer.credentialsInUrl = die` が含まれること。
- 全 context(personal / work / client / sandbox / agent)の `includeIf`・include path(identity reset・signing・
  gh の credential helper・git-hook-gates の include も含む)と、その**順序**が exact pin と一致すること(#202: personal の hasconfig 3 本 →
  personal gitdir → 非 personal 4 context それぞれで identity reset → context file の隣接 2 段 → mechanism の無条件
  include)。header は行頭、path の行は comment でないことまで見る(comment にした行は存在の grep なら通ってしまう)。
- hasconfig の rule が public な personal の 3 pattern だけであること(comment の行も含めて、ほかの org の URL を書かない)。
- source に identity 値(`name =` / `email =`、email らしき値)が含まれないこと。
- source に chezmoi のテンプレート構文が含まれないこと(fixture は source を git に直接渡すため)。
- local fixture で、known root 外では commit が identity 未解決を理由に失敗すること。
- local fixture で、`~/src/personal/` 配下では identity file の identity が解決されること。
- credential 入り remote URL が、接続の前に `fatal:` の行で拒否されること(#413。git は warn でも die でも同じ
  「uses plaintext credentials」を出し、warn は接続に進んで別の理由で失敗するので、exit status と文言だけでは区別できない)。
  対照として、`-c transfer.credentialsInUrl=warn` では同じ文言が `fatal:` なしで出ること。どちらも閉じた localhost の port に
  向けるので、warn に退行しても名前解決をせず、machine の外へ出ない。
- 全 context(personal / work / client / sandbox / agent と root の外)で、managed な include(identity reset・signing)を
  置いた状態の `transfer.credentialsInUrl` の実効値が `die` であること(#413。後から読む include の上書きを見る)。
  template の git-hook-gates の include は、source がこの key を書かないことを確かめる。
- credential らしき remote URL(`scheme://user:password@host`)を `git_remotes_with_credentials` が検出すること。
- credential なし・username のみの remote URL は誤検出しないこと。
- identity reset(#202)の matrix: 非 personal 4 context × identity file の状態(absent / empty / name-only /
  email-only / complete)× personal remote(HTTPS / scp 形 / `ssh://` / origin=他 org + upstream=personal の
  multi-remote)で、実 commit の author と committer を検証する。absent / empty / email-only は拒否、name-only は
  context の name + 空 email(personal ではない・可視に壊れている)、complete は context の identity。
  `~/src/` 外の personal fallback は不変。linked worktree は主 repo の `.git` 位置で判定される特性を固定。

fixture は一時 directory に作り、実際の home や global Git config には触れない。

## test-npmrc.sh

`dot_npmrc.tmpl` と `.chezmoiignore` の npm hardening 設定を静的に検証する。

```sh
./scripts/test-npmrc.sh
```

検証内容:

- template が `npmHardeningMode=enforce` でのみ内容を出力するよう gate されていること。
- 期待する hardening 設定(`ignore-scripts=true` など)が定義されていること。
- token、registry 設定が含まれないこと。
- `.chezmoiignore` が module の `paths:` からループ生成されていること。
- `.chezmoiignore` が allowlist の root `**` を持つこと(repo 管理用 file(README、docs、scripts など)は
  宣言されないので apply されない。managed set の pin と未宣言 source の検知は `test-render.sh`、#207)。
- modules.yaml の宣言で `.npmrc` が `npmHardeningMode=enforce` のみ、mise config が `enableRuntimeManagement=true` のみで管理されること。
- template が `min-release-age-exclude`(7 日の待ちから外す package)を設定しないこと(#443)。
- template の設定値と `doctor.sh` の enforce 期待値が一致していること。`min-release-age=7` は、古い npm の形(`before` が
  約 7 日前の cutoff)を見る `npm_before_within_age_window` の呼び出しの引数が 7 日・±12h(`7 43200`)に固定されていることを
  確かめる(窓の幅は doctor の run では見分けられないため)。今の npm の形(`min-release-age` が 7 で `before` が null、かつ
  `npm config list` のどの source にも `before` が無い)と `min-release-age-exclude` の件数の検査は、`test-doctor.sh` が doctor を
  走らせて挙動で固定する(#443)。ただしその run は今の npm の形の age を 1 と 7 にしか置かないので、age の項だけはここで静的に
  固定する: `npm min-release-age=7 honored (before unset)` を出す branch の条件(直前の if / elif の文。行の継続は 1 行に
  つなぐ)が、age を `"$npm_age" == "7"` の形でだけ比べ、`||` を持たないこと(`-ge 5` のように緩めた条件は 1 と 7 の run を
  通ってしまう)。また、その run の fake npm は stderr に何も書かず、知らない引数を無視するので、doctor が
  `"$(npm config list --json 2>/dev/null)"` をそのまま読むこと(npm の stderr を捨て、引数を足さない。comment の行は数えない)も
  ここで静的に固定する。

静的検査は chezmoi 無しで実行できる(CI の validate job)。chezmoi がある環境では加えて personal を
throwaway destination に実 render し、生成された `~/.npmrc` の内容(hardening 値・token / registry の
不在)も検査する(#150。CI では render job が担い、chezmoi の無い validate job は skip を warn する)。

## test-doctor.sh

fixture HOME(+ repo copy の capability flip・PATH 先頭の fake command)で doctor の各 section を
検証する。実 home には触れない。op / herdr / codex / opencode / gh と、package manager の brew / npm は、冒頭で PATH の先頭に
置く stub が受け、実機の tool は起動しない(#306、#458。gh は #492 の doctor が PATH の上の有無だけを見るので、host の gh で
結果が変わらないように置く)。stub は PATH 上に在り、実行すると記録して exit 1 になる(在るが
使えない側の分岐。たとえば op は「not found」ではなく「サインインしていない」、software catalog と npm hardening は warn に
なる)。brew と npm を stub にするのは、本物が fixture の HOME に書く(brew は新しい HOME ごとに formula の API を取って cache
に書き、npm は log を書く)うえ、doctor の 1 回を倍近く遅くするため。fake が要る section(npm の NPM・DS など)は、その前に
自分の fake を置く。

```sh
./scripts/test-doctor.sh
TEST_DOCTOR_PART=2 ./scripts/test-doctor.sh   # part 2 だけ(共通の setup と、その part の case)
```

case は、続いた範囲ごとに 6 つの part に分かれる(#456、#694。境界は suite の `# ---- part N of 6` の行。part 1: 冒頭の
orphan の check から gh の credential helper まで、part 2: global gitignore から otel backend まで、part 3: CI runner VM
から残量の読み取り口まで、part 4: SSH 1Password agent から 1Password まで、part 5: kill_tree から Claude launch baseline まで、
part 6: AI policy から最後まで)。境界は節の間に置き、macOS の runner での時間が揃うように選ぶ。CI は `ci-run-suites.sh` で
part ごとに回す。macOS の bash32 job は doctor-1〜3 の group で 2 つずつ並べ、Linux の validate job はほかの suite と合わせて
4 つまで並べる。`TEST_DOCTOR_PART` が空か未設定なら全部の part を回し、1〜6 以外の値は case を 1 つも走らせずに exit 2 で
止まる(打ち間違いで何も確かめずに通らないため)。part をまたいで使う helper・fixture の HOME・host の stub・fixture は、part 1 の
前の共通の setup に置く。part は別の process で同時に走るので、ほかの part の case が作ったものに頼らない。最後の行まで届かずに
終わった run は fail にする(bash 3.2 は、EXIT の trap のある script が `set -u` で止まると exit 0 で終わるため)。

検証内容(section ごと):

- suite 自身が中断されたとき(TERM)、background の case(HI-d3 の doctor、QL-f5 の doctor と OCP-i10 の init の reporter の FIFO の run)の process の木を残さず、
  fixture を消すこと(#413。test-lib.sh の `check_suite_interrupt`。cleanup は全部の子を止めてから fixture を消す)。fixture に
  権限の無い dir が在っても消すこと(権限を外す case の途中の中断。cleanup は先に mode を戻す。root では skip。#440)。
- managed-path orphan: header があり現 profile で管理対象でない file が warning / 管理対象の
  profile では orphan にならない / header 無しは対象外 / 宣言した file の祖先の directory の下に再帰しない(#174 / #207)。
- policy の memo(#695、part 1): orphan の case の personal の run の yq の数が 45 以下であること。doctor の参照は、policy の
  gate の後に読み込む memo から答える(#695 の時点で、validate-policy の子と、catalog や CLI の版の読み取りを含めて 33。
  memo が無いと約 190。host の tool の分岐で増える分の余裕を持たせる)。古い yq では CI で fail し、手元では skip する。
- Stream Deck heal(#653): work → not managed の item / personal で道具の無い fixture の HOME → 組み立ての手順を添えた item /
  repo の元のコードの sha256 の記録を持つ道具を置く → ok で、doctor は道具を走らせない(走ると印の file を残す道具で確かめる)。
  状態ごとの判定は `test-streamdeck-heal.sh`。job と記録(SDH、PATH の先頭の fake の launchctl): plist と wrapper があり job が読み込まれて
  最後の exit が 0 → ok で、launchctl への問いは決まった `print` の 1 回だけ / 読み込まれていない(113)→ bootstrap の手順の item /
  最後の exit が 0 以外 → warn / state の行の無い答え → 未確認 / wrapper が無い → apply の action で、job は問わない / 止めの file → `rm` の action と最後の記録の item /
この user が書けない記録 → 書き込みの権限を戻す `chmod u+w` の action(#715) / work に plist が残る →
  bootout と `rm -i` の action(`--actions-only` でも、bootout が先)で、無ければ not managed の item。どちらも launchctl を呼ばない(#720)。
  `--actions-only` では、plist の削除の手順が一覧の全体で 1 回だけ、bootout の後に出る(orphan の検査は重ねない。CI runner autostart と
  private-backup auto も同じ)。
- managed drift: fake chezmoi の status 行ごとに warn、空なら ok、`chezmoi status` の失敗は、chezmoi の config が無ければ
  「not initialized」の item で skip、あれば `chezmoi status` を示す action(#309)、config があり `TMPDIR` が dir でなければ
  `TMPDIR` を挙げる action(#446。いずれも exit 0)/ enforce の `~/.npmrc` は `_authToken` 行を件数だけで warn(値は出さない。
  行が無ければ ok)し、line 1 の managed-by header は ok、欠落は warn(#148)。
- agent-tools: status.sh 実行が opt-in(`enableAgentToolsStatus`)/ opt-in 時は summary + `conflict` を
  warn / contract version 不一致・status.sh 欠如・非ゼロ exit・不正 JSON・不在でも warning のみ(不正 JSON は
  contract_version unknown として field を解釈しないことを、contract version 不一致と同じ sentinel の不在で pin、#332)/
  `AGENT_TOOLS` override(#71 / #73)。
- private-backup: marker 不在は allowSecretsAccess=true の profile だけ warn(false は中立)、marker
  ありで最終成功時刻 / archive / 件数、不正 marker は unreadable、local 補足は**存在のみ**(#174)。marker の
  `capture_incomplete` が false なら `capture: complete`、true なら再 backup 手順の action、field の無い旧 marker
  なら unknown になること(#242)。marker の archive が `-` で始まる名前(`--out ./-archive.age` が記録する形)でも
  名前をそのまま出し、exit 0 で next actions まで進むこと(#444。basename が option と読んで doctor が exit 1 で止まって
  いた。`backup.age` の case が対照)。directory を含む値(手で書き換えた marker)は最後の要素だけを出して directory を
  出さないこと。`/` で終わる値は名前が残らないので unknown になること。
- global gitignore(#248): managed file を git が読んでいれば ok / 不在は `mkdir -p` → `chezmoi apply` の action /
  `core.excludesFile`(global、または system だけの設定)や `XDG_CONFIG_HOME` で別の file に振り替わっていれば
  warn(`GIT_CONFIG_NOSYSTEM=1` なら system の値は無視。`XDG_CONFIG_HOME` が `~/.config` への symlink なら同じ file として
  ok。`~/.config//` のような末尾の `/` は全部落として managed の path になること。file がある間は `-ef` がこの綴りも同じ file と
  見るので、doctor の run ではなく `git_default_excludes_file` を直接確かめる。#309)/ 明示的な空値は「global excludes を読まない」warn /
  config が読めなければ「不明」の warn / pattern 行の欠落は drift の action / work は not managed。どの run も
  `env -i` で hermetic。
- git signing / SSH(1Password): capability true + module active は managed、module 除去は dangling(signer の行は出さない)。
  signer(#621): 配備した `signing.gitconfig` の program を fixture に向け、実行できる file は ok(fake の signer が走らない
  ことも確かめる)、`~/` で始まる path は展開せずに未確認(先に実行できる file があっても ok にしない)、app の dir が無い path は not found、実行の bit の無い file と dir は
  実行できない file、入れない dir の下は未確認(root では skip)、key が無ければ未確認、file が無ければ `chezmoi apply` の
  action(next actions にも出る)。どの case も signer の行は 1 種類だけで、どの run も exit 0。
- GitHub injection guard(#119 / #137): secret floor の常時 deny 宣言と managed drift への案内(旧 active 文言は出さない)、`gateGitHubMcp` / `enableGitHubIsolatedReader`
  の wired 状態、hook body の presence(contents-blind)、`enforceAiSandbox` の human-legit gate 開示。claude-settings を外した
  run(QL-e)で `gateGitHubMcp` / `gateUnusedClaudeMcp` / `enableToolCallRecordHook` / `enableJaReplyGuardHook` / `enableInstructionUpdateNoticeHook` / `enableGitHubIsolatedReader`(Claude 側)が
  dangling になり、claude-settings が非 active なら secret floor・human-legit gate・main-push の注記を出さないこと。
- 運用 instruction の更新の知らせ(#547): body の不在・実行できない file・dir の warn と、実行できる file の ok、見る file の注記、
  off の表示。
- Bridge One の hook(#508): 既定の off の表示、on のときの起動用の script の不在・実行できない file・dir の warn と、
  実行できる file の ok、手で足す hook の注記、claude-settings を外したときの dangling。work で on のとき(#512)は
  dangling と managed の文言を出さず、管理外の settings.json の登録の数(file が無い・hooks が無い・別の command だけ → 未登録、
  裸の path で 1 つ → ok、2 つ → 1 つにする warn、JSON でない (yq が受けるカンマの欠落と 2 つの document を含む)・空の file・jq の失敗・dir・検索できない `~/.claude` → 未確認、quote を含む home で single quote の形 → ok)と、
  起動用の script の行と、2 つの注記。work で off なら、登録があっても not active。どの run も exit 0。
- Claude Code telemetry(#556): capability が false の personal と work で、live の有効化キーの残置を検査する。
  残置なしは ok、残置ありは apply または env の手動削除の action にし、`--actions-only` にも手順を出す。
  値が `0` でもキーがあれば残置とする。値を出さず、live の file を変更しないことも確かめる。
  読取不能・親の directory に入れない・directory・FIFO・壊れた symlink は未確認の warn とし、ok を出さない。
- quality loop hooks(#199): 両 home の登録 + body presence、`checks.local.json` は presence のみ(canary で
  中身を漏らさない)、cap off の not-wired、live file に残置した登録の lingering warn、module 除去の dangling。
  profile 切替の残置(#201): 両 hook の capability が off で claude-settings が非 active のとき、両 file に残った
  safe-gh と quality-loop の登録が file × capability ごとに action になり、管理していない Claude 側は手で消す、
  管理している Codex 側は apply と案内すること(canary で中身を漏らさない)、`--actions-only` にも手順つきで出ること、
  PostToolUse の fast-edit-check だけが残っても品質ループの残置になること、読めない file(root では skip)と FIFO
  (期限つきで実行し、止まれば kill して fail)は未確認の warn になり ok が出ないこと、検索できない ~/.claude や loop する symlink の ~/.codex の下の file は在るかを確かめられないので未確認の warn になり、残置の action も ok も出ないこと(root では skip)、親が無い・dir でないときは不在と確かめて両方の not-wired が出ること(#439)、file が無ければ両方の not-wired が出ること。
- herdr integration(#225): body 不在 / exec bit なし body / dir body / 末尾改行なしの status 応答 /
  outdated・needs repair / status が非ゼロ exit(出力を採用しない)/ hang(期限で process tree ごと回収)/
  probe 稼働中に doctor を SIGTERM(trap で回収・rc 143)/ cap off の module active・inactive 別の表示 /
  module 除去の dangling。fake herdr は ok・fail・hang・interrupt・ok-nonl の mode を持つ。どの mode の fake も、自分の
  stdin が `/dev/null` でないと印を残す。末尾改行なしの case は doctor の stdin に行を流し、印が無いこと(= stdin 隔離)を
  確かめる。doctor が `op` を実行しなくなった(#662)ので、doctor の section を通した共有の `bounded_probe` の確かめ(stdin・
  期限・中断・木の回収)は、ここが持つ。
- herdr integration の respawn(#423。#662 までは 1Password の case): fake herdr は、自分の子の列挙が取られるまで待ってから
  次の command(一意の `sleep 3000.<数字>`)を起動する。PATH 先頭の `pgrep` の shim が fake herdr の子の本物の列挙を取り、
  取った印を置いてから、「fake herdr が止まった」か「次の command が起動した」まで答えを返さない。次の command は列挙より
  前には起動できず、列挙は起動の後にしか返らないので、動いている process の子を先に殺す後始末(以前の `kill_process_tree`)は
  timing に依らず次の command を残して落ちる。shim の待ちが「止まった」で終わり(timeout は fail)、doctor の後に次の
  command が残らず、両 home の「currency 未確認」が出て(current は出ない)次の section へ進み、`kill_tree:` の warn が無い
  こと。落ちたときは fake herdr の木も止める(後始末が fake herdr に届かないと、印を待って回り続けるため)。
- herdr config(#261): PATH 先頭の fake herdr で `herdr config check` の exit を決め、`__rc=0` などの行を出してから
  失敗しても終了状態として読まれないこと(#335)、present + exit 0 → ok /
  exit 1 → action(stdout に何も出さない失敗も同じ。probe は stderr を捨てるので、診断を stderr に出す check はこの形で届く。
  「答えが無い」は期限内に終わらない check だけ)/ missing → `mkdir -p` → `chezmoi apply` の連続 2 step の action / `HERDR_CONFIG_PATH`(別 file・
  空値)と `XDG_CONFIG_HOME`(別 dir・空値)の振り替え → warn で、present なら検証しない(fake は exit 1 を返すので、
  走れば action が出る)、missing なら redirect warn と「既定値」と断定しない missing action の両方 /
  `XDG_CONFIG_HOME=~/.config/`(末尾 `/`)と `~/.config` への symlink(`-ef`、#307)は同じ file 扱い / work → not managed。どの run も
  `env -i` で hermetic。
- agent-tools の残量の読み取り口(#301 / #303): fixture の HOME に fake の wrapper(`--help` と `--check` の exit・
  1 行目・理由を control file で決める)を置き、missing → `mkdir -p` → `chezmoi apply` の連続 2 step の action /
  `--check` exit 0 → ok(JSON でない file でも wrapper が受ければ ok = doctor は形を自分で判定しない)/ exit 2 →
  wrapper の名前の接頭辞を外した理由つきの action と apply → install の連続 2 step(理由の ESC・CR は除く。理由が
  無ければ括弧なし)/ exit 3 → `mkdir -p` → `chezmoi apply` の連続 2 step の
  欠損の action / 契約の外の exit(1)→ 未確認の warn / `--help` に `[--check]` が無い旧版 → 未確認と sync の action /
  `--help` が失敗する(exit 127)→ 旧版とは断定しない未確認の warn。どちらも `--check` は呼ばない / wrapper が実行できない・無い → 未配備の action / opt-in なし(opt-out の
  repo の写し)→ 未確認の item で wrapper を一度も呼ばない / regular file でない → action / 指す先の無い symlink →
  「読み取り口なし」の action(wrapper は exit 3 にするので失敗とは書かない)。どちらも `--check` は呼ばない / 絶対
  path の `XDG_CONFIG_HOME` が別の場所 → redirect warn(missing でも `--check` の不合格でも「ずれを直すまで効かない」の
  action で、wrapper の失敗とは断定しない)、相対の `XDG_CONFIG_HOME` と `~/.config/`(末尾 `/`)と `~/.config` への
  symlink(`-ef`、#307)は同じ file 扱い / work → 手置きは中立の item、無ければ ok(読み先がずれていれば、どちらも
  「wrapper が読む」「読み取り口なし」と断定せず、ずれた先を示す)。設定の canary が出力に出ないこと。fixture の
  reader は実行されると、wrapper は `--help` / `--check` 以外で呼ばれるか `--check` が `XDG_CONFIG_HOME` を見ると
  marker を残し、全 run の後に marker が無いこと。どの run も `env -i` で hermetic。
- otel backend(#514 / #517): PATH 先頭の fake の docker / colima / lsof / du(du は既定で本物に渡す)が file から答え、呼ばれた
  command を記録する。healthy(container が running、image が pin どおり、port が loopback、VM の share が設定 ro と保管 rw の
  2 つ、保管に file が 1 つ)→ すべて ok で、実行されたのが `docker ps`・`docker inspect` の 2 回(image と port、環境変数)・`colima ssh -- mount` だけ /
  LaunchAgent(`sh.brew.colima` と `homebrew.mxcl.colima` のどちらの名前でも)→ registered の item / definition missing →
  `mkdir -p` → `chezmoi apply` の連続 2 step の action で、何も probe しない / daemon に届かない → 保管の `mkdir -p` →
  `chmod 700` → 2 つの mount の `colima start` の連続 3 step の action で、`docker ps` の後は何も実行しない / container なし・
  exited → compose の action で、`docker inspect` は実行せず mount の ok と常駐の item は出る / container なしで mount も無い →
  両方の action で、次の手順の一覧では mount の action が先 / 止まった container と 0755 の保管 → chmod の action が先 / pin と違う image → action(port と mount は続けて確認)/ 環境変数: zstd の gate の無い `OTELCOL_EXTRA_ARGS`・定義の値で始まるだけの値 → 名前と zstd の注の action、retention の値の違いと欠け → 2 つの名前だけの action(値は出ない)、環境変数の inspect の失敗 → 未確認、定義の `environment` が list → 未確認で container の環境変数は読まない(#527)/ loopback 以外の port(`0.0.0.0`・唯一の binding が
  空の HostIp・IPv6 の any)→ exposed の action / 公開が 0 → warn / inspect の失敗・JSON でない binding・comma の欠けた
  JSON・`NaN`・`01`・`+1` の数値・1 行に 2 つの object・object の後に続く行 → 未確認 / ほかの host の share(`virtiofs`・`9p`・`fuse.sshfs`)・設定が rw・保管が ro・保管の share だけ・2 つとも無い・2 つの外れが同時 → どれも
  外れを全部並べた 1 つの action で、手順は `colima stop` → `mkdir -p` → `chmod 700` → `colima start` / 形の読めない share の
  行(閉じ括弧が無い、option が ro・rw で始まらない、option が無い)→ 未確認で ok は出ない / `colima ssh` の失敗 → 未確認 /
  `docker ps` の hang → 期限で未確認 / docker が PATH に無い → item で何も probe しない / colima が PATH に無い → mount の確認
  だけ item / 保管の directory が無い → `mkdir -p` → `chmod 700` の action、0755 → `chmod 700` の action、空 → item、一覧できない
  (mode 000。root では skip)→ 未確認、`*.jsonl.zst` と回した `*.jsonl-*.zst`(ほかの名前の `*.zst` は数えない)→ 数・`du` の大きさ・更新時刻の最も新しい
  file の時刻の item、du の失敗 → 大きさは未確認、#527 より前の `*.jsonl` と `*.jsonl.gz` を足す → その数を分けた item、magic で始まらない zstd の file(現在のものと回したもの)→ その 2 つの名前だけの action で手順は `stop` → `mkdir` → `mv` ずつ → `up -d` の順、2 byte の file は判定しない、読めない zstd の file(root では skip)→ 未確認 / Lima の instance が無い → item で lsof を実行しない(healthy の run で確かめる)、default の VM の instance(`ha.pid`)と override があり lsof が `limactl` の `*:53` を一覧する → VM を名指しした action で手順は `colima stop` → `colima start`、lsof は決まった argv で 1 回だけ、53 番に何も無い → ok、Lima の directory を一覧できない → 未確認の warn で lsof を実行しない(root では skip。判定の細かい case は `test-lima-dns-forward.sh`。#676)/ work → not managed で何も probe しない。どの run も `env -i` で hermetic。
- CI runner VM(#656): PATH 先頭の fake の colima が file から答え、呼ばれた command を記録する。healthy(profile `ci` が running、share なし、default route が host の gateway、規則の table が実測の表示のまま、`github.com` を引ける)→ すべて ok で、実行されたのが `colima list --json` と `colima ssh --profile ci --` の `mount`・`ip -4 route show default`・`sudo -n nft list table inet dotfiles_ci_guard`・DNS を検査する `sh -c` の順の 5 つだけ / table を managed の script から取り出したもの → ok / definition missing → `mkdir -p` → `chezmoi apply` の連続 2 step の action で、何も probe しない / profile が無い・list が空 → 未作成の item / 停止 → item / ほかの状態 → warn(どれも ssh しない)/ list の失敗・hang・JSON の object でない行・status が文字列でない・同じ名前が 2 つ → 未確認 / virtiofs・9p・sshfs の share(形を問わない)→ stop → apply → start の連続 3 step の action で、規則は見続ける / share が 2 つ → 数を書く / mount の失敗、exit 0 でも空・mount の一覧でない答え → 未確認 / route の失敗・gateway の無い route・default route が 2 つ・無い → 規則は未確認で、table は読まない / table が無い → 同じ 3 step の action / table の読みの hang → 未確認 / accept の規則が先にある・address が違う・IPv6 の規則が無い・priority が違う・chain が 2 つ・VM の gateway が変わった → action / 名前を 1 つも引けない → 同じ 3 step の action / `colima.internal` しか引けない → warn で step は出さない / DNS の検査の失敗・hang・知らない答え → 未確認(#710)/ 自動起動の plist があり、`launchctl print` が 0 → 共有・規則・DNS の action がどれも bootout → stop → apply → bootstrap の 4 step / 113 → 3 step のままで `launchctl` の step は出ない / 5 → `launchctl print` の 1 step だけ / colima・jq が PATH に無い → item で何も probe しない / work → not managed で何も probe しない / `test-lib.sh` の `ci_vm_case` の表の各行で、share なし・規則・DNS の ok がすべて出るかが表の判定と同じ(CV-14、#721)。wrapper の側は test-ci-runner-autostart が同じ表で見る。
- 1Password(#662): PATH 先頭の fake の op は、引数に依らず呼ばれたことを記録する。personal で op が PATH にある →
  found の ok 1 行(sign-in は未確認と書く。以前の probe の判定は出ない)/ personal で PATH に op が無い(yq・op 以外の
  host の stub・op を除いた system dir の写し。NT と同じ形)→ not found の warn / work → secret access disabled。どの case
  も fake の記録が無いこと。suite の最後に、host の stub の op が suite のどの run からも呼ばれていないことも確かめる。
  以前の op の case が見ていた `bounded_probe` の stdin と respawn は、herdr integration の case に移した。
- kill_tree の停止の待ち(KT、#440): `kill_tree` を単独の bash で、PATH 先頭の `ps` と `pgrep` の shim の下で走らせる。対象は
  一意の `sleep 3000.<数字>` の子を 2 つ持つ `sh`。shim は対象についての問い合わせだけを順に記録し、`ps` は対象についてだけ
  答えを差し替える(子の `sleep` についての問い合わせは記録せず本物に渡す)。停止が遅れて見える(20 回は止まっていない `S` と
  答え、その後は本物の状態)とき、子の列挙は `ps` が停止を示した後になり、warn が出ないこと / process が在るのに `ps` が失敗し
  続けるとき、消えたとは扱わずに問い合わせを続け(20 回以上)、「状態を読めない」warn を出し、木を全部 KILL すること / `S` と
  答え続けるとき、20 回以上問い合わせてから「止まらない」warn を出し、木を全部 KILL すること。どれも 0 で返ること。20 回(約 0.4
  秒)は待ちの上限(約 5 秒)より十分短く、上限そのものは固定しないが、待ちを数回で切ると 3 つとも落ちる。herdr integration の respawn と中断の check
  の `pgrep` の shim は、止まるまで列挙を返さないので、kill_tree の側の待ちを外しても通る(順序だけを見る)。待ちと warn は
  この case が見る。
- Git identity contexts(#202 / #241): identity file の状態(missing / empty / name-only / email-only / complete /
  parse 不能 / 明示的な空値 / 値の無い key(`=` なし))ごとに、missing と partial は action(手順に file path)、
  complete は ok、parse 不能は warn、値の無い key は「git が identity 全体を拒否する」別の action になること
  (4 万行の file の末尾にあっても検出する)。managed な identity reset の presence も見て、無ければ `mkdir -p` →
  `chezmoi apply` の連続 2 step の action になること(空白を含む home でも `%q` で一致)。その場合、非 personal
  context の文言は「remote が personal pattern に一致する repo で personal identity を継承」に変わる(継承するのは
  未指定の key だけで、明示的な空値は空のまま)。personal は fallback そのものなので、reset が無くても空の ident の文言の
  まま。値は出力に現れない(canary の email / name で pin)。doctor は毎回すべての context を報告するので、状態は 4 回の
  run の各 context に振り分ける(1 回の run に複数の context の状態が載るので、loop の回の間で状態が漏れても落ちる)。
- OpenCode(#234): fake opencode を PATH 先頭に置き、personal で床 missing → apply 手順の action / 床 present → ok /
  work → not managed(action なし)。credential store は存在のみ(fake auth.json の provider 名と key を canary にして
  非表示を pin)。
- OpenCode の plugin(#263): 静的な検査だけで、PATH 先頭の fake opencode が一度も起動されないこと(実行の記録で pin)。
  plugin の発見・二重読込・`OPENCODE_CONFIG` の状態・herdr から見た OpenCode を report し、config の canary を出さないこと。
  init の目印(#311): doctor を通す e2e の 3 run(既定の log と、doctor の `XDG_DATA_HOME` の下の log の一致 → ok、相対 path の
  `XDG_DATA_HOME` はそのまま reporter に届いて「未確認」。init の行は 1 run に 1 行)の他は、doctor.sh から取り出した reporter の
  関数を単体で走らせ、出力の全体が期待の 1 行に一致すること。
  fixture の log で、quoted の一致 → ok、1 行目がこの plugin の marker でない(marker なし・
  build_id を含むだけの comment・別の plugin 名・別の target)・log なし・FIFO の log(期限 30 秒の単体の run で、超えたら
  process tree を回収して fail)・行なし・不一致(両方の build_id を表示)・`unknown`・v=1 の形でない(v=2・余分な
  token・65 桁・大文字)・囲まれていない message や message の途中(`"` つきの引用を含む)や別の plugin 名の行(目印と
  みなさない)・読めない log → それぞれの理由の「未確認」。本物の目印の後に目印を引用しただけの行があっても
  「確認できた」のまま。いちばん新しい行だけを見ること(古い
  一致 + 新しい不一致、その逆)、`XDG_DATA_HOME` の絶対 path / 空 / 相対の扱い。log の行に canary を入れ、行が
  出力に出ないこと。
- Codex review / worker profile(#264 / #299): personal で file 欠損 → apply の action / present → ok(fixture の canary で
  中身の非表示を pin)/ capability が off なのに file が残る → action / work では手置き・欠損を中立に表示し、off 以外の値を
  dangling として warn / `CODEX_HOME` が `~/.codex` 以外(末尾 `/` は同じ扱い)→ warn。
- Git の節(#307): global の `user.useConfigOnly=true` / `transfer.credentialsInUrl=die` でなければ warn、そうなら ok(ok の側は
  次の INCOMPLETE の case の run で見るので、root では skip)。remote URL の scan が `~/src` の personal / work / client /
  sandbox / agent のすべてを巡り、credential らしい userinfo の remote を URL を出さずに warn すること(canary で pin)。
- remote URL scan の INCOMPLETE(#359): `.git/config` が読めない repo、配下に開けない dir がある root、root 自身が開けないとき、
  親 dir(`~/src`)を通過できず root を存在しないと確かめられないとき、それぞれを名指しで warn し(URL は canary で非表示を
  pin)、読めた repo の flag と件数はそのまま、`scanned repositories` は読めた repo だけを数え、clean の ok を出さず exit 0。
  root が symlink のときは link 先を辿り、その配下の flag と読めない config の INCOMPLETE が出ること(辿らなければ
  clean の ok になる)。root では skip。
- git hook gates の readiness(#307): module が active な profile で、配線 + deploy 4 本 → 全部 ok / 配線 + identity gate の
  欠けた旧 deploy、または実行 bit の無い gate → commit が止まる warn / 配線なし + dispatcher だけ → 両方が不完全の warn。
  deploy script や shim の path が directory なら完了 / 配線済みと数えない(#392)。持ち主の bit だけの dispatcher(0500)は完了と数える。
  読めない dispatcher(0100)と、別の user の持ち物で今の user が実行できない file に link した gate は、配線済みなら commit が止まる warn、
  配線なしなら apply が武装して commit が止まる warn にする(#719)。0100 の配線なしでは、直す action が `--actions-only` の一覧で、
  どの `chezmoi apply` の手順よりも先に出ることを見る(署名の file と hooksPath の action の apply を含む。PR #731 の review)。
  fake の stat が失敗するか mode を出さないときは、武装するかを確かめられないと出し、DISARMS や「武装しない」とは出さない(HG-3f)。
  stat の失敗と 0100 が重なると、直す action が一覧のどの `chezmoi apply` よりも先に出る。0100 は root で、link の case は file が host に無ければ skip する。持ち主の実行 bit が無く今の user は実行できる dispatcher
  (先頭に置いた fake の stat が 655 と答える)は、配線済みなら次の apply で武装が外れる warn、配線なしなら apply が武装しない warn で、
  commit が止まるとは出さない。shim が 1 本欠けても、directory や
  実行 bit の無い shim でも、その shim を名指しで warn し、そろった ok を出さない。global `core.hooksPath` は `~` の形でも
  絶対 path の形でも managed と数え、別の場所を指せば値を出さずに warn する(canary で pin)。doctor の一覧が短くなれば落ちる。
  別の tool の hook に置き換わった shim(#615: LFS の hook、ほかの stage の exec の行、comment にした exec の行)は、stage を
  挙げた 1 つの action と、その path だけを戻す `chezmoi apply` の手順になり、そろった ok を出さず、中身は出ない(canary で pin)。
  deploy も欠けているとき、pre-push の上書きと post-merge の欠けでは、commit の stage の shim が残るので commit が止まる warn の
  まま。commit の stage の shim が 1 本も managed でなければ、両方が不完全の warn になる。読めない shim は上書きと断定しない
  warn にする(root では skip)。
  managed の shim(exec の行がある)では上書きの warn を出さない。
- git hook gates の残置(#258): `enableGitHookGates=false` で配管が残るとき、module が active な personal では apply の
  action、非 active な work では実在する file だけを名指しした `rm -i` の手順と core.hooksPath の確認 / 何も無ければ
  not wired で action なし。
- next actions(#227): summary が最後の section で件数 = 番号行数・inline `[warn]` と同順・各項目に手順行 /
  `--actions-only` が full run の summary と一致し他の行を含まない / 未知 option(`--actions-onyl` / `-h` /
  `-x`)は exit 2 で report を走らせない / 0 件は none / helper 単体の exact pin(複数 step・`%`・先頭 `-`・
  空白 path)/ drift 手順の path が ` M x` でも `~/x` / work 機(module 非 active)で fake herdr が
  not installed・outdated なら `herdr integration install <agent>` の action、current なら info、herdr 不在
  は catalog section への pointer。
- go install target(#305): fake `go` の `go env GOBIN` / `GOPATH` で、既定の GOPATH・GOBIN の明示が ok、別の dir が action(`--actions-only` に mise config の apply と、継承した GOBIN / GOPATH を外す `exec env -u GOBIN -u GOPATH zsh -l` の手順が出る。その形で継承値が消えることも確認)、
  `go env` の失敗は「確かめられない」の warn(ok を出さない)、PATH に `~/go/bin` が無ければ info(`go env` が
  失敗したときも出す)、末尾 slash の HOME でも一致。
- network tunnels(#333): PATH を fake dir + system dir の写し(`/usr/bin` と `/bin` の全 entry への symlink から tunnel tool の
  名前だけを除いた dir。host に入っている tunnel tool はどの run にも届かない)に固定し、fake の tailscale が在れば
  work(`allowNetworkTunnels=false`)では warn・personal(true)では中立の item、無ければ `no tunnel tools found`。fake は
  呼び出しを記録し、doctor が tool を実行しないこと(記録の不在)も pin。dev-tunnel(#706、NT-4): personal で何も無いときの
  コマンドの action と未設定の item、コマンド・設定・制御ソケットを置いたときの 2 つの ok とソケットの item(ソケットは `/tmp` に
  perl で作って state の directory に link する)、symlink の設定の warn、work で dev-tunnel の行が出ないこと。PATH の先頭の fake の
  ssh の記録が無いことで、doctor が ssh を起動しないことを pin。
- agent launch guard(#491、AL): managed な `dot_zshrc` を fixture の `~/.zshrc` にして、既定の root の ok、root の file の ok(数だけを出し、canary の root を出さない)、`~` と `~/Downloads` を root にしたときの warn(通す directory の名前)、使える root の無い file の warn、形の違う答えをする block と判定が 2 で終わる block の「確かめられない」の warn、`_agent_launch_allowed` の無い block・codex の wrapper の無い block・guard を呼ばない claude の wrapper の action、block の無い `~/.zshrc`・marker が 1 組でない `~/.zshrc`・end が begin より前の `~/.zshrc` の action(手順の行まで。順序の case では begin の後の行が実行されないことも見る)、`~/.zshrc` が無いときと zsh が PATH に無いときの item、`shell-extra` を外した profile の item を確かめる。
- AI policy(#139 / #210): fake `codex execpolicy check` で probe の実効判定(nested allow を誤判定しない)、
  engine 失敗は INCOMPLETE、probe に渡す rules file の集合が Codex の読む集合と一致すること(隠し file を含み、symlink・dir・
  `.bak`・bare の `.rules` を含まない)と管理外 file の名前の warn(制御文字などは `display_safe` で `?` に置換)、通常の file の `default.rules` は
  管理された baseline の ok と、clean の ok の「read-only baseline holding」、symlink の `default.rules` は baseline 無効として warn、読めない rules dir は INCOMPLETE(#316)、`config.toml` の projects trust は yq の TOML parser で読み、trusted な project の key だけを
  取り出す(値は出さない、#309)。正当な書き方(`[projects]` table・inline table・dotted / quote / escape を含む key・
  複数行文字列)は TOML の意味どおりに数え、TOML として読めない・projects が文字列や配列・trusted な key が空か制御文字を含む、
  のときだけ INCOMPLETE(0 件とは言わない)。whole-home と stale の trust は action の手順の行まで確かめる。trust の書き方の case と、
  codex の結果の形の case は、doctor.sh から取り出した監視の関数を `set -euo pipefail` の別の bash で走らせて確かめ(exit 0 も含めて)、
  personal の report への配線・probe の集合の pin・engine の失敗は doctor 全体の run で確かめる。
- Claude の project 級の allow(#334): 専用の fixture HOME で、`:*` が引数なしに一致、floor の deny / ask と project 自身の ask が allow に勝つ、
  `Bash` 単体(先頭 5 本と残りの件数)、rule の途中の `*`、regex の文字は文字どおり(`sudo.*` は `sudo -v` に一致しない)、
  旧式の `:*` の前の `*` は展開されない(`gh *:*` は何にも一致しない)、`/**/` は 0 個以上の dir、旧式の prefix は空白の連続を
  1 つに詰める、wildcard でも rule と command の空白と tab の連続を 1 つに読む、同じ file の deny も allow に勝つ、改行を含む rule は 1 つのまま(floor の複数行の ask が `Bash` 単体に読めない、
  allow の末尾の改行は落とす)、JSON でない file は item(中身を出さない)、深い checkout は読まない、work と client では
  org(client)の 1 段下の repo を読み(#445。直下の repo も対照として読む。`.` で始まる名前の repo も読む)、
  repo でもある org の dir(自身の `.git` と `.claude` を持つ)もその下の repo も、symlink で 2 回辿る org の下の repo も 1 回だけ読み、その repo より深い checkout は読まない、file の中の canary を出さない。
  floor が止める allow だけなら ok(読んだ file の数)、読めない file があれば ok を出さず「clean ではない」の item、HOME の下の
  標準の root と work の org の下に置いたこの repo の写しは 1 回だけ読む、標準の root の外(`~/dotfiles`)の写しも `//` を含む HOME で読む、floor の file が無ければ全部 warn、floor が読めなければ(JSON の文書が 2 つ、key が重なる、`~/.claude` が開けない floor を含む)not checked、開けない `.claude`・通常の file でない設定の path・一覧できない project root(`~/src` が開けない場合を含む)と一覧できない work と client の org の dir は読めない扱いで、読めなかった数に数える(直下の repo の `.claude` と `.git` は repo として読まないので、開けなくても item は `.claude` の 1 つだけ。root では chmod の case を飛ばす)、`.` で始まる名前の repo も読む、work は
  not watched。probe が届かない形(`\*`・`\\`・`\(`・`^`・`]`・`Bash()`・escape された閉じ括弧・改行や U+2028 を含む `:*`・NBSP や BOM の
  trim)は、doctor.sh から matcher を取り出して一致と不一致の対で、`LC_ALL=C` と継承した locale の両方で確かめる。reader も取り出し、
  途中で止まる stub の yq では読めなかった扱いになること、完走すれば rule を 1 つずつ持つことを確かめる。
- display_safe(#335): report の helper と next actions の一覧が行全体を `display_safe` に通すことを、lib-policy.sh を別の bash で
  読み込んで直接確かめる(DS-S)。名前に escape を含む checkout で data file が欠けたときの policy 検証の失敗が、exit 1 のまま
  path を `?` で出すことも確かめる(DS-3)。remote の URL・npm の版・herdr の出力に不正な byte と escape を入れ、継承した locale で
  走らせても report に生の byte が出ないことを確かめる(DS-4)。helper を lib-policy.sh から取り出し、正しい UTF-8(日本語・NBSP・絵文字・U+10000 と U+10FFFF)を残し、
  C0・DEL・C1・bidi の制御・不正な UTF-8(途中で切れた列・2〜4 byte の overlong・surrogate・U+10FFFF 超)を `?` にすることを、
  `LC_ALL=C` と継承した locale の両方で、case ごとに `set -euo pipefail` の別の bash で(exit 0 も含めて)確かめる。
  `shell_quote_safe` の結果が ASCII だけで、貼り付けると元の値に戻ることも確かめる。DS-2 は bidi の文字と日本語を含む
  repo 名の Claude の設定 file が、warn と next actions の手順の両方で ASCII だけの引用で出ることを継承した locale で確かめる。専用の HOME で 1 回 doctor を走らせ(C locale。macOS の UTF-8 locale では
  bidi の文字も `[[:cntrl:]]` に当たり、go の行き先の検査が先に弾くため)、status.sh・herdr・npm・git・chezmoi・corepack・go・
  brew の出力、repo の dir 名、OpenCode の plugin の file 名(config の `plugin` 欄にも載るものを含む)、backup の marker、Codex の
  project の key、`core.excludesFile`、go の実行ファイル名、doctor を置いた checkout の dir 名、git の stderr に escape・BEL・C1・RLO・不正な byte を仕込み、それぞれが `?` で出る
  ことと、report のどこにも生の byte が無いことを確かめる。usage reader の理由は UR-3b、Codex の rules の file 名は AI policy の
  case で固定する。
- npm(#150): shim だけの npm / 壊れた npm でも doctor を落とさない、enforce の期待値検査は fake npm / node で決定的。
  7 日の待ちは、今の npm の形(`min-release-age=7`・`before` が null で `npm config list` に無い)と古い npm の形
  (`before` が約 7 日前で `min-release-age` が null か 7)を ok に、日数違い・窓の外の `before`・約 7 日前の `before` の横の
  別の日数・読めない `before`・source が明示的に `null` にした `before`・読めない `npm config list`・11.10 より古い npm の
  `min-release-age=7` を warn にする。listing の行の途中の `before = `(別の key の値)と、`long=true` の source があるときに
  npm が並べる既定値の `before = null`(doctor は `--long=false` で読む)は、設定された `before` と扱わない。source の `json=true` があっても(doctor は `--json=false` で読む)、設定された `before` を見落とさない。
  `min-release-age-exclude` は fake の `npm config list --json` の値を doctor の node script で数え(この呼び出しだけ PATH の
  実際の node で走らせるので、node が無いと test は失敗する)、項目は数だけを出して warn にする(名前は出さない。
  `undefined`・`null` という名前の項目は 1 項目、CR・NBSP・tab だけの項目は空、key が無ければ空と数える。list でない値・
  JSON として読めない listing・npm の error の object・失敗する count・読めない listing は warn で exit 0。#443)。7 日の待ちと
  exclude の数は fake の別の応答を読むので、1 回の run でそれぞれの状態を 1 つずつ確かめる。
- Corepack(#150): `corepackMode=off` なら intentionally unmanaged、report なら fake corepack の version 行を表示すること。
  corepack が PATH に無いとき(#500): Node 26 の node なら report は install の案内つきの ok で warn を出さず、Node 24 と
  版を読めない node は `corepack not found` の warn、`corepackMode=enable` は Node 26 でも install と `corepack enable` の
  案内つきの warn。fake の node と、node と corepack を除いた hermetic な PATH で回す。
- いずれの場合も doctor が exit 0 を維持すること(report-only)。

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

`install-packages.sh` の gate と fail-closed 契約を検証する。source→capability の対応、
`profile_installs_source` が personal のみ install を許し work 系は許さないこと、profile 未解決 / 未定義時の
拒否(exit 1 と診断文言)、解決済み work profile の dry-run が全 entry を not granted で skip して 0 件を
計画し、manager を一切呼ばないこと(呼び出しを記録する fake manager を PATH に前置。gate を通る entry が
0 件なら fail)を確認する。installer の run には空の fixture HOME を渡し、実 home の設定を読ませない。

`test-inventory.sh` はこの test から実行する inventory 回帰検証で、単独でも実行できる。fake manager だけを PATH に置き、Go toolchain 自動取得の抑止、GOBIN / GOPATH の PATH 外 executable の再 install 防止、PATH 上にだけある Go の copy は導入済みとみなさず Go の bin dir に入れること(#305)、Go の bin dir の中の実行できる file への symlink は導入済みとし、指す先の無い symlink は導入済みに数えないこと(#724)、inventory の取得・解析失敗時に install しないこと、doctor の INCOMPLETE / exit 0 と成功 source の検査継続、track-only / manual entry の skip、`track_only` の typo・空の文字列・null を拒み、anchor・別名・マージ (`<<`) を使う catalog ではすべての entry を拒み、doctor の drift も判定を飛ばすこと(#577 / #724)、manager 不在 source の skip + warn、install 失敗の集計と exit 1(#333)を確認する。成功するはずの run が非 0 で終わったときは、その出力と step 名・exit code を出して止まり、`test-install-packages.sh` も fail の行を出す。実 manager・実 install・実 home は使わない。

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
  絶対 home path・host 名は入れない)生成 → **self-check**(verify / restore と同じ `check_manifest`
  を staging に当てる。不合格なら `--out` も `.partial` も書かず marker も更新せず exit 非 0、#224)
  → 確認 → `tar | age -r recipient` を pipe(平文 tar をディスクに残さない)→ `--out` へ書き出し(`--out` は file の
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

`private-backup.sh` の round-trip と安全性を hermetic に検証する(fixture HOME・fake chezmoi で
gate profile を与える・throwaway age 鍵)。実 home には触れない。`age` / `age-keygen` が無い環境
では、手元は skip(exit 0)、CI(`CI=true`)では fail(exit 1。workflow の age の導入が消えても green に
ならないように、#330)。この規則自体も、age の無い PATH で suite を走らせ直して確かめる。

```sh
./scripts/test-private-backup.sh
```

検証内容:

- suite 自身が中断されたとき(TERM)、background の case の process の木を残さず、fixture を消すこと(#413。test-lib.sh の
  `check_suite_interrupt`。cleanup は登録した PID ではなく全部の子を止める)。fixture に権限の無い dir が在っても消すこと
  (case 22・39 のような権限を外す case の途中の中断。cleanup は先に mode を戻す。root では skip。#440)。
- backup がアーカイブと machine-neutral marker(絶対 home path を漏らさない)を書くこと。
- `-` で始まる `--out` の値は拒否し(#330)、`./-archive.age` と書けば archive を書いて、marker の archive が
  `-archive.age` になること(doctor が読む形。#444)。
- verify が正アーカイブを受理し、wrong identity / 改竄アーカイブを拒否すること。
- `--identity-command`(op seam)経由でも verify できること。
- manifest 不整合(checksum mismatch / 台帳外ファイル / symlink 混入)を検出すること。case の manifest は手書きで、
  元の宣言の mode(checksum の case は `600`、台帳外ファイルの case は `644`)をそのまま持つ。file の mode は umask で
  決まるので、umask によっては case 自身の不整合の隣に mode の食い違いも乗る(台帳外ファイルの case は umask 002 で
  mode mismatch も出て、その隣でも台帳外を報告すること)。checksum の case は umask 022 / 002 で sha と mode の両方が
  食い違う状態を保ち、報告する理由が checksum であること(mode を先に見る検査では理由が変わる)。
- 通常の file の mode を持たせた hardlink の header(python3 で byte 単位に作る。無ければ手元は skip、CI では fail。#484)を verify が拒否すること
  (bsdtar では展開後の検査で、GNU tar では展開前の一覧の検査で)。展開後の検査を private-backup.sh から取り出し、
  symlink・fifo・hardlink を拒否し、通常の file と dir の tree を通し、辿れない dir を拒否することを、戻り値と message の両方で直接
  確かめる。mode 000 の dir(中に file)を残す archive を verify が拒否し、その後に temp が中身ごと消え、archive 由来の名前が
  出ないことも確かめる(root では飛ばす。#335。python3 が無いときは hardlink の case と同じ扱い)。
- 拒否 profile(work)では backup が実行拒否し、アーカイブを書かないこと。
- environmentKind の実行時の拒否(#357): work に `allowSecretsAccess=true` を入れた repo の copy(copy の
  validate-policy が同じ data を拒否することも確かめる)では、backup / verify / restore `--apply` が
  environmentKind の拒否行で exit 1 になり、age を呼ばず、archive を書かず、marker も restore 先も変えないこと。
- 非コミットの local 補足にある unsafe path(`..` 等)を skip し、baseline は捕捉すること。
- local 補足リストの構造不正(#246): path の無い entry・category の `|`・path 内の改行・list の代わりの scalar
  (`backup_paths: false`)があれば、`backup-paths entry invalid` で backup ごと fail し、archive も partial も
  marker も書かないこと(個々の unsafe path を skip する上の扱いとは別)。`|` を含まない自由な category label は通り、
  宣言どおり manifest に記録されること。
- recipient の指定(#330): 既定の recipient file と `--recipients-file` はそれぞれ verify の通る archive を作り、
  recipient の未指定(平文にはしない)・存在しない `--recipients-file`・2 つの flag の同時指定は usage error(exit 2)で、
  理由の行を出し、archive も partial も marker も書かないこと。
- ほかの引数の検査も usage error(exit 2)で理由の行を出すこと(#468): backup の `--out` の欠落と未知の引数、
  verify / restore の identity の二重指定、verify の identity の欠落、存在しない archive・restore 先・identity file
  (decrypt_and_extract の 2 を verify / restore がそのまま返す)。restore の run は `--apply` で、空の restore 先に
  何も書かないことも確かめる。
- restore が dry-run では何も書かず、`--apply` で原文どおり復元すること。
- restore の上書きで既存ファイルを timestamp 退避すること。`--skip-existing` で既存を触らないこと。
- restore が **symlink 化した親ディレクトリ経由の書き込みを拒否**し escape しないこと。
- restore が復元先と退避先に新しく作る親 directory が 0700 であること(#295)。
- `--out` は file の path で、既存の directory と directory への symlink を書き込みの前に拒否し、引数の検査の後に
  directory が現れる競合(fake の `mv`)でも成功を表示しないこと。既存の regular file は上書きできること(#298)。
- `--out` が marker と同じ file (同じ path、`..` を含む書き方、相対 path と継承した `CDPATH`、大文字小文字だけが違う名前、marker への
  symlink) なら、staging の前 (mktemp の前) に exit 2 で拒否し、marker を残すこと。marker がまだ無い home でも同じで、dir の無い home の
  絶対 path・相対 path・大文字小文字だけが違う dir の名前、dir だけがある home の `CDPATH`・大文字小文字・Kelvin の記号 (U+212A)・`PERL_UNICODE=A` の下の U+017F、cd -P が入れない親を別の綴り
  (symlink) で指す path を確かめる。
  archive の rename の後に marker の path が archive を指すようになったときは、exit 1 で archive を残し、marker を更新せず、一時 file を
  残さないこと(#717)。
- restore が verify 不合格アーカイブ / 拒否 profile では復元を拒否すること(verify 不合格の `--apply` は exit 1 で、
  restore 先を変えない)。
- group 書き込みの file(664)が backup → verify → restore で mode を保つこと(#141)。展開の `-p` や `cp -p` が
  落ちたことが見えるように、3 つとも umask 022 で走らせる(umask 002 では `-p` が無くても 664 のまま)。
- local 補足リスト自体が payload として canonical path(`.config/dotfiles/backup-paths.local`)に
  捕捉され、restore が dry-run で計画し `--apply` で内容と mode ごと復元し、復元した home からの
  再 backup が local 対象と補足を 1 回ずつ含むこと(#208。archive 最上位の旧形式 copy は作らない)。
  `--local-supplement` の source path は manifest に載らず、復元先も canonical path であること。
  既存の補足は退避 / `--skip-existing` の規則に従うこと。補足が自身の path を宣言しても entry / file が
  重複しないこと。改竄された補足 payload を verify が拒否すること。
- backup が暗号化前に staging を自己検証すること(#224): 正常 run で self-check の section と
  `verified N file(s)` が出ること。PATH 先頭の fake `cp`(実 cp の後に staging 側の copy だけを改竄)で
  manifest と staging がずれると、`checksum mismatch` で拒否し、`--out` も `.partial` も作らず marker が
  前回のまま・exit 非 0 であること(script に test 用 backdoor は無い)。
- directory 列挙の途中失敗を無警告の成功にしないこと(#242): PATH 先頭の fake `find`(fixture の directory
  にだけ部分 NUL 一覧を出して exit 1、他は実 find に委譲)で、列挙できた file は捕捉しつつ
  `directory enumeration incomplete` と `capture INCOMPLETE` を warn し、skip 1 件を計上し、marker の
  `capture_incomplete` が true になること。正常 run では false。その archive の verify は通ること
  (整合と完全性は別)。列挙の失敗・読めない file・検索できない directory の下の宣言が同じ run で重なれば、
  warn はそれらを and でつないで全部を名指しすること(2 つの run と 3 つの run。#398 review・#414)。
- 平文ができた後の中断で temp に何も残らず、同じ signal で終わること(#358): backup / verify / restore を `set -m` の
  background job(自分の process group)にし、SIGINT / SIGTERM それぞれで 4 種の run を回す: once(1 回)/ twice(後始末の
  途中にもう 1 回)/ every(temp 配下の削除のたびにもう 1 回 = key の押しっぱなし)/ rmfail(1 回。temp 配下の最初の削除が
  signal なしに失敗する)。正常終了の後始末も 2 種の run で確かめる(#358 review): endsig(manifest 検査では送らずに正常
  終了まで進め、EXIT の後始末の temp 配下の削除のたびに 1 回)/ endrmfail(その後始末の temp 配下の最初の削除が signal
  なしに失敗する。signal を使わないので INT の回だけ)。signal は run の中から送る(timing の窓を作らない): PATH 先頭の
  fake `yq`(temp への manifest 検査 = 平文が揃った時点で中身を記録してから group へ。正常終了の run は記録だけ)と fake
  `rm`(temp 配下の削除 = 後始末の途中で自分を含む group へ送り、自分に届いてから本物の rm に渡す。自分に送った
  signal は kill が戻る前に届くので、待たない。signal で死ぬ rm はそこで死に、無視する rm は削除を続ける)。
  backup の一覧 file 3 つも専用 TMPDIR の下に作られる(#372。作り方は下の bullet)ので、
  消し忘れは残留の検査に映る(Codex review R5)。backup の run は、その 3 つが manifest 検査の時点で専用 TMPDIR にあったことも確かめる。
  中断の run は、終了後に専用 TMPDIR が空で、rc が 130 / 143 で、python3 の wrapper を親に
  して記録した waitpid の終了状態が `exit 130` ではなく signal であること。rmfail は失敗した削除の warn も確かめる。正常
  終了の run は、rc 0 で終了状態が `exit 0` であること(signal は捨て、削除の失敗は warn だけで終了状態を変えない)。endsig
  は TMPDIR が空、endrmfail は失敗した temp だけが残り(warn がその path を名指しする)、後続の削除は済んでいること。
  変異での検出(bash 3.2 / 5 とも): main の版(EXIT trap だけで、後始末の間も INT / TERM を通す)は twice / every / rmfail
  の 18 case と endsig の 6 case、endrmfail の backup が fail(once は bash が EXIT trap を走らせてから死ぬので区別できない)。
  INT / TERM の trap だけを外す(EXIT の trap は無視を保つ)と rmfail の 6 case が fail。再送を exit に替えた実装は中断の
  24 case すべてが fail。後始末の間も INT / TERM を通す実装(3 つの trap とも)は every と endsig の 12 case が平文を残して
  fail(bash 3.2 は signal で終わり、bash 5 は signal のたびに trap をやり直して期限で kill される)。EXIT の trap だけが
  通す実装は endsig の 6 case が signal で終わって fail(temp は INT / TERM の trap が空にする)。削除の失敗を errexit に
  任せる実装は rmfail と endrmfail の backup の 3 case が exit 1 で終わって fail。失敗した削除で後始末をやめる実装は
  endrmfail の backup だけが self-check の dir を残して fail(中断の run は EXIT の trap が後始末をもう一度回すので通る)。
  `remove_workdir` が残りを warn しない実装は rmfail と endrmfail の verify / restore の 6 case が fail。一覧 file の削除を
  外す実装は backup の 11 case(endrmfail を含む)が一覧 file を残して fail(一覧 file が TMPDIR の外にあった #372 の前は macOS
  で通っていた)。一覧 file を専用 TMPDIR の外に作る実装は同じ 11 case が「3 つが TMPDIR に無い」で fail。通す実装と
  errexit を併せた形(#358 review の前)では every / endsig の 12 case と rmfail / endrmfail の backup の 3 case が fail し、
  bash 3.2 では加えて twice の SIGINT の backup が exit で終わって fail する(bash 5 の twice は通る)。wrapper が SIGINT を既定に
  戻すので、非対話 shell の background list(`… &`)として suite を起動しても走る。python3 が無ければ手元は warn して
  skip、CI(`CI=true`)では fail(age が無いときと同じ形。#330)。
- backup の temp の置き場所(#372・#398): 一覧 file 3 つ・staging・self-check の dir は TMPDIR の下の template から作ること。
  BSD の mktemp(macOS)は template が無いと TMPDIR を見ずに user ごとの temp dir に作るので、一覧 file 3 つが呼び出し側の
  決めた TMPDIR の外に出て、KILL ではそこに残っていた。GNU の mktemp(CI)は template が無くても TMPDIR に従うので、file の
  できた場所ではどちらの platform でも区別できない。PATH 先頭の `mktemp` が呼び出しごとの最後の引数を記録し、どの呼び出しも
  run の TMPDIR の下の template を名指しすることを確かめる。例外は捕捉した設定の中身を平文で持たない 2 つ(暗号化した
  archive と、日時や件数を書く marker の記録)で、rename で置き換える先と同じ file system に置くため、`--out` の隣の
  archive の dir(`<out>.partial.XXXXXX`)と marker の隣の一時 file を、その正確な template でだけ許す。呼び出しは 7 回以上
  (TMPDIR の下の 5 つと隣の 2 つ)で、run の後に TMPDIR が空で、隣の 2 つも残らないこと。
- 名前が `-` で始まる directory の下の file(宣言した file と、宣言した directory の配下)を backup → verify → restore で
  往復できること(#414。staging の親を dirname で切ると option と読まれて backup ごと止まっていた)。
- 検索の権限が無い directory の下の宣言(直接と、そこへの symlink の経由)を「不在」と扱わず、`capture INCOMPLETE` と marker の
  `capture_incomplete: true` にすること(#414)。対照として、本当に無い宣言(検索できる directory の下・無い directory の下・
  dangling な symlink の下)は通常の skip で、捕捉は complete のまま。
  権限の効かない root では飛ばす。
- archive の rename の後の失敗(#414): PATH 先頭の fake `rmdir` / `mv` で、partial dir の削除の失敗・marker の rename の失敗・
  rename の直前に marker の path が directory に変わる場合を作り、新しい archive が残り(verify が通る)、前回の marker が
  残る(directory に変わった場合は拒否して中を空にする)、exit 非 0 で、一時の file と dir が残らない(run ごとの TMPDIR が空)ことを確かめる。
- local 補足を確かめられないとき(#421): 検索の権限が無い directory の下の補足(既定の場所と `--local-supplement`、
  相対 path は検索できる同名の directory を持つ `CDPATH` を継承させても)と、regular file に辿り着かない補足の symlink
  (dangling、検索できない directory の中への link。既定の場所と `--local-supplement`)は exit 1、`--local-supplement` の
  path に file が無ければ exit 2 で、どれも `mktemp` を呼ばず(PATH 先頭の spy で観測)、archive を書かず、marker も
  変えないこと(以前は「no local supplement」で続け、補足だけが宣言する file が欠けた archive を complete と記録していた)。対照として、
  既定の補足と在る `--local-supplement` は読まれて補足の宣言する file が archive に入り、既定の場所に補足が無いときは
  補足なしで続けて complete のまま。権限の効かない root では検索の権限の case を飛ばす。

## test-secrets-gate.sh

private-backup の runtime gate(issue #60)を検証する。backup / restore は host の
**実 profile** が `allowSecretsAccess=true` のときだけ実行できる。gate は fail-closed で、
profile を解決できない・未知の profile・`true` 以外の値はすべて拒否する。

```sh
./scripts/test-secrets-gate.sh
```

検証内容:

- `profile_allows_secrets_access` が `allowSecretsAccess=true` の profile(personal)だけ許可し、
  `false` の profile(work)と未知 profile を拒否すること(vacuously true にしない)。
- chezmoi が見つからないとき `resolve_runtime_profile` / `require_secrets_access` が fail-closed で
  拒否すること(default profile に倒さない)。
- environmentKind の実行時の拒否(#357): repo の copy の gate が、work に `allowSecretsAccess=true` を入れた
  data・YAML の alias で personal の map を流用した work・sandbox に付け替えた personal・未知の kind を、
  validate-policy を経ずに environmentKind の拒否行で拒否し、`profile_allows_secrets_access` も許可しないこと。
  未改変の copy の gate が personal を許可すること(control)、alias と sandbox の copy では copy の validate-policy も
  同じ data を同じ行で拒否すること(静的な検査と gate が alias を同じに読む。sandbox の行は test-policy.sh が部分一致でしか
  見ないため。work の data の同じ検査は test-private-backup.sh の 9b が同じ fixture で持つ)、`set_environment_kind`(test-lib.sh)が
  未定義の profile と environmentKind の無い profile で fail して file を変えないことも確かめる。
- chezmoi が profile を解決できる環境では、gate の判定が profiles.yaml の
  `allowSecretsAccess` 宣言値(yq 直読みの独立期待値)と一致すること
  (より緩くならない。chezmoi 不在の CI では skip)。

実 profile は `chezmoi data` から取得し、CLI 引数では渡さない(呼び出し側が gate を
より緩い profile に誘導できないようにするため)。

## test-render.sh

chezmoi で各 profile を throwaway destination に render(apply)し、managed target 一覧を期待値と比較する。実 home には触れない。

```sh
./scripts/test-render.sh
```

検証内容:

- 全 profile が template エラーなしで apply できること。
- 各 profile の managed target 一覧が期待値と一致すること(profile を追加・変更したら期待値の更新が必要)。apply が
  home に書いた entry がすべて managed target 一覧に含まれること(work では `~/.config/opencode` が作られない、など。
  空に render される managed target は書かれないので、一致ではなく包含を見る)。
- render した mise config が `go.set_gobin = false`(GOBIN を設定させない)で、`.zshenv` が `~/go/bin` を PATH の末尾に足すこと(#305)。
- render した `.zshenv` が `export E2E_TELEMETRY_DISABLED=1` の行を持つこと(#698)。
- render した mise config が `auto_install`・`exec_auto_install`・`task.run_auto_install`・`not_found_auto_install` をすべて false にし、入っていない runtime を勝手に install しないこと(#333、#626)。
- allowlist 契約(#207): source の複製に未宣言の root file / subtree / 宣言済み directory 配下の
  sibling を置いても、全 profile で managed set が期待値のままで、apply がそれらを作らず、
  home に既にある未管理 file にも触れないこと。
- 宣言忘れの検知(#207): 実 source の全 entry(`.` 始まりと repo 管理 file を除く)を
  `chezmoi target-path` で target に変換し、全 module の宣言 path ∪ 祖先 directory に含まれること。
  未宣言 entry を置いた複製ではこの検査が fail すること(空振り防止)。未使用の chezmoi source
  種別(`run_` 等の属性 prefix、`.chezmoiscripts` 等の special file)は fail すること。例外は path で名指しした
  `dot_claude/modify_settings.json.tmpl`(#360)だけで、ほかの `modify_` の file は fail すること。
- typo profile が known profile 一覧つきのエラーで fail すること。
- profile 未設定が init 誘導メッセージで fail すること。
- 非対話 init(`--promptString profile=<name>`)が動くこと。
- profile 無回答の init が fail すること(default を持たない)。`--promptDefaults` を付けて default のある prompt には
  default で答えさせ、閉じた stdin で profile の prompt(`promptStringOnce`)が失敗することを見る(flag なしでは default の
  有無に関係なく EOF で失敗するので、default の復活を捕まえられない)。
- README Quickstart の最小 Git apply(#241): README に `mkdir -p ~/.config` と
  `chezmoi apply --source ~/dotfiles ~/.gitconfig ~/.config/git-profile ~/.config/git-profile/identity-reset.gitconfig`
  の 2 行が exact にあること。その 3 target だけを apply すると `~/.gitconfig` と identity reset の 2 file だけが
  配備されること。
- typed boolean guard(#206): validate-policy を通さずに chezmoi を直接使う場合も、profile の capability・module の
  `requires:`・schema の `implemented:` に文字列 `"true"` / `"false"`・数値・null・配列・map を置くと、apply が
  型エラーで fail して hook 登録(`~/.claude/settings.json` / `~/.codex/hooks.json`)を作らないこと。両 template の
  execute-template も同じ型エラーで fail すること。
- typed enum guard(#264): 同じく chezmoi を直接使う場合も、enum capability(`codexReviewEffort` /
  `codexWorkerEffort` / `npmHardeningMode`)が schema の値以外(未知の文字列・大文字違い・boolean・数値・null・
  配列・欠落)なら apply が fail して Codex の profile file を作らないこと。両 profile file template の
  execute-template も同じエラーで fail すること。
- home path の escape(#329): JSON の特殊文字と shell の特殊文字(`"` `\` `&` `<` `'` 空白 `$`)を含む home で
  render しても、`~/.claude/settings.json` / `~/.codex/hooks.json` / `~/.config/opencode/opencode.json` がちょうど
  1 つの JSON の object(`strict_json_object`)で、statusLine と各 hook の command を shell が意図した単語(path は
  1 語)に分けること。OpenCode の instructions の path も一致すること。通常の文字だけの home(固定の `/dotfiles-render-test-home`。host の `$HOME` に
  依らない。chezmoi はこの dir を作らない)では、statusLine・各 hook の command・instructions が引用符なしの
  以前と同じ文字列であること。Claude の `find` の deny は、通常の home では home の絶対 path で書いた 2 件を含み、特殊な
  文字の home では含まないこと(#642)。test-claude-settings / test-codex-settings の hook の期待値は、test-lib の
  `shell_word` / `shell_single_quote`(template と同じ規則)で host の `$HOME` から作る。
- GitHub の HTTPS の credential helper(#492): work の apply は、chezmoi の PATH に gh があり、その path が引用の要らない
  絶対 path のときだけ `~/.config/git/gh-credential.gitconfig` を出し、github.com と gist.github.com の helper の list を
  「空にしてから gh」にすること。gh が無い・空白を含む path・`enableGhCredentialHelper=false` では空に render し、前の
  apply の file を消すこと。chezmoi は絶対 path で起動し、PATH は fake の gh だけか空にする(host の gh を見つけない)。
  render した home で `git credential fill` を回し、github.com では gh だけが、別の host では system の helper だけが
  呼ばれること(system の helper は、呼び出しを記録する fixture の file を `GIT_CONFIG_SYSTEM` で渡す)。

chezmoi と jq と git が必要(chezmoi は CI では version pin して導入する)。

## test-claude-settings.sh

managed `~/.claude/settings.json` の rendered content を検証する。throwaway repo copy で
capability(`enforceAiSandbox` / `gateGitHubMcp` / `gateUnusedClaudeMcp`)を flip し、secret floor の無条件 deny
33 件と #304 の hook の skip(`git commit` / `git push` 直後の `--no-verify`・`git commit -n`)と参照先 note への Edit の deny 4 件と #530 の MCP のログインの tool(`mcp__*__authenticate` / `mcp__*__complete_authentication`)の deny 2 件と #642 の `/` と home を起点にする `find` の deny 6 件(home の絶対 path で書いた 2 件は、home の path が英数字と `.` `_` `-` `/` だけのとき)が
順序込みで常時出力されること(personal 既定では `gateGitHubMcp` の `mcp__github` と `gateUnusedClaudeMcp` の 22 件(#341・#530)を足して計 68 件。home の path に特殊な文字があると 66 件。#136 で credential-store 読取 4 件、#234 で
OpenCode の `auth.json`、#315 で gh token の表示と keychain の password の読み出し・dump・export を option の置き方の違いも
含めて追加、#639 で `cat *~/.aws/*` と AWS の認証情報の表示 2 件を追加し、#641 で ssh 鍵の `cat` も同じ形の `cat *~/.ssh/*` にした)、1Password の CLI 全体(1 件)と AWS CLI 全体(1 件、#639)と
#334 / #381 の secret を含みうる設定 file の読み取り(4 件)と #304 / #334 の作業を捨てる git と
hook の skip(71 件)の計 77 件の無条件 ask、`allow` が `mcp__pencil` と片付けの script の 1 本(#505)だけで permissions にほかの key が無いこと(key の順には依らない)、その allow の rule が配備した script の path だけに語の境界まで一致すること、deny と ask の rule を Claude Code の
docs の照合規則(`*` は空白を含む任意の文字列、末尾の唯一の ` *` は bare の command にも一致、deny → ask の順)で git の
command の集合に当てた判定(作業を捨てる形と代表的な束ね(`-uf` / `-df` / `-qf`)は ask、hook の skip は
`git commit` / `git push` の直後なら deny でそれ以外(global option・後ろや最後の語・束ね・引用の中の言及)は ask、
`--force-with-lease`・`feature-f` のような branch 名・branch の作成と切替・merge 済みの `-d`・`--soft` などの日常の git と、
`cleanup` / `restored` のように語の一部として含む commit message はどちらでもない。独立した語(`add clean support`)
として含む message は ask になりうる)、同じ照合で `aws` の command の集合に当てた判定(認証情報の表示は global option を
前や間に置く形も含めて deny、`~/.aws` の下の file の `cat` も deny、それ以外の `aws` は ask、名前の似た program と path は
どちらでもない。#639)、`~/.ssh` の下の file の `cat` の判定(option や別の file を path の前に置く形も deny、名前の似た path は
どちらでもない。#641)、`find` の判定(`/` と home を起点にする形は、home を絶対 path で書いた形も含めて deny、絞った起点と名前の似た program は
どちらでもない。#642)、gate 系 deny/ask ブロックが capability に応じて出る/出ないこと(`enforceAiSandbox=true` の deny / ask も順序込みで、allow も exact pin。`gateGitHubMcp` / `gateUnusedClaudeMcp` を false にした render は既定の render から、`gateGitHubMcp=false` と `enforceAiSandbox=true` を合わせた render は `enforceAiSandbox=true` の render から、その gate の deny を除いたものと JSON 全体で一致すること)、#93 で
取り込んだ global preference キーの保持、statusLine が `<home>/go/bin/tacho statusline` を走らせる command 型で padding 0 であること(#305 / #333)、第三者の plugin marketplace がすべて `ref` を固定し `autoUpdate: false` であること(#317)、hooks 登録(`enableGitHubIsolatedReader` の PreToolUse / `enableQualityLoopHooks` の
PostToolUse + Stop / `enableHerdrIntegration` の SessionStart / `enableToolCallRecordHook` の記録の hook / `enableJaReplyGuardHook` の Stop の 2 つ目の entry / `enableBridgeOneHook` の PermissionRequest の 2 つ目の entry(決定を返しうる PermissionRequest の hook はこれだけで、HOME が変わった path でも command は 1 語) / `enableInstructionUpdateNoticeHook` の SessionStart の最後の entry と UserPromptSubmit の唯一の entry(timeout 10、matcher と async なし。記録 hook と herdr のどちらが off でも、両方 off でも同じ形で、HOME が変わった path でも command は 1 語)。各 capability が自分の event だけを足し、全部 false で `hooks` キーが消えること。#137 / #199 / #225 / #353 / #497 / #508 / #547)を exact に確認する(personal 既定の render では `hooks` の object 全体を pin するので、entry に足された key(safe-gh の `async` や `timeout` など)も落ちる)。
managed file は modify script(#360)なので、live の file がある home への apply も確かめる: `autoMode` / `modelSettings` /
未知の key と `/model` の選択(`model`)が値も位置もそのまま残る、managed の key の古い値は render に戻り要らない
`sandbox` は消える、2 回目の apply で byte 単位で変わらず `chezmoi diff` が空、object の key の順だけ違う値は live の
byte のまま残る、`model` が無ければ template の値が入る、hook の capability が全部 false なら live の `hooks` が消える、
capability で出し入れする top-level の key が script の削除の一覧(`hooks` / `sandbox` / `env`)と同じ、ちょうど 1 つの JSON の
object でない live の file(配列・壊れた JSON・空白だけ・object 2 つ・改行だけ・NUL を含む。末尾の NUL も)は apply を止めて
byte 単位で変えない、UTF-8 でない byte を string に含むだけの live の file は UTF-8 の locale でも apply が通り byte 単位で
変わらない、file の無い home への初回の apply の直後も `chezmoi diff` が空で 2 回目の apply が byte を変えない(chezmoi は script に
command を `CHEZMOI_COMMAND` で渡すので、diff と 2 回目の apply の両方を走らせる)。script が
live の file のために自分で一時 file を作らず、jq の引数にも置かないこと(#446)も確かめる: `TMPDIR` が無い dir を指しても、
live の file への `chezmoi diff` は通常の `TMPDIR` のときと同じ差分を出し、apply は同じ file を書き、その後の
`chezmoi status` は空(chezmoi 自身が script を置く `scriptTempDir` は在る dir にする)。その 3 回では PATH の先頭の shim で、
mktemp が走らず(BSD の mktemp は `TMPDIR` が無いと別の dir に作る)、jq が live の file を pipe から読む(/bin/sh の bash は
here-document を一時 file に置く)ことも見る。決まった path への書き込みまでは見ない。PATH の先頭に置いた jq の shim が
記録する引数に、live の file の `autoMode` だけにある値が diff・apply・2 回目の diff のどこでも出ない(見るのは jq の引数
だけ。managed の JSON も stdin で渡すので引数に出ない。#523)。telemetry の env(#523): `enableClaudeTelemetry` を明示して
on / off にした source で、送り先の file が無い render に `env` が無いこと、file があると `env` がちょうど 5 つの変数で送り先が
file の値(前後の空白を落とす)と同じこと、送り先の host が `127.0.0.1` のときだけ `OTEL_LOG_TOOL_DETAILS` を足した 6 つに
なり、似た形の host・ほかの address・DNS の名前・`localhost` には足さないこと(#573)、ほかの key は変わらないこと、off なら file を無視すること、形の正しくない file
(空・comment だけ・値が 2 つ・認証情報・query・fragment・signal の path・別の scheme・IPv6 の literal・空白を含む・範囲外や
先頭が 0 の port・崩れた host の label・4096 byte を超える・directory)では apply が失敗し live の file が byte で変わらないこと、
受け付ける形の端(port 65535、label の中の hyphen、IPv4、port なし、末尾の slash)はそのまま使うこと、file を消すと前の apply の `env` が消えること、
live の `env` に手で足した変数が消え 2 回目の apply と diff が何も変えないこと、送り先が jq の引数に出ないこと、`env` が
capability で出し入れする key で script の削除の一覧にあること。local の allow(#538): comment と空行だけの file では
render が既定と byte で同じこと、rule は managed の allow の後ろに file の順で足され、deny・ask・ほかの key は変わらない
こと、受け付ける形の端(IPv4、label の中の hyphen、数字、63 文字の label)はそのまま使うこと、形の違う行(ほかの
tool・広い rule・`*`・label 1 つ・末尾の `.`・port・崩れた label・空白・後ろの文字・tool 名の大文字小文字・正しい行の
後ろの違う行・4096 byte を超える・ASCII でない空白 (U+3000・NBSP)・directory)では apply が失敗し live の file が byte で
変わらないこと、前後の ASCII の空白 (tab・CR・VT・FF を含む) は落とすこと、error に file と
行の番号が出て rule が出ないこと、file を消すと前の rule と手で足した allow が消えること、rule が jq の引数に出ないこと。固定の home(`/dotfiles-render-test-home`)で `enableBridgeOneHook` と `enableInstructionUpdateNoticeHook` を off にした personal の render は、
`scripts/testdata/claude-settings.personal.json` と正規化せずに byte で同じで、Bridge One を on にした render は、その file に Bridge One の entry の
行だけを足したものと byte で同じ(#508。正規化した比較では整形だけの変化を捕まえられないため)。通知を on にした render は、SessionStart の
最後に通知の entry の行を足し、その直後に同じ entry だけの UserPromptSubmit を足したものと byte で同じで、両方 on の render は 2 つを
足したものと同じ(#547)。commit された personal の render は、profile の値に合うものと byte で同じ(#510 / #547 で personal は両方 on)。
hooks の組み合わせの検査も flag を明示して off にした render を基準にするので、test は commit された値に依らない。template を意図して
変えたときは、同じ home と `enableBridgeOneHook=false`・`enableInstructionUpdateNoticeHook=false` で personal を使い捨ての destination に
render し、その `.claude/settings.json` で期待値の file を置き換える。commit された personal は両方 on なので、2 つの flag は source の
複製(`.chezmoidata/profiles.yaml`)の側で切り替える。on の期待値は render せず、test の awk が off の file に entry の行を足して組み立てる。
そのため、Bridge One や通知の entry の形を template で変えたときは、その awk も直す。chezmoi と jq が必要(render job)。

## test-codex-settings.sh

managed `~/.codex/hooks.json` と `~/.codex/rules/default.rules` の rendered content を検証する。固定の home
(`/dotfiles-render-test-home`)の personal の `hooks.json` は、commit された render も、`enableBridgeOneHook` を明示して on / off に
した render も、`scripts/testdata/codex-hooks.personal.json` と byte で同じこと(#508 / #510。Claude だけの `enableJaReplyGuardHook` と
`enableInstructionUpdateNoticeHook`(#547)も、hooks.json に名前が出ず、off にしても byte で変わらず、それだけが on なら file を作らないこと。template を意図して変えたときの期待値の作り直しは
test-claude-settings.sh と同じ手順で、`.codex/hooks.json` を写す)。hooks 登録は
Claude 側と同じ exact pin(PreToolUse は timeout 10、PostToolUse / Stop は timeout なし、SessionStart は herdr installer と同一形の
`bash '<path>' session` + timeout 10。#181 / #199 / #225)に加え、
top-level key が `{hooks}` だけであること(Codex 0.142.5 の parse 制約 #185)、既定と各 capability を切った render の
`hooks.json` がちょうど 1 つの JSON の object であること(Codex は厳格に parse する。手で comma を組む template の
区切りの誤りを、寛容な yq ではなく jq で捕まえる)、hook capability が全部 false のとき
apply 済み file が **削除される**こと(template 自己 gate)、rules baseline の exact content(read-only / local の allow 13 と、
#304 / #334 の作業を捨てる git の prompt 10・commit / push 直後の hook の skip の forbidden 2・merge / rebase / am / pull 直後の
`--no-verify` の prompt 1、#334 の secret の床の forbidden 6・prompt 3、#639 の AWS の forbidden 2・prompt 1)と gate の独立性(#139)を確認する。`codex` が install されていれば、render した rules を
`codex execpolicy check`(rules を評価するだけで何も実行しない)に当て、subcommand の直後の作業を捨てる形は prompt、
直後の hook の skip は forbidden(`git commit` の allow に勝つ)、日常の形は allow か一致なし、prefix で拾えない形
(後ろの option・global option)は拾われないことを確かめる(#304)。AWS の認証情報の表示は `aws` の直後なら forbidden で、
global option を前や間に置いた形と、ほかの `aws` の command は、`aws` 全体の prompt で受けることも確かめる(#639)。#502 の読み取りの allow(`herdr status` / `agent list` / `pane current`・`list`・`process-info`・`read`、配備した `personal-safe-gh` の絶対 path)は allow で、`herdr pane run` / `split` / `rename` / `close`・`herdr tab list`・どの形の `gh repo view`・名前だけの `personal-safe-gh` も一致なしであることも確かめる。safe-gh の path は argv の 1 要素として渡し、pin の期待値は `\` と `"` を escape した rules の文字列で組む。CI の render job は version と sha256 を固定した
codex(release の Linux 用 binary。npm は通さない)を入れてこの評価を回す(#332 F36)。CI の codex は手元の版と同じとは限らないので、
手元の codex の版が変わったときの解釈の変化は、手元でのこの test と doctor の rules の意味の検査が受け持つ。rules を変える PR は、
codex の入った手元でもこの test を回す。`codex` が無いと、
手元ではその旨を表示して飛ばし(exact pin だけが効く)、CI(`CI=true`)では fail にする(#330 の age と同じ。分かれ目は test-lib.sh の
`ci_gate` で、test-policy.sh が確かめる)。install されているのに `execpolicy check` が使えない、非 0 で終わる、decision も空の
`matchedRules` も無い答えを返す、のどれも「一致なし」とはせず fail にする。答えの読み取り(decision は allow / prompt /
forbidden だけ、一致なしは decision が無く `matchedRules` が空の配列のときだけ)は、codex が無くても固定の答えで確かめる。Codex review / worker 用 profile file(#264 / #299)は、1 行目の managed-by header・設定が capability の値
どおりであること(どちらも `model_reasoning_effort` だけ。review 用 file に `service_tier` を書かない)・全行が agent-tools の読み手(worker preflight と同じ)の top-level の形に収まること、
値が capability から来ること(別の値で render)、`off` で apply 済み file が消え他の file は残ることを確認する。
chezmoi と jq が必要(render job)。

## test-opencode-settings.sh

managed `~/.config/opencode/opencode.json`(OpenCode の permission 床・#234)の rendered content を検証する。
`permission.read` / `permission.bash` の rule map を**順序込みで exact pin**(OpenCode は last-match-wins なので
順序も契約。read = secret floor の deny 6 + `.env` 系 + #334 / #381 の secret を含みうる設定 file の ask 4、bash = 既定 ask の直後に local の command の allow 戻し 78(#381。38 command の完全一致と `… *` の組 + `git remote` / `git remote -v`)と `rg` の `--pre` / `--hostname-bin` の ask、その後に外向き・昇格と `gh *` の既定 ask と
1Password の CLI 全体と AWS CLI 全体(#639)の ask 計 8、read 系 `gh` subcommand の allow 戻し 44、末尾に env dump / gh secret・token 表示 /
ssh 鍵 / keychain の password の読み出し・dump・export / `~/.aws` の下の file の表示と AWS の認証情報の表示(#639)の deny 24 と、#304 / #334 の作業を捨てる git と hook の skip の ask 71・
`git commit` / `git push` 直後の hook の skip の deny 6。#240 / #315 / #304)、`permission.edit` が allow-all の上で参照先 note
`.agent-context.local.md` / `*/.agent-context.local.md` を deny し、名前の似た file は allow のままであること(相対・sub dir・
絶対の path に docs の glob で当てる。実行中の OpenCode での path の形は未検証。#304)、`permission.external_directory` が `ask`
に固定されていること(#315)、
`autoupdate: false` / `share: "disabled"` / `instructions` が agent-tools の運用ルール 1 件だけ(絶対 path)であること、
top-level key が `$schema / autoupdate / share / instructions / permission` だけ(provider / model / plugin / mcp / agent を
managed に書かない)、secret / email らしき文字列が無いこと、file がちょうど 1 つの JSON の object であること
(`strict_json_object`)を確認する(work で render されないことは test-render.sh の managed set が固定する)。
加えて rendered の bash map を OpenCode の規則(glob・last match wins)で評価し、doctor.sh の外向き probe と `gh` の
mutation・短縮 flag・alias、deny、維持すべき read からなる固定 command 集合の判定が、`docs/ai-policy.md` から手で書いた
期待値(allow / ask / deny。map からは導かない)と一致することを確認する(`*` 以外の pattern 文字を含む rule は fail、#240)。
加えて doctor.sh の `outward_probe_commands` / `secret_read_probe_commands` を literal に読み出し(source しない)、全 probe が
この command 集合の行にあることを機械的に確かめる(配列が読めない・行が `"..."` だけの plain な quoted 文字列の形に
完全一致しない entry があれば fail、#332)。
chezmoi と jq が必要(render job)。

## test-git-signing.sh

git-signing module の gating を検証する。`enableGitSigning` の on/off で
`~/.config/git/signing.gitconfig` が管理される/されないこと、signing mechanism
(gpg.format=ssh + op-ssh-sign)が public-safe な骨格のみであることを render で確認する。
signing mechanism の値は文字列の部分一致ではなく、render した `~/.gitconfig` の include を Git 自身にたどらせて
(`git config --global --includes --get`)`gpg.format` と `gpg.ssh.program` を完全一致で確かめる。行をコメントにした
copy と、signer を `[gpg "ssh"]` の外に置いた copy を対照にし、どちらも弾くことを確かめる(#384)。
`enableGitSigning=false` の render では、signing.gitconfig だけが落ち、`~/.config/git` 配下の別 module の file
(git-ignore の `~/.config/git/ignore`)は残ること(allowlist の祖先導出、#207)も確かめる。
chezmoi が必要(render job)。

## test-git-ignore.sh

git-ignore module(#248)を検証する。personal で `~/.config/git/ignore` が apply され work では
されないこと、managed-by header と pattern 3 行(`.agent-packets/`、`.agent-session-progress/`、`**/.claude/settings.local.json`)の
exact pin、`.agent-context.local.md` を global では除外しないこと、そして `.gitignore` を持たない
throwaway repo に対して `env -i` の throwaway HOME で `git status` を回し、agent local-only file だけが
消え通常 file は残ること(空 home の control run で全 file が出ることを先に確認し、`git check-ignore -v`
で判定源が managed file であることも確認)。session progress は root と下位の両方で
`git check-ignore -q` の exit 0 も確認する。`enableGitSigning=false` でもこの file が残ること(#207)は、同じ
flip と render を持つ `test-git-signing.sh` が確かめる。chezmoi と git が必要(render job)。実 home や実 global
git config には触れない。

## test-herdr-config.sh

herdr-config module(#261)を検証する。personal で `~/.config/herdr/config.toml` が apply され work では
されないこと(work が持つ自前の config は byte 単位で不変)、1 行目の managed-by header、TOML として parse でき
設定値が pin どおりであること(`[ui.toast] delivery = "system"` を含む。key を sort して比べる)、mode が file 0644 /
directory 0755 であること(既存 host の初回 apply で権限を変えない。apply した file の mode は apply する process の umask に従うので、
test は umask 022 に固定して確かめる。#332 F38)、隣に置いた `session.json` と log が apply で
変わらないこと(herdr の実行時状態には触れない)。chezmoi と yq が必要(render job)。実 home には触れない。

## test-codex-requirements.sh

codex-requirements module(#641)を、doctor を走らせず、`/etc` に触れずに検証する。doctor の実行経路は
`test-doctor.sh` の part 1 で active と inactive の profile を確かめる。repo の `system/codex/requirements.toml` が
`~/.ssh`・`~/.aws`・`~/Library/Containers`・`~/Library/Group Containers`(どれも directory とその下の `/**`。#686)の
`deny_read` だけを持ち(key を sort した JSON で比べる)、1 行目に
managed-by の header があること。module が paths を持たず、personal の profile だけが並べること。`codex_requirements_state` の
判定を決まった入力で(無い・確かめられない・link や file でない・root の持ち物でない・group か other が書ける・byte が違う・ok。
持ち主や mode の形が崩れた値は ok にしない)、`path_facts` を fixture の file・directory・link・無い path・入れない
directory の下の path で確かめる(root では最後を skip)。`requirements_bytes_same` を、同じ・違う byte、link(辿らない)、
FIFO(読まない)、無い file、読めない file(`cmp` の 2 は未確認)、link の repo の file で確かめる。判定の変異(root の判定・
書き込みの判定を外す、比べられないときを ok にする、link を file と読む、`cmp` の 2 を「違う」と読む、repo の file の link を
比べる)で落ちることを確かめてある。各状態から doctor の報告への対応は `report_codex_requirements_state` を通し、
報告の段と文言、action に添える install / repair の command を確かめる。

## test-lima-dns-forward.sh

doctor の otel backend の節の、Colima の VM が DNS の 53 番を host に転送し続けていないかの確認(#676)を、lsof・Colima・doctor を
走らせずに検証する。doctor の実行経路は `test-doctor.sh` の otel backend の case で確かめる。`lima_dns_forward_state` を決まった
lsof の出力で確かめる: exit 0 で process が 1 つ以上ある一覧に、`limactl` の TCP の 53 番の socket があれば forwarded(process ごとに
1 行、address は並んだ順)、無ければ clear(ほかの command の 53 番、ほかの port の `limactl`、末尾が 53 なだけの port は数えない)、
それ以外(答えが無い、exit が 0 でない、何も一覧しない、lsof の field でない行、process より前の field、数字でない pid)は
unchecked。一覧の形(process ごとに数字の pid の行、空でない command の行 1 つ、数字の descriptor の行と `<address>:<port>` の name の行の組 1 つ以上)から外れた記録も unchecked にする(command の行や socket の無い process、空・2 つ目・socket の記録の中の command の行、descriptor の行の無い name、name の無い descriptor、空・数字でない descriptor、空・port の無い・address でない・空白を含む・相手のある(`->`)name)
(clear や forwarded にしない。PR #689 の Codex の review)。`lima_instance_presence` を fixture の directory で確かめる(instance の
directory があれば present、Lima の directory が無い・instance が無い・`colima` という file だけなら none、一覧できない・file が
置かれている・無いと言い切れないなら unchecked。root では一覧できない case を skip)。`lima_instance_for_pid` を fixture の Lima の directory で確かめる(`ha.pid` に pid がある instance の名前。改行の無い
最後の行も読む。`colima` / `colima-<profile>` でない directory、directory や pid の file への link は取らない)。
`lima_vm_restart_steps` が docs/otel-backend.md の手順(default の VM の brew services の有無、`ci` の `--save-config=false`、
`ci` の自動起動の plist があれば bootout・stop・bootstrap、
ほかの profile は shell 用に quote、名指しできなければ `colima list`)を返すこと、`report_lima_dns_forward` が clear を ok、
forwarded を process ごとの action(override の file が無ければ `chezmoi apply` が先。自動起動の下の `ci` の VM は、走っている job が
切れると添える)、unchecked を lsof の exit を添えた warn に
する(ok にしない)ことを確かめる。判定の変異(port の照合を緩める、command を見ない、exit 1 を通す、空の一覧を clear にする、
link を辿る、instance の名前を見ない、override の apply を外す、brew services を見ない、一覧の形の検査(pid・command・descriptor・name の値と並び、socket の無い process、最後の socket)を 1 つずつ外す、一覧できない directory を
none にする、無いと言い切れない path を none にする、自動起動の plist を見ない)で落ちることを確かめてある。

## test-streamdeck-heal.sh

`streamdeck-heal` module(#653)の道具を検証する。実 home には書かない。`system/streamdeck-heal/reenum.c` の 1 行目の managed-by の
header、module が plist と wrapper の 2 つの path だけを持ち(道具は置かない)、personal の profile だけが並べること。`streamdeck_heal_tool_state` を fixture の path で確かめる:
道具が無い → missing(無いと言い切れなければ unchecked)、repo の元のコードを読めない → unchecked、link・directory・実行の bit の
無い file・記録が無い・link・空・読めない・小文字の sha256 1 つと最後の改行だけでない(2 行目、後ろの文字、NUL。sha256 の直後で終わる NUL も)→ broken、別の sha256 → stale、記録が一致する通常の実行
file(最後の改行が無くても)→ current。読めない記録で stderr に何も出さないこと。`report_streamdeck_heal_tool` の各状態の段と文言、
action の組み立ての手順。`streamdeck-heal-build.sh` を、PATH の先頭の fake の `uname` / `xcrun` / `clang` と fixture の HOME で
確かめる: 組み立てると道具(0755)と記録を置き doctor の判定が current、2 回目は入れ替える、`.new` を残さない、`--check` は何も
置かない、macOS でない・clang が無い・compiler が失敗する(置いてある道具と記録はそのまま)・置き場に directory か link がある
(そのまま残り、link の先に書かない)・`~/.local` や置き場の directory が link か file(link の先に何も書かない)→ 何も置かない、
rename の前の失敗(fake の `chmod`)→ `.new` を残さず、置いてある道具と記録はそのまま、記録の rename の失敗(fake の `mv`)→ `.new` も
記録も残さず doctor の判定が broken、知らない引数 → usage の誤り。macOS で clang があれば、本物の
compiler で `--check` をかけ、元のコードが警告なしに組み立つことも確かめる(Linux と、clang の無い手元の macOS では skip。macOS の CI
では clang が無ければ fail にする。`ci_gate`、#716)。続けて fixture の HOME に本物の組み立てをかけ、doctor の判定が current になることを
確かめる(道具は走らせない)。道具の main は `testdata/streamdeck-reenum-stub.c` の harness で走らせる。harness は `reenum.c` を
include し、道具が呼ぶ IOKit の関数をすべて stub に置き換え、IOKit を link しない。stub の無い呼び出しは link で失敗するので、
機器にも registry にも届かない。本物の判定が通るので、終了の値・出力・stub への呼び出しで次を確かめる(#714)。一覧は 1 台・2 台で
0、0 台で 3、id を読めない機器があれば 2 で id を作らない、探せなければ 2、列挙の途中で iterator が無効になれば 2、iterator の無い
検索は 3。`--reenumerate <id>` は、その id の 1 台だけを数え終え、iterator が有効かを聞いてから開き(0)、入れ替わり・2 台目(前でも
後でも)・0 台・iterator の無い検索は何も開かずに 4、id を読めない機器・探せない・列挙の途中で iterator が無効になったとき(その id の
機器を取った後も)は 2、開けない・plug-in を作れない・再認識の失敗は 1。16 桁の id も同じ機器に読み戻す。一覧の形でない id(大文字・先頭の 0・桁の過不足・空白・符号・空の
文字列・2 つ)と知らない引数は、探す前に usage の誤り(64)。どの case も、渡した object をすべて release する。fake の `clang` は組み立てのたびに中身の
違う道具を書く。2 回目の組み立てで道具そのものが新しい組み立ての file に入れ替わること、rename 前の失敗では古い道具が残り、
記録の rename の失敗では新しい道具が残ることを、中身の比較で確かめる(#716)。判定と script の検査を 1 つずつ
外す 18 通りの変異で落ちることを確かめてある(記録を 1 行目だけ読む変異と、長さを byte で数える `LC_ALL=C` を外す変異は、ほかの検査が同じ入力を弾くので落ちない)。

plist と wrapper(#653 の 2 つ目の PR): managed-by の header、plist が決まった key と値だけを持つこと(`python3` の plistlib で読み、
30 秒ごとと読み込んだときに起こす)、home の path を持たないこと、wrapper が `/bin/bash` で両方の shell で parse できること。wrapper の
動きを、fixture の HOME、fake の道具(一覧と再認識を file から答え、呼ばれた引数を残す)、fake の `osascript` と `sleep` で確かめる:
道具やアプリのログが無い → 何もしない、初めて → 書き終わった行の終わりを控えるだけ(書き途中の失敗の行は、書き終わってからかける)、
新しい失敗の行 → 一覧・試みの記録・再認識・一覧で、記録に id が入りシリアル番号が入らない、新しい行が無い・失敗でない行・ほかの `FAILED`(Ignore error)→ 何もしない、書き途中の行 → 待って、
書き終わってからかける、入れ替わったログ(inode)・短くなったログ → 先頭から読む、読めない状態 → ログの終わりから始め直す、
機器が無い → かけずに記録、30 分に 3 回の後の 4 回目 → 止めの file・記録・通知でかけない、止めの file がある間 → 何もしない、
30 分より前の回は数えない、道具の場所の link → 走らせない、機器が 2 台 → かけずに記録、記録が directory・書けない・読めない →
かけない、状態を保存できない → かけず、保存できるようになってから 1 回だけかける、NUL を含む書き途中の行・書き終わった行 →
読む位置が行の途中に入らない、記録にこの job の形でない行 → かけず、読む位置も進めない(試みが 1 回の記録を直すと 1 回だけかける)、
記録を読めない間の失敗の行 → 読めるようになってから 1 回だけかける、読む途中で入れ替わったログ(fake の `tail`)→ 何もせず位置も
進めず、次の起動から新しいログの失敗の行に 1 回だけかける、種類が 1 文字壊れた記録の行・id の形でない試みの行 → かけない、
どの file にもアプリのログ(シリアル番号)を書かない、同じ inode のまま短くされ元の位置より先まで書き直されたログ(先頭の
4096 byte を残したものも)→ 位置までの cksum の違いで先頭から読む、読む途中でその場で書き直されたログ(fake の `tail`)→ 何もせず位置も
進めず、次の起動から 1 回だけかける、前の回の後に失敗の行が足されてから入れ替わったログ(`StreamDeck.1.log`・`.2.log`、書き途中の
最後の行も)→ inode で見つけて 1 回だけかける、2 回入れ替わった間のログ(前に読んだのが `.2.log`、間のが `.1.log`)の失敗の行 → 1 回だけかける、前に読んだより古いログ → 読まない、
古いログを読む途中の入れ替わり(fake の `tail` が `.2` を `.3` へ、`.1` を `.2` へ移す)→ 何もせず位置も進めず、入れ替わりが済んだ後に
1 回だけかける、入れ替わった古いログが無い・位置までの中身が違う → 読まない(PR #691 の Codex の review)。
書けない記録の fixture では、doctor が書き込みの権限を戻す action を出し、その手順の後も直近 30 分の試みが数えられて、待っていた
失敗の行で 4 回目をかけずに止まることも確かめる(#715)。

fake の道具は本物の契約に合わせ、一覧で出した 1 台の id を `--reenumerate <id>` で受けたときだけかけ、ほかは exit 4、引数の数の
誤りは 64 を返す。道具には一覧の id だけが渡り、記録の `before=` もその id になる。一覧の後に 2 台目が来た・入れ替わった・抜けた →
かからず `result rc=4`、#714 より前に組み立てた道具 → id を断って `result rc=64`(#714)。再認識後の一覧が id を出してから exit 2 で
終わる → `result rc=<再認識の値> after=-` の後に `list-failed rc=2`。一覧の失敗(exit 1・2)→ `list-failed rc=<n>` で
試みを記録せず位置は進める、一覧が exit 0 で id を出さない → `list-failed rc=0`、再認識の失敗 → `result rc=1`。失敗した試みは
回数に入り、一覧の失敗は入らない(#716)。止めの file を作れないときは、fake の `mv` が state の保存の直後に state の directory を
読み取り専用にして再現する。このとき記録と通知は `stop-failed` で止めたとは言わず、doctor は warn を出し、作れるようになると
次の失敗で止まる(#715)。`report_streamdeck_heal_history` は各状態を確かめる。止めの file を消す action の文言、書けない記録の
`chmod u+w` の action、ほかの user の file の action(test で作れないので、持ち主の判定を差し替えて分岐を通す)、書けずに形の違う行もある
記録は退避の action だけになること、最後の `stop-failed` の warn を含む。ほかの user の file の手順は、doctor が出す command を fixture で
走らせる。決まった名前の `.new` にある link とその先を変えず、行を残して書ける file にし、一時 file を残さない。コピーが失敗したときは
何も置き換えない。`stop-failed` の後に通知の失敗の行が
あるとき・止めの file があるとき・後に記録があるときの扱いも見る。wrapper と報告の検査を 1 つずつ
外す 34 通りの変異で落ちることを確かめてある。互いに守り合う組(試みの記録と記録の file の検査、ログの範囲と先頭の cksum を読んだ後の
2 つの inode の確かめ、先頭の cksum と inode・大きさの比べ)は、片方だけを外す変異では落ちず、両方を外すと落ちる。
#714〜#716 で足した検査は、それぞれを外す 35 通りの変異で落ちることを確かめてある。wrapper の 10 通りは、id を渡さない、id の無い一覧
でもかける、止めの file を作れたかを見ない、記録の形に `stop-failed` が無い、一覧の失敗を `no-device` と記録する・試みに数える、再認識の
rc を 0 と記録する、再認識後の一覧が失敗しても id を使う・`list-failed` を書かない・`result` の rc を一覧の値で上書きする。doctor の 9 通りは、
書けるかを見ない、書けない記録に `mv` を出す、持ち主の判定を逆にする、停止の文言を戻す、`stop-failed` を warn にしない、形に `stop-failed` が
無い、通知の失敗の行を最後の記録とみなす、コピーの手順が決まった名前の `.new` に書く・失敗で一時 file を消さない。組み立ての 1 通りは、
古い道具を残す。道具の 15 通りは、`parse_id` が大文字・先頭の 0・17 桁・`0X` を受ける、0 台の再認識を 3 にする、読めない id を 0x0 と出す・
2 にしない、数え終える前に開く、台数を見ない、id を比べない、開いた object を release しない、余分な引数を受ける、iterator が有効かを
聞かない・無効でも 2 にしない・iterator の無い検索を無効とみなす。

## test-otel-backend.sh

otel-backend module(#514 / #517 / #525 / #541 / #658)を検証する。personal で `~/.config/otel-lgtm/` の file(compose file・
`otelcol/archive.yaml`・`grafana/provisioning/agents.yaml`・`grafana/dashboards/` の 7 つの dashboard)と Lima の override
`~/.colima/_lima/_config/override.yaml` が apply され work ではされないこと(work が持つ自前の compose file は byte 単位で不変)、
override の規則が VM の 53 番を無視する 1 つだけであること(`guestIP` を書かない。key を sort した JSON で比べる)、managed-by の header(dashboard は strict な JSON
なので description)、compose file が YAML として parse でき定義が pin どおりであること(key を sort して比べる)。
pin とは別に、定義が守る性質も確かめる: image が `name:X.Y.Z@sha256:<64 hex>`、すべての port が `127.0.0.1:` で
始まる文字列(map の形と address の省略は不合格)、host の path は許可した bind だけ(long syntax の bind で
`create_host_path: false`、source は compose の directory の下の `./...` を読み取りだけか、保管の directory
`${HOME}/.local/share/otel-lgtm/archive` を `/archive` に書き込み可。`..`・絶対 path・short syntax の bind・2 つ目の
書き込み可の bind・ほかの key は不合格)、named volume の宣言が空、権限を広げる key(`privileged`・`network_mode`・
`pid`・`cap_add` など)が無い、restart policy が `unless-stopped`、Prometheus が delta の metric を変換する
`--enable-feature=otlp-deltatocumulative`(空白で引数に分け、comma で分けた feature の名前で確かめる。#517)、
`OTELCOL_EXTRA_ARGS` が zstd の gate(`--feature-gates=exporter.file.nativeCompression`)を有効にして bind した保管の設定を指すこと(#527)、Loki が 1 年・Prometheus と Tempo が 30 日残す指定と、Pyroscope が自分の profile を送らない `-self-profiling.disable-push=true`(#528)(`*_EXTRA_ARGS` は 1 行の
文字列であることを求め(image の起動 script は `read -ra` で 1 行目だけを読む)、空白で引数に分けて、保持に関わる各 option がちょうど 1 回、
期待の `name=value` で書かれていることを確かめる。名前の書き方(`-` か `--`、`=` か次の引数)を問わず数えるので、矛盾する
重複は不合格。#520)、Loki の 1 回の問い合わせの上限を 1 年に広げる `-store.max-query-length=366d1h`(同じ数え方。dashboard の表示期間の 1 年を通すため。#532)。保管の設定は、`*/archive` の pipeline を signal ごとに 1 つ
足し(image の pipeline は、`logs` の processor の list を `[transform/agent-tool-content, batch]` に、`traces` の list を
`[transform/agent-trace-paths, batch]` にするほかは上書きしない。#564・#571)、`otlp` から `file` exporter に書き(metric は
processor なし、log は tool の中身を落とす transform だけ、trace は span の `cwd` を落とす transform だけ)、
2 つの transform は `error_mode: ignore` で statement を順番どおりに固定し、file は `/archive`
の下の別々の JSON を zstd で(`compression: zstd`、path は `*.jsonl.zst`。#527)、`max_megabytes` が 1 以上 1024 以下の整数、`max_days` が 365、`max_backups` が 0(実測で、0 は回した file を全部残す)。receivers と exporters は
配列であること(文字列の `"[otlp]"` は不合格)。provider は Grafana の provisioning の
directory に bind され、object 1 つの配列で、bind した dashboard の directory を指し、`allowUiUpdates: false`。dashboard はどれも strict な JSON
の object で、uid が file ごとに決めたもの(Codex の `ai-agents-codex`、Claude Code の `ai-agents-claude-code`(#525)、
#541 の `ai-agents-tokens`・`ai-agents-output`・`ai-agents-efficiency`・`ai-agents-sessions`・`ai-agents-usage`)、どの datasource の参照も
`loki`・`prometheus`・`tempo` の uid を持つ object(名前の文字列、Grafana の式の `__expr__` は不合格)。問い合わせる panel は
どれも datasource を持つ(row と、説明の text panel は問い合わせないので除く)。bind する dashboard の directory には、test の
一覧の 7 つの file だけがある。日ごとの panel(interval が `1d`)の問い合わせは、窓が `[1d] offset -15h` で日本時間の 1 日を
数え、`$__interval` を使わない(UTC の 0 時の区切りでは今日の分が落ちる。#541)。日ごとの panel を持つ dashboard は
timezone が `Asia/Tokyo` で、期間の終わりが `now/d`(0 時から 9 時の間も今日の点を入れる。PR #543)。問い合わせが
`tool_input` を読むのは、Collector の印(`command_git_commit` など)と組にした commit と PR の 3 つの数え方だけで、
`tool_parameters` と `arguments` は読まない(#564)。書き込み可の bind(保管)はちょうど 1 つ。mode は file 0644 /
directory 0755(umask 022 に固定して確かめる。#332 F38)。chezmoi・yq・jq が必要(render job)。実 home には触れず、
container runtime とは通信しない。

## test-ci-runner-vm.sh

ci-runner-vm module(#656)を検証する。personal で `~/.colima/ci/colima.yaml` が apply され work ではされないこと(work が
持つ自前の file は byte 単位で不変)、1 行目の managed-by の header、YAML として parse でき値が pin どおりであること(key を
sort して比べる。Colima 0.10.3 が書く key をすべて持つ。書かない key は Colima の既定になるため)。pin とは別に、守りの値を
1 つずつ確かめる: `mounts` が null(`[]` は `$HOME` を書き込み可で共有する)、`autoActivate`・`sshConfig`・`forwardAgent` が
false で `portForwarder` が none、provision の script が 2 つで、1 つ目(after-boot)が落とす address が `network.gatewayAddress` と
同じ。2 つ目(dependency)の DNS の script は、`/etc` を fixture に移し、ダミーの `ip`・`systemctl`・`sed` で動かす(#710)。IP が変わった
ときも同じときも、dnsmasq の設定と `resolv.conf` が今の IP になって dnsmasq を起動し直すこと、default route が 1 つでないか IP を
読めなければ何も書かずに失敗すること、Colima の設定がまだ無い初回は何もしないことを見る。wrapper と doctor が DNS を検査する command
(`test-lib.sh` の `ci_vm_dns_script`)も、ダミーの `getent` で動かす。`getent` が無いか、名前が無い以外の理由で失敗したら、
「引けない」と答えずに失敗することも見る。mode は file 0644 / directory 0755(umask 022 に固定)。`~/.colima` のほかの file(default の profile、lima の状態)に
触れないこと。chezmoi と yq が必要(render job)。実 home にも Colima にも触れない。

## test-ci-runner-autostart.sh

ci-runner-autostart module(#656 の後半)を検証する。personal で launchd の plist と wrapper が apply され work ではされないこと
(work が持つ自前の file は byte 単位で不変)、plist の 2 行目の managed-by の header、plistlib で読んだ key と値が pin どおり
であること(macOS では `plutil -lint` も)。pin とは別に、守りの値を 1 つずつ確かめる: home の path を書かない、PATH が
`/usr/bin` を `/opt/homebrew/bin` の前に置く、`GH_REPO`・`GH_HOST` が無い。mode は `~/Library` と `LaunchAgents` が 0700(既存の
`LaunchAgents` が 0755 でも)、plist 0644、wrapper 0755(umask 022 に固定)。ほかの agent の plist に触れないこと、`~/Library` の
無い home には 0700 で作ること。wrapper は、偽の colima と runner で、守りと DNS が確かめられたときだけ `serve` に exec し、file・runner・
start・mount の一覧・default route・規則の table・DNS のどれかが通らなければ exit 1 で runner を起こさないことを見る。止まる読み取りを
60 秒の期限が切ること(test の側で見張りを付ける)、止まった start の最中の TERM で 143 で終わり何も残らないこと、孫が出力を持った
まま残る読み取りで待たずに先へ進み、TERM を無視する孫も止まること、起動の直後の TERM でも何も残らないこと(wrapper から取り出した trap の関数が、pid を変数に持たない job を止めることも見る)、一時 directory を
残さないことも見る。suite 自身が中断されたとき(TERM)、background で起動した wrapper と偽の command の木を残さず、fixture を消すことも見る(#722。test-lib.sh の `check_suite_interrupt`。cleanup は background の wrapper に後始末の時間を与え、全部の子を止め、親が終わった偽の command も fixture の path で見つけて子ごと止めてから fixture を消す。この最後の段も単独の case で確かめる)。VM の答えは doctor の test と同じもの(`test-lib.sh`)。`test-lib.sh` の `ci_vm_case` の表は、片方だけが通すと危ない答えを並べる。share の行の形、root の行、default route の数、gateway の形、規則の table の崩れ、DNS の答えなど。その各行で、wrapper が serve するかが表の判定と同じであることも見る。doctor の側は test-doctor の CV-14 が同じ表で見るので、2 つの判定がそろう(#721)。chezmoi・yq・python3 が必要(render job)。実 home にも launchd にも Colima にも触れない。

## test-private-backup-auto.sh

private-backup-auto module(#671)を検証する。personal で launchd の plist と wrapper が apply され work ではされないこと
(work が持つ自前の file は byte 単位で不変)、plist の 2 行目の managed-by の header、plistlib で読んだ key と値が pin どおり
(`RunAtLoad`、毎日 12:00 の `StartCalendarInterval`、`KeepAlive` 無し。macOS では `plutil -lint` も)、home の path を書かず、
PATH が `/bin` を `/opt/homebrew/bin` の前に置くこと。mode は `~/Library` と `LaunchAgents` が 0700、plist 0644、wrapper 0755。
wrapper は、偽の chezmoi(`source-path` と `data`)と偽の osascript を前に置いた空の環境で、書けるが一覧できない(0300)置き場に
向けて走らせる。置き場の file が無ければ何もしないこと、使い捨ての repo の main から取り出した本物の `private-backup.sh` で
決まった形の名前の archive を 1 つ書き、復号でき、記録が complete になること、checkout の feature branch の script と未 commit の
変更が走らないこと、7 日以内は取らず、今日すでに試していれば翌日まで待つこと、一時 directory を残さないことを見る。偽の
`private-backup.sh` で、不完全・marker が別の archive を指す・捕捉の状態が無い・捕捉の状態が文字列の `"false"`・archive の名前に NUL がある・失敗(archive の
有無の両方)・exit 0 で archive が無い run を完全と数えず通知すること、置き場の file の形(NUL と、path の後の空行を含む)・置き場の directory・main の有無・
`.chezmoidata/` の無い main・main の symlink で `private-backup.sh` の前に止まること(symlink の先は走らない)、読めない記録
(JSON でない、数が文字列、結果が決まった語でない、日時が epoch と食い違う、field に改行がある(最後の field の末尾を含む)、文字列に NUL がある、`complete` なのに exit が 1 か
pending がある)を上書きせずに退避して数え直すこと、未来の日時の
記録で取ること、同じ日の 2 回目に通知しないことを見る。記録を backup の前に書けなければ取らないこと、結果を書けなければ
exit 1 で通知し記録が `started` のまま残ること、backup の途中の TERM で `started` のまま残り同じ日に取り直さないこと、
その archive を翌日の run が名前で数えること(置き場に無い名前は数えない)も見る(書き込みの失敗の case は root では飛ばす)。
chezmoi・yq・python3・git・age が必要(render job と bash32 の render group。age が無ければ CI では fail、手元では飛ばす)。
実 home にも launchd にも触れない。

## test-dev-tunnel.sh

dev-tunnel module(#706)を検証する。personal でコマンド `~/.local/bin/dev-tunnel` が実行可能で apply され work ではされないこと
(work が持つ自前の file は byte 単位で不変)、1 行目の `#!/bin/bash` と 2 行目の managed-by の header、`allow_tunnels=true` の 1 行
(source のコピーで `allowNetworkTunnels` を false にすると `allow_tunnels=false`)、render 時の home(test 専用の `HOME` で
render する)と destination の path、template の残りが無いこと。
動きは、OpenSSH 10 で実測した挙動を再現する test 用の ssh(master の状態を file に持つ。同じ転送の重複は 0、使用中のポートは 255、無い
転送の cancel は error を出して 0、`-O check` は `Master running (pid=N)`、master のいないソケットは `Connection refused`。相手側の
コマンドは `/bin/sh` で実際に走らせ、test 用の `nc` が引数を検査する)を PATH の先頭に置く。fixture の home は短い path にする。
次の設定は、ssh を起動する前に exit 2 で止めること: file が無い、symlink、知らない key、1〜65535 の外や先頭が 0 の
ポート、ポートの重複、host が 2 回、host が 2 語、host が `-` で始まる、host に `user@`、host の行が無い、制御文字。設定に誤りが
あっても `status` は接続の状態を出し、記録どおりのポートを設定と比べずに出して(`fixed*` も `no longer in` も出さず、`pending` の
種類は `unknown`)、`up` と同じ行の誤りを最後に 1 回出して exit 2 で終わること(接続中、`down` の後、state の無いとき)。
誤りの前にある転送していない有効なポートも、接続中と未接続のどちらでも行に出さないこと。lock を取れないときと state の
directory を確かめられないときは、その理由を出してから設定の誤りを最後に出し、exit 2 で終わること。`up` が master を
1 つだけ、専用の制御ソケットと pin した option(`ClearAllForwardings=yes`、keepalive など)で起動し、各ポートを `127.0.0.1` と
`[::1]` から相手の `localhost` へだけ転送すること、master 以外の ssh がすべて `-F none` と `ProxyCommand=false` と固定の宛先で
動くこと、state の directory が 0700、2 回目の `up` が接続も転送も増やさないこと。`status` が転送とアプリの応答(相手での
`nc -z localhost <port>`)を分けて出し、確認に失敗すれば `unknown` と出すこと、転送できないポートや `pending` のポートが
あっても 0 で終わること。lock の descriptor(fd 9)がどの ssh にも渡らないこと。test 用の ssh が fd 9 を受け継いだ実行を
記録し、master の起動、転送、取り消し、終了、相手での確認を見る。fd 9 を開いた実行を記録できることも確かめる。
`add` と `remove` の一時のポート、`down` が専用の master だけを閉じて state を消すこと、次の接続に一時のポートを持ち越さないこと。使用中のポートを理由と `lsof` の手順つきで
失敗にし、片方だけできた待ち受けを取り消すこと、終わった接続を `status` が `down` と出して `up` が残ったソケットを消してから
新しい master を起動すること、接続の失敗、答えない制御ソケット、形の違う state の file。別の master の state では `up` と `add` が
止まり `down` は閉じること(`down` の前の呼び出しの数で、転送も取り消しも送らないことを見る)。pid は同じまま設定の host だけを
書き換えると、`add` も `up` と同じ案内で止まり、転送を送らず state も変えないこと。判定できない check(知らない
文言、起動できない ssh、別の file についての `No such file or directory` で 255)ではソケットも state も消さないこと、ソケットの
名前のソケットでない file と消せない state で `up` が接続しないこと、終了の後にソケットが残る `down` を失敗にすること。
取り消せなかった半分と途中で止まった `remove` が `pending` を残し、`remove` が消し、`add` が転送し直すこと、転送し直しに
失敗した `pending` は残ること。symlink の
制御ソケット・state の file・state の directory を使わないこと。state の directory の親を検索できないとき、`down`・`status`・`remove` が
理由を出して 1 で終わり ssh を起動しないこと(root では飛ばす)と、無いと確かめられたときは `down` が 0 で終わること。
`allowNetworkTunnels=false` の render で `up` と `add` が接続も転送もしないこと(その前に作った接続でも)と、その接続に `status`・
`remove`・`down` が動くこと、別の process が flock で持つ lock で `up` と `status` が止まり、その process がいなくなれば取れて終わりに外れること、
共有の lock の間は `status` が動き変更は止まること、制御ソケットの path を
byte で数えて長すぎれば ssh の前に止めること(UTF-8 の名前の home を含む)、使い方の終了コードも見る。fixture は `/tmp` の下に作る
(macOS の TMPDIR の下では制御ソケットの path が上限を超えるため)。chezmoi・yq・python3・perl が必要(render job と bash32 の
render group)。実 home にも本物の ssh にも触れない。

## test-agent-tools-usage-reader.sh

agent-tools-usage-reader module(#301)を検証する。personal で `~/.config/agent-tools/usage-reader.json` が apply され
work ではされないこと(work が持つ自前の file は byte 単位で不変)、strict な JSON で key が agent-tools の契約どおり
`argv` / `timeout_sec` だけであること(知らない key は wrapper が拒否する)・`argv` が `[<home>/go/bin/tacho, "status",
"--json"]`・`timeout_sec` が整数 20、`"` `\` `&` `<` を含む home の path が JSON の escape を経ても壊れないこと、
mode が file 0644 / directory 0755 であること(umask 022 に固定して確かめる。#332 F38)、`~/.config/agent-tools/` の隣の
file が apply で変わらないこと。`strict_json_object`(jq)で JSON の object がちょうど 1 つあることを確かめ、
内容は yq で読む。先頭に余分な comma を入れた file を `check_content` が拒否する対照の case も含む。
対照の失敗は subshell に閉じ、期待どおりの拒否を ok として数える。
chezmoi、yq、jq が必要(render job)。実 home には触れない。

## test-git-hook-gates.sh

git-hook-gates module(#196)の配線内容と武装条件を検証する。武装の条件は、capability(意図)と、destination に
agent-tools の deploy 4 本(dispatcher + public-safety / git-identity / ai-trailer gate、#239)が、持ち主の実行 bit を持つ
通常の file で揃っていること(readiness)の 2 段 gate。bare destination、dispatcher だけの部分 deploy、identity gate が欠けた旧
deploy(agent-tools#281 以前の 3 本)、実行 bit の無い dispatcher のどれでも、shim と `hooks.gitconfig` が render
されない(武装しない)ことを確認する。完全 deploy では modules.yaml が宣言する 23 本の shim(実行可能。#361)がちょうど
render され、置かない 5 stage(`reference-transaction` / `post-index-change` / `push-to-checkout` / `proc-receive` /
`fsmonitor-watchman`)には無く、どれも stage 名だけが違う exact な内容であること、`hooks.gitconfig`(`core.hooksPath`)が
exact な内容で render されること、render した `~/.gitconfig` 経由の実 commit で dispatcher が pre-commit →
prepare-commit-msg → commit-msg → post-commit の順に呼ばれること、失敗する gate(dispatcher)が commit を止めること、
`--no-verify` が pre-commit / commit-msg の 2 stage だけを迂回すること(best-effort の既知の限界)と、迂回されない
prepare-commit-msg の identity の検査が失敗すれば `--no-verify` の commit も止まること(agent-tools#449。#431)、checkout で
素通しの post-checkout が shim を通ることを確認する。`enableGitHookGates=false` の apply で適用済みの配線が
**削除される**こと、配備(deploy 4 本)が消えた後の同じ source での再 apply でも配線が削除されること、
`enableGitSigning=false` でも gate が武装したままであること(全 shim と `hooks.gitconfig` が、signing を落とさないときと同じ exact な内容で render される)、doctor / preflight が `core.hooksPath` を
`--includes` 付きで読むこと(静的 pin)と、doctor が上書きの検知に使う照合(`lib-policy.sh` の `git_hook_shim_managed`。#615)が
render した 23 本の shim をどれも managed と判定し、ほかの stage の shim を managed とは判定しないこと、deploy 4 本の一覧が武装の template・doctor・preflight・この test で同じであること
(静的 pin、#307。doctor / preflight の部分 deploy での振る舞いは test-doctor / test-preflight が固定する)も確認する。
deploy の形ごとに、apply 前に preflight が出す武装の判定と、その後の render が一致することも見る(#719)。形は、完全な deploy、
持ち主の bit だけの dispatcher(0500)、読めない dispatcher(0100。武装し、preflight は commit が止まると出す)、group と other だけに
実行 bit のある dispatcher、別の user の file に link した dispatcher の 5 つ。
最後の link 先は、持ち主の実行 bit を持ち今の user は実行できない file で、host に無ければ skip し、実行はしない。
throwaway destination に render し、実 home には触れない。
chezmoi が必要(render job)。end-to-end 検査は git を使う(無ければ skip)。

## test-ssh.sh

ssh-1password module の gating と安全契約を検証する。`enable1PasswordSSH` の on/off gating、
managed `~/.ssh/config` に host 名・秘密鍵・`Host *` への agent 付与・forwarding が混入しない
こと、`Match all` 後の `Include config.local` 構造、`ssh -G` での実挙動(managed-wins と
config.local の解決)を確認する。chezmoi が必要(render job)。

## test-agent-launch-guard.sh

Claude の起動基準(#539)は stub が受け取った argv で検証する。
新しい session、明示の model / effort(独立指定と `=` 形)、再開の全 flag、subcommand、help / version、
`-p` / `--print` / `--bg`、`--` 以後の引数、空白と空の引数、基準 file の欠落・不正・読めない状態を含む。
基準があっても guard の拒否が優先することを確かめる。実 CLI は起動しない。
`test-claude-settings.sh` は同じ profile data の変更が settings.json と配布 file の両方に届くことを確かめる。
既存の personal golden は byte で維持する。`test-render.sh` は配布 file を含む managed 一覧を確かめる。
`test-doctor.sh` の part 5 は基準との一致・差分・欠落・壊れた file を情報表示し、exit 0 を保つことを確かめる。
基準の無い profile に残った file (#625) も確かめる。work では手で消す action (`rm -i`。壊れた symlink も同じ)、
`claude-settings` が active で基準を消した profile では `chezmoi apply` の action になる。手順は `--actions-only` にも出る。
値を出さず、file を変えないこと、file が無ければ warn を出さず、親に入れなければ未確認の warn になることも見る。
doctor の「Claude launch baseline」は基準、`~/.config/dotfiles/claude-launch-baseline` の状態、
live settings の `model` / `effortLevel` との違いだけを報告する。他の key や live の値は表示しない。
基準の無い profile では file の有無だけを見て、残っていれば action にする (値は読まない)。
起動 flag の追加は zsh の関数を通るときだけで、herdr の直接起動や script には効かない([shell](../docs/shell.md))。

dot_zshrc の agent launch guard(#491)をマーカー抽出 + fixture HOME + `zsh -f` で検証する。`claude` / `codex` /
`opencode` は呼び出しを記録する stub で、実の CLI は起動しない。既定の root(`~/src` と `~/dotfiles`。root そのものと
その下)では引数と exit status をそのまま渡して起動し、`~/Downloads`・HOME・接頭辞が同じ別の dir(`~/srcx`)・HOME の外・
`~/src` の下から外を指す symlink・名前が `src` と改行の隣の dir では断ること(stderr の 1 行の文面と exit 1、stub は呼ばれない。改行は `\n` と見える形で出す)を固定する。stub は引数を 1 つずつ括弧で区切って記録するので、空白を含む引数と空の引数がそのまま渡ることも確かめる。
`command claude` で関数を通らずに起動できること、root の file(`~/` と絶対 path の行、前後の空白、`#` 行と空行、相対 path の
行は root にしない、末尾改行の無い最終行も読む、既定を置き換える)、symlink の root が実体の dir をどちらの path からも
覆うこと、`/` と `~` の root、使える root の無い file(相対 path と `~user` だけ、空、dir、壊れた symlink)ではどこでも
断ること、`~/.config/dotfiles` か `~/.config` を検索できず file の有無を確かめられないとき、`~/.config/dotfiles` が検索できない
dir を指す symlink か壊れた symlink のときも断り、既定に戻らないこと(root で実行したときは飛ばす)、無いと確かめられたときは既定の root になること、doctor が呼ぶ `_agent_launch_allowed` が相対 path を断り物理 path で判定することも確かめる。fixture の path は
空白と quote を含み、`cd -P` で物理 path にする(macOS の TMPDIR は `/var` の symlink の下)。
zsh が必要(validate job、apt で導入)。

## test-gclone.sh

dot_zshrc の `gclone` helper(#177)をマーカー抽出 + fixture HOME + `zsh -f` で検証する。
実 clone はしない(`-n` の解決のみ)。context 解決の順序(local の repo 行 → managed の
kosako ルール → local の owner 行 → fail-closed 中断。#260)、URL 3 形式(https / ssh:// / scp)の parse、
path traversal と絶対 path の context の拒否、既存 dest の非破壊、末尾改行の無い最終行も 1 行として読むこと(#281)を固定する。
zsh が必要(validate job、apt で導入)。

## test-starship.sh

`private_dot_config/starship.toml`(template ではない source)を render せずに検証する。identity の実値
(`name =` / `email =` の代入や `@`)が含まれないこと、TOML として parse できること(tomllib。python3 や tomllib が
無ければ手元は skip、CI では fail。#484)を静的に確認する。さらに source から `custom.git_ctx_personal` / `git_ctx_other` / `git_ctx_none` の
3 module の `when` を取り出し(どれかが取り出せなければ fail)、隔離した HOME / Git config と dummy identity の
git fixture で実行する。fixture の personal.gitconfig は `$HOME/.config/git/` にだけ置き、`XDG_CONFIG_HOME` は別の空
directory に向けるので、分類が gitconfig の include と同じ local の `~/.config/git/personal.gitconfig` を読むことも
実行で確かめる。personal / 別 email / email 未設定では対応する module だけが成立し、repo 外では
すべて不成立になることを確認する。host の環境変数・global / system Git config・init template は使わない。
抽出は tomllib を優先し、無ければ現在の multiline literal を awk で読む(明示的な `shell` 設定や別の
TOML 記法には tomllib が必要)。実行 shell は module の `shell` 設定、未設定なら `sh` を使う。
git が必要。chezmoi / starship binary は不要(CI では render job で実行)。

## lib-policy.sh

他 script から source される共通 helper。
data file path、profile/module/capability 取得、出力 helper、command availability check、Git remote credential 検出(`git_remotes_with_credentials`。remote 名のみを出力し、URL 値は出力しない)、global excludes の解決(`git_excludes_file_setting`: global > system・`GIT_CONFIG_NOSYSTEM` 尊重・unset / empty / path / error の 4 状態、`git_default_excludes_file`: XDG 既定。doctor と preflight が共有、#248)を提供する。ほかに、BSD/GNU をまたぐ octal mode 取得(`file_mode`)、doctor / preflight が共有する policy ゲート(`run_policy_validation`)と標準 project roots 報告(`report_standard_project_roots`)、catalog source → package manager の対応表(`manager_present`。installer と catalog drift 報告の単一 source)を持つ。environmentKind の禁止の表を読む判定(違反の一覧 `profile_environment_kind_violations`、capability ごとの許可 `profile_grants_capability`、副作用のある入口での拒否 `require_environment_kind_limits`)もここにあり、validate-policy・install-packages・private-backup が共有する(#357)。

policy data(`.chezmoidata/*.yaml`)の読み取りは mikefarah/yq v4 で行う。`require_yq` が yq の存在と variant・版を検査し、満たさなければ fail closed する(`validate-policy.sh` / `install-packages.sh` / `private-backup.sh` と、`test-render.sh` / `test-npmrc.sh` / `test-claude-settings.sh` / `test-codex-settings.sh` / `test-opencode-settings.sh` / `test-git-signing.sh` / `test-git-ignore.sh` / `test-herdr-config.sh` / `test-otel-backend.sh` / `test-agent-tools-usage-reader.sh` / `test-preflight.sh` / `test-git-hook-gates.sh` / `test-ssh.sh` / `test-shell-syntax.sh` が yq を使う前に呼ぶ。`doctor.sh` / `preflight.sh` は内部で `validate-policy.sh` を先に実行するため間接的にカバーされる。例外として catalog drift 報告(`report_catalog_drift`)は、yq を満たさないとき fail closed せず warn を出して skip する)。profile / module / capability 名は `strenv()` 経由で渡し、yq 式へ展開しない。
