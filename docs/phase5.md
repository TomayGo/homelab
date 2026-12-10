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
| thunderbolt_net | udevルール（85、99）、modules-load、`thunderbolt-ecmp.service`と`-setup.sh`、`thunderbolt-net-recover.sh`（`networking.service`の完了を待ってから動く。起動中に`ifup -a`と`ifupdown2`のロックを取り合うと`bond0`と`vmbr0`が作られないため。設定どおりで carrier があるリンクは`ifdown`/`ifup`しない） | udev reload、daemon-reload |
| thunderbolt_net_pad | 253〜256B のフレームをパディングする DKMS モジュール、initramfs と apt のフック、指標の timer（既定は`absent`。下の「thunderbolt-net のパディング」） | -（再起動もモジュールの再読み込みもしない） |
| thunderbolt_irq | `thunderbolt-irq-affinity.sh`（PCIのバス番号に依存しない。データ用の割り込みを最大60秒待ち、4つ固定できなければ失敗する）、unit | 再実行 |
| cpufreq | `cpufreq-epp.sh`、unit（起動時に全 CPU を governor `powersave`、EPP `balance_performance` にする。値は`defaults`） | 再実行 |
| node_exporter | バイナリ（v1.12.1。バージョンが違うときだけ入れ直す）、unit | 再起動 |
| frr_exporter | バイナリ（v1.12.0）、unit | 再起動 |
| pve_exporter | `/opt/pve-exporter`のvenv（prometheus-pve-exporter 3.10.1）、`pve.yml`（トークンはSOPS）、unit | 再起動 |
| pvectl | `/usr/local/bin/pvectl`（TomayGo/pvectlのリリース。バージョンが違うときだけ入れ直す。`maintenance.lock`がある、または新しい`heartbeat.json`（120秒以内。負の値と測れなかったときも）があれば失敗させる。bastion（`pvectl_role: offcluster`）は、これに加えて、bastionで`pvectl`が動いている、`ssh`で着いたノードの版が違うときも失敗させる）、bash補完 | - |
| superio_fan | `/usr/local/sbin/superio-fan-metrics`（ITE IT8613E のファン回転数と温度を textfile collector に書く）、`/etc/default/superio-fan-metrics`、service と 15 秒ごとの timer | daemon-reload |
| pve_fstrim | `/etc/systemd/system/fstrim.timer.d/override.conf`（fstrim の実行枠をノードごとに分ける。時刻は`host_vars`の`pve_fstrim_on_calendar`）、`/etc/systemd/system/fstrim.service.d/override.conf`（`ExecStart=`を区間分割のスクリプトへ差し替える）、`/usr/local/sbin/pve-fstrim-chunked.sh` | daemon-reload |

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

### fstrim の区間分割（2026-12-09 追加）

枠を分けても、1 回の実行の中身は標準の`fstrim --listed-in /etc/fstab:/proc/self/mountinfo`のままで、各ファイルシステムを 1 回の`FITRIM`で全部捨てる。2026-12-09 14:00 の`pve-2`は、前夜（12-08 22:30）の再起動のあとで全量が対象になり、`/var/lib/vz-stage` 55.6 GiB、`/boot/efi` 1013 MiB、`/` 74.4 GiB（合計約 131 GiB）を 5 分 30 秒（14:00:00〜14:05:30）で捨てた。このうち NVMe 本体に届いた discard は 78.2 GiB（`/var/lib/vz-stage`の分は届いていない）で、速度の最大（1 分平均）は 1.82 GB/s だった。この QLC の NVMe（Crucial P3）は Ceph OSD（bluestore）と同居している。通常の週は空きが少なく、`pve-3`の 11-30 の実行は `/` 4.1 GiB、`/var/lib/vz-stage` 2.1 GiB、`/boot/efi` 1013 MiB だった。

そこで`fstrim.service`の`ExecStart=`を`/usr/local/sbin/pve-fstrim-chunked.sh`（`ansible/roles/pve_fstrim/files/`）に差し替え、`fstrim -o <offset> -l <長さ>`の区間に分けて、**実際に捨てた区間の直後だけ**休む。`fstrim.timer`（火・水・木 14:00）は変えない。

| 設定（`pve_fstrim_*`の既定） | 値 | 根拠 |
|---|---|---|
| `pve_fstrim_chunk_mib` | 512 | ext4 のブロックグループ 128 MiB の 4 倍、thin LV（`vzdump-stage`など）の`DISC-MAX` 64 MiB の 8 倍で、区間の境界がどちらにも揃う。一度に出す discard を 1 区間分に区切る。1 区間にかかる時間は一定ではない（下の実測では`/`が最大 17.7 秒）。128 の倍数以外は assert で止める |
| `pve_fstrim_sleep_sec` | 3 | 捨てた区間のあとだけ休む。`0 B`の区間は休まないので、通常週（捨てる量 4〜11 GiB。散らばり方しだいだが 8〜22 区間が目安）は 1〜2 分の見込み。再起動直後の全量（131〜170 GiB）は 20〜25 分ほどで、`pve-3`の実測（170.3 GiB）は 386 区間すべてに捨てる分があり 24 分 30 秒 |

- 対象は、標準と同じく`/etc/fstab`に載っていて、いま rw でマウントされている`/dev/`配下のブロックデバイス上の FS（`pve-3`では`/`、`/boot/efi`、`/var/lib/vz-stage`の 3 つ。swap、`proc`、未マウントの`nofail`は外れる）。範囲の上限は`blockdev --getsize64`で読んだデバイスの大きさで、最後の区間は末尾に切り詰める。FS がデバイスより小さいときは、ext4 が 2 区間目以降に返す`EINVAL`を末尾として扱う
- `-m`（最小の長さ）は付けない。付けると ext4 が「このブロックグループは捨て済み」の印を残さず、2 回目以降の実行が速くならない
- discard に対応しない FS は`--quiet-unsupported`で飛ばす。1 つのマウントポイントで失敗しても残りを続け、最後に終了コード 1 で終わる（その区間以降は、そのマウントポイントだけ諦める）。`/run/pve-fstrim-chunked.lock`で、手で動かしたときや timer と二重に走らないようにする
- サンドボックス（`PrivateDevices=no`、`SystemCallFilter=@default @file-system @basic-io @system-service`、`MemoryDenyWriteExecute=yes`など）は標準のまま。スクリプトが使う`blockdev`、`findmnt`、`sleep`、`flock`、`fstrim`はこの範囲で動く。`pve-3`の 12-10 14:00 の timer 実行で、サンドボックスの中の実際の`FITRIM`まで成功した（3 つのマウントポイントとも`status=ok`、`finish`は`failed=0`、`Result=success`、seccomp / `SIGSYS`の記録なし）。標準の挙動に戻すには drop-in を消して`daemon-reload`する
- `Type=oneshot`の`TimeoutStartSec`は既定で無制限。ロールの待ちタスクは 40 分（240 回 × 10 秒）まで待つ

journal（`journalctl -u fstrim.service -t pve-fstrim-chunked`）には、マウントポイントごとに`start`（デバイスの大きさ）、`chunk`（捨てた区間だけ。`offset_mib`、`trimmed_bytes`、`took_ms`）、`done`（FS 種別、`trimmed_bytes`、`nonzero_chunks`、`elapsed_sec`）、最後に`finish`が出る。これまで測っていなかった FS ごとの量と所要時間が、ここで追える。

#### 実測（2026-12-10 `pve-3`、分割版の初回）

14:00:02〜14:24:32（24 分 30 秒）で、170.3 GiB を 386 / 386 区間に分けて捨て、`finish targets=3 failed=0`だった。12-09 00:22 の再起動のあとで全量が対象。

| マウントポイント | 報告された量 | 区間 | 所要 | 1 区間の最大 / 中央値 |
|---|---|---|---|---|
| `/` | 75.4 GiB | 192 | 892 秒 | 17.7 秒 / 9 ms（平均 1.66 秒） |
| `/boot/efi` | 0.99 GiB | 2 | 3 秒 | 15 ms（最大） |
| `/var/lib/vz-stage` | 93.9 GiB | 192 | 574 秒 | 4 ms / 3 ms |

- NVMe 本体に届いた discard は 77.2 GiB（`/`と`/boot/efi`の分）で、12-09 の`pve-2`（78.2 GiB）とほぼ同じ。速度の最大（1 分平均）は 173 MB/s（12-09 は 1.82 GB/s）
- `/`の遅さは量に比例しない。1 秒以上かかった 37 区間は、合計 2.9 GiB に 314 秒かかった。空き領域が細かく分かれた区間で小さな discard が直列に出ていると推測している（未確認）
- etcd の p99 の最大（`cp-1` / `cp-2` / `cp-3`）：WAL fsync は 0.72 / 0.62 / 1.09 秒（12-09 は 1.37 / 1.65 / 0.99 秒）、backend commit は 0.77 / 1.01 / 0.51 秒（12-09 は 2.48 / 1.18 / 4.79 秒）
- 再起動、リーダー交代、NotReady、firing のアラートは 0
- **影響がなくなったわけではない。** 開始直後に WAL fsync が 1 秒を超え、`etcdHighCommitDurations`（0.25 秒超が 10 分）が 3 台で pending になった。0.25 秒を超えていた時間は 12-09 より長く、`cp-2`は短い切れ目がなければ発火の条件に近かった
- etcd のリーダーがいるホストを trim した場合は、まだ測っていない（今回のリーダーは`pve-2`上の`cp-2`）

適用状況：`pve-3`は 2026-12-09、`pve-1`と`pve-2`は上の実測を確かめた 2026-12-10 に適用し、3 台とも分割版になった。`pve-1`（12-15）と`pve-2`（12-16）の分割版での実行は、この追記の時点ではまだ。

適用手順（再適用やノードの入れ直しのときも、1 台ずつ`--limit`で）。`daemon-reload`は動いている service に効かず、timer の枠を変えない適用では次回も変わらないので、適用がその場で fstrim を起こすことはない。

1. `bastion`で`git pull`し、`cd /opt/homelab/ansible && ansible-playbook playbooks/pve.yml --tags pve_fstrim --limit pve-X --check --diff`で差分を確かめる（未導入のノードなら、`pve-fstrim-chunked.sh`、`fstrim.service.d/`とその`override.conf`だけが増える）
2. `--check --diff`を外して適用する
3. そのノードで`systemd-analyze verify fstrim.service`に`fstrim.service`のエラーが出ないこと（無関係な警告は出ることがある）、`systemctl cat fstrim.service`の末尾に drop-in の`ExecStart=`が入っていること、`systemctl list-timers fstrim.timer`の次回が上の表の曜日のままなことを確かめる
4. `/usr/local/sbin/pve-fstrim-chunked.sh --dry-run`（何も捨てない。root シェルで動かすので、サンドボックスの確認にはならない）で、3 つのマウントポイントが区間に分かれて回ることを確かめる。実際に捨てるのは、次の 14:00 の timer に任せる
5. 実行後は`journalctl -u fstrim.service -t pve-fstrim-chunked --since today`で、`finish`の`failed=0`と、マウントポイントごとの`elapsed_sec`を確かめる

## thunderbolt-net のパディング（2026-12-08 追加）

USB4 メッシュでは、`thunderbolt_net` のフレーム長（Ethernet + 12B）が 253〜256B のフレームが、受信側で CRC エラーとして捨てられる（3 リンクとも ping で再現）。`thunderbolt_net_pad`ロールは、送信側でこれを 260B に伸ばす DKMS モジュールを入れる。出所、パッチの中身、ソースの差し替えは`ansible/roles/thunderbolt_net_pad/README.md`。

**状態：`pve-2`で片方向の A/B 検証（ICMP、UDP の単一フレームと複数フレーム、TCP、`pad_crc_hole`の`N`/`Y`の切り替え）がすべて通った（2026-12-08）。** `pve-1`と`pve-3`はこれから導入する。

- ロールの既定は`tbnet_pad_state: absent`。`pve-1`〜`pve-3`は`host_vars`で`present`にしてある
- `thunderbolt_net_pad`を含む流し方（タグなし、または`--tags thunderbolt_net_pad`）で`--limit`を付けないと、3 台すべてに導入され、各ノードの次の再起動で有効になる。導入は`--limit`で 1 台ずつ行う
- ロールは再起動もモジュールの再読み込みもしない。有効化は`pvectl reboot node pve-X`（`rmmod`は`tb0`と`tb1`が同時に落ち、NHI が wedge する危険もある）
- 監視は`tbnet_pad_*`の指標と、アラート`TbnetPadNotActive`、`TbnetPadDisabled`

### 適用前の測定（3 台とも未適用で行う）

受信側の`/sys/class/net/tbX/statistics/rx_crc_errors`の増分で見る。リンクは L1 `pve-1 tb0` 10.0.4.1 ↔ `pve-2 tb0` .2、L2 `pve-1 tb1` .5 ↔ `pve-3 tb1` .6、L3 `pve-2 tb1` .9 ↔ `pve-3 tb0` .10。意図的に増やした CRC は時刻を記録する。

- **`ping -I tbX -c 50 -i 0.05 -s N <相手>`の N = 203〜210（257〜264B）が、6 方向すべてでロス 0%、CRC の増分 0。満たさなければ適用せず、260B を見直す**
- N = 199〜202（253〜256B）、4283〜4286、8367〜8370（分割の末尾が 253〜256B）では落ちる

### 1 台ずつの適用（`pve-2` → `pve-1` → `pve-3`）

1. そのノードで`dpkg --audit`が空なことを確かめる（保留中のパッケージが`apt`に巻き込まれる）
2. `host_vars/pve-X.yml`が`tbnet_pad_state: present`になっていることを確かめる
3. `ansible-playbook playbooks/pve.yml --tags thunderbolt_net_pad --limit pve-X --check --diff`、続けて`--check --diff`を外して適用する
4. 1 台目だけ、次を確かめる
   - `/var/lib/dkms/thunderbolt-net-pad/1.0.0/build/make.log`にコンパイルの警告がない
   - 未検証のカーネルが、カーネル更新と同じ経路でスキップになる（終了コードが 0 で、`installed`にならない）。確かめたら、すぐにロールを流し直す

     ```sh
     dkms unbuild -m thunderbolt-net-pad -v 1.0.0 -k "$(uname -r)"
     echo DUMMY > /usr/src/thunderbolt-net-pad-1.0.0/allowed-srcversions
     /etc/kernel/postinst.d/dkms "$(uname -r)"; echo $?
     dkms status -m thunderbolt-net-pad
     ```

5. `pvectl reboot node pve-X`
6. 起動後：`/sys/module/thunderbolt_net/parameters/pad_crc_hole`が`Y`、OSPF の隣接が 2 つとも Full、`ceph -s`が HEALTH_OK で全 PG が`active+clean`、corosync が 3/3、k8s のノードが Ready。揃ってから次のノードへ進む

### A/B 検証（1 台目だけ適用した状態で）

相手は未適用なので、ping の往復のロス率では判定しない。受信側の CRC の増分、送信側の`/sys/module/thunderbolt_net/parameters/pad_count`、下の UDP の受信数で見る（`nstat`の`IcmpInEchos`はノード全体の合計で、他の ping が混じる）。以下は 1 台目が`pve-2`の例。

| 試験 | 期待 |
|---|---|
| A. `pve-2` → `pve-1`（L1）の ping、`-s 199..202`を各 50 発 | `pve-1 tb0`の CRC の増分 0、`pad_count`は 200 以上増える。`pve-2 tb0`の CRC は増える（未適用側からの応答） |
| B. `pve-2` → `pve-3`（L3、`-I tb1`、10.0.4.10）で A と同じ | `pve-3 tb0`の CRC の増分 0 |
| C. 逆向き`pve-1` → `pve-2` | `pve-2 tb0`の CRC は増え、`pve-1 tb0`は増えない |
| D. A を`-s 4283..4286`、`8367..8370`で | `pve-1 tb0`の CRC の増分 0 |
| E. 下の UDP（チェックサムのオフロードの経路。ping は通らない） | 全部の長さが 50 / 50、`pve-1`の`UdpInCsumErrors`の増分 0 |
| F. `pve-2`で`pad_crc_hole`を`N`にして A、`Y`に戻して A | `N`では`pve-1 tb0`の CRC が増え、`Y`で 0 に戻る。**最後は必ず`Y`** |

```sh
# 受信（pve-1。先に動かす。30 秒何も来なければ、長さごとの受信数を出して終わる）
python3 -c '
import socket, collections
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("10.0.4.1", 5999)); s.settimeout(30)
c = collections.Counter()
try:
    while True: c[len(s.recv(65535))] += 1
except socket.timeout: print(sorted(c.items()))'
# 送信（pve-2）
python3 -c '
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
for n in [199,200,201,202,4283,4284,4285,4286,8367,8368,8369,8370]:
    for _ in range(50): s.sendto(bytes(n), ("10.0.4.1", 5999)); time.sleep(0.01)'
```

3 台が終わったら、6 方向すべてで適用前の測定と E を行い、CRC の増分 0、ロス 0%。その後 24 時間、`rx_crc_errors`がほぼ増えず、`tbnet_pad_frames_total`が増えることを確かめる。

### カーネル更新

| 状況 | 起こること | 対応 |
|---|---|---|
| in-tree の srcversion が同じ | カーネルの postinst で DKMS が導入し、initramfs に入る | なし |
| ヘッダの展開が後になった | apt の最後のフック（`90tbnet-pad`）が導入して initramfs を作り直す | なし |
| srcversion が変わった | DKMS はスキップし、そのカーネルは in-tree で起動する（apt は成功）。`TbnetPadNotActive` | README の「ソースの差し替え」の PR を出し、再起動の前にロールを流す |
| 検証済みなのにコンパイルに失敗 | カーネルの postinst が失敗し、`pvectl upgrade`は再起動の前で止まる | `dkms remove thunderbolt-net-pad/<版> --all`のあと`dpkg --configure -a`、`pvectl resume`。ソースかパッチを直してロールを流し直す |

- 再起動の前に確かめるときは、`systemctl start tbnet-pad-metrics.service`のあと`cat /var/lib/node_exporter/textfile_collector/tbnet_pad.prom`。新しいカーネルの`tbnet_pad_dkms_installed`が 1 なら、次の起動でも効く。最初のカーネル更新では必ず見る
- 最新のカーネルが未検証のままロールを流すと失敗して止まる。ほかのロールを流すときは`--skip-tags thunderbolt_net_pad`を付ける
- ロールが版を指定して入れた`proxmox-headers-<kver>`は`autoremove`されないことがある。古いカーネルを消すときに確かめる

### ロールバック

1. すぐ止める（リンクは切れない）：`echo N > /sys/module/thunderbolt_net/parameters/pad_crc_hole`
2. 起動時の既定も無効にする：`tbnet_pad_enabled: false`でロールを流す
3. 外す：`host_vars/pve-X.yml`を`tbnet_pad_state: absent`にして（または行を消して）ロールを流し、`pvectl reboot node pve-X`。起動後の`/sys/module/thunderbolt_net/srcversion`が in-tree の値になる（`7.0.14-32-pve`なら`06770F7AEDC4194D31DF348`）
4. メッシュが上がらないときは、GRUB で古いカーネルを選ぶか、LAN から入って 3 を行う。受信側は変えていないので、適用済みと未適用が混ざっても通信できる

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
