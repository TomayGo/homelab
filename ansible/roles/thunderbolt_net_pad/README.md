# thunderbolt_net_pad

`thunderbolt_net` の送信側で、253〜256B のフレームを 260B にパディングする DKMS モジュール（`thunderbolt-net-pad`）。3 台の USB4 メッシュでは、この長さのフレームが受信側で CRC エラーとして捨てられる（2026-12-08 に ping で再現）。

適用、検証、カーネル更新、ロールバックの手順は `docs/phase5.md` の「thunderbolt-net のパディング」。

## 同梱ソースの出所

`files/src/{main.c,trace.c,trace.h}` は Linux カーネルのソース（GPL-2.0。各ファイルの SPDX のとおり）に Proxmox のカーネルパッチを適用したもの。`files/src/patches/0001-pad-253-256.patch` と `files/src/Makefile` も GPL-2.0。

- `pve-kernel.git` の `7.0.14-37`（コミット `6e9755580e36c2dabd274b615510441215f51e55`）が指す `mirror_ubuntu-kernels.git` のタグ `Ubuntu-7.0.0-60.60`（`f99a8fe58a62e3a801b4d41edc5916086fb476b2`）の `drivers/net/thunderbolt/`
- 上記の `main.c`（blob `d75db015299391ff6bd8af1f5554d0b93a4e193c`）に `pve-kernel.git` の `patches/kernel/0940-net-thunderbolt-Prevent-Tx-descriptor-leak-in-tbnet_.patch` を適用した。送信失敗時のディスクリプタの返却漏れを直す変更で、253〜256B の CRC 対策は含まない。下表は適用後の値。
- upstream の v7.0.14 は使わない。Proxmox の版には teardown の順序などの修正が入っていて、v7.0.14 を同梱すると黙って巻き戻る

| ファイル | git blob |
|---|---|
| `main.c` | `42304ecfc303069de6869ed95da7b2f057167117` |
| `trace.c` | `1b1499520a441ea8d19c18a87e0d7b2b3e0ea9e1` |
| `trace.h` | `9626eadaebb978ba0f29de2d1e4753794ee2d45b` |

## パッチ

- `frame.size`（DMA の長さ）だけを 260 にする。`hdr->frame_size`、`skb->len`、チェックサムは変えない。受信側は `hdr->frame_size` で切り詰めるので、パッチのない相手とも通信できる
- 分割ループの後の共通の末尾に入れてある。TSO では 1 つの skb が最大 64KB になり、末尾が該当する長さになるのは「4084×k + 241〜244B」（k = 0〜15）のどれもあり得るが、すべてに効く
- パラメータ：`pad_crc_hole`（0644、実行中に切り替えられる）、`pad_count`（0444、パディングした数）

## DKMS まわりの前提

dkms 3.2.2-1~deb13u1 と initramfs-tools 0.148 のスクリプトを読んで確かめた内容（実機では未確認）。

- `dkms install` は、in-tree の `thunderbolt_net.ko` を `/var/lib/dkms/thunderbolt-net-pad/original_module/<kver>/<arch>/` へ移す（`dkms remove` で戻る）。ゲートはこの退避先も見る
- 移したあとの `MODULES=most` の initramfs は `thunderbolt_net` を拾わないので、`/etc/initramfs-tools/hooks/tbnet-pad` で名前で足す
- ゲート（`tbnet-pad-gate.sh`、`PRE_BUILD`）は、in-tree の srcversion が `allowed-srcversions` になければ 77 を返す。dkms はスキップ扱いにし、apt は失敗しない（fail-open）

## ソースの差し替え

新しいカーネルの in-tree の srcversion が `tbnet_pad_allowed_srcversions` にないとき（`TbnetPadNotActive`、`tbnet_pad_intree_verified` が 0）に行う。

1. 新しいカーネルに対応する `pve-kernel.git` のコミットから、`submodules/ubuntu-kernel` のタグを調べる
2. ソースを取り直す（転送量が大きい）。取ったあと `git hash-object` で上流の blob と一致することを確かめる

   ```sh
   git clone --depth 1 --no-checkout --branch <タグ> https://git.proxmox.com/git/mirror_ubuntu-kernels.git k
   for f in main.c trace.c trace.h; do git -C k show HEAD:drivers/net/thunderbolt/$f > $f; done
   git -C k ls-tree HEAD drivers/net/thunderbolt/
   ```

   `pve-kernel.git` の対象コミットで `git grep -l 'drivers/net/thunderbolt/' -- patches/kernel` を実行し、該当するパッチを番号順に適用する（この 3 ファイルだけを変更するパッチなら、取り出したディレクトリで `patch -p4 < <パッチのパス>`）。適用後も `git hash-object` でパッチの index 行と照合する。

3. `patch --dry-run -p1 < patches/0001-pad-253-256.patch` を確かめる。upstream の v7.2 以降の形（`tb_ring_frame_size()` など）に変わっていたら、パッチの `frame.size` の参照を合わせる
4. この README のタグと blob を直し、`tbnet_pad_allowed_srcversions` を新しいカーネルの値に**置き換え**（足さない）、`tbnet_pad_version` を上げる

   ```sh
   modinfo -F srcversion /lib/modules/<新kver>/kernel/drivers/net/thunderbolt/thunderbolt_net.ko
   ```

新しいカーネルをインストールした後、再起動前に 1 台ずつ適用する。ロールは旧 DKMS を全カーネルから削除する。稼働中のモジュールはそのままだが、古いカーネルで再起動すると in-tree に戻る。最新のインストール済みカーネルが未検証の場合も、旧 DKMS の削除と initramfs の更新後に検証で失敗するので、先行適用しない。
