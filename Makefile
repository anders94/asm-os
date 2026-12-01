# asm-os build
BUILD   := build
NASM    := nasm
NASMFLAGS := -Iinclude/ -Ikernel/ -w-reloc-abs-dword -w-reloc-rel-dword

KSRC    := $(shell find kernel -name '*.asm') $(wildcard include/*.inc)

all: $(BUILD)/asmos.img

$(BUILD):
	mkdir -p $@

$(BUILD)/BOOTX64.EFI: boot/efi.asm include/bootinfo.inc | $(BUILD)
	$(NASM) -f bin -Iinclude/ $< -o $@ -l $(BUILD)/efi.lst

$(BUILD)/kernel.o: $(KSRC) | $(BUILD)
	$(NASM) -f elf64 $(NASMFLAGS) kernel/kernel.asm -o $@ -l $(BUILD)/kernel.lst

$(BUILD)/kernel.elf: $(BUILD)/kernel.o kernel/linker.ld
	ld -n -nostdlib --no-warn-rwx-segments -z max-page-size=4096 -T kernel/linker.ld $< -o $@

$(BUILD)/kernel.bin: $(BUILD)/kernel.elf
	objcopy -O binary $< $@

$(BUILD)/asmos.img: $(BUILD)/BOOTX64.EFI $(BUILD)/kernel.bin tools/mkimage.sh tools/mkfat.py $(shell find rootfs)
	tools/mkimage.sh $@ $(BUILD)/BOOTX64.EFI $(BUILD)/kernel.bin rootfs

run: $(BUILD)/asmos.img
	tools/run-qemu.sh $<

debug: $(BUILD)/asmos.img
	GDB=1 tools/run-qemu.sh $<

test: $(BUILD)/asmos.img
	python3 tools/test.py $<

incus: $(BUILD)/asmos.img
	tools/incus-deploy.sh $<

fsck: $(BUILD)/asmos.img
	tools/fsck.sh $<

clean:
	rm -rf $(BUILD)

.PHONY: all run debug test incus fsck clean
