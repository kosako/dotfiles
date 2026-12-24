# Stream Deck の配置(#661)

Stream Deck(15 キー、5 列 × 3 段)のキーの配置と、その入れ方・戻し方を書く。herdr の layout を操作するアクションは
plugin の kosako/herdr-streamdeck が持ち、アプリのランチャー・キーの配置・プロファイルは dotfiles が持つ(利用者の判断、
2026-11-28)。

## dotfiles が持つもの・持たないもの

| 対象 | 持ち主 | 入れ方 |
| --- | --- | --- |
| キーの配置(この文書) | dotfiles | Stream Deck の app で手で入れる(下の「入れ方」) |
| プロファイルの写し(`~/Library/Application Support/com.elgato.StreamDeck/ProfilesV3`) | dotfiles の暗号化バックアップ([private-backup](private-backup.md)) | 一時 directory に restore して `ProfilesV3` だけを写す(下の「戻し方」) |
| herdr のアクション(10 個) | kosako/herdr-streamdeck の plugin | plugin を入れる(下の「plugin」) |
| plugin の設定(`herdrPath`・`socketPath`) | Stream Deck の app(app の中に保存され、file として管理できない) | アクションの設定画面で手で入れる(下の「plugin」) |

プロファイルの file は public な repo に置かない。app の path のほかに、機器の識別子(serial に見える値)が入っているため。
暗号化バックアップが持つ。

## 配置

herdr を操作するキーは、いつも同じ位置に置く。Smart Profiles の自動の切り替えは使わない(herdr-streamdeck の設計方針)。

ページ 1:

| 段 \ 列 | 1 | 2 | 3 | 4 | 5 |
| --- | --- | --- | --- | --- | --- |
| 1 | Apps(フォルダ) | Split Right | Zoom Toggle | Previous Tab | Next Tab |
| 2 | Close Pane | Split Down | New Tab | Previous Pane | Next Pane |
| 3 | Close Tab | 名前: workspace | 名前: tab | 名前: pane | Next Page |

- Close Pane と Close Tab は 1 秒押し続けたときだけ閉じる(plugin の動き)。隣にほかのキーがあっても、軽く触れただけでは
  閉じない。
- 名前を変える 3 つのキーは、下の「名前を変えるキー」の Multi Action。
- Apps のフォルダ(アプリを開く 12 個のキー)は、今の中身のまま変えない。

ページ 2 は今のまま変えない(Escape の Hotkey と、まだ中身の無い Hotkey、Previous Page)。

## 名前を変えるキー

herdr の名前を変える入力欄は、prefix(既定は `ctrl+b`)の後にキーを押すと開く。入力欄に名前を打って Enter で確定し、
Esc で取り消す。

| キー | herdr のアクション | 送るキー操作 |
| --- | --- | --- |
| 名前: workspace | `rename_workspace` | `ctrl+b` の後に `shift+w` |
| 名前: tab | `rename_tab` | `ctrl+b` の後に `shift+t` |
| 名前: pane | `rename_pane` | `ctrl+b` の後に `shift+p` |

Stream Deck の標準の Multi Action で、2 つの Hotkey を順に並べる(利用者の判断、#661)。herdr の設定は変えない。

1. Stream Deck の app で、ページ 1 の 3 段目・2 列目に Multi Action を置く。
2. Multi Action の中に Hotkey を 2 つ足す。1 つ目は Control と B、2 つ目は Shift と W。
3. タイトルを「名前: WS」のように付ける。
4. 3 列目(Shift と T)と 4 列目(Shift と P)も同じように作る。

- 押すときは、herdr を動かしている端末が前面にある必要がある。Hotkey は前面の app にキー操作を送るため。
- 前面が別の app だと、その app に `ctrl+b` と `shift+w`(`t`・`p`)が届く。Hotkey には送り先の app を選ぶ口が無いので、
  「herdr が前面のときだけ送る」という条件は付けられない。今は押すときに気を付ける(利用者の判断、2026-11-30)。
  困るようになったときの案は 2 つ。
  - Multi Action の先頭に Open Application(herdr を動かしている端末)を足し、端末を前に出してから送る。端末に herdr
    以外の window もあると、前に出た window に届く。
  - plugin に名前を変えるアクションを足す。plugin は herdr の socket で操作するので、前面の app に関わらない。名前の文字は
    Stream Deck から渡せないので、herdr の入力欄を外から開く口が herdr に要る(確かめていない)。herdr-streamdeck の作業。
- herdr の prefix を `~/.config/herdr/config.toml`(dotfiles の [herdr-config](herdr-config.md))で変えたら、3 つの
  Multi Action の 1 つ目の Hotkey も合わせる。
- herdr の既定のキーは herdr の docs の「Keyboard」と config の reference が正本(herdr 0.9.5 で確かめた)。

## 入れ方

`SD` は `~/Library/Application Support/com.elgato.StreamDeck` を指す(下の command は zsh か bash で、この変数を先に置く)。

```sh
SD="$HOME/Library/Application Support/com.elgato.StreamDeck"
```

1. Stream Deck の app を終了する。
2. 変える前のプロファイルを、日付つきの directory に写す。写せたことを `diff -r` で確かめる(何も出なければ同じ)。

   ```sh
   before="$SD/ProfilesV3.before-$(date +%Y%m%d-%H%M%S)"
   cp -Rp "$SD/ProfilesV3" "$before" && diff -r "$SD/ProfilesV3" "$before" && echo copied
   ```

3. app を起動し、上の「配置」と「名前を変えるキー」のとおりにキーを置く。
4. 入れた後に、暗号化バックアップを取り直す([private-backup](private-backup.md) の backup の手順)。

app 自身も `$SD/BackupV3/` に `.streamDeckProfilesBackup`(zip)を作っている(2026-11 に 7 つあった)。ただ、どの変更で作る
かは確かめていないので、変える前の状態は上の 2. の写しで持つ。

## 戻し方

どの場合も、app を終了してから行う。戻す元を確かめ、`ProfilesV3.incoming` に写して確かめた後で、今の `ProfilesV3` と
入れ替える。途中で止まっても、入れ替えの直前までは今の `ProfilesV3` が残る(`cp` で上書きしないのは、後から増えた file が
残るため)。止まったときは `ProfilesV3.incoming` を消してからやり直す。`SD` は上の「入れ方」と同じ。

- 変える前の写しに戻す(上の 2. の写し。新しい shell では `$before` が無いので、写しの directory の名前を書く):

  ```sh
  src="$SD/ProfilesV3.before-<日時>"
  [ -d "$src" ] \
    && cp -Rp "$src" "$SD/ProfilesV3.incoming" \
    && diff -r "$src" "$SD/ProfilesV3.incoming" \
    && { [ ! -e "$SD/ProfilesV3" ] || mv "$SD/ProfilesV3" "$SD/ProfilesV3.replaced-$(date +%Y%m%d-%H%M%S)"; } \
    && mv "$SD/ProfilesV3.incoming" "$SD/ProfilesV3" \
    && echo restored
  ```

- 暗号化バックアップから戻す(新しい Mac、写しが無いとき): `private-backup.sh restore --apply` は archive の中の file を
  全部戻すので、`$HOME` には戻さない。0700 の一時 directory に戻し、`ProfilesV3` だけを写す。一時 directory には、ほかの
  file(`~/.codex/config.toml` などの中身)も入るので、成否に関わらず最後の行で消す。`<archive>` と `<cmd>` は
  [private-backup](private-backup.md) の restore の手順のとおり。

  ```sh
  tmp="$(mktemp -d)" \
    && ./scripts/private-backup.sh restore --in <archive> --identity-command '<cmd>' --apply --target-home "$tmp" \
    && src="$tmp/Library/Application Support/com.elgato.StreamDeck/ProfilesV3" \
    && [ -d "$src" ] \
    && cp -Rp "$src" "$SD/ProfilesV3.incoming" \
    && diff -r "$src" "$SD/ProfilesV3.incoming" \
    && { [ ! -e "$SD/ProfilesV3" ] || mv "$SD/ProfilesV3" "$SD/ProfilesV3.replaced-$(date +%Y%m%d-%H%M%S)"; } \
    && mv "$SD/ProfilesV3.incoming" "$SD/ProfilesV3" \
    && echo restored
  [ -n "${tmp:-}" ] && rm -rf "$tmp"
  ```

- `restored` が出たら app を起動し、ページ 1 の配置を見る。退避した `ProfilesV3.replaced-*` は、確かめてから消す。
- 2 つの手順は、偽の directory で zsh と bash の両方で確かめた(戻す元が無い・restore が失敗するときは、今の
  `ProfilesV3` が残り、一時 directory は消える)。
- 機器の識別子がプロファイルに入っているので、別の Stream Deck では app が別のプロファイルとして扱うことがある。

## plugin

- kosako/herdr-streamdeck の配布用の package(v0.1.0、GitHub Releases)を入れてある(2026-11-30)。入れ方・版の上げ方は
  herdr-streamdeck の README の「入れ方」が正本(取った package を `shasum -a 256 -c` で確かめてから開く)。開発の link から
  入れ替えるときは、link を外した後に Stream Deck の app を起動し直してから package を開く。起動し直さないと、app は
  「もう入っている」と見なして入れない(#661 のコメント)。入れ替えの後も、設定とプロファイルに置いたキーは残った。
- 設定は、herdr のどのアクションの設定画面からでも入れられ、すべてのアクションで共有。

  | 欄 | 入れる値 | 調べ方 |
  | --- | --- | --- |
  | `herdrPath` | herdr の CLI の絶対 path | `command -v herdr` の出力(この Mac では Homebrew の `bin` の下) |
  | `socketPath` | 普段の herdr の session の socket の絶対 path | herdr のペインの中で `printf '%s\n' "$HERDR_SOCKET_PATH"` を実行した出力(この Mac では home の下の `.config/herdr/herdr.sock`) |

  どちらも、出力の絶対 path をそのまま入れる。設定欄が `~` を展開するかは確かめていないので、`~` で始まる形は使わない。

- 確かめ方: herdr のペインの中で、`herdr tab list` と `herdr pane list` の数と `focused`、`herdr pane layout --pane <id>` の
  `zoomed` を見ながら押す。New Tab で作ったタブの中で試し、最後に Close Tab で閉じると、今のタブは変わらない。Next Tab・
  Previous Tab で移った後は、作ったタブに戻り、`herdr tab list` でそのタブが `focused` なのを確かめてから Close Tab を押す
  (Close Tab はフォーカスのあるタブを閉じるので、元からあるタブを閉じうる)。
  2026-11-30 に、普段の session で 10 のアクションをこの表のとおり確かめた。

  | アクション | 見ること |
  | --- | --- |
  | Split Right・Split Down | フォーカスのあるタブで、ペインが 1 つ増える |
  | Close Pane(長押し) | フォーカスのあるペインが閉じ、数が戻る |
  | New Tab | タブが 1 つ増え、新しいタブに移る |
  | Close Tab(長押し) | フォーカスのあるタブが閉じ、中のペインも消える |
  | Next Tab・Previous Tab | workspace のタブの並びで次・前に移る(末尾の次は先頭、先頭の前は末尾。どちらも確かめた) |
  | Next Pane・Previous Pane | タブのペインの並びで次・前に移る(ペインが 3 つ以上あると向きを見分けられる。確かめたのは真ん中のペインからの移動だけ) |
  | Zoom | `zoomed` が true になり、もう一度押すと false に戻る |

  名前を変える 3 つのキーは Hotkey なので、plugin の設定を通らない。押して herdr の入力欄が開くことを目で見る。

## #653 との関係

#653(Stream Deck のずれを、ソフトからの再認識で自動で戻す module)は機器の接続の回復で、キーの配置とは関わらない。

## 外れた機器を戻す道具(streamdeck-heal、#653)

Stream Deck MK.2(USB の vendor 4057、product 165)は、使っている途中で制御の通信がずれることがある。ずれた機器は、画面の
消灯からの復帰で版の読みに失敗し(アプリのログに `Preheat` と `Read FW version: FAILED`)、アプリから外れる。挿し直すまで
使えない。挿し直す代わりに、ソフトから再認識(USB の enumeration のやり直し)をかけても戻る。2026-11-26 と 11-27 に
試し、2 回とも機器が新しい registry id で認識され、アプリが自分で接続し直した(アプリの再起動は要らない)。

| 対象 | 持ち主 | 入れ方 |
| --- | --- | --- |
| 道具の元のコード `system/streamdeck-heal/reenum.c` | dotfiles(`streamdeck-heal` module、personal だけ) | repo に置くだけ(chezmoi は置かない) |
| 組み立てた道具 `~/.local/libexec/dotfiles/streamdeck-reenum` と、元のコードの sha256 の記録(`streamdeck-reenum.source-sha256`) | 手元(repo に入れない) | 人が `scripts/streamdeck-heal-build.sh` を走らせる |
| launchd の user agent `~/Library/LaunchAgents/local.dotfiles.streamdeck-heal.plist` と wrapper `~/.config/dotfiles/streamdeck-heal` | dotfiles(`streamdeck-heal` module) | `chezmoi apply`(launchctl は呼ばない。launchd は次の login から読む) |
| wrapper の記録 `~/.local/state/dotfiles/streamdeck-heal.{state,log,stopped}` | 手元(wrapper が書く) | なし |

- 組み立て: `./scripts/streamdeck-heal-build.sh`。Command Line Tools の clang を `xcrun` 経由で使い、警告をすべて error に
  する。root は要らず、何も download しない。`--check` は組み立てるだけで、何も置かない。chezmoi apply は組み立てない。
  元のコードを変えたら組み立て直す(doctor が「別の元のコードから組み立てた」と知らせる)。
- 道具の使い方: 引数なしは、機器を探して registry id を出すだけで、機器を開かない。1 台も無ければ exit 3 で終わる。
  `--reenumerate <registry id>` は、その id の機器が bus にただ 1 台あるときだけ、機器を開いて再認識をかける。機器が 1 台も
  無いとき、その id の機器が無いとき、ほかの機器もあるときは、何も開かずに exit 4 で終わる。id は一覧が出す形だけを受ける。
  `0x` と小文字の 16 進で 1〜16 桁、先頭に 0 を付けない形で、それ以外の id と引数は、registry を探す前に usage の誤り
  (exit 64)になる。どちらのモードでも、id を読めない機器が 1 台でもあれば、その id を作らずに exit 2 で終わり、何も
  開かない。出すのは registry id(IORegistry の識別子)と IOKit の戻り値だけで、機器のシリアル番号は出さない(#714)。
- 道具の引数は #714 で変わった。それより前に組み立てた道具は、wrapper が渡す id を usage の誤りとして断る(exit 64)ので、
  組み立て直すまで再認識をかけない。記録は `result rc=64` になり、doctor は元のコードとの違いから組み立て直しを出す。
  この失敗も試みとして回数に入るので、組み立て直すまでに 30 分で 4 回の失敗が来ると止まる。
- 引き金: launchd が wrapper を 30 秒ごと(と読み込んだとき)に起こす。wrapper はアプリのログ
  (`~/Library/Logs/ElgatoStreamDeck/StreamDeck.log`)のうち、前回読んだ位置より後の、書き終わった行だけを読む。新しい
  `Read FW version: FAILED` の行があり、機器が USB にあれば(一覧のモードで確かめる)、一覧で確かめた機器の registry id を
  道具に渡して、再認識を 1 回かける。ほかの `FAILED` の行(`Ignore error: FAILED` など)では、かけない。それらはずれの
  印だが、機器は外れていない。
- 動かし始める手順は、道具の組み立て。道具が無ければ wrapper は何もしない。初めて動いたときは、書き終わった行の終わりの
  位置を控えるだけで、それより前の失敗には手を出さない。読む位置は byte で数える(ログに NUL があっても行の途中に入らない)。
- アプリが再起動してログが入れ替わったら(inode が変わる、短くなる)、新しいログを先頭から読む。入れ替わる前のログ
  (`StreamDeck.<n>.log` に移る)の、前の回に読み残した部分も、保存した inode と位置までの cksum で同じ file と確かめてから
  読む。その間にもう 1 回以上入れ替わっていたら、それより新しい番号のログ(`StreamDeck.<n-1>.log` から `.1.log`)も全部読む
  (外れた直後にアプリを 1 回か 2 回起動し直しても、失敗の行を見落とさない)。読む前と後で番号付きのログの一覧(名前と inode)が
  変わったら、読む途中で入れ替わったので、その回は何もせず、次の回に前に読んだログからやり直す。
- かけすぎの防ぎ: 30 分に 3 回試みた後に 4 回目の失敗が来たら、止めの file(`streamdeck-heal.stopped`)を置き、macOS の
  通知で知らせ、それからは何もしない。記録を見てから、人が止めの file を消すと見張りを再開する(doctor が手順を出す)。
  止めの file がある間に起動した回が読んだ失敗の行は、読み飛ばして読んだ位置を進める。消した時点でまだ読んでいない行は、
  消した後の起動が読むので、その中の失敗の行にはかけうる。かけるのは、その時点で記録の直近 30 分に試み(`reenumerate` の
  行)が 3 回未満のときで、3 回以上ならかけずにまた止まる。数えるのは試みの時刻で、止めてからの時間ではない。外れたままの
  機器は、挿し直して戻す(#715)。
- 止めの file を作れなかったときは、止めたとは記録せず、`stop-failed` を記録して、止められなかったことを通知する。この
  ときは止まっていないので、30 分に 3 回の制限だけが効き、制限の中で次の失敗が来ると、もう一度止めの file を作る。doctor
  は、最後の記録が `stop-failed` で止めの file が無ければ warn を出す(#715)。
- 回数は記録の試みの行で数えるので、試みは道具を走らせる前に記録する。再認識が失敗した試み(`result` の rc が 0 でない)も
  数え、一覧の失敗(`list-failed`)は試みでないので数えない。記録を読めない・書けないとき、読んだ位置を保存できないときは、
  かけない。記録にこの job の形でない行が 1 つでもあるとき(種類ごとに決まった形で照らす。壊れた行が試みを隠しうる)も、
  かけない。記録を使えない間は読んだ位置も進めないので、待っていた失敗の行は、記録を直した後の起動で扱う。そのときも
  回数の制限は効き、直近 30 分の試みが 3 回あれば、かけずに止まる。doctor が退避の手順を出すのは、形の壊れた記録だけ
  で、退避した後は新しい記録で数え直す。書けないだけの記録には、下の doctor の項のとおり、行を残す手順を出す(#715)。
- ログは 1 回だけ読み、読む前と後で inode が同じときだけ使う。読む途中でログが入れ替わったら、その回は
  何もせず、次の起動で新しいログを先頭から読む(同じ失敗の行に 2 回かけないため)。写しは file に書かず、memory にだけ持つ
  (ログの行にはシリアル番号が入っているため)。読んだ位置と一緒に、その位置までのログの cksum を持ち、同じ inode のまま
  短くされて書き直されたログも先頭から読む。読んだ後にも、その位置までの cksum と inode が読む前と同じかを確かめ、違えば
  その回は何もしない(実際のアプリは名前を変えてログを入れ替えるので、その場の書き直しは念のための守り)。
- 一覧に 2 台以上あれば、どれが外れたかを見分けられないので、かけずに記録する。1 台なら、その registry id を道具に渡し、
  道具はその機器がまだただ 1 台のときだけかける。一覧の後で機器が増えた・入れ替わった・抜けたときは、何も開かずに終わり、
  記録は `result rc=4` になる(#714)。一覧が exit 0 でも機器の id を出さなければ、渡す id が無いので、かけずに
  `list-failed rc=0` を記録する。id を読めない機器があるときの一覧は exit 2 で、`list-failed rc=2` を記録してかけない。
- 記録(`streamdeck-heal.log`)は 1 行ずつで、epoch、時刻、種類(`reenumerate` の試みと渡した id、`result` の結果と後の id、
  `no-device`、`list-failed`、`several-devices`、`stopped`、`stop-failed` など)を書く。アプリのログの行は写さない(機器の
  シリアル番号が入っているため)。再認識後の一覧が 0 と 3 以外で失敗したときは、途中まで出た id を使わず、`result` の
  後の id を `-` にして、続けて `list-failed` にその終了の値を書く。`result` の rc は再認識の値のまま残る。
- doctor の「Stream Deck heal」の節が、道具の有無と元のコードとの一致、plist と wrapper、job の読み込み
  (`launchctl print`)、止めの file、最後の記録、記録に書けるかを見る(道具は走らせず、job も起こさない。書けるかは
  `test -w` で見るだけで、何も書かない)。組み立てていなければ、組み立ての手順を item で出す。形の正しい記録をこの user が
  書けないときは、wrapper は何もしないので action を出す。手順は記録の行を残すので、試みの数は回数の制限に入ったままになる。
  この user の file なら書き込みの権限を戻す `chmod u+w` を出す。ほかの user の file なら、同じ directory に `mktemp` で
  新しい file を作ってコピーし、コピーが成功したときだけ `mv -f` で置き換える手順を出す。決まった名前の一時 file は使わない
  ので、そこに link があっても、その先を書き換えない。失敗したときは作った file を消す(#715)。
  module の無い profile に plist が残っていれば、`launchctl bootout` と `rm -i` の action を出す(#720)。apply は消さず、
  file を消すだけでは読み込み済みの job がその login の間は残るため。
- preflight は、apply の前に plist と wrapper のどちらかがあれば、apply が置き換えることを warn する。中身は読まない(#720)。
- 入れ方(個人の Mac): `chezmoi apply` で plist と wrapper を置き、`./scripts/streamdeck-heal-build.sh` で道具を組み立てる。
  launchd は次の login から読む。すぐ動かすなら `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.dotfiles.streamdeck-heal.plist`。
  止めるなら `launchctl bootout gui/$(id -u)/local.dotfiles.streamdeck-heal`(この login の間だけ。道具を消せば次の login の後も
  何もしない)。plist を変えて apply したら、この bootout と bootstrap を続けて行い、読み直させる(飛ばすと次の login まで前の
  間隔で動く。doctor が action で知らせる。#765)。
