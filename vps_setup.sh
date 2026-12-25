collect_running_kernel_protection() {
    local cur_k="${1:-$(uname -r)}"
    LC_ALL=C dpkg-query -W -f='${Status}\t${Package}\t${Pre-Depends}, ${Depends}\n' 2>/dev/null | awk -F'\t' -v cur_k="$cur_k" '
        BEGIN {
            core_cand["linux-image-" cur_k] = 1
            core_cand["linux-image-unsigned-" cur_k] = 1
            core_cand["linux-image-" cur_k "-unsigned"] = 1
            core_cand["linux-modules-" cur_k] = 1
            core_cand["linux-modules-extra-" cur_k] = 1
            core_cand["linux-headers-" cur_k] = 1
            core_cand["linux-tools-" cur_k] = 1
            core_cand["linux-cloud-tools-" cur_k] = 1
            core_cand["linux-buildinfo-" cur_k] = 1
        }
        $1 == "install ok installed" {
            pkg = $2
            sub(/:.*/, "", pkg)
            installed[pkg] = 1
            raw = $3
            gsub(/\([^)]*\)/, "", raw)
            n = split(raw, parts, /[,|]/)
            for (i = 1; i <= n; i++) {
                d = parts[i]
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", d)
                sub(/:.*/, "", d)
                if (d != "") {
                    deps[pkg, ++dep_cnt[pkg]] = d
                }
            }
            if (pkg in core_cand) {
                core[pkg] = 1
            }
        }
        END {
            # 1. META 向上闭包：仅从 CORE / META 向上追踪 linux-* 元包
            changed = 1
            while (changed) {
                changed = 0
                for (p in installed) {
                    if ((p in core) || (p in meta)) continue
                    if (p !~ /^linux-(image|headers|virtual|generic|kvm|cloud|aws|gcp|azure|tools)/) continue
                    cnt = dep_cnt[p] + 0
                    for (i = 1; i <= cnt; i++) {
                        d = deps[p, i]
                        if ((d in core) || (d in meta)) {
                            meta[p] = 1
                            changed = 1
                            break
                        }
                    }
                }
            }

            # 2. DEP 向下闭包：从 CORE 出发递归追踪运行内核直接/间接依赖的已安装包
            q_head = 1
            q_tail = 0
            for (p in core) {
                queue[++q_tail] = p
            }
            while (q_head <= q_tail) {
                cur = queue[q_head++]
                cnt = dep_cnt[cur] + 0
                for (i = 1; i <= cnt; i++) {
                    d = deps[cur, i]
                    if (!(d in installed)) continue
                    if ((d in core) || (d in meta) || (d in dep)) continue
                    dep[d] = 1
                    queue[++q_tail] = d
                }
            }

            for (p in core) print "CORE\t" p
            for (p in meta) print "META\t" p
            for (p in dep)  print "DEP\t" p
        }
    '
}

uninstall_specific_kernel() {
    local CURRENT_KERNEL
    CURRENT_KERNEL=$(uname -r)

    while true; do
        clear
        ui_header "卸载指定内核包 (Pure + 依赖安全保护)"
        echo -e " ${BLUE}当前运行内核:${RESET} ${GREEN}${CURRENT_KERNEL}${RESET}"
        ui_line "-"

        local -A prot_core=() prot_meta=() prot_dep=()
        local p_type p_name
        while IFS=$'\t' read -r p_type p_name; do
            [[ -z "$p_name" ]] && continue
            case "$p_type" in
                CORE) prot_core["$p_name"]=1 ;;
                META) prot_meta["$p_name"]=1 ;;
                DEP)  prot_dep["$p_name"]=1 ;;
            esac
        done < <(collect_running_kernel_protection "$CURRENT_KERNEL")

        local -a k_pkgs=() k_vers=()
        local st pkg ver
        while IFS=$'\t' read -r st pkg ver; do
            [[ "$st" == "install ok installed" ]] || continue
            pkg="${pkg%%:*}"
            if [[ "$pkg" =~ ^linux-(image|headers|virtual|generic|kvm) ]]; then
                k_pkgs+=("$pkg")
                k_vers+=("$ver")
            fi
        done < <(LC_ALL=C dpkg-query -W -f='${Status}\t${Package}\t${Version}\n' 2>/dev/null | sort -t$'\t' -k2,2V)

        if [[ ${#k_pkgs[@]} -eq 0 ]]; then
            echo -e "${YELLOW}未检测到任何已安装的内核软件包。${RESET}"
            pause_return
            return 0
        fi

        local idx=0 removable_count=0 status_tag
        for (( idx=0; idx<${#k_pkgs[@]}; idx++ )); do
            pkg="${k_pkgs[$idx]}"
            ver="${k_vers[$idx]}"
            if [[ -n "${prot_core[$pkg]:-}" ]]; then
                status_tag="${GREEN}[当前运行-禁止卸载]${RESET}"
            elif [[ -n "${prot_meta[$pkg]:-}" ]]; then
                status_tag="${GREEN}[运行元包-禁止卸载]${RESET}"
            elif [[ -n "${prot_dep[$pkg]:-}" ]]; then
                status_tag="${CYAN}[运行依赖-禁止卸载]${RESET}"
            else
                status_tag="${YELLOW}[可卸载]${RESET}"
                removable_count=$((removable_count + 1))
            fi
            printf "  ${WHITE}%-4s${RESET} %-38s %-14s %b\n" "[$((idx+1))]" "$pkg" "$ver" "$status_tag"
        done

        ui_line "-"
        if [[ "$removable_count" -eq 0 ]]; then
            echo -e "${GREEN}当前系统中所有已安装内核包均为运行内核或其受保护组件，无可安全卸载项。${RESET}"
            pause_return
            return 0
        fi

        local sel_idx=""
        read -r -p "请输入要卸载的内核包序号 [1-${#k_pkgs[@]}] (输入 0 返回): " sel_idx
        sel_idx=$(echo "$sel_idx" | tr -d '[:space:]')
        if [[ "$sel_idx" == "0" || -z "$sel_idx" ]]; then
            return 0
        elif [[ ! "$sel_idx" =~ ^[1-9][0-9]*$ ]] || (( sel_idx > ${#k_pkgs[@]} )); then
            echo -e "${RED}序号输入无效！${RESET}"
            sleep 1
            continue
        fi

        local selected_pkg="${k_pkgs[$((sel_idx-1))]}"
        if [[ -n "${prot_core[$selected_pkg]:-}" || -n "${prot_meta[$selected_pkg]:-}" || -n "${prot_dep[$selected_pkg]:-}" ]]; then
            echo -e "${RED}高危拦截：${selected_pkg} 属于当前正在运行内核 (${CURRENT_KERNEL}) 的核心、元包或依赖组件，禁止卸载！${RESET}"
            pause_return
            continue
        fi

        # 精确展开目标卸载集（不手动塞入共享的 -common 或 linux-kbuild-*）
        local -a purge_targets=()
        local -A purge_targets_map=()
        local target_kver=""

        add_purge_target() {
            local candidate="$1"
            [[ -z "$candidate" ]] && return 0
            [[ -n "${prot_core[$candidate]:-}" || -n "${prot_meta[$candidate]:-}" || -n "${prot_dep[$candidate]:-}" ]] && return 0
            [[ -n "${purge_targets_map[$candidate]:-}" ]] && return 0
            if dpkg-query -W -f='${Status}' "$candidate" 2>/dev/null | grep -q "install ok installed"; then
                purge_targets+=("$candidate")
                purge_targets_map["$candidate"]=1
            fi
        }

        collect_kver_companion_pkgs() {
            local kv="$1"
            [[ -z "$kv" || "$kv" == "$CURRENT_KERNEL" ]] && return 0
            local comp
            for comp in \
                "linux-image-${kv}" \
                "linux-image-unsigned-${kv}" \
                "linux-image-${kv}-unsigned" \
                "linux-modules-${kv}" \
                "linux-modules-extra-${kv}" \
                "linux-headers-${kv}" \
                "linux-tools-${kv}" \
                "linux-cloud-tools-${kv}" \
                "linux-buildinfo-${kv}"; do
                add_purge_target "$comp"
            done
        }

        add_purge_target "$selected_pkg"

        if [[ "$selected_pkg" =~ ^linux-image-(unsigned-)?([0-9].*)$ ]]; then
            target_kver="${selected_pkg#linux-image-}"
            target_kver=$(echo "$target_kver" | sed -E 's/^unsigned-//; s/-unsigned$//')
            collect_kver_companion_pkgs "$target_kver"
        elif [[ "$selected_pkg" =~ ^linux-headers- ]]; then
            local hdr_dep
            while IFS= read -r hdr_dep; do
                [[ -z "$hdr_dep" ]] && continue
                add_purge_target "$hdr_dep"
            done < <(dpkg-query -W -f='${Depends}\n' "$selected_pkg" 2>/dev/null | tr ',' '\n' | grep -oE 'linux-headers-[0-9][^[:space:],|()]+' || true)
        else
            target_kver=$(resolve_meta_kernel_version "$selected_pkg" "")
            if [[ -n "$target_kver" && "$target_kver" != "$CURRENT_KERNEL" ]]; then
                local other_meta_holder=0 m_pkg m_deps
                while IFS=$'\t' read -r st m_pkg m_deps; do
                    [[ "$st" == "install ok installed" ]] || continue
                    m_pkg="${m_pkg%%:*}"
                    [[ "$m_pkg" == "$selected_pkg" ]] && continue
                    [[ -n "${purge_targets_map[$m_pkg]:-}" ]] && continue
                    [[ "$m_pkg" =~ ^linux-(image|virtual|generic|kvm|cloud|aws|gcp|azure) ]] || continue
                    if echo "$m_deps" | grep -qE "(^|[,|[:space:]])linux-image-(unsigned-)?${target_kver}(-unsigned)?([[:space:],|:()]|$)"; then
                        other_meta_holder=1
                        break
                    fi
                done < <(LC_ALL=C dpkg-query -W -f='${Status}\t${Package}\t${Depends}\n' 2>/dev/null)
                if [[ "$other_meta_holder" -eq 0 ]]; then
                    collect_kver_companion_pkgs "$target_kver"
                fi
            fi
        fi

        # 向上查找依赖 purge_targets 的已安装非受保护 linux-* 元包（防止残留孤立元包）
        local up_changed=1 up_pkg up_deps
        while [[ "$up_changed" -eq 1 ]]; do
            up_changed=0
            while IFS=$'\t' read -r st up_pkg up_deps; do
                [[ "$st" == "install ok installed" ]] || continue
                up_pkg="${up_pkg%%:*}"
                [[ "$up_pkg" =~ ^linux-(image|headers|virtual|generic|kvm|cloud|aws|gcp|azure|tools) ]] || continue
                [[ -n "${purge_targets_map[$up_pkg]:-}" ]] && continue
                [[ -n "${prot_core[$up_pkg]:-}" || -n "${prot_meta[$up_pkg]:-}" || -n "${prot_dep[$up_pkg]:-}" ]] && continue
                local t_item
                for t_item in "${purge_targets[@]}"; do
                    if echo "$up_deps" | grep -qE "(^|[,|[:space:]])${t_item}([[:space:],|:()]|$)"; then
                        add_purge_target "$up_pkg"
                        up_changed=1
                        break
                    fi
                done
            done < <(LC_ALL=C dpkg-query -W -f='${Status}\t${Package}\t${Depends}\n' 2>/dev/null)
        done

        if [[ ${#purge_targets[@]} -eq 0 ]]; then
            echo -e "${RED}未能匹配到可卸载的目标软件包。${RESET}"
            pause_return
            continue
        fi

        echo -e "${YELLOW}--> 正在锁定当前运行内核及其元包标记，并模拟依赖清理范围...${RESET}"
        local -a manual_mark_pkgs=()
        for pkg in "${!prot_core[@]}" "${!prot_meta[@]}"; do
            manual_mark_pkgs+=("$pkg")
        done
        if [[ ${#manual_mark_pkgs[@]} -gt 0 ]]; then
            apt-mark manual "${manual_mark_pkgs[@]}" >/dev/null 2>&1 || true
        fi

        # 模拟 1：基线孤立包（不清理与本次无关的历史孤儿包）
        local -A pre_auto_map=()
        while IFS= read -r pkg; do
            [[ -n "$pkg" ]] && pre_auto_map["${pkg%%:*}"]=1
        done < <(LC_ALL=C apt-get -s autoremove 2>/dev/null | awk '/^(Remv|Purg) / {print $2}')

        # 模拟 2：直接 purge 目标包
        local direct_sim=""
        if ! direct_sim=$(LC_ALL=C apt-get -s purge "${purge_targets[@]}" 2>&1); then
            echo -e "${RED}APT 直接卸载模拟失败，已中止操作！输出如下：${RESET}"
            echo "$direct_sim"
            pause_return
            continue
        fi
        local -a direct_pkgs=()
        local -A direct_map=()
        while IFS= read -r pkg; do
            pkg="${pkg%%:*}"
            [[ -n "$pkg" && -z "${direct_map[$pkg]:-}" ]] || continue
            direct_pkgs+=("$pkg")
            direct_map["$pkg"]=1
        done < <(printf '%s\n' "$direct_sim" | awk '/^(Remv|Purg) / {print $2}')

        # 模拟 3：含 --auto-remove 的级联卸载
        local auto_sim=""
        if ! auto_sim=$(LC_ALL=C apt-get -s purge --auto-remove "${purge_targets[@]}" 2>&1); then
            echo -e "${RED}APT 自动依赖清理模拟失败，已中止操作！输出如下：${RESET}"
            echo "$auto_sim"
            pause_return
            continue
        fi
        local -a exclusive_garbage_pkgs=()
        local -A garbage_map=()
        while IFS= read -r pkg; do
            pkg="${pkg%%:*}"
            [[ -z "$pkg" ]] && continue
            [[ -n "${direct_map[$pkg]:-}" ]] && continue
            [[ -n "${pre_auto_map[$pkg]:-}" ]] && continue
            [[ -n "${garbage_map[$pkg]:-}" ]] && continue
            exclusive_garbage_pkgs+=("$pkg")
            garbage_map["$pkg"]=1
        done < <(printf '%s\n' "$auto_sim" | awk '/^(Remv|Purg) / {print $2}')

        local -a final_purge_pkgs=("${direct_pkgs[@]}" "${exclusive_garbage_pkgs[@]+"${exclusive_garbage_pkgs[@]}"}")
        if [[ ${#final_purge_pkgs[@]} -eq 0 ]]; then
            echo -e "${YELLOW}模拟未产生任何待卸载软件包。${RESET}"
            pause_return
            continue
        fi

        # 终审模拟：严格核验最终 purge 清单
        local verified_sim=""
        if ! verified_sim=$(LC_ALL=C apt-get -s purge "${final_purge_pkgs[@]}" 2>&1); then
            echo -e "${RED}APT 终审卸载模拟失败，已中止操作！输出如下：${RESET}"
            echo "$verified_sim"
            pause_return
            continue
        fi
        local -a verified_pkgs=()
        local -A verified_map=()
        while IFS= read -r pkg; do
            pkg="${pkg%%:*}"
            [[ -n "$pkg" && -z "${verified_map[$pkg]:-}" ]] || continue
            verified_pkgs+=("$pkg")
            verified_map["$pkg"]=1
        done < <(printf '%s\n' "$verified_sim" | awk '/^(Remv|Purg) / {print $2}')

        # 硬性安全闸门：任何运行内核核心/元包/依赖，或关键系统引导包出现即中止
        local safety_blocked=0 has_non_linux=0
        for pkg in "${verified_pkgs[@]}"; do
            if [[ -n "${prot_core[$pkg]:-}" || -n "${prot_meta[$pkg]:-}" || -n "${prot_dep[$pkg]:-}" ]]; then
                echo -e "${RED}安全闸门拦截：模拟卸载清单包含当前运行内核受保护组件 (${pkg})，已强制中止！${RESET}"
                safety_blocked=1
                break
            fi
            if [[ "$pkg" =~ ^(linux-base|kmod|initramfs-tools(-core)?|dracut(-core)?|grub-.*|systemd|systemd-sysv|openssh-server|libc6|dpkg|apt|base-files|udev)$ ]]; then
                echo -e "${RED}安全闸门拦截：模拟卸载清单包含核心系统/引导包 (${pkg})，已强制中止！${RESET}"
                safety_blocked=1
                break
            fi
            [[ "$pkg" != linux-* ]] && has_non_linux=1
        done
        if [[ "$safety_blocked" -eq 1 ]]; then
            pause_return
            continue
        fi

        echo ""
        ui_line "-"
        echo -e "${BLUE}目标卸载内核及关联包 (${#direct_pkgs[@]}):${RESET}"
        printf '  - %s\n' "${direct_pkgs[@]}"
        if [[ ${#exclusive_garbage_pkgs[@]} -gt 0 ]]; then
            echo -e "${YELLOW}将同步清理的专属垃圾依赖 (${#exclusive_garbage_pkgs[@]}):${RESET}"
            printf '  - %s\n' "${exclusive_garbage_pkgs[@]}"
        else
            echo -e "${CYAN}无专属孤立依赖需要额外清理 (共享依赖已保留)。${RESET}"
        fi
        echo -e "${GREEN}受保护的当前运行内核: ${CURRENT_KERNEL}${RESET}"
        if [[ "$has_non_linux" -eq 1 ]]; then
            echo -e "${YELLOW}提示：待清理清单中包含非 linux-* 前缀的孤立依赖包，请核对上方列表确认无误。${RESET}"
        fi

        # 检查卸载后剩余内核镜像数量
        local remain_vmlinuz=0 k_file k_ver
        while IFS= read -r k_file; do
            k_ver="${k_file#/boot/vmlinuz-}"
            if [[ -n "${verified_map[linux-image-${k_ver}]:-}" || -n "${verified_map[linux-image-unsigned-${k_ver}]:-}" || -n "${verified_map[linux-image-${k_ver}-unsigned]:-}" ]]; then
                continue
            fi
            remain_vmlinuz=$((remain_vmlinuz + 1))
        done < <(ls -1 /boot/vmlinuz-* 2>/dev/null)
        if (( remain_vmlinuz <= 1 )); then
            echo -e "${YELLOW}注意：卸载后系统将仅剩 ${remain_vmlinuz} 个内核镜像 (无额外备用回滚内核)。${RESET}"
        fi
        ui_line "-"

        confirm_danger "确认 Pure 卸载以上 ${#verified_pkgs[@]} 个软件包并清理其专属垃圾依赖吗？" || continue

        if apt-get "${APT_OPTS[@]}" purge -y "${final_purge_pkgs[@]}"; then
            # 清理 rc 残留配置与已卸载内核的 /lib/modules/<kver>
            if [[ -n "$target_kver" && "$target_kver" != "$CURRENT_KERNEL" ]]; then
                local -a rc_pkgs=()
                while IFS= read -r pkg; do
                    [[ -n "$pkg" ]] && rc_pkgs+=("$pkg")
                done < <(dpkg -l 2>/dev/null | awk -v kv="$target_kver" '$1=="rc" && index($2, kv) > 0 {sub(/:.*/, "", $2); print $2}')
                if [[ ${#rc_pkgs[@]} -gt 0 ]]; then
                    dpkg --purge "${rc_pkgs[@]}" >/dev/null 2>&1 || true
                fi

                local still_ii=0
                for pkg in "linux-image-${target_kver}" "linux-image-unsigned-${target_kver}" "linux-image-${target_kver}-unsigned" "linux-modules-${target_kver}" "linux-modules-extra-${target_kver}"; do
                    if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
                        still_ii=1
                        break
                    fi
                done
                if [[ "$still_ii" -eq 0 && -d "/lib/modules/${target_kver}" ]]; then
                    rm -rf "/lib/modules/${target_kver}"
                fi
            fi

            update-grub >/dev/null 2>&1 || true

            # 检查并修正可能指向被删内核的 GRUB saved_entry 或状态文件
            local need_repoint_grub=0
            if [[ -n "$target_kver" && -f "$TARGET_KERNEL_STATE" ]]; then
                local saved_state_k
                saved_state_k=$(tr -d '[:space:]' < "$TARGET_KERNEL_STATE" 2>/dev/null || true)
                if [[ "$saved_state_k" == "$target_kver" ]]; then
                    rm -f "$TARGET_KERNEL_STATE"
                    need_repoint_grub=1
                fi
            fi
            if [[ -n "$target_kver" ]] && command -v grub-editenv >/dev/null 2>&1; then
                if grub-editenv list 2>/dev/null | grep -qF "$target_kver"; then
                    need_repoint_grub=1
                fi
            fi
            if [[ "$need_repoint_grub" -eq 1 ]]; then
                echo -e "${YELLOW}--> 检测到原 GRUB 默认引导指向已卸载内核 (${target_kver})，正在重置为当前运行内核 (${CURRENT_KERNEL})...${RESET}"
                force_boot_target_kernel "$CURRENT_KERNEL" || true
            fi

            audit_log "KERNEL_UNINSTALL" "selected=${selected_pkg} purged=${#verified_pkgs[@]} garbage=${#exclusive_garbage_pkgs[@]}"
            echo -e "${GREEN}指定内核及专属垃圾依赖已 Pure 卸载干净！当前运行内核未受影响。${RESET}"
        else
            echo -e "${RED}卸载过程中发生错误，请检查以上 APT 输出！${RESET}"
        fi
        pause_return
    done
}

manage_kernel() {
    if is_container_env; then
        clear
        echo -e "${RED}拦截：当前处于容器环境 ($(detect_virt_type))，容器共享宿主机内核，禁止操作内核包！${RESET}"
        pause_return
        return
    fi

    local SYS_ARCH K_ARCH="amd64" virt_type
    SYS_ARCH=$(dpkg --print-architecture)
    [[ "$SYS_ARCH" == "arm64" ]] && K_ARCH="arm64"
    virt_type=$(detect_virt_type)

    local DEBIAN_STABLE_PKG="linux-image-cloud-${K_ARCH}"
    if [[ "$virt_type" == "none" ]]; then
        DEBIAN_STABLE_PKG="linux-image-${K_ARCH}"
    fi

    while true; do
        clear
        ui_header "[5] 系统内核管理 (虚拟化: ${virt_type})"
        if [[ "$OS_ID" == "debian" ]]; then
            echo "  1. 安装 稳定版内核 (${DEBIAN_STABLE_PKG})"
            echo "  2. 安装 Backports 最新内核 (${DEBIAN_STABLE_PKG})"
        else
            echo "  1. 安装 稳定版内核 (linux-virtual)"
            echo "  2. 安装 官方 HWE 最新内核"
        fi
        echo "  3. 查看 当前已安装内核包"
        echo "  4. 卸载 指定内核包 (仅非运行内核 / 彻底清理依赖)"
        echo "  5. 清理 冗余旧内核 (强制保留当前 + 最新备用)"
        echo "  0. 返回主菜单"
        ui_line "="
        local kernel_choice=""
        read -r -p "请选择 [0-5]: " kernel_choice

        local target_kernel_ver=""
        local install_ok=0
        local target_meta_pkg="" pinned_ver="" target_release="" cand_kver=""

        case "$kernel_choice" in
            1|2)
                echo -e "${YELLOW}--> 正在刷新软件源并检测目标内核版本...${RESET}"
                apt-get update -y >/dev/null 2>&1 || apt-get update -y

                if [[ "$kernel_choice" == "1" ]]; then
                    if [[ "$OS_ID" == "debian" ]]; then
                        target_meta_pkg="${DEBIAN_STABLE_PKG}"
                        pinned_ver=$(LC_ALL=C apt-cache madison "${DEBIAN_STABLE_PKG}" | grep -v "backports" | awk '{print $3}' | sort -V | tail -n 1 || true)
                    else
                        target_meta_pkg="linux-virtual"
                    fi
                else
                    if [[ "$OS_ID" == "debian" ]]; then
                        target_meta_pkg="${DEBIAN_STABLE_PKG}"
                        if [[ -f "/etc/apt/sources.list.d/${OS_CODENAME}-backports.list" ]]; then
                            target_release="${OS_CODENAME}-backports"
                        fi
                    else
                        if apt-cache show "linux-generic-hwe-${OS_VER}" >/dev/null 2>&1; then
                            target_meta_pkg="linux-generic-hwe-${OS_VER}"
                        else
                            target_meta_pkg="linux-generic"
                        fi
                    fi
                fi

                cand_kver=$(resolve_candidate_kernel_version "$target_meta_pkg" "$pinned_ver" "$target_release")
                if [[ -n "$cand_kver" ]] && is_kernel_installed "$cand_kver"; then
                    if [[ "$(uname -r)" == "$cand_kver" ]]; then
                        echo -e "${GREEN}目标内核 (${cand_kver}) 已安装且正在运行，默认不进行更新。${RESET}"
                        pause_return
                    else
                        echo -e "${GREEN}目标内核 (${cand_kver}) 已安装在本地 (当前运行: $(uname -r))，默认不进行重复更新。${RESET}"
                        if confirm_action "是否仅将 GRUB 引导锁定为已安装的 ${cand_kver}？"; then
                            force_boot_target_kernel "$cand_kver"
                            echo "${cand_kver}" > "$TARGET_KERNEL_STATE"
                            audit_log "KERNEL_LOCK_EXISTING" "target=${cand_kver}"
                            if confirm_danger "是否立即重启以切入内核 ${cand_kver}？"; then
                                audit_log "SYSTEM_REBOOT" "reason=kernel_switch"
                                reboot
                            fi
                        fi
                    fi
                    continue
                fi

                echo -e " ${BLUE}当前运行内核:${RESET} ${WHITE}$(uname -r)${RESET}"
                echo -e " ${BLUE}目标安装内核:${RESET} ${GREEN}${cand_kver:-${target_meta_pkg}}${RESET}"
                confirm_action "确认安装/更新目标内核吗？" || continue

                if [[ "$kernel_choice" == "1" ]]; then
                    if [[ "$OS_ID" == "debian" ]]; then
                        if [[ -n "$pinned_ver" ]]; then
                            if LC_ALL=C apt-get "${APT_OPTS[@]}" install -y --allow-downgrades "${target_meta_pkg}=${pinned_ver}"; then
                                target_kernel_ver=$(resolve_meta_kernel_version "${target_meta_pkg}" "${pinned_ver}")
                                install_ok=1
                            fi
                        elif LC_ALL=C apt-get "${APT_OPTS[@]}" install -y "${target_meta_pkg}"; then
                            target_kernel_ver=$(resolve_meta_kernel_version "${target_meta_pkg}" "")
                            install_ok=1
                        fi
                    else
                        if LC_ALL=C apt-get "${APT_OPTS[@]}" install -y "${target_meta_pkg}"; then
                            target_kernel_ver=$(resolve_meta_kernel_version "${target_meta_pkg}" "")
                            install_ok=1
                        fi
                    fi
                else
                    if [[ -n "$target_release" ]]; then
                        if LC_ALL=C apt-get "${APT_OPTS[@]}" install -t "${target_release}" "${target_meta_pkg}" -y; then
                            target_kernel_ver=$(resolve_meta_kernel_version "${target_meta_pkg}" "")
                            install_ok=1
                        fi
                    else
                        if [[ "$OS_ID" == "debian" ]]; then
                            echo -e "${YELLOW}未配置 backports 源，将从主源安装最新内核...${RESET}"
                        fi
                        if LC_ALL=C apt-get "${APT_OPTS[@]}" install -y "${target_meta_pkg}"; then
                            target_kernel_ver=$(resolve_meta_kernel_version "${target_meta_pkg}" "")
                            install_ok=1
                        fi
                    fi
                fi
                ;;
            3)
                local cur_k
                cur_k=$(uname -r)
                local -A view_core=() view_meta=()
                local vt vp
                while IFS=$'\t' read -r vt vp; do
                    [[ "$vt" == "CORE" ]] && view_core["$vp"]=1
                    [[ "$vt" == "META" ]] && view_meta["$vp"]=1
                done < <(collect_running_kernel_protection "$cur_k")
                echo -e " ${BLUE}当前运行内核:${RESET} ${GREEN}${cur_k}${RESET}"
                LC_ALL=C dpkg-query -W -f='${Status}\t${Package}\t${Version}\n' 2>/dev/null \
                    | awk -F'\t' '$1=="install ok installed" && $2 ~ /^linux-(image|headers|virtual|generic|kvm)/ {sub(/:.*/, "", $2); print $2 "\t" $3}' \
                    | sort -t$'\t' -k1,1V \
                    | while IFS=$'\t' read -r vp vv; do
                        if [[ -n "${view_core[$vp]:-}" ]]; then
                            printf "  %-42s %-18s %b\n" "$vp" "$vv" "${GREEN}[当前运行]${RESET}"
                        elif [[ -n "${view_meta[$vp]:-}" ]]; then
                            printf "  %-42s %-18s %b\n" "$vp" "$vv" "${CYAN}[运行元包]${RESET}"
                        else
                            printf "  %-42s %s\n" "$vp" "$vv"
                        fi
                    done
                pause_return
                continue ;;
            4) uninstall_specific_kernel; continue ;;
            5) purge_unused_kernels; pause_return; continue ;;
            0)
                refresh_kernel_display
                return ;;
            *) echo -e "${RED}无效选择${RESET}"; sleep 1; continue ;;
        esac

        if [[ "$install_ok" -ne 1 ]]; then
            echo -e "${RED}内核安装失败，已中止 GRUB 锁定！${RESET}"
            pause_return
            continue
        fi

        if [[ -n "$target_kernel_ver" && "$target_kernel_ver" == "$(uname -r)" ]]; then
            echo -e "\n${GREEN}目标内核 (${target_kernel_ver}) 已为当前运行内核，无需重启。${RESET}"
            pause_return
            continue
        fi

        force_boot_target_kernel "$target_kernel_ver"
        echo "${target_kernel_ver}" > "$TARGET_KERNEL_STATE"
        audit_log "KERNEL_INSTALL" "target=${target_kernel_ver:-auto}"
        echo -e "\n${GREEN}内核安装完成！旧内核已保留用于故障回滚，重启后请观察业务稳定性再决定是否清理。${RESET}"
        if confirm_danger "是否立即重启服务器以应用新内核？"; then
            audit_log "SYSTEM_REBOOT" "reason=kernel_upgrade"
            reboot
        fi
    done
}
