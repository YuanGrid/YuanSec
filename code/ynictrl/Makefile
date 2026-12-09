# code/ynictrl — YuanNIC-NM100-A（YN2X100GVU3PA）flash 烧写 / 管理工具 ynictrl
#   make            编译
#   make clean      清理
#   make install    安装到 $(PREFIX)/bin（默认 /usr/local/bin）
#   交叉编译：make CC=aarch64-linux-gnu-gcc

CC      ?= gcc
TARGET  := ynictrl
PREFIX  ?= /usr/local

# 和内核驱动共用的 ioctl 头文件
KINC    := ../kernel/include

CFLAGS  += -Wall -g -std=gnu99 -DNDEBUG
CFLAGS  += -I. -I$(KINC)
LDLIBS  += -lm

SRC  := control_main.c flash_access.c
OBJS := $(SRC:.c=.o)
DEPS := $(OBJS:.o=.d)

all: $(TARGET)

$(TARGET): $(OBJS)
	$(CC) $(LDFLAGS) -o $@ $^ $(LDLIBS)

%.o: %.c
	$(CC) $(CFLAGS) -MMD -MP -c $< -o $@

# 每次 make 都刷新版本号（内容不变时不改文件，不会触发重编）
build_version.h: FORCE
	@./revision_header.sh $@

control_main.o: build_version.h

install: $(TARGET)
	install -D -m 755 $(TARGET) $(DESTDIR)$(PREFIX)/bin/$(TARGET)

clean:
	rm -f $(OBJS) $(DEPS) build_version.h $(TARGET)

-include $(DEPS)

.PHONY: all clean install FORCE
