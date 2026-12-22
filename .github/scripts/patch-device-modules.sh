#!/usr/bin/env bash
set -euo pipefail

KERNEL="$WORK_DIR/kernel-6.6"
DEV="$WORK_DIR/kernel_device_modules-6.6"
BSG_H="$KERNEL/include/linux/bsg-lib.h"
MI_BSG="$DEV/drivers/ufs/mi_ufs/core/mi_ufs_bsg.c"

[ -f "$BSG_H" ] || { echo "ERROR: $BSG_H not found" >&2; exit 1; }

if [ ! -f "$MI_BSG" ]; then
  echo "mi_ufs_bsg.c not present; nothing to patch"
  exit 0
fi

STATUS_FILE="$RUNNER_TEMP/mi_ufs_patch_status"
python3 - "$BSG_H" "$MI_BSG" "$STATUS_FILE" <<'PY'
import re
import sys
from pathlib import Path

header = Path(sys.argv[1])
source = Path(sys.argv[2])
status_file = Path(sys.argv[3])
htext = header.read_text()
ctext = source.read_text()


def param_count(params: str) -> int:
    return len([p for p in params.split(",") if p.strip()])


decl = re.search(r"bsg_setup_queue\s*\((.*?)\)\s*;", htext, re.S)
macro = re.search(r"#define\s+bsg_setup_queue\s*\(([^)]*)\)", htext)
decl_n = param_count(decl.group(1)) if decl else 0
macro_n = param_count(macro.group(1)) if macro else 0
call = re.search(r"bsg_setup_queue\s*\((.*?)\)\s*;", ctext, re.S)
if not call:
    sys.exit("ERROR: bsg_setup_queue call not found in mi_ufs_bsg.c")
call_n = param_count(call.group(1))

print("bsg_setup_queue arity: decl=%d macro=%d mi_ufs_call=%d" % (decl_n, macro_n, call_n))
if max(decl_n, macro_n) == 0:
    sys.exit("ERROR: bsg_setup_queue prototype not found in bsg-lib.h")

if max(decl_n, macro_n) >= 6:
    # AOSP >= 6.6.15x declares the 5-arg KMI symbol and defines a 6-arg in-tree
    # macro forwarding to __bsg_setup_queue(..., reply_len). mi_ufs already
    # passes sizeof(struct ufs_rpmb_reply); nothing to change.
    if call_n < 6:
        sys.exit("ERROR: kernel accepts a reply_len but mi_ufs calls %d args" % call_n)
    status_file.write_text("unchanged\n")
    print("kernel already routes bsg_setup_queue(..., reply_len); device tree left unchanged")
    sys.exit(0)

marker = "OSS Kernel: enlarge ARPMB reply buffer"
if marker in ctext:
    status_file.write_text("patched\n")
    print("device compatibility patch already present")
    sys.exit(0)

args = call.group(1).strip()
if args.count(",") < 5:
    status_file.write_text("unchanged\n")
    print("mi_ufs_bsg.c already calls the 5-argument API; no patch needed")
    sys.exit(0)

new_args = re.sub(r",\s*sizeof\s*\(\s*struct\s+ufs_rpmb_reply\s*\)\s*$", "", args)
if new_args == args:
    sys.exit("ERROR: unexpected 6th bsg_setup_queue argument in mi_ufs_bsg.c")

ctext = ctext[:call.start()] + "bsg_setup_queue(" + new_args + ");" + ctext[call.end():]

old_decl = "\tstruct ufs_bsg_reply *bsg_reply = job->reply;"
if old_decl not in ctext:
    sys.exit("ERROR: bsg_reply declaration not found in ufs_bsg_request")
ctext = ctext.replace(old_decl, "\tstruct ufs_bsg_reply *bsg_reply;", 1)

anchor = "\tbsg_reply->reply_payload_rcv_len = 0;"
if anchor not in ctext:
    sys.exit("ERROR: bsg_reply initialization not found in ufs_bsg_request")

insert = (
    "\t/* OSS Kernel: enlarge ARPMB reply buffer for AOSP 6.6 bsg-lib. */\n"
    "\tif (bsg_request->msgcode == UPIU_TRANSACTION_ARPMB_CMD) {\n"
    "\t\tbsg_reply = kzalloc(sizeof(struct ufs_rpmb_reply), GFP_KERNEL);\n"
    "\t\tif (!bsg_reply)\n"
    "\t\t\treturn -ENOMEM;\n"
    "\t\tkfree(job->reply);\n"
    "\t\tjob->reply = bsg_reply;\n"
    "\t} else {\n"
    "\t\tbsg_reply = job->reply;\n"
    "\t}\n"
    "\n" + anchor
)
ctext = ctext.replace(anchor, insert, 1)
source.write_text(ctext)
status_file.write_text("patched\n")
print("patched mi_ufs_bsg.c: 5-argument bsg_setup_queue + ARPMB reply buffer")
PY

case "$(cat "$STATUS_FILE")" in
  unchanged)
    echo "mi_ufs bsg patch: not required on this kernel/common revision"
    ;;
  patched)
    grep -q 'bsg_setup_queue(bsg_dev, dev_name(bsg_dev), ufs_bsg_request, NULL, 0);' "$MI_BSG"
    grep -q 'OSS Kernel: enlarge ARPMB reply buffer' "$MI_BSG"
    grep -q 'kzalloc(sizeof(struct ufs_rpmb_reply), GFP_KERNEL)' "$MI_BSG"
    echo "mi_ufs bsg patch applied and verified"
    ;;
  *)
    echo "ERROR: unknown patch status: $(cat "$STATUS_FILE")" >&2
    exit 1
    ;;
esac
