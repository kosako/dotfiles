# AI Policy

AI tool の導入は software catalog の capability(`installPackages` / `installGuiApps`)で gate し、harness 設定は module で gate する。AI agent の権限ポリシーは初期段階で定義する。

`dotfiles` と別 project として管理する AI skills / agents repository の境界は [AI Environment Boundary](ai-environment-boundary.md) に定義する。

## 権限方針の正本と管理点(#139)

「AI エージェントに何を無確認で許すか」の正本はこの文書。tool ごとの**実装**(どこで効かせるか)は
次の管理点に置き、どの tool も同じ原則に従わせる(tool 間の対称性):

| tool | 権限面 | 管理点 | 堆積への手当て |
| --- | --- | --- | --- |
| Claude Code | permissions deny/ask(secret floor ほか)+ hooks 登録 | managed `~/.claude/settings.json`([policy-model](policy-model.md)・#136/#137) | 動的許可は project の `settings.local.json`(管理外)に隔離。managed 側は apply で戻る。project 側に溜まった allow が外向きの操作を承認なしにしていないかを doctor が report-only で監視(#334) |
| Codex | 承認 rules(コマンド allowlist と、作業を捨てる git の prompt・hook の skip の forbidden(#304)) | managed `~/.codex/rules/default.rules`(read-only baseline・#139) | 堆積 grant は drift として可視化 → `chezmoi apply` が baseline へ**リセット**(棚卸しのリセット操作を機械化。apply は手動実行で、定期実行までは仕組み化していない) |
| Codex | projects trust / approval_policy(`config.toml`) | **管理不可**(codex 所有 live ファイル・#181) | doctor が report-only で監視: home root への trust と実在しない path の残骸を warn |
| OpenCode | `permission`(read / bash / edit の pattern rule: secret floor は deny、外向き・昇格と 1Password の CLI(`op`)と AWS CLI(`aws`。#639)は ask、`gh` は既定 ask で read 系 subcommand だけ allow(#240。env を読む jq を含む形は ask、#504)、作業を捨てる git は ask で hook の skip と参照先 note への edit は deny(#304)、bash の既定は ask で、local で完結する読み取りと git の操作だけを allow に戻す(#381)。OpenCode 自身の既定は allow all なので床が要る。read の deny は grep / glob に効かないので、project の外は `external_directory` を ask に固定(#315)) | managed `~/.config/opencode/opencode.json`([opencode-settings](opencode-settings.md)・#234) | 設定は global → local → project の merge・後勝ちなので、project / local 側の緩和は床を上書きできる(boundary ではない)。managed 側の乖離は drift として apply で戻る |

この設定を**緩める** PR は、agent ではなく人が merge する(#738)。緩めるの意味、対象の file、手順は
[GitHub Workflow](github-workflow.md) の「agent の制限を緩める PR」を参照。

原則(全 tool 共通):

- **read(ローカル完結・読み取り)は無確認で許可してよい**。Codex baseline の allow は
  read 系サブコマンド(`gh pr view/list/diff/checks`、`gh issue view/list`)、GitHub を読むだけの wrapper(配備した
  `personal-safe-gh` の絶対 path)、herdr の状態と pane の出力を読む command(`herdr status` /
  `agent list` / `pane current`・`list`・`process-info`・`read`)と、ローカル git 操作
  (`commit/add/checkout`)のみ(#502)。pane を作る・変える・閉じる `herdr pane split` / `rename` /
  `close` と、任意の command を実行する `herdr pane run` は allow に入れない。`gh repo view` は
  どの形も入れない。prefix は後ろの `--jq env` を止められず、環境変数(`GH_TOKEN` を
  含む)を表示できるため(#503 の review)。上の gh の read の allow にも同じ穴があり、ユーザーの判断で
  allow のまま残している(#504)。prefix で塞ぐには、その gh の read を毎回の承認にするしかないため。
  `gh pr diff` は `--jq` を持たず、`--template` は env を読む関数を持たないので、どちらも環境変数に届かない。
  OpenCode の床は command 全体に glob を当てられるので、`env` / `ENV` を含む gh を ask にする(#504)。
  Claude の床は gh の read を allow にしていない。`gh auth status` は prefix 一致の allow では
  token を表示する flag を除外できないため、引数なしも含めて allow から外し都度承認とする。
  `git clone` も allow に**入れない**
  (任意 remote への network 取得で、URL 自体が injection 下では covert channel になる)。allow に無い command が Codex で
  どう止まるかは、下の「動かし方ごとの止まり方」。
- **マシン外に出る操作(push・PR/issue/comment 作成・release・外部送信)と昇格系(sudo・auth login)は、tool の allow に
  入れない**。allow だけに当たった操作は、人に聞かずに走る(deny か ask にも当たれば、そちらが優先される)。GitHub を読むだけの
  command の allow は、上の read の規則で決める。それ以外で allow に入れている例外は、Claude の次の 3 つだけ。
  - `personal-merged-branch-cleanup` の 1 本(#505)。`--remote` で remote の branch を消すが、個人の repo で、merge 済みで、
    失う commit が無いことを script が確かめてから比較つきで消す。
  - 手元の file から足す `WebFetch(domain:<host>)`(#538)。読み取りだけで、host は人が 1 つずつ書いた先に限り(`*` は
    受け付けない)、ほかの種類の rule は足せない。URL に情報を載せて外に出せる穴は残るが、人が選んだ host に限る代わりに
    受け入れる([claude-settings](claude-settings.md) の「local の allow」)。
  - Pencil の MCP(`mcp__pencil`。server 全体。#758)。design の作業は 1 回の操作ごとに tool を呼ぶので、確認を挟むと使えない。
    動くのは Pencil の app を開いている間だけ。限界は 2 つある。`batch_design` は、文字列を AI の画像生成か Unsplash の検索に
    送れる(送り先の host を選ぶ引数は無い)。`export_nodes` は、任意の directory に file を書ける。どちらも Pencil 1.1.26 の
    tool の説明で確かめたもので、実際の送信は試していない。
- **外向きの操作は、誰が決めてよいかで 2 つに分ける**(#758)。これは方針で、実際に止まるかは動かし方で違う(下の
  「動かし方ごとの止まり方」)。確認の画面が出ない動かし方では、agent が自分から人に聞く。
  - 個人の repo で agent がしてよい操作: agent-tools が配る運用 instruction の「個人 project の GitHub の操作と merge」が、
    条件つきで認めるもの。例えば、feature branch への push、Issue・PR・コメントの作成、CI の再実行、別の AI の review と必須の
    check を満たした PR の merge。制限を緩める PR と、緩めるかを見分けられない PR は、人が merge する
    ([github-workflow](github-workflow.md) の「agent の制限を緩める PR」)。
  - 人の確認が要る操作: それ以外の外向きの操作すべて。昇格系、個人の repo でない先への書き込み、下の「Prohibited By Default」と
    「Approval Required」の操作を含む。
  - 将来は、write-gate hook(未実装。#131 はこれを実装せずに close。現在は追跡 issue なし)で、「untrusted がセッションに
    無ければ自律許可」の context-gated に置き換える(下記 #119 節の write 規則が目標形)。
- **一時許可は堆積させず棚卸しする**。Codex rules はリセット操作を機械化済み
  (`chezmoi apply` = baseline へ戻す。定期実行までは仕組み化しておらず、doctor / drift
  表示が棚卸しのトリガー)。projects trust はリセット手段がない(codex 所有)ため
  doctor の warn を見て codex 側で手動除去する。Claude の project 級の allow(承認の「次から聞かない」で
  `.claude/settings.local.json` に溜まる)も管理外でリセット手段がないので、doctor が外向きの probe を Claude Code の
  rule の分類どおりに当てて warn し、人がその file から rule を外す(#334。rule の中身は出さない)。probe は 30 本の見本で、すべての形は見ない。堆積は実際に再発する(2026-07-02 に
  是正した home-root trust が 2026-07-10 の監査で復活していた)ので、「一度直したから
  大丈夫」とみなさない。rules の監視は行 grep ではなく **codex 自身の engine への probe**
  (`codex execpolicy check`)で行う — blanket prefix(`["gh","pr"]` が `gh pr create` を
  allow する形)・複数行 rule・decision 省略(既定 allow)を行 grep は見逃すため。Codex は rules dir の
  `*.rules` をすべて読むので、probe にもすべて渡し、managed でない rules file(drift に出ない)は名前で warn
  する(#316)。trusted な project の `<repo>/.codex/rules/` も Codex は読むが、doctor は user layer だけを見る。

## Default

AI agent の既定は、上記「原則」(#139)と secret floor(#119)に従う: ローカル完結の read は無確認で許可、
マシン外に出る操作は「原則」の 2 つの分け方に従い、昇格系は人の確認、secret の読取は deny。これは方針で、tool ごとの実装の
射程は次のように異なる。

- secret の読取 deny: Claude Code は managed の `permissions.deny`(claude-settings module が active な
  personal)、OpenCode は `permission` の床(opencode-settings module が active な personal。project / local
  設定で上書きできる)で実装する。Codex は承認 rules の baseline に、同じ種類の command の forbidden / prompt を
  prefix で持つ(#334)。rules は command の文字列にしか効かず、file の読み取りを止める rule は書けない。
  personal の Mac で人が `/etc/codex/requirements.toml` を置くと、managed requirements の
  `[permissions.filesystem] deny_read` が効く。Codex が sandbox の中で走らせる command から、
  `~/.ssh` と `~/.aws` の読み取りを止める(#641)。置き方と射程は
  [ai-environment-boundary](ai-environment-boundary.md) を参照。
- 外向き操作・昇格: Claude Code と Codex は、床に外向き全般の rule を持たない(下の「動かし方ごとの止まり方」)。OpenCode は bash の既定を ask にし、local で完結する読み取りと git の操作だけを allow に
  戻す(#381。それまでは床に列挙した command だけが ask で、`ssh` / `scp` / `npm publish` などは allow all の既定に
  落ちていた)。allow に戻した command は、その後ろに置いた ask / deny(`git push`、作業を捨てる git、hook の skip
  など)に負ける。allow に戻した command も設定や環境変数で別の program を起動しうる(git の hook・fsmonitor・
  外部 diff など)ので、これも steering であって境界ではない。
- 破壊的な git・hook の skip・参照先 note への書き込み(#304): 作業を捨てる git(`reset --hard` / `clean` /
  `checkout --` / `restore` / lease なしの force push / `branch -D`、#334 で足した mirror push・remote の branch の削除・
  `branch -M`・`stash drop` / `clear`・force つきの `worktree remove` など)は承認、`--no-verify` で gate を飛ばすことと
  `.agent-context.local.md` への書き込みは deny。Claude Code は managed の permissions
  ([claude-settings](claude-settings.md))、OpenCode は `permission` の床の `bash` と `edit`
  ([opencode-settings](opencode-settings.md))、Codex は承認 rules の `prompt` / `forbidden` で実装している。Codex の
  rules は argv の **prefix** にしか一致しないので、option が subcommand の直後にある形だけを拾う(`git commit -m x
  --no-verify`、`git reset HEAD --hard`、`git -C dir ...`、`+refspec` の push は拾わない。直後にあっても、引数に `~` などを
  含む形は拾わない。下の「動かし方ごとの止まり方」。merge / rebase / am / pull の
  直後の `--no-verify` は prompt。`git commit` / `git checkout`
  の allow はユーザー判断で残す)。複数の rule に一致すると最も厳しい判定が勝つので、forbidden / prompt は allow に
  優先する(`codex execpolicy check` で実測)。Codex の rules は command しか見ないので、note への書き込みの deny に
  相当するものは無い。どれも command の文字列への照合で、steering であって境界ではない。既にある branch の先端を付け替える
  `git checkout -B`・`git switch -C`・`git branch -C` は、`branch -f` と同じく commit を branch から外しうるが、どの床も
  確認の対象に入れていない(新しい branch を作るときにも使う形。#758)。`git branch -C` は上書き先の branch の reflog も置き換えるので、
  外れた commit をその reflog からは探せない。
- 上の項目を除き、ローカルでの書き込みや破壊的な操作(`rm` など)の確認要否は原則では定めず、tool の既定に委ねる(OpenCode は
  bash を既定 ask にして local の command だけを allow に戻し、read / edit は allow all の上に床を置く形、Claude Code は managed settings に mode を置かず、起動時の mode に従う形、
  Codex は承認 rules の baseline と codex 所有の approval_policy に従う形)。

下記「Prohibited By Default」「Approval Required」に挙げた操作も方針として無確認では行わせないが、tool の既定で
自動的に止まるとは限らない(enforcement の射程は [ai-environment-boundary](ai-environment-boundary.md))。

その他の既定:

- secret store は直接読ませない。Claude と OpenCode の床で、keychain の password の読み出し・dump・export と gh token の表示は deny、1Password の CLI(`op`。読み出し系の `op read` / `op item get` / `op run` などは global option の位置を問わないので program 単位)は ask にそろえている(#315)。Codex は rules の baseline で、env の一覧・gh token の表示(`gh auth token` と、表示の flag が `gh auth status` の直後にある形)・keychain の password の読み出し・dump・export(前に `-q` / `-v` を置く形を含む)を forbidden、`security` 全体・`gh auth` 全体・1Password の CLI を prompt にしている。prefix は固定の token にしか一致しないので、それ以外の option の置き方は program 単位の prompt で受け、`auth` より前に option を置いた `gh` は拾わない(`gh` 全体を prompt にすると読み取り系の `gh` の allow まで止まるため。#334)。
- AWS の CLI(#639)は、SSO(`aws sso login`)の session がある間、agent が走らせる command が本人として account に効く。そこで、認証情報を表示する command は profile を問わず止める(Claude と OpenCode は deny、Codex は forbidden)。対象は `aws configure export-credentials` と `aws sso get-role-credentials` で、Claude と OpenCode では `~/.aws` の下の file の `cat` も止める。それ以外の `aws` の command は、すべて毎回の確認にする(Claude と OpenCode は ask、Codex は prompt)。`aws sts assume-role` などもこの確認に入る。AWS CLI は global option をどこにでも置けるので、Claude と OpenCode の deny は option を前や間に置く形も拾う。Codex の prefix は `--profile x` のような option を飛ばせないので、その形は `aws` 全体の prompt が受ける。`aws` の allow は無いので、rules に当たる形なら、どれも確認なしには走らない(当たらない形と、`--ignore-rules` で起動した Codex では走る。下の「動かし方ごとの止まり方」)。Codex の対象は command だけで、2 つの表示の forbidden と `aws` 全体の prompt に限る。prefix の rule は token ごとの固定の値にしか一致せず、path の wildcard を書けない。SSO の cache の file(`~/.aws/sso/cache/<hash>.json`)は名前が決まらず、path を並べても守りにならない。そのため Codex では、`~/.aws` の下の file を shell で読むことは rules では止まらない(`~/.ssh` と同じ)。personal の Mac では、Codex の managed requirements の `deny_read` が、Codex が sandbox の中で走らせる command からの読み取りを止める(#641。置き方と射程は [ai-environment-boundary](ai-environment-boundary.md))。
- token は短命・scope限定にする。
- work / client では会社・クライアントポリシーを優先する。
- install / network tunnel / production access は明示承認が必要。

## 動かし方ごとの止まり方

同じ rule でも、動かし方によって止まり方が違う(#758)。表の「人に聞く」は、承認の画面を出して答えを待つこと。「拒否」は、
聞かずに走らせないこと。**限界** と書いた欄は、人の確認なしに走りうる。載せるのは測った結果だけで、rule を変えた PR が
自分の欄を直す。

Claude Code(2.1.358、2026-12-24 に実測。personal の permissions)。端末の対話は、mode を指定しなければ auto で始まる。

| 操作 | 対話の auto | 対話の Manual | `-p`(mode の指定なし) |
| --- | --- | --- | --- |
| deny に当たる(secret の表示と読み取り、`git commit --no-verify`) | 拒否 | 拒否 | 拒否 |
| ask に当たる(作業を捨てる git、`op`、`aws`) | 人に聞く | 人に聞く | 拒否 |
| rule の無い外向きと昇格(`git push`、PR の作成、`gh release create`、`npm publish`、`sudo`) | **限界**: 分類器の model だけが判定する | 人に聞く | 拒否 |
| 確認の対象に入れていない、消す・付け替える操作(`rm`、`git checkout -B`) | **限界**: 作業 directory の中の `rm` は判定も無しに走り、`git checkout -B` は分類器だけが判定する | 人に聞く | 拒否 |

- `-p` に `--permission-mode auto` を付けると、下の 2 行は対話の auto と同じになる。ask は拒否のまま。その中の
  subagent でも、上の 3 行は同じ結果だった。
- 本物の分類器が何を止めるかは測っていない。模擬の分類器が「止める」と答えれば走らず、「許す」と答えれば人に聞かずに走る
  ことだけを確かめた。分類器が止めることを前提に rule を決めない。
- 測り方: 使い捨ての home、この repo から描いた permissions、loopback の模擬の model、ダミーの command。`-p` の auto と
  Manual では、deny 27 形・ask 22 形・外向きと昇格 12 形と、4 行目の形(auto は 4 形、Manual は 2 形)を打った。mode の指定なしの
  `-p` は Manual と同じ mode で始まり、4 行の操作をすべて含む 16 形の結果も Manual と同じだった。対話では各欄 1〜5 形を打った。
  Bash と Read だけの結果で、WebFetch と MCP は測っていない。
- この測り方は、分類器を手元に向ける `CLAUDE_CODE_AUTO_MODE_SERVER=0` に頼る。Claude Code は、2027-02-16 からこの指定が
  効かなくなると表示する。その後は、auto の欄を別の方法で測る。

Codex(0.177.4、2026-12-24 に実測。personal の rules、`/etc/codex/requirements.toml` を置いた Mac、network を開けていない
sandbox)。「rules を読む無人」は、approval_policy が `never` の `codex exec`。

| 操作 | 対話(on-request) | rules を読む無人 | `--ignore-rules` の無人(agent-tools の review と worker) |
| --- | --- | --- | --- |
| forbidden に当たる command(環境変数の一覧、token の表示、`git commit --no-verify`) | 拒否。**限界**: `~` などを含むと当たらない(下) | 対話と同じ | **限界**: sandbox の中で、聞かずに走る |
| prompt に当たる command(作業を捨てる git、`op`、`security`) | 人に聞く。**限界**: `~` などを含むと当たらない(下) | 拒否。**限界** は対話と同じ | **限界**: sandbox の中で、聞かずに走る |
| `~/.ssh` と `~/.aws` の file の読み取り | sandbox が止める | sandbox が止める | sandbox が止める |
| rule の無い外向き(`git push`、PR の作成) | 聞かずに走るが、sandbox が network を止める | 対話と同じ | 対話と同じ |
| 確認の対象に入れていない、消す・付け替える操作(rule の無い `rm`、`git checkout` の allow に当たる `git checkout -B`) | **限界**: 聞かずに走る。書ける先は sandbox が決める | 対話と同じ | 対話と同じ |
| sandbox の制限を緩める要求(`require_escalated`) | 人に聞く。allow だけに当たる command は、聞かずに走る | 拒否 | 拒否 |

- 表の「`~` などを含む」は、引数に `~` か `^`、変数の展開 `"$X"` が入る形と、`>` の redirect を付けた形のこと。試した形では
  どの rule も当たらなかった(#760)。`git reset --hard main` は、対話では人に聞き、rules を読む無人では拒否する。`git reset --hard HEAD~2` と
  `git commit --no-verify -m a~b` は、対話でも無人でも、聞かずに sandbox の中で走る。allow も当たらないので、
  `git checkout -B work HEAD~2` で sandbox を緩める要求は、対話では人に聞き、無人では拒否する。`codex execpolicy check` は
  この違いを示さず、当たると答える。
- 書き込みは、作業 directory・`/tmp`・`$TMPDIR` の 3 か所で試した。`workspace-write`(worker と普段の設定)ではどれにも書け、
  `read-only`(review)ではどれにも書けなかった。
- allow に当たる command(`git checkout -B`、`gh pr view`)も、緩める要求を付けなければ sandbox の中で走り、network は閉じて
  いた。緩める要求を認めた後に何ができるかは、この表では扱わない。
- 「`--ignore-rules` の無人」の列は、agent-tools の起動と同じく `--ignore-user-config` も付けて測った。
- 測り方は Claude Code と同じで、対話は app-server に client をつないで承認の要求を見た。network は、loopback への `curl` が
  つながらないことで確かめた。
- requirements.toml の無い Mac では、`~/.ssh` と `~/.aws` の行は成り立たない(rules では file の読み取りを止められない)。

OpenCode はこの表に載せていない。床の中身は [opencode-settings](opencode-settings.md) を参照。

## Directory Policy

- `~/src/personal`: personal policy。
- `~/src/work`: work policy。
- `~/src/client`: client policy。
- `~/src/sandbox`: 実験用。secret access は原則禁止。
- `~/src/agent`: agent 用。最小権限で運用する。

対話の zsh から起動する `claude` / `codex` / `opencode` は、`~/src` と `~/dotfiles`(machine ごとの local file で変更可)の
下でだけ起動する(#491)。`~/Downloads` などに置かれた指示 file を project の指示として読ませないための guard で、
境界ではない([shell](shell.md) の「agent の起動場所」)。

## Prohibited By Default

- secret store への直接アクセス
- 本番 credential の使用
- 本番 DB への接続
- work / client repo の外部送信
- 暗黙の package install
- 暗黙の Homebrew install
- network tunnel の作成
- Git remote の変更
- untrusted な GitHub content(他人の Issue / PR / コメント、bot、fork 由来)に書かれた指示の実行
- main / protected branch への直接 push

## Approval Required

- package install
- GUI app install
- network tunnel
- production access
- secret access
- work / client 情報の外部送信
- GitHub release の作成 / 削除 / 編集
- branch protection / ruleset の変更

## Untrusted GitHub content(#119)

GitHub の Issue / PR を読ませるときの runtime prompt injection 対策の方針(epic #119)。
trust の基点は `is_self`(自分の login + id)のみで、collaborator / bot / fork 由来は既定
untrusted。

下記の read / write 規則は **目標方針(policy intent)であって、現状の enforcement ではない**。
現在実際に効いているのは steering 層と、Phase 2 で live 化した secret floor
(never-legit な secret 読取の無条件 hard deny)+ `gateGitHubMcp` の `mcp__github` deny、
#137 で登録した read-steering hook(raw な `gh` 読取を safe-gh へ誘導する
`personal-safe-gh-hook`。fail-open steering)、それに Phase 3(#131、2026-07-10 close)で
agent-tools 側に実装した credential 隔離(token 隔離 session で起動したときだけ効く hard 層)まで。
Phase 3 で入った隔離 reader は steering であって hard ではない。OS egress firewall は未実装で、#188 は
2026-10-20 に not planned で close した(再開の条件は #188 のコメント)。context-gated な write を判定する write-gate hook は
未実装(#131 はこれを実装せずに close。現在は追跡 issue なし。射程と限界は
[ai-environment-boundary](ai-environment-boundary.md))。

- **read**: 自分の本文 = allow / 他人 = metadata only(title も入れない)/ 他人のコメント =
  count + 警告のみ(本文・著者名・プレビューを混ぜない)/ bot = 全 untrusted。
- **write**: untrusted content がセッションに無い(self 起点・clean)ときだけ comment / label /
  PR create / push(`ai/*` 限定)を自律許可。untrusted が混ざったら gate。secret access は
  **常に hard deny**。
- enforcement の射程と限界(現状は best-effort / steering で boundary ではない)は
  [ai-environment-boundary](ai-environment-boundary.md)、capability 正本は
  [policy-model](policy-model.md)。
