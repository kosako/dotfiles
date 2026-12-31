# CI の runner 用の VM(`ci-runner-vm` module、#656)

private の repo の CI を手元で走らせる agent-tools の `personal-ci-runner`(agent-tools#803)は、job ごとに container を
作って self-hosted runner を動かす。その container を動かす VM を、Colima の profile `ci` として dotfiles が用意する。
otel backend が載る default の profile とは別の VM にし、CI の job と同居させない。

## 何を管理するか

| もの | 正本 | 誰が動かすか |
| --- | --- | --- |
| profile `ci` の設定 `~/.colima/ci/colima.yaml` | dotfiles(`dot_colima/ci/colima.yaml`) | `chezmoi apply` が置く |
| VM の作成・停止 | 人 | `colima start --profile ci --save-config=false`。login のときの起動は下の自動起動 |
| VM の中身(disk、docker の image と container)、Colima の状態(`~/.colima/_lima/` など) | Colima(管理しない) | Colima |
| runner の本体と設定(`~/.config/agent-tools/ci-runner.json`。`docker_context` は `colima-ci`) | agent-tools | 人が設定を書く。runner は下の自動起動が起こす(手で `serve` や `once` を動かしてもよい) |
| login のときの自動起動 | dotfiles(ci-runner-autostart module、[ci-runner-autostart](ci-runner-autostart.md)) | launchd(wrapper が `--save-config=false` で起こし、守りと DNS を確かめてから runner を起動する) |

apply は file を置くだけで、VM を作りも起動もしない。personal の profile だけが module を列挙する。

## 設定の値

- CPU 4・memory 6 GiB・disk 40 GiB(2026-11-29 に決めた)。job を 1 つずつ動かす前提で、runner の設定の例の container
  (CPU 2・memory 4096 MB)が 1 つ入り、VM と docker の分の余裕がある。disk は後から増やせるが、減らせない。
- arch は `aarch64`。runner は linux/arm64 の image を digest で固定する。
- 次の 5 つが守りの値で、`test-ci-runner-vm.sh` がそれぞれを pin する。
  - `mounts: null`。host の directory を VM に見せない。**`[]` にしない**。`[]` は Colima の既定で、`$HOME` を書き込み可で
    共有する(実測)。`null` は `--mount none` が保存する値。
  - `autoActivate: false`。起動しても、今の docker の context(`colima`)を切り替えない。otel backend と、人の docker の
    command は default の VM のまま。runner は context の名前(`colima-ci`)を明示して使う。
  - `portForwarder: none`。VM の port を host に出さない。既定(`ssh`)では、lima が VM の中で待ち受ける port を host に
    転送し、host の全 interface に出る port もある。CI の VM は host に何も出す必要がない。
  - `sshConfig: false`。`~/.ssh/config` を書き換えない。
  - 下の「塞ぐ規則」の provision の script。
- provision の script はほかに 2 つある。1 つは VM の DNS を今の IP に合わせ(下の「VM の DNS」)、もう 1 つは VM の時計を
  合わせるものを `timesyncd` だけにする(下の「VM の時計」)。
- Colima 0.10.3 が書く key をすべて書く。書かない key は Colima の既定になり、既定は上の守りを外す。

## 初回の手順

1. file を置く(全体の `chezmoi apply` でもよい)。`~/.colima/ci` がまだ無ければ、[target を絞って反映する](../README.md#target-を絞って反映する)のとおりにする。

   ```sh
   chezmoi apply ~/.colima/ci/colima.yaml
   ```

2. VM を作る。**flag は `--save-config=false` だけを付ける**(下の「Colima の動き」)。

   ```sh
   colima start --profile ci --save-config=false
   ```

   出力に `error running after-boot provision script(s)` の warning が出たら、塞ぐ規則か、時計の設定が入っていない。VM は起動して
   しまうので、止めて原因を見る(`colima stop --profile ci`)。

3. 確かめる。`./scripts/doctor.sh` の「CI runner VM」の節が、host の共有なし、規則あり、名前を引けること、時計を合わせるのが
   `timesyncd` だけであることを ok で出す。docker の context が `colima` のままであることも見る(`docker context show`)。

4. 塞いでいることを、container から確かめる。default の profile の otel backend が動いていて、host の `127.0.0.1:4318` が
   答える状態で行う(答える相手がいないと、塞いだのか待ち受けがないのかを見分けられない)。

   ```sh
   docker --context colima-ci run --rm alpine:3.22 sh -c \
     'wget -q -O /dev/null -T 5 http://host.lima.internal:4318/; echo "host rc=$?"; wget -q -O /dev/null -T 10 https://github.com/; echo "github rc=$?"'
   ```

   host は `download timed out` で終わり、GitHub は `rc=0` になる。規則がないと、host は `404 Not Found` を返す。

## 起動するとき

- いつも `colima start --profile ci --save-config=false` で起動する。`--save-config=false` が無いと、Colima はこの file を
  自分の書式(Colima の comment)に書き直す。値は変わらないが、managed の file と違うので doctor の managed drift の節が
  報告する。`chezmoi apply` で戻る。
- ほかの flag(`--cpu` など)を付けない。VM がこの file と違う設定で動く。値を変えるときは、下の「値を変えるとき」。
- 止めるときは `colima stop --profile ci`。

## 塞ぐ規則

CI の job(container)から、host の loopback で待ち受ける service(otel backend など)に届かないようにする。

- 入口は lima の host の gateway(`192.168.5.2`、名前は `host.lima.internal`)。lima はこの address を host の loopback に
  つなぐ。docker の bridge の gateway(`172.17.0.1`)からは届かない(agent-tools#803 の smoke)。
- provision の script(`mode: after-boot`)が、起動のたびに専用の nftables の table(`inet dotfiles_ci_guard`)を作り直す。
  forward の hook で、gateway への転送と、IPv6 の転送をすべて落とす。docker の default の bridge は IPv6 を持たない。
- docker の iptables の規則とは別の table にする。docker の規則の並びに関係なく、落とす規則が効く。
- after-boot は、VM の起動の後、docker の起動の前に、VM の user で走る(だから `sudo`)。`mode: system` は root で走るが、
  失敗しても warning すら出ない(実測)。
- gateway の address は、file の `network.gatewayAddress` と script の address の 2 か所にある。2 つを揃える
  (`test-ci-runner-vm.sh` が見る)。doctor は、VM の今の default route の gateway と table を比べる。

実測(2026-11-29、使い捨ての profile)では、規則がないとき container から host の `127.0.0.1:4318` が `404` を返し、規則が
あると timeout になった。DNS と GitHub には届いた。規則は VM の再起動の後にもかかり、VM の中で docker を再起動しても残った。

## VM の DNS

VM と container は、VM の中の dnsmasq に、VM 自身の IP(`192.168.5.x`)で問い合わせる。VM の IP は起動のたびに DHCP で決まり、
変わりうる。

- Colima は起動のたびに、今の IP を dnsmasq の設定(`/etc/dnsmasq.d/01-colima.conf`)と `/etc/resolv.conf` に書く。ただし 0.10.3 は、
  dnsmasq に更新が来ているとこれを飛ばす。入っているかを `apt list` の `[installed` で見ていて、更新待ちの表示は
  `[upgradable from: …]` になるため。Colima の main では直っている(abiosoft/colima#1640、2026-12-22 の時点で release は無い)。
- 飛ばされた起動で IP が変わると、dnsmasq は前の IP で待ち受けられずに止まり、VM からも container からも名前を引けない。
  2026-12-16 の再起動で起き、runner が 3 つとも GitHub につながらなかった(#710)。
- そこで 2 つ目の provision の script(`mode: dependency`)が、起動のたびに、default route の IP を 2 つの file に書いて dnsmasq を
  起動し直す。Colima が書けた起動では、同じ IP を書くだけになる。初回の起動では Colima の設定がまだ無いので、何もしない。
  default route がちょうど 1 つで、IP が読めるときだけ書き、ほかは何も書かずに失敗する。
- `dependency` は root で、Lima が起動の途中に走らせる `apt-get update` より前に走る。`after-boot` ではこの後になる。
  rsync がまだ入っていない作ったばかりの VM では、名前を引けない `apt-get update` を 5 分以上待った(実測)。
- nameserver を gateway(`192.168.5.2`)にはしない。container は VM の `/etc/resolv.conf` を写すので、gateway への問い合わせは
  上の「塞ぐ規則」が落とす。

実測(2026-12-22、使い捨ての profile)では、2 つの file に使われていない IP を書いて起動し直すと、script が無いときは dnsmasq が
止まって名前を引けず、あるときは VM からも container からも引けた。塞ぐ規則も効いたままだった。

## VM の時計

VM の時計を合わせるのは、VM の中の `systemd-timesyncd` だけにする(#828)。

- 何もしないと、時計を合わせるものが 2 つある。Lima の `lima-guestagent` は、Mac の時計と 100 ms を超えてずれると、10 秒ごとに
  VM の時計を Mac に合わせて一気に変える。`timesyncd` は、NTP の server の時刻へ少しずつ寄せる。Mac と NTP がそれより大きく
  ずれている間は 2 つが引き合い、VM の時計は速く進んでは 10 秒ごとに後ろへ飛ぶ。時間を測る test が、まれに落ちる。
- `ci` では 2.5 日の間に、Lima が 1,884 回書き換え、158 件の job のうち 41 件の途中で起きていた(2026-12-31 に Lima の log を集計)。
- そこで 3 つ目の provision の script(`mode: after-boot`)が、systemd の設定の file を 2 つ書き、2 つの service を起動し直す。
  - `lima-guestagent` から、時計を変える capability(`CAP_SYS_TIME`)だけを外す。ほかの仕事は続く。
  - `timesyncd` の server を `time.apple.com` にする。Mac が使う server と同じで、既定の `ntp.ubuntu.com` より近い(応答が 259 ms と
    5 ms)。問い合わせの間隔は最大 64 秒にする(既定は約 34 分)。Mac がスリープから戻ったとき、VM の時計の遅れを直すものが
    ほかに無いため。
- 起動のたびに 2 つの service を起動し直す。作ったばかりの VM は、2 つの file が無いまま起動するため。
- `lima-guestagent` から外すのは、`timesyncd` が動いているのを見た後にする。途中で失敗したら、前の起動で書いた file も消して
  `lima-guestagent` に戻し、時計を合わせるものが無い VM にしない。そのとき `colima start` は warning を出し、時計は飛びうる。
- 2 つの file は VM の disk に残る。script を外しても元には戻らないので、戻すときは VM の中の file を消して起動し直す。

実測(2026-12-31、使い捨ての profile)では、Mac より 160 ms 進んだ時刻を返す NTP の server を VM に置いて 55 秒測った。今までの設定では
時計が 118〜139 ms ずつ 5 回後ろへ飛び、この設定では 0 回だった。その間、Lima の書き換えは `operation not permitted` で失敗し続けた。

## Colima の動き(実測、colima 0.10.3)

- `~/.colima/<profile>/colima.yaml` が先にあれば、`colima start --profile <profile>` はそれで VM を作る。
- `--save-config=false` が無い start は、file を Colima の書式で書き直す(comment を Colima の template のものに替える。値は
  同じ)。`--save-config=false` を付けると、作るときも、起動し直すときも、file に触れない。
- `mounts: []` は `$HOME` を書き込み可で共有する。`mounts: null` は何も共有しない。
- provision の script が失敗しても、`colima start` は成功で終わる(exit 0)。after-boot は warning を 1 行出し、system は何も
  出さない。VM は、失敗した script の設定(塞ぐ規則など)が無いまま動く。`mode: dependency` の失敗は、VM の中の `/var/log/cloud-init-output.log` にだけ残る。
- `autoActivate: false` で、docker の context は変わらない。context `colima-ci` は作られる。
- `portForwarder: none` でも、docker の context は使える。lima は host の port を 1 つも持たない。

## 値を変えるとき

1. `dot_colima/ci/colima.yaml` を直し、`test-ci-runner-vm.sh` の pin も直す(PR)。
2. 使い捨ての profile で確かめる。file を `~/.colima/<使い捨ての名前>/colima.yaml` に写し(hostname だけ替える)、
   `colima start --profile <名前> --save-config=false` で起動して、上の「初回の手順」の 3 と 4 を当てる。終わったら
   `colima delete --profile <名前> --data --force` で消す。
3. merge の後に、下の「VM を起動し直す」の手順で apply と起動をやり直す。

disk は増やすことしかできない。memory と CPU は、起動し直すと効く。

## VM を起動し直す

下の手順は、2 つの file の directory (`~/.colima/ci` と `~/.config/dotfiles`) がある前提で書いている。始める前に見て、無いものが
あれば、手順にある `apply` の行を[target を絞って反映する](../README.md#target-を絞って反映する)のとおりに分ける。
wrapper だけを先に置くと、launchd が古い設定のまま runner を起動しうるので、順番は変えない。

自動起動([ci-runner-autostart](ci-runner-autostart.md))を使っているときは、runner が job を流していない間に、自動起動の job を先に
止める。止めずに VM だけを止めると、launchd が 60 秒以内に wrapper を起こし直し、apply する前に、古い file のまま VM が起動しうる。

```sh
launchctl bootout gui/$(id -u)/local.dotfiles.ci-runner
colima stop --profile ci
chezmoi apply ~/.colima/ci/colima.yaml ~/.config/dotfiles/ci-runner-autostart
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.dotfiles.ci-runner.plist
```

最後の bootstrap で wrapper が VM を起こし、守りと DNS を確かめてから runner を起動する。

自動起動を使っていないとき、この login の間だけ job を止めてあるとき(plist は残る)は、job に触れずに VM だけを起動し直す。

```sh
colima stop --profile ci
chezmoi apply ~/.colima/ci/colima.yaml ~/.config/dotfiles/ci-runner-autostart
colima start --profile ci --save-config=false
```

どちらの手順でも、wrapper を一緒に apply する。設定だけが新しいと、今か次の login で、古い wrapper が新しい検査をしないまま runner を
起動しうるため。

job が登録されているかは `launchctl print gui/$(id -u)/local.dotfiles.ci-runner` で分かる(exit 113 なら登録されていない)。doctor の
action も同じ command で見分けて、どちらかの手順を出す。読み取れなければ手順を決めず、この command を案内する。

## doctor

「CI runner VM (report-only)」の節。値(address、共有の path)は出さない。どれも期限付きの読み取りで、起動も変更もしない。

| 確かめること | 結果 |
| --- | --- |
| managed の file があるか | 無ければ 反映する action。何も問い合わせない |
| colima と jq があるか | 無ければ item で、何も問い合わせない |
| profile の状態(`colima list --json`) | 無い → item(未作成)。止まっている → item。ほかの状態 → warn。読めない・答えない → 未確認の warn |
| 動いている VM の host の共有(`colima ssh --profile ci -- mount`) | 無ければ ok。virtiofs・9p・sshfs の行が 1 つでもあれば action(上の「VM を起動し直す」)。root の file system の行が無い答え(空、mount の一覧でない)は未確認 |
| 動いている VM の DNS(`colima ssh --profile ci -- sh -c '…'` で、`github.com`、`colima.internal` の順に `getent` で引く) | `github.com` を引ければ ok。VM の dnsmasq だけが答える `colima.internal` しか引けない → warn(Mac が offline か)。どちらも引けない → action(上の「VM を起動し直す」)。答えない・読めない、`getent` が名前が無い(exit 2)以外で失敗した → 未確認 |
| 動いている VM の時計を変えられるもの(`colima ssh --profile ci -- systemctl show lima-guestagent systemd-timesyncd …`) | `lima-guestagent` に `cap_sys_time` が無く、`timesyncd` が動いていれば ok。ほかの組み合わせ(2 つとも合わせる、`lima-guestagent` だけ、どちらも合わせない、止まっている `lima-guestagent` が動けば 2 つになる)は、それぞれの理由で action(上の「VM を起動し直す」)。答えない・読めない、どちらかの service が答えに無い → 未確認 |
| 動いている VM の規則(`ip -4 route show default` と `sudo -n nft list table inet dotfiles_ci_guard`) | table が file の書く形と行ごとに同じで、落とす address が今の gateway なら ok。table が無い、ほかの規則がある、address が違う → action(上の「VM を起動し直す」)。route が読めない、default route が 1 つでない → 未確認 |

login の常駐の登録の有無は、別の節「CI runner autostart」が見る([ci-runner-autostart](ci-runner-autostart.md))。

## 限界

- 塞ぐのは host の gateway だけ(2026-11-29 に決めた)。host の全 interface で待ち受ける service には、host の LAN の address
  と Tailscale の address の両方で、container から届く(2026-12-23 に、`--cap-drop ALL` の container から port 1 つで測った。
  gateway 宛は同じ port で落ちた)。VM の IPv4 の規則は gateway のほかの宛先を落とさないので、LAN と tailnet のほかの機器にも
  届きうるとみなす(測っていない)。届く先を internet だけにするなら、private の address の範囲も塞ぐ(別に決める)。
- 規則は VM の中にある。VM の中で root になれる process は外せる。job は container の中で、capability を持たずに動く
  (runner が `--cap-drop ALL` と `no-new-privileges` で起動する)ので、container の中からは VM の規則を変えられない。
- DNS の script が IP を書くのは起動のときだけ。動いている間に DHCP の IP が変わると、次の起動まで名前を引けない(起きたことは無い)。
- 時計は、`timesyncd` の仕方で変わる。小さいずれは少しずつ直すが、大きいずれは一気に直す(実測では、160 ms は少しずつ、2.5 秒は
  一気だった)。VM の時計が大きく進んでいれば、後ろへ飛ぶこともありうる。
- NTP の server に届かない間と、起動の後に `timesyncd` が止まったときは、VM の時計を直すものが無い(後のほうは doctor が action を出す)。
  Mac がスリープから戻った後は、次の問い合わせまで最大 64 秒ほど遅れたままに
  なる見込み(スリープは試していない)。起動の直後も、最初の同期までは 0.1〜0.5 秒ずれていた。
- Mac の時計と 100 ms を超えてずれている間、Lima の log と VM の journal に、書き換えの失敗の warning が 10 秒ごとに出る。
- doctor が時計で見るのは、systemd が持つ設定の値で、動いている process の capability ではない。script が service を起動し直すので、
  ふだんは同じになる。自動起動の wrapper は時計を見ない。見ると、file を apply した後、VM を起動し直すまでの間に、runner が
  1 つも起動しなくなるため。
- 規則の script が失敗しても VM は起動する。doctor が見るのは doctor を走らせた時点だけ。
  手で `personal-ci-runner serve` や `once` を起動するときは、起動前に守りを確かめない。
  自動起動では wrapper が `serve` の起動前に VM の守りを確かめる。合わなければ `serve` を起動しない
  ([ci-runner-autostart](ci-runner-autostart.md) の「wrapper の動き」)。
- Colima や VM の image を上げると、nft の表示の形が変わりうる。そのときは doctor が action を出す。上の「初回の手順」の 4 で
  確かめ直し、doctor の期待を直す。
- `--save-config=false` を付け忘れた start は、file を書き直す(値は同じ)。doctor の managed drift の節で分かる。
- 自動起動は ci-runner-autostart module が持つ。module の無い profile では、machine を再起動したら人が起動する。

## 検証

- `scripts/test-ci-runner-vm.sh`: personal だけが apply すること、managed-by の見出し、pin した値、守りの値の 1 つずつ、
  mode(0644 / 0755)、`~/.colima` のほかの file に触れないこと。DNS の script は、ダミーの `ip` と `systemctl` で動かし、IP が
  変わったとき・同じとき・決まらないとき・`ip` が失敗したとき・初回の 5 つを見る。DNS を検査する command も、ダミーの `getent` で動かす。
  時計の script は、ダミーの `sudo` と `systemctl` で動かし、書く file の中身と順番、どの段で失敗しても
  `lima-guestagent` の file が残らず、script も失敗することを見る。
- `scripts/test-doctor.sh` の CV の case: 偽の colima で、上の doctor の表の分岐と、読み取りだけの command を走らせることを
  見る。規則の table は、実測の表示と、managed の script から取り出したものの 2 つで ok になる。
- 実機の確かめ方は上の「初回の手順」の 3 と 4。
