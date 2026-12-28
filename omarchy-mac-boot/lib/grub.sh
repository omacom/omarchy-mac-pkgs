#!/bin/bash

# grub-mkconfig puts this installation's entries inside 10_linux; os-prober
# and custom sections can reference kernels on other partitions. When section
# markers are present, scope local path and drift checks to 10_linux.
grub_cfg_local_entries() {
  awk '
    /^### BEGIN \/etc\/grub\.d\/10_linux ###$/ { sections = 1; inside = 1; next }
    /^### END \/etc\/grub\.d\/10_linux ###$/ { inside = 0; next }
    /^### BEGIN / { sections = 1; inside = 0; next }
    { line[++n] = $0; linux[n] = inside }
    END { for (i = 1; i <= n; i++) if (!sections || linux[i]) print line[i] }
  '
}

# Keep the initramfs with the kernel that loads it. Ignore comments, other
# menu entries and kernels with a similar name (such as linux-aurora-wip).
grub_menu_boots() {
  awk -v image="$1/vmlinuz-$2" -v initrd="$1/initramfs-$2.img" '
    $1 == "menuentry" || $1 == "}" { selected = 0 }
    $1 == "linux" || $1 == "linuxefi" { selected = ($2 == image) }
    selected && ($1 == "initrd" || $1 == "initrdefi") {
      for (i = 2; i <= NF && $i !~ /^#/; i++) if ($i == initrd) found = 1
    }
    END { exit !found }
  '
}
