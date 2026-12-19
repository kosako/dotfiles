# dev-tunnel

別の Mac(例えば Tailscale の上で SSH できる Mac mini)で動かしている開発サーバーを、手元の Mac のブラウザから
同じ `http://localhost:<port>` で開くための CLI(#706)。SSH のローカルポートフォワーディングで、相手の
localhost のポートを手元の同じ番号のポートに転送する。エージェントが相手の Mac で出した URL を、そのまま手元で開ける。

Tailscale Serve やリバースプロキシは使わない。ホスト名が変わると、CORS、OAuth の戻り先、Vite の HMR などに影響し、
プロジェクトごとの設定の変更が要るため。dev-tunnel ではホスト名が `localhost` のままなので、各アプリの設定は変えない。
サーバーを外部のネットワークに公開することもない。

## 何がどこにあるか

| 対象 | 置き場所 | 管理 |
| --- | --- | --- |
| コマンド `~/.local/bin/dev-tunnel` | dotfiles(`dot_local/bin/executable_dev-tunnel.tmpl`、`dev-tunnel` module) | `chezmoi apply`(personal だけ。接続はしない) |
| 設定 `~/.config/dotfiles/dev-tunnel.local` | 手元(非コミット、Mac ごと) | 人が書く。暗号化バックアップに載る([private-backup](private-backup.md)) |
| 接続先の SSH の alias(`HostName`、`User` など) | `~/.ssh/config.local`(非コミット) | 人が書く([ssh](ssh.md)) |
| 制御ソケット `ctl` と状態 `forwards` | `~/.local/state/dotfiles/dev-tunnel/`(0700) | dev-tunnel が作り、消す |

相手の Mac には何も入れない。SSH で入れて、TCP の転送を許していればよい(macOS の sshd の既定で許している)。

## 設定

`~/.config/dotfiles/dev-tunnel.local` に、接続先の alias と、普段使うポートを書く。`#` で始まる行はコメント。

```text
# dev-tunnel の設定 (docs/dev-tunnel.md)
host mini
ports 3000 3001 5173 8000 8080
```

- `host` は `~/.ssh/config.local` に書いた alias を 1 つだけ書く。英数字と `.`、`_`、`-` だけを受け付け、`user@` は書かない
  (ユーザーは alias の `User` に書く)。
- `ports` は空白で区切って並べる。行を分けて何行書いてもよい。1〜65535 の 10 進数で、先頭の 0 と重複は受け付けない。
- 書式に合わない行があれば、`up` と `add` は行の番号と理由を出し、ssh を起動せずに exit 2 で止まる。中身を shell として
  実行することはない。symlink も受け付けない。
- `status`、`remove`、`down` は、設定が壊れていても、既存の接続を確かめたり解除したりするために制御ソケットを通る。
  新しい接続は作らない。`remove` と `down` は設定を読まない。
- `status` は、設定が壊れていても記録から接続の状態を出し、接続中なら相手の Mac で `nc -z` も実行する。設定と比べる
  表示はしない。設定から外れた固定のポートを `fixed*` とせず、転送していない固定のポートも出さない。`pending` の
  ポートは、種類を `unknown` と出す。最後に設定の誤りを出し、exit 2 で終わる。接続の状態が分からないとき
  (lock を取れない、state の directory があるか判定できない、など)は、その理由を出してから設定の誤りを出し、同じく
  exit 2 で終わる。

## 使い方

```sh
dev-tunnel up            # 接続して、設定の固定のポートをまとめて転送する
dev-tunnel add 4321      # 4321 をこの接続の間だけ転送する(一時)
dev-tunnel remove 4321   # 一時の 4321 だけを外す
dev-tunnel status        # 接続と、各ポートの転送とアプリの状態
dev-tunnel down          # dev-tunnel の接続だけを閉じる
```

- `up` をもう一度実行しても、接続は増えない。すでに転送しているポートはそのままで、まだのポートだけを足す。
- `add` は接続しているときだけ使える。接続が無ければ、先に `up` を求める。`down` してから `up` し直すと、一時のポートは消える。
- 接続中に設定の `host` を書き換えたときは、`add` も `up` と同じく転送せずに止まる。前の Mac に転送しないためで、
  `down` してから `up` し直す。
- `remove` で外せるのは一時のポートと、`pending` のポートだけ。固定のポートは `down` まで残る。
- `status` は、転送の有無(FORWARD)と、相手の Mac でそのポートにアプリが応答するか(APP)を分けて出す。転送していても、
  アプリが止まっていれば `not responding` になる。転送か解除の途中で止まったポートは `pending` と出る。
  `remove` で消すか、`add`(固定のポートは `up`)で転送し直す。

```text
host: mini
connection: up (master pid 41797)
  PORT  KIND       FORWARD        APP (on the remote)
  3000  fixed      forwarded      responding
  5173  fixed      forwarded      not responding
  8080  fixed      not forwarded  -
  4321  temporary  forwarded      responding
```

終了コードは、0 が成功、1 が失敗、2 が使い方や設定の誤り。command ごとの意味は次のとおり。

| command | 0 | 1 | 2 |
| --- | --- | --- | --- |
| `up` | 固定のポートをすべて転送した | 転送できないポートがある、接続できない、など | 使い方か設定の誤り(ssh を起動しない) |
| `add` | 指定したポートをすべて転送した | 転送できないポートがある、接続していない、接続先が設定の `host` と違う、など | 使い方か設定の誤り(ssh を起動しない) |
| `remove` | 指定したポートをすべて外した | 外せないポートがある、接続していない、など | 使い方の誤り |
| `status` | 接続の状態を出せた(転送できていないポートや `pending` のポートがあっても 0) | 接続していない、接続の状態が分からない(理由を出す)、など | 使い方か設定の誤り。設定の誤りは最後に出し、その前に接続の状態か、それが分からない理由を出す |
| `down` | 接続を閉じた。もとから接続していなかったときも 0 | 接続を確かめられない、閉じられない、など | 使い方の誤り |

未接続の `down` が 0 なのは、止まった状態にするのが目的で、それがすでに満たされているため。`up` と `add` は、
1 つでも転送できないポートがあれば 1 で終わり、そのポートを `NOT forwarded` と理由つきで出す。

## 仕組み

- 転送はすべて、dev-tunnel 専用の SSH の接続(master)が運ぶ。master は `~/.local/state/dotfiles/dev-tunnel/ctl` に
  制御ソケットを持ち、ポートの追加と取り消しはそのソケットを通して行う(`ssh -O forward` / `-O cancel`)。
  `down` は、このソケットに終了を頼むだけ(`ssh -O exit`)。ほかの SSH の session は、別の接続と別の制御ソケットを
  使うので、`up`、`remove`、`down` の影響を受けない。
- SSH の設定を読むのは master の起動だけ(alias を解決するため)。制御とアプリの確認の ssh は `-F none` で起動する。
  設定を読むと、alias の `LocalForward` まで master に頼んでしまうため(2026-12-14 に実測)。同じ ssh に
  `ProxyCommand=false` を付け、ソケットが使えないときに自分で新しい接続を作らないようにする。
- master は `-f -N -M` で起動する。SSH の設定にある `LocalForward` などは引き継がず(`ClearAllForwardings=yes`)、
  session も開かない。`ServerAliveInterval=15` と `ServerAliveCountMax=3` で、起きている間に相手が約 45 秒応答
  しなければ master は終わる。master が終わると、`status` が `down` と出し、`up` を求める。起きたまま Wi-Fi を
  切った実機の確認では、3 分ほどのうちに `down` になった(2026-12-15)。正確な時間は測っていない。
- スリープしても、接続が切れるとは限らない。蓋を閉じて約 100 秒スリープした実機の確認では、master は同じ process の
  まま残り、復帰の後も転送が続いた(2026-12-15、#708)。スリープの間は ssh の process も止まり、応答の確認が
  進まないためと考えられる。数十分から一晩のような長いスリープで切れるかは、確かめていない。復帰の後にページを
  開けなければ、`status` を見て、`down` なら `up` し直す。
- 各ポートは、手元の `127.0.0.1` と `::1` の両方で待ち受ける。ブラウザは `localhost` にどちらでつないでもよいため。
  両方の待ち受けができたときだけ、転送できたと数える。片方だけできたときは、できた方を取り消して失敗として出す。
  相手の Mac への転送先は `localhost` で、相手の sshd が `127.0.0.1` と `::1` の両方を試す。Vite のように `::1` だけで
  待ち受けるアプリにも届く(2026-12-14 に macOS の sshd で実測)。どちらの側もループバックの外には出ない。
- ssh には、master が持つ転送の一覧を返す command が無い(`-O channels` にも listener は出ない。2026-12-14 に
  OpenSSH 10.5 で実測)。そのため、固定と一時のポートは `forwards` に記録し、master の pid と結びつける。別の pid の
  master の記録は使わない。動いている master の pid と記録が合わないときは、接続先と転送が分からないので、`up`、
  `add`、`remove` は止まり、`down` してから `up` するよう案内する。記録の接続先と設定の `host` が違うとき(接続中に
  設定を書き換えたとき)も、`up` と `add` は同じ案内で止まる。
- 転送も解除も、ssh に頼む前に state に `pending` と書き、両方の半分を ssh が確かめたときだけ `fixed` / `temp` に
  進めるか、消す。ssh の答えは、計測した文言だけを信じる。転送は、master が拒んだ(255 と計測した文言)なら
  その半分は無く(2 行がそろって、ほかの行が無いときだけ)、それ以外の失敗(要求した ssh が答えの前に終わった、など)なら結果が分からないので、あるかもしれない
  半分を取り消す。取り消しは、ssh が 0 で終わって何も出さないか、すでに無い転送の 2 行だけを出したときに通ったと
  数える(ssh は master が拒んだ取り消しでも 0 で終わる)。取り消しを確かめられなければ `pending` に残す。
  途中で止まっても、転送できたと誤って数えることはない。もとから `pending` だったポートは、転送し直しに失敗しても
  `pending` のまま残す(前の半分がまだ待ち受けているかもしれないため)。state を書けなかったときは、そこで止まる。
- 制御ソケットの path は 86 byte まで。unix socket の path の上限(macOS で 103 byte)から、ssh が作成中に足す
  17 文字を引いた値で、home が長すぎる環境では起動の前に止める。UTF-8 の名前は文字数より多くの byte を使うので、
  byte で数える。
- 前の master が残したソケット(強制終了や再起動の後)は、`up` が起動の前に消す。残っていると、ssh は制御ソケットを
  作らずに接続を続け、dev-tunnel から制御できない接続ができるため(実測)。消すのは、ソケットが無いか、ssh が 255 で
  終わり、このソケットへの接続が `Connection refused` か `No such file or directory` だったと答えたときだけ。それ以外
  (ssh が起動できない、ソケットの名前にソケットでない file がある、など)は、生きた master を制御できなくしないよう、
  何も消さずに止まる。消せなかったときも先へ進まない。`down` も、終了を頼んだ後にソケットが残れば失敗にする。
- `up`、`add`、`remove`、`down` は同時に 1 つだけ動く。lock は `lock` の file の flock で、process が終わると外れるので、
  古い lock を片付ける手順は無い。`status` は lock を共有で取り、確認の最中に接続が入れ替わらないようにする(`status`
  どうしは同時に動ける)。ssh はすべて lock の descriptor を閉じて起動し、master は lock を持たない。
- `ctl`、`forwards`、`lock` の symlink と、自分のものでない state の directory は受け付けない。state は新しい file に
  書いてから置き換える。
- state の directory が無いと確かめられたときだけ、接続していないと見なす。親の directory を検索できないときのように
  確かめられなければ、`down`、`status`、`remove` は理由を出して 1 で終わり、ssh は起動しない。`status` は、設定にも
  誤りがあれば最後にそれを出し、2 で終わる(終了コードの表)。判定は repo の
  `scripts/lib-policy.sh` の `absence_confirmed` と同じで、親に入れない理由が「無い」(ENOENT、ENOTDIR)のときだけ無いと数える。
- `status` の APP 列は、master を通して相手の Mac で `nc -z localhost <port>` を実行して決める。10 秒で区切り
  (perl の alarm)、確かめられなければ `unknown` と出す。perl は lock にも使う(macOS と Linux に標準で入っている)。
- `allowNetworkTunnels` が false の profile では、`up` と `add` は接続しない(値は render のときに埋め込む)。その前に
  作った接続にも、転送を足さない。`status`、`remove`、`down` は見るか閉じるだけなので動く。apply、shell の起動、
  doctor は接続しない。
- preflight は、apply の前に `~/.local/bin/dev-tunnel` があれば(同じ名前の自分のコマンドなど)、apply が置き換えることを
  warn する。中身は読まず、実行もしない(#720)。設定の file は管理しないので、置き換えない。

## 制限と注意

- 手元で全 interface(`*:<port>`)に待ち受けているアプリとは衝突しない。ループバックを名指しした dev-tunnel の待ち受けが
  優先され、`localhost` では転送の方につながる(2026-12-14 に実測)。手元でループバックに待ち受けているアプリとは衝突し、
  そのポートは `NOT forwarded` になる。使っている process は `lsof -nP -iTCP:<port> -sTCP:LISTEN` で見る。
- `::1` を持たない Mac では、どのポートも転送できない(macOS の `lo0` は通常 `::1` を持つ)。
- APP 列が見るのは TCP の接続だけで、HTTP の応答までは見ない。相手の Mac に `nc` が無いときは `unknown` になる。
- 相手の SSH が Tailscale SSH のときも、TCP の転送と多重化は手元の ssh と相手の server の機能による。実機の確認手順で
  確かめる。
- 長いスリープの後に接続が残るかは、確かめていない(仕組みの節)。
- 切れたときに自動でつなぎ直すこと、起動中のポートを自動で見つけること、Stream Deck・herdr・エージェントとの連携は、今回の対象外。

## 実機での確認手順

1. `~/.ssh/config.local` に alias を書き、`ssh <alias> true` が通ることを見る。
2. 設定の file に `host <alias>` と `ports 3000 3001` を書く。
3. 相手の Mac で 2 つのサーバーを起動する(例: `python3 -m http.server --bind 127.0.0.1 3000` と、`--bind ::1 3001`)。
4. `dev-tunnel up` を実行し、手元のブラウザで `http://localhost:3000` と `http://localhost:3001` を開く。
5. 相手の Mac で 4321 のサーバーを起動し、`dev-tunnel add 4321` の後に `http://localhost:4321` を開く。
6. `dev-tunnel remove 4321` を実行する。4321 は開けず、3000 と 3001 は開けたままになる。
7. 別の terminal で `ssh <alias>` の session を開いたまま `dev-tunnel down` を実行する。その session は切れない。
8. `dev-tunnel up` をやり直すと、`dev-tunnel status` に 4321 は出ない。
9. 起きたまま Wi-Fi を切り、`dev-tunnel status` を繰り返し実行して、`down` と出るまで待つ。`status` は表示を自動で
   更新しない。切った直後は `connection: up` のまま APP 列が `unknown` になることがある。2026-12-15 の確認では、
   3 分ほどのうちに `down` と出た。短いスリープでは接続が切れないことがあるので、スリープはこの確認に使わない
   (仕組みの節)。
10. Wi-Fi をつなぎ直して `dev-tunnel up` を実行し、また転送できることを見る(2026-12-15 の時点では未確認)。

## 関連

- `~/.ssh/config` と `config.local` の分担は [ssh](ssh.md)。
- `allowNetworkTunnels` などの capability は [policy-model](policy-model.md)。
- 設定ごとの正本と配布は [config-ownership](config-ownership.md)。
