# local の OpenTelemetry backend(`otel-backend` module、#514 / #517 / #520)

AI agent(Codex など)の telemetry を、手元で受けて見るための backend。
[grafana/docker-otel-lgtm](https://github.com/grafana/docker-otel-lgtm)(OpenTelemetry Collector・Prometheus・Tempo・
Loki・Pyroscope・Grafana が 1 つの image に入ったもの)を、Colima の上の container として動かす。

agent-tools#652 は、skill が起動する Codex の telemetry を loopback の受け口へ送る形を決め、受け口の構築を
「machine の環境の話」として agent-tools の外に置いた。その受け口をこの repo が持つ。

upstream は、この image を開発・demo・検証向けとしている(production 向けではない)。ここでも、壊れたら volume ごと
作り直す前提で使う。作り直しても失いたくない生の log と metric は、別の場所に保管する(下の「生データの保管と読み戻し」)。

## 何を管理するか

| 対象 | 持ち主 | 入れ方 |
| --- | --- | --- |
| container runtime(`colima`・`docker`・`docker-compose`) | dotfiles の software catalog(#515) | `install-packages.sh --apply`(人が明示して実行) |
| container の定義 `~/.config/otel-lgtm/compose.yaml` | dotfiles(`private_dot_config/otel-lgtm/compose.yaml`、静的 file) | `chezmoi apply` |
| Collector の保管の設定 `~/.config/otel-lgtm/otelcol/archive.yaml`(tool の中身と trace の path を落とす処理を含む) | dotfiles(#517・#564・#571) | `chezmoi apply` |
| Grafana の dashboard と provider `~/.config/otel-lgtm/grafana/` | dotfiles(#517) | `chezmoi apply` |
| 生データの保管の directory `~/.local/share/otel-lgtm/archive/` | 人(中身は Collector が書く。管理しない) | `mkdir`(初回の手順) |
| Lima の全体の override `~/.colima/_lima/_config/override.yaml`(VM の DNS の port 53 を host に転送しない規則) | dotfiles(`dot_colima/_lima/_config/override.yaml`、#658) | `chezmoi apply`(VM の次の起動から効く。下の「Colima の動き」) |
| Colima の VM と設定(`~/.colima/`。上の override を除く)、docker の context(`~/.docker/config.json`) | Colima / docker(管理しない) | `colima start`(初回の引数は下記) |
| 常駐の登録(LaunchAgent `sh.brew.colima`) | Homebrew(管理しない) | `brew services start colima` |
| container・volume・image | docker(管理しない) | `docker-compose ... up -d` |
| telemetry を送る側の設定(Codex の `[otel]` など) | 各 tool(管理しない) | 各 tool の設定 file を直接編集 |

`chezmoi apply` は file を置くだけで、何も起動しない。VM の起動・常駐の登録・container の起動は、暗黙の install や
常駐を避ける方針([update-policy](update-policy.md))のとおり、人が明示して実行する。

compose file の定義:

| 項目 | 値 | 理由 |
| --- | --- | --- |
| `image` | `grafana/otel-lgtm:<版>@sha256:<digest>` | 版だけだと upstream が tag を付け替えられる。digest だけだと、どの release か分からない |
| `ports` | `127.0.0.1:3000`(Grafana)・`127.0.0.1:4317`(OTLP/gRPC)・`127.0.0.1:4318`(OTLP/HTTP) | 下の「port を 127.0.0.1 に限る理由」 |
| `volumes` | named volume `data` を `/data` に。bind は下の表の 4 つ | backend の data は VM の中、host から渡すのは決めた path だけ |
| `restart` | `unless-stopped` | docker の daemon と一緒に戻る(常時起動の 2 段目) |
| `environment` | `PROMETHEUS_EXTRA_ARGS: --enable-feature=otlp-deltatocumulative --storage.tsdb.retention.time=30d` | 下の「metric の temporality」と「保存期間」 |
| `environment` | `LOKI_EXTRA_ARGS` と `TEMPO_EXTRA_ARGS`(保持の指定。Loki は 1 回の問い合わせの上限も)、`GF_DATAPROXY_TIMEOUT`(Grafana の proxy の時間の上限) | 下の「保存期間」と「dashboard で 1 回に見られる期間」 |
| `environment` | `PYROSCOPE_EXTRA_ARGS: -self-profiling.disable-push=true` | 下の「保存期間」(Pyroscope が自分の profile を送らない) |
| `environment` | `OTELCOL_EXTRA_ARGS: --feature-gates=exporter.file.nativeCompression --config=file:/otel-lgtm/otelcol-archive.yaml` | image の Collector の設定に、保管の pipeline と、tool の中身と trace の path を落とす処理を重ねる。gate は保管の zstd に要る(下の「tool の中身を落とす」「trace の path を落とす」と「生データの保管と読み戻し」) |

bind(どれも long syntax で `bind.create_host_path: false`):

| host の path(compose の directory から) | container の path | 書き込み |
| --- | --- | --- |
| `./otelcol/archive.yaml` | `/otel-lgtm/otelcol-archive.yaml` | 読み取りだけ |
| `./grafana/provisioning/agents.yaml` | `/otel-lgtm/grafana/conf/provisioning/dashboards/agents.yaml` | 読み取りだけ |
| `./grafana/dashboards` | `/otel-lgtm/agent-dashboards` | 読み取りだけ |
| `${HOME}/.local/share/otel-lgtm/archive` | `/archive` | 書き込み可 |

- 相対 path は docker-compose が compose file の directory から解決し、絶対 path として daemon に渡す。daemon は VM の
  中で動くので、その path が VM に mount されている必要がある(下の「VM の mount」)。
- `create_host_path: false` は、VM に無い path を daemon が VM の中に作らず、container の作成を
  `bind source path does not exist` で失敗させる(実測)。作られてしまうと、生データが host に届かず VM の中に
  溜まるのに、何も失敗しない。

### port を 127.0.0.1 に限る理由

- Grafana は、認証なしで API に応える(image の起動 script が匿名の access を Admin の権限で有効にする。実測: 匿名で
  datasource の一覧と query が通った)。届く相手がそのまま読める。
- Colima(Lima)の転送の規則では、VM の中で `0.0.0.0` に公開した port は、host でも `0.0.0.0`(全 interface)に
  出る。VM の中で `127.0.0.1` に公開した port だけが、host の `127.0.0.1` に出る。address を省いた `3000:3000` は
  LAN に出る。

`test-otel-backend.sh` が、すべての port が `127.0.0.1:` で始まる文字列であることを pin する。

### VM の mount

Colima の VM には、host の directory を次の 2 つだけ mount する(#517。それまでは `--mount none`)。

| host の directory | 書き込み | 使い道 |
| --- | --- | --- |
| `~/.config/otel-lgtm` | 読み取りだけ | Collector の保管の設定と、Grafana の dashboard を container に渡す |
| `~/.local/share/otel-lgtm/archive` | 書き込み可 | 生データの書き先 |

- `$HOME` 全体は VM に見せない(Colima の既定は `$HOME` を書き込み可で mount する)。docker の socket を使える
  process から届く host の path は、この 2 つの directory だけになる。
- 読み取りだけの mount は、VM の中から書けない(実測: `Read-only file system`)。
- VM の root が書いた file は、host では自分の持ち主になる(実測)。

## 初回の手順

1. runtime を入れる(未導入のとき)。

   ```sh
   ./scripts/install-packages.sh          # dry-run で 3 つが would install に出ることを見る
   ./scripts/install-packages.sh --apply
   ```

2. 定義と Lima の override を置き、保管の directory を作る。VM が mount する 2 つの directory は、VM を起動する前に
   在る必要がある。override (VM の 53 番を host に転送しない規則。下の「Colima の動き」) も、VM を起動する前に置く。
   `~/.config` か `~/.colima/_lima/_config` がまだ無ければ、そこに置くものは
   [target を絞って反映する](../README.md#target-を絞って反映する)のとおりにする。

   ```sh
   chezmoi apply ~/.config/otel-lgtm ~/.colima/_lima/_config/override.yaml
   mkdir -p ~/.local/share/otel-lgtm/archive
   chmod 700 ~/.local/share/otel-lgtm ~/.local/share/otel-lgtm/archive
   ```

3. Colima の VM を作る。**初回は必ずこの引数を付ける**(付けないと、既定の動作で `$HOME` が書き込み可で VM に
   mount され、managed な `~/.ssh/config` が書き換えられる)。

   ```sh
   colima start --vm-type vz --cpu 2 --memory 4 --disk 30 \
     --mount ~/.config/otel-lgtm --mount ~/.local/share/otel-lgtm/archive:w --ssh-config=false
   ```

   | 引数 | 意味 |
   | --- | --- |
   | `--mount ~/.config/otel-lgtm` | 設定の directory を読み取りだけで mount する(`:w` が無い mount は読み取りだけ) |
   | `--mount ~/.local/share/otel-lgtm/archive:w` | 保管の directory を書き込み可で mount する |
   | `--ssh-config=false` | `~/.ssh/config` を書き換えない(既定は書き換える。SSH の設定は `~/.colima/ssh_config` にも出る) |
   | `--memory 4` | 既定の 2GiB では足りない見込み(container は起動の直後で約 0.5GiB) |
   | `--disk 30` | backend の data の置き場の上限。作成の後は増やすことしかできない |
   | `--vm-type vz` | macOS の Virtualization.Framework(この版の既定。明示しておく) |

   確かめる:

   ```sh
   colima ssh -- mount | grep virtiofs    # 2 行だけで、config は (ro、archive は (rw
   colima ssh -- ls /Users/$USER          # 2 つの directory への途中の directory だけが見える
   ./scripts/doctor.sh personal           # managed drift が「no drift」のまま
   ```

4. container を起動する。

   ```sh
   docker-compose -f ~/.config/otel-lgtm/compose.yaml up -d
   ```

   初回は image(約 3.6GB)を pull する。30 秒ほどで healthy になる(image に healthcheck がある)。

5. 確かめる。

   ```sh
   docker ps --format '{{.Names}}\t{{.Status}}\t{{.Ports}}'
   lsof -nP -iTCP -sTCP:LISTEN | grep -E ':(3000|4317|4318) \(LISTEN\)'   # 3 行出て、どれも address が 127.0.0.1
   ls -la ~/.local/share/otel-lgtm/archive                                # telemetry が届くと *.jsonl.zst ができる
   ```

   Grafana は `http://127.0.0.1:3000`。dashboard は「AI agents」folder の「AI agents (Codex)」。

6. 常時起動にする(login のときに Colima が起動し、container は restart policy で戻る)。

   ```sh
   brew services start colima     # 登録を外すのは brew services stop colima
   ```

   `brew services stop` をしても VM は動いたまま残る。止めるのは `colima stop`。

### `--mount none` で作った VM を移す(#517 の前の手順で作ったとき)

mount は、VM を止めて引数を付けて起動し直せば変わる(実測。新しい mount は設定 file に保存され、引数なしの再起動でも
保たれる)。VM の disk はそのままなので、backend の data も残る。`~/.config` か
`~/.colima/_lima/_config` がまだ無ければ、そこに置くものは[target を絞って反映する](../README.md#target-を絞って反映する)のとおりにする。

```sh
chezmoi apply ~/.config/otel-lgtm ~/.colima/_lima/_config/override.yaml
mkdir -p ~/.local/share/otel-lgtm/archive
chmod 700 ~/.local/share/otel-lgtm ~/.local/share/otel-lgtm/archive
colima stop
colima start --mount ~/.config/otel-lgtm --mount ~/.local/share/otel-lgtm/archive:w
docker-compose -f ~/.config/otel-lgtm/compose.yaml up -d
```

## Colima の動き(実測、colima 0.10.3)

- 初回の引数は Colima の設定 file(`~/.colima/default/colima.yaml`)に保存される(`--save-config` の既定が true)。
  `brew services` は引数なしの `colima start -f` を実行するが、mount と `sshConfig: false` は保たれた(引数なしの
  `colima start` でも同じ)。
- **VM を作り直すとき(`colima delete` の後)は、同じ引数をもう一度付ける。**
- docker の context は `colima` に切り替わる(`~/.docker/config.json` が作られる)。
- **VM の DNS の port 53 は host に転送しない**(#658)。managed な Lima の全体の override
  `~/.colima/_lima/_config/override.yaml` が、VM の 53 番を無視する規則(`guestPort: 53`、`proto: any`、`ignore: true`)を
  持つ。override の `portForwards` は各 VM の規則より前に並び、最初に合った規則が使われるので、otel backend の 3 つの
  port は今までどおり host の `127.0.0.1` に出る。Lima はこの file を Colima のすべての VM(default と `ci`)で、VM の
  起動のたびに読む。
  - 塞ぐ前の動き: VM の中の dnsmasq が `127.0.0.1:53` で待ち受けるので、Lima の `127.0.0.1` の規則で host の
    `127.0.0.1:53` に出る。53 は特権 port で、root でない process は `127.0.0.1` には bind できず、`0.0.0.0` には
    できる(1023 番で確かめた)。そこで Lima は全 interface(`*:53`)で待ち受け、相手の address が loopback でない接続を
    転送せずに閉じた(pseudoloopback)。LAN の address からも TCP の接続は成り立ち、port の scan では 53/tcp が
    開いて見えた。DNS の答えは返らなかった。転送は TCP だけで、UDP の 53 番の待ち受けは無かった(2026-11-29 に実測)。
  - 規則に `guestIP` を書かない。既定の `127.0.0.1` は、bind の address の `0.0.0.0`・`::`・`::1` にも当たる。
    `guestIP: "0.0.0.0"` の規則は `127.0.0.1:53` に当たらず、53 番は転送されたままだった(使い捨ての profile で実測)。
  - 効くのは VM の次の起動から。file を置いた・変えた後は、VM を起動し直す。`brew services` で常駐させた default の
    VM は、`brew services stop colima` → `colima stop` → `brew services start colima` の順。`brew services stop` だけでは
    VM は動いたまま残る(2026-11-30 に実測)。手で起動した default の VM は `colima stop` の後に `colima start`。`ci` の VM は
    [ci-runner-vm](ci-runner-vm.md) の「VM を起動し直す」の手順で起動し直す。
  - doctor の otel backend の節も、host の TCP の待ち受けを `lsof` で読み、`limactl` が 53 番で待ち受けていれば、VM を名指しして
    起動し直す手順を出す(#676。VM は instance の `ha.pid` で見分ける)。`ci` の VM の手順は、自動起動の job が launchd に
    読み込まれているかで変わる。この login の間だけ止めた job は、登録し直さない(#806)。止まっている VM は何も転送しないので、ok の行は
    「今 `limactl` が 53 番で待ち受けていない」ことだけを示す。
  - 確かめ方: `lsof -nP -iTCP:53 -sTCP:LISTEN` に `limactl` の行が無いこと。VM の起動の log
    (`~/.colima/_lima/<VM>/ha.stderr.log`。default は `colima`)に `Not forwarding TCP 127.0.0.1:53` の行があること。
    otel backend の 3 つの port が `127.0.0.1` で待ち受けていること(上の初回の手順の `lsof` の行)。
  - 実測(2026-11-30、Colima 0.10.3・Lima 2.3.0、使い捨ての profile): override の規則があると、VM の
    `127.0.0.1:53` と `[::1]:53` は転送されず、VM の中で `127.0.0.1:18080` に開いた port は host の `127.0.0.1:18080` に
    出て、HTTP の 200 を返した。
  - 実測(2026-11-30、otel backend の default の VM を上の順で起動し直した後): host に `*:53` の待ち受けは無く、
    LAN の address と `127.0.0.1` の 53 番への TCP の接続は `Connection refused`。VM の起動の log に
    `Not forwarding TCP 127.0.0.1:53` と `Not forwarding TCP [::1]:53`。otel backend の 3 つの port は `127.0.0.1` で
    待ち受け、container は healthy、Grafana の `/api/health` は `database: ok`、OTLP/HTTP の `/v1/logs` への POST は
    200。VM を止めてから port が戻るまで、約 30 秒だった。
- Codex の sandbox の中からは、docker の socket に届かない(`codex sandbox -- docker ps` が permission denied)。
  sandbox の外で動く agent からは届くので、docker の command を許可するかは各 agent の承認の設定で決まる。

## telemetry を送る

受け口は、OTLP/HTTP が `http://127.0.0.1:4318`、OTLP/gRPC が `127.0.0.1:4317`。

Codex の例(`~/.codex/config.toml` は Codex が持つ file で、managed ではない。[config-ownership](config-ownership.md)):

```toml
[otel]
environment = "personal"
exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318/v1/logs", protocol = "binary" } }
trace_exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318/v1/traces", protocol = "binary" } }
metrics_exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318/v1/metrics", protocol = "binary" } }
log_user_prompt = false
```

実測(codex-cli 0.165.0、2026-11-11): この `[otel]` を置いた `config.toml` で `codex exec` を動かすと、log(Loki)・
trace(Tempo)・metric(Prometheus)の 3 つが届く。service の名前は `codex_exec`。`log_user_prompt = false` で、prompt の
本文は伏せられる。`headers` は書かない(agent-tools#652 は、`headers` のある `[otel]` を skill の起動へ引き継がずに
止める)。

Claude Code は、managed な `~/.claude/settings.json` が送る(#523。`enableClaudeTelemetry`)。送り先は repo に入れず、
`~/.config/dotfiles/claude-telemetry.local` に 1 行で書いてから `chezmoi apply` する:

```text
http://127.0.0.1:4318
```

`localhost` は使わない。この Mac の `localhost` は `::1` を先に引き、Collector は `127.0.0.1` でしか待ち受けない。
service の名前は `claude-code`。送る中身と止め方は [claude-settings](claude-settings.md) の「telemetry」。

実測(Claude Code 2.1.322、2026-11-11): この設定で `claude -p` を 1 回動かすと、Loki に event(`user_prompt`・
`api_request`・`assistant_response` など)、Prometheus に metric(`claude_code_token_usage_tokens_total` など。job は
`claude-code`)が届き、保管の file にも入った。prompt と応答の本文は `<REDACTED>` で、長さだけが残る。event の名前は、
Loki の structured metadata では `claude_code.` を付けない形なので、`{service_name="claude-code"} | event_name="user_prompt"`
のように絞る。

確かめ方:

- trace は、Tempo の検索に TraceQL の `{}` を渡す(TraceQL なしの検索では出ない)。
- event の名前(`codex.sse_event` など)は Loki の stream の label ではなく structured metadata なので、LogQL では
  `{service_name="codex_exec"} | event_name="codex.sse_event"` のように絞る。
- 届いていないときは、Collector の受付と送信の数を Prometheus で見る(`otelcol_receiver_accepted_*_total` と
  `otelcol_exporter_send_failed_*_total`)。

### metric の temporality

Codex は metric をすべて delta の temporality で送る(61 種類すべてで確認)。Prometheus の OTLP の受け口は、既定では
delta を受け付けず、`invalid temporality and type combination` で拒否する(#517 で確認。log と trace は届くのに、metric
だけが Collector の送信で失敗する)。Prometheus の `--enable-feature=otlp-deltatocumulative` で、取り込みのときに
cumulative に直す(使い捨ての container で、捕まえた Codex の payload が受け付けられることを確かめた)。
`test-otel-backend.sh` がこの指定を pin する。

- image の Collector の build にも、delta を変換する processor(`delta_to_cumulative`)はある。#517 の時点では、名前の
  下線を見落として「無い」と判断していた(2026-11-11 に訂正)。Prometheus の側で直す今の形で動くので、変えていない。

- 変換の状態は Prometheus の memory にあり、container を作り直すと counter は 0 から数え直す(`rate()` /
  `increase()` は reset として扱う)。
- Codex の resource には process を区別する attribute が無いので、同じ service の複数の process の値は 1 つの系列に
  足し合わされる。

## tool の中身を落とす(#564)

agent が tool の event に入れる中身は、Loki と保管に入る前に Collector が落とす。保管の設定(`archive.yaml`)の
`transform/agent-tool-content` が、image の `logs` pipeline と `logs/archive` の両方で動く。

落とすもの:

| agent | event | attribute | 中身 |
| --- | --- | --- | --- |
| Claude Code | どれでも(今は `tool_result` と `tool_decision`) | `tool_input` | tool の入力。Bash の command、Write の file の中身、Edit の前後の文字列、WebFetch の URL など(512 文字を超える値は、先頭の 128 文字に切られている) |
| Claude Code | どれでも | `tool_parameters` | Bash の command 全体(切り詰めない)と説明の文、MCP の server と tool の名前、skill の名前、subagent の種類 |
| Claude Code | `tool_result` | `error` | 失敗の文。path や接続先の host を含むことがある。種類(`error_type`)は残す |
| Codex | どれでも(今は `codex.tool_result`) | `arguments` | tool の引数。command、`apply_patch` の patch 全体、動いている process に送った入力(切り詰めない) |
| Codex | `codex.tool_result` | `output` | tool の出力の抜粋。agent-tools の worker は 0 byte にしているので、今は切り詰めの印だけ |

印を付けるもの。Claude Code の Bash の `tool_result` で、`tool_input` か `tool_parameters` が `git commit`
(`git -C <dir> commit` を含む)、`gh pr create`、`gh pr merge` を含むものに、`command.git_commit`・`command.gh_pr_create`・`command.gh_pr_merge`(true)
を付ける。Loki では `command_git_commit` などの名前で見える。成否は問わずに付け、dashboard が成功したものを数える。

両方を見る理由(#741)。`tool_input` の 512 文字を超える値は、先頭の 128 文字に切られて届く。長い command の後ろにある
`git commit` は、`tool_input` だけでは見つからない。`tool_parameters` の `full_command` には command の全文が入る。
2026-12-23 に、Claude Code 2.1.355 が出した本物の event で確かめた(長さと一致だけを見た)。

- 数えられていないのは、#741 の配備より前の、512 文字を超える command のうち、対象の文字列が先頭の 128 文字に入っていない
  もの。#564 の配備より後の分は、中身を落としてあるので後から数え直せない。#564 より前の分は `tool_parameters` が残って
  いるが、dashboard は切られた `tool_input` で数えるので、同じように漏れる。
- この期間の commit と PR の数は実際より少なく、1 commit あたりの token などの比は大きく出る。漏れた割合は、command の
  長さで日ごとに変わる。
- 確かめ方は下の手順と同じ。直す前と後の設定で container を 2 つ動かし、長い command の後ろに `git commit`・`gh pr create`・
  `gh pr merge` がある event を送った。印が付いたのは直した後だけで、Loki にも保管にも中身は残らなかった(2026-12-23)。
- `tool_parameters` には command の説明の文も入る(`tool_input` と同じ)。説明にだけ `git commit` と書いた呼び出しも数える。

決めたこと(2026-11-21):

- 本物の Loki の直近 7 日分を、値を出さずに数えた。Claude Code の `tool_input` の 5000 件のうち、home の path を含むものが
  1695、heredoc の文面が 205、commit や PR の文面が 91 あった。token・API key・秘密鍵の形は 0 だった。秘密の値が無いのは
  使い方(op で読んだ値を command に直接書かない)によるもので、仕組みで防いでいるわけではない。
- 外部の server へ転送するときに、path、repo の名前、file の中身が出ていかないよう、転送を始める前の今のうちに落とす。
  image の外部への転送(`OTEL_EXPORTER_OTLP_*_ENDPOINT`)は、image の `logs` pipeline に exporter を足す形なので、同じ
  処理を通る。
- 送る側の `OTEL_LOG_TOOL_DETAILS=1` は止めない。印を付けるのに command が要るため。中身は loopback の Collector まで
  届き、そこで落ちる。
- `tool_input`・`tool_parameters`・`arguments` は、どの event からも落とす。同じ名前で中身を運ぶ event が増えても落ちる。
  `error` は `tool_result` からだけ落とし、`api_error` の API の文は残す。`output` は `codex.tool_result` からだけ落とし、
  `codex.sse_event` などのほかの event には触れない。
- statement が失敗しても record は捨てない(`error_mode: ignore`)。失敗は Collector の log に出て、続く statement は
  動く。`propagate` だと、その payload を丸ごと捨てる。

image の設定への依存。image の `logs` pipeline の processor の list を、`[transform/agent-tool-content, batch]` に
置き換える(Collector の設定を重ねると、list は置き換わる)。`batch` は image の設定にある processor で、0.39.0 では `logs`
の processor はこれだけ。image を更新するときに確かめる(下の「image の更新」)。

残るもの。どの event にも付く `user.email`・account の id・session の id、Codex の `host.name`、MCP の server の名前
(Codex の `codex.tool_result` の `mcp_server` と、Claude Code の `api_request` の `mcp_server_name`)、hook の名前、
commit したときの branch の名前(`vcs.ref.head.name`)。数、時間、成否、token、cost も残る。trace と metric は
この処理を通らない。trace の `cwd` は、下の「trace の path を落とす」の処理が落とす。

変更より前の data。Loki と保管には、変更の前に受けた分がそのまま残り、1 年かけて消えていく(下の「保存期間」)。
早くは消さないと決めた(2026-11-21、#569)。消すと、変更より前の dashboard の履歴(token、cost、commit の数など)も
なくなる。今は手元の外へ何も送っていない。保管の file を別の server に読み戻すときは、手元で同じ処理を通してから
外へ出す(下の「生データの保管と読み戻し」)。dashboard の数え方は、その分も数えるため、`tool_input` の正規表現と印の
両方を見る。印の無い分の commit は `git commit` だけを数え、`git -C <dir> commit` は数えない。正規表現のままだと、1 年の
問い合わせが約 6 倍遅くなるため(41.7 秒が約 7 秒)。数は 61 件が 59 件になった(#741、2026-12-23)。
古い分が消えた後(2027-11 の下旬)は、印だけにできる。`test-otel-backend.sh` が、`tool_input` を読む
問い合わせを、印と組にした 3 つの数え方だけに限る。

確かめ方(2026-11-21、0.39.0 で実施):

1. 使い捨ての container(host の bind なし、port は `127.0.0.1:14318` だけ)を作り、`archive.yaml` を `docker cp` で
   `/otel-lgtm/otelcol-archive.yaml` に入れ、compose と同じ `OTELCOL_EXTRA_ARGS` で起動する。
2. Claude Code と Codex の tool の event を模した OTLP の JSON を、canary の文字列を入れて `/v1/logs` に送る。attribute の
   名前は、保管の file にある本物のものに合わせる。
3. Loki と保管の file のどちらにも canary が無いこと、印が付くこと、落とさない項目(`error_type`、`api_error` の
   `error`、`codex.sse_event` の `output`)が残ることを確かめる。dashboard の数え方の LogQL も、その Loki で期待どおりの
   数を返した。
4. container は `docker rm -f -v` で消す。

## trace の path を落とす(#571)

Codex の trace の span の `cwd`(作業した directory の path。home の下の path と repo の名前を含む)を、Tempo に
入る前に Collector が落とす。保管の設定の `transform/agent-trace-paths` が、image の `traces` pipeline で動く。
どの span からも落とし、ほかの attribute には触れない。statement が失敗しても span は捨てない(`error_mode: ignore`)。
trace は #831 から保管していない(下の「生データの保管と読み戻し」)。

決めたこと(2026-11-21):

- 保管の trace の file 10 本(約 590 万の span)の attribute を、値を出さずに数えた。resource、scope、span、span の
  event と link のすべてを見た。path らしい値(`/Users/`・`/private/`・`/tmp/` などで始まるもの)があったのは、Codex の
  `run_sampling_request` の span の `cwd` と、span の `code.file.path` だけだった。直近の回した file では、`cwd` の
  1,351 のうち 1,334 がこの Mac の home の下で、`code.file.path` の 39 は Codex を build した machine の path だった。
  tool の中身ほど長い値は無かった(どの値も 140 文字に満たない)。
- #564 と同じ理由で、外部への転送を始める前に落とす。この Mac では仕事の repo も触るので、path に仕事の repo の名前が
  入りうる。dashboard は `cwd` を使っていない。
- logs の処理(`transform/agent-tool-content`)とは別の名前にした。#564 の statement を、そのままの形で固定しておく
  ため。

image の設定への依存。image の `traces` pipeline の processor の list を、`[transform/agent-trace-paths, batch]` に置き
換える。0.39.0 では `traces` の processor は `batch` だけ。image を更新するときに確かめる(下の「image の更新」)。

変更より前の trace。Tempo の分は 30 日で消えた。保管の file には、変更の前に受けた `cwd` が残っている。#831 の後は
期間でも消えないので、人が file を消すまで残る。読み戻すときに、手元で同じ処理を通す(下の「生データの保管と読み戻し」)。

確かめ方(2026-11-21、0.39.0 で実施):

1. 上の「tool の中身を落とす」の確かめ方と同じ使い捨ての container を作る。
2. Codex の `run_sampling_request` を模した span(`cwd` に canary を入れたもの)と、`cwd` の無い span(span の event
   つき)を、OTLP の JSON で `/v1/traces` に送る。上の log の模した event も、同じ container に送る。
3. Tempo(`/api/traces/<trace id>`)に canary が無く、`cwd` だけが消えて、ほかの attribute と span の event が残ることを
   確かめる。log の canary が保管に残らないことと、保管に trace の file ができないこと(#831)も確かめる。2026-11-21 には
   trace も保管していたので、保管の file も同じように見た。
4. 変更の前の設定で同じものを送ると、Tempo と保管の両方に `cwd` が残ることも確かめた。
5. container は `docker rm -f -v` で消す。

## dashboard

Grafana の「AI agents」folder に、「AI agents (Codex)」(uid `ai-agents-codex`)と「AI agents (Claude Code)」
(uid `ai-agents-claude-code`。#525)を provisioning する。#541 で、2 つの agent の token の消費と生産を並べて見る 5 つを
足した(下の「token の消費と生産」)。

### Codex

| 段 | panel | 出どころ |
| --- | --- | --- |
| 概要 | 会話・model の応答・request の失敗・input / output / cached token(表示している期間の合計) | Loki |
| token と応答 | token(model と種類ごと)、model の応答(model ごと) | Loki |
| 応答の速さと turn | turn の TTFT(p50 / p95)、turn の数(model ごと) | Loki |
| tool | tool の呼び出し(tool と成否ごと)、tool の所要時間(p95) | Loki |
| 最近の動き | 会話の開始、失敗した request、trace | Loki、Tempo |

- 上の `service` の変数で service を絞る(既定は `codex` で始まるもの全部)。
- 正本は dotfiles の JSON。Grafana の UI での変更は保存できない(provider の `allowUiUpdates: false`)。変えるときは
  `private_dot_config/otel-lgtm/grafana/dashboards/` の JSON を直して apply する。Grafana は 30 秒ごとに読み直す。
  provider は directory の file をすべて読むので、dashboard を足すときは module の paths と `test-otel-backend.sh` の
  一覧にも足す。
- datasource は image が provisioning する `loki`・`prometheus`・`tempo` を uid で指す。
- 数は log から数える。`codex exec` は短命の process で、metric は終わるときに 1 回だけ delta で届く。Prometheus の
  `increase()` は系列の最初の値を増分として数えず、delta の変換の状態は Prometheus を起動し直すと 1 から数え直すので、
  metric の増分は実際の回数より小さくなる(実測: 2 回の run で `codex_conversation_turn_count_total` が 1 → 1、増分 0)。
  metric は Prometheus に残るので、所要時間の分布などは Grafana の Explore で見る。
- Codex の event と attribute(LogQL で使うもの): `codex.conversation_starts`(model・reasoning_effort・originator・
  approval_policy・sandbox_policy)、`codex.sse_event` の `event_kind="response.completed"`(model・input / output /
  cached / reasoning_token_count)、`codex.websocket_request`(model・success・duration_ms)、`codex.websocket_connect`
  (endpoint・success・duration_ms)、`codex.api_request`(endpoint・http_response_status_code・success・duration_ms)、
  `codex.turn_ttft`(duration_ms)、`codex.tool_result`(tool_name・success・duration_ms)。
- model への request は websocket で、`codex.websocket_request` と `codex.sse_event` の `response.completed` に出る。
  `codex.api_request` は HTTP の request で、手元の data では model の一覧(`/models`)の取得だけだった(2026-11-17 に
  直近 7 日で確かめた。`codex_exec` が 431 件、`codex-app-server` が 493 件で、どれも `/models`)。そのため「model の応答」は
  `response.completed` で数え、「request の失敗」は websocket の 2 つと `api_request` のうち `success="false"` を数える(#542)。
- `codex-app-server` も `codex.sse_event` を出すので、応答と token に入る(2026-11-17 には `codex.api_request` しか
  出していなかった。2026-11-23 からの約 1 か月で、応答が 1,200 件ほど届いた)。
- Codex の `exec` は、model が出す外側の呼び出し。中で呼んだ tool(`exec_command`・`write_stdin`・`apply_patch` など)も
  1 件ずつ届くので、種類の割合と run ごとの数では `exec` を除く。7 日で `exec` が 30,308 件、`exec_command` が 29,735 件
  だった(2026-12-27)。`run` は web の検索で、「調べる」に数える。

### Claude Code

| 段 | panel | 出どころ |
| --- | --- | --- |
| 概要 | prompt のあった session・prompt・API request・API error・cost・output token(表示している期間の合計) | Loki |
| token と cost | token(model と種類ごと)、cost(model ごと) | Loki |
| 応答の速さ | TTFT(p50 / p95)、API request の所要時間(p50 / p95) | Loki |
| tool | tool の呼び出し(tool と成否ごと)、tool の許可(判定と出どころごと)、tool の所要時間(p95) | Loki |
| 最近の動き | tool の呼び出し(tool・成否・時間・失敗の種類。入力は残さない)、API error | Loki |

- `service` の変数は `claude-code` で始まるもの全部(Desktop の Code tab の session は `claude-code-desktop`)。
- 数は Codex と同じく log から数える。cost は Claude Code が見積もった API の料金で、plan で使うときは請求額ではない。
- session の数は、`user_prompt` の `session_id` の種類の数(prompt を 1 つも送らない session は数えない)。
- trace は送っていない(beta。[claude-settings](claude-settings.md) の「telemetry」)ので、trace の panel は無い。
- Claude Code の event と attribute(LogQL で使うもの。2.1.322 で実測。`api_error` は 2026-11-16〜23 に届いた 28 件で見た。429 と 529 など): `user_prompt`(session_id・prompt_length)、
  `api_request`(model・input / output / cache_read / cache_creation_tokens・cost_usd・duration_ms・ttft_ms)、
  `api_error`(model・status_code・attempt・error)、`tool_result`(tool_name・success・duration_ms・error_type と、
  Collector が付ける `command_*`。上の「tool の中身を落とす」)、
  `tool_decision`(tool_name・decision・source)。event の名前は structured metadata の `event_name` で、`claude_code.`
  を付けない。

### token の消費と生産(#541)

Claude Code と Codex を同じ画面に並べ、日ごとの推移を見る。timezone は Asia/Tokyo に固定する。既定の期間は 29 日前の 0 時から
今日の終わりまで(`now-29d/d` から `now/d`。session ごとは直近 7 日)で、5 分ごとに読み直す。
どれも上の段に、見ることと数え方の短い説明(text panel)を置く。

| dashboard(uid、file) | 見ること |
| --- | --- |
| token の消費(`ai-agents-tokens`、`tokens.json`) | 1 日に処理した token の量と内訳(新しい入力・cache の読み込みと書き込み・output・reasoning)、cache の割合、Claude Code の cost |
| 生産(`ai-agents-output`、`output.json`) | 編集・commit・PR の作成と merge・変えた行(目安)・編集した file の言語(目安)・Codex の run の数 |
| 消費と生産の比(`ai-agents-efficiency`、`efficiency.json`) | 1 編集・1 commit・1 prompt・1 run あたりの token、1 編集・1 PR あたりの cost、消費(棒)と生産(線)を重ねたもの |
| session ごと(`ai-agents-sessions`、`sessions.json`) | Claude Code の session と Codex の run ごとの token・cost・編集・commit の表、token の分布と上位 10 |
| 使い方の内訳(`ai-agents-usage`、`usage.json`) | agent と model ごとの token の割合、tool の種類(調べる・書く・command を実行・任せる・人に聞く・MCP・その他)の推移 |

数え方の決め事。2026-11-15 に、手元の data で確かめた。

- input token の意味が agent で違う。Claude Code の `input_tokens` は cache を含まないので、`input_tokens`・`cache_read_tokens`・
  `cache_creation_tokens` の和を「実際の入力」にする(直近 7 日で input は約 176 万、cache の読み込みは約 4.2 億)。Codex の
  `input_token_count` は cache の分を含む(`cached_token_count` が input を超えた行は 0)。`reasoning_token_count` は
  `output_token_count` の内数。cache を除いた量は、Claude Code は input・cache の書き込み・output の和、Codex は input から
  cached を引き output を足したもの。
- Codex の応答の数は `codex.sse_event` の `event_kind="response.completed"` で数える。`codex.api_request` は model の一覧
  (`/models`)の取得だけだった(#542 で、上の Codex の dashboard も応答の数に直した)。
- token の種類の和は、`label_format total=` で行ごとに足してから 1 回で読む。種類ごとに読んで足すと、同じ行を種類の数だけ
  読むので遅い。種類ごとに読む前の形と、直近 3 日の data で全部の式の値が一致した(#741、2026-12-23)。token の属性が無い行は
  0 として足す。前の形は、期間の全部の行に 1 つの属性が無いと点を出さなかった。今の形は、ほかの種類の和を出す。属性の無い行は、
  全期間で Codex の応答 94,445 行のうち 79 行(3 つとも無い)で、Claude Code には無い(2026-12-24)。
- 「session ごと」の Codex の表は、token の多い順の 50 件だけを出す。Loki は 1 つの答えの系列を 500 までにしていて、
  7 日の run はそれを超える(2026-12-23 に 656 件)。4 つの列は 1 つの問い合わせで読み、50 件は 1 回だけ選ぶ。列ごとに選ぶと、50 番目の token の数が同じ run が
  あるときに、列ごとに違う run が選ばれる(2026-12-24 に、同点の data を入れた Loki で再現した)。答えは run と列の組が縦に並ぶので、
  Grafana の `groupingToMatrix` で列に分ける。`test-otel-backend.sh` がこの形を固定する。
  Claude Code の表と分布は、期間の中の session が 500 を超えると同じ上限に当たる(2026-12-23 に、全期間で 135 件)。
- 日ごとの棒の窓は `[1d] offset -15h`。点の時刻(UTC の 0 時)から 15 時間後ろへずらすと、窓がその日付の日本時間の 1 日になり、
  今日の途中までが最後の点に入る。`[$__interval]` は UTC の 0 時で区切るので、今日の分が翌日の 9 時まで出ない。Loki も
  Prometheus も負の offset を受け付ける。
- 評価の点は UTC の 0 時(日本時間の 9 時)にそろうので、0 時から 9 時の間は、今日の点が「now」より後になる。そのため期間の
  終わりを今日の終わり(`now/d`)にし、offset が前提にする Asia/Tokyo を dashboard の timezone に固定する(Codex の review、
  PR #543)。期間の終わりを「now」にした期間(Last 7 days など)では、0 時から 9 時の間は今日の棒が出ない。
  `test-otel-backend.sh` が、日ごとの panel の窓と、その dashboard の timezone と期間の終わりを固定する。
- 2 つの agent の和は `(A or vector(0)) + (B or vector(0))` と書く。片方に log が無い期間は vector が空で、そのまま足すと和も
  空になる(Codex の review、PR #543)。
- 比は 1 つの問い合わせの中で `(A) / (B > 0)` と割る。分母が 0 の日は点を出さない。Grafana の式(`__expr__`)は datasource
  の検査(loki・prometheus・tempo だけ)に合わないので使わない。Loki と Prometheus をまたぐ比(行あたりの token)は置かない。
- 生産の数は log から数える(1 年分を見られる)。編集は成功した `Edit`・`Write`・`MultiEdit`・`NotebookEdit`。commit と PR は、
  Bash の成功した呼び出しのうち、Collector が `command_git_commit`・`command_gh_pr_create`・`command_gh_pr_merge` の印を
  付けたもの(上の「tool の中身を落とす」。#564・#741)。印より前の data は、`tool_input` に `git commit`・`gh pr create`・
  `gh pr merge` を含むもので数える(`OTEL_LOG_TOOL_DETAILS=1` で command が入る。[claude-settings](claude-settings.md) の
  「telemetry」)。すべての repo の分を数え、人が画面で merge したものは入らない。Codex は review と委譲の worker が中心なので、生産は `codex.conversation_starts` の数(run)で見る。
- `user_prompt` は、人が送った prompt だけではない。バックグラウンドの作業が終わったときの通知なども 1 件に数える。手元の
  session の記録では、7 日の 3,393 件のうち、通知が 1,960 件、人が送ったと分かるものが 678 件、出どころの書かれていないものが 755 件
  だった(2026-12-27)。Loki の event には出どころが無いので、dashboard では分けられない。
- 編集の数には、repo の file のほか、作業用の一時 file への書き込みも入る。手元の session の記録では、30 日の 7,940 件の
  うち 3,943 件が一時 file だった(2026-12-27)。Bash で書き換えた分は入らない。
- 変えた行と編集した file の言語は、Claude Code の metric(`claude_code_lines_of_code_count_total` と
  `claude_code_code_edit_tool_decision_total`。Prometheus なので 30 日まで)の `increase()` で、目安として出す。session ごとの
  短い系列で、最初の値を増えた分に数えないので、少なく出る。30 日の足した行は、手元の session の記録で 304,553 行、
  この式で 274,329 行(約 9 割)、消した行は 14,994 行と 12,212 行(約 8 割)だった(2026-12-27)。前に使っていた系列ごとの最大は、
  delta を cumulative に直す状態が切れて数え直しが起きるたびにそれまでの分を失い、足した行が 78,827 行(約 3 割)だった(#816)。
- session は、Claude Code は `session_id`、Codex は `conversation_id` ごと。session_id で Explore を絞ると中身を読める。

## 保存期間

保存先ごとに、用途に合わせて期間を決める(#520 で 1 年にそろえた後、#528 で見直した)。生の log と metric は保管の file に
1 年残るので、backend は「dashboard で見る期間」と「直近を調べる期間」だけを持てばよい。trace は Tempo の 30 日分だけを
持つ(#831)。image の既定では、Prometheus は
15 日、Tempo は 14 日で消え、Loki は消さない。

| 対象 | 期間 | 指定 | 実効の値 |
| --- | --- | --- | --- |
| Loki(log) | 1 年 | `LOKI_EXTRA_ARGS` に `-store.retention=365d -compactor.retention-enabled=true -compactor.delete-request-store=filesystem` | `compactor.retention_enabled: true`、`limits_config.retention_period: 1y` |
| Prometheus(metric) | 30 日 | `PROMETHEUS_EXTRA_ARGS` に `--storage.tsdb.retention.time=30d` | `storageRetention: 30d` |
| Tempo(trace) | 30 日 | `TEMPO_EXTRA_ARGS` に `-backend-scheduler.provider.work.compaction.block-retention=720h -backend-worker.compaction.block-retention=720h` | 2 か所の `block_retention` が `720h0m0s` |
| Pyroscope(profile) | 既定の 31 日のまま | `PYROSCOPE_EXTRA_ARGS` に `-self-profiling.disable-push=true`(自分の profile を送らない) | 新しい profile が入らない |
| 保管の file(log と metric) | 1 年 | 保管の設定の `rotation.max_days: 365` | 下の「生データの保管と読み戻し」 |

期間の理由(量は 2026-11-10〜14 の使い方から container の中で測った見込み):

- Loki は dashboard のほぼすべての panel が読む(下の「dashboard で 1 回に見られる期間」)。1 日に約 0.3MB で、1 年でも約
  0.1GB。
- Prometheus を dashboard が読むのは、「生産」の dashboard の 3 つの panel(Claude Code の `lines_of_code` と `code_edit_tool.decision` の
  metric。30 日まで)だけ。ほかの数は log から数える(上の「dashboard」)。1 日に約 25MB 増え、1 年なら約 9GB に
  なる見込みだった。sample の数の約 7 割は、image の Collector が自分を 1 秒ごとに測った metric(`prometheus/collector` の
  scrape)。30 日なら
  約 0.75GB。所要時間の分布などは、直近の 30 日を Explore で見る。
- Tempo は Codex の「trace (最近のもの)」の panel だけが読み、その検索は 7 日まで。1 日に約 14〜25MB で、1 年なら 5〜9GB に
  なる見込みだった。30 日なら 0.4〜0.8GB。#831 の後に受けた trace は、30 日を過ぎると残らない。
- Pyroscope が持っていた profile は、Pyroscope 自身のもの(`service_name` が `pyroscope`)だけだった。3.5 日で約 128MB、
  既定の保持の 31 日で約 1GB になる。送るのを止めると新しい profile は入らず、今ある分は 31 日で消える。
- Prometheus は別案も比べた。保持は 1 年のまま、Collector が自分を測る間隔を 1 秒から 60 秒にする案(1 年で約 3GB。量が sample の数に
  比例するとした概算)。image の Collector の設定の名前に頼るので採らない。

指定の注意:

- 値は image の起動 script が空白で引数に分けて、各 backend の起動の引数の末尾に足す。
- Prometheus の `--storage.tsdb.retention.time` は、3.15 で DEPRECATED になった(設定 file の項目が推奨)。この版では
  動く。image を更新するときは、flag が残っているかを確かめる(下の「image の更新」)。
- Loki は、compactor の保持を有効にしないと `-store.retention` が効かない(flag の help のとおり)。期間を過ぎた
  chunk は、compactor が既定の 2 時間の猶予の後に消す。
- Tempo 3 は 1 つの process(`target: all`)で動き、`block_retention` が backend scheduler と backend worker の 2 か所に
  ある。どちらが消す側かを決め打ちせず、両方に同じ値を指定する。
- `test-otel-backend.sh` が、それぞれの期間の指定と Pyroscope の指定を確かめる(期間が意図せず変わる状態を防ぐ)。
- 実効の値の確かめ方(container の中から):

  ```sh
  docker exec otel-lgtm curl -s http://127.0.0.1:9090/api/v1/status/runtimeinfo | grep -o '"storageRetention":"[^"]*"'
  docker exec otel-lgtm curl -s http://127.0.0.1:3100/config | grep -E '^\s+(retention_enabled|retention_period):'
  docker exec otel-lgtm curl -s http://127.0.0.1:3200/status/config | grep -E '^\s+block_retention:'
  now=$(date +%s); docker exec otel-lgtm curl -s -X POST -H 'Content-Type: application/json' \
    -d "{\"name\":\"service_name\",\"start\":$(( (now - 600) * 1000 )),\"end\":$(( now * 1000 ))}" \
    http://127.0.0.1:4040/querier.v1.QuerierService/LabelValues
  ```

  Loki は `retention_period` を 2 行出す。`1y` が `limits_config` の値で、`0s` は今の storage(tsdb と compactor)では使われない
  `table_manager` の項目。Tempo の 2 行はどちらも `720h0m0s`。Pyroscope の問い合わせは、直近 10 分に profile を送った
  `service_name` の一覧を返す。volume は作り直しても残るので、作り直した直後は、止める前の `pyroscope` が範囲に入る。
  作り直してから 10 分以上たってから見ると、送るのを止めた後は `{}` になる(Pyroscope の 1 回の問い合わせの上限は 1 日)。

### dashboard で 1 回に見られる期間

dashboard の panel は、ほとんどが Loki を読む。例外は、Codex の「trace (最近のもの)」(Tempo)と、「生産」の dashboard の
3 つの panel(Prometheus)だけ。表示期間を「Last 1 year」にしても Loki の panel が見られるように、Loki の 1 回の問い合わせの
上限を 1 年に広げる(#532)。保持と問い合わせの上限は別のもので、保持は上の「保存期間」。

| 対象 | 上限 | 指定 |
| --- | --- | --- |
| Loki(下の 2 つ以外の panel) | 366 日と 1 時間 | `LOKI_EXTRA_ARGS` に `-store.max-query-length=366d1h` |
| Tempo(Codex の「trace (最近のもの)」) | 7 日 | image の既定(`query_frontend.search.max_duration: 168h`)のまま |
| Prometheus(「生産」の 3 つの panel) | 上限は設けない。持つのが 30 日分なので、それより前は空 | image の既定のまま |

- Loki の既定の上限は 30 日と 1 時間で、image の Loki の設定は `limits_config` を持たない。2026-11-14 に container の中から
  問い合わせると、29 日は通り、31 日と 365 日は `the query time range exceeds the limit` で拒まれた。366 日と 1 時間に
  したのは、うるう年の 1 年にも、既定と同じ 1 時間の余裕を残すため。
- 1 回の問い合わせは 5 分まで(#741)。止める上限は 3 つあり、いちばん短いものが効く。Loki の HTTP の書き込み
  (`-server.http-write-timeout`、既定 30 秒)、Loki の問い合わせ(`-querier.query-timeout`、既定 1 分)、Grafana の proxy
  (`GF_DATAPROXY_TIMEOUT`、既定 30 秒)で、3 つとも 5 分にそろえる。既定のままでは、「Last 1 year」にすると 30 秒で止まる
  panel があった。
- 速さ: 2026-12-23 に、本物の data(約 43 日分、Claude Code の約 200 万行)で、#741 で変えた 28 の式を 365 日の期間で 1 つずつ
  流した。2 秒から 23 秒で、全部返った。machine がほかの作業で混んでいたときの値。その後、Codex の表の 4 つの式を 1 つに
  まとめた。まとめた式は、2026-12-24 に同じ期間で 22.8 秒だった。時間は行の数にほぼ比例する。data が 1 年分になると、
  遅い panel は 3 分ほどかかる見込み。
- 分割の間隔(`split_queries_by_interval`、既定 1h)は変えない。24h にした Loki で同じ式を流しても、速くならなかった。
- Tempo の検索は、8 日以上を `range specified by start and end exceeds 168h0m0s` で拒む。trace の panel は直近の
  trace を見るためのもので、表示期間を 7 日より長くすると、この panel だけがエラーになる。古い trace は、Grafana の
  Explore で 7 日以内の期間を指定して探す。Tempo が持つのは 30 日分(上の表)。#831 の後に受けた trace は、
  それを過ぎると残らない。#831 より前の trace は、保管の file から読み戻せる。
- 既定の表示期間は dashboard ごとに違う。「AI agents (Codex)」と「AI agents (Claude Code)」は 24 時間、「session ごと」は
  7 日、「token の消費」「生産」「消費と生産の比」「使い方の内訳」の 4 つは今日を含む 30 日(`now-29d/d` から)。
- 実効の値の確かめ方(container の中から):

  ```sh
  docker exec otel-lgtm curl -s http://127.0.0.1:3100/config | grep -E '^\s+max_query_length:'
  docker exec otel-lgtm curl -s http://127.0.0.1:3200/status/config | grep -E '^\s+max_duration:'
  ```

  Tempo は `max_duration` を 2 行出す。`168h0m0s` が検索の上限で、`24h0m0s` は TraceQL の metric の問い合わせの上限。

### 容量

docker の data は VM の別の disk(`/var/lib/docker`、30GB)にある。この disk は、default の context を使うほかの project の
image とも共有する。量は使い方で大きく変わるので、見込みではなく、測った値と確かめる command を書く(#748)。

| 何の量か | 2026-12-23 の実測 | 確かめる command |
|---|---|---|
| VM の docker の disk | 14GB / 30GB(50%) | `colima ssh -- df -h /var/lib/docker` |
| image・container・volume の内訳 | image 8.3GB、volume 6.3GB | `docker --context colima system df` |
| backend の volume | 5.7GB(Tempo 3.3GB、Prometheus 1.5GB、Grafana 0.6GB、Pyroscope と Loki が 0.1GB ずつ) | `docker --context colima exec otel-lgtm sh -c 'du -sm /data/*'` |
| host の保管の file(#831 より前で、trace を含む) | 4.4GB | `find ~/.local/share/otel-lgtm/archive -type f -exec stat -f %z {} + \| awk '{s += $1} END {printf "%.1f GB\n", s / 1e9}'` |
| そのうち、直近 30 日に書いた file | 3.8GB(1 日に約 130MB) | 上の command の `-type f` の後に `-mtime -30` を足す |

- 保管の file は host の disk にある。期間は 1 年のままにする(2026-12-23 に決定)。この日の使い方では、trace を含めて
  1 年で約 46GB になる見込みだった。その翌週に 1 週間で約 1.78GB(trace 1.48GB、log 0.20GB、metric 0.09GB)増え、同じ量が
  続けば約 90GB になるため、trace の保管をやめた(2026-12-28 に決定、#831)。log と metric だけなら、同じ使い方で 1 年に
  約 15GB の見込み。
- #831 より前の trace の file は、2026-12-30 に zstd の 78 個で 5.2GB あった。Collector はもう消さないので、人が消すまで残る
  (下の「生データの保管と読み戻し」)。
- Tempo と Prometheus は 30 日で消えるので、使い方が同じなら、上の量で頭打ちになる。
- VM の disk が埋まると、Loki・Tempo・Prometheus の書き込みと、同じ VM を使うほかの project の docker の作業が失敗する。
  2026-12-23 の朝は 94% だった。主な原因は、ほかの project の build が残したタグの無い image だった。
- doctor が使用率を見る。85% から warn、95% から次の手順に出す。
- 空けるときは、`docker --context colima system df` で内訳を見て、`docker --context colima image prune` でタグの無い、使われて
  いない image を消す(今の context が別の VM のことがあるので、context を名指しする)。それでも
  足りなければ、`colima stop` の後に `colima start --disk <GB>` で大きくする(増やすことしかできない)。

## 生データの保管と読み戻し

いずれ別の server を立てて収集し直すときのために、Collector が受け取った log と metric を、host の
`~/.local/share/otel-lgtm/archive/` に書く(#517)。backend の volume や VM を作り直しても残る。

- 書くのは image の Collector に重ねた 2 つの pipeline(`metrics/archive`・`logs/archive`)。receiver は
  `otlp` だけ。metric は processor を通さないので、送られたままの形になる。log は上の「tool の中身を落とす」の処理だけを
  通る。image の既存の pipeline は、`logs` と `traces` の processor の list のほかは触れず、名前の違う pipeline を足す
  (Collector の設定の重ね方では、list は置き換わり、map は足される)。
- trace は、どの tool が送ったものも保管しない(#831)。保管の量の 8 割を超えていて(上の「容量」)、すべて Codex のもの
  だった。直近の 30 日は Tempo にあり、dashboard の panel が読むのは 7 日まで。#831 の後に受けた trace は、
  30 日を過ぎると読み戻せない。#831 より前の trace は、残っている file から読み戻せる(下の「読み戻すとき」)。
  Codex の分だけを `service.name` で除く形にはしない。ほかに trace を送る tool が無く、何も書かない pipeline が残るだけに
  なるため。残したい trace が出てきたら、そのときに pipeline を足す。
- file は signal ごとに `metrics.jsonl.zst`・`logs.jsonl.zst`。中身は改行区切りの OTLP JSON(1 行が
  1 回の export)を、標準の zstd で圧縮したもの(#527)。`zstd -d` で元の改行区切りの JSON に戻る。
  - `zstd` の command は catalog(`.chezmoidata/packages.yaml`)にあり、`scripts/install-packages.sh` で入れる(#536)。
  - 圧縮を入れたのは、Codex の trace が多かったため。圧縮しないと 1 日に約 100MB 増え、1 年で約 36GB になる見込みだった
    (2026-11-11〜13 の観測。量の 8 割は `handle_responses`・`receiving`・`append_items` などの内部の span)。trace を
    外した後も、log と metric のために続ける。
  - 標準の zstd で書くには、Collector の feature gate `exporter.file.nativeCompression`(Alpha、既定は off)が要る。
    compose の `OTELCOL_EXTRA_ARGS` で渡す。gate が無いと、`compression: zstd` は batch ごとに圧縮して長さを前に付ける
    独自の形で書き、`zstd -d` でも読めない(upstream の README)。
  - gate があると、batch ごとに 1 つの zstd の frame を書く。今書いている file もいつでも展開でき、Collector が
    再起動した後は同じ file に足していく(この image の Collector で実測)。
  - gate は compose が container を作るときにだけ渡る。gate の無い container が zstd の保管の設定を読むと、読めない
    形で `*.jsonl.zst` を書き始める。その file は、gate のある container に作り直しても直らない(Codex review、PR #529)。
    保管の設定を変える apply は、下の「保管の設定を変えるとき」の順で行う。

保管の設定を変えるとき(#527 の移行を含む)は、先に container を止めてから apply し、作り直す:

```sh
docker-compose -f ~/.config/otel-lgtm/compose.yaml stop
chezmoi apply ~/.config/otel-lgtm
docker-compose -f ~/.config/otel-lgtm/compose.yaml up -d --force-recreate
```

- 止めた container は、`restart: unless-stopped` でも docker の daemon と一緒には戻らない。そのため、apply から作り直し
  までの間に再起動が入っても、古い container が新しい保管の設定を読むことはない。
- `--force-recreate` を付けるのは、保管の設定の中身だけが変わったときに、`up -d` が container を作り直さないため
  (bind の元の file の中身は、compose の定義の変更にならない)。
- doctor は、container の環境変数を定義と比べる。さらに zstd の file の先頭の 4 byte を読み、zstd の frame の magic で
  始まらない file を action にする(gate なしで書き始めた file は、先頭が長さの前置きになる)。

読めない形の file があると doctor が出したときは、container を止め、その file を別の directory に移してから起動する。
Collector は、log と metric を新しい file に書き始める(doctor の action の手順と同じ)。trace は保管しないので、
移したのが trace の file だけなら、新しい file はできない(#831)。

```sh
docker-compose -f ~/.config/otel-lgtm/compose.yaml stop
mkdir -p ~/.local/share/otel-lgtm/archive/unreadable
mv -i <doctor が挙げた file> ~/.local/share/otel-lgtm/archive/unreadable/
docker-compose -f ~/.config/otel-lgtm/compose.yaml up -d
```

- 移した file は消さずに残す。gate なしで書いた部分は「4 byte の長さ(big endian)と、batch ごとの zstd の frame」の
  列(upstream の README の、gate が off のときの形)。gate のある container に作り直した後に同じ file へ足された部分は、
  前置きの無い標準の zstd の frame の列になる。1 つの file に両方が混ざりうる(Codex review、PR #529)。
- 読み戻すには、位置ごとに次の 4 byte を見て分ける処理を書く。zstd の frame の magic(`28 b5 2f fd`)なら前置きの無い
  frame で、frame を 1 つ展開して読んだ分だけ進む。それ以外なら長さの前置きで、その長さの frame を 1 つ展開する
  (前置きが magic と同じ値になるのは長さが約 680MB のときで、64MB で回す設定では起きない)。
  `zstd -d` は前置きを frame として読めないので、そのままでは使えない。
- `unreadable/` の下は、Collector も doctor も見ない。期間では消えないので、要らなくなったら人が消す。

- 64MB(圧縮した後の大きさ。この image の Collector で実測)を超えると、`<名前>.jsonl-<UTC の時刻>-size.zst` に
  回して新しい file に書く。**回した file は 1 年残す**(#520):
  - `max_days: 365` で、回した log と metric の file を、名前の時刻(回した時刻)から 365 日で消す(この image の Collector で実測:
    `max_days: 1` の設定に 2 年前の時刻の名前の file を置くと、次に回したときに消え、新しく回った file は残った。
    #527 で、zstd の名前の file でも同じく消えることを確かめた)。
  - file の中の最も古い data は、1 年より少し古いことがある(回すまでの間の data が 1 つの file に入るため)。
  - 今書いている file は、期間では消えない。64MB に達するまで回らないので、量が少ないと 1 年より長く残る。
  - 残す数(`max_backups`)は 0 にした。0 は回した file を全部残す(実測、#517: 1MB で回す設定で、0 は回した 7 つを
    全部残し、1 は最新の 1 つだけを残した。upstream の README には 0 の意味が書かれていない)。0 以外の数は、期間より
    先に古いものを消す。
- 容量の目安: 圧縮する前の量は、短い `codex exec` の 1 回で約 1.1MB(trace が約 0.88MB、metric が約 0.18MB、log が
  約 0.03MB。2026-11-11 の実測。trace は #831 の後は保管しない)。skill が起動した review(effort が xhigh)の 1 回では、数分で約 8MB になった
  (ほとんどが trace)。zstd では、回した traces の file 1 つ(66.9MB)が 3.1MB になった(約 21 分の 1。#527 で、この
  image の Collector に同じ data を送って実測)。圧縮した後の実測は、上の「保存期間」の「容量」にある。大きさと最後に
  書いた時刻は doctor が出す。
- Collector の自分の metric(`prometheus/collector` の scrape)は入らない。agent から届いたものだけ。

#831 より前の trace の file(`traces.jsonl.zst` と、回した `traces.jsonl-<UTC の時刻>-size.zst`)は、そのまま残る。期間で
消すのは、その file を書く exporter だけなので、外した後は 365 日を過ぎても消えない(この image の Collector で実測、
2026-12-30: 名前の時刻を 2 年前にした file を置いて log を回すと、log の file は消え、trace の file は残った。外す前の
設定では、どちらも消えた)。doctor は、その数を分けて出す。要らなくなったら、`traces` で始まる file を人が消す。

#527 より前の file(`*.jsonl` と、回した `<名前>-<UTC の時刻>-size.jsonl`)は、圧縮しないまま残る。今の設定の名前と
合わないので、Collector は期間でも消さない。doctor は、その数を分けて出す。

- 小さくするなら、container を作り直した後(doctor が「environment matches」を出し、`*.jsonl` に書かれなくなった後)に
  gzip にする。読み戻しの `otlpjsonfile` receiver は gzip を読める(`compression: gzip`)。

  ```sh
  cd ~/.local/share/otel-lgtm/archive && gzip -- *.jsonl
  ```

- gzip にした file(`*.jsonl.gz`)も期間では消えない。要らなくなったら人が消す。

読み戻すとき(別の server の backend へ):

- 保管に残るのは、log と metric の、おおむね直近の 1 年分。回した file は、名前の時刻(回した時刻)から 365 日で消える。
  今書いている file と、回した file の中の古い data は、それより少し長く残る(上の注意)。trace は #831 より前の file だけが
  あり、期間では消えない(上のとおり)。backend の data は、Loki が 1 年、
  Prometheus と Tempo が 30 日で消える(上の「保存期間」)。
- `otlpjsonfile` receiver(opentelemetry-collector-contrib)が、改行区切りの OTLP JSON を読める(upstream の README)。
  signal ごとに receiver を分け、file を `include` で指す。この image の Collector の build にも `otlp_json_file` の名前で
  入っている(#517 の時点では名前の下線を見落として「無い」としていた。2026-11-11 に訂正)。この build(0.164.0)では
  `otlpjsonfile` は古い別名で、使うと Collector が警告を出す(#569)。設定には `otlp_json_file` と書く。`start_at` の
  既定は `end`(file の末尾から読む)なので、`beginning` にする。
- この receiver が読める圧縮は gzip だけで、zstd は読めない(upstream の README)。`*.zst` は、先に `zstd -d` で展開して
  から読ませる(#527 で、この image の Collector が書いた file を展開し、送った行と span がすべて戻ることを確かめた)。
  #527 より前の `*.jsonl` はそのまま、`*.jsonl.gz` は `compression: gzip` で読める。
- 元の時刻のまま送られるので、読み戻す先の backend が古い時刻を受け付けるか(Prometheus の
  `out_of_order_time_window` など)を確かめる。
- metric は Codex が送った delta のまま保管している。読み戻す先が delta を受け付けないときは、そちらで変換する。
- log は、保管の file のある Mac の上で、上の「tool の中身を落とす」と同じ処理を通してから外へ出す(#569)。#564 より
  前の file には、tool の中身がそのまま入っているため。処理する前の file を別の server に渡すと、そこで処理しても中身は
  もう渡っている。手元で読み戻し用の Collector(使い捨ての container でよい)を動かし、その logs の pipeline に、
  `archive.yaml` の `transform/agent-tool-content` の block をそのまま写して入れる。その Collector から送り先へ export
  するか、`file` exporter に書いた処理の後の file だけを送る。印もそこで付くので、読み戻した先の dashboard は印だけで
  数えられる。#564 の後の file に通しても、落とす項目がもう無いので変わらない。外へ出す前に、一度 `file` exporter に
  書いて、上の「落とすもの」の表の項目が残っていないことを確かめる。
- #831 より前の trace の file も同じく、手元で上の「trace の path を落とす」と同じ処理を通してから外へ出す(#571)。
  #571 より前の file には、span の `cwd` が入っている。読み戻し用の Collector の traces の pipeline に、`archive.yaml` の
  `transform/agent-trace-paths` の block をそのまま写して入れ、外へ出す前に `cwd` が残っていないことを確かめる。metric は、
  どちらの処理の対象でもない。

  ```yaml
  receivers:
    otlp_json_file/logs:
      include: [<zstd -d で展開した logs の file>]
      start_at: beginning
    otlp_json_file/traces:
      include: [<zstd -d で展開した traces の file>]
      start_at: beginning
  processors:
    transform/agent-tool-content: # archive.yaml の同じ名前の block を写す
    transform/agent-trace-paths: # 同じく
  service:
    pipelines:
      logs:
        receivers: [otlp_json_file/logs]
        processors: [transform/agent-tool-content]
        exporters: [<送り先の exporter>]
      traces:
        receivers: [otlp_json_file/traces]
        processors: [transform/agent-trace-paths]
        exporters: [<送り先の exporter>]
  ```

  確かめたこと(2026-11-21、0.39.0 の Collector で)。上の「tool の中身を落とす」の確かめ方と同じ模した event を、
  #564 より前の形(中身あり)で 1 行の file にした。network の無い使い捨ての container で、`otlp_json_file` から
  この処理を通して `file` exporter に書いた。11 件のどれにも canary が無く、印が付き、落とさない項目が残った。
  `start_at` を外すと、file は 1 行も読まれなかった。trace も、上の「trace の path を落とす」の模した span を `cwd`
  入りの 1 行の file にし、上の例の形で通した(#571)。`cwd` だけが消え、ほかの attribute と span の event が残った。
  receiver は、読んだ file の名前(path は含まない)を `log.file.name` として、log と span のどの record にも足した。

保管の file には、Loki と同じ中身が入る(account の email などの attribute。#564 より前の file には tool の中身も、
#571 より前の trace の file には `cwd` も)。
directory は 0700 にし、file のままでは外へ出さない(読み戻すときも、上の処理を通した後のものだけを出す)。

## image の更新

1. 版を選ぶ。公開から 7 日以上たったものにする(npm の `min-release-age` と同じ待ち。
   [supply-chain-npm](supply-chain-npm.md))。
2. その版の digest を registry で確かめ、attestation を検証する。

   ```sh
   gh attestation verify --repo grafana/docker-otel-lgtm \
     oci://docker.io/grafana/otel-lgtm@sha256:<digest> \
     --signer-workflow grafana/shared-workflows/.github/workflows/sign-and-attest.yml
   ```

   通れば、その digest が upstream の repository の workflow で作られたものと分かる(0.39.0 で確認。digest を
   変えると失敗する)。依存先の中身の安全を示すものではない。
3. 新しい image の Collector が保管の設定を受け付けるかを確かめる(`otlp` receiver の名前と、`file` exporter・
   `transform` processor が在ること、zstd の gate が在ること)。image の設定の `service.pipelines.logs` と
   `service.pipelines.traces` が同じ名前で、どちらも processor が `[batch]` だけであることも見る(`docker run --rm
   --entrypoint cat grafana/otel-lgtm@sha256:<digest> /otel-lgtm/otelcol-config.yaml`)。違っていたら、保管の設定の
   `logs` と `traces` の list を image に合わせる。上の「tool の中身を落とす」と「trace の path を落とす」の確かめ方で、
   canary が Loki・Tempo と保管に残らないことと、保管に trace の file ができないことを確かめる。

   ```sh
   docker run --rm -i --entrypoint sh grafana/otel-lgtm@sha256:<digest> -c \
     'cat > /tmp/a.yaml && cd /otel-lgtm && ./otelcol-contrib/otelcol-contrib validate \
        --feature-gates service.profilesSupport --feature-gates=exporter.file.nativeCompression \
        --config=file:./otelcol-config.yaml --config=file:/tmp/a.yaml' < ~/.config/otel-lgtm/otelcol/archive.yaml
   docker run --rm --entrypoint /otel-lgtm/otelcol-contrib/otelcol-contrib grafana/otel-lgtm@sha256:<digest> \
     featuregate | grep exporter.file.nativeCompression
   ```

   `--feature-gates service.profilesSupport` は、image の設定にある profiles の pipeline のために要る(image の
   `run-otelcol.sh` も付けて起動する。付けないと validate がその pipeline で止まる)。
   `exporter.file.nativeCompression` は Alpha の gate(0.164.0 で確認)。無い gate を渡すと、Collector は
   `no such feature gate` で起動しない(0.164.0 で確認)。gate が無くなっていたら、upstream の README で、標準の zstd で
   書く方法がどう変わったかを確かめてから、compose と保管の設定を合わせて更新する。

4. 新しい image の Prometheus・Loki・Tempo が保持の指定を受け付けるかを確かめる(上の「保存期間」の command を、
   使い捨ての container で実行する。Prometheus の flag は DEPRECATED なので、残っているかを見る)。
5. `private_dot_config/otel-lgtm/compose.yaml` の版と digest、`scripts/test-otel-backend.sh` の pin を、同じ PR で
   変える。
6. merge の後、`chezmoi apply` してから `docker-compose -f ~/.config/otel-lgtm/compose.yaml up -d` を実行する
   (container が新しい image で作り直される。volume と保管の file は残る)。

設定の file(保管の設定・provider)を変えたときは、`docker-compose -f ~/.config/otel-lgtm/compose.yaml up -d
--force-recreate` で作り直す。どちらも container の起動のときにだけ読まれ、中身の変更は定義の変更ではないので、`up -d` だけでは
作り直されない。保管の設定を変えるときは、apply の前に container を止める(上の「保管の設定を変えるとき」)。dashboard の JSON は
作り直さなくても読み直される。

`restart` でも新しい中身になる。2026-12-27 に使い捨ての container で測ったところ、bind した file を rename で置き換えると、動いている
container からその file は見えなくなり、`docker restart` でも、`docker stop` と `docker start` でも、新しい中身が見えた。測ったのは
この 3 つで、`chezmoi apply` と `up -d --force-recreate` を通した確認ではない。手順を作り直しにしているのは、定義の変更も一緒に
反映されるため。

## data

- backend の data は named volume `otel-lgtm_data`(VM の disk の中)。container や VM を再起動しても残る。
- 消すとき: `docker-compose -f ~/.config/otel-lgtm/compose.yaml down -v`(container と volume を消す)。VM ごと
  消すなら `colima delete`。**どちらも保管の file には触れない**(host にあるため)。保管の file は、回した log と
  metric の zstd の file が 365 日で消える(上の「生データの保管と読み戻し」)ほかは、`~/.local/share/otel-lgtm/archive/` を
  人が消すときだけ消える。#831 より前の trace の file と、#527 より前の file も、人が消すまで残る。
- 保管の log と metric の file と Loki は 1 年、Prometheus と Tempo は 30 日で消える(上の「保存期間」。保管は回した file の
  単位で、今書いている file は期間では消えない)。今の量は上の「保存期間」の「容量」。
- telemetry には tool の出力の抜粋が入りうる(agent-tools#652)。data は手元に留め、外へは送らない。外部の
  backend への転送と項目の絞り込みは、この module の範囲外。

## profile

- **personal のみ列挙**。work には配布しない(2026-11-11 に決定)。個人の machine の間でだけ、agent の telemetry の
  送り先と方式をそろえる(どの agent も手元の Collector の `127.0.0.1:4318` へ OTLP/HTTP で送る)。work と共通にする
  ための capability などは作らない。
- module 列挙だけで gate する(capability は無い。herdr-config と同型)。managed-by の見出しを持つので(dashboard の
  JSON は description に持つ)、profile 切替で非 active になった残置は doctor の managed-path orphan scan が拾う。

## doctor

「otel backend」section(report-only)。module が active な profile で、まず compose file の presence を見る。無ければ
action(`chezmoi apply` の手順)で、ほかは 53 番の転送だけを見る。managed file の drift は managed drift section が
出す。

compose file があるときは、実行時の状態と保管の directory を**読むだけ**で確かめる(何も起動せず、何も変えない)。
使う command は `docker ps`・`docker inspect`(image と port、環境変数、起動の時刻の 3 回)・`colima ssh -- mount`・
`colima ssh -- df`・`lsof` で、どれも期限付き(`bounded_probe`)。

| 見ること | 結果 |
| --- | --- |
| docker が PATH にあるか | 無ければ「未確認」の item(catalog の section が未導入を出す) |
| docker が daemon に届くか | 届かなければ action(保管の directory を作って `chmod 700` し、2 つの mount で `colima start`)で、container と VM の確認はしない。default の VM がまだ無ければ、上の「初回の手順」を案内する(#817)。期限内に答えなければ「未確認」の warn |
| container があり、running か | 無い・止まっているなら action(`docker-compose -f <file> up -d`)。image と port は見ないが、VM の mount と常駐の登録は続けて見る |
| container の image が、定義の固定と同じか | 違えば action(managed file が進んだ後に作り直していない、など) |
| container の環境変数に、定義の `environment` がすべて同じ値であるか(#527) | 違う・無い変数があれば、その名前だけを並べた action(`up -d`。値は出さない)。`OTELCOL_EXTRA_ARGS` が違うときは、保管が読めない形になりうることも書く。image の持つほかの変数はあってよい。答えが取れない、または定義の `environment` が 1 行の文字列の map でなければ「未確認」 |
| 起動のときに読む設定の file(保管の設定・provider)が、container の起動より前のものか(#817) | file の更新時刻を起動の時刻と、秒の単位で比べる。起動より新しければ、その名前を並べた action(`up -d --force-recreate`)。同じ秒なら前後が分からないので「未確認」。dashboard の directory は、動いている間に読み直されるので見ない。どちらかの時刻を読めないとき、file の場所に regular file が無い(symlink を含む)ときも「未確認」 |
| 公開した port が、すべて `127.0.0.1` か | 1 つでも違えば action(`0.0.0.0`・空の address・IPv6 の any)。公開が 0 なら warn。port の JSON は、strict な 1 つの object と読めたときだけ使う(下の注) |
| VM の host の share が、上の 2 つだけか | 2 つだけで設定が `ro`、保管が `rw` なら ok。ほかの share、設定が `rw`、保管が `ro`、2 つのどちらかが無い、のどれかなら、それを全部並べた 1 つの action(`colima stop` の後、保管の directory を作って `chmod 700` し、2 つの mount で起動し直す。`colima start --mount` は VM の mount を指定どおりに置き換えるので、どれもこの手順で直る)。share の行で形が読めないものがあれば「未確認」 |
| VM の docker の disk の使用率(#748) | 85% 未満なら ok、85% から warn、95% から action(内訳を見る手順と、タグの無い image を消す手順。doctor は何も消さない)。mount の問い合わせに答えが無かったときは、同じ `colima ssh` を待ち直さず「未確認」。df の答えが 1024 byte 単位の見出しと 1 行でなければ「未確認」 |
| Colima の VM が 53 番を host に転送していないか(#676) | `lsof` で host の TCP の待ち受けを読む。`limactl` が 53 番で待ち受けていれば、VM を名指しして起動し直す action(上の「Colima の動き」)。VM が 1 つも無ければ `lsof` を実行せずに item。VM の directory を一覧できない、`lsof` の答えが取れないときは「未確認」 |
| Colima が login の常駐に登録されているか | どちらでも中立の item(常時起動にするかは選べる) |
| 保管の directory | 無ければ action(`mkdir` と `chmod 700`)、0700 でなければ action(`chmod 700`)。一覧できなければ「未確認」。file が無ければ item、あれば数・大きさ・最後に書いた時刻の item(`du` が失敗したら大きさは「未確認」)。数えるのは `*.jsonl.zst`(回した `*.jsonl-*.zst` も)と、#527 より前の `*.jsonl`・`*.jsonl.gz`。#527 より前の file と、#831 より前の trace の file(zstd)は、その数を分けて出す(期間では消えないため)。zstd の file は先頭の 4 byte だけを読み(ほかは読まない)、zstd の frame の magic で始まらない file を、名前を並べた action にする(container を止め、`unreadable/` に移し、起動する手順。#529)。4 byte に満たない file は判定しない。読めない file は「未確認」 |

- daemon に届かないときの手順に 2 つの mount と `--ssh-config=false` を付けているのは、VM が無い状態で裸の
  `colima start` を実行すると、既定の動作(`$HOME` の mount と `~/.ssh/config` の書き換え)で新しい VM が作られるため。
  VM が既にあるときは、mount を指定どおりに置き換える(保存された設定と同じなら、その繰り返し)。VM が無いときに初回の手順を
  案内するのは、この手順では VM が既定の大きさになり、disk は後から増やすことしかできないため。VM の有無を読めないときは、
  VM があるときの手順を出す。
- `chmod 700` を `colima start` より先にするのは、container が VM と一緒に戻って(restart policy)、すぐに保管に書き
  始めるため。
- `docker-compose up` を手順に持つ action(container が無い・止まっている、image や環境変数の違い、広い port)は、section の最後に
  まとめて出す。次の手順の一覧は action が出た順に並ぶので、mount と保管の権限を直す手順が先に来る(container の bind は、
  VM の 2 つの mount と 0700 の保管の directory を前提にするため)。理由がいくつあっても、command は最後の action に 1 回だけ出し、
  ほかの action はそれを指す(設定の file が新しいときの `--force-recreate` は、実行するたびに container を作り直し、その間の
  telemetry を受け取れないため)。
- port の JSON は、`scripts/lib-policy.sh` の `strict_json_def` で strict に読む。yq の JSON の reader は comma の欠けを
  受け付け、jq の parser は `NaN`・`01`・`+1` を数値として受け付けるので、そのままでは使わない。
- 答えが取れない・読めないとき(command の失敗、期限切れ、1 つの JSON の object と読めない出力、形の読めない share の
  行、一覧できない directory)は「未確認」と書き、ok にはしない。
- VM の mount は、Colima の設定 file ではなく VM の mount の一覧(`virtiofs`・`9p`・`fuse.sshfs` の行)で見る。

## 残る risk

- loopback の port には、同じ Mac の process と browser から届く。Grafana は認証なしで、Admin の権限で応える。
- docker の socket は、使える process にとって強い権限になる。VM に mount する host の directory を 2 つ(設定は
  読み取りだけ、保管だけ書き込み可)に限ることで、影響を狭めている。doctor がこの mount の形を確かめる。
- 保管の file と Loki は 1 年残すので、それまでは容量が増え続ける。保管の file の量は、上の「保存期間」の
  「容量」にある。上の「保存期間」の表の理由に書いた signal ごとの量は、2026-11-10〜14 の使い方からの推定で、
  今はその数倍ある。
- Prometheus と Tempo は 30 日で消える。30 日より前の metric を Grafana で見るには、保管の file から別の backend へ
  読み戻す。30 日より前の trace は、#831 の後に受けた分がどこにも残らない。
- 保管の zstd は Alpha の feature gate に頼る。image を更新するときに gate の有無を確かめる(上の「image の更新」)。
- 「保管の設定を変えるとき」の順を守らないと、gate の無い container が新しい保管の設定を読み、`zstd -d` で読めない形で
  書きうる。doctor は環境変数の違いと、magic で始まらない zstd の file を action にするが、防ぎはしない。直すときは
  file を移す(上の手順)。
- doctor の magic の確認は、file の先頭だけを見る。gate のある Collector が書き始めた file に、後から gate の無い
  Collector が足した場合は見つけられない(この repo の定義から作った container では、gate と保管の設定が揃って
  変わるので、手順を守れば起きない)。
- 1 年を過ぎると、Loki の log も、保管の log と metric も消えていく(保管は回した file の単位で、今書いている file は期間
  では消えない)。将来の server へ読み戻せるのは、log と metric の、おおむね直近の 1 年分。
- tool の中身は、attribute の名前で選んで落とす(上の「tool の中身を落とす」)。Claude Code や Codex が別の名前で中身を
  送り始めたら、足すまでは残る。版を上げたときに、保管の file の tool の event の attribute の名前を見直す。trace の
  path も同じく `cwd` の名前で選ぶ(上の「trace の path を落とす」)。trace は保管しないので、版を上げたときに、Tempo に
  ある直近の trace の attribute を、値を出さずに数えて見直す。
- #564 より前に受けた tool の中身は、Loki と保管に残り、1 年かけて消える。早くは消さないと決めた(#569)。保管の file を
  読み戻すときに、手元で処理を通す前の file や data を外へ出すと、中身が送り先に出る(上の「読み戻すとき」)。早く
  消すには、保管の file と Loki の data を消すしかない(この repo の手順は持たない)。
- #571 より前に受けた trace の `cwd` は、保管の trace の file に残る。この file は期間では消えないので(#831)、消すには人が
  file を消す。読み戻すときの扱いは上の項と同じ。
- 中身を落とす処理は手元の Collector にしか無い。外部の server へ移すときは、送り先を手元の Collector のままにして、
  そこから転送する。Claude Code の送り先を `127.0.0.1` でない host に書き換えると、template は `OTEL_LOG_TOOL_DETAILS` を
  出さなくなる。中身は出ないが、commit と PR の数の印も付かない([claude-settings](claude-settings.md) の telemetry。#573)。
- image は 3.6GB あり、production 向けではない。
- catalog は profile で分かれていない。work の doctor では、この基盤の 3 つの道具が無いことは、未導入の件数に入るだけで
  警告にならない([policy-model](policy-model.md) の software catalog)。

## 検証

`scripts/test-otel-backend.sh`: personal で設定の 3 つの file(compose、保管の設定、dashboard の provider)と、一覧の dashboard の
すべて(今は 7 つ)が apply され work ではされない(work が持つ自前の file は
byte 単位で不変)、managed-by の見出し(dashboard は description)、compose file が YAML として parse でき定義が pin
どおり。pin とは別に、定義が守る性質も確かめる: image が版と digest の両方で固定、すべての port が `127.0.0.1`
だけ、host の path は許可した bind だけ(compose の directory の下を読み取りだけで、保管の directory を `/archive` に
書き込み可で、どれも `create_host_path: false`)、named volume の宣言の中身が空、Prometheus が delta の metric を
変換する指定、Loki が 1 年・Prometheus と Tempo が 30 日残す指定と Pyroscope が自分の profile を送らない指定(引数ごとに完全一致)、Collector が zstd の gate を有効にして
bind した保管の設定を読む指定、権限を広げる key(`privileged`・`network_mode` など)が無い、restart policy。保管の設定は、名前が `*/archive` の pipeline を log と metric に 1 つずつ足し、`otlp` から
file に書く(metric は processor なし、log は tool の中身を落とす処理だけを通す)。trace を保管する pipeline と exporter は
無い(#831)。image の
`logs` と `traces` の pipeline に置くのは processor の list(それぞれの処理と `batch`)だけ。処理の statement は順番
どおりに固定する。file は `/archive` の下の
zstd の JSON(`*.jsonl.zst`、`compression: zstd`)、`max_days` が 365、`max_backups` が 0。dashboard の問い合わせが
`tool_input` を読むのは、印と組にした commit と PR の 3 つの数え方だけで、`tool_parameters` と `arguments` は読まない。provider は
bind した dashboard の directory を指し、UI での変更を拒む。dashboard は strict な JSON の object で、uid が決まっていて、
どの datasource の参照も `loki`・`prometheus`・`tempo` の uid を持つ object(名前の文字列は不合格)。保管の bind は
ちょうど 1 つ。mode が file 0644 / directory 0755。container runtime とは
通信しない。doctor の分岐は `test-doctor.sh`。
