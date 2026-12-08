#!/bin/sh
# apt の DPkg::Post-Invoke（/etc/apt/apt.conf.d/90tbnet-pad）から呼ぶ。
# カーネルの postinst の dkms は、その時点でヘッダがないと黙ってスキップする（Proxmox のヘッダの postinst は何もしない）。
# apt の後で、ヘッダのある最新カーネルだけを見て、検証済みのソースなのに DKMS 版がないか、initramfs より新しければ作り直す。
# apt を失敗させないように、常に 0 で終わる
set -u
PATH="/usr/sbin:/sbin:/usr/bin:/bin"
export PATH

src=$(find /usr/src -maxdepth 1 -type d -name 'thunderbolt-net-pad-*' 2>/dev/null | sort -V | tail -n1)
[ -n "$src" ] && [ -x "$src/tbnet-pad-gate.sh" ] || exit 0

k=$(for img in /boot/vmlinuz-*-pve; do
	kver=${img#/boot/vmlinuz-}
	if [ -e "$img" ] && [ -d "/lib/modules/$kver/build/include" ]; then echo "$kver"; fi
done | sort -V | tail -n1)
[ -n "$k" ] || exit 0

# 未検証のカーネルでは何もしない
(cd "$src" && ./tbnet-pad-gate.sh "$k" >/dev/null 2>&1) || exit 0

ko=$(find "/lib/modules/$k/updates/dkms" -name 'thunderbolt_net.ko*' 2>/dev/null | head -n1)
initrd="/boot/initrd.img-$k"
if [ -z "$ko" ] || [ "$(stat -c %Y "$ko")" -gt "$(stat -c %Y "$initrd" 2>/dev/null || echo 0)" ]; then
	echo "tbnet-pad: installing thunderbolt_net for $k and updating its initramfs"
	{ dkms autoinstall -k "$k" && update-initramfs -u -k "$k"; } ||
		echo "tbnet-pad: failed for $k (apt continues; see TbnetPadNotActive)"
fi
exit 0
