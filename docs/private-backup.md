# Private-config backup

public な dotfiles git には置けない **private な設定**(`.local` 上書き、curated な
アプリ設定)を、ユーザー指定先に **age 暗号化**で退避し、再セットアップ時に復元する
仕組み。目的は同期インフラではなく **災害復旧(単方向 backup→restore)**。

`docs/local-overrides.md` は「private な値は `.local` に置き git に入れない」と定めるが、
それを退避・復元する手段が無い(バックアップ空白地帯)。本機能がその空白を埋める。

当初の設計と論点は issue #60(close 済み)。現行の規約の正本は本ドキュメントで、以後の変更もここへ上書きで反映する。

## 確定した規約

- **対象は curated 宣言ベース。** 層1(`.local` 上書き)+ 層2(個別アプリ設定 file)。
  plist 丸ごとは扱わない(キャッシュ・GUI 状態・マシン固有値が混ざり復元事故になる)。
- **アーカイブは secret を含みうる前提。** `.zshrc.local` 等は secret を含み得る
  (`docs/local-overrides.md`)。よって **age 暗号化は必須**。1Password は secret の
  system-of-record(意図的な単独 secret はそちらに置き、この backup を secret 倉庫に
  しない)であって、設定に混入する secret を捕捉することとは排他ではない。
- **暗号化は age identity 鍵(X25519)**。長期 secret は identity(`AGE-SECRET-KEY-1...`)で、
  1Password に保管する(「1Password に単一 secret」を維持)。backup は公開鍵(recipient
  `age1...`)で暗号化するので secret 不要。verify / restore は identity で復号する。
  当初は passphrase(scrypt)方式だったが、age CLI が passphrase を実 TTY からしか読めず
  op からの非対話供給(#51)ができないため identity 鍵方式へ変更した(経緯は issue #60)。
- **保管先はユーザー指定パス。** 固定 git repo に縛らない(外付け / クラウド同期
  フォルダ等)。成果物生成と保管場所を分離する。指定先を選ばないため、成果物自体を
  暗号化しておく。

## 2 層リスト

- **public baseline**(`.chezmoidata/backup-paths.yaml`、本 repo にコミット):
  誰の環境でも当たり障りない public-safe なパスのみ。「何を追っているか」を repo で
  可視化する。shell の上書きファイル `.zshrc.local` / `.zprofile.local` も含む。
  local 補足と違って任意ではないので、この file が無い、regular file でない、1 件も宣言しないときは、何も書かずに
  backup を止める(exit 1)。tracked file の欠けた checkout で、補足の分だけの archive を完全と記録し、前の backup を
  置き換えないため(#575)。
- **local 補足**(`~/.config/dotfiles/backup-paths.local`、非コミット):
  client 固有・private なパスはここだけに書く。backup はこの file 自体を**通常の payload として
  canonical path `.config/dotfiles/backup-paths.local` に捕捉**する(manifest の `files[]` に
  hash 付きで載り、`entries[]` には `origin: supplement` で 1 行)。restore は他の file と同じ規則
  (dry-run / `--skip-existing` / 既存の退避 / symlink 親拒否)で **常にこの canonical path へ**戻し、
  復元した home からの次回 backup は flag なしでそれを読む。`--local-supplement PATH` で別の場所を
  渡しても、その source path は manifest に記録されず復元先にも使わない(backup 時の入力に過ぎない。
  #208)。public-safety を守りつつリストごと復元できる。
  既定の場所に補足が無ければ、補足なしで続ける(補足を持たない machine の普通の状態)。`--local-supplement` で
  渡した path に file が無ければ usage error(exit 2。recipients file と同じ扱いで、打ち間違えた path で private な
  path が全部欠けた archive を作らない)。補足が在るかを確かめられない(親の directory を検索できない。下の #414 と
  同じ判定)ときは、どの path が欠けるかも分からないので、既定の場所でも渡した path でも、何も書かずに backup を
  止める(exit 1。読めない補足と同じ扱い、#421)。補足の場所にある symlink が regular file に辿り着かない(dangling、
  または検索できない directory を通る)ときも同じく止める(exit 1)。相対 path の判定は、継承した `CDPATH` に左右されない。
  **旧 archive**(#208 以前)は補足を archive 最上位に同梱していた。この member は今も受理されるが
  検証も復元もされないので、更新後に backup を取り直す(旧形式を読む分岐は持たない)。

`backup-paths.yaml` の各 entry:

| field | 必須 | 内容 |
| --- | --- | --- |
| `path` | ✓ | canonical な home-relative パス。先頭 `/`・`..`・`.` component・重複 `/`・末尾 `/`・制御文字・glob メタ文字(`* ? [`)は禁止。`path` を最後に持つ行形式なので path 中の `\|` も曖昧にならない |
| `type` | | `file` / `dir`(期待する種別)|
| `category` | | public-safe な自由ラベル(例 `shell` / `ssh`)。**`\|` と制御文字は不可**(行形式の区切りなので、含むと path が変質する。#246)|

`validate-policy.sh` がこれらを機械的に検査する(home-relative / glob 禁止 /
type は `file` か `dir` のみ / path 重複を fail-closed)。パスの public-safety 自体は人間レビューの責務。
entry の**構造**(map であること・`path` が非空文字列で制御文字を含まない・`type` / `category` は
文字列で `|` と制御文字を含まない)は共有 parser(`backup_paths_in`)が **file 全体を先に検査**し、
1 件でも不正なら行を出さず fail する(#246)。baseline(validate-policy)と非コミットの local 補足
(backup 実行時)の両入口が同じ規則で拒否され、補足の不正 entry が無言で落ちたり、`|` 入りの
category で path が変わったりしない。`type` の値(`file` / `dir` 以外を拒否)は共有 parser では見ないので、
補足の各 entry を集める時点で backup が検査し、file・entry・type を名指しして止める(#330。以前は
manifest の自己検査まで進んで「invalid manifest schema」で止まり、原因が分からなかった)。不正な補足では
backup は archive も marker も書かない。

## スクリプト

`scripts/private-backup.sh`(人が手で起動する。backup は自動の job からも起動する。下の「自動の backup」):

```sh
# backup: baseline + local 補足を解決し、暗号化アーカイブと marker を書く
private-backup.sh backup --out PATH [--recipient AGE1... | --recipients-file PATH] \
                         [--local-supplement PATH] [--yes]
# verify: アーカイブを 0700 temp に復号し manifest と突き合わせ検証(HOME には書かない)
private-backup.sh verify --in PATH (--identity PATH | --identity-command CMD)
# restore: verify した上で HOME(or --target-home)へ復元。既定 dry-run、--apply で実行
private-backup.sh restore --in PATH (--identity PATH | --identity-command CMD) \
                          [--apply] [--skip-existing] [--target-home DIR]
```

- 値をとる option(`--out` / `--recipient` / `--in` / `--identity` / `--target-home` など)は、値が無いか、
  次の語が `-` で始まると usage error(exit 2、`<option> needs a value`)にする(#330。`--out --yes` を
  `--yes` という file への書き出しとして受け取らない)。`-` で始まる path は `./-name` と書く。
- backup の `--out` は file の path を指定し、既存の directory (directory への symlink を含む) は拒否する。
- `--out` に marker (`~/.local/state/dotfiles/private-backup.json`) と同じ file を指定したときも、staging の前に拒否する (exit 2)。同じ file を指す symlink、`..` を含む別の書き方、相対 path、marker の directory がまだ無い home での同じ path も拒否する。path 全体を、大文字小文字を区別しない file system と同じ規則 (Unicode の大文字小文字の畳み込みと NFD の正規化。perl で行う) で比べる。APFS では `PRIVATE-BACKUP.JSON` や、`k` が Kelvin の記号 (U+212A) の名前も marker を開くため。区別する file system でも拒否するので、archive には別の名前を付ける。perl は、受け継いだ `PERL_UNICODE`・`PERL5OPT`・`PERL5LIB`・`PERLLIB` を外して走らせ、perl が無いときは ASCII の大文字小文字だけを比べる。在る一番深い directory が同じ (`-ef`。cd -P が書き換えない firmlink の path など) なら、その下のまだ無い要素と名前も同じ規則で比べる。marker の rename の直前にも同じ file かを確かめ、同じなら archive を残して marker を更新せず exit 1 にする (#717)。
- recipient は flag か非コミットの `~/.config/dotfiles/private-backup.recipient` から取得。
  無ければ fail-closed(平文や宛先なしのアーカイブを作らない)。公開鍵は repo にコミットしない。
- identity は `--identity PATH` か `--identity-command CMD`(= #51 の op seam、`op read op://...`
  を想定)。後者は出力を /dev/fd 経由で age に渡し、秘密鍵をディスクに置かない。
- archive は、下の「backup の自己検証」を通った tar をそのまま age で暗号化する。平文の tar は、staging と同じ 0700 の temp に
  だけ置き、終わったら消す。アーカイブ内のパスは home 相対(`-C` で絶対パスを含めない)。
- backup は捕捉 0 件なら空アーカイブを書かず fail(補足リストだけの archive も空扱い)。symlink /
  不在 / 非正規 / 読取不可のファイルは skip(warn)。ただし実在するのに読めない file は、設定が archive から
  欠けるので、下の「捕捉の不完全」として marker に記録する(#398)。検索の権限が無い directory の下の宣言は、file が
  在っても無いように見えるので、不在とは扱わず同じく「捕捉の不完全」にする(#414。不在と扱うのは、親の directory に入れない
  理由が「途中が無い」(ENOENT)か「途中が directory でない」(ENOTDIR)のとき、または親に入れたときだけ。symlink を
  経由する path も、解決した先で判定する)。重複宣言(dir とその配下 file)は 1 回だけ捕捉する。
  補足リスト自身は宣言より先に canonical path で捕捉するので、baseline / 補足が同じ path を宣言して
  いても entry / file は重複しない(補足の copy が優先)。
- **directory 列挙の途中失敗(#242)**: 宣言 directory の `find` が途中で失敗(読めない subdirectory 等・
  exit 非 0)した場合、列挙できた file は捕捉して**継続**する(読取不能 file と同じ warn + skip の契約。
  abort はしない)が、その directory を skip 1 件として数え、`capture INCOMPLETE` を warn し、marker に
  `capture_incomplete: true` を記録する。実在するのに読めない file(宣言した file も directory の配下も)も
  同じく `capture INCOMPLETE` と `capture_incomplete: true` にする(#398)。在るかどうかを確かめられない宣言(親の
  directory を検索できない、#414)も同じ。archive に入れられない名前の file(下の「入れられない名前」)も同じ。通常の skip(任意の baseline file が不在)とは区別する。
  self-check / verify は archive と manifest の整合を証明するだけで、**元 directory の完全取得は証明しない**
  (完全性は marker が持つ)。doctor は `capture_incomplete` を読み、true なら再 backup を next action に
  出す。field の無い旧 marker は unknown(完全と推定しない)。
- **入れられない名前(#751)**: `*`・`?`・`[`・`..`・制御文字を含む名前と、`._` で始まる名前(その名前の directory の下も)の
  file は archive に入れない。`._` は、macOS の tar がほかの file の metadata とみなし、何も言わずに落とすため。該当する file は
  名前を warn に出し、捕捉の不完全にする。補足リストに直接書いた path が安全でない形や正規でない形で拒まれたときも、不完全にする。
  自動の backup は、名前を直すか宣言から外すまで、毎日取り直して通知する。
- 日本語の名前は入れられる。macOS の tar は、合成済みの文字(1 文字の「が」など)を分解した形で展開するので、archive と
  manifest の名前は Unicode の NFD にそろえて比べる(APFS も 2 つの形を同じ名前として扱う。#751)。manifest の 2 行が、file
  system では 1 つの file になる名前(2 つの形、大文字と小文字)なら、復元が同じ file を 2 回書くことになるので拒む。
- 書き込み前の確認は `--yes` で省略できる。`--yes` なしでは TTY での対話確認が必須:
  TTY が無い(cron / CI など無人実行)場合は明示エラーで **exit 非 0**、対話で decline
  した場合も **exit 非 0**(アーカイブを書かなかった実行は成功を返さない。無人実行での
  バックアップ欠落が exit 0 で監視をすり抜けるのを防ぐ)。無人実行は `--yes` を明示する。
- verify / restore は schema version 1 と metadata の型、非空の files 配列、各 path の安全性・一意性、
  各 file の SHA-256・mode・size、archive 内 file 集合との一致を検証する。JSON parse や列挙 query が
  失敗した場合も拒否し、restore は検証済みの path 一覧だけを使用する。
- **backup の自己検証(#224・#751、常時 on)**: 暗号化の直前に、staging を tar に固め、0700 の temp に展開し、
  verify / restore と**同じ検査関数**(member の検査・展開・manifest との照合)を当てる。不合格なら `--out` を作らず
  marker も更新せず exit 非 0。検査に通ったその tar を暗号化するので、残る違いは暗号化と復号だけになる。復号には identity が
  要るため backup では確かめない(`verify` の契約)。以前は staging だけを見ていて、tar が名前を変えたり file を落としたりした
  archive を「完全」と記録しえた。受理条件は 3 コマンドで共有し、backup 独自の緩い検査は持たない。off にする flag は無い
  (対象は小さな private path 集合で、コストは無視できる)。
- **書き込みは rename で置き換える(#398)**: archive は `--out` の隣に実行ごとに作る dir
  (`<out>.partial.XXXXXX`)へ書き、marker の記録も隣の一時 file に書き終えてから、archive、marker の順に
  rename で置き換える。同じ `--out` への並行の実行が互いの書きかけの file を取り違えない。archive の rename
  より前に失敗・中断した実行は、既存の `--out` と前回の marker をそのまま残す(一時の dir と file は後始末で
  消す)。archive の rename の後、marker の rename が終わる前に失敗・中断したとき(rename や一時の dir の
  削除の失敗、INT / TERM)は、新しい archive と前回の marker が残り、exit は非 0。marker の path が
  directory なら拒否する(rename の時点で directory に変わっていた場合も、rename の後に検査して拒否する)。
  **同じ `--out` への並行の実行は非対応**(#414): archive と marker は別々に rename し、2 つの更新を一緒に排他する
  lock は持たない。並行に走ると、最後に残る archive と marker が別の実行のものになりうる(marker は最後に marker を
  rename した実行のもの)。捕捉の完全さが違う 2 つの実行が交差すると、不完全な archive に `capture_incomplete: false`
  が対応しうるので、同じ `--out` への backup は 1 つずつ走らせる。lock を入れないのは、強制終了で残った lock が
  次の backup を手で消すまで止めるため(手動の backup で並行に走らせる場面より起きやすい失敗になる)。
- restore は verify を通った後のみ復元する(整合 NG なら拒否)。**既定 dry-run**(何も書かない)、
  `--apply` で実行。既存ファイルは上書き前に **timestamp 付き退避 dir**(復元先 home(既定 `~`、
  `--target-home` 指定時はその dir)の `.local/state/dotfiles/restore-backup-<UTC ts>.<ランダム>/`。
  最初の退避の前と、最後の結果に、実 path を表示する。途中で止まったときは、前の表示を頼りに戻す。
  やり直すと退避 dir は別になる)へ move。`--skip-existing` で既存は触らない。
  **symlink 化した親ディレクトリ経由の書き込みを拒否**して HOME 外への escape を防ぐ。退避先が既に存在する
  場合も上書きせず拒否する。verify と同じ展開前 member 検証を共有。
  restore が新しく作る親 directory は、復元先・退避先・state の途中の階層を含めて **0700** とし、既存 directory の mode は変更しない。

## 段階

- **第1段(完了)**: リスト schema + parser + validate + `age` を catalog に追加(宣言レイヤ)。
  runtime secrets gate。backup(machine-neutral manifest + age identity 暗号化 +
  指定先書き出し + local 補足の捕捉。#208 で最上位同梱から payload 化)+ verify。doctor の report-only section
  (public baseline の解決 + marker からバックアップ有無/最終日時。local 補足は存在のみ・
  中身は読まない)。
- **第2段(完了)**: restore(dry-run 既定 / `--apply` / 既存は timestamp 退避 / 0700 temp /
  home-relative 検証 / symlink 親ディレクトリ経由の書き込み拒否 / verify 済みアーカイブのみ復元)。
  冒頭で `require_secrets_access` を通す。
- **第3段(#671)**: 自動の backup(`private-backup-auto` module。下の「自動の backup」)。

## 新マシン bootstrap 手順(復元チェーン)

復号に必要な信頼の起点は age identity 鍵で、それは 1Password にある。そして 1Password へ
アクセスする手段(`op` の設定・sign-in 材料)を **backup の中身に依存させない**。逆順だと
「backup を復号するには identity が要る → identity は 1Password → 1Password access は backup
の中」で循環する。よって新マシンでは下記を**手で用意してから** restore する。**順序を守る**:

1. **公開 dotfiles を入れる**: chezmoi + yq を入れ `chezmoi init`([README](../README.md) の
   Quickstart)。これは public 設定だけで、private 設定(本機能の対象)は含まれない。
2. **age を入れる**: `brew install age`。catalog の宣言レイヤ(#53)に載るが install action は
   手動起動なので、ここでは手で入れる。verify / restore が age に依存する。
3. **1Password を用意する(信頼の起点・手動)**: 1Password app と `op` CLI を入れ、sign-in する。
   **backup から復元しない** —— backup を復号する identity がまだ無いため。op の設定 / sign-in
   材料を「backup にだけ置く」ことは禁止([docs/secrets.md](secrets.md) の責務範囲・対象外:
   実 fetch は利用者側で、dotfiles は secret 素材を保持しない)。
4. **age identity を 1Password から取り出す**: identity は `op read` で**参照**する(値を
   ディスクに落とさない)。dotfiles はこの fetch を実行せず、利用者の手元操作に閉じる(secrets.md)。
5. **restore する**: まず dry-run で差分を確認し、問題なければ `--apply`。
6. 復元した承認の一覧を見直す。中身は backup を取った日のものなので、その後に取り消した分が戻っていれば消す(#751)。
   `~/.config/agent-tools/ci-runner.json` にある repo は、次の login から CI の runner が自動で動く
   ([ci-runner-autostart](ci-runner-autostart.md))。`~/.config/dotfiles/claude-permissions-allow.local` にある host は、
   次の apply で Claude Code の許可に入る。
7. 復元の後に、`chezmoi apply` をもう一度行う。復元した `claude-telemetry.local` や `claude-permissions-allow.local` は、apply のときに
   読まれて `~/.claude/settings.json` に入る。復元しただけでは効かない(#751)。
8. agent-tools を配備したら、もう一度 `chezmoi apply` する。Git の hook gate は、agent-tools が配備されているときだけ
   配線される([git-hook-gates](git-hook-gates.md))。
9. `./scripts/doctor.sh` を走らせ、next actions に加えて、各節の `[warn]` と `[info]` も読む。入れていない package、作っていない
   VM、登録されていない常駐の job は、next actions に手順が載らず、件数だけのことがある。

```sh
# identity をディスクに置かず op 経由で age に渡す(op:// は placeholder。実 vault/item 名は repo に書かない)
./scripts/private-backup.sh restore --in /path/to/archive.age \
  --identity-command 'op read op://Personal/dotfiles-age-identity/identity'

# 差分を確認したら --apply を付けて反映(既存ファイルは timestamp 退避 dir へ move)
./scripts/private-backup.sh restore --in /path/to/archive.age \
  --identity-command 'op read op://Personal/dotfiles-age-identity/identity' --apply
```

restore は `allowSecretsAccess=true` の profile でのみ実行できる(environmentKind が work / client / sandbox /
agent の profile では拒否。backup / verify も同じ gate)。data の誤りでそれらの profile の `allowSecretsAccess` が
true になっていても、environmentKind の違反として拒否する(#357)。
復元後に**新しい backup を作る**には公開鍵(recipient)が要る ——
`~/.config/dotfiles/private-backup.recipient` を置くか `--recipient` で渡す(公開鍵なので
secret ではないが repo にはコミットしない)。

## 自動の backup(`private-backup-auto` module、#671)

手で取る backup に加えて、launchd の user agent が 7 日ごとに自動で取る。verify と restore は手動のまま。設計の判断は #671。

| もの | 持ち主 | 置く・書く |
| --- | --- | --- |
| launchd の user agent `~/Library/LaunchAgents/local.dotfiles.private-backup.plist` | dotfiles(`private_Library/private_LaunchAgents/`) | `chezmoi apply` が置く。launchd が次の login から読む |
| wrapper `~/.config/dotfiles/private-backup-auto` | dotfiles(`private_dot_config/dotfiles/`) | `chezmoi apply` が置く。launchd が起動する |
| 置き場の file `~/.config/dotfiles/private-backup-auto.local` | 人(git / chezmoi の管理外) | 人が書く。消すと止まる |
| wrapper の記録 `~/.local/state/dotfiles/private-backup-auto.json` | wrapper | 試すたびに wrapper が書き直す |
| log `~/Library/Logs/dotfiles-private-backup.log` | wrapper | wrapper と `private-backup.sh` の出力を追記する |

### 動き

- launchd は wrapper を login のときと毎日 12:00 に起動する(`RunAtLoad` と `StartCalendarInterval`)。launchd の man には、
  sleep の間に過ぎた回は起きたときに 1 回にまとめて起動するとある。電源が切れていた日は、login のときの起動で拾う。
- 置き場の file が無ければ、wrapper は log に 1 行書いて exit 0 で終わる。
- yq が PATH に無いときと、4.54.1 より古くて記録を読めないときは、記録をそのままにして止める。log に理由を書き、通知を
  出して exit 1 で終わる(#798)。古いときは、通知にも要る版を書く。doctor は、古い yq では記録を「未確認」と出す。
- 前回の完全な自動の backup から 7 日を過ぎていなければ、何もしない。過ぎていても、今日すでに試していれば翌日まで待つ
  (失敗の通知が 1 日に何度も出ないため)。前回の日時が未来のとき(時計を戻したとき)は、取る。
- 取る前に、試したこと(結果は `started`)と、これから書く archive の名前(`pending_archive`)を記録に書く。書けなければ
  backup をせずに止める(1 日 1 回の制限を守れないため)。途中で止められた run や、結果を書けなかった run は `started` の
  まま残り、翌日まで取り直さない。結果の書き込みに失敗したときも、通知して exit 1 で終わる。次の run は、`pending_archive`
  の名前の file が置き場にあれば数に足す(名前を指定した有無の確認で、一覧はしない)。
- 記録の値は、JSON の型と wrapper が書く形(数は 15 桁までの先頭 0 の無い整数、日時と日付は決まった形、結果は決まった語)
  と、値どうしの一致(日時の文字列が隣の epoch の UTC の日時と同じ、結果ごとに wrapper が書く組み合わせ。例えば
  `complete` は exit 0 で archive を持ち、`pending_archive` は空で、完全な backup の日時が試行の日時と同じ)を、全 field で
  確かめる。制御文字(改行と NUL を含む)のある文字列も受け付けない(NUL は `$(...)` が黙って落とすので、yq の中で数える)。置き場の file は 1 行だけを受け付け(NUL や、path の後の空行があれば止める)、marker の archive の名前に制御文字があれば不明として数えない。symlink の記録も読めない記録として扱う。doctor も同じ規則で
  確かめる。合わない記録は上書きせず、`<記録>.unreadable-<epoch>` に退避して新しい記録で
  数え直す。新しい記録の `count_since` が数え始めの日時で、doctor は「いつからの数か」を添えて出す。
- 取るときは、chezmoi の source の repo(`chezmoi source-path`)の手元の `main` の commit から、`scripts/` と `.chezmoidata/` を
  `git archive` で一時 directory に取り出し、そこの `private-backup.sh backup --out <置き場>/<名前> --yes` を走らせる。checkout が
  別の branch にあっても、commit していない変更があっても、それは走らない。取り出した tree に symlink があれば、走らせずに
  止める(link の先は main の外でありうるため)。手元の `main` が古ければ、その commit の対象の一覧で取る(pull すれば
  追いつく)。recipient は手動と同じ `~/.config/dotfiles/private-backup.recipient`。
- archive の名前は毎回違う(`private-backup-auto-<UTC の日時>-<乱数 8 桁>.age`)。手で取る backup と `--out` が重ならないので、
  lock は要らない。古い archive は消さない(1 回は 300 KB ほど)。
- 完全と数えるのは、exit 0 で、archive が `--out` にあり、共通の marker(`~/.local/state/dotfiles/private-backup.json`)の
  `archive` がその名前で、`capture_incomplete` が JSON の真偽値の false の run だけ。marker は手で取る backup と共有なので、名前が違えば
  その run の結果としては読まない(不明)。不完全・不明・失敗の run は数えず、macOS の通知を出し、翌日に取り直す。
  `private-backup.sh` の前で止まったとき(置き場の file の形、置き場の directory、main の有無など)も同じ。
- 置き場の中は一覧しない。launchd から起動した job は、iCloud Drive のもとからある folder の一覧を読めない(2026-12-01 に
  測った。macOS が画面を出さずに拒否する)。書く・rename で移す・名前を指定して有無を確かめるのは通る。archive の数は
  wrapper が記録で数える。
- 自動の backup は復号を確かめない。verify は人が手で行う(間隔は決めていない)。

### 始める・止める

1. personal の profile で apply し、2 つの file を置く。
2. 置き場の directory を作り、その絶対 path を 1 行で置き場の file に書く。

   ```sh
   mkdir -p '<同期 folder>/<dir>'
   printf '%s\n' '<同期 folder>/<dir>' > ~/.config/dotfiles/private-backup-auto.local
   ```

3. launchd は次の login から plist を読む。今すぐ読ませるなら、人が
   `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.dotfiles.private-backup.plist` を実行する(読むとすぐ 1 回起動する)。

- 今すぐ 1 回起動する: `launchctl kickstart gui/$(id -u)/local.dotfiles.private-backup`(7 日と 1 日 1 回の判定はそのまま)。
- plist を変えて apply したら、launchd に読み直させる。読むとすぐ 1 回起動する。飛ばすと、次の login まで前の時刻で動く
  (doctor が action で知らせる。#765)。

  ```sh
  launchctl bootout gui/$(id -u)/local.dotfiles.private-backup
  launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.dotfiles.private-backup.plist
  ```

- 止める: 置き場の file を消す。
- 完全に外す: `launchctl bootout gui/$(id -u)/local.dotfiles.private-backup` の後、profile から module を外し、plist を消す。
- 新しい machine に restore した後は、置き場の file を書き直す(backup の対象に入れていない)。

### doctor

- doctor の「private-backup auto」節: 2 つの file、置き場の file の有無と形、wrapper の記録(前回の run の結果、前回の完全な
  自動の backup からの日数、job が数えた archive の数)、`launchctl print` での job の状態。置き場の path は出さず、置き場にも
  触れない(agent の shell から iCloud Drive の path を確かめると、許可の画面が出うるため。#662)。置き場の file がある間、
  前回の完全な backup が 14 日より古ければ warn。完全な backup がまだ無いときも warn。前回の run が失敗・不完全・不明・
  途中(`started`)なら warn。置き場の file が 14 日より古いのに記録が無ければ、job が動いていないか、記録を書く前に
  止まっているので warn(#765)。記録の値は「動き」に書いた規則で確かめ、合わない記録は 1 行の warn にして、その値を
  結果としては出さない。
- job の状態の読み方は、ほかの launchd の job と同じ([scripts/README.md](../scripts/README.md) の `doctor.sh`)。run の合間の
  not running は正常。最後の run が失敗か signal で終わっていれば warn。ただし、wrapper は失敗を記録すると終了コード 1 を
  返すので、1 で終わっていて記録にも失敗(失敗・不完全・不明)があるときは、記録の warn にまとめて、job の行は item にする。
- 手で取る backup の節は、最後の backup の日時に経過日数を添える。古さは warn にしない(自動の job を使わない Mac では、
  いつも出る warn になるため)。

## 安全境界(スクリプトが守る規約)

- verify / restore は **手動起動のみ**。backup は手動と、自動の job(上の「自動の backup」)から起動する。どれも
  `chezmoi apply` には結合しない(apply は自動の job の file を置くだけで、backup を走らせない)。
- **runtime gate**: 実 profile を chezmoi config から fail-closed に取得し、
  `allowSecretsAccess != true`(work / client / sandbox / agent など)では実行を拒否する。
- restore は home-relative entry のみ許可・**0700 temp** に展開して検証後 copy・
  symlink / hardlink を許す flag は無く・`..` / 絶対パスを拒否し HOME 外を壊さない。保証するのは、検証と copy に
  使う展開後の tree が**通常の file と dir だけで、どの file も link 数が 1** であること。そのために member の種別を
  2 回確かめる(#335):
  - 展開前: `tar -tvf` の一覧の先頭の文字が通常の file か dir でなければ拒否する。ただしこれは一覧の表示で、
    bsdtar は header の mode から表示するので、通常の file の mode を持たせた hardlink の header は `-` と出て
    ここを通る(GNU tar は種別の flag で表示するので `h` と出て止まる)。
  - 展開後: 0700 temp に tar が実際に作ったものを、中身を読んだり copy したりする前に確かめる。通常の file
    と dir 以外(symlink・fifo など)と、link 数が 2 以上の file(archive 内の別の member や temp の外への
    hardlink)が残っていれば拒否する。backup は各 file を `cp -p` で複製してから archive にするので、正常な
    archive にどちらも入らない。find が辿れない dir が残った場合も拒否する。
  - 展開の途中で一度作られ、後の member で置き換えられて残らない link は拒否しない(例: 偽装した hardlink の後に
    同じ名前の通常の file が来ると、最後の tree では link 数が 1 に戻る)。その tree は通常の file だけの archive と
    同じもので、link を通して temp の外を指すことはない。
  - 展開の途中で temp の外へ書かれないこと(絶対 path や `..` を含む link 先)は、展開前の名前の検査と、
    bsdtar / GNU tar の既定の安全な展開に依る。
- 復号物・一時展開は確実に削除(trap)し平文を残さない。verify / restore の temp は、archive が権限の無い dir(mode 000)を
  残しても、symlink を辿らずに dir を開けてから消す。macOS では、`cp -p` と tar が file の flag と ACL もコピーするので、
  変更不可(uchg)・追記だけ(uappnd)の flag と ACL を temp の中だけで外してから消す(#751。復元した file には残る)。hardlink のある file は、すべての link が
  temp の中にあるときだけ外す(temp の外の file の属性を変えないため)。
  それでも消せなければ temp の path を出して知らせる(#335)。
  後始末は正常終了だけでなく Ctrl-C(SIGINT)/ SIGTERM でも走り、走り終えてから同じ signal で終わる(doctor の形に、
  次の無視を足したもの)。後始末の間は INT / TERM を無視し(実行する rm にも継承される)、2 回目の Ctrl-C や押しっぱなし
  でも削除を中断せず、平文を残さず、元の signal で終わる。削除が失敗したときは temp の path を warn して残りの削除を
  続ける。正常終了の後始末の間に届いた signal は捨て、その run は本来の終了状態で終わる(#358)。
- doctor は report-only。public baseline の解決と、marker 由来の要約(バックアップ有無 / 最終日時 /
  archive の名前 / file 数 / 捕捉の完全性 = `capture_incomplete`。扱いは上記 #242 の項)のみ表示し、
  local 補足は **存在のみ**(中身・件数を出さない。`docs/local-overrides.md` の規約に従う)。archive は最後の path の
  要素だけを出し、`-` で始まる名前(`--out ./-name` が記録する形)もそのまま出す。名前が残らない値(`/` で終わる)は
  unknown にする(#444。以前は basename が option と読んで失敗し、doctor がそこで止まっていた)。
  自動の backup の節(「private-backup auto」)は上の「自動の backup」。
- marker・manifest に絶対 home path / host 名 / private list path を入れない。
- 復元チェーンの循環を避ける: 復元に必要な op 設定 / 1Password sign-in 材料を
  アーカイブにだけ置かない。新マシンで最初に手動で用意するものを docs に固定する。
- **前提: restore するのは自分の管理下で作り、保管した archive だけ**。age は機密性を与えるが送り手を認証しない
  (recipient は公開鍵なので、recipient を知っていれば、この identity で復号できる archive を誰でも作れる)。
  スクリプトが確かめるのは中身の path の安全性と manifest との整合で、archive を誰が作ったかは確かめない。
  出所が確かでない archive(人から受け取ったもの、他者が書ける場所に置いてあったもの)は restore しない。
  署名は入れない(鍵の管理が増え、復元の手順の循環も重くなるため。#317)。
