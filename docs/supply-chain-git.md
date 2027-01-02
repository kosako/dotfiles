# Supply Chain: Git

`supply-chain-git` module の方針。Git 経由の credential 漏洩を防ぐ。

## 二段構え

1. 予防: `transfer.credentialsInUrl = die`(`dot_gitconfig`)
   - password 部を含む URL での fetch / push / clone を Git 自体が拒否する。`git remote set-url` や
     `git remote get-url` のように、設定済みの remote を読む command も拒否する。
2. 検出: `doctor.sh` の remote URL scan(report-only)
   - すでに設定済みの remote URL に credential らしき userinfo(`scheme://user:password@host`)が残っていないかを検査する。
   - `transfer.credentialsInUrl` が効くのは、その remote を使う command を走らせたときだけなので、設定済み remote の
     棚卸しは doctor が担当する。

## doctor の remote URL scan

- 検査対象: dotfiles repo 自身と、known project roots(`~/src/{personal,work,client,sandbox,agent}`)配下の Git repository。
- 検出時は repo path と remote 名だけを表示する。URL や credential の値は表示しない。
- report-only。remote の変更・削除はしない。warning だけでは exit code を変えない。
- username のみの userinfo(`https://user@host`)は警告しない。Git の `credentialsInUrl` と同様に、password 部があるものだけを対象にする。
- 検出ロジックは `scripts/lib-policy.sh` の `git_remotes_with_credentials` に置き、`scripts/test-gitconfig.sh` の fixture で検証する。読むのは repo の `.git/config` と、そこから include される file(`include.path` / `includeIf`。`git config --local --includes`。#401)。global と system の設定、`GIT_DIR` などの環境変数は使わず、repo の `.git` を git に名指しする。壊れた `.git` を持つ repo で、外側の repo の remote を答えてしまわないため(#787)。名指しすると、別の user が持つ repo も git は拒まずに読む。この問い合わせで git が program を起動することはない。
- root を開けない(root 自身や親 dir の permission denied、symlink loop など。`-d` ではなく errno で見て、存在しないと確かめられた root だけ skip する)、repo の探索(find。root 自身が symlink なら link 先を辿る。配下の symlink は辿らない)や remote 設定の読み取り(`git config`)に失敗した root / repo は未検査として扱う: それぞれを名指しで `remote URL scan INCOMPLETE` と warn し、clean の ok(`no credential-like userinfo in remote URLs`)は出さない。読めた repo の検出結果はそのまま報告し、`scanned repositories` は読めた repo だけを数える。remote の無い repo は失敗ではない。exit code は変えない(#359)。

## 検出された場合の対処

remote URL から credential を取り除き、credential helper(macOS keychain、`gh auth` など)に移す。

`'<…>'` は、引用符を残して中だけを置き換える。remote の名前に記号があると、shell が別の名前に読み替えるため。値に `'` が
あれば、そこは `'\''` と書く(`O'Brien` なら `'O'\''Brien'`)。

1. どの file のどの key に URL があるかを見る。値は出ない。`remote.<remote>.url` と `remote.<remote>.pushurl` を探す。

   ```sh
   git -C '<repo>' config --local --includes --show-origin --name-only --get-regexp '^remote\..*\.(url|pushurl)$'
   ```

2. `url` を、credential を含まない URL に置き換える。managed な設定の `die` は、credential の入った remote を直す
   command も断るので、この command だけ `allow` にする(#792)。

   ```sh
   git -c transfer.credentialsInUrl=allow -C '<repo>' remote set-url '<remote>' '<credential を含まない URL>'
   ```

3. 1 に `pushurl` があれば、それも置き換える。`url` だけを直しても、`pushurl` の credential は残る。

   ```sh
   git -c transfer.credentialsInUrl=allow -C '<repo>' remote set-url --push '<remote>' '<credential を含まない URL>'
   ```

4. `doctor.sh` をもう一度走らせ、その remote の警告が消えたことを見る。

1 に `.git/config` 以外の file が出たときと、同じ key が 2 回以上出たときは、`set-url` では直しきれない。1 に出た file を
手で直す。
この操作は手動で行う。script からは実行しない。手順の command は `scripts/test-gitconfig.sh` が managed な設定の下で
走らせて見る。

## 対象外

- Git remote の自動変更・修復。
- credential の削除や書き換え。
- 会社・クライアント固有 host の列挙や allow / deny list。
- secret store へのアクセス。
