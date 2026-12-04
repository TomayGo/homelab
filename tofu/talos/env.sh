# shellcheck shell=bash
# 使い方: source env.sh （tofu/talos で実行）
export TF_VAR_state_passphrase="$(cat ~/.config/homelab/tofu-state-passphrase)"
