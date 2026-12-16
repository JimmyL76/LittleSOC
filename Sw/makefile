# software build for the LittleRISC-V cpu inside LittleSOC
# run from this directory under wsl:  make TARGET=smoke
#
# outputs in $(BUILD_DIR): .elf .bin .dump .mem
# the .mem file is what memory.sv reads as instr.mem (one 32-bit word per line)

PREFIX  ?= riscv64-unknown-elf-
CC      = $(PREFIX)gcc
OBJCOPY = $(PREFIX)objcopy
OBJDUMP = $(PREFIX)objdump

TARGET    ?= smoke
SRCS      ?= start.s $(TARGET).c
BUILD_DIR ?= Build

# word converter from the LittleRISC-V submodule
BIN2MEM ?= ../LittleRISC-V/Test/binToRead.py

# -march=rv32im       hardware mul, no divide. check_dump.sh rejects every other m op
# -O2                 same level for the cpu baseline and the host program (decision D4)
# -nostdlib           no libc. there is deliberately no -lgcc either, so a software
#                     multiply or divide fails at link time instead of quietly slowing the baseline
# -fno-tree-loop-distribute-patterns  stops gcc turning loops into memset or memcpy calls
CFLAGS = -march=rv32im -mabi=ilp32 -O2 -nostdlib -ffreestanding \
         -fno-tree-loop-distribute-patterns -fno-asynchronous-unwind-tables \
         -Wall -Wextra -g -T link.ld -Wl,--no-warn-rwx-segments

all: $(BUILD_DIR)/$(TARGET).mem check

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(BUILD_DIR)/$(TARGET).elf: $(SRCS) link.ld $(wildcard *.h) | $(BUILD_DIR)
	$(CC) $(CFLAGS) -o $@ $(SRCS)

$(BUILD_DIR)/$(TARGET).bin: $(BUILD_DIR)/$(TARGET).elf
	$(OBJCOPY) -O binary $< $@

# no -S here, so source text cannot be mistaken for instructions by check_dump.sh
$(BUILD_DIR)/$(TARGET).dump: $(BUILD_DIR)/$(TARGET).elf
	$(OBJDUMP) -d -z $< > $@

$(BUILD_DIR)/$(TARGET).mem: $(BUILD_DIR)/$(TARGET).bin
	python3 $(BIN2MEM) $< -o $@

check: $(BUILD_DIR)/$(TARGET).dump $(BUILD_DIR)/$(TARGET).bin
	sh check_dump.sh $(BUILD_DIR)/$(TARGET).dump $(BUILD_DIR)/$(TARGET).bin

clean:
	rm -f $(BUILD_DIR)/$(TARGET).elf $(BUILD_DIR)/$(TARGET).bin $(BUILD_DIR)/$(TARGET).dump $(BUILD_DIR)/$(TARGET).mem

.PHONY: all check clean
