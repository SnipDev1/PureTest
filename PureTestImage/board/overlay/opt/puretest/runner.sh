#!/bin/bash
#
# runner.sh - PureTestImage test harness.
#
# Runs after boot (puretest.service on tty1). Mounts the FAT32 DATADISK
# partition, lists the test folders on it, compiles a chosen C++ test with
# g++ ON THIS MACHINE, times it with /usr/bin/time (package 'time') and
# reports real/user/sys seconds.
#
# DATADISK layout:
#   tests/<name>/              one folder per test
#        *.cpp, *.cc, *.cxx    sources (compiled together)
#        build.flags           optional: extra g++ flags, one line
#        run.args              optional: extra arguments passed to the binary
#        run.stdin             optional: file piped to the binary's stdin
#   AUTORUN                    optional: test name -> boot, run once, poweroff
#
# Results go to DATADISK/results/<machine>/<test>-<timestamp>/ and are
# summarized in DATADISK/results/summary.tsv (+ printed on the console).
#
set -u

# Save original standard descriptors for direct interactive terminal access
exec 3>&1 4>&2 5<&0

# Ensure logging to /tmp/puretest.log for troubleshooting
LOGFILE="/tmp/puretest.log"
exec > >(tee -a "$LOGFILE") 2>&1

DATADIR=/data
TESTSDIR="$DATADIR/tests"
RESULTSDIR="$DATADIR/results"
RUNS="${RUNS:-3}"            # number of timing repetitions
TIMEOUT="${TIMEOUT:-600}"    # seconds per run (busybox/coreutils timeout)
AO_LEVEL="${AO_LEVEL:-O2}"   # Default AO level: O0, O1, O2, O3, Ofast, Os, all
FLAGS="${FLAGS:--O2 -march=native}"
CURRENT_TEST_FLAGS=""
export TERM="${TERM:-linux}"
export LANG="${LANG:-ru_RU.UTF-8}"
export LC_ALL="${LC_ALL:-ru_RU.UTF-8}"

# Ensure virtual console is in UTF-8 mode and load Cyrillic font
CYRILLIC_FONT_LOGGED=0
setup_cyrillic_console() {
    local tty_dev loaded_font=""
    for tty_dev in /dev/tty1 /dev/tty2; do
        if [ -w "$tty_dev" ]; then
            printf '\033%%G' > "$tty_dev" 2>/dev/null || true
            command -v kbd_mode >/dev/null 2>&1 && kbd_mode -u -C "$tty_dev" 2>/dev/null || true
            if command -v setfont >/dev/null 2>&1; then
                local f
                for f in \
                    /usr/share/consolefonts/CyrSlav-Fixed16.psf.gz \
                    /usr/share/consolefonts/CyrSlav-VGA16.psf.gz \
                    /usr/share/consolefonts/FullCyrSlav-Fixed16.psf.gz \
                    /usr/share/consolefonts/Uni2-Fixed16.psf.gz \
                    CyrSlav-Fixed16; do
                    if setfont -C "$tty_dev" "$f" 2>/dev/null; then
                        [ "$tty_dev" = "/dev/tty1" ] && loaded_font="$f"
                        break
                    fi
                done
            fi
        fi
    done

    if [ "$CYRILLIC_FONT_LOGGED" -eq 0 ]; then
        CYRILLIC_FONT_LOGGED=1
        if [ -n "$loaded_font" ]; then
            echo "[puretest] Console UTF-8 font loaded: $loaded_font" >> /tmp/puretest.log 2>/dev/null || true
        elif ! command -v setfont >/dev/null 2>&1; then
            echo "[puretest] WARNING: setfont not found on PUREROOT — run ./update_usb.sh to install kbd & console-setup" >> /tmp/puretest.log 2>/dev/null || true
        elif [ ! -f /usr/share/consolefonts/CyrSlav-Fixed16.psf.gz ]; then
            echo "[puretest] WARNING: CyrSlav-Fixed16.psf.gz missing on PUREROOT — run ./update_usb.sh to install console-setup" >> /tmp/puretest.log 2>/dev/null || true
        else
            echo "[puretest] WARNING: setfont failed on /dev/tty1" >> /tmp/puretest.log 2>/dev/null || true
        fi
    fi
}
setup_cyrillic_console

# ---------------------------------------------------------------- machine id
# Read raw DMI product name and sanitize against FAT32-illegal characters (/\:*?"<>|)
RAW_MACHINE=$(cat /sys/class/dmi/id/product_name 2>/dev/null || echo unknown)
MACHINE=$(echo "$RAW_MACHINE" | tr -c 'a-zA-Z0-9._-' '_' | sed 's/^_//; s/_$//')
[ -z "$MACHINE" ] && MACHINE="unknown"

LOGICAL_THREADS=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)
PHYSICAL_CORES=$(grep -E '^(core id|physical id)' /proc/cpuinfo 2>/dev/null | paste - - | sort -u | wc -l 2>/dev/null || echo 1)
if [ "$PHYSICAL_CORES" -le 0 ]; then
    PHYSICAL_CORES=$(grep -m1 'cpu cores' /proc/cpuinfo 2>/dev/null | awk '{print $4}' || echo "$LOGICAL_THREADS")
fi
[ "$PHYSICAL_CORES" -le 0 ] && PHYSICAL_CORES=1
CPUS="$LOGICAL_THREADS"
SECOND_CPU="${SECOND_CPU:-}"
CPU=$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | sed 's/.*: *//' || echo unknown)
MEM=$(awk '/^MemTotal:/ {print int($2/1024)" MiB"}' /proc/meminfo 2>/dev/null || echo unknown)

log() { echo "[puretest] $*"; }

log "=========================================================="
log "PureTestImage Harness Starting"
log "Timestamp: $(date -u +'%Y-%m-%d %H:%M:%SZ' 2>/dev/null || date)"
log "Terminal : $(tty 2>/dev/null || echo 'non-tty')"
log "Machine  : $MACHINE ($RAW_MACHINE) | $PHYSICAL_CORES cores, $LOGICAL_THREADS threads ($CPU) | $MEM RAM"
log "=========================================================="

# ----------------------------------------------------------- cpu governor
set_performance_mode() {
    local gov="${1:-${GOVERNOR:-performance}}"
    log "Configuring CPU governor to '$gov'..."
    for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [ -f "$g" ] && echo "$gov" > "$g" 2>/dev/null || true
    done
    for epp in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
        [ -f "$epp" ] && echo "$gov" > "$epp" 2>/dev/null || true
    done

    # Ensure CPU boost is active for both AMD (CPB/PBO) and Intel (Turbo)
    if [ -f /sys/devices/system/cpu/cpufreq/boost ]; then
        echo 1 > /sys/devices/system/cpu/cpufreq/boost 2>/dev/null || true
    fi
    for b in /sys/devices/system/cpu/cpu*/cpufreq/boost; do
        [ -f "$b" ] && echo 1 > "$b" 2>/dev/null || true
    done
    if [ -f /sys/devices/system/cpu/intel_pstate/no_turbo ]; then
        echo 0 > /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null || true
    fi

    # Apply via cpupower utility if available
    if command -v cpupower >/dev/null 2>&1; then
        cpupower frequency-set -g "$gov" >/dev/null 2>&1 || true
        cpupower set -b 0 >/dev/null 2>&1 || true
    fi
}
set_performance_mode

# ------------------------------------------------------------------- mount
# Wait for the DATADISK partition to appear and mount it cleanly (with auto-repair).
mount_exec() {
    local data_dev=""
    local tries=0
    while [ "$tries" -lt 20 ]; do
        data_dev=$(blkid -L DATADISK 2>/dev/null || true)
        [ -n "$data_dev" ] && break
        tries=$((tries + 1))
        sleep 0.5
    done

    # Already mounted (by fstab or a previous run)?
    if mountpoint -q "$DATADIR" 2>/dev/null; then
        if touch "$DATADIR/.rw_test" 2>/dev/null; then
            rm -f "$DATADIR/.rw_test"
            log "DATADISK already mounted rw on $DATADIR"
            mkdir -p "$TESTSDIR" "$RESULTSDIR"
            return 0
        else
            log "WARNING: DATADISK is mounted READ-ONLY! Attempting repair & remount..."
            umount -l "$DATADIR" 2>/dev/null || true
        fi
    fi

    if [ -n "$data_dev" ] && [ -b "$data_dev" ]; then
        log "Found DATADISK device: $data_dev. Repairing filesystem if dirty..."
        fsck.vfat -a -w "$data_dev" 2>/dev/null || dosfsck -a "$data_dev" 2>/dev/null || true
        mkdir -p "$DATADIR"
        if mount -o rw,noatime "$data_dev" "$DATADIR" 2>/dev/null; then
            log "DATADISK successfully mounted rw on $DATADIR"
        else
            log "WARNING: Mount failed for $data_dev; attempting mount by label..."
            mount -o rw,noatime -L DATADISK "$DATADIR" 2>/dev/null || true
        fi
    else
        log "WARNING: DATADISK device not found; using RAM fallback /tmp/data"
        DATADIR=/tmp/data
        TESTSDIR="$DATADIR/tests"
        RESULTSDIR="$DATADIR/results"
    fi
    mkdir -p "$TESTSDIR" "$RESULTSDIR"
}

# ---------------------------------------------------------------- detection
list_tests() {
    if [ -d "$TESTSDIR" ]; then
        # shellcheck disable=SC2012
        ls -d "$TESTSDIR"/*/ 2>/dev/null | sed "s|$TESTSDIR/||; s|/$||" || true
    fi
}

have_test() { # $1 = name
    [ -n "$1" ] && [ -d "$TESTSDIR/$1" ]
}

is_lab_test() { # $1 = test dir path or test name
    local dir="$1"
    if [ ! -d "$dir" ] && [ -d "$TESTSDIR/$1" ]; then
        dir="$TESTSDIR/$1"
    fi
    [ -d "$dir" ] && [ -f "$dir/base.cpp" ] && [ -f "$dir/opt.cpp" ] && [ -f "$dir/inputs.txt" ]
}

# ------------------------------------------------------------- Multithreading helpers
is_multithreaded_test() { # $1 = test dir path or test name
    local dir="$1"
    if [ ! -d "$dir" ] && [ -d "$TESTSDIR/$1" ]; then
        dir="$TESTSDIR/$1"
    fi
    [ ! -d "$dir" ] && return 1
    [ -f "$dir/threads.txt" ] && return 0
    if [ -f "$dir/build.flags" ]; then
        grep -q -E '(-fopenmp|-pthread)' "$dir/build.flags" 2>/dev/null && return 0
    fi
    for f in "$dir"/*.cpp "$dir"/*.cc "$dir"/*.cxx "$dir"/*.c; do
        if [ -f "$f" ]; then
            grep -q -E '(#include *<omp\.h>|#include *<thread>|#pragma *omp|pthread_create)' "$f" 2>/dev/null && return 0
        fi
    done
    return 1
}

parse_cpu_specs() { # $1 = spec string (e.g. "6:12", "6 12", "6c 12t")
    local spec="${1:-}"
    local nums=($(echo "$spec" | grep -oE '[0-9]+' || true))
    if [ ${#nums[@]} -ge 2 ]; then
        echo "${nums[0]} ${nums[1]}"
    elif [ ${#nums[@]} -eq 1 ]; then
        echo "${nums[0]} ${nums[0]}"
    fi
}

calculate_thread_grid() { # $1 = c1, $2 = t1, $3 = second_cpu_spec
    local c1="${1:-$PHYSICAL_CORES}"
    local t1="${2:-$LOGICAL_THREADS}"
    local sec_spec="${3:-${SECOND_CPU:-}}"

    local c2="" t2=""
    if [ -n "$sec_spec" ]; then
        read -r c2 t2 <<< "$(parse_cpu_specs "$sec_spec")"
    fi

    local -A seen=()
    local pts=(1 2)
    local max_c="$c1"
    [ -n "$c2" ] && [ "$c2" -gt "$max_c" ] && max_c="$c2"

    local p=2
    while [ "$p" -le "$max_c" ]; do
        pts+=("$p")
        p=$((p * 2))
    done

    pts+=("$c1" "$t1" $((2 * t1)))

    if [ -n "$c2" ] && [ -n "$t2" ] && [ "$c2" -gt 0 ] && [ "$t2" -gt 0 ]; then
        local max_t="$t1"
        [ "$t2" -gt "$max_t" ] && max_t="$t2"
        pts+=("$c2" "$t2" $((2 * t2)) $((4 * max_t)))
    else
        pts+=($((4 * t1)))
    fi

    local unique=()
    for pt in "${pts[@]}"; do
        if [ "$pt" -gt 0 ] && [ -z "${seen[$pt]:-}" ]; then
            seen[$pt]=1
            unique+=("$pt")
        fi
    done

    local sorted=($(printf "%s\n" "${unique[@]}" | sort -n))
    echo "${sorted[*]}"
}

# ------------------------------------------------------------------ AO (Optimization)
get_ao_flags() { # $1 = AO level (O0, O1, O2, O3, Ofast, Os, default)
    local lvl="${1:-${AO_LEVEL:-O2}}"
    case "$lvl" in
        0|O0|o0|-O0)
            echo "-O0 -fno-builtin"
            ;;
        1|O1|o1|-O1)
            echo "-O1"
            ;;
        2|O2|o2|-O2)
            echo "-O2 -march=native"
            ;;
        3|O3|o3|-O3)
            echo "-O3 -march=native"
            ;;
        fast|Ofast|ofast|FAST|-Ofast)
            echo "-Ofast -march=native -flto"
            ;;
        s|Os|os|size|-Os)
            echo "-Os"
            ;;
        *)
            echo "$lvl"
            ;;
    esac
}

# ------------------------------------------------------------------ compile
compile_test() { # $1 = test dir (path), $2 = workdir, $3 = optional ao_level
    local srcdir="$1" work="$2"
    local ao_lvl="${3:-$AO_LEVEL}"
    local ao_flags
    ao_flags=$(get_ao_flags "$ao_lvl")

    rm -rf "$work"; mkdir -p "$work"

    # 1. Script test: if run.sh is provided, copy test assets and use it directly
    if [ -f "$srcdir/run.sh" ]; then
        cp -r "$srcdir"/. "$work/" 2>/dev/null || true
        chmod +x "$work/run.sh"
        echo "Script runner detected: run.sh (AO: $ao_lvl)" > "$work/build.log"
        log "using script test: run.sh (AO: $ao_lvl)"
        CURRENT_TEST_FLAGS="(script runner)"
        return 0
    fi

    # 2. Makefile test: if Makefile is provided, run make
    if [ -f "$srcdir/Makefile" ] || [ -f "$srcdir/makefile" ]; then
        cp -r "$srcdir"/. "$work/" 2>/dev/null || true
        log "building with Makefile (AO: $ao_lvl, flags: $ao_flags)"
        ( cd "$work" && make CXXFLAGS="$ao_flags" CFLAGS="$ao_flags" ) >"$work/build.log" 2>&1
        if [ -x "$work/test" ] || [ -x "$work/run" ]; then
            log "build OK"
            CURRENT_TEST_FLAGS="Makefile ($ao_flags)"
            return 0
        else
            log "ERROR: make build failed (see build.log)"
            return 1
        fi
    fi

    # 3. Native C++ compilation
    local custom_flags=""
    if [ -f "$srcdir/build.flags" ]; then
        custom_flags=$(head -1 "$srcdir/build.flags")
    fi

    # Strip existing -O... and -flto from test build.flags so requested AO level takes full precedence
    local clean_custom
    clean_custom=$(echo "$custom_flags" | sed -E 's/-O[0-9a-zA-Z]+//g; s/-flto//g; s/  */ /g; s/^ //; s/ $//')

    local final_flags="$clean_custom $ao_flags"
    # shellcheck disable=SC2086
    final_flags=$(echo $final_flags)

    # Copy all test assets (source code, headers, data files) into workdir
    cp -r "$srcdir"/. "$work/" 2>/dev/null || true

    local cpp_count
    cpp_count=$(ls "$work"/*.cpp "$work"/*.cc "$work"/*.cxx 2>/dev/null | wc -l)
    if [ "$cpp_count" -eq 0 ]; then
        log "ERROR: no C++ sources or run.sh in $srcdir"
        return 1
    fi

    log "compiling [AO: $ao_lvl]: g++ $final_flags ($cpp_count file(s))"
    local srcs
    srcs=$(ls "$work"/*.cpp "$work"/*.cc "$work"/*.cxx 2>/dev/null)
    # shellcheck disable=SC2086
    ( cd "$work" && g++ $final_flags -o ./test $srcs ) \
        >"$work/build.log" 2>&1
    if [ ! -x "$work/test" ]; then
        log "ERROR: build failed. Compiler output:"
        cat "$work/build.log" 2>/dev/null | tail -n 25 || true
        return 1
    fi
    log "build OK"
    CURRENT_TEST_FLAGS="$final_flags"
    return 0
}

# --------------------------------------------------------------------- run
# Times a single execution of the test binary or script. /usr/bin/time -f prints
# "REAL USER SYS" (elapsed/user/system, seconds) to $work/.time and lets
# the command's exit status through. Returns: client status; sets TIMING.
run_once() { # $1 = workdir, $2 = optional run_index
    local work="$1"
    local idx="${2:-}"
    rm -f "$work/.time" "$work/run.out" "$work/run.err"

    local exe="./test"
    if [ -x "$work/run.sh" ]; then
        exe="./run.sh"
    elif [ -x "$work/run" ]; then
        exe="./run"
    fi

    # build the command inside a subshell so we can set positional params cleanly
    (
        cd "$work"
        if [ -n "${RUNARGS:-}" ]; then
            eval "set -- $RUNARGS"
        else
            set --
        fi
        if [ -n "${STDIN_FILE:-}" ]; then
            /usr/bin/time -f "%e %U %S" -o "$work/.time" \
                timeout "$TIMEOUT" "$exe" "$@" < "$STDIN_FILE"
        else
            /usr/bin/time -f "%e %U %S" -o "$work/.time" \
                timeout "$TIMEOUT" "$exe" "$@"
        fi
    ) >"$work/run.out" 2>"$work/run.err"
    local rc=$?

    local real="-" user="-" sys="-"
    if [ -f "$work/.time" ]; then
        read -r real user sys < "$work/.time"
    fi
    TIMING="$real $user $sys"

    if [ -n "$idx" ]; then
        cp "$work/run.out" "$work/run_${idx}.out" 2>/dev/null || true
        cp "$work/run.err" "$work/run_${idx}.err" 2>/dev/null || true
    fi

    return "$rc"
}

# ------------------------------------------------------------------ report
write_report() { # $1 = testname, $2 = resultdir, $3 = ao_level, $4 = flags
    local clean_machine clean_cpu
    clean_machine=$(echo "$MACHINE" | tr '\t\r\n' ' ' | sed 's/  */ /g')
    clean_cpu=$(echo "$CPU" | tr '\t\r\n' ' ' | sed 's/  */ /g')
    local report_ao="${3:-$AO_LEVEL}"
    local report_flags="${4:-$FLAGS}"
    cat > "$2/report.txt" <<EOF
Test       : $1
Machine    : $clean_machine ($RAW_MACHINE)
CPU        : $clean_cpu
Cores      : $CPUS
Memory     : $MEM
Compiler   : $(g++ --version 2>/dev/null | head -1)
AO Level   : $report_ao
Flags      : $report_flags
Timestamp  : $(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date)
-- runs (real user sys seconds) --
$(cat "$2/times.txt")
EOF
    {
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t' \
            "$(date -u +%Y%m%d_%H%M%S)" "$clean_machine" "$clean_cpu" "$CPUS" "$1" "$report_ao" "$report_flags"
        tr '\n' '\t' < "$2/times.txt"; echo
    } >> "$RESULTSDIR/summary.tsv"
    sync
}

# ----------------------------------------------------------- full AO benchmark
run_test_all_ao() { # $1 = test name
    local name="$1"
    have_test "$name" || { log "no such test: $name"; return 1; }

    local levels=("O0" "O1" "O2" "O3" "Ofast")
    local matrix_file="/tmp/ao_matrix_${name}.txt"
    local now
    now=$(date -u +%Y%m%d-%H%M%S 2>/dev/null || date +%s)
    local all_resdir="$RESULTSDIR/$MACHINE/${name}-AO_ALL-${now}"
    mkdir -p "$all_resdir"

    echo
    log "================================================================================"
    log ">>> Starting AO Benchmark Matrix for: $name (Levels: ${levels[*]}) <<<"
    log "================================================================================"

    local base_time="0"
    local lvl_real_list=""
    local lvl_user_list=""
    local lvl_flags_list=""

    for lvl in "${levels[@]}"; do
        echo
        log "--------------------------------------------------------"
        log "Running $name with AO Level: $lvl"
        log "--------------------------------------------------------"

        local srcdir="$TESTSDIR/$name"
        local work="/tmp/w-${name}-${lvl}"
        CURRENT_TEST_FLAGS=""

        if ! compile_test "$srcdir" "$work" "$lvl"; then
            log "ERROR: Compilation failed for $name at AO level $lvl"
            lvl_real_list="${lvl_real_list}${lvl}:FAIL\n"
            lvl_user_list="${lvl_user_list}${lvl}:FAIL\n"
            lvl_flags_list="${lvl_flags_list}${lvl}:COMPILE_ERROR\n"
            continue
        fi

        lvl_flags_list="${lvl_flags_list}${lvl}:${CURRENT_TEST_FLAGS}\n"

        RUNARGS=""
        [ -f "$srcdir/run.args" ] && RUNARGS=$(cat "$srcdir/run.args")
        export STDIN_FILE=""
        [ -f "$srcdir/run.stdin" ] && STDIN_FILE="$srcdir/run.stdin"
        export AO_LEVEL="$lvl"

        local t_real="-" t_user="-"
        local i=0
        mkdir -p "$all_resdir/$lvl"
        : > "$all_resdir/$lvl/run.out"
        : > "$all_resdir/$lvl/run.err"

        while [ "$i" -lt "$RUNS" ]; do
            i=$((i+1))
            TIMING=""
            log "run $i/$RUNS [AO: $lvl]"
            local cur_r="-" cur_u="-" cur_s="-"
            if run_once "$work" "$i"; then
                if [ -n "$TIMING" ]; then
                    read -r cur_r cur_u cur_s <<< "$TIMING"
                    if [ "$t_real" = "-" ]; then
                        t_real="$cur_r"
                        t_user="$cur_u"
                    else
                        local is_faster
                        is_faster=$(awk -v cur="$cur_r" -v best="$t_real" 'BEGIN { if (cur > 0 && (best <= 0 || cur < best)) print 1; else print 0 }' 2>/dev/null || echo 0)
                        if [ "$is_faster" -eq 1 ]; then
                            t_real="$cur_r"
                            t_user="$cur_u"
                        fi
                    fi
                fi
            else
                log "WARNING: Run $i failed (exit $?)"
            fi

            cp "$work/run.out" "$all_resdir/$lvl/run_${i}.out" 2>/dev/null || true
            cp "$work/run.err" "$all_resdir/$lvl/run_${i}.err" 2>/dev/null || true

            {
                if [ "$RUNS" -gt 1 ]; then
                    echo "================================================================================"
                    echo "RUN $i/$RUNS [AO: $lvl]  (Real: ${cur_r}s)"
                    echo "--------------------------------------------------------------------------------"
                fi
                cat "$work/run.out"
                echo
            } >> "$all_resdir/$lvl/run.out"

            if [ -s "$work/run.err" ]; then
                {
                    if [ "$RUNS" -gt 1 ]; then
                        echo "--- RUN $i/$RUNS ERRORS ---"
                    fi
                    cat "$work/run.err"
                    echo
                } >> "$all_resdir/$lvl/run.err"
            fi
        done

        lvl_real_list="${lvl_real_list}${lvl}:${t_real}\n"
        lvl_user_list="${lvl_user_list}${lvl}:${t_user}\n"

        if [ "$lvl" = "O0" ] && [ -n "$t_real" ] && [ "$t_real" != "-" ] && [ "$t_real" != "FAIL" ]; then
            base_time="$t_real"
        fi

        cp "$all_resdir/$lvl/run.out" "$all_resdir/$lvl/out.txt" 2>/dev/null || true
        cp "$all_resdir/$lvl/run.out" "$srcdir/out_${lvl}.txt" 2>/dev/null || true
        cp "$work/build.log" "$all_resdir/$lvl/build.log" 2>/dev/null || true
    done

    # Format and display summary matrix table
    {
        echo
        echo "===================================================================================================="
        echo "AO OPTIMIZATION BENCHMARK MATRIX: $name"
        echo "Machine   : $MACHINE ($CPUS cores, $CPU)"
        echo "Timestamp : $(date -u +'%Y-%m-%d %H:%M:%SZ' 2>/dev/null || date)"
        echo "----------------------------------------------------------------------------------------------------"
        printf "  %-8s | %-36s | %10s | %10s | %14s\n" "AO Level" "Compiler Flags" "Real Time" "User Time" "Speedup vs O0"
        echo "----------------------------------------------------------------------------------------------------"

        for lvl in "${levels[@]}"; do
            local r u fl speedup
            r=$(printf "%b" "$lvl_real_list" | grep "^${lvl}:" | head -1 | cut -d: -f2-)
            u=$(printf "%b" "$lvl_user_list" | grep "^${lvl}:" | head -1 | cut -d: -f2-)
            fl=$(printf "%b" "$lvl_flags_list" | grep "^${lvl}:" | head -1 | cut -d: -f2-)
            [ -z "$r" ] && r="-"
            [ -z "$u" ] && u="-"
            [ -z "$fl" ] && fl="-"
            [ ${#fl} -gt 36 ] && fl="${fl:0:33}..."
            speedup="-"

            if [ "$base_time" != "0" ] && [ "$r" != "-" ] && [ "$r" != "FAIL" ]; then
                speedup=$(awk -v b="$base_time" -v cur="$r" 'BEGIN { if (cur > 0) printf "%.2fx", b/cur; else print "-" }' 2>/dev/null || echo "-")
                [ "$lvl" = "O0" ] && speedup="1.00x (base)"
            fi

            printf "  %-8s | %-36s | %9ss | %9ss | %14s\n" "$lvl" "$fl" "$r" "$u" "$speedup"
        done
        echo "===================================================================================================="
        echo
    } | tee "$matrix_file"

    cp "$matrix_file" "$all_resdir/ao_matrix.txt" 2>/dev/null || true
    cp "$matrix_file" "$DATADIR/results/ao_matrix_${name}.txt" 2>/dev/null || true
    cat "$matrix_file" >> "$DATADIR/out.txt" 2>/dev/null || true

    log "Matrix saved to: $DATADIR/results/ao_matrix_${name}.txt and DATADISK/out.txt"
    return 0
}

# -------------------------------------------------------- thread scaling benchmark
run_thread_benchmark() { # $1 = test name, $2 = optional resdir
    local name="$1"
    local lab_resdir="${2:-}"
    have_test "$name" || { log "no such test: $name"; return 1; }
    local srcdir="$TESTSDIR/$name"

    local work_opt="/tmp/lab_${name}_opt_O2"
    if [ ! -x "$work_opt/bin" ]; then
        mkdir -p "$work_opt"
        log "Компиляция '$name' для исследования масштабируемости (O2 + OpenMP)..."
        local flags="-O2 -march=native"
        if [ -f "$srcdir/build.flags" ]; then
            flags="$flags $(cat "$srcdir/build.flags")"
        else
            flags="$flags -fopenmp -pthread"
        fi
        local src_file="$srcdir/opt.cpp"
        [ ! -f "$src_file" ] && src_file=$(ls "$srcdir"/*.cpp "$srcdir"/*.cc "$srcdir"/*.c 2>/dev/null | head -1)
        if [ -z "$src_file" ] || [ ! -f "$src_file" ]; then
            log "Ошибка: исходный код в '$srcdir' не найден"
            return 1
        fi
        # shellcheck disable=SC2086
        g++ -I/usr/local/include -I"$srcdir" $flags -o "$work_opt/bin" "$src_file" -lm > "$work_opt/build.log" 2>&1
        if [ $? -ne 0 ]; then
            log "Ошибка компиляции '$name':"
            cat "$work_opt/build.log"
            return 1
        fi
    fi

    # Extract optional x and last N from inputs.txt
    local thread_x="" last_n=""
    if [ -f "$srcdir/inputs.txt" ]; then
        local last_input
        last_input=$(sed 's/\r$//; s/[[:space:]]*#.*$//; /^[[:space:]]*$/d' "$srcdir/inputs.txt" 2>/dev/null | tail -n 1)
        if [ -n "$last_input" ]; then
            local parts=($last_input)
            if [ ${#parts[@]} -ge 2 ]; then
                thread_x="${parts[0]}"
                last_n="${parts[1]}"
            elif [ ${#parts[@]} -eq 1 ]; then
                last_n="${parts[0]}"
            fi
        fi
    fi

    # Determine input N (threads_n.txt > THREAD_N > dynamic calibration)
    local thread_n=""
    if [ -f "$srcdir/threads_n.txt" ]; then
        thread_n=$(head -1 "$srcdir/threads_n.txt" | tr -d ' \r\n')
    elif [ -n "${THREAD_N:-}" ]; then
        thread_n=$(echo "$THREAD_N" | tr -d ' \r\n')
    else
        local target_sec="${THREAD_TARGET_SEC:-2.0}"
        local probe_n=50000000
        if [ -n "$last_n" ] && [ "$last_n" -lt 50000000 ] 2>/dev/null && [ "$last_n" -ge 100000 ] 2>/dev/null; then
            probe_n="$last_n"
        fi

        local step=0 t_probe=""
        while [ "$step" -lt 3 ]; do
            step=$((step + 1))
            local probe_stdin
            if [ -n "$thread_x" ]; then
                probe_stdin=$(printf "%s\n%s\n1\n" "$thread_x" "$probe_n")
            else
                probe_stdin=$(printf "%s\n1\n" "$probe_n")
            fi
            rm -f "$work_opt/.time" "$work_opt/run.out" "$work_opt/run.err"
            printf "%s" "$probe_stdin" | OMP_NUM_THREADS=1 /usr/bin/time -f "%e" -o "$work_opt/.time" timeout "$TIMEOUT" "$work_opt/bin" > "$work_opt/run.out" 2> "$work_opt/run.err"
            local rc_p=$?
            if [ "$rc_p" -ne 0 ]; then
                t_probe=""
                break
            fi
            t_probe=$(grep -i "Затраченное время:" "$work_opt/run.out" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1)
            [ -z "$t_probe" ] && t_probe=$(cat "$work_opt/.time" 2>/dev/null | tr -d ' \r\n')

            local too_fast
            too_fast=$(LC_ALL=C awk -v tp="$t_probe" 'BEGIN { print (tp+0 < 0.05) ? 1 : 0 }' 2>/dev/null || echo 0)
            if [ "$too_fast" -eq 1 ] && [ "$probe_n" -lt 5000000000 ]; then
                probe_n=$((probe_n * 10))
                [ "$probe_n" -gt 5000000000 ] && probe_n=5000000000
            else
                break
            fi
        done

        local valid_probe
        valid_probe=$(LC_ALL=C awk -v tp="$t_probe" 'BEGIN { print (tp+0 > 0) ? 1 : 0 }' 2>/dev/null || echo 0)
        if [ "$valid_probe" -eq 1 ]; then
            thread_n=$(LC_ALL=C awk -v pn="$probe_n" -v tp="$t_probe" -v ts="$target_sec" 'BEGIN {
                raw = pn * (ts / tp);
                if (raw >= 500000000) step = 50000000;
                else if (raw >= 100000000) step = 10000000;
                else if (raw >= 10000000) step = 1000000;
                else step = 100000;
                n = int((raw / step) + 0.5) * step;
                if (n < 1000000) n = 1000000;
                if (n > 10000000000) n = 10000000000;
                printf "%.0f", n;
            }' 2>/dev/null)
            log "Калибровка N (1 поток): N=$probe_n -> ${t_probe}с => выбрано N=$thread_n (цель ${target_sec}с)"
        else
            thread_n="${last_n:-500000000}"
            log "Калибровка N не удалась, используется N=$thread_n"
        fi
    fi
    [ -z "$thread_n" ] && thread_n="${last_n:-500000000}"

    # Prompt for 2nd CPU if unset and interactive
    if [ -z "$SECOND_CPU" ] && [ -t 0 ]; then
        echo
        echo "=========================================================="
        echo "НАСТРОЙКА СЕТКИ ПОТОКОВ (Сравнение двух процессоров)"
        echo "Текущий CPU1: $PHYSICAL_CORES ядер, $LOGICAL_THREADS потоков ($CPU)"
        printf "Введите параметры CPU2 (ядра:потоки, напр. 6:12) или Enter для только CPU1: "
        read -r user_sec
        if [ -n "$user_sec" ]; then
            local parsed_sec
            parsed_sec=$(parse_cpu_specs "$user_sec")
            if [ -n "$parsed_sec" ]; then
                read -r c2_val t2_val <<< "$parsed_sec"
                SECOND_CPU="${c2_val}:${t2_val}"
                echo "$SECOND_CPU" > "$DATADIR/second_cpu.txt" 2>/dev/null || true
                log "Второй процессор сохранен: $SECOND_CPU"
            fi
        fi
    fi

    local thread_list=()
    if [ -f "$srcdir/threads.txt" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            line=$(echo "$line" | sed 's/\r$//; s/[[:space:]]*#.*$//; /^[[:space:]]*$/d')
            [ -n "$line" ] && thread_list+=("$line")
        done < "$srcdir/threads.txt"
    else
        thread_list=($(calculate_thread_grid "$PHYSICAL_CORES" "$LOGICAL_THREADS" "${SECOND_CPU:-}"))
    fi

    local sec_c="" sec_t=""
    if [ -n "${SECOND_CPU:-}" ]; then
        read -r sec_c sec_t <<< "$(parse_cpu_specs "$SECOND_CPU")"
    fi

    local th_runs="${RUNS:-3}"
    [ "$th_runs" -lt 1 ] 2>/dev/null && th_runs=1

    echo
    log "Running multithreaded scaling benchmark for: $name (binary: opt_O2, runs: $th_runs)"
    log "Текущий CPU1 : $PHYSICAL_CORES ядер, $LOGICAL_THREADS потоков ($CPU)"
    if [ -n "$sec_c" ]; then
        log "Второй CPU2  : $sec_c ядер, $sec_t потоков"
    fi
    log "Сетка тестов : ${thread_list[*]}"
    log "Параметр N   : $thread_n"

    local t1_time=""
    local thread_rows_tsv=()
    local thread_rows_txt=()

    for t in "${thread_list[@]}"; do
        local run_stdin
        if [ -n "$thread_x" ]; then
            run_stdin=$(printf "%s\n%s\n%s\n" "$thread_x" "$thread_n" "$t")
        else
            run_stdin=$(printf "%s\n%s\n" "$thread_n" "$t")
        fi

        local t_val="-"
        local r_idx=0
        while [ "$r_idx" -lt "$th_runs" ]; do
            r_idx=$((r_idx + 1))
            rm -f "$work_opt/.time" "$work_opt/run.out" "$work_opt/run.err"
            printf "%s" "$run_stdin" | OMP_NUM_THREADS="$t" /usr/bin/time -f "%e" -o "$work_opt/.time" timeout "$TIMEOUT" "$work_opt/bin" > "$work_opt/run.out" 2> "$work_opt/run.err"
            local rc_t=$?
            if [ "$rc_t" -eq 0 ]; then
                local cur_t
                cur_t=$(grep -i "Затраченное время:" "$work_opt/run.out" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1)
                [ -z "$cur_t" ] && cur_t=$(cat "$work_opt/.time" 2>/dev/null | tr -d ' \r\n')
                if [ -n "$cur_t" ]; then
                    if [ "$t_val" = "-" ]; then
                        t_val="$cur_t"
                    else
                        local is_faster
                        is_faster=$(LC_ALL=C awk -v cur="$cur_t" -v best="$t_val" 'BEGIN { print (cur+0 > 0 && (best+0 <= 0 || cur+0 < best+0)) ? 1 : 0 }' 2>/dev/null || echo 0)
                        [ "$is_faster" -eq 1 ] && t_val="$cur_t"
                    fi
                fi
            else
                log "   [threads: $t, run $r_idx/$th_runs] failed (exit $rc_t)"
            fi
        done

        if [ "$t" -eq 1 ] && [ "$t_val" != "-" ]; then
            t1_time="$t_val"
        fi

        local speedup="-"
        local eff="-"
        if [ "$t_val" != "-" ] && [ -n "$t1_time" ] && [ "$t1_time" != "-" ]; then
            read -r speedup eff <<< $(LC_ALL=C awk -v t1="$t1_time" -v tt="$t_val" -v th="$t" 'BEGIN {
                if (tt > 0 && t1 > 0) {
                    s = t1 / tt;
                    e = (s / th) * 100.0;
                    printf "%.2f\t%.1f%%", s, e;
                } else {
                    print "-\t-";
                }
            }')
        fi

        thread_rows_tsv+=("$t	$t_val	$speedup	$eff")
        thread_rows_txt+=("$(printf "%-12s | %-16s | %-16s | %-14s" "$t" "${t_val}с" "${speedup}x" "$eff")")
        log "   [threads: $t] time=${t_val}s, speedup=${speedup}x, efficiency=${eff}"
    done

    if [ -z "$lab_resdir" ]; then
        local now
        now=$(date -u +%Y%m%d-%H%M%S 2>/dev/null || date +%s)
        lab_resdir="$RESULTSDIR/$MACHINE/${name}-threads-${now}"
        mkdir -p "$lab_resdir"
    fi

    local thr_tsv="$lab_resdir/threads_table.tsv"
    local thr_txt="$lab_resdir/threads_table.txt"

    {
        printf "Число потоков (T)\tВремя t(T), сек. (N=%s)\tУскорение S (t1/tT)\tЭффективность E (S/T, %%)\n" "$thread_n"
        for r in "${thread_rows_tsv[@]}"; do
            echo "$r"
        done
    } > "$thr_tsv"

    {
        echo "=================================================================================================="
        echo "ТАБЛИЦА 3. ИССЛЕДОВАНИЕ МАСШТАБИРУЕМОСТИ ОТ КОЛИЧЕСТВА ПОТОКОВ: $name"
        echo "Параметр N         : $thread_n (уровень оптимизации: O2)"
        echo "Текущий CPU (CPU1) : $MACHINE ($PHYSICAL_CORES ядер, $LOGICAL_THREADS потоков, $CPU)"
        if [ -n "${SECOND_CPU:-}" ]; then
            echo "Второй CPU (CPU2)  : $sec_c ядер, $sec_t потоков"
        fi
        echo "Сетка потоков      : ${thread_list[*]}"
        echo "Timestamp          : $(date -u +'%Y-%m-%d %H:%M:%SZ' 2>/dev/null || date)"
        echo "--------------------------------------------------------------------------------------------------"
        printf "%-12s | %-16s | %-16s | %-14s\n" "Потоки (T)" "Время t(T)" "Ускорение S" "Эффективность"
        echo "--------------------------------------------------------------------------------------------------"
        for line in "${thread_rows_txt[@]}"; do
            echo "$line"
        done
        echo "=================================================================================================="
    } > "$thr_txt"

    mkdir -p "$DATADIR/results"
    cp "$thr_tsv" "$DATADIR/results/${name}_threads.tsv" 2>/dev/null || true
    cp "$thr_txt" "$DATADIR/results/${name}_threads.txt" 2>/dev/null || true

    {
        echo
        cat "$thr_txt"
        echo
    } >> "$DATADIR/out.txt" 2>/dev/null || true

    sync
    return 0
}

# ----------------------------------------------------------- lab benchmark
exec_lab_binary() { # $1 = workdir, $2 = stdin_data, $3 = reps, $4 = label
    local work="$1" stdin_data="$2" reps="${3:-1}" label="$4"
    LAB_TIME="-"
    LAB_VAL="-"
    [ "$reps" -lt 1 ] 2>/dev/null && reps=1

    local r=0
    while [ "$r" -lt "$reps" ]; do
        r=$((r + 1))
        rm -f "$work/.time" "$work/run.out" "$work/run.err"
        printf "%s" "$stdin_data" | /usr/bin/time -f "%e" -o "$work/.time" timeout "$TIMEOUT" "$work/bin" > "$work/run.out" 2> "$work/run.err"
        local rc=$?
        if [ "$rc" -eq 124 ]; then
            log "   [$label] timed out"
            LAB_TIME="-"
            LAB_VAL="-"
            return 124
        elif [ "$rc" -ne 0 ]; then
            log "   [$label] exited with code $rc"
            continue
        fi

        local cur_t cur_v
        cur_t=$(grep -i "Затраченное время:" "$work/run.out" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1)
        [ -z "$cur_t" ] && cur_t=$(cat "$work/.time" 2>/dev/null | tr -d ' \r\n')
        cur_v=$(grep -oE '=\s*[-+]?[0-9]*\.?[0-9]+([eE][-+]?[0-9]+)?' "$work/run.out" 2>/dev/null | tr -d '= ' | tail -1)
        [ -z "$cur_v" ] && cur_v="-"

        if [ -n "$cur_t" ]; then
            if [ "$LAB_TIME" = "-" ]; then
                LAB_TIME="$cur_t"
                LAB_VAL="$cur_v"
            else
                local is_faster
                is_faster=$(LC_ALL=C awk -v cur="$cur_t" -v best="$LAB_TIME" 'BEGIN { print (cur+0 > 0 && (best+0 <= 0 || cur+0 < best+0)) ? 1 : 0 }' 2>/dev/null || echo 0)
                if [ "$is_faster" -eq 1 ]; then
                    LAB_TIME="$cur_t"
                    LAB_VAL="$cur_v"
                fi
            fi
        fi
    done
    return 0
}

run_lab_benchmark() { # $1 = test name
    local name="$1"
    have_test "$name" || { log "no such test: $name"; return 1; }
    local srcdir="$TESTSDIR/$name"
    is_lab_test "$srcdir" || { log "test '$name' is not a lab benchmark (requires base.cpp, opt.cpp, inputs.txt)"; return 1; }

    local now
    now=$(date -u +%Y%m%d-%H%M%S 2>/dev/null || date +%s)
    local lab_resdir="$RESULTSDIR/$MACHINE/${name}-lab-${now}"
    mkdir -p "$lab_resdir"

    echo
    log "================================================================================"
    log ">>> Starting Lab Architecture Benchmark for: $name <<<"
    log "================================================================================"

    # 1. Hardware Architecture Profile
    log "Generating hardware architecture profile..."
    if command -v puretest-hw >/dev/null 2>&1; then
        puretest-hw "$lab_resdir" >/dev/null 2>&1 || true
    elif [ -x "/usr/local/bin/puretest-hw" ]; then
        /usr/local/bin/puretest-hw "$lab_resdir" >/dev/null 2>&1 || true
    elif [ -f "$REPO_ROOT/board/overlay/usr/local/bin/puretest-hw" ]; then
        /bin/bash "$REPO_ROOT/board/overlay/usr/local/bin/puretest-hw" "$lab_resdir" >/dev/null 2>&1 || true
    fi

    if [ -f "$lab_resdir/machine_specs.tsv" ]; then
        mkdir -p "$DATADIR/results"
        cp "$lab_resdir/machine_specs.tsv" "$DATADIR/results/machine_specs_${MACHINE}.tsv" 2>/dev/null || true
        cp "$lab_resdir/machine_specs.tsv" "$DATADIR/results/machine_specs.tsv" 2>/dev/null || true
        cp "$lab_resdir/machine_specs.txt" "$DATADIR/results/machine_specs.txt" 2>/dev/null || true
    fi

    set_performance_mode

    # 2. Compile base.cpp and opt.cpp under O0, O1, O2
    local lab_levels=("O0" "O1" "O2")
    local custom_flags=""
    if [ -f "$srcdir/build.flags" ]; then
        custom_flags=$(head -1 "$srcdir/build.flags" | sed -E 's/-O[0-9a-zA-Z]+//g; s/-flto//g; s/  */ /g; s/^ //; s/ $//')
    fi

    for lvl in "${lab_levels[@]}"; do
        local ao_flags
        ao_flags=$(get_ao_flags "$lvl")
        local final_flags="-I/usr/local/include -I$srcdir $custom_flags $ao_flags"

        log "Compiling $name [$lvl]: g++ $final_flags"

        # base
        local work_base="/tmp/lab_${name}_base_${lvl}"
        rm -rf "$work_base" && mkdir -p "$work_base"
        cp -r "$srcdir"/. "$work_base/" 2>/dev/null || true
        # shellcheck disable=SC2086
        ( cd "$work_base" && g++ $final_flags -o "$work_base/bin" "$srcdir/base.cpp" ) > "$work_base/build.log" 2>&1
        if [ ! -x "$work_base/bin" ]; then
            log "ERROR: Compilation failed for base.cpp at $lvl"
            cat "$work_base/build.log" 2>/dev/null | tail -n 20
            return 1
        fi

        # opt
        local work_opt="/tmp/lab_${name}_opt_${lvl}"
        rm -rf "$work_opt" && mkdir -p "$work_opt"
        cp -r "$srcdir"/. "$work_opt/" 2>/dev/null || true
        # shellcheck disable=SC2086
        ( cd "$work_opt" && g++ $final_flags -o "$work_opt/bin" "$srcdir/opt.cpp" ) > "$work_opt/build.log" 2>&1
        if [ ! -x "$work_opt/bin" ]; then
            log "ERROR: Compilation failed for opt.cpp at $lvl"
            cat "$work_opt/build.log" 2>/dev/null | tail -n 20
            return 1
        fi
    done
    log "Compilation successful for all optimization levels."

    # 3. Read inputs from inputs.txt
    local inputs=()
    while IFS= read -r line || [ -n "$line" ]; do
        line=$(echo "$line" | sed 's/\r$//; s/[[:space:]]*#.*$//; /^[[:space:]]*$/d')
        [ -n "$line" ] && inputs+=("$line")
    done < "$srcdir/inputs.txt"

    if [ ${#inputs[@]} -eq 0 ]; then
        log "ERROR: No test inputs found in $srcdir/inputs.txt"
        return 1
    fi

    local max_base_n="${LAB_BASE_MAX_N:-1000000}"
    [ -f "$srcdir/max_base_n" ] && max_base_n=$(tr -d ' \r\n' < "$srcdir/max_base_n")
    local base_timeout_hit=0

    local is_mt=0
    is_multithreaded_test "$srcdir" && is_mt=1

    local any_has_x=0
    for inp in "${inputs[@]}"; do
        local px pn
        read -r px pn <<< "$inp"
        if [ -n "$pn" ]; then
            any_has_x=1
            break
        fi
    done

    local acc_rows=()
    local timing_rows_tsv=()
    local timing_rows_txt=()

    echo
    log "Executing test grid (${#inputs[@]} input cases)..."

    for inp in "${inputs[@]}"; do
        local cur_x cur_n has_x=1
        read -r cur_x cur_n <<< "$inp"
        if [ -z "$cur_n" ]; then
            cur_n="$cur_x"
            cur_x="-"
            has_x=0
            log "-> Case n=$cur_n"
        else
            log "-> Case x=$cur_x, n=$cur_n"
        fi

        local stdin_data
        if [ "$has_x" -eq 1 ]; then
            stdin_data=$(printf "%s\n%s\n" "$cur_x" "$cur_n")
        else
            stdin_data=$(printf "%s\n" "$cur_n")
        fi

        local val_base_acc="-"
        local val_opt_acc="-"
        local t_base_levels=()
        local t_opt_levels=()
        local gain_levels=()

        for lvl in "${lab_levels[@]}"; do
            local work_base="/tmp/lab_${name}_base_${lvl}"
            local work_opt="/tmp/lab_${name}_opt_${lvl}"
            local lab_reps=1
            if [ "$is_mt" -eq 1 ] && [ "$lvl" = "O2" ]; then
                lab_reps="${RUNS:-3}"
            fi

            # --- Base execution ---
            local t_b="-"
            local val_b="-"
            if [ "$base_timeout_hit" -eq 0 ] && [ "$cur_n" -le "$max_base_n" ]; then
                exec_lab_binary "$work_base" "$stdin_data" "$lab_reps" "base $lvl"
                if [ $? -eq 124 ]; then
                    log "   [base $lvl] timed out on n=$cur_n; marking timeout and skipping future base runs"
                    base_timeout_hit=1
                else
                    t_b="$LAB_TIME"
                    val_b="$LAB_VAL"
                fi
            fi

            # --- Opt execution ---
            local t_o="-"
            local val_o="-"
            exec_lab_binary "$work_opt" "$stdin_data" "$lab_reps" "opt $lvl"
            t_o="$LAB_TIME"
            val_o="$LAB_VAL"

            # --- Speedup / Gain % calculation ---
            local cur_gain="-"
            if [ "$t_b" != "-" ] && [ "$t_o" != "-" ]; then
                cur_gain=$(LC_ALL=C awk -v b="$t_b" -v opt="$t_o" -v mt="$is_mt" 'BEGIN {
                    if (mt == 1) {
                        if (opt > 0 && b > 0) printf "%.2f", b / opt;
                        else print "-";
                    } else {
                        if (opt > 0) {
                            g = ((b - opt) / opt) * 100.0;
                            if (g >= 0) printf "+%.1f%%", g;
                            else printf "%.1f%%", g;
                        } else if (b == opt) {
                            print "0.0%";
                        } else {
                            print "-";
                        }
                    }
                }' 2>/dev/null || echo "-")
            fi

            t_base_levels+=("$t_b")
            t_opt_levels+=("$t_o")
            gain_levels+=("$cur_gain")

            # Capture accuracy values from O2 (or O1/O0 if O2 is missing)
            if [ "$lvl" = "O2" ] || [ "$val_opt_acc" = "-" ]; then
                val_opt_acc="$val_o"
                [ "$val_b" != "-" ] && val_base_acc="$val_b"
            fi
        done

        # Fallback for base accuracy value if O2 was skipped
        if [ "$val_base_acc" = "-" ] && [ "$val_b" != "-" ]; then
            val_base_acc="$val_b"
        fi

        # --- Reference Math Calculation ---
        local val_ref="-"
        if [ -f "$srcdir/ref.sh" ]; then
            val_ref=$(/bin/bash "$srcdir/ref.sh" "$cur_x" "$cur_n" 2>/dev/null || echo "-")
        elif [[ "$name" == *"pi"* ]]; then
            val_ref=$(LC_ALL=C awk 'BEGIN { printf "%.30f", 4.0 * atan2(1, 1) }' 2>/dev/null || echo "-")
        else
            val_ref=$(LC_ALL=C awk -v x="$cur_x" 'BEGIN { printf "%.30f", exp(x) }' 2>/dev/null || echo "-")
        fi

        # --- Absolute Error Calculation ---
        local err="-"
        if [ "$val_opt_acc" != "-" ] && [ "$val_ref" != "-" ]; then
            err=$(LC_ALL=C awk -v calc="$val_opt_acc" -v ref="$val_ref" 'BEGIN {
                diff = calc - ref;
                if (diff < 0) diff = -diff;
                printf "%.10e", diff;
            }' 2>/dev/null || echo "-")
        fi

        # Store for Table 1 (Accuracy) & Table 2 (Timing)
        local tb0="${t_base_levels[0]:--}" to0="${t_opt_levels[0]:--}" g0="${gain_levels[0]:--}"
        local tb1="${t_base_levels[1]:--}" to1="${t_opt_levels[1]:--}" g1="${gain_levels[1]:--}"
        local tb2="${t_base_levels[2]:--}" to2="${t_opt_levels[2]:--}" g2="${gain_levels[2]:--}"

        local txt_line
        if [ "$any_has_x" -eq 1 ]; then
            acc_rows+=("$cur_x	$cur_n	$val_base_acc	$val_opt_acc	$val_ref	$err")
            timing_rows_tsv+=("$cur_x	$cur_n	$tb0	$to0	$g0	$tb1	$to1	$g1	$tb2	$to2	$g2")
            txt_line=$(printf "%-8s | %-12s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s" \
                "$cur_x" "$cur_n" \
                "${tb0}s" "${to0}s" "$g0" \
                "${tb1}s" "${to1}s" "$g1" \
                "${tb2}s" "${to2}s" "$g2" | sed 's/-s/-/g')
        else
            acc_rows+=("$cur_n	$val_base_acc	$val_opt_acc	$val_ref	$err")
            timing_rows_tsv+=("$cur_n	$tb0	$to0	$g0	$tb1	$to1	$g1	$tb2	$to2	$g2")
            txt_line=$(printf "%-12s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s" \
                "$cur_n" \
                "${tb0}s" "${to0}s" "$g0" \
                "${tb1}s" "${to1}s" "$g1" \
                "${tb2}s" "${to2}s" "$g2" | sed 's/-s/-/g')
        fi
        timing_rows_txt+=("$txt_line")
    done

    local col_base_acc="без алг. опт." col_opt_acc="с алг. опт."
    local col_base_t="без алг. опт." col_opt_t="с алг. опт." col_gain_t="выигрыш, %"
    local col_base_txt="без опт." col_opt_txt="с опт." col_gain_txt="выигрыш %"
    local tbl2_title="ТАБЛИЦА 2. ВРЕМЯ РАБОТЫ И ВЫИГРЫШ ОТ АЛГОРИТМИЧЕСКОЙ ОПТИМИЗАЦИИ: $name"
    if [ "$is_mt" -eq 1 ]; then
        col_base_acc="без OpenMP (1 поток)"
        col_opt_acc="с OpenMP"
        col_base_t="без OpenMP"
        col_opt_t="с OpenMP"
        col_gain_t="ускорение, раз"
        col_base_txt="без OMP"
        col_opt_txt="с OMP"
        col_gain_txt="ускорение"
        tbl2_title="ТАБЛИЦА 2. ВРЕМЯ РАБОТЫ И УСКОРЕНИЕ ОТ РАСПАРАЛЛЕЛИВАНИЯ (OpenMP): $name"
    fi

    # 4. Generate Accuracy Table (TSV and TXT)
    local acc_tsv="$lab_resdir/accuracy_table.tsv"
    local acc_txt="$lab_resdir/accuracy_table.txt"

    {
        if [ "$any_has_x" -eq 1 ]; then
            printf "Значение x\tЗначение n\t%s\t%s\tЭталон (калькулятор)\tПогрешность\n" "$col_base_acc" "$col_opt_acc"
        else
            printf "Значение n\t%s\t%s\tЭталон (калькулятор)\tПогрешность\n" "$col_base_acc" "$col_opt_acc"
        fi
        for r in "${acc_rows[@]}"; do
            echo "$r"
        done
    } > "$acc_tsv"

    {
        echo "=================================================================================================================================================="
        echo "ТАБЛИЦА 1. ОЦЕНКА ТОЧНОСТИ ВЫЧИСЛЕНИЙ ДЛЯ ТЕСТА: $name"
        echo "Machine   : $MACHINE ($CPUS cores, $CPU)"
        echo "Timestamp : $(date -u +'%Y-%m-%d %H:%M:%SZ' 2>/dev/null || date)"
        echo "--------------------------------------------------------------------------------------------------------------------------------------------------"
        if [ "$any_has_x" -eq 1 ]; then
            printf "%-10s | %-12s | %-32s | %-32s | %-32s | %-14s\n" "Значение x" "Значение n" "$col_base_acc" "$col_opt_acc" "Эталон (калькулятор)" "Погрешность"
            echo "--------------------------------------------------------------------------------------------------------------------------------------------------"
            for r in "${acc_rows[@]}"; do
                IFS=$'\t' read -r ax an ab ao ar ae <<< "$r"
                printf "%-10s | %-12s | %-32s | %-32s | %-32s | %-14s\n" "$ax" "$an" "$ab" "$ao" "$ar" "$ae"
            done
        else
            printf "%-12s | %-32s | %-32s | %-32s | %-14s\n" "Значение n" "$col_base_acc" "$col_opt_acc" "Эталон (калькулятор)" "Погрешность"
            echo "--------------------------------------------------------------------------------------------------------------------------------------------------"
            for r in "${acc_rows[@]}"; do
                IFS=$'\t' read -r an ab ao ar ae <<< "$r"
                printf "%-12s | %-32s | %-32s | %-32s | %-14s\n" "$an" "$ab" "$ao" "$ar" "$ae"
            done
        fi
        echo "=================================================================================================================================================="
    } > "$acc_txt"

    # 5. Generate Timing & Gain Table (TSV and TXT)
    local time_tsv="$lab_resdir/timing_table.tsv"
    local time_txt="$lab_resdir/timing_table.txt"

    {
        if [ "$any_has_x" -eq 1 ]; then
            printf "Значение x\tЗначение n\tБез оптимизации (Od / O0)\t\t\tС оптимизацией по скорости (O1)\t\t\tС оптимизацией по скорости (O2)\n"
            printf "\t\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
                "$col_base_t" "$col_opt_t" "$col_gain_t" \
                "$col_base_t" "$col_opt_t" "$col_gain_t" \
                "$col_base_t" "$col_opt_t" "$col_gain_t"
        else
            printf "Значение n\tБез оптимизации (Od / O0)\t\t\tС оптимизацией по скорости (O1)\t\t\tС оптимизацией по скорости (O2)\n"
            printf "\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
                "$col_base_t" "$col_opt_t" "$col_gain_t" \
                "$col_base_t" "$col_opt_t" "$col_gain_t" \
                "$col_base_t" "$col_opt_t" "$col_gain_t"
        fi
        for r in "${timing_rows_tsv[@]}"; do
            echo "$r"
        done
    } > "$time_tsv"

    {
        echo "=================================================================================================================================================================="
        echo "$tbl2_title"
        echo "Machine   : $MACHINE ($CPUS cores, $CPU)"
        echo "Timestamp : $(date -u +'%Y-%m-%d %H:%M:%SZ' 2>/dev/null || date)"
        echo "------------------------------------------------------------------------------------------------------------------------------------------------------------------"
        if [ "$any_has_x" -eq 1 ]; then
            printf "%-8s | %-12s | %-37s | %-37s | %-37s\n" "x" "n" "Без оптимизации (Od / O0)" "С оптимизацией по скорости (O1)" "С оптимизацией по скорости (O2)"
            printf "%-8s | %-12s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s\n" \
                "" "" "$col_base_txt" "$col_opt_txt" "$col_gain_txt" \
                "$col_base_txt" "$col_opt_txt" "$col_gain_txt" \
                "$col_base_txt" "$col_opt_txt" "$col_gain_txt"
        else
            printf "%-12s | %-37s | %-37s | %-37s\n" "n" "Без оптимизации (Od / O0)" "С оптимизацией по скорости (O1)" "С оптимизацией по скорости (O2)"
            printf "%-12s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s | %-11s\n" \
                "" "$col_base_txt" "$col_opt_txt" "$col_gain_txt" \
                "$col_base_txt" "$col_opt_txt" "$col_gain_txt" \
                "$col_base_txt" "$col_opt_txt" "$col_gain_txt"
        fi
        echo "------------------------------------------------------------------------------------------------------------------------------------------------------------------"
        for line in "${timing_rows_txt[@]}"; do
            echo "$line"
        done
        echo "=================================================================================================================================================================="
    } > "$time_txt"

    # 6. Thread Scaling Benchmark (for OpenMP / multithreaded tests)
    local thr_tsv=""
    local thr_txt=""
    if is_multithreaded_test "$srcdir"; then
        run_thread_benchmark "$name" "$lab_resdir"
        thr_tsv="$lab_resdir/threads_table.tsv"
        thr_txt="$lab_resdir/threads_table.txt"
    fi

    # 7. Display to console and persist
    echo
    cat "$acc_txt"
    echo
    cat "$time_txt"
    if [ -n "$thr_txt" ] && [ -f "$thr_txt" ]; then
        echo
        cat "$thr_txt"
    fi
    echo

    mkdir -p "$DATADIR/results"
    cp "$acc_tsv" "$DATADIR/results/${name}_accuracy.tsv" 2>/dev/null || true
    cp "$acc_txt" "$DATADIR/results/${name}_accuracy.txt" 2>/dev/null || true
    cp "$time_tsv" "$DATADIR/results/${name}_timing.tsv" 2>/dev/null || true
    cp "$time_txt" "$DATADIR/results/${name}_timing.txt" 2>/dev/null || true
    if [ -n "$thr_tsv" ] && [ -f "$thr_tsv" ]; then
        cp "$thr_tsv" "$DATADIR/results/${name}_threads.tsv" 2>/dev/null || true
        cp "$thr_txt" "$DATADIR/results/${name}_threads.txt" 2>/dev/null || true
    fi

    {
        echo
        cat "$acc_txt"
        echo
        cat "$time_txt"
        if [ -n "$thr_txt" ] && [ -f "$thr_txt" ]; then
            echo
            cat "$thr_txt"
        fi
        echo
    } >> "$DATADIR/out.txt" 2>/dev/null || true

    sync
    log "[✓] Lab benchmark complete!"
    log "Word tables generated on DATADISK:"
    log "  1. Accuracy Table : $DATADIR/results/${name}_accuracy.tsv"
    log "  2. Timing Table   : $DATADIR/results/${name}_timing.tsv"
    if [ -n "$thr_tsv" ] && [ -f "$thr_tsv" ]; then
        log "  3. Thread Scaling : $DATADIR/results/${name}_threads.tsv"
    fi
    log "  4. Hardware Specs : $DATADIR/results/machine_specs_${MACHINE}.tsv"
    log "  Tip: Open .tsv files and copy/paste directly into Microsoft Word for instant native tables."
    return 0
}

run_test() { # $1 = test name, $2 = optional ao_level
    have_test "$1" || { log "no such test: $1"; return 1; }
    local name="$1"
    local req_ao="${2:-$AO_LEVEL}"

    if is_lab_test "$TESTSDIR/$name"; then
        run_lab_benchmark "$name"
        return $?
    fi

    if [ "$req_ao" = "all" ] || [ "$req_ao" = "ALL" ]; then
        run_test_all_ao "$name"
        return $?
    fi

    local srcdir="$TESTSDIR/$name"
    local work="/tmp/w-$name"
    local now resdir
    now=$(date -u +%Y%m%d-%H%M%S 2>/dev/null || date +%s)
    resdir="$RESULTSDIR/$MACHINE/$name-$req_ao-$now"
    mkdir -p "$resdir"

    CURRENT_TEST_FLAGS=""
    log "=== running test '$name' [AO: $req_ao] ==="
    compile_test "$srcdir" "$work" "$req_ao" || return 1
    set_performance_mode

    RUNARGS=""
    [ -f "$srcdir/run.args" ] && RUNARGS=$(cat "$srcdir/run.args")
    export STDIN_FILE=""
    [ -f "$srcdir/run.stdin" ] && STDIN_FILE="$srcdir/run.stdin"
    export AO_LEVEL="$req_ao"

    : > "$resdir/times.txt"
    : > "$resdir/run.out"
    : > "$resdir/run.err"
    local i rc
    i=0
    while [ "$i" -lt "$RUNS" ]; do
        i=$((i+1))
        log "run $i/$RUNS [AO: $req_ao]"
        TIMING=""
        if run_once "$work" "$i"; then
            rc=0
        else
            rc=$?
        fi
        [ -n "$TIMING" ] && printf 'run_%s\t%s\texit=%s\n' "$i" "$TIMING" "$rc" \
            >> "$resdir/times.txt"
        [ "$rc" -ne 0 ] && log "WARNING: run $i exited $rc (124 = timeout)"

        # Save individual run outputs into resultdir
        cp "$work/run.out" "$resdir/run_${i}.out" 2>/dev/null || true
        cp "$work/run.err" "$resdir/run_${i}.err" 2>/dev/null || true

        # Append each run into combined run.out with header
        {
            if [ "$RUNS" -gt 1 ]; then
                echo "================================================================================"
                echo "RUN $i/$RUNS [AO: $req_ao]  (Real: ${TIMING%% *}s | Exit: $rc)"
                echo "--------------------------------------------------------------------------------"
            fi
            cat "$work/run.out"
            echo
        } >> "$resdir/run.out"

        if [ -s "$work/run.err" ]; then
            {
                if [ "$RUNS" -gt 1 ]; then
                    echo "--- RUN $i/$RUNS ERRORS ---"
                fi
                cat "$work/run.err"
                echo
            } >> "$resdir/run.err"
        fi
    done

    cp "$work/build.log" "$resdir/build.log" 2>/dev/null || true

    # Save full results of all runs to out.txt in result dir and test folder
    cp "$resdir/run.out" "$resdir/out.txt" 2>/dev/null || true
    cp "$resdir/run.out" "$srcdir/out.txt" 2>/dev/null || true
    [ -n "$req_ao" ] && cp "$resdir/run.out" "$srcdir/out_${req_ao}.txt" 2>/dev/null || true

    # Append results of all runs into DATADISK root out.txt
    if [ -s "$resdir/run.out" ]; then
        {
            echo "================================================================================"
            echo "TEST      : $name [AO: $req_ao]"
            echo "FLAGS     : ${CURRENT_TEST_FLAGS:-unknown}"
            echo "MACHINE   : $MACHINE ($CPUS cores, $CPU)"
            echo "TIMESTAMP : $(date -u +'%Y-%m-%d %H:%M:%SZ' 2>/dev/null || date)"
            echo "RUNS      : $RUNS"
            echo "--------------------------------------------------------------------------------"
            cat "$resdir/run.out"
            echo
        } >> "$DATADIR/out.txt" 2>/dev/null || true
    fi

    write_report "$name" "$resdir" "$req_ao" "${CURRENT_TEST_FLAGS:-$FLAGS}"
    if is_multithreaded_test "$srcdir"; then
        echo
        log "Обнаружен многопоточный тест. Запуск исследования масштабируемости..."
        run_thread_benchmark "$name" "$resdir"
    fi
    sync
    log "=== done; report: ${resdir}/report.txt ==="
    log "=== results saved to: ${srcdir}/out.txt and ${DATADIR}/out.txt ==="
    return 0
}

run_all_tests() {
    local req_ao="${1:-$AO_LEVEL}"
    log "=== running ALL available tests [AO: $req_ao] ==="
    local t
    for t in $(list_tests); do
        echo
        log ">>> Starting test suite: $t <<<"
        run_test "$t" "$req_ao"
    done
    sync
    echo
    log "=== ALL tests completed [AO: $req_ao] ==="
}

# ------------------------------------------------------------------ test list
# Reads a list of test names from a file (e.g. AUTORUN, run_list.txt).
# Ignores '#' comments, blank lines, strips Windows CRLF, and handles space/comma separated names.
# Supports syntax: testname or testname:AO_LEVEL (e.g. bench_cpu:O0, bench_cpu:O3, bench_cpu:all)
get_test_list() { # $1 = file path
    local file="$1"
    [ -f "$file" ] || return 0
    sed 's/\r$//; s/[[:space:]]*#.*$//; /^[[:space:]]*$/d' "$file" | while IFS= read -r line; do
        for item in ${line//,/ }; do
            [ -n "$item" ] && echo "$item"
        done
    done
}

run_test_list() { # $1 = file path
    local file="$1"
    local items
    items=$(get_test_list "$file")
    if [ -z "$items" ]; then
        log "Notice: no valid test names found in $file"
        return 1
    fi
    log "=== Running test list from $(basename "$file") ==="
    for item in $items; do
        local t_name t_ao
        if [[ "$item" == *":"* ]]; then
            t_name="${item%%:*}"
            t_ao="${item#*:}"
        else
            t_name="$item"
            t_ao="$AO_LEVEL"
        fi

        if [ "$t_name" = "ALL" ] || [ "$t_name" = "all" ]; then
            run_all_tests "$t_ao"
        elif have_test "$t_name"; then
            echo
            log ">>> Starting test: $t_name [AO: $t_ao] <<<"
            run_test "$t_name" "$t_ao"
        else
            log "WARNING: test '$t_name' listed in $file not found in $TESTSDIR"
        fi
    done
    sync
    echo
    log "=== Test list completed ==="
    return 0
}

# -------------------------------------------------------------------- menu
menu() {
    # Suppress runtime kernel messages from printing over the console UI
    dmesg -n 1 2>/dev/null || true
    setup_cyrillic_console

    while true; do
        echo
        echo "========================================================================"
        echo "                       PURETEST BENCHMARK HARNESS                       "
        echo "========================================================================"
        echo "  ПК / Система       : $MACHINE"
        echo "  Процессор (CPU1)   : $PHYSICAL_CORES ядер, $LOGICAL_THREADS потоков ($CPU)"
        if [ -n "$SECOND_CPU" ]; then
            local sec_grid
            sec_grid=$(calculate_thread_grid "$PHYSICAL_CORES" "$LOGICAL_THREADS" "$SECOND_CPU")
            echo "  Второй CPU (CPU2)  : $SECOND_CPU  [сетка: $sec_grid]"
        else
            echo "  Второй CPU (CPU2)  : не задан  [сетка для CPU1: $(calculate_thread_grid "$PHYSICAL_CORES" "$LOGICAL_THREADS")]"
        fi
        echo "  Текущая опт. (AO)  : $AO_LEVEL"
        echo "------------------------------------------------------------------------"
        echo "ДОСТУПНЫЕ ТЕСТЫ:"
        local found
        found=$(list_tests)
        if [ -n "$found" ]; then
            for t in $found; do
                local tag=""
                if is_lab_test "$TESTSDIR/$t"; then
                    tag="[лабораторный base vs opt]"
                fi
                if is_multithreaded_test "$TESTSDIR/$t"; then
                    tag="$tag [многопоточный]"
                fi
                printf "  %-18s %s\n" "* $t" "$tag"
            done
        else
            echo "  (тесты не найдены в $TESTSDIR)"
        fi
        echo
        echo "БЕНЧМАРКИ И ЛАБОРАТОРНЫЕ:"
        echo "  [lab] Лабораторная работа   — сравнение base vs opt для Word (Таблицы 1, 2, 3)"
        echo "  [th]  Тест масштабируемости — прогон по сетке потоков (Таблица 3)"
        echo "  [ao]  Матрица оптимизаций   — исследование ускорения по уровням O0..Ofast"
        echo "  [a]   Запустить ВСЕ тесты   — полный последовательный запуск (уровень: $AO_LEVEL)"
        echo "  [l]   Пакетный запуск       — выполнить список из run_list.txt / AUTORUN"
        echo
        echo "ПАРАМЕТРЫ И ОБОРУДОВАНИЕ:"
        echo "  [t]   Второй процессор      — задать CPU2 для расчёта сравнительной сетки"
        echo "  [o]   Степень оптимизации   — сменить уровень компилятора [Текущий: $AO_LEVEL]"
        echo "  [hw]  Паспорт архитектуры   — генерация machine_specs.tsv для отчёта"
        echo
        echo "СИСТЕМА И ТЕРМИНАЛ:"
        echo "  [s]   Консоль bash (root)   — интерактивная командная строка"
        echo "  [c]   Очистить экран        — обновить отображение меню"
        echo "  [r]   Перезагрузка ПК"
        echo "  [p]   Выключение питания"
        echo "  [q]   Выход в оболочку"
        echo "------------------------------------------------------------------------"
        echo "Быстрый ввод: <тест> [AO]  (напр. 'lab lab3_pi_omp', 'th lab3_pi_omp', 'hw')"
        echo "========================================================================"
        printf "puretest [%s]> " "$AO_LEVEL"
        if ! read -r choice; then
            log "Notice: console input returned EOF; waiting 3s before retry..."
            sleep 3
            continue
        fi
        case "$choice" in
            a|A|а|А)
                run_all_tests "$AO_LEVEL"
                echo
                printf "Нажмите Enter для возврата в меню... "
                read -r _ 2>/dev/null || true
                ;;
            ao|AO|ао|АО)
                echo
                echo "Доступные тесты: $(list_tests | tr '\n' ' ')"
                printf "Введите имя теста для полного AO-анализа (или 'all'): "
                read -r ao_target
                if [ -n "$ao_target" ]; then
                    if [ "$ao_target" = "all" ] || [ "$ao_target" = "ALL" ]; then
                        for t in $(list_tests); do
                            run_test_all_ao "$t"
                        done
                    else
                        run_test_all_ao "$ao_target"
                    fi
                fi
                echo
                printf "Нажмите Enter для возврата в меню... "
                read -r _ 2>/dev/null || true
                ;;
            lab|LAB|лаб|ЛАБ)
                echo
                local lab_tests=()
                for t in $(list_tests); do
                    if is_lab_test "$TESTSDIR/$t"; then
                        lab_tests+=("$t")
                    fi
                done
                local def_lab="lab1_exp"
                if [ ${#lab_tests[@]} -gt 0 ]; then
                    def_lab="${lab_tests[0]}"
                    echo "Доступные лабораторные работы: ${lab_tests[*]}"
                else
                    echo "Доступные тесты: $(list_tests | tr '\n' ' ')"
                fi
                printf "Введите имя лабораторной работы [по умолчанию: %s]: " "$def_lab"
                read -r lab_target
                [ -z "$lab_target" ] && lab_target="$def_lab"
                if [ -n "$lab_target" ]; then
                    run_lab_benchmark "$lab_target"
                fi
                echo
                printf "Нажмите Enter для возврата в меню... "
                read -r _ 2>/dev/null || true
                ;;
            th|TH|тх|ТХ|threads|потоки)
                echo
                local mt_tests=()
                for t in $(list_tests); do
                    if is_multithreaded_test "$TESTSDIR/$t"; then
                        mt_tests+=("$t")
                    fi
                done
                local def_mt="lab3_pi_omp"
                if [ ${#mt_tests[@]} -gt 0 ]; then
                    def_mt="${mt_tests[0]}"
                    echo "Доступные многопоточные тесты: ${mt_tests[*]}"
                else
                    echo "Доступные тесты: $(list_tests | tr '\n' ' ')"
                fi
                printf "Введите имя теста для анализа масштабируемости [по умолчанию: %s]: " "$def_mt"
                read -r mt_target
                [ -z "$mt_target" ] && mt_target="$def_mt"
                if [ -n "$mt_target" ]; then
                    run_thread_benchmark "$mt_target"
                fi
                echo
                printf "Нажмите Enter для возврата в меню... "
                read -r _ 2>/dev/null || true
                ;;
            t|T|т|Т)
                echo
                echo "=========================================================="
                echo "         НАСТРОЙКА ВТОРОГО ПРОЦЕССОРА (CPU2)              "
                echo "=========================================================="
                echo "Текущий процессор (CPU1) : $PHYSICAL_CORES ядер, $LOGICAL_THREADS потоков ($CPU)"
                echo "Текущий второй процессор : ${SECOND_CPU:-не задан}"
                echo
                echo "Введите количество ядер и потоков второго процессора"
                echo "в формате 'ядра:потоки' (например: 6:12 или 8:16),"
                echo "или введите '-' (или 'none') для очистки:"
                printf "Второй процессор [текущий: %s]> " "${SECOND_CPU:-none}"
                read -r sec_input
                if [ "$sec_input" = "-" ] || [ "$sec_input" = "none" ] || [ "$sec_input" = "нет" ]; then
                    SECOND_CPU=""
                    rm -f "$DATADIR/second_cpu.txt" 2>/dev/null || true
                    log "Второй процессор сброшен (тестирование только на текущем CPU1)."
                elif [ -n "$sec_input" ]; then
                    local parsed_specs
                    parsed_specs=$(parse_cpu_specs "$sec_input")
                    if [ -n "$parsed_specs" ]; then
                        read -r c2_val t2_val <<< "$parsed_specs"
                        SECOND_CPU="${c2_val}:${t2_val}"
                        echo "$SECOND_CPU" > "$DATADIR/second_cpu.txt" 2>/dev/null || true
                        log "Установлен CPU2: $c2_val ядер, $t2_val потоков (сохранено на DATADISK)"
                        local sample_grid
                        sample_grid=$(calculate_thread_grid "$PHYSICAL_CORES" "$LOGICAL_THREADS" "$SECOND_CPU")
                        log "Рассчитанная сетка потоков: $sample_grid"
                    else
                        log "Некорректный формат. Пример: 6:12"
                    fi
                fi
                echo
                printf "Нажмите Enter для возврата в меню... "
                read -r _ 2>/dev/null || true
                ;;
            hw|HW|рв|РВ)
                echo
                log "Сбор полного паспорта аппаратной архитектуры ПК..."
                mkdir -p "$DATADIR/results"
                if command -v puretest-hw >/dev/null 2>&1; then
                    puretest-hw "$DATADIR/results"
                elif [ -x "/usr/local/bin/puretest-hw" ]; then
                    /usr/local/bin/puretest-hw "$DATADIR/results"
                elif [ -f "$REPO_ROOT/board/overlay/usr/local/bin/puretest-hw" ]; then
                    /bin/bash "$REPO_ROOT/board/overlay/usr/local/bin/puretest-hw" "$DATADIR/results"
                fi
                if [ -f "$DATADIR/results/machine_specs.txt" ]; then
                    echo
                    cat "$DATADIR/results/machine_specs.txt"
                    echo
                    log "Паспорт ПК сохранен в: $DATADIR/results/machine_specs.tsv (готов для Word)"
                fi
                echo
                printf "Нажмите Enter для возврата в меню... "
                read -r _ 2>/dev/null || true
                ;;
            o|O|о|О)
                echo
                echo "=========================================================="
                echo "             ВЫБОР СТЕПЕНИ ОПТИМИЗАЦИИ (AO)              "
                echo "=========================================================="
                echo "  [0] O0    : -O0 -fno-builtin  (Без оптимизаций, чистый Debug)"
                echo "  [1] O1    : -O1               (Базовые оптимизации)"
                echo "  [2] O2    : -O2 -march=native (Стандартная - по умолчанию)"
                echo "  [3] O3    : -O3 -march=native (Агрессивная векторизация и разворачивание)"
                echo "  [4] Ofast : -Ofast -march=native -flto (Экстремальная скорость)"
                echo "  [5] Os    : -Os               (Оптимизация по размеру)"
                echo "  [a] ALL   : Прогнать тесты по ВСЕМ степеням AO (O0..Ofast)"
                echo "  [c] Свой  : Ввести флаги компилятора вручную"
                echo "----------------------------------------------------------"
                printf "Выберите уровень [0-5, a, c]: "
                read -r sel_opt
                case "$sel_opt" in
                    0) AO_LEVEL="O0";;
                    1) AO_LEVEL="O1";;
                    2) AO_LEVEL="O2";;
                    3) AO_LEVEL="O3";;
                    4|f|fast|Ofast) AO_LEVEL="Ofast";;
                    5|s|Os) AO_LEVEL="Os";;
                    a|A|all|а|А) AO_LEVEL="all";;
                    c|C|с|С)
                        printf "Введите флаги компилятора: "
                        read -r custom_f
                        if [ -n "$custom_f" ]; then
                            AO_LEVEL="$custom_f"
                        fi
                        ;;
                    *) echo "Неверный выбор, сохранено AO_LEVEL=$AO_LEVEL";;
                esac
                log "Степень AO установлена в: $AO_LEVEL"
                ;;
            l|L|д|Д)
                local list_file=""
                for f in "$DATADIR/run_list.txt" "$DATADIR/AUTORUN" "$DATADIR/tests.txt"; do
                    if [ -f "$f" ]; then list_file="$f"; break; fi
                done
                if [ -n "$list_file" ]; then
                    run_test_list "$list_file"
                else
                    echo "Уведомление: run_list.txt или AUTORUN не найден на DATADISK."
                    echo "Создайте DATADISK/run_list.txt со списком тестов для этой опции."
                fi
                echo
                printf "Нажмите Enter для возврата в меню... "
                read -r _ 2>/dev/null || true
                ;;
            s|S|q|Q|ы|Ы|й|Й)
                echo "======================================================================"
                echo "                 PURETEST — ИНТЕРАКТИВНАЯ ROOT-КОНСОЛЬ                "
                echo "======================================================================"
                echo " * Раздел DATADISK смонтирован в: $DATADIR"
                echo " * Памятка оператора: введите 'cheatsheet' (или 'help')"
                echo "   или прочитайте: less /opt/puretest/CHEATSHEET.md"
                echo " * Переключение раскладки клавиатуры: Alt+Shift"
                echo " * Инструменты диагностики: puretest-status, puretest-log, puretest-mount"
                echo " * Для возврата в главное меню: введите 'exit' или 'menu'"
                echo "======================================================================"
                /bin/bash -i >&3 2>&4 <&5 || true
                ;;
            c|C|с|С)
                clear 2>/dev/null || true
                continue
                ;;
            r|R|р|Р|к|К)
                echo "Перезагрузка системы..."
                sync
                reboot -f 2>/dev/null || systemctl reboot -ff 2>/dev/null || { echo 1 > /proc/sys/kernel/sysrq 2>/dev/null || true; echo b > /proc/sysrq-trigger 2>/dev/null || true; }
                return 0
                ;;
            p|P|п|П)
                echo "Выключение питания..."
                sync
                poweroff -f 2>/dev/null || systemctl poweroff -ff 2>/dev/null || { echo 1 > /proc/sys/kernel/sysrq 2>/dev/null || true; echo o > /proc/sysrq-trigger 2>/dev/null || true; }
                return 0
                ;;
            "")
                continue
                ;;
            *)
                local cmd_test cmd_ao
                read -r cmd_test cmd_ao <<< "$choice"

                if [ "$cmd_test" = "lab" ] || [ "$cmd_test" = "лаб" ]; then
                    local lab_target="${cmd_ao:-lab1_exp}"
                    run_lab_benchmark "$lab_target"
                elif [ "$cmd_test" = "th" ] || [ "$cmd_test" = "тх" ] || [ "$cmd_test" = "threads" ] || [ "$cmd_test" = "потоки" ]; then
                    local th_target="${cmd_ao:-lab3_pi_omp}"
                    run_thread_benchmark "$th_target"
                elif [ "$cmd_test" = "hw" ] || [ "$cmd_test" = "рв" ]; then
                    mkdir -p "$DATADIR/results"
                    puretest-hw "$DATADIR/results" 2>/dev/null || /usr/local/bin/puretest-hw "$DATADIR/results" 2>/dev/null || true
                    cat "$DATADIR/results/machine_specs.txt" 2>/dev/null || true
                elif [ "$cmd_test" = "ao" ] || [ "$cmd_test" = "ао" ] && [ -n "$cmd_ao" ]; then
                    if [ "$cmd_ao" = "all" ] || [ "$cmd_ao" = "все" ]; then
                        for t in $(list_tests); do run_test_all_ao "$t"; done
                    else
                        run_test_all_ao "$cmd_ao"
                    fi
                elif have_test "$cmd_test"; then
                    local target_ao="${cmd_ao:-$AO_LEVEL}"
                    run_test "$cmd_test" "$target_ao"
                else
                    echo "Неизвестная команда или тест: $choice"
                    echo "Введите имя теста, 'lab <имя>', 'ao <имя>', 'hw', или выберите действие [a/ao/lab/hw/o/l/s/c/q/r/p]."
                fi
                echo
                printf "Нажмите Enter для возврата в меню... "
                read -r _ 2>/dev/null || true
                ;;
        esac
    done
}

# --------------------------------------------------------------------- main
mount_exec

# Diagnostic: show mount status and what's on DATADISK
log "DATADIR=$DATADIR mountpoint=$(mountpoint -q "$DATADIR" 2>/dev/null && echo YES || echo NO)"
log "TESTSDIR contents: $(ls "$TESTSDIR" 2>/dev/null | tr '\n' ' ' || echo '(empty or missing)')"

# 1. Allow full override of runner.sh directly from DATADISK (no image rebuild required)
if [ -f "$DATADIR/runner.sh" ] && [ "${PURETEST_RUNNER_OVERRIDDEN:-0}" -ne 1 ]; then
    log "Override runner detected at $DATADIR/runner.sh -> transferring control to DATADISK runner..."
    export PURETEST_RUNNER_OVERRIDDEN=1
    exec /bin/bash "$DATADIR/runner.sh" "$@"
fi

# 2. Load runtime configuration from DATADISK if present
for cfg in "$DATADIR/config.env" "$DATADIR/puretest.conf"; do
    if [ -f "$cfg" ]; then
        log "Loading configuration from $cfg"
        # shellcheck disable=SC1090
        . "$cfg"
        break
    fi
done

if [ -z "$SECOND_CPU" ] && [ -f "$DATADIR/second_cpu.txt" ]; then
    SECOND_CPU=$(cat "$DATADIR/second_cpu.txt" 2>/dev/null | tr -d '\r\n')
fi

# Re-apply CPU governor if customized in config.env
if [ -n "${GOVERNOR:-}" ] && [ "$GOVERNOR" != "performance" ]; then
    set_performance_mode "$GOVERNOR"
fi

# 3. Optional pre-run script on DATADISK
if [ -f "$DATADIR/scripts/pre_run.sh" ]; then
    log "Executing pre-run hook: $DATADIR/scripts/pre_run.sh"
    /bin/bash "$DATADIR/scripts/pre_run.sh" || log "WARNING: pre_run.sh returned non-zero"
fi

# 4. Check for AUTORUN or test list file on DATADISK
autorun_file=""
for f in "$DATADIR/AUTORUN" "$DATADIR/run_list.txt" "$DATADIR/tests.txt"; do
    if [ -f "$f" ]; then
        autorun_file="$f"
        break
    fi
done

if [ -n "$autorun_file" ]; then
    log "Found autorun file: $autorun_file"
    run_test_list "$autorun_file"

    # Optional post-run script on DATADISK
    if [ -f "$DATADIR/scripts/post_run.sh" ]; then
        log "Executing post-run hook: $DATADIR/scripts/post_run.sh"
        /bin/bash "$DATADIR/scripts/post_run.sh" || log "WARNING: post_run.sh returned non-zero"
    fi
    sync

    case "${AFTER_AUTORUN:-poweroff}" in
        reboot)
            if [ "$autorun_file" = "$DATADIR/AUTORUN" ]; then
                mv "$DATADIR/AUTORUN" "$DATADIR/AUTORUN.done" 2>/dev/null || true
                log "Notice: Renamed AUTORUN to AUTORUN.done to prevent infinite reboot loop"
            fi
            log "AFTER_AUTORUN=reboot: rebooting machine..."
            sync
            reboot -f 2>/dev/null || systemctl reboot -ff 2>/dev/null || { echo 1 > /proc/sys/kernel/sysrq 2>/dev/null || true; echo b > /proc/sysrq-trigger 2>/dev/null || true; }
            ;;
        menu)
            log "AFTER_AUTORUN=menu: returning to interactive menu..."
            menu
            ;;
        shell)
            log "AFTER_AUTORUN=shell: dropping to root shell..."
            /bin/bash -i >&3 2>&4 <&5 || true
            ;;
        poweroff|*)
            log "AFTER_AUTORUN=poweroff: shutting down machine..."
            sync
            poweroff -f 2>/dev/null || systemctl poweroff -ff 2>/dev/null || { echo 1 > /proc/sys/kernel/sysrq 2>/dev/null || true; echo o > /proc/sysrq-trigger 2>/dev/null || true; }
            ;;
    esac
else
    menu
fi