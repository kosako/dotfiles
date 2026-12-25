# Supply Chain: npm

`supply-chain-npm` module の方針。npm 経由の supply-chain 攻撃(install script、typosquatting、公開直後の悪性 version)への防御を `npmHardeningMode` capability で段階制御する。

## Mode

```text
off     何も管理しない。doctor も npm hardening を検査しない前提の profile 向け。
report  ~/.npmrc は管理しない。doctor が現在の npm config を表示するだけ。
enforce chezmoi が ~/.npmrc を管理し、hardening 設定を出力する。
```

- `report` / `off` では `~/.npmrc` は chezmoi の管理対象外になる(既存 `.npmrc` を上書きしない)。この gate は `supply-chain-npm` module の `paths:` / `requires:` 宣言(`.chezmoidata/modules.yaml`)から `.chezmoiignore` に生成される。
- `enforce` は現在 `personal` profile のみ。work 系は `report` で、会社側の npm 設定を壊さない。

## enforce 時の `~/.npmrc`

`dot_npmrc.tmpl` が出力する設定とその意図:

```text
ignore-scripts=true  install 時の lifecycle script(postinstall 等)を実行しない
save-exact=true      依存を range ではなく exact version で保存する
fund=false           funding 表示を抑制する(ノイズ削減)
audit=true           install 時の audit を有効に保つ
min-release-age=7    公開から 7 日未満の version を install しない(日数単位)
```

token、registry URL、auth 設定は一切含めない。それらは project 側または環境側の責務で、この repo では扱わない。

## token / auth が必要なとき

npm publish や private registry の認証で token が要る場合も、**グローバル `~/.npmrc` に平文 token を置かない**(hardening 適用でこのファイルは token-free に保つ)。token は [secrets](secrets.md) の供給規約に従い、1Password に保管して実行時に環境変数で注入する。値はディスク・repo に落とさず、永続化するのは `op://` 参照だけにする。

npm は `.npmrc` 内で環境変数を参照できる。token 参照を持つ `.npmrc` は **project local に置き、commit しない**(`.gitignore` 対象)。

```text
# project local .npmrc(非 commit)— 値ではなく env 参照を持つ
//registry.npmjs.org/:_authToken=${NPM_TOKEN}
```

```bash
# token は 1Password から実行時に注入(値はディスクに落とさない)
# op:// は placeholder。実際の vault / item 名は repo に書かない。
# 取得と publish を分け、取得に失敗したら publish しない。`NPM_TOKEN="$(op read ...)" npm publish` の 1 行では、
# 取得の失敗(未ログイン・参照先なし)でも空の token で publish が走る。subshell で囲み、親の shell に token を残さない。
(
  NPM_TOKEN="$(op read 'op://<vault>/<item>/credential')" || exit 1
  export NPM_TOKEN
  npm publish
)
```

失効・未使用の token をグローバル `~/.npmrc` に放置しない。必要になったら `npm login` で再発行し、上記の供給方式に乗せる。

## `ignore-scripts=true` の逃げ道

build script が必要な package(esbuild、sharp など)は、global の `ignore-scripts=true` を維持したまま、
出所と script の内容を確認した **その package だけ**に、その 1 回の command だけ script を許可して
rebuild する(#244)。

```sh
npm install                                                          # lifecycle script は動かない(hardening のまま)
npm rebuild <package> --ignore-scripts=false --rebuild-bundle=false --foreground-scripts
#            ^ 指定 package の script だけを、この 1 回だけ実行(同梱依存には広げない)
```

- `--ignore-scripts=false` がこの command 限りで禁止を解除する。`~/.npmrc` の `ignore-scripts=true` は
  変わらないので、次の `npm install` から通常の hardening に戻る。
- `--rebuild-bundle=false` が対象を**名前を指定した package だけ**に絞る。npm 11 の既定
  `rebuild-bundle=true` では、その package の同梱依存(`bundleDependencies`)も rebuild 対象に加わり、
  確認していない依存の lifecycle script まで走る。
- `--foreground-scripts` は script の入出力を前面に出す**表示**設定で、禁止の解除ではない。
  `--foreground-scripts` だけでは install script は走らずに exit 0 で終わる(npm 11.13 で確認。
  `--ignore-scripts=false` を添えると走る)。

上が **package 単位の復旧手順**で、通常はこれで足りる。project の依存 tree **全体**の script を信頼できると
判断した project に限り、例外として project local で解除してよい(依存全体に効くので、判断の理由を
project 側に書き残す。global の `~/.npmrc` は変えない):

```sh
npm install --ignore-scripts=false          # その project の依存全体の script を、この 1 回だけ許可
```

project の `.npmrc` に `ignore-scripts=false` を置くと以後のその project の install 全部に効く(同じく理由を残す)。

### Claude Code(native installer で入れる。npm-global にしない)

Claude Code は **native installer(`curl -fsSL https://claude.ai/install.sh | bash`)で入れる**。`~/.local/bin/claude` にスタンドアロン配置され、npm を一切経由せずバックグラウンドで自己更新するので、`ignore-scripts=true` などの npm hardening と**独立して両立**する(catalog からも外してある = `packages.yaml` / `docs/runtime.md`。PATH 前置は非対話 shell 向けが `dot_zshenv`、対話 shell では `dot_zshrc` が `mise activate` の後で再前置する = [shell](shell.md))。

**なぜ npm-global にしないか**: claude-code 2.x は ~226MB のネイティブバイナリを optional dependency(`@anthropic-ai/claude-code-<platform>`)として配り、`postinstall`(`install.cjs`)で package の bin にハードリンク配置する。`ignore-scripts=true` だと postinstall が走らずバイナリが配置されない(optional dep 自体は取得されている)。さらに **Claude Code の組み込みオートアップデータは内部で `npm install -g` を実行して同じ hardening を継承する**ため自己更新に失敗し、`claude` が `native binary not installed` で落ちる/バイナリがエラースタブに置換され得る([anthropics/claude-code#62684](https://github.com/anthropics/claude-code/issues/62684))。npm-global のままこれを直す公式手段は無く、native installer がこの層の公式解。

**復旧専用ヘルパ**: 万一 npm-global で入っていてバイナリ未配置になったときのために、`dot_zshrc` に `claude-update` 関数がある。グローバルの `ignore-scripts=true` は緩めず、監査済みの installer 1 本だけを path 指定で明示実行して un-stub する(通常運用は native installer):

```sh
# 復旧用。通常運用は native installer。
npm i -g @anthropic-ai/claude-code --include=optional
node "$(npm root -g)/@anthropic-ai/claude-code/install.cjs"
```

## `min-release-age` の注意

- 単位は日数。pnpm の `minimumReleaseAge`(分単位)と混同しないこと。
- npm 11.10.0 以降でサポートされる。古い npm では unknown config として扱われるだけで、保護は効かない。
- npm が `min-release-age` をどう持つかは版で違う。今の npm(11.19 で確認)は `min-release-age` を独立した key のまま持ち、待ちの cutoff は内部で計算するだけで `before` には書かない。このため `npm config get min-release-age` は `7`、`npm config get before` は `null` を返す。`before` と `min-release-age` の両方があるときは、同じ source の中では `before` が勝ち、source をまたぐと通常の優先順位(cli > env > project > user > global)で上の source の方が効く。`before=null` のように明示的に `null` にした `before` も同じように効き、待ちを止める。`min-release-age=0` は待ちを止める。`npm config get` はどの source の値かを示さない。古い npm(#91 の時点)は `min-release-age` を `before`(= 現在 − 指定日数の日付)へ変換して元の key を削除していたので、`min-release-age` は `null`、`before` は約 7 日前の日付を返す。
- `min-release-age-exclude`(待ちと `before` から外す package の名前か glob)は managed な `~/.npmrc` では設定しない。
- `doctor.sh` が npm version と各設定値を report-only で表示する。

## doctor の検査

- `npmHardeningMode` と npm version、主要 config 値を表示する。
- `enforce` では、`~/.npmrc` に認証情報の行があれば行数だけを出し、失効させて消す手順を示す。読む時点と、手順の決まりは `scripts/README.md` の「npmrc」に書く(#767)。
- npm は呼ぶたびに `~/.npm/_logs` に log を書くので、doctor の中では log と更新の確認を止める。`logs-max=0` だけだと、npm は log を書かずに既にある log をすべて消す。このため `logs-dir` も `/dev/null` にする(npm 11.20.0 で確認。#767)。環境変数では、同じ名前の大文字の変数が勝つことがあるので、command の option で渡す。
- `enforce` の場合は、期待値(上記)と現在の `npm config get` の値を比較し、不一致を `[warn]` で報告する。
  apply 前は不一致になるのが正常。report-only で exit code は変えない。
- 7 日の待ちは、上の 2 つの形のどちらかなら ok とする(#443)。今の形は `min-release-age` が `7` で `before` が未設定、かつ npm が 11.10 以上のとき(それより古い npm は知らない key をそのまま返すだけで、待ちは効かない)。`npm config get before` は、未設定のときも、npmrc の `before=null` や環境変数 `npm_config_before=null` で明示的に `null` にしたときも `null` を返す。このため doctor は `npm config list --long=false --json=false` も読む(どこかの source に `long=true` があると、npm は `before = null` を含む既定値まで並べ、`json=true` があると source ごとの行ではなく合成した config の JSON を出すので、両方を打ち消す)。これは source が設定した key だけを source ごとに `key = value` の行で出し、上の source に上書きされた値は `;` を付けて comment にする。`;` の無い `before = ` の行がどの source にも無いときだけ、`before` を未設定とみなす。この listing を読めないときは未設定と確かめられないので warn にする。成功しても、いま答えた `min-release-age = 7` の行が無ければ、listing として読めていないとみなす(#767)。判定に要る値(2 つの key、`before` の日時、現在の時刻)のどれかを読めなければ、確かめていないと warn する。どの組み合わせを待ちと認めるかは `lib-policy.sh` の `npm_wait_verdict` にまとめ、`test-doctor-states.sh` の表で固定する。古い形は `before` が現在から約 7 日前(±12h)の cutoff で、`min-release-age` が `null`(古い npm が key を削除した形)か `7` のとき(今の npm では、約 7 日前の `before` より上の source にある別の日数が待ちを決めるため)。それ以外は warn にする。日数が 7 でない、`before` を読めない、待ちを上書きし得る `before` がある(明示的な `null` を含む)、`before` が手書きの遠い未来の日付、などが当たる(`before` の有無だけを見ると、短い日数や遠い未来の日付も通ってしまう)。source の上下は比べないので、下の source の `before`(`null` を含む)が上の source の `min-release-age=7` に負けて待ちが効いている場合も warn になる。
- `min-release-age-exclude` に項目があれば warn にし、項目の数だけを出す(package の名前は出さない)。`npm config get` は項目を `,` でつないで出すので、`undefined` や `null` という名前の項目が、key を知らない npm の出力や未設定と同じに見える。このため doctor は `npm config list --json`(全 source を合わせた config を、型のある値で出す)を読み、node に stdin で渡して数える(config 全体を含むので引数には置かない)。数え方は npm と同じで、各項目を文字列にして `,` で区切り、JavaScript の `trim()` で前後の空白(CR や NBSP も含む)を除き、空と重複を除く。`undefined` や `null` という名前の項目も 1 項目と数える。key が無ければ、その npm は key を知らず何も外さないので、空と扱う。値が list でない、JSON として読めない、どの npm にもある `registry` が無い、npm の error の object だった、などで数えられないときと、`npm config list --json` が失敗したときも warn にする。

## 対象外

- npm package の install / 削除。
- private registry、token、auth config。
- 会社・クライアント固有 registry の扱い(work 側環境の責務)。
