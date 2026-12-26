/*
 * 软件假设备（单元测试用）：在进程内模拟 S1-2 的引擎环侧行为
 *
 * 一个后端、多个环。环内存在进程内用 MAP_SHARED|MAP_ANONYMOUS 分配：fork 之后父子共享同一份
 * 内存，所以「子进程误用继承来的环会写坏父进程」这个坑在测试里是真实存在的，而不是被 COW
 * 掩盖掉。
 *
 * 假设备做的事和 RTL 的环控制器一致：
 *   读 doorbell 的 producer → 按顺序取描述符 → 边界检查 → 回环算法原样搬数据 →
 *   写完成记录（相位位最后写；第一圈相位 1） → 每绕回一圈翻转相位。
 *
 * 完成顺序可以配成 FIFO / LIFO / 手动，用来验证「乱序完成按 tag 配对」。
 *
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef FAKE_DEVICE_H
#define FAKE_DEVICE_H

#include <stdint.h>

#include "ring_library.h"

/* 完成顺序 */
enum yuan_fake_policy {
	YUAN_FAKE_FIFO = 0,     /* 按提交顺序完成（默认） */
	YUAN_FAKE_LIFO = 1,     /* 全部取完，按相反顺序完成 */
	YUAN_FAKE_MANUAL = 2    /* 只取描述符，由测试调 yuan_ring_fake_complete 决定完成几条 */
};

/* 假设备后端（单例，可以同时建多个环） */
const struct yuan_ring_backend *yuan_ring_fake_backend(void);

void yuan_ring_fake_set_policy(struct yuan_ring *ring, int policy);

/* 手动完成：先把新提交的描述符取进来，再完成 n 条（lifo != 0 从最新的开始） */
int yuan_ring_fake_complete(struct yuan_ring *ring, unsigned n, int lifo);

/* 已经完成的请求数 */
uint32_t yuan_ring_fake_completed(const struct yuan_ring *ring);

#endif /* FAKE_DEVICE_H */
