# 全損時の復旧手順

手順書9章の具体版。2026-10-09時点の構成をもとにしている。Phase 3〜4のapplyは完了している。Phase 2（R2へのバックアップ）も、2026-10-09に有効にした（`docs/phase2.md`）。

## 必要なもの

- ageの秘密鍵（パスワードマネージャ）→ `~/.config/sops/age/keys.txt`
- OpenTofuのstate暗号化パスフレーズ（パスワードマネージャ）→ `TF_VAR_state_passphrase`
- Googleアカウント（2段階認証手段を含む）と`rclone crypt`のパスフレーズ2種（`ansible/group_vars/pve/gdrive.sops.yaml`をage鍵で復号しても取り出せるが、パスワードマネージャにも独立保管しておく）
- GitHubの認証情報（`TomayGo/homelab`をcloneするため）
- vzdump：Google Driveの`proxmox-vzdump/dump/`（`rclone crypt`で暗号化済み。通常時は各ノードの`local-stage` `/var/lib/vz-stage/dump/`にも直近1世代がある）
  - 定期ジョブ`backup-every3d`で、101、103、106、110、500を3日ごとに取っている（ローカル1世代＋Google Drive 3世代。`docs/manual-ops.md`）。Talos VMは取っていない

## 手順

| 順序 | 作業 | 使うもの |
|---|---|---|
| 1 | PVE 9をインストールし、LANのIP（.79/.80/.81）とホスト名を設定する。Ansibleでネットワーク、FRR、sysctl、USB4メッシュ、exporter、`pve_gdrive_backup`、`pve_fstrim`を適用する。`thunderbolt_net_pad`は`host_vars`で`present`のノードだけに入る（カーネルが新しくて失敗するときは`--skip-tags thunderbolt_net_pad`で先へ進み、`docs/phase5.md`の手順で後から入れる） | `ansible/`（`playbooks/pve.yml`。1台ずつ） |
| 2 | `pvecm create` / `pvecm add`でクラスタを組み、Cephを作り直す。プール`ceph-pool`、`k8s-rbd` | `docs/manual-ops.md` |
| 3 | PVEストレージ`local-stage`（`/var/lib/vz-stage`）を追加し、`rclone copy gdrive_crypt:...`でGoogle Driveからvzdumpアーカイブを落として一点物のゲスト（103 ap、106 mc、101 dtv、500 discordbots）を戻す。HAは`ansible/playbooks/ha.yml` | `docs/manual-ops.md`、`ansible/guest-configs/` |
| 4 | Talos VMを作り直す（`prevent_destroy`は、VMが存在しない状態からの作成を妨げない） | `tofu/proxmox/` |
| 5 | Talosの設定を適用し、1台目で`talosctl bootstrap`を手で実行する | `tofu/talos/`（secretsは`secrets.enc.yaml`からも戻せる） |
| 6 | Argo CDを手で入れ、ルートのApplicationを作る（下記） | `k8s/bootstrap/` |
| 7 | Argo CDが全アプリを同期するのを待つ（自動syncが無効なら、手順書の順に手でsyncする） | `k8s/` |
| 8 | CNPG（grafana-db、netbox-db）をS3から`bootstrap.recovery`で戻す | R2のバケット`homelab-backup`（`cnpg/`）。手順は`docs/phase2-plan.md`の「リストア試験」と同じ。戻したClusterでアーカイブを再開するときは、`plugins`の`parameters`に別の`serverName`（例：`grafana-db-r1`）を指定する。同じ場所には書き込めないため |

### 6. Argo CDのbootstrap

```sh
kubectl create namespace argocd
kubectl -n argocd create secret generic sops-age --from-file=keys.txt=$HOME/.config/sops/age/keys.txt
helm repo add argo https://argoproj.github.io/argo-helm
helm install argocd argo/argo-cd -n argocd --version 10.10.1 -f k8s/bootstrap/values.yaml
# リポジトリの認証情報（deploy key）と tailnet の Ingress（Tailscale Ingress。tailscale-operator が Argo CD の管理下で入ったあとに tailnet へ現れる）。KSOPS が必要なので単体の kustomize と ksops を使う
kustomize build --enable-alpha-plugins --enable-exec k8s/bootstrap/manifests | kubectl apply -f -
kubectl apply -f k8s/bootstrap/root.yaml
```

- Argo CDの管理に移したら、Helmのrelease Secret（`owner=helm`）は残さない（`helm install`したargocdの分は消す）
- ceph-csiは、`k8s/apps/ceph-csi/manifests/csi-rbd-secret.enc.yaml`のCephユーザー（`client.k8s`）が新しいCephに存在しないと動かない。手順2で同じ名前のユーザーを作り、鍵をSOPSのファイルに書き戻す

## bastionの再作成

bastion（VM 110、192.168.1.78）は、通常運用でAnsible、OpenTofu、kubectlを流す起点（`docs/manual-ops.md`の「運用の起点」）。vzdump（`backup-every3d`）の対象でもあるが、通常はRepoから作り直す（手で置く秘密情報はvzdumpのアーカイブから戻せる）。上の手順1〜3は、手元のPC（Ansible、sops、age鍵）から行ってよい。bastionは、PVEクラスタとCephが戻った（手順2）あとに作る。

```sh
# 1. pve-2（置き場所の記録は ansible/vars/guests.yml）でVMを作る。ディスクはHA用に共有のceph-pool。
#    Debian（genericcloud）のイメージは、取得元と版を確かめてから使う。net0のMACは作成後に控えて、ansible/vars/guests.ymlに足す
qm create 110 --name bastion --memory 4096 --balloon 0 --cores 2 --cpu host --ostype l26 \
  --scsihw virtio-scsi-single --agent enabled=1 --onboot 1 --serial0 socket --vga serial0 \
  --net0 virtio,bridge=vmbr0
qm importdisk 110 /var/lib/vz/template/iso/<debian-genericcloud>.qcow2 ceph-pool
qm set 110 --scsi0 ceph-pool:vm-110-disk-0,discard=on,iothread=1,mbps_rd=200,mbps_rd_max=250 --boot order=scsi0 --ide2 ceph-pool:cloudinit \
  --ipconfig0 ip=192.168.1.78/24,gw=192.168.1.1 --nameserver 192.168.1.1 --sshkeys <公開鍵のファイル>
qm resize 110 scsi0 20G
qm start 110

# 2. bastion（root）で、再構築スクリプトを取得して実行する。中身を確かめてから実行する
ssh root@192.168.1.78
curl -fsSLO https://raw.githubusercontent.com/TomayGo/homelab/main/scripts/bastion-bootstrap.sh
less bastion-bootstrap.sh
bash bastion-bootstrap.sh            # apt で ansible-core と git → /opt/homelab に clone → playbooks/bastion.yml を -c local で実行
```

- 続けて、手で行うこと：`tailscale up`、age鍵と`tofu-state-passphrase`の配置（`docs/manual-ops.md`の「運用の起点」）。自動アラートトリアージの資格情報とtimerも手で戻す（同「自動アラートトリアージ」。timerはclaude.aiのコネクタの確認の後で有効にする）。そのあとHAに戻す：`cd /opt/homelab/ansible && ansible-playbook playbooks/ha.yml`（`vm:110`とrule `bastion-prefer-pve-2`）と`playbooks/guests.yml --check --diff`（VM 110の設定の差）
- pvectl（bastionから動かす）は、bootstrapが`-e pvectl_offcluster_sync=false`で流すので、バイナリと`/etc/pvectl/offcluster.yaml`だけが入る。再作成直後は、bastionの鍵が3ノードの`authorized_keys`になく、ホスト鍵も未確認で、PVEへ`ssh`できないため。CAとホスト鍵の写しがない間、`pvectl`は起動時の確認（`CheckFiles`）で、`pve_ca`と`ssh_known_hosts`が読めない、またはノードの行が足りないことを理由に断る（安全側）。PVEノードで動かす`pvectl`は影響を受けない。続けて次を行う
  1. bastionの新しいrootの公開鍵（`/root/.ssh/id_ed25519.pub`。なければ`ssh-keygen -t ed25519`で作る）を、PVEノードの`/etc/pve/priv/authorized_keys`（クラスタで共有）に登録する。鍵が変わったときは、旧bastionの公開鍵の行も同じファイルから外す（`ssh-keygen -lf /etc/pve/priv/authorized_keys`で各行の指紋を表示して旧鍵の行を確かめ、その行だけを編集して消す。vzdumpから戻して鍵が同じなら、外さない）
  2. bastionから`ssh root@192.168.1.79`（`.80`、`.81`も）で入り、ホスト鍵の指紋を人が確かめて`~/.ssh/known_hosts`に入れる
  3. `cd /opt/homelab/ansible && ansible-playbook playbooks/bastion.yml -c local --tags pvectl`（CAとホスト鍵の写しを置く）。bootstrapと違ってSOPSの変数を読むので、上のage鍵（`~/.config/sops/age/keys.txt`）を先に置いておく。置く前は、`group_vars`の復号に失敗する
  4. bastion専用のAPIトークン`pvectl-bastion`、`kubeconfig`、`talosconfig`を`/etc/pvectl/`に置く（`docs/manual-ops.md`の「pvectl（bastionから動かす）」）。vzdumpのアーカイブから戻した場合は、これらも戻っている
  5. `pvectl status`と`pvectl doctor`で確かめる。`config discover --write`はbastionでは使えない（ノードで実行する）
- `/etc/hosts`の固定エントリ（pve-1〜3、ap、mc、dtv、sdr）と`/root/.ssh/config`のHost設定は`bastion.yml`が書く。PVEのcloud-initは`manage_etc_hosts: true`で`/etc/hosts`を起動のたびに作り直す（`cloud.cfg.d`では切れない）ので、`/etc/cloud/templates/hosts.debian.tmpl`にも同じブロックを入れている
- 取り込んだバイナリはSHA256つきで固定している（`ansible/roles/iac_tools/defaults/main.yml`）。Renovateは追わない。上げるときは版とSHA256を一緒に書き換える

## pve-1が落ちているとき

PVEのAPIは、クラスタのどのノードでも同じ（pve-1は既定の接続先というだけ）。pve-1が落ちている間は、接続先を別のノード（例：pve-2の192.168.1.80）に切り替える。クォーラム（3台中2台）が必要。

```sh
# Ansible（playbooks/ha.yml、guests.yml）：接続先をその場で上書きする。sopsの値は書き換えない
cd /opt/homelab/ansible
ansible-playbook playbooks/ha.yml -e proxmox_api_host=192.168.1.80

# OpenTofu（tofu/proxmox）：env.shを読み込んだあとに、接続先だけ上書きする
cd /opt/homelab/tofu/proxmox
source env.sh
export PROXMOX_VE_ENDPOINT=https://192.168.1.80:8006/
```

- 長く続く場合は、`ansible/group_vars/all/proxmox.sops.yaml`の`proxmox_api_host`と、`tofu/proxmox/proxmox-token.enc.yaml`の`proxmox_api_endpoint`を`sops`で書き換えてコミットする。pve-1が戻ったら元に戻す
- `playbooks/pve.yml`を流す対象（`--limit`）も、落ちているノードを外す。落ちている間は、`tofu apply`とAnsibleの本適用を行わない（`docs/manual-ops.md`の「PVEとカーネルのアップグレード」と同じ）
- bastion自身がpve-1の上で動いている場合は、HAが`bastion-prefer-pve-2`に従ってpve-2またはpve-3で起動し直す

## PVCのバックアップから戻す

PVCのバックアップは、R2の`pvc/<namespace>/<名前>/<UTC時刻>.tar.zst`にある（2世代）。中身はPVCの中身そのままで、SQLiteは`.sqlite-backup/<元のパス>`に、`.backup`で取り直したものが入っている。

```sh
# 例：AGH primary。アプリを止め（replicas 0）、同じ PVC をマウントした一時 Pod の中で展開する
rclone lsf r2:<bucket>/pvc/dns/agh-primary/
rclone cat r2:<bucket>/pvc/dns/agh-primary/<時刻>.tar.zst | zstd -dc | tar xf - -C /src
# SQLite がある場合は、取り直したものを元の場所に戻す（-wal / -shm は消す）
mv /src/.sqlite-backup/webui.db /src/webui.db && rm -f /src/webui.db-wal /src/webui.db-shm
```

- `rclone`の設定は、Secret `r2-backup`と同じ環境変数（`RCLONE_CONFIG_R2_*`、`TYPE=s3`、`PROVIDER=Cloudflare`）で渡す
- ツールは`ghcr.io/tomaygo/backup-tools`に全部入っている（`images/backup-tools/`）
- Prometheusは、片方のレプリカのブロックだけをバックアップしている。両方のレプリカに展開すれば、Thanos Query経由で同じ履歴が見える

## 失われるもの（受け入れ済み）

- PVCのバックアップは1日1回なので、最後のバックアップ以降の分は失われる
- バックアップしていないもの：Prometheusのもう片方のレプリカ（同じデータ）、Open WebUIの埋め込みモデルのキャッシュ（再ダウンロードされる）、AGHのフィルタ（再ダウンロードされる）、Grafanaのダッシュボード（`grafana-db`に入っているので、CNPGのバックアップで戻る）
