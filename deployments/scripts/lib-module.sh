#!/bin/bash
# ============================================================
# lib-module.sh — 部署模块框架(自动发现 + 元数据 + 调度)
# 取代旧 lib-deploy.sh 手工注册表: 模块 = modules/<NN_phase>/<NN>_<category>_<action>.sh
# 新增/删除/修改模块只需操作 modules/ 下的单个文件, 无需改任何注册表/入口。
#
# 目录组织(按部署环境准备的阶段划分子目录):
#   modules/01_env/    阶段一: 环境准备(VM/SSH/HAProxy/Keepalived — 发生在部署 kubespray 之前)
#   modules/02_k8s/    阶段二: 离线部署 kubespray(不依赖 VM 还是裸金属)
#   modules/03_addon/  阶段三: 附加组件(集群部署后的扩展组件)
#
# 模块命名规范: <NN>_<category>_<action>.sh
#   NN       两位序号, 决定执行顺序(01 最早, 与子目录 NN_ 前缀共同决定全局顺序)
#   category 模块分类: vm / env / k8s / gpu / lb / registry ...
#   action   模块动作: 如 network / create / deploy / scale
#
# 模块头部元数据注释(标准格式, 框架自动解析):
#   # MODULE: <key>            模块唯一标识(缺省 = 文件名去掉 NN_ 前缀)
#   # DESC: <一句话描述>
#   # PHASE: <env|k8s|addon>   阶段: env=环境准备 k8s=离线部署 addon=附加组件
#   # DEFAULT: <0|1>           是否默认启用(0=需 --enable / TOGGLE / --steps)
#   # REPEAT: <0|1>            1=可重复执行(每次执行且不写断点状态)
#   # TOGGLE: <VAR> [VAR2...]  (可选) cluster.conf 变量名, 值为 true 时自动启用;
#                              空格分隔多变量=OR(任一命中即启用); 支持枚举写法 VAR=v1,v2(如 ceph: CEPH_MODE=internal,external)
#   # REQUIRES: <k1> [k2...]   (可选) 依赖模块: 执行前须已完成的模块 key 列表。
#                              框架在 resolve_run_steps 后做稳定拓扑排序(无依赖模块保持
#                              文件顺序), 保证新模块声明依赖即自动排对顺序, 无需改序号;
#                              循环依赖/引用未知模块会报错。--steps 精确模式还会自动
#                              把 REQUIRES 依赖加入执行列表(闭包)。
# 示例:
#   # MODULE: ceph
#   # DESC: 部署 Rook-Ceph 存储集群
#   # PHASE: addon
#   # DEFAULT: 0
#   # REPEAT: 0
#   # TOGGLE: CEPH_MODE=internal,external
#   # REQUIRES: k8s_deploy
#
# 模块内访问远端 kubectl 的统一入口(★ 必读):
#   · 需要 SSH 到 master 执行 kubectl 的模块, 在 load_config 之后调用
#     `init_remote_kubectl || exit 1`, 由 lib-common.sh 幂等定义
#     FIRST_MASTER / SSH_KEY / SSH() 函数 / K(远端 kubectl 简写)。
#   · **禁止**在模块内自行复制这段定义 —— 历史事故: 新模块少复制一行
#     `${K}` 就在 set -u 下 unbound(05_k8s_registry 部署成功后崩溃)。
#
# 旧 key 别名(向后兼容, 旧用法 --steps vm,k8s 等仍然有效):
#   net→vm_network ssh_key→vm_sshkey vm→vm_create ssh_passwordless→k8s_passwordless
#   worker_bm→(已移除)
#   hosts→k8s_hosts inventory→k8s_inventory ntp→k8s_ntp
#   k8s→k8s_deploy scale→k8s_scale
# ============================================================

MODULES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/modules"

# Merge extra module roots (colon-separated) into a temporary modules root so
# discovery and execution paths stay unchanged. The merged root sits next to
# modules/ so modules keep resolving ../../lib-common.sh and ../../tools/.
# Child processes reuse the exported merged root.
#
# Callable more than once: --release resolves the version tree only after
# load_config has run, which is long after this library was sourced and the
# first discovery happened. deploy-cluster.sh calls it again once
# CUBESTACK_EXTRA_MODULES_DIRS is final; calling it with an unchanged source is
# a no-op, so the second call costs nothing when there is no version tree.
cs_merge_modules_dirs() {
    local _cs_base="${CS_BASE_MODULES_DIR:-${MODULES_DIR}}"
    local _cs_want="${CUBESTACK_EXTRA_MODULES_DIRS:-}"
    local _cs_platform_root=""
    local _cs_self_dir
    _cs_self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

    # 已按同一来源合并过 → 复用。子进程(cluster-teardown 等)靠这条: 父进程导出了
    # CUBESTACK_MODULES_MERGED + _FROM, 它不该重建, 也不该删父进程的合并根。
    if [ -n "${CUBESTACK_MODULES_MERGED:-}" ] \
       && [ "${CUBESTACK_MODULES_MERGED_FROM:-}" = "${_cs_want}" ]; then
        [ -d "${CUBESTACK_MODULES_MERGED}" ] || {
            echo "error: merged modules dir missing: ${CUBESTACK_MODULES_MERGED}" >&2
            exit 1
        }
        MODULES_DIR="${CUBESTACK_MODULES_MERGED}"
        return 0
    fi

    # 来源变了(首次为空 → load_config 之后变成版本树 modules/): 丢掉旧合并根, 从基座
    # 重来, 否则新根会把旧根再链一遍形成自我嵌套。
    # 只删**本进程**创建的: 合并根可能由父进程建好后导出给子进程, 子进程的 $$ 不同 ——
    # 若它走到这里(说明 EXTRA_MODULES_DIRS 被改过), 删掉父进程的目录会破坏父进程状态。
    if [ -n "${CUBESTACK_MODULES_MERGED:-}" ]; then
        if [ "${CUBESTACK_MODULES_MERGED_OWNER:-}" = "$$" ]; then
            case "${CUBESTACK_MODULES_MERGED}" in
                "${_cs_self_dir}"/.modules-merged.*) rm -rf "${CUBESTACK_MODULES_MERGED}" 2>/dev/null || true ;;
                *) echo "error: merged dir is not where we created it: ${CUBESTACK_MODULES_MERGED}" >&2; exit 1 ;;
            esac
        else
            echo "error: merged modules dir belongs to another process (owner=${CUBESTACK_MODULES_MERGED_OWNER:-unknown}, me=$$)" >&2
            echo "       CUBESTACK_EXTRA_MODULES_DIRS changed under a shared merged root" >&2
            exit 1
        fi
        unset CUBESTACK_MODULES_MERGED CUBESTACK_MODULES_MERGED_FROM CUBESTACK_MODULES_MERGED_OWNER
    fi
    MODULES_DIR="${_cs_base}"
    [ -n "${_cs_want}" ] || return 0
    _cs_merged="$(mktemp -d "${_cs_self_dir}/.modules-merged.XXXXXX")" || {
        echo "error: failed to create temporary modules dir" >&2
        exit 1
    }
    _cs_link_phase() {
        local phase_dir="$1" phase f base
        phase="$(basename "${phase_dir}")"
        mkdir -p "${_cs_merged}/${phase}"
        for f in "${phase_dir}"/[0-9][0-9]_*.sh; do
            [ -f "${f}" ] || continue
            base="$(basename "${f}")"
            if [ -e "${_cs_merged}/${phase}/${base}" ] || [ -L "${_cs_merged}/${phase}/${base}" ]; then
                echo "error: duplicate module file: ${phase}/${base} (${f})" >&2
                exit 1
            fi
            ln -s "${f}" "${_cs_merged}/${phase}/${base}"
        done
    }
    for _cs_phase_dir in "${MODULES_DIR}"/[0-9][0-9]_*; do
        [ -d "${_cs_phase_dir}" ] && _cs_link_phase "${_cs_phase_dir}"
    done
    while IFS= read -r _cs_root; do
        [ -n "${_cs_root}" ] || continue
        [ -d "${_cs_root}" ] || {
            echo "error: extra modules dir not found: ${_cs_root}" >&2
            exit 1
        }
        _cs_root="$(cd "${_cs_root}" && pwd)" || {
            echo "error: cannot resolve extra modules dir: ${_cs_root}" >&2
            exit 1
        }
        _cs_phase_dirs=("${_cs_root}"/[0-9][0-9]_*)
        if [ ! -d "${_cs_phase_dirs[0]}" ]; then
            case "$(basename "${_cs_root}")" in
                [0-9][0-9]_*) _cs_phase_dirs=("${_cs_root}") ;;
                *)
                    # 版本树私有模块自 2026-11-26 起采用**自包含安装器**布局: 扁平模块 +
                    # 顶层 deploy.sh(执行顺序由模块头 # ORDER 决定), 不再软链进公共框架
                    # (扁平目录没有 NN_* 阶段目录)。这里只记录位置, 由
                    # modules/03_addon/54_platform_modules.sh 适配模块调用它的入口;
                    # 公共框架其余行为不变。
                    # 只支持**一个**自包含平台根: 出现第二个直接报错 —— 否则后一个会静默
                    # 覆盖 CUBESTACK_PLATFORM_MODULES_DIR, 第一个安装器永远不会被执行。
                    if [ -f "${_cs_root}/deploy.sh" ]; then
                        if [ -n "${_cs_platform_root}" ]; then
                            echo "error: multiple standalone platform modules dirs: ${_cs_platform_root} and ${_cs_root}" >&2
                            echo "       only one dir with a top-level deploy.sh is supported; remove the other from CUBESTACK_EXTRA_MODULES_DIRS" >&2
                            exit 1
                        fi
                        _cs_platform_root="${_cs_root}"
                        CUBESTACK_PLATFORM_MODULES_DIR="${_cs_root}"
                        export CUBESTACK_PLATFORM_MODULES_DIR
                        echo "note: standalone platform modules detected: ${_cs_root} (deploy.sh; not merged)" >&2
                        continue
                    fi
                    echo "error: extra modules dir has no NN_* phase dir: ${_cs_root}" >&2
                    exit 1
                    ;;
            esac
        fi
        for _cs_phase_dir in "${_cs_phase_dirs[@]}"; do
            [ -d "${_cs_phase_dir}" ] && _cs_link_phase "${_cs_phase_dir}"
        done
    done < <(printf '%s\n' "${CUBESTACK_EXTRA_MODULES_DIRS}" | tr ':' '\n')
    MODULES_DIR="${_cs_merged}"
    export CUBESTACK_MODULES_MERGED="${_cs_merged}"
    export CUBESTACK_MODULES_MERGED_FROM="${_cs_want}"
    export CUBESTACK_MODULES_MERGED_OWNER="$$"
    unset -f _cs_link_phase
    unset _cs_merged _cs_phase_dir _cs_phase_dirs _cs_root
}

# The base modules root, kept so a second merge starts from it rather than from
# an already-merged temporary dir (which would link the temporary tree back into
# itself).
CS_BASE_MODULES_DIR="${MODULES_DIR}"
cs_merge_modules_dirs

# ---------------- 旧 key → 新 key 别名(向后兼容) ----------------
declare -A MODULE_ALIAS=(
    [net]=vm_network
    [ssh_key]=vm_sshkey
    [vm]=vm_create
    [ssh_passwordless]=k8s_passwordless
    [hosts]=k8s_hosts
    [inventory]=k8s_inventory
    [ntp]=k8s_ntp
    [k8s]=k8s_deploy
    [scale]=k8s_scale
    # GPU operator 旧名兼容(2026-11-27 品牌化): gpu_operator→metax_gpu 由模块自声明 ALIAS;
    # 旧 nvidia_gpu_operator→nvidia_gpu 同理。此处不再写死, 避免与模块自声明冲突。
    # Ceph 单节点由 ceph 模块按 CEPH_TOPOLOGY 自动分发; 别名让 --steps ceph_single 也可用
    [ceph_single]=ceph
    # 安装前环境检查(--steps pre-install-check 兼容用户习惯的连字符写法)
    [pre-install-check]=pre_install_check
    [preinstall_check]=pre_install_check
)

# 组件级的便利别名由模块**自声明**: 模块文件里写 `# ALIAS: <alias>,<alias>`。
# 这样版本树带来的模块能带着自己的写法, 而公共 installer 不必列出别人的组件名
# —— 写在这里等于在每个开源版本里附一份并不存在的 --steps 清单。见 discover_modules。
declare -a CS_DYNAMIC_ALIASES=()

# 归一化模块 key(旧别名 → 新 key; 未知 key 原样返回)
normalize_key() {
    local k="$1"
    [ -n "${MODULE_ALIAS[$k]:-}" ] && echo "${MODULE_ALIAS[$k]}" || echo "$k"
}

# ---------------- operator 模块(显式调度用, 自动派生) ----------------
# --steps 显式命名了任一 operator 时, 只部署被指定的 operator(+基座 env/k8s/metallb/local_path/k8s_registry),
# 剔除"默认启用但未显式指定"的 operator(如 METAX_GPU_ENABLED=true 但 --steps ceph 时不部署 metax_gpu);
# 未命名任何 operator(纯默认 / --with-k8s / --with-cubestack)时, 全部默认启用的 operator 照常部署。
# (--enable 由 deploy-cluster.sh 转成 enable_arg 传入本函数; 与 --with-* 同一入口)
#
# ★ 自动派生规则(无需手工维护列表): operator = 有 TOGGLE 的模块 - 基座模块。
#   新增 operator 模块只需在头部写 # TOGGLE: XXX_ENABLED, 自动进入精确调度;
#   新增基座模块(集群底座, 如新的 kubespray addon)把 key 加进 BASE_MODULES 即可。
#   基座模块: k8s_deploy/k8s_scale(集群本体) + metallb/local_path/k8s_registry(kubespray 内置 addon,
#   由 k8s 阶段统一安装, 不属于可单独调度的 operator)。
BASE_MODULES=(k8s_deploy k8s_scale metallb local_path k8s_registry api_local_lb)
OPERATOR_MODULES=()   # discover_modules 时按规则派生

# ---------------- 元模块展开(verify → 全部 verify_* 模块) ----------------
# 每次新增一个 verify_<组件>.sh 模块, 这里自动把它纳入 "verify" 集合;
# 帮助(--help / --list-steps)随之自动更新, 无需手工维护列表。
expand_meta() {
    local tok="$1" i out=""
    if [ "${tok}" = "verify" ]; then
        for i in "${!MODULE_KEY[@]}"; do
            [[ "${MODULE_KEY[$i]}" == verify_* ]] && out="${out},${MODULE_KEY[$i]}"
        done
        echo "${out#,}"
    else
        echo "${tok}"
    fi
}

# 展开逗号分隔的模块参数: 每个 token 过 expand_meta; verify 无匹配时报错(防止误入默认模式)
expand_args() {
    local t out="" e
    for t in ${1//,/ }; do
        [ -z "${t}" ] && continue
        e="$(expand_meta "${t}")"
        if [ "${t}" = "verify" ] && [ -z "${e}" ]; then
            err "未发现任何 verify_* 验证模块(modules/03_addon/2[0-9]_verify_*.sh), 无法展开 --steps verify"
            return 1
        fi
        out="${out},${e}"
    done
    echo "${out#,}"
}

# 读取模块头部元数据字段
# 用法: module_meta <file> <FIELD>
module_meta() {
    sed -nE "s/^#[[:space:]]*${2}:[[:space:]]*(.*)$/\1/p" "$1" | head -1
}

# ---------------- 模块自动发现(子目录递归, 按 目录序号+文件序号 排序) ----------------
# 结果写入并行数组: MODULE_KEY / MODULE_DESC / MODULE_SCRIPT(相对 modules/ 的路径) /
#   MODULE_DEFAULT / MODULE_REPEAT / MODULE_PHASE / MODULE_TOGGLE / MODULE_REQUIRES
discover_modules() {
    MODULE_KEY=(); MODULE_DESC=(); MODULE_SCRIPT=(); MODULE_DEFAULT=(); MODULE_REPEAT=(); MODULE_PHASE=(); MODULE_TOGGLE=(); MODULE_REQUIRES=()
    local f dir base key rel _dups _alias_one
    # 上一轮注册的模块自声明别名先撤掉: 同一进程内合并根可能更换(--release 在
    # load_config 之后才确定), 残留的别名会指向已不存在的模块。
    for _alias_one in ${CS_DYNAMIC_ALIASES[@]+"${CS_DYNAMIC_ALIASES[@]}"}; do
        unset "MODULE_ALIAS[${_alias_one}]"
    done
    CS_DYNAMIC_ALIASES=()
    # 遍历 modules/NN_*/NN_*.sh(两级), 按路径字典序 = 目录序号+文件序号 排序
    for f in "${MODULES_DIR}"/[0-9][0-9]_*/[0-9][0-9]_*.sh; do
        [ -f "${f}" ] || continue
        dir="$(basename "$(dirname "${f}")")"
        base="$(basename "${f}" .sh)"
        rel="${dir}/${base}.sh"
        key="$(module_meta "${f}" MODULE)"
        [ -z "${key}" ] && key="${base#*_}"          # 缺省: 去掉 NN_ 前缀
        MODULE_KEY+=("${key}")
        MODULE_DESC+=("$(module_meta "${f}" DESC)")
        MODULE_SCRIPT+=("${rel}")
        MODULE_DEFAULT+=("$(module_meta "${f}" DEFAULT)")
        MODULE_REPEAT+=("$(module_meta "${f}" REPEAT)")
        MODULE_PHASE+=("$(module_meta "${f}" PHASE)")
        MODULE_TOGGLE+=("$(module_meta "${f}" TOGGLE)")
        MODULE_REQUIRES+=("$(module_meta "${f}" REQUIRES)")
        # 模块自声明的 --steps 别名(`# ALIAS: a,b`): 便利写法跟着拥有它的模块走。
        # 内置别名**不可被覆盖**: 版本树随包分发, 允许它重定义 `k8s` 之类的既有写法就等于
        # 让一个数据包把 `--steps k8s`(部署整个集群) 静默指向任意模块。冲突直接报错。
        for _alias_one in $(module_meta "${f}" ALIAS | tr ',' ' '); do
            [ -n "${_alias_one}" ] || continue
            if [ -n "${MODULE_ALIAS[${_alias_one}]:-}" ]; then
                err "模块 ${key} 声明的别名 '${_alias_one}' 已被占用(→ ${MODULE_ALIAS[${_alias_one}]})"
                err "  内置别名不可覆盖; 请为该模块换一个别名"
                return 1
            fi
            MODULE_ALIAS["${_alias_one}"]="${key}"
            CS_DYNAMIC_ALIASES+=("${_alias_one}")
        done
    done
    _dups="$(printf '%s\n' "${MODULE_KEY[@]}" | sort | uniq -d)"
    if [ -n "${_dups}" ]; then
        err "duplicate module key(s): ${_dups//$'\n'/, }"
        return 1
    fi
    # ★ operator 自动派生: 有 TOGGLE 且不在基座集合(BASE_MODULES)即 operator。
    #   新增 operator 模块写 TOGGLE 即自动纳入 --steps 精确调度, 无需改本文件。
    OPERATOR_MODULES=()
    local _i _tgl _b _is_base
    for _i in "${!MODULE_KEY[@]}"; do
        _tgl="${MODULE_TOGGLE[$_i]:-}"
        [ -n "${_tgl}" ] || continue
        _is_base=0
        for _b in "${BASE_MODULES[@]}"; do
            [ "${MODULE_KEY[$_i]}" = "${_b}" ] && { _is_base=1; break; }
        done
        [ "${_is_base}" = "1" ] && continue
        OPERATOR_MODULES+=("${MODULE_KEY[$_i]}")
    done
}

# 模块索引(-1=不存在)
module_index() {
    local key="$1" i
    for i in "${!MODULE_KEY[@]}"; do
        [ "${MODULE_KEY[$i]}" = "${key}" ] && { echo "$i"; return 0; }
    done
    echo -1
    return 1
}

# 模块 key 改名后的**断点状态兼容**: 新 key 无记录时回退读旧 key。
# 场景(2026-11-27): gpu_operator→metax_gpu / nvidia_gpu_operator→nvidia_gpu。
# 只影响 REPEAT:0 的断点续跑判定; --fresh 清状态后自然不再需要。
declare -A MODULE_STATE_LEGACY=(
    [metax_gpu]=gpu_operator
    [nvidia_gpu]=nvidia_gpu_operator
)
module_get_state() {   # <key> → stdout(空=无记录)
    local key="$1" v old
    v="$(get_state "${key}")"
    if [ -z "${v}" ]; then
        old="${MODULE_STATE_LEGACY[${key}]:-}"
        [ -n "${old}" ] && v="$(get_state "${old}")"
    fi
    printf '%s' "${v}"
}

# 模块是否应默认启用: DEFAULT=1 或 TOGGLE 命中。
# TOGGLE 支持空格分隔多变量(OR 语义): 任一变量命中 → 启用。
# 两种写法:
#   · 布尔: `TOGGLE: XXX_ENABLED` —— 值为 true/1/yes/on 时启用;
#   · 枚举: `TOGGLE: CEPH_MODE=internal,external` —— 值(大小写不敏感)在逗号列表即启用。
#     --enable 持久化时写列表**第一个值**(见 deploy-cluster.sh _enable_persist)。
# 例: ceph 模块 `TOGGLE: CEPH_MODE=internal,external` —— none 不调度, 单/多节点由拓扑再分发。
module_default_on() {
    local i="$1" tgl val _var _vals
    [ "${MODULE_DEFAULT[$i]:-0}" = "1" ] && return 0
    tgl="${MODULE_TOGGLE[$i]:-}"
    [ -n "${tgl}" ] || return 1
    for tgl in ${tgl}; do
        case "${tgl}" in
            *=*)
                _var="${tgl%%=*}"
                _vals="${tgl#*=}"
                val="$(printf '%s' "${!_var:-}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
                case ",${_vals,,}," in
                    *",${val},"*) return 0 ;;
                esac
                ;;
            *)
                val="${!tgl:-false}"
                case "${val,,}" in
                    true|1|yes|on) return 0 ;;
                esac
                ;;
        esac
    done
    return 1
}

# ---------------- 运行步骤解析 ----------------
# 优先级: --steps(立即部署, 精确模式) > 默认启用 + --with-xxx - --skip
# 注意:
#   · --steps 精确模式: 只跑指定的模块 + 其 REQUIRES 闭包依赖, **不再带出默认启用的 operator**
#     (曾因 --steps local_path,k8s_registry 意外带出 metax_gpu 而误部署); 基座模块
#     (env/k8s 阶段 + metallb/local_path/k8s_registry)不受影响, 仍按默认启用参与。
#   · --steps 显式命名 operator 时, 同样只部署被指定的 operator(+基座), 见 OPERATOR_MODULES 说明。
#   · --steps verify 保持精确: 只跑全部验证模块, 不拉基座。
#   · --enable 组件由调用方并入 enable_arg(启用+立即部署), 顶层语义见 deploy-cluster.sh。
# 结果写入全局 RUN_STEPS(先按模块文件顺序 + REQUIRES 闭包, 再做稳定拓扑排序)
# 用法: resolve_run_steps <steps> <skip> <enable> [phase_filter]
#   --steps <组件> 走"单组件安装模式": 只跑该组件 + 其非基座依赖(见函数内 ★ 注释)。
resolve_run_steps() {
    local steps_arg="$1" skip_arg="$2" enable_arg="$3" phase_filter="$4"
    local s k nk i found=0
    RUN_STEPS=()
    STEPS_PRECISE_MODE=0    # 单组件安装模式标记(--steps 指定了非 verify 模块); 供汇总/提示共用

    # 元模块展开: --steps/--skip/--enable 中的 "verify" → 全部 verify_* 模块
    # (新增 verify_<组件>.sh 自动纳入, 无需指定 operator 名即可验证全部组件)
    steps_arg="$(expand_args "${steps_arg}")" || return 1
    skip_arg="$(expand_args "${skip_arg}")" || return 1
    enable_arg="$(expand_args "${enable_arg}")" || return 1

    # 阶段过滤: 只保留该阶段模块
    _phase_ok() {
        [ -z "${phase_filter}" ] && return 0
        local p
        for p in ${phase_filter//,/ }; do
            [ "${MODULE_PHASE[$1]:-}" = "${p}" ] && return 0
        done
        return 1
    }

    # --steps 精确模式标记: 显式指定了模块(非 verify)时, 只保留指定 operator, 不带默认 operator
    local _steps_precise=0
    if [ -n "${steps_arg}" ]; then
        # 全部为 verify_* 模块 → 保持"精确模式": 只跑验证模块, 不拉基座(verify 模块 REPEAT:1, 每次执行)。
        local _all_verify=1 _tok
        for _tok in ${steps_arg//,/ }; do
            [[ "$(normalize_key "${_tok}")" == verify_* ]] || { _all_verify=0; break; }
        done
        if [ "${_all_verify}" = "1" ]; then
            for s in ${steps_arg//,/ }; do
                nk="$(normalize_key "${s}")"
                module_index "${nk}" >/dev/null 2>&1 || { err "未知模块: ${s}(可用 --list-steps 查看)"; return 1; }
            done
            for i in "${!MODULE_KEY[@]}"; do
                _phase_ok "$i" || continue
                for s in ${steps_arg//,/ }; do
                    [ "$(normalize_key "${s}")" = "${MODULE_KEY[$i]}" ] && RUN_STEPS+=("${MODULE_KEY[$i]}")
                done
            done
            return 0
        fi
        # 非 verify 模块: --steps 精确模式, 只跑指定模块 + REQUIRES 闭包; 基座默认启用模块仍参与。
        # 断点续跑感知, 重跑用 --fresh。
        _steps_precise=1
        STEPS_PRECISE_MODE=1
        enable_arg="${enable_arg},${steps_arg}"
    fi

    # 默认模式: 默认启用 + 显式启用 - 显式跳过
    for i in "${!MODULE_KEY[@]}"; do
        _phase_ok "$i" || continue
        module_default_on "$i" && RUN_STEPS+=("${MODULE_KEY[$i]}")
    done
    for s in ${enable_arg//,/ }; do
        [ -z "${s}" ] && continue
        nk="$(normalize_key "${s}")"
        module_index "${nk}" >/dev/null 2>&1 || { err "未知模块: ${s}"; return 1; }
        found=0
        for k in "${RUN_STEPS[@]:-}"; do [ "${k}" = "${nk}" ] && found=1; done
        [ "${found}" = "0" ] && RUN_STEPS+=("${nk}")
    done
    for s in ${skip_arg//,/ }; do
        [ -z "${s}" ] && continue
        nk="$(normalize_key "${s}")"
        # 拼写错误必须报错: 静默忽略会让用户以为组件已关闭, 实际仍随默认计划部署。
        module_index "${nk}" >/dev/null 2>&1 || { err "未知模块(--skip): ${s}(可用 --list-steps 查看)"; return 1; }
        local comp=() k2
        for k2 in "${RUN_STEPS[@]}"; do [ "${k2}" != "${nk}" ] && comp+=("${k2}"); done
        RUN_STEPS=("${comp[@]}")
    done

    # ★ operator 显式调度: --steps 显式命名了 operator 时, 只保留被指定的 operator(+基座),
    #   剔除"默认启用但未显式指定"的 operator(如 METAX_GPU_ENABLED=true 但 --steps ceph 时不部署 metax_gpu)。
    #   未命名任何 operator(纯默认 / --with-k8s / --with-cubestack)时保持原行为: 全部默认启用的 operator 照常部署。
    #   ★ 2026-11-27: --enable 也会把组件写进 enable_arg(启用+立即部署), 但 --enable 单独使用时
    #     仍是"全量 + 这些组件" —— 只有 --steps 精确模式才剔除未指定的默认 operator。
    declare -A _op_keep=()
    for s in ${enable_arg//,/ }; do
        [ -z "${s}" ] && continue
        nk="$(normalize_key "${s}")"
        for _op in "${OPERATOR_MODULES[@]}"; do [ "${nk}" = "${_op}" ] && _op_keep["${_op}"]=1; done
    done
    if [ "${_steps_precise}" = "1" ]; then
        # ★ --steps 精确模式且未命名任何 operator → 剔除全部默认启用的 operator(本次只跑指定的 + 基座)
        local _kept=() _k2 _is_op=0
        for _k2 in "${RUN_STEPS[@]}"; do
            _is_op=0
            for _op in "${OPERATOR_MODULES[@]}"; do [ "${_k2}" = "${_op}" ] && _is_op=1; done
            if [ "${_is_op}" = "1" ] && [ -z "${_op_keep[${_k2}]:-}" ]; then
                :   # operator 且未显式指定(或精确模式未指定) → 剔除
            else
                _kept+=("${_k2}")
            fi
        done
        RUN_STEPS=("${_kept[@]}")
        unset _kept _k2 _is_op
    fi
    unset _op_keep

    # ★ REQUIRES 闭包(--steps 精确模式): 在 operator 过滤**之后**执行 —— 闭包拉入的依赖
    #   (如 --steps ceph_csi → ceph)是本模块需要的组件, 不能再被"未显式指定 operator"剔除。
    #   递归加入显式指定模块的依赖链, 保证 --steps ceph_csi 自动带上 ceph。
    # ★ 2026-09-06 修复: 依赖**已完成(done, 断点续跑语义)**时不拉入执行 —— 否则
    #   `--steps ceph_csi`(补建 SC/FS/RGW)会因闭包拉入 ceph 而重跑 ceph 模块,
    #   ceph 内部"已有集群+PRE_CLEANUP→删旧建新"会误删现有集群。
    if [ "${_steps_precise}" = "1" ]; then
        local _added=1 _k3 _i3 _d3 _f3 _k4 _t3 _dep_explicit
        while [ "${_added}" = "1" ]; do
            _added=0
            for _k3 in "${RUN_STEPS[@]}"; do
                _i3="$(module_index "${_k3}")"
                [ "${_i3}" -ge 0 ] || continue
                for _d3 in ${MODULE_REQUIRES[$_i3]:-}; do
                    module_index "${_d3}" >/dev/null 2>&1 || { err "模块 ${_k3} 的 REQUIRES 引用了未知模块: ${_d3}"; return 1; }
                    # 依赖已完成(状态 done, REPEAT!=1)→ 视为满足, 不拉入执行(防重跑破坏型模块)
                    _d3i="$(module_index "${_d3}")"
                    if [ "${MODULE_REPEAT[$_d3i]:-0}" != "1" ] && [ "$(module_get_state "${_d3}")" = "done" ]; then
                        continue
                    fi
                    # ★ 2026-11-17(CodeRabbit): 默认关闭的**基座阶段**(env/k8s)依赖, 若未被
                    #   显式 --steps/--enable 点名, 不通过闭包拉入执行 —— 避免显式步骤被临时
                    #   塞入未启用的可选基座步骤(以及被导出 TOGGLE=true)。排序边仍保留在
                    #   REQUIRES: 两者都被调度时 topo 排序照常生效; addon 阶段硬依赖
                    #   (如 ceph_csi→ceph)不受影响。
                    if ! module_default_on "${_d3i}"; then
                        case "${MODULE_PHASE[$_d3i]:-}" in
                            env|k8s)
                                _dep_explicit=0
                                for _t3 in ${steps_arg//,/ } ${enable_arg//,/ }; do
                                    [ "$(normalize_key "${_t3}")" = "${_d3}" ] && { _dep_explicit=1; break; }
                                done
                                [ "${_dep_explicit}" = "1" ] || continue
                                ;;
                        esac
                    fi
                    _f3=0
                    for _k4 in "${RUN_STEPS[@]}"; do [ "${_k4}" = "${_d3}" ] && _f3=1; done
                    if [ "${_f3}" = "0" ]; then RUN_STEPS+=("${_d3}"); _added=1; fi
                done
            done
        done
    fi

    # ★ --steps <组件> = **单组件安装模式**(2026-09-17 用户定案, 不再兼容旧的"自动带基座"语义):
    #   剔除"重装/基座类"模块(基座集合 + env/k8s 阶段全部), 只保留:
    #     ① --steps/--enable 显式点名的模块(显式优先, 如 --steps k8s_registry)
    #     ② 组件的**非基座**依赖(如 ceph_csi → ceph, 真依赖不丢)
    #   集群接入不靠模块, 由 deploy-cluster.sh 的接入预检负责: 本地 kubeconfig 可用(pod 能
    #   kubectl get nodes)则直接装组件; 否则用 cluster.conf NODES 的密码引导(生成密钥 →
    #   注入公钥 → 从首个 master 取 admin.conf 到本地), 见 ensure_cluster_access。
    #   ⇒ 因此这里**不再**把 k8s_deploy/metallb/k8s_registry/vm_sshkey/k8s_passwordless 排进计划。
    if [ "${_steps_precise}" = "1" ] && [ "${#RUN_STEPS[@]}" -gt 0 ]; then
        # 显式集合按**归一化 key** 构造 —— 否则连字符/旧别名(如 pre-install-check→pre_install_check、
        # ntp→k8s_ntp)与 RUN_STEPS 里的新 key 对不上, 会被下面的基座过滤误删。
        local _keep_explicit=" " _s5
        for _s5 in ${steps_arg//,/ } ${enable_arg//,/ }; do
            [ -z "${_s5}" ] || _keep_explicit+="$(normalize_key "${_s5}") "
        done
        local _kept=() _k5 _i5 _is_base _s6
        # ★ 显式 --steps k8s_deploy 必须保留其声明的 pre_install_check 就绪检查依赖:
        #   否则单组件过滤会把它当"基座"删掉, kubespray 在未做关键项检查的情况下运行。
        #   只保留 pre_install_check(不把其它可选步骤拉回);
        #   SSH 前置由 deploy-cluster.sh 的 ensure_node_ssh_access 在所有预检前完成。
        #   用户显式 --skip pre_install_check 时尊重跳过。
        local _keep_pre_install_check=0 _had_pre_install_check=0 _precheck_skipped=0
        case " ${_keep_explicit} " in
            *" k8s_deploy "*) _keep_pre_install_check=1 ;;
        esac
        for _s6 in ${skip_arg//,/ }; do
            [ "$(normalize_key "${_s6}")" = "pre_install_check" ] && _precheck_skipped=1
        done
        for _k5 in "${RUN_STEPS[@]}"; do
            [ "${_k5}" = "pre_install_check" ] && _had_pre_install_check=1
        done
        for _k5 in "${RUN_STEPS[@]}"; do
            [ -z "${_k5}" ] && continue
            _i5="$(module_index "${_k5}")"
            _is_base=0
            if [ "${_i5}" -ge 0 ]; then
                case " ${BASE_MODULES[*]} " in *" ${_k5} "*) _is_base=1 ;; esac
                case "${MODULE_PHASE[$_i5]:-}" in env|k8s) _is_base=1 ;; esac
            fi
            [ "${_is_base}" = "0" ] && { _kept+=("${_k5}"); continue; }
            case "${_keep_explicit}" in *" ${_k5} "*) _kept+=("${_k5}") ;; esac
        done
        RUN_STEPS=("${_kept[@]}")
        # ★ 用户显式 --skip pre_install_check 优先: REQUIRES 闭包可能把它重新拉回
        #   (k8s_deploy 依赖它), 精确模式过滤又会因"显式点名"保留 —— 在最终计划里强制剔除。
        #   未 skip 时保持原行为: 显式 --steps k8s_deploy 仍保留该只读就绪门。
        if [ "${_precheck_skipped}" = "1" ] && [ "${#RUN_STEPS[@]}" -gt 0 ]; then
            local _kept_pre=() _k6
            for _k6 in "${RUN_STEPS[@]}"; do
                [ "${_k6}" = "pre_install_check" ] || _kept_pre+=("${_k6}")
            done
            RUN_STEPS=("${_kept_pre[@]}")
            unset _kept_pre _k6
        elif [ "${_keep_pre_install_check}" = "1" ] && [ "${_had_pre_install_check}" = "1" ]; then
            local _found_precheck=0
            for _k5 in "${RUN_STEPS[@]:-}"; do
                [ "${_k5}" = "pre_install_check" ] && _found_precheck=1
            done
            [ "${_found_precheck}" = "1" ] || RUN_STEPS+=(pre_install_check)
            unset _found_precheck
        fi
        unset _kept _k5 _i5 _is_base _keep_explicit _keep_pre_install_check \
              _had_pre_install_check _precheck_skipped _s6
    fi

    # ★ 2026-11-24: 被 --skip 排除的**默认启用**依赖不得被静默忽略。
    #   反例(实机): `--skip k8s_registry` 但 multus(REQUIRES: k8s_deploy k8s_registry)
    #   仍留在计划里 → multus 推镜像时 registry 未配置, 60s 后失败并中断部署。
    #   默认模式的 REQUIRES 只用于排序, 不会把依赖拉回计划; 这里在计划期直接失败。
    #   · 仅针对**用户显式 --skip 掉的默认启用依赖**; 默认关闭的可选依赖保持旧语义
    #     (如 k8s_deploy 的 node_pkgs/k8s_workerbm 未启用时不报错)。
    #   · pre_install_check 是帮助明确允许 --skip 的例外(消费者自行降级)。
    #   · local_path/metallb 是可选基座依赖(registry 可走 ceph-block/nodeport), 跳过它们
    #     不代表 registry 不可用; 保持旧语义, 不因此判计划无效。
    #   · 依赖已完成(done 且非 REPEAT)视为满足(断点续跑/单组件模式)。
    local _skip_keys=" " _skip_ok=" pre_install_check local_path metallb " _s7 _k7 _i7 _d7 _d7i
    for _s7 in ${skip_arg//,/ }; do
        [ -n "${_s7}" ] && _skip_keys+="$(normalize_key "${_s7}") "
    done
    for _k7 in "${RUN_STEPS[@]:-}"; do
        [ -n "${_k7}" ] || continue
        _i7="$(module_index "${_k7}")"
        [ "${_i7}" -ge 0 ] || continue
        # 依赖者本身已完成(REPEAT=0, 断点续跑会跳过执行) → 本次不会运行, 不要求其依赖在场
        if [ "${MODULE_REPEAT[$_i7]:-0}" != "1" ] && [ "$(get_state "${_k7}")" = "done" ]; then
            continue
        fi
        for _d7 in ${MODULE_REQUIRES[$_i7]:-}; do
            case " ${RUN_STEPS[*]} " in *" ${_d7} "*) continue ;; esac
            _d7i="$(module_index "${_d7}")"
            [ "${_d7i}" -ge 0 ] || continue
            if [ "${MODULE_REPEAT[$_d7i]:-0}" != "1" ] && [ "$(get_state "${_d7}")" = "done" ]; then
                continue
            fi
            case " ${_skip_keys} " in *" ${_d7} "*) ;; *) continue ;; esac
            case " ${_skip_ok} " in *" ${_d7} "*) continue ;; esac
            module_default_on "${_d7i}" || continue
            err "模块 ${_k7} 依赖 ${_d7}, 但 ${_d7} 被 --skip 排除且未完成"
            err "  不能跳过被依赖的模块: 同时 --skip ${_k7}, 或不要跳过 ${_d7}"
            RUN_STEPS=()   # 计划无效: 不给调用方留下"可执行"的残缺计划
            return 1
        done
    done
    unset _skip_keys _skip_ok _s7 _k7 _i7 _d7 _d7i

    # ★ 稳定拓扑排序(REQUIRES): 依赖者排在被依赖者之后; 无依赖约束的模块保持原(文件)顺序。
    #   循环依赖 / 未知引用在此报错, 新模块声明 REQUIRES 后自动保证顺序, 无需改文件序号。
    if ! _topo_sort_requires; then
        return 1
    fi
}

# 按 REQUIRES 对 RUN_STEPS 做稳定拓扑排序(Kahn 式多轮扫描, 无约束模块保持原顺序)
# 成功返回 0; 循环依赖或引用未知模块返回 1(已 err 说明)
_topo_sort_requires() {
    local -A _remaining=() _done=()
    local _k _i _d _progress _out=() _cycle
    # ⚠ 空 RUN_STEPS(--fresh 清状态/全跳过)时 `"${RUN_STEPS[@]:-}"` 会展开成一个空元素,
    #   关联数组 _remaining[""] 赋值 → bash 5.1 报 bad array subscript → 拓扑排序崩溃,
    #   导致 RUN_STEPS 残留未排序/半填充, 调度顺序错乱(历史事故: ceph_csi 排在 k8s_deploy 前)。
    #   先判空再遍历, 空数组直接返回 0(无模块可排)。
    if [ "${#RUN_STEPS[@]}" -gt 0 ]; then
        for _k in "${RUN_STEPS[@]}"; do _remaining["${_k}"]=1; done
    fi
    # 先校验全部 REQUIRES 引用存在(任何模块的 REQUIRES 都必须命中已知模块)
    for _i in "${!MODULE_KEY[@]}"; do
        for _d in ${MODULE_REQUIRES[$_i]:-}; do
            module_index "${_d}" >/dev/null 2>&1 || { err "模块 ${MODULE_KEY[$_i]} 的 REQUIRES 引用了未知模块: ${_d}(--list-steps 查看有效 key)"; return 1; }
        done
    done
    # 多轮扫描: 每轮把"依赖全部已输出"的模块按原 RUN_STEPS 顺序加入输出
    while [ "${#_remaining[@]}" -gt 0 ]; do
        _progress=0
        for _k in "${RUN_STEPS[@]}"; do
            [ -n "${_remaining[${_k}]:-}" ] || continue
            _i="$(module_index "${_k}")"
            local _ok=1 _d2
            for _d2 in ${MODULE_REQUIRES[$_i]:-}; do
                # 依赖不在本次 RUN_STEPS(如 verify 模块要求已部署的组件)或已输出 → 视为满足
                if [ -n "${_remaining[${_d2}]:-}" ] && [ -z "${_done[${_d2}]:-}" ]; then _ok=0; break; fi
            done
            if [ "${_ok}" = "1" ]; then
                _out+=("${_k}")
                unset _remaining["${_k}"]
                _done["${_k}"]=1
                _progress=1
            fi
        done
        if [ "${_progress}" = "0" ]; then
            _cycle="${!_remaining[*]}"
            err "模块依赖循环(REQUIRES 成环): ${_cycle}"
            err "  检查这些模块头部的 # REQUIRES: 声明, 删除/修正循环引用"
            return 1
        fi
    done
    RUN_STEPS=("${_out[@]}")
    return 0
}

# ---------------- 调度: 执行单个模块(断点续跑感知) ----------------
# run_module <key>  成功/跳过返回 0; 失败返回 1
run_module() {
    local key="$1" idx script repeat
    idx="$(module_index "${key}")"
    [ "${idx}" -ge 0 ] || { err "未知模块: ${key}"; return 1; }
    repeat="${MODULE_REPEAT[$idx]:-0}"

    # 断点续跑: 已完成则跳过(可重复执行模块除外)
    if [ "${repeat}" != "1" ] && [ "$(module_get_state "${key}")" = "done" ]; then
        say "[${key}] 已完成,跳过(--fresh 清状态可重跑)"
        return 0
    fi

    script="${MODULES_DIR}/${MODULE_SCRIPT[$idx]}"
    [ -f "${script}" ] || { err "模块脚本缺失: ${script}"; return 1; }
    # ★ 覆盖安装可见化的**可靠判定点**: 就在真正执行 k8s_deploy 之前。
    #   计划阶段(deploy-cluster.sh)也提示过一次, 但那时新容器可能**还没有 SSH 密钥** →
    #   cluster_exists 判不出集群; 而接入引导(vm_sshkey/k8s_passwordless)恰好排在本模块之前,
    #   到这里密钥已装好、集群可探测 —— 新容器对着已有集群的场景在这里把"会发生什么"打出来。
    #   执行点再拦一次(issue #205): 预检时 cluster_exists 可能失败一次, 这里探测成功后仍须拦停;
    #   --yes 不授权清空现有集群, 只有 --fresh 可以。
    if [ "${key}" = "k8s_deploy" ] && base_redeploy_needs_fresh; then
        err "检测到已有集群，重装基座需要 --fresh(--yes 不授权清空现有集群)"
        return 1
    fi
    if [ "${key}" = "k8s_deploy" ] && ! notify_base_redeploy; then
        err "检测到已有集群且没有 --fresh 授权 → 中止部署"
        return 1
    fi
    if [ "${key}" = "k8s_deploy" ] && ! teardown_before_overwrite; then
        err "优雅覆盖被拒绝/失败 → 中止部署"
        return 1
    fi
    say "[${key}] ${MODULE_DESC[$idx]:-${MODULE_SCRIPT[$idx]}} ..."
    say "  执行: ${script}"
    if bash "${script}"; then
        [ "${repeat}" = "1" ] || save_state "${key}" "done"
        ok "模块 [${key}] 完成"
        return 0
    else
        err "模块 [${key}] 执行失败(${script}),退出码 $?"
        return 1
    fi
}

# ---------------- 打印 ----------------
# 按显示宽度截断(CJK 算 2 列), 用于 compact 列表
_truncate_display() {   # <text> <max-width>
    printf '%s' "$1" | python3 -c '
import sys, unicodedata
maxw = int(sys.argv[1]); w = 0; out = []
for ch in sys.stdin.read():
    cw = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    if w + cw > maxw:
        out.append("…"); break
    out.append(ch); w += cw
sys.stdout.write("".join(out))
' "$2"
}

# 模块自声明别名(--steps/--enable/--skip 的兼容写法; 如 gpu_operator→metax_gpu)。
# 只取模块 `# ALIAS:` 声明的动态别名, 不含 lib-module 内置的历史 key 别名。
_module_aliases() {   # <index> → 空格分隔别名
    local key="${MODULE_KEY[$1]}" a out=""
    for a in ${CS_DYNAMIC_ALIASES[@]+"${CS_DYNAMIC_ALIASES[@]}"}; do
        [ "${MODULE_ALIAS[$a]:-}" = "${key}" ] && out="${out}${out:+,}${a}"
    done
    printf '%s' "${out}"
}

# 模块是否伪代码占位(addon_stub)
_module_is_stub() {   # <index>
    grep -q "addon_stub " "${MODULES_DIR}/${MODULE_SCRIPT[$1]}" 2>/dev/null
}

# TOGGLE 变量=当前值 的可读展示(空格分隔多个变量; OR 语义)
_module_toggle_values() {   # <index> → "VAR=value VAR2=value"
    local tgl="${MODULE_TOGGLE[$1]:-}" v vn out=""
    for v in ${tgl}; do
        if [[ "${v}" == *=* ]]; then
            vn="${v%%=*}"
        else
            vn="${v}"
        fi
        out="${out}${out:+, }${vn}=${!vn:-<未设置>}"
    done
    printf '%s' "${out}"
}

# 单行模块展示(compact: 状态简写/短 DESC; verbose: 完整 DESC/文件/依赖)
_print_module_line() {
    local i="$1" verbose="${2:-0}"
    local key="${MODULE_KEY[$i]}" desc="${MODULE_DESC[$i]:-}" state rep="" deps="${MODULE_REQUIRES[$i]:-}"
    local tgl="${MODULE_TOGGLE[$i]:-}" script="${MODULE_SCRIPT[$i]:-}" n=0 d alias
    local stub="" onoff
    _module_is_stub "${i}" && stub=" *"
    alias="$(_module_aliases "${i}")"
    [ -n "${alias}" ] && desc="${desc}  [别名:${alias}]"
    [ -n "${stub}" ] && desc="${desc}${stub}"
    if [ -n "${tgl}" ]; then
        if module_default_on "${i}"; then onoff="on"; else onoff="off"; fi
        if [ "${verbose}" = "1" ]; then
            state="toggle:$(_module_toggle_values "${i}")"
        else
            state="toggle(${onoff})"
        fi
    elif [ "${MODULE_DEFAULT[$i]:-0}" = "1" ]; then
        state="on"
    else
        state="off"
    fi
    [ "${MODULE_REPEAT[$i]:-0}" = "1" ] && rep="↻"
    n=0; for d in ${deps}; do n=$((n+1)); done
    [ "${n}" -gt 0 ] && rep="${rep}←${n}"
    if [ "${verbose}" != "1" ] && [ "${#desc}" -gt 36 ]; then
        desc="$(_truncate_display "${desc}" 72)"
    fi
    if [ "${verbose}" = "1" ]; then
        printf "  %-31s %-54s %-4s %s  (%s)%s\n" "${key}" "${state}" "${rep}" "${desc}" "${script}" "${deps:+  依赖:${deps}}"
    else
        printf "  %-31s %-14s %-4s %s\n" "${key}" "${state}" "${rep}" "${desc}"
    fi
}

# 可启用组件汇总: --enable/--skip 可控制的组件全集。
#   · 全部 TOGGLE 模块(含基座内的 metallb/local_path/k8s_registry 等);
#   · addon 阶段无开关的运维模块(ceph_backup 等)标注"仅 --steps";
#   · 状态按当前 cluster.conf 计算(on/off), 伪代码占位追加 *。
_print_enableable_components() {
    local i key tgl state alias vars stub
    for i in "${!MODULE_KEY[@]}"; do
        key="${MODULE_KEY[$i]}"
        [[ "${key}" == verify_* || "${key}" == k8s_scale ]] && continue
        tgl="${MODULE_TOGGLE[$i]:-}"
        if [ -z "${tgl}" ]; then
            [ "${MODULE_PHASE[$i]:-}" = "addon" ] || continue
            printf "    %-24s %-9s %s\n" "${key}" "仅--steps" "--enable 不适用(无 cluster.conf 开关)"
            continue
        fi
        if module_default_on "${i}"; then state="on"; else state="off"; fi
        stub=""
        _module_is_stub "${i}" && { stub=" *"; state="${state}${stub}"; }
        alias="$(_module_aliases "${i}")"
        vars="$(_module_toggle_values "${i}")"
        printf "    %-24s %-9s %-54s%s\n" "${key}" "${state}" "${vars}" "${alias:+  别名:${alias}}"
    done
}

print_steps() {
    local _verbose="${LIST_VERBOSE:-0}" _phase i key _k _list
    # 组件级更新模块从实际发现的模块里派生, 不写死组件名(见 _component_update_keys)。
    # 两侧都留空格: 下面的匹配是同风格的 *" ${key} "*, 末尾项不能漏掉尾部空格。
    local _comp_keys="" _k_comp
    while IFS= read -r _k_comp; do
        [ -n "${_k_comp}" ] && _comp_keys="${_comp_keys} ${_k_comp}"
    done < <(_component_update_keys)
    [ -n "${_comp_keys}" ] && _comp_keys="${_comp_keys} "
    say "==== 部署模块列表(自动发现) ===="
    if [ "${_verbose}" = "1" ]; then
        echo "  模式: --verbose(完整 DESC / 开关变量=当前值 / 别名 / 文件 / 依赖)"
    else
        echo "  图例: on=默认启用  off=默认关闭  toggle(on/off)=由 cluster.conf 开关  *=伪代码占位  ↻=可重复执行  ←N=依赖数"
        echo "        完整说明: --list-steps --verbose"
    fi
    for _phase in env k8s addon; do
        echo ""
        echo -e "  \033[36m[${_phase}]\033[0m"
        for i in "${!MODULE_KEY[@]}"; do
            [ "${MODULE_PHASE[$i]:-}" = "${_phase}" ] || continue
            key="${MODULE_KEY[$i]}"
            [[ "${key}" == verify_* ]] && continue
            case "${_comp_keys}" in *" ${key} "*) continue ;; esac
            _print_module_line "${i}" "${_verbose}"
        done
    done
    # 组件级更新段只在该版本树确实带了这类模块时出现: 公共版本没有它们, 也就不该列出
    # 一串并不存在的 --steps 值。
    if [ -n "${_comp_keys}" ]; then
        echo ""
        echo -e "  \033[36m[组件级更新]\033[0m  --steps <key>(单独更新某个已装组件; 默认全量部署仍由对应模块负责)"
        if [ "${_verbose}" = "1" ]; then
            for i in "${!MODULE_KEY[@]}"; do
                case "${_comp_keys}" in *" ${MODULE_KEY[$i]} "*) _print_module_line "${i}" 1 ;; esac
            done
        else
            _list=""
            for _k in ${_comp_keys}; do _list="${_list:+${_list}  }${_k}"; done
            printf '%s\n' "${_list}" | fold -s -w 104 | sed 's/^/    /'
        fi
    fi
    echo ""
    echo -e "  \033[36m[验证模块]\033[0m  --steps verify(全部) / --steps verify_<组件>(单个)"
    if [ "${_verbose}" = "1" ]; then
        for i in "${!MODULE_KEY[@]}"; do
            [[ "${MODULE_KEY[$i]}" == verify_* ]] && _print_module_line "${i}" 1
        done
    else
        _verify_meta_list | fold -s -w 104 | sed 's/^/    /'
    fi
    echo ""
    echo -e "  \033[36m[可启用组件]\033[0m  --enable/--skip 参数全集(状态按当前 cluster.conf; * = 伪代码占位)"
    _print_enableable_components
    echo "---------------------------------------------"
    echo "  --steps k1,k2  只跑指定模块   --skip k1,k2  跳过模块   --phase env|k8s|addon"
    echo "  --enable k1,k2  启用并立即部署(同时写 cluster.conf)   --steps verify  全部验证"
    echo "  --list-steps --verbose  完整 DESC / 开关变量 / 别名 / 文件 / 依赖"
}

# 输出全部 verify_* 模块名(逗号分隔; 供 help/list 动态展示)
_verify_meta_list() {
    local out="" i
    for i in "${!MODULE_KEY[@]}"; do
        [[ "${MODULE_KEY[$i]}" == verify_* ]] && out="${out} ${MODULE_KEY[$i]}"
    done
    echo "${out# }"
}

# ---------------- 模块来源(公共内置 vs 版本树附带的私有模块) ----------------
# 版本树里的私有模块通过 CUBESTACK_EXTRA_MODULES_DIRS 软链进合并根。判定"来自额外目录"
# 必须看**真实路径**, 不能看文件名或模块名 —— 名字是别人的事实, 写进公共 installer 就会
# 在每个开源版本里泄漏一份(以及列出一堆并不存在的 --steps)。公开 tree 没有额外目录,
# 这个判定恒为假, 于是相关展示整段消失。
_module_is_extra() {   # <index>; 来自额外目录返回 0
    local i="$1" f tgt
    f="${MODULES_DIR}/${MODULE_SCRIPT[$i]}"
    [ -L "${f}" ] || return 1
    tgt="$(readlink -f "${f}" 2>/dev/null)" || return 1
    [ -n "${tgt}" ] || return 1
    case "${tgt}" in
        "${CS_BASE_MODULES_DIR:-${MODULES_DIR}}/"*) return 1 ;;
    esac
    return 0
}

# 组件级更新模块: 只更新已装组件、不建集群的模块(基座就绪后单独跑)。
# 判定: addon 阶段 + 无 TOGGLE(有开关的是 operator 本体, 归主列表) + 非 verify + 非基座
# + **来自额外目录**。最后一条是关键: 开源版没有这类模块, 这段展示整体不出现。
_component_update_keys() {
    local i key
    for i in "${!MODULE_KEY[@]}"; do
        key="${MODULE_KEY[$i]}"
        [[ "${key}" == verify_* || "${key}" == k8s_scale ]] && continue
        case " ${BASE_MODULES[*]} " in *" ${key} "*) continue ;; esac
        [ "${MODULE_PHASE[$i]:-}" = "addon" ] || continue
        [ -n "${MODULE_TOGGLE[$i]:-}" ] && continue
        _module_is_extra "${i}" || continue
        printf '%s\n' "${key}"
    done
}

# ---------------- 基座重跑提示(覆盖安装可见化; **不拦停**) ----------------
# 定案(2026-09-17): **默认全量运行 = 覆盖安装** —— 新 installer 容器对着已有集群跑
#   ./deploy-cluster.sh 本来就是"重装集群"的正常用法, 不做拦截。本组函数只做一件事:
#   集群确实已存在时把"会发生什么"显式打出来(否则日志里 0 行提示, 容易被误读成"装到新集群")。
#   · 只想装组件、不动集群 → --steps <组件>: 单组件安装模式**结构上不含基座**
#     (resolve_run_steps 剔除 BASE_MODULES + env/k8s 阶段), 不会碰 k8s_deploy。
#   · 2026-09-17 之前这里是 fail-closed 拦停(2026-09-11 一次 "--steps 误触发 k8s_deploy" 事故的补丁):
#     该事故已被当天的单组件模式**结构性消除**(证据: `--list --steps ceph` 的计划里没有
#     k8s_deploy), 拦停反而挡住了正常的覆盖重装(实机: 新容器默认部署被拦在 k8s_deploy) → 改提示。
#   · 覆盖重装本身仍有既有防线(kubespray 侧, 见 deployments/kubespray/cubestack-offline.sh):
#     检测旧 K8s 残留 → 醒目警告 + [Y/n] 确认(Ctrl-C 可中止) → kubeadm reset。
#
# cluster_exists(): 只读探测, 无副作用(不建目录、不写 kubeconfig)。
#   SSH_KEY 存在 + 首个 master 可达 + 远端 kubectl 能列出节点 → 视为"集群已存在"。
#   任何一步失败(网络/密钥/未 init/无 sudo 权限)一律返回 1 = "无集群" → 不提示,
#   保证首次部署与网络抖动时不出误导性提示(只对"确定已存在"发话)。
cluster_exists() {
    local fm key
    fm="$(first_master_ip 2>/dev/null)" || return 1
    [ -n "${fm}" ] || return 1
    key="${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}"
    [ -f "${key}" ] || return 1     # 无密钥 → 连不上(新容器初始态), 交给接入引导, 不算"已存在"
    # ⚠ -n: 不让 ssh 读 stdin —— 否则会把调用方的 stdin(如 `bash -s < script`、管道)吃掉。
    ssh -n -i "${key}" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout=8 "$(ssh_user_for_ip "${fm}")@${fm}" \
        "sudo -n kubectl --kubeconfig=/etc/kubernetes/admin.conf get nodes -o name >/dev/null 2>&1" \
        >/dev/null 2>&1
}

# 执行期提示: 恒返回 0(调用方不看返回值, 只借它打印); 同一次运行只打印一次。
notify_base_redeploy() {
    [ "${_REDEPLOY_NOTED:-0}" = "1" ] && return 0
    local _k _in=0
    for _k in "${RUN_STEPS[@]:-}"; do [ "${_k}" = "k8s_deploy" ] && _in=1; done
    [ "${_in}" = "1" ] || return 0                       # 计划里没有 k8s_deploy → 不涉及
    [ "$(module_get_state k8s_deploy)" = "done" ] && return 0   # 本机已装过 → 断点续跑会跳过 k8s_deploy
    cluster_exists || return 0                           # 探测不到(首装/无密钥/网络不通) → 保持安静
    _REDEPLOY_NOTED=1
    if [ "${FRESH:-0}" != "1" ]; then
        warn "检测到集群已存在，但本次没有 --fresh 授权 → 拒绝重装基座"
        warn "  · 确认重装: 加 --fresh 重跑"
        warn "  · 只想装组件: sudo $0 --steps <组件>(计划里不含基座)"
        return 1
    fi
    warn "检测到集群已存在 → 本次将重装基座: k8s_deploy 会重跑 kubespray 并 kubeadm reset 旧集群"
    warn "  已通过 --fresh 显式授权"
    return 0
}

# 已有集群上重跑 k8s_deploy 属于破坏性重装: --yes 只表示免交互确认, 不能顺带授权
# kubeadm reset。返回 0 表示必须让用户显式加 --fresh 才继续(issue #205)。
base_redeploy_needs_fresh() {
    local _k _in=0
    for _k in "${RUN_STEPS[@]:-}"; do [ "${_k}" = "k8s_deploy" ] && _in=1; done
    [ "${_in}" = "1" ] || return 1                       # 计划里没有基座 → 不涉及
    [ "$(module_get_state k8s_deploy 2>/dev/null || true)" = "done" ] && return 1
    [ "${FRESH:-0}" = "1" ] && return 1
    cluster_exists || return 1
    return 0
}

# ---------------- 优雅覆盖挂点 B(执行 k8s_deploy 之前) ----------------
# 与 notify_base_redeploy 同位的**动作版**: 新容器场景挂点 A(deploy-cluster.sh 预检)因还没有
# SSH 密钥探测不到集群 → 到这里(vm_sshkey/k8s_passwordless 已跑完)密钥就绪, 补齐"优雅覆盖":
# 按安装登记反序卸载已装组件(含 ceph 压轴)。CUBESTACK_TEARDOWN_DONE 防与挂点 A 双跑。
# 恒返回 0(不拦停); 失败仅警告 —— 后续 ceph 安全序与 kubeadm reset 兜底。
teardown_before_overwrite() {
    [ "${CUBESTACK_TEARDOWN_DONE:-0}" = "1" ] && return 0
    [ "$(module_get_state k8s_deploy)" = "done" ] && return 0   # 断点续跑完成 → 不会执行 → 不涉及(冗余防御)
    local _te="${SCRIPT_DIR}/tools/k8s/cluster-teardown.sh"
    [ -f "${_te}" ] || return 0
    cluster_exists || return 0
    if [ "${FRESH:-0}" != "1" ]; then
        err "检测到已有集群，但本次运行没有 --fresh 授权; 拒绝优雅卸载"
        err "  · 确认重装基座: 加 --fresh 重跑"
        return 1
    fi
    warn "检测到集群已存在 → 先执行「优雅覆盖」: 按安装登记反序卸载已装组件(设计 docs/graceful-overwrite/)"
    # 计划感知(I1): 本函数在 deploy-cluster 进程内执行, RUN_STEPS 为全局; 引擎据此跳过
    # "非本次计划"的拆除(尤其不含 ceph 时保留 Ceph 集群/OSD 数据; 与覆盖预检 _RUN_CEPH 同源)
    export CUBESTACK_TEARDOWN_PLAN_STEPS="${RUN_STEPS[*]:-}"
    bash "${_te}" --uninstall || warn "优雅卸载未完成(继续; ceph 安全序与 k8s 覆盖流程兜底)"
    export CUBESTACK_TEARDOWN_DONE=1
    return 0
}

# 计划阶段提示(--list/--list-steps 只读路径用): 只提示, 不探测集群
#   (只读命令不产生副作用 / 不发网络探测; 真探测在部署时由 notify_base_redeploy 做)。
plan_warn_base_redeploy() {
    local _k _in=0
    for _k in "${RUN_STEPS[@]:-}"; do [ "${_k}" = "k8s_deploy" ] && _in=1; done
    [ "${_in}" = "1" ] || return 0
    [ "$(module_get_state k8s_deploy)" = "done" ] && return 0
    echo "  ℹ 本次含 k8s_deploy: 目标集群**已存在**时会被拦停(交互 [Y/n] 也不再授权); 重装基座必须显式 --fresh"
    echo "     不想动集群 → --steps <组件>(计划里不含基座); 清空状态并授权 reset → --fresh"
    return 0
}

# ---------------- 集群接入预检(单独装组件 / 精确 --steps 用) ----------------
# 目标(2026-09-17 用户定案): 全新的 installer 容器只有 cluster.conf 的 NODES(IP/用户/密码) 时,
#   `--steps <组件>` 也要能把组件直接装到**已存在**的集群上:
#     ① 本地已有可用 kubeconfig(能 kubectl get nodes) → 直接用, 不动集群;
#     ② 否则按密码引导: SSH 免密就绪(ensure_node_ssh_access: 优先复用可用 id_rsa,
#        否则生成/注入项目密钥) → sync_kubeconfig 从首个 master 取 admin.conf 到本地 ~/.kube/config。
#   两步都幂等(已有密钥/公钥则无副作用); 返回 1 = 接入失败(调用方应退出并提示查 NODES)。
ensure_cluster_access() {
    if command -v kubectl >/dev/null 2>&1 \
       && timeout 15 kubectl get nodes --no-headers >/dev/null 2>&1; then
        say "集群接入: 本地 kubeconfig 可用 → 直接使用(跳过接入引导)"
        return 0
    fi
    say "集群接入: 本地无法访问集群 → 走接入引导(SSH 免密就绪 + 从首个 master 取 admin.conf)"
    if [ "${NODE_SSH_READY:-0}" = "1" ]; then
        say "集群接入: SSH 免密已在安装前阶段就绪 → 跳过重复配置"
    else
        ensure_node_ssh_access || { err "集群接入: SSH 免密就绪失败(检查 cluster.conf NODES 的用户名/密码/网络)"; return 1; }
    fi
    sync_kubeconfig || { err "集群接入: 取回 admin.conf 失败(检查首个 master 是否可达、集群是否正常)"; return 1; }
    say "集群接入: kubeconfig 就绪(${HOME}/.kube/config)"
    return 0
}

# 输出可单独部署的组件清单(供 --help 自动渲染, 新增组件自动出现)。
#   参数: implemented(默认, 已实现的组件) | stub(规划中未实现的伪代码占位模块)
#   排除: verify_*(按需执行, help 另有"验证"段) / k8s_scale(扩容模式) / 基座模块(BASE_MODULES)
#   无 TOGGLE 的 addon 模块(如 ceph_backup 运维模块)也列出 —— 它们同样用 --steps <key> 单独执行,
#   只是没有 cluster.conf 开关(env/k8s 阶段模块属基座, 见 help 的"阶段目录与模块"段)。
_component_meta_list() {
    local want="${1:-implemented}" i key tgl script is_stub alias key_disp
    for i in "${!MODULE_KEY[@]}"; do
        key="${MODULE_KEY[$i]}"
        [[ "${key}" == verify_* || "${key}" == k8s_scale ]] && continue
        tgl="${MODULE_TOGGLE[$i]:-}"
        case " ${BASE_MODULES[*]} " in *" ${key} "*) continue ;; esac
        if [ -z "${tgl}" ]; then
            # 无开关: 只在 addon 阶段收录(运维/工具类), 其余(env/k8s 阶段)属基座
            [ "$(module_meta "${MODULES_DIR}/${MODULE_SCRIPT[$i]}" PHASE)" = "addon" ] || continue
            tgl="(无开关: 运维类, 直接 --steps)"
        fi
        alias="$(_module_aliases "${i}")"
        key_disp="${key}${alias:+ (别名:${alias})}"
        script="${MODULES_DIR}/${MODULE_SCRIPT[$i]}"
        is_stub=0
        grep -q "addon_stub" "${script}" 2>/dev/null && is_stub=1
        if [ "${want}" = "stub" ]; then
            [ "${is_stub}" = "1" ] && printf "      %-40s %s\n" "${key_disp}" "${tgl}"
        else
            [ "${is_stub}" = "0" ] && printf "      %-40s %s\n" "${key_disp}" "${tgl}"
        fi
    done
}

# ---------------- 未部署组件汇总(防"静默缺失") ----------------
# ⚠ 背景(2026-09-17 实例, 第二次同类):
#   TOGGLE 关闭的模块**不会进 RUN_STEPS** —— run_module 只对已调度的模块打印, 于是"部署全绿结束",
#   但该组件应有的资源全都**不存在**: 日志 0 行、state 无记录,
#   只能靠人工比对 --list 与 state 才发现(2026-09-16 实例: 提交里根本没有模块文件)。
#   本函数把"本次不会部署的组件"显式列出来, 计划开始时(print_plan, 含 --list)与部署收尾各调一次。
# 分组:
#   ① 开关关闭(已实现, 打开即部署)   ② 开关已开但本次未调度(--steps 精确模式/--skip/阶段过滤)
#   ③ 规划中未实现(伪代码占位, 调 addon_stub —— 即使打开开关也只有伪代码流程)
# 不列: verify_*(按需执行, 不进默认计划) / k8s_scale(扩容模式, 不是组件) / 无 TOGGLE 的基座模块。
print_undeployed_summary() {
    local i key tgl script alloff vars k _v
    local _off="" _idle="" _stub=""
    local -A _in_run=()
    for k in "${RUN_STEPS[@]:-}"; do [ -n "${k}" ] && _in_run["${k}"]=1; done

    for i in "${!MODULE_KEY[@]}"; do
        key="${MODULE_KEY[$i]}"
        [ -n "${_in_run[${key}]:-}" ] && continue
        [[ "${key}" == verify_* || "${key}" == k8s_scale ]] && continue
        tgl="${MODULE_TOGGLE[$i]:-}"
        [ -n "${tgl}" ] || continue
        # 单组件安装模式(--steps <组件>)下基座模块已由 ℹ 行说明, 不再混进"开关关闭"组
        # (否则误导: 它们不是被开关关掉的, 而是该模式按设计不跑)
        if [ "${STEPS_PRECISE_MODE:-0}" = "1" ]; then
            case " ${BASE_MODULES[*]} " in *" ${key} "*) continue ;; esac
        fi
        alloff=1; vars=""
        for k in ${tgl}; do
            case "${k}" in
                *=*)
                    # 枚举 TOGGLE: VAR=v1,v2
                    _v="${k%%=*}"
                    _v="${!_v:-<未设置>}"
                    vars="${vars}${vars:+,}${k%%=*}=${_v}"
                    case ",${k#*=}," in
                        *",$(printf '%s' "${_v}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]'),"*) alloff=0 ;;
                    esac
                    ;;
                *)
                    _v="${!k:-<未设置>}"
                    vars="${vars}${vars:+,}${k}=${_v}"
                    case "${_v}" in true|1|yes|on) alloff=0 ;; esac
                    ;;
            esac
        done
        if [ "${alloff}" = "1" ]; then
            script="${MODULES_DIR}/${MODULE_SCRIPT[$i]}"
            if grep -q "addon_stub" "${script}" 2>/dev/null; then
                _stub="${_stub}${_stub:+, }${key}"
            else
                _off="${_off}${_off:+, }${key}(${vars})"
            fi
        else
            _idle="${_idle}${_idle:+, }${key}"
        fi
    done
    unset _in_run

    [ -z "${_off}${_idle}${_stub}" ] && {
        # 单组件模式即使各组为空也要说明一句(否则"什么都不列"会让人以为漏了)
        [ "${STEPS_PRECISE_MODE:-0}" = "1" ] && echo "  ℹ 单组件安装模式(--steps): 只跑指定组件 + 其非基座依赖; 基座类(k8s_deploy/metallb/local_path/k8s_registry 等)按设计未纳入"
        return 0
    }
    echo "---------------------------------------------"
    [ "${STEPS_PRECISE_MODE:-0}" = "1" ] && \
        echo "  ℹ 单组件安装模式(--steps): 只跑指定组件 + 其非基座依赖; 基座类(k8s_deploy/metallb/local_path/k8s_registry 等)按设计未纳入"
    if [ -n "${_off}" ]; then
        echo "  ⚠ 本次未部署的组件(开关关闭, 打开即部署): ${_off}"
        echo "     ↳ 立即单跑: --steps <组件名>(如 --steps keycloak); 启用并部署: --enable <组件名>"
    fi
    [ -n "${_idle}" ] && echo "  ⚠ 开关已开但本次未调度(如 --steps 精确模式/--skip/阶段过滤): ${_idle}"
    [ -n "${_stub}" ] && echo "  ○ 规划中未实现(伪代码占位, 打开开关也只有伪代码流程): ${_stub}"
    return 0
}

# ---------------- 收尾健康巡检: 未成功运行的 Pod(仅告警, 不阻断) ----------------
# 2026-10-12(用户要求): 部署结束后醒目列出"没有成功运行"的 Pod(集群可达时) —— **仅 warning**。
# 动机: coredns CrashLoopBackOff / ImagePullBackOff 等此前只在日志深处或事后才被发现;
#   收尾一眼可见(实例: 2026-10-12 容器 d 集群 coredns loop 崩溃 19 分钟无人察觉)。
# 判定: 全部命名空间; STATUS 非 Running/Completed/Succeeded, 或 Running 但 READY 未满 → 列出。
# 可达性: 复用 cluster_exists 探测(无密钥/不可达 → 静默跳过, 不产生误导输出)。
warn_unhealthy_pods() {
    cluster_exists || return 0
    local fm key out bad _n
    fm="$(first_master_ip 2>/dev/null)" || return 0
    key="${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}"
    # ⚠ -n: 不让 ssh 读 stdin(与 cluster_exists 同款防护)
    out="$(ssh -n -i "${key}" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout=8 "$(ssh_user_for_ip "${fm}")@${fm}" \
        "sudo -n kubectl --kubeconfig=/etc/kubernetes/admin.conf get pods -A --no-headers 2>/dev/null" \
        2>/dev/null || true)"
    [ -n "${out}" ] || return 0
    # awk 本地过滤(captured 输出): 未 Running / 未 Completed / Running 但 READY 未满
    bad="$(printf '%s\n' "${out}" | awk '
        {
            notfull = 0
            if (split($3, a, "/") == 2 && a[1] != a[2]) notfull = 1
            if (($4 != "Running" && $4 != "Completed" && $4 != "Succeeded") || ($4 == "Running" && notfull))
                printf "    %s/%s  %s (READY %s)\n", $1, $2, $4, $3
        }' || true)"
    [ -n "${bad}" ] || { say "收尾巡检: 全部 Pod 已成功运行"; return 0; }
    _n="$(printf '%s\n' "${bad}" | wc -l)"
    warn "收尾巡检: 检测到未成功运行的 Pod(仅告警, 不阻断; 共 ${_n} 个):"
    printf '%s\n' "${bad}" | head -15
    [ "${_n}" -gt 15 ] && warn "  ...(仅列前 15 个)"
    warn "  排查: kubectl -n <ns> describe pod <name> | kubectl -n <ns> logs <name>; 组件级: --steps verify_<组件>"
    return 0
}

print_plan() {
    say "==== 集群规划(配置: ${CLUSTER_CONF}) ===="
    echo "  网络模式: ${NET_MODE:-bridge}   物理Worker: ${PHYS_WORKER_NET:-192.168.100.0/24}"
    local _pw_state="<未配置>"
    [ -n "${SSH_DEFAULT_PASSWORD:-}" ] && _pw_state="<已配置>"
    echo "  SSH密钥: ${SSH_KEY_NAME:-cubestack_k8s}   默认密码: ${_pw_state}"
    unset _pw_state
    echo "  本次执行模块: ${RUN_STEPS[*]:-<空>}"
    print_undeployed_summary
    plan_warn_base_redeploy
    echo "  节点规划(5字段: role,hostname,ip,ssh_user,ssh_password; 虚拟机创建由 tools/vm/create-vms.sh 独立执行):"
    local line
    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        echo "    [${NODE_ROLE}] ${NODE_HOSTNAME}  ${NODE_IP}  (user=${NODE_USER})"
    done
    # Ceph 启用提示(精简一行; 部署开始前由 deploy-cluster.sh 红底列出 节点+裸盘(internal)
    # 或外部连接参数(external)并询问 [Y/n], 避免两处重复 —— 此处仅供 --list 只读场景知悉
    # ceph 将启用, 不执行检测/确认)
    if [ "${CEPH_MODE:-internal}" != "none" ]; then
        if [ "${CEPH_MODE}" = "external" ]; then
            echo "  ⚠ Ceph 启用(CEPH_MODE=external 接入外部 Ceph); 部署开始前会红底列出外部连接参数并询问 [Y/n]"
            echo "    CEPH_ENV_CONFIRM_SLEEP=0 跳过确认(核对 external-ceph.env / CEPH_MONITORS; --list 仅提示)"
        else
            echo "  ⚠ CEPH_MODE=${CEPH_MODE} → Ceph(ceph/ceph_csi)将启用; 部署开始前会红底列出存储节点+磁盘分类并询问 [Y/n]"
            echo "    CEPH_CONFIRM_SLEEP=0 跳过确认(空闲/上次 Ceph 占用/在用/混合 分类 + 判定证据, 防覆盖在用盘)"
        fi
    fi
    echo "---------------------------------------------"
}
