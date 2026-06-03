#!/usr/bin/env bash
# =============================================================================
# collectPMCs.sh  --  AMD PMC collection from any XML event file
#
# Usage:
#   ./collectPMCs.sh <events.xml> [-d dur] [-c workers] [-o outdir] [-S] [-T] [-y] [-h]
#
# Arguments:
#   <events.xml>   AMD PMC events XML file (required, first argument)
#   -d <sec>       stress-ng duration per group       (default: 20)
#   -c <n>         stress-ng CPU workers, 0=all       (default: 0)
#   -o <dir>       output directory                   (default: pmc_run_<timestamp>)
#   -S             skip dependency installation
#   -T             skip kernel/tunable adjustments
#   -y             auto-approve kernel changes (non-interactive)
#   -h             show this help
# =============================================================================
set -u

# ---------- Pretty printing --------------------------------------------------
if [ -t 1 ]; then
    BOLD=$(printf '\033[1m');     DIM=$(printf '\033[2m');     RST=$(printf '\033[0m')
    RED=$(printf '\033[31m');     GRN=$(printf '\033[32m');    YLW=$(printf '\033[33m')
    BLU=$(printf '\033[34m');     CYN=$(printf '\033[36m');    MAG=$(printf '\033[35m')
else
    BOLD=""; DIM=""; RST=""; RED=""; GRN=""; YLW=""; BLU=""; CYN=""; MAG=""
fi

hr()      { printf "${DIM}%s${RST}\n" "------------------------------------------------------------------------"; }
section() { printf "\n${BOLD}${BLU}== %s ==${RST}\n" "$1"; }
kv()      { printf "  ${CYN}%-22s${RST} : %s\n" "$1" "$2"; }
ok()      { printf "  ${GRN}[OK]${RST} %s\n" "$1"; }
warn()    { printf "  ${YLW}[..]${RST} %s\n" "$1"; }
err()     { printf "  ${RED}[!!]${RST} %s\n" "$1"; }

banner() {
    printf "${BOLD}${MAG}"
    cat <<'BANNER'
+======================================================================+
|         AMD  Performance  Monitoring  Counter  Collector             |
|              perf  +  stress-ng  ->  CSV / XLSX  report              |
+======================================================================+
BANNER
    printf "${RST}\n"
}

# ---------- Defaults & CLI ---------------------------------------------------
DURATION=20
CPU=0
OUTDIR="pmc_run_$(date +%Y%m%d_%H%M%S)"
SKIP_INSTALL=0
SKIP_TUNING=0
AUTO_YES=0

usage() {
    cat <<USAGE
Usage: $0 <events.xml> [-d duration_sec] [-c cpu_workers] [-o outdir] [-S] [-T] [-y] [-h]

  <events.xml>  AMD PMC events XML file (required, must be first argument)
  -d  stress-ng --timeout per group       (default: 20)
  -c  stress-ng --cpu workers, 0 = all    (default: 0)
  -o  output directory                    (default: pmc_run_<timestamp>)
  -S  skip dependency installation
  -T  skip kernel/tunable adjustments
  -y  auto-approve kernel knob changes (non-interactive)
  -h  this help
USAGE
    exit 1
}

# First argument must be the XML file
[ $# -eq 0 ] && usage
XML_FILE="$1"
shift

[[ "$XML_FILE" == "-h" || "$XML_FILE" == "--help" ]] && usage

while getopts "d:c:o:STyh" opt; do
    case "$opt" in
        d) DURATION="$OPTARG" ;;
        c) CPU="$OPTARG" ;;
        o) OUTDIR="$OPTARG" ;;
        S) SKIP_INSTALL=1 ;;
        T) SKIP_TUNING=1 ;;
        y) AUTO_YES=1 ;;
        h|*) usage ;;
    esac
done

# Validate XML file
[[ -f "$XML_FILE" ]] || { err "XML file not found: $XML_FILE"; exit 1; }
XML_ABS="$(cd "$(dirname "$XML_FILE")" && pwd)/$(basename "$XML_FILE")"

banner

# ---------- 1. CPU vendor / model detection ----------------------------------
section "CPU Identification"
CPU_VENDOR=$(awk -F: '/vendor_id/{gsub(/ /,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null || echo "unknown")
CPU_MODEL=$(awk -F: '/model name/{sub(/^ /,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null || echo "unknown")
CPU_FAMILY=$(awk -F: '/cpu family/{gsub(/ /,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null)
CPU_MODEL_ID=$(awk -F: '/^model[[:space:]]*:/{gsub(/ /,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null)
CPU_STEPPING=$(awk -F: '/stepping/{gsub(/ /,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null)
CPU_CORES=$(nproc 2>/dev/null || echo "?")
CPU_SOCKETS=$(lscpu 2>/dev/null | awk -F: '/Socket\(s\)/{gsub(/ /,"",$2); print $2}')

kv "Vendor"        "$CPU_VENDOR"
kv "Model"         "$CPU_MODEL"
kv "Family/Model"  "${CPU_FAMILY:-?}h / ${CPU_MODEL_ID:-?}h  (stepping ${CPU_STEPPING:-?})"
kv "Logical CPUs"  "$CPU_CORES   (sockets: ${CPU_SOCKETS:-?})"

case "$CPU_VENDOR" in
    AuthenticAMD)
        ok "AMD processor detected -- proceeding."
        AMD_GEN="Unknown"
        case "${CPU_FAMILY:-0}" in
            23) AMD_GEN="Zen / Zen 2 (Family 17h)" ;;
            25) AMD_GEN="Zen 3 / Zen 4 (Family 19h)" ;;
            26) AMD_GEN="Zen 5 (Family 1Ah)" ;;
        esac
        kv "Microarchitecture" "$AMD_GEN"
        ;;
    GenuineIntel)
        err "Intel CPU detected. This script targets AMD raw PMC events and will likely fail."
        warn "Continuing in 5s (Ctrl-C to abort)..."; sleep 5
        ;;
    *)
        warn "Unrecognized CPU vendor '$CPU_VENDOR' -- continuing best-effort."
        ;;
esac

# ---------- 2. Cloud provider detection --------------------------------------
section "Cloud Environment"
CLOUD="On-prem / Unknown"
INSTANCE_TYPE=""; REGION=""; INSTANCE_ID=""

detect_cloud() {
    local token aws_doc az gcp_mt oci
    # AWS  (IMDSv2 first, then v1)
    token=$(curl -fsS -m 1 -X PUT "http://169.254.169.254/latest/api/token" \
              -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || true)
    if [ -n "$token" ]; then
        aws_doc=$(curl -fsS -m 1 -H "X-aws-ec2-metadata-token: $token" \
                    http://169.254.169.254/latest/dynamic/instance-identity/document 2>/dev/null || true)
    else
        aws_doc=$(curl -fsS -m 1 http://169.254.169.254/latest/dynamic/instance-identity/document 2>/dev/null || true)
    fi
    if [ -n "$aws_doc" ] && echo "$aws_doc" | grep -q '"instanceType"'; then
        CLOUD="Amazon Web Services (AWS EC2)"
        INSTANCE_TYPE=$(echo "$aws_doc" | sed -n 's/.*"instanceType"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        REGION=$(echo "$aws_doc"        | sed -n 's/.*"region"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        INSTANCE_ID=$(echo "$aws_doc"   | sed -n 's/.*"instanceId"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        return 0
    fi
    # Azure
    az=$(curl -fsS -m 1 -H "Metadata: true" \
          "http://169.254.169.254/metadata/instance?api-version=2021-02-01" 2>/dev/null || true)
    if [ -n "$az" ] && echo "$az" | grep -q '"vmSize"'; then
        CLOUD="Microsoft Azure"
        INSTANCE_TYPE=$(echo "$az" | sed -n 's/.*"vmSize"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        REGION=$(echo "$az"        | sed -n 's/.*"location"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        INSTANCE_ID=$(echo "$az"   | sed -n 's/.*"vmId"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        return 0
    fi
    # GCP
    gcp_mt=$(curl -fsS -m 1 -H "Metadata-Flavor: Google" \
              http://metadata.google.internal/computeMetadata/v1/instance/machine-type 2>/dev/null || true)
    if [ -n "$gcp_mt" ]; then
        CLOUD="Google Cloud Platform (GCP)"
        INSTANCE_TYPE=$(basename "$gcp_mt")
        REGION=$(curl -fsS -m 1 -H "Metadata-Flavor: Google" \
                  http://metadata.google.internal/computeMetadata/v1/instance/zone 2>/dev/null | awk -F/ '{print $NF}')
        INSTANCE_ID=$(curl -fsS -m 1 -H "Metadata-Flavor: Google" \
                  http://metadata.google.internal/computeMetadata/v1/instance/id 2>/dev/null)
        return 0
    fi
    # OCI
    oci=$(curl -fsS -m 1 -H "Authorization: Bearer Oracle" \
          http://169.254.169.254/opc/v2/instance/ 2>/dev/null || true)
    if [ -n "$oci" ]; then
        CLOUD="Oracle Cloud Infrastructure (OCI)"
        INSTANCE_TYPE=$(echo "$oci" | sed -n 's/.*"shape"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        REGION=$(echo "$oci"        | sed -n 's/.*"region"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        return 0
    fi
}

detect_cloud
kv "Cloud Provider"   "$CLOUD"
[ -n "$INSTANCE_TYPE" ] && kv "Instance Type"  "$INSTANCE_TYPE"
[ -n "$REGION" ]        && kv "Region/Zone"    "$REGION"
[ -n "$INSTANCE_ID" ]   && kv "Instance ID"    "$INSTANCE_ID"
kv "Kernel"            "$(uname -r)"
kv "Distro"            "$( . /etc/os-release 2>/dev/null && echo "$PRETTY_NAME" || echo unknown )"
kv "Hostname"          "$(hostname)"

# ---------- 3. Dependencies --------------------------------------------------
section "Dependencies"
if [ "$SKIP_INSTALL" -eq 1 ]; then
    warn "Skipping installation (-S given)."
else
    need_install=()
    command -v perf      >/dev/null 2>&1 || need_install+=("linux-tools-common" "linux-tools-generic" "linux-tools-$(uname -r)")
    command -v stress-ng >/dev/null 2>&1 || need_install+=("stress-ng")
    command -v python3   >/dev/null 2>&1 || need_install+=("python3" "python3-pip")
    command -v curl      >/dev/null 2>&1 || need_install+=("curl")
    command -v lscpu     >/dev/null 2>&1 || need_install+=("util-linux")

    if [ ${#need_install[@]} -gt 0 ]; then
        warn "Installing: ${need_install[*]}"
        sudo apt-get update -y -qq >/dev/null 2>&1 || true
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need_install[@]}" >/dev/null 2>&1 \
            && ok "apt packages installed." \
            || warn "apt install reported issues -- continuing."
    else
        ok "All apt packages already present."
    fi

    if python3 -c "import openpyxl" 2>/dev/null; then
        ok "python3 openpyxl available."
    else
        warn "Installing openpyxl..."
        pip3 install --quiet --break-system-packages openpyxl >/dev/null 2>&1 \
            || pip3 install --quiet openpyxl >/dev/null 2>&1 \
            || sudo apt-get install -y -qq python3-openpyxl >/dev/null 2>&1 \
            || warn "openpyxl install failed -- XLSX will be skipped."
    fi

    for t in perf stress-ng python3 curl; do
        if command -v "$t" >/dev/null 2>&1; then ok "$t  -> $(command -v $t)"
        else                                     err "$t  not available"; fi
    done
fi

# ---------- 4. Kernel / PMC tunables -----------------------------------------
section "Kernel / PMC Tunables"
if [ "$SKIP_TUNING" -eq 1 ]; then
    warn "Skipping kernel tuning (-T given)."
else
    cur_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo "n/a")
    cur_kptr=$(cat /proc/sys/kernel/kptr_restrict          2>/dev/null || echo "n/a")
    cur_nmiwd=$(cat /proc/sys/kernel/nmi_watchdog          2>/dev/null || echo "n/a")
    cur_gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "n/a")
    cur_thp=$(cat /sys/kernel/mm/transparent_hugepage/enabled           2>/dev/null || echo "n/a")
    cur_msr="not loaded"; lsmod 2>/dev/null | grep -q '^msr' && cur_msr="loaded"

    printf "\n  ${BOLD}The following kernel knobs will be adjusted to enable reliable PMC collection:${RST}\n\n"
    printf "  ${BOLD}%-32s %-14s %-14s %s${RST}\n" "Knob" "Current" "Proposed" "Why"
    printf "  %-32s %-14s %-14s %s\n" "--------------------------------" "--------------" "--------------" "----------------------------------------"
    printf "  %-32s ${YLW}%-14s${RST} ${GRN}%-14s${RST} %s\n" "kernel.perf_event_paranoid" "$cur_paranoid" "-1"          "Allow unpriv perf to read all events"
    printf "  %-32s ${YLW}%-14s${RST} ${GRN}%-14s${RST} %s\n" "kernel.kptr_restrict"        "$cur_kptr"      "0"           "Allow kernel symbols in perf output"
    printf "  %-32s ${YLW}%-14s${RST} ${GRN}%-14s${RST} %s\n" "kernel.nmi_watchdog"         "$cur_nmiwd"     "0"           "Free 1 PMC consumed by NMI watchdog"
    printf "  %-32s ${YLW}%-14s${RST} ${GRN}%-14s${RST} %s\n" "cpufreq scaling_governor"    "$cur_gov"       "performance" "Lock CPU to max freq for stable counts"
    printf "  %-32s ${YLW}%-14s${RST} ${GRN}%-14s${RST} %s\n" "msr kernel module"           "$cur_msr"       "loaded"      "Required by some perf event groups"
    printf "  %-32s ${YLW}%-14s${RST} ${GRN}%-14s${RST} %s\n" "THP enabled (read-only info)" "$(echo $cur_thp | awk '{print $1}')" "unchanged"   "Reported for reproducibility"
    printf "\n  ${DIM}Note: changes are runtime-only (not persisted across reboot). 'sudo' required.${RST}\n\n"

    APPROVED=0
    if [ "$AUTO_YES" -eq 1 ]; then
        ok "Auto-approved via -y flag."
        APPROVED=1
    elif [ ! -t 0 ]; then
        warn "Non-interactive shell and -y not given -- skipping kernel tuning."
        warn "Re-run with -y to auto-approve, or -T to skip tuning silently."
    else
        printf "  ${BOLD}Apply these changes now? [y/N] ${RST}"
        read -r reply
        case "$reply" in
            y|Y|yes|YES) APPROVED=1 ;;
            *)           warn "Declined. Skipping kernel tuning." ;;
        esac
    fi

    if [ "$APPROVED" -eq 1 ]; then
        apply() {
            local name="$1" want="$2" path="$3"
            local before after
            before=$(cat "$path" 2>/dev/null || echo "n/a")
            if [ "$before" = "$want" ]; then ok "$name already = $want"; return; fi
            if echo "$want" | sudo tee "$path" >/dev/null 2>&1; then
                after=$(cat "$path" 2>/dev/null)
                ok "$name : $before -> $after"
            else
                warn "$name : could not set (need root / locked-down kernel)"
            fi
        }

        apply "perf_event_paranoid" "-1" /proc/sys/kernel/perf_event_paranoid
        apply "kptr_restrict"       "0"  /proc/sys/kernel/kptr_restrict
        apply "nmi_watchdog"        "0"  /proc/sys/kernel/nmi_watchdog

        if [ -d /sys/devices/system/cpu/cpu0/cpufreq ]; then
            for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
                echo performance | sudo tee "$g" >/dev/null 2>&1 || true
            done
            new_gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "?")
            ok "scaling_governor -> $new_gov"
        else
            warn "cpufreq not exposed (common on cloud VMs) -- governor unchanged."
        fi

        if lsmod 2>/dev/null | grep -q '^msr'; then
            ok "msr kernel module already loaded."
        else
            sudo modprobe msr 2>/dev/null && ok "msr module loaded." || warn "msr module not available."
        fi
    fi
fi

section "perf sanity check"
if sudo perf stat -e cycles -- sleep 0.1 >/dev/null 2>&1; then
    ok "perf can read core events."
else
    err "perf cannot read core events. Check virtualization / PMU support."
    warn "On some cloud instances PMU access is disabled by the hypervisor."
fi

# ---------- 5. Parse XML and build event list --------------------------------
section "Parsing XML event file"
kv "XML file" "$XML_ABS"

# Parse the XML with embedded Python.
# Emits TSV with 4 columns: event_hex, umask_hex, perf_name, type(PMC|IBS)
# IBS events (0xF000+) use a dedicated PMU and are collected separately.
ALL_EVENTS_TSV=$(python3 - "$XML_ABS" <<'PYPARSE'
import sys, re, xml.etree.ElementTree as ET

def hex_norm(v):
    v = v.strip()
    if v.lower().startswith('0x'): v = v[2:]
    return '0x' + v.lower()

def camel_to_snake(name):
    s1 = re.sub(r'(.)([A-Z][a-z]+)', r'\1_\2', name)
    return re.sub(r'([a-z0-9])([A-Z])', r'\1_\2', s1).lower()

def safe_name(s):
    s = camel_to_snake(s)
    s = re.sub(r'[^a-z0-9_.]+', '_', s)
    s = re.sub(r'_+', '_', s).strip('_')
    return s

tree = ET.parse(sys.argv[1])
root = tree.getroot()
seen = set()
for src in root.findall('source'):
    for ev in src.findall('event'):
        ev_val = hex_norm(ev.get('value', '0'))
        ev_int = int(ev_val, 16)
        kind   = 'IBS' if ev_int >= 0xF000 else 'PMC'
        op = ev.find('op_name')
        base = op.get('value') if op is not None else ev.get('abbrev', f'ev_{ev_val}')
        base = base.lower()
        masks = ev.findall('mask')
        if masks:
            for m in masks:
                um = hex_norm(m.get('value', '0'))
                suffix = safe_name(m.get('abbrev', um))
                entry = (ev_val, um, f'{base}.{suffix}')
                if entry not in seen:
                    seen.add(entry)
                    print(f'{ev_val}\t{um}\t{base}.{suffix}\t{kind}')
        else:
            entry = (ev_val, '0x0', base)
            if entry not in seen:
                seen.add(entry)
                print(f'{ev_val}\t0x0\t{base}\t{kind}')
PYPARSE
)

if [ -z "$ALL_EVENTS_TSV" ]; then
    err "No events parsed from $XML_ABS -- check the file format."
    exit 1
fi

# Split into PMC (regular hardware counters) and IBS (sampling-based, 0xF000+)
PMC_TSV=$(echo "$ALL_EVENTS_TSV" | awk -F'\t' '$4=="PMC"{print $1"\t"$2"\t"$3}')
IBS_TSV=$(echo "$ALL_EVENTS_TSV" | awk -F'\t' '$4=="IBS"{print $1"\t"$2"\t"$3}')

N_PMC=$(echo "$PMC_TSV" | grep -c . || true)
N_IBS=$(echo "$IBS_TSV" | grep -c . || true)
ok "Parsed $N_PMC PMC events and $N_IBS IBS events from $(basename "$XML_ABS")"

# 5 PMC events per group (Zen has 6 GP PMC registers; keep 1 spare)
GROUP_SIZE=5
NGROUPS=$(( (N_PMC + GROUP_SIZE - 1) / GROUP_SIZE ))

# ---------- 6. Run plan ------------------------------------------------------
mkdir -p "$OUTDIR"
RESULT="$OUTDIR/result.txt"
CSV="$OUTDIR/pmc_results.csv"
XLSX="$OUTDIR/pmc_results.xlsx"
META="$OUTDIR/system_info.txt"
: > "$RESULT"

{
    echo "Generated      : $(date -Iseconds)"
    echo "Host           : $(hostname)"
    echo "Kernel         : $(uname -srvmo)"
    echo "CPU vendor     : $CPU_VENDOR"
    echo "CPU model      : $CPU_MODEL"
    echo "Family/Model   : ${CPU_FAMILY:-?}h / ${CPU_MODEL_ID:-?}h stepping ${CPU_STEPPING:-?}"
    echo "Logical CPUs   : $CPU_CORES"
    echo "Cloud          : $CLOUD"
    echo "Instance type  : ${INSTANCE_TYPE:-n/a}"
    echo "Region         : ${REGION:-n/a}"
    echo "Instance ID    : ${INSTANCE_ID:-n/a}"
    echo "stress-ng cpu  : $CPU"
    echo "Duration/group : $DURATION"
    echo "XML file       : $XML_ABS"
    echo "PMC groups     : $NGROUPS"
    echo "PMC events     : $N_PMC"
    echo "IBS events     : $N_IBS"
} > "$META"

section "Collection Plan"
kv "XML file"          "$(basename "$XML_ABS")"
kv "Output directory"  "$OUTDIR"
kv "Raw perf log"      "$RESULT"
kv "CSV"               "$CSV"
kv "XLSX"              "$XLSX"
kv "Metadata"          "$META"
kv "Duration / group"  "${DURATION}s  (stress-ng --timeout)"
kv "stress-ng workers" "$CPU"
kv "PMC groups"        "$NGROUPS  ($N_PMC events, no IBS)"
kv "IBS events"        "$N_IBS  (collected via ibs_fetch/ibs_op PMU)"
est=$(( NGROUPS * DURATION + DURATION ))
kv "Estimated runtime" "~${est}s  (PMC groups + IBS run)"

# Write PMC manifest for post-processor (TSV: event_hex, umask_hex, perf_name)
MANIFEST="$OUTDIR/events.tsv"
echo "$PMC_TSV" > "$MANIFEST"
# Write IBS manifest separately
IBS_MANIFEST="$OUTDIR/ibs_events.tsv"
echo "$IBS_TSV" > "$IBS_MANIFEST"

# Per-group command log (debug aid): for every group, write the events it
# contains, the exact perf command used, and ok/partial status.
GROUPS_TXT="$OUTDIR/groups.txt"
{
    echo "# Per-group PMC collection log"
    echo "# Generated : $(date -Iseconds)"
    echo "# XML file  : $XML_ABS"
    echo "# Workload  : stress-ng --cpu $CPU --timeout $DURATION"
    echo "# Total     : $NGROUPS groups, $N_PMC PMC events"
    echo "#"
    echo "# Status legend:  ok = all events counted   partial = >=1 event failed"
    echo "# To re-run a failing group manually, copy the COMMAND line under it."
    echo
} > "$GROUPS_TXT"

# ---------- 7. Run perf groups -----------------------------------------------
section "Running perf groups"
hr
START_TS=$(date +%s)

# Load PMC event lines into an array (IBS collected separately below)
mapfile -t EVENT_LINES <<< "$PMC_TSV"

# Each group spawns its own stress-ng. This is the only reliable way:
# `perf -p PID` doesn't follow children of a multi-process workload like
# stress-ng, which forks one worker per CPU -- the parent sits idle and
# the workers do the actual work, leaving counters at zero.
# Wrapping perf around `-- stress-ng` makes perf inherit into all forks.

group_idx=0
i=0
while [ $i -lt ${#EVENT_LINES[@]} ]; do
    group_idx=$(( group_idx + 1 ))

    # Collect this group's lines
    chunk=()
    for (( j=i; j<i+GROUP_SIZE && j<${#EVENT_LINES[@]}; j++ )); do
        chunk+=("${EVENT_LINES[$j]}")
    done
    chunk_size=${#chunk[@]}
    i=$(( i + GROUP_SIZE ))

    # Build perf -e string: cpu/event=EV,umask=UM,name=NM/,...
    e_arg=""
    for line in "${chunk[@]}"; do
        ev=$(printf '%s' "$line" | cut -f1)
        um=$(printf '%s' "$line" | cut -f2)
        nm=$(printf '%s' "$line" | cut -f3)
        part="cpu/event=${ev},umask=${um},name=${nm}/"
        if [ -z "$e_arg" ]; then
            e_arg="$part"
        else
            e_arg="${e_arg},${part}"
        fi
    done

    printf "  ${CYN}[%3d/%3d]${RST} %2d events  " "$group_idx" "$NGROUPS" "$chunk_size"
    echo "" >> "$RESULT"
    echo "===== Group ${group_idx}/${NGROUPS} =====" >> "$RESULT"

    # Wrap perf around a fresh stress-ng launch. perf inherits into all
    # forked workers, so every event in the group is counted against the
    # real CPU workload (not against an idle parent).
    if sudo perf stat -e "$e_arg" -- stress-ng --cpu "$CPU" --timeout "$DURATION" >> "$RESULT" 2>&1; then
        STATUS="ok"
        printf "${GRN}ok${RST}\n"
    else
        STATUS="partial"
        printf "${YLW}partial${RST}\n"
    fi

    # Append this group's block to groups.txt
    {
        printf "========================================================================\n"
        printf "Group %d/%d  (%d events)  STATUS: %s\n" "$group_idx" "$NGROUPS" "$chunk_size" "$STATUS"
        printf "========================================================================\n"
        printf "EVENTS:\n"
        printf "  %-8s %-8s %s\n" "event" "umask" "name"
        for line in "${chunk[@]}"; do
            ev=$(printf '%s' "$line" | cut -f1)
            um=$(printf '%s' "$line" | cut -f2)
            nm=$(printf '%s' "$line" | cut -f3)
            printf "  %-8s %-8s %s\n" "$ev" "$um" "$nm"
        done
        printf "\nCOMMAND:\n"
        printf "  sudo perf stat -e %s %s\n" "$e_arg" '\\'
        printf "    -- stress-ng --cpu %s --timeout %s\n\n" "$CPU" "$DURATION"
    } >> "$GROUPS_TXT"
done

# Final summary line in groups.txt
{
    n_partial=$(grep -c "^Group .* STATUS: partial$" "$GROUPS_TXT" || true)
    n_ok=$(grep -c "^Group .* STATUS: ok$" "$GROUPS_TXT" || true)
    printf "========================================================================\n"
    printf "Summary: %d ok, %d partial, %d total groups\n" "$n_ok" "$n_partial" "$NGROUPS"
    printf "========================================================================\n"
} >> "$GROUPS_TXT"

hr
ok "All PMC groups complete."

# ---------- 8. IBS collection ------------------------------------------------
# IBS (Instruction Based Sampling) events use dedicated ibs_fetch / ibs_op PMU
# hardware -- they cannot be collected via the cpu/event=0xFxxx/ raw syntax.
# We launch a fresh stress-ng wrapped in perf record (same pattern as PMC loop)
# and then decode the raw MSR bit fields with Python to derive per-event counts.
section "IBS Collection"

IBS_DATA="$OUTDIR/ibs.data"
IBS_RESULT="$OUTDIR/ibs_result.tsv"

IBS_AVAIL=0
if sudo perf record -e ibs_fetch/rand_en=1/ -e ibs_op/rand_en=1,cnt_ctl=1/ \
        --no-buildid -q -o "$IBS_DATA" -- stress-ng --cpu "$CPU" --timeout "$DURATION" 2>/dev/null; then
    IBS_AVAIL=1
    ok "IBS samples collected -> $IBS_DATA"
else
    warn "IBS PMU not available on this system (virtualised or kernel < 4.17)."
    warn "Skipping IBS collection -- PMC results are unaffected."
fi

if [ "$IBS_AVAIL" -eq 1 ]; then
    ok "Decoding IBS samples ..."
    sudo perf script -i "$IBS_DATA" 2>/dev/null |     python3 - "$IBS_RESULT" <<'PYIBS'
import sys, re, collections

out_path = sys.argv[1]

# ── Bit-field helpers ────────────────────────────────────────────────────────
def bits(val, lo, hi):
    """Extract bits [hi:lo] from val (inclusive)."""
    mask = (1 << (hi - lo + 1)) - 1
    return (val >> lo) & mask

def bit(val, n):
    return (val >> n) & 1

# ── Counters ─────────────────────────────────────────────────────────────────
counts = collections.defaultdict(int)

# ── State machine: parse perf script output ──────────────────────────────────
# perf script for IBS emits blocks like:
#   <comm> <pid> <cpu> <time>: <period> <event>:
#         IbsFetchCtl:      0x....
#         IbsFetchLinAd:    0x....
#         IbsFetchExtCtl:   0x....
#   <comm> <pid> <cpu> <time>: <period> <event>:
#         IbsOpRip:         0x....
#         IbsOpData:        0x....
#         IbsOpData3:       0x....
#         IbsOpData4:       0x....

cur_event = None   # 'ibs_fetch' or 'ibs_op'
fetch_ctl = fetch_ext = 0
op_data   = op_data2 = op_data3 = op_data4 = 0

header_re = re.compile(r'\s+\d+\s+(ibs_fetch|ibs_op)')
field_re  = re.compile(r'^\s+(Ibs\w+):\s+(0x[0-9a-fA-F]+)')

def process_fetch(ctl, ext):
    comp   = bit(ctl, 48 - 32)  # IbsFetchComp  bit 48 of 64-bit MSR -> offset 16 in hi32
    # IbsFetchCtl is a 64-bit MSR; perf reports it as a 64-bit hex value
    # Bit layout (AMD PPR Family 1Ah):
    #   [15:0]  MaxCnt   [31:16] FetchCnt  [48] FetchComp  [49] IcMiss
    #   [50] PhyAddrValid  [52:51] L1TlbPgSz  [53] L1TlbMiss  [54] L2TlbMiss
    #   [55] RandEn  [56] FetchAbort
    comp    = bit(ctl, 48)
    icmiss  = bit(ctl, 49)
    physval = bit(ctl, 50)
    pgsz    = bits(ctl, 51, 52)
    l1miss  = bit(ctl, 53)
    l2miss  = bit(ctl, 54)
    abort   = bit(ctl, 56)
    fetch_lat = bits(ctl, 32, 47)   # IbsFetchLat in hi word [47:32]
    # IbsFetchExtCtl bits (64-bit):
    #   [0] ItlbRefillLat  [1] L2Miss  [2] OpCacheMiss  [3] L3Miss
    itlb_refill = bit(ext, 0)
    l2_miss_ext = bit(ext, 1)
    opcache_miss= bit(ext, 2)
    l3_miss     = bit(ext, 3)

    counts['ibs_fetch'] += 1
    if comp or abort:
        counts['ibs_fetch_attempted'] += 1
    if comp:
        counts['ibs_fetch_completed'] += 1
        counts['ibs_fetch_lat'] += fetch_lat
        if not l1miss:
            counts['ibs_fetch_l1_itlb_hit'] += 1
            if   pgsz == 0: counts['ibs_fetch_l1_itlb_4k_page'] += 1
            elif pgsz == 1: counts['ibs_fetch_l1_itlb_2m_page'] += 1
            elif pgsz == 2: counts['ibs_fetch_l1_itlb_1g_page'] += 1
        if not icmiss:
            counts['ibs_fetch_l1_ic_hit'] += 1
        if icmiss:
            counts['ibs_fetch_l1_ic_miss'] += 1
    if abort:
        counts['ibs_fetch_aborted'] += 1
    if l1miss and not l2miss:
        counts['ibs_fetch_l1_itlb_miss_l2_itlb_hit'] += 1
    if l2miss:
        counts['ibs_fetch_l1_itlb_miss_l2_itlb_miss'] += 1
    if l2_miss_ext:
        counts['ibs_fetch_l2_miss'] += 1
    if itlb_refill:
        counts['ibs_fetch_itlb_refill_lat'] += 1
    if opcache_miss:
        counts['ibs_fetch_op_cache_miss'] += 1
    if l3_miss:
        counts['ibs_fetch_l3_miss'] += 1

def process_op(data, data2, data3, data4):
    # IbsOpData bits:
    #   [15:0]  TagToRetCtr   [18:16] IbsCompToRetCtr (hi bits)
    #   [32] IbsOpBrnRet  [33] IbsOpBrnMisp  [34] IbsOpBrnTaken
    #   [35] IbsOpReturn  [36] IbsOpBrnFuse  [37] IbsOpMicrocode
    tag_ret  = bits(data, 0, 15)
    comp_ret = bits(data, 32, 47)   # IbsCompToRetCtr in upper word
    br_ret   = bit(data, 32)        # re-read from data bits carefully:
    # Actually IbsOpData layout (64-bit):
    #   [15:0] TagToRetCtr  [47:32] CompToRetCtr
    # IbsOpData2 [63:0]: cache/DRAM source info
    # IbsOpData3 [0] IbsLdOp  [1] IbsStOp  [2] IbsDcL1TlbMiss  [3] IbsDcL2TlbMiss
    #            [4] IbsDcL1TlbHit2M [5] IbsDcL1TlbHit1G
    #            [7] IbsDcMiss  [8] IbsDcL2Hit [9] IbsDcMabHit
    #            [10] IbsDcLinAddrValid [11] IbsDcPhyAddrValid
    #            [12] IbsDcLockedOp  [13] IbsDcUcMemAcc [14] IbsDcWcMemAcc
    #            [15] IbsDcMisAcc (misaligned)
    #            [17:16] IbsDcL2TlbPgSz  [32:19] IbsDcMissLat
    # IbsOpData high word has branch info:
    #   [32] BrnRet [33] BrnMisp [34] BrnTaken [35] Return [36] BrnFuse [37] Microcode
    tag_ret  = bits(data, 0,  15)
    comp_ret = bits(data, 32, 47)
    br_ret   = bit(data, 32+32)  # actually in the 64-bit value
    # Simpler: treat data as full 64-bit
    tag_ret   = bits(data, 0,  15)
    comp_ret  = bits(data, 32, 47)
    br_ret    = bit(data, 32)
    br_misp   = bit(data, 33)
    br_taken  = bit(data, 34)
    op_ret    = bit(data, 35)
    br_fuse   = bit(data, 36)
    microcode = bit(data, 37)

    ld_op     = bit(data3, 0)
    st_op     = bit(data3, 1)
    l1tlb_miss= bit(data3, 2)
    l2tlb_miss= bit(data3, 3)
    tlb_2m    = bit(data3, 4)
    tlb_1g    = bit(data3, 5)
    dc_miss   = bit(data3, 7)
    dc_l2hit  = bit(data3, 8)
    mab_hit   = bit(data3, 9)
    locked    = bit(data3, 12)
    uc_mem    = bit(data3, 13)
    wc_mem    = bit(data3, 14)
    misalign  = bit(data3, 15)
    l2tlb_psz = bits(data3, 16, 17)
    dc_miss_lat = bits(data3, 19, 31)

    counts['ibs_all_ops']            += 1
    counts['ibs_tag_to_retire_cycles'] += tag_ret
    counts['ibs_comp_to_retire_cycles'] += comp_ret

    if br_ret:
        counts['ibs_br'] += 1
        counts['ibs_br_tag_to_retire_cycles']  += tag_ret
        counts['ibs_br_comp_to_retire_cycles'] += comp_ret
    if br_ret and br_misp:
        counts['ibs_br_misp'] += 1
        counts['ibs_br_misp_tag_to_retire_cycles']  += tag_ret
        counts['ibs_br_misp_comp_to_retire_cycles'] += comp_ret
    if br_ret and br_taken:
        counts['ibs_taken_br'] += 1
        counts['ibs_taken_br_tag_to_retire_cycles']  += tag_ret
        counts['ibs_taken_br_comp_to_retire_cycles'] += comp_ret
    if br_ret and br_taken and br_misp:
        counts['ibs_taken_br_misp'] += 1
    if op_ret:
        counts['ibs_ret'] += 1
        counts['ibs_ret_tag_to_retire_cycles']  += tag_ret
        counts['ibs_ret_comp_to_retire_cycles'] += comp_ret
    if op_ret and br_misp:
        counts['ibs_ret_misp'] += 1
    if br_fuse:
        counts['ibs_fused_inst_op'] += 1
    if microcode:
        counts['ibs_microcode_op'] += 1

    # Load/Store events
    if ld_op or st_op:
        counts['ibs_load_store'] += 1
    if ld_op:
        counts['ibs_load'] += 1
        if not l1tlb_miss:
            counts['ibs_l1_dtlb_hit'] += 1
            if   tlb_2m: counts['ibs_l1_dtlb_2m'] += 1
            elif tlb_1g: counts['ibs_l1_dtlb_1g'] += 1
            else:        counts['ibs_l1_dtlb_4k'] += 1
        if l1tlb_miss and not l2tlb_miss:
            counts['ibs_dtlb_l1m_l2h'] += 1
            if   l2tlb_psz == 1: counts['ibs_l2_dtlb_2m'] += 1
            elif l2tlb_psz == 2: counts['ibs_l2_dtlb_1g'] += 1
            else:                counts['ibs_l2_dtlb_4k'] += 1
        if l2tlb_miss:
            counts['ibs_dtlb_l1m_l2m'] += 1
        if dc_miss:
            counts['ibs_l1_dc_miss'] += 1
            counts['ibs_ld_l1_dc_miss'] += 1
            counts['ibs_ld_l1_dc_miss_lat'] += dc_miss_lat
        else:
            counts['ibs_l1_dc_hit'] += 1
            counts['ibs_ld_l1_dc_hit'] += 1
        if dc_l2hit:
            counts['ibs_ld_l2_hit'] += 1
        elif dc_miss:
            counts['ibs_ld_l2_miss'] += 1
        if misalign:  counts['ibs_misalign_access'] += 1
        if uc_mem:    counts['ibs_uc_mem_access'] += 1
        if wc_mem:    counts['ibs_wc_mem_access'] += 1
        if locked:    counts['ibs_locked_op'] += 1
        if mab_hit:   counts['ibs_mab_hit'] += 1
        counts['ibs_ld_tag_to_retire_cycles']    += tag_ret
        counts['ibs_ld_st_tag_to_retire_cycles'] += tag_ret
        if uc_mem:    counts['ibs_uc_mem_access_tag_to_retire_cycles'] += tag_ret
        if wc_mem:    counts['ibs_wc_mem_access_tag_to_retire_cycles'] += tag_ret
        if misalign:  counts['ibs_misalign_access_tag_to_retire_cycles'] += tag_ret
    if st_op:
        counts['ibs_store'] += 1
        if not l1tlb_miss:
            if   tlb_2m: counts['ibs_l1_dtlb_2m'] += 1
            elif tlb_1g: counts['ibs_l1_dtlb_1g'] += 1
            else:        counts['ibs_l1_dtlb_4k'] += 1
        if dc_miss:
            counts['ibs_st_l1_dc_miss'] += 1
        else:
            counts['ibs_st_l1_dc_hit'] += 1
        counts['ibs_st_tag_to_retire_cycles']    += tag_ret
        counts['ibs_ld_st_tag_to_retire_cycles'] += tag_ret
    # Data2 (load fill source) - cache/DRAM topology
    if ld_op and dc_miss:
        fill_src = bits(data2, 0, 3)
        if   fill_src == 1:  counts['ibs_ld_local_cache_hit']     += 1
        elif fill_src == 2:  counts['ibs_ld_peer_cache_hit']      += 1
        elif fill_src == 3:  counts['ibs_ld_rmt_cache_hit']       += 1
        elif fill_src == 4:  counts['ibs_ld_local_dram_hit']      += 1
        elif fill_src == 5:  counts['ibs_ld_rmt_dram_hit']        += 1
        elif fill_src == 6:  counts['ibs_ld_dram_hit']            += 1
        elif fill_src == 7:  counts['ibs_ld_nvdimm_hit']          += 1
        elif fill_src == 8:  counts['ibs_ld_local_nvdimm_hit']    += 1
        elif fill_src == 9:  counts['ibs_ld_rmt_nvdimm_hit']      += 1
        elif fill_src == 10: counts['ibs_ld_cache_hit']           += 1
        elif fill_src == 11: counts['ibs_ld_cache_hitm']          += 1
        elif fill_src == 12: counts['ibs_ld_local_cache_hitm']    += 1
        elif fill_src == 13: counts['ibs_ld_peer_cache_hitm']     += 1
        elif fill_src == 14: counts['ibs_ld_rmt_cache_hitm']      += 1
        elif fill_src == 15: counts['ibs_ld_non_main_mem_hit']    += 1

# ── Main parse loop ───────────────────────────────────────────────────────────
fields = {}
cur_event = None

for line in sys.stdin:
    # Detect event header line
    m = re.search(r'\s(ibs_fetch|ibs_op)[/\s]', line)
    if m:
        # Process previous sample before starting new one
        if cur_event == 'ibs_fetch':
            process_fetch(
                fields.get('IbsFetchCtl', 0),
                fields.get('IbsFetchExtCtl', 0)
            )
        elif cur_event == 'ibs_op':
            process_op(
                fields.get('IbsOpData',  0),
                fields.get('IbsOpData2', 0),
                fields.get('IbsOpData3', 0),
                fields.get('IbsOpData4', 0),
            )
        cur_event = m.group(1)
        fields = {}
        continue
    # Detect field line
    m = field_re.match(line)
    if m and cur_event:
        fields[m.group(1)] = int(m.group(2), 16)

# Process last sample
if cur_event == 'ibs_fetch':
    process_fetch(fields.get('IbsFetchCtl',0), fields.get('IbsFetchExtCtl',0))
elif cur_event == 'ibs_op':
    process_op(fields.get('IbsOpData',0), fields.get('IbsOpData2',0),
               fields.get('IbsOpData3',0), fields.get('IbsOpData4',0))

# Write results TSV: name <TAB> count
with open(out_path, 'w') as f:
    for name, cnt in sorted(counts.items()):
        f.write(f'{name}\t{cnt}\n')
print(f"  Decoded {counts.get('ibs_fetch',0)} fetch samples and "
      f"{counts.get('ibs_all_ops',0)} op samples -> {len(counts)} IBS metrics",
      flush=True)
PYIBS

    if [ -f "$IBS_RESULT" ]; then
        ok "IBS decode complete -> $IBS_RESULT"
    else
        warn "IBS decode produced no output."
        IBS_AVAIL=0
    fi
fi

hr
END_TS=$(date +%s)
ELAPSED=$(( END_TS - START_TS ))
ok "All collection complete in ${ELAPSED}s."

# ---------- 8. Post-process into CSV + XLSX ----------------------------------
section "Post-processing results"
IBS_RESULT="${IBS_RESULT:-}"
python3 - "$RESULT" "$CSV" "$XLSX" "$META" "$MANIFEST" "$IBS_MANIFEST" "${IBS_RESULT}" <<'PYEOF'
import re, sys, csv, os
result_path, csv_path, xlsx_path = sys.argv[1], sys.argv[2], sys.argv[3]
meta_path      = sys.argv[4] if len(sys.argv) > 4 else None
manifest_path  = sys.argv[5] if len(sys.argv) > 5 else None
ibs_manifest_p = sys.argv[6] if len(sys.argv) > 6 else None
ibs_result_p   = sys.argv[7] if len(sys.argv) > 7 else None

# Load the event manifest (TSV: event_value, umask, perf_name)
manifest = {}
if manifest_path and os.path.exists(manifest_path):
    with open(manifest_path) as mf:
        for line in mf:
            line = line.strip()
            if not line or line.startswith('#'): continue
            parts = line.split('\t')
            if len(parts) >= 3:
                ev, um, name = parts[0], parts[1], parts[2]
                manifest[name] = (ev, um)

# Parse perf stat output.
# Two formats handled:
#   Normal:    "  12,345,678      event_name"
#   With unit: "  1,234 M         event_name"  (perf inserts M/K between count and name)
#   Raw spec:  "  12,345  cpu/event=0x2,...,name=event_name/"
#              (older perf / attach mode may not honour name=, prints raw spec instead)
row_re = re.compile(
    r'^\s*'
    r'([\d.,]+|<not[\s\w]*>)'   # count or <not counted/supported>
    r'\s+'
    r'(?:[A-Z]\s+)?'            # optional single-letter unit (M, K, G ...)
    r'([A-Za-z0-9_.]+)'         # event name (or "cpu" if raw spec printed)
    r'\b'
)
raw_spec_re = re.compile(r',name=([A-Za-z0-9_.]+)/')   # fallback: extract name= from raw spec

rows = []
with open(result_path, 'r', errors='replace') as f:
    for line in f:
        m = row_re.match(line)
        if not m: continue
        raw, name = m.group(1), m.group(2)
        # Skip timing lines
        if name in ('seconds', 'time'): continue
        # Fallback: if perf printed raw spec instead of the event name,
        # 'name' will be 'cpu' -- extract the real name from name=.../ in the line
        if name == 'cpu':
            m2 = raw_spec_re.search(line)
            if m2:
                name = m2.group(1)
            else:
                continue   # raw spec with no name= field, skip
        if raw.startswith('<'):
            val = None
        else:
            try:    val = int(raw.replace(',', '').replace('.', ''))
            except ValueError: val = None
        ev, um = manifest.get(name, ('', ''))
        rows.append((ev, um, name, val))

# CSV
with open(csv_path, 'w', newline='') as f:
    w = csv.writer(f)
    w.writerow(['Event value', 'umask', 'Event Name', 'Count'])
    for ev, um, n, v in rows:
        w.writerow([ev, um, n, '' if v is None else v])
print(f"  [OK] Wrote {csv_path}  ({len(rows)} events)")

# XLSX
try:
    from openpyxl import Workbook
    from openpyxl.styles import Font, PatternFill, Alignment
    wb = Workbook()
    ws = wb.active; ws.title = "PMC Results"
    headers = ['Event value', 'umask', 'Event Name', 'Count']
    ws.append(headers)
    hdr_font  = Font(bold=True, color="FFFFFF")
    hdr_fill  = PatternFill("solid", fgColor="305496")
    zero_fill = PatternFill("solid", fgColor="F8CBAD")
    zero_font = Font(color="9C0006", bold=True)
    null_fill = PatternFill("solid", fgColor="FFE699")
    null_font = Font(color="7F6000", italic=True)
    for c in ws[1]:
        c.font = hdr_font; c.fill = hdr_fill; c.alignment = Alignment(horizontal="center")

    zero_count = null_count = 0
    zero_rows = []   # accumulate (ev, um, n) for "Needs Attention" sheet
    for ev, um, n, v in rows:
        ws.append([ev, um, n, v if v is not None else 'not counted'])
        r = ws.max_row
        if v == 0:
            for col in range(1, 5):
                ws.cell(row=r, column=col).fill = zero_fill
                ws.cell(row=r, column=col).font = zero_font
            zero_count += 1
            zero_rows.append((ev, um, n))
        elif v is None:
            for col in range(1, 5):
                ws.cell(row=r, column=col).fill = null_fill
                ws.cell(row=r, column=col).font = null_font
            null_count += 1

    ws.column_dimensions['A'].width = 14
    ws.column_dimensions['B'].width = 10
    ws.column_dimensions['C'].width = 64
    ws.column_dimensions['D'].width = 22
    ws.freeze_panes = "A2"
    ws.auto_filter.ref = f"A1:D{ws.max_row}"

    ws.append([])
    ws.append(['Legend:'])
    ws.cell(row=ws.max_row, column=1).font = Font(bold=True)
    ws.append(['  Red  = event returned 0', '', '', f'{zero_count} events'])
    ws.cell(row=ws.max_row, column=1).fill = zero_fill
    ws.cell(row=ws.max_row, column=1).font = zero_font
    ws.append(['  Amber = <not counted>', '', '', f'{null_count} events'])
    ws.cell(row=ws.max_row, column=1).fill = null_fill
    ws.cell(row=ws.max_row, column=1).font = null_font

    # --- "Needs Attention" sheet: all events that returned 0 ---
    ws_na = wb.create_sheet("Needs Attention")
    na_title_font = Font(bold=True, size=13, color="9C0006")
    ws_na.append(["Events that returned a count of 0"])
    ws_na.cell(row=1, column=1).font = na_title_font
    ws_na.append([])
    ws_na.append(['Event value', 'umask', 'Event Name'])
    for c in ws_na[3]:
        c.font = hdr_font; c.fill = hdr_fill; c.alignment = Alignment(horizontal="center")
    for ev, um, n in zero_rows:
        ws_na.append([ev, um, n])
        r = ws_na.max_row
        for col in range(1, 4):
            ws_na.cell(row=r, column=col).fill = zero_fill
            ws_na.cell(row=r, column=col).font = zero_font
    ws_na.column_dimensions['A'].width = 14
    ws_na.column_dimensions['B'].width = 10
    ws_na.column_dimensions['C'].width = 64
    ws_na.freeze_panes = "A4"
    if len(zero_rows) > 0:
        ws_na.auto_filter.ref = f"A3:C{ws_na.max_row}"
    ws_na.append([])
    ws_na.append([f"Total: {zero_count} event(s) returned 0 out of {len(rows)} measured."])
    ws_na.cell(row=ws_na.max_row, column=1).font = Font(bold=True, italic=True)

    # --- IBS Results sheet ---
    ibs_manifest = {}
    if ibs_manifest_p and os.path.exists(ibs_manifest_p):
        with open(ibs_manifest_p) as f:
            for line in f:
                parts = line.strip().split('\t')
                if len(parts) >= 3:
                    ibs_manifest[parts[2]] = (parts[0], parts[1])

    if ibs_result_p and os.path.exists(ibs_result_p) and os.path.getsize(ibs_result_p) > 0:
        ibs_counts = {}
        with open(ibs_result_p) as f:
            for line in f:
                parts = line.strip().split('\t')
                if len(parts) == 2:
                    ibs_counts[parts[0]] = int(parts[1])

        ws_ibs = wb.create_sheet("IBS Results")
        ws_ibs.append(["IBS Sampling Results (ibs_fetch / ibs_op PMU)"])
        ws_ibs.cell(row=1, column=1).font = Font(bold=True, size=13, color="1F4E79")
        ws_ibs.append([])
        ibs_hdrs = ['Event value', 'umask', 'Event Name', 'Derived Count']
        ws_ibs.append(ibs_hdrs)
        for c in ws_ibs[3]:
            c.font = hdr_font; c.fill = hdr_fill; c.alignment = Alignment(horizontal="center")

        ibs_zero_fill = PatternFill("solid", fgColor="F8CBAD")
        ibs_zero_font = Font(color="9C0006", bold=True)
        ibs_zero_count = 0
        # Emit in XML order using ibs_manifest as the ordered key list
        ordered_names = list(ibs_manifest.keys())
        # For names not in manifest (latency sums etc.) append at end
        extra = [n for n in ibs_counts if n not in ibs_manifest]
        for name in ordered_names + extra:
            ev, um = ibs_manifest.get(name, ('', ''))
            cnt = ibs_counts.get(name, 0)
            ws_ibs.append([ev, um, name, cnt])
            r = ws_ibs.max_row
            if cnt == 0:
                for col in range(1, 5):
                    ws_ibs.cell(row=r, column=col).fill = ibs_zero_fill
                    ws_ibs.cell(row=r, column=col).font = ibs_zero_font
                ibs_zero_count += 1

        ws_ibs.column_dimensions['A'].width = 14
        ws_ibs.column_dimensions['B'].width = 10
        ws_ibs.column_dimensions['C'].width = 64
        ws_ibs.column_dimensions['D'].width = 22
        ws_ibs.freeze_panes = "A4"
        ws_ibs.auto_filter.ref = f"A3:D{ws_ibs.max_row}"
        ws_ibs.append([])
        ws_ibs.append([f"Note: counts are derived from IBS samples, not hardware counter reads."])
        ws_ibs.cell(row=ws_ibs.max_row, column=1).font = Font(italic=True)
        print(f"  [OK] IBS Results sheet: {len(ordered_names)+len(extra)} events, "
              f"{ibs_zero_count} zero")
    else:
        ws_ibs = wb.create_sheet("IBS Results")
        ws_ibs.append(["IBS collection was not available on this system."])
        ws_ibs.cell(row=1,column=1).font = Font(italic=True, color="7F7F7F")

    if meta_path and os.path.exists(meta_path):
        ws2 = wb.create_sheet("System Info")
        with open(meta_path) as mf:
            for line in mf:
                if ':' in line:
                    k, _, v = line.partition(':')
                    ws2.append([k.strip(), v.strip()])
        ws2.column_dimensions['A'].width = 20
        ws2.column_dimensions['B'].width = 70
        for c in ws2['A']:
            c.font = Font(bold=True)

    wb.save(xlsx_path)
    print(f"  [OK] Wrote {xlsx_path}")
except Exception as e:
    print(f"  [!!] XLSX skipped ({e}); CSV is available at {csv_path}")
PYEOF

section "Summary"
kv "Raw perf log" "$RESULT"
kv "Per-group log" "$GROUPS_TXT"
kv "CSV summary"  "$CSV"
kv "XLSX report"  "$XLSX"
kv "Metadata"     "$META"
printf "\n${BOLD}${GRN}All done.${RST}\n"
