# GitHub Workflow

この repository の作業は GitHub Issues / Pull Requests で管理する。

## 目的

- 実装単位、判断、検証結果を GitHub に残す。
- Notion の設計背景と GitHub の実装証跡を分ける。
- `main` に入る変更を PR で確認できる状態にする。
- policy、capability、secret、install、AI agent 境界に関わる変更の理由を後から追えるようにする。

## 役割分担

```text
Notion
  roadmap / design background / worklog / handoff notes

GitHub Issues
  implementation task / scope / done criteria / validation plan

GitHub Pull Requests
  code or docs change / validation result / residual risk / merge record

main
  merged PR only
```

## 標準フロー

1. Issue を作る。
2. Issue の scope、done criteria、validation を書く。
3. Issue 番号を含む branch を作る。
4. 変更する。
5. validation を実行する。
6. PR を draft で作る。
7. PR に検証結果と残リスクを書く(見出しは下記「PR に書くこと」)。
8. review を受けて直す。`APPROVE` が出たら draft を外す(`gh pr ready`)。CI はここで初めて走る(下記「draft と CI」)。
   agent の制限に関わる file に触れる PR は、外す前に下記「agent の制限を緩める PR」の手順 4〜5 を見る。
9. CI が通ったら merge する。agent の制限を緩める PR は、下記のとおり人が merge する。
10. 必要なら Notion worklog / handoff notes を更新する。

### draft と CI

CI は draft の PR では走らない(#783)。review の指摘を直すたびに走らせると、途中の commit の CI が macOS の runner の順番を埋めて、
ほかの PR を待たせるため。

- draft の間は、手元で「最低限の validation」を回す。変えた部分に関係する test だけでもよい。
- draft を外した後に push すると、その commit でも CI が走る。review をやり直すほど直すときは、先に draft に戻す
  (`gh pr ready --undo`)。
- draft を外した後の CI が落ちたら、直した差分の review を取り直す。
- draft の間は、job が走らずに `skipped` の check だけが残る。名前は workflow に書いた式のままで、必須の check とは一致しない。
- 実行中の CI を取り消すのは、新しい commit を push したときだけ。手で取り消した run の check は、その commit に `cancelled` のまま残り、
  merge 前の検査が通らない。`gh run rerun <run の ID>` で同じ run をやり直す。

### main への push と CI

merge した後の main では、Linux の `validate` と `render` だけが走り、macOS の `bash32` は走らない(#829)。macOS の runner を PR と
取り合い、runner が来ずに取り消された job で、失敗の無い main が赤く見えていたため。直近 100 本の run では、macOS の job が見つけた
不具合は無かった(2026-12-27 に集計)。

限界は、PR の CI の run が作られた後に main が進むと、merge した後の main が macOS で検査されないこと(直近 60 本の PR のうち 17 本)。
PR の CI が検査するのは、run が作られた時点の main と合わせた内容で、やり直しても変わらない。この組み合わせで macOS だけの不具合が
出たら、その main を含む後の PR の CI で、再現すれば見つかる。

推奨 branch 名(`<種別>/<Issue 番号>-<要約>`。種別は `feat` / `fix` / `docs` / `chore` / `refactor` など):

```text
feat/199-quality-loop-hooks-wiring
fix/248-global-gitignore
docs/244-245-247-audit-docs
```

`issue-<Issue 番号>/<要約>`(例: `issue-234/opencode-phase1`)の形も使ってよい。

## Issue が必要な変更

- script 変更。
- profile / module / capability 変更。
- policy document 変更。
- chezmoi template 追加。
- package install / GUI app install / macOS defaults に関係する変更。
- secret access / network tunnel / AI tools に関係する変更。
- Git identity、SSH、npm、Corepack、runtime に関係する変更。
- Notion の設計メモや作業ログの `Next` から切り出した task(Phase 別 roadmap は凍結済みで更新しない)。

## PR が必要な変更

原則すべての変更は PR を通す。

特に以下は PR 必須:

- shell script の挙動変更。
- validation / doctor / preflight の終了コード変更。
- capability の追加、削除、意味変更。
- profile の permission 変更。
- install、secret、network、AI agent 境界に関わる変更。
- `AGENTS.md` や repository 運用ルールの変更。

## agent の制限を緩める PR(人が merge する)

AI agent に何を許し何を止めるかの設定は、agent 自身も書ける。縛られる側が縛りを緩められないように、制限を**緩める** PR だけは
人が merge する(#738)。締める PR と中立の PR は、ほかの PR と同じ条件で agent が merge してよい。

次のどれかに当たる変更を「緩める」とする。capability や値の向き(`true` / `false`)ではなく、出来上がる設定で判断する。
一部の profile や、一部の file しか配備していない環境だけで緩む変更も含む。

1. agent が確認なしでできることを増やす。allow を足す・広げる変更と、手元の file から allow を取り込む経路を足す・広げる変更。
2. agent を止めるものを外す・効く範囲を狭める。deny・ask・prompt・forbidden・`deny_read`、守りの hook、commit の gate、sandbox、
   起動の guard、必須の check が当たる。agent の起動を許す directory を増やす変更と、止めるものを配る module や capability を
   profile から外す変更も含む。
3. agent に代わって承認に答える hook、外へ送る設定、plugin を足す。既にある送信の、送り先や送る中身を広げる変更も含む。
4. `environmentKind` の禁止の表を緩める。`installPackages`・`installGuiApps`・`allowSecretsAccess`・`allowNetworkTunnels` を
   `true` にする。
5. この節の「緩める」の意味や対象を狭める。手順を省く。

対象の file は次のとおり。ここに無い file でも、上の 5 つに当たる変更なら同じに扱う。

- Claude Code: `dot_claude/modify_settings.json.tmpl`
- Codex: `dot_codex/`、`system/codex/requirements.toml`
- OpenCode: `private_dot_config/opencode/`
- hook と gate の共通の部品: `.chezmoitemplates/`
- commit の gate: `private_dot_config/git-hook-gates/`、`dot_gitconfig` の `hooks.gitconfig` の include
- 配る範囲: `.chezmoidata/profiles.yaml`・`.chezmoidata/modules.yaml`・`.chezmoidata/capabilities.schema.yaml`、`.chezmoiignore`
- 禁止の表: `scripts/lib-policy.sh` の `environment_kind_forbidden_*`
- 起動の guard と既定の flag: `dot_zshrc` の agent の関数
- 必須の check: `.github/repo-baseline.json`
- この決まり: `AGENTS.md` の該当の項目、この節、PR の template の「agent の制限への影響」

手順:

1. 対象の file に触れる PR は、最初から draft で出す。
2. PR の「agent の制限への影響」に、緩める・締める・中立のどれかと理由を書く。緩める変更が 1 つでも混ざれば「緩める」とする。
3. review の依頼に、`agent の制限: 緩める`(または `締める`・`中立`)の 1 行を理由つきで返すことを入れる。結果のコメントに
   その行を載せる。
4. PR の本文と review の両方が「締める」か「中立」のときだけ、`APPROVE` の後はほかの PR と同じに扱い、agent が merge してよい。
5. どちらかが「緩める」のとき、行が無いとき、見分けられないときは、`APPROVE` の後に、先に label `merge-hold` を付け、それから
   CI を走らせるために draft を外す。CI が通ったら、何が新しくできるようになるかを 1〜2 文で伝え、人に merge を頼む。agent は、
   label を付けられなければ draft を外さず、付けた label を自分で外さない。
6. 差分が変わったら、PR の本文と review の両方の判定を取り直す。draft を外した後なら、draft に戻してから取り直す
   (`gh pr ready --undo`)。途中から対象の file に触れたときも同じ。

agent が使う merge 前の検査(`personal-merge-preflight`)は、label `merge-hold` の付いた PR を通さない。draft かどうかと、制限への
影響は見ない(#739 で確認)。label が無いことや検査の ok を、merge してよい根拠にしない。GitHub が merge を受け付けないのは
draft の間だけで、label では止まらない。この決まりは手順の約束で、強制ではない。同じ account で動く agent は、label も draft も
外せる。

## main 直 commit の例外

main 直 commit は例外扱いにする。

許容する例外:

- merge 後に見つかった typo の即時修正。
- broken commit の最小修正。

例外を使った場合でも、Notion worklog または follow-up Issue に理由を残す。

## PR に書くこと

見出しは `.github/PULL_REQUEST_TEMPLATE.md` と同じ。

- 変更内容: 何を変えたか。
- 関連 Issue: 対応 Issue(`Closes #N`)。
- 検証結果: 実行した検証。
- 副作用: install / secret / network / `chezmoi apply` の有無。
- agent の制限への影響: 対象の file に触れるか。触れるなら、緩める・締める・中立のどれかと理由。
- 残リスク: 残っているリスク。
- 補足: 上記以外の補足。secret・内部 URL・組織 / クライアント固有の機密情報は書かない。次にやることは
  PR には書かず、Notion worklog の `Next` か follow-up Issue に残す。

## 最低限の validation

以下は GitHub Actions(`.github/workflows/validate.yml`)が PR ごとに自動実行する(shellcheck は warning 以上で fail)。手元での事前実行も引き続き推奨する。

CI の yq・age・chezmoi・codex の取得は、`curl -fsSL --retry 3 --retry-all-errors --retry-delay 1` で失敗時に最大 3 回再試行する。
通信の失敗 (exit 56 など) も対象にし、待ち時間は 1 秒にする。版の pin と取得後の SHA-256 検査は維持する。
runner 自体が GitHub との通信を失う障害は、この再試行の対象外とする。

macOS の `bash32 (doctor-2)` で runner の喪失が 14 回続いた件は、GitHub の側の障害ではなく、`kill_tree` が原因と見ている(#742)。
子に SIGKILL を送った後、子が終わる前に親が終わると、その子は launchd に引き取られる。launchd と同じ session では、macOS が process group を
孤立したものと数え、止まった process がいると group の全員に SIGHUP を送る。手元の launchd の job で 690 回ずつ試すと、
SIGHUP は直す前が 20 回、直した後は 0 回だった。runner の喪失そのものは再現していない。

```sh
./scripts/validate-policy.sh --all
./scripts/test-policy.sh
./scripts/test-gitconfig.sh
./scripts/test-npmrc.sh
./scripts/test-doctor.sh
./scripts/test-secrets-gate.sh
./scripts/test-private-backup.sh
./scripts/test-install-packages.sh
./scripts/test-render.sh
./scripts/test-claude-settings.sh
./scripts/test-codex-settings.sh
./scripts/test-opencode-settings.sh
./scripts/test-git-signing.sh
./scripts/test-git-ignore.sh
./scripts/test-herdr-config.sh
./scripts/test-otel-backend.sh
./scripts/test-ci-runner-vm.sh
./scripts/test-ci-runner-autostart.sh
./scripts/test-private-backup-auto.sh
./scripts/test-dev-tunnel.sh
./scripts/test-agent-tools-usage-reader.sh
./scripts/test-git-hook-gates.sh
./scripts/test-starship.sh
./scripts/test-ssh.sh
./scripts/test-preflight.sh
./scripts/test-gclone.sh
./scripts/test-agent-launch-guard.sh
./scripts/test-cli-checked-versions.sh
./scripts/test-doctor-states.sh
./scripts/test-shell-syntax.sh
./scripts/test-ai-clip.sh
./scripts/test-zshrc-compinit.sh
./scripts/test-zshrc-order.sh
./scripts/test-zshrc-interactive.sh
./scripts/test-herdr-pane-name.sh
./scripts/test-codex-requirements.sh
./scripts/test-lima-dns-forward.sh
./scripts/test-streamdeck-heal.sh
./scripts/test-ci-run-suites.sh
bash -ec 'for file in scripts/*.sh; do bash -n "$file"; done'
bash -ec 'for file in dot_zshenv dot_zshrc dot_zprofile; do zsh -n "$file"; done'
shellcheck -S warning scripts/*.sh private_dot_config/dotfiles/executable_*
git diff --check
```

`test-render.sh` / `test-claude-settings.sh` / `test-codex-settings.sh` / `test-opencode-settings.sh` /
`test-git-signing.sh` / `test-git-ignore.sh` / `test-herdr-config.sh` / `test-otel-backend.sh` / `test-ci-runner-vm.sh` / `test-ci-runner-autostart.sh` / `test-private-backup-auto.sh` / `test-dev-tunnel.sh` / `test-agent-tools-usage-reader.sh` / `test-git-hook-gates.sh` / `test-ssh.sh` は chezmoi を必要とする
(CI では version pin して導入する。render job と、macOS の bash32 job の render group 所属)。`test-render.sh` / `test-claude-settings.sh` /
`test-codex-settings.sh` / `test-opencode-settings.sh` は jq も必要とする(render した JSON がちょうど 1 つの object かを jq で確かめる。
yq の JSON の reader は余分な comma を受け入れるため。jq は CI の runner と macOS に入っている)。`test-ci-runner-autostart.sh` は
python3 も必要とする(render した plist を plistlib で読む。python3 は CI の runner と macOS に入っている)。`test-private-backup-auto.sh` は python3 に加えて
git と age / age-keygen も必要とする(wrapper が本物の `private-backup.sh` を使い捨ての repo の main から取り出して回す。
age は CI の render job と bash32 の job で version を固定して入れ、無ければ CI では fail、手元では表示して飛ばす)。`test-dev-tunnel.sh` は
python3 と perl も必要とする(test 用の ssh が master の unix socket を python3 で作る。`dev-tunnel status` は相手の Mac での確認を perl で 10 秒に区切る)。`test-herdr-pane-name.sh` は
zsh・jq・python3 を必要とする(python3 は対話の zsh を pseudo-terminal で動かす case に使う)。`test-starship.sh` は source の静的検査と
Git fixture での条件実行なので chezmoi は不要だが、CI では同じく render job と bash32 の render group で走る。
`test-codex-settings.sh` は、render した Codex の rules を `codex execpolicy check` で評価する節も持つ。CI の render job と
bash32 の render group は、version と sha256 を固定した codex(release の Linux 用 / macOS 用の binary)を入れて回し、codex が無ければ CI では fail、手元では表示して飛ばす。
rules を変える PR は、codex の入った手元でもこの test を回す(CI の codex は手元の版と同じとは限らない。#332 F36)。
`test-npmrc.sh` は両 job で走る(静的検査は validate job、chezmoi が要る rendered-content
検査は render job で実行される。#150。bash32 job でも others と render の両方の group で走る)。
`test-inventory.sh` は `test-install-packages.sh` から呼ばれるため個別には載せない(単独実行も可)。
`test-lib.sh` はテスト共通の helper で、source 専用(直接は実行しない)。
この一覧は `.github/workflows/validate.yml` が正なので、CI にテストを足したらここも更新する(CI の job・bash32 の matrix・この一覧・`scripts/test-*.sh` のずれと、part の欠けや重複は `test-shell-syntax.sh` が検出する)。
一覧の `git diff --check` は手元用で、未 stage の変更だけを見る(stage 済みの変更は `git diff --cached --check` で見る)。
CI は fresh checkout で差分が無いため、代わりに commit 済み tree 全体を空 tree と比べる
`git diff --check "$(git hash-object -t tree /dev/null)" HEAD` を実行する。

`bash32` job は、validate job の test(shellcheck・zsh の構文検査・whitespace check を除く)を macOS の runner で、
`/bin/bash`(3.2)を PATH の先頭に置いて回す(#333 F06。契約は `scripts/README.md` の「実行環境の契約(bash 3.2)」)。
render job の test も、同じ job の render group で、macOS 用の chezmoi と codex(render job と同じ version を sha256 で固定)を
入れて回す(#382。managed file は macOS に apply され、Claude settings の modify script も macOS の `/bin/sh`・`tr`・
`jq` で走るため)。
CI は suite を `scripts/ci-run-suites.sh` で並べて回す(#694)。validate job は 1 つの step で 4 つまで同時に回し、
bash32 job は group ごとに matrix の `parallel` の数まで同時に回す。各 suite の出力は log の 1 つの group にまとまる。
1 つが落ちても残りは走り、最後に落ちた suite の名前が出る。
macOS の runner では `test-doctor.sh` の時間が長いので(実測は workflow のコメント)、test-doctor は `TEST_DOCTOR_PART` で 6 つの part に分け、
doctor-1〜3 の group で 2 つずつ並べる(#456、#694。part の組み合わせは、macOS の runner での時間が揃うように選ぶ)。
test-policy は `TEST_POLICY_PART` で 2 つの part に分け、others group で並べる。validate job も test-doctor を part ごとに回す
(test-policy は丸ごと)。others group は 2 つずつ、private-backup と render の group は 1 つずつ回す(test-policy の EINTR の
case と test-ci-runner-autostart の数秒の上限を、ほかの suite と CPU を分け合いすぎずに保つため)。待ち時間は最も遅い group で決まる。
account で同時に動く macOS の job は 5 つまでなので、6 つの group のうち 1 つは最初に終わる group を待つ。private-backup と render の
group は短く保つ。手元では part を付けずに回すと、全部の part が走る。
`.github/repo-baseline.json` の `required_checks` は、PR の merge の前に success であるべき check の一覧で、CI の
check の名前 (`validate`・`render`・`bash32 (<group>)`) をそのまま並べる(#487。agent が PR を merge する条件と、
default branch の ruleset の必須の check に使う)。job や bash32 の group を足す・消す・名前を変えるときは、同じ PR で
この一覧も揃える(古い名前が残ると、その check は報告されず、merge の条件を満たせない。一致は `test-shell-syntax.sh` が確かめる)。
手元で 3.2 で回すときも同じく、`/bin/bash` への symlink を置いた directory を PATH の先頭に置く
(`#!/usr/bin/env bash` が 3.2 に解決される):

```sh
bash32="$(mktemp -d)" && ln -s /bin/bash "$bash32/bash"
PATH="$bash32:$PATH" ./scripts/test-doctor.sh   # 他の test も同じ形で回す
```

手元でも、CI と同じ形で part を並べて回せる:

```sh
./scripts/ci-run-suites.sh --jobs 6 test-doctor.sh@1 test-doctor.sh@2 test-doctor.sh@3 test-doctor.sh@4 test-doctor.sh@5 test-doctor.sh@6
```

`preflight` / `doctor` を変更した場合:

```sh
./scripts/preflight.sh work
d="$(mktemp -d)" && HOME="$d" XDG_CONFIG_HOME="$d/.config" ./scripts/doctor.sh work   # 空の home で全 section を走らせる。別の profile の home では、chezmoi の section で終わる
```

Git config source(`dot_gitconfig`)を変更した場合:

```sh
./scripts/test-gitconfig.sh
```

## 検証レイヤー

(旧検証計画 doc から統合。#147)

```text
1. 静的検証 + テスト   CI が PR ごとに実行(.github/workflows/validate.yml が single source)
2. render 検証         test-render.sh: 全 profile を throwaway destination に apply し
                       managed target 一覧を期待値と比較(CI の render job)
3. 実 host への適用    target を絞った chezmoi apply(diff 全文確認後)
```

VM 検証は行わない(2026-06-12 決定: throwaway destination + CI render 検証 + target を
絞った host 適用で代替)。決定の経緯・検証メモは Notion(検証戦略ページ)と git 履歴。

## 新しい file 種別を managed にするときの標準手順

1. `docs/policy-model.md` の「module 追加チェックリスト」に沿って、宣言・test・docs をそろえる。今ある module に file を足すときも、当てはまる項目を見る。
2. throwaway destination で apply し、`scripts/test-render.sh` の期待 managed 一覧と合うかを見る。
3. 実 host では `chezmoi diff` の全出力を確認してから、target を絞って apply する。
4. 適用後に `./scripts/doctor.sh <profile>` を確認する。

## 禁止事項

- Issue なしで大きな scope を始める。
- PR に validation を書かずに merge する。
- agent の制限を緩める PR を、agent が merge する。
- policy violation と report-only warning を混同する。
- secret、token、private endpoint、会社・クライアント固有情報を Issue / PR に書く。
- `main` へ常用的に直接 commit する。
