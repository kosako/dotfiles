# Git Hook Gates(commit 境界 gate の配線)

commit 境界の機械的規律(public-safety scan / git identity 検査 / AI trailer 検証)を git hook として
決定的に実行するための **dotfiles 側の配線**。gate / dispatcher の**実体**は
agent-tools が build / sync で配備し(実体 = agent-tools・配線 = dotfiles、
[config-ownership](config-ownership.md))、**契約の正本は agent-tools の
`docs/git-hook-gates.md`**。この doc は配線側(何をどこに配り、どう外すか、
どこまで守れるか)だけを扱う。Issue #196(実体側は agent-tools#202)。

## 構成

`enableGitHookGates`(capability、`git-hook-gates` module)が次を管理する:

```text
~/.gitconfig                              … 無条件 [include](missing なら git が無視)
  └─ ~/.config/git-hook-gates/hooks.gitconfig   … core.hooksPath を設定(managed)
       └─ ~/.config/git-hook-gates/hooks/
            pre-commit    … 薄い shim: dispatcher へ exec(managed)
            commit-msg    … 薄い shim: dispatcher へ exec(managed)
            pre-push ほか 21 stage … 同じ形の shim(managed。#361。下記「shim を置く stage」)
                 └─ $HOME/.claude/agent-tools/scripts/personal-git-hook-dispatcher
                    … gate 実行 + repo 自身の .git/hooks への chain(agent-tools 配備)
                       pre-commit : personal-public-safety-gate → personal-git-identity-gate
                                    (配列順・最初に fail した gate で止まる。identity gate は
                                    agent-tools#281 / #239: 空 email 等の partial identity を止める)
                       commit-msg : personal-public-safety-gate --commit-msg → personal-ai-trailer-gate
                                    (commit message の本文も public-safety で見る。agent-tools#413)
                       pre-merge-commit / prepare-commit-msg : personal-git-identity-gate だけ
                                    (pre-commit の走らない merge・cherry-pick・revert・rebase と
                                    --no-verify の commit でも partial identity を止める。agent-tools#449)
                       ほかの stage: gate なしで repo hook へ chain するだけ(素通し。agent-tools#460)
```

- shim はロジックを持たない(gate 本体の更新は agent-tools の sync が担い、
  dotfiles の再 apply は不要)。
- dispatcher は agent-tools が**両方の tool home に同一 byte** で配備する
  (agent-tools#202)。shim がどちらを指すかは dotfiles の裁定で、**`~/.claude` 側を
  正とする**(Claude 側 hooks 登録が既に同じ home を参照している並びに合わせた。
  `$HOME` は shim 実行時に sh が展開するため、render に実 home path は焼かれない)。
- `core.hooksPath` は per-repo `.git/hooks` を完全置換する。dispatcher が gate 通過後に repo 自身の
  `.git/hooks/<stage>`(linked worktree でも common dir 側)へ chain するので、shim を置いた stage の既存
  repo hook は動き続ける(契約の詳細は agent-tools 側 doc)。shim を置いていない 5 stage は、hook の呼ばれ方で
  2 つに分かれる。`reference-transaction` / `post-index-change` / `push-to-checkout` / `proc-receive` の 4 つは、
  repo の `.git/hooks` に置いた hook が配線中は**実行されない**。git は hook の file を `core.hooksPath` の directory だけで
  探すため。git 2.54 以降では、`proc-receive` を除く 3 つは repo の設定で定義すれば走る(下記「設定で定義する hook」)。
  `fsmonitor-watchman` は影響を受けない。git はこれを hooks の directory から探さず、`core.fsmonitor` に書いた
  path で呼ぶ。
- shim は共通の template `.chezmoitemplates/git-hook-shim` から stage ごとに描く(source の file は stage 名を
  渡すだけの 1 行)。shim を置く stage の一覧の正本は `.chezmoidata/modules.yaml` の `git-hook-gates` の
  `paths:` で、doctor もここから読む。

### shim を置く stage(#361)

dispatcher が素通しを受け付ける stage(agent-tools#460 の `GIT_HOOK_STAGES`)のうち、次の 5 つを除く
23 stage に shim を置く(pre-commit / commit-msg と、`applypatch-msg` / `pre-applypatch` / `post-applypatch` /
`pre-merge-commit` / `prepare-commit-msg` / `post-commit` / `pre-rebase` / `post-checkout` / `post-merge` /
`pre-push` / `pre-receive` / `update` / `post-receive` / `post-update` / `pre-auto-gc` / `post-rewrite` /
`sendemail-validate` / `p4-changelist` / `p4-prepare-changelist` / `p4-post-changelist` / `p4-pre-submit`)。
これで Git LFS の pre-push / post-checkout / post-commit / post-merge のような repo hook も配線中に動く。

置かない stage:

- `push-to-checkout` / `proc-receive` / `fsmonitor-watchman`: hook が在ると git の既定の挙動が変わる、または
  hook が決まった形式で答える契約なので、素通しにできない(dispatcher も exit 2 で拒む)。
- `reference-transaction` / `post-index-change`: git が ref の更新・index の書き込みのたびに呼ぶ。shim があると
  そのたびに dispatcher(ruby)が起動し、#361 の実測(commit 20 回と checkout 40 回)では hook なしの 0.89 秒が
  `reference-transaction` だけで 23.96 秒、`post-index-change` だけで 3.46 秒になった。これらを使う repo hook は
  まれなので、配線中は走らないままにする。ほかの stage の shim は 1 回の起動が約 0.04 秒で、commit / checkout /
  push などの 1 回ごとに足される(同じ実測で `post-checkout` は 2.72 秒、`post-commit` は 1.80 秒)。

素通しの stage の shim は、それを知っている dispatcher(agent-tools#460 以降)が前提。古い dispatcher は未知の
stage を exit 2 で拒むので、push や rebase がはっきり止まる。agent-tools を先に配備(sync)してから apply する。

## gating(2 段 gate = intent × readiness)

dispatcher は自分と同じ directory の gate が欠けていると **fail-closed(exit 2)で
commit を止める**。つまり配備が不完全なマシンに配線だけ配ると、全 repo の
`git commit` が止まる。これを防ぐため、配線の render は **2 つの鍵が両方
そろったときだけ**行う(PR #197 の Codex must 指摘で確定):

1. **intent** = `enableGitHookGates`(profile の方針)。agent-tools を使う
   profile(personal)だけ true。work は false(会社マシンに deploy はない)。
2. **readiness** = destination に agent-tools 配備が**完全に**存在すること
   (dispatcher + 3 gate の **4 本すべてが regular file で、持ち主の実行 bit を持つ**。
   `.chezmoitemplates/git-hook-gates-armed` が render 時に destination を
   probe する)。doctor / preflight も、武装するかを同じ条件(`lib-policy.sh` の
   `git_hook_gate_script_armable`)で判定する(#719)。template は今の user が実行できるかを
   調べられない(chezmoi の `stat` は持ち主を返さず、`lookPath` は実行できない file で render を
   止める)。そのため doctor / preflight は、今の user が読めて実行できるか(`-r` と `-x`)を別に見る。
   interpreter が本体を読むので、持ち主が 0100 にした dispatcher は実行の bit があっても動かない。
   別の user の持ち物や読めない script で、今の user が動かせないものは、apply が武装し、commit が止まるので warn する。逆に、持ち主の実行 bit が無くても
   今の user が実行できる script では、commit は gate を通るが、次の apply で武装が外れるので doctor が warn する。dispatcher 1 本や
   presence だけでは判定しない — gate 欠け・非実行の部分配備でも dispatcher は
   fail-closed なので、4 本が実行可能にそろって初めて安全に武装(arm)できる。
   本数は agent-tools 側の gate 追加に**追随が必須**(#239: identity gate 追加時、
   3 本固定のままだと「dispatcher + 旧 2 gate(計 3 本)」の部分配備で武装し、dispatcher は
   4 本目の欠損で fail-closed → commit が止まるのに doctor / preflight は green、という
   PR #197 と同型の穴になる)。probe list は armed template / doctor / preflight /
   `test-git-hook-gates.sh` の 4 箇所で同一に保つ。

挙動:

- **新規マシン**(agent-tools 未配備)で apply → 配線は render されず素通り
  (brick しない)。agent-tools sync 後にもう一度 apply すると武装する
  (doctor / preflight が誘導する)。
- **配備が消えた**場合 → 次の apply が配線を可視に解除(disarm)する。apply
  するまでの間は fail-closed で commit が止まる(doctor が最も強く warn)。
  次の apply が gate を外す、または配線しない状態なら、doctor は agent-tools を配備し直す action を next actions の中で、
  どの `chezmoi apply` よりも前に出す(#763)。配備の前に apply すると、gate を通らない commit ができるため。同じ理由で、apply で消える
  gate の file の乖離は 1 行にまとめ、`chezmoi apply` を案内しない。
- `preflight` は apply **前**に 4 本の配備状態と「apply が武装するか」を報告する
  (apply impact)。`doctor` は apply **後**の配線 chain(shim とその中身 / hooksPath /
  4 script)を report-only で監視し、「配線済みで、今の user が実行できない script がある = commit が
  止まっている」を最も強い警告にする(shim の中身の検査は下記「doctor の shim の検査」)。
  apply が今の user の動かせない script で武装するときは、持ち主と mode を直す action(`ls -l` と `ls -lL`)を、
  next actions の中で、ほかの action が案内する `chezmoi apply` より前に出す。`--actions-only` でも出る。
  stat が mode を読めないときは、武装するかを「確かめられない」と出し、武装しないとは言わない(chezmoi は mode を自分で読む)。
  そのときも、今の user が動かせない script があれば、直す action を同じ場所に出す(chezmoi が武装しうるため)。
  capability off で配線が残置していれば
  それも warn する(git-hook-gates module が active な profile で capability を off に
  した場合は apply で prune される。profile 切替で module 自体が非 active になった場合は
  apply では消えないので手で消す。doctor はこの場合、残っている file を `rm -i` する手順を出す。#201 / #258)。
- gate は module の `requires` ではなく **template 自己 gate**(鍵が欠けると空
  render → chezmoi が既存 target も削除)。`requires` だと chezmoiignore が既存
  file を prune せず、fail-closed な shim が残置される(#184 の教訓)。off にした
  後に `hooks.gitconfig` も消えるので、`core.hooksPath` の配線ごと外れる。

## 置き場所が `~/.config/git/` 配下でない理由(経緯と現行の契約)

**経緯(#196 当時、#207 以前)**: `.chezmoiignore` は denylist で、`~/.config/git` は git-signing
module が directory ごと宣言していた。`enableGitSigning=false` の profile ではその dir 宣言が
ignore 行になり、配下の別 module の file も含めて **subtree ごと**管理から外れた(当時の実測)。
gate をその下に置くと signing を off にしただけで commit gate が黙って消える(silent
fail-open)ため、独立した `~/.config/git-hook-gates/` に置いた。

**現行(#207 以降)**: `.chezmoiignore` は allowlist で、祖先 directory は**活性 module の宣言 path から
union して通過用に自動展開**される。別 module が `.config/git/<file>` を宣言していれば、signing の
on / off に関わらず `.config/git` は通る。つまり「signing off で subtree が落ちる」は現行の制約では
ない([policy-model](policy-model.md) の Modules 節)。配置を `~/.config/git/` 配下へ戻す理由も無い
(所有の分離が読みやすく、既存の apply / doctor / test がこの path を前提にしている)ので、
配置はそのまま維持する。`test-git-hook-gates.sh` は「signing off でも gate が残る」を pin する
(これは現行 allowlist の契約でも成立する)。

## 強度ラベル(偽らない)

これは**通常経路(`git commit`)に対する best-effort guardrail** であって、
enforcement boundary ではない:

- `git commit --no-verify` は pre-commit / commit-msg をどちらも skip し、`git merge --no-verify` は
  pre-merge-commit / commit-msg を skip する。差分と message の public-safety と AI trailer の検査は走らない。
  prepare-commit-msg はどちらでも skip されないので、そこにつないだ identity の検査は走る(`post-commit` /
  `post-merge` も skip されず、素通しの shim から repo hook へ chain する)。
- `git commit` 以外で作る commit のうち、競合の無い自動の merge(pull を含む)・cherry-pick・revert と、merge
  backend(既定)の rebase では pre-commit が走らないので、差分の public-safety の検査は走らない。identity の検査は
  pre-merge-commit と prepare-commit-msg で走る(agent-tools#449。競合を解いた後の `--continue` を含め、経路ごとに
  走る hook は正本の強度ラベル)。
- `git am` と apply backend の rebase(`git rebase --apply` や `rebase.backend=apply`。内部で `git am` を使う)では
  pre-commit・prepare-commit-msg・pre-merge-commit・commit-msg のどれも走らず、どの gate も走らない(走るのは
  素通しの applypatch-msg・pre-applypatch・post-applypatch と、rebase の pre-rebase・post-rewrite)。
- repo local の `core.hooksPath`(husky 等)は global 設定を上書きし、gate は
  黙って外れる。
- 別 client / 他マシンからの commit・GitHub 上の操作(squash merge 等)は対象外。
  トレーラ喪失への対処は消費側 preflight(agent-tools の routing-preflight)の領分。

hard な床(credential 隔離 / egress / CI required checks / server-side protection)の
代替にしない([ai-environment-boundary](ai-environment-boundary.md) と同じ前提)。

## hook を入れる tool との衝突(#615)

global の `core.hooksPath` は、全 repo の hook を共有の shim の directory(`~/.config/git-hook-gates/hooks/`)に
向ける。hook を入れる tool も `core.hooksPath` を見るので、repo の `.git/hooks` ではなく、この共有の directory を
入れ先にする。公開の実装と文書によると、次のようにふるまう。#615 の時点の手元には両方とも入っておらず、再現はしていない。

- git-lfs(`git lfs install` など)は、入れ先を `core.hooksPath` から決める。入れ先に中身の違う hook があると
  "Hook already exists" で止まり、`--force` で上書きするよう勧める。
- pre-commit(`pre-commit install`)は、`core.hooksPath` が設定されていると install を拒む。

勧めに従って `--force` で上書きしない。共有の directory の shim は全 repo が使う。上書きすると、pre-push・
post-checkout・post-commit・post-merge の shim が LFS の hook に置き換わり、どの repo でも、その stage の repo 自身の
`.git/hooks` への chain が切れる。この 4 stage は gate の無い素通しなので、commit の gate は残る。gate も失うのは、gate の
ある stage(上記「構成」の pre-commit・commit-msg・pre-merge-commit・prepare-commit-msg)の shim が上書きされたとき。
pre-commit の拒否を避けようと global の `core.hooksPath` を外すと、gate と chain の配線がすべて外れる。

tool の hook は、repo 自身の `.git/hooks/<stage>` に置くか、git 2.54 以降なら repo の設定で定義する(下記)。shim のある
stage なら、dispatcher が `.git/hooks/<stage>` へ chain するので、配線中も動く。置く手順は tool ごとに違い、#615 では
確かめていない。次は文書から拾った候補で、どれも**未検証**。

- (未検証)git-lfs の `git lfs update --manual` は、hook に足す行を表示するだけで、file には書かない。表示された行を、
  repo の `.git/hooks/<stage>` に自分で書く。
- (未検証)git-lfs の `git lfs install --skip-repo` は、hook に触れずに filter の設定だけを入れる。hook は上の方法で
  別に置く。
- pre-commit を repo の `.git/hooks` に入れる手順は、候補も確かめていない。

### 設定で定義する hook(git 2.54 以降、#802)

git 2.54 からは、hook を file でなく設定でも定義できる(`git help git-hook`)。`core.hooksPath` の directory の hook とは別に
走るので、配線を外さずに足せる。shim を置かない stage にも、これで走るものがある(下の測定)。

```sh
git -C <repo> config set --append hook.<名前>.event <stage>
git -C <repo> config set hook.<名前>.command <command>
```

git 2.54.0 で、`core.hooksPath` を別の directory に向けた repo で測った。

- `reference-transaction`・`post-index-change`・`push-to-checkout`・`pre-push`・`pre-commit` は走る。引数や標準入力を受け取る
  stage では、それらも届く。shim のある stage では、設定の hook の後に shim も走る。
- `proc-receive` は走らない。git は「cannot find hook 'proc-receive'」と出し、push を拒む。この stage の repo hook は、
  配線中は使えない。

2.54 より古い git は、この設定を何も言わずに無視する。

### doctor の shim の検査

doctor は、shim が在って実行できるとき、中身の形を見る。描画した shim は、`#!/bin/sh` の行、comment の行、
`exec "$HOME/.claude/agent-tools/scripts/personal-git-hook-dispatcher" <stage> "$@"` の行 1 つだけでできている。
1 行目が `#!/bin/sh` でない、exec の行が無いか 2 つ以上ある、comment と空行のほかに行がある、のどれかなら、上書きか
書き換えとみなし、stage の名前を挙げて action を出す。exec の行を残したまま、その前で `exit 0` するように手で
書き換えた shim も、gate が動かないので数える (#646)。中身は表示しない。手順は、`chezmoi apply` で shim を戻す
ことと、tool の hook を repo の `.git/hooks` に入れ直すこと。読めない shim は、上書きと断定せずに warn にする。形の
照合は `scripts/lib-policy.sh` の `git_hook_shim_managed` が持ち (template の文面は写さない)、`test-git-hook-gates.sh`
が描画した 23 本と、形の違う対照で確かめる。

shim を戻すと、共有の directory に入っていた tool の hook は消える。その tool を使う repo では、repo の `.git/hooks` に
入れ直すまで、tool の hook は走らない。

## 導入・無効化

- 導入: agent-tools の sync で実体を配備 → `enableGitHookGates=true` の profile で
  `chezmoi apply`(事前に `preflight`、事後に `doctor` で chain を確認)。配備が
  先でなくても apply は安全(武装しないだけ)で、配備後の再 apply で武装する。
- 無効化: capability を false にして `chezmoi apply`(shim と hooks.gitconfig が
  削除され、include が no-op に戻る)。緊急時(配備欠損で commit が止まった等)は
  agent-tools の sync で実体を復旧するか、上記の無効化 apply で外す。

検証は `scripts/test-git-hook-gates.sh`(bare / partial deploy が武装しないことの
pin + render 内容の exact pin + rendered `~/.gitconfig` で実 commit を通す
end-to-end + cap-off の真の削除 + 配備消失後の同じ source での再 apply による
disarm + git-signing との独立性)。実機 smoke の記録は #196。
