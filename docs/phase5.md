# Phase 5 実施記録（2026-10-09完了）

## 構成（`ansible/`）

- ansible-core 2.19.11（Debianパッケージ）。collectionは`ansible/collections/`に入れた（gitignore対象）
  - community.sops 2.5.0、community.proxmox 2.1.0、community.general 13.5.0、ansible.posix 2.2.2
- インベントリは`inventory/hosts.yml`。`inventory/host_vars`と`inventory/group_vars`は、`../host_vars`と`../group_vars`へのシンボリックリンク（手順書の配置に合わせるため）
- SOPSのファイル（`*.sops.yaml`）は、community.sopsのvarsプラグインで読み込む（`ansible.cfg`）
- この環境では、ansibleの標準入出力がノンブロッキングだと起動しない。`</dev/null >log 2>&1`で実行する
- `playbooks/collect-pve.yml`：管理対象のファイルを`collected/<host>/`に回収する（読み取りのみ）
- `playbooks/pve.yml`：本体（`serial: 1`）。ロールごとにロール名と同じタグを付けてあり、`--tags <ロール名>`で1つだけ流せる

| role | 管理する内容 | handler |
|---|---|---|
| pve_network | `/etc/network/interfaces`（テンプレート。ホストごとの値は`host_vars`）、稼働中の`bond0`の primary（`ifupdown2`が稼働中の bond の`bond-primary`を無視するので、`post-up`とタスクで`nic0`にする） | `ifreload -a` |
| frr | `frr.conf`（hostname、router-idをテンプレート化）、`daemons` | reload / restart |
| sysctl | `/etc/sysctl.d/90-usb4-ecmp.conf` | `sysctl --system` |
| thunderbolt_net | udevルール（85、99）、modules-load、`thunderbolt-ecmp.service`と`-setup.sh`、`thunderbolt-net-recover.sh` | udev reload、daemon-reload |
| thunderbolt_irq | `thunderbolt-irq-affinity.sh`（PCIのバス番号に依存しない。データ用の割り込みを最大60秒待ち、4つ固定できなければ失敗する）、unit | 再実行 |
| cpufreq | `cpufreq-epp.sh`、unit（起動時に全 CPU を governor `powersave`、EPP `balance_performance` にする。値は`defaults`） | 再実行 |
| node_exporter | バイナリ（v1.12.1。バージョンが違うときだけ入れ直す）、unit | 再起動 |
| frr_exporter | バイナリ（v1.12.0）、unit | 再起動 |
| pve_exporter | `/opt/pve-exporter`のvenv（prometheus-pve-exporter 3.10.1）、`pve.yml`（トークンはSOPS）、unit | 再起動 |
| pvectl | `/usr/local/bin/pvectl`（TomayGo/pvectlのリリース。バージョンが違うときだけ入れ直す。`maintenance.lock`がある、または新しい`heartbeat.json`（120秒以内。負の値と測れなかったときも）があれば失敗させる。bastion（`pvectl_role: offcluster`）は、これに加えて、bastionで`pvectl`が動いている、`ssh`で着いたノードの版が違うときも失敗させる）、bash補完 | - |
| superio_fan | `/usr/local/sbin/superio-fan-metrics`（ITE IT8613E のファン回転数と温度を textfile collector に書く）、`/etc/default/superio-fan-metrics`、service と 15 秒ごとの timer | daemon-reload |
| pve_fstrim | `/etc/systemd/system/fstrim.timer.d/override.conf`（fstrim の実行枠をノードごとに分ける。時刻は`host_vars`の`pve_fstrim_on_calendar`） | daemon-reload |

exporterのバージョンは、2026-10-09にRenovateのPRで更新したあとの値（取り込んだ時点では1.11.1、1.11.0、3.9.0）。

pvectlは2026-10-21に追加した（それまでは`/root/pvectl`でビルドして手でコピーしていた）。新しいリリースが出るとRenovateがPRを作る。マージしたら、pvectlのロールだけを流す。他のロール（ネットワークやFRR）まで3台に流さないため、`pve.yml`をタグなしで実行しない。

1. `ansible-playbook playbooks/pve.yml --tags pvectl --check --diff`で、入れ替わるのが`/usr/local/bin/pvectl`だけなのを確かめる
2. 戻せるようにするため、3台で`cp -p /usr/local/bin/pvectl /usr/local/bin/pvectl.<今の版>.bak`を取る（ロールは古いバイナリを残さない）
3. `ansible-playbook playbooks/pve.yml --tags pvectl`で本適用する。`--limit`は付けず、3台を続けて入れ替える。3台を同じバージョンに揃えないと、rollingの引き継ぎが動かない
4. 3台で`pvectl --version`が揃ったことを確かめる
5. （v0.3.0以降）bastionにも同じ版を入れる。3台が先、bastionが後。bastion（`ssh root@bastion`）で`cd /opt/homelab/ansible && ansible-playbook playbooks/bastion.yml -c local --tags iac_tools,pvectl --check --diff`（初回。`tmux`などは`iac_tools`が入れる。以降は`--tags pvectl`だけでよい）で確かめてから、`--check --diff`を外して本適用する。bastionでは`config discover --write`が使えない（ノードで実行する）。bastionでの使い方、手で置く秘密情報（`pvectl-bastion`のAPIトークンなど）は`docs/manual-ops.md`の「pvectl（bastionから動かす）」

- unitは3つとも、すでに`Restart=always`になっている（手順書の`Restart=on-failure`より強い設定）
- 管理対象外にしたもの
  - `/etc/modprobe.d/vfio.conf`と`/etc/modules-load.d/vfio.conf`（pve-2、pve-3）：パススルー関係なので、手順書の方針どおり手で管理する
  - `/etc/network/interfaces.d/sdn`：PVEのSDNが生成するファイル
  - `/etc/modprobe.d/zfs.conf`：管理していない

## ファン回転数（2026-11-05 追加）

pve-1/2/3（AOOSTAR GEM12）のファンは、Super I/O の ITE IT8613E（ポート 0x2e、環境コントローラのベースは 0x0a30）が自分の温度カーブで回している。ACPI に EC もファンのデバイスもなく、hwmon には出てこない。mainline の `it87` は IT8613E に対応していない（`modprobe it87` は No such device）。

DKMS の out-of-tree ドライバを入れるとカーネル更新のたびにビルドが走るので、`superio_fan`ロールのスクリプトで `/dev/port` からレジスタを読むだけにした（設定は書き換えない）。読む前に vendor ID（0x58 = 0x90）を確かめ、違えば `superio_fan_up 0` だけを書く。ACPI テーブルに 0x0a30 付近の OperationRegion は見当たらない。

| メトリクス | 内容 |
|---|---|
| `superio_fan_rpm{fan="cpu",tach="2"}` | CPU ファン。CPU 温度に合わせて回る（アイドル 950〜1600 rpm、全コア負荷で約 3150 rpm） |
| `superio_fan_rpm{fan="system",tach="3"}` | システムファン。基板温度（temp1）に合わせて 1650〜1900 rpm |
| `superio_temp_celsius{sensor="temp1..3"}` | temp1/2 は基板、temp3 は CPU の Tctl とほぼ同じ値 |
| `superio_fan_up` | vendor ID が読めたら 1 |

回転数は `1350000 / (2 × カウンタ)`。各ファンの起動 PWM は `superio_fan_start_pwm` で出している。カウンタが 0xffff ならパルスが来ていない（停止）として 0 rpm を出す。アラートは `CpuFanStalled`（1 分、critical）、`SystemFanStalled`（5 分、warning）、`FanMetricsStale`。

### CPU ファンの制御（2026-11-05 追加）

`superio-fan-control.service`（ロール `superio_fan`）が、CPU 温度（k10temp Tctl）の 5 分平均を 45°C 以下に保つように CPU ファンを回す。

- リアルタイムの制御はチップの自動カーブ（SmartGuardian）に任せている。fan2 のカーブは 0x68 から並ぶ（停止 25°C、開始 30°C、全開 95°C、起動 PWM 40、傾き 0x20 = 4 PWM/°C）。温度入力は 0x16 の bit 3〜5 で、2 = temp3（Tctl とほぼ同じ値）。PWM は「起動 PWM + 4 ×（temp3 − 30）」で、起動 PWM 40 なら 84°C で全開になる
- デーモンが書くのは起動 PWM（0x6b）だけ。30 秒ごとに 5 分平均を見て、目標を 0.5°C 以上超えていれば `round(超過 × 1)` だけ上げる（1 回 4 まで、上限 160）。下回っていれば同じだけ下げる（下限 40 = BIOS の値）
- ただし、カーブがすでに全開（起動 PWM + 4 ×（直近 1 分の平均 − 30）≥ 255）のときと、直近 1 分の平均が目標以下のときは上げない。直近 1 分の平均が目標 − 3°C より低ければ、5 分平均を待たずに 4 ずつ下げる。最初の版にはこれがなく、89°C の負荷（夜間バックアップ）のあいだに 160 まで溜まり、負荷が終わって Tctl が 33°C に下がっても 20 分ほど 2000 rpm で回り続けた
- 起動 PWM を上げるとカーブ全体が持ち上がる。160 なら 54°C で全開になるので、負荷時はチップのカーブが先に全開にする
- 起動時に 0x16、0x68〜0x6a、0x6c が BIOS の値と違えば制御しない（`superio_fan_control_active 0` → `FanControlDown`）。止めるときは 40 に戻す。落ちてもチップのカーブは動き続け、再起動すると BIOS が書き直す
- `superio-fan-metrics` と同じロック（`/run/lock/superio-fan-metrics.lock`）で index/data ポートの取り合いを防ぐ
- メトリクスは `superio_fan_control_*`（`superio-fan-control.prom`）。アラートは `FanControlDown`（制御していない、10 分）だけ。上限に張り付いたことを知らせる `FanControlSaturated` も入れていたが、mc の VM などのふつうの負荷が続くだけで鳴り、対処することもないので 2026-11-10 に消した。ダッシュボードは「ホスト」行の「CPU ファン制御」

起動 PWM を固定し、4 分ずつ置いたときの最後の 60 秒（アイドル、3 台同時に測定）。

| 起動 PWM | pve-1 Tctl / rpm | pve-2 Tctl / rpm | pve-3 Tctl / rpm |
|---|---|---|---|
| 40（BIOS） | 43.8°C / 1159 | 41.6°C / 978 | 43.7°C / 1521 |
| 80 | 39.2°C / 1367 | 38.0°C / 1255 | 40.1°C / 1926 |
| 120 | 35.1°C / 1608 | 35.2°C / 1503 | 37.4°C / 2297 |
| 160 | 32.7°C / 1919 | 33.2°C / 1884 | 35.8°C / 2671 |
| 255（全開） | 28.8°C / 3180 | 29.1°C / 3180 | 33.5°C / 3424 |

- 全コア負荷のとき（Tctl 89°C）の約 3150 rpm は、すでに全開だった
- pve-3 のファンは同じ PWM でも回転数が高い（2026-10 に交換したもの）
- 160 より上はアイドルで 2〜4°C しか下がらないのに、回転数は 1900 → 3200 rpm と大きく上がる。上限を 160 にした
- ゲインは簡易モデル（上の表の冷え方、時定数 90 秒）でシミュレーションして決めた。ゲイン 4、1 回 8 では 5 分平均の遅れで振動した

## fstrim の分散（2026-12-08 追加）

標準の`fstrim.timer`（`weekly`、`RandomizedDelaySec=100min`、`Persistent=true`）は3台が月曜の同じ時間帯に走る。2026-12-07の実行では全VMの書き込み待ちが4.5msから30〜54msに伸び、`pve-1`の実行中にetcdのヘルスチェックが失敗した。`pve_fstrim`ロールで曜日を分ける。

| ノード | 実行枠（JST） |
|---|---|
| pve-1 | 火曜 14:00 |
| pve-2 | 水曜 14:00 |
| pve-3 | 木曜 14:00 |

日次のPVCバックアップ（03:10〜）、日曜のCNPG、3日ごと10:00のvzdumpを避け、様子を見られる昼にした。`Persistent=false`なので、停止していて逃した週は実行されない。

適用するときの注意：新しい枠が前回の実行より後ですでに過ぎているノードは、`daemon-reload`の直後にfstrimが走る（systemd 257の`src/core/timer.c`を読んだ内容で、実機では未確認）。昼の様子を見られる時間に、1台ずつ適用する。

1. `ansible-playbook playbooks/pve.yml --tags pve_fstrim --check --diff`で、変わるのが`override.conf`だけなのを確かめる
2. `ansible-playbook playbooks/pve.yml --tags pve_fstrim --limit pve-1`で適用する。ロールは、走り始めたfstrimが終わるまで待つ
3. そのノードで`systemctl list-timers fstrim.timer`の次回が表の枠になったことと、`systemctl is-active fstrim.service`が`inactive`なことを確かめてから、`pve-2`、`pve-3`に進む

## `--check --diff`の結果

| ホスト | changed | 内容 |
|---|---|---|
| pve-1 | 0 | - |
| pve-2 | 1 | `/etc/network/interfaces`の書式だけ（インデントがスペース、`source`の位置） |
| pve-3 | 1 | `/etc/network/interfaces`の書式だけ（PVEの自動生成ヘッダ、`nic2`/`wlp4s0`/`source`の位置） |

- pve-2、pve-3の差分は、スタンザ単位の比較で**意味的に同一**であることを確認した。違いは書式と順序だけ
- テンプレートはpve-1の書式に合わせた。本適用すると、2台のファイルの書式がそろう
- PVEのGUIでネットワークを編集すると、PVEがこのファイルを書き直す。その場合は、またこの種の差分が出る

## 本適用（2026-10-09、ユーザー承認後。pve-3 → pve-2 → pve-1の順）

### 適用前に見つかった問題

- **IRQの固定が、pve-2とpve-3で知らないうちに失敗していた**。どちらも9月28日の起動以来「pinned 0/4」で、データ用の割り込みが全CPUに散っていた（pve-1は4/4）
  - pve-3：スクリプトがNHIのPCIバスを`ca`と決め打ちしていたが、8月にeGPUを外したあとに`c8`へ変わっていた
  - pve-2：バスは合っていたが、データ用の割り込み（vector 2、3）はThunderboltのネットワークが上がってから登録される。それより前に5秒の待ちが終わっていた
  - 対策：バス番号を使わずに、NHIの機能番号（`.5`、`.6`）とvector番号で照合するようにした。データ用の割り込みが4つ現れるまで最大60秒待ち、4つ固定できなければ終了コード1で終わる（手順書5-3の修正を含む。ブランチ`phase5-irq-exit`は削除した）
- **pve-3の2つ目のNIC（`nic1`、PCI `03:00.0`のIntel I226）が、vfio-pciに取られたままになっていた**
  - eGPUを外したあと、PCIのバス番号が詰まり、`03:00`がGPUではなくこのNICを指すようになった
  - 9月28日のローリングアップグレードの後片付けでVM105（`hostpci0: 0000:03:00`）が起動され、そのときにNICがVMへ渡された
  - そのため、pve-3のbond0は9月28日から`nic0`の1本だけで動いていた
  - これが原因で、pve-3の最初の適用では`ifreload -a`が「bond0: nic1が存在しない」で失敗した
  - 対処（ユーザー承認後）：VM105（2026-10-09に削除済み）以外に`03:00`を参照するものがないことを確認し、vfio-pciから外してigcに戻した。`ifreload -a`でbond0に戻した（スクリプトは`pve-3:/root/rebind-nic1.sh`、`systemd-run`で実行）

### 結果

| ホスト | 適用した変更 | 適用後 |
|---|---|---|
| pve-3 | interfacesの書式、IRQスクリプト。nic1をigcに戻した | `changed=0`、IRQ 4/4、bondのNIC 2本ともup |
| pve-2 | interfacesの書式、IRQスクリプト | `changed=0`、IRQ 4/4 |
| pve-1 | IRQスクリプトだけ（interfacesはもともと一致） | `changed=0`、IRQ 4/4 |

- 各ホストの適用後に、OSPFの隣接（2つともFull）、table 100の経路、メッシュのping、`ceph -s`（HEALTH_OK）、k8sのノード（3つともReady）、PVEクラスタのquorumを確認した
- 最終の`ansible-playbook playbooks/pve.yml --check --diff`は、3台とも`changed=0`

### 教訓

- `hostpci`をPCIアドレスで指定していると、ハードウェアを外してバス番号が詰まったときに、意図しない別のデバイスをVMに渡してしまうことがある。デバイスを外したら、そのデバイスを渡していたVMの`hostpci`をすぐに消すか、VMごと消す

## 気づいたこと（提案）

- `/etc/prometheus/pve.yml`はパーミッションが`644`で、誰でもトークンを読めた。2026-10-09に`600`へ絞り、roleの定義も合わせた（exporterはrootで動くので読める）

## Phase 5の完了条件

- [x] 3台とも`--check --diff`で`changed=0`
- [x] 管理対象外の項目（`/etc/pve`、Ceph、クラスタ参加、アップグレード）の手順が書かれている（`docs/manual-ops.md`）

## CPU の EPP（2026-11-05 追加）

Proxmox のカーネルは governor の既定が`performance`なので、amd-pstate-epp の EPP も`performance`に固定される。軽い負荷でもクロックが 3.4〜4.1GHz に張り付き、アイドル時のパッケージ電力（RAPL）は pve-1 29W、pve-2 16W、pve-3 27W あった。`cpufreq`ロールで governor を`powersave`、EPP を`balance_performance`にしている。

pve-2 で4モードを2周ずつ測った結果（ベンチマークは`nice -n 19`）。

- 全16スレッドで30秒回したときのスループットは、どのモードでも誤差の範囲（約62W の電力上限で頭打ちになる）
- 300ms アイドルにしたあとで決まった量の処理を流したときの所要時間（p50）

| 処理量（performance での時間） | performance | balance_performance | balance_power | power |
|---|---|---|---|---|
| 0.1ms | 106µs | 175µs | 172〜301µs | 301µs |
| 1ms | 1.07ms | 1.66ms | 1.70ms | 1.7〜2.3ms |
| 8ms | 8.3ms | 12.2ms | 16.9ms | 17〜18ms（p90 30ms） |
| 80ms | 80.1ms | 83.9ms | 93.2ms | 170ms |
| 8ms × 16スレッド同時 | 8.35ms | 12.1ms | 17.4ms | 17ms（p90 30ms） |

- アイドル時のパッケージ電力（3台の合計）は、performance が約72W、balance_performance が約42W、balance_power が約35W

balance_power のほうが 7W 少ないが、アイドル明けの遅れが +9〜13ms と balance_performance（+4ms）の倍以上になる。etcd と Ceph OSD は短い処理が細切れに来るので、balance_performance を選んだ。`power`は長い処理でもクロックが低いままなので使わない。

その場で試すときは`for p in /sys/devices/system/cpu/cpufreq/policy*; do echo powersave > $p/scaling_governor; echo <EPP> > $p/energy_performance_preference; done`。governor が`performance`のままだと EPP は書けない。
