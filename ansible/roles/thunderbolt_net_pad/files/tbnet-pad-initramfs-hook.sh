#!/bin/sh
# /etc/initramfs-tools/hooks/tbnet-pad として置く。
# dkms は install のときに in-tree の thunderbolt_net.ko を kernel/drivers/net から退避する。
# initramfs-tools の MODULES=most は kernel/drivers/net にあるファイルの名前を拾うので、そのままだと initramfs に入らなくなる。
# 名前で足す（modules.dep の解決先が入る。DKMS 版があれば updates/dkms、なければ in-tree。入れるだけで、読み込み方は変わらない）
PREREQ=""
case "${1:-}" in
prereqs)
	echo "$PREREQ"
	exit 0
	;;
esac

# shellcheck source=/dev/null
. /usr/share/initramfs-tools/hook-functions
manual_add_modules thunderbolt_net
