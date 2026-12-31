# CI の runner の自動起動(`ci-runner-autostart` module、#656 の後半)

private の repo の CI を手元で走らせる agent-tools の `personal-ci-runner`(agent-tools#803)を、login のときに launchd で
起動する。launchd の user agent が dotfiles の wrapper を起動し、wrapper が VM `ci`([ci-runner-vm](ci-runner-vm.md))を
起こして守りと DNS を確かめてから、`personal-ci-runner serve` に exec する。`serve` は repo ごとに待機の runner を 1 つ保つ常駐の
loop で、契約の正本は agent-tools の `docs/ci-runner.md` の「serve」の節。

## 何を管理するか

| もの | 正本 | 誰が動かすか |
| --- | --- | --- |
| launchd の user agent `~/Library/LaunchAgents/local.dotfiles.ci-runner.plist` | dotfiles(`private_Library/private_LaunchAgents/`) | `chezmoi apply` が置く。launchd が次の login から読む |
| wrapper `~/.config/dotfiles/ci-runner-autostart` | dotfiles(`private_dot_config/dotfiles/executable_ci-runner-autostart`) | launchd |
| VM `ci` の設定 | dotfiles(ci-runner-vm module) | wrapper が `colima start --profile ci --save-config=false` で起こす |
| runner の本体(`~/.claude/agent-tools/scripts/personal-ci-runner`) | agent-tools | agent-tools の sync が配る |
| runner の設定(`~/.config/agent-tools/ci-runner.json`。対象の repo の一覧) | 人(agent-tools の契約) | 人が手で書く。repo ごとに人が認めた記録を兼ねる |
| log `~/Library/Logs/dotfiles-ci-runner.log` | 管理しない | wrapper と `serve` が追記する |

apply は 2 つの file を置くだけで、`launchctl` を呼ばない。ただし `~/Library/LaunchAgents` に置いた plist は、次の login から
launchd が読んで起動する。**module を personal の profile に列挙することが、自動起動を入れることになる**(agent-tools#803 の
「人の操作」の承認は、この列挙を入れる PR の merge の前に取った)。

## wrapper の動き

1. 出力を log に追記する形にする(開けないときは launchd の行き先のまま)。
2. 電源を見る。バッテリーで動いていれば、VM を止めて、電源がつながるまで待つ(下の「電源」)。次の検査より先に見る。起動に要る file が
   無い Mac でも、動いている VM をバッテリーで残さないため。
3. 起動に要る file を見る。runner の設定が無ければ、受け持つ repo の無い Mac なので、VM を起動せずに exit 0 で終わる(#786)。
   故障ではなく、launchd が 60 秒ごとに起こし直すので、log には書かない(#815)。`~/.colima/ci/colima.yaml` が無いときも起動しない。
   無いまま `colima start --profile ci` を走らせると、Colima の既定(`$HOME` を書き込み可で共有する)で VM ができてしまう。runner の
   本体が無いとき、設定が regular file でないか、その directory を辿れないときも起動しない。電源を待つ間に file が消えることもあるので、起動の直前に見る。
4. `colima start --profile ci --save-config=false`。VM が動いていれば「already running」ですぐ戻る(実測)。
5. VM の守りを読み戻す。doctor の「CI runner VM」の節と同じ 3 つの読み取りと、同じ期待で照合する。
   - `colima ssh --profile ci -- mount`: virtiofs・9p・sshfs の行が 1 つも無く、root の file system の行がある。
   - `colima ssh --profile ci -- ip -4 route show default`: default route がちょうど 1 つで、gateway がある。
   - `colima ssh --profile ci -- sudo -n nft list table inet dotfiles_ci_guard`: 規則の table が、managed の provision の script が
     書く形と行ごとに同じで、落とす address が今の gateway。

   wrapper は repo に依らずに配備されるので、照合の規則は doctor と別に書いてある。片方だけを変えて判定がずれないよう、
   `scripts/test-lib.sh` の `ci_vm_case` の表に、片方だけが通すと危ない答えを並べる。その各行で wrapper と doctor が同じ判定を
   返すことを、`test-ci-runner-autostart.sh` と `test-doctor.sh` で固定する(#721)。
6. VM の中から名前を引けるかを読む(#710)。引けないまま `serve` を起こすと、runner が GitHub につながらず、job が待ち続ける。
   `colima ssh --profile ci -- sh -c '…'` の 1 回で `github.com`、`colima.internal` の順に引き、最初に引けた名前を答えさせる。
   `github.com` を引けたときだけ先へ進む。`colima.internal` は VM の dnsmasq だけが答える名前で、これだけ引けるなら Mac が offline
   など VM の外の理由、どちらも引けないなら VM の DNS の故障として、log の文言を分ける。doctor の「CI runner VM」の節も同じ
   command と同じ判定を使い、`ci_vm_case` の表でそろえる。VM の時計は doctor だけが見る(理由は
   [ci-runner-vm](ci-runner-vm.md) の「限界」)。
7. どれかを確かめられなければ、理由を log に 1 行書いて exit 1 で止まり、`serve` を起こさない。provision の script が失敗しても
   `colima start` は成功で終わり、自動起動では起動の出力を誰も読まないため(2026-11-29 に人が決めた)。
8. バッテリーのある Mac では、`serve` の直前にもう一度電源を見る。VM の起動中に抜かれていれば、`serve` を起こさずに exit 0 で終わる。
   launchd が wrapper を起動し直し、2 で VM を止めて待つ。
9. 全部が通れば `exec personal-ci-runner serve`。launchd が止めるときの TERM は `serve` に直接届く。バッテリーのある Mac では、
   その前に電源の見張りと `caffeinate` を横に起こす。

start と読み取りには期限を付ける(start は 600 秒、読み取りは 60 秒)。bash 3.2 と macOS には timeout が無いので、`/usr/bin/perl` の
親が期限を持つ。

- command は、group の持ち主の process が起こす。持ち主は自分の process group を作り、command を起こして終わりを待ち、exit status を
  pipe で親に知らせる。その後も TERM を無視して残り、親が group に KILL を送るまで消えない。親は持ち主を最後に回収するので、
  group の番号(持ち主の pid)は、親が signal を送っている間はほかの group に取られない。fork の間は signal を止めておくので、
  signal が group の無いところに届くこともない。
- 期限が来たら group ごとに TERM、command が 2 秒で終わらなければ KILL を送り、exit 124 で返す。子に `alarm` を残して exec する形は
  効かない。colima は Go の program で、自分に届いた SIGALRM では止まらない(実測: 3 秒の期限で `colima ssh -- sleep 20` が 20 秒
  動いた)。
- 読み取りの答えは pipe でなく一時 file に書かせる。孫が出力を開いたまま残っても、wrapper は読み取りが終われば先へ進み、残った
  group には TERM を送り、0.2 秒後に KILL を送る(`$(...)` で受けると、孫が pipe を持つ間は期限の後も待ち続ける。TERM を無視する
  孫は、`AbandonProcessGroup` のため bootout でも止まらない)。start の group は残し、持ち主だけを止める(VM の hostagent は離れて
  動く)。
- launchd の TERM(bootout、logout)は wrapper にだけ届く。wrapper は perl を background で起こして `wait` するので、trap がすぐに
  走り、TERM・INT・HUP を perl に渡す。渡す先は `jobs -p` で探す(bash は trap を command の区切りで走らせるので、`&` で起こした
  perl はその時点で job の表にある。`$!` を変数に入れる前の TERM でも取りこぼさない)。perl は子の group を同じ手順で止めて exit 143
  で返し、wrapper も 143 で終わる。start や読み取りの途中で bootout しても、次の bootstrap と重なる処理は残らない。
- perl の待ちは 0.1 秒ずつの `select` に区切り、そのたびに signal の印を見直す。perl は signal の handler を次の区切りで走らせる
  ので、印を見てから `select` に入るまでの間に届いた signal は、長い `select` を起こさない(実測: 印が立ったまま `select` は指定の
  1.5 秒を待った)。区切ってあるので、どこで届いても待ちは 0.1 秒で切れる。
- 一時 directory は、どの終わり方でも消す(KILL を除く)。`serve` に exec する前にも消す。

## 電源(#786)

CI の job は、電源につながっている間だけ受け付ける。持ち運ぶ Mac を 2 台目にしても、外で電池を減らさないため。電源の状態は
`pmset -g ps` の 1 行目で見る。どの Mac にも同じ file を配り、設定の項目は持たない。

| Mac の状態 | wrapper の動き |
| --- | --- |
| バッテリーが無い | `serve` だけを動かす。#786 より前と同じ |
| 電源につながっている | `serve` の横に、電源の見張りと `caffeinate -s -w <serve の pid>` を置く。`-s` は電源につながっている間だけスリープを止め、`-w` は `serve` と一緒に終わる |
| バッテリーで動いている(起動のとき) | VM を止めて待つ。15 秒ごとに電源を見て、つながったら VM の起動に進む |
| バッテリーに切り替わった(VM の起動中) | `serve` を起こさずに終わる。launchd が wrapper を起動し直し、上の行の待ちに入る |
| バッテリーに切り替わった(`serve` の途中) | 10 秒おきに続けて 4 回バッテリーなら(30 秒)、見張りが `serve` に TERM を 1 回送る。`serve` が後片付けをして終わると、launchd が wrapper を起動し直し、同じ待ちに入る |

- 途中の job も止まる。GitHub で失敗になるので、やり直す。終わるまで続ける形は、runner の本体に「新しい job だけを断る」機能が
  要るので入れていない。持ち出すときはふたを閉じることが多く、続けても終わらない見込みのため。
- 止めるのは、`Battery Power` とはっきり読めたときだけ。読めなければ数え直し、動かし続ける。常時起動の Mac の CI を、読み取りの
  失敗で止めないため。待っている間は逆で、読めなければ待ち続ける。
- 見張りは `serve` の子で、親が `serve` でなくなったら、`pmset` の答えを待つ途中でも 1 秒以内に終わる。
  `serve` は自分が起こした子だけを待つので、後片付けを妨げない。
- UPS で動いているときは `UPS Power` と出る。バッテリーとはみなさない。
- 実測(2026-12-27、バッテリーのある Mac、macOS 27.3)。時間は、`pmset -g log` に電源の変化が出てから数えた。どれも手は加えていない。
  - 電源を抜くと、途中の job は 50 秒で失敗になり(走っていた step は `cancelled`)、直後に runner の登録が GitHub から消えた。
    VM も止まった。
  - 挿し直すと、22 秒で次の job が始まった。
  - バッテリーのまま眠っていた Mac を、ふたを開けて電源につなぐと、42 秒で job が始まった。
  - 電源につないだままふたを 14 分閉じても(外付けの画面は無し)、眠らずに、その間に job が最後まで通った。`pmset -g log` には
    `Entering DarkWake state due to 'Clamshell Sleep'` と出て、`Entering Sleep state` は出ない。画面が自動で消えた間も、job は
    進んだ(2026-12-26)。
  - `pmset -g log` の assertion の欄には、電源につながって `serve` が動いている間だけ、システムのスリープを止める `PrevSleep` が
    出た。

## 2 台目の Mac に入れる

1. agent-tools の sync で runner の本体を配る。
2. `~/.config/agent-tools/ci-runner.json` を人が書く。混んでいる repo だけを書く(agent-tools の `docs/ci-runner.md`)。runner の登録の
   名前と state は Mac ごとに別なので、1 台目と同じ repo を書ける。
3. VM `ci` を作る([ci-runner-vm](ci-runner-vm.md))。
4. 下の「入れる手順」に進む。

設定を書くまでは、apply しても VM も `serve` も起動しない。電源につながっている間は、launchd が 60 秒ごとに wrapper を起こし、wrapper は
何もせずに終わる。設定を書けば、次の回から起動する。

## launchd の値

| key | 値 | 理由 |
| --- | --- | --- |
| `ProgramArguments` | `/bin/sh -c 'exec "$HOME/.config/dotfiles/ci-runner-autostart"'` | launchd が agent に `HOME` を渡すので、plist に home の path を書かない(どの machine でも同じ file になり、XML の escape も要らない) |
| `EnvironmentVariables` | `PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin` だけ | gh・docker・colima は Homebrew にある。runner の `#!/usr/bin/env ruby` が今と同じ `/usr/bin/ruby` を選ぶよう、system の dir を前に置く。`GH_REPO` と `GH_HOST` は渡さない(`serve` は立っていると起動しない) |
| `RunAtLoad` | true | login(と bootstrap)のときに起動する |
| `KeepAlive` | true | どの理由で止まっても起こし直す。止めるのは `launchctl bootout` だけ |
| `ThrottleInterval` | 60 | 起こし直すまでの間。設定の誤りなどで直ちに止まる間は、60 秒ごとに起動と失敗を繰り返す(log に数行ずつ) |
| `ExitTimeOut` | 90 | `serve` は TERM から子が終わるまで最大 75 秒待つ。既定では足りない(下の実測) |
| `AbandonProcessGroup` | true | job が終わっても、launchd が残った子に TERM を送らない。子の `once` は `serve` から TERM を受け、自分で後片付けを終える |

### 実測(2026-11-29、macOS 26.7、試し用の label の job を一時的に登録して測った)

- launchd の中から `personal-ci-runner check` が通った。PATH の ruby・gh と、keychain の gh の token は launchd の中でも使える。
- launchd から `colima start --profile ci --save-config=false`: VM が動いているときは「already running」ですぐ exit 0、止まって
  いるときは 30 秒で起動して exit 0。job が終わった後も VM は動き続ける(lima の hostagent は親が launchd で、自分の
  process group を持つ)。
- launchd から `serve` を動かして bootout すると、待機の runner の `once` は TERM で container を止めて登録を消し、`serve` も
  すぐ終わった。GitHub の runner の登録・container・記録は残らなかった。
- TERM を無視して動き続ける試しの script で、止めるまでの時間を測った。既定では TERM から約 5 秒で止められた。
  `ExitTimeOut` を 90 や 120 にしても、bootout では TERM から約 60 秒で止められた。
- `AbandonProcessGroup` が false(既定)では、本体が止められたときに launchd が process group の子にも TERM を送った。true では
  送らなかった。どちらでも、子に KILL は送られなかった。

## 入れる手順(承認の後)

1. file を置く(全体の `chezmoi apply` でもよい)。directory がまだ無い file は、[target を絞って反映する](../README.md#target-を絞って反映する)のとおりにする。

   ```sh
   chezmoi apply ~/Library/LaunchAgents/local.dotfiles.ci-runner.plist ~/.config/dotfiles/ci-runner-autostart
   ```

2. 次の login から launchd が起動する。今すぐ起動するなら、人が bootstrap する。

   ```sh
   launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.dotfiles.ci-runner.plist
   ```

3. 確かめる。`./scripts/doctor.sh` の「CI runner autostart」の節が、job の loaded and running を ok で出す。log の最後に
   `starting personal-ci-runner serve` と `serve: 始めます` の行がある。設定の repo に runner が 1 つ online で待っている。

## 変えるとき・止めるとき

- runner の設定(`repos` など)を変えたら、`serve` を起動し直す(`serve` は起動のときに 1 回だけ読む)。

  ```sh
  launchctl kickstart -k gui/$(id -u)/local.dotfiles.ci-runner
  ```

- plist を変えたら(PR の merge と apply の後)、launchd に読み直させる。走っている CI の job は止まるので、合間に行う。
  飛ばすと、次の login まで前の定義で動く。doctor が比べる項目([scripts/README.md](../scripts/README.md) の `doctor.sh`)が
  違えば、action で知らせる(#765)。

  ```sh
  launchctl bootout gui/$(id -u)/local.dotfiles.ci-runner
  launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.dotfiles.ci-runner.plist
  ```

- VM の設定を変えたとき、VM を起動し直すときは、[ci-runner-vm](ci-runner-vm.md) の「VM を起動し直す」の順で行う(自動起動の job を
  先に止める)。
- この login の間だけ止めるなら、`launchctl bootout gui/$(id -u)/local.dotfiles.ci-runner`。次の login でまた起動する。VM は
  止まらない(止めるなら `colima stop --profile ci`)。
- 自動起動をやめるなら、personal の profile から module を外す PR を出し、merge の後に bootout して plist を消す。module を
  外しても、chezmoi は置いた file を消さない。doctor が「plist left in place」の action で手順を出す。

## doctor

「CI runner autostart (report-only)」の節。どれも読み取りだけで、起動も停止もしない。

| 確かめること | 結果 |
| --- | --- |
| plist と wrapper | 無い・wrapper が実行できない → action(`chezmoi apply`)。そのときは job を問い合わせない |
| ci-runner-vm module | 列挙されていなければ warn(wrapper が起動しない) |
| runner の本体 | 無い・実行できない → warn |
| runner の設定 | 無い → item(wrapper は VM も `serve` も起動しない)。regular file でない・dir を辿れない → warn。中身は読まない |
| job の状態(`launchctl print gui/<uid>/local.dotfiles.ci-runner`) | running → ok。バッテリーで動いていれば、30 秒続いたら `serve` と VM を止めて待つことを item で加える(いま待っているかは見分けられない)。その前の run の終わり方が読めなければ、未確認の warn も出す。読み込まれていて running でない → warn(最後の run の終わり方と log の場所)。ただし、runner の設定が無く、最後の run が exit 0 なら、することが無いだけなので item。ほかの答えの読み方は、launchd の 3 つの job で共通([scripts/README.md](../scripts/README.md) の `doctor.sh`) |
| module が列挙されていない profile | plist が残っていれば action(bootout と `rm -i`)。無ければ ok |

## 限界

- 本物の login からの起動は、2026-12-16 の再起動の後の 1 回だけ確かめた。login の後に wrapper が VM を起動し、`serve` が始まった
  ことが log に残っている。このとき VM の DNS は止まっていて、#710 で直した。直した後の login はまだ無い。
- launchd が止めるまでに待つのは、bootout では約 60 秒(実測)。job を流している最中の `once` は、TERM から container を止めて
  登録を消すまでに最大約 60 秒かかるので、`serve` が子の終わりを待つ途中で止められうる。そのときも子は止められずに残って
  後片付けを続け、記録は残るので、次の `cleanup` が続きをする(agent-tools の不変条件)。`serve` の「終わっていない子を出す」約束
  (agent-tools の `docs/ci-runner.md` の約束 3)は守られないことがある。logout と shutdown のときの待ち時間は測っていない。
- wrapper が守りと DNS を確かめるのは `serve` を起こす前の 1 回だけ。動いている間に VM の規則が外れても、名前を引けなくなっても、
  次の起動か doctor までは分からない。
- Mac が offline の間は `github.com` を引けないので、`serve` は始まらない。launchd が 60 秒ごとに起こし直し、つながれば始まる。
- log は回さない。行が増えるのは、job ごとの `once` の起動と終わり、10 分ごとの `cleanup`、起動の失敗の繰り返し。
- 設定の誤りや runner の本体が無い間は、60 秒ごとに起動と失敗を繰り返す(`colima start` は VM が動いていれば数秒で戻る)。
- machine が眠っている間は CI が進まない(agent-tools#803 の「気をつけること」)。電源につないでおけば、ふたを閉じても眠らなかった
  (上の「電源」の実測)。確かめたのは 1 台だけで、ほかの機種と macOS の版では分からない。
- ふたを閉じるのと同時に電源を外すと、見張りが 30 秒を数える前に眠る。runner の登録は残り、GitHub では約 1 分で offline に
  なる。見張りは短い復帰のたびに少しずつ数えるので、`serve` を止めたのは 75 分後で、登録もそのとき消えた(実測、2026-12-26)。
  その間に始まった job は 1 台目が受けた。`colima stop` は眠りをまたいで 300 秒の期限を過ぎ、失敗として log に出た。
  launchd が wrapper を起動し直すと、今度は成功した。job の途中でこうなったときの終わり方は測っていない。
- `launchctl setenv` で `GH_REPO` か `GH_HOST` を session 全体に立てると、`serve` は exit 2 で起動しない(wrapper は外さない)。

## 検証

- `scripts/test-ci-runner-autostart.sh`: personal だけが apply すること(work の自前の file は byte 単位で不変)、plist の
  managed-by の見出し(2 行目)、plistlib で読んだ key と値が pin どおりであること(macOS では `plutil -lint` も)、home の path を
  書かないこと、PATH の順、`GH_REPO`・`GH_HOST` が無いこと。`~/Library` と `LaunchAgents` が 0700(plain な source の directory
  では chezmoi が既存の `~/Library` を 0755 にする。実測)、plist 0644、wrapper 0755、ほかの agent の plist に触れないこと。
  wrapper は、偽の colima と runner で、上の「wrapper の動き」の各分岐を確かめる。加えて、ALRM と TERM を無視して止まる読み取りを
  期限が切ること(60 秒の期限を 1 回待つ。test の側で見張りを付け、期限が効かなくても test は止まらない)、止まった start の最中の
  TERM で数秒のうちに 143 で終わり何も残らないこと(起動の直後の 0〜0.5 秒の TERM も含む。`&` と次の命令の間は外から狙えないので、
  wrapper から取り出した trap の関数が、pid を変数に持たない job を止めることも確かめる)、孫が出力を持ったまま残る読み取りで
  待たずに先へ進み孫も止まること(TERM を無視する孫は KILL で止まる)、一時 directory を残さないことを見る。perl の待ちの
  区切りは、外から時間で狙っても戻りを捕まえられない(区切らない形に戻しても時間の case は通った)ので、`select` が 0.1 秒で区切って
  あることを code の上でも確かめる。電源は、テスト用の `pmset` と `caffeinate` で、上の「電源」の表の各行、見張りの数え方、見張りが
  `serve` より長く残らないことを見る。VM の答えは doctor の test と同じもの
  (`test-lib.sh`)で、規則の table は managed の provision の script から取ったものでも通す。
- `scripts/test-doctor.sh` の CA の case: 偽の launchctl で、上の doctor の表の分岐と、決まった `launchctl print` だけを走らせる
  ことを見る。
