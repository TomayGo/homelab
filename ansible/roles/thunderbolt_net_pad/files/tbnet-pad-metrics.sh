#!/bin/bash
# thunderbolt_net のパディング（roles/thunderbolt_net_pad）の状態を node_exporter の textfile collector に書き出す。
# アラートは k8s/apps/kube-prometheus-stack/values.yaml の TbnetPadNotActive / TbnetPadDisabled。
# kernel ラベルは、稼働中のカーネルと、導入済みの最新カーネル（次の再起動で使う側）
set -u
PATH="/usr/sbin:/sbin:/usr/bin:/bin"
export PATH

# node_exporter の --collector.textfile.directory（ロール node_exporter）と合わせる
TEXTFILE_DIR=/var/lib/node_exporter/textfile_collector
PARAMS=/sys/module/thunderbolt_net/parameters
[ -d "$TEXTFILE_DIR" ] || exit 0

running=$(uname -r)
# ヘッダの有無は問わない（ヘッダのない新しいカーネルも、未導入として見えるようにする）
latest=$(for img in /boot/vmlinuz-*-pve; do
	if [ -e "$img" ]; then echo "${img#/boot/vmlinuz-}"; fi
done | sort -V | tail -n1)
kernels=$(printf '%s\n' "$running" "$latest" | sed '/^$/d' | sort -uV)
src=$(find /usr/src -maxdepth 1 -type d -name 'thunderbolt-net-pad-*' 2>/dev/null | sort -V | tail -n1)

# DKMS 版があり、initramfs がそれより後に作られていれば 1（起動時は initramfs から読み込まれる）
dkms_installed() {
	local k=$1 ko initrd="/boot/initrd.img-$1"
	ko=$(find "/lib/modules/$k/updates/dkms" -name 'thunderbolt_net.ko*' 2>/dev/null | head -n1)
	if [ -n "$ko" ] && [ -e "$initrd" ] && [ "$(stat -c %Y "$initrd")" -ge "$(stat -c %Y "$ko")" ]; then
		echo 1
	else
		echo 0
	fi
}

intree_verified() {
	if [ -n "$src" ] && (cd "$src" && ./tbnet-pad-gate.sh "$1" >/dev/null 2>&1); then
		echo 1
	else
		echo 0
	fi
}

write_metrics() {
	local loaded=0 enabled=0 frames=0 k
	if [ -e "$PARAMS/pad_crc_hole" ]; then
		loaded=1
		[ "$(cat "$PARAMS/pad_crc_hole")" = Y ] && enabled=1
		frames=$(cat "$PARAMS/pad_count")
	fi
	echo "# HELP tbnet_pad_module_loaded Whether the loaded thunderbolt_net is the padding build."
	echo "# TYPE tbnet_pad_module_loaded gauge"
	echo "tbnet_pad_module_loaded $loaded"
	echo "# HELP tbnet_pad_enabled Whether pad_crc_hole is Y (0 when the padding build is not loaded)."
	echo "# TYPE tbnet_pad_enabled gauge"
	echo "tbnet_pad_enabled $enabled"
	echo "# HELP tbnet_pad_frames_total Tx frames padded since the module was loaded."
	echo "# TYPE tbnet_pad_frames_total counter"
	echo "tbnet_pad_frames_total $frames"
	echo "# HELP tbnet_pad_dkms_installed Whether the DKMS build is installed and the initramfs is not older than it."
	echo "# TYPE tbnet_pad_dkms_installed gauge"
	for k in $kernels; do
		echo "tbnet_pad_dkms_installed{kernel=\"$k\"} $(dkms_installed "$k")"
	done
	echo "# HELP tbnet_pad_intree_verified Whether the in-tree thunderbolt_net srcversion is in allowed-srcversions."
	echo "# TYPE tbnet_pad_intree_verified gauge"
	for k in $kernels; do
		echo "tbnet_pad_intree_verified{kernel=\"$k\"} $(intree_verified "$k")"
	done
}

# node_exporter が読みかけのファイルを拾わないように、別名（*.prom で終わらない名前）で書いてから置き換える
tmp="$TEXTFILE_DIR/tbnet_pad.prom.$$"
if write_metrics >"$tmp"; then
	chmod 0644 "$tmp"
	mv -f "$tmp" "$TEXTFILE_DIR/tbnet_pad.prom"
else
	rm -f "$tmp"
	exit 1
fi
