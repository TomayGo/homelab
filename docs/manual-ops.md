# コードで管理しないものの手順

手順書2章の「管理対象外」の項目は、手作業のまま残す。ここにはその手順だけを書く。

## 運用の起点（bastion）

Ansible、OpenTofu、kubectl などを流す起点は、HA の踏み台VM `bastion`（VMID 110、192.168.1.78、`root`でSSH）。pve-1に依存しないよう、HAのrule `bastion-prefer-pve-2`でpve-2を優先して動かす（`ansible/playbooks/ha.yml`）。

- リポジトリは`/opt/homelab`にある（`scripts/bastion-bootstrap.sh`がcloneする）。作業は`cd /opt/homelab/ansible`や`cd /opt/homelab/tofu/proxmox`から行う
- 入っているもの：`ansible-core`、Ansibleのコレクション（`/usr/share/ansible/collections`、`ansible/requirements.yml`と同じ版）、`/opt/iac-venv`（proxmoxer）、`kubectl`、`talosctl`、`tofu`、`sops`、`helm`、`kustomize`、`argocd`、`restic`、`ksops`、`age`、`tailscale`。構成は`ansible/playbooks/bastion.yml`（ロール`iac_tools`、`node_exporter`、`pvectl`、`t3_alert_triage`）。`t3_alert_triage`は`t3`、`codex`、`gh`も入れる（下の「自動アラートトリアージ」）。`pvectl`はv0.3.0から入れる（下の「pvectl（bastionから動かす）」）
- 変更は、bastion自身に`cd /opt/homelab/ansible && ansible-playbook playbooks/bastion.yml -c local --check --diff`で確認してから本適用する（自分自身に流すので`-c local`）
- 秘密情報は、bastionの上に手で置く（Repoには入れない。bastionはvzdumpの対象なので、下の秘密情報はバックアップのアーカイブにも入る。Google Drive側は`rclone crypt`で暗号化されている）：age鍵`~/.config/sops/age/keys.txt`、OpenTofuのstateパスフレーズ`~/.config/homelab/tofu-state-passphrase`。`tofu/proxmox/env.sh`と`tofu/talos/env.sh`は、このパスフレーズを読み込む
- tailnetへの参加（`tailscale up`）とsshdの設定は、Ansibleで触らない。再作成したら手で行う
- bastion（110）はvzdumpの対象（`backup-every3d`、下の「vzdumpの定期ジョブとGoogle Drive退避」）。vzdumpのアーカイブからも、Repoからも作り直せる（`docs/recovery.md`の「bastionの再作成」）
- PVEのAPIの接続先は`proxmox_api_host`（`ansible/group_vars/all/proxmox.sops.yaml`）。pve-1が落ちているときは`docs/recovery.md`の「pve-1が落ちているとき」を見る

### 自動アラートトリアージ（t3_alert_triage）

非特権ユーザー`t3`の60秒周期のポーラー（`/home/t3/alert-triage/poller.py`）がAlertmanagerを読み、発報グループをまとめてT3 Codeのスレッドを起こす。Alertmanagerの設定とDiscordへの通知は変えていないので、これが止まっても通知は届く。

- 保留（起票も追記もしない。アラートは捨てないので、明けた時点で発報中なら起票される）：`createdBy`が`pvectl`のSilenceがある間と、すべて消えてから15分。手動停止のSilence（下）がある間
- まとめ起票：起票待ちで最も古いアラートの初回観測から5分（`t3_alert_triage_pool_window_seconds`、`0`で待たない）たつと、実行の枠と上限に空きがあれば、起票待ちのグループを最大5つ（`t3_alert_triage_max_batch_groups`）、アラート合計30件（`t3_alert_triage_max_batch_alerts`）まで1本にする。実行中や上限で待っている間に増えたグループは、次の1本にまとまる。未起票のcriticalがあるときは5分を待たない。5分以内に解消したwarningは起票されないことがある
- 上限：同時に1本、1時間に3本、24時間に8本（まとめた起票も1本。追記は1スレッドで2回まで。使い切った後に新しいアラートが加わると、スレッドには送らず、ログに`send limit reached …`を出す）
- 状態は`/home/t3/.local/state/t3-alert-poller/state.json`、ログは`journalctl _SYSTEMD_USER_UNIT=t3-alert-poller.service`、メトリクスは`t3_alert_poller_*`（このメトリクスを見るアラートルールは、まだない）

#### 初回セットアップとClaudeからの移行

ロールはT3 Code `0.1.14`、Codex CLI `0.179.0`（Linux x86_64、SHA256固定）、`gh`を入れる。`~t3/.codex/config.toml`に`ai-memory`を登録し、`bm_delete`と`bm_move`を無効にする。既存の設定がある場合は、同じキーやテーブルを重複させず、トップレベルの独自設定が配布するテーブルに入らないよう事前に整理する。`AGENTS.md`と`rules/default.rules`はroot所有。ルールは引数単位の前方一致で、別のリモート名、任意のrefspec、ラッパー経由などを網羅できない。実機変更禁止は常に守る。

**最初に**下の「止める、戻す」で`T3RelayPause`のSilenceを作り、IDと期限を控える。移行時はポーラーの保留を確認し、T3で未`settle`の旧スレッドを確認する。対応中のものは完了を待ち、内容を確認してから`settle`する。実行中のターンが残っている間は進めない。期限までに確認が終わらなければtimerを止める。

移行時は下の「段階の切り替え」の手順でAnsibleの差分確認と適用を行い、`machinectl shell t3@`で手順4のCodexログインだけを行って手順6に進む。既存の鍵、clone、サービス登録は再作成しない。新規・再作成時は手順1から行う。

1. RAMを4GiBにする：`cd /opt/homelab && git pull --ff-only && cd ansible && ansible-playbook playbooks/guests.yml --check --diff`で差分（`memory`）を確かめて本適用する。再起動するまで反映されないので、PVEノードで`ha-manager status | grep vm:110`を実行して`bastion`が動いているノードを確かめ、そのノードで`qm reboot 110`を実行する。起動したら、そのノードで`qm pending 110`を実行して、`cur memory: 4096`で保留中の変更（`new memory`）がないことを確かめる
2. bastionに入り直し、`cd /opt/homelab/ansible`してから`ansible-playbook playbooks/bastion.yml -c local --check --diff`で確かめて本適用する
3. 資格情報を置く（`root`で。Repoには入れない。vzdumpのアーカイブには入る）

   ```sh
   # root が普段使っている kubeconfig と talosconfig を t3 に写す（別の場所に置いているときは読み替える）
   install -o t3 -g t3 -m 0600 /root/.kube/config /home/t3/.kube/config
   install -o t3 -g t3 -m 0600 /root/.talos/config /home/t3/.talos/config
   # 調査用の鍵は t3 専用に作る（失効を root の鍵と分ける）。homelab_deploy_ed25519 は渡さない
   runuser -u t3 -- ssh-keygen -t ed25519 -N '' -C t3@bastion -f /home/t3/.ssh/id_ed25519
   ```

   公開鍵（`/home/t3/.ssh/id_ed25519.pub`）を、PVEの`/etc/pve/priv/authorized_keys`（クラスタで共有なので、1ノードで足せばよい）と、sdrの`/root/.ssh/authorized_keys`に足す。`root`のまま続ける（同じ行があれば足さない）

   ```sh
   K=$(cat /home/t3/.ssh/id_ed25519.pub)
   ssh root@pve-1 "grep -qxF '$K' /etc/pve/priv/authorized_keys || echo '$K' >> /etc/pve/priv/authorized_keys"
   ssh root@sdr "grep -qxF '$K' /root/.ssh/authorized_keys || echo '$K' >> /root/.ssh/authorized_keys"
   ```

   `pve-1`が落ちていれば、`pve-2`か`pve-3`で実行する。bastionの`root`から入れないとき（再作成の直後など）は、`.pub`の1行を相手側で直接足す（PVEに`root`の鍵を登録する手順は`docs/recovery.md`の「bastionの再作成」）。鍵を作り直したときは、古い`t3@bastion`の行を消す
4. `machinectl shell t3@`で`t3`のシェルに入り、次を行う

   ```sh
   # ホスト鍵の指紋を人が確かめて受け入れる（確かめていないと、エージェントの ssh が止まる）
   for h in pve-1 pve-2 pve-3 sdr ap mc dtv; do ssh root@$h true; done
   codex login --device-auth
   codex login status
   git clone https://github.com/TomayGo/homelab.git ~/homelab
   t3 service install
   t3 project add ~/homelab
   ```

   スレッドの実行モードはT3の既定の`full-access`のままにする（承認を求める設定にすると、自動起票したスレッドが承認待ちで止まる）
5. 画面につなぐ（`t3`のシェルで）：`t3 up --connect --headless`でT3 Connectを有効にする（表示されるURLとコードで、手元の端末からサインインする）。既定はT3 Connectのみにする。LANやtailnetから直接つなぐ（Local network）必要があるときだけ、`t3 up --lan`も実行し、端末を`t3 pair`で登録する。Local networkでは`0.0.0.0:3773`で待ち受け、LANとtailnetのどこからでもポートに届く（守りはペアリングコードだけ）ので、`--lan`を使うなら、nftablesなどで接続元を絞ることを推奨する（このRepoには、bastion向けの設定はまだない）。有効になっている接続方法は`t3 status`で確かめる。`tailscale serve`は要らない。`t3 up`は`t3code.service`を再起動して実行中のターンを止めることがあるので、あとから設定を変えるときは、実行中のスレッドがないことを確かめる
6. T3 Codeの設定で`codex`プロバイダが有効なことを確かめる。`t3`のシェルで`systemctl --user daemon-reload`、`systemctl --user restart t3code.service`を実行する。
7. `cd ~/homelab && codex mcp list`で`ai-memory`を確認する。次のように自動起票と同じ条件で手動スレッドを作り、T3上でモデルと両オプションの反映、`~/.codex/AGENTS.md`の適用、`ai-memory`の検索・読み取り、`bm_delete`と`bm_move`がツール一覧にないこと、最後に`settle`できたことを確認する。

   ```sh
   t3 thread start --title 'Codex 移行確認' --provider codex --model gpt-6.3-astra \
     --option reasoningEffort=high --option serviceTier=default --json ~/homelab - <<'EOF'
   適用中の運用ルールから Stage 0 と実機操作の制約を要約してください。
   ai-memory で README を検索して読み、利用可能なツール名を報告してください。
   変更や書き込みは行わず、確認が済んだらこのスレッドを settle してください。
   EOF
   ```

8. すべて確認できたら`systemctl --user enable --now t3-alert-poller.timer`でtimerを有効にし、下の`amtool silence expire <ID>`で今回の保留だけを解除する。既定は`dry_run: false`なので発報中のグループが起票対象になる。失敗時は保留を維持してtimerを止める。

#### 移行後の旧Claudeの撤去

旧スレッドへの追記や切り戻しが不要になったら、T3で`claudeAgent`を無効化し、`t3`のシェルで`claude auth logout`を行う。認証を失効させ、他用途の設定がないことを確認してから`~t3/.claude`（認証・設定を含む）と`~t3/.claude.json`を削除する。rootで`readlink -f /usr/local/bin/claude`を確認し、このロールの旧版を指すリンクだけを外す。`/opt/t3-alert-triage/claude-*`は対象の版を個別に確認して削除する。ロールは旧ファイルを自動削除しない。

#### 段階の切り替え

値は`ansible/roles/t3_alert_triage/defaults/main.yml`をPRで書き換え、マージしたらbastion（`root`）で反映する（次の周期から効く）。ロールのほかの変更を反映するときも同じ。

```sh
cd /opt/homelab && git pull --ff-only && cd /opt/homelab/ansible
ansible-playbook playbooks/bastion.yml -c local --tags t3_alert_triage --check --diff   # 差分を確かめる
ansible-playbook playbooks/bastion.yml -c local --tags t3_alert_triage
# T3 のプロジェクトにしている /home/t3/homelab も main に合わせる
runuser -u t3 -- git -C /home/t3/homelab pull --ff-only
```

`files/t3code-10-triage.conf`を変えたときは、playbookは`daemon-reload`までしかしない。実行中のスレッドがないことを確かめて、`systemctl --user -M t3@ restart t3code.service`で反映する。

段階は次の順に上げる。既定はStage 0/1（Phase 1。`dry_run: false`、`stage2_enabled: false`）。

1. **Dry-Run**（`t3_alert_triage_dry_run: true`）：起票せず、`DRY-RUN would start: …`（まとめたときは`DRY-RUN would start batch: … pooled_groups=N: …`）をログに出す。プール窓で待っている間は`pooling: …`。1時間に3本、24時間に8本の上限はDry-Runでも数える（超えた分は`rate limited: …`）。数日か、次の`pvectl`の保守まで見て、グルーピングと保留の判定を確かめる。判定を確かめ直すときは、PRで`true`に戻す
2. **Stage 0/1**（既定）：`t3_alert_triage_dry_run: false`（上のCodex手動スレッドの確認が済んでから）。読み取り調査と自動`settle`まで。`gh`にトークンを入れなければ、pushはできない。Dry-Runの記録は引き継がないので、切り替えた直後に、そのとき発報中のグループが起票される（同時1本、1時間に3本、24時間に8本まで）。残したくない発報は、先に片付けるかSilenceする
3. **Stage 2**：次の2つを済ませてから、`t3_alert_triage_stage2_enabled: true`
   - GitHubのruleset `protect-main`を、「PR必須、承認0件、bypassなし」にする（下の「`protect-main`の設定」）。下のトークンは持ち主本人として動くので、bypass listに持ち主や管理者ロールを入れると、トークンのpushも通るおそれがある。承認は0件なので、トークンで自分のPRをマージできる（マージの禁止は指示だけで守っている）
   - `TomayGo/homelab`だけを対象にしたFine-grained PAT（`Contents`と`Pull requests`がRead and write、`Metadata`がRead。`Workflows`は付けない）を発行し、`t3`のシェルで登録する

     ```sh
     read -rs T && printf '%s\n' "$T" | gh auth login --with-token; unset T
     gh auth setup-git
     git config --global user.name 't3-triage (bastion)'
     git config --global user.email '<GitHub の noreply アドレス>'
     ```

#### `protect-main`の設定

持ち主の端末で行う（bastionの`t3`のトークンには、この権限を付けない）。いまの規則（force pushの禁止、ブランチ削除の禁止）は残し、PR必須を足す。bypassがないので、持ち主も`main`に直接pushできなくなる。

- Web UI：リポジトリの Settings → Rules → Rulesets → `protect-main`
  1. Enforcement statusが`Active`、Target branchesが`Default`、Bypass listが空であることを確かめる
  2. Branch rulesの「Require a pull request before merging」を有効にし、Required approvalsを`0`、下の追加の項目はすべて外す
  3. 「Restrict deletions」と「Block force pushes」は有効のまま、Save changes
- `gh api`（`PUT`はruleset全体を置き換えるので、先に`GET`で規則が増えていないことを確かめる）

  ```sh
  ID=$(gh api repos/TomayGo/homelab/rulesets --jq '.[] | select(.name=="protect-main") | .id')
  gh api repos/TomayGo/homelab/rulesets/$ID
  gh api -X PUT repos/TomayGo/homelab/rulesets/$ID --input - <<'EOF'
  {
    "name": "protect-main",
    "target": "branch",
    "enforcement": "active",
    "bypass_actors": [],
    "conditions": { "ref_name": { "include": ["~DEFAULT_BRANCH"], "exclude": [] } },
    "rules": [
      { "type": "deletion" },
      { "type": "non_fast_forward" },
      {
        "type": "pull_request",
        "parameters": {
          "required_approving_review_count": 0,
          "dismiss_stale_reviews_on_push": false,
          "require_code_owner_review": false,
          "require_last_push_approval": false,
          "required_review_thread_resolution": false
        }
      }
    ]
  }
  EOF
  gh api repos/TomayGo/homelab/rulesets/$ID --jq '{rules, bypass_actors}'
  ```

#### 止める、戻す

```sh
# 起票と追記だけを止める（ポーラーは動き続ける）。解除は同じ amtool の silence expire <ID>
# --duration の 24 時間がたつと Silence は切れて、自動で再開する（そのとき発報中なら起票される）。長く止めるときは --duration を延ばすか、下の timer を止める
kubectl -n monitoring exec alertmanager-kube-prometheus-stack-alertmanager-0 -c alertmanager -- \
  amtool silence add alertname=T3RelayPause --author=manual --comment='stop triage' --duration=24h --alertmanager.url=http://localhost:9093
# ポーラーを止める（bastion の root で）
systemctl --user -M t3@ disable --now t3-alert-poller.timer
# 実行中のエージェントも止める
systemctl --user -M t3@ stop t3code.service app-t3code-agents.slice
```

撤去するときは、timerと`t3code.service`を止めたうえで、次を行う。クラスタ側の切り戻しはない。

- `t3`のシェルで`t3 connect logout`（T3 Connectを無効にして、保存した認可を消す。Local networkの待ち受けは`t3code.service`を止めれば閉じる。サービスを止めずにLANの待ち受けだけ閉じるときは、`t3 up --no-lan`。反映のために`t3code.service`が再起動することがあるので、実行中のスレッドがないことを確かめる）。`tailscale serve`を設定していた場合だけ、`root`で`tailscale serve reset`
- `playbooks/bastion.yml`からロール`t3_alert_triage`と、`node_exporter`のtextfileの指定を外すPR
- `/var/lib/node_exporter/textfile_collector/t3_alert_poller.prom`の削除
- PATのrevoke、PVEとsdrの`authorized_keys`から`t3@bastion`の行の削除
- `t3`のシェルで`gh auth logout`と`codex logout`。`/etc/hosts`と`/etc/cloud/templates/hosts.debian.tmpl`から`ANSIBLE MANAGED BLOCK (t3_alert_triage)`のブロックを消す
- 作業ツリー`/home/t3/worktrees`の削除（未pushの変更がないことを確かめてから）
- `loginctl disable-linger t3`と`userdel -r t3`、`/opt/t3-alert-triage`と`/usr/local/bin/{t3,codex}`の削除
- `gh`をほかで使っていなければ`apt-get purge gh`

## pvectl（bastionから動かす）

`pvectl` v0.3.0から、bastion（PVEノードの外）で`rolling reboot|upgrade cluster`などを最後まで動かせる（off-cluster。設計と挙動は`TomayGo/pvectl`のREADME）。PVE 3ノードの`pvectl`と`/etc/pvectl/*`は、bastionやCephが止まったときの非常口として今までどおり残す。

- 入れ方：`cd /opt/homelab/ansible && ansible-playbook playbooks/bastion.yml -c local --tags iac_tools,pvectl --check --diff`で確かめてから本適用する。初回は`iac_tools`も付ける（`tmux`、`procps`、`bash-completion`は`iac_tools`のaptパッケージで、`--tags pvectl`だけでは入らない。bootstrapはタグなしで流すので、再作成のあとは入っている）。入ったあとの更新は`--tags pvectl`だけでよい。ロール`pvectl`（`pvectl_role: offcluster`）が、バイナリ、`/etc/pvectl/offcluster.yaml`、クラスタCAの写し（`pve-root-ca.pem`）、3ノードのホスト鍵（`ssh_known_hosts`）を置く。CAとホスト鍵は、bastionから`ssh`を1回実行してpmxcfs（`/etc/pve`）から読む（bastionの`~/.ssh/known_hosts`で確認済みのノードだけに入る）。ノードが1台落ちていても、残りの1台から読めればよい
- 入れ替えを断る条件（PVEノード側の`pve.yml`も、`maintenance.lock`と`heartbeat.json`は同じ）：クラスタに`maintenance.lock`がある、新しい`heartbeat.json`がある（120秒以内。経過時間が負、または測れなかったときも断る）、bastionで`pvectl`が動いている、`ssh`で着いたPVEノードの`pvectl --version`が`pvectl_version`と違う（ノードを先に入れる。`-e pvectl_offcluster_require_node_version=false`で外せる）。いずれも、版が違うときだけ見る。止まったときは`pvectl status`と`pvectl doctor`で確かめる。再作成直後（`pvectl_offcluster_sync=false`）はPVEノードを見ないので、ノード側の3条件は見ない
- `ssh`は1ノードごとに`pvectl_offcluster_ssh_op_timeout`（既定30秒）で打ち切り、`ConnectTimeout`は`pvectl_offcluster_ssh_connect_timeout`を使う。期間は単位つきで書く（`30s`。`pvectl`は単位のない`30`を受け付けない）
- 順序：3ノードを先に入れ（`docs/phase5.md`の手順。`pvectl --version`が3台で揃ってから）、そのあとbastionへ`--tags iac_tools,pvectl`（初回。以降は`--tags pvectl`）で入れる。Renovateが追う`pvectl_version`は1つで、両方に効く。リリース前の版は、ダウンロードが404で失敗し、何も置き換わらない
- 実行は`tmux`の中で行う：`ssh root@bastion` → `tmux new -A -s pvectl` → `pvectl rolling reboot cluster`。端末が切れても、動いているノードは完了する。`tmux`の外では、AP（`provides_network`のゲスト）を含むノードを`preflight`が断る。`shutdown cluster`と`start cluster`はbastionでは断られる（Cephを凍結するため）ので、ノードで実行する（`ssh root@192.168.1.79`のようにIPで入る）。`config discover --write`も断られる（`/etc/pve/pvectl/config.yaml`はノードで書く）
- 中断からの復旧は2段：`pvectl resume`（止まったノード1台を完走させる）→ `pvectl rolling reboot|upgrade cluster`（残りのノード）。ノード側から`resume` / `abort`してもよい（同じ`/etc/pve/pvectl`を見る）
- 手で置く秘密情報（Repoに入れない。`/etc/pvectl`は`0700`、ファイルは`0600 root`。bastionはvzdumpの対象なので、アーカイブにも入る。上の「運用の起点」のage鍵などと同じ扱い）
  - `/etc/pvectl/token`：bastion専用のAPIトークン`root@pam!pvectl-bastion`。ノードの`token`は複製しない。**トークンの値は作成時に1回しか表示されない**ので、人がPVEノードで作り、その場でbastionに置く

    ```sh
    # PVEノード（root）で。--privsep 0 はノードの pvectl のトークンと同じ。表示された value を控える
    pvesh create /access/users/root@pam/token/pvectl-bastion --privsep 0
    # bastion（root）で。値を端末の履歴に残さないよう read で受ける。ファイルの中身は1行の USER@REALM!NAME=SECRET
    read -rs T && install -m 0600 /dev/null /etc/pvectl/token && printf 'root@pam!pvectl-bastion=%s\n' "$T" > /etc/pvectl/token; unset T
    ```

    `read -rs T`は何も表示せずに待つので、`pvesh`が表示した`value`を貼り付けてEnterを押す。`printf`の書式は単一引用符で書く（二重引用符の中の`!`は、対話bashで履歴展開に当たって失敗する）。`/etc/pvectl`は、ロールを一度流すと作られる（`0700`）

    SOPSで渡すこともできる（任意。変数があれば`bastion.yml`が`/etc/pvectl/token`を書く）：`ansible/group_vars/bastion/pvectl.sops.yaml`に`pvectl_offcluster_api_token: root@pam!pvectl-bastion=<value>`を`sops`で暗号化して置く（`.sops.yaml`の`ansible/.*\.sops\.ya?ml$`にあたる）。bootstrapはインラインのinventory（`-i 'bastion,'`）に`bastion`グループがなく、`group_vars/bastion/`を読まないので、再作成の直後は手で置く。暗号化されたまま（`ENC[`で始まる）の値は、ロールが置かずに失敗する
  - `/etc/pvectl/kubeconfig`、`/etc/pvectl/talosconfig`：今のノードの`/etc/pvectl/`と同じ内容を、同じ出所から人が置く（このリポジトリは中身を扱わない）
  - 置いていないものは、`bastion.yml --tags pvectl`の出力に「手で置く」と出る
- SSHは、bastionの既存のrootの鍵（3ノードの`authorized_keys`（pmxcfsで共有）にすでに入っている）を使う。別の鍵に分けるときは`pvectl_offcluster_ssh_identity_file`。ADR-0006のVLAN移行でIPが変わるので、`pvectl_offcluster_nodes`も合わせて変える
- ノードのIPは`ansible/roles/pvectl/defaults/main.yml`の`pvectl_offcluster_nodes`（`iac_tools_hosts`の`pve-1`〜`pve-3`と同じ値。ずれると`bastion.yml`が失敗する）。`pvectl`は、ノードの`/etc/pve/pvectl/config.yaml`の`lan_ip`と一致しないと拒否する

## /etc/pve（pmxcfs）

- `/etc/pve`はpmxcfsがクラスタ全体で同期している。Ansibleやスクリプトで直接書き換えない
- ゲストの設定（`nodes/*/qemu-server/*.conf`、`nodes/*/lxc/*.conf`）は、変えたら次のplaybookを実行して`ansible/guest-configs/`にコミットする（記録用）

  ```sh
  cd ansible && ansible-playbook playbooks/collect-guests.yml </dev/null >/tmp/collect.log 2>&1
  ```

- 丸ごとのバックアップは`tar czf etc-pve-$(date +%F).tgz -C / etc/pve`で取る（`priv/`に鍵があるので、置き場所の権限に注意）
- `storage.cfg`の使えない定義（`local-nvme`、`data`）と、存在しないノードの`/etc/pve/nodes/pve/`は、2026-10-09に削除した。削除前のものは`pve-1:/root/backups/cleanup-2026-10-09/`にある

### vzdumpの定期ジョブとGoogle Drive退避

各ノードの`local-lvm`（`pve/data`）から切った96GiBのthin LV（`/var/lib/vz-stage`、PVEストレージ`local-stage`）に直近1世代を置き、hookスクリプトから起動される`pve-gdrive-upload.service`（Ansibleロール`pve_gdrive_backup`）が`rclone crypt`で暗号化してGoogle Drive（`proxmox-vzdump/dump/`、3世代保持）へ非同期退避する。

```sh
# 1. PVE ストレージ local-stage の追加（クラスタで1回だけ）
pvesm add dir local-stage --path /var/lib/vz-stage --content backup --prune-backups keep-last=1 --shared 0

# 2. 定期ジョブ backup-every3d の設定（新規作成時）
pvesh create /cluster/backup --id backup-every3d --schedule '*-*-1/3 10:00' \
  --storage local-stage --vmid 101,103,106,110,500 --mode snapshot --compress zstd \
  --prune-backups keep-last=1 --script /usr/local/sbin/vzdump-gdrive-hook.sh \
  --notes-template '{{guestname}}' \
  --comment 'ap/mc/dtv/bastion/discordbots, every 3 days, local keep 1 + gdrive keep 3'
```

- 対象：101 dtv、103 ap、106 mc、110 bastion、500 discordbots。bastion以外はRepoからは戻せない（ドライバのビルド、SoftEther VPNとZeroTierの状態、ワールドや録画のデータなど）。bastionはRepoから作り直せるが、手で置いたage鍵、tofuのstateパスフレーズ、`tailscale up`の状態を戻せるよう、対象に入れている
- 対象外：Talos VM（201〜203）。OpenTofuとArgo CDで作り直せるうえ、PVCはVMのディスクではないのでvzdumpに入らない。CT903（旧NetBox）は2026-10-09に削除した
- 同じVMIDでゲストを作り直した後は、`pvesh get /cluster/backup/backup-every3d`で対象一覧を上記と照合する。ほかに変更がなく対象から漏れている場合は、`pvesh set /cluster/backup/backup-every3d --vmid 101,103,106,110,500`で戻す。移行前の成功時刻が残るため、復元後に作成したアーカイブの転送と検証まで確認する。
- 定期対象を変更するときは、`k8s/apps/kube-prometheus-stack/values.yaml`の`VzdumpGdriveStale`のVMID一覧も更新する。移行用の一時ゲストは含めない。
- 日付が1、4、7、…、31日の10時に取る。31日のある月は、31日と翌月1日が続けて実行される
- ローカル（`local-stage`）には直近1世代が残るため、通常のリストアはPVEのGUIからローカルNVMe速度でそのまま戻せる。HA対象の`vm:106`が別ノードへ移動した場合、旧ノードに残ったアップロード済みローカル世代は`pve-gdrive-upload.sh`が自動で掃除する
- `/var/lib/vz-stage/dump`は`0700 root`（平文のアーカイブをroot以外に読ませない）。非特権CT（500 discordbots）のvzdumpは`tar`を`lxc-usernsexec`（UID 100000〜）で動かすので、一時ディレクトリは`/etc/vzdump.conf`の`tmpdir: /var/tmp`で`dump/`の外に出す（ロール`pve_gdrive_backup`が設定する）
- Google Drive側の暗号化は`filename_encryption = off`（中身はNaCl SecretBox暗号化、ファイル名は平文＋`.bin`）。**Google DriveのWeb画面から`.bin`を直接ダウンロードしてもそのままでは復号できないため、必ず下の`rclone`（`gdrive_crypt:`）経由で取得する**
- クラスタから完全に削除したゲストのクラウド側アーカイブは、自動pruneの対象外になりGoogle Drive上に残る（意図した仕様。不要なら手動で`rclone deletefile`する）
- 初回セットアップ・OAuthトークン再発行：`scripts/enable-gdrive-backup.sh`を実行して`ansible/group_vars/pve/gdrive.sops.yaml`を更新し、`ansible-playbook playbooks/pve.yml --tags pve_gdrive_backup`を流す（GCPのOAuth同意画面は7日失効を避けるため「本番（In production）」、スコープは`drive.file`にする）

```sh
# Google Drive（gdrive_crypt:）から過去世代をローカルに戻してリストアする手順
set -a && . /etc/pve-gdrive-backup/rclone.env && set +a
export RCLONE_CONFIG=/var/lib/pve-gdrive-backup/rclone.conf

# 一覧確認（gdrive_crypt: 越しなら .bin が外れた元のファイル名で見える）
rclone lsf gdrive_crypt:

# 対象アーカイブを /var/lib/vz-stage/dump/ に復号ダウンロードしてリストア（例：別 VMID 999 で試験復元）
rclone copy "gdrive_crypt:vzdump-lxc-500-YYYY_MM_DD-HH_MM_SS.tar.zst" /var/lib/vz-stage/dump/ -P
pct restore 999 /var/lib/vz-stage/dump/vzdump-lxc-500-YYYY_MM_DD-HH_MM_SS.tar.zst --storage ceph-pool
# QEMU VM の場合は qmrestore /var/lib/vz-stage/dump/vzdump-qemu-103-...vma.zst 999 --storage local-lvm
```

## Ceph（pveceph）

- 構成の変更は、`pveceph`かPVEのGUIで行う。ceph.confやCRUSHマップを直接書き換えない
- 状態の確認：`ceph -s`、`ceph osd tree`、`ceph df`
- ノードを止める前に`ceph osd set noout`、戻したら`ceph osd unset noout`を実行する（pvectlが自動で行う）
- USB4メッシュ上でレプリケーションが詰まった事例がある（2026-07-22）。症状は`journalctl -u ceph-osd@N`のslow opsと、特定のOSDの組。詳しくは`/root/k8s-cluster-setup.md`

## PVEクラスタへの参加

- 新しいノードは、`pvecm add <既存ノードのLAN IP>`で参加させる。corosyncのリングは192.168.1.x（`pvecm status`）
- 参加したら、次の順に進める
  1. Ansibleのインベントリ（`ansible/inventory/hosts.yml`）と`host_vars/<ノード>.yml`を追加する
  2. `ansible-playbook playbooks/pve.yml --limit <ノード> --check --diff`を確認してから本適用する
  3. `pveceph install`と`pveceph mon create`／`pveceph osd create`でCephに入れる
- ノードどうしのSSHは、LANのIPを使う（MagicDNS名はTailscale SSHに横取りされ、対話の認証で止まる）

## PVEとカーネルのアップグレード

- `pvectl upgrade node <n>`か`pvectl rolling-upgrade`を使う（`/root/pvectl-design.md` 10章）
  - 処理の流れ：HAの退避 → k8sのdrain → `apt full-upgrade` → ホストの再起動 → 復旧の確認
  - Talosのアップグレードも同じ再起動の中で行える（`--talos-version`）
- `apt upgrade`ではなく`full-upgrade`を使う（PVEの要件）
- アップグレード中や、ノードが落ちている間は、`tofu apply`とAnsibleの本適用を行わない（手順書8章）
- Talosを上げたら、`tofu/talos/patches/common.yaml`の`machine.install.image`のタグを合わせるかどうかを判断する。pvectlは設定を書き換えずに、タグを差し替えたinstallerを使う

## 手で管理しているパススルー

- `hostpci`（`101 dtv`、`103 ap`）と、`/etc/modprobe.d/vfio.conf`、`/etc/modules-load.d/vfio.conf`（pve-2、pve-3）は、Ansibleでは触らない
- dtvのiGPUは、ACPI VFCTから取り出したVBIOSを`romfile`として渡している

### RTL-SDR（LXC 104 sdr）

JR在来線デジタル列車無線の受信用。RTL-SDR Blog V4L（USB `0bda:2838`）をpve-2に挿し、pve-2上のLXC 104がrtl_tcpを動かす。k8sの`jr-radio`（`k8s/apps/jr-radio/`、http://192.168.1.94/）が、そこへ接続する。

- pve-2に挿す理由：pve-1のUSB-Aポートは、すべてap（VM 103）に渡したコントローラー（c6:00.3/.4）につながっている。pve-1自身のコントローラー（c8:00.3/.4）はUSB4のポートで、TBメッシュに使っている。pve-1に挿すと、apの中でDVBドライバに掴まれる（2026-10-17に確認）
- LXC 104のLAN IPは192.168.1.86（固定、MAC `BC:24:11:86:21:17`）。HGWでもこの組み合わせを予約する。jr-radioはIPアドレスでしか接続先を受け付けない
- ホスト側（ブラックリストとudevルール）と、LXCの中（rtl-sdr-blogのビルド、rtl_tcp、前段の中継、nftables）は`ansible/playbooks/sdr.yml`が扱う。ドングルを挿すホストは、インベントリの`sdr_usb_hosts`に書く
- rtl_tcpは`127.0.0.1:1241`で待つ。外向きの`192.168.1.86:1240`は中継（`rtl_tcp_relay.py`）が受ける。rtl_tcpは、前のクライアントの後始末が済むまで次の接続をacceptしない。切断の直後につなぎ直すと、ヘッダーが届くまで3秒を超えることがあり、jr-radioはヘッダーを3秒しか待たない。中継が前回のヘッダーをすぐ返すことで、これを避けている（中継なしでは10回中1回失敗、中継ありでは20回中20回成功）
- LXCの設定のうち、次の2行はAPIトークンでは書けないので、手で足す。`/etc/pve/lxc/104.conf`の末尾に追記してから、`pct reboot 104`を実行する

  ```
  lxc.cgroup2.devices.allow: c 189:* rwm
  lxc.mount.entry: /dev/bus/usb dev/bus/usb none bind,optional,create=dir
  ```

  `/dev/bus/usb`をまるごとbindするので、挿し直してデバイス番号が変わっても、LXCの設定は変えなくてよい
- ドングルを別のホストに移すときは、次の順に進める
  1. `sdr_usb_hosts`を書き換えて、playbookを流す
  2. ドライバがすでに掴んでいたら`modprobe -r rtl2832_sdr dvb_usb_rtl28xxu rtl2832`で外す
  3. `pct migrate 104 <ホスト> --restart`で移す（rootfsはceph-poolなので数秒で終わる）
  4. 元のホストの`/etc/modprobe.d/blacklist-rtl28xxu.conf`と`/etc/udev/rules.d/60-rtl-sdr-lxc.rules`を消す
- 確認：LXCの中で`systemctl stop rtl_tcp && rtl_test -t`を実行し、「RTL-SDR Blog V4 Lite Detected」が出ること。終わったら`systemctl start rtl_tcp`を実行する
- Debianの`librtlsdr`/`rtl-sdr`パッケージはV4Lに対応していない（信号が来ない）。入れない
- jr-radioは、Podの起動時に保存済みの設定（`/data/config/settings.json`）で受信と録音を自動で始める（`JRW_AUTOSTART=1`）。rtl_tcpやLXCが再起動しても、約25秒で戻る。画面で「停止」を押したときだけは、次の「受信開始」まで止まったままになる
- 録音は、通話ごとのWAVが確定したところで、jr-radioが1分ごとにOgg Opus（16 kbps、約1/8）に変換してWAVを消す。再生は受信画面の「録音を聴く」（`recordings.html`）から。同じページの「データ波」タブで、録音に残したデータ電文（`data-messages.jsonl`）をセッションをまたいで遡れる。PVCの中身を外へ持ち出さない（電波法59条）
- 復調の比較用に、中継が流れているIQをそのまま保存できる。LXCの中で`systemctl kill -s USR1 --kill-whom=main rtl_tcp_relay`を実行すると、300秒（`rtl_tcp_relay_capture_seconds`）だけ`/var/lib/private/rtl_tcp_relay/iq-<UTC>.cu8`に書く。同名の`.json`に、そのときの周波数、サンプルレート、ゲインが残る。途中で止めるときは`USR2`。236 kspsで1分あたり約28 MB、空きが512 MBを割りそうなら始めない。受信は止まらない。jr-receiverの`decode-wave`で読むには、jr-radio-webの`scripts/cu8-to-wav.py`でfloat32のWAVにする（`CENTER_HZ`は`.json`の`frequency_hz`）。受信内容なので、比較が終わったら、LXCの中のファイルも持ち出したコピーも消す（電波法59条）
- rtl_tcpは、クライアントがつながっている間はSIGTERMで終わらない。そのため、ユニットの`TimeoutStopSec`を5秒にしてある（既定のままだと、`systemctl restart`に90秒かかる）
- rtl_tcpには認証がなく、同時に1クライアントしかつながらない。LXCのnftablesで、k8sノード（.82〜.84）、pve-1、bastion（.78）以外からの接続を落としている（受信内容を外に出さないため。電波法59条）

## ceph-csi-operatorのアップグレード

- Renovateの対象外にしている。イメージのタグだけを上げると、install.yamlに含まれるCRDと食い違うため
- 手順
  1. リリースタグ（`main`ではない）のinstall.yamlを取得して、`k8s/apps/ceph-csi/manifests/operator-install-<版>.yaml`として置く。古いファイルは消し、kustomizationを書き換える
  2. Argo CDの差分で、CRDとDeploymentの変更を確認してからsyncする
- `main`のinstall.yaml（`:latest`イメージ）は使わない。2026-07-20に、これで動かなくなったことがある
