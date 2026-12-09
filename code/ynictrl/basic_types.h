/*
 * Copyright (c) 2026 苏州垣易科技有限公司 (YuanGrid)
 *
 * basic_types.h - ynictrl 使用的基本类型和返回码
 */
#ifndef _BASIC_TYPES_H_
#define _BASIC_TYPES_H_

#include <stdint.h>

typedef uint8_t  u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;

#define XST_SUCCESS     0L
#define XST_FAILURE     1L

#ifndef TRUE
#define TRUE            1U
#endif
#ifndef FALSE
#define FALSE           0U
#endif

#endif /* _BASIC_TYPES_H_ */
