# Ceph RBD の PV が Released のまま残るとき

`CephRbdReclaimStalled` は、削除ポリシーが `Delete` の同じ RBD PV が 10 分間
`Released` のままのときに発報する。バックアップ用の一時 PV も対象になる。
削除要求が再試行されている間は容量の回収が進まない。スナップショットだけの滞留は検知できない。

## 事前確認

bastion で実行する。PV のイベントでアタッチ中、権限エラー、タイムアウトを区別する。
スナップショットの削除待ちと RBD controller の再起動回数も記録する。

```bash
kubectl get pv -o json | jq -r '.items[] | select(.status.phase == "Released") | [.metadata.name, .spec.storageClassName, .spec.persistentVolumeReclaimPolicy] | @tsv'
kubectl get events -A --field-selector reason=VolumeFailedDelete --sort-by=.lastTimestamp | tail -10
kubectl get volumesnapshotcontents -o json | jq '[.items[] | select(.metadata.deletionTimestamp)] | length'
kubectl -n ceph-csi-operator-system get pods | grep ctrlplugin
```

次は Ceph 管理権限のある PVE ホスト上の Bash で実行する。
`rbd task add trash remove` は削除を依頼するコマンド名で、ここでは処理中の要求を絞るためだけに使う。
件数には同じイメージへの再試行が含まれる。

```bash
set -o pipefail
check_rbd_reclaim() {
  ceph -s
  ceph health detail
  ceph mgr dump -f json | jq '{active_name, available, standbys: [.standbys[].name]}'
  timeout 10 ceph tell mgr dump_ops_in_flight -f json |
    jq '[.ops[] | select(.description | contains("rbd task add trash remove"))]
        | group_by(.type_data.events[-1].event)
        | map({stage: .[0].type_data.events[-1].event, requests: length, oldest_seconds: (map(.duration) | max)})'
}
check_rbd_reclaim
```

数分後にもう一度 `check_rbd_reclaim` を実行する。次の条件がすべて揃う場合に限り、
人が切り替えを判断する。

- 先頭の要求が `rbd_support` で数分以上止まり、`queued_for_module` に後続の要求が滞留している。
- MON は全台 quorum、OSD は全台 up/in、全 PG が active+clean。進行中の OSD slow ops や通信断がない。
- mgr が available で standby がある。ほかの保守作業は進行していない。

OSD やネットワークが不安定なら先にそちらを調べる。PV やスナップショットの finalizer を外したり、
RBD の trash を手で消したりしない。

## 実行

切り替え中は mgr の管理コマンドとメトリクス取得が一時中断する。
上の確認と同じホストで、直前に確認した active 名を入力する。一度だけ実行する。

```bash
read -r -p '確認した active mgr 名 > ' active_mgr
if [[ -n "$active_mgr" ]] && ceph mgr dump -f json |
    jq -e --arg name "$active_mgr" '.available and .active_name == $name and (.standbys | length > 0)' >/dev/null
then
  ceph mgr fail "$active_mgr"
else
  echo 'mgr の状態を再確認すること。切り替えを中止した。'
fi
```

## 事後確認

PVE で `check_rbd_reclaim` を再実行し、新しい active が available になり、旧 active が standby に戻ることを確認する。
切り替え直後は処理中の要求がいったん消える。CSI の再試行を待ち、bastion で事前確認の 4 コマンドを再実行する。
少なくとも次のバックアップと削除を 1 回観測し、古い PV とスナップショットの削除待ちが解消し、
controller の再起動回数が増えず、新しい滞留がないことを確認する。

## 戻し方

恒久設定の変更はない。[Ceph の mgr 切り替え](https://docs.ceph.com/en/latest/mgr/administrator/)では
昇格先を指定できない。正常なら新しい active のまま運用する。
新しい mgr に固有の障害があれば、旧 mgr が standby に復帰したことと quorum を確認し、
新しい active 名で上の手順を再度判断する。旧 mgr に戻る保証はない。
active 不在、standby 不在、同じ滞留の再発時は切り替えを繰り返さず、mgr と OSD のログを調べる。
