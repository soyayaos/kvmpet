# kvmpet

A virtual pet that lives in a virtual machine and feeds on network packets.

It is a single static Zig binary of about 29 KB, with no libc and no dependencies.
In a bare KVM machine that holds nothing but a Linux kernel and this file, it runs as
the only process (PID 1): it loads the network card driver, brings the network up and
answers over HTTP.

```
$ curl http://127.0.0.1:8080/

   /\_/\     Muffin
  ( o.o )    generation 1, age 0 s
   > ^ <     calm

  food  [######----]  64
  mood  [######----]  60

  Packets eaten: 4. Visits: 1.
  Thinks: "Haven't crashed once today. Proud of myself."

  Food is any network packet, this request included.
  To pet: /pet
```

## Quick start

You need:

- Zig 0.17 (tested with 0.17.1);
- `qemu-system-x86_64`;
- `make`, `cpio`, `xz`, `modprobe`, which nearly every distribution has;
- a readable host kernel at `/boot/vmlinuz-$(uname -r)`.
  Debian makes it readable to everyone, Ubuntu only to root; in that case point `KERNEL` to your own.

```sh
make          # build zig-out/bin/kvmpet
make run      # run it in a virtual machine
```

In another terminal:

```sh
curl http://127.0.0.1:8080/      # look at the pet
curl http://127.0.0.1:8080/pet   # pet it
```

To quit QEMU press `Ctrl-A`, then `X`.

## How it lives

One step of life (a tick) passes every 10 seconds.

| Event | Effect |
|---|---|
| The pet is born | food 60, mood 60 |
| A tick passes | food −1, mood −1 |
| A network packet reaches the machine | food +1 (100 at most) |
| A `/pet` request | mood +15 (100 at most) |
| Food drops to 0 | the pet dies and the next one is born |

Packets are counted from `/proc/net/dev`: everything received on any network interface
of the machine. One `curl` request is roughly 4–7 packets, so merely looking at the pet feeds it.

With a silent network a newborn pet lives for 10 minutes and a full one for about 17.
After it dies a new pet is born with a different name, the next generation number and
a line about its predecessor.

The state shown on the page:

| Face | State | Condition |
|---|---|---|
| `( >.< )` | hungry, waiting for packets | food below 20 |
| `( ;.; )` | sad, nobody has petted it for a while | mood below 30 |
| `( ^.^ )` | happy | mood 70 or above |
| `( o.o )` | calm | everything else |

Every two minutes the pet shares a new thought, both on the console and on the page.

The state lives in memory only: after a restart a new first-generation pet is born.

## HTTP

| Request | Response |
|---|---|
| `GET /` | the pet's page, plain text in UTF-8 |
| `GET /pet` | pet it: the same page plus a line saying it is pleased |
| anything else | `404` |

The default port is 8080. The request method is not checked.

## Console

In a bare machine this is the serial port, under systemd it is the service journal.

```
Network is up: eth0 10.0.2.15/24, gateway 10.0.2.2.
Buffer was born and listens on port 8080. Feed it packets.
A visit from 10.0.2.2.
10.0.2.2 petted Buffer. Mood 75.
Buffer thinks: "Dreamt I was a container. Woke up in a cold sweat."
Buffer is hungry. Send packets: curl, ping, anything.
Buffer died of network silence at the age of 12 min.
Bagel was born. Generation 2.
```

## How it works

### The machine image

`make image` builds `zig-out/initramfs.cpio`, about 350 KB. Inside:

```
/init              kvmpet itself
/modules/00.ko     failover
/modules/01.ko     net_failover
/modules/02.ko     virtio_net
```

Distribution kernels build the virtio-net network card driver as a module, so it goes
into the image together with its dependencies, in load order. The list comes from
`modprobe --show-depends virtio_net` for the host kernel. With the driver built into
the kernel, `/modules` stays empty.

The image contents before packing are in `zig-out/initramfs/`.

### What the binary does on start as PID 1

1. Mounts `/proc`, which tells it how many packets have arrived.
2. Loads the modules `/modules/00.ko`, `01.ko`, … with the `finit_module` system call.
3. Brings `lo` up and waits up to five seconds for `eth0` to appear.
4. Gives `eth0` an address, a netmask and a default route.

From there it does the same work as in regular service mode: listen on the port and run the loop.

If the service cannot start (a bad port number, for example), as PID 1 it powers the
machine off. It cannot simply exit: the kernel would panic.

### The main loop

One thread, no memory allocation: `poll` waits for either an incoming connection or the
next tick. Requests are served one at a time. A guest that connects and stays silent
delays the others for two seconds at most.

All work with the system goes straight through Linux system calls (`std.os.linux`).

## Configuration

`make` variables:

| Variable | Default | Purpose |
|---|---|---|
| `PORT` | `8080` | host port forwarded to port 8080 of the machine |
| `KVER` | `uname -r` | kernel version the modules are taken from |
| `KERNEL` | `/boot/vmlinuz-$(KVER)` | kernel for the machine |

Variables of the binary itself:

| Variable | Default | Purpose |
|---|---|---|
| `PET_PORT` | `8080` | port the service listens on |
| `PET_IP` | `10.0.2.15/24` | address and prefix of `eth0`, as PID 1 only |
| `PET_GW` | `10.0.2.2` | default gateway, as PID 1 only |

As PID 1 they are set with kernel parameters: the kernel hands every `NAME=value` it does
not recognise to the init process as an environment variable. As a regular service they
come from the ordinary environment.

The default addresses are the ones QEMU gives a guest in `-netdev user` mode. There is no DHCP.

## Running by hand

`make run` executes this command:

```sh
qemu-system-x86_64 -accel kvm -accel tcg -m 128M -nographic -no-reboot \
    -kernel /boot/vmlinuz-$(uname -r) -initrd zig-out/initramfs.cpio \
    -append "console=ttyS0 quiet" \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:8080-:8080 \
    -device virtio-net-pci,netdev=net0
```

With your own address and port (run `make image` first):

```sh
qemu-system-x86_64 -accel kvm -accel tcg -m 128M -nographic -no-reboot \
    -kernel /boot/vmlinuz-$(uname -r) -initrd zig-out/initramfs.cpio \
    -append "console=ttyS0 quiet PET_IP=10.0.2.20/24 PET_PORT=9090" \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:8080-10.0.2.20:9090 \
    -device virtio-net-pci,netdev=net0
```

The two `-accel` options mean: try KVM first and fall back to software emulation if it
is unavailable. That happens when another hypervisor already holds hardware
virtualization, a running VirtualBox machine for example. QEMU then prints
`failed to initialize kvm … falling back to tcg`; everything works the same, only slower.

In `-netdev user` mode only the forwarded port reaches the machine from the host,
so requests to the pet are the only way to feed it.

## As a regular service

The binary also runs in an ordinary system. There it configures nothing and only listens on the port:

```sh
PET_PORT=8080 zig-out/bin/kvmpet
```

For a virtual machine with a distribution there is a systemd unit file:

```sh
install -m 755 zig-out/bin/kvmpet /usr/local/bin/
install -m 644 kvmpet.service /etc/systemd/system/
systemctl enable --now kvmpet
```

On a machine with a busy network the pet is always full: every received packet counts
as food, local ones included.

## Files

| File | Contents |
|---|---|
| `src/main.zig` | the pet, the HTTP server, the main loop |
| `src/init.zig` | PID 1 duties: `/proc`, kernel modules, network |
| `build.zig` | the build; the default target is baseline x86_64 without the host's CPU extensions |
| `Makefile` | build, machine image, run in QEMU |
| `kvmpet.service` | systemd unit file for an ordinary system |

## Limitations

- IPv4 only, no TLS and no authentication: the service listens on all interfaces and answers everyone.
- `GET /pet` changes state. That is convenient for `curl` but against HTTP conventions.
- As PID 1 the network interface must be named `eth0` and the address is set by hand.
- The image and `make run` target x86_64 and a virtio-net network card.
