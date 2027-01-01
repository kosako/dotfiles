# AGENTS.md

この repository で作業するエージェント向けの運用ルール。

## 基本方針

- この repo は単なる dotfiles 集ではなく、個人・会社・クライアント・sandbox・AI agent 環境を安全に分けるための環境基盤として扱う。
- 便利さよりも、Git identity、secret、install policy、AI agent 権限が混ざらないことを優先する。
- package install、GUI app install、macOS defaults、secret access、network tunnel、Git remote mutation は暗黙に実行しない。
- `doctor` は副作用なしを維持する。
- `preflight` は導入前の危険検知に限定する。
- `scripts/*.sh` は macOS 標準の `/bin/bash`(3.2)と BSD の userland でも動かす(契約。詳細は `scripts/README.md` の「実行環境の契約(bash 3.2)」)。
- 新しい capability は、最低限 `doctor` が読む section を同梱して導入する。宣言だけで何も駆動しない capability(宣言と実装の乖離)を作らない。後続 module 用の placeholder capability も、`doctor` が「未実装」を report する形にする。

## 説明を書く場所

1 つの事実は 1 か所にだけ書く。ほかの場所では、短い要約と link にする(#755)。

| 書くこと | 場所 |
| --- | --- |
| 機能の挙動、手順、限界、そう決めた理由 | その機能の docs(`docs/<機能>.md`) |
| capability の意味と制約、gate の方式 | `docs/policy-model.md` |
| どの file を誰が持ち、どこを直すか | `docs/config-ownership.md` の表 |
| その値にした理由 | data の file(`.chezmoidata/`)の、値の横のコメント 1〜2 行 |
| module が何か | `.chezmoidata/modules.yaml` の `description` 1 行 |
| module を入れてよい環境の種類 | `.chezmoidata/modules.yaml` の `environmentKinds`(そう決めた理由は機能の docs) |
| 管理しているものの一覧と状態 | `README.md` の表 1 行と、docs への link |
| script の使い方、終了コード、`doctor` の行の意味 | `scripts/README.md` |
| test の case と、その理由 | test の file の comment |

- 同じ説明を 2 か所目に書くときは、書かずに link にする。CI が一致を確かめる一覧は、この限りでない。
- 前からある重複は一度に直さない。その機能を変える PR で、上の場所にまとめて、ほかを短くする。
- 短くするときは、消す理由や限界が移し先にあるかを先に見る。無ければ移してから消す。

## GitHub 運用

作業は、原則として Issue 作成、branch 作成、Pull Request、merge の順で進める。

詳細は `docs/github-workflow.md` に従う。

- Notion は roadmap、設計背景、作業ログ、引き継ぎに使う。
- GitHub Issues は実装単位の scope、done criteria、validation plan に使う。
- GitHub Pull Requests は変更内容、検証結果、残リスク、merge 記録に使う。
- `main` への直接 commit は例外扱いにする。
- PR は draft で出し、review の `APPROVE` の後に draft を外す。CI は draft の間は走らず、外したときに走る(#783)。
- script、policy、capability、profile、install、secret、network、AI agent 境界に関わる変更は PR 必須。
- AI agent の制限を**緩める** PR は、agent が merge せず、人が merge する(#738)。Claude Code・Codex・OpenCode の権限、守りの hook、commit の gate、profile の capability などに触れる PR は draft で出し、`docs/github-workflow.md` の「agent の制限を緩める PR」に従う。緩めるかどうかを見分けられないときは、緩めるものとして扱う。
- main 直 commit の例外を使った場合は、Notion worklog または follow-up Issue に理由を残す。

署名(commit/tag gpgsign)は **git config の責務**で AI 指示ではないため、AGENTS.md では扱わない。既定 off・opt-in は per repo/context で、正本は `docs/git-identity.md` と `dot_gitconfig`(#97)。

## 作業ログ

作業した日は、日単位の作業ログを残す。作業ログは repository には置かず、外部の project notes に保存する。

保存先:

```text
Notion dotfiles project page
```

日付は Asia/Tokyo 基準にする。

### 作業開始時

- 今日の作業ログが Notion にあるか確認する。
- なければ `作業ログ YYYY-MM-DD` として作成する。
- 既にある場合は、最新の内容を読んでから作業する。
- 前日の作業から続く場合は、前回の `Next` / `Open Questions` を確認する。

### 作業終了時

その日のログに以下を追記または更新する。

- `Summary`: 何をしたか。
- `Changes`: 変更した主なファイルや内容。
- `Validation`: 実行した検証。
- `Decisions`: その日に決めたこと。
- `Next`: 次にやること。
- `Open Questions`: 未決事項。

### ログに書かないもの

- secret
- token
- password
- private key
- private registry URL
- 会社・クライアント固有の内部URL
- 会社・クライアント固有の credential 情報

必要な場合は、具体値ではなく抽象化した説明に留める。

### repo に置かないもの

- `worklog/`
- 日次作業ログ
- 長い設計背景
- 試行錯誤
- VM 個別環境のメモ

## コミット前チェック

検証コマンドは `docs/github-workflow.md` の「最低限の validation」に従う。一覧の正は CI(`.github/workflows/validate.yml`)で、`docs/github-workflow.md` はそれを手元で実行する形に写したもの(CI にテストを足したら両方を揃える)。ここには重複して書かない。

`doctor` / `preflight` は環境依存の warning が出ることがある。policy violation と report-only warning を混同しない。
