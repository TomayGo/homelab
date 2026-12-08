# SPDX-License-Identifier: GPL-2.0
# DKMS 用の外部ビルド。in-tree の drivers/net/thunderbolt/Makefile に当たる
obj-m := thunderbolt_net.o
thunderbolt_net-y := main.o trace.o

# Tracepoints need to know where to find trace.h
CFLAGS_trace.o := -I$(src)
