#!/bin/bash
# HA 踏み台 VM（VMID 110 bastion）の再構築用。全損後に、素の Debian/Ubuntu から bastion の構成まで戻す。
# bastion の上で root として実行する（docs/recovery.md の「bastion の再作成」）。
#
# やること:
#   1. apt で ansible-core と git を入れる（ここまでは Ansible の外）
#   2. このリポジトリを clone（あれば fast-forward で更新）
#   3. playbooks/bastion.yml を自分自身に（-c local）流す。コレクション、IaC のツール、node_exporter、pvectl、自動アラートトリアージ
#      （資格情報と timer の enable は手作業。docs/manual-ops.md）はここで入る
#      再作成直後は PVE へ ssh できない（bastion の鍵が authorized_keys にない。ホスト鍵も未確認）ので、pvectl は
#      -e pvectl_offcluster_sync=false でバイナリと offcluster.yaml だけを置く。CA と known_hosts は、鍵とホスト鍵を登録したあとで
#      ansible-playbook playbooks/bastion.yml -c local --tags pvectl を流して取る（docs/recovery.md）
#
# 環境変数（省略可）: REPO_URL、HOMELAB_DIR（既定 /opt/homelab）、HOMELAB_BRANCH（既定 main）
# 引数はそのまま ansible-playbook に渡す（例: --check --diff）。-e pvectl_offcluster_sync=true を渡せば、あとの引数が優先される
set -euo pipefail

repo_url="${REPO_URL:-https://github.com/TomayGo/homelab.git}"
dest="${HOMELAB_DIR:-/opt/homelab}"
branch="${HOMELAB_BRANCH:-main}"

if [ "$(id -u)" -ne 0 ]; then
  echo "root で実行してください。" >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends ansible-core git ca-certificates

if [ -d "$dest/.git" ]; then
  git -C "$dest" fetch origin "$branch"
  git -C "$dest" checkout "$branch"
  git -C "$dest" merge --ff-only "origin/$branch"
else
  git clone --branch "$branch" "$repo_url" "$dest"
fi

cd "$dest/ansible"
# community.sops はこのあとで入るので、最初の実行では vars プラグインを host_group_vars だけにする
# （bastion.yml は暗号化した変数を使わない）。-i 'bastion,' はインラインの inventory で、hosts.yml を読まない
ANSIBLE_VARS_ENABLED=host_group_vars \
  ansible-playbook -c local -i 'bastion,' -e pvectl_offcluster_sync=false playbooks/bastion.yml "$@"
