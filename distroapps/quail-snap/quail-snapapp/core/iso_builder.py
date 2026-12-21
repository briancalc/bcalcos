import hashlib
import os
import shutil
import subprocess
import time

VOLUME_ID = "liveiso"
ISOHDPFX_REL = os.path.join("usr", "lib", "ISOLINUX", "isohdpfx.bin")


class IsoBuildError(Exception):
    pass


def _sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def stage_mbr_template(workspace):
    # Copy the staged isohdpfx.bin out of the staged rootfs so the rootfs tree
    # can be released before the ISO is written (peak-space reduction).
    src = os.path.join(workspace.path, "staging", "rootfs", ISOHDPFX_REL)
    if os.path.islink(src) or not os.path.isfile(src):
        raise IsoBuildError("isohdpfx.bin not found in staged system, expected at: " + src)
    dest = os.path.join(workspace.path, "staging", "isohdpfx.bin")
    if not workspace.contains(dest):
        raise IsoBuildError("staged MBR template outside workspace: " + dest)
    if os.path.lexists(dest):
        workspace.remove(dest)
    shutil.copyfile(src, dest)
    if _sha256_file(dest) != _sha256_file(src):
        raise IsoBuildError("staged MBR template copy digest mismatch: " + dest)
    return dest


def build_iso_command(iso_dir, output, mbr_template, modification_date=None):
    if modification_date is None:
        modification_date = time.strftime("%Y%m%d%H%M%S00")
    return [
        "xorriso", "-as", "mkisofs",
        "-o", output,
        "-V", VOLUME_ID,
        "--modification-date=" + modification_date,
        "-isohybrid-mbr", mbr_template,
        "-partition_cyl_align", "on",
        "-partition_offset", "16",
        "--mbr-force-bootable",
        "-iso_mbr_part_type", "0x00",
        "-c", "/isolinux/boot.cat",
        "-b", "/isolinux/isolinux.bin",
        "-no-emul-boot", "-boot-load-size", "4", "-boot-info-table",
        "-eltorito-alt-boot",
        "-e", "/boot/grub/efiboot.img",
        "-no-emul-boot", "-boot-load-size", "2880",
        "-isohybrid-gpt-basdat",
        iso_dir,
    ]


def build_iso(workspace, output=None, modification_date=None, mbr_template=None):
    iso_dir = os.path.join(workspace.path, "staging", "iso")
    if not os.path.isdir(iso_dir):
        raise IsoBuildError("ISO tree missing: " + iso_dir)
    if output is None:
        output = os.path.join(workspace.path, "quail-snap.iso")
    if not workspace.contains(output):
        raise IsoBuildError("output outside workspace: " + output)
    if os.path.lexists(output):
        workspace.remove(output)
    if mbr_template is None:
        mbr_template = os.path.join(workspace.path, "staging", "rootfs", ISOHDPFX_REL)
    if not os.path.isfile(mbr_template):
        raise IsoBuildError("isohdpfx.bin not found in staged system, expected at: "
                            + mbr_template)
    cmd = build_iso_command(iso_dir, output, mbr_template, modification_date)
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise IsoBuildError("xorriso failed (exit %d): %s"
                            % (proc.returncode, proc.stderr.strip()))
    if not os.path.isfile(output):
        raise IsoBuildError("xorriso produced no output at " + output)
    return output