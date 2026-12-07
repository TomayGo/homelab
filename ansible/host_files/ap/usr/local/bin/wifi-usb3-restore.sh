#!/bin/bash
# USB 2（480M）で認識された 5GHz / 6GHz の Wi-Fi ドングルを USB 3 に戻す。root で実行する。
#
# 原因（2026-09-28 から確認）: rtw88 / rtw89 は USB 3 への切り替えを一度試すと、チップの
# REG_PAD_CTRL2（0xc4）に試行済みの印を残す。VM を停止してから起動すると（再起動とは違い）
# チップは電源が入ったまま印を持って USB 2 でつながり、ドライバは「USB 2 のポートだ」と判断して
# 二度と切り替えない。そこで debugfs から印を消してドライバを読み直し、probe で切り替えを
# やり直させる。電源は切らないので、8852CU が CD-ROM モードになることはない。
#   5GHz RTL8812BU / rtw88: 印は bit19:18 == 2（U3）
#   6GHz RTL8852CU / rtw89: 印は bit15:8 == 0x0f（MATCH_CNT）
# 9/28、10/30、11/04、12/05 の停止→起動はいずれも 480M のままで、自力で USB 3 に上がった例はない。
#
# 使い方（モード）:
#   check  調べるだけ。何も変えない
#   boot   wifi-usb3-restore.service から（hostapd より前）。hostapd には触らない
#   auto   wifi-watchdog から。hostapd を止めて直す。1 ブートあたりの回数に上限がある
#   apply  手で実行する。hostapd を止めて直す（上限なし）。動いていた hostapd は起動し直す
#          hostapd を起動し直すので、hostapd_cli で一時的に変えた設定は戻る
#
# 終了コード:
#   0  直すものなし          10 直す対象あり（check のみ）   20 読み直して USB 3 に戻った
#   2  読み直したが USB 2 のまま   1 エラー
#   3  ほかのドライバ読み直しと重なったので何もしない
#   4  自動実行を見送った（回数の上限、または前のブートで読み直しが終わらなかった）
#
# 排他: wifi-watchdog と同じ /run/lock/wifi-ap-driver.lock を取る。ロックを持った wifi-watchdog から
#       呼ぶときは WIFI_AP_LOCK_HELD=1 を渡す（同じファイルを開き直すと自分自身を待ってしまう）
# 記録: journalctl -t wifi-usb3-restore
set -u
MODE=${1:-check}

IF5=wlxd056f28908dc
IF6=wlxccbabd331008
ID5=0411:03d0         # RTL8812BU（Buffalo）
ID6=35bc:0102         # RTL8852CU
ID6_CDROM=0bda:1a2b   # RTL8852CU の CD-ROM モード（usb_modeswitch が切り替える前）
MODS5=(rtw88_8822bu rtw88_8822b rtw88_usb rtw88_core)              # 外す順。先頭を読み込み直す
MODS6=(rtw89_8852cu_git rtw89_8852c_git rtw89_usb_git rtw89_core_git)

LOCK=/run/lock/wifi-ap-driver.lock
LOCK_WAIT=60            # apply がロックを待つ秒数（boot は 10 秒、auto は待たない）
RUNDIR=/run/wifi-usb3-restore           # ブートごとの記録（attempts、通知済みの印）
STATEDIR=/var/lib/wifi-usb3-restore     # ブートをまたぐ記録（読み直し中の印 inflight）
MAX_AUTO=2              # boot と auto を合わせた、1 ブートあたりの読み直しの上限
AUTO_INTERVAL=1800      # auto が前回の読み直しから空ける秒数
WAIT_IFACE=60           # boot: ドングルのインターフェースが出るのを待つ秒数
WAIT_USB3=30            # 読み直した後、USB 3 で付き直すのを待つ秒数

case "$MODE" in
    check|boot|auto|apply) ;;
    *) echo "usage: $0 [check|boot|auto|apply]" >&2; exit 1 ;;
esac

# $1=優先度（info / warning / err）。check と端末からの実行は画面へ、それ以外は journal へ
log() {
    local pri=$1; shift
    if [ "$MODE" = check ] || [ -t 1 ]; then
        echo "$*"
    fi
    if [ "$MODE" != check ]; then
        logger -t wifi-usb3-restore -p "daemon.$pri" -- "$*"
    fi
}

# auto は 2 分ごとに走るので、同じ内容はブートごとに 1 回だけ記録する。$1=印の名前
once() {
    [ "$MODE" = auto ] || return 0
    mkdir -p "$RUNDIR"
    [ -e "$RUNDIR/notified-$1" ] && return 1
    touch "$RUNDIR/notified-$1"
}

boot_id() { cat /proc/sys/kernel/random/boot_id; }
speed() { cat "/sys/class/net/$1/device/../speed" 2>/dev/null; }
dbgdir() { echo "/sys/kernel/debug/ieee80211/$(basename "$(readlink -f "/sys/class/net/$1/phy80211")")/$2"; }
read_c4() { echo "c4 4" > "$1/read_reg" 2>/dev/null && grep -o '0x[0-9a-f]*$' "$1/read_reg"; }

# $1=vid:pid の USB デバイスがつながっていれば 0
usb_present() {
    local d
    for d in /sys/bus/usb/devices/*; do
        [ -f "$d/idVendor" ] || continue
        [ "$(cat "$d/idVendor"):$(cat "$d/idProduct")" = "$1" ] && return 0
    done
    return 1
}

# $1=5 または 6。直すなら FIX5 / FIX6 に 0xc4 へ書く値を入れる
FIX5=""; FIX6=""; ERR=0
PLAN=()   # 直す内容。読み直してよいと決まってから記録する（auto が上限に達した後、2 分ごとに同じ行を出さない）
inspect() {
    local band=$1 ifc drv s v
    if [ "$band" = 5 ]; then ifc=$IF5; drv=rtw88; else ifc=$IF6; drv=rtw89; fi

    if [ ! -e "/sys/class/net/$ifc" ]; then
        if [ "$band" = 6 ] && usb_present "$ID6_CDROM"; then
            once cdrom && log warning "6GHz: 8852CU が CD-ROM モード（$ID6_CDROM）のまま。usb_modeswitch の切り替えを待つ"
        elif [ "$MODE" != auto ]; then
            log info "${band}GHz: $ifc が無い（ドングルが外れている、または持ち出しモード）"
        fi
        return 0
    fi

    s=$(speed "$ifc")
    if [ "$s" != 480 ]; then
        [ "$MODE" = auto ] || log info "${band}GHz $ifc: ${s:-?}M"
        return 0
    fi

    v=$(read_c4 "$(dbgdir "$ifc" "$drv")")
    if [ -z "$v" ]; then
        once "readerr$band" && log err "${band}GHz $ifc: 480M だが PAD_CTRL2 を読めない（root で実行しているか、debugfs があるか）"
        ERR=1
        return 0
    fi
    if [ "$band" = 5 ]; then
        if [ $(( (v >> 18) & 3 )) -eq 2 ]; then
            FIX5=$(printf "0x%08x" $(( (v & ~(3 << 18)) | (1 << 18) )))
            PLAN+=("5GHz $ifc: 480M、PAD_CTRL2=$v（試行済みの印あり）→ $FIX5 にして rtw88 を読み直す")
        else
            # 印がないのに 480M: 前回の読み直しで印は消せたが modprobe -r に失敗した、など。
            # 読み直せばドライバが自分で切り替えを試す（回数の上限は印ありの場合と共通）
            FIX5=nowrite
            PLAN+=("5GHz $ifc: 480M だが試行済みの印がない（PAD_CTRL2=$v、切り替えモード=$(( (v >> 18) & 3 ))）→ rtw88 の読み直しだけ行う")
        fi
    else
        if [ $(( (v >> 8) & 0xff )) -eq 15 ]; then
            FIX6=$(printf "0x%08x" $(( v & ~0xff00 )))
            PLAN+=("6GHz $ifc: 480M、PAD_CTRL2=$v（試行済みの印あり）→ $FIX6 にして rtw89 を読み直す")
        else
            FIX6=nowrite
            PLAN+=("6GHz $ifc: 480M だが試行済みの印がない（PAD_CTRL2=$v、MATCH_CNT=$(( (v >> 8) & 0xff ))）→ rtw89 の読み直しだけ行う")
        fi
    fi
}

# boot: つながっているドングルのインターフェースが出そろうまで待つ。ドライバは probe で
# USB 3 への切り替えを試し、成功すると USB 3 側で付き直してからインターフェースを作る
wait_ifaces() {
    local missing=""
    udevadm settle -t 30 || true
    for _ in $(seq "$WAIT_IFACE"); do
        missing=""
        usb_present "$ID5" && [ ! -e "/sys/class/net/$IF5" ] && missing="$missing 5GHz"
        { usb_present "$ID6" || usb_present "$ID6_CDROM"; } && [ ! -e "/sys/class/net/$IF6" ] && missing="$missing 6GHz"
        [ -z "$missing" ] && break
        sleep 1
    done
    [ -n "$missing" ] && log warning "${WAIT_IFACE} 秒待っても${missing} のインターフェースが出ない。出ているものだけ調べる"
    udevadm settle -t 10 || true
    sleep 2
}

take_lock() {
    [ "${WIFI_AP_LOCK_HELD:-}" = 1 ] && return 0
    exec 9> "$LOCK"
    case "$MODE" in
        auto) flock -n 9 ;;
        boot) flock -w 10 9 ;;   # 起動直後に持つ者はいない。長く待つと unit のタイムアウトに近づく
        *)    flock -w "$LOCK_WAIT" 9 ;;
    esac
}

# boot / auto のときに読み直してよいか。だめなら 4 を返す
may_reload() {
    local prev_boot prev_rest n last
    if [ -f "$STATEDIR/inflight" ]; then
        read -r prev_boot prev_rest < "$STATEDIR/inflight"
        if [ "$prev_boot" != "$(boot_id)" ]; then
            # 読み直しの途中で VM が落ちた（kernel.panic=10 の再起動を含む）。繰り返さないよう、
            # 人が apply を実行して成功するまで自動では読み直さない
            if [ "$MODE" = apply ]; then
                log warning "前のブートの読み直しが終わっていない（$prev_rest）。apply なので続ける"
                return 0
            fi
            once inflight && log err "前のブートで読み直しが終わらないまま止まった（$prev_rest）。自動では読み直さない。原因を確かめてから apply を手で実行する"
            return 4
        fi
        log warning "このブートの前回の読み直しが途中で止まっている（$prev_rest）"
    fi
    [ "$MODE" = apply ] && return 0

    n=0
    [ -f "$RUNDIR/attempts" ] && n=$(wc -l < "$RUNDIR/attempts")
    if [ "$n" -ge "$MAX_AUTO" ]; then
        once maxed && log err "このブートで ${n} 回読み直したが USB 3 に戻らない。自動ではもう読み直さない（apply で手動実行）"
        return 4
    fi
    if [ "$MODE" = auto ] && [ "$n" -gt 0 ]; then
        last=$(( $(date +%s) - $(stat -c %Y "$RUNDIR/attempts") ))
        if [ "$last" -lt "$AUTO_INTERVAL" ]; then
            once "interval$n" && log info "前回の読み直しから ${last} 秒。${AUTO_INTERVAL} 秒たつまで待つ"
            return 4
        fi
    fi
    return 0
}

# 印を消してドライバを読み直す。0xc4 への書き込みは hostapd を止める前に行う（2026-09-28 から手で
# 実行してきた順）。boot ではインターフェースが down のまま書くことになるが、rtw88-ap 7.0.14 と
# rtw89 7.2 のソースでは、どちらも probe の中で電源を入れる前に 0xc4 を読み書きしており
# （rtw_usb_switch_mode / rtw89_usb_switch_mode）、debugfs の read_reg / write_reg にも電源状態の
# 確認はない。実機の down 状態で書いて戻ることは未確認（2026-12-07 時点）
reload() {
    local was_active=0 result ok=1
    mkdir -p "$STATEDIR" "$RUNDIR"
    echo "$(boot_id) $(date -Is) $MODE" > "$STATEDIR/inflight"
    sync "$STATEDIR/inflight"
    [ "$MODE" = apply ] || echo "$(date -Is) $MODE" >> "$RUNDIR/attempts"

    case "$FIX5" in ''|nowrite) ;; *) echo "c4 $FIX5 4" > "$(dbgdir "$IF5" rtw88)/write_reg" ;; esac
    case "$FIX6" in ''|nowrite) ;; *) echo "c4 $FIX6 4" > "$(dbgdir "$IF6" rtw89)/write_reg" ;; esac

    if [ "$MODE" != boot ] && systemctl is-active -q hostapd; then
        was_active=1
        systemctl stop hostapd
        # 止めるときに segfault することがある（2026-12 までに十数回）。次の起動は正常なので記録だけ
        result=$(systemctl show -p Result --value hostapd)
        [ "$result" = success ] || log warning "hostapd の停止結果: $result（停止時の segfault は既知）"
    fi

    if [ -n "$FIX5" ]; then
        modprobe -r "${MODS5[@]}" || log err "modprobe -r ${MODS5[*]} に失敗"
        modprobe "${MODS5[0]}" || log err "modprobe ${MODS5[0]} に失敗"
    fi
    if [ -n "$FIX6" ]; then
        modprobe -r "${MODS6[@]}" || log err "modprobe -r ${MODS6[*]} に失敗"
        modprobe "${MODS6[0]}" || log err "modprobe ${MODS6[0]} に失敗"
    fi

    # 切り替えが効けば、USB 2 での probe の後に外れて USB 3 で付き直す
    for _ in $(seq "$WAIT_USB3"); do
        ok=1
        [ -n "$FIX5" ] && [ "$(speed "$IF5")" != 5000 ] && ok=0
        [ -n "$FIX6" ] && [ "$(speed "$IF6")" != 5000 ] && ok=0
        [ "$ok" = 1 ] && break
        sleep 1
    done
    udevadm settle -t 10 || true
    rm -f "$STATEDIR/inflight"

    [ -n "$FIX5" ] && log info "5GHz $IF5: 読み直し後 $(speed "$IF5" || echo ?)M"
    [ -n "$FIX6" ] && log info "6GHz $IF6: 読み直し後 $(speed "$IF6" || echo ?)M"

    if [ "$was_active" = 1 ]; then
        systemctl start hostapd
        sleep 5
        log info "hostapd: $(systemctl is-active hostapd)"
    fi

    if [ "$ok" = 1 ]; then
        log info "USB 3 に戻った（${MODE}）"
        return 20
    fi
    log err "読み直したが USB 2 のまま（${MODE}）"
    return 2
}

if [ "$MODE" = boot ]; then
    # boot は hostapd より前に動く前提。hostapd が動いているなら止めずに apply を使う
    if systemctl is-active -q hostapd; then
        log err "hostapd が動いている。boot は hostapd の起動前専用（手で直すなら apply）"
        exit 1
    fi
    wait_ifaces
fi

if [ "$MODE" != check ]; then
    if ! take_lock; then
        [ "$MODE" = auto ] || log warning "ほかのドライバ読み直しが終わらないので何もしない"
        exit 3
    fi
fi

inspect 5
inspect 6

if [ -z "$FIX5$FIX6" ]; then
    [ "$MODE" = auto ] || log info "直すものはない（USB 3 で動いているか、ドングルがない）"
    exit "$ERR"
fi
if [ "$MODE" = check ]; then
    printf '%s
' "${PLAN[@]}"
    echo "（確認のみ。直すには apply を付ける。apply は hostapd を止めるので全バンドが 15〜20 秒切れる）"
    exit 10
fi

may_reload || exit $?
for p in "${PLAN[@]}"; do log info "$p"; done
reload
exit $?
