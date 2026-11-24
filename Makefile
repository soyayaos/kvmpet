# make        build the binary zig-out/bin/kvmpet
# make run    run it in a bare KVM machine; the pet answers at http://127.0.0.1:8080/
#             (another host port: make run PORT=9000; quit QEMU with Ctrl-A, then X)
# make clean  remove everything that was built

PORT   ?= 8080
KVER   ?= $(shell uname -r)
KERNEL ?= /boot/vmlinuz-$(KVER)

ROOT  := zig-out/initramfs
IMAGE := zig-out/initramfs.cpio

.PHONY: build image run clean

build:
	zig build -Doptimize=small

# The machine image is an initramfs holding only the binary (as /init) and the network
# card driver. Distribution kernels build virtio-net as a module, so it goes in with its
# dependencies in load order (00.ko, 01.ko, …). With the driver built in, the list is empty.
image: build
	rm -rf $(ROOT)
	mkdir -p $(ROOT)/modules
	cp zig-out/bin/kvmpet $(ROOT)/init
	@i=0; \
	for ko in $$(/sbin/modprobe -S $(KVER) --show-depends virtio_net | awk '$$1 == "insmod" { print $$2 }'); do \
		out=$(ROOT)/modules/$$(printf %02d $$i).ko; \
		case $$ko in \
			*.xz) xz -dc $$ko > $$out ;; \
			*.zst) zstd -dc $$ko > $$out ;; \
			*.gz) gzip -dc $$ko > $$out ;; \
			*) cp $$ko $$out ;; \
		esac; \
		i=$$((i + 1)); \
	done
	cd $(ROOT) && find . | cpio -o -H newc --quiet > ../initramfs.cpio

# The kernel comes from the host. If another hypervisor holds KVM (a running VirtualBox
# machine, for example), QEMU falls back to software emulation: slower, otherwise the same.
run: image
	@test -r $(KERNEL) || { echo "Cannot read the kernel $(KERNEL). Point to your own: make run KERNEL=path" >&2; exit 1; }
	qemu-system-x86_64 -accel kvm -accel tcg -m 128M -nographic -no-reboot \
		-kernel $(KERNEL) -initrd $(IMAGE) \
		-append "console=ttyS0 quiet" \
		-netdev user,id=net0,hostfwd=tcp:127.0.0.1:$(PORT)-:8080 \
		-device virtio-net-pci,netdev=net0

clean:
	rm -rf zig-out .zig-cache
