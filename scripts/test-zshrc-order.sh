#!/usr/bin/env bash
set -euo pipefail

# dot_zshenv / dot_zshrc の PATH の順序と読込順の test (#333 F39)。managed file を
# そのまま、fixture の HOME・fake の mise・fixture の HOMEBREW_PREFIX を持つ隔離 zsh
# (`zsh -f`、`env -i`) で対話 login shell の起動順 (~/.zshenv → brew shellenv →
# ~/.zshrc) どおりに source し、各時点で claude が PATH のどこに解決するか (`whence -p`。
# ~/.zshrc は claude を起動場所の guard の関数で包むので (#491)、`command -v` は関数の名前を返す。
# 関数は `command claude` で PATH の claude を起動するので、見るのは PATH の解決先) と、
# ~/.zshrc の source の順序を order log で確かめる。実 HOME・実 mise・実 brew・
# 実 ~/.zshrc.local には触れない。固定する契約:
#   - ~/.zshenv は ~/.local/bin を mise の shims より前に置く (非対話 shell でも
#     native の claude が shim より勝つ);
#   - ~/.zshenv は E2E_TELEMETRY_DISABLED=1 を export し、子 process に届く (#698);
#   - ~/.zshrc は `mise activate` の後、~/.zshrc.local の前に ~/.local/bin を再前置する
#     (brew shellenv / mise activate が埋めた native の claude を対話 shell でも勝たせる);
#   - ~/.zshrc.local が PATH に足した entry はそれでも勝つ;
#   - ~/.zshrc.local は mise activate の後に読まれ、その後は widget を wrap する plugin
#     (autosuggestions → syntax-highlighting) だけが続く;
#   - ~/.zshrc.local は managed の keybinding (Ctrl-O) より後に読まれ、local の付け替えが
#     source 完了後も残る (PATH の検査と order log だけでは、source を PATH 再前置の直後
#     (alias / bindkey の前) へ動かしても通ってしまう)。
# fake の mise は「activate が PATH の先頭に dir を足す」形だけを模す (実 mise が
# precmd の hook で installs の bin を足す側は hermetic に再現できないので対象外)。
# dot_zprofile は /opt/homebrew の絶対 path を見るので、1.〜6. の driver は source せず
# `brew shellenv` の PATH 前置だけを模す。dot_zprofile 自体は 7. で、/opt/homebrew を
# fixture の相対 path に置き換えた copy を source して確かめる (#384):
#   - fake の brew の shellenv を読んだ後に ~/.zprofile.local を読み、local が勝つ
#     (変数も PATH も)。~/.zprofile.local が無くても壊れずに終わる。
#   - 8.: ~/.zprofile は brew shellenv の後で mise の shims と ~/.local/bin を前置し直し、
#     ~/.zshrc を読まない login shell (`zsh -lc`) でも native の claude と mise の shims が
#     system / Homebrew より先に解決する (#400)。
#   - 9.: 対話の login shell (~/.zshenv → ~/.zprofile → ~/.zshrc) でも、~/.zshrc.local の時点で
#     native の claude、最後は local の entry、node は mise の runtime が先に解決する。
# `zsh -n` は構文しか見ないので、この種の順序の退行は検出できない。

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

zsh_bin="$(command -v zsh || true)"
[[ -n "$zsh_bin" ]] || { fail "zsh is required for the zshrc order tests"; exit 1; }

status=0
fixture="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-zshrc-order.XXXXXX")"
on_suite_exit 'rm -rf "$fixture"'
home="$fixture/home"
brew="$fixture/brew"
mise_bin="$fixture/mise-runtime/bin"
local_bin="$fixture/local-bin"
out="$fixture/out"
mkdir -p "$home/.local/bin" "$home/.local/share/mise/shims" "$brew/bin" "$brew/sbin" \
  "$brew/share/zsh-autosuggestions" "$brew/share/zsh-syntax-highlighting" \
  "$mise_bin" "$local_bin" "$fixture/bin" "$out"

# どの claude が勝つかで PATH の順序を判定する: 候補になる dir すべてに同名の空 script を
# 置く。
for dir in "$home/.local/bin" "$home/.local/share/mise/shims" "$brew/bin" "$mise_bin" "$local_bin"; do
  printf '#!/bin/sh\n' > "$dir/claude"
  chmod +x "$dir/claude"
done

# 隔離 zsh の PATH は fixture/bin だけ: fake の mise と、dot_zshrc の compinit が使う
# touch (dump の mtime 更新) / mv (compdump の書き込み)、子 process から export を見る
# env の symlink。
for tool in touch mv env; do
  tool_path="$(command -v "$tool" || true)"
  [[ -n "$tool_path" ]] || { fail "required tool not found: $tool"; exit 1; }
  ln -s "$tool_path" "$fixture/bin/$tool"
done

# fake mise: activate の呼び出しを order log に残し、PATH の先頭に runtime の bin を足す
# export 文を出す (zsh 側の eval で展開される)。
cat > "$fixture/bin/mise" <<'SH'
#!/bin/sh
[ "$1" = activate ] || exit 1
printf 'mise\n' >> "$ZSHRC_TEST_OUT/order"
printf '%s\n' 'export PATH="$ZSHRC_TEST_MISE_BIN:$PATH"'
SH
chmod +x "$fixture/bin/mise"

# plugin は order log に印を書くだけの stub。
printf 'print -r -- autosuggestions >> "$ZSHRC_TEST_OUT/order"\n' \
  > "$brew/share/zsh-autosuggestions/zsh-autosuggestions.zsh"
printf 'print -r -- syntax-highlighting >> "$ZSHRC_TEST_OUT/order"\n' \
  > "$brew/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh"

# ~/.zshrc.local: 読まれた時点の claude の解決先と Ctrl-O の binding を記録し、自分の
# PATH entry を前置して Ctrl-O を自分の widget に付け替える。
cat > "$home/.zshrc.local" <<'ZSH'
print -r -- local >> "$ZSHRC_TEST_OUT/order"
whence -p claude > "$ZSHRC_TEST_OUT/claude-at-local"
export PATH="$ZSHRC_TEST_LOCAL_BIN:$PATH"
bindkey '^O' > "$ZSHRC_TEST_OUT/ctrl-o-at-local"
_zshrc_test_local_accept_line() { zle accept-line }
zle -N zshrc-test-local-accept-line _zshrc_test_local_accept_line
bindkey '^O' zshrc-test-local-accept-line
ZSH

# driver: 対話 login shell の起動順。値は環境変数で渡し、-c 文字列に path を埋めない。
cat > "$fixture/driver.zsh" <<'ZSH'
source "$ZSHRC_TEST_SOURCE/dot_zshenv"
print -r -- "$PATH" > "$ZSHRC_TEST_OUT/path-after-zshenv"
whence -p claude > "$ZSHRC_TEST_OUT/claude-after-zshenv"
env > "$ZSHRC_TEST_OUT/env-after-zshenv"
export PATH="$HOMEBREW_PREFIX/bin:$HOMEBREW_PREFIX/sbin:$PATH"
whence -p claude > "$ZSHRC_TEST_OUT/claude-before-zshrc"
source "$ZSHRC_TEST_SOURCE/dot_zshrc"
whence -p claude > "$ZSHRC_TEST_OUT/claude-after-zshrc"
print -r -- "$PATH" > "$ZSHRC_TEST_OUT/path-after-zshrc"
bindkey '^O' > "$ZSHRC_TEST_OUT/ctrl-o-after-zshrc"
ZSH

if ! env -i PATH="$fixture/bin" HOME="$home" HOMEBREW_PREFIX="$brew" \
  ZSHRC_TEST_SOURCE="$DOTFILES_ROOT" ZSHRC_TEST_OUT="$out" \
  ZSHRC_TEST_MISE_BIN="$mise_bin" ZSHRC_TEST_LOCAL_BIN="$local_bin" \
  "$zsh_bin" -f "$fixture/driver.zsh" </dev/null >"$fixture/driver.log" 2>&1; then
  cat "$fixture/driver.log" >&2
  fail "the startup driver (zshenv -> brew shellenv -> zshrc) did not complete"
  exit 1
fi

# read_out NAME -> driver が書いた out/NAME の中身 (無ければ <missing>。判定は一致で
# 行うので、書かれなかった file は fail として見える)。
read_out() { cat "$out/$1" 2>/dev/null || printf '<missing>'; }

# 1. 非対話: ~/.zshenv だけで ~/.local/bin が shims より前。shims が PATH に無いと
#    「shims より前」が空振りで成立するので、先に shims が届いたことを確かめる。
path_after_zshenv="$(read_out path-after-zshenv)"
if [[ ":$path_after_zshenv:" != *":$home/.local/share/mise/shims:"* ]]; then
  fail "test failed: .zshenv did not put the mise shims on PATH (the ~/.local/bin ordering check would be vacuous)"
  status=1
elif [[ "$(read_out claude-after-zshenv)" == "$home/.local/bin/claude" ]]; then
  ok "test passed: .zshenv puts ~/.local/bin ahead of the mise shims"
else
  fail "test failed: .zshenv must put ~/.local/bin ahead of the mise shims (got $(read_out claude-after-zshenv))"
  status=1
fi

# 1b. 非対話: ~/.zshenv だけで E2E_TELEMETRY_DISABLED=1 が export され、子 process に
#     届く (#698。e2e の MCP server は起動した agent の env を引き継ぐ)。driver は env -i で
#     起動するので、値は継承ではなく ~/.zshenv から来る。
if grep -Fxq 'E2E_TELEMETRY_DISABLED=1' "$out/env-after-zshenv" 2>/dev/null; then
  ok "test passed: .zshenv exports E2E_TELEMETRY_DISABLED=1 to child processes"
else
  fail "test failed: .zshenv must export E2E_TELEMETRY_DISABLED=1 to child processes"
  status=1
fi

# 2. 対照: brew shellenv の前置で ~/.local/bin が埋もれている (fixture が埋もれを再現
#    していなければ、3. の再前置の検査は空振りになる)。
if [[ "$(read_out claude-before-zshrc)" == "$brew/bin/claude" ]]; then
  ok "test passed: brew shellenv buries ~/.local/bin before .zshrc runs (the fixture reproduces the burial)"
else
  fail "test failed: the fixture must bury ~/.local/bin under the brew bin before .zshrc runs (got $(read_out claude-before-zshrc))"
  status=1
fi

# 3. 対話: mise activate の後・~/.zshrc.local の前に ~/.local/bin が再前置されている。
#    fake mise の前置が PATH に届いていなければ、再前置の検査は空振りになる。
path_after_zshrc="$(read_out path-after-zshrc)"
if [[ ":$path_after_zshrc:" != *":$mise_bin:"* ]]; then
  fail "test failed: the fake mise activation did not reach PATH (the re-prepend check would be vacuous)"
  status=1
elif [[ "$(read_out claude-at-local)" == "$home/.local/bin/claude" ]]; then
  ok "test passed: .zshrc re-asserts ~/.local/bin ahead of mise and brew before ~/.zshrc.local runs"
else
  fail "test failed: ~/.local/bin must be ahead of mise and brew when ~/.zshrc.local runs (got $(read_out claude-at-local))"
  status=1
fi

# 4. ~/.zshrc.local が足した PATH entry はそれでも勝つ (再前置は local の override より前)。
if [[ "$(read_out claude-after-zshrc)" == "$local_bin/claude" ]]; then
  ok "test passed: a PATH entry from ~/.zshrc.local still wins"
else
  fail "test failed: a PATH entry from ~/.zshrc.local must win (got $(read_out claude-after-zshrc))"
  status=1
fi

# 5. 読込順: mise activate → ~/.zshrc.local → autosuggestions → syntax-highlighting (最後)。
want_order="$(printf '%s\n' mise local autosuggestions syntax-highlighting)"
if [[ "$(read_out order)" == "$want_order" ]]; then
  ok "test passed: ~/.zshrc.local is sourced after mise activate and only the widget-wrapping plugins follow, syntax-highlighting last"
else
  printf 'order:\n%s\n' "$(read_out order)" >&2
  fail "test failed: source order must be mise, local, autosuggestions, syntax-highlighting"
  status=1
fi

# 6. ~/.zshrc.local の keybinding の上書きが残る。managed の Ctrl-O (ai-clip-accept-line) が
#    local の読まれた時点でもう bind されていることを先に確かめる (bind されていなければ
#    「上書きが残る」は空振りで成立する)。PATH の検査と order log は、source を PATH 再前置の
#    直後 (alias / bindkey の前) へ動かしても通るので、この検査がその退行を捕まえる。
if [[ "$(read_out ctrl-o-at-local)" != '"^O" ai-clip-accept-line' ]]; then
  fail "test failed: the managed Ctrl-O widget must be bound before ~/.zshrc.local runs (got $(read_out ctrl-o-at-local))"
  status=1
elif [[ "$(read_out ctrl-o-after-zshrc)" == '"^O" zshrc-test-local-accept-line' ]]; then
  ok "test passed: a Ctrl-O rebinding from ~/.zshrc.local survives (local is sourced after the managed keybindings)"
else
  fail "test failed: a Ctrl-O rebinding from ~/.zshrc.local must survive to the end of .zshrc (got $(read_out ctrl-o-after-zshrc))"
  status=1
fi

# 7. dot_zprofile (#384): Homebrew の shellenv を読んだ後に ~/.zprofile.local を読み、
#    local が勝つ。dot_zprofile は /opt/homebrew の絶対 path を見るので、その文字列だけを
#    fixture の相対 path (./opt-homebrew。driver が fixture へ cd する) に置き換えた copy を
#    source する (固定の文字列への置き換えなので、fixture の path の文字に左右されない)。
#    fake の brew は shellenv で目印の変数と PATH の前置を出し、order log に印を書く。
#    対照: ~/.zprofile.local を置かない run では brew の値が残る (local が値を変えている
#    ことと、brew の行に届いていることを確かめる)。
#    ~/.zprofile.local のある HOME では、dot_zprofile が前置し直す ~/.local/bin と mise の
#    shims にも同名の probe を置く (#413)。前置し直しの行を ~/.zprofile.local の後へ動かすと、
#    probe がそちらに解決して fail する。
zp="$fixture/zprofile"
mkdir -p "$zp/opt-homebrew/bin" "$zp/local-bin" "$zp/home-local" "$zp/home-none" "$zp/out-local" "$zp/out-none" \
  "$zp/home-local/.local/bin" "$zp/home-local/.local/share/mise/shims"
cat > "$zp/opt-homebrew/bin/brew" <<'SH'
#!/bin/sh
[ "$1" = shellenv ] || exit 1
printf 'brew\n' >> "$ZPROFILE_TEST_OUT/order"
printf '%s\n' 'export ZPROFILE_TEST_WHO=brew' 'export PATH="$ZPROFILE_TEST_DIR/opt-homebrew/bin:$PATH"'
SH
for dir in "$zp/opt-homebrew/bin" "$zp/local-bin" "$zp/home-local/.local/bin" "$zp/home-local/.local/share/mise/shims"; do
  printf '#!/bin/sh\n' > "$dir/zprofile-probe"
  chmod +x "$dir/zprofile-probe"
done
chmod +x "$zp/opt-homebrew/bin/brew"
cat > "$zp/home-local/.zprofile.local" <<'ZSH'
print -r -- local >> "$ZPROFILE_TEST_OUT/order"
export ZPROFILE_TEST_WHO=local
export PATH="$ZPROFILE_TEST_DIR/local-bin:$PATH"
ZSH
brew_refs="$(grep -c '/opt/homebrew' "$DOTFILES_ROOT/dot_zprofile" || true)"
sed 's|/opt/homebrew|./opt-homebrew|g' "$DOTFILES_ROOT/dot_zprofile" > "$zp/zprofile.zsh"
cat > "$zp/driver.zsh" <<'ZSH'
cd "$ZPROFILE_TEST_DIR" || exit 1
source "$ZPROFILE_TEST_DIR/zprofile.zsh"
print -r -- "${ZPROFILE_TEST_WHO:-<unset>}" > "$ZPROFILE_TEST_OUT/who"
command -v zprofile-probe > "$ZPROFILE_TEST_OUT/probe" || print -r -- '<none>' > "$ZPROFILE_TEST_OUT/probe"
ZSH
# zp_run HOME_DIR OUT_DIR -> 0 when the driver completed
zp_run() {
  env -i PATH="$fixture/bin" HOME="$1" ZPROFILE_TEST_DIR="$zp" ZPROFILE_TEST_OUT="$2" \
    "$zsh_bin" -f "$zp/driver.zsh" </dev/null >"$2/driver.log" 2>&1
}
zp_read() { cat "$1/$2" 2>/dev/null || printf '<missing>'; }
if [[ "$brew_refs" -lt 1 ]]; then
  fail "test failed: dot_zprofile no longer mentions /opt/homebrew (the Homebrew line is gone)"
  status=1
elif ! zp_run "$zp/home-local" "$zp/out-local" || ! zp_run "$zp/home-none" "$zp/out-none"; then
  cat "$zp/out-local/driver.log" "$zp/out-none/driver.log" >&2 2>/dev/null || true
  fail "test failed: sourcing dot_zprofile did not complete"
  status=1
else
  want_local="$(printf '%s\n' brew local)|local|$zp/local-bin/zprofile-probe"
  want_none="brew|brew|$zp/opt-homebrew/bin/zprofile-probe"
  got_local="$(zp_read "$zp/out-local" order)|$(zp_read "$zp/out-local" who)|$(zp_read "$zp/out-local" probe)"
  got_none="$(zp_read "$zp/out-none" order)|$(zp_read "$zp/out-none" who)|$(zp_read "$zp/out-none" probe)"
  if [[ "$got_none" != "$want_none" ]]; then
    fail "test failed: without ~/.zprofile.local, dot_zprofile must read the brew shellenv and keep its values (got $got_none)"
    status=1
  elif [[ "$got_local" == "$want_local" ]]; then
    ok "test passed: dot_zprofile reads the brew shellenv, then ~/.zprofile.local, and the local values win over brew and the re-prepended ~/.local/bin / mise shims (control without local keeps brew's)"
  else
    fail "test failed: dot_zprofile must read brew, then ~/.zprofile.local, with local winning (got $got_local)"
    status=1
  fi
fi

# 8. 非対話の login shell (`zsh -lc`。Codex が command を実行する形) は ~/.zshrc を読まない
#    (#400)。起動順 ~/.zshenv → /etc/zprofile (macOS の path_helper が system の path を
#    先頭に並べ直す) → ~/.zprofile を模し、~/.zprofile の後で native の claude が
#    ~/.local/bin に、mise の shims にだけある command (node) が shims に解決することを
#    確かめる。system の dir と Homebrew の dir にも同名の command を置くので、
#    ~/.zprofile が前置し直さなければ system か Homebrew の方に解決して fail する。
#    path_helper は「system の path を先頭に足す」形だけを模す。
login_home="$zp/home-login"
mkdir -p "$login_home/.local/bin" "$login_home/.local/share/mise/shims" "$zp/system-bin"
for login_cmd in "$login_home/.local/bin/claude" "$login_home/.local/share/mise/shims/claude" \
  "$login_home/.local/share/mise/shims/node" "$zp/opt-homebrew/bin/claude" \
  "$zp/opt-homebrew/bin/node" "$zp/system-bin/node"; do
  printf '#!/bin/sh\n' > "$login_cmd"
  chmod +x "$login_cmd"
done
cat > "$zp/login-driver.zsh" <<'ZSH'
cd "$ZPROFILE_TEST_DIR" || exit 1
source "$ZSHRC_TEST_SOURCE/dot_zshenv"
export PATH="$ZPROFILE_TEST_DIR/system-bin:$PATH"
source "$ZPROFILE_TEST_DIR/zprofile.zsh"
print -r -- "$(whence -p claude)|$(command -v node)" > "$ZPROFILE_TEST_OUT/login"
ZSH
mkdir -p "$zp/out-login"
if ! env -i PATH="$fixture/bin" HOME="$login_home" ZPROFILE_TEST_DIR="$zp" \
  ZPROFILE_TEST_OUT="$zp/out-login" ZSHRC_TEST_SOURCE="$DOTFILES_ROOT" \
  "$zsh_bin" -f "$zp/login-driver.zsh" </dev/null >"$zp/out-login/driver.log" 2>&1; then
  cat "$zp/out-login/driver.log" >&2
  fail "test failed: the login driver (zshenv -> path_helper -> zprofile) did not complete"
  status=1
else
  want_login="$login_home/.local/bin/claude|$login_home/.local/share/mise/shims/node"
  got_login="$(zp_read "$zp/out-login" login)"
  if [[ "$got_login" == "$want_login" ]]; then
    ok "test passed: a login shell that does not read ~/.zshrc resolves the native claude and the mise shims first after ~/.zprofile"
  else
    fail "test failed: after ~/.zprofile, a non-interactive login shell must resolve ~/.local/bin/claude and the mise shims first (got $got_login)"
    status=1
  fi
fi

# 9. 対話の login shell は ~/.zshenv → /etc/zprofile → ~/.zprofile → ~/.zshrc の全部を読む
#    (#400 review)。~/.zprofile の前置し直しが加わっても、~/.zshrc.local の時点で native の
#    claude が勝ち、最後は ~/.zshrc.local の entry が勝ち、mise の runtime (fake の mise
#    activate が前置する dir) が shims・Homebrew・system の node より先に解決する。1.〜6. の
#    HOME (~/.zshrc.local あり) と fake の mise を使い、~/.zprofile は 7. の copy を読む。
printf '#!/bin/sh\n' > "$mise_bin/node"
printf '#!/bin/sh\n' > "$home/.local/share/mise/shims/node"
chmod +x "$mise_bin/node" "$home/.local/share/mise/shims/node"
cat > "$zp/login-i-driver.zsh" <<'ZSH'
cd "$ZPROFILE_TEST_DIR" || exit 1
source "$ZSHRC_TEST_SOURCE/dot_zshenv"
export PATH="$ZPROFILE_TEST_DIR/system-bin:$PATH"
source "$ZPROFILE_TEST_DIR/zprofile.zsh"
source "$ZSHRC_TEST_SOURCE/dot_zshrc"
print -r -- "$(whence -p claude)|$(command -v node)" > "$ZSHRC_TEST_OUT/login-i"
ZSH
login_i_out="$zp/out-login-i"
mkdir -p "$login_i_out"
if ! env -i PATH="$fixture/bin" HOME="$home" HOMEBREW_PREFIX="$brew" ZPROFILE_TEST_DIR="$zp" \
  ZPROFILE_TEST_OUT="$login_i_out" ZSHRC_TEST_SOURCE="$DOTFILES_ROOT" ZSHRC_TEST_OUT="$login_i_out" \
  ZSHRC_TEST_MISE_BIN="$mise_bin" ZSHRC_TEST_LOCAL_BIN="$local_bin" \
  "$zsh_bin" -f "$zp/login-i-driver.zsh" </dev/null >"$login_i_out/driver.log" 2>&1; then
  cat "$login_i_out/driver.log" >&2
  fail "test failed: the interactive login driver (zshenv -> path_helper -> zprofile -> zshrc) did not complete"
  status=1
else
  want_login_i="$home/.local/bin/claude|$local_bin/claude|$mise_bin/node"
  got_login_i="$(zp_read "$login_i_out" claude-at-local)|$(zp_read "$login_i_out" login-i)"
  if [[ "$got_login_i" == "$want_login_i" ]]; then
    ok "test passed: an interactive login shell (zshenv -> zprofile -> zshrc) keeps native claude ahead before ~/.zshrc.local, the local entry last, and the mise runtime ahead of shims / Homebrew / system"
  else
    fail "test failed: an interactive login shell must keep native claude ahead before ~/.zshrc.local, the local entry last, and the mise runtime first (got $got_login_i, want $want_login_i)"
    status=1
  fi
fi

# 診断用: fail があったときだけ driver の出力 (stderr を含む) を見せる。空であることは
# assert しない (zsh の版による compinit の警告で壊れないように)。
if [[ "$status" -ne 0 && -s "$fixture/driver.log" ]]; then
  printf -- '--- driver log ---\n' >&2
  cat "$fixture/driver.log" >&2
fi

if [[ "$status" -eq 0 ]]; then
  ok "zshrc order tests passed"
fi
suite_end "$status"
