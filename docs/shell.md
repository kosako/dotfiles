# Shell (shell-extra)

`shell-extra` module の方針。zsh の設定(`~/.zshenv` / `~/.zshrc` / `~/.zprofile`)と starship prompt(`~/.config/starship.toml`)を chezmoi 管理に載せる。

## 方針

- 管理するのは**汎用で公開しても安全な部分のみ**。machine 固有・secret・会社/クライアント固有の値は managed file に入れない。
- **explicit-first / フレームワーク無し**(#96)。oh-my-zsh やプラグインマネージャは使わず、必要なツール(starship・fzf・zoxide・補完/入力補助プラグイン・modern CLI)を catalog(`.chezmoidata/packages.yaml`)で宣言 → brew で install → `~/.zshrc` から直接 init / source する。何が読み込まれるかが managed file 上で明示され、監査可能。
- 各 source / init は**存在チェックで guard**(`command -v` / `[ -r ... ]`)。ツールが未 install でも shell は起動する(no-op)。
- managed file の(syntax-highlighting より前の)末尾で local override を source する(local が勝つ)。詳細は [docs/local-overrides.md](local-overrides.md)。

## `~/.zshrc`(対話シェルのスタック、#96)

すべて catalog 宣言 + brew install 済みで、`~/.zshrc` が guard 付きで読み込む:

- **プロンプト**: starship(`~/.config/starship.toml`)。2行・git 状態・実行時間・exit code・関連 project でのみ runtime version を表示(mise 連動)・**git identity context**(personal=緑 / その他=黄+email / repo 内で identity 未解決=赤)で誤コミットを視覚的に防ぐ。identity の分類は runtime に local の `~/.config/git/personal.gitconfig` と照合し、managed file に identity 値を入れない([docs/git-identity.md](git-identity.md))。
- **移動**: zoxide(`z` / `zi`)+ fzf(`Ctrl-R` 履歴 / `Ctrl-T` ファイル / `Alt-C` サブディレクトリ cd)。
- **補完**: zsh-completions を fpath に足し、compinit はキャッシュ(dump が無い/24h 超のときだけ `compinit -u` で確かめ直し、補完 file の数か zsh の版が変わっていれば dump を書き直す。その後 dump の mtime を進めるので、次の 24h は `-C` の高速パス。#329、`scripts/test-zshrc-compinit.sh`)。fzf-tab で TAB 補完を fzf 化。
- **入力補助**: zsh-autosuggestions(履歴ベース)+ zsh-syntax-highlighting。**syntax-highlighting は必ず最後に source**(直前までに定義した全 widget を wrap するため)。
- **履歴**: 大容量・重複除去・セッション共有・タイムスタンプ。`HIST_IGNORE_SPACE` で行頭スペースのコマンドは記録しない(secret の手動オプトアウト。secret は op/direnv 供給でインライン入力しない = [docs/secrets.md](secrets.md))。off-machine 同期はしない。
- **modern CLI**: eza(`ls` の関数と `ll` / `la` / `lt` の alias)/ bat(`cat` の関数、pager 無しで cat 風)。`ls` と `cat` は、入力と出力がどちらも端末のときだけ eza / bat を使い、ほかでは元の command を使う(#745)。スクリプトには影響しない。`command ls` / `command cat` で、いつでも原本に届く。ripgrep / fd は単体で使う検索ツール(fzf の既定 walker は内蔵のもの。詳細は後述の fzf 節)。
- **runtime/env(別レイヤを compose)**: mise activate(対話)+ direnv hook。mise = runtime version、direnv = project env / op secret 注入([docs/runtime.md](runtime.md) / [docs/secrets.md](secrets.md))。新しい version スイッチャ(nvm/pyenv 等)は入れない(mise と競合)。

読み込み順序は widget の wrap 関係に従う: compinit → fzf-tab → fzf / zoxide / starship / direnv / mise → alias → local override → zsh-autosuggestions → zsh-syntax-highlighting(最後)。mise 以降の順序と PATH の前後関係は `scripts/test-zshrc-order.sh` が固定する(#333)。端末でない所と subshell に効かないことは `scripts/test-zshrc-interactive.sh` が固定する(#745)。

## 使い方(対話シェル操作、#96)

新しいシェル(新しいタブ / ウィンドウ)で有効。マシン固有の設定・キーバインドは `~/.zshrc.local` に置く(managed file は触らない)。

### プロンプト(starship)

2 行構成(1 行目=情報、2 行目=入力 `❯`)。表示されるもの:

- ディレクトリ(repo root 基準で短縮)、git ブランチ + 状態(dirty / ahead-behind / stash 等)。
- **git identity context**(誤コミット防止):🟢 `personal` / 🟡 `<email>`(personal 以外の解決済み identity。実 email を表示)/ 🔴 `⚠ no-identity`(repo 内なのに identity 未解決 = name か email が空。commit が拒否されるか、空 email の壊れた identity になる)。判定は runtime に local の `~/.config/git/personal.gitconfig` と照合([git-identity](git-identity.md))。
- runtime version(関係する project でのみ・mise 連動)、コマンド実行時間(2 秒超のみ)、`❯`(直前成功=緑 / 失敗=赤。非ゼロ終了コードは数値も表示)。

### 移動

- `z <キーワード>` … frecency で過去によく行った dir にジャンプ(zoxide)。`z foo bar` で複数キーワード絞り込み。`zi` で fzf 選択。
- `Ctrl-T` … ファイル / dir を fzf 選択してカーソル位置に挿入。`Alt-C` … サブ dir へ fzf で cd。
  - iTerm2 で `Alt-C` が無反応なら Profiles → Keys で Option キーを「Esc+」に設定する。
- **cd で移動するたびに、そのディレクトリの内容を自動一覧**(eza、chpwd フック)。`z` / `Alt-C` / 通常の `cd` など実際にディレクトリを移動する操作で出る(`Ctrl-T` は path をカーソルに挿入するだけで移動しないため出ない)。`add-zsh-hook` 使用なので `~/.zshrc.local` で別の chpwd フックを足しても共存する。`(cd dir && …)` や `$(cd dir && pwd)` のような subshell の中では出さない(#745)。

### 履歴

- `Ctrl-R` … fzf で履歴を曖昧検索。
- autosuggestions(履歴からゴースト表示):`→` / `End` / `Ctrl-E` で全受け入れ、`Alt-F`(または `Ctrl-→`)で 1 単語だけ受け入れ。
- 空白に続く `#` から行末までは、コメントとして読み飛ばす(#745)。手順の `command   # 注記` を、注記ごと貼れる。`#` で始まる語を引数に渡すときは引用符で囲む。
- **行頭にスペース**を付けて実行したコマンドは履歴に残さない(`HIST_IGNORE_SPACE`。秘密の一回限り用。基本は op/direnv 注入で secret をインライン入力しない = [secrets](secrets.md))。履歴はマシン外に同期しない。

### clone(directory convention)

- `gclone <git-url>` … repo を `~/src/<context>/<repo>` に規約どおり clone する
  (context の解決順・local mapping・ghq 不採用の経緯は
  [directory-convention](directory-convention.md) の「clone(gclone)」)。

### agent の起動場所(#491)

- `claude` / `codex` / `opencode` は、agent の起動 root の下でだけ起動する。managed な `~/.zshrc` の関数が 3 つの
  command を包む。これらの CLI は、起動した directory の指示 file(`CLAUDE.md`・`AGENTS.md`)を project の指示として
  読む。web page が `~/Downloads` に保存した file を、user の指示と同じように読ませないための guard。
- 既定の root は `~/src`([directory-convention](directory-convention.md))と `~/dotfiles`(この repo の置き場、README)。
  root そのものと、その下のすべての directory で起動できる。
- 判定は物理 path で行う(今の directory は `pwd -P`、root は zsh の `:A` で symlink を解く)。`~/src` の下に置いた
  symlink が外の directory を指していても、通さない。
- root の外では起動せず、command 名・今の directory・root を stderr の 1 行で示し、exit status 1 で戻る。
- machine ごとの root は、非追跡の `~/.config/dotfiles/agent-launch-roots.local` に 1 行 1 つ書く
  ([local-overrides](local-overrides.md))。file があると既定を置き換える(`~/src` も使うなら、その行も書く)。
  読むのは絶対 path と `~/` で始まる path だけで、`#` の行と空行は飛ばす。それ以外の行(相対 path など)は root に
  ならない。使える root が 1 つも無い file では、どこでも起動しない。途中の directory を検索できず、file の
  有無を確かめられないとき(途中の symlink が directory に届かないときも)も同じ。
- 一度だけ外すときは `command claude` のように素の command を呼ぶ(関数を通らない)。machine 全体で外すなら、
  `~/.zshrc.local` で `unfunction claude codex opencode` するか、関数を定義し直す(local が勝つ)。
- 限界: 誤って起動するのを防ぐ guard で、user 自身に対する強制の境界ではない。効くのは対話の zsh から起動したとき
  だけで、script から起動する `codex exec`(agent-tools の review・監査・worker)と、desktop app や IDE からの起動は
  通らない。root の下でも、他人の repo を clone した directory では、その repo の `AGENTS.md` / `CLAUDE.md` を読む。
  Claude Code は親の directory の `CLAUDE.md` も読むので、root より上(`~/CLAUDE.md` など)に置かれた file も防げない。
- 確かめ方: `scripts/doctor.sh <profile>` の「agent launch guard」の section が、deploy された `~/.zshrc` の guard を
  `zsh -f` で動かし、HOME と(在れば)`~/Downloads`・`~/Desktop` で断ることを確かめる。今の shell に関数が
  あるかは `whence -w claude`(`claude: function` と出る)で見る。`scripts/test-agent-launch-guard.sh` が隔離した zsh で
  振る舞いを固定する。

### Claude の新しい session の基準(#539)

`claude` 関数は起動場所の guard を通った後、基準の `--model` と `--effort` を利用者の引数より前に足す。
基準の正本は `.chezmoidata/profiles.yaml` の `claudeLaunchBaseline`。personal は `opus[1m]` / `xhigh`。
同じ data から settings.json の既定と `~/.config/dotfiles/claude-launch-baseline` を render する。
後者は model、effort の順の 2 行で、各行の末尾に改行を持つ。関数は起動のたびに値だけを読み、shell code として実行しない。
file が無い、読めない、値が空、形式が違うときは flag を足さない。
file は data を持つ profile でだけ置かれるが、関数は profile を見ずに file を読む。
同じ home で data を持たない profile (work など) に切り替えても、前の apply が置いた file は残る。
関数は残った file から flag を足し続けるので、doctor がこの残りを知らせる (#625。下の doctor の説明)。

- `--model` / `--model=…` の明示は model の追加だけを止める。`--effort` / `--effort=…` も独立に扱う。
- `-r` / `--resume` / `--resume=…` / `-c` / `--continue` / `--from-pr` / `--from-pr=…` /
  `--teleport` / `--teleport=…` による再開には両方とも足さない。中断した session の設定で続ける。
- 最初の引数が subcommand のときも足さない。対象は Claude Code の `--help` の Commands (確かめた版は下の「一覧と版」):
  `agents`、`attach`、`auth`、`auto-mode`、`doctor`、`gateway`、`import`、`install`、`logs`、`mcp`、
  `plugin`、`plugins`、`purge`、`respawn`、`rm`、`setup-token`、`stop`、`kill`、`ultrareview`、`update`、`upgrade`。
- `--version` / `-v` / `--help` / `-h` にも足さない。引数の検査は `--` の前まで。
- 値を必ず取る option (`--system-prompt <prompt>` など) の次の引数は、その値として読み飛ばす。
  `claude --system-prompt -p` は対話の起動で、`claude --system-prompt -- -p q` の `--` は値なので検査は続く。
  対象は Claude Code の root の command が `<…>` で値を取る option で、help に出ない
  `--prefill` などを含む。一覧は binary の中の root の command の定義から拾った (関数の `value_options`)。
  値を省ける option (`[value]` の形) は、`-` で始まる引数を値にしないので読み飛ばさない。
  新しい version で増えた option は、一覧に足すまで読み飛ばされない。
- `-p` / `--print` と `--bg` は新しい session として基準を足す。ただし `-p` / `--print` には advisor を足さない (下の advisor)。

advisor (#553): 基準を足す場面では `--advisor fable` も足す。値は関数に固定で、基準の file と同じ条件
(file が正しいときだけ) で足す。`/advisor` で選んだ値は settings の `advisorModel` に残るが、起動の flag が強いので次の起動は fable に戻る。

- `--advisor` / `--advisor=…` の明示は advisor の追加だけを止める。ただし Claude Code は `off` を advisor の値として受け付けない
  (2.1.330 で、`claude --advisor off` は `The model "off" cannot be used as an advisor` で終わる。#600)。
- 関数の `--advisor fable` を付けずに起動するときは、関数を通さない `command claude` を使う。その起動の advisor は settings の
  `advisorModel` (`/advisor` で前に選んだ値) に従うので、advisor なしになるとは限らない。session の中で外すなら、`/advisor` で
  「No advisor」を選ぶ。次に `claude` で起動すると、どちらの場合も fable に戻る。
- `-p` / `--print` には足さない。agent が入れ子で起動する `claude -p` (probe や review) に、呼ぶたびに会話の全文を読む費用を乗せないため。
- 再開と subcommand と `--version` / `--help` には、model や effort と同じく足さない。
- 起動が error で終わる条件 (docs 参照): main の model が advisor に対応しない、Fable の usage credits の同意が未了、`availableModels` が除いている。
  `CLAUDE_CODE_DISABLE_ADVISOR_TOOL=1` や、flag の取得を止める `DISABLE_TELEMETRY` のような env があると advisor は効かない。

一覧と版 (#566): subcommand の一覧と `value_options` は、`.chezmoidata/cli-checked-versions.yaml` の
`cliCheckedVersions.claudeCode` の版で確かめたもの。Claude Code は自分で更新するので
([update-policy](update-policy.md))、doctor の「CLI checked versions」が手元の `claude --version` とこの版を情報として並べる。
違うと出たら、次の 2 つを手元の版で拾い直し、関数と違いがあれば関数を直してから、data の版を上げる。

- subcommand: `command claude --help` の `Commands:` の節にある名前 (`stop|kill` のような別名も含む)。
- 値を必ず取る root の option: `command claude --help` には隠しの option が出ないので、binary
  (`~/.local/bin/claude` の symlink の先) の文字列から拾う。root の command の定義は、`"-h, --help"` から
  `"--remote-control-session-name-prefix <prefix>"` までの範囲にまとまっている (2.1.329 で確認)。その範囲の
  `"--<name> <…>"` と `"-n, --name <name>"` の形の文字列を、名前に数字を含むもの (`--prefill-b64`) も漏らさずに拾う。
  `--model` / `--effort` / `--advisor` は関数で別の case にしているので、配列には入れない。
  範囲の端の文字列が見つからないときは、定義の形が変わっているので、この手順をそのまま使わない。

環境変数 `ANTHROPIC_MODEL` と `CLAUDE_CODE_EFFORT_LEVEL` は設定しない。
session 内の `/model` や `/effort` による変更を使えるままにするため。
関数を通さない `command claude`、herdr が直接起動する形、script、desktop app、IDE からの起動には効かない。
doctor の「Claude launch baseline」は基準、file の状態、live settings の 2 key との違いを情報として表示する。
違いで fail にはしない。apply 後の実機確認は、session の値を変更して保存し、新しく起動した `/status` で基準に戻るかを見る。
data を持たない profile では file の有無だけを見る (値は読まない)。
残っていれば warn にし、消し方を next action に出す (#625)。
`claude-settings` module が active な profile では `chezmoi apply` が消す。
active でない profile (work) では apply が触れないので、`rm -i` で手で消す。消した後の起動から、関数は flag を足さない。

### Herdr の中の画像(#652)

Herdr の中では、Claude Code が端末を「画像を描ける」と判定しない。そのため、terminal-artifact-viewer の plugin
([claude-settings](claude-settings.md))が送った画像を描けない。`claude` 関数は、Herdr が pane に置く `HERDR_ENV` が
空でないときだけ、起動する Claude Code に `CLAUDE_CODE_FORCE_TERMINAL_IMAGES=1` を付ける。

- `~/.zshrc` で export しないので、Herdr の pane で動くほかの command や、script が中で起動する `claude -p` には渡らない。
- iTerm2 の直下 (Herdr の外) では付けない。関数を通らない `command claude` にも付かない。
- plugin の側からは設定できない (起動の後にも、起動時の hook からも、変えて効かないことを確かめた。#652)。
- 関数は `~/.zshrc` を読んだ shell にだけ入る。apply の前から開いている pane の shell は古い関数のままなので、
  新しい pane を開き、そこで Claude Code を起動する。すでに動いている session には後から渡らない (#692)。

### Herdr のペインの名前(#657)

Herdr のペインの中の対話 shell は、ペインに今の directory の名前 (basename。home は `~`) を付ける。最初の prompt と、
cd のたびに付け直す。zoom 中もペインを見分けられ、agent に「`<名前>` のペインを見て」と頼める (agent は
`herdr pane list` の `label` から ID を引く)。

- 同じ workspace の別のペインが同じ名前を持つときは、`-2`、`-3` と番号を足す (herdr は同じ名前を許すので、shell の側で避ける)。
- この shell が付けたのではない名前は残す。手で `herdr pane rename` した名前、消した名前、起動の道具が付けた名前
  (`personal-codex-launch` は review や worker のペインを作った直後に名前を付け、その名前でペインを探す) のどれか。
  ペインの名前が、この shell が最後に付けた名前と違ったら、その shell では名前付けをやめる。
  最初の名前付けを最初の prompt まで待つのは、`~/.zshrc.local` を読んだ後にし、起動の道具が付ける名前より後にするため。
- rename の直前に名前をもう一度読み、変わっていたら残して止める。herdr の CLI には「今の名前が X なら」という条件つきの
  rename が無いので、読み直しと rename の間 (数 ms) に付いた名前は上書きされうる。
- herdr の CLI は裏で呼ぶので、prompt は待たない。出力は捨てる。1 つの shell では 1 つの run だけが働き、ほかの run は
  すぐに抜ける。働く run は新しい依頼を順に引き取り、herdr の答えを待つ間に新しい cd が来たら、古い名前は付けない。
  状態は `$TMPDIR/dotfiles-herdr-pane-name/` に shell ごとの小さな file で置く (最新の依頼・最後に付けた名前・止めの印・lock)。
- 動くのは、Herdr のペイン (`HERDR_PANE_ID` と `HERDR_WORKSPACE_ID` がある) の対話 shell で、`herdr` と `jq` が PATH に
  あるときだけ。どの profile でも同じ (capability にはしていない。eza の chpwd の hook と同じく、道具と環境があるときだけ動く)。
- agent が中で cd しても hook は走らないので、名前は agent を起動した directory のまま。
- 同時に開いた 2 つのペインが同じ名前を選ぶことは、まれにありうる (それぞれ相手の名前を見る前に付けたとき)。
- 止めるには `~/.zshrc.local` に `export DOTFILES_HERDR_PANE_NAME=0`。hook は走るたびにこの値を読むので、block より後に
  読む `~/.zshrc.local` でも効く。

### 出力のコピー(AI 連携)

- `Ctrl-O` … **Enter の代わりに**押すと、そのコマンドを実行しつつ「`$ コマンド` + 出力 + `[exit status]`」をクリップボードへコピーする(AI チャットに貼って相談する用途)。普段は今までどおり Enter、コピーしたいコマンドだけ Ctrl-O。`&&` 連結 / pipe / 複数行コマンドも行全体を捕捉する。
  - 出力は ANSI(色・制御列)を除去したプレーンテキストでコピーする。alias・オプション・`cd` / `export` / `source` / 普通の代入による状態変化は、Enter と同じく残る(Enter と違う点は下の「限界」)。直前のコマンドの終了状態(`$?`)も Enter と同じくコマンドから読める(`$pipestatus` は引き継がない。#400)。
  - Enter と違う点(限界、#400): コマンドは wrapper の関数の中で評価する(wrapper の後始末の path をコマンドの代入が書き換えないため、#280)。そのため、`typeset` / `local` / `declare` / `integer` などで宣言した変数はその場限りの local になり、次のコマンドからは見えない(残したいときは `typeset -g`、または普通の代入 `x=1` を使う)。位置引数(`$@` / `$#`)も Enter のときの値とは違う。
  - 出力はコマンド**終了後にまとめて表示**する(逐次ストリームしない・画面では色が付かない)。長時間・全画面・対話のコマンドには向かない。
  - バックグラウンドジョブ(`&`)が**コマンド本体の終了後**に出す出力は捕捉対象外(本体終了時点までを記録する)。
  - うっかり Enter で実行した後は取れない → `↑` で呼び出して Ctrl-O で実行し直す(副作用のあるコマンドの再実行に注意)。手で範囲選択するのは従来どおり可能。
  - **行頭スペース**を付けたコマンドは Ctrl-O でも履歴に残さない(`HIST_IGNORE_SPACE` の opt-out を尊重。コピー自体は行う)。一時ファイルは `mktemp` の 0600 で作り、`always` block で正常終了・非 0 終了・Ctrl-C 中断のいずれでも削除する(#243。末尾の `rm` だけでは中断時に平文出力が TMPDIR に残っていた)。`scripts/test-ai-clip.sh` が隔離 zsh で検証する。
  - vim / less / top / fzf などの全画面 TUI は制御列だらけになるため対象にしない運用。
  - 実行行には内部的に `_ai_clip_run '…'` が表示される(キャプチャ用ラッパ)。履歴にはクリーンなコマンドだけが残る。

### 補完

- `TAB` … 候補が複数あると fzf ピッカーで選択(fzf-tab)。例:`git checkout <TAB>` / `cd <TAB>` / `kill <TAB>`。矢印 / `Ctrl-J`・`Ctrl-K` で移動、Enter で確定。
- `**<TAB>` … 任意コマンド引数を fzf 補完(例:`ssh **<TAB>`、`vim ~/src/**<TAB>`)。
- 補完候補の**中身プレビュー**:ピッカーで候補を選んでいる間、ディレクトリなら中身(eza --tree)、ファイルなら内容(bat)を表示(fzf-tab の `fzf-preview` zstyle で設定済み)。path を持たない補完(git ブランチ等)ではプレビューは空。

### 検索・一覧・閲覧

- `rg <pattern>`(ripgrep)/ `fd <name>`(fd):高速検索(`.gitignore` 尊重)。※ 既定では `Ctrl-T` / `Alt-C` は fzf 内蔵の walker を使う。fd を fzf の backend にしたい場合は `FZF_CTRL_T_COMMAND` / `FZF_ALT_C_COMMAND` を `~/.zshrc.local` で設定する。
- `ls` / `ll` / `la` / `lt`(eza:アイコン・git 状態・ツリー)、`cat`(bat:シンタックスハイライト、pager なしで cat 風)。
- スクリプトには影響しない。素の挙動が要るときは `command ls` / `command cat`。
- Claude Code は、`~/.zshrc` の alias と関数を Bash tool の shell にコピーする。そこは端末ではないので、`ls` と `cat` は元の command になる(#745)。
  コピーは session の始めに 1 回だけなので、`~/.zshrc` を変えたら、新しい session から効く。`ll` / `la` / `lt` は alias のまま eza を呼ぶ。
  eza は、path が無く標準入力が端末でないと、標準入力から file の名前を読む。標準入力が空なら、何も出さない。
- pipe や `Ctrl-O` の中の `ls` も端末ではないので、元の `ls` の表示になる。

### project ごとの環境

- mise:project に入ると `mise.toml` / `.tool-versions` に従って言語 version を自動切替([runtime](runtime.md))。
- direnv:`.envrc` のある project で env を読み込む。初回だけ `direnv allow` が必要(自動許可しない)。op で secret を実行時注入する用途([secrets](secrets.md))。

### カスタマイズ

- 挙動・キーバインド・alias の上書き:`~/.zshrc.local`(local が勝つ)。
- プロンプトの見た目:`~/.config/starship.toml`(managed。変更は source 経由で apply)。
- `Ctrl-O`(出力コピー)で `pbcopy` が無い remote / container セッション(Linux など)では、`~/.zshrc.local` に `export AI_CLIPBOARD_OSC52=1` を置くと OSC 52 経由で端末にコピーさせる(端末対応・サイズ制限に注意。既定は off)。`pbcopy` が PATH にあると常にそちらが優先されるため、SSH 先が macOS の場合はこの設定を置いても remote 側の clipboard に入る(または `pbcopy` が失敗する)だけで、手元にはコピーされない。

## `~/.zshenv`(非対話 shell の PATH と固定の env)

`~/.zshenv` は **すべての zsh 起動**(対話/非対話・login/非login)で読まれる。ここに mise の shims(`$HOME/.local/share/mise/shims`)を PATH 前置し、子プロセスが spawn する非対話 shell でも mise 管理 runtime(`node` 等)が解決するようにする。`~/.zshrc` の `mise activate` は対話 shell でしか走らないため、非対話側は shims が拾う(両者は併用、削除不要)。詳細は [docs/runtime.md](runtime.md)。

あわせて `$HOME/.local/bin` も PATH 前置する。native installer で入れた自己更新型 CLI がここに入るため。代表例が native `claude`(Claude Code。npm-global ではなく `claude.ai/install.sh` で導入)で、stray な npm/Homebrew copy より優先される。経緯は [docs/supply-chain-npm.md](supply-chain-npm.md)。ただし `.zshenv` の前置は**非対話 shell 用**で、対話 shell では後から `brew shellenv`(`~/.zprofile`)と `mise activate`(`~/.zshrc`)が PATH を前置して埋もれるため、`~/.zshrc` が `mise activate` の後で `~/.local/bin` を**再前置**して native を優先させる(`~/.zshrc.local` の override より前なので local PATH は引き続き勝つ)。login shell では `/etc/zprofile`(macOS の `path_helper` が system の path を先頭に並べ直す)と `brew shellenv`(`~/.zprofile`)も両方を埋めるので、`~/.zprofile` が `brew shellenv` の後で mise の shims と `~/.local/bin` を `.zshenv` と同じ順に前置し直す。`~/.zshrc` を読まない非対話の login shell(`zsh -lc`。Codex が command を実行する形)でも native の CLI と mise の runtime が先に解決する(`~/.zprofile.local` の override より前なので local PATH は引き続き勝つ。#400)。

あわせて `$HOME/go/bin`(`go install` の行き先。managed な mise config が GOBIN を設定させない、#305)を PATH の**末尾**に足す。software catalog の go_install の tool を名前で実行できるようにするためで、末尾なので system や package manager の command を隠さない。詳細は [docs/runtime.md](runtime.md)。

あわせて `E2E_TELEMETRY_DISABLED=1` を export する(#698)。E2E test の framework の e2e(npm の `e2e`)が既定で送る匿名の利用データを止めるため。e2e を使わない machine では何も起きない。repo の e2e の設定(`telemetry: false`)や、保存した `e2e telemetry disable` では止まらない経路があり、`e2e feedback` は env でしか止まらない。coding agent が使う e2e の MCP server は、agent を起動した shell の env を引き継ぐ。すべての zsh が読む `.zshenv` に置くので、対話 shell のほか、`zsh -lc` や GUI のアプリが起動した shell でも効く。範囲を e2e に限るため、ほかの tool にも効く `DO_NOT_TRACK` は使わない。この env があると、e2e は新しい版の確認もしない。

apply の前から開いている shell と、そこから起動した session(Claude Code や Codex と、その MCP server)は、古い env のままになる。apply の後に新しい shell を開き、そこから起動し直す。file の効きは `env -i HOME="$HOME" zsh -c 'printenv E2E_TELEMETRY_DISABLED'` が `1` を出すかで見る。e2e の側では、`E2E_TELEMETRY_DEBUG=1` を付けて実行すると、送る内容を stderr に出すだけで送らない。

- **最小限に保つ**: 全 zsh 起動で走るので、`.zshenv` には PATH と固定の値の export だけを置く。command の実行・重い処理・副作用は入れない。machine 固有の値と secret も置かない(`~/.zshrc.local` に置く)。
- **local override は無し**: `.zshenv` は `~/.zshenv.local` を source しない(副作用を避けるため)。machine 固有 PATH は `~/.zshrc.local`(対話)に置く。
- `MISE_DATA_DIR` を変更している場合は、shims パスをその値に合わせる(既定 `$HOME/.local/share/mise/shims`)。

## 管理対象と gate

- `shell-extra` module の `paths:` に `.zshenv` / `.zshrc` / `.zprofile` / `.config/starship.toml` を宣言している(`.chezmoidata/modules.yaml`)。
- `shell-extra` module を持つ profile(`personal` / `work`)でのみ管理対象になる。持たない profile ではいずれも `.chezmoiignore` の生成によって除外され、既存ファイルはそのまま残る。

## local override(repo に入れない)

machine 固有の設定は local file に置く。repo には commit しない。

- `~/.zshrc.local` — machine 固有 PATH(IDE / tool の bin)、tool 環境変数、secret など。
- `~/.zprofile.local` — login shell の machine 固有環境。

managed file はこれらを末尾で source するので、local 側が最終的に勝つ。例えばツールが `~/.zshrc` に自動追記する PATH(home 配下の絶対パス)は、managed file ではなく `~/.zshrc.local` に置く。

## 移行手順

既存の `~/.zshrc` / `~/.zprofile`(および `~/.zshenv` / `~/.config/starship.toml` があれば)が apply で置き換わるため、既存の zsh 設定がある home に初めて apply するときは、以下のとおり backup と diff 確認を伴って行う。`~/.config` がまだ無い home では、`starship.toml` の diff と apply を、[target を絞って反映する](../README.md#target-を絞って反映する)のとおりにする。

1. **backup**: 元の状態を変更する前に取る。`cp ~/.zshrc ~/.zshrc.pre-chezmoi`(`~/.zprofile` / `~/.zshenv` / `~/.config/starship.toml` も存在すれば同様)。
2. **machine 固有行を退避**: 既存 `~/.zshrc` の中で managed に含めない行(ツール / IDE の PATH、tool env、secret)を `~/.zshrc.local` に移す。`~/.zprofile` も同様に `~/.zprofile.local` へ。`.zshenv` は local override を持たないので、既存 `~/.zshenv` の行も対話用なら `~/.zshrc.local` へ移す。`~/.config/starship.toml` は local override を持たない(managed が全体)ので、独自のプロンプト設定は managed file に畳み込む。
3. **影響確認**: `./scripts/preflight.sh personal` の "shell config (apply impact)" section を見る。
4. **diff 確認**: `chezmoi diff ~/.zshenv ~/.zshrc ~/.zprofile ~/.config/starship.toml`。
5. **apply**: `chezmoi apply ~/.zshenv ~/.zshrc ~/.zprofile ~/.config/starship.toml`。
6. **検証**: 新しい shell を開き、starship の prompt が出ること、補完/履歴(fzf)・zoxide が効くこと、`~/.zshrc.local` に退避した PATH 等が効くこと、`zsh -c 'command -v node'` が mise shim を返すことを確認する。

## rollback

```sh
cp ~/.zshrc.pre-chezmoi ~/.zshrc
cp ~/.zprofile.pre-chezmoi ~/.zprofile
# ~/.zshenv / ~/.config/starship.toml を backup していれば復元、無ければ削除(apply 前は不在だったため)
```

managed 化自体を戻す場合は `chezmoi forget ~/.zshenv ~/.zshrc ~/.zprofile ~/.config/starship.toml` の後に backup を復元する。

## 対象外

- プラグインマネージャ / oh-my-zsh(explicit-first 方針で不使用)。ツールの install は catalog + `install-packages.sh` の領分。
- machine 固有値・secret の repo への持ち込み。
