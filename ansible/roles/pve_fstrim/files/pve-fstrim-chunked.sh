#!/bin/bash
# fstrim.service の ExecStart から呼ぶ。標準の `fstrim --listed-in /etc/fstab:/proc/self/mountinfo` は
# 1 つのファイルシステムを 1 回の FITRIM で全部捨てるので、空きが大きいとき（再起動直後など）に
# NVMe（Crucial P3 の QLC）へ discard が連続で入り、同じ NVMe 上の Ceph OSD（bluestore）の書き込み待ちが伸びる。
# このスクリプトは同じ対象を fstrim -o <offset> -l <長さ> で小さな区間に分け、実際に捨てた区間の後だけ休む。
#
# 使い方: pve-fstrim-chunked.sh [--chunk-mib N] [--sleep-sec N] [--dry-run] [MOUNTPOINT...]
#   --chunk-mib N   1 回に捨てる区間の長さ（MiB、既定 512）。
#                   ext4 のブロックグループ 128 MiB と、thin LV の discard 上限（DISC-MAX）64 MiB のどちらの倍数でもある値にする
#   --sleep-sec N   1 バイト以上捨てた区間の直後に休む秒数（既定 3）。0 B の区間では休まない
#   --dry-run       fstrim --dry-run で区間を順に回す。休まない（実際には何も捨てない）
#   MOUNTPOINT      対象を絞る（既定は /etc/fstab に載っていて、いま rw でマウントされているブロックデバイス上の FS すべて）
#
# -m（最小の長さ）は付けない。付けると ext4 が「このグループは捨て済み」の印（EXT4_MB_GRP_SET_TRIMMED）を残さなくなり、
# 2 回目以降の実行が速くならない。
#
# 終了コード: 0 = すべて成功 / 1 = 1 つ以上のマウントポイントで失敗（他のマウントポイントは続けて処理する） / 2 = 引数の誤り
set -euo pipefail

# fstrim と findmnt の出力を、ロケールに依らず同じ形で読む
export LC_ALL=C

chunk_mib=512
sleep_sec=3
dry_run=0
requested=()

usage() {
  sed -n '7,15p' "$0" | sed 's/^# \{0,1\}//'
}

log() {
  printf '%s\n' "$*"
}

die_usage() {
  printf 'pve-fstrim-chunked: %s\n' "$1" >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --chunk-mib)
      [ $# -ge 2 ] || die_usage "--chunk-mib needs a value"
      chunk_mib="$2"
      shift 2
      ;;
    --chunk-mib=*)
      chunk_mib="${1#*=}"
      shift
      ;;
    --sleep-sec)
      [ $# -ge 2 ] || die_usage "--sleep-sec needs a value"
      sleep_sec="$2"
      shift 2
      ;;
    --sleep-sec=*)
      sleep_sec="${1#*=}"
      shift
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    --)
      shift
      requested+=("$@")
      break
      ;;
    -*)
      die_usage "unknown option: $1"
      ;;
    *)
      requested+=("$1")
      shift
      ;;
  esac
done

[[ "$chunk_mib" =~ ^[1-9][0-9]*$ ]] || die_usage "--chunk-mib must be a positive integer: $chunk_mib"
[[ "$sleep_sec" =~ ^[0-9]+$ ]] || die_usage "--sleep-sec must be a non-negative integer: $sleep_sec"

chunk_bytes=$((chunk_mib * 1048576))

# 手で動かしたときや timer と重なったときに、同じ NVMe へ discard が二重に入らないようにする
if [ "$dry_run" -eq 0 ]; then
  exec 9>"${PVE_FSTRIM_LOCK:-/run/pve-fstrim-chunked.lock}"
  if ! flock -n 9; then
    log "another pve-fstrim-chunked is running, skipping"
    exit 0
  fi
fi

trap 'log "terminated by signal"; exit 143' TERM INT

now_us() {
  # EPOCHREALTIME はマイクロ秒（小数点の記号を除く）
  local t="${EPOCHREALTIME//[.,]/}"
  printf '%s' "$t"
}

# 対象のマウントポイントを 1 行ずつ「マウントポイント<TAB>デバイス<TAB>FS 種別」で出す。
# fstab に載っていて、いま rw でマウントされている、/dev/ 配下のデバイス上の FS だけ。
# swap、proc などの擬似 FS、マウントされていない nofail のエントリ、NFS などは、ここで外れる
list_targets() {
  local target mounted src fstype opts
  declare -A seen_target=()
  declare -A seen_dev=()

  while IFS= read -r target; do
    [ -n "$target" ] || continue
    [ -z "${seen_target[$target]:-}" ] || continue
    seen_target[$target]=1

    # /proc/self/mountinfo 由来（kernel）の現在の状態。fstab の SOURCE（UUID= など）ではなく実際のデバイスを使う
    mounted=$(findmnt -rn -M "$target" -o SOURCE,FSTYPE,OPTIONS 2> /dev/null | tail -n 1) || true
    [ -n "$mounted" ] || continue
    read -r src fstype opts <<< "$mounted"
    case "$src" in
      /dev/*) ;;
      *) continue ;;
    esac
    case ",${opts}," in
      *,rw,*) ;;
      *) continue ;;
    esac
    # 同じデバイスを別のマウントポイントで重ねてマウントしていても、1 回だけ捨てる
    if [ -n "${seen_dev[$src]:-}" ]; then
      # 標準出力は対象の一覧そのものなので、ログは標準エラーへ（どちらも journal に入る）
      log "skip mountpoint=${target} reason=same-device-as-${seen_dev[$src]}" >&2
      continue
    fi
    seen_dev[$src]="$target"
    printf '%s\t%s\t%s\n' "$target" "$src" "$fstype"
  done < <(findmnt -rn --fstab -o TARGET)
}

# デバイスのバイト数。fstrim.service のサンドボックス（PrivateDevices=no、SystemCallFilter=@system-service）でも
# 動くよう、デバイスを read-only で開く blockdev を先に使い、だめなら sysfs から読む lsblk に落とす
device_size_bytes() {
  local dev="$1" size
  if size=$(blockdev --getsize64 "$dev" 2> /dev/null) && [[ "$size" =~ ^[0-9]+$ ]]; then
    printf '%s' "$size"
    return 0
  fi
  if size=$(lsblk -bdnro SIZE "$dev" 2> /dev/null) && [[ "$size" =~ ^[0-9]+$ ]]; then
    printf '%s' "$size"
    return 0
  fi
  return 1
}

# 1 つのマウントポイントを、先頭から chunk_bytes ずつ捨てる。失敗したら 1 を返す
trim_mountpoint() {
  local mp="$1" dev="$2" fstype="$3"
  local size offset len out rc trimmed
  local total=0 nonzero=0 chunks=0 status=ok
  local started_us chunk_started_us chunk_us

  started_us=$(now_us)

  if ! size=$(device_size_bytes "$dev"); then
    log "error mountpoint=${mp} dev=${dev} fstype=${fstype} reason=cannot-get-device-size"
    return 1
  fi
  log "start mountpoint=${mp} dev=${dev} fstype=${fstype} size_bytes=${size} chunk_mib=${chunk_mib} sleep_sec=${sleep_sec} dry_run=${dry_run}"

  offset=0
  while [ "$offset" -lt "$size" ]; do
    len=$chunk_bytes
    if [ $((offset + len)) -gt "$size" ]; then
      len=$((size - offset))
    fi

    chunk_started_us=$(now_us)
    if [ "$dry_run" -eq 1 ]; then
      out=$(fstrim --dry-run -v --quiet-unsupported -o "$offset" -l "$len" "$mp" 2>&1) && rc=0 || rc=$?
    else
      out=$(fstrim -v --quiet-unsupported -o "$offset" -l "$len" "$mp" 2>&1) && rc=0 || rc=$?
    fi
    chunk_us=$(($(now_us) - chunk_started_us))
    chunks=$((chunks + 1))

    if [ "$rc" -ne 0 ]; then
      # ファイルシステムがデバイスより小さいとき（lvextend のあと resize2fs していないなど）、
      # ext4 は末尾より後ろの offset に EINVAL を返す。2 区間目以降なら、末尾に着いたものとして止める
      if [ "$offset" -gt 0 ] && [[ "$out" == *"Invalid argument"* ]]; then
        log "end mountpoint=${mp} offset_bytes=${offset} reason=past-end-of-filesystem(EINVAL)"
        break
      fi
      log "error mountpoint=${mp} offset_bytes=${offset} len_bytes=${len} rc=${rc} fstrim: ${out}"
      status=failed
      break
    fi

    if [[ "$out" =~ \(([0-9]+)\ bytes\)\ trimmed ]]; then
      trimmed="${BASH_REMATCH[1]}"
    elif [[ "$out" == *"(dry run) trimmed"* ]]; then
      trimmed=0
    elif [ -z "$out" ]; then
      # --quiet-unsupported は、discard に対応しない FS（EOPNOTSUPP）を黙って成功にする。出力が無いのはそのとき
      log "skip mountpoint=${mp} offset_bytes=${offset} reason=discard-not-supported"
      status=unsupported
      break
    else
      log "error mountpoint=${mp} offset_bytes=${offset} len_bytes=${len} reason=unparseable-fstrim-output output=${out}"
      status=failed
      break
    fi

    if [ "$trimmed" -gt 0 ]; then
      total=$((total + trimmed))
      nonzero=$((nonzero + 1))
    fi
    # 0 B の区間は何も出さない（数百行のログになる）。dry-run は区間の列挙そのものが目的なので出す
    if [ "$trimmed" -gt 0 ] || [ "$dry_run" -eq 1 ]; then
      log "chunk mountpoint=${mp} offset_mib=$((offset / 1048576)) len_mib=$((len / 1048576)) trimmed_bytes=${trimmed} took_ms=$((chunk_us / 1000))"
    fi

    offset=$((offset + len))
    # 実際に捨てた区間のあとだけ休む。最後の区間の後は休まない
    if [ "$trimmed" -gt 0 ] && [ "$dry_run" -eq 0 ] && [ "$sleep_sec" -gt 0 ] && [ "$offset" -lt "$size" ]; then
      sleep "$sleep_sec"
    fi
  done

  log "done mountpoint=${mp} dev=${dev} fstype=${fstype} status=${status} trimmed_bytes=${total} trimmed_mib=$((total / 1048576)) nonzero_chunks=${nonzero} chunks=${chunks} elapsed_sec=$((($(now_us) - started_us) / 1000000))"
  [ "$status" != failed ]
}

main() {
  local line mp dev fstype overall_started_us failed=0 count=0
  local -a targets=()
  local -a mount_lines=()

  overall_started_us=$(now_us)

  mapfile -t mount_lines < <(list_targets)

  if [ "${#requested[@]}" -gt 0 ]; then
    # 指定されたものだけ。fstab の対象にないものは無視せず、明示して止める
    local want found
    for want in "${requested[@]}"; do
      found=0
      for line in "${mount_lines[@]}"; do
        IFS=$'\t' read -r mp dev fstype <<< "$line"
        if [ "$mp" = "$want" ]; then
          targets+=("$line")
          found=1
          break
        fi
      done
      if [ "$found" -eq 0 ]; then
        log "error mountpoint=${want} reason=not-a-trim-target(fstab+rw+/dev)"
        failed=$((failed + 1))
      fi
    done
  else
    targets=("${mount_lines[@]}")
  fi

  if [ "${#targets[@]}" -eq 0 ] && [ "$failed" -eq 0 ]; then
    log "error reason=no-trim-targets-found"
    exit 1
  fi

  log "begin targets=${#targets[@]} chunk_mib=${chunk_mib} sleep_sec=${sleep_sec} dry_run=${dry_run}"
  for line in "${targets[@]}"; do
    IFS=$'\t' read -r mp dev fstype <<< "$line"
    count=$((count + 1))
    if ! trim_mountpoint "$mp" "$dev" "$fstype"; then
      failed=$((failed + 1))
    fi
  done
  log "finish targets=${count} failed=${failed} elapsed_sec=$((($(now_us) - overall_started_us) / 1000000))"

  [ "$failed" -eq 0 ]
}

main
