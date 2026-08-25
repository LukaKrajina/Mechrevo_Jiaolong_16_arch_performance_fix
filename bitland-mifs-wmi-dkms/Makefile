# Out-of-tree build for patched bitland_mifs_wmi.ko (DKMS compatible)
# The source file is bitland-mifs-wmi.c (hyphen), but the module name that
# DKMS expects is bitland_mifs_wmi (underscore). Use -objs to map the
# final module name to the hyphenated source.
obj-m += bitland_mifs_wmi.o
bitland_mifs_wmi-objs := bitland-mifs-wmi.o

KDIR ?= /lib/modules/$(shell uname -r)/build
PWD  := $(CURDIR)

all:
	$(MAKE) -C $(KDIR) M=$(PWD) modules

clean:
	$(MAKE) -C $(KDIR) M=$(PWD) clean
