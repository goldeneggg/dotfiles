# 対話的に起動する場合にのみ必要な設定。シェルのオプションの設定。
# すべてのエイリアス・シェル関数・キー割り当て・補完動作の定義・プロンプトなどほぼすべての個人嗜好設定。

#echo "---------- loaded .zshrc"

source ~/.zshrc.oscommon

source ~/.zshrc.vcs
source ~/.zshrc.prompt
source ~/.zshrc.gitpjt
source ~/.zshrc.tmux
source ~/.zshrc.grep
source ~/.zshrc.golang
source ~/.zshrc.ssh
# AIエージェント（Claude Code は子プロセスに CLAUDECODE=1 を設定）のコマンドが alias で挙動を変えないよう読み込まない
[[ -z "${CLAUDECODE}" ]] && source ~/.zshrc.aliases
#source ~/.zshrc.base16

#- using fzf if exists
if [[ -x "$(command -v fzf)" ]]; then
  source ~/.zshrc.fzf
fi

#- 個人のその端末専用のローカルな設定を ~/.personal に配置
if [[ -d ~/.personal ]]; then
  for f in $(ls -d ~/.personal/*); do
    source ${f}
  done
fi
