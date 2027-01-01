# Anker Solix C1000（A1762）の BLE 監視（VM 111）

2027-01-01 に pve-3 の VM 111（solix-ble、192.168.1.87）で初回承認を完了し、`/metrics` を取得した。RSSI は -40 dBm、FW は 1.7.1、再接続は 0 回。AX200 の Bluetooth USB デバイス（8087:0029）を `usb0: host=1-5` で VM にパススルーする。
以下は管理者が保守時間に行う手順。ホスト再起動と VM 停止は他のゲストへの影響を確認してから行う。
Ansible のコマンドはリポジトリの `ansible/` で実行する。

## ホストの選定

1. スマホアプリの BLE 接続を切る。pve-2、pve-3 で `lsusb` と `lsusb -t` を確認し、AX200 の Bluetooth 機能の VID:PID と USB ポートを控える。Wi-Fi の PCI ID は使わない。同じ ID が複数ある場合は物理ポートで指定する。
2. ブラックリスト適用前に各候補ホストで同じ位置・向きのアンテナを使い、`bluetoothctl --timeout 60 scan le` で対象の BLE アドバタイズ名、アドレス、RSSI を複数回記録する。BlueZ をホストで使えない場合は一時的な検証ゲストで測る。CT 104 の rtl_tcp 受信中にも測り、音切れや USB エラーの増加がなく、RSSI の中央値が高く欠測の少ないノードを選ぶ。
3. 配置先を pve-3 から変更するときは、 `inventory/hosts.yml` の `solix_usb_hosts` と `vars/guests.yml` の VM 111 の node をそろえる。複数台ある場合は `solix_exporter_mac` で対象を固定する。`solix_exporter_device_name` は BLE アドバタイズ名の完全一致で照合する。両方とも未指定の場合は、UUID と Manufacturer Data（メーカー固有データ）内の機種情報・機能フラグから対象機器を検出する。
4. ホストの全 btusb 機器に影響するため、ほかに使う機器がないことを確認する。`ansible-playbook playbooks/solix.yml --limit solix_usb_hosts --check --diff` で確認後、`--check --diff` を外して適用する。初回変更時に initramfs を更新する。ホストを再起動し、`lsusb -t` で対象に btusb が割り当てられていないことを確認する。

## Debian 13 generic の準備

[復旧手順](recovery.md) の VM 110 と同じ ceph-pool を使う。VMID 111 と 192.168.1.87 の空き、イメージの配布元・チェックサムを確認する。標準カーネル（`btusb` モジュール同梱）を使用する `generic` イメージを使う。pve-3 で IMAGE と PUBKEY のパスを確認する。公開鍵は管理用のものを指定する。

```sh
IMAGE=/var/lib/vz/template/iso/debian-13-generic-amd64.qcow2
PUBKEY=/path/to/authorized-public-key.pub
qm create 111 --name solix-ble --cores 1 --sockets 1 --cpu host --memory 1024 --balloon 0 \
  --ostype l26 --scsihw virtio-scsi-single --agent enabled=1 --onboot 1 --startup order=1 \
  --serial0 socket --vga serial0 --net0 virtio,bridge=vmbr0
qm importdisk 111 "$IMAGE" ceph-pool
qm config 111
# unused0 に表示されたボリューム名と一致することを確認
qm set 111 --scsi0 ceph-pool:vm-111-disk-0,discard=on,iothread=1,mbps_rd=200,mbps_rd_max=250 \
  --boot order=scsi0 --ide2 ceph-pool:cloudinit --ciuser root --sshkeys "$PUBKEY" \
  --ipconfig0 ip=192.168.1.87/24,gw=192.168.1.1 --nameserver 192.168.1.1 --usb0 host=1-5
qm resize 111 scsi0 8G
qm start 111
```

VM 作成後に `qm config 111` の `net0` 設定をゲスト定義へ反映する。usb0 は手動管理する。
VM で cloud-init の完了を確認する。実機では `non-free-firmware` が自動で有効になった。未設定の場合は Ansible ロールが導入前に有効化する。
[Debian 13 の firmware-iwlwifi](https://packages.debian.org/trixie/all/firmware-iwlwifi/filelist) に Intel Bluetooth の ibt-20 系ファイルが含まれる。
管理端末で `ansible-playbook playbooks/solix.yml --limit solix_exporters` を実行する。
ロールは通常の `linux-image-amd64` も導入する。VM を再起動し、必要なら GRUB で通常カーネルを選び、以後もそのカーネルで起動するよう設定する。

- VM で `uname -r`、`modinfo btusb`、`lsusb -t`、`bluetoothctl show`、`journalctl -k -b | grep -Ei 'bluetooth|firmware|-110'` を確認する。Powered が no のときは `bluetoothctl power on` を実行する。
- ゲスト内の再起動と、PVE での VM 111 の停止・起動をそれぞれ複数回試す。強制停止の試験（`qm stop 111`、続いて `qm start 111`）はデータ破損の可能性があるため、構築直後の検証用 VM に限定する。毎回 Bluetooth コントローラーの認識と BLE アドバタイズの受信を確認する。
- ファームウェア転送で `-110` が再発したら VM 方式を中止する。VM の自動起動と USB 割り当てを解除し、ホストの solix-btusb.conf を撤去して initramfs を更新し、保守時間にホストを再起動する。PVE ホスト上での直接実行に切り替え、Prometheus の収集先もホストの IP アドレスに変更する。VM 用ロールはカーネルや chrony も変更するため PVE には一括適用しない。
- `chronyc -n sources` で LAN 内の 192.168.1.79〜81 への到達と選択中の同期先（^* または =*）、`chronyc tracking` で Leap status が Normal であることを確認する。LAN 内の NTP 応答がなければ PVE の配信設定と UDP 123 の許可を確認する。時刻が未同期の場合はコマンド 4022 を送信しない。

## 初回ペアリング（接続承認）と導入手順

VM の別ターミナルで `journalctl -fu solix-ble-pair.service` を実行してログを表示しながら、次のコマンドを実行する。このサービス（`Type=oneshot`）は本体での承認完了まで待機し、実行中は `Conflicts=` 指定により `solix-ble-exporter.service` を自動停止する。

```sh
systemctl start solix-ble-pair.service
```

1. `status 09` が表示されたら、表示された期限内に A1762 本体の IoT ボタンを **1 回短押し** する。Wi-Fi 待機に戻るため長押しは禁止。登録済みなら短押しは不要。
2. `status 00` と `c840 受信確認` を確認する。期限切れなら同じサービスを再実行する。ID は `/var/lib/solix-ble-exporter/client_id`（0600）に保存する。再適用時も保持し、内容をログに残さない。
3. `systemctl enable --now solix-ble-exporter.service` で自動起動と収集を開始する。再承認した場合も起動し直す。
4. 監視元から `curl -fsS http://192.168.1.87:9976/metrics` を実行し、`solix_telemetry_valid 1` と残量・電力の更新を複数回確認する。9976/TCP のアクセスは監視元と管理端末に限定する。ポーリング間隔は 10 秒で、最後の取得成功から 75 秒を超えると測定値メトリクスの出力を停止する。
5. VM とメトリクスを確認後、k8s の PR をマージし、Argo CD の同期、Prometheus ターゲットの UP、アラートの状態を順に確認する。

[参照実装](https://github.com/flip-dots/SolixBLE/tree/b030970c5850109aa12a67f02fd7df4fd1eb1d2d) と同じく、交渉中は共通鍵と固定 IV、ECDH 後はセッションごとの鍵と固定 IV を使う。シーケンス番号のフィールドはない。`solix_exporter_session_max_age_seconds`（既定 86400 秒）で切断し ECDH をやり直す。鍵の使用期間は短くなるが、同じ鍵での IV 再利用による機密性・完全性のリスクは残る。

## AC 電源抜き差し時の実測

放電完了後に AC 電源コードを挿し戻し、`--dump-tlv` の記録を基に `SolixAcInputLost` と温度アラートの閾値を調整する。

安全に試験できる負荷で、AC 接続中、抜いた直後、挿し戻し後の時刻と本体表示を記録する。VM 上で `solix-ble-exporter.service` を停止してから、実行用ユーザーで診断コマンドを実行する。別ターミナルで上記の curl を 10 秒ごとに実行し、`solix_charge_source`、`solix_input_power_watts{source="ac"}`、残量、最終取得からの経過時間を記録する。

```sh
systemctl stop solix-ble-exporter.service
cd /opt/solix-ble-exporter
runuser -u solix-exporter -- /opt/solix-ble-exporter/bin/python -B -m solix_exporter --dump-tlv
# 記録後に Ctrl+C で終了
systemctl start solix-ble-exporter.service
```

開始から 300 秒間は、未知の TLV が変化した時刻・タグ・データ長のみを記録する。プロセスは継続するので手動で終了する。満充電で AC 入力が 0 W の場合も含めて複数回測り、復電から表示が安定するまでの最長時間と通常時の変動幅を確認する。入力電力（W）だけで停電と判定せず、充電入力の状態および最終取得からの経過時間（古い測定値でないこと）とあわせて判定する。実測結果からアラートの閾値と継続時間を調整し、再試験する。
