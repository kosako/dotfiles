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
| plugin の設定(`herdrPath`・`socketPath`) | Stream Deck の app(app の中に保存され、file として管理できない) | アクションの設定画面で手で入れる |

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

- 今は、kosako/herdr-streamdeck の開発中の checkout を `streamdeck link` で入れている。配布用の package
  (`.streamDeckPlugin`)は herdr-streamdeck の段階 4 で作る。package ができるまで、plugin の入れ方と設定はこの文書で
  決めない(利用者の判断、#661)。
- package ができたら: package を入れ、アクションの設定画面で `socketPath` を普段の herdr の session の socket
  (herdr のペインの中の `HERDR_SOCKET_PATH` の値。今は `~/.config/herdr/herdr.sock` を絶対 path で)に、`herdrPath` を
  herdr の CLI の絶対 path に向ける。今の `socketPath` は開発の確認に使った使い捨ての session を指している。

## #653 との関係

#653(Stream Deck のずれを、ソフトからの再認識で自動で戻す module)は機器の接続の回復で、キーの配置とは関わらない。
