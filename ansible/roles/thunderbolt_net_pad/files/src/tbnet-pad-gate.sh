#!/bin/sh
# 対象カーネルの in-tree thunderbolt_net が、同梱ソースを検証したカーネルと同じソースかを調べる。
#   使い方: （allowed-srcversions のあるディレクトリで）./tbnet-pad-gate.sh <kver>
#   0  検証済み
#   77 未検証、または調べられない。dkms ではスキップ扱いになり、in-tree のドライバが残る（fail-open）
# dkms.conf の PRE_BUILD のほか、指標と apt のフックも判定に使う。
# 想定外の失敗で 77 以外を返すと、カーネルの postinst（apt）が失敗するので、set -e は付けない。
# このファイルに実行権限がないと、dkms は警告だけでビルドを続ける（ゲートが素通りになる）
set -u
PATH="/usr/sbin:/sbin:/usr/bin:/bin"
export PATH

kver="${1:-}"
[ -n "$kver" ] || { echo "tbnet-pad: no kernel version given, skipping"; exit 77; }

ko=$(find "/lib/modules/$kver/kernel/drivers/net/thunderbolt" -name 'thunderbolt_net.ko*' 2>/dev/null | head -n1)
# dkms 3.2.2 は install のときに in-tree の .ko をここへ退避（mv）する
if [ -z "$ko" ]; then
	ko=$(find "/var/lib/dkms/thunderbolt-net-pad/original_module/$kver" -maxdepth 2 \
		-name 'thunderbolt_net.ko*' ! -name '*.origin' 2>/dev/null | head -n1)
fi
[ -n "$ko" ] || { echo "tbnet-pad: no in-tree thunderbolt_net for $kver, skipping"; exit 77; }

sv=$(/usr/sbin/modinfo -F srcversion "$ko" 2>/dev/null) || sv=""
[ -n "$sv" ] || { echo "tbnet-pad: failed to read srcversion from $ko, skipping"; exit 77; }

if sed 's/#.*//; s/[[:space:]]*$//; /^[[:space:]]*$/d' ./allowed-srcversions 2>/dev/null | grep -qxF "$sv"; then
	echo "tbnet-pad: in-tree srcversion $sv for $kver is verified"
	exit 0
fi
echo "tbnet-pad: in-tree srcversion $sv for $kver is NOT verified, skipping (re-vendor the source)"
exit 77
